#!/usr/bin/env bats
# shellcheck disable=SC2034  # SCRIPT is read by the tests bats generates from this file.

load '../../_helpers.bash'

setup() {
  utilifex_test_setup
  UTILIFEX_LOG_LEVEL=INFO
  export UTILIFEX_LOG_LEVEL
  SCRIPT="$UTILIFEX_REPO_ROOT/scripts/database/dump-rotator.sh"
}

teardown() { utilifex_test_teardown; }

# _old_dumps DIR N: N dumps with fixed modification times in January 2001, day 1 the newest.
# Fixed dates keep the tests off the clock: every one of them is older than any --keep-time.
_old_dumps() {
  local dir="$1" n="$2" i
  mkdir -p "$dir"
  for ((i = 1; i <= n; i++)); do
    printf 'fake' >"$dir/db-old-$i.sql.gz"
    touch -t "$(printf '200101%02d1200' "$((32 - i))")" "$dir/db-old-$i.sql.gz"
  done
}

# _fresh_dumps DIR N: N dumps written now, so inside any --keep-time of a day or more.
_fresh_dumps() {
  local dir="$1" n="$2" i
  mkdir -p "$dir"
  for ((i = 1; i <= n; i++)); do
    printf 'fake' >"$dir/db-new-$i.sql.gz"
  done
}

# _count_files DIR: regular files under DIR. A file name holding a newline counts twice, so a
# test that makes one asserts on the names instead.
_count_files() {
  local n
  n="$(find "$1" -type f | wc -l)"
  printf '%s\n' "$((n))"
}

_report() { cat "$TEST_TMPDIR/r.json"; }

@test "dump-rotator: --help mentions key flags" {
  run "$SCRIPT" --help
  [ "$status" -eq 0 ]
  [[ "$output" == *"--keep-count"* ]]
  [[ "$output" == *"--keep-time"* ]]
  [[ "$output" == *"--apply"* ]]
  [[ "$output" == *"--max-delete"* ]]
}

@test "dump-rotator: missing --path errors" {
  run "$SCRIPT" --keep-count 5
  [ "$status" -eq 2 ]
}

@test "dump-rotator: an option given without its value is a usage error" {
  run "$SCRIPT" --keep-count 5 --path
  [ "$status" -eq 2 ]
  [[ "$output" == *"option --path requires a value"* ]]
}

@test "dump-rotator: must specify at least one rule" {
  run "$SCRIPT" --path "$TEST_TMPDIR"
  [ "$status" -eq 2 ]
}

@test "dump-rotator: empty dir reports zero" {
  run "$SCRIPT" --path "$TEST_TMPDIR" --keep-count 3 --json-report="$TEST_TMPDIR/r.json"
  [ "$status" -eq 0 ]
  [[ "$(_report)" == *'"files_total": 0'* ]]
}

@test "dump-rotator: keep-count flags older files" {
  _old_dumps "$TEST_TMPDIR/d" 7
  run "$SCRIPT" --path "$TEST_TMPDIR/d" --pattern '*.sql.gz' --keep-count 3 \
    --json-report="$TEST_TMPDIR/r.json"
  [ "$status" -eq 0 ]
  [[ "$(_report)" == *'"files_total": 7'* ]]
  [[ "$(_report)" == *'"files_kept": 3'* ]]
  [[ "$(_report)" == *'"files_deleted": 4'* ]]
  [[ "$(_report)" == *'"status": "dry-run"'* ]]
  [[ "$output" == *"WOULD-DELETE $TEST_TMPDIR/d/db-old-4.sql.gz"* ]]
  [[ "$output" != *"WOULD-DELETE $TEST_TMPDIR/d/db-old-3.sql.gz"* ]]
  [ "$(_count_files "$TEST_TMPDIR/d")" -eq 7 ]
}

