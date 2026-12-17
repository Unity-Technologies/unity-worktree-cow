# Contributing

Issues are welcome. Pull requests are not accepted.

## Issues

Report bugs, ask questions and suggest changes in
[issues](https://github.com/Unity-Technologies/unity-worktree-cow/issues).
A useful bug report has:

- the release you installed (the tag, such as `v0.3.5`)
- OS, and the filesystem of the project's volume and of the cache root
- Unity version, and the package involved if one is
- the command you ran and its output; `doctor` output, and the `--json`
  record where the command has one
- what you expected instead

## Pull requests

This repository is published from an internal source, one commit per release,
so a change merged here would be overwritten by the next release. Describe the
change in an issue instead: the steps to reproduce, the paths involved, what you
measured. We make the change, test it on the platforms the tool supports and
ship it in a release.

The release notes name the issue and credit whoever reported it, and the issue
is closed with a comment naming the release that fixed it.
