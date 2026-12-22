-- Local operator choices. No instruction or workspace comes from a Drive title.
local M = {}
local function db()
  local store = remuda.butler.task_roles.db()
  assert(store:exec([[CREATE TABLE IF NOT EXISTS task_starts(
    ticket TEXT PRIMARY KEY, task TEXT UNIQUE, kind TEXT, request TEXT, state TEXT)]],{}))
  return store
end

function M.workspace()
  local home = assert(remuda._butler_paths.data_home, "No local data home")
  local parent = assert(remuda.fs.realpath(home.."/remuda/butler/."))
  local dir = parent.."/work-"..remuda._butler_new_ulid()
  assert(remuda.fs.mkdir_new(dir)==true, "Cannot create a fresh workspace")
  return dir
end

function M.begin(v,create,start)
  assert(remuda._butler_identity.is_ulid(v.TICKET), "Refresh Tasks")
  assert(({codex=true,claude=true,opencode=true})[v.KIND], "Choose an installed agent")
  assert(v.TEXT:match("%S") and #v.TEXT<=4096, "Describe the work in up to 4096 bytes")
  local store=db()
  local prior=assert(store:query("SELECT * FROM task_starts WHERE ticket=?",{v.TICKET}))[1]
  if prior then
    assert(prior.kind==v.KIND and prior.request==v.TEXT,"Refresh Tasks before starting another request")
    assert(prior.state=="sent","Delivery uncertain. Inspect Tasks before retrying: "..prior.task)
    return prior.task
  end
  local id=remuda._butler_new_ulid()
  assert(store:exec("INSERT INTO task_starts VALUES(?,?,?,?,?)",{v.TICKET,id,v.KIND,v.TEXT,"pending"}))
  create("Task "..id:sub(-8),id)
  start({ID=id,KIND=v.KIND,TEXT=v.TEXT,DIR=M.workspace()})
  assert(store:exec("UPDATE task_starts SET state='sent' WHERE ticket=?",{v.TICKET}))
  return id
end

function M.title(id)
  local row=assert(db():query("SELECT request FROM task_starts WHERE task=?",{id}))[1]
  if row then return row.request:sub(1,(utf8.offset(row.request,61) or #row.request+1)-1) end
end
remuda.butler.task_flow=M
