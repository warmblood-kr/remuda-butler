-- Run from the repository root: luajit tests/butler_roster_native.lua
-- Native binding persistence and sticky adoption: the roster stores only the
-- private path and nonce, and adoption requires the exact live instance id.
-- A missing session row id disables delivery instead of falling back to PTY.
local function literal(value)
  local kind = type(value)
  if kind == "string" then return string.format("%q", value) end
  if kind == "number" or kind == "boolean" then return tostring(value) end
  if kind == "table" then
    local parts = {}
    for _, item in ipairs(value) do parts[#parts + 1] = literal(item) end
    local keys = {}
    for key in pairs(value) do if type(key) ~= "number" then keys[#keys + 1] = key end end
    table.sort(keys)
    for _, key in ipairs(keys) do
      parts[#parts + 1] = string.format("[%q]=%s", key, literal(value[key]))
    end
    return "{" .. table.concat(parts, ",") .. "}"
  end
  return "nil"
end
local codec = {
  encode = literal,
  decode = function(text) return assert(loadstring("return " .. text))() end,
}

local bus = { agents = {}, tokens = {}, identity_ids = {} }
local token_seq, saved = 0, nil
remuda = {
  _butler_roster_config = { data_home = "/data", bus = bus,
    new_ulid = function() return "01MARKER" end,
    next_token = function(alias) token_seq = token_seq + 1; return "token-" .. alias .. token_seq end },
  json = codec,
  mkdir = function() return true end,
  fs = { write_atomic = function(path, text, options)
    assert(path == "/data/remuda/butler/roster.json", "roster path")
    assert(options.private == true, "the roster is private")
    saved = text
    return true
  end },
}
dofile("packages/butler/roster.lua")
local M = assert(remuda._butler_roster)
local binding = "/data/remuda/butler/bindings/lead/" .. string.rep("ab", 16) .. "/manifest.json"
local rows

local function reset(native, overrides)
  bus.agents, bus.tokens, bus.identity_ids = {}, {}, {}
  bus.identity_ids["lead-id"] = { state = "running", alias = "lead" }
  bus.agents.lead = { id = "lead-id", alias = "lead", session_name = "lead", kind = "opencode",
    instance_id = "instance-1", instance_binding = 1, native = native }
  for key, value in pairs(overrides or {}) do bus.agents.lead[key] = value end
end
local function persist()
  saved = nil
  assert(M.save() == true, "the roster saves")
  if saved then
    local decoded = codec.decode(saved)
    assert(decoded.version == 1, "the versioned roster")
    rows = decoded.rows
  else
    rows = M.rows()
  end
end
local function adopt(session)
  bus.agents, bus.tokens = {}, {}
  bus.identity_ids["lead-id"] = { state = "running", alias = "lead" }
  token_seq = 0
  M.load = function() return rows end
  return M.adopt({ session })
end

-- 1. rows() persists only a complete path + nonce pair, never live identity.
reset({ mode = "native", path = binding, nonce = string.rep("ab", 16),
  row_id = "ses_abc", instance = "instance-1" })
persist()
assert(#rows == 1 and rows[1].native and rows[1].native.path == binding
  and rows[1].native.nonce == string.rep("ab", 16), "path and nonce persist")
assert(rows[1].native.mode == nil and rows[1].native.row_id == nil,
  "the live row id and mode are not persisted")

reset({ mode = "native", path = binding })
assert(#M.rows() == 1 and M.rows()[1].native == nil,
  "an incomplete native binding is not persisted")
reset({ mode = "native", nonce = string.rep("ab", 16) })
assert(M.rows()[1].native == nil, "a binding without a path is not persisted")

-- 2. Adoption keeps the bound identity and takes the exact live row id.
reset({ mode = "native", path = binding, nonce = string.rep("ab", 16) })
persist()
local adopted = adopt({ name = "lead", alive = true, instance_id = "instance-1", id = "ses_live" })
assert(#adopted == 1, "the matching instance is adopted")
local agent = bus.agents.lead
assert(agent.native.mode == "native" and agent.native.row_id == "ses_live"
  and agent.native.instance == "instance-1" and agent.native.path == binding
  and agent.native.nonce == string.rep("ab", 16), "native adoption is exact")
assert(bus.tokens[agent.token].instance_id == "instance-1", "the token keeps the instance")

-- 3. A missing session row id disables, keeps the binding and never uses PTY.
reset({ mode = "native", path = binding, nonce = string.rep("ab", 16) })
persist()
assert(#adopt({ name = "lead", alive = true, instance_id = "instance-1" }) == 1,
  "the instance is still adopted")
agent = bus.agents.lead
assert(agent.native.mode == "disabled" and agent.native.reason == "missing_row_id",
  "a missing row id disables delivery")
assert(agent.native.path == binding and agent.native.nonce == string.rep("ab", 16),
  "the binding survives for inspection")

-- 4. A reused name with another instance is never adopted as bound.
reset({ mode = "native", path = binding, nonce = string.rep("ab", 16) })
persist()
assert(#adopt({ name = "lead", alive = true, instance_id = "instance-2", id = "ses_new" }) == 0,
  "an instance mismatch is not adopted")

-- A display-only remote leader travels with this exact member on reload.
local remote = { member_instance = "instance-1", name = "peer-lead", instance_id = "peer-instance",
  node_fingerprint = "SHA256:" .. string.rep("A", 43) }
reset(nil, { remote_leader = remote })
persist()
assert(rows[1].remote_leader.node_fingerprint == remote.node_fingerprint, "remote node persists")
assert(#adopt({ name = "lead", alive = true, instance_id = "instance-1" }) == 1)
assert(bus.agents.lead.remote_leader.instance_id == "peer-instance", "leader survives exact adoption")
assert(#adopt({ name = "lead", alive = true, instance_id = "instance-2" }) == 0)
reset(nil, { remote_leader = remote, instance_id = "instance-2" })
assert(M.rows()[1].remote_leader == nil, "a replacement cannot carry the former member's proof")


-- An exact recovery reservation preserves the durable roster across reload
-- without certifying any live caller for the retired execution.
bus.agents, bus.tokens, bus.parked_agents = {}, {}, nil
bus.identity_ids = { ["lead-id"] = { state = "running", alias = "lead" } }
M.load = function()
  return {
    { alias = "lead", id = "lead-id", kind = "codex", model = "gpt-6.1-terra",
      session_name = "lead", instance_id = "instance-1", cwd = "/work",
      parent = "butler", parent_id = "root-id" },
    { alias = "old", id = "old-id", kind = "opencode",
      session_name = "old", instance_id = "previous-instance" },
  }
end
local restored = M.adopt({}, {
  lead = { name = "lead", id = "remuda-id", instance_id = "instance-1", phase = "stopped" },
  old = { name = "old", id = "other-remuda-id", instance_id = "different", phase = "stopped" },
})
assert(#restored == 0 and next(bus.tokens) == nil)
assert(not bus.agents.lead, "a stopped roster member must not become a live caller")
assert(bus.parked_agents.lead and bus.parked_agents.lead.id == "lead-id")
assert(not bus.parked_agents.old, "a recovery reservation for another execution proves nothing")
local parked = assert(M.rows()[1])
assert(parked.id == "lead-id" and parked.parent_id == "root-id"
  and parked.instance_id == "instance-1" and parked.cwd == "/work")

reset({ mode = "native", path = binding, nonce = string.rep("ab", 16) },
  { children = { "child" }, cwd = "/work" })
bus.parked_agents = {}
local intent = { lead = { name = "lead", id = "remuda-id", instance_id = "instance-1", phase = "stopping" } }
assert(not M.park("lead", "an-earlier-instance", intent))
assert(not M.park("lead", "instance-1", {}))
assert(M.park("lead", "instance-1", intent))
bus.agents.lead = nil
assert(bus.parked_agents.lead.children[1] == "child")
assert(M.rows()[1].id == "lead-id")

print("ok - native binding persists privately and adopts only the exact instance")
