#!/usr/bin/env bats
# shellcheck disable=SC2034
# (bats variables read by sourced helpers; shellcheck cannot trace.)
# Unit tests for lib/bash/log.sh.

load '../_helpers.bash'

setup() {
  utilifex_test_setup
  source_lib portable.sh
  source_lib log.sh
}

teardown() { utilifex_test_teardown; }

# The XDG Base Directory Specification: "$XDG_STATE_HOME defines the base directory relative to
# which user-specific state files should be stored. If $XDG_STATE_HOME is either not set or
# empty, a default equal to $HOME/.local/state should be used", state including "logs"; and
# "All paths set in these environment variables must be absolute. If an implementation
# encounters a relative path in any of these variables it should consider the path invalid and
# ignore it."

# The time in a log line and in the log file's name is read from date(1) and held to its shape:
# a date that exits 0 printing garbage leaves a line without a time and the run logging to the
# console, saying why, never a file named "demo_.log" or a line stamped "noon".

@test "a log line whose time date(1) does not give is written without one, not with garbage" {
  stand_in date 'printf "noon\n"'
  run env UTILIFEX_LOG_LEVEL=INFO PATH="$TEST_TMPDIR/bin:$PATH" bash -c '. "$1/portable.sh"; . "$1/log.sh"; note hello' _ \
    "$UTILIFEX_LIB_BASH"
  [ "$status" -eq 0 ]
  assert_contains "$output" "[INFO] hello"
  [[ $output != *"noon [INFO]"* ]]
}

@test "log_init logs to the console only, saying why, when date gives no time for the file name" {
  stand_in date 'exit 0'
  UTILIFEX_LOG_LEVEL=WARN PATH="$TEST_TMPDIR/bin:$PATH" log_init demo 2>"$TEST_TMPDIR/err"
  assert_equal "$LOG_FILE" ""
  assert_contains "$(<"$TEST_TMPDIR/err")" "could not read the time to name the log file"
  [ ! -e "$TEST_TMPDIR/state/utilifex/logs/demo_.log" ]
}

@test "log_init creates a timestamped file under \$XDG_STATE_HOME/utilifex/logs" {
  log_init "demo"
  [ -f "$LOG_FILE" ]
  [[ "$LOG_FILE" == "$TEST_TMPDIR/state/utilifex/logs/demo_"*.log ]]
}

@test "log_init falls back to \$HOME/.local/state when XDG_STATE_HOME is unset, empty or relative" {
  local value
  for value in unset "" relative/state; do
    if [[ $value == unset ]]; then unset XDG_STATE_HOME; else XDG_STATE_HOME="$value"; fi
    HOME="$TEST_TMPDIR/home"
    unset LOG_DIR
    log_init "demo"
    [[ "$LOG_FILE" == "$TEST_TMPDIR/home/.local/state/utilifex/logs/demo_"*.log ]]
    [ -f "$LOG_FILE" ]
  done
}

@test "log_init honors LOG_DIR" {
  LOG_DIR="$TEST_TMPDIR/chosen"
  log_init "demo"
  [[ "$LOG_FILE" == "$TEST_TMPDIR/chosen/demo_"*.log ]]
  [ -f "$LOG_FILE" ]
}

@test "a log directory that cannot be written leaves the run going, logging to the console" {
  # A file where the directory would go: refused to root as to anyone.
  : >"$TEST_TMPDIR/locked"
  run bash -c '
    set -Eeuo pipefail
    . "$1/portable.sh"; . "$1/log.sh"
    UTILIFEX_LOG_LEVEL=INFO LOG_DIR="$2/locked/logs"
    log_init demo
    printf "log file: [%s]\n" "$LOG_FILE"
    note "still logging"
    warn "and warning"' _ "$UTILIFEX_LIB_BASH" "$TEST_TMPDIR"
  [ "$status" -eq 0 ]
  assert_contains "$output" "log file: []"
  assert_contains "$output" "still logging"
  assert_contains "$output" "[WARN] cannot write a log file under $TEST_TMPDIR/locked/logs"
  [ "$(grep -c 'cannot write a log file' <<<"$output")" -eq 1 ]
}

@test "a script in a tree its user cannot write runs and exits 0" {
  # The root-owned install the recipes describe: the clone under /opt, run by another user.
  mkdir -p tree/lib tree/scripts/database dumps
  cp -R "$UTILIFEX_LIB_BASH" tree/lib/
  cp "$UTILIFEX_REPO_ROOT/scripts/database/dump-rotator.sh" tree/scripts/database/
  printf 'old\n' >dumps/a.sql.gz
  # Root may write anyway; the logs must land outside the tree all the same.
  chmod -R a-w tree
  run tree/scripts/database/dump-rotator.sh --path dumps --keep-count 3
  chmod -R u+w tree
  [ "$status" -eq 0 ]
  [ ! -e tree/scripts/database/logs ]
  [ -n "$(find "$XDG_STATE_HOME/utilifex/logs" -name 'dump-rotator_*.log')" ]
}

@test "log_init honors UTILIFEX_LOG_FILE override" {
  UTILIFEX_LOG_FILE="$TEST_TMPDIR/explicit.log"
  log_init "demo"
  [ "$LOG_FILE" = "$UTILIFEX_LOG_FILE" ]
  [ -f "$LOG_FILE" ]
}

@test "note() writes to log file with timestamp + level" {
  UTILIFEX_LOG_LEVEL=INFO   # _helpers.bash defaults to ERROR; raise here
  log_init "demo"
  note "hello-marker" > /dev/null 2>&1 || true
  grep -F '[INFO]' "$LOG_FILE" > /dev/null
  grep -F 'hello-marker' "$LOG_FILE" > /dev/null
}

