#!/usr/bin/env bats
# shellcheck disable=SC2034
# Tests for scripts/text-processing/config-validator.sh.
#
# Stand-ins first on PATH, and what they follow:
# - xmllint, DIAGNOSTICS (https://gnome.pages.gitlab.gnome.org/libxml2/xmllint.html): "1:
#   Unclassified", "2: Error in DTD", "3: Validation error", "4: Document isn't
#   well-formed or couldn't be read", "5: Error in schema compilation", ... "9: Out of memory
#   error".
# - mikefarah/yq accepts a duplicate mapping key without a word (mikefarah/yq#2228, open), so
#   the script does not use it; a yq on PATH is a stand-in that must never run.
# - find: GNU find writes "find: 'DIR': Permission denied" for a directory it cannot read,
#   carries on and exits 1.
#
# JSON, YAML and TOML are read by src/utilifex/config_check.py under the clone's interpreter,
# .venv/bin/python, as bin/install.sh runs a Python script: the lock gives it PyYAML. A test of
# what happens without that interpreter or its library builds a clone (fake_clone) whose lib/bash
# and src are this one's and whose .venv/bin/python is a stand-in, and points the script at it
# through UTILIFEX_LIB_BASH.

load '../../_helpers.bash'

setup() {
  utilifex_test_setup
  SCRIPT="$UTILIFEX_REPO_ROOT/scripts/text-processing/config-validator.sh"
  TREE="$TEST_TMPDIR/tree"
  mkdir -p "$TREE" "$TEST_TMPDIR/py"
}

teardown() { utilifex_test_teardown; }

# The tools the script runs, and no yq, xmllint or python3, in $TEST_TMPDIR/sys (system_path).
bin_without_validators() {
  system_path find sort tr cut
}

# fake_clone [BODY]: $TEST_TMPDIR/clone, whose lib/bash and src are this clone's and whose
# interpreter, .venv/bin/python, runs BODY; with no BODY it has no .venv at all.
fake_clone() {
  CLONE="$TEST_TMPDIR/clone"
  mkdir -p "$CLONE/lib"
  ln -s "$UTILIFEX_REPO_ROOT/lib/bash" "$CLONE/lib/bash"
  ln -s "$UTILIFEX_REPO_ROOT/src" "$CLONE/src"
  [[ -n ${1:-} ]] || return 0
  mkdir -p "$CLONE/.venv/bin"
  printf '#!%s\n%s\n' "$BASH" "$1" >"$CLONE/.venv/bin/python"
  chmod +x "$CLONE/.venv/bin/python"
}

# run_in_clone: run_tree with the script finding its library, and so its clone, in fake_clone's.
run_in_clone() {
  UTILIFEX_LIB_BASH="$CLONE/lib/bash" run_tree
}

run_tree() {
  PATH="$TEST_TMPDIR/bin:$TEST_TMPDIR/sys" PYTHONPATH="$TEST_TMPDIR/py" run "$SCRIPT" --path "$TREE" \
    --json-report="$TEST_TMPDIR/r.json"
}

report() {
  cat "$TEST_TMPDIR/r.json"
}

@test "config-validator: --help mentions formats" {
  # Control: the old script passed this too.
  run "$SCRIPT" --help
  [ "$status" -eq 0 ]
  [[ "$output" == *"--path"* ]]
  [[ "$output" == *"JSON"* ]]
}

@test "config-validator: --path without a value is a usage error naming it" {
  run "$SCRIPT" --path
  [ "$status" -eq 2 ]
  assert_contains "$output" "--path requires a value"
}

@test "config-validator: a path that is not a directory exits 2" {
  run "$SCRIPT" --path /does/not/exist --json-report="$TEST_TMPDIR/r.json"
  [ "$status" -eq 2 ]
  [[ "$(report)" == *'"status": "failure"'* ]]
}

@test "config-validator: empty dir reports zero" {
  # Control: the old script passed this too.
  run "$SCRIPT" --path "$TREE" --json-report="$TEST_TMPDIR/r.json"
  [ "$status" -eq 0 ]
  [[ "$(report)" == *'"files_found": 0'* ]]
}

@test "config-validator: valid and invalid JSON and TOML" {
  # Control: the old script passed this too.
  echo '{"a": 1, "b": [1, 2]}' > "$TREE/good.json"
  printf '[server]\nport = 8080\n' > "$TREE/good.toml"
  echo '{"a": 1, "b": [1, 2,]}' > "$TREE/bad.json"
  printf '[server\nport = 8080\n' > "$TREE/bad.toml"
  run "$SCRIPT" --path "$TREE" --json-report="$TEST_TMPDIR/r.json"
  [ "$status" -eq 1 ]
  [[ "$(report)" == *'"ok": 2,'* ]]
  [[ "$(report)" == *'"failed": 2,'* ]]
  assert_contains "$(report)" "bad.json: JSONDecodeError: "
  [[ "$(report)" != *"Traceback"* ]]
}

