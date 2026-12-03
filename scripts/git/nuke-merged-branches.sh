#!/usr/bin/env bash
#
# Purpose: delete local and remote branches that have been merged to main
# Tags: git, branches, cleanup, hygiene
# Deps-Required: git
# Deps-Optional:
# OS: both
# Status: released
#
# Description:
#   Find every branch (local and/or remote) whose tip is reachable from
#   the base branch (default `main`) and delete it. Skips:
#
#     - Any branch checked out in a worktree, the current one included
#     - The base branch itself
#     - Anything matching --protect PATTERN (multiple allowed; supports
#       glob patterns like "release/*")
#
#   By default, only LOCAL branches are deleted. Pass --remote to also
#   delete merged branches of --remote-name (checked to be a configured
#   remote). With --remote the script first runs `git fetch --prune` on
#   that remote, --dry-run included (it updates only remote-tracking refs),
#   so nothing is judged from a stale ref. A remote branch counts as merged
#   when its fetched tip is reachable from the remote's own base
#   (REMOTE/BASE), never from an unpushed local one. Each one is deleted
#   with `git push --force-with-lease=refs/heads/B:SHA -- REMOTE
#   :refs/heads/B`, so the remote deletes it only while it still points at
#   the commit judged merged; a branch moved since is kept and the run
#   exits 2. The remote's default branch (its HEAD, read with `git
#   ls-remote --symref`) is never deleted. Pass --dry-run to print the list
#   without deleting anything.
#
#   Safety rails:
#     - Refuses to run if the working tree is dirty (use --force to
#       override).
#     - Always uses `git branch -d` (NOT -D) for local: git's own
#       merge check is the final gate.
#
#   A deletion git refuses is reported and the remaining branches are
#   still processed; the run then exits 2. A failure to read the
#   repository (the branch listing, `git status`) stops the run with
#   exit 2 before anything is deleted. Needs git 2.23 or later (the
#   `worktreepath` field of `git for-each-ref`).
#
# Examples:
#   nuke-merged-branches.sh --base main
#   nuke-merged-branches.sh --base main --remote --remote-name origin
#   nuke-merged-branches.sh --protect 'release/*' --protect 'wip-*' --dry-run
#
# Exit codes:
#   0  every merged branch found was deleted (or, with --dry-run, listed)
#   2  invalid arguments, not in a work tree, a dirty tree, a git command
#      that failed, or a deletion git refused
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
. "$LIB_BASH/git.sh"

BASE="main"
REMOTE_NAME="origin"
DELETE_REMOTE=0
FORCE_DIRTY=0
PROTECT_PATTERNS=()

# Filled by collect_candidates.
LOCAL_TO_DELETE=()
REMOTE_TO_DELETE=()
SKIPPED=()
# Filled by load_merged_refs: one "FLAG SHA REFNAME" line per merged ref, where FLAG
# is W for a branch checked out in a worktree and - otherwise.
MERGED_REFS=()
# The remote's default branch, read by read_remote_default with --remote.
REMOTE_DEFAULT=""
# The commit each remote candidate was judged merged at, parallel to REMOTE_TO_DELETE.
REMOTE_TO_DELETE_SHA=()
FAILURES=()
LOCAL_DELETED=0
REMOTE_DELETED=0

usage() {
  cat <<USAGE
$SCRIPT_NAME: delete branches merged into the base branch.

Usage:
  $SCRIPT_NAME [--base BRANCH] [--remote] [--remote-name NAME]
                [--protect PATTERN ...] [--force] [OPTIONS]

Options:
  --base BRANCH               Base branch (default: main)
  --remote                    Also delete merged REMOTE branches: fetches the
                              remote first (git fetch --prune, also under
                              --dry-run), judges each branch against the
                              remote's BASE, deletes it with a lease on the
                              commit judged merged, and never deletes the
                              remote's default branch (its HEAD)
  --remote-name NAME          Remote name (default: origin)
  --protect PATTERN           Skip branches matching glob; pass repeatedly
  --force                     Run even if the working tree is dirty

Branches checked out in any worktree are never deleted. A deletion git
refuses, a remote branch that moved after the fetch (the lease rejected)
included, is reported, the rest still run, and the exit status is 2.

Universal options:
  -h, --help, --version, -n / --dry-run, --json-report=PATH, --log-level=LEVEL

Exit codes:
  0   every merged branch found was deleted (or listed, with --dry-run)
  2   invalid arguments, not in a work tree, dirty tree, a git command
      failed, or a deletion was refused
USAGE
}

