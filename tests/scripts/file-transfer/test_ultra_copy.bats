#!/usr/bin/env bats
# shellcheck disable=SC2034
# (variables read by sourced helpers; shellcheck cannot trace.)
# Tests for scripts/file-transfer/ultra-copy.sh.
#
# They copy real files between temporary directories with the real rclone and tar (the CI
# runners install rclone) and assert on what arrived. ninja and GNU parallel are not on the CI
# runners, so those orchestrators are driven through stand-ins that do what the tools'
# documentation says: ninja runs each `build OUT: RULE IN` edge whose output is missing or older
# than its input, with `$in` and `$out` substituted shell-quoted ("in: the space-separated list
# of files provided as inputs ... shell quoted if it appears in commands", ninja manual, "Rule
# variables"); `parallel -0 CMD :::: FILE` runs CMD once per NUL-ended name in FILE with the name
# appended, quoted for the shell (GNU parallel manual, "::::" and "-0").
#
# The script is copied into a directory whose name has a space, and run from there with
# UTILIFEX_LIB_BASH pointing at the library, as an installed copy runs: its cache, ninja file and
# chunk lists then live under the test's temporary directory.

load '../../_helpers.bash'

setup() {
  utilifex_test_setup
  TOOL_DIR="$TEST_TMPDIR/tool dir"
  mkdir -p "$TOOL_DIR"
  cp "$UTILIFEX_REPO_ROOT/scripts/file-transfer/ultra-copy.sh" "$TOOL_DIR/"
  SCRIPT="$TOOL_DIR/ultra-copy.sh"
  export UTILIFEX_LIB_BASH="$UTILIFEX_REPO_ROOT/lib/bash"
  export UTILIFEX_LOG_FILE="$TEST_TMPDIR/ultra.log"
  SRC="$TEST_TMPDIR/source dir"
  DST="$TEST_TMPDIR/dest dir"
  EX="$TEST_TMPDIR/exclude.txt"
  REPORT="$TEST_TMPDIR/r.json"
  mkdir -p "$SRC/sub dir"
  printf 'small\n' >"$SRC/small.txt"
  printf '%4096s' '' >"$SRC/sub dir/mid.bin"
  printf '%70000s' '' >"$SRC/large.bin"
  : >"$EX"
}

teardown() { utilifex_test_teardown; }

# A ninja stand-in: `-C DIR -f FILE -j N`; runs each out-of-date edge of the single rule.
stand_in_ninja() {
  stand_in ninja 'dir=. file=build.ninja
while (($#)); do
  case "$1" in -C) dir="$2"; shift ;; -f) file="$2"; shift ;; -j) shift ;; esac
  shift
done
cd "$dir" || exit 1
printf "%s\n" "$PWD" >>"$TEST_TMPDIR/ninja.calls"
command=$(sed -n "s/^  command = //p" "$file")
while read -r word out rule in; do
  [[ $word == build ]] || continue
  out=${out%:}
  [[ -e $out && ! $in -nt $out ]] && continue
  cmd=${command//\$in/$(printf %q "$in")}
  cmd=${cmd//\$out/$(printf %q "$out")}
  printf "ran %s\n" "$in" >>"$TEST_TMPDIR/ninja.calls"
  sh -c "$cmd" || exit 1
done <"$file"'
}

# A GNU parallel stand-in: `parallel -0 [-j N] [--will-cite] CMD :::: FILE`.
stand_in_parallel() {
  stand_in parallel 'cmd="" list=""
while (($#)); do
  case "$1" in
    -j) shift ;;
    ::::) list="$2"; shift ;;
    -*) ;;
    *) cmd="$1" ;;
  esac
  shift
done
mapfile -d "" -t names <"$list"
for n in "${names[@]}"; do bash -c "$cmd $(printf %q "$n")" || exit 1; done'
}

# An rclone that runs the real one, except for SUBCOMMAND, which runs BODY instead.
wrap_rclone() {
  local real
  real="$(command -v rclone)"
  stand_in rclone "if [[ \$1 == $1 ]]; then
  $2
fi
exec $(printf %q "$real") \"\$@\""
}

