#!/usr/bin/env bash
#
# uwt - cheap Unity git worktrees (or Plastic workspaces) via copy-on-write.
#
# One golden snapshot of a project (working tree + Library) is taken while the
# editor is closed. Every new worktree is a block-clone of that snapshot which
# git then reconciles to the requested branch. Nothing is shared by reference:
# each worktree owns its files; only the disk blocks are shared until written.
#
# Unity Version Control (Plastic) workspaces get the same treatment: a new
# workspace is the snapshot plus a copy of the source's plastic.wktree, which
# plays the part of git's index, and `cm` reconciles it.
#
# Platforms: Windows (Git Bash, ReFS / Dev Drive on 24H2+), macOS (APFS),
# Linux (btrfs, XFS reflink=1, ZFS 2.2+). Nothing else: on a filesystem that
# cannot block-clone this tool has no value, so it refuses instead of copying.
#
# Dependencies: bash, git, coreutils. Windows adds robocopy + fsutil (in-box).
# Plastic workspaces need `cm` on PATH. `measure` needs PowerShell on Windows
# and python3 elsewhere.
#
# Exit codes: 0 ok | 2 failure | 3 refused by a safety interlock

set -uo pipefail

EXIT_OK=0; EXIT_FAIL=2; EXIT_REFUSED=3

case "$(uname -s)" in
  Darwin)               OS=darwin ;;
  Linux)                OS=linux ;;
  # Every MSYS2 environment names itself here: MINGW64_NT-10.0, UCRT64_NT-10.0
  # (Git for Windows' default since it moved to UCRT), CLANGARM64_NT-10.0, ...
  *_NT*)                OS=windows ;;
  *)                    OS=unknown ;;
esac

# Library entries that never travel between worktrees. Everything else in
# Library/ is cloned - the same thing that happens when a project directory is
# copied or moved, which Unity supports. The deny list is the set whose worst
# failure is not "Unity rebuilds it" but "a build silently uses another
# worktree's state": build-system caches keyed by absolute path, compiled
# output of THIS branch's scripts, and indexes derived from the artifact DB.
# They are also all cheap to rebuild, so denying them costs almost nothing.
# (Bee was measured directly: grafting it ships the donor's compiled output.)
# PackageManager is not on it: without its install.db, UPM 9.36+ (6000.7,
# 7000.0) reinstalls every package and PackageCache stops being shared. The
# absolute paths it holds are checked by the editor and re-resolved on open.
# VP holds Multiplayer Play Mode's virtual players: nested projects whose
# Assets and ProjectSettings link to the checkout that made them, each with a
# Library of its own. Unity recreates them when a player is activated.
LIBRARY_DENY="Bee BurstCache BuildCache ScriptAssemblies Search TempArtifacts VP"

# Files that identify or lock a running editor. Copying them cross-wires two
# editors or trips LMDB's reader table. Stripped after every Library clone.
strip_never() { # strip_never <library-dir>
  [ -d "$1" ] || return 0
  find "$1" -type f \( -name '*-lock' -o -name '*.pid' -o -name 'uds.lock' -o -name '*.index-lock' \
      -o -name EditorInstance.json -o -name ProtocolInstance.json \) -delete 2>/dev/null
  rm -rf "$1/Pipeline"
}

# Top-level entries of the project that are never part of a snapshot: per-
# machine state, editor scratch, IDE files, the .csproj/.sln Unity
# regenerates per checkout (they embed absolute paths), and the port and eval
# token a running editor's pipeline server writes at the project root (a
# copy would point a worktree's tools at the source's editor and keep a live
# credential in the golden).
TREE_EXCLUDE=".git .plastic Library Temp Logs obj UserSettings Build Builds ProfilerCaptures .vs .idea .vscode"
TREE_EXCLUDE_GLOBS="*.csproj *.sln *.user .unity-pipeline-*"

# ------------------------------------------------------------------ output
C0=''; CR=''; CG=''; CY=''; CC=''
if [ -t 1 ]; then C0=$'\033[0m'; CR=$'\033[31m'; CG=$'\033[32m'; CY=$'\033[33m'; CC=$'\033[36m'; fi
say()  { printf '%s\n' "$*"; }
head_(){ printf '%s%s%s\n' "$CC" "$*" "$C0"; }
good() { printf '  %s+%s %s\n' "$CG" "$C0" "$*"; }
warn() { printf '  %s!%s %s\n' "$CY" "$C0" "$*"; }
fail() { printf '  %sx%s %s\n' "$CR" "$C0" "$*"; }
die()  { fail "$*"; json_fail $EXIT_FAIL "$*"; exit $EXIT_FAIL; }
refuse(){ fail "$*"; json_fail $EXIT_REFUSED "$*"; exit $EXIT_REFUSED; }

# --json (list, new, hydrate, remove, measure): the human output above moves to
# stderr and fd 3 carries exactly one JSON record, success or failure, for
# agent callers. REASON, set for the one call (REASON=x die ...), gives a
# failure a name a script can branch on.
JSON=0; REASON=""
json_str() {
  local s="$1"
  s="${s//\\/\\\\}"; s="${s//\"/\\\"}"; s="${s//$'\n'/\\n}"; s="${s//$'\r'/\\r}"; s="${s//$'\t'/\\t}"
  printf '"%s"' "$s"
}
json_ok()   { [ "$JSON" = 1 ] && printf '{"status":"ok","command":"%s","value":%s}\n' "$1" "$2" >&3; return 0; }
json_fail() { [ "$JSON" = 1 ] && printf '{"status":"error","exit":%s,%s"message":%s}\n' "$1" "${REASON:+\"reason\":\"$REASON\",}" "$(json_str "$2")" >&3; return 0; }
now()  { date +%s; }
stamp(){ date -u +%Y-%m-%dT%H:%M:%SZ; }

# ------------------------------------------------------------------ paths
wpath() { if [ "$OS" = windows ]; then cygpath -w "$1"; else printf '%s' "$1"; fi; }

# The skill folder holding this script, wherever an agent installed it
# (.claude/skills/, .agents/skills/, ...): the parent of scripts/.
skill_dir() {
  local d; d="$(dirname "$1")"
  [ "$(basename "$d")" = scripts ] && d="$(dirname "$d")"
  wpath "$d"
}

# Absolute path against the CALLER's directory, for a path that may not exist
# yet (its parent must). Accepts C:\ style on Windows.
abs_path() {
  local p="$1"
  case "$OS:$p" in windows:[A-Za-z]:*) p="$(cygpath -u "$p")" ;; esac
  case "$p" in /*) ;; *) p="$PWD/$p" ;; esac
  local d; d="$(cd "$(dirname "$p")" 2>/dev/null && pwd)" || { printf '%s' "$p"; return; }
  printf '%s/%s' "$d" "$(basename "$p")"
}

# ------------------------------------------------------------------ vcs
# A project is versioned by git or by Plastic (Unity Version Control). The
# nearest metadata directory above it decides: .git, or .plastic holding a
# plastic.workspace. Everything below that differs between the two goes
# through vcs_of; cloning, the Library and the interlock do not care.
vcs_of() { # vcs_of <dir> -> git | plastic; exit 1 if neither
  local d; d="$(cd "$1" 2>/dev/null && pwd)" || return 1
  while :; do
    [ -f "$d/.plastic/plastic.workspace" ] && { echo plastic; return 0; }
    [ -e "$d/.git" ] && { echo git; return 0; }
    [ "$d" = "$(dirname "$d")" ] && return 1
    d="$(dirname "$d")"
  done
}
# Root of the worktree or workspace containing <dir>.
wk_top() {
  case "$(vcs_of "$1")" in
    git)     git -C "$1" rev-parse --path-format=absolute --show-toplevel 2>/dev/null ;;
    plastic) local d; d="$(cd "$1" && pwd)"
             while [ ! -f "$d/.plastic/plastic.workspace" ]; do d="$(dirname "$d")"; done
             printf '%s' "$d" ;;
    *)       return 1 ;;
  esac
}

# cm takes Windows paths and spec arguments like br:/main/x, which Git Bash
# would otherwise rewrite into C:/Program Files/Git/main/x.
cm_() { if [ "$OS" = windows ]; then MSYS_NO_PATHCONV=1 MSYS2_ARG_CONV_EXCL='*' cm "$@"; else cm "$@"; fi; }
# `cm status` of <workspace> as "CODE<tab>path" lines, path in this shell's
# form. CODE is cm's machine-readable status: CO checked out, AD added, DE
# deleted, MV moved, CH changed, LD/LM locally deleted/moved, HC hidden
# changed (as CH+HC), PR private, IG ignored. The remaining arguments are cm's
# search types (--controlledchanged, --private, ...).
pl_status() { # pl_status <workspace> <search-type...>
  local wk="$1"; shift
  cm_ status "$(wpath "$wk")" "$@" --machinereadable --fieldseparator='|' 2>/dev/null | tr -d '\r' \
    | awk -F'|' '$1 != "STATUS" && NF >= 4 {
        p = $0; sub(/^[^|]*\|/, "", p); sub(/\|[^|]*\|[^|]*$/, "", p)
        if (p ~ /^[A-Za-z]:\\/) { p = "/" tolower(substr(p, 1, 1)) substr(p, 3); gsub(/\\/, "/", p) }
        print $1 "\t" p }'
}
# Pending work that cannot be carried or discarded silently: checkouts (and
# the locks they may hold), adds, deletes, moves, merges in progress.
pl_pending() { pl_status "$1" --controlledchanged; }
# Local changes cm can put back: edited, deleted or moved without a checkout,
# including edits hidden by hidden_changes.conf.
pl_local()   { pl_status "$1" --changed --localdeleted --localmoved --hiddenchanged | grep -v '^PR'; }
pl_header()  { cm_ status "$(wpath "$1")" --header --machinereadable --fieldseparator='|' 2>/dev/null | tr -d '\r' | grep -m1 '^STATUS|'; }
pl_head()    { pl_header "$1" | cut -d'|' -f2; }                              # loaded changeset number
pl_repo()    { pl_header "$1" | awk -F'|' '{ print $3 "@" $4 }'; }             # repo@server
pl_branch()  { cm_ wi "$(wpath "$1")" 2>/dev/null | tr -d '\r' | sed -n 's/^Branch \(\/[^@]*\)@.*/\1/p' | head -1; }
pl_type()    { cm_ gwp "$(wpath "$1")" --format='{type} {dynamic}' --extended 2>/dev/null | tr -d '\r'; }
pl_exists()  { cm_ ls / --tree="$1" >/dev/null 2>&1; }                      # pl_exists <spec@repo>
# A repo spec names a repository but is not its identity: one server answers
# as `local` and as `localhost:8084`. The GUID is. Same spec is the fast path;
# a different repo name is a different repo; otherwise ask each server.
pl_repo_guid() { # pl_repo_guid <repo@server>
  cm_ repository list "${1#*@}" --format='{repname}|{repguid}' 2>/dev/null | tr -d '\r' \
    | awk -F'|' -v n="${1%%@*}" '$1 == n { print $2; exit }'
}
pl_same_repo() { # pl_same_repo <repo@server> <repo@server>
  [ "$1" = "$2" ] && return 0
  [ "${1%%@*}" = "${2%%@*}" ] || return 1
  local g; g="$(pl_repo_guid "$1")"; [ -n "$g" ] && [ "$g" = "$(pl_repo_guid "$2")" ]
}
# Every workspace on this machine of the repo <main> is on, main first.
pl_workspaces() { # pl_workspaces <main>
  local m="$1" repo p; repo="$(pl_repo "$m")"; printf '%s\n' "$m"
  cm_ workspace list --format='{path}' 2>/dev/null | tr -d '\r' | while IFS= read -r p; do
    [ "$OS" = windows ] && p="$(cygpath -u "$p")"
    [ -d "$p" ] || continue; p="$(cd "$p" && pwd)"
    [ "$p" != "$m" ] && pl_same_repo "$(pl_repo "$p")" "$repo" && printf '%s\n' "$p"
  done
}
# Where Plastic's EOL conversion is configured, if anywhere: the workspace
# root, the snapshot's, or the user's config dir (global config is cached
# there too). It rewrites text files on disk, so they no longer hash to the
# server's content.
pl_eol_conf() { # pl_eol_conf <workspace> [<golden>] -> path; exit 1 if none
  local f d
  for f in "$1/eolconversion.conf" ${2:+"$2/eolconversion.conf"}; do [ -f "$f" ] && { printf '%s' "$f"; return 0; }; done
  case "$OS" in windows) d="${LOCALAPPDATA:+$(cygpath -u "$LOCALAPPDATA")/plastic4}" ;; *) d="$HOME/.plastic4" ;; esac
  [ -n "$d" ] && [ -d "$d" ] || return 1
  f="$(find "$d" -maxdepth 3 -name eolconversion.conf -print -quit 2>/dev/null)"
  [ -n "$f" ] && printf '%s' "$f"
}
# Unsupported workspace kinds, as a reason; nothing printed means supported.
# A partial (Gluon) workspace loads a subset whose plastic.wktree describes a
# different file set from a full one; a dynamic one is a virtual filesystem.
pl_unsupported() {
  case "$(pl_type "$1")" in
    partial*)    echo "a partial (Gluon) workspace" ;;
    *dynamic*)   echo "a dynamic workspace" ;;
    "")          echo "not a workspace cm recognises (is cm on PATH and the server reachable?)" ;;
  esac
}

# The Unity project containing <path> (default: cwd): the path itself, the
# root of the worktree it is inside, or - for a project that lives in a
# subdirectory of its repo - that subdirectory as recorded by the golden.
# Callers capture its stdout, so its refusals go to stderr or they are lost.
project_root() {
  local p; p="$(cd "${1:-$PWD}" 2>/dev/null && pwd)" || die "no such directory: $1" >&2
  [ -f "$p/ProjectSettings/ProjectVersion.txt" ] && { printf '%s' "$p"; return; }
  local top; top="$(wk_top "$p")"
  [ -n "$top" ] && [ -f "$top/ProjectSettings/ProjectVersion.txt" ] && { printf '%s' "$top"; return; }
  if [ -n "$top" ]; then
    local pre; pre="$(golden_field "$(golden_dir "$top")" prefix)"
    [ -n "$pre" ] && [ -f "$top/$pre/ProjectSettings/ProjectVersion.txt" ] && { printf '%s/%s' "$top" "$pre"; return; }
  fi
  die "not a Unity project (no ProjectSettings/ProjectVersion.txt): $p" >&2
}
# Where the project sits inside its worktree: "" at the root, or e.g. "game"
# for a monorepo. The golden mirrors the project directory only, so every
# clone of it has to land at the same offset in the new worktree.
project_prefix() {
  case "$(vcs_of "$1")" in
    plastic) local p top; p="$(cd "$1" && pwd)"; top="$(wk_top "$p")"; [ "$p" = "$top" ] || printf '%s' "${p#"$top"/}" ;;
    *)       local s; s="$(git -C "$1" rev-parse --show-prefix 2>/dev/null)"; printf '%s' "${s%/}" ;;
  esac
}

