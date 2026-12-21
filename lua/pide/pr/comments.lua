--- Read-only PR review thread fetching (GraphQL pagination) and one-way local import.
local comments = require("pide.comments")
local pr_gh = require("pide.pr.gh")
local pr_status = require("pide.pr.status")
local ui = require("pide.ui")
local util = require("pide.util")
local workspace = require("pide.workspace")

local M = {}

local DEFAULT_THREADS_PAGE_SIZE = 50
local DEFAULT_COMMENTS_PAGE_SIZE = 50
local MAX_PAGES = 50

local COMMENT_CONNECTION_FIELDS = [[
            pageInfo {
              hasNextPage
              endCursor
            }
            nodes {
              id
              databaseId
              body
              url
              path
              line
              originalLine
              startLine
              originalStartLine
              diffHunk
              outdated
              commit { oid }
              originalCommit { oid }
              author { login }
              replyTo { id databaseId }
              createdAt
              updatedAt
            }]]

local THREADS_QUERY = string.format(
  [[
query(
  $owner: String!,
  $name: String!,
  $number: Int!,
  $threadsPageSize: Int!,
  $commentsPageSize: Int!,
  $threadsCursor: String
) {
  repository(owner: $owner, name: $name) {
    pullRequest(number: $number) {
      number
      url
      baseRefOid
      reviewThreads(first: $threadsPageSize, after: $threadsCursor) {
        pageInfo {
          hasNextPage
          endCursor
        }
        nodes {
          id
          isResolved
          isOutdated
          path
          line
          originalLine
          startLine
          originalStartLine
          diffSide
          comments(first: $commentsPageSize) {
%s
          }
        }
      }
    }
  }
}
]],
  COMMENT_CONNECTION_FIELDS
)

local THREAD_REPLIES_QUERY = string.format(
  [[
query($threadId: ID!, $commentsPageSize: Int!, $commentsCursor: String) {
  node(id: $threadId) {
    ... on PullRequestReviewThread {
      id
      isResolved
      isOutdated
      comments(first: $commentsPageSize, after: $commentsCursor) {
%s
      }
    }
  }
}
]],
  COMMENT_CONNECTION_FIELDS
)

local cache_by_ws = {}
local change_emitter = util.new_emitter()
local ws_event_unsub = nil

---@param ws_id string
local function clear_cached_review_comments(ws_id)
  if cache_by_ws[ws_id] == nil then
    return
  end
  cache_by_ws[ws_id] = nil
  change_emitter.emit({ ws_id = ws_id, cached = false })
end

---@param ev table|nil
local function handle_workspace_event(ev)
  if type(ev) ~= "table" or not ev.ws_id then
    return
  end
  local ws_id = ev.ws_id
  local cached = cache_by_ws[ws_id]
  if not cached then
    return
  end
  if ev.type == "workspace_archived" or ev.type == "workspace_closed" then
    clear_cached_review_comments(ws_id)
    return
  end
  if ev.type == "workspace_status_changed" and type(ev.status) == "table" then
    local next_branch = util.non_empty(ev.status.branch)
    local cached_branch = cached.target and util.non_empty(cached.target.branch) or nil
    if next_branch and cached_branch and cached_branch ~= next_branch then
      clear_cached_review_comments(ws_id)
    end
  end
end

local function ensure_hooks()
  if not ws_event_unsub then
    ws_event_unsub = workspace.on_event(handle_workspace_event)
  end
end

---@param ws_id string
---@param result table
local function set_cached_review_comments(ws_id, result)
  ensure_hooks()
  cache_by_ws[ws_id] = result
  change_emitter.emit({ ws_id = ws_id, cached = true })
end

---@param v any
---@return any
local function nil_if_json_null(v)
  if v == nil or v == vim.NIL then
    return nil
  end
  return v
end

---@param v any
---@return integer|nil
local function opt_pos_int(v)
  local n = tonumber(nil_if_json_null(v))
  if n and n >= 1 then
    return math.floor(n)
  end
  return nil
end

---@param v any
---@return boolean|nil
local function opt_bool(v)
  local raw = nil_if_json_null(v)
  if raw == true then
    return true
  end
  if raw == false then
    return false
  end
  return nil
end

---@param is_resolved boolean|nil
---@return "resolved"|"unresolved"|"unknown"
local function resolution_status_of(is_resolved)
  if is_resolved == true then
    return "resolved"
  end
  if is_resolved == false then
    return "unresolved"
  end
  return "unknown"
end

---@param raw_side string|nil
---@return "modified"|"base", string|nil
local function normalize_side(raw_side)
  local s = util.non_empty(nil_if_json_null(raw_side))
  if not s then
    return "modified", nil
  end
  local upper = s:upper()
  if upper == "LEFT" or upper == "BASE" then
    return "base", upper
  end
  return "modified", upper
