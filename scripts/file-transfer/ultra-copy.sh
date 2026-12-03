#!/usr/bin/env bash
#
# Purpose: copy a tree with many small files: tar the small ones in chunks, then rclone copy
# Tags: rclone, tar, ninja, parallel, file-transfer, performance
# Deps-Required: rclone tar python3
# Deps-Optional: ninja parallel pv
# OS: both
# Status: released
#
# Description:
#   Copies SRC to DST with `rclone copy`, which compares every file by size and modification time
#   (or by hash with --checksum) and copies the ones that differ, so a re-run carries on where an
#   interrupted one stopped. A destination file that differs is replaced; nothing at DST is ever
#   deleted, so an empty source copies nothing and removes nothing.
#
#   Before that, when SRC and DST are both local, the files smaller than --small-thresh are
#   packed into tar streams of --chunk-files names each and unpacked at DST: one tar stream per
#   thousands of files is much faster than one rclone transfer per file. The file list comes
#   from `rclone lsjson` with the same exclude file and --min-size, so the tar phase copies
#   exactly the files rclone would. The chunks run under ninja, GNU parallel or one after another
#   (--orchestrator; auto picks the first installed). With ninja, the chunk lists live in a cache
#   under ${XDG_CACHE_HOME:-$HOME/.cache}/utilifex/ultra-copy/<hash>/, keyed by source and
#   destination (an installed copy cannot write beside itself); a list is
#   rewritten only when its names change, so a re-run skips the chunks already unpacked.
#   rclone then copies everything else and anything the tar phase did not finish.
#
#   --min-size SIZE skips a file smaller than SIZE and copies one of exactly SIZE, as rsync and
#   rclone define it; there is no minimum by default. SIZE is a whole number of bytes, or of
#   K, M, G or T (1024-based), for example 512, 4k, 10M.
#
#   --verify runs `rclone check --one-way` with the same excludes and --min-size, and reads its
#   --combined report: a file missing at DST or differing is a finding (exit 1), named in the
#   output; a file it could not read, or a check that fails without naming a file, is exit 2.
#   --verify-report PATH keeps that report at PATH; without it the report is temporary.
#
#   Refused before anything is copied (exit 2), for local paths compared after every symbolic
#   link is resolved: a DST that is SRC or lies inside it (each run would copy the last copy one
#   level deeper), and a SRC inside DST. A local DST that holds a symbolic link anywhere is
#   refused as well: rclone (without --links or --copy-links, measured with rclone 1.60.1)
#   writes into the directory a link points to and through a link to a file, and tar extracts
#   into a linked directory, so the copy would land outside DST. rsync replaces such a link
#   instead (without --keep-dirlinks); this script does not choose for you: remove or replace
#   the link. A remote SRC or DST is not checked for either. A path is remote as rclone reads it:
#   a colon with no "/" before it (remote:path); "./a:b" and "/abs/a:b" are local and checked.
#   A remote whose name begins with "-" or holds a character other than letters, digits, ".",
#   "-" and "_" is refused (exit 2).
#
#   Nothing the copy needs is kept in the log directory: a log that cannot be written leaves the
#   run logging to the console only.
#
#   Exit status: 0 copied (and verified); 1 --verify found a difference; 2 the copy could not be
#   done in full (an rclone or tar failure, an unreadable source, a bad argument); 130
#   interrupted.
#
# Examples:
#   ultra-copy.sh -s /src/ -d /dst/ -e exclude.txt
#   ultra-copy.sh -s /src/ -d remote:backup/dst -e exclude.txt --verify --json-report=/tmp/copy.json
#   ultra-copy.sh -s /src/ -d /dst/ -e exclude.txt --verify --verify-report /tmp/check.txt
#   ultra-copy.sh -s /src -d /dst -e exclude.txt --min-size 4k --orchestrator sequential -n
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

