#!/usr/bin/env bash
#
# Purpose: query a name across multiple DNS resolvers and compare answers
# Tags: dns, dig, resolver, networking, health
# Deps-Required: dig
# Deps-Optional:
# OS: both
# Status: released
#
# Description:
#   For each --name, query each --resolver --runs times and report:
#
#     - Per-resolver mean / max latency (milliseconds).
#     - Whether every run and every resolver returned the same answer
#       set: the sorted set of the answer section's records of the
#       queried type, which includes those at the end of a CNAME chain
#       the resolver followed (consistency check).
#     - Any query that failed: no reply within --timeout, or a
#       response whose status is not NOERROR (SERVFAIL, NXDOMAIN,
#       REFUSED; dig exits 0 for these, so the status is read from
#       the response header).
#     - NODATA, apart from NXDOMAIN: NOERROR with no record of the
#       queried type in the answer section (RFC 2308 section 2.2), a
#       CNAME chain that ends without one included.
#
#   Designed for triage when "the site is slow / wrong": a fast way
#   to tell whether the bad answer is your local resolver, your
#   upstream, or a poisoned cache somewhere.
#
# Examples:
#   dns-health.sh --name example.com
#   dns-health.sh --name example.com --resolver 1.1.1.1 --resolver 8.8.8.8 \
#       --resolver 9.9.9.9 --type A --runs 5 --json-report=/tmp/dns.json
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

NAMES=()
RESOLVERS=()
QTYPE="A"
RUNS=3
TIMEOUT_S=3
N_QUERIES=0
N_FAILED=0
N_ERRORS=0
N_INCONSISTENT=0
N_NODATA=0
LATENCY_SUM=0
LATENCY_COUNT=0
LATENCY_MAX=0
Q_STATE=""
Q_REASON=""
Q_MS=""
Q_ANSWERS=""

# shellcheck disable=SC2317 # called by args_parse_common (lib/bash/args.sh) for --help
# shellcheck disable=SC2329 # args_parse_common calls usage for -h and --help
usage() {
  cat <<USAGE
$SCRIPT_NAME: DNS resolver health check via dig.

Usage:
  $SCRIPT_NAME --name NAME [--name NAME ...] [--resolver IP ...]
               [--type RR] [--runs N] [--timeout SEC] [OPTIONS]

Options:
  --name NAME       Repeatable. The DNS name to query.
  --resolver IP     Repeatable. Resolver IP to query (default: system).
  --type RR         RR type (default: A; common: AAAA, MX, NS, TXT, SOA).
  --runs N          Queries per (name, resolver) pair (default: 3).
  --timeout SEC     Per-query timeout, whole seconds (default: 3).

Universal options:
  -h, --help, --version, -n / --dry-run, --json-report=PATH, --log-level=LEVEL

Notes:
  - A query succeeds when the response status is NOERROR and the answer
    section holds a record of the queried type. dig exits 0 for any
    response, SERVFAIL, NXDOMAIN and REFUSED included, so the status is
    read from the response header, not from dig's exit status.
  - NODATA (NOERROR, no record of the type: RFC 2308 section 2.2) is its
    own finding, apart from NXDOMAIN; so is a CNAME chain that ends
    without a record of the type.
  - Consistent means every run of every resolver returned the same answer
    set: the sorted records of the queried type in the answer section,
    those at the end of a CNAME chain included (a CNAME to the same
    addresses agrees with the addresses). A set that changes between
    runs of one resolver is an inconsistency too.
  - Latency is dig's own 'Query time' line in milliseconds.
  - Health-check rule of thumb: cached < 5ms, uncached < 100ms.
  - Exits 1 if any query fails (no reply, a status other than NOERROR, or
    NODATA) or the answers are inconsistent; 2 if dig is missing, fails,
    or prints a response this script cannot read.
USAGE
}

# The options that take their value as the next word: args_parse_common never reads that
# value as a universal flag.
args_value_options --name --resolver --runs --timeout --type

parse_local_flags() {
  while [[ $# -gt 0 ]]; do
    case "$1" in
      --name)
        require_value "$@"
        NAMES+=("$2")
        shift 2
        ;;
      --name=*)
        NAMES+=("${1#*=}")
        shift
        ;;
      --resolver)
        require_value "$@"
        RESOLVERS+=("$2")
        shift 2
        ;;
      --resolver=*)
        RESOLVERS+=("${1#*=}")
        shift
        ;;
      --type)
        require_value "$@"
        QTYPE="$2"
        shift 2
        ;;
      --type=*)
        QTYPE="${1#*=}"
        shift
        ;;
      --runs)
        require_value "$@"
        RUNS="$2"
        shift 2
        ;;
      --runs=*)
        RUNS="${1#*=}"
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
  check_flags
}

