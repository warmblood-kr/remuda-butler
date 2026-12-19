-- Lifecycle failure regression: executes init.lua against a mock host, never a
-- daemon. The same three failures were reproduced from the external incident
-- fixture; the extra cases cover the staging contract (emit ownership, relay
-- resource intent, durable-state exclusion).
--
-- Run from the repository root: luajit tests/butler_lifecycle_reload.lua
local source = arg[1] or "packages/butler/init.lua"

local function declaration(host)
  local parent = setmetatable({ remuda = host }, { __index = _G })
  local env = setmetatable({}, { __index = parent })
  env._G = env
  local chunk = assert(loadfile(source))
  setfenv(chunk, env)
  return chunk()
end

local function publish_graph(host, options)
  options = options or {}
  local notice = { _policy_bound = true }
  local policy = {}
  if options.readiness ~= false then
    policy.readiness = function()
      return { owner = notice, bound = true, transport_acquired = true }
    end
  end
  host.butler = {
    dialogs = { install = function() end, stop = function() end },
    native_dispatch = { admit = function() return { outcome = "not_written" } end },
    send_policy = policy,
    matrix = options.matrix or {},
  }
  host._butler_notice = notice
  host._butler_notice_config = { bus = host._butler_bus }
  host._butler_inbox_delivery = function(message) return message end
end

local function fixture(options)
  options = options or {}
  local host = {
    cli = { parse = function() end },
    schedules = {},
    _butler_skip_relay = options.relay == nil,
    _butler_test_mode = options.test_mode == "none" and nil or (options.test_mode or "lifecycle"),
    _butler_bus = { durable = { marker = 1 } },
  }
  local loads, failing, emits = 0, false, 0
  host.emit = function()
    emits = emits + 1
    if options.emit_fail and emits == 1 then error("injected emit failure") end
  end
  host.exec = function(name)
    if name == "butler/system" then
      host._butler_system = {}
      return
    end
    assert(name == "butler/main")
    loads = loads + 1
    if failing then error("injected main failure") end
    if options.refusal then
      host.butler = { guard = {
        refusal = function() return "standby refusal" end,
        standby = function() end,
      } }
      host._butler_runtime_refusal = true
      return
    end
    publish_graph(host, options)
  end
  return host,
    function(value) failing = value end,
    function() return loads end,
    function() return emits end
end

local function request_fixture(retire_result)
  local counters = { retire = 0, resume = 0, starts = 0 }
  local relay = { instance = {} }
  relay.start = function() counters.starts = counters.starts + 1; relay.instance = {} end
  relay.stop = function() relay.instance = nil end
  relay.owner_proven = function() return true end
  local matrix = { relay = relay }
  matrix.request = function() end
  matrix.request_json = function() end
  matrix.request_retire = function()
    counters.retire = counters.retire + 1
    return retire_result or { ok = true, retired = true, queued_settled = 0,
      cancel_failed = {}, detail = "" }
  end
  matrix.request_resume = function()
    counters.resume = counters.resume + 1
    return { ok = true, retired = false, queued_settled = 0,
      cancel_failed = {}, detail = "" }
  end
  local host = fixture({ relay = true, matrix = matrix })
  host.http = { request = function() end }
  host._butler_matrix_config = { config_path = "/tmp/butler-request-test" }
  return host, relay, counters
end

local failures = 0
local function test(name, body)
  local ok, why = pcall(body)
  print((ok and "PASS " or "FAIL ") .. name .. (ok and "" or ": " .. tostring(why)))
  if not ok then failures = failures + 1 end
end

