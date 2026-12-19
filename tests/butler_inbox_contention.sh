#!/usr/bin/env bash
# Two authenticated Butler MCP members on a disposable daemon, with a real WAL writer or PTY.
set -euo pipefail
REPO=$(cd "$(dirname "$0")/.." && pwd -P)
REMUDA_BIN=$(command -v "${REMUDA_BIN:-remuda}")
source "$REPO/tests/lib/isolated_env.sh"
isolated_env_prepare io io
export XDG_STATE_HOME="$T/state"
export REMUDA_NO_UPDATE_CHECK=1 REMUDA_MCP_TRACE=1
export IO_ROOT="$T" IO_SERVER="$S" IO_BINARY="$REMUDA_BIN"
mode=${1:-bounded}
case "$mode" in
  pty) export REMUDA_EXPERIMENTAL_SESSION_HOST=1 ;;
  baseline|bounded|async) export REMUDA_EXPERIMENTAL_SESSION_HOST=0 ;;
  *) exit 2 ;;
esac
mkdir -p "$XDG_DATA_HOME/remuda/mods/butler"
cp -R "$REPO/extension.toml" "$REPO/packages" "$XDG_DATA_HOME/remuda/mods/butler/"
r() { "$REMUDA_BIN" -s "$S" "$@"; }
wait_file() {
  local i
  for i in $(seq 1 480); do [[ -s "$1" ]] && return; sleep 0.025; done
  echo "Timed out waiting for $1" >&2
  return 1
}
r daemon </dev/null >"$T/daemon.log" 2>&1 &
ISOLATED_DAEMON_PID=$!
for _ in $(seq 1 100); do [[ -S "$REMUDA_RUNTIME_DIR/remuda/$S.sock" ]] && break; sleep 0.05; done
isolated_env_check_daemon
if [[ "$mode" == async ]]; then
  [[ $(r -e 'return tostring(remuda.db.capabilities().async_work == true and remuda.fs.read_regular_async ~= nil)') == true ]]
fi
r -e "
  local run = remuda.process.run
  remuda.process.run = function(request)
    if request.argv[1] == 'codex' then return {code=0,timed_out=false,stdout='[]',stderr=''} end
    return run(request)
  end
  remuda._butler_argv = {'/bin/sh','-i'}
  remuda._butler_skip_relay = true
  remuda.exec('butler')
  remuda._butler_agent_builders.fake = function() return {'/bin/sh','-i'} end
  remuda.butler.project_home('$T/topics')
  remuda._butler_launch('fake','alice')
" >/dev/null
for _ in $(seq 1 80); do
  [[ $(r -e 'return tostring(remuda._butler_bus.agents.alice ~= nil)') == true ]] && break
  sleep 0.1
done

cat > "$T/ask" <<'SH'
#!/usr/bin/env bash
set -euo pipefail
unset REMUDA_SESSION_CAPABILITY
name=$1
now() { perl -MTime::HiRes=clock_gettime,CLOCK_MONOTONIC -e 'print int(clock_gettime(CLOCK_MONOTONIC)*1000)'; }
before=$(now)
"$IO_BINARY" -s "$IO_SERVER" mcp <"$IO_ROOT/request" >"$IO_ROOT/$name.json" &
bridge=$!
echo "$bridge" >"$IO_ROOT/$name.pid"
wait "$bridge"
printf '%d\n' "$(($(now) - before))" >"$IO_ROOT/$name.ms"
SH
chmod 700 "$T/ask"
printf '%s\n' '{"jsonrpc":"2.0","id":1,"method":"tools/call","params":{"name":"butler_inbox","arguments":{}}}' >"$T/request"
ask() { r send "$1" "$T/ask $2" >/dev/null; }
good() {
  wait_file "$T/$1.ms"
  grep -q '"isError":false' "$T/$1.json"
}
ask butler initial
good initial
if [[ "$mode" != pty ]]; then r butler send butler 'private audit anchor' >/dev/null; fi
ask alice warm
good warm

if [[ "$mode" == pty ]]; then
  [[ $(r -e 'return tostring(remuda._inline_input_prepare ~= nil and remuda._inline_input_recover ~= nil)') == true ]]
  cat >"$T/held-child" <<'SH'
