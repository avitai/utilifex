#!/usr/bin/env bash
#
# Purpose: encrypted off-site mirror via rclone crypt or restic copy
# Tags: backup, offsite, rclone, encryption
# Deps-Required:
# Deps-Optional: rclone restic
# OS: both
# Status: held
# Held-Reason: rclone's `no_data_encryption` setting, in the config or the environment, leaves plain text behind a crypt remote that passes the check.
#
# Description:
#   Mirror a local backup repo to an off-site location with two
#   supported transports:
#
#     --mode=rclone : `rclone sync` from SRC to DST. DST must be an rclone
#                     remote of type crypt (read from `rclone listremotes
#                     --long`), so that ciphertext lives at rest, named
#                     without a connection string (remote,key=value:path)
#                     and with no RCLONE_CONFIG_<REMOTE>_* variable in the
#                     environment, either of which overrides the
#                     configured type; pass --allow-unencrypted to mirror
#                     elsewhere. SRC is
#                     typically a local restic/borg repo directory.
#
#     --mode=restic : `restic copy` from one restic repo to another.
#                     This is the recommended mode if your primary
#                     backup is restic: it preserves snapshot
#                     identity. restic encrypts every repository, so
#                     DST is not checked for encryption.
#
#   rclone sync deletes from DST whatever SRC no longer holds, so before
#   it runs the script refuses a SRC that is missing or holds no regular
#   file at any depth (only empty directories counts as empty; a remote SRC
#   is judged from `rclone lsf -R --files-only`; override:
#   --allow-empty-source), and with --marker NAME a SRC that lacks the file
#   NAME at its top (the guard rsync-time-backup keeps with backup.marker).
#   rclone is given --max-delete (default 500), --delete-after and, when
#   asked, --max-delete-size (rclone 1.62.0 or later, checked with
#   `rclone version` first). restic copy only adds snapshots and never
#   deletes from DST; a local restic SRC must be a repository (hold a
#   `config` file).
#
#   --dry-run runs `rclone sync --dry-run`, rclone's own trial run. restic
#   copy has no dry run (`restic copy --dry-run` is an unknown flag in
#   restic 0.16), so in restic mode --dry-run prints the command and runs
#   nothing.
#
#   Secrets come from the environment (per restic and rclone conventions);
#   the script never reads or echoes them.
#
# Examples:
#   offsite-sync.sh --mode rclone --src /backups/restic-repo \
#                   --dst myremote:bucket/restic-repo --bwlimit 10M
#   offsite-sync.sh --mode rclone --src /backups/restic-repo \
#                   --dst myremote:bucket/restic-repo --marker .offsite-source --dry-run
#   offsite-sync.sh --mode restic --src /backups/restic \
#                   --dst rest:https://offsite.example/repo
#
# Exit codes:
#   0   mirrored (or, with --dry-run, the trial ran)
#   2   invalid arguments, a refused source or destination, a missing tool,
#       or a transfer that failed (rclone's and restic's statuses are
#       mapped by name and named in the log)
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
. "$LIB_BASH/targets.sh"

DEFAULT_MAX_DELETE=500

MODE=""
SRC=""
DST=""
BWLIMIT=""
TRANSFERS=""
MAX_DELETE="$DEFAULT_MAX_DELETE"
MAX_DELETE_SIZE=""
MARKER=""
ALLOW_EMPTY_SOURCE=0
ALLOW_UNENCRYPTED=0
RESTIC_FROM_PASSWORD_FILE=""

