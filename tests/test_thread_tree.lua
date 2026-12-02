local pide = require("pide")
local util = require("pide.util")

local uv = vim.uv
local TEST_REPO_ROOT = vim.fn.getcwd()
local MOCK_PI = TEST_REPO_ROOT .. "/tests/mock_pi.py"

local function make_temp_dir(prefix)
  local dir = string.format("%s-%s", vim.fn.tempname(), prefix or "tree")
  vim.fn.mkdir(dir, "p")
  return uv.fs_realpath(dir) or dir
end

local function git(cwd, ...)
  local out, err = util.run_git(cwd, { ... })
  assert(out ~= nil, "git failed: " .. tostring(err))
  return vim.trim(out)
end

local function make_git_repo(prefix)
  local dir = make_temp_dir(prefix)
  git(dir, "init", "-b", "main")
  git(dir, "config", "user.email", "test@pide.local")
  git(dir, "config", "user.name", "Pide Test")
  vim.fn.writefile(
    { "local a = 1", "local b = 2", "local c = 3", "local d = 4", "return a + b + c + d" },
    dir .. "/app.lua"
  )
  git(dir, "add", "app.lua")
  git(dir, "commit", "-m", "init")
  return dir
end

local function read_file(path)
  local f = assert(io.open(path, "rb"))
  local data = f:read("*a")
  f:close()
  return data
end

local function reset_all()
  require("pide.thread_tree").reset()
  require("pide.view_stack").reset()
  require("pide.keys").reset()
  require("pide.menus").reset()
  require("pide.nav").reset()
  require("pide.floats").reset()
  require("pide.views").reset()
  require("pide.tabline").reset()
  require("pide.thread_actions").reset()
  require("pide.buffers").reset()
  require("pide.storage").close_all()
  require("pide.thread").reset()
  require("pide.agent").stop_all({ grace_ms = 50, term_ms = 100 })
  require("pide.workspace").reset()
  require("pide.buffer_guard").reset()
end

local function cleanup_nvim(orig_cwd)
  vim.cmd("silent! tabonly!")
  vim.cmd("silent! only!")
  vim.cmd("silent! enew!")
  for _, b in ipairs(vim.api.nvim_list_bufs()) do
    if vim.api.nvim_buf_is_valid(b) and vim.api.nvim_buf_get_name(b) ~= "" then
      pcall(vim.api.nvim_buf_delete, b, { force = true })
    end
  end
  vim.cmd("silent! cd " .. vim.fn.fnameescape(orig_cwd))
end

local function with_workspace(prefix, fn)
  local workspace = require("pide.workspace")
  local orig_cwd = vim.fn.getcwd()
  local repo = make_git_repo(prefix)

  vim.g.mapleader = " "
  pide.setup({
    agent = { command = { "python3", "-u", MOCK_PI } },
  })
  local ok, err = pcall(function()
    local ws = assert(workspace.open_default(repo, { silent = true }))
    fn(ws, repo)
  end)

  reset_all()
  cleanup_nvim(orig_cwd)
  vim.fn.delete(repo, "rf")
  if not ok then
    error(err)
  end
end

local function wait_idle(th, min_msgs)
  assert(
    vim.wait(4000, function()
      return th.status == "idle" and #th.messages >= min_msgs
    end, 15),
    string.format(
      "timed out waiting for thread %s idle with >=%d msgs (status=%s, msgs=%d)",
      th.id,
      min_msgs,
      tostring(th.status),
      #th.messages
    )
  )
end

local tests = {}
local function test(name, fn)
  table.insert(tests, { name = name, fn = fn })
end

