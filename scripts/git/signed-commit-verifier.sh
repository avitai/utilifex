#!/usr/bin/env bash
#
# Purpose: verify every commit in a range is GPG/SSH-signed
# Tags: git, signing, security, verification
# Deps-Required: git
# Deps-Optional:
# OS: both
# Status: held
# Held-Reason: `--since` stops at the first older commit, so a commit behind a backdated one is not checked.
#
# Description:
#   Walk every commit in a range (default: BASE..HEAD where BASE is
#   `main`) and read git's signature status for it (the `%G?` letter of
#   git-log(1)). Each commit lands in one of five buckets: "good" (G),
#   "untrusted" (U: a good signature of unknown validity), "unsigned"
#   (N), "bad" (B, or a good signature that has expired, X, was made by
#   an expired key, Y, or by a revoked key, R) and "unchecked" (E: the
#   signature cannot be checked, for example the key is missing).
#
#   Exits 1 if any commit violates the policy, 0 otherwise. Pass
#   --allow-untrusted to relax to "good or untrusted-but-valid" and
#   --tolerate-unsigned to ignore unsigned commits during incremental
#   adoption of commit signing. An "unchecked" commit, or a letter
#   git-log(1) does not list, means the check could not be made: exit 2.
#   The script changes nothing, so --dry-run does not change the result.
#
# Examples:
#   signed-commit-verifier.sh                        # verify main..HEAD
#   signed-commit-verifier.sh --range origin/main..HEAD
#   signed-commit-verifier.sh --since "2026-01-01" --tolerate-unsigned
#   signed-commit-verifier.sh --allow-untrusted --json-report=/tmp/sigs.json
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
. "$LIB_BASH/git.sh"

BASE="main"
RANGE=""
SINCE=""
ALLOW_UNTRUSTED=0
TOLERATE_UNSIGNED=0

usage() {
  cat <<USAGE
$SCRIPT_NAME: verify every commit in a range is signed.

Usage:
  $SCRIPT_NAME [--range RANGE | --since DATE | --base BRANCH]
                [--allow-untrusted] [--tolerate-unsigned] [OPTIONS]

Selecting which commits to check (highest precedence first):
  --range A..B               Verify commits in this revision range
  --since "2026-01-01"       Verify commits since the given date
  --base BRANCH              Verify commits in BASE..HEAD (default: main)

Policy:
  --allow-untrusted          Treat valid-but-untrusted signatures as OK
  --tolerate-unsigned        Treat unsigned commits as OK (incremental adoption)

Universal options:
  -h, --help, --version, -n / --dry-run, --json-report=PATH, --log-level=LEVEL

Exit codes:
  0   every commit met the policy
  1   at least one commit failed the policy
  2   wrong inputs, not in a git repo, unknown range, or a signature
      that could not be checked (git's %G? letter E, e.g. missing key)

The script changes nothing; --dry-run does not change the result.
USAGE
}

# The options that take their value as the next word: args_parse_common never reads that
# value as a universal flag.
args_value_options --base --range --since

parse_local_flags() {
  local args=("$@")
  set -- "${args[@]+"${args[@]}"}"
  while [[ $# -gt 0 ]]; do
    case "$1" in
      --range)
        require_value "$@"
        RANGE="$2"
        shift 2
        ;;
      --range=*)
        RANGE="${1#*=}"
        [[ -n $RANGE ]] || die "option --range: empty value"
        shift
        ;;
      --since)
        require_value "$@"
        SINCE="$2"
        shift 2
        ;;
      --since=*)
        SINCE="${1#*=}"
        [[ -n $SINCE ]] || die "option --since: empty value"
        shift
        ;;
      --base)
        require_value "$@"
        BASE="$2"
        shift 2
        ;;
      --base=*)
        BASE="${1#*=}"
        shift
        ;;
      --allow-untrusted)
        ALLOW_UNTRUSTED=1
        shift
        ;;
      --tolerate-unsigned)
        TOLERATE_UNSIGNED=1
        shift
        ;;
      *) die "Unknown arg: $1" ;;
    esac
  done
}

# Map git's signature status letter (%G?, git-log(1)) onto the buckets.
#   G  good (valid) signature                          -> "good"
#   U  good signature with unknown validity            -> "untrusted"
#   N  no signature                                    -> "unsigned"
#   B  bad; X expired signature; Y expired key; R revoked key -> "bad"
#   E  "the signature cannot be checked (e.g. missing key)" -> "unchecked"
#   anything else is not a letter git documents         -> "unknown"
classify() {
  case "$1" in
    G) printf 'good' ;;
    U) printf 'untrusted' ;;
    N) printf 'unsigned' ;;
    B | X | Y | R) printf 'bad' ;;
    E) printf 'unchecked' ;;
    *) printf 'unknown' ;;
  esac
}