# Locate lib/bash/ relative to this script's directory.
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
. "$LIB_BASH/files.sh"
# shellcheck source=/dev/null
. "$LIB_BASH/targets.sh"

MIN_SIZE="0"
SMALL_THRESH="64k"
CHUNK_FILES=8000
PAR_TAR=2
TRANSFERS=8
CHECKERS=16
BW_LIMIT="0"
ORCHESTRATOR="auto"
USE_CHECKSUM=0
FAST_PATH=1
VERIFY=0
VERIFY_DOWNLOAD=0
CLEAN_CACHE=0

SRC=""
DST=""
EX_FILE=""
CACHE_DIR=""
WORK=""
VERIFY_REPORT=""
# --verify-report: where the user asked for the combined report, and its temporary beside it.
VERIFY_REPORT_DEST=""
VERIFY_REPORT_TMP=""
SMALL_COUNT=0
LARGE_COUNT=0
CHUNK_COUNT=0
ERROR_COUNT=0
PLANNED=0
TAR_FAILED=0
FILTERS=()
VERIFY_DIFFERENCES=0

# shellcheck disable=SC2317 # called by args_parse_common for -h and --help
# shellcheck disable=SC2329 # args_parse_common calls usage for -h and --help
usage() {
  cat <<USAGE
$SCRIPT_NAME: copy a tree with many small files (tar chunks, then rclone copy).

Usage:
  $SCRIPT_NAME -s SRC -d DST -e EXCLUDE [OPTIONS]

Required:
  -s SRC                    Source: a local directory or an rclone remote:path
  -d DST                    Destination: a local directory or an rclone remote:path
  -e EXCLUDE                rclone exclude file (rclone --exclude-from syntax)

Options:
  --min-size SIZE           Skip files smaller than SIZE (default: none). SIZE: bytes, or
                            K/M/G/T (1024-based), e.g. 512, 4k, 10M
  --small-thresh SIZE       Files smaller than this go through tar chunks (default 64k)
  --chunk-files N           Names per tar chunk (default 8000)
  --par-tar N               Chunks unpacked at once with ninja or GNU parallel (default 2)
  --orchestrator NAME       auto (default) | ninja | parallel | sequential
  --no-fast-path            No tar phase; rclone copies everything
  --transfers N             rclone --transfers (default 8)
  --checkers N              rclone --checkers (default 16)
  --bw RATE                 rclone --bwlimit, e.g. 10M (default 0, no limit)
  --checksum                Compare by hash, not size and modification time
  --verify                  Run rclone check --one-way afterwards (sizes; hashes with --checksum)
  --verify-download         As --verify, comparing the downloaded contents
  --verify-report PATH      Keep rclone check's --combined report at PATH (needs --verify);
                            without it the report is temporary and each difference is named
                            in the output
  --clean-cache             Delete this source and destination's chunk cache first

Universal options:
  -h, --help                Show this help and exit
      --version             Print version and exit
  -n, --dry-run             List and plan; copy nothing (rclone --dry-run)
      --json-report=PATH    Emit a schema-v1 JSON report to PATH
      --log-level=LEVEL     DEBUG | INFO (default) | WARN | ERROR

Refused (exit 2), for local paths after resolving symbolic links: a DST that is SRC or
inside it, a SRC inside DST, and a local DST holding any symbolic link (rclone and tar would
write through it, outside DST; remove or replace the link first). Remote paths are not checked.
A path is remote when a colon has no "/" before it (remote:path); write a local name with a
colon as ./a:b or /abs/a:b. A remote name beginning with "-" is refused.
The link check runs again just before the tar phase and before rclone copy; a link planted
in DST while a phase is copying is not caught, since neither tool offers a guard for it.

The chunk cache is kept under \${XDG_CACHE_HOME:-\$HOME/.cache}/utilifex/ultra-copy/, one
directory per source and destination. --dry-run creates and removes nothing there.

Exit status: 0 done; 1 --verify found a difference; 2 not done in full; 130 interrupted.

Examples:
  $SCRIPT_NAME -s /src/ -d /dst/ -e exclude.txt
  $SCRIPT_NAME -s /src/ -d remote:backup/dst -e exclude.txt --verify --json-report=/tmp/copy.json
  $SCRIPT_NAME -s /src -d /dst -e exclude.txt --min-size 4k --orchestrator sequential -n
USAGE
}

