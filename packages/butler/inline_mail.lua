-- A committed message has one automatic offer to its selected
-- session. Registered harnesses can also pull unclaimed inbox messages.
local config = assert(remuda._butler_inline_mail_config)
local principal, mail = config.principal, config.mail
local BODY_BYTES = 2 * 1024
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

local function sender_name(sender, matrix)
  if type(sender) ~= 'table' then return end
  if sender.host == 'matrix' then
    if type(matrix) ~= 'table' or matrix.allowlisted_human ~= true
        or matrix.trusted ~= true or matrix.from_agent ~= false then return end
    sender = {alias=matrix.sender, host='Matrix'}
  elseif sender.kind == 'operator'
      or (sender.host == 'local' and sender.id == '' and sender.alias == 'operator') then
    return 'user'
  elseif sender.host == 'local' and sender.alias == 'schedule' then
    return 'Butler schedule'
  end
  local name = sender.alias or sender.session
  if type(name) ~= 'string' or name == '' then return end
  if sender.host == 'local' then
    if type(sender.id) ~= 'string' or sender.id == '' then return end
    name = 'Butler session ' .. name
  else
    name = name .. ' (' .. tostring(sender.host) .. ')'
  end
  if not utf8.len(name) or name:find('[%c]') or name:find('\194[\128-\159]') then return end
  if #name > 48 then return name:sub(1, utf8.offset(name, 0, 46) - 1) .. '…' end
  return name
end

local function prompt_renderer(row, message)
  if message.receipt_of then return end
  local sender = sender_name(message.from, message.matrix)
  local time, id = message.created_at, row.message_id
  local text = row.body
  local delivery = row.delivery and remuda.json.decode(row.delivery)
  local resent = type(delivery) == 'table' and delivery.resent
  if resent then
    local forwarder = sender_name(resent.from)
    if not forwarder or not sender then return end
    if type(text) ~= 'string' then return end
    text = 'Forwarded message from ' .. sender .. ':\n' .. text
    if type(row.note) == 'string' and row.note ~= '' then text = row.note .. '\n\n' .. text end
    time, sender = resent.date, 'forwarded by ' .. forwarder
  end
  if not sender or type(time) ~= 'string' or not time:match('^%d%d%d%d%-%d%d%-%d%dT%d%d:%d%d:%d%dZ$')
      or type(id) ~= 'string' or #id > 32 or not id:match('^%w+$')
      or type(text) ~= 'string' or text == '' then return end
  text = text:gsub('\r\n', '\n')
  if not utf8.len(text) or text:find('[%z\1-\9\11-\31\127]')
      or text:find('\194[\128-\159]') then return end
  local named_sender = sender ~= 'user'
  return function(body_bytes, reply_command)
    local reply = reply_command == false and ' · reply to ' or ' · reply via remuda butler reply '
    local footer = '\n\nmessage from ' .. sender .. ' at ' .. time .. reply .. id
    if #text <= body_bytes then return text .. footer, 'full' end
    -- utf8.offset(…, 0, …) backs up to the start of a code point at the cut.
    local cut = utf8.offset(text, 0, body_bytes + 1) - 1
    return text:sub(1, cut) .. '…' .. footer .. '\nFull message: remuda butler inbox ' .. id, 'preview'
  end, named_sender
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
      local render = prompt_renderer(row, message)
      if render then
        local text, mode = render(BODY_BYTES)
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
  if type(text) ~= 'string' or #text > BODY_BYTES + 224 or config.hash(text) ~= attempt.digest then
    error('ready delivery confirmation must match the exact pulled text', 0)
  end
  if attempt.confirmed ~= 1 then
    local ok, commit_error = mail.confirm_inline(recipient, token_value, attempt)
    if not ok then db_error('confirm', commit_error) end
  end
  return {status='confirmed', message_id=attempt.message_id}
end

local function trace_offer(job, stage, detail)
  local reason = type(detail) == "string" and detail:match("^[a-z0-9_]+$") and detail or "-"
  config.trace("inline_offer_" .. stage, "message=" .. job.message_id
    .. " instance=" .. job.instance_id .. " reason=" .. reason)
end

local function owns_reservation(recipient, id)
  local ok, reserved = pcall(mail.inline_reserved, recipient, id)
  return not ok or reserved ~= false
