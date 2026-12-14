-- One group payload per destination, with a durable outcome for every pin.
local config = assert(remuda._butler_group_peer_config)
local member = config.operator.selected_member
local core_caller = assert(config.principal.core_caller)
local M, running = {}, {}
local MAX_JOBS = 8

local function cluster_nodes()
  local list, why = remuda.cluster.nodes()
  if type(list) ~= "table" then error("peer group requires cluster membership: " .. tostring(why), 0) end
  local self, admitted
  admitted = {}
  for _, node in ipairs(list) do
    admitted[node.fingerprint] = true
    if node.self then self = node.fingerprint end
  end
  if not self then error("cannot resolve this node's cluster identity", 0) end
  return self, admitted
end

local function identifier(value)
  return config.identity.is_ulid(value) and value:match("^[0-7]") ~= nil
end

local function label(value)
  return type(value) == "string" and value ~= "" and #value <= 256 and not value:find("%c")
end

local function fingerprint(value)
  return label(value) and value:match("^SHA256:[A-Za-z0-9+/=_-]+$") ~= nil
end

local function key(address)
  return address.node .. "\0" .. address.session .. "\0" .. (address.instance_id or "")
end

function M.target(spec)
  if spec.node == nil then return member(spec) end
  if not fingerprint(spec.node) then error("invalid group recipient node", 0) end
  local self, admitted = cluster_nodes()
  if spec.node == self then return member(spec) end
  if not admitted[spec.node] then error("group recipient node is not admitted", 0) end
  return {host="cluster:" .. spec.node, kind="session", id="", alias=spec.session,
    session=spec.session, instance_id=spec.instance_id}
end

local function wire_address(address, local_node)
  return {node=address.host:match("^cluster:(.+)$") or local_node,
    kind=address.kind == "operator" and "operator" or "session", id=address.id ~= "" and address.id or nil,
    session=address.session, instance_id=address.instance_id}
end

local function local_address(address, local_node)
  return {host=address.node == local_node and "local" or "cluster:" .. address.node,
    kind=address.kind, id=address.id or "", session=address.session, instance_id=address.instance_id,
    alias=address.session, leader=""}
end

local function sqlite()
  if not config.simple then error("peer group delivery requires SQLite", 0) end
  return config.simple.store, config.simple.db
end

