-- Operator records stay in local SQLite, never in the replicated Task manifest.
local M = {}
local initialized
local function db()
  local store = remuda.butler.task_roles.db()
  if initialized == store then return store end
  assert(store:exec([[CREATE TABLE IF NOT EXISTS task_journal (
    task TEXT, entry TEXT, body TEXT, PRIMARY KEY(task,entry))]], {}))
  assert(store:exec([[CREATE TABLE IF NOT EXISTS task_reviews (
    task TEXT, entry TEXT, role TEXT, run TEXT, invitation TEXT DEFAULT '',
    accepted INTEGER DEFAULT 0, answer TEXT DEFAULT '', PRIMARY KEY(task,entry,run))]], {}))
  assert(store:exec([[CREATE TABLE IF NOT EXISTS task_followups (
    task TEXT,entry TEXT,parent TEXT,role TEXT,body TEXT,PRIMARY KEY(task,entry))]],{}))
  -- The note and offline queue must become visible together, including after a crash.
  assert(store:exec([[CREATE TRIGGER IF NOT EXISTS task_followup_insert AFTER INSERT ON task_followups
    BEGIN
      INSERT INTO task_journal VALUES(NEW.task,NEW.entry,NEW.body);
      INSERT INTO task_reviews(task,entry,role,run) VALUES(NEW.task,NEW.entry,NEW.role,'');
    END]],{}))
  assert(store:exec([[CREATE TABLE IF NOT EXISTS task_decisions (
    task TEXT, ticket TEXT, entry TEXT, run TEXT, reason TEXT, prior TEXT,
    PRIMARY KEY(task,ticket), UNIQUE(task,prior))]],{}))
  assert(store:exec([[CREATE TABLE IF NOT EXISTS task_briefs (
    task TEXT, entry TEXT, decision TEXT, role TEXT, body TEXT, PRIMARY KEY(task,entry))]],{}))
  assert(store:exec([[CREATE TRIGGER IF NOT EXISTS task_brief_insert AFTER INSERT ON task_briefs
    BEGIN
      INSERT INTO task_journal VALUES(NEW.task,NEW.entry,NEW.body);
      INSERT INTO task_reviews(task,entry,role,run) VALUES(NEW.task,NEW.entry,NEW.role,'');
    END]],{}))
  assert(store:exec([[CREATE TABLE IF NOT EXISTS task_sources (
    task TEXT,ticket TEXT,assignment TEXT,message TEXT,author TEXT,body TEXT,prior TEXT,reason TEXT,
    PRIMARY KEY(task,ticket), UNIQUE(task,message))]],{}))
  assert(store:exec([[CREATE TRIGGER IF NOT EXISTS task_source_insert AFTER INSERT ON task_sources
    BEGIN
      INSERT INTO task_journal VALUES(NEW.task,NEW.ticket,NEW.body);
      INSERT INTO task_decisions VALUES(NEW.task,NEW.ticket,NEW.ticket,'-',NEW.reason,NEW.prior);
    END]],{}))
  assert(store:exec([[CREATE TABLE IF NOT EXISTS task_results (
    task TEXT,event TEXT,decision TEXT,path TEXT,version TEXT,digest TEXT,
    PRIMARY KEY(task,event))]],{}))
  assert(store:exec([[CREATE TABLE IF NOT EXISTS task_result_grants (
    node TEXT, mailbox TEXT, thread TEXT, task TEXT, event TEXT, PRIMARY KEY(node,mailbox,thread))]],{}))
  assert(store:exec([[CREATE TABLE IF NOT EXISTS task_excerpts(
    task TEXT, entry TEXT, message TEXT, role TEXT, body TEXT,
    PRIMARY KEY(task,entry), UNIQUE(task,message))]],{}))
  assert(store:exec([[CREATE TRIGGER IF NOT EXISTS task_excerpt_insert AFTER INSERT ON task_excerpts
    BEGIN INSERT INTO task_journal VALUES(NEW.task,NEW.entry,NEW.body); END]],{}))
  assert(store:exec([[CREATE TABLE IF NOT EXISTS task_revisions(
    task TEXT, entry TEXT, parent TEXT, run TEXT, body TEXT, PRIMARY KEY(task,entry))]],{}))
  assert(store:exec([[CREATE TRIGGER IF NOT EXISTS task_revision_insert AFTER INSERT ON task_revisions
    BEGIN
      INSERT INTO task_journal VALUES(NEW.task,NEW.entry,NEW.body);
      INSERT INTO task_reviews(task,entry,role,run) VALUES(NEW.task,NEW.entry,'assistant','');
    END]],{}))
  initialized = store
  return store
