#!/usr/bin/env bats
# shellcheck disable=SC2034
# (bats variables read by sourced helpers; shellcheck cannot trace.)
# Unit tests for lib/bash/targets.sh.

load '../_helpers.bash'

setup() {
  utilifex_test_setup
  source_lib targets.sh
}

teardown() { utilifex_test_teardown; }

# parsed TARGET [DEFAULT_PORT]: "HOST|PORT" after a successful parse.
parsed() {
  parse_host_port "$@" || return
  printf '%s|%s' "$TARGET_HOST" "$TARGET_PORT"
}

# refused TARGET [DEFAULT_PORT]: succeeds when the parse fails and leaves both variables as they were.
refused() {
  TARGET_HOST=before-host
  TARGET_PORT=before-port
  if parse_host_port "$@"; then
    printf 'accepted: %q -> %s|%s\n' "$1" "$TARGET_HOST" "$TARGET_PORT" >&2
    return 1
  fi
  assert_equal "$TARGET_HOST|$TARGET_PORT" "before-host|before-port"
}

@test "host:port sets the host and the port" {
  assert_equal "$(parsed example.com:443)" "example.com|443"
  assert_equal "$(parsed 10.0.0.1:22)" "10.0.0.1|22"
}

@test "a host alone takes the default port" {
  assert_equal "$(parsed example.com 443)" "example.com|443"
}

@test "a port in the target wins over the default" {
  assert_equal "$(parsed example.com:8443 443)" "example.com|8443"
}

@test "a bracketed IPv6 address gives the address without its brackets" {
  assert_equal "$(parsed '[::1]:8443')" "::1|8443"
  assert_equal "$(parsed '[2001:db8::1]' 443)" "2001:db8::1|443"
}

@test "the ports 1 and 65535 are accepted" {
  assert_equal "$(parsed h:1)" "h|1"
  assert_equal "$(parsed h:65535)" "h|65535"
}

@test "a host with no port and no default is refused" {
  refused example.com
  refused '[::1]'
}

@test "an empty host is refused" {
  refused ''
  refused ':443'
  refused '[]:443'
  refused '' 443
}

@test "a port that is not an integer from 1 to 65535 is refused" {
  local p
  for p in 0 65536 99999 http +80 -1 08 1.5 ''; do
    refused "example.com:$p"
  done
}

@test "a default port that is not an integer from 1 to 65535 is refused" {
  refused example.com 0
  refused example.com http
}

@test "a host beginning with a dash is refused" {
  refused '-oProxyCommand=x:22'
  refused '-x' 443
  refused '[-x]:443'
}

@test "whitespace, a newline or a control character in the host or the port is refused" {
  refused 'exa mple.com:443'
  refused $'example.com\n:443'
  refused $'example.com:44\t3'
  refused $'example.com:443\n'
  refused $'exa\x01mple.com:443'
  refused $'exa\x7fmple.com:443'
  refused $'example.com\r' 443
}

@test "an unbracketed IPv6 address or a second colon is refused as ambiguous" {
  refused '::1:443'
  refused 'host:443:1'
  refused '::1' 443
}

@test "a malformed bracket is refused" {
  refused '[::1:443'
  refused '[::1]x'
  refused '[::1]:'
  refused 'ho[st]:443'
}

@test "double-sourcing targets.sh is a no-op (idempotent)" {
  source_lib targets.sh
  source_lib targets.sh
  [ "$_UTILIFEX_TARGETS_LOADED" = 1 ]
}

# The host reaches other commands as an argument, and from there sometimes a
# remote shell or a log line. Only what a host name or an address is written
# with gets through: letters, digits, `.`, `-`, `_`, and inside brackets `:`
# and the `%zone` of a link-local address.
@test "parse_host_port refuses a host holding a shell metacharacter" {
  local bad
  for bad in '$(id):80' '`id`:80' 'a;b:80' 'a|b:80' 'a&b:80' 'a>b:80' "a'b:80" 'a"b:80' 'a\b:80' 'a*b:80' 'a?b:80' 'a/b:80' 'a=b:80' 'a{b}:80' 'a~b:80' 'a!b:80' 'a#b:80' 'a(b):80'; do
    run parse_host_port "$bad"
    [ "$status" -eq 1 ]
  done
}

@test "parse_host_port sets nothing for a refused host" {
  TARGET_HOST=before TARGET_PORT=before
  parse_host_port '$(id):80' || true
  assert_equal "$TARGET_HOST" before
  assert_equal "$TARGET_PORT" before
}

