-- The launch chooser, member guidance and startup-modal helpers. main.lua passes
-- its locals in (the mail.lua pattern) and rebinds the exported ones.
local config = assert(remuda._butler_chooser_config)
local bus = assert(config.bus)
local call_callback = assert(config.call_callback)
local numbered_option = assert(config.numbered_option)
local bottom_screen_lines = assert(config.bottom_screen_lines)
local file_exists = assert(config.file_exists)
local contributions = assert(config.contributions)
local system = assert(remuda._butler_system)

local AGENT_BUILDERS = remuda._butler_agent_builders
local TELEMETRY_ADAPTERS = remuda._butler_telemetry_adapters
local PROMPT_DELIVERY = assert(remuda._butler_prompt_delivery)
local BUILTIN_AGENT_BUILDERS = {}
for kind, builder in pairs(AGENT_BUILDERS) do BUILTIN_AGENT_BUILDERS[kind] = builder end
-- launch.lua needs the same distinction between a builtin and a test override:
-- an explicit override must win over the root's private argv seam.
remuda._butler_agent_builders_builtin = BUILTIN_AGENT_BUILDERS
if not remuda.contribute then
  local builtin_order = { { "claude", 10 }, { "codex", 20 }, { "opencode", 25 }, { "monocle", 30 } }
  for _, row in ipairs(builtin_order) do
    local kind_id, order = row[1], row[2]
    local startup = remuda._butler_agent_startup[kind_id] or {}
    local builder = AGENT_BUILDERS[kind_id]
    if builder then remuda._butler_contribute("butler.agent", kind_id, {
      order = order, executable = kind_id,
      automatic = kind_id ~= "monocle" and kind_id ~= "opencode",
      argv = function(_, spec) return builder(spec) end,
      ready = startup.ready and function(_, screen) return startup.ready(screen) end or nil,
      working = startup.working and function(_, screen) return startup.working(screen) end
        or function(_, screen) return screen:find("esc to interrupt", 1, true) ~= nil end,
      login = startup.login or (kind_id == "claude"
        and { "Please log in", "not logged in", "Authentication required", "Invalid API key", "Please run /login", "Select login method" }
        or { "Please log in", "not logged in", "Authentication required", "Sign in to continue", "Not authenticated" }),
      dialogs = startup.modals,
    }) end
  end
end
local function build_agent_argv(kind, spec)
  local builder = AGENT_BUILDERS[kind]
  if not builder then error("unknown agent kind: " .. tostring(kind), 0) end
  return builder(spec)
end
local function one_line(value)
  return (tostring(value or ""):match("^[^\r\n]*") or ""):gsub("%s+", " "):gsub("^%s+", ""):gsub("%s+$", "")
end
-- Every screen- or capture-derived diagnostic (detail, sessions, launch trace) goes through sanitize_row, an
-- allowlist with no escape/UTF-8 interpretation: row 1 only, at most its first 240 bytes. Plain printable ASCII
-- is kept (cut at 80 characters, right-trimmed); anything else becomes a fixed placeholder holding no row bytes.
local function sanitize_row(text)
  local printed, value = pcall(tostring, text == nil and "" or text)
  if not printed or type(value) ~= "string" then return "<unprintable>" end
  local head = value:sub(1, 240)
  local stop = head:find("[\r\n]")
  if stop then head = head:sub(1, stop - 1) end
  if not head:find("[^ ]") then return "<empty first row>" end
  if head:find("[^\32-\126]") then return "<first row: non-plain, " .. #head .. " bytes>" end
  head = head:sub(1, 80)
  local last = #head
  while last > 0 and head:byte(last) == 32 do last = last - 1 end
  return head:sub(1, last)
end
local screen_detail = sanitize_row
-- These are agent error rows, not arbitrary occurrences of "model" in a prompt.
local function model_rejection(screen)
  for line in (tostring(screen or "") .. "\n"):gmatch("(.-)\n") do
    local lower = line:lower():gsub("^%s+", "")
    local error_row = lower:match("^the [\"']") or lower:match("^error:")
      or lower:match("^api error:") or lower:match("^■")
    if error_row and lower:find("model", 1, true)
        and (lower:find("not supported", 1, true) or lower:find("does not exist", 1, true)
          or lower:find("model_not_found", 1, true)) then
      return sanitize_row(line)
    end
  end
end
local function readiness_timeout()
  local configured = tonumber(remuda._butler_readiness_timeout or os.getenv("REMUDA_BUTLER_READINESS_TIMEOUT"))
  if configured and configured > 0 then return configured end
  return 15
