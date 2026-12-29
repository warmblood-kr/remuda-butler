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
  assert(store:exec([[CREATE TABLE IF NOT EXISTS task_launch_profiles (
    run TEXT PRIMARY KEY, approval TEXT, parent TEXT)]],{}))
  return store
end

local tree = remuda.butler.task_worktree

local function config(id, role)
  local row = assert(db():query("SELECT config,rev FROM task_execution WHERE task=? AND role=?",
    {id,role}))[1]
  assert(row, "Prepare this role first")
  return json.decode(row.config), row.rev
end

-- A solo execution predates the first explicit team snapshot.
function M.prepared_roles(id)
  local seats = {}
  for _,row in ipairs(assert(db():query(
    "SELECT role,config FROM task_execution WHERE task=? ORDER BY role",{id}))) do
    local c = json.decode(row.config)
    seats[#seats+1] = {role=row.role,kind=c.kind,model=c.model,report="-",peers="-",
      prompt="Continue the existing task."}
  end
  return seats
end

local function latest(id,role)
  return assert(db():query([[SELECT * FROM task_runs WHERE task=? AND role=?
    ORDER BY rowid DESC LIMIT 1]], {id,role}))[1]
end

-- A role can outlive a process. Once replaced, its original mail belongs
-- in history, not in the queue of current answers.
function M.current_assignments()
  local store=db()
  assert(store:exec("CREATE INDEX IF NOT EXISTS task_runs_by_role ON task_runs(task,role)",{}))
  assert(store:exec([[CREATE TEMP VIEW IF NOT EXISTS task_current_assignments AS
    SELECT r.* FROM task_roles r
    WHERE r.delivery=r.assignment AND r.pending='' AND r.original=coalesce((
      SELECT member FROM task_runs WHERE task=r.task AND role=r.role
      ORDER BY rowid DESC LIMIT 1),r.original)]],{}))
  assert(store:exec([[CREATE TABLE IF NOT EXISTS task_work_starts (
    task TEXT, assignment TEXT, run TEXT, PRIMARY KEY(task,assignment,run))]],{}))
  -- A replacement may have the same member. Match the execution itself.
  assert(store:exec([[CREATE TEMP VIEW IF NOT EXISTS task_current_writers AS
    SELECT a.task,a.assignment,r.id AS run,r.alias,r.member,r.instance
    FROM task_current_assignments a JOIN task_runs r ON r.rowid=(
      SELECT max(rowid) FROM task_runs WHERE task=a.task AND role=a.role)
    WHERE a.role='assistant' AND a.member=r.member AND r.state='running']],{}))
  return store
end

function M.assignment(v)
  local row=assert(M.current_assignments():query(
    "SELECT assignment FROM task_current_assignments WHERE task=? AND role=?",{v.ID,v.ROLE}))[1]
  return assert(row,"Assignment changed").assignment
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

function M.verified(id,role,run_id)
  local run = latest(id,role)
  assert(run and run.id==run_id and active(run), "Check the current role execution")
  return run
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

local function local_folder(v,dir,role_folder)
  return {folder=true,role_folder=role_folder,dir=dir,kind=v.KIND,model=v.MODEL or "default",
    branch="Local folder",head="Kept on this computer"}
end

local function check_plain(dir)
  local path = dir
  while path and path~="" do
    assert(not remuda.fs.realpath(path.."/.git"), "Use the Git workspace action for a repository")
    path = path:match("^(.*)[/\\][^/\\]+$")
  end
end

function M.folder(v)
  assert(teams.role(v.ID,v.ROLE), "Configure the role first")
  validate(v)
  local dir = assert(remuda.fs.realpath(v.DIR .. "/."), "Choose an existing folder")
  check_plain(dir)
  for _,item in ipairs(M.list(v.ID)) do
    if item.role==v.ROLE then
      assert(item.workspace.folder, "Keep the existing Git workspace")
    else
      assert(item.workspace.dir~=dir,"Choose a separate folder for this role")
    end
  end
  return save(v,local_folder(v,dir,true))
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
  if c.folder then
    assert(remuda.fs.realpath(c.dir .. "/.") == c.dir, "Original folder unavailable")
  else
    tree.check(c)
    tree.exclusive(c,run)
  end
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
    summary = table.concat({seat.prompt, teams.instructions(team,v.ROLE), summary,
      "Reports to: " .. seat.report .. " (" .. route .. "). Collaborators: " .. seat.peers}, "\n")
  end
  local run = latest(v.ID,v.ROLE)
  local agent = active(run) or existing_member(row,c)
  if c.folder then
    assert(remuda.fs.realpath(c.dir .. "/.") == c.dir, "Choose the original folder again")
    if c.role_folder then check_plain(c.dir) end
  elseif not agent then tree.check(c) end
  return {role=v.ROLE, workspace=c, summary=summary, session=agent and agent.session_name,
    revision=rev, approval=approval(v.ID,v.ROLE,rev,team), parent=parent, reporting=route, member=row and row.member or "", previous=run and run.id or ""}
