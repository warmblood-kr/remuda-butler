# Reopen work after losing a session

Baseline: Butler 0039307b task-handoff routes a message to a live instance.
Core 4f62a24b exposes a local Drive index, nonconditional writes and asynchronous
replication. Neither a session name nor an assignment receipt identifies the work.

1. A1. Create, list and open a stable Drive task without launching a session.
   Keep mail intact. Check two tasks with equal titles, bad IDs and restart.
2. A2. Associate artifacts and record complete/reopen as append-only transitions.
   Verify missing blobs and forks block completion. Never replay mail or delete
   work based on a replicated file. Check former evidence after reopening.
3. A3. Connect roles, inbox references and launch guidance to the same ID.
   Verify an unrelated identity cannot inherit a private mailbox.
4. A4. Surface the task in Browser. Verify the selected folder, artifacts and
   completion state after relaunch. Shared paths identify content, not authority.

Starting with the browser would tie routing to a transient alias. Establish the
persistent path first. Team shutdown and removal of disposable worktrees require
separate local ownership and preservation checks even after completion.

## From a first draft to a reusable review

Open **Tasks** from the local desktop sidebar or **Drive → Tasks**.
An empty list offers the first input directly. For later work choose
**New task**. With a configured
operator Inbox, enter one request and choose **Start with Codex**. Use
**Agent, guidance and team…** for Claude Code, OpenCode, or a saved method.
You need an installed, signed-in agent. Your request goes to the selected
writer. The local list uses a short excerpt, while Drive gets a generic title
and assignment references. Existing folders are untouched. A dedicated working
directory does not restrict an agent's OS permissions.

The open task checks for the first response and outstanding invitations.
Reading does not submit another request. Use **Refresh** to check manually,
including after registration. If the agent is slow,
**Deliver saved request** becomes available for the exact registered writer.
Check the Inbox before attempting any uncertain operation. **Copy message**
copies the displayed message. A queued request is not an answer.

* Choose **Save guidance on this computer** and enter just the reusable rule.
  Select it explicitly on a later request. It is sent to the writer only.
* Put a draft and any schedule details in **Add private note**. Choose
  **Add reviewer for this note** and check the saved text. The reviewer starts
  with the writer’s agent and model. If registration
  is delayed, refresh and invite the reviewer when ready. Use **Prepare
  revision for writer** to edit the handoff, then invite the writer.
* **Save writer and reviewer** records these two roles, their models and
  fresh instructions locally. Choose **Start both** on another request.
  Review remains operator-directed. Files, original prompts and permissions
  do not transfer with the method. Only the latest 50 choices are shown.
* Completion keeps the journal and artifacts. Reopening does not start
  sessions. Use a follow-up and resume just the role that needs to respond.

## Choose a result and continue later

Save the part of an Inbox message you want to keep with **Use as private
note**. Choose a note or its exact reply, optionally adding a reason. A later
reply never changes the chosen version. A choice stays local and does not
send a message, publish a file, or close the task. Save durable files to the
task separately. Complete the task to preserve its artifact inventory.
Review active sessions and unsaved changes before closing them.

Reopen to read the chosen version without launching the team. **Continue
from this version** lets you edit the excerpt, name the role and add the
next step. Confirming queues it privately. Invite the role separately,
checking the folder and recipient. The private reason stays with the operator.
If a folder is missing, stop and check the saved files before continuing.

## Reuse a lesson and start a team

From a chosen result, **Keep a rule for next time** saves an edited local
instruction. Use `product` for product vocabulary, `process` for working
agreements or `role:reviewer` for the reviewer alone. Select each rule
explicitly on the destination task under **Local guidance…**. Product and
process rules go to all roles on future launches. Only the named role gets
its role rule. The picker lists the latest 20 alongside applied rules.
Remove a conflicting rule before replacing it. Existing sessions do not
receive changes. Published team patterns exclude these local rules.

Open **Team and guidance…** to define roles or apply a published pattern.
A role can require one local Drive skill by name, such as `ux-ui-review`
for `remuda:///butler/skills/ux-ui-review.md`. Review the model, prompt,
reporting and collaboration links, and folder for each selected role under
**Start or resume team…**. New unassigned roles start selected. Clear any
you want to leave idle. Each new role gets a separate local working folder.
The host account still determines filesystem access.

