local phase = ...
local review = "review the result document"
local scratch = os.getenv("XDG_DATA_HOME") .. "/.."
if phase == "boot" then
  remuda._butler_argv = {"/bin/sh", scratch .. "/member.sh", os.getenv("TASK_HANDOFF_TEST_BIN"), "bth", scratch}
  remuda._butler_skip_relay = true
  remuda._butler_readiness_timeout = 1
  return remuda.exec("butler")
end

local bus = assert(remuda._butler_bus)
local mail = assert(remuda._butler_mail)
local sqlite = assert(remuda._butler_simple_inbox)
local operator = os.getenv("REMUDA_BUTLER_OPERATOR_MAILBOX_ID")
local function message_id(output)
  return assert(output:match("^queued (%S+)"), output)
end
local function assignment()
  local file = assert(io.open(os.getenv("XDG_DATA_HOME") .. "/../assignment", "r"))
  local root, continued = file:read("*l", "*l")
  file:close()
  return root, continued
end

if phase == "launch" then
  remuda._butler_agent_builders.codex = function()
    -- Drain inline PTY input across reload without replying or acknowledging mail.
    return {"/bin/sh", "-c", [[stty raw -echo && exec perl -e 'alarm 150; 1 while sysread(STDIN, $buf, 4096)']]}
  end
  remuda.butler.project_home(os.getenv("XDG_DATA_HOME") .. "/projects")
  remuda._butler_topic_delegate("alice", "Alice's private native Task", nil, "codex", "butler")
  return remuda._butler_launch("codex", "bob", nil, "butler")
end
if phase == "selected" then
  local alice, bob = bus.agents.alice, bus.agents.bob
  assert(alice and alice.instance_id, "Alice is not a bound session")
  local instance = assert(bob and bob.instance_id, "Bob is not a bound session")
  return instance
end
if phase == "block" then
  return assert(sqlite.db:exec([[CREATE TEMP TRIGGER fail_task_handoff BEFORE INSERT ON simple_inbox
    WHEN NEW.body = 'review the result document' BEGIN
      SELECT RAISE(ABORT, 'test handoff commit failure');
    END]], {}))
end
if phase == "unblock" then
  assert(not mail.operator_request(operator, "assignment-1"))
  return assert(sqlite.db:exec("DROP TRIGGER fail_task_handoff", {}))
end

local function read_receipt(name)
  local file = assert(io.open(scratch .. "/" .. name, "r"))
  local raw = file:read("*a")
  file:close()
  return remuda.json.decode(raw)
end

if phase == "receipt" then
  local receipt = read_receipt("receipt")
  assert(receipt.inbox == "committed" and receipt.message_id and receipt.assignment_message_id)
  local bob = bus.agents.bob
  assert(receipt.recipient.id == bob.id and receipt.recipient.session == bob.session_name)
  assert(receipt.recipient.instance_id == bob.instance_id)
  assert(receipt.delivery == nil and receipt.execution == nil)
  local copy = assert(mail.operator_message(operator, receipt.message_id))
  local envelope = remuda.json.decode(copy.envelope)
  assert(envelope.in_reply_to == receipt.assignment_message_id)
  return receipt.message_id
end
if phase == "receipt_replay" then
  local first, replay = read_receipt("receipt"), read_receipt("replayed-receipt")
  for _, field in ipairs({"inbox", "message_id", "assignment_message_id"}) do
    assert(first[field] == replay[field], field)
  end
  for _, field in ipairs({"id", "session", "instance_id"}) do
    assert(first.recipient[field] == replay.recipient[field], field)
  end
  return "same committed receipt after the recipient session ended"
end

