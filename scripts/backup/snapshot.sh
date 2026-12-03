#!/usr/bin/env bash
#
# Purpose: restic/borg-agnostic snapshot wrapper with retention policies
# Tags: backup, restic, borg, retention
# Deps-Required:
# Deps-Optional: restic borg
# OS: both
# Status: held
# Held-Reason: restic retention selects snapshots by a path they include, so it can forget one that also covers another path.
#
# Description:
#   Single-command snapshot for the two recommended backup tools
#   (restic + borg), with a unified retention-policy interface and a
#   schema-v1 JSON report. Behind the scenes, this is a thin wrapper that
#   invokes the right `backup`/`create` and `forget`/`prune` commands for
#   the chosen tool.
#
#   Retention only ever touches this script's own backup set, named by
#   --tag (required with any --keep-* flag):
#   - restic: snapshots are taken with --tag TAG and --host (uname -n), and
#     `restic forget` is limited to that tag, that host and the --source
#     paths. Without the limit, restic applies the policy to every
#     host/paths group in the repository.
#   - borg: archives are named TAG-<UTC timestamp>, and `borg prune` is
#     limited with --glob-archives to TAG followed by a timestamp, so
#     neither other tags nor a tag that merely starts with TAG are pruned.
#     borg's prune documentation: "By default, prune applies to all
#     archives in the repository unless you restrict its operation".
#
#   --dry-run passes each tool's own --dry-run (restic backup and forget,
#   borg create and prune) and skips `borg compact`. Passwords come from
#   the tools' own environment variables (RESTIC_PASSWORD*,
#   BORG_PASSPHRASE / BORG_PASSCOMMAND / BORG_PASSPHRASE_FD); the script
#   never reads them.
#
#   Why have a wrapper at all when restic / borg already work?
#   - Uniform CLI: one set of flags whether you run restic or borg today.
#   - JSON report: every run emits a machine-readable record.
#   - Pre-flight integration: --preflight runs the companion preflight.sh (held)
#     first and takes no snapshot unless it passes.
#   - Retention as flags, not config.
#
# Examples:
#   snapshot.sh --tool restic --repo /backups/restic --source /home \
#               --tag laptop --keep-daily 7 --keep-weekly 4
#   snapshot.sh --tool borg --repo /backups/borg --source /etc \
#               --tag config --keep-daily 30 --no-prune
#
# Exit codes:
#   0   snapshot taken (and retention applied, when asked)
#   2   invalid arguments, a missing tool, a preflight that did not pass, or
#       a tool that failed or finished with warnings (named in the log)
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

TOOL=""
REPO=""
SOURCES=()
TAG=""
EXCLUDES=()
KEEP_DAILY=""
KEEP_WEEKLY=""
KEEP_MONTHLY=""
KEEP_YEARLY=""
NO_PRUNE=0
RUN_PREFLIGHT=0
HOST_NAME=""
# The --keep-* flags given, as tool arguments (--keep-daily=7 ...).
KEEP_ARGS=()
# The tools' own dry-run flag, set when --dry-run is.
DRY_ARGS=()

usage() {
  cat <<USAGE
$SCRIPT_NAME: restic/borg-agnostic snapshot wrapper.

Usage:
  $SCRIPT_NAME --tool restic|borg --repo PATH --source PATH [--source PATH ...]
                [--tag NAME] [--exclude PATTERN ...]
                [--keep-daily N] [--keep-weekly N] [--keep-monthly N] [--keep-yearly N]
                [--no-prune] [--preflight] [OPTIONS]

Required:
  --tool restic|borg        Backup tool to drive
  --repo PATH               Repo path (or restic remote like rest:url)
  --source PATH             Source file or directory; pass repeatedly for multiple

Options:
  --tag NAME                Names this backup set: a restic tag, or the borg archive
                            name prefix (NAME-<UTC timestamp>). Letters, digits, '.',
                            '_' and '-'. Required with any --keep-* flag: retention
                            only considers this set's snapshots.
  --exclude PATTERN         Exclusion pattern; pass repeatedly
  --keep-daily N            Retain last N daily snapshots
  --keep-weekly N           Retain last N weekly snapshots
  --keep-monthly N          Retain last N monthly snapshots
  --keep-yearly N           Retain last N yearly snapshots
  --no-prune                Forget (restic) or prune (borg) without reclaiming
                            space (no restic --prune, no borg compact)
  --preflight               Run preflight.sh (held) first; take no snapshot unless it
                            exits 0

Universal options:
  -h, --help, --version, -n / --dry-run, --json-report=PATH, --log-level=LEVEL

  --dry-run passes the tools' own --dry-run and skips borg compact.

Exit status: 0 done, 2 not done or done with warnings (see the log), 130 interrupted.
USAGE
}

# The options that take their value as the next word: args_parse_common never reads that
# value as a universal flag.
args_value_options --exclude --keep-daily --keep-monthly --keep-weekly --keep-yearly --repo \
  --source --tag --tool

