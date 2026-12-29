-- The optional local operator mailbox lives beside agent mailboxes, with its
-- own durable ID and caller admission. It has no terminal or roster row.
local config = assert(remuda._butler_operator_mail_config)
local core_caller = assert(config.principal.core_caller)
local function operator_mailbox_id()
  if config.resolve_id then return config.resolve_id() end
  return config.id
end
local M = {}
local PAGE_SIZE = 10
-- Leave room for the nested JSON envelope within the 4 MiB cluster reply.
-- Every message has a 64 KiB body limit; page shorter before truncating a root.
local HISTORY_PAGE_BYTES = 1536 * 1024

function M.enabled()
  return operator_mailbox_id() ~= nil
end

local function configured_owner()
  local operator_id = operator_mailbox_id()
  if operator_id == nil then error("the local operator inbox is not configured", 0) end
  if not config.simple then error("the local operator inbox requires SQLite", 0) end
  if not config.identity.is_ulid(operator_id) or not operator_id:match("^[0-7]")
      or config.bus.identity_ids[operator_id] then
    error("configure a distinct canonical ULID for REMUDA_BUTLER_OPERATOR_MAILBOX_ID", 0)
  end
  return {host = "local", id = operator_id, alias = "operator", session = "operator", kind = "operator"}
end

local function owner()
  if config.principal.resolve(core_caller()).tag ~= "operator" then
    error("the operator inbox requires a local operator caller", 0)
  end
  return configured_owner()
end

local function message_id(value)
  if not config.identity.is_ulid(value) then error("expected a Butler message ID", 0) end
  return value
end

local function thread_query_id(value)
  if value == nil or config.identity.is_ulid(value) then return value end
  if type(value) == "string" and #value == 77 then
    local origin, root = value:match("^SHA256:([A-Za-z0-9+/]+)/([A-Z0-9]+)$")
    if origin and #origin == 43 and config.identity.is_ulid(root) and root:match("^[0-7]") then return value end
  end
  error("expected a Butler thread ID", 0)
end

local function selection(request)
  if type(request.session) ~= "string" or request.session == ""
      or type(request.instance_id) ~= "string" or request.instance_id == "" then
    error("select a session with its instance ID", 0)
  end
end

local function selected_member(request)
  selection(request)
  -- Resolve the requested target from the current roster after authenticating the caller.
  local principal = config.principal.resolve({
    kind = "session", session = request.session, instance_id = request.instance_id,
  })
  local agent = principal.tag == "member" and config.bus.agents[principal.alias]
  if not agent or not config.principal.enforcing(agent) or not config.principal.live(agent) then
    error("the selected session is not the current registered Butler instance", 0)
  end
  local address = config.identity.mail_address(principal.alias)
  address.session, address.instance_id = agent.session_name, agent.instance_id
  return address
end

local function session_recipient(request)
  selection(request)
  local present = false
  for _, row in ipairs(remuda.ls()) do
    if row.name == request.session then
      if row.instance_id ~= request.instance_id then
        error("the selected session is no longer the current instance", 0)
      end
      present = true
    end
  end
  local bound = config.principal.resolve({
    kind = "session", session = request.session, instance_id = request.instance_id,
  })
  if present and bound.tag == "member" and bound.instance_id == request.instance_id then
    return bound.id
  end
  for _, agent in pairs(config.bus.agents) do
    if agent.session_name == request.session then
      error("the selected session is not registered with Butler for this instance", 0)
    end
  end
  local recipient
  for alias, parked in pairs(config.bus.parked_agents or {}) do
    local row, recovery = parked.roster, parked.recovery
    local identity = config.bus.identity_ids[parked.id]
    if not config.bus.agents[alias] and row and recovery and identity and identity.state == "running"
        and identity.alias == alias and row.id == parked.id and row.session_name == request.session
        and row.instance_id == request.instance_id and recovery.instance_id == row.instance_id then
      if recipient then error("the selected session has ambiguous Butler registrations", 0) end
      recipient = row.id
    end
  end
  if not recipient then error("the selected session is not registered with Butler for this instance", 0) end
  return recipient
end

local function body(value)
  if type(value) ~= "string" or #value == 0 then error("message body must not be empty", 0) end
  if #value > 65536 then error("message body exceeds the 64 KiB limit", 0) end
  return value
end

local function checked_subject(subject)
  if subject ~= nil and (type(subject) ~= "string" or subject == "" or #subject > 512
      or subject:find("%c")) then error("invalid message subject", 0) end
  return subject
end

local function request_record(request, subject, parent)
  local id = request.request_id
  if type(id) ~= "string" or #id > 128 or not id:match("^[A-Za-z0-9_-]+$") then
    error("invalid operator mail request ID", 0)
  end
  selection(request)
  local fields = {1, request.kind, request.session, request.instance_id, subject or "", parent or ""}
  if request.node then fields[1], fields[7] = 2, request.node end
  return {id = id, metadata = remuda.json.encode(remuda.json.array(fields))}
end

