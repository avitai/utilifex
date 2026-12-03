#!/usr/bin/env bats
# shellcheck disable=SC2034

load '../../_helpers.bash'

# The run's "now", from a stand-in date: 2027-01-15T08:00:00Z.
NOW=1800000000

setup() {
  utilifex_test_setup
  UTILIFEX_LOG_LEVEL=INFO
  export UTILIFEX_LOG_LEVEL
  SCRIPT="$UTILIFEX_REPO_ROOT/scripts/security/cert-expiry-monitor.sh"
  fake_now
  fake_openssl
  mkdir -p "$TEST_TMPDIR/endpoints"
}

teardown() { utilifex_test_teardown; }

# fake_now: a date whose `+%s` (now_epoch in lib/bash/portable.sh) is $NOW; every other
# call goes to the real date.
fake_now() {
  local real
  real="$(command -v date)"
  stand_in date "[[ \$* == +%s ]] && { echo $NOW; exit 0; }
exec $real \"\$@\""
}

# fake_openssl: an openssl that answers the subcommands the script uses, in the formats the
# real one prints (OpenSSL 3.6.4 and 3.0.13):
#   crl2pkcs7 -nocrl -certfile FILE -out OUT  writes to OUT a PKCS7 holding every certificate
#     FILE holds, whatever text surrounds them (an s_client transcript), the BEGIN line read as
#     the real one reads it: "CERTIFICATE", "X509 CERTIFICATE" or "TRUSTED CERTIFICATE", with
#     or without trailing spaces (both versions); "error opening the file" and
#     status 1 for a FILE it cannot open. FAKE_CRL2PKCS7=empty makes it exit 0 having written
#     nothing.
#   pkcs7 -print_certs -in P7 -out OUT  writes to OUT, for each certificate, "subject=...",
#     "issuer=..." and the certificate as a BEGIN/END CERTIFICATE block, then a blank line;
#     nothing for a PKCS7 holding none; "unable to load" and status 1 for input that is not
#     one. FAKE_PKCS7=no-subjects leaves the subject lines out.
#   x509 -noout -startdate -enddate -subject -issuer  reads PEM text from standard input
#     and prints, for its first certificate and in the order the options are given,
#     "notBefore=Jan  1 00:00:00 2026 GMT", "notAfter=Jan 20 08:00:00 2027 GMT",
#     "subject=CN=..." and "issuer=CN=...", or, for input with no certificate,
#     "Could not find certificate from <stdin>" and status 1;
#   s_client ... -connect ADDR  prints $FAKE_ENDPOINTS/ADDR (a server's reply)
#     and exits 0, or prints connect:errno=111 and exits 1 when there is no such file.
# A fixture "certificate" is a BEGIN/END CERTIFICATE block holding those four lines.
fake_openssl() {
  export FAKE_ENDPOINTS="$TEST_TMPDIR/endpoints"
  stand_in openssl "$(
    cat <<'STUB'
# option VALUE-OF NAME ARGS...: the word after NAME in ARGS.
option() {
  local name="$1"
  shift
  while [[ $# -gt 0 && $1 != "$name" ]]; do shift; done
  printf '%s' "${2-}"
}
case "$1" in
  crl2pkcs7)
    in="$(option -certfile "$@")" out="$(option -out "$@")"
    [[ -f $in ]] || { echo "error opening the file, $in" >&2; exit 1; }
    [[ ${FAKE_CRL2PKCS7:-} != empty ]] || exit 0
    {
      echo '-----BEGIN PKCS7-----'
      inside=0
      while IFS= read -r line || [[ -n $line ]]; do
        line="${line%$'\r'}"
        if [[ $line =~ ^-----BEGIN\ (X509\ |TRUSTED\ )?CERTIFICATE-----[[:space:]]*$ ]]; then
          inside=1
          echo '-----BEGIN CERTIFICATE-----'
        elif [[ $line =~ ^-----END\ (X509\ |TRUSTED\ )?CERTIFICATE-----[[:space:]]*$ ]]; then
          ((inside == 0)) || echo '-----END CERTIFICATE-----'
          inside=0
        elif ((inside)); then
          printf '%s\n' "$line"
        fi
      done <"$in"
      echo '-----END PKCS7-----'
    } >"$out"
    ;;
  pkcs7)
    in="$(option -in "$@")" out="$(option -out "$@")"
    first=""
    [[ -f $in ]] && IFS= read -r first <"$in"
    [[ $first == '-----BEGIN PKCS7-----' ]] || { echo 'unable to load PKCS7 object' >&2; exit 1; }
    block=() subject="" issuer=""
    while IFS= read -r line; do
      case "$line" in
        '-----BEGIN CERTIFICATE-----') block=("$line") ;;
        '-----END CERTIFICATE-----')
          [[ ${FAKE_PKCS7:-} == no-subjects ]] || printf '%s\n' "$subject"
          printf '%s\n' "$issuer" "${block[@]}" "$line" ""
          block=()
          ;;
        *)
          [[ $line != subject=* ]] || subject="$line"
          [[ $line != issuer=* ]] || issuer="$line"
          ((${#block[@]} == 0)) || block+=("$line")
          ;;
      esac
    done <"$in" >"$out"
    ;;
  x509)
    found=0 startdate='' enddate='' subject='' issuer=''
    while IFS= read -r line; do
      case "$line" in
        '-----BEGIN CERTIFICATE-----') found=1 ;;
        '-----END CERTIFICATE-----') break ;;
        notBefore=*) startdate="$line" ;;
        notAfter=*) enddate="$line" ;;
        subject=*) subject="$line" ;;
        issuer=*) issuer="$line" ;;
      esac
    done
    ((found)) || { echo 'Could not find certificate from <stdin>' >&2; exit 1; }
    for a; do
      case "$a" in
        -startdate) printf '%s\n' "$startdate" ;;
        -enddate) printf '%s\n' "$enddate" ;;
        -subject) printf '%s\n' "$subject" ;;
        -issuer) printf '%s\n' "$issuer" ;;
      esac
    done
    ;;
  s_client)
    while [[ $# -gt 0 && $1 != -connect ]]; do shift; done
    if [[ -f $FAKE_ENDPOINTS/$2 ]]; then
      echo 'CONNECTED(00000003)'
      cat "$FAKE_ENDPOINTS/$2"
      exit 0
    fi
    echo 'connect:errno=111' >&2
    exit 1
    ;;
  *) echo "fake openssl: unexpected $1" >&2; exit 3 ;;
esac
STUB
  )"
}