local root, continued = assignment()
local alice, bob, lead = bus.agents.alice, bus.agents.bob, bus.agents.butler
local run = assert(remuda._butler_operator_mail)
if phase == "verify" then
  local brief = assert(mail.operator_message(alice.id, root))
  assert(brief.body == "original operator brief")
  assert(not mail.operator_message(bob.id, root))
  assert(not mail.operator_message(alice.id, continued))

  local handoff = assert(mail.operator_message(bob.id, continued))
  local envelope = remuda.json.decode(handoff.envelope)
  assert(handoff.body == review and envelope.subject == "Task handoff")
  assert(envelope.in_reply_to == root and envelope.references[1] == root)
  assert(envelope.to[1].id == bob.id and envelope.to[1].instance_id == bob.instance_id)
  assert(assert(mail.operator_message(operator, continued)).is_read == 1)
  assert(mail.is_unread(bob.id, continued) and mail.is_unread(alice.id, root))

  local private_id
  local rows = assert(mail.operator_page(alice.id, nil, nil, 20))
  for _, item in ipairs(rows) do
    if item.body == "Alice's private native Task" then private_id = item.message_id end
  end
  assert(private_id and assert(mail.operator_message(lead.id, private_id)).is_read == 1)
  assert(not mail.operator_message(operator, private_id) and not mail.operator_message(bob.id, private_id))
  local ok, why = pcall(remuda._butler_operator_inbox.cli_task_handoff, {
    kind="task_handoff", message_id=private_id, session="bob", instance_id=bob.instance_id,
    text=review, request_id="unauthorized-root",
  })
  assert(not ok and tostring(why):find("assignment you sent", 1, true), tostring(why))
  local refused, reply_error = pcall(remuda._butler_reply, "bob", root, "unentitled reply")
  assert(not refused and tostring(reply_error):find("not delivered", 1, true), tostring(reply_error))
  local denied, read_error = pcall(remuda._butler_inbox_message, bob.id, root)
  assert(not denied or not tostring(read_error):find("original operator brief", 1, true))

  assert(message_id(remuda._butler_reply("bob", continued, "Bob result")))
  assert(message_id(remuda._butler_reply("alice", root, "Alice late result")))
  local bob_thread = assert(mail.operator_page(bob.id, nil, nil, 20, root))
  for _, item in ipairs(bob_thread) do
    assert(item.message_id ~= root and item.body ~= "Alice late result")
  end
  return "Bob can reply to the handoff while Alice's original and late result stay private"
end
if phase == "lead_handoff" then
  -- Use the pre-change native representation (recipient copy only).
  local old = assert(mail.queue({id=lead.id, alias="butler", session="butler", host="local"},
    {id=alice.id, alias="alice", session="alice", host="local"}, "historical original", "Task"))
  assert(not mail.operator_message(lead.id, old.id))
  local file = assert(io.open(scratch .. "/member-assignment", "w"))
  file:write(old.id, "\n", bob.instance_id, "\n")
  file:close()
  return remuda.send("butler", "test-handoff")
end
if phase == "lead_result" then
  local file = assert(io.open(scratch .. "/member-result"))
  local handoff_id = message_id(file:read("*a"))
  file:close()
  local copy = assert(mail.operator_message(lead.id, handoff_id))
  assert(copy.body == "lead-selected instructions" and copy.is_read == 1)
  local envelope = remuda.json.decode(copy.envelope)
  assert(envelope.from.id == lead.id and envelope.to[1].id == bob.id)
  local committed = assert(mail.operator_message(alice.id, envelope.in_reply_to))
  assert(committed.body == "historical original" and not mail.operator_message(bob.id, envelope.in_reply_to))
  return "registered lead can hand off a historical Task without granting access to its original"
end
if phase == "reopened" then
  local archive = run({kind="history", thread_id=root})
  local initial, assigned, b_result, a_result = table.unpack(archive.messages)
  assert(#archive.messages == 4 and initial.message_id == root and assigned.message_id == continued)
  assert(b_result.in_reply_to == continued and b_result.from.id == bob.id and b_result.text == "Bob result")
  assert(a_result.in_reply_to == root and a_result.from.id == alice.id and a_result.text == "Alice late result")
  for _, item in ipairs(archive.messages) do assert(item.thread_id == root) end
  return "operator Conversation reopened the original, interleaved results and distinct authors"
end
error("unexpected fixture phase " .. tostring(phase))
