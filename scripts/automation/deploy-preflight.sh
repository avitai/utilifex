#!/usr/bin/env bash
#
# Purpose: gate a deploy by checking host fitness against a line-based spec
# Tags: deploy, preflight, automation, validation
# Deps-Required:
# Deps-Optional: df ss netstat vm_stat
# OS: both
# Status: held
# Held-Reason: `cmd NAME` passes for a file on PATH that is not executable.
#
# Description:
#   Runs a deploy preflight against the local host and emits a
#   schema-v1 JSON report. Validates:
#
#     - Free disk space at one or more paths (>= MB threshold), from df -Pk.
#     - Available memory (>= MB threshold): MemAvailable from /proc/meminfo
#       on Linux; free + inactive pages from vm_stat on macOS, at the page
#       size vm_stat reports.
#     - Required commands exist on $PATH.
#     - Required directories exist and are writable.
#     - Required ports are open OR closed (caller's choice): ss -ltn (or
#       netstat -ltn) on Linux, LISTEN lines of netstat -an -p tcp on macOS.
#
#   The whole spec is validated before any check runs; an invalid line is
#   status 2 and nothing is checked. Exit 0 when every check passed, 1 when
#   a check failed, 2 when the spec is invalid or a check could not be run
#   (df, ss/netstat or vm_stat missing or failing).
#
#   Spec format (preflight.spec, line-based, simple to author by hand):
#
#     # Deploy preflight spec
#     disk    /var/lib/myapp        2048
#     disk    /tmp                  500
#     mem                            1024
#     cmd     docker
#     cmd     systemctl
#     dir     /var/lib/myapp        writable
#     port    open                  443
#     port    closed                25
#
#   Fields are separated by whitespace, so a path may not contain any.
#
# Examples:
#   deploy-preflight.sh --spec preflight.spec
#   deploy-preflight.sh --spec preflight.spec --json-report=/tmp/pf.json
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

SPEC_PATH=""

usage() {
  cat <<USAGE
$SCRIPT_NAME: gate a deploy by checking host fitness.

Usage:
  $SCRIPT_NAME --spec PATH [OPTIONS]

Options:
  --spec PATH           Path to the preflight spec file (required).

Universal options:
  -h, --help, --version, -n / --dry-run, --json-report=PATH, --log-level=LEVEL

Spec syntax (one check per line; '#' starts a comment; fields split on whitespace):
  disk PATH MEGABYTES        free space at PATH must be >= MEGABYTES
  mem MEGABYTES              available RAM must be >= MEGABYTES
  cmd NAME                   an executable file NAME must be on \$PATH (a shell
                             builtin or function does not count)
  dir PATH writable          directory must exist and be writable
  port (open|closed) NUMBER  a TCP listener on that port must exist / must not;
                             a socket listing without its column header (ss,
                             netstat) is "could not be checked", exit 2

Exit status: 0 every check passed, 1 a check failed, 2 the spec is invalid or a
check could not be run.
USAGE
}

# The options that take their value as the next word: args_parse_common never reads that
# value as a universal flag.
args_value_options --spec

parse_local_flags() {
  while [[ $# -gt 0 ]]; do
    case "$1" in
      --spec)
        require_value "$@"
        SPEC_PATH="$2"
        shift 2
        ;;
      --spec=*)
        SPEC_PATH="${1#*=}"
        shift
        ;;
      *) die "unknown argument: $1" ;;
    esac
  done
}

PASSED=0
FAILED=0
UNCHECKED=0
# The validated spec, one entry per check.
CHECKS=()

_pass() {
  PASSED=$((PASSED + 1))
  note "PASS $*"
}

# _fail MESSAGE: the check ran and the host does not meet it.
_fail() {
  FAILED=$((FAILED + 1))
  warn "FAIL $*"
  report_add_error "$*"
}

# _unchecked MESSAGE: the check could not be run; the run ends with status 2.
_unchecked() {
  UNCHECKED=$((UNCHECKED + 1))
  warn "NOT CHECKED $*"
  report_add_error "not checked: $*"
}

# --- spec validation -----------------------------------------------------

