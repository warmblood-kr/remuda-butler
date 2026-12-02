-- A registered harness declares readiness by pulling its own short mail.
-- Ordinary notices and manual inbox reads retain their existing semantics.
local config = assert(remuda._butler_inline_mail_config)
local principal, mail = config.principal, config.mail
local BODY_BYTES = 512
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

local function prompt(row, message)
  local text = row.body
  local sender = message and message.from
  local time = message and message.created_at
  if type(sender) ~= 'table' or sender.kind ~= 'operator' or message.receipt_of
      or type(time) ~= 'string' or not time:match('^%d%d%d%d%-%d%d%-%d%dT%d%d:%d%d:%d%dZ$')
      or type(text) ~= 'string' or text == '' or not utf8.len(text)
      or text:find('[%z\1-\8\11\12\14-\31\127]') or text:find('\194[\128-\159]') then return end
  local footer = '\n\nmessage from user at ' .. time .. ' · reply to ' .. row.message_id
  if #text <= BODY_BYTES then return text .. footer, 'full' end
  -- utf8.offset(…, 0, …) backs up to the start of a code point at the cut.
  local cut = utf8.offset(text, 0, BODY_BYTES + 1) - 1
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
      local text, mode = prompt(row, message)
      if text then
        local attempt = token()
        local digest = mode == 'full' and config.hash(text) or ''
        local saved, reserve_error = mail.reserve_inline(recipient, row.message_id, instance,
          attempt, digest, message.peer_thread ~= 2)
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

remuda._butler_inline_mail = M
