-- One-time import of legacy inbox logs and their message files.
-- The caller owns the database connection and decides when to switch readers.
local M = {}
local PENDING_THREAD_PHASE = "json_extract(state, '$.phase') IN ('probing', 'binding')"

local function checked(db, method, sql, args)
  local result, err = db[method](db, sql, args or {})
  if result == nil then error(tostring(err or 'sqlite operation failed'), 0) end
  return result
end

-- Only static schema names and declarations from this module are supplied.
local function ensure_columns(db, table_name, definitions)
  local existing = {}
  for _, column in ipairs(checked(db, 'query', 'PRAGMA table_info(' .. table_name .. ')')) do
    existing[column.name] = true
  end
  for _, definition in ipairs(definitions) do
    if not existing[definition[1]] then
      checked(db, 'exec', 'ALTER TABLE ' .. table_name .. ' ADD COLUMN '
        .. definition[1] .. ' ' .. definition[2])
    end
  end
end

local function read_file(path, optional)
  local f, err, code = io.open(path, 'rb')
  if not f then
    if optional and (code == 2 or tostring(err):find('No such file', 1, true)) then return '' end
    error('cannot read ' .. path .. ': ' .. tostring(err), 0)
  end
  local data = assert(f:read('*a'))
  f:close()
  return data
end

local function safe_component(value)
  return type(value) == 'string' and value ~= '' and not value:find('[/\\]')
    and not value:find('..', 1, true)
end

local function insert_legacy(db, root, recipient, line, read, json)
  local delivery = assert(json.decode(line), 'invalid inbox JSON')
  local id = delivery.message_id
  assert(safe_component(id), 'invalid message ID')
  local envelope = read_file(root .. '/messages/' .. id .. '.json')
  local message = assert(json.decode(envelope), 'invalid message envelope')
  local object_id = message.body and message.body.object_id
  assert(safe_component(object_id), 'invalid object ID')
  local body = read_file(root .. '/objects/' .. object_id)
  local note_id = delivery.resent and delivery.resent.note_object_id
  local note
  if note_id then
    assert(safe_component(note_id), 'invalid note object ID')
    note = read_file(root .. '/objects/' .. note_id)
  end
  checked(db, 'exec', [[INSERT OR IGNORE INTO simple_inbox
    (recipient, message_id, envelope, body, delivery, note, is_read)
    VALUES (?, ?, ?, ?, ?, ?, ?)]], {recipient, id, envelope, body, line, note or "", read[id] and 1 or 0})
end

-- New multi-recipient messages share one immutable payload. Existing rows
-- continue to carry their payload inline, so historic mail needs no backfill.
function M.prepare_logical(db)
  ensure_columns(db, 'simple_inbox', {{'inline_refusal', 'TEXT'}})
  checked(db, 'exec', [[CREATE INDEX IF NOT EXISTS simple_inbox_recipient_seq
    ON simple_inbox (recipient, seq)]])
  checked(db, 'exec', [[CREATE TABLE IF NOT EXISTS simple_messages (
    message_id TEXT PRIMARY KEY, envelope TEXT NOT NULL, body TEXT NOT NULL)]])
  checked(db, 'exec', [[CREATE VIEW IF NOT EXISTS readable_inbox AS
    SELECT i.seq, i.recipient, i.message_id,
      COALESCE(m.envelope, i.envelope) AS envelope, COALESCE(m.body, i.body) AS body,
      i.delivery, i.note, i.is_read
    FROM simple_inbox i LEFT JOIN simple_messages m ON m.message_id = i.message_id]])
  checked(db, 'exec', [[CREATE TABLE IF NOT EXISTS peer_group_outbox (
    message_id TEXT NOT NULL, node TEXT NOT NULL, payload TEXT NOT NULL, ack TEXT,
    next_attempt INTEGER NOT NULL DEFAULT 0, attempts INTEGER NOT NULL DEFAULT 0,
    PRIMARY KEY (message_id, node), FOREIGN KEY (message_id) REFERENCES simple_messages(message_id))]])
  checked(db, 'exec', [[CREATE INDEX IF NOT EXISTS peer_group_outbox_due
    ON peer_group_outbox (next_attempt) WHERE ack IS NULL]])
  checked(db, 'exec', [[CREATE TABLE IF NOT EXISTS peer_group_receipts (
    source TEXT NOT NULL, message_id TEXT NOT NULL, metadata TEXT NOT NULL, ack TEXT NOT NULL,
    PRIMARY KEY (source, message_id), FOREIGN KEY (message_id) REFERENCES simple_messages(message_id))]])
  checked(db, 'exec', [[CREATE TABLE IF NOT EXISTS managed_threads (
    scope TEXT PRIMARY KEY NOT NULL, revision INTEGER NOT NULL CHECK (revision > 0),
    state TEXT NOT NULL CHECK (json_valid(state)))]])
  checked(db, 'exec', 'CREATE INDEX IF NOT EXISTS managed_threads_pending ON managed_threads (scope) WHERE '
    .. PENDING_THREAD_PHASE)
  checked(db, 'exec', [[CREATE TABLE IF NOT EXISTS managed_thread_removals (
    owner TEXT NOT NULL, request_id TEXT NOT NULL, scope TEXT NOT NULL, intent TEXT NOT NULL,
    revision INTEGER NOT NULL, PRIMARY KEY (owner, request_id),
    FOREIGN KEY (scope) REFERENCES managed_threads(scope))]])
  checked(db, 'exec', [[CREATE TABLE IF NOT EXISTS peer_thread_command_outbox (
    id TEXT PRIMARY KEY NOT NULL, node TEXT NOT NULL, payload TEXT NOT NULL,
    status TEXT CHECK (status IN ('accepted', 'rejected')),
    next_attempt INTEGER NOT NULL DEFAULT 0, attempts INTEGER NOT NULL DEFAULT 0)]])
  checked(db, 'exec', [[CREATE INDEX IF NOT EXISTS peer_thread_command_due
    ON peer_thread_command_outbox (next_attempt) WHERE status IS NULL]])
  checked(db, 'exec', [[CREATE TABLE IF NOT EXISTS peer_thread_command_requests (
    actor TEXT NOT NULL, request_id TEXT NOT NULL, intent_digest TEXT NOT NULL,
    command_id TEXT NOT NULL UNIQUE, PRIMARY KEY (actor, request_id),
    FOREIGN KEY (command_id) REFERENCES peer_thread_command_outbox(id))]])
  checked(db, 'exec', [[CREATE TABLE IF NOT EXISTS peer_thread_command_receipts (
    source TEXT NOT NULL, message_id TEXT NOT NULL, metadata TEXT NOT NULL,
    PRIMARY KEY (source, message_id), FOREIGN KEY (message_id) REFERENCES simple_messages(message_id))]])
  checked(db, 'exec', [[CREATE TABLE IF NOT EXISTS inline_mail_pending (
    recipient TEXT NOT NULL, message_id TEXT NOT NULL,
    instance_id TEXT NOT NULL CHECK (instance_id <> ''),
    retry_count INTEGER NOT NULL DEFAULT 0, due_at INTEGER NOT NULL DEFAULT 0,
    PRIMARY KEY (recipient, message_id),
    FOREIGN KEY (recipient, message_id) REFERENCES simple_inbox (recipient, message_id))]])
  ensure_columns(db, 'inline_mail_pending', {
    {'retry_count', 'INTEGER NOT NULL DEFAULT 0'}, {'due_at', 'INTEGER NOT NULL DEFAULT 0'},
  })
end

