#!/usr/bin/env bats
# shellcheck disable=SC2034
# Smoke tests for scripts/git/worktree-helper.sh.

load '../../_helpers.bash'

make_repo() {
  local repo="$TEST_TMPDIR/parent/repo"
  mkdir -p "$repo"
  (
    cd "$repo" || exit 2
    git init -q -b main
    git config user.email t@example.com
    git config user.name Tester
    echo a > a.txt && git add a.txt && git commit -q -m "init"
  )
  printf '%s' "$repo"
}

setup() {
  utilifex_test_setup
  UTILIFEX_LOG_LEVEL=INFO
  export UTILIFEX_LOG_LEVEL
  SCRIPT="$UTILIFEX_REPO_ROOT/scripts/git/worktree-helper.sh"
}

teardown() { utilifex_test_teardown; }

@test "worktree: --help lists subcommands" {
  run "$SCRIPT" --help
  [ "$status" -eq 0 ]
  [[ "$output" == *"create"* ]]
  [[ "$output" == *"list"* ]]
  [[ "$output" == *"clean"* ]]
  [[ "$output" == *"switch"* ]]
}

@test "worktree: missing subcommand exits 2" {
  repo="$(make_repo)"
  cd "$repo"
  run "$SCRIPT"
  [ "$status" -eq 2 ]
}

@test "worktree: list shows the primary worktree as clean" {
  repo="$(make_repo)"
  cd "$repo"
  run "$SCRIPT" list
  [ "$status" -eq 0 ]
  [[ "$output" == *"$repo"* ]]
  [[ "$output" == *"[clean]"* ]]
  [[ "$output" == *"total=1"* ]]
}

@test "worktree: -- ends the options, before or after the subcommand" {
  # docs/style.md and lib/bash/args.sh: options are read "anywhere before --"; it is never refused
  # as "Unknown arg: --".
  repo="$(make_repo)"
  cd "$repo"
  run "$SCRIPT" list --
  [ "$status" -eq 0 ]
  [[ "$output" == *"total=1"* ]]
  run "$SCRIPT" -- list
  [ "$status" -eq 0 ]
  [[ "$output" == *"total=1"* ]]
}

@test "worktree: a word after -- is an operand, never an option" {
  repo="$(make_repo)"
  cd "$repo"
  run "$SCRIPT" create -- --from
  [ "$status" -eq 2 ]
  [[ "$output" != *"Unknown arg"* ]]
  [[ "$output" == *"--from"* ]]
  [ ! -e "$TEST_TMPDIR/parent/repo---from" ]
  run "$SCRIPT" create -- wip-fix
  [ "$status" -eq 0 ]
  [ -d "$TEST_TMPDIR/parent/repo-wip-fix" ]
}

@test "worktree: list and clean refuse a NAME rather than ignore it" {
  # `clean -- --dry-run` is a clean given the operand "--dry-run": run, it would prune for real.
  repo="$(make_repo)"
  cd "$repo"
  run "$SCRIPT" clean extra
  [ "$status" -eq 2 ]
  [[ "$output" == *"clean takes no NAME"* ]]
  run "$SCRIPT" clean -- --dry-run
  [ "$status" -eq 2 ]
  [[ "$output" == *"clean takes no NAME; got '--dry-run'"* ]]
  run "$SCRIPT" list extra
  [ "$status" -eq 2 ]
}

@test "worktree: create produces a sibling dir on a new branch" {
  repo="$(make_repo)"
  cd "$repo"
  run "$SCRIPT" create wip-fix
  [ "$status" -eq 0 ]
  [ -d "$TEST_TMPDIR/parent/repo-wip-fix" ]
  run git -C "$TEST_TMPDIR/parent/repo-wip-fix" branch --show-current
  [ "$output" = "wip-fix" ]
}

@test "worktree: create refuses if target already exists" {
  repo="$(make_repo)"
  cd "$repo"
  mkdir "$TEST_TMPDIR/parent/repo-occupied"
  run "$SCRIPT" create occupied
  [ "$status" -eq 2 ]
}

