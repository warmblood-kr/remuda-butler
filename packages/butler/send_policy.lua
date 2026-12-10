-- Transport selection for Butler input. Canonical mail uses the inline receiver;
-- the notice interface below retains its own journal and transport contract.
--
-- One OODA pass, executed by this module, not labelled:
--   observe  fresh live agent + recorded native decision, never cached authority
--   decide   native | terminal fallback | legacy transition | unavailable
--   construct one typed agent adapter (OpenCodeAgent/CodexAgent/ClaudeCodeAgent,
--             or LegacyAgent) with kind and incarnation frozen before the
--             journal reservation and its first yield
--   reserve  the existing notice journal attempt (injected seam)
--   act      one bounded transport action
--   resolve  the existing notice outcome seam
--
-- The delivery journal, its generation fence and its outcome policy stay in
-- notice.lua; this module never journals, retries or writes mail. The mail is
-- already durable before admission; a missing adapter leaves it durable and
-- unread. This is a product-path guard, not same-account security isolation.
local M = {}
remuda = remuda or {}
remuda.butler = remuda.butler or {}
remuda.butler.send_policy = M

-- One-shot binding of the genuine notice owner image. The seam factory is a
-- closure over the live notice module's journal/current/outcome functions; it
-- is never accepted from a caller and never persisted.
local bound_owner, bound_make_seam

local NATIVE_KINDS = { opencode = true, codex = true, claude = true }
local DEAD_BUILD_REASONS = { invalid_binding = true, invalid_nonce = true,
  invalid_session = true, invalid_instance = true }

local MISSING_PUBLICATION = "native_dead: binding_missing_after_startup"
local RECOVERY_CHECK_SECONDS = 2
local ENDPOINT_RETRY_SECONDS = 15
local ENDPOINT_UNAVAILABLE = { dead_socket = true, socket_dead = true, socket_missing = true,
  socket_path_missing = true, endpoint_gone = true }
local recovery_checks = setmetatable({}, { __mode = "k" })

function M.can_fallback(native)
  if type(native) ~= "table" or native.mode ~= "disabled" or not NATIVE_KINDS[native.kind] then
    return false
  end
  return native.reason == MISSING_PUBLICATION
    or ENDPOINT_UNAVAILABLE[tostring(native.reason):match("^native_dead: (%w[%w_]*)$")] == true
end

function M.native_starting(native, now)
  if type(native) ~= "table" or native.awaiting_publication ~= true then return false end
  local since = tonumber(native.awaiting_since)
  return since ~= nil and now - since <= (native.kind == "claude" and 30 * 60 or 120)
end

local function notice_bus()
  return remuda._butler_bus
    or (remuda._butler_notice_config and remuda._butler_notice_config.bus) or {}
end

local function frozen_native(native)
  if type(native) ~= "table" then return nil end
  return { mode = native.mode, kind = native.kind, path = native.path,
    nonce = native.nonce, session_token = native.session_token,
    row_id = native.row_id, instance = native.instance, generation = native.generation,
    reason = native.reason, awaiting_publication = native.awaiting_publication,
    awaiting_since = native.awaiting_since }
end

local function same_binding(left, right)
  if type(left) ~= "table" or type(right) ~= "table" then return left == right end
  return left.mode == right.mode and left.path == right.path
    and left.nonce == right.nonce and left.row_id == right.row_id
    and left.instance == right.instance and left.kind == right.kind
    and left.session_token == right.session_token and left.generation == right.generation
end

local function live_agent(session)
  local bus = notice_bus()
  return bus.agents and bus.agents[session] or nil
end

