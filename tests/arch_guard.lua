--- Static architecture guard engine (Rules 1-3, 4a, 4b) and audit helpers.
local M = {}

local DOMAINS = { "workspace", "thread", "ui", "comments", "review", "merge" }

local ALLOWED_VLUA_FACADES = {
  ["pide.ui"] = true,
  ["pide.review"] = true,
  ["pide.comments"] = true,
}

-- Bounded ADR white-box unit-test allowlist (Plan §3.5).
local WHITEBOX_TEST_ALLOWLIST = {
  ["tests/test_workspace.lua"] = {
    ["pide.workspace.storage"] = true,
    ["pide.workspace.mount"] = true,
    ["pide.workspace.lock"] = true,
    ["pide.workspace.buffer_guard"] = true,
  },
  ["tests/test_agent.lua"] = {
    ["pide.thread.transport_pi"] = true,
  },
}

local DOMAIN_RANK = {
  L0 = 0,
  workspace = 10,
  thread = 11,
  ui = 20,
  comments = 21,
  review = 30,
  merge = 30,
  L4 = 40,
}

local function entry(domain, role, is_internal)
  return { domain = domain, role = role, is_internal = is_internal }
end

local FLAT_ALIASES = {
  ["pide.config"] = entry("L0", "config", false),
  ["pide.lifecycle"] = entry("L0", "lifecycle", false),
  ["pide.process"] = entry("L0", "process", false),
  ["pide.util"] = entry("L0", "util", false),
  ["pide"] = entry("L4", "init", false),
  ["pide.init"] = entry("L4", "init", false),
  ["pide.keys"] = entry("L4", "keys", false),
  ["pide.menus"] = entry("L4", "menus", false),
  ["pide.health"] = entry("L4", "health", false),
  ["plugin.pide"] = entry("L4", "plugin", false),
  ["pide.workspace"] = entry("workspace", "init", false),
  ["pide.workspace_source"] = entry("workspace", "source", true),
  ["pide.storage"] = entry("workspace", "storage", true),
  ["pide.lock"] = entry("workspace", "lock", true),
  ["pide.fs"] = entry("workspace", "fs", true),
  ["pide.mount"] = entry("workspace", "mount", true),
  ["pide.buffer_guard"] = entry("workspace", "buffer_guard", true),
  ["pide.thread"] = entry("thread", "init", false),
  ["pide.thread_runtime"] = entry("thread", "runtime", true),
  ["pide.thread_store"] = entry("thread", "store", true),
  ["pide.thread_queue"] = entry("thread", "queue", true),
  ["pide.thread_fork"] = entry("thread", "fork", true),
  ["pide.transcript"] = entry("thread", "transcript", true),
  ["pide.transcript_format"] = entry("thread", "transcript_format", true),
  ["pide.agent"] = entry("thread", "transport_pi", true),
  ["pide.ui"] = entry("ui", "init", false),
  ["pide.ui_actions"] = entry("ui", "actions", true),
  ["pide.tab_session"] = entry("ui", "tab_session", true),
  ["pide.tabline"] = entry("ui", "tabline", true),
  ["pide.views"] = entry("ui", "views", true),
  ["pide.view_stack"] = entry("ui", "view_stack", true),
  ["pide.buffers"] = entry("ui", "buffers", true),
  ["pide.nav"] = entry("ui", "nav", true),
  ["pide.floats"] = entry("ui", "floats", true),
  ["pide.send_keys"] = entry("ui", "send_keys", true),
  ["pide.selection_ask"] = entry("ui", "selection_ask", true),
  ["pide.thread_actions"] = entry("ui", "thread_actions", true),
  ["pide.thread_tree"] = entry("ui", "thread_tree", true),
  ["pide.citations"] = entry("ui", "citations", true),
  ["pide.comments"] = entry("comments", "init", false),
  ["pide.comment_state"] = entry("comments", "state", true),
  ["pide.comment_store"] = entry("comments", "store", true),
  ["pide.comment_relocate"] = entry("comments", "relocate", true),
  ["pide.comment_dispatch"] = entry("comments", "dispatch", true),
  ["pide.comment_protocol"] = entry("comments", "protocol", true),
  ["pide.comment_anchors"] = entry("comments", "anchors", true),
  ["pide.comment_dock"] = entry("comments", "dock", true),
  ["pide.comment_dock_format"] = entry("comments", "dock_format", true),
  ["pide.comment_float"] = entry("comments", "float", true),
  ["pide.comment_format"] = entry("comments", "format", true),
  ["pide.review"] = entry("review", "init", false),
  ["pide.review_session"] = entry("review", "session", true),
  ["pide.review_layout"] = entry("review", "layout", true),
  ["pide.review_diff"] = entry("review", "diff", true),
  ["pide.review_format"] = entry("review", "format", true),
  ["pide.merge"] = entry("merge", "init", false),
  ["pide.merge_core"] = entry("merge", "core", true),
  ["pide.merge_collect"] = entry("merge", "collect", true),
  ["pide.merge_format"] = entry("merge", "format", true),
  ["pide.merge_summary"] = entry("merge", "synthesizer", true),
  ["pide.merge_wizard"] = entry("merge", "wizard", true),
  ["pide.merge_wizard_format"] = entry("merge", "wizard_format", true),
}

