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

local function show(id)
  local path = root(id)
  return title(check(remuda.vfs.read(path .. marker))) .. "\n" .. path .. "artifacts/"
end

local actions = {create = create, list = list, show = show}
M.usage = '  remuda butler task create "TITLE" | list | show ID'
function M.cli(args, principal)
  local verb = args[2]
  if not verb or verb == "--help" then return M.usage end
  if principal.tag ~= "operator" and principal.tag ~= "member" then
    return remuda.fail("Unknown Butler caller", 1)
  end
  if not actions[verb] or #args ~= (verb == "list" and 2 or 3) then return remuda.fail(M.usage, 1) end
  local ok, result = pcall(actions[verb], args[3])
  if not ok then return remuda.fail(tostring(result), 1) end
  return result
end
remuda.butler.task_space = M