end
M.db = db

function M.check_text(text)
  assert(#text <= 4096 and text:match("%S"), "Write up to 4096 bytes")
end

function M.body(v)
  local row = assert(db():query("SELECT body FROM task_journal WHERE task=? AND entry=?",{v.ID,v.ENTRY}))[1]
  return assert(row, "Check the selected note").body
end

-- Include exactly one approved exchange, never its ancestors or private Inbox.
function M.question(v)
  local body = M.body(v)
  local row = assert(db():query([[SELECT q.body,a.answer FROM task_followups f
    JOIN task_journal q ON q.task=f.task AND q.entry=f.parent
    JOIN task_reviews a ON a.task=f.task AND a.entry=f.parent AND a.answer<>''
    WHERE f.task=? AND f.entry=?]],{v.ID,v.ENTRY}))[1]
  if not row then return body end
  return table.concat({"Previous question",row.body,"Previous answer",row.answer,"Follow-up",body},"\n")
end

function M.excerpt(v)
  M.check_text(v.TEXT)
  assert(remuda._butler_identity.is_ulid(v.ENTRY),"Refresh this task")
  remuda._butler_operator_inbox.task_reply(remuda.butler.task_execution.assignment(v),v.MESSAGE)
  local store=db()
  assert(store:exec("INSERT OR IGNORE INTO task_excerpts VALUES(?,?,?,?,?)",
    {v.ID,v.ENTRY,v.MESSAGE,v.ROLE,v.TEXT}))
  assert(assert(store:query([[SELECT 1 FROM task_excerpts
    WHERE task=? AND entry=? AND message=? AND role=? AND body=?]],
    {v.ID,v.ENTRY,v.MESSAGE,v.ROLE,v.TEXT}))[1],"Refresh the saved excerpt")
  return v.ENTRY
end

function M.record(v)
  assert(remuda._butler_identity.is_ulid(v.ENTRY), "Use the entry key from task browse")
  M.check_text(v.TEXT)
  local store = db()
  assert(store:exec("INSERT OR IGNORE INTO task_journal VALUES(?,?,?)",{v.ID,v.ENTRY,v.TEXT}))
  assert(M.body(v) == v.TEXT, "Entry already used. Refresh the task.")
  return v.ENTRY
end

-- Only the edited brief is delivered. The parent and run are local provenance.
function M.revise(v)
  assert(remuda._butler_identity.is_ulid(v.ENTRY),"Refresh this task")
  M.check_text(v.TEXT)
  local store=db()
  local review=assert(store:query([[SELECT run,answer,role FROM task_reviews
    WHERE task=? AND entry=? ORDER BY rowid DESC LIMIT 1]],{v.ID,v.PARENT}))[1]
  assert(review and review.role=="reviewer" and review.run==v.RUN and review.answer~="",
    "Check the reviewer and answer again")
  local args={v.ID,v.ENTRY,v.PARENT,v.RUN,v.TEXT}
  assert(store:exec("INSERT OR IGNORE INTO task_revisions VALUES(?,?,?,?,?)",args))
  assert(assert(store:query([[SELECT 1 FROM task_revisions
    WHERE task=? AND entry=? AND parent=? AND run=? AND body=?]],args))[1],"Revision changed")
  return v.ENTRY
end

function M.follow(v)
  assert(remuda._butler_identity.is_ulid(v.ENTRY),"Use a fresh journal ticket")
  M.check_text(v.TEXT)
  local store = db()
  local prior = assert(store:query([[SELECT role,answer FROM task_reviews WHERE task=? AND entry=?
    ORDER BY rowid DESC LIMIT 1]],{v.ID,v.PARENT}))[1]
  assert(prior and prior.answer~="","Select an answered question")
  local existing = assert(store:query([[SELECT parent,body FROM task_followups
    WHERE task=? AND entry=?]],{v.ID,v.ENTRY}))[1]
  if existing then
    assert(existing.parent==v.PARENT and existing.body==v.TEXT,"Follow-up already recorded")
    return v.ENTRY
  end
  assert(store:exec("INSERT INTO task_followups VALUES(?,?,?,?,?)",
    {v.ID,v.ENTRY,v.PARENT,prior.role,v.TEXT}))
  return v.ENTRY
end

-- Resolve the immutable cursor within this task. New entries never shift a page.
local function boundary(store,id,before)
  if not before then return math.maxinteger end
  local row = assert(store:query("SELECT rowid AS position FROM task_journal WHERE task=? AND entry=?",
    {id,before}))[1]
  return assert(row,"Unknown journal cursor").position
end

local function journal_item(row)
  local result = {source=row.source,revision=row.revision,decision=row.decision,entry=row.entry,body=row.body,parent=row.parent,question=row.question,reply=row.reply}
  if row.has_review==1 then
    result.review = {entry=row.entry,role=row.role,run=row.run,invitation=row.invitation,
      accepted=row.accepted,answer=row.answer}
  end
  return result
end

local function pending_count(store,id)
  local result = assert(store:query([[SELECT count(*) AS pending FROM task_reviews WHERE answer=''
    AND rowid IN (SELECT max(rowid) FROM task_reviews WHERE task=? GROUP BY entry)]], {id}))
  return tonumber(result[1].pending)
end

-- Keep decisions local. An answer is immutable once accepted; a later review
-- cannot change a choice of the note itself (run = "-").
local function decisions(id)
  return assert(db():query([[SELECT d.ticket,d.entry,d.run,d.reason,j.body,r.role,r.answer,s.message,s.author
    FROM task_decisions d JOIN task_journal j ON j.task=d.task AND j.entry=d.entry
    LEFT JOIN task_reviews r ON r.task=d.task AND r.entry=d.entry AND r.run=d.run
    LEFT JOIN task_sources s ON s.task=d.task AND s.ticket=d.ticket
    WHERE d.task=? ORDER BY d.rowid DESC LIMIT 6]],{id}))
end

-- The public event has no decision or Inbox identifiers. An interrupted
-- write leaves no visible link unless this exact event becomes the archive.
function M.chosen_text(v)
  local chosen=decisions(v.ID)[1]
  assert(chosen and chosen.ticket==v.DECISION,"Review the latest choice first")
  if chosen.run=="-" then return chosen.body end
  return assert(chosen.answer,"Check the selected reply")
end

function M.pin(v,event)
  M.chosen_text(v)
  for _,file in ipairs(event.files) do
    if file.path==v.FILE and tostring(file.version)==v.VERSION and file.sha256==v.SHA then
      assert(db():exec("INSERT INTO task_results VALUES(?,?,?,?,?,?)",
        {v.ID,event.id,v.DECISION,v.FILE,v.VERSION,v.SHA}))
      return
    end
  end
  error("File changed. Review the artifact again")
end

function M.pinned_result(id,archive,files,copies)
  if not archive or not copies then return end
  local link=assert(db():query("SELECT * FROM task_results WHERE task=? AND event=?",{id,archive}))[1]
  if not link then return end
  for i,file in ipairs(files) do
    if file.path==link.path and file.sha256==link.digest and tostring(file.version)==link.version then
      return {decision=link.decision,copy=copies[i],version=link.version,sha256=link.digest}
    end
  end
end

function M.result(id,archive,files,copies)
  local result = M.pinned_result(id,archive,files,copies)
  if result then
    result.sha256 = nil
    return result
  end
end

function M.result_grant(node, mailbox, thread)
  return assert(db():query([[SELECT task,event FROM task_result_grants WHERE node=? AND mailbox=? AND thread=?]],
    {node,mailbox,thread}))[1]
end

function M.share_result(node, mailbox, thread, task, event)
  assert(db():exec([[INSERT OR IGNORE INTO task_result_grants VALUES(?,?,?,?,?)]],
    {node,mailbox,thread,task,event}))
  local grant = M.result_grant(node,mailbox,thread)
  assert(grant and grant.task==task and grant.event==event, "Unshare the existing result first")
end

function M.unshare_result(node, mailbox, thread, task, event)
  local grant = M.result_grant(node,mailbox,thread)
  if not grant then return false end
  assert(grant.task==task and grant.event==event,"A different result grant is active")
  assert(db():exec([[DELETE FROM task_result_grants WHERE node=? AND mailbox=? AND thread=? AND task=? AND event=?]],
    {node,mailbox,thread,task,event}))
  return true
end

function M.choose_mail(v)
  local binding = assert(remuda.butler.task_roles.find(v.ID,v.ROLE),"Unknown role")
  local m = remuda._butler_operator_inbox.task_reply(binding.assignment,v.MESSAGE)
  assert(remuda._butler_identity.is_ulid(v.TICKET),"Refresh this task")
  M.check_text(m.text)
  M.check_text(v.REASON)
  local latest=decisions(v.ID)[1]
  if latest and latest.ticket==v.TICKET then
    assert(latest.message==v.MESSAGE and latest.reason==v.REASON,"Choice changed")
    return v.TICKET
  end
  assert((latest and latest.ticket or "-")==v.PRIOR,"Review the newer choice first")
  assert(db():exec("INSERT INTO task_sources VALUES(?,?,?,?,?,?,?,?)",
    {v.ID,v.TICKET,binding.assignment,v.MESSAGE,m.from.id,m.text,v.PRIOR,v.REASON}))
  return v.TICKET
end

function M.adopt(v)
  M.body(v)
  M.check_text(v.REASON)
  assert(remuda._butler_identity.is_ulid(v.TICKET),"Refresh this task")
  local store=db()
  if v.RUN~="-" then
    local answer=assert(store:query([[SELECT answer FROM task_reviews
      WHERE task=? AND entry=? AND run=? AND answer<>'']],{v.ID,v.ENTRY,v.RUN}))
    assert(answer[1],"Check the answer before choosing it")
  end
  local last=decisions(v.ID)[1]
  if last and last.ticket==v.TICKET then
    assert(last.entry==v.ENTRY and last.run==v.RUN and last.reason==v.REASON,"Decision changed")
    return v.TICKET
  end
  assert((last and last.ticket or "-")==v.PRIOR,"A newer decision exists. Refresh first")
  assert(store:exec("INSERT INTO task_decisions VALUES(?,?,?,?,?,?)",
    {v.ID,v.TICKET,v.ENTRY,v.RUN,v.REASON,v.PRIOR}))
  return v.TICKET
end

-- Only the operator-edited excerpt is queued. Never forward the whole
-- decision, private reason, or task history to a replacement execution.
function M.continue_from(v)
  M.chosen_text(v)
  assert(remuda.butler.task_team.role(v.ID,v.ROLE),"Select an existing team role")
  assert(remuda._butler_identity.is_ulid(v.ENTRY),"Use a fresh note ticket")
  M.check_text(v.TEXT)
  local store=db()
  local prior=assert(store:query("SELECT * FROM task_briefs WHERE task=? AND entry=?",{v.ID,v.ENTRY}))[1]
  if prior then
    assert(prior.decision==v.DECISION and prior.role==v.ROLE and prior.body==v.TEXT,"This note changed")
    return v.ENTRY
  end
  assert(store:exec("INSERT INTO task_briefs VALUES(?,?,?,?,?)",{v.ID,v.ENTRY,v.DECISION,v.ROLE,v.TEXT}))
  return v.ENTRY
end

-- Launch reports belong to this daemon. Never attribute an old attempt's
-- failure to a replacement, or expose its diagnostics in the task index.
local function mark_launch_failures(store,index)
  local failures=remuda._butler_bus.launch_failures
  if not failures or not next(failures) then return end
  local attempts=assert(store:query([[SELECT s.task,r.alias FROM task_starts s
    JOIN task_runs r ON r.id=s.state AND r.task=s.task
    WHERE r.role='assistant' AND r.state='starting' AND r.rowid=(
      SELECT max(rowid) FROM task_runs WHERE task=s.task AND role=r.role)]],{}))
  for _,row in ipairs(attempts) do
    local item=index[row.task]
    if item and item.check_delivery and failures[row.alias] then item.launch_failed=true end
  end
end

-- Aggregate committed message headers and review attempts without reading bodies.
function M.progress(items)
  local index={}
  for _,item in ipairs(items) do index[item.id]=item end
  local store=remuda.butler.task_execution.current_assignments()
  db()
  -- These facts survive session exit. Neither implies that an agent is working.
  local flags=assert(store:query([[SELECT DISTINCT task,'chosen' AS flag FROM task_decisions
    UNION ALL SELECT task,'check_delivery' FROM task_starts WHERE state<>'sent']],{}))
  for _,row in ipairs(flags) do
    local item=index[row.task]
    if item and (item.state=="open" or (item.state=="completed" and row.flag=="chosen")) then
      item[row.flag]=true
    end
  end
  mark_launch_failures(store,index)
  local waiting=assert(store:query([[SELECT r.task,w.alias,w.member,w.instance,b.run
    FROM task_current_assignments r
    LEFT JOIN task_current_writers w ON w.task=r.task AND w.assignment=r.assignment
    LEFT JOIN task_work_starts b ON b.task=w.task AND b.assignment=w.assignment AND b.run=w.run
    JOIN task_starts s ON s.task=r.task AND s.state='sent'
    WHERE r.role='assistant'
      AND NOT EXISTS (SELECT 1 FROM task_sources x WHERE x.task=r.task)
      AND NOT EXISTS (SELECT 1 FROM task_excerpts e WHERE e.task=r.task)]],{}))
  for _,row in ipairs(waiting) do
    local task=index[row.task]
    if task and task.state=="open" then
      task.waiting=true
      if row.run and remuda.butler.task_execution.writer_live(row) then task.work_started=true end
    end
  end
  for _,answer in ipairs(remuda._butler_operator_inbox.task_answers(db())) do
    local item=index[answer.task]
    if item and item.state=="open" then
      item.waiting=nil
      item.work_started=nil
      item.answer=item.answer or {role=answer.role,message=answer.message,count=0}
      item.answer.count=item.answer.count+1
    end
  end
  remuda.butler.task_questions.progress(index)
  remuda.butler.task_blockers.progress(index)
  local rows=assert(db():query([[SELECT task,
    CASE WHEN answer<>'' THEN 'answered' WHEN run='' THEN 'unsent'
      WHEN accepted=1 THEN 'accepted' WHEN invitation='' THEN 'check delivery'
      ELSE 'invited' END AS phase, count(*) AS n
    FROM task_reviews WHERE rowid IN (
      SELECT max(rowid) FROM task_reviews GROUP BY task,entry)
    GROUP BY task,phase ORDER BY task,phase]],{}))
  for _,row in ipairs(rows) do
    local item=index[row.task]
    if item and item.state=="open" then
      local prefix=item.progress and item.progress.." · " or ""
      item.progress=prefix..row.n.." "..row.phase
    end
  end
end

function M.list(id,before)
  local store = db()
  local pending = pending_count(store,id)
  local rows = assert(store:query([[SELECT j.entry,j.body,x.message AS source,z.parent AS revision,b.decision,f.parent,q.body AS question,a.answer AS reply,r.role,r.run,r.invitation,r.accepted,r.answer,
      r.rowid IS NOT NULL AS has_review
    FROM task_journal j
    LEFT JOIN task_revisions z ON z.task=j.task AND z.entry=j.entry
    LEFT JOIN task_excerpts x ON x.task=j.task AND x.entry=j.entry
    LEFT JOIN task_briefs b ON b.task=j.task AND b.entry=j.entry
    LEFT JOIN task_followups f ON f.task=j.task AND f.entry=j.entry
    LEFT JOIN task_journal q ON q.task=f.task AND q.entry=f.parent
    LEFT JOIN task_reviews a ON a.rowid=(SELECT max(rowid) FROM task_reviews WHERE task=f.task AND entry=f.parent)
    LEFT JOIN task_reviews r ON r.rowid=(
      SELECT max(rowid) FROM task_reviews WHERE task=j.task AND entry=j.entry)
    WHERE j.task=? AND j.rowid<? ORDER BY j.rowid DESC LIMIT 51]], {id,boundary(store,id,before)}))
  local entries = {}
  for i=1,math.min(#rows,50) do entries[i]=journal_item(rows[i]) end
  return {decisions=remuda.json.array(decisions(id)),followups=true,ticket=remuda._butler_new_ulid(), pending=pending, entries=remuda.json.array(entries),
    before=before, older=#rows>50 and rows[50].entry or nil}
end
remuda.butler.task_journal = M