# spec_error KIND A B EXTRA: why the line is invalid, or nothing when it is valid.
spec_error() {
  local kind="$1" a="$2" b="$3" extra="$4"
  [[ -z $extra ]] || {
    printf 'too many fields'
    return
  }
  case "$kind" in
    disk)
      if [[ -z $a ]]; then
        printf 'disk: a path is required'
      elif ! is_integer "$b"; then
        printf "disk: threshold must be a whole number of megabytes, got '%s' for %s" "$b" "$a"
      fi
      ;;
    mem)
      if [[ -n $b ]]; then
        printf 'too many fields'
      elif ! is_integer "$a"; then
        printf "mem: threshold must be a whole number of megabytes, got '%s'" "$a"
      fi
      ;;
    cmd) [[ -n $a && -z $b ]] || printf 'cmd: exactly one command name is required' ;;
    dir) [[ -n $a && $b == writable ]] || printf "dir: expected 'dir PATH writable'" ;;
    port)
      if [[ $a != open && $a != closed ]]; then
        printf "port: unknown mode '%s' (expected 'open' or 'closed')" "$a"
      elif ! is_integer "$b" || ((10#$b < 1 || 10#$b > 65535)); then
        printf "port: port must be a number from 1 to 65535, got '%s'" "$b"
      fi
      ;;
    *) printf "spec: unknown check type '%s'" "$kind" ;;
  esac
}

