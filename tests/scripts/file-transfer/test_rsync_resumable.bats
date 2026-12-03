#!/usr/bin/env bats
# shellcheck disable=SC2034
# (variables read by sourced helpers; shellcheck cannot trace.)
# Tests for scripts/file-transfer/rsync-resumable.sh: real copies between temporary
# directories with the installed rsync, and stand-ins for rsync's failure statuses.

load '../../_helpers.bash'

setup() {
  utilifex_test_setup
  SCRIPT="$UTILIFEX_REPO_ROOT/scripts/file-transfer/rsync-resumable.sh"
  export UTILIFEX_LOG_FILE="$TEST_TMPDIR/rsync.log"
  SRC="$TEST_TMPDIR/src dir"
  DST="$TEST_TMPDIR/dst dir"
  EX="$TEST_TMPDIR/exclude.txt"
  REPORT="$TEST_TMPDIR/r.json"
  mkdir -p "$SRC" "$DST"
  printf '%4096s' '' >"$SRC/file.bin"
  : >"$EX"
}

teardown() { utilifex_test_teardown; }

@test "rsync-resumable: --help exits 0 and mentions usage" {
  run "$SCRIPT" --help
  [ "$status" -eq 0 ]
  [[ "$output" == *"Usage:"* ]]
  [[ "$output" == *"-s SRC"* ]]
  [[ "$output" != *"append"* ]]
}

@test "rsync-resumable: --version prints name + version" {
  run "$SCRIPT" --version
  [ "$status" -eq 0 ]
  [[ "$output" == "rsync-resumable "* ]]
}

@test "rsync-resumable: missing required args exits 2" {
  run "$SCRIPT"
  [ "$status" -eq 2 ]
}

@test "rsync-resumable: -s given without a value exits 2 naming it" {
  run "$SCRIPT" -d "$DST/" -e "$EX" -s
  [ "$status" -eq 2 ]
  [[ "$output" == *"-s requires"* ]]
}

@test "rsync-resumable: a stray argument exits 2 and copies nothing" {
  run "$SCRIPT" -s "$SRC/" -d "$DST/" -e "$EX" extra
  [ "$status" -eq 2 ]
  [[ "$output" == *"extra"* ]]
  [ ! -e "$DST/file.bin" ]
}

@test "rsync-resumable: an unparseable -m exits 2" {
  run "$SCRIPT" -s "$SRC/" -d "$DST/" -e "$EX" -m 1x
  [ "$status" -eq 2 ]
  [[ "$output" == *"-m"* ]]
}

@test "rsync-resumable: dry-run produces no destination changes" {
  run "$SCRIPT" -s "$SRC/" -d "$DST/" -e "$EX" -n --json-report="$REPORT"
  [ "$status" -eq 0 ]
  [ ! -f "$DST/file.bin" ]
  [ "$(jq -r '.status' "$REPORT")" = "dry-run" ]
  [ "$(jq -r '.schema_version' "$REPORT")" = "1" ]
}

@test "rsync-resumable: real run copies files, a 6-byte one included" {
  printf 'small\n' >"$SRC/small.txt"
  run "$SCRIPT" -s "$SRC/" -d "$DST/" -e "$EX" --json-report="$REPORT"
  [ "$status" -eq 0 ]
  cmp "$SRC/file.bin" "$DST/file.bin"
  cmp "$SRC/small.txt" "$DST/small.txt"
  [ "$(jq -r '.counts.rsync_exit' "$REPORT")" = "0" ]
  [ "$(jq -r '.status' "$REPORT")" = "success" ]
}

# man rsync, --min-size: "avoid transferring any file that is smaller than the specified SIZE";
# a single-letter unit is 1024-based ("If the string is a single char ... the units are
# multiples of 1024").
@test "rsync-resumable: -m 1k copies a 1024-byte file and skips a 1023-byte one" {
  printf '%1024s' '' >"$SRC/exact"
  printf '%1023s' '' >"$SRC/under"
  run "$SCRIPT" -s "$SRC/" -d "$DST/" -e "$EX" -m 1k
  [ "$status" -eq 0 ]
  [ -f "$DST/exact" ]
  [ ! -e "$DST/under" ]
}

