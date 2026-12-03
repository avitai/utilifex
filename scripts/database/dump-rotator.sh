#!/usr/bin/env bash
#
# Purpose: rotate database dump files by count + age
# Tags: database, backup, rotation, dump
# Deps-Required:
# Deps-Optional:
# OS: both
# Status: released
#
# Description:
#   Looks at the regular files directly inside --path whose names match
#   --pattern and removes the ones no retention rule keeps. Designed for
#   `pg_dump`/`mysqldump` output dirs.
#
#   Retention rules (a file is kept when any rule that is set keeps it):
#     --keep-count N   keep the N newest matching files (mtime).
#     --keep-time DAYS keep anything younger than DAYS days.
#
#   Safeguards: the newest matching file is never deleted; a run that would
#   delete more than --max-delete files (default 25) deletes nothing and
#   exits 2; only regular files directly inside --path are considered
#   (symbolic links and subdirectories are left alone), names are read
#   null-separated, so any file name is handled, a newline included.
#
#   --path is resolved once, the run changes into it (cd -P) and every
#   name is listed, checked and removed relative to that directory
#   (rm -f -- ./NAME), each re-checked as a regular file directly inside it
#   immediately before it is removed. A --path replaced by a link while the
#   run lists cannot redirect a delete. What remains: a file replaced
#   between that re-check and its rm is still removed by name; bash has no
#   unlinkat(2) with a check of what it removes.
#
#   Default behavior: dry-run. Pass --apply to actually delete.
#   Reports the bytes that would be (or were) freed.
#
# Examples:
#   dump-rotator.sh --path /var/backups/pg --pattern '*.sql.gz' --keep-count 14
#   dump-rotator.sh --path /var/backups/mysql --pattern '*.dump' \
#       --keep-time 30 --apply --json-report=/var/log/dump-rotator.json
#
# Exit codes:
#   0  done (or dry-run listed)
#   2  invalid arguments, a listing or a delete that failed, or a run that
#      would exceed --max-delete
#   130 interrupted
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
. "$LIB_BASH/files.sh"

DEFAULT_MAX_DELETE=25
# The largest --keep-time whose span in seconds, DAYS * 86400, is a bash integer:
# (2^63 - 1) / 86400, rounded down. Past it the product wraps without an error.
MAX_KEEP_TIME_DAYS=106751991167300

ROOT_PATH=""
ROOT_ABS=""
PATTERN='*.sql.gz'
KEEP_COUNT=0
KEEP_TIME_DAYS=0
MAX_DELETE="$DEFAULT_MAX_DELETE"
APPLY=0

# One entry per matching file, in the order find listed them.
FILE_NAMES=()
FILE_MTIMES=()
FILE_SIZES=()
# Indexes into the arrays above, newest file first.
ORDER=()
# Indexes of the files the retention rules let go, and why.
PLANNED=()
PLANNED_REASONS=()

usage() {
  cat <<USAGE
$SCRIPT_NAME: rotate database dump files by count + age.

Usage:
  $SCRIPT_NAME --path DIR [--pattern GLOB]
               [--keep-count N] [--keep-time DAYS]
               [--max-delete N] [--apply] [OPTIONS]

Options:
  --path DIR          Directory to scan (required). Only regular files directly
                      inside it are considered; links and subdirectories are left.
  --pattern GLOB      File name glob, matched by find -name (default: '*.sql.gz').
                      It may not contain '/'.
  --keep-count N      Keep the N newest files (by mtime). 0 (the default) disables.
  --keep-time DAYS    Keep files younger than DAYS days. 0 (the default) disables.
                      At most $MAX_KEEP_TIME_DAYS, the most days a 64-bit count
                      of seconds holds.
  --max-delete N      Refuse the run, deleting nothing, when it would delete more
                      than N files (default: $DEFAULT_MAX_DELETE). A positive whole number.
  --apply             Actually delete (default: dry-run).

The run works inside the directory --path names, resolved once; each file is
re-checked as a regular file there just before it is removed, so a --path
swapped for a link mid-run deletes nothing elsewhere. A file swapped in the
instant between that check and its removal is not guarded against.

Universal options:
  -h, --help, --version, -n / --dry-run, --json-report=PATH, --log-level=LEVEL

Notes:
  - Pass at least one of --keep-count / --keep-time.
  - A file is deleted only when no rule that is set keeps it.
  - The newest matching file is never deleted, whatever the rules say.
  - Exit 0 when done, 2 when the listing or any delete failed, when the run
    would exceed --max-delete, or on a usage error.
USAGE
}

