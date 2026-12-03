# shellcheck shell=bash
#
# sampling.sh: take a sample every INTERVAL seconds for DURATION seconds.
#
# Idempotent. Needs args.sh (is_number) and log.sh (fail, which needs json.sh).
# One sample at the start, then one every INTERVAL seconds while the time elapsed stays
# within DURATION: floor(DURATION / INTERVAL) + 1 samples. Counting intervals needs no
# sub-second clock, which bash 4.3 lacks, and reads no clock at all.
#
# API:
#   sampling_validate DURATION INTERVAL
#       fail (exit 2) naming --duration or --interval unless both are numbers of seconds
#       (is_number: 5, 0.5, .5) and INTERVAL is more than 0. Never evaluates either value.
#   sampling_run DURATION INTERVAL CALLBACK
#       Call CALLBACK SEQ for SEQ 1, 2, ..., sleeping INTERVAL between two calls and never
#       after the last, until the count is reached or CALLBACK sets SAMPLING_STOPPED=1.
#       Call sampling_validate first.

[[ -n ${_UTILIFEX_SAMPLING_LOADED:-} ]] && return 0
_UTILIFEX_SAMPLING_LOADED=1

SAMPLING_STOPPED=0

sampling_validate() {
  is_number "$1" || fail "--duration must be a number of seconds, got: $1"
  is_number "$2" || fail "--interval must be a number of seconds, got: $2"
  [[ $2 =~ [1-9] ]] || fail "--interval must be more than 0, got: $2"
}

sampling_run() {
  local duration="$1" interval="$2" callback="$3" count k
  # The small term absorbs a quotient such as 0.3 / 0.1 that binary floating point puts
  # just below a whole number.
  count="$(awk -v d="$duration" -v i="$interval" 'BEGIN { printf "%d\n", int(d / i + 1e-9) + 1 }')" ||
    fail "could not compute the number of samples"
  if ! is_integer "$count" || ((10#$count == 0)); then
    fail "could not compute the number of samples, got: $count"
  fi
  SAMPLING_STOPPED=0
  for ((k = 1; k <= count; k++)); do
    "$callback" "$k"
    ((SAMPLING_STOPPED == 0)) || return 0
    ((k == count)) || sleep "$interval"
  done
}
