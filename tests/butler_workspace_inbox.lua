local inbox = dofile('packages/butler/workspace_inbox.lua')
local authorized = {'a', 'b'}
local function eq(actual, expected)
  assert(actual == expected, ('expected %s; got %s'):format(tostring(expected), tostring(actual)))
end
local function entry(id, time)
  return {message_id=id, created_at=time, is_read=false}
end
local function page(rows, previous, newest, more)
  return {status='ok', value={messages=rows, previous_before_seq=previous, newest_seq=newest, next_after_seq=more}}
end

local calls = inbox.plan({kind='history', direction='recent'}, authorized)
eq(#calls, 2)
for _, call in ipairs(calls) do
  eq(call.operation.kind, 'history')
  eq(call.operation.thread_id, nil)
  eq(call.operation.after_seq, nil)
end
local a, b = entry('same', '2026-12-23T00:00:00Z'), entry('same', '2026-12-23T00:00:00Z')
local result = inbox.finish({kind='history', direction='recent'}, calls, {
  page({a, a}, 8, 12), page({b}, 41, 41),
}, authorized)
eq(#result.messages, 2)
eq(result.messages[1].source, 'a')
eq(result.messages[2].source, 'b')
eq(result.messages[1].message.is_read, false)
eq(result.cursors.a.before_seq, 8)
eq(result.cursors.b.before_seq, 41)

local request = {kind='history', direction='older', cursors=result.cursors}
request.cursors.private = {before_seq=2}
calls = inbox.plan(request, authorized)
eq(#calls, 2)
eq(calls[1].operation.before_seq, 8)
eq(calls[2].operation.before_seq, 41)
local partial = inbox.finish(request, calls, {
  page({entry('older', '2026-12-22T00:00:00Z')}, nil, 7), {status='unavailable'},
}, authorized)
eq(partial.cursors.a.before_seq, nil)
eq(partial.cursors.a.newest_seq, 12)
eq(partial.cursors.b.before_seq, 41)
eq(partial.coverage.b, 'unavailable')
eq(partial.coverage.private, nil)
local resumed = inbox.plan({kind='history', direction='older', cursors=partial.cursors}, authorized)
eq(#resumed, 1)
eq(resumed[1].source, 'b')
eq(resumed[1].operation.before_seq, 41)

local single = inbox.plan({kind='history', direction='recent'}, {'default'})
eq(#single, 1)
eq(single[1].source, 'default')

local reply = {kind='reply_all', source='b', message_id='anchor', text='reply', request_id='id-1'}
calls = inbox.plan(reply, authorized)
eq(#calls, 1)
eq(calls[1].source, 'b')
eq(calls[1].operation.message_id, 'anchor')
eq(calls[1].request_id, 'id-1')
eq(inbox.finish(reply, calls, {{status='uncertain'}}).status, 'uncertain')
eq(inbox.finish(reply, calls, {{status='ok', value={message_id='sent'}}}).value.message_id, 'sent')
reply.source = 'private'
eq(#inbox.plan(reply, authorized), 0)
eq(inbox.finish(reply, {}, {}).status, 'denied')
local selected = {kind='scoped', source='b', operation={kind='list', session='agent', instance_id='i'}}
calls = inbox.plan(selected, authorized)
eq(#calls, 1)
eq(calls[1].source, 'b')
eq(calls[1].operation.instance_id, 'i')
local selected_result = inbox.finish(selected, calls, {page({a}, nil, 3)}, authorized)
eq(selected_result.value.messages[1], a)
selected.source = 'ungranted'
eq(#inbox.plan(selected, authorized), 0)
eq(inbox.finish(selected, {}, {}, authorized).status, 'denied')
local events = {kind='reply_events', cursors={a={after_seq=9,watched={'one'}},
  b={after_seq=40,watched={'two'}}, private={after_seq=50,watched={'secret'}}}}
calls = inbox.plan(events, authorized)
eq(#calls, 2)
eq(calls[1].operation.after_seq, 9)
eq(calls[1].operation.watched[1], 'one')
eq(calls[2].operation.after_seq, 40)
eq(calls[2].operation.watched[1], 'two')
local notices = inbox.finish(events, calls, {
  {status='ok',value={after_seq=12,events={},resolved={'one'}}}, {status='deferred'},
}, authorized)
eq(notices.coverage.a, 'ok')
eq(notices.coverage.b, 'deferred')
eq(notices.coverage.private, nil)
eq(#notices.pages, 1)
eq(notices.pages[1].source, 'a')
eq(notices.pages[1].value.resolved[1], 'one')
local selected_history = {kind='session_history',direction='older',target={session='agent', instance_id='exact',
  sources={a={node='b'},b={}}}, cursors={a={before_seq=7},b={before_seq=42}}}
calls = inbox.plan(selected_history, {'a','b','unrelated'})
eq(#calls, 2)
eq(calls[1].operation.session, 'agent')
eq(calls[1].operation.instance_id, 'exact')
eq(calls[1].operation.node, 'b')
eq(calls[1].operation.before_seq, 7)
eq(calls[2].operation.node, nil)
eq(calls[2].operation.before_seq, 42)
eq(calls[1].operation.thread_id, nil)
print('workspace inbox composition: PASS')
