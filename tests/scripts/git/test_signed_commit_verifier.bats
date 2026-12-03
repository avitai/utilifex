#!/usr/bin/env bats
# shellcheck disable=SC2034
# Smoke tests for scripts/git/signed-commit-verifier.sh.

load '../../_helpers.bash'

# log_standin LINE...: a `git` first on PATH whose `log` prints each LINE (the script's
# format: SHA, the %G? letter, author and subject, tab-separated) and exits 0; every
# other command runs the real git. git-log(1) lists the letters: "G" good, "B" bad,
# "U" unknown validity, "X" expired signature, "Y" expired key, "R" revoked key,
# "E" "if the signature cannot be checked (e.g. missing key)", "N" no signature.
log_standin() {
  local real_git line
  real_git="$(command -v git)"
  stand_in git "$(
    printf 'if [[ $1 == log ]]; then\n'
    for line in "$@"; do
      printf '  printf "%%s\\n" %q\n' "$line"
    done
    printf '  exit 0\nfi\nexec %q "$@"\n' "$real_git"
  )"
  PATH="$TEST_TMPDIR/bin:$PATH"
}

make_repo_with_unsigned() {
  local repo="$TEST_TMPDIR/repo"
  mkdir -p "$repo"
  (
    cd "$repo" || exit 2
    git init -q -b main
    git config user.email t@example.com
    git config user.name Tester
    git config commit.gpgsign false
    echo a > a.txt && git add a.txt && git commit -q -m "init"
    git checkout -q -b feature
    echo b > b.txt && git add b.txt && git commit -q -m "feat one"
    echo c > c.txt && git add c.txt && git commit -q -m "feat two"
  )
  printf '%s' "$repo"
}

setup() {
  utilifex_test_setup
  UTILIFEX_LOG_LEVEL=INFO
  export UTILIFEX_LOG_LEVEL
  SCRIPT="$UTILIFEX_REPO_ROOT/scripts/git/signed-commit-verifier.sh"
}

teardown() { utilifex_test_teardown; }

@test "verifier: --help mentions policy flags" {
  run "$SCRIPT" --help
  [ "$status" -eq 0 ]
  [[ "$output" == *"--allow-untrusted"* ]]
  [[ "$output" == *"--tolerate-unsigned"* ]]
}

@test "verifier: outside a git repo, exits 2" {
  cd "$TEST_TMPDIR"
  run "$SCRIPT"
  [ "$status" -eq 2 ]
}

@test "verifier: default policy fails on unsigned commits" {
  repo="$(make_repo_with_unsigned)"
  cd "$repo"
  run "$SCRIPT"
  [ "$status" -eq 1 ]
  [[ "$output" == *"unsigned"* ]]
}

@test "verifier: --tolerate-unsigned passes on unsigned commits" {
  repo="$(make_repo_with_unsigned)"
  cd "$repo"
  run "$SCRIPT" --tolerate-unsigned
  [ "$status" -eq 0 ]
}

@test "verifier: --json-report emits per-bucket counts" {
  repo="$(make_repo_with_unsigned)"
  cd "$repo"
  REPORT="$TEST_TMPDIR/r.json"
  run "$SCRIPT" --tolerate-unsigned --json-report="$REPORT"
  [ "$status" -eq 0 ]
  report="$(cat "$REPORT")"
  [[ "$report" == *'"schema_version": 1'* ]]
  [[ "$report" == *'"name": "signed-commit-verifier"'* ]]
  [[ "$report" == *'"total": 2'* ]]
  [[ "$report" == *'"unsigned": 2'* ]]
  [[ "$report" == *'"violations": 0'* ]]
}

@test "verifier: --range A..B selects only that range" {
  repo="$(make_repo_with_unsigned)"
  cd "$repo"
  # Range with one commit should yield total=1.
  run "$SCRIPT" --range "HEAD~1..HEAD" --tolerate-unsigned
  [ "$status" -eq 0 ]
  [[ "$output" == *"summary: 1 checked"* ]]
}

