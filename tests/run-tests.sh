#!/usr/bin/env bash
#
# Regression suite for scripts/unity-worktree-cow.sh. Synthetic fixtures only: a
# fake Unity project and a fake Library, built in a temp directory. No Unity.
#
# usage: tests/run-tests.sh [ROOT]
#   ROOT is where fixtures are built (default: a temp dir). Point it at a
#   volume that block-clones (ReFS, APFS, btrfs, XFS reflink=1) to run every
#   group; elsewhere the groups that need cloning assert the REFUSAL paths and
#   report the rest as SKIP.
#
# exit 0 all assertions passed | 1 something failed | 2 could not run

set -uo pipefail
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
UWT="$HERE/../skills/unity-worktree-cow/scripts/unity-worktree-cow.sh"
[ -f "$UWT" ] || { echo "missing $UWT"; exit 2; }

ROOT="${1:-$(mktemp -d "${TMPDIR:-/tmp}/uwt-tests-XXXXXX")}"
mkdir -p "$ROOT" || exit 2
ROOT="$(cd "$ROOT" && pwd)"
case "$(uname -s)" in *_NT*) WIN=1 ;; *) WIN=0 ;; esac   # MINGW64_NT, UCRT64_NT, MSYS_NT, ...

PASS=0; FAILN=0; SKIPN=0
pass() { PASS=$((PASS+1)); printf '  PASS  %s\n' "$*"; }
fail() { FAILN=$((FAILN+1)); printf '  FAIL  %s\n' "$*"; }
skip() { SKIPN=$((SKIPN+1)); printf '  SKIP  %s\n' "$*"; }
check() { # check <description> <command...>
  local d="$1"; shift
  if "$@" >/dev/null 2>&1; then pass "$d"; else fail "$d"; fi
}
group() { printf '\n%s\n' "$*"; }
uwt() { bash "$UWT" "$@"; }
# All-of predicates, so a check can name several paths without a shell
# operator escaping the `check` call.
exists()   { local f; for f in "$@"; do [ -e "$f" ] || return 1; done; }
nonempty() { local f; for f in "$@"; do [ -s "$f" ] || return 1; done; }
absent()   { local f; for f in "$@"; do [ ! -e "$f" ] || return 1; done; }
# One JSON document on stdin, optionally with a python expression over it (d)
# that must be truthy. Falls back to a shape check where there is no python.
PY="$(command -v python3 || command -v python || true)"
json_is() { # json_is [expr] <<<"$json"
  if [ -n "$PY" ]; then "$PY" -c 'import json,sys; d=json.load(sys.stdin); sys.exit(0 if eval(sys.argv[1]) else 1)' "${1:-True}"
  else grep -q '^{"status":'; fi
}
# Any extent of <file> with ReFS Ref > 1, parsed as a number (a pattern on the
# hex digits would also accept a zero-padded 0x01).
shares_blocks() {
  fsutil file queryExtentsAndRefCounts "$(cygpath -w "$1")" \
    | awk '{ for (i = 1; i < NF; i++) if ($i == "Ref:") {
               h = tolower($(i + 1)); sub(/^0x/, "", h); v = 0
               for (j = 1; j <= length(h); j++) v = v * 16 + index("0123456789abcdef", substr(h, j, 1)) - 1
               if (v > 1) shared = 1 } }
           END { exit !shared }'
}

# ------------------------------------------------------------------ fixture
PROJ="$ROOT/proj"
rm -rf "$ROOT"/proj "$ROOT"/proj-* "$ROOT"/wt-* "$ROOT"/plain
mkdir -p "$PROJ" && cd "$PROJ" || exit 2
# The branch is named, never left to init.defaultBranch: the groups below return to it by name.
git init -q -b main && git config user.email t@t && git config user.name t && git config core.autocrlf false \
  || { echo "fixture: git init failed"; exit 2; }
mkdir -p ProjectSettings Assets/Scenes Packages Library/PackageCache/com.x@abc Library/PackageManager/Cache Library/DataStore/00 \
         Library/Bee Library/BurstCache Library/ScriptAssemblies Library/Search Library/Pipeline Library/ShaderCache Temp obj
printf 'm_EditorVersion: 6000.7.0b1\nm_EditorVersionWithRevision: 6000.7.0b1 (deadbeef)\n' > ProjectSettings/ProjectVersion.txt
echo scene > Assets/Scenes/A.unity; echo '{}' > Packages/manifest.json; echo tracked > README.md
printf '/Library/\n/Temp/\n/obj/\n*.csproj\n*.sln\n' > .gitignore
head -c 300000 /dev/urandom > Library/ArtifactDB
head -c 200000 /dev/urandom > Library/SourceAssetDB
head -c 100000 /dev/urandom > Library/DataStore/uds.db
head -c 100000 /dev/urandom > Library/DataStore/UDSData_3.bin
echo pkg > Library/PackageCache/com.x@abc/package.json
echo '{"packages":{"com.x":{"fingerprint":"abc"}}}' > Library/PackageManager/install.db; echo sig > Library/PackageManager/Cache/sig
echo dag > Library/Bee/x.dag; echo burst > Library/BurstCache/b.dll; echo dll > Library/ScriptAssemblies/a.dll
echo idx > Library/Search/i.index; echo pipe > Library/Pipeline/p; echo sc > Library/ShaderCache/s.bin
# A Multiplayer Play Mode virtual player: a nested project with its own Library,
# whose Assets links to this checkout by absolute path (a junction on Windows,
# which robocopy skips; a symlink elsewhere, which cp keeps).
mkdir -p Library/VP/mppm0a1b2c3d/Library/Bee Library/VP/mppm0a1b2c3d/Packages Library/VP/mppm0a1b2c3d/Temp
echo '{}' > Library/VP/MPPMVersion.json; echo dag > Library/VP/mppm0a1b2c3d/Library/Bee/x.dag
[ "$WIN" = 1 ] || ln -s "$PROJ/Assets" Library/VP/mppm0a1b2c3d/Assets
# The smallest EditorUserBuildSettings.asset uwt reads the build target from:
# format 22, data at 64, a Unity 6 version string; then the active target
# (13, Android), a platform GUID, the selected target, both groups and names.
{ printf '\0\0\0\0\0\0\0\0\0\0\0\026'; head -c 20 /dev/zero; printf '\0\0\0\0\0\0\0\100\0\0\0\0\0\0\0\0'
  printf '6000.7.0b1\0\0\0\0\0\0'; printf '\0\0\0\0\0\0\0\0\015\0\0\0'; head -c 16 /dev/zero
  printf '\015\0\0\0\007\0\0\0\007\0\0\0\007\0\0\0Android\0\007\0\0\0Android\0\0\0\0\0'; } > Library/EditorUserBuildSettings.asset
echo '{"process_id":999999}' > Library/EditorInstance.json; : > Library/ArtifactDB-lock; echo 123 > Library/burst.pid
: > Temp/UnityLockfile; echo x > Foo.csproj
git add -A && git commit -qm init && git branch keep HEAD || { echo "fixture: initial commit failed"; exit 2; }
echo untracked > scratch.txt      # untracked, not ignored: must not survive `new`
# What a running editor's pipeline server leaves at the project root.
echo 4242 > .unity-pipeline-port; echo token > .unity-pipeline-eval-token

# Can this ROOT clone? Decide once, from the tool's own probe.
CLONES=0
if uwt doctor "$PROJ" >/dev/null 2>&1; then CLONES=1; fi
echo "fixture: $PROJ   block-cloning: $([ $CLONES = 1 ] && echo yes || echo no)"
if [ $CLONES = 0 ]; then
  uwt doctor "$PROJ" 2>&1 | grep -E 'block cloning|same volume|different volumes' | sed 's/^ */  doctor: /'
  echo "  clone groups will assert refusals or SKIP. To run them, pass a ROOT on a volume"
  echo "  that clones (ReFS Dev Drive, APFS, btrfs, XFS reflink=1): bash tests/run-tests.sh E:/uwt-tests"
fi

# ------------------------------------------------------------------ 1. doctor
group "1. doctor"
out="$(uwt doctor "$PROJ" 2>&1)"; rc=$?
check "doctor exits 0 (clones) or 2 (cannot clone), never anything else" bash -c "[ $rc = 0 ] || [ $rc = 2 ]"
check "doctor names the Unity version" grep -q '6000.7.0b1' <<<"$out"
check "doctor reports the golden as absent" grep -q 'none yet' <<<"$out"
check "doctor from a subdirectory finds the project" bash -c "cd '$PROJ/Assets' && bash '$UWT' doctor >/dev/null 2>&1; [ \$? = $rc ]"

# ------------------------------------------------------------------ 2. seed
group "2. seed"
GD="$PROJ/.git/uwt/golden"
out="$(uwt seed "$PROJ" 2>&1)"; rc=$?
if [ $CLONES = 1 ]; then
  check "seed exits 0"                                   [ $rc = 0 ]
  check "seed names the build target worktrees open on"  grep -q 'build target: Android' <<<"$out"
  check "golden.txt, golden.index and golden/Library exist" exists "$GD.txt" "$GD.index" "$GD/Library"
  check "golden records the Unity version"               grep -q '^unity_version=6000.7.0b1' "$GD.txt"
  check "golden records HEAD"                            grep -q "^commit=$(git rev-parse HEAD)" "$GD.txt"
  check "golden records its longest relative path"       grep -qE '^longest_path=[1-9][0-9]*$' "$GD.txt"
  check "tracked tree is in the golden"                  exists "$GD/Assets/Scenes/A.unity" "$GD/README.md"
  check "Temp, obj, .git are not"                        absent "$GD/Temp" "$GD/obj" "$GD/.git"
  check "generated .csproj is not"                       [ ! -e "$GD/Foo.csproj" ]
  check "the pipeline server's port and eval token are not" \
        absent "$GD/.unity-pipeline-port" "$GD/.unity-pipeline-eval-token"
  check "cloned: ArtifactDB, SourceAssetDB, DataStore, PackageCache, ShaderCache" \
        nonempty "$GD/Library/ArtifactDB" "$GD/Library/SourceAssetDB" "$GD/Library/DataStore/uds.db" \
                 "$GD/Library/PackageCache/com.x@abc/package.json" "$GD/Library/ShaderCache/s.bin"
  check "cloned: PackageManager, whose install.db keeps PackageCache shared" \
        nonempty "$GD/Library/PackageManager/install.db" "$GD/Library/PackageManager/Cache/sig"
  check "denied: Bee, BurstCache, ScriptAssemblies, Search" \
        absent "$GD/Library/Bee" "$GD/Library/BurstCache" "$GD/Library/ScriptAssemblies" "$GD/Library/Search"
  check "denied: VP, the virtual players' nested projects" absent "$GD/Library/VP"
  check "never-files stripped: EditorInstance.json, *-lock, *.pid, Pipeline/" \
        absent "$GD/Library/EditorInstance.json" "$GD/Library/ArtifactDB-lock" "$GD/Library/burst.pid" "$GD/Library/Pipeline"
  check "source Library untouched (never-files still there)" exists "$PROJ/Library/EditorInstance.json" "$PROJ/Library/ArtifactDB-lock"
  check "seed again without --force is a no-op exit 0"   bash -c "bash '$UWT' seed '$PROJ' | grep -q 'already exists'"
  check "seed --force republishes"                       bash -c "touch -d '2000-01-01' '$GD.txt'; bash '$UWT' seed '$PROJ' --force >/dev/null && [ \"\$(find '$GD.txt' -newermt '2001-01-01')\" ]"
  check "seed refuses an empty ArtifactDB"               bash -c "cp -r '$PROJ' '$ROOT/proj-empty' && : > '$ROOT/proj-empty/Library/ArtifactDB'; bash '$UWT' seed '$ROOT/proj-empty' --force; [ \$? = 2 ]"
  rm -rf "$ROOT/proj-empty"
  if [ $WIN = 0 ]; then
    # The tree clone walks top-level entries; one that is a dangling symlink
    # still has to be cloned. Re-seeded without it so later groups see the
    # fixture they expect.
    ln -s nowhere "$PROJ/dangling"
    check "a dangling top-level symlink is in the snapshot" bash -c "bash '$UWT' seed '$PROJ' --force >/dev/null 2>&1 && [ -L '$GD/dangling' ]"
    rm -f "$PROJ/dangling"
    uwt seed "$PROJ" --force >/dev/null 2>&1 || { echo "fixture: re-seed failed"; exit 2; }
  fi
  # A worktree of this repo inside the project, where Claude Code puts its own
  # (.claude/worktrees/<name>), with a Library; an untracked file beside it;
  # and a nested repository that is not a worktree of this one (an embedded
  # package checkout). Re-seeded without them so later groups see the fixture
  # they expect.
  NW="$PROJ/.claude/worktrees/nested-probe"
  git -C "$PROJ" worktree add -q -b nested-probe "$NW" HEAD || { echo "fixture: nested worktree failed"; exit 2; }
  mkdir -p "$NW/Library" "$PROJ/Packages/com.embedded" && echo lib > "$NW/Library/ArtifactDB" && echo note > "$PROJ/.claude/notes.txt" \
    && git -C "$PROJ/Packages/com.embedded" init -q -b main && echo '{}' > "$PROJ/Packages/com.embedded/package.json" \
    || { echo "fixture: nested fixtures failed"; exit 2; }
  out="$(uwt seed "$PROJ" --force 2>&1)"; rc=$?
  check "seed with a worktree nested in the project exits 0"       [ $rc = 0 ]
  check "a worktree nested in the project is not in the snapshot" absent "$GD/.claude/worktrees/nested-probe"
  check "seed names the nested worktree it left out"              grep -q 'nested-probe' <<<"$out"
  check "files beside the nested worktree are in the snapshot"    exists "$GD/.claude/notes.txt"
  check "a nested repository that is not a worktree still is"     exists "$GD/Packages/com.embedded/package.json"
  out="$(cd "$PROJ" && bash "$UWT" new nested-probe-new --path "$ROOT/wt-nested" 2>&1)"; rc=$?
  check "new from that golden exits 0"                             [ $rc = 0 ]
  check "new carries no copy of the nested worktree"               absent "$ROOT/wt-nested/.claude/worktrees/nested-probe"
  git -C "$PROJ" worktree remove --force "$ROOT/wt-nested" >/dev/null 2>&1
  git -C "$PROJ" worktree remove --force "$NW" >/dev/null 2>&1
  git -C "$PROJ" branch -D nested-probe nested-probe-new >/dev/null 2>&1
  rm -rf "$ROOT/wt-nested" "$PROJ/.claude" "$PROJ/Packages/com.embedded"
  uwt seed "$PROJ" --force >/dev/null 2>&1 || { echo "fixture: re-seed failed"; exit 2; }
else
  check "seed refuses on a non-cloning volume with exit 2" [ $rc = 2 ]
  check "seed says why"                                    grep -qi 'cannot block-clone' <<<"$out"
  check "seed published nothing"                           [ ! -e "$GD.txt" ]
fi

# ------------------------------------------------------------------ 2b. another volume
group "2b. cache root on another volume"
# The checkout seed runs in, the golden and the worktrees share one volume.
# UWT_CACHE_ROOT elsewhere is refused from here and works from a checkout there.
vol() { df -P "$1" 2>/dev/null | awk 'NR==2{print $1}'; }
XV=""
# Git Bash's own mounts (/var/tmp, /dev/shm) report "C:/Program Files/Git" to
# df, which reads as another volume, so Windows gets drive roots instead.
xv_dirs=("${TMPDIR:-/tmp}" /tmp "$HOME" "${RUNNER_TEMP:-}")
if [ "$WIN" = 1 ]; then xv_dirs+=(/c/UnitySrc /d/UnitySrc /e/UnitySrc); else xv_dirs+=(/var/tmp /dev/shm); fi
for c in "${xv_dirs[@]}"; do
  [ -n "$c" ] && [ -d "$c" ] && [ -w "$c" ] || continue
  [ "$(vol "$c")" != "$(vol "$ROOT")" ] || continue
  XV="$(mktemp -d "$c/uwt-xvol-XXXXXX" 2>/dev/null)" && break
