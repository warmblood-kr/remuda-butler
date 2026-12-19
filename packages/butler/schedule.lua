-- Persistent schedules: fixed texts that arrive as ordinary mail at wall-clock
-- times. parse and last_due are pure and read the clock only through the
-- `fields` function they are given; load and save keep <mail_root>/schedules.json.
local M = {}
local floor = math.floor

-- Days since 1970-01-01 of a proleptic Gregorian date.
function M.days_from_civil(y, m, d)
  if m <= 2 then y = y - 1 end
  local era = floor((y >= 0 and y or y - 399) / 400)
  local yoe = y - era * 400
  local doy = floor((153 * (m + (m > 2 and -3 or 9)) + 2) / 5) + d - 1
  return era * 146097 + yoe * 365 + floor(yoe / 4) - floor(yoe / 100) + doy - 719468
end

-- Grammar: `M H * * *` with M = N (0-59) or */N and H = N (0-23) or *. A step
-- restarts each hour, so only divisors of 60 that are at least 5 keep the gap.
local STEPS = { [5] = true, [6] = true, [10] = true, [12] = true, [15] = true, [20] = true, [30] = true }
local function number(text, max)
  if not text:match("^%d%d?$") then return nil end
  local value = tonumber(text)
  if value <= max then return value end
end

