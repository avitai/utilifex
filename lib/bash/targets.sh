# shellcheck shell=bash
#
# targets.sh: parse the network targets a script is given on its command line.
#
# Idempotent. Needs portable.sh (is_local), which it sources.
#
# API:
#   parse_host_port TARGET [DEFAULT_PORT]
#       Sets TARGET_HOST and TARGET_PORT from `host:port`, from `host` (with
#       DEFAULT_PORT) or from `[v6addr]:port` and `[v6addr]` (TARGET_HOST is
#       then the address without its brackets; put them back where a command
#       wants them, as in `openssl s_client -connect "[$TARGET_HOST]:$TARGET_PORT"`).
#       Returns 1 and sets nothing for: an empty host; a host or port holding
#       whitespace, a newline or any other control character; a host beginning
#       with `-`, which the command it reaches would read as an option; a host
#       with a `:` outside brackets (an unbracketed IPv6 address is ambiguous);
#       a host written with anything but letters, digits, `.`, `-` and `_`
#       (inside brackets also `:` and a `%zone`), so no character a shell or
#       an option parser treats specially gets through;
#       a stray bracket; a port, given or default, that is not an integer from
#       1 to 65535 written without a leading zero; no port and no default.
#       It prints nothing: the caller reports the target it could not use.
#   remote_refusal SPEC
#       For a SPEC is_local (portable.sh) reads as remote, the host, user or remote name it
#       hands to ssh, rsync, rclone, restic or borg: [user@]host:path and [user@][v6]:path
#       (rsync, scp, borg), host::module, ssh://, sftp:// and rsync:// URLs, restic's
#       sftp:[user@]host:path and rclone:REMOTE:path, and rclone's remote:path,
#       remote,option=value:path and :backend:path. Prints why and returns 1 when one is empty,
#       begins with "-" (rsync hands the host to ssh as its first argument, which ssh reads as
#       an option: `-oProxyCommand=...:/x`) or holds a character parse_host_port refuses. The
#       one exception is a space inside a name that may be an rclone remote (remote:path and
#       remote,option=value:path, with no user and no brackets), which rclone allows ("Valid
#       remote names": "May not start with - or space", "May not end with space"); a space at
#       either end is refused. Prints nothing and returns 0 for a local SPEC and an acceptable
#       remote one. Call it for every path a script hands to one of those tools, before any
#       work.
#   require_remote OPTION SPEC
#       Exit 2 with "[ERROR] option OPTION: REFUSAL; nothing was done" when remote_refusal
#       refuses SPEC; return 0 otherwise. For the argument checks of a script.

[[ -n ${_UTILIFEX_TARGETS_LOADED:-} ]] && return 0
_UTILIFEX_TARGETS_LOADED=1

# is_local, which decides whether a path is a remote one at all.
# shellcheck source=portable.sh
. "${BASH_SOURCE[0]%/*}/portable.sh"

# The one rule for a host: letters, digits, ".", "-" and "_"; inside brackets an IPv6 address
# with an optional %zone. parse_host_port and remote_refusal both hold a host to it.
_UTILIFEX_HOST_NAME='^[A-Za-z0-9._-]+$'
_UTILIFEX_HOST_V6='^[A-Fa-f0-9:.]+(%[A-Za-z0-9._-]+)?$'
# A name that may be an rclone remote: the host rule, with spaces allowed inside it.
_UTILIFEX_REMOTE_NAME='^[A-Za-z0-9._-]+( +[A-Za-z0-9._-]+)*$'

parse_host_port() {
  local target="$1" default="${2:-}" host port rest allowed="$_UTILIFEX_HOST_NAME"
  [[ $target$default != *[[:space:][:cntrl:]]* ]] || return 1
  case "$target" in
    \[*)
      allowed="$_UTILIFEX_HOST_V6"
      rest="${target#\[}"
      [[ $rest == *\]* ]] || return 1
      host="${rest%%\]*}"
      rest="${rest#*\]}"
      case "$rest" in
        '') port="$default" ;;
        :?*) port="${rest#:}" ;;
        *) return 1 ;;
      esac
      ;;
    *:*:*) return 1 ;;
    *:?*)
      host="${target%%:*}"
      port="${target#*:}"
      ;;
    *:) return 1 ;;
    *)
      host="$target"
      port="$default"
      ;;
  esac
  [[ -n $host && $host != -* && $host =~ $allowed ]] || return 1
  [[ $port =~ ^[1-9][0-9]{0,4}$ ]] && ((port <= 65535)) || return 1
  # shellcheck disable=SC2034 # the two results, read by the caller
  TARGET_HOST="$host" TARGET_PORT="$port"
}

