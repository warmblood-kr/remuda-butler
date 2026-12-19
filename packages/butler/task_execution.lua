-- Local execution is authorized by an operator preview, never by a Drive file.
local M = {}
local teams = remuda.butler.task_team
local roles = remuda.butler.task_roles
local json = remuda.json
local function db()
  local store = roles.db()
  assert(store:exec([[CREATE TABLE IF NOT EXISTS task_execution (
    task TEXT, role TEXT, rev TEXT UNIQUE, config TEXT, PRIMARY KEY(task,role))]], {}))
  assert(store:exec([[CREATE TABLE IF NOT EXISTS task_runs (
    id TEXT PRIMARY KEY, task TEXT, role TEXT, rev TEXT, alias TEXT UNIQUE,
    member TEXT DEFAULT '', instance TEXT DEFAULT '', state TEXT DEFAULT 'starting')]], {}))
  return store
end

local tree = remuda.butler.task_worktree

local function config(id, role)
  local row = assert(db():query("SELECT config,rev FROM task_execution WHERE task=? AND role=?",
    {id,role}))[1]
  assert(row, "Prepare this role first")
  return json.decode(row.config), row.rev
end

local function latest(id,role)
  return assert(db():query([[SELECT * FROM task_runs WHERE task=? AND role=?
    ORDER BY rowid DESC LIMIT 1]], {id,role}))[1]
end

local function live(agent)
  local caller = remuda._butler_caller_principal
  return agent and caller.enforcing(agent) and caller.live(agent)
end

local function active(run)
  if not run or run.state == "closed" then return end
  local agent = remuda._butler_bus.agents[run.alias]
  assert(run.state ~= "starting", "Launch outcome unknown. Inspect sessions before reconciling.")
  if not agent then
    for _,s in ipairs(remuda.ls()) do
      assert(s.name ~= run.alias or not s.alive, "Unverified live session")
    end
    return
  end
  assert(live(agent) and agent.id == run.member and agent.instance_id == run.instance,
    "Session changed. Check its identity.")
  return agent
end

local function save(v,c)
  local rev = remuda._butler_new_ulid()
  assert(db():exec("INSERT OR REPLACE INTO task_execution VALUES(?,?,?,?)",
    {v.ID,v.ROLE,rev,json.encode(c)}))
  return rev
end

