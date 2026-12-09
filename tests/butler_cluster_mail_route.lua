local message_id = "01ARZ3NDEKTSV4RRFFQ69G5FAV"
local peer = "SHA256:AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA"
local sender = {id=message_id, alias="sender"}

local function exercise(answer, why, supports_pinning)
  local jobs, callbacks, sent = {}, {}, {}
  remuda = {
    _butler_cluster_mail_config = {mail={new_message_id=function() return message_id end}},
    json = {encode=function(value) return value end, decode=function(value) return value end},
    pending = function()
      return {resolve=function(self, status, stdout, stderr)
        self.status, self.stdout, self.stderr = status, stdout, stderr
      end}
    end,
    after = function(_, poll) callbacks[#callbacks + 1] = poll end,
    cluster = {
      _butler_mail_start = function(node, message)
        jobs[#jobs + 1] = {node=node, message=message}
        return #jobs, supports_pinning and peer or nil
      end,
      _butler_mail_poll = function(job)
        if jobs[job].message.resolve then return answer, why end
        return message_id
      end,
    },
    _butler_peer_outbox = {
      available = function() return true end,
      send = function(from, to, text)
        sent[#sent + 1] = {from=from, to=to, text=text}
        return message_id
      end,
    },
  }
  dofile("packages/butler/cluster_mail.lua")
  local result = remuda._butler_cluster_mail.send(sender, "local-alias", "recipient", "body")
  while #callbacks > 0 do table.remove(callbacks, 1)() end
  assert(jobs[1].node == "local-alias" and jobs[1].message.resolve == 1 and not jobs[1].message.text)
  return result, jobs, sent
end

local result, jobs, sent = exercise({status="resolved", id=message_id, session="recipient",
  instance_id="exact-instance", host="cluster:untrusted"}, nil, true)
assert(result.status == 0 and #jobs == 1 and #sent == 1)
assert(sent[1].to.host == "cluster:" .. peer and sent[1].to.instance_id == "exact-instance")
assert(sent[1].to.read_receipt and sent[1].text == "body")

result, jobs, sent = exercise(nil, "cluster request timed out", true)
assert(result.status == 1 and #jobs == 1 and #sent == 0)
assert(result.stderr:find("could not verify", 1, true))

result, jobs, sent = exercise(nil, "runtime error: invalid Butler cluster mail envelope\nstack", true)
assert(result.status == 0 and #jobs == 2 and #sent == 0)
assert(jobs[2].node == peer and jobs[2].message.text == "body")
assert(result.stdout:find("unthreaded cluster mail", 1, true))

result, jobs, sent = exercise({status="unknown-member"}, nil, true)
assert(result.status == 1 and #jobs == 1 and #sent == 0)

result, jobs, sent = exercise(nil, nil, false)
assert(result.status == 0 and #jobs == 2 and #sent == 0)
assert(jobs[2].node == "local-alias" and result.stdout:find("unthreaded cluster mail", 1, true))

print("cluster mail chooses one delivery after a read-only address lookup")
