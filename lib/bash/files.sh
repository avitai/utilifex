# shellcheck shell=bash
#
# files.sh: list the files under a directory, and write an output only when it is complete.
#
# Idempotent. Needs bash 4.3 (namerefs) and portable.sh, which it sources. Registers its
# temporary files with cleanup_push when traps.sh is loaded, so a run that fails or is ended by
# INT or TERM leaves none behind.
#
# API:
#   collect_files ARRAY ERRORS DIR [TEST...]
#       Fill the array named ARRAY with what `find -H DIR TEST... -print0` prints, sorted in
#       byte order (`LC_ALL=C sort -z`), read NUL-separated so any file name, a newline
#       included, stays whole. -H follows DIR itself when it is a symbolic link to a directory,
#       and no link found under it (find(1): "Do not follow symbolic links, except while
#       processing the command line arguments"). DIR reaches find as path_operand gives it
#       (portable.sh: "./DIR" unless it begins with "/"), so a DIR named "-delete", "!" or "("
#       is never read as an expression; the names are given back as DIR spells them, except
#       that a DIR find would misread keeps its "./" ("./-delete/x"). Fill the array
#       named ERRORS with the lines find wrote to stderr (an unreadable directory), or "find
#       exited N" when it failed without one; empty when find succeeded. What find did list is
#       kept either way: the caller reports ERRORS, finishes, and exits 2. -print0 is appended,
#       so TEST may hold a prune branch: `\( -name .git -prune \) -o -type f` prints only the
#       files. Returns 1, with the reason in ERRORS and ARRAY empty, when DIR does not exist or
#       is not a directory, and when the listing could not be made or sorted: mktemp -d giving
#       no directory, or sort failing or printing anything but the entries find printed, each
#       as often, in byte order (a sort that exits 0 having printed nothing would otherwise make
#       a full directory read as an empty one).
#   output_begin VAR DEST
#       Create an empty file beside DEST (DEST.XXXXXX, so the final rename stays on one file
#       system) and store its path in the variable named VAR. Its mode is DEST's when DEST is
#       a file it replaces, else the one `>DEST` would give a new file (0666 less the umask,
#       where mktemp gives 0600). Refuses what output_check refuses. Returns 1, setting
#       nothing, when it refuses or the file cannot be created.
#   output_begin_partial VAR DEST
#       output_begin, and a cleanup that runs output_commit_partial however the run ends early
#       (an error, INT, TERM, HUP): for a series of samples appended as they are taken, where
#       the part taken before the end is still the run's result. The run's own end calls
#       output_commit_partial itself, so a rename that fails there is the run's failure.
#   output_commit_partial TMP DEST
#       output_commit when TMP holds at least one byte. A series with no sample is not a
#       partial series: an empty TMP is not renamed (the cleanup stack removes it), DEST keeps
#       what it held, and the return is 0. Also 0, doing nothing, once TMP has been moved.
#   output_check DEST
#       0 when DEST may be written now: it does not exist or is a regular file, and its
#       directory exists and can be written. Otherwise a message naming DEST and 1: a DEST that
#       is a directory, a symbolic link (to anything: it is neither written through nor
#       replaced) or any other file that is not a regular one (a FIFO, a socket, a device such
#       as /dev/null), or whose directory is missing or cannot be written. Creates nothing.
#       Call it before any work for a path the run writes only at its end, so a run never does
#       its work and then fails to deliver it.
#   output_commit TMP DEST
#       Rename TMP over DEST; returns 1 with a message when output_check refuses DEST now,
#       else mv's status. A run that ends before this leaves DEST as it was, and the cleanup
#       stack removes TMP. Over a regular file with other hard links, the rename replaces this
#       name only, and the other names keep the old content: what every rename-based writer
#       does (GNU sed -i, rsync without --inplace). A script that writes to a stream (`-`)
#       where its help says so writes there directly and never calls these.

[[ -n ${_UTILIFEX_FILES_LOADED:-} ]] && return 0
_UTILIFEX_FILES_LOADED=1

# portable.sh: file_mode and os_kind.
# shellcheck source=portable.sh
. "${BASH_SOURCE[0]%/*}/portable.sh"

# _files_cleanup CMD [ARG...]: register the command with cleanup_push when traps.sh is loaded.
_files_cleanup() {
  if declare -F cleanup_push >/dev/null; then
    cleanup_push "$@"
  fi
}

# _files_error MESSAGE: log MESSAGE at ERROR through log.sh when it is loaded, else to stderr.
_files_error() {
  if declare -F _utilifex_log_emit >/dev/null; then
    _utilifex_log_emit ERROR err "$1"
  else
    printf '[ERROR] %s\n' "$1" >&2
  fi
}

