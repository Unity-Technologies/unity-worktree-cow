# unity-worktree-cow: details

The measurements, internals and design rationale behind `SKILL.md`. Nothing
here is needed for routine use; `PLASTIC.md` covers Plastic and
`TROUBLESHOOTING.md` failures.

## Measurements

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
(2.01–2.02 GiB on the 41k-file project).

### First open

A hydrated worktree opens with 0–6 assets imported, against 4,035–23,451 cold.
That is not a free open: the first one compiles every script assembly and
resolves packages, because `Bee` and `ScriptAssemblies` are denied. On the
production project it took 396–419 s with four editors opening at once:
`CompileScripts` 205–212 s, `ImportOutOfDateAssets` 86–115 s (for ~5 actual
imports), `InvokePackagesCallback` 34–39 s, `CategorizeAssets` ~29 s. Most of
that is the editors contending with each other, not the clone: on the 41k-file
project one editor alone spends 39 s in `CompileScripts` and 7 s in
`ImportOutOfDateAssets`, four at once 160–168 s and 17–41 s. As a range:
36–104 s for one editor alone on the four projects above, up to ~7 minutes
with four at once on the production one.

The 0–6 figure assumes a golden seeded from a clean checkout. The Library is
imported from the donor's working tree, so whatever the worktree does not
share with it reimports on first open: uncommitted edits in the donor, a
branch that differs, changed packages. `Search` is denied too, so the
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

### DataStore compaction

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

## Unity versions

Every version below has opened a hydrated worktree without a reimport. Private disk is per worktree, after its first open.

| Unity | build | platform | project | imports, cold → hydrated | after first open | plain checkout |
|---|---|---|---|---|---|---|
| 6.0 LTS | 6000.0.84f1 | Linux, btrfs | URP sample | 5,597 → 1 | 204 MiB | 3,537 MiB |
| 6.3 LTS | 6000.3.25f1 | Linux, btrfs | URP sample | 5,809 → 1 | 183 MiB | 3,773 MiB |
| 6.3 LTS | 6000.3.29f1 | Windows, ReFS | 3D (URP) template | 4,439 → 0 | | |
| 6.6 | 6000.6.4f1 | Windows, ReFS | production, four agents | ~5 | 2.50–2.64 GiB | ~31 GiB (estimated) |
| 6.7 (beta) | 6000.7.0a4 to b10 | Windows, macOS, Linux | the four projects above | 0–6 | see Measurements | |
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
one without it.

## What is cloned, and what is not

Each worktree owns a real, private, independent `Library/`; nothing is
symlinked or shared by reference. That is the only model that preserves
Unity's assumption of exclusive ownership while making extra worktrees cheap.

The Library is cloned **whole, minus a short deny list**. Copying a project
directory is something Unity supports; the deny list is the set of entries
whose worst failure is not "Unity rebuilds it" but "a build silently uses
another worktree's state". They are also all cheap to rebuild, so denying
them costs almost nothing. Measured: 335 of the 347 files in a Library that
contain absolute paths are in `Bee` and `BurstCache`, and both are regenerated
by the first build.

- **Denied**: `Bee`, `BurstCache`, `BuildCache` (build-system state keyed by
  absolute path), `ScriptAssemblies` (compiled output of *this* branch's
  scripts), `Search`, `TempArtifacts` (indexes derived from the artifact DB),
  `VP` (Multiplayer Play Mode's virtual players: nested projects whose
  `Assets` and `ProjectSettings` link to the checkout that made them, each
  with a `Library` of its own; Unity recreates them when a player is
  activated). A golden seeded before an entry joined the list still holds
  it; hydrate leaves it out.
- **Never**: `EditorInstance.json`, `ProtocolInstance.json`, `Pipeline/`,
  `*.pid`, `*-lock`, `uds.lock`, `*.index-lock`. These identify or lock a
  running editor; they are stripped after every clone.
