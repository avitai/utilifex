#!/usr/bin/env bats
# shellcheck disable=SC2034
# (bats variables read by sourced helpers; shellcheck cannot trace.)
# Unit tests for lib/bash/args.sh.

load '../_helpers.bash'

setup() {
  utilifex_test_setup
  source_lib args.sh
}

teardown() { utilifex_test_teardown; }

@test "args_parse_common consumes --dry-run" {
  args_parse_common --dry-run rest1 rest2
  [ "$DRY_RUN" -eq 1 ]
  [ "${ARGS_REMAINING[0]}" = "rest1" ]
  [ "${ARGS_REMAINING[1]}" = "rest2" ]
}

@test "args_parse_common consumes -n short flag" {
  args_parse_common -n
  [ "$DRY_RUN" -eq 1 ]
}

@test "args_parse_common consumes --json-report=PATH" {
  args_parse_common --json-report=/tmp/r.json
  [ "$JSON_REPORT_PATH" = "/tmp/r.json" ]
}

@test "args_parse_common consumes --json-report PATH (separate)" {
  args_parse_common --json-report /tmp/r.json
  [ "$JSON_REPORT_PATH" = "/tmp/r.json" ]
}

@test "args_parse_common consumes --log-level=DEBUG" {
  args_parse_common --log-level=DEBUG
  [ "$UTILIFEX_LOG_LEVEL" = "DEBUG" ]
}

@test "args_parse_common preserves unknown args in ARGS_REMAINING" {
  args_parse_common --unknown-flag value positional
  [ "${ARGS_REMAINING[0]}" = "--unknown-flag" ]
  [ "${ARGS_REMAINING[1]}" = "value" ]
  [ "${ARGS_REMAINING[2]}" = "positional" ]
}

@test "-- ends the universal flags and is kept for the script's own parser" {
  args_parse_common -n -- --json-report literal-path
  [ "$DRY_RUN" -eq 1 ]
  assert_equal "${ARGS_REMAINING[*]}" "-- --json-report literal-path"
  [ -z "$JSON_REPORT_PATH" ]
}

# Where a universal flag is recognised is getopt(3)'s rule (man 3 getopt): "By default,
# getopt() permutes the contents of argv as it scans, so that eventually all the nonoptions are
# at the end", so an option is read before, between or after the operands; and "If the first
# character of optstring is '+' or the environment variable POSIXLY_CORRECT is set, then option
# processing stops as soon as a nonoption argument is encountered", the form env, sudo, time and
# strace use, which args_stop_at_first_operand declares. Either way "--" ends the options and an
# option's value is never read as an option.

@test "a universal flag is recognised before, between and after the operands" {
  local argv
  for argv in "-n a b" "a -n b" "a b -n" "a b --dry-run"; do
    DRY_RUN=0
    # shellcheck disable=SC2086 # each argv is several words on purpose
    args_parse_common $argv
    [ "$DRY_RUN" -eq 1 ] || {
      printf 'not a dry run: %s\n' "$argv" >&2
      return 1
    }
    assert_equal "${ARGS_REMAINING[*]}" "a b"
  done
}

@test "a universal flag after a subcommand is recognised, and the operands keep their order" {
  args_value_options --from
  args_parse_common create topic --from main --dry-run --json-report=r.json --log-level=debug
  [ "$DRY_RUN" -eq 1 ]
  assert_equal "$JSON_REPORT_PATH" "r.json"
  assert_equal "$UTILIFEX_LOG_LEVEL" "debug"
  assert_equal "${ARGS_REMAINING[*]}" "create topic --from main"
}

@test "-h after an operand prints the help" {
  usage() { printf 'usage text\n'; }
  run args_parse_common clean -h
  [ "$status" -eq 0 ]
  assert_equal "$output" "usage text"
}

@test "a lone - is an operand, and a flag after it is still read" {
  args_parse_common - -n
  [ "$DRY_RUN" -eq 1 ]
  assert_equal "${ARGS_REMAINING[*]}" "-"
}

@test "the value of a value-taking option after an operand is never read as a universal flag" {
  args_value_options --source
  args_parse_common target --source -n
  [ "$DRY_RUN" -eq 0 ]
  assert_equal "${ARGS_REMAINING[*]}" "target --source -n"
}

