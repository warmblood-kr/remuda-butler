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