# The options that take their value as the next word: args_parse_common never reads that
# value as a universal flag.
args_value_options --base --protect --remote-name

parse_local_flags() {
  local args=("$@")
  set -- "${args[@]+"${args[@]}"}"
  while [[ $# -gt 0 ]]; do
    case "$1" in
      --base)
        require_value "$@"
        BASE="$2"
        shift 2
        ;;
      --base=*)
        BASE="${1#*=}"
        shift
        ;;
      --remote)
        DELETE_REMOTE=1
        shift
        ;;
      --remote-name)
        require_value "$@"
        REMOTE_NAME="$2"
        shift 2
        ;;
      --remote-name=*)
        REMOTE_NAME="${1#*=}"
        shift
        ;;
      --protect)
        require_value "$@"
        PROTECT_PATTERNS+=("$2")
        shift 2
        ;;
      --protect=*)
        PROTECT_PATTERNS+=("${1#*=}")
        shift
        ;;
      --force)
        FORCE_DIRTY=1
        shift
        ;;
      --)
        # The end of the options (lib/bash/args.sh keeps it): every word after it is an
        # operand, and this script takes none.
        shift
        (($# == 0)) || die "this script takes no operand; got '$1' after --"
        ;;
      *) die "Unknown arg: $1" ;;
    esac
  done
}

is_protected() {
  local name="$1" pat
  [[ $name == "$BASE" ]] && return 0
  for pat in "${PROTECT_PATTERNS[@]+"${PROTECT_PATTERNS[@]}"}"; do
    # shellcheck disable=SC2053 # the pattern is a glob on purpose
    [[ $name == $pat ]] && return 0
  done
  return 1
}

# check_repository: a work tree, the base branch, the remote, and a clean tree.
check_repository() {
  local rc=0
  git_require_work_tree

  rc=0
  git rev-parse --verify --quiet "refs/heads/$BASE" >/dev/null || rc=$?
  # git-rev-parse(1), --quiet: "exit with non-zero status silently" when the name is not valid.
  ((rc == 0)) || fail "base branch '$BASE' does not exist"

  if ((DELETE_REMOTE)); then
    git_require_remote "$REMOTE_NAME"
    fetch_remote
    read_remote_default
    rc=0
    git rev-parse --verify --quiet "refs/remotes/$REMOTE_NAME/$BASE" >/dev/null || rc=$?
    ((rc == 0)) || fail "the remote $REMOTE_NAME has no branch '$BASE' to judge its branches against"
  fi

  if ((FORCE_DIRTY == 0)) && ! git_tree_is_clean; then
    fail "working tree is dirty (use --force to override)"
  fi
}

# fetch_remote: bring the remote-tracking refs up to date, so no branch is judged from a stale
# one. git-fetch(1), --prune: "Before fetching, remove any remote-tracking references that no
# longer exist on the remote". It changes only refs/remotes/REMOTE/, so it runs under --dry-run.
fetch_remote() {
  local err rc=0
  err="$(git fetch --prune --no-tags -- "$REMOTE_NAME" 2>&1 >/dev/null)" || rc=$?
  ((rc == 0)) || fail "git fetch $REMOTE_NAME failed (exit $rc): ${err//$'\n'/ }; nothing was deleted"
}

# read_remote_default: the branch the remote's HEAD names. git-ls-remote(1), --symref: "show
# the underlying ref pointed by it when showing a symbolic ref", as "ref: refs/heads/B<TAB>HEAD".
read_remote_default() {
  local out rc=0 line
  out="$(git ls-remote --symref -- "$REMOTE_NAME" HEAD)" || rc=$?
  ((rc == 0)) || fail "git ls-remote $REMOTE_NAME failed (exit $rc); nothing was deleted"
  while IFS= read -r line; do
    if [[ $line == "ref: refs/heads/"*$'\tHEAD' ]]; then
      REMOTE_DEFAULT="${line#ref: refs/heads/}"
      REMOTE_DEFAULT="${REMOTE_DEFAULT%$'\tHEAD'}"
    fi
  done <<<"$out"
  [[ -n $REMOTE_DEFAULT ]] ||
    fail "could not read the default branch of $REMOTE_NAME from git ls-remote --symref; nothing was deleted"
  note "remote default branch = $REMOTE_DEFAULT"
}