One confirmation starts the selected roles in reporting order. A supervisor
that is still starting leaves reporting pending with Butler. Read each
outcome. Resolve a missing skill before selecting that role again. Check an
uncertain launch against Sessions before retrying. Running roles stay in
place. Assign material explicitly after the team starts.

## Start with a local folder

In the local Browser choose **Drive → Tasks → New task**. Expand options and choose **Create shared title**. Use a short, shareable
title. Choose **Start work here**, select a trusted folder, check the agent
and replace the suggested request if necessary. Confirm once. The folder
can be an ordinary directory. The assistant receives the request in its
Butler Inbox. The title and artifact paths are shared on Drive.

The equivalent operator command is

    remuda butler task start ID /absolute/folder codex "Check yesterday’s notes"

Repeating the same request while the assistant is live reuses its delivery.
A different request cannot replace it. Check the actual reply before assuming
the task succeeded. **Continue** uses the verified local session or starts
the selected role with its approved context. It never replays the original
request or transfers its mailbox. If startup was interrupted, choose
**Check interrupted start**. This can clear an absent attempt only. Inspect
a still-registered or running session before taking further action.

## Try it on a single node

Start Butler with a configured Drive. For a new local cluster, use
`remuda cluster init --no-listen`. On a desktop with this Browser version,
open **Drive → Tasks → New**. Enter a title, select **Create**, then **Add
artifact**. Select a file to open it in the reader. **Complete** records the
local inventory. **Reopen** keeps the ID and earlier uploads.

The equivalent terminal flow uses the ID printed on creation.

```sh
remuda butler task create "Windows setup"
remuda butler task list
printf '%s' 'First pass' | remuda butler task save "$id" notes.md -
remuda butler task show "$id"
remuda butler task complete "$id"
remuda butler task reopen "$id"
```

Use `task save` for up to 64 KiB of stdin. Browser uploads use the normal Drive
limit. Each upload gets a new subdirectory under `tasks/<id>/artifacts/`.
A completion event in `.task/events/` records paths, versions and digests.
Direct Drive edits remain possible. The inventory does not pin or replicate
blobs. Wait for sync before changing nodes. An observed fork, missing parent,
missing local artifact or conflict blocks a new completion. History is limited
to 256 transitions and each event to 64 KiB.

## Reconnect to the original assignment

From the local operator mailbox, use `remuda butler task link ID ROLE MESSAGE_ID`
with an original direct assignment you sent. Only references go on Drive.
All users with Drive access may see task titles, role names and IDs.
A registered member can run `remuda butler task mine`, then
`remuda butler task recall ID MESSAGE_ID` to open its own delivery. The ordinary
Inbox read rules apply. A local operator can recall a page of their own thread
even after session exit. Pass the previous_before_seq value as the final
argument for older messages. No mailbox is transferred to a replacement agent.

Reserved paths are conventions. The existing trusted guidance loader remains
unchanged. Linked members can have other duties. Completing work does not
terminate sessions, remove folders or launch a replacement team.

## Confirm a local role change

Re-link a legacy role to its original assignment once to establish local
authority. The operator can then use these commands with the current session
instance from remuda ls --json. Quote the brief as one argument.

    remuda butler task note ID developer "Last decision" "Next action"
    remuda butler task offer ID developer bob INSTANCE REQUEST "Approved brief"

Bob uses task mine and then task accept ID developer MESSAGE with the pending
message ID. Until acceptance Alice remains assigned. The original operator
can retry the identical request with the same REQUEST if the result was lost.
Never substitute the Drive ID for the original message in legacy task-handoff.
That command still sends mail alone. The local task context ID developer
command shows the approved role summary to the operator and current assignee.
Only share text that future occupants of the role should see.

## Resume one role (local operator)

    remuda butler task prepare ID developer /canonical/git/root codex
    remuda butler task preview ID developer
    remuda butler task resume ID developer APPROVAL

