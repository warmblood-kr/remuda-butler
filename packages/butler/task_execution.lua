-- Local execution is authorized by an operator preview, never by a Drive file.
local M = {}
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

local function git(dir, ...)
  -- Explicit local operator action only. No shell, hooks, credential or prompt input.
  local result = remuda.process.run({cwd=dir, timeout=0.8, env={GIT_TERMINAL_PROMPT="0",
    GIT_OPTIONAL_LOCKS="0"}, argv={"git","-c","core.fsmonitor=false","-c","core.hooksPath=/dev/null",...}})
  assert(result.code == 0 and not result.timed_out and not result.truncated,
    "Cannot verify the local Git workspace. Check its path and permissions.")
  return result.stdout:gsub("[\r\n]+$", "")
end

local function inspect(dir)
  assert(dir and not dir:find("%c"), "Choose a workspace")
  local paths = git(dir,"rev-parse","--show-toplevel","--absolute-git-dir")
  local root, metadata = paths:match("^([^\r\n]+)\r?\n([^\r\n]+)$")
  assert(root and root == dir, "Select the canonical Git worktree root")
  local status = git(dir,"status","--porcelain=v2","--branch","--untracked-files=normal")
  local head, branch = status:match("^# branch.oid (%x+)\r?\n# branch.head ([^\r\n]+)")
  assert(head and not status:find("\n[^#]"), "Review uncommitted or untracked work first")
  return {dir=root,git_dir=metadata,head=head,branch=branch}
end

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

function M.prepare(v)
  assert(v.ROLE:match("^[%w_-]+$") and #v.ROLE <= 48, "Expected a role slug")
  assert(({codex=true,claude=true,opencode=true})[v.KIND], "Choose codex, claude or opencode")
  assert(not active(latest(v.ID,v.ROLE)), "This role already has a live execution")
  local c = inspect(v.DIR)
  c.kind, c.model = v.KIND, v.MODEL or "default"
  local rev = remuda._butler_new_ulid()
  assert(db():exec("INSERT OR REPLACE INTO task_execution VALUES(?,?,?,?)",
    {v.ID,v.ROLE,rev,json.encode(c)}))
  return rev
end

local function check_workspace(c)
  local now = inspect(c.dir)
  assert(c.head == now.head and c.branch == now.branch and c.git_dir == now.git_dir,
    "Workspace changed since preview. Review and prepare again.")
end

function M.preview(v)
  local c, rev = config(v.ID,v.ROLE)
  local row = roles.find(v.ID,v.ROLE)
  assert(not row or row.pending == "", "Resolve the pending handoff first")
  local summary = row and roles.context(v,{tag="operator"}) or ""
  local run = latest(v.ID,v.ROLE)
  local agent = active(run)
  if not agent then check_workspace(c) end
  return {role=v.ROLE, workspace=c, summary=summary, session=agent and agent.session_name,
    revision=rev, member=row and row.member or "", previous=run and run.id or ""}
end

function M.resume(v)
  local plan = M.preview(v)
  if plan.session then return plan.session end
  assert(plan.revision == v.REVISION, "Review this workspace again")
  local c = plan.workspace
  local id = remuda._butler_new_ulid()
  local name = "task-" .. id:lower()
  assert(db():exec("INSERT INTO task_runs(id,task,role,rev,alias) VALUES(?,?,?,?,?)",
    {id,v.ID,v.ROLE,v.REVISION,name}))
  local brief = "Task " .. v.ID .. " / " .. v.ROLE .. "\n" .. plan.summary
  local model = c.model ~= "default" and c.model or nil
  remuda._butler_launch_impl.launch_agent(c.kind,name,c.dir,model,"butler",brief)
  local agent = remuda._butler_bus.agents[name]
  assert(live(agent), "Check the pending session before retrying: " .. name)
  assert(db():exec("UPDATE task_runs SET state='running',member=?,instance=? WHERE id=?",
    {agent.id,agent.instance_id,id}))
  return name
end

function M.list(id)
  local result = {}
  for _,row in ipairs(assert(db():query("SELECT role,config,rev FROM task_execution WHERE task=? ORDER BY role",{id}))) do
    local run = latest(id,row.role)
    result[#result+1] = {role=row.role, workspace=json.decode(row.config), revision=row.rev,
      last=run and run.alias, status=run and run.state}
  end
  return result
end

remuda.butler.task_execution = M
