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
| Inline automatic mail to PTY | Two isolated runs with a held hosted PTY spent 30.16–30.18 s in the exact-instance input call. Preflight, capture and the first audit took 49–54 ms combined. During the write, existing and fresh bridges answered `ping` and a native session started, but another member’s Inbox returned `not_dispatched` after 8 s. Inbox recovered after the write returned. The topic fixture deliberately excludes inline PTY delivery. Moving inline input requires preserving the exact-instance and durable delivery-attempt checks at admission. The reported production outage has not been attributed to this path. |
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