files_in() { (cd "$1" && find . -type f | LC_ALL=C sort); }

@test "ultra-copy: --help exits 0 and names the options" {
  run "$SCRIPT" --help
  [ "$status" -eq 0 ]
  [[ "$output" == *"-s SRC"* ]]
  [[ "$output" == *"--orchestrator"* ]]
  [[ "$output" != *"--rich-report"* ]]
}

@test "ultra-copy: --version prints name + version" {
  run "$SCRIPT" --version
  [ "$status" -eq 0 ]
  [[ "$output" == "ultra-copy "* ]]
}

@test "ultra-copy: missing required args exits 2" {
  run "$SCRIPT"
  [ "$status" -eq 2 ]
}

@test "ultra-copy: missing exclude file exits 2 with a report" {
  run "$SCRIPT" -s "$SRC" -d "$DST" -e "$TEST_TMPDIR/does-not-exist" --json-report="$REPORT"
  [ "$status" -eq 2 ]
  [ "$(jq -r .status "$REPORT")" = failure ]
}

@test "ultra-copy: a source that is not a directory exits 2 and copies nothing" {
  run "$SCRIPT" -s "$TEST_TMPDIR/nope" -d "$DST" -e "$EX" --json-report="$REPORT"
  [ "$status" -eq 2 ]
  [ ! -e "$DST" ]
  [[ "$(jq -r '.errors[0]' "$REPORT")" == *"nope"* ]]
}

@test "ultra-copy: a value-taking option given last exits 2 naming it" {
  run "$SCRIPT" -s "$SRC" -d "$DST" -e "$EX" --transfers
  [ "$status" -eq 2 ]
  [[ "$output" == *"--transfers requires a value"* ]]
}

@test "ultra-copy: an unparseable size or count exits 2" {
  run "$SCRIPT" -s "$SRC" -d "$DST" -e "$EX" --min-size 1x
  [ "$status" -eq 2 ]
  run "$SCRIPT" -s "$SRC" -d "$DST" -e "$EX" --chunk-files 0
  [ "$status" -eq 2 ]
  run "$SCRIPT" -s "$SRC" -d "$DST" -e "$EX" --orchestrator make
  [ "$status" -eq 2 ]
}

@test "ultra-copy: --rich-report is gone" {
  run "$SCRIPT" -s "$SRC" -d "$DST" -e "$EX" --rich-report
  [ "$status" -eq 2 ]
  [[ "$output" == *"--rich-report"* ]]
}

@test "ultra-copy: with no options every file arrives, a 6-byte one included" {
  run "$SCRIPT" -s "$SRC" -d "$DST" -e "$EX" --orchestrator sequential --json-report="$REPORT"
  [ "$status" -eq 0 ]
  [ "$(files_in "$DST")" = "$(files_in "$SRC")" ]
  cmp "$SRC/small.txt" "$DST/small.txt"
  cmp "$SRC/sub dir/mid.bin" "$DST/sub dir/mid.bin"
  [ "$(jq -r .status "$REPORT")" = success ]
  [ "$(jq -r .counts.small_files "$REPORT")" = 2 ]
  [ "$(jq -r .counts.large_files "$REPORT")" = 1 ]
}

# macOS CI: "chmod: --: No such file or directory" from `chmod +x -- FILE`, since BSD chmod
# reads no option after the mode (tests/_helpers.bash, stand_in_bsd_chmod).
@test "ultra-copy: the tar phase runs with a chmod that reads its arguments as macOS's does" {
  stand_in_bsd_chmod
  PATH="$TEST_TMPDIR/bin:$PATH" run "$SCRIPT" -s "$SRC" -d "$DST" -e "$EX" \
    --orchestrator sequential
  [ "$status" -eq 0 ]
  [ "$(files_in "$DST")" = "$(files_in "$SRC")" ]
}