Use isolate instead of prepare to create a dedicated detached Git worktree
beside the repository. Choose an existing clean trusted repository with a commit.
Review the approved note, path, commit and model before using the approval value from preview. Recheck if the assignment, note, team or workspace changes.
An explicitly resumed worker gets the approved summary and its own new identity.
The task role and its private mailbox are never cloned. A live matching run
is reused. Check the actual session and its reply before assuming a result.
An uncertain launch is fenced. Inspect the generated alias before intervening.

Complete verifies copies of the current artifacts under
`tasks/ID/.task/reviews/EVENT/` before committing the transition. The local
limit is 128 files, 8 MiB in total and a 64 KiB inventory. A failed review
can leave unreferenced copies. Completion confirms local readback only.
It does not guarantee peer replication. Browser lists the latest reviewed
copies alongside the working files. Reopen and complete older inventory-only
reviews before retiring work with artifacts.
Use task retire ID ROLE REVISION
to request a normal idle-only close. Once stopped, repeat to archive a dedicated
clean worktree by moving it. Existing folders stay in place. Verify preservation
independently before any deletion. Large inventories over 8 MiB of file contents,
untracked work, ignored files and changed artifacts require manual review.
After reopening, use task browse ID to see the current revision, then task
restore ID ROLE REVISION. No operation removes a repository or resets a branch.

## Reuse a team for another product

    remuda butler task seat ID lead codex default - - "Coordinate the release"
    remuda butler task seat ID reviewer claude default lead - "Review the patch"
    remuda butler task pattern ID release
    remuda butler task guide ID desktop "Verify the desktop installer"
    remuda butler task apply ID PATTERN_KEY GUIDE_KEY

The two publish commands write shared Drive documents under .cluster/teams/
and .cluster/projects/. Do not publish secrets. Apply snapshots those versions
into the local task and starts nothing. Seat edits one role. Add leaders before
reports. Use comma-separated existing role names for collaborators. Mutual
collaboration is valid. A reporting cycle is refused.

Prepare a workspace for each role you intend to start. Its team agent and model
take precedence. Preview shows the approved brief. Resume only the selected role.
If its reporting role has no running execution, the preview marks reporting
pending and the root Butler supervises the new session. Reassigning that route
later is manual. The approval covers the team, current assignment, note and
workspace, and is checked again at launch.

## From a solo note to one review

In local Tasks, save a private note without launching a session. The title and
artifact paths are shared on Drive. The note and answer live in the operator's
local SQLite database. They are not replicated across nodes. Task details show
the latest 50 entries. Use a separate note for each question.

Use **Save for review** to mark a note for one role without sending it. Prepare
and continue a role when ready. **Request review** asks you to confirm the exact
note and role. The selected execution receives an Inbox invitation containing
identifiers and a command, without the note. Running that command accepts and
opens the question. Use the returned answer command to reply in Tasks. Normal
Inbox replies stay in Inbox. Refresh the task to check the result.

    remuda butler task browse ID
    remuda butler task record ID TICKET "Check the installer log"
    remuda butler task queue ID TICKET review
    remuda butler task invite ID TICKET review RUN
    remuda butler task take ID TICKET RUN
    remuda butler task answer ID TICKET RUN "See line 24"

Use journal.ticket from browse for a new entry and the matching execution's
run for an invitation. Only the recipient can take and answer. Reusing an
entry key cannot overwrite text. A replacement execution needs a new invitation.

If the journal includes an `older` cursor, run
`remuda butler task browse ID CURSOR` to see the preceding page. Use the
returned cursor each time. The pending count covers the entire task. New notes
do not shift the page boundary. Omit the cursor to return to recent entries.

## Add a reviewer without Git

Choose an existing trusted folder distinct from the assistant's directory.
The role uses the configured agent, model and instructions. This grants the
agent normal access to its working environment. A separate directory is not
a sandbox. No files are copied automatically.

    remuda butler task seat ID review codex default - - "Review the notes"
    remuda butler task folder ID review /absolute/review-folder
    remuda butler task preview ID review
    remuda butler task resume ID review APPROVAL

Preparing the folder does not launch the reviewer. Check the preview before
using its approval value. Use prepare or isolate for Git worktrees. Closing a
role in a plain folder keeps the directory and its files.

## Continue a question after restart