# cert NOT_AFTER [NOT_BEFORE [CN]]: a fixture certificate valid from NOT_BEFORE (default
# a year before the run) to NOT_AFTER, in openssl's date format, with subject CN.
cert() {
  printf -- '-----BEGIN CERTIFICATE-----\nnotBefore=%s\nnotAfter=%s\nsubject=CN=%s\nissuer=CN=test CA\n-----END CERTIFICATE-----\n' \
    "${2:-Jan 15 08:00:00 2026 GMT}" "$1" "${3:-test.example}"
}

IN_5_DAYS='Jan 20 08:00:00 2027 GMT'
IN_365_DAYS='Jan 15 08:00:00 2028 GMT'
HOUR_AGO='Jan 15 07:00:00 2027 GMT'
DAYS_AGO='Jan 10 08:00:00 2027 GMT'
IN_2_DAYS='Jan 17 08:00:00 2027 GMT'

@test "cert-expiry-monitor: --help mentions key flags (control)" {
  run "$SCRIPT" --help
  [ "$status" -eq 0 ]
  [[ "$output" == *"--target"* ]]
  [[ "$output" == *"--file"* ]]
  [[ "$output" == *"--warn-days"* ]]
}

@test "cert-expiry-monitor: missing target exits 2 (control)" {
  run "$SCRIPT"
  [ "$status" -eq 2 ]
}

@test "cert-expiry-monitor: an option given without its value exits 2 with a message" {
  run "$SCRIPT" --file
  [ "$status" -eq 2 ]
  [[ "$output" == *"--file requires a value"* ]]
  run "$SCRIPT" --file x.pem --warn-days
  [ "$status" -eq 2 ]
  [[ "$output" == *"--warn-days requires a value"* ]]
}