done
rm -rf "$ROOT"/xv-*
if [ -z "$XV" ]; then
  skip "no writable directory on a volume other than $ROOT's"
else
  echo "  other volume: $XV"
  out="$(UWT_CACHE_ROOT="$XV/cache" uwt doctor "$PROJ" 2>&1)"; rc=$?
  check "doctor fails with the cache root on another volume" [ $rc = 2 ]
  check "and says to seed from a checkout on that volume"   grep -q 'seed from a checkout on the cache root' <<<"$out"
  out="$(UWT_CACHE_ROOT="$XV/cache" uwt seed "$PROJ" 2>&1)"; rc=$?
  check "seed refuses it with exit 2"                       [ $rc = 2 ]
  check "with the same advice"                              grep -q 'seed from a checkout on the cache root' <<<"$out"
  check "and publishes no golden there"                     absent "$XV/cache/golden.txt" "$XV/cache/golden"
  if [ $CLONES = 1 ]; then
    out="$(cd "$PROJ" && uwt new xv/a --path "$XV/wt" --json 2>/dev/null)"; rc=$?
    check "new refuses a --path on another volume than the golden" [ $rc = 2 ]
    check "with reason different_volume"                    json_is 'd.get("reason") == "different_volume"' <<<"$out"
    check "before creating the worktree or the branch" \
          bash -c "[ ! -e '$XV/wt' ] && ! git -C '$PROJ' rev-parse --verify --quiet refs/heads/xv/a >/dev/null"
    # The supported route: the repo on another volume, a checkout with an
    # imported Library on the cloning one, UWT_CACHE_ROOT beside it.
    if git clone -q "$PROJ" "$XV/main" && git -C "$XV/main" worktree add -q -b xv-seed "$ROOT/xv-seed" \
       && cp -R "$PROJ/Library" "$ROOT/xv-seed/Library"; then
      UWT_CACHE_ROOT="$ROOT/xv-cache" uwt seed "$ROOT/xv-seed" >/dev/null 2>&1; rc=$?
      check "seed from a checkout on the cache root's volume exits 0" [ $rc = 0 ]
      check "and publishes the golden under UWT_CACHE_ROOT"  exists "$ROOT/xv-cache/golden.txt" "$ROOT/xv-cache/golden/Library"
      ( cd "$ROOT/xv-seed" && UWT_CACHE_ROOT="$ROOT/xv-cache" bash "$UWT" new xv-b --path "$ROOT/xv-wt" >/dev/null 2>&1 ); rc=$?
      check "new from it exits 0"                            [ $rc = 0 ]
      check "the worktree is registered with the repo on the other volume" \
            bash -c "git -C '$XV/main' worktree list --porcelain | grep -q 'xv-wt'"
      check "and its Library is hydrated"                    nonempty "$ROOT/xv-wt/Library/ArtifactDB" "$ROOT/xv-wt/Library/.uwt-hydration.txt"
    else
      fail "fixture: repo on $XV with a worktree on $ROOT"
    fi
  else
    skip "new across volumes, and seeding from a checkout on the cache root's volume: this root cannot clone"
  fi
  rm -rf "$XV" "$ROOT"/xv-*
fi

# ------------------------------------------------------------------ 3. interlock
group "3. editor interlock"
if [ "$WIN" = 1 ]; then
  skip "busy-file probe (a Git Bash fd is opened with FILE_SHARE_DELETE, so only a real Unity can exercise the rename probe)"
else
  # An open fd (Linux: /proc/*/fd; macOS: lsof).
  ( sleep 8 9<>"$PROJ/Library/ArtifactDB" ) & holder=$!
  sleep 1
  uwt seed "$PROJ" --force >/dev/null 2>&1; rc=$?
  check "seed refuses (exit 3) while ArtifactDB is held open by another process" [ $rc = 3 ]
  kill $holder 2>/dev/null; wait $holder 2>/dev/null
  # A memory mapping with the fd closed, which is how LMDB holds a database.
  # python3 is only used by the test to create the mapping.
  if [ "$(uname -s)" = Linux ] && command -v python3 >/dev/null 2>&1; then
    python3 -c 'import mmap,os,sys,time
fd=os.open(sys.argv[1],os.O_RDWR); m=mmap.mmap(fd,4096); os.close(fd); time.sleep(8)' "$PROJ/Library/SourceAssetDB" & holder=$!
    sleep 1
    uwt seed "$PROJ" --force >/dev/null 2>&1; rc=$?
    check "seed refuses (exit 3) while SourceAssetDB is memory-mapped with its fd closed" [ $rc = 3 ]
    kill $holder 2>/dev/null; wait $holder 2>/dev/null
  fi
