# unity-worktree-cow: Unity Version Control (Plastic)

uwt picks git or Plastic by the nearest `.git` or `.plastic` above the
project. `cm` must be on `PATH` and the server reachable. The commands, exit
codes and JSON are the same as for git, with these differences.

## Using it

- **`new BRANCH`** takes a branch path (`/main/task`); a bare name is a child
  of the current branch. A missing branch is created **on the server**, where
  the team sees it, from `--base` (`cs:N`, `lb:NAME`, `br:/path`; default the
  current changeset). The workspace is named after its directory, which must
  be unused as a workspace name on the machine.
- **`seed` refuses pending changes** (checkouts, adds, moves, deletes,
  merges). Edits without a checkout only warn, as with git.
- **Pass `--verify` to `new` on every OS.** cm never re-hashes a clone, so
  without it a snapshot file changed behind matching mtime and size gets
  through. It refuses where `eolconversion.conf` is in effect.
- **`remove`** needs `--force` for pending changes, edits or private files,
  and undoes them first, which releases their locks. It refuses the main
  workspace (the one holding the golden). `--delete-branch` deletes the server
  branch only when it has no changesets and no other workspace is on it.
- **Untracked files**: `new` deletes private and ignored files except those a
  checked-in `.uwt-keep` lists.
- **Unity Cloud** repositories work the same as a local server. Organizations
  are addressed as `org@unity` (not the older `org@cloud`) and keep repos
  under a project, `Project/Repo@org@unity`; the project must exist in the
  Unity Cloud dashboard before `cm` can create a repo in it.
- **Not supported:** partial (Gluon) and dynamic workspaces, which are
  refused. `--init-submodules` is git only; Xlinks are left to cm and are
  untested.

## How it works

- **The golden** is `<main workspace>/.plastic/uwt/golden`, with the
  workspace's `plastic.wktree` and `plastic.selector` beside it. The wktree is
  cm's equivalent of git's index: mtime and size per file, trusted without a
  rehash. Workspaces are independent, so the seeded one is main; workspaces uwt
  creates point back to it in `.plastic/uwt-main`, and one made by hand finds
  it among the repo's workspaces.
- **`new`**: `cm workspace create` into an empty directory (its own name and
  GUID), clone the snapshot, place the snapshot's wktree and selector (never
  `plastic.workspace`), `cm undo -r` to the snapshot's changeset, `cm switch`,
  require zero pending or local changes, delete private and ignored files
  except those `.uwt-keep` lists, hydrate. A new branch is created only once
  the workspace is known good. Rolls back on failure, branch included.
- **Why `seed` refuses pending changes**: the wktree would carry them, and
  any exclusive lock a checkout holds, into every workspace. Edits hidden by
  `hidden_changes.conf` do not carry over either: `cm undo` ignores them, so
  `new` deletes them and undo restores the file.
- **`--verify`** hashes every controlled file against the server's MD5.
  Converted text files under `eolconversion.conf` cannot match those hashes.

On a 41.5k-file project a new workspace cost 353 MiB and ~10 s, and opened
with 0 assets imported. Tested by the suite on ReFS, APFS and btrfs, against a
local server and Unity Cloud; end to end with a real project (seed, `new`,
editor open) on Windows only.
