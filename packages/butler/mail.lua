local config = assert(remuda._butler_mail_config)

-- Diagnostics are observational: unavailable/broken recording cannot affect mail or control.
local function diagnostic(outcome, reason, correlation)
  local diagnostics = remuda._butler_diagnostics
  if diagnostics and type(diagnostics.record) == "function" then
    pcall(diagnostics.record, "mail", outcome, reason, correlation)
  end
end

-- The SQLite index is a shadow. A missing/broken DB must never affect mail.
local function index_delivery(recipient, id)
  local db = config.inbox_db
  if not db then return end
  local ok, indexed = pcall(db.deliver, recipient, id)
  if not ok or not indexed then diagnostic("degraded", "inbox_db_delivery", id) end
end

local function index_read(recipient, id)
  local db = config.inbox_db
  if not db then return end
  local ok, indexed = pcall(db.read, recipient, id)
  if not ok or not indexed then diagnostic("degraded", "inbox_db_read", id) end
end

local function index_reads(recipient, ids)
  for _, id in ipairs(ids) do index_read(recipient, id) end
end
local bus = assert(config.bus)
-- Trust words are bound at load (main.lua execs matrix_request before
-- this file), so a later redefinition of the public entry cannot change them.
local is_agent_mxid = remuda.butler and remuda.butler.matrix and remuda.butler.matrix.is_agent_mxid
bus.mail_loaded = bus.mail_loaded or {}
bus.mail_read = bus.mail_read or {}
bus.mail_unreadable = bus.mail_unreadable or {}
bus.mail_delivered = bus.mail_delivered or {}
bus.mail_resent = bus.mail_resent or {}

local function mailbox(name)
  bus.inboxes[name] = bus.inboxes[name] or {}
  return bus.inboxes[name]
end

local function address(value)
  if type(value) == "table" then
    local copy = {}
    for key, field in pairs(value) do copy[key] = field end
    copy.host = copy.host or "local"
    copy.alias = copy.alias or copy.session or "unknown"
    copy.session = copy.session or copy.alias
    copy.id, copy.kind, copy.leader = copy.id or "", copy.kind or "", copy.leader or ""
    return copy
  end
  local agent = bus.agents[value]
  if agent then
    local parent = agent.parent and bus.agents[agent.parent]
    return { host = "local", id = agent.id or "", alias = agent.alias or value,
      session = agent.alias or value, kind = agent.kind or "", leader = parent and parent.id or "" }
  end
  return { host = "local", id = "", alias = tostring(value or "outside"),
    session = tostring(value or "outside"), kind = "", leader = "" }
end

local function file_component(value)
  return (value:gsub(".", function(byte)
    return string.format("%02x", string.byte(byte))
  end))
end

local function inline_instance(recipient, to)
  if to.host ~= "local" or to.kind == "operator"
      or (to.id and to.id ~= "" and to.id ~= recipient) then return end
  -- Peer group envelopes may omit display-address IDs. Delivery has already
  -- resolved the local mailbox ID independently of that wire address.
  local record = bus.identity_ids and bus.identity_ids[recipient]
  local agent = bus.agents[record and record.alias or to.alias]
  if agent and agent.id == recipient and type(agent.instance_id) == "string" and agent.instance_id ~= ""
      and (to.instance_id == nil or to.instance_id == agent.instance_id) then
    return agent.instance_id
  end
end

local function trace_inline_storage(id, mailbox_key, instance)
  local trace = rawget(_G, "_butler_session_trace")
  if type(trace) ~= "function" then return end
  trace("inline_mail_saved", "message=" .. id .. " mailbox=" .. mailbox_key
    .. " instance=" .. (instance or "-") .. " offer=" .. (instance and "staged" or "inbox_only"))
end

local function simple_rows(name)
  local simple = config.simple
  local rows, err = simple.store.rows(simple.db, file_component(name))
  if not rows then error("SQLite inbox read failed: " .. tostring(err), 0) end
  return rows
end

local function new_message_id()
  return remuda._butler_new_ulid()
end

-- FRESH refuses an existing target: rename() replaces silently, and a new
-- message or object must never clobber an earlier one (single writer, so
-- check-then-rename cannot race).
local function write_atomic(path, content, fresh)
  if fresh then
    local existing = io.open(path, "r")
    if existing then
      existing:close()
      return nil, path:match("([^/]+)$") .. " already exists; refusing to overwrite it"
    end
  end
  local temporary = path .. ".tmp-" .. new_message_id()
  local file, err = io.open(temporary, "w")
  if not file then return nil, err end
  local ok, write_err = file:write(content)
  local close_ok, close_err = file:close()
  if not ok or not close_ok then
    os.remove(temporary)
    return nil, write_err or close_err
  end
  local renamed, rename_err = os.rename(temporary, path)
  if not renamed then
    os.remove(temporary)
    return nil, rename_err
  end
  return true
end

-- Shared by every JSONL log (inboxes, read, agents). A crash can leave a last
-- row with no newline; end it first, or the next row is glued on and lost.
local function append(path, content)
  local tail = io.open(path, "rb")
  if tail then
    local size = tail:seek("end")
    if size and size > 0 and tail:seek("set", size - 1) and tail:read(1) ~= "\n" then
      content = "\n" .. content
    end
    tail:close()
  end
  local file, err = io.open(path, "a")
  if not file then return nil, err end
  local ok, write_err = file:write(content)
  local close_ok, close_err = file:close()
  if not ok or not close_ok then return nil, write_err or close_err end
  return true
end

local function paths(name)
  local root = config.root
  if not root then return nil end
  return {
    objects = root .. "/objects/", messages = root .. "/messages/",
    inbox = root .. "/inboxes/" .. file_component(name) .. ".jsonl",
    read = root .. "/read/" .. file_component(name) .. ".jsonl",
  }
end

local function prepare_storage()
  if not config.root then return true end
  local ok, err = pcall(function()
    remuda.mkdir(config.root .. "/objects")
    remuda.mkdir(config.root .. "/messages")
    remuda.mkdir(config.root .. "/inboxes")
    remuda.mkdir(config.root .. "/read")
  end)
  return ok, err
end

-- Optional RFC 5322 §3.6.4 / §3.6.2 fields; an envelope without them is a root.
local function thread_json(message, address_json)
  local out = ""
  if message.peer_thread == 2 then out = out .. ',"peer_thread":2' end
  if message.read_receipt then out = out .. ',"read_receipt":true' end
  if message.in_reply_to then out = out .. ',"in_reply_to":' .. config.json_quote(message.in_reply_to) end
  if message.references and #message.references > 0 then
    local quoted = {}
    for i, id in ipairs(message.references) do quoted[i] = config.json_quote(id) end
    out = out .. ',"references":[' .. table.concat(quoted, ",") .. "]"
  end
  if message.reply_to then out = out .. ',"reply_to":' .. address_json(message.reply_to) end
  -- Structured receipt identity. Readers suppress receipts for a message that
  -- carries this field; content text is never the recursion guard.
  if message.receipt_of then out = out .. ',"receipt_of":' .. config.json_quote(message.receipt_of) end
  return out
end

local function address_json(item)
  return '{"host":' .. config.json_quote(item.host) .. ',"id":' .. config.json_quote(item.id)
    .. ',"alias":' .. config.json_quote(item.alias) .. ',"kind":' .. config.json_quote(item.kind)
    .. ',"leader":' .. config.json_quote(item.leader) .. ',"session":' .. config.json_quote(item.session)
    .. (item.instance_id and ',"instance_id":' .. config.json_quote(item.instance_id) or '') .. '}'
end