# require_size NAME VALUE: VALUE must be a size parse_size (portable.sh) reads.
require_size() {
  parse_size "$2" >/dev/null || die "option $1: expected a size such as 512, 4k or 10M, got \"$2\""
}

# The options that take their value as the next word: args_parse_common never reads that
# value as a universal flag.
args_value_options --bw --checkers --chunk-files --min-size --orchestrator --par-tar \
  --small-thresh --transfers --verify-report -d -e -s

# parse_args ARGS...: the options left after args_parse_common.
parse_args() {
  while [[ $# -gt 0 ]]; do
    # --name=value is the same as --name value.
    if [[ $1 == --*=* ]]; then set -- "${1%%=*}" "${1#*=}" "${@:2}"; fi
    case "$1" in
      -s | -d | -e | --min-size | --small-thresh | --chunk-files | --par-tar | --transfers | \
        --checkers | --bw | --orchestrator | --verify-report)
        require_value "$@"
        set_value "$1" "$2"
        shift 2
        ;;
      --checksum)
        USE_CHECKSUM=1
        shift
        ;;
      --no-fast-path)
        FAST_PATH=0
        shift
        ;;
      --verify)
        VERIFY=1
        shift
        ;;
      --verify-download)
        VERIFY=1
        VERIFY_DOWNLOAD=1
        shift
        ;;
      --clean-cache)
        CLEAN_CACHE=1
        shift
        ;;
      *) die "unknown argument: $1 (see --help)" ;;
    esac
  done
  [[ -n $SRC && -n $DST && -n $EX_FILE ]] || die "-s SRC, -d DST and -e EXCLUDE are required"
  [[ -z $VERIFY_REPORT_DEST ]] || ((VERIFY)) || die "--verify-report needs --verify"
  # A remote name rclone would be handed must not read as an option (targets.sh).
  require_remote -s "$SRC"
  require_remote -d "$DST"
}

# set_value OPTION VALUE: validate and store one value-taking option.
set_value() {
  case "$1" in
    -s) SRC="$2" ;;
    -d) DST="$2" ;;
    -e) EX_FILE="$2" ;;
    --min-size)
      require_size "$1" "$2"
      MIN_SIZE="$2"
      ;;
    --small-thresh)
      require_size "$1" "$2"
      SMALL_THRESH="$2"
      ;;
    --chunk-files)
      require_integer "$1" "$2" 1
      CHUNK_FILES="$2"
      ;;
    --par-tar)
      require_integer "$1" "$2" 1
      PAR_TAR="$2"
      ;;
    --transfers)
      require_integer "$1" "$2" 1
      TRANSFERS="$2"
      ;;
    --checkers)
      require_integer "$1" "$2" 1
      CHECKERS="$2"
      ;;
    --bw) BW_LIMIT="$2" ;;
    --verify-report) VERIFY_REPORT_DEST="$2" ;;
    --orchestrator)
      require_choice "$1" "$2" auto ninja parallel sequential
      ORCHESTRATOR="$2"
      ;;
  esac
}

# set_filters: FILTERS, the filter flags every rclone call shares. rclone reads a bare number
# as KiB ("Only transfer files bigger than this in KiB or suffix B|K|M|G|T|P", rclone help
# flags), so a bare byte count gets its B.
set_filters() {
  FILTERS=(--exclude-from "$EX_FILE")
  if [[ $MIN_SIZE =~ ^0+[bBkKmMgGtT]?$ ]]; then return 0; fi
  if is_integer "$MIN_SIZE"; then
    FILTERS+=(--min-size "${MIN_SIZE}B")
  else
    FILTERS+=(--min-size "$MIN_SIZE")
  fi
}

