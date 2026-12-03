#!/usr/bin/env bats
# shellcheck disable=SC2034

load '../../_helpers.bash'

setup() {
  utilifex_test_setup
  UTILIFEX_LOG_LEVEL=INFO
  export UTILIFEX_LOG_LEVEL
  SCRIPT="$UTILIFEX_REPO_ROOT/scripts/networking/port-reachability.sh"
  LISTENER_PID=""
}

teardown() {
  if [[ -n $LISTENER_PID ]]; then
    kill "$LISTENER_PID" || :
  fi
  utilifex_test_teardown
}

# start_listener ADDRESS: a TCP listener on a free port of ADDRESS; sets LISTEN_PORT.
start_listener() {
  python3 -I -c '
import socket, sys, time
family = socket.AF_INET6 if ":" in sys.argv[1] else socket.AF_INET
s = socket.socket(family)
s.bind((sys.argv[1], 0))
s.listen(8)
print(s.getsockname()[1], flush=True)
time.sleep(60)
' "$1" >"$TEST_TMPDIR/listen.port" 2>"$TEST_TMPDIR/listen.err" 3>&- &
  LISTENER_PID=$!
  local tries=0
  until [[ -s $TEST_TMPDIR/listen.port ]]; do
    tries=$((tries + 1))
    ((tries < 100)) || return 1
    sleep 0.05
  done
  LISTEN_PORT="$(<"$TEST_TMPDIR/listen.port")"
}

@test "port-reachability: --help mentions key flags (control)" {
  run "$SCRIPT" --help
  [ "$status" -eq 0 ]
  [[ "$output" == *"--target"* ]]
  [[ "$output" == *"--targets-file"* ]]
  [[ "$output" == *"--concurrency"* ]]
}

@test "port-reachability: missing targets errors (control)" {
  run "$SCRIPT"
  [ "$status" -eq 2 ]
}

@test "port-reachability: an option given without its value exits 2 with a message" {
  run "$SCRIPT" --target
  [ "$status" -eq 2 ]
  [[ "$output" == *"--target requires a value"* ]]
  run "$SCRIPT" --target 127.0.0.1:1 --timeout
  [ "$status" -eq 2 ]
  [[ "$output" == *"--timeout requires a value"* ]]
}

@test "port-reachability: a timeout or concurrency that is not a positive integer exits 2" {
  local bad
  for bad in 0 -1 abc 1.5 ''; do
    run "$SCRIPT" --target 127.0.0.1:1 --timeout "$bad"
    [ "$status" -eq 2 ]
    [[ "$output" == *"--timeout"* ]]
    run "$SCRIPT" --target 127.0.0.1:1 --concurrency "$bad"
    [ "$status" -eq 2 ]
    [[ "$output" == *"--concurrency"* ]]
  done
}

@test "port-reachability: dry-run lists targets without probing" {
  stand_in_timeout
  PATH="$TEST_TMPDIR/bin:$PATH" run "$SCRIPT" --target a:1 --target b:2 --dry-run \
    --json-report="$TEST_TMPDIR/r.json"
  [ "$status" -eq 0 ]
  [[ "$output" == *"DRY-RUN"* ]]
  [[ "$(cat "$TEST_TMPDIR/r.json")" == *'"status": "dry-run"'* ]]
  [ ! -e "$TEST_TMPDIR/timeout.argv" ]
}

@test "port-reachability: an open port is reachable and exits 0" {
  start_listener 127.0.0.1
  run "$SCRIPT" --target "127.0.0.1:$LISTEN_PORT" --timeout 2 \
    --json-report="$TEST_TMPDIR/r.json"
  [ "$status" -eq 0 ]
  [[ "$output" == *"OK   127.0.0.1:$LISTEN_PORT"* ]]
  [[ "$(cat "$TEST_TMPDIR/r.json")" == *'"reachable": 1'* ]]
}

