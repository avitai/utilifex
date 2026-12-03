#!/usr/bin/env bats
# shellcheck disable=SC2034  # SCRIPT is read by the tests bats generates.
# Smoke tests for scripts/automation/deploy-preflight.sh.

load '../../_helpers.bash'

setup() {
  utilifex_test_setup
  UTILIFEX_LOG_LEVEL=INFO
  export UTILIFEX_LOG_LEVEL
  SCRIPT="$UTILIFEX_REPO_ROOT/scripts/automation/deploy-preflight.sh"
}

teardown() { utilifex_test_teardown; }

@test "deploy-preflight: --help mentions spec syntax" {
  run "$SCRIPT" --help
  [ "$status" -eq 0 ]
  [[ "$output" == *"--spec"* ]]
  [[ "$output" == *"disk PATH MEGABYTES"* ]]
}

@test "deploy-preflight: missing spec errors" {
  run "$SCRIPT"
  [ "$status" -eq 2 ]
}

@test "deploy-preflight: nonexistent spec errors" {
  run "$SCRIPT" --spec "$TEST_TMPDIR/missing.spec"
  [ "$status" -eq 2 ]
}

@test "deploy-preflight: trivial spec passes against the host" {
  cat > "$TEST_TMPDIR/p.spec" <<'EOF'
# trivial
disk /tmp 1
mem 1
cmd bash
dir /tmp writable
EOF
  run "$SCRIPT" --spec "$TEST_TMPDIR/p.spec" \
    --json-report="$TEST_TMPDIR/r.json"
  [ "$status" -eq 0 ]
  [[ "$(cat "$TEST_TMPDIR/r.json")" == *'"failed": 0'* ]]
}

@test "deploy-preflight: missing command fails the spec" {
  cat > "$TEST_TMPDIR/p.spec" <<'EOF'
cmd this-binary-cannot-possibly-exist-anywhere
EOF
  run "$SCRIPT" --spec "$TEST_TMPDIR/p.spec" \
    --json-report="$TEST_TMPDIR/r.json"
  [ "$status" -eq 1 ]
  [[ "$(cat "$TEST_TMPDIR/r.json")" == *"not found on \\u0024PATH"* ]] || \
    [[ "$(cat "$TEST_TMPDIR/r.json")" == *"\$PATH"* ]]
}

@test "deploy-preflight: dry-run reports without scanning" {
  cat > "$TEST_TMPDIR/p.spec" <<'EOF'
cmd ls
EOF
  run "$SCRIPT" --spec "$TEST_TMPDIR/p.spec" --dry-run \
    --json-report="$TEST_TMPDIR/r.json"
  [ "$status" -eq 0 ]
  [[ "$(cat "$TEST_TMPDIR/r.json")" == *'"status": "dry-run"'* ]]
}

@test "deploy-preflight: a disk or mem check without a threshold is an invalid spec (exit 2)" {
  # Nothing was checked against the host: an invalid spec is not a failed check.
  printf 'cmd bash\ndisk /tmp\nmem\n' >"$TEST_TMPDIR/p.spec"
  run "$SCRIPT" --spec "$TEST_TMPDIR/p.spec" --json-report="$TEST_TMPDIR/r.json"
  [ "$status" -eq 2 ]
  [[ "$output" == *"disk: threshold must be a whole number of megabytes"* ]]
  [[ "$output" == *"mem: threshold must be a whole number of megabytes"* ]]
  [[ "$output" != *"PASS cmd"* ]]
}

@test "deploy-preflight: an ss that fails is status 2, not a passed closed-port check" {
  linux_only
  stand_in ss "$(printf 'echo "ss: boom" >&2\nexit 1\n')"
  printf 'port closed 22\n' > "$TEST_TMPDIR/p.spec"
  PATH="$TEST_TMPDIR/bin:$PATH" run "$SCRIPT" --spec "$TEST_TMPDIR/p.spec"
  [ "$status" -eq 2 ]
  [[ "$output" == *"could not list listening sockets"* ]]
}

# What `ss -ltn` (iproute2 6.1.0) prints first, measured, rows or none: the column header.
SS_HEADER='State  Recv-Q Send-Q Local Address:Port  Peer Address:PortProcess'