# carry_on MESSAGE: record a failure (record_error) and count it; the run exits 2 at the end.
carry_on() {
  record_error "$1"
  ERROR_COUNT=$((ERROR_COUNT + 1))
}

# check_paths: refuse a local DST that is SRC or inside it, and a SRC inside DST
# (overlap_refusal, portable.sh), and a local DST that holds a symbolic link, before anything is
# created or copied.
check_paths() {
  local refusal
  if is_local "$SRC" && is_local "$DST"; then
    # shellcheck disable=SC2310 # overlap_refusal's status is read: 1 is a refusal it printed
    refusal="$(overlap_refusal "$SRC" "$DST")" || fail "$refusal"
  fi
  check_dst_links
}

# check_dst_links: refuse a local DST that holds a symbolic link. rclone writes through a link
# already in the destination (rclone.org/local: only with --links, which would also copy the
# source's links as links, does it refuse to "write through such a link"; measured with rclone
# 1.60.1 in the tests), and tar extracts into the directory a link names. No option of either
# guards it, so this runs again immediately before each phase that writes: a link planted after
# the last check, while a phase runs, is not caught (said in --help).
check_dst_links() {
  local link dst
  is_local "$DST" && [[ -d $DST ]] || return 0
  path_operand dst "$DST"
  link="$(find -H "$dst" -type l -print -quit)" || fail "could not list the destination $DST"
  [[ -z $link ]] ||
    fail "the destination holds a symbolic link, $link: rclone and tar would write through it, outside $DST; remove or replace it first; nothing more was copied"
}

