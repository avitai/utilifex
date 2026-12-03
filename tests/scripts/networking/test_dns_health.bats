#!/usr/bin/env bats
# shellcheck disable=SC2034

load '../../_helpers.bash'

setup() {
  utilifex_test_setup
  UTILIFEX_LOG_LEVEL=INFO
  export UTILIFEX_LOG_LEVEL
  SCRIPT="$UTILIFEX_REPO_ROOT/scripts/networking/dns-health.sh"
}

teardown() { utilifex_test_teardown; }

report() { cat "$TEST_TMPDIR/r.json"; }

# A stand-in dig that records its arguments. FAKE_DIG chooses its behaviour, in the
# format dig 9.18 prints with +noall +comments +answer +stats (checked on this machine):
#   answer       NOERROR, one A record, a query time of 30 ms
#   answer2      NOERROR, a different A record
#   servfail     a SERVFAIL response: dig exits 0 (dig(1) RETURN CODES: "0 DNS response
#                received, including NXDOMAIN status")
#   nxdomain     an NXDOMAIN response, exit 0
#   no-header    an answer with no header line, exit 0
#   no-time      NOERROR and an answer, no query time, exit 0
#   unreachable  what dig 9.18 prints when no server answers, and its exit status 9
#   internal     exit 10, "Internal error"
#   first-fails  unreachable on the first call, answer on every later call
#   by-server    answer for @192.0.2.1, answer2 for any other server
#   cname-only   NOERROR, the answer section holding only a CNAME (the chain ends with no A)
#   cname-chain  NOERROR, a CNAME and then the A record of answer
#   nodata       NOERROR with an empty answer section
#   alternate    answer on odd calls, answer2 on even ones
fake_dig() {
  stand_in dig "calls=0
[[ -f '$TEST_TMPDIR/dig-calls' ]] && calls=\$(<'$TEST_TMPDIR/dig-calls')
calls=\$((calls + 1))
echo \"\$calls\" >'$TEST_TMPDIR/dig-calls'
mode=\"\$FAKE_DIG\"
if [[ \$mode == first-fails ]]; then
  if ((calls == 1)); then mode=unreachable; else mode=answer; fi
fi
if [[ \$mode == alternate ]]; then
  if ((calls % 2)); then mode=answer; else mode=answer2; fi
fi
if [[ \$mode == by-server ]]; then
  if [[ \$1 == @192.0.2.1 ]]; then mode=answer; else mode=answer2; fi
fi
header() { printf ';; Got answer:\n;; ->>HEADER<<- opcode: QUERY, status: %s, id: 4242\n' \"\$1\"; }
case \"\$mode\" in
  unreachable)
    echo ';; communications error to 192.0.2.53#53: connection refused'
    echo ';; no servers could be reached'
    exit 9 ;;
  internal) echo 'dig: internal error'; exit 10 ;;
  servfail | nxdomain)
    header \"\${mode^^}\"
    echo ';; Query time: 12 msec'
    exit 0 ;;
  no-header) printf 'example.com.\t300\tIN\tA\t192.0.2.1\n;; Query time: 30 msec\n'; exit 0 ;;
  no-time) header NOERROR; printf 'example.com.\t300\tIN\tA\t192.0.2.1\n'; exit 0 ;;
  cname-only) header NOERROR; printf 'example.com.\t300\tIN\tCNAME\tedge.example.net.\n;; Query time: 30 msec\n'; exit 0 ;;
  cname-chain) header NOERROR; printf 'example.com.\t300\tIN\tCNAME\tedge.example.net.\nedge.example.net.\t60\tIN\tA\t192.0.2.1\n;; Query time: 30 msec\n'; exit 0 ;;
  nodata) header NOERROR; echo ';; Query time: 30 msec'; exit 0 ;;
  answer2) header NOERROR; printf 'example.com.\t300\tIN\tA\t192.0.2.99\n;; Query time: 30 msec\n'; exit 0 ;;
  *) header NOERROR; printf 'example.com.\t300\tIN\tA\t192.0.2.1\n;; Query time: 30 msec\n'; exit 0 ;;
esac"
}

# dig_run MODE ARGS...: run the script with the stand-in dig in MODE.
dig_run() {
  local mode="$1"
  shift
  fake_dig
  FAKE_DIG="$mode" PATH="$TEST_TMPDIR/bin:$PATH" run "$SCRIPT" "$@" \
    --json-report="$TEST_TMPDIR/r.json"
}

