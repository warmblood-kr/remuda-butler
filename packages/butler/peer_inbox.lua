-- Threaded peer mail is data from the authenticated native listener. Legacy
-- aliases and receipt delivery stay on the separate cluster_mail path.
local config = assert(remuda._butler_peer_inbox_config)
local core_caller = assert(config.principal.core_caller)

local function id(value)
  return config.identity.is_ulid(value) and value:match("^[0-7]") ~= nil
end

local function label(value)
  return type(value) == "string" and value ~= "" and #value <= 256 and not value:find("%c")
end

local function fields(value, allowed)
  if type(value) ~= "table" then return false end
  for key in pairs(value) do if not allowed[key] then return false end end
  return true
end

local ENVELOPE = {version=true, kind=true, id=true, created_at=true, subject=true, text=true,
  thread_id=true, in_reply_to=true, from=true, to=true}
local ADDRESS = {kind=true, id=true, session=true, instance_id=true}

local function validate(message, source)
  if type(source) ~= "string" or #source > 120 or not source:match("^SHA256:[A-Za-z0-9+/=_-]+$")
      or not fields(message, ENVELOPE) or message.version ~= 2 or not id(message.id)
      or not id(message.thread_id) or type(message.created_at) ~= "string"
      or not message.created_at:match("^%d%d%d%d%-%d%d%-%d%dT%d%d:%d%d:%d%dZ$")
      or type(message.subject) ~= "string" or message.subject == "" or #message.subject > 512
      or message.subject:find("%c") or type(message.text) ~= "string" or message.text == ""
      or #message.text > 65536 or message.text:find("[%z\1-\8\11\12\14-\31\127]")
      or not fields(message.from, ADDRESS) or not id(message.from.id) or not label(message.from.session)
      or not fields(message.to, ADDRESS) then
    error("invalid peer inbox envelope", 0)
  end
  local from, to = message.from, message.to
  if message.kind == "send" and message.thread_id == message.id and message.in_reply_to == nil
      and from.kind == "operator" and from.instance_id == nil and to.kind == "session"
      and label(to.session) and label(to.instance_id) and (to.id == nil or id(to.id)) then return end
  if message.kind == "reply" and id(message.in_reply_to) and message.in_reply_to ~= message.id
      and message.thread_id ~= message.id and from.kind == "session" and label(from.instance_id)
      and to.kind == "operator" and id(to.id) and to.session == nil and to.instance_id == nil then return end
  error("invalid peer inbox message direction or thread", 0)
end

local function live_target(target)
  local principal = config.principal.resolve({kind="session", session=target.session, instance_id=target.instance_id})
  local agent = principal.tag == "member" and config.bus.agents[principal.alias]
  if not agent or not config.principal.enforcing(agent) or not config.principal.live(agent)
      or target.id ~= nil and target.id ~= principal.id then
    error("peer inbox target is not the current registered session", 0)
  end
  local address = config.identity.mail_address(principal.alias)
  address.session, address.instance_id = target.session, target.instance_id
  return address
end

local function reply_target(message, source)
  local owner = config.configured_owner()
  if message.to.id ~= owner.id then error("peer inbox reply has no authorized sent parent", 0) end
  local row, err = config.mail.operator_message(owner.id, message.in_reply_to)
  if err then error("cannot read the peer reply parent: " .. tostring(err), 0) end
  local parent = row and remuda.json.decode(row.envelope)
  local sent = type(parent) == "table" and parent.to and parent.to[1]
  local sender = type(parent) == "table" and parent.from
  if not (parent and parent.peer_thread == 2 and parent.id == message.in_reply_to
      and sender and sender.host == "local" and sender.kind == "operator" and sender.id == owner.id
      and sent and sent.host == "cluster:" .. source and sent.session == message.from.session
      and sent.instance_id == message.from.instance_id and (sent.id == "" or sent.id == message.from.id)) then
    error("peer inbox reply has no authorized sent parent", 0)
  end
  local references, seen = {}, {}
  for _, prior in ipairs(parent.references or {}) do
    if id(prior) and prior ~= parent.id and not seen[prior] then
      references[#references + 1], seen[prior] = prior, true
    end
  end
  references[#references + 1] = parent.id
  if references[1] ~= message.thread_id then error("peer inbox reply thread does not match its parent", 0) end
  return owner, references
end

local function receive(message, source)
  local caller = core_caller()
  if type(caller) ~= "table" or caller.kind ~= "peer_inbox" then
    error("threaded peer mail requires an authorized peer operation", 0)
  end
  validate(message, source)
  local sender, target = message.from, message.to
  local metadata = remuda.json.encode(remuda.json.array({message.version, message.kind,
    message.created_at, message.subject, message.thread_id, message.in_reply_to or "",
    sender.kind, sender.id, sender.session, sender.instance_id or "",
    target.kind, target.id or "", target.session or "", target.instance_id or ""}))
  local prior, err = config.mail.peer_delivery(source, message.id)
  if err then error("cannot read the peer inbox delivery: " .. tostring(err), 0) end
  if prior then
    if prior.metadata ~= metadata or prior.body ~= message.text then
      error("peer inbox message ID already has different content", 0)
    end
    return {message_id=message.id, recipient_id=prior.recipient_id}
  end
  local recipient, references
  if message.kind == "send" then recipient = live_target(target)
  else recipient, references = reply_target(message, source) end
  local from = {host="cluster:" .. source, kind=sender.kind, id=sender.id, alias=sender.session,
    session=sender.session, instance_id=sender.instance_id}
  local committed, why = config.mail.queue_peer(from, recipient, message, references,
    {source=source, metadata=metadata, recipient_id=recipient.id})
  if not committed then error(why, 0) end
  if message.kind == "send" then pcall(config.notify, committed, recipient) end
  return {message_id=committed.id, recipient_id=recipient.id}
end

remuda._butler_peer_inbox = receive
