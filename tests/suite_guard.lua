--- Static test granularity guard enforcing single-responsibility unit-test style.
local M = {}

M.LIMITS = {
  pure_max_lines = 50,
  integration_max_lines = 100,
  max_verify_asserts = 12,
  max_logical_checks = 18,
}

-- Temporary ratchet baseline for legacy suites pending migration (TR-02, TR-06..TR-16).
-- Keep entries alphabetically sorted; any file not listed here is enforced with zero exemptions.
local RATCHET_ALLOWLIST = {
  ["tests/test_agent.lua"] = true,
  ["tests/test_background.lua"] = true,
  ["tests/test_comment_dock.lua"] = true,
  ["tests/test_comments.lua"] = true,
  ["tests/test_comments_fanout.lua"] = true,
  ["tests/test_extension_ui.lua"] = true,
  ["tests/test_keys_nav_floats.lua"] = true,
  ["tests/test_merge.lua"] = true,
  ["tests/test_plans.lua"] = true,
  ["tests/test_pr.lua"] = true,
  ["tests/test_pr_delivery.lua"] = true,
  ["tests/test_pr_lifecycle.lua"] = true,
  ["tests/test_pr_review_ci.lua"] = true,
  ["tests/test_pr_status.lua"] = true,
  ["tests/test_review.lua"] = true,
  ["tests/test_review_relocate.lua"] = true,
  ["tests/test_subagents.lua"] = true,
  ["tests/test_thread.lua"] = true,
  ["tests/test_thread_tree.lua"] = true,
  ["tests/test_thread_view.lua"] = true,
  ["tests/test_ui_list.lua"] = true,
  ["tests/test_util_paths.lua"] = true,
  ["tests/test_util_primitives.lua"] = true,
  ["tests/test_workspace.lua"] = true,
}

local BASE_INTEGRATION_CALLS = {
  git = true,
  make_external_temp_dir = true,
  make_git_repo = true,
  make_temp_dir = true,
  make_twin_repos = true,
  mkdir = true,
  run_child_nvim = true,
  run_git = true,
  spawn = true,
  start_child_nvim = true,
  system = true,
  wait_for = true,
  wait_status = true,
  with_workspace = true,
}

local BLOCK_OPEN = {
  ["do"] = true,
  ["function"] = true,
  ["if"] = true,
  ["repeat"] = true,
}

local BLOCK_CLOSE = {
  ["end"] = true,
  ["until"] = true,
}

local MULTI_PUNCT = {
  ["=="] = true,
  ["~="] = true,
  ["<="] = true,
  [">="] = true,
  [".."] = true,
}

local function sorted_keys(tbl)
  local keys = {}
  for k in pairs(tbl) do
    table.insert(keys, k)
  end
  table.sort(keys)
  return keys
end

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
          if src:sub(j + 1, j + 1) == "\n" then
            line = line + 1
          end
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
      local inner = src:sub(i + 1, math.min(j - 1, len))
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
    elseif ch:match("%d") then
      local _, e, num = src:find("^(%d[%w%.]*)", i)
      table.insert(tokens, { kind = "num", val = num, line = line })
      i = e + 1
    elseif src:sub(i, i + 2) == "..." then
      table.insert(tokens, { kind = "punct", val = "...", line = line })
      i = i + 3
    elseif MULTI_PUNCT[src:sub(i, i + 1)] then
      table.insert(tokens, { kind = "punct", val = src:sub(i, i + 1), line = line })
      i = i + 2
    else
      table.insert(tokens, { kind = "punct", val = ch, line = line })
      i = i + 1
    end
  end

  return tokens
end

local function is_punct(tok, val)
  return tok ~= nil and tok.kind == "punct" and tok.val == val
end

local function is_ident(tok, val)
  return tok ~= nil and tok.kind == "ident" and (val == nil or tok.val == val)
end

