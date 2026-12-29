#!/usr/bin/env bash
set -euo pipefail
trap 'echo "task flow failed at line $LINENO" >&2' ERR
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
ticket() { task browse | sed -n 's/.*"start_ticket":"\([[:alnum:]]*\)".*/\1/p'; }
check_card() {
  r -e "local item={id='$1',state='$2'}
    remuda.butler.task_journal.progress({item})
    assert($3,remuda.json.encode(item))"
}
run_for() { r -e "return remuda.butler.task_roles.db():query([[SELECT id FROM task_runs WHERE task=? AND role=? ORDER BY rowid DESC]],{'$1','$2'})[1].id"; }
member() {
 r -e "local a=remuda.butler.task_execution.verified('$1','$2','$3');local m=remuda.butler.task_space;return m.cli(remuda.cli.parse(m.spec,{$4}),{tag='member',id=a.member,instance_id=a.instance})"
}
key=$(ticket)
id=$(task begin "$key" codex '금요일 워크숍')
[[ -n $id && $(task begin "$key" codex '금요일 워크숍') == "$id" ]]
if task begin "$key" codex other; then exit 1; fi
task browse "$id" | grep -q '금요일 워크숍'
[[ $(task list | wc -l) -eq 1 ]]
if task list | grep -q '워크숍'; then exit 1; fi
check_card "$id" open 'item.waiting and not item.check_delivery and not item.chosen'
# Receipt and registration are not a start. Only this writer may report it.
run=$(run_for "$id" assistant)
msg=$(r -e "return remuda.butler.task_roles.find('$id','assistant').assignment")
report="'started','$id','$msg','$run'"
check_card "$id" open 'item.waiting and not item.work_started'
if task started "$id" "$msg" "$run"; then exit 1; fi
if member "$id" assistant "$run" "'started','$id','$key','$run'"; then exit 1; fi
if member "$id" assistant "$run" "'started','$id','$msg','$key'"; then exit 1; fi
for who in "id='wrong',instance_id=a.instance" "id=a.member,instance_id='wrong'"; do
  if r -e "local a=remuda.butler.task_execution.verified('$id','assistant','$run')
    local m=remuda.butler.task_space
    return m.cli(remuda.cli.parse(m.spec,{$report}),{tag='member',$who})"; then exit 1; fi
done
check_card "$id" open 'item.waiting and not item.work_started'
member "$id" assistant "$run" "$report"
member "$id" assistant "$run" "$report"
member "$id" assistant "$run" "'mine'" | grep -F "remuda butler task started $id $msg $run"
check_card "$id" open 'item.waiting and item.work_started'
# One outstanding decision per writer binding. Only the operator can resolve it.
qid=$(member "$id" assistant "$run" "'mine'" | awk '/remuda butler task ask / {print $(NF-2)}')
[[ -n "$qid" ]]
ask="'ask','$id','$msg','$run','$qid','Which day?','Calendar says Friday'"
if member "$id" assistant "$run" "'ask','$id','$msg','$run','$qid','Which day?','  '"; then exit 1; fi
if member "$id" assistant "$run" "'ask','$id','$key','$run','$qid','Which day?','Calendar'"; then exit 1; fi
member "$id" assistant "$run" "$ask"
member "$id" assistant "$run" "$ask"
if member "$id" assistant "$run" "'ask','$id','$msg','$run','$key','Other?','Calendar'"; then exit 1; fi
if member "$id" assistant "$run" "'ask','$id','$msg','$run','$qid','Changed?','Calendar'"; then exit 1; fi
if member "$id" assistant "$run" "'resolve','$id','$qid','Friday'"; then exit 1; fi
if task resolve "$id" "$key" Friday; then exit 1; fi
if task ask "$id" "$msg" "$run" "$qid" 'Which day?' 'Calendar says Friday'; then exit 1; fi
check_card "$id" open 'item.needs_decision and not item.work_started'
task browse "$id" | grep -Fq 'Calendar says Friday'
if member "$id" assistant "$run" "'browse','$id'" | grep -q '"inquiry"'; then exit 1; fi
if task resolve "$id" "$qid" ' '; then exit 1; fi
# J6: a question and an explicit obstacle are independent.
check_card "$id" open 'not item.blocked_by'
bid=$(member "$id" assistant "$run" "'mine'" | awk -F 'remuda butler task block ' 'NF==2 {split($2,args," "); print args[4]}')
[[ -n "$bid" ]]
block="'block','$id','$msg','$run','$bid','operator','Missing file','Upload notes'"
if task block "$id" "$msg" "$run" "$bid" operator Missing Upload; then exit 1; fi
for bad in "'other','Missing','Upload'" "'operator',' ','Upload'" "'writer','Missing',' '"; do
 if member "$id" assistant "$run" "'block','$id','$msg','$run','$bid',$bad"; then exit 1; fi
