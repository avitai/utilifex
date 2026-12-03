#!/usr/bin/env bats
# Unit tests for lib/bash/files.sh.

load '../_helpers.bash'

setup() {
  utilifex_test_setup
  source_lib portable.sh
  source_lib log.sh
  source_lib traps.sh
  source_lib files.sh
  mkdir -p tree/sub
  printf 'a' >tree/b.conf
  printf 'b' >tree/sub/a.conf
  printf 'c' >tree/skip.txt
}

teardown() { utilifex_test_teardown; }

@test "collect_files fills the array with the matching files, sorted" {
  local found=() errors=()
  collect_files found errors tree -type f -name '*.conf'
  assert_equal "${#found[@]}" 2
  assert_equal "${found[0]}" "tree/b.conf"
  assert_equal "${found[1]}" "tree/sub/a.conf"
  assert_equal "${#errors[@]}" 0
}

@test "collect_files keeps a file name holding a newline, a space or a leading dash whole" {
  printf 'x' >"tree/new
line.conf"
  printf 'x' >"tree/-dash one.conf"
  local found=() errors=()
  collect_files found errors tree -type f -name '*.conf'
  assert_equal "${#found[@]}" 4
  assert_equal "${found[0]}" "tree/-dash one.conf"
  assert_equal "${found[2]}" "tree/new
line.conf"
}

@test "collect_files walks a directory whose name starts with a dash, never reading it as an expression" {
  mkdir -- -delete
  printf 'x' >./-delete/keep.conf
  local found=() errors=()
  collect_files found errors -delete -type f
  assert_equal "${#found[@]}" 1
  assert_equal "${found[0]}" "./-delete/keep.conf"
  [ -e ./-delete/keep.conf ]
}

@test "collect_files with no test lists every entry, the directory itself included" {
  local found=() errors=()
  collect_files found errors tree/sub
  assert_equal "${#found[@]}" 2
  assert_equal "${found[0]}" "tree/sub"
}

@test "collect_files passes a prune expression through, printing only the other branch" {
  local found=() errors=()
  collect_files found errors tree \( -type d -name sub -prune \) -o -type f
  assert_equal "${#found[@]}" 2
  assert_equal "${found[0]}" "tree/b.conf"
  assert_equal "${found[1]}" "tree/skip.txt"
}

@test "collect_files reports what find could not read, keeps what it found, and returns 0" {
  # As find does for a directory it cannot read (POSIX: ">0 An error occurred"): it lists
  # the rest, names the directory on stderr and exits 1. A stand-in, since root reads all.
  stand_in find "$(printf '%q' "$(command -v find)") \"\$@\"
echo \"find: 'tree/locked': Permission denied\" >&2
exit 1"
  local found=() errors=() rc=0
  PATH="$TEST_TMPDIR/bin:$PATH" collect_files found errors tree -type f -name '*.conf' || rc=$?
  assert_equal "$rc" 0
  assert_equal "${#found[@]}" 2
  assert_equal "${errors[*]}" "find: 'tree/locked': Permission denied"
}

@test "collect_files names find's exit status when find fails without a message" {
  stand_in find 'exit 3'
  local found=() errors=()
  PATH="$TEST_TMPDIR/bin:$PATH" collect_files found errors tree -type f
  assert_equal "${#found[@]}" 0
  assert_equal "${errors[*]}" "find exited 3"
}

@test "collect_files never evaluates or expands a directory name" {
  mkdir -p "$TEST_TMPDIR/\$(touch $TEST_TMPDIR/ran)"
  local found=() errors=()
  collect_files found errors "$TEST_TMPDIR/\$(touch $TEST_TMPDIR/ran)" -type d
  assert_equal "${#found[@]}" 1
  [ ! -e "$TEST_TMPDIR/ran" ]
}

@test "output_begin gives a file beside the destination with the mode a redirection gives" {
  local tmp mode
  umask 022
  output_begin tmp "$TEST_TMPDIR/out.txt"
  [[ $tmp == "$TEST_TMPDIR/out.txt."* ]]
  [ -f "$tmp" ]
  : >"$TEST_TMPDIR/plain.txt"
  mode="$(file_mode "$tmp")"
  assert_equal "$mode" "$(file_mode "$TEST_TMPDIR/plain.txt")"
  assert_equal "$mode" "644"
  umask 077
  output_begin tmp "$TEST_TMPDIR/out.txt"
  assert_equal "$(file_mode "$tmp")" "600"
}