@test "config-validator: --include-pattern narrows scope" {
  # Control: the old script passed this too.
  echo '{"a": 1}' > "$TREE/good.json"
  echo '[broken' > "$TREE/bad.toml"
  run "$SCRIPT" --path "$TREE" --include-pattern '*.json' --json-report="$TEST_TMPDIR/r.json"
  [ "$status" -eq 0 ]
  [[ "$(report)" == *'"files_found": 1'* ]]
}

@test "config-validator: dry-run lists files only" {
  # Control: the old script passed this too.
  echo '{bad' > "$TREE/bad.json"
  run "$SCRIPT" --path "$TREE" --dry-run --json-report="$TEST_TMPDIR/r.json"
  [ "$status" -eq 0 ]
  [[ "$(report)" == *'"status": "dry-run"'* ]]
}

@test "config-validator: files under a skipped directory name are not validated" {
  # Control: the old script passed this too; it guards the skip list.
  mkdir -p "$TREE/node_modules/pkg" "$TREE/node_modules_old"
  echo '{bad' > "$TREE/node_modules/pkg/bad.json"
  echo '{"a": 1}' > "$TREE/node_modules_old/good.json"
  run "$SCRIPT" --path "$TREE" --json-report="$TEST_TMPDIR/r.json"
  [ "$status" -eq 0 ]
  [[ "$(report)" == *'"files_found": 1'* ]]
}

@test "config-validator: a --path inside a directory with a skipped name is still validated" {
  # Control: the old script passed this too.
  mkdir -p "$TEST_TMPDIR/site/project"
  echo '{bad' > "$TEST_TMPDIR/site/project/bad.json"
  run "$SCRIPT" --path "$TEST_TMPDIR/site/project" --json-report="$TEST_TMPDIR/r.json"
  [ "$status" -eq 1 ]
  [[ "$(report)" == *'"failed": 1'* ]]
}

@test "config-validator: a directory find cannot read is reported and the run exits 2" {
  echo '{"a": 1}' > "$TREE/good.json"
  # find lists what it can read, then reports one directory it could not.
  stand_in find "$(printf '%q' "$(command -v find)") \"\$@\"
echo \"find: '$TREE/locked': Permission denied\" >&2
exit 1"
  PATH="$TEST_TMPDIR/bin:$PATH" run "$SCRIPT" --path "$TREE" --json-report="$TEST_TMPDIR/r.json"
  [ "$status" -eq 2 ]
  [[ "$(report)" == *'"ok": 1,'* ]]
  assert_contains "$(report)" "Permission denied"
}

@test "config-validator: a file name holding a newline is one file" {
  printf '{bad' > "$TREE/$(printf 'two\nlines.json')"
  run "$SCRIPT" --path "$TREE" --json-report="$TEST_TMPDIR/r.json"
  [ "$status" -eq 1 ]
  [[ "$(report)" == *'"files_found": 1'* ]]
  [[ "$(report)" == *'"failed": 1,'* ]]
  # The parser read the file: the old script split the name and failed to open "lines.json".
  assert_contains "$(report)" 'two\nlines.json: JSONDecodeError'
}

@test "config-validator: a --path that starts with a dash is a path" {
  mkdir -p "$TEST_TMPDIR/-tree"
  echo '{"a": 1}' > "$TEST_TMPDIR/-tree/good.json"
  cd "$TEST_TMPDIR"
  run "$SCRIPT" --path -tree --json-report="$TEST_TMPDIR/r.json"
  [ "$status" -eq 0 ]
  [[ "$(report)" == *'"ok": 1,'* ]]
}

@test "config-validator: an extension in capitals is validated" {
  echo '{bad' > "$TREE/BAD.JSON"
  run "$SCRIPT" --path "$TREE" --json-report="$TEST_TMPDIR/r.json"
  [ "$status" -eq 1 ]
}

@test "config-validator: XML with no xmllint is unchecked, exit 2, not a failed file" {
  echo '<a/>' > "$TREE/a.xml"
  bin_without_validators
  run_tree
  [ "$status" -eq 2 ]
  [[ "$(report)" == *'"unchecked": 1'* ]]
  [[ "$(report)" == *'"failed": 0,'* ]]
}

@test "config-validator: xmllint's well-formedness error fails the file; its own failure is unchecked" {
  echo '<a>' > "$TREE/bad.xml"
  bin_without_validators
  stand_in xmllint 'echo "parser error : Premature end of data" >&2
exit "${XMLLINT_RC:-4}"'
  run_tree
  [ "$status" -eq 1 ]
  assert_contains "$(report)" "Premature end of data"
  XMLLINT_RC=9 run_tree
  [ "$status" -eq 2 ]
  [[ "$(report)" == *'"unchecked": 1'* ]]
}

