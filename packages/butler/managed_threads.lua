-- The original writer's node owns each managed thread. Other nodes submit
-- writes to it and store only mailbox-authorized deliveries.
local config = assert(remuda._butler_managed_threads_config)
local mail, simple = config.mail, config.simple
local peer, group = config.peer, config.group
local model, actions = config.membership, config.actions
local M = {}
if not simple or not actions.supports_wire() then
  remuda._butler_managed_threads = nil
  return
end

local store, db = simple.store, simple.db
local scan_after

local function read(result, err)
  if err then error("managed thread storage: " .. tostring(err), 0) end
  return result
end

local function head(scope)
  local row = read(store.managed_thread(db, scope))
  if row then return row.revision, remuda.json.decode(row.state) end
  return 0
end

local function change(scope, revision, state)
  return {scope=scope, previous_revision=revision, state=remuda.json.encode(state)}
end

local function held(actor, id)
  if not config.identity.is_ulid(id) then error("expected a Butler message ID", 0) end
  local row = read(mail.operator_message(actor.id, id))
  return row and remuda.json.decode(row.envelope)
end

local function split(scope)
  if type(scope) ~= "string" then return end
  local origin, root = scope:match("^(.+)/([0-9A-Z]+)$")
  if not root or not config.identity.is_ulid(root) then return end
  return origin, root
end

-- A direct conversation can be adopted only from its actual participants.
-- The initiating operator owns the new head and the old envelopes stay intact.
local function direct_correspondent(root, operator)
  if not root or root.mail_version or root.receipt_of or root.matrix or root.in_reply_to
      or #(root.references or {}) ~= 0 or not root.to or #root.to ~= 1 then return end
  local function same(address)
    return address.host == operator.host and address.id == operator.id and address.kind == "operator"
  end
  local other
  if same(root.from) then other = root.to[1]
  elseif same(root.to[1]) then other = root.from end
  if other and other.kind ~= "operator" and type(other.instance_id) == "string"
      and other.instance_id ~= "" then return other end
end

local function root_of(actor, parent, self, admit)
  local root_id = (parent.references or {})[1] or parent.id
  local root = held(actor, root_id)
  if root and root.id == root_id and admit and direct_correspondent(root, actor) then
    return self .. "/" .. root_id, root
  end
  if not group.is_root(root, root_id) then return end
  local origin = peer.wire_address(root.from, self).node
  return origin .. "/" .. root_id, root
end

function M.scope_for(actor, parent)
  if parent.thread_scope then return parent.thread_scope end
  if not group.is_root(parent, parent.id) and not (parent.references or {})[1] then return end
  local ok, self = pcall(peer.cluster_nodes)
  if not ok then return end
  local scope = root_of(actor, parent, self)
  if scope then
    local _, state = head(scope)
    if state and not state.aborted and (state.replica or not state.phase or state.phase == "binding") then
      return scope
    end
  end
end

-- The authenticated authority may relay a reply by another participant.
-- Use a locally held direct root to preserve the existing view, even if its
-- correspondent was omitted from the delivery that first created the replica.
local function witnessed_direct(origin, root, self)
  local receipt = read(mail.peer_delivery(origin, root))
  if not receipt then return false end
  local existing = held({id=receipt.recipient_id}, root)
  if not existing or existing.id ~= root then return false end
  local operator = existing.from
  if operator.kind ~= "operator" or operator.host ~= "cluster:" .. origin then return false end
  local other = direct_correspondent(existing, operator)
  if not other or other.host ~= "local" or other.id ~= receipt.recipient_id then return false end
  return pcall(peer.target_address, peer.wire_address(other, self))
end

function M.replica(scope, origin, root, wire, self)
  local revision, prior = head(scope)
  if prior then
    if not prior.replica then error("cannot replace the local thread authority", 0) end
    if not prior.aborted then return prior.view end
  end
  local receipt = read(store.peer_group_receipt(db, origin, root))
  local row = receipt and read(store.logical_message(db, root))
  local parent = row and remuda.json.decode(row.envelope)
  local witnessed = false
  if group.is_root(parent, root) and parent.from.host == "cluster:" .. origin then
    for _, pin in ipairs(remuda.json.decode(receipt.ack).recipients) do
      if pin.status == "accepted" then witnessed = true; break end
    end
  end
  local view = (witnessed or (wire and witnessed_direct(origin, root, self))) and root or scope
  return view, change(scope, revision, {replica=true, view=view, generation=prior and prior.generation})
