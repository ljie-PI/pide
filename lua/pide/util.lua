--- Shared path, event/cleanup, window/buffer, and statusline primitives.
local M = {}

local uv = vim.uv

local token_seq = 0

---@return string
function M.unique_token()
  token_seq = token_seq + 1
  return string.format("%d-%d-%d", vim.fn.getpid(), uv.hrtime(), token_seq)
end

---@return boolean
function M.is_windows()
  return vim.fn.has("win32") == 1
end

---@param path string
---@return string
function M.strip_trailing_slash(path)
  if #path > 1 and vim.endswith(path, "/") then
    return path:sub(1, -2)
  end
  return path
end

-- Windows canonical form: "/" separators, collapsed duplicate slashes (UNC prefix "//" and
-- drive root "C:/" preserved), no trailing slash ("/" and "C:/" kept), uppercase drive letter.
local function normalize_win_form(path)
  local p = path:gsub("\\", "/")
  if vim.startswith(p, "//") then
    p = "//" .. p:sub(3):gsub("/+", "/")
  else
    p = p:gsub("/+", "/")
  end
  p = p:gsub("^(%a:)", string.upper)
  if #p > 1 and vim.endswith(p, "/") and not p:match("^%a:/$") then
    p = p:sub(1, -2)
  end
  return p
end

---@param p string
---@param is_win boolean
---@return boolean
function M.is_abs_path_for(p, is_win)
  if is_win then
    -- Raw UNC ("\\server\share") must count as absolute so resolve_path never joins a base
    -- onto it; normalized UNC ("//server/share") is covered by the "/" prefix rule.
    return vim.startswith(p, "/") or vim.startswith(p, "\\\\") or p:match("^[A-Za-z]:[/\\]") ~= nil
  end
  return vim.startswith(p, "/")
end

---@param path string
---@param is_win boolean
---@return string
local function expand_for(path, is_win)
  if not is_win then
    return M.strip_trailing_slash(vim.fn.fnamemodify(path, ":p"))
  end
  -- fnamemodify(":p") on a POSIX host would treat "C:\..." as relative, so Windows-absolute
  -- inputs skip expansion; on Windows itself ":p" is a no-op for them.
  local raw = M.is_abs_path_for(path, true) and path or vim.fn.fnamemodify(path, ":p")
  return normalize_win_form(raw)
end

---@param path string
---@return string
function M.expand_path(path)
  return expand_for(path, M.is_windows())
end

---@param path string
---@param is_win boolean
---@param realpath_fn? fun(path: string): string|nil
---@return string # realpath when it exists, otherwise the expanded form; Windows input is
--- canonicalized (separators, duplicate-slash collapse, trailing slash, drive letter case)
function M.normalize_path_for(path, is_win, realpath_fn)
  local win = is_win == true
  local expanded = expand_for(path, win)
  local resolve_real = realpath_fn
  -- Skip host fs_realpath when simulating the opposite platform without an injected resolver.
  if resolve_real == nil and win == M.is_windows() then
    resolve_real = uv.fs_realpath
  end
  local real = resolve_real and resolve_real(expanded) or nil
  if real then
    return win and normalize_win_form(real) or real
  end
  return expanded
end

---@param path string
---@return string
function M.normalize_path(path)
  return M.normalize_path_for(path, M.is_windows())
end

---@param p string
---@return boolean # true for "/" (and raw "\\" UNC); Windows also accepts "X:/" and "X:\"
function M.is_abs_path(p)
  return M.is_abs_path_for(p, M.is_windows())
end

---@param a string  -- must already be normalize_path'd
---@param b string  -- must already be normalize_path'd
---@param is_win boolean
---@return boolean
function M.path_eq_for(a, b, is_win)
  if is_win then
    return a:lower() == b:lower()
  end
  return a == b
end

---@param a string  -- must already be normalize_path'd
---@param b string  -- must already be normalize_path'd
---@return boolean  -- Windows compares case-insensitively
function M.path_eq(a, b)
  return M.path_eq_for(a, b, M.is_windows())
end

---@param base string
---@param raw_path string|nil
---@param is_win boolean
---@param realpath_fn? fun(path: string): string|nil
---@return string|nil # nil for empty raw_path; absolute paths are normalized as-is,
--- otherwise base .. "/" .. raw_path is normalized
function M.resolve_path_for(base, raw_path, is_win, realpath_fn)
  local trimmed = vim.trim(raw_path or "")
  if trimmed == "" then
    return nil
  end
  local joined = M.is_abs_path_for(trimmed, is_win) and trimmed or (base .. "/" .. trimmed)
  return M.normalize_path_for(joined, is_win, realpath_fn)