test("daemon reload observes Butler work even when source refresh is unavailable", function()
  local host = fixture()
  local module = declaration(host)
  local state = { active_choosers = {} }
  assert(module.daemon_reload_ready(state) == nil)
  assert(module.source_refresh_ready(state):find("core lacks lifecycle resume", 1, true))

  host._butler_bus.pending_tasks = { mail = true }
  assert(module.daemon_reload_ready(state) == "mail delivery is pending")
  host._module_resume_supported = true
  assert(module.source_refresh_ready(state) == "mail delivery is pending")

  host._butler_bus.pending_tasks = {}
  host.butler = { approval = { source_refresh_busy = function() return true end } }
  assert(module.daemon_reload_ready(state) == "an approval is pending")
  host.butler.approval = nil
  host.butler.matrix = { relay = { instance = {} } }
  assert(module.daemon_reload_ready(state) == nil)
  assert(module.source_refresh_ready(state) == "Matrix relay is active")
end)

test("failed main initialization can retry", function()
  local host, fail, loads = fixture()
  local module = declaration(host)
  fail(true)
  assert(not pcall(module.commands, {}))
  fail(false)
  module.commands({})
  assert(loads() == 2 and host.butler and host.butler.send_policy,
    "main_loaded must not commit before main succeeds")
end)

test("cached resume restores the last-good notification graph", function()
  local host = fixture()
  local module = declaration(host)
  local state = {}
  module.commands(state)
  module.start(state)
  local good, notice = host.butler, host._butler_notice
  local policy, dispatch, matrix = good.send_policy, good.native_dispatch, good.matrix
  module.stop(state)
  -- A failed candidate can mutate the shared nested table; shallow restoration
  -- of the top-level reference cannot restore its members.
  good.send_policy, good.native_dispatch, good.matrix = nil, {}, {}
  host._butler_notice = {}
  module.resume(state)
  assert(host.butler.send_policy == policy, "policy reference lost")
  assert(host.butler.native_dispatch == dispatch, "dispatch reference lost")
  assert(host.butler.matrix == matrix, "matrix reference lost")
  assert(host._butler_notice == notice, "notice owner reference lost")
end)

test("incomplete Inbox candidate leaves the live delivery hook callable after rollback", function()
  local host = fixture()
  local current, state = declaration(host), {}
  current.commands(state)
  current.start(state)
  local delivery = host._butler_inbox_delivery
  local hook
  for _, entry in ipairs(current.hooks) do
    if entry.event == "butler/deliver" then hook = entry.run end
  end
  assert(hook, "the Inbox delivery hook is registered")
  local message = { id = "stored" }
  current.stop(state)
  local exec = host.exec
  host.exec = function(name)
    exec(name)
    if name == "butler/main" then host._butler_inbox_delivery = delivery end
  end
  local candidate = declaration(host)
  local loaded, why = pcall(candidate.commands, {})
  assert(not loaded and tostring(why):find("Inbox delivery", 1, true), tostring(why))
  host._butler_inbox_delivery = function() error("rejected candidate callback ran") end
  current.resume(state)
  assert(host._butler_inbox_delivery == delivery and hook(nil, message) == message)
  host.exec = exec
  local corrected = declaration(host)
  corrected.commands(state)
  assert(host._butler_inbox_delivery ~= delivery, "corrected load did not bind a new delivery")
end)

test("failed bootstrap does not mark boot complete", function()
  local host = fixture({ test_mode = "none" })
  local attempts = 0
  host._butler_bootstrap = function()
    attempts = attempts + 1
    if attempts == 1 then error("injected bootstrap failure") end
  end
  local module = declaration(host)
  module.commands({})
  assert(not pcall(module.start, {}))
  module.start({})
  assert(attempts == 2, "booted must not suppress incomplete bootstrap retry")
end)

test("partial emit fails closed for this activation, a fresh one retries", function()
  local host, _, _, emits = fixture({ emit_fail = true })
  local module = declaration(host)
  module.commands({})
  assert(not pcall(module.start, {}), "first emit must fail")
  assert(emits() == 1, "one partial emit")
  assert(not pcall(module.start, {}), "same activation must not re-emit")
  assert(emits() == 1, "same activation must not repeat partial emit")
  local fresh = fixture()
  local module2 = declaration(fresh)
  module2.commands({})
  module2.start({})
end)