# cache_root: the base directory for caches, by the XDG Base Directory Specification:
# $XDG_CACHE_HOME when it is absolute ("If $XDG_CACHE_HOME is either not set or empty, a default
# equal to $HOME/.cache should be used"; a relative path "should be considered invalid and
# ignored"), else $HOME/.cache. Prints nothing when neither is absolute.
cache_root() {
  if [[ ${XDG_CACHE_HOME:-} == /* ]]; then
    printf '%s\n' "$XDG_CACHE_HOME"
  elif [[ ${HOME:-} == /* ]]; then
    printf '%s\n' "$HOME/.cache"
  fi
}

# prepare: check the inputs that need the report, make paths absolute, create the cache.
prepare() {
  [[ -f $EX_FILE ]] || fail "exclude file not found: $EX_FILE"
  # The tar phase changes directory, so relative local paths are made absolute.
  if is_local "$SRC"; then
    [[ -d $SRC ]] || fail "source is not a directory: $SRC"
    [[ $SRC == /* ]] || SRC="$PWD/$SRC"
  fi
  if is_local "$DST" && [[ $DST != /* ]]; then DST="$PWD/$DST"; fi
  [[ $EX_FILE == /* ]] || EX_FILE="$PWD/$EX_FILE"
  check_paths
  if [[ -n $VERIFY_REPORT_DEST ]] && ! would_run; then
    output_begin VERIFY_REPORT_TMP "$VERIFY_REPORT_DEST" ||
      fail "cannot write the --verify-report $VERIFY_REPORT_DEST"
  fi
  local root key
  root="$(cache_root)"
  [[ -n $root ]] || fail "neither XDG_CACHE_HOME nor HOME names an absolute directory for the cache"
  key="$(hash_key "$SRC" "$DST")" || fail "could not compute the cache key"
  CACHE_DIR="$root/utilifex/ultra-copy/$key"
  # A dry run changes nothing: it neither removes nor creates the cache.
  if ((CLEAN_CACHE)); then xrun rm -rf -- "$CACHE_DIR"; fi
  if ! would_run; then
    mkdir -p -- "$CACHE_DIR" || fail "cannot create the cache directory $CACHE_DIR"
  fi
  if is_local "$DST" && ! would_run; then
    mkdir -p -- "$DST" || fail "cannot create the destination $DST"
  fi
  WORK="$(mktemp -d)" || fail "cannot create a temporary directory"
  cleanup_push rm -rf -- "$WORK"
  VERIFY_REPORT="$WORK/verify-combined.txt"
}

# log_output: copy standard input to standard output and, when there is a log file, to it. The
# log is not needed by the copy: tee failing to write it is not the copy's failure.
log_output() {
  if [[ -n ${LOG_FILE:-} ]]; then
    tee -a -- "$LOG_FILE" || true # a log that cannot be written leaves the console output whole
  else
    cat
  fi
}

# rclone_log_opts: rclone's --log-file, when there is a log file; else rclone logs to stderr.
rclone_log_opts() {
  RCLONE_LOG_OPTS=(--log-level INFO)
  if [[ -n ${LOG_FILE:-} ]]; then RCLONE_LOG_OPTS+=(--log-file "$LOG_FILE"); fi
}

# plan_chunks: list the source with rclone's filters, count small and large files and, unless
# this is a dry run, write the small files' names into chunk lists under the cache. Sets
# PLANNED=1 when it could.
plan_chunks() {
  if ! rclone lsjson -R --files-only --no-mimetype --no-modtime "${FILTERS[@]}" \
    -- "$SRC" >"$WORK/list.json"; then
    carry_on "rclone lsjson could not list $SRC; the tar phase was skipped"
    return 0
  fi
  local out_dir="$CACHE_DIR"
  if would_run; then out_dir=""; fi
  local counts
  if ! counts="$(
    python3 -I - "$WORK/list.json" "$SRC" "$MIN_SIZE" "$SMALL_THRESH" \
      "$CHUNK_FILES" "$out_dir" <<'PY'
import json
import os
import sys

listing, src, min_spec, small_spec, per_chunk, out_dir = sys.argv[1:7]
UNITS = {"": 1, "b": 1, "k": 1 << 10, "m": 1 << 20, "g": 1 << 30, "t": 1 << 40}


def size(spec):
    digits = spec.rstrip("bBkKmMgGtT")
    return int(digits) * UNITS[spec[len(digits):].lower()]


low, high, n = size(min_spec), size(small_spec), int(per_chunk)
with open(listing, encoding="utf-8") as f:
    entries = json.load(f)
small, large = [], 0
for entry in entries:
    path, length = entry["Path"], entry["Size"]
    if length < low:
        continue
    full = os.path.join(src, path)
    # A name rclone encoded (invalid UTF-8) or a link is left to rclone copy.
    if os.path.islink(full) or not os.path.isfile(full):
        continue
    if length < high:
        small.append(os.fsencode("./" + path))
    else:
        large += 1
small.sort()
chunks = [small[i : i + n] for i in range(0, len(small), n)]
if out_dir:
    wanted = set()
    for i, chunk in enumerate(chunks):
        name = f"ch_{i:06d}.lst"
        wanted.add(name)
        data = b"\0".join(chunk) + b"\0"
        path = os.path.join(out_dir, name)
        try:
            with open(path, "rb") as f:
                same = f.read() == data
        except FileNotFoundError:
            same = False
        if not same:
            with open(path, "wb") as f:
                f.write(data)
    for name in os.listdir(out_dir):
        if name.startswith("ch_") and name.split(".")[0] + ".lst" not in wanted:
            os.remove(os.path.join(out_dir, name))
print(len(small), large, len(chunks))
PY
  )"; then
    carry_on "could not read rclone's listing of $SRC; the tar phase was skipped"
    return 0
  fi
  read -r SMALL_COUNT LARGE_COUNT CHUNK_COUNT <<<"$counts"
  PLANNED=1
  note "files: $SMALL_COUNT small (in $CHUNK_COUNT chunks), $LARGE_COUNT large"
}

# write_chunk_runner: the command that unpacks one chunk list at DST, shared by every orchestrator.
write_chunk_runner() {
  local pv="cat" runner
  if have pv; then pv="pv"; fi
  {
    printf '#!/usr/bin/env bash\n'
    printf '# Written by ultra-copy.sh: copy the files one chunk list names, then touch STAMP.\n'
    printf 'set -euo pipefail\n'
    # shellcheck disable=SC2016 # the runner's own variables, expanded when it runs
    printf '%s\n' 'list=$1 stamp=${2:-}' '[[ $list == /* ]] || list=$PWD/$list' \
      '[[ -z $stamp || $stamp == /* ]] || stamp=$PWD/$stamp'
    printf 'cd -- %q\n' "$SRC"
    # shellcheck disable=SC2016 # $list is the runner's own variable
    printf 'tar -c -f - --null --no-recursion -T "$list" | %s | (cd -- %q && tar -x -p -f -)\n' \
      "$pv" "$DST"
    # shellcheck disable=SC2016 # $stamp is the runner's own variable
    printf '%s\n' 'if [[ -n $stamp ]]; then touch -- "$stamp"; fi'
  } >"$CACHE_DIR/run-chunk"
  # BSD chmod reads no option after the mode, so `--` there is a file: path_operand guards it.
  path_operand runner "$CACHE_DIR/run-chunk"
  chmod +x "$runner"
}

# write_ninja_file: one edge per chunk list. Every name in it is a fixed ch_NNNNNN form relative
# to the cache directory, which ninja runs in (-C), so nothing in it needs ninja's escaping.
write_ninja_file() {
  local list
  {
    printf '# Written by ultra-copy.sh.\nrule tarchunk\n'
    # shellcheck disable=SC2016 # ninja's own $in and $out
    printf '%s\n' '  command = ./run-chunk $in $out' '  description = TAR $in'
    for list in "$CACHE_DIR"/ch_*.lst; do
      list="${list##*/}"
      printf 'build %s.stamp: tarchunk %s\n' "$list" "$list"
    done
  } >"$CACHE_DIR/build.ninja"
}