# load_merged_refs PREFIX MERGED_INTO: every ref under PREFIX merged into MERGED_INTO.
# git-for-each-ref(1) documents no exit statuses: anything but 0 is a failed listing,
# and a run that cannot list what it would delete stops here. Ref names cannot
# contain a newline (git-check-ref-format(1)), so one line per ref is safe.
load_merged_refs() {
  local prefix="$1" merged_into="$2" out rc=0
  out="$(git for-each-ref \
    --format='%(if)%(worktreepath)%(then)W%(else)-%(end) %(objectname) %(refname)' \
    --merged "$merged_into" -- "$prefix")" || rc=$?
  ((rc == 0)) || fail "could not list branches under $prefix (git for-each-ref exited $rc)"
  MERGED_REFS=()
  [[ -z $out ]] && return 0
  mapfile -t MERGED_REFS <<<"$out"
}

collect_candidates() {
  local entry flag ref branch sha
  load_merged_refs refs/heads/ "refs/heads/$BASE"
  for entry in "${MERGED_REFS[@]+"${MERGED_REFS[@]}"}"; do
    flag="${entry%% *}"
    ref="${entry#* * }"
    branch="${ref#refs/heads/}"
    # shellcheck disable=SC2310 # a predicate: its status is the answer, not a failure
    if is_protected "$branch"; then
      [[ $branch == "$BASE" ]] || SKIPPED+=("local:$branch (protected)")
    elif [[ $flag == W ]]; then
      SKIPPED+=("local:$branch (checked out in a worktree)")
    else
      LOCAL_TO_DELETE+=("$branch")
    fi
  done

  ((DELETE_REMOTE)) || return 0
  local prefix="refs/remotes/$REMOTE_NAME/"
  # Merged into the remote's base: a merge that exists only in the local base is not yet on the
  # remote, and the branch is the remote's only copy of those commits.
  load_merged_refs "$prefix" "refs/remotes/$REMOTE_NAME/$BASE"
  for entry in "${MERGED_REFS[@]+"${MERGED_REFS[@]}"}"; do
    sha="${entry#* }"
    sha="${sha%% *}"
    ref="${entry#* * }"
    # The full refname is read and its prefix stripped because `%(refname:short)`
    # abbreviates refs/remotes/REMOTE/HEAD to plain REMOTE.
    branch="${ref#"$prefix"}"
    [[ $branch == "$BASE" || $branch == HEAD ]] && continue
    # shellcheck disable=SC2310 # a predicate: its status is the answer, not a failure
    if [[ $branch == "$REMOTE_DEFAULT" ]]; then
      SKIPPED+=("remote:$REMOTE_NAME/$branch (the remote's default branch)")
    elif is_protected "$branch"; then
      SKIPPED+=("remote:$REMOTE_NAME/$branch (protected)")
    else
      REMOTE_TO_DELETE+=("$branch")
      REMOTE_TO_DELETE_SHA+=("$sha")
    fi
  done
}

# delete_local BRANCH: count the deletion, or record git's refusal and go on.
# git-branch(1) documents no exit statuses, so anything but 0 is a refusal,
# reported with git's own message.
delete_local() {
  local b="$1" err rc=0
  # stdout carries only "Deleted branch ..."; stderr carries the reason for a refusal.
  err="$(git branch -d -- "$b" 2>&1 >/dev/null)" || rc=$?
  if ((rc == 0)); then
    note "deleted local: $b"
    LOCAL_DELETED=$((LOCAL_DELETED + 1))
    return 0
  fi
  warn "could not delete local: $b (git branch exited $rc): ${err//$'\n'/ }"
  FAILURES+=("could not delete local: $b (git branch exited $rc)")
}