local function set_of(list)
  local out = {}
  for _, item in ipairs(list) do
    out[item] = true
  end
  return out
end

-- Exact Rule 4b intra-domain allowed edges matching Plan §3.4.
local ALLOWED_INTRA_EDGES = {
  workspace = {
    init = set_of({ "storage", "buffer_guard", "source" }),
    storage = set_of({ "lock", "mount", "fs" }),
    lock = set_of({ "fs" }),
    mount = set_of({ "fs" }),
    buffer_guard = set_of({ "fs" }),
    source = set_of({ "fs" }),
    fs = {},
  },
  thread = {
    init = set_of({
      "fork",
      "runtime",
      "queue",
      "store",
      "transcript",
      "transcript_format",
      "transport_pi",
    }),
    fork = set_of({ "transport_pi", "store", "transcript" }),
    runtime = set_of({ "transport_pi", "queue", "store", "transcript" }),
    transcript_format = set_of({ "transcript" }),
    queue = {},
    store = {},
    transcript = {},
    transport_pi = {},
  },
  comments = {
    init = set_of({ "dock", "float", "anchors", "dispatch", "relocate", "state" }),
    dock = set_of({ "dispatch", "float", "dock_format", "state" }),
    dock_format = set_of({ "format" }),
    float = set_of({ "format", "state" }),
    anchors = set_of({ "state" }),
    dispatch = set_of({ "relocate", "protocol", "state" }),
    protocol = set_of({ "format" }),
    relocate = set_of({ "state" }),
    state = set_of({ "store" }),
    store = {},
    format = {},
  },
  ui = {
    init = set_of({
      "actions",
      "thread_tree",
      "selection_ask",
      "nav",
      "tabline",
      "view_stack",
      "views",
      "buffers",
      "floats",
      "send_keys",
      "citations",
      "tab_session",
    }),
    thread_tree = set_of({ "view_stack", "tabline", "actions" }),
    view_stack = set_of({ "nav", "tabline", "views", "tab_session" }),
    nav = set_of({ "tabline", "views", "buffers", "tab_session" }),
    selection_ask = set_of({ "floats", "tabline", "views" }),
    tabline = set_of({ "thread_actions", "views", "tab_session", "actions" }),
    thread_actions = set_of({ "views", "buffers", "citations", "send_keys", "actions" }),
    views = set_of({ "buffers", "send_keys", "tab_session", "actions" }),
    floats = set_of({ "tab_session" }),
    buffers = {},
    send_keys = {},
    citations = {},
    tab_session = {},
    actions = {},
  },
  review = {
    init = set_of({ "session", "diff" }),
    session = set_of({ "diff" }),
    diff = {},
  },
  merge = {
    init = set_of({ "wizard", "core", "format" }),
    wizard = set_of({ "core", "wizard_format" }),
    core = set_of({ "synthesizer", "collect", "format" }),
    synthesizer = set_of({ "format" }),
    collect = {},
    format = {},
    wizard_format = {},
  },
}

local DOMAIN_RULE_4B_SENTINELS = {
  workspace = { "lua/pide/workspace_source.lua", "lua/pide/workspace/init.lua" },
  thread = { "lua/pide/thread/init.lua" },
  ui = { "lua/pide/ui/init.lua" },
  comments = { "lua/pide/comment_state.lua", "lua/pide/comments/init.lua" },
  review = { "lua/pide/review_session.lua", "lua/pide/review/init.lua" },
  merge = { "lua/pide/merge_core.lua", "lua/pide/merge/init.lua" },
}

-- Domains whose flat layout already forbids sub -> init requires prior to Rule 4b activation.
local FLAT_NO_SUB_TO_INIT = { workspace = true, thread = true, ui = true, review = true }

local STATE_SCOPE_OWNERSHIP = {
  "workspace: workspaces registry, tabs_by_ws/active_idx_by_ws (in ui/tabline)",
  "tabpage: views/view_stack/nav/floats private tables coordinated via ui/tab_session",
  "review: active_reviews[tab] in review/session + domain diffopt in review/init",
  "comments: store_by_ws, in_flight, open_review_comment in comments/state",
  "thread: threads_by_id, queues, transport handles in thread/{init,runtime,queue}",
}

---@class PideArchModule
---@field module string
---@field domain string
---@field role string
---@field is_internal boolean
---@field rank integer

---@class PideArchCheckOpts
---@field assert_all_closed? boolean
---@field layer_allowlist? table<string, boolean>
---@field intra_cycle_allowlist? table<string, boolean>

local function canonicalize_module(mod)
  if mod == "pide.init" then
    return "pide"
  end
  return mod:match("^(pide%.[a-z_]+)%.init$") or mod
