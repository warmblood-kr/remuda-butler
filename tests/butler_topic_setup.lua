local spawned, killed, pending, timers = {}, {}, {}, {}
local time = 0
remuda = {
  clock = function() return time end,
  kill = function(id) killed[#killed + 1] = id end,
  after = function(delay, callback)
    local timer = { delay = delay, callback = callback }
    function timer:cancel() self.cancelled = true end
    timers[#timers + 1] = timer
    return timer
  end,
  pending = function(options)
    local handle = { options = options }
    function handle:resolve(code, stdout, stderr)
      assert(self.code == nil, "double settlement")
      self.code, self.stdout, self.stderr = code, stdout, stderr
    end
    pending[#pending + 1] = handle
    return handle
  end,
}
remuda.process = setmetatable({ exit_event_has_id = true }, {
  __call = function(_, spec)
    spawned[#spawned + 1] = spec
    return #spawned
  end,
})
dofile("packages/butler/topic_setup.lua")
local first = remuda._butler_topic_setup
local topic = { root = "/fixture", run = first.command }
local starts = 0
local function finish()
  starts = starts + 1
  return "started"
end
assert(first.run(function() end, topic, finish) == "started")
assert(#spawned == 0 and starts == 1)

local reply = first.run(function(t)
  t.run({ "/fixture/prepare" })
  t.run({ "/fixture/setup" })
end, topic, finish)
assert(#spawned == 1 and spawned[1].cwd == topic.root and reply.code == nil and starts == 1)
first.completed(0, 1)
assert(#spawned == 2 and reply.code == nil and starts == 1)
first.completed(0, 2)
first.completed(0, 2)
assert(starts == 2 and reply.code == 0 and reply.stdout == "started\n")
assert(timers[1].cancelled)

local failed = first.run(function(t) t.run({ "/fixture/fail" }) end, topic, finish)
first.completed(7, 3)
assert(failed.code == 1 and failed.stderr:find("status 7") and starts == 2)

local late = first.run(function(t) t.run({ "/fixture/late" }) end, topic, finish)
time = 25000
first.completed(0, 4)
assert(late.code == 1 and late.stderr:find("outcome unknown") and starts == 2)
assert(killed[#killed] == 4)
timers[3].callback()

local retired = first.run(function(t) t.run({ "/fixture/retire" }) end, topic, finish)
first.stop()
assert(retired.code == 1 and retired.stderr:find("Butler reloaded") and killed[#killed] == 5)

dofile("packages/butler/topic_setup.lua")
local replacement = remuda._butler_topic_setup
local resumed = replacement.run(function(t) t.run({ "/fixture/after-reload" }) end, topic, finish)
replacement.completed(0, 5)
first.completed(0, 5)
assert(resumed.code == nil and starts == 2)
replacement.completed(0, 6)
assert(resumed.code == 0 and starts == 3)

local cancelled = replacement.run(function(t) t.run({ "/fixture/cancel" }) end, topic, finish)
cancelled.options.on_cancel()
replacement.completed(0, 7)
assert(cancelled.code == nil and starts == 3 and killed[#killed] == 7)