@test "cert-expiry-monitor: a warn-days or timeout that is not a whole number exits 2" {
  local bad
  for bad in -1 abc 1.5 ''; do
    run "$SCRIPT" --file x.pem --warn-days "$bad"
    [ "$status" -eq 2 ]
    [[ "$output" == *"--warn-days"* ]]
  done
  for bad in 0 -1 abc ''; do
    run "$SCRIPT" --target h:443 --timeout "$bad"
    [ "$status" -eq 2 ]
    [[ "$output" == *"--timeout"* ]]
  done
}

@test "cert-expiry-monitor: a certificate inside --warn-days is a warning and exits 1 (control)" {
  # The stand-in openssl makes this run on any machine, openssl installed or not.
  cert "$IN_5_DAYS" >"$TEST_TMPDIR/c.pem"
  PATH="$TEST_TMPDIR/bin:$PATH" run "$SCRIPT" --file "$TEST_TMPDIR/c.pem" --warn-days 30 \
    --json-report="$TEST_TMPDIR/r.json"
  [ "$status" -eq 1 ]
  [[ "$output" == *"5d remaining"* ]]
  [[ "$(cat "$TEST_TMPDIR/r.json")" == *'"warned": 1'* ]]
}

@test "cert-expiry-monitor: a certificate outside --warn-days is OK and exits 0 (control)" {
  cert "$IN_365_DAYS" >"$TEST_TMPDIR/c.pem"
  PATH="$TEST_TMPDIR/bin:$PATH" run "$SCRIPT" --file "$TEST_TMPDIR/c.pem" --warn-days 30 \
    --json-report="$TEST_TMPDIR/r.json"
  [ "$status" -eq 0 ]
  [[ "$(cat "$TEST_TMPDIR/r.json")" == *'"ok": 1'* ]]
}

@test "cert-expiry-monitor: a file path with spaces is read and named whole" {
  cert "$IN_365_DAYS" >"$TEST_TMPDIR/my cert.pem"
  PATH="$TEST_TMPDIR/bin:$PATH" run "$SCRIPT" --file "$TEST_TMPDIR/my cert.pem" \
    --json-report="$TEST_TMPDIR/r.json"
  [ "$status" -eq 0 ]
  [[ "$output" == *"OK   file $TEST_TMPDIR/my cert.pem (365d remaining)"* ]]
}

@test "cert-expiry-monitor: nonexistent file is exit 2 (control)" {
  PATH="$TEST_TMPDIR/bin:$PATH" run "$SCRIPT" --file "$TEST_TMPDIR/nope.crt" \
    --json-report="$TEST_TMPDIR/r.json"
  [ "$status" -eq 2 ]
  [[ "$(cat "$TEST_TMPDIR/r.json")" == *"nope.crt"* ]]
}

@test "cert-expiry-monitor: a file that holds no certificate is exit 2, not a pass" {
  printf 'not a certificate\n' >"$TEST_TMPDIR/junk.pem"
  cert "$IN_365_DAYS" >"$TEST_TMPDIR/c.pem"
  PATH="$TEST_TMPDIR/bin:$PATH" run "$SCRIPT" --file "$TEST_TMPDIR/junk.pem" \
    --file "$TEST_TMPDIR/c.pem" --json-report="$TEST_TMPDIR/r.json"
  [ "$status" -eq 2 ]
  [[ "$output" == *"junk.pem"*"openssl found no certificate"* ]]
  local report
  report="$(cat "$TEST_TMPDIR/r.json")"
  [[ "$report" == *'"errors": 1'* ]]
  [[ "$report" == *'"ok": 1'* ]]
}

@test "cert-expiry-monitor: dry-run lists targets without probing (control)" {
  PATH="$TEST_TMPDIR/bin:$PATH" run "$SCRIPT" --target example.com:443 --dry-run \
    --json-report="$TEST_TMPDIR/r.json"
  [ "$status" -eq 0 ]
  [[ "$(cat "$TEST_TMPDIR/r.json")" == *'"status": "dry-run"'* ]]
  [ "$(argv_count openssl)" -eq 0 ]
}

@test "cert-expiry-monitor: targets-file with comments, blanks and surrounding spaces (control)" {
  printf '# A comment\n  example.com:443  \n\n# Another\n' >"$TEST_TMPDIR/targets.txt"
  PATH="$TEST_TMPDIR/bin:$PATH" run "$SCRIPT" --targets-file "$TEST_TMPDIR/targets.txt" \
    --dry-run --json-report="$TEST_TMPDIR/r.json"
  [ "$status" -eq 0 ]
  [[ "$output" == *"would probe example.com:443"* ]]
  [[ "$(cat "$TEST_TMPDIR/r.json")" == *'"target_count": "1"'* ]]
}

