#!/usr/bin/env bats
# shellcheck disable=SC2034
# Tests for scripts/git/safe-rebase-onto-main.sh, against real temporary repositories.
# The installed git is 2.43; older versions and failures it cannot be made to produce
# come from a stand-in `git` first on PATH that runs the real git for everything else.

load '../../_helpers.bash'

# Build a repo with main + a non-conflicting feature branch.
make_clean_fixture() {
  local repo="$TEST_TMPDIR/repo"
  mkdir -p "$repo"
  (
    cd "$repo" || exit 2
    git init -q -b main
    git config user.email t@example.com
    git config user.name Tester
    echo a > a.txt && git add a.txt && git commit -q -m "init"
    echo b > b.txt && git add b.txt && git commit -q -m "main2"
    git checkout -q -b feature HEAD~1
    echo c > c.txt && git add c.txt && git commit -q -m "feature work"
  )
  printf '%s' "$repo"
}

# Build a repo where feature would conflict with main on a.txt.
make_conflict_fixture() {
  local repo="$TEST_TMPDIR/repo-conflict"
  mkdir -p "$repo"
  (
    cd "$repo" || exit 2
    git init -q -b main
    git config user.email t@example.com
    git config user.name Tester
    echo init > a.txt && git add a.txt && git commit -q -m "init"
    git checkout -q -b feature
    echo branch > a.txt && git add a.txt && git commit -q -m "branch change"
    git checkout -q main
    echo trunk > a.txt && git add a.txt && git commit -q -m "trunk change"
    git checkout -q feature
  )
  printf '%s' "$repo"
}

# A file both branches changed, on lines far apart: the merge is clean.
make_both_changed_clean_fixture() {
  local repo="$TEST_TMPDIR/repo-both"
  mkdir -p "$repo"
  (
    cd "$repo" || exit 2
    git init -q -b main
    git config user.email t@example.com
    git config user.name Tester
    printf '1\n2\n3\n4\n5\n6\n7\n8\n9\n' > f.txt && git add f.txt && git commit -q -m init
    git checkout -q -b feature
    printf 'one\n2\n3\n4\n5\n6\n7\n8\n9\n' > f.txt && git commit -q -am "feature edit"
    git checkout -q main
    printf '1\n2\n3\n4\n5\n6\n7\n8\nnine\n' > f.txt && git commit -q -am "main edit"
    git checkout -q feature
  )
  printf '%s' "$repo"
}

# A clone of a bare remote, on branch `feature`, pushed with its upstream set to
# origin/feature, one commit behind nothing.
make_remote_fixture() {
  git init -q --bare -b main "$TEST_TMPDIR/remote.git"
  git clone -q "$TEST_TMPDIR/remote.git" "$TEST_TMPDIR/work" 2> /dev/null
  (
    cd "$TEST_TMPDIR/work" || exit 2
    git config user.email t@example.com
    git config user.name Tester
    echo a > a.txt && git add a.txt && git commit -q -m init
    git push -q origin main
    git checkout -q -b feature
    echo c > c.txt && git add c.txt && git commit -q -m "feature work"
    git push -q -u origin feature
  )
  git clone -q "$TEST_TMPDIR/remote.git" "$TEST_TMPDIR/other" 2> /dev/null
  git -C "$TEST_TMPDIR/other" config user.email t@example.com
  git -C "$TEST_TMPDIR/other" config user.name Tester
  printf '%s' "$TEST_TMPDIR/work"
}

# The reviewer's case: the remote's `feature` is someone else's branch, holding their commit;
# the clone's own `feature` was started from origin/main, so its upstream is origin/main, and a
# plain fetch has made origin/feature current. Prints the clone's path.
make_shared_name_fixture() {
  git init -q --bare -b main "$TEST_TMPDIR/remote.git"
  git clone -q "$TEST_TMPDIR/remote.git" "$TEST_TMPDIR/other" 2> /dev/null
  (
    cd "$TEST_TMPDIR/other" || exit 2
    git config user.email t@example.com
    git config user.name Tester
    echo a > a.txt && git add a.txt && git commit -q -m init
    git push -q origin main
    git checkout -q -b feature
    echo theirs > t.txt && git add t.txt && git commit -q -m "their work"
    git push -q origin feature
  )
  git clone -q "$TEST_TMPDIR/remote.git" "$TEST_TMPDIR/work" 2> /dev/null
  (
    cd "$TEST_TMPDIR/work" || exit 2
    git config user.email t@example.com
    git config user.name Tester
    git checkout -q -b feature origin/main
    echo mine > m.txt && git add m.txt && git commit -q -m "local work"
    git fetch -q origin
  )
  printf '%s' "$TEST_TMPDIR/work"
}

