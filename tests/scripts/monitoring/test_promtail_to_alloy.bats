#!/usr/bin/env bats
# shellcheck disable=SC2034
# Smoke tests for scripts/monitoring/promtail-to-alloy.sh.

load '../../_helpers.bash'

# alloy_standin: an `alloy` first on PATH that does what Grafana's documentation says
# `alloy convert [<FLAG> ...] <FILE_NAME>` does with `--output` ("The filepath and
# filename where the output is written") and `--source-format` ("Required"). It
# writes "converted <FILE>" to the --output path. A FILE whose name holds "bad" makes it
# print an error and exit 1 without writing; ALLOY_MODE=warn makes it print a warning to
# stderr and still write; ALLOY_MODE=empty makes it exit 0 having written nothing, and
# ALLOY_MODE=unparseable makes it write text that is not Alloy syntax. `alloy fmt FILE`
# ("The command fails if the file being formatted has syntactically incorrect Alloy
# configuration", Grafana's fmt page) prints FILE and exits 0 when its first line starts
# with "converted" or it is empty (the page does not say what fmt does with an empty file:
# the stand-in takes the case that proves nothing), and exits 1 otherwise. Each call's
# arguments are appended to alloy.args, one per line.
alloy_standin() {
  stand_in alloy "$(cat <<STUB
printf '%s\n' "\$@" >> "$TEST_TMPDIR/alloy.args"
if [[ \$1 == fmt ]]; then
  [[ \$# -eq 2 && -f \$2 ]] || exit 64
  first=""
  IFS= read -r first < "\$2" || :
  if [[ -n \$first && \$first != "converted "* ]]; then
    echo "Error: \$2:1:1: expected block or attribute" >&2
    exit 1
  fi
  cat "\$2"
  exit 0
fi
[[ \$1 == convert ]] || exit 64
out="" fmt="" src=""
for a in "\${@:2}"; do
  case "\$a" in
    --output=*) out="\${a#--output=}" ;;
    --source-format=*) fmt="\${a#--source-format=}" ;;
    -*) echo "unknown flag \$a" >&2; exit 64 ;;
    *) src="\$a" ;;
  esac
done
[[ \$fmt == promtail && -n \$out && -f \$src ]] || exit 64
[[ \$src == *bad* ]] && { echo "Error: cannot convert \$src" >&2; exit 1; }
[[ \${ALLOY_MODE:-} == warn ]] && echo "(Warning) option needs attention" >&2
[[ \${ALLOY_MODE:-} == empty ]] && exit 0
[[ \${ALLOY_MODE:-} == unparseable ]] && { echo 'scrape_configs: [' > "\$out"; exit 0; }
printf 'converted %s\n' "\$src" > "\$out"
STUB
  )"
  PATH="$TEST_TMPDIR/bin:$PATH"
}

setup() {
  utilifex_test_setup
  UTILIFEX_LOG_LEVEL=INFO
  export UTILIFEX_LOG_LEVEL
  SCRIPT="$UTILIFEX_REPO_ROOT/scripts/monitoring/promtail-to-alloy.sh"
}

teardown() { utilifex_test_teardown; }

@test "promtail-to-alloy: --help names the conversion and states Promtail's end of life" {
  run "$SCRIPT" --help
  [ "$status" -eq 0 ]
  [[ "$output" == *"alloy convert --source-format=promtail"* ]]
  [[ "$output" == *"--path"* ]]
  # Grafana's Promtail page: "Promtail is end of life (EOL) as of March 2, 2026."
  [[ "$output" == *"Promtail is end of life (EOL) as of March 2, 2026"* ]]
  [[ "$output" == *"https://grafana.com/docs/loki/latest/send-data/promtail/"* ]]
}

@test "promtail-to-alloy: empty dir reports zero files" {
  run "$SCRIPT" --path "$TEST_TMPDIR" \
    --json-report="$TEST_TMPDIR/r.json"
  [ "$status" -eq 0 ]
  [[ "$(cat "$TEST_TMPDIR/r.json")" == *'"files_found": 0'* ]]
}