@test "dns-health: --help mentions key flags (control)" {
  run "$SCRIPT" --help
  [ "$status" -eq 0 ]
  [[ "$output" == *"--name"* ]]
  [[ "$output" == *"--resolver"* ]]
  [[ "$output" == *"--type"* ]]
}

@test "dns-health: missing --name errors (control)" {
  run "$SCRIPT"
  [ "$status" -eq 2 ]
}

@test "dns-health: an option given without its value exits 2 with a message" {
  run "$SCRIPT" --name
  [ "$status" -eq 2 ]
  [[ "$output" == *"--name requires a value"* ]]
}

@test "dns-health: invalid runs, timeout or type exit 2" {
  run "$SCRIPT" --name example.com --runs 0
  [ "$status" -eq 2 ]
  [[ "$output" == *"--runs"* ]]
  run "$SCRIPT" --name example.com --timeout abc
  [ "$status" -eq 2 ]
  [[ "$output" == *"--timeout"* ]]
  run "$SCRIPT" --name example.com --type '-x'
  [ "$status" -eq 2 ]
  [[ "$output" == *"--type"* ]]
}

@test "dns-health: dry-run skips dig (control)" {
  fake_dig
  PATH="$TEST_TMPDIR/bin:$PATH" run "$SCRIPT" --name example.com --resolver 1.1.1.1 --dry-run \
    --json-report="$TEST_TMPDIR/r.json"
  [ "$status" -eq 0 ]
  [[ "$output" == *"DRY-RUN"* ]]
  [[ "$(report)" == *'"status": "dry-run"'* ]]
  [ "$(argv_count dig)" -eq 0 ]
}

@test "dns-health: without dig a real run exits 2 with a report" {
  system_path
  PATH="$TEST_TMPDIR/sys" run "$SCRIPT" --name example.com --runs 1 \
    --json-report="$TEST_TMPDIR/r.json"
  [ "$status" -eq 2 ]
  [[ "$output" == *"dig"* ]]
  [[ "$(report)" == *'"status": "failure"'* ]]
}

@test "dns-health: a healthy answer exits 0 (control)" {
  dig_run answer --name example.com --resolver 192.0.2.53 --runs 2
  [ "$status" -eq 0 ]
  [[ "$output" == *"mean=30ms max=30ms"*"-> 192.0.2.1"* ]]
}

@test "dns-health: a resolver that does not answer is a failed query (control)" {
  # dig(1) RETURN CODES: "9 No reply from server"; dig prints its error on stdout.
  dig_run unreachable --name example.com --resolver 192.0.2.53 --runs 1
  [ "$status" -eq 1 ]
  [[ "$(report)" == *'"failed": 1'* ]]
}

@test "dns-health: a SERVFAIL response is a failed query though dig exits 0" {
  dig_run servfail --name example.com --resolver 192.0.2.53 --runs 1
  [ "$status" -eq 1 ]
  [[ "$output" == *"SERVFAIL"* ]]
  [[ "$(report)" == *'"failed": 1'* ]]
}

@test "dns-health: an NXDOMAIN response is a failed query though dig exits 0" {
  dig_run nxdomain --name example.com --resolver 192.0.2.53 --runs 1
  [ "$status" -eq 1 ]
  [[ "$output" == *"NXDOMAIN"* ]]
}

@test "dns-health: a response without a status line cannot be judged: exit 2" {
  dig_run no-header --name example.com --resolver 192.0.2.53 --runs 1
  [ "$status" -eq 2 ]
  [[ "$output" == *"no response status"* ]]
}

@test "dns-health: an answer without a query time is exit 2, not 0 ms" {
  dig_run no-time --name example.com --resolver 192.0.2.53 --runs 1
  [ "$status" -eq 2 ]
  [[ "$output" != *"mean=0ms"* ]]
}

@test "dns-health: dig's internal error is exit 2, not an unreachable resolver" {
  # dig(1) RETURN CODES: "10 Internal error".
  dig_run internal --name example.com --resolver 192.0.2.53 --runs 1
  [ "$status" -eq 2 ]
}

@test "dns-health: --type in lower case still reads the answer (control)" {
  # dig prints the record type in upper case whatever case -t was given in.
  dig_run answer --name example.com --resolver 192.0.2.53 --type a --runs 1
  [ "$status" -eq 0 ]
  [[ "$output" == *"-> 192.0.2.1"* ]]
}