collect_files() {
  local -n _cf_found="$1" _cf_errors="$2"
  local _cf_dir="$3" _cf_operand _cf_keep _cf_work _cf_rc=0 _cf_item
  shift 3
  _cf_found=()
  _cf_errors=()
  # find names a missing root on stderr and exits 1, which would read as one unreadable entry
  # of a listing; a file given as the root would list itself. Both are the caller's error.
  if [[ ! -e $_cf_dir && ! -L $_cf_dir ]]; then
    _cf_errors=("$_cf_dir: does not exist")
    return 1
  fi
  if [[ ! -d $_cf_dir ]]; then
    _cf_errors=("$_cf_dir: not a directory")
    return 1
  fi
  path_operand _cf_operand "$_cf_dir"
  # The names come back as the caller spelled DIR, unless DIR is one find would misread: then
  # they keep the "./" that made it a path.
  case "$_cf_dir" in
    -* | '!' | '(' | ')' | ',' | /*) _cf_keep=1 ;;
    *) _cf_keep=0 ;;
  esac
  if ! _files_temp_dir _cf_work; then
    _cf_errors=("mktemp -d gave no temporary directory to list $_cf_dir in")
    return 1
  fi
  _files_cleanup rm -rf -- "$_cf_work"
  find -H "$_cf_operand" "$@" -print0 >"$_cf_work/found" 2>"$_cf_work/errors" || _cf_rc=$?
  # POSIX find: ">0 An error occurred". Its messages name what it could not read.
  if ((_cf_rc != 0)); then
    while IFS= read -r _cf_item || [[ -n $_cf_item ]]; do
      [[ -z $_cf_item ]] || _cf_errors+=("$_cf_item")
    done <"$_cf_work/errors"
    ((${#_cf_errors[@]} > 0)) || _cf_errors=("find exited $_cf_rc")
  fi
  # Byte order, the same in every locale and on every machine. sort's exit status alone is not
  # taken as the result: _files_sorted_listing holds what it printed to what find listed.
  _cf_rc=0
  if ! LC_ALL=C sort -z -- "$_cf_work/found" >"$_cf_work/sorted"; then
    _cf_errors+=("could not sort the listing of $_cf_dir")
    _cf_rc=1
  else
    _files_sorted_listing _cf_found "$_cf_work/found" "$_cf_work/sorted" "$_cf_dir" _cf_errors ||
      _cf_rc=$?
  fi
  if ((_cf_rc != 0)); then
    # The failed sort is what is reported; the cleanup stack removes the listing at exit.
    rm -rf -- "$_cf_work" || true
    return 1
  fi
  if ((_cf_keep == 0)); then
    for _cf_item in "${!_cf_found[@]}"; do
      _cf_found[_cf_item]="${_cf_found[_cf_item]#./}"
    done
  fi
  # A temporary listing left behind does not change the result, and the EXIT trap tries again.
  rm -rf -- "$_cf_work" || true
}

# _files_temp_dir VAR: set VAR to a new temporary directory from mktemp -d, and return 1, setting
# nothing, unless mktemp printed the absolute path of a directory that exists: its exit status
# alone is not the result, and an empty path would put the listing under "/".
_files_temp_dir() {
  local -n _ftd_out="$1"
  local _ftd_dir
  _ftd_dir="$(mktemp -d)" || return 1
  [[ $_ftd_dir == /* && -d $_ftd_dir && ! -L $_ftd_dir ]] || return 1
  _ftd_out="$_ftd_dir"
}

# _files_sorted_listing ARRAY FOUND SORTED DIR ERRORS: fill ARRAY with the NUL-separated names in
# SORTED when they are the names in FOUND, as many and each as often, in byte order; otherwise
# leave ARRAY empty, add the reason to ERRORS, naming DIR, and return 1. sort(1) exiting 0 with
# nothing on its output would otherwise make a full directory read as an empty one.
_files_sorted_listing() {
  local -n _fsl_out="$1" _fsl_errors="$5"
  local _fsl_dir="$4" _fsl_item _fsl_prev="" _fsl_n=0 LC_ALL=C
  local -A _fsl_count=()
  local -a _fsl_sorted=()
  _fsl_out=()
  while IFS= read -r -d '' _fsl_item; do
    _fsl_count["x$_fsl_item"]=$((${_fsl_count["x$_fsl_item"]:-0} + 1))
    _fsl_n=$((_fsl_n + 1))
  done <"$2"
  while IFS= read -r -d '' _fsl_item; do
    _fsl_sorted+=("$_fsl_item")
  done <"$3"
  if ((${#_fsl_sorted[@]} != _fsl_n)); then
    _fsl_errors+=("sort printed ${#_fsl_sorted[@]} of the $_fsl_n entries find listed under $_fsl_dir")
    return 1
  fi
  for _fsl_item in "${_fsl_sorted[@]+"${_fsl_sorted[@]}"}"; do
    if ((${_fsl_count["x$_fsl_item"]:-0} == 0)); then
      _fsl_errors+=("sort printed an entry find did not list under $_fsl_dir")
      return 1
    fi
    _fsl_count["x$_fsl_item"]=$((${_fsl_count["x$_fsl_item"]} - 1))
    # [[ < ]] compares in the current locale's order, the C locale's byte order here.
    if [[ $_fsl_item < $_fsl_prev ]]; then
      _fsl_errors+=("sort did not put the listing of $_fsl_dir in byte order")
      return 1
    fi
    _fsl_prev="$_fsl_item"
  done
  _fsl_out=("${_fsl_sorted[@]+"${_fsl_sorted[@]}"}")
}

# _files_refused DEST: print why DEST may not be written, or nothing when it may. A symbolic
# link is refused whatever it points to: tools disagree on it (`cp` writes through a link,
# `sed -i` and rsync replace the link itself), and an output that may hold a secret must not
# land wherever a link someone else placed points. Any other file that is not a regular one is
# refused as well: renaming over a FIFO or a device node replaces the node, and writing into
# one is not writing a file; install(1) and sed -i likewise work only on regular files.
_files_refused() {
  local dir="."
  [[ $1 != */* ]] || dir="${1%/*}/"
  if [[ -L $1 ]]; then
    printf 'refusing to write %s: it is a symbolic link' "$1"
  elif [[ -d $1 ]]; then
    printf 'refusing to write %s: it is a directory' "$1"
  elif [[ -e $1 && ! -f $1 ]]; then
    printf 'refusing to write %s: it is not a regular file' "$1"
  elif [[ ! -d $dir ]]; then
    printf 'refusing to write %s: its directory %s does not exist' "$1" "${dir%/}"
  elif [[ ! -w $dir ]]; then
    printf 'refusing to write %s: its directory %s cannot be written' "$1" "${dir%/}"
  fi
}