@test "args_stop_at_first_operand: the first operand and every word after it are the script's" {
  args_value_options --top
  args_stop_at_first_operand
  args_parse_common --top 3 sort -n file --dry-run
  [ "$DRY_RUN" -eq 0 ]
  assert_equal "${ARGS_REMAINING[*]}" "--top 3 sort -n file --dry-run"
  run args_parse_common grep -h pattern file
  [ "$status" -eq 0 ]
  assert_equal "$output" ""
}

@test "args_stop_at_first_operand: a universal flag before the first operand is recognised" {
  args_value_options --top
  args_stop_at_first_operand
  args_parse_common --top 3 -n sort -n file
  [ "$DRY_RUN" -eq 1 ]
  assert_equal "${ARGS_REMAINING[*]}" "--top 3 sort -n file"
}

@test "a universal flag after -- is an operand" {
  args_parse_common -- -n --dry-run --json-report=x
  [ "$DRY_RUN" -eq 0 ]
  [ -z "$JSON_REPORT_PATH" ]
  assert_equal "${ARGS_REMAINING[*]}" "-- -n --dry-run --json-report=x"
}

@test "the value of a value-taking option is never read as a universal flag" {
  args_value_options --source --pattern
  args_parse_common --source -h --pattern --dry-run -n
  [ "$DRY_RUN" -eq 1 ]
  assert_equal "${ARGS_REMAINING[*]}" "--source -h --pattern --dry-run"
  args_parse_common --source=-n
  assert_equal "${ARGS_REMAINING[*]}" "--source=-n"
}

@test "-h after an option that takes no value is help" {
  args_value_options --source
  usage() { printf 'usage text\n'; }
  run args_parse_common --apply -h
  [ "$status" -eq 0 ]
  assert_equal "$output" "usage text"
}

@test "a value-taking option given last is left for the script's require_value" {
  args_value_options --source
  args_parse_common --source
  assert_equal "${ARGS_REMAINING[*]}" "--source"
}

@test "an unknown --log-level is refused with status 2, in either form" {
  local form
  for form in --log-level=BOGUS "--log-level bogus" --log-level=; do
    # shellcheck disable=SC2086 # the second form is two words on purpose
    run bash -c '. "$1/args.sh"; shift; args_parse_common "$@"; echo reached' _ \
      "$UTILIFEX_LIB_BASH" $form
    [ "$status" -eq 2 ]
    assert_contains "$output" "--log-level"
    [[ $output != *reached* ]]
  done
}

@test "an unknown UTILIFEX_LOG_LEVEL in the environment is refused with status 2" {
  run env UTILIFEX_LOG_LEVEL=LOUD bash -c '. "$1/args.sh"; args_parse_common; echo reached' _ \
    "$UTILIFEX_LIB_BASH"
  [ "$status" -eq 2 ]
  assert_contains "$output" "UTILIFEX_LOG_LEVEL"
}

@test "--log-level accepts every level, in any case" {
  local level
  for level in DEBUG info Warn WARNING error ERR; do
    args_parse_common --log-level="$level"
    assert_equal "$UTILIFEX_LOG_LEVEL" "$level"
  done
}

# parse_demo ARG...: a script's parser, as every script writes it, run under set -u.
parse_demo() {
  bash -c '
    set -Eeuo pipefail
    . "$1/args.sh"
    shift
    FOO=""
    while [[ $# -gt 0 ]]; do
      case "$1" in
        --foo)
          require_value "$@"
          FOO="$2"
          shift 2
          ;;
        --foo=*)
          FOO="${1#*=}"
          shift
          ;;
        *) exit 99 ;;
      esac
    done
    printf "FOO=[%s]\n" "$FOO"
  ' _ "$UTILIFEX_LIB_BASH" "$@"
}

@test "require_value stops a parser with status 2 when the option is last" {
  run parse_demo --foo
  [ "$status" -eq 2 ]
  assert_contains "$output" "option --foo requires a value"
  [[ "$output" != *"unbound variable"* ]]
}

@test "require_value lets a value through, an empty one included" {
  run parse_demo --foo bar
  [ "$status" -eq 0 ]
  assert_equal "$output" "FOO=[bar]"
  run parse_demo --foo ""
  [ "$status" -eq 0 ]
  assert_equal "$output" "FOO=[]"
}

@test "the --foo=VALUE form needs no require_value" {
  run parse_demo --foo=bar
  [ "$status" -eq 0 ]
  assert_equal "$output" "FOO=[bar]"
}