# A repository whose feature branch has two commits, with `colleague-wip` at the first: a
# branch inside the range a rebase of feature rewrites.
make_inner_branch_fixture() {
  local repo="$TEST_TMPDIR/repo-inner"
  mkdir -p "$repo"
  (
    cd "$repo" || exit 2
    git init -q -b main
    git config user.email t@example.com
    git config user.name Tester
    echo a > a.txt && git add a.txt && git commit -q -m init
    echo b > b.txt && git add b.txt && git commit -q -m main2
    git checkout -q -b feature HEAD~1
    echo c > c.txt && git add c.txt && git commit -q -m "feature one"
    git branch colleague-wip
    echo d > d.txt && git add d.txt && git commit -q -m "feature two"
  )
  printf '%s' "$repo"
}

# git_standin SNIPPET: a `git` first on PATH that runs SNIPPET (bash, with the real git
# in $real_git and the arguments in "$@") and then the real git.
git_standin() {
  local real_git
  real_git="$(command -v git)"
  stand_in git "$(
    printf 'real_git=%q\n' "$real_git"
    printf '%s\n' "$1"
    printf 'exec "$real_git" "$@"\n'
  )"
  PATH="$TEST_TMPDIR/bin:$PATH"
}

# The usage git before 2.38 prints for `git merge-tree -h`: builtin/merge-tree.c calls
# usage() with this one line, which prints it after "usage: " and exits 129.
OLD_MERGE_TREE_USAGE='usage: git merge-tree <base-tree> <branch1> <branch2>'

# A git whose `merge-tree -h` is that of git before 2.38, without --write-tree.
hide_write_tree() {
  # shellcheck disable=SC2016 # the snippet is bash for the stand-in, expanded there
  git_standin 'if [[ $1 == merge-tree && $2 == -h ]]; then
  echo "'"$OLD_MERGE_TREE_USAGE"'" >&2
  exit 129
fi'
}

setup() {
  utilifex_test_setup
  UTILIFEX_LOG_LEVEL=INFO
  export UTILIFEX_LOG_LEVEL
  SCRIPT="$UTILIFEX_REPO_ROOT/scripts/git/safe-rebase-onto-main.sh"
}

teardown() { utilifex_test_teardown; }

@test "rebase: --help mentions key flags" {
  run "$SCRIPT" --help
  [ "$status" -eq 0 ]
  [[ "$output" == *"--max-conflicts"* ]]
  [[ "$output" == *"--force-push-with-lease"* ]]
}

@test "rebase: refuses to run from main onto main" {
  repo="$(make_clean_fixture)"
  cd "$repo"
  git checkout -q main
  run "$SCRIPT"
  [ "$status" -eq 2 ]
}

@test "rebase: an option given without its value exits 2" {
  repo="$(make_clean_fixture)"
  cd "$repo"
  run "$SCRIPT" --max-conflicts
  [ "$status" -eq 2 ]
  [[ "$output" == *"--max-conflicts requires a value"* ]]
}

@test "rebase: a --max-conflicts that is not an integer exits 2 and is never evaluated" {
  repo="$(make_clean_fixture)"
  cd "$repo"
  # Bash arithmetic evaluates an array subscript, so this ran `touch` when compared with (( )).
  # shellcheck disable=SC2016 # the command substitution is the attack text, not the test's own
  run "$SCRIPT" --dry-run --max-conflicts 'x[$(touch "$TEST_TMPDIR/pwned")]'
  [ "$status" -eq 2 ]
  [ ! -e "$TEST_TMPDIR/pwned" ]
}

@test "rebase: a --base that is not a valid branch name exits 2" {
  repo="$(make_clean_fixture)"
  cd "$repo"
  run "$SCRIPT" --base=--upload-pack=x
  [ "$status" -eq 2 ]
  [[ "$output" == *"not a valid branch name"* ]]
}

