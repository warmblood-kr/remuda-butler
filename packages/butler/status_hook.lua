-- `remuda butler status-hook STATUS_PATH`: the target of Claude Code's
-- lifecycle hooks. It reads hook JSON on stdin and writes a status word
-- or the exact conversation locator. Hook text and transcript paths are never kept.
-- The path rule is statusline's: absolute and ending in `.status`.
local M = {}
local STATUS_HOOK_CLI_SPEC = {
  name = "remuda butler",
  verbs = { ["status-hook"] = {
    about = "Record a supported Claude Code hook event. Example: remuda butler status-hook /home/you/.cache/remuda.status",
    args = { { name = "PATH", help = "Butler status file path" } },
    next = "remuda butler statusline [PATH]",
  } },
}

local NOTIFICATION = { permission_prompt = "needs you", elicitation_dialog = "needs you", idle_prompt = "idle" }
local EVENTS = { UserPromptSubmit = "working", Stop = "idle" }
local UUID = "^" .. ("%x"):rep(8) .. ("%-" .. ("%x"):rep(4)):rep(3) .. "%-" .. ("%x"):rep(12) .. "$"

function M.conversation_id(value)
  if type(value) == "string" and value:match(UUID) then return value:lower() end
end

local function remember_conversation(path, event)
  if event.hook_event_name ~= "SessionStart" and not EVENTS[event.hook_event_name] then return end
  local id = M.conversation_id(event.session_id)
  if id then pcall(remuda.fs.write_atomic, path .. ".conversation", id .. "\n", { private = true }) end
end

local ATTENTION = {
  permission_prompt = "permission",
  elicitation_dialog = "question",
  elicitation_url_dialog = "question",
  agent_needs_input = "question",
}

local function publish_attention(hook)
  if type(remuda._workspace_attention) ~= "function" then return end
  local event = hook.hook_event_name
  local signal = event == "Notification" and ATTENTION[hook.notification_type]
    or EVENTS[event] and "clear"
  if event == "PermissionRequest" then
    signal = hook.tool_name == "AskUserQuestion" and "question" or "permission"
  elseif event == "PostToolUse" or event == "PostToolUseFailure" then
    signal = hook.tool_name == "AskUserQuestion" and "clear-question" or "clear-permission"
  end
  if signal then pcall(remuda._workspace_attention, signal) end
end

-- One fixed word for a decoded hook payload, or nil to ignore it. A
-- Notification without a type (older Claude Code) counts as needs-you.
function M.word(hook)
  if type(hook) ~= "table" then return nil end
  local event = hook.hook_event_name
  if event == "Notification" then
    if hook.notification_type == nil then return "needs you" end
    return NOTIFICATION[hook.notification_type]
  end
  return EVENTS[event]
end

function M.run(args, caller)
  local report = remuda.cli.parse(STATUS_HOOK_CLI_SPEC, args or {})
  if report.kind == "help" then return report.text end
  if not report.ok then return remuda.fail(report.text, report.code) end
  local principal = remuda._butler_caller_principal and remuda._butler_caller_principal.resolve(caller)
  if not principal or principal.tag ~= "member" then
    return "Butler cannot identify this caller for status telemetry. Next: run from a registered Butler session or upgrade Remuda core."
  end
  local path, input = report.values.PATH, caller and caller.stdin
  local absolute = type(path) == "string" and (path:sub(1, 1) == "/" or path:sub(1, 2) == "\\\\"
    or (path:match("^%a:") ~= nil and (path:sub(3, 3) == "/" or path:sub(3, 3) == "\\")))
  -- A "." or ".." component would let the written file land beside another status file.
  local plain = absolute and not ("/" .. path:gsub("\\", "/") .. "/"):find("/%.%.?/")
  if plain and path == principal.status_path and path:match("%.status$") and type(input) == "string" then
    local decoded_ok, decoded = pcall(remuda.json.decode, input)
    if decoded_ok and type(decoded) == "table" then
      publish_attention(decoded)
      if principal.kind == "claude" and principal.instance_id then remember_conversation(path, decoded) end
    end
    local word = decoded_ok and M.word(decoded)
    if word then
      pcall(remuda.fs.write_atomic, path .. ".state", word .. " " .. string.format("%d", os.time()) .. "\n",
        { private = true })
    end
  end
  return "" -- exit 0 always; the hook command also discards stdout
end

remuda.butler = remuda.butler or {}
remuda.butler.status_hook = M
return M
