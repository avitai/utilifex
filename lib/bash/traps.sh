# shellcheck shell=bash
#
# traps.sh: composable cleanup stack + ERR / HUP / INT / TERM / PIPE handlers.
#
# Idempotent. Designed to layer cleanly on top of `set -Eeuo pipefail`.
#
# API:
#   trap_init                  install the ERR, HUP, INT, TERM, PIPE and EXIT handlers in this
#                              shell
#   cleanup_push CMD [ARG...]  enqueue a cleanup command, kept as its words (run in LIFO order)
#   cleanup_run                run all cleanup commands and clear the stack
#
# A cleanup is a command and its arguments, stored word for word and run as "${words[@]}":
# nothing is ever evaluated, so a path holding a quote, a `$(...)` or a newline is only ever a
# path. CMD may be a function. A cleanup that fails is reported at WARN with its status, the
# others still run, and the run's exit status is left as it was.
#
# Exit statuses, as in docs/style.md: a command that fails unexpectedly under
# `set -e` ends the run with 2 (the job could not be done), its own status kept
# in the message; HUP, INT and TERM end it with 130, "interrupted" (a hang-up is a
# terminal going away, as an interrupt is a user stopping the run: either way the job
# was not finished); an explicit `exit N` passes through the EXIT trap unchanged.
# Each of these runs the cleanup and, when json.sh has a report under way and
# JSON_REPORT_PATH is set, writes it as a failure naming the cause.
#
# PIPE: a closed standard output is how a filter learns its reader has gone (as
# `yes | head -1` ends `yes`). The cleanup runs and the run exits 141, the 128 + 13 the
# shell reports for a process SIGPIPE ended (man bash, EXIT STATUS), with no message and
# no report: a normal end for a filter, not an error. A script started with SIGPIPE ignored
# (by a parent that ignores it: a CI runner, some service managers, a Python program's exec)
# gets no signal, and bash cannot change that: "Signals ignored upon entry to the shell cannot
# be trapped or reset" (man bash, SIGNALS). The write then fails with EPIPE like any failed
# write, and the ERR path cannot tell it from another by its status. The run is treated as GNU
# coreutils treat it under an ignored SIGPIPE (`seq: write error: Broken pipe`, then their
# failure status): bash's own "write error: Broken pipe" message, the cleanup, the report as a
# failure and exit 2.
#
# The handlers act only in the shell that called trap_init. With `set -E` the ERR trap is
# inherited by command substitutions, process substitutions, subshells and background jobs
# (man bash, set -E: "any trap on ERR is inherited by shell functions, command substitutions,
# and commands executed in a subshell environment"), and each holds a copy of the cleanup
# stack. A failure there ends that child with the failing command's status, without running
# the cleanup or logging: the parent reads the child's status and decides what it means. The
# test is $BASHPID, which "expands to the process ID of the current bash process. This differs
# from $$ under certain circumstances, such as subshells" (man bash, BASHPID).
#
# A typical script does:
#     . lib/bash/traps.sh
#     trap_init
#     WORK="$(mktemp -d)"
#     cleanup_push rm -rf -- "$WORK"
# and exits cleanly via natural return; cleanup_run is invoked by the EXIT trap.

[[ -n ${_UTILIFEX_TRAPS_LOADED:-} ]] && return 0
_UTILIFEX_TRAPS_LOADED=1

# The words of every registered command, one after another, and where each command starts.
_UTILIFEX_CLEANUP_WORDS=()
_UTILIFEX_CLEANUP_STARTS=()
# The shell that called trap_init; empty until it is called.
_UTILIFEX_TRAP_PID=""

