# shellcheck shell=bash
#
# portable.sh: GNU-vs-BSD shims, command discovery, hash fallbacks.
#
# Required by most other lib/bash/ helpers. Sources cleanly on Linux + macOS.
# Idempotent. It refuses a bash older than 4.3 (namerefs, `${var,,}`, `mapfile -d`): every
# script sources it first, so the refusal is the first thing an old bash meets.
#
# API:
#   have CMD                       0 if CMD is on $PATH, else 1
#   require CMD [HINT]             die if CMD missing; HINT becomes part of error
#   is_integer VALUE               0 if VALUE is a whole number written in digits only, at most
#                                  2^63 - 1 (9223372036854775807), the largest bash integer
#   now_iso                        UTC ISO-8601 timestamp (Z suffix)
#   now_epoch                      seconds since epoch, a whole number (is_integer)
#   hash_key STR ...               stable hex hash of args; sha1 > sha256 > md5 > od
#                                  now_iso, now_epoch and hash_key read a command's output and
#                                  hold it to its shape: date(1) or the digest tool exiting 0
#                                  with nothing, or anything else, on its output is said on
#                                  stderr, and the function returns 1 printing nothing
#   path_operand VAR PATH          set VAR to PATH as an operand no command reads as an option
#                                  and find(1) never reads as an expression: "./PATH" unless
#                                  PATH begins with "/"; returns 1 for an empty PATH
#   physical_path PATH             PATH with every symbolic link resolved (pwd -P); for a
#                                  PATH that does not exist yet, its deepest existing ancestor
#                                  resolved and the rest appended
#   overlap_refusal SRC DST        for a copy between two local paths: print why it must be
#                                  refused and return 1 (DST is SRC, one inside the other, or
#                                  a path that cannot be resolved); print nothing, return 0
#   timeout_command                print the name of timeout(1) on PATH: timeout, else gtimeout
#                                  (GNU coreutils from Homebrew); return 1 when neither is there
#   is_local PATH                  0 if PATH is local as rsync and rclone read it: no colon, or a
#                                  "/" before the first one ("./a:b", "/abs/a:b"); 1 for a
#                                  remote path ("host:x", "user@host:x", "remote:x")
#   either_is_remote A B           0 if either A or B is a remote path (is_local)
#   os_kind                        prints linux | darwin | bsd | unknown
#   sed_inplace ARGS               cross-platform `sed -i` (handles BSD/GNU)
#   file_mode PATH                 permission bits in octal (e.g. 755), following a symlink
#   file_size PATH                 size in bytes, following a symlink
#   file_mtime PATH                modification time in seconds since the epoch, following a symlink
#   count_lines                    number of lines on stdin, a bare integer
#   parse_size SIZE                bytes of SIZE: digits with an optional unit b, k, m, g or t
#                                  (either case; powers of 1024), as 512, 4k, 10M. Prints
#                                  nothing and returns 1 for anything else, and for a size
#                                  whose bytes do not fit in 64 bits. Never evaluates SIZE.
#
# file_mode, file_size and file_mtime print nothing and return 1 when the file
# cannot be read; the caller reports it.

[[ -n ${_UTILIFEX_PORTABLE_LOADED:-} ]] && return 0
_UTILIFEX_PORTABLE_LOADED=1

# _utilifex_require_bash MAJOR MINOR: 0 for bash 4.3 or newer; otherwise a message on stderr and 1.
# Written for bash 3.2 to parse and run: macOS ships /bin/bash 3.2.
_utilifex_require_bash() {
  if [ "$1" -gt 4 ] || { [ "$1" -eq 4 ] && [ "$2" -ge 3 ]; }; then
    return 0
  fi
  printf '[ERROR] bash 4.3 or newer is needed; %s is bash %s.%s (on macOS: brew install bash)\n' \
    "${BASH:-bash}" "$1" "$2" >&2
  return 1
}
_utilifex_require_bash "${BASH_VERSINFO[0]}" "${BASH_VERSINFO[1]}" || exit 2

