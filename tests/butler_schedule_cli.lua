-- Unit tests for packages/butler/schedule_cli.lua. Run from the repository root:
--   luajit tests/butler_schedule_cli.lua
local count = 0
local function eq(name, got, want)
  count = count + 1
  if got ~= want then
    error(("case %d: %s\n want: %s\n  got: %s"):format(count, name, tostring(want), tostring(got)), 2)
  end
end
local function ok(name, value)
  count = count + 1
  if not value then error(("case %d: %s"):format(count, name), 2) end
end

local path = os.tmpname()
os.remove(path)
local traces, prompts, writes = {}, {}, 0
local live = { butler = true, ["dev-1"] = true }
local identities = { butler = "01HROOT", ["dev-1"] = "01HALICE" }
local matrix = {}
remuda = {
  json = dofile("tests/support/literal_json.lua"),
  butler = { matrix = matrix },
  fs = {
    lock = function() return true end,
    write_atomic = function(target, contents, options)
      assert(options.private == true, "schedules are written private")
      writes = writes + 1
      local file = assert(io.open(target, "wb"))
      file:write(contents)
      file:close()
      return true
    end,
  },
  fail = function(message, code) return { error = message, code = code } end,
  pending = function()
    return {
      prompt_line = function(_, spec)
        local lines = {}
        for line in ((spec.preface or "") .. "\n"):gmatch("([^\n]*)\n") do
          if #line > 256 then error("prompt_line preface line " .. (#lines + 1) .. " is too long") end
          lines[#lines + 1] = line
        end
        if #lines > 32 then error("prompt_line preface has too many lines") end
        prompts[#prompts + 1] = spec
      end,
      resolve = function(self, code, stdout, stderr)
        self.result = { code = code, stdout = stdout, stderr = stderr }
      end,
    }
  end,
  _butler_schedule_env = {
    path = path,
    resolve_id = function(alias) return identities[alias] end,
    trace = function(event, detail) traces[#traces + 1] = event .. " " .. tostring(detail) end,
    resolve = function(target)
      if not live[target] then error("unknown member: " .. target, 0) end
      return target
    end,
  },
}
dofile("packages/butler/schedule.lua")
dofile("packages/butler/matrix_cli.lua")
local cli = dofile("packages/butler/schedule_cli.lua")
local schedule = remuda.butler.schedule

local function file_text()
  local file = io.open(path, "rb")
  if not file then return nil end
  local text = file:read("*a")
  file:close()
  return text
end
local function stored() return schedule.load(path) end
-- Runs `add` and, when it reached the prompt, answers it.
local function add(args, answer, stdin, agent)
  prompts = {}
  local reply = cli.cli(args, agent, stdin)
  if #prompts == 0 then return reply end
  prompts[1].callback(answer)
  return reply.result, prompts[1]
end
local function words(...) return { "schedule", ... } end
local alice = { tag = "member", id = "01HALICE", alias = "dev-1" }
local reincarnated_alice = { tag = "member", id = "01HNEWID", alias = "dev-1" }

eq("an empty store lists nothing", cli.cli(words("list")), "no schedules")

-- A session creates only for itself, with command invocation serving as consent.
local member_added = cli.cli(words("add", "self-service", "7 * * * *", "hello"), alice)
ok("a member can add for itself", type(member_added) == "string" and member_added:find("added schedule self%-service"))
ok("the member add includes the standing-delivery warning", member_added:find("reserved sender `schedule`", 1, true))
eq("a member add does not ask for an impossible terminal prompt", #prompts, 0)
local owned = select(2, schedule.find(stored(), "self-service"))
eq("member schedule targets its own alias", owned.target, "dev-1")
eq("member schedule stores durable owner identity", owned.created_by, alice.id)
eq("member schedule pins delivery to its durable target ID", owned.recipient_id, alice.id)
ok("a member cannot target another session", type(cli.cli(words("add", "other-target", "7 * * * *", "hello", "--to", "butler"), alice)) == "table")
eq("cross-target refusal writes nothing", select(1, schedule.find(stored(), "other-target")), nil)

-- add: validated first, then confirmed, then written.
local result, prompt = add(words("add", "north-star", "7 * * * *", "North Star check"), "yes")
eq("yes completes the add", result.code, 0)
ok("it reports the name", result.stdout:find("added schedule north%-star"))
ok("the prompt names the schedule", prompt.label:find("north%-star"))
ok("the prompt warns about standing delivery", prompt.preface:find("reserved sender `schedule`", 1, true))
eq("the warning wording is preserved", prompt.preface:gsub("\n", " "),
  "From now on this text arrives as mail from the reserved sender `schedule` at every due time, until the schedule is removed, also after restarts. The receiving agent reads it like any mail and may act on it.")
local entry = select(2, schedule.find(stored(), "north-star"))
eq("stored name", entry.name, "north-star")
eq("stored spec", entry.spec, "7 * * * *")
eq("target defaults to butler", entry.target, "butler")
eq("stored text", entry.text, "North Star check")
eq("created by the operator", entry.created_by, "operator")
eq("operator schedule pins the selected identity", entry.recipient_id, "01HROOT")
eq("enabled", entry.enabled, true)
ok("created_at is set", entry.created_at:find("^%d%d%d%d%-%d%d%-%d%dT"))
ok("a new schedule starts at the current minute, not at an old slot",
  math.abs(entry.last_fired - os.time() / 60) <= 1)
ok("the add is traced", traces[#traces]:find("^schedule_added north%-star 7 %* %* %* %* %-> butler"))

-- An operator confirmation still applies to the identity shown before the prompt.
do
  prompts = {}
  local reply = cli.cli(words("add", "reused-target", "7 * * * *", "hello", "--to", "dev-1"))
  identities["dev-1"] = "01HNEWID"
  prompts[1].callback("yes")
  eq("an alias reused during confirmation is refused", reply.result.code, 1)
  eq("the replacement gets no schedule", schedule.find(stored(), "reused-target"), nil)
  identities["dev-1"] = alice.id
end

-- --once stores a one-shot entry and says it delivers only once.
local once_added, once_prompt = add(words("add", "once-job", "7 * * * *", "one shot", "--once"), "yes")
eq("--once add completes", once_added.code, 0)
ok("the one-shot warning says it arrives once", once_prompt.preface:find("arrives once", 1, true))
local once_entry = select(2, schedule.find(stored(), "once-job"))
eq("--once is stored", once_entry.once, true)
eq("a one-shot starts enabled", once_entry.enabled, true)
eq("a one-shot is not delivered yet", once_entry.once_fired, nil)
ok("the one-shot add is traced", traces[#traces]:find("^schedule_added once%-job 7 %* %* %* %* once %-> butler"))

local before = file_text()
local nothing = add(words("add", "other", "7 * * * *", "text"), "no")
eq("anything but yes cancels", nothing.code, 1)
local typed = add(words("add", "other", "7 * * * *", "text"), "y")
eq("y is not yes", typed.code, 1)
eq("a cancelled add leaves the file alone", file_text(), before)

local with_target = add(words("add", "guard", "*/30 * * * *", "liveness", "--to", "dev-1"), "yes")
eq("--to sets the target", with_target.code, 0)
eq("target stored", select(2, schedule.find(stored(), "guard")).target, "dev-1")
local piped = add(words("add", "piped", "0 9 * * *", "-"), "yes", "line one\nline two\n\n")
eq("stdin text is accepted", piped.code, 0)
eq("trailing newlines of stdin are dropped", select(2, schedule.find(stored(), "piped")).text, "line one\nline two")

-- add: bad input never reaches the prompt and never writes.
local function rejected(label, args, stdin)
  prompts = {}
  local writes_before = writes
  local got = cli.cli(args, nil, stdin)
  ok(label .. " is rejected", type(got) == "table" and got.code == 1)
  eq(label .. " asks nothing", #prompts, 0)
  eq(label .. " writes nothing", writes, writes_before)
  return got.error
end
rejected("a step of 4", words("add", "n1", "*/4 * * * *", "t"))
rejected("a day field", words("add", "n1", "7 * 1 * *", "t"))
rejected("an upper-case name", words("add", "North", "7 * * * *", "t"))
rejected("a duplicate name", words("add", "north-star", "9 * * * *", "t"))
rejected("a text with a tab", words("add", "n1", "7 * * * *", "a\tb"))
rejected("a text with an escape", words("add", "n1", "7 * * * *", "a\27[2Jb"))
rejected("an empty text", words("add", "n1", "7 * * * *", ""))
rejected("a too long text", words("add", "n1", "7 * * * *", ("x"):rep(2049)))
rejected("a too long stdin text", words("add", "n1", "7 * * * *", "-"), ("x"):rep(2049))
rejected("a missing stdin", words("add", "n1", "7 * * * *", "-"))
rejected("a missing text", words("add", "n1", "7 * * * *"))
rejected("an extra argument", words("add", "n1", "7 * * * *", "t", "more"))
rejected("a dangling --to", words("add", "n1", "7 * * * *", "t", "--to"))
rejected("a one-shot with an explicit false", words("add", "n1", "7 * * * *", "t", "--once=false"))
rejected("a repeated --once", words("add", "n1", "7 * * * *", "t", "--once", "--once"))
ok("an unknown target is named", rejected("an unknown target", words("add", "n1", "7 * * * *", "t", "--to", "ghost")):find("ghost"))
rejected("a target given as an id", words("add", "n1", "7 * * * *", "t", "--to", "01HABCDEFGHJKMNPQRSTVWXYZ0"))
local usage = rejected("a bare add", words("add"))
ok("usage is shown", usage:find("Usage: remuda butler schedule add", 1, true))
ok("a bare schedule shows usage", cli.cli(words()).error:find("Usage:", 1, true))
ok("an unknown verb shows usage", cli.cli(words("rename")).error:find("Usage:", 1, true))

-- The 50-schedule cap.
for i = 1, 50 - #stored() do
  eq("fill " .. i, add(words("add", "fill-" .. i, "7 * * * *", "t"), "yes").code, 0)
end
eq("the store holds 50", #stored(), 50)
ok("the 51st is refused", rejected("a 51st schedule", words("add", "one-more", "7 * * * *", "t")):find("50"))

-- list: open to everyone, one line per schedule, text cut at 80 bytes and made terminal safe.
local listing = cli.cli(words("list"), "01HABC")
ok("an agent may list", type(listing) == "string")
local first = listing:match("^[^\n]*")
ok("a line carries name, spec, target, state and last_fired",
  first:find("^self%-service  7 %* %* %* %*  %-> dev%-1  on  last %d%d%d%d%-%d%d%-%d%d %d%d:%d%d  hello$"))
ok("a pending one-shot is marked in list", listing:find("once-pending", 1, true) ~= nil)
eq("one line per schedule", select(2, listing:gsub("\n", "\n")) + 1, 50)
local long = schedule.load(path)
long[1].text = ("a"):rep(200)
long[2].text = "x\nred"
long[3].text = ("é"):rep(60)
long[3].enabled = false
long[3].last_fired = 0
schedule.save(path, long)
local lines = {}
for line in cli.cli(words("list")):gmatch("[^\n]+") do lines[#lines + 1] = line end
eq("an 80-byte text ends with ...", lines[1]:match("a+%.%.%.$"), ("a"):rep(77) .. "...")
ok("a newline in the text becomes a space", lines[2]:find("x red$"))
local hostile = { name = "n\27[2J", spec = "7 * * * *", target = "b\r", enabled = true, last_fired = 0,
  text = "x\27[31m\nred\194\133" }
local described = cli.describe(hostile)
ok("control characters never reach the terminal", not described:find("%c") and not described:find("\194\133"))
eq("a multi-byte text is cut on a character boundary", lines[3]:match("last never  (.*)$"), ("é"):rep(38) .. "...")
ok("disabled reads as off", lines[3]:find("  off  ", 1, true))

-- rm: operator-only, no prompt.
local gone_before = #stored()
local rm_refused = cli.cli(words("rm", "north-star"), alice)
ok("a member cannot remove another owner's schedule", type(rm_refused) == "table" and rm_refused.error:find("no schedule named"))
eq("a refused rm removes nothing", #stored(), gone_before)
local reused_alias_refused = cli.cli(words("rm", "self-service"), reincarnated_alice)
ok("a new identity reusing the owner's alias cannot remove the old schedule",
  type(reused_alias_refused) == "table" and reused_alias_refused.error:find("no schedule named"))
eq("alias reuse leaves the old schedule in place", select(2, schedule.find(stored(), "self-service")).created_by, alice.id)
eq("the owner can remove its schedule", cli.cli(words("rm", "self-service"), alice), "removed schedule self-service")
eq("owner removal takes its record out", select(1, schedule.find(stored(), "self-service")), nil)
prompts = {}
eq("rm reports", cli.cli(words("rm", "north-star")), "removed schedule north-star")
eq("rm asks nothing", #prompts, 0)
eq("rm removes the schedule", select(1, schedule.find(stored(), "north-star")), nil)
ok("the rm is traced", traces[#traces] == "schedule_removed north-star")
ok("rm of an absent schedule fails", cli.cli(words("rm", "north-star")).error:find("no schedule named north%-star"))
ok("rm needs a name", cli.cli(words("rm")).error:find("Usage:", 1, true))

-- Existing operator-owned rows retain operator access and remain private from members.
do
  local entries = stored()
  local legacy = { name = "legacy-operator", spec = "12 * * * *", target = "dev-1", text = "legacy",
    created_by = "operator", created_at = "2020-01-01T00:00:00Z", last_fired = 0, enabled = true }
  ok("legacy schedule fixture is valid", schedule.add(entries, legacy))
  ok("legacy schedule fixture is written", schedule.save(path, entries))
  local refused = cli.cli(words("rm", "legacy-operator"), alice)
  ok("member cannot remove a pre-existing operator schedule", type(refused) == "table" and refused.error:find("no schedule named"))
  eq("member refusal preserves the legacy operator schedule",
    select(2, schedule.find(stored(), "legacy-operator")).created_by, "operator")
  eq("operator can remove a pre-existing operator schedule",
    cli.cli(words("rm", "legacy-operator")), "removed schedule legacy-operator")
end

-- A file that cannot be read is never overwritten by add or rm.
local garbage = "{{{ corrupt"
local f = assert(io.open(path, "wb")); f:write(garbage); f:close()
local wrote = writes
ok("add refuses an unusable file", add(words("add", "n1", "7 * * * *", "t"), "yes").error:find("unusable"))
ok("the refusal names the file and how to recover",
  add(words("add", "n1", "7 * * * *", "t"), "yes").error:find(path .. " is unusable", 1, true)
  and add(words("add", "n1", "7 * * * *", "t"), "yes").error:find("Delete the file", 1, true))
ok("rm refuses an unusable file", cli.cli(words("rm", "n1")).error:find("unusable"))
ok("list says the file is unusable", cli.cli(words("list")).error:find("unusable"))
eq("the unusable file is untouched", file_text(), garbage)
eq("nothing was written", writes, wrote)

-- Without terminal prompts, add changes nothing.
os.remove(path)
local saved_pending = remuda.pending
remuda.pending = nil
ok("no prompt support, no add", cli.cli(words("add", "n1", "7 * * * *", "t")).error:find("terminal prompts"))
remuda.pending = saved_pending
matrix.prompt_preface_supported = function() return false end
ok("no preface support, no add", cli.cli(words("add", "n1", "7 * * * *", "t")).error:find("terminal prompts"))
eq("still nothing stored", file_text(), nil)

-- Planted file contents reach neither the terminal nor the trace unescaped.
do
  local function clean(text)
    return not text:find("%c") and not text:find("\194[\128-\159]") and not text:find("\226\128[\139-\143\168-\174]")
      and not text:find("\226\129[\160-\164\166-\169]") and not text:find("\243\160[\128-\129]")
  end
  local nasty = "\27[31mRED\27]0;pwn\7\n\226\128\174\194\133z\226\128\139\243\160\128\129"
  local function message(reply) return type(reply) == "table" and reply.error or reply end
  traces = {}
  local f = assert(io.open(path, "wb"))
  f:write(remuda.json.encode({ version = nasty, schedules = remuda.json.array({}) }))
  f:close()
  ok("list shows a planted version clean", clean(message(cli.cli(words("list")))))
  ok("add shows it clean", clean(message(add(words("add", "n1", "7 * * * *", "t"), "yes"))))
  ok("rm shows it clean", clean(message(cli.cli(words("rm", "n1")))))
  ok("the trace holds it clean", #traces == 3 and clean(table.concat(traces, "")))
  local hostile_entry = { name = "ok-name", spec = "7 * * * *", target = "butler", text = nasty, created_by = nasty,
    created_at = nasty, last_fired = 0, enabled = true }
  eq("describe shows every field clean", clean(cli.describe(hostile_entry)), true)
  os.remove(path)
end

-- One unprintable date never aborts the listing.
do
  local entries = { { name = "bad", spec = "7 * * * *", target = "butler", text = "t", created_by = "operator",
    last_fired = 1e300, enabled = true }, { name = "good", spec = "7 * * * *", target = "butler", text = "t",
    created_by = "operator", last_fired = 0, enabled = true } }
  ok("describe prints ? for a date os.date cannot format", cli.describe(entries[1]):find("last %?  t$"))
  local real_date = os.date
  os.date = function() error("number has no integer representation") end
  local line = cli.describe({ name = "x", spec = "7 * * * *", target = "b", text = "t", last_fired = 5, enabled = true })
  os.date = real_date
  ok("a throwing os.date prints ?", line:find("last %?  t$"))
  eq("a never-fired entry still says never", cli.describe(entries[2]):find("last never", 1, true) ~= nil, true)
end

-- A file that cannot be opened is refused like a corrupt one, never replaced.
do
  local real_open = io.open
  io.open = function(target, mode)
    if target == path then return nil, path .. ": Permission denied", 13 end
    return real_open(target, mode)
  end
  local before = writes
  local added = add(words("add", "n1", "7 * * * *", "t"), "yes")
  local removed = cli.cli(words("rm", "n1"))
  io.open = real_open
  ok("add refuses an unreadable file", added.error:find("unusable") and added.error:find("Delete the file", 1, true))
  ok("rm refuses an unreadable file", removed.error:find("unusable"))
  eq("nothing was written", writes, before)
end

-- The workspace hook shows the same store and accepts a repeated submit
-- acknowledgement without modifying the stored occurrence or retrying delivery.
do
  local old_path = remuda._butler_schedule_env.path
  local workspace_path = os.tmpname()
  os.remove(workspace_path)
  remuda._butler_schedule_env.path = workspace_path
  local workspace = assert(remuda._butler_workspace_schedule)
  eq("workspace starts empty", #workspace({kind = "list"}).entries, 0)
  local input = {kind = "create", creation_id = string.rep("a", 32), name = "workspace-check",
    target = "dev-1", spec = "7 * * * *", text = "Check the queue", once = true}
  local result = workspace(input)
  eq("workspace reports the node limit", result.limit, schedule.MAX_SCHEDULES)
  eq("workspace lists the target", result.entries[1].target, "dev-1")
  eq("new one-shot is pending", result.entries[1].completed, false)
  ok("workspace entry is visible from CLI", cli.cli(words("list")):find("workspace-check", 1, true))
  local saved = writes
  eq("replaying the same creation lists one entry", #workspace(input).entries, 1)
  eq("retry does not rewrite the schedule", writes, saved)
  local env = remuda._butler_schedule_env
  local live_list = schedule.load(workspace_path)
  local delivered = 0
  local tick = setmetatable({
    send = function() delivered = delivered + 1; return "sent", "test-mail" end,
  }, { __index = env })
  assert(schedule.fire(tick, live_list, live_list[1], math.floor(os.time() / 60) + 1))
  eq("the fired schedule is gone from the workspace", #workspace({kind = "list"}).entries, 0)
  eq("the fired schedule is gone from CLI", cli.cli(words("list")), "no schedules")
  local _, problem, _, completed = schedule.load(workspace_path)
  eq("completion receipts round trip through the store", problem, nil)
  eq("the receipt keeps the original request", completed[1].text, input.text)
  saved = writes
  eq("retry after delivery does not recreate it", #workspace(input).entries, 0)
  eq("retry after delivery does not try another send", delivered, 1)
  eq("retry after delivery also avoids a write", writes, saved)
  local new_input = {kind = "create", creation_id = string.rep("b", 32), name = input.name,
    target = input.target, spec = input.spec, text = "New schedule", once = true}
  eq("a new request can reuse the completed name", #workspace(new_input).entries, 1)
  saved = writes
  eq("the old retry leaves the reused name attached to the new request", workspace(input).entries[1].preview, "New schedule")
  input.text = "Different message"
  ok("changed payload does not match successful replay", not pcall(workspace, input))
  input.name, input.target = "wrong-recipient", "not-live"
  ok("workspace cannot create for a missing target", not pcall(workspace, input))
  eq("rejected requests do not write", writes, saved)
  os.remove(workspace_path)
  remuda._butler_schedule_env.path = old_path
end

print(("butler_schedule_cli: %d cases passed"):format(count))
