#!/usr/bin/env bash
#
# Purpose: probe TLS endpoints + local cert files for expiry
# Tags: tls, ssl, certificate, expiry, monitoring, security
# Deps-Required: openssl
# Deps-Optional: timeout gtimeout
# OS: both
# Status: held
# Held-Reason: a certificate inside a PKCS#7 block is not judged when the bundle also holds a plain certificate.
#
# Description:
#   Probes TLS-enabled `host:port` endpoints AND/OR local cert files
#   and reports days-to-expiry. Exits 1 if any certificate is expired
#   or within --warn-days of expiry, or any endpoint does not answer.
#
#   The CA/Browser Forum sets the maximum lifetime of publicly trusted
#   certificates, and shorter lifetimes mean more frequent renewals, so
#   automated monitoring matters.
#
#   Every certificate is judged: each one a server sends (openssl
#   s_client -showcerts), the leaf and every intermediate, and each one
#   a local PEM file holds. openssl itself lists them (crl2pkcs7, then
#   pkcs7 -print_certs, both in OpenSSL and LibreSSL), so every block
#   its PEM reader accepts is judged; a source in which it finds none,
#   or a listing it prints without a subject line for each, is exit 2. A certificate that has expired, or whose
#   notBefore is still in the future, is a finding naming which one
#   ("certificate 2 of 3"), its subject and its issuer; so is one
#   within --warn-days of expiry. Signatures and trust are not
#   verified. For each target it logs the fewest days remaining across
#   its certificates. The JSON report counts the ok, warned, expired,
#   not-yet-valid, unreachable, invalid and failed (errors) targets and
#   the fewest days remaining.
#
#   A target is host:port, host (port 443) or [IPv6-address]:port. A
#   target that is not a usable host name or address with a port from
#   1 to 65535 is refused before any probe runs: it is reported, the
#   other targets are still checked, and the run exits 2. A host is
#   letters, digits, '.', '-' and '_' (or an address), so no target
#   reaches openssl as an option or as shell text. The TLS SNI name is
#   the host, except for an address, where RFC 6066 permits none.
#
#   Each endpoint is probed under timeout(1) (gtimeout where coreutils
#   installs it under that name); without either, endpoints are not
#   probed and the run exits 2, while files are still checked.
#
# Examples:
#   cert-expiry-monitor.sh --target example.com:443
#   cert-expiry-monitor.sh --target example.com --target '[2001:db8::1]:8443'
#   cert-expiry-monitor.sh --targets-file endpoints.txt --warn-days 21
#   cert-expiry-monitor.sh --file /etc/ssl/certs/myapp.crt
#
set -Eeuo pipefail

