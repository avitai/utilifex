#!/usr/bin/env bats
# shellcheck disable=SC2034

load '../../_helpers.bash'

setup() {
  utilifex_test_setup
  UTILIFEX_LOG_LEVEL=INFO
  export UTILIFEX_LOG_LEVEL
  SCRIPT="$UTILIFEX_REPO_ROOT/scripts/security/sshd-config-auditor.sh"
  CONFIG="$TEST_TMPDIR/sshd_config"
}

teardown() { utilifex_test_teardown; }

# Algorithm lines inside the allow-list, so a fixture judges only what it is about.
hardened_algorithms() {
  cat <<'ALGORITHMS'
KexAlgorithms sntrup761x25519-sha512@openssh.com,curve25519-sha256
Ciphers chacha20-poly1305@openssh.com,aes256-gcm@openssh.com
MACs hmac-sha2-256-etm@openssh.com,hmac-sha2-512-etm@openssh.com
HostKeyAlgorithms ssh-ed25519,rsa-sha2-512
ALGORITHMS
}

# Policy lines every fixture below shares, apart from the line under test.
hardened_policy() {
  cat <<'POLICY'
PermitRootLogin no
PermitEmptyPasswords no
X11Forwarding no
POLICY
}

# audit: run the auditor on $CONFIG reading the file itself (--no-sshd), with a
# report in $TEST_TMPDIR/r.json. A test marked "(control)" checks behaviour the script
# had before --no-sshd existed.
audit() {
  run "$SCRIPT" --config "$CONFIG" --no-sshd --json-report="$TEST_TMPDIR/r.json"
}

report() { cat "$TEST_TMPDIR/r.json"; }

@test "sshd-config-auditor: --help mentions allow-list (control)" {
  run "$SCRIPT" --help
  [ "$status" -eq 0 ]
  [[ "$output" == *"--config"* ]]
  [[ "$output" == *"sshd"* ]]
}

@test "sshd-config-auditor: nonexistent config exits 2 (control)" {
  run "$SCRIPT" --config "$TEST_TMPDIR/no_such_file" --no-sshd
  [ "$status" -eq 2 ]
}

@test "sshd-config-auditor: --config without a value exits 2 with a message" {
  run "$SCRIPT" --config
  [ "$status" -eq 2 ]
  [[ "$output" == *"--config requires a value"* ]]
}

@test "sshd-config-auditor: hardened fixture has no errors" {
  {
    hardened_policy
    printf 'PasswordAuthentication no\nKbdInteractiveAuthentication no\n'
    hardened_algorithms
  } >"$CONFIG"
  audit
  [ "$status" -eq 0 ]
  [[ "$(report)" == *'"errors": 0'* ]]
}

@test "sshd-config-auditor: weak kex flags error (control)" {
  {
    hardened_policy
    printf 'PasswordAuthentication no\nKbdInteractiveAuthentication no\n'
    printf 'KexAlgorithms diffie-hellman-group1-sha1\n'
    hardened_algorithms
  } >"$CONFIG"
  audit
  [ "$status" -eq 1 ]
  [[ "$(report)" == *"diffie-hellman-group1-sha1"* ]]
}

@test "sshd-config-auditor: weak cipher (CBC) flags error (control)" {
  {
    hardened_policy
    printf 'PasswordAuthentication no\nKbdInteractiveAuthentication no\n'
    printf 'Ciphers aes128-cbc,aes256-gcm@openssh.com\n'
    hardened_algorithms
  } >"$CONFIG"
  audit
  [ "$status" -eq 1 ]
  [[ "$(report)" == *"aes128-cbc"* ]]
}

@test "sshd-config-auditor: PermitRootLogin yes flags error (control)" {
  {
    printf 'PermitRootLogin yes\nPasswordAuthentication no\nKbdInteractiveAuthentication no\n'
    hardened_algorithms
  } >"$CONFIG"
  audit
  [ "$status" -eq 1 ]
  [[ "$(report)" == *"PermitRootLogin=yes"* ]]
}

@test "sshd-config-auditor: PasswordAuthentication yes flags error (control)" {
  {
    hardened_policy
    printf 'PasswordAuthentication yes\nKbdInteractiveAuthentication no\n'
    hardened_algorithms
  } >"$CONFIG"
  audit
  [ "$status" -eq 1 ]
  [[ "$(report)" == *"PasswordAuthentication=yes"* ]]
}