# --min-size SIZE skips a file smaller than SIZE and copies one of exactly SIZE, in the tar
# phase and in the rclone phase alike: rsync's and rclone's own meaning ("--min-size=SIZE ...
# avoid transferring any file that is smaller than the specified SIZE", man rsync).
@test "ultra-copy: --min-size 1k copies 1024 bytes and skips 1023, with the fast path" {
  printf '%1024s' '' >"$SRC/exact"
  printf '%1023s' '' >"$SRC/under"
  run "$SCRIPT" -s "$SRC" -d "$DST" -e "$EX" --min-size 1k --orchestrator sequential
  [ "$status" -eq 0 ]
  [ -f "$DST/exact" ]
  [ ! -e "$DST/under" ]
  [ ! -e "$DST/small.txt" ]
}

@test "ultra-copy: --min-size 1k copies 1024 bytes and skips 1023, without the fast path" {
  printf '%1024s' '' >"$SRC/exact"
  printf '%1023s' '' >"$SRC/under"
  run "$SCRIPT" -s "$SRC" -d "$DST" -e "$EX" --min-size 1k --no-fast-path
  [ "$status" -eq 0 ]
  [ -f "$DST/exact" ]
  [ ! -e "$DST/under" ]
}

@test "ultra-copy: the tar phase honours rclone's own exclude syntax" {
  # `{a,b}.txt` is an rclone brace pattern; find -path has no braces.
  printf 'a\n' >"$SRC/a.txt"
  printf 'b\n' >"$SRC/sub dir/b.txt"
  printf '{a,b}.txt\n' >"$EX"
  # rclone copy is replaced by a no-op, so whatever arrived came from the tar phase.
  wrap_rclone copy 'exit 0'
  PATH="$TEST_TMPDIR/bin:$PATH" run "$SCRIPT" -s "$SRC" -d "$DST" -e "$EX" --orchestrator sequential
  [ "$status" -eq 0 ]
  [ -f "$DST/small.txt" ]
  [ ! -e "$DST/a.txt" ]
  [ ! -e "$DST/sub dir/b.txt" ]
}

@test "ultra-copy: names with a leading dash, a backslash or a space cross the tar phase" {
  printf 'd\n' >"$SRC/-dash"
  printf 'b\n' >"$SRC/back\\slash"
  printf 's\n' >"$SRC/sub dir/a space"
  wrap_rclone copy 'exit 0'
  PATH="$TEST_TMPDIR/bin:$PATH" run "$SCRIPT" -s "$SRC" -d "$DST" -e "$EX" --orchestrator sequential
  [ "$status" -eq 0 ]
  cmp "$SRC/-dash" "$DST/-dash"
  cmp "$SRC/back\\slash" "$DST/back\\slash"
  cmp "$SRC/sub dir/a space" "$DST/sub dir/a space"
}

# rclone lists a control character in a name in its encoded form ("new\u240aline" for a newline,
# rclone's local backend encoding); the tar phase leaves such a name to rclone copy.
@test "ultra-copy: a name with a newline is left to rclone, which copies it" {
  printf 'n\n' >"$SRC/new"$'\n'"line"
  run "$SCRIPT" -s "$SRC" -d "$DST" -e "$EX" --orchestrator sequential --json-report="$REPORT"
  [ "$status" -eq 0 ]
  cmp "$SRC/new"$'\n'"line" "$DST/new"$'\n'"line"
  [ "$(jq -r .counts.small_files "$REPORT")" = 2 ]
}

@test "ultra-copy: the ninja orchestrator copies the small files and skips finished chunks" {
  stand_in_ninja
  wrap_rclone copy 'exit 0'
  PATH="$TEST_TMPDIR/bin:$PATH" run "$SCRIPT" -s "$SRC" -d "$DST" -e "$EX" --orchestrator ninja
  [ "$status" -eq 0 ]
  cmp "$SRC/small.txt" "$DST/small.txt"
  cmp "$SRC/sub dir/mid.bin" "$DST/sub dir/mid.bin"
  [ "$(grep -c '^ran ' "$TEST_TMPDIR/ninja.calls")" -eq 1 ]
  # Unchanged source: the chunk list is not rewritten, so its stamp is current.
  PATH="$TEST_TMPDIR/bin:$PATH" run "$SCRIPT" -s "$SRC" -d "$DST" -e "$EX" --orchestrator ninja
  [ "$status" -eq 0 ]
  [ "$(grep -c '^ran ' "$TEST_TMPDIR/ninja.calls")" -eq 1 ]
}

