#!/usr/bin/env bats
# shellcheck disable=SC2034  # SCRIPT, SRC and DST are read by the tests bats generates.
# Tests for scripts/backup/offsite-sync.sh. rclone and restic are replaced by stand-ins first on
# PATH that record their arguments, so no test touches a real remote or repository.

load '../../_helpers.bash'

setup() {
  utilifex_test_setup
  UTILIFEX_LOG_LEVEL=INFO
  export UTILIFEX_LOG_LEVEL
  SCRIPT="$UTILIFEX_REPO_ROOT/scripts/backup/offsite-sync.sh"
  SRC="$TEST_TMPDIR/src"
  DST="vault:bucket/repo"
  mkdir -p "$SRC" "$TEST_TMPDIR/bin"
  printf 'data' >"$SRC/pack-1"
  ARGV_LOG="$TEST_TMPDIR/argv.log"
  export ARGV_LOG
  # The stand-in rclone: `listremotes --long` prints FAKE_REMOTES; `lsf` prints FAKE_LSF;
  # `sync` records one argument per line and exits FAKE_RCLONE_RC.
  stand_in rclone "$(cat <<'EOF'
case "$1" in
  version) printf 'rclone v%s\n- os/type: linux\n' "${FAKE_RCLONE_VERSION-1.62.0}"; exit 0 ;;
  listremotes) printf '%b' "${FAKE_REMOTES-vault:    crypt\nplain:    s3\n}"; exit 0 ;;
  lsf) printf '%b' "${FAKE_LSF-}"; exit "${FAKE_LSF_RC:-0}" ;;
esac
printf 'rclone\n' >>"$ARGV_LOG"
printf '%s\n' "$@" >>"$ARGV_LOG"
exit "${FAKE_RCLONE_RC:-0}"
EOF
  )"
  stand_in restic "$(cat <<'EOF'
printf 'restic\n' >>"$ARGV_LOG"
printf '%s\n' "$@" >>"$ARGV_LOG"
exit "${FAKE_RESTIC_RC:-0}"
EOF
  )"
  PATH="$TEST_TMPDIR/bin:$PATH"
  export PATH
}

teardown() { utilifex_test_teardown; }

_argv() { cat "$ARGV_LOG"; }

@test "offsite-sync: --help names the safeguards" {
  run "$SCRIPT" --help
  [ "$status" -eq 0 ]
  [[ "$output" == *"--mode"* ]]
  [[ "$output" == *"--max-delete"* ]]
  [[ "$output" == *"--allow-empty-source"* ]]
}

@test "offsite-sync: missing --mode exits 2" {
  run "$SCRIPT" --src "$SRC" --dst "$DST"
  [ "$status" -eq 2 ]
}

@test "offsite-sync: invalid --mode exits 2" {
  run "$SCRIPT" --mode tarsnap --src "$SRC" --dst "$DST"
  [ "$status" -eq 2 ]
  [ ! -e "$ARGV_LOG" ]
}

@test "offsite-sync: an option given without its value exits 2" {
  run "$SCRIPT" --mode rclone --dst "$DST" --src
  [ "$status" -eq 2 ]
  [[ "$output" == *"option --src requires a value"* ]]
}

@test "offsite-sync: an empty source directory is refused and rclone sync never runs" {
  # rclone's manual: sync makes the "Destination ... updated to match source, including deleting
  # files if necessary". An empty source would empty the off-site copy.
  rm -f "$SRC/pack-1"
  run "$SCRIPT" --mode rclone --src "$SRC" --dst "$DST" --json-report="$TEST_TMPDIR/r.json"
  [ "$status" -eq 2 ]
  [[ "$output" == *"empty"* ]]
  [ ! -e "$ARGV_LOG" ]
  [[ "$(cat "$TEST_TMPDIR/r.json")" == *'"status": "failure"'* ]]
}

@test "offsite-sync: a missing source directory is refused" {
  run "$SCRIPT" --mode rclone --src "$TEST_TMPDIR/not-there" --dst "$DST"
  [ "$status" -eq 2 ]
  [ ! -e "$ARGV_LOG" ]
}

@test "offsite-sync: an empty remote source is refused, read with rclone lsf" {
  FAKE_LSF='' run "$SCRIPT" --mode rclone --src "other:bucket" --dst "$DST"
  [ "$status" -eq 2 ]
  [ ! -e "$ARGV_LOG" ]
  FAKE_LSF='pack-1\n' run "$SCRIPT" --mode rclone --src "other:bucket" --dst "$DST"
  [ "$status" -eq 0 ]
}