# The main worktree is the one whose metadata directory holds the golden. For
# git that is the repo's common .git dir. Plastic workspaces are independent,
# so the one that was seeded is main: every workspace uwt creates records it
# in .plastic/uwt-main, and one made by hand finds it by looking for a golden
# among the repo's workspaces. With none anywhere, a workspace is its own main.
common_dir() {
  case "$(vcs_of "$1")" in
    plastic) local m; m="$(main_worktree "$1")" || return 1; printf '%s/.plastic' "$m" ;;
    *)       git -C "$1" rev-parse --path-format=absolute --git-common-dir 2>/dev/null ;;
  esac
}
main_worktree() {
  case "$(vcs_of "$1")" in
    plastic) local top m=""; top="$(wk_top "$1")" || return 1
             [ -f "$top/.plastic/uwt-main" ] && m="$(head -1 "$top/.plastic/uwt-main")"
             if [ -n "$m" ] && [ -f "$m/.plastic/plastic.workspace" ]; then printf '%s' "$m"; return; fi
             if [ ! -f "$top/.plastic/uwt/golden.txt" ] && [ -z "${UWT_CACHE_ROOT:-}" ]; then
               while IFS= read -r m; do
                 [ -f "$m/.plastic/uwt/golden.txt" ] && { printf '%s' "$m"; return; }
               done < <(pl_workspaces "$top")
             fi
             printf '%s' "$top" ;;
    git)     local c; c="$(common_dir "$1")" || return 1
             case "$(basename "$c")" in .git) dirname "$c" ;; *) printf '%s' "$c" ;; esac ;;
    *)       return 1 ;;
  esac
}
# Worktrees of this repo that sit inside the project <proj>, one path relative
# to it per line. Agent tools put them there (Claude Code's default is
# .claude/worktrees/<name>). A snapshot would hold each one, Library and all,
# and every new worktree would keep the copy: git clean leaves nested
# checkouts alone. Matched with -ef, since git prints its own spelling.
nested_worktrees() { # nested_worktrees <proj>
  local wt d rel
  while IFS= read -r wt; do
    [ -d "$wt" ] && ! [ "$wt" -ef "$1" ] || continue
    d="$wt"; rel=""
    while :; do
      rel="${d##*/}${rel:+/$rel}"; d="$(dirname "$d")"
      [ "$d" -ef "$1" ] && { printf '%s\n' "$rel"; break; }
      [ "$d" = "$(dirname "$d")" ] && break
    done
  done < <(git -C "$1" worktree list --porcelain 2>/dev/null | sed -n 's/^worktree //p')
}
# The golden lives inside the main worktree's metadata dir by default (.git
# or .plastic): same volume as the main checkout, ignored by the VCS, gone
# when the checkout is. The checkout seed runs in, the golden and the worktrees
# share one volume, so to put worktrees on another volume set UWT_CACHE_ROOT
# there and seed from a checkout there. One UWT_CACHE_ROOT per repo.
cache_root()    { if [ -n "${UWT_CACHE_ROOT:-}" ]; then abs_path "$UWT_CACHE_ROOT"; else printf '%s/uwt' "$(common_dir "$1")"; fi; }
XVOL_HINT="seed from a checkout on the cache root's volume, or set UWT_CACHE_ROOT to a directory on this project's volume"
# <cache root>/golden is the snapshot itself; golden.txt and the VCS state
# (golden.index for git, golden.wktree + golden.selector for Plastic) sit
# beside it so the snapshot can be cloned whole. golden.txt is written last,
# so its presence means "published".
golden_dir()    { printf '%s/golden' "$(cache_root "$1")"; }
golden_side()   { case "$(golden_field "$1" vcs)" in plastic) echo "wktree selector" ;; *) echo index ;; esac; }
golden_ok()     { [ -f "$1.txt" ] && [ -d "$1/Library" ] || return 1
                  local s; for s in $(golden_side "$1"); do [ -f "$1.$s" ] || return 1; done; }

unity_version() {
  local f="$1/ProjectSettings/ProjectVersion.txt"
  [ -f "$f" ] || { printf 'unknown'; return; }
  { grep -m1 'm_EditorVersionWithRevision:' "$f" || grep -m1 'm_EditorVersion:' "$f"; } 2>/dev/null \
    | sed 's/^[^:]*:[[:space:]]*//' | tr -d '\r'
}
golden_field() { grep -m1 "^$2=" "$1.txt" 2>/dev/null | cut -d= -f2-; }

# The active build target a Library opens on, e.g. "Android"; nothing when it
# cannot be read. It travels with the golden on purpose (no platform switch on
# first open), so a golden seeded on one platform costs a switch in every
# worktree that builds for another. Library/EditorUserBuildSettings.asset is a
# binary serialized file whose layout moves between Unity versions, so this
# anchors on the one stable landmark: the active and selected platform group
# names, two strings in a row ("Standalone", "Android", ...). Before them sit
# the two group ints, and before those the active target; since Unity 6 it is
# the active target, a 16-byte platform GUID and the selected target. Anything
# that does not fit that shape exactly prints nothing.
build_target() { # build_target <Library>
  local f="$1/EditorUserBuildSettings.asset"; [ -f "$f" ] || return 0
  od -An -v -tu1 "$f" 2>/dev/null | awk '
    { for (i = 1; i <= NF; i++) b[n++] = $i + 0 }
    function le(o) { return b[o] + 256 * (b[o+1] + 256 * (b[o+2] + 256 * b[o+3])) }
    function be(o) { return b[o+3] + 256 * (b[o+2] + 256 * (b[o+1] + 256 * b[o])) }
    # A length-prefixed name of letters, digits and spaces at o: its padded size, else 0.
    function name(o,   l, j, c) {
      if (o + 4 > n) return 0
      l = le(o); if (l < 2 || l > 40 || o + 4 + l > n) return 0
      for (j = 0; j < l; j++) { c = b[o+4+j]; if (!(c == 32 || (c >= 48 && c <= 57) || (c >= 65 && c <= 90) || (c >= 97 && c <= 122))) return 0 }
      return 4 + l + (4 - l % 4) % 4
    }
    END {
      if (n < 64 || be(8) < 22) exit            # format 22+: Unity 2020.1 and later
      split("2 macOS 5 Windows32 9 iOS 13 Android 19 Windows 20 WebGL 21 UWP 24 Linux 25 XboxOne 31 PS4 37 tvOS 38 Switch 41 LinuxHeadlessSimulation 42 XboxSeries 43 GameCoreXboxOne 44 PS5 45 EmbeddedLinux 46 QNX 47 visionOS 48 Switch2", m, " ")
      for (i = 1; i in m; i += 2) T[m[i]] = m[i+1]
      for (i = 48; b[i] >= 48 && b[i] <= 57; i++) major = major * 10 + b[i] - 48   # "6000.4.0f1"
      for (p = be(36) + 20; p + 8 < n; p += 4) {
        s = name(p); if (!s || !name(p + s)) continue
        if (le(p - 4) > 63 || le(p - 8) > 63 || !(le(p - 12) in T)) exit
        t = le(major >= 6000 ? p - 32 : p - 12); if (t in T) print T[t]
        exit
      }
    }'
}
# A path in git's form for --json: E:/x on Windows.
jpath() { if [ "$OS" = windows ]; then cygpath -m "$1"; else printf '%s' "$1"; fi; }

# Where a Library's player-build state was made. Bee records the project path
# in each player DAG's input file, and Burst records its command line in its
# cache manifest; a later build at another path rewrites neither. A path that
# is not this project means Library/ was copied in from another checkout, or
# the project moved after it built: the state the deny list keeps out of every
# worktree uwt makes, arrived some other way. Measured on 6000.3 with Burst
# 1.8: a player built on such a BurstCache ran the other checkout's Burst code.
has_build_state() { # has_build_state <project>; exit 0 iff a player was built in its Library
  local f
  for f in "$1"/Library/Bee/Player*-inputdata.json "$1"/Library/BurstCache/*/BurstCacheManifest.cm; do
    [ -f "$f" ] && return 0
  done
  return 1
}
foreign_build_state() { # foreign_build_state <project> -> "<Library entry> <path>" per foreign origin
  local proj="$1" lib="$1/Library" entry path
  has_build_state "$proj" || return 0
  { LC_ALL=C grep -ahoE '"EditorToLinkerData":"[^"]+"' "$lib"/Bee/Player*-inputdata.json 2>/dev/null
    LC_ALL=C grep -ahoE -- '--temp-folder=[^[:cntrl:]]+' "$lib"/BurstCache/*/BurstCacheManifest.cm 2>/dev/null
  } | LC_ALL=C awk '
    # Forward slashes, none doubled or trailing.
    function clean(p) { gsub(/\\/, "/", p); gsub(/\/+/, "/", p); sub(/\/$/, "", p); return p }
    /^"EditorToLinkerData":"/ {
      e = "Bee"; p = $0; sub(/^"EditorToLinkerData":"/, "", p); sub(/"$/, "", p)
      if (p ~ /\\u/) next               # an escaped path this cannot compare: say nothing
      p = clean(p); sub(/\/Library\/Bee\/.*$/, "", p)
    }
    /^--temp-folder=/ { e = "BurstCache"; p = clean(substr($0, 15)); sub(/\/Temp\/Burst$/, "", p) }
    { if (p == "" || seen[e " " p]++) next; print e, p }' \
  | while IFS=' ' read -r entry path; do
      # The same directory, however it is spelled: a symlinked /var, a Windows
      # short name, another case. A path that no longer exists is not this one.
      [ "$path" -ef "$proj" ] || printf '%s %s\n' "$entry" "$path"
    done
}
warn_foreign_build_state() { # warn_foreign_build_state <"entry path" lines>
  local line
  while IFS= read -r line; do
    [ -n "$line" ] && warn "Library/${line%% *} holds player-build state made in another checkout: ${line#* }"
  done <<<"$1"
  say "    Unity does not notice. With Burst 1.8, a player built on a copied BurstCache ran the other checkout's Burst code."
  say "    With the editor closed, delete Library/Bee, BurstCache, BuildCache and ScriptAssemblies here; Unity rebuilds them."
}
foreign_json() { # foreign_json <"entry path" lines> -> JSON array
  local line out=""
  while IFS= read -r line; do
    [ -n "$line" ] && out="$out${out:+,}{\"entry\":\"${line%% *}\",\"from\":$(json_str "${line#* }")}"
  done <<<"$1"
  printf '[%s]' "$out"
}

fs_type() {
  case "$OS" in
    windows) df -T "$1" 2>/dev/null | awk 'NR==2{print $2}' ;;   # Git Bash df knows refs/ntfs; fsutil needs admin
    darwin)  diskutil info "$(df -P "$1" | awk 'NR==2{print $1}')" 2>/dev/null \
               | awk -F: '/Type \(Bundle\)/{gsub(/ /,"",$2); print $2}' | head -1 ;;
    *)       findmnt -n -o FSTYPE --target "$1" 2>/dev/null | head -1 || stat -f -c %T "$1" 2>/dev/null ;;
  esac
}
same_volume() { [ "$(df -P "$1" | awk 'NR==2{print $1}')" = "$(df -P "$2" | awk 'NR==2{print $1}')" ]; }
file_count()  { find "$1" -type f 2>/dev/null | wc -l | tr -d ' '; }
# Length of the longest file path under <dir>, relative to it. Recorded at seed
# so `new` can tell, before it writes anything, whether a root breaks MAX_PATH.
longest_path() { (cd "$1" && find . -type f 2>/dev/null) | awk '{ l = length($0) - 2; if (l > m) m = l } END { print m + 0 }'; }
# Windows only: exit 0 iff LongPathsEnabled=1.
long_paths_on() {
  [ "$(MSYS_NO_PATHCONV=1 reg query 'HKLM\SYSTEM\CurrentControlSet\Control\FileSystem' /v LongPathsEnabled 2>/dev/null | grep -oE '0x[0-9]+$')" = 0x1 ]
}

# Does <dir>'s volume fold case? Asked of the volume, not the OS: APFS and
# NTFS/ReFS usually do, but both can be formatted or flagged case-sensitive.
case_insensitive() { # case_insensitive <dir>; exit 0 iff it folds case
  local p rc=1; p="$(mktemp -d "$1/.uwt-case-XXXXXX" 2>/dev/null)" || return 1
  : > "$p/uwtCase"; [ -e "$p/UWTCASE" ] && rc=0
  rm -rf "$p"; return $rc
}
# Paths in <ref>'s tree that land on one name on a case-folding volume, files
# and the directories above them alike (Assets/x and assets/y collide at the
# directory). git writes one over the other and the tree never verifies, so
# `new` refuses up front with the names instead. ASCII folding only. With "-"
# the paths come from stdin, one per line (how Plastic trees are checked).
case_collisions() { # case_collisions <repo> <ref> | case_collisions - -> "a <-> b" lines
  { if [ "$1" = - ]; then cat; else git -C "$1" -c core.quotePath=false ls-tree -r -z --name-only --full-tree "$2" 2>/dev/null | tr '\0' '\n'; fi; } \
    | awk '{ n = split($0, part, "/"); p = ""
             for (i = 1; i <= n; i++) {
               p = (i == 1) ? part[1] : p "/" part[i]; k = tolower(p)
               if (!(k in seen)) seen[k] = p
               else if (seen[k] != p && !(k in told)) { told[k] = 1; print seen[k] " <-> " p } } }'
}

