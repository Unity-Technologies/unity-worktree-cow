# Tests

One suite for the one script.

```
bash tests/run-tests.sh                  # temp dir; clone groups SKIP where the FS cannot clone
bash tests/run-tests.sh E:/uwt-tests     # a ReFS / APFS / btrfs / XFS path runs everything
```

Without `ROOT` the fixtures go to `$TMPDIR`, or `/tmp` when it is unset, which
on Windows is `%TEMP%` on C:, usually NTFS, even when the checkout is on a Dev
Drive. The
suite then prints `block-cloning: no` and doctor's reason; pass a path on the
ReFS volume to run the clone groups.

Exit 0 means every assertion passed; skips are named. Exit 1 means something
failed. Exit 2 means the suite could not run.

Synthetic fixtures: a fake git repo shaped like a Unity project with a fake
`Library/`, built in the root you give it. No Unity, no real project.

| group | covers |
|---|---|
| 1 | `doctor` resolves the project from a subdirectory and reports state |
| 2 | `seed` snapshots the tracked tree and `Library`, applies the deny list (a Multiplayer Play Mode virtual player with a nested `Library` and an `Assets` symlink included) and the never-list, leaves out the pipeline server's root files, leaves out a worktree of the repo nested in the project (where Claude Code puts its own) but keeps the files beside it and a nested repository that is not a worktree, and `new` from that golden has no copy of it, leaves the source alone, honours `--force`, rejects an empty `ArtifactDB`, keeps a dangling top-level symlink (Linux and macOS) |
| 2b | with `UWT_CACHE_ROOT` on another volume than the project, `doctor` fails and `seed` refuses, both saying to seed from a checkout on that volume, and nothing is published; `new` refuses a `--path` on another volume than the golden (`different_volume`) before creating anything; with the repo on another volume, a checkout on the cloning one seeds a golden under `UWT_CACHE_ROOT` and `new` works from it. Skipped where no writable directory is on another volume (macOS CI) |
| 3 | the interlock refuses while a database is held open by another process (Linux and macOS) and while it is memory-mapped with the fd already closed, the way LMDB holds it (Linux; python3 builds the mapping); `doctor` names the open-file mechanism; a dead pid does not block; on macOS without `lsof`, `seed` refuses (exit 3) and `doctor` reports no mechanism. Windows needs a real editor, see below |
| 4 | `new` registers, clones, reconciles to the target branch (same-commit and cross-branch), cleans inherited untracked files except the paths a committed `.uwt-keep` lists (nested and ignored paths kept, their siblings cleaned, matched and reported without case on a volume that folds it, bad lines warned about, an untracked `.uwt-keep` ignored), honours `--path`, `--base`, `--inherit-untracked`, checks out an existing branch, gives committed content for files the source hides behind `assume-unchanged`/`skip-worktree`, and refuses before registering when it cannot proceed |
| 5 | `hydrate` fills a plain worktree, leaves out a denied entry an older golden still holds, refuses to overwrite without `--force`, warns on a Unity version mismatch; `--force` refuses (exit 3) when the project is opened while the replacement is being cloned (Linux and macOS); on Windows a clone that robocopy turns into a byte copy (forced with `/NOCLONE`) fails `hydrate` and `new` with `clone_copied`, keeps the existing Library and rolls the worktree back |
| 5b | `doctor`, `hydrate` and `list` report a `Library/` whose Bee player DAG or Burst cache manifest names another checkout, and pass one that names its own under any spelling (another case, a symlink, a Windows short name) or has none |
| 5c | Windows, needs python: a file whose block has 2,000 references from inside it (built with `FSCTL_DUPLICATE_EXTENTS_TO_FILE`, the shape ReFS dedup leaves); after `seed`, `doctor` estimates two more worktrees, two clone and share, `doctor` then fails, and the third `new` fails with `clone_copied` and rolls back |
| 6 | CLI errors exit 2; the scripts are executable in a Linux or macOS checkout |
| 7 | a project in a subdirectory of its repo: `seed` records the prefix, `new` clones back to it and leaves files outside it to git, `hydrate` given the worktree root finds the project |
| 8 | `list` (text and `--json`) and where each `Library` came from; `remove` refuses the main worktree, a non-root path, a dirty worktree without `--force`, and a worktree whose `ArtifactDB` is open (exit 3), and keeps the branch, or with `--delete-branch` deletes it only when it has no commits of its own; `new --json` success and error records; `new --verify` rolls back a snapshot whose content changed behind matching stat data (which plain `new` lets through on Windows), runs its fresh-index pass only on Windows, and a configured `core.checkStat=minimal` does not weaken the check |
| 9 | the case-collision detector (file and directory level) everywhere; through `new`, refusal on a case-folding volume (macOS CI) or success on a case-sensitive one |
| 10 | submodules: `new` leaves them empty rather than cloning the source's `.git` link, the worktree is clean, the source is untouched, a configured `submodule.recurse=true` does not break it; `--init-submodules`, with the submodules' remotes gone, clones the submodule: its repository into the worktree's own git dir, its files from the golden (an old mtime survives), on the recorded commit, clean of the golden's untracked files, its nested submodule checked out from a repository inside the cloned one; a submodule commit the main checkout lacks is fetched and checked out over the clones; `update = none` leaves it empty; `submodules_cloned` counts only what was cloned; `remove` without `--force` takes a worktree with clean or deinitialised submodules and their repositories, refuses a change, a local-only commit on a branch (nested submodule too), or a stash in a submodule, lets through a branch the main checkout's copy also holds, and still refuses a locked worktree; `--force` removes it all |
| 11 | `measure` covers every worktree and the golden, a new 1 MiB file adds exactly 1 MiB private with no `sync`, the answer repeats, a file reflinked within a tree is private once and the groups sum to the tree; on btrfs, compressed files (`chattr +c`) are reported as encoded extents, cost less than their logical size, no group exceeds its tree, and a reflink of them into another tree stays shared; 200 inline files of 100 bytes add exactly 20,000 bytes; a non-ASCII folder name comes back intact in UTF-8 `--json`; on ZFS, which has no physical extents to read, it refuses with exit 2; on Windows every tree reports `compressed`. Without cloning, on Windows (NTFS in CI): `measure.ps1` counts a file hardlinked into two trees as shared and each tree's own data as private, returns a non-ASCII folder name intact, skips a nested tree when both are given by 8.3 short names, and writes the same JSON and text under Windows PowerShell 5.1 and 7 |
| 12 | Plastic: `doctor`, `seed` into `.plastic/uwt` (refuses a checkout, warns on local and hidden edits); `new` with a bare name, an existing branch, `--base` label and branch, its own workspace identity, a clean status, the source's edits and private files gone, except what a checked-in `.uwt-keep` lists (inside a private directory too, and without case on a volume that folds it); refusals before anything is created (bad base, workspace name in use, `--init-submodules`); `--verify` rolls back a golden changed behind matching stat data, and refuses under `eolconversion.conf`; `hydrate` in a hand-made workspace; `list` (including a workspace that names the server differently), `measure`; `remove` refuses main, private files and checkouts, and `--force` undoes the checkout; `--delete-branch` deletes only a branch with no changesets that no other workspace is on; a partial (Gluon) workspace is refused; a project in a subdirectory, and removing a workspace whose main was deleted |
| 13 | macOS: on a FAT disk image, where `cp -c` copies instead of cloning, `doctor` and `seed` exit 2, `doctor` says the volume is not APFS, and no golden is published |

