-- Local operator choices. No instruction or workspace comes from a Drive title.
local M = {}
local function db()
  local store = remuda.butler.task_roles.db()
  assert(store:exec([[CREATE TABLE IF NOT EXISTS task_starts(
    ticket TEXT PRIMARY KEY, task TEXT UNIQUE, kind TEXT, request TEXT, state TEXT)]],{}))
  assert(store:exec([[CREATE TABLE IF NOT EXISTS task_choices(
    id TEXT PRIMARY KEY, category TEXT, label TEXT, body TEXT, UNIQUE(category,label,body))]],{}))
  assert(store:exec("CREATE TABLE IF NOT EXISTS task_names(task TEXT PRIMARY KEY,title TEXT)",{}))
  return store
end

function M.workspace()
  local home = assert(remuda._butler_paths.data_home, "No local data home")
  local parent = assert(remuda.fs.realpath(home.."/remuda/butler/."))
  local dir = parent.."/work-"..remuda._butler_new_ulid()
  assert(remuda.fs.mkdir_new(dir)==true, "Cannot create a fresh workspace")
  return dir
end

local function choice(category,id)
  if not id or id=="-" then return end
  local rows=assert(db():query("SELECT * FROM task_choices WHERE category=? AND id=?",{category,id}))
  return assert(rows[1],"Refresh saved choices")
end