-- Tracks local helper functions that transitively call workspace, git, FS, or process primitives.
---@param tokens table[]
---@return table<string, boolean>
local function collect_integration_calls(tokens)
  local integration = {}
  for k, v in pairs(BASE_INTEGRATION_CALLS) do
    integration[k] = v
  end

  local local_callees = {}
  local depth = 0
  local n = #tokens
  local i = 1

  while i <= n do
    local tok = tokens[i]
    if
      depth == 0
      and is_ident(tok, "local")
      and is_ident(tokens[i + 1], "function")
      and is_ident(tokens[i + 2])
      and is_punct(tokens[i + 3], "(")
    then
      local fname = tokens[i + 2].val
      local callees = {}
      local fdepth = 1
      local j = i + 4
      while j <= n and fdepth > 0 do
        local t = tokens[j]
        if t.kind == "ident" then
          if BLOCK_OPEN[t.val] then
            fdepth = fdepth + 1
          elseif BLOCK_CLOSE[t.val] then
            fdepth = fdepth - 1
          elseif is_punct(tokens[j + 1], "(") then
            callees[t.val] = true
          end
        end
        j = j + 1
      end
      if fname ~= "test" then
        local_callees[fname] = callees
      end
      i = j
    else
      if tok.kind == "ident" then
        if BLOCK_OPEN[tok.val] then
          depth = depth + 1
        elseif BLOCK_CLOSE[tok.val] and depth > 0 then
          depth = depth - 1
        end
      end
      i = i + 1
    end
  end

  local changed = true
  while changed do
    changed = false
    for fname, callees in pairs(local_callees) do
      if not integration[fname] then
        for callee in pairs(callees) do
          if integration[callee] then
            integration[fname] = true
            changed = true
            break
          end
        end
      end
    end
  end

  return integration
end

local function find_matching_paren(tokens, open_idx)
  local depth = 0
  for j = open_idx, #tokens do
    local tok = tokens[j]
    if is_punct(tok, "(") then
      depth = depth + 1
    elseif is_punct(tok, ")") then
      depth = depth - 1
      if depth == 0 then
        return j
      end
    end
  end
  return nil
end

local function is_test_call(tokens, idx, close_idx)
  local prev = tokens[idx - 1]
  if is_ident(prev, "function") or is_punct(prev, ":") then
    return false
  end
  if not is_punct(prev, ".") then
    return true
  end
  -- Dotted `suite.test(...)` needs a top-level `function` arg so unrelated `.test(x)` skips.
  local depth = 0
  for j = idx + 1, close_idx do
    local tok = tokens[j]
    if is_punct(tok, "(") then
      depth = depth + 1
    elseif is_punct(tok, ")") then
      depth = depth - 1
    elseif depth == 1 and is_ident(tok, "function") then
      return true
    end
  end
  return false
end

local function extract_test_name(tokens, start_idx, end_idx)
  local parts = {}
  local depth = 0
  for i = start_idx, end_idx do
    local tok = tokens[i]
    if is_punct(tok, "(") then
      depth = depth + 1
    elseif is_punct(tok, ")") then
      depth = depth - 1
    elseif depth == 0 and is_punct(tok, ",") then
      break
    elseif depth == 0 and tok.kind == "str" then
      table.insert(parts, tok.val)
    end
  end
  return #parts > 0 and table.concat(parts) or "<dynamic>"
end

local function count_top_level_ands(tokens, open_paren_idx, limit_idx)
  local nest = 0
  local ands = 0
  for m = open_paren_idx, limit_idx do
    local tok = tokens[m]
    if is_punct(tok, "(") or is_punct(tok, "{") or is_punct(tok, "[") then
      nest = nest + 1
    elseif is_punct(tok, ")") or is_punct(tok, "}") or is_punct(tok, "]") then
      nest = nest - 1
      if nest == 0 then
        break
      end
    elseif tok.kind == "ident" and BLOCK_OPEN[tok.val] then
      nest = nest + 1
    elseif tok.kind == "ident" and BLOCK_CLOSE[tok.val] then
      nest = nest - 1
    elseif nest == 1 and is_punct(tok, ",") then
      break
    elseif nest == 1 and is_ident(tok, "and") then
      ands = ands + 1
    end
  end
  return ands
end

