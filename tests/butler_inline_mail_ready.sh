#!/usr/bin/env bash
# One disposable daemon and a real registered harness. The harness polls for
# requests only when this test declares it ready and consumes actual CLI bytes.
set -euo pipefail
REPO=$(cd "$(dirname "$0")/.." && pwd -P)
REMUDA_BIN=${REMUDA_BIN:-remuda}
REMUDA_BIN=$(command -v "$REMUDA_BIN")
source "$REPO/tests/lib/isolated_env.sh"
isolated_env_prepare rmail ready
export XDG_STATE_HOME="$T/state" XDG_CACHE_HOME="$T/cache"
export REMUDA_BUTLER_OPERATOR_MAILBOX_ID=01ARZ3NDEKTSV4RRFFQ69G5FAV
mkdir -p "$XDG_STATE_HOME" "$XDG_CACHE_HOME" "$XDG_DATA_HOME/remuda/mods/butler"
cp "$REPO/extension.toml" "$XDG_DATA_HOME/remuda/mods/butler/extension.toml"
cp -R "$REPO/packages" "$XDG_DATA_HOME/remuda/mods/butler/packages"
cat > "$T/harness.py" <<'PY'
import json
import pathlib
import subprocess
import sys
import time

root, binary, server = sys.argv[1:]
root = pathlib.Path(root)
command = root / 'harness-command.json'
result = root / 'harness-result.json'
while True:
    try:
        call = json.loads(command.read_text())
    except FileNotFoundError:
        time.sleep(0.03)
        continue
    command.unlink()
    response = subprocess.run([binary, '-s', server, 'butler', *call['argv']],
                              input=call.get('stdin', ''), capture_output=True, text=True, timeout=10)
    temporary = result.with_suffix('.tmp')
    temporary.write_text(json.dumps(dict(code=response.returncode,
                                          stdout=response.stdout, stderr=response.stderr)))
    temporary.replace(result)
PY
lua_eval() { "$REMUDA_BIN" -s "$S" -e "$1"; }
start_daemon() {
  "$REMUDA_BIN" -s "$S" daemon >"$T/daemon.log" 2>&1 &
  ISOLATED_DAEMON_PID=$!
  for _ in $(seq 50); do [[ -S "$REMUDA_RUNTIME_DIR/remuda/$S.sock" ]] && break; sleep 0.1; done
  [[ -S "$REMUDA_RUNTIME_DIR/remuda/$S.sock" ]] || { cat "$T/daemon.log" >&2; exit 1; }
  isolated_env_check_daemon
  lua_eval "remuda._butler_argv={'$(command -v python3)','$T/harness.py','$T','$REMUDA_BIN','$S'};
    remuda._butler_skip_relay=true; return remuda.exec('butler')" >/dev/null
}
stop_daemon() {
  "$REMUDA_BIN" -s "$S" stop -f >/dev/null
  wait "$ISOLATED_DAEMON_PID" || true
  ISOLATED_DAEMON_PID=
}
start_daemon
python3 - "$REMUDA_BIN" "$S" "$T" "$T/restart-proof.json" <<'PY'
import json
import pathlib
import re
import subprocess
import sys
import time

binary, server, directory, saved = sys.argv[1:]
root = pathlib.Path(directory)

def lua(code):
    reply = subprocess.run([binary, '-s', server, '-e', code], text=True, capture_output=True, timeout=8)
    assert reply.returncode == 0, reply.stderr
    return reply.stdout.strip()

def call(*argv, stdin=''):
    output = root / 'harness-result.json'
    pending = root / 'harness-command.tmp'
    pending.write_text(json.dumps(dict(argv=argv, stdin=stdin)))
    pending.replace(root / 'harness-command.json')
    deadline = time.monotonic() + 10
    while not output.exists():
        assert time.monotonic() < deadline, 'registered harness did not answer'
        time.sleep(0.03)
    result = json.loads(output.read_text())
    output.unlink()
    return result

def success(result):
    assert result['code'] == 0, result
    return json.loads(result['stdout'])

def reject(result, reason):
    assert result['code'] != 0 and reason in result['stderr'] + result['stdout'], result

def send(text):
    return lua("local a=assert(remuda._butler_bus.agents.butler); "
               "return remuda._butler_operator_mail({kind='send', session=a.session_name, "
               "instance_id=a.instance_id, text=" + json.dumps(text, ensure_ascii=False) + "}).message_id")

def unread(message_id):
    return lua("local id=remuda._butler_bus.agents.butler.id; "
               f"return remuda._butler_mail.operator_message(id,'{message_id}').is_read") == '0'

