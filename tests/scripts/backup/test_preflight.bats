#!/usr/bin/env bats
# shellcheck disable=SC2034  # SCRIPT and DEST are read by the tests bats generates.
# Tests for scripts/backup/preflight.sh. restic, borg and df are replaced by stand-ins first on
# PATH where a test needs them to answer a given way.

load '../../_helpers.bash'

setup() {
  utilifex_test_setup
  UTILIFEX_LOG_LEVEL=INFO
  export UTILIFEX_LOG_LEVEL
  SCRIPT="$UTILIFEX_REPO_ROOT/scripts/backup/preflight.sh"
  DEST="$TEST_TMPDIR/dest"
  mkdir -p "$DEST" "$TEST_TMPDIR/bin"
  unset RESTIC_PASSWORD RESTIC_PASSWORD_FILE RESTIC_PASSWORD_COMMAND
  unset BORG_PASSPHRASE BORG_PASSCOMMAND BORG_PASSPHRASE_FD
  # Where stand_in (tests/_helpers.bash) writes its stand-ins.
  PATH="$TEST_TMPDIR/bin:$PATH"
}

teardown() { utilifex_test_teardown; }

_report() { cat "$TEST_TMPDIR/r.json"; }

@test "preflight: --help exits 0 and mentions usage" {
  run "$SCRIPT" --help
  [ "$status" -eq 0 ]
  [[ "$output" == *"--dest"* ]]
  [[ "$output" == *"--tool"* ]]
}

@test "preflight: --version prints name + version" {
  run "$SCRIPT" --version
  [ "$status" -eq 0 ]
  [[ "$output" == "preflight "* ]]
}

@test "preflight: missing --dest exits 2" {
  run "$SCRIPT"
  [ "$status" -eq 2 ]
}

@test "preflight: an option given without its value exits 2" {
  run "$SCRIPT" --dest
  [ "$status" -eq 2 ]
  [[ "$output" == *"option --dest requires a value"* ]]
}

@test "preflight: writable dest with no checks succeeds" {
  run "$SCRIPT" --dest "$DEST" --no-free-check --json-report="$TEST_TMPDIR/r.json"
  [ "$status" -eq 0 ]
  [[ "$(_report)" == *'"schema_version": 1'* ]]
  [[ "$(_report)" == *'"name": "preflight"'* ]]
  [[ "$(_report)" == *'"category": "backup"'* ]]
  [[ "$(_report)" == *'"status": "success"'* ]]
  [[ "$(_report)" == *'"check_writable": 1'* ]]
}

@test "preflight: missing restic password is a finding (exit 1)" {
  run "$SCRIPT" --dest "$DEST" --no-free-check --tool restic
  [ "$status" -eq 1 ]
  [[ "$output" == *"no password material"* ]]
}

@test "preflight: a RESTIC_PASSWORD_FILE that does not exist is named" {
  RESTIC_PASSWORD_FILE="$TEST_TMPDIR/nope" run "$SCRIPT" --dest "$DEST" --no-free-check \
    --tool restic
  [ "$status" -eq 1 ]
  [[ "$output" == *"$TEST_TMPDIR/nope"* ]]
}

@test "preflight: present RESTIC_PASSWORD passes secrets check" {
  RESTIC_PASSWORD=test-only run "$SCRIPT" --dest "$DEST" --no-free-check --tool restic
  [ "$status" -eq 0 ]
}

@test "preflight: each borg passphrase variable borg documents is accepted" {
  # borg's general documentation lists BORG_PASSPHRASE, BORG_PASSCOMMAND and BORG_PASSPHRASE_FD.
  BORG_PASSPHRASE_FD=3 run "$SCRIPT" --dest "$DEST" --no-free-check --tool borg
  [ "$status" -eq 0 ]
  BORG_PASSCOMMAND='cat /x' run "$SCRIPT" --dest "$DEST" --no-free-check --tool borg
  [ "$status" -eq 0 ]
  run "$SCRIPT" --dest "$DEST" --no-free-check --tool borg
  [ "$status" -eq 1 ]
}

@test "preflight: a missing destination is a finding (exit 1) and is never created" {
  # An unmounted backup disk's mount point that was removed, or a typo: a preflight that
  # created it would report a healthy destination that the backup then fills on the wrong disk.
  run "$SCRIPT" --dest "$TEST_TMPDIR/does-not-exist" --json-report="$TEST_TMPDIR/r.json"
  [ "$status" -eq 1 ]
  [[ "$output" == *"does not exist"* ]]
  [[ "$output" != *"PREFLIGHT OK"* ]]
  [ ! -e "$TEST_TMPDIR/does-not-exist" ]
  [[ "$(_report)" == *'"status": "failure"'* ]]
  [[ "$(_report)" == *'"check_writable": 0'* ]]
  # A dry run reads the same and creates nothing either.
  run "$SCRIPT" --dest "$TEST_TMPDIR/does-not-exist" --no-free-check --dry-run
  [ "$status" -eq 1 ]
  [ ! -e "$TEST_TMPDIR/does-not-exist" ]
}