@test "worktree: switch prints a cd line" {
  repo="$(make_repo)"
  cd "$repo"
  "$SCRIPT" create x > /dev/null
  run "$SCRIPT" switch x
  [ "$status" -eq 0 ]
  [[ "$output" == cd\ * ]]
  [[ "$output" == *"repo-x"* ]]
}

@test "worktree: switch to non-existent worktree exits 2" {
  repo="$(make_repo)"
  cd "$repo"
  run "$SCRIPT" switch does-not-exist
  [ "$status" -eq 2 ]
}

@test "worktree: clean prunes deleted-worktree gitdir entries" {
  repo="$(make_repo)"
  cd "$repo"
  "$SCRIPT" create gone > /dev/null
  # Common real-world flow: rm the whole worktree directory, then prune.
  rm -rf "$TEST_TMPDIR/parent/repo-gone"
  run "$SCRIPT" clean
  [ "$status" -eq 0 ]
  # The pruned entry should no longer appear in `git worktree list`.
  list="$(git worktree list --porcelain)"
  ! grep -q 'repo-gone' <<< "$list" || return 1
}

@test "worktree: --json-report emits valid v1 schema for list" {
  repo="$(make_repo)"
  cd "$repo"
  REPORT="$TEST_TMPDIR/r.json"
  run "$SCRIPT" --json-report="$REPORT" list
  [ "$status" -eq 0 ]
  report="$(cat "$REPORT")"
  [[ "$report" == *'"schema_version": 1'* ]]
  [[ "$report" == *'"name": "worktree-helper"'* ]]
  [[ "$report" == *'"total": 1'* ]]
}

@test "worktree: from a linked worktree, paths anchor on the main worktree" {
  repo="$(make_repo)"
  cd "$repo"
  "$SCRIPT" create one > /dev/null
  "$SCRIPT" create two > /dev/null
  cd "$TEST_TMPDIR/parent/repo-one"
  run "$SCRIPT" switch two
  [ "$status" -eq 0 ]
  # git reports the physical path, which TEST_TMPDIR is (tests/_helpers.bash).
  [[ "$output" == "cd $TEST_TMPDIR/parent/repo-two" ]]
}

# fail_git_worktree SUBCOMMAND: a stand-in git, first on PATH, that fails
# `git worktree SUBCOMMAND` with exit 128 and runs the real git for everything else.
fail_git_worktree() {
  local real_git
  real_git="$(command -v git)"
  stand_in git "$(cat <<STUB
if [[ \$1 == worktree && \$2 == "$1" ]]; then
  echo "fatal: stand-in worktree $1 failure" >&2
  exit 128
fi
exec "$real_git" "\$@"
STUB
  )"
  PATH="$TEST_TMPDIR/bin:$PATH"
}

@test "worktree: outside a git repo, exits 2" {
  cd "$TEST_TMPDIR"
  run "$SCRIPT" list
  [ "$status" -eq 2 ]
}

@test "worktree: --from without a value exits 2" {
  repo="$(make_repo)"
  cd "$repo"
  run "$SCRIPT" create x --from
  [ "$status" -eq 2 ]
  [[ "$output" == *"--from requires a value"* ]]
}

@test "worktree: create refuses a NAME that is not a valid branch name" {
  repo="$(make_repo)"
  cd "$repo"
  run "$SCRIPT" create '../escape'
  [ "$status" -eq 2 ]
  [[ "$output" == *"not a valid branch name"* ]]
  [ ! -e "$TEST_TMPDIR/parent/escape" ]
  [ ! -e "$TEST_TMPDIR/parent/repo-.." ]
}

@test "worktree: a --from value is a commit, never a git option" {
  repo="$(make_repo)"
  cd "$repo"
  # Without `--` between them, git would read this as its own --lock option.
  run "$SCRIPT" create locked --from=--lock
  [ "$status" -eq 2 ]
  run git worktree list --porcelain
  [[ "$output" != *"locked"* ]]
}

@test "worktree: a git worktree add that fails exits 2" {
  repo="$(make_repo)"
  cd "$repo"
  git branch taken
  run "$SCRIPT" --json-report="$TEST_TMPDIR/r.json" create taken
  [ "$status" -eq 2 ]
  [[ "$(cat "$TEST_TMPDIR/r.json")" == *'"status": "failure"'* ]]
}

