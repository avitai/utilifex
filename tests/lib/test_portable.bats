#!/usr/bin/env bats
# shellcheck disable=SC2034
# (bats variables read by sourced helpers; shellcheck cannot trace.)
# Unit tests for lib/bash/portable.sh.

load '../_helpers.bash'

setup() {
  utilifex_test_setup
  source_lib portable.sh
  # Where stand_in (tests/_helpers.bash) writes its stand-ins.
  PATH="$TEST_TMPDIR/bin:$PATH"
}

teardown() { utilifex_test_teardown; }

@test "have() returns 0 for ls and 1 for nonexistent" {
  have ls
  run have absolutely_does_not_exist_12345
  [ "$status" -ne 0 ]
}

@test "now_iso emits ISO-8601 with Z suffix" {
  run now_iso
  [ "$status" -eq 0 ]
  [[ "$output" =~ ^[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2}Z$ ]]
}

@test "now_epoch emits an integer" {
  run now_epoch
  [ "$status" -eq 0 ]
  [[ "$output" =~ ^[0-9]+$ ]]
}

# A clock that exits 0 is not taken at its word: date(1) printing nothing, or anything but the
# shape asked for, would put an empty or garbage value into a report or into arithmetic.

# capture CMD [ARG...]: run CMD, setting OUT to its standard output, ERR to its standard error and
# RC to its status.
capture() {
  RC=0
  OUT="$("$@" 2>"$TEST_TMPDIR/stderr")" || RC=$?
  ERR="$(<"$TEST_TMPDIR/stderr")"
}

@test "now_epoch and now_iso fail, printing nothing on stdout, when date exits 0 and prints nothing" {
  stand_in date 'exit 0'
  capture now_epoch
  [ "$RC" -ne 0 ]
  assert_equal "$OUT" ""
  assert_contains "$ERR" 'date +%s printed "", not a number of seconds'
  capture now_iso
  [ "$RC" -ne 0 ]
  assert_equal "$OUT" ""
  assert_contains "$ERR" 'printed "", not a UTC time'
}

@test "now_epoch and now_iso fail when date prints a value of the wrong shape" {
  local value
  for value in 12x -5 '1 2' 2026-01-01T00:00:00; do
    stand_in date "printf '%s\\n' $(printf '%q' "$value")"
    capture now_epoch
    [ "$RC" -ne 0 ]
    assert_equal "$OUT" ""
  done
  for value in 1767225600 '2026-01-01 00:00:00' 2026-01-01T00:00:00 2026-1-01T00:00:00Z; do
    stand_in date "printf '%s\\n' $(printf '%q' "$value")"
    capture now_iso
    [ "$RC" -ne 0 ]
    assert_equal "$OUT" ""
  done
}

@test "hash_key fails, printing no key, when the digest tool exits 0 and prints nothing" {
  stand_in sha1sum 'exit 0'
  capture hash_key /a /b
  [ "$RC" -ne 0 ]
  assert_equal "$OUT" ""
  assert_contains "$ERR" "sha1sum printed no hexadecimal digest"
}

@test "hash_key fails when the digest tool prints something that is not a hexadecimal digest" {
  stand_in sha1sum 'printf "not-a-digest  -\n"'
  capture hash_key /a /b
  [ "$RC" -ne 0 ]
  assert_equal "$OUT" ""
  stand_in md5 'printf "MD5 (stdin) = \n"'
  PATH="$TEST_TMPDIR/bin" capture hash_key /a /b
  [ "$RC" -ne 0 ]
  assert_equal "$OUT" ""
}

@test "hash_key is stable for the same inputs" {
  local h1 h2
  h1="$(hash_key /a /b)"
  h2="$(hash_key /a /b)"
  assert_equal "$h1" "$h2"
  [ -n "$h1" ]
}

@test "hash_key differs for different inputs" {
  local h1 h2
  h1="$(hash_key /a /b)"
  h2="$(hash_key /a /c)"
  [ "$h1" != "$h2" ]
}

@test "is_local detects host:path syntax" {
  is_local "/foo/bar"
  run is_local "user@host:/foo"
  [ "$status" -ne 0 ]
  run is_local "host:/foo"
  [ "$status" -ne 0 ]
}