@test "offsite-sync: a source holding only empty directories is empty, and rclone sync never runs" {
  # A restic repository directory that lost its files keeps its data/ and snapshots/ tree. rclone
  # sync's manual: "Destination is updated to match source, including deleting files if
  # necessary", so a source with no files, whatever directories it keeps, would empty DST.
  rm -f "$SRC/pack-1"
  mkdir -p "$SRC/data/00" "$SRC/snapshots" "$SRC/keys"
  run "$SCRIPT" --mode rclone --src "$SRC" --dst "$DST"
  [ "$status" -eq 2 ]
  [[ "$output" == *"no files"* ]]
  [ ! -e "$ARGV_LOG" ]
  # One regular file at any depth makes it not empty.
  printf 'x' >"$SRC/data/00/pack"
  run "$SCRIPT" --mode rclone --src "$SRC" --dst "$DST"
  [ "$status" -eq 0 ]
  [[ "$(_argv)" == *"sync"* ]]
}

@test "offsite-sync: a source whose only entries are symbolic links is empty" {
  # rclone's local backend manual: "Normally rclone will ignore symlinks or junction points", so
  # a link is never copied to DST and is no evidence of a source that holds data.
  rm -f "$SRC/pack-1"
  printf 'x' >"$TEST_TMPDIR/outside"
  ln -s "$TEST_TMPDIR/outside" "$SRC/link"
  run "$SCRIPT" --mode rclone --src "$SRC" --dst "$DST"
  [ "$status" -eq 2 ]
  [ ! -e "$ARGV_LOG" ]
}

@test "offsite-sync: a remote source is judged from rclone's recursive file listing" {
  # rclone lsf's manual: "--files-only  Only list files", "-R, --recursive  Recurse into the
  # listing".
  FAKE_LSF='' run "$SCRIPT" --mode rclone --src "other:bucket" --dst "$DST"
  [ "$status" -eq 2 ]
  [ ! -e "$ARGV_LOG" ]
  mapfile -t argv <"$TEST_TMPDIR/rclone.argv"
  [[ " ${argv[*]} " == *" lsf "* ]]
  [[ " ${argv[*]} " == *" -R "* ]]
  [[ " ${argv[*]} " == *" --files-only "* ]]
}

@test "offsite-sync: --max-delete-size is refused on an rclone older than 1.62.0" {
  # rclone's changelog, v1.62.0 - 2023-03-14: "Add --max-delete-size a delete size threshold".
  FAKE_RCLONE_VERSION=1.60.1-DEV run "$SCRIPT" --mode rclone --src "$SRC" --dst "$DST" \
    --max-delete-size 2G
  [ "$status" -eq 2 ]
  [[ "$output" == *"1.62.0"* ]]
  [[ "$output" == *"1.60.1"* ]]
  [ ! -e "$ARGV_LOG" ]
  FAKE_RCLONE_VERSION=garbage run "$SCRIPT" --mode rclone --src "$SRC" --dst "$DST" \
    --max-delete-size 2G
  [ "$status" -eq 2 ]
  [ ! -e "$ARGV_LOG" ]
  FAKE_RCLONE_VERSION=1.62.0 run "$SCRIPT" --mode rclone --src "$SRC" --dst "$DST" \
    --max-delete-size 2G
  [ "$status" -eq 0 ]
  [[ "$(_argv)" == *$'\n--max-delete-size=2G\n'* ]]
  FAKE_RCLONE_VERSION=2.0.0 run "$SCRIPT" --mode rclone --src "$SRC" --dst "$DST" \
    --max-delete-size 2G
  [ "$status" -eq 0 ]
}

@test "offsite-sync: --allow-empty-source lets an empty source through" {
  rm -f "$SRC/pack-1"
  run "$SCRIPT" --mode rclone --src "$SRC" --dst "$DST" --allow-empty-source
  [ "$status" -eq 0 ]
  [[ "$(_argv)" == *"sync"* ]]
}

@test "offsite-sync: a missing --marker file is refused" {
  run "$SCRIPT" --mode rclone --src "$SRC" --dst "$DST" --marker .offsite-source
  [ "$status" -eq 2 ]
  [[ "$output" == *".offsite-source"* ]]
  [ ! -e "$ARGV_LOG" ]
  : >"$SRC/.offsite-source"
  run "$SCRIPT" --mode rclone --src "$SRC" --dst "$DST" --marker .offsite-source
  [ "$status" -eq 0 ]
}

