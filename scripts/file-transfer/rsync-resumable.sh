#!/usr/bin/env bash
#
# Purpose: resumable rsync copy with an exclude file, progress, a log and a JSON report
# Tags: rsync, sync, resume, file-transfer
# Deps-Required: rsync
# Deps-Optional:
# OS: both
# Status: released
#
# Description:
#   Copies SRC to DST with `rsync -a`, keeping an interrupted file's partial copy in a
#   .rsync-partial directory beside it (--partial-dir), which the next run resumes from and then
#   removes; the destination file itself is only ever replaced by a complete copy. rsync's
#   manual calls --partial-dir "the safer idiom" than writing partial data into the destination.
#   A file is copied when its size or modification time differs, except that a destination file
#   newer than the source is left alone (--update). Nothing at DST is deleted.
#
#   -m SIZE skips a file smaller than SIZE and copies one of exactly SIZE (rsync --min-size);
#   there is no minimum by default. SIZE is a whole number of bytes, or of K, M, G or T
#   (1024-based), for example 512, 4k, 10M.
#
#   Keep the trailing slash on the source (e.g. /source/dir/) to copy its contents. Remove it
#   to create /source/dir itself under DST.
#
#   Refused before anything is copied (exit 2), for a local DST compared with SRC after every
#   symbolic link is resolved: a DST that is SRC or lies inside it (each run would copy the last
#   copy one level deeper), and a SRC inside DST. A host:path DST is not checked. A path is
#   remote as rsync reads it: a colon with no "/" before it; "./a:b" and "/abs/a:b" are local
#   and checked. A host or user beginning with "-", which ssh would read as an option, or
#   holding a character other than letters, digits, ".", "-" and "_", is refused (exit 2).
#
#   A symbolic link at DST where SRC has a directory is replaced by a real directory, never
#   written through: the script passes neither --keep-dirlinks (-K) nor --copy-dirlinks, and
#   rsync's manual says of -K: "Without this option, the receiver's symlink would be deleted and
#   replaced with a real directory." Links inside SRC are copied as links (-a includes --links).
#
#   The log is not needed by the copy: a log that cannot be written leaves the run logging to the
#   console only.
#
#   Exit status: 0 copied; 2 not copied in full (rsync's status is named in the report and the
#   log, for example 23, partial transfer due to error), or a bad argument; 130 interrupted
#   (rsync's 20, SIGINT).
#
# Examples:
#   rsync-resumable.sh -s /data/ -d /backup/data/ -e exclude.txt
#   rsync-resumable.sh -s /home/me/ -d host:/backup/me/ -e exclude.txt -m 4k -n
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

# Locate lib/bash/ relative to this script's directory.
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

MIN_SIZE="0"
SRC=""
DST=""
EX_FILE=""
# Where an interrupted file's partial copy waits, relative to its destination directory.
PARTIAL_DIR=".rsync-partial"

# shellcheck disable=SC2317 # called by args_parse_common for -h and --help
usage() {
  cat <<USAGE
$SCRIPT_NAME: resumable rsync copy with an exclude file, progress and a log.

Usage:
  $SCRIPT_NAME -s SRC -d DST -e EXCLUDE [-m MIN_SIZE] [OPTIONS]

Required:
  -s SRC          Source directory (a trailing slash copies its contents)
  -d DST          Destination directory, local or host:path
  -e EXCLUDE      Exclude patterns file (one pattern per line)

Optional:
  -m MIN_SIZE     Skip files smaller than MIN_SIZE (default: none). Bytes, or K/M/G/T
                  (1024-based), e.g. 512, 4k, 10M

An interrupted file resumes from its partial copy in $PARTIAL_DIR/ beside it. A destination
file newer than the source is left alone. Nothing at DST is deleted.

Refused (exit 2), for a local DST after resolving symbolic links: a DST that is SRC or inside
it, and a SRC inside DST. A symbolic link at DST where SRC has a directory is replaced by a
directory (rsync without --keep-dirlinks), never written through. A path is remote when a colon
has no "/" before it (host:path); write a local name with a colon as ./a:b. A host beginning
with "-" is refused.

Universal options:
  -h, --help                Show this help and exit
      --version             Print version and exit
  -n, --dry-run             Preview only (rsync --dry-run); no changes
      --json-report=PATH    Emit a machine-readable JSON report to PATH
      --log-level=LEVEL     DEBUG | INFO (default) | WARN | ERROR

Exit status: 0 copied; 2 not copied in full or a bad argument; 130 interrupted.

Examples:
  $SCRIPT_NAME -s /data/ -d /backup/data/ -e exclude.txt
  $SCRIPT_NAME -s "/mnt/Big Drive/" -d /backup/ -e exclude.txt -m 4k -n
USAGE
}