end

---@param mod string|nil
---@return PideArchModule|nil
function M.classify_module(mod)
  if type(mod) ~= "string" then
    return nil
  end
  local canon = canonicalize_module(mod)
  local flat = FLAT_ALIASES[canon]
  if flat then
    return {
      module = canon,
      domain = flat.domain,
      role = flat.role,
      is_internal = flat.is_internal,
      rank = DOMAIN_RANK[flat.domain],
    }
  end
  local domain, sub = canon:match("^pide%.([a-z_]+)%.([a-z0-9_.]+)$")
  if domain and DOMAIN_RANK[domain] and ALLOWED_INTRA_EDGES[domain] then
    return {
      module = canon,
      domain = domain,
      role = sub,
      is_internal = true,
      rank = DOMAIN_RANK[domain],
    }
  end
  return nil
end

---@param rel_path string
---@return string|nil
function M.path_to_module(rel_path)
  if rel_path == "plugin/pide.lua" then
    return "plugin.pide"
  end
  local inner = rel_path:match("^lua/(.*)%.lua$")
  if not inner then
    return nil
  end
  return canonicalize_module((inner:gsub("/", ".")))
end

local function is_pide_module(s)
  return type(s) == "string" and (s == "pide" or s:match("^pide%.[a-z0-9_.]+$") ~= nil)
end

local function unescape_lua_string(raw)
  return (raw:gsub("\\([\\\"'])", "%1"))
end