@test "verifier: an unknown --range exits 2, not success" {
  repo="$(make_repo_with_unsigned)"
  cd "$repo"
  run "$SCRIPT" --range "no-such-ref..HEAD" --json-report="$TEST_TMPDIR/r.json"
  [ "$status" -eq 2 ]
  [[ "$output" == *"no-such-ref..HEAD"* ]]
}

@test "verifier: --range is passed after --end-of-options, never read as a git option" {
  repo="$(make_repo_with_unsigned)"
  cd "$repo"
  run "$SCRIPT" --range="--output=$TEST_TMPDIR/written" --tolerate-unsigned
  [ "$status" -eq 2 ]
  [ ! -e "$TEST_TMPDIR/written" ]
}

@test "verifier: an option given without its value exits 2" {
  repo="$(make_repo_with_unsigned)"
  cd "$repo"
  run "$SCRIPT" --range
  [ "$status" -eq 2 ]
  [[ "$output" == *"--range requires a value"* ]]
}

@test "verifier: an empty --range exits 2 instead of falling back to the base" {
  repo="$(make_repo_with_unsigned)"
  cd "$repo"
  run "$SCRIPT" --range= --tolerate-unsigned
  [ "$status" -eq 2 ]
}

@test "verifier: --dry-run changes nothing and keeps the verdict" {
  repo="$(make_repo_with_unsigned)"
  cd "$repo"
  run "$SCRIPT" --dry-run
  [ "$status" -eq 1 ]
}

@test "verifier: a failing git log exits 2 and writes a failure report" {
  repo="$(make_repo_with_unsigned)"
  cd "$repo"
  run "$SCRIPT" --range "no-such-ref..HEAD" --json-report="$TEST_TMPDIR/r.json"
  [ "$status" -eq 2 ]
  [[ "$(cat "$TEST_TMPDIR/r.json")" == *'"status": "failure"'* ]]
}

@test "verifier: a signature that cannot be checked (E) exits 2, not a pass" {
  repo="$(make_repo_with_unsigned)"
  cd "$repo"
  log_standin $'aaaa\tG\tA\tgood one' $'bbbb\tE\tB\tkey missing'
  run "$SCRIPT" --allow-untrusted --tolerate-unsigned --json-report="$TEST_TMPDIR/r.json"
  [ "$status" -eq 2 ]
  [[ "$output" == *"bbbb"*"cannot be checked"* ]]
  [[ "$(cat "$TEST_TMPDIR/r.json")" == *'"unchecked": 1'* ]]
}

@test "verifier: expired and revoked signatures (X, Y, R) and B are policy violations" {
  repo="$(make_repo_with_unsigned)"
  cd "$repo"
  log_standin $'a1\tX\tA\tx' $'a2\tY\tA\ty' $'a3\tR\tA\tr' $'a4\tB\tA\tb' $'a5\tG\tA\tg'
  run "$SCRIPT" --allow-untrusted --json-report="$TEST_TMPDIR/r.json"
  [ "$status" -eq 1 ]
  report="$(cat "$TEST_TMPDIR/r.json")"
  [[ "$report" == *'"bad": 4'* ]]
  [[ "$report" == *'"good": 1'* ]]
}

@test "verifier: --allow-untrusted accepts U and the default policy refuses it" {
  repo="$(make_repo_with_unsigned)"
  cd "$repo"
  log_standin $'a1\tU\tA\tu' $'a2\tG\tA\tg'
  run "$SCRIPT" --allow-untrusted
  [ "$status" -eq 0 ]
  run "$SCRIPT"
  [ "$status" -eq 1 ]
}

@test "verifier: a status letter git-log(1) does not list exits 2" {
  repo="$(make_repo_with_unsigned)"
  cd "$repo"
  log_standin $'a1\tQ\tA\tq'
  run "$SCRIPT" --tolerate-unsigned --allow-untrusted
  [ "$status" -eq 2 ]
}
