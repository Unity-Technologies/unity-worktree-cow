---
name: unity-worktree-cow
description: Create Unity git worktrees or Plastic workspaces whose files and Library/ are copy-on-write clones of one snapshot. Use for parallel or agentic Unity work, when checkouts are running out of disk, or to populate a worktree's Library without a reimport.
---

# unity-worktree-cow (uwt)

`seed` snapshots the project and its `Library/` (the **golden**) with the
editor closed. `new` block-clones the golden into a new worktree and resets it
to the requested branch; `hydrate` clones only the `Library/` into a worktree
made some other way. Every worktree owns a private `Library/`; only disk blocks
are shared, and they diverge on write. On a volume that cannot block-clone,
every command refuses: there is no copy fallback.

Read these beside this file only when they apply:

- `PLASTIC.md`: before any command in a Unity Version Control (Plastic)
  workspace (a `.plastic` folder above the project).
- `HOOKS.md`: when wiring uwt into a tool that makes worktrees, such as
  Claude Code's `WorktreeCreate` hook or a Cursor or T3 Code setup script.
- `TROUBLESHOOTING.md`: when a command fails or warns in a way the table
  below does not settle, or a worktree misbehaves.
- `DETAILS.md`: measurements, internals and design rationale.

## Setup

```bash
uwt=<this skill folder>/scripts/unity-worktree-cow.sh   # Git Bash on Windows
$uwt doctor                  # always first: proves the volume clones, reports the golden
$uwt seed                    # needs an imported Library/ and a closed editor
$uwt new feature/my-thing    # run from inside the repo
$uwt hydrate path/to/wt      # a worktree created elsewhere (e.g. agent isolation)
```

