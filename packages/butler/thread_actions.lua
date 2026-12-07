-- Asynchronous, durable commands to the authenticating thread origin.
local config = assert(remuda._butler_managed_threads_config)
local simple, cluster = config.simple, remuda.cluster
local M, running = {}, {}
local MAX_RUNNING = 4

function M.command(node, operation, fields, id)
  local wire = fields or {}
  wire.version, wire.kind, wire.target_node = 4, "thread_command", node
  wire.id, wire.operation = id or config.mail.new_message_id(), operation
  local payload = remuda.json.encode(wire)
  cluster._peer_inbox_validate(payload)
  return {id=wire.id, node=node, payload=payload}
end

function M.enqueue(job, request)
  local saved, status = simple.store.enqueue_thread_command(simple.db, job.id, job.node, job.payload, request)
  if not saved then error("cannot queue the thread command: " .. tostring(status), 0) end
  if status == "rejected" then error("the thread origin rejected this reply", 0) end
  return request and saved or job.id
end

function M.supports_wire()
  if not cluster or type(cluster._peer_inbox_validate) ~= "function" then return false end
  local probe = {version=4, kind="thread_command", id="01ARZ3NDEKTSV4RRFFQ69G5FAV",
    target_node="SHA256:AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA", operation="probe"}
  local ok = pcall(cluster._peer_inbox_validate, remuda.json.encode(probe))
  return ok
end

local function unsupported(reason)
  reason = type(reason) == "string" and reason:match("^[^\r\n]+")
  return reason == "peer does not support group inbox v4" or reason == "runtime error: invalid peer inbox envelope"
    or reason == "Butler threaded peer inbox is unavailable"
    or reason == "runtime error: Butler managed threads are unavailable"
end

function M.tick()
  local store, db = simple.store, simple.db
  local active, now = 0, os.time()
  local function finish(job, status)
    local delay = math.min(60, 2 ^ math.min(job.attempts, 6))
    local ok, err = store.finish_thread_command(db, job.id, status, now + delay)
    if not ok then error("cannot update the thread command: " .. tostring(err), 0) end
  end
  for id, job in pairs(running) do
    local ok, ack, err = pcall(cluster._peer_inbox_poll, job.handle)
    if ok and not ack and not err then active = active + 1
    else
      running[id] = nil
      local status = ack and remuda.json.decode(ack).status or nil
      local unbinding = remuda.json.decode(job.payload).operation == "unbind"
      if unbinding and status ~= "accepted" then status = nil
      elseif unsupported(err) then status = "rejected" end
      finish(job, status)
    end
  end
  if active >= MAX_RUNNING then return end
  local rows, err = store.due_thread_commands(db, now, MAX_RUNNING * 2)
  if not rows then error("cannot read thread command queue: " .. tostring(err), 0) end
  for _, job in ipairs(rows) do
    if not running[job.id] then
      local ok, handle = pcall(cluster._peer_inbox_start, job.node, job.payload)
      if ok and type(handle) == "number" then
        job.handle, running[job.id] = handle, job
        active = active + 1
        if active >= MAX_RUNNING then break end
      else finish(job) end
    end
  end
end

remuda._butler_thread_actions = M
