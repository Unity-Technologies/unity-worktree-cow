# unity-worktree-cow: troubleshooting

## ReFS references and `clone_copied`

`seed`, `new` or `hydrate` fails with "ReFS copied N of the largest files
instead of cloning them" (`clone_copied`), or `doctor` warns about ReFS
references: ReFS refused to clone those files (error 347, a block at its
8,176-reference limit) and robocopy copied them instead, reporting success;
uwt checks and rolls back.

- The usual cause is ReFS dedup on the volume. Check with
  `Get-ReFSDedupStatus` as administrator, and turn dedup off for that volume
  so it stops creating more. Turning it off does not undo the blocks it
  already folded.
- `doctor` names the file that fills first and estimates how many more
  worktrees fit.
- Re-seeding does not help, since the golden shares the source's blocks.
- Removing worktrees does, about 15 s after the delete, when ReFS releases
  their references.

## The editor interlock

- **`seed` refuses but the editor is closed**: the Unity 6.6+ Data Store
  (`Unity.DataStore`) stops when its editor closes. After an editor crash a
  watchdog ends it, at once on Windows and within about 15 s on macOS and
  Linux, so wait and retry. One still running long after that (on Windows,
  `tasklist | findstr DataStore`) was left behind.
  If it is genuinely orphaned (no editor anywhere), ending it is safe: its
  state lives in `Library/DataStore/`.
- **`doctor` says no live editor while a `unity.exe` process is running**:
  that is likely the `unity` CLI (`%LOCALAPPDATA%\Unity\bin\unity.exe`), not
  an editor. The interlock deliberately does not match process names; it
  checks the pid in `EditorInstance.json` and whether the databases are open.

## Cloning

- **`doctor` says cloning does not work** on a ReFS volume: Windows older
  than 11 24H2. Check the volume is actually ReFS (`df -T` under Git Bash, or
  `Get-Volume`). On Linux, ext4 cannot clone, and XFS must have been created
  with `-m reflink=1` (`xfs_info <mount> | grep reflink`).
- **`doctor` says the project and cache root are on different volumes**:
  `UWT_CACHE_ROOT` points at another volume than the checkout you ran it in.
  Run `doctor` and `seed` in a checkout on the cache root's volume, or point
  it at this checkout's volume. See `UWT_CACHE_ROOT` in `SKILL.md`.
- **The disk fills up after a successful `new`**: cloned blocks diverge
  lazily, when Unity writes. Budget the after-first-open figures in
  `DETAILS.md`, not the fresh ones.
- **A tracked directory uwt excludes (`.idea`, `Build`) costs its full
  size**: git writes it, since it was not cloned.

## `new` and the first open

- **`new` reports tracked differences after reset and rolls back**: the
  snapshot's index did not match its files (mtimes not preserved). Re-seed
  and retry.
- **Every fresh worktree spends minutes importing**: the golden is from
  another editor version (see `hydrate`'s warning), it was seeded before the
  project was fully imported, or the source had uncommitted `.meta` edits.
  Re-seed from a clean, fully imported checkout.
- **`new` is slow in "tracked tree matches" on macOS or Linux**: git re-hashes
  the tracked content once, LFS included, because every cloned file has a new
  inode. It scales with tracked bytes (about a minute for 23.5 GB of LFS
  content on macOS) and is paid once per worktree; skipping it would only move
  it to the first `git status` there. `GIT_TRACE2_PERF=/tmp/t.txt` on the
  `new` shows it as the `refresh` region.
- **An LFS file is still a pointer in a new worktree**: it is a pointer in the
  source too. uwt clones the source's state; `git lfs pull` in either.
