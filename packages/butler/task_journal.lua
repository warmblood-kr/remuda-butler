-- Operator records stay in local SQLite, never in the replicated Task manifest.
local M = {}
local function db()
  local store = remuda.butler.task_roles.db()
  assert(store:exec([[CREATE TABLE IF NOT EXISTS task_journal (
    task TEXT, entry TEXT, body TEXT, PRIMARY KEY(task,entry))]], {}))
  return store
end

function M.body(v)
  local row = assert(db():query("SELECT body FROM task_journal WHERE task=? AND entry=?",{v.ID,v.ENTRY}))[1]
  return assert(row, "Check the selected note").body
end

function M.record(v)
  assert(remuda._butler_identity.is_ulid(v.ENTRY), "Use the entry key from task browse")
  assert(#v.TEXT <= 4096 and v.TEXT:match("%S"), "Write up to 4096 bytes")
  local store = db()
  assert(store:exec("INSERT OR IGNORE INTO task_journal VALUES(?,?,?)",{v.ID,v.ENTRY,v.TEXT}))
  assert(M.body(v) == v.TEXT, "Entry already used. Refresh the task.")
  return v.ENTRY
end

function M.list(id)
  local rows = assert(db():query([[SELECT entry,body FROM task_journal
    WHERE task=? ORDER BY rowid DESC LIMIT 50]], {id}))
  local lookup = {}
  for _,row in ipairs(rows) do lookup[row.entry] = row end
  for _,review in ipairs(remuda.butler.task_review.reviews(id)) do
    local row = lookup[review.entry]
    if row and not row.review then row.review = review end
  end
  return {ticket=remuda._butler_new_ulid(), pending=remuda.butler.task_review.pending(id),
    entries=remuda.json.array(rows)}
end
remuda.butler.task_journal = M
