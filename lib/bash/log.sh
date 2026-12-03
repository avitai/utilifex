# shellcheck shell=bash
#
# log.sh: structured logging for `utilifex` bash scripts.
#
# Source via:    . "$LIB_BASH/log.sh"
# Idempotent:    sourcing twice is a no-op. Needs portable.sh (now_iso), which it sources.
# The time of a line and of the log file's name is read from date(1) and held to its shape: a
# line whose time cannot be read is written without one, and a log file whose name cannot be
# made is not created (the run logs to the console, with one WARN saying why).
#
# Levels (env $UTILIFEX_LOG_LEVEL, default INFO):  DEBUG < INFO < WARN < ERROR, any case;
# WARNING and ERR are read as WARN and ERROR.
# API:
#   log_init          [name]       open $LOG_FILE, $LOG_DIR/<name>_<time>.log; never fails
#   log_level_known LEVEL          0 when LEVEL is one of the levels above, else 1
#   debug "msg" ...                emit if level <= DEBUG
#   note  "msg" ...                emit at INFO  (stdout + log file)
#   warn  "msg" ...                emit at WARN  (stderr + log file)
#   die   "msg" ...                emit at ERROR (stderr + log file) and exit 2
#   fail  MESSAGE [STATUS]         end a run that could not do its job: emit MESSAGE at
#                                  ERROR, add it to the report's errors, finalize the
#                                  report as failure with STATUS (default 2), write it
#                                  to $JSON_REPORT_PATH when set, and exit STATUS.
#                                  Needs json.sh and a report_init before it.
#   record_error MESSAGE           note one item that could not be read or done and carry on:
#                                  emit MESSAGE at WARN and add it to the report's errors.
#                                  The caller finishes the rest and exits 2. Needs json.sh.
#   log   "msg" ...                quiet write, log file only (no console)
#
# Where the log goes. $UTILIFEX_LOG_FILE names the file. Otherwise it is created in $LOG_DIR,
# by default $XDG_STATE_HOME/utilifex/logs, and $HOME/.local/state/utilifex/logs when
# XDG_STATE_HOME is unset, empty or not absolute: the XDG Base Directory Specification's place
# for a user's state, "logs" included, and the one `utilifex job` keeps its records under. It
# is never the script's own directory, which an installed clone's users cannot write. A file
# that cannot be created does not stop the run: one WARN says so, and the run logs to the
# console only, with $LOG_FILE empty. A LOG_DIR that is not absolute is ignored, with one WARN,
# as the specification says of its own variables. The file is appended to, never truncated.
# utilifex.log keeps the same place and the same rules.

[[ -n ${_UTILIFEX_LOG_LOADED:-} ]] && return 0
_UTILIFEX_LOG_LOADED=1

# now_iso, the time of each line, held to its shape.
# shellcheck source=portable.sh
. "${BASH_SOURCE[0]%/*}/portable.sh"

: "${UTILIFEX_LOG_LEVEL:=INFO}"
: "${UTILIFEX_LOG_TIMESTAMP:=1}"

# Numeric rank for level comparisons. An unknown level ranks as INFO here: args_parse_common
# refuses one on the command line or in the environment before anything is logged.
_utilifex_log_rank() {
  case "${1^^}" in
    DEBUG) printf '10' ;;
    INFO) printf '20' ;;
    WARN | WARNING) printf '30' ;;
    ERROR | ERR) printf '40' ;;
    *) printf '20' ;;
  esac
}

log_level_known() {
  case "${1^^}" in
    DEBUG | INFO | WARN | WARNING | ERROR | ERR) return 0 ;;
    *) return 1 ;;
  esac
}

_utilifex_log_should_emit() {
  local want curr
  want="$(_utilifex_log_rank "$1")"
  curr="$(_utilifex_log_rank "$UTILIFEX_LOG_LEVEL")"
  ((want >= curr))
}

# _utilifex_log_ts: the line's time from now_iso (portable.sh), which holds date(1)'s output to
# its shape. A time that cannot be read leaves the line without one, never with a wrong one:
# now_iso has said why on stderr, and a log line is a diagnostic, not the run's result.
_utilifex_log_ts() {
  if [[ $UTILIFEX_LOG_TIMESTAMP == 1 ]]; then
    now_iso || true # a line without a time is still written; now_iso named the cause
  fi
}

_utilifex_log_emit() {
  # $1 = level, $2 = console-stream (out|err|none), rest = msg parts
  local level="$1" stream="$2"
  shift 2
  local ts msg
  ts="$(_utilifex_log_ts)"
  if [[ -n $ts ]]; then
    msg="${ts} [${level}] $*"
  else
    msg="[${level}] $*"
  fi
  case "$stream" in
    out) printf '%s\n' "$msg" ;;
    err) printf '%s\n' "$msg" >&2 ;;
    none) ;;
  esac
  if [[ -n ${LOG_FILE:-} ]]; then
    printf '%s\n' "$msg" >>"$LOG_FILE"
  fi
}