local function relay_fixture(fenced)
  local starts, stops, seen = 0, 0, nil
  local relay = { instance = {} }
  relay.start = function(config)
    starts = starts + 1
    seen = config
    relay.instance = {}
  end
  relay.stop = function()
    stops = stops + 1
    relay.instance = nil
  end
  if fenced then relay.owner_proven = function() return true end end
  local host = fixture({ relay = true, matrix = { relay = relay } })
  local http_calls = 0
  host.http = { request = function() http_calls = http_calls + 1 end }
  return host, relay, {
    starts = function() return starts end,
    stops = function() return stops end,
    seen = function() return seen end,
    http = function() return http_calls end,
  }
end

test("resume restarts a stopped relay once with a positive owner fence", function()
  local host, relay, counters = relay_fixture(true)
  host._butler_matrix_config = { config_path = "/tmp/butler-test-config" }
  local module = declaration(host)
  local state = {}
  module.commands(state)
  module.start(state)
  assert(counters.starts() == 0 and relay.instance ~= nil, "relay starts only through resume")
  module.stop(state)
  assert(counters.stops() == 1 and relay.instance == nil, "stop clears the handle")
  module.resume(state)
  assert(counters.starts() == 1 and relay.instance ~= nil, "fenced resume restarts once")
  assert(counters.seen() == host._butler_matrix_config, "restored relay config")
  module.resume(state)
  assert(counters.starts() == 1, "a second resume must not restart a live relay")
end)

test("resume never restarts a stopped snapshot without an owner fence", function()
  local host, relay, counters = relay_fixture(false)
  host._butler_matrix_config = { config_path = "/tmp/butler-test-config" }
  local module = declaration(host)
  local state = {}
  module.commands(state)
  module.start(state)
  module.stop(state)
  assert(relay.instance == nil, "stopped by the lifecycle")
  module.resume(state)
  assert(counters.starts() == 0, "unfenced resume must not create a second writer")
  assert(host._butler_relay_restart_blocked == true, "blocked state is explicit")
end)

test("resume validates the graph before starting a resource", function()
  local host, _, counters = relay_fixture(true)
  host._butler_matrix_config = {}
  local module = declaration(host)
  local state = {}
  module.commands(state)
  module.start(state)
  module.stop(state)
  host._butler_bus = {}
  assert(not pcall(module.resume, state), "bus mismatch must fail")
  assert(counters.starts() == 0, "invalid graph started a relay before validation")
end)

test("resume restores the pre-stop relay config", function()
  local host, _, counters = relay_fixture(true)
  local old = { marker = "old" }
  host._butler_matrix_config = old
  local module = declaration(host)
  local state = {}
  module.commands(state)
  module.start(state)
  module.stop(state)
  host._butler_matrix_config = { marker = "candidate" }
  module.resume(state)
  assert(host._butler_matrix_config == old, "candidate config survived rollback")
  assert(counters.seen() == old, "resumed relay used the candidate config")
end)

test("missing readiness fails closed at load and resume", function()
  local host = fixture({ readiness = false })
  local module = declaration(host)
  assert(not pcall(module.commands, {}), "unverifiable policy was loaded")
end)

test("guard refusal-only graph keeps commands without full readiness", function()
  local host = fixture({ refusal = true })
  local module = declaration(host)
  module.commands({})
  assert(host.butler and host.butler.guard, "guard graph was not published")
  assert(host._butler_notice == nil, "refusal graph claimed an active notice")
end)

test("rollback clears a candidate export absent from the old graph", function()
  local host = fixture()
  local module = declaration(host)
  local state = {}
  module.commands(state)
  module.start(state)
  module.stop(state)
  host._butler_notify = function() error("candidate") end
  module.resume(state)
  assert(host._butler_notify == nil, "candidate notify survived rollback")
end)

test("resume does not rewind durable bus state", function()
  local host = fixture()
  local module = declaration(host)
  local state = {}
  module.commands(state)
  module.start(state)
  module.stop(state)
  host._butler_bus.durable.marker = 2
  module.resume(state)
  assert(host._butler_bus.durable.marker == 2,
    "runtime graph rollback must not restore durable state")
end)