end

---@param item table|nil
---@return boolean
local function is_base_side(item)
  local s = type(item) == "table" and util.non_empty(item.side) or nil
  if not s then
    return false
  end
  local upper = s:upper()
  return upper == "LEFT" or upper == "BASE"
end

---@param repo string|nil
---@return string|nil owner, string|nil name
local function split_repo(repo)
  local s = util.non_empty(repo and vim.trim(repo) or nil)
  if not s then
    return nil, nil
  end
  local owner, name = s:match("^([^/%s]+)/([^/%s]+)$")
  return owner, name
end

---@param ws table
---@param opts? table
---@return table|nil, string|nil
local function resolve_pr_target(ws, opts)
  opts = opts or {}
  local cached = pr_status.get_cached_status(ws.id)
  local pr_url = util.non_empty(opts.pr_url) or (cached and cached.pr and cached.pr.url) or nil
  local parsed_url = pr_gh.parse_pr_url(pr_url)

  local repo = util.non_empty(opts.repo)
    or (parsed_url and parsed_url.repo)
    or (cached and cached.pr and cached.pr.base_repo)
    or (cached and cached.target and cached.target.repo)
    or nil
  local pr_number = opt_pos_int(opts.pr_number)
    or (parsed_url and parsed_url.number)
    or (cached and cached.pr and cached.pr.number)
    or (cached and cached.target and cached.target.pr_number)
    or nil
  local host = util.non_empty(opts.host)
    or (parsed_url and parsed_url.host)
    or (cached and cached.target and pr_gh.parse_repo_host(cached.target.remote_url))
    or nil
  local base_sha = util.non_empty(opts.base_sha)
    or util.non_empty(opts.base_ref)
    or (cached and cached.pr and util.non_empty(cached.pr.base_sha))
    or nil

  if not repo or not host then
    local remote = util.non_empty(opts.remote)
      or (cached and cached.target and cached.target.remote)
      or pr_gh.resolve_remote(ws.root, ws.branch, nil, nil)
    local remote_url = util.run_git(ws.root, { "remote", "get-url", remote })
    if type(remote_url) == "string" and vim.trim(remote_url) ~= "" then
      repo = repo or pr_gh.parse_repo_slug(remote_url)
      host = host or pr_gh.parse_repo_host(remote_url)
    end
  end

  local branch_out = util.run_git(ws.root, { "symbolic-ref", "--quiet", "--short", "HEAD" })
  local live_branch = util.non_empty(branch_out and vim.trim(branch_out) or nil)
  if not pr_number and live_branch then
    local view_res =
      pr_gh.pr_view(ws.root, live_branch, { repo = repo, timeout_ms = opts.timeout_ms })
    if view_res.ok and view_res.pr then
      pr_number = view_res.pr.number
      pr_url = pr_url or view_res.pr.url
      base_sha = base_sha or util.non_empty(view_res.pr.base_sha)
      local p = pr_gh.parse_pr_url(view_res.pr.url)
      repo = repo or view_res.pr.base_repo or (p and p.repo)
      host = host or (p and p.host)
    elseif not view_res.ok then
      return nil, view_res.error or "no pull request found"
    end
  end

  local owner, name = split_repo(repo)
  if not owner or not name then
    return nil, "unable to resolve GitHub repository (owner/name)"
  end
  if not pr_number then
    return nil, "no pull request number available for current workspace"
  end

  host = (host and vim.trim(host):lower()) or "github.com"
  pr_url = pr_url or string.format("https://%s/%s/%s/pull/%d", host, owner, name, pr_number)
  local branch = live_branch
    or (cached and cached.target and util.non_empty(cached.target.branch))
    or util.non_empty(ws.branch)
    or "HEAD"

  return {
    ws_id = ws.id,
    host = host,
    repo = owner .. "/" .. name,
    owner = owner,
    name = name,
    pr_number = pr_number,
    pr_url = pr_url,
    base_sha = base_sha,
    branch = branch,
  },
    nil
end

