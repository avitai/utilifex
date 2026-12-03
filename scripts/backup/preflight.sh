#!/usr/bin/env bash
#
# Purpose: validate a backup destination is healthy before snapshotting
# Tags: backup, restic, borg, preflight
# Deps-Required:
# Deps-Optional: restic borg df
# OS: both
# Status: held
# Held-Reason: free space is misread on a filesystem whose name looks like a line of df output.
#
# Description:
#   Pre-flight checks that catch the boring causes of failed backups
#   *before* you spend an hour copying gigabytes:
#
#     1. The destination directory exists and is writable. A preflight
#        changes nothing: a missing destination is a finding, never created.
#        With --marker NAME, the file NAME must be at its top (a file kept
#        on the backup disk, absent from an unmounted mount point), as
#        offsite-sync.sh (held) checks its source with --marker.
#     2. There is at least N bytes of free space at the destination.
#     3. If --tool=restic|borg is given, the corresponding password
#        material is set (RESTIC_PASSWORD, an existing RESTIC_PASSWORD_FILE
#        or RESTIC_PASSWORD_COMMAND; BORG_PASSPHRASE, BORG_PASSCOMMAND or
#        BORG_PASSPHRASE_FD). Whether the password is right is not checked.
#     4. If --repo PATH is given and the tool is restic or borg,
#        verify the repo is not currently locked by another process
#        (`restic list locks --no-lock`, `borg with-lock REPO true`).
#
#   A remote destination (a ':' with no '/' before it, as rsync and rclone
#   read one: s3:bucket, host:path; ./a:b and /abs/a:b are local) gets neither
#   the writability nor the free-space probe; the report records those checks
#   as -1, not run. A remote --dest or --repo whose host, user or remote name
#   begins with '-' is refused (exit 2): ssh would read it as an option.
#   --marker needs a local destination. When the destination is missing,
#   the free-space and marker checks are not run (-1): the missing
#   destination is the finding.
#
#   Exit 0 when every check that ran passed, 1 when a check found a problem
#   (not writable, too little space, no password, a locked or unreachable
#   repository), 2 when a check could not be run (df, restic or borg missing
#   or failing) or on a usage error.
#
# Examples:
#   preflight.sh --dest /backups/nightly --min-free 50G
#   preflight.sh --dest /mnt/backup-disk/nightly --marker .backup-disk --min-free 50G
#   preflight.sh --dest /backups/nightly --min-free 50G \
#                --tool restic --repo /backups/restic-repo
#   preflight.sh --dest s3:my-bucket --no-free-check --tool restic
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

# Locate lib/bash/.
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

DEST=""
MIN_FREE="0"
TOOL=""
REPO=""
NO_FREE_CHECK=0
MARKER=""
# Set by check_dest_writable when a local destination does not exist.
DEST_MISSING=0

usage() {
  cat <<USAGE
$SCRIPT_NAME: validate a backup destination is healthy before snapshotting.

Usage:
  $SCRIPT_NAME --dest PATH [--min-free SIZE] [--tool restic|borg]
                [--repo PATH] [--no-free-check] [OPTIONS]

Required:
  --dest PATH               Destination directory (or rclone remote like s3:bucket).
                            It must exist: a missing one is a finding (exit 1)
                            and is never created.

Options:
  --min-free SIZE           Minimum free bytes at destination (e.g. 5G, 500M, 0)
                            Default: 0 (free-space check disabled)
  --tool restic|borg        If set, also verify the corresponding password
                            material and (with --repo) the repo lock state.
  --repo PATH               Repo path to inspect with --tool.
  --marker NAME             A finding (exit 1) unless the file NAME is at the
                            top of --dest, for example a file kept on the
                            backup disk, absent when it is not mounted. NAME
                            may not contain '/'; needs a local --dest.
  --no-free-check           Skip the free-space check entirely (useful for
                            cloud destinations where df is not meaningful).

Universal options:
  -h, --help                Show this help and exit
      --version             Print version and exit
  -n, --dry-run             Print what would be checked, do not run probes
      --json-report=PATH    Emit a machine-readable JSON report
      --log-level=LEVEL     DEBUG | INFO (default) | WARN | ERROR

Exit status: 0 all checks that ran passed; 1 a check found a problem;
2 a check could not run, or a usage error.
USAGE
}