@test "sshd-config-auditor: SSHv1 protocol flagged (control)" {
  {
    hardened_policy
    printf 'PasswordAuthentication no\nKbdInteractiveAuthentication no\nProtocol 2,1\n'
    hardened_algorithms
  } >"$CONFIG"
  audit
  [ "$status" -eq 1 ]
  [[ "$(report)" == *"SSHv1"* ]]
}

@test "sshd-config-auditor: KbdInteractiveAuthentication yes is flagged (control)" {
  # sshd_config(5): "KbdInteractiveAuthentication ... ChallengeResponseAuthentication is a
  # deprecated alias for this."
  {
    hardened_policy
    printf 'PasswordAuthentication no\nKbdInteractiveAuthentication yes\n'
    hardened_algorithms
  } >"$CONFIG"
  audit
  [ "$status" -eq 1 ]
  [[ "$(report)" == *"KbdInteractiveAuthentication=yes"* ]]
}

@test "sshd-config-auditor: the deprecated alias ChallengeResponseAuthentication is read (control)" {
  {
    hardened_policy
    printf 'PasswordAuthentication no\nChallengeResponseAuthentication yes\n'
    hardened_algorithms
  } >"$CONFIG"
  audit
  [ "$status" -eq 1 ]
  [[ "$(report)" == *"KbdInteractiveAuthentication=yes"* ]]
}

@test "sshd-config-auditor: the first value of a repeated keyword is the one in force (control)" {
  # sshd_config(5): "Unless noted otherwise, for each keyword, the first obtained value will
  # be used."
  {
    hardened_policy
    printf 'KbdInteractiveAuthentication no\n'
    printf 'PasswordAuthentication yes\nPasswordAuthentication no\n'
    hardened_algorithms
  } >"$CONFIG"
  audit
  [ "$status" -eq 1 ]
  [[ "$(report)" == *"PasswordAuthentication=yes"* ]]
}

@test "sshd-config-auditor: settings in an Included file are read in place (control)" {
  mkdir -p "$TEST_TMPDIR/sshd_config.d"
  printf 'PasswordAuthentication yes\n' >"$TEST_TMPDIR/sshd_config.d/50-cloud.conf"
  {
    printf 'Include %s/sshd_config.d/*.conf\n' "$TEST_TMPDIR"
    hardened_policy
    printf 'KbdInteractiveAuthentication no\nPasswordAuthentication no\n'
    hardened_algorithms
  } >"$CONFIG"
  audit
  [ "$status" -eq 1 ]
  [[ "$(report)" == *"PasswordAuthentication=yes"* ]]
}

@test "sshd-config-auditor: an Included file it cannot read is exit 2 with a report" {
  # A directory the Include pattern matches: no file to read, for root as for anyone.
  mkdir -p "$TEST_TMPDIR/sshd_config.d/50-x.conf"
  {
    printf 'Include %s/sshd_config.d/*.conf\n' "$TEST_TMPDIR"
    hardened_policy
    hardened_algorithms
  } >"$CONFIG"
  audit
  [ "$status" -eq 2 ]
  [[ "$(report)" == *"50-x.conf"* ]]
}

@test "sshd-config-auditor: a setting inside a Match block is not the global value" {
  # sshd_config(5): Match keywords "override those set in the global section ... until
  # either another Match line or the end of the file". Unset globally, the default (yes)
  # is in force for every connection the block does not match.
  {
    hardened_policy
    printf 'KbdInteractiveAuthentication no\n'
    hardened_algorithms
    printf 'Match User backup\n  PasswordAuthentication no\n'
  } >"$CONFIG"
  audit
  [ "$status" -eq 1 ]
  [[ "$(report)" == *"PasswordAuthentication=yes (unset; the default)"* ]]
}

@test "sshd-config-auditor: a weak setting inside a Match block is flagged (control)" {
  {
    hardened_policy
    printf 'KbdInteractiveAuthentication no\nPasswordAuthentication no\n'
    hardened_algorithms
    printf 'Match User backup\n  PasswordAuthentication yes\n'
  } >"$CONFIG"
  audit
  [ "$status" -eq 1 ]
  [[ "$(report)" == *"PasswordAuthentication=yes for the Match block at $CONFIG:"* ]]
}

