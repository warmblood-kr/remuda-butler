# Investigating a pending Butler MCP call

Use an isolated runtime and a pair of real test sessions. Keep one existing
PTY alive and check native session listing and creation while the tool is
pending. Open a fresh MCP subprocess and check `ping`, then check that
`tools/list` contains the expected Butler tools. Finish with a harmless
`butler_inbox` call from a registered test member. A fresh ping proves the
stdio bridge can read and write a frame. A successful Butler read also proves
Lua dispatch and the Butler runtime can answer.

Set `REMUDA_MCP_TRACE=1` in the isolated daemon and stdin bridge for
timestamps and internal request identifiers. The process identifier
distinguishes native daemon incarnations. The trace records receipt, entry
into the Lua queue, dispatch, return or deferred settlement, and stdout flush.
It omits JSON-RPC payloads, caller capabilities and terminal contents.

A request can expire before dispatch. It is then cancelled in the Core
queue and cannot execute later. Once dispatch has happened, a lost or
timed-out result can leave the outcome unknown. Inspect existing state before
retrying a mutation. Stdio remains serial within a bridge and a pending
reply can therefore delay ping on that particular bridge.

## Observed blocking paths

| Path | Evidence and status |
|---|---|
| Template commands via `topic.run` | Previously used synchronous shell execution without a timeout. Now use Core's async process API. Each template can run sequential commands while other sessions continue. There are up to eight active templates, each with a 25-second deadline. Core exit events include the process ID so an event from a retired activation cannot complete a replacement. |
| Inline automatic mail to PTY | The integrated shell-agent fixture observed an approximately eight-second wait from `inline_offer_started` to `pty_unconfirmed`. A concurrent Inbox request was queued and timed out before Lua dispatch. The final topic fixture used a synthetic agent kind with no inline PTY delivery to isolate the topic change. Inline terminal delivery still needs its own bounded worker with the existing instance and delivery-attempt fences. |
| Configuration and agent probes | `main.lua`, `agents` and native agent adapters include direct or injected synchronous `process.run` calls, including Codex MCP config validation and agent detection. These calls have per-command timeouts. A series of individually bounded probes can still delay other jobs. |
| Filesystem and SQLite | Topics config, shell status files, mail migration and policy or approval journals perform synchronous reads, writes and scans. Some use bounded reads or file-type checks. Timing and reachability remain to be measured at the individual call sites. |
| Timers and launch waits | Core `remuda.expect` registers a pending matcher and returns immediately. Explicit synchronous subprocess sleeps in `guard.lua`, `guard_grants.lua` and `guard_policy.lua` still need call-site review. The AST rule flags named APIs and unconditional loops for review because syntax cannot establish load or duration. |
| Network | The Matrix request queue has its own asynchronous request ownership and retirement logic. Native agent dispatch uses several different transports. The topic fixture exercises neither Matrix nor those transports. |

Butler reload retires outstanding template commands and resolves their caller
once. A failed candidate restores the earlier registrations. It does not
resume or replay a template process that may already have modified its
directory. Existing session instance IDs and durable mail stay in place.
The fixture checks a native caller on each PTY and exercises completion,
another session's Inbox, repeated reload, failed startup and deadline expiry.

The topic worker requires the Core that exposes `remuda.process.exit_event_has_id`.
Windows remains gated on process-tree cancellation. The rule scan rejects
direct Lua shell calls and flags potentially blocking APIs and aliases for
review. Offline and fixture tooling live outside its runtime scope.
