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

function M.load(path, listed)
  local next_event, count = {}, 0
  local events = path .. ".task/events/"
  local rows = listed or assert(remuda.vfs.list(events))
  assert(#rows <= 256, "Task history needs compaction")
  for _, row in ipairs(rows) do
    local id = row.path:match("/events/([^/]+)%.json$")
    assert(remuda._butler_identity.is_ulid(id), "Invalid event path")
    local event = read_event(row, id)
    assert(not next_event[event.parent], "Concurrent task transitions; review both events")
    next_event[event.parent], count = event, count + 1
  end
  local head = {id = "root", state = "open"}
  local history, reviewed, archive, archived_at = {}, nil, nil, nil
  while next_event[head.id] do
    local event = next_event[head.id]
    assert(event.state == (head.state == "open" and "completed" or "open"), "Invalid transition")
    if event.files then
      reviewed, archive = event.files, event.copied and event.id or nil
      archived_at = archive and event.at or nil
    end
    history[#history + 1] = event.id .. "  " .. event.state
    next_event[head.id], head, count = nil, event, count - 1
  end
  assert(count == 0, "Incomplete task history; wait for Drive sync")
  return head, history, reviewed, archive, archived_at
end

local function copy_uri(path, version, file)
  local base = path .. "artifacts/"
  local source = "remuda:///" .. file.path
  assert(source:sub(1,#base)==base, "Invalid task artifact path")
  return path .. ".task/reviews/" .. version .. "/" .. source:sub(#base+1)
end

local function verified(uri, sha)
  local row = assert(remuda.vfs.stat(uri), "Review copy unavailable")
  require_local(row)
  assert(row.sha256==sha, "Review copy changed")
  return uri
end

function M.copies(path, files, version)
  local result = {}
  if version then
    for _, file in ipairs(files) do
      result[#result+1] = verified(copy_uri(path,version,file),file.sha256)
    end
  end
  return remuda.json.array(result)
end

local function inventory(path, event, write)
  local files, total = {}, 0
  local rows = assert(remuda.vfs.list(path .. "artifacts/"))
  assert(#rows<=128, "Review at most 128 artifacts at once")
  for _, row in ipairs(rows) do
    require_local(row)
    total = total + row.size
    assert(total<=8*1024*1024, "Review larger artifacts outside the cleanup flow")
    files[#files + 1] = {path = row.path, version = row.version, sha256 = row.sha256}
  end
  event.files, event.copied = remuda.json.array(files), true
  assert(#remuda.json.encode(event)<=65536,"Artifact inventory too large")
  for _, file in ipairs(files) do
    local uri = copy_uri(path,event.id,file)
    write(uri, assert(remuda.vfs.read("remuda:///" .. file.path)))
    verified(uri,file.sha256)
  end
  assert(#M.compare(path,files)==0,"Artifacts changed during review")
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

function M.transition(path, state, write, prepare)
  local head, events = M.load(path)
  if head.state == state then return state .. "  " .. path end
  assert(#events < 256, "Task history needs compaction")
  local event = {parent = head.id, id = remuda._butler_new_ulid(), state = state, at = os.time()}
  if state == "completed" then inventory(path,event,write) end
  if prepare then prepare(event) end
  local body = remuda.json.encode(event)
  assert(#body <= 65536, "Artifact inventory too large")
  write(path .. ".task/events/" .. event.id .. ".json", body)
  assert(M.load(path).id == event.id, "Task changed; check history")
  return state .. "  " .. path .. " (local Drive)"
end
remuda.butler.task_history = M
