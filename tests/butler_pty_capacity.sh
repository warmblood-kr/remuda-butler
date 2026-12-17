#!/bin/bash
set -euo pipefail
REPO=$(cd "$(dirname "$0")/.." && pwd -P)
REMUDA_BIN=$(command -v "${REMUDA_BIN:-remuda}")
source "$REPO/tests/lib/isolated_env.sh"
isolated_env_prepare sat cap
export REMUDA_EXPERIMENTAL_SESSION_HOST=1 REMUDA_NO_UPDATE_CHECK=1 PTY_CAPACITY_ROOT="$T"
r() { "$REMUDA_BIN" -s "$S" "$@"; }
r daemon </dev/null >"$T/daemon.log" 2>&1 &
ISOLATED_DAEMON_PID=$!
for _ in {1..80}; do [[ -S "$REMUDA_RUNTIME_DIR/remuda/$S.sock" ]] && break; sleep 0.05; done
isolated_env_check_daemon
cat >"$T/reader" <<'SH'
#!/bin/sh
stty raw -echo min 0 time 2
printf 'ready\r\n'
for _ in $(seq 1 75); do
  [ ! -e "$PTY_CAPACITY_ROOT/release" ] || exit 0
  dd bs=1 count=1 of="$PTY_CAPACITY_ROOT/byte-$1" 2>/dev/null
  test ! -s "$PTY_CAPACITY_ROOT/byte-$1" || break
done
for _ in $(seq 1 250); do [ ! -e "$PTY_CAPACITY_ROOT/release" ] || exit 0; sleep .05; done
SH
chmod 700 "$T/reader"
r -e "remuda._ticket_fixture={}
for n=1,5 do
  local _, instance=remuda.session.new('fixture-'..n, {'$T/reader', tostring(n)})
  remuda._ticket_fixture[n]={instance=instance}
end" >/dev/null
for idx in {1..5}; do
  r -e "local row=remuda._ticket_fixture[$idx]
    row.ticket=remuda._inline_input_prepare('fixture-$idx',row.instance,('$idx'):rep(32),'single effect',10000)" >/dev/null
  for _ in {1..30}; do
    state=$(r -e "local state=remuda._ticket_fixture[$idx].ticket:poll(); return state")
    [[ "$state" == ready ]] && break
    sleep 0.025
  done
  [[ "$state" == ready ]] || { printf 'Preparation %s: %s\n' "$idx" "$state" >&2; exit 1; }
  outcome=$(r -e "local state, why=remuda._ticket_fixture[$idx].ticket:commit(); return state .. '|' .. (why or '')")
  if [[ $idx -lt 5 ]]; then
    [[ $outcome == 'awaiting|' ]]
    for _ in {1..30}; do
      [[ -s "$T/byte-$idx" ]] && break
      sleep 0.025
    done
    [[ -s "$T/byte-$idx" ]]
  else
    [[ $outcome == 'definitely_not_written|input_observer_busy' ]] || {
      printf 'Expected refusal before input admission, got %s\n' "$outcome" >&2; exit 1;
    }
    sleep 0.2
    [[ ! -s "$T/byte-5" ]]
  fi
done
touch "$T/release"
for _ in {1..60}; do
  test "$(r ls --json)" = '[]' && break
  sleep 0.05
done
printf 'Four active hosted outcomes held observer slots; fifth commit refused before any byte.\n'
