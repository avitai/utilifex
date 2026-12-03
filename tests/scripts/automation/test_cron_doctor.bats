#!/usr/bin/env bats
# shellcheck disable=SC2034  # SCRIPT is read by the tests bats generates.
# Smoke tests for scripts/automation/cron-doctor.sh.

load '../../_helpers.bash'

setup() {
  utilifex_test_setup
  UTILIFEX_LOG_LEVEL=INFO
  export UTILIFEX_LOG_LEVEL
  SCRIPT="$UTILIFEX_REPO_ROOT/scripts/automation/cron-doctor.sh"
}

teardown() { utilifex_test_teardown; }

@test "cron-doctor: --help mentions --user/--root/--fail-on" {
  run "$SCRIPT" --help
  [ "$status" -eq 0 ]
  [[ "$output" == *"--user"* ]]
  [[ "$output" == *"--root"* ]]
  [[ "$output" == *"--fail-on"* ]]
}

@test "cron-doctor: empty fixture root reports zero lines" {
  mkdir -p "$TEST_TMPDIR/etc"
  run "$SCRIPT" --root "$TEST_TMPDIR" --json-report="$TEST_TMPDIR/r.json"
  [ "$status" -eq 0 ]
  [ -f "$TEST_TMPDIR/r.json" ]
  [[ "$(cat "$TEST_TMPDIR/r.json")" == *'"lines_checked": 0'* ]]
}

@test "cron-doctor: every-minute schedule produces a warning" {
  mkdir -p "$TEST_TMPDIR/etc"
  cat > "$TEST_TMPDIR/etc/crontab" <<'EOF'
SHELL=/bin/bash
* * * * * root /bin/echo hi
EOF
  run "$SCRIPT" --root "$TEST_TMPDIR" --fail-on warning \
    --json-report="$TEST_TMPDIR/r.json"
  [ "$status" -ne 0 ]
  [[ "$(cat "$TEST_TMPDIR/r.json")" == *"every-minute"* ]]
}

@test "cron-doctor: missing executable target surfaces an error" {
  mkdir -p "$TEST_TMPDIR/etc"
  cat > "$TEST_TMPDIR/etc/crontab" <<'EOF'
SHELL=/bin/bash
0 6 * * * root /usr/local/bin/this-does-not-exist
EOF
  run "$SCRIPT" --root "$TEST_TMPDIR" --json-report="$TEST_TMPDIR/r.json"
  [ "$status" -ne 0 ]
  [[ "$(cat "$TEST_TMPDIR/r.json")" == *"command not found on disk"* ]]
}

@test "cron-doctor: /tmp script command reports world-writable error" {
  mkdir -p "$TEST_TMPDIR/etc"
  cat > "$TEST_TMPDIR/etc/crontab" <<'EOF'
0 6 * * * root /tmp/scratch.sh
EOF
  run "$SCRIPT" --root "$TEST_TMPDIR" --json-report="$TEST_TMPDIR/r.json"
  [ "$status" -ne 0 ]
  [[ "$(cat "$TEST_TMPDIR/r.json")" == *"world-writable"* ]]
}

@test "cron-doctor: empty MAILTO emits a warning" {
  mkdir -p "$TEST_TMPDIR/etc"
  cat > "$TEST_TMPDIR/etc/crontab" <<'EOF'
MAILTO=""
0 6 * * * root /usr/bin/true
EOF
  run "$SCRIPT" --root "$TEST_TMPDIR" --fail-on warning \
    --json-report="$TEST_TMPDIR/r.json"
  [ "$status" -ne 0 ]
  [[ "$(cat "$TEST_TMPDIR/r.json")" == *"MAILTO is empty"* ]]
}

@test "cron-doctor: a mode 755 target is not reported world-writable" {
  mkdir -p "$TEST_TMPDIR/etc" "$TEST_TMPDIR/opt"
  printf '#!/bin/sh\n' > "$TEST_TMPDIR/opt/job.sh"
  chmod 755 "$TEST_TMPDIR/opt/job.sh"
  printf '0 6 * * * root /opt/job.sh\n' > "$TEST_TMPDIR/etc/crontab"
  run "$SCRIPT" --root "$TEST_TMPDIR" --json-report="$TEST_TMPDIR/r.json"
  [ "$status" -eq 0 ]
  [[ "$(cat "$TEST_TMPDIR/r.json")" != *"world-writable"* ]]
}

