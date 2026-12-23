-- Private questions stay with their writer binding. No Inbox delivery or execution here.
local M = {}
local execution = remuda.butler.task_execution

local initialized
local function db()
  local store=remuda.butler.task_roles.db()
  if initialized==store then return store end
  execution.current_assignments()
  assert(store:exec([[CREATE TABLE IF NOT EXISTS task_questions (
    question TEXT PRIMARY KEY, task TEXT NOT NULL, assignment TEXT NOT NULL,
    run TEXT NOT NULL, body TEXT NOT NULL, evidence TEXT NOT NULL, answer TEXT)]],{}))
  assert(store:exec([[CREATE UNIQUE INDEX IF NOT EXISTS task_pending_question
    ON task_questions(task,assignment,run) WHERE answer IS NULL]],{}))
  assert(store:exec([[CREATE INDEX IF NOT EXISTS task_question_history
    ON task_questions(task,assignment,run)]],{}))
  initialized=store
  return store
end

local function check_text(value)
  assert(value:find("%S") and #value<=4096 and not value:find("%z"),"Expected text up to 4096 bytes")
end

function M.ask(v,p)
  execution.check_writer(v,p)
  assert(remuda._butler_identity.is_ulid(v.QUESTION),"Use the question key from task mine")
  check_text(v.TEXT)
  check_text(v.EVIDENCE)
  local store=db()
  local args={v.QUESTION,v.ID,v.ASSIGNMENT,v.RUN,v.TEXT,v.EVIDENCE}
  assert(store:exec([[INSERT OR IGNORE INTO task_questions(question,task,assignment,run,body,evidence)
    VALUES(?,?,?,?,?,?)]],args))
  assert(store:query([[SELECT 1 FROM task_questions WHERE question=? AND task=? AND assignment=?
    AND run=? AND body=? AND evidence=?]],args)[1],"Check the existing question in task mine")
  return "Question recorded"
end

local current=execution.latest_writer_event("task_questions")

function M.resolve(v,p)
  assert(p.tag=="operator","Local operator required")
  check_text(v.TEXT)
  local store=db()
  local row=assert(store:query("SELECT w.*"..current.." WHERE w.task=? AND q.question=?",
    {v.ID,v.QUESTION}))[1]
  assert(row and execution.writer_live(row),"Refresh the task and check the current question")
  assert(store:exec("UPDATE task_questions SET answer=? WHERE task=? AND question=? AND answer IS NULL",
    {v.TEXT,v.ID,v.QUESTION}))
  assert(store:query("SELECT 1 FROM task_questions WHERE task=? AND question=? AND answer=?",
    {v.ID,v.QUESTION,v.TEXT})[1],"Already answered. Refresh the task")
  return "Answer recorded"
end

function M.progress(index)
  for _,row in ipairs(assert(db():query("SELECT w.*,q.answer IS NULL AS pending"..current,{}))) do
    local item=index[row.task]
    if item and item.state=="open" and execution.writer_live(row) then
      item.work_started=nil
      if row.pending==1 then item.needs_decision=true
      elseif item.waiting then item.writer_next=true end
    end
  end
end

function M.detail(id)
  local store=db()
  local row=assert(store:query("SELECT w.*,q.question,q.body,q.evidence,q.answer"..current..
    " WHERE w.task=?",{id}))[1]
  if row and execution.writer_live(row) then
    return {current=true,question=row.question,body=row.body,evidence=row.evidence,answer=row.answer}
  end
  return assert(store:query([[SELECT question,body,evidence,answer FROM task_questions
    WHERE task=? ORDER BY rowid DESC LIMIT 1]],{id}))[1]
end

function M.instructions(lines,run,assignment)
  local q=assert(db():query([[SELECT question,body,answer FROM task_questions
    WHERE task=? AND assignment=? AND run=? ORDER BY rowid DESC LIMIT 1]],
    {run.task,assignment,run.id}))[1]
  if q then
    lines[#lines+1]="Question "..q.question..": "..q.body
    if not q.answer then
      lines[#lines+1]="Waiting for the operator. Check task mine later."
      return
    end
    lines[#lines+1]="Operator answer: "..q.answer
  end
  lines[#lines+1]=table.concat({"For a decision, run remuda butler task ask",run.task,
    assignment,run.id,remuda._butler_new_ulid(),"'question' 'evidence'"}," ")
end

remuda.butler.task_questions=M
