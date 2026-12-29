-- A Drive space survives a session. Its contents are data, never instructions
-- to grant mail access, launch an agent, or remove a working directory.
local M = {}
local prefix = "remuda:///tasks/"
local marker = ".task/TASK.md"

local function check(ok, reason)
  if not ok then error(reason or "Drive unavailable", 0) end
  return ok
end

local function root(id)
  check(remuda._butler_identity.is_ulid(id), "Expected a task ID")
  return prefix .. id .. "/"
end

local function title(text)
  check(text and #text <= 240 and text:match("%S") and not text:find("%c"), "Expected a single-line task title (1–240 bytes)")
  return text
end

local function write(uri, text)
  check(remuda.vfs.put(uri, text))
  check(check(remuda.vfs.read(uri)) == text, "Drive readback mismatch at " .. uri)
end

local function create(text,id)
  id = id or remuda._butler_new_ulid()
  local path = root(id)
  check(#check(remuda.vfs.list(path)) == 0, "Task already exists")
  write(path .. marker, title(text))
  return id .. "  " .. path
end

-- Cache only immutable title bytes, keyed by the digest in this listing.
local names, cached = {}, 0
local function catalog(with_state)
  local lines,events = {},{}
  for _, row in ipairs(check(remuda.vfs.list(prefix))) do
    local event=with_state and row.path:match("^tasks/([^/]+)/%.task/events/")
    if event then
      events[event]=events[event] or {}
      table.insert(events[event],row)
    end
    local id = row.path:match("^tasks/([^/]+)/%.task/TASK%.md$")
    if remuda._butler_identity.is_ulid(id) then
      local ok, name = false, nil
      if row.size <= 240 and row["local"] and #row.conflicts == 0 then
        name = names[row.sha256]
        if name then
          ok = true
        else
          ok, name = pcall(title, remuda.vfs.read(root(id) .. marker))
          if ok then
            if cached >= 512 then names, cached = {}, 0 end
            names[row.sha256], cached = name, cached + 1
          end
        end
      end
      lines[#lines + 1] = {id = id, title = ok and name or "[unavailable]"}
    end
  end
  if with_state then
    for _,item in ipairs(lines) do
      local ok,head=pcall(remuda.butler.task_history.load,root(item.id),events[item.id] or {})
      item.state=ok and head.state or "Check history"
    end
  end
  table.sort(lines, function(a, b) return a.id > b.id end)
  return lines
end

local function list()
  local lines = {}
  for _, row in ipairs(catalog()) do lines[#lines + 1] = row.id .. "  " .. row.title end
  return table.concat(lines, "\n")
end

local execution = remuda.butler.task_execution
local roles = remuda.butler.task_roles
local history = remuda.butler.task_history
local function existing(id)
  local path = root(id)
  local row = check(remuda.vfs.stat(path .. marker))
  check(row.size <= 240 and #row.conflicts == 0, "Invalid or conflicting task")
  return path, title(check(remuda.vfs.read(path .. marker)))
end

local function link(id, role, message)
  local path = existing(id)
  check(history.load(path).state == "open", "Reopen this task first")
  check(#role <= 48 and role:match("^[%w_-]+$"), "Expected a role slug")
  local recipient = remuda._butler_operator_inbox.task_recipient(message)
  roles.link(id, role, recipient, message)
  local uri = path .. ".task/team/" .. role .. "/" .. recipient .. "/" .. message .. ".json"
  local record = remuda.json.encode({role = role, member = recipient, assignment = message})
  if #check(remuda.vfs.list(uri)) == 0 then write(uri, record) end
  return uri
end

local function team(path)
  local lines = roles.describe(path:match("/tasks/([^/]+)/"))
  for _, row in ipairs(check(remuda.vfs.list(path .. ".task/team/"))) do
    local role, member, message = row.path:match("/team/([%w_-]+)/(%w+)/(%w+)%.json$")
    if role and remuda._butler_identity.is_ulid(member) and remuda._butler_identity.is_ulid(message) then
      lines[#lines + 1] = role .. "  member " .. member .. "  assignment " .. message
    end
  end
  return lines
end

local function mine(principal)
  check(principal.tag == "member", "Run task mine from a registered Butler member")
  local lines, linked = roles.mine(principal.id)
  for _,line in ipairs(execution.executor(principal)) do lines[#lines+1] = line end
  for _, row in ipairs(check(remuda.vfs.list(prefix))) do
    local id, role, member, msg = row.path:match("^tasks/(%w+)/%.task/team/([%w_-]+)/(%w+)/(%w+)%.json$")
    if not linked[msg] and member == principal.id and remuda._butler_identity.is_ulid(id) and remuda._butler_identity.is_ulid(msg) then
      lines[#lines + 1] = id .. "  " .. role .. "  assignment " .. msg
    end
  end
  return table.concat(lines, "\n")
end

local function recall(id, message, before, principal)
  local path = existing(id)
  check(remuda._butler_identity.is_ulid(message), "Expected a linked assignment ID")
  if before then check(before:match("^%d+$") and tonumber(before) > 0, "Invalid page cursor") end
  for _, row in ipairs(check(remuda.vfs.list(path .. ".task/team/"))) do
    if row.path:match("/team/[%w_-]+/%w+/(%w+)%.json$") == message then
      if principal.tag == "member" then
        check(not before, "Member recall opens one delivered assignment")
        return remuda._butler_inbox_message(principal.id, message)
      end
      local page = remuda._butler_operator_inbox.task_history(message, tonumber(before))
      return remuda.json.encode(page)
    end
  end
  error("Assignment is not linked to this task", 0)
end

local function show(id)
  local path, name = existing(id)
  local head, log, reviewed = history.load(path)
  local lines = {name .. "  [" .. head.state .. "]", path .. "artifacts/"}
  for _, row in ipairs(check(remuda.vfs.list(path .. "artifacts/"))) do
    lines[#lines + 1] = "remuda:///" .. row.path
  end
  for _, change in ipairs(history.compare(path, reviewed)) do lines[#lines+1] = change end
  for _, line in ipairs(team(path)) do lines[#lines + 1] = line end
  for _, item in ipairs(log) do lines[#lines + 1] = item end
  return table.concat(lines, "\n")
end

local function save(id, name, body)
  local path = existing(id)
  check(history.load(path).state == "open", "Reopen this task first")
  check(name:match("^[^./\\][^/\\]*$") and not name:find("%c"), "Expected a file name")
  check(body and #body <= 65536, "Supply up to 64 KiB on stdin")
  local uri = path .. "artifacts/" .. remuda._butler_new_ulid() .. "/" .. name
  write(uri, body)
  return uri
end

local function conversation_item(binding,message)
  if message.receipt_of then return end
  local boundary=utf8.offset(message.text,65537)
  local direct=message.thread_id==binding.assignment and message.in_reply_to==binding.assignment
    and message.from and message.from.id==binding.original
  return {source=direct and message.message_id or nil,
    text=boundary and message.text:sub(1,boundary-1) .. "…" or message.text,
    truncated=boundary~=nil, original=message.message_id==binding.assignment,
    sender=message.from and message.from.id}
end

local function latest_message(binding)
  local ok,page=pcall(remuda._butler_operator_inbox.task_history,binding.assignment)
  if not ok then return end
  for i=#page.messages,1,-1 do
    local item=conversation_item(binding,page.messages[i])
    if item then return item end
  end
end

local function thread(v)
  local binding=assert(roles.find(v.ID,v.ROLE),"Check this assignment")
  local before=v.BEFORE and assert(math.tointeger(v.BEFORE),"Invalid cursor")
  assert(not before or before>0,"Invalid cursor")
  local page=remuda._butler_operator_inbox.task_history(binding.assignment,before)
  local messages={}
  for _,m in ipairs(page.messages) do
    local item=conversation_item(binding,m)
    if item then messages[#messages+1]=item end
  end
  return {role=v.ROLE,messages=remuda.json.array(messages),
    older=page.previous_before_seq and tostring(page.previous_before_seq)}
end

local function browse(id, principal, before, proposal, conversation)
  check(not before or principal.tag=='operator', 'Journal pages require the local operator')
  local operator=principal.tag=="operator" and remuda._butler_simple_inbox
  if not id then
    local items=catalog(operator)
    if operator then
      remuda.butler.task_flow.titles(items)
      remuda.butler.task_journal.progress(items)
    end
    return remuda.json.encode({tasks=remuda.json.array(items),choices=operator and remuda.butler.task_flow.choices() or nil,start_ticket=operator and remuda._butler_operator_inbox.enabled() and remuda._butler_new_ulid() or nil})
  end
  local path, name = existing(id)
  if operator then
    local item={id=id,title=name}
    remuda.butler.task_flow.titles({item})
    name=item.title
  end
  local head, _, reviewed, archive = history.load(path)
  local files,versions = {},{}
  for _, row in ipairs(check(remuda.vfs.list(path .. "artifacts/"))) do
    if operator and row["local"] and #row.conflicts==0 then
      versions[#versions+1]={path=row.path,version=tostring(row.version),sha=row.sha256}
    end
    files[#files + 1] = "remuda:///" .. row.path
  end
  local bindings = {}
  for _,row in ipairs(roles.rows(id)) do
    if principal.tag == "operator" or principal.id == row.member then
      local summary = roles.context({ID=id, ROLE=row.role}, principal)
      local latest = principal.tag == "operator" and latest_message(row) or nil
      bindings[#bindings+1] = {role=row.role, member=row.member, summary=summary, conversation=latest}
    end
  end
  local ok, copies = pcall(history.copies,path,reviewed,archive)
  local warnings = history.compare(path,reviewed)
  if not ok then warnings[#warnings+1] = "Review copies unavailable. Keep the workspace." end
  return remuda.json.encode({id = id, title = name, state = head.state,
    library = operator and remuda.butler.task_flow.library() or nil,
    flow = operator and true or nil, local_title = operator and true or nil,
    blocker = operator and remuda.butler.task_blockers.detail(id) or nil,
    inquiry = operator and remuda.butler.task_questions.detail(id) or nil,
    delivery = operator and remuda.butler.task_flow.delivery(id) or nil,
    fresh_team = operator and true or nil,
    restore_team = principal.tag=="operator" or nil,
    role_folders = principal.tag == "operator" or nil,
    journal = principal.tag == "operator" and remuda.butler.task_evidence.attach(id,remuda.butler.task_journal.list(id,before)) or nil,
    copies = ok and copies or nil,
    drafts=operator and true or nil, proposal=proposal, conversation=conversation, threads=operator and true or nil,
    methods=operator and remuda.butler.task_flow.methods() or nil,
    versions=operator and remuda.json.array(versions) or nil,
    result=operator and ok and remuda.butler.task_journal.result(id,archive,reviewed,copies) or nil,
    patterns = principal.tag == "operator" and remuda.butler.task_team.versions("teams") or nil,
    guides = principal.tag == "operator" and remuda.butler.task_team.versions("projects") or nil,
    team = principal.tag == "operator" and remuda.butler.task_team.get(id) or nil,
    bindings = remuda.json.array(bindings),
    executions = remuda.json.array(principal.tag == "operator" and execution.list(id) or {}),
    warnings = remuda.json.array(warnings),
    files = remuda.json.array(files), roles = remuda.json.array(team(path))})
end

local function open_role(fn)
  return function(v,p)
    local path = existing(v.ID)
    check(history.load(path).state == "open", "Reopen this task first")
    return fn(v,p)
  end
end

function M.result_events_enabled()
  return os.getenv("REMUDA_BUTLER_TEST_RESULT_EVENTS") == "1"
end

local function publication_node()
  for _,node in ipairs(check(remuda.cluster.nodes(),"Local publication node is unavailable")) do
    if node.self then return node.fingerprint end
  end
  error("Local publication node is unavailable",0)
end

local function review_result(id, event)
  local path = existing(id)
  local _, _, reviewed, archive, at = history.load(path)
  check(archive == event and type(at)=="number", "Select the current completed review")
  local copies = history.copies(path,reviewed,archive)
  local result = check(remuda.butler.task_journal.pinned_result(id,archive,reviewed,copies),
    "No reviewed result is stored for this completion")
  local row = check(remuda.vfs.stat(result.copy))
  check(row["local"] and #row.conflicts==0 and row.sha256==result.sha256 and row.size<=65536,
    "Review copy is unavailable or larger than 64 KiB")
  result.text = check(remuda.vfs.read(result.copy),"Review copy is unavailable")
  check(#result.text<=65536 and utf8.len(result.text),"Review copy must be UTF-8 text of up to 64 KiB")
  check(remuda.butler.guard_approval.sha256(result.text)==result.sha256,"Review copy changed while reading")
  result.timestamp = os.date("!%Y-%m-%dT%H:%M:%SZ",at)
  return result
end

function M.shared_result(mailbox, thread, original, event_id)
  local journal = remuda.butler.task_journal
  local grant = journal.result_grant(publication_node(),mailbox,thread)
  if not grant then
    check(not event_id,"Task result is unavailable to this publication")
    return remuda.json.object({})
  end
  local id = "evt_" .. grant.event
  check(not event_id or event_id==id,"Task result is unavailable to this publication")
  check(roles.task_for_assignment(thread,original)==grant.task,"Task result is unavailable to this publication")
  local ok,result = pcall(review_result,grant.task,grant.event)
  check(ok,"Task result is unavailable to this publication")
  result.task_id,result.event_id = grant.task,id
  if not event_id then result.text = nil end
  result.copy = nil
  return result
end

local function retire(v)
  local path = existing(v.ID)
  local head, _, reviewed, archive = history.load(path)
  check(head.state == "completed" and reviewed, "Complete the task first")
  check(#history.compare(path, reviewed) == 0, "Resolve changes since review first")
  check(archive or #reviewed==0, "Reopen and complete this legacy review to preserve its files")
  history.copies(path,reviewed,archive)
  local inventory = check(remuda.vfs.list(path .. "artifacts/"))
  local bytes = 0
  for _,file in ipairs(inventory) do
    bytes = bytes + file.size
    check(bytes <= 8 * 1024 * 1024, "Review larger artifacts outside the cleanup flow")
    check(remuda.vfs.read("remuda:///" .. file.path), "Cannot read reviewed artifact")
  end
  check(#history.compare(path, reviewed) == 0, "Artifacts changed during review")
  return execution.retire(v)
end

local function start(v)
  local message=execution.start(v)
  if message then return link(v.ID,"assistant",message) end
end

local actions = {
  rename = function(v) existing(v.ID); return remuda.butler.task_flow.rename(v) end,
  reviewer = open_role(remuda.butler.task_flow.reviewer),
  template = open_role(remuda.butler.task_flow.template),
  method = open_role(remuda.butler.task_flow.method),
  remember = open_role(remuda.butler.task_flow.remember),
  begin = function(v) return remuda.butler.task_flow.begin(v,create,start) end,
  queue = open_role(remuda.butler.task_review.queue),
  invite = open_role(remuda.butler.task_review.invite),
  block = open_role(remuda.butler.task_blockers.block),
  unblock = open_role(remuda.butler.task_blockers.unblock),
  ask = open_role(remuda.butler.task_questions.ask),
  resolve = open_role(remuda.butler.task_questions.resolve),
  started = open_role(execution.started),
  take = open_role(remuda.butler.task_review.take),
  answer = open_role(remuda.butler.task_review.answer),
  prove = open_role(remuda.butler.task_review.prove),
  approve = open_role(remuda.butler.task_evidence.approve),
  pickup = open_role(remuda.butler.task_review.pickup),
  revise = open_role(remuda.butler.task_journal.revise),
  follow = open_role(remuda.butler.task_journal.follow),
  learn = open_role(remuda.butler.task_flow.learn),
  configure = open_role(remuda.butler.task_flow.use_rule),
  brief = open_role(remuda.butler.task_journal.continue_from),
  choose = open_role(remuda.butler.task_journal.choose_mail),
  adopt = open_role(remuda.butler.task_journal.adopt),
  excerpt = open_role(remuda.butler.task_journal.excerpt),
  draft = open_role(function(v,p)
    local assignment=execution.assignment(v)
    local binding=roles.find(v.ID,v.ROLE)
    local m=remuda._butler_operator_inbox.task_reply(assignment,v.MESSAGE)
    return browse(v.ID,p,nil,nil,{focused=true,role=v.ROLE,messages=remuda.json.array({conversation_item(binding,m)})})
  end),
  record = open_role(remuda.butler.task_journal.record),
  start = open_role(function(v) return start(v) or "Starting. Confirm delivery once ready." end),
  deliver = open_role(function(v) return remuda.butler.task_flow.deliver(v,start) end),
  reconcile = open_role(execution.reconcile),
  seat = open_role(remuda.butler.task_team.seat),
  pattern = open_role(remuda.butler.task_team.pattern),
  guide = open_role(remuda.butler.task_team.guide),
  thread = function(v,p) return browse(v.ID,p,nil,nil,thread(v)) end,
  compose = open_role(function(v,p)
    return browse(v.ID,p,nil,remuda.butler.task_team.compose(v))
  end),
  apply = open_role(remuda.butler.task_team.apply),
  retire = retire,
  isolate = open_role(execution.isolate),
  restore = open_role(execution.restore),
  folder = open_role(execution.folder),
  prepare = open_role(execution.prepare),
  preview = open_role(function(v) return remuda.json.encode(execution.preview(v)) end),
  fresh = open_role(execution.fresh),
  activate = open_role(execution.activate),
  resume = open_role(execution.resume),
  note = open_role(roles.note),
  context = function(v,p) existing(v.ID); return roles.context(v,p) end,
  offer = open_role(roles.offer),
  accept = open_role(roles.accept),
  create = function(v) return create(v.TITLE) end,
  list = list,
  mine = function(_, principal) return mine(principal) end,
  browse = function(v,p) return browse(v.ID,p,v.BEFORE) end,
  show = function(v) return show(v.ID) end,
  link = function(v) return link(v.ID, v.ROLE, v.MESSAGE) end,
  recall = function(v, principal) return recall(v.ID, v.MESSAGE, v.BEFORE, principal) end,
  save = function(v, _, stdin)
    check(v.INPUT == "-", "Use - to read the artifact from stdin")
    return save(v.ID, v.NAME, stdin)
  end,
  export = open_role(function(v)
    local body=remuda.butler.task_journal.chosen_text(v)
    return save(v.ID,"result.txt",body)
  end),
  finish = open_role(function(v)
    return history.transition(existing(v.ID),"completed",write,function(event)
      remuda.butler.task_journal.pin(v,event)
    end)
  end),
  ["share-result"] = function(v)
    check(M.result_events_enabled(),"Task result test publication is disabled")
    local mailbox,original = remuda._butler_operator_inbox.task_result_thread(v.THREAD)
    check(roles.task_for_assignment(v.THREAD,original)==v.ID,"Link this task to the original tunnel assignment first")
    review_result(v.ID,v.EVENT)
    remuda.butler.task_journal.share_result(publication_node(),mailbox,v.THREAD,v.ID,v.EVENT)
    return "evt_" .. v.EVENT
  end,
  ["unshare-result"] = function(v)
    local mailbox = remuda._butler_operator_inbox.task_result_thread()
    local removed = remuda.butler.task_journal.unshare_result(publication_node(),mailbox,v.THREAD,v.ID,v.EVENT)
    return removed and "Result grant removed" or "No active result grant"
  end,
  complete = function(v) return history.transition(existing(v.ID), "completed", write) end,
  reopen = function(v) return history.transition(existing(v.ID), "open", write) end,
}

local function spec(about, ...)
  local args = {}
  for _, word in ipairs({...}) do
    local name = word:gsub("%?$", "")
    args[#args + 1] = {name = name, help = name:lower(), required = name == word}
  end
  return {about = about, args = args, next = "remuda butler task list"}
end

M.spec = {name = "remuda butler task", verbs = {
  queue = spec("Mark a note for later review without sharing it", "ID","ENTRY","ROLE"),
  invite = spec("Invite one verified execution to review a note", "ID","ENTRY","ROLE","RUN"),
  block = spec("Report an obstacle","ID","ASSIGNMENT","RUN","BLOCK","OWNER","REASON","CONDITION"),
  unblock = spec("Record how this obstacle was cleared","ID","BLOCK","TEXT"),
  ask = spec("Ask the operator for a decision","ID","ASSIGNMENT","RUN","QUESTION","TEXT","EVIDENCE"),
  resolve = spec("Answer this writer question once","ID","QUESTION","TEXT"),
  started = spec("Report starting your assigned work","ID","ASSIGNMENT","RUN"),
  take = spec("Accept and read a review as its recipient", "ID","ENTRY","RUN"),
  answer = spec("Answer an accepted question", "ID","ENTRY","RUN","TEXT"),
  prove = spec("Attach two matching task test logs", "ID","ENTRY","RUN","BASELINE","CANDIDATE"),
  approve = spec("Approve this exact comparison", "ID","ENTRY","TICKET"),
  pickup = spec("Resume and invite one role", "ID","ROLE","ENTRY","REVISION","PREVIOUS"),
  revise = spec("Prepare a private revision for the writer","ID","ENTRY","PARENT","RUN","TEXT"),
  follow = spec("Queue a follow-up for the same role", "ID","ENTRY","PARENT","TEXT"),
  learn = spec("Save local product, process or role guidance","ID","SCOPE","NAME","TEXT"),
  configure = spec("Toggle one saved rule for future launches","ID","KEY","VERSION"),
  brief = spec("Queue only the reviewed excerpt","ID","ENTRY","DECISION","ROLE","TEXT"),
  excerpt = spec("Save a private excerpt for review","ID","ENTRY","ROLE","MESSAGE","TEXT"),
  draft = spec("Inspect an exact reply without reading it","ID","ROLE","MESSAGE"),
  choose = spec("Choose an original Inbox reply","ID","TICKET","ROLE","MESSAGE","PRIOR","REASON"),
  adopt = spec("Choose this exact private result", "ID","TICKET","ENTRY","RUN","PRIOR","REASON"),
  record = spec("Save a private operator entry using the browse ticket", "ID","ENTRY","TEXT"),
  rename = spec("Name this task on this computer","ID","NAME"),
  reviewer = spec("Invite a new reviewer to one selected note","ID","ENTRY","WRITER","VERSION"),
  template = spec("Save selected role instructions and team locally","ID","NAME","PROMPTS","VERSION"),
  method = spec("Save a private review method","ID","NAME","WRITE","REVIEW","VERSION"),
  remember = spec("Save one local instruction","ID","NAME","TEXT"),
  begin = spec("Start once in a fresh local workspace","TICKET","KIND","TEXT","RULE?"),
  deliver = spec("Deliver after exact launch registration","ID","TICKET"),
  start = spec("Start a local task in an existing folder", "ID","DIR","KIND","TEXT"),
  reconcile = spec("Check an interrupted launch without repeating it", "ID","ROLE","ATTEMPT"),
  seat = spec("Edit one role. Use - for no leader or peers", "ID","ROLE","KIND","MODEL","REPORT","PEERS","PROMPT","SKILL?"),
  pattern = spec("Publish this role graph to Drive", "ID","NAME"),
  guide = spec("Publish approved project guidance to Drive", "ID","NAME","TEXT"),
  thread = spec("Read a local assignment page","ID","ROLE","BEFORE?"),
  compose = spec("Preview a team and optional product","ID","PATTERN","GUIDE"),
  apply = spec("Bind team and project versions. Use - for no guide", "ID","PATTERN","GUIDE","TOKEN?"),
  isolate = spec("Create a dedicated detached worktree", "ID","ROLE","DIR","KIND","MODEL?"),
  retire = spec("Close a checked execution or archive its inactive dedicated worktree", "ID","ROLE","REVISION"),
  restore = spec("Move an archived worktree back", "ID","ROLE","REVISION"),
  folder = spec("Prepare a configured role in a separate existing non-Git folder", "ID","ROLE","DIR"),
  prepare = spec("Inspect a clean local Git worktree", "ID","ROLE","DIR","KIND","MODEL?"),
  preview = spec("Check a role before launch", "ID","ROLE"),
  fresh = spec("Start an unassigned seat in a new folder","ID","ROLE","VERSION"),
  activate = spec("Continue only the previewed role generation", "ID","ROLE","REVISION","PREVIOUS"),
  resume = spec("Resume a previewed role", "ID","ROLE","REVISION"),
  note = spec("Share an approved summary with this role", "ID","ROLE","DECISION","NEXT"),
  context = spec("Read the last approved summary", "ID","ROLE"),
  offer = spec("Offer a linked role to a registered member", "ID","ROLE","SESSION","INSTANCE","REQUEST","BRIEF"),
  accept = spec("Accept your pending handoff", "ID","ROLE","MESSAGE"),
  create = spec("Create a Drive task with a quoted title", "TITLE"),
  list = spec("List task IDs and titles"),
  mine = spec("Find assignments for this Butler member"),
  browse = spec("Return the task list or detail as JSON, optionally before an entry", "ID?", "BEFORE?"),
  show = spec("Show state, artifacts and assignment references", "ID"),
  link = spec("Link an original operator assignment", "ID", "ROLE", "MESSAGE"),
  recall = spec("Read a linked assignment or operator thread", "ID", "MESSAGE", "BEFORE?"),
  save = spec("Save a new artifact version from stdin using -", "ID", "NAME", "INPUT"),
  export = spec("Share only the chosen text as a new Drive artifact","ID","DECISION"),
  finish = spec("Complete with this reviewed file", "ID","DECISION","FILE","VERSION","SHA"),
  ["share-result"] = spec("Grant an exact reviewed result to a local test publication", "ID","THREAD","EVENT"),
  ["unshare-result"] = spec("Revoke an exact local result grant", "ID","THREAD","EVENT"),
  complete = spec("Record completion and the artifact inventory", "ID"),
  reopen = spec("Reopen without replaying messages", "ID"),
}}

function M.help()
  local lines = {}
  for verb, entry in pairs(M.spec.verbs) do
    local words = {M.spec.name, verb}
    for _, arg in ipairs(entry.args) do
      words[#words + 1] = arg.required and arg.name or "[" .. arg.name .. "]"
    end
    lines[#lines + 1] = table.concat(words, " ") .. "  " .. entry.about
  end
  table.sort(lines)
  return table.concat(lines, "\n")
end

function M.cli(report, principal, stdin)
  if report.kind == "help" then return report.text end
  if not report.ok then return remuda.fail(report.text, report.code) end
  if principal.tag ~= "operator" and principal.tag ~= "member" then
    return remuda.fail("Unknown Butler caller", 1)
  end
  local shared = {create=true, list=true, mine=true, browse=true, show=true, recall=true,
    block=true, unblock=true, ask=true, started=true, take=true, prove=true, answer=true, save=true, context=true, accept=true}
  if principal.tag ~= "operator" and not shared[report.verb] then
    return remuda.fail("This task action requires the local operator", 1)
  end
  local ok, result = pcall(actions[report.verb], report.values, principal, stdin)
  if not ok then return remuda.fail(tostring(result), 1) end
  return result
end
remuda.butler.task_space = M
