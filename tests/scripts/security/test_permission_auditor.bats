#!/usr/bin/env bats
# shellcheck disable=SC2034

load '../../_helpers.bash'

setup() {
  utilifex_test_setup
  UTILIFEX_LOG_LEVEL=INFO
  export UTILIFEX_LOG_LEVEL
  SCRIPT="$UTILIFEX_REPO_ROOT/scripts/security/permission-auditor.sh"
  mkdir -p "$TEST_TMPDIR/tree"
}

teardown() { utilifex_test_teardown; }

report() { cat "$TEST_TMPDIR/r.json"; }

@test "permission-auditor: --help mentions classes (control)" {
  run "$SCRIPT" --help
  [ "$status" -eq 0 ]
  [[ "$output" == *"world-writable"* ]]
  [[ "$output" == *"suid"* ]] || [[ "$output" == *"SUID"* ]]
}

@test "permission-auditor: missing path errors (control)" {
  run "$SCRIPT"
  [ "$status" -eq 2 ]
}

@test "permission-auditor: an option given without its value exits 2 with a message" {
  run "$SCRIPT" --path
  [ "$status" -eq 2 ]
  [[ "$output" == *"--path requires a value"* ]]
}

@test "permission-auditor: a depth or cap that is not a whole number exits 2" {
  run "$SCRIPT" --path "$TEST_TMPDIR/tree" --max-depth x
  [ "$status" -eq 2 ]
  [[ "$output" == *"--max-depth"* ]]
  run "$SCRIPT" --path "$TEST_TMPDIR/tree" --max-findings -3
  [ "$status" -eq 2 ]
  [[ "$output" == *"--max-findings"* ]]
}

@test "permission-auditor: clean tree exits 0 (control)" {
  touch "$TEST_TMPDIR/tree/normal.txt"
  chmod 0644 "$TEST_TMPDIR/tree/normal.txt"
  run "$SCRIPT" --path "$TEST_TMPDIR/tree" --json-report="$TEST_TMPDIR/r.json"
  [ "$status" -eq 0 ]
  [[ "$(report)" == *'"world_writable": 0'* ]]
  [[ "$(report)" == *'"suid_outside_trusted": 0'* ]]
}

@test "permission-auditor: world-writable file is flagged (control)" {
  touch "$TEST_TMPDIR/tree/world.txt"
  chmod 0666 "$TEST_TMPDIR/tree/world.txt"
  run "$SCRIPT" --path "$TEST_TMPDIR/tree" --json-report="$TEST_TMPDIR/r.json"
  [ "$status" -eq 1 ]
  [[ "$(report)" == *'"world_writable": 1'* ]]
}

@test "permission-auditor: suid file outside trusted prefix is flagged (control)" {
  touch "$TEST_TMPDIR/tree/suid_prog"
  chmod u+s "$TEST_TMPDIR/tree/suid_prog"
  run "$SCRIPT" --path "$TEST_TMPDIR/tree" --json-report="$TEST_TMPDIR/r.json"
  [ "$status" -eq 1 ]
  [[ "$(report)" == *'"suid_outside_trusted": 1'* ]]
}

@test "permission-auditor: dry-run reports without scanning (control)" {
  run "$SCRIPT" --path "$TEST_TMPDIR/tree" --dry-run --json-report="$TEST_TMPDIR/r.json"
  [ "$status" -eq 0 ]
  [[ "$(report)" == *'"status": "dry-run"'* ]]
}

@test "permission-auditor: a trusted prefix matches whole directories only (control)" {
  # A find that reports two suid files, NUL-terminated: one under /usr, one under /usrlocal.
  local real
  real="$(command -v find)"
  stand_in find "case \"\$*\" in *u+s*) printf '%s\\0' /usr/bin/sudo /usrlocal/evil; exit 0 ;; esac
exec $real \"\$@\""
  PATH="$TEST_TMPDIR/bin:$PATH" run "$SCRIPT" --path "$TEST_TMPDIR/tree" \
    --json-report="$TEST_TMPDIR/r.json"
  [ "$status" -eq 1 ]
  [[ "$(report)" == *'"suid_outside_trusted": 1'* ]]
  [[ "$(report)" == *"/usrlocal/evil"* ]]
}