have() { command -v "$1" >/dev/null 2>&1; }

require() {
  local cmd="$1" hint="${2:-}"
  have "$cmd" && return 0
  if [[ -n $hint ]]; then
    printf '[ERROR] required command "%s" not found: %s\n' "$cmd" "$hint" >&2
  else
    printf '[ERROR] required command "%s" not found\n' "$cmd" >&2
  fi
  exit 2
}

# Digits only: no sign, no decimal point, no space, and at most 2^63 - 1, the largest bash
# integer: arithmetic wraps past it without an error. Both tests read VALUE as text, which
# never evaluates it. Here, not in args.sh, so the clock below is held to it too.
is_integer() { [[ ${1-} =~ ^[0-9]+$ ]] && _utilifex_fits_int64 "$1"; }

# _utilifex_misread COMMAND VALUE SHAPE: say on stderr that COMMAND exited 0 but printed VALUE,
# which is not SHAPE, and return 1. Straight to stderr, not through log.sh, whose own lines read
# the clock.
_utilifex_misread() {
  printf '[ERROR] %s printed "%s", not %s\n' "$1" "$2" "$3" >&2
  return 1
}

# now_iso and now_epoch: date(1)'s exit status alone is not the time. What it printed is held to
# the shape asked for, so an empty or garbage value never reaches a report or arithmetic; one
# that is not is said on stderr, and the function returns 1 printing nothing.
now_iso() {
  local value
  value="$(date -u +"%Y-%m-%dT%H:%M:%SZ")" || return 1
  [[ $value =~ ^[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2}Z$ ]] ||
    _utilifex_misread 'date -u +%Y-%m-%dT%H:%M:%SZ' "$value" "a UTC time" || return 1
  printf '%s\n' "$value"
}

now_epoch() {
  local value
  value="$(date +%s)" || return 1
  is_integer "$value" || _utilifex_misread 'date +%s' "$value" "a number of seconds" || return 1
  printf '%s\n' "$value"
}

# hash_key: each tool's output is read whole and trimmed here, so its exit status is the
# function's: a digest tool that fails is not masked by a later pipe stage. Its exit status
# alone is not the key either: what it printed must be a hexadecimal digest, or the function
# says so on stderr and returns 1, printing nothing. An empty key would name the parent of
# every key's directory (ultra-copy.sh's cache root).
hash_key() {
  local s digest tool
  s="$(printf '%s|' "$@")"
  if have sha1sum; then
    tool=sha1sum
    digest="$(printf '%s' "$s" | sha1sum)" || return 1
    digest="${digest%% *}"
  elif have shasum; then
    tool="shasum -a 1"
    digest="$(printf '%s' "$s" | shasum -a 1)" || return 1
    digest="${digest%% *}"
  elif have sha256sum; then
    tool=sha256sum
    digest="$(printf '%s' "$s" | sha256sum)" || return 1
    digest="${digest%% *}"
  elif have md5sum; then
    tool=md5sum
    digest="$(printf '%s' "$s" | md5sum)" || return 1
    digest="${digest%% *}"
  elif have md5; then
    tool=md5
    # BSD md5 prints the bare digest, or "MD5 (...) = digest": the last word either way.
    digest="$(printf '%s' "$s" | md5)" || return 1
    digest="${digest##* }"
  else
    tool="od -An -tx1"
    digest="$(printf '%s' "$s" | od -An -tx1)" || return 1
    digest="${digest//[[:space:]]/}"
  fi
  if [[ ! $digest =~ ^[0-9A-Fa-f]+$ ]]; then
    printf '[ERROR] %s printed no hexadecimal digest ("%s")\n' "$tool" "$digest" >&2
    return 1
  fi
  printf '%s\n' "$digest"
}

