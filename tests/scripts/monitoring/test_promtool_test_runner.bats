#!/usr/bin/env bats
# shellcheck disable=SC2034
# Smoke tests for scripts/monitoring/promtool-test-runner.sh.

load '../../_helpers.bash'

# promtool_standin EXIT [OUTPUT]: a `promtool` first on PATH that appends each argument
# it gets, NUL-terminated, to $TEST_TMPDIR/promtool.args, prints OUTPUT and exits EXIT.
promtool_standin() {
  stand_in promtool "$(
    printf 'printf "%%s\\0" "$@" >> %q\n' "$TEST_TMPDIR/promtool.args"
    printf 'printf "%%b" %q\n' "${2:-SUCCESS\\n}"
    printf 'exit %d\n' "$1"
  )"
  PATH="$TEST_TMPDIR/bin:$PATH"
}

junit_attr() {
  python3 -c 'import sys, xml.dom.minidom
doc = xml.dom.minidom.parse(sys.argv[1])
print(doc.getElementsByTagName(sys.argv[2])[0].getAttribute(sys.argv[3]), end="")' "$@"
}

setup() {
  utilifex_test_setup
  UTILIFEX_LOG_LEVEL=INFO
  export UTILIFEX_LOG_LEVEL
  SCRIPT="$UTILIFEX_REPO_ROOT/scripts/monitoring/promtool-test-runner.sh"
}

teardown() { utilifex_test_teardown; }

@test "promtool-test-runner: --help mentions key flags" {
  run "$SCRIPT" --help
  [ "$status" -eq 0 ]
  [[ "$output" == *"--path"* ]]
  [[ "$output" == *"--junit-out"* ]]
  [[ "$output" == *"--pattern"* ]]
}

@test "promtool-test-runner: nonexistent path exits 2" {
  run "$SCRIPT" --path /does/not/exist
  [ "$status" -eq 2 ]
}

@test "promtool-test-runner: no test file found exits 2, since nothing was checked" {
  mkdir "$TEST_TMPDIR/empty"
  run "$SCRIPT" --path "$TEST_TMPDIR/empty" \
    --json-report="$TEST_TMPDIR/r.json"
  [ "$status" -eq 2 ]
  report="$(cat "$TEST_TMPDIR/r.json")"
  [[ "$report" == *'"files_found": 0'* ]]
  [[ "$report" == *'"status": "failure"'* ]]
}

@test "promtool-test-runner: an option given without its value exits 2" {
  run "$SCRIPT" --path
  [ "$status" -eq 2 ]
  [[ "$output" == *"--path requires a value"* ]]
}

@test "promtool-test-runner: dry-run lists matching files" {
  cat > "$TEST_TMPDIR/example_test.yml" <<'EOF'
rule_files: []
tests: []
EOF
  cat > "$TEST_TMPDIR/another_test.yaml" <<'EOF'
rule_files: []
tests: []
EOF
  run "$SCRIPT" --path "$TEST_TMPDIR" --dry-run \
    --json-report="$TEST_TMPDIR/r.json"
  [ "$status" -eq 0 ]
  [[ "$(cat "$TEST_TMPDIR/r.json")" == *'"files_found": 2'* ]]
  [[ "$(cat "$TEST_TMPDIR/r.json")" == *'"status": "dry-run"'* ]]
}

@test "promtool-test-runner: --pattern overrides default glob" {
  cat > "$TEST_TMPDIR/spec.alerts.yml" <<'EOF'
rule_files: []
tests: []
EOF
  run "$SCRIPT" --path "$TEST_TMPDIR" --pattern '*.alerts.yml' \
    --dry-run --json-report="$TEST_TMPDIR/r.json"
  [ "$status" -eq 0 ]
  [[ "$(cat "$TEST_TMPDIR/r.json")" == *'"files_found": 1'* ]]
}

@test "promtool-test-runner: JUnit XML stays well formed when promtool prints ]]>" {
  mkdir -p "$TEST_TMPDIR/bin" "$TEST_TMPDIR/rules"
  stand_in promtool "$(cat <<'STUB'
echo 'FAILED: got [[x]]> want y'
exit 1
STUB
  )"
  : > "$TEST_TMPDIR/rules/bad_test.yml"
  PATH="$TEST_TMPDIR/bin:$PATH" run "$SCRIPT" --path "$TEST_TMPDIR/rules" \
    --junit-out "$TEST_TMPDIR/j.xml"
  [ "$status" -eq 1 ]
  run python3 -c 'import sys, xml.dom.minidom
doc = xml.dom.minidom.parse(sys.argv[1])
failure = doc.getElementsByTagName("failure")[0]
print("".join(node.data for node in failure.childNodes))' "$TEST_TMPDIR/j.xml"
  [ "$status" -eq 0 ]
  [[ "$output" == *"FAILED: got [[x]]> want y"* ]]
}

@test "promtool-test-runner: JUnit testcase names escape XML special characters" {
  mkdir -p "$TEST_TMPDIR/bin" "$TEST_TMPDIR/rules"
  stand_in promtool "$(printf 'echo SUCCESS\n')"
  : > "$TEST_TMPDIR/rules/a<b>\"c\"_test.yml"
  PATH="$TEST_TMPDIR/bin:$PATH" run "$SCRIPT" --path "$TEST_TMPDIR/rules" \
    --junit-out "$TEST_TMPDIR/j.xml"
  [ "$status" -eq 0 ]
  run python3 -c 'import sys, xml.dom.minidom
doc = xml.dom.minidom.parse(sys.argv[1])
print(doc.getElementsByTagName("testcase")[0].getAttribute("name"))' "$TEST_TMPDIR/j.xml"
  [ "$status" -eq 0 ]
  [ "$output" = "$TEST_TMPDIR/rules/a<b>\"c\"_test.yml" ]
}

