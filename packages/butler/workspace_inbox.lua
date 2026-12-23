-- Plan an operation from already-authorized source handles, then compose its
-- results. The host executes the plan outside the Lua image so a relay cannot
-- hold this image while its peer waits for an Inbox job here.
local M = {}
local function unchanged(value) return value end
local array = remuda and remuda.json.array or unchanged
local object = remuda and remuda.json.object or unchanged

local function history_call(direction, cursor)
  local op = {kind='history'}
  if direction == 'older' then
    if not cursor or not cursor.before_seq then return end
    op.before_seq = cursor.before_seq
  elseif direction == 'newer' and cursor then
    op.after_seq = cursor.newest_seq
  end
  return op
end

function M.plan(request, sources)
  local calls = array({})
  for _, source in ipairs(sources) do
    if request.kind == 'reply_all' then
      if source == request.source then
        calls[1] = {source=source, request_id=request.request_id,
          operation={kind='reply_all', message_id=request.message_id, text=request.text}}
        break
      end
    elseif request.kind == 'scoped' then
      if source == request.source then
        calls[1] = {source=source, operation=request.operation, request_id=request.request_id}
        break
      end
    elseif request.kind == 'reply_events' then
      local cursor = (request.cursors or {})[source] or {}
      calls[#calls+1] = {source=source, operation={kind='reply_events', after_seq=cursor.after_seq,
        watched=cursor.watched or array({})}}
    elseif request.kind == 'history' or request.kind == 'session_history' then
      local target = request.target
      local scope = target and target.sources[source]
      if not target or scope then
        local op = history_call(request.direction, (request.cursors or {})[source])
        if op and scope then
          op.session, op.instance_id, op.node = target.session, target.instance_id, scope.node
        end
        if op then calls[#calls+1] = {source=source, operation=op} end
      end
    else
      error('unsupported workspace inbox operation', 0)
    end
  end
  return calls
end

local function advance(direction, cursor, page)
  if direction == 'refresh_recent' and cursor then return cursor end
  if direction == 'older' and cursor and cursor.loaded then
    return {loaded=true, before_seq=page.previous_before_seq, newest_seq=cursor.newest_seq}
  end
  if direction == 'newer' and cursor and cursor.newest_seq then
    return {loaded=true, before_seq=cursor.before_seq,
      newest_seq=page.next_after_seq or page.newest_seq or cursor.newest_seq}
  end
  return {loaded=true, before_seq=page.previous_before_seq, newest_seq=page.newest_seq}
end

local function append(rows, source, values, key, field)
  local seen = {}
  for _, value in ipairs(values or {}) do
    local id = value[key]
    if id and not seen[id] then
      seen[id] = true
      rows[#rows+1] = {source=source, [field]=value}
    end
  end
end

local function chronological(left, right)
  local a, b = left.message, right.message
  if a.created_at ~= b.created_at then return a.created_at < b.created_at end
  if left.source ~= right.source then return left.source < right.source end
  return a.message_id < b.message_id
end

local function reply_events(calls, outcomes)
  local output = {pages=array({}), coverage=object({})}
  for index, call in ipairs(calls) do
    local outcome, source = outcomes[index], call.source
    output.coverage[source] = outcome.status
    if outcome.status == 'ok' then
      output.pages[#output.pages+1] = {source=source, value=outcome.value}
    end
  end
  return output
end

function M.finish(request, calls, outcomes, sources)
  if request.kind == 'reply_events' then return reply_events(calls, outcomes) end
  if request.kind == 'reply_all' or request.kind == 'scoped' then
    return outcomes[1] or {status='denied'}
  end
  local result = {messages=array({}), topics=array({}), cursors=object({}), coverage=object({}), more_newer=false}
  local prior = request.cursors or {}
  for _, source in ipairs(sources) do
    result.cursors[source] = prior[source]
    result.coverage[source] = 'unchanged'
  end
  for index, call in ipairs(calls) do
    local outcome = outcomes[index]
    local source = call.source
    result.coverage[source] = outcome.status
    if outcome.status == 'ok' then
      local page = outcome.value
      result.cursors[source] = advance(request.direction, prior[source], page)
      append(result.messages, source, page.messages, 'message_id', 'message')
      append(result.topics, source, page.topics, 'thread_id', 'topic')
      result.more_newer = result.more_newer or (request.direction == 'newer' and page.next_after_seq ~= nil)
    end
  end
  table.sort(result.messages, chronological)
  return result
end

if remuda then remuda._butler_workspace_inbox_v1 = M end
return M
