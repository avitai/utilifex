#!/usr/bin/env bash
#
# Read a bats TAP report or the output of `pytest -rsx` on standard input, and fail when a test
# skipped for any other reason than the two below: a test that needs a tool requires it and fails
# without it, naming the remedy, so a skip for want of one (a bash older than 4.3, restic, jq)
# would let a runner without the tool pass for one that ran the test. The skips allowed are
# exactly these reasons, each matched whole, from its first character to its last:
#
#   "Linux only"                          off Linux, for a test of what only Linux has;
#   "TOOL IS installed; this test only runs on hosts without TOOL"
#                                          the same TOOL twice, where TOOL is installed
#                                          (command -v), for a test of what happens without it:
#                                          its counterpart ran.
#
# An expected failure (pytest's "XFAIL" line, -rx) is refused whatever its reason: a test
# expected to fail checks nothing.
set -Eeuo pipefail

report="$(cat)"
# Each skip's line, as the report shows it, and its reason.
lines=()
reasons=()
results=""
if grep -q -E '^(ok|not ok) ' <<<"$report"; then
  results="$(grep -c -E '^(ok|not ok) ' <<<"$report") tests"
  while IFS= read -r line; do
    lines+=("$line")
    reasons+=("${line#*# skip}")
  done < <(grep -E '^ok .*# skip' <<<"$report" || :) # grep's 1 is a report with no skip
elif summary="$(grep -E '^=+ .*[0-9]+ (passed|failed).* in [0-9.]+s' <<<"$report")"; then
  results="${summary//=/}"
  while IFS= read -r line; do
    lines+=("$line")
    reasons+=("$(sed -E 's/^SKIPPED \[[0-9]+\] [^ ]+:[0-9]+: //' <<<"$line")")
  done < <(grep -E '^SKIPPED \[[0-9]+\] ' <<<"$report" || :) # grep's 1 is a run with no skip
  while IFS= read -r line; do
    lines+=("$line")
    reasons+=("expected failure")
  done < <(grep -E '^XFAIL ' <<<"$report" || :) # grep's 1 is a run with no expected failure
fi
if [[ -z $results ]]; then
  echo "no test results on standard input"
  exit 1
fi

# allowed REASON: 0 when REASON is one of the skips above, true of this runner.
allowed() {
  local reason="${1# }"
  if [[ $reason == "Linux only" ]]; then
    [[ "$(uname -s)" != Linux ]]
    return
  fi
  if [[ $reason =~ ^([^[:space:]]+)\ IS\ installed\;\ this\ test\ only\ runs\ on\ hosts\ without\ ([^[:space:]]+)$ ]]; then
    [[ ${BASH_REMATCH[1]} == "${BASH_REMATCH[2]}" ]] || return 1
    command -v -- "${BASH_REMATCH[1]}" >/dev/null
    return
  fi
  return 1
}

refused=()
for i in "${!reasons[@]}"; do
  allowed "${reasons[$i]}" || refused+=("${lines[$i]}") # collected, then reported below
done

echo "${results# }, ${#reasons[@]} skipped"
if ((${#refused[@]} > 0)); then
  echo "skipped for want of a tool; install it on this runner:"
  printf '%s\n' "${refused[@]}"
  exit 1
fi