@test "require_value writes its message to standard error" {
  run bash -c '. "$1/args.sh"; require_value --foo 2>/dev/null' _ "$UTILIFEX_LIB_BASH"
  [ "$status" -eq 2 ]
  assert_equal "$output" ""
}

@test "require_choice accepts one of the choices silently" {
  run require_choice --fail-on warning error warning info
  [ "$status" -eq 0 ]
  assert_equal "$output" ""
}

@test "require_choice exits 2 naming the option, the value and the choices" {
  run bash -c '. "$1/args.sh"; require_choice --fail-on bogus error warning info' _ "$UTILIFEX_LIB_BASH"
  [ "$status" -eq 2 ]
  assert_contains "$output" "--fail-on"
  assert_contains "$output" "bogus"
  assert_contains "$output" "error, warning, info"
}

@test "require_choice refuses an empty value and matches whole words only" {
  run bash -c '. "$1/args.sh"; require_choice --fail-on "" error warning' _ "$UTILIFEX_LIB_BASH"
  [ "$status" -eq 2 ]
  run bash -c '. "$1/args.sh"; require_choice --fail-on err error warning' _ "$UTILIFEX_LIB_BASH"
  [ "$status" -eq 2 ]
}

@test "severity_rank orders the levels of the --fail-on options" {
  [ "$(severity_rank critical)" -gt "$(severity_rank high)" ]
  [ "$(severity_rank high)" -gt "$(severity_rank medium)" ]
  [ "$(severity_rank medium)" -gt "$(severity_rank low)" ]
  [ "$(severity_rank low)" -gt "$(severity_rank unknown)" ]
  [ "$(severity_rank error)" -gt "$(severity_rank warning)" ]
  [ "$(severity_rank warning)" -gt "$(severity_rank info)" ]
  [ "$(severity_rank info)" -gt "$(severity_rank style)" ]
}

@test "severity_rank keeps the values of the scripts' private copies" {
  local level expected
  for pair in critical:50 high:40 medium:30 low:20 unknown:10 negligible:10 \
    error:40 warning:30 info:20 style:10; do
    level="${pair%%:*}"
    expected="${pair##*:}"
    assert_equal "$(severity_rank "$level")" "$expected"
  done
}

@test "severity_rank ignores case" {
  assert_equal "$(severity_rank ERROR)" "40"
  assert_equal "$(severity_rank Critical)" "50"
}

@test "severity_rank fails, printing nothing, for a level it does not know" {
  run severity_rank bogus
  [ "$status" -ne 0 ]
  assert_equal "$output" ""
  run severity_rank ""
  [ "$status" -ne 0 ]
}

# A value that reaches bash arithmetic unchecked is evaluated: `x[$(cmd)]` runs
# cmd. require_integer is what stands between an option's value and `(( ))`.
@test "require_integer accepts a whole number silently" {
  run require_integer --keep-count 7
  [ "$status" -eq 0 ]
  assert_equal "$output" ""
  run require_integer --keep-count 0
  [ "$status" -eq 0 ]
}

@test "require_integer exits 2 naming the option and the value" {
  run bash -c '. "$1/args.sh"; require_integer --keep-count seven' _ "$UTILIFEX_LIB_BASH"
  [ "$status" -eq 2 ]
  assert_contains "$output" "--keep-count"
  assert_contains "$output" "seven"
}

@test "require_integer refuses a sign, a decimal, an empty value and surrounding space" {
  local bad
  for bad in "-1" "+1" "1.5" "" " 1" "1 " "0x10" "1e3"; do
    run bash -c '. "$1/args.sh"; require_integer --n "$2"' _ "$UTILIFEX_LIB_BASH" "$bad"
    [ "$status" -eq 2 ]
  done
}

@test "require_integer never evaluates the value" {
  local marker="$BATS_TEST_TMPDIR/ran"
  run bash -c '. "$1/args.sh"; require_integer --n "$2"' _ "$UTILIFEX_LIB_BASH" "x[\$(touch $marker)]"
  [ "$status" -eq 2 ]
  [ ! -e "$marker" ]
}