# ------------------------------------------------------------------ copy-on-write
# Clone a directory tree. Every platform's native copy will block-clone when
# the filesystem allows it: robocopy (Windows 24H2+ on ReFS), cp -c (APFS),
# cp --reflink (btrfs/XFS/ZFS). Names after <dst> are top-level entries of
# <src> to leave out, or paths below it (a/b/c); --globs also leaves out
# TREE_EXCLUDE_GLOBS, at the top level only off Windows.
cow_tree() { # cow_tree <src> <dst> [--globs] [exclude...]
  local src="$1" dst="$2"; shift 2
  local globs=""; [ "${1:-}" = --globs ] && { globs="$TREE_EXCLUDE_GLOBS"; shift; }
  local e x skip deeper
  if [ "$OS" = windows ]; then
    local xd=()
    for e in "$@"; do xd+=("$(wpath "$src/$e")"); done
    local log; log="$(mktemp)"
    # /E all subdirs (empty too), /COPY:DAT + /DCOPY:T keep timestamps - the
    # warm-index trick below needs file mtimes intact. /MT:8 still block-clones
    # (verified by refcount) and is ~3x faster on a 24k-file Library. /XJ never
    # follows junctions. /NC /BYTES /FP log each file as size and source path,
    # for clone_check. MSYS_NO_PATHCONV stops Git Bash rewriting /E as a path.
    # shellcheck disable=SC2086
    MSYS_NO_PATHCONV=1 MSYS2_ARG_CONV_EXCL='*' \
    robocopy "$(wpath "$src")" "$(wpath "$dst")" /E /COPY:DAT /DCOPY:T /MT:8 /XJ /R:0 /W:0 /NDL /NJH /NJS /NP /NC /BYTES /FP \
      ${globs:+/XF $globs} ${xd[@]+/XD "${xd[@]}"} >"$log" 2>&1
    local rc=$?
    if [ $rc -ge 8 ]; then
      fail "robocopy failed (rc=$rc):"; { grep -a ERROR "$log" || tail -5 "$log"; } | tail -5 | sed 's/^/    /'
      rm -f "$log"; return 1
    fi
    clone_check "$src" "$dst" "$log" || { rm -f "$log"; return 1; }
    rm -f "$log"; return 0
  fi
  mkdir -p "$dst" || return 1
  for e in "$src"/* "$src"/.[!.]*; do
    # Skips a glob that matched nothing. -e follows links, so a dangling
    # symlink needs -L to count as the entry it is.
    [ -e "$e" ] || [ -L "$e" ] || continue
    local n; n="$(basename "$e")"; skip=0; deeper=()
    for x in "$@"; do
      [ "$n" = "$x" ] && skip=1
      case "$x" in "$n"/*) deeper+=("${x#"$n"/}") ;; esac
    done
    # shellcheck disable=SC2254
    for x in $globs; do case "$n" in $x) skip=1 ;; esac; done
    [ $skip = 1 ] && continue
    # Something below this entry is left out: walk into it rather than clone
    # it whole and delete afterwards, which would pay for the clone.
    if [ ${#deeper[@]} -gt 0 ] && [ -d "$e" ] && [ ! -L "$e" ]; then
      cow_tree "$e" "$dst/$n" "${deeper[@]}" || return 1
      touch -r "$e" "$dst/$n"; continue
    fi
    case "$OS" in
      darwin) cp -Rpc "$e" "$dst/" ;;
      linux)  cp -a --reflink=always "$e" "$dst/" ;;
      *)      return 1 ;;
    esac || { fail "clone failed on $n"; return 1; }
  done
}

# Reads `fsutil file queryExtentsAndRefCounts` output; exit 0 iff an extent has
# Ref > 1. Parsed as a number: a pattern on the hex digits would also accept a
# zero-padded 0x01, which is an unshared extent.
refs_shared() {
  awk '{ for (i = 1; i < NF; i++) if ($i == "Ref:") {
           h = tolower($(i + 1)); sub(/^0x/, "", h); v = 0
           for (j = 1; j <= length(h); j++) v = v * 16 + index("0123456789abcdef", substr(h, j, 1)) - 1
           if (v > 1) shared = 1 } }
       END { exit !shared }'
}

# robocopy clones a file when ReFS lets it and copies the bytes when ReFS does
# not, with the same exit code either way, so a probe that passed does not
# prove the next tree cloned. ReFS refuses a clone of a block that already has
# 8,176 references, and its dedup can spend most of those inside one file: on
# a deduplicated volume the seventh worktree of a project got whole-file
# copies of its largest Library files. A copy's extents all have Ref 1 and a
# clone's do not, so the largest files robocopy logged are checked; they are
# most of what a clone shares. Small files are left out: a file of a few
# clusters has read Ref 1 and 2 by turns under heavy writes (see measure.ps1),
# and ReFS stores the smallest inline, with no extents at all.
CLONE_CHECK_FILES=32 CLONE_CHECK_MIN=65536
clone_check() { # clone_check <src> <dst> <robocopy log>; Windows only
  local s; s="$(wpath "$1")"
  local size p rel f ext copied="" n=0
  while IFS=$'\t' read -r size p; do
    rel="${p#"$s"\\}"; [ "$rel" != "$p" ] || continue
    rel="${rel//\\//}"; f="$2/$rel"; [ -f "$f" ] || continue
    ext="$(fsutil file queryExtentsAndRefCounts "$(wpath "$f")" 2>/dev/null)"
    grep -q 'Ref:' <<<"$ext" || continue
    refs_shared <<<"$ext" || { copied="$copied${copied:+$'\n'}$rel ($(( (size + 1023) / 1024 )) KiB)"; n=$((n + 1)); }
  done < <(tr -d '\r' <"$3" | awk -F'\t' -v min="$CLONE_CHECK_MIN" \
             'NF >= 2 && $(NF-1) ~ /^ *[0-9]+$/ && $(NF-1) + 0 >= min { print $(NF-1) + 0 "\t" $NF }' \
           | sort -rn | head -n "$CLONE_CHECK_FILES")
  [ $n = 0 ] && return 0
  REASON=clone_copied
  fail "ReFS copied $n of the largest files instead of cloning them:"
  printf '%s\n' "$copied" | head -5 | sed 's/^/    /'
  say "    Most likely their blocks reached ReFS's limit of 8,176 references, which ReFS dedup on this"
  say "    volume uses up. Removing worktrees frees references; see TROUBLESHOOTING.md."
  return 1
}

# How many more clones of the golden's Library fit under that limit. Each
# clone of a file adds, to each of its blocks, as many references as the file
# has copies of that block: one, unless dedup folded repeats together. So a
# block's count R is that number times the trees holding the file, k, and the
# file has room for k * (8176 - R) / R more clones of its fullest block. Most
# blocks of a file are unique, so k is its commonest count. An estimate: a
# tree that rewrote part of the file moves both numbers.
REFS_MAX=8176
ref_headroom() { # ref_headroom <Library> -> "<clones left> <R> <file>" for the file that fills first
  local lib="$1" size f
  find "$lib" -type f -size +64k -printf '%s\t%p\n' 2>/dev/null | sort -rn | head -n "$CLONE_CHECK_FILES" \
  | while IFS=$'\t' read -r size f; do
      fsutil file queryExtentsAndRefCounts "$(wpath "$f")" 2>/dev/null | tr -d '\r' \
        | awk -v f="${f#"$lib"/}" -v max="$REFS_MAX" '
            function hex(s,   v, j) { s = tolower(s); sub(/^0x/, "", s); v = 0
              for (j = 1; j <= length(s); j++) v = v * 16 + index("0123456789abcdef", substr(s, j, 1)) - 1
              return v }
            { c = 0; r = 0
              for (i = 1; i < NF; i++) { if ($i == "Clusters:") c = hex($(i + 1)); if ($i == "Ref:") r = hex($(i + 1)) }
              if (r > 0) { w[r] += c; if (r > top) top = r } }
            END { if (!top) exit
                  for (r in w) if (w[r] > most) { most = w[r]; k = r }
                  left = int(k * (max - top) / top); if (left < 0) left = 0
                  printf "%d %d %s\n", left, top, f }'
    done | sort -n | head -1
}

# Prove that a clone into <dir> shares blocks, by doing one. A capability flag
# is not enough: robocopy on NTFS, or on ReFS before Windows 11 24H2, copies
# every byte and says nothing. Prints a reason; exit 0 iff cloning works.
cow_probe() { # cow_probe <dir>
  local d="$1" p
  p="$(mktemp -d "$d/.uwt-probe-XXXXXX" 2>/dev/null)" || { echo "cannot create files in $d"; return 1; }
  head -c 8388608 /dev/urandom > "$p/a.bin" 2>/dev/null   # 8 MiB, incompressible
  local rc=1 why
  case "$OS" in
    # cp -c succeeding proves nothing: off APFS it falls back to a byte copy.
    # Only APFS clones on macOS, so the volume type is the gate; cow_tree's
    # cp -Rpc relies on every caller having probed the destination first.
    darwin)  local t; t="$(fs_type "$d")"
             case "$t" in
               apfs|APFS) if cp -c "$p/a.bin" "$p/b.bin" 2>/dev/null; then rc=0; why="APFS clonefile"; else why="cp -c failed on APFS"; fi ;;
               *)         why="volume is ${t:-of unknown type}, not APFS (cp -c would copy bytes there, not clone)" ;;
             esac ;;
    linux)   if cp --reflink=always "$p/a.bin" "$p/b.bin" 2>/dev/null; then rc=0; why="reflink ($(fs_type "$d"))"
             else why="reflink rejected by $(fs_type "$d") (ext4 cannot; XFS needs reflink=1)"; fi ;;
    windows) mkdir -p "$p/b"
             MSYS_NO_PATHCONV=1 MSYS2_ARG_CONV_EXCL='*' robocopy "$(wpath "$p")" "$(wpath "$p/b")" a.bin /R:0 /W:0 >/dev/null 2>&1
             # A clone's extents carry Ref >= 2; a byte copy's carry Ref 1.
             if fsutil file queryExtentsAndRefCounts "$(wpath "$p/b/a.bin")" 2>/dev/null | refs_shared; then
               rc=0; why="ReFS block clone (fsutil refcount 2)"
             else why="robocopy copied bytes: $(fs_type "$d") volume, or Windows older than 11 24H2"; fi ;;
    *)       why="unsupported OS: uname -s says '$(uname -s)'" ;;
  esac
  rm -rf "$p"; echo "$why"; return $rc
}

# ------------------------------------------------------------------ interlock
# Is an editor (or its Unity 6.6+ Data Store, a separate process) using this
# project? Two layers: the pid the editor wrote down, and whether the files it
# memory-maps are still open. Only the second is unfoolable, so it is the one
# that matters; the first just gives a better message.
editor_live() { # editor_live <project> -> prints reasons; exit 0 iff live
  local proj="$1" lib="$1/Library" live=1 pid f
  if [ -f "$lib/EditorInstance.json" ]; then
    pid="$(grep -oE '"(process_id|pid)"[[:space:]]*:[[:space:]]*[0-9]+' "$lib/EditorInstance.json" | grep -oE '[0-9]+$' | head -1)"
    if [ -n "$pid" ]; then
      case "$OS" in
        windows) MSYS_NO_PATHCONV=1 tasklist /FI "PID eq $pid" /NH 2>/dev/null | grep -qi unity && { echo "    - EditorInstance.json names live Unity pid $pid"; live=0; } ;;
        *)       kill -0 "$pid" 2>/dev/null && ps -p "$pid" -o comm= 2>/dev/null | grep -qi unity && { echo "    - EditorInstance.json names live Unity pid $pid"; live=0; } ;;
      esac
    fi
  fi
  for f in Temp/UnityLockfile Library/ArtifactDB Library/SourceAssetDB Library/DataStore/uds.db; do
    [ -f "$proj/$f" ] || continue
    file_busy "$proj/$f" && { echo "    - $f is open in another process"; live=0; }
  done
  return $live
}

# Is <file> open or memory-mapped by any process? Exit 0 iff so.
#   windows  Unity opens these without FILE_SHARE_DELETE, so a rename fails
#            while they are open; rename back in the same breath.
#   linux    scan /proc directly: open fds, then memory maps (LMDB keeps the
#            mapping after it may have closed the fd). No lsof dependency,
#            which was the gap: lsof and fuser are not on every Ubuntu, and
#            without them this check used to pass silently.
#   darwin   lsof, which ships with macOS. Where it is missing the commands
#            that need this check refuse rather than skip it, which was the
#            Linux gap above.
file_busy() { # file_busy <file>
  local f="$1"
  case "$OS" in
    windows) ! { mv -- "$f" "$f.uwt-busy" 2>/dev/null && mv -- "$f.uwt-busy" "$f"; } ;;
    linux)   local real esc
             real="$(readlink -f -- "$f")" || real="$f"
             esc="$(printf '%s' "$real" | sed 's/[][*?\\]/\\&/g')"
             [ -n "$(find /proc/[0-9]*/fd -maxdepth 1 -lname "$esc" -print -quit 2>/dev/null)" ] && return 0
             # cat, not awk's own file list: mawk (Ubuntu's default awk) aborts
             # on the first unreadable maps file of another user's process.
             cat /proc/[0-9]*/maps 2>/dev/null \
               | awk -v f="$real" 'index($0, f) && substr($0, length($0)-length(f)+1) == f { found=1; exit } END { exit !found }' ;;
    *)       [ -n "$(lsof -t -- "$f" 2>/dev/null)" ] ;;
  esac
}
# How file_busy decides here, for doctor. NONE means it cannot.
interlock_mechanism() {
  case "$OS" in
    windows) echo "rename probe (FILE_SHARE_DELETE)" ;;
    linux)   echo "/proc fd and mmap scan" ;;
    *)       if command -v lsof >/dev/null 2>&1; then echo lsof
             else echo "NONE - install lsof; seed, hydrate and remove refuse without it"; fi ;;
  esac
}

require_editor_closed() { # require_editor_closed <project> <verb>
  local reasons
  case "$(interlock_mechanism)" in NONE*)
    fail "refusing to $2: cannot tell whether an editor has $1 open (lsof not found)"
    REASON=interlock_unavailable json_fail $EXIT_REFUSED "refusing to $2: cannot tell whether an editor has $1 open (lsof not found)"
    exit $EXIT_REFUSED ;;
  esac
  if reasons="$(editor_live "$1")"; then
    fail "refusing to $2: a Unity Editor or Data Store is using $1"
    printf '%s\n' "$reasons"
    warn "Save and close the editor, then re-run. uwt never closes it for you."
    REASON=editor_busy json_fail $EXIT_REFUSED "refusing to $2: a Unity Editor or Data Store is using $1"
    exit $EXIT_REFUSED
  fi
}