# The script's own directory and name by parameter expansion: no command runs before the
# library loads, so a system without coreutils on PATH meets the library's own message.
SCRIPT_DIR=.
[[ ${BASH_SOURCE[0]} != */* ]] || SCRIPT_DIR="${BASH_SOURCE[0]%/*}/"
[[ $SCRIPT_DIR == /* ]] || SCRIPT_DIR="./$SCRIPT_DIR"
SCRIPT_DIR="$(cd -- "$SCRIPT_DIR" && pwd)"
SCRIPT_NAME="${0##*/}"
SCRIPT_NAME="${SCRIPT_NAME%.sh}"

LIB_BASH="${UTILIFEX_LIB_BASH:-}"
if [[ -z $LIB_BASH ]]; then
  d="$SCRIPT_DIR"
  while [[ -n $d && $d != "/" ]]; do
    if [[ -d "$d/lib/bash" ]]; then
      LIB_BASH="$d/lib/bash"
      break
    fi
    d="${d%/*}"
  done
fi
[[ -d $LIB_BASH ]] || {
  printf '[ERROR] cannot locate lib/bash/; set UTILIFEX_LIB_BASH\n' >&2
  exit 2
}

# shellcheck source=/dev/null
. "$LIB_BASH/portable.sh"
# shellcheck source=/dev/null
. "$LIB_BASH/log.sh"
# shellcheck source=/dev/null
. "$LIB_BASH/traps.sh"
# shellcheck source=/dev/null
. "$LIB_BASH/dryrun.sh"
# shellcheck source=/dev/null
. "$LIB_BASH/json.sh"
# shellcheck source=/dev/null
. "$LIB_BASH/args.sh"
# shellcheck source=/dev/null
. "$LIB_BASH/targets.sh"

readonly DEFAULT_PORT=443

TARGETS=()
TARGETS_FILE=""
FILES=()
WARN_DAYS=30
TIMEOUT_S=10
HOSTS=()
PORTS=()
TIMEOUT_CMD=""
WORK=""
NOW_EPOCH=0
N_OK=0
N_WARNED=0
N_EXPIRED=0
N_NOT_YET=0
N_CERTS=0
N_DOWN=0
N_ERRORS=0
N_INVALID=0
MIN_DAYS=""

# shellcheck disable=SC2317 # called by args_parse_common (lib/bash/args.sh) for --help
# shellcheck disable=SC2329 # args_parse_common calls usage for -h and --help
usage() {
  cat <<USAGE
$SCRIPT_NAME: TLS endpoint + local-file expiry monitor.

Usage:
  $SCRIPT_NAME (--target HOST[:PORT] | --targets-file PATH | --file PATH) ...
                [--warn-days N] [--timeout SEC] [OPTIONS]

Options:
  --target HOST[:PORT]  Repeatable. Probe an endpoint via openssl s_client; the port
                        defaults to 443; an IPv6 address goes in brackets.
  --targets-file PATH   File with one target per line; '#' comments and blank lines
                        are skipped, surrounding spaces are trimmed.
  --file PATH           Repeatable. Local cert file (PEM); every certificate in it.
  --warn-days N         Warn if any cert is within N days of expiry (default: 30).
  --timeout SEC         Per-endpoint timeout, whole seconds (default: 10).

Universal options:
  -h, --help, --version, -n / --dry-run, --json-report=PATH, --log-level=LEVEL

Exit status:
  0  every certificate has more than --warn-days left and is already valid
  1  a certificate (leaf or intermediate) is expired, not yet valid or within
     --warn-days, or an endpoint did not answer
  2  a target was invalid, a file could not be read as a certificate, or a probe or
     a date conversion could not be done

Notes:
  - Uses openssl s_client -showcerts + openssl x509 under timeout(1); every
    certificate the server sends is judged, in the order it sends them.
  - openssl lists the certificates of a reply or a file (crl2pkcs7 -nocrl
    -certfile, then pkcs7 -print_certs): each one its PEM reader accepts is
    judged, and a source in which it finds none is exit 2.
  - For a certificate with a 200-day lifetime, a 30-day warning leaves
    30 of its 200 days to act.
USAGE
}

# The options that take their value as the next word: args_parse_common never reads that
# value as a universal flag.
args_value_options --file --target --targets-file --timeout --warn-days

parse_local_flags() {
  while [[ $# -gt 0 ]]; do
    case "$1" in
      --target)
        require_value "$@"
        TARGETS+=("$2")
        shift 2
        ;;
      --target=*)
        TARGETS+=("${1#*=}")
        shift
        ;;
      --targets-file)
        require_value "$@"
        TARGETS_FILE="$2"
        shift 2
        ;;
      --targets-file=*)
        TARGETS_FILE="${1#*=}"
        shift
        ;;
      --file)
        require_value "$@"
        FILES+=("$2")
        shift 2
        ;;
      --file=*)
        FILES+=("${1#*=}")
        shift
        ;;
      --warn-days)
        require_value "$@"
        WARN_DAYS="$2"
        shift 2
        ;;
      --warn-days=*)
        WARN_DAYS="${1#*=}"
        shift
        ;;
      --timeout)
        require_value "$@"
        TIMEOUT_S="$2"
        shift 2
        ;;
      --timeout=*)
        TIMEOUT_S="${1#*=}"
        shift
        ;;
      *) die "unknown argument: $1" ;;
    esac
  done
  require_integer --warn-days "$WARN_DAYS"
  require_integer --timeout "$TIMEOUT_S" 1
  # Base 10: both reach (( )) or a tool, where a leading zero would read as octal.
  WARN_DAYS=$((10#$WARN_DAYS)) TIMEOUT_S=$((10#$TIMEOUT_S))
}

# read_targets_file: append the file's targets to TARGETS.
read_targets_file() {
  [[ -f $TARGETS_FILE && -r $TARGETS_FILE ]] ||
    fail "targets file not found or not readable: $TARGETS_FILE"
  local line stripped
  while IFS= read -r line || [[ -n $line ]]; do
    stripped="${line#"${line%%[![:space:]]*}"}"
    stripped="${stripped%"${stripped##*[![:space:]]}"}"
    [[ -z $stripped || $stripped == \#* ]] && continue
    TARGETS+=("$stripped")
  done <"$TARGETS_FILE"
}

# check_targets: split TARGETS into HOSTS and PORTS; report and count each one refused.
check_targets() {
  local t shown
  for t in "${TARGETS[@]+"${TARGETS[@]}"}"; do
    if parse_host_port "$t" "$DEFAULT_PORT"; then
      HOSTS+=("$TARGET_HOST")
      PORTS+=("$TARGET_PORT")
    else
      N_INVALID=$((N_INVALID + 1))
      printf -v shown '%q' "$t"
      record_error "invalid target: $shown"
    fi
  done
}

# address HOST PORT: the target as openssl's -connect and a user write it.
address() {
  if [[ $1 == *:* ]]; then
    printf '[%s]:%s' "$1" "$2"
  else
    printf '%s:%s' "$1" "$2"
  fi
}

# check_error KIND LABEL REASON: a check that could not be done (status 2).
check_error() {
  N_ERRORS=$((N_ERRORS + 1))
  warn "ERROR $1 $2: $3"
  report_add_error "$1:$2 $3"
}

# record_down KIND LABEL REASON: an endpoint that did not answer (status 1).
record_down() {
  N_DOWN=$((N_DOWN + 1))
  warn "UNREACHABLE $1 $2: $3"
  report_add_error "$1:$2 unreachable: $3"
}

# last_line FILE: the last non-empty line of FILE, or "no message".
last_line() {
  local line last=""
  if [[ -f $1 ]]; then
    while IFS= read -r line || [[ -n $line ]]; do
      [[ -z $line ]] || last="$line"
    done <"$1"
  fi
  printf '%s' "${last:-no message}"
}

# to_epoch DATE: seconds since the epoch for openssl's "Dec  1 12:00:00 2027 GMT", with
# GNU date -d on Linux and BSD date -j -f elsewhere. The branch comes from os_kind: BSD
# date's -d sets the kernel's DST value, so trying GNU's form first can answer the time now.
# Prints nothing when the date cannot be converted.
to_epoch() {
  local value="" rc=0 os
  os="$(os_kind)"
  case "$os" in
    darwin | bsd) value="$(date -j -u -f '%b %d %T %Y %Z' "$1" +%s)" || rc=$? ;;
    *) value="$(date -u -d "$1" +%s)" || rc=$? ;;
  esac
  if ((rc == 0)) && [[ $value =~ ^-?[0-9]+$ ]]; then
    printf '%s' "$value"
  fi
}

# days_left EPOCH: whole days from now to EPOCH, rounded down: bash division truncates
# toward zero, which would show a certificate that expired hours ago as 0 days remaining.
days_left() {
  local seconds=$(($1 - NOW_EPOCH)) days
  days=$((seconds / 86400))
  if ((seconds < 0 && seconds % 86400 != 0)); then
    days=$((days - 1))
  fi
  printf '%s' "$days"
}

# LIST_ERROR: why list_certificates could not list the certificates of its SOURCE, else empty.
LIST_ERROR=""

# list_certificates SOURCE: have openssl enumerate the certificates SOURCE holds, write each
# to $WORK/cert.1, $WORK/cert.2 ... and set N_CERTS; on failure set LIST_ERROR. The PEM text is
# never split here: `openssl crl2pkcs7 -nocrl -certfile` reads every certificate in the file
# the way openssl's PEM reader does (a BEGIN line with trailing spaces, "X509 CERTIFICATE" and
# "TRUSTED CERTIFICATE" included; measured with OpenSSL 3.6.4 and 3.0.13), skipping the text
# around them (an s_client transcript), and `openssl pkcs7 -print_certs` writes them back out
# in its own form, each "preceded by their subject and issuer names" (LibreSSL's openssl(1),
# which has both commands and no storeutl; OpenSSL's storeutl -certs exits 1 on an s_client
# transcript and on a file holding a key). Only that output is split, and the count of its
# subject lines must equal the count of its certificates: a listing openssl printed without
# them, or with none at all, is one this script could not read.
list_certificates() {
  local src line rc=0 inside=0 n_subjects=0
  N_CERTS=0
  LIST_ERROR=""
  rm -f -- "$WORK"/cert.*
  path_operand src "$1"
  openssl crl2pkcs7 -nocrl -certfile "$src" -out "$WORK/chain.p7" </dev/null \
    2>"$WORK/list.err" || rc=$?
  ((rc != 0)) || openssl pkcs7 -print_certs -in "$WORK/chain.p7" -out "$WORK/chain.pem" \
    </dev/null 2>"$WORK/list.err" || rc=$?
  if ((rc != 0)); then
    LIST_ERROR="openssl could not list its certificates (status $rc): $(last_line "$WORK/list.err")"
    return 0
  fi
  while IFS= read -r line || [[ -n $line ]]; do
    if ((inside == 0)); then
      case "$line" in
        subject=*) n_subjects=$((n_subjects + 1)) ;;
        '-----BEGIN CERTIFICATE-----')
          inside=1
          N_CERTS=$((N_CERTS + 1))
          ;;
      esac
    fi
    ((inside == 0)) || printf '%s\n' "$line" >>"$WORK/cert.$N_CERTS"
    [[ $line != '-----END CERTIFICATE-----' ]] || inside=0
  done <"$WORK/chain.pem"
  if ((N_CERTS == 0)); then
    LIST_ERROR="openssl found no certificate in it"
  elif ((n_subjects != N_CERTS)); then
    LIST_ERROR="openssl listed $n_subjects subject line(s) for $N_CERTS certificate(s)"
  fi
}