# rsync(1), GENERAL: "The remote-shell transport is used whenever the source or destination path
# contains a single colon (:) separator after a host specification"; rclone(1), "Syntax of
# remote paths": "/path/to/dir This refers to the local file system", "remote:path/to/dir This
# refers to a directory path/to/dir on remote:", and remote names "May only contain 0-9, A-Z,
# a-z, _, -, . and space", so no name holds a "/". Measured with rsync 3.2.8 and rclone 1.60.1:
# both read "./d:1", "/abs/d:1" and "a/b:c" as local paths and "d:1", "user@h:x" and "[::1]:x"
# as remote. The rule is theirs: a colon with no "/" before it makes a path remote.

@test "is_local reads a path with a slash before its first colon as local, as rsync and rclone do" {
  local path
  for path in ./d:1 "$TEST_TMPDIR/d:1" /abs/d:1/sub a/b:c ./a:b plain ""; do
    is_local "$path" || {
      printf 'read as remote: %q\n' "$path" >&2
      return 1
    }
  done
  for path in d:1 host:/x user@host:x '[::1]:x' host::module remote:bucket/dir ':sftp:dir' \
    'rsync://host/module' 'sftp://user@host//srv' '-oProxyCommand=x:/y'; do
    if is_local "$path"; then
      printf 'read as local: %q\n' "$path" >&2
      return 1
    fi
  done
}

@test "either_is_remote returns 0 if any side is remote" {
  either_is_remote "host:/x" "/y"
  either_is_remote "/x" "host:/y"
  run either_is_remote "/x" "/y"
  [ "$status" -ne 0 ]
}

@test "os_kind returns linux | darwin | bsd | windows | unknown" {
  run os_kind
  [ "$status" -eq 0 ]
  [[ "$output" =~ ^(linux|darwin|bsd|windows|unknown)$ ]]
}

@test "double-sourcing portable.sh is a no-op (idempotent)" {
  source_lib portable.sh
  source_lib portable.sh
  [ "$_UTILIFEX_PORTABLE_LOADED" = 1 ]
}


@test "file_mode prints the permission bits in octal" {
  : > f
  chmod 640 f
  run file_mode f
  [ "$status" -eq 0 ]
  assert_equal "$output" "640"
  mkdir d
  chmod 751 d
  run file_mode d
  assert_equal "$output" "751"
}

@test "file_mode follows a symbolic link to the file it names" {
  : > target
  chmod 600 target
  ln -s target link
  run file_mode link
  [ "$status" -eq 0 ]
  assert_equal "$output" "600"
}

@test "file_size prints the size in bytes, through a symbolic link" {
  printf 'abcde' > f
  ln -s f link
  run file_size f
  [ "$status" -eq 0 ]
  assert_equal "$output" "5"
  run file_size link
  assert_equal "$output" "5"
}

@test "file_mtime prints the modification time in seconds since the epoch" {
  TZ=UTC touch -t 202001020304.05 f
  run file_mtime f
  [ "$status" -eq 0 ]
  assert_equal "$output" "1577934245"
}

@test "file_mode, file_size and file_mtime print nothing and fail for a missing file" {
  local fn out rc
  for fn in file_mode file_size file_mtime; do
    rc=0
    out="$("$fn" "$TEST_TMPDIR/absent" 2>&1)" || rc=$?
    [ "$rc" -ne 0 ]
    assert_equal "$out" ""
  done
}

@test "on Darwin the file helpers ask BSD stat, following links" {
  stand_in uname 'printf "Darwin\n"'
  stand_in stat 'printf "0644\n"'
  run file_mode some/path
  [ "$status" -eq 0 ]
  assert_equal "$output" "644"
  assert_equal "$(cat "$TEST_TMPDIR/stat.argv")" "$(printf '%s\n' -L -f '%Mp%Lp' -- some/path --end--)"
  stand_in stat 'printf "5\n"'
  run file_size some/path
  assert_equal "$output" "5"
  assert_equal "$(cat "$TEST_TMPDIR/stat.argv")" "$(printf '%s\n' -L -f '%z' -- some/path --end--)"
  stand_in stat 'printf "1577934245\n"'
  run file_mtime some/path
  assert_equal "$output" "1577934245"
  assert_equal "$(cat "$TEST_TMPDIR/stat.argv")" "$(printf '%s\n' -L -f '%m' -- some/path --end--)"
}

