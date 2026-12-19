local host=getmetatable(_G).__index.remuda
assert(assert(loadfile('tests/lib/isolated_test.lua'))()(host))

local function stage_inline_cases(index, db)
  local function expect_pending(id, instance)
    local rows = assert(index.inline_offers(db, 8))
    local row = rows[#rows]
    assert(row.message_id == id and row.instance_id == instance and row.recipient == '6161')
    assert(row.body == nil and row.envelope == nil, 'an offer must only reference the inbox')
  end

  assert(index.deliver(db, '6161', 'direct', '{}', 'direct body', '{}', nil, 'owner', 'direct-1') == 2)
  expect_pending('direct', 'direct-1')
  assert(index.inline_offer_pending(db, 'owner', 'direct') == false, 'sent copy cannot have an offer')
  assert(index.deliver(db, '6161', 'bad-pin', '{}', 'body', '{}', nil, 'owner', '') == nil)
  assert(index.operator_message(db, '6161', 'bad-pin') == nil, 'offer error must roll back delivery')
  assert(index.operator_message(db, 'owner', 'bad-pin') == nil, 'offer error must roll back sent copy')

  assert(index.prepare_operator_requests(db))
  local request = {id='request-1', metadata='request pin'}
  assert(index.deliver_operator_request(db, '6161', 'operator', '{}', 'body', '{}', 'owner', request, 'op-1'))
  expect_pending('operator', 'op-1')
  assert(index.operator_request(db, 'owner', request.id).message_id == 'operator')
  assert(index.deliver_operator_request(db, '6161', 'repeat', '{}', 'body', '{}', 'owner', request, 'op-1') == nil)
  assert(index.operator_message(db, '6161', 'repeat') == nil, 'duplicate ledger ID must roll back delivery')
  assert(index.inline_offer_pending(db, '6161', 'repeat') == false)

  assert(index.prepare_peer_deliveries(db))
  local peer = {source='peer-1', metadata='peer metadata', recipient_id='aa'}
  assert(index.deliver_peer(db, '6161', 'peer', '{}', 'body', '{}', peer, 'peer-1'))
  expect_pending('peer', 'peer-1')
  assert(index.peer_delivery(db, 'peer-1', 'peer').recipient_id == 'aa')

  local deliveries = {
    {recipient='owner', read=1, metadata='{}'},
    {recipient='6161', read=0, metadata='{}', inline_instance='group-1'},
    {recipient='6262', read=0, metadata='{}'},
  }
  assert(index.deliver_logical(db, 'owner', 'group', '{}', 'group body', deliveries, nil, {}))
  expect_pending('group', 'group-1')
  assert(index.operator_message(db, '6161', 'group').body == 'group body')
  assert(index.inline_offer_pending(db, '6262', 'group') == false)
end

local function check_inline_claims(index, db)
  assert(index.prepare_inline_attempts(db))
  local rows = assert(index.inline_offers(db, 1))
  assert(#rows == 1 and rows[1].message_id == 'direct', 'unstarted offers must survive restart in order')
  local candidates = assert(index.inline_candidates(db, '6161'))
  assert(#candidates == 1 and candidates[1].message_id == 'C', 'manual pulls must exclude pending offers')
  assert(index.reserve_inline(db, '6161', 'direct', 'direct-1', 'manual', 'digest', false) == 0)
  assert(index.reserve_inline(db, '6161', 'C', 'direct-1', 'manual', 'digest', false) == 1)

  assert(index.claim_inline_offer(db, '6161', 'direct', 'stale', 'attempt', 'digest', false) == 0)
  assert(index.inline_offer_pending(db, '6161', 'direct') == true)
  assert(index.claim_inline_offer(db, '6161', 'direct', 'direct-1', 'manual', 'digest', false) == nil)
  assert(index.inline_offer_pending(db, '6161', 'direct') == true, 'failed reservation must leave pending offer')
  local injected = {exec=function(_, sql, args)
    if sql:match('^DELETE FROM inline_mail_pending') then return nil, 'injected settlement failure' end
    return db:exec(sql, args)
  end}
  local claimed, err = index.claim_inline_offer(injected, '6161', 'direct', 'direct-1', 'attempt', 'digest', false)
  assert(claimed == nil and err == 'injected settlement failure')
  assert(index.inline_offer_pending(db, '6161', 'direct') == true)
  assert(index.inline_attempt(db, '6161', 'attempt') == nil, 'failed settlement must roll back the attempt')
  assert(index.claim_inline_offer(db, '6161', 'direct', 'direct-1', 'attempt', 'digest', false) == 1)
  assert(index.inline_offer_pending(db, '6161', 'direct') == false)
  assert(index.inline_attempt(db, '6161', 'attempt').instance_id == 'direct-1')
  assert(index.claim_inline_offer(db, '6161', 'direct', 'direct-1', 'repeat', 'digest', false) == 0)
  assert(index.operator_message(db, '6161', 'direct').is_read == 0, 'a claim is not a read receipt')

  assert(index.mark_read(db, '6161', 'operator'))
  assert(index.claim_inline_offer(db, '6161', 'operator', 'op-1', 'read', 'digest', false) == 0)
  assert(index.settle_inline_offer(db, '6161', 'operator', 'stale') == 0)
  assert(index.settle_inline_offer(db, '6161', 'operator', 'op-1') == 1)
  rows = assert(index.inline_offers(db, 8))
  assert(#rows == 2 and rows[1].message_id == 'peer' and rows[2].message_id == 'group')

  local retry = rows[1]
  assert(index.claim_inline_offer(db, retry.recipient, retry.message_id, retry.instance_id, 'retry', '', false) == 1)
  local write_fails = {exec=function(_, sql, args)
    if sql:match('^INSERT INTO inline_mail_pending') then return nil, 'retry insert refused' end
    return db:exec(sql, args)
  end}
  assert(index.defer_inline_offer(write_fails, retry.recipient, retry, 'retry', 100) == nil)
  assert(index.inline_reserved(db, retry.recipient, retry.message_id), 'failed restage deleted the existing fence')
  assert(index.defer_inline_offer(db, retry.recipient, retry, 'retry', 100) == 1)
  assert(index.record_inline_pty(db, 'attempt', 'direct-session') == 1)
  assert(index.set_inline_recheck(db, 'attempt', 0, 150) == 1)
  assert(index.set_inline_recheck(db, 'attempt', 0, 151) == 0, 'pending check must keep its original deadline')

  local refusal = {message_id='refused', instance_id='same'}
  local envelope = '{"from":{"host":"local","id":"sender"}}'
  assert(index.deliver(db, '6161', refusal.message_id, envelope, 'durable body', '{}', nil, nil, refusal.instance_id))
  assert(index.claim_inline_offer(db, '6161', refusal.message_id, refusal.instance_id, 'refusal', '', false) == 1)
  local status_fails = {exec=function(_, sql, args)
    if sql:match('^UPDATE simple_inbox SET inline_refusal') then return nil, 'status update refused' end
    return db:exec(sql, args)
  end}
  assert(index.finish_inline_refusal(status_fails, '6161', refusal, 'retry_exhausted', 'refusal') == nil)
  assert(index.inline_reserved(db, '6161', refusal.message_id), 'failed status write must preserve the attempt fence')
  assert(index.finish_inline_refusal(db, '6161', refusal, 'retry_exhausted', 'refusal') == 1)
end

local function check_peer_outbox_order(index, db)
  assert(index.prepare_peer_outbox(db))
  local function stage(id, instance)
    local payload = host.json.encode({to={kind='session', id='member', instance_id=instance}})
    assert(index.stage_peer_outbox(db, 'sender', id, '{}', 'body', '{}', 'peer', payload))
  end
  stage('first', 'same')
  stage('second', 'same')
  stage('independent', 'other')
  assert(index.retry_peer_outbox(db, 'first', 10))
  local due = assert(index.due_peer_outbox(db, 9, 8))
  assert(#due == 1 and due[1].message_id == 'independent', 'same peer recipient overtook a delayed head')
  assert(index.accept_peer_outbox(db, 'first', 'member'))
  due = assert(index.due_peer_outbox(db, 9, 8))
  assert(#due == 2 and due[1].message_id == 'second', 'acknowledgement must release the next peer send')
end

return {api='remuda-module-v1',state_version=1,
 initialize=function()
   local db,err=host.db.open('inbox',{migrations=true})
   assert(db,'native inbox open failed: '..tostring(err))
   return {db=db}
 end,
 start=function(state)
   local index=assert(loadfile('packages/butler/inbox_sqlite_simple.lua'))()
   local root=assert(os.getenv('SIMPLE_MAIL_ROOT'))
   local files={'6161.jsonl'}
   assert(index.import(state.db,root,files,host.json))
   local rows=assert(index.unread(state.db,'6161'))
   assert(#rows==1 and rows[1].message_id=='A' and rows[1].body=='body A')
   local count=assert(state.db:query("SELECT message_id,is_read FROM simple_inbox WHERE recipient=? ORDER BY seq",{'6161'}))
   assert(#count==2 and count[1].message_id=='B' and count[2].message_id=='A','import order')
   assert(index.mark_read(state.db,'6161','A'))
   assert(#assert(index.unread(state.db,'6161'))==0)
   assert(index.deliver(state.db,'6161','C','{"id":"C"}','body C','{"message_id":"C"}'))
   assert(state.db:close())
   state.db=assert(host.db.open('inbox',{migrations=true}))
   assert(index.import(state.db,root,files,host.json))
   rows=assert(index.unread(state.db,'6161'))
   assert(#rows==1 and rows[1].message_id=='C' and rows[1].body=='body C','restart must preserve reads and new mail')
   stage_inline_cases(index, state.db)
   assert(state.db:exec('ALTER TABLE inline_mail_pending DROP COLUMN retry_count', {}))
   assert(state.db:exec('ALTER TABLE inline_mail_pending DROP COLUMN due_at', {}))
   assert(index.prepare_inline_attempts(state.db))
   assert(state.db:exec('ALTER TABLE inline_mail_attempts DROP COLUMN outcome', {}))
   assert(state.db:exec('DROP INDEX inline_pty_recheck_due', {}))
   assert(state.db:exec('ALTER TABLE inline_pty_admissions DROP COLUMN recheck_at', {}))
   assert(state.db:exec('ALTER TABLE simple_inbox DROP COLUMN inline_refusal', {}))
   assert(state.db:close())
   state.db=assert(host.db.open('inbox',{migrations=true}))
   assert(index.import(state.db,root,files,host.json))
   check_inline_claims(index, state.db)
   assert(state.db:close())
   state.db=assert(host.db.open('inbox',{migrations=true}))
   assert(index.inline_offer_pending(state.db, '6161', 'direct') == false)
   assert(index.inline_reserved(state.db, '6161', 'direct') == true, 'started attempt must survive restart')
   assert(#assert(index.inline_offers(state.db, 8, nil, 99)) == 0, 'deferred head and its followers must survive restart')
   local due = assert(index.inline_offers(state.db, 1, nil, 100))[1]
   assert(due.message_id == 'peer' and due.retry_count == 1 and due.instance_id == 'peer-1',
     'restart lost the retry budget or changed the intended session')
   assert(index.claim_inline_offer(state.db, '6161', 'peer', 'replacement', 'replacement', '', false) == 0,
     'a new instance must not be allowed to claim the old offer')
   local scheduled = assert(index.recover_inline_pty(state.db))[1]
   assert(scheduled.recheck_at == 150 and scheduled.attempt_id == 'attempt'
     and scheduled.instance_id == 'direct-1', 'reopen lost the scheduled check or its host token')
   assert(index.set_inline_recheck(state.db, 'attempt', 150, 0) == 1)
   assert(#assert(index.recover_inline_pty(state.db)) == 0, 'consumed observations must not be scheduled again')
   local refused = assert(index.inline_delivery_status(state.db, '6161', 'refused', 'local', 'sender'))
   assert(refused.input == 'inbox_only' and refused.inline_refusal == 'retry_exhausted' and refused.is_read == 0)
   assert(not index.inline_reserved(state.db, '6161', 'refused'))
   check_peer_outbox_order(index, state.db)
   return 'simple SQLite import, read, and inline offer storage ok'
 end,
 stop=function(state) pcall(state.db.close,state.db) end}
