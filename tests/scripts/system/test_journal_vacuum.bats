#!/usr/bin/env bats
# shellcheck disable=SC2034
# Tests for scripts/system/journal-vacuum.sh, with stand-ins for journalctl and df first on
# PATH. What the stand-ins follow:
# - journalctl(1), --disk-usage: "Shows the current disk usage of all journal files." Its
#   line reads "Archived and active journals take up 3.9G in the file system." (probed,
#   systemd 255); an empty store reads "take up 0B".
# - journalctl --directory=/nonexistent --disk-usage prints "Failed to open
#   /nonexistent-dir: No such file or directory" and exits 1 (probed).
# - journalctl(1), EXIT STATUS: "On success, 0 is returned; otherwise, a non-zero failure
#   code is returned."
# - journalctl(1): "--vacuum-size=, --vacuum-time= and --vacuum-files= may be combined in a
#   single invocation", and "Specifying any of these three parameters as zero is equivalent
#   to not enforcing the specific limit".

load '../../_helpers.bash'

setup() {
  utilifex_test_setup
  SCRIPT="$UTILIFEX_REPO_ROOT/scripts/system/journal-vacuum.sh"
  mkdir -p "$TEST_TMPDIR/bin" "$TEST_TMPDIR/journal"
  export CALLS="$TEST_TMPDIR/journalctl.calls" DU_COUNT="$TEST_TMPDIR/du.count"
  stub_journalctl
  stub_df
}

teardown() { utilifex_test_teardown; }

# journalctl: --disk-usage answers DU_BEFORE on its first call and DU_AFTER on later ones,
# or fails with DU_RC; a vacuum fails with VACUUM_RC, or with VACUUM_DENIED set prints what
# systemd 255's journalctl printed when it could not delete a file, and exits 0 (probed: a
# copy of an archived journal in a directory without write permission, vacuumed with
# --directory: "Failed to delete archived journal PATH: Permission denied", then "Vacuuming
# done, freed 0B of archived journals from DIR.", status 0). Every argv is logged.
stub_journalctl() {
  stand_in journalctl "$(cat <<'STUB'
printf '%s\n' "$*" >> "$CALLS"
case " $* " in
  *" --disk-usage "*)
    if [[ ${DU_RC:-0} -ne 0 ]]; then
      echo "Failed to open /nonexistent-dir: No such file or directory" >&2
      exit "$DU_RC"
    fi
    n=$(($(cat "$DU_COUNT" 2>/dev/null || echo 0) + 1))
    echo "$n" > "$DU_COUNT"
    size="${DU_BEFORE:-2.0M}"
    [[ $n -eq 1 ]] || size="${DU_AFTER:-1.0M}"
    echo "Archived and active journals take up $size in the file system."
    ;;
  *" --vacuum-"*)
    if [[ -n ${VACUUM_DENIED:-} ]]; then
      echo "Failed to delete archived journal /var/log/journal/m/system@a.journal: Permission denied" >&2
      echo "Vacuuming done, freed 0B of archived journals from /var/log/journal." >&2
      exit 0
    fi
    echo "Vacuuming done, freed 1.0M of archived journals from /var/log/journal." >&2
    if [[ ${VACUUM_RC:-0} -ne 0 ]]; then
      echo "Failed to vacuum: Permission denied" >&2
      exit "$VACUUM_RC"
    fi
    ;;
esac
STUB
  )"
}

# df -P: DF_AVAIL_KB kilobytes available, or a failure with DF_RC.
stub_df() {
  stand_in df "$(cat <<'STUB'
[ "${DF_RC:-0}" -eq 0 ] || { echo "df: cannot read" >&2; exit "$DF_RC"; }
printf 'Filesystem     1024-blocks    Used Available Capacity Mounted on\n'
printf '/dev/sda1        100000000 1000000 %s       1%% /\n' "${DF_AVAIL_KB:-50000000}"
STUB
  )"
  PATH="$TEST_TMPDIR/bin:$PATH"
}