# man rsync, --append: "Rsync skips any files that exist on the receiving side that are not
# shorter than the associated file on the sending side". A file changed in place to the same
# size must still be copied.
@test "rsync-resumable: a changed file of the same size replaces an older copy" {
  printf 'old content\n' >"$DST/same.txt"
  touch -t 200001010000 "$DST/same.txt"
  printf 'new content\n' >"$SRC/same.txt"
  run "$SCRIPT" -s "$SRC/" -d "$DST/" -e "$EX"
  [ "$status" -eq 0 ]
  cmp "$SRC/same.txt" "$DST/same.txt"
}

# man rsync, --partial-dir: "On the next transfer, rsync will use a file found in this dir as
# data to speed up the resumption of the transfer and then delete it after it has served its
# purpose."
@test "rsync-resumable: an interrupted file's partial copy is resumed and then removed" {
  printf '%8192s' 'end' >"$SRC/big.bin"
  mkdir -p "$DST/.rsync-partial"
  printf '%4096s' '' >"$DST/.rsync-partial/big.bin"
  run "$SCRIPT" -s "$SRC/" -d "$DST/" -e "$EX"
  [ "$status" -eq 0 ]
  cmp "$SRC/big.bin" "$DST/big.bin"
  [ ! -e "$DST/.rsync-partial" ]
}

# man rsync, --update: "skip any files which exist on the destination and have a modified
# time that is newer than the source file".
@test "rsync-resumable: a destination file newer than the source is left alone" {
  printf 'source\n' >"$SRC/kept.txt"
  touch -t 200001010000 "$SRC/kept.txt"
  printf 'edited at the destination\n' >"$DST/kept.txt"
  run "$SCRIPT" -s "$SRC/" -d "$DST/" -e "$EX"
  [ "$status" -eq 0 ]
  [ "$(cat "$DST/kept.txt")" = "edited at the destination" ]
}

@test "rsync-resumable: excluded files are not copied" {
  printf 'x\n' >"$SRC/skip.tmp"
  printf '*.tmp\n' >"$EX"
  run "$SCRIPT" -s "$SRC/" -d "$DST/" -e "$EX"
  [ "$status" -eq 0 ]
  [ ! -e "$DST/skip.tmp" ]
  [ -f "$DST/file.bin" ]
}

@test "rsync-resumable: an rsync older than 3.1 is refused by name" {
  # macOS ships a 2.6.9-compatible rsync, which has no --info.
  stand_in rsync "$(printf 'echo "openrsync: protocol version 29"\necho "rsync version 2.6.9 compatible"\n')"
  PATH="$TEST_TMPDIR/bin:$PATH" run "$SCRIPT" -s "$SRC/" -d "$DST/" -e "$EX"
  [ "$status" -eq 2 ]
  [[ "$output" == *"rsync 3.1 or later"* ]]
  [[ "$output" == *"2.6"* ]]
}

@test "rsync-resumable: an rsync whose --version fails exits 2" {
  stand_in rsync "$(printf 'exit 1\n')"
  PATH="$TEST_TMPDIR/bin:$PATH" run "$SCRIPT" -s "$SRC/" -d "$DST/" -e "$EX"
  [ "$status" -eq 2 ]
}

# stand_in_rsync EXIT_STATUS: an rsync 3.2.8 stand-in that transfers nothing and exits.
stand_in_rsync() {
  stand_in rsync "$(printf 'if [ "$1" = --version ]; then\n  echo "rsync  version 3.2.8  protocol version 31"\n  exit 0\nfi\nexit %s\n' "$1")"
}

# man rsync, EXIT VALUES: "23 - Partial transfer due to error".
@test "rsync-resumable: rsync's partial-transfer status 23 exits 2 with the report naming it" {
  stand_in_rsync 23
  PATH="$TEST_TMPDIR/bin:$PATH" run "$SCRIPT" -s "$SRC/" -d "$DST/" -e "$EX" --json-report="$REPORT"
  [ "$status" -eq 2 ]
  [ "$(jq -r '.status' "$REPORT")" = "failure" ]
  [ "$(jq -r '.counts.rsync_exit' "$REPORT")" = "23" ]
  [[ "$(jq -r '.errors[0]' "$REPORT")" == *"partial transfer due to error"* ]]
}

# man rsync, EXIT VALUES: "20 - Received SIGUSR1 or SIGINT".
@test "rsync-resumable: rsync stopped by SIGINT (status 20) exits 130" {
  stand_in_rsync 20
  PATH="$TEST_TMPDIR/bin:$PATH" run "$SCRIPT" -s "$SRC/" -d "$DST/" -e "$EX"
  [ "$status" -eq 130 ]
}

