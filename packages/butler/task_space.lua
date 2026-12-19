-- A Drive space survives a session. Its contents are data, never instructions
-- to grant mail access, launch an agent, or remove a working directory.
local M = {}
local prefix = "remuda:///tasks/"
local marker = ".task/TASK.md"

local function check(ok, reason)
  if not ok then error(reason or "Drive unavailable", 0) end
  return ok
end

local function root(id)
  check(remuda._butler_identity.is_ulid(id), "Expected a task ID")
  return prefix .. id .. "/"
end

local function title(text)
  check(text and #text <= 240 and text:match("%S") and not text:find("%c"), "Expected a single-line task title (1–240 bytes)")
  return text
end

local function write(uri, text)
  check(remuda.vfs.put(uri, text))
  check(check(remuda.vfs.read(uri)) == text, "Drive readback mismatch at " .. uri)
end

local function create(text)
  local id = remuda._butler_new_ulid()
  local path = root(id)
  check(#check(remuda.vfs.list(path)) == 0, "Task already exists")
  write(path .. marker, title(text))
  return id .. "  " .. path
end

local function list()
  local lines = {}
  for _, row in ipairs(check(remuda.vfs.list(prefix))) do
    local id = row.path:match("^tasks/([^/]+)/%.task/TASK%.md$")
    if remuda._butler_identity.is_ulid(id) then
      local ok, name = pcall(title, remuda.vfs.read(root(id) .. marker))
      lines[#lines + 1] = id .. "  " .. (ok and name or "[unavailable]")
    end
  end
  table.sort(lines)
  return table.concat(lines, "\n")
end

local history = remuda.butler.task_history
local function existing(id)
  local path = root(id)
  local row = check(remuda.vfs.stat(path .. marker))
  check(row.size <= 240 and #row.conflicts == 0, "Invalid or conflicting task")
  return path, title(check(remuda.vfs.read(path .. marker)))
end

local function show(id)
  local path, name = existing(id)
  local head, log = history.load(path)
  local lines = {name .. "  [" .. head.state .. "]", path .. "artifacts/"}
  for _, row in ipairs(check(remuda.vfs.list(path .. "artifacts/"))) do
    lines[#lines + 1] = "remuda:///" .. row.path
  end
  for _, item in ipairs(log) do lines[#lines + 1] = item end
  return table.concat(lines, "\n")
end

local function save(id, name, body)
  local path = existing(id)
  check(history.load(path).state == "open", "Reopen this task first")
  check(name:match("^[^./\\][^/\\]*$") and not name:find("%c"), "Expected a file name")
  check(body and #body <= 65536, "Supply up to 64 KiB on stdin")
  local uri = path .. "artifacts/" .. remuda._butler_new_ulid() .. "/" .. name
  write(uri, body)
  return uri
end

local actions = {create = create, list = list, show = show, save = save,
  complete = function(id) return history.transition(existing(id), "completed", write) end,
  reopen = function(id) return history.transition(existing(id), "open", write) end}
M.usage = '  remuda butler task create "TITLE" | list | show ID | save ID NAME - | complete ID | reopen ID'
function M.cli(args, principal, stdin)
  local verb = args[2]
  if not verb or verb == "--help" then return M.usage end
  if principal.tag ~= "operator" and principal.tag ~= "member" then
    return remuda.fail("Unknown Butler caller", 1)
  end
  if (verb == "complete" or verb == "reopen") and principal.tag ~= "operator" then
    return remuda.fail("Only the operator can change task state", 1)
  end
  local arity = {list = 2, save = 5}
  if not actions[verb] or #args ~= (arity[verb] or 3) or (verb == "save" and args[5] ~= "-") then
    return remuda.fail(M.usage, 1)
  end
  local ok, result = pcall(actions[verb], args[3], args[4], stdin)
  if not ok then return remuda.fail(tostring(result), 1) end
  return result
end
remuda.butler.task_space = M