-- The inbox directory uses hex-encoded recipient names. Import all logs once;
-- the SQLite transaction commits both the data and the completion marker.
function M.import(db, root, filenames, json)
  local ok, result = pcall(function()
    checked(db, 'exec', 'BEGIN IMMEDIATE')
    checked(db, 'exec', [[CREATE TABLE IF NOT EXISTS simple_inbox (
      seq INTEGER PRIMARY KEY AUTOINCREMENT, recipient TEXT NOT NULL,
      message_id TEXT NOT NULL, envelope TEXT NOT NULL, body TEXT NOT NULL,
      delivery TEXT NOT NULL, note TEXT, is_read INTEGER NOT NULL DEFAULT 0,
      UNIQUE(recipient, message_id))]])
    checked(db, 'exec', 'CREATE TABLE IF NOT EXISTS simple_inbox_meta (key TEXT PRIMARY KEY)')
    M.prepare_logical(db)
    local done = checked(db, 'query', "SELECT key FROM simple_inbox_meta WHERE key = 'imported'")
    if #done == 0 then
      for _, filename in ipairs(filenames) do
        local recipient = filename:match('^([0-9a-f]+)%.jsonl$')
        if recipient then
          local reads = read_file(root .. '/read/' .. filename, true)
          local read = {}; for id in reads:gmatch('[^\r\n]+') do read[id] = true end
          local deliveries = read_file(root .. '/inboxes/' .. filename)
          for line in deliveries:gmatch('[^\r\n]+') do
            insert_legacy(db, root, recipient, line, read, json)
          end
        end
      end
      checked(db, 'exec', "INSERT INTO simple_inbox_meta (key) VALUES ('imported')")
    end
    checked(db, 'exec', 'COMMIT')
    return true
  end)
  if ok then return result end
  pcall(db.exec, db, 'ROLLBACK')
  return nil, tostring(result)
end

function M.unread(db, recipient)
  return db:query('SELECT message_id, envelope, body, delivery, note FROM readable_inbox WHERE recipient = ? AND is_read = 0 ORDER BY seq', {recipient})
end

local function deliver_rows(db, recipient, id, envelope, body, delivery, note, sender_copy)
  if sender_copy and sender_copy ~= recipient then
    -- The operator's sent copy and the member's unread delivery share one commit.
    return db:exec([[INSERT INTO simple_inbox
      (recipient, message_id, envelope, body, delivery, note, is_read)
      VALUES (?1, ?2, ?3, ?4, ?5, ?6, 0), (?7, ?2, ?3, ?4, ?5, ?6, 1)]],
      {recipient, id, envelope, body, delivery, note or '', sender_copy})
  end
  return db:exec([[INSERT INTO simple_inbox
    (recipient, message_id, envelope, body, delivery, note, is_read)
    VALUES (?, ?, ?, ?, ?, ?, 0)]], {recipient, id, envelope, body, delivery, note or ''})
end

function M.prepare_operator_requests(db)
  return db:exec([[CREATE TABLE IF NOT EXISTS operator_requests (
    owner TEXT NOT NULL, request_id TEXT NOT NULL, metadata TEXT NOT NULL,
    message_id TEXT NOT NULL, PRIMARY KEY (owner, request_id),
    FOREIGN KEY (owner, message_id) REFERENCES simple_inbox (recipient, message_id)
  )]], {})
end

function M.operator_request(db, owner, request_id)
  -- Body bytes are already in the committed sent copy; keep only the other
  -- request fields in the ledger to compare every caller-supplied field.
  local rows, err = db:query([[SELECT requests.metadata, requests.message_id, sent.body
    FROM operator_requests AS requests LEFT JOIN readable_inbox AS sent
      ON sent.recipient = requests.owner AND sent.message_id = requests.message_id
    WHERE requests.owner = ? AND requests.request_id = ?]], {owner, request_id})
  if not rows then return nil, err end
  return rows[1]
end

-- A tunnel task is admitted by the receipt committed with its sent copy.
function M.has_tunnel_receipt(db, owner, id)
  local rows, err = db:query([[SELECT 1 AS committed FROM operator_requests
    WHERE owner = ? AND message_id = ? AND request_id GLOB 'butler_mcp_*' LIMIT 1]], {owner, id})
  if not rows then return nil, err end
  return rows[1] ~= nil
end

local function transaction(db, work)
  local begun, err = db:exec('BEGIN IMMEDIATE', {})
  if not begun then return nil, err end
  local ok, failure = pcall(function()
    work()
    checked(db, 'exec', 'COMMIT')
  end)
  if not ok then
    pcall(db.exec, db, 'ROLLBACK', {})
    return nil, failure
  end
  return true
end

function M.managed_thread(db, scope)
  local rows, err = db:query('SELECT revision, state FROM managed_threads WHERE scope = ?', {scope})
  if not rows then return nil, err end
  return rows[1]
end

function M.pending_managed_threads(db, limit, after_scope)
  local sql = 'SELECT scope, revision, state FROM managed_threads WHERE ' .. PENDING_THREAD_PHASE
  if after_scope then
    return db:query(sql .. ' AND scope > ? ORDER BY scope LIMIT ?', {after_scope, limit})
  end
  return db:query(sql .. ' ORDER BY scope LIMIT ?', {limit})
end

local function save_managed_thread(db, head)
  local changed
  if head.previous_revision == 0 then
    changed = checked(db, 'exec', [[INSERT INTO managed_threads (scope, revision, state)
      VALUES (?, 1, ?) ON CONFLICT(scope) DO NOTHING]], {head.scope, head.state})
  else
    changed = checked(db, 'exec', [[UPDATE managed_threads SET revision = revision + 1, state = ?
      WHERE scope = ? AND revision = ?]], {head.state, head.scope, head.previous_revision})
  end
  if changed ~= 1 then error('managed thread revision changed', 0) end
end

-- A command remains invisible to the mailbox until its authority commits mail.
function M.enqueue_thread_command(db, id, node, payload, request)
  local insert = 'INSERT INTO peer_thread_command_outbox (id, node, payload) VALUES (?, ?, ?)'
  local params = {id, node, payload}
  if not request then return db:exec(insert, params) end
  local effective_id, status
  local ok, err = transaction(db, function()
    local rows = checked(db, 'query', [[SELECT jobs.id, jobs.node, jobs.status, requests.intent_digest
      FROM peer_thread_command_requests AS requests
      JOIN peer_thread_command_outbox AS jobs ON jobs.id = requests.command_id
      WHERE requests.actor = ? AND requests.request_id = ?]], {request.actor, request.id})
    local previous = rows[1]
    if previous then
      if previous.intent_digest ~= request.digest or previous.node ~= node then
        error('thread command request ID already has different content', 0)
      end
      effective_id, status = previous.id, previous.status or 'pending'
      return
    end
    checked(db, 'exec', insert, params)
    checked(db, 'exec', [[INSERT INTO peer_thread_command_requests (actor, request_id, intent_digest, command_id)
      VALUES (?, ?, ?, ?)]], {request.actor, request.id, request.digest, id})
    effective_id, status = id, 'pending'
  end)
  if not ok then return nil, err end
  return effective_id, status
end

-- Standalone membership changes use the same compare-and-set as mail commits.
function M.update_managed_thread(db, head, commands)
  return transaction(db, function()
    save_managed_thread(db, head)
    for _, command in ipairs(commands or {}) do
      local wrote, err = M.enqueue_thread_command(db, command.id, command.node, command.payload)
      if not wrote then error(err, 0) end
    end
  end)
end

function M.managed_thread_removal(db, owner, request_id)
  local rows, err = db:query([[SELECT scope, intent, revision FROM managed_thread_removals
    WHERE owner = ? AND request_id = ?]], {owner, request_id})
  if not rows then return nil, err end
  return rows[1]
end

function M.commit_managed_thread_removal(db, owner, request_id, intent, verify)
  return transaction(db, function()
    local head = verify()
    save_managed_thread(db, head)
    checked(db, 'exec', [[INSERT INTO managed_thread_removals (owner, request_id, scope, intent, revision)
      VALUES (?, ?, ?, ?, ?)]], {owner, request_id, head.scope, intent, head.previous_revision + 1})
  end)
end

