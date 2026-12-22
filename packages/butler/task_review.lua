-- One review per immutable entry. A new execution requires a fresh invitation.
local M = {}
local journal = remuda.butler.task_journal
local db = journal.db

local function current(v)
  return assert(db():query([[SELECT * FROM task_reviews WHERE task=? AND entry=?
    ORDER BY rowid DESC LIMIT 1]],{v.ID,v.ENTRY}))[1]
end

function M.queue(v)
  journal.body(v)
  assert(remuda.butler.task_team.role(v.ID,v.ROLE), "Select an existing team role")
  local prior = current(v)
  assert(not prior or (prior.role==v.ROLE and prior.run==""), "Review already assigned")
  assert(db():exec("INSERT OR IGNORE INTO task_reviews(task,entry,role,run) VALUES(?,?,?,'')",
    {v.ID,v.ENTRY,v.ROLE}))
  return v.ENTRY
end

local function notify(v, run)
  local command = table.concat({"remuda butler task take",v.ID,v.ENTRY,run.id}," ")
  local receipt = remuda._butler_operator_inbox.run({
    kind="send",session=run.alias,instance_id=run.instance,
    request_id="review_"..v.ID.."_"..v.ENTRY.."_"..run.id,
    text="Review requested for "..run.role..". To accept and read this question, run "..command})
  assert(db():exec([[UPDATE task_reviews SET invitation=?
    WHERE task=? AND entry=? AND run=?]],{receipt.message_id,v.ID,v.ENTRY,run.id}))
  return receipt.message_id
end

function M.invite(v)
  journal.body(v)
  local run = remuda.butler.task_execution.verified(v.ID,v.ROLE,v.RUN)
  local prior = current(v)
  if prior and prior.run == run.id and prior.invitation ~= "" then return prior.invitation end
  assert(not prior or prior.answer=="", "This review has an answer")
  assert(not prior or prior.role==v.ROLE, "Select the original role")
  assert(db():exec("INSERT OR IGNORE INTO task_reviews(task,entry,role,run) VALUES(?,?,?,?)",
    {v.ID,v.ENTRY,v.ROLE,run.id}))
  return notify(v,run)
end

-- Starting a replacement and sharing an invitation are separate effects.
-- A stale retry cannot create another execution or deliver to a different one.
function M.pickup(v)
  local pending = assert(current(v),"Select a queued question")
  assert(pending.role==v.ROLE and pending.answer=="","Check this question again")
  journal.body(v)
  v.RUN = remuda.butler.task_execution.resume_review(v)
  if not v.RUN then return "Starting reviewer. Refresh and invite once ready." end
  return M.invite(v)
end

local function recipient(v,p)
  assert(p.tag=="member" and p.instance_id, "Expected a verified member")
  local review = assert(current(v),"Unknown review")
  assert(review.run==v.RUN, "Review reassigned")
  local run = remuda.butler.task_execution.verified(v.ID,review.role,v.RUN)
  assert(run.member==p.id and run.instance==p.instance_id, "Not the selected execution")
  return review
end

function M.take(v,p)
  recipient(v,p)
  assert(db():exec("UPDATE task_reviews SET accepted=1 WHERE task=? AND entry=? AND run=?",
    {v.ID,v.ENTRY,v.RUN}))
  local command = table.concat({"remuda butler task answer",v.ID,v.ENTRY,v.RUN,"TEXT"}," ")
  local proof = table.concat({"remuda butler task prove",v.ID,v.ENTRY,v.RUN,"BASELINE_URI CANDIDATE_URI"}," ")
  return "Reply with "..command.."\nReplace TEXT with the quoted answer itself. A dash is literal.\nOptional after answering: "..proof..
    "\nUse task save for two JSON logs (build, environment, procedure, result fail/pass, log). " .."\nQuestion (operator text):\n"..journal.question(v)
end

function M.answer(v,p)
  local review = recipient(v,p)
  assert(tonumber(review.accepted)==1,"Accept the review first")
  journal.check_text(v.TEXT)
  assert(review.answer=="" or review.answer==v.TEXT,"Answer already recorded")
  assert(db():exec([[UPDATE task_reviews SET answer=? WHERE task=? AND entry=? AND run=? AND answer='']],
    {v.TEXT,v.ID,v.ENTRY,v.RUN}))
  return v.ENTRY
end

function M.prove(v,p)
  local review = recipient(v,p)
  assert(review.answer~="","Answer before attaching evidence")
  return remuda.butler.task_evidence.submit(v)
end

remuda.butler.task_review = M