# pick_orchestrator: resolve auto to the first installed one; a named one must be installed.
pick_orchestrator() {
  if [[ $ORCHESTRATOR == auto ]]; then
    ORCHESTRATOR="sequential"
    if have parallel; then ORCHESTRATOR="parallel"; fi
    if have ninja; then ORCHESTRATOR="ninja"; fi
  elif [[ $ORCHESTRATOR != sequential ]] && ! have "$ORCHESTRATOR"; then
    fail "--orchestrator $ORCHESTRATOR: $ORCHESTRATOR is not installed"
  fi
}

# run_chunks: unpack every chunk list with the chosen orchestrator, logging its output. Any
# non-zero status (ninja: a failed edge; GNU parallel: the number of failed jobs; the runner:
# tar's) sets TAR_FAILED=1; the sequential loop still runs the remaining chunks.
run_chunks() {
  local list
  case "$ORCHESTRATOR" in
    ninja)
      write_ninja_file
      # shellcheck disable=SC2310 # log_output cannot fail: the status is the tool's
      if ! ninja -C "$CACHE_DIR" -f build.ninja -j "$PAR_TAR" 2>&1 | log_output; then
        TAR_FAILED=1
      fi
      ;;
    parallel)
      (cd -- "$CACHE_DIR" && printf '%s\0' ch_*.lst) >"$WORK/chunks.lst"
      # shellcheck disable=SC2310 # log_output cannot fail: the status is the tool's
      if ! (cd -- "$CACHE_DIR" && parallel -0 -j "$PAR_TAR" --will-cite ./run-chunk \
        :::: "$WORK/chunks.lst") 2>&1 | log_output; then
        TAR_FAILED=1
      fi
      ;;
    sequential)
      for list in "$CACHE_DIR"/ch_*.lst; do
        # shellcheck disable=SC2310 # log_output cannot fail: the status is the tool's
        if ! (cd -- "$CACHE_DIR" && ./run-chunk "${list##*/}") 2>&1 | log_output; then
          TAR_FAILED=1
        fi
      done
      ;;
  esac
}