@test "require_integer enforces a minimum and a maximum" {
  run require_integer --port 443 1 65535
  [ "$status" -eq 0 ]
  run bash -c '. "$1/args.sh"; require_integer --port 0 1 65535' _ "$UTILIFEX_LIB_BASH"
  [ "$status" -eq 2 ]
  assert_contains "$output" "1"
  run bash -c '. "$1/args.sh"; require_integer --port 70000 1 65535' _ "$UTILIFEX_LIB_BASH"
  [ "$status" -eq 2 ]
  assert_contains "$output" "65535"
  run bash -c '. "$1/args.sh"; require_integer --top 0 1' _ "$UTILIFEX_LIB_BASH"
  [ "$status" -eq 2 ]
}

@test "require_integer reads a leading zero as decimal, not octal" {
  run require_integer --n 010 10 10
  [ "$status" -eq 0 ]
  run require_integer --n 08 8 8
  [ "$status" -eq 0 ]
}

@test "is_integer tells a whole number from anything else without evaluating it" {
  is_integer 0
  is_integer 12345
  # `! cmd` does not fail a bats test, so each refusal is read from $status.
  local bad marker="$BATS_TEST_TMPDIR/ran2"
  for bad in "" "-1" "1.5" "x[\$(touch $marker)]"; do
    run is_integer "$bad"
    [ "$status" -eq 1 ]
  done
  [ ! -e "$marker" ]
}

@test "is_number accepts digits with an optional fraction, and nothing else" {
  local v
  for v in 0 5 10 0.5 5. .5 12.250; do
    is_number "$v" || { printf 'refused: %s\n' "$v" >&2; return 1; }
  done
  for v in "" . -1 +1 1e3 "1 " " 1" 1.2.3 1,5 0x10 abc "1
2"; do
    if is_number "$v"; then
      printf 'accepted: %s\n' "$v" >&2
      return 1
    fi
  done
}

@test "require_number accepts a number silently and exits 2 naming the option otherwise" {
  run require_number --interval 0.5
  [ "$status" -eq 0 ]
  assert_equal "$output" ""
  run bash -c '. "$1/args.sh"; require_number --interval "1s"' _ "$UTILIFEX_LIB_BASH"
  [ "$status" -eq 2 ]
  assert_contains "$output" "--interval"
  assert_contains "$output" '"1s"'
}

@test "require_number never evaluates the value" {
  local marker="$BATS_TEST_TMPDIR/ran"
  run bash -c '. "$1/args.sh"; require_number --d "$2"' _ "$UTILIFEX_LIB_BASH" "x[\$(touch $marker)]"
  [ "$status" -eq 2 ]
  [ ! -e "$marker" ]
}

# Bash arithmetic is signed 64-bit and wraps silently: 10#9223372036854775808 is
# -9223372036854775808. A value past 2^63 - 1 is refused as text, before any arithmetic.
INT64_MAX=9223372036854775807
TOO_BIG=(9223372036854775808 18446744073709551616 18446744073709551620
  1234567890123456789012345678901234567890)

@test "is_integer accepts 2^63 - 1, leading zeros included, and refuses anything larger" {
  is_integer "$INT64_MAX"
  is_integer "000$INT64_MAX"
  local big
  for big in "${TOO_BIG[@]}"; do
    run is_integer "$big"
    [ "$status" -eq 1 ]
  done
}

@test "require_integer accepts 2^63 - 1 and exits 2 for a value that does not fit in 64 bits" {
  run require_integer --keep-count "$INT64_MAX"
  [ "$status" -eq 0 ]
  local big
  for big in "${TOO_BIG[@]}"; do
    run bash -c '. "$1/args.sh"; require_integer --keep-count "$2"; echo reached' _ \
      "$UTILIFEX_LIB_BASH" "$big"
    [ "$status" -eq 2 ]
    assert_contains "$output" "--keep-count"
    [[ "$output" != *reached* ]]
  done
}

@test "require_integer compares against the largest bounds without wrapping" {
  run require_integer --n "$INT64_MAX" 0 "$INT64_MAX"
  [ "$status" -eq 0 ]
  # 2^63 wraps to a negative number; compared as text it is above any 64-bit maximum.
  run bash -c '. "$1/args.sh"; require_integer --n 5 0 9223372036854775808' _ "$UTILIFEX_LIB_BASH"
  [ "$status" -eq 2 ]
  run bash -c '. "$1/args.sh"; require_integer --n 5 18446744073709551620' _ "$UTILIFEX_LIB_BASH"
  [ "$status" -eq 2 ]
}