@test "preflight: --marker NAME missing from the destination is a finding (exit 1)" {
  # The mount point of an unmounted disk exists and is writable on the root file system; a file
  # kept on the disk itself tells the two apart.
  run "$SCRIPT" --dest "$DEST" --marker .backup-disk --json-report="$TEST_TMPDIR/r.json"
  [ "$status" -eq 1 ]
  [[ "$output" == *".backup-disk"* ]]
  [[ "$(_report)" == *'"check_marker": 0'* ]]
  : >"$DEST/.backup-disk"
  run "$SCRIPT" --dest "$DEST" --marker .backup-disk --json-report="$TEST_TMPDIR/r.json"
  [ "$status" -eq 0 ]
  [[ "$(_report)" == *'"check_marker": 1'* ]]
  run "$SCRIPT" --dest "$DEST" --marker sub/.backup-disk
  [ "$status" -eq 2 ]
  run "$SCRIPT" --dest "s3:bucket" --marker .backup-disk
  [ "$status" -eq 2 ]
}

@test "preflight: --min-free below available free space passes" {
  run "$SCRIPT" --dest "$DEST" --min-free 1k
  [ "$status" -eq 0 ]
}

@test "preflight: --min-free above available free space is a finding (exit 1)" {
  run "$SCRIPT" --dest "$DEST" --min-free 999999T
  [ "$status" -eq 1 ]
  [[ "$output" == *"insufficient free space"* ]]
}

@test "preflight: a df that fails is status 2, not a pass or a warning" {
  stand_in df 'echo "df: cannot read" >&2; exit 1'
  run "$SCRIPT" --dest "$DEST" --min-free 1k
  [ "$status" -eq 2 ]
  stand_in df 'printf "Filesystem 1024-blocks Used Available Capacity Mounted on\nx 1 1 n/a 1%% /\n"'
  run "$SCRIPT" --dest "$DEST" --min-free 1k
  [ "$status" -eq 2 ]
}

@test "preflight: free space is read past a file system name holding spaces" {
  # The reviewer's case: "10 MiB available ... PREFLIGHT OK" with 1 MiB free. POSIX df -P:
  # "%s %d %d %d %d%% %s\n", <file system name>, <total space>, <space used>, <space free>,
  # <percentage used>, <file system root>; awk's $4 was the used space here.
  stand_in df "printf 'Filesystem 1024-blocks Used Available Capacity Mounted on\n'
printf 'fs name 20480 10240 1024 91%% %s\n' \"$DEST\""
  run "$SCRIPT" --dest "$DEST" --min-free 5M
  [ "$status" -eq 1 ]
  [[ "$output" == *"have 1048576 bytes"* ]]
  [[ "$output" != *"PREFLIGHT OK"* ]]
}

@test "preflight: free space is read before a mount point holding spaces" {
  stand_in df "printf 'Filesystem 1024-blocks Used Available Capacity Mounted on\n'
printf '/dev/x 20480 10240 1024 91%% /mnt/backup disk 2\n'"
  run "$SCRIPT" --dest "$DEST" --min-free 5M
  [ "$status" -eq 1 ]
  [[ "$output" == *"have 1048576 bytes"* ]]
}

@test "preflight: a df that exits 0 printing nothing is status 2" {
  stand_in df 'exit 0'
  run "$SCRIPT" --dest "$DEST" --min-free 1k
  [ "$status" -eq 2 ]
  [[ "$output" != *"PREFLIGHT OK"* ]]
}

@test "preflight: a mktemp that exits 0 printing no probe file is status 2, not writable" {
  stand_in mktemp 'exit 0'
  run "$SCRIPT" --dest "$DEST" --no-free-check
  [ "$status" -eq 2 ]
  [[ "$output" != *"destination is writable"* ]]
}

@test "preflight: a restic lock listing that is not lock IDs is status 2, not locks" {
  # `restic list` prints one full ID a line (measured, restic 0.16.4: 64 hex digits).
  stand_in restic 'printf "Fatal: something odd\n"'
  RESTIC_PASSWORD=x run "$SCRIPT" --dest "$DEST" --no-free-check --tool restic \
    --repo "$TEST_TMPDIR/repo"
  [ "$status" -eq 2 ]
  [[ "$output" == *"something odd"* ]]
}