@test "config-validator: a YAML file of several documents is valid" {
  # Control: the old script passed this too.
  printf 'a: 1\n---\nb: 2\n' > "$TREE/manifests.yaml"
  bin_without_validators
  run_tree
  [ "$status" -eq 0 ]
  [[ "$(report)" == *'"ok": 1,'* ]]
}

@test "config-validator: YAML under an interpreter without PyYAML cannot be validated, exit 2" {
  # The clone's real interpreter with -S, which leaves out site-packages and PyYAML with it: an
  # environment synced from a lock older than the one that made PyYAML a runtime dependency.
  printf 'a: 1\n' > "$TREE/a.yaml"
  echo '{"a": 1}' > "$TREE/a.json"
  fake_clone "exec $(printf '%q' "$UTILIFEX_REPO_ROOT/.venv/bin/python") -S \"\$@\""
  bin_without_validators
  run_in_clone
  [ "$status" -eq 2 ]
  [[ "$(report)" == *'"ok": 1,'* ]]
  [[ "$(report)" == *'"unchecked": 1'* ]]
  assert_contains "$(report)" "a.yaml: not checked: cannot validate YAML: PyYAML is not installed in $CLONE/.venv"
  assert_contains "$(report)" "uv sync --locked"
  [[ $output != *"OK "* && $output != *Traceback* ]]
}

@test "config-validator: with no interpreter in the clone, JSON and YAML cannot be validated, exit 2" {
  printf 'a: 1\n' > "$TREE/a.yaml"
  echo '{"a": 1}' > "$TREE/a.json"
  fake_clone
  bin_without_validators
  run_in_clone
  [ "$status" -eq 2 ]
  [[ "$(report)" == *'"unchecked": 2'* ]]
  assert_contains "$(report)" "a.yaml: not checked: cannot validate YAML: no Python environment at $CLONE/.venv"
  assert_contains "$(report)" "a.json: not checked: cannot validate JSON: no Python environment"
  assert_contains "$(report)" "uv sync --locked"
}

@test "config-validator: a validator that crashes leaves the file unchecked, not failed" {
  printf 'a: 1\n' > "$TREE/a.yaml"
  fake_clone 'echo "RuntimeError: validator bug" >&2
exit 1'
  bin_without_validators
  run_in_clone
  [ "$status" -eq 2 ]
  [[ "$(report)" == *'"failed": 0,'* ]]
  assert_contains "$(report)" "validator bug"
}

@test "config-validator: a yaml.py in the working directory or on PYTHONPATH is never imported" {
  # The interpreter runs isolated (-I): neither the current directory nor PYTHONPATH is searched,
  # so a file in the tree being checked cannot stand in for the parser and run as code.
  printf 'a: 1\na: 2\n' > "$TREE/a.yaml"
  printf 'open(%q, "w").close()\n' "$TEST_TMPDIR/imported" | tee "$TEST_TMPDIR/py/yaml.py" > yaml.py
  bin_without_validators
  run_tree
  [ "$status" -eq 1 ]
  [ ! -e "$TEST_TMPDIR/imported" ]
}

@test "config-validator: a yq on PATH is not used for YAML: it accepts duplicate keys" {
  printf 'a: 1\na: 2\n' > "$TREE/a.yaml"
  bin_without_validators
  stand_in yq '[ "$1" = --version ] && { echo "yq (https://github.com/mikefarah/yq/) version v4.44.3"; exit 0; }
exit 0'
  run_tree
  [ "$status" -eq 1 ]
  [ "$(argv_count yq)" -eq 0 ]
}

@test "config-validator: JSON and TOML are validated with no python3 on PATH, by the clone's interpreter" {
  echo '{"a": 1}' > "$TREE/a.json"
  printf 'a = 1\n' > "$TREE/a.toml"
  bin_without_validators
  [ ! -e "$TEST_TMPDIR/sys/python3" ]
  run_tree
  [ "$status" -eq 0 ]
  [[ "$(report)" == *'"ok": 2,'* ]]
}

@test "config-validator: a --path that is a symbolic link to a directory is validated through" {
  echo '{"a": 1}' > "$TREE/good.json"
  ln -s "$TREE" "$TEST_TMPDIR/linked"
  run "$SCRIPT" --path "$TEST_TMPDIR/linked" --json-report="$TEST_TMPDIR/r.json"
  [ "$status" -eq 0 ]
  [[ "$(report)" == *'"files_found": 1'* ]]
}

