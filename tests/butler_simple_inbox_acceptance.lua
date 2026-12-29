local phase=assert(remuda._qa_restart_phase)
local mail=assert(remuda._butler_mail)
assert(remuda._butler_simple_inbox, "SQLite inbox did not start")
local db=remuda._butler_simple_inbox.db
local sender={host='local',id='sender',alias='sender',session='sender'}
local recipient={host='local',id='aa',alias='aa',session='aa'}
local function drain_inline_offers()
  for _=1,200 do
    if #assert(mail.inline_offers(1))==0 then return end
    remuda._butler_inline_mail.tick()
  end
  error('automatic offers did not drain')
end
local function operator_request_cases()
  local run=assert(remuda._butler_operator_mail)
  local path=os.getenv('XDG_DATA_HOME')..'/operator-replay.json'
  local agent=assert(remuda._butler_bus.agents.butler)
  if phase==2 then
    local file=assert(io.open(path,'rb'))
    local commands=remuda.json.decode(file:read('*a'));file:close()
    assert(agent.instance_id~=commands[1].request.instance_id, 'restart needs a new target instance')
    for _,command in ipairs(commands) do
      assert(run(command.request).message_id==command.id, 'replay after restart lost its committed outcome')
    end
    local archive=run({kind='archive',thread_id=commands[1].id})
    assert(#archive.messages==4,'archived thread should contain request, follow-up, and both replies')
    assert(not mail.is_unread(agent.id,commands[1].id),'the replied-to message became unread after restart')
    for _,item in ipairs(archive.messages) do assert(item.thread_id==commands[1].id) end
    assert(#run({kind='archive',member_id='01ARZ3NDEKTSV4RRFFQ69G5FAA'}).messages==0,
      'an unrelated archive filter must not show this thread')
    return
  end
  local get_caller=remuda.caller
  remuda.caller=function() return {kind='paired_inbox'} end
  local accepted,refusal=pcall(remuda._butler_paired_inbox,
    {kind='list',session=agent.session_name,instance_id=agent.instance_id},
    os.getenv('REMUDA_BUTLER_OPERATOR_MAILBOX_ID'),{kind='paired_inbox'})
  remuda.caller=get_caller
  assert(not accepted and tostring(refusal):find('authorized paired operation',1,true),
    'ordinary Eval must not be able to impersonate the paired inbox lane')
  local notices={}
  local notify=remuda._butler_notify
  local config=remuda._butler_inline_mail_config
  local receiver=config.receiver
  local offers={}
  config.receiver={offer=function(_,_,id)
    offers[id]=(offers[id] or 0)+1
    return 'definitely_not_written'
  end}
  remuda._butler_notify=function(_,_,id) notices[id]=(notices[id] or 0)+1 end
  local send={kind='send',session=agent.session_name,instance_id=agent.instance_id,
    subject='Replay proof',text='Operator request',request_id='send-replay'}
  local id=run(send).message_id
  assert(run(send).message_id==id and not notices[id] and mail.inline_offer_pending(agent.id,id))
  drain_inline_offers()
  assert(offers[id]==1 and not notices[id], 'replay duplicated a message or notice')
  send.text='Changed request'
  local ok,err=pcall(run,send)
  assert(not ok and tostring(err):find('different content',1,true), 'changed replay should be refused')
  send.text='Operator request'
  send.subject='Changed subject'
  ok,err=pcall(run,send)
  assert(not ok and tostring(err):find('different content',1,true), 'changed subject should be refused')
  send.subject='Replay proof'
  local followup={kind='reply',session=agent.session_name,instance_id=agent.instance_id,
    message_id=id,text='Operator follow-up',request_id='followup-replay'}
  local continued=run(followup).message_id
  assert(run(followup).message_id==continued and not notices[continued])
  drain_inline_offers()
  assert(offers[continued]==1 and not notices[continued],'follow-up replay duplicated a notice')
  local thread=run({kind='archive',thread_id=id})
  assert(#thread.messages==2 and thread.messages[2].in_reply_to==id
    and thread.messages[2].message_id==continued,'sent follow-up created a separate thread')
  assert(mail.is_unread(agent.id,continued),'the selected session did not receive the follow-up')
  assert(mail.is_unread(agent.id,id),'the original message should start unread')
  assert(db:exec([[CREATE TEMP TRIGGER stop_agent_reply BEFORE INSERT ON simple_inbox
    WHEN NEW.body='Agent reply' BEGIN SELECT RAISE(ABORT,'simulated reply failure'); END]],{}))
  local replied,reply_error=pcall(remuda._butler_reply,'butler',id,'Agent reply')
  assert(not replied and tostring(reply_error):find('simulated reply failure',1,true),tostring(reply_error))
  assert(mail.is_unread(agent.id,id),'rejected reply marked the original read')
  assert(db:exec('DROP TRIGGER stop_agent_reply',{}))
  local reply_prefix='Agent reply\n'
  local reply_body=reply_prefix..('한'):rep(240)..' end'
  local answer=remuda._butler_reply('butler',id,reply_body):match('^queued (%S+)')
  local alerts=run({kind='reply_events'})
  assert(#alerts.events==1, 'only an unread incoming reply should be listed')
  local alert=alerts.events[1]
  assert(alert.message_id==answer and alert.thread_id==id and alert.sender=='butler')
  assert(alert.preview==reply_prefix..('한'):rep(240-#reply_prefix)..'…', 'preview must be bounded UTF-8')
  assert(alert.text==nil and alert.body==nil and #run({kind='reply_events'}).events==1,
    'polling should expose only the preview and leave the reply unread')
  assert(run({kind='open',message_id=answer}).text==reply_body)
  local resolved=run({kind='reply_events',after_seq=alerts.after_seq,watched={answer}})
  assert(#resolved.events==0 and resolved.resolved[1]==answer, 'opening should resolve the same alert')
  assert(not mail.is_unread(agent.id,id),'queued reply left the original unread')
  assert(mail.is_unread(agent.id,continued),'reply marked a different message read')
  local reply={kind='reply',session=agent.session_name,instance_id=agent.instance_id,
    message_id=answer,text='Operator reply',request_id='reply-replay'}
  local response=run(reply).message_id
  assert(run(reply).message_id==response and not notices[response])
  drain_inline_offers()
  assert(offers[response]==1 and not notices[response], 'replayed reply duplicated a notice')
  local commands=remuda.json.array({{request=send,id=id},{request=followup,id=continued},{request=reply,id=response}})
  local file=assert(io.open(path,'wb'));file:write(remuda.json.encode(commands));file:close()

  assert(db:exec([[CREATE TEMP TRIGGER stop_operator_request BEFORE INSERT ON operator_requests
    BEGIN SELECT RAISE(ABORT,'simulated ledger failure'); END]], {}))
  send.request_id,send.text='failed-request','Rollback proof'
  local sent,why=pcall(run,send)
  assert(not sent and tostring(why):find('simulated ledger failure',1,true), 'must return a failed commit')
  assert(#assert(mail.inline_offers(1))==0, 'failed commit left an automatic offer')
  assert(#assert(db:query('SELECT message_id FROM operator_requests WHERE request_id=?',{send.request_id}))==0)
  assert(#assert(db:query('SELECT message_id FROM simple_inbox WHERE body=?',{send.text}))==0,
    'failed ledger insert left a delivered message')
  assert(db:exec('DROP TRIGGER stop_operator_request', {}))
  local recovered=run(send).message_id
  local rows=assert(db:query('SELECT message_id FROM simple_inbox WHERE body=?',{send.text}))
  assert(recovered and #rows==2 and rows[1].message_id==recovered and rows[2].message_id==recovered,
    'successful retry should commit one message and two mailbox rows')
  drain_inline_offers()
  assert(offers[recovered]==1 and not notices[recovered],'successful retry should notify once')
  config.receiver=receiver
  remuda._butler_notify=notify
end

local function peer_thread_cases()
  -- The source and caller context stand in for the later native listener.
  -- The module, storage transaction and daemon restart are real.
  local path=os.getenv('XDG_DATA_HOME')
  local config=remuda._butler_peer_inbox_config
  local notices=0
  local stand_in=setmetatable({_butler_peer_inbox_config=setmetatable({
    principal=setmetatable({core_caller=function() return {kind='peer_inbox'} end},
      {__index=config.principal}),
    notify=function() notices=notices+1 end,
  },{__index=config})},{__index=remuda})
  assert(loadfile(path..'/remuda/mods/butler/packages/butler/peer_inbox.lua','t',
    setmetatable({remuda=stand_in},{__index=_ENV})))()
  local receive=assert(rawget(stand_in,'_butler_peer_inbox'))
  local marker=path..'/peer-replay.json'
  if phase==2 then
    local file=assert(io.open(marker,'rb'))
    local records=remuda.json.decode(file:read('*a'));file:close()
    for _,record in ipairs(records) do
      assert(receive(record.message,record.source).recipient_id==record.recipient,'wrong persisted replay outcome')
    end
    local send=records[1].message
    local stored=assert(mail.find_message(send.id))
    assert(stored.peer_thread==2 and stored.to[1].instance_id==send.to.instance_id and stored.subject==send.subject)
    assert(notices==0,'replay after restart must not notify twice')
    return
  end
  local function rejects(reason,message,source,handler)
    local ok,why=pcall(handler or receive,message,source)
    assert(not ok and tostring(why):find(reason,1,true), tostring(why))
  end
  local peer_a,peer_b='SHA256:'..('A'):rep(43),'SHA256:'..('B'):rep(43)
  local agent=assert(remuda._butler_bus.agents.butler)
  local when=os.date('!%Y-%m-%dT%H:%M:%SZ')
  local root_id=mail.new_message_id()
  local send={version=2,kind='send',id=root_id,thread_id=root_id,created_at=when,subject='"peer" 제목',text='요청',
    from={kind='operator',id='01ARZ3NDEKTSV4RRFFQ69G5FAV',session='operator'},
    to={kind='session',session=agent.session_name,instance_id='stale'}}
  rejects('authorized peer operation',send,peer_a,remuda._butler_peer_inbox)
  rejects('current registered session',send,peer_a)
  send.to.instance_id=agent.instance_id
  assert(receive(send,peer_a).recipient_id==agent.id and receive(send,peer_a).message_id==root_id)
  assert(notices==1,'new delivery should notify once')
  local probe={delivery_status=1,id=root_id,sender_id=send.from.id,recipient_id=agent.id}
  local function peer_status(source)
    return remuda.json.decode(remuda._butler_receive_cluster_mail(source,remuda.json.encode(probe)))
  end
  local queued=peer_status(peer_a)
  assert(queued.input=='waiting' and queued.is_read==0 and queued.body==nil)
  assert(peer_status(peer_b).id==nil,'an unrelated peer saw delivery status')
  probe.sender_id='01ARZ3NDEKTSV4RRFFQ69G5FAW'
  assert(peer_status(peer_a).id==nil,'a different sender saw delivery status')
  probe.sender_id=send.from.id
  probe.recipient_id='01ARZ3NDEKTSV4RRFFQ69G5FAA'
  assert(peer_status(peer_a).id==nil,'a different recipient retrieved delivery status')
  probe.recipient_id=agent.id
  local original=mail.inbox(agent.id,{reader_id=agent.id,only=root_id})
  assert(original:find(send.text,1,true) and original:find(send.subject,1,true),'exact target did not read its mail')
  assert(peer_status(peer_a).is_read==1,'peer delivery status missed the Inbox read')
  assert(#assert(db:query('SELECT message_id FROM read_receipt_intents WHERE message_id=?',{root_id}))==0,
    'threaded peer mail must not use the legacy receipt route')
  send.text='changed'
  rejects('different content',send,peer_a)
  send.text='요청'
  local continued={version=2,kind='reply',id=mail.new_message_id(),thread_id=root_id,in_reply_to=root_id,
    created_at=when,subject='Re: "peer" 제목',text='Follow-up',from=send.from,
    to={kind='session',id=agent.id,session=agent.session_name,instance_id=agent.instance_id}}
  rejects('no authorized sent parent',continued,peer_b)
  continued.from={kind='operator',id='01ARZ3NDEKTSV4RRFFQ69G5FAW',session='operator'}
  rejects('no authorized sent parent',continued,peer_a)
  continued.from=send.from
  continued.to.instance_id='stale'
  rejects('current registered session',continued,peer_a)
  continued.to.instance_id=agent.instance_id
  continued.thread_id=mail.new_message_id()
  rejects('thread does not match',continued,peer_a)
  continued.thread_id=root_id
  assert(receive(continued,peer_a).message_id==continued.id)
  assert(receive(continued,peer_a).recipient_id==agent.id and notices==2)
  local followup=assert(mail.operator_message(agent.id,continued.id))
  local envelope=remuda.json.decode(followup.envelope)
  assert(envelope.in_reply_to==root_id and envelope.references[1]==root_id and followup.body==continued.text)
  assert(mail.finish_inline_refusal({
    recipient=agent.id, message_id=continued.id, instance_id=agent.instance_id,
  },'no_route')==1)
  probe.id=continued.id
  local terminal=peer_status(peer_a)
  assert(terminal.input=='inbox_only' and terminal.inline_refusal=='no_route' and terminal.body==nil)
  assert(peer_status(peer_b).inline_refusal==nil, 'an unrelated peer saw the refusal reason')

  local owner=config.configured_owner()
  local parent_id=mail.new_message_id()
  local parent={id=parent_id,peer_thread=2,from=owner,to=remuda.json.array({{
    host='cluster:'..peer_b,id=agent.id,session=agent.session_name,instance_id=agent.instance_id,
  }})}
  local owner_key=(owner.id:gsub('.',function(byte) return string.format('%02x',byte:byte()) end))
  assert(db:exec([[INSERT INTO simple_inbox (recipient,message_id,envelope,body,delivery,is_read)
    VALUES (?,?,?,?,?,1)]],{owner_key,parent_id,remuda.json.encode(parent),'sent','{"message_id":"'..parent_id..'"}'}))
  local reply={version=2,kind='reply',id=mail.new_message_id(),thread_id=parent_id,in_reply_to=mail.new_message_id(),
    created_at=when,subject='Re: "peer" 제목',text='회신',to={kind='operator',id=owner.id},
    from={kind='session',id=agent.id,session=agent.session_name,instance_id=agent.instance_id}}
  rejects('no authorized sent parent',reply,peer_b)
  reply.in_reply_to=parent_id
  rejects('no authorized sent parent',reply,peer_a)
  reply.from.instance_id='stale'
  rejects('no authorized sent parent',reply,peer_b)
  reply.from.instance_id=agent.instance_id
  reply.from.id=owner.id
  rejects('no authorized sent parent',reply,peer_b)
  reply.from.id=agent.id
  reply.thread_id=mail.new_message_id()
  rejects('thread does not match',reply,peer_b)
  reply.thread_id=parent_id
  assert(receive(reply,peer_b).recipient_id==owner.id and receive(reply,peer_b).message_id==reply.id)
  local row=assert(mail.operator_message(owner.id,reply.id))
  local received=remuda.json.decode(row.envelope)
  assert(row.body=='회신' and received.in_reply_to==parent_id and received.references[1]==parent_id)
  assert(received.from.host=='cluster:'..peer_b and notices==2)
  local file=assert(io.open(marker,'wb'))
  file:write(remuda.json.encode(remuda.json.array({
    {message=send,source=peer_a,recipient=agent.id},{message=continued,source=peer_a,recipient=agent.id},
    {message=reply,source=peer_b,recipient=owner.id},
  })));file:close()

  send.id=mail.new_message_id();send.thread_id=send.id
  assert(db:exec([[CREATE TEMP TRIGGER stop_peer_delivery BEFORE INSERT ON peer_inbox_deliveries
    BEGIN SELECT RAISE(ABORT,'peer ledger failure'); END]],{}))
  rejects('peer ledger failure',send,peer_a)
  assert(#assert(db:query('SELECT message_id FROM simple_inbox WHERE message_id=?',{send.id}))==0 and notices==2)
  assert(db:exec('DROP TRIGGER stop_peer_delivery',{}))
  assert(receive(send,peer_a).message_id==send.id and notices==3,'retry must reuse prepared files and notify once')
end

local function peer_outbox_cases()
  -- Swap only the native transport. The FIFO, commit, retry, and reopen are real.
  local cluster=remuda.cluster
  local start,poll=cluster._peer_inbox_start,cluster._peer_inbox_poll
  local preflight=cluster._peer_inbox_validate
  local outbox=remuda._butler_peer_outbox
  local marker=os.getenv('XDG_DATA_HOME')..'/outbox-replay.json'
  local expected,wire,calls=nil,nil,0
  local validated={}
  if phase==2 then
    local saved=assert(io.open(marker,'rb'));expected=remuda.json.decode(saved:read('*a'));saved:close()
    assert(db:exec('UPDATE peer_inbox_outbox SET next_attempt=0',{}))
  end
  cluster._peer_inbox_validate=function(payload)
    local message=remuda.json.decode(payload)
    if message.text=='Frame limit proof' then error('too large for peer frame',0) end
    validated[message.id]=payload
    return true
  end
  cluster._peer_inbox_start=function(node,payload)
    local message=remuda.json.decode(payload)
    assert(#assert(db:query('SELECT message_id FROM simple_inbox WHERE message_id=?',{message.id}))==1,
      'transport saw an uncommitted local sent row')
    if expected then assert(expected.id==message.id and expected.payload==payload and expected.node==node,
      'restarted transport changed the message envelope') end
    if not expected then assert(validated[message.id]==payload,'transport diverged from native preflight') end
    wire=payload;calls=calls+1
    return 1
  end
  cluster._peer_inbox_poll=function()
    if phase==1 then return nil,'first acknowledgement dropped' end
    return remuda.json.encode({message_id=expected.id,recipient_id='01ARZ3NDEKTSV4RRFFQ69G5FAA'})
  end
  local node='SHA256:'..('C'):rep(43)
  local request={kind='send',request_id='peer-outbox-proof',session='butler',instance_id='remote-instance',
    node=node,text='Durable peer request',subject='Round trip'}
  local run=remuda._butler_operator_mail
  if phase==1 then
    local result=run(request)
    assert(result.delivery=='queued' and calls==0,'queued result must precede network submission')
    assert(run(request).message_id==result.message_id,'request replay did not reuse the local sent ID')
    local before_ack={kind='reply',message_id=result.message_id,request_id='peer-followup-unconfirmed',
      session=request.session,instance_id=request.instance_id,node=node,text='Wait for delivery'}
    local accepted,refused=pcall(run,before_ack)
    assert(not accepted and tostring(refused):find('still queued',1,true),tostring(refused))
    request.request_id,request.text='oversize-outbox-proof','Frame limit proof'
    local valid,why=pcall(run,request)
    assert(not valid and tostring(why):find('too large for peer frame',1,true))
    assert(#assert(db:query('SELECT message_id FROM simple_inbox WHERE body=?',{request.text}))==0)
    assert(db:exec([[CREATE TEMP TRIGGER stop_outbox BEFORE INSERT ON peer_inbox_outbox
      BEGIN SELECT RAISE(ABORT,'outbox insert failed'); END]],{}))
    request.request_id,request.text='failed-outbox-proof','Rollback outbox proof'
    local ok,err=pcall(run,request)
    assert(not ok and tostring(err):find('outbox insert failed',1,true))
    assert(#assert(db:query('SELECT message_id FROM simple_inbox WHERE body=?',{request.text}))==0)
    assert(#assert(db:query('SELECT message_id FROM operator_requests WHERE request_id=?',{request.request_id}))==0)
    assert(db:exec('DROP TRIGGER stop_outbox',{}))
    outbox.tick();outbox.tick()
    assert(calls==1 and outbox.status(result.message_id)=='queued','lost ACK must keep one stable pending send')
    local file=assert(io.open(marker,'wb'))
    file:write(remuda.json.encode({id=result.message_id,node=node,payload=wire}));file:close()
  else
    outbox.tick();outbox.tick()
    local result=run(request)
    assert(calls==1 and result.message_id==expected.id and result.delivery=='accepted')
    local page=run({kind='list',node=node,session=request.session,instance_id=request.instance_id})
    assert(#page.messages==1 and page.messages[1].message_id==expected.id,'peer sent message missing')
    local unrelated=run({kind='list',node=node,session=request.session,instance_id='replacement'})
    assert(#unrelated.messages==0,'replacement session inherited the prior conversation')
    local followup={kind='reply',message_id=result.message_id,request_id='peer-followup-proof',
      session=request.session,instance_id='replacement',node=node,text='Continue this thread'}
    local accepted,refused=pcall(run,followup)
    assert(not accepted and tostring(refused):find('not sent directly',1,true),tostring(refused))
    followup.instance_id=request.instance_id
    local continued=run(followup)
    assert(continued.delivery=='queued' and run(followup).message_id==continued.message_id)
    local pending=assert(db:query('SELECT payload FROM peer_inbox_outbox WHERE message_id=?',{continued.message_id}))
    local wire=remuda.json.decode(pending[1].payload)
    assert(wire.kind=='reply' and wire.thread_id==result.message_id and wire.in_reply_to==result.message_id)
    assert(wire.to.id=='01ARZ3NDEKTSV4RRFFQ69G5FAA' and wire.to.instance_id==request.instance_id)
  end
  cluster._peer_inbox_start,cluster._peer_inbox_poll=start,poll
  cluster._peer_inbox_validate=preflight
end

local function group_reply_many_cases(run, root, first, second, outsider)
  local original_cc=second
  second={role='to',session=second.session,instance_id=second.instance_id}
  local selected={kind='reply_many',message_id=root,request_id='group-selected-proof',
    recipients=remuda.json.array({first,second}),text='Selected participants'}
  local function refused(request, reason)
    local ok, why=pcall(run,request)
    assert(not ok and tostring(why):find(reason,1,true),tostring(why))
  end
  local function invalid(recipients, reason)
    refused({kind=selected.kind,message_id=root,request_id='invalid-selection',
      text='Should not be written',recipients=remuda.json.array(recipients)},reason)
  end
  invalid({},'select 1 to 64')
  invalid({first,first},'duplicate group reply recipient')
  invalid({first,original_cc},'selected replies require To recipients')
  invalid({first,outsider},'not a participant')
  invalid({first,{role='to',session=second.session,instance_id='retired-instance'}},
    'not the current registered Butler instance')
  assert(#assert(db:query('SELECT message_id FROM simple_messages WHERE body=?',{'Should not be written'}))==0,
    'invalid audience left a partial message')
  local id=run(selected).message_id
  assert(run(selected).message_id==id,'selected reply replay duplicated')
  local changed={kind=selected.kind,message_id=root,request_id=selected.request_id,
    recipients=remuda.json.array({first}),text=selected.text}
  refused(changed,'different content')
  local reply=run({kind='open',message_id=id})
  assert(reply.in_reply_to==root and reply.thread_id==root and #reply.recipients==2)
  assert(#assert(db:query('SELECT recipient FROM simple_inbox WHERE message_id=?',{id}))==3)
  return selected,id
end

local function guarded_removal_cases(run, root, owner, target_agent)
  local managed = assert(remuda._butler_managed_threads)
  local node = remuda._butler_managed_threads_config.peer.cluster_nodes()
  local roster = run({kind='thread_roster',message_id=root})
  local target = {source=node,operator_id=owner.id,thread_id=root,message_id=root}
  local intent = {revision=roster.revision,pending=false,recipient={
    role='to',session=target_agent.session_name,instance_id=target_agent.instance_id}}
  local function call(mode, key)
    return managed.guarded_remove(owner,target,{mode=mode,intent=intent},key)
  end
  assert(call('confirm','own-removal').removal=='unconfirmed')
  intent.pending=true
  assert(call('submit','same-revision-stale').removal=='stale')
  intent.pending=false
  assert(db:exec([[CREATE TEMP TRIGGER reject_removal_record BEFORE INSERT ON managed_thread_removals
    BEGIN SELECT RAISE(ABORT,'isolated ledger failure'); END]],{}))
  assert(call('submit','failed-removal').removal=='unconfirmed')
  assert(run({kind='thread_roster',message_id=root}).revision==roster.revision)
  assert(db:exec('DROP TRIGGER reject_removal_record',{}))
  local confirmed = call('submit','own-removal')
  assert(confirmed.removal=='committed' and confirmed.revision==roster.revision+1)
  assert(call('confirm','own-removal').revision==confirmed.revision)
  assert(call('submit','own-removal').revision==confirmed.revision)
  assert(call('confirm','unrelated-removal').removal=='unconfirmed')
  assert(call('submit','different-removal').removal=='stale')
  intent.pending=true
  assert(call('confirm','own-removal').removal=='unconfirmed')
  intent.pending=false
  target.operator_id='another-operator'
  assert(call('confirm','own-removal').removal=='read_only')
  target.operator_id=owner.id
  target.source='other-origin'
  assert(call('confirm','own-removal').removal=='read_only')
  assert(#assert(db:query([[SELECT request_id FROM managed_thread_removals
    WHERE scope=?]],{node..'/'..root}))==1)
  assert(run({kind='thread_roster',message_id=root}).revision==confirmed.revision)
end

local function thread_admission_cases(run, group_root, a, b, c)
  local cluster, nodes = remuda.cluster, remuda.cluster.nodes
  cluster.nodes = function() return {{fingerprint='SHA256:local',self=true}} end
  local operator=remuda._butler_group_mail_config.operator.configured_owner()
  local member=remuda._butler_group_mail_config.operator.selected_member
  local function to(agent)
    return {role='to',session=agent.session_name,instance_id=agent.instance_id}
  end
  local function check_admission(root, added, current, key, after)
    local command={kind='thread_send',message_id=root,text='Please join @'..added.session_name,
      recipients={to(added),to(current)},request_id=key}
    local id=run(command).message_id
    assert(run(command).message_id==id, 'admission replay did not return the original delivery')
    assert(not mail.operator_message(added.id,root), 'admission exposed private history')
    assert(mail.operator_message(added.id,id), 'new session did not receive the invitation')
    assert(mail.operator_message(current.id,id), 'active session did not receive the shared reply')
    local shown=run({kind='open',message_id=id})
    assert(shown.thread_id==root and shown.in_reply_to==root and shown.text==command.text)
    local workspace=assert(remuda._butler_workspace_inbox_v1)
    local request={kind='reply_all',source='first',message_id=id,
      text='Follow up with current participants',request_id=key..'-reply-all'}
    local sources={'first','second'}
    local calls=workspace.plan(request,sources)
    assert(#calls==1 and calls[1].source=='first')
    local operation=calls[1].operation
    operation.request_id=calls[1].request_id
    local committed=run(operation)
    local lost=workspace.finish(request,calls,{{status='uncertain'}},sources)
    assert(lost.status=='uncertain','a lost acknowledgment was reported as success')
    local replayed=run(operation)
    local later=workspace.finish(request,calls,{{status='ok',value=replayed}},sources).value.message_id
    assert(later==committed.message_id,'request replay created a duplicate group reply')
    operation.text='A different body with the same request ID'
    assert(not pcall(run,operation),'different content reused a committed request ID')
    request.source='ungranted'
    assert(#workspace.plan(request,sources)==0,'an unauthorized source reached dispatch')
    assert(mail.operator_message(current.id,later) and mail.operator_message(added.id,later))
    assert(run({kind='open',message_id=later}).thread_id==root)
    local selected=run({kind='thread_send',message_id=id,recipients={to(added)},
      text='Reply to an explicitly addressed session'}).message_id
    assert(mail.operator_message(added.id,selected) and not mail.operator_message(current.id,selected),
      'explicit addressing broadened to all participants')
    if after then after(id) end
  end
  local outgoing=run({kind='send',session=a.session_name,instance_id=a.instance_id,
    text='Earlier direct operator message'}).message_id
  check_admission(outgoing,b,a,'operator-direct-admission',function(id)
    local cc=to(c)
    cc.role='cc'
    local copied=run({kind='thread_send',message_id=id,recipients={to(b),cc},text='Copy one message'}).message_id
    assert(mail.operator_message(b.id,copied) and mail.operator_message(c.id,copied)
      and not mail.operator_message(a.id,copied),'explicit To/Cc did not share exactly one delivery ID')
    local following=run({kind='reply_all',message_id=copied,text='Back to members'}).message_id
    assert(mail.operator_message(a.id,following) and mail.operator_message(b.id,following)
      and not mail.operator_message(c.id,following),'Cc changed membership')
    local roster=run({kind='thread_roster',message_id=id})
    assert(roster.can_manage and #roster.members==3)
    run({kind='thread_remove',message_id=id,recipient=to(b),revision=roster.revision})
    local next=run({kind='reply_all',message_id=id,text='After removal'}).message_id
    assert(mail.operator_message(a.id,next) and not mail.operator_message(b.id,next))
  end)
  local receipt_root=run({kind='send_many',subject='Removal proof',text='Dedicated removal root',
    recipients={to(a),to(b)}}).message_id
  local adoption=run({kind='thread_admit',message_id=receipt_root,recipients={to(c)},
    text='Invite C to removal proof',request_id='removal-proof-admit'})
  assert(adoption.message_id)
  guarded_removal_cases(run,receipt_root,operator,b)
  local session_root=assert(mail.queue(member(to(a)),operator,'Earlier direct session message')).id
  check_admission(session_root,c,a,'session-direct-admission')
  check_admission(group_root,c,a,'existing-group-admission')

  local origin, self='SHA256:remote-operator','SHA256:local'
  local remote_owner={host='cluster:'..origin,id=operator.id,kind='operator',session='operator',alias='operator'}
  local original=mail.new_message_id()
  assert(mail.queue_peer(remote_owner,member(to(a)),
    {id=original,text='Direct root at this node',created_at='2026-12-14T01:23:45Z'},nil,
    {source=origin,metadata='test direct delivery',recipient_id=a.id}))
  local wire={from={node=origin,kind='session'},recipients={{node=self,kind='session',
    session=b.session_name,instance_id=b.instance_id}},thread_scope=origin..'/'..original}
  local managed=remuda._butler_managed_threads
  assert(managed.replica(wire.thread_scope,origin,original,wire,self)==original,
    'a member reply must keep the view of an existing direct root on this node')
  assert(not mail.operator_message(b.id,original),'sharing a view exposed the root to a new recipient')
  local other='SHA256:another-operator'
  assert(managed.replica(other..'/'..original,other,original,wire,self)==other..'/'..original,
    'another authority cannot claim this direct view')
  cluster.nodes=nodes
end

local function managed_peer_reply_cases(run)
  local self, source = 'SHA256:'..('P'):rep(43), 'SHA256:'..('Q'):rep(43)
  local cluster, config = remuda.cluster, remuda._butler_managed_threads_config
  local nodes, validate = cluster.nodes, cluster._peer_inbox_validate
  cluster.nodes = function() return {{fingerprint=self,self=true},{fingerprint=source}} end
  cluster._peer_inbox_validate = function() return true end
  local owner = remuda._butler_operator_inbox.configured_owner()
  local peer = remuda._butler_group_peer
  local actor = {node=source,kind='session',id='01ARZ3NDEKTSV4RRFFQ69G5FAY',
    session='peer-reply',instance_id='peer-reply-instance'}
  local store = config.simple.store
  local root_id = mail.new_message_id()
  local scope = self..'/'..root_id
  local root = assert(mail.queue_logical(owner,
    {{address=peer.local_address(actor,self),role='to',deliver=false}},'Managed root',
    {id=root_id,subject='Managed subject',thread_view=root_id,thread_scope=scope}))
  local state = remuda._butler_thread_membership.new(peer.wire_address(owner,self),{actor})
  state.members[2].pending = root.id
  local function head(revision)
    return {scope=scope,previous_revision=revision,state=remuda.json.encode(state)}
  end
  assert(store.update_managed_thread(db,head(0)))
  local stand_in=setmetatable({_butler_managed_threads_config=setmetatable(
    {principal={core_caller=function() return {kind='peer_inbox'} end}},{__index=config})},{__index=remuda})
  assert(loadfile(os.getenv('XDG_DATA_HOME')..'/remuda/mods/butler/packages/butler/managed_threads.lua','t',
    setmetatable({remuda=stand_in},{__index=_ENV})))()
  local receive = stand_in._butler_managed_threads.receive
  local wire = {operation='reply_author',id=mail.new_message_id(),target_node=self,scope=scope,from=actor,
    parent=root.id,text='Managed peer reply'}
  local ok, why = pcall(receive,wire,source)
  assert(not ok and tostring(why):find('not yet confirmed; retry',1,true),tostring(why))
  assert(not store.thread_command_receipt(db,source,wire.id))
  state.members[2].pending = nil
  assert(store.update_managed_thread(db,head(1)))
  local accepted = receive(wire,source)
  local replay = receive(wire,source)  assert(accepted.status=='accepted' and replay.status=='accepted' and replay.message_id==accepted.message_id)
  wire.text='Different body at the same ID'
  assert(receive(wire,source).status=='rejected')
  assert(mail.is_unread(owner.id,wire.id), 'the accepted peer reply should start unread')
  local opened=run({kind='open',message_id=wire.id})
  assert(opened.from.id==actor.id and opened.in_reply_to==root.id and opened.thread_id==root.id)
  assert(opened.text=='Managed peer reply' and opened.is_read and not mail.is_unread(owner.id,wire.id))
  assert(assert(store.managed_thread(db,scope)).revision==2,'a reply replay revised thread membership')
  cluster.nodes, cluster._peer_inbox_validate = nodes, validate
end

local function inline_burst_case(sender_agent, waiting_agent, other_agent)
  local inline, config = remuda._butler_inline_mail, remuda._butler_inline_mail_config
  local original_receiver = config.receiver
  local first, second, other, ready
  local offered = {}
  config.receiver = {offer = function(_, _, id, render, reserve)
    if id ~= first and id ~= second and id ~= other then return 'definitely_not_written' end
    offered[#offered + 1] = id
    local text, mode = render(2048)
    assert(reserve(text, mode))
    if id == first then
      return 'pending', mode, nil, {poll = function() return ready and 'submitted' or 'awaiting' end}
    end
    return 'submitted', mode
  end}
  drain_inline_offers()

  local function send(to, body)
    return assert(remuda._butler_send(sender_agent.alias, to.alias, body):match('^queued (%S+)'))
  end
  first = send(waiting_agent, 'First message to the waiting agent')
  second = send(waiting_agent, 'Second message to the waiting agent')
  other = send(other_agent, 'Message for a different agent')
  inline.tick()
  inline.poll()
  inline.tick()
  assert(mail.inline_offer_pending(waiting_agent.id, second), 'a busy input attempt discarded the next offer')
  assert(#offered == 2 and offered[1] == first and offered[2] == other,
    'a waiting agent delayed delivery to a different agent')
  inline.tick()
  assert(#offered == 2, 'the next offer started before the first attempt settled')
  ready = true
  inline.poll()
  inline.tick()
  inline.tick()
  assert(#offered == 3 and offered[3] == second, 'the next offer was not delivered exactly once')
  assert(not mail.inline_offer_pending(waiting_agent.id, second) and mail.is_unread(waiting_agent.id, second),
    'a terminal submission must settle its offer and keep the Inbox copy unread')
  config.receiver = original_receiver
end


local function inline_retry_case(sender_agent, waiting_agent, other_agent)
  local inline, config = remuda._butler_inline_mail, remuda._butler_inline_mail_config
  local receiver, clock = config.receiver, config.now
  local epoch, calls, outcomes, reasons = os.time(), {}, {}, {}
  config.now = function() return epoch end
  config.receiver = {offer = function(_, _, id, render, reserve)
    local expected = outcomes[id]
    if not expected then return 'definitely_not_written' end
    calls[id] = (calls[id] or 0) + 1
    assert(reserve(render(2048)))
    local reason = reasons[id] or (expected[2] and 'host_refused' or 'input_observer_busy')
    return expected[calls[id]] or expected[#expected], 'full', reason
  end}
  drain_inline_offers()
  local function send(to, body, sequence)
    local id = assert(remuda._butler_send(sender_agent.alias, to.alias, body):match('^queued (%S+)'))
    outcomes[id] = sequence
    return id
  end
  local function status(id, expected)
    local caller = {kind='session', session=sender_agent.session_name, instance_id=sender_agent.instance_id}
    local result = remuda._butler_command_run('mail-status', {'mail-status', id}, caller)
    assert(result:find(expected, 1, true), result)
    return result
  end
  local first = send(waiting_agent, 'Deferred first mail', {'definitely_not_written', 'submitted'})
  status(first, 'Inbox stored; input queued; unread')
  local second = send(waiting_agent, 'Later mail', {'submitted'})
  local other = send(other_agent, 'Independent mail', {'submitted'})
  inline.tick()
  assert(mail.inline_offer_pending(waiting_agent.id, first), 'certified transient refusal discarded the offer')
  status(first, 'Inbox stored; input retry scheduled; unread')
  inline.tick()
  assert(calls[first] == 1 and not calls[second] and calls[other] == 1, 'deferred head did not isolate its mailbox')
  epoch = epoch + 60
  inline.tick()
  inline.tick()
  assert(calls[first] == 2 and calls[second] == 1, 'successful retry did not preserve recipient FIFO')
  assert(mail.is_unread(waiting_agent.id, first), 'terminal submission guessed a read receipt')
  status(first, 'Inbox stored; input submitted; unread')
  assert(not mail.local_delivery_status(first, other_agent.id), 'another agent can inspect the sent mail')

  local read = send(waiting_agent, 'Read from Inbox while deferred', {'definitely_not_written', 'submitted'})
  inline.tick()
  mail.inbox(waiting_agent.id, {only=read})
  epoch = epoch + 60
  inline.tick()
  assert(calls[read] == 1 and not mail.inline_offer_pending(waiting_agent.id, read), 'read mail was retried')
  status(read, 'marked read')

  local uncertain = send(waiting_agent, 'Lost input response', {'uncertain', 'submitted'})
  inline.tick()
  local exhausted = send(waiting_agent, 'Always refused before writing', {'definitely_not_written'})
  inline.tick()
  for _ = 1, 8 do
    epoch = epoch + 60
    inline.tick()
  end
  assert(calls[uncertain] == 1 and mail.inline_reserved(waiting_agent.id, uncertain), 'uncertain write was retried')
  status(uncertain, 'input outcome unconfirmed; unread')
  status(uncertain, 'Recipient can open the original: remuda butler inbox ' .. uncertain)
  assert(calls[exhausted] == 4 and not mail.inline_offer_pending(waiting_agent.id, exhausted)
    and mail.is_unread(waiting_agent.id, exhausted), 'retry budget must end with one unread Inbox copy')
  status(exhausted, 'no input was written (retry limit reached)')
  assert(mail.inbox(waiting_agent.id, {only=exhausted}):find('Always refused before writing',1,true))
  status(exhausted, 'marked read')
  local legacy = send(other_agent, 'Retained host is incompatible', {'definitely_not_written'})
  reasons[legacy] = 'host_inline_unsupported'
  inline.tick()
  epoch = epoch + 60
  inline.tick()
  assert(calls[legacy] == 1 and not mail.inline_offer_pending(other_agent.id, legacy)
    and mail.is_unread(other_agent.id, legacy), 'incompatible host queued a futile retry or lost the mail')
  local legacy_status = status(legacy, 'the session host does not support guarded input')
  assert(legacy_status:find('remuda butler inbox ' .. legacy, 1, true), legacy_status)
  assert(mail.inbox(other_agent.id, {only=legacy}):find('Retained host is incompatible', 1, true))
  config.receiver, config.now = receiver, clock
end

local function inline_observation_case(sender, target)
  local inline, config = remuda._butler_inline_mail, remuda._butler_inline_mail_config
  local receiver, recover, clock = config.receiver, remuda._inline_input_recover, config.now
  local epoch, writes, checks = os.time(), {}, {}
  local report, verdict
  config.now = function() return epoch end
  for _ = 1, 12 do inline.poll() end
  config.receiver = {offer=function(_, _, id, render, reserve, _, still_unread)
    if id ~= report then return 'definitely_not_written' end
    local token = assert(reserve(render(2048)))
    assert(still_unread(target.session_name), 'test could not record the original PTY admission')
    assert(not writes[id], 'a disputed write was offered again')
    writes[id] = token
    return 'pending', 'full', nil, {poll=function() return 'uncertain' end}
  end}
  remuda._inline_input_recover = function(session, instance, token)
    assert(session == target.session_name and instance == target.instance_id and token == writes[report],
      'late observation must reuse the original host token and instance')
    checks[token] = (checks[token] or 0) + 1
    return {poll=function() return verdict end}
  end
  for _, outcome in ipairs({'submitted', 'definitely_not_written', 'uncertain'}) do
    verdict = outcome
    report = assert(remuda._butler_send(sender.alias, target.alias,
      'observe lost response ' .. outcome):match('^queued (%S+)'))
    inline.tick()
    inline.poll()
    assert(mail.inline_reserved(target.id, report))
    local token = assert(writes[report])
    assert(checks[token] == nil, 'a late check should wait for the host result')
    epoch = epoch + 60
    for _ = 1, 6 do inline.poll(); inline.tick() end
    assert(checks[token] == 1, 'an uncertain response must get one read-only host check')
    assert(mail.is_unread(target.id, report), 'host observation guessed an Inbox read')
    local status = assert(mail.local_delivery_status(report, sender.id))
    if outcome == 'submitted' then
      assert(status:find('input submitted; unread',1,true), status)
    elseif outcome == 'definitely_not_written' then
      assert(not mail.inline_reserved(target.id, report), 'a certified refusal must allow safe Inbox retrieval')
      assert(status:find('input was refused before writing',1,true), status)
    else
      assert(mail.inline_reserved(target.id, report) and status:find('input outcome unconfirmed',1,true), status)
    end
  end
  config.receiver, remuda._inline_input_recover, config.now = receiver, recover, clock
end

local function group_mail_cases()
  local run=remuda._butler_operator_mail
  local marker=os.getenv('XDG_DATA_HOME')..'/group-mail.json'
  if phase==2 then
    local f=assert(io.open(marker,'rb'));local saved=remuda.json.decode(f:read('*a'));f:close()
    local page=run({kind='archive',thread_id=saved.root,member_id=saved.cc})
    assert(#page.messages==3 and page.messages[2].in_reply_to==saved.root,'group archive lost To/CC thread')
    assert(run(saved.selected).message_id==saved.selected_id,'selected reply replay after restart duplicated')
    local projected=run({kind='open',message_id=saved.forward})
    assert(projected.forward_of==saved.root and projected.thread_id==saved.forward,'forward relationship lost')
    return
  end
  remuda.butler.project_home(os.getenv('XDG_DATA_HOME')..'/group-workspace')
  remuda._butler_agent_builders.codex=function() return {'sleep','60'} end
  remuda._butler_launch('codex','group-cc')
  remuda._butler_launch('codex','group-outsider')
  local agents=remuda._butler_bus.agents
  local a,b,c=agents.butler,agents['group-cc'],agents['group-outsider']
  assert(a.instance_id and b.instance_id and c.instance_id,'group fixture needs exact registrations')
  inline_burst_case(c, a, b)
  inline_retry_case(c, a, b)
  inline_observation_case(c, a)
  local recipients=remuda.json.array({
    {role='to',session=a.session_name,instance_id=a.instance_id},
    {role='cc',session=b.session_name,instance_id=b.instance_id},
  })
  local send={kind='send_many',request_id='group-proof',recipients=recipients,text='Group original',subject='Group test'}
  local root=run(send).message_id
  local direct={kind='send',session=a.session_name,instance_id=a.instance_id,text='Original to one session'}
  local function reject_other(parent, target, reason)
    local ok,err=pcall(run,{kind='reply',message_id=parent,session=target.session_name,
      instance_id=target.instance_id,text='Follow-up cannot widen the audience'})
    assert(not ok and tostring(err):find(reason,1,true),tostring(err))
  end
  reject_other(run(direct).message_id,b,'not sent directly')
  reject_other(root,c,'not a participant')
  assert(run(send).message_id==root,'same group request staged twice')
  assert(#assert(db:query('SELECT body FROM simple_messages WHERE message_id=?',{root}))==1)
  assert(#assert(db:query('SELECT recipient FROM simple_inbox WHERE message_id=?',{root}))==3)
  assert(mail.is_unread(a.id,root) and mail.is_unread(b.id,root))
  local original=mail.inbox(a.id,{only=root})
  assert(original:find('Group original',1,true) and not mail.is_unread(a.id,root) and mail.is_unread(b.id,root),
    'one To recipient read changed CC state')
  local states=run({kind='open',message_id=root}).recipients
  assert(states[1].is_read==true and states[2].is_read==false,'sender saw incorrect recipient states')
  local summary=remuda._butler_command_run('reply',{'reply',root,'Group answer'},{kind='outside'})
  local reply=assert(summary:match('^queued (%S+)'),summary)
  assert(mail.is_unread(a.id,reply) and mail.is_unread(b.id,reply),
    'operator reply without --all must deliver to both To and CC')
  local page=run({kind='archive',thread_id=root,member_id=b.id})
  assert(page.messages[1].recipients[1].role=='to' and page.messages[1].recipients[2].role=='cc')
  assert(page.messages[2].message_id==reply and page.messages[2].in_reply_to==root)
  local selected,selected_id=group_reply_many_cases(run,root,recipients[1],recipients[2],
    {role='to',session=c.session_name,instance_id=c.instance_id})
  local config=remuda._butler_group_mail_config
  local actor=a
  local stand_in=setmetatable({_butler_group_mail_config=setmetatable({
    operator=setmetatable({member_sender=function()
      return config.operator.selected_member({session=actor.session_name,instance_id=actor.instance_id})
    end},{__index=config.operator}),
  },{__index=config})},{__index=remuda})
  assert(loadfile(os.getenv('XDG_DATA_HOME')..'/remuda/mods/butler/packages/butler/group_mail.lua','t',
    setmetatable({remuda=stand_in},{__index=_ENV})))()
  local new_topic=stand_in._butler_group_mail.cli_new_topic
  local function reject_topic(handler, id, reason, body)
    local ok,err=pcall(handler,id,'Follow-up topic',body or 'New subject body','new-topic-proof')
    assert(not ok and tostring(err):find(reason,1,true),tostring(err))
  end
  reject_topic(remuda._butler_group_mail.cli_new_topic,root,'requires a current registered Butler session')
  actor=c
  reject_topic(new_topic,root,'not delivered to this mailbox')
  actor=a
  reject_topic(new_topic,reply,'original group message ID')
  local queued=new_topic(root,'Follow-up topic','New subject body','new-topic-proof')
  assert(new_topic(root,'Follow-up topic','New subject body','new-topic-proof')==queued,'topic retry duplicated')
  reject_topic(new_topic,root,'different content','Changed body')
  local topic=assert(queued:match('^queued (%S+)$'))
  local new=run({kind='open',message_id=topic})
  assert(new.thread_id==topic and topic~=root and not new.in_reply_to and new.subject=='Follow-up topic')
  assert(new.from.id==a.id and #new.recipients==2 and mail.is_unread(b.id,topic))
  assert(not mail.operator_message(c.id,topic),'unrelated session received the topic')
  local forwarded=run({kind='forward',message_id=root,recipients={recipients[2]},text='Handoff'}).message_id
  local opened=run({kind='open',message_id=forwarded})
  assert(opened.thread_id==forwarded and opened.forward_of==root and opened.text=='Handoff\n\nGroup original')
  assert(#opened.recipients==1 and opened.recipients[1].address.id==b.id)
  assert(db:exec([[CREATE TEMP TRIGGER drop_cc_delivery BEFORE INSERT ON simple_inbox
    WHEN json_extract(NEW.delivery,'$.role')='cc' BEGIN SELECT RAISE(ABORT,'failed CC'); END]],{}))
  send.request_id,send.text='failed-group','Group rollback'
  local ok,why=pcall(run,send)
  assert(not ok and tostring(why):find('failed CC',1,true),'expected failed CC transaction')
  assert(#assert(db:query('SELECT message_id FROM simple_messages WHERE body=?',{send.text}))==0,
    'failed recipient left a partial group message')
  assert(db:exec('DROP TRIGGER drop_cc_delivery',{}))
  local f=assert(io.open(marker,'wb'))
  f:write(remuda.json.encode({root=root,cc=b.id,forward=forwarded,selected=selected,selected_id=selected_id}))
  f:close()
  local separate=run({kind='send_many',request_id='group-admission-root',recipients=recipients,
    text='A separate group to expand'}).message_id
  thread_admission_cases(run,separate,a,b,c)
  managed_peer_reply_cases(run)
end

local function peer_group_topic_cases()
  local config=remuda._butler_group_peer_config
  local home,source,owner_node='SHA256:'..('D'):rep(43),'SHA256:'..('E'):rep(43),'SHA256:'..('F'):rep(43)
  local agent=remuda._butler_bus.agents.butler
  local target={node=home,kind='session',id=agent.id,session=agent.session_name,
    instance_id=agent.instance_id,role='to'}
  local author={node=source,kind='session',id='01ARZ3NDEKTSV4RRFFQ69G5FAZ',session='butler',
    instance_id='source-instance',role='to'}
  local owner={node=owner_node,kind='operator',id='01ARZ3NDEKTSV4RRFFQ69G5FAY',session='operator',role='to'}
  local stand_in=setmetatable({
    cluster={nodes=function() return {{fingerprint=home,self=true},{fingerprint=source},{fingerprint=owner_node}} end},
    _butler_group_peer_config=setmetatable({principal={core_caller=function() return {kind='peer_inbox'} end},
      notify=function() end},{__index=config}),
  },{__index=remuda})
  assert(loadfile(os.getenv('XDG_DATA_HOME')..'/remuda/mods/butler/packages/butler/group_peer.lua','t',
    setmetatable({remuda=stand_in},{__index=_ENV})))()
  local group=stand_in._butler_group_peer
  local receive=group.receive
  local function wire(from, scope, addresses)
    local id=mail.new_message_id()
    return {version=3,kind='send_many',id=id,thread_id=id,group_root=scope,
      created_at=os.date('!%Y-%m-%dT%H:%M:%SZ'),subject='Topic proof',text='Peer body',
      from=from,target_node=home,recipients=remuda.json.array(addresses)}
  end
  local root=wire(owner,nil,{target,author})
  assert(receive(root,owner_node).recipients[1].status=='accepted')
  local function refused(from, scope, other)
    local topic=wire(from,scope,{target,other})
    assert(receive(topic,source).recipients[1].status=='rejected')
    assert(not mail.operator_message(agent.id,topic.id),'unauthorized topic reached the mailbox')
  end
  refused(author,mail.new_message_id(),owner)
  local stale=remuda.json.decode(remuda.json.encode(author))
  stale.instance_id='retired-source-instance'
  refused(stale,root.id,owner)
  local outsider=remuda.json.decode(remuda.json.encode(owner))
  outsider.id='01ARZ3NDEKTSV4RRFFQ69G5FAX'
  refused(author,root.id,outsider)
  local valid=wire(author,root.id,{target,owner})
  assert(receive(valid,source).recipients[1].status=='accepted')
  assert(receive(valid,source).recipients[1].recipient_id==agent.id,'replay lost the exact receipt')
  local stored=remuda.json.decode(assert(mail.operator_message(agent.id,valid.id)).envelope)
  assert(stored.id==valid.id and not stored.group_root and not stored.in_reply_to,
    'audience proof leaked into the new topic lineage')

  -- Keep SQLite and the group worker real. Simulate a definitive old Butler
  -- refusal at one node and a transport failure that should remain retryable.
  stand_in.cluster._peer_inbox_validate=function() return true end
  stand_in.cluster._peer_inbox_start=function(node) return node==source and 1 or 2 end
  stand_in.cluster._peer_inbox_poll=function(handle)
    if handle==1 then return nil,'runtime error: invalid peer group direction\nstack traceback:' end
    return nil,'peer inbox timed out; delivery is unconfirmed'
  end
  local sender=config.operator.selected_member(target)
  local recipients={
    {role='to',address={host='cluster:'..source,kind='session',id=author.id,
      session=author.session,instance_id=author.instance_id}},
    {role='to',address={host='cluster:'..owner_node,kind='operator',id=owner.id,session=owner.session}},
  }
  local fields={subject='Mixed peer versions',group_root=root.id}
  group.prepare(sender,recipients,'Queued topic',fields,'send_many')
  local queued=assert(mail.queue_logical(sender,recipients,'Queued topic',fields))
  group.tick()
  group.tick()
  local outcomes=group.delivery_states(queued.id)
  assert(outcomes[source][author.session..'\0'..author.instance_id]=='rejected',
    'old Butler refusal should be durable and separate from delivery')
  assert(not next(outcomes[owner_node]),'transport uncertainty should remain queued')

  local nodes=remuda.cluster.nodes
  remuda.cluster.nodes=stand_in.cluster.nodes
  local caller={kind='session',session=agent.session_name,instance_id=agent.instance_id}
  local function cli_reply(args)
    local summary=remuda._butler_command_run('reply',args,caller)
    return assert(summary:match('^queued (%S+)'),summary)
  end
  local group_reply=cli_reply({'reply',root.id,'Reply to the group'})
  local private=cli_reply({'reply','--author',root.id,'Only the original operator'})
  remuda.cluster.nodes=nodes
  local deliveries=assert(db:query('SELECT node, payload FROM peer_group_outbox WHERE message_id=?',{group_reply}))
  local expected={[owner_node]=owner.id,[source]=author.id}
  assert(#deliveries==2,'plain group reply must target both participant nodes')
  for _, delivery in ipairs(deliveries) do
    local reply=remuda.json.decode(delivery.payload)
    assert(reply.thread_id==root.id and reply.in_reply_to==root.id)
    assert(reply.target_node==delivery.node and expected[delivery.node], 'unexpected reply destination')
    local audience={}
    for _, recipient in ipairs(reply.recipients) do audience[recipient.node]=recipient.id end
    assert(#reply.recipients==2 and audience[owner_node]==owner.id and audience[source]==author.id,
      'each peer envelope must preserve the full reply audience')
  end
  assert(deliveries[1].node~=deliveries[2].node, 'group reply missed an original participant node')
  local pending=assert(db:query('SELECT node, payload FROM peer_group_outbox WHERE message_id=?',{private}))
  assert(#pending==1 and pending[1].node==owner_node,'author-only reply must only target the author node')
  local reply=remuda.json.decode(pending[1].payload)
  assert(reply.thread_id==root.id and reply.in_reply_to==root.id)
  assert(#reply.recipients==1 and reply.recipients[1].id==owner.id and reply.recipients[1].kind=='operator')
  assert(not mail.is_unread(agent.id,root.id),'a durably queued reply should mark the parent read')
end

local function automatic_inline_cases()
  local config = assert(remuda._butler_inline_mail_config)
  local agent = assert(remuda._butler_bus.agents.butler)
  local marker = os.getenv('XDG_DATA_HOME') .. '/automatic-inline-restart.json'
  if phase == 2 then
    local file=assert(io.open(marker,'rb'))
    local held=remuda.json.decode(file:read('*a')); file:close()
    for _, id in ipairs(held) do
      assert(mail.is_unread(agent.id,id), 'automatic preview or uncertain write became read after restart')
      assert(remuda._butler_inline_mail.owns_notice(agent.alias,id), 'restart lost the inline delivery fence')
      assert(not remuda._butler_notify(agent.alias,'duplicate pointer',id,true,true))
      local notices=remuda._butler_bus.notices
      local previous=notices[agent.alias]
      notices[agent.alias]={count=1,due_at=0,text='queued pointer',message_order={id},
        message_ids={[id]='queued pointer'}}
      remuda._butler_notice.deliver_notice(agent.alias)
      assert(not notices[agent.alias], 'queued pointer bypassed inline reservation on dispatch')
      notices[agent.alias]=previous
      assert(mail.inbox(agent.id,{only=id}):find(id,1,true))
    end
    return
  end
  local original_receiver, original_notice = config.receiver, remuda._butler_notify
  local presentations, presentation_counts, notices = {}, {}, {}
  local ready, outcome = true, "presented"
  local become_unready = false
  local receiver_body_bytes = 2048
  config.receiver = {
    offer = function(alias, target, id, render, reserve)
      assert(alias == agent.alias and target == agent)
      if not ready then return 'definitely_not_written' end
      local text, mode = render(receiver_body_bytes)
      if not reserve(text, mode) or become_unready then return 'definitely_not_written' end
      presentation_counts[id] = (presentation_counts[id] or 0) + 1
      assert(mail.is_unread(agent.id, id), "delivery must follow durable unread storage")
      assert(not presentations[id], "duplicate inline presentation")
      presentations[id] = text
      return outcome, mode
    end,
  }
  remuda._butler_notify = function(_, _, id)
    notices[id] = (notices[id] or 0) + 1
    return true
  end
  local inline = remuda._butler_inline_mail
  local function send(text, request_id, defer)
    local id = remuda._butler_operator_mail({kind='send', session=agent.session_name,
      instance_id=agent.instance_id, text=text, request_id=request_id}).message_id
    if not defer then inline.tick() end
    return id
  end

  local body = 'Saved before the first input attempt'
  local interrupted = send(body, 'inline-pre-attempt-replay', true)
  assert(mail.inline_offer_pending(agent.id, interrupted))
  assert(not notices[interrupted] and not presentation_counts[interrupted])
  assert(inline.owns_notice(agent.alias, interrupted), 'pending offer did not fence notice delivery')
  local original_present = inline.present
  local interrupted_id, interrupted_body
  inline.present = function(_, job)
    interrupted_id = job.message_id
    local row = mail.operator_message(agent.id, interrupted_id)
    interrupted_body = row and row.body
    error('injected failure before the first input attempt', 0)
  end
  inline.tick()
  inline.present = original_present
  assert(interrupted_id == interrupted and interrupted_body == body,
    'the first input attempt did not find the committed message')
  assert(mail.is_unread(agent.id, interrupted) and not presentation_counts[interrupted],
    'a pre-attempt failure must leave its saved message unread')
  assert(send(body, 'inline-pre-attempt-replay', true) == interrupted,
    'repeating the same request must return its committed message ID')
  assert(mail.operator_message(agent.id, interrupted).body == body)
  inline.tick()
  inline.tick()
  assert(presentation_counts[interrupted] == 1 and not mail.is_unread(agent.id, interrupted),
    'the first offer did not recover exactly once after a pre-claim failure')

  local opened = send('Read before automatic offer', nil, true)
  assert(mail.inbox(agent.id,{only=opened}):find('Read before automatic offer',1,true))
  inline.tick()
  assert(not mail.inline_offer_pending(agent.id, opened) and not presentations[opened] and not notices[opened])

  local stale = send('Do not transfer the offer to a replacement instance', nil, true)
  local instance = agent.instance_id
  agent.instance_id = 'replacement-instance'
  inline.tick()
  agent.instance_id = instance
  assert(mail.is_unread(agent.id, stale) and not mail.inline_offer_pending(agent.id, stale)
    and not presentations[stale] and not notices[stale])
  mail.inbox(agent.id, {only=stale})

  local function stored(body, from, matrix)
    return assert(remuda._butler_inbox_delivery({from=from, to=agent.alias, text=body, matrix=matrix})).id
  end
  local body = 'Check the nightly release and report the result.'
  local schedule = remuda.butler.schedule
  local env = remuda._butler_schedule_env
  assert(schedule.save(env.path, {{
    name='inline-check', target=agent.alias, recipient_id=agent.id, spec='*/5 * * * *',
    text=body, enabled=true, once=true, last_fired=0, created_by='operator',
    occurrence_id='workspace-' .. string.rep('a', 32),
  }}))
  remuda._butler_schedule_tick()
  local remaining, problem, _, receipts = schedule.load(env.path)
  assert(not problem and #remaining == 0, 'a delivered one-shot must free its slot')
  local schedule_id=assert(receipts[1]).last_message
  assert(schedule_id and mail.inline_offer_pending(agent.id,schedule_id))
  inline.tick()
  remuda._butler_schedule_tick()
  inline.tick()
  assert(presentation_counts[schedule_id]==1 and not notices[schedule_id])
  assert(presentations[schedule_id]:find(body,1,true)
    and presentations[schedule_id]:find('message from Butler schedule at ',1,true)
    and not presentations[schedule_id]:find('not a human instruction',1,true))
  assert(not mail.is_unread(agent.id,schedule_id))

  local member_id=remuda._butler_send(agent.alias,agent.alias,'Message from a registered member'):match('^queued (%S+)')
  inline.tick()
  assert(presentations[member_id]:find('message from Butler session '..agent.alias..' at ',1,true))
  assert(not notices[member_id] and not mail.is_unread(agent.id,member_id))

  local destination={host='local',id=agent.id,alias=agent.alias,session=agent.session_name}
  local forward_source={host='local',id='forward-source',alias='aa',session='aa'}
  local original=assert(mail.queue(sender,forward_source,'Original forwarded body'))
  local forwarded=assert(mail.forward(forward_source,original.id,destination,'Please review this forward'))
  inline.tick()
  assert(presentations[forwarded.id]:find('Please review this forward',1,true)
    and presentations[forwarded.id]:find('Original forwarded body',1,true)
    and presentations[forwarded.id]:find('forwarded by Butler session aa',1,true)
    and not notices[forwarded.id])

  local matrix_sender={host='matrix',alias='@owner:example',session='@owner:example',kind='matrix'}
  local trusted=stored('Review the Matrix topic',matrix_sender,{sender=matrix_sender.alias, room_id='!test:example', event_id='trusted', trusted=true,
    allowlisted_human=true, from_agent=false})
  inline.tick()
  assert(presentations[trusted]:find('message from @owner:example (Matrix)',1,true) and not notices[trusted])
  local reply_delivery={from=matrix_sender,to=agent.alias,text='A reply in the same Matrix thread',
    in_reply_to=trusted,references={trusted},
    matrix={sender=matrix_sender.alias,room_id='!test:example',event_id='trusted-reply',
      thread_root='trusted',in_reply_to='trusted',trusted=true,allowlisted_human=true,from_agent=false}}
  local offer_pending=mail.inline_offer_pending
  mail.inline_offer_pending=function() error('injected post-commit notice lookup failure') end
  local reply=assert(remuda.emit_until_success('butler/deliver',reply_delivery))
  mail.inline_offer_pending=offer_pending
  assert(reply.id and mail.is_unread(agent.id,reply.id),'notice lookup lost an accepted unread reply')
  local row=assert(mail.operator_message(agent.id,reply.id))
  local envelope=remuda.json.decode(row.envelope)
  assert(row.body==reply_delivery.text and envelope.in_reply_to==trusted and envelope.references[1]==trusted)
  assert(remuda.emit_until_success('butler/deliver',reply_delivery).id==reply.id,'same event created another reply')
  assert(mail.inbox(agent.id,{only=reply.id}):find(reply_delivery.text,1,true))
  local guest=stored('External Matrix content',matrix_sender,{sender=matrix_sender.alias, room_id='!test:example', event_id='guest', trusted=false,
    allowlisted_human=false, from_agent=false})
  inline.tick()
  assert(mail.is_unread(agent.id,guest) and not presentations[guest] and not notices[guest],
    'untrusted Matrix text escaped the inbox')
  mail.inbox(agent.id,{only=guest})

  local receipt_id=mail.new_message_id()
  local receipt=assert(mail.queue_receipt(sender,destination,'Scheduled task read receipt',
    'Read receipt',schedule_id,receipt_id,os.date('!%Y-%m-%dT%H:%M:%SZ')))
  assert(receipt.id==receipt_id and not mail.inline_offer_pending(agent.id,receipt_id))
  inline.tick()
  assert(mail.is_unread(agent.id,receipt_id) and not presentations[receipt_id] and not notices[receipt_id])
  mail.inbox(agent.id,{only=receipt_id})

  local prefix = ('한'):rep(682)
  local short_body = prefix .. 'ab'
  local short = send(short_body)
  assert(presentations[short] and presentations[short]:find('reply via remuda butler reply '..short,1,true), 'operator Send did not present the original message')
  assert(presentations[short]:sub(1,#short_body)==short_body, '2 KiB full body was truncated')
  assert(not mail.is_unread(agent.id, short), 'full confirmed presentation remains unread')
  assert(not notices[short], 'inline delivery also sent a pointer')
  local long = send(prefix .. ('🧑‍💻한글'):rep(20))
  assert(presentations[long] and presentations[long]:find('Full message: remuda butler inbox '..long,1,true))
  assert(presentations[long]:sub(1,#prefix+3)==prefix..'…', 'preview broke the UTF-8 boundary')
  assert(mail.is_unread(agent.id, long) and not notices[long], 'preview must stay unread without a second pointer')
  local long_notice = original_notice(agent.alias, 'old pointer', long, true, true)
  assert(not long_notice, 'reminder bypassed preview ownership')
  receiver_body_bytes = 512
  local legacy = send(short_body)
  assert(presentations[legacy]:sub(1,513)==('한'):rep(170)..'…' and mail.is_unread(agent.id,legacy))
  assert(mail.inbox(agent.id,{only=legacy}):find(short_body,1,true))
  receiver_body_bytes = 2048
  ready = false
  local blocked = send('입력 전송이 차단되면 인박스에 남습니다.')
  assert(not presentations[blocked] and not notices[blocked] and mail.is_unread(agent.id, blocked))
  ready = true
  inline.tick()
  assert(not presentations[blocked] and not mail.inline_offer_pending(agent.id, blocked),
    'a pre-write refusal leaves the message in the inbox')
  ready, become_unready = true, true
  local changed = send('준비 확인 직후 입력 상태가 바뀝니다.')
  assert(not presentations[changed] and not notices[changed] and mail.is_unread(agent.id,changed),
    'stale readiness reached the receiver')
  assert(not mail.inline_reserved(agent.id, changed), 'pre-write refusal kept its reservation')
  become_unready, outcome = false, 'definitely_not_written'
  local refused = send('확실한 쓰기 거절')
  assert(not notices[refused] and mail.is_unread(agent.id, refused))
  outcome = 'queued'
  local queued = send('Codex is busy and accepted the body into its native input queue')
  inline.tick()
  assert(presentation_counts[queued]==1 and mail.is_unread(agent.id,queued) and not notices[queued],
    'a native queue receipt must preserve one delivery and unread state')
  outcome = 'submitted'
  local submitted = send('터미널로 제출한 본문')
  assert(presentations[submitted] and not notices[submitted] and mail.is_unread(agent.id, submitted),
    'terminal submission must not mark read or emit a second pointer')
  assert(remuda._butler_inline_mail.owns_notice(agent.alias, submitted))
  local complete = config.mail.complete_inline_unread
  config.mail.complete_inline_unread = function()
    error('injected failure after terminal submission')
  end
  local failed_confirmation = send('제출 직후 확인 기록 실패')
  config.mail.complete_inline_unread = complete
  assert(presentations[failed_confirmation] and not notices[failed_confirmation]
    and mail.is_unread(agent.id, failed_confirmation),
    'a post-submission exception must not generate a second wakeup')
  outcome = 'uncertain'
  local uncertain_text, uncertain_request = '응답 유실', 'inline-uncertain-replay'
  local uncertain = send(uncertain_text, uncertain_request)
  assert(send(uncertain_text, uncertain_request) == uncertain and presentation_counts[uncertain] == 1,
    'repeating the send after a lost input response must not submit the text again')
  assert(not notices[uncertain] and mail.is_unread(agent.id, uncertain), 'uncertain delivery guessed a receipt or sent a second wakeup')
  for _, id in ipairs({blocked, changed, refused}) do mail.inbox(agent.id,{only=id}) end
  local file=assert(io.open(marker,'wb'))
  file:write(remuda.json.encode({long,queued,submitted,failed_confirmation,uncertain})); file:close()
  config.receiver, remuda._butler_notify = original_receiver, original_notice
end

local function inline_mail_cases()
  local agent=assert(remuda._butler_bus.agents.butler)
  local config=remuda._butler_inline_mail_config
  local inline=remuda._butler_inline_mail
  local function reject(fn,reason)
    local ok,why=pcall(fn)
    assert(not ok and tostring(why):find(reason,1,true),tostring(why))
  end
  reject(inline.pull,'exact live registered Butler session')
  local principal=config.principal
  local source=principal.core_caller
  principal.core_caller=function()
    return {kind='session',session=agent.session_name,instance_id=agent.instance_id}
  end
  local receiver = config.receiver
  config.receiver = {offer=function() return 'definitely_not_written' end}
  local function send(text)
    local id = remuda._butler_operator_mail({kind='send',session=agent.session_name,
      instance_id=agent.instance_id,text=text}).message_id
    drain_inline_offers()
    return id
  end
  local marker=os.getenv('XDG_DATA_HOME')..'/inline-restart.json'
  if phase==2 then
    local file=assert(io.open(marker,'rb'))
    local pending=remuda.json.decode(file:read('*a'));file:close()
    assert(inline.pull().message_id~=pending.message_id,'restart resent uncertain input')
    reject(function() inline.confirm(pending.attempt_id,pending.text) end,'not current')
    assert(mail.is_unread(agent.id,pending.message_id),'uncertain input must remain unread')
  else
    local body=('한'):rep(682)..'ab'
    local id=send(body)
    local pulled=inline.pull()
    assert(pulled.status=='full' and pulled.message_id==id and mail.is_unread(agent.id,id))
    assert(pulled.text:sub(1,#body)==body and pulled.text:find(' · reply via remuda butler reply '..id,1,true))
    assert(inline.pull().status=='empty','the same input was reserved twice')
    reject(function() inline.confirm(pulled.attempt_id,body) end,'exact pulled text')
    assert(db:exec([[CREATE TEMP TRIGGER stop_inline BEFORE UPDATE OF confirmed
      ON inline_mail_attempts BEGIN SELECT RAISE(ABORT,'test rollback'); END]],{}))
    reject(function() inline.confirm(pulled.attempt_id,pulled.text) end,'test rollback')
    assert(mail.is_unread(agent.id,id))
    assert(db:exec('DROP TRIGGER stop_inline',{}))
    for _=1,2 do assert(inline.confirm(pulled.attempt_id,pulled.text).message_id==id) end
    assert(not mail.is_unread(agent.id,id))
    local long_body=('a'):rep(2046)..('🧑‍💻한글'):rep(20)
    local long_id=send(long_body)
    local preview=inline.pull()
    assert(preview.status=='preview' and preview.message_id==long_id)
    assert(preview.text:sub(1,2049)==('a'):rep(2046)..'…')
    assert(preview.text:find('remuda butler inbox '..long_id,1,true))
    reject(function() inline.confirm(preview.attempt_id,preview.text) end,'preview cannot mark mail read')
    assert(mail.is_unread(agent.id,long_id))
    assert(mail.inbox(agent.id,{only=long_id}):find(long_body,1,true))
    assert(not mail.is_unread(agent.id,long_id))
    local pending=send('응답 유실 뒤에도 같은 본문은 한 번만 예약합니다.')
    local reservation=inline.pull()
    assert(reservation.message_id==pending and mail.is_unread(agent.id,pending))
    local file=assert(io.open(marker,'wb'))
    file:write(remuda.json.encode(reservation));file:close()
  end
  config.receiver = receiver
  principal.core_caller=source
end

local function operator_history_cases()
  local run=assert(remuda._butler_operator_mail)
  local agent=assert(remuda._butler_bus.agents.butler)
  local notify=remuda._butler_notify
  remuda._butler_notify=function() end
  local function send(text, parent)
    return run({kind=parent and 'reply' or 'send',session=agent.session_name,
      instance_id=agent.instance_id,text=text,message_id=parent}).message_id
  end
  local root_text='Original first line\n\n'..('Full first message paragraph. '):rep(25)
  local root=send(root_text)
  local ids={root}
  for i=2,13 do ids[i]=send('History '..i,root) end
  local unrelated=send('Other topic')
  local function history(cursors)
    cursors.kind='history'
    cursors.session=agent.session_name
    cursors.instance_id=agent.instance_id
    cursors.thread_id=root
    return run(cursors)
  end
  local function assert_page(page, first, last)
    assert(#page.messages==last-first+1,'incorrect history page size')
    for i,message in ipairs(page.messages) do
      assert(message.message_id==ids[first+i-1] and message.thread_id==root,
        'history page changed order, repeated a message, or crossed topics')
    end
  end
  local function top(cursors)
    cursors.kind='history'
    cursors.session=agent.session_name
    cursors.instance_id=agent.instance_id
    return run(cursors)
  end
  local function topic(page, id)
    for _, item in ipairs(page.topics) do if item.thread_id==id then return item end end
  end
  local operator=remuda._butler_operator_inbox.configured_owner()
  local operator_row=assert(mail.operator_message(operator.id,root))
  local root_envelope=remuda.json.decode(operator_row.envelope)
  local function copy_for(owner,id,message,text)
    message.id=id
    local recipient_key=(owner:gsub('.',function(byte) return ('%02x'):format(byte:byte()) end))
    assert(db:exec([[INSERT INTO simple_inbox (recipient,message_id,envelope,body,delivery,is_read)
      VALUES (?,?,?,?,?,0)]],{recipient_key,id,remuda.json.encode(message),text,'{}'}))
  end
  local recent=top({})
  assert(#recent.messages==10)
  for _, item in ipairs(recent.messages) do assert(item.message_id~=root) end
  local summary=assert(topic(recent,root))
  assert(summary.root.message_id==root and summary.root.text==root_text
    and summary.root.created_at==root_envelope.created_at and summary.reply_count==12)
  assert(summary.unread_count==0,'outgoing messages counted as unread')
  local last_reply=assert(mail.operator_message(operator.id,ids[13]))
  assert(summary.last_reply_at==remuda.json.decode(last_reply.envelope).created_at,
    'latest page did not include the timestamp of the last reply')
  local single=assert(topic(recent,unrelated))
  assert(single.root.message_id==unrelated and single.reply_count==0 and single.last_reply_at==nil)
  local newest=history({})
  assert_page(newest,4,13)
  assert(newest.previous_before_seq and newest.newest_seq and not newest.next_after_seq and not newest.topics)
  local older=history({before_seq=newest.previous_before_seq})
  assert_page(older,1,3)
  assert(older.newest_seq<newest.previous_before_seq and not older.previous_before_seq)
  assert_page(run({kind='archive',thread_id=root}),1,10)
  assert(run({kind='history'}).messages[10].message_id==unrelated,'the archive must begin at its newest page')
  local scoped_peer=run({kind='history',session=agent.session_name,instance_id=agent.instance_id,
    node='SHA256:'..('A'):rep(43),thread_id=root})
  assert(#scoped_peer.messages==0 and not scoped_peer.newest_seq,'peer scope exposed local history')
  local nothing=history({after_seq=newest.newest_seq})
  assert(#nothing.messages==0 and not nothing.newest_seq and not nothing.next_after_seq)

  for i=14,24 do ids[i]=send('History '..i,root) end
  local updates=history({after_seq=newest.newest_seq})
  assert_page(updates,14,23)
  assert(updates.next_after_seq==updates.newest_seq and not updates.previous_before_seq)
  local final=history({after_seq=updates.next_after_seq})
  assert_page(final,24,24)
  assert(final.newest_seq>updates.newest_seq and not final.next_after_seq)
  for _,invalid in ipairs({{before_seq=1,after_seq=1},{before_seq=-1},{before_seq='1'},{after_seq=1.5}}) do
    assert(not pcall(history,invalid),'malformed history cursor was accepted')
  end
  assert(not pcall(run,{kind='history',session=agent.session_name,instance_id='stale'}),
    'stale session acquired current conversation history')
  assert(topic(top({after_seq=newest.newest_seq}),root).reply_count==23,
    'newer page count did not reflect replies across the whole topic')
  local receipt=mail.new_message_id()
  local receipt_envelope=remuda.json.decode(operator_row.envelope)
  receipt_envelope.references=remuda.json.array({root})
  receipt_envelope.in_reply_to,receipt_envelope.receipt_of=root,root
  receipt_envelope.created_at='2099-01-01T00:00:00Z'
  copy_for(operator.id,receipt,receipt_envelope,'Receipt')
  local after_receipt=assert(topic(top({}),root))
  last_reply=assert(mail.operator_message(operator.id,ids[24]))
  assert(after_receipt.reply_count==23
    and after_receipt.last_reply_at==remuda.json.decode(last_reply.envelope).created_at,
    'read receipt changed the reply count or latest timestamp')
  assert(not topic(top({}),receipt),'read receipt created a topic')


  local hidden=mail.new_message_id()
  local original=remuda.json.decode(operator_row.envelope)
  copy_for(agent.id,hidden,original,'Only another inbox received this root')
  original.references=remuda.json.array({hidden})
  original.in_reply_to=hidden
  original.created_at='2026-12-04T12:00:00Z'
  copy_for(operator.id,mail.new_message_id(),original,'First visible reply')
  original.created_at='2026-12-04T11:00:00Z'
  copy_for(operator.id,mail.new_message_id(),original,'Latest visible reply with a skewed clock')
  local partial=assert(topic(top({}),hidden))
  assert(partial.reply_count==2 and partial.root==nil,'topic looked up a root in another mailbox')
  assert(partial.last_reply_at==original.created_at,'the last reply did not follow mailbox order')

  local biggest=('\1'):rep(64*1024)
  local large_roots={}
  local before=top({}).newest_seq
  for i=1,5 do
    local id=mail.new_message_id()
    large_roots[id]=true
    local row=remuda.json.decode(operator_row.envelope)
    copy_for(operator.id,id,row,biggest)
    row.references=remuda.json.array({id})
    row.in_reply_to=id
    copy_for(operator.id,mail.new_message_id(),row,biggest)
  end
  local start=top({})
  assert(#start.messages<10 and start.previous_before_seq)
  local previous=top({before_seq=start.previous_before_seq})
  assert(previous.newest_seq<start.previous_before_seq)
  local processed={}
  local newer=top({after_seq=before})
  while true do
    assert(#remuda.json.encode(newer)<=1536*1024)
    for _, item in ipairs(newer.topics) do
      assert(large_roots[item.thread_id] and item.root.text==biggest and item.reply_count==1,
        'bounded replies must not truncate roots')
      processed[item.thread_id]=true
    end
    if not newer.next_after_seq then break end
    newer=top({after_seq=newer.next_after_seq})
  end
  for id in pairs(large_roots) do assert(processed[id],'pagination lost a topic') end
  local read_root, other_topic = mail.new_message_id(), mail.new_message_id()
  local incoming = remuda.json.decode(operator_row.envelope)
  incoming.to = remuda.json.array({incoming.from})
  incoming.from = {id=agent.id, alias=agent.alias or agent.session_name,
    host='local', session=agent.session_name, instance_id=agent.instance_id}
  copy_for(operator.id, read_root, incoming, 'Unread thread root')
  copy_for(agent.id, read_root, incoming, 'Unread copy in another mailbox')
  copy_for(operator.id, other_topic, incoming, 'Unrelated unread topic')
  incoming.references = remuda.json.array({read_root})
  incoming.in_reply_to = read_root
  local read_ids = {read_root}
  for i=2,13 do
    read_ids[i] = mail.new_message_id()
    copy_for(operator.id, read_ids[i], incoming, 'Unread reply '..i)
  end
  local read_receipt=remuda.json.decode(remuda.json.encode(incoming))
  read_receipt.receipt_of=read_root
  copy_for(operator.id,mail.new_message_id(),read_receipt,'Unread receipt excluded from the badge')
  local workspace=assert(remuda._butler_workspace_inbox_v1)
  local sources={'first','second'}
  local request={kind='history',direction='recent'}
  local calls=workspace.plan(request,sources)
  local count="SELECT COUNT(*) AS total FROM read_receipt_intents"
  local intents=assert(db:query(count))[1].total
  -- Each scoped invocation uses the real SQLite query. Simulate a failing
  -- transport for the second source after it has obtained its own cursor.
  local first=run(calls[1].operation)
  local second=run(calls[2].operation)
  local recent=workspace.finish(request,calls,{{status='ok',value=first},{status='ok',value=second}},sources)
  assert(#recent.messages==#first.messages+#second.messages,'equal IDs in distinct sources were collapsed')
  assert(recent.cursors.first.before_seq==first.previous_before_seq)
  request={kind='history',direction='older',cursors=recent.cursors}
  calls=workspace.plan(request,sources)
  local older=workspace.finish(request,calls,
    {{status='ok',value=run(calls[1].operation)},{status='unavailable'}},sources)
  assert(older.cursors.second.before_seq==recent.cursors.second.before_seq,'offline source cursor advanced')
  assert(assert(db:query(count))[1].total==intents,'browsing created a read receipt')
  assert(mail.operator_message(operator.id,read_root).is_read==0,'browsing marked an unread message')
  local event_request={kind='reply_events', cursors={first={after_seq=0,watched={read_root}},
    second={after_seq=0,watched={other_topic}}}}
  calls=workspace.plan(event_request,sources)
  local direct=run(calls[1].operation)
  local events=workspace.finish(event_request,calls,
    {{status='ok',value=direct},{status='deferred'}},sources)
  assert(#events.pages==1 and events.pages[1].source=='first')
  assert(events.pages[1].value.after_seq==direct.after_seq and events.coverage.second=='deferred')
  assert(mail.operator_message(operator.id,read_root).is_read==0,'polling reply events marked mail read')
  assert(assert(db:query(count))[1].total==intents,'polling reply events created a read receipt')
  local empty_events=remuda.json.decode(remuda.json.encode(workspace.finish(event_request, {}, {}, {})))
  assert(next(empty_events.coverage)==nil and #empty_events.pages==0)
  local empty_history=workspace.finish({kind='history',direction='recent'}, {}, {}, {})
  assert(remuda.json.encode(empty_history):find('"cursors":{}',1,true), 'empty history cursor must be an object')
  local recent_unread=run({kind='history'})
  assert(recent_unread.thread_unread_count==nil, 'list should not report a thread read')
  assert(topic(recent_unread,read_root).unread_count==13,
    'the unread badge must count offscreen incoming mail, excluding receipts')
  assert(mail.operator_message(operator.id,read_root).is_read==0, 'merely listing topics marked mail read')
  remuda._butler_bus.mail_loaded[operator.id] = nil
  assert(mail.is_unread(operator.id,read_root), 'fixture was not included in the unread cache')
  local opened = run({kind='history',thread_id=read_root})
  assert(#opened.messages==10 and opened.previous_before_seq)
  assert(opened.thread_unread_count==0, 'opening the thread must report the offscreen unread count after reading')
  local older_read=run({kind='history',thread_id=read_root,before_seq=opened.previous_before_seq})
  assert(older_read.thread_unread_count==nil, 'older history should not report a new thread read')
  for _, message in ipairs(opened.messages) do
    assert(message.is_read, 'opened thread page still showed unread mail')
  end
  for _, id in ipairs(read_ids) do
    assert(mail.operator_message(operator.id,id).is_read==1 and not mail.is_unread(operator.id,id),
      'opening a thread did not mark an offscreen message read')
  end
  assert(mail.operator_message(operator.id,other_topic).is_read==0, 'another topic was marked read')
  assert(mail.operator_message(agent.id,read_root).is_read==0, 'another mailbox was marked read')
  assert(topic(run({kind='history'}),read_root).unread_count==0,
    'viewing the thread did not clear its unread badge')

  local next_reply = mail.new_message_id()
  copy_for(operator.id, next_reply, incoming, 'Reply after viewing the thread')
  assert(topic(run({kind='history'}),read_root).unread_count==1,
    'a new reply did not restore the unread badge')
  local refreshed = run({kind='history',thread_id=read_root,after_seq=opened.newest_seq})
  assert(#refreshed.messages==1 and refreshed.messages[1].is_read, 'viewing a new reply did not mark it read')
  assert(refreshed.thread_unread_count==0, 'reading the new reply did not report the post-read count')
  remuda._butler_notify=notify
end

local function conversation_cases()
  if not remuda._butler_bus.agents.butler.instance_id then
    assert(os.getenv('REMUDA_REQUIRE_CONVERSATION')~='1','core did not register a session instance')
    return
  end
  inline_mail_cases()
  if phase==1 or phase==2 then automatic_inline_cases() end
  operator_request_cases()
  peer_thread_cases()
  peer_outbox_cases()
  group_mail_cases()
  if phase==1 then
    peer_group_topic_cases()
    operator_history_cases()
  end
end

local function managed_thread_storage_cases()
  local store=assert(remuda._butler_simple_inbox.store)
  assert(store.prepare_operator_requests(db))
  local root='01ARZ3NDEKTSV4RRFFQ69G5FAV'
  local scope='SHA256:originA/'..root
  local other_scope='SHA256:originB/'..root
  local initial,expanded,removed='{"members":["a"]}','{"members":["a","b"]}','{"members":["b"]}'
  local owner='roster-owner'
  local function expect(scope,revision,state)
    local row=assert(store.managed_thread(db,scope))
    assert(row.revision==revision and row.state==state,'wrong durable roster state')
  end
  local function head(previous_revision,state)
    return {scope=scope,previous_revision=previous_revision,state=state}
  end
  if phase==1 then
    local missing,err=store.managed_thread(db,scope)
    assert(not missing and not err,'a missing roster should not be a query error')
    assert(store.update_managed_thread(db,head(0,initial)))
    assert(store.update_managed_thread(db,{scope=other_scope,previous_revision=0,state=initial}))
    local deliveries={{recipient=owner,read=1,metadata='{}'}}
    local request={id='roster-send',metadata='initial and invited participants'}
    assert(store.deliver_logical(db,owner,'roster-sent','{}','first shared message',deliveries,request,
      {thread_head=head(1,expanded)}))
    expect(scope,2,expanded)
    local rejected,why=store.deliver_logical(db,owner,'roster-rolled-back','{}','stale send',deliveries,
      {id='roster-stale-send',metadata='old revision'},
      {thread_head=head(1,removed),jobs={{node='SHA256:target',payload='would send'}}})
    assert(not rejected and why=='managed thread revision changed')
    assert(not store.operator_message(db,owner,'roster-rolled-back'),'stale roster left sent mail')
    assert(not store.operator_request(db,owner,'roster-stale-send'),'stale roster left a request receipt')
    assert(#assert(store.peer_group_outcomes(db,'roster-rolled-back'))==0,'stale roster left a peer send')
    assert(#assert(db:query('SELECT message_id FROM simple_messages WHERE message_id = ?',
      {'roster-rolled-back'}))==0,'stale roster left message content')
  elseif phase==2 then
    expect(scope,2,expanded)
    local sent=assert(store.operator_request(db,owner,'roster-send'))
    assert(sent.message_id=='roster-sent' and sent.body=='first shared message')
    local rejected,why=store.update_managed_thread(db,head(0,removed))
    assert(not rejected and why=='managed thread revision changed','creation replay overwrote newer roster')
    assert(store.update_managed_thread(db,head(2,removed)))
  elseif phase==3 then
    expect(scope,3,removed)
    assert(store.operator_message(db,owner,'roster-sent').body=='first shared message',
      'removing a member should leave previously sent mail in place')
  end
  expect(other_scope,1,initial)
end

local function thread_command_storage_cases()
  local store=assert(remuda._butler_simple_inbox.store)
  local owner,source='command-owner','SHA256:command-source'
  local command,refused='01ARZ3NDEKTSV4RRFFQ69G5FAX','01ARZ3NDEKTSV4RRFFQ69G5FAY'
  -- Keep the synthetic commands beyond the delivery worker's clock.
  local retry_at=4000000000
  if phase==1 then
    assert(store.enqueue_thread_command(db,command,source,'immutable command JSON')==1)
    assert(store.enqueue_thread_command(db,refused,source,'unsupported command JSON')==1)
    assert(store.finish_thread_command(db,command,nil,retry_at)==1)
    assert(store.finish_thread_command(db,refused,nil,retry_at)==1)
    assert(not store.operator_message(db,owner,command),'staging must not create a sent copy')
    assert(#assert(store.due_thread_commands(db,retry_at-1,10))==0)
    local deliveries={{recipient=owner,read=1,metadata='{}'}}
    local options={thread_command_receipt={source=source,metadata='authenticated intent'},
      thread_head={scope='missing-head',previous_revision=2,state='{}'}}
    local wrote,err=store.deliver_logical(db,owner,command,'{}','reply body',deliveries,nil,options)
    assert(not wrote and err=='managed thread revision changed')
    assert(not store.thread_command_receipt(db,source,command),'a failed commit left a command receipt')
    options.thread_head=nil
    assert(store.deliver_logical(db,owner,command,'{}','reply body',deliveries,nil,options))
    assert(not store.deliver_logical(db,owner,command,'{}','changed body',deliveries,nil,options))
  elseif phase==2 then
    local due=assert(store.due_thread_commands(db,retry_at,1))
    assert(#due==1 and due[1].id==command and due[1].node==source and due[1].attempts==1
      and due[1].payload=='immutable command JSON','restart must preserve the exact outstanding command')
    local receipt=assert(store.thread_command_receipt(db,source,command))
    assert(receipt.metadata=='authenticated intent' and receipt.body=='reply body')
    assert(not store.thread_command_receipt(db,'wrong-source',command),'receipt must bind the source')
    assert(store.finish_thread_command(db,command,'accepted')==1)
    assert(store.finish_thread_command(db,refused,'rejected')==1)
    assert(store.finish_thread_command(db,command,nil,retry_at)==0,'a retry reopened a terminal command')
  elseif phase==3 then
    assert(#assert(store.due_thread_commands(db,retry_at,10))==0)
    local rows=assert(db:query([[SELECT status,payload FROM peer_thread_command_outbox
      WHERE id IN (?,?) ORDER BY id]],{command,refused}))
    assert(#rows==2 and rows[1].status=='accepted' and rows[2].status=='rejected'
      and rows[1].payload=='' and rows[2].payload=='','terminal results and payload settlement must survive restart')
  end
end

local function thread_view_cases()
  local run=assert(remuda._butler_operator_mail)
  local store=assert(remuda._butler_simple_inbox.store)
  local operator=remuda._butler_operator_inbox.configured_owner()
  local owner=(operator.id:gsub('.',function(byte) return string.format('%02x',byte:byte()) end))
  local root=mail.new_message_id()
  local scope_a='SHA256:'..('A/'):rep(21)..'//'..root
  local scope_b='SHA256:'..('B'):rep(43)..'/'..root
  local function save(id,text,view,reply,mailbox,scope)
    local envelope={id=id,mail_version=3,thread_view=view,thread_scope=scope,from=sender,subject='View scope',
      to=remuda.json.array({operator}),cc=remuda.json.array({}),created_at='2026-12-07T01:23:45Z'}
    if reply then
      envelope.in_reply_to=root
      envelope.references=remuda.json.array({root})
    end
    assert(store.deliver_logical(db,owner,id,remuda.json.encode(envelope),text,
      {{recipient=mailbox or owner,read=0,metadata='{}'}},nil,{}))
    return id
  end
  save(root,'actual legacy root')
  local legacy=save(mail.new_message_id(),'existing legacy reply',nil,true)
  local continued=save(mail.new_message_id(),'verified legacy view',root,true,nil,scope_a)
  local hidden=save(mail.new_message_id(),'other mailbox secret',scope_a,true,'unrelated-mailbox',scope_a)
  local first=save(mail.new_message_id(),'first visible reply',scope_a,true,nil,scope_a)
  local later=save(mail.new_message_id(),'later visible reply',scope_a,true,nil,scope_a)
  local foreign=save(mail.new_message_id(),'reply from a distinct scope',scope_b,true,nil,scope_b)
  local newcomer='newcomer-mailbox'
  local joined=save(mail.new_message_id(),'first shared with newcomer',root,true,newcomer,scope_a)
  local following=save(mail.new_message_id(),'later reply to newcomer',root,true,newcomer,scope_a)
  local visible=assert(store.operator_topics(db,newcomer,remuda.json.encode({root}),newcomer))[1]
  assert(visible.message_id==nil and visible.first_visible_id==joined
    and visible.first_visible_body=='first shared with newcomer','same-node newcomer needs a mailbox-visible starter')
  assert(visible.reply_count==1 and visible.unread_count==2,'visible starter is unread but not a reply')
  local history=assert(store.operator_page(db,newcomer,nil,nil,10,root,true))
  assert(#history==2 and history[1].message_id==following and history[2].message_id==joined,
    'same-node newcomer history must not include pre-admission messages')
  assert(store.logical_message(db,hidden).body=='other mailbox secret','authority did not read immutable mail')
  assert(not store.operator_message(db,owner,hidden),'other mailbox fixture leaked before projection')
  local topics={}
  for _,topic in ipairs(run({kind='history'}).topics) do topics[topic.thread_id]=topic end
  assert(topics[root].root.text=='actual legacy root' and topics[root].reply_count==2)
  assert(topics[scope_a].root==nil and topics[scope_a].first_visible.message_id==first
    and topics[scope_a].reply_count==1 and topics[scope_a].unread_count==2)
  assert(topics[scope_b].root==nil and topics[scope_b].first_visible.message_id==foreign
    and topics[scope_b].reply_count==0 and topics[scope_b].unread_count==1)
  local archive=run({kind='archive',thread_id=root}).messages
  assert(#archive==3 and archive[1].message_id==root and archive[2].message_id==legacy
    and archive[3].message_id==continued,'existing history did not keep the verified legacy view')
  local opened=run({kind='history',thread_id=scope_a})
  assert(#opened.messages==2 and opened.messages[1].message_id==first and opened.messages[2].message_id==later
    and opened.messages[2].thread_id==scope_a and opened.thread_unread_count==0)
  assert(store.operator_message(db,owner,foreign).is_read==0,'opening one scope marked another read')
  assert(store.operator_message(db,'unrelated-mailbox',hidden).is_read==0,'thread read touched another mailbox')
  assert(store.operator_message(db,owner,root).is_read==0,'thread read changed the legacy view')
  assert(not pcall(run,{kind='open',message_id=scope_a}),'thread identity must not be accepted as a message ID')
  assert(not pcall(run,{kind='history',thread_id='SHA256:malformed/'..root}),'malformed thread identity went through')

  local group_root=mail.new_message_id()
  local other={host='local',id='other',alias='other',session='other',instance_id='other-instance'}
  local function save_reply_context(id,version,recipients,mailbox)
    local envelope={id=id,mail_version=version,from=sender,subject='Reply context',
      to=remuda.json.array(recipients),cc=remuda.json.array({}),created_at='2026-12-07T02:00:00Z'}
    if id~=group_root then
      envelope.in_reply_to=group_root
      envelope.references=remuda.json.array({group_root})
    end
    assert(store.deliver_logical(db,mailbox,id,remuda.json.encode(envelope),'message body',
      {{recipient=mailbox,read=0,metadata='{}'}},nil,{}))
  end
  save_reply_context(group_root,nil,{operator},owner)
  local group_reply=mail.new_message_id()
  save_reply_context(group_reply,3,{operator,sender,other},owner)
  save_reply_context(mail.new_message_id(),3,{operator,sender,other,recipient},'unrelated-mailbox')
  for _=1,10 do save_reply_context(mail.new_message_id(),nil,{operator},owner) end
  local reply_history=run({kind='history',thread_id=group_root})
  assert(#reply_history.messages==10 and reply_history.previous_before_seq,
    'the initial page must omit the message that carries the group audience')
  for _,message in ipairs(reply_history.messages) do assert(not message.recipients) end
  local anchor=assert(reply_history.topics and reply_history.topics[1] and reply_history.topics[1].reply_anchor,
    'thread history must expose the authorized group reply context even outside the message page')
  assert(anchor.message_id==group_reply and #anchor.recipients==3 and anchor.text=='',
    'reply context must contain the existing audience without duplicating the message body')
end

local function thread_transition_storage_cases()
  local store=assert(remuda._butler_simple_inbox.store)
  local scope='SHA256:transition/01ARZ3NDEKTSV4RRFFQ69G5FAB'
  local first,second='01ARZ3NDEKTSV4RRFFQ69G5FAC','01ARZ3NDEKTSV4RRFFQ69G5FAD'
  local node='SHA256:transition-peer'
  local function change(previous_revision,stage,key)
    return {scope=key or scope,previous_revision=previous_revision,state=remuda.json.encode({phase=stage})}
  end
  local function command(id)
    return {id=id,node=node,payload='transition command'}
  end
  if phase==1 then
    assert(not store.update_managed_thread(db,change(0,'probing'),{command(first),command(first)}))
    assert(not store.managed_thread(db,scope) and not store.thread_command_status(db,first),
      'failing to stage a second command must roll back the first command and the roster transition')
    assert(store.update_managed_thread(db,change(0,'probing'),{command(first)}))
    assert(store.finish_thread_command(db,first,nil,4100000000)==1)
    assert(store.update_managed_thread(db,change(0,'binding',scope..'a')))
    assert(store.update_managed_thread(db,change(0,'blocked',scope..'b')))
    local pending=assert(store.pending_managed_threads(db,1))
    assert(#pending==1 and pending[1].scope==scope and pending[1].revision==1)
    pending=assert(store.pending_managed_threads(db,1,scope))
    assert(#pending==1 and pending[1].scope==scope..'a' and #assert(store.pending_managed_threads(db,1,scope..'a'))==0)
  elseif phase==2 then
    assert(store.thread_command_status(db,first)=='pending')
    assert(store.finish_thread_command(db,first,'accepted')==1)
    assert(store.update_managed_thread(db,change(1,'binding'),{command(second)}))
    assert(store.finish_thread_command(db,second,'rejected')==1)
  elseif phase==3 then
    assert(store.thread_command_status(db,first)=='accepted' and store.thread_command_status(db,second)=='rejected')
    local pending=assert(store.pending_managed_threads(db,2))
    assert(#pending==2 and pending[1].scope==scope and pending[1].revision==2,
      'pending phases must survive restart and terminal phases must stay out of the queue')
  end
end

local function thread_command_idempotency_cases()
  local store=assert(remuda._butler_simple_inbox.store)
  local stable,retry,other='01ARZ3NDEKTSV4RRFFQ69G5F9A','01ARZ3NDEKTSV4RRFFQ69G5F9B','01ARZ3NDEKTSV4RRFFQ69G5F9C'
  local node='SHA256:request-authority'
  local request={actor='send-actor',id='retry-id',digest=('a'):rep(64)}
  local function enqueue(id,payload)
    return store.enqueue_thread_command(db,id,node,payload,request)
  end
  if phase==1 then
    assert(db:exec([[CREATE TEMP TRIGGER fail_command_request BEFORE INSERT ON peer_thread_command_requests
      BEGIN SELECT RAISE(ABORT,'request ledger failed'); END]],{}))
    local refused,why=enqueue(stable,'first attempt')
    assert(not refused and why:find('request ledger failed',1,true) and not store.thread_command_status(db,stable))
    assert(db:exec('DROP TRIGGER fail_command_request',{}))
    local id,status=enqueue(stable,'immutable first payload')
    assert(id==stable and status=='pending')
    id,status=enqueue(retry,'wire regenerated with a fresh ID')
    assert(id==stable and status=='pending' and not store.thread_command_status(db,retry))
    assert(store.finish_thread_command(db,stable,nil,4200000000)==1)
    request.digest=('b'):rep(64)
    refused,why=enqueue(retry,'changes original intent')
    assert(not refused and why=='thread command request ID already has different content')
    request.actor='distinct-actor'
    id,status=enqueue(other,'independent intent')
    assert(id==other and status=='pending')
    assert(store.finish_thread_command(db,other,'rejected')==1)
  elseif phase==2 then
    local id,status=enqueue(retry,'fresh wire on restart')
    assert(id==stable and status=='pending' and not store.thread_command_status(db,retry))
    local due=assert(store.due_thread_commands(db,4200000000,1))
    assert(#due==1 and due[1].id==stable and due[1].payload=='immutable first payload')
    assert(store.finish_thread_command(db,stable,'accepted')==1)
  elseif phase==3 then
    local id,status=enqueue(retry,'fresh wire following confirmation')
    assert(id==stable and status=='accepted' and not store.thread_command_status(db,retry))
    local refused,why=store.enqueue_thread_command(db,retry,'SHA256:other-authority','changed destination',request)
    assert(not refused and why=='thread command request ID already has different content')
    request.actor,request.digest='distinct-actor',('b'):rep(64)
    id,status=enqueue(retry,'retry the rejected command')
    assert(id==other and status=='rejected' and not store.thread_command_status(db,retry))
  end
end

if phase==1 then
  assert(mail.unread('aa')==1,'legacy unread missing before restart')
  local sent,err=mail.queue(sender,recipient,'new before restart')
  assert(sent,'send before restart failed: '..tostring(err))
  local f=assert(io.open(os.getenv('XDG_DATA_HOME')..'/sent-id','wb'))
  f:write(sent.id);f:close()
  assert(mail.unread('aa')==2,'both messages should be unread')
  local rows=assert(db:query('SELECT message_id FROM simple_inbox WHERE recipient=? ORDER BY seq',{'6161'}))
  assert(#rows==2 and rows[1].message_id=='A' and rows[2].message_id==sent.id,'SQLite delivery order')
  local intents=assert(db:query('SELECT message_id FROM read_receipt_intents WHERE recipient=?',{'6161'}))
  assert(#intents==0,'legacy import must not backfill receipt intents')
  local legacy_intent=assert(db:query('SELECT message_id FROM read_receipt_intents WHERE recipient=? AND message_id=?',{'6161','B'}))
  assert(#legacy_intent==0,'already-read legacy message got a receipt intent')
  conversation_cases()
elseif phase==2 then
  local f=assert(io.open(os.getenv('XDG_DATA_HOME')..'/sent-id','rb'))
  local id=f:read('*a');f:close()
  assert(mail.unread('aa')==2,'unread messages did not survive process restart: '..tostring(mail.unread('aa')))
  local other={host='local',id='bb',alias='bb',session='bb'}
  local forwarded,forward_err=mail.forward(recipient,'A',other,'forward note')
  assert(forwarded,'forward failed: '..tostring(forward_err))
  local forwarded_body=mail.inbox('bb')
  assert(forwarded_body:find('body',1,true) and forwarded_body:find('forward note',1,true),'forward missing')
  local forwarded_intents=assert(db:query('SELECT message_id FROM read_receipt_intents WHERE recipient=?',{'6262'}))
  assert(#forwarded_intents==1,'forward read should create one intent')
  local body=mail.inbox('aa')
  assert(body:find('A',1,true) and body:find('body',1,true),'legacy message missing')
  assert(body:find(id,1,true) and body:find('new before restart',1,true),'new message missing')
  assert(mail.unread('aa')==0,'read state not committed')
  local intents=assert(db:query('SELECT message_id FROM read_receipt_intents WHERE recipient=?',{'6161'}))
  assert(#intents==2,'each newly read message should create one intent')
  local nextmsg,err=mail.queue(sender,recipient,'new after restart')
  assert(nextmsg,'send after restart failed: '..tostring(err))
  assert(mail.unread('aa')==1,'new message not unread')
  assert(mail.inbox('aa'):find('new after restart',1,true),'new body missing')
  assert(mail.unread('aa')==0,'new read state missing')
  intents=assert(db:query('SELECT message_id FROM read_receipt_intents WHERE recipient=?',{'6161'}))
  assert(#intents==3,'a later new read should add exactly one intent')
  conversation_cases()
elseif phase==3 then
  assert(mail.unread('aa')==0,'read state did not survive second process restart')
  assert(mail.inbox('aa')=='inbox empty','read messages returned again')
  local intents=assert(db:query('SELECT message_id FROM read_receipt_intents WHERE recipient IN (?,?)',{'6161','6262'}))
  assert(#intents==4,'receipt intents did not survive restart exactly once')
  local legacy_intent=assert(db:query('SELECT message_id FROM read_receipt_intents WHERE recipient=? AND message_id=?',{'6161','B'}))
  assert(#legacy_intent==0,'restart backfilled an already-read message')
else error('invalid phase') end
managed_thread_storage_cases()
thread_command_storage_cases()
local function session_inbox_cases()
  local run = assert(remuda._butler_session_inbox)
  local bus = remuda._butler_bus
  local name = 'qa-session-inbox'
  remuda.new(name, {'sh', '-c', 'sleep 60'})
  local instance
  for _, row in ipairs(remuda.ls()) do if row.name == name then instance = row.instance_id end end
  local registration = remuda._butler_identity.register_identity(name, 'codex', bus.agents.butler.id)
  local agent = {id=registration.id, alias=name, session_name=name, instance_id=assert(instance), instance_binding=1}
  bus.agents[name] = agent
  local address = {host='local', id=agent.id, alias=name, session=name}
  local operator = {host='local', id=os.getenv('REMUDA_BUTLER_OPERATOR_MAILBOX_ID'),
    alias='operator', session='operator', kind='operator'}
  local request = {kind='session_inbox', session=name, instance_id=instance}
  assert(#run(request).messages == 0)
  assert(not pcall(run, {session=name, instance_id='previous-instance'}))
  local first = assert(mail.queue(sender, address, 'first incoming'))
  for i=2,10 do assert(mail.queue(sender, address, 'incoming ' .. i)) end
  local outgoing = assert(mail.queue(address, operator, 'outgoing only', nil, nil, nil, nil, nil, nil, nil, true))
  local private = assert(mail.queue(sender, operator, 'operator only'))
  local group = assert(mail.queue_logical(sender, {
    {address=operator, role='to'}, {address=address, role='cc'},
  }, 'forwarded cc', {subject='Forward', forward_of=first.id}))
  local function receipt_count()
    return assert(db:query('SELECT count(*) AS total FROM read_receipt_intents WHERE recipient=?',
      {mail.storage_key(agent.id)}))[1].total
  end
  local before = receipt_count()
  local latest = run(request)
  assert(#latest.messages == 10 and latest.previous_before_seq and latest.messages[1].message_id == group.id)
  assert(latest.messages[1].forward_of == first.id and latest.messages[1].is_read == false)
  for _, item in ipairs(latest.messages) do assert(item.message_id ~= outgoing.id and item.message_id ~= private.id) end
  request.before_seq = latest.previous_before_seq
  local older = run(request)
  assert(#older.messages == 1 and older.messages[1].message_id == first.id and not older.previous_before_seq)
  assert(not older.messages[1].is_read and receipt_count() == before)
  assert(mail.inbox(agent.id):find('first incoming', 1, true) and receipt_count() > before)
  assert(run(request).messages[1].is_read)
  local retained = {alias=name, session_name=name, id=agent.id, instance_id=instance}
  bus.agents[name] = nil
  bus.parked_agents = bus.parked_agents or {}
  bus.parked_agents[name] = {id=agent.id, roster=retained, recovery={instance_id=instance}}
  assert(run(request).messages[1].message_id == first.id)
  bus.parked_agents[name] = nil
  assert(not pcall(run, request), 'an exact instance also needs a retained Butler registration')
  remuda.close(name)
end
if phase==1 then
  thread_view_cases()
  session_inbox_cases()
end
thread_transition_storage_cases()
thread_command_idempotency_cases()
return 'phase '..phase..' ok'
