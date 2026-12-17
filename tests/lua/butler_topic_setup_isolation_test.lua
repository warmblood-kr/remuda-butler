local root = assert(os.getenv("REMUDA_LUA_SCRATCH"))
local repo = assert(os.getenv("REMUDA_LUA_REPO"))
local server = assert(os.getenv("REMUDA_LUA_CHILD_SERVER"))
local binary = assert(os.getenv("REMUDA_BIN"))
local installed = assert(os.getenv("XDG_DATA_HOME")) .. "/remuda/mods/butler/packages/butler/init.lua"

local function read(path)
  local file = io.open(path, "r")
  if not file then return nil end
  local contents = file:read("*a")
  file:close()
  return contents
end

local function quote(value)
  return string.format("%q", value)
end

local function configure()
  T.eval(([[
    remuda._butler_skip_relay = true
    remuda._butler_agent_builders.fake = function() return { "/bin/sh", "-i" } end
    remuda.butler.project_home(%s)
    remuda.butler.template("held", function(topic)
      topic.run({ "/bin/sh", "-c", "touch started; while [ ! -f release ]; do sleep 0.05; done" })
      topic.write("completed", "once")
    end)
  ]]):format(quote(root .. "/topics")))
end

local function ask(session, label, tool, arguments)
  local input = root .. "/" .. label .. ".request"
  local output = root .. "/" .. label .. ".reply"
  assert(remuda.fs.write_atomic(input, remuda.json.encode({
    jsonrpc = "2.0", id = 817, method = "tools/call",
    params = { name = tool, arguments = remuda.json.object(arguments) },
  }) .. "\n"))
  -- The child MCP process derives its caller from this real PTY. A bearer
  -- capability from an unrelated shell is not a native caller identity.
  local command = "env -u REMUDA_SESSION_CAPABILITY " .. quote(binary) .. " -s " .. quote(server)
    .. " mcp <" .. quote(input) .. " >" .. quote(output)
  T.eval("remuda.send(" .. quote(session) .. ", " .. quote(command) .. ")")
  return function(timeout)
    local line = T.wait_until(function()
      local body = read(output)
      return body and body:match("^[^\n]+\n$")
    end, timeout or 5, "one MCP completion")
    local result = remuda.json.decode(line)
    T.eq(result.id, 817)
    return assert(result.result)
  end, output
end

local function start_topic(name)
  local reply, output = ask("butler", name, "butler_delegate",
    { name = name, task = "synthetic work", kind = "fake", template = "held" })
  local directory = root .. "/topics/" .. name
  T.wait_until(function()
    local early = read(output)
    if early and early ~= "" then error("delegate completed before dispatch: " .. early) end
    return read(directory .. "/started")
  end, 5, "template command dispatch")
  return reply, directory
end

local hook_count = 'return tostring(#remuda.hook_list("butler/topic-command-exit"))'

T.test("topic subprocess isolation and reload ownership over real stdio", function()
  T.install_mod("butler", repo)
  -- The standalone Lua unit test covers older pins. Run the real process
  -- fixture only with the Core that carries process IDs in exit events.
  if T.eval("return tostring(remuda.process.exit_event_has_id == true)") ~= "true" then
    T.expect(true, nil, "SKIP native exit event IDs are unavailable on this Core")
    return
  end
  T.eval([[
    -- This fixture does not exercise installed coding-agent probes or update checks.
    local run = remuda.process.run
    remuda.process.run = function(request)
      if request.argv[1] == "codex" then
        return { code = 0, timed_out = false, stdout = "[]", stderr = "" }
      end
      return run(request)
    end
    remuda._butler_argv = {"/bin/sh", "-i"}
    remuda._butler_skip_relay = true
    remuda.exec("butler")
  ]])
  configure()
  T.eval([[remuda._butler_launch("fake", "reader")]])
  T.wait_until(function()
    return T.eval('return tostring(_inst("reader") ~= nil)') == "true"
  end, 5, "second Butler principal")

  local reply, dir = start_topic("normal")
  local started = remuda.clock()
  local read_inbox = ask("reader", "cheap", "butler_inbox", {})
  local cheap = read_inbox(2)
  T.ok(not cheap.isError, "second member's inbox did not respond")
  T.ok(remuda.clock() - started < 2000, "second member waited behind the template command")
  T.ok(read(dir .. "/completed") == nil, "the first request should still be pending")
  assert(remuda.fs.write_atomic(dir .. "/release", "ready"))
  T.eq(reply().isError, false)
  T.eq(read(dir .. "/completed"), "once")

  local retired, old_dir = start_topic("retired")
  T.eval('remuda.reload("butler"); remuda.reload("butler"); remuda.reload("butler")')
  local interrupted = retired()
  T.eq(interrupted.isError, true)
  T.ok(interrupted.content[1].text:find("outcome unknown", 1, true))
  T.eq(T.eval(hook_count), "1")
  T.eq(read(old_dir .. "/completed"), nil)

  configure()
  local rolled_back, failed_dir = start_topic("rolled-back")
  local source = assert(read(installed))
  local broken, count = source:gsub(
    '    capture_request_client%(%)\n    stop_legacy_matrix_relay%(%)',
    '    capture_request_client()\n    error("fixture failed after candidate startup")\n    stop_legacy_matrix_relay()'
  )
  T.eq(count, 1)
  assert(remuda.fs.write_atomic(installed, broken))
  local rollback = T.eval([[local ok, err = pcall(remuda.reload, "butler"); return tostring(ok) .. " " .. tostring(err)]])
  assert(remuda.fs.write_atomic(installed, source))
  T.ok(rollback:find("fixture failed after candidate startup", 1, true), rollback)
  interrupted = rolled_back()
  T.eq(interrupted.isError, true)
  T.ok(interrupted.content[1].text:find("outcome unknown", 1, true))
  T.eq(T.eval(hook_count), "1")
  T.eq(read(failed_dir .. "/completed"), nil)
  read_inbox = ask("reader", "after-rollback", "butler_inbox", {})
  cheap = read_inbox(2)
  T.ok(not cheap.isError, "rolled-back Butler could not serve existing member")

  configure()
  local timed, timeout_dir = start_topic("deadline")
  local timeout = timed(30)
  T.eq(timeout.isError, true)
  T.ok(timeout.content[1].text:find("deadline reached", 1, true))
  T.eq(read(timeout_dir .. "/completed"), nil)
end)