@test "cert-expiry-monitor: an expiry date it cannot read is exit 2, not an expiry" {
  cert "$IN_365_DAYS" >"$TEST_TMPDIR/c.pem"
  # A date that converts nothing, as on a system with neither GNU nor BSD date.
  local real
  real="$(command -v date)"
  stand_in date "[[ \$* == +%s ]] && { echo $NOW; exit 0; }
for a; do case \$a in -d | -j) exit 1 ;; esac; done
exec $real \"\$@\""
  PATH="$TEST_TMPDIR/bin:$PATH" run "$SCRIPT" --file "$TEST_TMPDIR/c.pem"
  [ "$status" -eq 2 ]
  [[ "$output" == *"could not convert"* ]]
  [[ "$output" != *"EXPIRED"* ]]
}

@test "cert-expiry-monitor: a certificate that expired an hour ago is expired and exits 1" {
  cert "$HOUR_AGO" >"$TEST_TMPDIR/c.pem"
  PATH="$TEST_TMPDIR/bin:$PATH" run "$SCRIPT" --file "$TEST_TMPDIR/c.pem" \
    --json-report="$TEST_TMPDIR/r.json"
  # docs/style.md: 1 is "a check found a problem"; 2 is a check that could not be done.
  [ "$status" -eq 1 ]
  [[ "$output" == *"EXPIRED file"*"(-1d"* ]]
  [[ "$(cat "$TEST_TMPDIR/r.json")" == *'"expired": 1'* ]]
}

@test "cert-expiry-monitor: on darwin the date is read with BSD date -j, never GNU -d" {
  cert "$IN_365_DAYS" >"$TEST_TMPDIR/c.pem"
  # BSD date's -d sets the kernel's DST value, so a GNU-form call there prints the current
  # time: this stand-in answers -d with that wrong value and -j with the right one.
  local real
  real="$(command -v date)"
  stand_in date "[[ \$* == +%s ]] && { echo $NOW; exit 0; }
[[ \$* == *2026* ]] && { echo 1768464000; exit 0; } # notBefore: a year before the run
for a; do case \$a in -d) echo $NOW; exit 0 ;; -j) echo 1831536000; exit 0 ;; esac; done
exec $real \"\$@\""
  stand_in uname 'echo Darwin'
  PATH="$TEST_TMPDIR/bin:$PATH" run "$SCRIPT" --file "$TEST_TMPDIR/c.pem"
  [ "$status" -eq 0 ]
  [[ "$output" == *"(365d remaining)"* ]]
  grep -qx -- '-j' "$TEST_TMPDIR/date.argv"
  [ "$(grep -cx -- '-d' "$TEST_TMPDIR/date.argv")" -eq 0 ]
}

@test "cert-expiry-monitor: on linux the date is read with GNU date -d (control)" {
  cert "$IN_365_DAYS" >"$TEST_TMPDIR/c.pem"
  # The darwin test's twin: -d answers the right value and -j the wrong one, so the test
  # means the same on a machine whose own date is BSD's.
  local real
  real="$(command -v date)"
  stand_in date "[[ \$* == +%s ]] && { echo $NOW; exit 0; }
[[ \$* == *2026* ]] && { echo 1768464000; exit 0; } # notBefore: a year before the run
for a; do case \$a in -d) echo 1831536000; exit 0 ;; -j) echo $NOW; exit 0 ;; esac; done
exec $real \"\$@\""
  stand_in uname 'echo Linux'
  PATH="$TEST_TMPDIR/bin:$PATH" run "$SCRIPT" --file "$TEST_TMPDIR/c.pem"
  [ "$status" -eq 0 ]
  [[ "$output" == *"(365d remaining)"* ]]
  grep -qx -- '-d' "$TEST_TMPDIR/date.argv"
  [ "$(grep -cx -- '-j' "$TEST_TMPDIR/date.argv")" -eq 0 ]
}