@test "output_commit moves the finished file over the destination" {
  local tmp
  printf 'old\n' >"$TEST_TMPDIR/out.txt"
  output_begin tmp "$TEST_TMPDIR/out.txt"
  printf 'new\n' >"$tmp"
  output_commit "$tmp" "$TEST_TMPDIR/out.txt"
  assert_equal "$(cat "$TEST_TMPDIR/out.txt")" "new"
  [ ! -e "$tmp" ]
}

@test "a run that fails before output_commit leaves the old output and no temporary file" {
  printf 'old\n' >"$TEST_TMPDIR/out.txt"
  run bash -c '
    set -Eeuo pipefail
    . "$1/portable.sh"; . "$1/log.sh"; . "$1/traps.sh"; . "$1/files.sh"
    trap_init
    output_begin tmp "$2"
    printf "partial" >"$tmp"
    false
    output_commit "$tmp" "$2"' _ "$UTILIFEX_LIB_BASH" "$TEST_TMPDIR/out.txt"
  [ "$status" -eq 2 ]
  assert_equal "$(cat "$TEST_TMPDIR/out.txt")" "old"
  run ls -A "$TEST_TMPDIR"
  [[ $output != *"out.txt."* ]]
}

@test "output_begin returns 1, creating nothing, when the directory cannot be written" {
  local tmp="" rc=0
  output_begin tmp "$TEST_TMPDIR/absent/out.txt" || rc=$?
  assert_equal "$rc" 1
  assert_equal "$tmp" ""
  [ ! -e "$TEST_TMPDIR/absent" ]
}

@test "collect_files keeps its result when its temporary listing cannot be removed" {
  stand_in rm 'exit 1'
  local found=() errors=() rc=0
  PATH="$TEST_TMPDIR/bin:$PATH" collect_files found errors tree -type f -name '*.conf' || rc=$?
  assert_equal "$rc" 0
  assert_equal "${#found[@]}" 2
}

# find(1): "-H Do not follow symbolic links, except while processing the command line arguments"
# and "-P Never follow symbolic links. This is the default behaviour." (GNU findutils; POSIX
# find defines -H and -L the same way). Without -H a root given as a link to a directory is the
# link itself, and `-type f` under it lists nothing.

@test "collect_files lists the files under a root that is a symbolic link to a directory" {
  ln -s tree linked
  local found=() errors=()
  collect_files found errors linked -type f -name '*.conf'
  assert_equal "${#found[@]}" 2
  assert_equal "${found[0]}" "linked/b.conf"
  assert_equal "${#errors[@]}" 0
}

@test "collect_files does not follow a symbolic link found inside the root" {
  mkdir outside
  printf 'x' >outside/elsewhere.conf
  ln -s ../outside tree/link-out
  local found=() errors=()
  collect_files found errors tree -name '*.conf'
  assert_equal "${#found[@]}" 2
  [[ "${found[*]}" != *elsewhere* ]]
}

# A sort that exits 0 is not taken at its word: what it printed must be what find listed, in
# byte order. Otherwise a full directory would read as empty, and a scan over it would report
# nothing found (docs/style.md: "no '0 findings' from a scan that did not run").

@test "collect_files returns 1, listing nothing, when sort exits 0 and prints nothing" {
  stand_in sort 'exit 0'
  local found=() errors=() rc=0
  PATH="$TEST_TMPDIR/bin:$PATH" collect_files found errors tree -type f -name '*.conf' || rc=$?
  assert_equal "$rc" 1
  assert_equal "${#found[@]}" 0
  assert_contains "${errors[*]}" "sort printed 0 of the 2 entries find listed under tree"
}

@test "collect_files returns 1 when sort drops, invents or reorders an entry" {
  local body
  for body in "printf 'tree/b.conf\\0'" \
    "printf 'tree/b.conf\\0tree/zzz\\0'" \
    "printf 'tree/sub/a.conf\\0tree/b.conf\\0'"; do
    stand_in sort "$body"
    local found=() errors=() rc=0
    PATH="$TEST_TMPDIR/bin:$PATH" collect_files found errors tree -type f -name '*.conf' || rc=$?
    assert_equal "$rc" 1
    assert_equal "${#found[@]}" 0
    assert_contains "${errors[*]}" "sort"
  done
}