@test "worktree: list reports a worktree whose status cannot be read and exits 2" {
  repo="$(make_repo)"
  cd "$repo"
  "$SCRIPT" create broken > /dev/null
  # A linked worktree's index lives under the main .git; a corrupt one makes
  # `git status` there fail ("index file smaller than expected").
  printf 'garbage' > "$repo/.git/worktrees/repo-broken/index"
  run "$SCRIPT" --json-report="$TEST_TMPDIR/r.json" list
  [ "$status" -eq 2 ]
  [[ "$output" == *"repo-broken [unreadable]"* ]]
  [[ "$(cat "$TEST_TMPDIR/r.json")" == *'"unreadable": 1'* ]]
}

@test "worktree: list marks a removed worktree prunable" {
  repo="$(make_repo)"
  cd "$repo"
  "$SCRIPT" create gone > /dev/null
  rm -rf "$TEST_TMPDIR/parent/repo-gone"
  run "$SCRIPT" --json-report="$TEST_TMPDIR/r.json" list
  [ "$status" -eq 0 ]
  [[ "$output" == *"repo-gone [prunable]"* ]]
  [[ "$(cat "$TEST_TMPDIR/r.json")" == *'"prunable": 1'* ]]
}

@test "worktree: clean removes the empty directory a pruned worktree left behind" {
  repo="$(make_repo)"
  cd "$repo"
  "$SCRIPT" create emptied > /dev/null
  find "$TEST_TMPDIR/parent/repo-emptied" -mindepth 1 -delete
  run "$SCRIPT" --json-report="$TEST_TMPDIR/r.json" clean
  [ "$status" -eq 0 ]
  [ ! -e "$TEST_TMPDIR/parent/repo-emptied" ]
  [[ "$(cat "$TEST_TMPDIR/r.json")" == *'"empty_dirs_removed": 1'* ]]
}

@test "worktree: clean leaves an empty sibling directory that was never a worktree" {
  repo="$(make_repo)"
  cd "$repo"
  mkdir "$TEST_TMPDIR/parent/repo-keep"
  run "$SCRIPT" clean
  [ "$status" -eq 0 ]
  [ -d "$TEST_TMPDIR/parent/repo-keep" ]
}

@test "worktree: clean --dry-run prunes nothing" {
  repo="$(make_repo)"
  cd "$repo"
  "$SCRIPT" create gone > /dev/null
  rm -rf "$TEST_TMPDIR/parent/repo-gone"
  run "$SCRIPT" --dry-run clean
  [ "$status" -eq 0 ]
  [[ "$(git worktree list --porcelain)" == *"repo-gone"* ]]
}

@test "worktree: a failing git worktree prune exits 2" {
  repo="$(make_repo)"
  cd "$repo"
  fail_git_worktree prune
  run "$SCRIPT" clean
  [ "$status" -eq 2 ]
  [[ "$output" == *"stand-in worktree prune failure"* ]]
}

@test "worktree: a failing git worktree list exits 2" {
  repo="$(make_repo)"
  cd "$repo"
  fail_git_worktree list
  run "$SCRIPT" list
  [ "$status" -eq 2 ]
}

@test "worktree: switch refuses a directory that is not a worktree" {
  repo="$(make_repo)"
  cd "$repo"
  mkdir "$TEST_TMPDIR/parent/repo-fake"
  run "$SCRIPT" switch fake
  [ "$status" -eq 2 ]
  [[ "$output" != cd\ * ]]
}