@test "journal-vacuum: --help mentions key flags" {
  run "$SCRIPT" --help
  [ "$status" -eq 0 ]
  [[ "$output" == *"--keep-time"* ]]
  [[ "$output" == *"--keep-size"* ]]
  [[ "$output" == *"--apply"* ]]
}

@test "journal-vacuum: missing both --keep-time and --keep-size errors" {
  run "$SCRIPT"
  [ "$status" -eq 2 ]
}

@test "journal-vacuum: --keep-time without a value is a usage error naming it" {
  run "$SCRIPT" --keep-time
  [ "$status" -eq 2 ]
  assert_contains "$output" "--keep-time requires a value"
}

@test "journal-vacuum: an empty --keep-size is a usage error, not a silent no-op" {
  run "$SCRIPT" --keep-time 30d --keep-size=
  [ "$status" -eq 2 ]
}

@test "journal-vacuum: a --keep-size of 0, which journalctl reads as no limit, is refused" {
  linux_only
  run "$SCRIPT" --keep-size 0 --journal-dir "$TEST_TMPDIR/journal"
  [ "$status" -eq 2 ]
  [ ! -e "$CALLS" ]
}

# Against the old script this ran the command: bash evaluates an array subscript, and the
# command substitution in it, when a variable name is compared in (( )).
@test "journal-vacuum: a --refuse-below-free-mb that is not a whole number is refused before arithmetic" {
  linux_only
  run "$SCRIPT" --keep-time 30d --journal-dir "$TEST_TMPDIR/journal" \
    --refuse-below-free-mb "DRY_RUN[\$(touch $TEST_TMPDIR/ran)]"
  [ "$status" -eq 2 ]
  [[ "$output" == *"--refuse-below-free-mb must be a whole number"* ]]
  [ ! -e "$TEST_TMPDIR/ran" ]
}

@test "journal-vacuum: a --journal-dir that does not exist is refused" {
  linux_only
  run "$SCRIPT" --keep-time 30d --journal-dir "$TEST_TMPDIR/none"
  [ "$status" -eq 2 ]
}

@test "journal-vacuum: a missing journalctl exits 2" {
  linux_only
  # PATH holds the tools the script runs, without journalctl.
  system_path awk tr df
  PATH="$TEST_TMPDIR/sys" run "$SCRIPT" --keep-time 30d --apply --journal-dir "$TEST_TMPDIR/journal" \
    --json-report="$TEST_TMPDIR/r.json"
  [ "$status" -eq 2 ]
  assert_contains "$(cat "$TEST_TMPDIR/r.json")" "journalctl"
}

@test "journal-vacuum: one journalctl call vacuums by time and size and reports bytes freed" {
  linux_only
  run "$SCRIPT" --keep-time 30d --keep-size 500M --apply \
    --journal-dir "$TEST_TMPDIR/journal" --json-report="$TEST_TMPDIR/r.json"
  [ "$status" -eq 0 ]
  assert_contains "$(cat "$CALLS")" "--directory=$TEST_TMPDIR/journal --vacuum-time=30d --vacuum-size=500M"
  report="$(cat "$TEST_TMPDIR/r.json")"
  [[ $report == *'"bytes_before": 2097152,'* ]]
  [[ $report == *'"bytes_after": 1048576,'* ]]
  [[ $report == *'"bytes_freed": 1048576'* ]]
}

@test "journal-vacuum: disk usage in petabytes and in bytes is read in full" {
  linux_only
  DU_BEFORE=1.0P DU_AFTER=512B run "$SCRIPT" --keep-time 30d --apply \
    --journal-dir "$TEST_TMPDIR/journal" --json-report="$TEST_TMPDIR/r.json"
  [ "$status" -eq 0 ]
  report="$(cat "$TEST_TMPDIR/r.json")"
  [[ $report == *'"bytes_before": 1125899906842624,'* ]]
  [[ $report == *'"bytes_after": 512,'* ]]
}