@test "cert-expiry-monitor: an endpoint's certificate is read from the server's reply" {
  cert "$IN_5_DAYS" >"$TEST_TMPDIR/endpoints/example.test:8443"
  stand_in_timeout
  PATH="$TEST_TMPDIR/bin:$PATH" run "$SCRIPT" --target example.test:8443 \
    --json-report="$TEST_TMPDIR/r.json"
  [ "$status" -eq 1 ]
  [[ "$output" == *"WARN remote example.test:8443 (5d remaining"* ]]
  # SNI carries the host name; the address is host:port.
  grep -qx -- '-servername' "$TEST_TMPDIR/openssl.argv"
  grep -qx -- 'example.test' "$TEST_TMPDIR/openssl.argv"
  grep -qx -- 'example.test:8443' "$TEST_TMPDIR/openssl.argv"
}

@test "cert-expiry-monitor: a host alone is probed on port 443" {
  cert "$IN_365_DAYS" >"$TEST_TMPDIR/endpoints/example.test:443"
  stand_in_timeout
  PATH="$TEST_TMPDIR/bin:$PATH" run "$SCRIPT" --target example.test
  [ "$status" -eq 0 ]
  grep -qx -- 'example.test:443' "$TEST_TMPDIR/openssl.argv"
}

@test "cert-expiry-monitor: an IPv6 target connects to [addr]:port and sends no SNI" {
  cert "$IN_365_DAYS" >"$TEST_TMPDIR/endpoints/[::1]:8443"
  stand_in_timeout
  PATH="$TEST_TMPDIR/bin:$PATH" run "$SCRIPT" --target '[::1]:8443'
  [ "$status" -eq 0 ]
  grep -qx -- '\[::1\]:8443' "$TEST_TMPDIR/openssl.argv"
  # RFC 6066 section 3: "Literal IPv4 and IPv6 addresses are not permitted in "HostName"."
  [ "$(grep -cx -- '-servername' "$TEST_TMPDIR/openssl.argv")" -eq 0 ]
}

@test "cert-expiry-monitor: an endpoint that refuses the connection is unreachable, exit 1" {
  stand_in_timeout
  PATH="$TEST_TMPDIR/bin:$PATH" run "$SCRIPT" --target example.test:443 \
    --json-report="$TEST_TMPDIR/r.json"
  [ "$status" -eq 1 ]
  [[ "$output" == *"UNREACHABLE remote example.test:443"* ]]
  [[ "$(cat "$TEST_TMPDIR/r.json")" == *'"unreachable": 1'* ]]
}

@test "cert-expiry-monitor: an endpoint that times out is unreachable, exit 1" {
  # timeout(1): 124 "if COMMAND times out".
  stand_in timeout 'exit 124'
  PATH="$TEST_TMPDIR/bin:$PATH" run "$SCRIPT" --target example.test:443 --timeout 2
  [ "$status" -eq 1 ]
  [[ "$output" == *"timed out after 2s"* ]]
}

@test "cert-expiry-monitor: a probe timeout(1) could not run is exit 2" {
  # timeout(1): 125 "if the timeout command itself fails".
  stand_in timeout 'exit 125'
  PATH="$TEST_TMPDIR/bin:$PATH" run "$SCRIPT" --target example.test:443 \
    --json-report="$TEST_TMPDIR/r.json"
  [ "$status" -eq 2 ]
  [[ "$(cat "$TEST_TMPDIR/r.json")" == *'"errors": 1'* ]]
}

@test "cert-expiry-monitor: without timeout(1) endpoints are not probed (exit 2) and files still are" {
  cert "$IN_365_DAYS" >"$TEST_TMPDIR/c.pem"
  system_path
  PATH="$TEST_TMPDIR/bin:$TEST_TMPDIR/sys" run "$SCRIPT" --target example.test:443 \
    --file "$TEST_TMPDIR/c.pem" --json-report="$TEST_TMPDIR/r.json"
  [ "$status" -eq 2 ]
  [[ "$output" == *"timeout(1) is not installed"* ]]
  [ "$(grep -cx -- 's_client' "$TEST_TMPDIR/openssl.argv")" -eq 0 ]
  [[ "$(cat "$TEST_TMPDIR/r.json")" == *'"ok": 1'* ]]
}