@test "deploy-preflight: an ss that exits 0 printing nothing is status 2, not a closed port" {
  # The reviewer's case: "PASS port: 22/tcp is closed as required", exit 0.
  linux_only
  stand_in ss 'exit 0'
  printf 'port closed 22\n' >"$TEST_TMPDIR/p.spec"
  PATH="$TEST_TMPDIR/bin:$PATH" run "$SCRIPT" --spec "$TEST_TMPDIR/p.spec"
  [ "$status" -eq 2 ]
  [[ "$output" == *"no column header"* ]]
  [[ "$output" != *"PASS"* ]]
}

@test "deploy-preflight: an ss listing without its header is status 2, not a closed port" {
  linux_only
  stand_in ss 'echo "something else entirely"
echo "LISTEN 0 4096 0.0.0.0:443 0.0.0.0:*"'
  printf 'port closed 22\n' >"$TEST_TMPDIR/p.spec"
  PATH="$TEST_TMPDIR/bin:$PATH" run "$SCRIPT" --spec "$TEST_TMPDIR/p.spec"
  [ "$status" -eq 2 ]
  [[ "$output" != *"PASS"* ]]
}

@test "deploy-preflight: an ss row that is not a listening socket is status 2" {
  linux_only
  stand_in ss "printf '%s\n' '$SS_HEADER' 'garbage'"
  printf 'port closed 22\n' >"$TEST_TMPDIR/p.spec"
  PATH="$TEST_TMPDIR/bin:$PATH" run "$SCRIPT" --spec "$TEST_TMPDIR/p.spec"
  [ "$status" -eq 2 ]
  [[ "$output" == *"garbage"* ]]
  [[ "$output" != *"PASS"* ]]
}

@test "deploy-preflight: an ss header with no rows is no listener: closed passes, open fails" {
  # Measured: `ss -ltn 'sport = :1'` prints the header line alone.
  linux_only
  stand_in ss "printf '%s\n' '$SS_HEADER'"
  printf 'port closed 22\n' >"$TEST_TMPDIR/p.spec"
  PATH="$TEST_TMPDIR/bin:$PATH" run "$SCRIPT" --spec "$TEST_TMPDIR/p.spec"
  [ "$status" -eq 0 ]
  [[ "$output" == *"22/tcp is closed as required"* ]]
  printf 'port open 22\n' >"$TEST_TMPDIR/p.spec"
  PATH="$TEST_TMPDIR/bin:$PATH" run "$SCRIPT" --spec "$TEST_TMPDIR/p.spec"
  [ "$status" -eq 1 ]
}

@test "deploy-preflight: Linux netstat's listing is read past its first line to its header" {
  # Measured, net-tools netstat -ltn: "Active Internet connections (only servers)", then the
  # column header, then the rows.
  linux_only
  stand_in netstat 'echo "Active Internet connections (only servers)"
echo "Proto Recv-Q Send-Q Local Address           Foreign Address         State"
echo "tcp        0      0 0.0.0.0:22              0.0.0.0:*               LISTEN"'
  # A PATH without ss, so netstat is the one asked.
  system_path awk
  printf 'port open 22\nport closed 23\n' >"$TEST_TMPDIR/p.spec"
  run env PATH="$TEST_TMPDIR/bin:$TEST_TMPDIR/sys" "$SCRIPT" --spec "$TEST_TMPDIR/p.spec"
  [ "$status" -eq 0 ]
  [[ "$output" == *"22/tcp is listening as required"* ]]
  [[ "$output" == *"23/tcp is closed as required"* ]]
}

@test "deploy-preflight: a macOS netstat that prints nothing is status 2, not a closed port" {
  # Apple's netstat.tproj/inet.c prints "Active Internet connections" and the column header
  # "when the first matching entry is found": with no TCP socket it prints nothing, which
  # cannot be told from a listing that did not run.
  _darwin
  stand_in netstat 'exit 0'
  printf 'port closed 22\n' >"$TEST_TMPDIR/p.spec"
  PATH="$TEST_TMPDIR/bin:$PATH" run "$SCRIPT" --spec "$TEST_TMPDIR/p.spec"
  [ "$status" -eq 2 ]
  [[ "$output" != *"PASS"* ]]
}