# tar_phase: the fast path, local to local only.
tar_phase() {
  if ((FAST_PATH == 0)) || ! is_local "$SRC" || ! is_local "$DST"; then
    note "tar phase skipped (--no-fast-path, or a remote source or destination)"
    return 0
  fi
  plan_chunks
  ((PLANNED)) || return 0
  report_set_count small_files "$SMALL_COUNT"
  report_set_count large_files "$LARGE_COUNT"
  report_set_count chunks "$CHUNK_COUNT"
  ((CHUNK_COUNT > 0)) || return 0
  pick_orchestrator
  report_set_param orchestrator "$ORCHESTRATOR"
  if would_run; then
    note "DRY-RUN: would unpack $CHUNK_COUNT chunks with $ORCHESTRATOR"
    return 0
  fi
  write_chunk_runner
  check_dst_links
  note "unpacking $CHUNK_COUNT chunks with $ORCHESTRATOR (at most $PAR_TAR at once)"
  run_chunks
  if ((TAR_FAILED)); then
    carry_on "the tar phase ($ORCHESTRATOR) failed; rclone copy still ran on every file"
  fi
}

# rclone_status_name STATUS: rclone's documented meaning of an exit status (rclone.org/docs).
rclone_status_name() {
  case "$1" in
    1) printf 'error not otherwise categorised' ;;
    2) printf 'syntax or usage error' ;;
    3) printf 'directory not found' ;;
    4) printf 'file not found' ;;
    5) printf 'temporary error' ;;
    6) printf 'less serious errors' ;;
    7) printf 'fatal error' ;;
    8) printf 'transfer limit reached' ;;
    9) printf 'no files transferred' ;;
    10) printf 'duration limit reached' ;;
    *) printf 'unknown status' ;;
  esac
}

# rclone_copy: the delta copy of everything.
rclone_copy() {
  local -a RCLONE_LOG_OPTS
  rclone_log_opts
  local -a opts=(copy "${FILTERS[@]}" --stats-one-line --stats 15s --transfers "$TRANSFERS"
    --checkers "$CHECKERS" "${RCLONE_LOG_OPTS[@]}" --retries 10
    --retries-sleep 10s --low-level-retries 20)
  if [[ $BW_LIMIT != 0 ]]; then opts+=(--bwlimit "$BW_LIMIT"); fi
  if ((USE_CHECKSUM)); then opts+=(--checksum); fi
  if would_run; then opts+=(--dry-run); fi
  if either_is_remote "$SRC" "$DST"; then opts+=(--fast-list); fi
  would_run || check_dst_links
  note "rclone copy started"
  local rc=0
  rclone "${opts[@]}" -- "$SRC" "$DST" || rc=$? # mapped by name below
  report_set_count rclone_exit "$rc"
  if ((rc != 0)); then
    local name
    name="$(rclone_status_name "$rc")"
    carry_on "rclone copy failed: $name (exit $rc)${LOG_FILE:+; see $LOG_FILE}"
  else
    note "rclone copy finished"
  fi
}