@test "offsite-sync: rclone sync gets the default delete limit, delete-after and an end of options" {
  # rclone's documentation: "--max-delete int ... This tells rclone not to delete more than N
  # files. If that limit is exceeded then a fatal error will be generated". "--delete-after (the
  # default value) ... will only delete files if there have been no errors".
  run "$SCRIPT" --mode rclone --src "$SRC" --dst "$DST"
  [ "$status" -eq 0 ]
  mapfile -t argv <"$ARGV_LOG"
  [ "${argv[1]}" = "sync" ]
  [[ " ${argv[*]} " == *" --max-delete=500 "* ]]
  [[ " ${argv[*]} " == *" --delete-after "* ]]
  [[ " ${argv[*]} " != *"--max-delete-size"* ]]
  [ "${argv[-3]}" = "--" ]
  [ "${argv[-2]}" = "$SRC" ]
  [ "${argv[-1]}" = "$DST" ]
}

@test "offsite-sync: --max-delete and --max-delete-size reach rclone" {
  run "$SCRIPT" --mode rclone --src "$SRC" --dst "$DST" --max-delete 7 --max-delete-size 2G
  [ "$status" -eq 0 ]
  [[ "$(_argv)" == *$'\n--max-delete=7\n'* ]]
  [[ "$(_argv)" == *$'\n--max-delete-size=2G\n'* ]]
  run "$SCRIPT" --mode rclone --src "$SRC" --dst "$DST" --max-delete lots
  [ "$status" -eq 2 ]
}

@test "offsite-sync: --bwlimit reaches rclone as one argument" {
  run "$SCRIPT" --mode rclone --src "$SRC" --dst "$DST" --bwlimit 5M
  [ "$status" -eq 0 ]
  [[ "$(_argv)" == *$'\n--bwlimit=5M\n'* ]]
}

@test "offsite-sync: rclone --dry-run calls rclone's own dry run" {
  # rclone's documentation: "-n, --dry-run  Do a trial run with no permanent changes".
  run "$SCRIPT" --mode rclone --src "$SRC" --dst "$DST" --dry-run \
    --json-report="$TEST_TMPDIR/r.json"
  [ "$status" -eq 0 ]
  [[ "$(_argv)" == *$'\n--dry-run\n'* ]]
  [[ "$(cat "$TEST_TMPDIR/r.json")" == *'"status": "dry-run"'* ]]
  [[ "$(cat "$TEST_TMPDIR/r.json")" == *'"schema_version": 1'* ]]
  [[ "$(cat "$TEST_TMPDIR/r.json")" == *'"mode": "rclone"'* ]]
}

@test "offsite-sync: a destination that is not a crypt remote is refused" {
  run "$SCRIPT" --mode rclone --src "$SRC" --dst "plain:bucket"
  [ "$status" -eq 2 ]
  [[ "$output" == *"crypt"* ]]
  [ ! -e "$ARGV_LOG" ]
  run "$SCRIPT" --mode rclone --src "$SRC" --dst "$TEST_TMPDIR/local-dst"
  [ "$status" -eq 2 ]
  run "$SCRIPT" --mode rclone --src "$SRC" --dst "plain:bucket" --allow-unencrypted
  [ "$status" -eq 0 ]
}

@test "offsite-sync: a connection string on a crypt remote is refused unless unencrypted is allowed" {
  # The reviewer's case: `vault,type=local:PATH` passed the check, which read only the name
  # before ",", and the files landed as plain text (measured with rclone 1.60.1: `cr` of type
  # crypt in the configuration, `--dst cr,type=local:DIR` wrote the source file unencrypted).
  # rclone docs, "Connection strings": "These can apply to modify existing remotes as well as
  # create new remotes", so the configured type says nothing about what rclone will use.
  local spec
  for spec in "vault,type=local:$TEST_TMPDIR/plainout" 'vault,password=x:bucket'; do
    rm -f "$ARGV_LOG"
    run "$SCRIPT" --mode rclone --src "$SRC" --dst "$spec"
    [ "$status" -eq 2 ]
    [[ "$output" == *"connection string"* ]]
    [ ! -e "$ARGV_LOG" ]
  done
  run "$SCRIPT" --mode rclone --src "$SRC" --dst "vault,type=local:$TEST_TMPDIR/plainout" \
    --allow-unencrypted
  [ "$status" -eq 0 ]
}