local function stage_inline_offer(db, recipient, id, instance)
  if instance == nil then return end
  local staged = checked(db, 'exec', [[INSERT INTO inline_mail_pending
    (recipient, message_id, instance_id)
    SELECT recipient, message_id, ? FROM simple_inbox
    WHERE recipient = ? AND message_id = ? AND is_read = 0]], {instance, recipient, id})
  if staged ~= 1 then error('inline offer requires an unread recipient row', 0) end
end

function M.deliver(db, recipient, id, envelope, body, delivery, note, sender_copy, inline_instance)
  if inline_instance == nil then
    return deliver_rows(db, recipient, id, envelope, body, delivery, note, sender_copy)
  end
  local wrote
  local ok, err = transaction(db, function()
    local why
    wrote, why = deliver_rows(db, recipient, id, envelope, body, delivery, note, sender_copy)
    if not wrote then error(why, 0) end
    stage_inline_offer(db, recipient, id, inline_instance)
  end)
  if not ok then return nil, err end
  return wrote
end

local function deliver_recorded(db, recipient, id, envelope, body, delivery, sender, record, inline_instance)
  return transaction(db, function()
    local wrote, why = deliver_rows(db, recipient, id, envelope, body, delivery, nil, sender)
    if not wrote then error(why, 0) end
    record()
    stage_inline_offer(db, recipient, id, inline_instance)
  end)
end

local function record_operator_request(db, sender, id, request)
  checked(db, 'exec', [[INSERT INTO operator_requests (owner, request_id, metadata, message_id)
    VALUES (?, ?, ?, ?)]], {sender, request.id, request.metadata, id})
end

function M.deliver_logical(db, sender, id, envelope, body, deliveries, request, group, write_files)
  return transaction(db, function()
    if group.verify_delivery then group.verify_delivery() end
    checked(db, 'exec', 'INSERT INTO simple_messages (message_id, envelope, body) VALUES (?, ?, ?)',
      {id, envelope, body})
    for _, delivery in ipairs(deliveries) do
      checked(db, 'exec', [[INSERT INTO simple_inbox (recipient, message_id, envelope, body, delivery, is_read)
        VALUES (?, ?, '', '', ?, ?)]], {delivery.recipient, id, delivery.metadata, delivery.read})
      stage_inline_offer(db, delivery.recipient, id, delivery.inline_instance)
    end
    if request then record_operator_request(db, sender, id, request) end
    for _, job in ipairs(group.jobs or {}) do
      checked(db, 'exec', 'INSERT INTO peer_group_outbox (message_id, node, payload) VALUES (?, ?, ?)',
        {id, job.node, job.payload})
    end
    if group.receipt then
      local receipt = group.receipt
      checked(db, 'exec', [[INSERT INTO peer_group_receipts (source, message_id, metadata, ack)
        VALUES (?, ?, ?, ?)]], {receipt.source, id, receipt.metadata, receipt.ack})
    end
    if group.thread_command_receipt then
      local receipt = group.thread_command_receipt
      checked(db, 'exec', [[INSERT INTO peer_thread_command_receipts (source, message_id, metadata)
        VALUES (?, ?, ?)]], {receipt.source, id, receipt.metadata})
    end
    if group.thread_head then save_managed_thread(db, group.thread_head) end
    if write_files then
      local ok, err = write_files()
      if not ok then error(err, 0) end
    end
  end)
end

function M.due_thread_commands(db, now, limit)
  return db:query([[SELECT id, node, payload, attempts FROM peer_thread_command_outbox
    WHERE status IS NULL AND next_attempt <= ? ORDER BY next_attempt, rowid LIMIT ?]], {now, limit})
end

function M.finish_thread_command(db, id, status, next_attempt)
  if status ~= nil then
    return db:exec([[UPDATE peer_thread_command_outbox SET status = ?, payload = ''
      WHERE id = ? AND status IS NULL]], {status, id})
  end
  return db:exec([[UPDATE peer_thread_command_outbox SET next_attempt = ?, attempts = attempts + 1
    WHERE id = ? AND status IS NULL]], {next_attempt, id})
end

function M.thread_command_status(db, id)
  local rows, err = db:query([[SELECT COALESCE(status, 'pending') AS status
    FROM peer_thread_command_outbox WHERE id = ?]], {id})
  if not rows then return nil, err end
  return rows[1] and rows[1].status
end

function M.thread_command_receipt(db, source, id)
  local rows, err = db:query([[SELECT r.metadata, m.body FROM peer_thread_command_receipts r
    JOIN simple_messages m ON r.message_id = m.message_id WHERE r.source = ? AND r.message_id = ?]], {source, id})
  if not rows then return nil, err end
  return rows[1]
end

function M.peer_group_receipt(db, source, id)
  local rows, err = db:query([[SELECT r.metadata, r.ack, m.body FROM peer_group_receipts r
    JOIN simple_messages m ON r.message_id = m.message_id WHERE r.source = ? AND r.message_id = ?]], {source, id})
  if not rows then return nil, err end
  return rows[1]
end

function M.due_peer_groups(db, now, limit)
  return db:query([[SELECT message_id, node, payload, attempts FROM peer_group_outbox
    WHERE ack IS NULL AND next_attempt <= ? ORDER BY next_attempt, rowid LIMIT ?]], {now, limit})
end

function M.finish_peer_group(db, id, node, ack, next_attempt)
  if ack then
    return db:exec([[UPDATE peer_group_outbox SET ack = ?, payload = ''
      WHERE message_id = ? AND node = ? AND ack IS NULL]], {ack, id, node})
  end
  return db:exec([[UPDATE peer_group_outbox SET next_attempt = ?, attempts = attempts + 1
    WHERE message_id = ? AND node = ? AND ack IS NULL]], {next_attempt, id, node})
end

function M.peer_group_outcomes(db, id)
  return db:query('SELECT node, ack FROM peer_group_outbox WHERE message_id = ?', {id})
end

function M.deliver_operator_request(db, recipient, id, envelope, body, delivery, sender, request, inline_instance)
  return deliver_recorded(db, recipient, id, envelope, body, delivery, sender, function()
    record_operator_request(db, sender, id, request)
  end, inline_instance)
end

function M.prepare_peer_outbox(db)
  return transaction(db, function()
    checked(db, 'exec', [[CREATE TABLE IF NOT EXISTS peer_inbox_outbox (
      message_id TEXT PRIMARY KEY, sender TEXT NOT NULL, node TEXT NOT NULL, payload TEXT NOT NULL,
      next_attempt INTEGER NOT NULL DEFAULT 0, attempts INTEGER NOT NULL DEFAULT 0, recipient_id TEXT,
      FOREIGN KEY (sender, message_id) REFERENCES simple_inbox (recipient, message_id)
    )]])
    ensure_columns(db, 'peer_inbox_outbox', {{'rejection', 'TEXT'}})
    checked(db, 'exec', [[CREATE INDEX IF NOT EXISTS peer_inbox_outbox_due
      ON peer_inbox_outbox (next_attempt) WHERE recipient_id IS NULL]])
    checked(db, 'exec', [[CREATE INDEX IF NOT EXISTS peer_inbox_outbox_sender_due
      ON peer_inbox_outbox (sender, node) WHERE recipient_id IS NULL AND rejection IS NULL]])
  end)
end

function M.stage_peer_outbox(db, sender, id, envelope, body, delivery, node, payload, request)
  return transaction(db, function()
    checked(db, 'exec', [[INSERT INTO simple_inbox (recipient, message_id, envelope, body, delivery, is_read)
      VALUES (?, ?, ?, ?, ?, 1)]], {sender, id, envelope, body, delivery})
    checked(db, 'exec', [[INSERT INTO peer_inbox_outbox (message_id, sender, node, payload)
      VALUES (?, ?, ?, ?)]], {id, sender, node, payload})
    if request then record_operator_request(db, sender, id, request) end
  end)
end