usage() {
  cat <<USAGE
$SCRIPT_NAME: encrypted off-site mirror.

Usage:
  $SCRIPT_NAME --mode rclone|restic --src SRC --dst DST [OPTIONS]

Required:
  --mode rclone|restic        Transport mechanism
  --src PATH                  Source repo / directory
  --dst PATH                  Destination remote / repo

Source safeguards:
  --allow-empty-source        rclone mode: sync even when SRC holds no file
                              (empty, or only directories or symbolic links,
                              which rclone does not copy), which empties DST.
                              Refused by default.
  --marker NAME               Refuse the run unless SRC holds the file NAME at
                              its top (for example a file kept on the mounted
                              backup disk, absent when it is not mounted).

Options (rclone mode):
  --max-delete N              Passed as rclone --max-delete: rclone stops with a
                              fatal error past N deletions (default: $DEFAULT_MAX_DELETE).
  --max-delete-size SIZE      Passed as rclone --max-delete-size, which rclone
                              added in 1.62.0; an older rclone is refused
                              (exit 2) before anything runs. Not passed unless
                              given.
  --allow-unencrypted         Allow a DST that is not an rclone crypt remote.
                              Without it DST must be a remote of type crypt,
                              named without a connection string
                              (remote,key=value:path) and not overridden by
                              an RCLONE_CONFIG_<REMOTE>_* environment
                              variable: both override the configured type.
  --bwlimit RATE              Pass to rclone --bwlimit (e.g. 10M, "off")
  --transfers N               Parallel transfers (rclone default 4)

Options (restic mode):
  --from-password-file PATH   Password for the SOURCE restic repo
                              (DST password comes from RESTIC_PASSWORD/
                              RESTIC_PASSWORD_FILE).

Universal options:
  -h, --help, --version, -n / --dry-run, --json-report=PATH, --log-level=LEVEL

  --dry-run runs rclone's own --dry-run; in restic mode, which has no dry
  run for copy, it prints the command and runs nothing.

Exit status: 0 done, 2 refused or failed (the transport's status is named in
the log and the report), 130 interrupted.
USAGE
}

# The options that take their value as the next word: args_parse_common never reads that
# value as a universal flag.
args_value_options --bwlimit --dst --from-password-file --marker --max-delete --max-delete-size \
  --mode --src --transfers

parse_local_flags() {
  while [[ $# -gt 0 ]]; do
    case "$1" in
      --mode | --src | --dst | --bwlimit | --transfers | --max-delete | --max-delete-size | \
        --marker | --from-password-file)
        require_value "$@"
        set_value "$1" "$2"
        shift 2
        ;;
      --mode=* | --src=* | --dst=* | --bwlimit=* | --transfers=* | --max-delete=* | \
        --max-delete-size=* | --marker=* | --from-password-file=*)
        set_value "${1%%=*}" "${1#*=}"
        shift
        ;;
      --allow-empty-source)
        ALLOW_EMPTY_SOURCE=1
        shift
        ;;
      --allow-unencrypted)
        ALLOW_UNENCRYPTED=1
        shift
        ;;
      *) die "unknown argument: $1" ;;
    esac
  done
}

set_value() {
  case "$1" in
    --mode) MODE="$2" ;;
    --src) SRC="$2" ;;
    --dst) DST="$2" ;;
    --bwlimit) BWLIMIT="$2" ;;
    --transfers) TRANSFERS="$2" ;;
    --max-delete) MAX_DELETE="$2" ;;
    --max-delete-size) MAX_DELETE_SIZE="$2" ;;
    --marker) MARKER="$2" ;;
    --from-password-file) RESTIC_FROM_PASSWORD_FILE="$2" ;;
  esac
}