@test "journal-vacuum: a failing vacuum exits 2 and reports journalctl's message" {
  linux_only
  VACUUM_RC=1 run "$SCRIPT" --keep-time 30d --apply --journal-dir "$TEST_TMPDIR/journal" \
    --json-report="$TEST_TMPDIR/r.json"
  [ "$status" -eq 2 ]
  assert_contains "$(cat "$TEST_TMPDIR/r.json")" "Failed to vacuum: Permission denied"
}

@test "journal-vacuum: a --disk-usage that fails exits 2 with a report" {
  linux_only
  DU_RC=1 run "$SCRIPT" --keep-time 30d --journal-dir "$TEST_TMPDIR/journal" \
    --json-report="$TEST_TMPDIR/r.json"
  [ "$status" -eq 2 ]
  report="$(cat "$TEST_TMPDIR/r.json")"
  [[ $report == *'"status": "failure"'* ]]
  assert_contains "$report" "No such file or directory"
}

@test "journal-vacuum: a --disk-usage line that cannot be parsed exits 2" {
  linux_only
  DU_BEFORE="lots" run "$SCRIPT" --keep-time 30d --journal-dir "$TEST_TMPDIR/journal"
  [ "$status" -eq 2 ]
}

# The guard is deliberate: a partition this nearly full is looked into before anything is deleted,
# since the journal may record what filled it. It stops the vacuum; it never deletes to make room.
@test "journal-vacuum: does not vacuum a partition with less free space than --refuse-below-free-mb" {
  linux_only
  DF_AVAIL_KB=102400 run "$SCRIPT" --keep-time 30d --apply --refuse-below-free-mb 200 \
    --journal-dir "$TEST_TMPDIR/journal" --json-report="$TEST_TMPDIR/r.json"
  [ "$status" -eq 2 ]
  assert_contains "$(cat "$TEST_TMPDIR/r.json")" "not vacuuming: 100 MB free"
  assert_contains "$(cat "$TEST_TMPDIR/r.json")" "below --refuse-below-free-mb 200"
  [[ "$(cat "$CALLS")" != *"--vacuum-"* ]]
}

@test "journal-vacuum: its help says the free-space option stops the vacuum, and why" {
  run "$SCRIPT" --help
  [ "$status" -eq 0 ]
  [[ "$output" == *"--refuse-below-free-mb MB"* ]]
  [[ "$output" == *"Do not vacuum when the journal's partition has less"* ]]
  [[ "$output" == *"never a target the vacuum deletes to reach"* ]]
}

@test "journal-vacuum: free space that cannot be read is reported as such, not as 0 MB" {
  linux_only
  DF_RC=1 run "$SCRIPT" --keep-time 30d --journal-dir "$TEST_TMPDIR/journal" \
    --json-report="$TEST_TMPDIR/r.json"
  [ "$status" -eq 2 ]
  report="$(cat "$TEST_TMPDIR/r.json")"
  assert_contains "$report" "could not read the free space"
  [[ $report != *"not vacuuming"* ]]
}

# Control: the old script passed this too. It guards the default against gaining a
# --directory that would point journalctl away from its own journal paths.
@test "journal-vacuum: without --journal-dir journalctl keeps its default journal paths" {
  linux_only
  # --refuse-below-free-mb 0 turns the free-space check off, so no journal directory is looked up.
  run "$SCRIPT" --keep-time 30d --apply --refuse-below-free-mb 0
  [ "$status" -eq 0 ]
  assert_contains "$(cat "$CALLS")" "--vacuum-time=30d"
  [[ "$(cat "$CALLS")" != *"--directory"* ]]
}

