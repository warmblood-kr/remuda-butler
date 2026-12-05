-- A registered harness declares readiness by pulling its own short mail.
-- Ordinary notices and manual inbox reads retain their existing semantics.
local config = assert(remuda._butler_inline_mail_config)
local principal, mail = config.principal, config.mail
local BODY_BYTES = 2 * 1024
local LEGACY_BODY_BYTES = 512
local M = {}

local function member()
  local caller = principal.core_caller()
  local identity = principal.resolve(caller)
  local agent = identity.tag == 'member' and config.bus.agents[identity.alias]
  if not agent or not principal.enforcing(agent) or caller.instance_id ~= agent.instance_id
      or agent.id ~= identity.id or not principal.live(agent) then
    error('ready delivery requires the exact live registered Butler session', 0)
  end
  return agent.id, agent.instance_id
end

local function token()
  local random = type(config.random) == 'function' and config.random(16)
  if type(random) ~= 'string' or #random ~= 16 then error('ready delivery needs secure random bytes', 0) end
  return (random:gsub('.', function(byte) return ('%02x'):format(byte:byte()) end))
end

local function prompt(row, message, body_bytes)
  local text = row.body
  local sender = message and message.from
  local time = message and message.created_at
  if type(sender) ~= 'table' or sender.kind ~= 'operator' or message.receipt_of
      or type(time) ~= 'string' or not time:match('^%d%d%d%d%-%d%d%-%d%dT%d%d:%d%d:%d%dZ$')
      or type(text) ~= 'string' or text == '' or not utf8.len(text)
      or text:find('[%z\1-\8\11\12\14-\31\127]') or text:find('\194[\128-\159]') then return end
  local footer = '\n\nmessage from user at ' .. time .. ' · reply to ' .. row.message_id
  if #text <= body_bytes then return text .. footer, 'full' end
  -- utf8.offset(…, 0, …) backs up to the start of a code point at the cut.
  local cut = utf8.offset(text, 0, body_bytes + 1) - 1
  return text:sub(1, cut) .. '…' .. footer .. '\nFull message: remuda butler inbox ' .. row.message_id, 'preview'
end

local function db_error(what, err)
  error('cannot ' .. what .. ' ready delivery: ' .. tostring(err), 0)
end

function M.pull()
  local recipient, instance = member()
  local candidates, err = mail.inline_candidates(recipient)
  if not candidates then db_error('list', err) end
  for _, candidate in ipairs(candidates) do
    local row, read_error = mail.operator_message(recipient, candidate.message_id)
    if read_error then db_error('read', read_error) end
    local message = row and remuda.json.decode(row.envelope)
    if type(message) == 'table' and row.is_read == 0 then
      local text, mode = prompt(row, message, BODY_BYTES)
      if text then
        local attempt = token()
        local digest = mode == 'full' and config.hash(text) or ''
        local saved, reserve_error = mail.reserve_inline(recipient, row.message_id, instance,
          attempt, digest, message)
        if saved == nil then db_error('reserve', reserve_error) end
        if saved == 1 then return {status=mode, attempt_id=attempt, message_id=row.message_id, text=text} end
      end
    end
  end
  return {status='empty'}
end

function M.confirm(token_value, text)
  local recipient, instance = member()
  if type(token_value) ~= 'string' or #token_value ~= 32 or not token_value:match('^[0-9a-f]+$') then
    error('invalid ready delivery attempt', 0)
  end
  local attempt, err = mail.inline_attempt(recipient, token_value)
  if err then db_error('read', err) end
  if not attempt or attempt.instance_id ~= instance then error('ready delivery attempt is not current', 0) end
  if attempt.digest == '' then error('a preview cannot mark mail read. Next: remuda butler inbox ' .. attempt.message_id, 0) end
  if type(text) ~= 'string' or #text > BODY_BYTES + 160 or config.hash(text) ~= attempt.digest then
    error('ready delivery confirmation must match the exact pulled text', 0)
  end
  if attempt.confirmed ~= 1 then
    local ok, commit_error = mail.confirm_inline(recipient, token_value, attempt)
    if not ok then db_error('confirm', commit_error) end
  end
  return {status='confirmed', message_id=attempt.message_id}
end