@test "worktree: a universal flag after the subcommand applies, as before it" {
  # docs/style.md, "Universal CLI flags": getopt(3)'s order, "getopt() permutes the contents of
  # argv as it scans", so `clean --dry-run` is the dry run users type, not a plain clean.
  repo="$(make_repo)"
  cd "$repo"
  "$SCRIPT" create emptied > /dev/null
  find "$TEST_TMPDIR/parent/repo-emptied" -mindepth 1 -delete
  run "$SCRIPT" clean --dry-run
  [ "$status" -eq 0 ]
  [ -d "$TEST_TMPDIR/parent/repo-emptied" ]
  [[ "$(git worktree list --porcelain)" == *"repo-emptied"* ]]
  run "$SCRIPT" create late --from HEAD --dry-run
  [ "$status" -eq 0 ]
  [ ! -e "$TEST_TMPDIR/parent/repo-late" ]
  run "$SCRIPT" list --json-report="$TEST_TMPDIR/late.json"
  [ "$status" -eq 0 ]
  [ -f "$TEST_TMPDIR/late.json" ]
}

@test "worktree: the script's own --from is read after the name, and nothing after --" {
  repo="$(make_repo)"
  cd "$repo"
  run "$SCRIPT" create --from HEAD early
  [ "$status" -eq 0 ]
  [ -d "$TEST_TMPDIR/parent/repo-early" ]
  run "$SCRIPT" clean -- --dry-run
  [ "$status" -eq 2 ]
}

@test "worktree: --help says the universal options go anywhere before --" {
  run "$SCRIPT" --help
  [ "$status" -eq 0 ]
  [[ "$output" == *"Universal options, anywhere before --"* ]]
  [[ "$output" == *"create NAME [--from COMMIT] [OPTIONS]"* ]]
}

@test "worktree: create --from starts the new branch at that commit" {
  repo="$(make_repo)"
  cd "$repo"
  first="$(git rev-parse HEAD)"
  echo b > b.txt && git add b.txt && git commit -q -m second
  run "$SCRIPT" create older --from "$first"
  [ "$status" -eq 0 ]
  [ "$(git -C "$TEST_TMPDIR/parent/repo-older" rev-parse HEAD)" = "$first" ]
  [ "$(git rev-parse refs/heads/older)" = "$first" ]
}

@test "worktree: list marks a worktree with changes dirty" {
  repo="$(make_repo)"
  cd "$repo"
  "$SCRIPT" create busy > /dev/null
  echo change > "$TEST_TMPDIR/parent/repo-busy/new.txt"
  run "$SCRIPT" --json-report="$TEST_TMPDIR/r.json" list
  [ "$status" -eq 0 ]
  [[ "$output" == *"repo-busy [dirty]"* ]]
  [[ "$(cat "$TEST_TMPDIR/r.json")" == *'"dirty": 1'* ]]
}

@test "worktree: list marks a bare main repository bare" {
  git init -q --bare -b main "$TEST_TMPDIR/bare.git"
  cd "$TEST_TMPDIR/bare.git"
  run "$SCRIPT" list
  [ "$status" -eq 0 ]
  [[ "$output" == *"bare.git [bare]"* ]]
}

@test "worktree: --dry-run clean removes no leftover directory" {
  repo="$(make_repo)"
  cd "$repo"
  "$SCRIPT" create emptied > /dev/null
  find "$TEST_TMPDIR/parent/repo-emptied" -mindepth 1 -delete
  run "$SCRIPT" --dry-run clean
  [ "$status" -eq 0 ]
  [[ "$output" == *"would run: rmdir -- $TEST_TMPDIR/parent/repo-emptied"* ]]
  [ -d "$TEST_TMPDIR/parent/repo-emptied" ]
}

@test "worktree: clean never removes a pruned worktree's directory that still holds files" {
  repo="$(make_repo)"
  cd "$repo"
  "$SCRIPT" create kept > /dev/null
  # Its .git file gone, git marks the worktree prunable; the user's file is still there.
  rm -f "$TEST_TMPDIR/parent/repo-kept/.git"
  run "$SCRIPT" clean
  [ "$status" -eq 0 ]
  [ -f "$TEST_TMPDIR/parent/repo-kept/a.txt" ]
}