# The options that take their value as the next word: args_parse_common never reads that
# value as a universal flag.
args_value_options --dest --marker --min-free --repo --tool

parse_local_flags() {
  while [[ $# -gt 0 ]]; do
    case "$1" in
      --dest | --min-free | --tool | --repo | --marker)
        require_value "$@"
        set_value "$1" "$2"
        shift 2
        ;;
      --dest=* | --min-free=* | --tool=* | --repo=* | --marker=*)
        set_value "${1%%=*}" "${1#*=}"
        shift
        ;;
      --no-free-check)
        NO_FREE_CHECK=1
        shift
        ;;
      *)
        die "unknown argument: $1"
        ;;
    esac
  done
}

set_value() {
  case "$1" in
    --dest) DEST="$2" ;;
    --min-free) MIN_FREE="$2" ;;
    --tool) TOOL="$2" ;;
    --repo) REPO="$2" ;;
    --marker) MARKER="$2" ;;
  esac
}

# "5G", "200M", "1024k", or a bare integer of bytes -> bytes (parse_size, portable.sh).
size_to_bytes() {
  parse_size "$1" ||
    die "invalid size: $1 (expected e.g. 5G, 200M, 1024k, or a bare integer of bytes)"
}

# finding MESSAGE COUNT: a check found a problem; the caller returns 1.
finding() {
  warn "$1"
  report_add_error "$1"
  [[ -z ${2:-} ]] || report_set_count "$2" 0
}

# not_checked MESSAGE COUNT: a check could not run; the caller returns 2.
not_checked() {
  record_error "$1"
  [[ -z ${2:-} ]] || report_set_count "$2" -1
}

# ---------------- Checks ----------------
check_dest_writable() {
  local probe
  if ! is_local "$DEST"; then
    note "destination is remote ($DEST); writability not checked"
    report_set_count check_writable -1
    return 0
  fi
  if [[ ! -d $DEST ]]; then
    DEST_MISSING=1
    finding "destination does not exist (or is not a directory): $DEST (is the disk mounted?)" \
      check_writable
    return 1
  fi
  if would_run; then
    note "DRY-RUN: would write a probe file in $DEST"
    return 0
  fi
  local dest
  # "./DEST" for a relative DEST: mktemp would read a template beginning with "-" as an option.
  path_operand dest "$DEST"
  if ! probe="$(mktemp "$dest/utilifex-preflight.XXXXXX")"; then
    finding "destination is not writable: $DEST" check_writable
    return 1
  fi
  # mktemp prints the name of the file it created; without one there is no probe to judge by.
  if [[ $probe != "$dest/utilifex-preflight."* || ! -f $probe ]]; then
    not_checked "mktemp printed no probe file in $DEST: '$probe'" check_writable
    return 2
  fi
  rm -f -- "$probe"
  note "destination is writable: $DEST"
  report_set_count check_writable 1
}

# check_marker: with --marker, the file MARKER at the top of the destination.
check_marker() {
  if [[ -z $MARKER ]]; then
    report_set_count check_marker -1
    return 0
  fi
  if ((DEST_MISSING)); then
    note "marker not checked: the destination does not exist"
    report_set_count check_marker -1
    return 0
  fi
  if [[ ! -e "$DEST/$MARKER" ]]; then
    finding "marker file $MARKER is missing from $DEST (is the backup disk mounted?)" check_marker
    return 1
  fi
  note "marker file present: $DEST/$MARKER"
  report_set_count check_marker 1
}

