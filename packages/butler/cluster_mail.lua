-- Only the authenticated, typed core transport calls the inbound hook.
local config = assert(remuda._butler_cluster_mail_config)
local mail = config.mail
local M = {}
local receipt_jobs = {}

local function identifier(value)
  return type(value) == "string" and #value == 26 and value:match("^[0-9A-HJKMNP-TV-Z]+$")
end

local function label(value)
  return type(value) == "string" and #value <= 120 and value ~= ""
    and not value:find("[%c/\\]")
end

local function peer_label(value)
  return type(value) == "string" and #value <= 256 and value ~= "" and not value:find("%c")
end

local function start(node, envelope)
  local cluster = remuda.cluster
  if not cluster or type(cluster._butler_mail_start) ~= "function" then
    error("cluster Butler mail needs an upgraded Remuda core on both nodes", 0)
  end
  return cluster._butler_mail_start(node, remuda.json.encode(envelope))
end

local function envelope(from, to, text, id, created_at, receipt_of)
  return { sender_id = from.id, sender_alias = from.alias, to = to, text = text,
    id = id, created_at = created_at, receipt_of = receipt_of }
end

local function send_legacy(reply, from, node, to, text)
  local id = mail.new_message_id()
  -- A legacy operator send had no addressable sender. Keep its receipt
  -- behavior until both nodes can verify the operator's recorded sent copy.
  if from.kind == "operator" then from = {id="", alias=from.alias} end
  local ok, job = pcall(start, node, envelope(from, to, text, id, os.date("!%Y-%m-%dT%H:%M:%SZ")))
  if not ok then return reply:resolve(1, "", tostring(job) .. "\n") end
  local function poll()
    local accepted, why = remuda.cluster._butler_mail_poll(job)
    if accepted == id then
      return reply:resolve(0, "queued " .. id .. " for " .. to .. "@" .. node
        .. " (unthreaded cluster mail)\n", "")
    end
    if accepted or why then
      return reply:resolve(1, "", "Butler cluster mail " .. id .. ": "
        .. (why or "unexpected acceptance ID") .. "\n")
    end
    remuda.after(0.1, poll)
  end
  remuda.after(0.1, poll)
end

function M.send(from, node, to, text)
  if not (label(node) or node:match("^SHA256:[A-Za-z0-9+/=_-]+$")) or not label(to) then error("use MEMBER@NODE for cluster mail", 0) end
  local reply = remuda.pending({ timeout = 20 })
  local outbox = remuda._butler_peer_outbox
  if not (identifier(from.id) and outbox and outbox.available()) then
    send_legacy(reply, from, node, to, text)
    return reply
  end
  local job, peer = start(node, {resolve=1, to=to})
  if not peer then
    send_legacy(reply, from, node, to, text)
    return reply
  end
  local function poll()
    local answer, why = remuda.cluster._butler_mail_poll(job)
    if not answer and not why then return remuda.after(0.1, poll) end
    if not answer then
      -- The probe has no body and is deliberately invalid to old Butler.
      -- Only its explicit validation refusal permits starting legacy mail.
      local problem = (why:match("^([^\n]+)") or ""):gsub("^runtime error: ", "")
      if problem == "invalid Butler cluster mail envelope" then
        return send_legacy(reply, from, peer, to, text)
      end
      return reply:resolve(1, "", "Butler could not verify the remote address: " .. why .. "\n")
    end
    local decoded, target = pcall(remuda.json.decode, answer)
    if decoded and type(target) == "table" and target.status == "unsupported" then
      return send_legacy(reply, from, peer, to, text)
    end
    if not (decoded and type(target) == "table" and target.status == "resolved"
        and identifier(target.id) and (not identifier(to) or to == target.id)
        and peer_label(target.session) and peer_label(target.instance_id)) then
      local reason = type(target) == "table" and target.status == "unknown-member" and "member is not registered on that node"
        or "peer did not return a verified member address"
      return reply:resolve(1, "", "Butler could not verify the remote address: " .. reason .. "\n")
    end
    target.host, target.kind, target.read_receipt = "cluster:" .. peer, "session", true
    local ok, id = pcall(outbox.send, from, target, text)
    if not ok then return reply:resolve(1, "", tostring(id) .. "\n") end
    return reply:resolve(0, "queued " .. id .. " for peer delivery\n", "")
  end
  remuda.after(0.1, poll)
  return reply
end