---@param node table
---@param thread_ctx table
---@param target table
---@param pos integer
---@return table|nil
local function normalize_graphql_comment(node, thread_ctx, target, pos)
  if type(node) ~= "table" then
    return nil
  end
  local raw_id = nil_if_json_null(node.id)
  local db_id = opt_pos_int(node.databaseId)
  local comment_id = (raw_id ~= nil and util.non_empty(tostring(raw_id)))
    or (db_id ~= nil and tostring(db_id))
    or nil
  if not comment_id then
    return nil
  end

  local author = type(node.author) == "table"
      and util.non_empty(nil_if_json_null(node.author.login))
    or nil
  local reply_to = type(node.replyTo) == "table" and node.replyTo or nil
  local reply_id = nil
  if reply_to then
    local rid = nil_if_json_null(reply_to.id)
    local rdb = opt_pos_int(reply_to.databaseId)
    reply_id = (rid ~= nil and util.non_empty(tostring(rid)))
      or (rdb ~= nil and tostring(rdb))
      or nil
  end

  local outdated_flag = opt_bool(node.outdated)
  if outdated_flag == nil then
    outdated_flag = thread_ctx.is_outdated
  end

  local path = util.non_empty(nil_if_json_null(node.path)) or thread_ctx.path
  local line = opt_pos_int(node.line)
  if line == nil and outdated_flag ~= true then
    line = thread_ctx.line
  end
  local original_line = opt_pos_int(node.originalLine) or thread_ctx.original_line
  local start_line = opt_pos_int(node.startLine)
  if start_line == nil and outdated_flag ~= true then
    start_line = thread_ctx.start_line
  end
  local original_start_line = opt_pos_int(node.originalStartLine) or thread_ctx.original_start_line
  local side, raw_side = normalize_side(node.diffSide or thread_ctx.raw_side)
  local commit_id = type(node.commit) == "table"
      and util.non_empty(nil_if_json_null(node.commit.oid))
    or util.non_empty(nil_if_json_null(node.commit_id))
  local original_commit_id = type(node.originalCommit) == "table"
      and util.non_empty(nil_if_json_null(node.originalCommit.oid))
    or util.non_empty(nil_if_json_null(node.original_commit_id))
  local diff_hunk = type(nil_if_json_null(node.diffHunk)) == "string" and node.diffHunk or nil
  local is_outdated = outdated_flag == true or (line == nil and original_line ~= nil)
  local raw_body = nil_if_json_null(node.body)

  return {
    host = target.host,
    repo = target.repo,
    pr_number = target.pr_number,
    pr_url = target.pr_url,
    thread_id = thread_ctx.id,
    thread_resolved = thread_ctx.is_resolved,
    thread_resolution_status = thread_ctx.resolution_status,
    comment_id = comment_id,
    database_id = db_id,
    in_reply_to_id = reply_id,
    position_in_thread = pos,
    is_reply = reply_id ~= nil or pos > 1,
    author = author,
    body = type(raw_body) == "string" and raw_body or "",
    path = path,
    line = line,
    original_line = original_line,
    start_line = start_line,
    original_start_line = original_start_line,
    side = side,
    raw_side = raw_side,
    commit_id = commit_id,
    original_commit_id = original_commit_id,
    diff_hunk = diff_hunk,
    outdated = is_outdated,
    url = util.non_empty(nil_if_json_null(node.url)) or target.pr_url,
    created_at = util.non_empty(nil_if_json_null(node.createdAt)),
    updated_at = util.non_empty(nil_if_json_null(node.updatedAt)),
  }
end

---@param threads table[]
---@param comments_list table[]
---@return table
local function build_summary(threads, comments_list)
  local unresolved = 0
  local resolved = 0
  local unknown = 0
  for _, th in ipairs(threads) do
    if th.is_resolved == false then
      unresolved = unresolved + 1
    elseif th.is_resolved == true then
      resolved = resolved + 1
    else
      unknown = unknown + 1
    end
  end
  local outdated = 0
  for _, c in ipairs(comments_list) do
    if c.outdated then
      outdated = outdated + 1
    end
  end
  return {
    total_threads = #threads,
    unresolved_threads = unresolved,
    resolved_threads = resolved,
    unknown_threads = unknown,
    total_comments = #comments_list,
    outdated_comments = outdated,
  }
end