- **Everything else is cloned**: `PackageCache`, `PackageManager` (its install
  record is what stops the package manager reinstalling `PackageCache`),
  `DataStore`, `ArtifactDB`, `SourceAssetDB`, `ShaderCache`, the `Build*`
  settings files, `PlayerDataCache`, per-user UI state. The `Build*` files are the
  best value per byte: they
  carry the active build target, so the worktree opens on the same platform
  without a platform-switch reimport.

From the working tree, `Temp`, `Logs`, `obj`, `UserSettings`, `Build*`,
`ProfilerCaptures`, IDE directories, `*.user`, `*.csproj`/`*.sln` (regenerated per
checkout, full of absolute paths) and `.unity-pipeline-*` (a running editor's
pipeline port and eval token) are left out of the snapshot. A tracked
directory among them (`.idea`, `Build`) costs its full size: git writes it,
since it was not cloned.

A new worktree therefore has no `.csproj` or `.sln` until an editor has opened
it. Do not copy them in from another checkout to get a command-line compile
going: their `HintPath`s are absolute, so the compile links against that
checkout's `Library`.

Worktrees of the same repo that sit inside the project, such as Claude Code's
default `.claude/worktrees/<name>`, are left out too (`seed` names them). A
golden seeded by v0.3.5 or earlier holds a copy of each, and every new
worktree keeps it, because `git clean` does not remove nested checkouts:
re-seed with `seed --force`.

`.uwt-keep` keeps untracked files such as build output a first open or a CI
warmup would otherwise rebuild:

```
# one path per line, relative to the root; no globs
AssetBundles
Assets/StreamingAssets/aa
```

Kept files were built from the snapshot's commit; on a branch that changes
what they are built from they are stale, and the project has to rebuild them.

The deny list is measured, not argued. Grafting a whole `Library` into a worktree, building a player there and running it (Windows Mono on Unity 6000.3 and 6000.7, Linux IL2CPP on 6000.3):

- With Burst 1.8, a grafted `BurstCache` put Burst code compiled from the
  donor's source into a player built from changed source, and the player ran
  it: on Linux IL2CPP with the whole `Library` grafted, on Windows Mono with
  `BurstCache` alone. Burst 2.0.0 did not.
- With identical code, a grafted `Bee` ships files compiled in the donor that
  name its paths: `Assembly-CSharp.dll` under Mono, `global-metadata.dat`
  under IL2CPP.
- A user's IL2CPP build on macOS shipped the donor's
  `lib_burst_generated.bundle` byte for byte, with the donor's paths in its
  install name and debug map, until they dropped `Bee`, `BurstCache` and
  `BuildCache`.

The build succeeds every time, and build time is no guide: the graft halved
it on Windows and made it slightly slower on Linux. Windows IL2CPP, Android,
iOS, WebGL and consoles are not measured.

The same class of risk applies to any future `Library/` entry that keys
artifacts by absolute path.

### Foreign build state

A `Library/` copied from another checkout brings `Bee` and `BurstCache`, and
so does moving a project after it has built a player. Unity does not notice:
Bee records the project path in each player DAG's input file and Burst records
it in its cache manifest, and a build at the new path rewrites neither.
`doctor`, `hydrate` and `list` read those two records and report any that name
another checkout:

```
! Library/BurstCache holds player-build state made in another checkout: /work/slot-1
```

It is a warning, never a refusal, and it only sees a `Library/` in which a
player has been built.

One channel is outside `Library` and outside uwt: Unity's Bee cache is per
user, shared by every checkout on the machine. An IL2CPP player built in a
clean worktree took objects from it that were compiled in another checkout,
and its debug symbols name that checkout. Set `BEE_CACHE_DIRECTORY` per
worktree where symbols must point at their own sources.

## How `new` works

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

