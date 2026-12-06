# Inline inbox delivery baseline

F1 traces one operator Send through committed inbox storage, input dispatch, and read confirmation. The sender supplies a target and a message. The receiving node selects the input transport. A saved inbox message, submitted input, and confirmed presentation are separate observations.

## Repeatable acceptance

Run the [isolated SQLite acceptance](../../../tests/butler_simple_inbox_acceptance.sh) with a compatible Remuda core. The test starts its own disposable daemon and registers a fixture recipient.

```sh
REMUDA_BIN=/path/to/remuda \
  REMUDA_SQL_CORE_REF=d057653974bbac29b1e1ad4bc5645efb578d55fd \
  REMUDA_REQUIRE_CONVERSATION=1 \
  bash tests/butler_simple_inbox_acceptance.sh
```

The [automatic inline cases](../../../tests/butler_simple_inbox_acceptance.lua) replace presentation and notice I/O while preserving the operator API, SQLite, and restart. They check that committed mail remains available after an exception before the first attempt, that a repeated send returns the same message ID, and that an uncertain presentation stays unread without a second input submission. The acceptance also checks full confirmation, unread previews, and persistence of the existing duplicate guard across restart. The first-attempt test permits recovery of work that never started.

## Local Codex observations

The loopback runs used Remuda `d057653974bbac29b1e1ad4bc5645efb578d55fd`, Codex CLI `0.171.0`, a disposable local daemon, and a loopback-only response provider. The provider counted new user prompts. The inbox state was read from SQLite. The compared Butler snapshots were `3c038af333e58992d8cd298bccca9c8cfb18fd16` and a local merge tree `d16fb68e` containing the unmerged PTY work.

| Condition | New input observed | Recipient inbox |
| --- | --- | --- |
| Healthy native input on either snapshot | One full prompt | Read |
| Native binding file absent after startup on the released snapshot | Zero prompts during the observation | Unread |
| Native binding file absent after startup on the candidate | One full prompt through PTY | Unread |
| Exception before the first input reservation on the candidate, then replay of the same Send ID | Zero prompts observed and the same storage ID returned | Unread and eligible for explicit pull |
| Real native input followed by a discarded confirmation on the candidate, then replay of the same Send ID | One full prompt in total | Unread |
| Simulated 512-byte native capacity and a pre-write refusal on the candidate, with a 945-byte body | One PTY preview with an inbox pointer. The original suffix was absent. | Unread |

The two fault cases used an injected exception or discarded result. The capacity case simulated an older helper's advertisement and refusal, then exercised the real PTY input. Remote routing, actual old helpers, whole-process interruption, and acknowledgment latency remain unverified here.

The candidate results give the next input-contract change two acceptance cases. Recoverable work must distinguish an unstarted input attempt from a possible write. A pre-write transport change must select a representation from the original content using the receiving adapter's capacity.
