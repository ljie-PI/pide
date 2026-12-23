--- Shared PR test payload builders, dependency stubs, and UI helpers.
local tests_dir = vim.fn.fnamemodify(debug.getinfo(1, "S").source:gsub("^@", ""), ":p:h")
local helpers = dofile(tests_dir .. "/helpers.lua")

local M = {}

M.SHA_A = "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"
M.SHA_B = "bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb"
M.SHA_C = "cccccccccccccccccccccccccccccccccccccccc"
M.SHA_D = "dddddddddddddddddddddddddddddddddddddddd"

---@param repo string
---@param run_dir string
---@return string
function M.attach_bare_origin(repo, run_dir)
  local bare = run_dir .. "/origin.git"
  assert(vim.fn.mkdir(bare, "p") == 1, "failed to create bare remote")
  helpers.git(bare, "init", "--bare")
  helpers.git(repo, "remote", "add", "origin", bare)
  helpers.git(repo, "push", "-u", "origin", "main")
  return bare
end

---@param repo string
---@param filename string
---@param lines string[]
---@param message string
---@return string
function M.commit_file(repo, filename, lines, message)
  local full = repo .. "/" .. filename
  vim.fn.mkdir(vim.fn.fnamemodify(full, ":h"), "p")
  vim.fn.writefile(lines, full)
  helpers.git(repo, "add", filename)
  helpers.git(repo, "commit", "-m", message)
  return helpers.git(repo, "rev-parse", "HEAD")
end

---@param repo string
---@param branch string
---@param filename string
---@param lines string[]
---@param message string
---@return string
function M.commit_feature_file(repo, branch, filename, lines, message)
  helpers.git(repo, "checkout", "-b", branch)
  return M.commit_file(repo, filename, lines, message)
end

---@param args string[]|nil
---@param flag string
---@return boolean
function M.has_flag(args, flag)
  for _, item in ipairs(args or {}) do
    if item == flag then
      return true
    end
  end
  return false
end

---@param args string[]|nil
---@param flag string
---@return string|nil
function M.flag_value(args, flag)
  for i = 1, #(args or {}) - 1 do
    if args[i] == flag then
      return args[i + 1]
    end
  end
  return nil
end

---@param args string[]
---@return table<string, string>
function M.parse_gh_vars(args)
  local vars = {}
  local i = 1
  while i <= #args do
    if (args[i] == "-f" or args[i] == "-F") and args[i + 1] then
      local k, v = args[i + 1]:match("^([^=]+)=(.*)$")
      if k then
        vars[k] = v
      end
      i = i + 2
    elseif args[i] == "--hostname" and args[i + 1] then
      vars._hostname = args[i + 1]
      i = i + 2
    else
      i = i + 1
    end
  end
  return vars
end

---@param keys string
function M.feed_normal(keys)
  local term = vim.api.nvim_replace_termcodes(keys, true, false, true)
  vim.api.nvim_feedkeys(term, "xt", false)
end

---@param buf integer
---@param needle string
---@return integer|nil
function M.find_picker_row(buf, needle)
  for idx, line in ipairs(vim.api.nvim_buf_get_lines(buf, 0, -1, false)) do
    if line:find(needle, 1, true) then
      return idx
    end
  end
  return nil
end

---@param picker table
---@param needle string
function M.pick_line_matching(picker, needle)
  local row = M.find_picker_row(picker.buf, needle)
  assert(row ~= nil, "picker line not found: " .. needle)
  vim.api.nvim_win_set_cursor(picker.win, { row, 0 })
  picker.confirm()
end

---@param overrides? table
---@return string
function M.repo_view_json(overrides)
  local payload = {
    nameWithOwner = "pide-test/demo",
    defaultBranchRef = { name = "main" },
    url = "https://github.com/pide-test/demo",
  }
  for k, v in pairs(overrides or {}) do
    if v == "__OMIT__" then
      payload[k] = nil
    else
      payload[k] = v
    end
  end
  return vim.json.encode(payload)
end

---@param name string
---@param status string
---@param conclusion any
---@param overrides? table
---@return table
function M.check_run(name, status, conclusion, overrides)
  local item = {
    __typename = "CheckRun",
    name = name,
    workflowName = "CI",
    status = status,
    conclusion = conclusion,
    detailsUrl = "https://github.com/pide-test/demo/actions/runs/1",
  }
  for k, v in pairs(overrides or {}) do
    item[k] = v
  end
  return item
