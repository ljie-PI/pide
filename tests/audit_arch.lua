--- Standalone CLI audit reporter scanning dependencies, state scopes, exports, and test refs.
local source = debug.getinfo(1, "S").source:gsub("^@", "")
local repo_root = vim.fn.fnamemodify(source, ":p:h:h")
local arch_guard = dofile(repo_root .. "/tests/arch_guard.lua")

local AUDIT_DOMAINS = { "workspace", "thread", "ui" }

local function collect_signatures(content)
  local src = "\n" .. content
  local by_name = {}
  for name, args in src:gmatch("\nfunction%s+M%.([%w_]+)%s*(%b())") do
    by_name[name] = name .. args
  end
  for name, args in src:gmatch("\nM%.([%w_]+)%s*=%s*function%s*(%b())") do
    by_name[name] = by_name[name] or (name .. args)
  end
  for name in src:gmatch("\nM%.([%w_]+)%s*=") do
    by_name[name] = by_name[name] or name
  end
  local out = {}
  for _, name in ipairs(arch_guard.sorted_keys(by_name)) do
    table.insert(out, by_name[name])
  end
  return out
end

local function infer_state_scope(name, is_table, content)
  if
    not is_table
    or name:find("augroup", 1, true)
    or name:find("unsub", 1, true)
    or name:match("_seq$")
    or name:match("_provider$")
    or name:match("_opener$")
  then
    return "global"
  end
  if name:find("_by_tab", 1, true) then
    return "tabpage"
  end
  if name:find("_by_ws", 1, true) then
    return "workspace"
  end
  if name:find("_by_thread", 1, true) then
    return "thread"
  end
  if name:find("_by_buf", 1, true) then
    return "buffer"
  end
  local pat_name = "%f[%w_]" .. name
  if
    content:match(pat_name .. "%[%s*[%w_]*tab[%w_]*%s*%]")
    or content:match(pat_name .. "%b[]%[%s*[%w_]*tab[%w_]*%s*%]")
  then
    return "tabpage"
  end
  if content:match(pat_name .. "%[%s*ws[%w_.]*%s*%]") then
    return "workspace"
  end
  if
    content:match(pat_name .. "%[%s*thread[%w_.]*%s*%]")
    or content:match(pat_name .. "%[%s*th%.[%w_]+%s*%]")
  then
    return "thread"
  end
  if content:match(pat_name .. "%[%s*[%w_]*buf[%w_]*%s*%]") then
    return "buffer"
  end
  if name:find("workspace", 1, true) or name:match("^ws_") then
    return "workspace"
  end
  if name:find("in_flight", 1, true) or name:find("thread", 1, true) then
    return "thread"
  end
  return "global"
end

local function collect_state_ownership(content)
  local src = "\n" .. content
  local vars = {}
  local seen = {}
  for name, rhs in src:gmatch("\nlocal%s+([%w_]+)%s*=%s*([^\n]+)") do
    local expr = rhs:gsub("%-%-.*$", ""):match("^%s*(.-)%s*$")
    local is_proto_or_const = name == "M" or name:match("^[A-Z]") or name == "defaults"
    local is_table = expr:match("^%{") ~= nil
    local is_scalar_state = expr == "nil" or expr == "false" or expr == "0"
    if not is_proto_or_const and (is_table or is_scalar_state) and not seen[name] then
      seen[name] = true
      table.insert(vars, string.format("%s(%s)", name, infer_state_scope(name, is_table, content)))
    end
  end
  if src:find("\nM%.config%s*=") then
    table.insert(vars, "M.config(global)")
  end
  local has_tab_closed = content:find("TabClosed", 1, true) ~= nil
  return vars, has_tab_closed
end

local function record_member_access(tokens, dot_idx, dst, line, calls_by_domain)
  local dot, fn = tokens[dot_idx], tokens[dot_idx + 1]
  if dot and dot.kind == "punct" and dot.val == "." and fn and fn.kind == "ident" then
    table.insert(calls_by_domain[dst.domain], string.format("%s.%s:%d", dst.module, fn.val, line))
  end
end

local function collect_ext_calls(tokens, src_domain, calls_by_domain)
  local alias_to_info = {}
  for idx, tok in ipairs(tokens) do
    local mod, end_idx = arch_guard.parse_require_at(tokens, idx)
    if mod then
      local dst = arch_guard.classify_module(mod)
      if dst and calls_by_domain[dst.domain] and dst.domain ~= src_domain then
        local eq, var = tokens[idx - 1], tokens[idx - 2]
        if eq and eq.kind == "punct" and eq.val == "=" and var and var.kind == "ident" then
          alias_to_info[var.val] = dst
        end
        record_member_access(tokens, end_idx + 1, dst, tok.line, calls_by_domain)
      end
    elseif tok.kind == "ident" and alias_to_info[tok.val] then
      local prev = tokens[idx - 1]
      local is_member = prev and prev.kind == "punct" and (prev.val == "." or prev.val == ":")
      if not is_member then
        record_member_access(tokens, idx + 1, alias_to_info[tok.val], tok.line, calls_by_domain)
      end
    end
  end
end

