-- Run trusted topic templates in Lua, suspending only around their subprocesses.
-- The event and pending reply both belong to this activation.
local M = { exit_event = "butler/topic-command-exit" }
local MAX_JOBS, TIMEOUT = 8, 25
local jobs = {}
local active = 0

local function stop_process(id)
  if id then
    if type(remuda._process_killpg) == "function" then pcall(remuda._process_killpg, id) end
    pcall(remuda.kill, id)
  end
end

local function take_job(job)
  local id = job.id
  if id then jobs[id] = nil end
  job.id = nil
  return id
end

local function close(job)
  if not job.open then return nil end
  job.open = false
  active = active - 1
  if job.timer then job.timer:cancel() end
  return take_job(job)
end

local function interrupted(job, reason, answer)
  if not job.open then return end
  stop_process(close(job))
  if answer then
    job.reply:resolve(1, "", "Topic setup command was dispatched; outcome unknown (" .. reason .. "). Check the topic directory before retrying.\n")
  end
end

local function settle(job, ok, result)
  close(job)
  if ok then
    job.reply:resolve(0, result .. "\n", "")
  else
    job.reply:resolve(1, "", tostring(result) .. "\n")
  end
end

local function spawn_command(job, argv)
  local ok, id = pcall(remuda.process, { argv = argv, cwd = job.root, on_exit = M.exit_event })
  if not ok then
    settle(job, false, id)
    return
  end
  job.id = id
  jobs[id] = job
end

function M.completed(exit_code, id)
  local job = jobs[id]
  if not job then return end
  if remuda.clock() >= job.deadline then
    interrupted(job, "deadline reached", true)
    return
  end
  take_job(job)
  if exit_code ~= 0 then
    settle(job, false, "Topic setup command exited with status " .. tostring(exit_code))
    return
  end
  local ok, result = coroutine.resume(job.thread)
  if not ok or coroutine.status(job.thread) == "dead" then
    settle(job, ok, result)
  else
    spawn_command(job, result)
  end
end

function M.stop()
  while next(jobs) do
    local _, job = next(jobs)
    interrupted(job, "Butler reloaded", true)
  end
end

function M.check_capacity()
  if active >= MAX_JOBS then error("Topic setup is busy; no new template was dispatched", 0) end
end

function M.run(setup, topic, finish)
  local thread = coroutine.create(function()
    setup(topic)
    return finish()
  end)
  local ok, first = coroutine.resume(thread)
  if not ok then error(first, 0) end
  if coroutine.status(thread) == "dead" then return first end

  local job = { root = topic.root, thread = thread, open = true,
    deadline = remuda.clock() + TIMEOUT * 1000 }
  job.reply = remuda.pending({ timeout = TIMEOUT + 2, on_cancel = function()
    interrupted(job, "caller stopped waiting", false)
  end })
  active = active + 1
  job.timer = remuda.after(TIMEOUT, function() interrupted(job, "deadline reached", true) end)
  spawn_command(job, first)
  return job.reply
end

function M.command(argv)
  if not (remuda.process and remuda.process.exit_event_has_id and remuda.pending and remuda.after) then
    error("Topic template commands need a Remuda core with asynchronous process exits. Next: remuda upgrade", 0)
  end
  return coroutine.yield(argv)
end

remuda._butler_topic_setup = M
