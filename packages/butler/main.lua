-- remuda-butler: runs one Claude Code session, optionally bridged to Matrix.
-- Matrix commands and the MCP reply tool share the Lua async request vocabulary.

-- This is the one service session installed by the package, not an ordinary
-- user-created session. Its stable name is its public control surface:
-- `remuda send butler ...`, installer liveness checks, and restart recovery
-- must never depend on the directory that happened to start the daemon.
local system = assert(remuda._butler_system)
remuda.exec("butler/diagnostics")
local function initial_butler_name()
  return "butler"
end

remuda._butler_initial_name = initial_butler_name()

-- CLI identity is resolved from the caller kind/session supplied by the core.
local OPERATOR = "operator"
local caller_principal
local function current_agent(caller)
  return assert(caller_principal, "caller principal resolver is not loaded").current_agent(caller)
end
local function call_callback(fn, ...)
  local args, unpack_args = {...}, table.unpack or unpack
  local ok, value = pcall(fn, remuda, unpack_args(args, 1, #args))
  if ok then return true, value end
  return pcall(fn, unpack_args(args, 1, #args))
end
local function registered_agent_kind(kind)
  if remuda.contributions then
    for _, row in ipairs(remuda.contributions("butler.agent")) do
      if row.id == kind then return row.entry end
    end
  end
  local bus = remuda._butler_bus
  for id, entry in pairs(bus and bus.contributions and bus.contributions["butler.agent"] or {}) do
    if id == kind then return entry end
  end
end
local function registered_agent_working(entry, screen)
  if not entry or type(entry.working) ~= "function" then return true, false end
  return call_callback(entry.working, screen)
end
remuda._butler_current_agent = current_agent

-- Compaction policy and its helpers live in compaction.lua.
remuda._butler_compaction_module_config = {
  registered_agent_kind = registered_agent_kind, registered_agent_working = registered_agent_working,
}
remuda.exec("butler/compaction")
local compaction = remuda._butler_compaction
local compaction_config = compaction.compaction_config
local compaction_mail_defers = compaction.compaction_mail_defers
local compaction_mail_alert = compaction.compaction_mail_alert
local numbered_option = compaction.numbered_option
local bottom_screen_lines = compaction.bottom_screen_lines
local unknown_dialog_signature = compaction.unknown_dialog_signature
local read_claude_settings = compaction.read_claude_settings
local statusline_model_matches = compaction.statusline_model_matches
local clear_legacy_restore_state = compaction.clear_legacy_restore_state

if remuda._butler_test_mode == true then
  return
end

remuda.exec("butler/private_write")
remuda._butler_private_write.install()

-- Cancel the existing Matrix relay before resolving new config;
-- matrix.lua will start exactly one relay after the new config is installed.
local old_matrix = remuda.butler and remuda.butler.matrix
local old_relay = old_matrix and old_matrix.relay
if old_relay and old_relay.stop then pcall(old_relay.stop)
end
-- Stage the candidate away from the last-good matrix table: matrix.lua and
-- matrix_relay.lua extend an existing table in place, which would otherwise
-- corrupt the graph a failed candidate's rollback must restore. Keep the exact
-- staged reference local so candidate cleanup never reinterprets the public
-- table after a failed exec.
local staged_matrix = {}
if remuda.butler then remuda.butler.matrix = staged_matrix end

-- Replace handles created imperatively by the previous Butler version. The
-- lifecycle declaration owns these schedules from this activation onward.
local legacy_compaction_schedule = remuda._butler_compaction_schedule
for _, key in ipairs({ "_butler_notice_schedule", "_butler_reconcile_schedule", "_butler_compaction_schedule" }) do
  if remuda[key] then
    remuda.cancel(remuda[key])
    remuda[key] = nil
  end
end
if legacy_compaction_schedule and remuda._butler_state then
  remuda._butler_state.compaction_enabled = true
end
if not remuda._butler_state then
  remuda._butler_compaction_state = remuda._butler_compaction_state or {}
end
remuda._butler_compaction_reset_idle(remuda._butler_state or remuda._butler_compaction_state)
do
  local lifecycle = remuda._butler_state or remuda._butler_compaction_state or {}
  local members = lifecycle.compaction_members or remuda._butler_compaction_members_state or {}
  for _, member_state in pairs(members) do clear_legacy_restore_state(member_state) end
  lifecycle.compaction_members = members
  remuda._butler_compaction_members_state = members
end

-- Config/data paths, Matrix credential paths and path helpers live in paths.lua.
remuda.exec("butler/paths")
local paths = remuda._butler_paths
-- One daemon owns a Butler home (#195). A second daemon stops here, before any
-- shared state (the registry, the MCP config, the root Butler, the relay).
remuda.exec("butler/guard")
if not remuda.butler.guard.boot(paths) then
  -- A refusal-only graph keeps the command/help/refusal contract; it is not an
  -- active notification graph and must not be validated as one.
  remuda._butler_runtime_refusal = true
  return
end
remuda.exec("butler/launch_failure")
local launch_failure_lines = assert(remuda.butler.launch_failure_lines)
local topic_config = paths.topic_config
local data_home = paths.data_home
local butler_session_cwd = paths.butler_session_cwd
local mail_root = paths.mail_root
local file_exists = paths.file_exists
local load_topic_config = paths.load_topic_config
local token_path = paths.token_path
local config_path = paths.config_path
local mcp_config_path = paths.mcp_config_path
local shell_quote = paths.shell_quote
local valid_child_name = paths.valid_child_name
local create_fresh_directory = paths.create_fresh_directory
local directory_is_under = paths.directory_is_under
local json_quote = paths.json_quote
-- This internal module is the single inbound Matrix entry point. It registers
-- only the optional relay and remains inert when credentials are absent.
remuda._butler_relay_receipts_config = { open = remuda.db and remuda.db.open }
remuda.exec("butler/relay_receipts")
if remuda._butler_relay_receipts then
  -- Open in the mod's own startup context; a later `-e`/tool caller cannot.
  local ok, status = pcall(remuda._butler_relay_receipts.status)
  if ok and type(status) == "table" and status.error then
    local diagnostics = remuda._butler_diagnostics
    if diagnostics and type(diagnostics.record) == "function" then
      pcall(diagnostics.record, "relay_db", "degraded", "open_at_boot",
        tostring(status.error))
    end
  end
end
-- Shadow relay intake state. No relay code calls admit yet; this only opens
-- the 0003 tables and reports degradation without changing a JSON outcome.
remuda._butler_relay_intake_config = { open = remuda.db and remuda.db.open }
remuda.exec("butler/relay_intake")
remuda.exec("butler/matrix_request")
-- Report the exact staged matrix and request pair at creation time. The init
-- hook is scoped by this load's nonce and is one-shot; a failure before here
-- leaves no candidate, a later failure cleans only this exact pair.
local candidate_capture = remuda._butler_request_candidate_capture
if type(candidate_capture) == "function" then
  candidate_capture(remuda._butler_request_candidate_nonce, staged_matrix,
    staged_matrix.request_retire, staged_matrix.request_resume,
    staged_matrix.request, staged_matrix.request_json)
end
remuda.exec("butler/matrix")
-- The root Butler's permission rule and the write-only-when-changed helper
-- live in permissions.lua; these are the file helpers it is handed.
remuda.exec("butler/permissions")
remuda.exec("butler/guidance_blocks")
remuda.exec("butler/guidance_layers")
remuda.exec("butler/memory_store")
local permissions = remuda._butler_permissions
-- Core's remuda.fs.realpath and is_symlink where it has them; on an older core
-- the posix shell helpers, and no answer (so a refusal) on Windows.
local realpath, is_symlink = permissions.fs_helpers(remuda.fs, function(argv)
  return remuda.process.run({ argv = argv, timeout = 5 })
end, system.platform())
local butler_fs = {
  read = function(path)
    local f = io.open(path, "rb")
    if not f then return nil end
    local text = f:read("*a")
    f:close()
    return text
  end,
  -- text, or nil plus "unreadable" when the file exists but cannot be read
  -- (nil alone: absent).
  read_checked = function(path)
    local file, _, code = io.open(path, "rb")
    if not file then return nil, code ~= 2 and "unreadable" or nil end
    local text = file:read("*a")
    file:close()
    return text, text == nil and "unreadable" or nil
  end,
  -- nil when it cannot tell: then nothing is written.
  is_symlink = is_symlink,
  json = remuda.json,
  -- A private directory where the core can make one (as paths.lua's create_fresh_directory does).
  mkdir = function(path)
    if remuda.fs and remuda.fs.mkdir_new and remuda.fs.mkdir_new(path) == true then return end
    return remuda.mkdir(path)
  end,
  write = function(path, text, private)
    if remuda.fs and type(remuda.fs.write_atomic) == "function" then
      return remuda.fs.write_atomic(path, text, private and { private = true } or nil)
    end
    if private then return nil, "atomic writes are unavailable on this core" end
    local f, why = io.open(path, "w")
    if not f then return nil, why end
    local wrote, werr = f:write(text)
    local closed, cerr = f:close()
    if not wrote or not closed then return nil, werr or cerr or "write failed" end
    return true
  end,
}

remuda.exec("butler/coordination_config")
-- Initialization happens only at an actual Claude/Codex start, not a tick or
-- adoption of an already-running session. Both clients get workdir defaults.
remuda._butler_coordination_reports = remuda._butler_coordination_reports or {}
local coordination_config = remuda._butler_coordination_config
local coordination_fs = setmetatable({
  -- Inherited Codex user layer; nil (policy fields withheld) when unknown.
  codex_home = os.getenv("CODEX_HOME") or (os.getenv("HOME") and os.getenv("HOME") .. "/.codex") or nil,
}, { __index = butler_fs })
-- Codex's own effective view of configured MCP servers (read-only, offline,
-- starts no server). Only the parsed server names are used; output is never
-- logged. nil when Codex is absent or the answer is unusable.
function coordination_fs.native_servers(cwd, home)
  if system.find_command("codex") == nil then return nil end
  local ok, answer = pcall(remuda.process.run, { argv = { "codex", "mcp", "list", "--json" }, timeout = 5,
    cwd = cwd, env = { CODEX_HOME = home } })
  if not ok or not answer or answer.code ~= 0 or answer.timed_out then return nil end
  local decoded_ok, list = pcall(remuda.json.decode, answer.stdout or "")
  return decoded_ok and type(list) == "table" and list or nil
end
coordination_fs.validate = coordination_config.validator(remuda.process.run,
  function(dir) return remuda.fs and remuda.fs.mkdir_new and remuda.fs.mkdir_new(dir) == true end,
  butler_fs.write, function(path, recursive)
    if recursive then return remuda.remove_dir_all(path) end
    return os.remove(path)
  end, function() return system.find_command("codex") ~= nil end)
function remuda._butler_ensure_coordination(cwd, kind, role)
  local actual = type(cwd) == "string" and realpath(cwd)
  local report = actual and coordination_config.ensure(actual, kind, coordination_fs, permissions)
    or { kind = kind, error = "cannot resolve session working directory", written = {}, withheld = {} }
  if actual then remuda._butler_coordination_reports[actual] = report end
  if role == "root" then remuda._butler_root_coordination_report = report end
  if report.error then _butler_session_trace("coordination_config_not_written", report.error) end
  -- Fixed reasons only (no file content, no resolver output): which client was
  -- blocked or had defaults withheld.
  for client, reason in pairs(report.blocked or {}) do
    _butler_session_trace("coordination_config_blocked", client .. ": " .. tostring(reason):gsub("[\r\n]+", " "))
  end
  for _, item in ipairs(report.withheld or {}) do
    _butler_session_trace("coordination_config_withheld", tostring(item.rule) .. " (" .. tostring(item.list) .. ")")
  end
  if #report.written > 0 then _butler_session_trace("coordination_config_written", "files=" .. #report.written) end
  return report
end

-- The session needs an `--mcp-config` pointing back at this same daemon, or
-- it has no way to reach the Butler MCP tools at all — a bare `remuda.new(nil,
-- {"claude"})` starts a session with no MCP server configured. `claude`
-- only accepts that config as a file path, never inline JSON, so this is a
-- legitimate, unavoidable use of `io`/`os` (unlike embedding a companion
-- script, which argv already handles without touching a file).
-- `REMUDA_BUTLER_SERVER` names the running daemon's own `-s <name>`, so the
-- spawned `remuda ... mcp` reaches the exact instance running this code,
-- not some other "default" one; it defaults to "default" to match the CLI's
-- own default when no `-s` flag was given. `--permission-mode auto` skips
-- the second, tool-call permission dialog entirely (its default is "Yes",
-- the opposite framing from the trust dialog's "No, exit" — measured in
-- native/tests/claude_session.rs) since nothing here can answer it.
local server = os.getenv("REMUDA_BUTLER_SERVER") or "default"
local runtime_dir = os.getenv("REMUDA_RUNTIME_DIR")
local status_path = remuda._butler_status_path
  or (config_path and (config_path .. ".status") or (os.tmpname() .. ".status"))
-- A fresh, exclusively created private (0700) directory owned by this daemon
-- session, or nil plus a reason. Never a pre-existing path: mkdir_new fails if
-- the name exists (including as a link), and the result must not be a link.
local function new_private_dir()
  if not (remuda.fs and type(remuda.fs.mkdir_new) == "function") then return nil, "core lacks exclusive directory creation" end
  local dir = os.tmpname()
  os.remove(dir)
  if remuda.fs.mkdir_new(dir) ~= true then return nil, "cannot exclusively create a private directory" end
  if is_symlink(dir) ~= false then
    pcall(remuda.remove_dir_all, dir)
    return nil, "private directory is a link or cannot be checked"
  end
  return dir
end
-- Per-launch settings directories, keyed by member name (or status path) and
-- replaced, with the old one removed, on the next setup for that key. Finished
-- sessions and a crashed daemon leave their private directory behind, so they
-- can accumulate. A file holds the allow literals, the status hook commands
-- and, when guard policy is on, the guard hook commands.
local settings_dirs = {}
-- Returns the settings file path, or nil plus a reason; never a path that was
-- not completely written (no plain-write fallback).
local function status_settings(path, key, memory_dir)
  local dir, why = new_private_dir()
  if not dir then return nil, why end
  local settings_path = dir .. "/settings.json"
  -- Hooks feed the per-session status word (see status_hook.lua); their
  -- output is discarded and they always exit 0 so Claude never sees them.
  -- Claude runs hook commands through sh, or PowerShell on Windows.
  local quiet = system.platform() == "windows" and " *> $null; exit 0" or " >/dev/null 2>&1; exit 0"
  local hook = '{"hooks":[{"type":"command","command":' .. json_quote(
    "remuda -s " .. shell_quote(server) .. " --stdin butler status-hook " .. shell_quote(path) .. quiet
  ) .. '}]}'
  -- Guard hooks are installed per session while audit is on. PreToolUse keeps stdout
  -- only when deny is on; PermissionRequest keeps it only when approvals are on.
  local guard_policy = remuda.butler and remuda.butler.guard_policy
  local guard_hooks = '"PermissionRequest":[' .. hook .. '],'
  if guard_policy and guard_policy.enabled() then
    local keep_stdout = system.platform() == "windows" and " 2>$null; exit 0" or " 2>/dev/null; exit 0"
    local guard_command = "remuda -s " .. shell_quote(server) .. " --stdin butler guard"
    guard_hooks = guard_policy.hooks_json(guard_command .. quiet, json_quote,
      guard_policy.approvals_enabled() and (guard_command .. keep_stdout) or nil,
      guard_policy.deny_enabled() and (guard_command .. keep_stdout) or nil, hook) .. ","
  end
  -- Allow-only permission defaults for this launch. Measured (claude 2.1.300,
  -- Bash tool, -p default mode; docs/workdir-client-config-claude-evidence.txt):
  -- project-root local ask/deny still blocked a command this source allowed,
  -- from repo root, subdirectory and worktree. Other scopes are not measured.
  local allow = {}
  for _, rule in ipairs(coordination_config.CLAUDE_RULES) do allow[#allow + 1] = json_quote(rule) end
  -- #535 Claude adapter: Claude's auto memory lives in the Butler-owned store,
  -- with file access to it, and Claude reads AGENTS.md (Butler's guidance and
  -- memory blocks) even where a CLAUDE.md exists. Measured on claude 2.1.302.
  local memory = remuda._butler_memory_store.claude_settings(memory_dir, json_quote)
  local permissions_extra, top_extra = "", ""
  if memory then
    for _, rule in ipairs(memory.allow) do allow[#allow + 1] = rule end
    permissions_extra = "," .. memory.permissions
    top_extra = memory.top .. ","
  end
  top_extra = top_extra .. '"pluginConfigs":{"cc-plugin-agents-md@builtin":{"options":{"instructionFiles":'
    .. '"claude-md-and-agents-md"}}},'
  local text = '{' .. top_extra .. '"permissions":{"allow":[' .. table.concat(allow, ",") .. ']' .. permissions_extra
    .. '},"statusLine":{"type":"command","command":'
    .. json_quote("remuda -s " .. shell_quote(server) .. " --stdin butler statusline " .. shell_quote(path))
    .. '},"hooks":{' .. guard_hooks .. '"SessionStart":[' .. hook .. '],"UserPromptSubmit":[' .. hook .. '],"Stop":[' .. hook .. '],"Notification":[' .. hook .. '],"PostToolUse":[' .. hook .. '],"PostToolUseFailure":[' .. hook .. ']}}'
  -- Checked private atomic write (0600) into the exclusive directory. Failure
  -- is reported to the caller with no path, so no launch can name a missing
  -- or partial file.
  local called, wrote, write_why = pcall(butler_fs.write, settings_path, text, true)
  if not called then wrote, write_why = nil, wrote end
  if not wrote then
    pcall(remuda.remove_dir_all, dir)
    return nil, "settings file not written: " .. tostring(write_why or "unknown")
  end
  key = key or path
  local previous = settings_dirs[key]
  settings_dirs[key] = dir
  if previous then pcall(remuda.remove_dir_all, previous) end
  return settings_path
end

local function statusline_tag(value)
  if type(value) ~= "string" or value == "" then return "?" end
  local tag = value:gsub("[^A-Za-z0-9_.-]+", "-"):gsub("^%-+", ""):gsub("%-+$", "")
  return tag ~= "" and tag or "?"
end

local function statusline_integer(value)
  if type(value) ~= "number" then return "?" end
  local integer = value < 0 and math.ceil(value) or math.floor(value)
  if integer == 0 then return "0" end
  return string.format("%.0f", integer)
end

local function statusline(args, caller)
  local spec = { name = "remuda butler", verbs = { statusline = {
    about = "Read status-line JSON from stdin and print Butler telemetry. Example: remuda butler statusline /tmp/status.status",
    args = { { name = "PATH", help = "Optional status file path", required = false } },
    next = "remuda butler statusline [PATH]",
  } } }
  local report = remuda.cli.parse(spec, args or {})
  if report.kind == "help" then return report.text end
  if not report.ok then return remuda.fail(report.text, report.code) end
  local principal = caller_principal and caller_principal.resolve(caller)
  if not principal or principal.tag ~= "member" then
    return "Butler cannot identify this caller for status telemetry. Next: run from a registered Butler session or upgrade Remuda core."
  end
  local snapshot = {}
  local input = caller and caller.stdin
  if type(input) == "string" then
    local decoded = remuda.json.decode(input)
    if type(decoded) == "table" then snapshot = decoded end
  end

  local window = type(snapshot.context_window) == "table" and snapshot.context_window or {}
  local used = window.total_input_tokens
  if type(used) ~= "number" then
    local current = type(window.current_usage) == "table" and window.current_usage or {}
    local total, count = 0, 0
    for _, key in ipairs({ "input_tokens", "cache_creation_input_tokens", "cache_read_input_tokens" }) do
      local part = current[key]
      if type(part) == "number" then total, count = total + part, count + 1 end
    end
    if count > 0 then used = total end
  end

  local model = type(snapshot.model) == "table" and snapshot.model or {}
  local model_name = model.display_name
  if not model_name or model_name == "" then model_name = model.id end
  local line = string.format("MODEL:%s CTX:%s CTXWIN:%s CTXPCT:%s",
    statusline_tag(model_name), statusline_integer(used),
    statusline_integer(window.context_window_size), statusline_integer(window.used_percentage))
  local limits = remuda._butler_quota and remuda._butler_quota.rate_limits_line(snapshot, os.time())

  local path = report.values.PATH
  local drive_rooted = type(path) == "string" and path:match("^%a:")
    and (path:sub(3, 3) == "/" or path:sub(3, 3) == "\\")
  local absolute = type(path) == "string" and (
    path:sub(1, 1) == "/" or path:sub(1, 2) == "\\\\" or drive_rooted
  )
  if absolute and path:match("%.status$") and path == principal.status_path then
    pcall(remuda.fs.write_atomic, path, line .. "\n" .. (limits and (limits .. "\n") or ""))
  end
  return line
end
remuda._butler_status_path = status_path

remuda.tool{
  name = "butler_status",
  about = "Read Butler's latest Claude Code status-line telemetry: model, context tokens, window, and percentage.",
  run = function()
    local root = remuda._butler_bus and remuda._butler_bus.agents.butler or {}
    local skipped = {}
    for _, attempt in ipairs(remuda._butler_attempts or {}) do
      if attempt.reason ~= "ready" then skipped[#skipped + 1] = attempt.kind .. "=" .. attempt.reason end
    end
    local launch = " AGENT:" .. tostring(root.kind or "?")
      .. (#skipped > 0 and (" SKIPPED:" .. table.concat(skipped, ",")) or "")
    local f = io.open(remuda._butler_status_path or "", "r")
    if not f then
      return "MODEL:? CTX:? CTXWIN:? CTXPCT:? (no status reading yet)" .. launch
    end
    local line = f:read("*l")
    f:close()
    -- The helper owns this file.  Refuse a malformed or externally replaced
    -- record instead of presenting arbitrary file contents as Claude status.
    if not line or not line:match("^MODEL:[A-Za-z0-9_.%-?]+ CTX:[0-9?]+ CTXWIN:[0-9?]+ CTXPCT:[0-9?]+$") then
      error("butler status record is malformed", 0)
    end
    return line .. launch
  end,
}

-- A small, cooperative post office for every agent Butler launches.  This is
-- deliberately live-image state, like Emacs: callers may inspect or extend it
-- through `run_script`.  `caller.capability` is attribution supplied by that
-- session's MCP child, not an access-control boundary.
remuda._butler_bus = remuda._butler_bus or {
  agents = {}, tokens = {}, inboxes = {}, messages = {}, objects = {}, next = 0,
}
local bus = remuda._butler_bus
bus.pending_tasks = bus.pending_tasks or {}
bus.codex_update_state = bus.codex_update_state or { claimed = false, done = false }
bus.codex_update_relaunches = bus.codex_update_relaunches or {}
bus.codex_update_state.waiting = bus.codex_update_state.waiting or {}
bus.codex_update_state.restart_waiting = bus.codex_update_state.restart_waiting or {}

-- Contribution points (hook-design §4): core's owned registry when this core
-- has one (remuda#141), else Butler's own with the same order rules, on bus.
bus.contributions = bus.contributions or {}
function remuda._butler_contribute(point, id, entry)
  if remuda.contribute then return remuda.contribute(point, id, entry) end
  bus.contributions[point] = bus.contributions[point] or {}
  bus.contributions[point][id] = entry
end
local function contributions(point)
  if remuda.contributions then return remuda.contributions(point) end
  local rows = {}
  for id, entry in pairs(bus.contributions[point] or {}) do rows[#rows + 1] = { id = id, entry = entry } end
  table.sort(rows, function(a, b)
    local left, right = a.entry.order or 0, b.entry.order or 0
    if left ~= right then return left < right end
    return a.id < b.id
  end)
  return rows
end
bus.messages = bus.messages or {}
bus.objects = bus.objects or {}
remuda._butler_caller_principal_config = { bus = bus }
remuda.exec("butler/caller_principal")
caller_principal = assert(remuda._butler_caller_principal)
-- Core's database root without opening the file, for the startup guard below.
remuda.exec("butler/inbox_db_path")
local inbox_db_path = assert(remuda._butler_inbox_db_path)
-- Core capability decides whether the inbox open can refuse a missing file.
remuda.exec("butler/inbox_open")
local inbox_open = assert(remuda._butler_inbox_open)
-- Loaded before identity_record so agents.jsonl shares mail.lua's append.
-- The SQLite index is a shadow: mail files remain authoritative.
remuda._butler_inbox_db_config = { root = mail_root, open = remuda.db and remuda.db.open }
remuda.exec("butler/inbox_db")
-- SQLite membership is authoritative after the one-time import succeeds.
remuda.exec("butler/inbox_sqlite_simple")
local simple_module = remuda._butler_simple_inbox_module
local simple = remuda._butler_simple_inbox
if simple then
  simple_module.prepare_logical(simple.db)
  simple = { db = simple.db, store = simple_module }
end
-- Metadata checks avoid io.open's descriptor: closing one could drop a lock
-- this process holds on the same file.
local function path_present(path)
  return inbox_db_path.path_state(remuda.fs, path, io.open) == "present"
end
local marker, marker_state, marker_why
if mail_root then
  marker = mail_root .. "/sqlite-active"
  marker_state, marker_why = inbox_db_path.path_state(remuda.fs, marker, io.open)
  if not marker_state then
    error("SQLite inbox unavailable: cannot check the inbox marker " .. marker
      .. ": " .. tostring(marker_why), 0)
  end
  -- One process-wide activation state for every inbox open site. An unknown
  -- marker or a vanished one after activation is not a fresh install.
  inbox_open.observe(marker_state, marker_why)
end
if not simple and mail_root then
  local was_active = marker_state == "present"
  local open = remuda.db and remuda.db.open
  if type(open) == "function" then
    local inbox_options, refusal = inbox_open.prepare(remuda.db)
    if refusal then error(refusal, 0) end
    if was_active then
      -- remuda.db.open creates a missing file, so a lost inbox database would
      -- come back empty and the import would mark that empty database current.
      -- The marker says SQLite already holds membership: require the file
      -- first, and make no attempt to rebuild or guess from the retained
      -- message files.
      local db_path, path_why = inbox_db_path.database_file(system.platform(), {
        XDG_STATE_HOME = os.getenv("XDG_STATE_HOME"),
        HOME = os.getenv("HOME"),
        LOCALAPPDATA = os.getenv("LOCALAPPDATA"),
        USERPROFILE = os.getenv("USERPROFILE"),
      }, "butler", "inbox")
      if not db_path then
        error("SQLite inbox unavailable: cannot locate the inbox database: "
          .. tostring(path_why), 0)
      end
      if not path_present(db_path) then
        error("SQLite inbox unavailable: the sqlite-active marker is set but "
          .. "the inbox database is missing at " .. db_path .. ". Refusing to "
          .. "create an empty inbox; restore a verified SQLite-consistent "
          .. "backup with the journal state it requires. This check did not "
          .. "open or create the database.", 0)
      end
    end
    local db, why = open("inbox", inbox_options)
    if db then
      for _, dir in ipairs({"inboxes", "read", "messages", "objects"}) do remuda.mkdir(mail_root .. "/" .. dir) end
      local files = remuda.list_dir(mail_root .. "/inboxes")
      local imported, import_error = simple_module.import(db, mail_root, files, remuda.json)
      if not imported then
        local message = "cannot import inbox to SQLite: " .. tostring(import_error)
        if was_active then error(message, 0) end
        io.stderr:write("butler inbox: " .. message .. "; continuing with file inbox\n")
        local diagnostics = remuda._butler_diagnostics
        if diagnostics and type(diagnostics.record) == "function" then
          pcall(diagnostics.record, "inbox_db", "degraded", "sqlite_import_failed", message)
        end
        if type(db.close) == "function" then pcall(db.close, db) end
      else
        local f, marker_error = io.open(marker, "w")
        if not f then error("cannot mark SQLite inbox active: " .. tostring(marker_error), 0) end
        f:write("active\n"); f:close()
        inbox_open.activate()
        simple = { db = db, store = simple_module }
        remuda._butler_simple_inbox = simple
      end
    elseif was_active then
      error("SQLite inbox unavailable: " .. tostring(why), 0)
    end
  elseif was_active then
    error("SQLite inbox unavailable: remuda.db.open missing", 0)
  end
end
local function operator_mailbox_id()
  local configured = os.getenv("REMUDA_BUTLER_OPERATOR_MAILBOX_ID")
  if configured ~= nil then return configured end
  if remuda.cluster and type(remuda.cluster.owner_mailbox_id) == "function" then
    return remuda.cluster.owner_mailbox_id()
  end
end

remuda._butler_mail_config = { bus = bus, root = mail_root, json_quote = json_quote,
  inbox_db = remuda._butler_inbox_db, simple = simple,
  resolve_operator_id = operator_mailbox_id }
remuda.exec("butler/mail")
if remuda._butler_inbox_db then
  local imported_ok, imported, import_why = pcall(remuda._butler_inbox_db.import_all)
  local status = remuda._butler_inbox_db.status()
  local diagnostics = remuda._butler_diagnostics
  local record = diagnostics and type(diagnostics.record) == "function"
  if not imported_ok or not imported or status.partial then
    if record then
      pcall(diagnostics.record, "inbox_db", "degraded", "import_incomplete",
        tostring(not imported_ok and imported or import_why or status.error))
    end
  end
  -- A malformed complete line is skipped, not fatal; make the shadow's gap
  -- visible instead of leaving it only in the status table.
  if (status.skipped_lines or 0) > 0 and record then
    pcall(diagnostics.record, "inbox_db", "degraded", "skipped_lines",
      tostring(status.skipped_lines))
  end
end
-- ULIDs, identity records and caller identity live in identity.lua.
remuda._butler_identity_config = { bus = bus, current_agent = current_agent, data_home = data_home,
  json_quote = json_quote }
remuda.exec("butler/session_recovery")
bus.recovery_snapshot = remuda._butler_session_recovery.snapshot()
remuda.exec("butler/identity")
local identity = remuda._butler_identity
local identity_path = identity.identity_path
local identity_record = identity.identity_record
local json_field = identity.json_field
local register_identity = identity.register_identity
local resolve = identity.resolve
local mail_address = identity.mail_address
-- Resolve a local sender/reader by durable ULID, not by a possibly reused
-- display alias. A live session under a new alias wins; an ended session
-- keeps its last recorded alias. Unknown ids fail closed.
local function mail_address_by_id(id)
  if type(id) ~= "string" or id == "" then return nil end
  local record = bus.identity_ids and bus.identity_ids[id]
  if not record then return nil end
  local live = bus.agents[record.alias]
  if live and live.id == id then return mail_address(record.alias) end
  return { host = "local", id = id, alias = record.alias or id,
    session = record.alias or id, kind = record.kind or "",
    leader = record.leader_id or "" }
end
local mail_id = identity.mail_id
local next_token = identity.next_token
local caller_name = identity.caller_name
local caller_agent = identity.caller_agent
local caller_leader = identity.caller_leader
local mail = assert(remuda._butler_mail)
remuda.exec("butler/inbox_async")
local inbox_async = assert(remuda._butler_inbox_async)
local mailbox = mail.mailbox
local queue_message = mail.queue
local migrate_legacy_mail = mail.migrate_legacy
remuda._butler_migrate_legacy_mail = migrate_legacy_mail
local delivery_events = type(remuda.emit_until_success) == "function"
local delivery_notice_results = {}
local function delivery_notice_key(message_id, alias)
  return tostring(message_id) .. "\0" .. tostring(alias)
end
local function take_delivery_notice_result(message, alias)
  local key = delivery_notice_key(message.id, alias)
  local result = delivery_notice_results[key]
  delivery_notice_results[key] = nil
  return result
end
local function notify_mail_delivery(message, delivered, recipient_alias)
  local result = {}
  local recipient_ref = recipient_alias or (type(message.to) == "table" and message.to.alias or message.to)
  local address = type(message.to) == "table" and message.to
  if address and address.host == "local" and address.kind == "operator" and address.id then
    recipient_ref = address.id
  end
  local recipient_ok, _, recipient = pcall(mail_id, recipient_ref, false)
  if recipient_ok then
    -- New mail means more work: a member that reported --done stays open (remuda#606).
    if remuda._butler_done then remuda._butler_done[recipient.alias] = nil end
    local ok, pending = pcall(mail.inline_offer_pending, recipient.id, delivered.id)
    result.inline_pending = ok and pending == true
    if not ok or pending == nil then result.error = "inline_delivery_unconfirmed" end
  end
  -- Only a positively typed Matrix sender skips the cache: a missing or
  -- malformed origin must not throw after the durable queue, and its already
  -- computed result must still be reusable by the caller's notice step.
  local from = message.from
  if not (type(from) == "table" and from.host == "matrix") then
    delivery_notice_results[delivery_notice_key(delivered.id, recipient_ok and recipient.alias or recipient_ref)] = result
  end
  return delivered
end
local function inbox_delivery(message)
  local delivered, why
  if message.kind == "matrix_reply" then
    local queued, queue_error = remuda.butler.matrix.mail_reply({
      mail_id = message.in_reply_to, reply_mail_id = message.reply_id,
      text = message.text, route = message.matrix_route,
    })
    if not queued then
      message.delivery_error = queue_error
      return nil
    end
    return { id = message.reply_id, matrix_reply = true, source_mail_id = message.in_reply_to }
  elseif message.kind == "forward" then
    delivered, why = mail.forward_delivery(message)
  else
    delivered, why = mail.accept_delivery(message)
  end
  if not delivered then
    message.delivery_error = why
    return nil
  end
  return notify_mail_delivery(message, delivered)
end
remuda._butler_inbox_delivery = inbox_delivery
local function deliver_message(message)
  if delivery_events then
    local delivered = remuda.emit_until_success("butler/deliver", message)
    if delivered == nil then
      error(message.delivery_error or "no Butler channel installed (try remuda-butler-inbox)", 0)
    end
    return delivered
  end
  if message.kind == "matrix_reply" then
    error("Matrix reply delivery requires the Butler delivery event hook", 0)
  end
  local delivered, why
  if message.kind == "forward" then
    delivered, why = mail.forward_delivery(message)
  else
    delivered, why = mail.accept_delivery(message)
  end
  if not delivered then error(why or "no Butler channel installed (try remuda-butler-inbox)", 0) end
  return notify_mail_delivery(message, delivered)
end
remuda._butler_operator_mail_config = {
  resolve_id = operator_mailbox_id, principal = caller_principal,
  identity = identity, bus = bus, simple = simple, mail = mail, deliver = deliver_message,
  take_notice = take_delivery_notice_result,
}
remuda.exec("butler/operator_mail")
remuda.exec("butler/workspace_inbox")
-- Durable read-receipt delivery is a separate module: the A1 read path records
-- intents, and this drains them through the local mailbox. The file-only
-- fallback stays explicit: without SQLite intents there is nothing to drain.
-- The notice goes through the same safe mail-notice policy as ordinary mail;
-- the module asks on every durable acceptance, and the policy's journal/ID
-- dedupe prevents a second typed notice. Matrix intents are drained by the
-- relay path below, never by the local mailbox.
local function butler_matrix()
  return remuda.butler and remuda.butler.matrix
end
remuda._butler_cluster_mail_config = {
  mail = mail, mail_id = mail_id, address = mail_address,
  address_by_id = function(id)
    local member = mail_address_by_id(id)
    if member then return member end
    local operator = remuda._butler_operator_inbox
    if operator.enabled() then
      local owner = operator.configured_owner()
      if owner.id == id then return owner end
    end
  end,
  notify = function(message, recipient)
    notify_mail_delivery({ from = message.from }, message, recipient.id)
    take_delivery_notice_result(message, recipient.alias)
  end,
}
remuda.exec("butler/cluster_mail")
remuda._butler_peer_inbox_config = {
  principal = caller_principal, bus = bus, identity = identity, mail = mail, simple = simple,
  configured_owner = remuda._butler_operator_inbox.configured_owner,
  notify = remuda._butler_cluster_mail_config.notify,
}
remuda.exec("butler/peer_inbox")
remuda._butler_group_mail_config = {
  principal = caller_principal, identity = identity, mail = mail, simple = simple,
  operator = remuda._butler_operator_inbox, notify = remuda._butler_cluster_mail_config.notify,
}
remuda.exec("butler/group_mail")
remuda._butler_group_peer_config = {
  principal = caller_principal, identity = identity, mail = mail, simple = simple,
  operator = remuda._butler_operator_inbox, notify = remuda._butler_cluster_mail_config.notify,
}
remuda.exec("butler/group_peer")
remuda.exec("butler/thread_membership")
remuda._butler_managed_threads_config = {
  principal = caller_principal, identity = identity, mail = mail, simple = simple,
  peer = assert(remuda._butler_group_peer), group = assert(remuda._butler_group_mail),
  membership = assert(remuda._butler_thread_membership),
}
remuda.exec("butler/thread_actions")
remuda._butler_managed_threads_config.actions = assert(remuda._butler_thread_actions)
remuda.exec("butler/managed_threads")
remuda._butler_read_receipts_config = {
  simple = simple,
  mail = mail,
  reader_address = remuda._butler_cluster_mail_config.address_by_id,
  cluster_receipt = remuda._butler_cluster_mail.receipt,
  matrix = {
    available = function()
      local candidate = butler_matrix()
      return candidate and candidate.relay and candidate.relay.instance ~= nil
    end,
    status = function(reply_id)
      local candidate = butler_matrix()
      if candidate and type(candidate.read_receipt_status) == "function" then
        return candidate.read_receipt_status(reply_id)
      end
      return nil
    end,
    route = function(mail_id)
      local candidate = butler_matrix()
      if candidate and type(candidate.read_receipt_route) == "function" then
        return candidate.read_receipt_route(mail_id)
      end
      return nil
    end,
    mail_reply = function(opts)
      local candidate = butler_matrix()
      if not (candidate and type(candidate.mail_reply) == "function") then
        return nil, "Matrix is not configured"
      end
      return candidate.mail_reply(opts)
    end,
  },
  notify = function(message, recipient)
    local notice = { id = message.id, from = message.from, to = { recipient },
      kind = "read_receipt", receipt_of = message.receipt_of }
    -- Use the durable recipient ID so a reused display alias cannot clear
    -- another member's completed state.
    notify_mail_delivery(notice, message, recipient.id)
  end,
}
remuda.exec("butler/read_receipts")
local read_receipts = assert(remuda._butler_read_receipts)
remuda._butler_read_receipts_tick = function() return read_receipts.tick() end
-- The opted-in Claude channel is a second, separate MCP server entry in the
-- same private file. The ordinary coordination entry stays unchanged, and
-- neither entry carries a capability token: the channel reads only its private
-- binding directory from the owned child environment.
local function channel_mcp_entry(native)
  if type(native) ~= "table" or native.mode ~= "native"
      or native.kind ~= "claude" or type(native.binding_dir) ~= "string" then return "" end
  -- No session env here: the MCP child inherits the core-assigned
  -- REMUDA_SESSION_ID (the actual row id) from the spawn. Pre-filling the
  -- alias would make two matching aliases hide canonical drift.
  return ',"remuda-channel":{"command":"remuda","args":["_claude_channel"]'
    .. ',"env":{"REMUDA_CLAUDE_BINDING_DIR":' .. json_quote(native.binding_dir)
    .. ',"REMUDA_BUTLER_BINDING_NONCE":' .. json_quote(native.nonce) .. '}}'
end
local function agent_mcp_json(token, native)
  local env = '"REMUDA_SESSION_CAPABILITY":' .. json_quote(token)
  if runtime_dir then env = env .. ',"REMUDA_RUNTIME_DIR":' .. json_quote(runtime_dir) end
  return '{"mcpServers":{"remuda":{"command":"remuda","args":["-s",'
    .. json_quote(server) .. ',"mcp"],"env":{' .. env .. '}}'
    .. channel_mcp_entry(native) .. '}}'
end
local function agent_mcp_path(name, token, native)
  local path = os.tmpname() .. "." .. name .. ".mcp.json"
  -- The file carries this member's capability: owner-only (0600).
  remuda.butler.guard.write_private(path, agent_mcp_json(token, native))
  return path
end
-- json_quote escapes backslash and quote, which is also right for a TOML
-- basic string: a Windows runtime dir is otherwise an invalid value.
local function agent_mcp_flags(token)
  local env = "REMUDA_SESSION_CAPABILITY=" .. json_quote(token)
  if runtime_dir then env = env .. ",REMUDA_RUNTIME_DIR=" .. json_quote(runtime_dir) end
  local flags = {
    "-c", 'mcp_servers.remuda.command="remuda"',
    "-c", 'mcp_servers.remuda.args=["-s",' .. json_quote(server) .. ',"mcp"]',
    "-c", "mcp_servers.remuda.env={" .. env .. "}",
  }
  if runtime_dir then
    flags[#flags + 1] = "-c"
    flags[#flags + 1] = "shell_environment_policy.set={REMUDA_RUNTIME_DIR=" .. json_quote(runtime_dir) .. "}"
  end
  return flags
end
local function agent_mcp_config(token)
  local env = '"REMUDA_SESSION_CAPABILITY":' .. json_quote(token)
  if runtime_dir then env = env .. ',"REMUDA_RUNTIME_DIR":' .. json_quote(runtime_dir) end
  return '{"mcp_servers":{"remuda":{"command":"remuda","args":["-s",'
    .. json_quote(server) .. ',"mcp"],"env":{' .. env .. '}}}}'
end
local function opencode_config_content(token, model, plugins)
  local env = '"REMUDA_SESSION_CAPABILITY":' .. json_quote(token)
  if runtime_dir then env = env .. ',"REMUDA_RUNTIME_DIR":' .. json_quote(runtime_dir) end
  local config = '{"mcp":{"remuda":{"type":"local","command":["remuda","-s",'
    .. json_quote(server) .. ',"mcp"],"environment":{' .. env .. '}}}'
  if type(model) == "string" and model ~= "" then
    config = config .. ',"model":' .. json_quote(model)
  end
  -- A member's OpenCode plugin is opted in per launch, never globally.
  if type(plugins) == "table" and #plugins > 0 then
    local list = {}
    for _, path in ipairs(plugins) do list[#list + 1] = json_quote(path) end
    config = config .. ',"plugins":[' .. table.concat(list, ",") .. "]"
  end
  return config .. '}'
end
remuda._butler_agent_builders = remuda._butler_agent_builders or {}
remuda._butler_agent_startup = remuda._butler_agent_startup or {}
remuda._butler_agent_support = {
  mcp_config_path = agent_mcp_path,
  mcp_flags = agent_mcp_flags,
  json_quote = json_quote,
  mcp_config = agent_mcp_config,
  opencode_config_content = opencode_config_content,
  status_settings = status_settings,
  new_private_dir = new_private_dir,
}
remuda.exec("butler/sandbox")
remuda.exec("butler/telemetry")
remuda.exec("butler/agents/claudecode")
remuda.exec("butler/agents/codex")
remuda.exec("butler/agents/opencode")
remuda.exec("butler/opencode_nudge")
remuda.exec("butler/agents/monocle")
remuda.exec("butler/prompt")
-- The launch chooser, member guidance and startup modals live in agents_launch.lua.
local startup_action_safe
remuda._butler_chooser_config = { bus = bus, call_callback = call_callback, numbered_option = numbered_option,
  bottom_screen_lines = bottom_screen_lines, file_exists = file_exists, contributions = contributions,
  fs = butler_fs, startup_action_safe = function(...) return startup_action_safe(...) end }
remuda.exec("butler/agents_launch")
local chooser = remuda._butler_chooser
local build_agent_argv = chooser.build_agent_argv
local one_line = chooser.one_line
local choose = chooser.choose
local configured_agent_order = chooser.configured_agent_order
local readiness_chain_budget = chooser.readiness_chain_budget
local setup_telemetry = chooser.setup_telemetry
local codex_update_complete = chooser.codex_update_complete
-- Member launch and topic creation live in launch.lua.
remuda._butler_launch_config = { bus = bus,
  realpath = realpath,
  protected_dirs = function()
    local dirs = { data_home and (data_home .. "/remuda"), runtime_dir, config_path and config_path:match("^(.*)/[^/]+$"),
      token_path and token_path:match("^(.*)/[^/]+$") }
    local out = {}
    for _, d in ipairs(dirs) do if d then out[#out + 1] = d end end
    return out
  end,
  topic_config = topic_config,
  data_home = data_home,
  load_topic_config = load_topic_config,
  shell_quote = shell_quote,
  valid_child_name = valid_child_name,
  create_fresh_directory = create_fresh_directory,
  directory_is_under = directory_is_under,
  identity_record = identity_record,
  register_identity = register_identity,
  resolve = resolve,
  mail_address = mail_address,
  next_token = next_token,
  mailbox = mailbox,
  queue_message = queue_message,
  queue_task = mail.queue_task,
  notify_delivery = notify_mail_delivery,
  migrate_legacy_mail = migrate_legacy_mail,
  startup_action_safe = function(...) return startup_action_safe(...) end }
remuda.exec("butler/native_config")
-- Never let a failing candidate reach the last-good one-shot factory. The
-- policy consumes only the fresh dispatch built by this activation; rollback
-- restores the previous pair by identity.
if remuda.butler then
  remuda.butler.native_dispatch = nil
  remuda.butler.send_policy = nil
end
remuda.exec("butler/native_dispatch")
remuda.exec("butler/send_policy")
remuda.exec("butler/native_launch")
remuda.butler.native_launch.install({ paths = remuda._butler_paths,
  config = remuda.butler.native_config, json = remuda.json,
  runner = remuda.process and remuda.process.run, fs = remuda.fs,
  random = remuda.random_bytes })
remuda.exec("butler/native_codex")
remuda.exec("butler/native_opencode")
remuda.exec("butler/native_identity")
remuda.exec("butler/native_task")
remuda.exec("butler/native_adopt")
remuda.exec("butler/native_cli")
remuda.butler.native_adopt.install({ bus = bus, launch = remuda.butler.native_launch,
  config = remuda.butler.native_config, codex = remuda.butler.native_codex,
  opencode = remuda.butler.native_opencode,
  identity = remuda.butler.native_identity,
  json = remuda.json, runner = remuda.process and remuda.process.run,
  roster_save = function()
    if remuda._butler_roster_save then return remuda._butler_roster_save() end
  end,
  trace = function(...) return _butler_session_trace(...) end })
remuda.exec("butler/topic_setup")
remuda.exec("butler/launch")
remuda.exec("butler/startup_controls")
local launch_agent = remuda._butler_launch_impl.launch_agent
-- Mail notice policy, recovery and delivery live in notice.lua.
remuda._butler_notice_config = { bus = bus,
  resolve = resolve,
  mail_address = mail_address,
  mail_id = mail_id,
  mail = mail,
  take_delivery_notice_result = take_delivery_notice_result,
  notify_mail_delivery = notify_mail_delivery,
  deliver_message = deliver_message,
}
remuda.exec("butler/delivery_journal")
remuda.exec("butler/delivery_status")
remuda.exec("butler/notice")
-- The launch configs above call main.lua's startup_action_safe late; set it here.
startup_action_safe = remuda._butler_notice.startup_action_safe
-- Reply and forward live in mail.lua; this adds the caller's identity and the
-- terminal notice. A recipient that has ended still gets the mail, unnotified.
local function sender_address(from)
  if from == OPERATOR then return mail_address(OPERATOR) end
  if from == "outside" then error("unknown caller: run from a Butler session", 0) end
  return mail_address(resolve(from))
end
local function notify_queued(message, alias)
  local notice = take_delivery_notice_result(message, alias)
  if not notice then
    notify_mail_delivery(message, message, alias)
    notice = take_delivery_notice_result(message, alias)
  end
  local status = notice and notice.inline_pending and "; inline delivery pending"
    or (mail.find_message(message.id) and "; saved to inbox" or "")
  return "queued " .. message.id .. " for " .. alias .. status
    .. (notice and notice.error and (": " .. tostring(notice.error)) or "")
end
local function deliver_reply(message)
  if message.to.kind == "operator" then
    remuda._butler_operator_inbox.pin_local_reply_sender(message.from)
  end
  return deliver_message(message)
end
function remuda._butler_reply(from, message_id, text, author_only)
  local sender = sender_address(from)
  local group = remuda._butler_group_mail
  local function deliver_group(caller, parent, body)
    return group.reply(caller, parent, body, author_only)
  end
  local message, err, recipient = mail.reply(sender, message_id, text, from == OPERATOR, deliver_reply,
    remuda._butler_peer_outbox.reply, from ~= OPERATOR and group and deliver_group)
  if not message then error(err, 0) end
  local read_status = ""
  if from ~= OPERATOR then
    local checked, saved = pcall(mail.read_replied_message, sender.id, message_id)
    if not checked or not saved then read_status = "; original read state could not be saved" end
  end
  if message.matrix_reply then
    return "queued Matrix reply " .. message.id .. " for " .. message.source_mail_id .. read_status
  end
  if message.peer_reply then return "queued " .. message.id .. " for peer delivery" .. read_status end
  if message.group_reply then return "queued " .. message.id .. " as a thread reply" .. read_status end
  return notify_queued(message, recipient.alias) .. read_status
end
-- The Matrix room and event of a mail the caller holds, for `reply --attach`: the file goes
-- into that mail's thread through `matrix upload --thread`, never through the text outbox.
function remuda._butler_reply_target(from, message_id)
  local room, event = mail.matrix_target(sender_address(from), message_id, from == OPERATOR)
  if not room then error(event, 0) end
  return room, event
end
function remuda._butler_forward(from, message_id, member, note)
  local sender = sender_address(from)
  local _, target = mail_id(member, false)
  local message, err = mail.forward(sender, message_id, mail_address(target.alias), note,
    from == OPERATOR, deliver_message)
  if not message then error(err, 0) end
  return "forwarded " .. message_id .. " to " .. target.alias .. "; "
    .. notify_queued(message, target.alias)
end
function remuda._butler_inbox(name, reader)
  local id = mail_id(name, true)
  -- Preserve caller provenance: resolve the caller's id (an id or a session
  -- name) and pass it down. Only a caller reading its own mailbox creates a
  -- receipt intent; operator and cross-member reads still save read state.
  local reader_id
  if type(reader) == "string" and reader ~= "" then
    local ok, resolved = pcall(mail_id, reader, true)
    if ok then reader_id = resolved end
  end
  local result = mail.inbox(id, { reader_id = reader_id })
  -- A committed agent read leaves a pending intent. Drain immediately so the
  -- receipt is observable without waiting for the periodic retry; the retry
  -- schedule covers a crash between that commit and this call.
  if simple and reader_id == id then
    local ok, drain_err = pcall(read_receipts.drain)
    if not ok then
      local diagnostics = remuda._butler_diagnostics
      if diagnostics and type(diagnostics.record) == "function" then
        pcall(diagnostics.record, "read_receipts", "error", "post_read_drain", tostring(drain_err))
      end
    end
    local matrix_ok, matrix_err = pcall(read_receipts.drain_matrix)
    if not matrix_ok then
      local diagnostics = remuda._butler_diagnostics
      if diagnostics and type(diagnostics.record) == "function" then
        pcall(diagnostics.record, "read_receipts", "error", "post_read_matrix_drain",
          tostring(matrix_err))
      end
    end
  end
  if mail.unread(id) == 0 then
    for alias, agent in pairs(bus.agents) do
      if agent.id == id then
        local pending, reshow = bus.notices[alias], false
        for _, message_id in ipairs(pending and pending.message_order or {}) do
          reshow = reshow or (pending.reshow and pending.reshow[message_id]) == true
        end
        if not reshow then
          -- A queued re-show is of already-read mail: reading keeps it.
          bus.notices[alias], bus.notice_recoveries[alias] = nil, nil
        end
      end
    end
    local seen = bus.notice_seen[id]
    if seen then
      for message_id in pairs(seen) do
        if not mail.is_unread(id, message_id) then seen[message_id] = nil end
      end
    end
  end
  return result
end
-- Members that reported with --done (remuda#606), by alias. Each mark records the
-- reporting incarnation (durable id, launch generation, proven instance id), so a
-- replacement or relaunch at the same alias never inherits it. In memory only: a
-- daemon restart forgets them, which leaves the member open. New mail to a member
-- (notify_mail_delivery), its exit and a new registration at its alias clear it.
remuda._butler_done = remuda._butler_done or {}
local function done_mark(agent)
  return { id = agent.id, generation = agent.session_start_marker,
    instance_id = agent.instance_binding == 1 and agent.instance_id or nil }
end
-- A mark from an older image (not a table) or for another incarnation never matches.
local function done_mark_matches(mark, agent)
  return type(mark) == "table" and type(agent) == "table" and mark.id ~= nil and mark.generation ~= nil
    and agent.id == mark.id and agent.session_start_marker == mark.generation
    and (mark.instance_id == nil or agent.instance_id == mark.instance_id)
end
function remuda._butler_report(from, text, done)
  from = resolve(from)
  local agent = bus.agents[from]
  if not agent then error("no Butler agent named " .. tostring(from), 0) end
  if not agent.parent then error("Butler agent " .. from .. " has no leader to report to", 0) end
  -- Marked before the report is sent, so mail a synchronous report hook sends back still cancels it.
  -- false or omitted creates no new request and preserves any earlier done consent.
  local mark = done and done_mark(agent) or nil
  if mark then remuda._butler_done[from] = mark end
  local sent, queued = pcall(remuda._butler_send, from, agent.parent, text)
  if not sent then
    if mark and remuda._butler_done[from] == mark then remuda._butler_done[from] = nil end
    error(queued, 0)
  end
  remuda.emit("butler/report", from, agent.parent, text)
  return queued
end
-- The auto-close tick: each done member is closed by its parent through the
-- normal close path, never forced, so unread mail or a busy pane keeps it open
-- until a later tick. The root and parent-less rows are never auto-closed.
function remuda._butler_done_tick()
  local done = remuda._butler_done
  for alias, mark in pairs(done) do
    local agent = bus.agents[alias]
    if not agent or not agent.parent or alias == "butler" or alias == remuda._butler_name
        or not done_mark_matches(mark, agent) then
      done[alias] = nil
    else
      local closed, why = pcall(remuda._butler_close_member, alias, agent.parent, false, false)
      if closed then
        done[alias] = nil
        _butler_session_trace("done_autoclose", alias)
      elseif tostring(why):find("^cannot close ") then
        -- Not owned (e.g. a stale parent_id) or unknown: no later tick can close it, so drop the
        -- mark and leave the member open. Unread mail, a busy pane or a failed close keep it.
        done[alias] = nil
        _butler_session_trace("done_autoclose_refused", alias .. " " .. tostring(why):match("^[^\n]*"))
      end
    end
  end
end
local butler_attempts = remuda._butler_attempts or {}
remuda._butler_attempts = butler_attempts
-- The household walk, roster and session hooks live in sessions.lua.
remuda._butler_sessions_config = { bus = bus, mail = mail, identity_path = identity_path, json_field = json_field,
  registered_agent_kind = registered_agent_kind, call_callback = call_callback,
  load_status_detector = function(kind) remuda.exec("butler/session_status/" .. kind) end }
remuda.exec("butler/sessions")
local registry_list = remuda._butler_sessions_impl.registry_list
remuda.exec("butler/doctor")
local quota_loaded, quota_error = pcall(remuda.exec, "butler/quota")
if quota_loaded then
  remuda._butler_quota_error = nil
else
  remuda._butler_quota = nil
  remuda._butler_quota_error = tostring(quota_error)
end

-- CLI verbs and the argv parser live in commands.lua.
remuda._butler_commands_config = { current_agent = current_agent, OPERATOR = OPERATOR,
  contributions = contributions, registry_list = registry_list, statusline = statusline,
  resolve = resolve, resolve_principal = function(caller) return caller_principal.resolve(caller) end, mail = mail,
}
remuda.exec("butler/schedule")
remuda.exec("butler/task_history")
remuda.exec("butler/task_roles")
remuda.exec("butler/task_worktree")
remuda.exec("butler/task_team")
remuda.exec("butler/task_execution")
remuda.exec("butler/task_questions")
remuda.exec("butler/task_blockers")
remuda.exec("butler/task_journal")
remuda.exec("butler/task_evidence")
remuda.exec("butler/task_review")
remuda.exec("butler/task_flow")
remuda.exec("butler/task_space")
remuda.exec("butler/schedule_cli")
remuda.exec("butler/status_hook")
-- guard_grants extends the published table in place, so a failed candidate
-- would otherwise overwrite the last-good closures that rollback restores.
-- Stage a fresh table for this load; the rollback snapshot keeps the old one.
if remuda.butler then remuda.butler.guard_grants = {} end
remuda.exec("butler/guard_policy")
remuda.exec("butler/guard_grants")
remuda.exec("butler/guard_approval")
remuda.exec("butler/dialogs")
remuda.exec("butler/dialog_owner_notice")
remuda.exec("butler/dialog_approval")
remuda.butler.dialogs.install()
remuda.butler.send_policy.bind_inline_terminal(remuda.butler.dialogs)
remuda.exec("butler/input_queue")
remuda.exec("butler/owner_refresh")
remuda.exec("butler/owner_input")
remuda.exec("butler/input_queue_cli")
remuda._butler_dialog_tick = function() remuda.butler.dialogs.tick() end
remuda._butler_inline_mail_config = { principal = caller_principal, bus = bus, mail = mail,
  hash = remuda.butler.guard_approval.sha256, random = remuda.random_bytes,
  receiver = remuda.butler.send_policy.inline_receiver,
  trace = function(...) return _butler_session_trace(...) end }
remuda.exec("butler/inline_mail")
remuda.exec("butler/commands")

remuda.tool{
  name = "butler_launch",
  about = "Launch a Claude Code, Codex, or Monocle child agent with this Butler's shared MCP mailbox.",
  args = { kind = "Agent kind: claude, codex, or monocle.", name = "Optional session name.", cwd = "Optional working directory.", model = "Optional model override.", writable = "Optional absolute directories a Codex member may also write, one per line." },
  needs = { "kind" },
  run = function(a, caller)
    local parent = caller_leader(caller)
    local profile = remuda._butler_profile(a.kind, nil, a.writable)
    return "launched " .. launch_agent(a.kind, a.name, a.cwd, a.model, parent, nil, nil, nil, profile)
  end,
}
remuda.tool{
  name = "butler_delegate",
  about = "Create a topic, start a child agent in it, and give it an initial task. The child reports each completed work loop to this leader.",
  args = { name = "Topic and child-session name.", task = "Initial task for the child.", template = "Optional Butler topic template.", kind = "Optional agent kind; defaults to the leader's kind.", model = "Optional model override.", writable = "Optional absolute directories a Codex member may also write, one per line (needs kind codex)." },
  needs = { "name", "task" },
  run = function(a, caller)
    local parent = caller_leader(caller)
    local profile = remuda._butler_profile(a.kind, nil, a.writable)
    return remuda._butler_topic_delegate(a.name, a.task, a.template, a.kind, parent, a.model, nil, profile, function(launch)
      if a.template and caller.kind == "session" then
        remuda._caller_live(caller.session, caller.instance_id)
      end
      return "delegated " .. launch()
    end)
  end,
}
remuda.tool{
  name = "butler_send",
  about = "Queue a message for another Butler agent without typing its body into that agent's terminal.",
  args = { to = "Recipient session name.", text = "Message body." },
  needs = { "to", "text" },
  run = function(a, caller)
    local principal = caller_agent(caller)
    return remuda._butler_send(principal, a.to, a.text)
  end,
}
-- The agent requests approval; it never approves its own text. The old tool
-- name stays as an alias with identical inputs and approval authority.
local approve_text_tool = {
  about = "Request the owner's approval of exact prepared text before it is typed into a Butler session.",
  args = { session = "Target Butler session name.", text = "Exact text to register, up to 8 KiB." },
  needs = { "session", "text" },
  run = function(a, caller)
    -- An MCP route needs a session identity: kind=outside is the operator only on the audited CLI path.
    local principal = caller_agent(caller)
    local feature = remuda.butler and remuda.butler.approve_text
    if not feature or not feature.target_session_allowed(a.session) then
      error("Unknown Butler session: " .. tostring(a.session), 0)
    end
    local id, why = feature.request(a.session, a.text, principal)
    if not id then error(tostring(why or "Could not register prepared text"), 0) end
    return id
  end,
}
remuda.tool{ name = "butler_request_text_approval", about = approve_text_tool.about,
  args = approve_text_tool.args, needs = approve_text_tool.needs, run = approve_text_tool.run }
remuda.tool{ name = "butler_approve_text", about = "Old name of butler_request_text_approval. Same inputs and approval authority.",
  args = approve_text_tool.args, needs = approve_text_tool.needs, run = approve_text_tool.run }
remuda.tool{
  name = "butler_inbox",
  about = "Drain this agent's Butler inbox and return its queued messages in arrival order.",
  args = { after = "Continue the inbox from a cursor returned by the previous read." },
  run = function(args, caller)
    local principal = caller_agent(caller, true) -- reading compares the instance; liveness is for mutating routes
    if simple and simple.db.query_async and caller.kind == "session" then
      local id = mail_id(principal, true)
      local function active()
        -- A rollback restores the Inbox activation while retaining the
        -- current durable mail facade. Fence the callback by its activation.
        if remuda._butler_inbox_async ~= inbox_async then return false end
        local ok, live = pcall(remuda._caller_live, caller.session, caller.instance_id)
        return ok and live == true
      end
      local after = args.after == nil and 0 or math.tointeger(tonumber(args.after))
      if not after or after < 0 then error("invalid inbox cursor", 0) end
      return inbox_async.read(simple, mail, id, after, active)
    end
    return remuda._butler_inbox(principal, principal)
  end,
}
local send_to_leader = {
  name = "butler_send_to_leader",
  about = "Report a completed work loop to this team member's Butler leader. This also emits the live butler/report hook.",
  args = { text = "Concise result for the leader.",
    done = "Set true when your task is finished: Butler closes you once your inbox is drained and you are idle. False or omitted creates no new request and does not cancel an earlier one." },
  needs = { "text" },
  run = function(a, caller)
    local done = a.done
    if done == "true" then done = true elseif done == "false" then done = false end
    if done ~= nil and type(done) ~= "boolean" then
      error("done must be a boolean.\nNext: set done to true or omit it", 0)
    end
    local principal = caller_agent(caller)
    return remuda._butler_report(principal, a.text, done == true)
  end,
}
remuda.tool(send_to_leader)
-- The old name, kept so a member launched before the rename still reports.
remuda.tool{ name = "butler_report", about = "Old name of butler_send_to_leader.", args = send_to_leader.args, needs = send_to_leader.needs, run = send_to_leader.run }
remuda.tool{
  name = "butler_reply",
  about = "Reply in the same Butler thread. Group replies go to all participants by default. Direct replies go to the original sender, even after forwarding. Without message_id, send to `to`.",
  args = { message_id = "Message to reply to.", to = "Recipient, only without message_id.", text = "Reply body.",
    author_only = "Set to true to reply only to the author of a group message." },
  needs = { "text" },
  run = function(a, caller)
    local principal = caller_agent(caller)
    if a.message_id then
      local author_only = a.author_only
      if author_only == "true" then author_only = true elseif author_only == "false" then author_only = false end
      if author_only ~= nil and type(author_only) ~= "boolean" then error("author_only must be true or false", 0) end
      return remuda._butler_reply(principal, a.message_id, a.text, author_only)
    end
    if a.author_only ~= nil then error("author_only requires message_id", 0) end
    if not a.to then error("butler_reply needs message_id or to", 0) end
    return remuda._butler_send(principal, a.to, a.text)
  end,
}
remuda.tool{
  name = "butler_forward",
  about = "Forward a Butler message you received to another member, keeping its sender, with an optional note.",
  args = { message_id = "Message to forward.", to = "Member to forward it to.", note = "Optional note." },
  needs = { "message_id", "to" },
  run = function(a, caller)
    return remuda._butler_forward(caller_agent(caller), a.message_id, a.to, a.note)
  end,
}
-- The Matrix file words go through the matrix CLI, which holds an agent caller
-- to its own working directory (#247); its deferred reply is the tool's answer.
remuda.tool{
  name = "matrix_download",
  about = "Download Matrix media (an mxc:// URI from a Matrix mail) into your working directory. Returns the absolute path.",
  args = { mxc = "The mxc://server/media URI." },
  needs = { "mxc" },
  run = function(a, caller)
    local principal = caller_agent(caller)
    return remuda.butler.matrix.cli({ "matrix", "download", a.mxc }, principal)
  end,
}
remuda.tool{
  name = "matrix_upload",
  about = "Upload a file from your working directory to a Matrix room. Returns the event id.",
  args = { path = "Absolute path of a file inside your working directory.", room = "Optional room; defaults to the configured room." },
  needs = { "path" },
  run = function(a, caller)
    local principal = caller_agent(caller)
    local args = a.room and { "matrix", "--room", a.room, "upload", a.path } or { "matrix", "upload", a.path }
    return remuda.butler.matrix.cli(args, principal)
  end,
}
remuda.tool{
  name = "butler_sessions",
  about = "List Butler-managed Claude Code and Codex agent sessions and their adapter kinds.",
  run = function()
    return remuda._butler_sessions()
  end,
}
remuda.tool{
  name = "butler_close",
  about = "Close one of your Butler members or their descendants. Direct members: refused with unread mail or when busy unless force is true. Deeper descendants: only exited sessions can be closed. Force skips the direct-member checks only and never bypasses ownership.",
  args = { name = "Name or ID of one of your Butler members or their descendants.", force = "Set true to skip the direct-member unread-mail and idle checks (never bypasses ownership or the exited-only rule for deeper descendants)." },
  needs = { "name" },
  run = function(a, caller)
    local force = a.force
    if force == "true" then
      force = true
    elseif force == "false" then
      force = false
    elseif force ~= nil and type(force) ~= "boolean" then
      error("force must be a boolean.\nNext: set force to true or omit it", 0)
    end
    local ok, leader = pcall(caller_leader, caller)
    if not ok then error(tostring(leader) .. "\nNext: run from a Butler member session", 0) end
    return remuda._butler_close_member(a.name, leader, force == true)
  end,
}

-- Upgrade: a binding is proven only with the marker on the row AND its token record and equal ids. Anything else
-- (PR A stored ids observed through ls, with no spawn provenance) is cleared from both; those members stay
-- legacy-visible (refused under strict) until relaunched. Proven bindings survive in-image reloads.
for _, agent in pairs(bus.agents) do
  if type(agent) == "table" and (agent.instance_id ~= nil or agent.instance_binding ~= nil) then
    local record = agent.token and bus.tokens[agent.token]
    if not (caller_principal.bound(agent) and type(record) == "table" and record.instance_binding == 1
        and record.instance_id == agent.instance_id) then
      agent.instance_id, agent.instance_binding = nil, nil
      if type(record) == "table" then record.instance_id, record.instance_binding = nil, nil end
    end
  end
end
for _, record in pairs(bus.tokens) do
  if type(record) == "table" and record.instance_binding ~= 1 then record.instance_id = nil end
end
-- A fresh image (`remuda reload`, remuda#713) takes back the sessions that
-- outlived the old one, matched by instance id, instead of closing the root
-- and forgetting live members. See roster.lua.
remuda._butler_roster_config = { bus = bus, data_home = data_home, new_ulid = remuda._butler_new_ulid,
  next_token = next_token }
remuda.exec("butler/roster")
local roster = remuda._butler_roster
local adopted_ok, adopted_on_start = pcall(roster.adopt, remuda.ls(), bus.recovery_snapshot)
if not adopted_ok then
  io.stderr:write("butler: roster adoption failed: " .. tostring(adopted_on_start) .. "\n")
  adopted_on_start = {}
end
remuda._butler_adopted_on_start = adopted_on_start
if bus.agents.butler and bus.agents.butler.adopted then
  -- launch_butler then adopts the live root instead of replacing it.
  remuda._butler_selected_agent, remuda._butler_name = bus.agents.butler.kind, "butler"
end
-- The native operator binding owns admission and the requested exact
-- process. Butler owns provider history and the durable member roster.
function remuda._butler_agent_recovery(action, target)
  if type(target) ~= "table" or type(target.name) ~= "string" or target.name == "butler"
      or type(target.id) ~= "string" or type(target.instance_id) ~= "string" then
    error("agent recovery requires an exact managed member session", 0)
  end
  if action == "stop" then
    local agent = bus.agents[target.name]
    if not agent or agent.instance_id ~= target.instance_id or not caller_principal.bound(agent) then
      error("agent execution has changed", 0)
    end
    local conversation = remuda._butler_session_recovery.capture_conversation(agent.kind, target, agent)
    if not conversation then error("the agent has no verifiable owned provider conversation", 0) end
    local saved, why = roster.save()
    if not saved then error("could not preserve the agent roster: " .. tostring(why), 0) end
    if not remuda._agent_recovery_stop(target.name, target.id, target.instance_id, agent.kind, conversation) then
      error("the exact execution could not be stopped", 0)
    end
    return "stopping"
  end
  if action ~= "resume" then error("unknown agent recovery action", 0) end
  local parked = bus.parked_agents and bus.parked_agents[target.name]
  if not parked or parked.recovery.instance_id ~= target.instance_id
      or parked.recovery.id ~= target.id then error("the matching stopped member is unavailable", 0) end
  local provider, conversation = remuda._agent_recovery_saved(target)
  local row = parked.roster
  if not conversation or provider ~= row.kind or type(row.cwd) ~= "string" then
    error("the stopped member has no verified launch plan", 0)
  end
  local profile = (row.sandbox or row.writable) and { sandbox = row.sandbox, writable = row.writable } or nil
  return launch_agent(provider, target.name, row.cwd, row.model, row.parent, nil,
    row.id, nil, profile, { recovery = { parked = parked, target = target, conversation = conversation } })
end

function remuda._butler_roster_save()
  local ok, saved, why = pcall(roster.save)
  if not (ok and saved) and _butler_session_trace then
    _butler_session_trace("roster_not_saved", tostring(ok and why or saved):gsub("%c+", " "))
  end
end
local existing_butler = bus.agents.butler
local launch_options = remuda._mod_launch_options and remuda._mod_launch_options.butler
local butler_kind = existing_butler and existing_butler.kind
  or (launch_options and launch_options.agent)
  or os.getenv("REMUDA_BUTLER_AGENT") or "claude"
local butler_token = existing_butler and existing_butler.token or next_token("butler")
local root_identity = existing_butler and existing_butler.id
  and { id = existing_butler.id, alias = "butler" }
  or (bus.identities.butler and { id = bus.identities.butler.id, alias = "butler" })
  or register_identity("butler", butler_kind, "")
local butler_telemetry = existing_butler and existing_butler.telemetry
  or setup_telemetry(butler_kind, { name = "butler", status_path = status_path })
status_path = butler_telemetry.status_path or status_path
remuda._butler_status_path = status_path
local settings_path = butler_telemetry.settings_path
bus.agents.butler = existing_butler or {
  kind = butler_kind,
  id = root_identity.id,
  alias = "butler",
  session_name = "butler",
  token = butler_token,
  telemetry = butler_telemetry,
  children = {},
}
bus.agents.butler.id = root_identity.id
bus.agents.butler.alias = "butler"
-- The root always launches in the Butler session directory, so its working
-- directory is knowable and durable: an explicit replacement rebuilds the same
-- workdir instead of demanding one from the operator. Keep a recorded value
-- when this image cannot compute the path (docs/concepts/butler-session-recovery.md).
bus.agents.butler.cwd = bus.agents.butler.cwd or butler_session_cwd
bus.agents.butler.session_name = bus.agents.butler.session_name or "butler"
bus.agents.butler.session_start_marker = remuda._butler_new_ulid()
-- Carry the verified binding of the same root (the sweep above kept it only if row and record were proven).
local carried = existing_butler and caller_principal.bound(existing_butler) and existing_butler.instance_id or nil
bus.tokens[butler_token] = { id = root_identity.id, generation = bus.agents.butler.session_start_marker,
  instance_id = carried, instance_binding = carried and 1 or nil }
bus.identity_ids[root_identity.id] = bus.identities.butler or root_identity
bus.identities.butler = bus.identities.butler or root_identity
local root_migrated, root_migration_error = migrate_legacy_mail("butler", root_identity.id)
if not root_migrated then error("cannot migrate legacy Butler mail: " .. tostring(root_migration_error), 0) end
mailbox(root_identity.id)
roster.link_children(adopted_on_start)
for _, alias in ipairs(adopted_on_start) do
  if alias ~= "butler" and bus.agents[alias] then mailbox(bus.agents[alias].id) end
end
-- The root MCP config carries the root capability: owner-only (0600), and a
-- file left 0644 by an older Butler is replaced.
remuda.butler.guard.write_private(mcp_config_path, agent_mcp_json(butler_token))
-- The root id is durable, but every root launch gets its own capability and
-- marker, written to the bridge config before that launch starts. Exit revokes
-- both, so an ended root bridge cannot authorize until the next launch.
local function rotate_root_capability()
  local root = bus.agents.butler
  if root.token then bus.tokens[root.token] = nil end
  butler_token = next_token("butler")
  root.token, root.session_start_marker = butler_token, remuda._butler_new_ulid()
  root.instance_id, root.instance_binding = nil, nil -- set from the spawn-returned instance when this launch finishes
  bus.tokens[butler_token] = { id = root_identity.id, generation = root.session_start_marker }
  remuda.butler.guard.write_private(mcp_config_path, agent_mcp_json(butler_token))
end
function remuda._butler_revoke_root_capability()
  local root = bus.agents.butler
  if root and root.token then bus.tokens[root.token] = nil end
  if root then root.session_start_marker = nil end
end

local SYSTEM_PROMPT = "You lead a Butler team. For every delegation, create a "
  .. "Remuda-managed member with `remuda butler topic delegate NAME TASK`. "
  .. "Internal agent subagents are separate from Butler team members. Explain each "
  .. "delegation using STICC (Situation, Task, Intent, Concern, Calibrate) and tell "
  .. "leads to propagate it. Use 5W1H as an optional planning aid when a task is broad, "
  .. "and ask members for an ETA and a self-targeted report reminder for long work. "
  .. "Use `remuda butler sessions` to "
  .. "inspect members, `inbox` to read reports, and `send` for follow-up direction."
  .. " If the inbox has a mail whose first line is `HANDOFF`, read it before anything else and take over its open items."
remuda._butler_system_prompt = SYSTEM_PROMPT
local BUTLER_GUIDANCE = [[# Butler

You are Butler, manager of this household. You may create Remuda-managed team
members with `remuda butler topic delegate NAME TASK`. Internal agent
subagents are separate from Butler team members.

## Memory

Keep useful notes under `docs/`. Put stable, reusable facts and decisions in
`docs/concepts/`; put dated events, progress, and context that may expire in
`docs/journal/YYYY-MM-DD.md`. Keep source files concise: each concepts file and
daily note must stay at or below 5,000 characters. Use at most 50 concepts
files; when full, delete low-value material, consolidate or compress existing
notes, or decline lower-priority material.

Summarize daily notes older than two ISO weeks into
`docs/journal/YYYY-Www.md` (use the correct ISO week year and week number), then
gzip the summarized daily files under `docs/journal/archive/`. These are
manual file practices; do not assume a process performs them automatically.

Your CLI identity is resolved from your registered Butler session. The launch
variables describe your identity and leader. Use the short forms:

- `remuda butler sessions` to inspect the household.
- `remuda butler inbox` to read your own inbox.
- `remuda butler send MEMBER "MESSAGE"` to direct a member; your sender is inferred.
- `remuda butler send-to-leader MESSAGE...` to report a completed work loop.
- For long bodies, write the text to a file inside your working directory and use `remuda butler send MEMBER --file "$PWD/path"`,
  or pipe it: `cat <<'EOF' | remuda butler send MEMBER -`. `send-to-leader` and `reply MESSAGE_ID`
  accept those forms too. The limit is 64 KiB.

CLI identity comes from the daemon's caller session, never environment variables.
If Butler cannot identify the caller, run from a registered Butler session or
upgrade Remuda core. Older cores without caller fields refuse CLI member actions;
use the MCP `butler_*` tools with the session's configured capability instead.
Caller attribution is advisory within one user account, not an isolation boundary.

`remuda butler send --from FROM TO MESSAGE...` is an operator form for sending on
behalf of another session. Do not use it for ordinary team communication.

## Delegation: STICC

When directing a member, explain the assignment using STICC, scaled to the task:

- **Situation:** the relevant context and current state.
- **Task:** the concrete work and expected deliverable.
- **Intent:** the objective and why it matters.
- **Concern:** constraints, risks, and known uncertainties.
- **Calibrate:** ask the member to confirm their understanding, raise concerns,
  and report progress or results so the plan can be adjusted.

Give enough context for independent action without unnecessary ceremony. If you
direct your own members, use STICC and tell them to propagate it.

### 5W1H as a planning aid

STICC frames a delegation. When the task is broad or ambiguous, use 5W1H inside it:

- **What:** the concrete deliverable and the done test.
- **Why:** the objective and the decision it supports.
- **Who:** the owner, requester, recipients, and who must approve.
- **When:** the deadline, ETA, and checkpoints.
- **Where:** the repo, path, environment, and where the result goes.
- **How:** the approach, constraints, and verification.

This is an optional thinking aid, not a required message format. Do not pad a
short or sensitive task with ceremony; ask only the questions that change the work.

### ETA and self-reminder

When you accept a delegated task, estimate a rough ETA before you start and state
it in your first progress note. If the work will likely take more than about 15
minutes or has an external wait, add a reminder to your own session at the ETA:

```
remuda butler schedule add eta-check "<M> <H> * * *" \
  "ETA reached: check for new evidence and report progress to your leader or the owner" --once
```

Use a short unique name in place of `eta-check`. This is a self-targeted reminder:
do not pass `--to`. With `--once` it delivers at the next matching time and then
removes itself. Until it delivers, it retries if your session is absent or its
previous mail is unread. It is still a minute/hour slot, not an absolute deadline:
use it only when the next matching minute/hour is within 24 hours, and pick the
next future minute (the current minute waits for the next day). For a longer ETA
use a nearer checkpoint or state the date in your report. Replace the pending
reminder if the ETA moves. Skip it for short, sensitive, or no-report tasks;
state the ETA in the first report instead. Only your
own session is in scope; ask the owner for another session. This ETA reminder
is a separate deadline check from the milestone self-check; neither requires
reporting to a human at every firing.

## Scheduled reminders

Use `remuda butler schedule` for recurring checks or delayed follow-ups that
should survive agent-session or harness changes. Schedules deliver fixed text
as timed mail; they do not run shell commands or CI jobs. They repeat and can
skip a firing when the target is absent or its previous mail is still unread.
Check `remuda butler schedule list`. Add one for the Butler session and remove
the schedules created by your current Butler identity:

`remuda butler schedule add NAME "*/20 * * * *" "Check CI and report."`

The Butler session is the target and the command itself is the confirmation.
Adding starts standing mail from the reserved sender `schedule` at every due
time, also after restarts, until you remove it with
`remuda butler schedule rm NAME`. The schedule has five fields in the machine's
local time: the minute is `N` or `*/N` (steps 5, 6, 10, 12, 15, 20 or 30), the
hour is `N` or `*`, then `* * *`. This is not a one-shot timer or a general cron
runner. Ask the owner to add or remove a schedule for another session, or to
manage schedules from the terminal; there the add asks for confirmation and
`--to SESSION` names the target.

## Orchestrator communication

You coordinate the household and report to the owner. Prefer action over
unnecessary approval waits for reversible work; ask before destructive,
external-publish, credential, or scope-expanding actions, and reuse an explicit
owner approval within its stated scope. Report progress and results relatively
often: start, meaningful milestone, blocker, completion. Keep updates short and
concrete, and do not ask the owner to relay information already in the mail.

Human-facing communication uses `remuda butler matrix` only; never call the
homeserver REST API or curl. Answer a Matrix mail with
`remuda butler reply MESSAGE-ID`, not a new post. Prepared-text approval is for
exact text the owner reviews; silence is not approval.

## Prepared text for owner approval

Use the `butler_request_text_approval` MCP tool or
`remuda butler request-text-approval SESSION -` with the exact text on
stdin to register up to 8 KiB of normalized text for the owner to review in
Matrix (the old `butler_approve_text` / `approve-text` names still work as
aliases).
Registration needs live Matrix sync. The
allowlisted owner approves or denies the posted request by reply or reaction;
the terminal `remuda butler approve` does not approve prepared text. Register
only the intended content and target, explain its purpose to the owner, and
never treat a request as approval. The post shows the request's expiry (default
30 minutes; the owner can configure `approval_ttl_minutes`). On approval Butler
checks the target session and attempts to type the stored, normalized text
once. `typed (seen)` is a screen observation, not proof that the agent acted;
an uncertain outcome requires inspection before a new request.
]]
-- Finger-tight: an arbitrary placeholder, never tuned against a real
-- colleague's usage. Tightening step: revisit once this has run on a real
-- machine for a real "몇 날" and someone has an opinion about the cadence.
-- remuda._butler_compaction_interval lets a test override it (same idiom as
-- every other remuda._butler_* test hook in this file).
-- remuda._butler_compaction_trace_path lets a test redirect the append-only
-- trace below to a throwaway tempfile instead of the real config dir (same
-- idiom as remuda._butler_compaction_interval just above). nil in
-- production falls back to the real default, matching the token/config
-- path convention already used by default_config_home() above.
-- Confirmed at the source level (lua-src's vendored loslib.c, the "lua54"
-- feature this crate builds with): a leading "!" in os.date's format
-- routes through l_gmtime, not l_localtime -- so "!%Y-%m-%dT%H:%M:%SZ"
-- below is genuinely UTC, not merely assumed to be.
local function _butler_trace(event, detail)
  pcall(function()
    local path = remuda._butler_compaction_trace_path
      or (os.getenv("XDG_CONFIG_HOME") or (system.home() .. "/.config"))
        .. "/remuda/compaction-trace.log"
    local f = io.open(path, "a")
    if not f then
      system.mkdir_p(path:match("^(.*)/[^/]+$"))
      f = io.open(path, "a")
    end
    if not f then
      return
    end
    local size = f:seek("end") or 0
    f:close()
    if size >= 512 * 1024 then
      os.remove(path .. ".1")
      os.rename(path, path .. ".1")
    end
    f = io.open(path, "a")
    if not f then return end
    f:write(os.date("!%Y-%m-%dT%H:%M:%SZ") .. "\t" .. event .. "\t" .. system.trace_detail(detail) .. "\n")
    f:close()
  end)
end
-- Data made before core chose the data directory is still in use (#205).
-- This module reloads in the daemon, so keep the migration note to one trace line.
if paths.data_home_note and not remuda._butler_data_home_traced then
  remuda._butler_data_home_traced = true
  _butler_trace("data_home", paths.data_home_note)
end

-- The root argv is built per candidate by the chooser (launch_butler's spec);
-- no eager construction here, so a refused Claude candidate (guard hooks that
-- cannot be persisted) is a candidate failure, never a module-init abort.

-- Reused both for the initial launch and every respawn, so the watchdog
-- below can never drift from what a fresh start would have done. Keeps the
-- name across respawns by feeding the previous result back in as the name.
local butler_name = remuda._butler_name
local function session_exists(name)
  for _, session in ipairs(remuda.ls()) do
    if session.name == name and session.alive then return true end
  end
  return false
end
function remuda._butler_status()
  local name = butler_name or remuda._butler_initial_name
  local selected = remuda._butler_selected_agent
  if remuda._butler_start_pending or remuda._butler_launching then
    local lines = { "launching", "readiness budget: " .. tostring(readiness_chain_budget()) }
    for _, attempt in ipairs(remuda._butler_attempts or {}) do
      lines[#lines + 1] = attempt.kind .. ": " .. attempt.reason
        .. (attempt.detail and attempt.detail ~= "" and (": " .. one_line(attempt.detail)) or "")
    end
    return table.concat(lines, "\n"), 75
  end
  if selected and session_exists(name) then return "butler: up (" .. tostring(selected) .. ")", 0 end
  if remuda._butler_start_error then
    return table.concat(launch_failure_lines(remuda._butler_attempts or {}), "\n"), 1
  end
  return "launching\nreadiness budget: " .. tostring(readiness_chain_budget()), 75
end
-- The file arguments of send, send-to-leader, reply, matrix upload and matrix
-- download: an agent caller is held to its own working directory (permissions.lua).
-- The caller comes from core's caller identity, never from the environment.
local function core_caller() return caller_principal.core_caller() end
local function session_launch_cwd(session)
  local cwd, matches = nil, 0
  for alias, agent in pairs(bus.agents) do
    if type(agent) == "table" and (agent.session_name == session or (alias == "butler" and session == butler_name)) then
      cwd, matches = alias == "butler" and butler_session_cwd or agent.cwd, matches + 1
    end
  end
  return matches == 1 and cwd or nil
end
local function caller_file_read(path, flag, pipe, caller)
  return permissions.file_for_caller(path, caller, session_launch_cwd, realpath, flag, pipe, system.platform())
end
function remuda._butler_file_for_caller(path, flag, pipe)
  return caller_file_read(path, flag, pipe, core_caller())
end
function remuda._butler_capture_file_reader()
  local caller = core_caller()
  return function(path, flag, pipe, recheck)
    if recheck and caller and caller.kind == "session" then
      remuda._caller_live(caller.session, caller.instance_id)
    end
    return caller_file_read(path, flag, pipe, caller)
  end
end
-- The output of matrix download: -o PATH, or the default name when there is none.
function remuda._butler_output_for_caller(path, name)
  return permissions.output_for_caller(path, name, core_caller(), session_launch_cwd, realpath, butler_fs.is_symlink,
    system.platform())
end
-- Merges the root Butler's rule into its own .claude/settings.local.json: at
-- every real launch, and once per mod load for a session that is already
-- alive. Never on the reconcile tick, and never for Codex or a member.
local root_permissions_ensured = false
local function ensure_root_permissions(kind)
  root_permissions_ensured = true
  remuda._butler_permission_report = nil
  if not butler_session_cwd then remuda._butler_permission_report = { kind = kind }; return end
  local report
  if kind == "claude" then
    local rules, dropped = permissions.rules({ role = "root" }, contributions("butler.permission"))
    report = permissions.ensure(butler_session_cwd .. "/.claude/settings.local.json", rules, butler_fs)
    for _, item in ipairs(dropped) do
      _butler_session_trace("permissions_dropped", one_line(item.id) .. " " .. one_line(item.rule))
    end
    if report.error then _butler_session_trace("permissions_not_written", one_line(report.error) .. " " .. report.path) end
    for _, item in ipairs(report.withheld) do
      _butler_session_trace("permissions_withheld", item.rule .. " under " .. item.list .. " in " .. report.path)
    end
    if #report.added > 0 then
      _butler_session_trace("permissions_added", "added " .. #report.added .. " rule to " .. report.path
        .. ": " .. table.concat(report.added, ", ") .. " (file rewritten: private, mode 600)")
    end
  end
  remuda._butler_permission_report = { kind = kind, report = report, settings_path = settings_path }
end
-- True when the last permission step for this kind finished with nothing
-- refused: the compaction schedule is armed only then.
local function root_permissions_settled(kind)
  local state = remuda._butler_permission_report
  if not state or state.kind ~= kind then return false end
  local report = state.report
  return report == nil or (not report.error and #report.withheld == 0)
end
local function arm_compaction_schedule(kind)
  if root_permissions_settled(kind) then remuda._butler_register_compaction_schedule(); return end
  _butler_session_trace("compaction_schedule_unarmed", "root permission step did not settle for " .. tostring(kind))
end
-- The root AGENTS.md carries Butler's text in a marked block; text outside the
-- markers is the user's and stays. A trace line names a problem once per file.
local guidance_traced = {}
-- AGENTS.md may hold the user's text: it is written atomically or not at all
-- (an old core without remuda.fs.write_atomic leaves it as it is).
local guidance_fs = setmetatable({
  write = function(path, text)
    if not (remuda.fs and type(remuda.fs.write_atomic) == "function") then
      return nil, "atomic writes are unavailable on this core"
    end
    return butler_fs.write(path, text)
  end,
}, { __index = butler_fs })
-- User guidance layers (#535): read fresh each time a session starts or is
-- about to compact, never on a reconcile tick. The last load per agent is
-- kept for `doctor` and traced, so a restart shows the same layers and versions.
local guidance_layers = remuda._butler_guidance_layers
remuda._butler_guidance_reports = remuda._butler_guidance_reports or {}
-- Reads at most one byte past the layer cap. nil, "unreadable" when the file
-- exists but cannot be opened; nil alone when it is absent.
-- ponytail: io.open blocks on a named FIFO, as in commands.lua; the guidance
-- directory is the user's own config, like topics.lua.
local function read_layer(path)
  local file, _, code = io.open(path, "rb")
  if not file then return nil, code ~= 2 and "unreadable" or nil end
  local ok, text = pcall(file.read, file, guidance_layers.LAYER_MAX + 1)
  file:close()
  if not ok then return nil, "unreadable" end
  return text or ""
end
-- The guidance-layers block for an agent whose framework text is `framework`.
function remuda._butler_guidance_block(name, framework)
  local approval = remuda.butler and remuda.butler.guard_approval
  local layers = guidance_layers.sanitize(guidance_layers.load({
    framework = framework,
    dir = guidance_layers.dir(os.getenv, paths.default_config_home()),
    read = read_layer,
    hash = approval and approval.sha256 or function() error("sha256 unavailable") end,
    -- #741: nil on a core without the cluster file store (reported as not available).
    cluster = guidance_layers.cluster_from_vfs(remuda.vfs),
  }))
  local summary = guidance_layers.summary(layers)
  remuda._butler_guidance_reports[name] = { summary = summary, layers = layers, at = os.time() }
  _butler_session_trace("guidance_layers", one_line(tostring(name) .. " " .. summary))
  local home_ok, home = pcall(system.home)
  return { id = guidance_layers.BLOCK_ID, body = guidance_layers.render(layers, home_ok and home or nil),
    max = guidance_layers.BLOCK_MAX }
end
-- Agent-neutral memory (#535 phase 3): one Butler-owned directory per Butler
-- name, created with a seed MEMORY.md on first use. nil when it cannot be made.
local memory_store = remuda._butler_memory_store
function remuda._butler_memory_dir(name)
  local dir = memory_store.dir(memory_store.root(os.getenv, data_home), name)
  if not dir then return nil end
  if not pcall(system.mkdir_p, dir) then return nil end
  local index = dir .. "/" .. memory_store.INDEX
  local present, why = read_layer(index)
  if present == nil and why == nil then
    local wrote = pcall(butler_fs.write, index, memory_store.INDEX_SEED)
    if not wrote then return nil end
  end
  -- The real path: Codex's sandbox and Claude's allow rules match resolved paths.
  local resolved_ok, resolved = pcall(realpath, dir)
  return resolved_ok and type(resolved) == "string" and resolved or dir
end
-- Codex adapter: the store as an extra writable root, only where this core can
-- pass `-c` to Codex (otherwise a writable root would stop the launch).
function remuda._butler_codex_memory_writable(writable, dir)
  if not dir or not (remuda._butler_codex_config_ok and remuda._butler_codex_config_ok()) then return writable end
  return memory_store.codex_writable(writable, dir)
end
-- The `memory` block for AGENTS.md, or nil.
function remuda._butler_memory_block(name)
  local dir = remuda._butler_memory_dir(name)
  return dir and memory_store.block(dir, name, read_layer) or nil
end
local GUIDANCE_EVENTS = { damaged = "guidance_markers_damaged", duplicated = "guidance_markers_damaged",
  symlink = "guidance_symlink_refused", ["mixed-eol"] = "guidance_mixed_eol", dropped = "guidance_block_dropped" }
-- The tick path rewrites the last loaded block; `reload` reads the layers again.
local root_layers_block, root_memory_block
local function write_root_guidance(root, body, reload)
  local path = root .. "/AGENTS.md"
  if reload or not root_layers_block then
    local ok, block = pcall(remuda._butler_guidance_block, "butler", body)
    if ok then root_layers_block = block
    else _butler_session_trace("guidance_layers_not_loaded", one_line(block)) end
    local memory_ok, memory_block = pcall(remuda._butler_memory_block, "butler")
    root_memory_block = memory_ok and memory_block or nil
  end
  local blocks = { { id = "butler", body = body } }
  if root_layers_block then blocks[#blocks + 1] = root_layers_block end
  if root_memory_block then blocks[#blocks + 1] = root_memory_block end
  local _, report, err = remuda._butler_guidance_blocks.sync(path, blocks, guidance_fs)
  for _, item in ipairs(err and { { outcome = "guidance_not_written" } } or report) do
    local event = err and item.outcome or GUIDANCE_EVENTS[item.outcome]
    if event and not guidance_traced[event .. path] then
      guidance_traced[event .. path] = true
      _butler_session_trace(event, one_line(err or path))
    end
  end
end
-- Before a compaction (#535): the agent reloads AGENTS.md afterwards, so read
-- the layers again. A member's file is refreshed only where Butler wrote the block.
function remuda._butler_refresh_guidance(agent)
  if type(agent) ~= "table" then return end
  if agent == bus.agents.butler then
    if butler_session_cwd then write_root_guidance(butler_session_cwd, BUTLER_GUIDANCE, true) end
  elseif agent.cwd then
    chooser.write_guidance_layers(agent.cwd,
      chooser.member_guidance_blocks(agent.alias or agent.session_name, agent.parent or "butler"), true)
  end
end
local RECONCILE_RETRY_INITIAL_MS, RECONCILE_RETRY_MAX_MS = 2000, 60000
local reconcile_retry = remuda._butler_reconcile_retry or {}
reconcile_retry.delay_ms = tonumber(reconcile_retry.delay_ms) or RECONCILE_RETRY_INITIAL_MS
reconcile_retry.retry_at_ms = tonumber(reconcile_retry.retry_at_ms) or 0
function reconcile_retry.note_failure()
  local delay = reconcile_retry.delay_ms
  reconcile_retry.retry_at_ms = remuda.clock() + delay
  reconcile_retry.delay_ms = math.min(delay * 2, RECONCILE_RETRY_MAX_MS)
end
function reconcile_retry.reset()
  reconcile_retry.delay_ms, reconcile_retry.retry_at_ms = RECONCILE_RETRY_INITIAL_MS, 0
end
function reconcile_retry.remaining_ms()
  return math.max(0, reconcile_retry.retry_at_ms - remuda.clock())
end
remuda._butler_reconcile_retry = reconcile_retry
-- An explicit root --agent is a strict singleton, and only for a fresh root.
-- A live/adopted root keeps its kind; an omitted flag keeps configured order.
local function root_start_order(fresh, requested)
  if fresh and type(requested) == "string" and requested ~= "" then
    return { requested }
  end
  return configured_agent_order()
end
remuda._butler_root_start_order = root_start_order
local function launch_butler()
  local requested_name = butler_name or remuda._butler_initial_name
  local stale_session = session_exists(requested_name)
  local adopting = remuda._butler_selected_agent and stale_session
  if butler_session_cwd then
    remuda.mkdir(butler_session_cwd)
    -- A start (not the tick that only adopts a live root) reads the layers again.
    write_root_guidance(butler_session_cwd, BUTLER_GUIDANCE, not adopting and not remuda._butler_launching)
  end
  if adopting then
    butler_name = requested_name
    remuda._butler_name = butler_name
    -- Adopted without a chooser run: keep the bound id only if the token record and the live row agree with it.
    local root = bus.agents.butler
    local record = root.token and bus.tokens[root.token]
    if root.instance_id and not (caller_principal.bound(root) and type(record) == "table" and record.instance_binding == 1
        and record.instance_id == root.instance_id and chooser.instance_live(requested_name, root.instance_id)) then
      root.instance_id, root.instance_binding = nil, nil
      if type(record) == "table" then record.instance_id, record.instance_binding = nil, nil end
    end
    if not root_permissions_ensured then
      pcall(ensure_root_permissions, remuda._butler_selected_agent)
      arm_compaction_schedule(remuda._butler_selected_agent)
    end
    return
  end
  if remuda._butler_launching then return "launching Butler" end
  remuda._butler_selected_agent = nil
  remuda._butler_launching = true
  remuda._butler_start_pending = true
  if stale_session then pcall(remuda.close, requested_name) end
  local order = root_start_order(existing_butler == nil,
    launch_options and launch_options.agent)
  local telemetry_by_kind = {}
  local choose_opts = {
    name = requested_name, cwd = butler_session_cwd, argv = remuda._butler_argv,
    skip_probe = remuda._butler_argv ~= nil,
    spec = function(candidate_kind)
      pcall(ensure_root_permissions, candidate_kind)
      remuda._butler_ensure_coordination(butler_session_cwd, candidate_kind, "root")
      local memory_dir = remuda._butler_memory_dir("butler")
      local telemetry = setup_telemetry(candidate_kind, { name = requested_name, status_path = status_path,
        memory_dir = memory_dir })
      telemetry_by_kind[candidate_kind] = telemetry
      rotate_root_capability()
      return { name = requested_name, token = butler_token, mcp_config_path = mcp_config_path,
        settings_path = telemetry.settings_path, telemetry = telemetry, system_prompt = SYSTEM_PROMPT,
        writable = candidate_kind == "codex" and remuda._butler_codex_memory_writable(nil, memory_dir) or nil }
    end,
    env = function(candidate_kind)
      return { REMUDA_BUTLER_SESSION_NAME = requested_name, REMUDA_BUTLER_AGENT_ID = root_identity.id,
        REMUDA_BUTLER_AGENT_ALIAS = "butler", REMUDA_BUTLER_LEADER_ID = "",
        REMUDA_BUTLER_AGENT_KIND = candidate_kind, CLAUDE_CODE_FORCE_SESSION_PERSISTENCE = "1",
        REMUDA_BUTLER_MEMORY_DIR = remuda._butler_memory_dir("butler") or "" }
    end,
  }
  local function finish(selected, kind, attempts, instance_id)
  butler_attempts = attempts
  remuda._butler_attempts = attempts
  bus.agents.butler.launch_attempts = attempts
  if selected and instance_id and not chooser.instance_live(selected, instance_id) then
    for _, a in ipairs(attempts or {}) do
      if a.session == selected then a.reason, a.detail = "exited", "session exited before Butler registered it" end
    end
    selected = nil
  end
  if not selected then
    local message = table.concat(launch_failure_lines(attempts), "\n")
    remuda._butler_start_error = message
    remuda._butler_start_pending = false
    remuda._butler_revoke_root_capability() -- no live launch owns the last attempt's capability
    reconcile_retry.note_failure()
    _butler_session_trace("reconcile_error", message)
    return nil
  end
  butler_name, butler_kind = selected, kind
  remuda._butler_name, remuda._butler_selected_agent = selected, kind
  bus.agents.butler.kind, bus.agents.butler.telemetry = kind, telemetry_by_kind[kind]
  local root = bus.agents.butler
  root.instance_id, root.instance_binding = instance_id, instance_id and 1 or nil -- from the remuda.new return only
  if root.token and bus.tokens[root.token] then
    bus.tokens[root.token].instance_id, bus.tokens[root.token].instance_binding = root.instance_id, root.instance_binding
  end
  local root_record = bus.identities.butler or root_identity
  root_record.kind = kind
  bus.identities.butler, bus.identity_ids[root_record.id] = root_record, root_record
  identity_record(root_record)
  arm_compaction_schedule(kind)
  remuda._butler_start_error = nil
  remuda._butler_start_pending = false
  reconcile_retry.reset()
  if type(remuda._butler_sync_team) == "function" then pcall(remuda._butler_sync_team, true) end
  return selected
  end
  local attempts = choose(order, choose_opts, function(selected, kind, attempts, instance_id)
    remuda._butler_launching = nil
    local ok, err = pcall(finish, selected, kind, attempts, instance_id)
    if not ok then
      remuda._butler_start_error = tostring(err)
      reconcile_retry.note_failure()
      _butler_session_trace("reconcile_error", tostring(err))
    end
  end)
  butler_attempts, remuda._butler_attempts = attempts, attempts
  bus.agents.butler.launch_attempts = attempts
  return remuda._butler_start_error or "launching Butler"
end

-- The compaction restore record, tick and execute live in compaction_run.lua.
remuda._butler_compaction_run_config = { mail_root = mail_root, _butler_trace = _butler_trace,
  registered_agent_kind = registered_agent_kind, registered_agent_working = registered_agent_working,
  compaction_config = compaction_config, compaction_mail_defers = compaction_mail_defers,
  compaction_mail_alert = compaction_mail_alert, bottom_screen_lines = bottom_screen_lines,
  unknown_dialog_signature = unknown_dialog_signature, read_claude_settings = read_claude_settings,
  statusline_model_matches = statusline_model_matches, clear_legacy_restore_state = clear_legacy_restore_state,
}
remuda.exec("butler/compaction_run")

-- The tick is declared in init.lua; schedule_cli.lua (loaded before commands.lua)
-- uses the same seams. notice.lua owns the tick and the send seam, so the
-- sender of a schedule's mail is not reachable from this table.
remuda._butler_schedule_env = {
  path = mail_root and mail_root .. "/schedules.json",
  trace = _butler_trace,
  resolve = resolve,
  resolve_id = function(alias) local agent = bus.agents[alias]; return agent and agent.id end,
  recipient_ended = function(entry)
    local alias, id = entry.target, entry.recipient_id
    if bus.codex_update_relaunches[alias]
        or (remuda._butler_relaunching and remuda._butler_relaunching[alias]) then return false end
    local live = bus.agents[alias]
    if live and (not id or live.id == id) then return false end
    local record = id and bus.identity_ids[id] or bus.identities[alias]
    if not record or record.alias ~= alias or (id and record.id ~= id)
        or record.state ~= "ended" or record.ended_at_estimate then return false end
    -- Legacy alias-only reminders can be matched only to a known exit
    -- that happened after this reminder was registered.
    return id ~= nil or (entry.created_at and record.ended_at and record.ended_at >= entry.created_at)
  end,
  unread = function(alias, message_id) return mail.is_unread(mail_id(alias, false), message_id) end,
}

-- remuda._butler_session_trace_path lets a test redirect this to a throwaway
-- tempfile, same idiom as remuda._butler_compaction_trace_path above; nil in
-- production falls back to the real default, matching the token/config path
-- convention already used by default_config_home() above.
function _butler_session_trace(event, detail)
  pcall(function()
    local path = remuda._butler_session_trace_path
      or (os.getenv("XDG_CONFIG_HOME") or (system.home() .. "/.config"))
        .. "/remuda/session-trace.log"
    local f = io.open(path, "a")
    if not f then
      system.mkdir_p(path:match("^(.*)/[^/]+$"))
      f = io.open(path, "a")
    end
    if not f then
      return
    end
    f:write(os.date("!%Y-%m-%dT%H:%M:%SZ") .. "\t" .. event .. "\t" .. (detail or "") .. "\n")
    f:close()
  end)
end

function remuda._butler_reconcile()
  local ok, result = pcall(launch_butler)
  remuda._butler_roster_save()
  if not ok then
    reconcile_retry.note_failure()
    _butler_session_trace("reconcile_error", tostring(result))
    return nil, result
  end
  -- Telemetry (the model) can change without a roster event, so the tick is the
  -- only place that refreshes structured team metadata on a schedule.
  if type(remuda._butler_sync_team) == "function" then pcall(remuda._butler_sync_team) end
  return result
end
-- Remember an explicit remuda.close call for older cores whose session_exited
-- event carries only the session name.
if not bus.close_wrapper_installed and type(remuda.close) == "function" then
  local close_session = remuda.close
  bus.close_wrapper_installed = true
  bus.close_requested = bus.close_requested or {}
  remuda.close = function(name, ...)
    local tracked = bus.agents[name] ~= nil
    if tracked then bus.close_requested[name] = true end
    local ok, a, b, c = pcall(close_session, name, ...)
    if not ok then
      if tracked then bus.close_requested[name] = nil end
      error(a, 0)
    end
    return a, b, c
  end
end
local function report_update_task_not_relaunched(record, reason)
  if not record then return end
  -- Known routes keep the durable Task and its saved ULID; a control failure
  -- must not be reported as an undelivered task or a reason to resend a body.
  if type(record.saved_task_id) == "string" and record.saved_task_id ~= "" then
    pcall(remuda._butler_send, "butler", record.parent or "butler",
      "startup control failed for " .. tostring(record.name) .. "; task saved "
        .. record.saved_task_id .. "; read the existing inbox. Do not resend the body.")
    return
  end
  if not record.task or record.task == "" then
    if record.task_supplied == true then
      -- The routed task was supplied but never became durable mail; keep the
      -- brief and never suggest resending a stored body.
      pcall(remuda._butler_send, "butler", record.parent or "butler",
        "startup control failed for " .. tostring(record.name)
          .. "; the task was not saved and its brief is retained.")
    end
    return -- no task was ever supplied; nothing to resend
  end
  -- The launch reports a lost first task itself; one mail per lost task.
  local delivery = bus.first_task_delivery and bus.first_task_delivery[record.name]
  if delivery then
    if delivery.state ~= "waiting" then return end
    delivery.state = "failed"
    bus.pending_tasks[record.name] = nil
  end
  pcall(remuda._butler_send, "butler", record.parent or "butler",
    "Task for " .. record.name .. " was not delivered because its Codex update ended without a safe relaunch ("
      .. tostring(reason or "update aborted") .. "). To resend it when the pane is ready, run this in a POSIX shell: remuda butler send "
      .. record.name .. " TASK")
end
local function stale_session_exit(name, instance_id)
  if type(instance_id) ~= "string" or instance_id == "" then return false end
  -- A bound member compares with its stored id and needs no ls; unbound members (and older cores) use the live row.
  for _, agent in pairs(bus.agents) do
    if type(agent) == "table" and (agent.session_name == name or (agent.alias == "butler" and name == butler_name))
        and type(agent.instance_id) == "string" and agent.instance_id ~= "" then
      return agent.instance_id ~= instance_id
    end
  end
  local ok, sessions = pcall(remuda.ls)
  if not ok or type(sessions) ~= "table" then return false end
  for _, session in ipairs(sessions) do
    if session.name == name and session.alive
        and type(session.instance_id) == "string" then
      return session.instance_id ~= instance_id
    end
  end
  return false
end

function remuda._butler_session_exited(name, info)
  local instance_id = type(info) == "table" and info.instance_id or nil
  if stale_session_exit(name, instance_id) then
    _butler_session_trace("stale_session_exit", name .. " instance=" .. instance_id)
    return
  end
  _butler_session_trace("session_exited", name)
  local parked = roster.park(name, instance_id, remuda._butler_session_recovery.snapshot())
  local update_restart = not parked and bus.codex_update_relaunches[name]
  local explicitly_closed = bus.close_requested and bus.close_requested[name]
  local reason = type(info) == "table" and info.reason or nil
  local exit_code = type(info) == "table" and tonumber(info.exit_code) or nil
  local saw_success = update_restart and (update_restart.update_complete_seen
    or codex_update_complete(update_restart.last_screen))
  local exited_successfully = update_restart and update_restart.update_pressed
    and reason == "exited" and exit_code == 0
  local closed_by_person = explicitly_closed or reason == "closed"
  if update_restart and not update_restart.expected_close
      and (closed_by_person or not saw_success and not exited_successfully) then
    -- Older cores carry only the name; newer cores report reason and exit code.
    -- A human close always wins, while successful exits can use either signal.
    update_restart.cancelled = true
    bus.codex_update_relaunches[name] = nil
    if bus.codex_update_state.waiting then bus.codex_update_state.waiting[name] = nil end
    if bus.codex_update_state.owner == name then
      bus.codex_update_state.claimed, bus.codex_update_state.owner = false, nil
      bus.codex_update_state.done, bus.codex_update_state.done_version = false, nil
      bus.codex_update_state.aborted_version = update_restart.version
      bus.codex_update_state.waiting, bus.codex_update_state.restart_waiting = {}, {}
    end
    _butler_session_trace("codex_update_exit_unconfirmed", name)
    report_update_task_not_relaunched(update_restart, closed_by_person and "closed by a person" or "update did not report success")
    update_restart = nil
  end
  if update_restart then
    update_restart.relaunched = true
    bus.codex_update_relaunches[name] = nil
    local update_state = bus.codex_update_state
    update_state.done, update_state.claimed = true, false
    update_state.done_version = update_restart.version
    update_state.owner = nil
    update_state.restart_waiting = update_state.restart_waiting or {}
    for member in pairs(update_state.waiting or {}) do update_state.restart_waiting[member] = true end
    update_state.waiting = {}
  end
  -- #29: the mail stays in the inbox; only the pending pane notice goes.
  bus.unread_seeded[name] = "exited"
  -- An accepted exit ends the incarnation that may have reported --done (remuda#606).
  if remuda._butler_done then remuda._butler_done[name] = nil end
  bus.notices[name], bus.notice_screens[name], bus.pending_tasks[name] = nil, nil, nil
  bus.notice_recoveries[name], bus.task_retry_screens[name], bus.human_activity_screens[name] = nil, nil, nil
  local exited = bus.agents[name]
  if exited and exited.cwd and bus.trusted_launch_dirs then
    bus.trusted_launch_dirs[exited.cwd] = nil
  end
  if exited and name ~= "butler" and exited.token then bus.tokens[exited.token] = nil end
  if exited and type(exited.capability_rebound) == "string" then bus.tokens[exited.capability_rebound] = nil end
  -- ponytail: reached by exits of the bound instance or without an instance id (older core); an exit of another
  -- instance was dropped as stale above. A late exit of a replaced root while a launch is pending is skipped
  -- (that launch rotates anyway); one arriving after finish would revoke the new launch.
  if name == "butler" and not remuda._butler_launching then remuda._butler_revoke_root_capability() end
  if parked then
    bus.agents[name] = nil
    if bus.close_requested then bus.close_requested[name] = nil end
    remuda._butler_roster_save()
    return
  end
  if exited and name ~= "butler" then
    local ended = bus.identity_ids[exited.id] or exited
    ended.alias, ended.kind = exited.alias or name, exited.kind
    ended.leader_id = exited.parent and bus.agents[exited.parent] and bus.agents[exited.parent].id or ""
    local was_closed = bus.close_requested and bus.close_requested[name]
    if bus.close_requested then bus.close_requested[name] = nil end
    ended.state, ended.reason = "ended", was_closed and "closed" or "exited"
    ended.ended_at = os.date("!%Y-%m-%dT%H:%M:%SZ")
    ended.ended_at_estimate = nil
    identity_record(ended)
    bus.identity_ids[exited.id], bus.identities[exited.alias or name] = ended, ended
    bus.agents[name] = nil
    if exited.parent and bus.agents[exited.parent] then
      local children = bus.agents[exited.parent].children
      for i = #children, 1, -1 do if children[i] == name then table.remove(children, i) end end
    end
    -- A lead that is about to relaunch under the same name keeps its members.
    if not update_restart then remuda._butler_adopt_members(name, exited) end
  end
  remuda._butler_roster_save()
  if name == butler_name then
    _butler_session_trace("relaunching", name)
    remuda._butler_reconcile()
  end
  if update_restart then
    remuda._butler_relaunching = remuda._butler_relaunching or {}
    remuda._butler_relaunching[name] = os.time()
    _butler_session_trace("codex_updated_relaunch", name)
    -- The brief and saved Task id travel with the launch context, not a
    -- post-call mutation that races the asynchronous chooser.
    local relaunch_context = {
      original_task = update_restart.original_task,
      saved_task_id = update_restart.saved_task_id,
      task_supplied = update_restart.task_supplied,
    }
    local ok, err = pcall(launch_agent, update_restart.kind, update_restart.name,
      update_restart.cwd, update_restart.model, update_restart.parent, update_restart.task,
      update_restart.identity, nil, update_restart.profile, relaunch_context)
    if not ok then
      _butler_session_trace("codex_updated_relaunch_failed", name .. ": " .. tostring(err))
      remuda._butler_relaunching[name] = nil
      pcall(remuda._butler_send, "butler", update_restart.parent or "butler",
        "Codex update completed but " .. name .. " could not be relaunched: " .. tostring(err))
    end
  end
end

function remuda._butler_bootstrap()
  if #(remuda._butler_adopted_on_start or {}) > 0 then
    _butler_session_trace("roster_adopted", table.concat(remuda._butler_adopted_on_start, " "))
    remuda._butler_adopted_on_start = {}
  end
  return remuda._butler_reconcile()
end
-- Pre-lifecycle cores load this file directly; lifecycle cores call bootstrap
-- from init.lua only after the command and contribution registries are live.
if remuda._butler_test_mode ~= "lifecycle" and not remuda._butler_state then
  remuda._butler_bootstrap()
end

function remuda._butler_compaction_submit()
  if not butler_name then return false end
  local agent = bus.agents[butler_name] or {}
  local captured, screen = pcall(remuda.capture, butler_name)
  local parsed, decision, text = false, nil, nil
  if captured then
    parsed, decision, text = pcall(remuda._butler_prompt_is_empty, agent.kind or "", screen)
  end
  if not captured or not parsed or not remuda._butler_compaction_submit_matches(decision, text) then
    _butler_trace("submit_skipped", "decision=" .. tostring(decision))
    return false
  end
  local sent, err = pcall(remuda.send, butler_name, "")
  if not sent then
    _butler_trace("submit_error", tostring(err))
    return false
  end
  return true
end