-- Reconsider missing publications and unreachable endpoints during the
-- existing notice poll and at admission. A manifest allows the next helper
-- to validate the endpoint without making a delivery decision from metadata.
local function observe_native(session, agent)
  local native = type(agent.native) == "table" and agent.native or nil
  if not M.can_fallback(native) or native.kind ~= agent.kind
      or type(native.instance) ~= "string" or native.instance == "" or native.instance ~= agent.instance_id
      or type(native.row_id) ~= "string" or native.row_id == ""
      or type(native.path) ~= "string" or native.path:sub(1, 1) ~= "/" then
    return native
  end
  local fs = remuda.fs
  if not fs or type(fs.is_symlink) ~= "function" or type(fs.realpath) ~= "function" then
    return native
  end
  local now = (remuda._butler_notice_clock or os.time)()
  local missing = native.reason == MISSING_PUBLICATION
  local interval = missing and RECOVERY_CHECK_SECONDS or ENDPOINT_RETRY_SECONDS
  local last = recovery_checks[native]
  if last and last.reason == native.reason then
    if now >= last.time and now - last.time < interval then return native end
  elseif not missing then
    recovery_checks[native] = { reason = native.reason, time = now }
    return native
  end
  recovery_checks[native] = { reason = native.reason, time = now }

  local snapshot = frozen_native(native)
  local notice = remuda._butler_notice
  local name = agent.session_name or session
  local ok, link = pcall(fs.is_symlink, native.path)
  if not ok or link ~= false then return native end
  local resolved_ok, resolved = pcall(fs.realpath, native.path)
  if not resolved_ok or type(resolved) ~= "string" then return native end

  local listed, rows = pcall(remuda.ls)
  if not listed or type(rows) ~= "table" then return native end
  if live_agent(session) ~= agent or agent.native ~= native or remuda._butler_notice ~= notice
      or remuda.butler.send_policy ~= M or not same_binding(snapshot, native)
      or native.reason ~= snapshot.reason or agent.instance_id ~= snapshot.instance
      or agent.kind ~= snapshot.kind or (agent.session_name or session) ~= name then
    return nil
  end
  for _, row in ipairs(rows) do
    if row.name == name and row.alive and not row.unavailable
        and row.id == native.row_id and row.instance_id == native.instance then
      native.mode, native.reason = "native", nil
      native.awaiting_publication, native.awaiting_since = nil, nil
      break
    end
  end
  return native
end

function M.native_available(session)
  local agent = live_agent(session)
  local native = type(agent) == "table" and observe_native(session, agent) or nil
  return native ~= nil and native.mode == "native"
end

local function observe(session)
  local agent = live_agent(session)
  if type(agent) ~= "table" then
    return { session = session, mode = "unavailable", reason = "session_unknown" }
  end
  local native = observe_native(session, agent)
  local mode = agent.native == nil and "legacy" or "unavailable"
  if native then
    if native.mode == "native" then mode = "native"
    elseif native.mode == "disabled" then mode = "disabled"
    else mode = "unavailable" end
  end
  return { session = session, agent = agent, id = agent.id, kind = agent.kind,
    instance = agent.instance_id, generation = remuda._butler_notice,
    native = native, mode = mode, reason = native and native.reason }
end

-- Only a proven pre-write transport loss can use guarded fallback.
-- Unknown or inconsistent native identity still fails closed.
local function decide(observed, intent)
  if type(observed) ~= "table" then return nil, "native_state_unavailable" end
  if intent ~= "mail_notice" then return nil, "unsupported_intent" end
  if observed.mode == "native" then
    local kind = (observed.native and observed.native.kind) or observed.kind
    if NATIVE_KINDS[kind] then return "native" end
    return nil, "native_kind_unavailable"
  elseif observed.mode == "legacy" then
    return "legacy"
  elseif observed.mode == "disabled" then
    if M.can_fallback(observed.native) and observed.native.kind == observed.kind then
      return "fallback"
    end
    return nil, "native_disabled"
  end
  return nil, "native_state_unavailable"
end

-- The constructed adapter is the frozen incarnation for this attempt: replacing
-- the agent, kind, instance, module image or binding invalidates it.
local function current(adapter)
  local agent = live_agent(adapter.session)
  if agent == nil or agent ~= adapter.agent then return false end
  if agent.id ~= adapter.id then return false end
  if agent.instance_id ~= adapter.instance then return false end
  if remuda._butler_notice ~= adapter.generation then return false end
  if adapter.route == "legacy" then return agent.native == nil end
  return same_binding(agent.native, adapter.native)
    and (adapter.route ~= "fallback" or M.can_fallback(agent.native))
end

-- Fixed transport factory, consumed synchronously below at module load from
-- native_dispatch's one-shot handoff. No caller-supplied runner, verb or
-- options reach it, and the public install door is gone after this module is
-- initialized.
local make_channel, present_inline
local function channel_for(kind)
  if not make_channel then return nil, "native_transport_unavailable" end
  return make_channel(kind)
end

