-- Threaded peer mail arrives from the authenticated native listener.
-- cluster_mail resolves member aliases and carries read receipts.
local config = assert(remuda._butler_peer_inbox_config)
local core_caller = assert(config.principal.core_caller)
local outbox = {}
local running = {}
local outbox_ready = false
local MAX_JOBS = 8

local function id(value)
  return config.identity.is_ulid(value) and value:match("^[0-7]") ~= nil
end

local function label(value)
  return type(value) == "string" and value ~= "" and #value <= 256 and not value:find("%c")
end

local function fingerprint(value)
  return type(value) == "string" and #value <= 120 and value:match("^SHA256:[A-Za-z0-9+/=_-]+$")
end

local function reject(reason)
  error("Butler direct mail rejected: " .. reason, 0)
end

local function outbox_store()
  local simple = config.simple
  if not simple then error("threaded peer mail requires SQLite", 0) end
  if not outbox_ready then
    local ok, err = simple.store.prepare_peer_outbox(simple.db)
    if not ok then error("cannot prepare peer outbox: " .. tostring(err), 0) end
    outbox_ready = true
  end
  return simple.store, simple.db
end

local function fields(value, allowed)
  if type(value) ~= "table" then return false end
  for key in pairs(value) do if not allowed[key] then return false end end
  return true
end

local ENVELOPE = {version=true, kind=true, id=true, created_at=true, subject=true, text=true, read_receipt=true,
  thread_id=true, in_reply_to=true, from=true, to=true}
local ADDRESS = {kind=true, id=true, session=true, instance_id=true}

local function validate(message, source)
  if not fingerprint(source) or not fields(message, ENVELOPE) or message.version ~= 2 or not id(message.id)
      or not id(message.thread_id) or (message.read_receipt ~= nil and message.read_receipt ~= true)
      or type(message.created_at) ~= "string"
      or not message.created_at:match("^%d%d%d%d%-%d%d%-%d%dT%d%d:%d%d:%d%dZ$")
      or type(message.subject) ~= "string" or message.subject == "" or #message.subject > 512
      or message.subject:find("%c") or type(message.text) ~= "string" or message.text == ""
      or #message.text > 65536 or message.text:find("[%z\1-\8\11\12\14-\31\127]")
      or not fields(message.from, ADDRESS) or not id(message.from.id) or not label(message.from.session)
      or not fields(message.to, ADDRESS) then
    error("invalid peer inbox envelope", 0)
  end
  local from, to = message.from, message.to
  local from_session = from.kind == "session" and label(from.instance_id)
  local to_session = to.kind == "session" and label(to.session) and label(to.instance_id)
  if message.kind == "send" and message.thread_id == message.id and message.in_reply_to == nil
      and to_session then
    if from.kind == "operator" and from.instance_id == nil and (to.id == nil or id(to.id)) then return end
    if from_session and id(to.id) then return end
  end
  if message.kind == "reply" and id(message.in_reply_to) and message.in_reply_to ~= message.id
      and message.thread_id ~= message.id then
    if from_session
        and to.kind == "operator" and id(to.id) and to.session == nil and to.instance_id == nil then return end
    if to_session and id(to.id) and (from_session or from.kind == "operator" and from.instance_id == nil) then return end
  end
  error("invalid peer inbox message direction or thread", 0)
end

local function live_target(target)
  local principal = config.principal.resolve({kind="session", session=target.session, instance_id=target.instance_id})
  local agent = principal.tag == "member" and config.bus.agents[principal.alias]
  local known = target.id and (config.bus.identity_ids or {})[target.id]
  if (known and known.ended_at) or (agent and target.id and target.id ~= principal.id) then
    reject("recipient session changed")
  end
  if not agent or not config.principal.enforcing(agent) or not config.principal.live(agent) then
    error("peer inbox target is not the current registered session", 0)
  end
  local address = config.identity.mail_address(principal.alias)
  address.session, address.instance_id = target.session, target.instance_id
  return address
end