end

---@param overrides? table
---@return table
function M.pr_payload(overrides)
  local base = {
    number = 42,
    url = "https://github.com/pide-test/demo/pull/42",
    title = "Deliver feature",
    body = "PR description",
    state = "OPEN",
    isDraft = false,
    reviewDecision = "APPROVED",
    mergeable = "MERGEABLE",
    mergeStateStatus = "CLEAN",
    headRefName = "feat/demo",
    headRefOid = M.SHA_A,
    headRepository = { name = "demo" },
    headRepositoryOwner = { login = "pide-test" },
    isCrossRepository = false,
    baseRefName = "main",
    baseRefOid = M.SHA_B,
    mergedAt = vim.NIL,
    closedAt = vim.NIL,
    updatedAt = "2026-04-01T10:00:00Z",
    additions = 48,
    deletions = 12,
    changedFiles = 3,
    statusCheckRollup = {
      M.check_run("test", "COMPLETED", "SUCCESS"),
    },
    autoMergeRequest = vim.NIL,
  }
  for k, v in pairs(overrides or {}) do
    if v == "__OMIT__" then
      base[k] = nil
    else
      base[k] = v
    end
  end
  return base
end

---@param overrides? table
---@return string
function M.pr_json(overrides)
  return vim.json.encode(M.pr_payload(overrides))
end

---@param id string
---@param overrides? table
---@return table
function M.review_comment_node(id, overrides)
  local node = {
    id = id,
    databaseId = 101,
    body = "Please verify edge case",
    url = "https://github.com/pide-test/demo/pull/42#discussion_r101",
    path = "app.lua",
    line = 2,
    originalLine = 2,
    startLine = vim.NIL,
    originalStartLine = vim.NIL,
    diffHunk = "@@ -1,3 +1,3 @@\n local a = 1\n local b = 2",
    outdated = false,
    commit = { oid = M.SHA_A },
    originalCommit = { oid = M.SHA_A },
    author = { login = "reviewer" },
    replyTo = vim.NIL,
    createdAt = "2026-04-01T10:00:00Z",
    updatedAt = "2026-04-01T10:00:00Z",
  }
  for k, v in pairs(overrides or {}) do
    if v == "__OMIT__" then
      node[k] = nil
    else
      node[k] = v
    end
  end
  return node
end

---@param id string
---@param is_resolved any
---@param overrides? table
---@return table
function M.review_thread_node(id, is_resolved, overrides)
  overrides = overrides or {}
  local comments = overrides.comments
    or {
      pageInfo = {
        hasNextPage = overrides.comments_has_next == true,
        endCursor = overrides.comments_cursor or vim.NIL,
      },
      nodes = overrides.comment_nodes or { M.review_comment_node(id .. "-c1") },
    }
  local node = {
    id = id,
    isResolved = is_resolved,
    isOutdated = overrides.isOutdated == true,
    path = overrides.path or "app.lua",
    line = overrides.line ~= nil and overrides.line or 2,
    originalLine = overrides.originalLine ~= nil and overrides.originalLine or 2,
    startLine = overrides.startLine or vim.NIL,
    originalStartLine = overrides.originalStartLine or vim.NIL,
    diffSide = overrides.diffSide or "RIGHT",
    comments = comments,
  }
  return node
end

---@param threads? table[]
---@param opts? table
---@return string
function M.threads_graphql_json(threads, opts)
  opts = opts or {}
  local pr_obj = {
    number = opts.number or 42,
    url = opts.url or "https://github.com/pide-test/demo/pull/42",
    baseRefOid = opts.base_sha ~= nil and opts.base_sha or M.SHA_B,
  }
  if opts.omit_review_threads ~= true then
    pr_obj.reviewThreads = {
      pageInfo = {
        hasNextPage = opts.has_next_page == true,
        endCursor = opts.end_cursor or vim.NIL,
      },
      nodes = threads or {},
    }
  end
  local payload = {
    data = {
      repository = {
        pullRequest = pr_obj,
      },
    },
  }
  if opts.errors then
    payload.errors = opts.errors
  end
  return vim.json.encode(payload)
end