@test "collect_files returns 1 when mktemp exits 0 and prints no directory" {
  stand_in mktemp 'exit 0'
  local found=() errors=() rc=0
  PATH="$TEST_TMPDIR/bin:$PATH" collect_files found errors tree -type f || rc=$?
  assert_equal "$rc" 1
  assert_equal "${#found[@]}" 0
  assert_contains "${errors[*]}" "mktemp"
}

@test "output_begin returns 1, creating nothing, when mktemp exits 0 and prints no file name" {
  stand_in mktemp 'exit 0'
  local tmp="" rc=0
  PATH="$TEST_TMPDIR/bin:$PATH" output_begin tmp "$TEST_TMPDIR/out.txt" 2>"$TEST_TMPDIR/err" || rc=$?
  assert_equal "$rc" 1
  assert_equal "$tmp" ""
  assert_contains "$(<"$TEST_TMPDIR/err")" "mktemp gave no temporary file beside $TEST_TMPDIR/out.txt"
}

@test "collect_files returns 1 naming a root that does not exist" {
  local found=() errors=() rc=0
  collect_files found errors "$TEST_TMPDIR/absent" -type f || rc=$?
  assert_equal "$rc" 1
  assert_equal "${#found[@]}" 0
  assert_contains "${errors[*]}" "$TEST_TMPDIR/absent"
  assert_contains "${errors[*]}" "does not exist"
}

@test "collect_files returns 1 naming a root that is not a directory" {
  local found=() errors=() rc=0
  collect_files found errors tree/b.conf -type f || rc=$?
  assert_equal "$rc" 1
  assert_equal "${#found[@]}" 0
  assert_contains "${errors[*]}" "tree/b.conf"
  assert_contains "${errors[*]}" "not a directory"
}

@test "output_begin keeps the mode of the destination it replaces" {
  local tmp
  umask 022
  printf 'secret\n' >"$TEST_TMPDIR/out.txt"
  chmod 600 "$TEST_TMPDIR/out.txt"
  output_begin tmp "$TEST_TMPDIR/out.txt"
  printf 'new\n' >"$tmp"
  output_commit "$tmp" "$TEST_TMPDIR/out.txt"
  assert_equal "$(file_mode "$TEST_TMPDIR/out.txt")" "600"
  chmod 640 "$TEST_TMPDIR/out.txt"
  output_begin tmp "$TEST_TMPDIR/out.txt"
  output_commit "$tmp" "$TEST_TMPDIR/out.txt"
  assert_equal "$(file_mode "$TEST_TMPDIR/out.txt")" "640"
}

@test "output_begin refuses a destination that is a directory, naming it" {
  mkdir "$TEST_TMPDIR/out.d"
  local tmp="" rc=0
  run output_begin tmp "$TEST_TMPDIR/out.d"
  [ "$status" -eq 1 ]
  assert_contains "$output" "$TEST_TMPDIR/out.d"
  assert_contains "$output" "is a directory"
  run ls -A "$TEST_TMPDIR/out.d"
  assert_equal "$output" ""
  run ls -A "$TEST_TMPDIR"
  [[ $output != *"out.d."* ]]
}

@test "output_begin refuses a destination that is a symbolic link, to a file or a directory" {
  printf 'target\n' >"$TEST_TMPDIR/real.txt"
  ln -s real.txt "$TEST_TMPDIR/link.txt"
  mkdir "$TEST_TMPDIR/real.d"
  ln -s real.d "$TEST_TMPDIR/link.d"
  local dest
  for dest in link.txt link.d; do
    run output_begin tmp "$TEST_TMPDIR/$dest"
    [ "$status" -eq 1 ]
    assert_contains "$output" "symbolic link"
  done
  assert_equal "$(cat "$TEST_TMPDIR/real.txt")" "target"
  [ -L "$TEST_TMPDIR/link.txt" ]
}

@test "output_begin refuses a destination whose directory does not exist, saying so" {
  run output_begin tmp "$TEST_TMPDIR/absent/out.txt"
  [ "$status" -eq 1 ]
  assert_contains "$output" "$TEST_TMPDIR/absent"
  assert_contains "$output" "does not exist"
  [ ! -e "$TEST_TMPDIR/absent" ]
}