function M.due_peer_outbox(db, now, limit)
  -- Multiple requests to one exact recipient can be accepted out of order
  -- on the network. Wait for the head's Inbox acknowledgement, even if it
  -- is backing off, without holding requests to other recipients.
  return db:query([[SELECT item.message_id, item.node, item.payload, item.attempts
    FROM peer_inbox_outbox AS item
    WHERE item.recipient_id IS NULL AND item.rejection IS NULL AND item.next_attempt <= ?
      AND NOT EXISTS (
        SELECT 1 FROM peer_inbox_outbox AS prior
        WHERE prior.sender = item.sender AND prior.node = item.node AND prior.rowid < item.rowid
          AND prior.recipient_id IS NULL AND prior.rejection IS NULL
          AND json_extract(prior.payload, '$.to.kind') = json_extract(item.payload, '$.to.kind')
          AND COALESCE(json_extract(prior.payload, '$.to.instance_id'), json_extract(prior.payload, '$.to.id'))
            = COALESCE(json_extract(item.payload, '$.to.instance_id'), json_extract(item.payload, '$.to.id')))
    ORDER BY item.next_attempt, item.rowid LIMIT ?]], {now, limit})
end

function M.peer_outbox_outcome(db, id, sender)
  local rows, err = db:query([[SELECT node, recipient_id, rejection FROM peer_inbox_outbox
    WHERE message_id = ?1 AND (?2 = '' OR sender = ?2)]], {id, sender or ''})
  if not rows then return nil, err end
  return rows[1]
end

function M.peer_has_read_receipt(db, sender, id, host, recipient_id)
  local rows, err = db:query([[SELECT 1 FROM readable_inbox
    WHERE recipient = ? AND json_extract(envelope, '$.receipt_of') = ?
      AND json_extract(envelope, '$.from.host') = ?
      AND json_extract(envelope, '$.from.id') = ? LIMIT 1]], {sender, id, host, recipient_id})
  if not rows then return nil, err end
  return rows[1] ~= nil
end

function M.reject_peer_outbox(db, id, reason)
  -- An older reader of this DB must not retry a final rejection either.
  return db:exec([[UPDATE peer_inbox_outbox SET rejection = ?, next_attempt = 9223372036854775807
    WHERE message_id = ? AND recipient_id IS NULL AND rejection IS NULL]], {reason, id})
end

function M.accept_peer_outbox(db, id, recipient_id)
  return db:exec([[UPDATE peer_inbox_outbox SET recipient_id = ?, payload = ''
    WHERE message_id = ? AND recipient_id IS NULL]], {recipient_id, id})
end

function M.retry_peer_outbox(db, id, next_attempt)
  return db:exec([[UPDATE peer_inbox_outbox SET next_attempt = ?, attempts = attempts + 1
    WHERE message_id = ? AND recipient_id IS NULL]], {next_attempt, id})
end

function M.prepare_peer_deliveries(db)
  return db:exec([[CREATE TABLE IF NOT EXISTS peer_inbox_deliveries (
    source TEXT NOT NULL, message_id TEXT NOT NULL, recipient TEXT NOT NULL,
    recipient_id TEXT NOT NULL, metadata TEXT NOT NULL, PRIMARY KEY (source, message_id),
    FOREIGN KEY (recipient, message_id) REFERENCES simple_inbox (recipient, message_id)
  )]], {})
end

function M.peer_delivery(db, source, id)
  local rows, err = db:query([[SELECT receipt.recipient_id, receipt.metadata, target.body
    FROM peer_inbox_deliveries AS receipt LEFT JOIN simple_inbox AS target
      ON target.recipient = receipt.recipient AND target.message_id = receipt.message_id
    WHERE receipt.source = ? AND receipt.message_id = ?]], {source, id})
  if not rows then return nil, err end
  return rows[1]
end

function M.deliver_peer(db, recipient, id, envelope, body, delivery, peer, inline_instance)
  return deliver_recorded(db, recipient, id, envelope, body, delivery, nil, function()
    checked(db, 'exec', [[INSERT INTO peer_inbox_deliveries (source, message_id, recipient, recipient_id, metadata)
      VALUES (?, ?, ?, ?, ?)]], {peer.source, id, recipient, peer.recipient_id, peer.metadata})
  end, inline_instance)
end

local function thread_view_sql(envelope, id)
  return ("COALESCE(json_extract(%s, '$.thread_view'), json_extract(%s, '$.references[0]'), %s)")
    :format(envelope, envelope, id)
end

local THREAD_VIEW = thread_view_sql('envelope', 'message_id')

function M.operator_thread_has_group(db, operator, root)
  -- Include old local scopes if this same store changed cluster identity.
  local rows, err = db:query([[SELECT 1 FROM managed_threads
    WHERE substr(scope, -length(?2) - 1) = '/' || ?2
    UNION ALL
    SELECT 1 FROM readable_inbox WHERE recipient = ?1 AND ]] .. THREAD_VIEW .. [[ = ?2
      AND json_extract(envelope, '$.mail_version') = 3
    LIMIT 1]], {operator, root})
  if not rows then return nil, err end
  return rows[1] ~= nil
end