@test "dump-rotator: keep-time flags old-only files" {
  _fresh_dumps "$TEST_TMPDIR/d" 4
  _old_dumps "$TEST_TMPDIR/d" 3
  run "$SCRIPT" --path "$TEST_TMPDIR/d" --pattern '*.sql.gz' --keep-time 4 \
    --json-report="$TEST_TMPDIR/r.json"
  [ "$status" -eq 0 ]
  [[ "$(_report)" == *'"files_kept": 4'* ]]
  [[ "$(_report)" == *'"files_deleted": 3'* ]]
}

@test "dump-rotator: --apply actually deletes" {
  _old_dumps "$TEST_TMPDIR/d" 5
  run "$SCRIPT" --path "$TEST_TMPDIR/d" --pattern '*.sql.gz' --keep-count 2 \
    --apply --json-report="$TEST_TMPDIR/r.json"
  [ "$status" -eq 0 ]
  [ -f "$TEST_TMPDIR/d/db-old-1.sql.gz" ]
  [ -f "$TEST_TMPDIR/d/db-old-2.sql.gz" ]
  [ "$(_count_files "$TEST_TMPDIR/d")" -eq 2 ]
  [[ "$(_report)" == *'"status": "success"'* ]]
}

@test "dump-rotator: with both rules, a file inside --keep-time is kept past --keep-count" {
  _fresh_dumps "$TEST_TMPDIR/d" 5
  run "$SCRIPT" --path "$TEST_TMPDIR/d" --pattern '*.sql.gz' --keep-count 2 --keep-time 30 \
    --json-report="$TEST_TMPDIR/r.json"
  [ "$status" -eq 0 ]
  [[ "$(_report)" == *'"files_kept": 5'* ]]
  [[ "$(_report)" == *'"files_deleted": 0'* ]]
}

@test "dump-rotator: with both rules, a file outside both is deleted" {
  _fresh_dumps "$TEST_TMPDIR/d" 4
  _old_dumps "$TEST_TMPDIR/d" 3
  run "$SCRIPT" --path "$TEST_TMPDIR/d" --pattern '*.sql.gz' --keep-count 2 --keep-time 4 \
    --json-report="$TEST_TMPDIR/r.json"
  [ "$status" -eq 0 ]
  [[ "$(_report)" == *'"files_kept": 4'* ]]
  [[ "$(_report)" == *'"files_deleted": 3'* ]]
}

@test "dump-rotator: a delete that fails ends the run with status 2, not bytes freed" {
  _old_dumps "$TEST_TMPDIR/d" 3
  stand_in rm "$(printf 'echo "rm: cannot remove" >&2\nexit 1\n')"
  PATH="$TEST_TMPDIR/bin:$PATH" run "$SCRIPT" --path "$TEST_TMPDIR/d" --keep-count 1 --apply \
    --json-report="$TEST_TMPDIR/r.json"
  [ "$status" -eq 2 ]
  [[ "$(_report)" == *'"status": "failure"'* ]]
  [[ "$(_report)" == *'"files_deleted": 0'* ]]
  [[ "$(_report)" == *'"bytes_deleted": 0'* ]]
}

@test "dump-rotator: a negative or non-numeric rule is a usage error" {
  _old_dumps "$TEST_TMPDIR/d" 3
  run "$SCRIPT" --path "$TEST_TMPDIR/d" --keep-count -1 --apply
  [ "$status" -eq 2 ]
  # The messages are require_integer's (lib/bash/args.sh): each names the option.
  [[ "$output" == *"option --keep-count:"*"is not a whole number"* ]]
  run "$SCRIPT" --path "$TEST_TMPDIR/d" --keep-count 2 --keep-time ten --apply
  [ "$status" -eq 2 ]
  [[ "$output" == *"option --keep-time:"*"is not a whole number"* ]]
  [ "$(_count_files "$TEST_TMPDIR/d")" -eq 3 ]
}

