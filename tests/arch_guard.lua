--- Static architecture guard engine (Rules 1-3, 4a, 4b) and Lua tokenizer.
local M = {}

local DOMAINS = { "workspace", "thread", "ui", "comments", "review", "merge" }

local ALLOWED_VLUA_FACADES = {
  ["pide.ui"] = true,
  ["pide.review"] = true,
  ["pide.comments"] = true,
}

-- Bounded white-box allowlist for low-level protocol & storage tests.
local WHITEBOX_TEST_ALLOWLIST = {
  ["tests/test_workspace.lua"] = {
    ["pide.workspace.storage"] = true,
    ["pide.workspace.lock"] = true,
    ["pide.workspace.fs"] = true,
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

local function entry(domain, role)
  return { domain = domain, role = role }
end

local KNOWN_MODULES = {
  ["pide.config"] = entry("L0", "config"),
  ["pide.lifecycle"] = entry("L0", "lifecycle"),
  ["pide.process"] = entry("L0", "process"),
  ["pide.util"] = entry("L0", "util"),
  ["pide"] = entry("L4", "init"),
  ["pide.keys"] = entry("L4", "keys"),
  ["pide.menus"] = entry("L4", "menus"),
  ["pide.health"] = entry("L4", "health"),
  ["plugin.pide"] = entry("L4", "plugin"),
  ["pide.workspace"] = entry("workspace", "init"),
  ["pide.thread"] = entry("thread", "init"),
  ["pide.ui"] = entry("ui", "init"),
  ["pide.comments"] = entry("comments", "init"),
  ["pide.review"] = entry("review", "init"),
  ["pide.merge"] = entry("merge", "init"),
}

local function set_of(list)
  local out = {}
  for _, item in ipairs(list) do
    out[item] = true
  end
  return out
end

-- Rule 4b target intra-domain DAG edges enforced once a domain deepens or closes (#38).
local ALLOWED_INTRA_EDGES = {
  workspace = {
    init = set_of({ "storage", "buffer_guard", "source" }),
    storage = set_of({ "lock", "fs" }),
    lock = set_of({ "fs" }),
    buffer_guard = {},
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
    init = set_of({ "dock", "float", "anchors", "dispatch", "relocate", "protocol", "state" }),
    dock = set_of({ "dispatch", "float", "dock_format", "state" }),
    dock_format = set_of({ "format" }),
    float = set_of({ "format", "state" }),
    anchors = set_of({ "state" }),
    dispatch = set_of({ "relocate", "protocol", "state" }),
    protocol = set_of({ "format" }),
    relocate = set_of({ "state", "anchors" }),
    state = set_of({ "store" }),
    store = {},
    format = {},
  },
  ui = {
    init = set_of({
      "actions",
      "thread_tree",
      "thread_actions",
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
      "panel",
      "list",
    }),
    thread_tree = set_of({ "view_stack", "tabline", "actions", "list" }),
    view_stack = set_of({ "nav", "tabline", "views", "tab_session", "panel" }),
    nav = set_of({ "tabline", "views", "buffers", "tab_session", "panel", "list" }),
    selection_ask = set_of({ "floats", "tabline", "views" }),
    tabline = set_of({ "thread_actions", "views", "tab_session", "actions" }),
    thread_actions = set_of({ "views", "buffers", "citations", "send_keys", "actions" }),
    views = set_of({ "buffers", "send_keys", "tab_session", "actions" }),
    -- floats registers TabClosed cleanup on tab_session (#51).
    floats = set_of({ "tab_session", "panel", "list" }),
    buffers = set_of({ "panel" }),
    panel = {},
    list = {},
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
    init = set_of({ "wizard", "core" }),
    wizard = set_of({ "core", "wizard_format" }),
    core = set_of({ "synthesizer", "format" }),
    synthesizer = set_of({ "format" }),
    format = {},
    wizard_format = {},
  },
}

---@class PideArchModule
---@field module string
---@field domain string
---@field role string
---@field is_internal boolean
---@field rank integer

---@class PideArchCheckOpts
---@field skip_closed_check? boolean

local function canonicalize_module(mod)
  if mod == "pide.init" then
    return "pide"
  end
  return mod:match("^(pide%.[a-z_]+)%.init$") or mod
end

local function sorted_keys(tbl)
  local keys = {}
  for k in pairs(tbl) do
    table.insert(keys, k)
  end
  table.sort(keys)
  return keys
end

---@param mod string|nil
---@return PideArchModule|nil
local function classify_module(mod)
  if type(mod) ~= "string" then
    return nil
  end
  local canon = canonicalize_module(mod)
  local known = KNOWN_MODULES[canon]
  if known then
    return {
      module = canon,
      domain = known.domain,
      role = known.role,
      is_internal = false,
      rank = DOMAIN_RANK[known.domain],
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
local function path_to_module(rel_path)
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
---@param src string
---@return table[]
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
    elseif ch == "." and src:sub(i, i + 1) == ".." then
      local op = src:sub(i, i + 2) == "..." and "..." or ".."
      table.insert(tokens, { kind = "punct", val = op, line = line })
      i = i + #op
    else
      table.insert(tokens, { kind = "punct", val = ch, line = line })
      i = i + 1
    end
  end

  return tokens
end

---@param tokens table[]
---@param idx integer
---@return string|nil target, integer|nil end_idx
local function parse_require_at(tokens, idx)
  local tok = tokens[idx]
  if not tok or tok.kind ~= "ident" or tok.val ~= "require" then
    return nil, nil
  end
  local prev = tokens[idx - 1]
  if prev and prev.kind == "punct" and (prev.val == "." or prev.val == ":") then
    return nil, nil
  end
  local nxt = tokens[idx + 1]
  if nxt and nxt.kind == "str" and is_pide_module(nxt.val) then
    return nxt.val, idx + 1
  end
  if
    nxt
    and nxt.kind == "punct"
    and nxt.val == "("
    and tokens[idx + 2]
    and tokens[idx + 2].kind == "str"
    and tokens[idx + 3]
    and tokens[idx + 3].kind == "punct"
    and tokens[idx + 3].val == ")"
    and is_pide_module(tokens[idx + 2].val)
  then
    return tokens[idx + 2].val, idx + 3
  end
  return nil, nil
end

-- Heuristic for files formatting `v:lua.require'%s'` via helper calls or handler config tables.
local CALLBACK_HELPER_DELIMS = {
  click_seg = "(",
  module = "=",
}

---@param content string
---@return { lua_require: table[], vlua_callback: table[] }
local function extract_refs(content)
  local tokens = tokenize_lua(content)
  local lua_reqs = {}
  local vlua_cbs = {}
  local has_vlua_template = false

  for idx, tok in ipairs(tokens) do
    local target = parse_require_at(tokens, idx)
    if target then
      table.insert(lua_reqs, { target = target, line = tok.line })
    elseif tok.kind == "str" and tok.val:find("v:lua.require", 1, true) then
      has_vlua_template = true
      local p = 1
      while true do
        local s, e, cb = tok.val:find("v:lua%.require%s*%(?%s*[\"'](pide[.%w_]*)[\"']", p)
        if not s then
          break
        end
        if is_pide_module(cb) then
          table.insert(vlua_cbs, { target = cb, line = tok.line })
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

---@param repo_root string
---@return table<string, string>
local function list_repo_files(repo_root)
  local root = repo_root:gsub("\\", "/"):gsub("/+$", "")
  local files = {}
  local function add_glob(pattern)
    local found = vim.fn.glob(root .. "/" .. pattern, true, true)
    table.sort(found)
    for _, abs in ipairs(found) do
      if vim.fn.filereadable(abs) == 1 then
        -- glob returns backslash separators on Windows; keys must stay "/"-separated.
        local rel = abs:gsub("\\", "/"):sub(#root + 2)
        files[rel] = table.concat(vim.fn.readfile(abs), "\n")
      end
    end
  end
  add_glob("lua/pide/**/*.lua")
  add_glob("plugin/**/*.lua")
  add_glob("tests/**/*.lua")
  return files
end

local function add_err(ctx, rule, fmt, ...)
  table.insert(ctx.errs, string.format("[%s] " .. fmt, rule, ...))
end

-- Iteratively prunes zero-in-degree sources and zero-out-degree sinks so only true cycle
-- participants (and nodes bridging cycles) remain in the diagnostic output.
local function detect_cycles(nodes, edges_by_src)
  local active = {}
  for _, n in ipairs(nodes) do
    active[n] = true
  end

  local changed = true
  while changed do
    changed = false
    local indeg, outdeg = {}, {}
    for _, n in ipairs(nodes) do
      if active[n] then
        indeg[n] = 0
        outdeg[n] = 0
      end
    end
    for src, dsts in pairs(edges_by_src) do
      if active[src] then
        for dst in pairs(dsts) do
          if active[dst] then
            outdeg[src] = outdeg[src] + 1
            indeg[dst] = indeg[dst] + 1
          end
        end
      end
    end
    for _, n in ipairs(nodes) do
      if active[n] and (indeg[n] == 0 or outdeg[n] == 0) then
        active[n] = nil
        changed = true
      end
    end
  end

  local cyclic = {}
  for _, n in ipairs(nodes) do
    if active[n] then
      table.insert(cyclic, n)
    end
  end
  return #cyclic > 0 and cyclic or nil
end

local function check_vlua_target(ctx, rel, dst, line)
  if ALLOWED_VLUA_FACADES[dst.module] then
    return
  end
  add_err(
    ctx,
    "rule2",
    "%s:%d vlua_callback target must be pide.{ui,review,comments}, got %s",
    rel,
    line,
    dst.module
  )
end

local function check_cross_domain_ref(ctx, rel, src, dst, kind, line)
  local violates_layer = src.domain ~= "L4" and (dst.domain == "L4" or src.rank <= dst.rank)
  if violates_layer then
    if dst.domain == "L4" then
      add_err(
        ctx,
        "rule1",
        "%s:%d (%s) %s -> L4 %s is forbidden",
        rel,
        line,
        kind,
        src.module,
        dst.module
      )
    else
      add_err(
        ctx,
        "rule3",
        "%s:%d (%s) %s(%s) -> %s(%s) violates DAG",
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
  if dst.is_internal then
    add_err(
      ctx,
      "rule2",
      "%s:%d (%s) external access to closed %s internal %s",
      rel,
      line,
      kind,
      dst.domain,
      dst.module
    )
  end
  if kind == "vlua_callback" and not violates_layer then
    check_vlua_target(ctx, rel, dst, line)
  end
end

local function check_intra_domain_ref(ctx, rel, src, dst, kind, line)
  if kind == "vlua_callback" then
    check_vlua_target(ctx, rel, dst, line)
    return
  end
  if src.module == dst.module then
    return
  end
  if src.is_internal and dst.role == "init" then
    add_err(
      ctx,
      "rule4a",
      "%s:%d internal %s must not lua_require facade %s",
      rel,
      line,
      src.module,
      dst.module
    )
  end
  ctx.intra_edges[src.domain][src.module][dst.module] = true
  if ALLOWED_INTRA_EDGES[src.domain] then
    local allowed = ALLOWED_INTRA_EDGES[src.domain][src.role] or {}
    if not allowed[dst.role] then
      add_err(
        ctx,
        "rule4b",
        "%s:%d disallowed intra-%s edge %s -> %s",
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
  local src = classify_module(path_to_module(rel))
  if not src then
    add_err(ctx, "classify", "unclassified prod file %s", rel)
    return
  end
  if src.domain ~= "L0" and src.domain ~= "L4" and rel:match("^lua/pide/[^/]+%.lua$") then
    add_err(ctx, "rule2", "leftover flat file %s for closed domain %s", rel, src.domain)
  end
  ctx.intra_nodes[src.domain] = ctx.intra_nodes[src.domain] or {}
  ctx.intra_nodes[src.domain][src.module] = true
  ctx.intra_edges[src.domain] = ctx.intra_edges[src.domain] or {}
  ctx.intra_edges[src.domain][src.module] = ctx.intra_edges[src.domain][src.module] or {}

  local refs = extract_refs(content)
  for _, kind in ipairs({ "lua_require", "vlua_callback" }) do
    for _, ref in ipairs(refs[kind]) do
      local dst = classify_module(ref.target)
      if not dst then
        add_err(ctx, "classify", "%s:%d unknown target %s", rel, ref.line, ref.target)
      elseif src.domain ~= dst.domain then
        check_cross_domain_ref(ctx, rel, src, dst, kind, ref.line)
      else
        check_intra_domain_ref(ctx, rel, src, dst, kind, ref.line)
      end
    end
  end
end

local function check_test_file(ctx, rel, content)
  local refs = extract_refs(content)
  local wb = WHITEBOX_TEST_ALLOWLIST[rel] or {}
  for _, kind in ipairs({ "lua_require", "vlua_callback" }) do
    for _, ref in ipairs(refs[kind]) do
      local dst = classify_module(ref.target)
      if dst and dst.is_internal and not wb[dst.module] then
        add_err(
          ctx,
          "rule2-test",
          "%s:%d penetrates closed domain %s via %s",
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
---@return string[] errors
local function check_snapshot(files, opts)
  opts = opts or {}
  local ctx = {
    errs = {},
    intra_nodes = {},
    intra_edges = {},
  }

  if not opts.skip_closed_check then
    for _, d in ipairs(DOMAINS) do
      if files["lua/pide/" .. d .. "/init.lua"] == nil then
        add_err(ctx, "closed", "missing lua/pide/%s/init.lua", d)
      end
    end
  end

  for _, rel in ipairs(sorted_keys(files)) do
    if vim.startswith(rel, "lua/") or vim.startswith(rel, "plugin/") then
      check_prod_file(ctx, rel, files[rel])
    elseif vim.startswith(rel, "tests/") and rel ~= "tests/arch_guard.lua" then
      check_test_file(ctx, rel, files[rel])
    end
  end

  for _, d in ipairs(sorted_keys(ctx.intra_nodes)) do
    local cyclic = detect_cycles(sorted_keys(ctx.intra_nodes[d]), ctx.intra_edges[d] or {})
    if cyclic then
      add_err(ctx, "rule4a", "intra-domain cycle in %s: %s", d, table.concat(cyclic, ", "))
    end
  end

  return ctx.errs
end

---@param repo_root string
function M.run_guard(repo_root)
  local errs = check_snapshot(list_repo_files(repo_root))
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
    'local cat = "x" .. require("pide.merge").id',
    'local function delayed() return require("pide.ui.tabline") end',
    "local s = \"%!v:lua.require'pide.ui'._render_tabline()\"",
    'local esc = "%0@v:lua.require(\\"pide.menus\\").go@x%X"',
    "local bad_prefix = \"%0@v:lua.require'pide_extra'.go@x%X\"",
    "local c = click_seg(",
    '  "pide.menus",',
    '  "_open_more_menu"',
    ")",
    'local h = { module = "pide.review" }',
  }, "\n")
  local refs = extract_refs(sample)
  local req_set, cb_set = {}, {}
  for _, r in ipairs(refs.lua_require) do
    req_set[r.target] = true
  end
  for _, r in ipairs(refs.vlua_callback) do
    cb_set[r.target] = true
  end
  assert(req_set["pide"], "must detect single-segment require('pide')")
  assert(req_set["pide.util"], "must detect parenless single-quoted require")
  assert(req_set["pide.merge"], "must detect require immediately after .. concat operator")
  assert(req_set["pide.ui.tabline"], "must detect delayed function-local require")
  assert(not req_set["pide.menus"], "must ignore line-commented require")
  assert(not req_set["pide.keys"], "must ignore block-commented require")
  assert(not req_set["pide.health"], "must ignore require inside string literal")
  assert(not req_set["pide.ui"], "must not misclassify v:lua.require as lua_require")
  assert(cb_set["pide.ui"], "must detect direct v:lua.require callback")
  assert(cb_set["pide.menus"], "must detect escaped-quote and multiline click_seg callbacks")
  assert(cb_set["pide.review"], "must detect handlers.module callback target")
  assert(not cb_set["pide_extra"], "must ignore non-pide module prefix")

  local partial = { skip_closed_check = true }

  local r1_errs = check_snapshot({
    ["lua/pide/ui/views.lua"] = 'local m = require("pide.menus")\n'
      .. 'local s = "%0@v:lua.require(\\"pide.keys\\").go@x%X"\n',
  }, partial)
  assert(#r1_errs == 2, "rule1 must catch lua_require and escaped vlua_callback to L4")

  local r2_errs = check_snapshot({
    ["lua/pide/workspace/init.lua"] = 'local s = require("pide.workspace.source")\n',
    ["lua/pide/workspace/source.lua"] = 'local fs = require("pide.workspace.fs")\n',
    ["lua/pide/workspace/fs.lua"] = "return {}\n",
    ["lua/pide/thread/init.lua"] = 'local t = require("pide.thread.transport_pi")\n',
    ["lua/pide/thread/transport_pi.lua"] = "return {}\n",
    ["lua/pide/review/init.lua"] = 'local fs = require("pide.workspace.fs")\n'
      .. "local bad_cb = \"%0@v:lua.require'pide.workspace'.x@x%X\"\n",
    ["tests/test_workspace.lua"] = 'local m = require("pide.workspace.lock")\n',
    ["tests/test_agent.lua"] = 'local t = require("pide.thread.transport_pi")\n',
    ["tests/test_merge.lua"] = 'local fs = require("pide.workspace.fs")\n',
  }, partial)
  assert(
    #r2_errs == 3,
    "rule2 must block closed penetration, non-facade vlua, and non-whitebox test"
  )

  local r3_errs = check_snapshot({
    ["lua/pide/review/init.lua"] = 'local m = require("pide.merge")\n',
    ["lua/pide/workspace/init.lua"] = 'local t = require("pide.thread")\n',
  }, partial)
  assert(#r3_errs == 2, "rule3 must block review->merge and workspace->thread")

  local r4a_cycle = check_snapshot({
    ["lua/pide/ui/tabline.lua"] = 'local a = require("pide.ui.thread_actions")\n',
    ["lua/pide/ui/thread_actions.lua"] = 'local v = require("pide.ui.views")\n'
      .. 'local function f() return require("pide.ui.tabline") end\n',
    ["lua/pide/ui/views.lua"] = "return {}\n",
  }, partial)
  assert(
    #r4a_cycle == 2
      and vim.startswith(r4a_cycle[1], "[rule4b]")
      and vim.startswith(r4a_cycle[2], "[rule4a]")
      and r4a_cycle[2]:find("pide.ui.tabline, pide.ui.thread_actions", 1, true)
      and not r4a_cycle[2]:find("pide.ui.views", 1, true),
    "rule4a must report only true cycle members without downstream leaves"
  )

  local r4a_sub_init = check_snapshot({
    ["lua/pide/ui/views.lua"] = 'local u = require("pide.ui")\n',
  }, partial)
  assert(
    #r4a_sub_init == 2
      and vim.startswith(r4a_sub_init[1], "[rule4a]")
      and vim.startswith(r4a_sub_init[2], "[rule4b]"),
    "rule4a must block sub -> own facade edges"
  )

  local r4a_vlua_ok = check_snapshot({
    ["lua/pide/ui/init.lua"] = 'local v = require("pide.ui.views")\n',
    ["lua/pide/ui/views.lua"] = "local s = \"%0@v:lua.require'pide.ui'._click_more@x%X\"\n",
  }, partial)
  assert(#r4a_vlua_ok == 0, "own-domain vlua_callback to public facade must not count as cycle")

  local r4b_errs = check_snapshot({
    ["lua/pide/comments/relocate.lua"] = 'local d = require("pide.comments.dispatch")\n',
  }, partial)
  assert(#r4b_errs == 1, "rule4b must catch disallowed intra-domain edge")

  local closed_errs = check_snapshot({})
  assert(#closed_errs == #DOMAINS, "default check must require all closed domains")
end

return M