@test "permission-auditor: a directory find could not read is exit 2, after the rest is reported" {
  # find(1): "find exits with status 0 if all files are processed successfully, greater than
  # 0 if errors occur." A stand-in adds the error a mode-000 directory gives a non-root user.
  touch "$TEST_TMPDIR/tree/world.txt"
  chmod 0666 "$TEST_TMPDIR/tree/world.txt"
  local real
  real="$(command -v find)"
  stand_in find "$real \"\$@\"
echo \"find: '$TEST_TMPDIR/tree/locked': Permission denied\" >&2
exit 1"
  PATH="$TEST_TMPDIR/bin:$PATH" run "$SCRIPT" --path "$TEST_TMPDIR/tree" \
    --json-report="$TEST_TMPDIR/r.json"
  [ "$status" -eq 2 ]
  [[ "$output" == *"WORLD-WRITABLE $TEST_TMPDIR/tree/world.txt"* ]]
  [[ "$(report)" == *"tree/locked': Permission denied"* ]]
  [[ "$(report)" == *'"world_writable": 1'* ]]
}

@test "permission-auditor: a file owned by a removed user is a finding and exits 1, as the help says" {
  # A find that answers the ownership pass with one file, NUL-terminated.
  local real
  real="$(command -v find)"
  stand_in find "case \"\$*\" in *-nouser*) printf '%s\\0' '$TEST_TMPDIR/tree/left-behind'; exit 0 ;; esac
exec $real \"\$@\""
  PATH="$TEST_TMPDIR/bin:$PATH" run "$SCRIPT" --path "$TEST_TMPDIR/tree" \
    --json-report="$TEST_TMPDIR/r.json"
  [ "$status" -eq 1 ]
  [[ "$(report)" == *'"orphan_owner": 1'* ]]
  [[ "$(report)" == *'"errors": ["orphaned owner: '* ]]
}

@test "permission-auditor: a file name with a newline is one finding, named whole" {
  touch "$TEST_TMPDIR/tree/two"$'\n'"lines"
  chmod 0666 "$TEST_TMPDIR/tree/two"$'\n'"lines"
  run "$SCRIPT" --path "$TEST_TMPDIR/tree" --json-report="$TEST_TMPDIR/r.json"
  [ "$status" -eq 1 ]
  [[ "$(report)" == *'"world_writable": 1'* ]]
  [[ "$(report)" == *'two\nlines'* ]]
}

@test "permission-auditor: a --path that looks like a find expression is walked, never run" {
  # A directory named -delete in the working directory: given to find as is, it is the
  # -delete action applied to ".".
  mkdir -p ./-delete
  touch keep.txt ./-delete/inside.txt
  run "$SCRIPT" --path -delete
  [ "$status" -eq 0 ]
  [ -e keep.txt ]
  [ -e ./-delete/inside.txt ]
}

@test "permission-auditor: --max-findings caps the list, not the count" {
  local i
  for i in 1 2 3; do
    touch "$TEST_TMPDIR/tree/w$i"
    chmod 0666 "$TEST_TMPDIR/tree/w$i"
  done
  run "$SCRIPT" --path "$TEST_TMPDIR/tree" --max-findings 1 --json-report="$TEST_TMPDIR/r.json"
  [ "$status" -eq 1 ]
  [[ "$(report)" == *'"world_writable": 3'* ]]
  [[ "$output" == *"2 more world-writable"* ]]
}

# A sort that exits 0 printing nothing would make the tree read as empty and the run report
# "0 finding(s)" with exit 0. collect_files (lib/bash/files.sh) holds sort's output to what find
# listed, so the scan that did not run is a failure, exit 2 (docs/style.md: no "0 findings" from
# a scan that did not run).

@test "permission-auditor: a sort that prints nothing ends the run with 2, never 0 findings" {
  touch "$TEST_TMPDIR/tree/world.txt"
  chmod 0666 "$TEST_TMPDIR/tree/world.txt"
  stand_in sort 'exit 0'
  PATH="$TEST_TMPDIR/bin:$PATH" run "$SCRIPT" --path "$TEST_TMPDIR/tree" \
    --json-report="$TEST_TMPDIR/r.json"
  [ "$status" -eq 2 ]
  [[ "$output" == *"sort printed 0 of the"* ]]
  [[ "$output" != *"0 finding(s)"* ]]
  [ "$(jq -r .status "$TEST_TMPDIR/r.json")" = failure ]
}
