#!/usr/bin/env bats
# Unit tests for lib/bash/git.sh, against real repositories made in the test's directory.

load '../_helpers.bash'

setup() {
  utilifex_test_setup
  source_all
  source_lib git.sh
  export GIT_CONFIG_NOSYSTEM=1 HOME="$TEST_TMPDIR"
  git init -q repo
  git -C repo -c user.name=t -c user.email=t@example.invalid commit -q --allow-empty -m init
}

teardown() { utilifex_test_teardown; }

@test "git_require_work_tree passes inside a work tree" {
  cd repo
  run git_require_work_tree
  [ "$status" -eq 0 ]
}

@test "git_require_work_tree exits 2 outside a repository and inside .git" {
  run git_require_work_tree
  [ "$status" -eq 2 ]
  assert_contains "$output" "not inside a git work tree"
  cd repo/.git
  run git_require_work_tree
  [ "$status" -eq 2 ]
  assert_contains "$output" "not inside a git work tree"
}

@test "git_require_repository passes in a bare repository and exits 2 outside any" {
  git init -q --bare bare.git
  cd bare.git
  git_require_repository
  cd "$TEST_TMPDIR"
  run git_require_repository
  [ "$status" -eq 2 ]
  assert_contains "$output" "not inside a git repository"
}

@test "git_require_remote passes for a configured remote and names a missing one" {
  cd repo
  git remote add origin "$TEST_TMPDIR/elsewhere.git"
  git_require_remote origin
  run git_require_remote upstream
  [ "$status" -eq 2 ]
  assert_contains "$output" "no remote named 'upstream'"
}

@test "git_require_remote reads a remote name that looks like an option as a name" {
  cd repo
  run git_require_remote --help
  [ "$status" -eq 2 ]
  assert_contains "$output" "no remote named '--help'"
}

@test "git_require_remote names git's own status for any other failure" {
  stand_in git 'exit 128'
  PATH="$TEST_TMPDIR/bin:$PATH" run git_require_remote origin
  [ "$status" -eq 2 ]
  assert_contains "$output" "git remote get-url failed (exit 128)"
}

@test "git_tree_is_clean is 0 for a clean tree and 1 for an untracked or changed file" {
  cd repo
  git_tree_is_clean
  : >new-file
  run git_tree_is_clean
  [ "$status" -eq 1 ]
}

# git-status(1), "Porcelain Format Version 2": "If --branch is given, a series of header lines
# are printed", the first "# branch.oid <commit> | (initial)". A clean tree prints those headers
# and nothing else, so a git that exits 0 printing nothing is not read as a clean tree.

@test "git_tree_is_clean exits 2 when git status exits 0 and prints nothing" {
  cd repo
  stand_in git 'exit 0'
  PATH="$TEST_TMPDIR/bin:$PATH" run git_tree_is_clean
  [ "$status" -eq 2 ]
  assert_contains "$output" "git status printed no branch header"
}

@test "git_tree_is_clean exits 2 when git status fails" {
  stand_in git 'exit 128'
  PATH="$TEST_TMPDIR/bin:$PATH" run git_tree_is_clean
  [ "$status" -eq 2 ]
  assert_contains "$output" "git status failed (exit 128)"
}
