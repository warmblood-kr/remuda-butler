-- Teams and product guidance are independent immutable versions. A task binds
-- local copies, so a later Drive edit cannot change an approved launch.
local M = {}
local json = remuda.json
local function db()
  local store = remuda.butler.task_roles.db()
  assert(store:exec([[CREATE TABLE IF NOT EXISTS task_team (
    task TEXT PRIMARY KEY, snapshot TEXT)]], {}))
  return store
end

local function name(s,limit)
  assert(type(s)=="string" and #s <= (limit or 48) and s:match("^[%w_][%w_-]*$"), "Use a short name without spaces")
  return s
end

local function text(s)
  assert(type(s)=="string" and #s <= 4096 and s:match("%S") and not s:find("%z"), "Provide a short instruction")
  return s
end

local function edges(r,index)
  local at, seen = r, {}
  while at.report ~= "-" do
    assert(not seen[at.role], "Reporting cycle")
    seen[at.role] = true
    at = assert(index[at.report], "Unknown reporting role")
  end
  assert(type(r.peers)=="string" and #r.peers<=800,"Invalid collaborators")
  for peer in r.peers:gmatch("[^,]+") do
    assert(peer=="-" or (peer~=r.role and index[peer]),"Unknown collaborator")
  end
end

local function validate(team)
  assert(type(team)=="table" and type(team.roles)=="table" and #team.roles<=16,"Expected up to 16 roles")
  local index = {}
  for _,r in ipairs(team.roles) do
    assert(not index[name(r.role)], "Duplicate role")
    assert(({codex=true,claude=true,opencode=true})[r.kind], "Unknown agent")
    assert(#r.model<=128 and r.model:match("^[%w_./:%-]+$"), "Invalid model")
    text(r.prompt)
    if r.skill then name(r.skill) end
    index[r.role] = r
  end
  for _,r in ipairs(team.roles) do
    edges(r,index)
  end
  return team
end

local function retain(team, seats)
  local index = {}
  for _,seat in ipairs(team.roles) do index[seat.role] = seat end
  for _,prior in ipairs(seats) do
    if not index[prior.role] then
      team.roles[#team.roles+1] = prior
      index[prior.role] = prior
    end
  end
  return team
end

function M.get(id)
  local row = assert(db():query("SELECT snapshot FROM task_team WHERE task=?", {id}))[1]
  if not row then return {roles=json.array({})} end
  return retain(json.decode(row.snapshot),remuda.butler.task_execution.prepared_roles(id))
end

local function save(id,team)
  retain(team,remuda.butler.task_execution.prepared_roles(id))
  team.version = remuda._butler_new_ulid()
  local data = json.encode(validate(team))
  assert(#data<=32768,"Team snapshot too large")
  assert(db():exec("INSERT OR REPLACE INTO task_team VALUES(?,?)", {id,data}))
  return team.version
end

function M.toggle(v,rule)
  local team=M.get(v.ID)
  assert((team.version or "-")==v.VERSION,"Review the latest guidance first")
  assert(#team.roles>0,"Define a role before applying guidance")
  local target=rule.scope:match("^role:(.+)$")
  if target then assert(M.role(v.ID,target),"Unknown role") end
  local keep,scope=json.array({}),rule.scope
  for _,prior in ipairs(team.guidance or {}) do
    if prior.scope==scope then
      assert(prior.id==rule.id,"Remove the current rule for this scope first")
      rule=nil
    else
      keep[#keep+1]=prior
    end
  end
  if rule then keep[#keep+1]=rule end
  team.guidance=#keep>0 and keep or nil
  return save(v.ID,team)
end

function M.instructions(team,role)
  local parts={team.instructions or ""}
  for _,rule in ipairs(team.guidance or {}) do
    if rule.scope=="product" or rule.scope=="process" or rule.scope=="role:"..role then
      parts[#parts+1]=rule.scope.." / "..rule.label.." — "..rule.body
    end
  end
  return table.concat(parts,"\n")
end

function M.install_pair(id,pair)
  assert(pair.route=="writer-review-revise-operator" and #pair.roles==2,"Unknown review method")
  assert(#M.get(id).roles==0,"Keep the original team")
  return save(id,pair)
end

function M.seat(v)
  local team = M.get(v.ID)
  local item = {role=v.ROLE,kind=v.KIND,model=v.MODEL,report=v.REPORT,peers=v.PEERS,prompt=v.PROMPT}
  if v.SKILL and v.SKILL~="-" then item.skill=name(v.SKILL) end
  local pos = #team.roles+1
  for i,r in ipairs(team.roles) do if r.role==v.ROLE then pos=i end end
  team.roles[pos], team.pattern, team.pattern_hash = item, nil, nil
  return save(v.ID,team)
end

local function uri(kind,key)
  return "remuda:///.cluster/" .. kind .. "/" .. name(key,75) .. ".json"
end

local function publish(kind,label,value)
  local key = name(label) .. "-" .. remuda._butler_new_ulid()
  local path = uri(kind,key)
  local body = json.encode(value)
  assert(remuda.vfs.put(path,body))
  assert(remuda.vfs.read(path)==body,"Check the published version")
  return key
end

function M.pattern(v)
  local team = M.get(v.ID)
  assert(#team.roles>0,"Define at least one role")
  return publish("teams",v.NAME,{roles=team.roles})
end

function M.guide(v)
  return publish("projects",v.NAME,{instructions=text(v.TEXT)})
end

local function load_version(kind,key)
  local path = uri(kind,key)
  local entry = assert(remuda.vfs.stat(path))
  assert(entry["local"] and entry.size<=32768 and #entry.conflicts==0,"Resolve Drive version first")
  local value = json.decode(assert(remuda.vfs.read(path)))
  local after = assert(remuda.vfs.stat(path))
  assert(after.sha256==entry.sha256 and #after.conflicts==0, "Drive version changed while reading")
  return value, entry.sha256
end

local function load_team(key)
  local id=key:match("^local:(%w+)$")
  if id then return remuda.butler.task_flow.local_team(id) end
  return load_version("teams",key)
end

function M.compose(v)
  local pattern, pattern_hash = load_team(v.PATTERN)
  validate(pattern)
  local current = M.get(v.ID)
  assert(not current.guidance or #current.guidance==0,"Remove local rules before replacing the team")
  retain(current,remuda.butler.task_execution.prepared_roles(v.ID))
  for _,old in ipairs(current.roles) do
    for _,new in ipairs(pattern.roles) do
      assert(old.role~=new.role or (old.kind==new.kind and old.model==new.model),
        "Review agent and model in Edit role first: "..old.role)
    end
  end
  retain(pattern,current.roles)
  local plan={roles=pattern.roles,pattern=v.PATTERN,pattern_hash=pattern_hash}
  if v.GUIDE~="-" then
    local guide, hash = load_version("projects",v.GUIDE)
    plan.guide,plan.guide_hash,plan.instructions=v.GUIDE,hash,text(guide.instructions)
  end
  validate(plan)
  local stamps={"review",current.version or "-",pattern_hash,plan.guide_hash or "-"}
  for _,seat in ipairs(current.roles) do
    stamps[#stamps+1]=table.concat({seat.role,seat.kind,seat.model},":")
  end
  return {team=plan,token=table.concat(stamps,"|")}
end

function M.apply(v)
  local proposal=M.compose(v)
  assert(not v.TOKEN or v.TOKEN==proposal.token,"Team or product changed. Preview again")
  return save(v.ID,proposal.team)
end

function M.versions(kind)
  local keys = {}
  for _,row in ipairs(assert(remuda.vfs.list("remuda:///.cluster/" .. kind .. "/"))) do
    local key = row.path:match("/([%w_-]+)%.json$")
    if key and row["local"] and #row.conflicts == 0 then keys[#keys+1]=key end
  end
  table.sort(keys,function(a,b) return a:sub(-26)>b:sub(-26) end)
  while #keys>20 do table.remove(keys) end
  return json.array(keys)
end

function M.role(id,role)
  local team = M.get(id)
  for _,item in ipairs(team.roles) do
    if item.role==role then return item,team end
  end
  assert(#team.roles==0,"No such role in this team")
  return nil,team
end

remuda.butler.task_team = M