---@param raw_items table[]
---@param target table
---@return table[] threads, table[] flat_comments
local function group_rest_comments_into_threads(raw_items, target)
  local threads_by_root = {}
  local thread_order = {}
  local id_to_root = {}

  for _, item in ipairs(raw_items) do
    local db_id = opt_pos_int(item.id)
    local cid = util.non_empty(nil_if_json_null(item.node_id)) or (db_id and tostring(db_id))
    local reply_db = opt_pos_int(item.in_reply_to_id)
    local root_key = (reply_db and id_to_root[tostring(reply_db)])
      or (reply_db and ("rest:" .. tostring(reply_db)))
      or (db_id and ("rest:" .. tostring(db_id)))
      or ("rest:" .. tostring(cid))
    if db_id then
      id_to_root[tostring(db_id)] = root_key
    end
    if cid then
      id_to_root[cid] = root_key
    end

    local th = threads_by_root[root_key]
    if not th then
      local side, raw_side = normalize_side(item.side)
      th = {
        id = nil,
        is_resolved = nil,
        resolution_status = "unknown",
        is_outdated = opt_pos_int(item.line) == nil and opt_pos_int(item.original_line) ~= nil,
        path = util.non_empty(nil_if_json_null(item.path)),
        line = opt_pos_int(item.line),
        original_line = opt_pos_int(item.original_line),
        start_line = opt_pos_int(item.start_line),
        original_start_line = opt_pos_int(item.original_start_line),
        side = side,
        raw_side = raw_side,
        comments = {},
        partial = true,
      }
      threads_by_root[root_key] = th
      table.insert(thread_order, th)
    end

    local pos = #th.comments + 1
    local side, raw_side = normalize_side(item.side)
    local line = opt_pos_int(item.line)
    local original_line = opt_pos_int(item.original_line)
    local author = type(item.user) == "table" and util.non_empty(nil_if_json_null(item.user.login))
      or nil
    local body = type(nil_if_json_null(item.body)) == "string" and item.body or ""
    table.insert(th.comments, {
      host = target.host,
      repo = target.repo,
      pr_number = target.pr_number,
      pr_url = target.pr_url,
      thread_id = nil,
      thread_resolved = nil,
      thread_resolution_status = "unknown",
      comment_id = cid,
      database_id = db_id,
      in_reply_to_id = reply_db and tostring(reply_db) or nil,
      position_in_thread = pos,
      is_reply = reply_db ~= nil or pos > 1,
      author = author,
      body = body,
      path = util.non_empty(nil_if_json_null(item.path)),
      line = line,
      original_line = original_line,
      start_line = opt_pos_int(item.start_line),
      original_start_line = opt_pos_int(item.original_start_line),
      side = side,
      raw_side = raw_side,
      commit_id = util.non_empty(nil_if_json_null(item.commit_id)),
      original_commit_id = util.non_empty(nil_if_json_null(item.original_commit_id)),
      diff_hunk = type(nil_if_json_null(item.diff_hunk)) == "string" and item.diff_hunk or nil,
      outdated = line == nil and original_line ~= nil,
      url = util.non_empty(nil_if_json_null(item.html_url)) or target.pr_url,
      created_at = util.non_empty(nil_if_json_null(item.created_at)),
      updated_at = util.non_empty(nil_if_json_null(item.updated_at)),
    })
  end

  local flat_comments = {}
  for _, th in ipairs(thread_order) do
    for _, c in ipairs(th.comments) do
      table.insert(flat_comments, c)
    end
  end
  return thread_order, flat_comments
end

---@param ws table
---@param target table
---@param opts table
---@return table|nil, string|nil
local function fetch_rest_fallback(ws, target, opts)
  local page = 1
  local raw_items = {}
  local seen_ids = {}
  local warnings = {
    "GraphQL reviewThreads unavailable; REST fallback cannot determine thread resolution status",
  }

  while page <= MAX_PAGES do
    local endpoint = string.format(
      "repos/%s/%s/pulls/%d/comments?per_page=100&page=%d",
      target.owner,
      target.name,
      target.pr_number,
      page
    )
    local res = pr_gh.rest_get(ws.root, endpoint, {
      hostname = target.host,
      timeout_ms = opts.timeout_ms,
    })
    if not res.ok then
      if page == 1 then
        return nil, res.error or "REST review comments query failed"
      end
      table.insert(warnings, "REST pagination stopped early: " .. tostring(res.error))
      break
    end
    if type(res.data) ~= "table" or not vim.islist(res.data) or #res.data == 0 then
      break
    end
    for _, item in ipairs(res.data) do
      if type(item) == "table" then
        local cid = util.non_empty(nil_if_json_null(item.node_id))
          or (opt_pos_int(item.id) and tostring(opt_pos_int(item.id)))
          or nil
        if cid and not seen_ids[cid] then
          seen_ids[cid] = true
          table.insert(raw_items, item)
        end
      end
    end
    if #res.data < 100 then
      break
    end
    page = page + 1
  end

  local thread_order, flat_comments = group_rest_comments_into_threads(raw_items, target)
  return {
    ok = true,
    source = "rest_fallback",
    partial = true,
    warnings = warnings,
    errors = {},
    target = target,
    threads = thread_order,
    comments = flat_comments,
    summary = build_summary(thread_order, flat_comments),
    fetched_at = os.time(),
  },
    nil
end

