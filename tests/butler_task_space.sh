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
printf '#!/bin/sh\nsleep 150\n' >"$T/member.sh"
fixture() { r -e "return (assert(loadfile([[$REPO/tests/fixtures/task_handoff.lua]])))('$1')"; }
fixture boot >/dev/null
fixture launch >/dev/null
for _ in $(seq 80); do if fixture selected >/dev/null 2>&1; then break; fi; sleep 0.1; done
task() { r butler task "$@"; }
task --help | grep -F "create"
id=$(task create 'Windows setup' | awk '{print $1}')
second=$(task create 'Windows setup' | awk '{print $1}')
[[ -n $id && $id != "$second" ]]
task list | grep -F "$id  Windows setup"
task browse | grep -F "Windows setup"
task show "$id" | grep -F "remuda:///tasks/$id/artifacts/"
if task show '../bad'; then exit 1; fi
msg=$(r butler send alice "private brief" | awk '/^queued / {print $2}')
task link "$id" developer "$msg"
# Use actual registered identities at the Lua action boundary.
member_task() {
  r -e "local a=remuda._butler_bus.agents['$1']; local m=remuda.butler.task_space; return m.cli(remuda.cli.parse(m.spec,{$2}),{tag='member',id=a.id,instance_id=a.instance_id})"
}
ticket=$(task browse "$second" | sed -n 's/.*"ticket":"\([[:alnum:]]*\)".*/\1/p')
for i in 1 2; do task record "$second" "$ticket" "private reminder"; done
if task record "$second" "$ticket" "replaced"; then exit 1; fi
if member_task alice "'record','$second','$ticket','private reminder'"; then exit 1; fi
if member_task alice "'browse','$second'" | grep -F 'private reminder'; then exit 1; fi
personal=$(task browse "$second")
[[ $(grep -o 'private reminder' <<< "$personal" | wc -l) -eq 1 && "$personal" == *'"executions":[]'* ]]
pages=$(task create 'Journal pages' | awk '{print $1}')
task seat "$pages" review codex default - - "Review only"
task record "$pages" "$ticket" "first question"
task queue "$pages" "$ticket" review
r -e "for i=1,50 do remuda.butler.task_journal.record({ID='$pages',ENTRY=remuda._butler_new_ulid(),TEXT='row '..i}) end; return 'seeded journal'"
page=$(task browse "$pages")
cursor=$(sed -n 's/.*"older":"\([[:alnum:]]*\)".*/\1/p' <<< "$page")
[[ -n "$cursor" && "$page" != *'first question'* && "$page" == *'"pending":1'* ]] || { echo "Expected a recent page and one pending question"; exit 1; }
r -e "remuda.butler.task_journal.record({ID='$pages',ENTRY=remuda._butler_new_ulid(),TEXT='later'}); return 'inserted between pages'"
older=$(task browse "$pages" "$cursor")
[[ "$older" == *'first question'* && "$older" == *'"role":"review"'* && "$older" != *'"older":'* && "$older" != *'row 1"'* ]] || { echo "Expected the original review alone on the last page"; exit 1; }
if task browse "$second" "$cursor"; then exit 1; fi
if member_task alice "'browse','$pages','$cursor'"; then exit 1; fi
instance=$(fixture selected)
handoff() { r butler task-handoff "$1" bob --instance "$instance" --request-id old-1 --json "Read notes"; }
if handoff "$id"; then exit 1; fi
receipt=$(handoff "$msg")
[[ "$receipt" == "$(handoff "$msg")" && "$receipt" == *committed* ]]
member_task alice "'mine'" | grep -F "$msg"
member_task alice "'recall','$id','$msg'" | grep -F 'private brief'
if member_task bob "'recall','$id','$msg'" >"$T/denied" 2>&1; then exit 1; fi
if grep -F 'private brief' "$T/denied"; then exit 1; fi
if member_task alice "'complete','$id'"; then exit 1; fi
if task link "$id" developer "$second"; then exit 1; fi
offer() { task offer "$id" developer bob "$instance" offer-1 "Approved brief"; }
task note "$id" developer "Reproduce on clean install" "Check Windows"
result=$(offer)
[[ "$result" == "$(offer)" ]]
if task offer "$id" developer bob "$instance" offer-2 "Second"; then exit 1; fi
pending=$(member_task bob "'mine'" | awk '/pending/ {print $NF}')
[[ -n $pending && $result == *"$pending"* ]]
member_task alice "'mine'" | grep -F "$msg"
if member_task alice "'accept','$id','developer','$pending'"; then exit 1; fi
member_task bob "'accept','$id','developer','$pending'"
member_task bob "'accept','$id','developer','$pending'"
member_task bob "'mine'" | grep -F "$pending"
if member_task alice "'browse','$id'" | grep -F 'Check Windows'; then exit 1; fi
[[ "$result" == "$(offer)" ]]
[[ -z $(member_task alice "'mine'") ]]
task browse "$id" | grep -F "delivery $pending"
member_task bob "'context','$id','developer'" | grep -F "Check Windows"
if member_task alice "'context','$id','developer'"; then exit 1; fi
task seat "$id" lead codex default - - "Delegate"
task seat "$id" developer codex default lead - "Build"
task seat "$id" reviewer claude default lead developer "Check results"
task seat "$id" writer opencode default lead reviewer "Write"
task seat "$id" developer codex default lead reviewer "Build"
if task seat "$id" lead codex default developer - "Circular"; then exit 1; fi
pattern=$(task pattern "$id" developers)
guide=$(task guide "$id" alpha "Only product A")
other=$(task guide "$second" beta "Only product B")
task apply "$id" "$pattern" "$guide"
task apply "$second" "$pattern" -
template=$(task browse "$second")
[[ $(grep -o '"prompt":' <<< "$template" | wc -l) -eq 4 && "$template" != *'"guide":'* && "$template" == *'"executions":[]'* ]]
task apply "$second" "$pattern" "$other"
task browse "$second" | grep 'Only product B' | grep 'pattern_hash' | grep 'guide_hash'
if task browse "$id" | grep -F 'Only product B'; then exit 1; fi
repo="$T/work"
git init -q "$repo"
git -C "$repo" -c user.email=test@example.org -c user.name=Test commit --allow-empty -qm init
own=$(task isolate "$second" reviewer "$repo" codex)
task complete "$second"
archived=$(task retire "$second" reviewer "$own")
[[ -d "$archived" && -d "$repo" ]]
task reopen "$second"
task browse "$second" | grep -F "private reminder"
restore_rev=$(task browse "$second" | sed -n 's/.*"revision":"\([^"]*\)".*/\1/p')
task restore "$second" reviewer "$restore_rev"
task preview "$second" reviewer | grep -F 'Only product B'
[[ ! -e "$archived" && -d "${archived%.archived}" ]]
rev=$(task prepare "$id" developer "$repo" codex)
approval() { task preview "$1" "$2" | sed -n 's/.*"approval":"\([^"]*\)".*/\1/p'; }
token=$(approval "$id" developer)
task preview "$id" developer | grep 'Check Windows'
task seat "$id" writer opencode default lead reviewer "Update the changelog"
if task resume "$id" developer "$token"; then exit 1; fi
token=$(approval "$id" developer)
task preview "$id" developer | grep '"reporting":"pending"'
if task resume "$id" developer "$rev"; then exit 1; fi
touch "$repo/dirty"
if task resume "$id" developer "$token"; then exit 1; fi
mv "$repo/dirty" "$T/untracked"
run=$(task resume "$id" developer "$token")
[[ "$run" == task-* && "$run" == "$(task resume "$id" developer "$token")" ]]
task preview "$id" developer | grep -F "$run"
member_task "$run" "'mine'" | grep -F "$id"
review_run=$(task browse "$id" | sed -n 's/.*"run":"\([[:alnum:]]*\)".*/\1/p')
task record "$id" "$ticket" "why did installation fail?"
task queue "$id" "$ticket" developer
task browse "$id" | grep -F '"pending":1'
if task queue "$id" "$ticket" reviewer; then exit 1; fi
invite=$(task invite "$id" "$ticket" developer "$review_run")
[[ "$invite" == "$(task invite "$id" "$ticket" developer "$review_run")" ]]
# The queue entry and its invitation count as one pending question.
task browse "$id" | grep -F '"pending":1' | grep -F "$invite"
if member_task alice "'take','$id','$ticket','$review_run'"; then exit 1; fi
if member_task "$run" "'answer','$id','$ticket','$review_run','too soon'"; then exit 1; fi
member_task "$run" "'take','$id','$ticket','$review_run'" | grep -F 'why did installation fail?'
for i in 1 2; do member_task "$run" "'answer','$id','$ticket','$review_run','See log line 24'"; done
if member_task "$run" "'answer','$id','$ticket','$review_run','overwrite'"; then exit 1; fi
task browse "$id" | grep -F 'See log line 24' | grep -F '"pending":0'
follow=$(task browse "$id" | sed -n 's/.*"ticket":"\([[:alnum:]]*\)".*/\1/p')
if task follow "$second" "$follow" "$ticket" "wrong task"; then exit 1; fi
for i in 1 2; do task follow "$id" "$follow" "$ticket" "Check build B"; done
if task follow "$id" "$follow" "$ticket" "overwrite"; then exit 1; fi
task browse "$id" | grep -F '"pending":1' | grep -F '"reply":"See log line 24"'
plain=$(task create "First local task" | awk '{print $1}')
mkdir "$T/plain"
attempt=$(r -e "local id=remuda._butler_new_ulid(); local db=remuda.butler.task_roles.db()
  assert(db:exec([[INSERT INTO task_runs(id,task,role,rev,alias) VALUES(?,?,?,?,?)]],
  {id,'$plain','assistant','old','task-'..id:lower()})); return id")
if task reconcile "$plain" assistant wrong; then exit 1; fi
task reconcile "$plain" assistant "$attempt" | grep 'No active session'
for attempt in 1 2; do task start "$plain" "$T/plain" codex "Check local setup"; done
task browse "$plain" | grep -F 'Check local setup' | grep -F '"status":"running"'
if task start "$plain" "$T/plain" codex "Different request"; then exit 1; fi
[[ $(task browse "$plain" | grep -o '"status":"running"' | wc -l) -eq 1 ]]
plain_rev=$(task browse "$plain" | sed -n 's/.*"revision":"\([^"]*\)".*/\1/p')
mkdir "$T/review"
echo keep > "$T/review/user.txt"
if task folder "$plain" review "$T/review"; then exit 1; fi
task seat "$plain" review codex default - - "Check the local notes"
task preview "$plain" assistant | grep -F "$T/plain"
task browse "$plain" | grep -F '"role":"assistant"' | grep -F '"role":"review"'
if task folder "$plain" review "$T/plain"; then exit 1; fi
if task folder "$plain" review "$repo"; then exit 1; fi
if member_task alice "'folder','$plain','review','$T/review'"; then exit 1; fi
folder_rev=$(task folder "$plain" review "$T/review")
folder_ok=$(approval "$plain" review)
mkdir "$T/review/.git"
if task resume "$plain" review "$folder_ok"; then exit 1; fi
rmdir "$T/review/.git"
task preview "$plain" review | grep -F "Check the local notes"
task resume "$plain" review "$folder_ok"
if task folder "$plain" review "$T/review"; then exit 1; fi
[[ $(task browse "$plain" | grep -o '"status":"running"' | wc -l) -eq 2 ]]
task complete "$plain"
if task retire "$plain" review "$folder_rev"; then exit 1; fi
grep -F keep "$T/review/user.txt"
if task retire "$plain" assistant "$plain_rev"; then exit 1; fi
[[ -d "$T/plain" ]]
if member_task alice "'browse','$plain'" | grep 'Check local setup'; then exit 1; fi
first=$(printf 'v1' | task save "$id" notes.md -)
[[ $(r vfs get "$first" --local) == v1 ]]
if printf 'oops' | task save "$id" ../bad -; then exit 1; fi
task complete "$id"
task complete "$id"
[[ $(task show "$id" | grep -c '  completed$') == 1 ]]
if printf 'oops' | task save "$id" notes.md -; then exit 1; fi
task show "$id" | grep -F '[completed]'
task browse "$id" | grep -F "completed"
printf 'changed' > "$T/change"
r vfs put "$T/change" "$first" || [[ $? == 75 ]]
[[ $(r vfs get "$first" --local) == changed ]]
task browse "$id" | grep "Changed since review"
copy=$(task browse "$id" | sed -n 's/.*"copies":\["\([^"]*\)"\].*/\1/p')
[[ "$copy" == */.task/reviews/* && $(r vfs get "$copy" --local) == v1 ]]
if task retire "$id" developer "$rev"; then exit 1; fi
task reopen "$id"
latest=$(printf 'v2' | task save "$id" notes.md -)
[[ "$first" != "$latest" && $(r vfs get "$first" --local) == changed ]]
task show "$id" | grep -F "$latest"
task show "$second" | grep -F '[open]'
# All four use the fixture builder. Never launch an installed agent.
git clone -q --local "$repo" "$T/team-source"
team=$(task create 'Resume review alone' | awk '{print $1}')
for role in lead dev review docs; do
  boss=lead
  if [[ $role == lead ]]; then boss=-; fi
  task seat "$team" "$role" codex default "$boss" - "Check $role"
done
for role in lead dev review docs; do
  task isolate "$team" "$role" "$T/team-source" codex >"$T/$role.rev"
  approved=$(approval "$team" "$role")
  task activate "$team" "$role" "$approved" -
  if task activate "$team" "$role" "$approved" -; then exit 1; fi
done
[[ $(task browse "$team" | grep -o '"status":"running"' | wc -l) -eq 4 ]]
printf reviewed | task save "$team" review.md -
task complete "$team"
if task retire "$team" lead "$(cat "$T/lead.rev")"; then exit 1; fi
r -e 'remuda._butler_reconcile = function() end; for _, s in ipairs(remuda.ls()) do pcall(remuda.close, s.name) end'
r stop -f
wait "$ISOLATED_DAEMON_PID" || true
r daemon >"$T/restart.log" 2>&1 &
ISOLATED_DAEMON_PID=$!
for _ in $(seq 70); do [[ -S "$REMUDA_RUNTIME_DIR/remuda/$S.sock" ]] && break; sleep 0.1; done
isolated_env_check_daemon
task context "$id" developer | grep -F "Check Windows"
task browse "$id" | grep -F 'inactive'
task retire "$plain" review "$folder_rev" | grep -F 'Kept existing workspace'
grep -F keep "$T/review/user.txt"
r -e 'remuda._butler_agent_builders.codex = function() return {"/bin/sh","-c","sleep 150"} end' >/dev/null
if [[ -f "$repo/.codex/config.toml" ]]; then
  cp "$repo/.codex/config.toml" "$T/saved"
  echo '# edit' >> "$repo/.codex/config.toml"
  if task resume "$id" developer "$token"; then exit 1; fi
  cp "$T/saved" "$repo/.codex/config.toml"
fi
if task pickup "$id" reviewer "$follow" "$token" "$review_run"; then exit 1; fi
task pickup "$id" developer "$follow" "$token" "$review_run"
if task pickup "$id" developer "$follow" "$token" "$review_run"; then exit 1; fi
replacement=$(task resume "$id" developer "$token")
[[ "$replacement" == task-* && "$replacement" != "$run" ]]
member_task "$replacement" "'mine'" | grep -F "$id"
task preview "$id" developer | grep -F "$replacement"
task browse "$id" | grep -F 'Check build B' | grep -F '"pending":1'
if member_task "$replacement" "'take','$id','$ticket','$review_run'"; then exit 1; fi
next_run=$(r -e "return remuda.butler.task_execution.list('$id')[1].run")
if member_task "$replacement" "'answer','$id','$follow','$review_run','late'"; then exit 1; fi
member_task "$replacement" "'take','$id','$follow','$next_run'" >"$T/question"
grep -F 'Check build B' "$T/question"
grep -F 'See log line 24' "$T/question"
if grep -F 'private brief' "$T/question"; then exit 1; fi
member_task "$replacement" "'answer','$id','$follow','$next_run','Build B passed'"
task browse "$id" | grep -F '"pending":0'
test_log() {
  printf '{"build":"%s","environment":"%s","procedure":"install","result":"%s","log":"exit %s"}' "$1" "$2" "$3" "$4" | task save "$id" "$1.json" -
}
baseline=$(test_log A Win11 fail 1)
wrong=$(test_log B Win10 pass 0)
candidate=$(test_log B Win11 pass 0)
prove() { member_task "$replacement" "'prove','$id','$follow','$next_run','$baseline','$1'"; }
if prove "$wrong"; then exit 1; fi
proof=$(prove "$candidate")
[[ "$proof" == "$(prove "$candidate")" ]]
if task approve "$id" "$follow" "$ticket"; then exit 1; fi
if member_task "$replacement" "'approve','$id','$follow','$proof'"; then exit 1; fi
task approve "$id" "$follow" "$proof"
task browse "$id" | grep -F '"approved":true' | grep -F '"build":"B"'
task complete "$id"
task reopen "$id"
task browse "$id" | grep -F '"approved":true' | grep -F '"build":"B"'
task preview "$id" developer | grep -F 'Only product A'
[[ $(r ls --json | grep -o 'task-[a-z0-9]*' | sort -u | wc -l) -eq 1 ]]
task show "$id" | grep -F "$first"
task show "$id" | grep -F "assignment $msg"
task browse "$id" | grep -F "delivery $pending"
task recall "$id" "$msg" | grep -F "private brief"
if task recall "$second" "$msg"; then exit 1; fi
for role in lead dev review docs; do
  task retire "$team" "$role" "$(cat "$T/$role.rev")"
done
task reopen "$team"
restore=$(r -e "local rows=remuda.butler.task_execution.list('$team')
  for _,item in ipairs(rows) do if item.role=='review' then return item.revision end end")
task restore "$team" review "$restore"
task resume "$team" review "$(approval "$team" review)"
task preview "$team" review | grep '"reporting":"pending"'
[[ $(task browse "$team" | grep -o '"status":"running"' | wc -l) -eq 1 ]]
task browse "$team" | grep 'review.md' | grep -F '"warnings":[]'
[[ $(task show "$id" | grep -c '  completed$') == 2 ]]
fork=01ARZ3NDEKTSV4RRFFQ69G5FAW
printf '{"id":"%s","parent":"root","state":"completed"}' "$fork" >"$T/fork"
r vfs put "$T/fork" "remuda:///tasks/$id/.task/events/$fork.json" || [[ $? == 75 ]]
if task complete "$id" >"$T/conflict" 2>&1; then exit 1; fi
grep 'Concurrent task transitions' "$T/conflict"
