#!/usr/bin/env bats
# shellcheck disable=SC2034  # SCRIPT, REPO and SRC are read by the tests bats generates.
# Tests for scripts/backup/snapshot.sh. restic and borg are stand-ins first on PATH that record
# their arguments (borg is not installed on the development host), so no repository is touched.

load '../../_helpers.bash'

setup() {
  utilifex_test_setup
  UTILIFEX_LOG_LEVEL=INFO # _helpers defaults to ERROR; the tests assert on note() lines
  export UTILIFEX_LOG_LEVEL
  SCRIPT="$UTILIFEX_REPO_ROOT/scripts/backup/snapshot.sh"
  REPO="$TEST_TMPDIR/repo"
  SRC="$TEST_TMPDIR/source"
  mkdir -p "$REPO" "$SRC" "$TEST_TMPDIR/bin"
  echo hello >"$SRC/file.txt"
  ARGV_LOG="$TEST_TMPDIR/argv.log"
  export ARGV_LOG
  # Each stand-in writes "== TOOL SUBCOMMAND" and then one argument per line, and exits with
  # FAKE_<TOOL>_<SUBCOMMAND>_RC (0 when unset).
  local tool
  for tool in restic borg; do
    stand_in "$tool" "$(cat <<EOF
sub=""
for a in "\$@"; do
  case "\$a" in backup | forget | list | create | prune | compact | with-lock) sub="\$a"; break ;; esac
done
printf '== %s %s\n' "$tool" "\$sub" >>"\$ARGV_LOG"
printf '%s\n' "\$@" >>"\$ARGV_LOG"
var="FAKE_${tool^^}_\${sub^^}_RC"
var="\${var//-/_}"
exit "\${!var:-0}"
EOF
    )"
  done
  PATH="$TEST_TMPDIR/bin:$PATH"
  export PATH
}

teardown() { utilifex_test_teardown; }

# _call TOOL SUB: the arguments of the first TOOL SUB call, one per line.
_call() {
  local want="== $1 $2" line on=0
  while IFS= read -r line; do
    if [[ $line == "== "* ]]; then
      ((on == 1)) && return 0
      [[ $line == "$want" ]] && on=1
      continue
    fi
    ((on == 1)) && printf '%s\n' "$line"
  done <"$ARGV_LOG"
}

# _given TOOL SUB ARG: ARG is one whole argument of the first TOOL SUB call.
_given() { _call "$1" "$2" | /usr/bin/grep -qxF -- "$3"; }

_ran() { [[ -f $ARGV_LOG ]] && /usr/bin/grep -qx "== $1 $2" "$ARGV_LOG"; }

# _not_ran TOOL SUB: fails the test when TOOL SUB was called. A bare `! cmd` does not fail a
# bats test except as its last command.
_not_ran() {
  if _ran "$1" "$2"; then
    printf '%s %s ran, and should not have\n' "$1" "$2" >&2
    return 1
  fi
}

@test "snapshot: --help mentions tool/repo/source flags" {
  run "$SCRIPT" --help
  [ "$status" -eq 0 ]
  [[ "$output" == *"--tool"* ]]
  [[ "$output" == *"--repo"* ]]
  [[ "$output" == *"--source"* ]]
}

@test "snapshot: missing --tool exits 2" {
  run "$SCRIPT" --repo "$REPO" --source "$SRC"
  [ "$status" -eq 2 ]
}

@test "snapshot: invalid --tool value exits 2" {
  run "$SCRIPT" --tool kopia --repo "$REPO" --source "$SRC"
  [ "$status" -eq 2 ]
}

@test "snapshot: an option given without its value exits 2" {
  run "$SCRIPT" --tool restic --repo "$REPO" --source
  [ "$status" -eq 2 ]
  [[ "$output" == *"option --source requires a value"* ]]
}

@test "snapshot: a missing source is a usage error before any tool runs" {
  run "$SCRIPT" --tool restic --repo "$REPO" --source "$TEST_TMPDIR/nope"
  [ "$status" -eq 2 ]
  [ ! -e "$ARGV_LOG" ]
}

@test "snapshot: retention without --tag is refused" {
  run "$SCRIPT" --tool borg --repo "$REPO" --source "$SRC" --keep-daily 7
  [ "$status" -eq 2 ]
  [[ "$output" == *"--tag"* ]]
  [ ! -e "$ARGV_LOG" ]
}

@test "snapshot: a tag outside letters, digits, dot, dash and underscore is refused" {
  run "$SCRIPT" --tool restic --repo "$REPO" --source "$SRC" --tag 'a,b' --keep-daily 7
  [ "$status" -eq 2 ]
  run "$SCRIPT" --tool borg --repo "$REPO" --source "$SRC" --tag 'a*' --keep-daily 7
  [ "$status" -eq 2 ]
}