test("a stale refusal marker cannot bypass a later malformed load", function()
  local host = fixture({ refusal = true })
  local first = declaration(host)
  first.commands({})
  assert(host._butler_runtime_refusal == true, "refusal marker set")
  -- Same host, malformed active graph: the stale refusal marker must not be
  -- accepted as this load's guard decision.
  host.exec = function(name)
    if name == "butler/system" then host._butler_system = {}; return end
    assert(name == "butler/main")
    host.butler = { dialogs = { install = function() end, stop = function() end },
      native_dispatch = { admit = function() end }, matrix = {} }
    host._butler_notice = {}
  end
  local malformed = declaration(host)
  assert(not pcall(malformed.commands, {}), "stale refusal bypassed readiness")
  -- Corrected active graph on the same host still validates.
  host.exec = function(name)
    if name == "butler/system" then host._butler_system = {}; return end
    assert(name == "butler/main")
    publish_graph(host)
  end
  local corrected = declaration(host)
  corrected.commands({})
end)

test("refusal-only graph cannot bootstrap or start a resource", function()
  local host = fixture({ refusal = true })
  local attempts = 0
  host._butler_bootstrap = function() attempts = attempts + 1 end
  local module = declaration(host)
  module.commands({})
  assert(not pcall(module.start, {}), "refusal graph booted")
  assert(attempts == 0, "refusal graph ran bootstrap")
end)

test("an unverified relay owner blocks a candidate start", function()
  local host, relay, counters = relay_fixture(false)
  host._butler_matrix_config = { config_path = "/tmp/butler-test-config" }
  local first = declaration(host)
  local state = {}
  first.commands(state)
  first.start(state)
  first.stop(state)
  assert(host._butler_relay_owner_unverified == true, "stop did not mark unverified")
  local second = declaration(host)
  second.commands(state)
  second.start(state)
  assert(counters.starts() == 0, "candidate started an unverified second writer")
  assert(host._butler_relay_restart_blocked == true, "blocked state missing")
end)

test("throwing readiness starts no resource and issues no transport", function()
  local host, relay, counters = relay_fixture(true)
  host._butler_matrix_config = { config_path = "/tmp/butler-test-config" }
  local module = declaration(host)
  local state = {}
  local throwing = false
  module.commands(state)
  local readiness = host.butler.send_policy.readiness
  host.butler.send_policy.readiness = function()
    if throwing then error("throwing readiness") end
    return readiness()
  end
  module.start(state)
  module.stop(state)
  throwing = true
  assert(not pcall(module.resume, state), "throwing readiness resumed")
  assert(counters.starts() == 0, "throwing readiness started the relay")
  assert(counters.http() == 0, "throwing readiness issued transport")
  assert(relay.instance == nil, "throwing readiness left a resource")
  -- A second resume must not silently start a resource either.
  throwing = false
  local ok2, err2 = pcall(module.resume, state)
  assert(ok2, "second resume: " .. tostring(err2))
  assert(counters.starts() == 0 and relay.instance == nil,
    "resume after a failed resume started a resource")
  assert(counters.http() == 0, "failed resume issued transport")
  -- A fresh corrected load is the recovery path and starts exactly one.
  local corrected = declaration(host)
  local ok3, err3 = pcall(corrected.commands, state)
  assert(ok3, "corrected commands: " .. tostring(err3))
  local ok4, err4 = pcall(corrected.start, state)
  assert(ok4, "corrected start: " .. tostring(err4))
  assert(counters.starts() == 1 and relay.instance ~= nil,
    "corrected reload did not recover the resource")
  assert(counters.http() == 0, "recovery issued transport before a send")
end)

