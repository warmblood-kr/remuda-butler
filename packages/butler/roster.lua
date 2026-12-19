-- The live roster on disk, so a fresh Lua image can take back sessions that
-- outlived it (`remuda reload`, remuda#713: host-backed sessions keep their
-- names, processes and instance ids; the image starts empty).
--
-- One private (0600) JSON file next to agents.jsonl. It holds who is who and
-- where: alias, durable id, kind, leader, cwd, sandbox, instance id. Never a
-- capability token, a task or any message text.
local config = assert(remuda._butler_roster_config)
local bus = assert(config.bus)
local M = {}
M.path = config.data_home and (config.data_home .. "/remuda/butler/roster.json") or nil
M.VERSION = 1

local function json() return type(remuda.json) == "table" and remuda.json or nil end
local function list(value)
  if type(value) ~= "table" then return nil end
  local out = {}
  for _, item in ipairs(value) do if type(item) == "string" then out[#out + 1] = item end end
  return out
end

-- The rows worth keeping: proven-bound rows only, since adoption matches on
-- the instance id and an unbound row could not be told from a reused name.
function M.rows()
  local rows = {}
  for alias, agent in pairs(bus.agents) do
    if type(agent) == "table" and type(agent.id) == "string" and agent.id ~= ""
        and agent.instance_binding == 1 and type(agent.instance_id) == "string" and agent.instance_id ~= "" then
      rows[#rows + 1] = { alias = alias, id = agent.id, kind = agent.kind, model = agent.model,
        session_name = agent.session_name or alias, parent = agent.parent, parent_id = agent.parent_id,
        cwd = agent.cwd, sandbox = agent.sandbox, writable = list(agent.writable),
        instance_id = agent.instance_id,
        remote_leader = type(agent.remote_leader) == "table"
          and agent.remote_leader.member_instance == agent.instance_id and agent.remote_leader or nil,
        native = type(agent.native) == "table" and type(agent.native.path) == "string"
          and agent.native.path ~= "" and type(agent.native.nonce) == "string"
          and { path = agent.native.path, nonce = agent.native.nonce,
            kind = agent.native.kind, session = agent.native.row_id,
            session_token = agent.native.session_token,
            generation = agent.native.generation,
            awaiting_publication = agent.native.awaiting_publication,
            awaiting_since = agent.native.awaiting_since } or nil,
        status_path = type(agent.telemetry) == "table" and agent.telemetry.status_path or nil }
    end
  end
  for alias, parked in pairs(bus.parked_agents or {}) do
    if not bus.agents[alias] then rows[#rows + 1] = parked.roster end
  end
  table.sort(rows, function(a, b) return a.alias < b.alias end)
  return rows
end

function M.park(name, instance, recoveries)
  local agent = bus.agents[name]
  local intent = recoveries and recoveries[name]
  if name == "butler" or not agent or not instance or not intent
      or agent.instance_id ~= instance or intent.instance_id ~= instance then return false end
  for _, row in ipairs(M.rows()) do
    if row.alias == name and row.instance_id == instance then
      bus.parked_agents = bus.parked_agents or {}
      bus.parked_agents[name] = { id = row.id, parent = row.parent, parent_id = row.parent_id,
        children = agent.children, roster = row, recovery = intent }
      return true
    end
  end
  return false
end

local last_text
-- Write the roster when it changed. Errors are returned, never raised: a
-- failed write only costs adoption after a reload.
function M.save()
  local codec = json()
  if not M.path or not codec or not (remuda.fs and type(remuda.fs.write_atomic) == "function") then
    return nil, "roster unavailable on this core"
  end
  local rows = M.rows()
  local ok, text = pcall(codec.encode, { version = M.VERSION,
    rows = type(codec.array) == "function" and codec.array(rows) or rows })
  if not ok then return nil, tostring(text) end
  if text == last_text then return true end
  local dir = M.path:match("^(.*)/[^/]+$")
  if dir then pcall(remuda.mkdir, dir) end
  local wrote, why = remuda.fs.write_atomic(M.path, text, { private = true })
  if not wrote then return nil, tostring(why) end
  last_text = text
  return true
end

function M.load()
  local codec = json()
  if not M.path or not codec then return {} end
  local file = io.open(M.path, "rb")
  if not file then return {} end
  local text = file:read("a") or ""
  file:close()
  local ok, value = pcall(codec.decode, text)
  if not ok or type(value) ~= "table" or value.version ~= M.VERSION or type(value.rows) ~= "table" then return {} end
  local rows = {}
  for _, row in ipairs(value.rows) do
    if type(row) == "table" and type(row.alias) == "string" and type(row.id) == "string"
        and type(row.instance_id) == "string" and row.instance_id ~= "" then
      rows[#rows + 1] = row
    end
  end
  return rows
end

-- Rebuild bus.agents from the roster for every session that is still the same
-- live instance and whose identity is still running. Only on a fresh image
-- (no row in memory). Returns the adopted aliases, sorted.
-- Each adopted row gets a fresh capability record that no bridge holds: an
-- old MCP bridge's token died with the old image, while CLI callers are
-- attributed by session and instance (remuda#800).
function M.adopt(sessions, recoveries)
  -- Any row at all means this image already knows its team (an in-image mod reload).
  if next(bus.agents) ~= nil then return {} end
  local live, live_id = {}, {}
  for _, session in ipairs(type(sessions) == "table" and sessions or {}) do
    if session.alive and type(session.name) == "string" and type(session.instance_id) == "string" then
      live[session.name] = session.instance_id
      if type(session.id) == "string" and session.id ~= "" then live_id[session.name] = session.id end
    end
  end
  local adopted = {}
  bus.parked_agents = {}
  for _, row in ipairs(M.load()) do
    local name = row.session_name or row.alias
    local identity = bus.identity_ids[row.id]
    local intent = recoveries and recoveries[name]
    local parked = row.alias ~= "butler" and intent and intent.instance_id == row.instance_id
      and (live[name] ~= row.instance_id or intent.phase ~= "stopping")
    if parked and identity and identity.state == "running" and identity.alias == row.alias then
      bus.parked_agents[row.alias] = { id = row.id, parent = row.parent, parent_id = row.parent_id,
        children = {}, roster = row, recovery = intent }
    elseif live[name] == row.instance_id and identity and identity.state == "running"
        and identity.alias == row.alias and not (bus.agents[row.alias] and bus.agents[row.alias].instance_id) then
      local agent = { kind = row.kind, model = row.model, parent = row.parent, parent_id = row.parent_id,
        children = {}, id = row.id, alias = row.alias, session_name = name,
        session_start_marker = config.new_ulid(), cwd = row.cwd, sandbox = row.sandbox,
        writable = list(row.writable), instance_id = row.instance_id, instance_binding = 1,
        remote_leader = type(row.remote_leader) == "table"
          and row.remote_leader.member_instance == row.instance_id and row.remote_leader or nil,
        telemetry = row.status_path and { status_path = row.status_path } or nil, adopted = true }
      if type(row.native) == "table" and type(row.native.path) == "string" and row.native.path ~= "" then
        -- Bound native mode is sticky: a missing session row id disables
        -- delivery for this incarnation; it never falls back to PTY. The
        -- recorded session is diagnostic only, because a reload may refresh
        -- the row id for the same opaque instance. A reload during a fresh
        -- launch keeps its bounded publication marker; a published binding has
        -- no marker and a missing manifest is dead.
        local current = live_id[name]
        agent.native = { mode = current and "native" or "disabled",
          reason = current and nil or "missing_row_id",
          kind = row.native.kind, path = row.native.path, nonce = row.native.nonce,
          row_id = current, instance = row.instance_id,
          session_token = row.native.session_token,
          generation = row.native.generation,
          awaiting_publication = row.native.awaiting_publication,
          awaiting_since = row.native.awaiting_since }
      end
      if row.alias == "butler" then
        -- main.lua finishes the root row (telemetry, token, marker) from here.
        local root = bus.agents.butler or {}
        for key, value in pairs(agent) do if key ~= "telemetry" then root[key] = value end end
        agent = root
      end
      local token = config.next_token(row.alias)
      agent.token = token
      bus.tokens[token] = { id = row.id, generation = agent.session_start_marker,
        instance_id = row.instance_id, instance_binding = 1 }
      bus.agents[row.alias] = agent
      adopted[#adopted + 1] = row.alias
    end
  end
  table.sort(adopted)
  return adopted
end

-- After main.lua has the root row: rebuild each leader's children. A member
-- whose leader did not come back goes to the root, as when a lead exits (#230).
function M.link_children(adopted)
  local root = bus.agents.butler
  local parked = bus.parked_agents or {}
  local function link(alias, agent)
    if not agent or alias == "butler" or not agent.parent then return end
    local parent = bus.agents[agent.parent] or parked[agent.parent]
    if not (parent and (agent.parent_id == nil or agent.parent_id == parent.id)) then
      agent.parent, agent.parent_id, parent = root and "butler" or nil, root and root.id or nil, root
      if agent.roster then
        agent.roster.parent, agent.roster.parent_id = agent.parent, agent.parent_id
      end
    end
    if parent then
      parent.children = parent.children or {}
      for _, child in ipairs(parent.children) do if child == alias then return end end
      parent.children[#parent.children + 1] = alias
    end
  end
  for _, alias in ipairs(adopted or {}) do link(alias, bus.agents[alias]) end
  for alias, agent in pairs(parked) do link(alias, agent) end
end

remuda._butler_roster = M
