#!/usr/bin/env bats
# shellcheck disable=SC2034
# Tests for scripts/git/nuke-merged-branches.sh, run against real temporary repositories.
# Failures the installed git cannot be made to produce come from a stand-in `git` placed
# first on PATH, which runs the real git for every other command.

load '../../_helpers.bash'

# A repo with one merged feature branch, one unmerged feature branch, and main as HEAD.
make_fixture_repo() {
  local repo="$TEST_TMPDIR/repo"
  mkdir -p "$repo"
  (
    cd "$repo" || exit 2
    git init -q -b main
    git config user.email t@example.com
    git config user.name Tester
    echo init > a.txt && git add a.txt && git commit -q -m "init"
    git checkout -q -b merged-feature
    echo b > b.txt && git add b.txt && git commit -q -m "feature"
    git checkout -q main
    git merge -q --no-ff merged-feature -m "merge"
    git checkout -q -b unmerged-feature
    echo c > c.txt && git add c.txt && git commit -q -m "wip"
    git checkout -q main
  )
  printf '%s' "$repo"
}

# A clone of a bare remote where `feat` is merged into main and pushed, with REMOTE/HEAD set.
make_remote_fixture() {
  git init -q --bare -b main "$TEST_TMPDIR/remote.git"
  git clone -q "$TEST_TMPDIR/remote.git" "$TEST_TMPDIR/work" 2> /dev/null
  (
    cd "$TEST_TMPDIR/work" || exit 2
    git config user.email t@example.com
    git config user.name Tester
    echo a > a.txt && git add a.txt && git commit -q -m init
    git push -q origin main
    git checkout -q -b feat
    echo b > b.txt && git add b.txt && git commit -q -m feat
    git push -q origin feat
    git checkout -q main
    git merge -q --no-ff feat -m merge
    git push -q origin main
    git remote set-head origin main
  )
  printf '%s' "$TEST_TMPDIR/work"
}

# fail_git SUBCOMMAND STATUS: a stand-in git, first on PATH, that prints a fatal message
# and exits STATUS for SUBCOMMAND and runs the real git for everything else.
fail_git() {
  local real_git
  real_git="$(command -v git)"
  stand_in git "$(cat <<STUB
if [[ \$1 == "$1" ]]; then
  echo "fatal: stand-in $1 failure" >&2
  exit $2
fi
exec "$real_git" "\$@"
STUB
  )"
  PATH="$TEST_TMPDIR/bin:$PATH"
}

branches() { git branch --format='%(refname:short)'; }

setup() {
  utilifex_test_setup
  UTILIFEX_LOG_LEVEL=INFO
  export UTILIFEX_LOG_LEVEL
  SCRIPT="$UTILIFEX_REPO_ROOT/scripts/git/nuke-merged-branches.sh"
}

teardown() { utilifex_test_teardown; }

@test "nuke: --help mentions usage" {
  run "$SCRIPT" --help
  [ "$status" -eq 0 ]
  [[ "$output" == *"--base"* ]]
  [[ "$output" == *"--protect"* ]]
}

@test "nuke: outside a git repo, exits 2" {
  cd "$TEST_TMPDIR"
  run "$SCRIPT"
  [ "$status" -eq 2 ]
}

@test "nuke: inside the .git directory (no work tree), exits 2 and deletes nothing" {
  # `git rev-parse --is-inside-work-tree` prints "false" and exits 0 there.
  repo="$(make_fixture_repo)"
  cd "$repo/.git"
  run "$SCRIPT" --force
  [ "$status" -eq 2 ]
  [[ "$output" == *"not inside a git work tree"* ]]
  grep -qx 'merged-feature' <<< "$(git -C "$repo" branch --format='%(refname:short)')"
}

@test "nuke: an option given without its value exits 2" {
  repo="$(make_fixture_repo)"
  cd "$repo"
  run "$SCRIPT" --base
  [ "$status" -eq 2 ]
  [[ "$output" == *"--base requires a value"* ]]
  grep -qx 'merged-feature' <<< "$(branches)"
}