check_free_space() {
  local need_bytes listing line avail_kb avail_bytes
  if ((DEST_MISSING)); then
    note "free space not checked: the destination does not exist"
    report_set_count check_free_space -1
    return 0
  fi
  if ((NO_FREE_CHECK)); then
    note "skipping free-space check (--no-free-check)"
    report_set_count check_free_space -1
    return 0
  fi
  if ! is_local "$DEST"; then
    note "destination is remote; free space not checked (use --no-free-check to silence)"
    report_set_count check_free_space -1
    return 0
  fi
  need_bytes="$(size_to_bytes "$MIN_FREE")"
  if ((need_bytes == 0)); then
    note "min-free is 0; skipping free-space check"
    report_set_count check_free_space -1
    return 0
  fi
  if would_run; then
    note "DRY-RUN: would run df -Pk $DEST"
    return 0
  fi
  if ! listing="$(df -Pk -- "$DEST")"; then
    not_checked "could not run df on $DEST" check_free_space
    return 2
  fi
  # POSIX df -P: one header line, then "%s %d %d %d %d%% %s\n", <file system name>, <total
  # space>, <space used>, <space free>, <percentage used>, <file system root>. The name and the
  # root may hold spaces, so the free space is the number just before the percentage, counted
  # from the end, as scripts/automation/deploy-preflight.sh (held) reads it.
  avail_kb=""
  line="${listing#*$'\n'}"
  line="${line%%$'\n'*}"
  if [[ $line =~ \ ([0-9]+)\ +[0-9]+\ +([0-9]+)\ +[0-9]+%\ +(/.*)$ ]]; then
    avail_kb="${BASH_REMATCH[2]}"
  fi
  if ! is_integer "$avail_kb"; then
    not_checked "could not read the free space of $DEST from df: '$avail_kb'" check_free_space
    return 2
  fi
  avail_bytes="$((avail_kb * 1024))"
  report_set_param dest_free_bytes "$avail_bytes"
  if ((avail_bytes < need_bytes)); then
    finding "insufficient free space at $DEST: have $avail_bytes bytes, need $need_bytes" \
      check_free_space
    return 1
  fi
  note "free space ok: $((avail_bytes / 1024 / 1024)) MiB available, $((need_bytes / 1024 / 1024)) MiB required"
  report_set_count check_free_space 1
}

check_secrets() {
  local found=""
  case "$TOOL" in
    "")
      note "no --tool given; skipping secret check"
      report_set_count check_secrets -1
      return 0
      ;;
    restic)
      if [[ -n ${RESTIC_PASSWORD:-} ]]; then
        found="RESTIC_PASSWORD is set"
      elif [[ -n ${RESTIC_PASSWORD_COMMAND:-} ]]; then
        found="RESTIC_PASSWORD_COMMAND is set"
      elif [[ -n ${RESTIC_PASSWORD_FILE:-} ]]; then
        if [[ ! -r $RESTIC_PASSWORD_FILE ]]; then
          finding "restic: RESTIC_PASSWORD_FILE names a file that cannot be read: $RESTIC_PASSWORD_FILE" check_secrets
          return 1
        fi
        found="password file present at $RESTIC_PASSWORD_FILE"
      fi
      ;;
    borg)
      if [[ -n ${BORG_PASSPHRASE:-} ]]; then
        found="BORG_PASSPHRASE is set"
      elif [[ -n ${BORG_PASSCOMMAND:-} ]]; then
        found="BORG_PASSCOMMAND is set"
      elif [[ -n ${BORG_PASSPHRASE_FD:-} ]]; then
        found="BORG_PASSPHRASE_FD is set"
      fi
      ;;
  esac
  if [[ -z $found ]]; then
    case "$TOOL" in
      restic) finding "restic: no password material found (set RESTIC_PASSWORD, RESTIC_PASSWORD_FILE, or RESTIC_PASSWORD_COMMAND)" check_secrets ;;
      borg) finding "borg: no passphrase found (set BORG_PASSPHRASE, BORG_PASSCOMMAND or BORG_PASSPHRASE_FD)" check_secrets ;;
    esac
    return 1
  fi
  note "$TOOL: $found"
  report_set_count check_secrets 1
}

check_restic_unlocked() {
  local listing rc=0 lock_count line
  if would_run; then
    note "DRY-RUN: would run 'restic --repo $REPO --no-lock list locks'"
    return 0
  fi
  # --no-lock: the listing must not count a lock of its own.
  listing="$(restic "--repo=$REPO" --no-lock list locks)" || rc=$?
  if ((rc != 0)); then
    not_checked "restic could not list the locks of $REPO (restic exit $rc)" check_unlocked
    return 2
  fi
  # `restic list locks` prints one lock ID a line, the full 64 hex digits (measured with `restic
  # list` in restic 0.16.4), and nothing when there is no lock; any other line was not read.
  lock_count=0
  while IFS= read -r line; do
    [[ -n $line ]] || continue
    if [[ ! $line =~ ^[0-9a-f]{64}$ ]]; then
      not_checked "restic list locks printed a line that is not a lock ID: '$line'" check_unlocked
      return 2
    fi
    lock_count=$((lock_count + 1))
  done <<<"$listing"
  if ((lock_count > 0)); then
    finding "restic repo has $lock_count active lock(s); resolve before backup" check_unlocked
    return 1
  fi
  note "restic: repo has no active locks"
  report_set_count check_unlocked 1
}