@test "offsite-sync: an environment override of the crypt remote is refused unless allowed" {
  # rclone docs, "Config file": a remote's options can be set with RCLONE_CONFIG_<NAME>_<KEY>.
  # Measured with rclone 1.60.1: RCLONE_CONFIG_CR_TYPE=local left `listremotes --long` reading
  # "cr: crypt" while `rclone copy SRC cr:DIR` wrote the file unencrypted.
  RCLONE_CONFIG_VAULT_TYPE=local run "$SCRIPT" --mode rclone --src "$SRC" --dst "$DST"
  [ "$status" -eq 2 ]
  [[ "$output" == *"RCLONE_CONFIG_VAULT_TYPE"* ]]
  [ ! -e "$ARGV_LOG" ]
  RCLONE_CONFIG_VAULT_TYPE=local run "$SCRIPT" --mode rclone --src "$SRC" --dst "$DST" \
    --allow-unencrypted
  [ "$status" -eq 0 ]
}

@test "offsite-sync: a crypt remote whose name holds a space is accepted and checked" {
  # rclone docs, "Valid remote names": "May contain number, letter, _, -, . and space".
  FAKE_REMOTES='off site:    crypt\nplain s3:    s3\n' run "$SCRIPT" --mode rclone --src "$SRC" \
    --dst "off site:bucket"
  [ "$status" -eq 0 ]
  mapfile -t argv <"$ARGV_LOG"
  [ "${argv[-1]}" = "off site:bucket" ]
  rm -f "$ARGV_LOG"
  FAKE_REMOTES='off site:    crypt\nplain s3:    s3\n' run "$SCRIPT" --mode rclone --src "$SRC" \
    --dst "plain s3:bucket"
  [ "$status" -eq 2 ]
  [[ "$output" == *"not crypt"* ]]
  [ ! -e "$ARGV_LOG" ]
}

@test "offsite-sync: an rclone listremotes that prints nothing is not read as a crypt remote" {
  FAKE_REMOTES='' run "$SCRIPT" --mode rclone --src "$SRC" --dst "$DST"
  [ "$status" -eq 2 ]
  [ ! -e "$ARGV_LOG" ]
}

@test "offsite-sync: rclone's exit statuses are mapped by name" {
  FAKE_RCLONE_RC=7 run "$SCRIPT" --mode rclone --src "$SRC" --dst "$DST" \
    --json-report="$TEST_TMPDIR/r.json"
  [ "$status" -eq 2 ]
  [[ "$output" == *"fatal error"* ]]
  [[ "$(cat "$TEST_TMPDIR/r.json")" == *'"status": "failure"'* ]]
  FAKE_RCLONE_RC=3 run "$SCRIPT" --mode rclone --src "$SRC" --dst "$DST"
  [ "$status" -eq 2 ]
  [[ "$output" == *"directory not found"* ]]
  FAKE_RCLONE_RC=9 run "$SCRIPT" --mode rclone --src "$SRC" --dst "$DST"
  [ "$status" -eq 0 ]
  FAKE_RCLONE_RC=42 run "$SCRIPT" --mode rclone --src "$SRC" --dst "$DST"
  [ "$status" -eq 2 ]
  [[ "$output" == *"undocumented"* ]]
}

@test "offsite-sync: restic dry-run runs nothing and never passes --dry-run to copy" {
  # restic 0.16.4 `copy --dry-run` answers "unknown flag: --dry-run".
  mkdir -p "$TEST_TMPDIR/restic-src"
  : >"$TEST_TMPDIR/restic-src/config"
  run "$SCRIPT" --mode restic --src "$TEST_TMPDIR/restic-src" --dst "s3:host/bucket" --dry-run
  [ "$status" -eq 0 ]
  [[ "$output" == *"copy"* ]]
  [[ "$output" != *"--dry-run"* ]]
  [ ! -e "$ARGV_LOG" ]
}

@test "offsite-sync: restic copy is called with its source after the subcommand" {
  mkdir -p "$TEST_TMPDIR/restic-src"
  : >"$TEST_TMPDIR/restic-src/config"
  run "$SCRIPT" --mode restic --src "$TEST_TMPDIR/restic-src" --dst "s3:host/bucket" \
    --from-password-file "$TEST_TMPDIR/pw"
  [ "$status" -eq 0 ]
  mapfile -t argv <"$ARGV_LOG"
  [ "${argv[1]}" = "--repo=s3:host/bucket" ]
  [ "${argv[2]}" = "copy" ]
  [ "${argv[3]}" = "--from-repo=$TEST_TMPDIR/restic-src" ]
  [ "${argv[4]}" = "--from-password-file=$TEST_TMPDIR/pw" ]
}

