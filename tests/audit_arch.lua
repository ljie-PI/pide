--- Standalone CLI audit reporter scanning dependencies, state tables, exports, and test refs.
local source = debug.getinfo(1, "S").source:gsub("^@", "")
local repo_root = vim.fn.fnamemodify(source, ":p:h:h")
local arch_guard = dofile(repo_root .. "/tests/arch_guard.lua")

local function sorted_keys(tbl)
  local keys = {}
  for k in pairs(tbl) do
    table.insert(keys, k)
  end
  table.sort(keys)
  return keys
end

local function collect_signatures(content)
  local sigs = {}
  for name, args in content:gmatch("\nfunction%s+M%.([%w_]+)%s*(%b())") do
    sigs[name .. args] = true
  end
  for name in content:gmatch("\nM%.([%w_]+)%s*=") do
    if not sigs[name] then
      sigs[name] = true
    end
  end
  return sorted_keys(sigs)
end

local function collect_state_tables(content)
  local vars = {}
  for name in content:gmatch("\nlocal%s+([%w_]+)%s*=%s*%{") do
    if name ~= "M" and not name:match("^[A-Z0-9_]+$") then
      table.insert(vars, name)
    end
  end
  return vars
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
        local dot, fn = tokens[end_idx + 1], tokens[end_idx + 2]
        if dot and dot.kind == "punct" and dot.val == "." and fn and fn.kind == "ident" then
          table.insert(
            calls_by_domain[dst.domain],
            string.format("%s.%s:%d", dst.module, fn.val, tok.line)
          )
        end
      end
    elseif tok.kind == "ident" and alias_to_info[tok.val] then
      local prev = tokens[idx - 1]
      local is_member = prev and prev.kind == "punct" and (prev.val == "." or prev.val == ":")
      if not is_member then
        local dot, fn = tokens[idx + 1], tokens[idx + 2]
        if dot and dot.kind == "punct" and dot.val == "." and fn and fn.kind == "ident" then
          local dst = alias_to_info[tok.val]
          table.insert(
            calls_by_domain[dst.domain],
            string.format("%s.%s:%d", dst.module, fn.val, tok.line)
          )
        end
      end
    end
  end
end

local function run_audit()
  arch_guard.run_self_tests()
  local files = arch_guard.list_repo_files(repo_root)
  local cross_edges, intra_edges, vlua_edges = {}, {}, {}
  local domain_exports = { workspace = {}, thread = {}, ui = {} }
  local domain_calls = { workspace = {}, thread = {}, ui = {} }
  local state_tables = {}
  local ui_test_total, ui_test_helpers, ui_test_setup, ui_test_body = 0, 0, 0, 0
  local ui_test_by_file = {}

  for _, rel in ipairs(sorted_keys(files)) do
    local content = files[rel]
    local tokens = arch_guard.tokenize_lua(content)
    local refs = arch_guard.extract_refs(content, tokens)
    if vim.startswith(rel, "lua/") or vim.startswith(rel, "plugin/") then
      local src = arch_guard.classify_module(arch_guard.path_to_module(rel))
      if src then
        for _, r in ipairs(refs.lua_require) do
          local dst = arch_guard.classify_module(r.target)
          if dst then
            local edge = string.format("%s->%s", src.module, dst.module)
            if src.domain == dst.domain then
              intra_edges[edge] = true
            else
              cross_edges[edge] = true
            end
          end
        end
        local per_file_calls = { workspace = {}, thread = {}, ui = {} }
        collect_ext_calls(tokens, src.domain, per_file_calls)
        for _, d in ipairs({ "workspace", "thread", "ui" }) do
          for _, c in ipairs(per_file_calls[d]) do
            table.insert(domain_calls[d], rel .. " => " .. c)
          end
        end
        if domain_exports[src.domain] then
          local include = (src.role == "init")
            or (
              src.domain == "ui"
              and files["lua/pide/ui.lua"] == nil
              and files["lua/pide/ui/init.lua"] == nil
            )
          if include then
            for _, sig in ipairs(collect_signatures(content)) do
              table.insert(domain_exports[src.domain], src.module .. "." .. sig)
            end
          end
        end
        local vars = collect_state_tables(content)
        if #vars > 0 then
          table.insert(
            state_tables,
            string.format("%s [%s]: %s", rel, src.domain, table.concat(vars, ", "))
          )
        end
      end
      for _, r in ipairs(refs.vlua_callback) do
        table.insert(vlua_edges, string.format("%s:%d->%s", rel, r.line, r.target))
      end
    elseif
      vim.startswith(rel, "tests/")
      and rel ~= "tests/arch_guard.lua"
      and rel ~= "tests/audit_arch.lua"
    then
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
  local raw_errs = arch_guard.check_snapshot(files, {})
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
  print(string.format("AUDIT_STATE_TABLES(%d):", #state_tables))
  for _, line in ipairs(state_tables) do
    print("  " .. line)
  end
  for _, d in ipairs({ "workspace", "thread", "ui" }) do
    print(
      string.format(
        "AUDIT_EXPORTS[%s](%d): %s",
        d,
        #domain_exports[d],
        table.concat(domain_exports[d], ", ")
      )
    )
    print(
      string.format(
        "AUDIT_EXT_CALLS[%s](%d): %s",
        d,
        #domain_calls[d],
        table.concat(domain_calls[d], "; ")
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

run_audit()
vim.cmd("qall!")