check_borg_unlocked() {
  local output rc=0
  if would_run; then
    note "DRY-RUN: would run 'borg with-lock $REPO true'"
    return 0
  fi
  # with-lock returns the command's status (true: 0) once the lock is held, and borg's own
  # error status (2, or a specific code) when the lock cannot be taken or the repo not opened.
  # No "--" here: with-lock hands its trailing arguments to the command, and how borg's parser
  # treats a "--" there is not documented; main refuses a --repo that starts with '-'.
  # "--": borg reads its command line with Python's argparse, where "--" ends the options, so a
  # repository named like an option is still the repository.
  output="$(borg with-lock -- "$REPO" true 2>&1)" || rc=$?
  [[ -z $output ]] || log "borg with-lock: $output"
  if ((rc != 0)); then
    finding "borg repo is locked or unreachable: $REPO (borg exit $rc; see $LOG_FILE)" check_unlocked
    return 1
  fi
  note "borg: repo lock acquirable"
  report_set_count check_unlocked 1
}

check_repo_unlocked() {
  if [[ -z $TOOL || -z $REPO ]]; then
    note "no --tool/--repo given; skipping repo-lock check"
    report_set_count check_unlocked -1
    return 0
  fi
  if ! have "$TOOL"; then
    not_checked "$TOOL not installed; cannot probe the repo lock" check_unlocked
    return 2
  fi
  case "$TOOL" in
    restic) check_restic_unlocked ;;
    borg) check_borg_unlocked ;;
  esac
}

main() {
  args_parse_common "$@"
  parse_local_flags "${ARGS_REMAINING[@]+"${ARGS_REMAINING[@]}"}"

  [[ -n $DEST ]] || die "--dest is required"
  [[ -z $TOOL ]] || require_choice --tool "$TOOL" restic borg
  [[ $REPO != -* ]] || die "--repo may not start with '-': $REPO"
  # A host or remote name ssh, rclone, restic or borg is handed must not read as an option.
  require_remote --dest "$DEST"
  [[ -z $REPO ]] || require_remote --repo "$REPO"
  if [[ -n $MARKER ]]; then
    [[ $MARKER != */* && $MARKER != . && $MARKER != .. ]] ||
      die "--marker names a file at the top of --dest, without '/': $MARKER"
    is_local "$DEST" || die "--marker needs a local --dest; $DEST is a remote"
  fi
  # Validate here: inside a check, die's exit would be lost in a command substitution.
  size_to_bytes "$MIN_FREE" >/dev/null

  trap_init
  log_init "$SCRIPT_NAME"
  report_init "$SCRIPT_NAME" "backup"
  report_set_param dest "$DEST"
  report_set_param min_free "$MIN_FREE"
  report_set_param tool "$TOOL"
  report_set_param repo "$REPO"
  report_set_param marker "$MARKER"
  report_set_param dry_run "$DRY_RUN"

  dry_run_banner
  note "preflight on $DEST"

  # Every check runs, so the user sees every problem; the worst status wins. `|| rc=$?` keeps
  # the ERR trap from firing on a status that is handled here.
  local overall_rc=0 rc check
  for check in check_dest_writable check_marker check_free_space check_secrets \
    check_repo_unlocked; do
    rc=0
    "$check" || rc=$?
    ((rc <= overall_rc)) || overall_rc=$rc
  done

  local status="success"
  ((overall_rc == 0)) || status="failure"
  would_run && status="dry-run"

  report_finalize "$status" "$overall_rc"
  if [[ -n $JSON_REPORT_PATH ]]; then
    report_emit "$JSON_REPORT_PATH"
    note "wrote report to $JSON_REPORT_PATH"
  fi

  case "$overall_rc" in
    0) note "PREFLIGHT OK" ;;
    1) warn "PREFLIGHT FOUND PROBLEMS: see above" ;;
    *) warn "PREFLIGHT FAILED: a check could not run, see above" ;;
  esac
  return "$overall_rc"
}

main "$@"
