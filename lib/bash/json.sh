# shellcheck shell=bash
#
# json.sh: minimal JSON-report emitter for `utilifex` scripts.
#
# Idempotent. No `jq` required for emission. The schema defined here must
# keep the fields of `src/utilifex/report.py`, so consumers can read either;
# `tests/lib/test_report_parity.py` compares the two.
#
# Schema v1:
# {
#   "schema_version": 1,
#   "name":           "<script basename, no extension>",
#   "category":       "<lib|backup|git|...>",
#   "version":        "<repo VERSION at run time>",
#   "started_at":     "2026-04-27T10:30:00Z",
#   "ended_at":       "2026-04-27T10:35:01Z",
#   "duration_seconds": 301,
#   "exit_code":      0,
#   "status":         "success|failure|partial|dry-run",
#   "host":           "<short hostname>",
#   "os":             "linux|darwin|...",
#   "user":           "<username>",
#   "log_file":       "<absolute path or empty>",
#   "params":         { ... script-specific ... },
#   "counts":         { ... script-specific ... },
#   "errors":         [ "string", ... ],
#   "warnings":       [ "string", ... ]
# }
#
# API:
#   report_init NAME [CATEGORY]    prepare in-memory report; capture started_at
#   report_set_param KEY VALUE     params.KEY (string)
#   report_set_count KEY VALUE     counts.KEY, a whole number from -(2^63 - 1) to 2^63 - 1 in
#                                  its canonical spelling (no leading zero, no "+", no "-0");
#                                  anything else is refused with a message and status 2, as
#                                  utilifex.report refuses it, so both write the same count
#   report_add_error MSG           errors[] append
#   report_add_warning MSG         warnings[] append
#   report_finalize STATUS RC      set status, exit_code, ended_at, duration
#   report_emit PATH               write JSON to PATH, whole or not at all (files.sh), with
#                                  the mode a plain redirection would give
#   json_escape STRING             stable string escape used internally
#
# Caller is responsible for honoring --json-report flag (write to PATH if set).

[[ -n ${_UTILIFEX_JSON_LOADED:-} ]] && return 0
_UTILIFEX_JSON_LOADED=1

# report_emit writes through files.sh, which sits beside this file.
# shellcheck source=files.sh
. "${BASH_SOURCE[0]%/*}/files.sh"

# Schema constant: bumped only on breaking changes shared with Python.
_UTILIFEX_REPORT_SCHEMA_VERSION=1

# Internal state: flat namespaced vars to avoid associative-array pitfalls
# on bash 3 (bash 4+ is already required, but flat vars are simpler to inspect).
_REPORT_NAME=""
_REPORT_CATEGORY=""
_REPORT_VERSION=""
_REPORT_STARTED_AT=""
_REPORT_STARTED_EPOCH=0
_REPORT_ENDED_AT=""
_REPORT_DURATION=0
_REPORT_EXIT_CODE=0
_REPORT_STATUS="unknown"
_REPORT_HOST=""
_REPORT_OS=""
_REPORT_USER=""
_REPORT_LOG_FILE=""
_REPORT_PARAM_KEYS=()
_REPORT_PARAM_VALS=()
_REPORT_COUNT_KEYS=()
_REPORT_COUNT_VALS=()
_REPORT_ERRORS=()
_REPORT_WARNINGS=()

# One run of well-formed UTF-8 (The Unicode Standard, Table 3-7): no overlong form, no
# surrogate, nothing past U+10FFFF. Matched in the C locale, byte by byte.
_UTILIFEX_UTF8_RUN=$'^([\x01-\x7f]|[\xc2-\xdf][\x80-\xbf]|\xe0[\xa0-\xbf][\x80-\xbf]'
_UTILIFEX_UTF8_RUN+=$'|[\xe1-\xec\xee\xef][\x80-\xbf][\x80-\xbf]|\xed[\x80-\x9f][\x80-\xbf]'
_UTILIFEX_UTF8_RUN+=$'|\xf0[\x90-\xbf][\x80-\xbf][\x80-\xbf]|[\xf1-\xf3][\x80-\xbf][\x80-\xbf][\x80-\xbf]'
_UTILIFEX_UTF8_RUN+=$'|\xf4[\x80-\x8f][\x80-\xbf][\x80-\xbf])+'

# The control characters JSON strings may not hold raw (RFC 8259, section 7: "All Unicode
# characters may be placed within the quotation marks, except for the characters that MUST be
# escaped: quotation mark, reverse solidus, and the control characters (U+0000 through
# U+001F)"), each with its escape: the short form where one exists, else \u00XX, as Python's
# json module writes them. U+0000 is left out: a bash string cannot hold it.
_UTILIFEX_JSON_CONTROLS=()
_UTILIFEX_JSON_CONTROL_ESCAPES=()
_utilifex_json_controls() {
  local code char escape
  for ((code = 1; code < 32; code++)); do
    printf -v char '%b' "\\x$(printf '%02x' "$code")"
    case "$code" in
      8) escape='\b' ;;
      9) escape='\t' ;;
      10) escape='\n' ;;
      12) escape='\f' ;;
      13) escape='\r' ;;
      *) printf -v escape '\\u%04x' "$code" ;;
    esac
    _UTILIFEX_JSON_CONTROLS+=("$char")
    _UTILIFEX_JSON_CONTROL_ESCAPES+=("$escape")
  done
}
_utilifex_json_controls