# path_operand VAR PATH: find(1) has no "--" (POSIX: "find [-H|-L] path... [operand_expression...]"),
# and the GNU findutils manual (2.1, "Starting points") reads a starting point that begins with
# "-", or is one of "!", "(", ")" and ",", as the start of the expression, walking "." in its
# place. "./" before a relative path makes it unmistakably a path for find and for every other
# command. An empty PATH sets nothing: "./" would be the current directory.
path_operand() {
  local -n _po_out="$1"
  [[ -n ${2-} ]] || return 1
  if [[ $2 == /* ]]; then
    _po_out="$2"
  else
    _po_out="./$2"
  fi
}

# physical_path PATH: returns 1, printing nothing, when the part of PATH that does not exist
# holds "." or "..", which only an existing directory resolves, or when cd cannot enter the
# part that does.
physical_path() {
  local path="$1" rest="" base
  [[ $path == /* ]] || path="$PWD/$path"
  while [[ $path == */ && $path != / ]]; do path="${path%/}"; done
  while [[ ! -d $path ]]; do
    base="${path##*/}"
    [[ $base != . && $base != .. ]] || return 1
    rest="/$base$rest"
    path="${path%/*}"
    [[ -n $path ]] || path=/
  done
  path="$(cd -P -- "$path" && pwd -P)" || return 1
  # "/" and a rest would make "//name"; the root alone stays "/".
  [[ $path != / || -z $rest ]] || path=""
  printf '%s\n' "$path$rest"
}

# overlap_refusal SRC DST: rsync-resumable.sh and ultra-copy.sh refuse the same three layouts,
# each judged on the physical paths: a copy into itself, a destination inside the source (each
# run would copy the copy again) and a source inside the destination.
overlap_refusal() {
  local src="$1" dst="$2" src_real dst_real
  if ! src_real="$(physical_path "$src")"; then
    printf 'could not resolve the source %s' "$src"
    return 1
  fi
  if ! dst_real="$(physical_path "$dst")"; then
    printf 'could not resolve the destination %s' "$dst"
    return 1
  fi
  if [[ $src_real == "$dst_real" ]]; then
    printf 'the destination %s is the source %s (%s); nothing was copied' "$dst" "$src" "$src_real"
    return 1
  fi
  if [[ $src_real == / || $dst_real == "$src_real"/* ]]; then
    printf 'the destination %s lies inside the source %s (%s); each run would copy the copy again; nothing was copied' \
      "$dst" "$src" "$dst_real"
    return 1
  fi
  if [[ $dst_real == / || $src_real == "$dst_real"/* ]]; then
    printf 'the source %s lies inside the destination %s (%s); nothing was copied' "$src" "$dst" "$src_real"
    return 1
  fi
}

# timeout_command: GNU coreutils installs timeout(1); Homebrew's coreutils on macOS installs it
# as gtimeout ("Commands also provided by macOS ... have been installed with the prefix 'g'",
# brew info coreutils), and macOS has none of its own.
timeout_command() {
  if have timeout; then
    printf 'timeout\n'
  elif have gtimeout; then
    printf 'gtimeout\n'
  else
    return 1
  fi
}

# is_local PATH: decided as rsync and rclone decide it. rsync(1), GENERAL: the remote-shell
# transport "is used whenever the source or destination path contains a single colon (:)
# separator after a host specification"; rclone(1), "Syntax of remote paths": "/path/to/dir
# This refers to the local file system", "remote:path/to/dir" a remote, whose name "May only
# contain 0-9, A-Z, a-z, _, -, . and space" ("Valid remote names"). So a "/" before the first
# colon makes PATH local ("./a:b", "/abs/a:b", "a/b:c"), and a colon with no "/" before it makes
# it remote ("host:x", "user@host:x", "[::1]:x", "remote:x", ":backend:x"), as rsync
# 3.2.8 and rclone 1.60.1 read them. Reading every path with a colon as remote would make the
# callers skip their checks of a local destination such as "$PWD/d:1".
is_local() {
  local path="${1-}"
  [[ $path != *:* ]] && return 0
  [[ ${path%%:*} == */* ]]
}