@test "nuke: -- ends the options, as the documented rule says" {
  # docs/style.md and lib/bash/args.sh: options are read "anywhere before --"; it is never refused
  # as "Unknown arg: --".
  repo="$(make_fixture_repo)"
  cd "$repo"
  run "$SCRIPT" --dry-run --
  [ "$status" -eq 0 ]
  [[ "$output" == *"would run: git branch -d -- merged-feature"* ]]
}

@test "nuke: a word after -- is an operand, which this script refuses, deleting nothing" {
  repo="$(make_fixture_repo)"
  cd "$repo"
  run "$SCRIPT" -- --force
  [ "$status" -eq 2 ]
  [[ "$output" == *"takes no operand"*"--force"* ]]
  grep -qx 'merged-feature' <<<"$(branches)"
}

@test "nuke: dry-run lists merged branches without deleting and counts them as would-delete" {
  repo="$(make_fixture_repo)"
  cd "$repo"
  run "$SCRIPT" --dry-run --json-report="$TEST_TMPDIR/r.json"
  [ "$status" -eq 0 ]
  [[ "$output" == *"would run: git branch -d -- merged-feature"* ]]
  grep -qx 'merged-feature' <<< "$(branches)"
  report="$(cat "$TEST_TMPDIR/r.json")"
  [[ "$report" == *'"status": "dry-run"'* ]]
  [[ "$report" == *'"local_would_delete": 1'* ]]
  [[ "$report" == *'"local_deleted": 0'* ]]
}

@test "nuke: real run deletes merged-feature and keeps unmerged-feature" {
  repo="$(make_fixture_repo)"
  cd "$repo"
  run "$SCRIPT" --json-report="$TEST_TMPDIR/r.json"
  [ "$status" -eq 0 ]
  ! grep -qx 'merged-feature' <<< "$(branches)" || return 1
  grep -qx 'unmerged-feature' <<< "$(branches)"
  grep -qx 'main' <<< "$(branches)"
  report="$(cat "$TEST_TMPDIR/r.json")"
  [[ "$report" == *'"schema_version": 1'* ]]
  [[ "$report" == *'"name": "nuke-merged-branches"'* ]]
  [[ "$report" == *'"category": "git"'* ]]
  [[ "$report" == *'"status": "success"'* ]]
  [[ "$report" == *'"local_deleted": 1'* ]]
}

@test "nuke: --protect glob skips matching branch" {
  repo="$(make_fixture_repo)"
  cd "$repo"
  git checkout -q -b release-2026.04
  echo r > r.txt && git add r.txt && git commit -q -m "r"
  git checkout -q main
  git merge -q --no-ff release-2026.04 -m "merge release"
  run "$SCRIPT" --protect 'release-*'
  [ "$status" -eq 0 ]
  grep -qx 'release-2026.04' <<< "$(branches)"
  ! grep -qx 'merged-feature' <<< "$(branches)" || return 1
}

@test "nuke: refuses on dirty tree without --force" {
  repo="$(make_fixture_repo)"
  cd "$repo"
  echo dirty > pending.txt # untracked file -> dirty
  run "$SCRIPT"
  [ "$status" -eq 2 ]
  grep -qx 'merged-feature' <<< "$(branches)"
}

@test "nuke: a merged branch checked out in another worktree is skipped, not failed" {
  repo="$(make_fixture_repo)"
  cd "$repo"
  git worktree add -q "$TEST_TMPDIR/wt" merged-feature
  run "$SCRIPT" --json-report="$TEST_TMPDIR/r.json"
  [ "$status" -eq 0 ]
  [[ "$output" == *"merged-feature (checked out in a worktree)"* ]]
  grep -qx 'merged-feature' <<< "$(branches)"
  [[ "$(cat "$TEST_TMPDIR/r.json")" == *'"skipped": 1'* ]]
}

