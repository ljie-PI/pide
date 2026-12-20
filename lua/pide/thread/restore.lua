--- Side-effect-free offline workspace Thread restore (zero Pi spawns, zero disk writes).
local system_delivery = require("pide.thread.system_delivery")
local thread_adopt = require("pide.thread.adopt")
local thread_fork = require("pide.thread.fork")
local thread_plan = require("pide.thread.plan")
local thread_step_commit = require("pide.thread.step_commit")
local thread_store = require("pide.thread.store")
local transcript = require("pide.thread.transcript")
local util = require("pide.util")
local workspace = require("pide.workspace")

local M = {}

M.HISTORY_UNVERIFIED_NOTICE =
  "Local session history is missing or unreadable; pending verification on next interaction."

local function new_weak_map()
  return setmetatable({}, { __mode = "k" })
end

local loaded_stores = new_weak_map()

local function load_offline_messages(ws, th, rt, raw, read_only)
  local raw_messages = type(raw.messages) == "table" and raw.messages or {}
  local local_messages, local_leaf, local_session_file =
    thread_fork.read_local_session_messages(ws, th)

  if local_messages and #local_messages > 0 and #local_messages >= #raw_messages then
    th.messages = local_messages
    th.leaf_entry_id = local_leaf or raw.leaf_entry_id
    transcript.seed_seen(rt.seen_entries, th.messages, local_session_file or th.session_file)
  elseif #raw_messages > 0 then
    transcript.load_fallback_messages(th, rt.seen_entries, raw_messages)
    th.leaf_entry_id = raw.leaf_entry_id
  elseif util.non_empty(th.backend_session_id) or util.non_empty(th.session_file) then
    th.messages = {}
    th.leaf_entry_id = raw.leaf_entry_id
    th.history_unverified = true
    th.recovery_notice = M.HISTORY_UNVERIFIED_NOTICE
  else
    th.messages = {}
    th.leaf_entry_id = raw.leaf_entry_id
  end

  local session_path = local_session_file or th.session_file
  if not read_only and util.non_empty(session_path) then
    system_delivery.reconcile_delivered(th, session_path)
  end
end

local function flag_missing_plan_baselines(th)
  if type(th) ~= "table" or th.plan == nil then
    return
  end
  local plan = thread_plan.normalize(th.plan)
  if not plan then
    return
  end
  -- Active step baselines exist only in memory; never guess a baseline from the restored worktree.
  for _, list in ipairs({ plan.items or {}, plan.loose or {} }) do
    for _, item in ipairs(list) do
      if
        type(item) == "table"
        and item.status == "in_progress"
        and not thread_step_commit.get_baseline(th.id, item.id)
      then
        local latest = type(item.steps) == "table" and item.steps[#item.steps] or nil
        thread_step_commit.mark_baseline_missing(th.id, item.id, {
          step_revision = latest and latest.revision or nil,
        })
      end
    end
  end
end

---@param th table|nil
function M.clear_history_unverified(th)
  if type(th) ~= "table" then
    return
  end
  th.history_unverified = nil
  if th.recovery_notice == M.HISTORY_UNVERIFIED_NOTICE then
    th.recovery_notice = nil
  end
end

---@class PideThreadRestoreHooks
---@field threads table<string, table>
---@field thread_order string[]
---@field threads_in_workspace fun(ws_id: string): table[]
---@field runtime_for fun(th: table): table
---@field adopt_hooks fun(): table
---@field on_close fun(ws_id: string)

--- Load and publish a workspace's persisted Threads offline at most once per workspace instance.
---@param ws table
---@param hooks PideThreadRestoreHooks
---@return table[], string|nil
function M.restore_workspace(ws, hooks)
  if type(ws) ~= "table" or not ws.store then
    return {}, "invalid workspace"
  end

  local cached = loaded_stores[ws.store]
  if cached then
    if not cached.ok then
      return {}, cached.err
    end
    return hooks.threads_in_workspace(ws.id), nil
  end

  local saved, read_err = thread_store.load_workspace(ws)
  if not saved then
    loaded_stores[ws.store] = { ok = false, err = read_err }
    return {}, read_err
  end

  thread_store.wire_close_hook(ws, hooks.on_close)

  local read_only = thread_store.is_workspace_read_only(ws.id)
  local restored = {}

  for _, raw in ipairs(saved.threads or {}) do
    if type(raw) == "table" and type(raw.id) == "string" then
      local restored_id = raw.id
      if hooks.threads[restored_id] then
        if hooks.threads[restored_id].ws_id == ws.id then
          table.insert(restored, hooks.threads[restored_id])
          goto continue
        end
        -- Avoid cross-workspace ID collision when two workspaces persisted identical legacy IDs.
        restored_id = string.format("%s-%s", raw.id, util.unique_token())
      end

      local was_active = raw.status == "running" or raw.status == "needs_input"
      local th = thread_store.build_thread(
        ws,
        vim.tbl_extend("force", raw, {
          id = restored_id,
          status = (not read_only and was_active) and "interrupted" or (raw.status or "idle"),
          messages = {},
          pending_ui_request = nil,
        }),
        {
          restored = true,
          raw_ws_id = util.non_empty(raw.ws_id),
        }
      )
      th.leaf_entry_id = nil
      th.pending_ui_request = nil

      hooks.threads[th.id] = th
      table.insert(hooks.thread_order, th.id)
      local rt = hooks.runtime_for(th)

      if thread_adopt.is_subagent_thread(th) then
        thread_adopt.reconcile_restored_thread(th, hooks.adopt_hooks(), {
          raw_messages = raw.messages,
          raw_leaf_entry_id = raw.leaf_entry_id,
          read_only = read_only,
        })
      else
        load_offline_messages(ws, th, rt, raw, read_only)
        -- Hanging user turns restore as interrupted and are never auto-resent.
        if not read_only and (was_active or transcript.has_hanging_user_turn(th)) then
          th.status = "interrupted"
        end
      end

      flag_missing_plan_baselines(th)
      table.insert(restored, th)
      ::continue::
    end
  end

  loaded_stores[ws.store] = { ok = true, err = nil }
  workspace.refresh_external_changes(ws.root)
  return restored, nil
end

function M.reset()
  loaded_stores = new_weak_map()
end

return M