@test "dump-rotator: a file name with a newline never deletes a file outside --path" {
  # The old listing was one line per file: this name split into a second line that read as
  # "mtime 0, size 7, path precious.txt", relative to the working directory, and deleted it.
  printf 'keep me' >"$TEST_TMPDIR/precious.txt"
  _old_dumps "$TEST_TMPDIR/d" 2
  printf 'fake' >"$TEST_TMPDIR/d/evil"$'\n''0 7 precious.txt'
  touch -t 200001011200 "$TEST_TMPDIR/d/evil"$'\n''0 7 precious.txt'
  run "$SCRIPT" --path "$TEST_TMPDIR/d" --pattern '*' --keep-count 1 --apply \
    --json-report="$TEST_TMPDIR/r.json"
  [ "$status" -eq 0 ]
  [ -f "$TEST_TMPDIR/precious.txt" ]
  [ ! -e "$TEST_TMPDIR/d/evil"$'\n''0 7 precious.txt' ]
  [ -f "$TEST_TMPDIR/d/db-old-1.sql.gz" ]
  [[ "$(_report)" == *'"files_deleted": 2'* ]]
}

@test "dump-rotator: --keep-time alone never deletes the newest dump" {
  # Every dump is past --keep-time when the dumps have stopped: the newest one is the last good
  # copy, so the rotation keeps it.
  _old_dumps "$TEST_TMPDIR/d" 3
  run "$SCRIPT" --path "$TEST_TMPDIR/d" --keep-time 4 --apply --json-report="$TEST_TMPDIR/r.json"
  [ "$status" -eq 0 ]
  [ -f "$TEST_TMPDIR/d/db-old-1.sql.gz" ]
  [ ! -e "$TEST_TMPDIR/d/db-old-2.sql.gz" ]
  [[ "$(_report)" == *'"files_kept": 1'* ]]
  [[ "$output" == *"newest"* ]]
}

@test "dump-rotator: a run that would delete more than --max-delete deletes nothing" {
  _old_dumps "$TEST_TMPDIR/d" 6
  run "$SCRIPT" --path "$TEST_TMPDIR/d" --keep-count 1 --max-delete 3 --apply \
    --json-report="$TEST_TMPDIR/r.json"
  [ "$status" -eq 2 ]
  [[ "$output" == *"--max-delete"* ]]
  [ "$(_count_files "$TEST_TMPDIR/d")" -eq 6 ]
  [[ "$(_report)" == *'"status": "failure"'* ]]
}

@test "dump-rotator: the default delete limit holds without --max-delete" {
  _old_dumps "$TEST_TMPDIR/d" 28
  run "$SCRIPT" --path "$TEST_TMPDIR/d" --keep-count 2 --apply
  [ "$status" -eq 2 ]
  [ "$(_count_files "$TEST_TMPDIR/d")" -eq 28 ]
  run "$SCRIPT" --path "$TEST_TMPDIR/d" --keep-count 2 --max-delete 26 --apply
  [ "$status" -eq 0 ]
  [ "$(_count_files "$TEST_TMPDIR/d")" -eq 2 ]
}

@test "dump-rotator: a listing that fails is status 2, not an empty directory" {
  _old_dumps "$TEST_TMPDIR/d" 3
  stand_in find "$(printf 'echo "find: permission denied" >&2\nexit 1\n')"
  PATH="$TEST_TMPDIR/bin:$PATH" run "$SCRIPT" --path "$TEST_TMPDIR/d" --keep-count 1 --apply \
    --json-report="$TEST_TMPDIR/r.json"
  [ "$status" -eq 2 ]
  [[ "$(_report)" == *'"status": "failure"'* ]]
}

@test "dump-rotator: a pattern holding a slash is a usage error" {
  run "$SCRIPT" --path "$TEST_TMPDIR" --pattern '../*' --keep-count 1
  [ "$status" -eq 2 ]
  [[ "$output" == *"--pattern"* ]]
}

