-- The owning node decides membership. Delivery addresses are exact, pinned
-- principals in the cluster wire representation.
local M = {}

local function key(address)
  return table.concat({address.node, address.kind, address.session, address.instance_id or ""}, "\0")
end

local function matches(left, right)
  return key(left) == key(right) and
    (left.id == nil or right.id == nil or left.id == right.id)
end

local function find(head, actor)
  if actor.id == nil then return end
  for index, member in ipairs(head.members) do
    if matches(member.address, actor) then return index, member end
  end
end

local function copy_members(head)
  local members = {}
  for i, member in ipairs(head.members) do members[i] = member end
  return members
end

function M.new(author, original_to)
  local head = {owner=author, members={{address=author}}}
  for _, recipient in ipairs(original_to) do
    local present = false
    for _, member in ipairs(head.members) do
      if matches(member.address, recipient) then present = true; break end
    end
    if not present then head.members[#head.members + 1] = {address=recipient} end
  end
  return head
end

function M.owner(head, actor)
  return head.owner.id == actor.id and matches(head.owner, actor)
end

function M.active(head, accepted)
  local addresses = {}
  for _, member in ipairs(head.members) do
    if not member.pending or accepted(member.pending, member.address) then
      addresses[#addresses + 1] = member.address
    end
  end
  return addresses
end

function M.may_reply(head, actor, accepted)
  local _, member = find(head, actor)
  return member ~= nil and (not member.pending or accepted(member.pending, member.address, actor.id))
end

function M.plan(head, actor, selection, message_id, local_node, accepted, allow_admission, include_current)
  if not M.may_reply(head, actor, accepted) then
    error("the sender is not a current thread participant", 0)
  end
  local recipients, seen = {}, {}
  local next_head
  local function include(address, role)
    if matches(address, actor) then return end
    local pin = key(address)
    if seen[pin] then error("duplicate thread recipient", 0) end
    seen[pin] = true
    recipients[#recipients + 1] = {address=address, role=role}
  end
  if selection == nil then
    for _, address in ipairs(M.active(head, accepted)) do include(address, "to") end
  else
    for _, recipient in ipairs(selection) do
      local address, role = recipient.address, recipient.role
      local known
      for _, member in ipairs(head.members) do
        if matches(member.address, address) then known = member; break end
      end
      if role ~= "to" and role ~= "cc" then error("invalid thread recipient role", 0) end
      if not known and (not allow_admission or not M.owner(head, actor)) then
        error("only the thread owner can add a recipient outside the current participants", 0)
      end
      if role == "to" and not known and not matches(address, actor) then
        if not next_head then next_head = {owner=head.owner, members=copy_members(head)} end
        if #next_head.members >= 64 then error("thread already has 64 participants", 0) end
        local pending = address.node ~= local_node and message_id or nil
        next_head.members[#next_head.members + 1] = {address=address, pending=pending}
      elseif role == "to" and known and known.pending and
          not accepted(known.pending, known.address) then
        error("this session's thread invitation is pending", 0)
      end
      include(known and known.address or address, role)
    end
  end
  -- The popup may have opened from an older envelope. Broaden delivery
  -- only if this operation actually admits someone at the authority.
  if include_current and next_head then
    for _, address in ipairs(M.active(head, accepted)) do
      if not seen[key(address)] then include(address, "to") end
    end
  end
  if #recipients > 64 then error("select at most 64 thread recipients", 0) end
  if #recipients == 0 then error("no other thread recipients are available", 0) end
  return recipients, next_head
end

function M.remove(head, actor, address)
  if not M.owner(head, actor) then error("only the thread owner can remove a participant", 0) end
  if matches(head.owner, address) then error("the thread owner cannot be removed", 0) end
  local members, removed = {}, false
  for _, member in ipairs(head.members) do
    if matches(member.address, address) then removed = true
    else members[#members + 1] = member end
  end
  if not removed then return end
  return {owner=head.owner, members=members}
end

if remuda then remuda._butler_thread_membership = M end
return M