end

local function cache_delivery_receipts()
  local cached = {}
  return function(id, address)
    if not cached[id] then
      cached[id] = {}
      for _, row in ipairs(read(store.peer_group_outcomes(db, id))) do
        local pins = {}
        for _, pin in ipairs(row.ack and remuda.json.decode(row.ack).recipients or {}) do
          pins[pin.session .. "\0" .. (pin.instance_id or "")] = pin
        end
        cached[id][row.node] = pins
      end
    end
    local node = cached[id][address.node]
    return node and node[address.session .. "\0" .. (address.instance_id or "")]
  end
end

local function accepted(receipts)
  return function(id, address, exact_id)
    local receipt = receipts(id, address)
    return receipt and receipt.status == "accepted" and
      (exact_id == nil or receipt.recipient_id == exact_id)
  end
end

local function normalized_state(state, receipts)
  local members = remuda.json.array({})
  for _, member in ipairs(state.members) do
    local address = member.address
    local pin = member.pending and receipts(member.pending, address)
    if pin and pin.status == "accepted" then
      local resolved = {node=address.node, kind=address.kind, session=address.session,
        instance_id=address.instance_id, id=pin.recipient_id}
      members[#members + 1] = {address=resolved}
    elseif not pin or pin.status ~= "rejected" then
      members[#members + 1] = member
    end
  end
  return {owner=state.owner, members=members}
end

local function seed(root, self)
  local original_to, nodes, known_nodes = {}, remuda.json.array({}), {}
  local receipts = cache_delivery_receipts()
  local function include(address, member)
    local pin = peer.wire_address(address, self)
    if pin.node ~= self then
      local receipt = receipts(root.id, pin)
      if not receipt then error("initial thread delivery is still pending", 0) end
      if receipt.status ~= "accepted" then return end
      pin.id = receipt.recipient_id
      if not known_nodes[pin.node] then
        known_nodes[pin.node] = true
        nodes[#nodes + 1] = pin.node
      end
    end
    if member then original_to[#original_to + 1] = pin end
  end
  for _, address in ipairs(root.to) do include(address, true) end
  -- Legacy ReplyAll included both fields. Preserve that initial audience
  -- when the existing thread adopts explicit membership.
  for _, address in ipairs(root.cc) do include(address, true) end
  table.sort(nodes)
  local state = model.new(peer.wire_address(root.from, self), original_to)
  if #state.members > 64 then error("managed threads support at most 64 participants", 0) end
  return state, nodes
end

local function begin_migration(scope, revision, state, nodes, phase)
  local _, root = split(scope)
  local operation = phase == "probing" and "probe" or (state.aborting and "unbind" or "bind")
  if operation == "bind" then state.generation = revision + 1 end
  local queue, ids = {}, remuda.json.array({})
  for _, node in ipairs(nodes) do
    local job = actions.command(node, operation, {scope=scope, root=root, generation=state.generation})
    queue[#queue + 1], ids[#ids + 1] = job, job.id
  end
  state.phase, state.nodes, state.commands = phase, nodes, ids
  read(store.update_managed_thread(db, change(scope, revision, state), queue))
end

local function advance(row)
  local state = remuda.json.decode(row.state)
  local incomplete, rejected = false, false
  for _, id in ipairs(state.commands) do
    local status = read(store.thread_command_status(db, id))
    if status == "rejected" then rejected = true
    elseif status ~= "accepted" then incomplete = true end
  end
  if rejected and state.phase == "binding" and not state.aborting then
    state.aborting = true
    begin_migration(row.scope, row.revision, state, state.nodes, "binding")
  elseif incomplete and (not rejected or state.phase == "binding") then return
  elseif rejected or state.aborting then
    state.phase, state.commands, state.nodes = "blocked", nil, nil
    read(store.update_managed_thread(db, change(row.scope, row.revision, state)))
  elseif state.phase == "probing" then
    begin_migration(row.scope, row.revision, state, state.nodes, "binding")
  else
    state.phase, state.nodes, state.commands = nil, nil, nil
    read(store.update_managed_thread(db, change(row.scope, row.revision, state)))
  end
end

function M.tick()
  actions.tick()
  local rows = read(store.pending_managed_threads(db, 8, scan_after))
  if #rows == 0 then scan_after = nil; return end
  for _, row in ipairs(rows) do
    scan_after = row.scope
    advance(row)
  end
end

local function parent_or_refuse(from, id)
  local parent = held(from, id)
  if not parent or parent.mail_version ~= 3 or parent.receipt_of then
    error("message was not delivered to this group mailbox", 0)
  end
  return parent
end

local function roster(state, revision, actor, receipts)
  local result, active_recipients = remuda.json.array({}), remuda.json.array({})
  for _, address in ipairs(model.active(state, accepted(receipts))) do
    result[#result + 1] = {session=address.session, node=address.node, instance_id=address.instance_id}
    if address.instance_id then
      active_recipients[#active_recipients + 1] = {
        session=address.session, node=address.node, instance_id=address.instance_id, role="to",
      }
    end
  end
  for _, member in ipairs(state.members) do
    local address = member.address
    if member.pending and not receipts(member.pending, address) then
      result[#result + 1] = {session=address.session, node=address.node,
        instance_id=address.instance_id, pending=true}
    end
  end
  return {revision=revision, can_manage=model.owner(state, actor), members=result,
    active_recipients=active_recipients}
end

function M.roster(from, id)
  local parent = parent_or_refuse(from, id)
  local self = peer.cluster_nodes()
  local scope, root = root_of(from, parent, self, true)
  local direct = direct_correspondent(root, from)
  if not scope or not root or (not direct and
      (root.from.host ~= "local" or root.from.id ~= from.id)) then
    error("this thread has no manageable root at this mailbox", 0)
  end
  local revision, state = head(scope)
  local actor = peer.wire_address(from, self)
  if not state and direct then error("this direct thread has no managed participants", 0) end
  local result = roster(state or seed(root, self), revision, actor, cache_delivery_receipts())
  result.guarded_membership = result.can_manage and state ~= nil and not state.replica
    and not state.phase and not state.aborted
  return result
end

local function chosen(specs, self)
  if not specs then return end
  group.pinned_recipients(specs)
  local list = {}
  for _, spec in ipairs(specs) do
    list[#list + 1] = {address=peer.wire_address(peer.target(spec), self), role=spec.role}
  end
  return list
end

local function author_selection(parent, self)
  return {{address=peer.wire_address(parent.from, self), role="to"}}
end

local function project(state, actor, selection, id, self, explicit_addressing, include_current)
  local receipts = cache_delivery_receipts()
  state = normalized_state(state, receipts)
  local addresses, updated = model.plan(state, actor, selection, id, self,
    accepted(receipts), explicit_addressing, include_current)
  local recipients = {}
  for _, choice in ipairs(addresses) do
    local pin = choice.address
    local address = pin.node == self and peer.target_address(pin) or peer.local_address(pin, self)
    recipients[#recipients + 1] = {address=address, role=choice.role}
  end
  return recipients, updated, state
end

local function stage(scope, revision, state, actor, parent, selection, text, record, id, remote, explicit_addressing, include_current, verify)
  local self = peer.cluster_nodes()
  local _, root = split(scope)
  local recipients, updated, normalized = project(state, actor, selection, id, self, explicit_addressing, include_current)
  if remote then
    recipients[#recipients + 1] = {address=peer.local_address(actor, self), role="to", copy=true}
  end
  local fields = {id=id, subject=group.thread_subject("Re: ", parent.subject),
    in_reply_to=parent.id, references=group.reply_references(parent), thread_scope=scope, thread_view=root,
    thread_command_receipt=remote, verify_delivery=verify and function() verify(self, recipients) end}
  if updated or revision == 0 then fields.thread_head = change(scope, revision, updated or normalized) end
  return group.stage(peer.local_address(actor, self), recipients, text, fields, record, "reply_all")
end

function M.send(from, request, parent, specs, activate)
  local admit = request.kind == "thread_admit"
  local author_only = request.kind == "reply_author"
  local scope = not admit and M.scope_for(from, parent) or nil
  if not scope and not activate then return end
  local root
  local self = peer.cluster_nodes()
  if not scope then
    scope, root = root_of(from, parent, self, true)
    if not root or (not direct_correspondent(root, from) and
        (root.from.host ~= "local" or root.from.id ~= from.id)) then
      error("this thread has no manageable root at this mailbox", 0)
    end
  end
  if not scope then return end
  local origin = split(scope)
  local text = group.text_body(request.text)
  local pins = specs and group.pinned_recipients(specs) or ""
  local record, replay = group.request_record(from, request.request_id, {4, request.kind, parent.id, pins}, text)
  if replay then return {message_id=replay} end
  local actor = peer.wire_address(from, self)
  local revision, state = head(scope)
  if origin ~= self then
    -- A separate operation makes an older authority reject a private reply
    -- instead of interpreting it as a reply to all participants.
    local job = actions.command(origin, author_only and "reply_author" or "reply",
      {scope=scope, from=actor, parent=parent.id, text=text, selected=specs})
    local request_key
    if record then
      local hash = assert(remuda.butler.guard_approval.sha256)
      request_key = {actor=from.id, id=record.id,
        digest=hash(remuda.json.encode(remuda.json.array({scope, record.metadata, text})))}
    end
    local id = actions.enqueue(job, request_key)
    return {message_id=id, delivery="queued"}
  end
  if not state or state.phase == "blocked" then
    if state and request.request_id and state.request_id == request.request_id then
      error("thread participant change requires supported peers", 0)
    end
    local direct = direct_correspondent(root, from)
    local initial, nodes
    if direct then
      local correspondent = peer.wire_address(direct, self)
      if correspondent.node == self then
        correspondent = peer.wire_address(peer.target_address(correspondent), self)
      end
      initial, nodes = model.new(actor, {correspondent}), {}
    else
      initial, nodes = seed(root, self)
    end
    if #nodes == 0 then state = initial
    else
      initial.request_id = request.request_id
      begin_migration(scope, revision, initial, nodes, "probing")
      error("thread participation is being prepared; try again shortly", 0)
    end
  elseif state.phase then
    error("thread participation is being prepared; try again shortly", 0)
  end
  local selection = author_only and author_selection(parent, self) or chosen(specs, self)
  return stage(scope, revision, state, actor, parent, selection, text, record, mail.new_message_id(), nil, activate, admit)
end

-- These operations are available only on the source that owns this managed head.
local function reply_context(from, target)
  local self = peer.cluster_nodes()
  if target.source ~= self or target.operator_id ~= from.id then return end
  local parent = parent_or_refuse(from, target.message_id)
  local scope = M.scope_for(from, parent)
  local authority, root = split(scope)
  if authority ~= self or target.thread_id ~= root or not held(from, root)
      or (parent.thread_view or (parent.references or {})[1] or parent.id) ~= root then return end
  return self, scope, parent
end

local function audience(scope, revision, self, recipients, unresolved)
  local pins = {}
  for _, recipient in ipairs(recipients) do
    local pin = peer.wire_address(recipient.address, self)
    -- A new remote session is addressed by its exact instance before its
    -- peer has issued a delivery receipt with the mailbox identifier.
    local exact = pin.kind == "session" and unresolved and unresolved[
      table.concat({pin.node, pin.session, pin.instance_id or "", recipient.role}, "\0")]
    if not pin.id and not exact then error("managed reply requires exact recipients", 0) end
    pins[#pins + 1] = remuda.json.array({
      pin.node, pin.kind, pin.session, pin.instance_id or "", pin.id or "", recipient.role,
    })
  end
  table.sort(pins, function(left, right)
    return table.concat(left, "\0") < table.concat(right, "\0")
  end)
  return remuda.json.encode(remuda.json.array({scope, revision, remuda.json.array(pins)}))
end

local function unresolved_recipients(specs, self)
  local pins = {}
  for _, spec in ipairs(specs) do
    pins[table.concat({spec.node or self, spec.session, spec.instance_id, spec.role}, "\0")] = true
  end
  return pins
end

local function live_audience(scope, self, from, specs, policy, unresolved)
  local revision, state = head(scope)
  if not state or state.replica or state.phase or state.aborted then return end
  local actor = peer.wire_address(from, self)
  if policy.invite_all and not model.owner(state, actor) then return end
  local selection = chosen(specs, self)
  local recipients, updated = project(state, actor, selection, nil, self, policy.admit, policy.invite_all)
  if policy.invite_all and not updated then return end
  return audience(scope, revision, self, recipients, unresolved), state, revision, actor, selection
end

local function recorded_reply(from, target, action, key, self, scope, metadata, unresolved)
  local mailbox = mail.mailbox_key(from.id)
  local prior = read(store.operator_request(db, mailbox, key))
  if not prior or prior.metadata ~= metadata or prior.body ~= action.text then return end
  local row = read(mail.operator_message(from.id, prior.message_id))
  if not row or remuda.json.decode(row.delivery).role ~= "sent" then return end
  local sent = remuda.json.decode(row.envelope)
  if sent.from.host ~= "local" or sent.from.kind ~= "operator" or sent.from.id ~= from.id
      or sent.thread_scope ~= scope or sent.thread_view ~= target.thread_id
      or sent.in_reply_to ~= target.message_id then return end
  local _, revision = table.unpack(remuda.json.decode(action.audience))
  local recipients = {}
  for _, address in ipairs(sent.to) do recipients[#recipients + 1] = {address=address, role="to"} end
  for _, address in ipairs(sent.cc or {}) do recipients[#recipients + 1] = {address=address, role="cc"} end
  if audience(scope, revision, self, recipients, unresolved) == action.audience then return prior.message_id end
end

local function guarded_reply(from, target, action, key, mode, specs, policy)
  -- Transitional threads keep the existing ThreadSend entry point. Only
  -- an authenticated read of this exact parent can select it before a write.
  if policy.explicit and mode == "prepare" and target.source == peer.cluster_nodes()
      and target.operator_id == from.id then
    local current = held(from, target.message_id)
    if not current or current.receipt_of
        or (current.thread_view or (current.references or {})[1] or current.id) ~= target.thread_id then
      return {group="read_only"}
    end
    local current_scope = M.scope_for(from, current)
    if split(current_scope) ~= target.source then return {group="unsupported"} end
    local _, state = head(current_scope)
    if not state or state.replica or state.phase or state.aborted then return {group="unsupported"} end
  end
  local self, scope, parent = reply_context(from, target)
  if not self then return {group="read_only"} end
  local pins = specs and group.pinned_recipients(specs)
  if pins and not policy.explicit then
    for _, pin in ipairs(pins) do
      if pin[1] ~= "to" then return {group="read_only"} end
    end
  end
  local unresolved = policy.admit and unresolved_recipients(specs, self)
  if mode == "prepare" then
    local current = live_audience(scope, self, from, specs, policy, unresolved)
    return current and {group="ready", audience=current} or {group="read_only"}
  end
  if type(key) ~= "string" or not key:match("^[A-Za-z0-9_-]+$") or #key > 128
      or key:match("^butler_mcp_") then return {group="read_only"} end
  local text = group.text_body(action.text)
  local fields = {"f8_group_reply_v1", self, from.id, scope, parent.id, action.audience}
  if specs then
    fields[1] = policy.ledger or "f8_group_selected_reply_v1"
    fields[7] = pins
  end
  local metadata = remuda.json.encode(remuda.json.array(fields))
  local function confirm()
    return recorded_reply(from, target, action, key, self, scope, metadata, unresolved)
  end
  if mode == "confirm" then
    local id = confirm()
    return id and {group="confirmed", message_id=id} or {group="unconfirmed"}
  end
  if mode ~= "submit" then return {group="read_only"} end
  local mailbox = mail.mailbox_key(from.id)
  local function prior_request()
    local schema = read(db:query("SELECT 1 FROM sqlite_master WHERE type='table' AND name='operator_requests'"))
    return #schema > 0 and read(store.operator_request(db, mailbox, key))
  end
  if prior_request() then
    local id = confirm()
    return id and {group="confirmed", message_id=id} or {group="unconfirmed"}
  end
  local current, state, revision, actor, selection = live_audience(scope, self, from, specs, policy, unresolved)
  if not current then return {group=policy.admit and "stale" or "read_only"} end
  local stale = false
  local function verify(writer_node, recipients)
    -- Inside BEGIN IMMEDIATE, before staging files or writing message rows.
    if prior_request() then error("group reply must be reconciled", 0) end
    local origin, current_scope = reply_context(from, target)
    if origin ~= self or current_scope ~= scope or writer_node ~= self
        or action.audience ~= audience(scope, revision, self, recipients, unresolved)
        or action.audience ~= live_audience(scope, self, from, specs, policy, unresolved) then
      stale = true
      error("the approved group audience has changed", 0)
    end
    read(store.prepare_operator_requests(db))
  end
  local ok, sent = pcall(stage, scope, revision, state, actor, parent, selection, text,
    {id=key, metadata=metadata}, mail.new_message_id(), nil, policy.admit, policy.invite_all, verify)
  if ok then return {group="confirmed", message_id=sent.message_id} end
  if stale then return {group="stale"} end
  return {group="unconfirmed"}
end

local selected_modes = {
  prepare_selected="prepare", submit_selected="submit", confirm_selected="confirm",
}

local reply_policies = {
  admit={admit=true, invite_all=true, ledger="f8_group_admit_v1", response="admission"},
  explicit_recipients={admit=true, explicit=true, ledger="explicit_thread_send_v1", response="explicit_group"},
}
local default_reply = {}

function M.guarded_reply(from, target, action, key)
  local selected = selected_modes[action.mode]
  local mode = selected or action.mode
  local specs = selected and {action.recipient} or nil
  local policy = reply_policies[action.mode] or default_reply
  if policy ~= default_reply then
    specs = policy.invite_all and {action.recipient} or action.recipients
    action, mode = action.intent, action.intent.mode
  elseif action.mode == "selected_subset" then
    selected = true
    specs, action = action.recipients, action.intent
    mode = action.mode
    if #specs < 2 then return {selected_group="read_only"} end
  end
  local ok, result = pcall(guarded_reply, from, target, action, key, mode, specs, policy)
  if not ok then result = {group=mode == "prepare" and "read_only" or "unconfirmed"} end
  local response = policy.response or (selected and "selected_group")
  if response then
    result[response], result.group = result.group, nil
  end
  return result
end

function M.remove(from, request)
  local parent = parent_or_refuse(from, request.message_id)
  local self = peer.cluster_nodes()
  local scope, root = root_of(from, parent, self, true)
  local direct = direct_correspondent(root, from)
  if not root or (not direct and (root.from.host ~= "local" or root.from.id ~= from.id)) then
    error("this thread has no manageable root at this mailbox", 0)
  end
  local revision, state = head(scope)
  if direct and not state then error("this direct thread has no managed participants", 0) end
  if revision ~= request.revision then error("thread participants changed; open the list again", 0) end
  local actor = peer.wire_address(from, self)
  local next_state = model.remove(state or seed(root, self), actor, {
    node=request.recipient.node or self, kind="session", session=request.recipient.session,
    instance_id=request.recipient.instance_id})
  if next_state then
    if not state or state.phase == "blocked" then
      if state and request.request_id and state.request_id == request.request_id then
        error("thread participant change requires supported peers", 0)
      end
      local initial, nodes = seed(root, self)
      if #nodes > 0 then
        initial.request_id = request.request_id
        begin_migration(scope, revision, initial, nodes, "probing")
        error("thread participation is being prepared; try again shortly", 0)
      end
    end
    if state and state.phase and state.phase ~= "blocked" then
      error("thread participation is being prepared; try again shortly", 0)
    end
    read(store.update_managed_thread(db, change(scope, revision, next_state)))
    revision = revision + 1
  end
  return roster(next_state or state or seed(root, self), revision, actor, cache_delivery_receipts())
end

-- Only an existing local authoritative group can record a guarded removal.
-- A roster answers who is present now. This record answers which intent committed.
local function guarded_remove(from, target, action, key)
  local function authorized_head()
    local self, scope = reply_context(from, target)
    if not self then return end
    local revision, state = head(scope)
    local actor = peer.wire_address(from, self)
    if not state or state.replica or state.phase or state.aborted or not model.owner(state, actor) then return end
    return self, scope, revision, state, actor
  end
  local self, scope = authorized_head()
  if not self or type(key) ~= "string" or not key:match("^[A-Za-z0-9_-]+$")
      or #key > 128 or key:match("^butler_mcp_") then return {removal="read_only"} end
  local requested = action.intent
  local member = requested.recipient
  local address = {node=member.node or self, kind="session", session=member.session, instance_id=member.instance_id}
  local intent = remuda.json.encode(remuda.json.array({
    "remove_v1", target.message_id, requested.revision, requested.pending,
    address.node, address.session, address.instance_id,
  }))
  local function recorded()
    local row = read(store.managed_thread_removal(db, from.id, key))
    if not row then return end
    if row.scope == scope and row.intent == intent then return {removal="committed", revision=row.revision} end
    return {removal="unconfirmed"}
  end
  if action.mode == "confirm" then return recorded() or {removal="unconfirmed"} end
  if action.mode ~= "submit" then return {removal="read_only"} end
  local prior = recorded()
  if prior then return prior end

  local refused, committed
  local function verify()
    local origin, current_scope, revision, state, actor = authorized_head()
    if origin ~= self or current_scope ~= scope then
      refused = "read_only"
    elseif revision ~= requested.revision then
      refused = "stale"
    else
      local projected = roster(state, revision, actor, cache_delivery_receipts())
      for _, candidate in ipairs(projected.members) do
        if candidate.node == address.node and candidate.session == address.session
            and candidate.instance_id == address.instance_id
            and (candidate.pending == true) == requested.pending then
          local updated = model.remove(state, actor, address)
          if updated then
            committed = revision + 1
            return change(scope, revision, updated)
          end
        end
      end
      refused = "stale"
    end
    error("reviewed membership is no longer current", 0)
  end
  if store.commit_managed_thread_removal(db, from.id, key, intent, verify) then
    return {removal="committed", revision=committed}
  end
  return recorded() or {removal=refused or "unconfirmed"}
end

function M.guarded_remove(from, target, action, key)
  local ok, result = pcall(guarded_remove, from, target, action, key)
  return ok and result or {removal="unconfirmed"}
end

local function visible_to(parent, actor, self)
  local function match(address)
    local pin = peer.wire_address(address, self)
    return pin.node == actor.node and pin.session == actor.session and pin.instance_id == actor.instance_id and
      pin.kind == actor.kind and (pin.id == nil or pin.id == actor.id)
  end
  if match(parent.from) then return true end
  for _, set in ipairs({parent.to, parent.cc}) do
    for _, recipient in ipairs(set) do if match(recipient) then return true end end
  end
  return false
end

-- Conversation admission uses the authority's head and the sender's exact
-- delivery receipts. The peer adapter checks and reconciles command replays.
local function peer_reply_membership(scope, actor)
  local revision, state = head(scope)
  if not state or state.replica or state.phase == "blocked" then return end
  if state.phase then error("thread participation is being prepared; retry", 0) end
  local receipts = cache_delivery_receipts()
  if not model.may_reply(state, actor, accepted(receipts)) then
    for _, member in ipairs(state.members) do
      local address = member.address
      if member.pending and address.node == actor.node and address.session == actor.session and
          address.instance_id == actor.instance_id and not receipts(member.pending, address) then
        error("thread admission delivery is not yet confirmed; retry", 0)
      end
    end
    return
  end
  return revision, state, receipts
end

local function peer_reply_parent(scope, root, parent_id, actor, self, allow_root_fallback)
  if not config.identity.is_ulid(parent_id) then return end
  local row = read(store.logical_message(db, parent_id))
  -- A v3 private reply between peers may be absent from the authority.
  -- The current recipient can still reply to the witnessed root without
  -- sharing that older private message with this node.
  if not row and allow_root_fallback then row = read(store.logical_message(db, root)) end
  local parent = row and remuda.json.decode(row.envelope)
  if not parent or parent.mail_version ~= 3 or
      (parent.thread_scope ~= scope and not
        (((parent.references or {})[1] or parent.id) == root and not parent.thread_scope)) or
      not visible_to(parent, actor, self) then return end
  return parent
end

local function receive_reply(wire, source, self, root)
  local actor = wire.from
  if not peer.address_valid(actor) or not actor.id or actor.node ~= source then return "rejected" end
  local author_only = wire.operation == "reply_author"
  if author_only and wire.selected ~= nil then return "rejected" end
  local text = group.text_body(wire.text)
  local metadata = remuda.json.encode(remuda.json.array({wire.scope, wire.parent,
    actor.node, actor.kind, actor.session, actor.instance_id or "", actor.id, wire.selected or "",
    author_only and wire.operation or nil}))
  local prior = read(store.thread_command_receipt(db, source, wire.id))
  if prior then
    if prior.metadata == metadata and prior.body == text then return "accepted" end
    return "rejected"
  end
  local revision, state, receipts = peer_reply_membership(wire.scope, actor)
  if not state then return "rejected" end
  local parent = peer_reply_parent(wire.scope, root, wire.parent, actor, self,
    not author_only and wire.selected == nil)
  if not parent then return "rejected" end
  local selection
  if author_only then
    selection = author_selection(parent, self)
  elseif wire.selected then
    local ok
    ok, selection = pcall(chosen, wire.selected, self)
    if not ok then return "rejected" end
  end
  if selection and not pcall(model.plan, normalized_state(state, receipts), actor, selection,
      wire.id, self, accepted(receipts), not author_only) then return "rejected" end
  stage(wire.scope, revision, state, actor, parent, selection, text, nil, wire.id,
    {source=source, metadata=metadata}, not author_only)
  return "accepted"
end

function M.receive(wire, source)
  local caller = config.principal.core_caller()
  if type(caller) ~= "table" or caller.kind ~= "peer_inbox" then
    error("managed thread commands require an authorized peer", 0)
  end
  local self = peer.cluster_nodes()
  local status = "rejected"
  if wire.target_node ~= self then error("managed thread command belongs to another node", 0) end
  local origin, root = split(wire.scope)
  if wire.operation == "probe" and origin == source and root == wire.root then
    if M.replica(wire.scope, origin, root) == root then status = "accepted" end
  elseif (wire.operation == "bind" or wire.operation == "unbind") and origin == source and root == wire.root
      and type(wire.generation) == "number" and wire.generation > 0 and wire.generation % 1 == 0 then
    local revision, prior = head(wire.scope)
    local view = M.replica(wire.scope, origin, root)
    if view == root then
      local aborting = wire.operation == "unbind"
      local generation = prior and prior.generation or 0
      if wire.generation > generation or (wire.generation == generation and aborting and not prior.aborted) then
        local state = {replica=true, view=view, generation=wire.generation, aborted=aborting or nil}
        read(store.update_managed_thread(db, change(wire.scope, revision, state)))
        status = "accepted"
      elseif aborting or (wire.generation == generation and not prior.aborted) then status = "accepted" end
    end
  elseif (wire.operation == "reply" or wire.operation == "reply_author") and origin == self then
    status = receive_reply(wire, source, self, root)
  end
  return {message_id=wire.id, status=status}
end

remuda._butler_managed_threads = M