end
-- main.lua assigns startup_action_safe with the notice policy; read it late.
local startup_action_safe = config.startup_action_safe
local trust_modal_state, trust_plan, trust_path_matches, TRUST_AFFIRMATIVE, choice_modal_present
local claude_workspace_path
-- The one generic launch chooser serves Butler and every managed member. Kinds
-- are lifecycle contributions; the chooser only reads their data and callbacks.
-- Member launches must not hold the daemon image while an agent paints its
-- first prompt. This scheduler advances one candidate at a time and invokes
-- `done(name, kind, attempts, instance_id)` when a candidate is ready or the chain ends.
local function choose(candidates, opts, done)
  local attempts, index, state, schedule = {}, 0, nil, nil
  local lifecycle = remuda._butler_state or remuda._butler_compaction_state or {}
  lifecycle.active_choosers = lifecycle.active_choosers or {}
  lifecycle.next_chooser_id = (lifecycle.next_chooser_id or 0) + 1
  local chooser_id = "chooser-" .. tostring(lifecycle.next_chooser_id)
  local chooser_record = { id = chooser_id, name = opts.name }
  lifecycle.active_choosers[chooser_id] = chooser_record
  local cancelled = false
  -- With an id, a row counts only when it is that instance: the same name under another id is a replacement.
  local function alive(name, id)
    for _, row in ipairs(remuda.ls()) do
      if row.name == name and row.alive and (not id or row.instance_id == id) then return true end
    end
    return false
  end
  local function replaced(name, id)
    if not id then return false end
    local ok, rows = pcall(remuda.ls)
    for _, row in ipairs(ok and type(rows) == "table" and rows or {}) do
      if row.name == name and row.alive and row.instance_id ~= id then return true end
    end
    return false
  end
  local function callback(name, kind)
    if cancelled then return end
    if schedule then remuda.cancel(schedule); schedule = nil end
    chooser_record.ready = name ~= nil
    lifecycle.active_choosers[chooser_id] = nil
    -- Only the candidate that reached ready supplies its returned id; a live row of another id means no binding.
    local instance_id = name and state and state.name == name and state.instance_id or nil
    if replaced(name, instance_id) then instance_id = nil end
    done(name, kind, attempts, instance_id)
  end
  local by_id = {}
  for _, row in ipairs(contributions("butler.agent")) do by_id[row.id] = row.entry end
  for id, builder in pairs(remuda._butler_agent_builders or {}) do
    if not by_id[id] then
      local startup = remuda._butler_agent_startup[id] or {}
      by_id[id] = { argv = function(_, spec) return builder(spec) end,
        ready = startup.ready and function(_, screen) return startup.ready(screen) end or nil,
        login = {}, dialogs = startup.modals }
    end
  end
  local function fail_candidate(reason, detail)
    local current = state
    current.attempt.reason, current.attempt.detail = reason, detail
    -- close is name-based in core: never close a replacement that took the name.
    local ok, err = true, nil
    if not replaced(current.name, current.instance_id) then ok, err = pcall(remuda.close, current.name) end
    current.closing, current.close_error, current.close_ticks = true, ok and nil or err, 0
  end
  local register_native
  local function start_next()
    index = index + 1
    local id = candidates[index]
    if not id then callback(nil, nil); return end
    local entry = by_id[id]
    local attempt = { kind = id, reason = "unknown" }
    attempts[#attempts + 1] = attempt
    if not entry then
      attempt.reason, attempt.detail = "not_found", "agent kind is not registered"
      start_next(); return
    end
    local spec = opts.spec(id)
    local build_error
    local argv = (type(opts.argv) == "function" and opts.argv(id, spec)) or opts.argv
      or (type(entry.argv) == "function" and (function()
        local built, value = call_callback(entry.argv, spec)
        if not built then build_error = value end
        return value
      end)()) or entry.argv
      or (entry.build and entry.build(spec))
    if build_error or type(argv) == "function" then
      attempt.reason = "spawn_error"
      -- A refused spec names its reason, without the builder's file:line prefix.
      attempt.detail = one_line((tostring(build_error or "agent argv builder failed"):gsub("^[^\n]-:%d+: ", "")))
      start_next(); return
    end
    local builder_override = remuda._butler_agent_builders[id]
      and remuda._butler_agent_builders[id] ~= BUILTIN_AGENT_BUILDERS[id]
    local executable = (builder_override and argv and argv[1])
      or entry.requires or entry.executable or (argv and argv[1]) or id
    if not opts.argv then
      local found, lookup_error = system.find_command(executable)
      if not found and id == "opencode" then
        local home_ok, home = pcall(system.home)
        if home_ok and type(home) == "string" and home ~= "" then
          local suffix = system.platform() == "windows"
            and "\\.opencode\\bin\\opencode.exe" or "/.opencode/bin/opencode"
          found, lookup_error = system.find_command(home .. suffix)
        end
      end
      if not found then
        attempt.reason, attempt.detail = "not_found", lookup_error or (executable .. " not found in PATH")
        start_next(); return
      end
      if type(argv) == "table" and argv[1] == executable then argv[1] = found end
    end
    local open = opts.spawn or remuda.new
    local ok, name, instance_id = pcall(open, opts.name, argv, opts.cwd,
      opts.env(id, spec), { remote_input_disabled = opts.remote_input_disabled == true })
    if not ok then
      attempt.reason, attempt.detail = "spawn_error", one_line(name)
      start_next(); return
    end
    if type(instance_id) ~= "string" or instance_id == "" then instance_id = nil end
    -- An old daemon ignores the launch field and still answers success. Check
    -- the listing before claiming the new instance is protected.
    if opts.remote_input_disabled == true and instance_id then
      local function protected()
        local session_api = type(remuda.session) == "table" and remuda.session or nil
        local rows = session_api and session_api.list and session_api.list() or remuda.ls()
        for _, candidate in ipairs(rows or {}) do
          if candidate.name == name then
            return candidate.instance_id == instance_id and candidate.remote_input_disabled == true
          end
        end
        return false
      end
      local checked = protected()
      -- A hosted launch or an old daemon may not carry the flag in its listing.
      -- One exact-instance setter retry recovers the supported path; if it still
      -- fails, report degraded and keep the sender gate closed.
      local session_api = type(remuda.session) == "table" and remuda.session or nil
      if not checked and type(session_api and session_api.remote_input) == "function" then
        pcall(session_api.remote_input, name, instance_id, false)
        checked = protected()
      end
      bus.remote_input_unprotected = bus.remote_input_unprotected or {}
      if checked then
        bus.remote_input_unprotected[name] = nil
      else
        bus.remote_input_unprotected[name] = true
        local trace = remuda._butler_session_trace or _G._butler_session_trace
        if trace then pcall(trace, "leader_protection", name .. ": launch flag not visible") end
      end
    end
    attempt.instance_id = instance_id
    state = { id = id, entry = entry, attempt = attempt, name = name,
      instance_id = instance_id,
      started = os.time(), timeout = opts.timeout or readiness_timeout(),
      handled = {}, last_screen = "<empty first row>", last_screen_blank = true, dialog_seen = nil }
    local test_builder = remuda._butler_agent_builders[id]
      and remuda._butler_agent_builders[id] ~= BUILTIN_AGENT_BUILDERS[id]
    local force_test_probe = type(remuda._butler_test_force_launch_probe) == "table"
      and remuda._butler_test_force_launch_probe[opts.name] == true
    if not opts.recovering and (opts.skip_probe or (test_builder and not force_test_probe)) then
      attempt.reason, attempt.session = "ready", name
      callback(name, id)
      state = nil
      return
    end
    -- A native candidate is registered as soon as the core owns the exact
    -- live instance. Transport/binding publication is handled by native
    -- availability (a typed binding_missing), and the first task is already
    -- durable mail. Never wait for a composer, screen or startup modal.
    if not opts.composer_ready and type(spec) == "table" and type(spec.native) == "table"
        and spec.native.mode == "native" then
      state.native_pending = true
      state.native_spec = spec.native
      if register_native then register_native() end
    end
  end
  register_native = function()
    if not state or not state.native_pending then return false end
    if not (state.instance_id and alive(state.name, state.instance_id)) then return false end
    if opts.resume_ready and not opts.resume_ready(state.native_spec, state.name, state.instance_id) then
      return false
    end
    state.attempt.reason, state.attempt.session = "native_transport_pending", state.name
    local registered_name, registered_kind = state.name, state.id
    callback(registered_name, registered_kind)
    state = nil
    return true
  end
  local function tick()
    if not state then return end
    if state.closing then
      state.close_ticks = state.close_ticks + 1
      if not alive(state.name, state.instance_id) then
        state = nil; start_next()
      elseif state.close_ticks >= 10 then
        state.attempt.reason = "spawn_error"
        state.attempt.detail = (state.attempt.detail or "") .. "; failed to kill failed session"
          .. (state.close_error and (": " .. tostring(state.close_error)) or "")
        callback(nil, nil)
      end
      return
    end
    if register_native() then return end
    if not alive(state.name, state.instance_id) then fail_candidate("exited", "session exited before prompt became ready"); return end
    if opts.resume_ready and state.native_pending then
      if os.time() - state.started >= state.timeout then
        fail_candidate("spawn_error", "provider did not verify the saved conversation")
      end
      return
    end
    local captured, screen = pcall(remuda.capture, state.name)
    if not captured then
      state.last_capture_error = sanitize_row(screen)
      screen = ""
    end
    screen = tostring(screen or ""):gsub("\r\n", "\n"):gsub("\r", "\n")
    state.last_screen = screen_detail(screen)
    state.last_screen_blank = screen:find("%S") == nil
    local entry, id = state.entry, state.id
    local rejected = model_rejection(screen)
    if rejected then fail_candidate("model_rejected", rejected); return end
    -- Authentication screens can still contain a prompt glyph; classify
    -- login before readiness so expired credentials never look usable.
    for _, pattern in ipairs(entry.login or {}) do
      if screen:find(pattern, 1, true) then fail_candidate("login", screen_detail(screen)); return end
    end
    local ready = false
    if entry.ready then local tested, matched = call_callback(entry.ready, screen); ready = tested and not not matched end
    local startup = remuda._butler_agent_startup[id] or {}
    if not ready and startup.ready then local tested, matched = pcall(startup.ready, screen); ready = tested and not not matched end
    if not ready and remuda._butler_prompt_is_empty then
      local tested, decision = pcall(remuda._butler_prompt_is_empty, id, screen); ready = tested and decision == "EMPTY"
    end
    -- OpenCode has a structural composer parser; a bare trailing glyph is not
    -- composer evidence and must not bypass its readiness grammar.
    if not ready and id ~= "opencode"
        and (screen:match("\n%s*❯%s*$") or screen:match("\n%s*>%s*$") or screen:match("\n%s*›%s*$")) then
      ready = true
    end
    local dialogs = type(entry.dialogs) == "function" and select(2, call_callback(entry.dialogs)) or entry.dialogs or {}
    -- A titled modal can paint the idle composer beneath it: never ready while it is up.
    for _, dialog in ipairs(dialogs) do
      if ready and dialog.title and choice_modal_present(dialog, screen) then ready = false end
    end
    if ready and opts.composer_ready then ready = opts.composer_ready() end
    if ready then state.attempt.reason, state.attempt.session = "ready", state.name; callback(state.name, id); return end
    local known = false
    -- Detect + defer only, BEFORE any handler (trust included) can send a key.
    state.deferred_by_fragment = nil
    for _, dialog in ipairs(dialogs) do
      if dialog.title and choice_modal_present(dialog, screen) then
        known, state.dialog_seen, state.deferred_by_fragment = true, dialog.title, true
      end
    end
    for dialog_index, dialog in ipairs(known and {} or dialogs) do
      local lower_screen = screen:lower()
      local trust_state = dialog.trust and trust_modal_state(dialog, screen) or nil
      -- Topic and eligible launches must show the launch cwd; an unreadable path fails closed.
      local workspace_matches_launch = dialog.trust and (not (opts.trust_path_gate or opts.trust_eligible)
        or trust_path_matches(dialog, screen, opts.cwd, opts.trust_real_cwd))
      local matched = dialog.trust and trust_state ~= "absent"
        or (dialog.match and lower_screen:find(dialog.match:lower(), 1, true))
      if matched then
        known, state.dialog_seen = true, dialog.match
        if dialog.trust then
          if state.trust_screen == screen then state.trust_ticks = (state.trust_ticks or 0) + 1
          else state.trust_screen, state.trust_ticks = screen, 1 end
          if state.trust_ticks < 2 then break end
          local may_answer = opts.auto_trust or opts.trust_eligible
          if trust_state == "pending" and may_answer then break end
          local trust_grant_available = opts.trust_eligible
            or (bus.trusted_launch_dirs and bus.trusted_launch_dirs[opts.cwd] == true)
            or state.handled[dialog_index] == "selection_pending"
          local may_auto_trust = may_answer and trust_grant_available and startup_action_safe
            and startup_action_safe(state.name) and workspace_matches_launch
          local function trace_press(what, result)
            local trace = remuda._butler_session_trace or _G._butler_session_trace
            if trace then pcall(trace, "trust_press", state.name .. " agent=" .. tostring(state.id)
              .. " cwd=" .. tostring(opts.cwd) .. " option=" .. what .. " result=" .. result) end
          end
          if may_auto_trust and trust_state == "safe" and not state.handled[dialog_index] then
            -- Move the marker onto the affirmative option by its text, then
            -- verify on a fresh capture before confirming on a later tick.
            local plan = trust_plan(dialog, screen)
            state.trust_moves = (state.trust_moves or 0) + 1
            if plan and state.trust_moves <= 3 then
              local moved = true
              for _, key in ipairs(plan.moves) do
                local ok, result = pcall(remuda.key, state.name, key)
                if not ok or result == false then moved = false end
              end
              local captured, selected_screen = pcall(remuda.capture, state.name)
              selected_screen = captured and tostring(selected_screen or ""):gsub("\r\n", "\n"):gsub("\r", "\n") or ""
              local verified = moved and trust_modal_state(dialog, selected_screen) == "safe_selected"
              trace_press(plan.label, verified and "selected" or "selection_unverified")
              if verified then
                state.handled[dialog_index] = "selection_pending"
                state.attempt.trust_selection_moved = true
                state.trust_screen, state.trust_ticks = selected_screen, 1
              end
              break
            end
          elseif may_auto_trust and trust_state == "safe_selected"
              and (not state.handled[dialog_index] or state.handled[dialog_index] == "selection_pending") then
            local ok, result = pcall(remuda.key, state.name, "RET")
            local pressed = ok and result ~= false
            trace_press(TRUST_AFFIRMATIVE[dialog.trust], pressed and "confirmed" or "key_failed")
            if pressed then
              state.handled[dialog_index] = "confirmed"
              state.attempt.trust_answered = true
              if bus.trusted_launch_dirs then bus.trusted_launch_dirs[opts.cwd] = nil end
            end
            break
          end
          state.attempt.reason, state.attempt.session =
            "waiting_for_human_trust (Next: review the folder and approve it in the member session)", state.name
          state.attempt.trust_path = opts.cwd
          callback(state.name, id)
          return
        end
        -- Codex's update is an actionable startup state. Hand it to the
        -- member launch flow, which owns the shared update lock and relaunch.
        if dialog.update then
          state.attempt.reason, state.attempt.session = "startup_dialog", state.name
          callback(state.name, id)
          return
        end
        if not state.handled[dialog_index] then
          state.handled[dialog_index] = true
          for _, key in ipairs(dialog.keys or {}) do pcall(remuda.key, state.name, key) end
        end
        break
      elseif dialog.pending_match and lower_screen:find(dialog.pending_match:lower(), 1, true) then
        -- Claude paints the trust explanation before the selectable options.
        -- Keep polling that known startup state until its affirmative option
        -- is visible; the broad unknown-dialog check below would otherwise
        -- reject the partial frame before the label handler can run.
        known, state.dialog_seen = true, dialog.pending_match
        break
      end
    end
    if known then
      state.unknown_dialog_screen, state.unknown_dialog_since = nil, nil
    else
      local lower = screen:lower()
      local suspicious = lower:find("trust", 1, true) or lower:find("continue", 1, true)
        or lower:find("press enter", 1, true) or lower:find("select an option", 1, true)
        or lower:find("terms of service", 1, true) or lower:find("confirm", 1, true)
      if suspicious then
        if state.unknown_dialog_screen ~= screen then
          state.unknown_dialog_screen, state.unknown_dialog_since = screen, os.time()
        elseif os.time() - state.unknown_dialog_since >= 2 then
          fail_candidate("dialog", screen_detail(screen)); return
        end
      else
        state.unknown_dialog_screen, state.unknown_dialog_since = nil, nil
      end
    end
    if os.time() - state.started >= state.timeout then
      if state.last_screen_blank and not state.dialog_seen and not state.unknown_dialog_screen then
        state.attempt.reason, state.attempt.session = "ready_unverified", state.name
        state.attempt.detail = "session remained alive but screen was blank at readiness timeout"
          .. (state.last_capture_error and ("; last capture error: " .. state.last_capture_error) or "")
        callback(state.name, state.id)
        return
      end
      local prefix = state.dialog_seen and ((state.deferred_by_fragment and "deferred, never answered (Teach modal on screen): "
        or "dialog remained after its handler: ") .. state.dialog_seen .. "; ") or ""
      local capture_error = state.last_capture_error and ("; last capture error: " .. state.last_capture_error) or ""
      fail_candidate(state.dialog_seen and "dialog" or "timeout", prefix
        .. "readiness prompt not observed within " .. tostring(state.timeout)
        .. " seconds; last screen: " .. state.last_screen
        .. capture_error)
    end
  end
  schedule = remuda.schedule({ every = 0.2, run = function()
    local ok, err = pcall(tick)
    if not ok then
      if state and state.name then fail_candidate("spawn_error", sanitize_row(err))
      else callback(nil, nil) end
    end
  end })
  chooser_record.schedule = schedule
  chooser_record.cancel = function()
    if cancelled then return end
    cancelled = true
    if schedule then pcall(remuda.cancel, schedule); schedule = nil end
    if state and not chooser_record.ready then
      local name = state.name
      if name and alive(name, state.instance_id) then pcall(remuda.close, name) end
      state = nil
    end
    if opts.name == "butler" then
      remuda._butler_launching, remuda._butler_start_pending = nil, nil
      remuda._butler_selected_agent = nil
    end
    lifecycle.active_choosers[chooser_id] = nil
  end
  start_next()
  return attempts
end
-- Is the row NAME still alive AND the instance the spawn returned? (An ls failure counts as not alive.)
local function instance_live(name, id)
  local ok, rows = pcall(remuda.ls)
  for _, row in ipairs(ok and type(rows) == "table" and rows or {}) do
    if row.name == name and row.alive and row.instance_id == id then return true end
  end
  return false
end
remuda._butler_choose = choose
remuda._butler_choose_async = choose
function remuda._butler_cancel_active_choosers(lifecycle)
  lifecycle = lifecycle or remuda._butler_state or remuda._butler_compaction_state
  local active = lifecycle and lifecycle.active_choosers or {}
  local pending = {}
  for id, record in pairs(active) do pending[#pending + 1] = { id = id, record = record } end
  for _, item in ipairs(pending) do
    if item.record.cancel then pcall(item.record.cancel) else active[item.id] = nil end
  end
end
local function configured_agent_order()
  if remuda._butler_candidate_order then return remuda._butler_candidate_order end
  local raw = os.getenv("REMUDA_BUTLER_AGENT_ORDER")
  if raw and raw ~= "" then
    local order = {}
    for kind in raw:gmatch("[^,%s]+") do order[#order + 1] = kind end
    if #order > 0 then return order end
  end
  local rows = contributions("butler.agent")
  table.sort(rows, function(a, b)
    local ao = tonumber(a.order or (a.entry and a.entry.order)) or 0
    local bo = tonumber(b.order or (b.entry and b.entry.order)) or 0
    if ao ~= bo then return ao < bo end
    return a.id < b.id
  end)
  local order = {}
  for _, row in ipairs(rows) do
    local entry = row.entry or row
    if entry.automatic ~= false then order[#order + 1] = row.id end
  end
  if #order == 0 then return { "claude", "codex" } end
  return order
end
remuda._butler_configured_agent_order = configured_agent_order
local function readiness_chain_budget()
  -- Include time for the ordered candidates plus room for the scheduler to
  -- notice each timeout and close a failed session before advancing.
  return math.ceil(#configured_agent_order() * readiness_timeout() + 15)
end
local function setup_telemetry(kind, spec)
  local adapter = TELEMETRY_ADAPTERS[kind]
  return adapter and adapter.setup and adapter.setup(spec) or {}
end
-- A member's AGENTS.md and prompt are `butler.guidance` sections joined in
-- order, so an extension adds its own section (hook-design §4.2).
if not remuda.contribute then
remuda._butler_contribute("butler.guidance", "header", { order = 10,
  agents_md = function(ctx)
    return [[# Butler team member

You are a Butler team member. Your leader is ]] .. ctx.parent .. [[. Work on the
task sent to this terminal. Your Butler identity is already in
`REMUDA_BUTLER_AGENT_ID`, and your leader is in `REMUDA_BUTLER_LEADER_ID`.
Start by running `remuda butler inbox` to read your welcome message.

## Milestones

At the start of a task, set a self-targeted milestone reminder:

```
remuda butler schedule add milestone "<M> <H> * * *" \
  "Milestone: re-check the task and its definition of done, re-check the approach, align the team; set the next --once reminder if the work continues; report only new evidence, a decision, a change or a blocker" --once
```

Use 20-30 minutes for fast work and one hour for normal work. When it fires,
remind yourself of the task and its definition of done, re-check whether the
current approach is still the shortest safe path, confirm your members are
aligned, and set the next reminder if the work continues. Butler removes a
delivered `--once` reminder and frees its name for the next slot. The reminder
is for that self-check, not a duty to report to a human every time; if a risky
path goes beyond your remit, use your judgment and
escalate to your leader or the team. Report to your leader or the owner when you
have new evidence, a decision, a change, or a specific blocker; never send
repetitive empty reports.

## Memory

Keep useful notes under `docs/`. Put stable, reusable facts and decisions in
`docs/concepts/`; put dated events, progress, and context that may expire in
`docs/journal/YYYY-MM-DD.md`. Keep source files concise: each concepts file and
daily note must stay at or below 5,000 characters. Use at most 50 concepts
files; when full, delete low-value material, consolidate or compress existing
notes, or decline lower-priority material.

Summarize daily notes older than two ISO weeks into
`docs/journal/YYYY-Www.md` (use the correct ISO week year and week number), then
gzip the summarized daily files under `docs/journal/archive/`. These are
manual file practices; do not assume a process performs them automatically.

]]
  end,
  prompt = function()
    return "You are a Butler team member. Start by running `remuda butler inbox` to read "
      .. "your welcome message, then read AGENTS.md in your working directory. "
      .. "Set a self-targeted milestone reminder at task start (20-30 minutes for fast work, "
      .. "1 hour for normal work), use it to re-check the task and approach and align your "
      .. "members. A delivered `--once` item frees its name for the next reminder. "
      .. "Report only new evidence, decisions, changes or blockers. "
  end })
remuda._butler_contribute("butler.guidance", "cli", { order = 20,
  agents_md = function()
    return [[Use Butler's CLI for communication:

- `remuda butler inbox` reads your own queued messages.
- `remuda butler send MEMBER "MESSAGE"` sends a message; your sender is inferred.
- For long bodies, write the text to a file inside your working directory and use `remuda butler send MEMBER --file "$PWD/path"`, or pipe it: `cat <<'EOF' | remuda butler send MEMBER -`.
- `send-to-leader` and `reply MESSAGE_ID` accept `-` and `--file "$PWD/path"` too.
- Message bodies are limited to 64 KiB; short quoted messages can stay positional.
- `remuda butler send-to-leader RESULT...` reports a completed work loop.
- `remuda butler sessions` shows the household.
- `remuda butler reply MESSAGE-ID -` (or `--file PATH`) answers a message in its thread; for Matrix mail it keeps the room and thread (prefer this over send when answering); answers to Matrix mail ALWAYS use this, never `remuda butler matrix send`.
- `remuda butler forward MESSAGE-ID MEMBER [NOTE]` passes a message on with an optional note
- Run `remuda butler ...` exactly as shown. Do not prefix it with REMUDA_NO_UPDATE_CHECK=1 or other VAR=value assignments: managed sessions never print the update banner, and a leading assignment can stop an allow rule such as Bash(remuda butler *) from matching.

]]
  end,
  prompt = function()
    return "Use `remuda butler inbox`, `remuda butler send MEMBER \"MESSAGE\"`, and "
      .. "`remuda butler send-to-leader RESULT...` for coordination; answer mail with "
      .. "`remuda butler reply MESSAGE-ID -` (or `--file PATH`). Long bodies use "
      .. 'stdin (`-`) or `--file "$PWD/path"`; message bodies are limited to 64 KiB. '
  end })
remuda._butler_contribute("butler.guidance", "schedule", { order = 22,
  agents_md = function()
    return [[Use Butler's persistent schedule for recurring checks or delayed follow-ups
that should survive a Claude/Codex/OpenCode/Monocle session or harness change.
First check `remuda butler schedule list`. A schedule sends its fixed text as
timed mail; it does not run a shell command or CI job by itself. Read the mail
and perform the check it describes.

Schedules repeat. You can add one for your own session and remove the schedules
created by your current Butler identity:

`remuda butler schedule add NAME "*/20 * * * *" "Check CI and report its status."`

Your session is the target and the command itself is the confirmation. Adding
one starts standing mail from the reserved sender `schedule` at every due time,
also after restarts, until you remove it with `remuda butler schedule rm NAME`.
Ask the owner to add or remove a schedule for another session, or to manage
schedules from the terminal; there the add asks for confirmation and
`--to SESSION` names the target.

The schedule has five fields in the machine's local time: the minute is `N` or
`*/N` (steps 5, 6, 10, 12, 15, 20 or 30), the hour is `N` or `*`, then `* * *`.
This is not a one-shot timer or a general cron runner. Schedules can be skipped
if the target session is absent or still has unread mail from the previous
firing.

]]
  end })
-- #201: one section for every kind, since a member's kind can fall back.
remuda._butler_contribute("butler.guidance", "codex", { order = 25,
  agents_md = function()
    return [[Codex members: use the MCP `butler_*` tools first (`butler_inbox`,
`butler_send`, `butler_reply`, `butler_send_to_leader`, `butler_forward`,
`butler_sessions`; `matrix_download` and `matrix_upload` for Matrix files). The
`remuda butler` CLI fails inside the Codex sandbox by
design (`Operation not permitted`). If you must use the CLI and get that error,
re-run the command requesting escalated permissions.

]]
  end })
remuda._butler_contribute("butler.guidance", "opencode", { order = 26,
  agents_md = function()
    return [[OpenCode members: use the Butler MCP `butler_*` tools for coordination
and mailbox work. The Butler MCP server is configured for this member; first run
`remuda butler inbox` to read the task and recent mail.

]]
  end })
remuda._butler_contribute("butler.guidance", "old-core", { order = 30,
  agents_md = function()
    return [[CLI identity comes from the daemon's caller session, never environment variables.
If Butler cannot identify the caller, run from a registered Butler session or
upgrade Remuda core. Older cores without caller fields refuse CLI member actions;
use the MCP `butler_*` tools with the session's configured capability instead.
Caller attribution is advisory within one user account, not an isolation boundary.

]]
  end })
remuda._butler_contribute("butler.guidance", "delegation", { order = 40,
  agents_md = function()
    return [[You may create a Remuda-managed child team with `remuda butler topic delegate
NAME TASK...` when useful. Internal agent subagents are separate from Butler
team members. `remuda butler send --from FROM TO MESSAGE...` is an operator form, not
the normal way for a member to communicate.

## Delegation: STICC

When directing a member, explain the assignment using STICC, scaled to the task:

- **Situation:** the relevant context and current state.
- **Task:** the concrete work and expected deliverable.
- **Intent:** the objective and why it matters.
- **Concern:** constraints, risks, and known uncertainties.
- **Calibrate:** ask the member to confirm their understanding, raise concerns,
  and report progress or results so the plan can be adjusted.

Give enough context for independent action without unnecessary ceremony. If you
direct your own members, use STICC and tell them to propagate it.

### 5W1H as a planning aid

STICC frames a delegation. When the task is broad or ambiguous, use 5W1H inside it:

- **What:** the concrete deliverable and the done test.
- **Why:** the objective and the decision it supports.
- **Who:** the owner, requester, recipients, and who must approve.
- **When:** the deadline, ETA, and checkpoints.
- **Where:** the repo, path, environment, and where the result goes.
- **How:** the approach, constraints, and verification.

This is an optional thinking aid, not a required message format. Do not pad a
short or sensitive task with ceremony; ask only the questions that change the work.

### ETA and self-reminder

When you accept a delegated task, estimate a rough ETA before you start and state
it in your first progress note. If the work will likely take more than about 15
minutes or has an external wait, add a reminder to your own session at the ETA:

```
remuda butler schedule add eta-check "<M> <H> * * *" \
  "ETA reached: check for new evidence and report progress to your leader or the owner" --once
```

Use a short unique name in place of `eta-check`. This is a self-targeted reminder:
do not pass `--to`. With `--once` it delivers at the next matching time and then
removes itself. Until it delivers, it retries if your session is absent or its
previous mail is unread. It is still a minute/hour slot, not an absolute deadline:
use it only when the next matching minute/hour is within 24 hours, and pick the
next future minute (the current minute waits for the next day). For a longer ETA
use a nearer checkpoint or state the date in your report. Replace the pending
reminder if the ETA moves. Skip it for short, sensitive, or no-report tasks;
state the ETA in the first report instead. Only your
own session is in scope; ask the owner for another session. This ETA reminder
is a separate deadline check from the milestone self-check; neither requires
reporting to a human at every firing.

]]
  end,
  prompt = function()
    return "When you direct your own members, explain the assignment using STICC "
      .. "(Situation, Task, Intent, Concern, Calibrate) and tell them to propagate it. "
      .. "Use 5W1H as an optional planning aid when a task is broad. When you accept a "
      .. "task, estimate an ETA and, for work over about 15 minutes, add a self-targeted "
      .. "`remuda butler schedule` reminder. "
  end })
remuda._butler_contribute("butler.guidance", "prepared-text", { order = 60,
  agents_md = function()
    return [[

## Prepared text for owner approval

Use the `butler_request_text_approval` MCP tool or
`remuda butler request-text-approval SESSION -` with the exact text on
stdin to register up to 8 KiB of normalized text for the owner to review in
Matrix (the old `butler_approve_text` / `approve-text` names still work as
aliases).
Registration needs live Matrix sync. The
allowlisted owner approves or denies the posted request by reply or reaction;
the terminal `remuda butler approve` does not approve prepared text. Register
only the intended content and target, explain its purpose to the owner, and
never treat a request as approval. The post shows the request's expiry (default
30 minutes; the owner can configure `approval_ttl_minutes`). On approval Butler
checks the target session and attempts to type the stored, normalized text
once. `typed (seen)` is a screen observation, not proof that the agent acted;
an uncertain outcome requires inspection before a new request.
]]
  end })
remuda._butler_contribute("butler.guidance", "leader", { order = 90,
  prompt = function(ctx) return "Your leader is " .. ctx.parent .. "." end })
remuda._butler_contribute("butler.permission", "cli", { order = 10,
  rules = function(ctx) return remuda._butler_permissions.builtin(ctx) end })
end
local function guidance(part, parent)
  local out = {}
  for _, item in ipairs(contributions("butler.guidance")) do
    local render = item.entry[part]
    if render then out[#out + 1] = render({ parent = parent }) or "" end
  end
  return table.concat(out)
end
local function team_member_guidance(parent) return guidance("agents_md", parent) end
local function team_member_prompt(parent) return guidance("prompt", parent) end
local function write_agent_guidance(root, text, replace)
  local path = root .. "/AGENTS.md"
  if not replace and file_exists(path) then return end
  -- Only when the text differs: launch_butler calls this on every reconcile tick.
  -- No symlink check (it would run a process on that tick): the directory is the
  -- mod's own. An AGENTS.md that is a link is read through, and when the text
  -- differs the atomic writer replaces the link with a plain file.
  assert(remuda._butler_permissions.write_if_changed(path, text, config.fs))
end
-- A member's managed blocks (#535): the user guidance layers, then its
-- Butler-owned memory. A block that cannot be made is left out: a launch never
-- fails over guidance.
local function member_guidance_blocks(name, parent)
  local blocks = {}
  if remuda._butler_guidance_block then
    local ok, block = pcall(remuda._butler_guidance_block, name, team_member_guidance(parent))
    if ok and block then blocks[#blocks + 1] = block end
  end
  if remuda._butler_memory_block then
    local ok, block = pcall(remuda._butler_memory_block, name)
    if ok and block then blocks[#blocks + 1] = block end
  end
  return blocks
end
-- The blocks' text for the welcome mail.
local function guidance_text(blocks)
  local out = {}
  for _, block in ipairs(blocks or {}) do out[#out + 1] = "\n" .. block.body end
  return table.concat(out)
end
-- Writes the blocks into ROOT/AGENTS.md. With `only_if_present` it refreshes
-- them only where Butler wrote one of them before, and leaves any other
-- AGENTS.md (a user's own project) untouched.
local function write_guidance_layers(root, blocks, only_if_present)
  if not (root and blocks and #blocks > 0) then return end
  local path = root .. "/AGENTS.md"
  if only_if_present then
    local text, ours = config.fs.read(path), false
    for _, block in ipairs(blocks) do
      if text and text:find("<!-- BEGIN remuda-butler:managed id=" .. block.id .. " -->", 1, true) then ours = true end
    end
    if not ours then return end
  end
  pcall(remuda._butler_guidance_blocks.sync, path, blocks, config.fs)
end
local _butler_session_trace -- defined below; the task poke fires later
local function option_number(screen, matches)
  -- Parse the visible chooser ourselves. Core versions that strip a UTF-8
  -- selection glyph as a byte-class can leave stray bytes before its label.
  local found
  for line in (tostring(screen or "") .. "\n"):gmatch("(.-)\n") do
    line = line:gsub("^%s*", "")
    for _, marker in ipairs({ "│", "┃", "❯", "›", ">" }) do
      if line:sub(1, #marker) == marker then
        line = line:sub(#marker + 1):gsub("^%s*", "")
        break
      end
    end
    local number, label = line:match("^%s*(%d+)[%.)]%s*(.-)%s*$")
    if number and matches(label) then
      if found then return nil end
      found = number
    end
  end
  return found
end
local function codex_update_version(screen)
  local from, to = tostring(screen or ""):match("(%d+%.%d+%.%d+)%s*→%s*(%d+%.%d+%.%d+)")
  if from and to then return from .. "->" .. to end
end
local function skip_option_number(screen)
  local number = option_number(screen, function(label) return label:lower() == "skip" end)
  if number then return number end
  number = option_number(screen, function(label)
    local lower = label:lower()
    return lower:sub(1, 5) == "skip " and lower ~= "skip until next version"
  end)
  if number then return number end
  return option_number(screen, function(label) return label:lower() == "skip until next version" end)
end
local function startup_modal_timeout_seconds()
  return tonumber(remuda._butler_modal_timeout or remuda._butler_modal_attempts or remuda._butler_task_poke_attempts) or 60
end
-- The path under the LAST header (a stale earlier block never supplies it); a
-- header with no path after it yields nil.
claude_workspace_path = function(screen)
  local in_header, found = false, nil
  for line in (tostring(screen or "") .. "\n"):gmatch("(.-)\n") do
    local trimmed = line:gsub("^%s+", ""):gsub("%s+$", "")
    if in_header and (trimmed:match("^/") or trimmed:match("^%a:[/\\]")) then
      found, in_header = trimmed, false
    end
    if trimmed == "Accessing workspace:" then in_header, found = true, nil end
  end
  return found
end
-- Codex: the same bottom window the options and title are read from.
local function codex_workspace_path(screen)
  local in_header, found = false, nil
  for _, line in ipairs(bottom_screen_lines(screen, 12)) do
    local trimmed = line:gsub("^%s+", ""):gsub("%s+$", "")
    if in_header and trimmed ~= "" then
      found, in_header = trimmed:match("^/") and trimmed or nil, false
    end
    if trimmed == "Folder access" then in_header, found = true, nil end
  end
  return found
end
-- The affirmative option of each agent's trust dialog, matched as exact text.
TRUST_AFFIRMATIVE = { claude = "Yes, I trust this folder", codex = "Trust and continue" }
-- The option block of a trust dialog: the contiguous non-blank lines around
-- its one selection marker, as labels (numbering and marker stripped).
local function trust_options(lines)
  local marked
  for index, line in ipairs(lines) do
    local trimmed = line:gsub("^%s+", "")
    if trimmed:sub(1, #"❯") == "❯" or trimmed:sub(1, #"›") == "›" then
      if marked then return nil end
      marked = index
    end
  end
  if not marked then return nil end
  local first, last = marked, marked
  while first > 1 and lines[first - 1]:find("%S") and not lines[first - 1]:find("─", 1, true) do first = first - 1 end
  while last < #lines and lines[last + 1]:find("%S") and not lines[last + 1]:find("─", 1, true) do last = last + 1 end
  local labels = {}
  for index = first, last do
    local trimmed = lines[index]:gsub("^%s+", ""):gsub("^❯%s*", ""):gsub("^›%s*", "")
    labels[#labels + 1] = trimmed:gsub("^%d+[%.)]%s*", ""):gsub("%s+$", "")
  end
  if #labels < 2 or #labels > 4 then return nil end
  return labels, marked - first + 1
end
-- Select the affirmative option by its TEXT: {moves, selected, label}, or nil
-- (with the reason) when no option matches exactly once or the structure is
-- unexpected. Never a digit: moves are arrow keys from the current marker.
trust_plan = function(modal, screen)
  local affirmative = TRUST_AFFIRMATIVE[modal.trust]
  if not affirmative then return nil, "unknown agent" end
  local lines = {}
  for line in (tostring(screen or "") .. "\n"):gmatch("(.-)\n") do lines[#lines + 1] = line end
  if modal.trust == "codex" then lines = bottom_screen_lines(screen, 12) end
  local labels, current = trust_options(lines)
  if not labels then return nil, "unexpected structure" end
  local target
  for index, label in ipairs(labels) do
    if label == affirmative then
      if target then return nil, "ambiguous option" end
      target = index
    end
  end
  if not target then return nil, "no exact match" end
  local moves = {}
  for _ = 1, math.abs(target - current) do moves[#moves + 1] = target > current and "<down>" or "<up>" end
  return { moves = moves, selected = target == current, label = affirmative }
end
local function trust_displayed_path(modal, screen)
  if modal.trust == "claude" then return claude_workspace_path(screen) end
  if modal.trust == "codex" then return codex_workspace_path(screen) end
end
-- The shown workspace path must be the launch cwd (or its realpath); an
-- unreadable path fails closed.
trust_path_matches = function(modal, screen, cwd, real)
  local function norm(path) return (tostring(path or ""):gsub("/+$", "")) end
  local shown = norm(trust_displayed_path(modal, screen))
  return shown ~= "" and (shown == norm(cwd) or (real ~= nil and shown == norm(real)))
end
trust_modal_state = function(modal, screen)
  local lower = tostring(screen or ""):lower()
  if modal.trust == "claude" then
    if not lower:find("accessing workspace:", 1, true) then
      if lower:find("quick safety check:", 1, true) then return "pending" end
      return "absent"
    end
  elseif modal.trust == "codex" then
    if not table.concat(bottom_screen_lines(screen, 12), "\n"):lower():find("trust this folder?", 1, true) then
      return "absent"
    end
  else
    return "human"
  end
  local plan = trust_plan(modal, screen)
  if not plan then
    -- The explanation painted before any option is a partial frame, not a mismatch.
    if modal.trust == "claude" and lower:find("quick safety check:", 1, true)
        and not screen:find("❯", 1, true) and not screen:find("›", 1, true) then
      return "pending"
    end
    return "human"
  end
  return plan.selected and "safe_selected" or "safe"
end
-- A titled choice modal (Claude "Teach auto mode ..."): launch only detects it and defers;
-- dialogs.lua answers it "Not now" (claude_teach_auto_mode) once the member is registered.
-- Quoted, drafted, partial or wrapped title text counts, so first-task delivery defers. Text is lowercased with punctuation/whitespace/borders
-- collapsed so a wrapped title still matches. The title alone suffices; option text counts
-- only with the title or the context phrase in the same capture (lone "Not now" is not it).
local function fold(text) return " " .. tostring(text):lower():gsub("[^%w]+", " ") .. " " end
choice_modal_present = function(modal, screen)
  local folded = fold(screen)
  if folded:find(fold(modal.title), 1, true) then return true end
  if not folded:find(fold(modal.context), 1, true) then return false end
  for _, option in ipairs(modal.options) do
    if folded:find(fold(option), 1, true) then return true end
  end
  return false
end
local function startup_modal(startup, screen)
  local lower = tostring(screen or ""):lower()
  for _, modal in ipairs(startup.modals or {}) do
    if modal.title then
      if choice_modal_present(modal, screen) then return modal end
    elseif modal.trust then
      if trust_modal_state(modal, screen) ~= "absent" then return modal end
    elseif modal.match and lower:find(modal.match:lower(), 1, true) then
      return modal
    elseif modal.pending_match and lower:find(modal.pending_match:lower(), 1, true) then
      return modal
    end
  end
end
local function known_startup_modal(startup, screen)
  if startup_modal(startup, screen) then return true end
  local lower = tostring(screen or ""):lower()
  return lower:find("updating codex", 1, true) ~= nil
    or lower:find("installing codex update", 1, true) ~= nil
end
local function codex_update_complete(screen)
  local lower = tostring(screen or ""):lower()
  return lower:find("update complete", 1, true) ~= nil
    or lower:find("update successful", 1, true) ~= nil
    or lower:find("update ran successfully", 1, true) ~= nil
    or lower:find("codex was updated", 1, true) ~= nil
    or lower:find("codex has been updated", 1, true) ~= nil
    or lower:find("restarting codex", 1, true) ~= nil
end
local function capture_update_evidence(session, screen)
  local evidence = tostring(screen or "")
  -- Some hosts may expose scrollback separately; core 355e8b2 only exposes
  -- the current screen through remuda.capture.
  if type(remuda.capture_scrollback) == "function" then
    local ok, scrollback = pcall(remuda.capture_scrollback, session)
    if ok and scrollback then
      if type(scrollback) == "table" then
        local rows = {}
        for _, row in ipairs(scrollback) do rows[#rows + 1] = tostring(row) end
        evidence = table.concat(rows, "\n") .. "\n" .. evidence
      else
        evidence = tostring(scrollback) .. "\n" .. evidence
      end
    end
  end
  return evidence
end

-- Whether this Butler may answer the trust dialog of a session it launched in
-- `cwd`: a normalized absolute real directory that is not a broad or Butler
-- root, and is under project_home or is a linked git worktree of a repo under
-- project_home. `env` carries realpath, home, project_home, protected (roots
-- that may not be the cwd), read_file and is_dir so tests need no syscalls.
-- Returns true, or false plus the refusal reason.
local function trust_eligible(cwd, env)
  local function under(path, root) return path ~= root and path:sub(1, #root + 1) == root .. "/" end
  if type(cwd) ~= "string" or cwd:sub(1, 1) ~= "/" or cwd:find("%c") then return false, "not absolute" end
  if cwd ~= "/" and (cwd:sub(-1) == "/" or cwd:find("//", 1, true) or cwd:find("/%./") or cwd:find("/%.%./")
      or cwd:match("/%.$") or cwd:match("/%.%.$")) then
    return false, "not normalized"
  end
  local real = env.realpath(cwd)
  if not real or real:sub(1, 1) ~= "/" or not env.is_dir(real) then return false, "not an existing directory" end
  local function resolved(path) return path and (env.realpath(path) or path) end
  local home = resolved(env.home)
  local project_home = resolved(env.project_home)
  if real == "/" then return false, "root" end
  if not home or home == real or under(home, real) then return false, "home or its ancestor" end
  if not project_home or real == project_home then return false, "project home itself" end
  if project_home == "/" or project_home == home
      or under(home, project_home) then
    return false, "project home is home or its ancestor"
  end
  for _, root in ipairs(env.protected or {}) do
    local r = resolved(root)
    if r == real or under(r, real) or under(real, r) then
      return false, "butler root"
    end
  end
  if under(real, project_home) then return true end
  -- A linked worktree: `.git` is a file naming <repo>/.git/worktrees/<n>, whose
  -- own `gitdir` file points back here, and the repo lies under project_home.
  local pointer = env.read_file(real .. "/.git")
  local gitdir = pointer and pointer:match("^gitdir: ([^\r\n]+)%s*$")
  if gitdir and gitdir:sub(1, 1) == "/" then
    local admin = env.realpath(gitdir)
    local repo = admin and admin:match("^(.+)/%.git/worktrees/[^/]+$")
    local back = admin and env.read_file(admin .. "/gitdir")
    back = back and back:gsub("%s+$", "")
    if repo and back and (back == real .. "/.git" or env.realpath(back) == real .. "/.git")
        and under(repo, project_home) and repo ~= project_home then
      return true
    end
  end
  return false, "outside project home"
end
remuda._butler_chooser = {
  PROMPT_DELIVERY = PROMPT_DELIVERY,
  build_agent_argv = build_agent_argv,
  one_line = one_line,
  sanitize_row = sanitize_row,
  trust_modal_state = trust_modal_state, trust_plan = trust_plan, trust_eligible = trust_eligible,
  trust_path_matches = trust_path_matches,
  choose = choose,
  instance_live = instance_live,
  configured_agent_order = configured_agent_order,
  readiness_chain_budget = readiness_chain_budget,
  setup_telemetry = setup_telemetry,
  team_member_guidance = team_member_guidance,
  team_member_prompt = team_member_prompt,
  write_agent_guidance = write_agent_guidance,
  member_guidance_blocks = member_guidance_blocks,
  guidance_text = guidance_text,
  write_guidance_layers = write_guidance_layers,
  option_number = option_number,
  codex_update_version = codex_update_version,
  skip_option_number = skip_option_number,
  startup_modal_timeout_seconds = startup_modal_timeout_seconds,
  startup_modal = startup_modal,
  known_startup_modal = known_startup_modal,
  codex_update_complete = codex_update_complete,
  capture_update_evidence = capture_update_evidence,
  model_rejection = model_rejection,
}