@test "cert-expiry-monitor: hostile targets are refused, exit 2, and the valid ones are still probed" {
  cert "$IN_365_DAYS" >"$TEST_TMPDIR/endpoints/example.test:443"
  stand_in_timeout
  local hostile=(
    '-h:443'
    "\$(touch $TEST_TMPDIR/injected-1):443"
    "\$(id):443"
    "\`id\`:443"
    'a;id:443'
    'a|id:443'
    $'a\nb:443'
    'a b:443'
    ':443'
    'h:0'
    'h:70000'
  )
  local args=(--target example.test:443 --target=-connect:443) t
  for t in "${hostile[@]}"; do
    args+=(--target "$t")
  done
  PATH="$TEST_TMPDIR/bin:$PATH" run "$SCRIPT" "${args[@]}" --json-report="$TEST_TMPDIR/r.json"
  [ "$status" -eq 2 ]
  [ ! -e "$TEST_TMPDIR/injected-1" ]
  [[ "$output" == *"invalid target: -connect:443"* ]]
  [[ "$output" == *"invalid target: \\\$\\(id\\):443"* ]]
  [[ "$output" == *"invalid target: \$'a\\nb:443'"* ]]
  local report
  report="$(cat "$TEST_TMPDIR/r.json")"
  [[ "$report" == *"\"invalid\": $((${#hostile[@]} + 1))"* ]]
  [[ "$report" == *'"ok": 1'* ]]
  # Only the valid target reached timeout(1) and openssl s_client.
  [ "$(argv_count timeout)" -eq 1 ]
  [ "$(grep -cx -- 's_client' "$TEST_TMPDIR/openssl.argv")" -eq 1 ]
  [ "$(grep -c -- 'id\|^-h\|^-connect:\|^h:\|^a' "$TEST_TMPDIR/openssl.argv")" -eq 0 ]
}

@test "cert-expiry-monitor: an expired intermediate in the server's chain is a finding naming it" {
  {
    cert "$IN_365_DAYS" "" leaf.example
    cert "$DAYS_AGO" "" "Intermediate CA"
  } >"$TEST_TMPDIR/endpoints/example.test:443"
  stand_in_timeout
  PATH="$TEST_TMPDIR/bin:$PATH" run "$SCRIPT" --target example.test \
    --json-report="$TEST_TMPDIR/r.json"
  [ "$status" -eq 1 ]
  [[ "$output" == *"EXPIRED remote example.test:443 (certificate 2 of 2: -5d, subject: CN=Intermediate CA"* ]]
  [[ "$(cat "$TEST_TMPDIR/r.json")" == *'"expired": 1'* ]]
  [[ "$(cat "$TEST_TMPDIR/r.json")" == *'"ok": 0'* ]]
  # openssl s_client(1): -showcerts "Displays the server certificate list as sent by the
  # server", where without it only the server's own certificate is printed.
  grep -qx -- '-showcerts' "$TEST_TMPDIR/openssl.argv"
}

@test "cert-expiry-monitor: a certificate whose notBefore is in the future is not yet valid" {
  cert "$IN_365_DAYS" "$IN_2_DAYS" >"$TEST_TMPDIR/c.pem"
  PATH="$TEST_TMPDIR/bin:$PATH" run "$SCRIPT" --file "$TEST_TMPDIR/c.pem" \
    --json-report="$TEST_TMPDIR/r.json"
  [ "$status" -eq 1 ]
  [[ "$output" == *"NOT YET VALID file $TEST_TMPDIR/c.pem (valid from $IN_2_DAYS"* ]]
  [[ "$(cat "$TEST_TMPDIR/r.json")" == *'"not_yet_valid": 1'* ]]
  [[ "$(cat "$TEST_TMPDIR/r.json")" == *'"ok": 0'* ]]
}

@test "cert-expiry-monitor: every certificate a file holds is judged, each named" {
  {
    cert "$IN_365_DAYS" "" first.example
    cert "$IN_5_DAYS" "" second.example
    cert "$IN_365_DAYS" "$IN_2_DAYS" third.example
  } >"$TEST_TMPDIR/bundle.pem"
  PATH="$TEST_TMPDIR/bin:$PATH" run "$SCRIPT" --file "$TEST_TMPDIR/bundle.pem" \
    --json-report="$TEST_TMPDIR/r.json"
  [ "$status" -eq 1 ]
  [[ "$output" == *"WARN file $TEST_TMPDIR/bundle.pem (certificate 2 of 3: 5d remaining"* ]]
  [[ "$output" == *"NOT YET VALID file $TEST_TMPDIR/bundle.pem (certificate 3 of 3: valid from"* ]]
  [[ "$(cat "$TEST_TMPDIR/r.json")" == *'"not_yet_valid": 1'* ]]
  [[ "$(cat "$TEST_TMPDIR/r.json")" == *'"min_days_remaining": 5'* ]]
}

