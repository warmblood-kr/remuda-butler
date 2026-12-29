-- Local authority. Drive records can be shared, copied or edited by peers.
local M = {}
local json = remuda.json
local initialized
local function db()
  local store = assert(remuda._butler_simple_inbox, "Task roles require SQLite").db
  if initialized == store then return store end
  assert(store:exec([[CREATE TABLE IF NOT EXISTS task_roles (
    task TEXT, role TEXT, assignment TEXT UNIQUE, original TEXT, member TEXT, delivery TEXT,
    pending TEXT DEFAULT '', candidate TEXT DEFAULT '', PRIMARY KEY(task,role))]], {}))
  assert(store:exec([[CREATE TABLE IF NOT EXISTS task_offers (
    request TEXT PRIMARY KEY, delivery TEXT UNIQUE, task TEXT, role TEXT, recipient TEXT)]], {}))
  assert(store:exec([[CREATE TABLE IF NOT EXISTS task_notes (
    id TEXT PRIMARY KEY, task TEXT, role TEXT, decision TEXT, next_action TEXT)]], {}))
  -- Reserve the pending slot in the same SQLite statement as the receipt.
  assert(store:exec([[CREATE TRIGGER IF NOT EXISTS record_task_offer AFTER INSERT ON task_offers
    BEGIN
      UPDATE task_roles SET pending=NEW.delivery,candidate=NEW.recipient
      WHERE task=NEW.task AND role=NEW.role AND pending='';
      SELECT CASE WHEN changes()!=1 THEN RAISE(ABORT,'Role changed') END;
    END]], {}))
  initialized = store
  return store
end

M.db = db

function M.find(id, role)
  return assert(db():query("SELECT * FROM task_roles WHERE task=? AND role=?", {id,role}))[1]
end

function M.task_for_assignment(assignment, original)
  local row = assert(db():query("SELECT task FROM task_roles WHERE assignment=? AND original=?",
    {assignment, original}))[1]
  return row and row.task
end

function M.link(id, role, member, msg)
  local row = M.find(id,role)
  if row then
    assert(row.assignment == msg, "Role already linked. Offer a handoff instead.")
    return
  end
  assert(db():exec("INSERT INTO task_roles(task,role,assignment,original,member,delivery) VALUES(?,?,?,?,?,?)",
    {id,role,msg,member,member,msg}))
end

function M.offer(v)
  local row = assert(M.find(v.ID,v.ROLE), "Link the original assignment first")
  local prior = assert(db():query("SELECT * FROM task_offers WHERE request=?", {v.REQUEST}))[1]
  assert(prior or row.pending == "", "Role already has a pending offer")
  local receipt = remuda._butler_operator_inbox.cli_task_handoff({
    kind="task_handoff", message_id=row.assignment, session=v.SESSION,
    instance_id=v.INSTANCE, request_id=v.REQUEST, text=v.BRIEF,
  }, true)
  local sent = json.decode(receipt)
  if prior then return receipt end
  assert(db():exec("INSERT INTO task_offers VALUES(?,?,?,?,?)",
    {v.REQUEST,sent.message_id,v.ID,v.ROLE,sent.recipient.id}))
  return receipt
end

function M.accept(v, principal)
  local row = assert(M.find(v.ID,v.ROLE), "Unknown role")
  assert(principal.tag == "member", "Only the recipient can accept")
  if row.member == principal.id and row.delivery == v.MESSAGE then return "Already accepted" end
  assert(row.pending == v.MESSAGE and row.candidate == principal.id, "Not your pending offer")
  assert(db():exec([[UPDATE task_roles SET member=candidate,delivery=pending,pending='',candidate=''
    WHERE task=? AND role=? AND pending=? AND candidate=?]], {v.ID,v.ROLE,v.MESSAGE,principal.id}))
  return "Accepted " .. v.ROLE
end

function M.note(v)
  assert(M.find(v.ID,v.ROLE), "Unknown role")
  assert(#v.DECISION + #v.NEXT <= 8192, "Use a short approved summary")
  local id = remuda._butler_new_ulid()
  assert(db():exec("INSERT INTO task_notes VALUES(?,?,?,?,?)", {id,v.ID,v.ROLE,v.DECISION,v.NEXT}))
  return id
end

function M.context(v, principal)
  local row = assert(M.find(v.ID,v.ROLE), "Unknown role")
  assert(principal.tag == "operator" or row.member == principal.id, "Not the current assignee")
  local notes = assert(db():query([[SELECT decision,next_action FROM task_notes
    WHERE task=? AND role=? ORDER BY rowid DESC LIMIT 1]], {v.ID,v.ROLE}))
  if not notes[1] then return "" end
  return "Decision: " .. notes[1].decision .. "\nNext: " .. notes[1].next_action
end

function M.rows(id)
  return assert(db():query("SELECT * FROM task_roles WHERE task=? ORDER BY role", {id}))
end

function M.describe(id)
  local lines = {}
  for _, row in ipairs(M.rows(id)) do
    lines[#lines+1] = row.role .. "  current " .. row.member .. "  delivery " .. row.delivery
    if row.pending ~= "" then
      lines[#lines+1] = row.role .. "  offered to " .. row.candidate .. "  pending " .. row.pending
    end
  end
  return lines
end

function M.mine(member)
  local lines, linked = {}, {}
  for _,row in ipairs(assert(db():query("SELECT * FROM task_roles WHERE member=? OR candidate=? OR original=?", {member,member,member}))) do
    linked[row.assignment] = true
    if row.member == member then
      lines[#lines+1] = row.task .. "  " .. row.role .. "  assignment " .. row.delivery
    end
    if row.candidate == member then
      lines[#lines+1] = row.task .. "  " .. row.role .. "  pending " .. row.pending
    end
  end
  return lines, linked
end

remuda.butler.task_roles = M