# delete_remote BRANCH SHA: as delete_local, for a push of nothing to refs/heads/BRANCH with a
# lease on SHA, the commit judged merged: the remote refuses the deletion ("stale info") when the
# branch has moved since. git-push(1) gives per-ref result flags but no exit statuses.
delete_remote() {
  local b="$1" sha="$2" err rc=0
  err="$(git push "--force-with-lease=refs/heads/$b:$sha" -- "$REMOTE_NAME" ":refs/heads/$b" 2>&1 >/dev/null)" || rc=$?
  if ((rc == 0)); then
    note "deleted remote: $REMOTE_NAME/$b"
    REMOTE_DELETED=$((REMOTE_DELETED + 1))
    return 0
  fi
  warn "could not delete remote: $REMOTE_NAME/$b (git push exited $rc): ${err//$'\n'/ }"
  FAILURES+=("could not delete remote: $REMOTE_NAME/$b (git push exited $rc)")
}

# delete_all: every candidate is attempted; refusals are collected in FAILURES.
delete_all() {
  local b i
  for b in "${LOCAL_TO_DELETE[@]+"${LOCAL_TO_DELETE[@]}"}"; do
    delete_local "$b"
  done
  for i in "${!REMOTE_TO_DELETE[@]}"; do
    delete_remote "${REMOTE_TO_DELETE[i]}" "${REMOTE_TO_DELETE_SHA[i]}"
  done
  report_set_count local_deleted "$LOCAL_DELETED"
  report_set_count remote_deleted "$REMOTE_DELETED"
}

list_would_delete() {
  local b i
  for b in "${LOCAL_TO_DELETE[@]+"${LOCAL_TO_DELETE[@]}"}"; do
    note "DRY-RUN: would run: git branch -d -- $b"
  done
  for i in "${!REMOTE_TO_DELETE[@]}"; do
    b="${REMOTE_TO_DELETE[i]}"
    note "DRY-RUN: would run: git push --force-with-lease=refs/heads/$b:${REMOTE_TO_DELETE_SHA[i]} -- $REMOTE_NAME :refs/heads/$b"
  done
  report_set_count local_would_delete "${#LOCAL_TO_DELETE[@]}"
  report_set_count remote_would_delete "${#REMOTE_TO_DELETE[@]}"
  report_set_count local_deleted 0
  report_set_count remote_deleted 0
}

main() {
  args_parse_common "$@"
  parse_local_flags "${ARGS_REMAINING[@]+"${ARGS_REMAINING[@]}"}"

  require git
  trap_init
  log_init "$SCRIPT_NAME"
  report_init "$SCRIPT_NAME" "git"
  report_set_param base "$BASE"
  report_set_param remote_name "$REMOTE_NAME"
  report_set_param delete_remote "$DELETE_REMOTE"
  report_set_param dry_run "$DRY_RUN"
  report_set_param protect_count "${#PROTECT_PATTERNS[@]}"

  dry_run_banner
  check_repository
  note "base       = $BASE"
  note "remote     = $REMOTE_NAME"
  note "del_remote = $DELETE_REMOTE"

  collect_candidates
  local s
  for s in "${SKIPPED[@]+"${SKIPPED[@]}"}"; do
    note "skipped $s"
  done
  note "merged local branches:  ${#LOCAL_TO_DELETE[@]}"
  note "merged remote branches: ${#REMOTE_TO_DELETE[@]}"
  note "skipped:                ${#SKIPPED[@]}"
  report_set_count skipped "${#SKIPPED[@]}"

  if would_run; then
    list_would_delete
    report_finalize dry-run 0
  else
    delete_all
    report_set_count failed "${#FAILURES[@]}"
    if ((${#FAILURES[@]} > 0)); then
      local f
      for f in "${FAILURES[@]}"; do
        report_add_error "$f"
      done
      fail "${#FAILURES[@]} deletion(s) failed"
    fi
    report_finalize success 0
  fi
  if [[ -n $JSON_REPORT_PATH ]]; then
    report_emit "$JSON_REPORT_PATH"
    note "wrote report to $JSON_REPORT_PATH"
  fi
}

main "$@"