done
if member "$id" assistant "$run" "'block','$id','$key','$run','$bid','operator','Missing','Upload'"; then exit 1; fi
member "$id" assistant "$run" "$block"
member "$id" assistant "$run" "$block"
if member "$id" assistant "$run" "'block','$id','$msg','$run','$bid','writer','Other','Upload'"; then exit 1; fi
if member "$id" assistant "$run" "'block','$id','$msg','$run','$key','writer','Other','Upload'"; then exit 1; fi
if member "$id" assistant "$run" "'unblock','$id','$bid','Done'"; then exit 1; fi
if task unblock "$id" "$qid" Wrong; then exit 1; fi
if task unblock "$id" "$bid" ' '; then exit 1; fi
check_card "$id" open 'item.blocked_by=="operator" and item.needs_decision'
task browse "$id" | grep -Fq 'Upload notes'
if member "$id" assistant "$run" "'browse','$id'" | grep -q '"blocker"'; then exit 1; fi
# Keep the member and assignment identical, changing only the latest execution.
r -e "local db=remuda.butler.task_roles.db()
  assert(db:query('SELECT count(*) AS n FROM task_work_starts',{})[1].n==1)
  local function hidden()
    local item={id='$id',state='open'}
    remuda.butler.task_journal.progress({item})
    assert(not item.work_started and not item.needs_decision and not item.blocked_by)
    assert(not pcall(remuda.butler.task_blockers.unblock,{ID='$id',BLOCK='$bid',TEXT='stale'},{tag='operator'}))
    assert(not pcall(remuda.butler.task_questions.resolve,{ID='$id',QUESTION='$qid',TEXT='stale'},{tag='operator'}))
  end
  assert(db:exec('SAVEPOINT replaced',{}))
  assert(db:exec([[UPDATE task_roles SET pending='handoff' WHERE task=?]],{'$id'}))
  hidden()
  assert(db:exec('ROLLBACK TO replaced',{}))
  assert(db:exec([[UPDATE task_roles SET delivery='other',assignment='other' WHERE task=?]],{'$id'}))
  hidden()
  assert(db:exec('ROLLBACK TO replaced',{}))
  assert(db:exec([[INSERT INTO task_runs(id,task,role,alias,member,instance,state)
    SELECT 'next',task,role,'other',member,instance,state FROM task_runs WHERE id=?]],{'$run'}))
  hidden()
  assert(db:exec('ROLLBACK TO replaced',{}))
  assert(db:exec('RELEASE replaced',{}))"