local function save(category,label,body)
  assert(label:match("%S") and #label<=96 and not label:find("%c"),"Use a short name")
  local store=db()
  assert(store:exec("INSERT OR IGNORE INTO task_choices VALUES(?,?,?,?)",
    {remuda._butler_new_ulid(),category,label,body}))
  return assert(store:query("SELECT id FROM task_choices WHERE category=? AND label=? AND body=?",
    {category,label,body}))[1].id
end

-- Local rules are copied into the selected task, never into a published pattern.
function M.learn(v)
  local role=v.SCOPE:match("^role:([%w_-]+)$")
  if role then
    assert(remuda.butler.task_team.role(v.ID,role),"Choose a role on this task")
  else
    assert(v.SCOPE=="product" or v.SCOPE=="process","Choose product, process or role:NAME")
  end
  remuda.butler.task_journal.check_text(v.TEXT)
  return save("scope/"..v.SCOPE,v.NAME,v.TEXT)
end

function M.library()
  local rows=assert(db():query([[SELECT id,substr(category,7) AS scope,label,body
    FROM task_choices WHERE category LIKE 'scope/%' ORDER BY rowid DESC LIMIT 20]],{}))
  return remuda.json.array(rows)
end

function M.use_rule(v)
  local rule=assert(db():query([[SELECT id,substr(category,7) AS scope,label,body
    FROM task_choices WHERE category LIKE 'scope/%' AND id=?]],{v.KEY}))[1]
  return remuda.butler.task_team.toggle(v,assert(rule,"Refresh the rules"))
end

function M.remember(v)
  remuda.butler.task_journal.check_text(v.TEXT)
  return save("rule",v.NAME,v.TEXT)
end

-- Copy only the two supported seats. Prompts are explicitly supplied
-- again because the originals can contain private project context.
function M.method(v)
  local team=remuda.butler.task_team.get(v.ID)
  assert(team.version and team.version==v.VERSION and #team.roles==2,"Refresh the team")
  local result={route="writer-review-revise-operator",roles=remuda.json.array({})}
  local prompts={assistant=v.WRITE,reviewer=v.REVIEW}
  for _,seat in ipairs(team.roles) do
    local prompt=assert(prompts[seat.role],"Choose the writer and reviewer pair")
    local parent=seat.role=="reviewer" and "assistant" or "-"
    assert(seat.report==parent and seat.peers=="-","Use the writer-reviewer reporting order")
    remuda.butler.task_journal.check_text(prompt)
    result.roles[#result.roles+1]={role=seat.role,kind=seat.kind,model=seat.model,
      report=parent,peers="-",prompt=prompt,skill=seat.skill}
  end
  return save("method",v.NAME,remuda.json.encode(result))
end

-- Templates never participate in the automatic two-person start path.
function M.template(v)
  local team=remuda.butler.task_team.get(v.ID)
  assert(team.version==v.VERSION and #team.roles>0,"Review the current roles first")
  local roles=remuda.json.array({})
  local include={}
  if v.PROMPTS~="-" then
    for name in v.PROMPTS:gmatch("[^,]+") do include[name]=true end
  end
  for _,seat in ipairs(team.roles) do
    local prompt=include[seat.role] and seat.prompt or ("Perform the "..seat.role.." role.")
    roles[#roles+1]={role=seat.role,kind=seat.kind,model=seat.model,skill=seat.skill,
      report=seat.report,peers=seat.peers,prompt=prompt}
    include[seat.role]=nil
  end
  assert(not next(include),"Select existing role names")
  return save("template",v.NAME,remuda.json.encode({roles=roles}))
end

function M.local_team(id)
  local item=assert(assert(db():query([[SELECT body FROM task_choices
    WHERE category IN ('method','template') AND id=?]],{id}))[1],"Choose a saved team")
  return remuda.json.decode(item.body),id
end

function M.methods()
  return remuda.json.array(assert(db():query(
    "SELECT id,label FROM task_choices WHERE category IN ('method','template') ORDER BY rowid DESC LIMIT 50",{})))
end

function M.choices()
  return remuda.json.array(assert(db():query(
    "SELECT * FROM task_choices WHERE category IN ('rule','method') ORDER BY rowid DESC LIMIT 50",{})))
end

local function resolve(kind,request)
  if ({codex=true,claude=true,opencode=true})[kind] then return kind,request end
  local method=assert(choice("method",kind),"Choose an agent or method")
  local pair=remuda.json.decode(method.body)
  for _,seat in ipairs(pair.roles) do
    if seat.role=="assistant" then
      local skill=seat.skill and ("\nRequested skill: remuda:///butler/skills/"..seat.skill..".md") or ""
      return seat.kind,request.."\n\nWriter instruction\n"..seat.prompt..skill,pair
    end
  end
  error("Missing writer")
end

local function start_reviewer(id)
  local execution=remuda.butler.task_execution
  local v={ID=id,ROLE="reviewer",DIR=M.workspace()}
  execution.folder(v)
  v.REVISION=execution.preview(v).approval
  v.PREVIOUS="-"
  return execution.activate(v)
end

function M.begin(v,create,start)
  remuda._butler_operator_inbox.configured_owner()
  assert(remuda._butler_identity.is_ulid(v.TICKET), "Refresh Tasks")
  assert(v.TEXT:match("%S") and #v.TEXT<=4096, "Describe the work in up to 4096 bytes")
  local rule=choice("rule",v.RULE)
  local kind,request,pair=resolve(v.KIND,v.TEXT)
  if rule then
    request=request.."\n\nGuidance ("..rule.label..")\n"..rule.body
  end
  assert(#request<=4096,"Shorten the request or guidance")
  local store=db()
  local prior=assert(store:query("SELECT * FROM task_starts WHERE ticket=?",{v.TICKET}))[1]
  if prior then
    assert(prior.kind==v.KIND and prior.request==request,"Refresh Tasks before starting another request")
    return prior.task
  end
  local id=remuda._butler_new_ulid()
  assert(store:exec("INSERT INTO task_starts VALUES(?,?,?,?,?)",{v.TICKET,id,v.KIND,request,"pending"}))
  create("Task "..id:sub(-8),id)
  if pair then remuda.butler.task_team.install_pair(id,pair) end
  if start({ID=id,KIND=kind,TEXT=request,DIR=M.workspace()}) then
    assert(store:exec("UPDATE task_starts SET state='sent' WHERE ticket=?",{v.TICKET}))
    if pair then start_reviewer(id) end
  else
    local plan=remuda.butler.task_execution.list(id)[1]
    assert(store:exec("UPDATE task_starts SET state=? WHERE ticket=?",{plan.previous,v.TICKET}))
  end
  return id
end

function M.delivery(id)
  local row=assert(db():query("SELECT ticket,request,state FROM task_starts WHERE task=? AND state!='sent'",{id}))[1]
  if not row then return end
  local status=remuda._butler_bus.launch_failures or {}
  local plan=remuda.butler.task_execution.list(id)[1]
  row.ready=plan and plan.run==row.state or false
  row.failed=plan and plan.last and status[plan.last]~=nil or false
  return row
end

-- Called only by a local operator after a nonblocking launch. Never from
-- a timer or browse, and never resume a different generation to send mail.
function M.deliver(v,start)
  local store=db()
  local row=assert(store:query("SELECT * FROM task_starts WHERE task=? AND ticket=?",{v.ID,v.TICKET}))[1]
  assert(row and remuda._butler_identity.is_ulid(row.state),"Check delivery before continuing")
  local run=remuda.butler.task_execution.verified(v.ID,"assistant",row.state)
  local plan=remuda.butler.task_execution.preview({ID=v.ID,ROLE="assistant"})
  assert(plan.revision==run.rev and plan.session==run.alias,"Workspace changed")
  local kind,_,pair=resolve(row.kind,"")
  local team=remuda.butler.task_team.get(v.ID)
  if pair then
    assert(team.route==pair.route and not team.instructions and not team.guidance and #team.roles==#pair.roles,"Review the team again")
    for i,seat in ipairs(pair.roles) do
      assert(seat.skill==team.roles[i].skill,"Review the changed skill")
      for key,value in pairs(seat) do assert(team.roles[i][key]==value,"Review the changed role") end
    end
  else
    assert(not team.version,"Review the team again")
  end
  assert(store:exec("UPDATE task_starts SET state='pending' WHERE ticket=?",{v.TICKET}))
  assert(start({ID=v.ID,KIND=kind,TEXT=row.request,DIR=plan.workspace.dir}))
  assert(store:exec("UPDATE task_starts SET state='sent' WHERE ticket=?",{v.TICKET}))
  if pair then start_reviewer(v.ID) end
  return v.ID
end

-- A fresh reviewer gets a separate directory and an invitation to one
-- immutable note. Do not inherit the writer's private request or guidance.
function M.reviewer(v)
  local b=remuda.butler
  b.task_journal.body(v)
  assert(not assert(b.task_journal.db():query("SELECT 1 FROM task_reviews WHERE task=? AND entry=? LIMIT 1",
    {v.ID,v.ENTRY}))[1],"Choose an unassigned note")
  b.task_execution.verified(v.ID,"assistant",v.WRITER)
  local team=b.task_team.get(v.ID)
  if not team.version then team.roles=b.task_execution.prepared_roles(v.ID) end
  assert(#team.roles==1 and team.roles[1].role=="assistant" and not team.instructions,
    "Refresh the team before adding a reviewer")
  assert((team.version or "-")==v.VERSION,"Team changed")
  local role={ID=v.ID,ROLE="reviewer",KIND=team.roles[1].kind,MODEL=team.roles[1].model,REPORT="assistant",
    PEERS="-",PROMPT="Review the invited text. Return corrections to the operator using task answer."}
  role.DIR=M.workspace()
  b.task_team.seat(role)
  b.task_execution.folder(role)
  role.ENTRY=v.ENTRY
  b.task_review.queue(role)
  local plan=b.task_execution.preview(role)
  role.REVISION,role.PREVIOUS=plan.approval,"-"
  return b.task_review.pickup(role)
end

function M.rename(v)
  assert(v.NAME:match("%S") and #v.NAME<=240 and not v.NAME:find("%c"),"Use a short local title")
  assert(db():exec("INSERT OR REPLACE INTO task_names VALUES(?,?)",{v.ID,v.NAME}))
  return v.ID
end

function M.titles(items)
  local by_id={}
  for _,item in ipairs(items) do by_id[item.id]=item end
  local filter,args="",{}
  if #items==1 then filter,args=" WHERE task=?",{items[1].id} end
  for _,sql in ipairs({"SELECT task,substr(request,1,60) AS title FROM task_starts",
                       "SELECT task,title FROM task_names"}) do
    for _,row in ipairs(assert(db():query(sql..filter,args))) do
      local item=by_id[row.task]
      if item then item.title=row.title:match("^[^\n]+") or item.title end
    end
  end
end
remuda.butler.task_flow=M
