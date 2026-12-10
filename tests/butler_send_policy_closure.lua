-- Run from the repository root: luajit tests/butler_send_policy_closure.lua
-- The common policy accepts only target+intent from a caller. Raw adapters are
-- private, and the genuine journal/current/outcome seams are bound once from
-- the live notice image; neither a forged attempt nor caller callbacks can run
-- the helper without crossing that reservation.
local root = "."
local calls = 0
local codec = { encode = function() return "{}" end,
  decode = function() return { outcome = "accepted_queue" } end }
local native = { mode = "native", kind = "opencode",
  path = "/private/tmp/fake/manifest.json", nonce = string.rep("ab", 16),
  row_id = "row-1", instance = "instance-1" }
local agent = { id = "member-id", kind = "opencode", instance_id = "instance-1",
  native = native }
remuda = { json = codec, _butler_notice = {},
  _butler_bus = { agents = { member = agent } },
  process = { run = function()
    calls = calls + 1
    return { code = 0, stdout = "{}", stderr = "" }
  end } }
local dispatch_module = assert(loadfile(root .. "/packages/butler/native_dispatch.lua"))()
local policy = assert(loadfile(root .. "/packages/butler/send_policy.lua"))()

-- The one-shot transport factory is consumed synchronously during policy
-- module initialization: no caller can take it after load, before any send.
assert(dispatch_module.install == nil, "the transport factory door is already closed")
local took, factory = pcall(function() return dispatch_module.install(policy) end)
assert(not took or factory == nil, "a later factory takeover yields no factory")

-- Raw constructors/adapters are not public, so a caller cannot obtain a send
-- handle nor substitute callbacks for the genuine journal authority.
assert(policy.construct == nil, "no public adapter constructor")
assert(policy.observe == nil and policy.decide == nil and policy.result == nil,
  "only typed admission and one-shot binding are public")
local function forged_attempt()
  return { ids = { "m1" }, request_id = "msg_forged",
    still_current = function() return true end,
    target = function() return {} end,
    text = "Butler message m1 arrived. Read it: MCP butler_inbox (or remuda butler inbox)" }
end
local forged = policy.send_message("member", { intent = "mail_notice",
  reserve = function() return forged_attempt() end,
  native_outcome = function() return true end,
  unavailable = function() end, resolve = function() return true end })
assert(forged == false and calls == 0, "caller seam callbacks never dispatch")

-- The notice image binds its genuine seam once; every later binding is refused.
local journal = { reserved = false, resolved = false, fail = false }
local seam = {
  blocked = function() return false end,
  unavailable = function() return false end,
  reserve = function()
    if journal.fail then return nil, "journal_full" end
    journal.reserved = true
    return { ids = { "m1" }, request_id = "msg_bound",
      text = "Butler message m1 arrived. Read it: MCP butler_inbox (or remuda butler inbox)",
      target = function() return { id = "row-1", instance_id = "instance-1" } end,
      still_current = function() return true end }
  end,
  native_outcome = function()
    assert(journal.reserved, "the journal reservation precedes the transport")
    journal.resolved = true
    return true
  end,
  resolve = function(sent)
    assert(journal.resolved, "the outcome seam follows the transport")
    return sent
  end,
}
assert(policy.bind(remuda._butler_notice, function(session)
  if session == "member" then return seam end
end) == true, "the current notice image binds once")
assert(policy.bind(remuda._butler_notice, function() end) == false,
  "a second binding is refused")
assert(policy.send_message("member", "mail_notice") == true,
  "the bound image reserves, dispatches and resolves")
assert(calls == 1 and journal.reserved and journal.resolved,
  "one helper call after the real reservation")

-- A journal failure is pre-write: zero helper invocations.
calls, journal.reserved, journal.resolved, journal.fail = 0, false, false, true
assert(policy.send_message("member", "mail_notice") == false,
  "a failed reservation refuses the notice")
assert(calls == 0 and not journal.resolved, "no helper without a reservation")

-- Inline content has one offer. Only the transport can choose the cap, and
-- every write follows the inbox reservation and a fresh readiness check.
agent.kind, native.kind, agent.session_name = "codex", "codex", "session-member"
remuda._codex_inline_version, remuda._codex_inline_helper = 1, "/fixture/remuda"
local row = { name = agent.session_name, id = native.row_id,
  instance_id = native.instance, alive = true, attached = false }
remuda.ls = function() return { row } end
remuda.capture = function() return "› " end
remuda._butler_composer_decision = function() return "EMPTY" end
codec.array = function(ids) return ids end
codec.encode = function(request)
  assert(request.message_ids[1] == "m1" and request.request_id == "msg_attempt")
  assert(request.text == "본문\n\nfooter" and request.instance == agent.instance_id)
  return "{}"