@test "sshd-config-auditor: Key=value is read as sshd reads it" {
  # OpenSSH 9.6 sshd -G reads "PasswordAuthentication=yes" and "X11Forwarding = no" as
  # those values (checked on this machine).
  {
    printf 'PermitRootLogin=no\nPermitEmptyPasswords = no\nX11Forwarding =no\n'
    printf 'KbdInteractiveAuthentication no\nPasswordAuthentication=yes\n'
    hardened_algorithms
  } >"$CONFIG"
  audit
  [ "$status" -eq 1 ]
  [[ "$(report)" == *"PasswordAuthentication=yes"* ]]
  [[ "$output" == *"OK   PermitRootLogin=no"* ]]
  [[ "$output" == *"OK   X11Forwarding=no"* ]]
}

@test "sshd-config-auditor: a quoted value, a trailing comment and upper case are not weak" {
  # sshd_config(5): "Arguments may optionally be enclosed in double quotes"; OpenSSH 9.6
  # sshd -G reads 'PasswordAuthentication no # trailing' and 'No' as no.
  {
    printf 'PermitRootLogin "no"\nPermitEmptyPasswords No\nX11Forwarding no # off\n'
    printf 'KbdInteractiveAuthentication "no"  # keys only\nPasswordAuthentication no\n'
    hardened_algorithms
  } >"$CONFIG"
  audit
  [ "$status" -eq 0 ]
  [[ "$(report)" == *'"errors": 0'* ]]
}

@test "sshd-config-auditor: unset password and keyboard-interactive logins are judged by their default, yes" {
  # sshd_config(5) states each default in the form "The default is yes.": yes for
  # PasswordAuthentication and for KbdInteractiveAuthentication, prohibit-password for
  # PermitRootLogin.
  {
    printf 'PermitEmptyPasswords no\nX11Forwarding no\n'
    hardened_algorithms
  } >"$CONFIG"
  audit
  [ "$status" -eq 1 ]
  [[ "$(report)" == *"PasswordAuthentication=yes (unset; the default)"* ]]
  [[ "$(report)" == *"KbdInteractiveAuthentication=yes (unset; the default)"* ]]
  [[ "$output" == *"OK   PermitRootLogin=prohibit-password (unset; the default)"* ]]
}

@test "sshd-config-auditor: without-password is prohibit-password's alias, not weak" {
  # sshd_config(5): "prohibit-password (or its deprecated alias, without-password)"; sshd -T
  # prints the setting that way.
  {
    printf 'PermitRootLogin without-password\nPermitEmptyPasswords no\nX11Forwarding no\n'
    printf 'PasswordAuthentication no\nKbdInteractiveAuthentication no\n'
    hardened_algorithms
  } >"$CONFIG"
  audit
  [ "$status" -eq 0 ]
}

@test "sshd-config-auditor: an algorithm list left to sshd's default cannot be judged from the file: exit 2" {
  {
    hardened_policy
    printf 'PasswordAuthentication no\nKbdInteractiveAuthentication no\n'
    printf 'KexAlgorithms curve25519-sha256\nCiphers -aes128-ctr\nHostKeyAlgorithms ssh-ed25519\n'
  } >"$CONFIG"
  audit
  [ "$status" -eq 2 ]
  [[ "$output" == *"MACs not judged"* ]]
  [[ "$output" == *"Ciphers not judged"* ]]
}

@test "sshd-config-auditor: without sshd the output says the file was read without it" {
  {
    hardened_policy
    printf 'PasswordAuthentication no\nKbdInteractiveAuthentication no\n'
    hardened_algorithms
  } >"$CONFIG"
  audit
  [ "$status" -eq 0 ]
  [[ "$output" == *"without sshd"* ]]
}

@test "sshd-config-auditor: without sshd a quoted keyword is not judged, not passed over" {
  # OpenSSH 9.6 sshd -G reads '"PermitRootLogin" yes' as permitrootlogin yes (checked on
  # this machine); the file reader does not guess at it.
  {
    printf '"PermitRootLogin" yes\nPermitEmptyPasswords no\nX11Forwarding no\n'
    printf 'PasswordAuthentication no\nKbdInteractiveAuthentication no\n'
    hardened_algorithms
  } >"$CONFIG"
  audit
  [ "$status" -eq 2 ]
  [[ "$output" == *"$CONFIG:1 not judged without sshd (the keyword is quoted)"* ]]
  [[ "$(report)" == *'"unjudged": 1'* ]]
}

