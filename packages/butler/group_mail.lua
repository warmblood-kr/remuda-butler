-- Local group conversations share one immutable message and one delivery
-- record per mailbox. Peer envelopes stay on their versioned path.
local config = assert(remuda._butler_group_mail_config)
local operator = assert(config.operator)
local core_caller = assert(config.principal.core_caller)
local M = {supports_reply_many=true}

local function identifier(value)
  if not config.identity.is_ulid(value) then error("expected a Butler message ID", 0) end
  return value
end

local function text_body(text)
  if type(text) ~= "string" or text == "" then error("message body must not be empty", 0) end
  if #text > 65536 then error("message body exceeds the 64 KiB limit", 0) end
  return text
end

local function subject_text(subject)
  if type(subject) ~= "string" or subject == "" or #subject > 512 or subject:find("%c") then
    error("invalid message subject", 0)
  end
  return subject
end

local function thread_subject(prefix, subject)
  if #subject + #prefix <= 512 and subject:sub(1, #prefix) ~= prefix then return prefix .. subject end
  return subject
end

local function held_message(sender, id)
  local row, err = config.mail.operator_message(sender.id, identifier(id))
  if err then error("cannot read this conversation: " .. tostring(err), 0) end
  if not row then error("message was not delivered to this mailbox", 0) end
  return remuda.json.decode(row.envelope), row.body
end

function M.is_root(message, id)
  return message and message.mail_version == 3 and message.id == id and not message.receipt_of
    and not message.in_reply_to and #(message.references or {}) == 0
end

local function valid_request_id(key)
  return type(key) == "string" and #key <= 128 and key:match("^[A-Za-z0-9_-]+$")
end

local function request_record(sender, key, fields, text)
  if key == nil then return end
  if not valid_request_id(key) then error("invalid operator mail request ID", 0) end
  local metadata = remuda.json.encode(remuda.json.array(fields))
  local prior, err = config.mail.operator_request(sender.id, key)
  if err then error("cannot read group mail request: " .. tostring(err), 0) end
  if not prior then return {id=key, metadata=metadata} end
  if prior.metadata ~= metadata or prior.body ~= text then
    error("operator mail request ID already has different content", 0)
  end
  return nil, prior.message_id
end