@test "on Linux the file helpers ask GNU stat, following links" {
  stand_in uname 'printf "Linux\n"'
  stand_in stat 'printf "755\n"'
  run file_mode some/path
  assert_equal "$output" "755"
  assert_equal "$(cat "$TEST_TMPDIR/stat.argv")" "$(printf '%s\n' -L -c '%a' -- some/path --end--)"
  stand_in stat 'printf "5\n"'
  run file_size some/path
  assert_equal "$(cat "$TEST_TMPDIR/stat.argv")" "$(printf '%s\n' -L -c '%s' -- some/path --end--)"
  stand_in stat 'printf "1577934245\n"'
  run file_mtime some/path
  assert_equal "$(cat "$TEST_TMPDIR/stat.argv")" "$(printf '%s\n' -L -c '%Y' -- some/path --end--)"
}

@test "the file helpers fail, printing nothing, when stat answers something that is not a number" {
  stand_in stat 'printf "garbage\n"'
  local fn out rc
  for fn in file_mode file_size file_mtime; do
    rc=0
    out="$("$fn" some/path 2>&1)" || rc=$?
    [ "$rc" -ne 0 ]
    assert_equal "$out" ""
  done
}

@test "count_lines prints a bare line count" {
  run count_lines < <(printf 'a\nb\nc\n')
  [ "$status" -eq 0 ]
  assert_equal "$output" "3"
  run count_lines < /dev/null
  assert_equal "$output" "0"
}

@test "count_lines strips the padding BSD wc prints" {
  stand_in wc 'printf "       3\n"'
  run count_lines < /dev/null
  [ "$status" -eq 0 ]
  assert_equal "$output" "3"
}

@test "getopt_long is gone: nothing calls it and its GNU check was inverted" {
  run declare -F getopt_long
  [ "$status" -ne 0 ]
}

@test "bash older than 4.3 is refused with a message naming the version needed" {
  local major minor
  for major_minor in "3 2" "4 2" "2 5"; do
    read -r major minor <<<"$major_minor"
    run _utilifex_require_bash "$major" "$minor"
    [ "$status" -eq 1 ]
    assert_contains "$output" "bash 4.3 or newer"
  done
}

@test "bash 4.3 and newer is accepted, printing nothing" {
  local major minor
  for major_minor in "4 3" "4 4" "5 0" "5 2" "6 0"; do
    read -r major minor <<<"$major_minor"
    run _utilifex_require_bash "$major" "$minor"
    [ "$status" -eq 0 ]
    assert_equal "$output" ""
  done
}

@test "hash_key reads the digest of the joined arguments, from sha1sum when present" {
  run hash_key /a /b
  [ "$status" -eq 0 ]
  assert_equal "$output" "$(printf '/a|/b|' | sha1sum | cut -d' ' -f1)"
}

@test "hash_key takes the last word of BSD md5's output when no sha tool is present" {
  stand_in md5 'printf "MD5 (stdin) = 0123abcd\n"'
  PATH="$TEST_TMPDIR/bin" run hash_key /a /b
  [ "$status" -eq 0 ]
  assert_equal "$output" "0123abcd"
}

@test "hash_key falls back to od, with no space or newline in the key" {
  mkdir -p "$TEST_TMPDIR/only-od"
  ln -s "$(command -v od)" "$TEST_TMPDIR/only-od/od"
  PATH="$TEST_TMPDIR/only-od" run hash_key a
  [ "$status" -eq 0 ]
  assert_equal "$output" "617c"
}

@test "hash_key fails when the digest tool fails, printing no key" {
  stand_in sha1sum 'exit 3'
  run hash_key /a /b
  [ "$status" -ne 0 ]
  assert_equal "$output" ""
}