# CERT_DAYS, CERT_STATE: what judge_certificate found; CERT_STATE is ok, warned, expired,
# not-yet-valid or error.
CERT_DAYS=""
CERT_STATE=""

# judge_certificate KIND LABEL WHICH FILE: read one certificate with openssl x509, which
# prints "notBefore=", "notAfter=", "subject=" and "issuer=" lines, and exits 1 with "Could
# not find certificate" for input that holds none; log a finding and set CERT_STATE.
judge_certificate() {
  local kind="$1" label="$2" which="$3" out line rc=0 reason
  local not_before="" not_after="" subject="-" issuer="-" start_epoch end_epoch
  CERT_STATE=error
  CERT_DAYS=""
  out="$(openssl x509 -noout -startdate -enddate -subject -issuer <"$4" 2>"$WORK/x509.err")" ||
    rc=$?
  if ((rc != 0)); then
    reason="$(last_line "$WORK/x509.err")"
    check_error "$kind" "$label" "${which}openssl x509 read no certificate: $reason"
    return 0
  fi
  while IFS= read -r line; do
    case "$line" in
      notBefore=*) not_before="${line#notBefore=}" ;;
      notAfter=*) not_after="${line#notAfter=}" ;;
      subject=*) subject="${line#subject=}" ;;
      issuer=*) issuer="${line#issuer=}" ;;
    esac
  done <<<"$out"
  if [[ -z $not_after || -z $not_before ]]; then
    check_error "$kind" "$label" "${which}openssl x509 printed no notBefore or notAfter date"
    return 0
  fi
  start_epoch="$(to_epoch "$not_before")"
  end_epoch="$(to_epoch "$not_after")"
  if [[ -z $start_epoch || -z $end_epoch ]]; then
    check_error "$kind" "$label" "${which}could not convert the dates \"$not_before\" and \"$not_after\""
    return 0
  fi
  subject="${subject# }" issuer="${issuer# }"
  CERT_DAYS="$(days_left "$end_epoch")"
  if ((start_epoch > NOW_EPOCH)); then
    CERT_STATE=not-yet-valid
    warn "NOT YET VALID $kind $label (${which}valid from $not_before, subject: $subject, issuer: $issuer)"
    report_add_error "$kind:$label ${which}not valid until $not_before"
  elif ((CERT_DAYS < 0)); then
    CERT_STATE=expired
    warn "EXPIRED $kind $label (${which}${CERT_DAYS}d, subject: $subject, issuer: $issuer)"
    report_add_error "$kind:$label ${which}expired $((-CERT_DAYS)) day(s) ago"
  elif ((CERT_DAYS < WARN_DAYS)); then
    CERT_STATE=warned
    warn "WARN $kind $label (${which}${CERT_DAYS}d remaining, subject: $subject, issuer: $issuer)"
    report_add_warning "$kind:$label ${which}expires in ${CERT_DAYS}d (threshold ${WARN_DAYS})"
  else
    CERT_STATE=ok
  fi
}