This skill folder must be committed: `new` resets each worktree to its branch,
so an uncommitted skill is missing there (`new` warns; its JSON carries this
script's absolute path as `uwt`).

## Commands

| command | does |
|---|---|
| `doctor [PATH]` | Live clone probe; checks volumes, editor state, the golden, long paths (Windows), foreign build state, and how many more worktrees fit under ReFS's reference limit. |
| `seed [PATH] [--force]` | Snapshots working tree, `Library/` (minus the deny list) and the git index into `<repo>/.git/uwt/golden`. Re-run after an editor upgrade. |
| `new BRANCH [--path DIR] [--base REF] [--inherit-untracked] [--init-submodules] [--verify] [--json]` | `git worktree add`, clone, reset to `BRANCH` (created from `--base` if missing), verify zero tracked differences, clean untracked files, hydrate. Default path `<repo>-<branch>` beside the repo. Rolls back on failure. Safe to run concurrently. |
| `hydrate [PATH] [--force] [--json]` | Clones the golden's `Library/` into a worktree. One that already has a `Library/` is left alone (exit 0); `--force` replaces it. Idempotent: fit for a worktree setup script. |
| `list [PATH] [--json]` | Every worktree: branch, lock state, `Library/` origin (`uwt`, `other`, `none`), `foreign-build-state`. |
| `measure [PATH...] [--by N] [--json]` | Private disk per worktree and the golden, by physical-block overlap. Read-only. |
| `remove PATH [--force] [--delete-branch] [--json]` | `git worktree remove` behind the editor interlock. Dirty needs `--force`; locked needs `git worktree unlock`. Initialised submodules need no `--force` unless they hold changes, or commits on a branch or stash that are on no remote and not in the main checkout. `--delete-branch` deletes it only if it holds no work. Refuses the main worktree. |

The checkout `seed` runs in, the golden and the worktrees share one volume.
For worktrees on another volume than the repo's `.git`, set `UWT_CACHE_ROOT`
to a directory there and seed from a checkout there (a plain
`git worktree add` with an imported `Library/`). The golden is
`$UWT_CACHE_ROOT/golden`, so give each repo its own. A project in a repo
subdirectory works; one Unity project per repo.

## Exit codes and JSON

`0` ok · `2` failure · `3` refused by the editor interlock.

With `--json`, human output goes to stderr and stdout carries one record:
`{"status":"ok","command":"new","value":{...}}` or
`{"status":"error","exit":2,"reason":"...","message":"..."}`.

| reason | exit | do |
|---|---|---|
| `no_golden` | 2 | Run `seed` (editor closed). |
| `editor_busy` | 3 | Ask the user to save and close that editor, then retry. |
| `interlock_unavailable` | 3 | macOS without `lsof`: uwt cannot tell whether an editor has the project open. Ask the user to restore `lsof` (it ships with macOS). |
| `unsupported_volume` | 2 | Stop; see Requirements. |
| `different_volume` | 2 | Put the worktree on the golden's volume, or seed a golden on its volume (`UWT_CACHE_ROOT`, above). |
| `other_project` | 2 | The golden is of another project path in this repo (one golden per repo). Re-seed from the project you want. |
| `clone_copied` | 2 | A block hit ReFS's reference limit, usually from ReFS dedup; uwt rolled back. Re-seeding does not help. See `TROUBLESHOOTING.md`. |

- `new`: `path`, `project`, `uwt`, `branch`, `head`, `seconds`, `verified`,
  `submodules_uninitialized`, `submodules_cloned`, `kept`.
- `hydrate`: `project`, `action` (`hydrated` or `kept`), `library` (`uwt` or
  `other`), `build_target`, `foreign_build_state` (empty when clean),
  `seconds`.
- `remove`: `path`, `branch`, `branch_deleted`.

## Rules

- **Never close the editor yourself.** uwt refuses while an editor or its
  Data Store has the project open; `unity close` exits without saving. The
  Data Store stops with its editor, but after an editor crash on macOS or
  Linux it can take about 15 s to go: wait and retry.
- **Seed from a clean checkout near the target branches.** Worktrees are
  reset to their branch, so uncommitted edits in the seeded checkout do not
  carry over and their assets reimport in every worktree (`seed` warns). This
  includes a `ProjectSettings/ProjectVersion.txt` bump: commit it first.
- **Seed on the build target you will use.** Worktrees open on the golden's
  target (`seed`, `hydrate` and `doctor` print it); a different one costs a
  platform switch in each.
- **Re-seed after an editor upgrade.** `hydrate` warns on a version mismatch.
- **Clone only from the golden.** Never copy a `Library/` between worktrees:
  it carries `Bee` and `BurstCache` keyed to the other checkout's path, which
  uwt deliberately does not clone. A `foreign_build_state` warning means
  delete `Library/Bee`, `BurstCache`, `BuildCache` and `ScriptAssemblies`
  (editor closed) or run `hydrate --force`.
- **Untracked files are cleaned from new worktrees** unless
  `--inherit-untracked`. Paths listed in a committed `.uwt-keep` at the repo
  root (one per line, no globs) survive; `new` reads it from the target branch.
- **Submodules stay uninitialised**; pass `--init-submodules` if the project
  needs them (e.g. a vendored package). It clones each submodule's repository
  from the main checkout and its files from the snapshot; git fetches only a
  submodule commit the main checkout does not have.
- **Windows paths:** keep worktree roots short unless `LongPathsEnabled=1`;
  `doctor` and `new` warn.
- **Case-folding volumes** (ReFS, APFS): `new` refuses a branch with paths
  that differ only by case.

## Working in a worktree

The first editor open is not free: it compiles every script assembly and
resolves packages. Budget one to several minutes, more with several editors
opening at once; stagger first opens when disk or CPU is tight.

Per worktree:

1. `$uwt new BRANCH --json`; keep `value.path`, `value.project`, `value.uwt`.
2. Open the editor on `value.project` with
   `-logFile <worktree>/Logs/Editor.log` (all editors otherwise share one
   per-user log), and wait for the first open to finish.
3. Address that editor by project on every call (e.g. the `unity` CLI's
   `--project-path <worktree>`), or a command can reach a sibling's editor.
4. Have the user save and close the editor.
5. `value.uwt remove value.path`. Plain `git worktree remove` works too with
   the editor closed: the `Library/` inside is ignored and does not make the
   worktree dirty. It refuses a worktree with initialised submodules, though,
   clean or not; `uwt remove` checks them for work and removes it.

To check sharing, use `$uwt measure`. Free space, `du` and summed ReFS
refcounts give wrong answers.

## Requirements

The seeded checkout, the golden and the worktrees on **one volume** that
block-clones:

- **Windows**: ReFS (Dev Drive), Windows 11 24H2 or later, ReFS dedup **off**
  on that volume. NTFS cannot.
- **macOS**: APFS.
- **Linux**: btrfs, XFS with `reflink=1`, ZFS ≥ 2.2 (no `measure`). ext4
  cannot.

Unity: an Asset Database v2 Library (2019.3 on). Tested on 6.0 through 7.0;
on an older version, check the import count after a first open and `measure`
before relying on it.
