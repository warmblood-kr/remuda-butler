-- A writer reports an obstacle. Only the named party can record its resolution.
local M={}
local execution=remuda.butler.task_execution
local current=execution.latest_writer_event("task_blockers")
local initialized

local function db()
  local store=remuda.butler.task_roles.db()
  if initialized==store then return store end
  execution.current_assignments()
  assert(store:exec([[CREATE TABLE IF NOT EXISTS task_blockers (
    blocker TEXT PRIMARY KEY, task TEXT NOT NULL, assignment TEXT NOT NULL, run TEXT NOT NULL,
    owner TEXT NOT NULL CHECK(owner IN ('operator','writer')), reason TEXT NOT NULL,
    requirement TEXT NOT NULL, resolution TEXT)]],{}))
  assert(store:exec([[CREATE UNIQUE INDEX IF NOT EXISTS task_open_blocker
    ON task_blockers(task,assignment,run) WHERE resolution IS NULL]],{}))
  assert(store:exec([[CREATE INDEX IF NOT EXISTS task_blocker_history
    ON task_blockers(task,assignment,run)]],{}))
  initialized=store
  return store
end

local function check_text(value)
  assert(value:find("%S") and #value<=4096 and not value:find("%z"),"Expected text up to 4096 bytes")
end

function M.block(v,p)
  execution.check_writer(v,p)
  assert(remuda._butler_identity.is_ulid(v.BLOCK),"Use the blocker key from task mine")
  assert(v.OWNER=="operator" or v.OWNER=="writer","Choose operator or writer")
  check_text(v.REASON)
  check_text(v.CONDITION)
  local store=db()
  local args={v.BLOCK,v.ID,v.ASSIGNMENT,v.RUN,v.OWNER,v.REASON,v.CONDITION}
  assert(store:exec([[INSERT OR IGNORE INTO task_blockers
    (blocker,task,assignment,run,owner,reason,requirement) VALUES(?,?,?,?,?,?,?)]],args))
  assert(store:query([[SELECT 1 FROM task_blockers WHERE blocker=? AND task=? AND assignment=?
    AND run=? AND owner=? AND reason=? AND requirement=?]],args)[1],"Check the current blocker in task mine")
  return "Blocker recorded"
end

function M.unblock(v,p)
  check_text(v.TEXT)
  local store=db()
  local row=assert(store:query("SELECT w.*,q.owner"..current.." WHERE w.task=? AND q.blocker=?",
    {v.ID,v.BLOCK}))[1]
  assert(row and execution.writer_live(row),"Check the current blocker")
  if row.owner=="writer" then
    execution.check_writer({ID=v.ID,ASSIGNMENT=row.assignment,RUN=row.run},p)
  else
    assert(p.tag=="operator","Local operator required")
  end
  assert(store:exec([[UPDATE task_blockers SET resolution=?
    WHERE task=? AND blocker=? AND resolution IS NULL]],{v.TEXT,v.ID,v.BLOCK}))
  assert(store:query("SELECT 1 FROM task_blockers WHERE task=? AND blocker=? AND resolution=?",
    {v.ID,v.BLOCK,v.TEXT})[1],"Already cleared. Refresh the task")
  return "Resolution recorded"
end

function M.progress(index)
  for _,row in ipairs(assert(db():query("SELECT w.*,q.owner,q.resolution IS NULL AS pending"..current,{}))) do
    local item=index[row.task]
    if item and item.state=="open" and execution.writer_live(row) then
      item.work_started=nil
      if row.pending==1 then
        item.blocked_by=row.owner
        item.writer_next=nil
      elseif item.waiting and not item.needs_decision then
        item.block_cleared=true
      end
    end
  end
end

function M.detail(id)
  local store=db()
  local row=assert(store:query("SELECT w.*,q.blocker,q.owner,q.reason,q.requirement,q.resolution"..
    current.." WHERE w.task=?",{id}))[1]
  if row and execution.writer_live(row) then
    return {current=true,blocker=row.blocker,owner=row.owner,reason=row.reason,
      requirement=row.requirement,resolution=row.resolution}
  end
  return assert(store:query([[SELECT blocker,owner,reason,requirement,resolution FROM task_blockers
    WHERE task=? ORDER BY rowid DESC LIMIT 1]],{id}))[1]
end

function M.instructions(lines,run,assignment)
  local row=assert(db():query([[SELECT blocker,owner,reason,requirement,resolution FROM task_blockers
    WHERE task=? AND assignment=? AND run=? ORDER BY rowid DESC LIMIT 1]],
    {run.task,assignment,run.id}))[1]
  if row and not row.resolution then
    lines[#lines+1]="Blocked: "..row.reason.." / Required: "..row.requirement.." / Next: "..row.owner
    if row.owner=="writer" then
      lines[#lines+1]="remuda butler task unblock "..run.task.." "..row.blocker.." 'resolution evidence'"
    end
    return
  end
  if row then lines[#lines+1]="Cleared: "..row.resolution end
  lines[#lines+1]=table.concat({"For an obstacle, run remuda butler task block",run.task,
    assignment,run.id,remuda._butler_new_ulid(),"<operator or writer> 'reason' 'clear condition'"}," ")
end

remuda.butler.task_blockers=M