# rev_args_for_selection: the `git log` arguments for --range, --since or --base. The
# revision comes after --end-of-options (gitcli(7)) so a value such as "--output=FILE"
# is a revision git refuses, never an option, and `--` ends it before any path.
REV_ARGS=()
rev_args_for_selection() {
  REV_ARGS=(--no-decorate --pretty=tformat:%H%x09%G?%x09%aN%x09%s)
  if [[ -n $RANGE ]]; then
    REV_ARGS+=(--end-of-options "$RANGE" --)
  elif [[ -n $SINCE ]]; then
    REV_ARGS+=(--since="$SINCE" --end-of-options HEAD --)
  else
    local rc=0
    git rev-parse --verify --quiet "refs/heads/$BASE" >/dev/null || rc=$?
    # git-rev-parse(1), --quiet: "exit with non-zero status silently" for an invalid name.
    ((rc == 0)) || fail "base branch '$BASE' does not exist"
    REV_ARGS+=(--end-of-options "$BASE..HEAD" --)
  fi
}

declare -A COUNT=([total]=0 [good]=0 [untrusted]=0 [unsigned]=0 [bad]=0 [unchecked]=0)
VIOLATIONS=()
UNCHECKABLE=()

# tally LOG: count each commit of LOG into its bucket and collect what breaks the policy.
tally() {
  local sha code author subject bucket
  while IFS=$'\t' read -r sha code author subject; do
    [[ -z $sha ]] && continue
    COUNT[total]=$((COUNT[total] + 1))
    bucket="$(classify "$code")"
    note "  ${sha:0:12} [$bucket] ${author} :: ${subject}"
    case "$bucket" in
      good) ;;
      untrusted)
        ((ALLOW_UNTRUSTED)) || VIOLATIONS+=("$sha untrusted (unknown signer): $subject")
        ;;
      unsigned)
        ((TOLERATE_UNSIGNED)) || VIOLATIONS+=("$sha unsigned: $subject")
        ;;
      bad) VIOLATIONS+=("$sha bad signature ($code): $subject") ;;
      unchecked) UNCHECKABLE+=("$sha signature cannot be checked (E, e.g. missing key): $subject") ;;
      *)
        UNCHECKABLE+=("$sha unknown signature status '$code' from git log: $subject")
        continue
        ;;
    esac
    COUNT[$bucket]=$((COUNT[$bucket] + 1))
  done <<<"$1"
}

main() {
  args_parse_common "$@"
  parse_local_flags "${ARGS_REMAINING[@]+"${ARGS_REMAINING[@]}"}"

  require git
  trap_init
  log_init "$SCRIPT_NAME"
  report_init "$SCRIPT_NAME" "git"
  report_set_param base "$BASE"
  report_set_param range "$RANGE"
  report_set_param since "$SINCE"
  report_set_param allow_untrusted "$ALLOW_UNTRUSTED"
  report_set_param tolerate_unsigned "$TOLERATE_UNSIGNED"
  report_set_param dry_run "$DRY_RUN"

  local rc=0
  git_require_repository
  rev_args_for_selection

  note "verifying signatures..."
  # Read the log before the loop: fed through a process substitution, a failing
  # `git log` (an unknown range) leaves the loop empty and looks like success.
  # git-log(1) documents no exit statuses: anything but 0 is a failed listing.
  local log_out
  log_out="$(git log "${REV_ARGS[@]}")" || rc=$?
  ((rc == 0)) || fail "could not list commits for '${REV_ARGS[*]:2}' (git log exited $rc)"
  tally "$log_out"

  local key
  for key in total good untrusted unsigned bad unchecked; do
    report_set_count "$key" "${COUNT[$key]}"
  done
  report_set_count violations "${#VIOLATIONS[@]}"
  note "summary: ${COUNT[total]} checked | good=${COUNT[good]} untrusted=${COUNT[untrusted]}" \
    "unsigned=${COUNT[unsigned]} bad=${COUNT[bad]} unchecked=${COUNT[unchecked]}"

  local v
  for v in "${VIOLATIONS[@]+"${VIOLATIONS[@]}"}"; do
    warn "  $v"
    report_add_error "$v"
  done
  if ((${#UNCHECKABLE[@]} > 0)); then
    for v in "${UNCHECKABLE[@]}"; do
      warn "  $v"
      report_add_error "$v"
    done
    fail "${#UNCHECKABLE[@]} commit(s) whose signature could not be checked"
  fi
  if ((${#VIOLATIONS[@]} > 0)); then
    warn "policy violations: ${#VIOLATIONS[@]}"
    report_finalize failure 1
    rc=1
  else
    report_finalize success 0
  fi
  if [[ -n $JSON_REPORT_PATH ]]; then
    report_emit "$JSON_REPORT_PATH"
    note "wrote report to $JSON_REPORT_PATH"
  fi
  return "$rc"
}

main "$@"
