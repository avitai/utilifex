# shellcheck shell=bash
#
# headers.sh: read a field of the header every script carries.
#
# Idempotent. The shell's reader of the header src/utilifex/headers.py reads for the Python tools,
# by the same rule, so the two cannot disagree about what a header says: a field is a line
# `# NAME: VALUE` (a shell script) or `NAME: VALUE` in the module docstring (a Python script,
# whose first line may open the docstring with a prefix such as `r"""`), in the first 60 lines,
# and the first value of a field stands. The value has the spaces around it removed. Pure bash:
# no command runs, so a script reads its own header before anything else.
#
# API:
#   header_field VAR FILE FIELD    set VAR to FIELD's value in FILE's header; return 1, with VAR
#                                  empty, when FILE cannot be read or has no such field
#   header_status STATUS REASON FILE
#                                  the release status (docs/style.md, "Required header"), the one
#                                  reader args.sh and bin/install.sh use, by the rule of
#                                  status_problems in src/utilifex/headers.py: return 0 with
#                                  STATUS "released", or "held" and REASON its Held-Reason ("no
#                                  reason given" without one); return 1, with STATUS empty and
#                                  HEADER_PROBLEM saying what is wrong, for a header whose Status
#                                  is missing or is neither value (never read as either state);
#                                  return 2 for a FILE with no header field at all, or that
#                                  cannot be read: no script (a test runner sourcing a helper)

[[ -n ${_UTILIFEX_HEADERS_LOADED:-} ]] && return 0
_UTILIFEX_HEADERS_LOADED=1

# src/utilifex/headers.py's _HEADER_LINES.
_UTILIFEX_HEADER_LINES=60

header_field() {
  local -n _hf_out="$1"
  # Every local is _hf_-prefixed: a name reference to a caller variable of the same name would
  # otherwise resolve to the local.
  local _hf_file="$2" _hf_field="$3" _hf_line _hf_n=0 _hf_value
  _hf_out=""
  [[ -f $_hf_file && -r $_hf_file ]] || return 1
  while ((_hf_n < _UTILIFEX_HEADER_LINES)) && IFS= read -r _hf_line; do
    _hf_n=$((_hf_n + 1))
    # As headers.py's _FIELD_LINE: an optional `#` or docstring opening, then NAME: VALUE.
    if [[ $_hf_line =~ ^[[:space:]]*(#|[rRbBuU]{0,2}\"\"\")?[[:space:]]*([A-Z][A-Za-z-]+):[[:space:]]*(.*)$ ]] &&
      [[ ${BASH_REMATCH[2]} == "$_hf_field" ]]; then
      _hf_value="${BASH_REMATCH[3]}"
      _hf_value="${_hf_value%"${_hf_value##*[![:space:]]}"}"
      _hf_out="$_hf_value"
      return 0
    fi
  done <"$_hf_file"
  return 1
}

# The fields a header holds: src/utilifex/headers.py's FIELDS.
_UTILIFEX_HEADER_FIELDS=" Purpose Tags Deps-Required Deps-Optional Python-Environment OS Status Held-Reason "

# shellcheck disable=SC2034 # HEADER_PROBLEM is a result, read by the caller on status 1
header_status() {
  local -n _hs_status="$1" _hs_reason="$2"
  local _hs_file="$3" _hs_line _hs_n=0 _hs_seen=0 _hs_name _hs_text
  local _hs_value="" _hs_has_value=0 _hs_held="" _hs_has_held=0
  _hs_status="" _hs_reason="" HEADER_PROBLEM=""
  [[ -f $_hs_file && -r $_hs_file ]] || return 2
  while ((_hs_n < _UTILIFEX_HEADER_LINES)) && IFS= read -r _hs_line; do
    _hs_n=$((_hs_n + 1))
    [[ $_hs_line =~ ^[[:space:]]*(#|[rRbBuU]{0,2}\"\"\")?[[:space:]]*([A-Z][A-Za-z-]+):[[:space:]]*(.*)$ ]] ||
      continue
    _hs_name="${BASH_REMATCH[2]}" _hs_text="${BASH_REMATCH[3]}"
    [[ $_UTILIFEX_HEADER_FIELDS == *" $_hs_name "* ]] || continue
    _hs_seen=1
    _hs_text="${_hs_text%"${_hs_text##*[![:space:]]}"}"
    # The first value of a field stands, as header_field and headers.py read it.
    if [[ $_hs_name == Status ]] && ((_hs_has_value == 0)); then
      _hs_has_value=1 _hs_value="$_hs_text"
    elif [[ $_hs_name == Held-Reason ]] && ((_hs_has_held == 0)); then
      _hs_has_held=1 _hs_held="$_hs_text"
    fi
  done <"$_hs_file"
  ((_hs_seen == 1)) || return 2
  case "$_hs_value" in
    released) _hs_status=released ;;
    held)
      _hs_status=held
      _hs_reason="${_hs_held:-no reason given}"
      ;;
    '')
      HEADER_PROBLEM="missing header field: Status"
      return 1
      ;;
    *)
      HEADER_PROBLEM="Status is \"$_hs_value\"; it must be released or held"
      return 1
      ;;
  esac
}