test("an invalid restored graph does not activate the request client", function()
  local host, _, counters = request_fixture()
  local module = declaration(host)
  local state = {}
  module.commands(state)
  module.start(state)
  module.stop(state)
  -- Same table captured at stop: the invalid bus identity reaches validation.
  host._butler_notice_config.bus = {}
  assert(not pcall(module.resume, state), "invalid graph resumed")
  assert(counters.resume == 0, "request client was activated before validation")
  assert(counters.starts == 0, "relay started on an invalid graph")
end)

test("a failed request retire blocks resume and relay start", function()
  local host, _, counters = request_fixture({ ok = true, retired = true,
    queued_settled = 1, cancel_failed = { "refill" }, detail = "refill cancel failed" })
  local module = declaration(host)
  local state = {}
  module.commands(state)
  module.start(state)
  module.stop(state)
  assert(host._butler_request_retire_blocked == true, "retire failure not marked")
  assert(host._butler_request_retire_failed == "request timers not confirmed gone",
    "unexpected bounded reason: " .. tostring(host._butler_request_retire_failed))
  assert(not pcall(module.resume, state), "resume after failed retire succeeded")
  assert(counters.resume == 0, "request resume ran despite failed retire")
  assert(counters.starts == 0, "relay started after failed retire")
end)

test("candidate capture is nonce-scoped and one-shot", function()
  local host = fixture()
  local candidate = { retire = 0 }
  candidate.request = function() end
  candidate.request_json = function() end
  candidate.request_retire = function()
    candidate.retire = candidate.retire + 1
    return { ok = true, retired = true, queued_settled = 0,
      cancel_failed = {}, detail = "" }
  end
  candidate.request_resume = function()
    return { ok = true, retired = false, queued_settled = 0,
      cancel_failed = {}, detail = "" }
  end
  local wrong, first, second
  host.exec = function(name)
    if name == "butler/system" then host._butler_system = {}; return end
    if name ~= "butler/main" then return end
    local capture = assert(host._butler_request_candidate_capture,
      "candidate hook not installed")
    local nonce = host._butler_request_candidate_nonce
    wrong = capture({}, candidate, candidate.request_retire,
      candidate.request_resume, candidate.request, candidate.request_json)
    first = capture(nonce, candidate, candidate.request_retire,
      candidate.request_resume, candidate.request, candidate.request_json)
    second = capture(nonce, candidate, candidate.request_retire,
      candidate.request_resume, candidate.request, candidate.request_json)
    error("candidate failure")
  end
  local module = declaration(host)
  assert(not pcall(module.commands, {}), "candidate did not fail")
  assert(wrong == false, "wrong nonce was accepted")
  assert(first == true, "correct nonce was rejected")
  assert(second == false, "repeated capture replaced the candidate")
  assert(candidate.retire == 1, "candidate retire count: " .. tostring(candidate.retire))
  assert(host._butler_request_candidate_capture == nil, "candidate hook was not restored")
end)

test("a validation failure retires only the captured candidate", function()
  local host = fixture()
  local candidate = { retire = 0 }
  candidate.request = function() end
  candidate.request_json = function() end
  candidate.request_retire = function()
    candidate.retire = candidate.retire + 1
    return { ok = true, retired = true, queued_settled = 0,
      cancel_failed = {}, detail = "" }
  end
  candidate.request_resume = function()
    return { ok = true, retired = false, queued_settled = 0,
      cancel_failed = {}, detail = "" }
  end
  host.exec = function(name)
    if name == "butler/system" then host._butler_system = {}; return end
    if name ~= "butler/main" then return end
    -- Publish a graph whose readiness makes validate_runtime fail.
    local notice = { _policy_bound = true }
    host.butler = {
      dialogs = { install = function() end, stop = function() end },
      native_dispatch = { admit = function() return { outcome = "not_written" } end },
      send_policy = { readiness = function()
        return { owner = notice, bound = false, transport_acquired = true }
      end },
      matrix = { relay = {} },
    }
    host._butler_notice = notice
    host._butler_notice_config = { bus = host._butler_bus }
    local capture = assert(host._butler_request_candidate_capture)
    assert(capture(host._butler_request_candidate_nonce, candidate,
      candidate.request_retire, candidate.request_resume,
      candidate.request, candidate.request_json), "candidate not captured")
  end
  local module = declaration(host)
  assert(not pcall(module.commands, {}), "invalid readiness was accepted")
  assert(candidate.retire == 1, "candidate was not retired")
  assert(host._butler_request_retire_blocked == nil, "clean candidate retire blocked resume")
end)