---@param thread_id string
---@param comment_nodes table[]
---@param opts? table
---@return string
function M.thread_replies_graphql_json(thread_id, comment_nodes, opts)
  opts = opts or {}
  local payload = {
    data = {
      node = {
        id = thread_id,
        isResolved = opts.is_resolved ~= nil and opts.is_resolved or false,
        isOutdated = opts.is_outdated == true,
        comments = {
          pageInfo = {
            hasNextPage = opts.has_next_page == true,
            endCursor = opts.end_cursor or vim.NIL,
          },
          nodes = comment_nodes or {},
        },
      },
    },
  }
  if opts.errors then
    payload.errors = opts.errors
  end
  return vim.json.encode(payload)
end

---@param id integer
---@param overrides? table
---@return table
function M.rest_comment(id, overrides)
  local item = {
    id = id,
    node_id = "PRRC_REST_" .. tostring(id),
    body = "REST review comment " .. tostring(id),
    path = "app.lua",
    line = 2,
    original_line = 2,
    side = "RIGHT",
    user = { login = "alice" },
    html_url = "https://github.com/pide-test/demo/pull/42#discussion_r" .. tostring(id),
  }
  for k, v in pairs(overrides or {}) do
    item[k] = v
  end
  return item
end

---@param name string
---@param sha string|nil
---@param protected any
---@return string
function M.branch_info_json(name, sha, protected)
  local payload = {
    name = name,
    commit = sha and { sha = sha } or nil,
  }
  if protected ~= "__OMIT__" then
    payload.protected = protected
  end
  return vim.json.encode(payload)
end

---@return table
function M.make_controllable_async_runner()
  local pending = {}
  local calls = 0
  local cancelled = 0
  local runner = function(args, opts, on_done)
    calls = calls + 1
    local req = {
      id = calls,
      args = vim.list_slice(args),
      opts = opts,
      cancelled = false,
      resolve = function(res)
        on_done(res)
      end,
    }
    table.insert(pending, req)
    return function()
      if not req.cancelled then
        req.cancelled = true
        cancelled = cancelled + 1
      end
    end
  end
  return {
    runner = runner,
    pending = pending,
    get_calls = function()
      return calls
    end,
    get_cancelled = function()
      return cancelled
    end,
  }
end

