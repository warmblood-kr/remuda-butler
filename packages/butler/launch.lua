-- Member launch and topic creation. main.lua passes its locals in (the
-- mail.lua pattern); the chooser helpers come from agents_launch.lua.
local config = assert(remuda._butler_launch_config)
local bus = assert(config.bus)
local system = assert(remuda._butler_system)
local topic_setup = assert(remuda._butler_topic_setup)
local sandbox_lib = assert(remuda._butler_sandbox)
local launch_failure_lines = assert(remuda.butler.launch_failure_lines)
local topic_config = config.topic_config
local data_home = config.data_home
local load_topic_config = config.load_topic_config
local valid_child_name = config.valid_child_name
local create_fresh_directory = config.create_fresh_directory
local directory_is_under = config.directory_is_under
local identity_record = config.identity_record
local register_identity = config.register_identity
local resolve = config.resolve
local mail_address = config.mail_address
local next_token = config.next_token
local mailbox = config.mailbox
local queue_message = config.queue_message
local queue_task = config.queue_task
local notify_delivery = config.notify_delivery
local migrate_legacy_mail = config.migrate_legacy_mail
-- main.lua assigns startup_action_safe with the notice policy; read it late.
local startup_action_safe = config.startup_action_safe
local chooser = assert(remuda._butler_chooser)
local PROMPT_DELIVERY = chooser.PROMPT_DELIVERY
local trust_modal_state = chooser.trust_modal_state
local trust_plan = chooser.trust_plan
local trust_path_matches = chooser.trust_path_matches
local choose = chooser.choose
local configured_agent_order = chooser.configured_agent_order
local setup_telemetry = chooser.setup_telemetry
local team_member_guidance = chooser.team_member_guidance
local team_member_prompt = chooser.team_member_prompt
local write_agent_guidance = chooser.write_agent_guidance
local member_guidance_blocks = chooser.member_guidance_blocks
local guidance_text = chooser.guidance_text
local write_guidance_layers = chooser.write_guidance_layers
local option_number = chooser.option_number
local codex_update_version = chooser.codex_update_version
local skip_option_number = chooser.skip_option_number
local startup_modal_timeout_seconds = chooser.startup_modal_timeout_seconds
local startup_modal = chooser.startup_modal
local codex_update_complete = chooser.codex_update_complete
local capture_update_evidence = chooser.capture_update_evidence

-- Defaults belong to a candidate, not to the first kind in a fallback chain.
local function candidate_model(kind, requested)
  if requested and requested ~= "" then return requested end
  local config = remuda._butler_compaction_config or {}
  if kind == "claude" then
    return remuda._butler_claude_default_model
      or os.getenv("REMUDA_BUTLER_CLAUDE_DEFAULT_MODEL") or config.claude_default_model or "opus"
  end
  if kind == "codex" then
    return remuda._butler_codex_default_model
      or os.getenv("REMUDA_BUTLER_CODEX_DEFAULT_MODEL") or config.codex_default_model
  end
end

local function incompatible_model(kind, model)
  if type(model) ~= "string" then return false end
  local lower = model:lower()
  if kind == "codex" then
    return lower == "opus" or lower == "sonnet" or lower == "haiku"
      or lower:match("^claude%-") ~= nil
  end
  if kind == "claude" then
    return lower:match("^gpt%-") ~= nil or lower:match("^o%d[%w%-]*$") ~= nil
  end
  return false
end