first_text = '지금 준비되어 있으면 이 작업을 수행해 주세요.'
first = send(first_text)
assert unread(first), 'mail must stay unread before an agent declares readiness'
pulled = success(call('inbox-ready', 'pull'))
assert pulled['status'] == 'full' and pulled['message_id'] == first, pulled
assert pulled['text'].startswith(first_text + '\n\nmessage from user at '), pulled
assert re.search(r'at \d{4}-\d\d-\d\dT\d\d:\d\d:\d\dZ · reply to ' + first + '$', pulled['text']), pulled
assert unread(first), 'reservation must precede delivery without marking read'
assert success(call('inbox-ready', 'pull')) == {'status': 'empty'}, 'an uncertain result must not be sent again'
wrong = subprocess.run([binary, '-s', server, 'butler', 'inbox-ready', 'confirm', pulled['attempt_id'], '-'],
                       input=pulled['text'], text=True, capture_output=True, timeout=8)
assert wrong.returncode != 0 and 'exact live registered Butler session' in wrong.stderr, wrong.stderr
reject(call('inbox-ready', 'confirm', pulled['attempt_id'], '-', stdin=first_text), 'exact pulled text')
assert unread(first), 'a partial acknowledgment changed the read state'

lua("local db=remuda._butler_simple_inbox.db; assert(db:exec([[CREATE TEMP TRIGGER stop_inline "
    "BEFORE UPDATE OF confirmed ON inline_mail_attempts BEGIN SELECT RAISE(ABORT,'test rollback'); END]], {}))")
reject(call('inbox-ready', 'confirm', pulled['attempt_id'], '-', stdin=pulled['text']), 'test rollback')
assert unread(first), 'a failed confirmation must roll back the read'
lua("assert(remuda._butler_simple_inbox.db:exec('DROP TRIGGER stop_inline', {}))")
expected = dict(status='confirmed', message_id=first)
for _ in range(2):
    assert success(call('inbox-ready', 'confirm', pulled['attempt_id'], '-', stdin=pulled['text'])) == expected
assert not unread(first), 'a correlated full confirmation did not mark its delivered row read'

long_body = 'a' * 510 + '🧑‍💻한글' * 20
long_id = send(long_body)
preview = success(call('inbox-ready', 'pull'))
assert preview['status'] == 'preview' and preview['message_id'] == long_id, preview
assert preview['text'].startswith('a' * 510 + '…\n'), preview
assert f'remuda butler inbox {long_id}' in preview['text'], preview
reject(call('inbox-ready', 'confirm', preview['attempt_id'], '-', stdin=preview['text']), 'preview cannot mark mail read')
assert unread(long_id), 'preview should stay unread'
manual = call('inbox', long_id)
assert manual['code'] == 0 and long_body in manual['stdout'], manual
assert not unread(long_id), 'manual inbox fallback did not mark the full message read'

lost = send('응답 유실 뒤에도 같은 본문은 한 번만 예약합니다.')
lost_pull = success(call('inbox-ready', 'pull'))
assert lost_pull['status'] == 'full' and lost_pull['message_id'] == lost and unread(lost)
instance = lua('return remuda._butler_bus.agents.butler.instance_id')
pathlib.Path(saved).write_text(json.dumps(dict(pull=lost_pull, instance=instance)))
print(pulled['text'])
PY
stop_daemon
start_daemon
python3 - "$REMUDA_BIN" "$S" "$T" <<'PY'
import json
import pathlib
import subprocess
import sys
import time

binary, server, directory = sys.argv[1:]
root = pathlib.Path(directory)
saved = json.loads((root / 'restart-proof.json').read_text())

def lua(code):
    return subprocess.check_output([binary, '-s', server, '-e', code], text=True, timeout=8).strip()

def call(*argv, stdin=''):
    output = root / 'harness-result.json'
    pending = root / 'harness-command.tmp'
    pending.write_text(json.dumps(dict(argv=argv, stdin=stdin)))
    pending.replace(root / 'harness-command.json')
    deadline = time.monotonic() + 10
    while not output.exists():
        assert time.monotonic() < deadline, 'replacement harness did not answer'
        time.sleep(0.03)
    result = json.loads(output.read_text())
    output.unlink()
    return result

assert lua('return remuda._butler_bus.agents.butler.instance_id') != saved['instance']
assert json.loads(call('inbox-ready', 'pull')['stdout']) == {'status': 'empty'}, 'restart resent uncertain input'
payload = saved['pull']
wrong = call('inbox-ready', 'confirm', payload['attempt_id'], '-', stdin=payload['text'])
assert wrong['code'] != 0 and 'not current' in wrong['stdout'] + wrong['stderr'], wrong
message_id = payload['message_id']
assert lua("local a=remuda._butler_bus.agents.butler; "
           f"return remuda._butler_mail.operator_message(a.id,'{message_id}').is_read") == '0'
manual = call('inbox', message_id)
assert manual['code'] == 0 and '응답 유실 뒤에도' in manual['stdout'], manual
print('ready, exact receipt, UTF-8 preview, rollback, same-instance admission and restart passed')
PY