@test "rsync-resumable: a failed dry run reports failure, not dry-run" {
  stand_in_rsync 11
  PATH="$TEST_TMPDIR/bin:$PATH" run "$SCRIPT" -s "$SRC/" -d "$DST/" -e "$EX" -n \
    --json-report="$REPORT"
  [ "$status" -eq 2 ]
  [ "$(jq -r '.status' "$REPORT")" = "failure" ]
}

@test "rsync-resumable: a remote destination creates no local directory" {
  stand_in_rsync 0
  PATH="$TEST_TMPDIR/bin:$PATH" run "$SCRIPT" -s "$SRC/" -d "host:/backup/me/" -e "$EX"
  [ "$status" -eq 0 ]
  [ ! -e "$TEST_TMPDIR/host:" ]
}

@test "rsync-resumable: dry-run does not create the destination" {
  stand_in_rsync 0
  PATH="$TEST_TMPDIR/bin:$PATH" run "$SCRIPT" -s "$SRC/" -d "$TEST_TMPDIR/new/dst/" -e "$EX" -n
  [ "$status" -eq 0 ]
  [ ! -e "$TEST_TMPDIR/new" ]
}

@test "rsync-resumable: a destination inside the source is refused, by physical path, and nothing is copied" {
  # Copied into SRC/backup, the next run would copy SRC/backup into SRC/backup/backup, and so on.
  run "$SCRIPT" -s "$SRC/" -d "$SRC/backup/" -e "$EX" --json-report="$REPORT"
  [ "$status" -eq 2 ]
  [[ "$output" == *"inside"* ]]
  [ ! -e "$SRC/backup" ]
  [ "$(jq -r '.status' "$REPORT")" = "failure" ]
  ln -s "$SRC" "$TEST_TMPDIR/alias"
  run "$SCRIPT" -s "$SRC" -d "$TEST_TMPDIR/alias/new/deeper" -e "$EX"
  [ "$status" -eq 2 ]
  [ ! -e "$SRC/new" ]
  cd "$SRC"
  run "$SCRIPT" -s ./ -d backup -e "$EX"
  [ "$status" -eq 2 ]
  [ ! -e "$SRC/backup" ]
}

@test "rsync-resumable: the source as its own destination, and a source inside the destination, are refused" {
  run "$SCRIPT" -s "$SRC/" -d "$SRC" -e "$EX"
  [ "$status" -eq 2 ]
  mkdir -p "$DST/inner"
  printf 'x' >"$DST/inner/f"
  run "$SCRIPT" -s "$DST/inner/" -d "$DST/" -e "$EX"
  [ "$status" -eq 2 ]
  [ ! -e "$DST/f" ]
}

@test "rsync-resumable: a linked directory at the destination is replaced, never written through" {
  # man rsync, --keep-dirlinks: "Without this option, the receiver's symlink would be deleted
  # and replaced with a real directory." The script does not pass -K (nor --copy-dirlinks).
  mkdir -p "$SRC/sub" "$TEST_TMPDIR/elsewhere"
  printf 'x' >"$SRC/sub/f"
  ln -s "$TEST_TMPDIR/elsewhere" "$DST/sub"
  run "$SCRIPT" -s "$SRC/" -d "$DST/" -e "$EX"
  [ "$status" -eq 0 ]
  [ -z "$(ls -A "$TEST_TMPDIR/elsewhere")" ]
  [ ! -L "$DST/sub" ]
  cmp "$SRC/sub/f" "$DST/sub/f"
}

@test "rsync-resumable: a log directory that cannot be written changes nothing but the log" {
  : >"$TEST_TMPDIR/not-a-dir"
  UTILIFEX_LOG_FILE="$TEST_TMPDIR/not-a-dir/logs/rsync.log" run "$SCRIPT" -s "$SRC/" -d "$DST/" \
    -e "$EX" --json-report="$REPORT"
  [ "$status" -eq 0 ]
  cmp "$SRC/file.bin" "$DST/file.bin"
  [ "$(jq -r '.status' "$REPORT")" = "success" ]
}