@test "deploy-preflight: cmd names an executable on PATH, never a builtin or the script's function" {
  # `command -v` answers for the script's own functions (note, report_init) and for builtins;
  # bash's `type -P` "forces a PATH search for each NAME". The builtin is `readonly`, one of the
  # "special built-in utilities" of POSIX (XCU, Shell Command Language), which have no file
  # form: `cd` is a regular utility, and macOS ships /usr/bin/cd, which `cmd cd` rightly finds.
  [ -z "$(type -P readonly)" ]
  local name
  for name in note report_init readonly _pass; do
    printf 'cmd %s\n' "$name" >"$TEST_TMPDIR/p.spec"
    run "$SCRIPT" --spec "$TEST_TMPDIR/p.spec"
    [ "$status" -eq 1 ] || {
      printf 'passed: %s\n' "$name" >&2
      return 1
    }
    [[ "$output" == *"'$name' not found on \$PATH"* ]]
  done
}

@test "deploy-preflight: a listening port is found in a long ss listing" {
  linux_only
  stand_in ss "$(cat <<'SS'
echo "State  Recv-Q Send-Q Local Address:Port  Peer Address:PortProcess"
echo "LISTEN 0 4096 0.0.0.0:443 0.0.0.0:*"
i=0
while [ $i -lt 20000 ]; do
  echo "LISTEN 0 4096 127.0.0.1:$((20000 + i % 40000)) 0.0.0.0:*"
  i=$((i + 1))
done
SS
  )"
  printf 'port open 443\n' > "$TEST_TMPDIR/p.spec"
  PATH="$TEST_TMPDIR/bin:$PATH" run "$SCRIPT" --spec "$TEST_TMPDIR/p.spec"
  [ "$status" -eq 0 ]
  [[ "$output" == *"443/tcp is listening as required"* ]]
}

@test "deploy-preflight: free disk space is read in 1024-byte units" {
  # POSIX df reports 512-byte blocks unless -k is given (GNU df does so under
  # POSIXLY_CORRECT, BSD df always). This stand-in follows that rule.
  stand_in df "$(cat <<'DF'
unit=512
for a in "$@"; do [ "$a" = "-Pk" ] || [ "$a" = "-k" ] && unit=1024; done
if [ "$unit" = 1024 ]; then
  echo "Filesystem 1024-blocks Used Available Capacity Mounted on"
  echo "/dev/x 4194304 2097152 2097152 50% /"
else
  echo "Filesystem 512-blocks Used Available Capacity Mounted on"
  echo "/dev/x 8388608 4194304 4194304 50% /"
fi
DF
  )"
  printf 'disk /tmp 1\n' > "$TEST_TMPDIR/p.spec"
  PATH="$TEST_TMPDIR/bin:$PATH" run "$SCRIPT" --spec "$TEST_TMPDIR/p.spec"
  [ "$status" -eq 0 ]
  [[ "$output" == *"/tmp has 2048MB free"* ]]
}

@test "deploy-preflight: a port check without a port number is an invalid spec (exit 2)" {
  printf 'port closed\n' > "$TEST_TMPDIR/p.spec"
  run "$SCRIPT" --spec "$TEST_TMPDIR/p.spec"
  [ "$status" -eq 2 ]
  [[ "$output" == *"port must be a number"* ]]
}

# _darwin: a uname first on PATH that reports Darwin, so the script takes its macOS branch.
_darwin() {
  stand_in uname "$(printf 'echo Darwin\n')"
}

@test "deploy-preflight: macOS ports come from netstat -an -p tcp, LISTEN lines only" {
  # macOS netstat(1) has no -l; it prints the local address as host.port, "*.443".
  _darwin
  stand_in netstat "$(cat <<'NS'
[ "$*" = "-an -p tcp" ] || { echo "netstat: unexpected arguments: $*" >&2; exit 64; }
echo "Active Internet connections (including servers)"
echo "Proto Recv-Q Send-Q  Local Address          Foreign Address        (state)"
echo "tcp4       0      0  *.443                  *.*                    LISTEN"
echo "tcp4       0      0  10.0.0.5.25            1.2.3.4.51000          ESTABLISHED"
echo "tcp6       0      0  ::1.8080               *.*                    LISTEN"
NS
  )"
  printf 'port open 443\nport closed 25\nport open 8080\nport closed 4430\n' >"$TEST_TMPDIR/p.spec"
  PATH="$TEST_TMPDIR/bin:$PATH" run "$SCRIPT" --spec "$TEST_TMPDIR/p.spec"
  [ "$status" -eq 0 ]
  [[ "$output" == *"443/tcp is listening as required"* ]]
  [[ "$output" == *"25/tcp is closed as required"* ]]
}

