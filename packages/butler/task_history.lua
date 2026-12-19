-- Each transition owns a new path. A stale peer may create a fork; never
-- infer the winner from a clock, or use a Drive record as cleanup authority.
local M = {}
local function require_local(row)
  assert(row["local"] and #row.conflicts == 0, "Unresolved Drive entry: " .. row.path)
end

local function read_event(row, id)
  require_local(row)
  assert(row.size <= 65536, "Oversized task event")
  local data = remuda.json.decode(assert(remuda.vfs.read("remuda:///" .. row.path)))
  assert(data.id == id and type(data.parent) == "string", "Invalid task event")
  return data
end

function M.load(path)
  local next_event, count = {}, 0
  local events = path .. ".task/events/"
  local rows = assert(remuda.vfs.list(events))
  assert(#rows <= 256, "Task history needs compaction")
  for _, row in ipairs(rows) do
    local id = row.path:match("/events/([^/]+)%.json$")
    assert(remuda._butler_identity.is_ulid(id), "Invalid event path")
    local event = read_event(row, id)
    assert(not next_event[event.parent], "Concurrent task transitions; review both events")
    next_event[event.parent], count = event, count + 1
  end
  local head = {id = "root", state = "open"}
  local history, reviewed = {}, nil
  while next_event[head.id] do
    local event = next_event[head.id]
    assert(event.state == (head.state == "open" and "completed" or "open"), "Invalid transition")
    reviewed = event.files or reviewed
    history[#history + 1] = event.id .. "  " .. event.state
    next_event[head.id], head, count = nil, event, count - 1
  end
  assert(count == 0, "Incomplete task history; wait for Drive sync")
  return head, history, reviewed
end

local function inventory(path)
  local files = {}
  for _, row in ipairs(assert(remuda.vfs.list(path .. "artifacts/"))) do
    require_local(row)
    files[#files + 1] = {path = row.path, version = row.version, sha256 = row.sha256}
  end
  return files
end

function M.compare(path, reviewed)
  local changes = {}
  if not reviewed then return changes end
  local current = {}
  for _, row in ipairs(assert(remuda.vfs.list(path .. "artifacts/"))) do current[row.path] = row end
  for _, saved in ipairs(reviewed) do
    local row = current[saved.path]
    if not row or not row["local"] or #row.conflicts > 0 then
      changes[#changes+1] = "Unavailable since review: " .. saved.path
    elseif row.sha256 ~= saved.sha256 or row.version ~= saved.version then
      changes[#changes+1] = "Changed since review: " .. saved.path
    end
    current[saved.path] = nil
  end
  for name in pairs(current) do changes[#changes+1] = "Added since review: " .. name end
  table.sort(changes)
  return changes
end

function M.transition(path, state, write)
  local head, events = M.load(path)
  if head.state == state then return state .. "  " .. path end
  assert(#events < 256, "Task history needs compaction")
  local event = {parent = head.id, id = remuda._butler_new_ulid(), state = state, at = os.time()}
  if state == "completed" then event.files = remuda.json.array(inventory(path)) end
  local body = remuda.json.encode(event)
  assert(#body <= 65536, "Artifact inventory too large")
  write(path .. ".task/events/" .. event.id .. ".json", body)
  assert(M.load(path).id == event.id, "Task changed; check history")
  return state .. "  " .. path .. " (local Drive)"
end
remuda.butler.task_history = M