# Control: this passed before the mode came from file_mode as well.
@test "cron-doctor (control): a mode 757 target is reported world-writable" {
  mkdir -p "$TEST_TMPDIR/etc" "$TEST_TMPDIR/opt"
  printf '#!/bin/sh\n' > "$TEST_TMPDIR/opt/job.sh"
  chmod 757 "$TEST_TMPDIR/opt/job.sh"
  printf '0 6 * * * root /opt/job.sh\n' > "$TEST_TMPDIR/etc/crontab"
  run "$SCRIPT" --root "$TEST_TMPDIR" --json-report="$TEST_TMPDIR/r.json"
  [ "$status" -eq 1 ]
  [[ "$(cat "$TEST_TMPDIR/r.json")" == *"world-writable target: /opt/job.sh (mode 757)"* ]]
}

@test "cron-doctor: an @-shortcut line checks the command after the user field" {
  mkdir -p "$TEST_TMPDIR/etc"
  printf '@daily root /usr/local/bin/missing-job a b c d\n' > "$TEST_TMPDIR/etc/crontab"
  run "$SCRIPT" --root "$TEST_TMPDIR" --json-report="$TEST_TMPDIR/r.json"
  [ "$status" -eq 1 ]
  [[ "$(cat "$TEST_TMPDIR/r.json")" == *"command not found on disk: /usr/local/bin/missing-job"* ]]
  [[ "$output" != *"relative-path command"* ]]
}

@test "cron-doctor: an environment setting with spaces around = is not a schedule" {
  mkdir -p "$TEST_TMPDIR/etc"
  printf 'MAILTO = ""\nPATH = /usr/bin:/bin\n' > "$TEST_TMPDIR/etc/crontab"
  run "$SCRIPT" --root "$TEST_TMPDIR" --fail-on warning --json-report="$TEST_TMPDIR/r.json"
  [[ "$(cat "$TEST_TMPDIR/r.json")" == *"MAILTO is empty"* ]]
  [[ "$(cat "$TEST_TMPDIR/r.json")" != *"unparseable"* ]]
}

@test "cron-doctor: a crontab -l that fails is not reported as an empty crontab" {
  stand_in crontab "$(printf 'echo "must be privileged to use -u" >&2\nexit 1\n')"
  PATH="$TEST_TMPDIR/bin:$PATH" run "$SCRIPT" --user someone
  [ "$status" -eq 2 ]
  [[ "$output" == *"must be privileged to use -u"* ]]
}

# Control: crontab's "no crontab for USER" was already read as an empty crontab.
@test "cron-doctor (control): a user with no crontab is an empty scan" {
  stand_in crontab "$(printf 'echo "no crontab for someone" >&2\nexit 1\n')"
  PATH="$TEST_TMPDIR/bin:$PATH" run "$SCRIPT" --user someone
  [ "$status" -eq 0 ]
  [[ "$output" == *"files=0"* ]]
}

@test "cron-doctor: an unknown --fail-on level is a usage error" {
  mkdir -p "$TEST_TMPDIR/etc"
  run "$SCRIPT" --root "$TEST_TMPDIR" --fail-on warn
  [ "$status" -eq 2 ]
  [[ "$output" == *"--fail-on"* ]]
}

@test "cron-doctor: a symbolic link to a mode 755 target is not world-writable" {
  # A link's own mode is 777 on Linux; the mode that matters is its target's.
  mkdir -p "$TEST_TMPDIR/etc" "$TEST_TMPDIR/opt"
  printf '#!/bin/sh\n' >"$TEST_TMPDIR/opt/real.sh"
  chmod 755 "$TEST_TMPDIR/opt/real.sh"
  ln -s real.sh "$TEST_TMPDIR/opt/job.sh"
  printf '0 6 * * * root /opt/job.sh\n' >"$TEST_TMPDIR/etc/crontab"
  run "$SCRIPT" --root "$TEST_TMPDIR" --json-report="$TEST_TMPDIR/r.json"
  [ "$status" -eq 0 ]
  [[ "$(cat "$TEST_TMPDIR/r.json")" != *"world-writable"* ]]
}

