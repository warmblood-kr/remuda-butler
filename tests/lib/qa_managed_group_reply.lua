-- Real SQLite + existing managed writer. Simulate peer transport at the acknowledgement boundary.
local mail = assert(remuda._butler_mail)
local cfg = assert(remuda._butler_managed_threads_config)
local managed = assert(remuda._butler_managed_threads)
local operator = remuda._butler_operator_inbox.configured_owner()
local peer, store, db = cfg.peer, cfg.simple.store, cfg.simple.db
local self, other = 'SHA256:' .. ('P'):rep(43), 'SHA256:' .. ('Q'):rep(43)
local saved_nodes, saved_validate = remuda.cluster.nodes, remuda.cluster._peer_inbox_validate
remuda.cluster.nodes = function() return {{fingerprint=self,self=true},{fingerprint=other}} end
remuda.cluster._peer_inbox_validate = function() return true end

local kept = assert(remuda._butler_bus.agents.butler)
local active = {node=self, kind='session', session=kept.session_name, id=kept.id, instance_id=kept.instance_id}
local removed = {node=self, kind='session', session='historical', id=mail.new_message_id(), instance_id='old'}
local pending = {node=other, kind='session', session='invitee', instance_id='new'}
local accepted = mail.new_message_id()
local root_id, invite_id = mail.new_message_id(), mail.new_message_id()
local scope = self .. '/' .. root_id
local state = cfg.membership.new(peer.wire_address(operator,self), {active,pending})
state.members[3].pending = invite_id
local function item(pin)
  return {address=peer.local_address(pin,self), role='to', deliver=false}
end
local root = assert(mail.queue_logical(operator, {item(active),item(removed)}, 'Historical audience',
  {id=root_id, thread_scope=scope, thread_view=root_id, subject='Managed group'}))