# ------------------------------------------------------------------ doctor
cmd_doctor() {
  local proj; proj="$(project_root "${1:-$PWD}")" || exit $EXIT_FAIL
  local bad=0 m cr gd
  say ""; head_ "uwt doctor"; say "project    $proj"
  m="$(main_worktree "$proj")" || { fail "not a git repository or Plastic workspace"; exit $EXIT_FAIL; }
  if [ "$(vcs_of "$proj")" = plastic ]; then
    command -v cm >/dev/null 2>&1 || { fail "a Plastic workspace, but cm is not on PATH"; exit $EXIT_FAIL; }
    good "plastic    cm $(cm_ version 2>/dev/null | tr -d '\r')  repo: $(pl_repo "$proj")  main workspace: $m"
    local un; un="$(pl_unsupported "$proj")"
    [ -z "$un" ] || { fail "this is $un; uwt supports full (regular, static) workspaces only"; bad=1; }
    local pend; pend="$(pl_pending "$proj" | wc -l | tr -d ' ')"
    [ "$pend" = 0 ] || warn "$pend pending change(s) (checkouts, adds, moves, deletes); seed refuses until they are checked in, shelved or undone"
  else
    good "git        $(git --version | sed 's/git version //')  main worktree: $m"
  fi
  good "unity      $(unity_version "$proj")"
  cr="$(cache_root "$proj")"; gd="$(golden_dir "$proj")"
  mkdir -p "$cr" 2>/dev/null || { fail "cannot create cache root $cr"; exit $EXIT_FAIL; }
  say ""; head_ "filesystem"
  say "  project     $(fs_type "$proj")"
  say "  cache root  $(fs_type "$cr")  $cr"
  if same_volume "$proj" "$cr"; then good "same volume (clones cannot cross volumes)"
  else fail "project and cache root are on different volumes: $XVOL_HINT"; bad=1; fi
  local why
  if why="$(cow_probe "$cr")"; then good "block cloning works: $why"
  else fail "block cloning does NOT work here: $why"; say "    uwt has nothing to offer on this volume; see SKILL.md 'Requirements'."; bad=1; fi
  if case_insensitive "$cr"; then good "case-insensitive volume: new refuses a branch whose paths collide by case"
  else good "case-sensitive volume"; fi
  if [ "$OS" = windows ]; then
    if long_paths_on; then good "long paths enabled"
    else warn "LongPathsEnabled is not 1: Library/PackageCache paths approach 260 chars, so keep worktree roots short (E:\\wt\\name)"; fi
  fi
  say ""; head_ "editor"
  local mech; mech="$(interlock_mechanism)"
  case "$mech" in NONE*) warn "open-file check: $mech"; bad=1 ;; *) good "open-file check: $mech" ;; esac
  local reasons
  if reasons="$(editor_live "$proj")"; then warn "an editor or Data Store is using this project; seed would refuse:"; printf '%s\n' "$reasons"
  else good "no live editor"; fi
  say ""; head_ "golden"
  if golden_ok "$gd"; then
    say "  $gd"
    say "  unity=$(golden_field "$gd" unity_version)  commit=$(golden_field "$gd" commit | cut -c1-10)  created=$(golden_field "$gd" created)  files=$(golden_field "$gd" files)  build_target=$(build_target "$gd/Library")"
    [ "$(golden_field "$gd" unity_version)" = "$(unity_version "$proj")" ] || warn "golden was captured under a different editor version than this checkout declares; re-seed after upgrades"
    if [ "$OS" = windows ]; then
      local hr left refs hf; hr="$(ref_headroom "$gd/Library")"
      if [ -n "$hr" ]; then
        read -r left refs hf <<<"$hr"
        if [ "$left" -ge 1000 ]; then good "ReFS references: far from the limit (at most $refs on one block of $REFS_MAX)"
        elif [ "$left" -ge 50 ]; then good "ReFS references: room for about $left more worktrees (Library/$hf has $refs on one block, limit $REFS_MAX)"
        elif [ "$left" -gt 0 ]; then warn "ReFS references: room for about $left more worktree(s) before Library/$hf reaches the limit ($refs of $REFS_MAX on one block); ReFS dedup does this, see TROUBLESHOOTING.md"
        else fail "ReFS references: Library/$hf is at the limit ($refs of $REFS_MAX on one block), so new and hydrate would fail with clone_copied; see TROUBLESHOOTING.md"; bad=1; fi
      fi
    fi
  else say "  none yet - run: uwt seed   (with the editor closed)"; fi
  say ""; head_ "build state"
  local fb; fb="$(foreign_build_state "$proj")"
  if [ -n "$fb" ]; then warn_foreign_build_state "$fb"
  elif has_build_state "$proj"; then
    good "the player-build state in Library/ was made in this checkout"
  else say "  no player-build state in Library/"; fi
  say ""; head_ "not offered, on purpose"
  say "  a shared Library via symlink/junction - Unity 6 keeps its lock in Temp/, so two editors get no mutual exclusion"
  say "  hardlinks for the artifact DBs         - no copy-on-write; Unity mmap-writes them and would corrupt every sibling"
  say "  copy fallback on non-cloning volumes    - a 24 GiB byte copy is the problem, not a solution"
  say ""
  [ $bad = 0 ] && { say "doctor: OK"; exit $EXIT_OK; }
  say "doctor: FAILED"; exit $EXIT_FAIL
}