@test "nuke: a deletion git refuses is reported, the rest are done, and the run exits 2" {
  repo="$(make_fixture_repo)"
  cd "$repo"
  # merged-two points at the first commit, which every branch contains, so `git branch -d`
  # accepts it. HEAD sits on the first commit, so merged-feature is merged into main but
  # not into HEAD, and `git branch -d` refuses it.
  root="$(git rev-list --max-parents=0 HEAD)"
  git branch merged-two "$root"
  git checkout -q -b old-base "$root"
  run "$SCRIPT" --json-report="$TEST_TMPDIR/r.json"
  [ "$status" -eq 2 ]
  grep -qx 'merged-feature' <<< "$(branches)"
  ! grep -qx 'merged-two' <<< "$(branches)" || return 1
  [[ "$output" == *"could not delete local: merged-feature"* ]]
  report="$(cat "$TEST_TMPDIR/r.json")"
  [[ "$report" == *'"status": "failure"'* ]]
  [[ "$report" == *'"exit_code": 2'* ]]
  [[ "$report" == *'"local_deleted": 1'* ]]
  [[ "$report" == *'"failed": 1'* ]]
}

@test "nuke: a failing branch listing stops the run with exit 2" {
  repo="$(make_fixture_repo)"
  cd "$repo"
  fail_git for-each-ref 128
  run "$SCRIPT" --json-report="$TEST_TMPDIR/r.json"
  [ "$status" -eq 2 ]
  [[ "$output" == *"stand-in for-each-ref failure"* ]]
  [[ "$(cat "$TEST_TMPDIR/r.json")" == *'"status": "failure"'* ]]
  grep -qx 'merged-feature' <<< "$(branches)"
}

@test "nuke: a failing git status stops the run with exit 2" {
  repo="$(make_fixture_repo)"
  cd "$repo"
  fail_git status 128
  run "$SCRIPT"
  [ "$status" -eq 2 ]
  grep -qx 'merged-feature' <<< "$(branches)"
}

@test "nuke: --remote never treats REMOTE/HEAD as a branch to delete" {
  cd "$(make_remote_fixture)"
  run "$SCRIPT" --remote --dry-run
  [ "$status" -eq 0 ]
  feat="$(git rev-parse refs/remotes/origin/feat)"
  [[ "$output" == *"would run: git push --force-with-lease=refs/heads/feat:$feat -- origin :refs/heads/feat"* ]]
  [[ "$output" != *"--delete -- origin HEAD"* ]]
  [[ "$output" != *"--delete -- origin origin"* ]]
}

@test "nuke: --remote deletes a merged remote branch" {
  cd "$(make_remote_fixture)"
  run "$SCRIPT" --remote --json-report="$TEST_TMPDIR/r.json"
  [ "$status" -eq 0 ]
  run git -C "$TEST_TMPDIR/remote.git" branch --format='%(refname:short)'
  ! grep -qx 'feat' <<< "$output" || return 1
  [[ "$(cat "$TEST_TMPDIR/r.json")" == *'"remote_deleted": 1'* ]]
}

@test "nuke: a remote branch another clone deleted is no candidate once the remote is fetched" {
  cd "$(make_remote_fixture)"
  # The remote-tracking ref here is stale: git fetch --prune removes it before anything is judged.
  git --git-dir="$TEST_TMPDIR/remote.git" branch -D feat > /dev/null
  run "$SCRIPT" --remote --json-report="$TEST_TMPDIR/r.json"
  [ "$status" -eq 0 ]
  [[ "$(cat "$TEST_TMPDIR/r.json")" == *'"remote_deleted": 0'* ]]
}

# other_clone: a second clone of the bare remote, as another developer's.
other_clone() {
  git clone -q "$TEST_TMPDIR/remote.git" "$TEST_TMPDIR/other" 2> /dev/null
  git -C "$TEST_TMPDIR/other" config user.email o@example.com
  git -C "$TEST_TMPDIR/other" config user.name Other
}

@test "nuke: --remote never deletes a branch another clone advanced since the last fetch" {
  cd "$(make_remote_fixture)"
  other_clone
  # The other clone adds an unmerged commit to feat. Here origin/feat still names the merged tip.
  (
    cd "$TEST_TMPDIR/other" || exit 2
    git checkout -q feat
    echo more > more.txt && git add more.txt && git commit -q -m more
    git push -q origin feat
  )
  advanced="$(git -C "$TEST_TMPDIR/other" rev-parse HEAD)"
  [ "$(git rev-parse refs/remotes/origin/feat)" != "$advanced" ]
  run "$SCRIPT" --remote --json-report="$TEST_TMPDIR/r.json"
  [ "$status" -eq 0 ]
  [ "$(git --git-dir="$TEST_TMPDIR/remote.git" rev-parse refs/heads/feat)" = "$advanced" ]
  [[ "$(cat "$TEST_TMPDIR/r.json")" == *'"remote_deleted": 0'* ]]
}