local function scan_prod_files(files)
  local res = {
    cross_edges = {},
    intra_edges = {},
    vlua_edges = {},
    exports = { workspace = {}, thread = {}, ui = {} },
    calls = { workspace = {}, thread = {}, ui = {} },
    states = {},
  }
  local ui_has_facade = files["lua/pide/ui.lua"] ~= nil or files["lua/pide/ui/init.lua"] ~= nil

  for _, rel in ipairs(arch_guard.sorted_keys(files)) do
    if vim.startswith(rel, "lua/") or vim.startswith(rel, "plugin/") then
      local content = files[rel]
      local tokens = arch_guard.tokenize_lua(content)
      local refs = arch_guard.extract_refs(content, tokens)
      local src = arch_guard.classify_module(arch_guard.path_to_module(rel))
      if src then
        for _, r in ipairs(refs.lua_require) do
          local dst = arch_guard.classify_module(r.target)
          if dst then
            local edge = string.format("%s->%s", src.module, dst.module)
            if src.domain == dst.domain then
              res.intra_edges[edge] = true
            else
              res.cross_edges[edge] = true
            end
          end
        end
        local per_file_calls = { workspace = {}, thread = {}, ui = {} }
        collect_ext_calls(tokens, src.domain, per_file_calls)
        for _, d in ipairs(AUDIT_DOMAINS) do
          for _, c in ipairs(per_file_calls[d]) do
            table.insert(res.calls[d], rel .. " => " .. c)
          end
        end
        if
          res.exports[src.domain]
          and (src.role == "init" or (src.domain == "ui" and not ui_has_facade))
        then
          for _, sig in ipairs(collect_signatures(content)) do
            table.insert(res.exports[src.domain], src.module .. "." .. sig)
          end
        end
        local vars, has_tab_closed = collect_state_ownership(content)
        if #vars > 0 then
          local tag = has_tab_closed and " [TabClosed]" or ""
          table.insert(
            res.states,
            string.format("%s [%s]%s: %s", rel, src.domain, tag, table.concat(vars, ", "))
          )
        end
      end
      for _, r in ipairs(refs.vlua_callback) do
        table.insert(res.vlua_edges, string.format("%s:%d->%s", rel, r.line, r.target))
      end
    end
  end
  return res
end

local function scan_ui_test_refs(files)
  local res = { total = 0, helpers = 0, setup = 0, body = 0, by_file = {} }
  for _, rel in ipairs(arch_guard.sorted_keys(files)) do
    if
      vim.startswith(rel, "tests/")
      and rel ~= "tests/arch_guard.lua"
      and rel ~= "tests/audit_arch.lua"
    then
      local content = files[rel]
      local refs = arch_guard.extract_refs(content)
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
        local dst = arch_guard.classify_module(r.target)
        if dst and dst.domain == "ui" and dst.is_internal then
          total_f = total_f + 1
          if rel == "tests/helpers.lua" then
            res.helpers = res.helpers + 1
          elseif r.line < first_test_line then
            setup_f = setup_f + 1
            res.setup = res.setup + 1
          else
            body_f = body_f + 1
            res.body = res.body + 1
          end
        end
      end
      if total_f > 0 then
        res.total = res.total + total_f
        res.by_file[rel] = { total = total_f, setup = setup_f, body = body_f }
      end
    end
  end
  return res
end

local function emit(line)
  io.write(line .. "\n")
end

local function print_report(prod, ui_refs, rule_counts)
  local cross_list = arch_guard.sorted_keys(prod.cross_edges)
  local intra_list = arch_guard.sorted_keys(prod.intra_edges)
  local live_layer = (rule_counts.rule1 or 0) + (rule_counts.rule3 or 0)
  local live_cycle = rule_counts.rule4a or 0

  emit(
    string.format(
      "AUDIT_SUMMARY: cross_edges=%d intra_edges=%d vlua=%d live_layer=%d live_cycle=%d",
      #cross_list,
      #intra_list,
      #prod.vlua_edges,
      live_layer,
      live_cycle
    )
  )
  emit("AUDIT_CROSS_EDGES: " .. table.concat(cross_list, ", "))
  emit("AUDIT_INTRA_EDGES: " .. table.concat(intra_list, ", "))
  emit("AUDIT_VLUA_CALLBACKS: " .. table.concat(prod.vlua_edges, ", "))
  emit(string.format("AUDIT_STATE_SCOPES(%d):", #prod.states))
  for _, line in ipairs(prod.states) do
    emit("  " .. line)
  end
  for _, d in ipairs(AUDIT_DOMAINS) do
    emit(
      string.format(
        "AUDIT_EXPORTS[%s](%d): %s",
        d,
        #prod.exports[d],
        table.concat(prod.exports[d], ", ")
      )
    )
    emit(
      string.format(
        "AUDIT_EXT_CALLS[%s](%d): %s",
        d,
        #prod.calls[d],
        table.concat(prod.calls[d], "; ")
      )
    )
  end
  emit(
    string.format(
      "AUDIT_UI_TEST_REFS: total=%d helpers=%d setup=%d body=%d files=%d",
      ui_refs.total,
      ui_refs.helpers,
      ui_refs.setup,
      ui_refs.body,
      #arch_guard.sorted_keys(ui_refs.by_file)
    )
  )
  for _, rel in ipairs(arch_guard.sorted_keys(ui_refs.by_file)) do
    local s = ui_refs.by_file[rel]
    emit(string.format("  %s: total=%d setup=%d body=%d", rel, s.total, s.setup, s.body))
  end
end

arch_guard.run_self_tests()
local files = arch_guard.list_repo_files(repo_root)
local _, rule_counts = arch_guard.check_snapshot(files, {})
print_report(scan_prod_files(files), scan_ui_test_refs(files), rule_counts)
vim.cmd("qall!")
