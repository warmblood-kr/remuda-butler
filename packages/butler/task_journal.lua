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

function M.record(v)
  assert(remuda._butler_identity.is_ulid(v.ENTRY), "Use the entry key from task browse")
  M.check_text(v.TEXT)
  local store = db()
  assert(store:exec("INSERT OR IGNORE INTO task_journal VALUES(?,?,?)",{v.ID,v.ENTRY,v.TEXT}))
  assert(M.body(v) == v.TEXT, "Entry already used. Refresh the task.")
  return v.ENTRY
end

-- Resolve the immutable cursor within this task. New entries never shift a page.
local function boundary(store,id,before)
  if not before then return math.maxinteger end
  local row = assert(store:query("SELECT rowid AS position FROM task_journal WHERE task=? AND entry=?",
    {id,before}))[1]
  return assert(row,"Unknown journal cursor").position
end

local function item(row)
  local result = {entry=row.entry,body=row.body}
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

function M.list(id,before)
  local store = db()
  local pending = pending_count(store,id)
  local rows = assert(store:query([[SELECT j.entry,j.body,r.role,r.run,r.invitation,r.accepted,r.answer,
      r.rowid IS NOT NULL AS has_review
    FROM task_journal j LEFT JOIN task_reviews r ON r.rowid=(
      SELECT max(rowid) FROM task_reviews WHERE task=j.task AND entry=j.entry)
    WHERE j.task=? AND j.rowid<? ORDER BY j.rowid DESC LIMIT 51]], {id,boundary(store,id,before)}))
  local entries = {}
  for i=1,math.min(#rows,50) do entries[i]=item(rows[i]) end
  return {ticket=remuda._butler_new_ulid(), pending=pending, entries=remuda.json.array(entries),
    before=before, older=#rows>50 and rows[50].entry or nil}
end
remuda.butler.task_journal = M