@test "nuke: a remote branch that moves between the fetch and the push is kept by the lease, exit 2" {
  # git-push(1): "--force-with-lease=<refname>:<expect> will protect the named ref (alone), if it
  # is going to be updated, by requiring its current value to be the same as the specified value
  # <expect>". A deletion is such an update.
  cd "$(make_remote_fixture)"
  other_clone
  # A stand-in git that, just before the script's push, lets the other clone push to feat.
  real_git="$(command -v git)"
  stand_in git "$(cat <<STUB
if [[ \$1 == push && ! -e "$TEST_TMPDIR/raced" ]]; then
  : > "$TEST_TMPDIR/raced"
  (
    cd "$TEST_TMPDIR/other" || exit 2
    "$real_git" checkout -q feat
    echo race > race.txt
    "$real_git" add race.txt
    "$real_git" commit -q -m race
    "$real_git" push -q origin feat
  ) || exit 99
fi
exec "$real_git" "\$@"
STUB
  )"
  PATH="$TEST_TMPDIR/bin:$PATH"
  run "$SCRIPT" --remote --json-report="$TEST_TMPDIR/r.json"
  [ "$status" -eq 2 ]
  [ -e "$TEST_TMPDIR/raced" ]
  [[ "$output" == *"could not delete remote: origin/feat"* ]]
  [ "$("$real_git" --git-dir="$TEST_TMPDIR/remote.git" rev-parse refs/heads/feat)" = \
    "$("$real_git" -C "$TEST_TMPDIR/other" rev-parse HEAD)" ]
  report="$(cat "$TEST_TMPDIR/r.json")"
  [[ "$report" == *'"remote_deleted": 0'* ]]
  [[ "$report" == *'"status": "failure"'* ]]
}

@test "nuke: --remote never deletes the remote's default branch" {
  cd "$(make_remote_fixture)"
  # develop is merged into main and is the remote's default branch (its HEAD).
  git branch develop main
  git push -q origin develop
  git --git-dir="$TEST_TMPDIR/remote.git" symbolic-ref HEAD refs/heads/develop
  run "$SCRIPT" --remote --json-report="$TEST_TMPDIR/r.json"
  [ "$status" -eq 0 ]
  [[ "$output" == *"origin/develop (the remote's default branch)"* ]]
  git --git-dir="$TEST_TMPDIR/remote.git" rev-parse --verify -q refs/heads/develop > /dev/null
  run git --git-dir="$TEST_TMPDIR/remote.git" rev-parse --verify -q refs/heads/feat
  [ "$status" -ne 0 ]
}

@test "nuke: --remote judges a remote branch against the remote's base, not an unpushed local one" {
  cd "$(make_remote_fixture)"
  git checkout -q -b feat2
  echo f2 > f2.txt && git add f2.txt && git commit -q -m f2
  git push -q origin feat2
  git checkout -q main
  git merge -q --no-ff feat2 -m "merge feat2, not pushed"
  run "$SCRIPT" --remote
  [ "$status" -eq 0 ]
  git --git-dir="$TEST_TMPDIR/remote.git" rev-parse --verify -q refs/heads/feat2 > /dev/null
}

@test "nuke: --remote with a remote that is not configured exits 2" {
  repo="$(make_fixture_repo)"
  cd "$repo"
  run "$SCRIPT" --remote --remote-name nosuch
  [ "$status" -eq 2 ]
  [[ "$output" == *"no remote named 'nosuch'"* ]]
  grep -qx 'merged-feature' <<< "$(branches)"
}

@test "nuke: --dry-run changes nothing in the repository" {
  repo="$(make_fixture_repo)"
  cd "$repo"
  local before
  before="$(tree_snapshot "$repo")"
  run "$SCRIPT" --dry-run
  [ "$status" -eq 0 ]
  assert_equal "$(tree_snapshot "$repo")" "$before"
}