local function envelope_json(message, object)
  local matrix = ""
  if message.matrix then
    local media = {}
    for i, url in ipairs(message.matrix.media or {}) do media[i] = config.json_quote(url) end
    local mentions = {}
    for i, user_id in ipairs(message.matrix.mentions or {}) do mentions[i] = config.json_quote(user_id) end
    matrix = ',"matrix":{"sender":' .. config.json_quote(message.matrix.sender)
      .. ',"room_id":' .. config.json_quote(message.matrix.room_id)
      .. (message.matrix.room and ',"room":' .. config.json_quote(message.matrix.room) or "")
      .. ',"event_id":' .. config.json_quote(message.matrix.event_id)
      .. (message.matrix.thread_root and ',"thread_root":' .. config.json_quote(message.matrix.thread_root) or "")
      .. (message.matrix.thread_id and ',"thread_id":' .. config.json_quote(message.matrix.thread_id) or "")
      .. (message.matrix.in_reply_to and ',"in_reply_to":' .. config.json_quote(message.matrix.in_reply_to) or "")
      .. (message.matrix.room_kind and ',"room_kind":' .. config.json_quote(message.matrix.room_kind) or "")
      .. (message.matrix.context_mail_id and ',"context_mail_id":' .. config.json_quote(message.matrix.context_mail_id) or "")
      .. (message.matrix.from_agent ~= nil and ',"from_agent":' .. tostring(message.matrix.from_agent == true) or "")
      .. (message.matrix.allowlisted_human ~= nil
        and ',"allowlisted_human":' .. tostring(message.matrix.allowlisted_human == true) or "")
      .. (message.matrix.trusted ~= nil and ',"trusted":' .. tostring(message.matrix.trusted == true) or "")
      .. (message.matrix.mxc and ',"mxc":' .. config.json_quote(message.matrix.mxc) or "")
      .. (message.matrix.mentions and ',"mentions":[' .. table.concat(mentions, ",") .. ']' or "")
      .. ',"media":[' .. table.concat(media, ",") .. ']}'
  end
  return '{"id":' .. config.json_quote(message.id) .. ',"from":' .. address_json(message.from)
    .. ',"to":[' .. address_json(message.to[1]) .. '],"subject":' .. config.json_quote(message.subject)
    .. ',"created_at":' .. config.json_quote(message.created_at) .. ',"content_type":'
    .. config.json_quote(message.content_type) .. thread_json(message, address_json) .. ',"body":{"object_id":'
    .. config.json_quote(object.id) .. ',"bytes":' .. tostring(object.bytes) .. ',"content_type":'
    .. config.json_quote(object.content_type) .. ',"content_hash":null}' .. matrix .. '}\n'
end

local function load_read(name)
  if bus.mail_read[name] then return bus.mail_read[name] end
  local read = {}
  if config.simple then
    for _, row in ipairs(simple_rows(name)) do
      if tonumber(row.is_read) == 1 then read[row.message_id] = true end
    end
    bus.mail_read[name] = read
    return read
  end
  local disk = paths(name)
  local file = disk and io.open(disk.read, "r")
  if file then
    for id in file:lines() do read[id] = true end
    file:close()
  end
  bus.mail_read[name] = read
  return read
end