local function pinned_recipients(specs)
  if type(specs) ~= "table" or #specs == 0 or #specs > 64 then
    error("select 1 to 64 local recipients", 0)
  end
  local pins = remuda.json.array({})
  for _, spec in ipairs(specs) do
    if type(spec) ~= "table" or type(spec.session) ~= "string" or spec.session == ""
        or type(spec.instance_id) ~= "string" or spec.instance_id == ""
        or (spec.node ~= nil and type(spec.node) ~= "string")
        or (spec.role ~= "to" and spec.role ~= "cc") then error("select exact local To or CC recipients", 0) end
    pins[#pins + 1] = remuda.json.array({spec.role, spec.session, spec.instance_id, spec.node})
  end
  return pins
end

local function add(recipient, role, sender, all, seen)
  if recipient.host == "local" and recipient.id == sender.id then return end
  local key = recipient.host == "local" and recipient.id
    or recipient.host .. "\0" .. recipient.session .. "\0" .. (recipient.instance_id or "")
  local present = seen[key]
  if present then
    if role == "to" then present.role = "to" end
    return
  end
  local entry = {address=recipient, role=role}
  all[#all + 1], seen[key] = entry, entry
end

local function resolve_prior(address)
  if address.host:match("^cluster:") then return address end
  if address.kind == "operator" then
    local owner = operator.configured_owner()
    if owner.id ~= address.id then error("the original operator inbox is unavailable", 0) end
    return owner
  end
  local exact = operator.selected_member(address)
  if address.id ~= "" and exact.id ~= address.id then error("the original recipient instance is unavailable", 0) end
  return exact
end

local function stage(sender, recipients, text, fields, record, kind)
  if #recipients == 0 then error("no other recipients are available", 0) end
  remuda._butler_group_peer.prepare(sender, recipients, text, fields, kind)
  local result, err = config.mail.queue_logical(sender, recipients, text, fields, record)
  if not result then error("cannot save group mail: " .. tostring(err), 0) end
  for _, recipient in ipairs(recipients) do
    if recipient.deliver ~= false and recipient.address.kind ~= "operator" then pcall(config.notify, result, recipient.address) end
  end
  return {message_id=result.id}
end

local function reply_references(original)
  local references = remuda.json.array({})
  for _, parent in ipairs(original.references or {}) do references[#references + 1] = parent end
  references[#references + 1] = original.id
  return references
end

local function stage_reply(sender, original, recipients, text, record)
  -- Version 3 authenticates a group reply against its parent. Its recipient
  -- list can be the full audience or a single participant.
  return stage(sender, recipients, text, {subject=thread_subject("Re: ", original.subject),
    in_reply_to=original.id, references=reply_references(original)}, record, "reply_all")
end

local function reply_author(sender, original, text)
  local managed = remuda._butler_managed_threads
  local sent = managed and managed.send(sender, {kind="reply_author", text=text}, original)
  if not sent then
    local recipients = {}
    add(resolve_prior(original.from), "to", sender, recipients, {})
    sent = stage_reply(sender, original, recipients, text_body(text))
  end
  return sent
end

local function prior_recipients(original, sender)
  local recipients, seen, includes_sender = {}, {}, false
  local function include(address, role)
    local resolved = resolve_prior(address)
    if resolved.host == "local" and resolved.id == sender.id then includes_sender = true end
    add(resolved, role, sender, recipients, seen)
  end
  include(original.from, "to")
  for _, recipient in ipairs(original.to) do include(recipient, "to") end
  for _, recipient in ipairs(original.cc) do include(recipient, "cc") end
  return recipients, includes_sender
end

local function reply_all(sender, request, original)
  original = original or held_message(sender, request.message_id)
  if original.mail_version ~= 3 then error("reply-all needs a group message", 0) end
  local managed = remuda._butler_managed_threads
  if managed then
    local sent = managed.send(sender, request, original)
    if sent then return sent end
  end
  local text = text_body(request.text)
  local record, existing = request_record(sender, request.request_id, {3, "reply_all", original.id}, text)
  if existing then return {message_id=existing} end
  return stage_reply(sender, original, prior_recipients(original, sender), text, record)
end

function M.reply(sender, original, text, author_only)
  if sender.kind ~= "operator" then
    operator.pin_local_reply_sender(sender)
    if not sender.instance_id then error("group replies require the registered session's exact instance", 0) end
  end
  local sent
  if author_only then
    sent = reply_author(sender, original, text)
  else
    sent = reply_all(sender, {kind="reply_all", message_id=original.id, text=text}, original)
  end
  return {id=sent.message_id, group_reply=true}
end

local function selected_participant(original, spec)
  local target = remuda._butler_group_peer.target(spec)
  local function matches(address)
    return address.kind ~= "operator" and address.host == target.host
      and address.session == target.session and address.instance_id == target.instance_id
      and (target.id == "" or address.id == "" or address.id == target.id)
  end
  local participant = matches(original.from) and original.from or nil
  for _, addresses in ipairs({original.to, original.cc}) do
    if participant then break end
    for _, address in ipairs(addresses) do
      if matches(address) then
        participant = address
        break
      end
    end
  end
  if not participant then error("the selected session is not a participant in this group message", 0) end
  return resolve_prior(participant)
end

function M.reply_to(sender, request, original)
  local managed = remuda._butler_managed_threads
  if managed then
    local sent = managed.send(sender, request, original, {{role="to", session=request.session,
      instance_id=request.instance_id, node=request.node}})
    if sent then return sent end
  end
  local text = text_body(request.text)
  local record, existing = request_record(sender, request.request_id,
    {3, "reply", original.id, request.session, request.instance_id, request.node}, text)
  if existing then return {message_id=existing} end
  return stage_reply(sender, original, {{address=selected_participant(original, request), role="to"}}, text, record)
end

local function reply_many(sender, request)
  local original = held_message(sender, request.message_id)
  if original.mail_version ~= 3 then error("reply-many needs a group message", 0) end
  local pins = pinned_recipients(request.recipients)
  for _, spec in ipairs(request.recipients) do
    if spec.role ~= "to" then error("selected replies require To recipients", 0) end
  end
  local managed = remuda._butler_managed_threads
  if managed then
    local sent = managed.send(sender, request, original, request.recipients)
    if sent then return sent end
  end
  local text = text_body(request.text)
  local record, existing = request_record(sender, request.request_id, {3, "reply_many", original.id, pins}, text)
  if existing then return {message_id=existing} end
  local recipients, seen = {}, {}
  for _, spec in ipairs(request.recipients) do
    local address = selected_participant(original, spec)
    local count = #recipients
    add(address, "to", sender, recipients, seen)
    if #recipients == count then error("duplicate group reply recipient", 0) end
  end
  return stage_reply(sender, original, recipients, text, record)
end

local function composition(sender, request)
  local text, subject, forward_of
  if request.kind == "forward" then
    local original, body = held_message(sender, request.message_id)
    local note = request.text or ""
    if type(note) ~= "string" then error("invalid forwarding note", 0) end
    text = text_body(note ~= "" and note .. "\n\n" .. body or body)
    subject, forward_of = thread_subject("Fwd: ", original.subject), original.id
  else
    text = text_body(request.text)
    subject = subject_text(request.subject or "Message from " .. sender.alias)
  end
  return text, subject, forward_of, pinned_recipients(request.recipients)
end

local function matching_composition_recipients(sent, specs, origin)
  -- Compare the actual envelope against the ordered, role-deduplicated intent
  -- without looking up current sessions. They can exit after a valid commit.
  local addresses, ordered = {}, {}
  local function key(node, session, instance)
    return (node or origin) .. "\0" .. session .. "\0" .. instance
  end
  for _, spec in ipairs(specs) do
    local id = key(spec.node, spec.session, spec.instance_id)
    if not addresses[id] then ordered[#ordered + 1] = id end
    if addresses[id] ~= "to" then addresses[id] = spec.role end
  end
  local expected = {to={}, cc={}}
  for _, id in ipairs(ordered) do
    local role = addresses[id]
    expected[role][#expected[role] + 1] = id
  end
  for _, role in ipairs({"to", "cc"}) do
    local actual = sent[role] or {}
    if #actual ~= #expected[role] then return false end
    for at, recipient in ipairs(actual) do
      local node = recipient.host:match("^cluster:(.+)$")
      if (not node and recipient.host ~= "local")
          or key(node, recipient.session, recipient.instance_id) ~= expected[role][at] then
        return false
      end
    end
  end
  return true
end

local function confirmed_composition(sender, request, origin, metadata, text, subject, original)
  local simple = config.simple
  local mailbox = config.mail.mailbox_key(sender.id)
  -- The writer's lookup lazily creates this table. A missing ledger is
  -- inconclusive and a confirmation must never create it.
  local prior = simple.store.operator_request(simple.db, mailbox, request.request_id)
  if not prior then return end
  if prior.metadata ~= metadata or prior.body ~= text then return end
  local row = config.mail.operator_message(sender.id, prior.message_id)
  if not row or remuda.json.decode(row.delivery).role ~= "sent" then return end
  local sent = remuda.json.decode(row.envelope)
  if M.is_root(sent, prior.message_id) and sent.from.id == sender.id and sent.from.host == "local"
      and sent.from.kind == "operator" and sent.forward_of == original and sent.subject == subject
      and not (sent.in_reply_to or sent.thread_scope or sent.thread_view or sent.receipt_of)
      and #(sent.references or {}) == 0 and matching_composition_recipients(sent, request.recipients, origin) then
    return sent.id
  end
end

local function confirmed_forward(sender, request, origin)
  if request.kind ~= "forward" or not valid_request_id(request.request_id)
      or request.request_id:match("^butler_mcp_") then return end
  local text, subject, original, pins = composition(sender, request)
  local metadata = remuda.json.encode(remuda.json.array({3, "forward", subject, original, pins}))
  return confirmed_composition(sender, request, origin, metadata, text, subject, original)
end

function M.confirm_forward(sender, request, origin)
  local ok, id = pcall(confirmed_forward, sender, request, origin)
  return ok and id or nil
end

local function send_composition(sender, request, text, fields, record)
  local recipients, seen = {}, {}
  for _, spec in ipairs(request.recipients) do
    add(remuda._butler_group_peer.target(spec), spec.role, sender, recipients, seen)
  end
  return stage(sender, recipients, text, fields, record, request.kind)
end

local function compose(sender, request)
  local text, subject, forward_of, pins = composition(sender, request)
  local record, existing = request_record(sender, request.request_id, {3, request.kind, subject, forward_of or "", pins}, text)
  if existing then return {message_id=existing} end
  return send_composition(sender, request, text, {subject=subject, forward_of=forward_of}, record)
end

local function composition_delivery(id)
  local pending
  local ok, states = pcall(remuda._butler_group_peer.delivery_states, id)
  if ok then
    for _, recipients in pairs(states) do
      if not next(recipients) then pending = "queued"; break end
    end
  end
  return {message_id=id, delivery=pending}
end

local function forward_result(id)
  local result = composition_delivery(id)
  result.forward = "committed"
  return result
end

function M.scoped_forward(sender, target, action, key)
  if action.mode == "prepare" then
    if pcall(held_message, sender, target.message_id) then
      return {forward="ready", operator_id=sender.id}
    end
    return {forward="read_only"}
  end
  if action.intent.operator_id ~= sender.id or not valid_request_id(key) or key:match("^butler_mcp_") then
    return {forward="read_only"}
  end
  local request = {kind="forward", message_id=target.message_id, recipients=action.intent.recipients,
    text=action.intent.text, request_id=key}
  if action.mode == "confirm" then
    local id = M.confirm_forward(sender, request, target.source)
    return id and forward_result(id) or {forward="unconfirmed"}
  end
  if action.mode ~= "submit" then return {forward="read_only"} end
  return forward_result(compose(sender, request).message_id)
end

local function current_topic(sender, topic)
  if not topic then return true end
  local managed = remuda._butler_managed_threads
  if not managed then return false end
  local looked_up, roster = pcall(managed.roster, sender, topic.parent_id)
  return looked_up and roster.can_manage and roster.revision == topic.revision
    and #roster.active_recipients > 0
    and remuda.json.encode(pinned_recipients(roster.active_recipients))
      == remuda.json.encode(pinned_recipients(topic.active))
end

local function compose_result(id)
  if not id then return {compose="unconfirmed"} end
  local result = composition_delivery(id)
  result.compose = "committed"
  return result
end

local function scoped_compose(sender, target, action, key)
  if action.mode == "prepare" then
    if not current_topic(sender, target.topic) then return {compose="stale"} end
    return {compose="ready", operator_id=sender.id}
  end
  local intent = action.intent
  if intent.operator_id ~= sender.id or not valid_request_id(key) or key:match("^butler_mcp_") then
    return {compose="read_only"}
  end
  local request = {kind="send_many", subject=intent.subject, text=intent.text,
    recipients=intent.recipients, request_id=key}
  local text, subject, _, pins = composition(sender, request)
  local metadata = remuda.json.encode(remuda.json.array({3, "scoped_compose", target.source, sender.id,
    target.topic and target.topic.parent_id or "", target.topic and target.topic.revision or 0,
    target.topic and pinned_recipients(target.topic.active) or "", subject, pins}))
  local function confirmed()
    return confirmed_composition(sender, request, target.source, metadata, text, subject)
  end
  if action.mode == "confirm" then return compose_result(confirmed()) end
  if action.mode ~= "submit" then return {compose="read_only"} end
  if not current_topic(sender, target.topic) then return {compose="stale"} end

  local simple = config.simple
  local mailbox = config.mail.mailbox_key(sender.id)
  local function prior()
    local rows, err = simple.db:query("SELECT 1 FROM sqlite_master WHERE type='table' AND name='operator_requests'")
    if not rows then return nil, err end
    if #rows > 0 then return simple.store.operator_request(simple.db, mailbox, key) end
  end
  local row, err = prior()
  if row then return compose_result(confirmed()) end
  if err then error(tostring(err), 0) end
  local stale = false
  local function verify()
    -- Run with the same SQLite writer transaction used by the shared composer.
    if operator.configured_owner().id ~= sender.id or not current_topic(sender, target.topic) then
      stale = true
      error("the approved topic roster or operator changed", 0)
    end
    local existing, problem = prior()
    if existing or problem then error("compose request must be reconciled", 0) end
    local prepared, preparation_error = simple.store.prepare_operator_requests(simple.db)
    if not prepared then error(tostring(preparation_error), 0) end
  end
  local ok, sent = pcall(send_composition, sender, request, text,
    {subject=subject, verify_delivery=verify}, {id=key, metadata=metadata})
  if ok then return compose_result(sent.message_id) end
  return {compose=stale and "stale" or "unconfirmed"}
end

function M.scoped_compose(sender, target, action, key)
  local ok, result = pcall(scoped_compose, sender, target, action, key)
  return ok and result or {compose=action.mode == "prepare" and "read_only" or "unconfirmed"}
end

function M.run(sender, request)
  local caller = core_caller()
  if type(caller) ~= "table" or (caller.kind ~= "outside" and caller.kind ~= "paired_inbox") then
    error("group mail requires an operator inbox", 0)
  end
  local owner = operator.configured_owner()
  if sender.id ~= owner.id then error("group mail requires an operator inbox", 0) end
  local managed = remuda._butler_managed_threads
  if request.kind == "thread_roster" or request.kind == "thread_send"
      or request.kind == "thread_admit" or request.kind == "thread_remove" then
    if not managed then error("Butler managed threads are unavailable", 0) end
    if request.kind == "thread_roster" then return managed.roster(owner, request.message_id) end
    if request.kind == "thread_remove" then return managed.remove(owner, request) end
    local original = held_message(owner, request.message_id)
    if request.kind == "thread_admit" then
      pinned_recipients(request.recipients)
      for _, spec in ipairs(request.recipients) do
        if spec.role ~= "to" then error("thread admission requires To recipients", 0) end
      end
    end
    return managed.send(owner, request, original, request.recipients, true)
  end
  if request.kind == "reply_all" then return reply_all(owner, request) end
  if request.kind == "reply_many" then return reply_many(owner, request) end
  if request.kind == "send_many" or request.kind == "forward" then return compose(owner, request) end
  error("unknown operator mail request", 0)
end

function M.cli_reply_all(id, text)
  return "queued " .. reply_all(operator.member_sender(), {message_id=id, text=text}).message_id
end

function M.cli_new_topic(id, subject, text, request_id)
  local sender = operator.member_sender()
  local original = held_message(sender, id)
  if not M.is_root(original, id) then error("new-topic needs the original group message ID", 0) end
  subject, text = subject_text(subject), text_body(text)
  local record, existing = request_record(sender, request_id, {3, "new_topic", id, subject}, text)
  if existing then return "queued " .. existing end
  local recipients, includes_sender = prior_recipients(original, sender)
  if not includes_sender then error("this session is not a participant in the original group", 0) end
  local result = stage(sender, recipients, text, {subject=subject, group_root=id}, record, "send_many")
  return "queued " .. result.message_id
end

remuda._butler_group_mail = M
M.pinned_recipients, M.request_record, M.stage = pinned_recipients, request_record, stage
M.reply_references, M.thread_subject, M.text_body = reply_references, thread_subject, text_body
