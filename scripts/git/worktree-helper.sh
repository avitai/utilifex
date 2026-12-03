#!/usr/bin/env bash
#
# Purpose: wrapper around git worktree create/list/clean/switch
# Tags: git, worktree, workflow
# Deps-Required: git
# Deps-Optional:
# OS: both
# Status: released
#
# Description:
#   `git worktree` is one of git's best features and one of the
#   awkwardest CLIs. This script reduces the four common operations to
#   single commands:
#
#     create  NAME [--from BRANCH]   create a sibling worktree at
#                                    ../<repo>-<NAME> on a new branch
#                                    NAME starting at BRANCH (or HEAD).
#                                    <repo> is the main worktree's
#                                    directory name.
#     list                           list every worktree with status
#                                    (clean / dirty / prunable / bare /
#                                    unreadable).
#     clean                          run `git worktree prune` and remove
#                                    the empty directory a pruned
#                                    worktree left behind, and no other.
#     switch NAME                    print the shell code that enters the
#                                    named worktree, for
#                                    `eval "$(worktree-helper.sh switch NAME)"`:
#                                    one `cd PATH` line, PATH (absolute) quoted with
#                                    printf %q, alone on standard output;
#                                    every message goes to standard error, as
#                                    `ssh-agent -s`, `dircolors -b`, `brew
#                                    shellenv` and `direnv export` print theirs.
#
#   NAME must be a valid branch name (git check-ref-format --branch).
#   A git command that fails, or a worktree whose status cannot be read,
#   ends the run with exit 2. Needs git 2.36 or later (`git worktree list
#   --porcelain -z`, which keeps a path holding a newline intact).
#
# Examples:
#   worktree-helper.sh create wip-fix
#   worktree-helper.sh create review-pr-42 --from origin/pr-42
#   worktree-helper.sh list
#   worktree-helper.sh clean --dry-run
#   eval "$(worktree-helper.sh switch wip-fix)"
#
# Exit codes:
#   0  done
#   2  invalid arguments, not in a repository, a git command that failed,
#      or a worktree whose status could not be read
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

SUBCOMMAND=""
NAME=""
FROM=""
FROM_SET=0

# Filled by load_worktrees, one entry per worktree, the main one first.
WT_PATHS=()
WT_BARE=()
WT_PRUNABLE=()
PRIMARY_ROOT=""

