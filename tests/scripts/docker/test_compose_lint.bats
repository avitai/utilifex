#!/usr/bin/env bats
# shellcheck disable=SC2034
# Tests for scripts/docker/compose-lint.sh.
#
# hadolint is not installed on the test hosts; a stand-in prints what `hadolint --format json`
# documents: a JSON array of findings, each with "code", "column", "file", "level", "line" and
# "message", where level is error, warning, info or style (hadolint README, "Rules" and
# "--format"). hadolint exits 1 when a finding is at or above its --failure-threshold, which is
# "info" by default, so exit 1 with findings is a normal run.

load '../../_helpers.bash'

setup() {
  utilifex_test_setup
  SCRIPT="$UTILIFEX_REPO_ROOT/scripts/docker/compose-lint.sh"
  REPORT="$TEST_TMPDIR/r.json"
  export UTILIFEX_LOG_FILE="$TEST_TMPDIR/lint.log"
  mkdir -p "$TEST_TMPDIR/src"
}

teardown() {
  chmod -R u+rwx "$TEST_TMPDIR" 2>/dev/null || true # the unreadable-directory test's fixture
  utilifex_test_teardown
}

# hadolint_says LEVEL...: a hadolint stand-in reporting one finding per LEVEL, then exit 1.
hadolint_says() {
  local findings="" level
  for level in "$@"; do
    findings+="${findings:+,}{\"code\":\"DL3008\",\"column\":1,\"file\":\"Dockerfile\",\"level\":\"$level\",\"line\":2,\"message\":\"m\"}"
  done
  stand_in hadolint "printf '%s\\n' '[$findings]'; exit 1"
}

lint() { PATH="$TEST_TMPDIR/bin:$PATH" run "$SCRIPT" "$@" --json-report="$REPORT"; }

@test "compose-lint: --help mentions key flags" {
  run "$SCRIPT" --help
  [ "$status" -eq 0 ]
  [[ "$output" == *"--path"* ]]
  [[ "$output" == *"--fail-on"* ]]
  [[ "$output" == *"--skip-dockerfile"* ]]
}

@test "compose-lint: missing path exits 2" {
  run "$SCRIPT" --path /does/not/exist
  [ "$status" -eq 2 ]
}

@test "compose-lint: a value-taking option given last exits 2 naming it" {
  run "$SCRIPT" --path
  [ "$status" -eq 2 ]
  [[ "$output" == *"--path requires a value"* ]]
}

@test "compose-lint: an unknown --fail-on level is refused, any case is accepted" {
  run "$SCRIPT" --path "$TEST_TMPDIR" --skip-compose --skip-dockerfile --fail-on errror
  [ "$status" -eq 2 ]
  [[ "$output" == *"--fail-on"* ]]
  run "$SCRIPT" --path "$TEST_TMPDIR" --skip-compose --skip-dockerfile --fail-on WARNING
  [ "$status" -eq 0 ]
}

@test "compose-lint: empty dir reports zero scanned" {
  lint --path "$TEST_TMPDIR/src"
  [ "$status" -eq 0 ]
  [ "$(jq -r .counts.files_scanned "$REPORT")" = 0 ]
}

@test "compose-lint: a warning fails --fail-on warning and passes the default error" {
  printf 'FROM alpine:3\n' >"$TEST_TMPDIR/src/Dockerfile"
  hadolint_says warning info
  lint --path "$TEST_TMPDIR/src" --skip-compose --fail-on warning
  [ "$status" -eq 1 ]
  [ "$(jq -r .counts.hadolint_warnings "$REPORT")" = 1 ]
  [ "$(jq -r .counts.hadolint_infos "$REPORT")" = 1 ]
  lint --path "$TEST_TMPDIR/src" --skip-compose
  [ "$status" -eq 0 ]
}

@test "compose-lint: a clean hadolint run passes" {
  printf 'FROM alpine:3\n' >"$TEST_TMPDIR/src/Dockerfile"
  stand_in hadolint "printf '[]\\n'"
  lint --path "$TEST_TMPDIR/src" --skip-compose --fail-on style
  [ "$status" -eq 0 ]
  [ "$(jq -r .counts.files_scanned "$REPORT")" = 1 ]
}

@test "compose-lint: hadolint failing with output it cannot parse exits 2" {
  printf 'FROM alpine:3\n' >"$TEST_TMPDIR/src/Dockerfile"
  stand_in hadolint 'echo "Dockerfile:2 unexpected end of input"; exit 1'
  lint --path "$TEST_TMPDIR/src" --skip-compose
  [ "$status" -eq 2 ]
  [ "$(jq -r .status "$REPORT")" = failure ]
}

@test "compose-lint: hadolint failing with no output exits 2" {
  printf 'FROM alpine:3\n' >"$TEST_TMPDIR/src/Dockerfile"
  stand_in hadolint 'exit 3'
  lint --path "$TEST_TMPDIR/src" --skip-compose
  [ "$status" -eq 2 ]
}