validate_args() {
  [[ -n $MODE ]] || die "--mode is required (rclone or restic)"
  require_choice --mode "$MODE" rclone restic
  [[ -n $SRC ]] || die "--src is required"
  [[ -n $DST ]] || die "--dst is required"
  require_integer --max-delete "$MAX_DELETE"
  [[ -z $TRANSFERS ]] || require_integer --transfers "$TRANSFERS" 1
  if [[ -n $MARKER && ($MARKER == */* || $MARKER == "." || $MARKER == "..") ]]; then
    die "--marker names a file at the top of --src, without '/': $MARKER"
  fi
  # A host or remote name rclone, restic or ssh is handed must not read as an option.
  require_remote --src "$SRC"
  require_remote --dst "$DST"
}

# check_marker: with --marker, SRC (local) must hold the marker file.
check_marker() {
  [[ -n $MARKER ]] || return 0
  is_local "$SRC" || fail "--marker needs a local --src; $SRC is a remote"
  [[ -e "$SRC/$MARKER" ]] ||
    fail "marker file $MARKER is missing from $SRC (is the backup disk mounted?); nothing was synced"
}

# check_rclone_source: refuse a missing SRC, or one that holds no file, before `rclone sync` can
# mirror it. rclone syncs files: a source that keeps only directories (a restic repository that
# lost its packs) or symbolic links, which rclone ignores unless told otherwise, would empty DST
# all the same. Locally that is `find -type f` (`-H` follows SRC itself when it is a link, and
# nothing below it); for a remote it is rclone's own recursive file listing.
check_rclone_source() {
  local first rc listing name src
  if is_local "$SRC"; then
    [[ -d $SRC ]] || fail "source directory is missing: $SRC; nothing was synced"
    # "./SRC" for a relative SRC: find has no "--", and reads "-delete" or "!" as its expression.
    path_operand src "$SRC"
    first="$(find -H "$src" -type f -print -quit)" || fail "could not list the source $SRC"
  else
    listing="$(mktemp)"
    cleanup_push rm -f -- "$listing"
    rc=0
    rclone lsf -R --files-only -- "$SRC" >"$listing" || rc=$?
    if ((rc != 0)); then
      name="$(rclone_status_name "$rc")"
      fail "rclone lsf could not list the source $SRC ($name)"
    fi
    first="$(<"$listing")"
  fi
  if [[ -z $first ]]; then
    ((ALLOW_EMPTY_SOURCE == 1)) ||
      fail "source $SRC holds no files (empty, or only directories or links); rclone sync would delete everything at $DST (pass --allow-empty-source if that is intended)"
    warn "source $SRC holds no files and --allow-empty-source was given"
  fi
}

# MAX_DELETE_SIZE_SINCE: the rclone release that added --max-delete-size (rclone's changelog,
# v1.62.0 - 2023-03-14: "Add --max-delete-size a delete size threshold"). An older rclone stops
# with a usage error on the unknown flag.
MAX_DELETE_SIZE_SINCE=1.62.0

# check_rclone_supports_max_delete_size: with --max-delete-size, the installed rclone must be
# MAX_DELETE_SIZE_SINCE or later, read from the first line of `rclone version` ("rclone v1.60.1").
check_rclone_supports_max_delete_size() {
  local out rc line major minor patch name
  [[ -n $MAX_DELETE_SIZE ]] || return 0
  rc=0
  out="$(rclone version)" || rc=$?
  if ((rc != 0)); then
    name="$(rclone_status_name "$rc")"
    fail "rclone version failed ($name); cannot tell whether it supports --max-delete-size"
  fi
  line="${out%%$'\n'*}"
  [[ $line =~ ^rclone\ v([0-9]+)\.([0-9]+)\.([0-9]+) ]] || line=""
  # Copied first: is_integer matches a pattern of its own, which replaces BASH_REMATCH.
  major="${BASH_REMATCH[1]-}" minor="${BASH_REMATCH[2]-}" patch="${BASH_REMATCH[3]-}"
  if [[ -z $line ]] || ! is_integer "$major" || ! is_integer "$minor"; then
    fail "could not read rclone's version from \"${out%%$'\n'*}\"; cannot tell whether it supports --max-delete-size"
  fi
  # 1.62.0 or later: every patch level of 1.62 has the flag.
  if ((10#$major > 1 || (10#$major == 1 && 10#$minor >= 62))); then
    return 0
  fi
  fail "--max-delete-size needs rclone $MAX_DELETE_SIZE_SINCE or later; the installed rclone is $major.$minor.$patch; nothing was synced"
}

# check_environment_override REMOTE: refuse when the environment sets any option of REMOTE. rclone
# docs, "Config file": the variable is "RCLONE_CONFIG_ + name of remote + _ + name of config file
# option" made "all uppercase", and "Precedence": remote-specific environment variables are read
# before the config file, so they override what `rclone listremotes --long` reports (measured with
# rclone 1.60.1: RCLONE_CONFIG_CR_TYPE=local left it reading "cr: crypt"). The names are read from
# `env`, as rclone gets them: bash does not list a name such as RCLONE_CONFIG_MY-R_TYPE (`compgen
# -e`), yet passes it on. A value holding a newline can only add a line, so it can make this refuse,
# never miss a name.
check_environment_override() {
  local prefix="RCLONE_CONFIG_${1^^}_" listing line rc=0
  local -a found=()
  listing="$(env)" || rc=$?
  ((rc == 0)) || fail "env failed (exit $rc); cannot tell whether the environment overrides remote $1"
  [[ $'\n'$listing == *$'\n'PATH=* ]] ||
    fail "env printed no PATH; cannot read the environment rclone would get"
  while IFS= read -r line; do
    [[ $line != "$prefix"* ]] || found+=("${line%%=*}")
  done <<<"$listing"
  ((${#found[@]} == 0)) ||
    fail "destination remote $1: the environment overrides its configuration (${found[*]}), so its encryption cannot be checked (pass --allow-unencrypted)"
}

# check_crypt_destination: DST's remote must be of type crypt in `rclone listremotes --long`, named
# plainly (no connection string) and not overridden by the environment.
check_crypt_destination() {
  local remote remotes rc line name type
  ((ALLOW_UNENCRYPTED == 0)) || {
    warn "destination encryption not checked: --allow-unencrypted"
    return 0
  }
  is_local "$DST" && fail "destination $DST is a local path, not an rclone crypt remote (pass --allow-unencrypted to mirror there)"
  remote="${DST%%:*}"
  [[ -n $remote ]] ||
    fail "destination $DST is an on-the-fly backend whose encryption cannot be checked (pass --allow-unencrypted)"
  # rclone docs, "Connection strings": remote,parameter=value:path "can apply to modify existing
  # remotes", type included (measured with rclone 1.60.1: cr,type=local:DIR wrote plain text), so
  # the configured type of the name before "," proves nothing.
  [[ $remote != *,* ]] ||
    fail "destination $DST is a connection string, whose options override the remote's configuration, so its encryption cannot be checked (pass --allow-unencrypted)"
  check_environment_override "$remote"
  rc=0
  remotes="$(rclone listremotes --long)" || rc=$?
  if ((rc != 0)); then
    name="$(rclone_status_name "$rc")"
    fail "rclone listremotes failed ($name)"
  fi
  while read -r line; do
    name="${line%%:*}"
    type="${line#*:}"
    type="${type//[[:space:]]/}"
    if [[ $name == "$remote" ]]; then
      [[ $type == crypt ]] && return 0
      fail "destination remote $remote: is of type $type, not crypt (pass --allow-unencrypted to mirror there)"
    fi
  done <<<"$remotes"
  fail "destination remote $remote: is not in rclone's configuration"
}

# check_restic_source: a local restic repository holds a config file.
check_restic_source() {
  is_local "$SRC" || return 0
  [[ -f "$SRC/config" ]] || fail "source $SRC is not a restic repository (no config file); nothing was copied"
}

# rclone_status_name STATUS: rclone's documented name for an exit status (docs, "List of exit
# codes"). 1 and 2 swapped meaning in later releases; both are errors either way.
rclone_status_name() {
  case "$1" in
    0) printf 'success' ;;
    1 | 2) printf 'syntax, usage or uncategorised error (exit %s)' "$1" ;;
    3) printf 'directory not found (exit 3)' ;;
    4) printf 'file not found (exit 4)' ;;
    5) printf 'temporary error that more retries might fix (exit 5)' ;;
    6) printf 'less serious errors (exit 6)' ;;
    7) printf 'fatal error, which includes reaching --max-delete (exit 7)' ;;
    8) printf 'transfer limit reached (exit 8)' ;;
    9) printf 'successful, no files transferred (exit 9)' ;;
    10) printf 'duration limit reached (exit 10)' ;;
    *) printf 'an undocumented exit status %s' "$1" ;;
  esac
}

# restic_status_name STATUS: restic's documented name (docs, "Exit codes" in Scripting).
restic_status_name() {
  case "$1" in
    0) printf 'success' ;;
    1) printf 'command failed (exit 1)' ;;
    2) printf 'Go runtime error (exit 2)' ;;
    3) printf 'could not read some source data (exit 3)' ;;
    10) printf 'repository does not exist (exit 10)' ;;
    11) printf 'failed to lock repository (exit 11)' ;;
    12) printf 'wrong password (exit 12)' ;;
    130) printf 'cancelled (exit 130)' ;;
    *) printf 'an undocumented exit status %s, treated as a failure' "$1" ;;
  esac
}

# ---------------- rclone mode ----------------
sync_rclone() {
  local rc=0 name
  local -a opts=(
    sync
    --stats-one-line
    --stats=15s
    --log-level=INFO
    "--log-file=$LOG_FILE"
    --retries=10
    --low-level-retries=20
    --delete-after
    "--max-delete=$MAX_DELETE"
  )
  [[ -z $MAX_DELETE_SIZE ]] || opts+=("--max-delete-size=$MAX_DELETE_SIZE")
  [[ -z $TRANSFERS ]] || opts+=("--transfers=$TRANSFERS")
  [[ -z $BWLIMIT ]] || opts+=("--bwlimit=$BWLIMIT")
  would_run && opts+=(--dry-run)
  rclone "${opts[@]}" -- "$SRC" "$DST" || rc=$?
  report_set_count transport_exit "$rc"
  name="$(rclone_status_name "$rc")"
  case "$rc" in
    0 | 9) note "rclone: $name" ;;
    *) fail "rclone sync failed: $name; see $LOG_FILE" ;;
  esac
}

# ---------------- restic mode ----------------
sync_restic() {
  local rc=0 name
  local -a opts=("--repo=$DST" copy "--from-repo=$SRC")
  [[ -z $RESTIC_FROM_PASSWORD_FILE ]] || opts+=("--from-password-file=$RESTIC_FROM_PASSWORD_FILE")
  if would_run; then
    note "DRY-RUN: restic copy has no dry run; would run: restic ${opts[*]}"
    return 0
  fi
  restic "${opts[@]}" || rc=$?
  report_set_count transport_exit "$rc"
  name="$(restic_status_name "$rc")"
  case "$rc" in
    0) note "restic: $name" ;;
    130) fail "restic copy was $name" 130 ;;
    *) fail "restic copy failed: $name" ;;
  esac
}

main() {
  args_parse_common "$@"
  parse_local_flags "${ARGS_REMAINING[@]+"${ARGS_REMAINING[@]}"}"
  validate_args

  trap_init
  log_init "$SCRIPT_NAME"
  report_init "$SCRIPT_NAME" "backup"
  report_set_param mode "$MODE"
  report_set_param src "$SRC"
  report_set_param dst "$DST"
  report_set_param bwlimit "$BWLIMIT"
  report_set_param transfers "$TRANSFERS"
  report_set_param max_delete "$MAX_DELETE"
  report_set_param max_delete_size "$MAX_DELETE_SIZE"
  report_set_param marker "$MARKER"
  report_set_param dry_run "$DRY_RUN"

  dry_run_banner
  note "off-site sync via $MODE: $SRC -> $DST"
  have "$MODE" || fail "$MODE not installed"

  check_marker
  case "$MODE" in
    rclone)
      check_rclone_supports_max_delete_size
      check_rclone_source
      check_crypt_destination
      sync_rclone
      ;;
    restic)
      check_restic_source
      sync_restic
      ;;
  esac

  if would_run; then
    report_finalize dry-run 0
  else
    report_finalize success 0
  fi
  if [[ -n $JSON_REPORT_PATH ]]; then
    report_emit "$JSON_REPORT_PATH"
    note "wrote report to $JSON_REPORT_PATH"
  fi
}

main "$@"
