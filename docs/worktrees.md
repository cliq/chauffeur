# Worktrees and cleanup

Expand a repository in the sidebar's **Repositories** mode to see its main
checkout and its other Git worktrees, including external checkouts. Each row
shows its branch and directory name, a green badge counting its live sessions,
and an orange badge when a session needs attention; hover for the full path. A dot
after the branch name means the checkout has uncommitted or untracked files
(ignored files do not count). An up arrow with a count in the caption means the
branch has commits not yet merged into its starting point: the base branch chosen
when Chauffeur created the worktree, or the main checkout's branch for worktrees
created elsewhere. Hover either indicator for details. Both come from the
background service's Git inventory scan, so they refresh within a few seconds of a
commit or edit and are absent until a checkout has been inspected. The Manage
Worktrees sheet lists the same facts in each row's status line. Select a checkout to show
its sessions above the terminal, with **Launch Agent…** and **Open Shell** for
that checkout in the header, the empty state, and the row's context menu. Select
the repository row for an overview of all its checkouts. Every worktree Git
reports is listed and usable; Chauffeur records a worktree automatically the
first time you launch an agent or open a shell in it. A checkout that Git no
longer lists stays in the tree as **Finished** only while sessions still refer to
it; records without sessions are dropped when their checkout disappears, and Git
entries whose directory is gone are left for **Prune** in Manage Worktrees.

Right-click a worktree and choose **Delete Worktree…** to remove its checkout
together with its finished sessions and saved terminal history. Stop live sessions
first. The confirmation is a checklist, one line per fact, green when nothing is
lost and red when something is: uncommitted or untracked files (listed by path
and change type); commits
not merged into the branch's starting point, which count as safe when every one
is already on a remote branch (the upstream, or any remote branch containing the
tip); whether the branch is kept or deleted with the checkout; and finished
sessions whose terminal history goes with it. Branches with no
commits unique to other local branches are
also deleted; branches with unique commits are preserved. On a Finished row the
same action removes the history and cleans up an eligible branch.

**Open Shell** starts your login shell in the checkout as a Chauffeur session. It
keeps running when the window closes, appears in the checkout's session strip, and
can be stopped from Session Details. Shells never block agents from the same
checkout and are not asked about sharing it.

Creating a worktree reveals the sidebar, expands its repository, scrolls the new
row into view, and highlights it immediately. This applies to both creation
flows, including when the agent fails to start. Selecting another session moves
the highlight to that session's checkout; background inventory refreshes do not
move the scroll position.

Open **Manage Worktrees…** in a project window, choose a repository, and create a
worktree with a branch and base ref, delete existing ones, or prune stale Git entries. Creation shows
the destination under Chauffeur's managed storage, `~/.chauffeur/worktrees/<repository-id>/<branch-slug>`
(`~/.chauffeur-debug/…` for Debug builds). The path has no spaces, which tools
launched inside a checkout do not always quote correctly. Checkouts created under
the earlier `~/Library/Application Support/Chauffeur/worktrees` location stay
managed and deletable where they are. The resolved base commit is
recorded separately from the branch's current state. A failed agent launch
retains the checkout for another explicit launch.

Opening the manager from a repository's context menu selects that repository
immediately, even when another repository is selected in the sidebar. A
worktree's context menu selects its owning repository. Each opening starts with
its requested repository; an unavailable target falls back to the first
registered project folder.

The manager shows the worktree count and any stale Git entries above a bounded list
with a persistent scrollbar. While Git is working, the repository picker, creation
fields, list actions, and Done button are disabled. Failed operations leave the
manager open with their error so you can correct the input and retry. Creation
keeps its retry ID until success or a change to the requested repository, branch,
or base ref. Concurrent registration requests for the same checkout return one
record.

## Reviewing a worktree's changes

Select a checkout and switch its header from **Sessions** to **Changes** (⇧⌘C) to
review its commits and diffs. The view is read-only: it takes no locks and leaves the
index, refs and files alone, so agents can keep working. (Comparing files runs Git's
checkout filters, as `git status` does, and Git LFS caches what it hashes.) It follows the
sidebar selection, so you can move from worktree to worktree, and each one keeps its
selected commit and open files. ⌘W, or selecting a session, returns to the terminal.

The list on the left holds, from the top:

- **Uncommitted changes**, when there are any: staged, unstaged and untracked files. Work that is
  staged but undone again on disk is listed as it was staged. Changed submodules are counted
  apart from files, and when they are the only difference and just sit at an older commit than
  the one recorded, the row says so.