---@param rel string
---@param content string
---@return string[]
local function check_file_content(rel, content)
  local tokens = tokenize_lua(content)
  local integration_calls = collect_integration_calls(tokens)
  local errs = {}
  local n = #tokens
  local i = 1

  while i <= n do
    if is_ident(tokens[i], "test") and is_punct(tokens[i + 1], "(") then
      local close_idx = find_matching_paren(tokens, i + 1)
      if close_idx and is_test_call(tokens, i, close_idx) then
        local start_line = tokens[i].line
        local end_line = tokens[close_idx].line
        local loc = end_line - start_line + 1
        local name = extract_test_name(tokens, i + 2, close_idx - 1)
        local verify_asserts = 0
        local logical_checks = 0
        local is_integration = false
        local compound_lines = {}

        for k = i + 2, close_idx - 1 do
          local tok = tokens[k]
          if tok.kind == "ident" and is_punct(tokens[k + 1], "(") then
            if tok.val == "assert" or vim.startswith(tok.val, "assert_") then
              local prev = tokens[k - 1]
              if not is_ident(prev, "function") and not is_punct(prev, "=") then
                verify_asserts = verify_asserts + 1
                if tok.val == "assert" then
                  local ands = count_top_level_ands(tokens, k + 1, close_idx)
                  logical_checks = logical_checks + 1 + ands
                  if ands >= 1 then
                    table.insert(compound_lines, tok.line)
                  end
                else
                  logical_checks = logical_checks + 1
                end
              end
            elseif integration_calls[tok.val] then
              is_integration = true
            end
          end
        end

        local max_lines = is_integration and M.LIMITS.integration_max_lines
          or M.LIMITS.pure_max_lines
        if loc > max_lines then
          table.insert(
            errs,
            string.format(
              "[max-lines] %s:%d (%s) %q has %d lines (limit %d)",
              rel,
              start_line,
              is_integration and "integration" or "pure",
              name,
              loc,
              max_lines
            )
          )
        end
        if verify_asserts > M.LIMITS.max_verify_asserts then
          table.insert(
            errs,
            string.format(
              "[max-asserts] %s:%d %q has %d verification asserts (limit %d)",
              rel,
              start_line,
              name,
              verify_asserts,
              M.LIMITS.max_verify_asserts
            )
          )
        end
        if logical_checks > M.LIMITS.max_logical_checks then
          table.insert(
            errs,
            string.format(
              "[max-asserts] %s:%d %q has %d logical checks (limit %d)",
              rel,
              start_line,
              name,
              logical_checks,
              M.LIMITS.max_logical_checks
            )
          )
        end
        for _, cline in ipairs(compound_lines) do
          table.insert(
            errs,
            string.format(
              "[compound-assert] %s:%d %q chains assertions with `and`; use separate asserts",
              rel,
              cline,
              name
            )
          )
        end

        i = close_idx + 1
      else
        i = i + 1
      end
    else
      i = i + 1
    end
  end

  return errs
end

---@param files table<string, string>
---@param allowlist? table<string, boolean>
---@return string[]
function M.check_snapshot(files, allowlist)
  local ratchet = allowlist or RATCHET_ALLOWLIST
  local errs = {}

  for _, rel in ipairs(sorted_keys(files)) do
    local file_errs = check_file_content(rel, files[rel])
    if ratchet[rel] then
      if #file_errs == 0 then
        table.insert(
          errs,
          string.format(
            "[stale-allowlist] %s passes all test_guard rules; remove it from RATCHET_ALLOWLIST",
            rel
          )
        )
      end
    else
      for _, msg in ipairs(file_errs) do
        table.insert(errs, msg)
      end
    end
  end

  for _, rel in ipairs(sorted_keys(ratchet)) do
    if files[rel] == nil then
      table.insert(
        errs,
        string.format(
          "[stale-allowlist] %s no longer exists; remove it from RATCHET_ALLOWLIST",
          rel
        )
      )
    end
  end

  return errs
end