# The options that take their value as the next word: args_parse_common never reads that
# value as a universal flag.
args_value_options --keep-count --keep-time --max-delete --path --pattern

parse_local_flags() {
  while [[ $# -gt 0 ]]; do
    case "$1" in
      --path)
        require_value "$@"
        ROOT_PATH="$2"
        shift 2
        ;;
      --path=*)
        ROOT_PATH="${1#*=}"
        shift
        ;;
      --pattern)
        require_value "$@"
        PATTERN="$2"
        shift 2
        ;;
      --pattern=*)
        PATTERN="${1#*=}"
        shift
        ;;
      --keep-count)
        require_value "$@"
        KEEP_COUNT="$2"
        shift 2
        ;;
      --keep-count=*)
        KEEP_COUNT="${1#*=}"
        shift
        ;;
      --keep-time)
        require_value "$@"
        KEEP_TIME_DAYS="$2"
        shift 2
        ;;
      --keep-time=*)
        KEEP_TIME_DAYS="${1#*=}"
        shift
        ;;
      --max-delete)
        require_value "$@"
        MAX_DELETE="$2"
        shift 2
        ;;
      --max-delete=*)
        MAX_DELETE="${1#*=}"
        shift
        ;;
      --apply)
        APPLY=1
        shift
        ;;
      *) die "unknown argument: $1" ;;
    esac
  done
}