@test "dns-health: mean latency is over the queries that answered (control)" {
  dig_run first-fails --name example.com --resolver 192.0.2.53 --runs 3
  [[ "$output" == *"mean=30ms max=30ms"* ]]
}

@test "dns-health: the name reaches dig after -q, the server after @" {
  # dig(1): "-q name ... This is useful to distinguish the name from other arguments."
  dig_run answer --name -example.com --resolver 192.0.2.53 --runs 1
  local args
  args="$(cat "$TEST_TMPDIR/dig.argv")"
  [[ "$args" == "@192.0.2.53"$'\n'*$'\n-q\n-example.com\n--end--' ]]
}

@test "dns-health: resolvers that disagree are an inconsistency (control)" {
  dig_run by-server --name example.com --resolver 192.0.2.1 --resolver 192.0.2.2 --runs 1
  [ "$status" -eq 1 ]
  [[ "$(report)" == *'"inconsistencies": 1'* ]]
}

@test "dns-health: a resolver with no answer is a failure, not a disagreement (control)" {
  fake_dig
  stand_in dig "if [[ \$1 == @192.0.2.1 ]]; then
  printf ';; ->>HEADER<<- opcode: QUERY, status: NOERROR, id: 1\nexample.com.\t300\tIN\tA\t192.0.2.1\n;; Query time: 30 msec\n'
  exit 0
fi
echo ';; no servers could be reached'
exit 9"
  PATH="$TEST_TMPDIR/bin:$PATH" run "$SCRIPT" --name example.com --resolver 192.0.2.1 \
    --resolver 192.0.2.2 --runs 1 --json-report="$TEST_TMPDIR/r.json"
  [ "$status" -eq 1 ]
  [[ "$(report)" == *'"inconsistencies": 0'* ]]
  [[ "$(report)" == *'"failed": 1'* ]]
}

@test "dns-health: NODATA (NOERROR, empty answer) is its own finding, not NXDOMAIN and not consistent" {
  # RFC 2308 section 2.2: "NODATA is indicated by an answer with the RCODE set to NOERROR and
  # no relevant answers in the answer section."
  dig_run nodata --name example.com --resolver 192.0.2.1 --resolver 192.0.2.2 --runs 1
  [ "$status" -eq 1 ]
  [[ "$output" == *"NODATA @192.0.2.1 example.com (NODATA: NOERROR with no A record"* ]]
  [[ "$output" != *"NXDOMAIN"* ]]
  [[ "$(report)" == *'"nodata": 2'* ]]
  [[ "$(report)" == *'"failed": 0'* ]]
}

@test "dns-health: a CNAME-only answer is NODATA for the queried type, naming the chain" {
  dig_run cname-only --name example.com --resolver 192.0.2.1 --runs 1
  [ "$status" -eq 1 ]
  [[ "$output" == *"CNAME chain example.com. -> edge.example.net. ends with no A record"* ]]
  [[ "$(report)" == *'"nodata": 1'* ]]
}

@test "dns-health: a CNAME chain ending in the same address agrees with the address (control)" {
  fake_dig
  stand_in dig "if [[ \$1 == @192.0.2.1 ]]; then
  printf ';; ->>HEADER<<- opcode: QUERY, status: NOERROR, id: 1\nexample.com.\t300\tIN\tCNAME\tedge.example.net.\nedge.example.net.\t60\tIN\tA\t192.0.2.1\n;; Query time: 30 msec\n'
else
  printf ';; ->>HEADER<<- opcode: QUERY, status: NOERROR, id: 1\nexample.com.\t300\tIN\tA\t192.0.2.1\n;; Query time: 30 msec\n'
fi"
  PATH="$TEST_TMPDIR/bin:$PATH" run "$SCRIPT" --name example.com --resolver 192.0.2.1 \
    --resolver 192.0.2.2 --runs 1 --json-report="$TEST_TMPDIR/r.json"
  [ "$status" -eq 0 ]
  [[ "$(report)" == *'"inconsistencies": 0'* ]]
}

@test "dns-health: answers that differ between runs of one resolver are an inconsistency" {
  dig_run alternate --name example.com --resolver 192.0.2.53 --runs 2
  [ "$status" -eq 1 ]
  [[ "$output" == *"DIFFER @192.0.2.53 example.com between runs: 192.0.2.1, then 192.0.2.99"* ]]
  [[ "$(report)" == *'"inconsistencies": 1'* ]]
}
