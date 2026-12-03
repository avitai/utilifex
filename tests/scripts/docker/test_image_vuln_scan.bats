#!/usr/bin/env bats
# shellcheck disable=SC2034
# Tests for scripts/docker/image-vuln-scan.sh.
#
# trivy and grype are not installed on the test hosts; stand-ins print the JSON each tool
# documents and exit with the status given:
# - trivy (trivy.dev, "Reporting", JSON): a document with "SchemaVersion" and "Results", each
#   result with "Vulnerabilities" whose entries carry "Severity". Secret scanning "is enabled by
#   default" (trivy.dev, "Secret scanning") and adds "Secrets" entries that carry a "Severity" too;
#   "you can disable it via the `--scanners` flag" (`trivy image --scanners vuln`).
# - grype (anchore/grype, grype/presenter/models/match.go): "matches", each with
#   `Vulnerability json:"vulnerability"` and `RelatedVulnerabilities []VulnerabilityMetadata
#   json:"relatedVulnerabilities"`, and VulnerabilityMetadata has `Severity json:"severity"`:
#   a related entry is the same finding under another identifier, not a second finding.
#   `--only-fixed`: "ignore matches for vulnerabilities that are not fixed" (grype CLI reference).

load '../../_helpers.bash'

setup() {
  utilifex_test_setup
  SCRIPT="$UTILIFEX_REPO_ROOT/scripts/docker/image-vuln-scan.sh"
  REPORT="$TEST_TMPDIR/r.json"
  export UTILIFEX_LOG_FILE="$TEST_TMPDIR/scan.log"
}

teardown() { utilifex_test_teardown; }

# make_scanner NAME EXIT_STATUS JSON: a stand-in scanner that records its arguments, prints JSON
# and exits.
make_scanner() {
  printf '%s\n' "$3" >"$TEST_TMPDIR/$1.out"
  stand_in "$1" "$(printf 'printf "%%s\\n" "$@" >"%s"\ncat "%s"\nexit %s\n' "$TEST_TMPDIR/$1.args" "$TEST_TMPDIR/$1.out" "$2")"
}

# The universal flags are read anywhere before --, before or after TARGET (docs/style.md).
scan() { PATH="$TEST_TMPDIR/bin:$PATH" run "$SCRIPT" --json-report="$REPORT" "$@"; }
count() { jq -r ".counts.$1" "$REPORT"; }

@test "image-vuln-scan: --help lists scanner/target/fail-on" {
  run "$SCRIPT" --help
  [ "$status" -eq 0 ]
  [[ "$output" == *"--scanner"* ]]
  [[ "$output" == *"--target"* ]]
  [[ "$output" == *"--fail-on"* ]]
}

@test "image-vuln-scan: missing TARGET errors" {
  run "$SCRIPT"
  [ "$status" -eq 2 ]
}

@test "image-vuln-scan: invalid --target, --scanner or --timeout exits 2" {
  run "$SCRIPT" some/image:tag --target weird
  [ "$status" -eq 2 ]
  run "$SCRIPT" some/image:tag --scanner unknown
  [ "$status" -eq 2 ]
  run "$SCRIPT" some/image:tag --timeout soon
  [ "$status" -eq 2 ]
}

@test "image-vuln-scan: a value-taking option given last exits 2 naming it" {
  run "$SCRIPT" some/image:tag --fail-on
  [ "$status" -eq 2 ]
  [[ "$output" == *"--fail-on requires a value"* ]]
}

@test "image-vuln-scan: an unknown --fail-on level is refused, any case is accepted" {
  run "$SCRIPT" img:1 --scanner trivy --fail-on hgih
  [ "$status" -eq 2 ]
  [[ "$output" == *"--fail-on"* ]]
  run "$SCRIPT" --dry-run img:1 --scanner trivy --fail-on HIGH
  [ "$status" -eq 0 ]
}

# getopt(3): "getopt() permutes the contents of argv as it scans", so a flag after TARGET is
# read as one before it; after -- it is an operand, and a second TARGET is refused.
@test "image-vuln-scan: --dry-run and --json-report after TARGET apply, as before it" {
  run "$SCRIPT" nginx:1.25 --dry-run --json-report="$REPORT"
  [ "$status" -eq 0 ]
  [ "$(jq -r .status "$REPORT")" = dry-run ]
  [ "$(jq -r .params.target "$REPORT")" = nginx:1.25 ]
  run "$SCRIPT" nginx:1.25 -- --dry-run
  [ "$status" -eq 2 ]
}