@test "dump-rotator (control): a symbolic link matching the pattern is left with its target" {
  # find -type f does not match a link; this passed before the rewrite as well. man find, -H:
  # "Do not follow symbolic links, except while processing the command line arguments. When
  # find examines or prints information about files, the information used shall be taken from
  # the properties of the symbolic link itself."
  printf 'outside' >"$TEST_TMPDIR/outside.sql.gz"
  _old_dumps "$TEST_TMPDIR/d" 2
  ln -s "$TEST_TMPDIR/outside.sql.gz" "$TEST_TMPDIR/d/link.sql.gz"
  run "$SCRIPT" --path "$TEST_TMPDIR/d" --keep-count 1 --apply
  [ "$status" -eq 0 ]
  [ -L "$TEST_TMPDIR/d/link.sql.gz" ]
  [ -f "$TEST_TMPDIR/outside.sql.gz" ]
}

@test "dump-rotator: a --keep-count past 2^63 - 1 is a usage error and deletes nothing" {
  _old_dumps "$TEST_TMPDIR/d" 5
  # 2^63 wraps to a negative number in bash arithmetic, which kept nothing.
  run "$SCRIPT" --path "$TEST_TMPDIR/d" --keep-count 9223372036854775808 --apply
  [ "$status" -eq 2 ]
  [[ "$output" == *"--keep-count"* ]]
  [ "$(_count_files "$TEST_TMPDIR/d")" -eq 5 ]
}

@test "dump-rotator: a --json-report that is a directory exits 2 naming it, writing nothing into it" {
  _old_dumps "$TEST_TMPDIR/d" 2
  mkdir "$TEST_TMPDIR/reports"
  run "$SCRIPT" --path "$TEST_TMPDIR/d" --keep-count 5 --json-report="$TEST_TMPDIR/reports"
  [ "$status" -eq 2 ]
  [[ "$output" == *"$TEST_TMPDIR/reports: it is a directory"* ]]
  run ls -A "$TEST_TMPDIR/reports"
  [ "$output" = "" ]
}

@test "dump-rotator: an old link inside --path to a file outside it never deletes the target" {
  printf 'outside' >"$TEST_TMPDIR/outside.sql.gz"
  touch -t 199901011200 "$TEST_TMPDIR/outside.sql.gz"
  _old_dumps "$TEST_TMPDIR/d" 3
  ln -s "$TEST_TMPDIR/outside.sql.gz" "$TEST_TMPDIR/d/aaa-link.sql.gz"
  run "$SCRIPT" --path "$TEST_TMPDIR/d" --keep-count 1 --apply --json-report="$TEST_TMPDIR/r.json"
  [ "$status" -eq 0 ]
  [ "$(cat "$TEST_TMPDIR/outside.sql.gz")" = outside ]
  [ -L "$TEST_TMPDIR/d/aaa-link.sql.gz" ]
  [[ "$output" != *"aaa-link"* ]]
  [[ "$(cat "$TEST_TMPDIR/r.json")" == *'"files_total": 3'* ]]
  [[ "$(cat "$TEST_TMPDIR/r.json")" == *'"files_deleted": 2'* ]]
}

@test "dump-rotator: --path given as a link to the dumps directory rotates the directory, not the link" {
  _old_dumps "$TEST_TMPDIR/real" 3
  ln -s "$TEST_TMPDIR/real" "$TEST_TMPDIR/dumps"
  run "$SCRIPT" --path "$TEST_TMPDIR/dumps" --keep-count 1 --apply
  [ "$status" -eq 0 ]
  [ -L "$TEST_TMPDIR/dumps" ]
  [ "$(_count_files "$TEST_TMPDIR/real")" -eq 1 ]
  [ -f "$TEST_TMPDIR/real/db-old-1.sql.gz" ]
}