---@param ws table
---@param th_record table
---@param conn table
---@param target table
---@param comments_page_size integer
---@param opts table
---@param append_comment_nodes fun(nodes: table[])
---@param warnings string[]
---@param gql_errors table[]
---@return boolean partial
local function fetch_thread_replies(
  ws,
  th_record,
  conn,
  target,
  comments_page_size,
  opts,
  append_comment_nodes,
  warnings,
  gql_errors
)
  local c_page_info = type(conn.pageInfo) == "table" and conn.pageInfo or {}
  local has_more_replies = c_page_info.hasNextPage == true
  local reply_cursor = util.non_empty(nil_if_json_null(c_page_info.endCursor))
  local reply_pages = 0
  local partial = false
  local tid = th_record.id

  while has_more_replies and tid and reply_cursor and reply_pages < MAX_PAGES do
    reply_pages = reply_pages + 1
    local reply_res = pr_gh.graphql(ws.root, {
      query = THREAD_REPLIES_QUERY,
      variables = {
        threadId = tid,
        commentsPageSize = comments_page_size,
        commentsCursor = reply_cursor,
      },
      hostname = target.host,
      timeout_ms = opts.timeout_ms,
    })

    if not reply_res.ok then
      th_record.partial = true
      th_record.error = reply_res.error
      partial = true
      table.insert(
        warnings,
        string.format("Thread %s reply pagination failed: %s", tid, tostring(reply_res.error))
      )
      return partial
    end

    if reply_res.partial then
      th_record.partial = true
      partial = true
      for _, err_obj in ipairs(reply_res.errors or {}) do
        table.insert(gql_errors, err_obj)
      end
    end

    local r_node = type(reply_res.data) == "table" and reply_res.data.node or nil
    local r_conn = type(r_node) == "table" and r_node.comments or nil
    if type(r_conn) ~= "table" then
      th_record.partial = true
      return true
    end

    append_comment_nodes(type(r_conn.nodes) == "table" and r_conn.nodes or {})
    local r_pi = type(r_conn.pageInfo) == "table" and r_conn.pageInfo or {}
    local next_reply_cursor = util.non_empty(nil_if_json_null(r_pi.endCursor))
    if r_pi.hasNextPage == true and next_reply_cursor and next_reply_cursor ~= reply_cursor then
      reply_cursor = next_reply_cursor
      has_more_replies = true
    else
      if r_pi.hasNextPage == true then
        th_record.partial = true
        partial = true
      end
      has_more_replies = false
    end
  end

  if has_more_replies then
    th_record.partial = true
    partial = true
  end
  return partial
end