@test "image-vuln-scan: dry-run does not require scanner installed" {
  run "$SCRIPT" --dry-run --json-report="$REPORT" some/image:tag
  [ "$status" -eq 0 ]
  [ "$(jq -r .status "$REPORT")" = dry-run ]
}

@test "image-vuln-scan: one trivy finding at the threshold exits 1" {
  make_scanner trivy 0 '{"SchemaVersion": 2, "Results": [
    {"Target": "x", "Vulnerabilities": [{"VulnerabilityID": "CVE-1", "Severity": "HIGH"}]}]}'
  scan img:1 --scanner trivy --fail-on high
  [ "$status" -eq 1 ]
  [ "$(count high)" = 1 ]
  [ "$(count critical)" = 0 ]
  [ "$(jq -r .status "$REPORT")" = failure ]
}

@test "image-vuln-scan: findings below the threshold exit 0" {
  make_scanner trivy 0 '{"SchemaVersion": 2, "Results": [{"Target": "x", "Vulnerabilities": [
    {"Severity": "HIGH"}, {"Severity": "HIGH"}, {"Severity": "LOW"}]}]}'
  scan img:1 --scanner trivy
  [ "$status" -eq 0 ]
  [ "$(count high)" = 2 ]
  [ "$(count low)" = 1 ]
}

@test "image-vuln-scan: a trivy secret finding is not counted as a vulnerability" {
  make_scanner trivy 0 '{"SchemaVersion": 2, "Results": [{"Target": "app/secret.sh",
    "Class": "secret", "Secrets": [{"RuleID": "aws-access-key-id", "Severity": "CRITICAL"}]}]}'
  scan img:1 --scanner trivy
  [ "$status" -eq 0 ]
  [ "$(count critical)" = 0 ]
}

@test "image-vuln-scan: trivy is asked for vulnerabilities only" {
  make_scanner trivy 0 '{"SchemaVersion": 2}'
  scan img:1 --scanner trivy
  [ "$status" -eq 0 ]
  grep -qx -- '--scanners' "$TEST_TMPDIR/trivy.args"
  grep -qx -- 'vuln' "$TEST_TMPDIR/trivy.args"
}

@test "image-vuln-scan: grype related vulnerabilities are not counted again" {
  make_scanner grype 0 '{"matches": [{"vulnerability": {"id": "GHSA-1", "severity": "High"},
    "relatedVulnerabilities": [{"id": "CVE-1", "severity": "High"}]}]}'
  scan img:1 --scanner grype --fail-on critical
  [ "$status" -eq 0 ]
  [ "$(count high)" = 1 ]
}

@test "image-vuln-scan: a grype Critical (any case) counts once and fails" {
  make_scanner grype 0 '{"matches": [{"vulnerability": {"severity": "Critical"}}]}'
  scan img:1 --scanner grype
  [ "$status" -eq 1 ]
  [ "$(count critical)" = 1 ]
}

@test "image-vuln-scan: grype Negligible is counted under its own name" {
  make_scanner grype 0 '{"matches": [{"vulnerability": {"severity": "Negligible"}}]}'
  scan img:1 --scanner grype --fail-on low
  [ "$status" -eq 0 ]
  [ "$(count negligible)" = 1 ]
}

@test "image-vuln-scan: --ignore-unfixed reaches grype as --only-fixed" {
  make_scanner grype 0 '{"matches": []}'
  scan img:1 --scanner grype --ignore-unfixed
  [ "$status" -eq 0 ]
  grep -qx -- '--only-fixed' "$TEST_TMPDIR/grype.args"
}

@test "image-vuln-scan: --target fs gives grype a dir: source" {
  make_scanner grype 0 '{"matches": []}'
  scan "$TEST_TMPDIR" --scanner grype --target fs
  [ "$status" -eq 0 ]
  grep -qx -- "dir:$TEST_TMPDIR" "$TEST_TMPDIR/grype.args"
}

@test "image-vuln-scan: output that is not the scanner's JSON exits 2" {
  make_scanner trivy 0 'FATAL image not found'
  scan img:1 --scanner trivy
  [ "$status" -eq 2 ]
  [ "$(jq -r .status "$REPORT")" = failure ]
}

@test "image-vuln-scan: a JSON document of the wrong shape exits 2" {
  make_scanner grype 0 '{"Results": []}'
  scan img:1 --scanner grype
  [ "$status" -eq 2 ]
}