@test "warn() goes to stderr and log file" {
  UTILIFEX_LOG_LEVEL=INFO
  log_init "demo"
  warn "boom-marker" 2> /dev/null || true
  grep -F '[WARN]' "$LOG_FILE" > /dev/null
  grep -F 'boom-marker' "$LOG_FILE" > /dev/null
}

@test "die() exits with code 2" {
  SCRIPT_DIR="$TEST_TMPDIR"
  run bash -c "
    source '$UTILIFEX_LIB_BASH/portable.sh'
    source '$UTILIFEX_LIB_BASH/log.sh'
    log_init 'demo'
    die fatal-marker
  "
  [ "$status" -eq 2 ]
}

@test "UTILIFEX_LOG_LEVEL=WARN filters out INFO/DEBUG" {
  UTILIFEX_LOG_LEVEL=WARN
  log_init "demo"
  note "info-msg"
  warn "warn-msg"
  run grep -q 'info-msg' "$LOG_FILE"
  [ "$status" -ne 0 ]
  grep -q 'warn-msg' "$LOG_FILE"
}

@test "double-sourcing log.sh is a no-op (idempotent)" {
  source_lib log.sh
  run source_lib log.sh
  [ "$status" -eq 0 ]
  [ "$_UTILIFEX_LOG_LOADED" = 1 ]
}

# fail_demo REPORT_PATH CALL...: a script that has started its report, then ends with CALL.
fail_demo() {
  local report="$1"
  shift
  bash -c '
    set -Eeuo pipefail
    lib="$1" report="$2"
    shift 2
    for f in portable log traps dryrun json args; do . "$lib/$f.sh"; done
    SCRIPT_DIR="$PWD"
    UTILIFEX_LOG_FILE="$PWD/demo.log"
    log_init demo
    trap_init
    report_init demo lib
    JSON_REPORT_PATH="$report"
    "$@"
    printf "not reached\n"
  ' _ "$UTILIFEX_LIB_BASH" "$report" "$@"
}

@test "fail exits 2 by default, with the message on standard error at error level" {
  run fail_demo "" fail "could not read the inventory"
  [ "$status" -eq 2 ]
  assert_contains "$output" "[ERROR] could not read the inventory"
  [[ "$output" != *"not reached"* ]]
  grep -qF '[ERROR] could not read the inventory' "$TEST_TMPDIR/demo.log"
}

@test "fail exits with the status it is given" {
  run fail_demo "" fail "predicted conflicts exceed the cap" 1
  [ "$status" -eq 1 ]
}

@test "fail writes the report as a failure, with the message in errors" {
  run fail_demo "$TEST_TMPDIR/r.json" fail "scanner exited 3" 3
  [ "$status" -eq 3 ]
  assert_file_exists "$TEST_TMPDIR/r.json"
  grep -qF '"status": "failure"' "$TEST_TMPDIR/r.json"
  grep -qF '"exit_code": 3' "$TEST_TMPDIR/r.json"
  grep -qF '"errors": ["scanner exited 3"]' "$TEST_TMPDIR/r.json"
}

@test "fail writes no report when --json-report was not given" {
  run fail_demo "" fail "boom"
  [ "$status" -eq 2 ]
  [ -z "$(find "$TEST_TMPDIR" -name '*.json')" ]
}

@test "record_error warns, adds the message to the report's errors, and carries on" {
  run bash -c '
    set -Eeuo pipefail
    . "$1/portable.sh"; . "$1/log.sh"; . "$1/json.sh"
    UTILIFEX_LOG_LEVEL=WARN UTILIFEX_LOG_TIMESTAMP=0
    report_init demo lib
    record_error "could not read /etc/x"
    printf "still running\n"
    report_finalize failure 2
    report_emit "$2"' _ "$UTILIFEX_LIB_BASH" "$TEST_TMPDIR/r.json"
  [ "$status" -eq 0 ]
  assert_contains "$output" "[WARN] could not read /etc/x"
  assert_contains "$output" "still running"
  assert_equal "$(jq -c .errors "$TEST_TMPDIR/r.json")" '["could not read /etc/x"]'
}

# A relative LOG_DIR would name a directory under whatever the working directory happens to be,
# so logs would land in the directory a run started in. The XDG Base Directory Specification says a
# relative path in its variables "should be considered invalid and ignored", the rule the
# library keeps for XDG_STATE_HOME; LOG_DIR is held to it as well.

@test "log_init ignores a relative LOG_DIR, says so once, and logs to the default place" {
  mkdir work
  cd work
  LOG_DIR=rel UTILIFEX_LOG_LEVEL=INFO run bash -c '. "$1/portable.sh"; . "$1/log.sh"
    log_init demo; printf "%s\n" "$LOG_FILE"' _ "$UTILIFEX_LIB_BASH"
  [ "$status" -eq 0 ]
  assert_contains "$output" "LOG_DIR"
  assert_contains "$output" "$XDG_STATE_HOME/utilifex/logs/demo_"
  [ ! -e rel ]
}

@test "two runs in the same second keep both runs' log lines" {
  # The name carries the second; the second run must not truncate the first's log.
  local first
  first="$(bash -c '. "$1/portable.sh"; . "$1/log.sh"; log_init same; log "first line"
    printf "%s" "$LOG_FILE"' _ "$UTILIFEX_LIB_BASH")"
  UTILIFEX_LOG_FILE="$first" bash -c '. "$1/portable.sh"; . "$1/log.sh"; log_init same
    log "second line"' _ "$UTILIFEX_LIB_BASH"
  assert_contains "$(cat "$first")" "first line"
  assert_contains "$(cat "$first")" "second line"
}