@test "promtail-to-alloy: dry-run lists matching configs" {
  cat > "$TEST_TMPDIR/promtail.yml" <<'EOF'
server:
  http_listen_port: 9080
EOF
  run "$SCRIPT" --path "$TEST_TMPDIR" --dry-run \
    --json-report="$TEST_TMPDIR/r.json"
  [ "$status" -eq 0 ]
  [[ "$(cat "$TEST_TMPDIR/r.json")" == *'"files_found": 1'* ]]
  [[ "$(cat "$TEST_TMPDIR/r.json")" == *'"status": "dry-run"'* ]]
}

@test "promtail-to-alloy: missing alloy reports failure for real run" {
  if command -v alloy > /dev/null 2>&1; then
    skip "alloy IS installed; this test only runs on hosts without alloy"
  fi
  cat > "$TEST_TMPDIR/promtail.yml" <<'EOF'
server: { http_listen_port: 9080 }
EOF
  run "$SCRIPT" --path "$TEST_TMPDIR" --json-report="$TEST_TMPDIR/r.json"
  [ "$status" -eq 2 ]
  [[ "$(cat "$TEST_TMPDIR/r.json")" == *"alloy not installed"* ]]
}

@test "promtail-to-alloy: --pattern overrides default glob" {
  cat > "$TEST_TMPDIR/loki-agent.yaml" <<'EOF'
server: {}
EOF
  run "$SCRIPT" --path "$TEST_TMPDIR" --pattern 'loki-agent*.y*ml' \
    --dry-run --json-report="$TEST_TMPDIR/r.json"
  [ "$status" -eq 0 ]
  [[ "$(cat "$TEST_TMPDIR/r.json")" == *'"files_found": 1'* ]]
}

@test "promtail-to-alloy: converts each config to FILE.alloy" {
  mkdir -p "$TEST_TMPDIR/cfg/sub"
  : > "$TEST_TMPDIR/cfg/promtail.yml"
  : > "$TEST_TMPDIR/cfg/sub/promtail-node.yaml"
  alloy_standin
  run "$SCRIPT" --path "$TEST_TMPDIR/cfg" --json-report="$TEST_TMPDIR/r.json"
  [ "$status" -eq 0 ]
  [ "$(cat "$TEST_TMPDIR/cfg/promtail.yml.alloy")" = "converted $TEST_TMPDIR/cfg/promtail.yml" ]
  [ "$(cat "$TEST_TMPDIR/cfg/sub/promtail-node.yaml.alloy")" = "converted $TEST_TMPDIR/cfg/sub/promtail-node.yaml" ]
  [[ "$(cat "$TEST_TMPDIR/r.json")" == *'"converted": 2'* ]]
}

@test "promtail-to-alloy: an existing output is kept and the run exits 2 without --overwrite" {
  mkdir -p "$TEST_TMPDIR/cfg"
  : > "$TEST_TMPDIR/cfg/promtail.yml"
  echo "hand edited" > "$TEST_TMPDIR/cfg/promtail.yml.alloy"
  alloy_standin
  run "$SCRIPT" --path "$TEST_TMPDIR/cfg" --json-report="$TEST_TMPDIR/r.json"
  [ "$status" -eq 2 ]
  [ "$(cat "$TEST_TMPDIR/cfg/promtail.yml.alloy")" = "hand edited" ]
  [ ! -e "$TEST_TMPDIR/alloy.args" ]
  [[ "$(cat "$TEST_TMPDIR/r.json")" == *'"skipped_existing": 1'* ]]
}

@test "promtail-to-alloy: --overwrite replaces an existing output" {
  mkdir -p "$TEST_TMPDIR/cfg"
  : > "$TEST_TMPDIR/cfg/promtail.yml"
  echo "old" > "$TEST_TMPDIR/cfg/promtail.yml.alloy"
  alloy_standin
  run "$SCRIPT" --path "$TEST_TMPDIR/cfg" --overwrite
  [ "$status" -eq 0 ]
  [ "$(cat "$TEST_TMPDIR/cfg/promtail.yml.alloy")" = "converted $TEST_TMPDIR/cfg/promtail.yml" ]
}

