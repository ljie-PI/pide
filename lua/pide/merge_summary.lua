--- Ephemeral Pi handoff synthesis runner with deterministic 7-section fallback.
local agent = require("pide.agent")
local config = require("pide.config")
local merge_collect = require("pide.merge_collect")
local merge_format = require("pide.merge_format")
local transcript = require("pide.transcript")

local M = {}

local uv = vim.uv

local DEFAULT_TIMEOUT_MS = 15000

M.SECTIONS = merge_format.SECTIONS
M.collect_bundle = merge_collect.collect_bundle
M.build_template_summary = merge_format.build_template_summary
M.build_synthesis_prompt = merge_format.build_synthesis_prompt
M.has_required_sections = merge_format.has_required_sections

local function non_empty(val)
  return type(val) == "string" and val ~= "" and val or nil
end

local function make_fallback_result(template, reason)
  return {
    text = template.text,
    source = "template",
    fallback = true,
    fallback_reason = tostring(reason or "summary synthesis failed"),
    metadata = template,
  }
end

local function stop_client_safely(client)
  if client then
    pcall(client.stop, client, { grace_ms = 50, term_ms = 100 })
  end
end

local function map_rpc_error(err, fallback_label)
  if err == "rpc cancelled" then
    return "summary synthesis cancelled"
  end
  if err == "rpc timeout" then
    return "summary synthesis timeout"
  end
  return err or fallback_label
end

---@class PideMergeSummaryOpts
---@field provider? string
---@field model? string
---@field thinking? string
---@field timeout_ms? integer
---@field cwd? string
---@field session_dir? string
---@field command? string|string[]
---@field skip_pi? boolean

---@param bundle table
---@param opts? PideMergeSummaryOpts
---@return table
function M.generate_summary(bundle, opts)
  opts = opts or {}
  local template = merge_format.build_template_summary(bundle)
  if opts.skip_pi then
    return {
      text = template.text,
      source = "template",
      fallback = false,
      fallback_reason = nil,
      metadata = template,
    }
  end

  local provider = non_empty(opts.provider)
  local model = non_empty(opts.model)
  local thinking = non_empty(opts.thinking)
  local timeout_ms = math.max(10, tonumber(opts.timeout_ms) or DEFAULT_TIMEOUT_MS)
  local deadline = uv.now() + timeout_ms
  local function remaining_ms()
    return math.max(0, deadline - uv.now())
  end

  local cwd = opts.cwd
    or (bundle.sources and bundle.sources[1] and bundle.sources[1].workspace_root)
    or vim.fn.getcwd()

  local done = false
  local stream_text = ""
  local final_text = ""
  local err_msg = nil

  -- Spawn an ephemeral, tool-less Pi process (--no-session --no-tools) so synthesis never
  -- pollutes `.pide/sessions/` or mutates source workspaces.
  local client, spawn_err = agent.spawn({
    command = opts.command or config.get().agent.command,
    cwd = cwd,
    no_session = opts.session_dir == nil,
    no_tools = true,
    session_dir = opts.session_dir,
    provider = provider,
    model = model,
    thinking = thinking,
    on_event = function(ev)
      if type(ev) ~= "table" then
        return
      end
      if ev.type == "message_update" and type(ev.assistantMessageEvent) == "table" then
        local sub = ev.assistantMessageEvent
        if sub.type == "text_delta" and type(sub.delta) == "string" then
          stream_text = stream_text .. sub.delta
        end
      elseif ev.type == "message_end" and type(ev.message) == "table" then
        if ev.message.role == "assistant" then
          if ev.message.stopReason == "error" then
            err_msg = ev.message.errorMessage or "assistant error"
            done = true
          else
            local text = transcript.extract_text(ev.message.content)
            if text ~= "" then
              final_text = text
            end
          end
        end
      elseif ev.type == "agent_end" then
        done = true
      elseif ev.type == "error" then
        err_msg = ev.error or ev.message or "pi error"
        done = true
      end
    end,
    on_exit = function(res)
      if not done then
        err_msg = err_msg or string.format("agent exited (code=%s)", tostring(res.code))
        done = true
      end
    end,
  })

  if not client then
    return make_fallback_result(template, spawn_err or "failed to spawn Pi")
  end

  local ok_run, result_or_err = pcall(function()
    local rem = remaining_ms()
    if rem <= 0 then
      return make_fallback_result(template, "summary synthesis timeout")
    end

    local state, st_err = client:call_sync("get_state", rem)
    if not state then
      return make_fallback_result(template, map_rpc_error(st_err, "get_state failed"))
    end

    if type(state) == "table" and provider and model then
      local cur_model = type(state.model) == "table" and state.model or {}
      if cur_model.provider ~= provider or cur_model.id ~= model then
        rem = remaining_ms()
        if rem > 0 then
          local _, m_err = client:call_sync("set_model", rem, provider, model)
          if m_err == "rpc cancelled" then
            return make_fallback_result(template, "summary synthesis cancelled")
          end
        end
      end
    end
    if type(state) == "table" and thinking and state.thinkingLevel ~= thinking then
      rem = remaining_ms()
      if rem > 0 then
        local _, t_err = client:call_sync("set_thinking_level", rem, thinking)
        if t_err == "rpc cancelled" then
          return make_fallback_result(template, "summary synthesis cancelled")
        end
      end
    end

    rem = remaining_ms()
    if rem <= 0 then
      return make_fallback_result(template, "summary synthesis timeout")
    end

    local prompt_text = merge_format.build_synthesis_prompt(bundle, template)
    local ok_p, p_err = client:call_sync("prompt", rem, prompt_text)
    if not ok_p then
      return make_fallback_result(template, map_rpc_error(p_err, "prompt failed"))
    end

    rem = remaining_ms()
    local ok_wait, wait_reason = true, nil
    if not done and rem > 0 then
      ok_wait, wait_reason = vim.wait(rem, function()
        return done
      end, 15)
    end

    if wait_reason == -2 then
      return make_fallback_result(template, "summary synthesis cancelled")
    end
    if not done or not ok_wait then
      return make_fallback_result(template, "summary synthesis timeout")
    end
    if err_msg then
      return make_fallback_result(template, err_msg)
    end

    local reply = vim.trim(final_text ~= "" and final_text or stream_text)
    if reply == "" then
      return make_fallback_result(template, "empty summary from Pi")
    end
    if not merge_format.has_required_sections(reply) then
      return make_fallback_result(template, "incomplete Pi summary sections")
    end

    local metadata = vim.deepcopy(template)
    metadata.included_summary = reply
    return {
      text = reply,
      source = "pi",
      fallback = false,
      fallback_reason = nil,
      metadata = metadata,
    }
  end)

  stop_client_safely(client)

  if not ok_run then
    return make_fallback_result(template, result_or_err)
  end
  return result_or_err
end

return M