end

---@param base string
---@param raw_path string|nil
---@return string|nil
function M.resolve_path(base, raw_path)
  return M.resolve_path_for(base, raw_path, M.is_windows())
end

---@param real_path string  -- must already be normalize_path'd
---@param real_root string  -- must already be normalize_path'd
---@param is_win boolean
---@return boolean
function M.is_normalized_path_within_for(real_path, real_root, is_win)
  if is_win then
    local pl, rl = real_path:lower(), real_root:lower()
    if rl:match("^%a:/$") then
      return pl:sub(1, 2) == rl:sub(1, 2)
    end
    return pl == rl or vim.startswith(pl, rl .. "/")
  end
  if real_root == "/" then
    return vim.startswith(real_path, "/")
  end
  return real_path == real_root or vim.startswith(real_path, real_root .. "/")
end

---@param real_path string  -- must already be normalize_path'd
---@param real_root string  -- must already be normalize_path'd
---@return boolean
function M.is_normalized_path_within(real_path, real_root)
  return M.is_normalized_path_within_for(real_path, real_root, M.is_windows())
end

-- Slicing is pure string logic so every root form is unit-testable on any platform.
-- Drive roots keep their trailing "/" as part of the root, so the slice starts one
-- character earlier than for regular roots.
---@param real_path string  -- must already be normalize_path'd and strictly inside real_root
---@param real_root string  -- must already be normalize_path'd ("/", "C:/", or deeper)
---@return string # the part of real_path after the root separator
function M.strip_root(real_path, real_root)
  if real_root == "/" then
    return real_path:sub(2)
  end
  if real_root:match("^%a:/$") then
    return real_path:sub(#real_root + 1)
  end
  return real_path:sub(#real_root + 2)
end

---@param path string
---@param root string
---@return boolean
function M.is_path_within(path, root)
  local is_win = M.is_windows()
  return M.is_normalized_path_within_for(
    M.normalize_path_for(path, is_win),
    M.normalize_path_for(root, is_win),
    is_win
  )
end

---@class PideEmitter
---@field on fun(fn: fun(...)): fun()  -- returns an idempotent unsubscribe removing every match
---@field emit fun(...): string[]|nil  -- calls a listener snapshot under pcall; returns error list
---@field clear fun()  -- removes all listeners

---@return PideEmitter
function M.new_emitter()
  local listeners = {}
  local function on(fn)
    table.insert(listeners, fn)
    return function()
      for i = #listeners, 1, -1 do
        if listeners[i] == fn then
          table.remove(listeners, i)
        end
      end
    end
  end
  local function emit(...)
    local errs = nil
    for _, fn in ipairs(vim.list_slice(listeners)) do
      local ok, err = pcall(fn, ...)
      if not ok then
        errs = errs or {}
        table.insert(errs, tostring(err))
      end
    end
    return errs
  end
  return {
    on = on,
    emit = emit,
    clear = function()
      listeners = {}
    end,
  }
end

---@class PideDisposables
---@field add fun(fn: fun()|fun()[])  -- appends one cleanup or a list of cleanups
---@field dispose fun()  -- runs cleanups in reverse order; clears the registry first so an
--- erroring cleanup cannot break dispose idempotence

---@return PideDisposables
function M.new_disposables()
  local items = {}
  local function add(fn)
    if type(fn) == "table" then
      for _, f in ipairs(fn) do
        table.insert(items, f)
      end
    else
      table.insert(items, fn)
    end
  end
  local function dispose()
    local pending = items
    items = {}
    for i = #pending, 1, -1 do
      pending[i]()
    end
  end
  return { add = add, dispose = dispose }
end

---@param cwd string
---@param args string[]
---@param opts? { env?: table<string, string>, stdin?: string|string[], text?: boolean }
---@return string|nil, string|nil
function M.run_git(cwd, args, opts)
  local cmd = { "git", "-C", cwd }
  for _, arg in ipairs(args) do
    table.insert(cmd, arg)
  end
  local text_mode = not (type(opts) == "table" and opts.text == false)
  local sys_opts = { text = text_mode }
  if type(opts) == "table" then
    if type(opts.env) == "table" then
      sys_opts.env = opts.env
    end
    if opts.stdin ~= nil then
      sys_opts.stdin = opts.stdin
    end
  end
  local res = vim.system(cmd, sys_opts):wait()
  if res.code ~= 0 then
    return nil, vim.trim(res.stderr or res.stdout or "git command failed")
  end
  return res.stdout or "", nil
end

---@param s string
---@return boolean
local function is_remote_url(s)
  return s:match("^[%a][%w+.-]*://") ~= nil or s:match("^[^@%s]+@[^:/%s]+:") ~= nil
end

---@param value any
---@return string|nil
function M.normalize_remote_url(value)
  local s = type(value) == "string" and M.non_empty(vim.trim(value)) or nil
  if not s then
    return nil
  end
  if not is_remote_url(s) and M.is_abs_path(s) then
    return M.normalize_path(s)
  end
  return s
end

---@param a any
---@param b any
---@return boolean
function M.remote_url_eq(a, b)
  local na = M.normalize_remote_url(a)
  local nb = M.normalize_remote_url(b)
  if na == nil and nb == nil then
    return a == nil and b == nil
  end
  if na == nil or nb == nil then
    return false
  end
  if
    not is_remote_url(na)
    and not is_remote_url(nb)
    and M.is_abs_path(na)
    and M.is_abs_path(nb)
  then
    return M.path_eq(na, nb)
  end
  return na == nb
end

---@param path string|nil
---@return string|nil
local function clean_repo_path(path)
  local cleaned = vim.trim(type(path) == "string" and path or "")
  cleaned = cleaned:gsub("^/+", "")
  cleaned = cleaned:gsub("/+$", "")
  cleaned = cleaned:gsub("%.git$", "")
  cleaned = cleaned:gsub("/+$", "")
  if cleaned == "" or not cleaned:find("/", 1, true) or cleaned:find("%s") then
    return nil
  end
  return cleaned
end

---@param remote_url string|nil
---@return string|nil
function M.parse_repo_slug(remote_url)
  local trimmed = type(remote_url) == "string" and M.non_empty(vim.trim(remote_url)) or nil
  if not trimmed then
    return nil
  end

  local http_rest = trimmed:match("^https?://(.+)$")
  if http_rest then
    local authority, path = http_rest:match("^([^/%s]+)/(.+)$")
    if authority and path then
      local host = authority:gsub("^[^@]+@", "")
      return host ~= "" and clean_repo_path(path) or nil
    end
    return nil
  end

  local ssh_rest = trimmed:match("^ssh://(.+)$")
  if ssh_rest then
    local authority, path = ssh_rest:match("^([^/%s]+)/(.+)$")
    if authority and path then
      local host = authority:gsub("^[^@]+@", ""):gsub(":%d+$", "")
      return host ~= "" and clean_repo_path(path) or nil
    end
    return nil
  end

  local _, scp_path = trimmed:match("^[^@%s]+@([^:/%s]+):(.+)$")
  if scp_path then
    return clean_repo_path(scp_path)
  end

  local _, git_path = trimmed:match("^git://([^/%s]+)/(.+)$")
  if git_path then
    return clean_repo_path(git_path)
  end

  return nil
end

---@param cwd string
---@param branch string
---@param explicit_remote? string
---@return string remote, string|nil remote_url
function M.read_git_remote(cwd, branch, explicit_remote)
  local cfg_out = M.run_git(cwd, {
    "config",
    "--get-regexp",
    "^(branch\\..*\\.remote|remote\\..*\\.url)$",
  })
  local branch_remote = nil
  local remote_urls = {}
  local first_remote = nil
  local branch_key = (type(branch) == "string" and branch ~= "" and branch ~= "HEAD")
      and ("branch." .. branch .. ".remote")
    or nil

  if type(cfg_out) == "string" and cfg_out ~= "" then
    for line in cfg_out:gmatch("[^\r\n]+") do
      local key, val = line:match("^(%S+)%s+(.*)$")
      if key and val then
        val = M.non_empty(vim.trim(val))
        if val then
          if branch_key and key == branch_key then
            branch_remote = val
          else
            local rname = key:match("^remote%.(.+)%.url$")
            if rname and not remote_urls[rname] then
              remote_urls[rname] = val
              if not first_remote then
                first_remote = rname
              end
            end
          end
        end
      end
    end
  end

  local remote = (type(explicit_remote) == "string" and M.non_empty(vim.trim(explicit_remote)))
    or branch_remote
    or (remote_urls["origin"] and "origin")
    or first_remote
    or "origin"

  return remote, M.normalize_remote_url(remote_urls[remote])
end

---@param val any
---@return string|nil  -- val when it is a non-empty string, otherwise nil
function M.non_empty(val)
  return type(val) == "string" and val ~= "" and val or nil
end

---@param val number
---@param min_v number
---@param max_v number
---@return number
function M.clamp(val, min_v, max_v)
  return math.max(min_v, math.min(max_v, val))
end

---@param text any
---@return string
function M.escape_statusline(text)
  return (tostring(text or ""):gsub("%%", "%%%%"))
end

---@param mod string  -- module path reachable from v:lua.require
---@param fn string  -- exported handler name on mod
---@param arg integer  -- value passed to the handler when the segment is clicked
---@param text string  -- displayed label
---@return string
function M.click_seg(mod, fn, arg, text)
  return string.format("%%%d@v:lua.require'%s'.%s@%s%%X", arg, mod, fn, text)
end

---@param win integer
---@param saved_fold? { foldmethod: string, foldenable: boolean }
function M.clear_panel_window_opts(win, saved_fold)
  if not win or not vim.api.nvim_win_is_valid(win) then
    return
  end
  vim.wo[win].winfixbuf = false
  vim.wo[win].winfixheight = false
  vim.wo[win].winfixwidth = false
  vim.wo[win].winbar = ""
  local fm, fe = vim.go.foldmethod, vim.go.foldenable
  if saved_fold then
    fm, fe = saved_fold.foldmethod, saved_fold.foldenable
  end
  vim.api.nvim_set_option_value("foldmethod", fm, { scope = "local", win = win })
  vim.api.nvim_set_option_value("foldenable", fe, { scope = "local", win = win })
end

---@param win integer|nil
---@param tab integer
---@return boolean
function M.is_valid_win_in_tab(win, tab)
  return win ~= nil and vim.api.nvim_win_is_valid(win) and vim.api.nvim_win_get_tabpage(win) == tab
end

---@param win integer
---@return boolean
function M.is_floating_win(win)
  return vim.api.nvim_win_get_config(win).relative ~= ""
end

---@param buf integer
---@param lines string[]
function M.write_readonly_lines(buf, lines)
  vim.bo[buf].modifiable = true
  vim.api.nvim_buf_set_lines(buf, 0, -1, false, lines)
  vim.bo[buf].modifiable = false
  vim.bo[buf].modified = false
end

---@param win integer|nil
function M.safe_close_win(win)
  if win and vim.api.nvim_win_is_valid(win) then
    pcall(vim.api.nvim_win_close, win, true)
  end
end

---@param buf integer|nil
function M.safe_delete_buf(buf)
  if buf and vim.api.nvim_buf_is_valid(buf) then
    pcall(vim.api.nvim_buf_delete, buf, { force = true })
  end
end

---@param text string|nil
---@param max_width integer
---@return string
function M.truncate_display_width(text, max_width)
  local collapsed = vim.trim((text or ""):gsub("[\r\n\t]+", " "):gsub("%s+", " "))
  if collapsed == "" or not max_width or max_width <= 0 then
    return ""
  end
  if vim.fn.strdisplaywidth(collapsed) <= max_width then
    return collapsed
  end
  if max_width <= 3 then
    return string.rep(".", max_width)
  end
  local budget = max_width - 3
  local total_chars = vim.fn.strchars(collapsed)
  local lo, hi = 0, total_chars
  while lo < hi do
    local mid = math.ceil((lo + hi) / 2)
    if vim.fn.strdisplaywidth(vim.fn.strcharpart(collapsed, 0, mid)) <= budget then
      lo = mid
    else
      hi = mid - 1
    end
  end
  return vim.trim(vim.fn.strcharpart(collapsed, 0, lo)) .. "..."
end

---@param text string|nil
---@return string[]
function M.split_lines(text)
  if not text or text == "" then
    return {}
  end
  return vim.split(tostring(text):gsub("\r\n", "\n"), "\n", { plain = true })
end

---@param v any
---@return boolean
function M.is_json_object(v)
  return type(v) == "table" and not vim.islist(v)
end

-- Accepts empty `{}` (JSON `[]`): empty Lua maps encode as `[]` without `vim.empty_dict()`.
---@param v any
---@return boolean
function M.is_json_map(v)
  return type(v) == "table" and (not vim.islist(v) or next(v) == nil)
end

---@param list string[]|nil
---@param values string[]|nil
---@return string[]
function M.append_unique(list, values)
  local out = {}
  local seen = {}
  for _, v in ipairs(list or {}) do
    if type(v) == "string" and v ~= "" and not seen[v] then
      seen[v] = true
      table.insert(out, v)
    end
  end
  for _, v in ipairs(values or {}) do
    if type(v) == "string" and v ~= "" and not seen[v] then
      seen[v] = true
      table.insert(out, v)
    end
  end
  return out
end

---@param msg string
---@param level integer
function M.notify(msg, level)
  vim.notify(msg, level, { title = "pide.nvim" })
end

return M