# _utilifex_utf8_clean VAR STRING: set VAR to STRING with each byte that is not part of
# well-formed UTF-8 written as the four characters \xHH, lowercase, as Python's
# "backslashreplace" decodes it: the report stays UTF-8, and the byte's value stays readable.
# A variable, not printed output: a command substitution would drop trailing newlines.
_utilifex_utf8_clean() {
  local -n _uc_out="$1"
  local LC_ALL=C _uc_rest="${2-}" _uc_byte
  _uc_out=""
  if [[ $_uc_rest != *[$'\x80'-$'\xff']* ]]; then
    _uc_out="$_uc_rest"
    return 0
  fi
  while [[ -n $_uc_rest ]]; do
    if [[ $_uc_rest =~ $_UTILIFEX_UTF8_RUN ]]; then
      _uc_out+="${BASH_REMATCH[0]}"
      _uc_rest="${_uc_rest:${#BASH_REMATCH[0]}}"
      [[ -n $_uc_rest ]] || break
    fi
    printf -v _uc_byte '\\x%02x' "'${_uc_rest:0:1}"
    _uc_out+="$_uc_byte"
    _uc_rest="${_uc_rest:1}"
  done
}

# Byte by byte in the C locale: no character a backslash, a quote or a control character is
# part of a multibyte one.
json_escape() {
  local LC_ALL=C s i
  _utilifex_utf8_clean s "${1-}"
  s=${s//\\/\\\\}
  s=${s//\"/\\\"}
  if [[ $s == *[$'\x01'-$'\x1f']* ]]; then
    for i in "${!_UTILIFEX_JSON_CONTROLS[@]}"; do
      s=${s//"${_UTILIFEX_JSON_CONTROLS[$i]}"/"${_UTILIFEX_JSON_CONTROL_ESCAPES[$i]}"}
    done
  fi
  printf '%s' "$s"
}

_utilifex_repo_version() {
  local v=""
  if [[ -n ${UTILIFEX_VERSION:-} ]]; then
    printf '%s' "$UTILIFEX_VERSION"
    return 0
  fi
  # From this file's absolute directory: a relative one ("lib") never reaches "/", and
  # cutting its last part forever would never end.
  local src="${BASH_SOURCE[0]}" d
  [[ $src == */* ]] || src="./$src"
  d="$(cd -- "${src%/*}" && pwd)" || d=""
  while [[ -n $d && $d != "/" ]]; do
    if [[ -f "$d/VERSION" ]]; then
      v="$(<"$d/VERSION")"
      v="${v//$'\n'/}"
      printf '%s' "$v"
      return 0
    fi
    d="${d%/*}"
  done
  printf 'unknown'
}

# The first label of the name gethostname(2) returns, which bash holds in $HOSTNAME: what
# utilifex.report reads with socket.gethostname(), with no command to run or fail.
_utilifex_short_host() {
  local host="${HOSTNAME:-unknown}"
  printf '%s' "${host%%.*}"
}

_utilifex_user() { printf '%s' "${USER:-${LOGNAME:-unknown}}"; }

report_init() {
  local started epoch
  # A clock that cannot be read starts no report: now_iso and now_epoch say why on stderr.
  started="$(now_iso)" || return 1
  epoch="$(now_epoch)" || return 1
  _REPORT_NAME="$1"
  _REPORT_CATEGORY="${2:-}"
  _REPORT_VERSION="$(_utilifex_repo_version)"
  _REPORT_STARTED_AT="$started"
  _REPORT_STARTED_EPOCH="$epoch"
  _REPORT_HOST="$(_utilifex_short_host)"
  _REPORT_OS="$(os_kind)"
  _REPORT_USER="$(_utilifex_user)"
  _REPORT_LOG_FILE="${LOG_FILE:-}"
  _REPORT_PARAM_KEYS=()
  _REPORT_PARAM_VALS=()
  _REPORT_COUNT_KEYS=()
  _REPORT_COUNT_VALS=()
  _REPORT_ERRORS=()
  _REPORT_WARNINGS=()
  _REPORT_STATUS="running"
  _REPORT_EXIT_CODE=0
}

report_set_param() {
  _REPORT_PARAM_KEYS+=("$1")
  _REPORT_PARAM_VALS+=("$2")
}

report_set_count() {
  local value="${2-}"
  if [[ ! $value =~ ^(0|-?[1-9][0-9]*)$ ]] || ! _utilifex_fits_int64 "${value#-}"; then
    printf '[ERROR] report_set_count %s: "%s" is not a whole number from -(2^63 - 1) to 2^63 - 1\n' \
      "$1" "$value" >&2
    return 2
  fi
  _REPORT_COUNT_KEYS+=("$1")
  _REPORT_COUNT_VALS+=("$value")
}

report_add_error() { _REPORT_ERRORS+=("$1"); }
report_add_warning() { _REPORT_WARNINGS+=("$1"); }

# report_finalize STATUS RC: when the clock cannot be read at the end, the report becomes a
# failure saying so, with exit code 2 (or RC when it is higher), no ended_at and no duration
# measured (0), and the function returns 1: the caller's run cannot end as a success. fail and
# the trap handlers still write such a report.
report_finalize() {
  local status="$1" rc="${2:-0}" ended now
  if ! ended="$(now_iso)" || ! now="$(now_epoch)"; then
    _REPORT_ERRORS+=("could not read the clock at the end of the run")
    _REPORT_STATUS=failure
    ((rc >= 2)) || rc=2
    _REPORT_EXIT_CODE="$rc"
    _REPORT_ENDED_AT=""
    _REPORT_DURATION=0
    return 1
  fi
  _REPORT_STATUS="$status"
  _REPORT_EXIT_CODE="$rc"
  _REPORT_ENDED_AT="$ended"
  # Both are whole numbers (now_epoch), so the arithmetic reads digits only.
  _REPORT_DURATION=$((10#$now - 10#$_REPORT_STARTED_EPOCH))
}

_emit_str() {
  local escaped
  escaped="$(json_escape "$1")"
  printf '"%s"' "$escaped"
}

_emit_str_array() {
  local -n arr=$1 || return 1
  local i first=1
  printf '['
  for i in "${arr[@]+"${arr[@]}"}"; do
    if ((first)); then
      first=0
    else
      printf ', '
    fi
    _emit_str "$i"
  done
  printf ']'
}

_emit_str_object() {
  # $1=keys-array-name $2=values-array-name; values are emitted as strings
  local -n keys=$1 || return 1
  local -n vals=$2 || return 1
  local i first=1
  printf '{'
  for ((i = 0; i < ${#keys[@]}; i++)); do
    if ((first)); then
      first=0
    else
      printf ', '
    fi
    _emit_str "${keys[$i]}"
    printf ': '
    _emit_str "${vals[$i]}"
  done
  printf '}'
}

_emit_num_object() {
  local -n keys=$1 || return 1
  local -n vals=$2 || return 1
  local i first=1
  printf '{'
  for ((i = 0; i < ${#keys[@]}; i++)); do
    if ((first)); then
      first=0
    else
      printf ', '
    fi
    _emit_str "${keys[$i]}"
    printf ': '
    # report_set_count holds every value to a canonical whole number.
    printf '%s' "${vals[$i]}"
  done
  printf '}'
}

report_emit() {
  local out="$1"
  local tmp
  output_begin tmp "$out" || return 1
  {
    printf '{\n'
    printf '  "schema_version": %d,\n' "$_UTILIFEX_REPORT_SCHEMA_VERSION"
    printf '  "name": '
    _emit_str "$_REPORT_NAME"
    printf ',\n'
    printf '  "category": '
    _emit_str "$_REPORT_CATEGORY"
    printf ',\n'
    printf '  "version": '
    _emit_str "$_REPORT_VERSION"
    printf ',\n'
    printf '  "started_at": '
    _emit_str "$_REPORT_STARTED_AT"
    printf ',\n'
    printf '  "ended_at": '
    _emit_str "$_REPORT_ENDED_AT"
    printf ',\n'
    printf '  "duration_seconds": %d,\n' "$_REPORT_DURATION"
    printf '  "exit_code": %d,\n' "$_REPORT_EXIT_CODE"
    printf '  "status": '
    _emit_str "$_REPORT_STATUS"
    printf ',\n'
    printf '  "host": '
    _emit_str "$_REPORT_HOST"
    printf ',\n'
    printf '  "os": '
    _emit_str "$_REPORT_OS"
    printf ',\n'
    printf '  "user": '
    _emit_str "$_REPORT_USER"
    printf ',\n'
    printf '  "log_file": '
    _emit_str "$_REPORT_LOG_FILE"
    printf ',\n'
    printf '  "params": '
    _emit_str_object _REPORT_PARAM_KEYS _REPORT_PARAM_VALS
    printf ',\n'
    printf '  "counts": '
    _emit_num_object _REPORT_COUNT_KEYS _REPORT_COUNT_VALS
    printf ',\n'
    printf '  "errors": '
    _emit_str_array _REPORT_ERRORS
    printf ',\n'
    printf '  "warnings": '
    _emit_str_array _REPORT_WARNINGS
    printf '\n}\n'
  } >"$tmp"
  output_commit "$tmp" "$out"
}