test(
  "fork_thread on unmaterialized Thread copies state, lineage, and enforces read_only",
  function()
    with_workspace("fork-unmat", function(ws)
      local thread = require("pide.thread")
      local thread_fork = require("pide.thread_fork")

      local created_events = {}
      thread.on_event(function(ev)
        if ev.type == "thread_created" then
          table.insert(created_events, ev.thread_id)
        end
      end)

      local src = assert(thread.create({
        ws_id = ws.id,
        title = "DraftRoot",
        provider = "anthropic",
        model = "claude-sonnet-4-5",
        thinking = "medium",
        composer_draft = "unsent draft",
        composer_refs = { "app.lua:1-2" },
        messages = {
          { role = "user", text = "local question" },
          { role = "assistant", text = "local answer" },
        },
      }))
      table.insert(src.queue.steering, { id = "q1", text = "steer1" })
      table.insert(src.queue.follow_up, { id = "q2", text = "follow1" })
      table.insert(src.queue.system, { id = "q3", text = "sys1" })

      local child = assert(thread_fork.fork_thread(src.id))
      assert(child.id ~= src.id)
      assert(child.backend_session_id == nil and child.session_file == nil)
      assert(child.parent_id == src.id)
      assert(#child.parent_ids == 1 and child.parent_ids[1] == src.id)
      assert(child.fork_entry_id == nil)
      assert(child.origin == "fork")
      assert(#child.entry_lineage == 1 and child.entry_lineage[1].thread_id == src.id)
      assert(child.provider == "anthropic" and child.model == "claude-sonnet-4-5")
      assert(child.thinking == "medium")
      assert(child.composer_draft == "unsent draft")
      assert(#child.composer_refs == 1 and child.composer_refs[1] == "app.lua:1-2")
      assert(#child.messages == 2 and child.messages[1].text == "local question")
      assert(
        #child.queue.steering == 0 and #child.queue.follow_up == 0 and #child.queue.system == 0
      )
      assert(created_events[#created_events] == child.id)

      -- Mutating child local data must not bleed into source.
      table.insert(child.messages, { role = "user", text = "child only" })
      table.insert(child.composer_refs, "app.lua:3")
      child.composer_draft = "child draft"
      assert(#src.messages == 2)
      assert(#src.composer_refs == 1 and src.composer_draft == "unsent draft")
      assert(#src.queue.steering == 1 and #src.queue.follow_up == 1 and #src.queue.system == 1)

      -- Read-only workspace must reject fork cleanly.
      ws.store.read_only = true
      local denied, ro_err = thread.fork(src.id)
      ws.store.read_only = false
      assert(denied == nil and ro_err == "read_only")
    end)
  end
)

test("fork_thread on materialized Pi Thread isolates session and guards history", function()
  with_workspace("fork-mat", function(ws)
    local thread = require("pide.thread")
    local thread_fork = require("pide.thread_fork")

    local src = assert(thread.create({
      ws_id = ws.id,
      title = "MainPi",
      provider = "mock-provider",
      model = "mock-sonnet",
      thinking = "high",
    }))
    assert(thread.send(src.id, "first prompt"))
    wait_idle(src, 2)
    assert(thread.send(src.id, "second prompt"))
    wait_idle(src, 4)

    local leaf_before = src.leaf_entry_id
    local src_session_id = src.backend_session_id
    local src_session_file = src.session_file
    local src_client = thread.get_client(src.id)
    assert(leaf_before ~= nil and src_session_id ~= nil and src_session_file ~= nil)
    assert(src_client ~= nil and src_client:is_alive())

    -- Historical entry_id must be rejected in Phase 1.
    local bad, bad_err = thread.fork(src.id, { entry_id = src.messages[1].entry_id })
    assert(bad == nil and bad_err == thread_fork.PHASE1_HISTORY_FORK_ERR)
    assert(#thread.list(ws.id) == 1)

    -- Fork while source is actively running with queued items; source must remain untouched.
    assert(thread.send(src.id, "HOLD:active"))
    assert(thread.send(src.id, "queued parent follow"))
    assert(thread.send(src.id, "queued parent steer", { steer = true }))
    table.insert(src.queue.system, { id = "sys-parent", text = "parent sys" })
    assert(src.status == "running")

    local child = assert(thread.fork(src.id))
    assert(child.id ~= src.id)
    assert(child.origin == "fork")
    assert(child.parent_id == src.id)
    assert(#child.parent_ids == 1 and child.parent_ids[1] == src.id)
    assert(child.fork_entry_id == leaf_before)
    assert(#child.entry_lineage == 1)
    assert(child.entry_lineage[1].thread_id == src.id)
    assert(child.entry_lineage[1].entry_id == leaf_before)

    assert(child.backend_session_id ~= nil and child.backend_session_id ~= src_session_id)
    assert(child.session_file ~= nil and child.session_file ~= src_session_file)
    assert(vim.fn.filereadable(child.session_file) == 1)
    local child_header = vim.json.decode(vim.fn.readfile(child.session_file, "", 1)[1])
    assert(child_header.parentSession == src_session_file)

    assert(#child.messages == 4)
    for _, msg in ipairs(child.messages) do
      assert(msg.session_file == child.session_file, "dedup key must use child session_file")
    end
    assert(#child.queue.steering == 0 and #child.queue.follow_up == 0 and #child.queue.system == 0)
    assert(child.status == "idle")
    local child_client = thread.get_client(child.id)
    assert(child_client ~= nil and child_client ~= src_client and child_client:is_alive())

    -- Source's live run, client, session, and queues must be 100% untouched.
    assert(src.status == "running")
    assert(thread.get_client(src.id) == src_client)
    assert(src.backend_session_id == src_session_id)
    assert(src.session_file == src_session_file)
    assert(#src.queue.follow_up == 1 and #src.queue.steering == 1 and #src.queue.system == 1)
    assert(thread.stop(src.id))

    -- Child can immediately continue chatting and fork a grandchild with chained lineage.
    assert(thread.send(child.id, "child follow prompt"))
    wait_idle(child, 6)
    local grandchild = assert(thread.fork(child.id))
    assert(grandchild.parent_id == child.id)
    assert(#grandchild.entry_lineage == 2)
    assert(
      grandchild.entry_lineage[1].thread_id == src.id
        and grandchild.entry_lineage[1].entry_id == leaf_before
    )
    assert(
      grandchild.entry_lineage[2].thread_id == child.id
        and grandchild.entry_lineage[2].entry_id == child.leaf_entry_id
    )
  end)
end)

test("post-fork sends, queues, drafts, and model/thinking changes are fully isolated", function()
  with_workspace("fork-isolation", function(ws)
    local thread = require("pide.thread")

    local parent = assert(thread.create({
      ws_id = ws.id,
      title = "ParentIso",
      provider = "mock-provider",
      model = "mock-sonnet",
      thinking = "high",
    }))
    assert(thread.send(parent.id, "shared start"))
    wait_idle(parent, 2)
    local parent_disk_before = read_file(parent.session_file)

    local child = assert(thread.fork(parent.id))

    -- Mutate child: model, thinking, draft, prompt, and active queue.
    assert(thread.set_model(child.id, "openai", "gpt-5.2"))
    assert(thread.set_thinking(child.id, "low"))
    thread.update_draft(child.id, "child draft text")
    assert(thread.send(child.id, "only on child"))
    wait_idle(child, 4)

    -- Source session file must be byte-for-byte immutable while child runs!
    assert(read_file(parent.session_file) == parent_disk_before)
    assert(parent.model == "mock-sonnet" and parent.thinking == "high")
    assert(parent.composer_draft == "")
    assert(#parent.messages == 2)

    -- Enqueue on child and send separately on parent.
    assert(thread.send(child.id, "HOLD:child"))
    assert(thread.send(child.id, "child queued item"))
    assert(thread.set_thinking(parent.id, "medium"))
    assert(thread.send(parent.id, "only on parent"))
    wait_idle(parent, 4)

    assert(#parent.messages == 4 and parent.messages[3].text == "only on parent")
    assert(#parent.queue.follow_up == 0)
    assert(#child.queue.follow_up == 1 and child.status == "running")
    assert(child.model == "gpt-5.2" and child.thinking == "low")
    assert(parent.model == "mock-sonnet" and parent.thinking == "medium")
    assert(thread.stop(child.id))
  end)
end)

test(
  "restart reload from .pide/threads.json restores lineage and independent transcripts",
  function()
    local workspace = require("pide.workspace")
    local orig_cwd = vim.fn.getcwd()
    local repo = make_git_repo("fork-restart")

    local parent_id, child_id, grandchild_id, unmat_parent_id, unmat_child_id
    local expected_fork_entry_id, expected_child_leaf_id

    local ok, err = pcall(function()
      pide.setup({ agent = { command = { "python3", "-u", MOCK_PI } } })
      local ws = assert(workspace.open_default(repo, { silent = true }))
      local thread = require("pide.thread")

      local parent = assert(thread.create({ ws_id = ws.id, title = "PersistParent" }))
      assert(thread.send(parent.id, "common prefix"))
      wait_idle(parent, 2)
      expected_fork_entry_id = parent.leaf_entry_id

      local child = assert(thread.fork(parent.id, { title = "PersistChild" }))
      assert(thread.send(child.id, "child branch work"))
      wait_idle(child, 4)
      expected_child_leaf_id = child.leaf_entry_id

      local grandchild = assert(thread.fork(child.id, { title = "PersistGrandchild" }))
      assert(thread.send(parent.id, "parent branch work"))
      wait_idle(parent, 4)

      local unmat_parent = assert(thread.create({
        ws_id = ws.id,
        title = "UnmatParent",
        messages = { { role = "user", text = "offline note" } },
      }))
      local unmat_child = assert(thread.fork(unmat_parent.id, { title = "UnmatChild" }))

      parent_id = parent.id
      child_id = child.id
      grandchild_id = grandchild.id
      unmat_parent_id = unmat_parent.id
      unmat_child_id = unmat_child.id

      -- Simulate full Neovim restart by resetting all in-memory modules and closing storage.
      reset_all()
      cleanup_nvim(orig_cwd)

      pide.setup({ agent = { command = { "python3", "-u", MOCK_PI } } })
      local ws2 = assert(workspace.open_default(repo, { silent = true }))
      local thread2 = require("pide.thread")
      local restored = assert(thread2.restore_workspace(ws2))
      assert(#restored == 5)

      local r_parent = assert(thread2.get(parent_id))
      local r_child = assert(thread2.get(child_id))
      local r_grand = assert(thread2.get(grandchild_id))
      local r_unmat_child = assert(thread2.get(unmat_child_id))

      assert(r_parent.origin == "new" and r_parent.parent_id == nil)
      assert(#r_parent.messages == 4 and r_parent.messages[3].text == "parent branch work")

      assert(r_child.origin == "fork" and r_child.parent_id == parent_id)
      assert(r_child.fork_entry_id == expected_fork_entry_id)
      assert(#r_child.entry_lineage == 1 and r_child.entry_lineage[1].thread_id == parent_id)
      assert(r_child.entry_lineage[1].entry_id == expected_fork_entry_id)
      assert(#r_child.messages == 4 and r_child.messages[3].text == "child branch work")
      assert(r_child.session_file ~= r_parent.session_file)

      assert(r_grand.origin == "fork" and r_grand.parent_id == child_id)
      assert(r_grand.fork_entry_id == expected_child_leaf_id)
      assert(#r_grand.entry_lineage == 2)
      assert(r_grand.entry_lineage[1].thread_id == parent_id)
      assert(r_grand.entry_lineage[2].thread_id == child_id)
      assert(#r_grand.messages == 4)

      assert(r_unmat_child.origin == "fork" and r_unmat_child.parent_id == unmat_parent_id)
      assert(#r_unmat_child.messages == 1 and r_unmat_child.messages[1].text == "offline note")
    end)

    reset_all()
    cleanup_nvim(orig_cwd)
    vim.fn.delete(repo, "rf")
    if not ok then
      error(err)
    end
  end
)

test(
  "<leader>at Thread Tree previews, guards fork, forks ★, merges, and restores view",
  function()
    with_workspace("tree-ui", function(ws, repo)
      local keys = require("pide.keys")
      local nav = require("pide.nav")
      local tabline = require("pide.tabline")
      local thread = require("pide.thread")
      local thread_tree = require("pide.thread_tree")
      local view_stack = require("pide.view_stack")
      local views = require("pide.views")

      local notifications = {}
      local orig_notify = vim.notify
      vim.notify = function(msg, level)
        table.insert(notifications, { msg = tostring(msg), level = level })
      end

      local ok, err = pcall(function()
        vim.cmd("edit " .. vim.fn.fnameescape(repo .. "/app.lua"))
        local code_buf = vim.api.nvim_get_current_buf()
        vim.api.nvim_buf_set_lines(code_buf, 0, 1, false, { "local a = 42" })
        vim.api.nvim_win_set_cursor(0, { 3, 4 })
        assert(vim.bo[code_buf].modified == true)

        local root = assert(thread.create({ ws_id = ws.id, title = "RootBranch" }))
        assert(thread.send(root.id, "turn one"))
        wait_idle(root, 2)
        assert(thread.send(root.id, "turn two"))
        wait_idle(root, 4)

        local child_existing = assert(thread.fork(root.id, { title = "ExistingFork" }))

        -- Keep Left Nav dock open to ensure push_view never hijacks dock panels.
        local nav_panel = assert(nav.open_nav())
        vim.api.nvim_set_current_win(nav_panel.origin_win)
        local code_win = vim.api.nvim_get_current_win()

        -- Open Thread Tree via <leader>at.
        keys.arm_leader_seq()
        vim.api.nvim_feedkeys("t", "x", false)

        assert(view_stack.depth() == 1)
        local st = assert(thread_tree.current())
        local tree_buf = st.frame.buf
        local tree_win = st.frame.win
        assert(vim.api.nvim_get_current_win() == tree_win)
        assert(vim.api.nvim_buf_get_name(tree_buf):find("pide://tree/" .. root.id, 1, true))
        assert(vim.bo[tree_buf].buftype == "nofile")
        assert(vim.bo[tree_buf].bufhidden == "wipe")
        assert(vim.bo[tree_buf].swapfile == false)
        assert(vim.bo[tree_buf].modifiable == false)
        assert(vim.wo[tree_win].winfixbuf == true)
        assert(vim.wo[tree_win].cursorline == true)
        assert(vim.wo[tree_win].winbar:find("pide://tree/" .. root.id, 1, true))
        assert(
          vim.wo[tree_win].winbar:find(
            "j/k move · p preview · f fork · m merge · q back",
            1,
            true
          )
        )
        assert(vim.api.nvim_win_is_valid(nav_panel.win))
        assert(vim.api.nvim_win_get_buf(nav_panel.win) == nav_panel.buf)

        -- Phase 2 `s` Skill split must NEVER be bound on pide://tree/<id>.
        local s_map = vim.api.nvim_buf_call(tree_buf, function()
          return vim.fn.maparg("s", "n", false, true)
        end)
        assert(next(s_map) == nil, "Phase 2 's' key must NOT be bound on Thread Tree")

        local rendered = table.concat(vim.api.nvim_buf_get_lines(tree_buf, 0, -1, false), "\n")
        assert(rendered:find("★", 1, true) and rendered:find("RootBranch", 1, true))
        assert(rendered:find("ExistingFork", 1, true))
        assert(rendered:find("├─", 1, true) and rendered:find("└─", 1, true))
        assert(rendered:find("[history]", 1, true))

        -- Toggle inline preview with `p` and toggle off again.
        vim.api.nvim_feedkeys("p", "x", false)
        local with_preview = table.concat(vim.api.nvim_buf_get_lines(tree_buf, 0, -1, false), "\n")
        assert(with_preview:find("[preview]", 1, true))
        assert(with_preview:find("parent_id:", 1, true))
        assert(with_preview:find("turn two", 1, true))
        vim.api.nvim_feedkeys("p", "x", false)
        local without_preview =
          table.concat(vim.api.nvim_buf_get_lines(tree_buf, 0, -1, false), "\n")
        assert(not without_preview:find("[preview]", 1, true))

        -- Move with `j` to a historical node and then to a non-current Thread; `f` must guard both.
        local count_before = #thread.list(ws.id)
        vim.api.nvim_feedkeys("j", "x", false)
        notifications = {}
        vim.api.nvim_feedkeys("f", "x", false)
        assert(#thread.list(ws.id) == count_before, "historical-node fork must not create a Thread")
        local saw_phase1_warn = false
        for _, n in ipairs(notifications) do
          if n.msg:find("Phase 1", 1, true) and n.msg:find("Phase 2", 1, true) then
            saw_phase1_warn = true
          end
        end
        assert(saw_phase1_warn, "non-current history fork must display Phase-1 boundary warning")

        -- Navigate to the non-current child Thread node (`ExistingFork`); `f` must also refuse.
        local existing_row = assert(st.row_by_key["thread:" .. child_existing.id])
        vim.api.nvim_win_set_cursor(tree_win, { existing_row, 0 })
        notifications = {}
        vim.api.nvim_feedkeys("f", "x", false)
        assert(
          #thread.list(ws.id) == count_before,
          "non-current Thread fork must not create a Thread"
        )
        assert(#notifications >= 1 and notifications[1].msg:find("Phase 1", 1, true))

        -- Move back up with `k` and toggle preview on a historical node.
        vim.api.nvim_feedkeys("k", "x", false)
        vim.api.nvim_feedkeys("p", "x", false)
        local hist_preview = table.concat(vim.api.nvim_buf_get_lines(tree_buf, 0, -1, false), "\n")
        assert(hist_preview:find("[preview] historical", 1, true))
        vim.api.nvim_feedkeys("p", "x", false)

        -- Pressing `m` must invoke registered Merge hook.
        local merge_called = false
        keys.register_action("m", function()
          merge_called = true
        end)
        vim.api.nvim_feedkeys("m", "x", false)
        assert(merge_called == true, "`m` must trigger Merge hook")

        -- Stack a second special view (simulating #24 Merge over Thread Tree) and pop back.
        local stacked = view_stack.push_view({
          kind = "merge_stub",
          name = "pide://merge/stub",
          lines = { "Merge Preview" },
          winbar = " pide://merge/stub ",
        })
        assert(view_stack.depth() == 2)
        assert(vim.api.nvim_get_current_buf() == stacked.buf)
        assert(view_stack.pop_view())
        assert(view_stack.depth() == 1)
        assert(vim.api.nvim_get_current_buf() == tree_buf)
        assert(vim.wo[tree_win].winfixbuf == true)

        -- Pressing `q` pops Thread Tree and restores exact dirty code view & Left Nav.
        vim.api.nvim_feedkeys("q", "x", false)
        assert(view_stack.depth() == 0)
        assert(not vim.api.nvim_buf_is_valid(tree_buf))
        assert(vim.api.nvim_get_current_win() == code_win)
        assert(vim.api.nvim_get_current_buf() == code_buf)
        assert(vim.bo[code_buf].modified == true)
        local cur = vim.api.nvim_win_get_cursor(code_win)
        assert(cur[1] == 3 and cur[2] == 4, "exact code cursor must be restored")
        assert(vim.api.nvim_win_is_valid(nav_panel.win))
        nav.close_nav()

        -- Enter Thread Tree from Thread dual layout (focused on composer), verify `q` restores it.
        assert(tabline.open_thread(root.id))
        local layout = assert(views.current_thread_windows())
        vim.api.nvim_win_set_cursor(layout.twin, { 2, 0 })
        vim.api.nvim_set_current_win(layout.cwin)
        keys.dispatch_key("t")
        assert(view_stack.depth() == 1)
        vim.api.nvim_feedkeys("q", "x", false)
        assert(view_stack.depth() == 0)
        local restored_layout = assert(views.current_thread_windows())
        assert(vim.api.nvim_get_current_win() == restored_layout.cwin)
        assert(vim.api.nvim_win_get_cursor(restored_layout.twin)[1] == 2)

        -- Switching tabs directly while Tree is pushed clears view_stack without winfixbuf trap.
        keys.dispatch_key("t")
        assert(view_stack.depth() == 1)
        assert(tabline.activate_tab(1))
        assert(view_stack.depth() == 0)
        assert(vim.api.nvim_get_current_buf() == code_buf)

        -- Open Thread Tree on `★` current node and press `f` -> forks and opens child Thread tab!
        assert(tabline.open_thread(child_existing.id))
        keys.dispatch_key("t")
        assert(view_stack.depth() == 1)
        vim.api.nvim_feedkeys("f", "x", false)
        assert(view_stack.depth() == 0)
        local new_active_id = views.active_thread_id()
        assert(new_active_id ~= nil and new_active_id ~= child_existing.id)
        local forked_from_tree = assert(thread.get(new_active_id))
        assert(forked_from_tree.parent_id == child_existing.id)
        assert(forked_from_tree.origin == "fork")
      end)

      vim.notify = orig_notify
      if not ok then
        error(err)
      end
    end)
  end
)

test("Thread buffer f keymap and ⋯ menu Fork / Thread Tree work end-to-end", function()
  with_workspace("tree-actions-menu", function()
    local buffers = require("pide.buffers")
    local floats = require("pide.floats")
    local nav = require("pide.nav")
    local tabline = require("pide.tabline")
    local thread = require("pide.thread")
    local thread_tree = require("pide.thread_tree")
    local view_stack = require("pide.view_stack")
    local views = require("pide.views")

    local src = assert(tabline.open_thread())
    assert(thread.send(src.id, "menu fork test"))
    wait_idle(src, 2)
    buffers.set_composer_text(src.id, "copied draft")

    local layout = assert(views.current_thread_windows())
    vim.api.nvim_set_current_win(layout.twin)

    -- Normal `f` on pide://thread/<id> forks and opens child Thread tab with copied state.
    vim.api.nvim_feedkeys("f", "x", false)
    local child1_id = views.active_thread_id()
    assert(child1_id ~= nil and child1_id ~= src.id)
    local child1 = assert(thread.get(child1_id))
    assert(child1.parent_id == src.id and child1.origin == "fork")
    assert(child1.fork_entry_id == src.leaf_entry_id)
    assert(buffers.composer_text(child1.id) == "copied draft")
    local child1_bufs = assert(buffers.get_buffers(child1.id))
    local child1_text =
      table.concat(vim.api.nvim_buf_get_lines(child1_bufs.tbuf, 0, -1, false), "\n")
    assert(child1_text:find("menu fork test", 1, true))

    -- Left Nav immediately lists forked child Thread.
    local panel = assert(nav.open_nav())
    local nav_text = table.concat(vim.api.nvim_buf_get_lines(panel.buf, 0, -1, false), "\n")
    assert(nav_text:find(child1.title, 1, true))
    nav.close_nav()

    -- Open `⋯` menu via `.` on Thread buffer -> item #2 is Fork from current node.
    layout = assert(views.current_thread_windows())
    vim.api.nvim_set_current_win(layout.twin)
    vim.api.nvim_feedkeys(".", "x", false)
    local menu1 = assert(floats.active_floats()[1])
    menu1.move(1)
    menu1.confirm()
    local child2_id = views.active_thread_id()
    assert(child2_id ~= nil and child2_id ~= child1_id)
    local child2 = assert(thread.get(child2_id))
    assert(child2.parent_id == child1_id and child2.origin == "fork")

    -- Open `⋯` menu -> navigate to Thread Tree (item #7) and confirm.
    layout = assert(views.current_thread_windows())
    vim.api.nvim_set_current_win(layout.twin)
    vim.api.nvim_feedkeys(".", "x", false)
    local menu2 = assert(floats.active_floats()[1])
    for _ = 1, 6 do
      menu2.move(1)
    end
    menu2.confirm()
    assert(view_stack.depth() == 1)
    assert(thread_tree.current() ~= nil)
    assert(vim.api.nvim_buf_get_name(0):find("pide://tree/" .. child2_id, 1, true))

    -- `q` pops back to child2 dual layout.
    vim.api.nvim_feedkeys("q", "x", false)
    assert(view_stack.depth() == 0)
    assert(views.active_thread_id() == child2_id)
    assert(views.current_thread_windows() ~= nil)
  end)
end)

for _, t in ipairs(tests) do
  local ok, err = pcall(t.fn)
  if not ok then
    io.stderr:write(string.format("FAIL: %s\n%s\n", t.name, tostring(err)))
    vim.cmd("cquit 1")
  end
  print("PASS: " .. t.name)
end

print(string.format("thread tree & fork tests passed (%d/%d)", #tests, #tests))
vim.cmd("qall!")