# _targets_user_host HEAD: split HEAD, "[user@]host[:rest]" or "[user@][v6addr][:rest]", into
# _TARGETS_USER, _TARGETS_HAS_USER (1 when an "@" gave one, even an empty one), _TARGETS_HOST
# and _TARGETS_V6 (1 for a bracketed host, given without its brackets).
_targets_user_host() {
  local head="$1" bracketed='^([^@[]*@)?\[([^]]*)\]'
  _TARGETS_USER="" _TARGETS_HAS_USER=0 _TARGETS_HOST="" _TARGETS_V6=0
  if [[ $head =~ $bracketed ]]; then
    [[ -z ${BASH_REMATCH[1]} ]] || _TARGETS_HAS_USER=1
    _TARGETS_USER="${BASH_REMATCH[1]%@}" _TARGETS_HOST="${BASH_REMATCH[2]}" _TARGETS_V6=1
    return 0
  fi
  head="${head%%:*}"
  if [[ $head == *@* ]]; then
    _TARGETS_HAS_USER=1 _TARGETS_USER="${head%@*}" _TARGETS_HOST="${head##*@}"
  else
    _TARGETS_HOST="$head"
  fi
}

# _targets_name_refusal WHAT NAME SPEC [KIND]: print why NAME, the WHAT of SPEC, may not be
# handed on, and return 1; print nothing and return 0 when it may. KIND is 0 for a host (the
# default), 1 for a bracketed IPv6 address, 2 for a name that may be an rclone remote.
_targets_name_refusal() {
  local what="$1" name="$2" spec="$3" allowed="$_UTILIFEX_HOST_NAME" also=""
  case "${4:-0}" in
    1) allowed="$_UTILIFEX_HOST_V6" ;;
    2)
      allowed="$_UTILIFEX_REMOTE_NAME"
      also=", or a space other than inside it"
      ;;
  esac
  if [[ -z $name ]]; then
    printf 'the remote path %s names no %s' "$spec" "$what"
  elif [[ $name == -* ]]; then
    printf 'the %s "%s" in %s begins with "-", which ssh and the tools that call it read as an option' \
      "$what" "$name" "$spec"
  elif [[ ! $name =~ $allowed ]]; then
    printf 'the %s "%s" in %s holds a character other than letters, digits, ".", "-" and "_"%s' \
      "$what" "$name" "$spec" "$also"
  else
    return 0
  fi
  return 1
}

remote_refusal() {
  local spec="$1" shown="${2:-$1}" rest head name kind
  is_local "$spec" && return 0
  rest="$spec"
  case "$rest" in
    ssh://* | sftp://* | rsync://*)
      # A URL: the authority, [user@]host[:port], runs to the first "/".
      head="${rest#*://}"
      _targets_user_host "${head%%/*}"
      ;;
    sftp:*)
      # restic's sftp backend: sftp:[user@]host:path.
      _targets_user_host "${rest#sftp:}"
      ;;
    rclone:*)
      # restic's rclone backend: rclone:REMOTE:path, an rclone path of its own.
      remote_refusal "${rest#rclone:}" "$shown"
      return
      ;;
    :*)
      # rclone's on-the-fly backend, :backend[,option=value...]:path.
      name="${rest#:}"
      name="${name%%:*}"
      _targets_name_refusal "backend name" "${name%%,*}" "$shown"
      return
      ;;
    *)
      # [user@]host:path (rsync, scp, borg), host::module (an rsync daemon), and an rclone
      # remote:path or remote,option=value:path, whose name runs to the first ",".
      head="${rest%%:*}"
      # A bracketed IPv6 host, [v6]:path or user@[v6]:path, holds colons of its own.
      if [[ $rest == \[* || ${rest%%:*} == *@\[* ]]; then head="$rest"; fi
      [[ $head == *@* || $head == \[* ]] || head="${head%%,*}"
      _targets_user_host "$head"
      ;;
  esac
  kind="$_TARGETS_V6"
  if ((_TARGETS_HAS_USER == 1)); then
    _targets_name_refusal user "$_TARGETS_USER" "$shown" || return 1
  elif [[ $kind == 0 && $rest != ssh://* && $rest != sftp:* && $rest != rsync://* ]]; then
    # No user, no brackets, not a URL or restic's sftp: remote:path or remote,option=value:path,
    # which may be an rclone remote.
    kind=2
  fi
  _targets_name_refusal "host or remote name" "$_TARGETS_HOST" "$shown" "$kind"
}

# require_remote OPTION SPEC: exit 2, naming OPTION, when remote_refusal refuses SPEC; called
# while the arguments are read, before any work, as require_choice is.
require_remote() {
  local refusal rc=0
  refusal="$(remote_refusal "$2")" || rc=$?
  ((rc == 0)) && return 0
  printf '[ERROR] option %s: %s; nothing was done\n' "$1" "$refusal" >&2
  exit 2
}