@test "parse_host_port accepts names, IPv4, and bracketed IPv6 with a zone" {
  parse_host_port 'db-1.internal_net.example:5432'
  assert_equal "$TARGET_HOST" 'db-1.internal_net.example'
  parse_host_port '192.0.2.10:22'
  assert_equal "$TARGET_HOST" '192.0.2.10'
  parse_host_port '[fe80::1%eth0]:443'
  assert_equal "$TARGET_HOST" 'fe80::1%eth0'
  assert_equal "$TARGET_PORT" 443
}

@test "parse_host_port refuses a percent sign or a colon outside brackets" {
  run parse_host_port 'a%b:80'
  [ "$status" -eq 1 ]
}

@test "a port past 64 bits is refused, never wrapped into range" {
  local p
  for p in 9223372036854775808 18446744073709551616 18446744073709551620 18446744073709551697 \
    1234567890123456789012345678901234567890; do
    run parse_host_port "h:$p"
    [ "$status" -eq 1 ]
    run parse_host_port h "$p"
    [ "$status" -eq 1 ]
  done
}

# remote_refusal SPEC: the host, user or remote name a remote path hands to ssh, rsync, rclone,
# restic or borg. rsync passes the host as ssh's first argument (measured with rsync 3.2.8 and a
# recording -e command: `-d '-oProxyCommand=touch M:/x'` ran `ssh '-oProxyCommand=touch M' ...`),
# where ssh reads it as an option. A host is held to parse_host_port's rule; a name that may be
# an rclone remote (remote:path, remote,opt=x:path, no user, no brackets) may also hold a space
# inside it (rclone docs, "Valid remote names": "May contain number, letter, _, -, . and
# space", "May not start with - or space", "May not end with space").

@test "remote_refusal accepts a local path and every remote form whose host is a plain name" {
  local spec
  for spec in /abs/d:1 ./a:b relative host:/x user@host:/x user@host.example.org:x \
    '[::1]:x' 'user@[fe80::1%eth0]:x' host::module rsync://host/module \
    'sftp:user@host:/srv/repo' 'sftp://user@host:2222//srv/repo' 'ssh://user@host:22/~/repo' \
    'rest:https://host:8000/' s3:s3.amazonaws.com/bucket b2:bucket:path remote:dir \
    'remote,opt=x:dir' ':sftp,host=example.org:dir' 'rclone:remote:dir' 'rclone:/local'; do
    run remote_refusal "$spec"
    [ "$status" -eq 0 ] || {
      printf 'refused: %q: %s\n' "$spec" "$output" >&2
      return 1
    }
    assert_equal "$output" ""
  done
}

@test "remote_refusal refuses a host, user or remote name beginning with a dash, naming it" {
  local spec
  for spec in '-oProxyCommand=touch M:/x' '-oProxyCommand=x@host:/y' 'user@-oX:/y' \
    'sftp:-oProxyCommand=x:/repo' 'sftp:-oX@host:/repo' 'sftp://-oX/repo' 'ssh://u@-oX:22/r' \
    'rclone:-x:dir' '-remote:dir' ':-backend:dir' '[-x]:y'; do
    run remote_refusal "$spec"
    [ "$status" -eq 1 ] || {
      printf 'accepted: %q\n' "$spec" >&2
      return 1
    }
    assert_contains "$output" "$spec"
    assert_contains "$output" "begins with \"-\""
  done
}

@test "remote_refusal accepts an rclone remote name holding a space inside it" {
  local spec
  for spec in 'off site:bucket' 'a b  c:x' 'off site,opt=x:dir' 'rclone:off site:dir'; do
    run remote_refusal "$spec"
    [ "$status" -eq 0 ] || {
      printf 'refused: %q: %s\n' "$spec" "$output" >&2
      return 1
    }
  done
}

@test "remote_refusal refuses a space at either end of a remote name, or in a user or a URL host" {
  local spec
  for spec in ' vault:bucket' 'vault :bucket' 'user@ho st:/x' 'sftp:ho st:/repo' \
    'ssh://ho st/r' ':a backend:dir' $'off\tsite:x'; do
    run remote_refusal "$spec"
    [ "$status" -eq 1 ] || {
      printf 'accepted: %q\n' "$spec" >&2
      return 1
    }
  done
}

@test "remote_refusal refuses a host holding a character parse_host_port refuses" {
  local spec
  for spec in 'host;id:/x' $'ho\nst:/x' 'ho$(id):/x' ':/x' '@host:/x' 'sftp::/repo' \
    'u ser@host:/x'; do
    run remote_refusal "$spec"
    [ "$status" -eq 1 ] || {
      printf 'accepted: %q\n' "$spec" >&2
      return 1
    }
  done
}