@test "rebase: clean dry-run reports zero conflicts and writes a dry-run report" {
  repo="$(make_clean_fixture)"
  cd "$repo"
  run "$SCRIPT" --dry-run --json-report="$TEST_TMPDIR/r.json"
  [ "$status" -eq 0 ]
  [[ "$output" == *"predicted conflicting files: 0"* ]]
  report="$(cat "$TEST_TMPDIR/r.json")"
  [[ "$report" == *'"schema_version": 1'* ]]
  [[ "$report" == *'"name": "safe-rebase-onto-main"'* ]]
  [[ "$report" == *'"status": "dry-run"'* ]]
  # Nothing moved.
  run git merge-base --is-ancestor main HEAD
  [ "$status" -eq 1 ]
}

@test "rebase: --max-conflicts=0 aborts when conflict predicted" {
  repo="$(make_conflict_fixture)"
  cd "$repo"
  before="$(git rev-parse HEAD)"
  run "$SCRIPT" --max-conflicts 0
  [ "$status" -eq 1 ]
  [[ "$output" == *"predicted conflicting files: 1"* ]]
  [[ "$output" == *"aborting"* ]]
  [ "$(git rev-parse HEAD)" = "$before" ]
}

@test "rebase: refuses on dirty working tree" {
  repo="$(make_clean_fixture)"
  cd "$repo"
  echo dirty > pending.txt && git add pending.txt
  run "$SCRIPT"
  [ "$status" -eq 2 ]
}

@test "rebase: real run rebases feature onto main" {
  repo="$(make_clean_fixture)"
  cd "$repo"
  run "$SCRIPT" --json-report="$TEST_TMPDIR/r.json"
  [ "$status" -eq 0 ]
  run git merge-base --is-ancestor main HEAD
  [ "$status" -eq 0 ]
  [[ "$(cat "$TEST_TMPDIR/r.json")" == *'"status": "success"'* ]]
}

@test "rebase: a rebase that stops on a conflict exits 2 with recovery commands" {
  repo="$(make_conflict_fixture)"
  cd "$repo"
  run "$SCRIPT" --json-report="$TEST_TMPDIR/r.json"
  [ "$status" -eq 2 ]
  [[ "$output" == *"git rebase --abort"* ]]
  report="$(cat "$TEST_TMPDIR/r.json")"
  [[ "$report" == *'"status": "failure"'* ]]
  [[ "$report" == *'"exit_code": 2'* ]]
}

@test "rebase: --fetch rebases onto the fetched remote tip, not the stale local base" {
  cd "$(make_remote_fixture)"
  # Another clone moves the remote main past the local copy of main.
  (
    cd "$TEST_TMPDIR/other" || exit 2
    echo b > b.txt && git add b.txt && git commit -q -m "remote work"
    git push -q origin main
  )
  remote_tip="$(git -C "$TEST_TMPDIR/other" rev-parse HEAD)"
  run "$SCRIPT" --fetch
  [ "$status" -eq 0 ]
  run git merge-base --is-ancestor "$remote_tip" HEAD
  [ "$status" -eq 0 ]
}

@test "rebase: a failing fetch exits 2" {
  repo="$(make_clean_fixture)"
  cd "$repo"
  git remote add origin "$TEST_TMPDIR/no-such-remote.git"
  run "$SCRIPT" --fetch --json-report="$TEST_TMPDIR/r.json"
  [ "$status" -eq 2 ]
  [[ "$output" == *"git fetch"* ]]
  [[ "$(cat "$TEST_TMPDIR/r.json")" == *'"status": "failure"'* ]]
}

@test "rebase: --force-push-with-lease pushes the rebased branch" {
  cd "$(make_remote_fixture)"
  (
    cd "$TEST_TMPDIR/other" || exit 2
    echo b > b.txt && git add b.txt && git commit -q -m "remote work"
    git push -q origin main
  )
  run "$SCRIPT" --fetch --force-push-with-lease
  [ "$status" -eq 0 ]
  [ "$(git -C "$TEST_TMPDIR/remote.git" rev-parse feature)" = "$(git rev-parse HEAD)" ]
}