local function validate(v)
  local seat = teams.role(v.ID,v.ROLE)
  if seat then
    v.KIND, v.MODEL = seat.kind, seat.model
  end
  assert(v.ROLE:match("^[%w_-]+$") and #v.ROLE <= 48, "Expected a role slug")
  assert(({codex=true,claude=true,opencode=true})[v.KIND], "Choose codex, claude or opencode")
  assert(not active(latest(v.ID,v.ROLE)), "This role already has a live execution")
  assert(not v.MODEL or v.MODEL:match("^[%w_./:%-]+$"), "Invalid model")
end

function M.prepare(v)
  validate(v)
  local c = tree.inspect(v.DIR)
  c.kind, c.model = v.KIND, v.MODEL or "default"
  return save(v,c)
end

function M.isolate(v)
  validate(v)
  local origin = tree.inspect(v.DIR)
  local dir = origin.dir .. ".remuda-" .. remuda._butler_new_ulid()
  assert(not active(latest(v.ID,v.ROLE)), "Execution already active")
  tree.git(origin.dir,"worktree","add","--detach",dir,origin.head)
  local c = tree.inspect(dir)
  c.kind, c.model = v.KIND, v.MODEL or "default"
  c.owned, c.origin = true, origin.dir
  return save(v,c)
end

function M.retire(v)
  local c, rev = config(v.ID,v.ROLE)
  assert(rev == v.REVISION, "Review the workspace before retiring it")
  if c.archived then return c.dir end
  local run = latest(v.ID,v.ROLE)
  local agent = active(run)
  tree.check(c)
  tree.exclusive(c,run)
  if agent then
    assert(run.rev == rev and agent.cwd == c.dir, "Unexpected session workspace")
    assert(not next(agent.children or {}), "Close descendants first")
    return remuda._butler_close_member(run.alias,"butler",false,true)
  end
  if not c.owned then return "Kept existing workspace: " .. c.dir end
  local archived = c.dir .. ".archived"
  tree.git(c.origin,"worktree","move",c.dir,archived)
  c.dir, c.archived = archived, true
  save(v,c)
  return archived
end

function M.restore(v)
  local c, rev = config(v.ID,v.ROLE)
  assert(c.owned and c.archived and rev == v.REVISION, "Select the archived worktree")
  tree.check(c)
  local dir = assert(c.dir:match("^(.*)%.archived$"))
  tree.git(c.origin,"worktree","move",c.dir,dir)
  c.dir, c.archived = dir, nil
  return save(v,c)
end

local function existing_member(row,c)
  if not row then return end
  for _,agent in pairs(remuda._butler_bus.agents) do
    if agent.id == row.member and agent.cwd == c.dir and agent.kind == c.kind then
      assert(live(agent), "Cannot verify the assigned session")
      return agent
    end
  end
end

local function approval(id,role,rev,team)
  local row = roles.find(id,role)
  local note = assert(db():query([[SELECT id FROM task_notes WHERE task=? AND role=?
    ORDER BY rowid DESC LIMIT 1]], {id,role}))[1]
  return table.concat({rev,team.version or "0",row and row.delivery or "0",note and note.id or "0"},".")
end

local function reporting(id,seat)
  if not seat or seat.report == "-" then return "butler","operator" end
  local lead = active(latest(id,seat.report))
  if lead then return lead.session_name,"online" end
  return "butler","pending"
end

function M.preview(v)
  local c, rev = config(v.ID,v.ROLE)
  assert(not c.archived, "Restore the archived worktree before resuming")
  local row = roles.find(v.ID,v.ROLE)
  assert(not row or row.pending == "", "Resolve the pending handoff first")
  local summary = row and roles.context(v,{tag="operator"}) or ""
  local seat, team = teams.role(v.ID,v.ROLE)
  local parent, route = reporting(v.ID,seat)
  if seat then
    assert(c.kind == seat.kind and c.model == seat.model, "Prepare this role with its changed agent settings")
    summary = table.concat({seat.prompt, team.instructions or "", summary,
      "Reports to: " .. seat.report .. " (" .. route .. "). Collaborators: " .. seat.peers}, "\n")
  end
  local run = latest(v.ID,v.ROLE)
  local agent = active(run) or existing_member(row,c)
  if not agent then tree.check(c) end
  return {role=v.ROLE, workspace=c, summary=summary, session=agent and agent.session_name,
    revision=rev, approval=approval(v.ID,v.ROLE,rev,team), parent=parent, reporting=route, member=row and row.member or "", previous=run and run.id or ""}
end

function M.resume(v)
  local plan = M.preview(v)
  assert(plan.approval == v.REVISION, "Review this workspace again")
  if plan.session then return plan.session end
  local c = plan.workspace
  local id = remuda._butler_new_ulid()
  local name = "task-" .. id:lower()
  assert(db():exec("INSERT INTO task_runs(id,task,role,rev,alias) VALUES(?,?,?,?,?)",
    {id,v.ID,v.ROLE,plan.revision,name}))
  local brief = "Task " .. v.ID .. " / " .. v.ROLE .. "\n" .. plan.summary
  local model = c.model ~= "default" and c.model or nil
  remuda._butler_launch_impl.launch_agent(c.kind,name,c.dir,model,plan.parent,brief)
  local agent = remuda._butler_bus.agents[name]
  assert(live(agent), "Check the pending session before retrying: " .. name)
  assert(db():exec("UPDATE task_runs SET state='running',member=?,instance=? WHERE id=?",
    {agent.id,agent.instance_id,id}))
  local ok, stamp = pcall(tree.snapshot,c.dir)
  if ok and stamp ~= "" then
    c.generated = stamp
    assert(db():exec("UPDATE task_execution SET config=? WHERE rev=?", {json.encode(c),plan.revision}))
  end
  return name
end

function M.executor(member)
  local lines = {}
  for _,row in ipairs(assert(db():query("SELECT * FROM task_runs WHERE member=? AND state='running'", {member}))) do
    if active(row) then lines[#lines+1] = row.task .. "  " .. row.role .. "  execution " .. row.alias end
  end
  return lines
end

function M.list(id)
  local team = teams.get(id)
  local result = {}
  for _,row in ipairs(assert(db():query("SELECT role,config,rev FROM task_execution WHERE task=? ORDER BY role",{id}))) do
    local run = latest(id,row.role)
    local known, agent = pcall(active,run)
    local status = not known and "check session" or agent and "running" or "inactive"
    result[#result+1] = {role=row.role, workspace=json.decode(row.config), revision=row.rev,
      approval=approval(id,row.role,row.rev,team),last=run and run.alias, status=status}
  end
  return result
end

remuda.butler.task_execution = M