usage() {
  cat <<USAGE
$SCRIPT_NAME: friendly wrapper around git worktree.

Usage:
  $SCRIPT_NAME create NAME [--from COMMIT] [OPTIONS]
  $SCRIPT_NAME list [OPTIONS]
  $SCRIPT_NAME clean [OPTIONS]
  $SCRIPT_NAME switch NAME [OPTIONS]

create  Make a sibling worktree at ../<repo>-<NAME> on a new branch
        named NAME (starting at --from if given, else HEAD).
list    List every worktree with state (clean | dirty | prunable | bare |
        unreadable); an unreadable one makes the exit status 2.
clean   Prune deleted worktrees (git worktree prune) and remove the empty
        directory a pruned worktree left behind. With --dry-run, git's own
        prune dry run.
switch  Print the one 'cd' line that enters the named worktree, for
        eval "\$($SCRIPT_NAME switch NAME)"; messages go to standard error.

NAME must be a valid branch name. Needs git 2.36 or later.

Universal options, anywhere before --, before or after the subcommand
(\`$SCRIPT_NAME clean --dry-run\`):
  -h, --help, --version, -n / --dry-run, --json-report=PATH, --log-level=LEVEL

Exit codes:
  0   done
  2   invalid arguments, a git command failed, or a worktree's status
      could not be read
USAGE
}

# The options that take their value as the next word: args_parse_common never reads that
# value as a universal flag.
args_value_options --from

# take_operand WORD: the subcommand, then NAME; a third operand is refused.
take_operand() {
  if [[ -z $SUBCOMMAND ]]; then
    SUBCOMMAND="$1"
  elif [[ -z $NAME ]]; then
    NAME="$1"
  else
    die "unexpected positional arg: $1"
  fi
}

parse_local_flags() {
  local args=("$@")
  set -- "${args[@]+"${args[@]}"}"
  while [[ $# -gt 0 ]]; do
    case "$1" in
      --from)
        require_value "$@"
        FROM="$2"
        FROM_SET=1
        shift 2
        ;;
      --from=*)
        FROM="${1#*=}"
        FROM_SET=1
        shift
        ;;
      --)
        # The end of the options (lib/bash/args.sh keeps it): every word after it is an
        # operand, whatever it looks like.
        shift
        while [[ $# -gt 0 ]]; do
          take_operand "$1"
          shift
        done
        ;;
      -*) die "Unknown arg: $1" ;;
      *)
        take_operand "$1"
        shift
        ;;
    esac
  done
  ((FROM_SET == 0)) || [[ -n $FROM ]] || die "option --from: empty value"
  # list and clean take no NAME: one given is refused, never ignored (`clean -- --dry-run` is a
  # clean with the operand "--dry-run", not a dry run).
  case "$SUBCOMMAND" in
    list | clean) [[ -z $NAME ]] || die "$SUBCOMMAND takes no NAME; got '$NAME'" ;;
  esac
}

# load_worktrees: read `git worktree list --porcelain -z`. git-worktree(1): -z makes "it
# possible to parse the output when a worktree path contains a newline character";
# each attribute is one NUL-terminated field and an empty field ends a worktree.
# git-worktree(1) documents no exit statuses: anything but 0 is a failed listing.
load_worktrees() {
  local listing rc=0 field i=-1
  listing="$(mktemp)"
  cleanup_push rm -f -- "$listing"
  git worktree list --porcelain -z >"$listing" || rc=$?
  ((rc == 0)) || fail "git worktree list failed (exit $rc)"
  WT_PATHS=() WT_BARE=() WT_PRUNABLE=()
  while IFS= read -r -d '' field; do
    case "$field" in
      "worktree "*)
        i=$((i + 1))
        WT_PATHS[i]="${field#worktree }"
        WT_BARE[i]=0
        WT_PRUNABLE[i]=0
        ;;
      bare) ((i < 0)) || WT_BARE[i]=1 ;;
      prunable | "prunable "*) ((i < 0)) || WT_PRUNABLE[i]=1 ;;
      *) ;;
    esac
  done <"$listing"
  ((${#WT_PATHS[@]} > 0)) || fail "git worktree list printed no worktree"
  # git-worktree(1): the main worktree is listed first.
  PRIMARY_ROOT="${WT_PATHS[0]}"
}

worktree_path_for() {
  printf '%s/%s-%s\n' "$(dirname -- "$PRIMARY_ROOT")" "$(basename -- "$PRIMARY_ROOT")" "$1"
}

# check_name SUBCOMMAND: NAME is given and is a name git accepts for a branch.
# git-check-ref-format(1) --branch refuses "..", a leading "-" and the like, and
# expands "@{-N}"; anything but NAME itself back is refused.
check_name() {
  [[ -n $NAME ]] || fail "$1: NAME is required"
  local out rc=0
  # git's message only repeats the name; the one below says what it was for.
  out="$(git check-ref-format --branch "$NAME" 2>/dev/null)" || rc=$?
  if ((rc != 0)) || [[ $out != "$NAME" ]]; then
    fail "$1: '$NAME' is not a valid branch name"
  fi
}

cmd_create() {
  check_name create
  load_worktrees
  local target rc=0
  target="$(worktree_path_for "$NAME")"
  [[ ! -e $target ]] || fail "target already exists: $target"

  # `--` ends the options, so a --from value is always a commit, never an option.
  local -a wt_args=(worktree add -b "$NAME" -- "$target")
  ((FROM_SET == 0)) || wt_args+=("$FROM")

  if would_run; then
    note "DRY-RUN: would run: git ${wt_args[*]}"
    return 0
  fi
  git "${wt_args[@]}" || rc=$?
  ((rc == 0)) || fail "git worktree add failed (exit $rc)"
  note "created worktree: $target (branch: $NAME)"
  printf '%s\n' "$target"
}

# worktree_state INDEX: prints clean, dirty, prunable, bare or unreadable.
worktree_state() {
  local i="$1" path="${WT_PATHS[$1]}" out rc=0
  if ((WT_PRUNABLE[i])) || [[ ! -d $path ]]; then
    printf 'prunable'
  elif ((WT_BARE[i])); then
    printf 'bare'
  else
    out="$(git -C "$path" status --porcelain)" || rc=$?
    if ((rc != 0)); then
      printf 'unreadable'
    elif [[ -n $out ]]; then
      printf 'dirty'
    else
      printf 'clean'
    fi
  fi
}

cmd_list() {
  load_worktrees
  note "worktrees:"
  local i state count=0 dirty=0 prunable=0 unreadable=0
  for i in "${!WT_PATHS[@]}"; do
    state="$(worktree_state "$i")"
    case "$state" in
      dirty) dirty=$((dirty + 1)) ;;
      prunable) prunable=$((prunable + 1)) ;;
      unreadable)
        unreadable=$((unreadable + 1))
        report_add_error "could not read the status of ${WT_PATHS[i]}"
        ;;
      *) ;;
    esac
    note "  ${WT_PATHS[i]} [$state]"
    count=$((count + 1))
  done
  note "total=$count dirty=$dirty prunable=$prunable unreadable=$unreadable"
  report_set_count total "$count"
  report_set_count dirty "$dirty"
  report_set_count prunable "$prunable"
  report_set_count unreadable "$unreadable"
  ((unreadable == 0)) || fail "$unreadable worktree(s) whose status could not be read"
}

# is_empty_dir PATH: PATH is a directory (not a link to one) with no entries, dot
# files included (POSIX `ls -A`). A directory that cannot be listed is not empty here,
# and rmdir is never asked to remove it.
is_empty_dir() {
  [[ -d $1 && ! -L $1 ]] || return 1
  local out rc=0
  out="$(ls -A -- "$1")" || rc=$?
  ((rc == 0)) && [[ -z $out ]]
}

cmd_clean() {
  load_worktrees
  local i out rc=0
  local -a leftovers=()
  # Only a directory git marks prunable (its worktree is gone) and that is empty is a
  # leftover; any other directory, an empty sibling included, is not this script's.
  for i in "${!WT_PATHS[@]}"; do
    # shellcheck disable=SC2310 # a predicate: its status is the answer, not a failure
    if ((WT_PRUNABLE[i])) && is_empty_dir "${WT_PATHS[i]}"; then
      leftovers+=("${WT_PATHS[i]}")
    fi
  done

  local -a prune_args=(worktree prune --verbose)
  would_run && prune_args+=(--dry-run)
  out="$(git "${prune_args[@]}" 2>&1)" || rc=$?
  [[ -z $out ]] || printf '%s\n' "$out" | sed 's/^/  /'
  # git-worktree(1) documents no exit statuses: anything but 0 is a failed prune.
  ((rc == 0)) || fail "git worktree prune failed (exit $rc)"

  local d removed=0
  for d in "${leftovers[@]+"${leftovers[@]}"}"; do
    if would_run; then
      note "DRY-RUN: would run: rmdir -- $d"
      continue
    fi
    rc=0
    rmdir -- "$d" || rc=$?
    ((rc == 0)) || fail "could not remove the empty leftover $d (rmdir exited $rc)"
    note "removed empty leftover: $d"
    removed=$((removed + 1))
  done
  report_set_count empty_dirs_removed "$removed"
}

# cmd_switch: the one line of code for eval, on the standard output main kept as fd 3.
cmd_switch() {
  check_name switch
  load_worktrees
  local target path
  target="$(worktree_path_for "$NAME")"
  for path in "${WT_PATHS[@]}"; do
    if [[ $path == "$target" && -d $path ]]; then
      printf 'cd %q\n' "$target" >&3
      return 0
    fi
  done
  fail "no worktree at $target (try '$SCRIPT_NAME create $NAME')"
}

main() {
  args_parse_common "$@"
  parse_local_flags "${ARGS_REMAINING[@]+"${ARGS_REMAINING[@]}"}"

  require git
  # switch's standard output is code for eval: it keeps it as fd 3 for the one cd line, and
  # every message, the dry-run banner and the report's note included, goes to standard error.
  if [[ $SUBCOMMAND == switch ]]; then
    exec 3>&1 1>&2
  fi
  trap_init
  log_init "$SCRIPT_NAME"
  report_init "$SCRIPT_NAME" "git"
  report_set_param subcommand "$SUBCOMMAND"
  report_set_param name "$NAME"
  report_set_param from "$FROM"
  report_set_param dry_run "$DRY_RUN"

  git_require_repository

  dry_run_banner
  case "$SUBCOMMAND" in
    create) cmd_create ;;
    list) cmd_list ;;
    clean) cmd_clean ;;
    switch) cmd_switch ;;
    "") fail "subcommand required: create | list | clean | switch" ;;
    *) fail "unknown subcommand: $SUBCOMMAND" ;;
  esac

  local status="success"
  would_run && status="dry-run"
  report_finalize "$status" 0
  if [[ -n $JSON_REPORT_PATH ]]; then
    report_emit "$JSON_REPORT_PATH"
    note "wrote report to $JSON_REPORT_PATH"
  fi
}

main "$@"