-- The native queue presents text in the agent conversation independently of the
-- terminal composer. Only an exact, active binding with a verified empty,
-- unattached composer may try this; the helper checks the Codex turn as well.
local function receiver_ready(alias, agent)
  local helper = remuda._codex_inline_helper
  if remuda._codex_inline_version ~= 1 or type(helper) ~= 'string' or helper:sub(1, 1) ~= '/'
      or config.bus.agents[alias] ~= agent then return end
  local native = agent.native
  if agent.kind ~= 'codex' or type(native) ~= 'table' or native.mode ~= 'native'
      or native.kind ~= 'codex' or native.instance ~= agent.instance_id then return end
  local advertised = remuda._codex_inline_body_bytes
  local body_bytes = type(advertised) == 'number' and advertised >= BODY_BYTES
    and BODY_BYTES or LEGACY_BODY_BYTES
  local rows = remuda.ls()
  for _, row in ipairs(rows) do
    if row.name == agent.session_name and row.id == native.row_id and row.instance_id == agent.instance_id
        and row.alive and not row.unavailable and row.attached == false and not row.remote_input_disabled then
      local screen = remuda.capture(agent.session_name)
      if type(screen) ~= 'string' or remuda._butler_composer_decision('codex', alias, screen) ~= 'EMPTY' then return end
      return {helper=helper, binding=native.path, nonce=native.nonce, session=native.session_token or native.row_id,
        instance=native.instance, body_bytes=body_bytes}
    end
  end
end

local function receiver_present(binding, id, text, attempt)
  local response = remuda.process.run({argv={binding.helper, '_codex_inline'}, timeout=4,
    stdin=remuda.json.encode({version=1, binding=binding.binding, nonce=binding.nonce,
      session=binding.session, instance=binding.instance, request_id='msg_'..attempt,
      text=text, message_ids=remuda.json.array({id})})})
  if type(response) ~= 'table' or response.timed_out then return 'uncertain' end
  local result = remuda.json.decode(response.stdout or '')
  if type(result) ~= 'table' then return 'uncertain' end
  if result.outcome == 'presented' and response.code == 0 and result.reason == nil then return 'presented' end
  if result.outcome == 'definitely_not_written' and type(result.reason) == 'string' then return result.outcome end
  return 'uncertain'
end

config.receiver = {ready=receiver_ready, present=receiver_present}

local function same_receiver(before, after)
  if type(before) ~= 'table' then return before == after end
  return type(after) == 'table' and before.helper == after.helper
    and before.binding == after.binding and before.nonce == after.nonce
    and before.session == after.session and before.instance == after.instance
    and before.body_bytes == after.body_bytes
end

-- A known pre-write refusal hands this ID back to ordinary notice delivery.
-- An uncertain result keeps the unread copy available for manual retrieval.
function M.present(alias, id)
  local agent = config.bus.agents[alias]
  if not agent or not principal.enforcing(agent) or not principal.live(agent) then return false end
  local receiver = config.receiver
  local checked, binding = pcall(receiver.ready, alias, agent)
  if not checked or not binding then return false end
  local row = mail.operator_message(agent.id, id)
  if not row or row.is_read ~= 0 then return false end
  local message = remuda.json.decode(row.envelope)
  if type(message) ~= 'table' then return false end
  local body_bytes = type(binding) == 'table' and binding.body_bytes or BODY_BYTES
  local text, mode = prompt(row, message, body_bytes)
  if not text then return false end
  local attempt = token()
  local digest = mode == 'full' and config.hash(text) or ''
  local saved = mail.reserve_inline(agent.id, id, agent.instance_id, attempt, digest, message)
  if saved == 0 then return M.owns_notice(alias, id) and 'uncertain' or nil end
  if saved ~= 1 then return false end
  local still_ready, latest = pcall(receiver.ready, alias, agent)
  if not still_ready or not same_receiver(binding, latest) then
    return mail.release_inline(agent.id, attempt) ~= 1 and 'uncertain' or nil
  end
  local returned, outcome = pcall(receiver.present, binding, id, text, attempt)
  if returned and outcome == 'definitely_not_written' then
    return mail.release_inline(agent.id, attempt) ~= 1 and 'uncertain' or nil
  end
  if returned and outcome == 'presented' and config.bus.agents[alias] == agent and principal.live(agent) then
    if mode == 'preview' then
      if mail.confirm_inline_preview(agent.id, attempt) == 1 then return 'presented' end
    else
      local record = mail.inline_attempt(agent.id, attempt)
      if record and record.instance_id == agent.instance_id and record.digest == digest
          and mail.confirm_inline(agent.id, attempt, record) then return 'presented' end
    end
  end
  return 'uncertain'
end

function M.owns_notice(alias, id)
  local agent = config.bus.agents[alias]
  if not agent then return false end
  local ok, reserved = pcall(mail.inline_reserved, agent.id, id)
  return ok and reserved == true
end

remuda._butler_inline_mail = M
