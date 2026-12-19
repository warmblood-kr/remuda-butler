-- `remuda butler status-hook` and the Claude `.state` reader. Run from the repo root:
--   luajit tests/butler_status_hook.lua
local saved_id = "a99ea9e2-7cbb-4ee4-9837-3b0ac25ab239"
local payloads = {
  ['{"e":"resume"}'] = { hook_event_name = "SessionStart", session_id = saved_id, transcript_path = "/private/untouched" },
  ['{"e":"unsafe"}'] = { hook_event_name = "SessionStart", session_id = "--continue" },
  ['{"e":"submit"}'] = { hook_event_name = "UserPromptSubmit", prompt = "SECRET" },
  ['{"e":"stop"}'] = { hook_event_name = "Stop" },
  ['{"e":"perm"}'] = { hook_event_name = "Notification", notification_type = "permission_prompt", message = "SECRET" },
  ['{"e":"elicit"}'] = { hook_event_name = "Notification", notification_type = "elicitation_dialog" },
  ['{"e":"idle"}'] = { hook_event_name = "Notification", notification_type = "idle_prompt" },
  ['{"e":"old"}'] = { hook_event_name = "Notification", message = "Claude needs your permission" },
  ['{"e":"auth"}'] = { hook_event_name = "Notification", notification_type = "auth_success" },
  ['{"e":"ask"}'] = { hook_event_name = "PermissionRequest", tool_name = "AskUserQuestion" },
  ['{"e":"answer"}'] = { hook_event_name = "PostToolUse", tool_name = "AskUserQuestion" },
  ['{"e":"toolpermission"}'] = { hook_event_name = "PermissionRequest", tool_name = "Bash" },
  ['{"e":"plan"}'] = { hook_event_name = "PermissionRequest", tool_name = "ExitPlanMode" },
  ['{"e":"other"}'] = { hook_event_name = "PreToolUse" },
  ['[1]'] = { 1 },
}
local written, alerts = {}, {}
_G.remuda = {
  fail = function(message, code) return { error = message, code = code } end,
  json = { decode = function(text)
    if text == "{broken" then error("bad json") end
    return payloads[text]
  end },
  fs = { write_atomic = function(path, text, opts)
    written[#written + 1] = { path = path, text = text, private = opts and opts.private }
    return true
  end },
  butler = {},
  _workspace_attention = function(kind) alerts[#alerts + 1] = kind end,
  _butler_caller_principal = { resolve = function(caller)
    if caller and caller.kind == "unknown" then return { tag = "unidentified" } end
    return { tag = "member", alias = "member-1", kind = "claude", status_path = caller and caller.registered or "/tmp/x.status",
      instance_id = (not caller or caller.kind ~= "legacy") and "fixture-instance" or nil }
  end },
}
local hook = dofile("packages/butler/status_hook.lua")
local function check(got, want, what) assert(got == want, what .. ": expected " .. tostring(want) .. ", got " .. tostring(got)) end
local function fire(stdin, path)
  written = {}
  check(hook.run({ "status-hook", path or "/tmp/x.status" }, { stdin = stdin, registered = path }), "", "always returns empty output")
  return written[1]
end
local function word_of(stdin)
  local w = fire(stdin)
  return w and w.text:match("^(%a[%a ]*) %d+\n$")
end

check(word_of('{"e":"submit"}'), "working", "UserPromptSubmit")
check(word_of('{"e":"stop"}'), "idle", "Stop")
check(word_of('{"e":"perm"}'), "needs you", "permission prompt")
check(word_of('{"e":"elicit"}'), "needs you", "elicitation dialog")
check(word_of('{"e":"idle"}'), "idle", "idle prompt")
check(word_of('{"e":"old"}'), "needs you", "Notification without a type")
check(word_of('{"e":"auth"}'), nil, "auth_success ignored")
check(word_of('{"e":"other"}'), nil, "unknown event ignored")
check(word_of("{broken"), nil, "malformed JSON ignored")
check(word_of("[1]"), nil, "non-object JSON ignored")
check(word_of("nothing mapped"), nil, "undecodable input ignored")

local locator = fire('{"e":"resume"}')
check(locator and locator.path, "/tmp/x.status.conversation", "exact Claude identity recorded beside owned telemetry")
check(locator.text, saved_id .. "\n", "only the provider UUID is stored")
check(locator.private, true, "provider locator is private")
check(fire('{"e":"unsafe"}'), nil, "unvalidated locator ignored")
check(fire('{"e":"resume"}', "/tmp/../unregistered.status"), nil, "foreign locator path refused")
check(hook.run({ "status-hook", "/tmp/x.status" }, { kind = "legacy", stdin = '{"e":"resume"}' }), "", "a legacy caller is ignored")
check(written[1], nil, "a name-only registration cannot publish a recovery locator")

local w = fire('{"e":"perm"}')
check(w.path, "/tmp/x.status.state", "state file beside the status file")
check(w.private, true, "state file is private")
assert(not w.text:find("SECRET"), "hook text is never written")
assert(w.text:match("^needs you %d+\n$"), "fixed word and a number only")
check(fire('{"e":"stop"}', "relative.status"), nil, "relative path refused")
check(fire('{"e":"stop"}', "/tmp/x.txt"), nil, "non-.status path refused")
check(fire('{"e":"stop"}', "/tmp/../../x/f.status"), nil, "a .. component is refused")
check(fire('{"e":"stop"}', "/tmp/./f.status"), nil, "a . component is refused")
check(fire('{"e":"stop"}', "C:\\a\\..\\f.status"), nil, "a .. component is refused with backslashes")
assert(fire('{"e":"stop"}', "/tmp/..x/.f/f.status"), "names that merely contain dots are accepted")
written = {}
local missing = hook.run({ "status-hook" }, { stdin = '{"e":"stop"}' })
check(missing.code, 2, "missing path is a parser error")
assert(missing.error:find("Usage: remuda butler status-hook", 1, true), "missing path shows declared usage")
check(written[1], nil, "missing path refused")
check(hook.run({ "status-hook", "/tmp/other.status" }, { stdin = '{"e":"stop"}' }), "", "path other than the member's registered telemetry is refused quietly")
check(written[1], nil, "foreign path not written")
check(hook.run({ "status-hook", "/tmp/x.status" }, nil), "", "no stdin still exits clean for a registered member")
written = {}
check(hook.run({ "status-hook", "/tmp/x.status" }, { kind = "unknown", stdin = '{"e":"stop"}' }):find("Next:", 1, true) ~= nil,
  true, "an unidentified callback gets an actionable refusal")
check(written[1], nil, "an unidentified callback does not write telemetry")
remuda.fs.write_atomic = function() error("disk full") end
check(hook.run({ "status-hook", "/tmp/x.status" }, { stdin = '{"e":"stop"}' }), "", "write failure is swallowed")

-- The Claude adapter reads the `.state` file back, strictly.
local support = {}
remuda._butler_agent_builders, remuda._butler_agent_support = {}, { status_settings = function(p) return p end }
remuda._butler_telemetry_adapters = {}
remuda._butler_agent_startup = { claude = { modals = {} } }
dofile("packages/butler/agents/claudecode.lua")
remuda._butler_claude_autocompact_supported = false
local argv = remuda._butler_agent_builders.claude({
  name = "member-1", model = "opus", settings_path = "/tmp/settings.json",
  mcp_config_path = "/tmp/mcp.json", resume_session = saved_id,
})
local args = table.concat(argv, " ")
assert(args:find("--resume " .. saved_id, 1, true), args)
assert(args:find("--settings /tmp/settings.json", 1, true), args)
assert(not args:find("--continue", 1, true), args)
assert(not pcall(remuda._butler_agent_builders.claude, { resume_session = "--continue" }))

local base = os.tmpname()
local function state_of(content)
  local f = assert(io.open(base .. ".state", "w")); f:write(content); f:close()
  local t = remuda._butler_telemetry_adapters.claude.read({ status_path = base })
  return t.hook_state, t.hook_at
end
local s, at = state_of("needs you 1700\n")
check(s, "needs you", "reader word"); check(at, 1700, "reader time")
check(state_of("idle 5\n"), "idle", "reader idle")
check(state_of("bogus 5\n"), nil, "reader rejects unknown letters-only words")
check(state_of("rm -rf 5\n"), nil, "reader rejects unknown words")
check(state_of("idle\n"), nil, "reader needs a time")
os.remove(base .. ".state")
check(remuda._butler_telemetry_adapters.claude.read({ status_path = base }).hook_state, nil, "no file")
alerts = {}
fire('{"e":"perm"}')
fire('{"e":"elicit"}')
fire('{"e":"idle"}')
fire('{"e":"old"}')
fire('{"e":"auth"}')
fire('{"e":"submit"}')
fire('{"e":"stop"}')
fire('{"e":"ask"}')
fire('{"e":"answer"}')
fire('{"e":"plan"}')
fire('{"e":"toolpermission"}')
check(table.concat(alerts, ","), "permission,question,clear,clear,question,clear-question,permission,permission", "explicit attention and resume events only")
alerts = {}
fire('{"e":"perm"}', "/tmp/../unregistered.status")
check(#alerts, 0, "wrong status path cannot publish an alert")

print("ok")
