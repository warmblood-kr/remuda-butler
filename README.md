# remuda-butler

Standalone Butler distribution for Remuda. Butler is a trusted Lua extension
and coordination CLI; it is not a second daemon and does not contain Remuda's
PTY, IPC, terminal, or session implementation.

This is the independent Butler extension repository. The migration boundary
from the original embedded package is documented in `BUTLER_MIGRATION.md`.

## Cascading spawn

![A terminal session tree: butler has spawned a lead session, which has in
turn spawned several of its own worker sessions, shown nested in the
sidebar](docs/remuda-cascading-spawn.png)

The butler spawns a lead; a worker can spawn its own workers (cascading).

## Runtime dependency

Install Remuda core/native first. Core `0.1.0-nightly.20261001000710.0a5f090`
introduced the lifecycle `start` hook (warmblood-kr/remuda#104)
that boots Butler right after activation. An older core ignores `start`; Butler
then boots by a one-shot fallback on the next tick and writes `booted by
fallback -- run \`remuda upgrade\`` to the daemon log (`tests/old_core_boot.sh`).

Identity-sensitive CLI commands also require daemon-supplied caller kind and
session fields, matched to one live Butler registration. Older cores without
those fields refuse these commands; upgrade core or use the MCP tools with the
session's configured capability. Environment variables never select CLI identity.
Caller attribution is advisory, **not an isolation boundary**. See
[Caller identity](docs/butler.md#caller-identity); CI's core pin is in
`tests/core_ref.sh`.

The Butler CLI requires core `remuda.cli.parse`, introduced by
warmblood-kr/remuda#465 (2026-10-02). Upgrade Remuda before using
`remuda butler` on an older core.

Shared-parser syntax changes: put `reply --file PATH` and
`reply --attach PATH` before the message ID; use `send --from SENDER TO` to
set an explicit sender and put `send --file PATH TO` to read a body from a
file; the former positional `send FROM TO ...` form was ambiguous with a
multiword message and is removed. Use `inbox -- -NAME` for a name beginning
with a dash. `compact` accepts its options around the session argument; malformed
options are reported before session lookup, and `--` must precede a session name
that begins with a dash. `launch` and both `topic`
subcommands now reject missing or extra arguments with parser usage, and
`--help`/`-h` show each command's declared options and examples. Normal `--help`
and `-h` now show parser-generated command usage.

For the optional local operator inbox, set `REMUDA_BUTLER_OPERATOR_MAILBOX_ID`
in the daemon's environment to a dedicated ULID and keep that value across
restarts. On a core with SQLite inbox and exact caller/instance support, a local
operator can use `remuda butler send MEMBER TEXT` and read a member's reply
with `remuda butler inbox` or `remuda butler inbox MESSAGE_ID`. Replies from a
registered session use the existing `remuda butler reply MESSAGE_ID TEXT`.
To start a new conversation with the local user, a registered session can use
`remuda butler send-to-user --subject TEXT MESSAGE`.
In a group conversation, `remuda butler reply MESSAGE_ID MESSAGE` replies to
all participants except the caller. Managed threads use the current roster.
`--all` also requests a group reply, and `--author` replies only to the author
of that message in the same thread.
A registered session can start a separate discussion with the same recipients
using `remuda butler new-topic ROOT --subject 'Next subject' 'Message'`. Use the
original group message ID from your inbox. The command prints a queued message
ID. Reuse `--request-id ID` to retry the same submission without duplicating it.
Remote recipient nodes need a Butler version that supports `new-topic`.
The daemon determines the caller. The configured value identifies where mail
is stored and can be omitted to keep the existing operator behavior.

Butler requires a running `remuda` daemon and
the generic Lua/runtime APIs supplied by `remuda-native`, with protocol and
session policy from `remuda-core`. The package uses sessions, process helpers,
schedules, hooks/events, filesystem helpers, tools, and MCP.

The intended independent installation layout is a Remuda extension directory,
for example:

```text
$XDG_DATA_HOME/remuda/extensions/butler/
  extension.toml
  packages/butler/init.lua
  packages/butler/mail.lua
  packages/butler/telemetry.lua
  packages/butler/agents/*.lua
  packages/butler/session_status/*.lua
```

The `extension.toml` manifest is the installation contract. Remuda resolves it
from disk; Butler is never compiled into the Remuda executable.

## Compatibility

The installed distribution preserves:

```text
remuda exec butler
remuda butler ...
```

The manifest declares `command = "butler"`. `remuda butler` loads the
extension, while `remuda butler ...` dispatches to its Lua command handler.
Butler fails clearly when it has not been installed; it does not silently
download or re-embed itself.

The current CLI source is retained at `cli/butler_cli.rs` as a migration input.
It still imports Remuda workspace crates and is not independently buildable
until the generic external CLI/client contract is implemented in Remuda core.

## Contents

- `packages/butler/`: Butler core, mail, telemetry, agent adapters, and
  lazily loaded per-agent session status detectors.
- `packages/butler/matrix.lua`, `matrix_request.lua`, `matrix_read.lua`,
  `matrix_write.lua`, and `matrix_relay.lua`: the Matrix relay and command
  composites. See the [Matrix command and configuration
  reference](docs/butler.md#matrix-commands-and-configuration).
- `cli/butler_cli.rs`: current Butler command shim to extract into a standalone
  CLI.
- `install/install-butler.sh`: config validation, bootstrap, loader, and
  systemd/launchd persistence setup.
- `docs/butler.md`: Butler behavior and configuration documentation.
- `tests/butler_daemon.rs`, `tests/butler_mcp.rs` and `tests/support/`: Butler's
  Rust integration tests. `tests/rust_tests.sh` builds them inside a pinned
  Remuda core checkout and runs the Butler ones; CI runs it on main pushes.
  The golden guidance and cross-repository contract integration jobs also run
  on main pushes. CI runs Lua and Windows path unit tests on main pushes; run
  them locally before a PR. The shell job keeps an explicitly classified policy
  subset on PRs and runs all shell tests on main pushes. Security and harness
  checks that use a private daemon intentionally remain on PRs.
- `scripts/check-butler-path-convention.lua`: path consistency check spanning
  the Butler installer and the Remuda daemon loader.
- `scripts/check-no-python.sh`: CI guard for Python files and invocations;
  its Matrix and statusLine exceptions have explicit ownership TODOs.
- `BUTLER_MIGRATION.md`: boundary, retained core responsibilities, risks, and
  extraction sequence.

## Install

```sh
remuda mod install warmblood-kr/remuda-butler
remuda butler --agent codex
```

Artifact-aware Remuda installs the stable Butler package by default. To switch
an existing installation to a release channel, use
`remuda mod upgrade butler --channel stable --reload` or
`remuda mod upgrade butler --channel nightly --reload`. Subsequent upgrades
reuse the recorded channel. Existing unpinned installs of the official
repository migrate to nightly on their next upgrade, following the same
main-branch cadence. An explicit `--ref` still installs and tracks Git.

[Butler releases](https://github.com/warmblood-kr/remuda-butler/releases)
publish the same Lua runtime package for all platforms, with its SHA-256
checksum. When releasing a stable version, update `extension.toml` on main
before tagging that commit as `butler-vX.Y.Z`.


`remuda mod update butler` updates the installed extension on disk. To apply
an update to the running daemon immediately, use
`remuda mod update butler --reload`. After editing the installed Butler files
directly, run `remuda -e "remuda.reload('butler')"`. With a core supporting
source refresh, development commands can use
`REMUDA_RELOAD_SOURCE=1 remuda butler COMMAND`: before dispatch, core compares
already loaded entry/helper source and reloads changed lifecycle code. This is
opt-in and applies on the next command, without restarting the daemon. A failed
refresh fails the command visibly; corrected source is retried. Use this during
idle development. Butler defers refresh visibly while launch choosers, startup,
mail delivery, managed dialogs, compaction/model restoration, input recovery,
approvals, or its Matrix relay are active; retry
when idle. Failed helper loads restore the old command registrations and cached
input gate; if recovery itself fails, input is refused until a corrected reload.
If the active version predates the guard or resume callback, refresh refuses and
asks for one explicit reload when idle. New Butler also refuses source refresh
on a core without lifecycle resume support; upgrade the core first. An explicit reload
remains a deliberate lifecycle replacement.
There is no background file watcher. Ordinary edits and updates without either
opt-in refresh or `--reload` leave the running Lua image unchanged. Reload requires the
lifecycle-managed Butler module; `remuda exec butler` does not re-run an active
module.

`remuda butler --agent claude|codex` selects the root Butler agent for a fresh
root without an environment variable; an existing root keeps its kind. Add
`--headless` to start without entering the Remuda TUI.

## Testing

New Butler behavior tests belong in `tests/lua/`. Keep Rust tests for core
primitives and the wire protocol. Run all Lua tests or one file with
`REMUDA_BIN=<pinned remuda> tests/lua_tests.sh [tests/lua/file_test.lua]`.
All interactive Butler CLI verbs use `remuda.cli.parse`; the no-argument guard
hook is a stdin protocol. The parser ratchet in `tests/hand_parsed_verbs.sh`
prevents adding hand-parsed verbs.

The harness uses private daemon names `h<pid>` and `h<pid>c`, private HOME,
XDG, and runtime directories, and never targets the default daemon. Teardown
reports `left: 0`. Keep `tests/lib/harness.lua` free of `os.execute` and
`io.popen`.
Test files can set `T.child_env = { PWD = "/path/" }` before startup to customize the child daemon environment.