@test "ultra-copy: a new small file rewrites its chunk list, so ninja packs it again" {
  stand_in_ninja
  wrap_rclone copy 'exit 0'
  PATH="$TEST_TMPDIR/bin:$PATH" run "$SCRIPT" -s "$SRC" -d "$DST" -e "$EX" --orchestrator ninja
  [ "$status" -eq 0 ]
  printf 'later\n' >"$SRC/later.txt"
  PATH="$TEST_TMPDIR/bin:$PATH" run "$SCRIPT" -s "$SRC" -d "$DST" -e "$EX" --orchestrator ninja
  [ "$status" -eq 0 ]
  cmp "$SRC/later.txt" "$DST/later.txt"
}

@test "ultra-copy: the GNU parallel orchestrator copies the small files" {
  stand_in_parallel
  wrap_rclone copy 'exit 0'
  PATH="$TEST_TMPDIR/bin:$PATH" run "$SCRIPT" -s "$SRC" -d "$DST" -e "$EX" --orchestrator parallel \
    --chunk-files 1
  [ "$status" -eq 0 ]
  cmp "$SRC/small.txt" "$DST/small.txt"
  cmp "$SRC/sub dir/mid.bin" "$DST/sub dir/mid.bin"
}

@test "ultra-copy: a failing tar phase exits 2 even when rclone copies the rest" {
  stand_in tar 'exit 2'
  PATH="$TEST_TMPDIR/bin:$PATH" run "$SCRIPT" -s "$SRC" -d "$DST" -e "$EX" \
    --orchestrator sequential --json-report="$REPORT"
  [ "$status" -eq 2 ]
  [ -f "$DST/large.bin" ]
  [[ "$(jq -r '.errors | join(" ")' "$REPORT")" == *"tar"* ]]
}

@test "ultra-copy: a failing rclone copy exits 2 and names rclone's status" {
  wrap_rclone copy 'exit 7'
  PATH="$TEST_TMPDIR/bin:$PATH" run "$SCRIPT" -s "$SRC" -d "$DST" -e "$EX" --no-fast-path \
    --json-report="$REPORT"
  [ "$status" -eq 2 ]
  [ "$(jq -r .status "$REPORT")" = failure ]
  [[ "$(jq -r '.errors | join(" ")' "$REPORT")" == *"fatal error"* ]]
}

@test "ultra-copy: --dry-run copies nothing and reports dry-run" {
  run "$SCRIPT" -s "$SRC" -d "$DST" -e "$EX" --dry-run --orchestrator sequential \
    --json-report="$REPORT"
  [ "$status" -eq 0 ]
  [ ! -e "$DST" ]
  [ "$(jq -r .status "$REPORT")" = dry-run ]
}

@test "ultra-copy: --verify after a clean copy exits 0" {
  run "$SCRIPT" -s "$SRC" -d "$DST" -e "$EX" --verify --orchestrator sequential \
    --json-report="$REPORT"
  [ "$status" -eq 0 ]
  [ "$(jq -r .counts.verify_differences "$REPORT")" = 0 ]
}

@test "ultra-copy: --verify checks with the same excludes the copy used" {
  printf 'skip me\n' >"$SRC/skip.tmp"
  printf '*.tmp\n' >"$EX"
  run "$SCRIPT" -s "$SRC" -d "$DST" -e "$EX" --verify --orchestrator sequential \
    --json-report="$REPORT"
  [ "$status" -eq 0 ]
  [ ! -e "$DST/skip.tmp" ]
}