@test "parse_size prints the bytes of a size with an optional binary unit" {
  local pair
  for pair in 0=0 512=512 512b=512 512B=512 4k=4096 4K=4096 10M=10485760 2g=2147483648 \
    1T=1099511627776 08k=8192; do
    run parse_size "${pair%%=*}"
    [ "$status" -eq 0 ]
    assert_equal "$output" "${pair#*=}"
  done
}

@test "parse_size prints nothing and returns 1 for anything else" {
  local bad
  for bad in "" k 1.5G -1 +1 "1 G" 1KB 1GiB 1P 0x10 "1
2"; do
    run parse_size "$bad"
    [ "$status" -eq 1 ]
    assert_equal "$output" ""
  done
}

@test "parse_size refuses a size whose bytes do not fit in 64 bits, never wrapping" {
  run parse_size 8388607T
  [ "$status" -eq 0 ]
  assert_equal "$output" "9223370937343148032"
  run parse_size 8388608T
  [ "$status" -eq 1 ]
  run parse_size 99999999999999999999
  [ "$status" -eq 1 ]
}

@test "parse_size never evaluates its argument" {
  run parse_size "x[\$(touch $TEST_TMPDIR/ran)]"
  [ "$status" -eq 1 ]
  [ ! -e "$TEST_TMPDIR/ran" ]
}

@test "parse_size reads a 19-digit size up to 2^63 - 1 and no further" {
  run parse_size 9223372036854775807
  assert_equal "$output" "9223372036854775807"
  run parse_size 9223372036854775808
  [ "$status" -eq 1 ]
  run parse_size 9300000000000000000
  [ "$status" -eq 1 ]
}

@test "parse_size refuses 2^63, 2^64, 2^64 + 4 and 40 digits, with or without a unit" {
  local big unit
  for big in 9223372036854775808 18446744073709551616 18446744073709551620 \
    1234567890123456789012345678901234567890; do
    for unit in "" k T; do
      run parse_size "$big$unit"
      [ "$status" -eq 1 ]
      assert_equal "$output" ""
    done
  done
  # The unit's multiplication is what overflows here: 2^34 G is 2^64 bytes.
  run parse_size 17179869184G
  [ "$status" -eq 1 ]
  run parse_size 9223372036854775807k
  [ "$status" -eq 1 ]
}

@test "overlap_refusal refuses a copy into itself, into the source, or of the destination" {
  mkdir -p src/sub dst
  overlap_refusal src dst
  run overlap_refusal src src/sub/new
  [ "$status" -eq 1 ]
  assert_contains "$output" "lies inside the source"
  run overlap_refusal src/sub src
  [ "$status" -eq 1 ]
  assert_contains "$output" "lies inside the destination"
  ln -s src alias
  run overlap_refusal src alias/
  [ "$status" -eq 1 ]
  assert_contains "$output" "is the source"
  run overlap_refusal src dst/../src/x/../..
  [ "$status" -eq 1 ]
  assert_contains "$output" "could not resolve the destination"
}

@test "timeout_command finds timeout, else gtimeout (Homebrew's coreutils on macOS), else fails" {
  # Stand-ins on a PATH with nothing else, so the result does not depend on the machine.
  mkdir -p "$TEST_TMPDIR/only"
  run env PATH="$TEST_TMPDIR/only" "$BASH" -c '. "$1/portable.sh"; timeout_command' _ "$UTILIFEX_LIB_BASH"
  [ "$status" -eq 1 ]
  printf '#!/bin/sh\n' >"$TEST_TMPDIR/only/gtimeout"
  chmod +x "$TEST_TMPDIR/only/gtimeout"
  run env PATH="$TEST_TMPDIR/only" "$BASH" -c '. "$1/portable.sh"; timeout_command' _ "$UTILIFEX_LIB_BASH"
  assert_equal "$output" gtimeout
  cp "$TEST_TMPDIR/only/gtimeout" "$TEST_TMPDIR/only/timeout"
  run env PATH="$TEST_TMPDIR/only" "$BASH" -c '. "$1/portable.sh"; timeout_command' _ "$UTILIFEX_LIB_BASH"
  assert_equal "$output" timeout
}