@test "snapshot: borg prune considers only this tag's archives" {
  # borg's prune documentation: "By default, prune applies to all archives in the repository
  # unless you restrict its operation to a subset of the archives using --glob-archives", and
  # "do not use foo* if you do not also want to match foobar": the glob spells the timestamp.
  run "$SCRIPT" --tool borg --repo "$REPO" --source "$SRC" --tag config --keep-daily 30
  [ "$status" -eq 0 ]
  prune="$(_call borg prune)"
  [[ "$prune" == *$'\n--glob-archives=config-????-??-??T??-??-??Z\n'* ]]
  [[ "$prune" == *$'\n--keep-daily=30\n'* ]]
  [[ "$prune" == *$'\n--\n'"$REPO" ]]
  _ran borg compact
}

@test "snapshot: borg archives are named TAG-TIMESTAMP, matching the prune glob" {
  run "$SCRIPT" --tool borg --repo "$REPO" --source "$SRC" --tag config
  [ "$status" -eq 0 ]
  create="$(_call borg create)"
  [[ "$create" =~ $'\n'"$REPO"::config-[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}-[0-9]{2}-[0-9]{2}Z$'\n'"$SRC" ]]
  [[ "$create" == *$'\n--\n'* ]]
}

@test "snapshot: restic forget considers only this tag, host and paths" {
  # restic's forget documentation: snapshots are grouped "by their host name and paths" and the
  # policy "is then applied to each group of snapshots individually"; "--host" and "--tag"
  # restrict which snapshots the policy processes. Without them, every backup set in the
  # repository is pruned by this run's policy.
  run "$SCRIPT" --tool restic --repo "$REPO" --source "$SRC" --tag laptop --keep-daily 7
  [ "$status" -eq 0 ]
  forget="$(_call restic forget)"
  [[ "$forget" == *$'\n--host='"$(uname -n)"$'\n'* ]]
  [[ "$forget" == *$'\n--path='"$SRC"$'\n'* ]]
  [[ "$forget" == *$'\n--tag=laptop\n'* ]]
  [[ "$forget" == *$'\n--keep-daily=7\n'* ]]
  [[ "$forget" == *$'\n--prune'* ]]
  backup="$(_call restic backup)"
  [[ "$backup" == *$'\n--host='"$(uname -n)"$'\n'* ]]
  [[ "$backup" == *$'\n--tag=laptop\n'* ]]
}

@test "snapshot: a relative --source reaches restic as an absolute path" {
  cd "$TEST_TMPDIR"
  run "$SCRIPT" --tool restic --repo "$REPO" --source source --tag t --keep-daily 1
  [ "$status" -eq 0 ]
  [[ "$(_call restic backup)" == *$'\n--\n'"$SRC" ]]
  [[ "$(_call restic forget)" == *$'\n--path='"$SRC"$'\n'* ]]
}

@test "snapshot: dry-run calls each tool's own dry run and never compacts" {
  run "$SCRIPT" --tool restic --repo "$REPO" --source "$SRC" --tag t --keep-daily 7 --dry-run \
    --json-report="$TEST_TMPDIR/r.json"
  [ "$status" -eq 0 ]
  _given restic backup --dry-run
  _given restic forget --dry-run
  [[ "$(_call restic forget)" != *"--prune"* ]]
  [[ "$(cat "$TEST_TMPDIR/r.json")" == *'"status": "dry-run"'* ]]
  [[ "$(cat "$TEST_TMPDIR/r.json")" == *'"schema_version": 1'* ]]
  : >"$ARGV_LOG"
  run "$SCRIPT" --tool borg --repo "$REPO" --source "$SRC" --tag t --keep-daily 7 --dry-run
  [ "$status" -eq 0 ]
  _given borg create --dry-run
  _given borg prune --dry-run
  _not_ran borg compact
}

@test "snapshot: an incomplete restic snapshot (exit 3) is status 2 and forget is skipped" {
  # restic backup --help: "Exit status is 3 if some source data could not be read (incomplete
  # snapshot created)."
  FAKE_RESTIC_BACKUP_RC=3 run "$SCRIPT" --tool restic --repo "$REPO" --source "$SRC" --tag t \
    --keep-daily 7 --json-report="$TEST_TMPDIR/r.json"
  [ "$status" -eq 2 ]
  [[ "$output" == *"incomplete"* ]]
  _not_ran restic forget
  [[ "$(cat "$TEST_TMPDIR/r.json")" == *'"status": "failure"'* ]]
}

@test "snapshot: restic's statuses are mapped by name" {
  FAKE_RESTIC_BACKUP_RC=12 run "$SCRIPT" --tool restic --repo "$REPO" --source "$SRC"
  [ "$status" -eq 2 ]
  [[ "$output" == *"wrong password"* ]]
  FAKE_RESTIC_BACKUP_RC=130 run "$SCRIPT" --tool restic --repo "$REPO" --source "$SRC"
  [ "$status" -eq 130 ]
  FAKE_RESTIC_FORGET_RC=3 run "$SCRIPT" --tool restic --repo "$REPO" --source "$SRC" --tag t \
    --keep-daily 1
  [ "$status" -eq 2 ]
  [[ "$output" == *"could not remove"* ]]
}