@test "sshd-config-auditor: without sshd a quoted keyword in a Match block is not judged" {
  {
    hardened_policy
    printf 'PasswordAuthentication no\nKbdInteractiveAuthentication no\n'
    hardened_algorithms
    printf 'Match User backup\n  "PasswordAuthentication" yes\n'
  } >"$CONFIG"
  audit
  [ "$status" -eq 2 ]
  [[ "$output" == *"$CONFIG:11 not judged without sshd (the keyword is quoted)"* ]]
}

@test "sshd-config-auditor: without sshd an unknown keyword and a trailing backslash are not judged" {
  {
    hardened_policy
    printf 'PasswordAuthentication no\nKbdInteractiveAuthentication no\n'
    hardened_algorithms
    printf 'PermitRootLogn yes\nBanner /etc/issue \\\n'
  } >"$CONFIG"
  audit
  [ "$status" -eq 2 ]
  [[ "$output" == *"does not list the keyword): PermitRootLogn yes"* ]]
  [[ "$output" == *"(the line ends in a backslash)"* ]]
  [[ "$(report)" == *'"unjudged": 2'* ]]
}

# fake_sshd BODY: a stand-in sshd; BODY prints its answer. A stand-in ssh-keygen too, for
# the throwaway host key sshd -T is given.
fake_sshd() {
  stand_in sshd "$1"
  stand_in ssh-keygen 'exit 0'
}

# What OpenSSH 9.6's sshd -G prints for these keywords (the form it prints every keyword in).
effective_config() {
  cat <<'EFFECTIVE'
permitrootlogin without-password
passwordauthentication no
kbdinteractiveauthentication no
x11forwarding no
permitemptypasswords no
ciphers chacha20-poly1305@openssh.com,aes256-gcm@openssh.com
macs hmac-sha2-256-etm@openssh.com,hmac-sha1
kexalgorithms sntrup761x25519-sha512@openssh.com,curve25519-sha256
hostkeyalgorithms ssh-ed25519,rsa-sha2-512
EFFECTIVE
}

# clean_effective [PASSWORD]: effective_config with only allow-listed algorithms, and
# passwordauthentication PASSWORD (default no).
clean_effective() {
  effective_config | sed -e 's/,hmac-sha1//' -e "s/^passwordauthentication no/passwordauthentication ${1:-no}/"
}

@test "sshd-config-auditor: where sshd is installed the effective settings come from sshd -G" {
  effective_config >"$TEST_TMPDIR/effective"
  fake_sshd "cat '$TEST_TMPDIR/effective'"
  printf 'PasswordAuthentication no\n' >"$CONFIG"
  PATH="$TEST_TMPDIR/bin:$PATH" run "$SCRIPT" --config "$CONFIG" \
    --json-report="$TEST_TMPDIR/r.json"
  [ "$status" -eq 1 ]
  [[ "$(report)" == *"MACs weak entry: hmac-sha1"* ]]
  [ "$(cat "$TEST_TMPDIR/sshd.argv")" = "$(printf '%s\n' -G -f "$CONFIG" --end--)" ]
}

@test "sshd-config-auditor: a Match block is judged from sshd -T -C, never from the file" {
  # sshd(8): -C "Specify the connection parameters to use for the -T extended test mode. If
  # provided, any Match directives in the configuration file that would apply are applied
  # before the configuration is written to standard output." OpenSSH 9.6 prints
  # passwordauthentication yes for this file with -C user=backup (checked on this machine).
  clean_effective >"$TEST_TMPDIR/global"
  clean_effective yes >"$TEST_TMPDIR/backup"
  fake_sshd "if [[ \$1 == -T ]]; then cat '$TEST_TMPDIR/backup'; else cat '$TEST_TMPDIR/global'; fi"
  printf 'PasswordAuthentication no\nMatch User backup\n  "PasswordAuthentication" yes\n' >"$CONFIG"
  PATH="$TEST_TMPDIR/bin:$PATH" run "$SCRIPT" --config "$CONFIG" \
    --json-report="$TEST_TMPDIR/r.json"
  [ "$status" -eq 1 ]
  [[ "$(report)" == *"PasswordAuthentication=yes for the Match block at $CONFIG:2 (connection "*"user=backup"* ]]
  grep -qx -- '-C' "$TEST_TMPDIR/sshd.argv"
  grep -qx -- '-h' "$TEST_TMPDIR/sshd.argv"
  grep -q 'user=backup' "$TEST_TMPDIR/sshd.argv"
}