---@param ws table
---@param th_node table
---@param target table
---@param comments_page_size integer
---@param opts table
---@param seen_thread_ids table<string, boolean>
---@param threads table[]
---@param flat_comments table[]
---@param warnings string[]
---@param gql_errors table[]
---@return boolean partial
local function process_thread_node(
  ws,
  th_node,
  target,
  comments_page_size,
  opts,
  seen_thread_ids,
  threads,
  flat_comments,
  warnings,
  gql_errors
)
  if type(th_node) ~= "table" then
    return false
  end
  local tid = util.non_empty(nil_if_json_null(th_node.id))
  if tid and seen_thread_ids[tid] then
    return false
  end
  if tid then
    seen_thread_ids[tid] = true
  end

  local is_resolved = opt_bool(th_node.isResolved)
  local side, raw_side = normalize_side(th_node.diffSide)
  local th_record = {
    id = tid,
    is_resolved = is_resolved,
    resolution_status = resolution_status_of(is_resolved),
    is_outdated = opt_bool(th_node.isOutdated),
    path = util.non_empty(nil_if_json_null(th_node.path)),
    line = opt_pos_int(th_node.line),
    original_line = opt_pos_int(th_node.originalLine),
    start_line = opt_pos_int(th_node.startLine),
    original_start_line = opt_pos_int(th_node.originalStartLine),
    side = side,
    raw_side = raw_side,
    comments = {},
    partial = false,
    error = nil,
  }

  local seen_comment_ids = {}
  local function append_comment_nodes(comment_nodes)
    for _, cnode in ipairs(comment_nodes or {}) do
      local norm = normalize_graphql_comment(cnode, th_record, target, #th_record.comments + 1)
      if norm and not seen_comment_ids[norm.comment_id] then
        seen_comment_ids[norm.comment_id] = true
        table.insert(th_record.comments, norm)
        table.insert(flat_comments, norm)
      end
    end
  end

  local conn = type(th_node.comments) == "table" and th_node.comments or {}
  append_comment_nodes(type(conn.nodes) == "table" and conn.nodes or {})

  local partial = fetch_thread_replies(
    ws,
    th_record,
    conn,
    target,
    comments_page_size,
    opts,
    append_comment_nodes,
    warnings,
    gql_errors
  )
  table.insert(threads, th_record)
  return partial
end

---@param ws_id? string
---@param opts? table
---@return table|nil, string|nil
function M.fetch_review_comments(ws_id, opts)
  opts = type(opts) == "table" and opts or {}
  local ws, ws_err = workspace.resolve(ws_id)
  if not ws then
    return nil, ws_err or "no active workspace"
  end

  local target, target_err = resolve_pr_target(ws, opts)
  if not target then
    return nil, target_err
  end

  local threads_page_size =
    math.max(1, math.floor(tonumber(opts.threads_page_size) or DEFAULT_THREADS_PAGE_SIZE))
  local comments_page_size =
    math.max(1, math.floor(tonumber(opts.comments_page_size) or DEFAULT_COMMENTS_PAGE_SIZE))

  local threads = {}
  local seen_thread_ids = {}
  local flat_comments = {}
  local warnings = {}
  local gql_errors = {}
  local partial = false

  local threads_cursor = nil
  local thread_pages = 0

  while thread_pages < MAX_PAGES do
    thread_pages = thread_pages + 1
    local vars = {
      owner = target.owner,
      name = target.name,
      number = target.pr_number,
      threadsPageSize = threads_page_size,
      commentsPageSize = comments_page_size,
    }
    if threads_cursor then
      vars.threadsCursor = threads_cursor
    end

    local res = pr_gh.graphql(ws.root, {
      query = THREADS_QUERY,
      variables = vars,
      hostname = target.host,
      timeout_ms = opts.timeout_ms,
    })

    if not res.ok then
      if thread_pages == 1 then
        local hard_fail = res.error_kind == "unavailable"
          or res.error_kind == "unauthenticated"
          or res.error_kind == "timeout"
        if not hard_fail and opts.allow_rest_fallback ~= false then
          local rest_res = fetch_rest_fallback(ws, target, opts)
          if rest_res then
            set_cached_review_comments(ws.id, rest_res)
            return vim.deepcopy(rest_res), nil
          end
        end
        return nil, res.error or "failed to fetch PR review comments"
      end
      partial = true
      table.insert(warnings, "reviewThreads pagination stopped early: " .. tostring(res.error))
      break
    end

    if res.partial then
      partial = true
      for _, err_obj in ipairs(res.errors or {}) do
        table.insert(gql_errors, err_obj)
        if err_obj.message then
          table.insert(warnings, err_obj.message)
        end
      end
    end

    local repo_data = type(res.data) == "table" and res.data.repository or nil
    local pr_data = type(repo_data) == "table" and repo_data.pullRequest or nil
    local rt = type(pr_data) == "table" and pr_data.reviewThreads or nil

    if type(pr_data) == "table" then
      if util.non_empty(nil_if_json_null(pr_data.url)) then
        target.pr_url = pr_data.url
      end
      if util.non_empty(nil_if_json_null(pr_data.baseRefOid)) then
        target.base_sha = pr_data.baseRefOid
      end
    end

    if type(rt) ~= "table" then
      if thread_pages == 1 then
        if opts.allow_rest_fallback ~= false then
          local rest_res = fetch_rest_fallback(ws, target, opts)
          if rest_res then
            set_cached_review_comments(ws.id, rest_res)
            return vim.deepcopy(rest_res), nil
          end
        end
        return nil, res.error or "pullRequest.reviewThreads missing from GraphQL response"
      end
      partial = true
      break
    end

    local nodes = type(rt.nodes) == "table" and rt.nodes or {}
    for _, th_node in ipairs(nodes) do
      if
        process_thread_node(
          ws,
          th_node,
          target,
          comments_page_size,
          opts,
          seen_thread_ids,
          threads,
          flat_comments,
          warnings,
          gql_errors
        )
      then
        partial = true
      end
    end

    local t_pi = type(rt.pageInfo) == "table" and rt.pageInfo or {}
    local next_cursor = util.non_empty(nil_if_json_null(t_pi.endCursor))
    if t_pi.hasNextPage == true and next_cursor and next_cursor ~= threads_cursor then
      if thread_pages >= MAX_PAGES then
        partial = true
        table.insert(warnings, "reviewThreads pagination reached maximum page limit")
        break
      end
      threads_cursor = next_cursor
    else
      if t_pi.hasNextPage == true then
        partial = true
        table.insert(warnings, "reviewThreads pagination cursor did not advance")
      end
      break
    end
  end

  local result = {
    ok = true,
    source = "graphql",
    partial = partial,
    warnings = warnings,
    errors = gql_errors,
    target = target,
    threads = threads,
    comments = flat_comments,
    summary = build_summary(threads, flat_comments),
    fetched_at = os.time(),
  }
  set_cached_review_comments(ws.id, result)
  return vim.deepcopy(result), nil
end

---@param ws_id? string
---@return table|nil
function M.get_cached_review_comments(ws_id)
  local ws = workspace.resolve(ws_id, { allow_archived = true })
  if not ws then
    return nil
  end
  local cached = cache_by_ws[ws.id]
  if not cached then
    return nil
  end
  local status = pr_status.get_cached_status(ws.id)
  if status then
    if status.status ~= "ready" then
      return nil
    end
    if status.pr and status.pr.number then
      if cached.target.pr_number ~= status.pr.number then
        return nil
      end
      if
        util.non_empty(status.pr.base_repo)
        and util.non_empty(cached.target.repo)
        and status.pr.base_repo:lower() ~= cached.target.repo:lower()
      then
        return nil
      end
    end
  end
  return vim.deepcopy(cached)
end

---@param fn fun(ev: table)
---@return fun() unsubscribe
function M.on_change(fn)
  assert(type(fn) == "function", "change listener must be a function")
  return change_emitter.on(fn)
end

---@param ws table
---@param fetched table|nil
---@param opts? table
---@return string|nil
local function resolve_import_base_ref(ws, fetched, opts)
  if type(opts) == "table" and util.non_empty(opts.base_ref) then
    return opts.base_ref
  end
  local target = type(fetched) == "table" and type(fetched.target) == "table" and fetched.target
    or nil
  if target and util.non_empty(target.base_sha) then
    return target.base_sha
  end
  local status = pr_status.get_cached_status(ws.id)
  if
    status
    and status.status == "ready"
    and type(status.pr) == "table"
    and util.non_empty(status.pr.base_sha)
  then
    if
      target
      and target.pr_number
      and status.pr.number
      and target.pr_number ~= status.pr.number
    then
      return nil
    end
    if
      target
      and util.non_empty(target.repo)
      and util.non_empty(status.pr.base_repo)
      and target.repo:lower() ~= status.pr.base_repo:lower()
    then
      return nil
    end
    return status.pr.base_sha
  end
  return nil
end

---@param ws table
---@param items table[]
---@param fetched? table
---@param opts? table
---@return table
local function perform_import(ws, items, fetched, opts)
  local imported = {}
  local deduplicated = {}
  local errors = {}
  local default_base_ref = resolve_import_base_ref(ws, fetched, opts)

  for _, item in ipairs(items or {}) do
    local import_item = item
    if type(item) == "table" and is_base_side(item) then
      local item_base_ref = util.non_empty(item.base_ref)
        or util.non_empty(item.base_sha)
        or default_base_ref
      if item_base_ref and item.base_ref ~= item_base_ref then
        import_item = vim.tbl_extend("force", {}, item, { base_ref = item_base_ref })
      end
    end

    local c, err, meta = comments.import_pr_review_comment(ws.id, import_item)
    if not c then
      table.insert(errors, {
        comment_id = item and item.comment_id or nil,
        path = item and item.path or nil,
        error = err,
      })
    elseif meta and meta.deduplicated then
      table.insert(deduplicated, c)
    else
      table.insert(imported, c)
    end
  end

  return {
    ok = #errors == 0,
    imported = imported,
    deduplicated = deduplicated,
    errors = errors,
    total = #(items or {}),
  }
end

---@param item table
---@param already_imported boolean
---@return string
local function format_preview_item_label(item, already_imported)
  local res_tag = item.thread_resolution_status or resolution_status_of(item.thread_resolved)
  local loc_line = item.outdated
      and (item.original_line and ("~" .. tostring(item.original_line)) or "outdated")
    or (item.line and tostring(item.line) or "?")
  local path = item.path or "(no path)"
  local author = item.author and ("@" .. item.author) or "unknown"
  local reply_prefix = item.is_reply and "↳ " or ""
  local outdated_tag = item.outdated and " !outdated" or ""
  local dup_tag = already_imported and " [imported]" or ""
  local excerpt = util.truncate_display_width(item.body or "", 52)
  return string.format(
    "%s[%s%s] %s:%s %s: %s%s",
    reply_prefix,
    res_tag,
    outdated_tag,
    path,
    loc_line,
    author,
    excerpt,
    dup_tag
  )
end

---@param all_items table[]
---@param opts table
---@return table[]
local function select_programmatic_items(all_items, opts)
  if type(opts.comment_ids) == "table" then
    local wanted = {}
    for _, cid in ipairs(opts.comment_ids) do
      wanted[tostring(cid)] = true
    end
    local selected = {}
    for _, item in ipairs(all_items) do
      if wanted[tostring(item.comment_id)] then
        table.insert(selected, item)
      end
    end
    return selected
  end
  if opts.mode == "unresolved" then
    local selected = {}
    for _, item in ipairs(all_items) do
      if item.thread_resolved == false then
        table.insert(selected, item)
      end
    end
    return selected
  end
  return all_items
end

---@param ws table
---@param fetched table
---@param all_items table[]
---@param unresolved_items table[]
---@return table[]
local function build_import_picker_items(ws, fetched, all_items, unresolved_items)
  local summary = fetched.summary or build_summary(fetched.threads or {}, all_items)
  local picker_items = {
    {
      header = true,
      label = string.format(
        "%s#%d · %d unresolved · %d resolved · %d unknown · %d comments (local-only)",
        fetched.target.repo,
        fetched.target.pr_number,
        summary.unresolved_threads,
        summary.resolved_threads,
        summary.unknown_threads,
        summary.total_comments
      ),
    },
  }
  if fetched.partial then
    table.insert(picker_items, {
      header = true,
      label = "Notice: partial metadata/permissions; missing thread resolution shown as unknown",
    })
  end

  table.insert(picker_items, {
    action = "cancel",
    label = "Cancel (import nothing)",
  })
  table.insert(picker_items, {
    action = "import_all",
    label = string.format("Import all (%d comments)", #all_items),
  })
  if #unresolved_items > 0 and #unresolved_items < #all_items then
    table.insert(picker_items, {
      action = "import_unresolved",
      label = string.format("Import unresolved only (%d comments)", #unresolved_items),
    })
  end

  table.insert(picker_items, { header = true, label = "Review Comments (Enter to import single)" })
  for _, item in ipairs(all_items) do
    local already = comments.find_by_remote(ws.id, item) ~= nil
    table.insert(picker_items, {
      action = "import_one",
      comment = item,
      label = format_preview_item_label(item, already),
    })
  end
  return picker_items
end

---@param ws_id? string
---@param opts? table
---@return table|nil, string|nil
function M.import_review_comments(ws_id, opts)
  opts = type(opts) == "table" and opts or {}
  local ws, ws_err = workspace.resolve(ws_id, { writable = true })
  if not ws then
    if not opts.silent then
      util.notify("PR review comments import failed: " .. tostring(ws_err), vim.log.levels.WARN)
    end
    return nil, ws_err or "no active workspace"
  end

  local fetched = opts.fetched
  if not fetched then
    local err
    fetched, err = M.fetch_review_comments(ws.id, opts)
    if not fetched then
      if not opts.silent then
        util.notify("PR review comments fetch failed: " .. tostring(err), vim.log.levels.WARN)
      end
      return nil, err
    end
  end

  local all_items = type(opts.items) == "table" and opts.items or (fetched.comments or {})
  local is_programmatic = opts.interactive == false
    or opts.mode == "all"
    or opts.mode == "unresolved"
    or type(opts.comment_ids) == "table"
    or type(opts.items) == "table"

  if is_programmatic then
    local res = perform_import(ws, select_programmatic_items(all_items, opts), fetched, opts)
    res.fetched = fetched
    return res, nil
  end

  if #all_items == 0 then
    if not opts.silent then
      util.notify(
        string.format(
          "No review comments found on PR #%d (%s)",
          fetched.target.pr_number,
          fetched.target.repo
        ),
        vim.log.levels.INFO
      )
    end
    return {
      ok = true,
      imported = {},
      deduplicated = {},
      errors = {},
      total = 0,
      fetched = fetched,
    },
      nil
  end

  local unresolved_items = {}
  for _, item in ipairs(all_items) do
    if item.thread_resolved == false then
      table.insert(unresolved_items, item)
    end
  end

  local picker = ui.floats.open_picker({
    title = string.format("PR #%d Review Comments · Import Locally", fetched.target.pr_number),
    footer = "j/k move · Enter import selected/all · Esc cancel (local-only, no GitHub writes)",
    width = math.min(96, math.max(64, vim.o.columns - 8)),
    items = build_import_picker_items(ws, fetched, all_items, unresolved_items),
    on_select = function(choice)
      if choice.action == "cancel" then
        if type(opts.on_cancel) == "function" then
          opts.on_cancel()
        end
        return
      end
      local to_import = {}
      if choice.action == "import_all" then
        to_import = all_items
      elseif choice.action == "import_unresolved" then
        to_import = unresolved_items
      elseif choice.action == "import_one" and choice.comment then
        to_import = { choice.comment }
      end
      local res = perform_import(ws, to_import, fetched, opts)
      res.fetched = fetched
      if not opts.silent then
        util.notify(
          string.format(
            "PR comments import (local-only): %d imported, %d already imported",
            #res.imported,
            #res.deduplicated
          ),
          vim.log.levels.INFO
        )
      end
      if type(opts.on_import) == "function" then
        opts.on_import(res)
      end
    end,
    on_cancel = function()
      if type(opts.on_cancel) == "function" then
        opts.on_cancel()
      end
    end,
  })

  return {
    ok = true,
    picker = picker,
    fetched = fetched,
  }, nil
end

function M.reset()
  if ws_event_unsub then
    pcall(ws_event_unsub)
    ws_event_unsub = nil
  end
  cache_by_ws = {}
  change_emitter.clear()
end

return M
