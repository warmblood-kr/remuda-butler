math.tointeger = math.tointeger or function(value) return value % 1 == 0 and value or nil end
math.maxinteger = math.maxinteger or 9007199254740991

-- Native operator chat and the tunnel share one inbox but only explicitly
-- addressed reports and admitted instructions can leave through the tunnel.
local owner = {id="01ARZ3NDEKTSV4RRFFQ69G5FAV", kind="operator", host="local", session="operator"}
local butler = {id="butler-id", kind="member", host="local", session="butler", instance_id="instance"}
local other = {id="other-id", kind="member", host="local", session="other"}
local caller = "paired_inbox"
local rows = {}
local function mail(id, from, to, parent)
  local row = {seq=#rows + 1, message_id=id, body=id, is_read=0,
    envelope={id=id, from=from, to={to}, in_reply_to=parent, references=parent and {"task"} or {},
      created_at="2026-12-18T10:00:00Z"}}
  rows[#rows + 1], rows[id] = row, row
  return row.envelope
end
mail("task", owner, butler)
mail("report", butler, owner, "task")
mail("receipt", butler, owner).receipt_of = "task"
mail("worker-report", other, owner, "task")
mail("group", butler, owner, "task").mail_version = 3
rows.group.envelope.cc = {}
mail("private", owner, butler, "task")
mail("follow-up", owner, butler, "task")
mail("lookalike", owner, butler).subject = "ChatGPT task"
local admitted = {task=true, ["follow-up"]=true}
remuda = {
  json={encode=function() return "" end, decode=function(envelope) return envelope end, array=function(value) return value end},
  _butler_operator_mail_config={
    id=owner.id, simple=true, bus={identity_ids={}}, identity={is_ulid=function() return true end},
    principal={core_caller=function() return {kind=caller} end},
    mail={
      has_tunnel_receipt=function(id, message) assert(id == owner.id); return admitted[message] == true end,
      operator_message=function(id, message) assert(id == owner.id); return rows[message] end,
      operator_page=function(id, target, before, _, thread, backward)
        assert(id == owner.id and target == nil and (before == 100 or before == math.maxinteger)
          and thread == "task" and backward)
        local page = {}
        for i=#rows - 1, 1, -1 do page[#page + 1] = rows[i] end
        return page
      end,
      operator_read_thread=function() error("tunnel reads must leave unread state alone") end,
      tunnel_event_page=function(id, thread, cursor, limit, backward)
        assert(id == owner.id and thread == "task")
        if backward then
          assert(cursor == math.maxinteger and limit == 1)
          return {rows["follow-up"]}
        end
        local page = {}
        for i=cursor + 1, #rows - 1 do page[#page + 1] = rows[i] end
        return page
      end,
    },
  },
}
dofile("packages/butler/operator_mail.lua")
local tunnel = remuda._butler_tunnel_inbox
local history = {kind="history", thread_id="task", before_seq=100}
assert(not pcall(tunnel, history, "different-owner"))
caller = "outside"
assert(not pcall(tunnel, history, owner.id))
caller = "paired_inbox"
for _, id in ipairs({"lookalike", "follow-up"}) do
  assert(not pcall(tunnel, {kind="history", thread_id=id, before_seq=100}, owner.id))
end
local result = tunnel(history, owner.id)
assert(result.status == "accepted" and result.accepted_at and result.thread_id == "task")
assert(result.events == nil and result.newest_seq == nil and result.next_after_seq == nil)
assert(result.messages[2].seq == nil and result.messages[2].in_reply_to == nil)
assert(#result.messages == 3)
assert(result.messages[1].message_id == "task" and result.messages[1].kind == "instruction")
assert(result.messages[2].message_id == "report" and result.messages[2].kind == "report")
assert(result.messages[3].message_id == "follow-up" and result.messages[3].kind == "instruction")
local default = tunnel({kind="history", thread_id="task"}, owner.id)
assert(#default.messages == #result.messages and default.events == nil and default.newest_seq == nil)
local head = tunnel({kind="history", thread_id="task", after_seq=math.maxinteger}, owner.id)
assert(#head.events == 0 and head.newest_seq == rows["follow-up"].seq)
local stream = tunnel({kind="history", thread_id="task", after_seq=0}, owner.id)
assert(#stream.messages == 0 and stream.newest_seq == rows["follow-up"].seq)
assert(#stream.events == 4)
local delivered, reply, read, follow_up = unpack(stream.events)
assert(delivered.kind == "delivered" and delivered.message_id == "task" and delivered.seq == 1)
assert(reply.kind == "reply" and reply.message_id == "report" and reply.in_reply_to == "task")
assert(read.kind == "read" and read.message_id == "receipt" and read.receipt_of == "task")
assert(follow_up.kind == "delivered" and follow_up.message_id == "follow-up")
local resumed = tunnel({kind="history", thread_id="task", after_seq=read.seq}, owner.id)
assert(#resumed.events == 1 and resumed.events[1].message_id == follow_up.message_id)
assert(not pcall(tunnel, {kind="history", thread_id="task", after_seq=0, before_seq=100}, owner.id))
assert(not pcall(tunnel, {kind="history", thread_id="lookalike", after_seq=0}, owner.id))
local ok, err = pcall(remuda._butler_paired_inbox, {kind="send", request_id="butler_mcp_impersonation"}, owner.id)
assert(not ok and err:find("reserved Butler tunnel request ID", 1, true))