# ------------------------------------------------------------------ seed
cmd_seed() {
  local proj; proj="$(project_root "${1:-$PWD}")" || exit $EXIT_FAIL
  local gd; gd="$(golden_dir "$proj")"; local cr; cr="$(dirname "$gd")"
  say ""; head_ "uwt seed"; say "project  $proj"; say "golden   $gd"
  [ -s "$proj/Library/ArtifactDB" ] || die "no imported Library/ here - open the project in Unity once, close it, then seed"
  local vcs; vcs="$(vcs_of "$proj")"
  if [ "$vcs" = plastic ]; then
    local un; un="$(pl_unsupported "$proj")"; [ -z "$un" ] || die "this is $un; uwt supports full (regular, static) workspaces only"
  fi
  require_editor_closed "$proj" seed
  good "no live editor"
  if golden_ok "$gd" && [ "${OPT_FORCE:-0}" != 1 ]; then
    warn "golden already exists (created $(golden_field "$gd" created)); pass --force to replace it"; exit $EXIT_OK
  fi
  mkdir -p "$cr" || die "cannot create $cr"
  same_volume "$proj" "$cr" || die "cache root $cr is on another volume than the project: $XVOL_HINT"
  local why; why="$(cow_probe "$cr")" || die "this volume cannot block-clone ($why); run 'uwt doctor'"

  if [ "$vcs" = plastic ]; then
    # The snapshot's plastic.wktree would carry pending changes - and with a
    # checkout, possibly an exclusive lock - into every workspace made from
    # it, each claiming state that belongs to this one.
    local pend; pend="$(pl_pending "$proj")"
    [ -z "$pend" ] || { printf '%s\n' "$pend" | head -5 | sed 's/^/    /'
                        die "$(printf '%s\n' "$pend" | wc -l | tr -d ' ') pending change(s) here (checkouts, adds, moves, deletes or a merge); check them in, shelve or undo them, then seed"; }
    local dirty; dirty="$(pl_local "$proj" | wc -l | tr -d ' ')"
    [ "$dirty" = 0 ] || warn "$dirty local change(s) here (edited, deleted or moved without a checkout, hidden ones included); workspaces are reset to their branch, so these do not carry over, and the Library was imported from them, so each workspace reimports those assets on first open"
  else
    local dirty; dirty="$(git -C "$proj" status --porcelain --untracked-files=no 2>/dev/null | wc -l | tr -d ' ')"
    [ "$dirty" = 0 ] || warn "$dirty uncommitted tracked change(s) here; worktrees are reset to their branch, so these do not carry over (ProjectVersion.txt bumps included), and the Library was imported from them, so each worktree reimports those assets on first open"
    local flagged; flagged="$(git -C "$proj" ls-files -v 2>/dev/null | grep -c '^[a-zS] ')"
    [ "$flagged" = 0 ] || warn "$flagged file(s) marked assume-unchanged or skip-worktree; worktrees get the committed version of them, not your local one"
  fi

  local stage="$cr/golden.new" t0; t0=$(now)
  rm -rf "$stage"
  local nested=() rel
  if [ "$vcs" = git ]; then while IFS= read -r rel; do nested+=("$rel"); done < <(nested_worktrees "$proj"); fi
  [ ${#nested[@]} = 0 ] || say "leaving out $(printf '%s\n' "${nested[@]}" | wc -l | tr -d ' ') worktree(s) inside the project: ${nested[*]}"
  say "snapshotting working tree..."
  # shellcheck disable=SC2086
  cow_tree "$proj" "$stage" --globs $TREE_EXCLUDE ${nested[@]+"${nested[@]}"} || { rm -rf "$stage"; die "snapshot failed; nothing published"; }
  say "snapshotting Library/ (minus: $LIBRARY_DENY)..."
  # shellcheck disable=SC2086
  cow_tree "$proj/Library" "$stage/Library" $LIBRARY_DENY || { rm -rf "$stage"; die "Library snapshot failed; nothing published"; }
  strip_never "$stage/Library"
  [ -s "$stage/Library/ArtifactDB" ] || { rm -rf "$stage"; die "snapshot has an empty ArtifactDB"; }
  if [ -d "$stage/Library/DataStore" ] && [ ! -s "$stage/Library/DataStore/uds.db" ]; then rm -rf "$stage"; die "snapshot has an empty DataStore/uds.db"; fi
  # git decides "unchanged" from the stat data cached in the index, and the
  # clone preserves mtimes - so carrying this index into a new worktree lets
  # `reset --hard` skip every file that already matches. plastic.wktree is the
  # same thing for cm (mtime and size, no rehash), and the selector says which
  # branch or changeset it describes. Neither names the workspace or its path;
  # plastic.workspace does, and never travels.
  local side s
  if [ "$vcs" = plastic ]; then
    local top; top="$(wk_top "$proj")"; side="wktree selector"
    for s in $side; do cp -p "$top/.plastic/plastic.$s" "$stage.$s" || { rm -rf "$stage" "$stage".*; die "could not copy plastic.$s"; }; done
  else
    side=index
    cp -p "$(git -C "$proj" rev-parse --path-format=absolute --git-path index)" "$stage.index" \
      || { rm -rf "$stage" "$stage.index"; die "could not copy the git index"; }
  fi
  {
    echo "vcs=$vcs"
    echo "unity_version=$(unity_version "$proj")"
    if [ "$vcs" = plastic ]; then
      echo "commit=$(pl_head "$proj")"
      echo "branch=$(pl_branch "$proj")"
      echo "repo=$(pl_repo "$proj")"
    else
      echo "commit=$(git -C "$proj" rev-parse HEAD 2>/dev/null)"
      echo "branch=$(git -C "$proj" rev-parse --abbrev-ref HEAD 2>/dev/null)"
    fi
    echo "source=$proj"
    echo "prefix=$(project_prefix "$proj")"
    echo "created=$(stamp)"
    echo "files=$(file_count "$stage")"
    echo "longest_path=$(longest_path "$stage")"
  } > "$stage.txt"
  # Both kinds of side file go, whichever this golden had before.
  rm -rf "$gd" "$gd.txt" "$gd.index" "$gd.wktree" "$gd.selector" || { rm -rf "$stage" "$stage".*; die "could not remove the previous golden $gd"; }
  local ok=1; mv "$stage" "$gd" || ok=0
  for s in $side; do [ $ok = 1 ] && { mv "$stage.$s" "$gd.$s" || ok=0; }; done
  [ $ok = 1 ] && mv "$stage.txt" "$gd.txt" || ok=0
  [ $ok = 1 ] || { rm -rf "$stage" "$stage".* "$gd" "$gd".*; die "could not publish $gd"; }
  good "golden published in $(( $(now) - t0 ))s: $(golden_field "$gd" files) files, unity $(golden_field "$gd" unity_version), commit $(golden_field "$gd" commit | cut -c1-10)"
  local bt; bt="$(build_target "$gd/Library")"
  [ -z "$bt" ] || say "  build target: $bt. Worktrees open on it; one that builds for another platform pays a platform switch, so seed from the platform you build for."
  say "  re-run 'uwt seed --force' after an editor upgrade or when the snapshot feels stale (it is cheap)."
  exit $EXIT_OK
}

# ------------------------------------------------------------------ hydrate
hydrate_library() { # hydrate_library <golden> <worktree> [<library-dir>]
  local gd="$1" wt="$2" lib="${3:-$2/Library}" t0; t0=$(now)
  # The deny list again: a golden seeded before an entry joined it still holds it.
  # shellcheck disable=SC2086
  cow_tree "$gd/Library" "$lib" $LIBRARY_DENY || { rm -rf "$lib"; return 1; }
  strip_never "$lib"
  local gv wv; gv="$(golden_field "$gd" unity_version)"; wv="$(unity_version "$wt")"
  [ "$gv" = "$wv" ] || warn "golden Library is from Unity '$gv', this worktree declares '$wv'; the editor will upgrade or reimport on first open (expect extra private disk). Re-seed under the new version to avoid it."
  { echo "golden_commit=$(golden_field "$gd" commit)"; echo "golden_created=$(golden_field "$gd" created)"
    echo "golden_unity=$gv"; echo "hydrated=$(stamp)"; } > "$lib/.uwt-hydration.txt"
  good "Library hydrated in $(( $(now) - t0 ))s ($(file_count "$lib") files)"
  local bt; bt="$(build_target "$lib")"
  [ -z "$bt" ] || say "    build target: $bt (the golden's); building for another platform switches and reimports"
}

# The end of every hydrate that leaves a Library in place. <action> is
# "hydrated" or "kept"; library says who made what is there, as `list` does.
hydrate_done() { # hydrate_done <worktree> <action> <t0>
  local wt="$1" from=other bt fb; [ -f "$wt/Library/.uwt-hydration.txt" ] && from=uwt
  bt="$(build_target "$wt/Library")"; fb="$(foreign_build_state "$wt")"
  if [ "$2" = kept ]; then
    good "Library/ already exists ($([ $from = uwt ] && echo "hydrated by uwt" || echo "not from uwt")); left as it is. Pass --force to replace it from the golden."
    [ -z "$fb" ] || warn_foreign_build_state "$fb"
  fi
  json_ok hydrate "{\"project\":$(json_str "$(jpath "$wt")"),\"action\":\"$2\",\"library\":\"$from\",\"build_target\":$(json_str "$bt"),\"foreign_build_state\":$(foreign_json "$fb"),\"seconds\":$(( $(now) - $3 ))}"
  exit $EXIT_OK
}

cmd_hydrate() {
  local wt; wt="$(project_root "${1:-$PWD}")" || exit $EXIT_FAIL
  local gd; gd="$(golden_dir "$wt")"
  local lib="$wt/Library" new="$wt/Library.uwt-new" old="$wt/Library.uwt-old" t0; t0=$(now)
  say ""; head_ "uwt hydrate"; say "worktree $wt"
  # Idempotent, so a setup script can run it every time: a Library that is
  # already there is left alone, whoever made it and whatever else is missing.
  [ ! -d "$lib" ] || [ "${OPT_FORCE:-0}" = 1 ] || hydrate_done "$wt" kept "$t0"
  golden_ok "$gd" || REASON=no_golden die "no golden for this repo - run 'uwt seed' in a checkout with an imported Library"
  local gpre wpre; gpre="$(golden_field "$gd" prefix)"; wpre="$(project_prefix "$wt")"
  [ "$gpre" = "$wpre" ] || REASON=other_project die "the golden is of the project at '${gpre:-<repo root>}', not '${wpre:-<repo root>}'"
  require_editor_closed "$wt" hydrate
  # An existing Library is replaced by a staged swap, never deleted up front:
  # it may be a full private import, and every check and the clone itself can
  # still fail. A run interrupted mid-swap left it as Library.uwt-old.
  if [ ! -e "$lib" ] && [ -d "$old" ]; then mv "$old" "$lib" || die "could not restore $old to Library/"; fi
  rm -rf "$new" "$old" || die "could not clear a stale $new or $old"
  [ ! -d "$lib" ] || [ "${OPT_FORCE:-0}" = 1 ] || hydrate_done "$wt" kept "$t0"
  same_volume "$wt" "$gd" || REASON=different_volume die "worktree and golden are on different volumes; nothing would be shared"
  local why; why="$(cow_probe "$wt")" || REASON=unsupported_volume die "this volume cannot block-clone ($why)"
  if [ -d "$lib" ]; then
    hydrate_library "$gd" "$wt" "$new" || die "hydrate failed; the existing Library/ is untouched"
    # The clone takes long enough for an editor to have opened the project.
    # Off Windows the move below succeeds under it, and the editor is left
    # running on a Library that is then deleted.
    ( require_editor_closed "$wt" hydrate ) || { local rc=$?; rm -rf "$new"; exit $rc; }
    mv "$lib" "$old" || { rm -rf "$new"; die "could not move the existing Library/ aside; it is untouched"; }
    mv "$new" "$lib" || { mv "$old" "$lib"; rm -rf "$new"; die "could not put the new Library/ in place; the previous one is restored"; }
    rm -rf "$old" || warn "the new Library/ is in place, but $old could not be deleted; delete it by hand"
  else
    hydrate_library "$gd" "$wt" || die "hydrate failed; Library/ removed"
  fi
  hydrate_done "$wt" hydrated "$t0"
}

# ------------------------------------------------------------------ new
# --base for Plastic: cs:N, lb:NAME, br:/path, a bare changeset number or a
# bare branch path.
pl_spec() { case "$1" in cs:*|lb:*|br:*) printf '%s' "$1" ;; [0-9]*) printf 'cs:%s' "$1" ;; *) printf 'br:%s' "$1" ;; esac; }
pl_branch_create() { # pl_branch_create <branch> <repo> <base-spec>
  local from
  case "$3" in
    cs:*) from="--changeset=${3#cs:}" ;;
    br:*) local cs; cs="$(cm_ find changeset "where branch='${3#br:}'" on repository "'$2'" --format='{changesetid}' --nototal 2>/dev/null \
                           | tr -d '\r' | sort -n | tail -1)"
          [ -n "$cs" ] || return 1; from="--changeset=$cs" ;;
    *)    return 1 ;;
  esac
  cm_ branch create "br:$1@$2" "$from" -c="created by uwt" >/dev/null 2>&1
}
# ------------------------------------------------------------------ keep list
# .uwt-keep, committed at the root of the repo or workspace, lists untracked
# paths that `new` keeps from the snapshot instead of cleaning: build output
# the first open would otherwise rebuild. One path per line, relative to that
# root, no globs; a line starting with # is a comment. The new branch's own
# copy is read, so a branch can keep less. What is kept was built from the
# snapshot's commit, so it can be stale for the branch.
KEEP_FILE=.uwt-keep
KEEP=(); KEPT=""
keep_load() { # keep_load <contents>: the valid entries into KEEP, a warning for the rest
  local line k
  KEEP=()
  while IFS= read -r line || [ -n "$line" ]; do
    line="${line%$'\r'}"
    k="${line#"${line%%[![:space:]]*}"}"; k="${k%"${k##*[![:space:]]}"}"
    case "$k" in ''|'#'*) continue ;; esac
    k="${k//\\//}"
    while [ "${k#./}" != "$k" ]; do k="${k#./}"; done
    while [ "${k%/}" != "$k" ]; do k="${k%/}"; done
    case "$k" in
      *[*?[]*)    warn "$KEEP_FILE: ignoring '$k': globs are not supported, list the path"; continue ;;
      [A-Za-z]:*) warn "$KEEP_FILE: ignoring '$k': not a relative path"; continue ;;
    esac
    case "/$k/" in
      //*|*/../*|*/./*|*//*|/.git/*|/.plastic/*) warn "$KEEP_FILE: ignoring '$k': not a relative path inside the worktree"; continue ;;
    esac
    KEEP+=("$k")
  done <<<"$1"
}
lower() { printf '%s' "$1" | tr '[:upper:]' '[:lower:]'; }
# keep_rel <rel> [fold]: exit 0 if <rel> is a kept path or inside one, 2 if a
# kept path is inside <rel>, 1 otherwise. fold compares without case.
keep_rel() {
  local r="$1" k rc=1
  [ "${2:-}" = fold ] && r="$(lower "$r")"
  for k in ${KEEP[@]+"${KEEP[@]}"}; do
    [ "${2:-}" = fold ] && k="$(lower "$k")"
    case "$r/" in "$k"/*) return 0 ;; esac
    case "$k/" in "$r"/*) rc=2 ;; esac
  done
  return $rc
}
# The KEEP entries a clean would otherwise have removed: those that exist
# under <root> and are, contain or sit inside one of the removal paths.
keep_matched() { # keep_matched <root> <removal paths, relative, one per line> [fold]
  local k kf r rl="$2"
  [ "${3:-}" = fold ] && rl="$(lower "$rl")"
  for k in ${KEEP[@]+"${KEEP[@]}"}; do
    [ -e "$1/$k" ] || [ -L "$1/$k" ] || continue
    kf="$k"; [ "${3:-}" = fold ] && kf="$(lower "$k")"
    while IFS= read -r r; do
      [ -n "$r" ] || continue
      case "$kf/" in "$r"/*) printf '%s\n' "$k"; break ;; esac
      case "$r/" in "$kf"/*) printf '%s\n' "$k"; break ;; esac
    done <<<"$rl"
  done
}
keep_note() { # keep_note <branch>
  [ -n "$KEPT" ] || return 0
  warn "kept from the snapshot ($KEEP_FILE): $(printf '%s' "$KEPT" | tr '\n' ' ')"
  say "    built from the snapshot's commit, which may not be $1's; delete them if they are stale"
}
keep_json() {
  local k out=""
  while IFS= read -r k; do [ -n "$k" ] && out="$out${out:+,}$(json_str "$k")"; done <<<"$KEPT"
  printf '[%s]' "$out"
}

# Delete <rel> under <workspace>, except the kept paths inside it.
pl_prune() { # pl_prune <workspace> <rel> [fold]
  local c rc=0
  keep_rel "$2" "${3:-}" || rc=$?
  case $rc in
    0) ;;
    2) if [ -d "$1/$2" ] && [ ! -L "$1/$2" ]; then
         for c in "$1/$2"/* "$1/$2"/.[!.]* "$1/$2"/..?*; do
           [ -e "$c" ] || [ -L "$c" ] || continue
           pl_prune "$1" "$2/${c##*/}" "${3:-}"
         done
       else rm -rf -- "${1:?}/$2"; fi ;;
    *) rm -rf -- "${1:?}/$2" ;;
  esac
}
# git clean -xdf for a workspace: delete private and ignored items, except
# what a checked-in .uwt-keep lists. Only paths inside <workspace> are
# touched, whatever cm prints.
pl_clean() { # pl_clean <workspace>
  local p list rels fold=""
  case_insensitive "$1" && fold=fold
  list="$(pl_status "$1" --private --ignored --cutignored)"
  rels="$(printf '%s\n' "$list" | cut -f2- | while IFS= read -r p; do case "$p" in "$1"/*) printf '%s\n' "${p#"$1"/}" ;; esac; done)"
  KEEP=(); KEPT=""
  # A private .uwt-keep is the snapshot's, not the branch's.
  if [ -f "$1/$KEEP_FILE" ] && ! printf '%s\n' "$rels" | grep -qxF -- "$KEEP_FILE"; then
    keep_load "$(cat "$1/$KEEP_FILE")"
  fi
  while IFS= read -r p; do
    [ -n "$p" ] && pl_prune "$1" "$p" "$fold"
  done <<<"$rels"
  # What was due for deletion and is still here: what was kept.
  [ ${#KEEP[@]} -gt 0 ] && KEPT="$(keep_matched "$1" "$rels" "$fold")"
  return 0
}
# Content check for --verify: every controlled file's MD5 against the
# server's for <spec>. cm decides "unchanged" from mtime and size alone, on
# every OS, so a snapshot file changed behind matching stat data otherwise
# gets through. Prints the paths that differ or are missing.
pl_verify() { # pl_verify <workspace> <spec@repo>
  local list sum; list="$(mktemp)"
  case "$OS" in darwin) sum="md5 -r" ;; *) sum=md5sum ;; esac
  cm_ ls -R --tree="$2" --format='{type}|{hash}|{path}' 2>/dev/null | tr -d '\r' \
    | awk -F'|' '$1 != "dir" && $2 != "" { p = $0; sub(/^[^|]*\|[^|]*\|\/?/, "", p); print $2 "\t" p }' > "$list"
  # shellcheck disable=SC2086
  (cd "$1" && cut -f2- "$list" | tr '\n' '\0' | xargs -0 $sum 2>/dev/null) \
    | awk -v list="$list" '
        function b64hex(s,   a, i, c, v, n, b, out) {
          a = "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/"; v = 0; n = 0; out = ""
          for (i = 1; i <= length(s); i++) {
            c = substr(s, i, 1); if (c == "=") break
            v = v * 64 + index(a, c) - 1; n += 6
            if (n >= 8) { n -= 8; b = int(v / 2 ^ n); v -= b * 2 ^ n; out = out sprintf("%02x", b) }
          }
          return out
        }
        BEGIN { while ((getline l < list) > 0) { t = index(l, "\t"); want[substr(l, t + 1)] = b64hex(substr(l, 1, t - 1)) } }
        { h = $1; p = $0; sub(/^[0-9a-fA-F]+ [ *]?/, "", p); got[p] = tolower(h) }
        END { for (p in want) if (got[p] != want[p]) print p }'
  rm -f "$list"
}

# `new` for a Plastic workspace. Called from cmd_new once the checks both
# kinds share have passed, and sees its locals: branch (a full path by now),
# proj, m, gd, path. Exits.
new_plastic() {
  local top repo name; top="$(wk_top "$proj")"
  repo="$(golden_field "$gd" repo)"; [ -n "$repo" ] || repo="$(pl_repo "$top")"
  [ -n "$repo" ] || die "cm cannot read this workspace's repository (is the server reachable?)"
  name="$(basename "$path")"
  cm_ workspace list --format='{wkname}' 2>/dev/null | tr -d '\r' | grep -qxF -- "$name" \
    && die "a workspace named '$name' already exists on this machine; choose another --path"
  local eol
  if [ "${OPT_VERIFY:-0}" = 1 ] && eol="$(pl_eol_conf "$top" "$gd")"; then
    die "--verify cannot check this workspace: $(wpath "$eol") converts line endings on disk, so text files do not hash to the server's content; run without --verify"
  fi

  # Everything that can refuse does so BEFORE cm creates anything.
  local exists=0 base="" target
  if pl_exists "br:$branch@$repo"; then exists=1; target="br:$branch"
  else
    base="$(pl_spec "${OPT_BASE:-cs:$(pl_head "$top")}")"
    # cm takes no label as a tree spec, so a label is its changeset from here.
    case "$base" in
      lb:*) local lcs; lcs="$(cm_ find label "where name='${base#lb:}'" on repository "'$repo'" --format='{changeset}' --nototal 2>/dev/null | tr -d '\r' | head -1)"
            [ -n "$lcs" ] || die "no label ${base#lb:} in $repo"
            say "base     $base = cs:$lcs"; base="cs:$lcs" ;;
    esac
    pl_exists "$base@$repo" || die "not a changeset, label or branch in $repo: $base"
    [ "$(dirname "$branch")" = / ] || pl_exists "br:$(dirname "$branch")@$repo" \
      || die "parent branch $(dirname "$branch") does not exist in $repo"
    target="$base"
  fi
  if case_insensitive "$(dirname "$path")"; then
    local coll; coll="$(cm_ ls -R --tree="$target@$repo" --format='{path}' 2>/dev/null | tr -d '\r' | sed 's#^/##' | grep -v '^$' | case_collisions -)"
    if [ -n "$coll" ]; then
      printf '%s\n' "$coll" | head -5 | sed 's/^/    /'
      die "$(printf '%s\n' "$coll" | wc -l | tr -d ' ') path(s) in $target collide by case, and this volume folds case; rename them on a case-sensitive workspace first"
    fi
  fi

  local t0; t0=$(now); local created_branch=0
  cm_ workspace create "$name" "$(wpath "$path")" "$repo" >/dev/null 2>&1 || die "cm workspace create failed"
  rollback() {
    fail "$1"; warn "rolling back: a registered workspace with wrong contents is worse than none"
    cm_ workspace delete "$(wpath "$path")" >/dev/null 2>&1; rm -rf "$path"
    [ $created_branch = 1 ] && cm_ branch delete "br:$branch@$repo" >/dev/null 2>&1
    json_fail $EXIT_FAIL "$1 (rolled back)"
    exit $EXIT_FAIL
  }
  good "registered workspace $name"

  local pre; pre="$(golden_field "$gd" prefix)"
  local pdir="$path${pre:+/$pre}"
  [ -n "$pre" ] && say "project  $pre/ (files outside it are written by cm, not cloned)"
  mkdir -p "$pdir" || rollback "could not create $pdir"
  cow_tree "$gd" "$pdir" Library || rollback "clone of the snapshot failed"
  # The snapshot's tree state, under this workspace's own identity: the new
  # plastic.workspace (name, GUID) that cm just wrote stays.
  local s; for s in wktree selector; do cp -p "$gd.$s" "$path/.plastic/plastic.$s" || rollback "could not place plastic.$s"; done
  printf '%s\n' "$m" > "$path/.plastic/uwt-main" || rollback "could not record the main workspace"
  # Reconcile to the snapshot's changeset. undo puts back what was edited,
  # deleted or moved without a checkout, and downloads what the clone lacks
  # (files outside the project directory). It ignores edits hidden by
  # hidden_changes.conf, so those are deleted first: a deleted file it does
  # restore.
  local code p
  while IFS=$'\t' read -r code p; do
    case "$code:$p" in *HC*:"$path"/*) rm -f -- "$p" ;; esac
  done < <(pl_status "$path" --hiddenchanged)
  cm_ undo -r "$(wpath "$path")" --silent >/dev/null 2>&1 || rollback "cm undo failed"
  # A branch is created on the server, where the team sees it, so only once
  # the workspace is known good.
  if [ $exists = 0 ]; then
    pl_branch_create "$branch" "$repo" "$base" || rollback "could not create branch $branch from $base"
    created_branch=1; target="br:$branch"
    good "created branch $branch from $base"
  fi
  cm_ switch "$target" --workspace="$(wpath "$path")" --noinput --silent >/dev/null 2>&1 || rollback "cm switch $target failed"
  local differ; differ="$(pl_pending "$path"; pl_local "$path")"
  [ -z "$differ" ] || { printf '%s\n' "$differ" | head -5 | sed 's/^/    /'
                        rollback "$(printf '%s\n' "$differ" | wc -l | tr -d ' ') item(s) still differ from $branch after the switch"; }
  local head; head="$(pl_head "$path")"
  good "workspace matches $branch (cs:$head) in $(( $(now) - t0 ))s"
  if [ "${OPT_VERIFY:-0}" = 1 ]; then
    local vt bad; vt=$(now); bad="$(pl_verify "$path" "cs:$head@$repo")"
    [ -z "$bad" ] || { printf '%s\n' "$bad" | head -5 | sed 's/^/    /'
                       rollback "$(printf '%s\n' "$bad" | wc -l | tr -d ' ') file(s) differ by content from cs:$head though their stat data matched; re-seed"; }
    good "content verified against the server's hashes in $(( $(now) - vt ))s"
  fi
  # The clone is directory-level, so the snapshot's private files came too,
  # and a switch renames a private file in its way to <name>.private.N.
  if [ "${OPT_INHERIT_UNTRACKED:-0}" = 1 ]; then warn "keeping private files inherited from the snapshot (--inherit-untracked)"
  else pl_clean "$path"; keep_note "$branch"; fi

  hydrate_library "$gd" "$pdir" || rollback "Library clone failed"
  local secs=$(( $(now) - t0 ))
  local self; self="$(abs_path "${BASH_SOURCE[0]}")"
  say ""; good "workspace ready in ${secs}s: $path"
  say "  remove it later with: $(wpath "$self") remove $(wpath "$path")"
  case "$self" in
    "$m"/*) [ -n "$(cm_ ls "$(wpath "$self")" --format='{hash}' 2>/dev/null | tr -d '\r[:space:]')" ] \
              || warn "the uwt skill is not checked in, so the new workspace has no copy of it; check in $(skill_dir "$self")" ;;
  esac
  local jpath="$path" jproj="$pdir"   # in git's form: E:/x on Windows
  [ "$OS" = windows ] && { self="$(cygpath -m "$self")"; jpath="$(cygpath -m "$path")"; jproj="$(cygpath -m "$pdir")"; }
  json_ok new "{\"path\":$(json_str "$jpath"),\"uwt\":$(json_str "$self"),\"project\":$(json_str "$jproj"),\"branch\":$(json_str "$branch"),\"head\":$(json_str "cs:$head"),\"seconds\":$secs,\"verified\":$([ "${OPT_VERIFY:-0}" = 1 ] && echo true || echo false),\"submodules_uninitialized\":0,\"submodules_cloned\":0,\"kept\":$(keep_json)}"
  exit $EXIT_OK
}

# ------------------------------------------------------------------ git checkout helpers
# The donor's index carries its assume-unchanged and skip-worktree bits, and
# reset and status both skip flagged paths, so the donor's local edits to them
# would survive and pass a status check. Clear them so every path is reset and
# verified; a sparse checkout re-applies its own on reset.
clear_index_flags() { # clear_index_flags <checkout> -> how many it cleared; exit 1 on failure
  local n bit; n="$(git -C "$1" ls-files -v | grep -c '^[a-zS] ')"
  if [ "$n" != 0 ]; then
    for bit in --no-assume-unchanged --no-skip-worktree; do   # one mark per invocation
      git -C "$1" ls-files -v -z | while IFS= read -r -d '' e; do
        case "$e" in [a-zS]\ *) printf '%s\0' "${e#? }" ;; esac
      done | git -C "$1" update-index -z "$bit" --stdin || return 1
    done
  fi
  printf '%s' "$n"
}
# Tracked files whose content differs from HEAD, judged against a fresh index
# with no stat data, so every file is hashed. Exit 1 if it cannot check.
fresh_index_diff() { # fresh_index_diff <checkout>
  local vi; vi="$(git -C "$1" rev-parse --path-format=absolute --git-path index).uwt-verify"
  rm -f "$vi"
  GIT_INDEX_FILE="$vi" git -C "$1" -c submodule.recurse=false read-tree HEAD || { rm -f "$vi"; return 1; }
  GIT_INDEX_FILE="$vi" git -C "$1" update-index -q --refresh >/dev/null
  GIT_INDEX_FILE="$vi" git -C "$1" diff-files --name-only --ignore-submodules=all; rm -f "$vi"
}

# ------------------------------------------------------------------ submodules
# What `git worktree add` leaves at a submodule: an empty directory. Calls
# rollback, so only from cmd_new.
sub_empty() { # sub_empty <checkout> <submodule path>
  case "/$2/" in */../*|//) rollback "refusing a submodule path: $2" ;; esac
  rm -rf "${1:?}/$2" && mkdir -p "$1/$2" || rollback "could not empty submodule $2"
}
sub_empty_all() { # sub_empty_all <checkout>: every submodule its index lists
  local e
  while IFS= read -r -d '' e; do
    case "$e" in 160000\ *) sub_empty "$1" "${e#*$'\t'}" ;; esac
  done < <(git -C "$1" ls-files -s -z)
}
# The name .gitmodules gives the submodule at a path. Its repository is
# <git dir>/modules/<name>, and its settings are submodule.<name>.*.
submodule_name() { # submodule_name <checkout> <submodule path>
  local kv k
  while IFS= read -r -d '' kv; do   # -z: "key\nvalue\0"
    [ "${kv#*$'\n'}" = "$2" ] || continue
    k="${kv%%$'\n'*}"; k="${k#submodule.}"; printf '%s' "${k%.path}"; return 0
  done < <(git -C "$1" config -z -f .gitmodules --get-regexp '^submodule\..*\.path$' 2>/dev/null)
  return 1
}
# --init-submodules, before git's own `submodule update`. Git keeps a linked
# worktree's submodule repositories in that worktree's git dir, so left to
# itself it clones each submodule again from its remote and writes all of its
# files, none of it shared. The main checkout has the repositories and the
# snapshot has the files, so both are cloned. For each submodule:
#   - the main checkout's repository is cloned into this worktree's git dir
#     with its index. The snapshot's files kept their mtimes, so, as for the
#     worktree itself, reset rewrites only the files that differ;
#   - the files `new` left in the directory are linked to that repository and
#     reset to the commit the branch records. If the main checkout lacks that
#     commit, they are reset to the one it has, and the update below fetches
#     the rest and checks out only what changed;
#   - its own submodules are emptied for that update, which finds their
#     repositories inside the cloned one.
# A submodule that does not qualify is emptied and left to git, as before: no
# repository in the main checkout, a repository on another volume than the
# snapshot (it could be copied, not cloned), or an update mode other than
# checkout. A directory with no files gets the cloned repository, and git
# checks out its files. SUB_REPOS counts the repositories cloned, SUB_CLONED
# the submodules whose files were cloned too.
SUB_REPOS=0 SUB_CLONED=0
submodules_link() { # submodules_link <main> <worktree> <golden>
  local m="$1" wt="$2" gd="$3" e sha p name mode src dst at n bad
  # The list on fd 9: nothing run below can read it from stdin.
  while IFS= read -r -d '' e <&9; do
    case "$e" in 160000\ *) ;; *) continue ;; esac
    sha="${e#160000 }"; sha="${sha%% *}"; p="${e#*$'\t'}"
    case "/$p/" in */../*|//) rollback "refusing a submodule path: $p" ;; esac
    name="$(submodule_name "$wt" "$p")" || { sub_empty "$wt" "$p"; continue; }
    mode="$(git -C "$wt" config "submodule.$name.update" || git -C "$wt" config -f .gitmodules "submodule.$name.update")"
    src="$(git -C "$m" rev-parse --path-format=absolute --git-path "modules/$name")"
    dst="$(git -C "$wt" rev-parse --path-format=absolute --git-path "modules/$name")"
    if [ ! -f "$src/HEAD" ] || [ -e "$dst" ] || { [ -n "$mode" ] && [ "$mode" != checkout ]; } || ! same_volume "$src" "$gd"; then
      sub_empty "$wt" "$p"; continue
    fi
    mkdir -p "$(dirname "$dst")" && cow_tree "$src" "$dst" worktrees \
      || rollback "could not clone the repository of submodule $p"
    # A git running in the main checkout can leave locks mid-clone.
    find "$dst" \( -name objects -o -name lfs \) -type d -prune -o -type f -name '*.lock' -exec rm -f {} + 2>/dev/null
    git config -f "$dst/config" core.worktree "$(jpath "$wt/$p")" \
      || rollback "could not point the repository of submodule $p at $p"
    SUB_REPOS=$((SUB_REPOS + 1))
    [ -n "$(ls -A "$wt/$p" 2>/dev/null)" ] || continue

    printf 'gitdir: %s\n' "$dst" > "$wt/$p/.git" || rollback "could not link submodule $p"
    at="$sha"
    if ! git -C "$wt/$p" cat-file -e "$sha^{commit}" 2>/dev/null; then
      at="$(git -C "$wt/$p" rev-parse -q --verify 'HEAD^{commit}')" || { sub_empty "$wt" "$p"; continue; }
      say "submodule $p: the main checkout lacks ${sha:0:10}; git fetches it below"
    fi
    clear_index_flags "$wt/$p" >/dev/null || rollback "could not clear assume-unchanged/skip-worktree bits in submodule $p"
    sub_empty_all "$wt/$p"   # its submodules, as the main checkout's index lists them
    git -C "$wt/$p" update-ref --no-deref HEAD "$at" \
      && git -C "$wt/$p" -c core.checkStat=minimal -c submodule.recurse=false reset --hard -q \
      || rollback "git reset --hard failed in submodule $p"
    sub_empty_all "$wt/$p"   # and as the commit lists them
    [ "${OPT_INHERIT_UNTRACKED:-0}" = 1 ] || git -C "$wt/$p" clean -xdfq 2>/dev/null
    n="$(git -C "$wt/$p" -c core.checkStat=default status --porcelain --untracked-files=no --ignore-submodules=all | wc -l | tr -d ' ')"
    [ "$n" = 0 ] || rollback "$n tracked file(s) of submodule $p still differ from ${at:0:10} after reset"
    # As for the worktree: only Windows needs --verify's fresh-index pass.
    if [ "${OPT_VERIFY:-0}" = 1 ] && [ "$OS" = windows ]; then
      bad="$(fresh_index_diff "$wt/$p")" || rollback "could not build a fresh index to verify submodule $p against"
      [ -z "$bad" ] || { printf '%s\n' "$bad" | head -5 | sed 's/^/    /'
                         rollback "$(printf '%s\n' "$bad" | wc -l | tr -d ' ') tracked file(s) of submodule $p differ by content though their stat data matched; re-seed"; }
    fi
    SUB_CLONED=$((SUB_CLONED + 1))
  done 9< <(git -C "$wt" ls-files -s -z)
}

cmd_new() {
  local branch="${1:-}"; [ -n "$branch" ] || die "usage: uwt new <branch> [--path DIR] [--base REF] [--inherit-untracked] [--init-submodules] [--verify] [--json]"
  local proj; proj="$(project_root "$PWD")" || exit $EXIT_FAIL
  local m; m="$(main_worktree "$proj")" || die "not a git repository or Plastic workspace"
  local vcs; vcs="$(vcs_of "$proj")"
  local gd; gd="$(golden_dir "$proj")"
  if [ "$vcs" = plastic ]; then
    [ "${OPT_INIT_SUBMODULES:-0}" = 1 ] && die "--init-submodules is for git submodules; Plastic Xlinks are loaded by cm itself"
    # A Plastic branch is a path. A bare name is a child of the branch this
    # workspace is on, as the Plastic GUI does it, not a top-level branch,
    # which would start from changeset 0.
    case "$branch" in
      /*) ;;
      *)  local parent; parent="$(pl_branch "$(wk_top "$proj")")"
          [ -n "$parent" ] || die "this workspace is not on a branch; give the full branch path, e.g. /main/$branch"
          branch="$parent/$branch" ;;
    esac
  fi
  local path="${OPT_PATH:-$(dirname "$m")/$(basename "$m")-$(printf '%s' "${branch#/}" | tr -c 'A-Za-z0-9._-' '-')}"
  mkdir -p "$(dirname "$path")" 2>/dev/null; path="$(abs_path "$path")"
  say ""; head_ "uwt new"; say "repo     $m"; say "branch   $branch"; say "path     $path"
  golden_ok "$gd" || REASON=no_golden die "no golden yet - run 'uwt seed' first (editor closed)"
  [ -e "$path" ] && die "path already exists: $path"

  # MAX_PATH: the golden knows its longest relative path, so this is exact for
  # the snapshot. Warn rather than refuse: robocopy copes, git and Unity may not.
  local lp; lp="$(golden_field "$gd" longest_path)"
  if [ "$OS" = windows ] && [ -n "$lp" ] && ! long_paths_on; then
    local pdir0; pdir0="$(wpath "$path")"; local pre0; pre0="$(golden_field "$gd" prefix)"
    [ -n "$pre0" ] && pdir0="$pdir0/$pre0"
    local need=$(( ${#pdir0} + 1 + lp ))
    [ "$need" -lt 260 ] || warn "LongPathsEnabled is off and the deepest file here would be $need characters (limit 259); choose a short --path such as E:\wt\name, or enable long paths"
  fi

  # Everything that can refuse does so BEFORE git registers anything.
  same_volume "$gd" "$(dirname "$path")" || REASON=different_volume die "the golden ($gd) and the new worktree must be on one volume; choose a --path on the golden's volume, or seed a golden on this one (UWT_CACHE_ROOT in SKILL.md)"
  local why; why="$(cow_probe "$(dirname "$path")")" \
    || REASON=unsupported_volume die "this volume cannot block-clone ($why); use plain $([ "$vcs" = plastic ] && echo "'cm workspace create'" || echo "'git worktree add'")"
  [ "$vcs" = plastic ] && new_plastic
  local ref="${OPT_BASE:-HEAD}" exists=0
  git -C "$m" rev-parse --verify --quiet "refs/heads/$branch" >/dev/null && { ref="refs/heads/$branch"; exists=1; }
  git -C "$m" rev-parse --verify --quiet "$ref^{commit}" >/dev/null || die "not a commit: $ref"
  if case_insensitive "$(dirname "$path")"; then
    local coll; coll="$(case_collisions "$m" "$ref")"
    if [ -n "$coll" ]; then
      printf '%s\n' "$coll" | head -5 | sed 's/^/    /'
      die "$(printf '%s\n' "$coll" | wc -l | tr -d ' ') path(s) in $ref collide by case, and this volume folds case; rename them on a case-sensitive checkout first"
    fi
  fi

  local t0; t0=$(now) created_branch=0
  if [ $exists = 1 ]; then
    git -C "$m" worktree add -q --no-checkout "$path" "$branch" || die "git worktree add failed"
  else
    git -C "$m" worktree add -q --no-checkout -b "$branch" "$path" "${OPT_BASE:-HEAD}" || die "git worktree add failed"
    created_branch=1
  fi
  rollback() {
    fail "$1"; warn "rolling back: a registered worktree with wrong contents is worse than none"
    rm -rf "$path"; git -C "$m" worktree prune >/dev/null 2>&1
    [ $created_branch = 1 ] && git -C "$m" branch -D "$branch" >/dev/null 2>&1
    json_fail $EXIT_FAIL "$1 (rolled back)"
    exit $EXIT_FAIL
  }
  good "registered worktree (no checkout)"

  # A project in a subdirectory of its repo: the snapshot is that directory,
  # so it goes back at the same offset. Tracked files outside it are few and
  # small in practice, and git writes them in the reset below.
  local pre; pre="$(golden_field "$gd" prefix)"
  local pdir="$path${pre:+/$pre}"
  [ -n "$pre" ] && say "project  $pre/ (files outside it are written by git, not cloned)"
  mkdir -p "$pdir" || rollback "could not create $pdir"
  cow_tree "$gd" "$pdir" Library || rollback "clone of the snapshot failed"
  cp -p "$gd.index" "$(git -C "$path" rev-parse --path-format=absolute --git-path index)" || rollback "could not place the index"
  local flagged; flagged="$(clear_index_flags "$path")" || rollback "could not clear assume-unchanged/skip-worktree bits"
  [ "$flagged" = 0 ] || say "cleared assume-unchanged/skip-worktree on $flagged file(s) from the snapshot's index"
  # Submodule directories came over with the snapshot, and so did their .git
  # files: a relative gitdir that is broken here, or an absolute one that is
  # the SOURCE's module repo, which would give two checkouts one submodule
  # index. Without --init-submodules, empty them, which is what `git worktree
  # add` leaves. With it, only the link goes: git takes the directory for a
  # submodule that is not checked out and leaves its files alone, and
  # submodules_link below links them to a repository of this worktree's own.
  local e p
  while IFS= read -r -d '' e; do
    case "$e" in 160000\ *) p="${e#*$'\t'}"
      if [ "${OPT_INIT_SUBMODULES:-0}" = 1 ] && [ -d "$path/$p" ] && [ ! -L "$path/$p" ]; then
        case "/$p/" in */../*|//) rollback "refusing a submodule path: $p" ;; esac
        rm -rf "${path:?}/$p/.git" || rollback "could not unlink submodule $p"
      else
        sub_empty "$path" "$p"
      fi ;;
    esac
  done < <(git -C "$path" ls-files -s -z)
  # core.checkStat=minimal: git's default stat check includes inode and ctime,
  # and a clone always has a new inode, so without this every file looks dirty
  # and git rewrites the whole tree (measured: slower than plain checkout).
  # mtime+size is what the donor's own `git status` relied on anyway.
  # submodule.recurse=false: a user's submodule.recurse=true makes reset
  # populate each submodule directory with a .git link to a repository this
  # worktree does not have yet, and fail. Submodules are set up below.
  git -C "$path" -c core.checkStat=minimal -c submodule.recurse=false reset --hard -q || rollback "git reset --hard failed"
  # checkStat pinned to default: a user's core.checkStat=minimal would stop
  # this status comparing inodes, and with it the content check described
  # below that --verify relies on outside Windows.
  local differ; differ="$(git -C "$path" -c core.checkStat=default status --porcelain --untracked-files=no | wc -l | tr -d ' ')"
  [ "$differ" = 0 ] || { git -C "$path" status --porcelain --untracked-files=no | head -5 | sed 's/^/    /'; rollback "$differ tracked file(s) still differ from $branch after reset"; }
  good "tracked tree matches $branch ($(git -C "$path" ls-files | wc -l | tr -d ' ') files) in $(( $(now) - t0 ))s"
  # reset skipped every file whose mtime and size matched the snapshot's
  # index. On macOS and Linux the status above then re-hashes every clone,
  # because its inode differs from the index's: a full content check, paid in
  # tracked bytes (65 s for 23.5 GB of LFS on macOS). Git for Windows reports
  # inode 0 and robocopy keeps timestamps, so there status passes on stat
  # alone, and a snapshot file changed without moving mtime or size (a tool
  # that restores mtimes, a coarse-timestamp race in the source) gets through.
  # --verify re-hashes every tracked file against an index with no stat data:
  # the content check Windows otherwise lacks. Elsewhere it would be a second
  # full pass that cannot find anything the status missed, so it is skipped.
  if [ "${OPT_VERIFY:-0}" = 1 ] && [ "$OS" != windows ]; then
    good "content verified: the status above re-hashed every cloned file (new inodes), so --verify has nothing to add here"
  elif [ "${OPT_VERIFY:-0}" = 1 ]; then
    local vt bad; vt=$(now)
    bad="$(fresh_index_diff "$path")" || rollback "could not build a fresh index to verify against"
    [ -z "$bad" ] || { printf '%s\n' "$bad" | head -5 | sed 's/^/    /'
                       rollback "$(printf '%s\n' "$bad" | wc -l | tr -d ' ') tracked file(s) differ by content from $branch though their stat data matched; re-seed"; }
    good "content verified against a fresh index in $(( $(now) - vt ))s"
  fi
  # The clone is directory-level, so the snapshot's untracked files came too.
  # Those .uwt-keep lists, as committed on the branch, stay: -x drops the
  # standard ignore rules but still applies -e.
  if [ "${OPT_INHERIT_UNTRACKED:-0}" = 1 ]; then warn "keeping untracked files inherited from the snapshot (--inherit-untracked)"
  else
    KEEP=(); KEPT=""
    keep_load "$(git -C "$path" show "HEAD:$KEEP_FILE" 2>/dev/null)"
    local keep_ex=() k gone="" keep_fold=""
    for k in ${KEEP[@]+"${KEEP[@]}"}; do keep_ex+=(-e "/$k"); done
    # Where the volume folds case so does git's -e, so report what it kept alike.
    [ ${#keep_ex[@]} -gt 0 ] && case_insensitive "$path" && keep_fold=fold
    [ ${#keep_ex[@]} -gt 0 ] && gone="$(git -C "$path" -c core.quotepath=false clean -xdn 2>/dev/null | sed -n 's#^Would remove \(.*\)$#\1#p' | sed 's#/$##')"
    # The patterns are anchored with a leading /, which MSYS would rewrite to
    # C:/Program Files/Git/... and so match nothing. With rewriting off a
    # /e/... path would not reach git either, hence cd rather than -C.
    (cd "$path" && MSYS_NO_PATHCONV=1 MSYS2_ARG_CONV_EXCL='*' git clean -xdfq ${keep_ex[@]+"${keep_ex[@]}"} 2>/dev/null)
    # What the clean would have removed and is still here: what was kept.
    [ -n "$gone" ] && KEPT="$(keep_matched "$path" "$gone" "$keep_fold")"
    keep_note "$branch"
  fi
  local subs; subs="$(git -C "$path" ls-files -s | grep -c '^160000 ')"
  if [ "$subs" != 0 ]; then
    if [ "${OPT_INIT_SUBMODULES:-0}" = 1 ]; then
      submodules_link "$m" "$path" "$gd"
      git -C "$path" submodule update --init --recursive -q || rollback "git submodule update --init failed"
      if [ "$SUB_CLONED" = "$subs" ]; then
        good "initialised $subs submodule(s), cloned: repositories from the main checkout, files from the snapshot"
      else
        local viarepo=$((SUB_REPOS - SUB_CLONED))
        good "initialised $subs submodule(s): $SUB_CLONED cloned, the rest checked out by git$([ $viarepo = 0 ] || echo ", $viarepo of them from a cloned repository")"
      fi
      subs=0
    else
      warn "$subs submodule(s) left uninitialised; pass --init-submodules, or run: git -C $(wpath "$path") submodule update --init --recursive"
    fi
  fi

  hydrate_library "$gd" "$pdir" || rollback "Library clone failed"
  local secs=$(( $(now) - t0 )) reg; reg="$(git -C "$path" rev-parse --path-format=absolute --show-toplevel)"
  # Agents inside the worktree need a way back to uwt, if only to remove
  # themselves. A skill this repo has not committed was cleaned out above.
  local self sd; self="$(abs_path "${BASH_SOURCE[0]}")"; sd="$(dirname "$self")"
  say ""; good "worktree ready in ${secs}s: $path"
  say "  remove it later with: $(wpath "$self") remove $(wpath "$path")"
  if [ "$(common_dir "$sd")" = "$(common_dir "$m")" ] && ! git -C "$sd" ls-files --error-unmatch "$(basename "$self")" >/dev/null 2>&1; then
    warn "the uwt skill is not committed, so the new worktree has no copy of it; commit $(skill_dir "$self")"
  fi
  [ "$OS" = windows ] && self="$(cygpath -m "$self")"
  json_ok new "{\"path\":$(json_str "$reg"),\"uwt\":$(json_str "$self"),\"project\":$(json_str "$reg${pre:+/$pre}"),\"branch\":$(json_str "$branch"),\"head\":$(json_str "$(git -C "$path" rev-parse HEAD)"),\"seconds\":$secs,\"verified\":$([ "${OPT_VERIFY:-0}" = 1 ] && echo true || echo false),\"submodules_uninitialized\":$subs,\"submodules_cloned\":$SUB_CLONED,\"kept\":$(keep_json)}"
  exit $EXIT_OK
}

# ------------------------------------------------------------------ list
# Every worktree of the repo, and whether uwt gave it its Library (the stamp
# hydrate writes). Read from git's own porcelain so it sees worktrees uwt did
# not create.
cmd_list() {
  local src="${1:-$PWD}"; [ -d "$src" ] || die "no such directory: $src"
  local m; m="$(main_worktree "$src")" || die "not a git repository or Plastic workspace: $src"
  local pre; pre="$(golden_field "$(golden_dir "$m")" prefix)"
  local wt="" head="" br="" locked=false prunable=false first=1 rows="" f
  emit() {
    local lib="$wt${pre:+/$pre}/Library" state=none gc=""
    if [ -f "$lib/.uwt-hydration.txt" ]; then state=uwt; gc="$(grep -m1 '^golden_commit=' "$lib/.uwt-hydration.txt" | cut -d= -f2-)"
    elif [ -d "$lib" ]; then state=other; fi
    local main=false; [ $first = 1 ] && main=true
    local foreign=false; [ $state = none ] || [ -z "$(foreign_build_state "$wt${pre:+/$pre}")" ] || foreign=true
    rows="$rows$([ $first = 1 ] || printf ,){\"path\":$(json_str "$wt"),\"head\":$(json_str "$head"),\"branch\":$([ -n "$br" ] && json_str "$br" || printf null),\"main\":$main,\"locked\":$locked,\"prunable\":$prunable,\"library\":\"$state\",\"foreign_build_state\":$foreign,\"golden_commit\":$([ -n "$gc" ] && json_str "$gc" || printf null)}"
    local tags="library=$state"; [ $main = true ] && tags="$tags main"
    [ $foreign = true ] && tags="$tags foreign-build-state"
    [ $locked = true ] && tags="$tags locked"; [ $prunable = true ] && tags="$tags prunable"
    printf '%s  %-28s %s\n' "$wt" "${br:-(detached ${head:0:10})}" "$tags"
    first=0
  }
  # Plastic: every workspace of this repo on this machine, main first. head
  # is the loaded changeset; a workspace on a changeset or label has no branch.
  if [ "$(vcs_of "$src")" = plastic ]; then
    while IFS= read -r wt; do
      head="cs:$(pl_head "$wt")"; br="$(pl_branch "$wt")"
      [ "$OS" = windows ] && wt="$(cygpath -m "$wt")"
      emit
    done < <(pl_workspaces "$m")
    json_ok list "[$rows]"
    exit $EXIT_OK
  fi
  while IFS= read -r -d '' f; do
    case "$f" in
      "")                  [ -n "$wt" ] && emit; wt="" head="" br="" locked=false prunable=false ;;
      "worktree "*)        wt="${f#worktree }" ;;
      "HEAD "*)            head="${f#HEAD }" ;;
      "branch "*)          br="${f#branch refs/heads/}" ;;
      locked|"locked "*)   locked=true ;;
      prunable|"prunable "*) prunable=true ;;
    esac
  done < <(git -C "$m" worktree list --porcelain -z)
  [ -n "$wt" ] && emit
  json_ok list "[$rows]"
  exit $EXIT_OK
}

# ------------------------------------------------------------------ remove
# Plastic's version of the rules below, from cmd_remove (sees its target).
# Pending changes (checkouts, adds, ...) refuse without --force; with it they
# are undone first, which releases any lock a checkout holds - deleting the
# directory alone would leave the lock on the server, held by a workspace
# that no longer exists. Edited or private files need --force, as untracked
# ones do for git. The branch is kept unless --delete-branch, and even then
# while it has changesets of its own or another workspace is on it.
remove_plastic() {
  local top; top="$(cd "$(wk_top "$target")" && pwd -P)"
  [ "$top" = "$target" ] || die "$target is inside a workspace, not its root ($top)"
  # Main holds the golden. A workspace whose recorded main has since been
  # deleted falls back to being its own main, but is not one: it may go.
  local m; m="$(main_worktree "$target")"; m="$(cd "$m" && pwd -P)"
  if [ -f "$target/.plastic/uwt/golden.txt" ] || { [ "$m" = "$target" ] && [ ! -f "$target/.plastic/uwt-main" ]; }; then
    die "refusing to remove the main workspace: $target"
  fi
  local pre; pre="$(golden_field "$(golden_dir "$target")" prefix)"
  local proj="$target${pre:+/$pre}"
  [ -f "$proj/ProjectSettings/ProjectVersion.txt" ] && require_editor_closed "$proj" remove
  local br repo keep=""; br="$(pl_branch "$target")"; repo="$(pl_repo "$target")"
  if [ "${OPT_DELETE_BRANCH:-0}" = 1 ] && [ -n "$br" ]; then
    local w
    while IFS= read -r w; do
      [ "$w" = "$target" ] || [ "$(pl_branch "$w")" != "$br" ] || keep="workspace $(wpath "$w") is on it"
    done < <(pl_workspaces "$target")
  fi
  local pend loc priv
  pend="$(pl_pending "$target" | wc -l | tr -d ' ')"; loc="$(pl_local "$target" | wc -l | tr -d ' ')"
  priv="$(pl_status "$target" --private | grep -c '^PR')"
  if [ "${OPT_FORCE:-0}" != 1 ]; then
    [ "$pend" = 0 ] || die "$target has $pend pending change(s) (checkouts, adds, moves, deletes); check them in, shelve or undo them, or pass --force to undo them"
    [ "$loc" = 0 ] && [ "$priv" = 0 ] || die "$target contains modified or private files, use --force to delete it"
  elif [ "$pend" != 0 ]; then
    cm_ undo -r "$(wpath "$target")" --silent >/dev/null 2>&1 || die "cm undo failed; $target is untouched"
    good "undid $pend pending change(s), releasing any locks they held"
  fi
  cm_ workspace delete "$(wpath "$target")" >/dev/null 2>&1 || die "cm workspace delete refused $target"
  rm -rf "$target" || die "unregistered, but could not delete $target; delete it by hand"
  # A branch with no changesets holds no work, only a name on the server.
  local deleted=false
  if [ "${OPT_DELETE_BRANCH:-0}" = 1 ] && [ -n "$br" ] && [ -z "$keep" ]; then
    local cs out
    if ! cs="$(cm_ find changeset "where branch='$br'" on repository "'$repo'" --format='{changesetid}' --nototal 2>/dev/null | tr -d '\r')"; then
      keep="could not list its changesets"
    elif [ -n "$(printf '%s' "$cs" | tr -d '[:space:]')" ]; then
      keep="it has $(printf '%s\n' "$cs" | grep -c .) changeset(s)"
    elif out="$(cm_ branch delete "br:$br@$repo" 2>&1)"; then deleted=true
    else keep="$(printf '%s' "$out" | tr -d '\r' | head -1)"; fi
  fi
  removed_msg "$target" "$br" $deleted "$keep"
  local reg="$target"; [ "$OS" = windows ] && reg="$(cygpath -m "$target")"
  json_ok remove "{\"path\":$(json_str "$reg"),\"branch\":$([ -n "$br" ] && json_str "$br" || printf null),\"branch_deleted\":$deleted}"
  exit $EXIT_OK
}

removed_msg() { # removed_msg <target> <branch> <deleted> <why kept>
  if [ -z "$2" ]; then good "removed $1"
  elif [ "$3" = true ]; then good "removed $1 and deleted branch $2"
  else good "removed $1 (branch $2 kept)"; [ -z "$4" ] || warn "kept branch $2: $4"; fi
}

# What removing worktree $1 would lose that git's own check cannot see, given
# its main worktree $2; prints nothing when it can go. Used only when the
# worktree's git dir holds submodule repositories (modules/): git refuses
# those worktrees even when clean, so uwt checks here and then forces.
#  - changes, in the worktree or any submodule (nested ones included);
#  - commits reachable from a submodule repository's branches, HEAD or
#    stashes but from none of its remotes, and absent from the main
#    worktree's copy of that repository: removal deletes the repository, and
#    those commits exist nowhere else.
submodule_loss() {
  local sl_wt="$1" sl_main="$2"
  local sl_mods; sl_mods="$(git -C "$sl_wt" rev-parse --path-format=absolute --git-path modules)" || { printf 'cannot locate its submodule repositories'; return; }
  local sl_mm; sl_mm="$(git -C "$sl_main" rev-parse --path-format=absolute --git-path modules 2>/dev/null)" || sl_mm=""
  local sl_st; sl_st="$(git -C "$sl_wt" status --porcelain --ignore-submodules=none 2>&1)" || { printf 'git status failed: %s' "$(head -1 <<<"$sl_st")"; return; }
  if [ -n "$sl_st" ]; then
    printf "'%s' contains modified or untracked files (%s), use --force to delete it" "$sl_wt" "$(head -1 <<<"$sl_st" | cut -c4-)"; return
  fi
  local sl_head sl_gd sl_name sl_ref sl_left sl_miss sl_n sl_i
  while IFS= read -r sl_head; do
    sl_gd="${sl_head%/HEAD}"
    [ -d "$sl_gd/objects" ] && [ -d "$sl_gd/refs" ] || continue
    sl_name="${sl_gd#"$sl_mods"/}"
    sl_n="$(git --git-dir="$sl_gd" reflog show --format=%H refs/stash 2>/dev/null | wc -l | tr -d ' ')"
    while IFS= read -r sl_ref; do
      [ -n "$sl_ref" ] || continue
      git --git-dir="$sl_gd" rev-parse -q --verify "$sl_ref^{commit}" >/dev/null || continue   # e.g. an unborn HEAD
      sl_left="$(git --git-dir="$sl_gd" rev-list "$sl_ref" --not --remotes -- 2>&1)" \
        || { printf 'cannot read submodule %s: %s' "$sl_name" "$(head -1 <<<"$sl_left")"; return; }
      [ -n "$sl_left" ] || continue
      if [ -n "$sl_mm" ] && [ -d "$sl_mm/$sl_name/objects" ]; then
        sl_miss="$(git --git-dir="$sl_mm/$sl_name" cat-file --batch-check='%(objectname)' <<<"$sl_left" 2>/dev/null)" \
          && sl_left="$(sed -n 's/ missing$//p' <<<"$sl_miss")"
        [ -n "$sl_left" ] || continue
      fi
      case "$sl_ref" in
        refs/heads/*) sl_ref="branch ${sl_ref#refs/heads/}" ;;
        HEAD)         sl_ref="its detached HEAD" ;;
        *)            sl_ref="a stash" ;;
      esac
      printf "submodule %s has %s commit(s) on %s that are on no remote and not in the main worktree's copy, use --force to delete them" \
        "$(printf '%s' "$sl_name" | sed 's#/modules/#/#g')" "$(wc -l <<<"$sl_left" | tr -d ' ')" "$sl_ref"
      return
    done < <(git --git-dir="$sl_gd" for-each-ref --format='%(refname)' refs/heads
             echo HEAD
             for ((sl_i = 0; sl_i < sl_n; sl_i++)); do echo "refs/stash@{$sl_i}"; done)
  done < <(find "$sl_mods" -type f -name HEAD 2>/dev/null)
}

# git worktree remove, behind the editor interlock: deleting a Library an
# editor has mapped fails half-way on Windows and pulls it out from under the
# editor elsewhere. git's own rules stand: a dirty worktree needs --force, a
# locked one needs `git worktree unlock` first, and the branch is kept. A
# worktree with submodule repositories, which git refuses even when clean, is
# removed when submodule_loss finds nothing to lose; still never a locked one.
# --delete-branch deletes it as `git branch -d` would: only when merged into
# the main worktree's HEAD or its upstream, so never a branch with work.
cmd_remove() {
  local target="${1:-}"; [ -n "$target" ] || die "usage: uwt remove PATH [--force] [--delete-branch] [--json]"
  target="$(abs_path "$target")"
  [ -d "$target" ] || die "no such directory: $target (a worktree deleted by hand is cleaned up by: git worktree prune)"
  # pwd -P throughout: git reports the resolved path (/private/var on macOS,
  # where the temp dir is /var -> /private/var), so a logical one never matches.
  target="$(cd "$target" && pwd -P)"
  [ "$(vcs_of "$target")" = plastic ] && remove_plastic
  local reg; reg="$(git -C "$target" rev-parse --path-format=absolute --show-toplevel 2>/dev/null)" || die "not a git worktree: $target"
  local top; top="$(cd "$reg" && pwd -P)"
  [ "$top" = "$target" ] || die "$target is inside a worktree, not its root ($top)"
  local m; m="$(main_worktree "$target")"; m="$(cd "$m" && pwd -P)"
  [ "$m" = "$target" ] && die "refusing to remove the main worktree: $target"
  local pre; pre="$(golden_field "$(golden_dir "$target")" prefix)"
  local proj="$target${pre:+/$pre}"
  [ -f "$proj/ProjectSettings/ProjectVersion.txt" ] && require_editor_closed "$proj" remove
  local br; br="$(git -C "$target" branch --show-current 2>/dev/null)"
  local ff=() out
  if [ "${OPT_FORCE:-0}" = 1 ]; then ff=(--force)
  elif [ -d "$(git -C "$target" rev-parse --path-format=absolute --git-path modules 2>/dev/null)" ]; then
    out="$(submodule_loss "$target" "$m")"
    [ -z "$out" ] || die "git worktree remove refused: $out"
    ff=(--force)   # one --force: a locked worktree is still refused
  fi
  out="$(git -C "$m" worktree remove ${ff[@]+"${ff[@]}"} "$target" 2>&1)" \
    || die "git worktree remove refused: $(printf '%s' "$out" | sed 's/^fatal: //' | head -1)"
  local deleted=false keep=""
  if [ "${OPT_DELETE_BRANCH:-0}" = 1 ] && [ -n "$br" ]; then
    if out="$(git -C "$m" branch -d "$br" 2>&1)"; then deleted=true
    else keep="$(printf '%s' "$out" | sed 's/^error: //' | head -1)"; fi
  fi
  removed_msg "$target" "$br" $deleted "$keep"
  json_ok remove "{\"path\":$(json_str "$reg"),\"branch\":$([ -n "$br" ] && json_str "$br" || printf null),\"branch_deleted\":$deleted}"
  exit $EXIT_OK
}

# ------------------------------------------------------------------ measure
# Private disk per worktree, against every other worktree of the repo and the
# golden. The measuring itself is a platform helper (C# through PowerShell on
# Windows, Python elsewhere) because it needs physical extent ioctls; which
# trees count, and the output, are decided here so every platform agrees.
cmd_measure() {
  local anchor; anchor="$(project_root "$PWD")" || exit $EXIT_FAIL
  local m; m="$(main_worktree "$anchor")" || die "not a git repository or Plastic workspace"
  local gd; gd="$(golden_dir "$anchor")"
  local here; here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
  # Every tree that may share blocks: each worktree, named by its directory
  # (de-duplicated), and the golden.
  local names=() dirs=() wt n i
  while IFS= read -r wt; do
    [ -d "$wt" ] || continue
    n="$(printf '%s' "${wt##*/}" | tr -c 'A-Za-z0-9._-' '-')"; i=2
    while printf '%s\n' ${names[@]+"${names[@]}"} | grep -qxF -- "$n"; do n="${n%-[0-9]*}-$i"; i=$((i+1)); done
    names+=("$n"); dirs+=("$(cd "$wt" && pwd -P)")
  done < <(if [ "$(vcs_of "$m")" = plastic ]; then pl_workspaces "$m"; else git -C "$m" worktree list --porcelain | sed -n 's/^worktree //p'; fi)
  local gdp=""; golden_ok "$gd" && { gdp="$(cd "$gd" && pwd -P)"; names+=(golden); dirs+=("$gdp"); }
  [ ${#dirs[@]} -ge 2 ] || die "nothing to compare: one worktree and no golden"

  # Targets: the worktree containing each PATH, or the golden itself.
  local targets="" p top k
  for p in "$@"; do
    top="$(cd "$p" 2>/dev/null && pwd -P)" || die "no such directory: $p"
    if [ "$top" != "$gdp" ]; then
      top="$(wk_top "$top")" || die "not a worktree, nor the golden: $p"
      top="$(cd "$top" && pwd -P)"
    fi
    n=""; for k in "${!dirs[@]}"; do [ "${dirs[$k]}" = "$top" ] && n="${names[$k]}"; done
    [ -n "$n" ] || die "not a worktree of this repo: $p"
    targets="$targets;$n"
  done
  local args=(); for k in "${!dirs[@]}"; do args+=("${names[$k]}=$(wpath "${dirs[$k]}")"); done

  local opts=() out rc
  case "$OS" in
    windows)
      local ps; ps="$(command -v pwsh || command -v powershell)" || die "PowerShell not found"
      [ -n "$targets" ] && opts+=(-Target "${targets#;}"); [ -n "${OPT_BY:-}" ] && opts+=(-By "$OPT_BY"); [ "$JSON" = 1 ] && opts+=(-Json)
      out="$(MSYS2_ARG_CONV_EXCL='*' "$ps" -NoProfile -ExecutionPolicy Bypass -File "$(wpath "$here/measure.ps1")" ${opts[@]+"${opts[@]}"} "${args[@]}" 2>&1)"; rc=$? ;;
    darwin|linux)
      local py; py="$(command -v python3)" || die "python3 not found"
      [ -n "$targets" ] && opts+=(--target "${targets#;}"); [ -n "${OPT_BY:-}" ] && opts+=(--by "$OPT_BY"); [ "$JSON" = 1 ] && opts+=(--json)
      out="$("$py" "$here/measure.py" ${opts[@]+"${opts[@]}"} "${args[@]}" 2>&1)"; rc=$? ;;
    *) die "unsupported OS: $(uname -s)" ;;
  esac
  [ $rc = 0 ] || die "measure failed: $(printf '%s' "$out" | tail -3)"
  if [ "$JSON" = 1 ]; then json_ok measure "$out"; else say "$out"; fi
  exit $EXIT_OK
}

