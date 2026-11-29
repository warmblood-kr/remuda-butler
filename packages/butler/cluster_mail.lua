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

function M.send(from, node, to, text)
  if not (label(node) or node:match("^SHA256:[A-Za-z0-9+/=_-]+$")) or not label(to) then error("use MEMBER@NODE for cluster mail", 0) end
  local id = mail.new_message_id()
  local reply = remuda.pending({ timeout = 20 })
  local job = start(node, envelope(from, to, text, id, os.date("!%Y-%m-%dT%H:%M:%SZ")))
  local function poll()
    local accepted, why = remuda.cluster._butler_mail_poll(job)
    if accepted == id then
      return reply:resolve(0, "queued " .. id .. " for " .. to .. "@" .. node .. "\n", "")
    end
    if accepted or why then
      return reply:resolve(1, "", "Butler cluster mail " .. id .. ": "
        .. (why or "unexpected acceptance ID") .. "\n")
    end
    remuda.after(0.1, poll)
  end
  remuda.after(0.1, poll)
  return reply
end

function M.receive(source, serialized)
  local e = remuda.json.decode(serialized)
  if type(source) ~= "string" or not source:match("^SHA256:[A-Za-z0-9+/=_-]+$")
      or type(e) ~= "table" or not identifier(e.id) or not label(e.to)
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