# The options that take their value as the next word: args_parse_common never reads that
# value as a universal flag.
args_value_options -d -e -m -s

# parse_short_flags ARGS...: the options args_parse_common left, read with getopts.
parse_short_flags() {
  local opt OPTIND=1
  while getopts ":s:d:e:m:" opt; do
    case "$opt" in
      s) SRC="$OPTARG" ;;
      d) DST="$OPTARG" ;;
      e) EX_FILE="$OPTARG" ;;
      m) MIN_SIZE="$OPTARG" ;;
      :) die "option -$OPTARG requires a value" ;;
      *) die "unknown option: -$OPTARG (see --help)" ;;
    esac
  done
  shift $((OPTIND - 1))
  (($# == 0)) || die "unexpected argument: $1 (see --help)"
  [[ -n $SRC ]] || die "-s SRC is required"
  [[ -n $DST ]] || die "-d DST is required"
  [[ -n $EX_FILE ]] || die "-e EXCLUDE is required"
  parse_size "$MIN_SIZE" >/dev/null ||
    die "option -m: expected a size such as 512, 4k or 10M, got \"$MIN_SIZE\""
  # The source is a local directory; rsync would read "a:b/" as the host "a" (is_local).
  is_local "$SRC" ||
    die "option -s: rsync reads $SRC as host:path; write a local directory as ./$SRC"
  # A host rsync hands to ssh as its first argument must not read as an option (targets.sh).
  require_remote -d "$DST"
}

# require_rsync_with_info: --info=progress2 arrived in rsync 3.1.0; macOS ships a
# 2.6.9-compatible rsync.
require_rsync_with_info() {
  local banner
  banner="$(rsync --version 2>&1)" || die "could not run \"rsync --version\": $banner"
  if [[ $banner =~ version\ ([0-9]+)\.([0-9]+) ]]; then
    local major="${BASH_REMATCH[1]}"
    local minor="${BASH_REMATCH[2]}"
    if ((major > 3 || (major == 3 && minor >= 1))); then
      return 0
    fi
    die "needs rsync 3.1 or later for --info=progress2; found $major.$minor"
  fi
  die "needs rsync 3.1 or later for --info=progress2; could not read a version in: $banner"
}

# check_overlap: refuse a local DST that is SRC or inside it, and a SRC inside DST
# (overlap_refusal, portable.sh, the check ultra-copy.sh makes as well).
check_overlap() {
  local refusal
  is_local "$DST" || return 0
  # shellcheck disable=SC2310 # overlap_refusal's status is read: 1 is a refusal it printed
  refusal="$(overlap_refusal "$SRC" "$DST")" || fail "$refusal"
}

# log_output: copy standard input to standard output and, when there is a log file, to it. The
# log is not needed by the copy: tee failing to write it is not the copy's failure.
log_output() {
  if [[ -n ${LOG_FILE:-} ]]; then
    tee -a -- "$LOG_FILE" || true # a log that cannot be written leaves the console output whole
  else
    cat
  fi
}

# rsync_status_name STATUS: rsync's meaning of an exit status (man rsync, EXIT VALUES).
rsync_status_name() {
  case "$1" in
    1) printf 'syntax or usage error' ;;
    2) printf 'protocol incompatibility' ;;
    3) printf 'errors selecting input/output files, dirs' ;;
    4) printf 'requested action not supported' ;;
    5) printf 'error starting client-server protocol' ;;
    6) printf 'daemon unable to append to log-file' ;;
    10) printf 'error in socket I/O' ;;
    11) printf 'error in file I/O' ;;
    12) printf 'error in rsync protocol data stream' ;;
    13) printf 'errors with program diagnostics' ;;
    14) printf 'error in IPC code' ;;
    20) printf 'received SIGUSR1 or SIGINT' ;;
    21) printf 'some error returned by waitpid()' ;;
    22) printf 'error allocating core memory buffers' ;;
    23) printf 'partial transfer due to error' ;;
    24) printf 'partial transfer due to vanished source files' ;;
    25) printf 'the --max-delete limit stopped deletions' ;;
    30) printf 'timeout in data send/receive' ;;
    35) printf 'timeout waiting for daemon connection' ;;
    *) printf 'unknown status' ;;
  esac
}

