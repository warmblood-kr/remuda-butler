local model = dofile("packages/butler/thread_membership.lua")

local function actor(node, session)
  return {node=node, kind="session", session=session, instance_id=session .. "-instance", id=session .. "-id"}
end

local owner, member = actor("A", "owner"), actor("B", "member")
local newcomer, cc = actor("C", "newcomer"), actor("D", "cc")
local head = model.new(owner, {member})
local accepted = {}
local function settled(id, address, exact_id)
  return accepted[id] == address.id and (exact_id == nil or exact_id == address.id)
end
local function choose(address, role) return {address=address, role=role} end

local mail, updated = model.plan(head, owner, {choose(newcomer, "to"), choose(cc, "cc")}, "first", "A", settled, true)
assert(#mail == 2 and mail[2].role == "cc")
assert(#head.members == 2 and #updated.members == 3)
assert(#model.active(updated, settled) == 2 and not model.may_reply(updated, newcomer, settled))

accepted.first = newcomer.id
assert(#model.active(updated, settled) == 3 and model.may_reply(updated, newcomer, settled))
assert(not model.may_reply(updated, cc, settled))

local broad = model.plan(updated, newcomer, nil, "reply", "A", settled)
assert(#broad == 2 and broad[1].address == owner and broad[2].address == member)

local one, unchanged = model.plan(updated, owner, {choose(member, "to")}, "private", "A", settled)
assert(#one == 1 and unchanged == nil and #model.active(updated, settled) == 3)

local removed = model.remove(updated, owner, newcomer)
assert(not model.may_reply(removed, newcomer, settled))
assert(#model.plan(removed, owner, nil, "after", "A", settled) == 1)
assert(model.remove(removed, owner, newcomer) == nil)
assert(not pcall(model.remove, updated, member, newcomer))
assert(not pcall(model.plan, removed, owner, {choose(newcomer, "to")}, "direct", "A", settled))

local replacement = actor("C", "newcomer")
replacement.instance_id = "newer"
assert(not model.may_reply(updated, replacement, settled))
assert(not pcall(model.plan, updated, member, {choose(cc, "to")}, "unauthorized", "A", settled))
assert(not pcall(model.plan, updated, owner, {choose(member, "to"), choose(member, "cc")}, "duplicate", "A", settled))