---@param cfg? table
---@return table
function M.make_gh_router(cfg)
  cfg = cfg or {}
  local calls = {
    auth = 0,
    repo_view = 0,
    view = 0,
    checks = 0,
    graphql = 0,
    branch_info = 0,
    pr_list = 0,
    ready = {},
    merge = {},
    reopen = {},
    edit = {},
    create = {},
    delete_branch = {},
    run_view = {},
  }

  local function gh_runner(args, opts)
    if args[1] == "auth" and args[2] == "status" then
      calls.auth = calls.auth + 1
      if type(cfg.on_auth) == "function" then
        return cfg.on_auth(calls.auth, args, opts)
      end
      return { ok = true, code = 0, stdout = "Logged in to github.com", stderr = "" }
    end
    if args[1] == "repo" and args[2] == "view" then
      calls.repo_view = calls.repo_view + 1
      if type(cfg.on_repo_view) == "function" then
        return cfg.on_repo_view(calls.repo_view, args, opts)
      end
      local repo_name = cfg.repo_name or "pide-test/demo"
      return {
        ok = true,
        code = 0,
        stdout = M.repo_view_json({
          nameWithOwner = repo_name,
          defaultBranchRef = { name = cfg.default_branch or "main" },
          url = "https://github.com/" .. repo_name,
        }),
        stderr = "",
      }
    end
    if args[1] == "pr" and args[2] == "view" then
      calls.view = calls.view + 1
      if type(cfg.on_view) == "function" then
        return cfg.on_view(calls.view, args, opts)
      end
      return { ok = true, code = 0, stdout = M.pr_json(cfg.pr), stderr = "" }
    end
    if args[1] == "pr" and args[2] == "checks" then
      calls.checks = calls.checks + 1
      if type(cfg.on_checks) == "function" then
        return cfg.on_checks(calls.checks, args, opts)
      end
      return { ok = false, code = 1, stdout = "", stderr = "checks unavailable" }
    end
    if args[1] == "api" and args[2] == "graphql" then
      calls.graphql = calls.graphql + 1
      if type(cfg.on_graphql) == "function" then
        return cfg.on_graphql(calls.graphql, args, opts)
      end
      return {
        ok = true,
        code = 0,
        stdout = M.threads_graphql_json(cfg.threads or {}, cfg.threads_opts),
        stderr = "",
      }
    end
    if args[1] == "pr" and args[2] == "ready" then
      table.insert(calls.ready, { args = vim.list_slice(args), opts = opts })
      if type(cfg.on_ready) == "function" then
        return cfg.on_ready(#calls.ready, args, opts)
      end
      return { ok = true, code = 0, stdout = "Pull request #42 is marked as ready", stderr = "" }
    end
    if args[1] == "pr" and args[2] == "merge" then
      table.insert(calls.merge, { args = vim.list_slice(args), opts = opts })
      if type(cfg.on_merge) == "function" then
        return cfg.on_merge(#calls.merge, args, opts)
      end
      return { ok = true, code = 0, stdout = "Merged pull request #42", stderr = "" }
    end
    if args[1] == "pr" and args[2] == "reopen" then
      table.insert(calls.reopen, { args = vim.list_slice(args), opts = opts })
      if type(cfg.on_reopen) == "function" then
        return cfg.on_reopen(#calls.reopen, args, opts)
      end
      return { ok = true, code = 0, stdout = "Reopened pull request #42", stderr = "" }
    end
    if args[1] == "pr" and args[2] == "edit" then
      table.insert(calls.edit, { args = vim.list_slice(args), opts = opts })
      if type(cfg.on_edit) == "function" then
        return cfg.on_edit(#calls.edit, args, opts)
      end
      return {
        ok = true,
        code = 0,
        stdout = "https://github.com/pide-test/demo/pull/42\n",
        stderr = "",
      }
    end
    if args[1] == "pr" and args[2] == "create" then
      table.insert(calls.create, { args = vim.list_slice(args), opts = opts })
      if type(cfg.on_create) == "function" then
        return cfg.on_create(#calls.create, args, opts)
      end
      return {
        ok = true,
        code = 0,
        stdout = "https://github.com/pide-test/demo/pull/42\n",
        stderr = "",
      }
    end
    if args[1] == "api" and type(args[2]) == "string" and args[2]:find("/branches/", 1, true) then
      calls.branch_info = calls.branch_info + 1
      if type(cfg.on_branch_info) == "function" then
        return cfg.on_branch_info(calls.branch_info, args, opts)
      end
      local sha = cfg.remote_branch_sha or (cfg.pr and cfg.pr.headRefOid) or M.SHA_A
      local prot = cfg.branch_protected
      if prot == nil then
        prot = false
      end
      return {
        ok = true,
        code = 0,
        stdout = M.branch_info_json(cfg.branch_name or "feat/demo", sha, prot),
        stderr = "",
      }
    end
    if args[1] == "pr" and args[2] == "list" then
      calls.pr_list = calls.pr_list + 1
      if type(cfg.on_pr_list) == "function" then
        return cfg.on_pr_list(calls.pr_list, args, opts)
      end
      return { ok = true, code = 0, stdout = vim.json.encode(cfg.open_prs or {}), stderr = "" }
    end
    if args[1] == "run" and args[2] == "view" then
      table.insert(calls.run_view, { args = vim.list_slice(args), opts = opts })
      if type(cfg.on_run_view) == "function" then
        return cfg.on_run_view(#calls.run_view, args, opts)
      end
      return { ok = true, code = 0, stdout = "job\tStep\tFAIL", stderr = "" }
    end
    return {
      ok = false,
      code = 1,
      stdout = "",
      stderr = "unexpected gh args: " .. table.concat(args, " "),
    }
  end

  local function delete_runner(args, opts)
    table.insert(calls.delete_branch, { args = vim.list_slice(args), opts = opts })
    if type(cfg.on_delete_branch) == "function" then
      return cfg.on_delete_branch(#calls.delete_branch, args, opts)
    end
    return { ok = true, code = 0, stdout = "", stderr = "" }
  end

  return {
    calls = calls,
    gh_runner = gh_runner,
    delete_runner = delete_runner,
  }
end

---@param patches table[] list of { tbl, key, val }
---@param fn fun()
function M.with_stubs(patches, fn)
  local saved = {}
  for i, p in ipairs(patches) do
    saved[i] = { tbl = p[1], key = p[2], orig = p[1][p[2]] }
    p[1][p[2]] = p[3]
  end
  local ok, err = pcall(fn)
  local steps = {}
  for i = #saved, 1, -1 do
    local s = saved[i]
    table.insert(steps, {
      label = "restore stub " .. tostring(s.key),
      fn = function()
        s.tbl[s.key] = s.orig
      end,
    })
  end
  helpers.finalize(ok, err, steps)
end

---@param overrides? table
---@return table
function M.make_fake_ws(overrides)
  local util = require("pide.util")
  local default_root = util.is_windows() and "C:/fake/repo" or "/fake/repo"
  local raw_root = (overrides and overrides.root) or default_root
  local root = util.normalize_path(raw_root)
  local ws = {
    id = "ws-unit-1",
    name = "demo",
    root = root,
    project_id = root,
    branch = "feat/demo",
    base_ref = nil,
    archived = false,
    store = { closed = false },
  }
  for k, v in pairs(overrides or {}) do
    if k ~= "root" then
      ws[k] = v
    end
  end
  if ws.project_id then
    ws.project_id = util.normalize_path(ws.project_id)
  end
  return ws
end

---@param opts? table
---@return string
function M.porcelain_v2(opts)
  opts = opts or {}
  local lines = {}
  local oid = opts.unborn and "(initial)" or (opts.head_sha or M.SHA_A)
  table.insert(lines, "# branch.oid " .. oid)
  local head = opts.detached and "(detached)" or (opts.branch or "feat/demo")
  table.insert(lines, "# branch.head " .. head)
  if opts.upstream then
    table.insert(lines, "# branch.upstream " .. opts.upstream)
  end
  if opts.ahead ~= nil or opts.behind ~= nil then
    table.insert(lines, string.format("# branch.ab +%d -%d", opts.ahead or 0, opts.behind or 0))
  end
  for _, entry in ipairs(opts.dirty_lines or {}) do
    table.insert(lines, entry)
  end
  return table.concat(lines, "\n") .. "\n"
end

---@param opts? table
---@param fn fun(env: table)
function M.with_unit_env(opts, fn)
  opts = opts or {}
  local comments = require("pide.comments")
  local pr = require("pide.pr")
  local pr_preflight = require("pide.pr.preflight")
  local util = require("pide.util")
  local workspace = require("pide.workspace")

  local ws = nil
  if opts.ws ~= false then
    ws = M.make_fake_ws(opts.ws)
  end
  local ws_list = opts.ws_list or (ws and { ws } or {})
  local ws_by_id = {}
  for _, item in ipairs(ws_list) do
    ws_by_id[item.id] = item
  end
  if ws then
    ws_by_id[ws.id] = ws
  end

  local branch = ws and ws.branch or "feat/demo"
  if opts.branch == false then
    branch = nil
  elseif opts.branch ~= nil then
    branch = opts.branch
  end

  local head_sha = M.SHA_A
  if opts.head_sha == false then
    head_sha = nil
  elseif opts.head_sha ~= nil then
    head_sha = opts.head_sha
  end

  local remote_url = "https://github.com/pide-test/demo.git"
  if opts.remote_url == false then
    remote_url = nil
  elseif opts.remote_url ~= nil then
    remote_url = opts.remote_url
  end

  local remote_default_branch = "main"
  if opts.remote_default_branch == false then
    remote_default_branch = nil
  elseif opts.remote_default_branch ~= nil then
    remote_default_branch = opts.remote_default_branch
  end

  local state = {
    ws = ws,
    branch = branch,
    head_sha = head_sha,
    remote = opts.remote or "origin",
    remote_url = remote_url,
    push_url = opts.push_url,
    dirty = opts.dirty == true,
    upstream = opts.upstream,
    unpushed = opts.unpushed,
    remote_default_branch = remote_default_branch,
    worktree_list = opts.worktree_list,
    comments_index_state = opts.comments_index_state or "ok",
    comments_index_err = opts.comments_index_err,
    local_comments = opts.local_comments or {},
  }

  local function default_git_raw(cwd, args)
    if type(opts.git_raw) == "function" then
      local custom = opts.git_raw(cwd, args, state)
      if custom ~= nil then
        return custom
      end
    end
    if args[1] == "-c" and args[3] == "status" then
      return {
        ok = true,
        code = 0,
        stdout = M.porcelain_v2({
          head_sha = state.head_sha,
          unborn = state.head_sha == nil,
          branch = state.branch,
          detached = state.branch == nil or state.branch == "HEAD",
          upstream = state.upstream,
          ahead = state.upstream and (state.unpushed or 0) or nil,
          behind = state.upstream and 0 or nil,
          dirty_lines = state.dirty and { "1 .M N... 100644 100644 100644 0 0 app.lua" } or nil,
        }),
        stderr = "",
      }
    end
    if args[1] == "symbolic-ref" and args[4] == "refs/remotes/" .. state.remote .. "/HEAD" then
      if state.remote_default_branch then
        return {
          ok = true,
          code = 0,
          stdout = state.remote .. "/" .. state.remote_default_branch .. "\n",
          stderr = "",
        }
      end
      return { ok = false, code = 1, stdout = "", stderr = "" }
    end
    if args[1] == "worktree" and args[2] == "list" then
      if state.worktree_list ~= nil then
        return state.worktree_list
      end
      local wt_out = ""
      if state.ws then
        wt_out = string.format(
          "worktree %s\nHEAD %s\nbranch refs/heads/%s\n\n",
          state.ws.root,
          state.head_sha or M.SHA_A,
          state.branch or "main"
        )
      end
      return { ok = true, code = 0, stdout = wt_out, stderr = "" }
    end
    return {
      ok = false,
      code = 1,
      stdout = "",
      stderr = "unhandled git_raw: " .. table.concat(args, " "),
    }
  end

  local function default_run_git(cwd, args)
    if type(opts.run_git) == "function" then
      local handled, out, err = opts.run_git(cwd, args, state)
      if handled then
        return out, err
      end
    end
    if args[1] == "rev-parse" and args[2] == "HEAD" and args[3] == "--abbrev-ref" then
      if not state.head_sha then
        return nil, "no head"
      end
      return state.head_sha .. "\n" .. (state.branch or "HEAD") .. "\n", nil
    end
    if args[1] == "rev-parse" and args[2] == "HEAD" and #args == 2 then
      return state.head_sha and (state.head_sha .. "\n") or nil, nil
    end
    if args[1] == "symbolic-ref" and args[4] == "HEAD" then
      if state.branch and state.branch ~= "HEAD" then
        return state.branch .. "\n", nil
      end
      return nil, "detached"
    end
    if args[1] == "config" and args[2] == "--get-regexp" then
      local lines = {}
      if state.remote and state.remote_url and state.remote_url ~= "" then
        table.insert(lines, string.format("remote.%s.url %s", state.remote, state.remote_url))
      end
      if state.remote and state.push_url and state.push_url ~= "" then
        table.insert(lines, string.format("remote.%s.pushurl %s", state.remote, state.push_url))
      end
      return table.concat(lines, "\n") .. (#lines > 0 and "\n" or ""), nil
    end
    if args[1] == "remote" and args[2] == "get-url" then
      local url = args[3] == "--push" and (state.push_url or state.remote_url) or state.remote_url
      return url and (url .. "\n") or nil, nil
    end
    if args[1] == "remote" and #args == 1 then
      return (state.remote or "origin") .. "\n", nil
    end
    return nil, "unhandled run_git: " .. table.concat(args, " ")
  end

  local function fake_read_git_remote(_, _, explicit_remote)
    local r = util.non_empty(explicit_remote) or state.remote
    return r, state.remote_url ~= "" and state.remote_url or nil
  end

  local function fake_resolve(ws_id, resolve_opts)
    resolve_opts = resolve_opts or {}
    if ws_id ~= nil then
      local found = ws_by_id[ws_id]
      if not found then
        return nil, "workspace not found: " .. tostring(ws_id)
      end
      if found.archived and not resolve_opts.allow_archived then
        return nil, "workspace is archived"
      end
      return found, nil
    end
    if not state.ws then
      return nil, "no active workspace"
    end
    return state.ws, nil
  end

  local function fake_get(ws_id)
    return ws_by_id[ws_id]
  end

  local function fake_current()
    return state.ws
  end

  local function fake_list()
    return ws_list
  end

  local function fake_index_state()
    return state.comments_index_state, state.comments_index_err
  end

  local function fake_comments_list()
    return state.local_comments
  end

  pr.reset()
  local patches = {
    { workspace, "resolve", fake_resolve },
    { workspace, "get", fake_get },
    { workspace, "current", fake_current },
    { workspace, "list", fake_list },
    { util, "run_git", default_run_git },
    { util, "read_git_remote", fake_read_git_remote },
    { pr_preflight, "run_git_raw", default_git_raw },
    { comments, "index_state", fake_index_state },
    { comments, "list", fake_comments_list },
  }

  local ok, err = pcall(M.with_stubs, patches, function()
    fn({
      ws = state.ws,
      ws_by_id = ws_by_id,
      state = state,
    })
  end)
  helpers.finalize(ok, err, {
    {
      label = "reset pr modules",
      fn = pr.reset,
    },
  })
end

return M