function M.prepare(sender, recipients, text, fields, kind)
  local remote = {}
  for _, recipient in ipairs(recipients) do
    local node = recipient.address.host:match("^cluster:(.+)$")
    if node then remote[node], recipient.deliver = true, false end
  end
  if not next(remote) then return end
  if text:find("[%z\1-\8\11\12\14-\31\127]") then error("peer group body contains a control character", 0) end
  local self = cluster_nodes()
  local validate = remuda.cluster._peer_inbox_validate
  if type(validate) ~= "function" then error("peer group delivery requires an upgraded Remuda core", 0) end
  fields.id = fields.id or config.mail.new_message_id()
  fields.created_at = fields.created_at or os.date("!%Y-%m-%dT%H:%M:%SZ")
  local managed = fields.thread_scope ~= nil
  local wire = {version=managed and 4 or 3, kind=managed and "thread_delivery" or kind,
    id=fields.id, from=wire_address(sender, self), thread_scope=fields.thread_scope,
    subject=fields.subject, text=text, created_at=fields.created_at,
    thread_id=fields.references and fields.references[1] or fields.id, references=fields.references,
    in_reply_to=fields.in_reply_to, forward_of=fields.forward_of, group_root=fields.group_root,
    recipients=remuda.json.array({})}
  for _, recipient in ipairs(recipients) do
    local address = wire_address(recipient.address, self)
    address.role, address.copy = recipient.role, recipient.copy
    wire.recipients[#wire.recipients + 1] = address
  end
  fields.jobs = {}
  for node in pairs(remote) do
    wire.target_node = node
    local payload = remuda.json.encode(wire)
    validate(payload)
    fields.jobs[#fields.jobs + 1] = {node=node, payload=payload}
  end
end

local function address_valid(address)
  return type(address) == "table" and fingerprint(address.node) and label(address.session)
    and (address.id == nil or identifier(address.id))
    and ((address.kind == "operator" and address.instance_id == nil and identifier(address.id))
      or (address.kind == "session" and label(address.instance_id)))
end

local function validate_group(wire, source)
  local managed = type(wire) == "table" and wire.version == 4 and wire.kind == "thread_delivery"
  if type(wire) ~= "table" or (wire.version ~= 3 and not managed) or not identifier(wire.id) or not identifier(wire.thread_id)
      or not fingerprint(wire.target_node) or not address_valid(wire.from)
      or (not managed and wire.from.node ~= source)
      or not identifier(wire.from.id) or type(wire.subject) ~= "string" or wire.subject == ""
      or #wire.subject > 512 or wire.subject:find("%c") or type(wire.text) ~= "string" or wire.text == ""
      or #wire.text > 65536 or wire.text:find("[%z\1-\8\11\12\14-\31\127]")
      or type(wire.created_at) ~= "string" or not wire.created_at:match("^%d%d%d%d%-%d%d%-%d%dT%d%d:%d%d:%d%dZ$")
      or type(wire.recipients) ~= "table" or #wire.recipients == 0 or #wire.recipients > 64 then
    error("invalid peer group envelope", 0)
  end
  if managed and (wire.group_root ~= nil or wire.thread_scope ~= source .. "/" .. wire.thread_id) then
    error("managed thread delivery must come from its origin", 0)
  end
  if not managed and wire.thread_scope ~= nil then error("invalid legacy group thread scope", 0) end
  local scoped = wire.group_root ~= nil
  if scoped and (wire.kind ~= "send_many" or wire.from.kind ~= "session"
      or not identifier(wire.group_root) or wire.group_root == wire.id) then
    error("invalid peer group topic scope", 0)
  end
  if wire.kind == "reply_all" or managed then
    if not identifier(wire.in_reply_to) or wire.thread_id == wire.id or wire.forward_of ~= nil
        or type(wire.references) ~= "table" or #wire.references > 128 or wire.references[1] ~= wire.thread_id
        or wire.references[#wire.references] ~= wire.in_reply_to then error("invalid peer group reply chain", 0) end
    local seen = {}
    for _, id in ipairs(wire.references) do
      if not identifier(id) or id == wire.id or seen[id] then error("invalid peer group reply chain", 0) end
      seen[id] = true
    end
  elseif (wire.kind ~= "send_many" and wire.kind ~= "forward") or (not scoped and wire.from.kind ~= "operator")
      or wire.thread_id ~= wire.id or wire.references ~= nil or wire.in_reply_to ~= nil
      or (wire.kind == "forward" and not identifier(wire.forward_of))
      or (wire.kind == "send_many" and wire.forward_of ~= nil) then
    error("invalid peer group direction", 0)
  end
  local seen = {}
  for _, recipient in ipairs(wire.recipients) do
    if not address_valid(recipient) or (recipient.role ~= "to" and recipient.role ~= "cc")
        or (not managed and not scoped and wire.kind ~= "reply_all" and recipient.kind ~= "session")
        or (recipient.copy ~= nil and (not managed or recipient.copy ~= true or
          key(recipient) ~= key(wire.from) or recipient.id ~= wire.from.id))
        or seen[key(recipient)] then
      error("invalid peer group recipient", 0)
    end
    seen[key(recipient)] = true
  end
end

local function same_group_audience(wire, root, self)
  local participants = {}
  local function include(address)
    local pin = wire_address(address, self)
    participants[key(pin)] = pin
  end
  include(root.from)
  for _, recipient in ipairs(root.to) do include(recipient) end
  for _, recipient in ipairs(root.cc) do include(recipient) end
  participants[key(wire.from)] = nil
  local count = 0
  for _ in pairs(participants) do count = count + 1 end
  if #wire.recipients ~= count then return false end
  for _, recipient in ipairs(wire.recipients) do
    local known = participants[key(recipient)]
    if not known or known.kind ~= recipient.kind
        or (known.id and recipient.id and known.id ~= recipient.id) then return false end
  end
  return true
end

local function authorized_parent(wire, target, self)
  if wire.version == 4 then return true end
  local source_id = wire.group_root or wire.in_reply_to
  if not source_id then return true end
  local row, err = config.mail.operator_message(target.id, source_id)
  if err then error("cannot read the peer group scope: " .. tostring(err), 0) end
  local parent = row and remuda.json.decode(row.envelope)
  if not parent or parent.mail_version ~= 3 then return false end
  local managed = remuda._butler_managed_threads
  if managed and wire.kind == "reply_all" and managed.scope_for(target, parent) then return false end
  if wire.group_root then
    if not remuda._butler_group_mail.is_root(parent, source_id)
        or not same_group_audience(wire, parent, self) then return false end
  else
    local references = parent.references or {}
    if #wire.references ~= #references + 1 or wire.references[#wire.references] ~= parent.id then return false end
    for i, id in ipairs(references) do if wire.references[i] ~= id then return false end end
  end
  local function from_sender(address)
    if address.host ~= "cluster:" .. wire.from.node or address.session ~= wire.from.session
        or address.instance_id ~= wire.from.instance_id then return false end
    if address.id ~= "" then return address.id == wire.from.id end
    if parent.from.host ~= "local" then return true end
    local store, db = sqlite()
    local outcomes, why = store.peer_group_outcomes(db, parent.id)
    if not outcomes then error("cannot read the peer parent confirmation: " .. tostring(why), 0) end
    for _, outcome in ipairs(outcomes) do
      if outcome.node == wire.from.node and outcome.ack then
        local ack = remuda.json.decode(outcome.ack)
        for _, receipt in ipairs(ack.recipients) do
          if receipt.session == wire.from.session and receipt.instance_id == wire.from.instance_id then
            return receipt.status == "accepted" and receipt.recipient_id == wire.from.id
          end
        end
        return false
      end
    end
    error("peer group reply parent delivery is unconfirmed", 0)
  end
  if from_sender(parent.from) then return true end
  for _, set in ipairs({parent.to, parent.cc}) do
    for _, address in ipairs(set) do if from_sender(address) then return true end end
  end
  return false
end

local function target_address(spec)
  local actor = spec.kind == "operator" and config.operator.configured_owner() or member(spec)
  if spec.id and actor.id ~= spec.id then error("peer group identity changed", 0) end
  return actor
end

function M.receive(wire, source)
  local caller = core_caller()
  if type(caller) ~= "table" or caller.kind ~= "peer_inbox" then error("peer group requires an authorized peer operation", 0) end
  validate_group(wire, source)
  local self = cluster_nodes()
  if self ~= wire.target_node then error("peer group belongs to another node", 0) end
  local store, db = sqlite()
  local metadata = {}
  for field, value in pairs(wire) do if field ~= "text" then metadata[field] = value end end
  metadata = remuda.json.encode(metadata)
  local existing, why = store.peer_group_receipt(db, source, wire.id)
  if why then error("cannot read peer group receipt: " .. tostring(why), 0) end
  if existing then
    if existing.metadata ~= metadata or existing.body ~= wire.text then error("peer group ID already has different content", 0) end
    return remuda.json.decode(existing.ack)
  end
  local view, replica
  if wire.version == 4 then
    view, replica = remuda._butler_managed_threads.replica(wire.thread_scope, source, wire.thread_id, wire, self)
  end
  local recipients, notices, ack = {}, {}, {message_id=wire.id, recipients=remuda.json.array({})}
  local accepted = false
  for _, spec in ipairs(wire.recipients) do
    local entry = {address=local_address(spec, self), role=spec.role, deliver=false, copy=spec.copy}
    recipients[#recipients + 1] = entry
    if spec.node == self then
      local receipt = {session=spec.session, instance_id=spec.instance_id, status="rejected"}
      local ok, actor = pcall(target_address, spec)
      if ok and authorized_parent(wire, actor, self) then
        accepted = true
        receipt.status, receipt.recipient_id = "accepted", actor.id
        entry.deliver, entry.mailbox_id = true, actor.id
        if actor.kind ~= "operator" and not spec.copy then notices[#notices + 1] = actor end
      end
      ack.recipients[#ack.recipients + 1] = receipt
    end
  end
  if #ack.recipients == 0 then error("peer group has no local recipient", 0) end
  if wire.version == 4 and not accepted then return ack end
  local fields = {id=wire.id, created_at=wire.created_at, subject=wire.subject, forward_of=wire.forward_of,
    thread_scope=wire.thread_scope, thread_view=view, thread_head=replica,
    in_reply_to=wire.in_reply_to, references=wire.references, receipt={source=source, metadata=metadata, ack=remuda.json.encode(ack)}}
  local stored, err = config.mail.queue_logical(local_address(wire.from, self), recipients, wire.text, fields)
  if not stored then error("cannot store peer group: " .. tostring(err), 0) end
  for _, actor in ipairs(notices) do pcall(config.notify, stored, actor) end
  return ack
end

local function permanent_peer_rejection(job, err)
  local reason = type(err) == "string" and err:match("^[^\r\n]+")
  local v3 = reason == "invalid peer group direction" or reason == "runtime error: invalid peer group direction" or
    reason == "peer does not support group inbox v3"
  local v4 = reason == "peer does not support group inbox v4" or
    reason == "runtime error: invalid peer inbox envelope" or reason == "Butler threaded peer inbox is unavailable"
    or reason == "runtime error: Butler managed threads are unavailable"
  if not v3 and not v4 then return end
  local wire = remuda.json.decode(job.payload)
  if not (wire.group_root and v3) and not (wire.version == 4 and v4) then return end
  local receipts = remuda.json.array({})
  for _, spec in ipairs(wire.recipients) do
    if spec.node == job.node then
      receipts[#receipts + 1] = {session=spec.session, instance_id=spec.instance_id, status="rejected"}
    end
  end
  return remuda.json.encode({message_id=job.message_id, recipients=receipts})
end

function M.tick()
  local cluster = remuda.cluster
  if not config.simple or not cluster or type(cluster._peer_inbox_start) ~= "function" then return end
  local store, db = sqlite()
  local now, active = os.time(), 0
  local function finish(job, ack)
    local delay = math.min(60, 2 ^ math.min(job.attempts, 6))
    store.finish_peer_group(db, job.message_id, job.node, ack, now + delay)
  end
  for job_key, job in pairs(running) do
    local ok, ack, err = pcall(cluster._peer_inbox_poll, job.handle)
    if ok and not ack and not err then active = active + 1
    else
      running[job_key] = nil
      finish(job, ok and (ack or permanent_peer_rejection(job, err)) or nil)
    end
  end
  if active >= MAX_JOBS then return end
  local rows, err = store.due_peer_groups(db, now, MAX_JOBS * 2)
  if not rows then error("cannot read peer group outbox: " .. tostring(err), 0) end
  for _, job in ipairs(rows) do
    local job_key = job.message_id .. "\0" .. job.node
    if not running[job_key] then
      local ok, handle = pcall(cluster._peer_inbox_start, job.node, job.payload)
      if ok and type(handle) == "number" then
        job.handle, running[job_key] = handle, job
        active = active + 1
        if active == MAX_JOBS then break end
      else finish(job) end
    end
  end
end

function M.delivery_states(id)
  local store, db = sqlite()
  local rows, err = store.peer_group_outcomes(db, id)
  if not rows then error("cannot read peer group delivery states: " .. tostring(err), 0) end
  local outcomes = {}
  for _, row in ipairs(rows) do
    local status = {}
    if row.ack then
      local ack = remuda.json.decode(row.ack)
      for _, receipt in ipairs(ack.recipients) do
        status[receipt.session .. "\0" .. (receipt.instance_id or "")] = receipt.status
      end
    end
    outcomes[row.node] = status
  end
  return outcomes
end

remuda._butler_group_peer = M
M.cluster_nodes, M.wire_address, M.local_address = cluster_nodes, wire_address, local_address
M.address_valid, M.target_address = address_valid, target_address