-- Tokenizes Lua while skipping comments so string interiors never false-positive as require().
local function tokenize_lua(src)
  local tokens = {}
  local len = #src
  local i = 1
  local line = 1

  while i <= len do
    local ch = src:sub(i, i)
    if ch == "\n" then
      line = line + 1
      i = i + 1
    elseif ch:match("%s") then
      i = i + 1
    elseif ch == "-" and src:sub(i, i + 1) == "--" then
      local eqs = src:match("^%[(=*)%[", i + 2)
      if eqs then
        local _, e = src:find("]" .. eqs .. "]", i + 4 + #eqs, true)
        local chunk = e and src:sub(i, e) or src:sub(i)
        line = line + select(2, chunk:gsub("\n", ""))
        i = e and (e + 1) or (len + 1)
      else
        i = src:find("\n", i + 2, true) or (len + 1)
      end
    elseif ch == '"' or ch == "'" then
      local start_line = line
      local j = i + 1
      while j <= len do
        local c = src:sub(j, j)
        if c == "\\" then
          j = j + 2
        elseif c == ch then
          break
        else
          if c == "\n" then
            line = line + 1
          end
          j = j + 1
        end
      end
      local inner = unescape_lua_string(src:sub(i + 1, math.min(j - 1, len)))
      table.insert(tokens, { kind = "str", val = inner, line = start_line })
      i = j + 1
    elseif ch == "[" and src:match("^%[(=*)%[", i) then
      local eqs = src:match("^%[(=*)%[", i)
      local start_line = line
      local content_start = i + 2 + #eqs
      local s, e = src:find("]" .. eqs .. "]", content_start, true)
      local inner = s and src:sub(content_start, s - 1) or src:sub(content_start)
      line = line + select(2, inner:gsub("\n", ""))
      table.insert(tokens, { kind = "str", val = inner, line = start_line })
      i = e and (e + 1) or (len + 1)
    elseif ch:match("[%a_]") then
      local _, e, ident = src:find("^([%a_][%w_]*)", i)
      table.insert(tokens, { kind = "ident", val = ident, line = line })
      i = e + 1
    else
      table.insert(tokens, { kind = "punct", val = ch, line = line })
      i = i + 1
    end
  end

  return tokens
end

local CALLBACK_HELPER_DELIMS = {
  click_seg = "(",
  module = "=",
}

---@param content string
---@return { lua_require: table[], vlua_callback: table[] }
function M.extract_refs(content)
  local tokens = tokenize_lua(content)
  local lua_reqs = {}
  local vlua_cbs = {}
  local has_vlua_template = false

  for idx, tok in ipairs(tokens) do
    if tok.kind == "ident" and tok.val == "require" then
      local prev = tokens[idx - 1]
      local is_member = prev and prev.kind == "punct" and (prev.val == "." or prev.val == ":")
      if not is_member then
        local nxt = tokens[idx + 1]
        local target
        if nxt and nxt.kind == "str" then
          target = nxt.val
        elseif
          nxt
          and nxt.kind == "punct"
          and nxt.val == "("
          and tokens[idx + 2]
          and tokens[idx + 2].kind == "str"
          and tokens[idx + 3]
          and tokens[idx + 3].kind == "punct"
          and tokens[idx + 3].val == ")"
        then
          target = tokens[idx + 2].val
        end
        if is_pide_module(target) then
          table.insert(lua_reqs, { target = target, line = tok.line })
        end
      end
    elseif tok.kind == "str" and tok.val:find("v:lua.require", 1, true) then
      has_vlua_template = true
      local p = 1
      while true do
        local s, e, target = tok.val:find("v:lua%.require%s*%(?%s*[\"'](pide[.%w_]*)[\"']", p)
        if not s then
          break
        end
        if is_pide_module(target) then
          table.insert(vlua_cbs, { target = target, line = tok.line })
        end
        p = e + 1
      end
    end
  end

  if has_vlua_template then
    for idx, tok in ipairs(tokens) do
      local expected_delim = tok.kind == "ident" and CALLBACK_HELPER_DELIMS[tok.val] or nil
      if expected_delim then
        local t1, t2 = tokens[idx + 1], tokens[idx + 2]
        if t1 and t1.kind == "punct" and t1.val == expected_delim and t2 and t2.kind == "str" then
          if is_pide_module(t2.val) then
            table.insert(vlua_cbs, { target = t2.val, line = t2.line })
          end
        end
      end
    end
  end

  return { lua_require = lua_reqs, vlua_callback = vlua_cbs }
end

local function list_repo_files(repo_root)
  local files = {}
  local function add_glob(pattern)
    local found = vim.fn.glob(repo_root .. "/" .. pattern, false, true)
    table.sort(found)
    for _, abs in ipairs(found) do
      if vim.fn.filereadable(abs) == 1 then
        local rel = abs:sub(#repo_root + 2)
        files[rel] = table.concat(vim.fn.readfile(abs), "\n")
      end
    end
  end
  add_glob("lua/pide/**/*.lua")
  add_glob("plugin/**/*.lua")
  add_glob("tests/**/*.lua")
  return files
end

local function sorted_keys(tbl)
  local keys = {}
  for k in pairs(tbl) do
    table.insert(keys, k)
  end
  table.sort(keys)
  return keys
end

local function add_err(ctx, fmt, ...)
  table.insert(ctx.errs, string.format(fmt, ...))
end

local function detect_cycles(nodes, edges_by_src)
  local indeg = {}
  for _, n in ipairs(nodes) do
    indeg[n] = 0
  end
  for src, dsts in pairs(edges_by_src) do
    if indeg[src] ~= nil then
      for dst in pairs(dsts) do
        if indeg[dst] ~= nil then
          indeg[dst] = indeg[dst] + 1
        end
      end
    end
  end

  local queue = {}
  for _, n in ipairs(nodes) do
    if indeg[n] == 0 then
      table.insert(queue, n)
    end
  end
  local visited, head = 0, 1
  while head <= #queue do
    local u = queue[head]
    head = head + 1
    visited = visited + 1
    for _, v in ipairs(sorted_keys(edges_by_src[u] or {})) do
      if indeg[v] ~= nil then
        indeg[v] = indeg[v] - 1
        if indeg[v] == 0 then
          table.insert(queue, v)
        end
      end
    end
  end

  if visited == #nodes then
    return nil
  end
  local cyclic = {}
  for _, n in ipairs(nodes) do
    if indeg[n] > 0 then
      table.insert(cyclic, n)
    end
  end
  return cyclic
end

local function check_vlua_target(ctx, rel, src, dst, line, allow_key)
  if ALLOWED_VLUA_FACADES[dst.module] then
    return
  end
  if ctx.layer_allow[allow_key] then
    ctx.seen_layer_allow[allow_key] = true
    return
  end
  -- Before a domain closes, its own internal flat callbacks remain temporarily allowed.
  if
    src.domain == dst.domain
    and ALLOWED_VLUA_FACADES["pide." .. dst.domain]
    and not ctx.closed_domains[dst.domain]
  then
    return
  end
  add_err(
    ctx,
    "[rule2] %s:%d vlua_callback target must be pide.{ui,review,comments}, got %s",
    rel,
    line,
    dst.module
  )
end

local function check_cross_domain_ref(ctx, rel, src, dst, kind, line)
  local allow_key = string.format("%s:%s->%s", kind, src.module, dst.module)
  local violates_layer = src.domain ~= "L4" and (dst.domain == "L4" or src.rank <= dst.rank)
  if violates_layer then
    if ctx.layer_allow[allow_key] then
      ctx.seen_layer_allow[allow_key] = true
    elseif dst.domain == "L4" then
      add_err(
        ctx,
        "[rule1] %s:%d (%s) %s -> L4 %s is forbidden",
        rel,
        line,
        kind,
        src.module,
        dst.module
      )
    else
      add_err(
        ctx,
        "[rule3] %s:%d (%s) %s(%s) -> %s(%s) violates DAG",
        rel,
        line,
        kind,
        src.module,
        src.domain,
        dst.module,
        dst.domain
      )
    end
  end
  if ctx.closed_domains[dst.domain] and dst.is_internal then
    add_err(
      ctx,
      "[rule2] %s:%d (%s) external access to closed %s internal %s",
      rel,
      line,
      kind,
      dst.domain,
      dst.module
    )
  end
  if kind == "vlua_callback" and not violates_layer then
    check_vlua_target(ctx, rel, src, dst, line, allow_key)
  end
end

local function check_intra_domain_ref(ctx, rel, src, dst, kind, line)
  if kind == "vlua_callback" then
    local allow_key = string.format("%s:%s->%s", kind, src.module, dst.module)
    check_vlua_target(ctx, rel, src, dst, line, allow_key)
    return
  end
  if src.module == dst.module then
    return
  end
  local forbid_sub_to_init = ctx.closed_domains[src.domain]
    or ctx.rule4b_active[src.domain]
    or FLAT_NO_SUB_TO_INIT[src.domain]
  if forbid_sub_to_init and src.is_internal and dst.role == "init" then
    add_err(
      ctx,
      "[rule4a] %s:%d internal %s must not lua_require facade %s",
      rel,
      line,
      src.module,
      dst.module
    )
  end
  local cycle_key = src.module .. "->" .. dst.module
  if ctx.cycle_allow[cycle_key] then
    ctx.seen_cycle_allow[cycle_key] = true
  else
    ctx.intra_edges[src.domain][src.module][dst.module] = true
  end
  if ctx.rule4b_active[src.domain] and ALLOWED_INTRA_EDGES[src.domain] then
    local allowed = ALLOWED_INTRA_EDGES[src.domain][src.role] or {}
    if not allowed[dst.role] then
      add_err(
        ctx,
        "[rule4b] %s:%d disallowed intra-%s edge %s -> %s",
        rel,
        line,
        src.domain,
        src.role,
        dst.role
      )
    end
  end
end

local function check_prod_file(ctx, rel, content)
  local src_mod = M.path_to_module(rel)
  local src = M.classify_module(src_mod)
  if not src then
    add_err(ctx, "[classify] unclassified prod file %s", rel)
    return
  end
  if ctx.closed_domains[src.domain] and rel:match("^lua/pide/[^/]+%.lua$") then
    add_err(ctx, "[rule2] leftover flat file %s for closed domain %s", rel, src.domain)
  end
  ctx.intra_nodes[src.domain] = ctx.intra_nodes[src.domain] or {}
  ctx.intra_nodes[src.domain][src.module] = true
  ctx.intra_edges[src.domain] = ctx.intra_edges[src.domain] or {}
  ctx.intra_edges[src.domain][src.module] = ctx.intra_edges[src.domain][src.module] or {}

  local refs = M.extract_refs(content)
  for _, kind in ipairs({ "lua_require", "vlua_callback" }) do
    for _, ref in ipairs(refs[kind]) do
      local dst = M.classify_module(ref.target)
      if not dst then
        add_err(ctx, "[classify] %s:%d unknown target %s", rel, ref.line, ref.target)
      elseif src.domain ~= dst.domain then
        check_cross_domain_ref(ctx, rel, src, dst, kind, ref.line)
      else
        check_intra_domain_ref(ctx, rel, src, dst, kind, ref.line)
      end
    end
  end
end

local function check_test_file(ctx, rel, content)
  local refs = M.extract_refs(content)
  local wb = WHITEBOX_TEST_ALLOWLIST[rel] or {}
  for _, kind in ipairs({ "lua_require", "vlua_callback" }) do
    for _, ref in ipairs(refs[kind]) do
      local dst = M.classify_module(ref.target)
      if dst and ctx.closed_domains[dst.domain] and dst.is_internal and not wb[dst.module] then
        add_err(
          ctx,
          "[rule2-test] %s:%d penetrates closed domain %s via %s",
          rel,
          ref.line,
          dst.domain,
          dst.module
        )
      end
    end
  end
end

---@param files table<string, string>
---@param opts? PideArchCheckOpts
---@return string[]
function M.check_snapshot(files, opts)
  opts = opts or {}
  local ctx = {
    errs = {},
    closed_domains = {},
    rule4b_active = {},
    layer_allow = opts.layer_allowlist or {},
    cycle_allow = opts.intra_cycle_allowlist or {},
    seen_layer_allow = {},
    seen_cycle_allow = {},
    intra_nodes = {},
    intra_edges = {},
  }

  for _, d in ipairs(DOMAINS) do
    if files["lua/pide/" .. d .. "/init.lua"] ~= nil then
      ctx.closed_domains[d] = true
    end
    for _, sentinel in ipairs(DOMAIN_RULE_4B_SENTINELS[d]) do
      if files[sentinel] ~= nil then
        ctx.rule4b_active[d] = true
        break
      end
    end
  end

  if opts.assert_all_closed then
    for _, d in ipairs(DOMAINS) do
      if not ctx.closed_domains[d] then
        add_err(ctx, "[closed] missing lua/pide/%s/init.lua", d)
      end
    end
    for _, k in ipairs(sorted_keys(ctx.layer_allow)) do
      add_err(ctx, "[ratchet] LEGACY_LAYER_ALLOWLIST must be empty: %s", k)
    end
    for _, k in ipairs(sorted_keys(ctx.cycle_allow)) do
      add_err(ctx, "[ratchet] LEGACY_INTRA_CYCLE_ALLOWLIST must be empty: %s", k)
    end
  end

  for _, rel in ipairs(sorted_keys(files)) do
    if vim.startswith(rel, "lua/") or vim.startswith(rel, "plugin/") then
      check_prod_file(ctx, rel, files[rel])
    elseif vim.startswith(rel, "tests/") then
      check_test_file(ctx, rel, files[rel])
    end
  end

  for _, d in ipairs(sorted_keys(ctx.intra_nodes)) do
    local cyclic = detect_cycles(sorted_keys(ctx.intra_nodes[d]), ctx.intra_edges[d] or {})
    if cyclic then
      add_err(ctx, "[rule4a] intra-domain cycle in %s: %s", d, table.concat(cyclic, ", "))
    end
  end

  for _, key in ipairs(sorted_keys(ctx.layer_allow)) do
    if not ctx.seen_layer_allow[key] then
      add_err(ctx, "[ratchet] stale entry in LEGACY_LAYER_ALLOWLIST: %s", key)
    end
  end
  for _, key in ipairs(sorted_keys(ctx.cycle_allow)) do
    if not ctx.seen_cycle_allow[key] then
      add_err(ctx, "[ratchet] stale entry in LEGACY_INTRA_CYCLE_ALLOWLIST: %s", key)
    end
  end

  return ctx.errs
end

---@param repo_root string
---@param opts? PideArchCheckOpts
function M.run_guard(repo_root, opts)
  local errs = M.check_snapshot(list_repo_files(repo_root), opts)
  if #errs > 0 then
    error("Architecture guard failed:\n  " .. table.concat(errs, "\n  "))
  end
end

function M.run_self_tests()
  local sample = table.concat({
    '-- local ignored = require("pide.menus")',
    "--[[ local also_ignored = require('pide.keys') ]]",
    "local text = 'require(\"pide.health\")'",
    'local a = require("pide")',
    "local b = require 'pide.util'",
    'local function delayed() return require("pide.tabline") end',
    "local s = \"%!v:lua.require'pide.ui'._render_tabline()\"",
    'local esc = "%0@v:lua.require(\\"pide.menus\\").go@x%X"',
    "local bad_prefix = \"%0@v:lua.require'pide_extra'.go@x%X\"",
    "local c = click_seg(",
    '  "pide.menus",',
    '  "_open_more_menu"',
    ")",
    'local h = { module = "pide.review" }',
  }, "\n")
  local refs = M.extract_refs(sample)
  local req_set, cb_set = {}, {}
  for _, r in ipairs(refs.lua_require) do
    req_set[r.target] = true
  end
  for _, r in ipairs(refs.vlua_callback) do
    cb_set[r.target] = true
  end
  assert(req_set["pide"], "must detect single-segment require('pide')")
  assert(req_set["pide.util"], "must detect parenless single-quoted require")
  assert(req_set["pide.tabline"], "must detect delayed function-local require")
  assert(not req_set["pide.menus"], "must ignore line-commented require")
  assert(not req_set["pide.keys"], "must ignore block-commented require")
  assert(not req_set["pide.health"], "must ignore require inside string literal")
  assert(not req_set["pide.ui"], "must not misclassify v:lua.require as lua_require")
  assert(cb_set["pide.ui"], "must detect direct v:lua.require callback")
  assert(cb_set["pide.menus"], "must detect escaped-quote and multiline click_seg callbacks")
  assert(cb_set["pide.review"], "must detect handlers.module callback target")
  assert(not cb_set["pide_extra"], "must ignore non-pide module prefix")

  local empty_opts = { assert_all_closed = false, layer_allowlist = {}, intra_cycle_allowlist = {} }

  local r1_errs = M.check_snapshot({
    ["lua/pide/views.lua"] = 'local m = require("pide.menus")\n'
      .. 'local s = "%0@v:lua.require(\\"pide.keys\\").go@x%X"\n',
  }, empty_opts)
  assert(#r1_errs == 2, "rule1 must catch lua_require and escaped vlua_callback to L4")

  local r2_errs = M.check_snapshot({
    ["lua/pide/workspace/init.lua"] = 'local s = require("pide.workspace.source")\n',
    ["lua/pide/workspace/source.lua"] = 'local fs = require("pide.workspace.fs")\n',
    ["lua/pide/workspace/fs.lua"] = "return {}\n",
    ["lua/pide/thread/init.lua"] = 'local t = require("pide.thread.transport_pi")\n',
    ["lua/pide/thread/transport_pi.lua"] = "return {}\n",
    ["lua/pide/review.lua"] = 'local fs = require("pide.workspace.fs")\n'
      .. "local bad_cb = \"%0@v:lua.require'pide.workspace'.x@x%X\"\n",
    ["tests/test_workspace.lua"] = 'local m = require("pide.workspace.mount")\n',
    ["tests/test_agent.lua"] = 'local t = require("pide.thread.transport_pi")\n',
    ["tests/test_merge.lua"] = 'local fs = require("pide.workspace.fs")\n',
  }, empty_opts)
  assert(
    #r2_errs == 3,
    "rule2 must block closed penetration, non-facade vlua, and non-whitebox test"
  )

  local r3_errs = M.check_snapshot({
    ["lua/pide/review.lua"] = 'local m = require("pide.merge")\n',
    ["lua/pide/workspace.lua"] = 'local t = require("pide.thread")\n',
  }, empty_opts)
  assert(#r3_errs == 2, "rule3 must block review->merge and workspace->thread")

  local r4a_cycle = M.check_snapshot({
    ["lua/pide/tabline.lua"] = 'local a = require("pide.thread_actions")\n',
    ["lua/pide/thread_actions.lua"] = 'local function f() return require("pide.tabline") end\n',
  }, empty_opts)
  assert(
    #r4a_cycle == 1 and r4a_cycle[1]:find("rule4a", 1, true),
    "rule4a must catch delayed cycle"
  )

  local r4a_init_alias = M.check_snapshot({
    ["lua/pide/transcript_format.lua"] = 'local t = require("pide.thread.init")\n',
    ["lua/pide/views.lua"] = 'local u = require("pide.ui")\n',
  }, empty_opts)
  assert(#r4a_init_alias == 2, "rule4a must block sub -> own facade including .init alias")

  local r4a_vlua_ok = M.check_snapshot({
    ["lua/pide/ui/init.lua"] = 'local v = require("pide.ui.views")\n',
    ["lua/pide/ui/views.lua"] = "local s = \"%0@v:lua.require'pide.ui'._click_more@x%X\"\n",
  }, empty_opts)
  assert(#r4a_vlua_ok == 0, "own-domain vlua_callback to public facade must not count as cycle")

  local r4b_errs = M.check_snapshot({
    ["lua/pide/workspace.lua"] = 'local s = require("pide.workspace_source")\n',
    ["lua/pide/workspace_source.lua"] = 'local w = require("pide.workspace")\n',
    ["lua/pide/comment_state.lua"] = "return {}\n",
    ["lua/pide/comment_relocate.lua"] = 'local d = require("pide.comment_dispatch")\n',
  }, empty_opts)
  assert(#r4b_errs >= 2, "rule4b must catch workspace source->init and comment relocate->dispatch")

  local closed_errs = M.check_snapshot({}, {
    assert_all_closed = true,
    layer_allowlist = { ["lua_require:pide.views->pide"] = true },
    intra_cycle_allowlist = {},
  })
  assert(#closed_errs >= 7, "assert_all_closed must reject missing domains and non-empty allowlist")
end

local function collect_exports(content)
  local exports = {}
  for name in content:gmatch("\nfunction%s+M%.([%w_]+)%s*%(") do
    exports[name] = true
  end
  for name in content:gmatch("\nM%.([%w_]+)%s*=") do
    exports[name] = true
  end
  return sorted_keys(exports)
end

local function collect_ext_calls(content, target_mods)
  local tokens = tokenize_lua(content)
  local alias_to_mod = {}
  local calls = {}
  for idx, tok in ipairs(tokens) do
    if tok.kind == "ident" and tok.val == "require" then
      local nxt = tokens[idx + 1]
      local mod = (nxt and nxt.kind == "str" and nxt.val)
        or (
          nxt
          and nxt.kind == "punct"
          and nxt.val == "("
          and tokens[idx + 2]
          and tokens[idx + 2].val
        )
      if mod and target_mods[mod] then
        local eq = tokens[idx - 1]
        local var = tokens[idx - 2]
        if eq and eq.kind == "punct" and eq.val == "=" and var and var.kind == "ident" then
          alias_to_mod[var.val] = mod
        end
        local close_idx = (nxt and nxt.kind == "punct") and (idx + 3) or (idx + 1)
        local dot, fn = tokens[close_idx + 1], tokens[close_idx + 2]
        if dot and dot.kind == "punct" and dot.val == "." and fn and fn.kind == "ident" then
          table.insert(calls, string.format("%s.%s:%d", mod, fn.val, tok.line))
        end
      end
    elseif tok.kind == "ident" and alias_to_mod[tok.val] then
      local dot, fn = tokens[idx + 1], tokens[idx + 2]
      if dot and dot.kind == "punct" and dot.val == "." and fn and fn.kind == "ident" then
        table.insert(calls, string.format("%s.%s:%d", alias_to_mod[tok.val], fn.val, tok.line))
      end
    end
  end
  return calls
end

---@param repo_root string
function M.print_audit(repo_root)
  local files = list_repo_files(repo_root)
  local cross_edges, intra_edges, vlua_edges = {}, {}, {}
  local target_domains = { workspace = {}, thread = {}, ui = {} }
  for mod, info in pairs(FLAT_ALIASES) do
    if target_domains[info.domain] then
      target_domains[info.domain][mod] = true
    end
  end
  local domain_call_sites = { workspace = {}, thread = {}, ui = {} }
  local ui_test_total, ui_test_helpers, ui_test_setup, ui_test_body = 0, 0, 0, 0
  local ui_test_by_file = {}

  for _, rel in ipairs(sorted_keys(files)) do
    local content = files[rel]
    local refs = M.extract_refs(content)
    if vim.startswith(rel, "lua/") or vim.startswith(rel, "plugin/") then
      local src = M.classify_module(M.path_to_module(rel))
      if src then
        for _, r in ipairs(refs.lua_require) do
          local dst = M.classify_module(r.target)
          if dst then
            local edge = string.format("%s->%s", src.module, dst.module)
            if src.domain == dst.domain then
              intra_edges[edge] = true
            else
              cross_edges[edge] = true
            end
          end
        end
        for _, d in ipairs({ "workspace", "thread", "ui" }) do
          if src.domain ~= d then
            for _, call in ipairs(collect_ext_calls(content, target_domains[d])) do
              table.insert(domain_call_sites[d], rel .. " => " .. call)
            end
          end
        end
      end
      for _, r in ipairs(refs.vlua_callback) do
        table.insert(vlua_edges, string.format("%s:%d->%s", rel, r.line, r.target))
      end
    elseif vim.startswith(rel, "tests/") and rel ~= "tests/arch_guard.lua" then
      local first_test_line, lnum = math.huge, 0
      for ln in (content .. "\n"):gmatch("(.-)\n") do
        lnum = lnum + 1
        if ln:match("^test%s*%(") then
          first_test_line = lnum
          break
        end
      end
      local total_f, setup_f, body_f = 0, 0, 0
      for _, r in ipairs(refs.lua_require) do
        local dst = M.classify_module(r.target)
        if dst and dst.domain == "ui" and dst.is_internal then
          total_f = total_f + 1
          if rel == "tests/helpers.lua" then
            ui_test_helpers = ui_test_helpers + 1
          elseif r.line < first_test_line then
            setup_f = setup_f + 1
            ui_test_setup = ui_test_setup + 1
          else
            body_f = body_f + 1
            ui_test_body = ui_test_body + 1
          end
        end
      end
      if total_f > 0 then
        ui_test_total = ui_test_total + total_f
        ui_test_by_file[rel] = { total = total_f, setup = setup_f, body = body_f }
      end
    end
  end

  local cross_list, intra_list = sorted_keys(cross_edges), sorted_keys(intra_edges)
  local raw_errs = M.check_snapshot(files, {})
  local live_layer, live_cycle = 0, 0
  for _, e in ipairs(raw_errs) do
    if e:find("[rule1]", 1, true) or e:find("[rule3]", 1, true) then
      live_layer = live_layer + 1
    elseif e:find("[rule4a]", 1, true) then
      live_cycle = live_cycle + 1
    end
  end
  print(
    string.format(
      "AUDIT_SUMMARY: cross_edges=%d intra_edges=%d vlua=%d live_layer=%d live_cycle=%d",
      #cross_list,
      #intra_list,
      #vlua_edges,
      live_layer,
      live_cycle
    )
  )
  print("AUDIT_CROSS_EDGES: " .. table.concat(cross_list, ", "))
  print("AUDIT_INTRA_EDGES: " .. table.concat(intra_list, ", "))
  print("AUDIT_VLUA_CALLBACKS: " .. table.concat(vlua_edges, ", "))
  print("AUDIT_STATE_SCOPES:")
  for _, line in ipairs(STATE_SCOPE_OWNERSHIP) do
    print("  - " .. line)
  end
  for _, spec in ipairs({
    { name = "workspace", path = "lua/pide/workspace.lua", alt = "lua/pide/workspace/init.lua" },
    { name = "thread", path = "lua/pide/thread.lua", alt = "lua/pide/thread/init.lua" },
    { name = "ui", path = "lua/pide/ui.lua", alt = "lua/pide/ui/init.lua" },
  }) do
    local exp = collect_exports(files[spec.path] or files[spec.alt] or "")
    print(string.format("AUDIT_EXPORTS[%s](%d): %s", spec.name, #exp, table.concat(exp, ", ")))
    print(
      string.format(
        "AUDIT_EXT_CALLS[%s](%d): %s",
        spec.name,
        #domain_call_sites[spec.name],
        table.concat(domain_call_sites[spec.name], "; ")
      )
    )
  end
  print(
    string.format(
      "AUDIT_UI_TEST_REFS: total=%d helpers=%d setup=%d body=%d files=%d",
      ui_test_total,
      ui_test_helpers,
      ui_test_setup,
      ui_test_body,
      #sorted_keys(ui_test_by_file)
    )
  )
  for _, rel in ipairs(sorted_keys(ui_test_by_file)) do
    local s = ui_test_by_file[rel]
    print(string.format("  %s: total=%d setup=%d body=%d", rel, s.total, s.setup, s.body))
  end
end

return M