@test "output_commit refuses a destination that became a directory, moving nothing into it" {
  local tmp rc=0
  output_begin tmp "$TEST_TMPDIR/out.txt"
  mkdir "$TEST_TMPDIR/out.txt"
  output_commit "$tmp" "$TEST_TMPDIR/out.txt" 2>/dev/null || rc=$? # the refusal is the result
  assert_equal "$rc" 1
  run ls -A "$TEST_TMPDIR/out.txt"
  assert_equal "$output" ""
}

@test "an interrupt or a TERM signal before output_commit leaves no temporary file behind" {
  local signal
  for signal in INT TERM; do
    printf 'old\n' >"$TEST_TMPDIR/out.txt"
    run bash -c '
      set -Eeuo pipefail
      . "$1/portable.sh"; . "$1/log.sh"; . "$1/traps.sh"; . "$1/files.sh"
      trap_init
      output_begin tmp "$2"
      printf "partial" >"$tmp"
      kill -"$3" "$$"
      output_commit "$tmp" "$2"' _ "$UTILIFEX_LIB_BASH" "$TEST_TMPDIR/out.txt" "$signal"
    [ "$status" -eq 130 ]
    assert_equal "$(cat "$TEST_TMPDIR/out.txt")" "old"
    run ls -A "$TEST_TMPDIR"
    [[ $output != *"out.txt."* ]]
  done
}

# A series of samples (output_begin_partial): what was written before the run ended early is the
# run's result, and replaces the old file; a series with no sample is no result at all, so the
# old file stays and nothing is renamed over it.

@test "output_begin_partial keeps the samples written before a failure or a TERM signal" {
  local end
  for end in false 'kill -TERM "$$"'; do
    printf 'old\n' >"$TEST_TMPDIR/out.ndjson"
    run bash -c '
      set -Eeuo pipefail
      . "$1/portable.sh"; . "$1/log.sh"; . "$1/traps.sh"; . "$1/files.sh"
      trap_init
      output_begin_partial tmp "$2"
      printf "{\"seq\":1}\n" >>"$tmp"
      eval "$3"
      output_commit_partial "$tmp" "$2"' _ "$UTILIFEX_LIB_BASH" "$TEST_TMPDIR/out.ndjson" "$end"
    [ "$status" -ne 0 ]
    assert_equal "$(cat "$TEST_TMPDIR/out.ndjson")" '{"seq":1}'
    run ls -A "$TEST_TMPDIR"
    [[ $output != *"out.ndjson."* ]]
  done
}

@test "output_begin_partial leaves the old file when the run ends before its first sample" {
  local end
  for end in false 'kill -TERM "$$"' true; do
    printf 'old\n' >"$TEST_TMPDIR/out.ndjson"
    run bash -c '
      set -Eeuo pipefail
      . "$1/portable.sh"; . "$1/log.sh"; . "$1/traps.sh"; . "$1/files.sh"
      trap_init
      output_begin_partial tmp "$2"
      eval "$3"
      output_commit_partial "$tmp" "$2"' _ "$UTILIFEX_LIB_BASH" "$TEST_TMPDIR/out.ndjson" "$end"
    assert_equal "$(cat "$TEST_TMPDIR/out.ndjson")" "old"
    run ls -A "$TEST_TMPDIR"
    [[ $output != *"out.ndjson."* ]]
  done
}

# find(1), GNU findutils manual, section 2.1: a starting point that begins with "-" or is one of
# "!", "(", ")" and "," is read as the start of the expression, and find then walks "." in its
# place. POSIX find has no "--". The portable guard is a path no one can read as an operator:
# "./" before any path that does not begin with "/".

@test "collect_files lists only what is under a root named like a find operator" {
  local root found=() errors=() item
  printf 'x' >outside.conf
  for root in '!' '(' ')' ',' -name; do
    mkdir -- "./$root"
    printf 'x' >"./$root/inside.conf"
    found=()
    errors=()
    collect_files found errors "$root" -type f
    assert_equal "${#errors[@]}" 0
    assert_equal "${#found[@]}" 1
    assert_equal "${found[0]}" "./$root/inside.conf"
    for item in "${found[@]}"; do
      [[ $item == "./$root/"* ]]
    done
  done
  [ -e outside.conf ]
}