-- The facts trust_eligible needs about this machine, read from this Butler's own process.
local function trust_env()
  load_topic_config()
  local roots = {}
  for _, tail in ipairs({ "", "/remuda", "/remuda/butler", "/remuda/butler/sessions", "/remuda/butler/mail" }) do
    if data_home then roots[#roots + 1] = data_home .. tail end
  end
  local homed, home = pcall(system.home)
  return {
    realpath = config.realpath, home = homed and home or nil, project_home = topic_config.project_home,
    protected = roots,
    read_file = function(path)
      local f = io.open(path, "rb")
      if not f then return nil end
      local text = f:read(4096)
      f:close()
      return text
    end,
    is_dir = function(path)
      local f = io.open(path .. "/.", "r")
      if f then f:close() end
      return f ~= nil
    end,
  }
end

local FIRST_TASK_TYPE_LIMIT = 8192
local function launch_agent(kind, requested_name, cwd, model, parent, task, relaunch_identity, fresh_trusted_cwd, profile, relaunch_context, on_registered)
  local candidates = kind and { kind } or configured_agent_order()
  local compatible = {}
  for _, candidate in ipairs(candidates) do
    if not incompatible_model(candidate, candidate_model(candidate, model)) then
      compatible[#compatible + 1] = candidate
    end
  end
  if #compatible == 0 then
    error("the requested model belongs to a different agent kind.\nNext: choose a matching --agent and --model, or omit --model to use the agent default", 0)
  end
  candidates = compatible
  kind = kind or candidates[1]
  if profile and kind ~= "codex" then
    error("--writable and --sandbox apply to Codex members only; Butler does not manage OpenCode permissions yet.\nNext: launch without these flags, or use `codex`", 0)
  end
  if profile and not remuda._butler_codex_config_ok() then
    error("this core cannot pass a sandbox profile to Codex (`_codex_tui` lacks -c KEY=VALUE); refusing to launch without it.\nNext: remuda upgrade, then retry", 0)
  end
  -- Every launch and relaunch passes here: the profile is checked again, and `full`
  -- needs a person at a terminal on a first launch, or that earlier grant on a relaunch.
  if profile then
    profile = sandbox_lib.normalize(kind, profile.sandbox, profile.writable, config.realpath,
      config.protected_dirs and config.protected_dirs())
    bus.sandbox_granted = bus.sandbox_granted or {}
    if profile and profile.sandbox == "full" then
      local granted = relaunch_identity and bus.sandbox_granted[requested_name or kind]
      if not granted and (relaunch_identity or sandbox_lib.caller_is_agent()) then
        sandbox_lib.refuse_full(sandbox_lib.owner_command("remuda butler launch " .. tostring(kind) .. " " .. tostring(requested_name or "NAME"), profile))
      end
      bus.sandbox_granted[requested_name or kind] = true
    end
  end
  local name = valid_child_name(requested_name or kind or "agent", "agent name")
  if cwd ~= nil and (type(cwd) ~= "string" or cwd:find("%c")) then
    error("cwd must be a string without control characters", 0)
  end
  if bus.agents[name] then
    error("alias " .. name .. " is live as " .. tostring(bus.agents[name].id) .. "; pick another alias", 0)
  end
  local parked = bus.parked_agents and bus.parked_agents[name]
  local recovery = relaunch_context and relaunch_context.recovery
  if parked and (not recovery or recovery.parked ~= parked or parked.id ~= relaunch_identity) then
    error("alias " .. name .. " is reserved for agent recovery", 0)
  end
  local parent_identity = parent and (bus.agents[parent]
    or (recovery and bus.parked_agents[parent]))
  local identity = relaunch_identity and (bus.identity_ids[relaunch_identity] or bus.identities[name])
    or register_identity(name, kind, parent_identity and parent_identity.id or "")
  if relaunch_identity then
    identity.kind, identity.leader_id, identity.state = kind, parent_identity and parent_identity.id or "", "running"
    identity.ended_at, identity.reason = nil, nil
    identity_record(identity)
  end
  local topic_trust_path = fresh_trusted_cwd == true
  local auto_trust = topic_trust_path
  if not cwd and data_home then
    local sessions_root = data_home .. "/remuda/butler/sessions"
    cwd = sessions_root .. "/" .. name
    local created_now = create_fresh_directory(cwd)
    if created_now then
      bus.trusted_launch_dirs = bus.trusted_launch_dirs or {}
      bus.trusted_launch_dirs[cwd] = true
    end
    if not created_now then remuda.mkdir(cwd) end
    auto_trust = created_now and directory_is_under(sessions_root, data_home)
      and directory_is_under(cwd, sessions_root)
  end
  local launch_cwd = cwd or "."
  -- One decision per launch, made before remuda.new so the wrapper argv/env
  -- and the binding path belong to this exact launch only.
  local native_plans = {}
  local opencode_legacy
  -- Owner scope: any session THIS Butler launches in a guarded project or worktree directory.
  local trust_checked, trust_ok = pcall(function() return chooser.trust_eligible(launch_cwd, trust_env()) end)
  local trust_eligible = trust_checked and trust_ok == true
  local trust_real_cwd = trust_eligible and config.realpath(launch_cwd) or nil
  -- #535: every start, relaunch included, reads the user guidance layers again.
  -- Phase 3: the member's Butler-owned memory store and its block.
  local guidance_blocks = member_guidance_blocks(name, parent or "butler")
  local memory_dir = remuda._butler_memory_dir and remuda._butler_memory_dir(name) or nil
  if cwd and parent and auto_trust then
    write_agent_guidance(cwd, team_member_guidance(parent))
    write_guidance_layers(cwd, guidance_blocks)
  elseif cwd then
    write_guidance_layers(cwd, guidance_blocks, true)
  end
  local token = next_token(name)
  local telemetry_by_kind = {}
  local models = {}
  for _, candidate in ipairs(candidates) do models[candidate] = candidate_model(candidate, model) end
  local agent_telemetry = setup_telemetry(kind, { name = name, model = models[kind], memory_dir = memory_dir })
  telemetry_by_kind[kind] = agent_telemetry
  -- The private argv seam stands in for a member launch too, but an explicit
  -- _butler_agent_builders override wins: tests that inject a member builder
  -- must not be shadowed by the root's fake.
  local member_argv = remuda._butler_argv
  if member_argv ~= nil then
    local builders = remuda._butler_agent_builders
    local builtins = remuda._butler_agent_builders_builtin
    local entry = builders and builders[kind]
    if entry ~= nil and entry ~= (builtins and builtins[kind]) then member_argv = nil end
  end
  local choose_opts = {
    name = name, cwd = launch_cwd, auto_trust = auto_trust,
    argv = member_argv, skip_probe = member_argv ~= nil,
    -- Members stay eligible; a leader is protected at the launch assignment
    -- that names it, not because it happens to have children.
    remote_input_disabled = false,
    trust_path_gate = topic_trust_path, trust_eligible = trust_eligible, trust_real_cwd = trust_real_cwd,
    spec = function(candidate_kind)
      if candidate_kind == "opencode" and opencode_legacy == nil
          and type(remuda._butler_opencode_legacy_cli) == "function" then
        opencode_legacy = remuda._butler_opencode_legacy_cli()
      end
      if remuda._butler_ensure_coordination then
        remuda._butler_ensure_coordination(launch_cwd, candidate_kind, "member")
      end
      local telemetry = telemetry_by_kind[candidate_kind]
        or setup_telemetry(candidate_kind, { name = name, model = models[candidate_kind], memory_dir = memory_dir })
      telemetry_by_kind[candidate_kind] = telemetry
      if (candidate_kind == "opencode" or candidate_kind == "claude"
          or candidate_kind == "codex")
          and not native_plans[candidate_kind] and remuda._butler_native_launch then
        local decided, plan
        if candidate_kind == "opencode" and opencode_legacy then
          decided, plan = true, { mode = "pty", reason = "opencode_v1_unsupported" }
        else
          decided, plan = pcall(remuda._butler_native_launch.plan, name, candidate_kind)
        end
        native_plans[candidate_kind] = decided and plan
          or { mode = "pty", reason = "native_plan_failed: " .. tostring(plan) }
        local chosen = native_plans[candidate_kind]
        _butler_session_trace("native_launch_plan", name .. " kind=" .. candidate_kind
          .. " mode=" .. tostring(chosen.mode)
          .. " reason=" .. tostring(chosen.reason or "ok"))
      end
      local native_plan = native_plans[candidate_kind]
      return { name = name, token = token, model = models[candidate_kind], cwd = launch_cwd,
        resume_session = recovery and recovery.conversation or nil,
        _opencode_legacy = opencode_legacy,
        native = native_plan and native_plan.mode == "native" and native_plan or nil,
        sandbox = profile and profile.sandbox,
        writable = candidate_kind == "codex" and remuda._butler_codex_memory_writable
          and remuda._butler_codex_memory_writable(profile and profile.writable, memory_dir)
          or (profile and profile.writable),
        settings_path = telemetry.settings_path, telemetry = telemetry,
        system_prompt = parent and team_member_prompt(parent) or nil }
    end,
    env = function(candidate_kind, spec)
      local values = { REMUDA_BUTLER_SESSION_NAME = name, REMUDA_BUTLER_AGENT_ID = identity.id,
        REMUDA_BUTLER_AGENT_ALIAS = name,
        REMUDA_BUTLER_LEADER_ID = parent_identity and parent_identity.id or "",
        REMUDA_BUTLER_AGENT_KIND = candidate_kind,
        REMUDA_BUTLER_MEMORY_DIR = memory_dir or "",
        CLAUDE_CODE_FORCE_SESSION_PERSISTENCE = "1" }
      if candidate_kind == "opencode" then
        -- The completion nudge uses the v2 plugin API and only runs in a
        -- member's private server. Older OpenCode versions cannot load it.
        local plugins
        if not (spec and spec._opencode_legacy) and remuda.butler.opencode_nudge then
          local dir = remuda.butler.opencode_nudge.ensure(data_home)
          if dir then plugins = { dir } end
        end
        values.REMUDA_BUTLER_COMPLETION_NUDGE = "on"
        values.OPENCODE_CONFIG_CONTENT = remuda._butler_agent_support.opencode_config_content(
          spec and spec.token, spec and spec.model, plugins)
      end
      if spec and spec.native and remuda.butler and remuda.butler.native_launch then
        local extra = remuda.butler.native_launch.env(spec.native)
        for key, value in pairs(extra) do values[key] = value end
      end
      return values
    end,
  }
  if recovery then
    -- A recovery launch can only go through the owned builder for the same
    -- provider and the Core slot. It never accepts the generic argv seam.
    choose_opts.argv, choose_opts.skip_probe = nil, false
    choose_opts.recovering = true
    choose_opts.spawn = function(_, argv, workdir, env)
      local actual, instance, verified = remuda._agent_recovery_start(recovery.target, argv, workdir, env)
      recovery.complete = verified
      return actual, instance
    end
    if kind == "claude" then
      -- The exact --resume command refuses a missing conversation before
      -- displaying a composer. Do not use the earlier channel-ready signal.
      choose_opts.composer_ready = function()
        recovery.verified = recovery.conversation
        return type(recovery.complete) == "function"
      end
    else
      choose_opts.resume_ready = function(plan, actual, instance)
        if type(recovery.complete) ~= "function" or not chooser.instance_live(actual, instance) then return false end
        local found = remuda._butler_session_recovery.native_conversation(kind, recovery.target, plan.binding, plan.nonce)
        recovery.verified = found
        return found == recovery.conversation
      end
    end
  end
  local function report_model_rejection(selected_kind, detail)
    local attempt = { kind = selected_kind, reason = "model_rejected", detail = detail }
    local message = table.concat(launch_failure_lines({ attempt }), "\n")
    bus.launch_failures = bus.launch_failures or {}
    bus.launch_failures[name] = { attempts = { attempt }, error = message }
    local kept = true
    if task and task ~= "" then
      local ok, queued = pcall(queue_message, mail_address(parent or "butler"),
        { host = "local", id = identity.id, alias = name, session = name, kind = selected_kind },
        task, "Undelivered initial task")
      kept = ok and queued ~= nil
    end
    pcall(remuda._butler_send, "butler", parent or "butler", name .. ": " .. message
      .. (task and task ~= "" and (kept and ". The task is kept in the member inbox."
        or ". Could not save the task to its inbox; resend the original task after relaunch.") or ""))
  end
  local function finish(actual, selected_kind, attempts, instance_id)
  if actual and instance_id and not chooser.instance_live(actual, instance_id) then
    -- The bound row ended before registration: no token, no roster row; report the launch as exited.
    for _, a in ipairs(attempts or {}) do
      if a.session == actual then a.reason, a.detail = "exited", "session exited before Butler registered it" end
    end
    actual = nil
  end
  if not actual then
    for _, attempt in ipairs(attempts or {}) do
      if attempt.reason == "model_rejected" then
        report_model_rejection(attempt.kind, attempt.detail)
        break
      end
    end
    if bus.trusted_launch_dirs then bus.trusted_launch_dirs[launch_cwd] = nil end
    local message = table.concat(launch_failure_lines(attempts), "\n")
    bus.launch_failures = bus.launch_failures or {}
    bus.launch_failures[name] = { attempts = attempts, error = message }
    -- The private trace keeps the internal reason and detail (one entry, one
    -- line); the user-facing message above never shows them.
    local traced = {}
    for _, a in ipairs(attempts or {}) do
      traced[#traced + 1] = tostring(a.kind) .. ": " .. tostring(a.reason) .. " (" .. tostring(a.detail or "") .. ")"
    end
    _butler_session_trace("launch_failed", name .. ": " .. table.concat(traced, "; "):gsub("%c+", " "))
    return message
  end
  kind = selected_kind
  model = models[kind]
  agent_telemetry = telemetry_by_kind[kind]
  identity.kind = kind
  identity_record(identity)
  local waiting_for_trust, trust_answered = false, false
  for _, attempt in ipairs(attempts or {}) do
    if attempt.session == actual and tostring(attempt.reason):match("^waiting_for_human_trust") then
      waiting_for_trust = true
    end
    if attempt.session == actual and attempt.trust_answered then trust_answered = true end
  end
  bus.agents[actual] = {
    kind = kind, token = token, model = model, telemetry = agent_telemetry,
    parent = parent, parent_id = parent_identity and parent_identity.id,
    children = recovery and parked.children or {}, id = identity.id, alias = actual, session_name = actual,
    session_start_marker = remuda._butler_new_ulid(),
    cwd = launch_cwd, task = task, launch_attempts = attempts, trust_allowed = auto_trust or trust_eligible,
    trust_eligible = trust_eligible, trust_real_cwd = trust_real_cwd,
    sandbox = profile and profile.sandbox, writable = profile and profile.writable,
    trust_reported = waiting_for_trust, trust_answered = trust_answered,
    instance_id = instance_id, instance_binding = instance_id and 1 or nil, -- from the remuda.new return only
  }
  if relaunch_context and type(relaunch_context.original_task) == "string" then
    bus.agents[actual].task = relaunch_context.original_task
  end
  -- A new incarnation never inherits a done request left at its alias (remuda#606).
  if remuda._butler_done then remuda._butler_done[actual] = nil end
  bus.tokens[token] = { id = identity.id, generation = bus.agents[actual].session_start_marker,
    instance_id = instance_id, instance_binding = instance_id and 1 or nil }
  local selected_native = native_plans[kind]
  if selected_native and selected_native.mode == "native"
      and (kind == "opencode" or kind == "claude" or kind == "codex") then
    local live_rows, live_row = {}, nil
    local listed, rows = pcall(remuda.ls)
    if listed and type(rows) == "table" then live_rows = rows end
    for _, row in ipairs(live_rows) do
      if row.name == actual then live_row = row end
    end
    local resolve
    local native_identity = remuda.butler and remuda.butler.native_identity
    if native_identity and type(native_identity.resolve) == "function" and live_row then
      resolve = function(target)
        return native_identity.resolve(target, { rows = live_rows,
          list = remuda.ls, runner = remuda.process and remuda.process.run,
          json = remuda.json, remuda = "remuda" })
      end
    end
    -- The resolver may yield in the official lookup. Fence the exact agent,
    -- launcher image and native decision after it and never assign a stale
    -- join over a fresh one.
    local agent = bus.agents[actual]
    local before_native = agent.native
    local launcher = remuda._butler_native_launch
    local stale = false
    local function verify_join()
      stale = bus.agents[actual] ~= agent
        or remuda._butler_native_launch ~= launcher
        or agent.native ~= before_native
      return not stale
    end
    local joined = launcher.join(selected_native, live_row, instance_id, resolve, verify_join)
    if stale or bus.agents[actual] ~= agent
        or remuda._butler_native_launch ~= launcher
        or agent.native ~= before_native then
      _butler_session_trace("native_launch_join", actual .. " mode=stale reason=launch_replaced")
      -- Abort the whole launch: never append to the parent, migrate mail,
      -- touch the roster, queue a first task into or type into a replacement.
      -- The original task is kept as durable mail in the parent's inbox only
      -- when the write really succeeded; otherwise report the typed failure.
      local kept, keep_error = false, nil
      if task and task ~= "" then
        -- The aborted member identity is never reused on relaunch, so keep the
        -- task in the parent's inbox where it can actually be resent.
        local queued, saved, save_error = pcall(queue_message,
          { host = "local", alias = name, session = name, kind = selected_kind },
          mail_address(parent or "butler"), task,
          "Undelivered initial task for " .. tostring(name))
        kept = queued and type(saved) == "table" and saved.id ~= nil
        if not kept then keep_error = tostring(save_error or saved) end
      end
      local report = name
        .. ": the native identity lookup finished after this launch was replaced."
        .. " The session was left untouched."
      if task and task ~= "" then
        if kept then
          report = report .. " The initial task was saved to your inbox; resend it after relaunch."
        else
          report = report .. " The initial task could NOT be saved ("
            .. tostring(keep_error or "unknown error") .. "); resend it after relaunch."
        end
      end
      report = report .. " Next: relaunch " .. name .. " when the fleet is stable."
      pcall(remuda._butler_send, "butler", parent or "butler", report)
      bus.launch_failures = bus.launch_failures or {}
      bus.launch_failures[actual] = { attempts = attempts or {},
        error = "launch replaced during native identity lookup" }
      return nil
    else
      agent.native = joined
      if agent.native.mode ~= "native" then
        _butler_session_trace("native_launch_join", actual .. " mode="
          .. tostring(agent.native.mode) .. " reason="
          .. tostring(agent.native.reason))
      end
    end
  end
  if parent_identity then
    local children = parent_identity.children
    local present = false
    for _, child in ipairs(children) do present = present or child == actual end
    if not present then children[#children + 1] = actual end
  end
  local migrated, migration_error = migrate_legacy_mail(actual, identity.id)
  if not migrated then error("cannot migrate legacy Butler mail: " .. tostring(migration_error), 0) end
  mailbox(identity.id)
  if recovery then
    local saved, why = remuda._butler_roster.save()
    if not saved then error("cannot confirm replacement roster: " .. tostring(why), 0) end
    if not recovery.complete(recovery.verified) then error("cannot confirm the exact replacement", 0) end
    bus.parked_agents[actual] = nil
  elseif remuda._butler_roster_save then
    remuda._butler_roster_save()
  end
  if waiting_for_trust then
    pcall(remuda._butler_send, "butler", parent or "butler",
      "waiting for a human: trust dialog in " .. tostring(launch_cwd or "unknown directory")
        .. ". Next: review the folder and approve it in the member session.")
  end
  -- A failed welcome write must not prevent the agent from starting.
  if not relaunch_identity then
    pcall(queue_message, mail_address(parent or "butler"), mail_address(actual),
      team_member_guidance(parent or "butler") .. sandbox_lib.guidance_line(profile)
        .. guidance_text(guidance_blocks), "Welcome to Butler")
    -- First sight of a new member: nothing to replay or re-show (notice.lua).
    bus.unread_seeded[actual] = "launched"
  end
  -- A native session never receives arbitrary task text through the frozen
  -- helper or the composer. Persist the whole task as durable Butler mail; the
  -- ordinary native notice then carries only the canonical pointer after the
  -- binding publishes. A failed write is reported, never typed instead.
  local supplied_task = type(task) == "string" and task ~= ""
  local controls = remuda.butler and remuda.butler.startup_controls
  local context = relaunch_context
  local effective_supplied = context and context.task_supplied
  if effective_supplied == nil then effective_supplied = supplied_task end
  local control_state
  if kind == "codex" and controls and type(controls.start) == "function" then
    -- Register the control owner before any legacy notice can be typed. The
    -- saved ULID is filled after the durable queue without re-saving.
    local stated, control, why = pcall(controls.start, { name = actual, kind = kind,
      parent = parent, identity = bus.agents[actual] and bus.agents[actual].id,
      agent = bus.agents[actual], model = model, cwd = launch_cwd, profile = profile,
      saved_id = context and context.saved_task_id, task_supplied = effective_supplied,
      original_task = bus.agents[actual] and bus.agents[actual].task })
    if stated and control then control_state = control end
    if not stated or not control then
      local reason = tostring(stated and why or control)
      _butler_session_trace("startup_control_start_failed", actual .. ": " .. reason)
      local text = effective_supplied
        and ("startup control failed for " .. actual
          .. "; the durable mail path continues and its outcome is reported separately.")
        or ("startup control failed for " .. actual .. "; no task was supplied.")
      pcall(remuda._butler_send, "butler", parent or "butler", text)
    end
  end
  local native_binding = bus.agents[actual].native
  local native_task = remuda.butler and remuda.butler.native_task
  local saved_task_id
  if supplied_task and native_task and native_task.route(bus.agents[actual], kind) then
    local saved_id, save_why, info = native_task.queue({
      queue_message = queue_task, mail_address = mail_address,
      send = remuda._butler_send, trace = _butler_session_trace,
      notify = function(message, delivered)
        if type(notify_delivery) ~= "function" then
          return false, "notify_unavailable"
        end
        return notify_delivery(message, delivered, actual, "Task")
      end }, actual, parent, task)
    if type(_butler_session_trace) == "function" then
      if saved_id then
        _butler_session_trace("first_task_mail_routed", actual
          .. " message=" .. tostring(saved_id)
          .. " notice=" .. tostring(info and info.notice))
      else
        _butler_session_trace("first_task_mail_failed", actual
          .. " reason=" .. tostring(save_why))
      end
    end
    if not saved_id then
      -- Existing launch-failure metadata stays the visible status owner; the
      -- agent record and full brief remain for recovery, and no text is typed.
      bus.launch_failures = bus.launch_failures or {}
      bus.launch_failures[actual] = { attempts = attempts or {},
        error = "initial task was not saved as durable mail: " .. tostring(save_why) }
    end
    -- Suppress the raw/PTY body path on both durable success and failure. The
    -- agent record and saved mail keep the full brief; this only stops typing.
    saved_task_id = saved_id
    if control_state and type(controls.set_saved) == "function" then
      pcall(controls.set_saved, actual, saved_id, control_state)
    end
    task = ""
  end
  -- Launch completion is a real lifecycle point: if the wrapper/channel has
  -- already published, flush queued unreserved mail now. A still-missing
  -- manifest stays parked for the next explicit check/tick.
  if type(native_binding) == "table" and native_binding.mode == "native"
      and remuda._butler_notice
      and type(remuda._butler_notice.native_publication) == "function" then
    pcall(remuda._butler_notice.native_publication, actual)
  end
  -- A host-backed session takes at most 8 KiB per input act (remuda#713's
  -- session host), so a longer task is mailed and a short pointer is typed.
  if task and #task > FIRST_TASK_TYPE_LIMIT then
    local queued, message = pcall(queue_message, mail_address(parent or "butler"), mail_address(actual), task, "Task")
    if queued and type(message) == "table" and message.id then
      task = "Your task from " .. tostring(parent or "butler") .. " is too long to type here; it is message "
        .. message.id .. " in your inbox. Read it: remuda butler inbox"
    end
  end
  if task and task ~= "" then
    -- Keep an immediate mail notice out of the child's first prompt until the
    -- delegated task has been submitted.
    bus.pending_tasks[actual] = true
    bus.first_task_delivery = bus.first_task_delivery or {}
    local delivery = {
      marker = bus.agents[actual] and bus.agents[actual].session_start_marker,
      state = "waiting",
    }
    bus.first_task_delivery[actual] = delivery
    local function same_delivery_record()
      local agent = bus.agents[actual]
      return bus.first_task_delivery[actual] == delivery
        and (agent == nil or agent.session_start_marker == delivery.marker)
    end
    local function same_launch()
      local agent = bus.agents[actual]
      return same_delivery_record() and agent ~= nil
    end
    local function shell_quote(value)
      return "'" .. tostring(value):gsub("'", "'\\''") .. "'"
    end
    -- Direction-override characters would make the copied command read
    -- differently from what runs; the resend drops them.
    local function without_bidi(value)
      return (value:gsub("\226\128[\142\143\170-\174]", ""):gsub("\226\129[\166-\169]", "")
        :gsub("\216\156", ""))
    end
    local function finish_task(delivered, reason, unverified)
      if delivery.state ~= "waiting" then return end
      local replaced = not same_delivery_record()
      if replaced and (delivered or delivery.relaunching) then return end
      delivery.state = delivered and "delivered" or "failed"
      -- A newer launch under this alias owns the pending flag.
      if bus.first_task_delivery[actual] == delivery then bus.pending_tasks[actual] = nil end
      if delivered then return end
      reason = tostring(reason or "task was not delivered")
      if replaced then reason = "its launch was replaced (" .. reason .. ")" end
      _butler_session_trace("first_task_delivery", actual .. " marker=" .. tostring(delivery.marker)
        .. " state=failed reason=" .. reason)
      local command = "remuda butler send " .. shell_quote(actual) .. " " .. shell_quote(without_bidi(task))
      local head = unverified
        and "Could not verify delivery of the initial task for " .. actual .. ": " .. reason
          .. ". It may have been delivered; to send it again"
        or "The initial task for " .. actual .. " was not delivered: " .. reason .. ". To resend it"
      pcall(remuda._butler_send, "butler", parent or "butler",
        head .. ", run this in a POSIX shell: " .. command)
    end
    local function recipient_alive()
      for _, row in ipairs(remuda.ls()) do
        if row.name == actual and row.alive then return true end
      end
      return false
    end
    local function same_live_launch()
      return delivery.state == "waiting" and same_launch() and recipient_alive(), "recipient is gone or launch was replaced"
    end
    local startup = remuda._butler_agent_startup[kind] or {}
    if kind == "codex" then
    local poke, confirm, attempts, settle, deferred = nil, nil, 0, 0, 0
    local update_waiting, waiting_for_update, update_deadline = false, false, 0
    local modal_wait_started, update_timeout_reported, update_version = nil, false, nil
    local function modal_wait_expired()
      modal_wait_started = modal_wait_started or os.time()
      return os.time() - modal_wait_started >= startup_modal_timeout_seconds()
    end
    local update_relaunch_record_ref
    local function update_relaunch_record()
      local agent = bus.agents[actual] or {}
      return {
        kind = kind, name = actual, cwd = agent.cwd, model = agent.model,
        parent = agent.parent, task = task, identity = agent.id,
        profile = sandbox_lib.of(agent),
        update_pressed = false, last_screen = agent.last_screen,
      }
    end
    local function relaunch_after_update()
      if update_relaunch_record_ref and update_relaunch_record_ref.relaunched then
        remuda.cancel(poke)
        return true
      end
      if not startup_action_safe or not startup_action_safe(actual) then return false end
      bus.codex_update_relaunches[actual] = update_relaunch_record()
      update_relaunch_record_ref = bus.codex_update_relaunches[actual]
      update_relaunch_record_ref.version = update_version
      update_relaunch_record_ref.expected_close = true
      if bus.codex_update_state.waiting then bus.codex_update_state.waiting[actual] = nil end
      if bus.codex_update_state.restart_waiting then bus.codex_update_state.restart_waiting[actual] = nil end
      local closed, result = pcall(remuda.close, actual)
      if not closed or result == false then
        bus.codex_update_relaunches[actual] = nil
        update_relaunch_record_ref = nil
        return false
      end
      -- The relaunch re-queues this task; its new record owns the delivery.
      delivery.relaunching = true
      remuda.cancel(poke)
      return true
    end
    local function finish_update()
      local state = bus.codex_update_state
      state.done, state.claimed, state.done_version, state.owner = true, false, update_version, nil
      state.restart_waiting = state.restart_waiting or {}
      for member in pairs(state.waiting or {}) do state.restart_waiting[member] = true end
      state.waiting = {}
    end
    -- Either timeout means the task never reached the agent: say so to its
    -- leader rather than only in the trace (#29).
    local function give_up(detail)
      remuda.cancel(poke)
      if confirm then remuda.cancel(confirm) end
      if bus.codex_update_state.waiting then bus.codex_update_state.waiting[actual] = nil end
      if bus.codex_update_state.restart_waiting then bus.codex_update_state.restart_waiting[actual] = nil end
      finish_task(false, "its pane never became ready or free to type into" .. tostring(detail or ""))
    end
    local function report_update_timeout(detail)
      if update_timeout_reported then return end
      update_timeout_reported = true
      _butler_session_trace("codex_update_timeout", actual .. detail)
      remuda.cancel(poke)
      finish_task(false, "the Codex update dialog did not clear" .. tostring(detail or ""))
    end
    poke = remuda.schedule({ every = 0.5, run = function()
      local checked, alive = pcall(same_live_launch)
      if not checked or not alive then
        remuda.cancel(poke)
        finish_task(false, "the recipient is gone or launch was replaced")
        return
      end
      if update_relaunch_record_ref and (update_relaunch_record_ref.relaunched or update_relaunch_record_ref.cancelled) then
        remuda.cancel(poke)
        finish_task(false, "the recipient launch was replaced")
        return
      end
      attempts = attempts + 1
      -- A short-lived launcher (or a failed executable) can disappear before
      -- the agent has painted its composer. A deferred poke is best-effort; it
      -- must not leave a throwing callback in the daemon's shared Lua image.
      local captured, screen = pcall(remuda.capture, actual)
      if not captured then
        remuda.cancel(poke)
        finish_task(false, "the recipient is gone")
        return
      end
      delivery.last_screen = screen
      local agent = bus.agents[actual]
      if agent then agent.last_screen = capture_update_evidence(actual, screen) end
      if update_relaunch_record_ref then
        update_relaunch_record_ref.last_screen = agent and agent.last_screen or capture_update_evidence(actual, screen)
      end
      if attempts < settle then return end -- let an answered modal repaint
      local modal = startup_modal(startup, screen)
      if modal and modal.trust then
        local trust_state = trust_modal_state(modal, screen)
        local agent = bus.agents[actual]
        local actionable = trust_state == "safe" or trust_state == "safe_selected"
        if actionable and agent.trust_answered then return end
        if agent.last_trust_screen == screen then agent.trust_ticks = (agent.trust_ticks or 0) + 1
        else agent.last_trust_screen, agent.trust_ticks = screen, 1 end
        if agent.trust_ticks < 2 then return end
        if actionable and agent.trust_allowed
            and (agent.trust_eligible or (bus.trusted_launch_dirs and bus.trusted_launch_dirs[agent.cwd] == true))
            and startup_action_safe and startup_action_safe(actual)
            and (trust_state ~= "safe" or (agent.trust_moves or 0) < 3)
            and (not agent.trust_eligible or trust_path_matches(modal, screen, agent.cwd, agent.trust_real_cwd)) then
          -- Move the marker onto the affirmative option by its text; confirm once it is selected.
          local plan = trust_plan(modal, screen)
          local keys = plan and (#plan.moves > 0 and plan.moves or { "RET" }) or {}
          if plan and #plan.moves > 0 then
            agent.trust_moves = (agent.trust_moves or 0) + 1
          end
          local pressed = #keys > 0
          for _, key in ipairs(keys) do
            local ok, result = pcall(remuda.key, actual, key)
            if not ok or result == false then pressed = false end
          end
          local trace = remuda._butler_session_trace or _G._butler_session_trace
          if trace and plan then
            pcall(trace, "trust_press", actual .. " agent=" .. tostring(agent.kind) .. " cwd=" .. tostring(agent.cwd)
              .. " option=" .. plan.label .. " result=" .. (pressed and (keys[1] == "RET" and "confirmed" or "selected") or "key_failed"))
          end
          if pressed and keys[1] == "RET" then
            agent.trust_answered = true
            if bus.trusted_launch_dirs then bus.trusted_launch_dirs[agent.cwd] = nil end
          end
        elseif not agent.trust_reported then
          agent.trust_reported = true
          pcall(remuda._butler_send, "butler", parent or "butler",
            "waiting for a human: trust dialog in " .. tostring(agent.cwd or "unknown directory")
              .. ". Next: review the folder and approve it in the member session.")
        end
        return
      end
      if update_waiting and update_relaunch_record_ref and codex_update_complete(screen) then
        update_relaunch_record_ref.update_complete_seen = true
      end
      if update_waiting then
        if not modal and startup.ready and startup.ready(screen) then
          -- The update completed in place. Restart the same alias with the
          -- same identity so the task is submitted only by its fresh pane.
          finish_update()
          if not relaunch_after_update() then
            if modal_wait_expired(screen) then
              bus.codex_update_state.restart_waiting[actual] = true
              report_update_timeout(" update completed while human attached")
            end
          end
          return
        end
        if os.time() >= update_deadline then
          local skip = modal and modal.update and skip_option_number(screen)
          if skip and startup_action_safe and startup_action_safe(actual) then
            pcall(remuda.key, actual, skip)
            local update_state = bus.codex_update_state
            if update_state.owner == actual then
              update_state.claimed, update_state.owner = false, nil
              update_state.aborted_version = update_version
              update_state.waiting, update_state.restart_waiting = {}, {}
            end
            bus.codex_update_relaunches[actual] = nil
            update_relaunch_record_ref = nil
            update_waiting, settle = false, attempts + 3
            return
          end
          -- Never close a pane while brew may still be replacing Codex.
          report_update_timeout(" still updating")
          return
        end
        return
      end
      local update_state = bus.codex_update_state
      if update_state.done and update_state.waiting and update_state.waiting[actual] then
        update_version, waiting_for_update = update_state.done_version, true
        if relaunch_after_update() then return end
        if modal_wait_expired(screen) then give_up(" update completed while human attached") end
        return
      end
      if update_state.done and update_state.restart_waiting and update_state.restart_waiting[actual] then
        update_version, waiting_for_update = update_state.done_version, true
        if relaunch_after_update() then update_state.restart_waiting[actual] = nil; return end
        if modal_wait_expired(screen) then give_up(" update completed while human attached") end
        return
      end
      if update_state.claimed and update_state.owner ~= actual
          and update_state.waiting and update_state.waiting[actual] then
        waiting_for_update = true
        if update_deadline == 0 then
          update_deadline = os.time() + (tonumber(remuda._butler_codex_update_timeout) or 300)
        end
        if os.time() >= update_deadline then
          local skip = modal and modal.update and skip_option_number(screen)
          if skip and startup_action_safe and startup_action_safe(actual) then
            pcall(remuda.key, actual, skip)
            waiting_for_update, settle = false, attempts + 3
            update_state.waiting[actual] = nil
          else
            give_up(" waiting for Codex update")
          end
        end
        return
      end
      local version = modal and modal.update and (codex_update_version(screen) or "unknown") or nil
      if version and version ~= "unknown" then
        if update_state.version and update_state.version ~= version and not update_state.claimed then
          update_state.done, update_state.done_version = false, nil
          update_state.waiting, update_state.restart_waiting = {}, {}
        end
        update_state.version = version
        update_version = version
      end
      if modal then
        _butler_session_trace("startup_modal", actual .. " " .. modal.match)
        if modal.update then
          if update_state.done and update_state.done_version == version
              and update_state.waiting and update_state.waiting[actual] then
            waiting_for_update = true
          end
          if update_state.claimed and update_state.owner ~= actual then
            waiting_for_update = true
            update_state.waiting[actual] = true
            if update_deadline == 0 then
              update_deadline = os.time() + (tonumber(remuda._butler_codex_update_timeout) or 300)
            end
            if update_state.done and update_state.done_version == version then
              if relaunch_after_update() then return end
              if modal_wait_expired(screen) then give_up(" modal human attached") end
              return
            end
            if os.time() >= update_deadline then
              local skip = skip_option_number(screen)
              if skip and startup_action_safe and startup_action_safe(actual) then
                pcall(remuda.key, actual, skip)
                waiting_for_update, settle = false, attempts + 3
                update_state.waiting[actual] = nil
                return
              end
            end
            if modal_wait_expired(screen) then give_up(" waiting for Codex update") end
            return
          end
          if waiting_for_update and update_state.done and update_state.done_version == version then
            if relaunch_after_update() then return end
          end
          if update_state.aborted_version == version then
            local skip = skip_option_number(screen)
            if skip and startup_action_safe and startup_action_safe(actual) then
              pcall(remuda.key, actual, skip)
              settle = attempts + 3
              return
            end
          elseif update_state.done and update_state.done_version == version then
            local skip = skip_option_number(screen)
            if skip and startup_action_safe and startup_action_safe(actual) then
              pcall(remuda.key, actual, skip)
              settle = attempts + 3
              return
            end
          elseif not update_state.claimed then
            local update = option_number(screen, function(label)
              return label:lower():find("update now", 1, true) ~= nil
            end)
            if update and startup_action_safe and startup_action_safe(actual) then
              update_state.claimed, update_state.owner = true, actual
              update_waiting = true
              update_deadline = os.time() + (tonumber(remuda._butler_codex_update_timeout) or 300)
              update_state.waiting = update_state.waiting or {}
              bus.codex_update_relaunches[actual] = update_relaunch_record()
              update_relaunch_record_ref = bus.codex_update_relaunches[actual]
              update_relaunch_record_ref.version = update_version
              update_relaunch_record_ref.update_pressed = true
              local pressed = pcall(remuda.key, actual, update)
              if pressed then
                return
              end
              update_relaunch_record_ref.update_pressed = false
              bus.codex_update_relaunches[actual] = nil
              update_relaunch_record_ref = nil
              update_state.claimed, update_state.owner = false, nil
            end
          end
          local skip = skip_option_number(screen)
          if skip and startup_action_safe and startup_action_safe(actual) then
            pcall(remuda.key, actual, skip)
            settle = attempts + 3
          else
            if modal_wait_expired(screen) then give_up(" update dialog") end
          end
          return
        end
        if modal_wait_expired(screen) then give_up(" modal"); return end
        if startup_action_safe and not startup_action_safe(actual) then return end
        for _, key in ipairs(modal.keys or {}) do pcall(remuda.key, actual, key) end
        settle = attempts + 3
        return
      end
      if not startup.ready or startup.ready(screen) then
        -- #29: never type the task over a human's line. Waiting is bounded
        -- separately (default 600 ticks = 300s); then the leader is told.
        local empty = remuda._butler_composer_decision(kind, actual, screen)
        if empty ~= "EMPTY" or not remuda._butler_notify_policy(actual) then
          attempts, deferred = attempts - 1, deferred + 1
          if deferred >= (remuda._butler_task_poke_deferrals or 600) then give_up(" deferred") end
          return
        end
        remuda.cancel(poke)
        local typed, result, detail = pcall(remuda.type_text, actual, task)
        local outcome, first = PROMPT_DELIVERY.trace_write(remuda, actual, delivery.marker,
          typed, result, detail)
        delivery.write_outcome = outcome
        if outcome ~= "success" then
          finish_task(false, first ~= "" and first or "the write was refused")
          return
        end

        -- A write succeeding does not mean the agent accepted its Return.
        -- Retry Return while the task sits in the composer; a write that
        -- never appeared is reported only after 15 seconds.
        delivery.write_at = os.time()
        local checks, seen_in_composer, returns = 0, false, 0
        confirm = remuda.schedule({ every = 0.5, run = function()
          if not same_live_launch() then
            remuda.cancel(confirm)
            finish_task(false, "the recipient is gone")
            return
          end
          checks = checks + 1
          local seen, latest = pcall(remuda.capture, actual)
          if not seen then
            remuda.cancel(confirm)
            finish_task(false, "the recipient is gone")
            return
          end
          delivery.last_screen = latest
          local decision, text = remuda._butler_composer_decision(kind, actual, latest)
          local working = false
          if startup.working then
            local checked, result = pcall(startup.working, latest)
            working = not checked or result == true
          end
          local checked, session = pcall(remuda.session, actual)
          local active = working or not checked or not session or session.is_busy == true
          if decision == "NON-EMPTY" and PROMPT_DELIVERY.composer_is_opaque(text) then
            remuda.cancel(confirm)
            finish_task(false, "opaque paste has no delivery ownership evidence", true)
            return
          end
          local task_in_composer = decision == "NON-EMPTY"
            and PROMPT_DELIVERY.composer_is_task(text, task)
          if task_in_composer then seen_in_composer = true end
          if decision == "EMPTY" and (active or seen_in_composer) then
            remuda.cancel(confirm)
            finish_task(true)
            return
          end
          if decision == "EMPTY" and os.time() - delivery.write_at >= 15 then
            remuda.cancel(confirm)
            finish_task(false, "write returned success but the task never appeared")
            return
          end
          -- Give the UI time to consume the first Return before retrying.
          if decision == "NON-EMPTY" and task_in_composer and checks >= 4 and checks % 4 == 0
              and returns < 3 and remuda._butler_task_retry_policy(actual) then
            returns = returns + 1
            pcall(remuda.key, actual, "RET")
          end
          if checks >= (remuda._butler_task_poke_deferrals or 600) then
            remuda.cancel(confirm)
            finish_task(false, "it was typed but not submitted")
          end
        end })
        return
      end
      if attempts >= (remuda._butler_task_poke_attempts or 60) then give_up("") end
    end })
    else
    PROMPT_DELIVERY.schedule(remuda, kind, actual, name, parent, task, {
      detect_only = true,
      marker = delivery.marker,
      same_launch = same_live_launch,
      on_write = function(outcome) delivery.write_outcome = outcome end,
      ready = startup.ready,
      modals = startup.modals,
      working = startup.working,
      -- written: the first task is already typed. The Teach modal (detected + deferred here;
      -- dialogs.lua answers it) only holds the PRE-write phase; afterwards its text on screen may be our own task echoed, so it never
      -- vetoes verification (delivery then falls back to the normal post-write checks).
      trust_dialog = function(screen, written)
        delivery.last_screen = screen
        local modal = startup_modal(startup, screen)
        if modal and modal.title then
          if written then return false end
          return true, "Teach auto mode modal on screen: first task deferred, no key sent"
        end
        return modal ~= nil and modal.trust ~= nil
      end,
      allowed = function(retrying)
        if retrying then return remuda._butler_task_retry_policy(actual) end
        return remuda._butler_notify_policy(actual)
      end,
      human_active = function() return remuda._butler_human_active(actual) end,
      empty = function(screen)
        return remuda._butler_composer_decision(kind, actual, screen)
      end,
      timeout = remuda._butler_task_poke_deferrals or 600,
      ready_timeout = remuda._butler_task_poke_attempts or 60,
      submit_timeout = remuda._butler_submit_timeout or 300,
      on_done = function(delivered, reason, unverified)
        finish_task(delivered, reason, unverified)
      end,
    })
    end
  end
  -- A model API error can arrive only after the first task was submitted. Keep
  -- checking briefly after readiness; this observes the pane and never types or closes it.
  if kind == "codex" or kind == "claude" then
    local monitor, checks = nil, 0
    local agent = bus.agents[actual]
    monitor = remuda.schedule({ every = 1, run = function()
      if bus.agents[actual] ~= agent or not chooser.instance_live(actual, instance_id) then
        remuda.cancel(monitor); return
      end
      checks = checks + 1
      -- Startup/task confirmation owns its captures. Reuse that evidence so
      -- this observer cannot advance a scripted TUI or race its startup dialogs.
      local delivery = bus.first_task_delivery and bus.first_task_delivery[actual]
      local controls = remuda.butler and remuda.butler.startup_controls
      local control = controls and controls.active and controls.active(actual, agent)
      local captured, screen
      if control then
        -- The active control is the single capture owner; never advance its
        -- scripted pane just because its first tick has not run yet.
        captured, screen = control.last_screen ~= nil, control.last_screen
      else
        -- A quiet stop may have just released the pane after capturing a
        -- model rejection; take that one frame instead of capturing again.
        local evidence = controls and controls.take_evidence
          and controls.take_evidence(actual, agent)
        if evidence ~= nil then
          captured, screen = true, evidence
        elseif bus.pending_tasks[actual] then
          captured, screen = delivery and delivery.last_screen ~= nil, delivery and delivery.last_screen
        else
          captured, screen = pcall(remuda.capture, actual)
        end
      end
      local rejected = captured and chooser.model_rejection(screen)
      if rejected then
        remuda.cancel(monitor)
        -- Stop only the controller captured for this exact launch; never a
        -- replacement under the same alias. Stopping sends no keys and closes
        -- no pane, so the durable Task journal and its mail stay untouched.
        if control and controls and type(controls.stop) == "function" then
          pcall(controls.stop, actual, control)
        end
        if delivery and delivery.marker == agent.session_start_marker then
          delivery.state = "failed"
          bus.pending_tasks[actual] = nil
        end
        report_model_rejection(kind, rejected)
      elseif checks >= 60 then
        remuda.cancel(monitor)
      end
    end })
  end
  -- The member's instance is now known and bound: publish kind/model/depth and
  -- its leader relation while the launch is still fresh.
  if type(remuda._butler_sync_team) == "function" then pcall(remuda._butler_sync_team, true) end
  return actual
  end
  local result
  choose(candidates, choose_opts, function(actual, selected_kind, attempts, instance_id)
    local ok, value = pcall(finish, actual, selected_kind, attempts, instance_id)
    if ok then
      result = value
      if on_registered and actual and value==actual then
        local bound,reason=pcall(on_registered,actual,instance_id)
        if not bound then _butler_session_trace("task_registration_failed",name..": "..tostring(reason)) end
      end
    else
      bus.launch_failures = bus.launch_failures or {}
      bus.launch_failures[name] = { attempts = attempts, error = tostring(value) }
      _butler_session_trace("launch_failed", name .. ": " .. tostring(value))
    end
  end)
  return result or ("launching " .. name)
end

local function make_topic(name, template, kind, parent, task, model, cwd, profile, complete)
  valid_child_name(name, "topic name")
  load_topic_config()
  local setup
  if template then
    topic_setup.check_capacity()
    setup = topic_config.templates[template]
    assert(setup, "unknown Butler topic template: " .. template)
    assert(type(setup) == "function", "Butler topic template must be a function: " .. template)
  end
  local root = topic_config.project_home .. "/" .. name
  local created_now = create_fresh_directory(root)
  if not created_now then remuda.mkdir(root) end
  if template and not created_now then
    error("topic directory already exists; templates require a fresh topic name", 0)
  end
  local allowed_trust_path = directory_is_under(root, topic_config.project_home)
  local auto_trust = created_now and not template
    and directory_is_under(root, topic_config.project_home)
    and (kind ~= "claude" or allowed_trust_path)
  -- A non-root --cwd launches elsewhere; a root grant would outlive it unused.
  if auto_trust and (cwd == nil or cwd == root) then
    bus.trusted_launch_dirs = bus.trusted_launch_dirs or {}
    bus.trusted_launch_dirs[root] = true
  end
  local topic = { name = name, root = root }
  function topic.write(relative_path, contents)
    local f = assert(io.open(root .. "/" .. relative_path, "w"))
    f:write(contents)
    f:close()
  end
  function topic.run(argv)
    if system.platform() == "windows" then
      error("Windows topic templates need process-tree cancellation support", 0)
    end
    local executable = type(argv) == "table" and argv[1]
    if type(executable) == "string" and not system.is_absolute(executable)
        and executable:find("/", 1, true) then
      argv = { root .. "/" .. executable, table.unpack(argv, 2) }
    end
    return topic_setup.command(argv)
  end
  if created_now and not template then
    write_agent_guidance(root, team_member_guidance(parent or "butler") .. sandbox_lib.guidance_line(profile))
  end
  local function finish()
    local launch = function()
      return launch_agent(kind, name, cwd or root, model, parent, task, nil,
        auto_trust and (cwd == nil or cwd == root), profile)
    end
    if complete then return complete(launch) end
    return launch()
  end
  if setup then return topic_setup.run(setup, topic, finish) end
  return finish()
end

-- Shell-facing doors into the same deliberately mutable bus.  These are not
-- capability checks: Butler is a workshop, and the `from` name is simply the
-- attribution a human (or an agent using the CLI) chose to leave on a note.
-- Keeping them on `remuda` also makes the post office pleasant to explore from
-- a REPL without having to know this chunk's private locals.
function remuda._butler_launch(kind, name, model, parent, profile)
  if profile and profile.sandbox == "full" and sandbox_lib.caller_is_agent() then
    sandbox_lib.refuse_full(sandbox_lib.owner_command("remuda butler launch " .. tostring(kind) .. " " .. tostring(name or "NAME"), profile))
  end
  return launch_agent(kind, name, nil, model, resolve(parent or "butler"), nil, nil, nil, profile)
end
function remuda._butler_topic_new(name, template, kind, model)
  return make_topic(name, template, kind, "butler", nil, model)
end
function remuda._butler_topic_delegate(name, task, template, kind, parent, model, cwd, profile, complete)
  if profile and profile.sandbox == "full" and sandbox_lib.caller_is_agent() then
    sandbox_lib.refuse_full(sandbox_lib.owner_command("remuda butler topic delegate " .. name .. " --agent codex", profile, cwd) .. " <task...>")
  end
  local requested_parent = parent or "butler"
  local resolved, leader = pcall(resolve, requested_parent)
  if resolved then
    parent = leader
  else
    local session_live = false
    for _, row in ipairs(remuda.ls()) do
      if row.name == requested_parent and row.alive then session_live = true; break end
    end
    if not session_live then error(leader, 0) end
    if type(remuda.expect) ~= "function" then
      error("Butler leader " .. tostring(requested_parent) .. " is still starting.\n"
        .. "Next: wait for the leader to become ready, then retry delegation.", 0)
    end
    local timeout = tonumber(remuda._butler_leader_ready_timeout) or 10
    if timeout <= 0 then timeout = 10 end
    pcall(remuda.expect, requested_parent, {
      { id = "butler-leader-ready", match = function() return bus.agents[requested_parent] ~= nil end },
    }, { timeout = timeout, interval = 0.1 })
    if not bus.agents[requested_parent] then
      error("Butler leader " .. tostring(requested_parent) .. " is still starting; wait before delegating.\n"
        .. "Next: retry the delegation after the leader appears in `remuda butler agents`.", 0)
    end
    parent = requested_parent
  end
  local leader = bus.agents[parent]
  if not leader then error("no Butler leader named " .. tostring(parent), 0) end
  return make_topic(name, template, kind, parent, task, model, cwd, profile, complete)
end

-- Entry points turn requested flags into a checked profile (nil when none).
function remuda._butler_profile(kind, sandbox_mode, writable)
  return sandbox_lib.normalize(kind, sandbox_mode, writable, config.realpath, config.protected_dirs and config.protected_dirs())
end

remuda._butler_launch_impl = { launch_agent = launch_agent }