@test "port-reachability: targets-file with comments, blanks and surrounding spaces" {
  start_listener 127.0.0.1
  printf '# a comment\n  127.0.0.1:%s  \n\n\t# another comment\n127.0.0.1:1\n' "$LISTEN_PORT" \
    >"$TEST_TMPDIR/targets.txt"
  run "$SCRIPT" --targets-file "$TEST_TMPDIR/targets.txt" --timeout 1 \
    --json-report="$TEST_TMPDIR/r.json"
  [ "$status" -eq 1 ]
  local report
  report="$(cat "$TEST_TMPDIR/r.json")"
  [[ "$report" == *'"probed": 2'* ]]
  [[ "$report" == *'"reachable": 1'* ]]
  [[ "$report" == *'"unreachable": 1'* ]]
}

@test "port-reachability: an unreadable targets file exits 2 with a report" {
  run "$SCRIPT" --targets-file "$TEST_TMPDIR/missing.txt" --json-report="$TEST_TMPDIR/r.json"
  [ "$status" -eq 2 ]
  [[ "$output" == *"missing.txt"* ]]
  [[ "$(cat "$TEST_TMPDIR/r.json")" == *'"status": "failure"'* ]]
}

@test "port-reachability: closed port reports unreachable and exits 1" {
  # Port 1 is reserved and closed on a normal host. The probe is bash's /dev/tcp under
  # timeout(1), whose message this reads; the stand-in gives that path where timeout(1) is
  # absent (macOS), which would otherwise probe with nc, silent on a refusal.
  stand_in_timeout
  PATH="$TEST_TMPDIR/bin:$PATH" run "$SCRIPT" --target 127.0.0.1:1 --timeout 1 \
    --json-report="$TEST_TMPDIR/r.json"
  [ "$status" -eq 1 ]
  [[ "$output" == *"Connection refused"* ]]
  [[ "$(cat "$TEST_TMPDIR/r.json")" == *'"unreachable": 1'* ]]
}

@test "port-reachability: hostile targets are refused, exit 2, and the valid ones are still probed" {
  stand_in_timeout
  stand_in nc
  start_listener 127.0.0.1
  local hostile=(
    '-h:80'
    "\$(touch $TEST_TMPDIR/injected-1):80"
    "\$(id):80"
    "\`id\`:80"
    'a;id:80'
    'a|id:80'
    $'a\nb:80'
    'a b:80'
    ':80'
    'h:0'
    'h:70000'
  )
  local args=(--target "127.0.0.1:$LISTEN_PORT" --target=-h:80) t
  for t in "${hostile[@]}"; do
    args+=(--target "$t")
  done
  PATH="$TEST_TMPDIR/bin:$PATH" run "$SCRIPT" "${args[@]}" --timeout 2 \
    --json-report="$TEST_TMPDIR/r.json"
  [ "$status" -eq 2 ]
  [ ! -e "$TEST_TMPDIR/injected-1" ]
  # Each refused target is named once per mention, the --target=-h:80 one included.
  [[ "$output" == *"invalid target: -h:80"* ]]
  [[ "$output" == *"invalid target: \\\$\\(id\\):80"* ]]
  [[ "$output" == *"invalid target: \$'a\\nb:80'"* ]]
  [[ "$output" == *"invalid target: h:70000"* ]]
  local report
  report="$(cat "$TEST_TMPDIR/r.json")"
  [[ "$report" == *"\"invalid\": $((${#hostile[@]} + 1))"* ]]
  [[ "$report" == *'"reachable": 1'* ]]
  # Only the valid target reached a probe tool, and only as an argument.
  [ ! -e "$TEST_TMPDIR/nc.argv" ]
  [ "$(argv_count timeout)" -eq 1 ]
  grep -qx -- "127.0.0.1" "$TEST_TMPDIR/timeout.argv"
  grep -qx -- "$LISTEN_PORT" "$TEST_TMPDIR/timeout.argv"
  [ "$(grep -c -- 'id\|^-h\|^h$\|70000\|^a' "$TEST_TMPDIR/timeout.argv")" -eq 0 ]
}