@test "deploy-preflight: macOS memory uses vm_stat's own page size" {
  # vm_stat(1) prints its page size in its first line: 16384 on Apple silicon.
  _darwin
  stand_in vm_stat "$(cat <<'VM'
echo "Mach Virtual Memory Statistics: (page size of 16384 bytes)"
echo "Pages free:                                 1000."
echo "Pages active:                               5000."
echo "Pages inactive:                             1048."
VM
  )"
  printf 'mem 32\n' >"$TEST_TMPDIR/p.spec"
  PATH="$TEST_TMPDIR/bin:$PATH" run "$SCRIPT" --spec "$TEST_TMPDIR/p.spec"
  [ "$status" -eq 0 ]
  [[ "$output" == *"mem: 32MB available"* ]]
  printf 'mem 33\n' >"$TEST_TMPDIR/p.spec"
  PATH="$TEST_TMPDIR/bin:$PATH" run "$SCRIPT" --spec "$TEST_TMPDIR/p.spec"
  [ "$status" -eq 1 ]
}

@test "deploy-preflight: memory that cannot be read is status 2, not 0 MB free" {
  _darwin
  stand_in vm_stat "$(printf 'exit 1\n')"
  printf 'mem 1\n' >"$TEST_TMPDIR/p.spec"
  PATH="$TEST_TMPDIR/bin:$PATH" run "$SCRIPT" --spec "$TEST_TMPDIR/p.spec"
  [ "$status" -eq 2 ]
}

@test "deploy-preflight: a df that fails is status 2" {
  stand_in df "$(printf 'echo "df: boom" >&2\nexit 1\n')"
  printf 'disk /tmp 1\n' >"$TEST_TMPDIR/p.spec"
  PATH="$TEST_TMPDIR/bin:$PATH" run "$SCRIPT" --spec "$TEST_TMPDIR/p.spec"
  [ "$status" -eq 2 ]
}

@test "deploy-preflight: an unknown check type or an extra field is an invalid spec" {
  printf 'cmd bash\nnetwork up\n' >"$TEST_TMPDIR/p.spec"
  run "$SCRIPT" --spec "$TEST_TMPDIR/p.spec"
  [ "$status" -eq 2 ]
  [[ "$output" == *"unknown check type 'network'"* ]]
  printf 'disk /tmp 1 extra\n' >"$TEST_TMPDIR/p.spec"
  run "$SCRIPT" --spec "$TEST_TMPDIR/p.spec"
  [ "$status" -eq 2 ]
}

@test "deploy-preflight: an option given without its value is a usage error" {
  run "$SCRIPT" --spec
  [ "$status" -eq 2 ]
  [[ "$output" == *"option --spec requires a value"* ]]
}

# POSIX df -P writes one line per file system, "%s %d %d %d %d%% %s\n": <file system name>,
# <total space>, <space used>, <space free>, <percentage used>, <file system root>. The name and
# the root may hold spaces (a mount of "my disk" at "/mnt/my disk"), so the free space is read
# as the number before the percentage, counted from the end of the line, not as field 4.

@test "deploy-preflight: free space is read past a file system name and a root holding spaces" {
  stand_in df 'echo "Filesystem 1024-blocks Used Available Capacity Mounted on"
echo "my shared disk 4194304 2097152 3145728 40% /mnt/my disk"'
  printf 'disk /tmp 1\n' >"$TEST_TMPDIR/p.spec"
  PATH="$TEST_TMPDIR/bin:$PATH" run "$SCRIPT" --spec "$TEST_TMPDIR/p.spec"
  [ "$status" -eq 0 ]
  [[ "$output" == *"/tmp has 3072MB free"* ]]
}

@test "deploy-preflight: a df line that holds no free-space number is status 2, not 0 MB free" {
  # The guard before the arithmetic: a value that is not a number is never read as one.
  stand_in df 'echo "Filesystem 1024-blocks Used Available Capacity Mounted on"
echo "/dev/x - - - - /"'
  printf 'disk /tmp 1\n' >"$TEST_TMPDIR/p.spec"
  PATH="$TEST_TMPDIR/bin:$PATH" run "$SCRIPT" --spec "$TEST_TMPDIR/p.spec" \
    --json-report="$TEST_TMPDIR/r.json"
  [ "$status" -eq 2 ]
  [[ "$output" == *"could not read the free space of /tmp"* ]]
  [[ "$(cat "$TEST_TMPDIR/r.json")" == *'"not_checked": 1'* ]]
}