@test "cron-doctor: a target whose mode cannot be read is status 2, not a pass" {
  mkdir -p "$TEST_TMPDIR/etc" "$TEST_TMPDIR/opt" "$TEST_TMPDIR/bin"
  printf '#!/bin/sh\n' >"$TEST_TMPDIR/opt/job.sh"
  chmod 755 "$TEST_TMPDIR/opt/job.sh"
  printf '0 6 * * * root /opt/job.sh\n' >"$TEST_TMPDIR/etc/crontab"
  stand_in stat "$(printf 'echo "stat: cannot stat" >&2\nexit 1\n')"
  PATH="$TEST_TMPDIR/bin:$PATH" run "$SCRIPT" --root "$TEST_TMPDIR" \
    --json-report="$TEST_TMPDIR/r.json"
  [ "$status" -eq 2 ]
  [[ "$(cat "$TEST_TMPDIR/r.json")" == *"mode"*"/opt/job.sh"* ]]
}

@test "cron-doctor: a tab-separated line is checked like a space-separated one" {
  # crontab(5): fields are separated by spaces or tabs.
  mkdir -p "$TEST_TMPDIR/etc"
  printf '0\t6\t*\t*\t*\troot\t/tmp/scratch.sh\n' >"$TEST_TMPDIR/etc/crontab"
  run "$SCRIPT" --root "$TEST_TMPDIR" --json-report="$TEST_TMPDIR/r.json"
  [ "$status" -eq 1 ]
  [[ "$(cat "$TEST_TMPDIR/r.json")" == *"command in /tmp/"* ]]
  [[ "$(cat "$TEST_TMPDIR/r.json")" != *"unparseable"* ]]
}

@test "cron-doctor: an unreadable crontab is status 2 after the others are scanned" {
  mkdir -p "$TEST_TMPDIR/etc/cron.d"
  printf '0 6 * * * root /tmp/scratch.sh\n' >"$TEST_TMPDIR/etc/crontab"
  printf '0 6 * * * root /usr/bin/true\n' >"$TEST_TMPDIR/etc/cron.d/locked"
  chmod 000 "$TEST_TMPDIR/etc/cron.d/locked"
  run "$SCRIPT" --root "$TEST_TMPDIR" --json-report="$TEST_TMPDIR/r.json"
  chmod 644 "$TEST_TMPDIR/etc/cron.d/locked"
  [ "$status" -eq 2 ]
  [[ "$(cat "$TEST_TMPDIR/r.json")" == *"command in /tmp/"* ]]
  [[ "$(cat "$TEST_TMPDIR/r.json")" == *"cannot read"*"locked"* ]]
}

@test "cron-doctor: an unreadable spool directory is status 2, not an empty one" {
  mkdir -p "$TEST_TMPDIR/var/spool/cron/crontabs"
  printf '* * * * * /usr/bin/true\n' >"$TEST_TMPDIR/var/spool/cron/crontabs/alice"
  chmod 000 "$TEST_TMPDIR/var/spool/cron/crontabs"
  run "$SCRIPT" --root "$TEST_TMPDIR" --json-report="$TEST_TMPDIR/r.json"
  chmod 755 "$TEST_TMPDIR/var/spool/cron/crontabs"
  [ "$status" -eq 2 ]
  [[ "$(cat "$TEST_TMPDIR/r.json")" == *"cannot read"*"crontabs"* ]]
}

@test "cron-doctor: an option given without its value is a usage error" {
  run "$SCRIPT" --user
  [ "$status" -eq 2 ]
  [[ "$output" == *"option --user requires a value"* ]]
}

@test "cron-doctor: a --root that does not exist is a usage error, not an empty scan" {
  run "$SCRIPT" --root "$TEST_TMPDIR/nonexistent" --json-report="$TEST_TMPDIR/r.json"
  [ "$status" -eq 2 ]
  [[ "$output" == *"$TEST_TMPDIR/nonexistent"* ]]
  [ ! -e "$TEST_TMPDIR/r.json" ] || [[ "$(cat "$TEST_TMPDIR/r.json")" != *'"status": "success"'* ]]
}

@test "cron-doctor: a --root that is a file is a usage error" {
  : >"$TEST_TMPDIR/afile"
  run "$SCRIPT" --root "$TEST_TMPDIR/afile"
  [ "$status" -eq 2 ]
  [[ "$output" == *"not a directory"* ]]
}