@test "is_number and require_number refuse a whole part that does not fit in 64 bits" {
  is_number "$INT64_MAX.5"
  local big
  for big in "${TOO_BIG[@]}"; do
    run is_number "$big"
    [ "$status" -eq 1 ]
    run is_number "$big.5"
    [ "$status" -eq 1 ]
    run bash -c '. "$1/args.sh"; require_number --interval "$2"' _ "$UTILIFEX_LIB_BASH" "$big"
    [ "$status" -eq 2 ]
  done
}

# A held script (docs/style.md, "Required header": `Status: held` and a `Held-Reason:`) says so
# on the first line of its --help, and once, at WARN, on every run; then it runs. The library
# reads the header of $0, the script being run.

# held_demo STATUS_LINES: a script with that header which parses its arguments and says "ran".
held_demo() {
  printf '%s\n' '#!/usr/bin/env bash' '# Purpose: a demo' "$@" 'set -Eeuo pipefail' \
    '. "$UTILIFEX_LIB_BASH/args.sh"' 'usage() { printf "usage: demo\n"; }' \
    'args_parse_common "$@"' 'printf "ran\n"' >"$TEST_TMPDIR/demo.sh"
}

@test "a held script's --help says so on its first line, with the reason" {
  held_demo '# Status: held' '# Held-Reason: new: not yet reviewed'
  run env UTILIFEX_LIB_BASH="$UTILIFEX_LIB_BASH" bash "$TEST_TMPDIR/demo.sh" --help
  [ "$status" -eq 0 ]
  assert_equal "${lines[0]}" "HELD, not yet released: new: not yet reviewed"
  assert_equal "${lines[1]}" "usage: demo"
}

@test "a held script prints one WARN line saying it is held and why, then runs" {
  held_demo '# Status: held' '# Held-Reason: new: not yet reviewed'
  run env UTILIFEX_LIB_BASH="$UTILIFEX_LIB_BASH" UTILIFEX_LOG_LEVEL=INFO \
    bash "$TEST_TMPDIR/demo.sh" --dry-run
  [ "$status" -eq 0 ]
  [ "${#lines[@]}" -eq 2 ]
  [[ ${lines[0]} == *"[WARN] held, not yet released: new: not yet reviewed" ]]
  assert_equal "${lines[1]}" "ran"
}

@test "a released script says nothing of its status" {
  held_demo '# Status: released'
  run env UTILIFEX_LIB_BASH="$UTILIFEX_LIB_BASH" UTILIFEX_LOG_LEVEL=INFO bash "$TEST_TMPDIR/demo.sh"
  [ "$status" -eq 0 ]
  assert_equal "$output" "ran"
  run env UTILIFEX_LIB_BASH="$UTILIFEX_LIB_BASH" bash "$TEST_TMPDIR/demo.sh" -h
  assert_equal "$output" "usage: demo"
}

# A Status that is neither `released` nor `held`, or none, is an error naming the file: never
# read as released (which said nothing) or as held. The reader is header_status (headers.sh),
# the one bin/install.sh uses, by the rule of status_problems in src/utilifex/headers.py.

@test "a script whose Status is misspelt or missing exits 2 naming its file, and does not run" {
  local status_line
  for status_line in '# Status: relesed' '# Status:' '# Stat: held'; do
    held_demo "$status_line"
    run env UTILIFEX_LIB_BASH="$UTILIFEX_LIB_BASH" bash "$TEST_TMPDIR/demo.sh"
    [ "$status" -eq 2 ]
    assert_contains "$output" "$TEST_TMPDIR/demo.sh"
    assert_contains "$output" "Status"
    [[ $output != *ran* ]]
    run env UTILIFEX_LIB_BASH="$UTILIFEX_LIB_BASH" bash "$TEST_TMPDIR/demo.sh" --help
    [ "$status" -eq 2 ]
    [[ $output != *"usage: demo"* && $output != *HELD* ]]
  done
}

@test "a file with no header field at all, such as a test runner, is no script and is not refused" {
  printf '%s\n' '#!/usr/bin/env bash' '. "$UTILIFEX_LIB_BASH/args.sh"' 'args_parse_common "$@"' \
    'printf "ran\n"' >"$TEST_TMPDIR/plain.sh"
  run env UTILIFEX_LIB_BASH="$UTILIFEX_LIB_BASH" bash "$TEST_TMPDIR/plain.sh"
  [ "$status" -eq 0 ]
  assert_equal "$output" "ran"
}