@test "worktree: switch's cd line, evaluated, enters a path holding a space" {
  mkdir -p "$TEST_TMPDIR/with space/repo"
  (
    cd "$TEST_TMPDIR/with space/repo" || exit 2
    git init -q -b main
    git config user.email t@example.com
    git config user.name Tester
    echo a > a.txt && git add a.txt && git commit -q -m init
  )
  cd "$TEST_TMPDIR/with space/repo"
  "$SCRIPT" create spaced > /dev/null
  line="$("$SCRIPT" switch spaced)"
  eval "$line"
  [ "$PWD" = "$TEST_TMPDIR/with space/repo-spaced" ]
}

# How the tools that print shell code for eval do it: `ssh-agent -s`, `dircolors -b`,
# `brew shellenv` and `direnv export bash` print the code alone on standard output, with every
# message on standard error, and quote each value they print. Run at INFO, log lines on standard
# output would be run by eval: a --json-report value would be executed.

# switch_eval ARGS...: run the script, keep its standard output only, and eval it in a child
# shell started in the repository; print the directory the child ends in.
switch_eval() {
  local code
  code="$("$SCRIPT" "$@" 2>/dev/null)" # stderr is the run's messages, judged elsewhere
  printf '%s' "$code" >"$TEST_TMPDIR/stdout"
  bash -c 'eval "$1" && pwd' _ "$code"
}

@test "worktree: switch's standard output is one cd line, even with log lines and a report" {
  repo="$(make_repo)"
  cd "$repo"
  "$SCRIPT" create x >/dev/null
  run switch_eval --json-report="$TEST_TMPDIR/r.json" switch x
  [ "$status" -eq 0 ]
  assert_equal "$output" "$TEST_TMPDIR/parent/repo-x"
  run cat "$TEST_TMPDIR/stdout"
  [[ "$output" == "cd "* ]]
  assert_equal "${#lines[@]}" 1
}

@test "worktree: a hostile --json-report value is never executed by the eval" {
  repo="$(make_repo)"
  cd "$repo"
  "$SCRIPT" create x >/dev/null
  # No "/" after the directory: the report's directory exists, so the run goes ahead.
  run switch_eval "--json-report=$TEST_TMPDIR/r;touch pwned;" switch x
  assert_equal "$output" "$TEST_TMPDIR/parent/repo-x"
  run find "$TEST_TMPDIR" -name pwned
  assert_equal "$output" ""
}

@test "worktree: -n makes the eval run no banner, only the cd" {
  repo="$(make_repo)"
  cd "$repo"
  "$SCRIPT" create x >/dev/null
  run switch_eval -n switch x
  [ "$status" -eq 0 ]
  assert_equal "$output" "$TEST_TMPDIR/parent/repo-x"
  run cat "$TEST_TMPDIR/stdout"
  assert_equal "${#lines[@]}" 1
}

@test "worktree: a worktree name and a repository path holding shell syntax stay a path" {
  local repo="$TEST_TMPDIR/p\$(touch $TEST_TMPDIR/pwned) 'q/repo"
  mkdir -p "$repo"
  (
    cd "$repo" || exit 2
    git init -q -b main
    git config user.email t@example.com
    git config user.name Tester
    echo a >a.txt && git add a.txt && git commit -q -m init
  )
  cd "$repo"
  "$SCRIPT" create 'n$(touch-x)' >/dev/null
  run switch_eval switch 'n$(touch-x)'
  [ "$status" -eq 0 ]
  assert_equal "$output" "$TEST_TMPDIR/p\$(touch $TEST_TMPDIR/pwned) 'q/repo-n\$(touch-x)"
  [ ! -e "$TEST_TMPDIR/pwned" ]
}

@test "worktree: --dry-run create and clean change nothing beside or inside the repository" {
  repo="$(make_repo)"
  cd "$repo"
  "$SCRIPT" create gone >/dev/null
  rm -rf "$TEST_TMPDIR/parent/repo-gone"
  mkdir "$TEST_TMPDIR/parent/repo-gone"
  local before
  before="$(tree_snapshot "$TEST_TMPDIR/parent")"
  run "$SCRIPT" --dry-run create fresh
  [ "$status" -eq 0 ]
  run "$SCRIPT" --dry-run clean
  [ "$status" -eq 0 ]
  assert_equal "$(tree_snapshot "$TEST_TMPDIR/parent")" "$before"
}