parse_local_flags() {
  while [[ $# -gt 0 ]]; do
    case "$1" in
      --tool | --repo | --source | --tag | --exclude | --keep-daily | --keep-weekly | \
        --keep-monthly | --keep-yearly)
        require_value "$@"
        set_value "$1" "$2"
        shift 2
        ;;
      --tool=* | --repo=* | --source=* | --tag=* | --exclude=* | --keep-daily=* | \
        --keep-weekly=* | --keep-monthly=* | --keep-yearly=*)
        set_value "${1%%=*}" "${1#*=}"
        shift
        ;;
      --no-prune)
        NO_PRUNE=1
        shift
        ;;
      --preflight)
        RUN_PREFLIGHT=1
        shift
        ;;
      *) die "unknown argument: $1" ;;
    esac
  done
}

set_value() {
  case "$1" in
    --tool) TOOL="$2" ;;
    --repo) REPO="$2" ;;
    --source) SOURCES+=("$2") ;;
    --tag) TAG="$2" ;;
    --exclude) EXCLUDES+=("$2") ;;
    --keep-daily) KEEP_DAILY="$2" ;;
    --keep-weekly) KEEP_WEEKLY="$2" ;;
    --keep-monthly) KEEP_MONTHLY="$2" ;;
    --keep-yearly) KEEP_YEARLY="$2" ;;
  esac
}

validate_retention() {
  local name value
  for name in daily weekly monthly yearly; do
    case "$name" in
      daily) value="$KEEP_DAILY" ;;
      weekly) value="$KEEP_WEEKLY" ;;
      monthly) value="$KEEP_MONTHLY" ;;
      yearly) value="$KEEP_YEARLY" ;;
    esac
    [[ -n $value ]] || continue
    require_integer "--keep-$name" "$value" 1
    KEEP_ARGS+=("--keep-$name=$value")
  done
  if ((${#KEEP_ARGS[@]} > 0)) && [[ -z $TAG ]]; then
    die "--keep-* needs --tag, which names the snapshots retention may remove"
  fi
}

validate_args() {
  local i src dir abs
  [[ -n $TOOL ]] || die "--tool is required (restic or borg)"
  require_choice --tool "$TOOL" restic borg
  [[ -n $REPO ]] || die "--repo is required"
  # A repository host (sftp:, ssh://, user@host:) restic or borg hands to ssh must not read as
  # an option (targets.sh).
  require_remote --repo "$REPO"
  ((${#SOURCES[@]} > 0)) || die "at least one --source is required"
  if [[ -n $TAG && ! $TAG =~ ^[A-Za-z0-9._-]+$ ]]; then
    die "--tag may hold only letters, digits, '.', '_' and '-', got: $TAG"
  fi
  # Each source made absolute without resolving links, as restic records it, so that
  # forget's --path matches what backup stored.
  for i in "${!SOURCES[@]}"; do
    src="${SOURCES[$i]}"
    [[ -e $src ]] || die "--source does not exist: $src"
    if [[ -d $src ]]; then
      abs="$(cd -- "$src" && pwd)" || die "cannot enter --source $src"
    else
      dir="."
      [[ $src != */* ]] || dir="${src%/*}"
      dir="$(cd -- "${dir:-/}" && pwd)" || die "cannot enter the directory of --source $src"
      abs="${dir%/}/${src##*/}"
    fi
    SOURCES[i]="$abs"
  done
  validate_retention
}

# tool_status_name TOOL STATUS: the tool's documented meaning of an exit status (restic:
# "Exit codes" in the scripting documentation and `restic backup --help`; borg: "Return codes"
# in the general usage documentation).
tool_status_name() {
  case "$1:$2" in
    *:0) printf 'success' ;;
    restic:1) printf 'command failed (exit 1)' ;;
    restic:2) printf 'Go runtime error (exit 2)' ;;
    restic:3) printf 'incomplete: some source data could not be read, or forget could not remove some snapshots (exit 3)' ;;
    restic:10) printf 'repository does not exist (exit 10)' ;;
    restic:11) printf 'failed to lock repository (exit 11)' ;;
    restic:12) printf 'wrong password (exit 12)' ;;
    borg:1) printf 'finished with a warning: check the log, files may be missing (exit 1)' ;;
    borg:2) printf 'error (exit 2)' ;;
    *:130 | borg:143) printf 'interrupted (exit %s)' "$2" ;;
    borg:*)
      if (($2 >= 3 && $2 <= 99)); then
        printf 'specific error (exit %s)' "$2"
      elif (($2 >= 100 && $2 <= 127)); then
        printf 'specific warning (exit %s)' "$2"
      else
        printf 'undocumented exit status %s' "$2"
      fi
      ;;
    *) printf 'undocumented exit status %s' "$2" ;;
  esac
}