Group 12 needs `cm` and a Plastic server, `local` by default
(`UWT_TEST_PLASTIC_SERVER` to change it), and a volume that clones; otherwise
it is skipped. It creates and deletes `uwt-test-*` repositories there. A Unity
Cloud organization keeps repos under a project that must already exist:

```
UWT_TEST_PLASTIC_SERVER=MyOrg@unity UWT_TEST_PLASTIC_PROJECT=uwt-test bash tests/run-tests.sh E:/uwt-tests
```

A machine that cannot sign in to Unity Cloud can borrow another machine's
local server, which needs no login: `ssh -N -R 8084:127.0.0.1:8084 user@mac`
from the server's machine, then set the client to name mode and
`UWT_TEST_PLASTIC_SERVER=localhost:8084`.

CI has neither, so it runs locally only.

CI also runs the suite on Linux on loopback btrfs, XFS (`reflink=1`) and ZFS
volumes, so every group runs on each filesystem `uwt` supports there. On
Windows it runs on a ReFS VHDX twice: on Server 2025, where robocopy
block-clones, so every group runs; and on Server 2022, where it copies, so the
refusal paths run on ReFS. The Linux and ReFS jobs fail if cloning is not
what they expect.

On a volume that cannot block-clone (the default ubuntu and windows runners in
CI) groups 2, 4 and 5 assert the refusal paths instead: exit 2, nothing
published, nothing registered, no stray branch. Group 8 keeps its checks that
need no golden; 11 keeps only the Windows `measure.ps1` part; 5c, 7, 9
(through `new`), 10 and 12 are skipped.

## Not covered here

The Windows rename-probe interlock: a Git Bash file descriptor is opened with
`FILE_SHARE_DELETE`, so only a real Unity exercises it. Anything else that needs Unity (import counts, divergence, player builds,
block-sharing percentages) is out of scope for this suite.