main() {
  args_parse_common "$@"
  parse_short_flags "${ARGS_REMAINING[@]+"${ARGS_REMAINING[@]}"}"
  require rsync
  require_rsync_with_info

  trap_init
  log_init "$SCRIPT_NAME"
  report_init "$SCRIPT_NAME" "file-transfer"
  report_set_param src "$SRC"
  report_set_param dst "$DST"
  report_set_param exclude_file "$EX_FILE"
  report_set_param min_size "$MIN_SIZE"
  report_set_param dry_run "$DRY_RUN"

  [[ -d $SRC ]] || fail "source directory does not exist: $SRC"
  [[ -f $EX_FILE ]] || fail "exclude file not found: $EX_FILE"
  check_overlap
  # A host:path destination is remote, and a dry run changes nothing.
  if is_local "$DST" && ! would_run; then
    mkdir -p -- "$DST" || fail "cannot create the destination $DST"
  fi

  dry_run_banner
  note "copying $SRC to $DST (exclude file $EX_FILE, min size $MIN_SIZE)"

  # --partial-dir implies --partial. The protect rule is the one rsync adds for a relative
  # partial dir ("-f '-p .rsync-partial/'", man rsync), placed before the user's patterns so
  # that none of them can include a partial dir.
  # shellcheck disable=SC2054 # progress2,stats is one rsync argument; rsync splits it on commas
  local -a rsync_opts=(
    -a -h
    --info=progress2,stats
    --partial-dir="$PARTIAL_DIR"
    --filter="-p $PARTIAL_DIR/"
    --update
    --exclude-from="$EX_FILE"
  )
  if [[ ! $MIN_SIZE =~ ^0+[bBkKmMgGtT]?$ ]]; then rsync_opts+=(--min-size="$MIN_SIZE"); fi
  if would_run; then rsync_opts+=(--dry-run); fi

  local rc=0
  log "rsync started"
  # shellcheck disable=SC2310 # log_output cannot fail: the status read is rsync's
  if ! rsync "${rsync_opts[@]}" -- "$SRC" "$DST" 2>&1 | log_output; then
    rc="${PIPESTATUS[0]}"
  fi
  log "rsync finished (exit $rc)"
  report_set_count rsync_exit "$rc"

  if ((rc == 20)); then
    report_add_error "rsync: received SIGUSR1 or SIGINT (exit 20)"
    report_finalize failure 130
    if [[ -n $JSON_REPORT_PATH ]]; then report_emit "$JSON_REPORT_PATH"; fi
    exit 130
  fi
  if ((rc != 0)); then
    local name
    name="$(rsync_status_name "$rc")"
    fail "rsync: $name (exit $rc)${LOG_FILE:+; see $LOG_FILE}"
  fi
  local status=success
  if would_run; then status=dry-run; fi
  report_finalize "$status" 0
  if [[ -n $JSON_REPORT_PATH ]]; then
    report_emit "$JSON_REPORT_PATH"
    note "wrote report to $JSON_REPORT_PATH"
  fi
}

main "$@"