@test "dump-rotator: a --keep-time too large to count in seconds is refused and deletes nothing" {
  # DAYS * 86400 seconds past 2^63 - 1 wrapped in bash arithmetic: 2^63 - 1 days, meant as
  # "keep everything", made the cutoff a date in the future and deleted every file but the newest.
  _old_dumps "$TEST_TMPDIR/d" 3
  for days in 9223372036854775807 106751991167301 9223372036854775808 18446744073709551616; do
    run "$SCRIPT" --path "$TEST_TMPDIR/d" --keep-time "$days" --apply
    [ "$status" -eq 2 ]
    [[ "$output" == *"--keep-time"* ]]
    [ "$(_count_files "$TEST_TMPDIR/d")" -eq 3 ]
  done
  # The largest accepted, (2^63 - 1) / 86400 rounded down, keeps every file.
  run "$SCRIPT" --path "$TEST_TMPDIR/d" --keep-time 106751991167300 --apply
  [ "$status" -eq 0 ]
  [ "$(_count_files "$TEST_TMPDIR/d")" -eq 3 ]
}

@test "dump-rotator: --keep-count and --max-delete at 2^63 - 1 work, past it are refused" {
  _old_dumps "$TEST_TMPDIR/d" 3
  run "$SCRIPT" --path "$TEST_TMPDIR/d" --keep-count 9223372036854775807 --apply
  [ "$status" -eq 0 ]
  [ "$(_count_files "$TEST_TMPDIR/d")" -eq 3 ]
  for value in 9223372036854775808 18446744073709551616; do
    run "$SCRIPT" --path "$TEST_TMPDIR/d" --keep-count 1 --max-delete "$value" --apply
    [ "$status" -eq 2 ]
    [[ "$output" == *"--max-delete"* ]]
    [ "$(_count_files "$TEST_TMPDIR/d")" -eq 3 ]
  done
  run "$SCRIPT" --path "$TEST_TMPDIR/d" --keep-count 1 --max-delete 9223372036854775807 --apply
  [ "$status" -eq 0 ]
  [ "$(_count_files "$TEST_TMPDIR/d")" -eq 1 ]
}

@test "dump-rotator: a --json-report it could not write is refused before anything is deleted" {
  # The report is written last; checked only then, the run deleted files and then exited 2.
  _old_dumps "$TEST_TMPDIR/d" 5
  local before
  before="$(tree_snapshot "$TEST_TMPDIR/d")"
  run "$SCRIPT" --path "$TEST_TMPDIR/d" --keep-count 2 --apply \
    --json-report="$TEST_TMPDIR/absent/r.json"
  [ "$status" -eq 2 ]
  [[ "$output" == *"$TEST_TMPDIR/absent"* ]]
  assert_equal "$(tree_snapshot "$TEST_TMPDIR/d")" "$before"
  mkfifo "$TEST_TMPDIR/fifo"
  run "$SCRIPT" --path "$TEST_TMPDIR/d" --keep-count 2 --apply --json-report="$TEST_TMPDIR/fifo"
  [ "$status" -eq 2 ]
  assert_equal "$(tree_snapshot "$TEST_TMPDIR/d")" "$before"
}

@test "dump-rotator: --dry-run and the default listing change nothing" {
  _old_dumps "$TEST_TMPDIR/d" 5
  local before
  before="$(tree_snapshot "$TEST_TMPDIR/d")"
  run "$SCRIPT" --path "$TEST_TMPDIR/d" --keep-count 2 --apply --dry-run
  [ "$status" -eq 0 ]
  assert_equal "$(tree_snapshot "$TEST_TMPDIR/d")" "$before"
  run "$SCRIPT" --path "$TEST_TMPDIR/d" --keep-count 2
  [ "$status" -eq 0 ]
  assert_equal "$(tree_snapshot "$TEST_TMPDIR/d")" "$before"
}