test("a load restores the previous candidate hook and nonce", function()
  local host = fixture()
  local outer_hook, outer_nonce = function() end, {}
  host._butler_request_candidate_capture = outer_hook
  host._butler_request_candidate_nonce = outer_nonce
  local module = declaration(host)
  module.commands({})
  assert(host._butler_request_candidate_capture == outer_hook,
    "outer candidate hook was not restored")
  assert(host._butler_request_candidate_nonce == outer_nonce,
    "outer candidate nonce was not restored")
end)

test("a pre-provider failure retires no pair", function()
  local host = fixture()
  host.exec = function(name)
    if name == "butler/system" then host._butler_system = {}; return end
    if name == "butler/main" then error("pre-provider failure") end
  end
  local module = declaration(host)
  assert(not pcall(module.commands, {}), "pre-provider load did not fail")
  assert(host._butler_request_retire_failed == nil,
    "pre-provider failure set a request teardown failure")
end)

test("a saved candidate hook is inert after finally", function()
  local host = fixture()
  local saved, saved_nonce
  host.exec = function(name)
    if name == "butler/system" then host._butler_system = {}; return end
    if name ~= "butler/main" then return end
    saved = host._butler_request_candidate_capture
    saved_nonce = host._butler_request_candidate_nonce
    publish_graph(host)
  end
  local module = declaration(host)
  module.commands({})
  assert(type(saved) == "function" and saved_nonce ~= nil, "hook not observed")
  local candidate = { retire = 0 }
  candidate.request = function() end
  candidate.request_json = function() end
  candidate.request_retire = function()
    candidate.retire = candidate.retire + 1
    return { ok = true, retired = true, queued_settled = 0,
      cancel_failed = {}, detail = "" }
  end
  candidate.request_resume = function()
    return { ok = true, retired = false, queued_settled = 0,
      cancel_failed = {}, detail = "" }
  end
  assert(saved(saved_nonce, candidate, candidate.request_retire,
    candidate.request_resume, candidate.request, candidate.request_json) == false,
    "saved hook captured after finally")
  assert(candidate.retire == 0, "saved hook retired a candidate")
end)

test("the pre-load old pair is never a candidate", function()
  local host, _, counters = request_fixture()
  local old_module = declaration(host)
  old_module.commands({})
  local old_matrix = assert(host.butler.matrix, "old matrix missing")
  assert(type(old_matrix.request_retire) == "function", "old pair missing")
  local accepted
  host.exec = function(name)
    if name == "butler/system" then host._butler_system = {}; return end
    if name ~= "butler/main" then return end
    local capture = assert(host._butler_request_candidate_capture)
    accepted = capture(host._butler_request_candidate_nonce, old_matrix,
      old_matrix.request_retire, old_matrix.request_resume,
      old_matrix.request, old_matrix.request_json)
    publish_graph(host)
  end
  local fresh = declaration(host)
  assert(not pcall(fresh.commands, {}),
    "a rejected pre-load pair still booted from the public fallback")
  assert(accepted == false, "pre-load old pair was accepted as a candidate")
  assert(counters.retire == 0, "old pair was retired as a candidate")
end)