# run_tool STEP COMMAND...: run COMMAND; on any status but 0, end the run with the status
# named. An interrupted tool ends the run with 130, every other failure with 2.
run_tool() {
  local step="$1" rc=0 name
  shift
  "$@" || rc=$?
  report_set_count "${step//[^a-z]/_}_exit" "$rc"
  ((rc == 0)) && return 0
  name="$(tool_status_name "$TOOL" "$rc")"
  case "$rc" in
    130 | 143) fail "$TOOL $step was $name" 130 ;;
    *) fail "$TOOL $step: $name" ;;
  esac
}

# ---------------- restic ----------------
restic_backup() {
  local -a args=("--repo=$REPO" backup "--host=$HOST_NAME")
  local pat
  [[ -z $TAG ]] || args+=("--tag=$TAG")
  for pat in "${EXCLUDES[@]+"${EXCLUDES[@]}"}"; do
    args+=("--exclude=$pat")
  done
  args+=("${DRY_ARGS[@]+"${DRY_ARGS[@]}"}" -- "${SOURCES[@]}")
  run_tool backup restic "${args[@]}"
}

restic_forget() {
  local src
  if ((${#KEEP_ARGS[@]} == 0)); then
    note "no retention flags given; skipping forget"
    return 0
  fi
  local -a args=("--repo=$REPO" forget "--tag=$TAG" "--host=$HOST_NAME")
  for src in "${SOURCES[@]}"; do
    args+=("--path=$src")
  done
  args+=("${KEEP_ARGS[@]}")
  if would_run; then
    args+=(--dry-run)
  elif ((NO_PRUNE == 0)); then
    args+=(--prune)
  fi
  run_tool forget restic "${args[@]}"
}

# ---------------- borg ----------------
borg_backup() {
  local archive stamp pat
  stamp="$(now_iso)"
  # The tag is a prefix: the prune glob below matches TAG followed by exactly this timestamp.
  archive="${TAG:+$TAG-}${stamp//:/-}"
  local -a args=(create)
  for pat in "${EXCLUDES[@]+"${EXCLUDES[@]}"}"; do
    args+=("--exclude=$pat")
  done
  args+=("${DRY_ARGS[@]+"${DRY_ARGS[@]}"}" -- "$REPO::$archive" "${SOURCES[@]}")
  run_tool create borg "${args[@]}"
}

borg_prune() {
  if ((${#KEEP_ARGS[@]} == 0)); then
    note "no retention flags given; skipping prune"
    return 0
  fi
  # A '?' per timestamp character: "config-*" would also match a tag "config-old".
  local -a args=(prune --list "--glob-archives=$TAG-????-??-??T??-??-??Z" "${KEEP_ARGS[@]}")
  args+=("${DRY_ARGS[@]+"${DRY_ARGS[@]}"}" -- "$REPO")
  run_tool prune borg "${args[@]}"
  if would_run; then
    note "dry run: borg compact skipped"
  elif ((NO_PRUNE == 0)); then
    run_tool compact borg compact -- "$REPO"
  fi
}

# ---------------- preflight integration (preflight.sh is held) ----------------
run_preflight() {
  ((RUN_PREFLIGHT)) || return 0
  local pf="$SCRIPT_DIR/preflight.sh" rc=0
  [[ -x $pf ]] || fail "--preflight was asked for, but $pf is missing or not executable"
  note ">>> running preflight.sh"
  local -a pf_args=(--dest "$REPO" --tool "$TOOL" --repo "$REPO" --no-free-check)
  would_run && pf_args+=(--dry-run)
  "$pf" "${pf_args[@]}" || rc=$?
  case "$rc" in
    0) note "preflight: OK" ;;
    1) fail "preflight found a problem (exit 1); no snapshot taken" ;;
    130) fail "preflight was interrupted; no snapshot taken" 130 ;;
    *) fail "preflight could not check everything (exit $rc); no snapshot taken" ;;
  esac
}

main() {
  args_parse_common "$@"
  parse_local_flags "${ARGS_REMAINING[@]+"${ARGS_REMAINING[@]}"}"
  validate_args
  HOST_NAME="$(uname -n)"

  trap_init
  log_init "$SCRIPT_NAME"
  report_init "$SCRIPT_NAME" "backup"
  report_set_param tool "$TOOL"
  report_set_param repo "$REPO"
  report_set_param sources "${SOURCES[*]}"
  report_set_param tag "$TAG"
  report_set_param dry_run "$DRY_RUN"
  report_set_param keep_daily "$KEEP_DAILY"
  report_set_param keep_weekly "$KEEP_WEEKLY"
  report_set_param keep_monthly "$KEEP_MONTHLY"
  report_set_param keep_yearly "$KEEP_YEARLY"

  dry_run_banner
  would_run && DRY_ARGS=(--dry-run)
  note "snapshot via $TOOL -> $REPO (sources: ${SOURCES[*]})"

  run_preflight
  have "$TOOL" || fail "$TOOL not installed"

  case "$TOOL" in
    restic)
      restic_backup
      restic_forget
      ;;
    borg)
      borg_backup
      borg_prune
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