local function native_agent(observed, kind)
  if not NATIVE_KINDS[kind] then return nil, "native_kind_unavailable" end
  local adapter = { route = "native", kind = kind, session = observed.session,
    agent = observed.agent, id = observed.id, instance = observed.instance,
    generation = observed.generation, native = frozen_native(observed.native) }
  function adapter.send(attempt)
    if not attempt.still_current() then return nil, "journal_generation_changed" end
    if not current(adapter) then
      return nil, "native_not_written: stale_attempt"
    end
    local row, target_why = attempt.target(adapter)
    if not row then return nil, target_why end
    if type(attempt.request_id) ~= "string" or attempt.request_id == "" then
      return nil, "native_not_written: request_id_unavailable"
    end
    local channel, channel_why = channel_for(kind)
    if not channel then
      return nil, "native_not_written: " .. tostring(channel_why)
    end
    local claim, build_why = channel.prepare({ binding = adapter.native.path,
      nonce = adapter.native.nonce,
      session = adapter.native.session_token or adapter.native.row_id,
      instance = adapter.native.instance, request_id = attempt.request_id,
      text = attempt.text, message_ids = attempt.ids })
    if not claim then
      if DEAD_BUILD_REASONS[build_why] then
        return nil, "native_dead: " .. tostring(build_why)
      end
      return nil, "native_not_written: " .. tostring(build_why)
    end
    return channel.send(claim, function()
      return attempt.still_current() and current(adapter)
    end)
  end
  return adapter
end

local TERMINAL_SEND = { legacy = "automatic_notice_send", fallback = "fallback_notice_send" }

local function terminal_agent(observed, route)
  local dialogs = remuda.butler and remuda.butler.dialogs
  local send = dialogs and dialogs[TERMINAL_SEND[route]]
  if type(send) ~= "function" then return nil, route .. "_adapter_unavailable" end
  local adapter = { route = route, kind = observed.kind,
    session = observed.session, agent = observed.agent, id = observed.id,
    instance = observed.instance, generation = observed.generation,
    native = frozen_native(observed.native) }
  function adapter.send(attempt)
    -- The audited dialogs preflight runs first (live row/instance), then this
    -- generation-fenced guard immediately before its raw write.
    local function guard(observed)
      return current(adapter) and attempt.still_current(observed) == true
    end
    local ok, sent, reason = pcall(send, adapter.session, attempt.text,
      attempt.ids, guard)
    if not ok then return false, tostring(sent) end
    return sent == true, reason
  end
  return adapter
end

-- Three thin typed constructors share one implementation; the registry is
-- closed, so no observed kind can select an unregistered adapter.
local function OpenCodeAgent(observed) return native_agent(observed, "opencode") end
local function CodexAgent(observed) return native_agent(observed, "codex") end
local function ClaudeCodeAgent(observed) return native_agent(observed, "claude") end
local AGENTS = { opencode = OpenCodeAgent, codex = CodexAgent,
  claude = ClaudeCodeAgent, legacy = terminal_agent, fallback = terminal_agent }

local function construct(observed, route)
  if type(observed) ~= "table" then return nil, "observe_unavailable" end
  local key = route
  if route == "native" then
    local kind = (observed.native and observed.native.kind) or observed.kind
    if not NATIVE_KINDS[kind] then return nil, "native_kind_unavailable" end
    key = kind
  end
  local build = AGENTS[key]
  if not build then return nil, "route_unavailable" end
  return build(observed, route)
end

-- Typed internal result. Never persisted and never a new journal.
local function typed_result(fields)
  fields = fields or {}
  return { mail_id = fields.mail_id,
    persistence = fields.persistence or "durable",
    delivery = { status = fields.status or "unknown",
      reason = fields.reason, route = fields.route or "none" } }
end

-- Bind once, from the current notice image only. A stale or wrong owner, or a
-- second binding, is refused; a refreshed module builds its own closure.
function M.bind(owner, make_seam)
  if bound_make_seam then return false, "already_bound" end
  if owner == nil or owner ~= remuda._butler_notice then return false, "wrong_owner" end
  if type(make_seam) ~= "function" then return false, "invalid_seam" end
  bound_owner, bound_make_seam = owner, make_seam
  return true
end