fi
check "doctor names the open-file mechanism" bash -c "bash '$UWT' doctor '$PROJ' 2>&1 | grep -q 'open-file check:'"
check "a dead pid in EditorInstance.json does not block" bash -c "bash '$UWT' seed '$PROJ' --force >/dev/null 2>&1; [ \$? != 3 ]"
if [ "$(uname -s)" = Darwin ]; then
  # Everything on PATH but lsof and fuser, where the check used to pass
  # silently. Linked last entry first, so an earlier one wins a name.
  NOLSOF="$ROOT/nolsof-bin"; rm -rf "$NOLSOF"; mkdir -p "$NOLSOF"
  IFS=: read -ra path_dirs <<<"$PATH"
  for ((i = ${#path_dirs[@]} - 1; i >= 0; i--)); do
    [ -d "${path_dirs[i]}" ] && ln -sf "${path_dirs[i]}"/* "$NOLSOF"/ 2>/dev/null
  done
  rm -f "$NOLSOF/lsof" "$NOLSOF/fuser"
  out="$(PATH="$NOLSOF" bash "$UWT" seed "$PROJ" --force 2>&1)"; rc=$?
  check "without lsof, seed refuses (exit 3) rather than skip the check" [ $rc = 3 ]
  check "and says it cannot tell"             grep -q 'lsof not found' <<<"$out"
  check "and doctor says the check cannot run" bash -c "PATH='$NOLSOF' bash '$UWT' doctor '$PROJ' 2>&1 | grep -q 'open-file check: NONE'"
  rm -rf "$NOLSOF"
else
  skip "seed without lsof: lsof is the check on macOS only (Linux scans /proc, Windows renames)"
fi

# ------------------------------------------------------------------ 4. new
group "4. new"
if [ $CLONES = 1 ]; then
  cd "$PROJ"
  out="$(uwt new feature/x 2>&1)"; rc=$?
  WT="$ROOT/proj-feature-x"
  check "new exits 0"                                   [ $rc = 0 ]
  check "default path is <repo>-<branch> beside the repo" [ -d "$WT" ]
  check "worktree is registered"                        bash -c "git -C '$PROJ' worktree list | grep -q 'feature/x'"
  check "HEAD is the new branch"                        [ "$(git -C "$WT" branch --show-current)" = feature/x ]
  check "tracked tree is clean"                         [ -z "$(git -C "$WT" status --porcelain --untracked-files=no)" ]
  check "inherited untracked file was cleaned"          [ ! -e "$WT/scratch.txt" ]
  check "Library hydrated with a stamp"                 nonempty "$WT/Library/ArtifactDB" "$WT/Library/.uwt-hydration.txt"
  check "Library has no denied or never entries"        absent "$WT/Library/Bee" "$WT/Library/EditorInstance.json"
  check "Library carries the package install record"    nonempty "$WT/Library/PackageManager/install.db" "$WT/Library/PackageManager/Cache/sig"
  check "Library is writable"                           bash -c "echo x >> '$WT/Library/ArtifactDB'"
  check "new refuses an existing path"                  bash -c "bash '$UWT' new feature/y --path '$WT' >/dev/null 2>&1; [ \$? = 2 ]"
  check "existing branch is checked out, not recreated" bash -c "bash '$UWT' new keep --path '$ROOT/wt-keep' >/dev/null 2>&1 && [ \"\$(git -C '$ROOT/wt-keep' branch --show-current)\" = keep ]"
  check "--inherit-untracked keeps the snapshot's untracked files" \
        bash -c "bash '$UWT' new feature/u --path '$ROOT/wt-u' --inherit-untracked >/dev/null 2>&1 && [ -f '$ROOT/wt-u/scratch.txt' ]"
  check "new outside any project exits 2" \
        bash -c "cd '$ROOT' && bash '$UWT' new feature/r --path ./wt-rel >/dev/null 2>&1; [ \$? = 2 ] && [ ! -e '$ROOT/wt-rel' ]"
  check "relative --path resolves against the caller's directory, not the repo root" \
        bash -c "cd '$PROJ/Assets' && bash '$UWT' new feature/r2 --path ../../wt-rel2 >/dev/null 2>&1 && [ -d '$ROOT/wt-rel2/Assets' ]"
  check "--base picks the start commit" \
        bash -c "cd '$PROJ' && bash '$UWT' new feature/b --path '$ROOT/wt-b' --base keep >/dev/null 2>&1 && [ \"\$(git -C '$ROOT/wt-b' rev-parse HEAD)\" = \"\$(git -C '$PROJ' rev-parse keep)\" ]"
  cp "$UWT" "$PROJ/uwt-copy.sh"
  check "new warns when the uwt it runs is not committed to this repo" \
        bash -c "cd '$PROJ' && bash uwt-copy.sh new feature/nc --path '$ROOT/wt-nc' 2>&1 | grep -q 'skill is not committed'"
  check "no such warning when it is committed"           bash -c "! grep -q 'not committed' <<<\"\$(bash '$UWT' new feature/c2 --path '$ROOT/wt-c2' 2>&1)\""
  rm -f "$PROJ/uwt-copy.sh"
  # Concurrent new: the golden is only read and every step writes inside its own
  # worktree, so parallel calls must all succeed.
  for i in 1 2 3 4; do (cd "$PROJ" && bash "$UWT" new "feature/par$i" --path "$ROOT/wt-par$i" >"$ROOT/par$i.log" 2>&1; echo $? >"$ROOT/par$i.rc") & done; wait
  check "four concurrent news all exit 0"               bash -c "[ \"\$(cat '$ROOT'/par[1-4].rc | tr -d '\n')\" = 0000 ]"
  check "and all four are clean, hydrated worktrees"    bash -c "for i in 1 2 3 4; do [ -s '$ROOT/wt-par'\$i/Library/ArtifactDB ] && [ -z \"\$(git -C '$ROOT/wt-par'\$i status --porcelain)\" ] || exit 1; done"
  # A failure here can depend on timing and may not reproduce: show each failed
  # run's own output now, since CI keeps only this log.
  for i in 1 2 3 4; do
    if [ "$(cat "$ROOT/par$i.rc" 2>/dev/null)" != 0 ]; then
      echo "    par$i exited $(cat "$ROOT/par$i.rc" 2>/dev/null || echo '?'), last lines of its output:"
      tail -n 20 "$ROOT/par$i.log" 2>/dev/null | sed 's/^/      /'
    elif [ ! -s "$ROOT/wt-par$i/Library/ArtifactDB" ]; then
      echo "    par$i exited 0 but its Library has no ArtifactDB"
    elif [ -n "$(git -C "$ROOT/wt-par$i" status --porcelain 2>/dev/null)" ]; then
      echo "    par$i exited 0 but left these differences:"
      git -C "$ROOT/wt-par$i" status --porcelain | head -n 10 | sed 's/^/      /'
    fi
  done
  if [ $WIN = 1 ] && [ "$(MSYS_NO_PATHCONV=1 reg query 'HKLM\SYSTEM\CurrentControlSet\Control\FileSystem' /v LongPathsEnabled 2>/dev/null | grep -oE '0x[0-9]+$')" != 0x1 ]; then
    # Just long enough that root + deepest golden file passes 259 characters.
    lp="$(sed -n 's/^longest_path=//p' "$GD.txt")"; wr="$(cygpath -w "$ROOT")"
    deep="$ROOT/$(printf 'd%.0s' $(seq 1 $(( 260 - ${#wr} - 2 - lp + 1 ))))"
    check "new warns when the root would push the deepest file past MAX_PATH" \
          bash -c "cd '$PROJ' && bash '$UWT' new feature/deep --path '$deep' 2>&1 | grep -q 'LongPathsEnabled is off'"
    check "but not for a short root"                    bash -c "! grep -q 'LongPathsEnabled is off' <<<\"\$(bash '$UWT' new feature/short --path '$ROOT/wt-s' 2>&1)\""
    git -C "$PROJ" worktree remove --force "$deep" >/dev/null 2>&1; rm -rf "$deep"
  else
    skip "MAX_PATH warning (Windows with LongPathsEnabled=0 only)"
  fi
  # Cross-branch: the snapshot is at main; the target branch differs.
  git -C "$PROJ" checkout -q -b other && echo changed > README.md && echo new > Assets/N.txt && git rm -q Packages/manifest.json && git add -A && git commit -qm other && git checkout -q main \
    || fail "cross-branch fixture setup"
  check "cross-branch: reset reconciles to the target branch exactly" \
        bash -c "cd '$PROJ' && bash '$UWT' new other --path '$ROOT/wt-other' >/dev/null 2>&1 && [ \"\$(cat '$ROOT/wt-other/README.md')\" = changed ] && [ -f '$ROOT/wt-other/Assets/N.txt' ] && [ ! -e '$ROOT/wt-other/Packages/manifest.json' ] && [ -z \"\$(git -C '$ROOT/wt-other' status --porcelain)\" ]"
  # Local edits hidden behind index bits: git status cannot see them, so only
  # clearing the bits stops them reaching a worktree.
  git -C "$PROJ" update-index --skip-worktree README.md && echo local > "$PROJ/README.md"
  git -C "$PROJ" update-index --assume-unchanged Assets/Scenes/A.unity && echo local > "$PROJ/Assets/Scenes/A.unity"
  out="$(uwt seed "$PROJ" --force 2>&1)"
  check "seed warns about assume-unchanged/skip-worktree files" grep -q '2 file(s) marked assume-unchanged or skip-worktree' <<<"$out"
  uwt new feature/sw --path "$ROOT/wt-sw" >/dev/null 2>&1; rc=$?
  check "new with flagged files in the snapshot exits 0"   [ $rc = 0 ]
  check "skip-worktree file has the committed content"     [ "$(cat "$ROOT/wt-sw/README.md" 2>/dev/null)" = tracked ]
  check "assume-unchanged file has the committed content"  [ "$(cat "$ROOT/wt-sw/Assets/Scenes/A.unity" 2>/dev/null)" = scene ]
  check "no bits carried into the worktree"                bash -c "[ -z \"\$(git -C '$ROOT/wt-sw' ls-files -v | grep '^[a-zS] ')\" ]"
  git -C "$PROJ" update-index --no-skip-worktree README.md && git -C "$PROJ" update-index --no-assume-unchanged Assets/Scenes/A.unity
  git -C "$PROJ" checkout -q -- README.md Assets/Scenes/A.unity && uwt seed "$PROJ" --force >/dev/null 2>&1
  # .uwt-keep: a branch that commits one keeps those untracked paths from the
  # snapshot (nested, ignored, beside a sibling that is cleaned); bad lines are
  # warned about and skipped; a line spelled with other case matches where the
  # volume folds it, and is reported; a branch without one, or a .uwt-keep that
  # is itself untracked in the snapshot, keeps nothing.
  git -C "$PROJ" branch uwtkeep/off main && git -C "$PROJ" checkout -q -b uwtkeep/on main \
    && printf '# kept build output\nuwtkeep-out/a\r\n  ./uwtkeep-ign/  \n../uwtkeep-escape\n/uwtkeep-abs\nuwtkeep-*\nuwtkeep-missing\nuwtkeep-gcase\n' > "$PROJ/.uwt-keep" \
    && git -C "$PROJ" add .uwt-keep && git -C "$PROJ" commit -qm keep && git -C "$PROJ" checkout -q main \
    && mkdir -p "$PROJ/uwtkeep-out/a" "$PROJ/uwtkeep-ign" "$PROJ/UwtKeep-GCase" && echo b > "$PROJ/uwtkeep-out/a/b.bin" && echo c > "$PROJ/uwtkeep-out/c.txt" \
    && echo g > "$PROJ/UwtKeep-GCase/g" \
    && echo x > "$PROJ/uwtkeep-ign/x" && echo /uwtkeep-ign/ >> "$PROJ/.git/info/exclude" && echo s > "$PROJ/uwtkeep-scratch.txt" \
    && printf 'uwtkeep-scratch.txt\nuwtkeep-out\n' > "$PROJ/.uwt-keep" && uwt seed "$PROJ" --force >/dev/null 2>&1 \
    || { echo "fixture: .uwt-keep setup failed"; exit 2; }
  WK="$ROOT/wt-uwtkeep-on"
  out="$(uwt new uwtkeep/on --path "$WK" --json 2>"$ROOT/uwtkeep-on.err")"; rc=$?
  check ".uwt-keep: new exits 0"                         [ $rc = 0 ]
  check ".uwt-keep: a listed path survives with what is below it" exists "$WK/uwtkeep-out/a/b.bin"
  check ".uwt-keep: a listed ignored directory survives"  exists "$WK/uwtkeep-ign/x"
  check ".uwt-keep: an unlisted file beside a listed path is cleaned" absent "$WK/uwtkeep-out/c.txt"
  check ".uwt-keep: unlisted untracked files are cleaned" absent "$WK/uwtkeep-scratch.txt" "$WK/scratch.txt"
  check ".uwt-keep: '..', absolute and glob lines are warned about" \
        bash -c "grep -q \"ignoring '../uwtkeep-escape'\" '$ROOT/uwtkeep-on.err' && grep -q \"ignoring '/uwtkeep-abs'\" '$ROOT/uwtkeep-on.err' && grep -q \"ignoring 'uwtkeep-\\*': globs\" '$ROOT/uwtkeep-on.err'"
  check ".uwt-keep: new names what it kept and that it may be stale" \
        bash -c "grep -q 'kept from the snapshot (.uwt-keep): uwtkeep-out/a uwtkeep-ign' '$ROOT/uwtkeep-on.err' && grep -q 'may not be uwtkeep/on' '$ROOT/uwtkeep-on.err'"
  : > "$ROOT/uwtGCaseProbe"; [ -e "$ROOT/UWTGCASEPROBE" ] && gfolds=1 || gfolds=0; rm -f "$ROOT/uwtGCaseProbe"
  if [ $gfolds = 1 ]; then
    check ".uwt-keep: matches without case on a volume that folds it" exists "$WK/UwtKeep-GCase/g"
    check ".uwt-keep: --json lists exactly the kept paths, that one included" json_is "d['value']['kept']==['uwtkeep-out/a','uwtkeep-ign','uwtkeep-gcase']" <<<"$out"
  else
    check ".uwt-keep: matches case exactly on a case-sensitive volume" absent "$WK/UwtKeep-GCase"
    check ".uwt-keep: --json lists exactly the kept paths"  json_is "d['value']['kept']==['uwtkeep-out/a','uwtkeep-ign']" <<<"$out"
  fi
  WK0="$ROOT/wt-uwtkeep-off"
  out="$(uwt new uwtkeep/off --path "$WK0" --json 2>/dev/null)"; rc=$?
  check ".uwt-keep: without one committed, everything untracked is cleaned, an untracked .uwt-keep included" \
        bash -c "[ $rc = 0 ] && [ ! -e '$WK0/uwtkeep-out' ] && [ ! -e '$WK0/uwtkeep-ign' ] && [ ! -e '$WK0/UwtKeep-GCase' ] && [ ! -e '$WK0/uwtkeep-scratch.txt' ] && [ ! -e '$WK0/.uwt-keep' ]"
  check ".uwt-keep: and --json reports nothing kept"     json_is "d['value']['kept']==[]" <<<"$out"
  git -C "$PROJ" worktree remove --force "$WK" >/dev/null 2>&1; git -C "$PROJ" worktree remove --force "$WK0" >/dev/null 2>&1
  rm -rf "$PROJ/uwtkeep-out" "$PROJ/uwtkeep-ign" "$PROJ/UwtKeep-GCase" "$PROJ/uwtkeep-scratch.txt" "$PROJ/.uwt-keep" "$ROOT/uwtkeep-on.err"
  uwt seed "$PROJ" --force >/dev/null 2>&1 || { echo "fixture: re-seed after .uwt-keep failed"; exit 2; }
else
  cd "$PROJ"
  out="$(uwt new feature/x 2>&1)"; rc=$?
  check "new refuses with exit 2 when there is no golden"   [ $rc = 2 ]
  check "nothing was registered"                            bash -c "! git -C '$PROJ' worktree list | grep -q feature/x"
  check "no branch was created"                             bash -c "! git -C '$PROJ' rev-parse --verify --quiet refs/heads/feature/x"
fi

# ------------------------------------------------------------------ 5. hydrate
group "5. hydrate"
git -C "$PROJ" worktree add -q "$ROOT/plain" -b plain
if [ $CLONES = 1 ]; then
  check "hydrate fills a plain git worktree"          bash -c "bash '$UWT' hydrate '$ROOT/plain' >/dev/null 2>&1 && [ -s '$ROOT/plain/Library/ArtifactDB' ]"
  out="$(uwt hydrate "$ROOT/plain" --force --json 2>/dev/null)"; rc=$?
  check "hydrate --json is one ok record"              bash -c "[ $rc = 0 ] && [ \$(wc -l <<<'$out') = 1 ]"
  check "that says hydrated, from uwt, and the build target" \
        json_is "d['status']=='ok' and d['command']=='hydrate' and d['value']['action']=='hydrated' and d['value']['library']=='uwt' and d['value']['build_target']=='Android'" <<<"$out"
  # Idempotent: a setup script runs it every time.
  echo keep > "$ROOT/plain/Library/KEEP"
  out="$(uwt hydrate "$ROOT/plain" --json 2>/dev/null)"; rc=$?
  check "hydrate on a worktree that has a Library exits 0" [ $rc = 0 ]
  check "and reports it kept"                         json_is "d['value']['action']=='kept' and d['value']['library']=='uwt'" <<<"$out"
  check "and left it alone"                           exists "$ROOT/plain/Library/KEEP"
  rm "$ROOT/plain/Library/.uwt-hydration.txt"
  check "a Library uwt did not make is kept as 'other'" json_is "d['value']['action']=='kept' and d['value']['library']=='other'" <<<"$(uwt hydrate "$ROOT/plain" --json 2>/dev/null)"
  check "hydrate --force replaces"                    bash -c "echo junk > '$ROOT/plain/Library/JUNK'; bash '$UWT' hydrate '$ROOT/plain' --force >/dev/null 2>&1 && [ ! -e '$ROOT/plain/Library/JUNK' ]"
  # A golden seeded before an entry joined the deny list still holds it; hydrate
  # leaves it out all the same.
  mkdir -p "$GD/Library/VP/mppm0a1b2c3d/Library/Bee" && echo dag > "$GD/Library/VP/mppm0a1b2c3d/Library/Bee/x.dag"
  check "hydrate leaves out a denied entry an older golden holds" \
        bash -c "bash '$UWT' hydrate '$ROOT/plain' --force >/dev/null 2>&1 && [ -s '$ROOT/plain/Library/ArtifactDB' ] && [ ! -e '$ROOT/plain/Library/VP' ]"
  rm -rf "$GD/Library/VP"
  # A --force that cannot finish must leave the Library it was replacing. The
  # failures are forced from PATH: a probe that finds no clone, then a clone
  # that fails after the probe passed. On Windows also a clone that copies the
  # bytes and reports success, which robocopy does when ReFS refuses to clone.
  echo mine > "$ROOT/plain/Library/MINE"; cp "$ROOT/plain/Library/ArtifactDB" "$ROOT/plain-adb"
  SH="$ROOT/shim"; rm -rf "$SH"; mkdir -p "$SH/probe" "$SH/clone" "$SH/copy"
  hows="probe clone"
  if [ $WIN = 1 ]; then
    printf '#!/usr/bin/env bash\nexit 0\n' > "$SH/probe/fsutil"
    printf '#!/usr/bin/env bash\ncase "$*" in *.uwt-probe*) exec "%s" "$@" ;; esac\nexit 16\n' "$(command -v robocopy)" > "$SH/clone/robocopy"
    printf '#!/usr/bin/env bash\ncase "$*" in *.uwt-probe*) exec "%s" "$@" ;; esac\nexec "%s" "$@" /NOCLONE\n' "$(command -v robocopy)" "$(command -v robocopy)" > "$SH/copy/robocopy"
    hows="probe clone copy"
  else
    printf '#!/usr/bin/env bash\nexit 1\n' > "$SH/probe/cp"
    printf '#!/usr/bin/env bash\ncase "$*" in *.uwt-probe*) exec "%s" "$@" ;; esac\nexit 1\n' "$(command -v cp)" > "$SH/clone/cp"
  fi
  chmod +x "$SH"/*/*
  for how in $hows; do
    PATH="$SH/$how:$PATH" uwt hydrate "$ROOT/plain" --force >/dev/null 2>&1; rc=$?
    check "hydrate --force with a failing $how exits 2"   [ $rc = 2 ]
    check "and leaves the existing Library byte-identical" bash -c "cmp -s '$ROOT/plain/Library/ArtifactDB' '$ROOT/plain-adb' && [ -f '$ROOT/plain/Library/MINE' ]"
    check "and leaves no staging directory"              absent "$ROOT/plain/Library.uwt-new" "$ROOT/plain/Library.uwt-old"
  done
  if [ $WIN = 1 ]; then
    out="$(PATH="$SH/copy:$PATH" uwt hydrate "$ROOT/plain" --force --json 2>"$ROOT/copy.err")"
    check "a clone that copied is reason clone_copied"   json_is "d['status']=='error' and d['exit']==2 and d['reason']=='clone_copied'" <<<"$out"
    check "and names the copied files"                   grep -q 'ArtifactDB' "$ROOT/copy.err"
    out="$(cd "$PROJ" && PATH="$SH/copy:$PATH" bash "$UWT" new copied/x --path "$ROOT/wt-copied" --json 2>/dev/null)"; rc=$?
    check "new whose Library clone copied exits 2 with reason clone_copied" \
          bash -c "[ $rc = 2 ] && grep -q '\"reason\":\"clone_copied\"' <<<'$out'"
    check "and rolls back the worktree and its branch" \
          bash -c "[ ! -e '$ROOT/wt-copied' ] && ! git -C '$PROJ' rev-parse --verify --quiet refs/heads/copied/x >/dev/null"
    rm -f "$ROOT/copy.err"
  else
    skip "a clone that copies and reports success (Windows only: the check reads robocopy's log)"
  fi
  # An editor that opens the project while the replacement is being cloned is
  # caught before the swap. Forced the same way: the real cp, then an fd held
  # open on the existing ArtifactDB. Not on Windows, for the reason group 3 gives.
  if [ $WIN = 0 ]; then
    mkdir -p "$SH/editor"
    printf '#!/usr/bin/env bash\ncase "$*" in *.uwt-probe*) exec "%s" "$@" ;; esac\n"%s" "$@" || exit 1\n[ -e "%s" ] && exit 0\nexec 9<>"%s"\nsleep 8 >/dev/null 2>&1 & echo $! > "%s"\n' \
      "$(command -v cp)" "$(command -v cp)" "$SH/editor/pid" "$ROOT/plain/Library/ArtifactDB" "$SH/editor/pid" > "$SH/editor/cp"
    chmod +x "$SH/editor/cp"
    PATH="$SH/editor:$PATH" uwt hydrate "$ROOT/plain" --force >/dev/null 2>&1; rc=$?
    holder="$(cat "$SH/editor/pid" 2>/dev/null)"
    if [ -n "$holder" ]; then kill "$holder" 2>/dev/null; while kill -0 "$holder" 2>/dev/null; do sleep 0.1; done; fi
    check "hydrate --force refuses (exit 3) when an editor opens the project during the clone" [ $rc = 3 ]
    check "and leaves the existing Library byte-identical" bash -c "cmp -s '$ROOT/plain/Library/ArtifactDB' '$ROOT/plain-adb' && [ -f '$ROOT/plain/Library/MINE' ]"
    check "and leaves no staging directory"              absent "$ROOT/plain/Library.uwt-new" "$ROOT/plain/Library.uwt-old"
  fi
  out="$(PATH="$SH/probe:$PATH" uwt hydrate "$ROOT/plain" --force --json 2>/dev/null)"
  check "a volume that cannot clone is reason unsupported_volume" json_is "d['status']=='error' and d['exit']==2 and d['reason']=='unsupported_volume'" <<<"$out"
  mv "$ROOT/plain/Library" "$ROOT/plain/Library.uwt-old" && mkdir "$ROOT/plain/Library.uwt-new"
  check "a Library an interrupted swap moved aside is restored" \
        bash -c "bash '$UWT' hydrate '$ROOT/plain' >/dev/null 2>&1; [ \$? = 0 ] && [ -f '$ROOT/plain/Library/MINE' ] && [ ! -e '$ROOT/plain/Library.uwt-new' ] && [ ! -e '$ROOT/plain/Library.uwt-old' ]"
  check "hydrate warns on a Unity version mismatch"   bash -c "sed -i.bak 's/6000.7.0b1/6000.8.0a1/' '$ROOT/plain/ProjectSettings/ProjectVersion.txt'; bash '$UWT' hydrate '$ROOT/plain' --force 2>&1 | grep -q 'declares'"
else
  out="$(uwt hydrate "$ROOT/plain" --json 2>/dev/null)"; rc=$?
  check "hydrate refuses with exit 2 when there is no golden" [ $rc = 2 ]
  check "and --json gives the reason no_golden"       json_is "d['status']=='error' and d['reason']=='no_golden'" <<<"$out"
fi

# ------------------------------------------------------------------ 5b. build state
# Bee and Burst each record the path a player was built at, and a build at
# another path rewrites neither. A Library whose records name another checkout
# was copied in; doctor, hydrate and list say so. Needs no cloning.
group "5b. build state made in another checkout"
git -C "$PROJ" worktree add -q "$ROOT/wt-fbs" -b fbs
FB="$ROOT/wt-fbs"; mkdir -p "$FB/Library/Bee" "$FB/Library/BurstCache/Windows-Intel"
if [ $WIN = 1 ]; then FBM="$(cygpath -m "$FB")"; FBT="$(cygpath -w "$FB")\\Temp\\Burst"; OTHER='D:/builds/slot-1'; OTHERT='D:\builds\slot-2\Temp\Burst'
else FBM="$FB"; FBT="$FB/Temp/Burst"; OTHER='/builds/slot-1'; OTHERT='/builds/slot-2/Temp/Burst'; fi
fb_bee()   { printf '{"A":1,"EditorToLinkerData":"%s/Library/Bee/artifacts/UnityLinkerInputs/EditorToUnityLinkerData.json","B":2}' "$1" > "$FB/Library/Bee/Player$2-inputdata.json"; }
fb_burst() { printf '\212bcm\r\n\006\0\001\002\n--temp-folder=%s\n--key-folder=x\n--temp-folder=%s\n' "$@" > "$FB/Library/BurstCache/Windows-Intel/BurstCacheManifest.cm"; }
fb_row()   { uwt list "$PROJ" --json 2>/dev/null | json_is "[r for r in d['value'] if r['path'].endswith('wt-fbs')][0]['foreign_build_state'] == $1"; }
fb_bee "$FBM" 0000aaaa; fb_burst "$FBT" "$FBT"
check "doctor passes build state made in this checkout"  bash -c "bash '$UWT' doctor '$FB' 2>&1 | grep -q 'was made in this checkout'"
out="$(uwt hydrate "$FB" --json 2>/dev/null)"; rc=$?
check "hydrate keeps the Library and reports none foreign" json_is "d['value']['action']=='kept' and d['value']['foreign_build_state']==[]" <<<"$out"
check "list does not flag it"                             fb_row False
if [ $WIN = 1 ]; then
  fb_burst "$(tr '[:lower:]' '[:upper:]' <<<"$FBT" | sed 's/TEMP.BURST$/Temp\\Burst/')" "$FBT"
  check "a path that differs only by case is the same checkout" bash -c "bash '$UWT' doctor '$FB' 2>&1 | grep -q 'was made in this checkout'"
else
  # The same directory under another spelling, as macOS's /var and /private/var are.
  ln -s "$FB" "$ROOT/wt-fbs-link"; fb_bee "$ROOT/wt-fbs-link" 0000aaaa; fb_burst "$ROOT/wt-fbs-link/Temp/Burst" "$FBT"
  check "a path that reaches this checkout through a symlink is the same checkout" bash -c "bash '$UWT' doctor '$FB' 2>&1 | grep -q 'was made in this checkout'"
  check "for list as well"                                fb_row False
  rm "$ROOT/wt-fbs-link"; fb_bee "$FBM" 0000aaaa; fb_burst "$FBT" "$FBT"
fi
fb_bee "$OTHER" 1111bbbb          # what a build after a copy leaves: the donor's DAG beside its own
out="$(uwt hydrate "$FB" --json 2>/dev/null)"; rc=$?
check "a player DAG from another checkout is reported, exit 0" bash -c "[ $rc = 0 ]"
check "with the Library entry and where it came from"     json_is "[(e['entry'], e['from']) for e in d['value']['foreign_build_state']] == [('Bee', '$OTHER')]" <<<"$out"
check "doctor warns and names the directories to delete"  bash -c "bash '$UWT' doctor '$FB' 2>&1 | grep -A2 'Library/Bee holds player-build state made in another checkout: $OTHER' | grep -q 'delete Library/Bee, BurstCache'"
check "doctor still exits as it did"                      bash -c "bash '$UWT' doctor '$FB' >/dev/null 2>&1; a=\$?; bash '$UWT' doctor '$PROJ' >/dev/null 2>&1; [ \$a = \$? ]"
check "list flags it"                                     fb_row True
check "and tags it for a reader"                          bash -c "bash '$UWT' list '$PROJ' 2>/dev/null | grep 'wt-fbs' | grep -q 'foreign-build-state'"
fb_burst "$OTHERT" "$OTHERT"
check "a Burst cache from another checkout is reported too" \
      json_is "[e['entry'] for e in d['value']['foreign_build_state']] == ['Bee', 'BurstCache'] and d['value']['foreign_build_state'][1]['from'].endswith('builds/slot-2')" <<<"$(uwt hydrate "$FB" --json 2>/dev/null)"
rm -rf "$FB/Library/Bee" "$FB/Library/BurstCache"
check "a Library with no player-build state says so"      bash -c "bash '$UWT' doctor '$FB' 2>&1 | grep -q 'no player-build state'"
check "and is not flagged"                                fb_row False

# ------------------------------------------------------------------ 5c. ReFS reference limit
# ReFS refuses to clone a block past 8,176 references and robocopy then copies
# the file, reporting success. ReFS dedup gets there by folding repeated
# blocks inside a file; the fixture does the same with block clones inside
# one file: 2,000 unique clusters, then 2,000 that all map one block. Source
# and golden put that block at 4,000 references, so two worktrees fit and the
# third would take it past the limit.
group "5c. ReFS reference limit"
if [ $WIN = 1 ] && [ $CLONES = 1 ] && [ -n "$PY" ]; then
  RP="$ROOT/refs-proj"; rm -rf "$RP" "$ROOT"/refs-wt-*
  mkdir -p "$RP/ProjectSettings" "$RP/Assets" "$RP/Library/DataStore" && cd "$RP" && git init -q -b refs-main \
    && git config user.email t@t && git config user.name t && git config core.autocrlf false \
    && printf 'm_EditorVersion: 6000.7.0b1\n' > ProjectSettings/ProjectVersion.txt && echo a > Assets/a.txt \
    && printf '/Library/\n' > .gitignore && git add -A && git commit -qm init \
    && head -c 300000 /dev/urandom > Library/ArtifactDB && head -c 100000 /dev/urandom > Library/DataStore/uds.db \
    && "$PY" -c 'import ctypes, os, sys
from ctypes import wintypes as W
path, uniq, dup, CL = sys.argv[1], int(sys.argv[2]), int(sys.argv[3]), 4096
with open(path, "wb") as f:
    f.write(os.urandom((uniq + 1) * CL)); f.truncate((uniq + dup) * CL)
k32 = ctypes.WinDLL("kernel32", use_last_error=True); k32.CreateFileW.restype = W.HANDLE
class D(ctypes.Structure):
    _fields_ = [("h", W.HANDLE), ("src", ctypes.c_longlong), ("dst", ctypes.c_longlong), ("n", ctypes.c_longlong)]
h = k32.CreateFileW(path, 0xC0000000, 7, None, 3, 0, None)
have = 1
while have < dup:
    c = min(have, dup - have); d = D(h, uniq * CL, (uniq + have) * CL, c * CL); got = W.DWORD()
    if not k32.DeviceIoControl(h, 0x00098344, ctypes.byref(d), ctypes.sizeof(d), None, 0, ctypes.byref(got), None):
        sys.exit("FSCTL_DUPLICATE_EXTENTS_TO_FILE failed: %d" % ctypes.get_last_error())
    have += c
k32.CloseHandle(h)' "$(cygpath -w "$RP/Library/DataStore/UDSData_0.bin")" 2000 2000 \
    && uwt seed "$RP" >/dev/null 2>&1 \
    || { echo "fixture: reference-limit project setup failed"; exit 2; }
  check "the fixture block has 4,000 references after seed" \
        bash -c "fsutil file queryExtentsAndRefCounts '$(cygpath -w "$RP/Library/DataStore/UDSData_0.bin")' | grep -qi 'Ref: 0xfa0'"
  out="$(uwt doctor "$RP" 2>&1)"
  check "doctor estimates room for two more worktrees"    grep -q 'room for about 2 more worktree(s) before Library/DataStore/UDSData_0.bin' <<<"$out"
  check "two worktrees clone"                             bash -c "cd '$RP' && bash '$UWT' new rlim/a --path '$ROOT/refs-wt-a' >/dev/null 2>&1 && bash '$UWT' new rlim/b --path '$ROOT/refs-wt-b' >/dev/null 2>&1"
  check "and share the block"                             shares_blocks "$ROOT/refs-wt-b/Library/DataStore/UDSData_0.bin"
  uwt doctor "$RP" >"$ROOT/refs-doctor.log" 2>&1; rc=$?
  check "doctor then fails: the file is at the limit"     bash -c "[ $rc = 2 ] && grep -q 'UDSData_0.bin is at the limit' '$ROOT/refs-doctor.log'"
  out="$(cd "$RP" && bash "$UWT" new rlim/c --path "$ROOT/refs-wt-c" --json 2>/dev/null)"; rc=$?
  check "the third new fails with clone_copied"           bash -c "[ $rc = 2 ] && grep -q '\"reason\":\"clone_copied\"' <<<'$out'"
  check "and is rolled back"                              bash -c "[ ! -e '$ROOT/refs-wt-c' ] && ! git -C '$RP' rev-parse --verify --quiet refs/heads/rlim/c >/dev/null"
  cd "$PROJ" && rm -rf "$RP" "$ROOT"/refs-wt-* "$ROOT/refs-doctor.log"
elif [ $WIN = 0 ]; then skip "ReFS reference limit (Windows only)"
elif [ $CLONES = 0 ]; then skip "ReFS reference limit (this volume cannot block-clone)"
else skip "ReFS reference limit (needs python to build the fixture)"; fi

# ------------------------------------------------------------------ 6. cli
group "6. cli"
check "unknown command exits 2"        bash -c "bash '$UWT' frob >/dev/null 2>&1; [ \$? = 2 ]"
check "unknown option exits 2"         bash -c "bash '$UWT' doctor --bogus >/dev/null 2>&1; [ \$? = 2 ]"
check "help exits 0"                   bash -c "bash '$UWT' help >/dev/null 2>&1"
check "new without a branch exits 2"   bash -c "cd '$PROJ' && bash '$UWT' new >/dev/null 2>&1; [ \$? = 2 ]"
# The mode git records is what a Linux or macOS checkout gets. Git Bash treats
# any file with a shebang as executable, so this can only fail off Windows.
for exe in "$UWT" "$(dirname "$UWT")/measure.py" "$HERE/run-tests.sh"; do
  check "$(basename "$exe") is executable" [ -x "$exe" ]
done

# ------------------------------------------------------------------ 7. subdirectory project
# A Unity project that is a subdirectory of its repo (a monorepo). The golden
# mirrors the project directory, so every clone must land at the same offset.
group "7. subdirectory project"
MONO="$ROOT/mono"
rm -rf "$MONO" "$ROOT"/mono-* "$ROOT"/wt-mono*
mkdir -p "$MONO/pkgs/p1" "$MONO/game/ProjectSettings" "$MONO/game/Assets" "$MONO/game/Library/DataStore"
git -C "$MONO" init -q && git -C "$MONO" config user.email t@t && git -C "$MONO" config user.name t && git -C "$MONO" config core.autocrlf false
printf 'm_EditorVersion: 6000.7.0b1\n' > "$MONO/game/ProjectSettings/ProjectVersion.txt"
head -c 1000000 /dev/urandom > "$MONO/game/Assets/big.bin"; echo p > "$MONO/pkgs/p1/package.json"
printf 'game/Library/\n' > "$MONO/.gitignore"
head -c 300000 /dev/urandom > "$MONO/game/Library/ArtifactDB"; head -c 100000 /dev/urandom > "$MONO/game/Library/DataStore/uds.db"
git -C "$MONO" add -A && git -C "$MONO" commit -qm init
if [ $CLONES = 1 ]; then
  check "seed from the subdirectory records its prefix" \
        bash -c "cd '$MONO/game' && bash '$UWT' seed >/dev/null 2>&1 && grep -qx 'prefix=game' '$MONO/.git/uwt/golden.txt'"
  check "new from the repo root places the project at its prefix" \
        bash -c "cd '$MONO' && bash '$UWT' new feat/m --path '$ROOT/wt-mono' >/dev/null 2>&1 && [ -s '$ROOT/wt-mono/game/Library/ArtifactDB' ] && [ -f '$ROOT/wt-mono/game/Assets/big.bin' ]"
  check "no Library at the worktree root"               bash -c "[ -d '$ROOT/wt-mono/game' ] && [ ! -e '$ROOT/wt-mono/Library' ] && [ ! -e '$ROOT/wt-mono/Assets' ]"
  check "files outside the project come from git"       nonempty "$ROOT/wt-mono/pkgs/p1/package.json"
  check "subdirectory worktree is clean"                bash -c "s=\$(git -C '$ROOT/wt-mono' status --porcelain) && [ -z \"\$s\" ]"
  if [ $WIN = 1 ]; then
    check "project files were cloned, not written by git" shares_blocks "$ROOT/wt-mono/game/Assets/big.bin"
  else
    skip "block-sharing check for the subdirectory clone (fsutil only)"
  fi
  check "hydrate given the worktree root finds the project" \
        bash -c "rm -rf '$ROOT/wt-mono/game/Library' && bash '$UWT' hydrate '$ROOT/wt-mono' >/dev/null 2>&1 && [ -s '$ROOT/wt-mono/game/Library/ArtifactDB' ]"
else
  skip "subdirectory project (needs a volume that block-clones)"
fi

# ------------------------------------------------------------------ 8. list, remove, --json
group "8. list, remove, --json"
cd "$PROJ"
out="$(uwt list 2>&1)"; rc=$?
check "list exits 0"                          [ $rc = 0 ]
check "list shows the main worktree"          grep -q "main" <<<"$out"
out="$(uwt list --json 2>/dev/null)"
check "list --json is one ok record with an array" json_is 'd["status"]=="ok" and isinstance(d["value"],list)' <<<"$out"
check "list --json marks exactly one main"    json_is 'sum(w["main"] for w in d["value"])==1' <<<"$out"
check "--json is refused on doctor"           bash -c "bash '$UWT' doctor --json >/dev/null 2>&1; [ \$? = 2 ]"
check "remove refuses the main worktree"      bash -c "bash '$UWT' remove '$PROJ' >/dev/null 2>&1; [ \$? = 2 ] && [ -d '$PROJ/.git' ]"
check "remove refuses a path that is not a worktree root" bash -c "bash '$UWT' remove '$PROJ/Assets' >/dev/null 2>&1; [ \$? = 2 ]"
if [ $CLONES = 1 ]; then
  WT="$ROOT/proj-feature-x"
  check "list says which Library came from uwt (main has an editor-built one)" \
        json_is "any(w['library']=='uwt' and w['branch']=='feature/x' for w in d['value']) and all(w['library']=='other' for w in d['value'] if w['main'])" <<<"$out"
  out="$(uwt new feature/j --path "$ROOT/wt-j" --json 2>/dev/null)"; rc=$?
  check "new --json exits 0 with one ok record on stdout" json_is 'd["status"]=="ok" and d["value"]["branch"]=="feature/j"' <<<"$out"
  check "new --json reports a path that exists"  json_is '__import__("os").path.isdir(d["value"]["path"])' <<<"$out"
  check "new --json names the uwt script, and it exists" json_is '__import__("os").path.isfile(d["value"]["uwt"])' <<<"$out"
  out="$(uwt new feature/j2 --path "$ROOT/wt-j" --json 2>/dev/null)"; rc=$?
  check "new --json failure exits 2"             [ $rc = 2 ]
  check "new --json failure record names the problem" json_is 'd["status"]=="error" and d["exit"]==2 and "exists" in d["message"]' <<<"$out"
  echo dirty >> "$ROOT/wt-j/README.md"
  check "remove refuses a dirty worktree without --force" bash -c "bash '$UWT' remove '$ROOT/wt-j' >/dev/null 2>&1; [ \$? = 2 ] && [ -d '$ROOT/wt-j/Library' ]"
  out="$(uwt remove "$ROOT/wt-j" --force --json 2>/dev/null)"; rc=$?
  check "remove --force --json removes it"       bash -c "[ $rc = 0 ] && [ ! -e '$ROOT/wt-j' ]"
  check "remove --json record names the branch"  json_is 'd["status"]=="ok" and d["value"]["branch"]=="feature/j"' <<<"$out"
  check "remove keeps the branch"                git -C "$PROJ" rev-parse --verify --quiet refs/heads/feature/j
  check "remove unregisters it"                  bash -c "! git -C '$PROJ' worktree list | grep -q 'wt-j'"
  check "remove of a clean worktree needs no --force (its ignored Library does not count)" \
        bash -c "bash '$UWT' remove '$ROOT/wt-keep' >/dev/null 2>&1 && [ ! -e '$ROOT/wt-keep' ]"
  uwt new feature/del --path "$ROOT/wt-del" >/dev/null 2>&1
  out="$(uwt remove "$ROOT/wt-del" --delete-branch --json 2>/dev/null)"; rc=$?
  check "remove --delete-branch deletes a branch with no work of its own" \
        bash -c "[ $rc = 0 ] && ! git -C '$PROJ' rev-parse --verify --quiet refs/heads/feature/del >/dev/null"
  check "and says so in --json"                  json_is 'd["value"]["branch_deleted"] is True' <<<"$out"
  uwt new feature/del2 --path "$ROOT/wt-del2" >/dev/null 2>&1
  git -C "$ROOT/wt-del2" commit -q --allow-empty -m work
  out="$(uwt remove "$ROOT/wt-del2" --delete-branch --json 2>/dev/null)"; rc=$?
  check "remove --delete-branch keeps a branch with commits, and still removes" \
        bash -c "[ $rc = 0 ] && [ ! -e '$ROOT/wt-del2' ] && git -C '$PROJ' rev-parse --verify --quiet refs/heads/feature/del2 >/dev/null"
  check "and says so in --json"                  json_is 'd["value"]["branch_deleted"] is False' <<<"$out"
  if [ "$WIN" = 0 ]; then
    # Through a symlinked parent, as macOS's temp dir is (/var -> /private/var):
    # git reports the resolved path, the caller passes the logical one. The
    # link lives inside ROOT: ROOT may be a mount point in a root-owned /mnt.
    ln -sfn "$ROOT" "$ROOT/link"
    check "remove works through a symlinked path" \
          bash -c "bash '$UWT' remove '$ROOT/link/wt-rel2' >/dev/null 2>&1 && [ ! -e '$ROOT/wt-rel2' ]"
    rm -f "$ROOT/link"
    ( sleep 8 9<>"$ROOT/wt-b/Library/ArtifactDB" ) & holder=$!
    sleep 1
    uwt remove "$ROOT/wt-b" --force >/dev/null 2>&1; rc=$?
    check "remove refuses (exit 3) while the worktree's ArtifactDB is open" bash -c "[ $rc = 3 ] && [ -d '$ROOT/wt-b/Library' ]"
    kill $holder 2>/dev/null; wait $holder 2>/dev/null
  fi
  # --verify: a snapshot file changed without moving its mtime or size. On
  # macOS and Linux the post-reset status already re-hashes it (a clone's
  # inode never matches the index; measured on macOS), so it is caught either
  # way there; on Windows, where git reports inode 0, only --verify catches
  # it. Either way: rolled back, never a wrong tree.
  # The golden index must be strictly newer than the file, or git counts the
  # entry racily clean, rehashes it, and repairs the file before --verify runs.
  sleep 1; touch "$GD.index"
  f="$GD/Assets/Scenes/A.unity"; cp -p "$f" "$ROOT/ref.stamp"; printf 'SCENE\n' > "$f"; touch -r "$ROOT/ref.stamp" "$f"
  uwt new feature/v --path "$ROOT/wt-v" --verify >/dev/null 2>&1; rc=$?
  check "new --verify rolls back when content differs behind matching stat data" \
        bash -c "[ $rc = 2 ] && [ ! -e '$ROOT/wt-v' ] && ! git -C '$PROJ' rev-parse --verify --quiet refs/heads/feature/v"
  uwt new feature/v --path "$ROOT/wt-v" >/dev/null 2>&1; rc=$?
  if [ "$WIN" = 1 ]; then
    check "without --verify the wrong content gets through (Windows git has no inodes; the stat cache is trusted)" \
          bash -c "[ $rc = 0 ] && grep -qx SCENE '$ROOT/wt-v/Assets/Scenes/A.unity'"
    uwt remove "$ROOT/wt-v" --force >/dev/null 2>&1; git -C "$PROJ" branch -D -q feature/v 2>/dev/null
  else check "without --verify it is still rolled back (inode mismatch makes status rehash)" bash -c "[ $rc = 2 ] && [ ! -e '$ROOT/wt-v' ]"; fi
  uwt seed "$PROJ" --force >/dev/null 2>&1; rm -f "$ROOT/ref.stamp"
  out="$(uwt new feature/v --path "$ROOT/wt-v" --verify --json 2>"$ROOT/verify.err")"
  check "new --verify passes on an honest snapshot" json_is 'd["status"]=="ok" and d["value"]["verified"]' <<<"$out"
  if [ "$WIN" = 1 ]; then check "on Windows --verify runs the fresh-index pass" grep -q 'against a fresh index' "$ROOT/verify.err"
  else check "outside Windows --verify skips the redundant second pass" grep -q 'nothing to add here' "$ROOT/verify.err"; fi
  # The skip relies on status comparing inodes; a user's checkStat=minimal
  # must not switch that off.
  git -C "$PROJ" config core.checkStat minimal
  sleep 1; touch "$GD.index"
  cp -p "$f" "$ROOT/ref.stamp"; printf 'SCENE\n' > "$f"; touch -r "$ROOT/ref.stamp" "$f"
  uwt new feature/v3 --path "$ROOT/wt-v3" --verify >/dev/null 2>&1; rc=$?
  check "a configured core.checkStat=minimal does not weaken the check" bash -c "[ $rc = 2 ] && [ ! -e '$ROOT/wt-v3' ]"
  git -C "$PROJ" config --unset core.checkStat; uwt seed "$PROJ" --force >/dev/null 2>&1; rm -f "$ROOT/ref.stamp" "$ROOT/verify.err"
else
  check "remove of a non-worktree directory exits 2" bash -c "mkdir -p '$ROOT/notwt' && bash '$UWT' remove '$ROOT/notwt' >/dev/null 2>&1; [ \$? = 2 ]"
  skip "list origins, remove of a worktree, new --json, new --verify (need a volume that block-clones)"
fi

# ------------------------------------------------------------------ 9. case collisions
group "9. case collisions"
# The detector itself, everywhere: file-level and directory-level collisions.
CC="$ROOT/cc"; rm -rf "$CC"; git init -q "$CC"
( cd "$CC" && export GIT_INDEX_FILE="$CC/.git/cc-index"
  b="$(echo x | git hash-object -w --stdin)"
  for n in README.md readme.MD Assets/a.txt assets/b.txt Other/c.txt; do git update-index --add --cacheinfo "100644,$b,$n"; done
  git -c user.email=t@t -c user.name=t commit-tree -m cc "$(git write-tree)" > "$CC/.git/cc-commit" )
cc_out="$(bash -c "eval \"\$(sed -n '/^case_collisions()/,/^}/p' '$UWT')\"; case_collisions '$CC' \"\$(cat '$CC/.git/cc-commit')\"")"
check "detector finds a file collision"      grep -qx 'README.md <-> readme.MD' <<<"$cc_out"
check "detector finds a directory collision" grep -qx 'Assets <-> assets' <<<"$cc_out"
check "detector reports nothing else"        [ "$(wc -l <<<"$cc_out" | tr -d ' ')" = 2 ]
if [ $CLONES = 1 ]; then
  cd "$PROJ"
  git -C "$PROJ" branch casey "$(cd "$PROJ" && export GIT_INDEX_FILE="$PROJ/.git/cc-index"
    git read-tree HEAD; b="$(echo x | git hash-object -w --stdin)"; git update-index --add --cacheinfo "100644,$b,readme.MD"
    git commit-tree -p HEAD -m casey "$(git write-tree)")"
  rm -f "$PROJ/.git/cc-index"
  if bash -c "eval \"\$(sed -n '/^case_insensitive()/,/^}/p' '$UWT')\"; case_insensitive '$ROOT'"; then
    out="$(uwt new casey --path "$ROOT/wt-case" 2>&1)"; rc=$?
    check "case-folding volume: new refuses a colliding branch with exit 2" [ $rc = 2 ]
    check "the refusal names both paths"          grep -q 'README.md <-> readme.MD' <<<"$out"
    check "nothing registered"                    bash -c "[ ! -e '$ROOT/wt-case' ] && ! git -C '$PROJ' worktree list | grep -q wt-case"
  else
    check "case-sensitive volume: a colliding branch is fine" \
          bash -c "bash '$UWT' new casey --path '$ROOT/wt-case' >/dev/null 2>&1 && [ -f '$ROOT/wt-case/README.md' ] && [ -f '$ROOT/wt-case/readme.MD' ]"
  fi
else
  skip "case collisions through new (needs a volume that block-clones)"
fi

# ------------------------------------------------------------------ 10. submodules
group "10. submodules"
SUBR="$ROOT/subrepo"; SUBN="$ROOT/subnested"; SUPER="$ROOT/super"
rm -rf "$SUBR" "$SUBN" "$SUPER" "$ROOT"/sub-away "$ROOT"/wt-sub*
# file:// submodules are refused by default since git 2.38.1; allow them for
# these commands and every git the tool starts.
export GIT_CONFIG_COUNT=1 GIT_CONFIG_KEY_0=protocol.file.allow GIT_CONFIG_VALUE_0=always
# The submodule (Packages/com.x) has one of its own (Native).
git init -q -b sub-trunk "$SUBN" && git -C "$SUBN" config user.email t@t && git -C "$SUBN" config user.name t && git -C "$SUBN" config core.autocrlf false
echo native > "$SUBN/n.txt" && git -C "$SUBN" add -A && git -C "$SUBN" commit -qm nested
git init -q -b sub-trunk "$SUBR" && git -C "$SUBR" config user.email t@t && git -C "$SUBR" config user.name t && git -C "$SUBR" config core.autocrlf false
mkdir -p "$SUBR/Runtime" && echo pkg > "$SUBR/package.json" && echo code > "$SUBR/Runtime/a.cs"
git -C "$SUBR" submodule add -q "$SUBN" Native >/dev/null 2>&1
git -C "$SUBR" add -A && git -C "$SUBR" commit -qm sub
mkdir -p "$SUPER/ProjectSettings" "$SUPER/Assets" "$SUPER/Library"
git -C "$SUPER" init -q -b super-trunk && git -C "$SUPER" config user.email t@t && git -C "$SUPER" config user.name t && git -C "$SUPER" config core.autocrlf false
printf 'm_EditorVersion: 6000.7.0b1\n' > "$SUPER/ProjectSettings/ProjectVersion.txt"; echo a > "$SUPER/Assets/a.txt"
printf '/Library/\n' > "$SUPER/.gitignore"
head -c 300000 /dev/urandom > "$SUPER/Library/ArtifactDB"
git -C "$SUPER" submodule add -q "$SUBR" Packages/com.x >/dev/null 2>&1
git -C "$SUPER" submodule update -q --init --recursive >/dev/null 2>&1
git -C "$SUPER" add -A && git -C "$SUPER" commit -qm init
if [ $CLONES = 0 ]; then
  skip "submodules (needs a volume that block-clones)"
elif [ ! -f "$SUPER/Packages/com.x/package.json" ] || [ ! -f "$SUPER/Packages/com.x/Native/n.txt" ]; then
  fail "fixture: git could not add a file:// submodule (git $(git --version | sed 's/git version //'))"
else
  cd "$SUPER"
  mtime() { { stat -c %Y "$1" || stat -f %m "$1"; } 2>/dev/null; }
  # A date git would never write, so a file that keeps it was cloned. The
  # status records it in the main checkout's index, as any status there would.
  touch -t 200201010000 "$SUPER/Packages/com.x/package.json"; git -C "$SUPER/Packages/com.x" status -s >/dev/null
  # An untracked file in the snapshot's copy of the submodule, gone from the
  # main checkout after seeding.
  echo junk > "$SUPER/Packages/com.x/junk.tmp"
  uwt seed >/dev/null 2>&1
  rm -f "$SUPER/Packages/com.x/junk.tmp"
  out="$(uwt new feat/s --path "$ROOT/wt-sub" --json 2>/dev/null)"; rc=$?
  check "new with a submodule exits 0"                 [ $rc = 0 ]
  check "the submodule is left empty, as git worktree add leaves it" \
        bash -c "[ -d '$ROOT/wt-sub/Packages/com.x' ] && [ -z \"\$(ls -A '$ROOT/wt-sub/Packages/com.x')\" ]"
  check "and reported as uninitialised"                json_is 'd["value"]["submodules_uninitialized"]==1' <<<"$out"
  check "the worktree is clean"                        bash -c "[ -z \"\$(git -C '$ROOT/wt-sub' status --porcelain)\" ]"
  check "the source's submodule is untouched"          nonempty "$SUPER/Packages/com.x/package.json" "$SUPER/Packages/com.x/.git"
  # submodule.recurse=true would have reset populate the empty directory with
  # a link to a repository the worktree does not have, and fail.
  git -C "$SUPER" config submodule.recurse true
  out="$(uwt new feat/s-recurse --path "$ROOT/wt-sub-recurse" --json 2>/dev/null)"; rc=$?
  git -C "$SUPER" config --unset submodule.recurse
  check "a configured submodule.recurse=true does not break new" \
        bash -c "[ $rc = 0 ] && [ -z \"\$(git -C '$ROOT/wt-sub-recurse' status --porcelain)\" ]"
  # Both remotes gone: whatever --init-submodules needs, it does not fetch.
  mkdir -p "$ROOT/sub-away" && mv "$SUBR" "$SUBN" "$ROOT/sub-away/"
  out="$(uwt new feat/s2 --path "$ROOT/wt-sub2" --init-submodules --json 2>/dev/null)"; rc=$?
  mv "$ROOT/sub-away/subrepo" "$ROOT/sub-away/subnested" "$ROOT/"
  S2="$ROOT/wt-sub2/Packages/com.x"
  check "--init-submodules checks it out with its remotes gone" \
        bash -c "[ $rc = 0 ] && [ -s '$S2/Runtime/a.cs' ]"
  check "and reports it cloned"                        json_is 'd["value"]["submodules_cloned"]==1 and d["value"]["submodules_uninitialized"]==0' <<<"$out"
  check "its files are the snapshot's clones: an old mtime survives" \
        [ "$(mtime "$S2/package.json")" = "$(mtime "$SUPER/Packages/com.x/package.json")" ]
  check "its repository is in the worktree's own git dir, not the source's" \
        bash -c "[ \"\$(git -C '$S2' rev-parse --absolute-git-dir)\" -ef \"\$(git -C '$ROOT/wt-sub2' rev-parse --path-format=absolute --git-path modules/Packages/com.x)\" ]"
  check "it is on the recorded commit, clean, without the snapshot's untracked file" \
        bash -c "[ \"\$(git -C '$S2' rev-parse HEAD)\" = \"\$(git -C '$SUPER' rev-parse HEAD:Packages/com.x)\" ] && [ -z \"\$(git -C '$S2' status --porcelain)\" ] && [ ! -e '$S2/junk.tmp' ]"
  check "its own submodule is checked out from a repository inside the cloned one" \
        bash -c "[ -s '$S2/Native/n.txt' ] && [ \"\$(git -C '$S2/Native' rev-parse --absolute-git-dir)\" -ef \"\$(git -C '$S2' rev-parse --path-format=absolute --git-path modules/Native)\" ]"
  check "the worktree is clean"                        bash -c "[ -z \"\$(git -C '$ROOT/wt-sub2' status --porcelain)\" ]"
  check "a status in the worktree's submodule leaves the source's clean" \
        bash -c "echo x >> '$S2/package.json'; [ -z \"\$(git -C '$SUPER/Packages/com.x' status --porcelain)\" ]"
  # A branch that moves the submodule to a commit the main checkout lacks.
  echo code2 > "$SUBR/Runtime/a.cs" && git -C "$SUBR" commit -qam far && far="$(git -C "$SUBR" rev-parse HEAD)"
  ix="$ROOT/sub-far.index"; rm -f "$ix"
  GIT_INDEX_FILE="$ix" git -C "$SUPER" read-tree HEAD \
    && GIT_INDEX_FILE="$ix" git -C "$SUPER" update-index --cacheinfo "160000,$far,Packages/com.x" \
    && git -C "$SUPER" branch sub-far "$(git -C "$SUPER" commit-tree "$(GIT_INDEX_FILE="$ix" git -C "$SUPER" write-tree)" -p HEAD -m far)"
  rm -f "$ix"
  out="$(uwt new sub-far --path "$ROOT/wt-sub3" --init-submodules --verify --json 2>/dev/null)"; rc=$?
  S3="$ROOT/wt-sub3/Packages/com.x"
  check "a submodule commit the main checkout lacks is fetched and checked out" \
        bash -c "[ $rc = 0 ] && [ \"\$(git -C '$S3' rev-parse HEAD)\" = $far ] && [ \"\$(cat '$S3/Runtime/a.cs')\" = code2 ] && [ -z \"\$(git -C '$S3' status --porcelain)\" ]"
  check "over the snapshot's clones: an unchanged file keeps its old mtime" \
        [ "$(mtime "$S3/package.json")" = "$(mtime "$SUPER/Packages/com.x/package.json")" ]
  check "and it is reported cloned"                    json_is 'd["value"]["submodules_cloned"]==1' <<<"$out"
  # update = none: git leaves the submodule alone, and so does uwt.
  git -C "$SUPER" config submodule.Packages/com.x.update none
  out="$(uwt new feat/s4 --path "$ROOT/wt-sub4" --init-submodules --json 2>/dev/null)"; rc=$?
  git -C "$SUPER" config --unset submodule.Packages/com.x.update
  check "a submodule with update = none is left empty, not cloned" \
        bash -c "[ $rc = 0 ] && [ -z \"\$(ls -A '$ROOT/wt-sub4/Packages/com.x')\" ]"
  check "and is not reported cloned"                   json_is 'd["value"]["submodules_cloned"]==0' <<<"$out"
  check "the main checkout's submodule is on its commit and clean" \
        bash -c "[ \"\$(git -C '$SUPER/Packages/com.x' rev-parse HEAD)\" = \"\$(git -C '$SUPER' rev-parse HEAD:Packages/com.x)\" ] && [ -z \"\$(git -C '$SUPER' status --porcelain)\" ]"
  # remove: git refuses any worktree whose git dir holds submodule
  # repositories, clean or not. uwt checks what would be lost, then forces.
  check "remove refuses a change inside a submodule, and keeps it" \
        bash -c "bash '$UWT' remove '$ROOT/wt-sub2' >/dev/null 2>&1; [ \$? = 2 ] && [ \"\$(tail -1 '$S2/package.json')\" = x ]"
  smods() { git -C "$1" rev-parse --path-format=absolute --git-path modules; }
  subrm_new() { uwt new "feat/subrm-$1" --path "$ROOT/wt-subrm-$1" --init-submodules >/dev/null 2>&1 \
                  && [ -s "$ROOT/wt-subrm-$1/Packages/com.x/package.json" ] || fail "fixture: new --init-submodules for wt-subrm-$1"; }
  subrm_new clean; m_clean="$(smods "$ROOT/wt-subrm-clean")"
  check "remove of a clean worktree with an initialised submodule needs no --force" \
        bash -c "bash '$UWT' remove '$ROOT/wt-subrm-clean' >/dev/null 2>&1 && [ ! -e '$ROOT/wt-subrm-clean' ]"
  check "and its submodule repository goes with it" absent "$m_clean"
  subrm_new local
  ( cd "$ROOT/wt-subrm-local/Packages/com.x" && git checkout -q -b mine && echo y > y.txt && git add y.txt \
      && git -c user.email=t@t -c user.name=t commit -qm mine && git checkout -q - ) 2>/dev/null || fail "fixture: a local commit in wt-subrm-local"
  out="$(uwt remove "$ROOT/wt-subrm-local" 2>&1)"; rc=$?
  check "remove refuses a submodule commit that exists nowhere else, on a branch HEAD has left" \
        bash -c "[ $rc = 2 ] && [ -d '$ROOT/wt-subrm-local/Packages/com.x' ]"
  check "the refusal names the submodule and the branch" grep -q 'Packages/com.x .*branch mine' <<<"$out"
  m_local="$(smods "$ROOT/wt-subrm-local")"
  check "remove --force still removes it all" \
        bash -c "bash '$UWT' remove '$ROOT/wt-subrm-local' --force >/dev/null 2>&1 && [ ! -e '$ROOT/wt-subrm-local' ] && [ ! -e '$m_local' ]"
  subrm_new nested
  ( cd "$ROOT/wt-subrm-nested/Packages/com.x/Native" && git checkout -q -b deep && echo d > d.txt && git add d.txt \
      && git -c user.email=t@t -c user.name=t commit -qm deep && git checkout -q - ) 2>/dev/null || fail "fixture: a local commit in wt-subrm-nested"
  out="$(uwt remove "$ROOT/wt-subrm-nested" 2>&1)"; rc=$?
  check "remove refuses a local-only commit in a nested submodule, and names it" \
        bash -c "[ $rc = 2 ] && [ -d '$ROOT/wt-subrm-nested/Packages/com.x/Native' ] && grep -q 'Packages/com.x/Native .*branch deep' <<<\"\$1\"" _ "$out"
  uwt remove "$ROOT/wt-subrm-nested" --force >/dev/null 2>&1
  subrm_new stash
  ( cd "$ROOT/wt-subrm-stash/Packages/com.x" && echo z >> package.json && git -c user.email=t@t -c user.name=t stash -q ) 2>/dev/null \
    || fail "fixture: a stash in wt-subrm-stash"
  check "remove refuses a stash in a submodule" \
        bash -c "bash '$UWT' remove '$ROOT/wt-subrm-stash' >/dev/null 2>&1; [ \$? = 2 ] && [ -d '$ROOT/wt-subrm-stash' ]"
  uwt remove "$ROOT/wt-subrm-stash" --force >/dev/null 2>&1
  # A branch the main checkout's copy also holds is not lost with the worktree.
  ( cd "$SUPER/Packages/com.x" && git checkout -q -b subrm-shared && echo s > s.txt && git add s.txt \
      && git -c user.email=t@t -c user.name=t commit -qm shared && git checkout -q - ) 2>/dev/null || fail "fixture: a local branch in the source's submodule"
  subrm_new shared
  git -C "$ROOT/wt-subrm-shared/Packages/com.x" rev-parse -q --verify refs/heads/subrm-shared >/dev/null \
    || fail "fixture: wt-subrm-shared's submodule repository lacks the main checkout's branch"
  check "a submodule branch the main checkout's copy also holds does not block remove" \
        bash -c "bash '$UWT' remove '$ROOT/wt-subrm-shared' >/dev/null 2>&1 && [ ! -e '$ROOT/wt-subrm-shared' ]"
  subrm_new deinit
  git -C "$ROOT/wt-subrm-deinit" submodule deinit -q --all || fail "fixture: submodule deinit in wt-subrm-deinit"
  check "remove of a worktree with a deinitialised submodule needs no --force" \
        bash -c "bash '$UWT' remove '$ROOT/wt-subrm-deinit' >/dev/null 2>&1 && [ ! -e '$ROOT/wt-subrm-deinit' ]"
  subrm_new lock
  git -C "$SUPER" worktree lock "$ROOT/wt-subrm-lock" || fail "fixture: lock wt-subrm-lock"
  check "a locked worktree with a submodule is still refused" \
        bash -c "bash '$UWT' remove '$ROOT/wt-subrm-lock' >/dev/null 2>&1; [ \$? = 2 ] && [ -d '$ROOT/wt-subrm-lock/Packages/com.x' ]"
  git -C "$SUPER" worktree unlock "$ROOT/wt-subrm-lock"; uwt remove "$ROOT/wt-subrm-lock" >/dev/null 2>&1
fi
unset GIT_CONFIG_COUNT GIT_CONFIG_KEY_0 GIT_CONFIG_VALUE_0

# ------------------------------------------------------------------ 11. measure
group "11. measure"
FSTYPE=""; [ "$(uname -s)" = Linux ] && FSTYPE="$(stat -f -c %T "$ROOT" 2>/dev/null)"
if [ $CLONES = 0 ]; then
  skip "measure (needs a volume that block-clones)"
elif [ "$FSTYPE" = zfs ]; then
  # ZFS clones but has no FIEMAP: measure must refuse, not report all unmapped.
  cd "$PROJ"
  out="$(uwt measure --json 2>/dev/null)"; rc=$?
  check "on ZFS measure refuses (exit 2)"               [ $rc = 2 ]
  check "and says the filesystem has no physical extents" json_is '"physical extents" in d["message"]' <<<"$out"
else
  cd "$PROJ"
  uwt new feature/m --path "$ROOT/wt-m" >/dev/null 2>&1
  priv() { bash "$UWT" measure "$ROOT/wt-m" --json 2>/dev/null | "$PY" -c 'import json,sys; print([t for t in json.load(sys.stdin)["value"]["trees"] if t["reported"]][0]["private"])'; }
  out="$(uwt measure --json 2>/dev/null)"; rc=$?
  check "measure exits 0"                               [ $rc = 0 ]
  check "it covers every worktree and the golden"       json_is 'any(t["name"]=="golden" for t in d["value"]["trees"]) and len(d["value"]["trees"]) == 1 + len([w for w in __import__("subprocess").run(["git","worktree","list","--porcelain"],capture_output=True,text=True).stdout.splitlines() if w.startswith("worktree ")])' <<<"$out"
  if [ -n "$PY" ]; then
    p0="$(priv)"; head -c 1048576 /dev/urandom > "$ROOT/wt-m/new.bin"; p1="$(priv)"   # no sync: measure flushes
    check "a new 1 MiB file adds exactly 1 MiB private"   [ "$(( p1 - p0 ))" = 1048576 ]
    check "the same answer twice"                          [ "$(priv)" = "$p1" ]
    # Measured at once, no sync: a burst large enough that the write cache still
    # holds most of it. Unflushed data has no blocks yet, so measure must flush.
    "$PY" -c 'import os,sys
for i in range(256): open(os.path.join(sys.argv[1], "burst%d.bin" % i), "wb").write(os.urandom(1048576))' "$ROOT/wt-m"
    p2="$(priv)"
    check "a 256 MiB burst measured at once adds exactly 256 MiB" [ "$(( p2 - p1 ))" = 268435456 ]
    # mval <expr over the reported tree t> [path]: one number from measure --json,
    # which must be UTF-8 (Python's stdin would decode it as the ANSI code page).
    mval() { bash "$UWT" measure "${2:-$ROOT/wt-m}" --json 2>/dev/null | "$PY" -c 'import json,sys; t=[t for t in json.loads(sys.stdin.buffer.read().decode("utf-8"))["value"]["trees"] if t["reported"]][0]; print(eval(sys.argv[1]))' "$1"; }
    gsum='sum(g["private"] for g in t["groups"].values()) == t["private"]'
    # A reflink inside one tree: two files map the same blocks, which are private
    # once, so the groups must not count them twice.
    mkdir -p "$ROOT/wt-m/dup"
    if cp --reflink=always "$ROOT/wt-m/new.bin" "$ROOT/wt-m/dup/new.bin" 2>/dev/null; then
      check "a file reflinked within a tree is private once"   [ "$(priv)" = "$p2" ]
      check "and the groups still sum to the tree's private"    [ "$(mval "$gsum")" = True ]
    else
      skip "reflink within a tree (cp --reflink=always is GNU coreutils)"
    fi
    if [ "$FSTYPE" = btrfs ] && mkdir -p "$ROOT/wt-m/cmp" && chattr +c "$ROOT/wt-m/cmp" 2>/dev/null; then
      # Compressed extents: FIEMAP gives the uncompressed length from the
      # compressed start, so neighbouring ranges overlap unless measure
      # estimates their size on disk.
      p3="$(priv)"
      "$PY" -c 'import os,sys
for i in range(32): open(os.path.join(sys.argv[1], "c%d.txt" % i), "w").write(("compressible line %d\n" % i) * 50000)' "$ROOT/wt-m/cmp"
      lc="$(du -sb --apparent-size "$ROOT/wt-m/cmp" | cut -f1)"; p4="$(priv)"
      check "compressed files are reported as encoded extents"  [ "$(mval 't.get("encoded_extents", 0) > 0')" = True ]
      check "and add private disk, less than their logical size" [ "$(( p4 - p3 ))" -gt 0 -a "$(( p4 - p3 ))" -lt "$lc" ]
      check "no group is larger than its tree"                   [ "$(mval 'all(g["private"] <= t["private"] for g in t["groups"].values())')" = True ]
      check "and the groups sum to the tree's private"           [ "$(mval "$gsum")" = True ]
      # The same compressed extents reflinked into another tree are shared.
      mp="$(mval 't["private"]' "$PROJ")"
      cp -r --reflink=always "$ROOT/wt-m/cmp" "$PROJ/cmp-copy"
      check "compressed extents reflinked into another tree stay shared" [ "$(( $(mval 't["private"]' "$PROJ") - mp ))" -le "$(( 32 * 4096 ))" ]
      rm -rf "$PROJ/cmp-copy"
    else
      skip "compressed extents (needs btrfs and chattr +c)"
    fi
    if [ "$FSTYPE" = btrfs ]; then
      # btrfs keeps files this small inside its metadata: they cost their size,
      # not a block each.
      p5="$(priv)"; i5="$(mval 't["inline_files"]')"; mkdir -p "$ROOT/wt-m/inl"
      "$PY" -c 'import os,sys
for i in range(200): open(os.path.join(sys.argv[1], "i%d.txt" % i), "wb").write(b"x" * 100)' "$ROOT/wt-m/inl"
      check "200 inline files of 100 bytes add 200 inline files" [ "$(( $(mval 't["inline_files"]') - i5 ))" = 200 ]
      check "and exactly 20,000 bytes private"                    [ "$(( $(priv) - p5 ))" = 20000 ]
    else
      skip "inline files (needs btrfs)"
    fi
    # Windows writes stdout in the console's code page (437, 1252) unless told
    # otherwise, which turns these into other bytes or '?'.
    "$PY" -c 'import os,sys
d = os.path.join(sys.argv[1], "\u00fcn\u00ef-\u65e5\u672c"); os.makedirs(d, exist_ok=True)
open(os.path.join(d, "u.bin"), "wb").write(os.urandom(65536))' "$ROOT/wt-m"
    check "a non-ASCII folder name comes back intact in --json" [ "$(mval '"\u00fcn\u00ef-\u65e5\u672c" in t["groups"]')" = True ]
  else
    skip "measure deltas (needs python)"
  fi
  check "measure of a path outside the repo exits 2"    bash -c "cd '$PROJ' && bash '$UWT' measure '$ROOT' >/dev/null 2>&1; [ \$? = 2 ]"
  if [ $WIN = 1 ]; then
    check "measure reports compressed bytes per tree"   json_is 'all(isinstance(t.get("compressed"), int) for t in d["value"]["trees"])' <<<"$out"
  fi
fi

# measure.ps1 on its own needs no cloning: NTFS has physical clusters too, and
# a file hardlinked into two trees shares them. So this part runs on CI's NTFS.
if [ $WIN = 1 ]; then
  if [ -z "$PY" ]; then
    skip "measure.ps1 on plain trees (needs python)"
  else
    MS="$ROOT/measure-ps1"; rm -rf "$MS"
    # a: 3 MiB hardlinked into b, 1 MiB of its own in a non-ASCII folder, an
    # empty file. b: the link and 2 MiB of its own. Random data, not copies: a
    # Dev Drive may clone a copy. Written just now, so measure must flush.
    "$PY" -c 'import os,sys
a, b = (os.path.join(sys.argv[1], n) for n in "ab"); u = os.path.join(a, "\u00fcn\u00ef-\u65e5\u672c")
for d in (b, u, os.path.join(a, "big")): os.makedirs(d)
open(os.path.join(a, "big", "shared.bin"), "wb").write(os.urandom(3 << 20))
os.link(os.path.join(a, "big", "shared.bin"), os.path.join(b, "shared.bin"))
open(os.path.join(u, "own.bin"), "wb").write(os.urandom(1 << 20)); open(os.path.join(a, "empty"), "wb").close()
open(os.path.join(b, "own.bin"), "wb").write(os.urandom(2 << 20))' "$(cygpath -w "$MS")"
    ps51="$(command -v powershell || true)"; ps7="$(command -v pwsh || true)"
    # mps <powershell> [args]: measure.ps1 over the two trees.
    mps() { MSYS2_ARG_CONV_EXCL='*' "$1" -NoProfile -ExecutionPolicy Bypass -File "$(cygpath -w "$(dirname "$UWT")/measure.ps1")" "${@:2}" "a=$(cygpath -w "$MS/a")" "b=$(cygpath -w "$MS/b")" 2>/dev/null; }
    # msj <file> <expr over trees a and b>: from measure.ps1 -Json, read as UTF-8.
    msj() { "$PY" -c 'import json,sys
d = json.loads(open(sys.argv[1], "rb").read().decode("utf-8")); t = {x["name"]: x for x in d["trees"]}; a, b = t["a"], t["b"]
sys.exit(0 if eval(sys.argv[2]) else 1)' "$(cygpath -w "$1")" "$2"; }
    # uwt prefers pwsh; a stock Windows has only Windows PowerShell 5.1.
    psx="${ps7:-$ps51}"
    if [ -z "$psx" ]; then
      skip "measure.ps1 on plain trees (no PowerShell on PATH)"
    else
      mps "$psx" -Json > "$MS/m.json"
      check "measure.ps1: a file hardlinked into both trees is shared"   msj "$MS/m.json" 'a["shared"] == b["shared"] == 3 << 20'
      check "and each tree's own data is private"                      msj "$MS/m.json" 'a["private"] == 1 << 20 and b["private"] == 2 << 20'
      check "a non-ASCII folder name comes back intact, in UTF-8"      msj "$MS/m.json" 'a["groups"]["\u00fcn\u00ef-\u65e5\u672c"]["private"] == 1 << 20'
      # A tree nested in another (the golden under .git), both given by 8.3
      # short names: .NET expands those, so roots taken as given would not
      # match their own files and the nested tree would be counted twice.
      mkdir -p "$MS/n/main/.git/g"
      head -c 1048576 /dev/urandom > "$MS/n/main/own.bin"; head -c 2097152 /dev/urandom > "$MS/n/main/.git/g/lib.bin"
      MSYS2_ARG_CONV_EXCL='*' "$psx" -NoProfile -ExecutionPolicy Bypass -File "$(cygpath -w "$(dirname "$UWT")/measure.ps1")" -Json \
        "a=$(cygpath -d "$MS/n/main")" "b=$(cygpath -d "$MS/n/main/.git/g")" > "$MS/n.json" 2>/dev/null
      check "a nested tree given by short names is not counted twice" msj "$MS/n.json" 'a["logical"] == 1 << 20 and b["private"] == 2 << 20 and list(a["groups"]) == ["."]'
    fi
    if [ -z "$ps51" ] || [ -z "$ps7" ]; then
      skip "measure.ps1 under 5.1 and 7 compared (needs powershell.exe and pwsh)"
    else
      # A difference between the two fails silently: same output or a bug.
      mps "$ps51" -Json > "$MS/m51.json"; mps "$ps7" -Json > "$MS/m7.json"
      check "Windows PowerShell 5.1 and 7 write the same --json"  "$PY" -c 'import json,sys
a, b = (json.loads(open(f, "rb").read().decode("utf-8")) for f in sys.argv[1:])
for d in (a, b): d["seconds"] = 0
sys.exit(a != b)' "$(cygpath -w "$MS/m51.json")" "$(cygpath -w "$MS/m7.json")"
      nosecs() { mps "$@" | sed -E 's/, [0-9.,]+ s,/,/'; }
      check "and the same text"                                    [ "$(nosecs "$ps51")" = "$(nosecs "$ps7")" ]
    fi
  fi
fi

# ------------------------------------------------------------------ 12. plastic
# The same lifecycle on a Unity Version Control (Plastic) workspace. Needs cm
# and a reachable server: UWT_TEST_PLASTIC_SERVER, default "local" (the
# server a client install sets up). A Unity Cloud organization (org@unity)
# keeps repos under a project, which must already exist: name it in
# UWT_TEST_PLASTIC_PROJECT. Each run makes throwaway repos named uwt-test-*,
# and deletes them, and any a crashed run left, at the end.
group "12. plastic"
PS="${UWT_TEST_PLASTIC_SERVER:-local}"
PP="${UWT_TEST_PLASTIC_PROJECT:+$UWT_TEST_PLASTIC_PROJECT/}"
pcm() { if [ "$WIN" = 1 ]; then MSYS_NO_PATHCONV=1 MSYS2_ARG_CONV_EXCL='*' cm "$@"; else cm "$@"; fi; }
pwp() { if [ "$WIN" = 1 ]; then cygpath -w "$1"; else printf '%s' "$1"; fi; }
if ! command -v cm >/dev/null 2>&1; then skip "plastic group (cm not on PATH)"
elif ! pcm repository list "$PS" >/dev/null 2>&1; then skip "plastic group (no Plastic server reachable as '$PS'; set UWT_TEST_PLASTIC_SERVER)"
elif [ $CLONES = 0 ]; then skip "plastic group (this volume cannot block-clone)"
else
  # Leftovers of an earlier run: workspaces under ROOT, then uwt-test-* repos.
  pl_sweep() {
    local p
    pcm workspace list --format='{path}' 2>/dev/null | tr -d '\r' | while IFS= read -r p; do
      [ "$WIN" = 1 ] && p="$(cygpath -u "$p")"
      case "$p" in "$ROOT"/*) pcm workspace delete "$(pwp "$p")" >/dev/null 2>&1; rm -rf "$p" ;; esac
    done
    pcm repository list "$PS" --format='{repname}' 2>/dev/null | tr -d '\r' | grep -F "${PP}uwt-test-" | grep "^${PP}uwt-test-" \
      | while IFS= read -r p; do pcm repository delete "$p@$PS" >/dev/null 2>&1; done
  }
  pl_sweep
  PR="${PP}uwt-test-$$@$PS"; PM="$ROOT/uwtp"
  pcm repository create "$PR" >/dev/null 2>&1
  pcm workspace create uwtp "$(pwp "$PM")" "$PR" >/dev/null 2>&1
  (
    cd "$PM" || exit 1
    mkdir -p ProjectSettings Assets/Scenes Packages
    printf 'm_EditorVersion: 6000.7.0b1\nm_EditorVersionWithRevision: 6000.7.0b1 (deadbeef)\n' > ProjectSettings/ProjectVersion.txt
    echo scene > Assets/Scenes/A.unity; echo '{}' > Packages/manifest.json; echo tracked > README.md
    printf '/Library\n/Temp\n/obj\n*.csproj\n' > ignore.conf
    pcm checkin --all --private -c init >/dev/null 2>&1
    pcm label create "lb:L1@$PR" "cs:1@$PR" >/dev/null 2>&1
    pcm branch create "br:/main/feat@$PR" >/dev/null 2>&1
    pcm switch br:/main/feat --noinput >/dev/null 2>&1
    echo changed > Assets/Scenes/A.unity; echo new > Assets/new.txt; rm README.md
    pcm checkin --all --private -c feat >/dev/null 2>&1
    pcm switch br:/main --noinput >/dev/null 2>&1
    echo second > Assets/second.txt; pcm checkin --all --private -c second >/dev/null 2>&1
    mkdir -p Library/PackageCache/com.x@abc Library/DataStore Library/Bee Library/ScriptAssemblies Temp
    head -c 300000 /dev/urandom > Library/ArtifactDB; head -c 200000 /dev/urandom > Library/SourceAssetDB
    head -c 100000 /dev/urandom > Library/DataStore/uds.db; echo pkg > Library/PackageCache/com.x@abc/package.json
    echo dag > Library/Bee/x.dag; echo dll > Library/ScriptAssemblies/a.dll; : > Library/ArtifactDB-lock
    : > Temp/UnityLockfile; echo x > Foo.csproj
    echo private > scratch.txt   # private, not ignored: must not survive `new`
  )
  PGD="$PM/.plastic/uwt/golden"
  pstat() { pcm status "$(pwp "$1")" --controlledchanged --changed --localdeleted --localmoved --short 2>/dev/null | tr -d '\r' | grep -c . ; }
  pguid() { sed -n 2p "$1/.plastic/plastic.workspace" | tr -d '\r'; }
  registered() { pcm workspace list --format='{path}' 2>/dev/null | tr -d '\r' | grep -qixF "$(pwp "$1")"; }
  pbranch() { pcm ls / --tree="br:$1@$PR" >/dev/null 2>&1; }
  check "fixture: a Plastic workspace on /main with a clean status" bash -c "[ $(pstat "$PM") = 0 ] && [ -f '$PM/ProjectSettings/ProjectVersion.txt' ]"

  out="$(uwt doctor "$PM" 2>&1)"; rc=$?
  check "doctor exits 0 on a Plastic workspace"         [ $rc = 0 ]
  check "doctor says plastic and names the repo"        grep -q "plastic.*repo: ${PR}" <<<"$out"

  out="$(uwt seed "$PM" 2>&1)"; rc=$?
  check "seed exits 0"                                  [ $rc = 0 ]
  check "the golden is in the main workspace's .plastic" exists "$PGD.txt" "$PGD.wktree" "$PGD.selector" "$PGD/Library/ArtifactDB"
  check "golden records vcs, repo and the changeset"    bash -c "grep -qx 'vcs=plastic' '$PGD.txt' && grep -qx 'repo=$PR' '$PGD.txt' && grep -qx 'commit=3' '$PGD.txt'"
  check ".plastic, Temp and the denied Library entries are not in the golden" \
        absent "$PGD/.plastic" "$PGD/Temp" "$PGD/Foo.csproj" "$PGD/Library/Bee" "$PGD/Library/ArtifactDB-lock"
  check "the golden is invisible to cm status"          [ "$(pstat "$PM")" = 0 ]

  pcm checkout "$(pwp "$PM/README.md")" >/dev/null 2>&1
  out="$(uwt seed "$PM" --force 2>&1)"; rc=$?
  check "seed refuses a checkout (exit 2)"              [ $rc = 2 ]
  check "and says why"                                  grep -q 'pending change' <<<"$out"
  check "and keeps the previous golden"                 exists "$PGD.txt" "$PGD.wktree"
  pcm undo -r "$(pwp "$PM")" >/dev/null 2>&1

  # A local edit, and one hidden by hidden_changes.conf: both in the snapshot.
  echo edited > "$PM/Assets/Scenes/A.unity"; echo edited > "$PM/README.md"
  printf '/README.md\n' > "$PM/hidden_changes.conf"
  out="$(uwt seed "$PM" --force 2>&1)"; rc=$?
  check "seed with local and hidden edits exits 0"     [ $rc = 0 ]
  check "warning that they do not carry over"           grep -q 'local change' <<<"$out"

  cd "$PM"
  out="$(uwt new task1 --json 2>/dev/null)"; rc=$?
  PT1="$ROOT/uwtp-main-task1"
  check "new task1 exits 0"                             [ $rc = 0 ]
  check "a bare name becomes a child of the current branch" json_is 'd["value"]["branch"] == "/main/task1" and d["value"]["head"].startswith("cs:")' <<<"$out"
  check "the branch exists on the server"               pbranch /main/task1
  check "the workspace is registered with cm"           registered "$PT1"
  check "under its own identity, not the source's"      bash -c "[ '$(pguid "$PT1")' != '$(pguid "$PM")' ] && [ -n '$(pguid "$PT1")' ]"
  check "it records the main workspace"                 bash -c "[ \"\$(head -1 '$PT1/.plastic/uwt-main')\" = '$PM' ]"
  check "cm status is clean"                            [ "$(pstat "$PT1")" = 0 ]
  check "the source's local edit did not carry over"    grep -qx scene "$PT1/Assets/Scenes/A.unity"
  check "nor its hidden edit"                           grep -qx tracked "$PT1/README.md"
  check "private files from the snapshot are gone"      absent "$PT1/scratch.txt" "$PT1/Temp" "$PT1/Foo.csproj"
  check "Library hydrated, denied entries absent"       bash -c "[ -s '$PT1/Library/ArtifactDB' ] && [ -f '$PT1/Library/.uwt-hydration.txt' ] && [ ! -e '$PT1/Library/Bee' ]"
  check "the source is untouched"                       bash -c "grep -qx edited '$PM/README.md' && [ -f '$PM/scratch.txt' ]"
  rm -f "$PM/hidden_changes.conf"; pcm undo -r "$(pwp "$PM")" >/dev/null 2>&1
  uwt seed "$PM" --force >/dev/null 2>&1   # a clean golden again for what follows

  out="$(uwt new /main/feat --path "$ROOT/uwtp-feat" 2>&1)"; rc=$?
  check "new on an existing branch exits 0"             [ $rc = 0 ]
  check "with that branch's content"                    bash -c "grep -qx changed '$ROOT/uwtp-feat/Assets/Scenes/A.unity' && [ -f '$ROOT/uwtp-feat/Assets/new.txt' ] && [ ! -e '$ROOT/uwtp-feat/README.md' ] && [ ! -e '$ROOT/uwtp-feat/Assets/second.txt' ]"
  check "and a clean status"                            [ "$(pstat "$ROOT/uwtp-feat")" = 0 ]

  out="$(uwt new /main/fromlabel --base lb:L1 --path "$ROOT/uwtp-lb" 2>&1)"; rc=$?
  check "new --base lb:L1 starts the branch at the label" bash -c "[ $rc = 0 ] && [ ! -e '$ROOT/uwtp-lb/Assets/second.txt' ] && [ -f '$ROOT/uwtp-lb/README.md' ]"
  out="$(uwt new /main/fromfeat --base br:/main/feat --path "$ROOT/uwtp-bf" 2>&1)"; rc=$?
  check "new --base br:/main/feat starts at that branch's head" bash -c "[ $rc = 0 ] && [ -f '$ROOT/uwtp-bf/Assets/new.txt' ]"

  out="$(uwt new /main/bad --base cs:999 --path "$ROOT/uwtp-bad" 2>&1)"; rc=$?
  check "a base that does not exist: exit 2, nothing created" \
        bash -c "[ $rc = 2 ] && [ ! -e '$ROOT/uwtp-bad' ]"
  check "and no branch"                                 bash -c "! MSYS_NO_PATHCONV=1 cm ls / --tree='br:/main/bad@$PR' >/dev/null 2>&1"
  out="$(uwt new /main/dup --path "$ROOT/sub/uwtp-feat" 2>&1)"; rc=$?
  check "a workspace name already in use: exit 2, nothing created" bash -c "[ $rc = 2 ] && [ ! -e '$ROOT/sub/uwtp-feat' ]"
  check "and says the name is taken"                    grep -q 'already exists' <<<"$out"
  check "--init-submodules is refused as git only"      bash -c "cd '$PM' && bash '$UWT' new x --init-submodules >/dev/null 2>&1; [ \$? = 2 ]"

  # --verify: change a golden file behind matching stat data. Plain new trusts
  # the stat data, as cm does; --verify hashes and rolls back.
  f="$PGD/Assets/Scenes/A.unity"; m0="$(stat -c %Y "$f" 2>/dev/null || stat -f %m "$f")"
  printf 'SCENE\n' > "$f"; touch -d "@$m0" "$f" 2>/dev/null || touch -t "$(date -r "$m0" +%Y%m%d%H%M.%S)" "$f"
  out="$(uwt new /main/v1 --verify --path "$ROOT/uwtp-v1" --json 2>/dev/null)"; rc=$?
  check "--verify catches content changed behind matching stat data (exit 2)" [ $rc = 2 ]
  check "and rolls back: no directory, no registration, no branch" \
        bash -c "[ ! -e '$ROOT/uwtp-v1' ] && ! MSYS_NO_PATHCONV=1 cm ls / --tree='br:/main/v1@$PR' >/dev/null 2>&1"
  ! registered "$ROOT/uwtp-v1" && pass "and cm does not list it" || fail "and cm does not list it"
  uwt seed "$PM" --force >/dev/null 2>&1
  out="$(uwt new /main/v2 --verify --path "$ROOT/uwtp-v2" --json 2>/dev/null)"; rc=$?
  check "--verify on a sound golden passes"             json_is 'd["value"]["verified"] is True' <<<"$out"
  # EOL conversion rewrites text on disk: the server's hashes cannot verify it.
  printf '.txt auto\n' > "$PM/eolconversion.conf"
  out="$(uwt new /main/v3 --verify --path "$ROOT/uwtp-v3" 2>&1)"; rc=$?
  check "--verify refuses under eolconversion.conf, before creating anything" bash -c "[ $rc = 2 ] && [ ! -e '$ROOT/uwtp-v3' ]"
  check "and names the file"                            grep -q 'eolconversion.conf' <<<"$out"
  rm -f "$PM/eolconversion.conf"

  # .uwt-keep checked in on the branch: listed private paths survive, even
  # inside a private directory cm reports whole, and match without case where
  # the volume folds it. Deleted again so the counts below hold.
  (cd "$PM" && pcm branch create "br:/main/uwtkeep@$PR" >/dev/null 2>&1 && pcm switch br:/main/uwtkeep --noinput >/dev/null 2>&1 \
     && printf 'uwtkeep-out/a\nuwtkeep-case\n' > .uwt-keep && pcm add .uwt-keep >/dev/null 2>&1 && pcm checkin -c keep >/dev/null 2>&1 \
     && pcm switch br:/main --noinput >/dev/null 2>&1 && [ ! -e .uwt-keep ] \
     && mkdir -p uwtkeep-out/a UwtKeep-Case && echo b > uwtkeep-out/a/b.bin && echo c > uwtkeep-out/c.txt && echo x > UwtKeep-Case/x) \
    && uwt seed "$PM" --force >/dev/null 2>&1 || { echo "fixture: plastic .uwt-keep setup failed"; exit 2; }
  : > "$ROOT/uwtCaseProbe"; [ -e "$ROOT/UWTCASEPROBE" ] && folds=1 || folds=0; rm -f "$ROOT/uwtCaseProbe"
  PK="$ROOT/uwtp-keep"
  out="$(uwt new /main/uwtkeep --path "$PK" --json 2>/dev/null)"; rc=$?
  check ".uwt-keep: new exits 0"                        [ $rc = 0 ]
  check ".uwt-keep: a listed private path survives with what is below it" exists "$PK/uwtkeep-out/a/b.bin"
  check ".uwt-keep: an unlisted file beside it, and other private files, are cleaned" absent "$PK/uwtkeep-out/c.txt" "$PK/scratch.txt"
  if [ $folds = 1 ]; then
    check ".uwt-keep: matches without case on a volume that folds it" exists "$PK/UwtKeep-Case/x"
    check ".uwt-keep: --json lists the kept paths"      json_is "d['value']['kept']==['uwtkeep-out/a','uwtkeep-case']" <<<"$out"
  else
    check ".uwt-keep: matches case exactly on a case-sensitive volume" absent "$PK/UwtKeep-Case"
    check ".uwt-keep: --json lists the kept paths"      json_is "d['value']['kept']==['uwtkeep-out/a']" <<<"$out"
  fi
  check ".uwt-keep: cm status is clean"                 [ "$(pstat "$PK")" = 0 ]
  pcm workspace delete "$(pwp "$PK")" >/dev/null 2>&1; rm -rf "$PK" "$PM/uwtkeep-out" "$PM/UwtKeep-Case"
  uwt seed "$PM" --force >/dev/null 2>&1 || { echo "fixture: plastic re-seed after .uwt-keep failed"; exit 2; }

  # A workspace made by hand finds the golden through the repo's workspaces.
  pcm workspace create uwtp-hand "$(pwp "$ROOT/uwtp-hand")" "$PR" >/dev/null 2>&1
  pcm update "$(pwp "$ROOT/uwtp-hand")" >/dev/null 2>&1
  out="$(uwt hydrate "$ROOT/uwtp-hand" 2>&1)"; rc=$?
  check "hydrate in a hand-made workspace finds the golden" bash -c "[ $rc = 0 ] && [ -s '$ROOT/uwtp-hand/Library/ArtifactDB' ]"

  out="$(cd "$PT1" && uwt list --json 2>/dev/null)"; rc=$?
  check "list --json from a created workspace exits 0"  [ $rc = 0 ]
  check "it shows main first and every workspace of the repo" \
        json_is 'd["value"][0]["main"] and len(d["value"]) == 7 and any(w["branch"] == "/main/task1" and w["library"] == "uwt" for w in d["value"])' <<<"$out"

  out="$(uwt measure --json 2>/dev/null)"; rc=$?
  check "measure covers the workspaces and the golden"  json_is 'any(t["name"]=="golden" for t in d["value"]["trees"]) and len(d["value"]["trees"]) == 8' <<<"$out"

  # The same repository under another server spec is the same repository. The
  # local server also answers as localhost:8084, where it is set up that way.
  if [ "$PS" = local ] && [ "$(pcm repository list localhost:8084 --format='{repguid}' 2>/dev/null | tr -d '\r' | sort)" = "$(pcm repository list local --format='{repguid}' 2>/dev/null | tr -d '\r' | sort)" ]; then
    pcm workspace create uwtp-alias "$(pwp "$ROOT/uwtp-alias")" "${PR%@*}@localhost:8084" >/dev/null 2>&1
    out="$(cd "$PM" && uwt list --json 2>/dev/null)"
    check "list counts a workspace that names the server differently" json_is 'len(d["value"]) == 8' <<<"$out"
    pcm workspace delete "$(pwp "$ROOT/uwtp-alias")" >/dev/null 2>&1; rm -rf "$ROOT/uwtp-alias"
  else
    skip "server alias (needs the local server reachable as localhost:8084)"
  fi

  uwt remove "$PM" >/dev/null 2>&1; rc=$?
  check "remove refuses the main workspace (exit 2)"    bash -c "[ $rc = 2 ] && [ -d '$PM/.plastic' ]"
  echo p > "$ROOT/uwtp-feat/private.txt"
  uwt remove "$ROOT/uwtp-feat" >/dev/null 2>&1; rc=$?
  check "remove refuses a private file without --force" bash -c "[ $rc = 2 ] && [ -d '$ROOT/uwtp-feat' ]"
  pcm checkout "$(pwp "$PT1/Assets/Scenes/A.unity")" >/dev/null 2>&1
  uwt remove "$PT1" >/dev/null 2>&1; rc=$?
  check "remove refuses a checkout without --force"     bash -c "[ $rc = 2 ] && [ -d '$PT1' ]"
  out="$(uwt remove "$PT1" --force --json 2>/dev/null)"; rc=$?
  check "remove --force undoes the checkout and removes" bash -c "[ $rc = 0 ] && [ ! -e '$PT1' ]"
  ! registered "$PT1" && pass "the workspace is unregistered" || fail "the workspace is unregistered"
  check "the branch is kept"                            pbranch /main/task1
  check "remove --json names the branch"                json_is 'd["value"]["branch"] == "/main/task1" and d["value"]["branch_deleted"] is False' <<<"$out"
  # --delete-branch: only a branch with no changesets that no other workspace is on.
  uwt new /main/del1 --path "$ROOT/uwtp-del1" >/dev/null 2>&1
  out="$(uwt remove "$ROOT/uwtp-del1" --delete-branch --json 2>/dev/null)"; rc=$?
  check "remove --delete-branch deletes a branch with no changesets" bash -c "[ $rc = 0 ] && ! MSYS_NO_PATHCONV=1 cm ls / --tree='br:/main/del1@$PR' >/dev/null 2>&1"
  check "and says so in --json"                         json_is 'd["value"]["branch_deleted"] is True' <<<"$out"
  out="$(uwt remove "$ROOT/uwtp-feat" --force --delete-branch 2>&1)"; rc=$?
  check "it keeps a branch with changesets, and still removes" bash -c "[ $rc = 0 ] && [ ! -e '$ROOT/uwtp-feat' ]"
  check "the branch with changesets is still there"     pbranch /main/feat
  check "and says why"                                  grep -q 'changeset' <<<"$out"
  uwt new /main/shared --path "$ROOT/uwtp-sh1" >/dev/null 2>&1; uwt new /main/shared --path "$ROOT/uwtp-sh2" >/dev/null 2>&1
  out="$(uwt remove "$ROOT/uwtp-sh1" --delete-branch 2>&1)"; rc=$?
  check "it keeps a branch another workspace is on"     bash -c "[ $rc = 0 ] && [ ! -e '$ROOT/uwtp-sh1' ] && [ -d '$ROOT/uwtp-sh2' ]"
  check "the shared branch is still there"              pbranch /main/shared
  check "and says which workspace"                      grep -q 'uwtp-sh2' <<<"$out"
  check "the main workspace is untouched"               bash -c "[ -d '$PM/.plastic' ] && [ \"$(pstat "$PM")\" = 0 ]"

  # A partial (Gluon) workspace: its wktree describes a subset.
  pcm workspace create uwtp-part "$(pwp "$ROOT/uwtp-part")" "$PR" >/dev/null 2>&1
  (cd "$ROOT/uwtp-part" && pcm partial configure +/ProjectSettings +/Assets >/dev/null 2>&1 \
     && mkdir -p Library && head -c 1000 /dev/urandom > Library/ArtifactDB)
  out="$(uwt seed "$ROOT/uwtp-part" 2>&1)"; rc=$?
  check "seed refuses a partial (Gluon) workspace"      [ $rc = 2 ]
  check "and says it is partial"                        grep -q 'partial' <<<"$out"

  # A project in a subdirectory of its workspace: the golden is that
  # directory, and cm writes what lies outside it.
  PR2="${PP}uwt-test-$$-sub@$PS"; PS2="$ROOT/uwtp-mono"
  pcm repository create "$PR2" >/dev/null 2>&1
  pcm workspace create uwtp-mono "$(pwp "$PS2")" "$PR2" >/dev/null 2>&1
  (
    cd "$PS2" || exit 1
    mkdir -p game/ProjectSettings game/Assets tools
    printf 'm_EditorVersion: 6000.7.0b1\n' > game/ProjectSettings/ProjectVersion.txt
    echo a > game/Assets/a.txt; echo root > README.md; echo t > tools/t.txt
    printf '/game/Library\n' > ignore.conf
    pcm checkin --all --private -c init >/dev/null 2>&1
    mkdir -p game/Library && head -c 1000 /dev/urandom > game/Library/ArtifactDB
  )
  out="$(uwt seed "$PS2/game" 2>&1)"; rc=$?
  check "seed of a project in a subdirectory records the prefix" bash -c "[ $rc = 0 ] && grep -qx 'prefix=game' '$PS2/.plastic/uwt/golden.txt'"
  out="$(cd "$PS2/game" && uwt new sub1 --path "$ROOT/uwtp-mono-sub1" 2>&1)"; rc=$?
  check "new clones it back to the same offset"         bash -c "[ $rc = 0 ] && [ -f '$ROOT/uwtp-mono-sub1/game/Assets/a.txt' ] && [ -s '$ROOT/uwtp-mono-sub1/game/Library/ArtifactDB' ]"
  check "and cm writes the files outside it"            exists "$ROOT/uwtp-mono-sub1/README.md" "$ROOT/uwtp-mono-sub1/tools/t.txt"
  check "with a clean status"                           [ "$(pstat "$ROOT/uwtp-mono-sub1")" = 0 ]
  # Its main workspace, and the golden with it, deleted by hand.
  pcm workspace delete "$(pwp "$PS2")" >/dev/null 2>&1; rm -rf "$PS2"
  uwt remove "$ROOT/uwtp-mono-sub1" >/dev/null 2>&1; rc=$?
  check "remove takes a workspace whose main is gone"   bash -c "[ $rc = 0 ] && [ ! -e '$ROOT/uwtp-mono-sub1' ]"

  cd "$ROOT"; pl_sweep
fi

# ------------------------------------------------------------------ 13. macOS, a volume that cannot clone
group "13. macOS: a volume that cannot clone"
# cp -c succeeds on FAT by copying bytes, so the probe must not take its word.
FATM="$ROOT/fatmnt"
if [ "$(uname -s)" = Darwin ] && command -v hdiutil >/dev/null 2>&1; then
  hdiutil detach -quiet -force "$FATM" >/dev/null 2>&1; rm -rf "$ROOT/fat.dmg" "$FATM"; mkdir -p "$FATM"
  if hdiutil create -quiet -size 64m -fs MS-DOS -volname UWTFAT "$ROOT/fat.dmg" \
     && hdiutil attach -quiet -nobrowse -mountpoint "$FATM" "$ROOT/fat.dmg"; then
    FP="$FATM/proj"
    ( mkdir -p "$FP/ProjectSettings" "$FP/Assets" "$FP/Library" && cd "$FP" \
      && git init -q -b main && git config user.email t@t && git config user.name t \
      && printf 'm_EditorVersion: 6000.7.0b1\n' > ProjectSettings/ProjectVersion.txt \
      && echo a > Assets/a.txt && printf '/Library/\n' > .gitignore \
      && git add -A && git commit -qm init && head -c 300000 /dev/urandom > Library/ArtifactDB ) \
      || fail "FAT fixture setup"
    out="$(uwt doctor "$FP" 2>&1)"; rc=$?
    check "doctor on FAT exits 2"                       [ $rc = 2 ]
    check "and says the volume is not APFS"             grep -q 'not APFS' <<<"$out"
    uwt seed "$FP" >/dev/null 2>&1; rc=$?
    check "seed on FAT exits 2"                         [ $rc = 2 ]
    check "and publishes no golden"                     absent "$FP/.git/uwt/golden" "$FP/.git/uwt/golden.txt"
    cd "$ROOT"; hdiutil detach -quiet -force "$FATM" >/dev/null 2>&1
  else
    skip "could not create or mount a FAT image"
  fi
else
  skip "FAT refusal (macOS only)"
fi

# ------------------------------------------------------------------ done
printf '\n%d passed, %d failed, %d skipped   (fixtures in %s)\n' "$PASS" "$FAILN" "$SKIPN" "$ROOT"
[ "$FAILN" = 0 ]
