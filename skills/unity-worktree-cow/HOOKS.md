# unity-worktree-cow: worktree hooks and setup scripts

Tools that make a worktree per agent can make uwt worktrees in one of two
ways. A tool that lets a hook replace its `git worktree add` (Claude Code)
can call `new`. A tool that only runs a setup script after making the
worktree itself (Cursor, T3 Code) can call `hydrate`. Either way, seed first.
The worktrees must also be on the golden's volume.

## Claude Code: `WorktreeCreate` and `WorktreeRemove`

With a `WorktreeCreate` hook, Claude Code runs the hook instead of
`git worktree add` for `claude --worktree`, for subagents with
`isolation: worktree` and for background sessions. The hook prints the new
worktree's path as the last line of stdout. `WorktreeRemove` runs when such a
session removes its worktree.

`.claude/hooks/uwt-worktree.sh`, committed beside the skill:

```bash
#!/usr/bin/env bash
# Claude Code WorktreeCreate / WorktreeRemove hook: worktrees from uwt.
set -uo pipefail
uwt="$CLAUDE_PROJECT_DIR/.claude/skills/unity-worktree-cow/scripts/unity-worktree-cow.sh"
in="$(cat)"
field() { printf '%s' "$in" | sed -n "s/.*\"$1\" *: *\"\([^\"]*\)\".*/\1/p"; }

case "$(field hook_event_name)" in
  WorktreeCreate)
    # Branch worktree-<name>, as Claude Code names its own; uwt's default path
    # is <repo>-worktree-<name>, beside the repo.
    out="$(cd "$CLAUDE_PROJECT_DIR" && bash "$uwt" new "worktree-$(field name)" --json)"; rc=$?
    path="$(printf '%s' "$out" | sed -n 's/.*"path":"\([^"]*\)".*/\1/p')"
    if [ $rc != 0 ] || [ -z "$path" ]; then
      printf '%s\n' "$out" >&2
      [ $rc != 0 ] && exit $rc
      exit 2
    fi
    printf '%s\n' "$path" ;;
  WorktreeRemove)
    p="$(field worktree_path)"; p="${p//\\\\/\\}"
    bash "$uwt" remove "$p" --force --delete-branch --json >&2 ;;
esac
```

`.claude/settings.json`:

```json
{
  "hooks": {
    "WorktreeCreate": [
      { "hooks": [ { "type": "command", "shell": "bash", "timeout": 600,
                     "command": "bash \"$CLAUDE_PROJECT_DIR/.claude/hooks/uwt-worktree.sh\"" } ] }
    ],
    "WorktreeRemove": [
      { "hooks": [ { "type": "command", "shell": "bash", "timeout": 600,
                     "command": "bash \"$CLAUDE_PROJECT_DIR/.claude/hooks/uwt-worktree.sh\"" } ] }
    ]
  }
}
```

- **Failures stop the worktree.** Claude Code shows the hook's stderr, which
  includes uwt's reason (`no_golden`: run `seed`). There is deliberately no
  fallback to `git worktree add`: a worktree without the golden's `Library/`
  reimports every asset on first open.
- **Removal** passes `--force` because Claude Code removes a worktree only
  when it is clean or the user chose to. The editor interlock still refuses
  (exit 3), and the worktree is kept. `--delete-branch` deletes the branch
  only if it holds no work.
- **Subagent worktrees are kept** when the subagent finishes; Claude Code does
  not remove them. Clean up with `$uwt list`, then
  `$uwt remove PATH --delete-branch`.
- **`.worktreeinclude` is not applied** to a hook's worktree. `new` cleans
  untracked files from the snapshot; list the ones a worktree needs in
  `.uwt-keep`.
- **Windows:** `"shell": "bash"` runs the hook in Git Bash, and Claude Code
  takes the `E:/...` path uwt prints as is.

## Tools that make the worktree: `hydrate` in the setup script

Run in the new worktree, after the tool's `git worktree add`:

```bash
bash .claude/skills/unity-worktree-cow/scripts/unity-worktree-cow.sh hydrate --json
```

A worktree that already has a `Library/` is left alone (exit 0), so the
script can run any number of times. Only the `Library/` is shared: the tool
writes a full checkout, where `new` would have cloned it (see the cost model
in `DETAILS.md`).

On Windows a setup script usually runs in PowerShell or cmd, where a bare
`bash` can be WSL's launcher. Name Git's:

```powershell
& "$env:ProgramFiles\Git\bin\bash.exe" .claude/skills/unity-worktree-cow/scripts/unity-worktree-cow.sh hydrate --json
```

```bat
"%ProgramFiles%\Git\bin\bash.exe" .claude/skills/unity-worktree-cow/scripts/unity-worktree-cow.sh hydrate --json
```

The tool's worktree directory must be on the golden's volume, or `hydrate`
refuses with `different_volume`:

- **Cursor** puts worktrees under `~/.cursor/worktrees`, and the location
  cannot be changed. That works where the home directory and the repo share a
  volume (macOS, as a rule), but not on Windows with the repo on a Dev Drive.
  In `.cursor/worktrees.json`:
  `{ "setup-worktree-unix": ["bash .claude/skills/unity-worktree-cow/scripts/unity-worktree-cow.sh hydrate"] }`.
- **T3 Code** lets you set the location under Settings → Worktrees; choose a
  directory on the repo's volume. Add the command to `scripts` in `t3.json`
  with `"runOnWorktreeCreate": true` and `"async": false`, so the agent waits
  for the `Library/`. On Windows it runs in PowerShell: use the line above.