@test "port-reachability: a bracketed IPv6 target reaches the probe as the bare address" {
  stand_in_timeout
  PATH="$TEST_TMPDIR/bin:$PATH" run "$SCRIPT" --target '[::1]:1' --timeout 1
  # Whether ::1:1 refuses or the host has no IPv6, the probe ran and found it not reachable.
  [ "$status" -eq 1 ]
  [[ "$output" == *"FAIL [::1]:1"* ]]
  grep -qx -- '::1' "$TEST_TMPDIR/timeout.argv"
  grep -qx -- '1' "$TEST_TMPDIR/timeout.argv"
}

@test "port-reachability: without timeout(1) the probe is nc, with its options ended by --" {
  system_path
  # nc -z exits 1 for a port that refuses the connection.
  stand_in nc 'exit 1'
  PATH="$TEST_TMPDIR/bin:$TEST_TMPDIR/sys" run "$SCRIPT" --target 127.0.0.1:1 --timeout 1
  [ "$status" -eq 1 ]
  # The argv nc received, one argument per line.
  [ "$(cat "$TEST_TMPDIR/nc.argv")" = "$(printf '%s\n' -z -w 1 -- 127.0.0.1 1 --end--)" ]
}

@test "port-reachability: with neither timeout(1) nor nc the run exits 2, probing nothing" {
  system_path
  PATH="$TEST_TMPDIR/sys" run "$SCRIPT" --target 127.0.0.1:1 --json-report="$TEST_TMPDIR/r.json"
  [ "$status" -eq 2 ]
  [[ "$output" == *"timeout"*"nc"* ]]
  [[ "$(cat "$TEST_TMPDIR/r.json")" == *'"status": "failure"'* ]]
}

@test "port-reachability: a probe tool that cannot run is exit 2, not an unreachable target" {
  # timeout(1) documents 125 for "the timeout command itself fails".
  stand_in timeout 'exit 125'
  PATH="$TEST_TMPDIR/bin:$PATH" run "$SCRIPT" --target 127.0.0.1:1 --timeout 1 \
    --json-report="$TEST_TMPDIR/r.json"
  [ "$status" -eq 2 ]
  [[ "$(cat "$TEST_TMPDIR/r.json")" == *'"errors": 1'* ]]
}

@test "port-reachability: a probe that dies without a result is exit 2" {
  # A `timeout` that kills the probe running it, so the probe never writes a result.
  stand_in timeout 'kill -9 "$PPID"'
  PATH="$TEST_TMPDIR/bin:$PATH" run "$SCRIPT" --target 127.0.0.1:1 --timeout 1 \
    --json-report="$TEST_TMPDIR/r.json"
  [ "$status" -eq 2 ]
  [[ "$output" == *"ended without a result"* ]]
  [[ "$(cat "$TEST_TMPDIR/r.json")" == *'"errors": 1'* ]]
}

@test "port-reachability: no GNU-only date format is needed to time a probe" {
  # BSD date prints %N literally ("1700000000N"); a script that times with it breaks.
  stand_in date "case \"\$*\" in *%N*) echo 1700000000N; exit 0 ;; esac
exec $(printf '%q' "$(command -v date)") \"\$@\""
  PATH="$TEST_TMPDIR/bin:$PATH" run "$SCRIPT" --target 127.0.0.1:1 --timeout 1 \
    --json-report="$TEST_TMPDIR/r.json"
  [ "$status" -eq 1 ]
  # The symptom on a BSD date: the timing arithmetic kills the probe before its result.
  [[ "$output" != *"without a result"* ]]
  [[ "$output" != *"error at line"* ]]
  [[ "$(cat "$TEST_TMPDIR/r.json")" == *'"unreachable": 1'* ]]
}