output_check() {
  local refused
  refused="$(_files_refused "$1")"
  [[ -n $refused ]] || return 0
  _files_error "$refused"
  return 1
}

output_begin() {
  local -n _ob_var="$1"
  local _ob_dest="$2" _ob_tmp _ob_mask _ob_mode _ob_refused
  _ob_refused="$(_files_refused "$_ob_dest")"
  if [[ -n $_ob_refused ]]; then
    _files_error "$_ob_refused"
    return 1
  fi
  if [[ -f $_ob_dest ]]; then
    # A replaced file keeps its mode, as an editor that saves by renaming a new file over the
    # old one does.
    if ! _ob_mode="$(file_mode "$_ob_dest")"; then
      _files_error "could not read the mode of $_ob_dest, which this would replace"
      return 1
    fi
  else
    _ob_mask="$(umask)"
    _ob_mode="$(printf '%o' "$((0666 & ~8#$_ob_mask))")"
  fi
  _ob_tmp="$(mktemp -- "$_ob_dest.XXXXXX")" || return 1
  # mktemp's exit status alone is not the result: the name it printed must be a new regular
  # file beside DEST, or the output would be written somewhere else.
  if [[ $_ob_tmp != "$_ob_dest".?????? || ! -f $_ob_tmp || -L $_ob_tmp ]]; then
    _files_error "mktemp gave no temporary file beside $_ob_dest"
    return 1
  fi
  _files_cleanup rm -f -- "$_ob_tmp"
  if ! chmod -- "$_ob_mode" "$_ob_tmp"; then
    rm -f -- "$_ob_tmp"
    return 1
  fi
  _ob_var="$_ob_tmp"
}

output_begin_partial() {
  local -n _obp_var="$1"
  local _obp_tmp
  output_begin _obp_tmp "$2" || return 1
  _files_cleanup output_commit_partial "$_obp_tmp" "$2"
  _obp_var="$_obp_tmp"
}

# A series with no sample is no partial series: an empty TMP is left for the cleanup stack to
# remove, and DEST keeps what it held. Nothing to do once TMP has been moved.
output_commit_partial() {
  [[ -s $1 ]] || return 0
  output_commit "$1" "$2"
}

# GNU mv -T treats DEST as a file even when a directory appears there after the check below;
# BSD mv has no -T, and the check is all that keeps it from moving TMP into a directory.
output_commit() {
  local refused
  refused="$(_files_refused "$2")"
  if [[ -n $refused ]]; then
    _files_error "$refused"
    return 1
  fi
  case "$(os_kind)" in
    linux) mv -f -T -- "$1" "$2" ;;
    *) mv -f -- "$1" "$2" ;;
  esac
}
