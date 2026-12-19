-- CLI verbs: the usage text, every `butler.command` verb, _butler_command_run
-- and the `remuda butler` argv parser. main.lua passes its locals in (the
-- mail.lua pattern).
local config = assert(remuda._butler_commands_config)
local current_agent = assert(config.current_agent)
local cli_parser = assert(remuda.cli and remuda.cli.parse,
  "Butler CLI requires remuda.cli.parse (Remuda core #465 or later); upgrade Remuda")
local OPERATOR = assert(config.OPERATOR)
local contributions = assert(config.contributions)
local registry_list = assert(config.registry_list)
local statusline = assert(config.statusline)
local resolve_principal = assert(config.resolve_principal)
local resolve = assert(config.resolve)
local mail = assert(config.mail)
local typed_lines_cli = assert(remuda.butler and remuda.butler.typed_lines_cli,
  "load butler/typed_lines_cli before butler/commands")
local approve_text = assert(remuda.butler and remuda.butler.approve_text,
  "load butler/approve_text before butler/commands")
local schedule_cli = assert(remuda.butler and remuda.butler.schedule_cli,
  "load butler/schedule_cli before butler/commands")
local USAGE_NOTES = [[
Agent sessions receive REMUDA_BUTLER_AGENT_ID and REMUDA_BUTLER_LEADER_ID.
In an agent session, use `inbox`, `send <to> "..."`, and `send-to-leader ...`;
the identity comes from the daemon's registered caller session. For a long message, use
`cat <<'EOF' | remuda butler send MEMBER -` or `--file "$PWD/path"`; `reply` accepts
the same forms. Bodies are limited to 64 KiB. An outside caller uses the audited
transitional operator policy: `send` is from "operator" and `inbox` needs a name.
Unknown callers and older cores without caller fields refuse member actions;
run from a registered Butler session or upgrade core. Environment variables never
select CLI identity. Caller attribution is advisory, not an isolation boundary.
`reply` answers a message's original sender, even when it was forwarded to you;
`forward` re-delivers a message you received, keeping its sender, with a note.
`reply <message-id> --attach PATH` posts a file into that Matrix message's thread.
`remuda butler sessions` adds ACTIVITY: `🏃 working`, `😴 idle`, `🙋 needs you`,
or `other` when no reliable state is available. The word stays after the
emoji so a terminal without emoji support still shows a usable state, and the
cell is padded to the same display width so TASK stays aligned. Claude
uses fresh lifecycle hooks and its prompt screen; Codex uses its visible
working/ready/modal screen. TASK shows a short title from a fresh OSC 7501
report for the member's exact live instance; it is local display text, not an
instruction, identity or authority, and it is omitted when the report is
stale, unbound or in a non-working state.
This is an advisory snapshot, not a close-safety guarantee. `close` still checks
its own idle and unread-mail rules.
]]
-- Help groups the installed `butler.command` entries into sections, each in
-- contribution order, so it names only the verbs that are installed. An entry's
-- own `group` (a section id) wins over this table; an entry in no section is
-- listed under "Other commands". A section's `summary` replaces its verbs' full
-- usage with a pointer to the verb's own help (matrix has its own grouped list).
local USAGE_SECTIONS = {
  { id = "root", title = "Root startup", always = true,
    summary = "  remuda butler [--agent KIND] [--headless]\n"
      .. "  --agent KIND  fixed agent kind for a fresh root"
      .. " (example: remuda butler --agent codex)\n"
      .. "  --headless    start without entering the Remuda TUI\n"
      .. "  An existing root keeps its kind." },
  { id = "mail", title = "Mail", verbs = { "send", "mail-status", "send-to-leader", "send-to-user", "inbox", "inbox-ready", "reply", "task-handoff", "new-topic", "forward" } },
  { id = "tasks", title = "Tasks", verbs = { "task" } },
  { id = "sessions", title = "Sessions and teams",
    verbs = { "sessions", "agents", "launch", "topic", "team", "close", "compact" } },
  { id = "approvals", title = "Approvals", verbs = { "approvals", "approve", "deny", "request-text-approval", "approve-text" } },
  { id = "matrix", title = "Matrix", verbs = { "matrix" },
    summary = "  remuda butler matrix [--json] [--room ROOM] <verb> [ARGS]\n"
      .. "  remuda butler matrix setup [OPTIONS]\n"
      .. "  Run `remuda butler matrix --help` for its verbs: read, threads, write, rooms and setup." },
  { id = "schedule", title = "Schedule", verbs = { "schedule" } },
  { id = "health", title = "Health and accounts", verbs = { "doctor", "status", "quota" } },
  { id = "native", title = "Native delivery", verbs = { "native" } },
  { id = "switches", title = "Switches and input",
    verbs = { "shell-lines", "status-commands", "guard", "input-queue" } },
}
local function butler_usage()
  local section_of, by_id, order = {}, {}, {}
  for _, section in ipairs(USAGE_SECTIONS) do
    by_id[section.id] = { section = section, lines = {} }
    order[#order + 1] = by_id[section.id]
    for _, verb in ipairs(section.verbs or {}) do section_of[verb] = section.id end
  end
  local other = { section = { title = "Other commands" }, lines = {} }
  for _, item in ipairs(contributions("butler.command")) do
    local entry = item.entry
    local bucket = by_id[entry.group or section_of[entry.verb]]
    if not bucket then
      -- A group id that names no section is a registry bug; help still lists
      -- the verb (under "Other commands") but the typo is logged, not hidden.
      if entry.group ~= nil then
        local text = "butler: command '" .. tostring(entry.verb) .. "' names unknown help group '"
          .. tostring(entry.group) .. "'; listing it under Other commands"
        if type(remuda.log) == "function" then pcall(remuda.log, "warn", text)
        else pcall(io.stderr.write, io.stderr, text .. "\n") end
      end
      bucket = other
    end
    if not bucket.section.summary then
      local usage = entry.usage
      if type(usage) == "function" then usage = usage() end
      bucket.lines[#bucket.lines + 1] = usage
    end
    bucket.used = true
  end
  order[#order + 1] = other
  local blocks = {}
  for _, bucket in ipairs(order) do
    if bucket.used or bucket.section.always then
      local body = bucket.section.summary or table.concat(bucket.lines, "\n")
      blocks[#blocks + 1] = bucket.section.title .. ":\n" .. body
    end
  end
  return "remuda butler — coordination for managed agents\n"
    .. "Run `remuda butler <verb> --help` for one command's arguments and options.\n\n"
    .. table.concat(blocks, "\n\n") .. "\n\nNotes:\n" .. USAGE_NOTES
end
local HELP_CLI_SPEC = {
  name = "remuda butler",
  verbs = {
    usage = {
      about = "Show the installed Butler command list and usage notes",
      next = "remuda butler help",
    },
  },
}
local function help_cli(args)
  local argv = { "usage" }
  for index, word in ipairs(args) do if index > 1 then argv[#argv + 1] = word end end
  local report = cli_parser(HELP_CLI_SPEC, argv)
  if report.kind == "help" then
    return report.text:gsub("remuda butler usage", "remuda butler help")
  end
  if not report.ok then
    if type(remuda.fail) == "function" then return remuda.fail(report.text, report.code) end
    error(report.text, 0)
  end
  return butler_usage()
end

local MAX_MESSAGE_BYTES = 64 * 1024
local function checked_message_body(body)
  if type(body) ~= "string" or #body == 0 then error("message body must not be empty", 0) end
  if #body > MAX_MESSAGE_BYTES then error("message body exceeds the 64 KiB limit", 0) end
  return body
end
local function stdin_message(caller)
  local body = caller and caller.stdin
  if type(body) ~= "string" then
    error("no message body received on stdin; use `--file PATH` or a Remuda core with caller stdin support", 0)
  end
  return checked_message_body(body)
end
local function allowed_message_file(path, reader, recheck)
  if type(path) ~= "string" or path == "" then error("--file needs a path", 0) end
  local absolute = path:sub(1, 1) == "/" or path:sub(1, 1) == "\\"
    or path:match("^%a:[/\\]") ~= nil
  if not absolute then error('message file path must be absolute; use `--file "$PWD/path"`', 0) end
  -- ponytail: io.open blocks on a named FIFO outside /dev and /proc and would
  -- hang the daemon; upgrade to a core non-blocking fs read word when it exists.
  if path:match("^/dev/") or path:match("^/proc/") then
    error("--file must be a regular file; for a pipe, use - and redirect stdin (Next: remuda butler send NAME - < FILE)", 0)
  end
  local allowed, refusal = (reader or remuda._butler_file_for_caller)(path, "--file ", true, recheck)
  if not allowed then error(refusal, 0) end
  return allowed
end
local function file_message(path)
  local allowed = allowed_message_file(path)
  local file, open_err = io.open(allowed, "rb")
  if not file then error("cannot read message file: " .. tostring(open_err), 0) end
  local body, read_err = file:read(MAX_MESSAGE_BYTES + 1)
  file:close()
  if read_err then error("cannot read message file: " .. tostring(read_err), 0) end
  return checked_message_body(body or "")
end
-- These local routes produce a single reply after their file is available.
-- The older Core path remains available for existing installations.
local function with_message_file(path, deliver)
  if not (remuda.fs and remuda.fs.read_regular_async and remuda.every and remuda.pending) then
    return deliver(file_message(path))
  end
  local reader = remuda._butler_capture_file_reader()
  local allowed = allowed_message_file(path, reader)
  local ticket, err = remuda.fs.read_regular_async(allowed, MAX_MESSAGE_BYTES)
  if not ticket then error("cannot read message file: " .. tostring(err), 0) end
  local timer
  local response = remuda.pending({ timeout = 2, on_cancel = function()
    if timer then timer:cancel() end
  end })
  local generation = remuda._butler_command_run
  local started = remuda.clock()
  timer = remuda.every(0.025, function()
    local done, text, why = ticket:poll()
    if not done and remuda.clock() - started < 1500 then return end
    timer:cancel()
    if not done or why then
      return response:resolve(1, "", "cannot read message file: " .. (why or "read timed out"))
    end
    local ok, result = pcall(function()
      if remuda._butler_command_run ~= generation then error("Butler reloaded before the message was sent", 0) end
      if allowed_message_file(path, reader, true) ~= allowed then error("message file path changed", 0) end
      return deliver(checked_message_body(text))
    end)
    if not ok then return response:resolve(1, "", tostring(result)) end
    response:resolve(0, type(result) == "string" and result .. "\n" or "", "")
  end)
  return response
end

local function cli_result(callback)
  local ok, result = pcall(callback)
  if ok then return result end
  local message = tostring(result)
  if type(remuda.fail) == "function" then return remuda.fail(message, 1) end
  error(message, 0)
end

-- Each verb is a `butler.command` entry (hook-design §4.1); `run` returns nil
-- when its arguments do not fit, and the caller gets the usage text.
local command_entries = {}
local function command(order, verb, usage, run)
  local entry = { id = verb, order = order, verb = verb, usage = usage, run = run }
  command_entries[verb] = entry
  if not remuda.contribute then remuda._butler_contribute("butler.command", verb, entry) end
end
-- Zero-argument verbs: the declared spec decides whether argv fits. Help, extras and
-- unknown words all decline (nil), so the caller prints the global usage exactly as before.
local ZERO_ARG_CLI_SPEC = {
  name = "remuda butler",
  verbs = {
    doctor = { about = "Check the Butler installation. Example: remuda butler doctor", next = "remuda butler doctor" },
    sessions = { about = "List Butler sessions. Example: remuda butler sessions", next = "remuda butler doctor" },
    status = { about = "Report whether the Butler is up. Example: remuda butler status", next = "remuda butler doctor" },
  },
}
local function fits_spec(spec, args)
  -- clap treats a bare `--` as the end-of-options separator; today it is just an unexpected word.
  for _, word in ipairs(args) do if word == "--" then return false end end
  local report = cli_parser(spec, args)
  return report.ok and report.kind ~= "help", report
end
command(5, "doctor", "  remuda butler doctor", function(args)
  local fits, report = fits_spec(ZERO_ARG_CLI_SPEC, args)
  if report and report.kind == "help" then return report.text end
  if fits then
    local doctor = remuda._butler_doctor
    local lines = doctor.render(doctor.probe())
    local state = remuda._butler_permission_report or {}
    for _, line in ipairs(doctor.permission_lines(state.report, state.kind, state)) do
      lines[#lines + 1] = line
    end
    for _, line in ipairs(doctor.coordination_lines(remuda._butler_root_coordination_report)) do
      lines[#lines + 1] = line
    end
    return table.concat(lines, "\n")
  end
end)
for offset, verb in ipairs({ "diagnostics", "diagnostics-list" }) do
  command(5 + offset / 10, verb, "  remuda butler " .. verb
    .. (verb == "diagnostics" and " [--page N]" or " [--json]")
    .. " [--subsystem mail|matrix|notice|control] [--severity info|warn|error]", function(args)
    local result, why = remuda._butler_diagnostics.command(args)
    if result then return result end
    return remuda.fail(why, 2)
  end)
end
local NATIVE_CLI_SPEC = {
  name = "remuda butler native",
  verbs = {
    ["adopt-codex"] = {
      about = "Adopt an existing Codex TUI by the local socket and thread UUID from its fresh /status. Requires `codex.enabled: true` in native.json. Example: remuda butler native adopt-codex m1 --socket unix:///private/tmp/codex.sock --thread 0123...cdef",
      options = {
        { long = "socket", value = "PATH", required = true, help = "Local Codex app-server socket from /status" },
        { long = "thread", value = "UUID", required = true, help = "Canonical lowercase thread UUID from /status" },
      },
      args = { { name = "ALIAS", help = "Live Codex session on this node" } },
      next = "remuda butler native adopt-codex --help",
    },
    ["adopt-opencode"] = {
      about = "Adopt an explicit already-running OpenCode server. The password is read from stdin (redirect a 0600 file), never argv. Requires `opencode.enabled: true` in native.json. Example: remuda butler native adopt-opencode m1 --endpoint http://127.0.0.1:4096 --conversation ses_... --password-stdin",
      options = {
        { long = "endpoint", value = "URL", required = true, help = "Exact http://127.0.0.1:PORT of the running server" },
        { long = "conversation", value = "SES_ID", required = true, help = "Exact session id to adopt" },
        { long = "password-stdin", help = "Read the OpenCode password from stdin" },
      },
      args = { { name = "ALIAS", help = "Live OpenCode session on this node" } },
      next = "remuda butler native adopt-opencode --help",
    },
  },
}
local NATIVE_HELP = "Usage: remuda butler native adopt-codex ALIAS --socket PATH --thread UUID\n"
  .. "       remuda butler native adopt-opencode ALIAS --endpoint URL --conversation SES_ID --password-stdin\n"
local function native_tail(args)
  local argv = {}
  for index = 2, #args do argv[#argv + 1] = args[index] end
  return argv
end
command(5.9, "native", "  remuda butler native adopt-codex ALIAS --socket PATH --thread UUID"
  .. " | adopt-opencode ALIAS --endpoint URL --conversation SES_ID --password-stdin", function(args, caller)
  -- Explicit owner action: an outside caller is the operator; an agent may
  -- ask the root Butler, never its own session.
  local identity = current_agent(caller)
  if identity ~= nil then
    local resolved, alias = pcall(resolve, identity)
    if not resolved or alias ~= "butler" then
      return remuda.fail("native adoption is an owner action; ask the root Butler\n"
        .. "Next: remuda butler native --help", 1)
    end
  end
  -- A bare help token has no sub-verb for NATIVE_CLI_SPEC to describe; answer
  -- it with the two documented forms instead of the sub-verb parser's refusal.
  local argv = native_tail(args)
  if #argv == 1 and (argv[1] == "--help" or argv[1] == "-h") then return NATIVE_HELP end
  local report = cli_parser(NATIVE_CLI_SPEC, argv)
  if report.kind == "help" then return report.text end
  if not report.ok then
    if type(remuda.fail) == "function" then return remuda.fail(report.text, report.code) end
    error(report.text, 0)
  end
  local values = report.values
  local parsed
  if report.verb == "adopt-codex" then
    parsed = { verb = "adopt-codex", session = values.ALIAS,
      socket = values.socket, thread = values.thread }
  else
    if values["password-stdin"] ~= true then
      return remuda.fail("adopt-opencode reads the password from stdin; add --password-stdin"
        .. " and redirect a 0600 file\nNext: remuda butler native adopt-opencode --help", 2)
    end
    parsed = { verb = "adopt-opencode", session = values.ALIAS,
      endpoint = values.endpoint, conversation = values.conversation }
  end
  local cli = remuda.butler and remuda.butler.native_cli
  local adopt = remuda._butler_native_adopt
  if not cli or not adopt then
    return remuda.fail("native adoption is unavailable on this build", 1)
  end
  local text, why = cli.run_parsed(parsed, adopt, { password = caller and caller.stdin })
  if text then return text end
  return remuda.fail(why, 1)
end)
local QUOTA_CLI_SPEC = {
  name = "remuda butler",
  verbs = {
    quota = {
      about = "Report how Claude and Codex are logged in, their subscription accounts and current usage limits. With --report, also post the report to this Butler's Matrix home room. Example: remuda butler quota --report",
      options = { { long = "report", help = "Also post the report to Matrix" } },
      next = "remuda butler doctor",
    },
  },
}
command(6, "quota", "  remuda butler quota [--report]", function(args, caller)
  local quota = remuda._butler_quota
  local fits, parsed = fits_spec(QUOTA_CLI_SPEC, args)
  if parsed and parsed.kind == "help" then return parsed.text end
  if type(quota) ~= "table" then
    local reason = remuda._butler_quota_error or "not loaded"
    reason = (tostring(reason):gsub("[^\032-\126]", "?")):sub(1, 200)
    return remuda.fail("quota is unavailable: " .. reason .. "\nNext: remuda butler doctor", 1)
  end
  if not fits then
    return remuda.fail(parsed and parsed.text or "Usage: remuda butler quota [--report]", 2)
  end
  -- Parsing is pure and happens before authorization or report collection.
  local report_flag = parsed and parsed.values.report == true
  if report_flag then
    local identity = current_agent(caller)
    if identity ~= nil then
      local resolved, alias = pcall(resolve, identity)
      if not resolved or alias ~= "butler" then
        return remuda.fail(quota.report_denied(), 1)
      end
    end
  end
  if type(remuda.pending) ~= "function" then
    return remuda.fail("remuda butler quota needs a Remuda core with deferred replies.\nNext: remuda upgrade", 1)
  end
  local reply = remuda.pending({ timeout = 30 })
  local collected, collect_error = pcall(quota.collect, function(report, err)
    if not report then
      return reply:resolve(1, "", "quota report failed: " .. quota.safe_text(err)
        .. "\nNext: remuda butler doctor\n")
    end
    if not report_flag then
      return reply:resolve(0, quota.terminal(report) .. "\n", "")
    end
    remuda.butler.matrix.send({ text = quota.render(report), plain = true }, function(result)
      if result.error then
        reply:resolve(1, quota.terminal(report, { failed = tostring(result.error) }) .. "\n", "")
      else
        reply:resolve(0, quota.terminal(report, { sent = true }) .. "\n", "")
      end
    end)
  end)
  if not collected then
    reply:resolve(1, "", "quota report failed: " .. quota.safe_text(collect_error)
      .. "\nNext: remuda butler doctor\n")
  end
  return reply
end)
local CLOSE_USAGE = "Usage: remuda butler close <name> [--force]\n"
  .. "Example: remuda butler close worker-1"
local CLOSE_CLI_USAGE = "Usage: remuda butler close <name> [--force]\n"
  .. "       remuda butler close --force <name>\nExample: remuda butler close worker-1"
local function close_usage_text(text)
  text = text:gsub("Usage: remuda butler close [^\n]*", "")
  local next_start = text:find("\nNext:", 1, true)
  if next_start then
    return text:sub(1, next_start - 1) .. "\n\n" .. CLOSE_CLI_USAGE .. text:sub(next_start)
  end
  return text .. "\n\n" .. CLOSE_CLI_USAGE .. "\nNext: remuda butler sessions"
end
local RELAUNCH_WINDOW = 120
local function session_exited(alias, agent)
  if type(remuda.ls) ~= "function" then return false end
  local ok, rows = pcall(remuda.ls)
  if not ok or type(rows) ~= "table" then return false end
  local dead = false
  for _, row in ipairs(rows) do
    if type(row) == "table" and (row.name == alias or row.name == agent.session_name) then
      -- A live row for the name is authoritative over any stale exited one.
      if row.alive ~= false then return false end
      dead = true
    end
  end
  return dead
end
local function close_member(name, leader, force, leaderless_ok)
  local ok, alias = pcall(resolve, name)
  if not ok then error("cannot close " .. tostring(name) .. ": unknown Butler member.\nNext: remuda butler sessions", 0) end
  local agents = remuda._butler_bus and remuda._butler_bus.agents or {}
  local agent = agents[alias]
  -- Members and their descendants only (remuda#606: a leader-of-leader closes a
  -- finished grandchild); the root (or a person) may also close leader-less rows
  -- (no parent, or a parent that is gone and not relaunching), from the CLI only:
  -- an MCP caller uses the existing capability path. The root row itself is
  -- never closable.
  local relaunching = remuda._butler_relaunching or {}
  local function gone(parent)
    return not agents[parent] and not (relaunching[parent] and os.time() - relaunching[parent] < RELAUNCH_WINDOW)
  end
  -- Strict descendant: walk the whole lineage; a caller match never skips the
  -- cycle check. Past the first hop each edge must be bound to the parent's
  -- durable id (parent_id), so a reused alias cannot inherit an old branch.
  local function descends_from(row)
    local seen, found, cur = { [alias] = true }, false, row
    while cur.parent ~= nil do
      local parent, up = cur.parent, agents[cur.parent]
      if seen[parent] then return false end -- cycle: refuse even when the caller was met
      seen[parent] = true
      -- A present parent_id must match the parent's durable id on every edge below the
      -- leader; only a direct edge with NO parent_id (legacy row) is trusted by alias.
      local legacy_direct = cur == row and parent == leader and cur.parent_id == nil
      if not found and not legacy_direct and (not up or cur.parent_id == nil or cur.parent_id ~= up.id) then return false end
      if parent == leader then found = true end
      if not up then break end
      cur = up
    end
    return found
  end
  -- Note: leader "butler" (the root, and an outside CLI caller the core maps to it)
  -- is an ancestor of every non-root row; deeper rows need an exited session (below).
  local root_row = alias == "butler" or alias == remuda._butler_name
  local leaderless = leaderless_ok and agent and (not agent.parent or gone(agent.parent))
  if not agent or root_row or alias == leader or not (descends_from(agent) or (leader == "butler" and leaderless)) then
    error("cannot close " .. tostring(alias) .. ": only your members and their descendants can be closed (you and your leaders are excluded).\nNext: remuda butler sessions", 0)
  end
  -- Exited sessions retain their final screen, which may look busy or contain
  -- an unsent draft. They cannot do more work, so those live-session gates do
  -- not apply and must not strand the roster row.
  local exited = session_exited(alias, agent)
  -- Lineage authority over a deeper descendant (not a direct member, not a leaderless
  -- row) reaches only exited sessions; --force does not widen it.
  if not exited and agent.parent ~= leader and not (leader == "butler" and leaderless) then
    error(alias .. " is a deeper descendant and still live; only exited descendants can be closed by lineage (use close on its direct leader).\nNext: remuda butler sessions", 0)
  end
  if not force and not exited then
    local unread_ok, unread = pcall(mail.unread, agent.id)
    if not unread_ok or type(unread) ~= "number" then
      error("cannot check unread Butler mail for " .. alias .. ".\nNext: inspect the member inbox and retry", 0)
    end
    if unread > 0 then
      error(alias .. " has unread Butler mail (" .. tostring(unread) .. " message(s)).\nNext: read the inbox, or use --force", 0)
    end
    local idle_ok, idle, reason = pcall(remuda.butler.is_idle, alias)
    if not idle_ok or idle ~= true then
      local detail = idle_ok and (": " .. tostring(reason or "state unknown")) or " (state check failed)"
      local status = idle_ok and reason == "busy" and " is busy" or " is not idle"
      error(alias .. status .. detail .. ".\nNext: wait for it to become idle, or use --force", 0)
    end
  end
  local closed, result = pcall(remuda.close, alias)
  if not closed then error("could not close " .. alias .. ": " .. tostring(result) .. ".\nNext: retry remuda butler close " .. alias, 0) end
  return "Closed " .. alias .. ".\nNext: remuda butler sessions"
end
remuda._butler_close_member = close_member

local function close_caller_leader(caller)
  local identity = current_agent(caller) -- same fail-closed resolver as every CLI member action
  return identity and resolve(identity) or "butler"
end

local CLOSE_CLI_SPEC = {
  name = "remuda butler",
  verbs = {
    close = {
      about = "Close a Butler member or descendant",
      options = { { long = "force", help = "Skip unread-mail and idle checks" } },
      args = { { name = "NAME", help = "Member name (direct members: idle with no unread mail; deeper descendants: exited only; --force skips the direct-member checks only)" } },
      next = "remuda butler sessions",
    },
  },
}
command(8, "close", "  remuda butler close <name> [--force]\n  remuda butler close --force <name>", function(args, caller)
  do
    local report = cli_parser(CLOSE_CLI_SPEC, args)
    if report.kind == "help" then return close_usage_text(report.text) end
    if not report.ok then
      local message = close_usage_text(report.text)
      if type(remuda.fail) == "function" then return remuda.fail(message, report.code) end
      error(message, 0)
    end
    return cli_result(function()
      return close_member(report.values.NAME, close_caller_leader(caller), report.values.force, true)
    end)
  end
end)
command(10, "sessions", "  remuda butler sessions", function(args)
  local fits, report = fits_spec(ZERO_ARG_CLI_SPEC, args)
  if report and report.kind == "help" then return report.text end
  if fits then return remuda._butler_sessions() end
end)
command(12, "status", "  remuda butler status  (0=up, 75=launching, 1=failed)", function(args)
  local fits, report = fits_spec(ZERO_ARG_CLI_SPEC, args)
  if report and report.kind == "help" then return report.text end
  if fits then
    local message, code = remuda._butler_status()
    if code ~= 0 then
      if type(remuda.fail) == "function" then return remuda.fail(message, code) end
      error(message, 0)
    end
    return message
  end
end)
command(14, "shell-lines", "  remuda butler shell-lines on|off", function(args, caller)
  return typed_lines_cli.cli(args, current_agent(caller))
end)
local GUARD_CLI_SPEC = {
  name = "remuda butler guard",
  verbs = {
    on = { about = "Enable guard audit recording. Example: remuda butler guard on", next = "remuda butler guard --help" },
    off = { about = "Disable guard audit recording. Example: remuda butler guard off", next = "remuda butler guard --help" },
    status = { about = "Show guard switch status. Example: remuda butler guard status", next = "remuda butler guard --help" },
    stats = { about = "Show guard audit statistics. Example: remuda butler guard stats", next = "remuda butler guard --help" },
    verify = { about = "Verify guard audit records. Example: remuda butler guard verify", next = "remuda butler guard --help" },
    approvals = { about = "Control owner approval requests. Example: remuda butler guard approvals status", args = { { name = "STATE", help = "on, off, or status" } }, next = "remuda butler guard --help" },
    deny = { about = "Control recognized high-impact call denials. Example: remuda butler guard deny status", args = { { name = "STATE", help = "on, off, or status" } }, next = "remuda butler guard --help" },
    grants = { about = "List or control guard grants. Example: remuda butler guard grants", args = { { name = "STATE", help = "on, off, or status", required = false } }, next = "remuda butler guard --help" },
  },
}
-- `remuda butler VERB --help` for verbs that take sub-verbs: the subverb parsers
-- reject a bare --help as an unknown verb, so answer it with a summary first.
local function wants_verb_help(args)
  return #args == 2 and (args[2] == "--help" or args[2] == "-h")
end
local function verb_help(verb, about, next_command)
  return cli_parser({ name = "remuda butler", verbs = { [verb] = { about = about, next = next_command } } },
    { verb, "--help" }).text
end
local TEAM_CLI_SPEC = {
  name = "remuda butler team",
  verbs = {
    link = {
      about = "Record the live leader shown for a local Butler member. Mail, approvals and lifecycle keep their current parent.",
      args = { { name = "MEMBER", help = "Local Butler member" }, { name = "LEADER", help = "LEADER@NODE" } },
      next = "remuda butler team link --help",
    },
    clear = {
      about = "Clear the cross-node leader displayed for a local Butler member",
      args = { { name = "MEMBER", help = "Local Butler member" } },
      next = "remuda butler team clear --help",
    },
  },
}
command(5.8, "team", "  remuda butler team link MEMBER LEADER@NODE | clear MEMBER", function(args, caller)
  if wants_verb_help(args) then
    return verb_help("team", "Operator on the member node: link MEMBER LEADER@NODE or clear MEMBER",
      "remuda butler team link --help")
  end
  local argv = {}
  for index, value in ipairs(args) do
    if index > 1 then argv[#argv + 1] = value end
  end
  local report = cli_parser(TEAM_CLI_SPEC, argv)
  if report.kind == "help" then return report.text end
  if not report.ok then return remuda.fail(report.text, report.code) end
  if resolve_principal(caller).tag ~= "operator" then
    return remuda.fail("Cross-node team references require the operator on the member node.", 1)
  end
  local member = report.values.MEMBER
  if report.verb == "clear" then return remuda._butler_team_reference(member) end
  local leader, node = report.values.LEADER:match("^([^@]+)@([^@]+)$")
  if not node then return remuda.fail("Use LEADER@NODE for the cross-node team leader.", 2) end
  return remuda._butler_team_reference(member, node, leader)
end)
local GUARD_SUMMARY_CLI_SPEC = {
  name = "remuda butler",
  verbs = {
    guard = {
      about = "Guard audit and guard approvals are on by default; deny and grants are off. Forms: on|off|status; approvals on|off|status; deny on|off|status; grants [on|off|status]; stats; verify. Example: remuda butler guard approvals status",
      next = "remuda butler guard approvals status",
    },
  },
}
command(21, "guard", "  remuda butler guard on|off|status | approvals on|off|status | deny on|off|status | grants [on|off|status] | stats | verify  (guard and approvals on by default; deny and grants off)", function(args, caller)
  local argv = {}
  for index, word in ipairs(args) do if index > 1 then argv[#argv + 1] = word end end
  -- The no-argument form is a stdin hook protocol, not an interactive verb.
  if #argv == 0 then return remuda.butler.guard_policy.run(nil, nil, caller) end
  if argv[1] == "--help" or argv[1] == "-h" then
    return cli_parser(GUARD_SUMMARY_CLI_SPEC, { "guard", "--help" }).text
  end
  local report = cli_parser(GUARD_CLI_SPEC, argv)
  if report.kind == "help" then return report.text end
  if not report.ok then
    if type(remuda.fail) == "function" then return remuda.fail(report.text, report.code) end
    error(report.text, 0)
  end
  -- Resolve hooks and switches once, before policy, approval, or audit state can change.
  local action, state = report.verb, report.values.STATE
  local switch = (action == "on" or action == "off")
      or ((action == "approvals" or action == "deny" or action == "grants")
        and (state == "on" or state == "off"))
  local principal
  if switch then principal = resolve_principal(caller) end
  return remuda.butler.guard_policy.run(action, state, caller, principal)
end)
local AGENTS_CLI_SPEC = {
  name = "remuda butler",
  verbs = {
    agents = {
      about = "List Butler agents. Example: remuda butler agents --all",
      options = { { long = "all", help = "Include ended agents" } },
      next = "remuda butler sessions",
    },
  },
}
command(15, "agents", "  remuda butler agents [--all]", function(args)
  local fits, report = fits_spec(AGENTS_CLI_SPEC, args)
  if report and report.kind == "help" then return report.text end
  if fits then return registry_list(report.values.all == true) end
end)
command(17, "status-commands", "  remuda butler status-commands on|off", function(args, caller)
  return typed_lines_cli.cli(args, current_agent(caller))
end)
-- The name says who acts: the agent requests the owner's approval and never
-- approves its own text. `approve-text` stays as a compatibility alias with the
-- same handler, inputs and approval authority.
local function request_text_approval(args, caller, name, agent)
  if wants_verb_help(args) then
    if name == "approve-text" then
      return verb_help(name, "Request the owner's approval of exact prepared text. Form: remuda butler approve-text request SESSION - (text on stdin). Example: remuda butler approve-text request worker -",
        "remuda butler approve-text request --help")
    end
    return verb_help(name, "Request the owner's approval of exact prepared text. Form: remuda butler request-text-approval SESSION - (text on stdin). Example: remuda butler request-text-approval worker -",
      "remuda butler request-text-approval --help")
  end
  -- The verb receives the whole argv; approve_text.cli takes what follows the verb.
  local rest = {}
  for i = 2, #args do rest[#rest + 1] = args[i] end
  return approve_text.cli(rest, agent, caller and caller.stdin)
end
-- The parser names a `request` verb, so the direct primary form is normalised
-- before parsing; the compatibility alias keeps `approve-text request ...`.
local REQUEST_TEXT_APPROVAL_CLI_SPEC = {
  name = "remuda butler request-text-approval",
  verbs = {
    request = { about = "Request the owner's approval of exact text on stdin.",
      args = { { name = "SESSION", help = "Target Butler session" },
        { name = "STDIN", help = "Must be -; text is read from stdin" } },
      next = "remuda butler approvals" },
  },
}
local REQUEST_TEXT_APPROVAL_USAGE = "  remuda butler request-text-approval SESSION -\n"
  .. "  The text is read from stdin; the alias form is\n"
  .. "  remuda butler approve-text request SESSION -"
-- The parser's first word is its verb, so prepend `request` when the direct
-- primary form omits it. The alias already carries the word.
-- `--help` must work for an anonymous caller; every other form resolves the
-- caller first, so an unidentified caller is refused before argument validity.
local function request_text_approval_help(argv)
  if argv[2] == "--help" or argv[2] == "-h" then return true end
  return argv[2] == "request" and (argv[3] == "--help" or argv[3] == "-h")
end
local function request_text_approval_rest(args)
  local rest = {}
  for i = 2, #args do rest[#rest + 1] = args[i] end
  return rest
end
local function request_text_approval_argv(args)
  local argv = { "request" }
  for i = 2, #args do argv[#argv + 1] = args[i] end
  return argv
end
command(19, "request-text-approval", "  remuda butler request-text-approval SESSION -", function(args, caller)
  if request_text_approval_help(args) then return REQUEST_TEXT_APPROVAL_USAGE end
  local agent = current_agent(caller)
  local report = cli_parser(REQUEST_TEXT_APPROVAL_CLI_SPEC, request_text_approval_argv(args))
  if report and report.kind == "help" then return REQUEST_TEXT_APPROVAL_USAGE end
  if report and not report.ok then return remuda.fail(REQUEST_TEXT_APPROVAL_USAGE, 2) end
  return request_text_approval(args, caller, "request-text-approval", agent)
end)
command(19.1, "approve-text", "  remuda butler approve-text request SESSION -  (alias of request-text-approval)", function(args, caller)
  if request_text_approval_help(args) then return "  remuda butler approve-text request SESSION -" end
  local agent = current_agent(caller)
  local rest = request_text_approval_rest(args)
  -- The retired switch words still reach the handler, so an old
  -- `approve-text on|off` gets the handler's refusal rather than a parser error.
  if rest[1] == "on" or rest[1] == "off" then
    return request_text_approval(args, caller, "approve-text", agent)
  end
  local report = cli_parser(REQUEST_TEXT_APPROVAL_CLI_SPEC, rest)
  if report and report.kind == "help" then return "  remuda butler approve-text request SESSION -" end
  if report and not report.ok then
    return remuda.fail("Usage: remuda butler approve-text request SESSION -", 2)
  end
  return request_text_approval(args, caller, "approve-text", agent)
end)
command(22, "input-queue", "  remuda butler input-queue status [ID] | cancel ID | resolve ID not_sent|delivered", function(args, caller)
  if wants_verb_help(args) then
    return verb_help("input-queue", "Durable input queue receipts. Forms: status [ID]; cancel ID; resolve ID not_sent|delivered. Example: remuda butler input-queue status", "remuda butler input-queue status --help")
  end
  local rest = {}; for i=2,#args do rest[#rest+1]=args[i] end
  local feature = remuda.butler.input_queue_cli
  if not feature then return remuda.fail("Durable input queue unavailable.",1) end
  return feature.cli(rest, resolve_principal(caller))
end)
local unpack_task_args = table.unpack or unpack
command(17.5, "task", '  remuda butler task --help', function(args, caller)
  local task = remuda.butler.task_space
  if not args[2] or args[2] == "--help" or args[2] == "-h" then return task.help() end
  local report = cli_parser(task.spec, {unpack_task_args(args, 2)})
  return task.cli(report, resolve_principal(caller), caller and caller.stdin)
end)
command(18, "schedule", "  remuda butler schedule list\n"
  .. '  remuda butler schedule add <name> "<M H * * *>" <text> | - [--to SESSION] [--once]\n'
  .. "  remuda butler schedule rm <name>", function(args, caller)
  if wants_verb_help(args) then
    return verb_help("schedule", "Butler messages. Forms: list; add NAME \"M H * * *\" TEXT|- [--to SESSION] [--once]; rm NAME. Example: remuda butler schedule list", "remuda butler schedule add --help")
  end
  local principal = resolve_principal(caller)
  if principal.tag ~= "member" and principal.tag ~= "operator" then
    return remuda.fail("Butler cannot identify this caller. Next: run from a registered Butler session or upgrade Remuda core.", 1)
  end
  if principal.tag == "operator" then principal = nil end
  return schedule_cli.cli(args, principal, caller and caller.stdin)
end)
local function refuse(message)
  if type(remuda.fail) == "function" then return remuda.fail(tostring(message), 1) end
  error(tostring(message), 0)
end
-- verb_words is the owner's command up to the flags, for the refusal message.
local function checked_profile(kind, state, caller, verb_words, cwd, suffix)
  if state.sandbox == "full" and current_agent(caller) ~= nil then
    local profile = { writable = state.writable }
    remuda._butler_sandbox.refuse_full(remuda._butler_sandbox.owner_command(verb_words, profile, cwd) .. (suffix or ""))
  end
  return remuda._butler_profile(kind, state.sandbox, state.writable)
end
local function parsed_writable(values)
  if type(values) ~= "table" or #values == 0 then return nil end
  return values
end
local LAUNCH_CLI_SPEC = {
  name = "remuda butler",
  verbs = {
    launch = {
      about = "Launch a Butler agent. Name defaults to the agent kind, model and sandbox use agent defaults. Example: remuda butler launch codex review --model o3",
      options = {
        { long = "model", value = "MODEL", help = "Model override" },
        { long = "writable", value = "DIR", help = "Writable directory (repeatable)", repeat_policy = "append" },
        { long = "sandbox", value = "MODE", help = "Use the full sandbox profile (operator-only; default is agent-specific)" },
      },
      args = {
        { name = "AGENT", help = "Registered agent type (claude, codex, opencode, or monocle)" },
        { name = "NAME", help = "Optional session name", required = false },
      },
      next = "remuda butler launch --help",
    },
  },
}
command(20, "launch", "  remuda butler launch <claude|codex|opencode|monocle> [name] [--model M] [--writable DIR]... [--sandbox full]", function(args, caller)
  local report = cli_parser(LAUNCH_CLI_SPEC, args)
  if report.kind == "help" then return report.text end
  if not report.ok then
    if type(remuda.fail) == "function" then return remuda.fail(report.text, report.code) end
    error(report.text, 0)
  end
  local kind = report.values.AGENT
  local registered = false
  for _, row in ipairs(contributions("butler.agent")) do if row.id == kind then registered = true end end
  if not registered then return nil end
  local state = { sandbox = report.values.sandbox, writable = parsed_writable(report.values.writable) }
  local model, name = report.values.model, report.values.NAME
  -- The calling member leads the child; only the operator's falls to butler (#24).
  local parent = current_agent(caller)
  local words = "remuda butler launch " .. kind .. " " .. (name or "NAME")
  local ok, profile = pcall(checked_profile, kind, state, caller, words)
  if not ok then return refuse(profile) end
  return remuda._butler_launch(kind, name, model, parent, profile)
end)
local TOPIC_NEW_CLI_SPEC = {
  name = "remuda butler topic",
  verbs = {
    new = {
      about = "Create a Butler topic. Template defaults to none, agent and model use configured defaults. Example: remuda butler topic new release --template sprint",
      options = {
        { long = "template", value = "TEMPLATE", help = "Topic template" },
        { long = "agent", value = "AGENT", help = "Agent kind to launch" },
        { long = "model", value = "MODEL", help = "Model for the launched agent" },
      },
      args = { { name = "NAME", help = "Topic name" } },
      next = "remuda butler topic new --help",
    },
  },
}
local TOPIC_DELEGATE_CLI_SPEC = {
  name = "remuda butler topic",
  verbs = {
    delegate = {
      about = "Launch a child agent for a topic. Agent and model use configured defaults; leader defaults to your Butler leader or butler, and cwd defaults to the topic directory. Example: remuda butler topic delegate release --agent codex fix the docs",
      options = {
        { long = "agent", value = "AGENT", help = "Agent type to launch" },
        { long = "leader", value = "LEADER", help = "Butler member that leads the child" },
        { long = "model", value = "MODEL", help = "Model override" },
        { long = "cwd", value = "DIR", help = "Working directory" },
        { long = "writable", value = "DIR", help = "Writable directory (repeatable)", repeat_policy = "append" },
        { long = "sandbox", value = "MODE", help = "Use the full sandbox profile (operator-only; default is agent-specific)" },
      },
      args = {
        { name = "NAME", help = "Topic name" },
        { name = "TASK", help = "Task for the child agent", multiple = true },
      },
      next = "remuda butler topic delegate --help",
    },
  },
}
command(30, "topic", "  remuda butler topic new <name> [--template T] [--agent A] [--model M]\n"
  .. "  remuda butler topic delegate <name> [--agent A] [--leader L] [--model M] [--cwd DIR] [--writable DIR]... [--sandbox full] <task...>", function(args, caller)
  if wants_verb_help(args) then
    return verb_help("topic", "Create a topic or delegate a task to a child agent. Forms: new NAME [options]; delegate NAME [options] TASK... Example: remuda butler topic delegate worker --agent codex 'check the build'", "remuda butler topic delegate --help")
  end
  if args[2] == "new" then
    local argv = {}
    for index = 2, #args do argv[#argv + 1] = args[index] end
    local report = cli_parser(TOPIC_NEW_CLI_SPEC, argv)
    if report.kind == "help" then return report.text end
    if not report.ok then
      if type(remuda.fail) == "function" then return remuda.fail(report.text, report.code) end
      error(report.text, 0)
    end
    current_agent(caller)
    return remuda._butler_topic_new(report.values.NAME, report.values.template, report.values.agent, report.values.model)
  end
  if args[2] ~= "delegate" then return nil end
  local argv = {}
  for index = 2, #args do argv[#argv + 1] = args[index] end
  local report = cli_parser(TOPIC_DELEGATE_CLI_SPEC, argv)
  if report.kind == "help" then return report.text end
  if not report.ok then
    if type(remuda.fail) == "function" then return remuda.fail(report.text, report.code) end
    error(report.text, 0)
  end
  local kind = report.values.agent
  local parent = report.values.leader or current_agent(caller) or "butler"
  local model, cwd = report.values.model, report.values.cwd
  local state = { sandbox = report.values.sandbox, writable = parsed_writable(report.values.writable) }
  local words = "remuda butler topic delegate " .. report.values.NAME .. " --agent " .. tostring(kind or "codex")
  local ok, profile = pcall(checked_profile, kind, state, caller, words, cwd, " <task...>")
  if not ok then return refuse(profile) end
  local task = report.values.TASK
  if type(task) == "string" then task = { task } end
  return remuda._butler_topic_delegate(report.values.NAME, table.concat(task or {}, " "), nil, kind, parent, model, cwd, profile)
end)
local SEND_CLI_SPEC = {
  name = "remuda butler",
  verbs = {
    send = {
      about = "Send a message to a Butler member on this node or another cluster node. "
        .. "Use MEMBER locally or MEMBER@NODE for another node. "
        .. "Sender defaults to your registered identity, or operator outside an agent session. "
        .. "Examples: remuda butler send worker 'check the build'; remuda butler send worker@studio 'check the build'",
      options = {
        { long = "from", value = "SENDER", help = "Set an explicit sender (must match your identity as an agent)" },
        { long = "file", value = "PATH", help = "Read message text from a file" },
      },
      args = {
        { name = "TO", help = "Local MEMBER or MEMBER@NODE on another admitted cluster node" },
        { name = "BODY", help = "Message words, or - to read stdin", multiple = true, required = false },
      },
      next = "remuda butler send --help",
    },
  },
}
local function send_sender_matches_caller(from, caller)
  local identity = current_agent(caller)
  if not identity then return true end
  local caller_ok, caller_alias = pcall(resolve, identity)
  local sender_ok, sender_alias = pcall(resolve, from)
  return caller_ok and sender_ok and caller_alias == sender_alias
end
command(40, "send", '  remuda butler send <to> <message...> | <to> - | --file PATH <to>\n'
  .. '  remuda butler send --from <sender> <to> <message...> | --from <sender> --file PATH <to>\n'
  .. '  To send to another cluster node: remuda butler send MEMBER@NODE "message"', function(args, caller)
  local report = cli_parser(SEND_CLI_SPEC, args)
  if report.kind == "help" then return report.text end
  if not report.ok then
    if type(remuda.fail) == "function" then return remuda.fail(report.text, report.code) end
    error(report.text, 0)
  end
  local body_words = report.values.BODY
  if type(body_words) == "string" then body_words = { body_words } end
  body_words = type(body_words) == "table" and body_words or {}
  local from = report.values.from or current_agent(caller) or OPERATOR
  local to, body
  if report.values.file then
    if #body_words > 0 then
      return remuda.fail('send --file does not accept message words.\nUsage: remuda butler send --file PATH <to>\nExample: remuda butler send --file "$PWD/message.txt" lead\nNext: remuda butler send --help', 2)
    end
    to = report.values.TO
    body = file_message(report.values.file)
  else
    to = report.values.TO
    if body_words[1] == "-" then
      if #body_words ~= 1 then return remuda.fail("stdin message form takes no extra arguments", 2) end
      body = stdin_message(caller)
    else
      body = checked_message_body(table.concat(body_words, " "))
    end
  end
  if not send_sender_matches_caller(from, caller) then
    return cli_result(function() error("cannot send with a different sender", 0) end)
  end
  local operator_inbox = remuda._butler_operator_inbox
  if from == OPERATOR and operator_inbox then
    local member, node = to:match("^([^@]+)@([^@]+)$")
    if node then return cli_result(function() return operator_inbox.cli_send_remote(member, node, body) end) end
    if operator_inbox.enabled() and not to:find("@", 1, true) then
      return cli_result(function() return operator_inbox.cli_send(to, body) end)
    end
  end
  return cli_result(function() return remuda._butler_send(from, to, body) end)
end)
command(41, "mail-status", "  remuda butler mail-status MESSAGE_ID", function(args, caller)
  if args[2] == "--help" then
    return "Usage: remuda butler mail-status MESSAGE_ID\nCheck inbox storage, input delivery, and read state for your sent mail."
  end
  local id = args[2]
  if #args ~= 2 or not remuda._butler_identity.is_ulid(id) then return nil end
  return cli_result(function()
    local member = current_agent(caller)
    if not member then return remuda._butler_operator_inbox.cli_mail_status(id) end
    return remuda._butler_mail.report_delivery(id, remuda._butler_identity.mail_id(member, false))
  end)
end)
local SEND_TO_LEADER_CLI_SPEC = {
  name = "remuda butler",
  verbs = {
    ["send-to-leader"] = {
      about = "Send a message to your Butler leader. Example: remuda butler send-to-leader 'build is green'",
      options = { { long = "file", value = "PATH", help = "Read message text from a file" },
        { long = "done", help = "Your task is finished: Butler closes you once your inbox is drained and you are idle. Omitting this keeps an earlier request" } },
      args = { { name = "WORDS", help = "Message words", multiple = true, required = false } },
      next = "remuda butler send-to-leader --help",
    },
  },
}
command(50, "send-to-leader", "  remuda butler send-to-leader [--done] <message...> | - | --file PATH\n"
  .. "  Without --done, creates no new auto-close request and keeps an earlier one.\n"
  .. "  To send text that starts with -, put -- first: remuda butler send-to-leader -- -text", function(args, caller)
  local report = cli_parser(SEND_TO_LEADER_CLI_SPEC, args)
  if report.kind == "help" then
    return (report.text:gsub("\nNext:",
      "\nTo send text that starts with -, put -- first: remuda butler send-to-leader -- -text\n\nNext:", 1))
  end
  if not report.ok then
    if type(remuda.fail) == "function" then return remuda.fail(report.text, report.code) end
    error(report.text, 0)
  end
  local done = report.values.done == true
  local words = report.values.WORDS
  if type(words) == "string" then words = { words } end
  words = type(words) == "table" and words or {}
  local file_path = report.values.file
  if #words == 0 and not file_path then return nil end
  local from = current_agent(caller)
  if not from then
    local message = OPERATOR .. " has no leader; send-to-leader is for Butler agents"
    if type(remuda.fail) == "function" then return remuda.fail(message, 1) end
    error(message, 0)
  end
  if file_path then
    if #words > 0 then
      local message = 'send-to-leader --file accepts no message words after PATH.\n'
        .. 'Usage: remuda butler send-to-leader --file PATH\n'
        .. 'Example: remuda butler send-to-leader --file "$PWD/message.txt"\n'
        .. 'Next: remuda butler send-to-leader --help'
      if type(remuda.fail) == "function" then return remuda.fail(message, 2) end
      error(message, 0)
    end
    return cli_result(function()
      return with_message_file(file_path, function(body)
        return remuda._butler_report(from, body, done or nil)
      end)
    end)
  end
  return cli_result(function()
    local body = table.concat(words, " ")
    if words[1] == "-" then
      if #words ~= 1 then error("stdin message form takes no extra arguments", 0) end
      body = stdin_message(caller)
    else
      body = checked_message_body(body)
    end
    return remuda._butler_report(from, body, done or nil)
  end)
end)
local SEND_TO_USER_CLI_SPEC = { name = "remuda butler", verbs = {
  ["send-to-user"] = {
    about = "Send a new message from your registered session to this node's configured user inbox.",
    options = { { long = "file", value = "PATH", help = "Read message text from a file" },
      { long = "subject", value = "TEXT", help = "Start a conversation with this subject" } },
    args = { { name = "BODY", help = "Message words, or - to read stdin", multiple = true, required = false } },
    next = "remuda butler send-to-user --help",
  },
} }
command(55, "send-to-user", "  remuda butler send-to-user [--subject TEXT] <message...> | - | --file PATH", function(args, caller)
  local report = cli_parser(SEND_TO_USER_CLI_SPEC, args)
  if report.kind == "help" then return report.text end
  if not report.ok then return remuda.fail(report.text, report.code) end
  local words = report.values.BODY
  if type(words) == "string" then words = { words } end
  words = words or {}
  return cli_result(function()
    if not current_agent(caller) then error("send-to-user requires a current registered Butler session", 0) end
    local text
    if report.values.file then
      if #words ~= 0 then error("send-to-user --file takes no message words", 0) end
      return with_message_file(report.values.file, function(body)
        return remuda._butler_operator_inbox.cli_send_to_user(body, report.values.subject)
      end)
    elseif words[1] == "-" then
      if #words ~= 1 then error("stdin message form takes no extra arguments", 0) end
      text = stdin_message(caller)
    else
      text = table.concat(words, " ")
    end
    return remuda._butler_operator_inbox.cli_send_to_user(text, report.values.subject)
  end)
end)
local INBOX_READY_USAGE = "  remuda butler inbox-ready pull | confirm ATTEMPT -"
command(59, "inbox-ready", INBOX_READY_USAGE, function(args, caller)
  if args[2] == "--help" or args[2] == "-h" then
    return INBOX_READY_USAGE .. "\nRegistered harnesses call pull only when ready to receive."
      .. "\nPull prints JSON. A full or preview result includes text, message_id and attempt_id; empty has no message."
      .. "\nFor a full result, consume the text and pass the same bytes on stdin to confirm."
      .. "\nA preview stays unread; use remuda butler inbox MESSAGE_ID for the full message."
  end
  return cli_result(function()
    local ready = assert(remuda._butler_inline_mail, "ready delivery is unavailable")
    local result
    if args[2] == "pull" and #args == 2 then result = ready.pull()
    elseif args[2] == "confirm" and args[4] == "-" and #args == 4 then
      result = ready.confirm(args[3], stdin_message(caller))
    else error(INBOX_READY_USAGE, 0) end
    return remuda.json.encode(result)
  end)
end)

local INBOX_CLI_SPEC = { name = "remuda butler", verbs = { inbox = { about = "Read your Butler inbox or show one delivered message. Examples: remuda butler inbox; remuda butler inbox 01M...",
  args = { { name = "NAME", help = "Member name or delivered message ID", required = false } }, next = "remuda butler inbox [NAME]" } } }
command(60, "inbox", "  remuda butler inbox [name]", function(args, caller)
  local report = cli_parser(INBOX_CLI_SPEC, args)
  if report.kind == "help" then
    return report.text .. "\nA message ID shows one of your delivered messages; an unread one is marked read and may send a receipt."
  end
  if not report.ok then
    if type(remuda.fail) == "function" then return remuda.fail(report.text, report.code) end
    error(report.text, 0)
  end
  local selector = report.values.NAME
  local caller_identity = current_agent(caller)
  local operator_inbox = remuda._butler_operator_inbox
  if not caller_identity and operator_inbox and operator_inbox.enabled()
      and (not selector or remuda._butler_identity.is_ulid(selector) and mail.find_message(selector)) then
    return cli_result(function() return operator_inbox.cli_inbox(selector) end)
  end
  -- Only a ULID may reach a message lookup (it opens messages/<id>.json).
  -- An agent id is also a ULID and falls through to the name form.
  if remuda._butler_identity.is_ulid(selector) and mail.find_message(selector) then
    return cli_result(function()
      if not caller_identity then
        error("inbox " .. selector .. " shows a message only to the member it was delivered to."
          .. " Next: run it from that member's session, or remuda butler inbox <name>", 0)
      end
      return remuda._butler_inbox_message(caller_identity, selector)
    end)
  end
  return cli_result(function()
    if not selector and not caller_identity then
      error("outside operator inbox needs a name; use `remuda butler inbox <name>`", 0)
    end
    local name = selector or caller_identity
    if caller_identity and selector then
      -- Check only the caller's own identifiers before inbox resolution. An
      -- unknown target gets the same refusal as any other cross-member name.
      local own_id, own_agent
      local ok, id, agent = pcall(remuda._butler_identity.mail_id, caller_identity, true)
      if ok then own_id, own_agent = id, agent end
      local own_alias = own_agent and own_agent.alias
      local own_session = own_agent and own_agent.session_name
      if own_id and not own_agent then
        -- An ended member still reads its own mail by alias (#23), unless the alias now belongs to a new holder.
        local bus = remuda._butler_bus or {}
        local record = (bus.identity_ids or {})[own_id]
        local alias = record and record.alias
        local live = alias and (bus.agents or {})[alias]
        local latest = alias and (bus.identities or {})[alias]
        if alias and not live and latest and latest.id == own_id then own_alias = alias end
      end
      if name ~= caller_identity and name ~= own_id and name ~= own_alias and name ~= own_session then
        error("agents may only read their own Butler inbox.\nNext: remuda butler inbox", 0)
      end
    end
    return remuda._butler_inbox(name, caller_identity)
  end)
end)
local REPLY_CLI_SPEC = {
  name = "remuda butler",
  verbs = {
    reply = {
      about = "Reply in the same thread. Group replies go to all participants by default.",
      options = {
        { long = "file", value = "PATH", help = "Read reply text from a file" },
        { long = "attach", value = "PATH", help = "Attach a file to the Matrix thread" },
        { long = "all", help = "Explicitly reply to all participants in a group thread" },
        { long = "author", help = "Reply only to the author of a group message" },
      },
      args = { { name = "MESSAGE_ID", help = "Message to reply to" },
        { name = "BODY", help = "Reply text or attachment caption", multiple = true, required = false } },
      next = "remuda butler reply --help",
    },
  },
}
command(70, "reply", "  remuda butler reply <message-id> <message...> | -\n"
  .. "  remuda butler reply --file PATH <message-id>\n"
  .. "  remuda butler reply [--all|--author] <message-id> <message...>\n"
  .. "  remuda butler reply --attach PATH <message-id> [caption...]", function(args, caller)
  local report = cli_parser(REPLY_CLI_SPEC, args)
  if report.kind == "help" then return report.text end
  if not report.ok then
    if type(remuda.fail) == "function" then return remuda.fail(report.text, report.code) end
    error(report.text, 0)
  end
  local body_values = report.values.BODY
  if type(body_values) == "string" then body_values = { body_values } end
  local words = { report.values.MESSAGE_ID }
  for _, word in ipairs(body_values or {}) do words[#words + 1] = word end
  local message_id = report.values.MESSAGE_ID
  if report.values.all and report.values.author then return remuda.fail("reply accepts only one of --all and --author", 2) end
  if report.values.attach and (report.values.all or report.values.author) then
    return remuda.fail("reply --attach is for Matrix replies and takes no group audience option", 2)
  end
  if #words < 2 and not report.values.file and not report.values.attach then return nil end
  if report.values.attach then
    local caption = {}
    for i = 2, #words do caption[#caption + 1] = words[i] end
    return cli_result(function()
      local agent = current_agent(caller)
      local room, event = remuda._butler_reply_target(agent or OPERATOR, message_id)
      local upload = { "matrix", "--room", room, "upload", "--thread", event }
      if #caption > 0 then upload[#upload + 1] = "--caption"; upload[#upload + 1] = table.concat(caption, " ") end
      upload[#upload + 1] = report.values.attach
      return remuda.butler.matrix.cli(upload, agent)
    end)
  end
  local body_words = {}
  for i = 2, #words do body_words[#body_words + 1] = words[i] end
  if body_words[1] == "--" then table.remove(body_words, 1) end
  local body
  if report.values.file then
    if #body_words > 0 then return remuda.fail("reply --file takes only the message ID after PATH.\nNext: remuda butler reply --help", 2) end
    body = file_message(report.values.file)
  elseif body_words[1] == "-" then
    if #body_words ~= 1 then return remuda.fail("stdin message form takes no extra arguments", 2) end
    body = stdin_message(caller)
  else
    body = checked_message_body(table.concat(body_words, " "))
  end
  return cli_result(function()
    local identity = current_agent(caller)
    if report.values.all then
      if identity then return remuda._butler_group_mail.cli_reply_all(message_id, body) end
      return "queued " .. remuda._butler_operator_mail({kind="reply_all", message_id=message_id, text=body}).message_id
    end
    local operator_inbox = remuda._butler_operator_inbox
    if not identity and operator_inbox and operator_inbox.enabled() then
      local sent = operator_inbox.cli_reply(message_id, body, report.values.author)
      if sent then return sent end
    end
    return remuda._butler_reply(identity or OPERATOR, message_id, body, report.values.author)
  end)
end)
local TASK_HANDOFF_USAGE = "  remuda butler task-handoff TASK_ID SESSION --instance ID --request-id ID [--json] <message...> | -"
local TASK_HANDOFF_CLI_SPEC = { name = "remuda butler", verbs = {
  ["task-handoff"] = {
    about = "Send a different local assignee selected context in the original assignment thread.",
    options = {
      { long = "instance", value = "ID", required = true, help = "Current instance ID of the new assignee" },
      { long = "request-id", value = "ID", required = true, help = "Reuse this ID to retry the same handoff" },
      { long = "json", help = "Print the committed Inbox result" },
    },
    args = {
      { name = "TASK_ID", help = "Original direct assignment message you sent" },
      { name = "SESSION", help = "New assignee's local session name" },
      { name = "BODY", help = "Shareable instructions, or - to read stdin", multiple = true },
    },
    next = "remuda butler task-handoff --help",
  },
} }
command(74, "task-handoff", TASK_HANDOFF_USAGE, function(args, caller)
  local report = cli_parser(TASK_HANDOFF_CLI_SPEC, args)
  if report.kind == "help" then return report.text end
  if not report.ok then return remuda.fail(report.text, report.code) end
  local values = report.values
  local words = values.BODY
  if type(words) == "string" then words = {words} end
  return cli_result(function()
    if words[1] == "-" and #words ~= 1 then error("stdin message form takes no extra arguments", 0) end
    local text = words[1] == "-" and stdin_message(caller) or table.concat(words, " ")
    return remuda._butler_operator_inbox.cli_task_handoff({
      kind = "task_handoff", message_id = values.TASK_ID, session = values.SESSION,
      instance_id = values.instance, request_id = values["request-id"], text = text,
    }, values.json)
  end)
end)
local NEW_TOPIC_USAGE = "  remuda butler new-topic ROOT --subject SUBJECT [--request-id ID] <message...> | -"
local NEW_TOPIC_CLI_SPEC = { name = "remuda butler", verbs = {
  ["new-topic"] = {
    about = "Start a new mail thread with the participants of an original group message in your session inbox.",
    options = {
      { long = "subject", value = "SUBJECT", required = true, help = "Subject of the new thread" },
      { long = "request-id", value = "ID", help = "Reuse this ID to retry the same submission" },
    },
    args = { { name = "ROOT", help = "Original group message ID" },
      { name = "BODY", help = "Message words, or - to read stdin", multiple = true } },
    next = "remuda butler new-topic --help",
  },
} }
command(75, "new-topic", NEW_TOPIC_USAGE, function(args, caller)
  local report = cli_parser(NEW_TOPIC_CLI_SPEC, args)
  if report.kind == "help" then return report.text end
  if not report.ok then return remuda.fail(report.text, report.code) end
  local words = report.values.BODY
  if type(words) == "string" then words = { words } end
  return cli_result(function()
    if words[1] == "-" and #words ~= 1 then error("stdin message form takes no extra arguments", 0) end
    local body = words[1] == "-" and stdin_message(caller) or table.concat(words, " ")
    return remuda._butler_group_mail.cli_new_topic(report.values.ROOT, report.values.subject,
      body, report.values["request-id"])
  end)
end)
local FORWARD_CLI_SPEC = {
  name = "remuda butler",
  verbs = {
    forward = {
      about = "Forward a Butler message to a member. Example: remuda butler forward 01M... worker",
      args = { { name = "WORDS", help = "Message ID, member, and optional note", multiple = true } },
      next = "remuda butler forward --help",
    },
  },
}
command(80, "forward", "  remuda butler forward <message-id> <member> [note...]", function(args, caller)
  local report = cli_parser(FORWARD_CLI_SPEC, args)
  if report.kind == "help" then return report.text end
  if not report.ok then
    if type(remuda.fail) == "function" then return remuda.fail(report.text, report.code) end
    error(report.text, 0)
  end
  local words = report.values.WORDS
  if type(words) == "string" then words = { words } end
  words = type(words) == "table" and words or {}
  if #words < 2 then return nil end
  return cli_result(function()
    local note_words = {}
    for i = 3, #words do note_words[#note_words + 1] = words[i] end
    if note_words[1] == "--" then table.remove(note_words, 1) end
    return remuda._butler_forward(current_agent(caller) or OPERATOR, words[1], words[2], #note_words > 0 and table.concat(note_words, " ") or nil)
  end)
end)
command(90, "approvals", "  remuda butler approvals", function(args, caller)
  return remuda.butler.approval.cli(args, current_agent(caller))
end)
command(91, "approve", "  remuda butler approve <ID>", function(args, caller)
  return remuda.butler.approval.cli(args, current_agent(caller))
end)
command(92, "deny", "  remuda butler deny <ID>", function(args, caller)
  return remuda.butler.approval.cli(args, current_agent(caller))
end)
command(100, "matrix", remuda.butler.matrix.cli_usage(), function(args, caller)
  -- `matrix send -`: the text is stdin minus the one newline a heredoc or echo appends.
  return remuda.butler.matrix.cli(args, current_agent(caller), function()
    local body = caller and caller.stdin
    if type(body) ~= "string" then
      error("no message body received on stdin; `send -` needs a Remuda core with caller stdin support", 0)
    end
    return checked_message_body((body:gsub("\r?\n$", "")))
  end, function(path)
    -- `matrix send --file PATH`: the same bounded, caller-confined read as the mail verbs.
    return (file_message(path):gsub("\r?\n$", ""))
  end)
end)
remuda._butler_command_run = function(verb, args, caller)
  local entry = command_entries[verb]
  if entry then return entry.run(args, caller) end
end

-- The generic Remuda extension-command bridge passes an argv-like Lua table.
-- This parser lives with Butler, not in the Remuda executable.
remuda.extension_command("butler", function(args, caller)
  if #args == 0 then return help_cli({ "help" }) end
  if args[1] == "help" then return help_cli(args) end
  if (args[1] == "-h" or args[1] == "--help") and #args == 1 then return butler_usage() end
  if args[1] == "-h" or args[1] == "--help" then return help_cli({ "help", "--help" }) end
  if args[1] == "statusline" then return statusline(args, caller) end
  if args[1] == "status-hook" then return remuda.butler.status_hook.run(args, caller) end
  for _, item in ipairs(contributions("butler.command")) do
    if item.entry.verb == args[1] then
      local result = item.entry.run(args, caller)
      if result ~= nil then return result end
    end
  end
  return remuda.fail(butler_usage(), 2)
end)