@test "collect_files deletes nothing when the root is named -delete or holds the expression" {
  mkdir -- -delete
  printf 'x' >./-delete/keep.conf
  printf 'x' >outside.conf
  local found=() errors=()
  collect_files found errors -delete -type f
  [ -e ./-delete/keep.conf ]
  [ -e outside.conf ]
}

@test "collect_files lists an ordinary relative root under the same names as before" {
  # The positive control: the seven callers print these names, so "./" is not added to them.
  local found=() errors=()
  collect_files found errors tree/sub
  assert_equal "${found[*]}" "tree/sub tree/sub/a.conf"
  collect_files found errors "$TEST_TMPDIR/tree/sub" -type f
  assert_equal "${found[*]}" "$TEST_TMPDIR/tree/sub/a.conf"
}

@test "path_operand puts ./ before a relative path and leaves an absolute one" {
  local out
  path_operand out -delete
  assert_equal "$out" "./-delete"
  path_operand out '!'
  assert_equal "$out" "./!"
  path_operand out tree/sub
  assert_equal "$out" "./tree/sub"
  path_operand out /abs/-x
  assert_equal "$out" "/abs/-x"
  run path_operand out ""
  [ "$status" -eq 1 ]
}

# A destination that exists and is not a regular file is refused. GNU coreutils' install and
# sed -i, and rsync, replace a regular file by renaming a new one over it; renaming over a FIFO
# or a device node would replace the node itself, and writing into one is not writing a file.

@test "output_begin refuses a FIFO, leaving it in place and creating nothing" {
  mkfifo "$TEST_TMPDIR/pipe"
  run output_begin tmp "$TEST_TMPDIR/pipe"
  [ "$status" -eq 1 ]
  assert_contains "$output" "not a regular file"
  [ -p "$TEST_TMPDIR/pipe" ]
  run ls -A "$TEST_TMPDIR"
  [[ $output != *"pipe."* ]]
}

@test "output_begin refuses a device node such as /dev/null" {
  run output_begin tmp /dev/null
  [ "$status" -eq 1 ]
  assert_contains "$output" "not a regular file"
  [ -c /dev/null ]
}

@test "output_commit refuses a destination that became a FIFO, leaving the FIFO" {
  local tmp rc=0
  output_begin tmp "$TEST_TMPDIR/out.txt"
  mkfifo "$TEST_TMPDIR/out.txt"
  output_commit "$tmp" "$TEST_TMPDIR/out.txt" 2>/dev/null || rc=$? # the refusal is the result
  assert_equal "$rc" 1
  [ -p "$TEST_TMPDIR/out.txt" ]
}

@test "output_commit over a hard-linked file replaces this name and leaves the other link as it was" {
  # What a rename-based writer does (GNU sed -i, rsync without --inplace): documented, not refused.
  local tmp
  printf 'old\n' >"$TEST_TMPDIR/out.txt"
  ln "$TEST_TMPDIR/out.txt" "$TEST_TMPDIR/other.txt"
  output_begin tmp "$TEST_TMPDIR/out.txt"
  printf 'new\n' >"$tmp"
  output_commit "$tmp" "$TEST_TMPDIR/out.txt"
  assert_equal "$(cat "$TEST_TMPDIR/out.txt")" "new"
  assert_equal "$(cat "$TEST_TMPDIR/other.txt")" "old"
}

@test "output_check accepts a new or regular file and refuses what output_begin refuses, creating nothing" {
  output_check "$TEST_TMPDIR/new.txt"
  printf 'x' >"$TEST_TMPDIR/file.txt"
  output_check "$TEST_TMPDIR/file.txt"
  mkdir "$TEST_TMPDIR/dir"
  ln -s file.txt "$TEST_TMPDIR/link"
  mkfifo "$TEST_TMPDIR/fifo"
  local dest
  for dest in dir link fifo absent/out.txt; do
    run output_check "$TEST_TMPDIR/$dest"
    [ "$status" -eq 1 ]
    assert_contains "$output" "$TEST_TMPDIR/$dest"
  done
  [ ! -e "$TEST_TMPDIR/new.txt" ]
}