# check_flags: refuse a value no query should be given.
check_flags() {
  local v
  require_integer --runs "$RUNS" 1
  require_integer --timeout "$TIMEOUT_S" 1
  # Base 10: both reach (( )) or a tool, where a leading zero would read as octal.
  RUNS=$((10#$RUNS)) TIMEOUT_S=$((10#$TIMEOUT_S))
  [[ $QTYPE =~ ^[A-Za-z][A-Za-z0-9]*$ ]] || die "option --type: \"$QTYPE\" is not a record type"
  for v in "${NAMES[@]+"${NAMES[@]}"}" "${RESOLVERS[@]+"${RESOLVERS[@]}"}"; do
    [[ -n $v && $v != *[[:space:][:cntrl:]]* ]] ||
      die "a --name or --resolver is empty or holds whitespace: $(printf '%q' "$v")"
  done
}

# parse_response OUTPUT: read dig's +comments +answer +stats output into Q_*. The header
# line reads ";; ->>HEADER<<- opcode: QUERY, status: NOERROR, id: 4242"; an answer line is
# "owner TTL class type rdata". RFC 2308 section 2.2: "NODATA is indicated by an answer
# with the RCODE set to NOERROR and no relevant answers in the answer section."
parse_response() {
  local line status="" rdata
  local -a fields records=() cnames=()
  Q_MS=""
  while IFS= read -r line; do
    case "$line" in
      *'->>HEADER<<-'*'status: '*)
        status="${line#*status: }"
        status="${status%%,*}"
        ;;
      ';; Query time: '*)
        Q_MS="${line#;; Query time: }"
        Q_MS="${Q_MS%% *}"
        ;;
      ';'* | '') ;;
      *)
        read -r -a fields <<<"$line"
        ((${#fields[@]} >= 5)) || continue
        rdata="${fields[*]:4}"
        if [[ ${fields[3]^^} == "${QTYPE^^}" ]]; then
          records+=("$rdata")
        elif [[ ${fields[3]^^} == CNAME ]]; then
          cnames+=("${fields[0]} -> $rdata")
        fi
        ;;
    esac
  done <<<"$1"
  if [[ -z $status ]]; then
    Q_STATE=error Q_REASON="no response status in dig's output"
  elif [[ $status != NOERROR ]]; then
    Q_STATE=fail Q_REASON="status $status"
  elif ! is_integer "$Q_MS"; then
    Q_STATE=error Q_REASON="no query time in dig's output"
  elif ((${#records[@]} == 0 && ${#cnames[@]} > 0)); then
    Q_STATE=nodata Q_REASON="NODATA: the CNAME chain ${cnames[*]} ends with no ${QTYPE^^} record"
  elif ((${#records[@]} == 0)); then
    Q_STATE=nodata Q_REASON="NODATA: NOERROR with no ${QTYPE^^} record in the answer section"
  else
    Q_STATE=ok Q_REASON=""
    Q_ANSWERS="$(printf '%s\n' "${records[@]}" | LC_ALL=C sort -u)"
    Q_ANSWERS="${Q_ANSWERS//$'\n'/,}"
  fi
}

# query NAME RESOLVER: one dig query, its outcome in Q_STATE (ok|fail|error), Q_REASON,
# Q_MS and Q_ANSWERS. dig(1) RETURN CODES: "0 DNS response received, including NXDOMAIN
# status", "1 Usage error", "8 Couldn't open batch file", "9 No reply from server",
# "10 Internal error". -q: "This is useful to distinguish the name from other arguments."
query() {
  local name="$1" resolver="$2" out rc=0
  local -a args=()
  [[ -z $resolver ]] || args+=("@$resolver")
  args+=(+timeout="$TIMEOUT_S" +tries=1 +noall +comments +answer +stats -t "$QTYPE" -q "$name")
  out="$(dig "${args[@]}" 2>&1)" || rc=$?
  case "$rc" in
    0) parse_response "$out" ;;
    9) Q_STATE=fail Q_REASON="no reply: ${out##*$'\n'}" ;;
    *) Q_STATE=error Q_REASON="dig exited $rc: ${out##*$'\n'}" ;;
  esac
}

# check_resolver NAME RESOLVER: RUNS queries; log the result and set PAIR_ANSWERS to the
# answer set, or nothing when no query was answered. Answer sets that differ between runs
# are an inconsistency.
check_resolver() {
  local name="$1" resolver="$2" shown="@${2:-system}" i sum=0 max=0 answered=0 differ=0
  PAIR_ANSWERS=""
  for ((i = 0; i < RUNS; i++)); do
    query "$name" "$resolver"
    N_QUERIES=$((N_QUERIES + 1))
    case "$Q_STATE" in
      ok)
        answered=$((answered + 1))
        sum=$((sum + Q_MS))
        ((Q_MS <= max)) || max="$Q_MS"
        if [[ -n $PAIR_ANSWERS && $Q_ANSWERS != "$PAIR_ANSWERS" ]]; then
          differ=1
          warn "DIFFER $shown $name between runs: $PAIR_ANSWERS, then $Q_ANSWERS"
        fi
        PAIR_ANSWERS="$Q_ANSWERS"
        ;;
      nodata)
        N_NODATA=$((N_NODATA + 1))
        warn "NODATA $shown $name ($Q_REASON)"
        report_add_error "$shown $name: $Q_REASON"
        ;;
      fail)
        N_FAILED=$((N_FAILED + 1))
        warn "FAIL $shown $name ($Q_REASON)"
        report_add_error "$shown $name: $Q_REASON"
        ;;
      *)
        N_ERRORS=$((N_ERRORS + 1))
        warn "ERROR $shown $name: $Q_REASON"
        report_add_error "$shown $name: $Q_REASON"
        ;;
    esac
  done
  if ((differ)); then
    N_INCONSISTENT=$((N_INCONSISTENT + 1))
    report_add_error "answers for $name at $shown differ between runs"
  fi
  ((answered > 0)) || return 0
  # The mean is over the queries that answered; a failed query has no latency.
  note "$name $shown  mean=$((sum / answered))ms max=${max}ms  -> $PAIR_ANSWERS"
  LATENCY_SUM=$((LATENCY_SUM + sum))
  LATENCY_COUNT=$((LATENCY_COUNT + answered))
  ((max <= LATENCY_MAX)) || LATENCY_MAX="$max"
}

# check_name NAME: query every resolver, then compare the answers of those that answered.
check_name() {
  local name="$1" resolver first="" mismatch=0 r
  local -A answers=()
  for resolver in "${RESOLVERS[@]}"; do
    check_resolver "$name" "$resolver"
    [[ -z $PAIR_ANSWERS ]] || answers["@${resolver:-system}"]="$PAIR_ANSWERS"
  done
  for r in "${!answers[@]}"; do
    if [[ -z $first ]]; then
      first="${answers[$r]}"
    elif [[ ${answers[$r]} != "$first" ]]; then
      mismatch=1
    fi
  done
  ((mismatch == 1)) || return 0
  N_INCONSISTENT=$((N_INCONSISTENT + 1))
  warn "DISAGREE $name across resolvers"
  for r in "${!answers[@]}"; do
    warn "  $r -> ${answers[$r]}"
  done
  report_add_error "answer mismatch for $name across resolvers"
}

main() {
  args_parse_common "$@"
  parse_local_flags "${ARGS_REMAINING[@]+"${ARGS_REMAINING[@]}"}"

  trap_init
  log_init "$SCRIPT_NAME"
  report_init "$SCRIPT_NAME" "networking"
  report_set_param qtype "$QTYPE"
  report_set_param runs "$RUNS"
  report_set_param timeout "$TIMEOUT_S"
  report_set_param dry_run "$DRY_RUN"

  dry_run_banner

  ((${#NAMES[@]} > 0)) || fail "at least one --name is required"

  # Default to system resolver if none given.
  if ((${#RESOLVERS[@]} == 0)); then
    RESOLVERS=("")
  fi
  report_set_param name_count "${#NAMES[@]}"
  report_set_param resolver_count "${#RESOLVERS[@]}"

  local n r
  if would_run; then
    for n in "${NAMES[@]}"; do
      for r in "${RESOLVERS[@]}"; do
        note "DRY-RUN: would dig @${r:-system} $n $QTYPE x $RUNS"
      done
    done
    report_finalize "dry-run" 0
    [[ -z $JSON_REPORT_PATH ]] || report_emit "$JSON_REPORT_PATH"
    exit 0
  fi

  have dig || fail "dig is not installed: install your distro's bind-utils / dnsutils package"

  for n in "${NAMES[@]}"; do
    check_name "$n"
  done

  report_set_count queries "$N_QUERIES"
  report_set_count failed "$N_FAILED"
  report_set_count errors "$N_ERRORS"
  report_set_count inconsistencies "$N_INCONSISTENT"
  report_set_count nodata "$N_NODATA"
  if ((LATENCY_COUNT > 0)); then
    report_set_count latency_avg_ms "$((LATENCY_SUM / LATENCY_COUNT))"
    report_set_count latency_max_ms "$LATENCY_MAX"
  fi

  local rc=0 status="success"
  if ((N_ERRORS > 0)); then
    rc=2
  elif ((N_FAILED > 0 || N_NODATA > 0 || N_INCONSISTENT > 0)); then
    rc=1
  fi
  ((rc == 0)) || status="failure"
  report_finalize "$status" "$rc"
  if [[ -n $JSON_REPORT_PATH ]]; then
    report_emit "$JSON_REPORT_PATH"
    note "wrote report to $JSON_REPORT_PATH"
  fi
  note "summary: $N_QUERIES queries, $N_FAILED failed, $N_NODATA NODATA, $N_ERRORS could not be read, $N_INCONSISTENT inconsistencies"
  exit "$rc"
}

main "$@"