@test "promtool-test-runner: passing tests exit 0 and are counted" {
  mkdir -p "$TEST_TMPDIR/rules"
  : > "$TEST_TMPDIR/rules/a_test.yml"
  : > "$TEST_TMPDIR/rules/b_test.yaml"
  promtool_standin 0
  run "$SCRIPT" --path "$TEST_TMPDIR/rules" --junit-out "$TEST_TMPDIR/j.xml" \
    --json-report="$TEST_TMPDIR/r.json"
  [ "$status" -eq 0 ]
  [[ "$(cat "$TEST_TMPDIR/r.json")" == *'"passed": 2'* ]]
  [ "$(junit_attr "$TEST_TMPDIR/j.xml" testsuite tests)" = "2" ]
  [ "$(junit_attr "$TEST_TMPDIR/j.xml" testsuite failures)" = "0" ]
}

@test "promtool-test-runner: a promtool status other than 0 or 1 exits 2" {
  mkdir -p "$TEST_TMPDIR/rules"
  : > "$TEST_TMPDIR/rules/a_test.yml"
  promtool_standin 2 'boom\n'
  run "$SCRIPT" --path "$TEST_TMPDIR/rules" --json-report="$TEST_TMPDIR/r.json"
  [ "$status" -eq 2 ]
  [[ "$(cat "$TEST_TMPDIR/r.json")" == *'"status": "failure"'* ]]
}

@test "promtool-test-runner: a path holding a newline reaches promtool whole" {
  mkdir -p "$TEST_TMPDIR/rules"
  : > "$TEST_TMPDIR/rules/a"$'\n'"b_test.yml"
  promtool_standin 0
  run "$SCRIPT" --path "$TEST_TMPDIR/rules" --junit-out "$TEST_TMPDIR/j.xml"
  [ "$status" -eq 0 ]
  mapfile -d '' args < "$TEST_TMPDIR/promtool.args"
  [ "${#args[@]}" -eq 3 ]
  [ "${args[2]}" = "$TEST_TMPDIR/rules/a"$'\n'"b_test.yml" ]
  [ "$(junit_attr "$TEST_TMPDIR/j.xml" testcase name)" = "$TEST_TMPDIR/rules/a"$'\n'"b_test.yml" ]
}

@test "promtool-test-runner: JUnit XML stays well formed when promtool prints control characters" {
  mkdir -p "$TEST_TMPDIR/rules"
  : > "$TEST_TMPDIR/rules/a_test.yml"
  promtool_standin 1 '\033[31mFAILED\033[0m\001\n'
  run "$SCRIPT" --path "$TEST_TMPDIR/rules" --junit-out "$TEST_TMPDIR/j.xml"
  [ "$status" -eq 1 ]
  run python3 -c 'import sys, xml.dom.minidom
doc = xml.dom.minidom.parse(sys.argv[1])
failure = doc.getElementsByTagName("failure")[0]
print("".join(node.data for node in failure.childNodes))' "$TEST_TMPDIR/j.xml"
  [ "$status" -eq 0 ]
  [[ "$output" == *"FAILED"* ]]
}

@test "promtool-test-runner: a --path starting with - is a directory, not a find option" {
  mkdir -p "$TEST_TMPDIR/-rules"
  : > "$TEST_TMPDIR/-rules/a_test.yml"
  promtool_standin 0
  cd "$TEST_TMPDIR"
  run "$SCRIPT" --path -rules --json-report="$TEST_TMPDIR/r.json"
  [ "$status" -eq 0 ]
  [[ "$(cat "$TEST_TMPDIR/r.json")" == *'"files_found": 1'* ]]
}

@test "promtool-test-runner: a directory find cannot read is reported, the rest run, exit 2" {
  mkdir -p "$TEST_TMPDIR/rules"
  : > "$TEST_TMPDIR/rules/a_test.yml"
  promtool_standin 0
  # A stand-in find that lists what the real one finds, then reports an unreadable
  # directory and exits 1, as find does: POSIX find exits >0 "if an error occurred".
  real_find="$(command -v find)"
  stand_in find "$(cat <<STUB
"$real_find" "\$@"
echo "find: '$TEST_TMPDIR/rules/locked': Permission denied" >&2
exit 1
STUB
  )"
  run "$SCRIPT" --path "$TEST_TMPDIR/rules" --json-report="$TEST_TMPDIR/r.json"
  [ "$status" -eq 2 ]
  report="$(cat "$TEST_TMPDIR/r.json")"
  [[ "$report" == *'"passed": 1'* ]]
  [[ "$report" == *"Permission denied"* ]]
}

@test "promtool-test-runner: a JUnit report that cannot be written exits 2" {
  mkdir -p "$TEST_TMPDIR/rules"
  : > "$TEST_TMPDIR/rules/a_test.yml"
  : > "$TEST_TMPDIR/blocker"
  promtool_standin 0
  run "$SCRIPT" --path "$TEST_TMPDIR/rules" --junit-out "$TEST_TMPDIR/blocker/j.xml"
  [ "$status" -eq 2 ]
}

@test "promtool-test-runner: a --junit-out it could not write is refused before any test runs" {
  promtool_standin 0
  mkdir -p "$TEST_TMPDIR/rules" "$TEST_TMPDIR/junit.xml"
  printf 'x\n' >"$TEST_TMPDIR/rules/a_test.yml"
  run "$SCRIPT" --path "$TEST_TMPDIR/rules" --pattern '*_test.yml' --junit-out "$TEST_TMPDIR/junit.xml"
  [ "$status" -eq 2 ]
  [[ "$output" == *"$TEST_TMPDIR/junit.xml"* ]]
  [ ! -e "$TEST_TMPDIR/promtool.args" ]
}
