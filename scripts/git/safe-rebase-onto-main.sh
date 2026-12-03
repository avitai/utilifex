#!/usr/bin/env bash
#
# Purpose: rebase current branch onto main with conflict pre-flight
# Tags: git, rebase, workflow
# Deps-Required: git
# Deps-Optional:
# OS: both
# Status: held
# Held-Reason: on git older than 2.38 the conflict forecast misses modify/delete and binary conflicts.
#
# Description:
#   Rebase the current branch onto a target branch (default `main`)
#   with the safety rails most teams want:
#
#     1. Refuse on a dirty working tree (suggest `git stash`).
#     2. Refuse on the base branch itself.
#     3. Optional fetch first (`--fetch`): rebase onto the fetched
#        REMOTE/BASE, not a stale local copy of BASE.
#     4. Pre-flight conflict probe: `git merge-tree --write-tree`
#        (git 2.38+), or on older git the deprecated three-argument
#        `git merge-tree`. Abort early if the predicted number of
#        conflicting files exceeds --max-conflicts. The probe merges
#        the two tips, so it predicts a rebase's conflicts but does not
#        replay commit by commit.
#     5. Real rebase with `--autosquash`. Other local branches are left
#        where they are (`--no-update-refs` where `git rebase -h` lists it,
#        which overrides rebase.updateRefs); `--update-refs` (git 2.38+)
#        asks for them to be moved too. git 2.43 and earlier apply
#        --autosquash only to `git rebase -i`, so there fixup!/squash!
#        commits are left as they are. If the rebase stops, print the
#        recovery commands and exit 2.
#     6. Optional `--force-push-with-lease`: never plain `--force`. Only a
#        branch whose upstream and push destination are both
#        REMOTE/BRANCH, and which contains every commit of REMOTE/BRANCH,
#        is pushed, all checked before the rebase. The lease names the
#        commit REMOTE/BRANCH held before the run's fetch. A rejected push
#        exits 2; the local rebase stands.
#
#   Every git command's exit status is read: a git failure, a merge-tree
#   that cannot merge, a fetch or a push that fails, each ends the run
#   with exit 2 and the reason.
#
# Examples:
#   safe-rebase-onto-main.sh
#   safe-rebase-onto-main.sh --base develop --fetch --max-conflicts 0
#   safe-rebase-onto-main.sh --fetch --force-push-with-lease
#
# Exit codes:
#   0  rebased (and pushed, with --force-push-with-lease); with --dry-run,
#      the pre-flight ran and the rebase was not started
#   1  the pre-flight predicted more conflicting files than --max-conflicts
#   2  invalid arguments, not on a branch, dirty tree, a git command that
#      failed, a rebase that stopped, or a rejected push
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
DO_FETCH=0
MAX_CONFLICTS=-1
DO_PUSH=0
DO_UPDATE_REFS=0
# Set by check_push_destination: the commit REMOTE/BRANCH held before any fetch, the lease.
PUSH_LEASE=""
# The ref the branch is rebased onto: BASE, or REMOTE/BASE after --fetch.
ONTO=""
CURRENT_BRANCH=""
# Set by git_usage: the usage text `git SUBCOMMAND -h` printed.
USAGE_TEXT=""
# Set by predict_conflicts.
N_CONFLICTS=0
# Set by commit_of and full_name_of.
COMMIT=""
FULL_NAME=""

usage() {
  cat <<USAGE
$SCRIPT_NAME: rebase current branch onto BASE with conflict pre-flight.

Usage:
  $SCRIPT_NAME [--base BRANCH] [--fetch] [--max-conflicts N]
                [--remote-name NAME] [--force-push-with-lease]
                [--update-refs] [OPTIONS]

Options:
  --base BRANCH              Target branch to rebase onto (default: main)
  --fetch                    git fetch BASE from --remote-name first, then
                             rebase onto the fetched REMOTE/BASE
  --remote-name NAME         Remote to fetch from / push to (default: origin)
  --max-conflicts N          Abort (exit 1) if pre-flight predicts more than N
                             conflicting files (-1 = no cap, default).
  --force-push-with-lease    After a successful rebase, push the branch to
                             REMOTE/BRANCH with --force-with-lease=REF:COMMIT,
                             COMMIT being what REMOTE/BRANCH held before this
                             run fetched anything. Never uses plain --force.
                             Refused (exit 2, before the rebase) unless the
                             branch's upstream and push destination are both
                             REMOTE/BRANCH (set with: git push -u REMOTE
                             BRANCH), and unless the branch contains every
                             commit of REMOTE/BRANCH as last fetched.
  --update-refs              Also move the other local branches that point at
                             a commit inside the rebased range onto its
                             rewritten copy (git rebase --update-refs, git
                             2.38+). Off by default: without it the rebase
                             runs with --no-update-refs, whatever
                             rebase.updateRefs says, and other local
                             branches stay where they are.

Universal options:
  -h, --help, --version, -n / --dry-run, --json-report=PATH, --log-level=LEVEL

--dry-run runs the pre-flight (without fetching) and prints the rebase it
would start.

Exit codes:
  0   rebased (and pushed); with --dry-run, the pre-flight ran
  1   more predicted conflicting files than --max-conflicts
  2   invalid arguments, a git command failed, the rebase stopped, or the
      push was rejected
USAGE
}

