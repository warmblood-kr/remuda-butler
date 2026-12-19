#!/usr/bin/env bash
set -euo pipefail
REPO=$(cd "$(dirname "$0")/.." && pwd -P)
REMUDA_BIN=${REMUDA_BIN:-remuda}
REMUDA_BIN=$(command -v "$REMUDA_BIN")
source "$REPO/tests/lib/isolated_env.sh"
isolated_env_prepare bth bth
export REMUDA_NO_UPDATE_CHECK=1
export REMUDA_BUTLER_OPERATOR_MAILBOX_ID=01ARZ3NDEKTSV4RRFFQ69G5FAV

mod="$XDG_DATA_HOME/remuda/mods/butler"
mkdir -p "$mod"
cp -R "$REPO/extension.toml" "$REPO/packages" "$mod/"
r() { "$REMUDA_BIN" -s "$S" "$@"; }
r daemon >"$T/daemon.log" 2>&1 &
ISOLATED_DAEMON_PID=$!
for _ in $(seq 70); do [[ -S "$REMUDA_RUNTIME_DIR/remuda/$S.sock" ]] && break; sleep 0.1; done
isolated_env_check_daemon
r cluster init --no-listen
task() { r butler task "$@"; }
id=$(task create 'Windows setup' | awk '{print $1}')
second=$(task create 'Windows setup' | awk '{print $1}')
[[ -n $id && $id != "$second" ]]
task list | grep -F "$id  Windows setup"
task show "$id" | grep -F "remuda:///tasks/$id/artifacts/"
if task show '../bad'; then exit 1; fi
first=$(printf 'v1' | task save "$id" notes.md -)
[[ $(r vfs get "$first" --local) == v1 ]]
if printf 'oops' | task save "$id" ../bad -; then exit 1; fi
task complete "$id"
task complete "$id"
if printf 'oops' | task save "$id" notes.md -; then exit 1; fi
task show "$id" | grep -F '[completed]'
task reopen "$id"
latest=$(printf 'v2' | task save "$id" notes.md -)
[[ "$first" != "$latest" && $(r vfs get "$first" --local) == v1 ]]
task show "$id" | grep -F "$latest"
task show "$second" | grep -F '[open]'
r stop -f
wait "$ISOLATED_DAEMON_PID" || true
r daemon >"$T/restart.log" 2>&1 &
ISOLATED_DAEMON_PID=$!
for _ in $(seq 70); do [[ -S "$REMUDA_RUNTIME_DIR/remuda/$S.sock" ]] && break; sleep 0.1; done
isolated_env_check_daemon
task show "$id" | grep -F "$first"
[[ $(task show "$id" | grep -c '  completed$') == 1 ]]
fork=01ARZ3NDEKTSV4RRFFQ69G5FAW
printf '{"id":"%s","parent":"root","state":"completed"}' "$fork" >"$T/fork"
r vfs put "$T/fork" "remuda:///tasks/$id/.task/events/$fork.json" || [[ $? == 75 ]]
if task complete "$id" >"$T/conflict" 2>&1; then exit 1; fi
grep 'Concurrent task transitions' "$T/conflict"