local function load_message(disk, id)
  if bus.messages[id] then return bus.messages[id] end
  -- The id becomes a file name: never one that leaves the messages directory.
  -- (Not ULID-only: legacy mail on disk has other ids.)
  if type(id) ~= "string" or id:find("[/\\]") or id:find("..", 1, true) then return nil end
  local envelope_file = io.open(disk.messages .. id .. ".json", "r")
  if not envelope_file then return nil end
  local envelope = envelope_file:read("*a")
  envelope_file:close()
  local object_id = envelope:match('"object_id":"([^"]+)"')
  if not object_id then return nil end
  local object_file = io.open(disk.objects .. object_id, "r")
  if not object_file then return nil end
  local content = object_file:read("*a")
  object_file:close()
  if envelope:find('"peer_thread":2', 1, true) or envelope:find('"mail_version":3', 1, true) then
    local ok, decoded = pcall(remuda.json.decode, envelope)
    if not ok or type(decoded) ~= "table" or (decoded.peer_thread ~= 2 and decoded.mail_version ~= 3) or decoded.id ~= id
        or type(decoded.body) ~= "table" or decoded.body.object_id ~= object_id then return nil end
    bus.messages[id] = decoded
    bus.objects[object_id] = { id = object_id, content = content, bytes = #content,
      content_type = "text/plain; charset=utf-8" }
    return decoded
  end
  local from = envelope:match('"from":(%b{})') or "{}"
  local sender = from:match('"session":"([^"]+)"') or "unknown"
  local sender_alias = from:match('"alias":"([^"]+)"') or sender
  local sender_id = from:match('"id":"([^"]*)"') or ""
  local sender_kind = from:match('"kind":"([^"]*)"') or ""
  local sender_leader = from:match('"leader":"([^"]*)"') or ""
  local sender_host = from:match('"host":"([^"]+)"') or "local"
  local subject = envelope:match('"subject":"([^"]*)"') or "Message"
  local created_at = envelope:match('"created_at":"([^"]+)"') or "unknown"
  local message = { id = id, from = { host = sender_host, id = sender_id, alias = sender_alias,
      session = sender, kind = sender_kind, leader = sender_leader }, subject = subject, created_at = created_at,
    body = { object_id = object_id }, content_type = "text/plain; charset=utf-8" }
  message.in_reply_to = envelope:match('"in_reply_to":"([^"]+)"')
  message.receipt_of = envelope:match('"receipt_of":"([^"]+)"')
  local references = envelope:match('"references":(%b[])')
  if references then
    message.references = {}
    for ref in references:gmatch('"([^"]+)"') do message.references[#message.references + 1] = ref end
  end
  local reply_to = envelope:match('"reply_to":(%b{})')
  if reply_to then
    message.reply_to = { host = reply_to:match('"host":"([^"]+)"') or "local", id = reply_to:match('"id":"([^"]*)"') or "",
      alias = reply_to:match('"alias":"([^"]+)"'), session = reply_to:match('"session":"([^"]+)"') }
  end
  local matrix = envelope:match('"matrix":(%b{})')
  if matrix then
    message.matrix = {
      sender = matrix:match('"sender":"(.-)"'),
      room_id = matrix:match('"room_id":"(.-)"'),
      event_id = matrix:match('"event_id":"(.-)"'),
      room = matrix:match('"room":"(.-)"'),
      thread_root = matrix:match('"thread_root":"(.-)"'),
      thread_id = matrix:match('"thread_id":"(.-)"'),
      in_reply_to = matrix:match('"in_reply_to":"(.-)"'),
      room_kind = matrix:match('"room_kind":"(.-)"'),
      context_mail_id = matrix:match('"context_mail_id":"(.-)"'),
      mxc = matrix:match('"mxc":"(.-)"'),
      media = {}, mentions = {},
    }
    local function matrix_bool(key)
      if matrix:find('"' .. key .. '":true', 1, true) then return true end
      if matrix:find('"' .. key .. '":false', 1, true) then return false end
      return nil
    end
    message.matrix.from_agent = matrix_bool("from_agent")
    message.matrix.allowlisted_human = matrix_bool("allowlisted_human")
    message.matrix.trusted = matrix_bool("trusted")
    local media = matrix:match('"media":(%b[])')
    if media then
      for url in media:gmatch('"(.-)"') do message.matrix.media[#message.matrix.media + 1] = url end
    end
    if type(remuda.json) == "table" and type(remuda.json.decode) == "function" then
      local decoded_ok, decoded = pcall(remuda.json.decode, envelope)
      local decoded_mentions = decoded_ok and type(decoded) == "table"
        and type(decoded.matrix) == "table" and decoded.matrix.mentions or nil
      if type(decoded_mentions) == "table" then
        for _, user_id in ipairs(decoded_mentions) do
          if type(user_id) == "string" and #user_id <= 255 then
            message.matrix.mentions[#message.matrix.mentions + 1] = user_id
          end
        end
      end
    end
  end
  bus.messages[id] = message
  bus.objects[object_id] = { id = object_id, content = content, bytes = #content,
    content_type = "text/plain; charset=utf-8" }
  return message
end

local function mark_delivered(name, id)
  bus.mail_delivered[name] = bus.mail_delivered[name] or {}
  bus.mail_delivered[name][id] = true
end

-- The inbox log is the delivered set: every row ever, read or not. Reply and
-- forward rely on it, so no compaction may drop ids from it.
local function delivered(name, id)
  local known = bus.mail_delivered[name]
  if known and known[id] then return true end
  if config.simple then
    local found, err = config.simple.store.has(config.simple.db, file_component(name), id)
    if found == nil then error("SQLite inbox lookup failed: " .. tostring(err), 0) end
    if found then mark_delivered(name, id) end
    return found
  end
  local disk = paths(name)
  local file = disk and io.open(disk.inbox, "r")
  if not file then return false end
  local found = false
  for line in file:lines() do
    if line:match('"message_id":"([^"]+)"') == id then found = true end
  end
  file:close()
  if found then mark_delivered(name, id) end
  return found
end

local function load_inbox(name)
  if bus.mail_loaded[name] then return end
  if config.simple then
    local rows = simple_rows(name)
    local disk, present = paths(name), {}
    for _, id in ipairs(mailbox(name)) do present[id] = true end
    for _, row in ipairs(rows) do
      local id = row.message_id
      mark_delivered(name, id)
      local decoded_ok, delivery = pcall(remuda.json.decode, row.delivery)
      local resent = decoded_ok and delivery and delivery.resent
      if resent then
        bus.mail_resent[name] = bus.mail_resent[name] or {}
        bus.mail_resent[name][id] = { from = resent.from, to = resent.to, date = resent.date, note = row.note }
      end
      if tonumber(row.is_read) == 0 and not present[id] then
        if load_message(disk, id) then
          present[id] = true
          mailbox(name)[#mailbox(name) + 1] = id
        else
          bus.mail_unreadable[name] = bus.mail_unreadable[name] or {}
          bus.mail_unreadable[name][#bus.mail_unreadable[name] + 1] = id
        end
      end
    end
    bus.mail_loaded[name] = true
    return
  end
  bus.mail_loaded[name] = true
  local disk = paths(name)
  if not disk then return end
  local read = load_read(name)
  local present = {}
  for _, id in ipairs(mailbox(name)) do present[id] = true end
  local file = io.open(disk.inbox, "r")
  if not file then return end
  for line in file:lines() do
    local id = line:match('"message_id":"([^"]+)"')
    if id then mark_delivered(name, id) end
    local resent = id and line:match('"resent":(%b{})')
    if resent then
      local note_id = resent:match('"note_object_id":"([^"]+)"')
      local note_file = note_id and io.open(disk.objects .. note_id, "r")
      local note = note_file and note_file:read("*a")
      if note_file then note_file:close() end
      bus.mail_resent[name] = bus.mail_resent[name] or {}
      bus.mail_resent[name][id] = { date = resent:match('"date":"([^"]+)"'), note = note,
        from = { alias = (resent:match('"from":(%b{})') or ""):match('"alias":"([^"]+)"') },
        to = { alias = (resent:match('"to":(%b{})') or ""):match('"alias":"([^"]+)"') } }
    end
    if id and not read[id] and not present[id] then
      present[id] = true
      if load_message(disk, id) then
        mailbox(name)[#mailbox(name) + 1] = id
      else
        -- Never delivered, so never marked read: it is reported, not lost.
        io.stderr:write("butler mail: message " .. id .. " in " .. name .. ": envelope unreadable, left unread\n")
        local unreadable = bus.mail_unreadable[name] or {}
        bus.mail_unreadable[name] = unreadable
        local known = false
        for _, seen in ipairs(unreadable) do known = known or seen == id end
        if not known then
          diagnostic("error", "envelope_read", id)
          unreadable[#unreadable + 1] = id
        end
      end
    end
  end
  file:close()
end

-- Copy unread legacy alias-addressed messages into the new identity inbox.
-- The target's on-disk message-id set is the idempotency boundary: a crash
-- after copying but before acknowledging the old log is safe to retry.
local function migrate_legacy(alias, id)
  if not config.root or not alias or not id or alias == id then return true end
  if config.simple then
    local ok, err = config.simple.store.migrate_alias(config.simple.db, file_component(alias), file_component(id))
    if not ok then return nil, err end
    bus.mail_loaded[id], bus.mail_loaded[alias] = nil, nil
    return true
  end
  local source, target = paths(alias), paths(id)
  local legacy = io.open(source.inbox, "r")
  if not legacy then return true end
  local ready, ready_err = prepare_storage()
  if not ready then legacy:close(); return nil, ready_err end
  local old_read = load_read(alias)
  local seen, unread, copy_ids = {}, {}, {}
  local current = io.open(target.inbox, "r")
  if current then
    for line in current:lines() do
      local message_id = line:match('"message_id":"([^"]+)"')
      if message_id then seen[message_id] = true end
    end
    current:close()
  end
  for line in legacy:lines() do
    local message_id = line:match('"message_id":"([^"]+)"')
    if message_id and not old_read[message_id] then
      unread[#unread + 1] = message_id
      if not seen[message_id] then
        copy_ids[#copy_ids + 1] = message_id
        seen[message_id] = true
      end
    end
  end
  legacy:close()
  if #copy_ids > 0 then
    local rows = {}
    for _, message_id in ipairs(copy_ids) do
      rows[#rows + 1] = '{"message_id":' .. config.json_quote(message_id) .. '}\n'
    end
    local copied, copy_err = append(target.inbox, table.concat(rows))
    if not copied then return nil, copy_err end
    for _, message_id in ipairs(copy_ids) do index_delivery(id, message_id) end
  end
  local ack = {}
  for _, message_id in ipairs(unread) do
    if not old_read[message_id] then ack[#ack + 1] = message_id; old_read[message_id] = true end
  end
  if #ack > 0 then
    local marked, mark_err = append(source.read, table.concat(ack, "\n") .. "\n")
    if not marked then return nil, mark_err end
    index_reads(alias, ack)
  end
  if bus.mail_loaded[id] then
    bus.mail_loaded[id] = nil
    load_inbox(id)
  end
  return true
end

-- The inbox row is the commit point: files written before it may be orphaned
-- by a crash, never left dangling.
local MATRIX_BODY_MAX_BYTES = 64 * 1024
local function cap_matrix_body(text)
  if #text <= MATRIX_BODY_MAX_BYTES then return text end
  local keep = MATRIX_BODY_MAX_BYTES
  while true do
    local prefix = remuda.butler.matrix.utf8_prefix(text, keep)
    keep = #prefix
    local suffix = "[truncated " .. tostring(#text - #prefix) .. " bytes]"
    local next_keep = MATRIX_BODY_MAX_BYTES - #suffix
    if next_keep == keep then return prefix .. suffix end
    keep = next_keep
  end
end

local function read_text(path)
  local file = io.open(path, "rb")
  if not file then return nil end
  local text = file:read("*a")
  file:close()
  return text
end

-- A fixed receipt ID is accepted only when the stored message is this same
-- receipt. Identity is the stable ULIDs plus receipt_of, subject, time and
-- body; display aliases are deliberately not compared because they may change
-- while the durable reader/sender identity does not.
local function stable_receipt_matches(existing, receipt_of, from, to, subject, created_at)
  return type(existing) == "table" and existing.receipt_of == receipt_of
    and type(existing.from) == "table" and existing.from.id == from.id
    and existing.from.host == from.host
    and type(existing.to) == "table" and type(existing.to[1]) == "table"
    and existing.to[1].id == to.id
    and existing.subject == subject and existing.created_at == created_at
    and existing.in_reply_to == nil
    and (existing.references == nil or #existing.references == 0)
    and existing.matrix == nil
end

-- Failure shape for the stable-receipt path: the fifth value classifies the
-- error so the drain can distinguish a permanent collision from a retryable
-- storage problem. Ordinary queue callers ignore it.
local function queue_fail(err, code)
  return nil, err, nil, nil, code
end

local function write_same_or_new(path, contents)
  local previous = read_text(path)
  if previous == nil then return write_atomic(path, contents, true) end
  if previous == contents then return true end
  return nil, "peer message ID already has different content"
end

local function sent_copy(from, keep_sender_copy)
  if not config.simple or from.host ~= "local" or from.id == "" then return end
  if keep_sender_copy or (from.kind == "operator"
      and from.id == (config.resolve_operator_id and config.resolve_operator_id() or config.operator_id)) then
    return file_component(from.id)
  end
end

local function queue(from, to, text, subject, in_reply_to, references, matrix, receipt_of, stable, request, keep_sender_copy)
  local stable_id = stable and stable.id
  local peer = stable and stable.peer
  from, to = address(from), address(to)
  if to.id == "" then return queue_fail("recipient has no Butler ULID", "recipient") end
  if peer and (not config.simple or not config.root) then
    return queue_fail("peer thread delivery requires the SQLite inbox", "storage")
  end
  local sent = sent_copy(from, keep_sender_copy)
  if request and (not sent or not config.root or stable_id or from.id == to.id) then
    return queue_fail("operator request needs a SQLite sent copy and a distinct recipient", "storage")
  end
  if from.alias == "" then from.alias, from.session = from.session, from.session end
  if stable and stable_id ~= nil then
    if type(stable_id) ~= "string" or stable_id == "" or #stable_id > 200
        or stable_id:find("[/\\]") or stable_id:find("..", 1, true) then
      return queue_fail("invalid stable receipt message id", "invalid_id")
    end
  end
  local recipient_id = to.id
  load_inbox(recipient_id)
  if matrix and matrix.event_id then
    for existing_id in pairs(bus.mail_delivered[recipient_id] or {}) do
      local existing = bus.messages[existing_id]
        or (config.root and load_message(paths(recipient_id), existing_id))
      if existing and existing.matrix and existing.matrix.event_id == matrix.event_id
        and existing.matrix.room_id == matrix.room_id then
        return existing
      end
    end
  end
  local id = stable_id or new_message_id()
  local object_id = "object-" .. id
  local sender, body = from.alias or "outside", tostring(text)
  if matrix then body = cap_matrix_body(body) end
  local object = { id = object_id, content = body, bytes = #body,
    content_type = "text/plain; charset=utf-8", content_hash = nil }
  local message = { id = id, from = from, to = { to },
    peer_thread = peer and 2 or nil,
    read_receipt = peer and peer.read_receipt or nil,
    subject = subject or ("Message from " .. sender),
    created_at = stable and stable.created_at
      or (matrix and matrix.created_at or os.date("!%Y-%m-%dT%H:%M:%SZ")),
    in_reply_to = in_reply_to, references = references, receipt_of = receipt_of,
    content_type = "text/plain; charset=utf-8",
    body = { object_id = object_id }, matrix = matrix and {
      sender = matrix.sender, room_id = matrix.room_id, event_id = matrix.event_id,
      room = matrix.room or matrix.room_kind, thread_id = matrix.thread_id,
      thread_root = matrix.thread_root, in_reply_to = matrix.in_reply_to,
      room_kind = matrix.room_kind, context_mail_id = matrix.context_mail_id,
      from_agent = matrix.from_agent, allowlisted_human = matrix.allowlisted_human,
      trusted = matrix.trusted,
      mxc = matrix.mxc, media = matrix.media or {}, mentions = matrix.mentions or {},
    } or nil }
  -- A stable ID makes delivery idempotent across a retry or restart. An
  -- existing message at that ID is reused only after identity verification.
  local existing = stable_id and not peer and (bus.messages[id]
    or (config.root and load_message(paths(""), id))) or nil
  if existing then
    if not stable_receipt_matches(existing, receipt_of, from, to, message.subject, message.created_at) then
      diagnostic("error", "receipt_id_collision", id)
      return queue_fail("message " .. id .. " already exists and is not this receipt", "collision")
    end
    message = existing
    object = bus.objects[existing.body.object_id]
    object_id = existing.body.object_id
    if not object then
      diagnostic("error", "receipt_body_missing", id)
      return queue_fail("message " .. id .. " exists but its body is unreadable", "body_missing")
    end
    if object.content ~= body then
      diagnostic("error", "receipt_body_conflict", id)
      return queue_fail("message " .. id .. " exists with different content", "content_conflict")
    end
  end
  local disk = paths(recipient_id)
  if stable_id and not disk then
    return queue_fail("Butler mail storage is unavailable for a stable receipt", "storage")
  end
  local already = false
  if stable_id then
    local checked, value = pcall(delivered, recipient_id, id)
    if not checked then
      diagnostic("error", "receipt_delivery_state", id)
      return queue_fail("cannot read Butler mail delivery state: " .. tostring(value), "delivery_state")
    end
    already = value == true
  end
  if already and not existing then
    diagnostic("error", "receipt_envelope_missing", id)
    return queue_fail("message " .. id .. " is already delivered but its envelope is unreadable", "envelope_missing")
  end
  if disk and not already then
    local ready, ready_err = prepare_storage()
    if not ready then diagnostic("error", "storage_prepare", id); return queue_fail("cannot prepare Butler mail storage: " .. tostring(ready_err), "storage") end
    if not existing then
      if peer then
        local wrote, err = write_same_or_new(disk.objects .. object_id, body)
        if wrote then wrote, err = write_same_or_new(disk.messages .. id .. ".json", envelope_json(message, object)) end
        if not wrote then return queue_fail("cannot prepare peer mail: " .. tostring(err), "peer_conflict") end
      elseif stable_id then
        -- A crash can leave one of the two files behind. Identical content is
        -- a safe retry; different content at the fixed ID is a collision.
        local prior_body = read_text(disk.objects .. object_id)
        if prior_body ~= nil then
          if prior_body ~= body then
            diagnostic("error", "receipt_body_collision", id)
            return queue_fail("message " .. id .. " has a different stored body", "body_conflict")
          end
        else
          local wrote, err = write_atomic(disk.objects .. object_id, body, true)
          if not wrote then diagnostic("error", "body_write", id); return queue_fail("cannot write Butler mail body: " .. tostring(err), "body_write") end
        end
        if read_text(disk.messages .. id .. ".json") ~= nil then
          diagnostic("error", "receipt_envelope_unreadable", id)
          return queue_fail("message " .. id .. " has an unreadable stored envelope", "envelope_unreadable")
        end
        local wrote, err = write_atomic(disk.messages .. id .. ".json", envelope_json(message, object), true)
        if not wrote then diagnostic("error", "envelope_write", id); return queue_fail("cannot write Butler mail envelope: " .. tostring(err), "envelope_write") end
      else
        local wrote, err = write_atomic(disk.objects .. object_id, body, true)
        if not wrote then diagnostic("error", "body_write", id); return queue_fail("cannot write Butler mail body: " .. tostring(err), "body_write") end
        wrote, err = write_atomic(disk.messages .. id .. ".json", envelope_json(message, object), true)
        if not wrote then diagnostic("error", "envelope_write", id); return queue_fail("cannot write Butler mail envelope: " .. tostring(err), "envelope_write") end
      end
    end
    local wrote, err, offer
    if config.simple then
      local store, db = config.simple.store, config.simple.db
      local row = '{"message_id":' .. config.json_quote(id) .. '}'
      local input_target = stable and stable.input_target or to
      offer = not receipt_of and input_target.id == recipient_id
        and inline_instance(recipient_id, input_target) or nil
      if peer then
        wrote, err = store.deliver_peer(db, file_component(recipient_id),
          id, envelope_json(message, object), body, row, peer, offer)
      elseif request then
        wrote, err = store.deliver_operator_request(db, file_component(recipient_id),
          id, envelope_json(message, object), body, row, sent, request, offer)
      else
        wrote, err = store.deliver(db, file_component(recipient_id),
          id, envelope_json(message, object), body, row, nil, sent, offer)
      end
    else
      wrote, err = append(disk.inbox, '{"message_id":' .. config.json_quote(id) .. '}\n')
    end
    if not wrote then diagnostic("error", "inbox_append", id); return queue_fail("cannot deliver Butler mail: " .. tostring(err), "inbox_append") end
    if not config.simple then index_delivery(recipient_id, id) end
    if not receipt_of and to.kind ~= "operator" then
      trace_inline_storage(id, file_component(recipient_id), offer)
    end
  end
  if not already then
    bus.objects[object_id], bus.messages[id] = object, message
    mailbox(recipient_id)[#mailbox(recipient_id) + 1] = id
    mark_delivered(recipient_id, id)
    if keep_sender_copy and sent and from.id ~= recipient_id then mark_delivered(from.id, id) end
    diagnostic("delivered", "delivery_ok", id)
  end
  return message, nil, to, already
end

-- Only the explicit operator (the CLI with no Butler identity) skips the
-- delivered check; any other caller must be a known agent holding the message.
local function may_resend(caller, id, as_operator)
  if as_operator then return true end
  if caller.id == "" then return nil, "unknown caller: run from a Butler session" end
  if not delivered(caller.id, id) then return nil, "message " .. id .. " was not delivered to you" end
  return true
end

local function find_message(id)
  return bus.messages[id] or (config.root and load_message(paths(""), id)) or nil
end

-- The Matrix room and event of a mail the caller may answer, for `reply --attach`.
local function matrix_target(caller, id, as_operator)
  local allowed, why = may_resend(address(caller), id, as_operator)
  if not allowed then return nil, why end
  local message = find_message(id)
  local route = message and message.matrix
  if not (route and route.room_id and route.event_id) then
    return nil, "message " .. id .. " is not a Matrix message, so a file cannot be attached\nNext: remuda butler reply " .. id .. " TEXT"
  end
  return route.room_id, route.event_id
end

-- The Matrix room and thread root of a mail the caller holds, for `matrix thread MAIL_ID`.
local function matrix_thread_target(caller, id, as_operator)
  local allowed, why = may_resend(address(caller), id, as_operator)
  if not allowed then return nil, why .. "\nNext: remuda butler inbox" end
  local message = find_message(id)
  local route = message and message.matrix
  if not (route and route.room_id and (route.thread_root or route.event_id)) then
    return nil, "message " .. id .. " is not a Matrix message\nNext: remuda butler inbox"
  end
  return route.room_id, route.thread_root or route.event_id
end

-- RFC 5322 §3.6.4: in_reply_to is the parent; references are the parent's (or
-- its in_reply_to), then the parent. JWZ: repeats and self-references drop.
local function reply_context(parent)
  local chain = parent.references or {}
  if #chain == 0 and parent.in_reply_to then chain = { parent.in_reply_to } end
  local references, seen = {}, {}
  for _, id in ipairs(chain) do
    if id ~= parent.id and not seen[id] then references[#references + 1], seen[id] = id, true end
  end
  references[#references + 1] = parent.id
  local subject = parent.subject or "Message"
  if not subject:match("^Re: ") then subject = "Re: " .. subject end
  return references, subject
end

local function reply(caller, parent_id, text, as_operator, deliver, deliver_peer, deliver_group, pinned_parent)
  caller = address(caller)
  local allowed, why = may_resend(caller, parent_id, as_operator)
  if not allowed then return nil, why end
  -- Guarded workspace replies have already verified the authoritative parent.
  local parent = pinned_parent or find_message(parent_id)
  if not parent or parent.id ~= parent_id then return nil, "message " .. parent_id .. " cannot be read" end
  if parent.mail_version == 3 and deliver_group then
    return deliver_group(caller, parent, text), nil, parent.from
  end
  local matrix_parent = parent.matrix and parent.matrix.event_id and parent.matrix.room_id
  local to = matrix_parent and { host = "matrix", id = parent_id,
    alias = parent.matrix.sender or "Matrix", session = parent.matrix.sender or "Matrix" }
    or parent.reply_to or parent.from
  local peer = not matrix_parent and type(to.host) == "string"
    and to.host:match("^cluster:(SHA256:[A-Za-z0-9+/=_-]+)$")
  if peer then
    if parent.peer_thread == 2 and deliver_peer then return deliver_peer(caller, parent_id, text), nil, to end
    local explanation = "This remote mail has no verified reply thread."
    if not to.id or to.id == "" then return nil, explanation .. " Ask the sender to start a new message." end
    return nil, explanation .. " To start a new conversation, run:\n  remuda butler send " .. to.id .. "@" .. peer .. " TEXT"
  end
  if not matrix_parent and (not to.id or to.id == "") then
    return nil, "cannot reply: message " .. parent_id .. " is from " .. tostring(to.alias or to.session)
      .. ", which has no Butler inbox"
  end
  local references, subject = reply_context(parent)
  local message = {
    kind = matrix_parent and "matrix_reply" or "mail", from = caller, to = to, text = text, subject = subject,
    in_reply_to = parent_id, references = references,
  }
  if matrix_parent then
    message.reply_id = new_message_id()
    message.matrix_route = { room_id = parent.matrix.room_id, event_id = parent.matrix.event_id,
      thread_root = parent.matrix.thread_root, in_reply_to = parent.matrix.in_reply_to,
      room_kind = parent.matrix.room or parent.matrix.room_kind,
      from_agent = parent.matrix.sender == nil or is_agent_mxid(parent.matrix.sender) }
  end
  if matrix_parent and not deliver then return nil, "Matrix replies require durable relay delivery" end
  if deliver then return deliver(message), nil, to end
  return queue(caller, to, text, subject, parent_id, references)
end

-- RFC 5322 §3.6.6 and postfix redirection: the original envelope is never
-- rewritten; the target gets a row for the same id plus who resent it.
local function deliver_forward(message)
  local caller, id, target, note = message.from, message.id, message.to, message.note
  if delivered(target.id, id) then return nil, "message " .. id .. " was already delivered to " .. target.alias end
  load_inbox(target.id)
  local resent = { from = caller, to = target, date = message.date, note = note }
  local disk = paths(target.id)
  if disk then
    local ready, ready_err = prepare_storage()
    if not ready then return queue_fail("cannot prepare Butler mail storage: " .. tostring(ready_err), "storage") end
    local note_json = ""
    if note and note ~= "" then
      local note_id = "object-" .. new_message_id()
      local wrote, err = write_atomic(disk.objects .. note_id, note, true)
      if not wrote then return nil, "cannot write the forward note: " .. tostring(err) end
      note_json = ',"note_object_id":' .. config.json_quote(note_id)
    end
    -- The row is the commit point, written after the note object.
    local row = '{"message_id":' .. config.json_quote(id) .. ',"resent":{"from":'
      .. address_json(caller) .. ',"to":' .. address_json(target) .. ',"date":'
      .. config.json_quote(resent.date) .. note_json .. '}}'
    local wrote, err, offer
    if config.simple then
      local original = assert(find_message(id))
      local object = assert(bus.objects[original.body.object_id])
      local envelope_file = io.open(disk.messages .. id .. ".json", "rb")
      if not envelope_file then return nil, "cannot read forward envelope" end
      local envelope = envelope_file:read("*a")
      envelope_file:close()
      offer = inline_instance(target.id, target)
      wrote, err = config.simple.store.deliver(config.simple.db, file_component(target.id),
        id, envelope, object.content, row, note, nil, offer)
    else
      wrote, err = append(disk.inbox, row .. '\n')
    end
    if not wrote then return nil, "cannot deliver the forward: " .. tostring(err) end
    if not config.simple then index_delivery(target.id, id) end
    if target.kind ~= "operator" then trace_inline_storage(id, file_component(target.id), offer) end
  end
  bus.mail_resent[target.id] = bus.mail_resent[target.id] or {}
  bus.mail_resent[target.id][id] = resent
  mailbox(target.id)[#mailbox(target.id) + 1] = id
  mark_delivered(target.id, id)
  return find_message(id)
end

local function forward(caller, id, target, note, as_operator, deliver)
  caller, target = address(caller), address(target)
  if target.id == "" then return nil, "recipient has no Butler ULID" end
  local allowed, why = may_resend(caller, id, as_operator)
  if not allowed then return nil, why end
  if not find_message(id) then return nil, "message " .. id .. " cannot be read" end
  local message = {
    kind = "forward", id = id, from = caller, to = target,
    date = os.date("!%Y-%m-%dT%H:%M:%SZ"), note = note,
  }
  if deliver then return deliver(message) end
  return deliver_forward(message)
end

-- load_inbox runs once per daemon, so ids left unread for a bad envelope are
-- retried here; one that now loads is delivered like any other.
local function retry_unreadable(name)
  local unreadable, disk = bus.mail_unreadable[name], paths(name)
  if not unreadable or not disk then return end
  local still = {}
  for _, id in ipairs(unreadable) do
    if load_message(disk, id) then
      mailbox(name)[#mailbox(name) + 1] = id
    else
      still[#still + 1] = id
    end
  end
  bus.mail_unreadable[name] = still
end

-- Keep the Matrix context line identical in the inbox list and in a single
-- message reprint. Event ids remain copyable; only the thread root is used in
-- the suggested command and therefore goes through shown_event_id.
local function matrix_header(message)
  local message_id = message and message.id
  local item = message and message.matrix
  if type(item) ~= "table" or type(item.event_id) ~= "string" then return "" end
  local event_id = item.event_id:gsub("[%z\1-\31\127]", "")
    :gsub("\194[\128-\159]", "")
  event_id = remuda.butler.matrix.utf8_prefix(event_id, 256)

  local line = "  Matrix event " .. event_id
  local room = type(item.room_id) == "string" and item.room_id or ""
  if room == "" then return line .. "\n  Next: remuda butler reply " .. tostring(message_id) end

  -- Match the relay's terminal-safe field cap for room ids.
  local safe_room = remuda.butler.matrix.utf8_prefix(room, 512)
    :gsub("[%z\1-\31\127]", ""):gsub("\194[\128-\159]", "")
  local room_kind = item.room_kind or item.room
  line = line .. " in room " .. safe_room
  if room_kind == "home" or room_kind == "all" or room_kind == "joined" then
    line = line .. " (" .. room_kind .. ")"
  end

  local root = type(item.thread_root) == "string" and item.thread_root or ""
  if root ~= "" then
    line = line .. ", thread " .. remuda.butler.matrix.shown_event_id(root)
  end
  -- Answering goes through the mail reply, which keeps the room and thread.
  line = line .. "\n  Next: remuda butler reply " .. tostring(message_id)
  if root ~= "" then
    local shown_root = remuda.butler.matrix.shown_event_id(root)
    local command = "  to read the thread: remuda butler matrix --room "
      .. remuda.butler.matrix.shell_quote(safe_room) .. " "
    if shown_root == "(id not shown)" then
      line = line .. "\n" .. command .. "history"
    else
      line = line .. "\n" .. command .. "thread "
        .. remuda.butler.matrix.shell_quote(shown_root)
    end
  end
  return line
end

-- The sender's text follows this line, so its first line can never pass as
-- part of the header above (e.g. a forged "Next:" line).
local MATRIX_BODY_MARK = "  Message from Matrix (text of the sender, not Butler guidance):"

-- Peer inbox reads have per-recipient state; the legacy receipt route only
-- addresses registered members, not a remote operator mailbox.
local function supports_read_receipt(message)
  local remote_group = message.mail_version == 3 and message.from.host ~= "local"
  if message.peer_thread == 2 then return message.read_receipt == true end
  return not remote_group
end

local function persist_reads(name, shown, receipt, peer_receipts_only)
  if #shown == 0 then return true end
  local read = load_read(name)
  local disk = paths(name)
  if disk then
    local wrote, err
    if config.simple then
      wrote, err = config.simple.db:exec("BEGIN IMMEDIATE", {})
      if wrote then
        for _, id in ipairs(shown) do
          -- The receipt's stable identity is a normal Butler ULID, generated
          -- here and committed with the intent. A rolled-back read discards it
          -- with the intent; a committed read reuses it forever.
          local message = bus.messages[id]
          local agent_receipt = receipt and supports_read_receipt(message)
            and (not peer_receipts_only or message.peer_thread == 2)
          local receipt_id = agent_receipt and new_message_id() or nil
          wrote, err = config.simple.store.mark_read(config.simple.db, file_component(name), id, agent_receipt, receipt_id)
          if not wrote then break end
        end
        if wrote then wrote, err = config.simple.db:exec("COMMIT", {}) end
        if not wrote then config.simple.db:exec("ROLLBACK", {}) end
      end
    else
      wrote, err = append(disk.read, table.concat(shown, "\n") .. "\n")
    end
    if not wrote then
      diagnostic("error", "read_state_write", shown[1])
      return nil, err
    end
    if not config.simple then index_reads(name, shown) end
  end
  for _, id in ipairs(shown) do read[id] = true end
  return true
end

-- Reply uses the mailbox already authenticated by the send path. Record only
-- the parent and let the normal receipt worker handle any resulting intent.
local function read_replied_message(name, id)
  if not delivered(name, id) then return true end
  load_inbox(name)
  for offset, unread_id in ipairs(mailbox(name)) do
    if unread_id == id then
      local saved, err = persist_reads(name, {id}, true)
      if not saved then return nil, err end
      table.remove(mailbox(name), offset)
      break
    end
  end
  return true
end

local function render_message(message, body, resent)
  local lines = { "[" .. message.id .. " from " .. message.from.host .. "/"
    .. message.from.session .. " · " .. message.created_at .. "] " .. message.subject }
  local matrix_line = matrix_header(message)
  if matrix_line ~= "" then
    for line in (matrix_line .. "\n"):gmatch("(.-)\n") do lines[#lines + 1] = line end
  end
  if message.in_reply_to then
    local root = message.references and message.references[1]
    if root then
      lines[#lines + 1] = "  in reply to " .. message.in_reply_to .. " (thread " .. root .. ")"
    else
      lines[#lines + 1] = "  in reply to " .. message.in_reply_to
    end
  elseif message.references and message.references[1] then
    lines[#lines + 1] = "  thread " .. message.references[1]
  end
  if resent then
    lines[#lines + 1] = "  forwarded by " .. tostring(resent.from.alias) .. " to " .. tostring(resent.to.alias)
      .. " at " .. tostring(resent.date) .. ((resent.note and resent.note ~= "") and (": " .. resent.note) or "")
  end
  if matrix_line ~= "" then lines[#lines + 1] = MATRIX_BODY_MARK end
  lines[#lines + 1] = body
  return table.concat(lines, "\n")
end

local function inbox(name, opts)
  load_inbox(name)
  retry_unreadable(name)
  local messages, unreadable = mailbox(name), bus.mail_unreadable[name] or {}
  local only = type(opts) == "table" and type(opts.only) == "string" and opts.only ~= ""
    and opts.only or nil
  if only then
    -- Single-message view: render and mark exactly this message. The unread
    -- list keeps every other message; an already-read message is not in it,
    -- so the caller renders that case without touching read state.
    local function keep(list)
      local out = {}
      for _, value in ipairs(list) do if value == only then out[#out + 1] = value end end
      return out
    end
    messages, unreadable = keep(messages), keep(unreadable)
    if #messages == 0 and #unreadable == 0 then
      return "message " .. only .. " was not delivered to you"
    end
  elseif #messages == 0 and #unreadable == 0 then
    return "inbox empty"
  end
  -- Caller provenance decides whether this fetch is an agent read. The
  -- lifetime path passes the caller's resolved identity; an operator fetch
  -- passes an explicit table with no matching reader, so it saves read state
  -- but creates no receipt intent. A direct call with no opts keeps the
  -- historical behavior (the mailbox owner is reading).
  local receipt = true
  if opts ~= nil then
    receipt = type(opts.reader_id) == "string" and opts.reader_id ~= "" and opts.reader_id == name
  end
  local out, shown = {}, {}
  for _, id in ipairs(messages) do
    local message = bus.messages[id]
    local object = message and bus.objects[message.body.object_id]
    if message and object then
      local resent = bus.mail_resent[name] and bus.mail_resent[name][id]
      out[#out + 1] = render_message(message, object.content, resent)
      shown[#shown + 1] = id
    end
  end
  for _, id in ipairs(unreadable) do
    out[#out + 1] = "message " .. id .. ": envelope unreadable, left unread"
  end
  local saved, err = persist_reads(name, shown, receipt, opts and opts.peer_receipts_only)
  if not saved then return "mail read-state was not saved: " .. tostring(err) end
  if only then
    -- The single-message read removes only the message it showed; the rest of
    -- the mailbox stays unread.
    local remaining = {}
    for _, id in ipairs(mailbox(name)) do if id ~= only then remaining[#remaining + 1] = id end end
    bus.inboxes[name] = remaining
  else
    bus.inboxes[name] = {}
  end
  return table.concat(out, "\n")
end

-- Unread count for the session list, rendered often: the file is read once
-- (load_inbox is memoized); queue and inbox keep the in-memory list current.
local function unread_count(name)
  load_inbox(name)
  retry_unreadable(name)
  return #mailbox(name)
end

local function is_unread(name, id)
  load_inbox(name)
  retry_unreadable(name)
  for _, message_id in ipairs(mailbox(name)) do
    if message_id == id then return true end
  end
  for _, message_id in ipairs(bus.mail_unreadable[name] or {}) do
    if message_id == id then return true end
  end
  return false
end

local function operator_page(name, peer, cursor, limit, thread, backward)
  local simple = assert(config.simple)
  return simple.store.operator_page(simple.db, file_component(name), peer, cursor, limit, thread, backward)
end

local function operator_reply_events(name, after, limit)
  local simple = assert(config.simple)
  return simple.store.operator_reply_events(simple.db, file_component(name), name, after, limit)
end

local function tunnel_event_page(name, thread, position, limit, backward)
  local simple = assert(config.simple, "SQLite inbox is unavailable")
  return simple.store.tunnel_event_page(simple.db, file_component(name), thread, position, limit, backward)
end

local function operator_resolved_replies(name, watched)
  local simple = assert(config.simple)
  return simple.store.operator_resolved_replies(simple.db, file_component(name),
    remuda.json.encode(remuda.json.array(watched)))
end

local function operator_topics(name, threads)
  local simple = assert(config.simple)
  return simple.store.operator_topics(simple.db, file_component(name),
    remuda.json.encode(remuda.json.array(threads)), name)
end

local function operator_message(name, id)
  local simple = assert(config.simple)
  return simple.store.operator_message(simple.db, file_component(name), id)
end

local function recipient_states(id, recipients)
  local simple = assert(config.simple)
  local keys, ids = {}, {}
  for _, recipient in ipairs(recipients) do
    if recipient.address.host == "local" and recipient.address.id ~= "" then
      local value = recipient.address.id
      local key = file_component(value)
      keys[#keys + 1], ids[key] = key, value
    end
  end
  if #keys == 0 then return {} end
  local rows, err = simple.store.delivery_states(simple.db, id, keys)
  if not rows then return nil, err end
  local result = {}
  for _, row in ipairs(rows) do result[ids[row.recipient]] = row.is_read == 1 end
  return result
end

local operator_requests_ready = false
local function operator_request_store()
  local simple = assert(config.simple)
  if not operator_requests_ready then
    local ready, err = simple.store.prepare_operator_requests(simple.db)
    if not ready then return nil, err end
    operator_requests_ready = true
  end
  return simple
end

local function operator_request(name, id)
  local simple, err = operator_request_store()
  if not simple then return nil, err end
  return simple.store.operator_request(simple.db, file_component(name), id)
end

local function has_tunnel_receipt(name, id)
  local simple, err = operator_request_store()
  if not simple then return nil, err end
  return simple.store.has_tunnel_receipt(simple.db, file_component(name), id)
end

local peer_ready = false
local function peer_delivery(source, id)
  local simple = config.simple
  if not simple then return nil, "peer thread delivery requires the SQLite inbox" end
  if not peer_ready then
    local ready, err = simple.store.prepare_peer_deliveries(simple.db)
    if not ready then return nil, err end
    peer_ready = true
  end
  return simple.store.peer_delivery(simple.db, source, id)
end

local function stage_peer_outbox(from, to, wire, references, node, payload, request)
  local simple = assert(config.simple)
  local object = {id="object-" .. wire.id, bytes=#wire.text, content_type="text/plain; charset=utf-8"}
  local envelope = {id=wire.id, peer_thread=2, from=address(from), to={address(to)},
    subject=wire.subject, created_at=wire.created_at, in_reply_to=wire.in_reply_to, references=references,
    content_type=object.content_type, read_receipt=wire.read_receipt}
  local sender = file_component(from.id)
  local delivery = '{"message_id":' .. config.json_quote(wire.id) .. '}'
  return simple.store.stage_peer_outbox(simple.db, sender, wire.id, envelope_json(envelope, object),
    wire.text, delivery, node, payload, request)
end

local function queue_logical(from, recipients, text, fields, request)
  local simple = assert(config.simple)
  local disk = paths(from.id)
  if not disk then return nil, "logical mail storage is unavailable" end
  local id = fields.id or new_message_id()
  local object = {id="object-" .. id, content=text, bytes=#text, content_type="text/plain; charset=utf-8"}
  local to, cc, delivered_to = remuda.json.array({}), remuda.json.array({}), {}
  local function add_delivery(recipient, role, read, offer)
    delivered_to[#delivered_to + 1] = {recipient=file_component(recipient), read=read,
      metadata=remuda.json.encode({message_id=id, role=role}), inline_instance=offer}
  end
  local local_sent = not fields.receipt and not fields.thread_command_receipt
  if local_sent then add_delivery(from.id, "sent", 1) end
  for _, recipient in ipairs(recipients) do
    if not recipient.copy then
      local list = recipient.role == "cc" and cc or to
      list[#list + 1] = address(recipient.address)
    end
    if recipient.deliver ~= false then
      local target = recipient.mailbox_id or recipient.address.id
      load_inbox(target)
      if recipient.copy then add_delivery(target, "sent", 1)
      else add_delivery(target, recipient.role, 0, inline_instance(target, recipient.address)) end
    end
  end
  local envelope = {id=id, mail_version=3, from=address(from), to=to, cc=cc, subject=fields.subject,
    created_at=fields.created_at or os.date("!%Y-%m-%dT%H:%M:%SZ"), in_reply_to=fields.in_reply_to,
    references=fields.references, forward_of=fields.forward_of, thread_scope=fields.thread_scope,
    thread_view=fields.thread_view, content_type=object.content_type,
    body={object_id=object.id, bytes=object.bytes, content_type=object.content_type}}
  local json = remuda.json.encode(envelope)
  local function write_files()
    local prepared, err = prepare_storage()
    local write = fields.receipt and write_same_or_new or function(path, content) return write_atomic(path, content, true) end
    if prepared then prepared, err = write(disk.objects .. object.id, text) end
    if prepared then prepared, err = write(disk.messages .. id .. ".json", json) end
    return prepared, err
  end
  if not fields.verify_delivery then
    local prepared, err = write_files()
    if not prepared then return nil, err end
  end
  local wrote, why = simple.store.deliver_logical(simple.db, file_component(from.id),
    id, json, text, delivered_to, request, fields, fields.verify_delivery and write_files or nil)
  if not wrote then return nil, why end
  for _, delivery in ipairs(delivered_to) do
    if delivery.read == 0 then trace_inline_storage(id, delivery.recipient, delivery.inline_instance) end
  end
  bus.messages[id], bus.objects[object.id] = envelope, object
  if local_sent then mark_delivered(from.id, id) end
  for _, recipient in ipairs(recipients) do
    if recipient.deliver ~= false then
      local target = recipient.mailbox_id or recipient.address.id
      if not recipient.copy then
        local unread = mailbox(target)
        unread[#unread + 1] = id
      end
      mark_delivered(target, id)
    end
  end
  return envelope
end

local function cache_read(name, id)
  if bus.mail_read[name] then bus.mail_read[name][id] = true end
  local unread = mailbox(name)
  for i, message in ipairs(unread) do
    if message == id then table.remove(unread, i); break end
  end
end

local function operator_read(name, id, receipt)
  local simple = assert(config.simple)
  local who = file_component(name)
  local wrote, err
  if receipt then
    wrote, err = simple.store.mark_peer_read(simple.db, who, id, new_message_id())
  else
    wrote, err = simple.store.mark_read(simple.db, who, id, false)
  end
  if not wrote then return nil, err end
  cache_read(name, id)
  return true
end

local function operator_read_thread(name, thread, through_seq)
  local simple = assert(config.simple)
  local count, err = simple.store.mark_thread_read(simple.db, file_component(name), thread, through_seq)
  if not count then return nil, err end
  if count > 0 then
    -- Reload this mailbox's unread caches lazily from the committed rows.
    bus.mail_loaded[name], bus.mail_read[name] = nil, nil
    bus.inboxes[name], bus.mail_unreadable[name] = nil, nil
  end
  return true
end

local inline_ready = false
local function inline_store()
  local simple = config.simple
  if not simple then error("ready delivery requires the SQLite inbox. Next: remuda butler inbox", 0) end
  if not inline_ready then
    local ok, err = simple.store.prepare_inline_attempts(simple.db)
    if not ok then error("cannot prepare ready delivery: " .. tostring(err), 0) end
    inline_ready = true
  end
  return simple.store, simple.db
end

local function inline_candidates(name)
  local store, db = inline_store()
  return store.inline_candidates(db, file_component(name))
end

local function reserve_inline(name, id, instance, token, digest, message)
  local store, db = inline_store()
  return store.reserve_inline(db, file_component(name), id, instance, token, digest, supports_read_receipt(message))
end

local function decode_recipient(row)
  row.recipient = row.recipient:gsub('%x%x', function(hex) return string.char(tonumber(hex, 16)) end)
end

local function recover_inline_pty(after)
  if not config.simple then return {} end
  local store, db = inline_store()
  local rows, err = store.recover_inline_pty(db, after)
  if rows then for _, row in ipairs(rows) do decode_recipient(row) end end
  return rows, err
end

local function set_inline_recheck(token, previous, due)
  local store, db = inline_store()
  return store.set_inline_recheck(db, token, previous, due)
end

local function record_inline_pty(attempt, session)
  local store, db = inline_store()
  return store.record_inline_pty(db, attempt, session)
end

local function clear_inline_pty(attempt)
  local store, db = inline_store()
  return store.clear_inline_pty(db, attempt)
end

local function inline_offers(limit, pending, now)
  if not config.simple then return {} end
  local store, db = inline_store()
  local excluded = remuda.json.array({})
  for recipient in pairs(pending or {}) do
    excluded[#excluded + 1] = file_component(recipient)
  end
  local rows, err = store.inline_offers(db, limit, remuda.json.encode(excluded), now)
  if not rows then return nil, err end
  for _, row in ipairs(rows) do decode_recipient(row) end
  return rows
end

local function inline_offer_pending(name, id)
  if not config.simple then return false end
  local store, db = inline_store()
  return store.inline_offer_pending(db, file_component(name), id)
end

local function finish_inline_refusal(job, reason, token)
  local store, db = inline_store()
  return store.finish_inline_refusal(db, file_component(job.recipient), job, reason, token)
end

local function claim_inline_offer(name, id, instance, token, digest, message)
  local store, db = inline_store()
  return store.claim_inline_offer(db, file_component(name), id, instance, token, digest,
    supports_read_receipt(message))
end

local function inline_attempt(name, token)
  local store, db = inline_store()
  return store.inline_attempt(db, file_component(name), token)
end

local function inline_reserved(name, id)
  if not config.simple then return false end
  local store, db = inline_store()
  return store.inline_reserved(db, file_component(name), id)
end

local function defer_inline_offer(job, token, due_at)
  local store, db = inline_store()
  return store.defer_inline_offer(db, file_component(job.recipient), job, token, due_at)
end

local function complete_inline_unread(name, token, outcome)
  local store, db = inline_store()
  return store.complete_inline_unread(db, file_component(name), token, outcome)
end

local function confirm_inline(name, token, attempt, outcome)
  local store, db = inline_store()
  local receipt_id = attempt.receipt == 1 and new_message_id() or nil
  local ok, err = store.confirm_inline(db, file_component(name), token, attempt, receipt_id, outcome)
  if not ok then return nil, err end
  cache_read(name, attempt.message_id)
  return true
end

local function inline_delivery_status(recipient, id, host, sender)
  if not config.simple then return end
  local store, db = inline_store()
  local value, err = store.inline_delivery_status(db, file_component(recipient), id, host, sender)
  if err then error('cannot read mail delivery status: ' .. tostring(err), 0) end
  return value
end

local INPUT_STATUS = {
  waiting = 'input queued', retry = 'input retry scheduled',
  queued = 'accepted by the agent input queue', submitted = 'input submitted',
  preview = 'preview presented', presented = 'input presented',
  unconfirmed = 'input outcome unconfirmed', unavailable = 'input result unavailable',
  inbox_only = 'automatic input status unavailable',
}

local INLINE_REFUSAL = {
  no_route = 'no automatic input route was available',
  session_unavailable = 'the selected session became unavailable',
  message_format = 'the message needs to be opened from the Inbox',
  retry_exhausted = 'no input was written (retry limit reached)',
  host_inline_unsupported = 'the session host does not support guarded input',
  host_prepare_exhausted = 'no input was written (retry limit reached after the session host refused preparation)',
  not_written = 'input was refused before writing',
}

local function format_delivery_status(state, id)
  if type(state) ~= 'table' or (state.is_read ~= 0 and state.is_read ~= 1) then return end
  local input = INPUT_STATUS[state.input]
  if not input then return end
  if state.input == 'inbox_only' then input = INLINE_REFUSAL[state.inline_refusal] or input end
  local result = 'Inbox stored; ' .. input .. '; ' .. (state.is_read == 1 and 'marked read' or 'unread')
  if id and state.is_read == 0 and (state.input == 'inbox_only' or state.input == 'unconfirmed') then
    result = result .. '. Recipient can open the original: remuda butler inbox ' .. id
  end
  return result
end

local function local_delivery_status(id, sender)
  if not config.simple then return end
  local row, err = config.simple.store.logical_message(config.simple.db, id)
  if err then error('cannot read sent mail: ' .. tostring(err), 0) end
  local message = row and remuda.json.decode(row.envelope) or find_message(id)
  if not message or not message.from or message.from.host ~= 'local' or message.from.id ~= sender then return end
  local lines = {}
  for _, recipients in ipairs({message.to or {}, message.cc or {}}) do
    for _, recipient in ipairs(recipients) do
      if recipient.host == 'local' and type(recipient.id) == 'string' and recipient.id ~= '' then
        local state = inline_delivery_status(recipient.id, id, 'local', sender)
        if state then
          lines[#lines + 1] = (recipient.alias or recipient.session or recipient.id) .. ': '
            .. format_delivery_status(state, id)
        end
      end
    end
  end
  if #lines > 0 then return id .. '\n' .. table.concat(lines, '\n') end
end

local function report_delivery(id, sender)
  return local_delivery_status(id, sender) or remuda._butler_peer_outbox.report(id, sender)
end

-- Accept an ordinary delivery into the recipient's mailbox. The caller owns
-- routing and may request notification only after this returns a message.
local function accept_delivery(delivery)
  return queue(delivery.from, delivery.to, delivery.text, delivery.subject,
    delivery.in_reply_to, delivery.references, delivery.matrix, nil,
    { input_target = delivery.input_target }, delivery.operator_request, delivery.keep_sender_copy)
end

local function queue_task(from, to, text, subject)
  return queue(from, to, text, subject, nil, nil, nil, nil, nil, nil, true)
end

remuda._butler_mail = { mailbox = mailbox, queue = queue, accept_delivery = accept_delivery, reply = reply, forward = forward, forward_delivery = deliver_forward, inbox = inbox, unread = unread_count, append = append,
  render_message = render_message, cache_read = cache_read, supports_read_receipt = supports_read_receipt,
  queue_task = queue_task, reply_context = reply_context, read_replied_message = read_replied_message,
  mailbox_key = file_component, operator_page = operator_page, operator_topics = operator_topics, operator_message = operator_message,
  operator_reply_events = operator_reply_events,
  tunnel_event_page = tunnel_event_page,
  operator_resolved_replies = operator_resolved_replies,
  operator_read = operator_read, operator_read_thread = operator_read_thread,
  inline_candidates = inline_candidates, reserve_inline = reserve_inline,
  inline_offers = inline_offers, inline_offer_pending = inline_offer_pending,
  finish_inline_refusal = finish_inline_refusal, claim_inline_offer = claim_inline_offer,
  record_inline_pty = record_inline_pty, recover_inline_pty = recover_inline_pty,
  set_inline_recheck = set_inline_recheck, clear_inline_pty = clear_inline_pty,
  inline_attempt = inline_attempt, confirm_inline = confirm_inline,
  inline_reserved = inline_reserved, defer_inline_offer = defer_inline_offer,
  complete_inline_unread = complete_inline_unread,
  inline_delivery_status = inline_delivery_status, local_delivery_status = local_delivery_status,
  format_delivery_status = format_delivery_status, report_delivery = report_delivery,
  operator_request = operator_request,
  has_tunnel_receipt = has_tunnel_receipt,
  peer_delivery = peer_delivery, stage_peer_outbox = stage_peer_outbox, storage_key = file_component,
  queue_logical = queue_logical,
  recipient_states = recipient_states,
  queue_peer = function(from, to, request, references, peer)
    return queue(from, to, request.text, request.subject, request.in_reply_to, references, nil, nil,
      { id = request.id, created_at = request.created_at, peer = peer })
  end,
  -- Local, idempotent receipt delivery. The caller supplies a deterministic
  -- message ID and the original message ID stored as structured `receipt_of`.
  queue_cluster = function(from, to, text, receipt_of, stable_id, created_at)
    local subject = receipt_of and "Read receipt" or "Cluster message"
    return queue(from, to, text, subject, nil, nil, nil, receipt_of,
      { id = stable_id, created_at = created_at })
  end,
  new_message_id = new_message_id,
  queue_receipt = function(from, to, text, subject, receipt_of, stable_id, created_at)
    return queue(from, to, text, subject, nil, nil, nil, receipt_of,
      { id = stable_id, created_at = created_at })
  end,
  matrix_header = matrix_header, matrix_target = matrix_target,
  matrix_thread_target = matrix_thread_target,
  matrix_body_mark = MATRIX_BODY_MARK,
  find_message = find_message, is_unread = is_unread, migrate_legacy = migrate_legacy }