function M.operator_page(db, operator, peer, cursor, limit, thread, backward)
  local sql = [[SELECT seq, message_id, envelope, body, is_read FROM readable_inbox
    WHERE recipient = ?]]
  local params = {operator}
  if cursor ~= nil then
    sql = sql .. (backward and ' AND seq < ?' or ' AND seq > ?')
    params[#params + 1] = cursor
  end
  if type(peer) == 'table' then
    sql = sql .. [[ AND ((json_extract(envelope, '$.from.host') = ?
      AND json_extract(envelope, '$.from.session') = ? AND json_extract(envelope, '$.from.instance_id') = ?)
      OR EXISTS (SELECT 1 FROM json_each(envelope, '$.to') AS addr WHERE json_extract(addr.value, '$.host') = ?
        AND json_extract(addr.value, '$.session') = ? AND json_extract(addr.value, '$.instance_id') = ?)
      OR EXISTS (SELECT 1 FROM json_each(envelope, '$.cc') AS addr WHERE json_extract(addr.value, '$.host') = ?
        AND json_extract(addr.value, '$.session') = ? AND json_extract(addr.value, '$.instance_id') = ?))]]
    for _ = 1, 3 do
      params[#params + 1] = peer.host
      params[#params + 1] = peer.session
      params[#params + 1] = peer.instance_id
    end
  elseif peer then
    sql = sql .. [[ AND (json_extract(envelope, '$.from.id') = ?
      OR EXISTS (SELECT 1 FROM json_each(envelope, '$.to') AS addr WHERE json_extract(addr.value, '$.id') = ?)
      OR EXISTS (SELECT 1 FROM json_each(envelope, '$.cc') AS addr WHERE json_extract(addr.value, '$.id') = ?))]]
    params[#params + 1], params[#params + 2], params[#params + 3] = peer, peer, peer
  end
  if thread then
    sql = sql .. ' AND ' .. THREAD_VIEW .. ' = ?'
    params[#params + 1] = thread
  end
  params[#params + 1] = limit
  return db:query(sql .. (backward and ' ORDER BY seq DESC LIMIT ?' or ' ORDER BY seq LIMIT ?'), params)
end

-- Read receipts refer to the original message by receipt_of and need not
-- share its display thread. Use their committed mailbox sequence for replay.
function M.tunnel_event_page(db, owner, thread, cursor, limit, backward)
  local predicate = backward and "seq < ?3" or "seq > ?3"
  return db:query([[SELECT seq, message_id, envelope, body, is_read,
    unixepoch(json_extract(envelope, '$.created_at')) AS created_epoch FROM readable_inbox
    WHERE recipient = ?1 AND ]] .. predicate .. [[ AND (
      (json_extract(envelope, '$.receipt_of') IS NULL AND ]] .. THREAD_VIEW .. [[ = ?2)
      OR json_extract(envelope, '$.receipt_of') IN (
        SELECT message_id FROM readable_inbox WHERE recipient = ?1 AND ]] .. THREAD_VIEW .. [[ = ?2))
    ORDER BY seq ]] .. (backward and "DESC" or "ASC") .. " LIMIT ?4",
    {owner, thread, cursor, limit})
end

-- Group deliveries record their mailbox role. Older rows omit it, so the
-- local sender's copy counts only when the envelope also addresses that mailbox.
function M.received_page(db, recipient, identity, before, limit)
  return db:query([[SELECT seq, message_id, envelope, body, is_read FROM readable_inbox
    WHERE recipient = ?1 AND seq < ?3
      AND CASE json_extract(delivery, '$.role')
        WHEN 'sent' THEN 0
        WHEN 'to' THEN 1
        WHEN 'cc' THEN 1
        ELSE json_extract(envelope, '$.from.host') IS NOT 'local'
          OR json_extract(envelope, '$.from.id') IS NOT ?2
          OR EXISTS (SELECT 1 FROM json_each(envelope, '$.to') AS addr
            WHERE json_extract(addr.value, '$.host') = 'local' AND json_extract(addr.value, '$.id') = ?2)
          OR EXISTS (SELECT 1 FROM json_each(envelope, '$.cc') AS addr
            WHERE json_extract(addr.value, '$.host') = 'local' AND json_extract(addr.value, '$.id') = ?2)
      END
    ORDER BY seq DESC LIMIT ?4]], {recipient, identity, before or math.maxinteger, limit})
end

-- Project committed incoming replies for the authorized operator without
-- changing unread state. The first page is recent history.
function M.operator_reply_events(db, operator, operator_id, after, limit)
  local statement = [[SELECT seq, message_id, is_read, ]] .. THREAD_VIEW .. [[ AS thread_id,
    json_extract(envelope, '$.created_at') AS created_at,
    substr(json_extract(envelope, '$.subject'), 1, 120) AS subject,
    substr(COALESCE(NULLIF(json_extract(envelope, '$.from.alias'), ''),
      json_extract(envelope, '$.from.session')), 1, 80) AS sender,
    CASE WHEN is_read = 0 THEN substr(body, 1, 240)
      || CASE WHEN substr(body, 241, 1) <> '' THEN '…' ELSE '' END END AS preview
    FROM readable_inbox WHERE recipient = ?1
      AND json_extract(envelope, '$.in_reply_to') IS NOT NULL
      AND json_extract(envelope, '$.receipt_of') IS NULL
      AND json_extract(envelope, '$.from.kind') IS NOT 'operator'
      AND json_extract(envelope, '$.from.id') IS NOT ?2]]
  if after == nil then
    return db:query(statement .. ' ORDER BY seq DESC LIMIT ?3',
      {operator, operator_id, limit})
  end
  return db:query(statement .. ' AND seq > ?3 ORDER BY seq LIMIT ?4',
    {operator, operator_id, after, limit})
end

-- Reconcile only messages that this browser already has in its notification list.
function M.operator_resolved_replies(db, operator, watched_ids)
  return db:query([[SELECT watched.value AS message_id FROM json_each(?2) AS watched
    WHERE NOT EXISTS (SELECT 1 FROM readable_inbox
      WHERE recipient = ?1 AND message_id = watched.value AND is_read = 0)]],
    {operator, watched_ids})
end

-- Update only this operator's unread rows in the viewed thread. The upper
-- sequence is the newest message in the page, so later arrivals stay unread.
function M.mark_thread_read(db, operator, thread, through_seq)
  return db:exec([[UPDATE simple_inbox SET is_read = 1
    WHERE recipient = ?1 AND is_read = 0 AND seq IN (
      SELECT seq FROM readable_inbox
      WHERE recipient = ?1 AND is_read = 0 AND seq <= ?2
        AND ]] .. THREAD_VIEW .. [[ = ?3
    )]], {operator, through_seq, thread})
end

-- Thread IDs come only from the already-authorized page. A managed thread
-- whose root is absent starts at the first message visible in this mailbox.
-- That starter is not a reply, but still contributes to the unread count.
-- The last reply follows mailbox order, including replies from skewed clocks.
function M.operator_topics(db, operator, thread_ids, operator_id)
  return db:query([[WITH requested AS (SELECT value AS thread_id FROM json_each(?1)),
    messages AS (
      SELECT seq, message_id, envelope, is_read, ]] .. THREAD_VIEW .. [[ AS thread_id
      FROM readable_inbox WHERE recipient = ?2 AND json_extract(envelope, '$.receipt_of') IS NULL
    ),
    replies AS (
      SELECT thread_id, count(*) AS reply_count, min(seq) AS first_reply_seq, max(seq) AS last_reply_seq,
        sum(CASE WHEN is_read = 0 AND json_extract(envelope, '$.from.kind') IS NOT 'operator'
          AND json_extract(envelope, '$.from.id') IS NOT ?3 THEN 1 ELSE 0 END) AS unread_count
      FROM messages
      WHERE thread_id IN (SELECT thread_id FROM requested) AND message_id <> thread_id
      GROUP BY thread_id
    ),
    group_replies AS (
      SELECT thread_id, message_id, envelope, row_number() OVER (
        PARTITION BY thread_id ORDER BY (message_id = thread_id) DESC,
          COALESCE(json_array_length(envelope, '$.to'), 0) +
          COALESCE(json_array_length(envelope, '$.cc'), 0) DESC, seq
      ) AS priority
      FROM messages
      WHERE thread_id IN (SELECT thread_id FROM requested) AND json_extract(envelope, '$.mail_version') = 3
    )
    SELECT requested.thread_id, root.message_id, root.envelope, root.body, root.is_read,
      group_reply.message_id AS reply_anchor_id, group_reply.envelope AS reply_anchor_envelope,
      first_visible.message_id AS first_visible_id, first_visible.envelope AS first_visible_envelope,
      first_visible.body AS first_visible_body, first_visible.is_read AS first_visible_read,
      COALESCE(replies.reply_count, 0) - CASE
        WHEN first_visible.message_id IS NOT NULL THEN 1 ELSE 0 END AS reply_count,
      COALESCE(replies.unread_count, 0) + CASE
        WHEN root.is_read = 0 AND json_extract(root.envelope, '$.receipt_of') IS NULL
          AND json_extract(root.envelope, '$.from.kind') IS NOT 'operator'
          AND json_extract(root.envelope, '$.from.id') IS NOT ?3 THEN 1 ELSE 0 END AS unread_count,
      json_extract(last_reply.envelope, '$.created_at') AS last_reply_at
    FROM requested
    LEFT JOIN readable_inbox AS root ON root.recipient = ?2 AND root.message_id = requested.thread_id
      AND ]] .. thread_view_sql('root.envelope', 'root.message_id') .. [[ = requested.thread_id
    LEFT JOIN replies ON replies.thread_id = requested.thread_id
    LEFT JOIN group_replies AS group_reply ON group_reply.thread_id = requested.thread_id AND group_reply.priority = 1
    LEFT JOIN readable_inbox AS first_visible
      ON first_visible.recipient = ?2 AND first_visible.seq = replies.first_reply_seq
        AND root.message_id IS NULL AND json_extract(first_visible.envelope, '$.thread_scope') IS NOT NULL
    LEFT JOIN readable_inbox AS last_reply
      ON last_reply.recipient = ?2 AND last_reply.seq = replies.last_reply_seq]], {thread_ids, operator, operator_id})
end

function M.logical_message(db, id)
  local rows, err = db:query('SELECT message_id, envelope, body FROM simple_messages WHERE message_id = ?', {id})
  if not rows then return nil, err end
  return rows[1]
end

function M.operator_message(db, operator, id)
  local rows, err = db:query([[SELECT message_id, envelope, body, delivery, note, is_read FROM readable_inbox
    WHERE recipient = ? AND message_id = ?]], {operator, id})
  if not rows then return nil, err end
  return rows[1]
end

function M.delivery_states(db, id, recipients)
  local sql = 'SELECT recipient, is_read FROM simple_inbox WHERE message_id = ? AND recipient IN ('
  local params, placeholders = {id}, {}
  for _, recipient in ipairs(recipients) do
    params[#params + 1], placeholders[#placeholders + 1] = recipient, '?'
  end
  return db:query(sql .. table.concat(placeholders, ',') .. ')', params)
end

-- The caller owns the transaction: a caller that reads messages opens one
-- BEGIN IMMEDIATE and commits the whole batch. Both statements below run in
-- that transaction, so an intent never commits without the read and a failed
-- read leaves no receipt intent.
--
-- `receipt` is the caller-provenance decision made by mail.inbox: only the
-- mailbox owner reading their own inbox passes true. An operator or another
-- member reading the same mailbox passes false, so the read state is still
-- saved but no agent receipt intent is created. Direct callers that omit the
-- flag keep the old behavior (an agent read).
--
-- The intent insert is conditional on is_read = 0 and runs before the update.
-- That is the "new read" test: an already-read row (including one imported from
-- a legacy read log) inserts nothing, and a second read of the same message
-- finds no unread row. The primary key is a second guard against duplicates.
-- `receipt_id` is a normal Butler ULID generated by the reader and committed
-- with the intent. It is the stable identity of the receipt message; a retry
-- never invents a new one. Callers that omit it (or rows created before 0003)
-- store NULL, not an empty string, so the partial unique index does not treat
-- two unidentified intents as a collision. The first drain claims one.
local receipt_intent = [[INSERT OR IGNORE INTO read_receipt_intents
      (recipient, message_id, read_at, receipt_id)
      SELECT recipient, message_id, strftime('%Y-%m-%dT%H:%M:%SZ', 'now'), NULLIF(?, '')
      FROM simple_inbox
      WHERE recipient = ? AND message_id = ? AND is_read = 0]]
local set_read = 'UPDATE simple_inbox SET is_read = 1 WHERE recipient = ? AND message_id = ? AND is_read = 0'

function M.mark_read(db, recipient, id, receipt, receipt_id)
  if receipt ~= false then
    local inserted, insert_err = db:exec(receipt_intent, {receipt_id or "", recipient, id})
    if inserted == nil then return nil, insert_err end
  end
  return db:exec(set_read, {recipient, id})
end

function M.read_batch(db, recipient, items)
  local commands, indexes = {}, {}
  for _, item in ipairs(items) do
    if item.receipt_id then
      commands[#commands + 1] = {sql = receipt_intent, params = {item.receipt_id, recipient, item.id}}
    end
    commands[#commands + 1] = {sql = set_read, params = {recipient, item.id}}
    indexes[#indexes + 1] = #commands
  end
  local ticket, err = db:transaction_async(commands)
  return ticket, err, indexes
end

function M.unread_async(db, recipient, after, limit)
  return db:query_async([[SELECT seq, message_id, envelope, body, delivery, note
    FROM readable_inbox WHERE recipient = ? AND is_read = 0 AND seq > ? ORDER BY seq LIMIT ?]],
    {recipient, after, limit})
end

function M.mark_peer_read(db, recipient, id, receipt_id)
  return transaction(db, function()
    local ok, err = M.mark_read(db, recipient, id, true, receipt_id)
    if not ok then error(err, 0) end
  end)
end

-- A ready pull is reserved on the same inbox connection before its payload
-- can leave the Lua FIFO. A lost result never makes the same delivery due.
function M.prepare_inline_attempts(db)
  return transaction(db, function()
    checked(db, 'exec', [[CREATE TABLE IF NOT EXISTS inline_mail_attempts (
      recipient TEXT NOT NULL, message_id TEXT NOT NULL, instance_id TEXT NOT NULL,
      attempt_id TEXT NOT NULL UNIQUE, digest TEXT NOT NULL, receipt INTEGER NOT NULL,
      confirmed INTEGER NOT NULL DEFAULT 0, outcome TEXT,
      PRIMARY KEY (recipient, message_id),
      FOREIGN KEY (recipient, message_id) REFERENCES simple_inbox (recipient, message_id))]])
    ensure_columns(db, 'inline_mail_attempts', {{'outcome', 'TEXT'}})
    checked(db, 'exec', [[CREATE TABLE IF NOT EXISTS inline_pty_admissions (
      attempt_id TEXT PRIMARY KEY, session_name TEXT NOT NULL, recheck_at INTEGER NOT NULL DEFAULT 0,
      FOREIGN KEY (attempt_id) REFERENCES inline_mail_attempts (attempt_id) ON DELETE CASCADE)]])
    ensure_columns(db, 'inline_pty_admissions', {{'recheck_at', 'INTEGER NOT NULL DEFAULT 0'}})
    checked(db, 'exec', [[CREATE INDEX IF NOT EXISTS inline_pty_recheck_due
      ON inline_pty_admissions (recheck_at) WHERE recheck_at > 0]])
  end)
end

function M.record_inline_pty(db, attempt, session)
  return db:exec([[INSERT INTO inline_pty_admissions (attempt_id, session_name)
    VALUES (?, ?)]], {attempt, session})
end

local recover_inline_pty = [[SELECT p.rowid AS cursor, p.attempt_id, p.session_name, p.recheck_at,
  a.recipient, a.instance_id, a.message_id
  FROM inline_pty_admissions AS p JOIN inline_mail_attempts AS a USING (attempt_id)
  WHERE a.confirmed = 0]]

function M.recover_inline_pty(db, after)
  if after then
    return db:query(recover_inline_pty .. ' AND p.rowid > ? ORDER BY p.rowid LIMIT 1', {after})
  end
  return db:query(recover_inline_pty .. ' AND p.recheck_at > 0 ORDER BY p.recheck_at, p.rowid LIMIT 1', {})
end

function M.set_inline_recheck(db, token, previous, due)
  return db:exec([[UPDATE inline_pty_admissions SET recheck_at = ?
    WHERE attempt_id = ? AND recheck_at = ?
      AND EXISTS (SELECT 1 FROM inline_mail_attempts WHERE attempt_id = ? AND confirmed = 0)]],
    {due, token, previous, token})
end

function M.clear_inline_pty(db, attempt)
  return db:exec([[DELETE FROM inline_pty_admissions WHERE attempt_id = ?]], {attempt})
end

-- Pending offers point at the canonical inbox row. Reserving a first write
-- consumes the offer, leaving the attempt fence even if no result returns.
function M.inline_offers(db, limit, excluded, now)
  -- A future retry holds its mailbox's later unread offers, while other
  -- mailboxes and already-read rows can still make progress.
  return db:query([[SELECT offer.recipient, offer.message_id, offer.instance_id, offer.retry_count
    FROM inline_mail_pending AS offer JOIN simple_inbox AS inbox USING (recipient, message_id)
    WHERE offer.recipient NOT IN (SELECT value FROM json_each(?))
      AND (inbox.is_read <> 0 OR (offer.due_at <= ?2 AND NOT EXISTS (
        SELECT 1 FROM inline_mail_pending AS older
        JOIN simple_inbox AS prior USING (recipient, message_id)
        WHERE older.recipient = offer.recipient AND older.due_at > ?2
          AND prior.is_read = 0 AND prior.seq < inbox.seq)))
    ORDER BY inbox.seq LIMIT ?]], {excluded or '[]', now or os.time(), limit})
end

function M.inline_offer_pending(db, recipient, id)
  local rows, err = db:query([[SELECT 1 FROM inline_mail_pending
    WHERE recipient = ? AND message_id = ?]], {recipient, id})
  if not rows then return nil, err end
  return #rows ~= 0
end

function M.settle_inline_offer(db, recipient, id, instance)
  return db:exec([[DELETE FROM inline_mail_pending
    WHERE recipient = ? AND message_id = ? AND instance_id = ?]], {recipient, id, instance})
end

function M.claim_inline_offer(db, recipient, id, instance, attempt, digest, receipt)
  local claimed
  local ok, err = transaction(db, function()
    claimed = checked(db, 'exec', [[INSERT INTO inline_mail_attempts
      (recipient, message_id, instance_id, attempt_id, digest, receipt)
      SELECT p.recipient, p.message_id, p.instance_id, ?, ?, ?
      FROM inline_mail_pending AS p JOIN simple_inbox AS s USING (recipient, message_id)
      WHERE p.recipient = ? AND p.message_id = ? AND p.instance_id = ? AND s.is_read = 0
        AND NOT EXISTS (SELECT 1 FROM inline_mail_attempts AS a
          WHERE a.recipient = p.recipient AND a.message_id = p.message_id)]],
      {attempt, digest, receipt and 1 or 0, recipient, id, instance})
    if claimed == 1 then
      local settled, why = M.settle_inline_offer(db, recipient, id, instance)
      if settled ~= 1 then error(why or 'claimed inline offer could not be settled', 0) end
    end
  end)
  if not ok then return nil, err end
  return claimed
end

function M.inline_candidates(db, recipient)
  return db:query([[SELECT s.message_id FROM simple_inbox AS s
    WHERE s.recipient = ? AND s.is_read = 0 AND NOT EXISTS (
      SELECT 1 FROM inline_mail_attempts AS a
      WHERE a.recipient = s.recipient AND a.message_id = s.message_id)
      AND NOT EXISTS (SELECT 1 FROM inline_mail_pending AS p
        WHERE p.recipient = s.recipient AND p.message_id = s.message_id)
    ORDER BY s.seq]], {recipient})
end

function M.reserve_inline(db, recipient, id, instance, attempt, digest, receipt)
  return db:exec([[INSERT OR IGNORE INTO inline_mail_attempts
    (recipient, message_id, instance_id, attempt_id, digest, receipt)
    SELECT s.recipient, s.message_id, ?, ?, ?, ? FROM simple_inbox AS s
    WHERE s.recipient = ? AND s.message_id = ? AND s.is_read = 0
      AND NOT EXISTS (SELECT 1 FROM inline_mail_pending AS p
        WHERE p.recipient = s.recipient AND p.message_id = s.message_id)]],
    {instance, attempt, digest, receipt and 1 or 0, recipient, id})
end

function M.inline_attempt(db, recipient, token)
  local rows, err = db:query([[SELECT message_id, instance_id, digest, receipt, confirmed
    FROM inline_mail_attempts WHERE recipient = ? AND attempt_id = ?]], {recipient, token})
  if not rows then return nil, err end
  return rows[1]
end

function M.inline_reserved(db, recipient, id)
  local rows, err = db:query([[SELECT 1 FROM inline_mail_attempts WHERE recipient = ? AND message_id = ?]],
    {recipient, id})
  if not rows then return nil, err end
  return #rows ~= 0
end

local function delete_inline_attempt(db, recipient, job, token)
  return checked(db, 'exec', [[DELETE FROM inline_mail_attempts
    WHERE recipient = ? AND message_id = ? AND instance_id = ? AND attempt_id = ? AND confirmed = 0]],
    {recipient, job.message_id, job.instance_id, token})
end

-- Record only an observed pre-write disposition, along with releasing its
-- exact offer or attempt. History without such evidence stays undetermined.
function M.finish_inline_refusal(db, recipient, job, reason, token)
  local removed
  local ok, err = transaction(db, function()
    if token then
      removed = delete_inline_attempt(db, recipient, job, token)
    else
      local why
      removed, why = M.settle_inline_offer(db, recipient, job.message_id, job.instance_id)
      if removed == nil then error(why, 0) end
    end
    if removed == 1 then
      checked(db, 'exec', [[UPDATE simple_inbox SET inline_refusal = ?
        WHERE recipient = ? AND message_id = ? AND is_read = 0]], {reason, recipient, job.message_id})
    end
  end)
  if not ok then return nil, err end
  return removed
end

-- Only the worker's certified pre-write outcome can reopen this offer.
-- Removing the exact fence and restoring the durable queue are one commit.
function M.defer_inline_offer(db, recipient, job, token, due_at)
  local staged
  local ok, err = transaction(db, function()
    local removed = delete_inline_attempt(db, recipient, job, token)
    if removed ~= 1 then error('inline retry lost its exact reservation', 0) end
    staged = checked(db, 'exec', [[INSERT INTO inline_mail_pending
      (recipient, message_id, instance_id, retry_count, due_at)
      SELECT recipient, message_id, ?, ?, ? FROM simple_inbox
      WHERE recipient = ? AND message_id = ? AND is_read = 0]],
      {job.instance_id, job.retry_count + 1, due_at, recipient, job.message_id})
  end)
  if not ok then return nil, err end
  return staged
end

-- A preview or terminal submission consumes the attempt without a read receipt.
function M.complete_inline_unread(db, recipient, token, outcome)
  return db:exec([[UPDATE inline_mail_attempts SET confirmed = 1, digest = '', outcome = ?
    WHERE recipient = ? AND attempt_id = ? AND confirmed = 0]], {outcome, recipient, token})
end

function M.inline_delivery_status(db, recipient, id, host, sender)
  local rows, err = db:query([[SELECT inbox.is_read AS is_read, result.inline_refusal,
    CASE
      WHEN attempt.outcome IS NOT NULL THEN attempt.outcome
      WHEN attempt.confirmed = 0 THEN 'unconfirmed'
      WHEN attempt.confirmed = 1 THEN 'unavailable'
      WHEN pending.retry_count > 0 AND inbox.is_read = 0 THEN 'retry'
      WHEN pending.message_id IS NOT NULL AND inbox.is_read = 0 THEN 'waiting'
      ELSE 'inbox_only'
    END AS input
    FROM readable_inbox AS inbox JOIN simple_inbox AS result USING (recipient, message_id)
    LEFT JOIN inline_mail_pending AS pending USING (recipient, message_id)
    LEFT JOIN inline_mail_attempts AS attempt USING (recipient, message_id)
    WHERE inbox.recipient = ? AND inbox.message_id = ?
      AND json_extract(inbox.envelope, '$.from.host') = ?
      AND json_extract(inbox.envelope, '$.from.id') = ?]], {recipient, id, host, sender})
  if not rows then return nil, err end
  return rows[1]
end

function M.confirm_inline(db, recipient, token, attempt, receipt_id, outcome)
  return transaction(db, function()
    local wrote, why = M.mark_read(db, recipient, attempt.message_id, attempt.receipt == 1, receipt_id)
    if not wrote then error(why, 0) end
    checked(db, 'exec', [[UPDATE inline_mail_attempts SET confirmed = 1, outcome = NULLIF(?, '')
      WHERE recipient = ? AND attempt_id = ?]], {outcome or '', recipient, token})
  end)
end

-- Delivery scan. `recipient` is the hex-encoded mailbox component stored by
-- mark_read. The original envelope is joined rather than copied into the
-- intent, so the sender and route come from the durable delivered row.
function M.pending_intents(db, recipient)
  return db:query([[SELECT recipient, message_id, read_at
    FROM read_receipt_intents
    WHERE recipient = ? AND status = 'pending'
    ORDER BY read_at, message_id]], {recipient})
end

function M.pending_recipients(db)
  return db:query([[SELECT recipient FROM read_receipt_intents
    WHERE status = 'pending'
    GROUP BY recipient
    ORDER BY MIN(CASE WHEN deferred_at IS NULL THEN 0 ELSE 1 END),
      MIN(CASE WHEN attempt_seq IS NULL THEN -1 ELSE attempt_seq END), recipient]])
end

-- Local delivery never needs the Matrix projection, and the A2 schema (a
-- rolled-back v4 database) does not have those columns. Keeping this query
-- matrix-free lets a downgraded database still drain local receipts.
function M.pending_local_intent_details(db, recipient)
  return db:query([[SELECT i.recipient AS recipient, i.message_id AS message_id,
      i.read_at AS read_at, i.receipt_id AS receipt_id, i.receipt_body AS receipt_body,
      s.envelope AS envelope
    FROM read_receipt_intents i
    LEFT JOIN readable_inbox s
      ON s.recipient = i.recipient AND s.message_id = i.message_id
    WHERE i.recipient = ? AND i.status = 'pending'
    ORDER BY (i.deferred_at IS NOT NULL),
      CASE WHEN i.attempt_seq IS NULL THEN -1 ELSE i.attempt_seq END,
      i.read_at, i.message_id]], {recipient})
end

function M.pending_intent_details(db, recipient)
  return db:query([[SELECT i.recipient AS recipient, i.message_id AS message_id,
      i.read_at AS read_at, i.receipt_id AS receipt_id, i.receipt_body AS receipt_body,
      i.matrix_state AS matrix_state, i.matrix_txn_id AS matrix_txn_id,
      i.matrix_event_id AS matrix_event_id, s.envelope AS envelope
    FROM read_receipt_intents i
    LEFT JOIN readable_inbox s
      ON s.recipient = i.recipient AND s.message_id = i.message_id
    WHERE i.recipient = ? AND i.status = 'pending'
    ORDER BY (i.deferred_at IS NOT NULL),
      CASE WHEN i.attempt_seq IS NULL THEN -1 ELSE i.attempt_seq END,
      i.read_at, i.message_id]], {recipient})
end

-- Claim the receipt identity and body exactly once. Each UPDATE only fills an
-- empty field; a later or concurrent scan reads back the winner's values
-- instead of overwriting them. This keeps the retry body independent of any
-- later alias/profile change.
function M.claim_receipt(db, recipient, message_id, candidate_id, candidate_body)
  if type(candidate_id) ~= "string" or candidate_id == "" then return nil, "invalid receipt id" end
  if type(candidate_body) ~= "string" or candidate_body == "" then return nil, "invalid receipt body" end
  local changed, err = db:exec([[UPDATE read_receipt_intents
    SET receipt_id = CASE WHEN receipt_id IS NULL OR receipt_id = '' THEN ? ELSE receipt_id END,
        receipt_body = CASE WHEN receipt_body IS NULL OR receipt_body = '' THEN ? ELSE receipt_body END
    WHERE recipient = ? AND message_id = ? AND status = 'pending']],
    {candidate_id, candidate_body, recipient, message_id})
  if changed == nil then return nil, err end
  local rows, query_err = db:query([[SELECT receipt_id, receipt_body FROM read_receipt_intents
    WHERE recipient = ? AND message_id = ?]], {recipient, message_id})
  if rows == nil then return nil, query_err end
  local row = rows[1]
  if row and type(row.receipt_id) == "string" and row.receipt_id ~= ""
      and type(row.receipt_body) == "string" and row.receipt_body ~= "" then
    return row.receipt_id, row.receipt_body
  end
  return nil, "receipt identity was not stored"
end

-- Mark a Matrix (or otherwise temporarily undeliverable) intent as deferred.
-- It remains pending but sorts after local work on the next scan.
function M.defer_intent(db, recipient, message_id)
  return db:exec([[UPDATE read_receipt_intents
    SET deferred_at = strftime('%Y-%m-%dT%H:%M:%SZ', 'now')
    WHERE recipient = ? AND message_id = ? AND status = 'pending' AND deferred_at IS NULL]],
    {recipient, message_id})
end

-- Pending rows rotate by a persisted sequence, not by wall-clock time, so
-- equal timestamps, a restart or more than 100 rows cannot pin the first page.
-- NULL is "not tried yet" and sorts first; each attempt takes the next number.
-- This runs before eligibility, so a row deferred by this same attempt is
-- still moved behind the unattempted rows.
function M.note_intent_attempt(db, recipient, message_id)
  local bumped, bump_err = db:exec(
    "UPDATE receipt_attempt_seq SET value = value + 1 WHERE id = 1")
  if bumped == nil then return nil, bump_err end
  return db:exec([[UPDATE read_receipt_intents
    SET attempt_seq = (SELECT value FROM receipt_attempt_seq WHERE id = 1)
    WHERE recipient = ? AND message_id = ? AND status = 'pending']],
    {recipient, message_id})
end

-- The completion mark. It is written only after the local receipt is durable;
-- a crash before this update is safe because the persisted receipt ID and body
-- are reused on the next scan. 0 changed rows means another scan already
-- completed it, which is also success.
function M.mark_intent_status(db, recipient, message_id, status)
  return db:exec([[UPDATE read_receipt_intents SET status = ?
    WHERE recipient = ? AND message_id = ? AND status = 'pending']],
    {status, recipient, message_id})
end

-- A permanent failure (an identity collision or unreadable stored receipt) is
-- marked `failed` so it stops occupying the pending page. A retryable failure
-- stays pending but gets a durable `deferred_at`, which sorts it behind new
-- work; it is retried later without blocking normal receipts. No schema
-- change: `status` and `deferred_at` already exist.
function M.record_intent_failure(db, recipient, message_id, permanent)
  if permanent then
    return db:exec([[UPDATE read_receipt_intents SET status = 'failed'
      WHERE recipient = ? AND message_id = ? AND status = 'pending']],
      {recipient, message_id})
  end
  return db:exec([[UPDATE read_receipt_intents
    SET deferred_at = COALESCE(deferred_at, strftime('%Y-%m-%dT%H:%M:%SZ', 'now'))
    WHERE recipient = ? AND message_id = ? AND status = 'pending']],
    {recipient, message_id})
end

-- Durable projection of the relay write for a Matrix intent. The intent stays
-- `pending` until the receipt is confirmed; `matrix_state` is what makes a
-- restart or an uncertain send visible instead of re-dispatching it.
function M.record_matrix_state(db, recipient, message_id, state, txn_id, event_id, err)
  return db:exec([[UPDATE read_receipt_intents
    SET matrix_state = ?, matrix_txn_id = COALESCE(?, matrix_txn_id),
        matrix_event_id = COALESCE(?, matrix_event_id), matrix_error = ?,
        matrix_updated_at = strftime('%Y-%m-%dT%H:%M:%SZ', 'now')
    WHERE recipient = ? AND message_id = ? AND status = 'pending']],
    {state, txn_id, event_id, err, recipient, message_id})
end

function M.rows(db, recipient)
  -- Native SQLite queries cap their result at 10,000 rows. Walk the stable
  -- insertion sequence in smaller pages; never return a partial inbox on error.
  local result, cursor = {}, nil
  while true do
    local sql = 'SELECT seq, message_id, delivery, note, is_read FROM simple_inbox WHERE recipient = ?'
    local params = {recipient}
    if cursor ~= nil then
      sql = sql .. ' AND seq > ?'
      params[2] = cursor
    end
    local page, err = db:query(sql .. ' ORDER BY seq LIMIT 2000', params)
    if not page then return nil, err end
    for _, row in ipairs(page) do
      cursor = row.seq
      row.seq = nil -- Preserve the existing public row shape.
      result[#result + 1] = row
    end
    if #page < 2000 then return result end
  end
end

function M.has(db, recipient, id)
  local rows, err = db:query('SELECT message_id FROM simple_inbox WHERE recipient = ? AND message_id = ?', {recipient, id})
  if not rows then return nil, err end
  return #rows > 0
end

function M.migrate_alias(db, source, target)
  local ok, err = pcall(function()
    checked(db, 'exec', 'BEGIN IMMEDIATE')
    checked(db, 'exec', [[INSERT OR IGNORE INTO simple_inbox
      (recipient,message_id,envelope,body,delivery,note,is_read)
      SELECT ?,message_id,envelope,body,delivery,note,0
      FROM simple_inbox WHERE recipient=? AND is_read=0 ORDER BY seq]], {target,source})
    checked(db, 'exec', 'UPDATE simple_inbox SET is_read=1 WHERE recipient=? AND is_read=0', {source})
    checked(db, 'exec', 'COMMIT')
  end)
  if ok then return true end
  pcall(db.exec, db, 'ROLLBACK')
  return nil, tostring(err)
end

if remuda then remuda._butler_simple_inbox_module = M end

return M
