# shellcheck shell=bash
#
# tests/setup_suite.bash: bats runs setup_suite once, before the first test, in a run given this
# directory: `bats -r tests`, which `make test-bash` and CI's test-bash job run. A run of the
# whole suite whose tests drive a development prerequisite this machine lacks stops there, with
# one report naming each one missing and the command that installs it, instead of failing test
# by test. A run given one file or another directory does not read this file, so a test file
# runs on any machine that has what that file's tests drive.

# shellcheck source=tests/_helpers.bash
. "${BASH_SOURCE[0]%/*}/_helpers.bash"

setup_suite() {
  utilifex_check_prerequisites bats
}