-- parse(spec) -> rule | nil, reason. rule = { spec, minute | step, hour | nil }.
function M.parse(spec)
  if type(spec) ~= "string" then return nil, "schedule must be text" end
  if spec:find("%c") then return nil, "schedule must not contain control characters" end
  local fields = {}
  for field in (spec .. " "):gmatch("([^ ]*) ") do fields[#fields + 1] = field end
  if #fields ~= 5 then return nil, "schedule needs five fields separated by single spaces: M H * * *" end
  for i = 3, 5 do
    if fields[i] ~= "*" then return nil, "day, month and weekday must be *" end
  end
  local rule = { spec = spec }
  local step = fields[1]:match("^%*/(.*)$")
  if step then
    rule.step = number(step, 59)
    if not (rule.step and STEPS[rule.step]) then
      return nil, "minute step must be */N with N one of 5, 6, 10, 12, 15, 20, 30 (a step that divides 60 keeps every gap at least 5 minutes)"
    end
  else
    rule.minute = number(fields[1], 59)
    if not rule.minute then return nil, "minute must be 0-59 or */N" end
  end
  if fields[2] ~= "*" then
    rule.hour = number(fields[2], 23)
    if not rule.hour then return nil, "hour must be 0-23 or *" end
  end
  return rule
end

local function matches(rule, tod)
  if rule.hour and floor(tod / 60) ~= rule.hour then return false end
  local minute = tod % 60
  if rule.step then return minute % rule.step == 0 end
  return minute == rule.minute
end

local function wall(t)
  return M.days_from_civil(t.year, t.month, t.day) * 1440 + t.hour * 60 + t.min
end

local function default_fields(t) return os.date("*t", t) end

local LOOKBACK_MINUTES = 25 * 60

-- last_due(rule, now, fields) -> slot | nil. The slot is the UTC epoch minute
-- of the latest wall-clock time at or before `now` that the rule names.
-- `fields(t)` returns the local calendar fields of epoch second t (os.date("*t")
-- by default). A wall time a clock change skipped is due at the first minute
-- after the gap; a repeated one is due again in its second pass.
function M.last_due(rule, now, fields)
  fields = fields or default_fields
  local top = floor(now / 60)
  local current = fields(top * 60)
  for slot = top, top - LOOKBACK_MINUTES, -1 do
    local before = fields((slot - 1) * 60)
    if matches(rule, current.hour * 60 + current.min) then return slot end
    for k = 1, wall(current) - wall(before) - 1 do
      if matches(rule, (before.hour * 60 + before.min + k) % 1440) then return slot end
    end
    current = before
  end
end

M.VERSION = 4
local EXPANDED_VERSION = 3
local ONCE_VERSION = 2
M.LEGACY_VERSION = 1
-- path -> occurrence key -> { slot, message }: one-shot deliveries whose send
-- succeeded but whose file save failed. Process-lifetime only.
local once_latch = {}
local LEGACY_LIMIT = 16
M.MAX_SCHEDULES = 50
M.MAX_TEXT_BYTES = 2048
local MAX_FILE_BYTES = 256 * 1024
local MAX_COMPLETIONS = 32
local MAX_COMPLETIONS_FILE_BYTES = 512 * 1024
local MAX_MINUTE = 4223371679 -- 9999-12-31T23:59 as epoch minutes

-- Text taken from a file or a caller is shown and traced only through safe:
-- control, C1, bidi, zero-width and tag characters become spaces and the
-- result is cut to `limit` bytes (default 200) on a character boundary.
local INVISIBLE = { "%c", "\194[\128-\159]", "\226\128[\139-\143\168-\174]", "\226\129[\160-\164\166-\169]",
  "\239\187\191", "\243\160[\128-\191][\128-\191]" }
function M.shortened(text, limit)
  if #text <= limit then return text end
  local cut = limit - 3
  while cut > 0 and text:byte(cut + 1) >= 128 and text:byte(cut + 1) < 192 do cut = cut - 1 end
  return text:sub(1, cut) .. "..."
end
function M.safe(value, limit)
  local text = tostring(value == nil and "" or value)
  for _, pattern in ipairs(INVISIBLE) do text = text:gsub(pattern, " ") end
  return M.shortened(text, limit or 200)
end

function M.valid_name(name)
  if type(name) == "string" and name:match("^[a-z0-9-]+$") and #name <= 32 then return true end
  return nil, "name must be 1-32 characters of a-z, 0-9 and -"
end

-- Newlines are the only control characters a text may carry.
function M.valid_text(text)
  if type(text) ~= "string" or text == "" then return nil, "text must not be empty" end
  if #text > M.MAX_TEXT_BYTES then return nil, "text exceeds " .. M.MAX_TEXT_BYTES .. " bytes" end
  if text:gsub("\n", ""):find("%c") or text:find("\194[\128-\159]") then
    return nil, "text must not contain control characters"
  end
  return true
end

function M.valid_target(target)
  if type(target) == "string" and #target <= 64 and target:match("^[%w._-]+$") then return true end
  return nil, "target must be a session alias"
end

-- check(entry) -> true | nil, reason. The fields a stored schedule must carry.
function M.check(entry)
  if type(entry) ~= "table" then return nil, "not a record" end
  local ok, err = M.valid_name(entry.name)
  if not ok then return nil, err end
  ok, err = M.parse(entry.spec)
  if not ok then return nil, err end
  ok, err = M.valid_target(entry.target)
  if not ok then return nil, err end
  ok, err = M.valid_text(entry.text)
  if not ok then return nil, err end
  if entry.once ~= nil and type(entry.once) ~= "boolean" then
    return nil, "once must be a boolean"
  end
  if entry.once_fired ~= nil and type(entry.once_fired) ~= "boolean" then
    return nil, "once_fired must be a boolean"
  end
  if entry.once_fired and entry.once ~= true then
    return nil, "once_fired requires once"
  end
  if entry.occurrence_id ~= nil and (type(entry.occurrence_id) ~= "string" or entry.occurrence_id == ""
      or #entry.occurrence_id > 64 or entry.occurrence_id:find("%c")) then
    return nil, "occurrence_id must be short text"
  end
  local by, last = entry.created_by, entry.last_message
  if type(by) ~= "string" or #by > 64 or by:find("%c") then return nil, "created_by must be short text" end
  if entry.recipient_id ~= nil and (type(entry.recipient_id) ~= "string" or entry.recipient_id == ""
      or #entry.recipient_id > 64 or entry.recipient_id:find("%c")) then
    return nil, "recipient_id must be short text"
  end
  if last ~= nil and (type(last) ~= "string" or #last > 64 or last:find("%c")) then
    return nil, "last_message must be a message id"
  end
  local created = entry.created_at
  if created ~= nil and (type(created) ~= "string" or #created > 40 or created:find("%c")) then
    return nil, "created_at must be short text"
  end
  local fired = entry.last_fired
  if type(entry.enabled) ~= "boolean" or type(fired) ~= "number" then
    return nil, "enabled and last_fired are required"
  end
  -- Whole minutes up to the year 9999; written so doubles and Lua 5.4 agree.
  if not (fired == floor(fired) and fired >= 0 and fired <= MAX_MINUTE) then
    return nil, "last_fired must be a whole minute count from 0 to " .. MAX_MINUTE
  end
  return true
end

-- find(list, name) -> index, entry
function M.find(list, name)
  for index, entry in ipairs(list) do
    if entry.name == name then return index, entry end
  end
end

-- add(list, entry) -> true | nil, reason: appends a checked, unique entry.
function M.add(list, entry)
  local ok, err = M.check(entry)
  if not ok then return nil, err end
  if M.find(list, entry.name) then return nil, "a schedule named " .. entry.name .. " exists" end
  if #list >= M.MAX_SCHEDULES then return nil, "at most " .. M.MAX_SCHEDULES .. " schedules" end
  list[#list + 1] = entry
  return true
end

-- remove(list, name) -> true | nil
function M.remove(list, name)
  local index = M.find(list, name)
  if index then table.remove(list, index) return true end
end

-- Only workspace submissions have an ID that a client can retry.
function M.workspace_creation(entry)
  return type(entry.occurrence_id) == "string"
    and #entry.occurrence_id == 42 and entry.occurrence_id:match("^workspace%-(%x+)$") or nil
end

-- load(path, trace) -> list, problem, dropped, completed workspace submissions.
-- An absent file is an empty list. A file that cannot be opened, is oversized, corrupt or of another
-- version is also an empty list, with `problem` naming why and a trace line.
-- A bad record inside a good file is dropped with a trace line and counted in
-- `dropped`; the rest of that file still loads.
function M.load(path, raw)
  local function trace(event, detail) (raw or function() end)(event, M.safe(detail)) end
  if not path then return {} end
  local file, open_error, code = io.open(path, "rb")
  if not file then
    if code == 2 or tostring(open_error):find("No such file", 1, true) then return {} end
    local reason = tostring(open_error)
    if reason:sub(1, #path + 2) == path .. ": " then reason = reason:sub(#path + 3) end
    local problem = "cannot be opened: " .. M.safe(reason, 100)
    trace("schedule_file_unusable", problem)
    return {}, problem
  end
  local bytes = file:read(MAX_COMPLETIONS_FILE_BYTES + 1)
  file:close()
  local problem, doc, version
  if not bytes or #bytes > MAX_COMPLETIONS_FILE_BYTES then
    problem = "file is empty or larger than " .. MAX_COMPLETIONS_FILE_BYTES .. " bytes"
  else
    local decoded, value = pcall(remuda.json.decode, bytes)
    doc = decoded and value
    if type(doc) ~= "table" or type(doc.schedules) ~= "table" then problem = "file is not a schedule record"
    elseif doc.version ~= M.VERSION and #bytes > MAX_FILE_BYTES then
      problem = "file is larger than " .. MAX_FILE_BYTES .. " bytes"
    elseif doc.version ~= M.LEGACY_VERSION and doc.version ~= ONCE_VERSION
      and doc.version ~= EXPANDED_VERSION and doc.version ~= M.VERSION then
      problem = "unknown version " .. M.safe(doc.version, 40)
    else version = doc.version end
  end
  local completed
  if not problem and version == M.VERSION then
    completed = doc.completed
    if type(completed) ~= "table" or #completed > MAX_COMPLETIONS then
      problem = "invalid completed workspace schedules"
    else
      local seen = {}
      local count = #completed
      for index, entry in pairs(completed) do
        local id = type(index) == "number" and index >= 1 and index <= count and index == floor(index)
          and M.check(entry) and entry.once_fired and M.workspace_creation(entry)
        if not id or seen[id] then
          problem = "invalid completed workspace schedule"
          break
        end
        seen[id] = true
      end
    end
  end
  if problem then
    trace("schedule_file_unusable", problem)
    return {}, problem
  end
  local list, dropped = {}, 0
  for _, entry in ipairs(doc.schedules) do
    local valid, err = M.check(entry)
    if valid and version == M.LEGACY_VERSION and (entry.once ~= nil or entry.once_fired ~= nil) then
      valid, err = nil, "once requires version " .. ONCE_VERSION
    end
    if valid and M.find(list, entry.name) then valid, err = nil, "duplicate name" end
    if valid and #list >= M.MAX_SCHEDULES then valid, err = nil, "over the schedule limit" end
    if valid then list[#list + 1] = entry
    else
      dropped = dropped + 1
      trace("schedule_entry_dropped", tostring(type(entry) == "table" and entry.name) .. ": " .. err)
    end
  end
  return list, nil, dropped, completed
end

-- save(path, list, completed) -> true | nil, err, active, receipts
function M.save(path, list, completed)
  if not path then return nil, "no mail root" end
  local active, receipts = {}, {}
  for _, receipt in ipairs(completed or {}) do receipts[#receipts + 1] = receipt end
  for _, entry in ipairs(list) do
    if not entry.once_fired then
      active[#active + 1] = entry
    elseif M.workspace_creation(entry) then
      receipts[#receipts + 1] = entry
      if #receipts > MAX_COMPLETIONS then table.remove(receipts, 1) end
    end
  end
  -- Version 4 also keeps an older writer from dropping the replay receipts.
  local version = #active > LEGACY_LIMIT and EXPANDED_VERSION or M.LEGACY_VERSION
  if #receipts > 0 then version = M.VERSION end
  if version == M.LEGACY_VERSION then
    for _, entry in ipairs(active) do
      if entry.once then version = ONCE_VERSION; break end
    end
  end
  local doc = { version = version, schedules = remuda.json.array(active) }
  if #receipts > 0 then doc.completed = remuda.json.array(receipts) end
  local encoded, text = pcall(remuda.json.encode, doc)
  if not encoded then return nil, text end
  local root = path:match("^(.*)/[^/]+$")
  if root then pcall(remuda.mkdir, root) end
  local saved, err = remuda.fs.write_atomic(path, text, { private = true })
  return saved, err, active, receipts
end


-- Firing. `env` carries the seams: path, trace(event, detail), fields (a
-- local-time function for last_due), resolve(target) -> alias or error,
-- unread(alias, message_id) -> boolean and send(alias, text, subject) ->
-- summary, message_id. The sender is not an argument: it is fixed where
-- `send` is bound.

-- occurrence_key(entry) -> stable key for the live delivery latch. A removed
-- and re-added schedule gets a new occurrence_id, so its old latch cannot
-- suppress the new entry.
function M.occurrence_key(entry)
  if type(entry.occurrence_id) == "string" and entry.occurrence_id ~= "" then return entry.occurrence_id end
  return tostring(entry.name) .. ":" .. tostring(entry.created_at or "")
end

-- due_slot(entry, now, fields) -> slot | nil: the slot to fire, if any.
function M.due_slot(entry, now, fields)
  if not entry.enabled or entry.last_fired >= floor(now / 60) then return nil end
  local rule = M.parse(entry.spec)
  local slot = rule and M.last_due(rule, now, fields)
  if slot and slot > entry.last_fired then
    -- A one-shot entry that already delivered never fires again. If delivery
    -- failed, once_fired stays false and the same slot retries on the next tick.
    if entry.once and entry.once_fired then return nil end
    return slot
  end
end

-- compose(entry) -> subject, text: preserve the task under its schedule marker.
function M.compose(entry)
  local subject = "[schedule " .. entry.name .. "]"
  return subject, subject .. "\n\n" .. entry.text
end

-- fire(env, list, entry, slot, completed) -> id, saved, sent. A recurring entry records
-- the slot before anything is sent, so a failure, a skip or a restart never
-- repeats it. A one-shot entry stays pending until a send succeeds, then
-- is removed from the store; a crash before that save can deliver it twice.
-- `sent` is true only when a message actually left, even if its id is nil.
function M.fire(env, list, entry, slot, completed)
  local function trace(event, detail) env.trace(event, M.safe(detail)) end
  local once = entry.once == true
  local saved, err
  if not once then
    entry.last_fired = slot
    saved, err = M.save(env.path, list, completed)
    if not saved then
      trace("schedule_save_failed", entry.name .. ": " .. tostring(err))
      return nil
    end
  end
  local resolved, alias = pcall(env.resolve, entry.target)
  if not resolved then
    trace("schedule_target_absent", entry.name .. " -> " .. entry.target)
    return nil
  end
  if entry.recipient_id ~= nil then
    local identified, id = pcall(env.resolve_id, alias)
    if not identified or type(id) ~= "string" or id == "" or id ~= entry.recipient_id then
      trace("schedule_target_identity_mismatch", entry.name .. " -> " .. entry.target)
      return nil
    end
  end
  if entry.last_message and env.unread(alias, entry.last_message) then
    trace("schedule_unread_skip", entry.name .. " slot=" .. slot)
    return nil
  end
  local subject, text = M.compose(entry)
  local sent, summary, id = pcall(env.send, alias, text, subject)
  if not sent then
    trace("schedule_send_failed", entry.name .. ": " .. tostring(summary))
    return nil
  end
  trace("schedule_fired", entry.name .. " slot=" .. slot .. " message=" .. tostring(id))
  if once then
    entry.once_fired = true
    entry.enabled = false
    entry.last_fired = slot
  end
  entry.last_message = id
  saved, err = M.save(env.path, list, completed)
  if not saved then trace("schedule_save_failed", entry.name .. ": " .. tostring(err)) end
  return id, saved == true, true
end

-- Remove legacy completions and recipients with a durable end record.
local function prune(env, list, completed, trace)
  local kept, ended = {}, {}
  local has_completion = false
  for _, entry in ipairs(list) do
    if entry.once_fired then
      -- Pass the completed record through save so it can retain the workspace receipt.
      has_completion = true
      kept[#kept + 1] = entry
    elseif env.recipient_ended and env.recipient_ended(entry) then
      ended[#ended + 1] = entry
    else
      kept[#kept + 1] = entry
    end
  end
  if #ended == 0 and not has_completion then return list, completed end
  local saved, err, active, receipts = M.save(env.path, kept, completed)
  if not saved then
    trace("schedule_save_failed", "schedule cleanup: " .. tostring(err))
    return nil
  end
  for _, entry in ipairs(ended) do
    env.trace("schedule_recipient_ended", M.safe(entry.name .. " -> " .. entry.target))
  end
  return active, receipts
end

-- tick(env, now) -> number fired. Reads the file each time, so a reload or a
-- restart holds no state; a load problem is traced once, not every tick.
function M.tick(env, now)
  env.seen = env.seen or {}
  local function once(event, detail)
    detail = M.safe(detail)
    local key = event .. " " .. detail
    if env.seen[key] then return end
    env.seen[key] = true
    env.trace(event, detail)
  end
  local list, problem, dropped, completed = M.load(env.path, once)
  -- An unreadable or invalid file is no evidence that an entry was removed.
  -- Return without firing, saving, or pruning: the latch must outlive a
  -- transient read error, or the pending file would resend on recovery.
  if problem then return 0 end
  if dropped == 0 then
    list, completed = prune(env, list, completed, once)
    if not list then return 0 end
  end
  -- A successful one-shot send whose save failed must not send again while this
  -- module image lives. The latch is keyed by store path and occurrence_id, retries
  -- only the save, and is cleared once the file records the delivery. A module
  -- reload or restart loses it; that is the documented duplicate window. It is
  -- module state rather than env state so a caller that rebuilds its env table
  -- cannot forget a delivery it already made. A file with any dropped record
  -- is not proof of removal either, so pruning waits for a clean load.
  local path = env.path or ""
  local delivered = once_latch[path]
  if not delivered then delivered = {}; once_latch[path] = delivered end
  local present = {}
  local fired = 0
  for _, entry in ipairs(list) do
    local key = M.occurrence_key(entry)
    present[key] = true
    local pending = delivered[key]
    if pending and entry.once then
      if entry.once_fired then
        delivered[key] = nil
      else
        entry.once_fired = true
        entry.enabled = false
        entry.last_fired = pending.slot
        if type(pending.message) == "string" then entry.last_message = pending.message end
        local saved, err = M.save(env.path, list, completed)
        if saved then delivered[key] = nil
        else once("schedule_save_failed", entry.name .. ": " .. tostring(err)) end
      end
    else
      if pending then delivered[key] = nil end
      local ran, message, persisted, sent, slot = pcall(function()
        local due = M.due_slot(entry, now or os.time(), env.fields)
        if not due then return nil end
        local id, saved, delivered = M.fire(env, list, entry, due, completed)
        return id, saved, delivered, due
      end)
      if not ran then once("schedule_fire_error", entry.name .. ": " .. tostring(message))
      elseif sent then
        fired = fired + 1
        if entry.once and persisted == false then
          delivered[key] = { slot = slot, message = message }
        end
      end
    end
  end
  if dropped == 0 then
    for key in pairs(delivered) do
      if not present[key] then delivered[key] = nil end
    end
  end
  if next(delivered) == nil then once_latch[path] = nil end
  return fired
end

if remuda and remuda.butler then remuda.butler.schedule = M end
return M