either_is_remote() {
  ! { is_local "$1" && is_local "$2"; }
}

os_kind() {
  case "$(uname -s)" in
    Linux) printf 'linux' ;;
    Darwin) printf 'darwin' ;;
    *BSD) printf 'bsd' ;;
    *) printf 'unknown' ;;
  esac
}

# sed_inplace EXPR FILE [FILE ...]
# Wraps `sed -i` with a flavor-detect: GNU sed wants `-i`, BSD wants `-i ''`.
sed_inplace() {
  local expr="$1"
  shift
  if sed --version >/dev/null 2>&1; then
    sed -i -E -e "$expr" "$@"
  else
    sed -i '' -E -e "$expr" "$@"
  fi
}

# _stat_field GNU_FORMAT BSD_FORMAT PATH
#   Prints one stat(1) field of the file PATH names, following a symbolic link,
#   and returns 1, printing nothing, when stat fails or answers a non-number.
#   The branch comes from os_kind, never from trying one form and falling back:
#   on GNU, `stat -f` reports the file system and prints a plausible wrong
#   answer. A platform os_kind does not recognise gets the GNU form, which a
#   BSD stat refuses rather than misreads.
_stat_field() {
  local gnu="$1" bsd="$2" path="$3" value
  case "$(os_kind)" in
    # stat's own message is dropped: its status is returned, and the caller names the file.
    darwin | bsd) value="$(stat -L -f "$bsd" -- "$path" 2>/dev/null)" || return 1 ;;
    # The same for GNU stat.
    *) value="$(stat -L -c "$gnu" -- "$path" 2>/dev/null)" || return 1 ;;
  esac
  [[ $value =~ ^[0-9]+$ ]] || return 1
  printf '%s\n' "$value"
}

file_mode() {
  local raw
  raw="$(_stat_field '%a' '%Mp%Lp' "$1")" || return 1
  [[ $raw =~ ^[0-7]+$ ]] || return 1
  # BSD prints the special bits as a leading digit, 0 when none is set.
  printf '%o\n' "$((8#$raw))"
}

file_size() { _stat_field '%s' '%z' "$1"; }

file_mtime() { _stat_field '%Y' '%m' "$1"; }

# count_lines: wc -l on stdin without the padding BSD wc adds.
count_lines() {
  local n
  n="$(wc -l)" || return 1
  n="${n//[[:space:]]/}"
  [[ $n =~ ^[0-9]+$ ]] || return 1
  printf '%s\n' "$n"
}

# _utilifex_fits_int64 DIGITS: 0 when DIGITS, a string of decimal digits, is at most
# 2^63 - 1 = 9223372036854775807, the largest bash integer; 1 otherwise. Bash arithmetic past it
# wraps without an error (10#9223372036854775808 is negative), so DIGITS is read as text: its
# length without leading zeros, then a 19-digit value as its first 18 digits and its last.
_utilifex_fits_int64() {
  local digits="${1#"${1%%[!0]*}"}"
  ((${#digits} <= 19)) || return 1
  ((${#digits} == 19)) || return 0
  local head="${digits:0:18}" last="${digits:18}"
  ((10#$head < 922337203685477580 || (10#$head == 922337203685477580 && last <= 7)))
}

parse_size() {
  [[ ${1-} =~ ^([0-9]+)([bBkKmMgGtT]?)$ ]] || return 1
  local digits="${BASH_REMATCH[1]}" unit="${BASH_REMATCH[2],,}" shift=0 n
  case "$unit" in
    k) shift=10 ;;
    m) shift=20 ;;
    g) shift=30 ;;
    t) shift=40 ;;
  esac
  _utilifex_fits_int64 "$digits" || return 1
  # The unit's multiplication is checked before it is made: n << shift fits only when n does
  # not exceed (2^63 - 1) >> shift.
  n=$((10#$digits))
  ((n <= (9223372036854775807 >> shift))) || return 1
  printf '%s\n' "$((n << shift))"
}
