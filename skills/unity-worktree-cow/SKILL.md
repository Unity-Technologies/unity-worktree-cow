---
name: unity-worktree-cow
description: Create Unity git worktrees, or Unity Version Control (Plastic) workspaces, that share disk blocks via copy-on-write, so a new worktree of a 34 GiB project costs ~0.35 GiB and ~30 s instead of ~34 GiB and a 10-minute reimport, Library included. Use when setting up parallel or agentic Unity development, when multiple checkouts or workspaces are running out of disk, when asked to create a Unity worktree or workspace, or when one needs its Library populated without a full reimport.
---

# unity-worktree-cow (uwt)

Run many concurrent Unity worktrees without paying full disk for each one.

One **golden snapshot** of the project (working tree + `Library/`) is taken
while the editor is closed. Every new worktree is a block-clone of that
snapshot, which git then reconciles to the requested branch. Each worktree
owns a real, private, independent `Library/`; nothing is symlinked or shared by
reference. Only the disk blocks are shared, and they diverge on write. That is
the only model that preserves Unity's assumption of exclusive ownership while
making extra worktrees cheap.

Measured per worktree on Windows 11, ReFS:

| project | plain checkout + its own Library | `uwt new` | after first open + work |
|---|---|---|---|
| asset-heavy, 41k files | 33.7 GiB · 94 s + 573 s import | 344 MiB · 29 s | 1.98 GiB · **17×** |
| monorepo subdir, 39k files | 16.3 GiB · 46 s + 370 s | 318 MiB · 28 s | 1.31 GiB · **12×** |
| URP sample, 3k files | 3.4 GiB · 4 s + 121 s | 124 MiB · 11 s | 462 MiB · **7.6×** |
| DOTS, code only | 1.1 GiB · 0.2 s + 61 s | 100 MiB · 9 s | 583 MiB · **2.0×** |
| production, 41.5k files, 25 GiB Library | ~31 GiB (estimated) | 405 MiB · 34–40 s | 2.50–2.64 GiB · **~12×** |

The first four are Unity 6000.7.0b3, "work" being a first open, 50 scripted code
edits and 50 material edits (3 on the DOTS project, all it has). The fifth is Unity 6000.6 with four agent-driven
editors compiling and running tests in parallel. All are measured by
physical-cluster overlap (`uwt measure`). Four editors compiling and running
tests at once on the first four projects ended within 2% of the scripted figures or below them
(2.01–2.02 GiB on the 41k-file project). Other editor versions are under
"Unity versions" below.

A hydrated worktree opens with 0–6 assets imported, against 4,035–23,451 cold.
That is not a free open: the first one compiles every script assembly and
resolves packages, because `Bee` and `ScriptAssemblies` are denied. On the
production project it took 396–419 s with four editors opening at once:
`CompileScripts` 205–212 s, `ImportOutOfDateAssets` 86–115 s (for ~5 actual
imports), `InvokePackagesCallback` 34–39 s, `CategorizeAssets` ~29 s. Most of
that is the editors contending with each other, not the clone: on the 41k-file
project one editor alone spends 39 s in `CompileScripts` and 7 s in
`ImportOutOfDateAssets`, four at once 160–168 s and 17–41 s. Still much faster
than a cold import, but budget minutes, not seconds, and stagger first opens
when disk or CPU is tight. As a range: 36–104 s for one editor alone on the
four projects above, up to ~7 minutes with four at once on the production one.

The 0–6 figure assumes a golden seeded from a clean checkout. The Library is
imported from the donor's working tree, so whatever the worktree does not
share with it reimports on first open: uncommitted edits in the donor (`seed`
warns about them), a branch that differs, changed packages. Seed from a clean
checkout near the branches you will work on. `Search` is denied too, so the
editor rebuilds its index in the background after the refresh; that is
separate from the first-open times above.

The first open is also where the private cost comes from: `Bee` and
`BurstCache` regenerating (~0.3 and 0.2–0.4 GiB). Up to 6000.7.0b3 the largest
item was usually `PackageCache`: Unity re-created a fixed set of large package
binaries (executables in `~` folders such as
`com.unity.ai.assistant/RelayApp~/relay_win.exe`) byte-identical but in fresh
blocks, 0.3–1.0 GiB on projects that carry them. On 6000.7.0b10, with
`Library/PackageManager` cloned, it re-creates none: the monorepo project's
`PackageCache` stayed at 139 MiB through the first open, which cost 416 MiB
against 729 on b3, and the worktree ended the same work at 1.02 GiB (16×).
After that, code, material, shader, prefab and scene
edits grow a worktree slowly
(+17 to +77 MiB over a second open and 250 edits).

