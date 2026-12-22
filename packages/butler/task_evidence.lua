-- Local decisions bind an immutable answer to two existing task artifacts.
-- No execution, deployment or cleanup follows from a verdict.
local M = {}
local json = remuda.json
local function db()
  local store = remuda.butler.task_journal.db()
  assert(store:exec([[CREATE TABLE IF NOT EXISTS task_evidence (
    task TEXT,entry TEXT,ticket TEXT UNIQUE,snapshot TEXT,approved INTEGER DEFAULT 0,
    PRIMARY KEY(task,entry))]],{}))
  return store
end

local function log(id,uri)
  local base = "remuda:///tasks/"..id.."/artifacts/"
  local version,name = uri:sub(#base+1):match("^([%w_-]+)/([^/]+)$")
  assert(uri:sub(1,#base)==base and version and name~="." and name~=".." and not name:find("[\\%c]"),
    "Choose a log in this task")
  local row = assert(remuda.vfs.stat(uri),"Missing log")
  assert(row["local"] and #row.conflicts==0 and row.size<=4096,"Resolve log or supply up to 4096 bytes")
  local data = json.decode(assert(remuda.vfs.read(uri)))
  local after = assert(remuda.vfs.stat(uri))
  assert(after.sha256==row.sha256 and after.version==row.version and #after.conflicts==0,"Log changed")
  local result = {uri=uri,sha=row.sha256,version=row.version}
  for _,key in ipairs({"build","environment","procedure","result","log"}) do
    local value = data[key]
    assert(type(value)=="string" and value:match("%S") and not value:find("%z"),"Missing log field: "..key)
    result[key] = value
  end
  return result
end

local function snapshot(id,before,after)
  local a,b = log(id,before),log(id,after)
  assert(a.build~=b.build and a.result=="fail" and b.result=="pass","Supply failing and passing builds")
  assert(a.environment==b.environment and a.procedure==b.procedure,"Repeat under matching conditions")
  return {before=a,after=b}
end

local function unchanged(a,b)
  return a.uri==b.uri and a.sha==b.sha and a.version==b.version
end

function M.submit(v)
  local pair = snapshot(v.ID,v.BASELINE,v.CANDIDATE)
  local store = db()
  local prior = assert(store:query("SELECT * FROM task_evidence WHERE task=? AND entry=?",{v.ID,v.ENTRY}))[1]
  if prior then
    local saved = json.decode(prior.snapshot)
    assert(unchanged(saved.before,pair.before) and unchanged(saved.after,pair.after),
      "Evidence already submitted. Ask a follow-up for a new comparison.")
    return prior.ticket
  end
  local ticket = remuda._butler_new_ulid()
  assert(store:exec("INSERT INTO task_evidence(task,entry,ticket,snapshot) VALUES(?,?,?,?)",
    {v.ID,v.ENTRY,ticket,json.encode(pair)}))
  return ticket
end

function M.approve(v)
  local store = db()
  local args = {v.ID,v.ENTRY,v.TICKET}
  local row = assert(store:query("SELECT * FROM task_evidence WHERE task=? AND entry=? AND ticket=?",args))[1]
  local saved = json.decode(assert(row,"Refresh the evidence").snapshot)
  if tonumber(row.approved)==1 then return v.TICKET end
  local pair = snapshot(v.ID,saved.before.uri,saved.after.uri)
  assert(unchanged(saved.before,pair.before) and unchanged(saved.after,pair.after),"Evidence changed")
  assert(store:exec("UPDATE task_evidence SET approved=1 WHERE task=? AND entry=? AND ticket=?",args))
  return v.TICKET
end

function M.attach(id,page)
  local store = db()
  local keys, marks = {id}, {}
  for _,item in ipairs(page.entries) do
    keys[#keys+1], marks[#marks+1] = item.entry,"?"
  end
  if #marks==0 then return page end
  local rows = assert(store:query("SELECT * FROM task_evidence WHERE task=? AND entry IN ("..
    table.concat(marks,",")..")",keys))
  local index = {}
  for _,row in ipairs(rows) do
    local proof = json.decode(row.snapshot)
    proof.ticket,proof.approved = row.ticket,tonumber(row.approved)==1
    index[row.entry] = proof
  end
  for _,item in ipairs(page.entries) do item.evidence=index[item.entry] end
  return page
end

remuda.butler.task_evidence = M