@test "image-vuln-scan: a severity neither tool documents exits 2" {
  make_scanner trivy 0 '{"SchemaVersion": 2, "Results": [{"Vulnerabilities": [
    {"Severity": "SEVERE"}]}]}'
  scan img:1 --scanner trivy
  [ "$status" -eq 2 ]
}

@test "image-vuln-scan: a scanner that exits non-zero is a failure, not a clean scan" {
  make_scanner trivy 1 '{"SchemaVersion": 2}'
  scan img:1 --scanner trivy
  [ "$status" -eq 2 ]
  [ "$(jq -r .status "$REPORT")" = failure ]
}

# GNU timeout: "If the command times out, and --preserve-status is not set, then exit with
# status 124" (timeout --help).
@test "image-vuln-scan: a scan stopped by timeout exits 2 and says it timed out" {
  make_scanner trivy 0 '{"SchemaVersion": 2}'
  stand_in timeout "$(printf 'exit 124\n')"
  scan img:1 --scanner trivy --timeout 5
  [ "$status" -eq 2 ]
  [[ "$(jq -r '.errors[0]' "$REPORT")" == *"timed out after 5s"* ]]
}

@test "image-vuln-scan: a scanner that exits 0 with no output is 'could not check' (exit 2)" {
  # An empty document is no scan result: jq reads no value from it and prints nothing, which
  # must not count as zero findings.
  stand_in trivy 'exit 0'
  scan --scanner trivy nginx:1.25
  [ "$status" -eq 2 ]
  [ "$(jq -r .status "$REPORT")" = failure ]
  [ "$(count critical)" = null ]
  stand_in grype 'printf "  \n\n"; exit 0'
  scan --scanner grype nginx:1.25
  [ "$status" -eq 2 ]
}

@test "image-vuln-scan: two JSON documents are not one scanner report (exit 2)" {
  make_scanner trivy 0 '{"SchemaVersion": 2, "Results": []} {"SchemaVersion": 2, "Results": []}'
  scan --scanner trivy nginx:1.25
  [ "$status" -eq 2 ]
}

@test "image-vuln-scan: without timeout(1), gtimeout bounds the scan (coreutils on macOS)" {
  make_scanner grype 0 '{"matches": []}'
  stand_in gtimeout 'while [[ $1 == -* ]]; do shift; done
shift
exec "$@"'
  system_path jq
  PATH="$TEST_TMPDIR/bin:$TEST_TMPDIR/sys" run "$SCRIPT" --json-report="$REPORT" --scanner grype \
    --timeout 7 nginx:1.25
  [ "$status" -eq 0 ]
  [ "$(argv_count gtimeout)" -eq 1 ]
  mapfile -t argv <"$TEST_TMPDIR/gtimeout.argv"
  [[ " ${argv[*]} " == *" 7 grype "* ]]
}

# jq(1) prints the counts and severities read from the scanner's report. Every number read
# from it is held to being an integer (the empty string is not zero), and the severities it
# prints to that number.

@test "image-vuln-scan: a jq that exits 0 printing nothing is status 2, not critical=0" {
  # Taken at its exit status, this jq gives "critical=0", exit 0, for one CRITICAL.
  make_scanner trivy 0 '{"SchemaVersion":2,"Results":[{"Vulnerabilities":[{"Severity":"CRITICAL"}]}]}'
  stand_in jq 'exit 0'
  scan img:1 --scanner trivy
  [ "$status" -eq 2 ]
  [[ "$output" != *"critical=0"* ]]
  [ "$(count critical)" != 0 ]
}

@test "image-vuln-scan: a jq that prints fewer severities than it counted is status 2" {
  make_scanner trivy 0 '{"SchemaVersion":2,"Results":[{"Vulnerabilities":[{"Severity":"CRITICAL"}]}]}'
  stand_in jq 'printf "1\n"'
  scan img:1 --scanner trivy
  [ "$status" -eq 2 ]
  [[ "$output" == *"1 finding"* ]]
}

@test "image-vuln-scan: control: the real jq counts the one CRITICAL" {
  make_scanner trivy 0 '{"SchemaVersion":2,"Results":[{"Vulnerabilities":[{"Severity":"CRITICAL"}]}]}'
  scan img:1 --scanner trivy
  [ "$status" -eq 1 ]
  [ "$(count critical)" = 1 ]
}