@test "rebase: a push the lease rejects exits 2" {
  cd "$(make_remote_fixture)"
  # Someone else pushes to feature, so origin/feature here is stale and the lease fails.
  (
    cd "$TEST_TMPDIR/other" || exit 2
    git checkout -q feature
    echo d > d.txt && git add d.txt && git commit -q -m "their work"
    git push -q origin feature
    git checkout -q main
    echo b > b.txt && git add b.txt && git commit -q -m "remote work"
    git push -q origin main
  )
  their_tip="$(git -C "$TEST_TMPDIR/other" rev-parse feature)"
  run "$SCRIPT" --force-push-with-lease --base main --json-report="$TEST_TMPDIR/r.json"
  [ "$status" -eq 2 ]
  [[ "$output" == *"push failed"* ]]
  [[ "$(cat "$TEST_TMPDIR/r.json")" == *'"status": "failure"'* ]]
  [ "$(git -C "$TEST_TMPDIR/remote.git" rev-parse feature)" = "$their_tip" ]
}

@test "rebase: --force-push-with-lease refuses a branch whose upstream is not REMOTE/BRANCH" {
  # The reviewer's case. git-push(1): "--force-with-lease alone, without specifying the
  # details, will protect all remote refs that are going to be updated by requiring their
  # current value to be the same as the remote-tracking branch" for each. Once a fetch has made
  # origin/feature current, that protects nothing: the push replaced their commit.
  cd "$(make_shared_name_fixture)"
  their_tip="$(git -C "$TEST_TMPDIR/remote.git" rev-parse feature)"
  before="$(git rev-parse HEAD)"
  run "$SCRIPT" --fetch --force-push-with-lease --json-report="$TEST_TMPDIR/r.json"
  [ "$status" -eq 2 ]
  [[ "$output" == *"upstream is refs/remotes/origin/main"* ]]
  [ "$(git -C "$TEST_TMPDIR/remote.git" rev-parse feature)" = "$their_tip" ]
  # Refused before the rebase: the branch is as it was.
  [ "$(git rev-parse HEAD)" = "$before" ]
  [[ "$(cat "$TEST_TMPDIR/r.json")" == *'"status": "failure"'* ]]
}

@test "rebase: --force-push-with-lease refuses a branch with no upstream" {
  cd "$(make_remote_fixture)"
  git branch -q --unset-upstream
  run "$SCRIPT" --force-push-with-lease
  [ "$status" -eq 2 ]
  [[ "$output" == *"could not read the upstream of feature"* ]]
}

@test "rebase: --force-push-with-lease refuses when REMOTE/BRANCH holds a commit the branch lacks" {
  # What --force-if-includes checks (git-push(1): "verifies if the tip of the remote-tracking
  # ref is reachable from one of the reflog entries of the local branch"), here checked
  # before the rebase against the branch itself: their commit was fetched but never taken in.
  cd "$(make_remote_fixture)"
  (
    cd "$TEST_TMPDIR/other" || exit 2
    git checkout -q feature
    echo d > d.txt && git add d.txt && git commit -q -m "their work"
    git push -q origin feature
  )
  git fetch -q origin
  their_tip="$(git -C "$TEST_TMPDIR/other" rev-parse feature)"
  before="$(git rev-parse HEAD)"
  run "$SCRIPT" --force-push-with-lease
  [ "$status" -eq 2 ]
  [[ "$output" == *"refs/remotes/origin/feature holds commits feature does not"* ]]
  [ "$(git -C "$TEST_TMPDIR/remote.git" rev-parse feature)" = "$their_tip" ]
  [ "$(git rev-parse HEAD)" = "$before" ]
}

@test "rebase: the lease is the remote tip recorded before the run's own fetch" {
  # A fetch during the run (the script's, or one in the background) makes origin/feature
  # current; git-push(1): "supplying this option without an expected value ... interacts very
  # badly with anything that implicitly runs git fetch". The stand-in's fetch takes every
  # branch, as `git fetch --all` in the background would.
  cd "$(make_remote_fixture)"
  (
    cd "$TEST_TMPDIR/other" || exit 2
    git checkout -q feature
    echo d > d.txt && git add d.txt && git commit -q -m "their work"
    git push -q origin feature
  )
  their_tip="$(git -C "$TEST_TMPDIR/other" rev-parse feature)"
  # shellcheck disable=SC2016 # bash for the stand-in
  git_standin 'if [[ $1 == fetch ]]; then "$real_git" fetch -q origin; fi'
  run "$SCRIPT" --fetch --force-push-with-lease
  [ "$status" -eq 2 ]
  [[ "$output" == *"push failed"* ]]
  [ "$(git -C "$TEST_TMPDIR/remote.git" rev-parse feature)" = "$their_tip" ]
}

