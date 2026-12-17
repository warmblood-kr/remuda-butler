-- The authenticated MCP Inbox reads a bounded page and commits read/receipt
-- state using SQLite worker tickets. Lua owns rendering and reader identity.
local M = {}
local PAGE_SIZE = 16
local live = {}

local function prepare(rows, mail)
  local items, skipped = {}, {}
  for index = 1, math.min(#rows, PAGE_SIZE) do
    local row = rows[index]
    local ok, message = pcall(remuda.json.decode, row.envelope)
    if ok and type(message) == "table" and message.id == row.message_id
        and type(message.from) == "table" and type(row.body) == "string" then
      local decoded, delivery = pcall(remuda.json.decode, row.delivery)
      local resent = decoded and type(delivery) == "table" and delivery.resent
      if type(resent) == "table" then resent.note = row.note else resent = nil end
      local rendered, text = pcall(mail.render_message, message, row.body, resent)
      if rendered then
        items[#items + 1] = {
          id = row.message_id, text = text,
          receipt_id = mail.supports_read_receipt(message) and mail.new_message_id() or nil,
        }
      else
        skipped[#skipped + 1] = row.message_id
      end
    else
      skipped[#skipped + 1] = row.message_id
    end
  end
  return items, skipped
end

local function output(rows, items, skipped, changes, indexes, mail, id)
  local lines = {}
  for i, item in ipairs(items) do
    mail.cache_read(id, item.id)
    if changes[indexes[i]] == 1 then lines[#lines + 1] = item.text end
  end
  for _, invalid in ipairs(skipped) do
    lines[#lines + 1] = "message " .. invalid .. ": envelope unreadable, left unread"
  end
  if #rows > PAGE_SIZE then
    lines[#lines + 1] = "More unread mail. Continue with after=" .. rows[PAGE_SIZE].seq
  end
  return #lines > 0 and table.concat(lines, "\n") or "inbox empty"
end

function M.read(simple, mail, id, after, active)
  if not active() then error("Inbox caller is no longer active", 0) end
  if live[id] then error("An inbox read for this mailbox is already in progress", 0) end
  local recipient = mail.storage_key(id)
  local ticket, why = simple.store.unread_async(simple.db, recipient, after, PAGE_SIZE + 1)
  if not ticket then error("mail was not read: " .. tostring(why), 0) end
  local timer, writing, closed
  local function close()
    if closed then return end
    closed = true
    live[id] = nil
    if timer then timer:cancel() end
    ticket:cancel()
  end
  local response = remuda.pending({ timeout = 2, on_cancel = close })
  local started = remuda.clock()
  local function finish(text)
    close()
    response:resolve(0, text, "")
  end
  local function problem(reason)
    close()
    response:resolve(1, "", tostring(reason))
  end
  local function interrupt()
    return problem(writing and "Inbox commit outcome unknown. Read the current mailbox before retrying."
        or "Inbox query did not complete.")
  end
  local follow_up
  local function handle_page(rows)
    local items, skipped = prepare(rows, mail)
    if #items == 0 then
      return finish(output(rows, items, skipped, nil, nil, mail, id))
    end
    local next_ticket, err, indexes = simple.store.read_batch(simple.db, recipient, items)
    if not next_ticket then return problem("mail read-state was not saved: " .. tostring(err)) end
    ticket, writing = next_ticket, true
    follow_up = function(changes)
      finish(output(rows, items, skipped, changes, indexes, mail, id))
    end
  end
  live[id] = interrupt
  timer = remuda.every(0.025, function()
    if not active() or remuda.clock() - started >= 1500 then return interrupt() end
    local done, result, err = ticket:poll()
    if not done then return end
    if err then
      if writing and err:match("^uncertain:") then return problem("Inbox commit outcome unknown: " .. err) end
      return problem((writing and "mail read-state was not saved: " or "mail was not read: ") .. err)
    end
    local ok, failure = pcall(follow_up, result)
    if not ok and not closed then
      problem(writing and "Inbox commit outcome unknown: " .. tostring(failure) or failure)
    end
  end)
  follow_up = handle_page
  return response
end

function M.stop()
  while next(live) do
    local _, interrupt = next(live)
    interrupt()
  end
end

remuda._butler_inbox_async = M