@test "ultra-copy: --verify that finds a difference exits 1" {
  # A check that reports one file differing, in rclone's --combined format ("* path").
  wrap_rclone check 'while (($#)); do [[ $1 == --combined ]] && printf "* small.txt\n" >"$2"; shift; done
  exit 1'
  PATH="$TEST_TMPDIR/bin:$PATH" run "$SCRIPT" -s "$SRC" -d "$DST" -e "$EX" --verify \
    --orchestrator sequential --json-report="$REPORT"
  [ "$status" -eq 1 ]
  [ "$(jq -r .status "$REPORT")" = failure ]
  [ "$(jq -r .counts.verify_differences "$REPORT")" = 1 ]
}

@test "ultra-copy: --verify that could not read a file exits 2" {
  wrap_rclone check 'while (($#)); do [[ $1 == --combined ]] && printf "! small.txt\n" >"$2"; shift; done
  exit 1'
  PATH="$TEST_TMPDIR/bin:$PATH" run "$SCRIPT" -s "$SRC" -d "$DST" -e "$EX" --verify \
    --orchestrator sequential
  [ "$status" -eq 2 ]
}

@test "ultra-copy: --verify that fails without a report exits 2" {
  wrap_rclone check 'exit 3'
  PATH="$TEST_TMPDIR/bin:$PATH" run "$SCRIPT" -s "$SRC" -d "$DST" -e "$EX" --verify \
    --orchestrator sequential
  [ "$status" -eq 2 ]
}

@test "ultra-copy: a remote destination creates no local directory" {
  wrap_rclone copy 'exit 0'
  PATH="$TEST_TMPDIR/bin:$PATH" run "$SCRIPT" -s "$SRC" -d "host:remote/dst" -e "$EX"
  [ "$status" -eq 0 ]
  [ ! -e "$TEST_TMPDIR/host:remote" ]
}

@test "ultra-copy: relative paths copy into the destination, not into the source" {
  cd "$TEST_TMPDIR"
  run "$SCRIPT" -s "source dir" -d "dest dir" -e exclude.txt --orchestrator sequential
  [ "$status" -eq 0 ]
  [ "$(files_in "$DST")" = "$(files_in "$SRC")" ]
  [ ! -e "$SRC/dest dir" ]
}

@test "ultra-copy: a destination inside the source is refused, by physical path, and nothing is copied" {
  # Copied into SRC/backup, the next run would copy SRC/backup into SRC/backup/backup, and so on.
  run "$SCRIPT" -s "$SRC" -d "$SRC/backup" -e "$EX" --orchestrator sequential \
    --json-report="$REPORT"
  [ "$status" -eq 2 ]
  [[ "$output" == *"inside"* ]]
  [ ! -e "$SRC/backup" ]
  [ "$(jq -r .status "$REPORT")" = failure ]
  # The same directory reached through a symbolic link, and relative to it.
  ln -s "$SRC" "$TEST_TMPDIR/alias"
  run "$SCRIPT" -s "$SRC" -d "$TEST_TMPDIR/alias/new/deeper" -e "$EX"
  [ "$status" -eq 2 ]
  [ ! -e "$SRC/new" ]
  cd "$SRC"
  run "$SCRIPT" -s . -d ./backup -e "$EX"
  [ "$status" -eq 2 ]
  [ ! -e "$SRC/backup" ]
}

@test "ultra-copy: the source as its own destination, and a source inside the destination, are refused" {
  run "$SCRIPT" -s "$SRC" -d "$SRC/" -e "$EX"
  [ "$status" -eq 2 ]
  run "$SCRIPT" -s "$SRC/sub dir" -d "$SRC" -e "$EX"
  [ "$status" -eq 2 ]
  [ ! -e "$SRC/mid.bin" ]
}

@test "ultra-copy: a symbolic link inside a local destination is refused, and nothing is written through it" {
  # Measured with rclone 1.60.1: `rclone copy` writes a file into the directory a destination
  # link points to, and through a link to a file, with only a NOTICE and exit 0.
  mkdir -p "$DST" "$TEST_TMPDIR/elsewhere"
  ln -s "$TEST_TMPDIR/elsewhere" "$DST/sub dir"
  run "$SCRIPT" -s "$SRC" -d "$DST" -e "$EX" --orchestrator sequential --json-report="$REPORT"
  [ "$status" -eq 2 ]
  [[ "$output" == *"symbolic link"* ]]
  [ -z "$(ls -A "$TEST_TMPDIR/elsewhere")" ]
  [ ! -e "$DST/small.txt" ]
}