# inspect KIND LABEL SOURCE: judge every certificate in the file SOURCE and count the
# target by the worst of them: error, then expired or not yet valid, then warned.
inspect() {
  local kind="$1" label="$2" i which="" worst=ok min=""
  list_certificates "$3"
  if [[ -n $LIST_ERROR ]]; then
    check_error "$kind" "$label" "$LIST_ERROR"
    return 0
  fi
  for ((i = 1; i <= N_CERTS; i++)); do
    ((N_CERTS == 1)) || which="certificate $i of $N_CERTS: "
    judge_certificate "$kind" "$label" "$which" "$WORK/cert.$i"
    if [[ -n $CERT_DAYS ]] && { [[ -z $min ]] || ((CERT_DAYS < min)); }; then
      min="$CERT_DAYS"
    fi
    case "$worst:$CERT_STATE" in
      error:* | *:ok) ;;
      *:error) worst=error ;;
      expired:* | not-yet-valid:*) ;;
      *:expired | *:not-yet-valid) worst="$CERT_STATE" ;;
      *:warned) worst=warned ;;
    esac
  done
  if [[ -n $min ]] && { [[ -z $MIN_DAYS ]] || ((min < MIN_DAYS)); }; then
    MIN_DAYS="$min"
  fi
  case "$worst" in
    ok)
      N_OK=$((N_OK + 1))
      note "OK   $kind $label (${min}d remaining)"
      ;;
    warned) N_WARNED=$((N_WARNED + 1)) ;;
    expired) N_EXPIRED=$((N_EXPIRED + 1)) ;;
    not-yet-valid) N_NOT_YET=$((N_NOT_YET + 1)) ;;
    *) ;;
  esac
}