# ------------------------------------------------------------------ cli
usage() {
  cat <<EOF
uwt - cheap Unity git worktrees (or Plastic workspaces) via copy-on-write

  uwt doctor  [PATH]                      prove this volume clones; show golden state
  uwt seed    [PATH] [--force]            snapshot the project + Library (editor CLOSED)
  uwt new     BRANCH [--path DIR] [--base REF] [--inherit-untracked]
              [--init-submodules] [--verify] [--json]
                                          git worktree add + clone the snapshot + hydrate;
                                          untracked files are cleaned except the paths
                                          listed in a committed .uwt-keep
  uwt hydrate [PATH] [--force] [--json]   give an existing worktree a Library from the golden;
                                          one that has a Library is left alone (exit 0)
  uwt list    [PATH] [--json]             the repo's worktrees and where each Library came from
  uwt remove  PATH [--force] [--delete-branch] [--json]
                                          git worktree remove, behind the editor interlock;
                                          --delete-branch only if the branch holds no work
  uwt measure [PATH...] [--by N] [--json] private disk of each worktree and the golden
                                          (default: all), by physical-block overlap

Plastic workspaces: BRANCH is a branch path (/main/task); a bare name is a
  child of the current branch. --base takes cs:N, lb:NAME or br:/path.
  --init-submodules is git only.
Golden location: <repo>/.git/uwt/golden, <main workspace>/.plastic/uwt/golden,
  or \$UWT_CACHE_ROOT/golden.
--json: human output goes to stderr; stdout carries one record,
  {"status":"ok","command":...,"value":...} or {"status":"error","exit":N,"message":...},
  the latter with "reason" where there is one: no_golden, editor_busy,
  unsupported_volume, different_volume, other_project, clone_copied.
Exit codes: 0 ok, 2 failure, 3 refused (an editor is using the project).
EOF
}