In Browser, choose **Ask a follow-up** under an answer. The new question stays on
this computer until you confirm an invitation. **Resume and invite** shows the
prepared role and the exact exchange to share. Only the immediately preceding
question and answer accompany the new question. Older exchanges and the private
Inbox are excluded. If the launch result is unknown, check the interrupted start
before trying again. A live run can receive a normal review invitation.

    remuda butler task follow ID TICKET PARENT_ENTRY "Try the candidate"
    remuda butler task pickup ID ROLE ENTRY APPROVAL PREVIOUS

Use the fresh journal ticket and the execution's approval and previous values
from browse. Refresh after any conflict. Applying a team keeps existing roles.
If an agent or model conflicts, edit that role explicitly and review its workspace.

## Compare two builds

After answering, the invited execution can attach two task artifacts using
the command printed by take. Save each log with task save as JSON up to 4096
bytes. The artifacts are shared on Drive. Exclude private information.

    {"build":"A","environment":"Windows 11","procedure":"Install under Program Files","result":"fail","log":"Exit 1"}
    {"build":"B","environment":"Windows 11","procedure":"Install under Program Files","result":"pass","log":"Exit 0"}

    remuda butler task prove ID ENTRY RUN BASELINE_URI CANDIDATE_URI
    remuda butler task approve ID ENTRY TICKET

The operator reviews the comparison in Browser. Approval checks the same two
local versions and digests again. A change requires another review. The local
snapshot stays with that question. Matching labels alone cannot establish
that the reported test ran. Check the build identities and logs before deciding.
Approval never deploys or completes the task. Use a follow-up to request a rerun.

## Find, hand off and finish a task

**Rename on this computer** changes the local list only. The list summarizes
the latest review attempt per question. An invitation can be queued without
being accepted, and a running session may have no request. Refresh when
delivery is uncertain. Check the Inbox before acting again.

**Assignment history** reads the operator's original thread without sending
a read receipt. **Choose this Inbox reply** saves an exact local decision for
a direct reply from the original recipient up to 4096 bytes. For longer
messages or other senders, review the original and save a private excerpt.
Starting a replacement for a chosen brief keeps it private until the
operator confirms an invitation to the new execution.

Use **Complete with this file** to connect the chosen result to a specific
version. Butler checks the version and digest against the completion inventory.
The reviewed files are shared on Drive. The link to the local choice stays
on this computer. **Complete** still works without selecting a file.

After reopening, compare the last supervisor, changed launch settings and
folder before resuming a role. Closing a task does not close its sessions.
Review children first when retiring a team.

Use **Preview team and product…** in team options to combine a local method
or shared team pattern with an optional product guide. Inspect all retained
roles before confirming. Refresh to discard. Applying settings does not
start agents. Local rules are selected separately. Publishing a team
shares its role prompts, including prompts imported from a saved method.

## From a first reply to the next project

On the local desktop, Tasks watches for the first answer while the list is
open and you are not composing another request. Select a row showing a new
reply to open its latest matching message. Use **All replies in this
assignment** for other candidates or **Refresh** to return to task details.
Opening this view does not mark mail read. The indicator counts direct
answers still available to choose or excerpt, independently of read receipts.

**Prepare for review** saves an edited excerpt privately, up to 4096 bytes.
It does not choose a result or send mail. From that note add a reviewer or
invite an existing one. After the reviewer replies, **Prepare revision for
writer** keeps the source review and execution locally. Edit the brief before
saving. If needed, start a replacement without sharing, then review the
recipient and invite separately. Only the approved brief goes to the writer.
Check the Inbox instead of repeating an operation after an unknown outcome.

Choose a result, then **Save chosen text on Drive** to create a new shared
result.txt. Check the text before confirming. Your reason stays private.
Review the version and choose **Complete with this file** separately.

In team settings, **Save team on this computer** keeps the roles, models,
skills and relationships. Enter comma-separated role names to retain their
prompts or leave the dash for generic prompts. The private template excludes
product guidance, mail, folders and running sessions. On a new task, use
**Preview team and product…** to combine the saved team with another guide.
Applying the settings leaves launch under your control. Publishing the team
later will share its role prompts.