@test "compose-lint: a Dockerfile name with a newline is linted as one file" {
  printf 'FROM alpine:3\n' >"$TEST_TMPDIR/src/odd"$'\n'"name.Dockerfile"
  stand_in hadolint 'printf "%s\n" "$@" >>"$TEST_TMPDIR/hadolint.args"; printf "[]\n"'
  lint --path "$TEST_TMPDIR/src" --skip-compose
  [ "$status" -eq 0 ]
  [ "$(jq -r .counts.files_scanned "$REPORT")" = 1 ]
}

@test "compose-lint: an unreadable directory is reported and the run exits 2 after the rest" {
  printf 'FROM alpine:3\n' >"$TEST_TMPDIR/src/Dockerfile"
  mkdir -p "$TEST_TMPDIR/src/locked"
  chmod 000 "$TEST_TMPDIR/src/locked"
  stand_in hadolint "printf '[]\\n'"
  lint --path "$TEST_TMPDIR/src" --skip-compose
  [ "$status" -eq 2 ]
  [ "$(jq -r .counts.files_scanned "$REPORT")" = 1 ]
  [[ "$(jq -r '.errors | join(" ")' "$REPORT")" == *"locked"* ]]
}

@test "compose-lint: Dockerfiles with no hadolint installed exit 2" {
  # A PATH of the base tools, jq, and find and sort for files.sh only, so the host's own
  # hadolint is not found either.
  system_path jq find sort
  printf 'FROM alpine:3\n' >"$TEST_TMPDIR/src/Dockerfile"
  PATH="$TEST_TMPDIR/sys" run "$SCRIPT" --path "$TEST_TMPDIR/src" --skip-compose \
    --json-report="$REPORT"
  [ "$status" -eq 2 ]
  [[ "$(jq -r '.errors | join(" ")' "$REPORT")" == *"hadolint"* ]]
}

@test "compose-lint: dry-run lists files, runs nothing and reports dry-run" {
  printf 'FROM alpine:3\n' >"$TEST_TMPDIR/src/Dockerfile"
  printf 'services:\n  web:\n    image: nginx:1.25\n' >"$TEST_TMPDIR/src/compose.yml"
  stand_in hadolint 'touch "$TEST_TMPDIR/hadolint.ran"; exit 1'
  stand_in docker 'touch "$TEST_TMPDIR/docker.ran"; exit 1'
  lint --path "$TEST_TMPDIR/src" --dry-run
  [ "$status" -eq 0 ]
  [ "$(jq -r .status "$REPORT")" = dry-run ]
  [ ! -e "$TEST_TMPDIR/hadolint.ran" ]
  [ ! -e "$TEST_TMPDIR/docker.ran" ]
}

@test "compose-lint: --skip-compose leaves a broken compose file unread" {
  printf 'this is: not valid yaml: oh no:\n' >"$TEST_TMPDIR/src/compose.yml"
  stand_in docker 'touch "$TEST_TMPDIR/docker.ran"; exit 1'
  lint --path "$TEST_TMPDIR/src" --skip-compose
  [ "$status" -eq 0 ]
  [ ! -e "$TEST_TMPDIR/docker.ran" ]
}

@test "compose-lint: a compose file docker compose rejects exits 1" {
  printf 'services: [\n' >"$TEST_TMPDIR/src/compose.yml"
  stand_in docker '[[ $1 == compose && $2 == version ]] && exit 0
echo "yaml: line 1: did not find expected node content" >&2; exit 1'
  lint --path "$TEST_TMPDIR/src" --skip-dockerfile
  [ "$status" -eq 1 ]
  [[ "$(jq -r '.errors[0]' "$REPORT")" == *"did not find expected node content"* ]]
}

@test "compose-lint: docker without the compose plugin falls back to docker-compose" {
  printf 'services:\n  web:\n    image: nginx:1.25\n' >"$TEST_TMPDIR/src/compose.yml"
  stand_in docker 'echo "docker: unknown command: docker $1" >&2; exit 1'
  stand_in docker-compose 'exit 0'
  UTILIFEX_LOG_LEVEL=INFO lint --path "$TEST_TMPDIR/src" --skip-dockerfile
  [ "$status" -eq 0 ]
  [[ "$output" == *"ok   $TEST_TMPDIR/src/compose.yml"* ]]
}

@test "compose-lint: compose files with no way to validate them exit 2" {
  # A PATH of the base tools, jq, find and sort (files.sh) and a docker without compose, so no
  # host docker-compose is found.
  system_path jq find sort
  printf 'services:\n  web:\n    image: nginx:1.25\n' >"$TEST_TMPDIR/src/compose.yml"
  stand_in docker 'echo "docker: unknown command: docker $1" >&2; exit 1'
  PATH="$TEST_TMPDIR/bin:$TEST_TMPDIR/sys" run "$SCRIPT" --path "$TEST_TMPDIR/src" \
    --skip-dockerfile --json-report="$REPORT"
  [ "$status" -eq 2 ]
}

@test "compose-lint: a --path that is a symbolic link to a directory is scanned through" {
  printf 'FROM alpine:3\n' >"$TEST_TMPDIR/src/Dockerfile"
  ln -s src "$TEST_TMPDIR/linked"
  stand_in hadolint "printf '[]\\n'"
  lint --path "$TEST_TMPDIR/linked" --skip-compose --fail-on style
  [ "$status" -eq 0 ]
  [ "$(jq -r .counts.files_scanned "$REPORT")" = 1 ]
}