OPT_FORCE=0; OPT_DELETE_BRANCH=0; OPT_INHERIT_UNTRACKED=0; OPT_PATH=""; OPT_BASE=""; OPT_VERIFY=0; OPT_INIT_SUBMODULES=0; OPT_JSON=0; OPT_BY=""
POS=()
CMD="${1:-help}"; shift || true
while [ $# -gt 0 ]; do
  case "$1" in
    --force)             OPT_FORCE=1 ;;
    --delete-branch)     OPT_DELETE_BRANCH=1 ;;
    --inherit-untracked) OPT_INHERIT_UNTRACKED=1 ;;
    --verify)            OPT_VERIFY=1 ;;
    --init-submodules)   OPT_INIT_SUBMODULES=1 ;;
    --json)              OPT_JSON=1 ;;
    --path)              shift; OPT_PATH="${1:?--path needs a value}" ;;
    --path=*)            OPT_PATH="${1#--path=}" ;;
    --base)              shift; OPT_BASE="${1:?--base needs a value}" ;;
    --base=*)            OPT_BASE="${1#--base=}" ;;
    --by)                shift; OPT_BY="${1:?--by needs a value}" ;;
    --by=*)              OPT_BY="${1#--by=}" ;;
    -h|--help)           usage; exit 0 ;;
    --*)                 die "unknown option: $1" ;;
    *)                   POS+=("$1") ;;
  esac
  shift
done
if [ "$OPT_JSON" = 1 ]; then
  case "$CMD" in list|new|hydrate|remove|measure) exec 3>&1 1>&2; JSON=1 ;; *) die "--json is supported by list, new, hydrate, remove and measure" ;; esac
fi
case "$CMD" in
  doctor)  cmd_doctor  "${POS[@]:-}" ;;
  seed)    cmd_seed    "${POS[@]:-}" ;;
  hydrate) cmd_hydrate "${POS[@]:-}" ;;
  new)     cmd_new     "${POS[@]:-}" ;;
  list)    cmd_list    "${POS[@]:-}" ;;
  remove)  cmd_remove  "${POS[@]:-}" ;;
  measure) cmd_measure ${POS[@]+"${POS[@]}"} ;;
  help|-h|--help) usage; exit 0 ;;
  *)       usage; die "unknown command: $CMD" ;;
esac
