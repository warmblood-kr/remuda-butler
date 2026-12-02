-- The optional local operator mailbox lives beside agent mailboxes, with its
-- own durable ID and caller admission. It has no terminal or roster row.
local config = assert(remuda._butler_operator_mail_config)
local M = {}
local PAGE_SIZE = 10

function M.enabled()
  return config.id ~= nil
end

local function owner()
  if config.principal.resolve(config.principal.core_caller()).tag ~= "operator" then
    error("the operator inbox requires a local operator caller", 0)
  end
  if not M.enabled() then error("the local operator inbox is not configured", 0) end
  if not config.simple then error("the local operator inbox requires SQLite", 0) end
  if not config.identity.is_ulid(config.id) or not config.id:match("^[0-7]")
      or config.bus.identity_ids[config.id] then
    error("configure a distinct canonical ULID for REMUDA_BUTLER_OPERATOR_MAILBOX_ID", 0)
  end
  return {host = "local", id = config.id, alias = "operator", session = "operator", kind = "operator"}
end

local function message_id(value)
  if not config.identity.is_ulid(value) then error("expected a Butler message ID", 0) end
  return value
end

local function selected_member(request)
  if type(request.session) ~= "string" or request.session == ""
      or type(request.instance_id) ~= "string" or request.instance_id == "" then
    error("select a session with its instance ID", 0)
  end
  -- Resolve the requested target from the current roster after authenticating the caller.
  local principal = config.principal.resolve({
    kind = "session", session = request.session, instance_id = request.instance_id,
  })
  local agent = principal.tag == "member" and config.bus.agents[principal.alias]
  if not agent or not config.principal.enforcing(agent) or not config.principal.live(agent) then
    error("the selected session is not the current registered Butler instance", 0)
  end
  return config.identity.mail_address(principal.alias)
end

local function body(value)
  if type(value) ~= "string" or #value == 0 then error("message body must not be empty", 0) end
  if #value > 65536 then error("message body exceeds the 64 KiB limit", 0) end
  return value
end

local function send(from, to, text, subject)
  if subject ~= nil and (type(subject) ~= "string" or subject == "" or #subject > 512
      or subject:find("%c")) then error("invalid message subject", 0) end
  local message = config.deliver({kind = "mail", from = from, to = to, text = body(text), subject = subject})
  config.take_notice(message, to.alias)
  return message
end

local function projection(row)
  local message = remuda.json.decode(row.envelope)
  return {message_id = row.message_id, thread_id = (message.references or {})[1] or row.message_id,
    in_reply_to = message.in_reply_to, receipt_of = message.receipt_of, from = message.from,
    to = message.to[1], subject = message.subject, created_at = message.created_at,
    text = row.body, is_read = row.is_read == 1}
end

local function find(owner_id, id)
  local row, err = config.mail.operator_message(owner_id, message_id(id))
  if err then error("cannot read the operator inbox: " .. tostring(err), 0) end
  if not row then error("message was not delivered to this operator inbox", 0) end
  return row
end

local function open(owner_id, id)
  local message = projection(find(owner_id, id))
  if not message.is_read then
    local ok, err = config.mail.operator_read(owner_id, id)
    if not ok then error("cannot mark the operator message read: " .. tostring(err), 0) end
    message.is_read = true
  end
  return message
end

local function reply(from, parent, text)
  if parent.from.id == from.id or parent.receipt_of then
    error("reply needs an incoming message from a session", 0)
  end
  local message, err, recipient = config.mail.reply(from, parent.message_id, body(text), false, config.deliver)
  if not message then error(err, 0) end
  config.take_notice(message, recipient.alias)
  return message.id
end

function M.run(request)
  local from = owner()
  if type(request) ~= "table" then error("expected an operator mail request", 0) end
  if request.kind == "list" then
    local agent = selected_member(request)
    local after = math.tointeger(request.after_seq or 0)
    if not after or after < 0 then error("invalid message cursor", 0) end
    local rows, err = config.mail.operator_page(from.id, agent.id, after, PAGE_SIZE + 1)
    if not rows then error("cannot list the operator inbox: " .. tostring(err), 0) end
    local messages = {}
    for i = 1, math.min(#rows, PAGE_SIZE) do messages[#messages + 1] = projection(rows[i]) end
    return {messages = remuda.json.array(messages), next_after_seq = #rows > PAGE_SIZE and rows[PAGE_SIZE].seq or nil}
  elseif request.kind == "open" then
    return open(from.id, request.message_id)
  elseif request.kind == "send" then
    return {message_id = send(from, selected_member(request), request.text, request.subject).id}
  elseif request.kind == "reply" then
    local agent = selected_member(request)
    local parent = projection(find(from.id, request.message_id))
    if parent.from.host ~= "local" or parent.from.id ~= agent.id then
      error("the selected session did not send this message", 0)
    end
    return {message_id = reply(from, parent, request.text)}
  end
  error("unknown operator mail request", 0)
end

function M.cli_send(member, text)
  local from = owner()
  local _, agent = config.identity.mail_id(member, false)
  if not config.principal.enforcing(agent) or not config.principal.live(agent) then
    error("the recipient is not the current registered Butler instance", 0)
  end
  local message = send(from, config.identity.mail_address(agent.alias), text)
  return "queued " .. message.id .. " for " .. agent.alias
end

function M.cli_inbox(id)
  local from = owner()
  if not id then return config.mail.inbox(from.id, {}) end
  local item = open(from.id, id)
  local header = "[" .. item.message_id .. " from " .. item.from.host .. "/" .. item.from.session
    .. " · " .. item.created_at .. "] " .. item.subject
  if item.in_reply_to then
    header = header .. "\n  in reply to " .. item.in_reply_to .. " (thread " .. item.thread_id .. ")"
  end
  return header .. "\n" .. item.text
end

function M.cli_reply(id, text)
  local from = owner()
  if not config.identity.is_ulid(id) then return nil end
  local row, err = config.mail.operator_message(from.id, id)
  if err then error("cannot read the operator inbox: " .. tostring(err), 0) end
  if row then return "queued " .. reply(from, projection(row), text) end
end

remuda._butler_operator_mail = M.run
remuda._butler_operator_inbox = M