@test "ultra-copy: a log directory that cannot be written changes nothing but the log" {
  # A regular file where the log's directory should be: log_init warns and logs to the console.
  : >"$TEST_TMPDIR/not-a-dir"
  UTILIFEX_LOG_FILE="$TEST_TMPDIR/not-a-dir/logs/ultra.log" run "$SCRIPT" -s "$SRC" -d "$DST" \
    -e "$EX" --orchestrator sequential --verify --json-report="$REPORT"
  [ "$status" -eq 0 ]
  [ "$(files_in "$DST")" = "$(files_in "$SRC")" ]
  [ "$(jq -r .counts.verify_differences "$REPORT")" = 0 ]
}

@test "ultra-copy: --verify-report writes rclone's combined report where asked, and only there" {
  run "$SCRIPT" -s "$SRC" -d "$DST" -e "$EX" --verify --verify-report "$TEST_TMPDIR/check.txt" \
    --orchestrator sequential
  [ "$status" -eq 0 ]
  [[ "$(cat "$TEST_TMPDIR/check.txt")" == *"= small.txt"* ]]
  run "$SCRIPT" -s "$SRC" -d "$DST" -e "$EX" --verify-report "$TEST_TMPDIR/x.txt"
  [ "$status" -eq 2 ]
  [[ "$output" == *"--verify-report needs --verify"* ]]
}

@test "ultra-copy: --verify without --verify-report names each difference and leaves no file" {
  wrap_rclone check 'while (($#)); do [[ $1 == --combined ]] && printf "* small.txt\n+ gone.bin\n" >"$2"; shift; done
  exit 1'
  PATH="$TEST_TMPDIR/bin:$PATH" UTILIFEX_LOG_LEVEL=WARN run "$SCRIPT" -s "$SRC" -d "$DST" -e "$EX" \
    --verify --orchestrator sequential
  [ "$status" -eq 1 ]
  [[ "$output" == *"small.txt"* ]]
  [[ "$output" == *"gone.bin"* ]]
  [ -z "$(find "$TEST_TMPDIR" -name 'ultra_copy_verify*')" ]
}

# The chunk cache lives where the XDG Base Directory Specification puts "user-specific
# non-essential (cached) data": $XDG_CACHE_HOME, else $HOME/.cache. Beside the script it was
# where an installed copy's users cannot write.

@test "ultra-copy: the chunk cache is under XDG_CACHE_HOME, never beside the script" {
  run "$SCRIPT" -s "$SRC" -d "$DST" -e "$EX" --orchestrator sequential --json-report="$REPORT"
  [ "$status" -eq 0 ]
  [[ "$(jq -r .params.cache_dir "$REPORT")" == "$XDG_CACHE_HOME/utilifex/ultra-copy/"* ]]
  [ -d "$(jq -r .params.cache_dir "$REPORT")" ]
  [ ! -e "$TOOL_DIR/.ultra_cache" ]
}

@test "ultra-copy: a relative XDG_CACHE_HOME is ignored for HOME/.cache, as the specification says" {
  HOME="$TEST_TMPDIR/home" XDG_CACHE_HOME=rel run "$SCRIPT" -s "$SRC" -d "$DST" -e "$EX" \
    --orchestrator sequential --json-report="$REPORT"
  [ "$status" -eq 0 ]
  [[ "$(jq -r .params.cache_dir "$REPORT")" == "$TEST_TMPDIR/home/.cache/utilifex/ultra-copy/"* ]]
  [ ! -e rel ]
}