@test "sshd-config-auditor: a Match value sshd -T does not apply is not reported" {
  clean_effective >"$TEST_TMPDIR/global"
  fake_sshd "cat '$TEST_TMPDIR/global'"
  printf 'PasswordAuthentication no\nMatch User backup\n  PasswordAuthentication yes\n' >"$CONFIG"
  PATH="$TEST_TMPDIR/bin:$PATH" run "$SCRIPT" --config "$CONFIG" \
    --json-report="$TEST_TMPDIR/r.json"
  [ "$status" -eq 0 ]
}

@test "sshd-config-auditor: a Match block naming a group or a pattern is not judged" {
  clean_effective >"$TEST_TMPDIR/global"
  fake_sshd "cat '$TEST_TMPDIR/global'"
  printf 'PasswordAuthentication no\nMatch Group wheel\n  PermitRootLogin yes\nMatch User *-svc\n  X11Forwarding yes\n' >"$CONFIG"
  PATH="$TEST_TMPDIR/bin:$PATH" run "$SCRIPT" --config "$CONFIG" \
    --json-report="$TEST_TMPDIR/r.json"
  [ "$status" -eq 2 ]
  [[ "$output" == *"The Match block at $CONFIG:2 not judged"*"criterion group"* ]]
  [[ "$output" == *"The Match block at $CONFIG:4 not judged"*"*-svc"* ]]
  [[ "$(report)" == *'"unjudged": 2'* ]]
}

@test "sshd-config-auditor: --connection judges the settings sshd applies to that connection" {
  clean_effective >"$TEST_TMPDIR/global"
  effective_config | sed 's/^permitrootlogin without-password/permitrootlogin yes/;s/,hmac-sha1//' \
    >"$TEST_TMPDIR/root"
  fake_sshd "if [[ \$1 == -T ]]; then cat '$TEST_TMPDIR/root'; else cat '$TEST_TMPDIR/global'; fi"
  printf 'PasswordAuthentication no\n' >"$CONFIG"
  PATH="$TEST_TMPDIR/bin:$PATH" run "$SCRIPT" --config "$CONFIG" \
    --connection user=root,addr=10.1.2.3 --json-report="$TEST_TMPDIR/r.json"
  [ "$status" -eq 1 ]
  [[ "$(report)" == *"PermitRootLogin=yes for the connection user=root,addr=10.1.2.3"* ]]
  grep -qx -- 'user=root,addr=10.1.2.3' "$TEST_TMPDIR/sshd.argv"
}

@test "sshd-config-auditor: --connection without sshd is refused" {
  printf 'PasswordAuthentication no\n' >"$CONFIG"
  run "$SCRIPT" --config "$CONFIG" --no-sshd --connection user=root
  [ "$status" -eq 2 ]
  [[ "$output" == *"--connection needs sshd"* ]]
}

@test "sshd-config-auditor: --connection given a value starting with - takes it as the value" {
  printf 'PasswordAuthentication no\n' >"$CONFIG"
  run "$SCRIPT" --config "$CONFIG" --no-sshd --connection -h
  [ "$status" -eq 2 ]
  [[ "$output" == *"--connection needs sshd"* ]]
}

@test "sshd-config-auditor: Match blocks with no ssh-keygen for a host key are not judged" {
  clean_effective >"$TEST_TMPDIR/global"
  stand_in sshd "cat '$TEST_TMPDIR/global'"
  system_path
  printf 'PasswordAuthentication no\nMatch User backup\n  PasswordAuthentication yes\n' >"$CONFIG"
  PATH="$TEST_TMPDIR/bin:$TEST_TMPDIR/sys" run "$SCRIPT" --config "$CONFIG" \
    --json-report="$TEST_TMPDIR/r.json"
  [ "$status" -eq 2 ]
  [[ "$output" == *"Match blocks and connections not judged"*"ssh-keygen"* ]]
}