end

-- A refusal keeps the durable copy unread. An uncertain result retains its
-- attempt fence so the same message cannot be submitted twice.
function M.present(agent, job)
  local alias = agent.alias
  local recipient, id, instance = job.recipient, job.message_id, job.instance_id
  local row, read_error = mail.operator_message(recipient, id)
  if read_error then db_error('read', read_error) end
  if not row or row.is_read ~= 0 then return false, 'already_read_or_missing' end
  local message = remuda.json.decode(row.envelope)
  if type(message) ~= 'table' then return false, 'invalid_envelope' end
  local render, named_sender = prompt_renderer(row, message)
  if not render then return false, 'input_not_renderable' end
  local attempt, digest, saved
  local function reserve(text, mode)
    if attempt or config.bus.agents[alias] ~= agent or agent.id ~= recipient
        or agent.instance_id ~= instance then return end
    digest = mode == 'full' and config.hash(text) or ''
    attempt = token()
    local err
    saved, err = mail.claim_inline_offer(recipient, id, instance, attempt, digest, message)
    if saved == nil then db_error('claim', err) end
    if saved == 1 then return attempt end
  end
  local returned, outcome, mode, detail = pcall(config.receiver.offer, alias, agent, id, render, reserve, named_sender)
  if not returned then return attempt and 'uncertain' or false, 'transport_error' end
  if saved == 0 then return owns_reservation(recipient, id) and 'uncertain' or nil, 'offer_not_claimed' end
  if saved ~= 1 then return false, detail or 'offer_not_claimed' end
  if outcome == 'definitely_not_written' then
    return mail.release_inline(recipient, attempt) ~= 1 and 'uncertain' or nil, detail or 'not_written'
  end
  if outcome == 'submitted' or outcome == 'queued' then
    if mail.complete_inline_unread(recipient, attempt) == 1 then return outcome end
    return 'uncertain'
  end
  if outcome == 'presented' and config.bus.agents[alias] == agent
      and agent.instance_id == instance and principal.live(agent) then
    if mode == 'preview' then
      if mail.complete_inline_unread(recipient, attempt) == 1 then return 'presented' end
    elseif mode == 'full' and digest ~= '' then
      local record = mail.inline_attempt(recipient, attempt)
      if record and record.instance_id == instance and record.digest == digest
          and mail.confirm_inline(recipient, attempt, record) then return 'presented' end
    end
  end
  return 'uncertain', detail
end

local function current(agent, job)
  return agent and agent.id == job.recipient and agent.instance_id == job.instance_id
    and principal.enforcing(agent) and principal.live(agent)
end

local function run_offer(job)
  local identity = config.bus.identity_ids[job.recipient]
  local agent = identity and config.bus.agents[identity.alias]
  trace_offer(job, "started")
  local result, reason
  if current(agent, job) then
    result, reason = M.present(agent, job)
  else
    reason = "session_unavailable"
  end
  if result then trace_offer(job, result, reason); return end
  local settled, err = mail.settle_inline_offer(job.recipient, job.message_id, job.instance_id)
  if settled == nil then db_error('settle', err) end
  trace_offer(job, 'left_in_inbox', reason)
end

function M.tick()
  local ok, jobs, err = pcall(mail.inline_offers, 1)
  if not ok or not jobs then
    config.trace('inline_offer_list_error', tostring(ok and err or jobs))
    return
  end
  local job = jobs[1]
  if job and not pcall(run_offer, job) then trace_offer(job, 'error', 'offer_failed') end
end

function M.tick_health()
  local tick = config.receiver.tick_health
  if tick and not pcall(tick) then config.trace("inline_health_error", "tick_failed") end
end

function M.probe_result(line)
  if config.receiver.probe_result then config.receiver.probe_result(line) end
end

function M.owns_notice(alias, id)
  -- Do not replay a pre-cutover pointer from an old in-memory timer or journal.
  if id ~= nil and mail.find_message(id) then return true end
  local agent = config.bus.agents[alias]
  if not agent then return false end
  local ok, pending = pcall(mail.inline_offer_pending, agent.id, id)
  return not ok or pending ~= false or owns_reservation(agent.id, id)
end

remuda._butler_inline_mail = M