@test "rebase: by default a branch inside the rebased range is left where it is" {
  # The reviewer's case: --update-refs was passed unasked and moved colleague-wip.
  repo="$(make_inner_branch_fixture)"
  cd "$repo"
  wip="$(git rev-parse colleague-wip)"
  run "$SCRIPT"
  [ "$status" -eq 0 ]
  [ "$(git rev-parse colleague-wip)" = "$wip" ]
}

@test "rebase: by default rebase.updateRefs in the configuration does not move other branches" {
  # git-config(1), rebase.updateRefs: "If set to true enable --update-refs option by default";
  # git-rebase(1): "--no-update-refs ... can be used to override and disable this setting".
  repo="$(make_inner_branch_fixture)"
  cd "$repo"
  git config rebase.updateRefs true
  wip="$(git rev-parse colleague-wip)"
  run "$SCRIPT"
  [ "$status" -eq 0 ]
  [ "$(git rev-parse colleague-wip)" = "$wip" ]
}

@test "rebase: --update-refs moves a branch inside the rebased range onto the rewritten commit" {
  repo="$(make_inner_branch_fixture)"
  cd "$repo"
  wip="$(git rev-parse colleague-wip)"
  run "$SCRIPT" --update-refs
  [ "$status" -eq 0 ]
  [ "$(git rev-parse colleague-wip)" != "$wip" ]
  [ "$(git rev-parse colleague-wip)" = "$(git rev-parse HEAD~1)" ]
}

@test "rebase: --help says what --update-refs does" {
  run "$SCRIPT" --help
  [ "$status" -eq 0 ]
  [[ "$output" == *"--update-refs"*"other local branches"* ]]
}

@test "rebase: a symbolic-ref that prints no branch name exits 2" {
  repo="$(make_clean_fixture)"
  cd "$repo"
  # shellcheck disable=SC2016 # bash for the stand-in
  git_standin 'if [[ $1 == symbolic-ref ]]; then exit 0; fi'
  run "$SCRIPT" --dry-run
  [ "$status" -eq 2 ]
  [[ "$output" == *"git symbolic-ref printed no branch name"* ]]
}

@test "rebase: a rev-parse that prints no object name exits 2 instead of predicting" {
  repo="$(make_conflict_fixture)"
  cd "$repo"
  # shellcheck disable=SC2016 # bash for the stand-in
  git_standin 'if [[ $1 == rev-parse && $2 == --verify ]]; then exit 0; fi'
  run "$SCRIPT" --dry-run
  [ "$status" -eq 2 ]
  [[ "$output" == *"printed no commit"* ]]
  [[ "$output" != *"predicted conflicting files"* ]]
}

@test "rebase: a merge-tree --write-tree that exits 0 printing no tree exits 2" {
  # git-merge-tree(1), OUTPUT: the output begins with "OID of toplevel tree".
  repo="$(make_conflict_fixture)"
  cd "$repo"
  # shellcheck disable=SC2016 # bash for the stand-in
  git_standin 'if [[ $1 == merge-tree && $2 == --write-tree ]]; then exit 0; fi'
  run "$SCRIPT" --dry-run
  [ "$status" -eq 2 ]
  [[ "$output" == *"printed no tree"* ]]
  [[ "$output" != *"predicted conflicting files: 0"* ]]
}

@test "rebase: a merge-tree that fails (status above 1) exits 2 instead of predicting zero" {
  repo="$(make_conflict_fixture)"
  cd "$repo"
  # git-merge-tree(1): "If the merge is not able to complete (or start) due to some kind
  # of error, the exit status is something other than 0 or 1".
  # shellcheck disable=SC2016 # bash for the stand-in
  git_standin 'if [[ $1 == merge-tree && $2 == --write-tree ]]; then
  echo "fatal: stand-in merge-tree failure" >&2
  exit 128
fi'
  run "$SCRIPT" --dry-run
  [ "$status" -eq 2 ]
  [[ "$output" == *"stand-in merge-tree failure"* ]]
  [[ "$output" != *"predicted conflicting files: 0"* ]]
}

