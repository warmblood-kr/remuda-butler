-- Real SQLite; the Node boundary supplies the paired caller in the PTY smoke.
local config = remuda._butler_operator_mail_config
local mail, db = config.mail, config.simple.db
local owner = remuda._butler_operator_inbox.configured_owner()
local agent = assert(remuda._butler_bus.agents.butler)
local peer, origin = 'SHA256:' .. ('T'):rep(43), 'SHA256:' .. ('S'):rep(43)
local run = remuda._butler_operator_mail

local original = run({kind='send', session=agent.session_name,
  instance_id=agent.instance_id, text='Original body', subject='Original subject'}).message_id
local initial = remuda.json.encode(assert(mail.operator_message(owner.id, original)))
local function counts()
  local result = {}
  for _, name in ipairs({'simple_messages','simple_inbox','operator_requests',
      'peer_group_outbox','read_receipt_intents'}) do
    local rows = db:query('SELECT count(*) AS n FROM ' .. name)
    result[#result + 1] = rows and rows[1].n or 'absent'
  end
  return table.concat(result, ',')
end

local request = {kind='forward', message_id=original, text='A note', request_id='forward-proof',
  recipients={{session=agent.session_name, instance_id=agent.instance_id, role='to'}}}
local before = counts()
local confirm = assert(remuda._butler_group_mail.confirm_forward, 'missing read-only Forward confirmation')
assert(not confirm(owner, request, origin) and counts() == before, 'absent confirmation wrote state')
local id = run(request).message_id
local after = counts()
assert(after ~= before and run(request).message_id == id and counts() == after)
assert(remuda.json.encode(assert(mail.operator_message(owner.id, original))) == initial)
assert(confirm(owner, request, origin) == id and counts() == after)
request.text = 'Different note'
assert(not confirm(owner, request, origin))
request.text, request.recipients[1].role = 'A note', 'cc'
assert(not confirm(owner, request, origin))
request.recipients[1].role, request.recipients[1].node = 'to', peer
assert(not confirm(owner, request, origin))
assert(counts() == after and remuda.json.encode(assert(mail.operator_message(owner.id, original))) == initial)
return 'Forward read-only confirmation passed'