local function references_for(parent)
  local references, seen = {}, {}
  for _, prior in ipairs(parent.references or {}) do
    if id(prior) and prior ~= parent.id and not seen[prior] then
      references[#references + 1], seen[prior] = prior, true
    end
  end
  references[#references + 1] = parent.id
  return references
end

local function same_session(address, target)
  return address and address.host == target.host and address.id == target.id
    and address.session == target.session and address.instance_id == target.instance_id
end

local function same_operator(address, host, operator_id)
  return address and address.kind == "operator" and address.host == host and address.id == operator_id
end

local function direct_parent(parent, message_id)
  return parent and parent.peer_thread == 2 and parent.id == message_id and not parent.receipt_of
    and not parent.mail_version and parent.to and #parent.to == 1
end

local function reply_target(message, source)
  local owner = config.configured_owner()
  if message.to.id ~= owner.id then reject("no authorized sent parent") end
  local row, err = config.mail.operator_message(owner.id, message.in_reply_to)
  if err then error("cannot read the peer reply parent: " .. tostring(err), 0) end
  local parent = row and remuda.json.decode(row.envelope)
  local sent = type(parent) == "table" and parent.to and parent.to[1]
  local sender = type(parent) == "table" and parent.from
  if not (parent and parent.peer_thread == 2 and parent.id == message.in_reply_to
      and sender and sender.host == "local" and sender.kind == "operator" and sender.id == owner.id
      and sent and sent.host == "cluster:" .. source and sent.session == message.from.session
      and sent.instance_id == message.from.instance_id and (sent.id == "" or sent.id == message.from.id)) then
    reject("no authorized sent parent")
  end
  if sent.id == "" then
    local store, db = outbox_store()
    local outcome, why = store.peer_outbox_outcome(db, parent.id)
    if why then error("cannot read peer outbox outcome: " .. tostring(why), 0) end
    if not outcome or outcome.node ~= source or not outcome.recipient_id then
      error("peer inbox reply parent delivery is unconfirmed", 0)
    end
    if outcome.recipient_id ~= message.from.id then reject("no authorized sent parent") end
  end
  local references = references_for(parent)
  if references[1] ~= message.thread_id then reject("peer inbox reply thread does not match its parent") end
  return owner, references
end

local function session_reply_target(message, source)
  local recipient = live_target(message.to)
  local row, err = config.mail.operator_message(recipient.id, message.in_reply_to)
  if err then error("cannot read the peer reply parent: " .. tostring(err), 0) end
  local parent = row and remuda.json.decode(row.envelope)
  local to = parent and parent.to and parent.to[1]
  local from = parent and parent.from
  local host = "cluster:" .. source
  local sender = message.from
  local remote = {host=host, id=sender.id, session=sender.session, instance_id=sender.instance_id}
  local function matches_sender(address)
    if sender.kind == "operator" then return same_operator(address, host, sender.id) end
    return same_session(address, remote)
  end
  local sent = same_session(from, recipient) and matches_sender(to)
  local received = matches_sender(from) and same_session(to, recipient)
  if not (direct_parent(parent, message.in_reply_to) and (sent or received)) then
    reject("no authorized sent parent")
  end
  local references = references_for(parent)
  if references[1] ~= message.thread_id then reject("peer inbox reply thread does not match its parent") end
  return recipient, references
end

local function receive(message, source)
  if type(message) == "table" and message.version == 3 then return remuda._butler_group_peer.receive(message, source) end
  if type(message) == "table" and message.version == 4 then
    local managed = remuda._butler_managed_threads
    if not managed then error("Butler managed threads are unavailable", 0) end
    if message.kind == "thread_command" then return managed.receive(message, source) end
    if message.kind == "thread_delivery" then return remuda._butler_group_peer.receive(message, source) end
  end
  local caller = core_caller()
  if type(caller) ~= "table" or caller.kind ~= "peer_inbox" then
    error("threaded peer mail requires an authorized peer operation", 0)
  end
  validate(message, source)
  local sender, target = message.from, message.to
  local fields = {message.version, message.kind,
    message.created_at, message.subject, message.thread_id, message.in_reply_to or "",
    sender.kind, sender.id, sender.session, sender.instance_id or "",
    target.kind, target.id or "", target.session or "", target.instance_id or ""}
  if message.read_receipt then fields[#fields + 1] = true end
  local metadata = remuda.json.encode(remuda.json.array(fields))
  local prior, err = config.mail.peer_delivery(source, message.id)
  if err then error("cannot read the peer inbox delivery: " .. tostring(err), 0) end
  if prior then
    if prior.metadata ~= metadata or prior.body ~= message.text then
      reject("message ID already has different content")
    end
    return {message_id=message.id, recipient_id=prior.recipient_id}
  end
  local recipient, references
  if message.kind == "send" then recipient = live_target(target)
  elseif target.kind == "operator" then recipient, references = reply_target(message, source)
  else recipient, references = session_reply_target(message, source) end
  local from = {host="cluster:" .. source, kind=sender.kind, id=sender.id, alias=sender.session,
    session=sender.session, instance_id=sender.instance_id}
  local committed, why = config.mail.queue_peer(from, recipient, message, references,
    {source=source, metadata=metadata, recipient_id=recipient.id, read_receipt=message.read_receipt})
  if not committed then error(why, 0) end
  if target.kind == "session" then pcall(config.notify, committed, recipient) end
  return {message_id=committed.id, recipient_id=recipient.id}
end

local function transport()
  local cluster = remuda.cluster
  if cluster and type(cluster._peer_inbox_start) == "function" and type(cluster._peer_inbox_poll) == "function" then
    return cluster
  end
end

function outbox.available()
  return config.simple ~= nil and transport() ~= nil
end

function outbox.resolve(member)
  if not outbox.available() then return {status="unsupported"} end
  local found, _, agent = pcall(config.identity.mail_id, member, false)
  if not (found and agent and config.principal.enforcing(agent) and config.principal.live(agent)) then
    return {status="unknown-member"}
  end
  return {status="resolved", id=agent.id, session=agent.session_name, instance_id=agent.instance_id}
end

local function session_sender(sender)
  local agent = config.bus.agents[sender.alias]
  if not agent or agent.id ~= sender.id or not config.principal.enforcing(agent) or not config.principal.live(agent) then
    error("threaded peer mail requires the registered session's exact instance", 0)
  end
  return {kind="session", id=sender.id, session=agent.session_name, instance_id=agent.instance_id}
end

local function stage(sender, recipient, message, references, node, request)
  validate(message, node)
  local cluster = transport()
  if not cluster then error("threaded peer mail requires an upgraded Remuda core", 0) end
  local payload = remuda.json.encode(message)
  if type(cluster._peer_inbox_validate) == "function" then cluster._peer_inbox_validate(payload) end
  outbox_store()
  local ok, err = config.mail.stage_peer_outbox(sender, recipient, message, references, node, payload, request)
  if not ok then error("cannot queue threaded peer mail: " .. tostring(err), 0) end
  return message.id
end

function outbox.target(request)
  if not fingerprint(request.node) or not label(request.session) or not label(request.instance_id) then
    error("select an exact peer session", 0)
  end
  return {host="cluster:" .. request.node, session=request.session, instance_id=request.instance_id, id=""}
end

function outbox.send(sender, target, text, subject, request)
  local message_id = config.mail.new_message_id()
  local from = sender.kind == "operator" and {kind="operator", id=sender.id, session=sender.session}
    or session_sender(sender)
  sender.kind, sender.session, sender.instance_id = from.kind, from.session, from.instance_id
  local wire = {version=2, kind="send", id=message_id, thread_id=message_id, text=text,
    read_receipt=target.read_receipt,
    subject=subject or "Message from " .. sender.alias, created_at=os.date("!%Y-%m-%dT%H:%M:%SZ"),
    from=from, to={kind="session", id=target.id ~= "" and target.id or nil,
      session=target.session, instance_id=target.instance_id}}
  return stage(sender, target, wire, nil, target.host:sub(9), request)
end

local function reply_subject(parent)
  local subject = parent.subject
  if #subject <= 508 and not subject:match("^Re: ") then return "Re: " .. subject end
  return subject
end

local function follow_up_recipient(parent, target)
  local sent = parent.to[1]
  if not (sent.host == target.host and sent.session == target.session
      and sent.instance_id == target.instance_id) then
    error("this message was not sent directly to the selected peer session", 0)
  end
  if id(sent.id) then return sent.id end
  local store, db = outbox_store()
  local outcome, err = store.peer_outbox_outcome(db, parent.id)
  if err then error("cannot read the peer reply parent delivery: " .. tostring(err), 0) end
  if not (outcome and "cluster:" .. outcome.node == target.host and id(outcome.recipient_id)) then
    error("the original message is still queued for the selected peer session", 0)
  end
  return outcome.recipient_id
end

function outbox.operator_reply(sender, target, message_id, text, request)
  local row, err = config.mail.operator_message(sender.id, message_id)
  if err then error("cannot read the peer reply parent: " .. tostring(err), 0) end
  local parent = row and remuda.json.decode(row.envelope)
  local from = parent and parent.from
  if not direct_parent(parent, message_id) then
    error("the selected peer session did not send this message", 0)
  end
  if same_operator(from, "local", sender.id) then
    target.id = follow_up_recipient(parent, target)
  elseif parent.to and same_operator(parent.to[1], "local", sender.id)
      and from and from.kind == "session" and id(from.id) and from.host == target.host
      and from.session == target.session and from.instance_id == target.instance_id then
    target.id = from.id
  else
    error("the selected peer session did not send this message", 0)
  end
  target.kind = "session"
  local references = references_for(parent)
  local wire = {version=2, kind="reply", id=config.mail.new_message_id(), thread_id=references[1],
    read_receipt=parent.read_receipt,
    in_reply_to=parent.id, text=text, subject=reply_subject(parent), created_at=os.date("!%Y-%m-%dT%H:%M:%SZ"),
    from={kind="operator", id=sender.id, session=sender.session},
    to={kind="session", id=target.id, session=target.session, instance_id=target.instance_id}}
  return stage(sender, target, wire, references, target.host:sub(9), request)
end

function outbox.reply(sender, message_id, text)
  local from = session_sender(sender)
  local row, err = config.mail.operator_message(sender.id, message_id)
  if err then error("cannot read the peer inbox parent: " .. tostring(err), 0) end
  local parent = row and remuda.json.decode(row.envelope)
  local recipient = parent and parent.from
  local target = parent and parent.to and parent.to[1]
  local node = recipient and recipient.host:match("^cluster:(.+)$")
  if not (direct_parent(parent, message_id) and recipient and fingerprint(node)
      and target and target.host == "local" and target.id == from.id and target.session == from.session
      and target.instance_id == from.instance_id) then
    error("threaded peer reply requires a mail delivered to this exact session", 0)
  end
  local references = references_for(parent)
  sender.kind, sender.session, sender.instance_id = from.kind, from.session, from.instance_id
  local to = {kind=recipient.kind, id=recipient.id}
  if recipient.kind == "session" then to.session, to.instance_id = recipient.session, recipient.instance_id end
  local wire = {version=2, kind="reply", id=config.mail.new_message_id(),
    read_receipt=parent.read_receipt,
    thread_id=references[1], in_reply_to=parent.id, text=text, subject=reply_subject(parent), created_at=os.date("!%Y-%m-%dT%H:%M:%SZ"),
    from=from, to=to}
  return {id=stage(sender, recipient, wire, references, node), peer_reply=true}
end

local function sent_record(message_id, sender_id)
  local store, db = outbox_store()
  local sender = sender_id and config.mail.storage_key(sender_id)
  local saved, err = store.peer_outbox_outcome(db, message_id, sender)
  if err then error("cannot read peer outbox status: " .. tostring(err), 0) end
  if not saved then error("message is not in your peer outbox", 0) end
  return saved, sender, store, db
end

function outbox.status(message_id, sender_id)
  local saved = sent_record(message_id, sender_id)
  if saved.rejection then return "rejected", saved.rejection end
  return saved.recipient_id and "accepted" or "queued"
end

function outbox.report(message_id, sender_id)
  local saved, sender, store, db = sent_record(message_id, sender_id)
  if saved.rejection then return "rejected " .. message_id .. ": " .. saved.rejection end
  if not saved.recipient_id then return "queued " .. message_id .. "; recipient storage is unconfirmed" end
  local accepted = "accepted " .. message_id .. " by the recipient inbox"
  if store.peer_has_read_receipt(db, sender, message_id, "cluster:" .. saved.node, saved.recipient_id) then
    accepted = accepted .. "; recipient read receipt recorded"
  end
  return remuda._butler_cluster_mail.delivery_status(saved.node, message_id, sender_id, saved.recipient_id, accepted)
end

local function retry(store, db, job, now)
  local delay = math.min(60, 2 ^ math.min(job.attempts, 6))
  store.retry_peer_outbox(db, job.message_id, now + delay)
end

function outbox.tick()
  local cluster = transport()
  if not cluster or not config.simple then return end
  local store, db = outbox_store()
  local now, active = os.time(), 0
  for message_id, job in pairs(running) do
    local called, answer, err = pcall(cluster._peer_inbox_poll, job.handle)
    if called and not answer and not err then
      active = active + 1
    else
      running[message_id] = nil
      local decoded, ack = pcall(remuda.json.decode, answer)
      local reason = type(err) == "string" and (err:match("^Butler direct mail rejected: ([^\n]+)")
        or err:match("^runtime error: Butler direct mail rejected: ([^\n]+)"))
      if called and decoded and type(ack) == "table" and ack.message_id == message_id and id(ack.recipient_id)
          and (not job.expected_recipient or job.expected_recipient == ack.recipient_id) then
        store.accept_peer_outbox(db, message_id, ack.recipient_id)
      elseif called and reason then
        store.reject_peer_outbox(db, message_id, reason)
      else
        retry(store, db, job, now)
      end
    end
  end
  if active >= MAX_JOBS then return end
  local rows, err = store.due_peer_outbox(db, now, MAX_JOBS * 2)
  if not rows then error("cannot read peer outbox: " .. tostring(err), 0) end
  for _, job in ipairs(rows) do
    if not running[job.message_id] then
      local started, handle = pcall(cluster._peer_inbox_start, job.node, job.payload)
      if started and type(handle) == "number" then
        job.handle = handle
        job.expected_recipient = remuda.json.decode(job.payload).to.id
        running[job.message_id] = job
        active = active + 1
        if active == MAX_JOBS then break end
      else
        retry(store, db, job, now)
      end
    end
  end
end

remuda._butler_peer_inbox = receive
remuda._butler_peer_outbox = outbox