end

local function requested_skill(id,role)
  local seat=teams.role(id,role)
  if not seat or not seat.skill then return "" end
  local uri="remuda:///butler/skills/"..seat.skill..".md"
  local entry=remuda.vfs.stat(uri)
  assert(entry and entry["local"] and #entry.conflicts==0,"Required skill unavailable: "..uri)
  return "\nRequested skill: "..uri
end

local function resume(v, first)
  local plan = M.preview(v)
  assert(plan.approval == v.REVISION, "Review this workspace again")
  if plan.session then return plan.session end
  local skill=requested_skill(v.ID,v.ROLE)
  local c = plan.workspace
  local id = remuda._butler_new_ulid()
  local name = "task-" .. id:lower()
  assert(db():exec("INSERT INTO task_runs(id,task,role,rev,alias) VALUES(?,?,?,?,?)",
    {id,v.ID,v.ROLE,plan.revision,name}))
  assert(db():exec("INSERT INTO task_launch_profiles VALUES(?,?,?)",{id,plan.approval,plan.parent}))
  local brief = "Task " .. v.ID .. " / " .. v.ROLE .. "\n" .. plan.summary .. skill
  local model = c.model ~= "default" and c.model or nil
  if first then brief = nil end
  local function registered(actual,instance)
    local run=assert(latest(v.ID,v.ROLE))
    local agent=remuda._butler_bus.agents[name]
    assert(actual==name and run.id==id and run.state=="starting" and live(agent)
      and agent.instance_id==instance and agent.cwd==c.dir,"Registration changed")
    assert(db():exec("UPDATE task_runs SET state='running',member=?,instance=? WHERE id=? AND state='starting'",
      {agent.id,instance,id}))
  end
  local result=remuda._butler_launch_impl.launch_agent(c.kind,name,c.dir,model,plan.parent,brief,
    nil,nil,nil,nil,registered)
  if result=="launching "..name then return name,"pending" end
  assert(latest(v.ID,v.ROLE).state=="running","Check the pending session before retrying: "..name)
  if c.folder then return name end
  local ok, stamp = pcall(tree.snapshot,c.dir)
  if ok and stamp ~= "" then
    c.generated = stamp
    assert(db():exec("UPDATE task_execution SET config=? WHERE rev=?", {json.encode(c),plan.revision}))
  end
  return name
end

function M.resume(v)
  return resume(v, false)
end

function M.activate(v)
  local previous = latest(v.ID,v.ROLE)
  assert((previous and previous.id or "-")==v.PREVIOUS, "Refresh the current execution first")
  return M.resume(v)
end

-- A fresh launch must never replace an existing folder or member. Creation
-- changes this seat to a prepared seat, so even an interrupted call cannot
-- allocate a second folder on retry.
function M.fresh(v)
  local seat,team=teams.role(v.ID,v.ROLE)
  assert(seat and team.version and team.version==v.VERSION,"Review the current team first")
  assert(not roles.find(v.ID,v.ROLE) and not latest(v.ID,v.ROLE),"Check the existing role")
  for _,row in ipairs(M.prepared_roles(v.ID)) do
    assert(row.role~=v.ROLE,"Use the prepared workspace")
  end
  requested_skill(v.ID,v.ROLE)
  v.DIR=remuda.butler.task_flow.workspace()
  M.folder(v)
  v.REVISION=M.preview(v).approval
  v.PREVIOUS="-"
  local alias,pending=M.activate(v)
  return pending and "Starting "..alias or alias
end

function M.resume_review(v)
  local alias,pending = M.activate(v)
  if pending then return nil end
  local run = latest(v.ID,v.ROLE)
  assert(run and run.alias==alias, "Check the linked member before sharing")
  return run.id
end

-- Keep the original request in the local operator Inbox. Never infer a launch
-- command from the shared task title, or send a second copy through the PTY.
function M.start(v)
  v.ROLE = "assistant"
  assert(v.TEXT:match("%S") and #v.TEXT <= 4096, "Describe the work in up to 4096 bytes")
  local dir = assert(remuda.fs.realpath(v.DIR .. "/."), "Choose an existing local folder")
  local prior = latest(v.ID,v.ROLE)
  if not prior or prior.state=="closed" then
    assert((prior or #M.list(v.ID)==0) and #roles.rows(v.ID)==0, "Use the existing team")
    validate(v)
    save(v,local_folder(v,dir))
  end
  local plan = M.preview(v)
  assert(plan.workspace.folder and plan.workspace.dir==dir and plan.workspace.kind==v.KIND,
    "Review the original workspace")
  assert(not prior or prior.state=="closed" or plan.session, "Continue the previous task instead")
  v.REVISION = plan.approval
  local alias,pending = resume(v,true)
  if pending then return nil end
  local run = latest(v.ID,v.ROLE)
  assert(run.alias == alias and active(run), "Check the original execution")
  local sent = remuda._butler_operator_inbox.run({kind="send",session=alias,instance_id=run.instance,
    request_id="task_start_" .. v.ID, text=v.TEXT})
  return sent.message_id
end

-- An interrupted launch is never replayed. A separate operator decision
-- can retire only an absent attempt, never adopt a name-matched process.
function M.reconcile(v)
  local run = assert(latest(v.ID,v.ROLE), "No attempt to check")
  assert(run.id==v.ATTEMPT and run.state=="starting", "Refresh the task before checking")
  assert(not remuda._butler_bus.agents[run.alias], "Inspect the registered session first")
  for _,session in ipairs(remuda.session.list()) do
    assert(session.name~=run.alias or not session.alive, "The session is still live")
  end
  assert(db():exec("UPDATE task_runs SET state='closed' WHERE id=? AND state='starting'", {run.id}))
  return "No active session. Review the workspace before continuing."
end

local function writer_assignment(run,principal)
  if run.role~="assistant" or run.member~=principal.id or run.instance~=principal.instance_id then return end
  local row=assert(M.current_assignments():query(
    "SELECT assignment FROM task_current_writers WHERE task=? AND run=?",{run.task,run.id}))[1]
  return row and row.assignment
end

-- Only internal table names are used. A reused member is not a reused execution.
function M.latest_writer_event(name)
  return ([[ FROM task_current_writers w JOIN %s q ON q.rowid=(
    SELECT max(rowid) FROM %s WHERE task=w.task AND assignment=w.assignment AND run=w.run)]]):format(name,name)
end

function M.check_writer(v,p)
  assert(p.tag=="member" and p.instance_id,"Expected a verified member")
  local run=M.verified(v.ID,"assistant",v.RUN)
  assert(writer_assignment(run,p)==v.ASSIGNMENT,"Check the current writer and assignment")
end

function M.started(v,p)
  M.check_writer(v,p)
  assert(db():exec("INSERT OR IGNORE INTO task_work_starts(task,assignment,run) VALUES(?,?,?)",
    {v.ID,v.ASSIGNMENT,v.RUN}))
  return "Start recorded"
end

function M.writer_live(row)
  local agent=remuda._butler_bus.agents[row.alias]
  return live(agent) and agent.id==row.member and agent.instance_id==row.instance
end

function M.executor(principal)
  local lines = {}
  for _,row in ipairs(assert(db():query("SELECT * FROM task_runs WHERE member=? AND state='running'", {principal.id}))) do
    if active(row) then
      lines[#lines+1] = row.task .. "  " .. row.role .. "  execution " .. row.alias
      local assignment=writer_assignment(row,principal)
      if assignment then
        remuda.butler.task_blockers.instructions(lines,row,assignment)
        remuda.butler.task_questions.instructions(lines,row,assignment)
        lines[#lines+1]=table.concat({"When work begins, run remuda butler task started",row.task,assignment,row.id}," ")
      end
    end
  end
  return lines
end

local function recovery(workspace,seat)
  if workspace.archived then return "Restore the archived worktree" end
  if seat and (workspace.kind~=seat.kind or workspace.model~=seat.model) then
    return "Review the changed agent or model"
  end
  local ok,path=pcall(remuda.fs.realpath,workspace.dir.."/.")
  if not ok or path~=workspace.dir then return "Check the original folder" end
end

function M.list(id)
  local team = teams.get(id)
  local result,seats = {},{}
  for _,seat in ipairs(team.roles) do seats[seat.role]=seat end
  for _,row in ipairs(assert(db():query("SELECT role,config,rev FROM task_execution WHERE task=? ORDER BY role",{id}))) do
    local run = latest(id,row.role)
    local workspace = json.decode(row.config)
    local known, agent = pcall(function()
      return active(run) or existing_member(roles.find(id,row.role),workspace)
    end)
    local status = not known and "check session" or agent and "running" or "inactive"
    local token=approval(id,row.role,row.rev,team)
    local profile=run and assert(db():query("SELECT * FROM task_launch_profiles WHERE run=?",{run.id}))[1]
    result[#result+1] = {role=row.role, workspace=workspace, revision=row.rev,
      recovery=recovery(workspace,seats[row.role]), launched_by=profile and profile.parent,
      changed=profile and profile.approval~=token or false,
      previous=run and run.id or "-",
      approval=token,last=known and agent and agent.session_name or run and run.alias, status=status,
      run=known and agent and run and agent.id==run.member and run.id or nil,
      attempt=run and run.state=="starting" and run.id or nil,
      instance=known and agent and agent.instance_id or nil, executor=known and agent and agent.id or nil}
  end
  return result
end

remuda.butler.task_execution = M