@test "promtail-to-alloy: a failed conversion exits 2, keeps the old output and converts the rest" {
  mkdir -p "$TEST_TMPDIR/cfg"
  : > "$TEST_TMPDIR/cfg/promtail-bad.yml"
  echo "old" > "$TEST_TMPDIR/cfg/promtail-bad.yml.alloy"
  : > "$TEST_TMPDIR/cfg/promtail-good.yml"
  alloy_standin
  run "$SCRIPT" --path "$TEST_TMPDIR/cfg" --overwrite --json-report="$TEST_TMPDIR/r.json"
  [ "$status" -eq 2 ]
  [ "$(cat "$TEST_TMPDIR/cfg/promtail-bad.yml.alloy")" = "old" ]
  [ -s "$TEST_TMPDIR/cfg/promtail-good.yml.alloy" ]
  report="$(cat "$TEST_TMPDIR/r.json")"
  [[ "$report" == *'"failed": 1'* ]]
  [[ "$report" == *'"converted": 1'* ]]
  [[ "$report" == *"cannot convert"* ]]
  # No temporary file is left beside the outputs.
  [ "$(find "$TEST_TMPDIR/cfg" -type f | wc -l)" -eq 4 ]
}

@test "promtail-to-alloy: a conversion with warnings is written and counted" {
  mkdir -p "$TEST_TMPDIR/cfg"
  : > "$TEST_TMPDIR/cfg/promtail.yml"
  alloy_standin
  ALLOY_MODE=warn run "$SCRIPT" --path "$TEST_TMPDIR/cfg" --json-report="$TEST_TMPDIR/r.json"
  [ "$status" -eq 0 ]
  [ -s "$TEST_TMPDIR/cfg/promtail.yml.alloy" ]
  report="$(cat "$TEST_TMPDIR/r.json")"
  [[ "$report" == *'"warned": 1'* ]]
  [[ "$report" == *"option needs attention"* ]]
}

@test "promtail-to-alloy: an empty --suffix, which would overwrite the source, exits 2" {
  mkdir -p "$TEST_TMPDIR/cfg"
  echo "source" > "$TEST_TMPDIR/cfg/promtail.yml"
  alloy_standin
  run "$SCRIPT" --path "$TEST_TMPDIR/cfg" --suffix=
  [ "$status" -eq 2 ]
  [ "$(cat "$TEST_TMPDIR/cfg/promtail.yml")" = "source" ]
}

@test "promtail-to-alloy: a --suffix holding a / exits 2" {
  mkdir -p "$TEST_TMPDIR/cfg"
  : > "$TEST_TMPDIR/cfg/promtail.yml"
  alloy_standin
  run "$SCRIPT" --path "$TEST_TMPDIR/cfg" --suffix '/../x'
  [ "$status" -eq 2 ]
  [ ! -e "$TEST_TMPDIR/alloy.args" ]
}

@test "promtail-to-alloy: an option given without its value exits 2" {
  run "$SCRIPT" --suffix
  [ "$status" -eq 2 ]
  [[ "$output" == *"--suffix requires a value"* ]]
}

@test "promtail-to-alloy: a name holding a newline and a --path starting with - are handled" {
  mkdir -p "$TEST_TMPDIR/-cfg"
  : > "$TEST_TMPDIR/-cfg/promtail"$'\n'"x.yml"
  alloy_standin
  cd "$TEST_TMPDIR"
  run "$SCRIPT" --path -cfg
  [ "$status" -eq 0 ]
  [ -f "$TEST_TMPDIR/-cfg/promtail"$'\n'"x.yml.alloy" ]
}

@test "promtail-to-alloy: a directory find cannot read is reported and exits 2" {
  mkdir -p "$TEST_TMPDIR/cfg"
  : > "$TEST_TMPDIR/cfg/promtail.yml"
  alloy_standin
  real_find="$(command -v find)"
  stand_in find "$(cat <<STUB
"$real_find" "\$@"
echo "find: '$TEST_TMPDIR/cfg/locked': Permission denied" >&2
exit 1
STUB
  )"
  run "$SCRIPT" --path "$TEST_TMPDIR/cfg" --json-report="$TEST_TMPDIR/r.json"
  [ "$status" -eq 2 ]
  [ -f "$TEST_TMPDIR/cfg/promtail.yml.alloy" ]
  [[ "$(cat "$TEST_TMPDIR/r.json")" == *"Permission denied"* ]]
}