- **All changes since** the base branch: the whole branch as one diff, without
  uncommitted work.
- The branch's commits, the same ones the sidebar counts as not merged.
- Older history, already in the base branch. The main checkout has no base, so it only
  shows its history, by month.

Each commit says **Not pushed** when no remote branch has it, or shows a cloud with a check mark
when one does, and the top of the list counts those not pushed. This follows the remote branches
as of the last fetch or push. A repository without remote branches shows neither.

The arrow keys move through the list. The right side shows the selected commit's details,
message and files. Click a file to open or close its diff. A merge commit is compared
with the branch it was made on. New commits and edits appear within a few seconds while
the window is visible, without changing the selection.

A changed submodule is listed with the commits it gained, followed by the files that
changed inside it. This also covers commits and edits in a submodule that the parent
repository has not recorded yet. Click one of its commits to see only that commit. When
the submodule is not checked out in this worktree, or lacks the commit, the view says so.
A pull or a switch of branches does not update submodules by itself. One left behind shows the
newer commits' work as removed, with a note that nothing was edited; `git submodule update`
checks out the recorded commit.
Adding a submodule does not list its existing contents.

A project folder inside a larger repository has no Changes view; add the repository itself.
Very large diffs are cut off, and binary files are named without contents. The Mac app does
not show changes on remote servers. On iPhone, a session's **More** menu has a simplified
version; see [Reviewing changes](mobile-remote.md).

## Preparing new worktrees

A new checkout only has the files Git tracks. To add the rest, such as keys,
`.env` files, or generated sources, choose **Repository Settings…** from a
repository's context menu or its overview header. Then enter a **Worktree Setup
Script**. The setup script belongs to that project folder. Chauffeur runs it once
for every worktree it creates there: from Manage Worktrees, New Worktree & Session
(on the Mac or the iOS remote), and delegated workers. It does not run for
checkouts created elsewhere and then registered. The script runs in your login
shell (`$SHELL -l -c`) before any agent starts, with the new checkout as its
working directory. `$WORKTREE` holds the new checkout's path and `$MAIN_REPO` the
main checkout's path, for example `cp "$MAIN_REPO/.env" .env`.

The new worktree appears in the sidebar as soon as Git creates it, while its
setup script is still running. When you create a worktree or choose **Run Setup
Script** in the app, a small floating window follows the script's output. It
closes itself shortly after the script succeeds. Worktrees that agents create
run the script without the window.

A script that exits with a non-zero status, or runs longer than 10 minutes,
stops the launch. The checkout and its record are kept, the window stays open
with the full output until you dismiss it, and the error shows the end of the
output. Retrying the same creation returns the kept checkout
without running the script again. Fix the script, then choose **Run Setup
Script** from the worktree's context menu to run it again in that checkout. The
same action works for any linked worktree of the repository, but not for its
main checkout.

## Create a worktree and start an agent

Expand a repository in the sidebar and choose **New Worktree & Session…**, or
choose the same action from the repository's context menu. Select an agent preset
and group, enter a title to suggest a sanitized branch name, and select a base
reference (initially `HEAD`). The branch follows title edits until you enter a
manual branch; clearing the branch restores the title-based suggestion. A title
with no letters or numbers leaves the branch empty. You can also leave the title
blank and enter a branch directly.

Review the full destination path, which updates with the repository and branch.
The sheet checks the branch and destination before enabling creation, and shows
preview failures with a retry action. Add an optional initial task, then choose **Create &
Launch**. The regular **New Session** sheet also offers **New worktree…** in its
**Work in** menu.

The sheet keeps its action buttons visible while the settings scroll. Creation
and launch show progress and prevent duplicate submissions. If agent startup
fails, the sheet selects the new worktree and keeps it available for another
launch. Fix the reported problem, then use **Launch Session** for a fresh attempt.
**Check Previous Attempt** recovers the original result after an uncertain response;
an already recorded failed attempt opens that session without starting it again.

Worktree creation requests carry a persistent retry ID. Repeated or concurrent
requests with the same fields return the same recorded checkout, including after
a runtime restart. Reusing the ID with different fields is rejected. A removed
checkout is not recreated by a retry. If Git creates the checkout but saving its
record fails, the error reports its retained path: refresh Git inventory in the
manager and register that checkout. Git creation and metadata storage are separate
operations; an abrupt runtime exit between them requires the same recovery.

