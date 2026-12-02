#!/usr/bin/env bash
# SPDX-License-Identifier: GPL-2.0-or-later
# Copyright (C) 2026 Joseph Annino
# End-to-end tests: build a clone in a known state, back up, restore, compare.
# Usage: tests/run.sh [test-name...]    (set BASH_UNDER_TEST to try another bash)
set -euo pipefail
export LC_ALL=C
HERE=$(cd "$(dirname "$0")" && pwd -P)
TOOL=$HERE/../git-clone-backup
SH=${BASH_UNDER_TEST:-bash}
T=$(mktemp -d "${TMPDIR:-/tmp}/gcb-tests.XXXXXX")
T=$(cd "$T" && pwd -P)
trap 'rm -rf -- "${T:?}"' EXIT
export HOME=$T/home GIT_CONFIG_NOSYSTEM=1
mkdir -p "$HOME"
git config --global user.name Test
git config --global user.email test@example.com
git config --global init.defaultBranch main
git config --global protocol.file.allow always
git config --global advice.detachedHead false
# Background maintenance would change clones while they are being compared. Run
# it in the foreground rather than turn it off, so the tool must still avoid it.
git config --global maintenance.autoDetach false
git config --global gc.autoDetach false

fail() { echo "    FAIL: $*"; exit 1; }
ok() { "$@" || fail "$*"; }

commit() { echo "$2" >"$1"; git add "$1"; git commit -qm "$2"; }

# new_clone DIR: creates $D/origin and a clone at $D/src/clone
new_clone() {
  D=$1
  mkdir -p "$D/src" "$D/out" "$D/dst/deep"
  git init -q "$D/origin"
  (cd "$D/origin"
   git config uploadpack.allowFilter true
   mkdir dir; commit a one; commit dir/b two; commit c three; commit "sp ace" four
   git branch feature; git tag v1)
  git clone -q "file://$D/origin" "$D/src/clone"
  cd "$D/src/clone"
}

sum() { if command -v sha256sum >/dev/null; then sha256sum; else shasum -a 256; fi | cut -c1-16; }

# Every file outside git metadata: type, executable bits, content
tree_print() {
  (cd "$1" && find . -name .git -prune -o -print | sort | while IFS= read -r f; do
    if [ -L "$f" ]; then echo "L $f $(readlink "$f")"
    elif [ -d "$f" ]; then echo "D $f"
    else echo "F $f $(sum <"$f") $(ls -ld "$f" | cut -c1-10)"; fi
  done)
}
# Git-visible state of one worktree
git_print() {
  (cd "$1"
   echo "HEAD $(git symbolic-ref -q HEAD || git rev-parse HEAD)"
   git for-each-ref --format='%(objectname) %(refname) %(symref)'
   echo "-- index"; git ls-files -s -v; git ls-files -u
   echo "-- status"; git status --porcelain=v2 --branch --untracked-files=all --ignored
   echo "-- stash"; git stash list --format='%H %gd %gs %ct'
   echo "-- reflog"; git reflog --all --format='%H %gd %gs'
   echo "-- config"; git config --local --list | sort
   echo "-- worktrees"; git worktree list --porcelain | sed "s#$2##"
   echo "-- fsck"; git fsck --connectivity-only 2>&1 | grep -v dangling || true)
}

# snapshot of raw source bytes, to prove the tool is read-only. Without dates:
# ls shows the year for files dated in the future, which a clock correction
# (frequent under WSL) can cause. Modification times are checked with -newer.
raw_print() {
  (cd "$1" && find . -type f -print0 | xargs -0 ls -ln -- | awk '{$6 = $7 = $8 = ""; print}' | sort
   find . -type f -print0 | xargs -0 cat | sum)
}