local function existing_request(from, request, text, subject, parent)
  if request.request_id == nil then return nil end
  -- The receiver executes the lookup and subsequent write on its single Lua
  -- image lane. The original result remains valid after the target exits.
  local record = request_record(request, subject, parent)
  local row, err = config.mail.operator_request(from.id, record.id)
  if err then error("cannot read operator mail request: " .. tostring(err), 0) end
  if not row then return record end
  if row.body == nil then error("the committed operator mail request has no sent copy", 0) end
  if row.metadata ~= record.metadata or row.body ~= text then
    error("operator mail request ID already has different content", 0)
  end
  return nil, row.message_id
end

local function send(from, to, text, subject, request, parent, keep_sender_copy)
  local draft = {kind = "mail", from = from, to = to, text = text, subject = subject,
    operator_request = request, keep_sender_copy = keep_sender_copy}
  if parent then
    local references, reply_subject = config.mail.reply_context(parent)
    draft.in_reply_to, draft.references = parent.id, references
    draft.subject = subject or reply_subject
  end
  local message = config.deliver(draft)
  config.take_notice(message, to.alias)
  return message
end

-- Older local replies recorded the Butler ID but omitted the session
-- instance. An alias can be reused, so bind only the same durable identity.
local function pin_local_reply_sender(address)
  if address.host ~= "local" or address.kind == "operator" or address.instance_id then
    return address
  end
  local record = config.bus.identity_ids[address.id]
  local agent = record and config.bus.agents[record.alias]
  if agent and agent.id == address.id and config.principal.enforcing(agent) and config.principal.live(agent) then
    address.session, address.instance_id = agent.session_name, agent.instance_id
  end
  return address
end