#!/bin/sh
stty raw -echo
printf 'private PTY fixture ready\r\n'
printf ready >"$IO_ROOT/writer-ready"
dd bs=1 count=1 of="$IO_ROOT/first-byte" 2>/dev/null
for i in $(seq 1 480); do
  [ ! -f "$IO_ROOT/released" ] || exit 0
  sleep 0.025
done
exit 1
SH
  chmod 700 "$T/held-child"
  r -e "remuda._fixture_inline_tick = remuda._butler_inline_mail.tick
    remuda._butler_inline_mail.tick = function() end
    remuda._butler_agent_builders.claude = function() return {'$T/held-child'} end
    return remuda._butler_launch('claude', 'writer')" >/dev/null
  wait_file "$T/writer-ready"
  # Consume the bootstrap welcome before enabling the automatic route. The
  # operation under test starts with a live, ready target and its own mail.
  r -e 'local target = assert(remuda._butler_bus.agents.writer)
    remuda._butler_mail.inbox(target.id)
    remuda._butler_inline_mail.tick = remuda._fixture_inline_tick' >/dev/null
  # The general daemon ticker is only the fallback. The active input
  # timer must finish admission even when this callback is delayed.
  r -e 'assert(type(remuda.every) == "function")
    remuda._fixture_inline_poll = remuda._butler_inline_mail.poll
    remuda._butler_inline_mail.poll = function() end' >/dev/null
  r butler send writer 'private PTY overlap fixture' >/dev/null
  if ! wait_file "$T/first-byte"; then
    grep inline_offer "$XDG_CONFIG_HOME/remuda/session-trace.log" | tail -14 >&2 || true
    exit 1
  fi
  r -e 'remuda._butler_inline_mail.poll = remuda._fixture_inline_poll
    remuda._fixture_inline_poll = nil' >/dev/null
  pty_db=$(find "$XDG_STATE_HOME" -name inbox.db -type f -print)
  writer_attempt() {
    sqlite3 -cmd '.timeout 1000' "$pty_db" "SELECT p.attempt_id
      FROM inline_pty_admissions p JOIN inline_mail_attempts a USING (attempt_id)
      WHERE p.session_name = 'writer' AND a.confirmed = 0;"
  }
  admitted=$(writer_attempt)
  [[ "$admitted" =~ ^[0-9a-f]{32}$ ]]
  ask alice pty_overlap
  good pty_overlap
  [[ $(cat "$T/pty_overlap.ms") -lt 2000 ]]
  [[ $(wc -l < "$T/pty_overlap.json") -eq 1 ]]

  inline_module="$XDG_DATA_HOME/remuda/mods/butler/packages/butler/inline_mail.lua"
  cp "$inline_module" "$T/inline-original.lua"
  { printf "error('private reload barrier')\n"; cat "$T/inline-original.lua"; } > "$inline_module"
  r -e 'local previous = remuda._butler_inline_mail
    local ok, err = pcall(remuda.reload, "butler")
    assert(not ok and tostring(err):find("private reload barrier",1,true), tostring(err))
    assert(remuda._butler_inline_mail == previous)' >/dev/null
  cp "$T/inline-original.lua" "$inline_module"
  r -e 'local previous = remuda._butler_inline_mail
    remuda.reload("butler")
    assert(remuda._butler_inline_mail ~= previous)' >/dev/null
  [[ $(writer_attempt) == "$admitted" ]]
  ask alice pty_reloaded
  good pty_reloaded
  [[ $(cat "$T/pty_reloaded.ms") -lt 2000 ]]
  printf 'PTY overlap ms: B=%s, B after reload=%s, same durable attempt\n' \
    "$(cat "$T/pty_overlap.ms")" "$(cat "$T/pty_reloaded.ms")"
  touch "$T/released"
  # Let the fixture child exit normally before the cleanup stops its daemon.
  for _ in $(seq 1 80); do
    if ! r ls --json | grep -q '"writer"'; then break; fi
    sleep 0.05
  done
  exit 0
fi