assert(mail.queue_logical(operator, {item(pending)}, 'Pending invitation', {
  id=invite_id, subject='Invite', jobs={{node=other,payload='isolated fixture'}},
  thread_head={scope=scope, previous_revision=0, state=remuda.json.encode(state)},
}))
local function snapshot()
  local counts = {}
  for _, table_name in ipairs({'simple_messages','simple_inbox','operator_requests',
      'peer_group_outbox','peer_thread_command_outbox','read_receipt_intents'}) do
    local rows = db:query('SELECT count(*) AS n FROM ' .. table_name)
    counts[#counts+1] = rows and rows[1].n or 'absent'
  end
  return table.concat(counts, ',')
end
local function acknowledge()
  assert(store.finish_peer_group(db,invite_id,other,remuda.json.encode({recipients={{
    session=pending.session, instance_id=pending.instance_id, status='accepted', recipient_id=accepted,
  }}})))
  assert(assert(store.managed_thread(db,scope)).revision==1)
end
local target = {source=self, operator_id=operator.id, thread_id=root.id, message_id=root.id}
local function call(mode, audience, id, text, selected)
  local result = managed.guarded_reply(operator, selected or target, {
    mode=mode, audience=audience, text=text or 'Approved reply',
  }, id)
  return result
end
local newcomer = {node=other, session='newcomer', instance_id='newcomer-instance', role='to'}
local function admit(mode, audience, id, recipient)
  return managed.guarded_reply(operator,target,{
    mode='admit',recipient=recipient or newcomer,
    intent={mode=mode,audience=audience,text='Invite a new participant'},
  },id)
end
local original_admit = assert(admit('prepare').audience, 'admission must prepare a reviewed audience')
local before=snapshot()
local commands_before=assert(db:query('SELECT count(*) AS n FROM peer_thread_command_outbox'))[1].n
local prior=call('prepare').audience
assert(prior and snapshot()==before, 'Prepare wrote data')
-- Simulate an ACK committing after projection, immediately before the existing
-- transaction starts. An extra check outside that transaction would miss it.
local deliver, intervened = store.deliver_logical, false
store.deliver_logical = function(...)
  intervened = true
  acknowledge()
  return deliver(...)
end
local raced = call('submit',prior,'racing-audience')
store.deliver_logical = deliver
assert(intervened and raced.group=='stale' and snapshot()==before)
local stale_admission=admit('submit',original_admit,'stale-admission')
assert(stale_admission.admission=='stale' and snapshot()==before)
assert(admit('confirm',original_admit,'stale-admission').admission=='unconfirmed')
local fresh=call('prepare').audience
assert(fresh and fresh~=prior and snapshot()==before)
assert(call('submit',prior,'stale-audience').group=='stale' and snapshot()==before)
assert(call('confirm',prior,'stale-audience').group=='unconfirmed' and snapshot()==before)
assert(call('prepare',nil,nil,nil,{source=other,operator_id=operator.id,thread_id=root.id,message_id=root.id}).group=='read_only')
assert(db:exec([[CREATE TEMP TRIGGER reject_guarded_fanout BEFORE INSERT ON peer_group_outbox
  BEGIN SELECT RAISE(ABORT,'fixture rollback'); END]]))
assert(call('submit',fresh,'failed-fanout').group=='unconfirmed' and snapshot()==before)
assert(call('confirm',fresh,'failed-fanout').group=='unconfirmed' and snapshot()==before)
assert(db:exec('DROP TRIGGER reject_guarded_fanout'))
local sent=call('submit',fresh,'fresh-audience').message_id
assert(sent and mail.operator_message(active.id,sent) and not mail.operator_message(removed.id,sent))
local fanout=assert(db:query('SELECT node,payload FROM peer_group_outbox WHERE message_id=?',{sent}))
assert(#fanout==1 and fanout[1].node==other)
local pins=remuda.json.decode(fanout[1].payload).recipients
local delivered={}
for _, pin in ipairs(pins) do delivered[pin.session]=pin.id end
assert(#pins==2 and delivered[active.session]==active.id and delivered[pending.session]==accepted)
assert(assert(db:query('SELECT count(*) AS n FROM peer_thread_command_outbox'))[1].n==commands_before)
local after=snapshot()
assert(call('submit',fresh,'fresh-audience').message_id==sent and snapshot()==after)
assert(call('confirm',fresh,'fresh-audience').message_id==sent and snapshot()==after)
assert(call('confirm',fresh,'fresh-audience','Different body').group=='unconfirmed')
assert(call('confirm',prior,'fresh-audience').group=='unconfirmed' and snapshot()==after)
managed.remove(operator,{message_id=root.id,recipient=active,revision=1})
assert(call('confirm',fresh,'fresh-audience').message_id==sent, 'Later membership invalidated committed intent')
local wrong_operator = {source=self, operator_id=removed.id, thread_id=root.id, message_id=root.id}
assert(call('confirm',fresh,'fresh-audience',nil,wrong_operator).group=='read_only')
local remote_id = mail.new_message_id()
assert(mail.queue_logical(operator,{item(active)},'Replica', {
  id=remote_id, thread_scope=other..'/'..remote_id, thread_view=remote_id, subject='Replica',
}))
local replica = {source=self,operator_id=operator.id,thread_id=remote_id,message_id=remote_id}
local after_replica=snapshot()
assert(call('prepare',nil,nil,nil,replica).group=='read_only')
assert(call('submit',fresh,'replica',nil,replica).group=='read_only' and snapshot()==after_replica)
local admission = assert(admit('prepare').audience)
local invitation = admit('submit',admission,'one-exact-admission')
assert(invitation.admission=='confirmed' and invitation.message_id)
local id = invitation.message_id
local committed_head = assert(store.managed_thread(db,scope))
assert(committed_head.revision==3)
local invited
for _, item in ipairs(remuda.json.decode(committed_head.state).members) do
  if item.address.session==newcomer.session then invited=item end
end
assert(invited and invited.pending==id and invited.address.instance_id==newcomer.instance_id)
local committed = snapshot()
assert(admit('confirm',admission,'one-exact-admission').message_id==id)
assert(admit('submit',admission,'one-exact-admission').message_id==id and snapshot()==committed)
local wrong = {node=other,session=newcomer.session,instance_id='another-instance',role='to'}
assert(admit('confirm',admission,'one-exact-admission',wrong).admission=='unconfirmed')
assert(admit('prepare',nil,nil,{node=other,session=newcomer.session,instance_id=newcomer.instance_id,role='cc'})
  .admission=='read_only')
assert(admit('prepare').admission=='read_only','an existing pending target was presented as a new admission')
local explicit_to = {node=other,session='explicit-to',instance_id='to-instance',role='to'}
local explicit_cc = {node=other,session='explicit-cc',instance_id='cc-instance',role='cc'}
local function explicit(mode, audience, selected_target, recipients)
  return managed.guarded_reply(operator,selected_target or target,{
    mode='explicit_recipients',recipients=recipients or {explicit_to,explicit_cc},
    intent={mode=mode,audience=audience,text='Send to the chosen To and CC'},
  },'one-explicit-audience')
end
local before_explicit=snapshot()
local approved=explicit('prepare').audience
assert(approved and snapshot()==before_explicit, 'review exact To/CC without writes')
assert(explicit('prepare',nil,replica).explicit_group=='unsupported' and snapshot()==before_explicit)
local exact=assert(explicit('submit',approved).message_id)
assert(not mail.operator_message(active.id,exact), 'did not include the unselected current member')
local authored=remuda.json.decode(assert(mail.operator_message(operator.id,exact)).envelope)
assert(#authored.to==1 and authored.to[1].session==explicit_to.session)
assert(#authored.cc==1 and authored.cc[1].session==explicit_cc.session)
local exact_head=remuda.json.decode(assert(store.managed_thread(db,scope)).state)
local members={}
for _, member in ipairs(exact_head.members) do members[member.address.session]=member end
assert(members[explicit_to.session].pending==exact and not members[explicit_cc.session])
local after_explicit=snapshot()
assert(explicit('confirm',approved).message_id==exact)
assert(explicit('submit',approved).message_id==exact and snapshot()==after_explicit)
local changed_role={node=other,session=explicit_cc.session,instance_id=explicit_cc.instance_id,role='to'}
assert(explicit('confirm',approved,nil,{explicit_to,changed_role}).explicit_group=='unconfirmed')
assert(assert(db:query('SELECT count(*) AS n FROM peer_thread_command_outbox'))[1].n==commands_before)
remuda.cluster.nodes, remuda.cluster._peer_inbox_validate = saved_nodes, saved_validate
return 'guarded Reply All passed'