-- Inbox acceptance is already durable at the sender. An unavailable or
-- older peer only limits the evidence we can add to that acceptance.
function M.delivery_status(node, id, sender_id, recipient_id, accepted)
  local fallback = accepted .. '; current input and read status unavailable'
  local started, job = pcall(start, node,
    {delivery_status=1, id=id, sender_id=sender_id, recipient_id=recipient_id})
  if not started then return fallback end
  local response = remuda.pending({timeout=20})
  local function poll()
    local answer, why = remuda.cluster._butler_mail_poll(job)
    if not answer and not why then return remuda.after(0.1, poll) end
    local decoded, state = pcall(remuda.json.decode, answer)
    local status = decoded and type(state) == 'table' and state.id == id
      and mail.format_delivery_status(state, id) or nil
    return response:resolve(0, (status and (accepted .. '\n' .. status) or fallback) .. '\n', '')
  end
  remuda.after(0.1, poll)
  return response
end

local function received_status(source, request)
  if not identifier(request.id) or not identifier(request.sender_id)
      or not identifier(request.recipient_id) then return end
  local delivered, err = mail.peer_delivery(source, request.id)
  if err then error(err, 0) end
  if not delivered or delivered.recipient_id ~= request.recipient_id then return end
  local state = mail.inline_delivery_status(request.recipient_id, request.id, 'cluster:' .. source, request.sender_id)
  if not state then return end
  state.id = request.id
  return state
end

function M.receive(source, serialized)
  local e = remuda.json.decode(serialized)
  if type(source) ~= "string" or not source:match("^SHA256:[A-Za-z0-9+/=_-]+$") or type(e) ~= "table" then
    error("invalid Butler cluster mail envelope", 0)
  end
  if e.delivery_status == 1 then
    return remuda.json.encode(received_status(source, e) or remuda.json.object({}))
  end
  if e.resolve == 1 and label(e.to) and e.text == nil then
    return remuda.json.encode(remuda._butler_peer_outbox.resolve(e.to))
  end
  if not identifier(e.id) or not label(e.to)
      or not label(e.sender_alias) or (e.sender_id ~= "" and not identifier(e.sender_id))
      or type(e.text) ~= "string" or #e.text == 0 or #e.text > 65536
      or e.text:find("[%z\1-\8\11\12\14-\31\127]")
      or type(e.created_at) ~= "string"
      or not e.created_at:match("^%d%d%d%d%-%d%d%-%d%dT%d%d:%d%d:%d%dZ$")
      or (e.receipt_of ~= nil and (not identifier(e.receipt_of)
        or not identifier(e.to) or not identifier(e.sender_id))) then
    error("invalid Butler cluster mail envelope", 0)
  end
  local recipient
  if e.receipt_of then
    recipient = config.address_by_id(e.to)
    if recipient and remuda._butler_peer_outbox.available() then
      local row, why = mail.operator_message(recipient.id, e.receipt_of)
      if why then error("cannot verify the receipt's original mail: " .. tostring(why), 0) end
      local original = row and remuda.json.decode(row.envelope)
      if original and original.peer_thread == 2 then
        local to = original.to[1]
        if not (original.read_receipt and original.from.id == recipient.id and original.from.host == "local"
            and to and to.host == "cluster:" .. source and to.id == e.sender_id) then
          error("read receipt does not match the original peer mail", 0)
        end
      elseif recipient.kind == "operator" then
        error("read receipt has no original peer mail", 0)
      end
    elseif recipient and recipient.kind == "operator" then
      error("cannot verify an operator read receipt without the peer inbox", 0)
    end
  else
    local _, live = config.mail_id(e.to, false)
    recipient = config.address(live.alias)
  end
  if not recipient then error("unknown Butler receipt recipient", 0) end
  local from = { host = "cluster:" .. source, id = e.sender_id,
    alias = e.sender_alias, session = e.sender_alias }
  local message, why = mail.queue_cluster(from, recipient, e.text, e.receipt_of, e.id, e.created_at)
  if not message then error(why, 0) end
  config.notify(message, recipient, e.receipt_of and "read_receipt" or nil)
  return message.id
end

function M.receipt(sender, reader, intent, id, text)
  local job = receipt_jobs[id]
  if not job then
    local ok, started = pcall(start, sender.host:sub(9),
      envelope(reader, sender.id, text, id, intent.read_at, intent.message_id))
    if not ok then return "error", tostring(started) end
    receipt_jobs[id] = started
    return "deferred"
  end
  local accepted, why = remuda.cluster._butler_mail_poll(job)
  if not accepted and not why then return "deferred" end
  receipt_jobs[id] = nil
  if accepted ~= id then return "error", why or "unexpected acceptance ID" end
  return "delivered"
end

remuda._butler_cluster_mail = M
remuda._butler_receive_cluster_mail = M.receive