@test "dump-rotator: --path swapped for a link while the run lists never deletes outside it" {
  # The race: the script resolves --path, then sort(1) runs; the stand-in sort replaces the
  # directory by a link to another one holding the same names before handing over to sort.
  _old_dumps "$TEST_TMPDIR/d" 4
  _old_dumps "$TEST_TMPDIR/outside" 4
  local real_sort
  real_sort="$(command -v sort)"
  stand_in sort "if [[ ! -L $(printf '%q' "$TEST_TMPDIR/d") ]]; then
  mv $(printf '%q' "$TEST_TMPDIR/d") $(printf '%q' "$TEST_TMPDIR/d.real")
  ln -s outside $(printf '%q' "$TEST_TMPDIR/d")
fi
exec $(printf '%q' "$real_sort") \"\$@\""
  PATH="$TEST_TMPDIR/bin:$PATH" run "$SCRIPT" --path "$TEST_TMPDIR/d" --keep-count 2 --apply
  [ "$(argv_count sort)" -ge 1 ]
  assert_equal "$(_count_files "$TEST_TMPDIR/outside")" 4
  # The directory the run resolved is the one rotated: two kept there.
  assert_equal "$(_count_files "$TEST_TMPDIR/d.real")" 2
  [ "$status" -eq 0 ]
}

@test "dump-rotator: a relative --json-report is written where the run started, not in --path" {
  _old_dumps "$TEST_TMPDIR/d" 3
  run "$SCRIPT" --path d --keep-count 2 --json-report=r.json
  [ "$status" -eq 0 ]
  [ -f "$TEST_TMPDIR/r.json" ]
  [ ! -e "$TEST_TMPDIR/d/r.json" ]
}

# A command that exits 0 is not taken at its word. collect_files (lib/bash/files.sh) holds
# sort's output to what find listed, the age order is held to holding every file once, and the
# clock is read with now_epoch (lib/bash/portable.sh), which holds date's output to a number.

@test "dump-rotator: a sort that prints nothing ends the run with 2, deleting nothing" {
  _old_dumps "$TEST_TMPDIR/dumps" 4
  stand_in sort 'exit 0'
  PATH="$TEST_TMPDIR/bin:$PATH" run "$SCRIPT" --path "$TEST_TMPDIR/dumps" --keep-count 1 --apply \
    --json-report="$TEST_TMPDIR/r.json"
  [ "$status" -eq 2 ]
  [[ "$output" != *"kept=0, deleted=0"* ]]
  [ "$(_count_files "$TEST_TMPDIR/dumps")" -eq 4 ]
  # A sort that lists the files but prints nothing when asked to order them by age.
  stand_in sort "if [[ \$* == *-z* ]]; then exec $(printf %q "$(command -v sort)") \"\$@\"; fi"
  PATH="$TEST_TMPDIR/bin:$PATH" run "$SCRIPT" --path "$TEST_TMPDIR/dumps" --keep-count 1 --apply
  [ "$status" -eq 2 ]
  [[ "$output" == *"sort gave back 0 of 4 files"* ]]
  [ "$(_count_files "$TEST_TMPDIR/dumps")" -eq 4 ]
}

@test "dump-rotator: a clock that prints nothing for --keep-time ends the run with 2, deleting nothing" {
  _old_dumps "$TEST_TMPDIR/dumps" 4
  # date answers the report's start, then prints nothing when --keep-time asks for the time.
  stand_in date "if [[ \$* == +%s && -e $(printf %q "$TEST_TMPDIR/started") ]]; then exit 0; fi
[[ \$* != +%s ]] || : >$(printf %q "$TEST_TMPDIR/started")
exec $(printf %q "$(command -v date)") \"\$@\""
  PATH="$TEST_TMPDIR/bin:$PATH" run "$SCRIPT" --path "$TEST_TMPDIR/dumps" --keep-time 1 --apply
  [ "$status" -eq 2 ]
  [[ "$output" == *"could not read the clock"* ]]
  [ "$(_count_files "$TEST_TMPDIR/dumps")" -eq 4 ]
}