local function projection(row, owner_id)
  local message = remuda.json.decode(row.envelope)
  local recipients
  if message.mail_version == 3 then
    recipients = remuda.json.array({})
    for _, address in ipairs(message.to) do recipients[#recipients + 1] = {role="to", address=address} end
    for _, address in ipairs(message.cc) do recipients[#recipients + 1] = {role="cc", address=address} end
    if owner_id == message.from.id then
      local status, err = config.mail.recipient_states(row.message_id, recipients)
      if not status then error("cannot read recipient states: " .. tostring(err), 0) end
      local remote = remuda._butler_group_peer.delivery_states(row.message_id)
      for _, recipient in ipairs(recipients) do
        local address = recipient.address
        local node = address.host:match("^cluster:(.+)$")
        if node and remote[node] then
          recipient.delivery = remote[node][address.session .. "\0" .. (address.instance_id or "")] or "queued"
        else recipient.is_read = status[address.id] end
      end
    end
  end
  return {message_id = row.message_id, thread_id = message.thread_view or (message.references or {})[1] or row.message_id,
    in_reply_to = message.in_reply_to, receipt_of = message.receipt_of,
    from = pin_local_reply_sender(message.from),
    to = message.to[1], subject = message.subject, created_at = message.created_at,
    text = row.body, is_read = row.is_read == 1, recipients=recipients, forward_of=message.forward_of}
end

local function find(owner_id, id)
  local row, err = config.mail.operator_message(owner_id, message_id(id))
  if err then error("cannot read the operator inbox: " .. tostring(err), 0) end
  if not row then error("message was not delivered to this operator inbox", 0) end
  return row
end

local function open(owner_id, id, receipts)
  local row = find(owner_id, id)
  local message = projection(row, owner_id)
  if not message.is_read then
    local receipt = receipts and remuda.json.decode(row.envelope).read_receipt == true
    local ok, err = config.mail.operator_read(owner_id, id, receipt)
    if not ok then error("cannot mark the operator message read: " .. tostring(err), 0) end
    if receipt then pcall(remuda._butler_read_receipts.drain) end
    message.is_read = true
  end
  return message
end

local function reply(from, to, id, parent, text, request, pinned_parent)
  if parent.from.id == from.id or parent.receipt_of then
    error("reply needs an incoming message from a session", 0)
  end
  local function deliver(message)
    message.operator_request = request
    message.input_target = to
    return config.deliver(message)
  end
  local message, err, recipient = config.mail.reply(from, id, text, false, deliver, nil, nil, pinned_parent)
  if not message then error(err, 0) end
  config.take_notice(message, recipient.alias)
  return message.id
end

local function follow_up(from, to, id, parent, text, request)
  local sent = parent.to and #parent.to == 1 and parent.to[1]
  if not (parent.id == id and parent.from.kind == "operator" and parent.from.host == "local"
      and not (parent.receipt_of or parent.mail_version or parent.peer_thread or parent.matrix)
      and sent and sent.host == to.host and sent.id == to.id and sent.session == to.session
      and sent.instance_id == to.instance_id) then
    error("this message was not sent directly to the selected session", 0)
  end
  return send(from, to, text, nil, request, parent).id
end

local function cursor(value)
  if value == nil then return nil end
  local seq = type(value) == "number" and math.tointeger(value)
  if not seq or seq < 0 then error("invalid message cursor", 0) end
  return seq
end

local function fetch_rows(from, target, position, thread, backward)
  local rows, err = config.mail.operator_page(from.id, target, position, PAGE_SIZE + 1, thread, backward)
  if not rows then error("cannot list the operator inbox: " .. tostring(err), 0) end
  return rows
end

local function project_rows(rows, count)
  local messages = {}
  for i = 1, count do messages[i] = projection(rows[i]) end
  return messages
end

local function page(from, target, request, thread)
  local after = cursor(request.after_seq) or 0
  local rows = fetch_rows(from, target, after, thread, false)
  local count = math.min(#rows, PAGE_SIZE)
  return {messages = remuda.json.array(project_rows(rows, count)),
    next_after_seq = #rows > count and rows[count].seq or nil}
end

local function session_inbox(request)
  local caller = core_caller()
  if not caller or (caller.kind ~= "outside" and caller.kind ~= "paired_inbox") then
    error("session inbox access denied", 0)
  end
  local recipient = session_recipient(request)
  local store = config.simple
  if not store then error("the session inbox requires SQLite", 0) end
  local rows, err = store.store.received_page(store.db, config.mail.storage_key(recipient),
    recipient, cursor(request.before_seq), PAGE_SIZE + 1)
  if not rows then error("cannot list the session inbox: " .. tostring(err), 0) end
  local count = math.min(#rows, PAGE_SIZE)
  local result = {messages = remuda.json.array(project_rows(rows, count))}
  while count > 1 and #remuda.json.encode(result) > HISTORY_PAGE_BYTES do
    result.messages[count] = nil
    count = count - 1
  end
  result.previous_before_seq = #rows > count and rows[count].seq or nil
  return result
end

local function selected_target(request)
  return request.node and remuda._butler_peer_outbox.target(request) or selected_member(request).id
end

-- The composer addresses a thread even when the current page omits its group envelope.
local function reply_anchor(row)
  if not row.reply_anchor_id then return nil end
  return projection({message_id=row.reply_anchor_id, envelope=row.reply_anchor_envelope, body='', is_read=1})
end

local function topic_map(owner_id, messages)
  local threads, seen, topics = {}, {}, {}
  for _, message in ipairs(messages) do
    local thread = message.thread_id
    if not message.receipt_of and not seen[thread] then
      seen[thread] = true
      threads[#threads + 1] = thread
    end
  end
  if #threads == 0 then return topics end
  local rows, err = config.mail.operator_topics(owner_id, threads)
  if not rows then error("cannot list inbox topics: " .. tostring(err), 0) end
  for _, row in ipairs(rows) do
    topics[row.thread_id] = {
      thread_id = row.thread_id,
      root = row.message_id and projection(row) or nil,
      first_visible = row.first_visible_id and projection({message_id=row.first_visible_id,
        envelope=row.first_visible_envelope, body=row.first_visible_body, is_read=row.first_visible_read}) or nil,
      reply_anchor = row.reply_anchor_id ~= row.message_id and row.reply_anchor_id ~= row.first_visible_id
        and reply_anchor(row) or nil,
      reply_count = row.reply_count,
      unread_count = row.unread_count,
      last_reply_at = row.last_reply_at,
    }
  end
  return topics
end

local function history_page(rows, projected, count, backward, topics)
  local messages, summaries, seen = {}, {}, {}
  for i = 1, count do
    local message = projected[backward and count - i + 1 or i]
    messages[i] = message
    local thread = message.thread_id
    if topics and not message.receipt_of and not seen[thread] then
      summaries[#summaries + 1] = topics[thread]
      seen[thread] = true
    end
  end
  local more = #rows > count and rows[count].seq or nil
  local newest = rows[backward and 1 or count]
  return {
    messages = remuda.json.array(messages),
    topics = topics and remuda.json.array(summaries) or nil,
    previous_before_seq = backward and more or nil,
    newest_seq = newest and newest.seq or nil,
    next_after_seq = not backward and more or nil,
  }
end

local function history(from, request, quiet)
  local after, before = cursor(request.after_seq), cursor(request.before_seq)
  if after and before then error("choose either an older or a newer message cursor", 0) end
  local target
  if request.session ~= nil or request.instance_id ~= nil or request.node ~= nil then
    target = selected_target(request)
  end
  local thread = thread_query_id(request.thread_id)
  local backward = after == nil
  local rows
  if quiet and after then
    local err
    rows, err = config.mail.tunnel_event_page(from.id, thread, before or after, PAGE_SIZE + 1, backward)
    if not rows then error("cannot list Butler task events: " .. tostring(err), 0) end
  else
    rows = fetch_rows(from, target, before or after, thread, backward)
  end
  local count = math.min(#rows, PAGE_SIZE)
  local projected = project_rows(rows, count)
  if quiet then
    for i = 1, count do
      projected[i].seq, projected[i].created_epoch = rows[i].seq, rows[i].created_epoch
    end
  end
  local topics = not thread and topic_map(from.id, projected) or nil
  local mark_read = thread and not target and not before and not quiet
  if thread and not target and not after and not before and count > 0 then
    local summaries, err = config.mail.operator_topics(from.id, {thread})
    if not summaries then error("cannot read the conversation topic: " .. tostring(err), 0) end
    local row = summaries[1]
    local anchor = row and reply_anchor(row)
    if anchor then
      topics = {[thread] = {thread_id=thread, reply_count=row.reply_count, reply_anchor=anchor}}
    end
  end
  -- Leave room for the JSON field and a signed 64-bit SQLite count.
  local limit = HISTORY_PAGE_BYTES - (mark_read and (#',"thread_unread_count":' + 20) or 0)
  local response = history_page(rows, projected, count, backward, topics)
  while count > 1 and #remuda.json.encode(response) > limit do
    count = count - 1
    response = history_page(rows, projected, count, backward, topics)
  end
  -- The workspace opens a thread without a session filter. Other history
  -- queries only browse the mailbox or fetch an older page of that thread.
  if mark_read and response.newest_seq then
    local ok, err = config.mail.operator_read_thread(from.id, thread, response.newest_seq)
    if not ok then error("cannot mark the operator thread read: " .. tostring(err), 0) end
    for _, message in ipairs(response.messages) do message.is_read = true end
    local summaries = config.mail.operator_topics(from.id, {thread})
    if summaries and summaries[1] then
      response.thread_unread_count = summaries[1].unread_count
    end
  end
  return response
end

local function reply_events(from, request)
  local after = cursor(request.after_seq)
  local rows, err = config.mail.operator_reply_events(from.id, after, PAGE_SIZE)
  if not rows then error("cannot list chat reply events: " .. tostring(err), 0) end
  local events = remuda.json.array({})
  local seq = after or 0
  for i = 1, #rows do
    local row = rows[after and i or (#rows + 1 - i)]
    if row.is_read == 0 then
      events[#events + 1] = {message_id = row.message_id, thread_id = row.thread_id,
        created_at = row.created_at, subject = row.subject, sender = row.sender, preview = row.preview}
    end
    seq = row.seq
  end
  local resolved = remuda.json.array({})
  if request.watched ~= nil then
    if type(request.watched) ~= "table" or #request.watched > 128 then
      error("expected at most 128 watched chat replies", 0)
    end
    local watched = {}
    for _, id in ipairs(request.watched) do watched[#watched + 1] = message_id(id) end
    local records, why = config.mail.operator_resolved_replies(from.id, watched)
    if not records then error("cannot reconcile chat reply events: " .. tostring(why), 0) end
    for _, row in ipairs(records) do resolved[#resolved + 1] = row.message_id end
  end
  return {events = events, after_seq = seq, resolved = resolved}
end

local function dispatch(request, from, pinned_parent)
  if type(request) ~= "table" then error("expected an operator mail request", 0) end
  if request.kind == "list" then
    return page(from, selected_target(request), request)
  elseif request.kind == "archive" then
    local member = request.member_id ~= nil and message_id(request.member_id) or nil
    local thread = thread_query_id(request.thread_id)
    return page(from, member, request, thread)
  elseif request.kind == "history" then
    return history(from, request)
  elseif request.kind == "reply_events" then
    return reply_events(from, request)
  elseif request.kind == "open" then
    return open(from.id, request.message_id)
  elseif request.kind == "send" then
    local text, subject = body(request.text), checked_subject(request.subject)
    local remote = request.node and remuda._butler_peer_outbox.target(request)
    local pending, existing = existing_request(from, request, text, subject or "Message from " .. from.alias)
    if remote then
      local id = existing or remuda._butler_peer_outbox.send(from, remote, text, subject, pending)
      return {message_id = id, delivery = remuda._butler_peer_outbox.status(id)}
    end
    if existing then return {message_id = existing} end
    return {message_id = send(from, selected_member(request), text, subject, pending).id}
  elseif request.kind == "reply" then
    local text, id = body(request.text), message_id(request.message_id)
    local parent = pinned_parent or remuda.json.decode(find(from.id, id).envelope)
    if parent.mail_version == 3 then return remuda._butler_group_mail.reply_to(from, request, parent) end
    local remote = request.node and remuda._butler_peer_outbox.target(request)
    local pending, existing = existing_request(from, request, text, nil, id)
    if remote then
      local sent = existing or remuda._butler_peer_outbox.operator_reply(from, remote, id, text, pending)
      return {message_id=sent, delivery=remuda._butler_peer_outbox.status(sent)}
    end
    if existing then return {message_id = existing} end
    local agent = selected_member(request)
    if parent.from.id == from.id then
      return {message_id = follow_up(from, agent, id, parent, text, pending)}
    end
    if parent.from.host ~= "local" or parent.from.id ~= agent.id then
      error("the selected session did not send this message", 0)
    end
    return {message_id = reply(from, agent, id, parent, text, pending, pinned_parent)}
  end
  return remuda._butler_group_mail.run(from, request)
end

function M.run(request)
  return dispatch(request, owner())
end

local function paired_owner(mailbox_id)
  local caller = core_caller()
  if type(caller) ~= "table" or caller.kind ~= "paired_inbox" then
    error("the paired inbox requires an authorized paired operation", 0)
  end
  local from = configured_owner()
  if mailbox_id ~= from.id then error("the paired inbox mailbox is not configured here", 0) end
  return from
end

local function same_local_address(actual, expected)
  return actual and actual.host == "local" and actual.kind == expected.kind
    and actual.id == expected.id and actual.session == expected.session
    and actual.instance_id == expected.instance_id
end

local function direct_envelope(from, id)
  local row = find(from.id, id)
  local item = remuda.json.decode(row.envelope)
  if item.id == id and item.to and #item.to == 1 and #(item.cc or {}) == 0
      and not (item.mail_version or item.receipt_of or item.matrix or item.peer_thread or item.reply_to
        or item.thread_scope or item.thread_view or item.forward_of
        or remuda.json.decode(row.delivery).resent) then
    return item
  end
end

local function direct_parent(from, request)
  local parent_id = message_id(request.message_id)
  local member = selected_member(request)
  if request.recipient_id and request.recipient_id ~= member.id then return end
  local parent = direct_envelope(from, parent_id)
  if not (parent and same_local_address(parent.from, member)
      and same_local_address(parent.to[1], from)) then return end
  local root_id = (parent.references or {})[1] or parent.id
  if request.thread_id and request.thread_id ~= root_id then return end
  local root = root_id == parent.id and parent or direct_envelope(from, root_id)
  if not root or root.in_reply_to or #(root.references or {}) ~= 0
      or not ((same_local_address(root.from, from) and same_local_address(root.to[1], member))
        or (same_local_address(root.from, member) and same_local_address(root.to[1], from))) then return end

  -- An adopted direct root keeps its old envelope. Check stored authority and
  -- legacy group evidence across the source mailbox, not the visible page.
  local simple = config.simple
  local mailbox = config.mail.mailbox_key(from.id)
  if simple.store.operator_thread_has_group(simple.db, mailbox, root_id) == false then
    return member, parent, root_id
  end
end

local function confirmed_direct_reply(request, origin, mailbox_id)
  if type(origin) ~= "string" or origin == "" or request.source ~= origin then return end
  local from = paired_owner(mailbox_id)
  if request.operator_id ~= from.id or request.node ~= nil then return end
  local parent_id, text = message_id(request.message_id), body(request.text)
  if type(request.request_id) ~= "string" or request.request_id:match("^butler_mcp_") then return end
  local record = request_record({kind="reply", request_id=request.request_id,
    session=request.session, instance_id=request.instance_id}, nil, parent_id)

  -- Query the existing ledger directly. The writer's helper lazily creates it.
  local simple = config.simple
  local mailbox = config.mail.mailbox_key(from.id)
  local row = simple.store.operator_request(simple.db, mailbox, record.id)
  if not row or row.metadata ~= record.metadata or row.body ~= text then return end
  local member, parent, root_id = direct_parent(from, request)
  if not member then return end
  local sent = direct_envelope(from, row.message_id)
  if sent and same_local_address(sent.from, from) and same_local_address(sent.to[1], member)
      and sent.in_reply_to == parent.id and (sent.references or {})[1] == root_id then
    return row.message_id
  end
end

-- Read-only evidence for an already authorized Native reply. Node admission
-- supplies the receiver origin and mailbox.
function M.confirm_direct_reply(request, origin, mailbox_id)
  local ok, message = pcall(confirmed_direct_reply, request, origin, mailbox_id)
  return ok and message or nil
end

local function guarded_direct_reply(request, origin, mailbox, from)
  local target, action = request.target, request.action
  if not origin or target.source ~= origin or target.operator_id ~= from.id then
    return {direct="read_only"}
  end
  if action.mode == "confirm" then
    target.text, target.request_id = action.text, request.request_id
    local id = M.confirm_direct_reply(target, origin, mailbox)
    return id and {direct="confirmed", message_id=id} or {direct="unconfirmed"}
  end
  local ok, member, parent = pcall(direct_parent, from, target)
  if not ok or not member then return {direct="read_only"} end
  if action.mode == "prepare" then return {direct="ready"} end
  if action.mode ~= "submit" or type(request.request_id) ~= "string"
      or request.request_id:match("^butler_mcp_") then
    return {direct="read_only"}
  end
  -- Admission and dispatch run on the same Lua image lane. No routing or yield
  -- separates the stored membership check from the existing Reply dispatch.
  local sent = dispatch({kind="reply", session=target.session, instance_id=target.instance_id,
    message_id=target.message_id, text=action.text, request_id=request.request_id}, from, parent)
  return {direct="confirmed", message_id=sent.message_id}
end

local function paired_inbox(request, mailbox_id, origin)
  if type(request) == "table" and request.kind == "scoped_compose" then
    local admitted, from = pcall(paired_owner, mailbox_id)
    if not admitted or origin ~= request.target.source then return {compose="read_only"} end
    return remuda._butler_group_mail.scoped_compose(from, request.target, request.action, request.request_id)
  end
  if type(request) == "table" and request.kind == "scoped_forward" then
    local admitted, from = pcall(paired_owner, mailbox_id)
    if not admitted or not origin or origin ~= request.target.source then
      return {forward="read_only"}
    end
    return remuda._butler_group_mail.scoped_forward(from, request.target, request.action, request.request_id)
  end
  if type(request) == "table" and request.kind == "guarded_thread_remove" then
    local admitted, from = pcall(paired_owner, mailbox_id)
    local managed = remuda._butler_managed_threads
    if not admitted or not origin or origin ~= request.target.source or not managed then
      return {removal="read_only"}
    end
    return managed.guarded_remove(from, request.target, request.action, request.request_id)
  end
  if type(request) == "table" and request.kind == "guarded_group_reply" then
    local admitted, from = pcall(paired_owner, mailbox_id)
    local managed = remuda._butler_managed_threads
    if not admitted or not origin or origin ~= request.target.source or not managed then
      if request.action.mode == "explicit_recipients" then return {explicit_group="read_only"} end
      return {group="read_only"}
    end
    return managed.guarded_reply(from, request.target, request.action, request.request_id)
  end
  if type(request) == "table" and request.kind == "direct_reply" then
    local admitted, from = pcall(paired_owner, mailbox_id)
    if not admitted then return {direct="read_only"} end
    return guarded_direct_reply(request, origin, mailbox_id, from)
  end
  local from = paired_owner(mailbox_id)
  if type(request) == "table" and type(request.request_id) == "string"
      and request.request_id:match("^butler_mcp_") then
    error("reserved Butler tunnel request ID", 0)
  end
  if type(request) == "table" and (request.kind == "send" or request.kind == "reply"
      or request.kind == "send_many" or request.kind == "reply_all" or request.kind == "reply_many"
      or request.kind == "forward"
      or request.kind == "thread_send" or request.kind == "thread_admit" or request.kind == "thread_remove")
      and request.request_id == nil then
    error("paired inbox writes require a request ID", 0)
  end
  return dispatch(request, from)
end

local function tunnel_receipt(from, id)
  local admitted, err = config.mail.has_tunnel_receipt(from.id, id)
  if err then error("cannot read Butler task admission", 0) end
  return admitted
end

local function tunnel_root(from, id)
  if tunnel_receipt(from, message_id(id)) then
    local root = remuda.json.decode(find(from.id, id).envelope)
    local target = root.to[1]
    if root.from.id == from.id and root.from.kind == "operator" and root.from.host == "local"
        and #root.to == 1 and target.host == "local" and target.session == "butler"
        and not (root.in_reply_to or root.mail_version or root.peer_thread or root.receipt_of) then
      return root
    end
  end
  error("this thread is outside the ChatGPT Butler task scope", 0)
end

-- The task operator may grant one exact result only onto a verified tunnel root.
function M.task_result_thread(id)
  local from = owner()
  if not id then return from.id end
  local root = tunnel_root(from,id)
  return from.id,root.to[1].id
end

local function tunnel_history(from, request)
  local root = tunnel_root(from, request.thread_id)
  local after = cursor(request.after_seq)
  local response = {status="accepted", thread_id=root.id, accepted_at=root.created_at,
    messages=remuda.json.array({})}
  if after then
    if request.before_seq ~= nil then error("choose either an older or a newer message cursor", 0) end
    response.events = remuda.json.array({})
    -- The opt-in transports use the largest SQLite integer to start at the
    -- live edge without fetching history or changing the default thread view.
    if after == math.maxinteger then
      local latest, err = config.mail.tunnel_event_page(from.id, root.id, after, 1, true)
      if not latest then error("cannot read the Butler event position: " .. tostring(err), 0) end
      response.newest_seq = latest[1] and latest[1].seq or nil
      return response
    end
  end
  local before = not after and (request.before_seq or math.maxinteger) or nil
  local thread_page_result = history(from, {thread_id=root.id, before_seq=before, after_seq=after}, true)
  for _, item in ipairs(thread_page_result.messages) do
    local direct = not (item.recipients or item.forward_of)
      and item.from.host == "local" and item.to.host == "local"
    local published = direct and not item.receipt_of and item.in_reply_to and item.from.id == root.to[1].id
      and item.to.id == from.id and item.to.kind == "operator"
    local submitted = direct and not item.receipt_of and item.from.id == from.id and item.to.id == root.to[1].id
      and (item.message_id == root.id or tunnel_receipt(from, item.message_id))
    if not after and (published or submitted) then
      response.messages[#response.messages + 1] = {message_id=item.message_id, author=item.from.session,
        created_at=item.created_at, text=item.text, kind=published and "report" or "instruction"}
    end
    if after then
      local event = {seq=item.seq, message_id=item.message_id, created_at=item.created_at,
        created_epoch=item.created_epoch}
      if published then
        event.kind, event.in_reply_to, event.text = "reply", item.in_reply_to, item.text
      elseif submitted then
        -- Tunnel admission and its recipient inbox row commit together.
        event.kind = "delivered"
      elseif direct and item.receipt_of and item.from.id == root.to[1].id
          and item.to.id == from.id and item.to.kind == "operator"
          and tunnel_receipt(from, item.receipt_of) then
        event.kind, event.receipt_of = "read", item.receipt_of
      end
      if event.kind then response.events[#response.events + 1] = event end
    end
  end
  if after then
    response.newest_seq = thread_page_result.newest_seq
    response.next_after_seq = thread_page_result.next_after_seq
  else
    response.previous_before_seq = thread_page_result.previous_before_seq
  end
  return response
end

local function tunnel_inbox(request, mailbox_id)
  local from = paired_owner(mailbox_id)
  if request.kind == "archive" then
    tunnel_receipt(from, "")
    return {ready=true}
  end
  if request.kind == "history" then return tunnel_history(from, request) end
  if request.kind == "butler_task_result" then
    if not remuda.butler.task_space.result_events_enabled() then
      error("Task result test publication is disabled", 0)
    end
    local root = tunnel_root(from,request.thread_id)
    return remuda.butler.task_space.shared_result(from.id,root.id,root.to[1].id,request.event_id)
  end
  if (request.kind ~= "send" and request.kind ~= "reply") or request.node ~= nil
      or request.session ~= "butler" or type(request.request_id) ~= "string"
      or not request.request_id:match("^butler_mcp_[A-Za-z0-9_-]+$") then
    error("invalid Butler tunnel operation", 0)
  end
  if request.kind == "reply" then tunnel_root(from, request.message_id) end
  return dispatch(request, from)
end

function M.cli_send(member, text)
  local from = owner()
  local _, agent = config.identity.mail_id(member, false)
  if not config.principal.enforcing(agent) or not config.principal.live(agent) then
    error("the recipient is not the current registered Butler instance", 0)
  end
  local target = config.identity.mail_address(agent.alias)
  target.session, target.instance_id = agent.session_name, agent.instance_id
  local message = send(from, target, body(text))
  return "queued " .. message.id .. " for " .. agent.alias
end

local function member_sender()
  local principal = config.principal.resolve(core_caller())
  local agent = principal.tag == "member" and config.bus.agents[principal.alias]
  if not agent or not config.principal.enforcing(agent) or not config.principal.live(agent) then
    error("mail delivery requires a current registered Butler session", 0)
  end
  local sender = config.identity.mail_address(principal.alias)
  sender.session, sender.instance_id = agent.session_name, agent.instance_id
  return sender
end

local function assignment_recipient(original, from)
  local recipient = original and original.to and #original.to == 1 and original.to[1]
  if recipient and recipient.host == "local" and recipient.kind ~= "operator"
      and original.from.host == "local" and original.from.id == from.id
      and not original.in_reply_to and #(original.references or {}) == 0
      and not (original.receipt_of or original.mail_version or original.peer_thread or original.matrix) then
    return recipient
  end
end

local function assignment_row(mailbox, id)
  local row, err = config.mail.operator_message(mailbox, id)
  if err then error("cannot read the original assignment: " .. tostring(err), 0) end
  return row
end

local function original_assignment(from, id)
  local row = assignment_row(from.id, id)
  if not row then
    -- Historical native Tasks only have a recipient copy. Use the cached
    -- author and recipient to locate the committed row, then verify it below.
    local recipient = assignment_recipient(config.mail.find_message(id), from)
    if recipient then row = assignment_row(recipient.id, id) end
  end
  local original = row and remuda.json.decode(row.envelope)
  local recipient = assignment_recipient(original, from)
  if not recipient then error("handoff requires an original direct local assignment you sent", 0) end
  return original, recipient.id
end

-- Expose only identifiers from a verified operator-owned Inbox assignment.
function M.task_recipient(id)
  local _, recipient = original_assignment(owner(), message_id(id))
  return recipient
end

-- Project only identifiers for the current operator. Cache immutable header
-- relationships per connection so refreshes need only the new delivery range.
local indexed = {}
function M.task_answers(store)
  if not M.enabled() then return {} end
  local mailbox=config.mail.mailbox_key(owner().id)
  if indexed.store~=store then
    assert(store:exec([[CREATE TEMP TABLE IF NOT EXISTS task_headers(
      mailbox TEXT, seq INTEGER, parent TEXT, author TEXT, message TEXT,
      PRIMARY KEY(mailbox,seq))]],{}))
    indexed={store=store}
  end
  local high=assert(store:query(
    "SELECT max(seq) AS last FROM simple_inbox WHERE recipient=?", {mailbox}))[1].last
  if not high then return {} end
  if high~=(indexed[mailbox] or 0) then
    assert(store:exec([[INSERT OR IGNORE INTO task_headers
      SELECT recipient,seq,json_extract(envelope,'$.in_reply_to'),
        json_extract(envelope,'$.from.id'),message_id
      FROM readable_inbox WHERE recipient=? AND seq>? AND seq<=?
        AND json_extract(envelope,'$.from.host')='local'
        AND json_extract(envelope,'$.mail_version') IS NULL
        AND json_extract(envelope,'$.receipt_of') IS NULL
        AND json_extract(envelope,'$.in_reply_to')=coalesce(
          json_extract(envelope,'$.thread_view'),json_extract(envelope,'$.references[0]'))]],
      {mailbox,indexed[mailbox] or 0,high}))
    indexed[mailbox]=high
  end
  return assert(store:query([[SELECT r.task,r.role,h.message,h.seq FROM task_headers h
    JOIN task_current_assignments r ON r.assignment=h.parent AND r.original=h.author
    JOIN simple_inbox i ON i.seq=h.seq AND i.recipient=h.mailbox AND i.message_id=h.message
    WHERE h.mailbox=?
      AND NOT EXISTS (SELECT 1 FROM task_sources s WHERE s.task=r.task AND s.message=h.message)
      AND NOT EXISTS (SELECT 1 FROM task_excerpts e WHERE e.task=r.task AND e.message=h.message)
    ORDER BY h.seq DESC]],{mailbox}))
end

-- A read-only page from the local operator mailbox, never from the Drive.
function M.task_history(id, before)
  local from = owner()
  original_assignment(from, message_id(id))
  return history(from, {thread_id = id, before_seq = before or math.maxinteger})
end

-- Read without marking mail read or generating a receipt.
function M.task_reply(assignment, id)
  local from = owner()
  local _, recipient = original_assignment(from, message_id(assignment))
  local m = projection(find(from.id,id),from.id)
  assert(m.thread_id==assignment and m.in_reply_to==assignment and not m.receipt_of
    and m.from.id==recipient, "Select a direct answer from the original recipient")
  return m
end

local function handoff_receipt(message)
  local recipient = message.to[1]
  return remuda.json.encode({
    inbox = "committed",
    message_id = message.id,
    assignment_message_id = message.in_reply_to,
    recipient = {id = recipient.id, session = recipient.session, instance_id = recipient.instance_id},
  })
end

function M.cli_task_handoff(request, as_json)
  if not config.simple then error("task handoff requires the SQLite Inbox", 0) end
  local principal = config.principal.resolve(core_caller())
  local from = principal.tag == "operator" and configured_owner() or member_sender()
  local id, text = message_id(request.message_id), body(request.text)
  if request.request_id == nil then error("task handoff requires a request ID", 0) end
  local subject = "Task handoff"
  local pending, existing = existing_request(from, request, text, subject, id)
  if existing then
    if not as_json then return "queued " .. existing .. " for " .. request.session end
    local row = assert(assignment_row(from.id, existing), "the committed handoff has no sent copy")
    return handoff_receipt(remuda.json.decode(row.envelope))
  end
  local parent, previous = original_assignment(from, id)
  local target = selected_member(request)
  if target.id == previous or target.id == from.id then error("select a different assignee", 0) end
  local sent = send(from, target, text, subject, pending, parent, true)
  if as_json then return handoff_receipt(sent) end
  return "queued " .. sent.id .. " for " .. target.alias
end

function M.cli_send_to_user(text, subject)
  local item = send(member_sender(), configured_owner(), body(text), checked_subject(subject))
  return "queued " .. item.id .. " for operator"
end

function M.cli_send_remote(member, node, text)
  if config.principal.resolve(core_caller()).tag ~= "operator" then
    error("remote operator mail requires a local operator caller", 0)
  end
  local cluster = remuda.cluster
  if not M.enabled() and config.simple and cluster and cluster._ensure_owner_mailbox then
    cluster._ensure_owner_mailbox()
  end
  local sender = M.enabled() and owner() or config.identity.mail_address("operator")
  return remuda._butler_cluster_mail.send(sender, node, member, text)
end

function M.cli_inbox(id)
  local from = owner()
  if not id then
    local result = config.mail.inbox(from.id, {reader_id=from.id, peer_receipts_only=true})
    pcall(remuda._butler_read_receipts.drain)
    return result
  end
  local item = open(from.id, id, true)
  local header = "[" .. item.message_id .. " from " .. item.from.host .. "/" .. item.from.session
    .. " · " .. item.created_at .. "] " .. item.subject
  if item.in_reply_to then
    header = header .. "\n  in reply to " .. item.in_reply_to .. " (thread " .. item.thread_id .. ")"
  end
  return header .. "\n" .. item.text
end

function M.cli_mail_status(id)
  return config.mail.report_delivery(id, owner().id)
end

function M.cli_reply(id, text, author_only)
  local from = owner()
  if not config.identity.is_ulid(id) then return nil end
  local row, err = config.mail.operator_message(from.id, id)
  if err then error("cannot read the operator inbox: " .. tostring(err), 0) end
  if not row then return nil end
  local parent = remuda.json.decode(row.envelope)
  if parent.mail_version == 3 then
    local sent = remuda._butler_group_mail.reply(from, parent, text, author_only)
    return "queued " .. sent.id .. " as a thread reply"
  end
  local peer = parent.from.host:match("^cluster:(.+)$")
  if parent.peer_thread == 2 and peer then
    local target = remuda._butler_peer_outbox.target({node=peer, session=parent.from.session,
      instance_id=parent.from.instance_id})
    local sent = remuda._butler_peer_outbox.operator_reply(from, target, id, body(text))
    return "queued " .. sent .. " for peer delivery"
  end
  return "queued " .. reply(from, id, parent, body(text))
end

remuda._butler_operator_mail = M.run
remuda._butler_session_inbox = session_inbox
remuda._butler_paired_inbox = paired_inbox
remuda._butler_tunnel_inbox = tunnel_inbox
M.configured_owner = configured_owner
M.selected_member = selected_member
M.member_sender = member_sender
M.pin_local_reply_sender = pin_local_reply_sender
remuda._butler_operator_inbox = M