@test "config-validator: a --path named like a find operator validates only what it holds" {
  # find(1) reads a starting point "!" or "-name" as its expression and walks "." instead
  # (GNU findutils manual, 2.1); the outside file here would then be reported.
  mkdir -p work/'!' work/-name
  echo '{bad' >work/outside.json
  echo '{"a": 1}' >'work/!/good.json'
  echo '{"a": 1}' >work/-name/good.json
  cd work
  run "$SCRIPT" --path '!' --json-report="$TEST_TMPDIR/r.json"
  [ "$status" -eq 0 ]
  [[ "$output" != *outside.json* ]]
  run "$SCRIPT" --path=-name --json-report="$TEST_TMPDIR/r.json"
  [ "$status" -eq 0 ]
  [[ "$output" != *outside.json* ]]
}

# RFC 8259 section 6: "Numeric values that cannot be represented in the grammar below (such
# as Infinity and NaN) are not permitted." Python's json module reads them by default.
@test "config-validator: NaN and Infinity in JSON are invalid, not passed" {
  local value
  for value in NaN Infinity -Infinity; do
    rm -f -- "$TREE"/*.json
    printf '{"a": %s}\n' "$value" >"$TREE/a.json"
    run "$SCRIPT" --path "$TREE" --json-report="$TEST_TMPDIR/r.json"
    [ "$status" -eq 1 ]
    [[ "$(report)" == *"a.json: ValueError: $value is not a JSON number (RFC 8259 section 6)"* ]]
  done
}

# RFC 8259 section 4: "The names within an object SHOULD be unique"; with duplicates "the
# behavior of software that receives such an object is unpredictable". Refused here.
@test "config-validator: a JSON object with a duplicate name is invalid" {
  printf '{"a": {"b": 1, "b": 2}}\n' >"$TREE/a.json"
  run "$SCRIPT" --path "$TREE" --json-report="$TEST_TMPDIR/r.json"
  [ "$status" -eq 1 ]
  [[ "$(report)" == *"duplicate name 'b'"* ]]
}

# YAML 1.2.2 section 3.2.1.1: a mapping is "an unordered set of key/value node pairs, with the
# restriction that each of the keys is unique". PyYAML's safe_load keeps the last value.
@test "config-validator: YAML with a duplicate key is invalid, in any document and at any depth" {
  bin_without_validators
  local text
  for text in 'a: 1\na: 2\n' 'top:\n  b: 1\n  b: 2\n' 'ok: 1\n---\nc: 1\nc: 2\n' '{a: 1, a: 2}\n'; do
    printf "$text" >"$TREE/a.yaml"
    run_tree
    [ "$status" -eq 1 ]
    assert_contains "$(report)" "a.yaml: ConstructorError: found duplicate key '"
  done
}

@test "config-validator: the reason a file is invalid comes first, however long its path" {
  # The parser's message is kept to 200 characters; PyYAML's own puts the file's name, twice,
  # before the duplicate key, so a long TMPDIR cut the reason off.
  local deep
  deep="$TREE/$(printf 'd%.0s' {1..120})/$(printf 'e%.0s' {1..120})"
  mkdir -p "$deep"
  printf 'a: 1\na: 2\n' >"$deep/a.yaml"
  bin_without_validators
  run_tree
  [ "$status" -eq 1 ]
  assert_contains "$(report)" "a.yaml: ConstructorError: found duplicate key 'a' at line 2, column 1"
}

@test "config-validator: a YAML merge key and a key it overrides are not duplicates (control)" {
  bin_without_validators
  printf 'base: &b {a: 1, b: 2}\nderived:\n  <<: *b\n  a: 3\n' >"$TREE/a.yaml"
  run_tree
  [ "$status" -eq 0 ]
  [[ "$(report)" == *'"ok": 1,'* ]]
}

@test "config-validator: --help says what valid means for each format" {
  run "$SCRIPT" --help
  [ "$status" -eq 0 ]
  [[ $output == *"NaN"* ]]
  [[ $output == *"no mapping repeats"* ]]
  [[ $output == *"no name repeated"* ]]
}

# collect_files (lib/bash/files.sh) refuses a sort that exits 0 having printed nothing: a full
# tree would otherwise read as an empty one, "0 files, all valid".
@test "config-validator: a sort that exits 0 having printed nothing is exit 2, not zero files" {
  echo '{bad' >"$TREE/bad.json"
  stand_in sort 'exit 0'
  PATH="$TEST_TMPDIR/bin:$PATH" run "$SCRIPT" --path "$TREE" --json-report="$TEST_TMPDIR/r.json"
  [ "$status" -eq 2 ]
  [[ "$(report)" == *'"status": "failure"'* ]]
  [[ "$(report)" == *"sort"* ]]
}