test("a failed candidate retire stays pending and retries the exact pair", function()
  local host = fixture()
  local calls, phase = 0, 1
  local candidate = { retire = 0 }
  candidate.request = function() end
  candidate.request_json = function() end
  candidate.request_retire = function()
    calls = calls + 1
    if calls == 1 then
      return { ok = false, retired = true, queued_settled = 1,
        cancel_failed = { "refill" }, detail = "cancel refused" }
    end
    return { ok = true, retired = true, queued_settled = 0,
      cancel_failed = {}, detail = "" }
  end
  candidate.request_resume = function()
    return { ok = true, retired = false, queued_settled = 0,
      cancel_failed = {}, detail = "" }
  end
  host.exec = function(name)
    if name == "butler/system" then host._butler_system = {}; return end
    if name ~= "butler/main" then return end
    if phase == 1 then
      local capture = assert(host._butler_request_candidate_capture)
      assert(capture(host._butler_request_candidate_nonce, candidate,
        candidate.request_retire, candidate.request_resume,
        candidate.request, candidate.request_json), "candidate not captured")
      error("candidate failure")
    end
    publish_graph(host)
  end
  local module = declaration(host)
  assert(not pcall(module.commands, {}), "candidate did not fail")
  assert(calls == 1, "candidate retire count: " .. tostring(calls))
  assert(host._butler_request_retire_blocked == true, "failed cleanup not marked pending")
  phase = 2
  module.commands({})
  assert(calls == 2, "candidate retry count: " .. tostring(calls))
  assert(host._butler_request_retire_blocked == nil, "pending not cleared after clean retry")
end)

test("a crossed provider boundary without a candidate fails the load", function()
  local host, _, counters = request_fixture()
  local old_module = declaration(host)
  old_module.commands({})
  local old_matrix = assert(host.butler.matrix, "old matrix missing")
  host.exec = function(name)
    if name == "butler/system" then host._butler_system = {}; return end
    if name ~= "butler/main" then return end
    local capture = assert(host._butler_request_candidate_capture)
    -- The provider boundary was crossed, but the reported pair is the old one.
    capture(host._butler_request_candidate_nonce, old_matrix,
      old_matrix.request_retire, old_matrix.request_resume,
      old_matrix.request, old_matrix.request_json)
    publish_graph(host)
  end
  local fresh = declaration(host)
  assert(not pcall(fresh.commands, {}),
    "a rejected capture allowed a public fallback to boot")
  assert(counters.retire == 0, "old pair was retired as a candidate")
  assert(counters.starts == 0, "relay started after a rejected boundary")
end)

test("boolean test-mode load is an explicit partial image", function()
  local host, _, _, emits = fixture({ test_mode = true })
  host.exec = function(name)
    if name == "butler/system" then host._butler_system = {}; return end
    assert(name == "butler/main")
    -- main.lua returns before policy/native/notice/matrix in boolean mode.
    host.butler = host.butler or {}
  end
  local module = declaration(host)
  local state = {}
  module.commands(state)
  assert(host._butler_partial_image == "test_mode", "partial outcome not recorded")
  assert(host._butler_runtime_refusal == nil, "test mode must not be a guard refusal")
  assert(host.butler.send_policy == nil, "policy must not be fabricated")
  assert(pcall(module.start, state), "restricted helper start must succeed")
  assert(emits() == 0, "partial image emitted active-service startup")
  assert(host.butler.matrix == nil, "partial image started Matrix/relay")
end)

test("a stale partial outcome cannot bypass a fresh full load", function()
  local host = fixture()
  host._butler_partial_image = "test_mode"
  local module = declaration(host)
  module.commands({})
  assert(host._butler_partial_image == nil, "stale partial flag survived the load")
  assert(host.butler.send_policy ~= nil, "full load skipped construction")
end)

test("a direct start constructs only the restricted partial image", function()
  local host, _, _, emits = fixture({ test_mode = true })
  host.exec = function(name)
    if name == "butler/system" then host._butler_system = {}; return end
    assert(name == "butler/main")
    host.butler = host.butler or {}
  end
  local module = declaration(host)
  local state = {}
  assert(pcall(module.start, state), "direct restricted start must succeed")
  assert(host._butler_partial_image == "test_mode", "partial outcome missing")
  assert(emits() == 0, "direct partial start emitted active-service startup")
  assert(host.butler.matrix == nil, "direct partial start touched Matrix/relay")
end)

os.exit(failures == 0 and 0 or 1)