@test "preflight: an invalid --min-free is a usage error, not a skipped check" {
  run "$SCRIPT" --dest "$DEST" --min-free 5GB
  [ "$status" -eq 2 ]
  [[ "$output" == *"invalid size: 5GB"* ]]
  [[ "$output" != *"PREFLIGHT OK"* ]]
}

@test "preflight: an unknown --tool is a usage error (exit 2)" {
  run "$SCRIPT" --dest "$DEST" --no-free-check --tool kopia
  [ "$status" -eq 2 ]
  [[ "$output" == *"kopia"* ]]
}

@test "preflight: a lock check whose tool is missing is status 2" {
  # A PATH holding only the tools the script itself needs, and no restic.
  system_path env tr awk df wc
  RESTIC_PASSWORD=x PATH="$TEST_TMPDIR/sys" run "$SCRIPT" --dest "$DEST" --no-free-check \
    --tool restic --repo "$TEST_TMPDIR/repo"
  [ "$status" -eq 2 ]
  [[ "$output" == *"PREFLIGHT FAILED"* ]]
}

@test "preflight: restic lock listing that fails is status 2" {
  stand_in restic 'exit 1'
  RESTIC_PASSWORD=x run "$SCRIPT" --dest "$DEST" --no-free-check --tool restic \
    --repo "$TEST_TMPDIR/repo"
  [ "$status" -eq 2 ]
}

@test "preflight: a locked restic repository is a finding (exit 1)" {
  stand_in restic 'printf "2d980c1e5e082a8fc0747cd5bf3194a8de18d8104b5c97a8c0413eff1ea68fff\n"'
  RESTIC_PASSWORD=x run "$SCRIPT" --dest "$DEST" --no-free-check --tool restic \
    --repo "$TEST_TMPDIR/repo"
  [ "$status" -eq 1 ]
  [[ "$output" == *"1 active lock"* ]]
  # The listing must not take a lock of its own.
  grep -qx -- '--no-lock' "$TEST_TMPDIR/restic.argv"
  stand_in restic 'exit 0'
  RESTIC_PASSWORD=x run "$SCRIPT" --dest "$DEST" --no-free-check --tool restic \
    --repo "$TEST_TMPDIR/repo"
  [ "$status" -eq 0 ]
}

@test "preflight: a borg repository whose lock cannot be taken is a finding (exit 1)" {
  # borg's documentation of with-lock: it runs the command while locking the repository and
  # returns "the user command's return code as Borg's return code".
  stand_in borg 'exit 2'
  BORG_PASSPHRASE=x run "$SCRIPT" --dest "$DEST" --no-free-check --tool borg \
    --repo "$TEST_TMPDIR/repo"
  [ "$status" -eq 1 ]
  [[ "$(cat "$TEST_TMPDIR/borg.argv")" == *$'with-lock\n'*$'\ntrue'* ]]
  stand_in borg 'exit 0'
  BORG_PASSPHRASE=x run "$SCRIPT" --dest "$DEST" --no-free-check --tool borg \
    --repo "$TEST_TMPDIR/repo"
  [ "$status" -eq 0 ]
}

@test "preflight: a destination that refuses a probe file is a finding (exit 1)" {
  stand_in mktemp 'exit 1'
  run "$SCRIPT" --dest "$DEST" --no-free-check
  [ "$status" -eq 1 ]
  [[ "$output" == *"not writable"* ]]
}

@test "preflight: a remote destination is reported as not checked, never as writable" {
  run "$SCRIPT" --dest "s3:bucket" --json-report="$TEST_TMPDIR/r.json"
  [ "$status" -eq 0 ]
  [[ "$(_report)" == *'"check_writable": -1'* ]]
}

# A host, user or remote name the tools hand to ssh must not read as an option (remote_refusal,
# lib/bash/targets.sh).

@test "preflight: a --dest or --repo whose host begins with a dash is refused before any check" {
  stand_in restic 'exit 0'
  RESTIC_PASSWORD=x run "$SCRIPT" --dest "$DEST" --no-free-check --tool restic \
    --repo 'sftp:-oProxyCommand=touch MARKER:/repo'
  [ "$status" -eq 2 ]
  [[ "$output" == *'begins with "-"'* ]]
  [ ! -e "$TEST_TMPDIR/restic.argv" ]
  run "$SCRIPT" --dest '-oProxyCommand=x:/y' --no-free-check
  [ "$status" -eq 2 ]
  [[ "$output" == *'begins with "-"'* ]]
}

@test "preflight: a local --dest with a colon after a slash gets the local checks" {
  run "$SCRIPT" --dest "$TEST_TMPDIR/missing:disk" --no-free-check
  [ "$status" -eq 1 ]
  [[ "$output" == *"destination does not exist"* ]]
}