# The options that take their value as the next word: args_parse_common never reads that
# value as a universal flag.
args_value_options --base --max-conflicts --remote-name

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
      --remote-name)
        require_value "$@"
        REMOTE_NAME="$2"
        shift 2
        ;;
      --remote-name=*)
        REMOTE_NAME="${1#*=}"
        shift
        ;;
      --fetch)
        DO_FETCH=1
        shift
        ;;
      --max-conflicts)
        require_value "$@"
        MAX_CONFLICTS="$2"
        shift 2
        ;;
      --max-conflicts=*)
        MAX_CONFLICTS="${1#*=}"
        shift
        ;;
      --force-push-with-lease)
        DO_PUSH=1
        shift
        ;;
      --update-refs)
        DO_UPDATE_REFS=1
        shift
        ;;
      *) die "Unknown arg: $1" ;;
    esac
  done
  # Checked as text before any arithmetic: bash evaluates a variable's value as an
  # expression in (( )), array subscripts and command substitutions included.
  if [[ $MAX_CONFLICTS != -1 ]]; then
    require_integer --max-conflicts "$MAX_CONFLICTS"
    MAX_CONFLICTS=$((10#$MAX_CONFLICTS))
  fi
  # The remote name reaches `git rebase` inside REMOTE/BASE, where a leading "-" would
  # be read as an option.
  [[ -n $REMOTE_NAME && $REMOTE_NAME != -* ]] ||
    die "option --remote-name: '$REMOTE_NAME' is not a remote name"
}

# git_usage SUBCOMMAND: read `git SUBCOMMAND -h` into USAGE_TEXT. gitcli(7): "-h gives a
# pretty printed usage of the command"; git's option parser prints it and exits 129.
git_usage() {
  local rc=0
  USAGE_TEXT="$(git "$1" -h 2>&1)" || rc=$?
  if ((rc != 0 && rc != 129)) || [[ $USAGE_TEXT != *"usage: git $1"* ]]; then
    fail "could not read the options of git $1 (git $1 -h exited $rc): ${USAGE_TEXT//$'\n'/ }"
  fi
}

# check_branch_name NAME: git-check-ref-format(1) --branch refuses a name git
# would not accept for a branch (a leading "-", "..", and the like) and expands
# "@{-N}"; anything but the name itself back is refused.
check_branch_name() {
  local out rc=0
  # git's own message only repeats the name; the one below names the option it came from.
  out="$(git check-ref-format --branch "$1" 2>/dev/null)" || rc=$?
  if ((rc != 0)) || [[ $out != "$1" ]]; then
    fail "option --base: '$1' is not a valid branch name"
  fi
}

# commit_of REVISION: set COMMIT to the commit REVISION names, read with git rev-parse
# --verify, whose output is the object name alone: anything else, an empty line included,
# ends the run.
commit_of() {
  local rc=0
  COMMIT="$(git rev-parse --verify --end-of-options "$1^{commit}")" || rc=$?
  ((rc == 0)) || fail "could not resolve $1 (git rev-parse exited $rc)"
  [[ $COMMIT =~ ^[0-9a-f]{40}([0-9a-f]{24})?$ ]] ||
    fail "git rev-parse printed no commit for $1: '$COMMIT'"
}

# full_name_of SUFFIX: set FULL_NAME to the full ref name of HEAD@{SUFFIX} (upstream or
# push), git-rev-parse(1) --symbolic-full-name; git's own reason when it cannot say ends the run.
full_name_of() {
  local rc=0
  FULL_NAME="$(git rev-parse --symbolic-full-name "HEAD@{$1}" 2>&1)" || rc=$?
  ((rc == 0)) ||
    fail "could not read the $1 of $CURRENT_BRANCH, which --force-push-with-lease needs: ${FULL_NAME//$'\n'/ }"
  [[ $FULL_NAME == refs/* ]] ||
    fail "git rev-parse printed no ref name for the $1 of $CURRENT_BRANCH: '$FULL_NAME'"
}

# check_push_destination: the push updates refs/heads/BRANCH on REMOTE. A bare
# --force-with-lease leases on whatever refs/remotes/REMOTE/BRANCH holds when git push runs,
# which a fetch (the run's own, or one in the background) makes current; git-push(1): "Note
# that all forms other than --force-with-lease=<refname>:<expect> ... are still experimental".
# So, before anything changes:
#   - the branch's upstream and its push destination (git-rev-parse(1), @{upstream} and
#     @{push}) must both be refs/remotes/REMOTE/BRANCH: the ref pushed is the branch's own;
#   - the branch must contain the commit refs/remotes/REMOTE/BRANCH holds, so the push drops
#     nothing the branch never had. That is what --force-if-includes checks, but git-push(1)
#     says it is a "no-op" "specified along with --force-with-lease=<refname>:<expect>", so it
#     is checked here, against the branch's tip rather than its reflog;
#   - that commit is recorded as the lease's expected value (PUSH_LEASE).
check_push_destination() {
  local upstream push tracking rc=0
  tracking="refs/remotes/$REMOTE_NAME/$CURRENT_BRANCH"
  full_name_of upstream
  upstream="$FULL_NAME"
  # The upstream is checked before @{push} is read: under push.default=simple git cannot name
  # a push destination for a branch whose upstream has another name.
  [[ $upstream == "$tracking" ]] ||
    fail "--force-push-with-lease pushes refs/heads/$CURRENT_BRANCH on $REMOTE_NAME, but the upstream is $upstream, not $tracking: refusing"
  full_name_of push
  push="$FULL_NAME"
  [[ $push == "$tracking" ]] ||
    fail "--force-push-with-lease pushes refs/heads/$CURRENT_BRANCH on $REMOTE_NAME, but the push destination is $push, not $tracking: refusing"
  commit_of "$tracking"
  PUSH_LEASE="$COMMIT"
  git merge-base --is-ancestor "$PUSH_LEASE" HEAD || rc=$?
  # git-merge-base(1), --is-ancestor: "exit with status 0 if true, or with status 1 if not.
  # Errors are signaled by a non-zero status that is not 1."
  case "$rc" in
    0) ;;
    1) fail "$tracking holds commits $CURRENT_BRANCH does not (its tip ${PUSH_LEASE:0:12} is not in HEAD): take them in first, then push" ;;
    *) fail "could not compare $tracking with HEAD (git merge-base exited $rc)" ;;
  esac
  note "lease   = $tracking at $PUSH_LEASE"
}

check_repository() {
  local rc=0
  git_require_work_tree

  rc=0
  CURRENT_BRANCH="$(git symbolic-ref --quiet --short HEAD)" || rc=$?
  # git-symbolic-ref(1): "status 1 if the requested name is not a symbolic ref, or 128
  # if another error occurs".
  case "$rc" in
    0) ;;
    1) fail "HEAD is detached; cannot rebase" ;;
    *) fail "could not read the current branch (git symbolic-ref exited $rc)" ;;
  esac
  [[ -n $CURRENT_BRANCH ]] || fail "git symbolic-ref printed no branch name for HEAD"
  [[ $CURRENT_BRANCH != "$BASE" ]] || fail "already on $BASE"

  git_tree_is_clean || fail "working tree is dirty (stash or commit first)"

  if ((DO_FETCH || DO_PUSH)); then
    git_require_remote "$REMOTE_NAME"
  fi
  ((DO_PUSH == 0)) || check_push_destination
}

# resolve_onto: fetch when asked and set ONTO, the full ref the branch is rebased onto:
# refs/heads/BASE, or refs/remotes/REMOTE/BASE after --fetch. Never the short name:
# gitrevisions(7) looks a name up as refs/tags/<name> before refs/heads/<name> and
# refs/remotes/<name>, so a tag named like the branch would win. The fetch names both sides
# in full for the same reason: the remote's branch BASE into the remote-tracking branch.
resolve_onto() {
  local rc=0 spec
  ONTO="refs/heads/$BASE"
  if ((DO_FETCH)); then
    ONTO="refs/remotes/$REMOTE_NAME/$BASE"
    spec="+refs/heads/$BASE:$ONTO"
    if would_run; then
      note "DRY-RUN: would run: git fetch -- $REMOTE_NAME $spec (the pre-flight uses the current $ONTO)"
    else
      note "fetching $REMOTE_NAME/$BASE..."
      git fetch -- "$REMOTE_NAME" "$spec" || rc=$?
      # git-fetch(1) documents no exit statuses: anything but 0 is a failed fetch.
      ((rc == 0)) || fail "git fetch -- $REMOTE_NAME $spec failed (exit $rc)"
    fi
  fi
  rc=0
  git rev-parse --verify --quiet "$ONTO" >/dev/null || rc=$?
  # git-rev-parse(1), --quiet: "exit with non-zero status silently" for an invalid name.
  ((rc == 0)) || fail "no branch $ONTO to rebase onto"
  note "onto    = $ONTO"
}

# conflicts_write_tree BASE_SHA BRANCH_SHA: git-merge-tree(1), EXIT STATUS: "For a
# successful, non-conflicted merge, the exit status is 0. When the merge has
# conflicts, the exit status is 1. If the merge is not able to complete (or start)
# due to some kind of error, the exit status is something other than 0 or 1".
# With --name-only the conflicted file info lists each file once after the tree's
# OID; names are quoted (core.quotePath), so one line per file. merge-tree finds
# the merge bases itself, so no --merge-base (absent before git 2.40) is passed.
#
# --write-tree writes the merged tree's objects into the repository, so a pre-flight (and a
# --dry-run, which changes nothing) would leave objects behind. They go to a temporary object
# directory instead, with the repository's own as an alternate for reading: git(1),
# ENVIRONMENT VARIABLES, GIT_OBJECT_DIRECTORY ("the location of the object store") and
# GIT_ALTERNATE_OBJECT_DIRECTORIES ("additional directories ... to search for git objects"),
# the quarantine git's own receive-pack uses for incoming objects.
conflicts_write_tree() {
  local out rc=0 files objects scratch
  objects="$(git rev-parse --path-format=absolute --git-path objects)" ||
    fail "could not find the repository's object directory"
  scratch="$(mktemp -d)" || fail "could not create a temporary object directory"
  cleanup_push rm -rf -- "$scratch"
  [[ -d $objects ]] || fail "git rev-parse --git-path objects printed no directory: '$objects'"
  out="$(GIT_OBJECT_DIRECTORY="$scratch" GIT_ALTERNATE_OBJECT_DIRECTORIES="$objects" \
    git merge-tree --write-tree --name-only --no-messages "$1" "$2")" || rc=$?
  # git-merge-tree(1), OUTPUT: the output begins with the "OID of toplevel tree", conflicted
  # or not; without it the answer was not read.
  if ((rc == 0 || rc == 1)) && [[ ! ${out%%$'\n'*} =~ ^[0-9a-f]{40}([0-9a-f]{24})?$ ]]; then
    fail "git merge-tree exited $rc but printed no tree to read: '${out%%$'\n'*}'"
  fi
  case "$rc" in
    0) N_CONFLICTS=0 ;;
    1)
      files="$(printf '%s\n' "$out" | awk 'NR > 1 && NF > 0 { n++ } END { print n + 0 }')"
      # git-merge-tree(1): "Do NOT interpret an empty Conflicted file info list as a
      # clean merge; check the exit status." A conflict with no file listed counts as one.
      N_CONFLICTS=$((files > 0 ? files : 1))
      ;;
    *) fail "git merge-tree could not merge $ONTO and HEAD (exit $rc)" ;;
  esac
}

# conflicts_legacy BASE_SHA BRANCH_SHA: the deprecated three-argument merge-tree for
# git before 2.38. It prints one section per file changed on both sides, headed by
# an unindented line such as "changed in both", and a "+<<<<<<< .our" marker per
# conflicting hunk; a file changed on both sides can still merge cleanly, so the
# sections holding at least one marker are counted. Any non-zero status is an error.
conflicts_legacy() {
  local merge_base out rc=0
  merge_base="$(git merge-base "$1" "$2")" || rc=$?
  # git-merge-base(1) exits 1 when there is no common ancestor.
  ((rc == 0)) || fail "$ONTO and HEAD have no merge base (git merge-base exited $rc)"
  [[ $merge_base =~ ^[0-9a-f]{40}([0-9a-f]{24})?$ ]] ||
    fail "git merge-base printed no commit for $ONTO and HEAD: '$merge_base'"
  out="$(git merge-tree "$merge_base" "$1" "$2")" || rc=$?
  ((rc == 0)) || fail "git merge-tree could not merge $ONTO and HEAD (exit $rc)"
  N_CONFLICTS="$(printf '%s\n' "$out" | awk '
    /^[^ +@-]/ { marked = 0 }
    /^\+<<<<<<< / && !marked { n++; marked = 1 }
    END { print n + 0 }')"
}

# predict_conflicts: set N_CONFLICTS, the number of files the merge of ONTO and HEAD
# conflicts in.
predict_conflicts() {
  local base_sha branch_sha
  commit_of "$ONTO"
  base_sha="$COMMIT"
  commit_of HEAD
  branch_sha="$COMMIT"

  git_usage merge-tree
  if [[ $USAGE_TEXT == *--write-tree* && $USAGE_TEXT == *--name-only* ]]; then
    conflicts_write_tree "$base_sha" "$branch_sha"
  else
    note "git merge-tree lacks --write-tree (git before 2.38): using the deprecated form"
    conflicts_legacy "$base_sha" "$branch_sha"
  fi
}

# run_rebase OPTION...: rebase onto ONTO. git-rebase(1) documents no exit status for a
# stopped rebase: anything but 0 means it did not complete.
run_rebase() {
  local rc=0
  note "rebasing $CURRENT_BRANCH onto $ONTO..."
  git rebase "$@" "$ONTO" || rc=$?
  ((rc == 0)) && return 0
  warn "rebase did not complete (git rebase exited $rc). Recover with one of:"
  warn "  git rebase --continue   # after resolving conflicts"
  warn "  git rebase --skip       # to drop the current commit"
  warn "  git rebase --abort      # to bail and return to start"
  fail "rebase onto $ONTO did not complete (git rebase exited $rc)"
}

# push_with_lease: push HEAD to refs/heads/BRANCH on REMOTE only while that ref still holds
# PUSH_LEASE, recorded by check_push_destination before any fetch. git-push(1):
# "--force-with-lease=<refname>:<expect> will protect the named ref (alone) ... by requiring
# its current value to be the same as the specified value <expect>". git-push(1) documents
# per-ref result flags, not exit statuses: anything but 0 is a push that did not happen.
push_with_lease() {
  local rc=0 lease="--force-with-lease=refs/heads/$CURRENT_BRANCH:$PUSH_LEASE"
  note "pushing with $lease..."
  git push "$lease" -- "$REMOTE_NAME" "HEAD:refs/heads/$CURRENT_BRANCH" || rc=$?
  if ((rc != 0)); then
    warn "the local rebase succeeded; inspect with: git push $lease --dry-run -- $REMOTE_NAME HEAD:refs/heads/$CURRENT_BRANCH"
    fail "push failed (git push exited $rc)"
  fi
  note "push succeeded"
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
  report_set_param fetch "$DO_FETCH"
  report_set_param max_conflicts "$MAX_CONFLICTS"
  report_set_param push "$DO_PUSH"
  report_set_param update_refs "$DO_UPDATE_REFS"
  report_set_param dry_run "$DRY_RUN"

  dry_run_banner
  check_repository
  check_branch_name "$BASE"
  note "current = $CURRENT_BRANCH"
  note "base    = $BASE"
  note "fetch   = $DO_FETCH"
  note "push    = $DO_PUSH"
  resolve_onto

  predict_conflicts
  note "predicted conflicting files: $N_CONFLICTS"
  report_set_count predicted_conflicts "$N_CONFLICTS"
  if ((MAX_CONFLICTS >= 0 && N_CONFLICTS > MAX_CONFLICTS)); then
    warn "$N_CONFLICTS conflicts > --max-conflicts $MAX_CONFLICTS; aborting"
    fail "predicted conflicts ($N_CONFLICTS) exceed --max-conflicts $MAX_CONFLICTS" 1
  fi

  local -a rebase_opts=(--autosquash)
  git_usage rebase
  # The usage lists the option as "--[no-]update-refs" (git 2.38+). Without --update-refs the
  # rebase gets --no-update-refs, which git-rebase(1) says overrides rebase.updateRefs; a git
  # without the option has no such setting either.
  if [[ $USAGE_TEXT == *update-refs* ]]; then
    if ((DO_UPDATE_REFS)); then
      rebase_opts+=(--update-refs)
    else
      rebase_opts+=(--no-update-refs)
    fi
  elif ((DO_UPDATE_REFS)); then
    fail "--update-refs needs git 2.38 or later: git rebase -h does not list it"
  fi

  if would_run; then
    note "DRY-RUN: would run: git rebase ${rebase_opts[*]} $ONTO"
    report_finalize dry-run 0
  else
    run_rebase "${rebase_opts[@]}"
    note "rebase succeeded"
    ((DO_PUSH == 0)) || push_with_lease
    report_finalize success 0
  fi
  if [[ -n $JSON_REPORT_PATH ]]; then
    report_emit "$JSON_REPORT_PATH"
    note "wrote report to $JSON_REPORT_PATH"
  fi
}

main "$@"