@test "sshd-config-auditor: a config sshd refuses is exit 2 with its message" {
  fake_sshd "echo \"\$3: line 1: Bad configuration option: Bogus\" >&2; exit 255"
  printf 'Bogus yes\n' >"$CONFIG"
  PATH="$TEST_TMPDIR/bin:$PATH" run "$SCRIPT" --config "$CONFIG" \
    --json-report="$TEST_TMPDIR/r.json"
  [ "$status" -eq 2 ]
  [[ "$output" == *"Bad configuration option: Bogus"* ]]
  [[ "$(report)" == *'"status": "failure"'* ]]
}

@test "sshd-config-auditor: an sshd without -G is asked with -T and a throwaway host key instead" {
  effective_config >"$TEST_TMPDIR/effective"
  fake_sshd "[[ \$1 == -G ]] && { echo 'sshd: illegal option -- G' >&2; exit 1; }
cat '$TEST_TMPDIR/effective'"
  printf 'PasswordAuthentication no\n' >"$CONFIG"
  PATH="$TEST_TMPDIR/bin:$PATH" run "$SCRIPT" --config "$CONFIG"
  [ "$status" -eq 1 ]
  grep -qx -- '-T' "$TEST_TMPDIR/sshd.argv"
  grep -qx -- '-h' "$TEST_TMPDIR/sshd.argv"
  [ "$(argv_count ssh-keygen)" -eq 1 ]
}

# sshd -G prints every keyword, compiled-in defaults included (sshd(8): "output the effective
# configuration"). An answer that lacks a keyword the auditor judges is one it could not read:
# the documented default stands in for a value only on the --no-sshd path.
@test "sshd-config-auditor: sshd -G output that omits a judged keyword is exit 2 naming it, never the default" {
  clean_effective | grep -v '^x11forwarding ' >"$TEST_TMPDIR/global"
  fake_sshd "cat '$TEST_TMPDIR/global'"
  printf 'PasswordAuthentication no\n' >"$CONFIG"
  PATH="$TEST_TMPDIR/bin:$PATH" run "$SCRIPT" --config "$CONFIG" \
    --json-report="$TEST_TMPDIR/r.json"
  [ "$status" -eq 2 ]
  [[ $output != *"OK   X11Forwarding"* ]]
  [[ $output == *"X11Forwarding not judged: sshd printed no x11forwarding"* ]]
  [[ "$(report)" == *'"unjudged": 1'* ]]
}

@test "sshd-config-auditor: sshd -G exiting 0 having printed nothing is exit 2, never OK" {
  fake_sshd "exit 0"
  printf 'PasswordAuthentication no\n' >"$CONFIG"
  PATH="$TEST_TMPDIR/bin:$PATH" run "$SCRIPT" --config "$CONFIG" \
    --json-report="$TEST_TMPDIR/r.json"
  [ "$status" -eq 2 ]
  [[ $output != *"OK "* ]]
  [[ "$(report)" == *'"status": "failure"'* ]]
}

@test "sshd-config-auditor: sshd -T output for a Match connection that omits a judged keyword is exit 2" {
  clean_effective >"$TEST_TMPDIR/global"
  clean_effective | grep -v '^passwordauthentication ' >"$TEST_TMPDIR/backup"
  fake_sshd "if [[ \$1 == -T ]]; then cat '$TEST_TMPDIR/backup'; else cat '$TEST_TMPDIR/global'; fi"
  printf 'PasswordAuthentication no\nMatch User backup\n  PasswordAuthentication yes\n' >"$CONFIG"
  PATH="$TEST_TMPDIR/bin:$PATH" run "$SCRIPT" --config "$CONFIG" \
    --json-report="$TEST_TMPDIR/r.json"
  [ "$status" -eq 2 ]
  [[ $output == *"PasswordAuthentication not judged for the Match block at $CONFIG:2"*"sshd printed no passwordauthentication"* ]]
}

@test "sshd-config-auditor: without sshd an unset keyword is still judged by its documented default (control)" {
  {
    hardened_algorithms
    printf 'PermitRootLogin no\nPermitEmptyPasswords no\nPasswordAuthentication no\nKbdInteractiveAuthentication no\n'
  } >"$CONFIG"
  audit
  [ "$status" -eq 0 ]
  [[ $output == *"OK   X11Forwarding=no (unset; the default)"* ]]
}