-- Read-only lifecycle readiness. The private factory and its seam stay closed;
-- callers learn only whether the current notice owner is bound and a factory is
-- held. A consumed `native_dispatch.install` is the normal handoff state and is
-- deliberately not consulted here.
function M.readiness()
  return { owner = bound_owner, bound = bound_make_seam ~= nil,
    transport_acquired = make_channel ~= nil }
end

-- Classify the existing notice outcome for the transient typed result only;
-- the journal/retry decisions remain the sealed notice seam's.
local function status_of(sent, why)
  if sent then return "accepted" end
  local text = tostring(why or ""):lower()
  if text:find("uncertain", 1, true) or text:find("send_refused", 1, true)
      or text:find("journal_generation_changed", 1, true) then
    return "uncertain"
  end
  if text:find("native_pending", 1, true) or text:find("busy", 1, true)
      or text:find("rate_limit", 1, true) or text:find("dialog", 1, true) then
    return "deferred"
  end
  if text:find("native_dead", 1, true) then return "dead" end
  return "not_written"
end

-- Public admission is data-only. The genuine journal/current/outcome seams are
-- the one-shot binding; caller callbacks, runners and guards cannot substitute
-- for them.
function M.send_message(session, intent)
  if not bound_make_seam then return false end
  if type(session) ~= "string" then return false end
  if intent == nil then intent = "mail_notice" end
  local seam = bound_make_seam(session)
  if not seam then return true end
  local observed = observe(session)
  local route, decide_why = decide(observed, intent)
  if not route then
    return seam.unavailable(decide_why, observed.reason or decide_why)
  end
  if seam.blocked and seam.blocked(route, observed) then return false end
  local adapter, construct_why = construct(observed, route)
  if not adapter then
    return seam.unavailable("native_not_written", construct_why)
  end
  -- A forced repaint restarts the idle clock that guarded fallback checks.
  -- Fallback reads the current composer in its own write preflight.
  if route == "legacy" then
    if type(seam.prepare) ~= "function" then
      return seam.unavailable("refresh_unavailable", "refresh_unavailable")
    end
    if seam.prepare(adapter) ~= "ready" then return false end
    if not current(adapter) then return false end
  end
  local attempt, reserve_why = seam.reserve(adapter)
  if not attempt then return seam.unavailable("journal", reserve_why) end
  local first, second = adapter.send(attempt)
  local sent, why
  if adapter.route == "native" then
    if first == nil then
      sent, why = false, second
    else
      sent, why = seam.native_outcome(first, adapter)
    end
  else
    sent, why = first, second
  end
  attempt.result = typed_result({ mail_id = attempt.ids and attempt.ids[1],
    status = status_of(sent, why), reason = why, route = adapter.route })
  return seam.resolve(sent, why, adapter, attempt)
end

-- The inbox owns the original content and durable reservation. One offer
-- selects and rechecks the route and renders the content for each adapter.
local INLINE_BODY_BYTES = 2 * 1024
local LEGACY_INLINE_BODY_BYTES = 512

local function inline_body_limit()
  local advertised = remuda._codex_inline_body_bytes
  return type(advertised) == "number" and advertised >= INLINE_BODY_BYTES
    and INLINE_BODY_BYTES or LEGACY_INLINE_BODY_BYTES
end

local terminal_inline

function M.bind_inline_terminal(dialogs)
  if terminal_inline or type(dialogs.take_inline_terminal) ~= "function" then return end
  terminal_inline = dialogs.take_inline_terminal(M)
end

local function inline_current(target)
  local agent = target.agent
  return remuda.butler.send_policy == M and current(target)
    and agent.kind == target.kind and agent.session_name == target.name
    and (target.helper == nil or (remuda._codex_inline_version == 1
      and remuda._codex_inline_helper == target.helper and inline_body_limit() == target.body_bytes))
end

local function native_inline_helper(kind)
  local helper = remuda._codex_inline_helper
  if kind == "codex" and present_inline and remuda._codex_inline_version == 1
      and type(helper) == "string" and helper:sub(1, 1) == "/" then
    return helper
  end
end

