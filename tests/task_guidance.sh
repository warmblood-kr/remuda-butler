#!/usr/bin/env bash
set -euo pipefail
REPO=$(cd "$(dirname "$0")/.." && pwd)
REMUDA_BIN=${REMUDA_BIN:-remuda}
REMUDA_BIN=$(command -v "$REMUDA_BIN")
source "$REPO/tests/lib/isolated_env.sh"
isolated_env_prepare tsgui default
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
r -e 'remuda._butler_argv={"/bin/sh","-c","sleep 450"};remuda._butler_skip_relay=true;remuda._butler_readiness_timeout=1;remuda.exec("butler");remuda._butler_agent_builders.codex=function() return {"/bin/sh","-c","sleep 450"} end' >/dev/null
task() { r butler task "$@"; }
new_task() { task create "$1" | awk 'NR==1 {print $1}'; }
seat() { task seat "$1" "$2" codex default "$3" - "Handle $2"; }
version() { r -e "return remuda.butler.task_team.get('$1').version"; }
use_rule() { task configure "$1" "$2" "$(version "$1")"; }
a=$(new_task Alpha)
b=$(new_task Beta)
c=$(new_task Gamma)
seat "$a" writer -
seat "$a" reviewer writer
seat "$b" writer -
seat "$b" reviewer writer
seat "$c" editor -
product=$(task learn "$a" product Alpha 'Alpha vocabulary')
process=$(task learn "$a" process Signoff 'Confirm before release')
role=$(task learn "$a" role:reviewer Calendar 'Validate dates')
before=$(version "$a")
use_rule "$a" "$product"
if task configure "$a" "$role" "$before"; then exit 1; fi
use_rule "$a" "$role"
use_rule "$b" "$role"
use_rule "$b" "$process"
use_rule "$c" "$product"
if use_rule "$c" "$role"; then exit 1; fi
r -e "local t=remuda.butler.task_team
 local function has(id,role,needle) return t.instructions(t.get(id),role):find(needle,1,true) end
 assert(has('$a','writer','Alpha vocabulary') and not has('$a','writer','Validate dates'))
 assert(has('$b','reviewer','Validate dates') and not has('$b','reviewer','Alpha vocabulary'))
 assert(has('$c','editor','Alpha vocabulary') and has('$b','writer','Confirm before release'))"
use_rule "$b" "$role"
r -e "local t=remuda.butler.task_team
 assert(not t.instructions(t.get('$b'),'reviewer'):find('Validate dates'))
 assert(t.instructions(t.get('$a'),'reviewer'):find('Validate dates'))"
echo 'G4 guidance scoped by product, process and role'
seat "$a" lead -
seat "$a" editor lead
task seat "$a" reviewer codex default writer editor "Check facts" missing-guide
v=$(version "$a")
if task template "$a" Old - "$before"; then exit 1; fi
if task template "$a" Wrong missing "$v"; then exit 1; fi
saved=$(task template "$a" Editors reviewer "$v")
d=$(new_task Delta)
if task begin "$(r -e 'return remuda._butler_new_ulid()')" "$saved" Auto; then exit 1; fi
token=$(r -e "return remuda.butler.task_team.compose({ID='$d',PATTERN='local:$saved',GUIDE='-'}).token")
task apply "$d" "local:$saved" - "$token"
r -e "local t=remuda.butler.task_team.get('$d')
 assert(#t.roles==4 and not t.instructions and not t.guidance)
 assert(#remuda.butler.task_execution.list('$d')==0 and #remuda.butler.task_roles.rows('$d')==0)
 local seats={}
 for _,s in ipairs(t.roles) do seats[s.role]=s end
 assert(seats.reviewer.report=='writer' and seats.reviewer.peers=='editor')
 assert(seats.reviewer.prompt=='Check facts' and seats.reviewer.skill=='missing-guide')
 assert(seats.writer.prompt~='Handle writer')"
echo 'I5 private team keeps selected prompts and no execution'
if task fresh "$a" writer "$before"; then exit 1; fi
task fresh "$a" lead "$v"
task fresh "$a" writer "$v"
if task fresh "$a" reviewer "$v"; then exit 1; fi
task fresh "$a" editor "$v"
if task fresh "$a" writer "$v"; then exit 1; fi
r -e "local rows=remuda.butler.task_execution.list('$a');assert(#rows==3)
 remuda._before_repair={}
 for _,r in ipairs(rows) do assert(r.run);remuda._before_repair[r.role]=r.run end
 assert(remuda.vfs.put('remuda:///butler/skills/missing-guide.md','Check the original source'))"
task fresh "$a" reviewer "$v"
r -e "local rows=remuda.butler.task_execution.list('$a');assert(#rows==4)
 local dirs={}
 for _,r in ipairs(rows) do
   assert(r.run and (r.role=='reviewer' or remuda._before_repair[r.role]==r.run))
   assert(not dirs[r.workspace.dir]);dirs[r.workspace.dir]=true
 end
 local preview=remuda.butler.task_execution.preview({ID='$a',ROLE='reviewer'})
 assert(preview.summary:find('Validate dates') and preview.reporting=='online')"
echo 'G5 four seats; missing skill repaired without replacing siblings'

# Changing the next launch plan must leave live seats in place.
seat "$a" editor lead
r -e "for _,row in ipairs(remuda.butler.task_execution.list('$a')) do
 assert(row.changed and row.run and row.launched_by and not row.recovery) end"
r -e 'remuda._butler_reconcile=function() end; for _,s in ipairs(remuda.ls()) do pcall(remuda.close,s.name) end'
r stop -f
wait "$ISOLATED_DAEMON_PID" || true
r daemon >"$T/restart.log" 2>&1 &
ISOLATED_DAEMON_PID=$!
for _ in $(seq 70); do [[ -S "$REMUDA_RUNTIME_DIR/remuda/$S.sock" ]] && break; sleep 0.1; done
isolated_env_check_daemon
task browse "$a" | grep -q '"changed":true'
r -e 'remuda._butler_agent_builders.codex=function() return {"/bin/sh","-c","sleep 120"} end'
r -e "local e=remuda.butler.task_execution
 local rows=e.list('$a');assert(#rows==4)
 for _,row in ipairs(rows) do
   assert(not row.run and not row.recovery)
   if row.role=='editor' then
     remuda._editor_dir=row.workspace.dir
     e.activate({ID='$a',ROLE=row.role,REVISION=row.approval,PREVIOUS=row.previous})
   end
 end"
r -e "for _,row in ipairs(remuda.butler.task_execution.list('$a')) do
 if row.role=='editor' then assert(row.run and not row.changed and row.workspace.dir==remuda._editor_dir)
 else assert(not row.run) end end"
echo 'H5 restored only the requested role after daemon restart'
