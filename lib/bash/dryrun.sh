# shellcheck shell=bash
#
# dryrun.sh: central wrapper for "would-run" semantics.
#
# Idempotent.
#
# API:
#   dry_run_validate          exit 2, naming the value, unless $DRY_RUN is 0, 1, empty or unset;
#                             args_parse_common calls it before any work
#   xrun CMD ARGS ...         run CMD in a real run; in a dry run, log it and skip it
#   would_run                 0 in a dry run, else 1
#   dry_run_banner            print a one-line "DRY RUN" banner via note()
#
# What DRY_RUN means, the same in bash and in utilifex.cli: "1" is a dry run; "0", empty or
# unset is a real one; any other value is a usage error, refused with exit 2 before any work
# (docs/style.md, "Universal CLI flags"). Click, under Typer, would read "true", "yes" and "on"
# as a dry run where bash would read them as a real one, so neither reading is guessed. -n and
# --dry-run on the command line set DRY_RUN=1 whatever the environment held. would_run takes
# any value but "0" as a dry run, so a script that never validated still changes nothing.
#
# The wrapper is named `xrun` (not `run`) to avoid colliding with bats'
# built-in `run` keyword in test files.

[[ -n ${_UTILIFEX_DRYRUN_LOADED:-} ]] && return 0
_UTILIFEX_DRYRUN_LOADED=1

: "${DRY_RUN:=0}"

dry_run_validate() {
  case "${DRY_RUN-}" in
    '' | 0) DRY_RUN=0 ;;
    1) ;;
    *)
      printf '[ERROR] DRY_RUN: invalid value "%s" (1 for a dry run; 0, empty or unset for a real one)\n' \
        "$DRY_RUN" >&2
      exit 2
      ;;
  esac
}

# A string comparison: DRY_RUN may come from the environment, and [[ -eq ]] would evaluate it.
would_run() { [[ ${DRY_RUN:-0} != 0 ]]; }

xrun() {
  if would_run; then
    if declare -F note >/dev/null 2>&1; then
      note "DRY-RUN \$ $*"
    else
      printf 'DRY-RUN $ %s\n' "$*"
    fi
    return 0
  fi
  "$@"
}

dry_run_banner() {
  if would_run; then
    if declare -F note >/dev/null 2>&1; then
      note "*** DRY RUN: no destructive operations will be executed ***"
    else
      printf '*** DRY RUN: no destructive operations will be executed ***\n'
    fi
  fi
}