`DataStore`, the bulk of a Unity 6.6+ Library, stays shared through all of
that, but not through every reimport. It packs artifacts into a few large
`UDSData_<n>.bin` segments and garbage-collects by compaction: when a segment
holds superseded entries, the next editor open copies its live entries into a
new segment and deletes the old one. For a worktree that means a whole golden
segment turns private. On Linux/btrfs, 10 texture reimports left 81 KB dead in
a 476 MB segment, and the next open compacted it: **+455 MiB**. One reimport
did not trigger it. The 807 MB segment held out until most of it was dead.
A post-build golden does the same on first open. The copied entries sit at unaligned
offsets, so no clone or dedupe can share them again. On Windows/ReFS the
reimport case reproduces too: material edits compacted a segment on the
monorepo project (+291 MiB) and the DOTS one (+140 MiB), most of their "after"
figure above. The 41k-file project's 1 GiB segments did not compact, and the
post-build case did not reproduce on ReFS.

Budget the "after" column, not the `uwt new` one, plus about one segment for
each round of edits that reimports textures, models or other large-artifact
assets.

## Quick start

Commit this skill folder to the repo, wherever the agent reads skills from
(`.agents/skills/`, `.claude/skills/`, ...). `new` resets every
worktree to its branch and cleans untracked files, so an uncommitted skill is
not in the worktrees it creates, and agents working there cannot reach uwt
(`new` warns, and its JSON carries the script's absolute path as `uwt`).

In a checkout whose `Library/` is imported and whose editor is **closed**:

```bash
uwt=<skill folder>/scripts/unity-worktree-cow.sh   # Git Bash on Windows
$uwt doctor                  # ALWAYS first: a live clone probe, not a capability flag
$uwt seed                    # snapshot project + Library into .git/uwt/golden
$uwt new feature/my-thing    # git worktree add + clone + hydrate
```

Hydrating a worktree created some other way (by hand, or by an agent's own
worktree isolation, such as Claude Code's `isolation: worktree`):

```bash
$uwt hydrate path/to/that/worktree
```

The two differ in what they share. `new` clones the whole snapshot, so source
and art files share blocks with the golden as well as the Library. `hydrate`
only adds the Library: the worktree's files are the ones its creator checked
out, and cost their full size.

`hydrate` is safe to run every time, which is what an agent's worktree setup
script needs (Codex's, for one): a worktree that already has a `Library/` is
left alone and the exit code is 0. With `--json` the script can tell the
outcomes apart:

| Outcome | Record |
|---|---|
| Library cloned from the golden | `ok`, `value.action` = `hydrated` |
| A Library was already there | `ok`, `value.action` = `kept`; `value.library` is `uwt` or `other`; `value.foreign_build_state` lists build state made in another checkout (below), empty when there is none |
| No snapshot yet | `error`, exit 2, `reason` = `no_golden` |
| Editor has the project open | `error`, exit 3, `reason` = `editor_busy` |
| Volume cannot clone | `error`, exit 2, `reason` = `unsupported_volume` |
| Worktree and golden on different volumes | `error`, exit 2, `reason` = `different_volume` |
| ReFS copied files instead of cloning them (Troubleshooting) | `error`, exit 2, `reason` = `clone_copied` |

### A `Library/` copied in by hand

uwt never clones `Bee` or `BurstCache`, but a `Library/` copied from another
checkout brings them, and so does moving a project after it has built a
player. Unity does not notice: Bee records the project path in each player
DAG's input file and Burst records it in its cache manifest, and a build at the
new path rewrites neither. `doctor`, `hydrate` and `list` read those two
records and report any that name another checkout:

```
! Library/BurstCache holds player-build state made in another checkout: /work/slot-1
```

The fix is to delete `Library/Bee`, `BurstCache`, `BuildCache` and
`ScriptAssemblies` in that worktree with the editor closed, or to run
`hydrate --force`. It is a warning, never a refusal, and it only sees a
`Library/` in which a player has been built.

## Commands

| command | what it does |
|---|---|
| `doctor [PATH]` | Proves this volume block-clones by doing one and reading the refcount back. Checks the golden and cache root are on the project's volume, which open-file check the interlock will use, whether an editor is live, and the golden's state. Warns on Windows when long paths are off, and when the `Library/` holds build state made in another checkout. On Windows, estimates how many more worktrees fit under ReFS's per-block reference limit, and fails at none. |
| `seed [PATH] [--force]` | Snapshots the working tree and `Library/` (minus the deny list) plus the git index. Refuses while an editor or Data Store has the project open. Cheap; re-run after editor upgrades. |
| `new BRANCH [--path DIR] [--base REF] [--inherit-untracked] [--init-submodules] [--verify] [--json]` | `git worktree add --no-checkout`, clone the snapshot, hand git the snapshot's index, `reset --hard` to the branch, verify zero tracked differences, clean inherited untracked files except those `.uwt-keep` lists, hydrate `Library/`. Refuses before registering anything if the volume cannot clone, or if it folds case and the branch has paths that collide by case. Rolls back on failure. |
| `hydrate [PATH] [--force] [--json]` | Gives an existing worktree a `Library/` cloned from the golden. One that already has a `Library/` is left alone (exit 0), with a warning if it holds build state made in another checkout; `--force` replaces it, and keeps the old one until the new one is in place. |
| `list [PATH] [--json]` | Every worktree of the repo, including ones uwt did not create, with its branch, lock state, and whether its `Library/` came from uwt (`uwt`), from an editor (`other`), or is absent (`none`), and a `foreign-build-state` tag where it applies. |
| `measure [PATH...] [--by N] [--json]` | Private disk of each worktree and the golden against all the others, by physical-block overlap, with the largest private groups. Read-only. See "Measuring it yourself". |
| `remove PATH [--force] [--delete-branch] [--json]` | `git worktree remove` behind the editor interlock. A dirty worktree needs `--force`; a locked one needs `git worktree unlock` first. The branch is kept, or with `--delete-branch` deleted as `git branch -d` would, only when it holds no work of its own. Refuses the main worktree. |

Run `new` from inside the repo. `--path` is relative to your directory; the
default is `<repo>-<branch>` beside the repo. Several `new` calls can run at
once: the golden is only read, and each call writes only inside its own
worktree. The golden lives at
`<repo>/.git/uwt/golden`; set `UWT_CACHE_ROOT` when worktrees live on a
different volume from the repo (the golden must be on the worktrees' volume).

Exit codes: `0` ok · `2` failure · `3` refused by the editor interlock.

For agents, `list`, `new`, `hydrate`, `remove` and `measure` take `--json`: the human output moves to
stderr and stdout carries exactly one record, either
`{"status":"ok","command":"new","value":{...}}` or
`{"status":"error","exit":2,"reason":"no_golden","message":"..."}`. `reason`
is there when the failure is one a script can act on: `no_golden`,
`editor_busy`, `unsupported_volume`, `different_volume`, `other_project`,
`clone_copied`.
`hydrate`'s value has `project`, `action`, `library`, `build_target`,
`foreign_build_state` and `seconds`. `new`'s value has `path`,
`project`, `uwt` (this script's absolute path), `branch`, `head`, `seconds`,
`verified`, `submodules_uninitialized` and `kept` (the `.uwt-keep` paths it
kept); `remove`'s has `path`, `branch` and
`branch_deleted`.

A project in a subdirectory of its repo (a monorepo) works: `seed` records
the offset and `new` clones the snapshot back to it. Tracked files outside the
project are written by git rather than cloned, so this pays off when they are
small. One golden per repo, so one Unity project per repo.

## Requirements

A filesystem that block-clones, with golden and worktrees on **one volume**:

- **Windows**: ReFS (Dev Drive) on Windows 11 24H2 or later. Runs under Git
  Bash and clones with robocopy. NTFS cannot clone. Keep ReFS dedup off on
  that volume (`Get-ReFSDedupStatus`, as administrator). Dedup folds repeated
  blocks inside a file, so one block can already carry a thousand references
  before any clone, and each clone of the file adds as many again. ReFS stops
  cloning a block at 8,176 references, and on a deduplicated volume that came
  at the seventh worktree of a mid-size project. `doctor` estimates how many
  more worktrees fit, and `seed`, `new` and `hydrate` fail with
  `clone_copied` once none do (see Troubleshooting). Turning dedup off does
  not undo the blocks it already folded or compressed. `measure` cannot
  locate compressed extents, which dedup and ReFS compression both make, so
  it reports them as `compressed` and leaves them out of `allocated`,
  `private` and `shared`.
- **macOS**: APFS. `new` re-reads every tracked byte once there, so on a
  large LFS project it takes about a minute (see Troubleshooting).
- **Linux**: btrfs, XFS with `reflink=1`, ZFS ≥ 2.2 (`measure` excepted). ext4
  cannot.

There is no copy fallback. On a volume that cannot clone, `doctor` says so and
every command refuses, because a byte copy of the project is the problem this
tool exists to avoid. A silent byte copy is also the single most likely way a
do-it-yourself version of this goes wrong: robocopy on NTFS or on a pre-24H2
build, `cp` without `--reflink`, or a cross-volume target all copy 24 GiB and
say nothing.

### Unity versions

Every version below has opened a hydrated worktree without a reimport. Private disk is per worktree, after its first open.

| Unity | build | platform | project | imports, cold → hydrated | after first open | plain checkout |
|---|---|---|---|---|---|---|
| 6.0 LTS | 6000.0.84f1 | Linux, btrfs | URP sample | 5,597 → 1 | 204 MiB | 3,537 MiB |
| 6.3 LTS | 6000.3.25f1 | Linux, btrfs | URP sample | 5,809 → 1 | 183 MiB | 3,773 MiB |
| 6.3 LTS | 6000.3.29f1 | Windows, ReFS | 3D (URP) template | 4,439 → 0 | | |
| 6.6 | 6000.6.4f1 | Windows, ReFS | production, four agents | ~5 | 2.50–2.64 GiB | ~31 GiB (estimated) |
| 6.7 (beta) | 6000.7.0a4 to b10 | Windows, macOS, Linux | the four projects above | 0–6 | see the first table | |
| 7.0 (alpha) | 7000.0.0a20 | Windows, ReFS | URP sample | 5,930 → 1 | 380 MiB | 3,476 MiB |

What changes between versions is the Library, not the tool:

- **Before 6.6** artifacts are per-file, in `Library/Artifacts/`, and a
  reimport leaves the superseded ones shared: 50 texture reimports cost
  +51 MiB on 6.0 and 6.3. From 6.6 they are packed into `DataStore`, which
  compacts (see above).
- **From package manager 9.36** (6000.7.0b10, 7.0) installs are recorded in
  `Library/PackageManager`. uwt clones it; without it every first open
  reinstalls the packages and `PackageCache` stops being shared.

2022.3 and earlier probably work: the mechanism is the same, and nothing in
the script checks the version. They have not been tested. uwt needs an Asset
Database v2 Library (`Library/ArtifactDB`, Unity 2019.3 on); `seed` refuses
one without it. On an untested version, run `doctor`, then `seed`, `new` and
an editor open, and check the import count and `measure` before relying on it.

## Unity Version Control (Plastic)

Plastic workspaces get the same commands. uwt picks git or Plastic by the
nearest `.git` or `.plastic` above the project; `cm` must be on `PATH` and
the server reachable. On the 41.5k-file project a new workspace cost 353 MiB
and ~10 s, and opened with 0 assets imported.

- **The golden** is `<main workspace>/.plastic/uwt/golden`, with the
  workspace's `plastic.wktree` and `plastic.selector` beside it. The wktree is
  cm's equivalent of git's index: mtime and size per file, trusted without a
  rehash. Workspaces are independent, so the seeded one is main; workspaces uwt
  creates point back to it in `.plastic/uwt-main`, and one made by hand finds
  it among the repo's workspaces.
- **`new BRANCH`** takes a branch path (`/main/task`); a bare name is a child
  of the current branch. A missing branch is created on the server, where the
  team sees it, from `--base` (`cs:N`, `lb:NAME`, `br:/path`; default the
  current changeset), and only once the workspace is known good. Steps:
  `cm workspace create` into an empty directory (its own name and GUID), clone
  the snapshot, place the snapshot's wktree and selector (never
  `plastic.workspace`), `cm undo -r` to the snapshot's changeset, `cm switch`,
  require zero pending or local changes, delete private and ignored files
  except those a checked-in `.uwt-keep` lists, hydrate. The workspace is named after its directory, which must be unused
  as a workspace name on the machine. Rolls back on failure, branch included.
- **`seed` refuses pending changes** (checkouts, adds, moves, deletes,
  merges): the wktree would carry them, and any exclusive lock a checkout
  holds, into every workspace. Edits without a checkout only warn, as with
  git. Edits hidden by `hidden_changes.conf` do not carry over either: `cm
  undo` ignores them, so `new` deletes them and undo restores the file.
- **`--verify` on every OS.** It hashes every controlled file against the
  server's MD5. cm never re-hashes a clone the way git does on macOS and
  Linux, so without it a snapshot file changed behind matching mtime and size
  gets through. It refuses where `eolconversion.conf` is in effect: converted
  text files cannot match the server's hashes.
- **`remove`** refuses pending changes, edits and private files without
  `--force`; with it, pending changes are undone first, which releases their
  locks, then `cm workspace delete`. Refuses the main workspace (the one
  holding the golden). The branch is kept; `--delete-branch` deletes it from
  the server only when it has no changesets and no other workspace is on it,
  so the branches `new` creates need not pile up for the team to see.
- **Cloud repositories** work the same as a local server. Unity Cloud
  organizations are addressed as `org@unity` (not the older `org@cloud`), and
  keep repos under a project, `Project/Repo@org@unity`; the project must
  exist in the Unity Cloud dashboard before `cm` can create a repo in it.
- **Not supported:** partial (Gluon) and dynamic workspaces, which are
  refused. `--init-submodules` is git only; Xlinks are left to cm and are
  untested.
- **Tested** by the suite on ReFS, APFS and btrfs, against a local server and
  Unity Cloud; end to end with a real project (seed, `new`, editor open) on
  Windows only.

## Rules that matter

**Seed with the editor closed; uwt refuses otherwise.** Cloning a memory-mapped
LMDB mid-write captures a torn read. The interlock checks the pid in
`EditorInstance.json` and whether `ArtifactDB`, `SourceAssetDB`, `uds.db` and
`Temp/UnityLockfile` are open in another process. Only the second check is
unfoolable, so it never depends on an optional tool: Windows uses a rename
probe (Unity opens these files without `FILE_SHARE_DELETE`), Linux scans
`/proc` for open descriptors and memory maps, macOS uses `lsof`, which is
always present. `doctor` prints which one is in use. The Unity 6.6+ Data Store
runs out of process and can outlive the editor for a few seconds; wait and
retry. **uwt never closes the editor for you**: `unity close` exits without
saving.

**Worktrees are reset to their branch.** Uncommitted edits in the checkout you
seeded from do not carry over, and because the Library was imported from them,
each worktree reimports those assets on first open. That includes `ProjectSettings/ProjectVersion.txt`:
if the running editor is newer than the committed version, commit the bump
before seeding, or every worktree declares the old version and hydrate warns.

**Seed on the platform you build for.** The golden carries the active build
target, so every worktree opens on it. That saves a platform switch when the
target is the one you build, and costs one in every worktree when it is not
(a golden left on Android, worktrees building for macOS). `seed`, `hydrate`
and `doctor` print the golden's build target.

**Re-seed after an editor upgrade.** A Library from another editor version is
usable (Unity upgrades or reimports it, exactly as when a single checkout
switches branches) but the reimport lands as private disk. `hydrate` warns
when the golden's version differs from the worktree's.

**Never clone worktree-to-worktree, only from the golden.** ReFS caps a
block at 8,176 references; chaining multiplies them. uwt only ever clones the
golden.

**Keep Windows worktree roots short** unless `LongPathsEnabled=1`:
`Library/PackageCache` paths approach 260 characters on their own. `doctor`
warns, and so does `new` when the target root would push the snapshot's
deepest file past the limit; the default `<repo>-<branch>` path often does.

**Remove worktrees with `uwt remove PATH`**, which refuses while an editor
has the worktree open. Plain `git worktree remove` works too, with the editor
closed; the `Library/` inside is ignored, private data and does not make the
worktree count as dirty.

**Submodules are left uninitialised**, as `git worktree add` leaves them: the
snapshot's copies carry the source's `.git` link, which is either broken in a
new worktree or points at the source's own submodule repository, so `new`
empties them. `--init-submodules` runs `git submodule update --init
--recursive` in the worktree; those bytes are written by git, not cloned. A
Unity package vendored as a submodule is missing until then.

**Case collisions are refused on case-folding volumes** (APFS and ReFS by
default). Two paths that differ only by case, file or directory, would land
on one name and the tree could never verify, so `new` names them and refuses
before registering. `doctor` says which kind of volume you are on.

## Parallel editors

Each worktree is its own project to Unity, so one editor per worktree runs
side by side. Two things are shared by default and must be overridden:

- **The log.** Every GUI editor writes the same per-user `Editor.log`
  (`%LOCALAPPDATA%\Unity\Editor\` on Windows), so parallel editors overwrite
  each other's. Open each with `-logFile <worktree>/Logs/Editor.log`.
- **Which editor a command reaches.** Anything that addresses a running editor
  by project, such as the `unity` CLI, needs that worktree's path on every
  call (`--project-path <worktree>`), or it can land on a sibling's editor.

For an agent, per worktree:

1. `new BRANCH --json`; keep `value.project` and `value.uwt`.
2. Open the editor on `value.project` with its own `-logFile`, and wait for it
   to finish the first open (a full script compile; see above).
3. Work, targeting that project explicitly.
4. Save and close the editor. uwt never closes it for you.
5. `value.uwt remove value.path`. `remove` refuses while the editor is up.

## What is cloned, and what is not

The Library is cloned **whole, minus a short deny list**. Copying a project
directory is something Unity supports; the deny list is the set of entries
whose worst failure is not "Unity rebuilds it" but "a build silently uses
another worktree's state". They are also all cheap to rebuild, so denying
them costs almost nothing. Measured: 335 of the 347 files in a Library that
contain absolute paths are in `Bee` and `BurstCache`, and both are regenerated
by the first build.

- **Denied**: `Bee`, `BurstCache`, `BuildCache` (build-system state keyed by
  absolute path), `ScriptAssemblies` (compiled output of *this* branch's
  scripts), `Search`, `TempArtifacts` (indexes derived from the artifact DB).
- **Never**: `EditorInstance.json`, `ProtocolInstance.json`, `Pipeline/`,
  `*.pid`, `*-lock`, `uds.lock`, `*.index-lock`. These identify or lock a
  running editor; they are stripped after every clone.
- **Everything else is cloned**: `PackageCache`, `PackageManager` (its install
  record is what stops the package manager reinstalling `PackageCache`),
  `DataStore`, `ArtifactDB`, `SourceAssetDB`, `ShaderCache`, the `Build*`
  settings, `PlayerDataCache`, per-user UI state. The `Build*` files are the
  best value per byte: they
  carry the active build target, so the worktree opens on the same platform
  without a platform-switch reimport.

From the working tree, `Temp`, `Logs`, `obj`, `UserSettings`, `Build*`,
`ProfilerCaptures`, IDE directories, and `*.csproj`/`*.sln` (regenerated per
checkout, full of absolute paths) are left out of the snapshot. Untracked files
that are in the snapshot are removed from a new worktree unless you pass
`--inherit-untracked`.

To keep some of them, such as build output a first open or a CI warmup would
otherwise rebuild, commit a `.uwt-keep` at the root of the repo or workspace:

```
# one path per line, relative to the root; no globs
AssetBundles
Assets/StreamingAssets/aa
```

`new` reads the copy committed on the branch it checks out, so a branch can
keep less, and names what it kept (`kept` in `--json`). Kept files were built
from the snapshot's commit; on a branch that changes what they are built from
they are stale, and the project has to rebuild them.

The deny list is measured, not argued. Grafting a whole `Bee` into a worktree and building a player there (Unity 6000.7.0b1,
ReFS): the build succeeded but took 33 s *longer* than without the graft, kept
the donor's player DAG and stripper response file, read the donor's link
configuration through them, and shipped an `Assembly-CSharp.dll` that names
the donor path. It saved about 64 MiB.
The same class of risk applies to any future `Library/` entry that keys
artifacts by absolute path.

## How `new` works, and why each step is there

1. `git worktree add --no-checkout` registers the worktree and writes no files.
2. The snapshot (minus `Library`) is cloned in, one directory-level clone.
   robocopy copies a file ReFS will not clone and still reports success, so
   on Windows this and every other clone then reads the reference counts of
   the 32 largest files it wrote and rolls back if any was copied.
3. The snapshot's git index is copied into the worktree's git dir. git decides
   "unchanged" from the stat data cached in the index, and the clone
   preserves mtimes, so every file that matches is skipped.
4. `git -c core.checkStat=minimal reset --hard`. git's default stat check
   includes inode and ctime, and a clone always has a new inode, so without
   this git rewrites every file and `new` is *slower* than plain git (measured
   on btrfs: 12.9 s versus 12.1 s; with it, 0.7 s). Only files that differ
   between the snapshot's commit and the target branch are written.
5. Zero tracked differences are required, or the worktree is rolled back.
   Verified same-commit and cross-branch at 84% churn. The check is a plain
   `git status`. On macOS and Linux a clone's new inode fails its stat check,
   so it re-hashes every tracked file once (LFS files through git-lfs) and
   writes fresh stat data back to the index. That makes it a content check,
   and it keeps later git commands fast. It costs time in proportion to the
   tracked bytes; Git for Windows reports no inodes, so Windows skips it.
   The status runs with `core.checkStat=default` whatever the repo is
   configured with, since `minimal` would let it pass on stat alone.
   `--verify` matters on Windows: it re-hashes every tracked file against a
   fresh index, the content check Windows otherwise lacks, reading every
   tracked byte once. On macOS and Linux the status has already done exactly
   that, so `--verify` says so and skips a second pass (about a minute on the
   23.5 GB LFS project).
6. `git clean -xdf`, sparing what `.uwt-keep` lists, then `Library/` is
   cloned from the golden.

## Cost model

Marginal disk is **~1 cluster (4 KiB) per file, independent of size**, so cost
tracks file count, not bytes, and the ratio improves with project size. Files
under 4 KiB share nothing (stored resident); files over 512 KiB share 99.9%
whatever they contain. From a file-size histogram alone this predicts a fresh
worktree to within one file on all four projects above, and files under 4 KiB
are 68–74% of the cost on every one of them. Content type decides how much
there is to save, not what a worktree costs.

Two corrections when predicting from a histogram: identical trees can store a
different number of files inline (a golden 50,370, a fresh worktree of it
57,111), and every inline file is a private cluster, so allow a few percent.
On btrfs, files up to 2 KiB (the default `max_inline`) live inside its
metadata instead: a clone copies them, and `measure` counts each at its size.

## Measuring it yourself

```bash
$uwt measure                 # every worktree of the repo, and the golden
$uwt measure path/to/wt      # just that one, still against all the others
$uwt measure --by 3 --json   # group private bytes deeper; one JSON record
```

A block is private to a worktree when no other tree (the main checkout and its
`.git`, the golden, sibling worktrees) maps the same physical block. `measure`
reads physical extents directly: `FSCTL_GET_RETRIEVAL_POINTERS` on Windows
(through PowerShell and inline C#), FIEMAP on Linux and `F_LOG2PHYS_EXT` on
macOS (through `python3`). Each block counts once per tree, so the groups add
up to the tree. Files stored resident on ReFS count as one private cluster
each; files stored inline on btrfs count their size, which is data in btrfs
metadata (stored twice on a single-device volume, which `measure` does not
count, as it does not count RAID copies of data). Data still in the write cache has no blocks yet, and a cached overwrite
of a clone still maps to the shared ones, so `measure` flushes every file
written in the last 30 minutes before reading it; it is safe to run right
after work, with the editor closed. On ReFS it takes 30 s for a 41.5k-file project with four worktrees and
the golden, ~50k files each, and gives the same answer every run. ZFS clones
blocks but does not report physical extents, so `measure` refuses there
(exit 2).

On compressed btrfs (`compress`, `compress-force`, `chattr +c`) the kernel
reports where a compressed extent starts but not how long it is on disk, only
its uncompressed length. `measure` still tells shared from private exactly,
since every reference to an extent reports the same start, but it estimates
each one's size from the gap to the next extent, capped at 128 KiB, and says
how many it estimated. The estimate is an upper bound, close when the data was
written in one pass: on a `compress-force=zstd:3` volume holding a 41k-file
project, two worktrees and the golden, `allocated` came within 1.4% of
`compsize` for every tree. Inline files are counted uncompressed, which there
overstated each tree's private by about 28 MiB. `compsize` (run as root) reads
the exact sizes.

On ReFS, dedup and compression leave compressed extents with no physical
address at all, so neither their size on disk nor who shares them can be
read. `measure` lists them per tree as `compressed` (logical size) and leaves
them out of `allocated`, `private` and `shared%`. Where they are a large part
of a tree, its figures say little: on a deduplicated volume, the
`Library/DataStore` of a project with 39k tracked files held 4.7 GiB of them.

What not to use:

- **Free space and `du`.** Free space updates lazily on ReFS and APFS, and
  `du` counts shared blocks in full for every file.
- **Summed ReFS refcounts** (`fsutil file queryExtentsAndRefCounts`, Ref == 1
  as private). On one file it is stable, which is why `doctor` can use it.
  Over a tree, after heavy writes on the volume, it is not: an idle golden
  read 197, 324, 782, 1,028, 1,534 and 1,642 MiB private in six back-to-back
  runs, with 10–25k files flipping between Ref 1 and 2. Physical extents do
  not move.
- **`btrfs fi du` before a `sync`**: it undercounts until dirty pages are
  allocated. `measure` flushes each file first on Linux; on macOS it reports
  such data as unmapped, so `sync` first.

To check a build for path leaks between worktrees, grep for path fragments,
not the bare project name: Unity bakes `productName` into `app.info` and
`globalgamemanagers`.

## Deliberately not supported

- **Sharing one `Library/` via junction or symlink.** Unity 6 moved
  `UnityLockfile` to `Temp/`, so two editors get no mutual exclusion, plus
  LMDB lock contention and reimport thrash.
- **Hardlinking the artifact DBs.** No copy-on-write; Unity mmap-writes LMDB
  and would corrupt every sibling worktree.
- **A local Unity Accelerator.** Costs ~2× Library size; the wrong shape for a
  disk problem.
- **`refsutil dedup`.** Post-hoc, so it needs the full duplicate set allocated
  first, and it contends with cloning for the same reference budget.
- **Copy, hardlink-farm and partial-clone fallbacks.**
  They let the tool run where it cannot deliver its value.

## Troubleshooting

- `seed` refuses but the editor is closed: `Unity.DataStore` can outlive the
  editor for a few seconds; on Windows check `tasklist | findstr DataStore`.
  If it is genuinely orphaned (no editor anywhere), ending it is safe: its
  state lives in `Library/DataStore/`.
- `doctor` says no live editor while a `unity.exe` process is running: that is
  likely the `unity` CLI (`%LOCALAPPDATA%\Unity\bin\unity.exe`), not an
  editor. The interlock deliberately does not match process names; it checks
  the pid in `EditorInstance.json` and whether the databases are open.
- `doctor` says cloning does not work on a ReFS volume: Windows older than 11
  24H2, or the cache root is on another volume (set `UWT_CACHE_ROOT`).
  Also check the volume is actually ReFS (`df -T` under Git Bash, or
  `Get-Volume`).
- `doctor` says cloning does not work on Linux: ext4 cannot; XFS must have
  been created with `-m reflink=1` (`xfs_info <mount> | grep reflink`).
- The disk fills up after a successful `new`: cloned blocks diverge lazily,
  when Unity writes. Budget as above.
- `seed`, `new` or `hydrate` fails with "ReFS copied N of the largest files
  instead of cloning them" (`clone_copied`): ReFS refused to clone those
  files (error 347, a block at its 8,176-reference limit) and robocopy copied
  them instead, reporting success; uwt checks and rolls back. The usual cause
  is ReFS dedup on the volume (see Requirements): `Get-ReFSDedupStatus` as
  administrator. `doctor` names the file that fills first and estimates how
  many more worktrees fit. Re-seeding does not help, since the golden shares the
  source's blocks. Removing worktrees does, about 15 s after the delete, when
  ReFS releases their references. Turn dedup off for that volume so it stops
  creating more.
- `new` reports tracked differences after reset and rolls back: the snapshot's
  index did not match its files (mtimes not preserved). Re-seed and retry.
- Every fresh worktree spends minutes importing: the golden is from another
  editor version (see `hydrate`'s warning), it was seeded before the project
  was fully imported, or the source had uncommitted `.meta` edits.
- An LFS file is still a pointer in a new worktree: it is a pointer in the
  source too. uwt clones the source's state; `git lfs pull` in either.
- A tracked directory uwt excludes (`.idea`, `Build`) costs its full size: git
  writes it, since it was not cloned.
- `new` is slow in "tracked tree matches" on macOS or Linux: that is step 5's
  `git status` re-hashing the tracked content, LFS included, because every
  cloned file has a new inode. It scales with tracked bytes (URP, 0.95 GB:
  8 s for the whole `new`). Measured on macOS: 65.5 s of a 78 s `new`
  for 23.5 GB of LFS content; the reset itself took 0.4 s. On Linux btrfs:
  12 s of a 13 s `new` for 41k tracked files, 5.3 GB with LFS. It is paid once per
  worktree. Skipping it would only move it to the first `git status` anyone
  runs there. `GIT_TRACE2_PERF=/tmp/t.txt` on the `new` shows it as the
  `refresh` region.
