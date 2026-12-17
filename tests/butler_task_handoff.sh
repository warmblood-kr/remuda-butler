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
cat >"$T/member.sh" <<'SH'
#!/bin/sh
while IFS= read -r line; do
  if [ "$line" = "test-handoff" ]; then
    {
      IFS= read -r root
      IFS= read -r instance
    } <"$3/member-assignment"
    "$1" -s "$2" butler task-handoff "$root" bob --instance "$instance" \
      --request-id member-handoff 'lead-selected instructions' >"$3/member-result" 2>&1
  fi
done
SH
export TASK_HANDOFF_TEST_BIN="$REMUDA_BIN"
r() { "$REMUDA_BIN" -s "$S" "$@"; }
cleanup() {
  local status=$?
  if ((status != 0)); then
    for log in "$T/refusal" "$T/daemon.log" "$XDG_CONFIG_HOME/remuda/session-trace.log"; do
      if [[ -s "$log" ]]; then tail -25 "$log" >&2; fi
    done
  fi
  if [[ -S "$REMUDA_RUNTIME_DIR/remuda/$S.sock" ]]; then
    r -e 'remuda._butler_reconcile = function() end; for _, s in ipairs(remuda.ls()) do pcall(remuda.close, s.name) end' >/dev/null 2>&1 || true
  fi
  isolated_env_cleanup "$status"
}
trap cleanup EXIT
r daemon >"$T/daemon.log" 2>&1 &
ISOLATED_DAEMON_PID=$!
for _ in $(seq 70); do [[ -S "$REMUDA_RUNTIME_DIR/remuda/$S.sock" ]] && break; sleep 0.1; done
isolated_env_check_daemon
run_fixture() { r -e "return (assert(loadfile([[$REPO/tests/fixtures/task_handoff.lua]])))('$1')"; }
run_fixture boot >/dev/null
run_fixture launch >/dev/null
bob_instance=
for _ in $(seq 80); do
  if bob_instance=$(run_fixture selected 2>"$T/refusal") && [[ -n "$bob_instance" ]]; then break; fi
  sleep 0.1
done
[[ -n "$bob_instance" ]]
root=$(r butler send alice 'original operator brief' | awk '/^queued / {print $2}')
[[ -n "$root" ]]
handoff() {
  r butler task-handoff "$root" bob --instance "$bob_instance" --request-id "$1" "${@:2}"
}
run_fixture block >/dev/null
if handoff assignment-1 --json 'review the result document' >"$T/refusal" 2>&1; then
  echo 'handoff unexpectedly committed during the write failure' >&2
  exit 1
fi
grep -q 'test handoff commit failure' "$T/refusal"
run_fixture unblock >/dev/null
handoff assignment-1 --json 'review the result document' >"$T/receipt"
continued=$(run_fixture receipt)
[[ -n "$continued" ]]
[[ $(printf '%s' 'review the result document' | handoff assignment-1 - | awk '/^queued / {print $2}') == "$continued" ]]
if handoff assignment-1 'changed draft' >"$T/refusal" 2>&1; then
  echo 'handoff reused a request with changed text' >&2
  exit 1
fi
grep -q 'different content' "$T/refusal"
printf '%s\n' "$root" "$continued" >"$T/assignment"
run_fixture verify
run_fixture lead_handoff >/dev/null
for _ in $(seq 80); do [[ -s "$T/member-result" ]] && break; sleep 0.1; done
grep -q '^queued .* for bob' "$T/member-result"
run_fixture lead_result
r -e 'remuda.reload("butler"); return "reloaded"' >/dev/null
run_fixture reopened
[[ $(handoff assignment-1 'review the result document' | awk '/^queued / {print $2}') == "$continued" ]]
r butler inbox "$continued" | grep -q 'review the result document'
r -e 'return remuda.close("bob")' >/dev/null
handoff assignment-1 --json 'review the result document' >"$T/replayed-receipt"
run_fixture receipt_replay
echo 'ok - local task handoff, commit receipt, privacy, retry and durable conversation'