@test "offsite-sync: a local restic source that is not a repository is refused" {
  run "$SCRIPT" --mode restic --src "$SRC" --dst "s3:host/bucket"
  [ "$status" -eq 2 ]
  [ ! -e "$ARGV_LOG" ]
}

@test "offsite-sync: restic's exit statuses are mapped by name" {
  mkdir -p "$TEST_TMPDIR/restic-src"
  : >"$TEST_TMPDIR/restic-src/config"
  FAKE_RESTIC_RC=12 run "$SCRIPT" --mode restic --src "$TEST_TMPDIR/restic-src" --dst "s3:h/b"
  [ "$status" -eq 2 ]
  [[ "$output" == *"wrong password"* ]]
  FAKE_RESTIC_RC=130 run "$SCRIPT" --mode restic --src "$TEST_TMPDIR/restic-src" --dst "s3:h/b"
  [ "$status" -eq 130 ]
  FAKE_RESTIC_RC=1 run "$SCRIPT" --mode restic --src "$TEST_TMPDIR/restic-src" --dst "s3:h/b"
  [ "$status" -eq 2 ]
}

# find(1) has no "--", and the GNU findutils manual (2.1) reads a starting point that begins with
# "-", or is "!", "(", ")" or ",", as the expression: `find -H -delete -type f` deletes. The
# script hands find "./SRC" instead.

@test "offsite-sync: a --src named -delete deletes nothing, even under --dry-run" {
  mkdir -p work/-delete
  printf 'data' >work/-delete/pack-1
  printf 'keep' >work/outside
  local before
  before="$(tree_snapshot work)"
  cd work
  run "$SCRIPT" --mode rclone --src=-delete --dst "$DST" --dry-run
  cd ..
  [ "$status" -eq 0 ]
  assert_equal "$(tree_snapshot work)" "$before"
}

@test "offsite-sync: a --src named like a find operator is judged on its own contents" {
  local name
  printf 'keep' >outside
  for name in '!' '('; do
    mkdir -- "./$name"
    rm -f "$ARGV_LOG"
    run "$SCRIPT" --mode rclone --src "$name" --dst "$DST"
    [ "$status" -eq 2 ]
    [[ "$output" == *"holds no files"* ]]
    [ ! -e "$ARGV_LOG" ]
    [ -e outside ]
  done
}

@test "offsite-sync: DRY_RUN=true in the environment is refused before rclone runs" {
  # bash read only "1" as a dry run, so "true" ran a real `rclone sync`; Python reads it as dry.
  local value
  for value in true yes on TRUE; do
    rm -f "$ARGV_LOG"
    DRY_RUN="$value" run "$SCRIPT" --mode rclone --src "$SRC" --dst "$DST"
    [ "$status" -eq 2 ]
    [[ "$output" == *DRY_RUN* ]]
    [ ! -e "$ARGV_LOG" ]
  done
}

# A host, user or remote name the tools hand to ssh must not read as an option (remote_refusal,
# lib/bash/targets.sh): restic's sftp backend and rsync start ssh with the host as an argument.

@test "offsite-sync: a source or destination whose host or remote begins with a dash is refused" {
  local spec
  for spec in '-oProxyCommand=touch MARKER:/x' 'sftp:-oProxyCommand=x:/repo' 'rclone:-x:dir'; do
    rm -f "$ARGV_LOG"
    run "$SCRIPT" --mode restic --src "$SRC" --dst "$spec"
    [ "$status" -eq 2 ]
    [[ "$output" == *'begins with "-"'* ]]
    [ ! -e "$ARGV_LOG" ]
  done
  run "$SCRIPT" --mode rclone --src '-remote:dir' --dst "$DST"
  [ "$status" -eq 2 ]
  [[ "$output" == *'begins with "-"'* ]]
  [ ! -e "$ARGV_LOG" ]
  [ ! -e "$TEST_TMPDIR/MARKER" ]
}

@test "offsite-sync: a local source with a colon after a slash is listed as a local directory" {
  # Read as a remote, it was listed with rclone lsf (here printing nothing) and refused as empty.
  mkdir -p "$TEST_TMPDIR/back:up"
  printf 'data' >"$TEST_TMPDIR/back:up/pack-1"
  run "$SCRIPT" --mode rclone --src "$TEST_TMPDIR/back:up" --dst "$DST"
  [ "$status" -eq 0 ]
  [[ "$(_argv)" == *$'\n'"$TEST_TMPDIR/back:up"$'\n'* ]]
}