end
remuda.process.run = function(options)
  assert(options.argv[1] == "/fixture/remuda" and options.argv[2] == "_codex_inline")
  assert(options.timeout == 4)
  calls = calls + 1
  return { code = 0, stdout = "{}" }
end
local receiver = policy.inline_receiver
local function offer(expected_limit, reservation, named_sender)
  return receiver.offer("member", agent, "m1", function(limit)
    assert(limit == expected_limit)
    return "본문\n\nfooter", "full"
  end, function(text, mode)
    assert(text == "본문\n\nfooter" and mode == "full")
    if reservation then return reservation() end
    return "attempt"
  end, named_sender)
end
codec.decode = function() return { outcome = "presented" } end
assert(offer(512, function() return nil end) == "definitely_not_written" and calls == 0)
assert(offer(512, function()
  remuda._codex_inline_body_bytes = 2048
  return "attempt"
end) == "definitely_not_written" and calls == 0, "a capability change invalidates the reserved target")
assert(offer(2048) == "presented" and calls == 1)

assert(offer(2048, function()
  row.remote_input_disabled = true
  return "attempt"
end) == "definitely_not_written" and calls == 1)
row.remote_input_disabled = false

assert(offer(2048, function()
  native.generation = "replacement"
  return "attempt"
end) == "definitely_not_written" and calls == 1)
assert(offer(2048, function()
  remuda.butler.send_policy = {}
  return "attempt"
end) == "definitely_not_written" and calls == 1)
remuda.butler.send_policy = policy

codec.decode = function() return { outcome = "accepted_queue" } end
assert(offer(2048) == "uncertain" and calls == 2)
codec.decode = function() return { outcome = "definitely_not_written", reason = "busy" } end
assert(offer(2048) == "definitely_not_written" and calls == 3)

-- A live session can recover the same published binding on the next
-- bounded check. Metadata alone must neither write nor authorize another row.
local now, published, symlink, checks = 100, false, false, 0
remuda._butler_notice_clock = function() return now end
remuda.fs = {
  is_symlink = function() return symlink end,
  realpath = function()
    checks = checks + 1
    return published and native.path or nil
  end,
}
native.mode, native.reason = "disabled", "native_dead: binding_missing_after_startup"
assert(offer(2048) == "definitely_not_written" and checks == 1)
published, now = true, 101
assert(offer(2048) == "definitely_not_written" and checks == 1,
  "a missing binding is sampled at a bounded cadence")
row.id, now = "different-row", 102
assert(offer(2048) == "definitely_not_written" and native.mode == "disabled",
  "a publication for the wrong live row cannot recover an old binding")
row.id, symlink, now = native.row_id, true, 104
assert(offer(2048) == "definitely_not_written" and native.mode == "disabled",
  "a symlink is not a recoverable publication")
symlink, now = false, 106
assert(policy.native_available("member") == true and native.mode == "native",
  "notices and inline delivery can again choose the original binding")
assert(native.reason == nil and calls == 3, "checking publication does not send")
codec.decode = function() return { outcome = "presented" } end
assert(offer(2048) == "presented" and calls == 4)
native.mode, native.reason = "disabled", "native_dead: invalid_binding"
assert(policy.native_available("member") == false and offer(2048) == "definitely_not_written",
  "a binding rejected on identity or validation grounds cannot auto-recover")

local terminal_calls = 0
policy.bind_inline_terminal({take_inline_terminal = function()
  return function(alias, text, still_current)
    assert(alias == "member" and text == "본문\n\nfooter")
    if not still_current({recipient_id=agent.id, instance=row.instance_id, row_id=row.id}) then
      return "definitely_not_written"
    end
    terminal_calls = terminal_calls + 1
    return "submitted"
  end
end})
native.mode, native.reason = "native", nil
assert(offer(2048, nil, true) == "submitted" and terminal_calls == 1 and calls == 4,
  "an older native helper cannot relabel a schedule as an operator message")
remuda._codex_inline_named_senders = true
assert(offer(2048, nil, true) == "presented" and terminal_calls == 1 and calls == 5,
  "a compatible native helper receives the named sender inline")
row.attached = true
remuda.capture = function() error("the native queue must not inspect the pane") end
codec.decode = function() return {outcome = "queued"} end
assert(offer(2048, nil, true) == "queued" and terminal_calls == 1 and calls == 6,
  "the native queue handles active and attached panes independently of the terminal")

print("ok - policy admission is data-only and the bound journal seam gates the transport")