@test "snapshot: a borg warning (exit 1) is status 2 and prune is skipped" {
  # borg's general documentation: rc 1 is "generic warning (operation reached its normal end,
  # but there were warnings -- you should check the log". Files may be missing from the archive.
  FAKE_BORG_CREATE_RC=1 run "$SCRIPT" --tool borg --repo "$REPO" --source "$SRC" --tag t \
    --keep-daily 7
  [ "$status" -eq 2 ]
  [[ "$output" == *"warning"* ]]
  _not_ran borg prune
  FAKE_BORG_PRUNE_RC=2 run "$SCRIPT" --tool borg --repo "$REPO" --source "$SRC" --tag t \
    --keep-daily 7
  [ "$status" -eq 2 ]
  FAKE_BORG_CREATE_RC=143 run "$SCRIPT" --tool borg --repo "$REPO" --source "$SRC"
  [ "$status" -eq 130 ]
}

# Control: the script before this change also exited 2 here.
@test "snapshot (control): a missing tool is status 2" {
  rm -f "$TEST_TMPDIR/bin/borg"
  if PATH="/usr/bin:/bin" command -v borg >/dev/null; then
    skip "borg IS installed; this test only runs on hosts without borg"
  fi
  PATH="$TEST_TMPDIR/bin:$(system_dirs)" run "$SCRIPT" --tool borg --repo "$REPO" --source "$SRC"
  [ "$status" -eq 2 ]
  [[ "$output" == *"borg not installed"* ]]
}

@test "snapshot: --preflight aborts on a preflight finding (preflight exit 1)" {
  # The snapshot was not taken, so the run ends with status 2 whatever preflight found. Before
  # this change preflight exited 2 for a finding; now it exits 1, and this test is what holds the
  # snapshot back on a 1, which the old script let through as a warning.
  unset RESTIC_PASSWORD RESTIC_PASSWORD_FILE RESTIC_PASSWORD_COMMAND
  run "$SCRIPT" --tool restic --repo "$REPO" --source "$SRC" --preflight \
    --json-report="$TEST_TMPDIR/r.json"
  [ "$status" -eq 2 ]
  [[ "$output" == *"no password material"* ]]
  _not_ran restic backup
  [[ "$(cat "$TEST_TMPDIR/r.json")" == *'"status": "failure"'* ]]
}

@test "snapshot: --preflight aborts when preflight could not check (exit 2)" {
  FAKE_RESTIC_LIST_RC=1 RESTIC_PASSWORD=x run "$SCRIPT" --tool restic --repo "$REPO" \
    --source "$SRC" --preflight
  [ "$status" -eq 2 ]
  _not_ran restic backup
}

@test "snapshot: --preflight that passes lets the backup run" {
  RESTIC_PASSWORD=x run "$SCRIPT" --tool restic --repo "$REPO" --source "$SRC" --preflight
  [ "$status" -eq 0 ]
  _ran restic backup
}

@test "snapshot: a --source of -h is a source, never --help" {
  run "$SCRIPT" --tool restic --repo "$TEST_TMPDIR/repo" --source -h
  [[ "$output" != *"Usage:"* ]]
  [ "$status" -eq 2 ]
  [[ "$output" == *"-h"* ]]
}

@test "snapshot: --dry-run changes nothing in the repository, the sources or the working directory" {
  local before
  before="$(tree_snapshot "$TEST_TMPDIR")"
  run "$SCRIPT" --tool restic --repo "$REPO" --source "$SRC" --tag t --keep-daily 7 --dry-run
  [ "$status" -eq 0 ]
  # The stand-ins record their calls in $ARGV_LOG; the log goes under XDG_STATE_HOME.
  assert_equal "$(tree_snapshot "$TEST_TMPDIR" | grep -v -e argv -e '^/state')" \
    "$(printf '%s\n' "$before" | grep -v -e argv -e '^/state')"
}

# restic's sftp backend and borg start ssh with the repository's host as an argument, where a
# host beginning with "-" reads as an option (remote_refusal, lib/bash/targets.sh).

@test "snapshot: a --repo whose host or user begins with a dash is refused before any tool runs" {
  local tool spec
  for tool in restic borg; do
    for spec in 'sftp:-oProxyCommand=touch MARKER:/repo' 'ssh://-oX/repo' '-oX@host:repo'; do
      rm -f "$ARGV_LOG"
      run "$SCRIPT" --tool "$tool" --repo "$spec" --source "$SRC"
      [ "$status" -eq 2 ]
      [[ "$output" == *'begins with "-"'* ]]
      [ ! -e "$ARGV_LOG" ]
    done
  done
}