# check_file PATH: inspect a local certificate file.
check_file() {
  if [[ ! -f $1 || ! -r $1 ]]; then
    check_error file "$1" "not a readable file"
    return 0
  fi
  inspect file "$1" "$1"
}

# check_endpoint HOST PORT: fetch the server's certificate and inspect it. timeout(1)
# documents 124 "if COMMAND times out", 125 "if the timeout command itself fails", 126
# and 127 for a COMMAND it cannot invoke or find, and COMMAND's status otherwise;
# openssl s_client exits 1 when it cannot connect or complete the handshake.
check_endpoint() {
  local host="$1" port="$2" label rc=0 reason
  local -a sni=()
  label="$(address "$host" "$port")"
  if [[ -z $TIMEOUT_CMD ]]; then
    check_error remote "$label" "not probed: timeout(1) is not installed"
    return 0
  fi
  # RFC 6066 section 3: literal IPv4 and IPv6 addresses are not permitted as a HostName.
  [[ $host =~ ^[0-9.]+$ || $host == *:* ]] || sni=(-servername "$host")
  "$TIMEOUT_CMD" "$TIMEOUT_S" openssl s_client -showcerts -connect "$label" "${sni[@]+"${sni[@]}"}" \
    </dev/null >"$WORK/reply" 2>"$WORK/reply.err" || rc=$?
  case "$rc" in
    0) inspect remote "$label" "$WORK/reply" ;;
    124) record_down remote "$label" "timed out after ${TIMEOUT_S}s" ;;
    1)
      reason="$(last_line "$WORK/reply.err")"
      record_down remote "$label" "no TLS handshake: $reason"
      ;;
    125 | 126 | 127) check_error remote "$label" "timeout(1) could not run openssl (status $rc)" ;;
    *) check_error remote "$label" "openssl s_client ended with status $rc" ;;
  esac
}