@test "promtail-to-alloy: a --path named like a find operator converts only what it holds" {
  # find(1) reads a starting point "!" as its expression and walks "." instead (GNU findutils
  # manual, 2.1): the file outside would then be converted beside itself.
  alloy_standin
  mkdir -p work/'!'
  printf 'server: {}\n' >work/promtail-outside.yaml
  printf 'server: {}\n' >'work/!/promtail-inside.yaml'
  cd work
  run "$SCRIPT" --path '!'
  [ "$status" -eq 0 ]
  [ -e './!/promtail-inside.yaml.alloy' ]
  [ ! -e promtail-outside.yaml.alloy ]
}

@test "promtail-to-alloy: --dry-run writes no conversion and changes nothing under --path" {
  alloy_standin
  mkdir -p work/sub
  printf 'server: {}\n' >work/promtail.yml
  printf 'server: {}\n' >work/sub/promtail-b.yaml
  local before
  before="$(tree_snapshot work)"
  run "$SCRIPT" --path work --dry-run
  [ "$status" -eq 0 ]
  assert_equal "$(tree_snapshot work)" "$before"
  [ ! -e "$TEST_TMPDIR/alloy.args" ]
}

@test "promtail-to-alloy: alloy convert exiting 0 having written nothing keeps the old output and exits 2" {
  mkdir -p "$TEST_TMPDIR/cfg"
  : > "$TEST_TMPDIR/cfg/promtail.yml"
  echo "good" > "$TEST_TMPDIR/cfg/promtail.yml.alloy"
  alloy_standin
  ALLOY_MODE=empty run "$SCRIPT" --path "$TEST_TMPDIR/cfg" --overwrite \
    --json-report="$TEST_TMPDIR/r.json"
  [ "$status" -eq 2 ]
  [ "$(cat "$TEST_TMPDIR/cfg/promtail.yml.alloy")" = "good" ]
  [[ "$output" != *"OK "* ]]
  report="$(cat "$TEST_TMPDIR/r.json")"
  [[ "$report" == *'"failed": 1'* ]]
  [[ "$report" == *'"converted": 0'* ]]
  [[ "$report" == *"wrote nothing"* ]]
  # No temporary file is left beside the outputs.
  [ "$(find "$TEST_TMPDIR/cfg" -type f | wc -l)" -eq 2 ]
}

@test "promtail-to-alloy: a conversion alloy fmt cannot parse keeps the old output and exits 2" {
  mkdir -p "$TEST_TMPDIR/cfg"
  : > "$TEST_TMPDIR/cfg/promtail.yml"
  echo "good" > "$TEST_TMPDIR/cfg/promtail.yml.alloy"
  alloy_standin
  ALLOY_MODE=unparseable run "$SCRIPT" --path "$TEST_TMPDIR/cfg" --overwrite \
    --json-report="$TEST_TMPDIR/r.json"
  [ "$status" -eq 2 ]
  [ "$(cat "$TEST_TMPDIR/cfg/promtail.yml.alloy")" = "good" ]
  report="$(cat "$TEST_TMPDIR/r.json")"
  [[ "$report" == *'"failed": 1'* ]]
  [[ "$report" == *"alloy fmt"* ]]
  [[ "$report" == *"expected block or attribute"* ]]
  [ "$(find "$TEST_TMPDIR/cfg" -type f | wc -l)" -eq 2 ]
}

@test "promtail-to-alloy: every conversion is checked with alloy fmt before it is moved into place" {
  mkdir -p "$TEST_TMPDIR/cfg"
  : > "$TEST_TMPDIR/cfg/promtail.yml"
  alloy_standin
  run "$SCRIPT" --path "$TEST_TMPDIR/cfg"
  [ "$status" -eq 0 ]
  [ "$(grep -cx fmt "$TEST_TMPDIR/alloy.args")" -eq 1 ]
}