local function inline_target(alias, agent, named_sender)
  local target = observe(alias)
  if target.agent ~= agent or not NATIVE_KINDS[target.kind]
      or type(target.instance) ~= "string" or target.instance == ""
      or type(agent.session_name) ~= "string" or agent.session_name == "" then return end
  local binding = target.native
  if binding and (binding.kind ~= target.kind or binding.instance ~= target.instance
      or type(binding.row_id) ~= "string" or binding.row_id == "") then return end
  local helper
  if target.mode == "native" then
    -- Older Codex helpers accept only the operator footer. Keep the original
    -- author on the same guarded PTY route on those cores.
    if not named_sender or remuda._codex_inline_named_senders == true then
      helper = native_inline_helper(target.kind)
    end
  elseif target.mode ~= "legacy" and not M.can_fallback(binding) then
    return
  end
  if not helper and not terminal_inline then return end
  target.native, target.name, target.helper = frozen_native(binding), agent.session_name, helper
  target.body_bytes = helper and inline_body_limit() or INLINE_BODY_BYTES
  return target
end

local function inline_ready(target)
  if not inline_current(target) then return false end
  for _, row in ipairs(remuda.ls()) do
    if row.name == target.name and type(row.id) == "string" and row.id ~= ""
        and (target.row_id == nil or row.id == target.row_id)
        and (target.native == nil or row.id == target.native.row_id)
        and row.instance_id == target.instance and row.alive and not row.unavailable
        and row.attached == false and not row.remote_input_disabled then
      local screen = remuda.capture(target.name)
      if type(screen) ~= "string" or remuda._butler_composer_decision(target.kind, target.session, screen) ~= "EMPTY"
          or not inline_current(target) then return false end
      target.row_id = row.id
      return true
    end
  end
end

local function inline_terminal(target, text, mode)
  if not terminal_inline then return "definitely_not_written" end
  return terminal_inline(target.session, text, function(row)
    local tasks = notice_bus().pending_tasks
    return not (tasks and tasks[target.session]) and inline_current(target) and row.recipient_id == target.id
      and row.instance == target.instance and row.row_id == target.row_id
  end), mode
end

local function handle_native_inline_refusal(target, reason, render)
  if reason == "binding_missing" or ENDPOINT_UNAVAILABLE[reason] then
    if reason == "binding_missing" then
      local clock = remuda._butler_notice_clock or os.time
      if M.native_starting(target.native, clock()) then return "definitely_not_written" end
    end
    if not inline_current(target) then return "definitely_not_written" end
    local launch = remuda.butler.native_launch
    if not launch or type(launch.disable) ~= "function" then return "definitely_not_written" end
    local detail = reason == "binding_missing" and MISSING_PUBLICATION or "native_dead: " .. reason
    launch.disable(target.agent, detail)
    target.native = frozen_native(target.agent.native)
    target.helper = nil
  elseif reason ~= "unsupported_platform" and reason ~= "version_unsupported" then
    return "definitely_not_written"
  end
  -- The same reservation fences the fallback. A native preview is not the
  -- terminal representation, and a terminal submission cannot mark mail read.
  return inline_terminal(target, render(INLINE_BODY_BYTES))
end

local function inline_offer(alias, agent, id, render, reserve, named_sender)
  local target = inline_target(alias, agent, named_sender)
  if not target or not inline_ready(target) then return "definitely_not_written" end
  local text, mode = render(target.body_bytes)
  local attempt = reserve(text, mode)
  if not attempt then return "definitely_not_written" end
  local checked, ready = pcall(inline_ready, target)
  if not checked or not ready then return "definitely_not_written" end
  if not target.helper then return inline_terminal(target, text, mode) end
  local binding = target.native
  local outcome, reason = present_inline({
    binding = binding.path, nonce = binding.nonce, session = binding.session_token or binding.row_id,
    instance = target.instance, request_id = "msg_" .. attempt, text = text, message_ids = { id },
  }, target.helper)
  if outcome == "definitely_not_written" then
    return handle_native_inline_refusal(target, reason, render)
  end
  if outcome == "presented" and inline_current(target) then
    -- Exact presentation proves the manifest has already published.
    target.agent.native.awaiting_publication, target.agent.native.awaiting_since = nil, nil
  end
  return outcome, mode
end

M.inline_receiver = { offer = inline_offer }

-- Consume the transport factory now, before the finished admission surface is
-- observable: a caller can never take the factory later and bypass the journal.
do
  local transport = remuda.butler.native_dispatch
  if transport and type(transport.install) == "function" then
    make_channel, present_inline = transport.install(M)
  end
end

remuda.butler.send_policy = M
return M