# _utilifex_log_state_dir: print the base directory for state, by the XDG rule above; print
# nothing when neither XDG_STATE_HOME nor HOME gives an absolute one.
_utilifex_log_state_dir() {
  if [[ ${XDG_STATE_HOME:-} == /* ]]; then
    printf '%s' "$XDG_STATE_HOME"
  elif [[ ${HOME:-} == /* ]]; then
    printf '%s' "$HOME/.local/state"
  fi
}

# log_init [name]
#   Sets $LOG_DIR and $LOG_FILE and creates the file. If $UTILIFEX_LOG_FILE is set, that path is
#   used verbatim; otherwise $LOG_FILE=$LOG_DIR/<name>_<ts>.log, $LOG_DIR as above.
log_init() {
  local name="${1:-utilifex}" ts state err="" relative=""
  if [[ -n ${UTILIFEX_LOG_FILE:-} ]]; then
    LOG_FILE="$UTILIFEX_LOG_FILE"
    LOG_DIR=.
    [[ $LOG_FILE != */* ]] || LOG_DIR="${LOG_FILE%/*}"
    [[ -n $LOG_DIR ]] || LOG_DIR=/
  else
    # The XDG Base Directory Specification: a relative path "should be considered invalid and
    # ignored". A relative LOG_DIR would put the log wherever the run happened to start.
    if [[ -n ${LOG_DIR:-} && $LOG_DIR != /* ]]; then
      relative="$LOG_DIR"
      LOG_DIR=""
    fi
    if [[ -z ${LOG_DIR:-} ]]; then
      state="$(_utilifex_log_state_dir)"
      LOG_DIR="${state:+$state/utilifex/logs}"
    fi
    # date(1)'s exit status alone is not the name: what it printed must be the time asked for.
    ts="$(date +'%Y%m%d_%H%M%S')" || ts="" # a failed date is the empty name refused below
    if [[ $ts =~ ^[0-9]{8}_[0-9]{6}$ ]]; then
      LOG_FILE="${LOG_DIR:+$LOG_DIR/${name}_${ts}.log}"
    else
      LOG_FILE=""
      [[ -z $LOG_DIR ]] || err="could not read the time to name the log file: date printed \"$ts\""
    fi
  fi
  # Appended to, as Python's logging.FileHandler opens its file: a second run in the same
  # second shares the file and both runs' lines are kept.
  if [[ -n $err ]]; then
    :
  elif [[ -z $LOG_FILE ]]; then
    err="neither XDG_STATE_HOME nor HOME names an absolute directory"
  elif ! err="$({ mkdir -p -- "$LOG_DIR" && : >>"$LOG_FILE"; } 2>&1)"; then
    err="${err:-it could not be created}"
  else
    err=""
  fi
  if [[ -n $err ]]; then
    LOG_FILE=""
    _utilifex_log_at WARN err "cannot write a log file under ${LOG_DIR:-a state directory} ($err); logging to the console only"
  fi
  if [[ -n $relative ]]; then
    _utilifex_log_at WARN err "LOG_DIR \"$relative\" is not an absolute path and was ignored; logging to ${LOG_FILE:-the console}"
  fi
  export LOG_FILE LOG_DIR
}

# _utilifex_log_at LEVEL STREAM MESSAGE...: emit when LEVEL passes the filter. A line that
# cannot be written (a closed stdout) does not end the run, as before: the run's outcome is
# carried by its exit status and its report, not by its diagnostics.
_utilifex_log_at() {
  if _utilifex_log_should_emit "$1"; then
    _utilifex_log_emit "$@" || true # a line that cannot be written is not the run's failure
  fi
}

debug() { _utilifex_log_at DEBUG out "$@"; }
note() { _utilifex_log_at INFO out "$@"; }
warn() { _utilifex_log_at WARN err "$@"; }
log() { _utilifex_log_emit INFO none "$@"; }

die() {
  _utilifex_log_emit ERROR err "$@"
  exit 2
}

fail() {
  local message="$1" status="${2:-2}"
  _utilifex_log_emit ERROR err "$message"
  report_add_error "$message"
  # A clock that cannot be read makes the report say so and carry exit code 2 or more; the run
  # ends with the code the report carries.
  report_finalize failure "$status" || status="$_REPORT_EXIT_CODE"
  if [[ -n ${JSON_REPORT_PATH:-} ]]; then
    report_emit "$JSON_REPORT_PATH"
  fi
  exit "$status"
}

record_error() {
  warn "$1"
  report_add_error "$1"
}