backup() { # extra args
  raw_print "$D/src" >"$D/raw1"
  : >"$D/marker"
  "$SH" "$TOOL" -o "$D/out" "$@" "$D/src/clone" >"$D/log" 2>&1 || { cat "$D/log"; fail "backup exited $?"; }
  raw_print "$D/src" >"$D/raw2"
  ok diff "$D/raw1" "$D/raw2"
  find "$D/src" -newer "$D/marker" ! -type d >"$D/newer"
  [ ! -s "$D/newer" ] || { cat "$D/newer"; fail "backup modified the source"; }
  ARCHIVE=$(ls "$D"/out/*.tar.gz)
  SCRIPT=$(ls "$D"/out/*.restore.sh)
  mkdir -p "$D/x"; tar -xzf "$ARCHIVE" -C "$D/x"
  X=$(echo "$D"/x/*)
}
restore() {
  "$SH" "$SCRIPT" "$D/dst/deep/clone" >"$D/rlog" 2>&1 || { cat "$D/rlog"; fail "restore exited $?"; }
}
same() { # relative worktree path(s)
  for w in "$@"; do
    tree_print "$D/src/$w" >"$D/t1"; tree_print "$D/dst/deep/$w" >"$D/t2"
    diff "$D/t1" "$D/t2" || fail "files differ in $w"
    git_print "$D/src/$w" "$D/src" >"$D/g1"; git_print "$D/dst/deep/$w" "$D/dst/deep" >"$D/g2"
    diff "$D/g1" "$D/g2" || fail "git state differs in $w"
  done
}
roundtrip() { backup --allow-secrets; restore; same clone; }
summary_has() { grep -q -- "$1" "$X/SUMMARY.txt" || { cat "$X/SUMMARY.txt"; fail "summary lacks: $1"; }; }
pack_objects() { git index-pack --stdin <"$X/repos/0/objects.pack" >/dev/null; } # in a repo

# ------------------------------------------------------------------ tests

t_clean() {
  new_clone "$1"; backup; restore; same clone
  [ ! -e "$X/repos/0/objects.pack" ] || fail "clean clone produced a pack"
  [ ! -e "$X/repos/0/patches" ] || fail "clean clone produced patches"
  [ ! -e "$X/repos/0/wt/0/files.tar" ] || fail "clean clone produced files"
}

t_everything() {
  new_clone "$1"
  git checkout -q -b local; commit a local1; commit new local2
  git tag -a -m annotated lt; git tag light; git notes add -m note
  git branch -d -q feature 2>/dev/null || true
  git config branch.local.description "some thing"
  git config alias.zz 'status -s'
  printf '#!/bin/sh\nexit 0\n' >.git/hooks/pre-commit; chmod +x .git/hooks/pre-commit
  echo 'excluded' >>.git/info/exclude
  echo s1 >a; git stash -q -m "first stash"
  echo s2 >a; git add a; echo s2w >a; echo u >unt; git stash -q -u -m "second"
  echo staged >a; git add a; echo unstaged >a
  git rm -q --cached c; rm dir/b
  printf 'crlf\r\n\0bin' >"new file"
  nl=$(printf 'new\nline'); echo x >"$nl"
  echo x >-dash; echo x >'q"uo\te'; echo x >@at
  ln -s a link; ln -s nowhere dangling
  mkdir -p empty/nested 'untracked dir'; echo y >'untracked dir/y'; chmod 600 'untracked dir/y'
  echo z >exe; chmod 755 exe
  printf '*.ig\nbuild/\n' >.gitignore; echo i >x.ig; mkdir build; echo o >build/o; echo no >excluded
  git add -N new\ file
  backup; restore; same clone
  summary_has 'second stash\|second'; summary_has 'unpushed commit'; summary_has pre-commit
  summary_has 'build/'; summary_has 'refs/tags/lt'; summary_has local2
  cmp .git/info/exclude "$D/dst/deep/clone/.git/info/exclude"
  ok test -x "$D/dst/deep/clone/.git/hooks/pre-commit"
  cd "$D/dst/deep/clone"; git stash pop -q 2>/dev/null || true
}

t_no_ignored() {
  new_clone "$1"; printf '*.ig\nbuild/\n' >.git/info/exclude; echo i >x.ig; mkdir build; echo o >build/o; echo u >unt
  mkdir build/emptyd; git init -q build/nest
  backup --no-ignored; restore
  ok test -f "$D/dst/deep/clone/unt"
  [ ! -e "$D/dst/deep/clone/x.ig" ] && [ ! -e "$D/dst/deep/clone/build" ] || fail "ignored files were restored"
  summary_has 'Ignored files left out: 3'
}

t_worktrees() {
  new_clone "$1"
  git worktree add -q ../wt-a -b wa; git worktree add -q --detach ../wt-b; git worktree add -q inner -b wi
  (cd ../wt-a; commit w w1; echo m >a; echo n >n; git add n; echo s >c; git stash -q)
  (cd ../wt-b; commit det detached1; mkdir ed)
  (cd inner; echo in >a; echo in2 >in2)
  git worktree lock --reason "keep it" ../wt-b
  git worktree add -q ../gone -b gone; rm -rf ../gone
  git config extensions.worktreeConfig true; (cd ../wt-a; git config --worktree some.key val)
  backup; restore; same clone wt-a wt-b clone/inner
  ok grep -q 'keep it' "$D/dst/deep/clone/.git/worktrees/wt-b/locked"
  ok test "$(git -C "$D/dst/deep/wt-a" config some.key)" = val
  # from inside a linked worktree
  "$SH" "$TOOL" -n "$D/src/wt-a" >"$D/wt-a.out" 2>/dev/null
  grep -q 'Worktree ../wt-b' "$D/wt-a.out" || fail "not usable from a worktree"
}

t_merge_conflict() {
  new_clone "$1"
  git checkout -q -b x; commit a xx; git checkout -q main; commit a mm
  git merge -q x >/dev/null 2>&1 || true
  ok test -f .git/MERGE_HEAD
  backup; restore; same clone; summary_has 'In progress: merge'
  cd "$D/dst/deep/clone"; git checkout -q --theirs a; git add a; git commit -qm merged
}

t_rebase() {
  new_clone "$1"
  git checkout -q -b x; commit a x1; commit c x2; git checkout -q main; commit a mm; git checkout -q x
  git rebase -q main >/dev/null 2>&1 || true
  ok test -d .git/rebase-merge
  backup; restore; same clone; summary_has 'In progress: rebase'
  cd "$D/dst/deep/clone"; echo r >a; git add a; GIT_EDITOR=true git rebase --continue >/dev/null 2>&1 || fail "rebase --continue"
}

t_bisect() {
  new_clone "$1"; git worktree add -q ../wt-a -b wa
  git bisect start -q HEAD HEAD~3 >/dev/null 2>&1 || git bisect start HEAD HEAD~3 >/dev/null
  (cd ../wt-a; git bisect start HEAD HEAD~2 >/dev/null)
  backup; restore; same clone wt-a
}

t_index_flags() {
  new_clone "$1"
  git update-index --assume-unchanged a; echo hidden >a
  git update-index --skip-worktree c; echo hidden2 >c
  git update-index --skip-worktree "sp ace"
  git rm -q --cached dir/b; echo ita >ita; git add -N ita
  git update-index --chmod=+x dir/b 2>/dev/null || true
  roundtrip
}

t_sparse() {
  new_clone "$1"
  git sparse-checkout init --cone >/dev/null; git sparse-checkout set dir >/dev/null
  roundtrip
  [ -f "$D/dst/deep/clone/dir/b" ] || fail "sparse"
}

t_typechange() {
  new_clone "$1"
  rm a; mkdir a; echo in >a/in            # file -> directory
  rm -r dir; ln -s a dir                  # directory -> symlink
  rm c; ln -s nowhere c                   # file -> symlink
  roundtrip
}

t_removed_dir() {
  new_clone "$1"; rm -r dir; roundtrip
  [ ! -e "$D/dst/deep/clone/dir" ] || fail "dir came back"
}

t_origin_ahead() {       # upstream moved on; nothing local
  new_clone "$1"
  (cd "$D/origin"; commit new upstream; git branch -D feature -q; git branch other)
  roundtrip
  [ ! -e "$X/repos/0/objects.pack" ] || fail "fetchable objects were packed"
}

t_pushed_but_unfetched() { # local commits reached origin behind our back
  new_clone "$1"; commit new pushed
  (cd "$D/origin"; git fetch -q "$D/src/clone" main:viaother; git checkout -q viaother; commit more more; git checkout -q main)
  roundtrip
  [ ! -e "$X/repos/0/objects.pack" ] || fail "fetchable objects were packed"
}

t_origin_rewritten() {   # stale origin/main exists only here
  new_clone "$1"; commit mine mine
  (cd "$D/origin"; git checkout -q feature; git reset -q --hard HEAD~1; git branch -f main feature; git checkout -q main
   git commit -q --amend -m rewritten; git tag -d v1 >/dev/null; git reflog expire --expire=now --all; git gc -q --prune=now)
  roundtrip
}

t_origin_rewritten_later() { # must fail loudly, not restore something wrong
  new_clone "$1"; commit mine mine; backup
  (cd "$D/origin"; git branch -D feature -q; git tag -d v1 >/dev/null; git checkout -q --orphan z; git commit -qm z
   git branch -D main -q; git reflog expire --expire=now --all; git gc -q --prune=now)
  if "$SH" "$SCRIPT" "$D/dst/deep/clone" >"$D/rlog" 2>&1; then fail "restore succeeded without its base"; fi
  ok grep -q 'no remote has them' "$D/rlog"
}

t_exact_pack() {         # a blob deep in origin history is not archived
  new_clone "$1"
  (cd "$D/origin"; commit a changed); git pull -q
  blob=$(git rev-parse HEAD~1:a)
  echo one >copy; git add copy; git commit -qm "re-adds old blob"
  backup; restore; same clone
  ok test "$(git rev-parse HEAD:copy)" = "$blob"
  git init -q "$D/p"; cp "$X/repos/0/objects.pack" "$D/p/x.pack"
  (cd "$D/p"; git index-pack x.pack >/dev/null; git verify-pack -v x.pack) >"$D/vp"
  grep -q "^$blob" "$D/vp" && fail "fetchable blob archived"
  true
}

t_second_remote() {
  new_clone "$1"
  git clone -q "$D/origin" "$D/up"; (cd "$D/up"; git checkout -q -b upb; commit up upstream)
  git remote add upstream "file://$D/up"; git fetch -q upstream; git checkout -q -b mine upstream/upb; commit mine mine
  backup; restore; same clone
  # just the local commit, its tree and its blob
  git init -q "$D/p"; cp "$X/repos/0/objects.pack" "$D/p/x.pack"
  n=$(cd "$D/p"; git index-pack x.pack >/dev/null; git verify-pack -v x.pack | grep -cE '^[0-9a-f]{40} ')
  [ "$n" = 3 ] || fail "expected 3 objects, got $n"
}

t_dead_remote() {
  new_clone "$1"
  git clone -q "$D/origin" "$D/up"; (cd "$D/up"; git checkout -q -b upb; commit up upstream)
  git remote add upstream "file://$D/up"; git fetch -q upstream; rm -rf "$D/up"
  roundtrip
  ok grep -q 'cannot contact remote' "$D/log"
}

t_submodule() {
  mkdir -p "$1"; git init -q "$1/sub"; (cd "$1/sub"; commit s s1; commit s s2)
  git init -q "$1/leaf"; (cd "$1/leaf"; commit l l1)
  (cd "$1/sub"; git submodule --quiet add "file://$1/leaf" leaf; git commit -qm leaf)
  new_clone "$1"
  git submodule --quiet add "file://$1/sub" libs/sub; git commit -qm addsub
  git submodule --quiet update --init --recursive
  (cd libs/sub; git checkout -q -b subwork; commit s local; echo dirty >s; echo unt >unt; echo q >q; git add q
   cd leaf; git checkout -q main; commit l leaflocal; echo d >l)
  git submodule --quiet add "file://$1/leaf" unused; git commit -qm u
  (cd unused; git checkout -q -b keep; commit l keepme); git add unused; git commit -qm u2
  git submodule --quiet deinit -f unused
  git worktree add -q ../wt-a -b wa; (cd ../wt-a; git submodule --quiet update --init libs/sub 2>/dev/null || true)
  backup; restore; same clone wt-a clone/libs/sub clone/libs/sub/leaf
  ok git -C "$D/dst/deep/clone/.git/modules/unused" --work-tree=/ rev-parse -q --verify refs/heads/keep
}

t_nested() {
  new_clone "$1"
  git clone -q "file://$D/origin" vendor/nest; (cd vendor/nest; commit a n1; echo d >c; echo u >u; git stash -q -u; echo e >u)
  git init -q scratch; (cd scratch; echo f >f; git add f)        # unborn, no remote
  mkdir -p junk/.git; echo k >junk/k; echo g >junk/.git/g        # not a repository
  roundtrip; same clone/vendor/nest
  ok test "$(cat "$D/dst/deep/clone/junk/.git/g")" = g
  ok git -C "$D/dst/deep/clone/scratch" cat-file -e :f
}

t_shallow() {
  D=$1; new_clone "$1"; cd "$D/src"; rm -rf clone; git clone -q --depth 2 "file://$D/origin" clone; cd clone; commit a sh
  backup --allow-secrets; restore; same clone
  ok test "$(git -C "$D/dst/deep/clone" rev-list --count HEAD)" = 3
}

t_shallow_single() {     # unseen branches get fetched to compare; source must not change
  new_clone "$1"; (cd "$D/origin"; git checkout -q -b long HEAD~2; commit l1 l1; commit l2 l2; git checkout -q main)
  cd "$D/src"; rm -rf clone; git clone -q --depth 1 "file://$D/origin" clone; cd clone; commit a sh; roundtrip
}

t_newer_git_needed() {
  new_clone "$1"; git config core.repositoryformatversion 1; backup
  cfg=$X/repos/0/config; git config -f "$cfg" extensions.fromTheFuture true
  tar -czf "$D/new.tar.gz" -C "$D/x" "$(basename "$X")"
  if "$SH" "$X/restore.sh" --archive "$D/new.tar.gz" "$D/dst/deep/clone" >"$D/rlog" 2>&1; then fail "restored"; fi
  ok grep -q 'cannot open' "$D/rlog"
}

t_single_branch() {
  new_clone "$1"; cd "$D/src"; rm -rf clone; git clone -q --single-branch "file://$D/origin" clone; cd clone; commit a sb; roundtrip
}

t_partial() {
  new_clone "$1"; cd "$D/src"; rm -rf clone; git clone -q --filter=blob:none "file://$D/origin" clone; cd clone; commit a pc; echo w >c
  backup; restore
  tree_print "$D/src/clone" >"$D/t1"; tree_print "$D/dst/deep/clone" >"$D/t2"; ok diff "$D/t1" "$D/t2"
}

t_bare() {
  new_clone "$1"; cd "$D/src"; rm -rf clone; git clone -q --bare "file://$D/origin" clone; cd clone
  git worktree add -q ../wt-a -b wa; git worktree add -q in -b wi
  (cd ../wt-a; commit w w; echo d >a); (cd in; echo i >i)
  backup; restore
  for w in wt-a clone/in; do same "$w"; done
}

skip() { [ -z "${REQUIRE_REFTABLE:-}" ] || fail "$1"; echo "skipped: $1"; }
has_reftable() {
  git init -q "$1" && [ "$(git -C "$1" config extensions.refstorage)" = reftable ]
}

t_reftable() {
  export GIT_DEFAULT_REF_FORMAT=reftable
  mkdir -p "$1"
  has_reftable "$1/probe" 2>/dev/null || { skip "needs git 2.45"; return 0; }
  local u
  for u in clean everything worktrees rebase bisect submodule nested bare detached reflog_only \
           unborn_detached origin_rewritten; do
    echo "reftable: $u"
    "t_$u" "$1/$u"
    ok git -C "$D/dst/deep/clone" rev-parse --git-dir
    [ "$(git -C "$D/dst/deep/clone" config extensions.refstorage)" = reftable ] || fail "not reftable"
  done
  # state that is a file in the files format, reachable only through it
  new_clone "$1/pick"
  git checkout -q -b x HEAD~1; commit a x1; git checkout -q -b y HEAD~1; commit a y1
  git cherry-pick x >/dev/null 2>&1 || true
  git update-ref ORIG_HEAD "$(git commit-tree -m onlyorig 'HEAD^{tree}')"
  git symbolic-ref refs/heads/dangling refs/heads/nowhere
  roundtrip; summary_has 'In progress: cherry-pick'
  ok test "$(git -C "$D/dst/deep/clone" log -1 --format=%s ORIG_HEAD)" = onlyorig
  ok test "$(git -C "$D/dst/deep/clone" symbolic-ref refs/heads/dangling)" = refs/heads/nowhere
  ok test "$(git -C "$D/dst/deep/clone" rev-parse CHERRY_PICK_HEAD)" = "$(git rev-parse x)"
  rm -f "$D"/out/*; refused 'no-reflogs' --no-reflogs .
  # restored repository is usable
  cd "$D/dst/deep/clone"; git checkout -q -f -b after; commit z z
}

t_reftable_mixed() {     # each repository keeps its own format
  mkdir -p "$1"
  (export GIT_DEFAULT_REF_FORMAT=reftable; has_reftable "$1/probe" 2>/dev/null) || { skip "needs git 2.45"; return 0; }
  export GIT_DEFAULT_REF_FORMAT=files
  new_clone "$1"; GIT_DEFAULT_REF_FORMAT=reftable git clone -q "file://$D/origin" nest
  (cd nest; commit a n; echo s >c; git stash -q)
  roundtrip; same clone/nest
  ok test "$(git -C "$D/dst/deep/clone/nest" config extensions.refstorage)" = reftable
  ok test -z "$(git -C "$D/dst/deep/clone" config extensions.refstorage)"
}

# Same content upstream, but every commit id the backup builds on is gone.
rewrite_origin() {
  (cd "$1"; git checkout -q --orphan fresh; git commit -qm rewritten
   for b in $(git for-each-ref --format='%(refname)' refs/heads refs/tags); do
     [ "$b" = refs/heads/fresh ] || git update-ref -d "$b"; done
   git branch -m fresh main; git reflog expire --expire=now --all; git gc -q --prune=now)
}
restore_patches() { # expects the fallback; sets P
  local rc=0
  "$SH" "$SCRIPT" "$D/dst/deep/clone" >"$D/rlog" 2>&1 || rc=$?
  [ $rc = 4 ] || { cat "$D/rlog"; fail "exit $rc, expected 4"; }
  P=$D/dst/deep/clone.patches
  ok test -f "$P/README.txt"
}

t_patches() {
  # settings that must not affect the stored patches
  git config --global diff.noprefix true; git config --global diff.external false
  git config --global color.ui always; git config --global format.attach true
  new_clone "$1"
  printf '\000\001bin' >bin; git add bin; git commit -qm 'base binary'; git push -q origin HEAD:refs/heads/bb
  (cd "$D/origin"; git merge -q bb); git pull -q
  git checkout -q -b topic
  printf '\000\002BIN' >bin; printf '\000new' >bin2; printf 'x\r\ny\r\n' >crlf; git add .
  git commit -qm "$(printf 'subject with \303\251\n\nbody\n\nFrom here on, more body')" --author 'A B <a@b.c>'
  git mv c moved; chmod +x a; ln -s a link; git add -A; git commit -qm two
  git rm -q dir/b; commit "sp ace" three
  git tag -a -m t same; git branch alias
  echo st >a; echo idx >"sp ace"; git add "sp ace"; echo u >unt; git stash -q -u -m mystash
  echo staged >a; git add a; echo unstaged >>a; printf '\000\003' >bin; echo whole >untracked
  backup; summary_has 'Fallback patches'
  rewrite_origin "$D/origin"; restore_patches
  cd "$D/dst/deep/clone"
  ok test "$(git log --format=%s)" = rewritten                # a plain, current clone
  ok test -z "$(git status --porcelain)"
  pd=$P/0/patches
  grep -q 'stash@{0}: On topic: mystash' "$P/README.txt" || { cat "$P/README.txt"; fail "stash not listed"; }
  ok grep -q 'refs/heads/topic: same as\|refs/tags/same: same as' "$P/README.txt"
  unset_globals
  mbox=$(ls "$pd"/*.mbox); [ "$(echo "$mbox" | wc -l)" -eq 1 ] || fail "duplicate series"
  git checkout -q -b am; git am -q --keep-cr -3 "$mbox" || fail "git am"
  ok test "$(git rev-parse 'am^{tree}')" = "$(git -C "$D/src/clone" rev-parse 'topic^{tree}')"
  fmt='%an %ae %at %s%n%b'
  ok test "$(git log --format="$fmt" main..am)" = "$(git -C "$D/src/clone" log -3 --format="$fmt" topic)"
  git checkout -q -b squash main; git apply --index "${mbox%.mbox}.diff"; ok test "$(git write-tree)" = "$(git rev-parse 'am^{tree}')"
  git checkout -q -f am
  git apply --index "$pd/worktree-0.staged.diff"; git apply "$pd/worktree-0.unstaged.diff"
  for f in a bin; do ok cmp $f "$D/src/clone/$f"; done
  ok test "$(git diff --cached | sum)" = "$(git -C "$D/src/clone" diff --cached | sum)"
  git reset -q --hard; git apply "$pd/worktree-0.diff"; ok cmp a "$D/src/clone/a"
  git reset -q --hard; git apply "$pd/stash-0.diff" "$pd/stash-0.untracked.diff"
  ok test "$(cat a "sp ace" unt)" = "$(printf 'st\nidx\nu')"
  ok test "$(cat "$P/0/files/worktree-0/untracked")" = whole
  ok git --git-dir="$P/0/objects.git" cat-file -e "$(git -C "$D/src/clone" rev-parse topic)"
  case $(ls -ld "$P/0") in drwx------*) ;; *) fail "patches readable by others" ;; esac
}
unset_globals() {
  git config --global --unset diff.noprefix; git config --global --unset diff.external
  git config --global --unset color.ui; git config --global --unset format.attach
}

t_patches_option() {
  new_clone "$1"; git checkout -q -b x; commit a xx; git checkout -q main; commit a mm
  git merge -q x >/dev/null 2>&1 || true                      # conflict, plus two branches
  backup; rm -rf "$D/origin"
  restore_patches; ok grep -q 'run this again' "$D/rlog"; ok test -f "$P/0/patches/worktree-0.diff"
  "$SH" "$SCRIPT" --patches "$D/pp" >"$D/rlog" 2>&1 || { cat "$D/rlog"; fail "--patches"; }
  ok test "$(ls "$D"/pp/0/patches/*.mbox | wc -l | tr -d ' ')" = 2
  git checkout -q -f main; git merge --abort 2>/dev/null || true; git reset -q --hard
  git apply "$D/pp/0/patches/worktree-0.diff"; ok cmp a "$D/pp/0/files/worktree-0/a"
  if "$SH" "$SCRIPT" --patches "$D/pp" >/dev/null 2>&1; then fail "overwrote patches"; fi
  rm -f "$D"/out/*; rm -rf "$D/x"
  backup --offline --no-patches --allow-secrets; [ ! -e "$X/repos/0/patches" ] || fail "--no-patches"
}

t_patches_merges() {       # merge of upstream and an evil merge
  new_clone "$1"; git checkout -q -b topic HEAD~1; commit n1 n1
  git merge -q --no-commit origin/main >/dev/null 2>&1; echo evil >evil; git add evil; git commit -qm merge
  git checkout -q --detach; commit d detached
  backup; rewrite_origin "$D/origin"; restore_patches; ok grep -q 'merge commit' "$P/README.txt"
  ok grep -q detached-HEAD "$P/README.txt"
  cd "$D/dst/deep/clone"; git apply --index "$P"/0/patches/*heads-topic.diff
  ok test "$(git write-tree)" = "$(git -C "$D/src/clone" rev-parse 'topic^{tree}')"
}

t_patches_submodule() {    # only the broken repository falls back
  mkdir -p "$1"; git init -q "$1/sub"; (cd "$1/sub"; commit s s1; commit s s2)
  new_clone "$1"; git submodule --quiet add "file://$1/sub" sub; git commit -qm addsub
  (cd sub; git checkout -q -b w; commit s mine; echo d >s); echo m >a
  git worktree add -q ../wt-a -b wa
  backup; rewrite_origin "$1/sub"; restore_patches
  ok test "$(cat "$D/dst/deep/clone/a")" = m
  ok test -f "$D/dst/deep/wt-a/a"
  ok test "$(git -C "$D/dst/deep/clone" rev-parse HEAD)" = "$(git rev-parse HEAD)"
  ok test "$(git -C "$D/dst/deep/clone/sub" log --format=%s)" = rewritten
  [ ! -e "$P/0" ] || fail "patches for a repository that was restored"
  cd "$D/dst/deep/clone/sub"; git am -q "$P"/1/patches/*.mbox; ok test "$(cat s)" = mine
}

t_patches_bare() {
  new_clone "$1"; cd "$D/src"; rm -rf clone; git clone -q --bare "file://$D/origin" clone; cd clone
  git worktree add -q ../wt-a -b wa; (cd ../wt-a; commit w w; echo d >a)
  backup; rewrite_origin "$D/origin"; restore_patches
  ok test -f "$P/0/patches/worktree-0.diff"; ok git -C "$D/dst/deep/clone" rev-parse main
}

t_patches_unborn_root() {  # nothing to build on
  new_clone "$1"; git checkout -q --orphan other; git rm -rqf .; commit o o; git checkout -q --orphan unborn; git rm -rqf .; echo q >q; git add q
  backup; restore; same clone
  "$SH" "$SCRIPT" --patches "$D/pp" >/dev/null 2>&1 || fail "--patches"
  ok grep -q 'unrelated history' "$D/pp/README.txt"
  git init -q "$D/e"; cd "$D/e"; git apply "$D"/pp/0/patches/*other.diff; ok test "$(cat o)" = o
  git apply "$D/pp/0/patches/worktree-0.staged.diff"; ok test -f q
}

t_verbose() {
  new_clone "$1"; git checkout -q -b topic; commit new local; echo d >a; git stash -q; echo u >"unt file"
  printf x >"$(printf 'esc\033[31m')"
  git config remote.origin.pushurl https://user:SEKRIT@example.invalid/x
  git remote add dead https://user:SEKRIT@localhost:1/x
  "$SH" "$TOOL" -n . >"$D/plain" 2>/dev/null
  "$SH" "$TOOL" -n -v . >"$D/dry" 2>"$D/err" || { cat "$D/err"; fail "dry run"; }
  ok diff <(grep -v '^Created\|20[0-9]*-[0-9]*' "$D/plain") <(grep -v '^Created\|20[0-9]*-[0-9]*' "$D/dry")   # stdout is unaffected
  ok grep -q 'file: unt file' "$D/err"
  git remote remove dead
  backup --allow-secrets --verbose --verify
  for x in "Remote 'origin' has" 'in no remote' 'file: unt file' 'git data: HEAD' 'patch: 001-heads-topic.mbox' \
           'patch: stash-0.diff' 'Creating top repository' 'Comparing refs'; do
    grep -q -- "$x" "$D/log" || { cat "$D/log"; fail "missing: $x"; }
  done
  "$SH" "$SCRIPT" -v "$D/dst/deep/clone" >"$D/rout" 2>"$D/rlog" || { cat "$D/rlog"; fail "restore -v"; }
  [ ! -s "$D/rout" ] || fail "restore wrote to stdout"
  ok grep -q 'Checksum matches' "$D/rlog"; ok grep -q '  unt file' "$D/rlog"
  ! grep -q SEKRIT "$D/log" "$D/err" "$D/rlog" || fail "secret printed"
  ! grep -q "$(printf '\033')" "$D/log" "$D/rlog" || fail "escape printed"
  same clone
  rm -rf "$D/dst/deep/clone"; restore
  ! grep -q '^\[' "$D/rlog" || fail "verbose output without -v"
}

refused() { # PATTERN [args...]
  local pat=$1; shift
  if "$SH" "$TOOL" -o "$D/out" "$@" >"$D/log" 2>&1; then fail "not refused"; fi
  grep -q -- "$pat" "$D/log" || { cat "$D/log"; fail "wrong error"; }
  [ -z "$(ls -A "$D/out")" ] || fail "left files behind"
}

t_core_worktree() {
  new_clone "$1"; mkdir "$D/away"
  git config core.worktree "$D/away"; refused core.worktree .
  git config --file .git/config core.worktree "$D/missing"; refused core.worktree .
  git config --file .git/config --unset core.worktree
  git config --file "$D/inc" core.worktree "$D/away"; git config include.path "$D/inc"; refused core.worktree .
  git config --file .git/config --unset include.path
  git config extensions.worktreeConfig true
  git config --file .git/config.worktree core.worktree "$D/away"; refused core.worktree "$D/src/clone"
  rm .git/config.worktree
  git worktree add -q ../wt-a -b wa
  git config --file .git/worktrees/wt-a/config.worktree core.worktree "$D/away"; refused core.worktree .
  rm .git/worktrees/wt-a/config.worktree
  git clone -q "file://$D/origin" nest; git config --file nest/.git/config core.worktree "$D/away"
  rc=0; "$SH" "$TOOL" -o "$D/out" . >"$D/log" 2>&1 || rc=$?
  [ $rc = 2 ] || { cat "$D/log"; fail "nested: exit $rc, expected 2"; }
  ok grep -q 'NOT BACKED UP: files of nested' "$D/log"
}

t_bare_with_work_tree() {  # dotfiles style
  new_clone "$1"; refused 'only for bare' --git-data-only .
  cd "$D/src"; rm -rf clone; git clone -q --bare "file://$D/origin" clone; mkdir "$D/home"
  git --git-dir=clone --work-tree="$D/home" checkout -q -f; echo changed >"$D/home/a"
  (cd "$D/home"; export GIT_DIR="$D/src/clone" GIT_WORK_TREE="$D/home"; commit c local; echo st >"sp ace"; git add "sp ace")
  refused 'used with --work-tree' clone
  backup --git-data-only; restore; summary_has 'git data only'
  ok test "$(git -C "$D/dst/deep/clone" rev-parse main)" = "$(git -C clone rev-parse main)"
  ok git -C "$D/dst/deep/clone" cat-file -e ":sp ace"
}

t_unborn_detached() { new_clone "$1"; git checkout -q --orphan nothing; git rm -rqf . ; echo f >f; git add f; echo g >g; roundtrip; }
t_detached() { new_clone "$1"; git checkout -q HEAD~1; commit d detached; roundtrip; }
t_reflog_only() { new_clone "$1"; commit a lost; git reset -q --hard HEAD~1; roundtrip; }

t_no_reflogs() {
  export GIT_DEFAULT_REF_FORMAT=files
  new_clone "$1"; commit a lost; git reset -q --hard HEAD~1; echo s >a; git stash -q; echo t >a; git stash -q
  backup --no-reflogs; restore
  ok test "$(git -C "$D/dst/deep/clone" stash list | wc -l | tr -d ' ')" = 2
  [ ! -e "$D/dst/deep/clone/.git/logs/HEAD" ] || fail "reflog restored"
}

t_autocrlf_filter() {
  new_clone "$1"; git config core.autocrlf true; printf 'l1\r\nl2\r\n' >crlf; git add crlf 2>/dev/null; git commit -qm crlf
  printf 'l1\nl2\r\n' >crlf; roundtrip
}

t_gitattributes_eol() {   # clean to git, but not what a checkout would write
  new_clone "$1"; printf '* text=auto\n*.w eol=crlf\n' >.gitattributes
  printf 'a\r\nb\r\n' >"c r"; printf 'a\r\n' >x.w; printf 'a\r\n' >'"q'; git add -A 2>/dev/null; git commit -qm eol
  echo m >a; roundtrip
}

t_lfs() {                # pointer handling only; does not need git-lfs
  new_clone "$1"
  oid=$(printf content | { if command -v sha256sum >/dev/null; then sha256sum; else shasum -a 256; fi; } | cut -d' ' -f1)
  p=.git/lfs/objects/$(echo "$oid" | cut -c1-2)/$(echo "$oid" | cut -c3-4); mkdir -p "$p"; printf content >"$p/$oid"
  other=$(echo "$oid" | tr 0-9 1-90); mkdir -p .git/lfs/objects/zz/zz; echo x >".git/lfs/objects/zz/zz/$other"
  printf 'version https://git-lfs.github.com/spec/v1\noid sha256:%s\nsize 7\n' "$oid" >big; git add big; git commit -qm big
  backup; restore; same clone
  ok test "$(cat "$D/dst/deep/clone/$p/$oid")" = content
  [ ! -e "$D/dst/deep/clone/.git/lfs/objects/zz" ] || fail "unneeded LFS object archived"
}

t_hooks_do_not_run() {
  new_clone "$1"
  for h in post-checkout post-index-change reference-transaction; do
    printf '#!/bin/sh\ntouch "%s/HOOK"\n' "$D" >.git/hooks/$h; chmod +x .git/hooks/$h
  done
  printf '#!/bin/sh\ntouch "%s/HOOK"\n' "$D" >"$D/fsm"; chmod +x "$D/fsm"; git config core.fsmonitor "$D/fsm"
  echo d >a; commit c cc; rm -f "$D/HOOK"
  backup; restore
  [ ! -e "$D/HOOK" ] || fail "a hook ran"
}

t_secrets() {
  new_clone "$1"; echo K=1 >.env; echo K= >.env.example; git config http.extraheader 'Authorization: Basic SEKRIT'
  git config remote.other.url https://user:SEKRIT@example.invalid/x; git config remote.other.skipFetchAll true
  if "$SH" "$TOOL" -o "$D/out" . >"$D/log" 2>&1 </dev/null; then fail "archived secrets without asking"; fi
  ok grep -q allow-secrets "$D/log"; ok grep -q '/\.env$' "$D/log"; ! grep -q example$ "$D/log" || fail "example flagged"
  [ -z "$(ls -A "$D/out")" ] || fail "left files behind"
  git config --unset remote.other.url; git config --unset remote.other.skipFetchAll
  git config remote.origin.pushurl https://user:SEKRIT@example.invalid/x
  roundtrip
  ! grep -q SEKRIT "$X/SUMMARY.txt" "$D/log" || fail "secret printed"
  case $(ls -l "$ARCHIVE") in -rw-------*) ;; *) fail "archive is readable by others" ;; esac
}

t_safety() {
  new_clone "$1"; echo d >a; backup
  mkdir -p "$D/dst/deep/clone"; echo keep >"$D/dst/deep/clone/keep"
  if "$SH" "$SCRIPT" "$D/dst/deep/clone" >/dev/null 2>&1; then fail "overwrote target"; fi
  ok test "$(cat "$D/dst/deep/clone/keep")" = keep
  rm -rf "$D/dst/deep/clone"
  if "$SH" "$TOOL" -o . . >"$D/log" 2>&1; then fail "allowed output inside repo"; fi
  "$SH" "$SCRIPT" --summary >"$D/summary.out"
  grep -q 'GIT CLONE BACKUP' "$D/summary.out" || fail "--summary"
  "$SH" "$X/restore.sh" --archive "$ARCHIVE" "$D/dst/deep/two" >/dev/null 2>&1 || fail "embedded restore.sh"
  printf x >>"$ARCHIVE"
  if "$SH" "$SCRIPT" "$D/dst/deep/clone" >"$D/rlog" 2>&1; then fail "accepted damaged archive"; fi
  ok grep -q checksum "$D/rlog"
}

t_worktree_conflict() {
  new_clone "$1"; git worktree add -q ../wt-a -b wa; backup
  mkdir -p "$D/dst/deep/wt-a"; echo keep >"$D/dst/deep/wt-a/keep"
  if "$SH" "$SCRIPT" "$D/dst/deep/clone" >/dev/null 2>&1; then fail "overwrote a worktree"; fi
  [ ! -e "$D/dst/deep/clone" ] || fail "touched the target"
}

t_unreadable() {
  [ "$(id -u)" != 0 ] || return 0
  new_clone "$1"; echo x >locked; chmod 000 locked; rc=0
  "$SH" "$TOOL" -o "$D/out" . >"$D/log" 2>&1 || rc=$?
  chmod 600 locked
  [ $rc = 2 ] || { cat "$D/log"; fail "exit $rc, expected 2"; }
  ok grep -q 'NOT BACKED UP' "$D/log"
}

t_verify_offline_dry() {
  new_clone "$1"; git worktree add -q ../wt-a -b wa; commit a x; echo y >y
  "$SH" "$TOOL" -n . >"$D/dry" 2>/dev/null; ok grep -q 'unpushed' "$D/dry"; [ -z "$(ls -A "$D/out")" ] || fail dry
  backup --verify; ok grep -q 'match the backup' "$D/log"
  rm -f "$D"/out/*; mv "$D/origin" "$D/o2"
  if "$SH" "$TOOL" -o "$D/out" . >/dev/null 2>&1; then fail "unreachable origin accepted"; fi
  "$SH" "$TOOL" --offline -o "$D/out" . >/dev/null 2>&1 || fail offline
}

t_newline_paths() {       # names the fast paths cannot hold use the exact, slow ones
  new_clone "$1"; printf '* text=auto\n' >.gitattributes
  n1=$(printf 'c\nr'); n2=$(printf 's\nk'); n3=$(printf 'h\nd')
  printf 'a\r\nb\r\n' >"$n1"; printf 'a\r\n' >crlf; echo s >"$n2"; echo h >"$n3"
  git add -A 2>/dev/null; git commit -qm newlines
  git update-index --skip-worktree "$n2"; echo hidden >"$n2"
  git update-index --assume-unchanged "$n3"; echo hidden2 >"$n3"
  roundtrip
}
t_speed_options() {
  new_clone "$1"
  (cd "$D/origin"; commit a mid; commit a last); git pull -q
  blob=$(git rev-parse HEAD~1:a)    # at no remote tip
  echo mid >copy; git add copy; git commit -qm "re-adds old blob"
  git worktree add -q inner -b wi; (cd inner; echo in >a; mkdir e)
  backup -v --fast-objects --no-recheck --fast-compress; restore; same clone clone/inner
  summary_has 'fast objects'; summary_has 'NOT rechecked'
  ok grep -q 'Not walking fetchable history' "$D/log"
  ok grep -q 'Compressing with [a-z]* -1' "$D/log"
  # the trade-off: an object the remote also has is kept
  pack_objects; ok git cat-file -e "$blob"
  git init -q "$D/p"; cp "$X/repos/0/objects.pack" "$D/p/x.pack"
  (cd "$D/p"; git index-pack x.pack >/dev/null; git verify-pack -v x.pack) >"$D/vp"
  grep -q "^$blob" "$D/vp" || fail "--fast-objects changed nothing"
}
t_changed_during() {      # a same-size rewrite while archiving is caught
  new_clone "$1"; echo aaaa >u
  mkdir "$D/bin"; real=$(command -v tar)
  printf '#!/bin/sh\ncase "$*" in *files.tar*) sleep 1; echo bbbb >"%s/u" ;; esac\nexec "%s" "$@"\n' \
    "$PWD" "$real" >"$D/bin/tar"
  chmod +x "$D/bin/tar"
  if PATH=$D/bin:$PATH "$SH" "$TOOL" -o "$D/out" "$D/src/clone" >"$D/log" 2>&1; then fail "not detected"; fi
  ok grep -q 'changed during the backup (first: u)' "$D/log"
  ok test -z "$(ls "$D/out")"
  echo aaaa >u
  PATH=$D/bin:$PATH "$SH" "$TOOL" -o "$D/out" --no-recheck "$D/src/clone" >"$D/log" 2>&1 || { cat "$D/log"; fail "--no-recheck"; }
}
t_exclude() {             # leaves out ignored files, and nested repositories among them
  new_clone "$1"; printf 'logs/\nnode_modules/\n*.ig\nkeep/\n' >.gitignore; git add .gitignore; git commit -qm ig
  mkdir -p logs web/node_modules/m keep/node_modules; echo l >logs/x; echo m >web/node_modules/m/y; echo k >keep/k
  echo n >keep/node_modules/n; echo i >x.ig; mkdir web/node_modules/empty
  git init -q logs/repo; (cd logs/repo; commit r r)
  mkdir -p "$D/bin"; real=$(command -v tar)
  printf '#!/bin/sh\ncase "$*" in *files.tar*) sleep 1; echo more >>"%s/logs/x" ;; esac\nexec "%s" "$@"\n' \
    "$PWD" "$real" >"$D/bin/tar"
  chmod +x "$D/bin/tar"
  # logs/x keeps changing, but is left out
  PATH=$D/bin:$PATH "$SH" "$TOOL" -o "$D/out" --exclude logs/ --exclude './*node_modules' --exclude '*.ig' \
    "$D/src/clone" >"$D/log" 2>&1 || { cat "$D/log"; fail "backup"; }
  SCRIPT=$(ls "$D"/out/*.restore.sh); mkdir "$D/x"; tar -xzf "$D"/out/*.tar.gz -C "$D/x"; X=$(echo "$D"/x/*)
  restore
  summary_has 'Ignored files left out by --exclude: 4'; summary_has "except --exclude logs \*node_modules"
  for f in logs web/node_modules x.ig keep/node_modules; do
    ok test ! -e "$D/dst/deep/clone/$f"
  done
  ok test "$(cat "$D/dst/deep/clone/keep/k")" = k
  ok grep -q 'Reading the repository' "$D/log"
  if grep -q 'Reading logs/repo' "$D/log"; then fail "excluded nested repository read"; fi
}
t_odd_paths() {
  new_clone "$1/a b'c"; echo d >a; git worktree add -q "../w t" -b wt; echo e >"../w t/e"; roundtrip; same "w t"
}

# ------------------------------------------------------------------ runner

if [ $# -gt 0 ]; then tests="$*"; else tests=$(sed -n 's/^t_\([a-z_]*\)().*/\1/p' "$0"); fi
bad=0
echo "bash: $("$SH" -c 'echo $BASH_VERSION'), $(git --version), $(tar --version | head -1)"
for t in $tests; do
  set +e
  (set -e; "t_$t" "$T/$t") >"$T/$t.log" 2>&1
  rc=$?
  set -e
  if [ $rc = 0 ]; then echo "ok   $t"; else echo "FAIL $t"; sed 's/^/    /' "$T/$t.log" | tail -40; bad=1; fi
done
exit $bad