@test "ultra-copy: --dry-run, --clean-cache included, changes nothing: no cache made, none removed" {
  run "$SCRIPT" -s "$SRC" -d "$DST" -e "$EX" --dry-run --orchestrator sequential
  [ "$status" -eq 0 ]
  [ ! -e "$XDG_CACHE_HOME" ]
  # A cache left by a real run stays as it is through a dry run that asks to clean it.
  run "$SCRIPT" -s "$SRC" -d "$DST" -e "$EX" --orchestrator sequential
  [ "$status" -eq 0 ]
  local before_cache before_dst before_tool
  before_cache="$(tree_snapshot "$XDG_CACHE_HOME")"
  before_dst="$(tree_snapshot "$DST")"
  before_tool="$(tree_snapshot "$TOOL_DIR")"
  printf 'new\n' >"$SRC/new.txt"
  run "$SCRIPT" -s "$SRC" -d "$DST" -e "$EX" --dry-run --clean-cache --orchestrator sequential
  [ "$status" -eq 0 ]
  assert_equal "$(tree_snapshot "$XDG_CACHE_HOME")" "$before_cache"
  assert_equal "$(tree_snapshot "$DST")" "$before_dst"
  assert_equal "$(tree_snapshot "$TOOL_DIR")" "$before_tool"
}

@test "ultra-copy: a link planted in the destination after the first check stops the copy" {
  # rclone writes through a destination link it did not make (rclone.org/local: without
  # --links; measured above), so the check runs again just before each phase that writes.
  # The stand-in plants the link while the source is being listed.
  mkdir -p "$DST" "$TEST_TMPDIR/elsewhere"
  wrap_rclone lsjson "ln -s $(printf %q "$TEST_TMPDIR/elsewhere") $(printf %q "$DST/sub dir")"
  PATH="$TEST_TMPDIR/bin:$PATH" run "$SCRIPT" -s "$SRC" -d "$DST" -e "$EX" \
    --orchestrator sequential --json-report="$REPORT"
  [ "$status" -eq 2 ]
  [[ "$output" == *"symbolic link"* ]]
  [ -z "$(ls -A "$TEST_TMPDIR/elsewhere")" ]
  [ ! -e "$DST/small.txt" ]
}

# A local path with a colon after a "/" is local to rsync and rclone (rclone(1), "Syntax of
# remote paths": "/path/to/dir This refers to the local file system"; measured with rclone
# 1.60.1), so it gets every check a local destination gets. Read as remote, it got none, and
# the copy went through a link in it to a directory outside it.

@test "ultra-copy: a local destination with a colon in its name gets the local checks" {
  mkdir -p "$TEST_TMPDIR/d:1" "$TEST_TMPDIR/outside"
  ln -s "$TEST_TMPDIR/outside" "$TEST_TMPDIR/d:1/sub dir"
  run "$SCRIPT" -s "$SRC/" -d "$TEST_TMPDIR/d:1" -e "$EX" --orchestrator sequential \
    --json-report="$REPORT"
  [ "$status" -eq 2 ]
  [[ "$output" == *"symbolic link"* ]]
  [ -z "$(ls -A "$TEST_TMPDIR/outside")" ]
  [ "$(jq -r .status "$REPORT")" = failure ]
}

@test "ultra-copy: a remote whose name begins with a dash is refused before rclone runs" {
  stand_in rclone 'exit 0'
  PATH="$TEST_TMPDIR/bin:$PATH" run "$SCRIPT" -s "$SRC" -d '-oProxyCommand=x:dst' -e "$EX"
  [ "$status" -eq 2 ]
  [[ "$output" == *'begins with "-"'* ]]
  assert_equal "$(argv_count rclone)" 0
}

@test "ultra-copy: --clean-cache with no cache key removes no other pair's cache" {
  mkdir -p "$XDG_CACHE_HOME/utilifex/ultra-copy/other-pair"
  : >"$XDG_CACHE_HOME/utilifex/ultra-copy/other-pair/ch_000000.lst"
  stand_in sha1sum 'exit 0'
  PATH="$TEST_TMPDIR/bin:$PATH" run "$SCRIPT" -s "$SRC" -d "$DST" -e "$EX" --clean-cache \
    --orchestrator sequential
  [ "$status" -eq 2 ]
  [[ "$output" == *"could not compute the cache key"* ]]
  [ -e "$XDG_CACHE_HOME/utilifex/ultra-copy/other-pair/ch_000000.lst" ]
  [ ! -e "$DST/small.txt" ]
}