# load_spec: read every line of the spec into CHECKS; end the run when any is invalid.
load_spec() {
  local line lineno=0 kind a b extra why invalid=0
  while IFS= read -r line || [[ -n $line ]]; do
    lineno=$((lineno + 1))
    kind="" a="" b="" extra=""
    read -r kind a b extra <<<"$line"
    [[ -n $kind && $kind != \#* ]] || continue
    why="$(spec_error "$kind" "$a" "$b" "$extra")"
    if [[ -n $why ]]; then
      record_error "$SPEC_PATH:$lineno: $why"
      invalid=$((invalid + 1))
      continue
    fi
    CHECKS+=("$kind $a $b")
  done <"$SPEC_PATH"
  ((invalid == 0)) || fail "$invalid invalid line(s) in $SPEC_PATH; nothing was checked"
}

# --- check primitives ----------------------------------------------------

check_disk() {
  local path="$1" need_mb="$2" listing free_kb line
  if [[ ! -e $path ]]; then
    _fail "disk: path does not exist: $path"
    return
  fi
  # -k: POSIX df counts 512-byte blocks without it, and the arithmetic below wants KiB.
  if ! listing="$(df -Pk -- "$path")"; then
    _unchecked "disk: df failed for $path"
    return
  fi
  # POSIX df -P: "%s %d %d %d %d%% %s\n", <file system name>, <total space>, <space used>,
  # <space free>, <percentage used>, <file system root>. The name and the root may hold spaces,
  # so the free space is the number just before the percentage, counted from the end.
  free_kb=""
  line="${listing#*$'\n'}"
  line="${line%%$'\n'*}"
  if [[ $line =~ \ ([0-9]+)\ +[0-9]+\ +([0-9]+)\ +[0-9]+%\ +(/.*)$ ]]; then
    free_kb="${BASH_REMATCH[2]}"
  fi
  if ! is_integer "$free_kb"; then
    _unchecked "disk: could not read the free space of $path from df: '$free_kb'"
    return
  fi
  local free_mb=$((free_kb / 1024))
  if ((free_mb >= 10#$need_mb)); then
    _pass "disk: $path has ${free_mb}MB free (>= ${need_mb}MB required)"
  else
    _fail "disk: $path has ${free_mb}MB free, < ${need_mb}MB required"
  fi
}

# available_mb_linux: MemAvailable (Linux 3.14 and later), else MemFree + Buffers + Cached.
available_mb_linux() {
  local kb
  kb="$(awk '/^MemAvailable:/ { print $2; found = 1 }
    /^(MemFree|Buffers|Cached):/ { sum += $2 }
    END { if (!found) print sum }' /proc/meminfo)" || return 1
  is_integer "$kb" || return 1
  printf '%s\n' "$((kb / 1024))"
}

# available_mb_darwin: free + inactive pages at the page size vm_stat states in its header.
available_mb_darwin() {
  local stats bytes
  stats="$(vm_stat)" || return 1
  bytes="$(printf '%s\n' "$stats" | awk '
    /page size of [0-9]+ bytes/ { for (i = 1; i <= NF; i++) if ($i == "of") size = $(i + 1) }
    /^Pages (free|inactive):/ { gsub(/\./, "", $3); pages += $3; seen++ }
    END { if (size > 0 && seen == 2) print pages * size }')"
  is_integer "$bytes" || return 1
  printf '%s\n' "$((bytes / 1024 / 1024))"
}

check_mem() {
  local need_mb="$1" free_mb="" kind
  kind="$(os_kind)"
  # Each reader returns 1 itself on every failure; errexit inside it is not relied on.
  # shellcheck disable=SC2310
  case "$kind" in
    linux) free_mb="$(available_mb_linux)" || free_mb="" ;;
    darwin) free_mb="$(available_mb_darwin)" || free_mb="" ;;
  esac
  if [[ -z $free_mb ]]; then
    _unchecked "mem: could not read the available memory on this $kind host"
    return
  fi
  if ((free_mb >= 10#$need_mb)); then
    _pass "mem: ${free_mb}MB available (>= ${need_mb}MB required)"
  else
    _fail "mem: ${free_mb}MB available, < ${need_mb}MB required"
  fi
}

# check_cmd NAME: NAME is an executable file found on PATH. bash's `type -P` "forces a PATH
# search for each NAME"; `command -v` would also answer for a builtin and for this script's own
# functions (note, report_init), which the deploy will not have.
check_cmd() {
  local cmd="$1" found
  found="$(type -P -- "$cmd")" || found="" # type -P exits 1 when no file is found: absent
  if [[ -n $found ]]; then
    _pass "cmd: '$cmd' is on \$PATH"
  else
    _fail "cmd: '$cmd' not found on \$PATH"
  fi
}

check_dir() {
  local path="$1"
  if [[ ! -d $path ]]; then
    _fail "dir: '$path' does not exist or is not a directory"
  elif [[ -w $path ]]; then
    _pass "dir: '$path' is writable"
  else
    _fail "dir: '$path' exists but is not writable"
  fi
}

# LISTEN_ROWS: awk that reads a socket listing into the local addresses of its listening TCP
# sockets, one per line, as host:port (Linux) or host.port (macOS netstat). Nothing before the
# column header is read, and a listing without one exits 3: an empty listing is not evidence that
# no port is open. The headers, column 4 being the local address in each:
#   ss -ltn (iproute2 6.1.0, measured; printed with no rows too):
#     "State  Recv-Q Send-Q Local Address:Port  Peer Address:PortProcess"
#   netstat -ltn (net-tools, measured), after "Active Internet connections (only servers)":
#     "Proto Recv-Q Send-Q Local Address           Foreign Address         State"
#   macOS netstat -an -p tcp (Apple's netstat.tproj/inet.c): "Proto", "Recv-Q", "Send-Q",
#     "Local Address", "Foreign Address", "(state)".
# A listening row has LISTEN first (ss) or last (netstat) and an address ending in a port; a row
# that is neither exits 4, printing it. With only=1 (Linux, -l) every row must be a listening one.
# shellcheck disable=SC2016 # the dollar signs are awk's fields, not the shell's
LISTEN_ROWS='
  !headed { if ($0 ~ /^(State|Proto)[ \t].*Local Address/) headed = 1; next }
  NF == 0 { next }
  ($1 == "LISTEN" || $NF == "LISTEN") && NF >= 5 && $4 ~ /[:.][0-9]+$/ { print $4; next }
  only == 1 || NF < 5 { print; exit 4 }
  END { if (!headed) exit 3 }'

# read_listening_ports: set LISTENING to the local addresses of listening TCP sockets, one per
# line; set LISTING_PROBLEM and return 1 when they could not be read.
read_listening_ports() {
  local sockets rc=0 only=1
  local -a tool=()
  LISTENING="" LISTING_PROBLEM=""
  case "$(os_kind)" in
    linux)
      if have ss; then
        tool=(ss -ltn)
      elif have netstat; then
        tool=(netstat -ltn)
      fi
      ;;
    darwin | bsd)
      # macOS netstat has no -l: list every TCP socket and keep the LISTEN ones.
      ! have netstat || tool=(netstat -an -p tcp)
      only=0
      ;;
  esac
  if ((${#tool[@]} == 0)); then
    LISTING_PROBLEM="no ss or netstat to list them"
    return 1
  fi
  sockets="$("${tool[@]}")" || rc=$?
  if ((rc != 0)); then
    LISTING_PROBLEM="${tool[*]} exited $rc"
    return 1
  fi
  rc=0
  LISTENING="$(printf '%s\n' "$sockets" | awk -v only="$only" "$LISTEN_ROWS")" || rc=$?
  case "$rc" in
    0) return 0 ;;
    3) LISTING_PROBLEM="${tool[*]} printed no column header (a listing with no TCP socket at all, from a macOS netstat, prints none either)" ;;
    4) LISTING_PROBLEM="${tool[*]} printed a row that is not a listening TCP socket: '$LISTENING'" ;;
    *) LISTING_PROBLEM="awk could not read the output of ${tool[*]} (exit $rc)" ;;
  esac
  return 1
}

check_port() {
  local mode="$1" port="$((10#$2))" addr listening=0
  # read_listening_ports returns 1 itself on every failure; errexit inside it is not relied on.
  # shellcheck disable=SC2310
  if ! read_listening_ports; then
    _unchecked "port: could not list listening sockets: $LISTING_PROBLEM"
    return
  fi
  while IFS= read -r addr; do
    if [[ $addr == *":$port" || $addr == *".$port" ]]; then
      listening=1
      break
    fi
  done <<<"$LISTENING"
  if [[ $mode == open ]]; then
    if ((listening == 1)); then
      _pass "port: ${port}/tcp is listening as required"
    else
      _fail "port: ${port}/tcp expected listening, but is closed"
    fi
  elif ((listening == 0)); then
    _pass "port: ${port}/tcp is closed as required"
  else
    _fail "port: ${port}/tcp expected closed, but a process is listening"
  fi
}

run_check() {
  local kind a b
  read -r kind a b <<<"$1"
  case "$kind" in
    disk) check_disk "$a" "$b" ;;
    mem) check_mem "$a" ;;
    cmd) check_cmd "$a" ;;
    dir) check_dir "$a" ;;
    port) check_port "$a" "$b" ;;
  esac
}