## External changes

The background service checks Git inventory when it starts, then waits five
seconds between completed scans. Checks continue while all app windows are
closed. **Refresh Git Inventory** requests a scan immediately, joining any scan
already in progress. Slow or unavailable disks can lengthen the interval; the
view shows when its inventory was observed and reports unavailable sources.

Inventory uses [`git worktree list --porcelain -z`](https://git-scm.com/docs/git-worktree#_list_output_format),
including paths containing newlines, locked worktrees, and stale entries. Each
repository is scanned once per pass, even when multiple project folders or
worktrees refer to it. Missing source folders can be supplemented by another
available registered checkout from the same repository.

Newly created and registered records include an identity derived from the file
identity and creation time of Git's administrative directory, located through
`git rev-parse --absolute-git-dir`. This lets the service follow a
`git worktree move` while retaining the Chauffeur worktree ID, updating its path
and current branch, and preserving its original base commit. Moving outside
Chauffeur's managed storage makes the checkout external: subsequent cleanup is
an unregister action that preserves its files.

Deleting and recreating a checkout at the same path does not transfer ownership
to the replacement. The old record becomes missing; explicitly register the new
checkout to use it. Existing records without a Git identity acquire one only
when their recorded path is still present in the expected repository's inventory.
If an older record was already moved before that observation, its relationship
to a new path is unproven; register the current checkout explicitly.

If a folder was moved directly in Finder or a shell and Git still lists its old
path, Chauffeur reports the stale inventory. Git documents
[`git worktree repair`](https://git-scm.com/docs/git-worktree#_details) for restoring
that relationship. Chauffeur does not repair or prune Git's bookkeeping
automatically.

### Moving the main repository

After moving the main repository on the same filesystem, relink its folder in
**Edit Project…** and repair Git's linked-worktree bookkeeping if needed using
[`git worktree repair`](https://git-scm.com/docs/git-worktree#_details) from the new
main repository. Refresh Git inventory. Repository identity now follows the
filesystem identity of Git's common directory, so registered worktrees retain
their Chauffeur IDs, original base commits, and existing managed paths. New
checkouts use the current repository ID under managed storage.

Older records used a hash of the common directory's path. Reconciliation upgrades
them after matching their recorded checkout identity, or their original path in
the original repository when no checkout identity was saved. Registering a known
checkout after a move reuses its record. A copy, clone, or move to a different
filesystem has different file identities and needs explicit registration; it
does not inherit cleanup ownership from the original.

## Live sessions and sharing

In **New Session → Additional repository access**, select each extra repository
the agent needs. The sheet shows its exact existing path. The primary working
directory stays at the chosen worktree, and Chauffeur does not implicitly add
that repository's main checkout. Each extra path is passed through the CLI's
`--add-dir` option. Extra repositories keep their existing checkouts; creating a
primary worktree does not isolate changes in those repositories.

Session launch snapshots keep their original paths. A worktree move updates the
worktree record, not the historical launch snapshot. New sessions record Git
worktree identities for primary and additional directories so a move does not
hide a live session from cleanup checks or shared-checkout warnings. This also
applies when the session selected a normal project folder pointing into a
worktree instead of selecting a worktree record.

**Resume Conversation** checks every original primary and additional directory
before changing the ended session or its terminal. New snapshots bind each path
to its directory identity and, when present, Git's administrative-directory
identity. Missing paths, replacement directories, changed symlink targets, and
replacement Git metadata prevent resume. Ordinary file edits and branch changes
do not replace those identities. Restoring the original checkout at its original
path allows the same native conversation and profile to resume.

Relinking a project or refreshing worktrees does not move a conversation's
historical launch path. For a moved conversation checkout, restore that path to
resume or create a new session at its new location. Older snapshots can verify
Git identity when they recorded one for every path; incomplete legacy identity
lists require a new session. Rejection preserves the ended session and terminal
history. See [conversation recovery](service-recovery.md#resuming-after-a-checkout-changes).

Launching, resuming, and removing checkouts use runtime reservations that remain
held while filesystem checks, Git commands, and process startup are awaiting
results. If removal has started, a launch needing that primary or additional
directory fails with `worktree_busy`. If a launch has reserved it first, removal
fails with `active_worktree`. Metadata reconciliation cannot overwrite an
in-flight removal. Concurrent launches into the same checkout require explicit
sharing; a pending launch does not silently imply consent to share.

These reservations coordinate Chauffeur operations. Other Git clients or shell
commands can still change a filesystem concurrently. Removal rechecks Git's
inventory, identity, lock state, and cleanliness, and uses Git's normal removal
command without a force option.

## Removing or unregistering

The confirmation identifies the path and branch. Removal requires a managed
checkout inside Chauffeur's storage, no live or starting sessions using it, no
Git lock, and no modified or untracked files. It preserves the branch. Closing a
session, tab, project window, or app does not remove a checkout.

An external checkout can be unregistered while its files and session history
remain in place. If an external metadata edit conflicts with an app operation,
refresh before retrying; the runtime does not overwrite the edit. Missing or
inaccessible checkout records remain visible for recovery.

## Verification

- Swift tests exercise clean/dirty/untracked/active removal, independent file
  changes, branch preservation, collisions, moves, replacement at the same path,
  newline paths, missing sources, and reservation interleavings. Creation retry
  tests cover concurrent callers, runtime restart, conflicting fields, removed
  records, legacy requests, and retained files after agent startup failure.
  Twelve concurrent external registration requests produce one stored record.
- Repository relocation tests move a real Git repository, repair its linked
  worktrees, relink the project, migrate legacy identities, reopen the runtime,
  and remove a clean managed checkout. Resume fixtures replace primary and
  additional Git metadata, replace a plain folder or its symlink target, and
  restore the original. They verify refusal preserves the ended terminal and
  successful recovery uses the same native conversation/profile. These agents
  are fixtures; no provider account or real conversation is involved.
- `Prototypes/real_checkout_recovery.py` exercises the same recovery through real
  Codex 0.154.0 (integration enabled) and Claude Code 2.1.273 (basic-terminal mode). Each resumed
  conversation recalls a token from its first turn without receiving it again.
  Both reject removal while live, then permit clean managed removal after Stop
  while preserving the branch. Private reports are under
  `.local/checkout-recovery-{codex,claude}/`; these runs use only authorized clones.
- `Prototypes/real_repository_access.py` verifies actual reads and writes from a
  primary worktree and an explicitly selected additional repository, including
  paths with spaces. Codex 0.154.0 (integration enabled) and Claude Code 2.1.273 (basic-terminal mode)
  both pass. Random input tokens are absent from prompts, and expected output
  files prove tool execution. The main checkout and a sibling worktree remain
  clean and unchanged. The second turn runs after the isolated Release runtime
  is killed and restarted; the same CLI process, conversation, profile and
  launch snapshot survive. Private reports are under
  `.local/repository-access-{codex,claude}/`.
- `python3 Prototypes/quick_session_smoke.py` opens the actual new-worktree sheet
  through the repository action in an isolated signed Debug app. A temporary Git
  repo and fixture agent verify invalid-branch recovery, retained worktree after
  agent failure, fresh launch into the same checkout, literal task forwarding,
  and selection of the launched session. With 22 existing Git worktrees, it also
  verifies that creation reveals a hidden sidebar, expands a collapsed repository,
  and scrolls the highlighted row into view. Screenshots and its report are saved
  in `.build/quick-session-artifacts/`.
- `python3 Prototypes/worktree_controls_smoke.py` types into the manager and
  presses its native controls through macOS Accessibility and keyboard events
  targeted at the isolated app process. It verifies invalid-branch recovery,
  the current destination preview, disabled controls during a paused Git checkout,
  highlighting the created checkout in the sidebar, confirmation cancellation,
  external unregister preserving files, dirty managed
  removal refusal, and clean removal preserving the branch. Reports and screenshots
  are under `.build/worktree-controls-artifacts/`. It requires existing Accessibility
  permission and does not change macOS permissions or use XCUITest.
- `python3 Prototypes/worktree_smoke.py` runs an isolated runtime and real Git
  repositories. A fixture fsmonitor hook pauses Git status during removal; both
  primary and additional-directory launches must be rejected. This test failed
  against the previous Release build because a launch entered the checkout.
- The same fixture observes external add/move/branch/replacement changes without
  a UI or explicit refresh, verifies external unregister preserves files, and
  verifies a moved worktree used through a regular folder remains protected.

Native worktree-control interactions pass in the isolated signed Debug app.
Whole-repository relocation and checkout-replacement recovery have both fixture
and real-provider evidence; Claude 2.1.273 was tested in basic-terminal mode and
its coordination/status compatibility remains unverified. Final multi-project
workload testing is tracked in V2.
