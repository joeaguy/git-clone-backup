# git-clone-backup

Backs up everything in a git clone that its remotes cannot give back, and
generates a script that re-clones the repository and restores it.

```sh
git-clone-backup ~/proj/thing             # writes thing-DATE.tar.gz and thing-DATE.restore.sh
git-clone-backup --verify ~/proj/thing    # ...and test-restore it
git-clone-backup -n ~/proj/thing          # just show what would be saved

./thing-DATE.restore.sh --summary         # what is in this backup?
./thing-DATE.restore.sh ~/proj/thing      # restore it
./thing-DATE.restore.sh --patches DIR     # just give me the changes as patches
```

Add `-v` to either command to see each step and every file.

Keep the two files together. (The archive also holds a copy of the script and
`SUMMARY.txt`.) Run `git-clone-backup --help` for all options.

Requirements: Linux or macOS, Bash 3.2+, git 2.29+, tar. The source repository
is never modified.

## What is saved

- Commits, branches, tags, notes and other refs no remote has
- Stashes, reflogs, and commits only they reach
- Staged, unstaged, deleted and untracked files, empty directories, and ignored
  files (skip those with `--no-ignored`, or some of them with `--exclude`)
- Linked worktrees, restored at the same path *relative to* the main clone
- Merges, rebases, cherry-picks, reverts and bisects in progress
- Configuration, remotes, hooks, `info/*`, sparse checkout, rerere, and whatever
  else is in the git directory
- Submodules (even if not checked out) and nested clones, by the same rules
- Git LFS content for unpushed files
- Shallow, partial, single-branch and bare clones

Anything fetchable from *any* configured remote is left out. If a remote other
than origin cannot be contacted, what only it has is included, with a warning.

## Patches

Unpushed commits, stashes and uncommitted changes are also stored as patches. If
the remotes no longer have the history the backup builds on, that repository (or
submodule) is left as a plain clone of what its remotes have now, the restore
exits with status 4, and its changes are written to `TARGET_DIR.patches`:

- `.mbox` files for `git am`, keeping authors and messages
- `.diff` files for `git apply`, including one combined diff per branch
- modified, untracked and ignored files, whole
- config, hooks and other git metadata, and every object only the backup has

`README.txt` there lists them with the commands to use. Applying is left to you,
since patches can conflict with newer history. Commits reachable only from
reflogs get no patches. Merge commits are only in the combined diffs.

Patches inevitably contain the few fetchable lines around a change, and binary
patches may contain the old version of a file. `--no-patches` leaves them out.

## Large repositories

`-v` shows how long each step takes. Worktrees are scanned one at a time, and
each costs about as much as a `git status` that lists ignored files. Then they
are all scanned again, to make sure nothing changed during the backup. Meanwhile
all fetchable history is walked in the background, so that individual files and
trees the remotes already have are left out too. Archives are compressed with
`pigz` (parallel gzip) when it is installed.

What can be traded away for speed:

| Option | Saves | Cost |
| --- | --- | --- |
| `--no-ignored` | archiving build output, dependencies and caches | they must be regenerated |
| `--exclude PATTERN` | the same, for chosen ignored paths | those must be regenerated |
| `--no-recheck` | the second scan of every worktree | a file changed mid-backup may be saved half-written, or out of step with the rest |
| `--fast-objects` | the walk of all fetchable history | the object pack may hold files and trees the remotes also have (never whole commits) |
| `--fast-compress` | compression time | a larger archive |
| no `--verify` | a whole test restore | no proof that it restores |

A backup fails with "changed during the backup" when something keeps writing
files in a worktree, such as a server writing logs. Its message names the first
changed file. Leave out ignored files like that with `--exclude` (for example
`--exclude 'server/*/logs'`), or stop what writes them.

## Limits

- **An exact restore needs the remotes to keep the history the backup builds
  on.** If it is deleted or rewritten away, see Patches above.
- **Archives may contain credentials and are not encrypted.** Files are created
  readable only by you, and likely credentials (a guess from file and config
  names) need confirmation or `--allow-secrets`.
- **Only restore backups you trust.** Hooks do not run during a restore, but
  restored hooks, filters and configuration can run from then on.
- Things outside the clone are not saved: global git config, credentials, SSH
  keys, hooks or excludes stored elsewhere. Known references get a warning.
- Not reproduced: unreachable objects, pack layout, ownership, extended
  attributes, and for unmodified files, timestamps and modes beyond executable.
- Filter drivers (such as LFS) are trusted to regenerate unmodified files.
- Restoring a shallow clone downloads full history before re-applying the cut.
- Absolute paths inside configuration or ignored files (such as virtualenvs) are
  not rewritten.
- Restoring needs a git that understands the repository's extensions.
- Repositories in the reftable format need git 2.45+, and `--no-reflogs` is
  refused for them.
- Unsupported, with an error: `core.worktree`, and bare repositories used with
  `--work-tree` (`--git-data-only` saves all but the files of the latter).
  Unsupported, with a warning: a custom `lfs.storage`.

## Tests

`tests/run.sh` round-trips clones in many states and compares the results.
`BASH_UNDER_TEST=/path/to/bash` selects another Bash. `tests/lint.sh` runs ShellCheck.
GitHub Actions runs both on Linux, macOS, Bash 3.2 and an old git.

## License

Copyright (C) 2026 Joseph Annino. Licensed under the GNU General Public License,
version 2 or (at your option) any later version; see [LICENSE](LICENSE). It comes
with no warranty.