main() {
  args_parse_common "$@"
  parse_local_flags "${ARGS_REMAINING[@]+"${ARGS_REMAINING[@]}"}"
  [[ -n $SPEC_PATH ]] || die "--spec is required"
  [[ -f $SPEC_PATH && -r $SPEC_PATH ]] || die "spec file not found or not readable: $SPEC_PATH"

  trap_init
  log_init "$SCRIPT_NAME"
  report_init "$SCRIPT_NAME" "automation"
  report_set_param spec "$SPEC_PATH"
  report_set_param dry_run "$DRY_RUN"
  dry_run_banner

  load_spec
  if would_run; then
    note "DRY-RUN: $SPEC_PATH is valid (${#CHECKS[@]} checks); no system reads"
    report_finalize "dry-run" 0
    [[ -z $JSON_REPORT_PATH ]] || report_emit "$JSON_REPORT_PATH"
    return 0
  fi

  local check
  for check in "${CHECKS[@]+"${CHECKS[@]}"}"; do
    run_check "$check"
  done

  report_set_count passed "$PASSED"
  report_set_count failed "$FAILED"
  report_set_count not_checked "$UNCHECKED"
  note "summary: $PASSED passed, $FAILED failed, $UNCHECKED not checked"
  ((UNCHECKED == 0)) || fail "$UNCHECKED check(s) could not be run"

  local rc=0 status="success"
  if ((FAILED > 0)); then
    rc=1
    status="failure"
  fi
  report_finalize "$status" "$rc"
  if [[ -n $JSON_REPORT_PATH ]]; then
    report_emit "$JSON_REPORT_PATH"
    note "wrote report to $JSON_REPORT_PATH"
  fi
  return "$rc"
}

main "$@"