# rclone_verify: rclone check, read through its --combined report.
rclone_verify() {
  ((VERIFY)) || return 0
  if would_run; then
    note "DRY-RUN: --verify skipped"
    return 0
  fi
  local -a RCLONE_LOG_OPTS
  rclone_log_opts
  local -a opts=(check "${FILTERS[@]}" --one-way --combined "$VERIFY_REPORT" "${RCLONE_LOG_OPTS[@]}")
  if ((USE_CHECKSUM == 0)); then opts+=(--size-only); fi
  if ((VERIFY_DOWNLOAD)); then opts+=(--download); fi
  note "rclone check started"
  local rc=0 name counts differences unreadable
  rm -f -- "$VERIFY_REPORT"
  rclone "${opts[@]}" -- "$SRC" "$DST" || rc=$? # read through the --combined report below
  name="$(rclone_status_name "$rc")"
  if [[ ! -f $VERIFY_REPORT ]]; then
    carry_on "rclone check: $name (exit $rc), and it wrote no report"
    return 0
  fi
  keep_verify_report
  # "+ path": missing at DST; "* path": differs; "! path": could not be read (rclone check --help).
  counts="$(awk '/^[+*] /{d++} /^! /{e++} END{print d+0, e+0}' "$VERIFY_REPORT")"
  read -r differences unreadable <<<"$counts"
  name_differences
  VERIFY_DIFFERENCES="$differences"
  report_set_count verify_differences "$differences"
  report_set_count verify_unreadable "$unreadable"
  if ((unreadable > 0)); then
    carry_on "rclone check could not read $unreadable files"
  elif ((rc != 0 && differences == 0)); then
    carry_on "rclone check failed: $name (exit $rc), naming no file"
  elif ((differences > 0)); then
    report_add_warning "rclone check: $differences files missing or different at $DST"
    warn "VERIFY: $differences files missing or different"
  else
    note "VERIFY: no differences"
  fi
}

# keep_verify_report: with --verify-report, the combined report, written whole or not at all.
keep_verify_report() {
  [[ -n $VERIFY_REPORT_TMP ]] || return 0
  if cat -- "$VERIFY_REPORT" >"$VERIFY_REPORT_TMP" &&
    output_commit "$VERIFY_REPORT_TMP" "$VERIFY_REPORT_DEST"; then
    note "rclone check's report: $VERIFY_REPORT_DEST"
  else
    carry_on "could not write the --verify-report $VERIFY_REPORT_DEST"
  fi
}

# name_differences: each file rclone check found missing, differing or unreadable, by name.
name_differences() {
  local line
  while IFS= read -r line || [[ -n $line ]]; do
    case "$line" in
      "+ "*) warn "VERIFY: missing at the destination: ${line#+ }" ;;
      "* "*) warn "VERIFY: differs: ${line#\* }" ;;
      "! "*) warn "VERIFY: could not be read: ${line#! }" ;;
    esac
  done <"$VERIFY_REPORT"
}

# finish: the report and the exit status.
finish() {
  local status=success rc=0
  if ((ERROR_COUNT > 0)); then
    status=failure rc=2
  elif ((VERIFY_DIFFERENCES > 0)); then
    status=failure rc=1
  elif would_run; then
    status=dry-run
  fi
  report_finalize "$status" "$rc"
  if [[ -n $JSON_REPORT_PATH ]]; then
    report_emit "$JSON_REPORT_PATH"
    note "wrote report to $JSON_REPORT_PATH"
  fi
  exit "$rc"
}

main() {
  args_parse_common "$@"
  parse_args "${ARGS_REMAINING[@]+"${ARGS_REMAINING[@]}"}"
  require rclone
  require tar
  require python3
  trap_init
  log_init "ultra_copy"
  report_init "$SCRIPT_NAME" "file-transfer"
  report_set_param min_size "$MIN_SIZE"
  report_set_param small_thresh "$SMALL_THRESH"
  report_set_param chunk_files "$CHUNK_FILES"
  report_set_param par_tar "$PAR_TAR"
  report_set_param orchestrator "$ORCHESTRATOR"
  prepare
  report_set_param src "$SRC"
  report_set_param dst "$DST"
  report_set_param exclude_file "$EX_FILE"
  report_set_param verify "$VERIFY"
  report_set_param cache_dir "$CACHE_DIR"
  set_filters
  dry_run_banner
  note "copying $SRC to $DST (exclude file $EX_FILE)"
  tar_phase
  rclone_copy
  rclone_verify
  finish
}

main "$@"