@test "journal-vacuum: a dry run names the --journal-dir directory in the command it shows" {
  linux_only
  run "$SCRIPT" --keep-time 30d --refuse-below-free-mb 0 --journal-dir "$TEST_TMPDIR/journal" \
    --log-level INFO --json-report="$TEST_TMPDIR/r.json"
  [ "$status" -eq 0 ]
  assert_contains "$output" "would run 'journalctl --directory=$TEST_TMPDIR/journal --vacuum-time=30d'"
  [[ "$(cat "$CALLS")" != *"--vacuum"* ]]
  [[ "$(cat "$TEST_TMPDIR/r.json")" == *'"status": "dry-run"'* ]]
}

@test "journal-vacuum: a failing run leaves no temporary file behind" {
  linux_only
  export TMPDIR="$TEST_TMPDIR/tmp"
  mkdir -p "$TMPDIR"
  DU_RC=1 run "$SCRIPT" --keep-time 30d --journal-dir "$TEST_TMPDIR/journal"
  [ "$status" -eq 2 ]
  [ -z "$(ls -A "$TMPDIR")" ]
}

@test "journal-vacuum: a vacuum that could not delete a file is exit 2, though journalctl exits 0" {
  linux_only
  DU_BEFORE=2.0M DU_AFTER=2.0M VACUUM_DENIED=1 run "$SCRIPT" --keep-size 1M --apply \
    --journal-dir "$TEST_TMPDIR/journal" --json-report="$TEST_TMPDIR/r.json"
  [ "$status" -eq 2 ]
  assert_contains "$output" "could not delete 1 file(s)"
  assert_contains "$(cat "$TEST_TMPDIR/r.json")" "Failed to delete archived journal /var/log/journal/m/system@a.journal: Permission denied"
  assert_contains "$(cat "$TEST_TMPDIR/r.json")" '"status": "failure"'
  assert_contains "$(cat "$TEST_TMPDIR/r.json")" '"bytes_freed": 0'
}

@test "journal-vacuum: a dry run changes nothing in the journal directory" {
  linux_only
  mkdir -p "$TEST_TMPDIR/journal/machine"
  printf 'x' >"$TEST_TMPDIR/journal/machine/system.journal"
  local before
  before="$(tree_snapshot "$TEST_TMPDIR/journal")"
  run "$SCRIPT" --keep-time 30d --refuse-below-free-mb 0 --journal-dir "$TEST_TMPDIR/journal" --dry-run
  [ "$status" -eq 0 ]
  assert_equal "$(tree_snapshot "$TEST_TMPDIR/journal")" "$before"
  [[ "$(cat "$CALLS")" != *"--vacuum"* ]]
}

# journalctl (systemd 255) parses each of these as a limit of 0 and vacuums nothing: run
# against an empty --directory, "--vacuum-size= 0", "--vacuum-size=0 M", "--vacuum-time= 0" and
# "--vacuum-time=0d 0h" exit 0 without "Vacuuming done", where "--vacuum-time=0d 1h" prints it.
# A value with no digit other than 0 is refused, whatever space or units surround it.
@test "journal-vacuum: a limit of 0 written with spaces or several units is refused" {
  linux_only
  local value option
  for option in --keep-size --keep-time; do
    for value in ' 0' '0 ' '0 M' '00.0 G' '0d 0h' ' 0s 0min '; do
      run "$SCRIPT" "$option" "$value" --journal-dir "$TEST_TMPDIR/journal"
      [ "$status" -eq 2 ]
      [[ $output == *"limit of 0"* ]]
      [ ! -e "$CALLS" ]
    done
  done
}

@test "journal-vacuum: a limit is passed to journalctl without the spaces around it" {
  linux_only
  run "$SCRIPT" --keep-time ' 7d ' --keep-size ' 500M' --apply \
    --journal-dir "$TEST_TMPDIR/journal"
  [ "$status" -eq 0 ]
  assert_contains "$(cat "$CALLS")" "--vacuum-time=7d --vacuum-size=500M"
}