@test "cert-expiry-monitor: a chain whose every certificate is in date is OK, with its fewest days (control)" {
  {
    cert "$IN_365_DAYS" "" leaf.example
    cert 'Jan 15 08:00:00 2029 GMT' "" "Intermediate CA"
  } >"$TEST_TMPDIR/endpoints/example.test:443"
  stand_in_timeout
  PATH="$TEST_TMPDIR/bin:$PATH" run "$SCRIPT" --target example.test
  [ "$status" -eq 0 ]
  [[ "$output" == *"OK   remote example.test:443 (365d remaining)"* ]]
}

# A certificate whose BEGIN line is not the plain one (a trailing space, the older
# "X509 CERTIFICATE" label, or "TRUSTED CERTIFICATE") is no less a certificate: a reader that
# matched the line exactly would skip it and report the bundle "OK (399d)". openssl reads all
# three (OpenSSL 3.6.4 and 3.0.13: `openssl crl2pkcs7 -nocrl -certfile` on each lists both
# certificates), so it enumerates them.
@test "cert-expiry-monitor: an expired certificate under a BEGIN line openssl reads is judged" {
  local begin
  for begin in '-----BEGIN CERTIFICATE----- ' '-----BEGIN X509 CERTIFICATE-----' \
    '-----BEGIN TRUSTED CERTIFICATE-----'; do
    {
      cert "$IN_365_DAYS" "" good.example
      cert "$DAYS_AGO" "" expired.example | sed "s/^-----BEGIN CERTIFICATE-----\$/$begin/;s/^-----END CERTIFICATE-----\$/${begin//BEGIN/END}/"
    } >"$TEST_TMPDIR/bundle.pem"
    PATH="$TEST_TMPDIR/bin:$PATH" run "$SCRIPT" --file "$TEST_TMPDIR/bundle.pem" \
      --json-report="$TEST_TMPDIR/r.json"
    [ "$status" -eq 1 ]
    [[ $output == *"EXPIRED file $TEST_TMPDIR/bundle.pem (certificate 2 of 2: -5d, subject: CN=expired.example"* ]]
    [[ $output != *"OK   file"* ]]
  done
}

@test "cert-expiry-monitor: openssl exiting 0 having listed no certificate is exit 2, not OK" {
  cert "$IN_365_DAYS" >"$TEST_TMPDIR/c.pem"
  FAKE_CRL2PKCS7=empty PATH="$TEST_TMPDIR/bin:$PATH" run "$SCRIPT" --file "$TEST_TMPDIR/c.pem" \
    --json-report="$TEST_TMPDIR/r.json"
  [ "$status" -eq 2 ]
  [[ $output != *"OK   file"* ]]
  [[ "$(cat "$TEST_TMPDIR/r.json")" == *'"errors": 1'* ]]
}

@test "cert-expiry-monitor: certificates openssl lists without their subject lines are exit 2" {
  cert "$IN_365_DAYS" >"$TEST_TMPDIR/c.pem"
  FAKE_PKCS7=no-subjects PATH="$TEST_TMPDIR/bin:$PATH" run "$SCRIPT" --file "$TEST_TMPDIR/c.pem"
  [ "$status" -eq 2 ]
  [[ $output == *"0 subject line(s) for 1 certificate(s)"* ]]
  [[ $output != *"OK   file"* ]]
}

@test "cert-expiry-monitor: a --file named like an option reaches openssl as a path" {
  mkdir -p "$TEST_TMPDIR/work"
  cert "$IN_365_DAYS" >"$TEST_TMPDIR/work/-out"
  cd "$TEST_TMPDIR/work"
  PATH="$TEST_TMPDIR/bin:$PATH" run "$SCRIPT" --file -out
  [ "$status" -eq 0 ]
  grep -qx -- './-out' "$TEST_TMPDIR/openssl.argv"
}