@test "rebase: on a git without merge-tree --merge-base (2.38, 2.39) the prediction still counts" {
  repo="$(make_conflict_fixture)"
  cd "$repo"
  # git 2.38 and 2.39 have --write-tree but not --merge-base, and refuse an unknown
  # option with a usage message and exit 129.
  # shellcheck disable=SC2016 # bash for the stand-in
  git_standin 'if [[ $1 == merge-tree ]]; then
  if [[ $2 == -h ]]; then
    "$real_git" merge-tree -h 2>&1 | grep -v -- "merge-base"
    exit 129
  fi
  for a in "$@"; do
    [[ $a == --merge-base* ]] && { echo "error: unknown option merge-base" >&2; exit 129; }
  done
fi'
  run "$SCRIPT" --dry-run
  [ "$status" -eq 0 ]
  [[ "$output" == *"predicted conflicting files: 1"* ]]
}

@test "rebase: a conflicted merge with no conflicted file listed still counts as a conflict" {
  repo="$(make_clean_fixture)"
  cd "$repo"
  # git-merge-tree(1): "Do NOT interpret an empty Conflicted file info list as a clean
  # merge; check the exit status" (some directory rename conflicts list no file).
  # shellcheck disable=SC2016 # bash for the stand-in
  git_standin 'if [[ $1 == merge-tree && $2 == --write-tree ]]; then
  echo 4b825dc642cb6eb9a060e54bf8d69288fbee4904
  exit 1
fi'
  run "$SCRIPT" --max-conflicts 0
  [ "$status" -eq 1 ]
  [[ "$output" == *"predicted conflicting files: 1"* ]]
}

@test "rebase: a merge-tree usage text that cannot be read exits 2" {
  repo="$(make_clean_fixture)"
  cd "$repo"
  # shellcheck disable=SC2016 # bash for the stand-in
  git_standin 'if [[ $1 == merge-tree && $2 == -h ]]; then
  echo "fatal: stand-in cannot run" >&2
  exit 128
fi'
  run "$SCRIPT" --dry-run
  [ "$status" -eq 2 ]
  [[ "$output" == *"git merge-tree -h"* ]]
}

@test "rebase: fallback pre-flight does not count a cleanly merged file as a conflict" {
  repo="$(make_both_changed_clean_fixture)"
  cd "$repo"
  hide_write_tree
  run "$SCRIPT" --dry-run
  [ "$status" -eq 0 ]
  [[ "$output" == *"predicted conflicting files: 0"* ]]
}

# Control for the test above: the fallback still finds a real conflict, so a fallback that
# printed 0 for everything would fail here.
@test "rebase: control: fallback pre-flight counts a conflicting file" {
  repo="$(make_conflict_fixture)"
  cd "$repo"
  hide_write_tree
  run "$SCRIPT" --dry-run
  [ "$status" -eq 0 ]
  [[ "$output" == *"predicted conflicting files: 1"* ]]
}

@test "rebase: a failing fallback merge-tree exits 2 instead of predicting zero" {
  repo="$(make_conflict_fixture)"
  cd "$repo"
  # shellcheck disable=SC2016 # bash for the stand-in
  git_standin 'if [[ $1 == merge-tree && $2 == -h ]]; then
  echo "'"$OLD_MERGE_TREE_USAGE"'" >&2
  exit 129
fi
if [[ $1 == merge-tree ]]; then
  echo "fatal: stand-in legacy merge-tree failure" >&2
  exit 128
fi'
  run "$SCRIPT" --dry-run
  [ "$status" -eq 2 ]
  [[ "$output" == *"stand-in legacy merge-tree failure"* ]]
}

@test "rebase: pre-flight does not count a cleanly merged file as a conflict" {
  repo="$(make_both_changed_clean_fixture)"
  cd "$repo"
  run "$SCRIPT" --dry-run
  [ "$status" -eq 0 ]
  [[ "$output" == *"predicted conflicting files: 0"* ]]
}