The step 5 re-hash scales with tracked bytes (URP, 0.95 GB: 8 s for the whole
`new`). Measured on macOS: 65.5 s of a 78 s `new` for 23.5 GB of LFS content;
the reset itself took 0.4 s. On Linux btrfs: 12 s of a 13 s `new` for 41k
tracked files, 5.3 GB with LFS. It is paid once per worktree; skipping it would
only move it to the first `git status` anyone runs there.

Submodule directories in the snapshot carry the source's `.git` link, which is
either broken in a new worktree or points at the source's own submodule
repository, so `new` empties them.

`--init-submodules` clones them instead. Git keeps a linked worktree's
submodule repositories in that worktree's own git dir
(`.git/worktrees/<name>/modules/`), so a plain
`git submodule update --init` fetches every submodule from its remote again
and writes all of its files: twice its size per worktree, none of it shared.
For each submodule, `new` clones the main checkout's repository, index
included, into the worktree's git dir. It then links the snapshot's copy of the
submodule's files to that repository and resets them to the commit the branch
records. As for the worktree itself, the reset rewrites only files whose mtime
or size differ from that index, and a status then checks the result. Nested
submodules, and a commit the main checkout lacks, are left to
`git submodule update`. It finds the nested repositories inside the cloned
one, and fetches and checks out only what changed. A submodule the main
checkout never initialised, one with an update mode other than `checkout`, or
one whose repository is on another volume than the snapshot is emptied and
left to git, as before. `submodules_cloned` in `new --json` counts the
submodules whose repository and files were both cloned.

In a monorepo, tracked files outside the project are written by git rather
than cloned, so the subdirectory layout pays off when they are small.

`new` and `hydrate` differ in what they share. `new` clones the whole
snapshot, so source and art files share blocks with the golden as well as the
Library. `hydrate` only adds the Library: the worktree's files are the ones
its creator checked out, and cost their full size. On a code-heavy project
that is nearly all of the saving anyway (one measured 0.3–0.45 GB of tree
beside a 33 GB Library); `new` earns its place when the tree is gigabytes of
assets.

## The editor interlock

Cloning a memory-mapped LMDB mid-write captures a torn read. The interlock
checks the pid in `EditorInstance.json` and whether `ArtifactDB`,
`SourceAssetDB`, `uds.db` and `Temp/UnityLockfile` are open in another
process. Only the second check is unfoolable, so it never depends on an
optional tool: Windows uses a rename probe (Unity opens these files without
`FILE_SHARE_DELETE`), Linux scans `/proc` for open descriptors and memory
maps, macOS uses `lsof`, which ships with it. Where `lsof` is missing, `seed`,
`hydrate` and `remove` refuse (`interlock_unavailable`) rather than skip the
check. `doctor` prints which one is in use. The Unity 6.6+ Data Store runs out
of process: on a normal close the editor stops it before exiting, and after a
crash a watchdog ends it (at once on Windows, within about 15 s on macOS and
Linux). The interlock deliberately does not match process names.

## ReFS dedup and the reference limit

ReFS stops cloning a block at 8,176 references. Dedup folds repeated blocks
inside a file, so one block can already carry a thousand references before
any clone, and each clone of the file adds as many again; on a deduplicated
volume the limit came at the seventh worktree of a mid-size project. This is
also why uwt only ever clones the golden: chaining clones multiplies
references.

Turning dedup off does not undo the blocks it already folded or compressed.
Re-seeding does not help either, since the golden shares the source's blocks.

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

Cloned blocks diverge lazily, when Unity writes, so the disk can fill up after
a successful `new`. Budget the "after" figures, not the fresh ones.

## Measuring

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
  allocated. `measure` flushes each file first on Linux, and each file
  written in the last 30 minutes on macOS.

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
- **Copy, hardlink-farm and partial-clone fallbacks.** A silent byte copy is
  the most likely way a do-it-yourself version of this goes wrong: robocopy on
  NTFS or on a pre-24H2 build, `cp` without `--reflink`, or a cross-volume
  target all copy 24 GiB and say nothing.
  They let the tool run where it cannot deliver its value.