@test "rsync-resumable: a source without its trailing slash is created as a directory under DST" {
  run "$SCRIPT" -s "$SRC" -d "$DST/" -e "$EX"
  [ "$status" -eq 0 ]
  cmp "$SRC/file.bin" "$DST/src dir/file.bin"
  [ ! -e "$DST/file.bin" ]
}

@test "rsync-resumable: nothing at the destination is deleted" {
  printf 'only here\n' >"$DST/dest-only.txt"
  run "$SCRIPT" -s "$SRC/" -d "$DST/" -e "$EX"
  [ "$status" -eq 0 ]
  [ "$(cat "$DST/dest-only.txt")" = "only here" ]
}

@test "rsync-resumable: a missing source or exclude file exits 2 with a failure report" {
  run "$SCRIPT" -s "$TEST_TMPDIR/nope/" -d "$DST/" -e "$EX" --json-report="$REPORT"
  [ "$status" -eq 2 ]
  [[ "$output" == *"source directory does not exist"* ]]
  [ "$(jq -r '.status' "$REPORT")" = "failure" ]
  run "$SCRIPT" -s "$SRC/" -d "$DST/" -e "$TEST_TMPDIR/no-exclude" --json-report="$REPORT"
  [ "$status" -eq 2 ]
  [[ "$output" == *"exclude file not found"* ]]
  [ ! -e "$DST/file.bin" ]
}

@test "rsync-resumable: an option's value that starts with a dash is that value, not a flag" {
  # docs/style.md, Universal CLI flags: "--source -h is a --source of -h".
  run "$SCRIPT" -s -h -d "$DST/" -e "$EX"
  [ "$status" -eq 2 ]
  [[ "$output" == *"source directory does not exist: -h"* ]]
  [[ "$output" != *"Usage:"* ]]
}

# rsync hands the host of a host:path destination to the remote shell as its first argument
# (measured with rsync 3.2.8 and a recording -e command), where ssh reads a host beginning with
# "-" as an option: `-d '-oProxyCommand=touch M:/x'` would run `touch M`. The host is refused
# before rsync runs (remote_refusal, lib/bash/targets.sh).

@test "rsync-resumable: a destination host beginning with a dash never reaches ssh or rsync" {
  # Run from the test's directory, where `touch MARKER` would land. Before the refusal the
  # stand-in ssh was called with "-oProxyCommand=touch MARKER" as its first word.
  stand_in ssh 'exit 255'
  PATH="$TEST_TMPDIR/bin:$PATH" run "$SCRIPT" -s "$SRC/" -d '-oProxyCommand=touch MARKER:/x' -e "$EX"
  [ "$status" -eq 2 ]
  [[ "$output" == *'begins with "-"'* ]]
  assert_equal "$(argv_count ssh)" 0
  [ ! -e "$TEST_TMPDIR/MARKER" ]
  stand_in_rsync 0
  PATH="$TEST_TMPDIR/bin:$PATH" run "$SCRIPT" -s "$SRC/" -d '-oProxyCommand=x:/y' -e "$EX"
  [ "$status" -eq 2 ]
  [ ! -e "$TEST_TMPDIR/rsync.argv" ] || [[ $(<"$TEST_TMPDIR/rsync.argv") != *ProxyCommand* ]]
}

# rsync(1), GENERAL: a path is remote when it "contains a single colon (:) separator after a host
# specification"; a "/" before the colon makes it a local path (measured: rsync 3.2.8 copies to
# "./d:1/" and "/abs/d:1/" locally), so the local checks apply to it.

@test "rsync-resumable: a local destination with a colon in its name gets the local checks" {
  run "$SCRIPT" -s "$SRC/" -d "$SRC/back:up/" -e "$EX" --json-report="$REPORT"
  [ "$status" -eq 2 ]
  [[ "$output" == *"inside"* ]]
  [ ! -e "$SRC/back:up" ]
  run "$SCRIPT" -s "$SRC/" -d "$TEST_TMPDIR/d:1/" -e "$EX"
  [ "$status" -eq 0 ]
  [ -f "$TEST_TMPDIR/d:1/file.bin" ]
}

@test "rsync-resumable: a source rsync would read as host:path is refused, naming the ./ form" {
  mkdir -p "a:b"
  stand_in_rsync 0
  PATH="$TEST_TMPDIR/bin:$PATH" run "$SCRIPT" -s "a:b/" -d "$DST/" -e "$EX"
  [ "$status" -eq 2 ]
  [[ "$output" == *"./a:b/"* ]]
}