@test "rebase: with --update-refs, passes it when git rebase -h lists it" {
  # `git rebase -h` prints its usage and exits 129, as git does for -h.
  # shellcheck disable=SC2016 # bash for the stand-in
  git_standin 'if [[ $1 == rebase && $2 == -h ]]; then
  printf "usage: git rebase [-i] [options]\n    --[no-]update-refs    update branches\n"
  exit 129
fi'
  repo="$(make_clean_fixture)"
  cd "$repo"
  run "$SCRIPT" --dry-run --update-refs
  [ "$status" -eq 0 ]
  [[ "$output" == *"would run: git rebase --autosquash --update-refs refs/heads/main"* ]]
}

@test "rebase: without --update-refs, passes --no-update-refs when git rebase -h lists it" {
  # shellcheck disable=SC2016 # bash for the stand-in
  git_standin 'if [[ $1 == rebase && $2 == -h ]]; then
  printf "usage: git rebase [-i] [options]\n    --[no-]update-refs    update branches\n"
  exit 129
fi'
  repo="$(make_clean_fixture)"
  cd "$repo"
  run "$SCRIPT" --dry-run
  [ "$status" -eq 0 ]
  [[ "$output" == *"would run: git rebase --autosquash --no-update-refs refs/heads/main"* ]]
}

@test "rebase: leaves out --no-update-refs when git rebase -h does not list it" {
  # shellcheck disable=SC2016 # bash for the stand-in
  git_standin 'if [[ $1 == rebase && $2 == -h ]]; then
  printf "usage: git rebase [-i] [options]\n    --autosquash    move commits\n"
  exit 129
fi'
  repo="$(make_clean_fixture)"
  cd "$repo"
  run "$SCRIPT" --dry-run
  [ "$status" -eq 0 ]
  [[ "$output" == *"would run: git rebase --autosquash refs/heads/main"* ]]
}

@test "rebase: --update-refs on a git rebase without it exits 2" {
  # shellcheck disable=SC2016 # bash for the stand-in
  git_standin 'if [[ $1 == rebase && $2 == -h ]]; then
  printf "usage: git rebase [-i] [options]\n    --autosquash    move commits\n"
  exit 129
fi'
  repo="$(make_clean_fixture)"
  cd "$repo"
  run "$SCRIPT" --dry-run --update-refs
  [ "$status" -eq 2 ]
  [[ "$output" == *"--update-refs"*"git 2.38"* ]]
}

@test "rebase: a tag named like the base branch never stands in for the branch" {
  # gitrevisions(7): a name is looked up as refs/<name>, then refs/tags/<name>, then
  # refs/heads/<name>, so a tag `main` wins over the branch `main` wherever "main" is resolved.
  repo="$(make_clean_fixture)"
  cd "$repo"
  git tag main main~1 2> /dev/null
  branch_tip="$(git rev-parse refs/heads/main)"
  run "$SCRIPT" --json-report="$TEST_TMPDIR/r.json"
  [ "$status" -eq 0 ]
  [ "$(git rev-parse HEAD~1)" = "$branch_tip" ]
}

@test "rebase: with --fetch, a tag named like REMOTE/BASE never stands in for the fetched branch" {
  cd "$(make_remote_fixture)"
  (
    cd "$TEST_TMPDIR/other" || exit 2
    echo b > b.txt && git add b.txt && git commit -q -m "remote work"
    git push -q origin main
  )
  remote_tip="$(git -C "$TEST_TMPDIR/other" rev-parse HEAD)"
  # A local tag "origin/main" at the old root, and a tag "main" on the remote at it too.
  git tag origin/main "$(git rev-list --max-parents=0 HEAD)"
  git -C "$TEST_TMPDIR/other" tag main HEAD~1
  git -C "$TEST_TMPDIR/other" push -q origin refs/tags/main
  run "$SCRIPT" --fetch
  [ "$status" -eq 0 ]
  [ "$(git rev-parse HEAD~1)" = "$remote_tip" ]
}

@test "rebase: --dry-run changes nothing in the repository" {
  repo="$(make_clean_fixture)"
  cd "$repo"
  local before
  before="$(tree_snapshot "$repo")"
  run "$SCRIPT" --dry-run
  [ "$status" -eq 0 ]
  assert_equal "$(tree_snapshot "$repo")" "$before"
}