task resolve "$id" "$qid" Friday
task resolve "$id" "$qid" Friday
if task resolve "$id" "$qid" Monday; then exit 1; fi
member "$id" assistant "$run" "$ask"
member "$id" assistant "$run" "'mine'" | grep -F 'Operator answer: Friday'
check_card "$id" open 'item.blocked_by=="operator" and not item.needs_decision and not item.writer_next'
task unblock "$id" "$bid" Uploaded
task unblock "$id" "$bid" Uploaded
if task unblock "$id" "$bid" Changed; then exit 1; fi
member "$id" assistant "$run" "$block"
member "$id" assistant "$run" "'mine'" | grep -F 'Cleared: Uploaded'
check_card "$id" open 'item.block_cleared and not item.blocked_by and not item.work_started'
r -e "local rows=remuda.butler.task_roles.db():query('SELECT * FROM task_blockers',{})
 assert(#rows==1 and rows[1].resolution=='Uploaded')"
second=$(ticket)
member "$id" assistant "$run" "'block','$id','$msg','$run','$second','writer','Build failed','Build passes'"
if task unblock "$id" "$second" Done; then exit 1; fi
if task unblock "$id" "$bid" Uploaded; then exit 1; fi
check_card "$id" open 'item.blocked_by=="writer"'
for who in "id='wrong',instance_id=a.instance" "id=a.member,instance_id='wrong'"; do
  if r -e "local a=remuda.butler.task_execution.verified('$id','assistant','$run')
    local m=remuda.butler.task_space
    return m.cli(remuda.cli.parse(m.spec,{'unblock','$id','$second','Wrong'}),{tag='member',$who})"; then exit 1; fi
done
member "$id" assistant "$run" "'unblock','$id','$second','Build passed'"
check_card "$id" open 'item.block_cleared and not item.work_started'
echo 'J6 explicit blockers and owner-specific resolution'
r -e "local rows=remuda.butler.task_roles.db():query('SELECT * FROM task_questions',{})
 assert(#rows==1 and rows[1].answer=='Friday' and rows[1].question=='$qid')"
# A delayed submit from the previous form cannot answer a subsequent question.
member "$id" assistant "$run" "'ask','$id','$msg','$run','$key','Confirm time?','2 PM'"
if task resolve "$id" "$qid" Friday; then exit 1; fi
check_card "$id" open 'item.needs_decision and not item.writer_next'
task resolve "$id" "$key" 'Friday at 2'
check_card "$id" open 'item.writer_next and not item.needs_decision and not item.work_started'
echo "J5 exact answer, no inferred resumption"
echo "J4 explicit start belongs to this assignment and execution"
task rename "$id" "Private workshop"
task browse | grep -q "Private workshop"
if task list | grep -q "Private workshop"; then exit 1; fi
# The operator's direct reply is visible in the list without consuming it.
mailid=$(ticket)
r -e "local db=remuda.butler.task_roles.db()
 local role=remuda.butler.task_roles.find('$id','assistant')
 local owner='$REMUDA_BUTLER_OPERATOR_MAILBOX_ID'
 local mail=remuda._butler_mail
 local envelope={id='$mailid',from={host='local',id=role.original},to={{host='local',id=owner}},
   in_reply_to=role.assignment,references={role.assignment}}
 local function add(mid)
   envelope.id=mid
   assert(db:exec([[INSERT INTO simple_inbox(recipient,message_id,envelope,body,delivery)
     VALUES(?,?,?,'Check Friday','{}')]],{mail.mailbox_key(owner),mid,remuda.json.encode(envelope)}))
 end
 add('$mailid')
 envelope.receipt_of=role.assignment
 add(remuda._butler_new_ulid())
 envelope.receipt_of=nil
 envelope.from.id='other'
 add(remuda._butler_new_ulid())"
task browse | grep -F "$mailid" | grep -q '"count":1'
check_card "$id" open 'item.answer and not item.waiting and not item.work_started'
task draft "$id" assistant "$mailid" | grep -q 'Check Friday'
r -e "local db=remuda.butler.task_roles.db()
 assert(db:query([[SELECT is_read FROM simple_inbox WHERE message_id=?]],{'$mailid'})[1].is_read==0)"
task excerpt "$id" "$(ticket)" assistant "$mailid" 'Only Friday'
if task browse | grep -q "$mailid"; then exit 1; fi
echo "I1 exact direct reply and I2 private excerpt"
# A request is not a reply. Exercise journal persistence with a deterministic
# replacement for the already-verified operator lookup.
original=$(r -e "return remuda.butler.task_roles.rows('$id')[1].assignment")
token=$(ticket)
if task choose "$id" "$token" assistant "$original" - -; then exit 1; fi
reply=$(ticket)
r -e "local mail=remuda._butler_operator_inbox
 remuda._test_lookup=mail.task_reply
 mail.task_reply=function(a,m)
   assert(a=='$original' and m=='$reply')
   return {text='Chosen public draft',from={id='writer'}}
 end"
excerpt=$(ticket)
task excerpt "$id" "$excerpt" assistant "$reply" "Public part"
task excerpt "$id" "$excerpt" assistant "$reply" "Public part"
if task excerpt "$id" "$excerpt" assistant "$reply" "Changed"; then exit 1; fi
task browse "$id" | grep -q \"source\":\"$reply\"
task choose "$id" "$token" assistant "$reply" - -
task choose "$id" "$token" assistant "$reply" - -
if task choose "$id" "$(ticket)" assistant "$reply" - -; then exit 1; fi
task browse "$id" | grep -q "$reply"
r -e 'remuda._butler_operator_inbox.task_reply=remuda._test_lookup'
task thread "$id" assistant | grep -q '금요일 워크숍'
if task thread "$id" other; then exit 1; fi
echo "F0 one private request"
rule=$(task remember "$id" Workshop "Use KST")
[[ $(task remember "$id" Workshop "Use KST") == "$rule" ]]
guided=$(task begin "$(ticket)" codex 'Next workshop' "$rule")
task browse "$guided" | grep -q 'Use KST'
if task browse "$id" | grep -q 'Use KST'; then exit 1; fi
if task begin "$(ticket)" codex 'unknown' wrong; then exit 1; fi
echo 'F1 scoped guidance'
entry=$(r -e 'return remuda._butler_new_ulid()')
task record "$guided" "$entry" 'Draft Friday; schedule Thursday'
writer=$(run_for "$guided" assistant)
if task reviewer "$guided" "$entry" wrong -; then exit 1; fi
task reviewer "$guided" "$entry" "$writer" -
if task reviewer "$guided" "$entry" "$writer" -; then exit 1; fi
[[ $writer == "$(run_for "$guided" assistant)" ]]
review=$(run_for "$guided" reviewer)
question=$(member "$guided" reviewer "$review" "'take','$guided','$entry','$review'")
[[ $question == *'schedule Thursday'* && $question != *'Use KST'* ]]
member "$guided" reviewer "$review" "'answer','$guided','$entry','$review','Use Thursday'"
task browse "$guided" | grep -q 'Use Thursday'
echo 'F2 reviewer'
decision=$(r -e 'return remuda._butler_new_ulid()')
if task adopt "$guided" "$decision" "$entry" "$writer" - wrong; then exit 1; fi
task adopt "$guided" "$decision" "$entry" "$review" - 'Calendar confirmed'
task adopt "$guided" "$decision" "$entry" "$review" - 'Calendar confirmed'
if task adopt "$guided" "$key" "$entry" - - stale; then exit 1; fi
task browse "$guided" | grep -q 'Calendar confirmed'
if task browse "$id" | grep -q 'Calendar confirmed'; then exit 1; fi
echo 'G2 exact decision, stale choice refused'

version=$(r -e "return remuda.butler.task_team.get('$guided').version")
if task method "$guided" Pair Draft Review stale; then exit 1; fi
method=$(task method "$guided" Pair 'Write concisely' 'Check dates' "$version")
r -e "local rows=remuda.butler.task_roles.db():query([[SELECT body FROM task_choices WHERE id=?]],{'$method'})
 local text=rows[1].body
 assert(text:find('Check dates') and not text:find('KST') and not text:find('Thursday') and not text:find('work%-'))
 assert(#remuda.json.decode(text).roles==2)"
blank=$(task create Reuse | awk 'NR==1 {print $1}')
guide=$(task guide "$guided" Workshop 'Use the calendar')
plan=$(task compose "$blank" "local:$method" "$guide")
[[ $plan == *'Use the calendar'* && $plan == *'Write concisely'* && $plan != *'Calendar confirmed'* ]]
token=$(r -e "return remuda.butler.task_team.compose({ID='$blank',PATTERN='local:$method',GUIDE='$guide'}).token")
if task apply "$blank" "local:$method" - "$token"; then exit 1; fi
task apply "$blank" "local:$method" "$guide" "$token"
if task apply "$blank" "local:$method" "$guide" "$token"; then exit 1; fi
r -e "local t=remuda.butler.task_team.get('$blank');assert(#t.roles==2 and t.instructions=='Use the calendar')
 assert(#remuda.butler.task_execution.list('$blank')==0)"
echo 'F3 reusable method'
newkey=$(ticket)
launch=$(task begin "$newkey" "$method" 'Product launch')
[[ $(task begin "$newkey" "$method" 'Product launch') == "$launch" ]]
check_pair() {
 local page
 page=$(task browse "$1")
 [[ $(grep -o '"status":"running"' <<< "$page" | wc -l) -eq 2 ]]
 [[ $page == *"Write concisely"* && $page == *"Check dates"* && $page != *'Thursday'* ]]
 [[ $(run_for "$1" assistant) != "$writer" && $(run_for "$1" reviewer) != "$review" ]]
}
check_pair "$launch"
if task browse "$launch" | grep -q 'Use KST'; then exit 1; fi
both=$(task begin "$(ticket)" "$method" 'Workshop two' "$rule")
check_pair "$both"
task browse "$both" | grep -q 'Use KST'
if task preview "$both" reviewer | grep -q 'Use KST'; then exit 1; fi
echo 'F4 independent workspace and method'
# Hold the real registration callback until after begin returns.
r -e 'local impl=remuda._butler_launch_impl;local orig=impl.launch_agent
  impl.launch_agent=function(...)
    local args=table.pack(...)
    impl.launch_agent=orig
    remuda._flow_finish=function() return orig(table.unpack(args,1,args.n)) end
    return "launching "..args[2]
  end'
delaykey=$(ticket)
delayed=$(task begin "$delaykey" codex 'Deferred request')
# An unrelated launch error and a slow registration are not a blocked start.
r -e 'remuda._butler_bus.launch_failures={other={error="unrelated"}}'
check_card "$delayed" open 'item.check_delivery and not item.waiting and not item.launch_failed'
# Inject the same in-memory failure the launch callback records for this run.
r -e "local plan=remuda.butler.task_execution.list('$delayed')[1]
  remuda._butler_bus.launch_failures[plan.last]={error='private startup error'}"
check_card "$delayed" open 'item.launch_failed and item.check_delivery and not item.waiting'
task browse "$delayed" | grep -q '"failed":true'
if task browse | grep -q 'private startup error'; then exit 1; fi
# A newer assistant attempt supersedes the old report even before registration.
r -e "local db=remuda.butler.task_roles.db()
  assert(db:exec('SAVEPOINT replacement',{}))
  assert(db:exec([[INSERT INTO task_runs(id,task,role,alias) VALUES('other',?,'assistant','replacement')]],{'$delayed'}))
  local item={id='$delayed',state='open'}
  remuda.butler.task_journal.progress({item})
  assert(item.check_delivery and not item.launch_failed)
  assert(db:exec('ROLLBACK TO replacement',{}))
  assert(db:exec('RELEASE replacement',{}))"
r -e 'remuda._flow_failures=remuda._butler_bus.launch_failures; remuda._butler_bus.launch_failures=nil'
check_card "$delayed" open 'item.check_delivery and not item.launch_failed'
r -e 'remuda._butler_bus.launch_failures=remuda._flow_failures'
task browse | grep -q '"check_delivery":true'
[[ $(task begin "$delaykey" codex 'Deferred request') == "$delayed" ]]
if task deliver "$delayed" "$delaykey"; then exit 1; fi
r -e 'remuda._flow_finish()'
check_card "$delayed" open 'item.check_delivery and not item.launch_failed'
task browse "$delayed" | grep -q '"ready":true'
task deliver "$delayed" "$delaykey"
if task deliver "$delayed" "$delaykey"; then exit 1; fi
task browse "$delayed" | grep -q '"original":true'
check_card "$delayed" open 'item.waiting and not item.check_delivery and not item.launch_failed'
d_run=$(run_for "$delayed" assistant)
d_msg=$(r -e "return remuda.butler.task_roles.find('$delayed','assistant').assignment")
member "$delayed" assistant "$d_run" "'started','$delayed','$d_msg','$d_run'"
check_card "$delayed" open 'item.work_started'
dbid=$(ticket)
member "$delayed" assistant "$d_run" "'block','$delayed','$d_msg','$d_run','$dbid','operator','Missing venue','Confirm room'"
if task unblock "$id" "$dbid" Wrong; then exit 1; fi
dq=$(ticket)
member "$delayed" assistant "$d_run" "'ask','$delayed','$d_msg','$d_run','$dq','Which room?','Venue changed'"
if task resolve "$delayed" "$qid" Friday; then exit 1; fi
check_card "$delayed" open 'item.needs_decision'
echo 'Deferred launch binds once'
revision=$(r -e 'return remuda._butler_new_ulid()')
if task revise "$guided" "$revision" "$entry" "$writer" Wrong; then exit 1; fi
task revise "$guided" "$revision" "$entry" "$review" "Revise the invitation: Thursday"
task revise "$guided" "$revision" "$entry" "$review" "Revise the invitation: Thursday"
if task revise "$guided" "$revision" "$entry" "$review" Changed; then exit 1; fi
task invite "$guided" "$revision" assistant "$writer"
member "$guided" assistant "$writer" "'take','$guided','$revision','$writer'" | grep -q 'Thursday'
member "$guided" assistant "$writer" "'answer','$guided','$revision','$writer','Final draft Thursday at 2pm'"
final=$(r -e 'return remuda._butler_new_ulid()')
task adopt "$guided" "$final" "$revision" "$writer" "$decision" 'Use the approved time'
printf 'Earlier draft' | task save "$guided" draft.md -
if task export "$guided" "$decision"; then exit 1; fi
artifact=$(task export "$guided" "$final")
[[ $artifact == remuda:///tasks/"$guided"/artifacts/*/result.txt ]] || {
  printf 'unexpected export path %q\n' "$artifact" >&2
  exit 1
}
file=${artifact#remuda:///}
metadata=$(r -e "local uri='$artifact'
 local content=assert(remuda.vfs.read(uri))
 assert(content=='Final draft Thursday at 2pm','chosen body mismatch: '..#content..' bytes')
 local x=assert(remuda.vfs.stat(uri))
 return x.version..' '..x.sha256")
read -r ver sha <<< "$metadata"
echo 'I4 exact chosen text stored in a new Drive version'
if task finish "$guided" "$final" "$file" "$ver" wrong; then exit 1; fi
if task finish "$guided" "$decision" "$file" "$ver" "$sha"; then exit 1; fi
task finish "$guided" "$final" "$file" "$ver" "$sha"
task browse "$guided" | grep -q '"result":{'
task browse | grep -q '"state":"completed"'
if task record "$guided" "$key" 'closed'; then exit 1; fi
r -e 'remuda._butler_reconcile = function() end; for _, s in ipairs(remuda.ls()) do pcall(remuda.close, s.name) end'
snapshot() {
 r -e 'local db=remuda.butler.task_roles.db()
 local counts={}
 for _,name in ipairs({"task_runs","task_starts","simple_inbox","task_work_starts","task_questions","task_blockers"}) do
   counts[#counts+1]=db:query("SELECT count(*) AS n FROM "..name,{})[1].n
 end
 return table.concat(counts,",")'
}
before_reads=$(snapshot)
r stop -f
wait "$ISOLATED_DAEMON_PID" || true
r daemon >"$T/restart.log" 2>&1 &
ISOLATED_DAEMON_PID=$!
for _ in $(seq 70); do [[ -S "$REMUDA_RUNTIME_DIR/remuda/$S.sock" ]] && break; sleep 0.1; done
isolated_env_check_daemon
for i in 1 2; do
 task browse >/dev/null
 task browse "$delayed" | grep -Fq 'Venue changed'
 task browse "$delayed" | grep -Fq 'Confirm room'
 task browse "$id" | grep -Fq 'Build passed'
 task browse "$id" | grep -Fq '"answer":"Friday at 2"'
done
[[ $(snapshot) == "$before_reads" ]]
r -e 'assert(#remuda.ls()==0)'
check_card "$delayed" open 'not item.blocked_by and not item.block_cleared'
if task unblock "$delayed" "$dbid" Stale; then exit 1; fi
r -e "local b=remuda.butler.task_blockers.detail('$delayed')
 assert(not b.current and b.blocker=='$dbid' and not b.resolution)"
if task resolve "$delayed" "$dq" Lobby; then exit 1; fi
check_card "$delayed" open 'not item.needs_decision and not item.writer_next'
page=$(task browse "$guided")
check_card "$delayed" open 'not item.work_started'
[[ $page == *'Final draft Thursday at 2pm'* && $page == *'draft.md'* && $page != *'"status":"running"'* ]]
[[ $page == *"Use the approved time"* && $page == *"Calendar confirmed"* ]]
task browse | grep -q 'Check dates'

# A local adoption survives restart without implicitly publishing the result.
r -e "local b=remuda.butler
 local path='remuda:///tasks/$guided/'
 local _,_,files,event,at=b.task_history.load(path)
 local copies=b.task_history.copies(path,files,event)
 local j=b.task_journal
 local pin=j.pinned_result('$guided',event,files,copies)
 assert(type(at)=='number' and pin.decision=='$final' and pin.sha256=='$sha')
 assert(j.result('$guided',event,files,copies).sha256==nil)
 assert(not j.pinned_result('$guided','stale',files,copies))
 assert(not j.result_grant('test-node','test-box','test-thread'))
 assert(not pcall(b.task_space.shared_result,'test-box','test-thread','original','evt_'..event))
 j.share_result('test-node','test-box','test-thread','$guided',event)
 assert(j.result_grant('test-node','test-box','test-thread').event==event)
 assert(not j.result_grant('test-node','another-box','test-thread'))
 assert(not pcall(j.unshare_result,'test-node','test-box','test-thread','$guided','stale'))
 assert(j.unshare_result('test-node','test-box','test-thread','$guided',event))"
check_card "$guided" completed 'item.chosen and not item.waiting'
task browse | grep -q '"chosen":true'
task reopen "$guided"
check_card "$guided" open 'item.chosen and item.progress=="2 answered"'
task browse "$guided" | grep -q '"result":{'
[[ $(run_for "$guided" assistant) == "$writer" ]]
r -e 'remuda._butler_agent_builders.codex=function() return {"/bin/sh","-c","sleep 120"} end'
# Recover an unanswered task. A replacement cannot claim its predecessor's mail.
d_approval=$(r -e "return remuda.butler.task_execution.preview({ID='$delayed',ROLE='assistant'}).approval")
task activate "$delayed" assistant "$d_approval" "$d_run"
d_next=$(run_for "$delayed" assistant)
[[ "$d_next" != "$d_run" ]]
check_card "$delayed" open 'not item.blocked_by and not item.block_cleared'
if task unblock "$delayed" "$dbid" Stale; then exit 1; fi
if member "$delayed" assistant "$d_next" "'block','$delayed','$d_msg','$d_run','$dbid','writer','Old','Old'"; then exit 1; fi
if task resolve "$delayed" "$dq" Lobby; then exit 1; fi
if member "$delayed" assistant "$d_next" "'ask','$delayed','$d_msg','$d_run','$dq','Which room?','Venue changed'"; then exit 1; fi
check_card "$delayed" open 'not item.needs_decision and not item.writer_next'
check_card "$delayed" open 'not item.work_started'
if member "$delayed" assistant "$d_next" "'started','$delayed','$d_msg','$d_run'"; then exit 1; fi
if member "$delayed" assistant "$d_next" "'started','$delayed','$d_msg','$d_next'"; then exit 1; fi
check_card "$delayed" open 'not item.work_started'
echo 'J4 recovered writer does not inherit the old start or assignment'
follow=$(r -e 'return remuda._butler_new_ulid()')
if task brief "$guided" "$follow" "$decision" assistant stale; then exit 1; fi
task brief "$guided" "$follow" "$final" assistant 'Final draft Thursday at 2pm. Change to 3pm'

task brief "$guided" "$follow" "$final" assistant 'Final draft Thursday at 2pm. Change to 3pm'
if task brief "$guided" "$follow" "$final" assistant 'other'; then exit 1; fi
task browse "$guided" | grep -q "\"decision\":\"$final\""
approval=$(r -e "return remuda.butler.task_execution.preview({ID='$guided',ROLE='assistant'}).approval")
task activate "$guided" assistant "$approval" "$writer"
newrun=$(run_for "$guided" assistant)
r -e "local t=remuda.butler.task_execution
 assert(not pcall(t.assignment,{ID='$guided',ROLE='assistant'}))"
task browse | grep -q '2 answered · 1 unsent'
if member "$guided" assistant "$newrun" "'take','$guided','$follow','$newrun'"; then exit 1; fi
sent=$(task invite "$guided" "$follow" assistant "$newrun")
[[ $sent == "$(task invite "$guided" "$follow" assistant "$newrun")" ]]
if task invite "$guided" "$follow" assistant "$writer"; then exit 1; fi
replacement=$(run_for "$guided" assistant)
[[ $replacement != "$writer" && $(run_for "$guided" reviewer) == "$review" ]]
brief=$(member "$guided" assistant "$replacement" "'take','$guided','$follow','$replacement'")
[[ $brief == *'Final draft Thursday at 2pm'* && $brief != *'Use the approved time'* && $brief != *'Calendar confirmed'* ]]
echo 'G3 private decision survives restart; only approved excerpt handed off'
revision2=$(ticket)
task revise "$guided" "$revision2" "$entry" "$review" 'Approved revision only'
if task invite "$guided" "$revision2" assistant "$writer"; then exit 1; fi
task invite "$guided" "$revision2" assistant "$replacement"
revised=$(member "$guided" assistant "$replacement" "'take','$guided','$revision2','$replacement'")
[[ $revised == *'Approved revision only'* && $revised != *'Use Thursday'* && $revised != *'schedule Thursday'* ]]
echo "I3 replacement receives only the approved revision"

member "$guided" assistant "$replacement" "'answer','$guided','$follow','$replacement','Thursday at 3pm'"
task browse "$guided" | grep -q 'Thursday at 3pm'
echo "F5 restart and revise"