validate_args() {
  [[ -n $ROOT_PATH ]] || die "--path is required"
  [[ -d $ROOT_PATH ]] || die "path is not a directory: $ROOT_PATH"
  [[ -n $PATTERN ]] || die "--pattern may not be empty"
  [[ $PATTERN != */* ]] || die "--pattern matches a file name and may not contain '/': $PATTERN"
  require_integer --keep-count "$KEEP_COUNT"
  require_integer --keep-time "$KEEP_TIME_DAYS" 0 "$MAX_KEEP_TIME_DAYS"
  require_integer --max-delete "$MAX_DELETE"
  # Base 10: a leading zero would otherwise read as octal.
  KEEP_COUNT=$((10#$KEEP_COUNT))
  KEEP_TIME_DAYS=$((10#$KEEP_TIME_DAYS))
  MAX_DELETE=$((10#$MAX_DELETE))
  ((MAX_DELETE > 0)) || die "--max-delete must be 1 or more, got: $MAX_DELETE"
  if ((KEEP_COUNT == 0 && KEEP_TIME_DAYS == 0)); then
    die "must specify at least one of --keep-count / --keep-time"
  fi
}

# Names reach log lines quoted by printf %q, so a newline in one cannot forge a second line.

# list_files: fill FILE_NAMES, FILE_MTIMES and FILE_SIZES from a null-separated listing of the
# current directory, which is ROOT_ABS. Every name is read as ./<name>, built here rather than
# taken from find.
list_files() {
  local name mtime size shown
  local -a found=() errors=()
  # Nothing is deleted from a listing find could not finish: an unread name might be one of
  # the newest files.
  if ! collect_files found errors . -mindepth 1 -maxdepth 1 -type f -name "$PATTERN" ||
    ((${#errors[@]} > 0)); then
    printf -v shown '%q' "$ROOT_ABS"
    fail "could not list $shown: ${errors[*]-no listing}; nothing was deleted"
  fi
  for name in "${found[@]+"${found[@]}"}"; do
    name="${name##*/}"
    if ! mtime="$(file_mtime "./$name")" || ! size="$(file_size "./$name")"; then
      # Without every file's age the newest ones cannot be told apart from the rest.
      printf -v shown '%q' "$ROOT_ABS/$name"
      fail "could not read the age or size of $shown; nothing was deleted"
    fi
    FILE_NAMES+=("$name")
    FILE_MTIMES+=("$mtime")
    FILE_SIZES+=("$size")
  done
}

# order_files: fill ORDER with the indexes of FILE_NAMES, newest first. Only numbers pass
# through sort, so a file name never reaches it.
order_files() {
  local i lines="" sorted index
  for i in "${!FILE_NAMES[@]}"; do
    lines+="${FILE_MTIMES[$i]} $i"$'\n'
  done
  [[ -n $lines ]] || return 0
  sorted="$(printf '%s' "$lines" | sort -k1,1nr -k2,2n)" || fail "could not sort the files by age; nothing was deleted"
  while read -r _ index; do
    [[ -z $index ]] || ORDER+=("$index")
  done <<<"$sorted"
  # sort's exit status alone is not the order: every file must come back exactly once, or the
  # newest ones could not be told from the rest.
  ((${#ORDER[@]} == ${#FILE_NAMES[@]})) ||
    fail "sort gave back ${#ORDER[@]} of ${#FILE_NAMES[@]} files ordered by age; nothing was deleted"
}

# plan_deletions: fill PLANNED with the files no rule keeps. Rank 1 is the newest file.
plan_deletions() {
  local cutoff=0 rank=0 index reasons kept shown now
  if ((KEEP_TIME_DAYS > 0)); then
    # Read on its own line: inside $(( )) a failed now_epoch would read as no time at all.
    now="$(now_epoch)" || fail "could not read the clock to apply --keep-time; nothing was deleted"
    cutoff=$((10#$now - KEEP_TIME_DAYS * 86400))
  fi
  for index in "${ORDER[@]+"${ORDER[@]}"}"; do
    rank=$((rank + 1))
    if ((rank == 1)); then
      printf -v shown '%q' "$ROOT_ABS/${FILE_NAMES[$index]}"
      note "keeping the newest file $shown"
      continue
    fi
    kept=0
    reasons=""
    if ((KEEP_COUNT > 0)); then
      if ((rank > KEEP_COUNT)); then reasons+="older-than-keep-count "; else kept=1; fi
    fi
    if ((KEEP_TIME_DAYS > 0)); then
      if ((FILE_MTIMES[index] < cutoff)); then reasons+="older-than-keep-time "; else kept=1; fi
    fi
    if ((kept == 0)); then
      PLANNED+=("$index")
      PLANNED_REASONS+=("${reasons% }")
    fi
  done
}

# delete_planned APPLY: delete (or, with APPLY 0, list) the planned files. Sets DELETED_FILES,
# DELETED_BYTES and FAILED_FILES.
delete_planned() {
  local apply="$1" i index path shown failed=0
  DELETED_FILES=0
  DELETED_BYTES=0
  for i in "${!PLANNED[@]}"; do
    index="${PLANNED[$i]}"
    # Relative to the directory the run is in, which is the one --path named when it was
    # resolved; ROOT_ABS is only how it is shown.
    path="./${FILE_NAMES[$index]}"
    printf -v shown '%q' "$ROOT_ABS/${FILE_NAMES[$index]}"
    if ((apply == 0)); then
      note "WOULD-DELETE $shown (${FILE_SIZES[$index]}b; ${PLANNED_REASONS[$i]})"
    elif [[ ! -f $path || -L $path ]]; then
      warn "no longer a regular file, left alone: $shown"
      report_add_error "changed during the run: $ROOT_ABS/${FILE_NAMES[$index]}"
      failed=$((failed + 1))
      continue
    elif ! rm -f -- "$path"; then
      warn "FAILED to delete $shown"
      report_add_error "rm failed: $ROOT_ABS/${FILE_NAMES[$index]}"
      failed=$((failed + 1))
      continue
    else
      note "DELETED $shown (${FILE_SIZES[$index]}b; ${PLANNED_REASONS[$i]})"
    fi
    DELETED_FILES=$((DELETED_FILES + 1))
    DELETED_BYTES=$((DELETED_BYTES + FILE_SIZES[index]))
  done
  FAILED_FILES="$failed"
}

record_counts() {
  local i total_bytes=0
  for i in "${!FILE_SIZES[@]}"; do
    total_bytes=$((total_bytes + FILE_SIZES[i]))
  done
  report_set_count files_total "${#FILE_NAMES[@]}"
  report_set_count bytes_total "$total_bytes"
  report_set_count files_kept "$((${#FILE_NAMES[@]} - DELETED_FILES))"
  report_set_count files_deleted "$DELETED_FILES"
  report_set_count files_failed "$FAILED_FILES"
  report_set_count bytes_kept "$((total_bytes - DELETED_BYTES))"
  report_set_count bytes_deleted "$DELETED_BYTES"
  note "found ${#FILE_NAMES[@]} file(s); $total_bytes bytes total"
}

main() {
  args_parse_common "$@"
  parse_local_flags "${ARGS_REMAINING[@]+"${ARGS_REMAINING[@]}"}"
  validate_args

  trap_init
  log_init "$SCRIPT_NAME"
  report_init "$SCRIPT_NAME" "database"
  report_set_param path "$ROOT_PATH"
  report_set_param pattern "$PATTERN"
  report_set_param keep_count "$KEEP_COUNT"
  report_set_param keep_time_days "$KEEP_TIME_DAYS"
  report_set_param max_delete "$MAX_DELETE"
  report_set_param apply "$APPLY"
  report_set_param dry_run "$DRY_RUN"
  dry_run_banner

  # The directory is resolved once and entered: every name acted on is relative to it, so a
  # --path replaced by a link later in the run redirects nothing. ROOT_ABS names it in messages.
  local root
  path_operand root "$ROOT_PATH"
  # A relative --json-report names a file in the directory the run started in.
  [[ -z $JSON_REPORT_PATH || $JSON_REPORT_PATH == /* ]] || JSON_REPORT_PATH="$PWD/$JSON_REPORT_PATH"
  cd -P -- "$root" || fail "cannot enter --path $ROOT_PATH"
  ROOT_ABS="$(pwd -P)" || fail "cannot resolve --path $ROOT_PATH"

  list_files
  order_files
  plan_deletions

  local apply=$APPLY
  would_run && apply=0
  if ((${#PLANNED[@]} > MAX_DELETE)); then
    if ((apply == 1)); then
      fail "this run would delete ${#PLANNED[@]} files, more than --max-delete $MAX_DELETE; nothing was deleted (raise --max-delete if that is intended)"
    fi
    warn "an --apply run would refuse: ${#PLANNED[@]} files exceed --max-delete $MAX_DELETE"
  fi

  delete_planned "$apply"
  record_counts

  if ((FAILED_FILES > 0)); then
    fail "$FAILED_FILES file(s) could not be deleted"
  fi
  if ((apply == 0)); then
    report_finalize dry-run 0
  else
    report_finalize success 0
  fi
  if [[ -n $JSON_REPORT_PATH ]]; then
    report_emit "$JSON_REPORT_PATH"
    note "wrote report to $JSON_REPORT_PATH"
  fi
  note "summary: kept=$((${#FILE_NAMES[@]} - DELETED_FILES)), deleted=$DELETED_FILES, ${DELETED_BYTES} bytes freed"
}

main "$@"