---@param repo_root string
---@return table<string, string>
local function list_test_files(repo_root)
  local root = repo_root:gsub("\\", "/"):gsub("/+$", "")
  local files = {}
  local found = vim.fn.glob(root .. "/tests/test_*.lua", true, true)
  table.sort(found)
  for _, abs in ipairs(found) do
    if vim.fn.filereadable(abs) == 1 then
      local rel = abs:gsub("\\", "/"):sub(#root + 2)
      files[rel] = table.concat(vim.fn.readfile(abs), "\n")
    end
  end
  return files
end

---@param repo_root string
function M.run_guard(repo_root)
  local errs = M.check_snapshot(list_test_files(repo_root))
  if #errs > 0 then
    error("Test guard failed:\n  " .. table.concat(errs, "\n  "))
  end
end

function M.run_self_tests()
  local empty = {}

  local clean_pure = table.concat({
    'test("single behavior pure test", function()',
    "  local res = assert(get_item())",
    "  local cond = true",
    "  -- assert(a and b) inside comment is ignored",
    '  assert(res.ok == true, "ok and ready")',
    "  assert(res.val == (cond and 1 or 2))",
    "  assert(vim.wait(50, function() return res.a and res.b end))",
    "end)",
  }, "\n")
  assert(
    #M.check_snapshot({ ["tests/test_clean.lua"] = clean_pure }, empty) == 0,
    "clean pure unit test with setup unwrap, ternary, and callback must pass"
  )

  local pad55 = {}
  table.insert(pad55, 'test("oversized pure", function()')
  for n = 1, 52 do
    table.insert(pad55, string.format("  local v%d = %d", n, n))
  end
  table.insert(pad55, "  assert(v1 == 1)")
  table.insert(pad55, "end)")
  local pure_line_errs =
    M.check_snapshot({ ["tests/test_pure_long.lua"] = table.concat(pad55, "\n") }, empty)
  assert(
    #pure_line_errs == 1 and vim.startswith(pure_line_errs[1], "[max-lines]"),
    "pure test over 50 lines must fail [max-lines]"
  )

  local wrapped_integ = {
    "local function with_custom_env(fn)",
    '  helpers.with_workspace("p", fn)',
    "end",
    'test("integration within 100 lines", function()',
    "  with_custom_env(function()",
  }
  for n = 1, 60 do
    table.insert(wrapped_integ, string.format("    local v%d = %d", n, n))
  end
  table.insert(wrapped_integ, "    assert(v1 == 1)")
  table.insert(wrapped_integ, "  end)")
  table.insert(wrapped_integ, "end)")
  assert(
    #M.check_snapshot({ ["tests/test_integ_ok.lua"] = table.concat(wrapped_integ, "\n") }, empty)
      == 0,
    "integration test via transitive helper up to 100 lines must pass"
  )

  local long_integ =
    { 'test("oversized integration", function()', '  with_workspace("p", function()' }
  for n = 1, 100 do
    table.insert(long_integ, string.format("    local v%d = %d", n, n))
  end
  table.insert(long_integ, "    assert(v1 == 1)")
  table.insert(long_integ, "  end)")
  table.insert(long_integ, "end)")
  local integ_line_errs =
    M.check_snapshot({ ["tests/test_integ_long.lua"] = table.concat(long_integ, "\n") }, empty)
  assert(
    #integ_line_errs == 1 and vim.startswith(integ_line_errs[1], "[max-lines]"),
    "integration test over 100 lines must fail [max-lines]"
  )

  local many_asserts = { 'test("too many asserts", function()' }
  for n = 1, 4 do
    table.insert(many_asserts, string.format("  local s%d = assert(setup(%d))", n, n))
  end
  for n = 1, 13 do
    table.insert(many_asserts, string.format("  assert(v == %d)", n))
  end
  table.insert(many_asserts, "end)")
  local assert_errs =
    M.check_snapshot({ ["tests/test_asserts.lua"] = table.concat(many_asserts, "\n") }, empty)
  assert(
    #assert_errs == 1 and vim.startswith(assert_errs[1], "[max-asserts]"),
    "more than 12 verification asserts must fail [max-asserts]"
  )

  local compound_src = table.concat({
    'suite.test("chained checks", function()',
    "  assert(a == 1 and b == 2)",
    "  assert(a == 1 and b == 2 and c == 3 and d == 4 and e == 5 and f == 6"
      .. " and g == 7 and h == 8 and i == 9 and j == 10 and k == 11 and l == 12"
      .. " and m == 13 and n == 14 and o == 15 and p == 16 and q == 17)",
    "  local ignored = matcher.test(x)",
    "end)",
  }, "\n")
  local comp_errs = M.check_snapshot({ ["tests/test_compound.lua"] = compound_src }, empty)
  assert(#comp_errs == 3, "must report 1 logical-check overflow and 2 compound-assert errors")
  assert(vim.startswith(comp_errs[1], "[max-asserts]"))
  assert(vim.startswith(comp_errs[2], "[compound-assert]"))
  assert(vim.startswith(comp_errs[3], "[compound-assert]"))

  local eq_assert_src = table.concat({
    'test("equality before assert counts as verify", function()',
    "  assert(x == assert(y and z))",
    "end)",
  }, "\n")
  local eq_errs = M.check_snapshot({ ["tests/test_eq_assert.lua"] = eq_assert_src }, empty)
  assert(
    #eq_errs == 1 and vim.startswith(eq_errs[1], "[compound-assert]"),
    "`==` before nested assert must not be confused with `=` setup unwrap"
  )

  local ratchet_ok = M.check_snapshot(
    { ["tests/test_legacy.lua"] = compound_src },
    { ["tests/test_legacy.lua"] = true }
  )
  assert(#ratchet_ok == 0, "allowlisted legacy file with violations must pass during migration")

  local stale_clean = M.check_snapshot(
    { ["tests/test_clean.lua"] = clean_pure },
    { ["tests/test_clean.lua"] = true }
  )
  assert(
    #stale_clean == 1 and vim.startswith(stale_clean[1], "[stale-allowlist]"),
    "clean file left in allowlist must fail [stale-allowlist]"
  )

  local stale_missing = M.check_snapshot({}, { ["tests/test_deleted.lua"] = true })
  assert(
    #stale_missing == 1 and vim.startswith(stale_missing[1], "[stale-allowlist]"),
    "deleted file left in allowlist must fail [stale-allowlist]"
  )
end

return M