db=$(find "$XDG_STATE_HOME" -name inbox.db -type f -print)
[[ -n "$db" && -f "$db" ]]
counts() {
  sqlite3 "$db" 'SELECT count(*) FROM simple_inbox WHERE is_read=0; SELECT count(*) FROM read_receipt_intents;'
}
before=$(counts)
cat >"$T/hold" <<'SH'
#!/bin/sh
echo ready >"$IO_ROOT/held"
for i in $(seq 1 850); do [ ! -f "$IO_ROOT/released" ] || exit 0; sleep 0.025; done
exit 1
SH
chmod 700 "$T/hold"
{
  printf 'BEGIN IMMEDIATE;\n.shell %s\nROLLBACK;\n' "$T/hold" | sqlite3 "$db"
} &
holder=$!
wait_file "$T/held"
ask butler a
wait_file "$T/a.pid"
phase="request=$(cat "$T/a.pid")-"
for _ in $(seq 1 160); do
  (grep -F "$phase" "$T/daemon.log" | grep -q 'phase=lua_dispatch') && break
  sleep 0.025
done
grep -F "$phase" "$T/daemon.log" | grep -q 'phase=lua_dispatch'
ask alice b
wait_file "$T/b.ms"
wait_file "$T/a.ms"
[[ "$(counts)" == "$before" ]]
printf 'SQLite overlap ms: A=%s B=%s\n' "$(cat "$T/a.ms")" "$(cat "$T/b.ms")"
cat "$T/a.json" "$T/b.json"
if [[ "$mode" == baseline ]]; then
  [[ $(cat "$T/a.ms") -ge 4000 && $(cat "$T/b.ms") -ge 2000 ]]
else
  good b
  grep -q 'busy:' "$T/a.json"
  if [[ "$mode" == async ]]; then grep -q '"isError":true' "$T/a.json"; fi
  [[ $(cat "$T/a.ms") -lt 2000 && $(cat "$T/b.ms") -lt 2000 ]]
fi
touch "$T/released"
wait "$holder"
ask butler recovered
good recovered
grep -q 'private audit anchor' "$T/recovered.json"
[[ $(sqlite3 "$db" 'SELECT count(*) FROM simple_inbox WHERE is_read=0') == 0 ]]
if [[ $(r -e 'return tostring(remuda.fs.read_regular_async ~= nil)') == true ]]; then
  member_cwd=$(r -e 'return remuda._butler_bus.agents.alice.cwd')
  [[ "$member_cwd" == "$T/"* && -d "$member_cwd" ]]
  printf '%s\n' 'regular file report from Alice' > "$member_cwd/report.txt"
  r send alice ""$REMUDA_BIN" -s $S butler send-to-leader --file "$member_cwd/report.txt" >$T/report.log 2>&1; echo \$? >$T/report.rc"
  wait_file "$T/report.rc"
  [[ $(cat "$T/report.rc") == 0 ]] || { cat "$T/report.log" >&2; exit 1; }
  ask butler file_report
  good file_report
  grep -q 'regular file report from Alice' "$T/file_report.json"
  mkfifo "$member_cwd/no-writer"
  r send alice ""$REMUDA_BIN" -s $S butler send-to-leader --file "$member_cwd/no-writer" >$T/fifo.log 2>&1; echo \$? >$T/fifo.rc"
  ask butler fifo_overlap
  good fifo_overlap
  wait_file "$T/fifo.rc"
  [[ $(cat "$T/fifo.rc") -ne 0 && $(cat "$T/fifo_overlap.ms") -lt 2000 ]]
  grep -Eqi 'regular file|unsupported file type' "$T/fifo.log"
  printf 'File without a writer refused; B=%s ms\n' "$(cat "$T/fifo_overlap.ms")"
  sampled=false
  for _ in $(seq 1 60); do
    sampled=$(r -e 'return tostring(remuda.daemon.cached_metrics() ~= nil)')
    [[ "$sampled" == true ]] && break
    sleep 0.05
  done
  [[ "$sampled" == true ]]
fi

if [[ "$mode" == async ]]; then
  audit=$(r -e "
    remuda._butler_guard_dir = '$T/guard-fixture'
    local original, times = remuda.fs.lock, 0
    remuda.fs.lock = function() times = times + 1; return nil, 'held' end
    local ok, why = remuda.butler.guard_policy.append({
      session = 'butler', kind = 'test', event = 'test', class = 'other', summary = 'audit lock fixture',
    })
    remuda.fs.lock = original
    return tostring(ok == nil and tostring(why):find('audit log is busy', 1, true) ~= nil and times == 1)
  ")
  [[ "$audit" == true ]]
fi
echo PASS