# choose_timeout: set TIMEOUT_CMD, or warn that endpoints cannot be probed.
choose_timeout() {
  # shellcheck disable=SC2310 # timeout_command's status is read: 1 is neither tool installed
  if ! TIMEOUT_CMD="$(timeout_command)"; then
    TIMEOUT_CMD=""
    warn "timeout(1) is not installed (nor gtimeout): endpoints are not probed without a bound"
  fi
}

# dry_run_list: name what a run would check.
dry_run_list() {
  local i f shown
  for i in "${!HOSTS[@]}"; do
    shown="$(address "${HOSTS[i]}" "${PORTS[i]}")"
    note "DRY-RUN: would probe $shown"
  done
  for f in "${FILES[@]+"${FILES[@]}"}"; do
    note "DRY-RUN: would read $f"
  done
}

# finish: write the counts and the report, and exit with the run's status.
finish() {
  report_set_count ok "$N_OK"
  report_set_count warned "$N_WARNED"
  report_set_count expired "$N_EXPIRED"
  report_set_count not_yet_valid "$N_NOT_YET"
  report_set_count unreachable "$N_DOWN"
  report_set_count errors "$N_ERRORS"
  report_set_count invalid "$N_INVALID"
  [[ -z $MIN_DAYS ]] || report_set_count min_days_remaining "$MIN_DAYS"
  local rc=0 status="success"
  if ((N_ERRORS > 0 || N_INVALID > 0)); then
    rc=2
  elif ((N_EXPIRED > 0 || N_NOT_YET > 0 || N_WARNED > 0 || N_DOWN > 0)); then
    rc=1
  fi
  ((rc == 0)) || status="failure"
  report_finalize "$status" "$rc"
  if [[ -n $JSON_REPORT_PATH ]]; then
    report_emit "$JSON_REPORT_PATH"
    note "wrote report to $JSON_REPORT_PATH"
  fi
  note "summary: ok=$N_OK warned=$N_WARNED expired=$N_EXPIRED not-yet-valid=$N_NOT_YET unreachable=$N_DOWN" \
    "errors=$N_ERRORS invalid=$N_INVALID"
  exit "$rc"
}

main() {
  args_parse_common "$@"
  parse_local_flags "${ARGS_REMAINING[@]+"${ARGS_REMAINING[@]}"}"

  trap_init
  log_init "$SCRIPT_NAME"
  report_init "$SCRIPT_NAME" "security"
  report_set_param warn_days "$WARN_DAYS"
  report_set_param timeout "$TIMEOUT_S"
  report_set_param dry_run "$DRY_RUN"

  dry_run_banner

  [[ -z $TARGETS_FILE ]] || read_targets_file
  ((${#TARGETS[@]} + ${#FILES[@]} > 0)) ||
    fail "no targets (pass --target / --targets-file / --file)"
  check_targets
  report_set_param target_count "${#TARGETS[@]}"
  report_set_param file_count "${#FILES[@]}"
  report_set_count probed "$((${#HOSTS[@]} + ${#FILES[@]}))"

  if would_run; then
    dry_run_list
    ((N_INVALID == 0)) || finish
    report_finalize "dry-run" 0
    [[ -z $JSON_REPORT_PATH ]] || report_emit "$JSON_REPORT_PATH"
    exit 0
  fi

  have openssl || fail "openssl is not installed"
  ((${#HOSTS[@]} == 0)) || choose_timeout
  NOW_EPOCH="$(now_epoch)"
  WORK="$(mktemp -d)"
  local i f
  cleanup_push rm -rf -- "$WORK"

  for i in "${!HOSTS[@]}"; do
    check_endpoint "${HOSTS[i]}" "${PORTS[i]}"
  done
  for f in "${FILES[@]+"${FILES[@]}"}"; do
    check_file "$f"
  done
  finish
}

main "$@"