cleanup_push() {
  if (($# == 0)); then
    printf '[ERROR] cleanup_push needs a command\n' >&2
    return 2
  fi
  _UTILIFEX_CLEANUP_STARTS+=("${#_UTILIFEX_CLEANUP_WORDS[@]}")
  _UTILIFEX_CLEANUP_WORDS+=("$@")
}

# _utilifex_traps_warn MESSAGE: through log.sh when it is loaded, else straight to stderr.
_utilifex_traps_warn() {
  if declare -F warn >/dev/null; then
    warn "$1"
  else
    printf '[WARN] %s\n' "$1" >&2
  fi
}

# Each command is taken off the stack before it runs, so a signal arriving during the cleanup
# never runs one twice.
cleanup_run() {
  local start rc shown
  local -a cmd
  while ((${#_UTILIFEX_CLEANUP_STARTS[@]} > 0)); do
    start="${_UTILIFEX_CLEANUP_STARTS[-1]}"
    cmd=("${_UTILIFEX_CLEANUP_WORDS[@]:start}")
    unset '_UTILIFEX_CLEANUP_STARTS[-1]'
    _UTILIFEX_CLEANUP_WORDS=("${_UTILIFEX_CLEANUP_WORDS[@]:0:start}")
    rc=0
    "${cmd[@]}" || rc=$? # read below: a failed cleanup is reported, not fatal
    if ((rc != 0)); then
      # %q for the message only: the command ran from its words above.
      printf -v shown '%q ' "${cmd[@]}"
      _utilifex_traps_warn "cleanup failed (exit $rc): ${shown% }"
    fi
  done
}

# _utilifex_traps_report MESSAGE STATUS: when json.sh has a report under way and
# JSON_REPORT_PATH names where it goes, record MESSAGE and write it as a failure with STATUS. A
# report that cannot be written is said at WARN: the run is ending either way.
_utilifex_traps_report() {
  declare -F report_finalize >/dev/null || return 0
  [[ -n ${JSON_REPORT_PATH:-} && ${_REPORT_STATUS:-} == running ]] || return 0
  report_add_error "$1"
  # A clock that cannot be read is recorded in the report by report_finalize, which keeps the
  # failure; the run is ending with its own status either way.
  report_finalize failure "$2" || true
  report_emit "$JSON_REPORT_PATH" ||
    _utilifex_traps_warn "could not write the report $JSON_REPORT_PATH"
}

_utilifex_on_err() {
  local rc=$?
  local line="${1:-?}"
  [[ $BASHPID == "$_UTILIFEX_TRAP_PID" ]] || exit "$rc"
  # Logged at ERROR, as die does: the run ends here, whatever the log level.
  if declare -F _utilifex_log_emit >/dev/null 2>&1; then
    _utilifex_log_emit ERROR err "error at line $line (exit $rc); see ${LOG_FILE:-stderr}"
  else
    printf '[ERROR] error at line %s (exit %s)\n' "$line" "$rc" >&2
  fi
  # The handler's own commands must not trigger it again.
  trap - ERR
  _utilifex_traps_report "error at line $line (exit $rc)" 2
  cleanup_run
  exit 2
}

# _utilifex_on_signal NAME: HUP, INT or TERM.
_utilifex_on_signal() {
  [[ $BASHPID == "$_UTILIFEX_TRAP_PID" ]] || exit 130
  trap - ERR HUP INT TERM
  _utilifex_traps_warn "interrupted by SIG$1; cleanup running. Re-run is safe."
  _utilifex_traps_report "interrupted by SIG$1" 130
  cleanup_run
  exit 130
}

_utilifex_on_pipe() {
  [[ $BASHPID == "$_UTILIFEX_TRAP_PID" ]] || exit 141
  # Nothing more is written to the closed output: the cleanup's own messages go to stderr.
  trap - ERR PIPE
  cleanup_run
  exit 141
}

_utilifex_on_exit() {
  [[ $BASHPID == "$_UTILIFEX_TRAP_PID" ]] || return 0
  cleanup_run
}

trap_init() {
  _UTILIFEX_TRAP_PID="$BASHPID"
  trap '_utilifex_on_err "$LINENO"' ERR
  trap '_utilifex_on_signal HUP' HUP
  trap '_utilifex_on_signal INT' INT
  trap '_utilifex_on_signal TERM' TERM
  trap '_utilifex_on_pipe' PIPE
  trap '_utilifex_on_exit' EXIT
}