@test "compose-lint: hadolint that exits 0 and prints nothing is 'could not check' (exit 2)" {
  # hadolint's JSON formatter (src/Hadolint/Formatter/Json.hs) writes `encode . flatten` of the
  # findings: always one JSON array, "[]" when there are none. Nothing at all is no report.
  printf 'FROM alpine:3\n' >"$TEST_TMPDIR/src/Dockerfile"
  stand_in hadolint 'exit 0'
  lint --path "$TEST_TMPDIR/src" --skip-compose
  [ "$status" -eq 2 ]
  [ "$(jq -r .status "$REPORT")" = failure ]
  stand_in hadolint "printf '[] []\\n'"
  lint --path "$TEST_TMPDIR/src" --skip-compose
  [ "$status" -eq 2 ]
}

# docker_compose_says BODY: a docker whose `compose version` succeeds and whose
# `compose -f FILE config ...` runs BODY, recording its arguments.
docker_compose_says() {
  stand_in docker "[[ \$1 == compose && \$2 == version ]] && exit 0
printf '%s\\n' \"\$@\" >\"\$TEST_TMPDIR/docker.config.args\"
$1"
}

@test "compose-lint: docker compose is asked for its JSON, and a file it renders passes" {
  # docker compose config --help: "--format string  Format the output. Values: [yaml | json]".
  printf 'services:\n  web:\n    image: nginx:1.25\n' >"$TEST_TMPDIR/src/compose.yml"
  docker_compose_says "printf '%s' '{\"name\":\"src\",\"services\":{\"web\":{\"image\":\"nginx:1.25\"}}}'"
  lint --path "$TEST_TMPDIR/src" --skip-dockerfile
  [ "$status" -eq 0 ]
  [[ "$(cat "$TEST_TMPDIR/docker.config.args")" == *$'config\n--format\njson'* ]]
}

@test "compose-lint: docker compose config that exits 0 with no JSON is 'could not check' (exit 2)" {
  printf 'services:\n  web:\n    image: nginx:1.25\n' >"$TEST_TMPDIR/src/compose.yml"
  docker_compose_says 'exit 0'
  lint --path "$TEST_TMPDIR/src" --skip-dockerfile
  [ "$status" -eq 2 ]
  docker_compose_says "printf 'services: {}\\n'"
  lint --path "$TEST_TMPDIR/src" --skip-dockerfile
  [ "$status" -eq 2 ]
}

# jq(1) reads hadolint's findings and docker compose's rendering. A jq that exits 0 printing
# nothing is not a clean file: every count read from it is an integer, and its answer is printed,
# not taken from its exit status alone.

# A hadolint that reports one style finding and exits 0, as hadolint does for a finding below
# its --failure-threshold ("info" by default), so its status says nothing either way.
hadolint_style_exit_0() {
  stand_in hadolint "printf '%s\\n' '[{\"code\":\"DL3008\",\"column\":1,\"file\":\"Dockerfile\",\"level\":\"style\",\"line\":2,\"message\":\"m\"}]'"
}

@test "compose-lint: a jq that exits 0 printing nothing is status 2, not a file without findings" {
  printf 'FROM debian\n' >"$TEST_TMPDIR/src/Dockerfile"
  hadolint_style_exit_0
  stand_in jq 'exit 0'
  lint --path "$TEST_TMPDIR/src" --skip-compose --fail-on style
  [ "$status" -eq 2 ]
  [[ "$output" != *"ok   "* ]]
}

@test "compose-lint: control: the real jq finds the style finding" {
  printf 'FROM debian\n' >"$TEST_TMPDIR/src/Dockerfile"
  hadolint_style_exit_0
  lint --path "$TEST_TMPDIR/src" --skip-compose --fail-on style
  [ "$status" -eq 1 ]
}

@test "compose-lint: a jq that prints fewer levels than it counted is status 2" {
  printf 'FROM debian\n' >"$TEST_TMPDIR/src/Dockerfile"
  hadolint_style_exit_0
  stand_in jq 'printf "1\n"'
  lint --path "$TEST_TMPDIR/src" --skip-compose
  [ "$status" -eq 2 ]
  [[ "$(jq -r '.errors | join(" ")' "$REPORT")" == *"counted 1 finding"* ]]
}

@test "compose-lint: a jq that exits 0 printing nothing does not pass a compose file" {
  # jq(1), -e: "1 if the last output value was either false or null, or 4 if no valid result
  # was ever produced"; a jq exiting 0 with no output passes the status test alone.
  printf 'services:\n  web:\n    image: nginx:1.25\n' >"$TEST_TMPDIR/src/compose.yml"
  docker_compose_says "printf '%s' '{\"name\":\"src\",\"services\":{\"web\":{\"image\":\"nginx:1.25\"}}}'"
  stand_in jq 'exit 0'
  lint --path "$TEST_TMPDIR/src" --skip-dockerfile
  [ "$status" -eq 2 ]
  [[ "$output" != *"ok   "* ]]
}
