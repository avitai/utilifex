#!/usr/bin/env bats
# shellcheck disable=SC2034

load '../../_helpers.bash'

# The fixtures under fixtures/firewall-auditor/ are NAME.nft rulesets and the JSON nft 1.0.9
# printed for each (`nft -j list ruleset`, written by regenerate.sh there): the auditor reads
# nft's own JSON, so each fixture is what nft itself made of the ruleset beside it.

setup() {
  utilifex_test_setup
  UTILIFEX_LOG_LEVEL=INFO
  export UTILIFEX_LOG_LEVEL
  SCRIPT="$UTILIFEX_REPO_ROOT/scripts/networking/firewall-auditor.sh"
  FIXTURES="$BATS_TEST_DIRNAME/fixtures/firewall-auditor"
  POLICY="$TEST_TMPDIR/policy.txt"
  RULESET="$TEST_TMPDIR/ruleset.json"
}

teardown() { utilifex_test_teardown; }

report() { cat "$TEST_TMPDIR/r.json"; }
# findings: the report's errors and warnings, one a line: what it found about each port. An
# absent port is looked for here, not in the whole report, which also holds the run's time (its
# log file is named for it): "443" was found in a log file written at 14:43.
findings() { jq -r '.errors[], .warnings[]' "$TEST_TMPDIR/r.json"; }

# audit FILE: run the auditor on $POLICY and the ruleset FILE.
audit() {
  run "$SCRIPT" --policy "$POLICY" --ruleset "$1" --json-report="$TEST_TMPDIR/r.json"
}

# fixture NAME: the JSON of fixtures/firewall-auditor/NAME.nft.
fixture() { printf '%s/%s.json' "$FIXTURES" "$1"; }

@test "firewall-auditor: --help mentions key flags and what is not judged (control)" {
  run "$SCRIPT" --help
  [ "$status" -eq 0 ]
  [[ "$output" == *"--policy"* ]]
  [[ "$output" == *"--ruleset"* ]]
  [[ "$output" == *"nft -j list ruleset"* ]]
  [[ "$output" == *"not judged"* ]]
}

@test "firewall-auditor: missing --policy errors (control)" {
  run "$SCRIPT"
  [ "$status" -eq 2 ]
}

@test "firewall-auditor: --policy without a value exits 2 with a message" {
  run "$SCRIPT" --policy
  [ "$status" -eq 2 ]
  [[ "$output" == *"--policy requires a value"* ]]
}

@test "firewall-auditor: --ruleset given a value starting with - takes it as the path" {
  printf 'tcp 22 ssh\n' >"$POLICY"
  run "$SCRIPT" --policy "$POLICY" --ruleset -h
  [ "$status" -eq 2 ]
  [[ "$output" == *"ruleset file not found or not readable: -h"* ]]
}

@test "firewall-auditor: nonexistent policy errors (control)" {
  run "$SCRIPT" --policy "$TEST_TMPDIR/missing.txt"
  [ "$status" -eq 2 ]
}

@test "firewall-auditor: a policy line that is not 'tcp|udp PORT' exits 2 naming it" {
  printf 'tcp 22 ssh\nsctp 9 x\ntcp http web\n' >"$POLICY"
  audit "$(fixture order)"
  [ "$status" -eq 2 ]
  [[ "$output" == *"line 2"* ]]
  [[ "$output" == *"line 3"* ]]
}

@test "firewall-auditor: the text form of nft list ruleset is refused, not guessed at" {
  linux_only
  printf 'tcp 22 ssh\n' >"$POLICY"
  audit "$FIXTURES/order.nft"
  [ "$status" -eq 2 ]
  [[ "$output" == *"nft -j list ruleset"* ]]
  [[ "$output" != *"MISSING"* ]]
}

@test "firewall-auditor: JSON it cannot read exits 2 naming the fault" {
  linux_only
  printf 'tcp 22 ssh\n' >"$POLICY"
  printf '{"nftables": [' >"$RULESET"
  audit "$RULESET"
  [ "$status" -eq 2 ]
  [[ "$output" == *"could not be judged"*"could not be read"* ]]
}

@test "firewall-auditor: rule order decides: a drop before an accept closes, an accept before a drop opens" {
  linux_only
  # nft(8), VERDICT STATEMENT: "accept and drop are absolute verdicts - they terminate
  # ruleset evaluation immediately". order.nft: 22 drop then accept; 80 accept; 443 accept
  # then drop.
  printf 'tcp 22 ssh\ntcp 80 web\n' >"$POLICY"
  audit "$(fixture order)"
  [ "$status" -eq 1 ]
  [[ "$(report)" == *'"agreed": 1'* ]]
  [[ "$(report)" == *'"missing": 1'* ]]
  [[ "$(report)" == *"missing: tcp:22"* ]]
  [[ "$(report)" == *'"extra": 1'* ]]
  [[ "$(report)" == *"extra: tcp:443"* ]]
}

@test "firewall-auditor: ct state new accept opens every port" {
  linux_only
  printf 'tcp 22 ssh\n' >"$POLICY"
  audit "$(fixture ct-state-new)"
  [ "$status" -eq 1 ]
  [[ "$(report)" == *"extra: tcp:0-21"* ]]
  [[ "$(report)" == *"extra: tcp:23-65535"* ]]
  [[ "$(report)" == *"extra: udp:0-65535"* ]]
}

@test "firewall-auditor: ct state established,related and iif lo accept no new connection (control)" {
  linux_only
  printf 'tcp 22 ssh\n' >"$POLICY"
  audit "$(fixture ct-established)"
  [ "$status" -eq 0 ]
  [[ "$(report)" == *'"agreed": 1'* ]]
  [[ "$(report)" == *'"extra": 0'* ]]
}

@test "firewall-auditor: an anonymous ct state verdict map is judged" {
  linux_only
  printf 'tcp 22 ssh\n' >"$POLICY"
  audit "$(fixture anonymous-vmap)"
  [ "$status" -eq 0 ]
  [[ "$(report)" == *'"agreed": 1'* ]]
  [[ "$(report)" == *'"extra": 0'* ]]
}

@test "firewall-auditor: meta l4proto { tcp, icmp } accept opens every tcp port" {
  linux_only
  printf 'tcp 22 ssh\nudp 53 dns\n' >"$POLICY"
  audit "$(fixture l4proto-set)"
  [ "$status" -eq 1 ]
  [[ "$(report)" == *'"agreed": 2'* ]]
  [[ "$(report)" == *"extra: tcp:0-21"* ]]
  [[ "$(report)" == *"extra: tcp:23-65535"* ]]
  [[ "$(report)" != *"extra: udp"* ]]
}

@test "firewall-auditor: a named verdict map is not judged: exit 2 naming it" {
  linux_only
  printf 'tcp 22 ssh\n' >"$POLICY"
  audit "$(fixture named-vmap)"
  [ "$status" -eq 2 ]
  [[ "$output" == *"not judged: tcp:0-65535"*"@ports"* ]]
  [[ "$(report)" == *'"agreed": 0'* ]]
}

@test "firewall-auditor: a port taken from a named set is not judged: exit 2 naming it" {
  linux_only
  printf 'tcp 22 ssh\n' >"$POLICY"
  audit "$(fixture named-set)"
  [ "$status" -eq 2 ]
  [[ "$output" == *"not judged"*"@allowed"* ]]
  # 22 is accepted by the rule before the set lookup: that port is judged open.
  [[ "$(report)" == *'"agreed": 1'* ]]
}

@test "firewall-auditor: a table flag nft 1.0.9 prints that libnftables-json(5) does not list is not judged" {
  linux_only
  # nft 1.0.9 prints the dormant table of dormant.nft as "flags": "off" (the table's name);
  # libnftables-json(5) lists TABLE_FLAG := "dormant" | "owner" | "persist".
  printf 'tcp 22 ssh\n' >"$POLICY"
  audit "$(fixture dormant)"
  [ "$status" -eq 2 ]
  [[ "$output" == *'not judged'*'table inet off has flags ["off"]'* ]]
}

@test "firewall-auditor: a dormant table, written as libnftables-json(5) lists it, is skipped" {
  linux_only
  local json flags
  json="$(<"$(fixture dormant)")"
  for flags in '"dormant"' '["dormant"]'; do
    printf '%s\n' "${json/\"flags\": \"off\"/\"flags\": $flags}" >"$RULESET"
    printf 'tcp 22 ssh\n' >"$POLICY"
    audit "$RULESET"
    [ "$status" -eq 0 ]
    [[ "$output" == *"dormant table skipped"*"inet off"* ]]
    [[ "$(report)" == *'"agreed": 1'* ]]
  done
}

@test "firewall-auditor: jump, return, and chains on other hooks or of type nat" {
  linux_only
  # jumps.nft: input jumps to services (22 and 8000-8100 accepted, 25 returned to input,
  # which accepts it); 3306 only from forward, 443 only in output, 5432 in a nat chain.
  printf 'tcp 22 ssh\ntcp 25 smtp\n' >"$POLICY"
  audit "$(fixture jumps)"
  [ "$status" -eq 1 ]
  [[ "$(report)" == *'"agreed": 2'* ]]
  [[ "$(report)" == *'"extra": 1'* ]]
  [[ "$(report)" == *"extra: tcp:8000-8100"* ]]
  [[ "$(findings)" != *"3306"* ]]
  [[ "$(findings)" != *"443"* ]]
  [[ "$(findings)" != *"5432"* ]]
}

@test "firewall-auditor: a match on an interface other than lo is not judged" {
  linux_only
  printf 'tcp 22 ssh\n' >"$POLICY"
  audit "$(fixture interface)"
  [ "$status" -eq 2 ]
  [[ "$output" == *"not judged: tcp:0-21"*"eth0"* ]]
  # 22 is accepted before the interface rule is reached.
  [[ "$(report)" == *'"agreed": 1'* ]]
}

@test "firewall-auditor: a source address on a port's path is not judged" {
  linux_only
  printf 'tcp 22 ssh\n' >"$POLICY"
  audit "$(fixture source-address)"
  [ "$status" -eq 2 ]
  [[ "$output" == *"not judged: tcp:5432"*"saddr"* ]]
  [[ "$(report)" == *'"unjudged": 1'* ]]
  [[ "$(report)" == *'"agreed": 1'* ]]
}

@test "firewall-auditor: a port one input chain accepts and another drops is not open" {
  linux_only
  # nft(8): accept "can still be dropped later by ... another ... base chain that has a
  # higher priority number and is evaluated afterwards".
  printf 'tcp 22 ssh\n' >"$POLICY"
  audit "$(fixture two-chains)"
  [ "$status" -eq 0 ]
  [[ "$(report)" == *'"extra": 0'* ]]
  [[ "$(report)" == *'"agreed": 1'* ]]
}

@test "firewall-auditor: an input chain whose policy is accept opens every port it does not drop" {
  linux_only
  # nft(8): "Supported policy values are accept (which is the default) or drop."
  printf 'tcp 22 ssh\n' >"$POLICY"
  audit "$(fixture policy-accept)"
  [ "$status" -eq 1 ]
  [[ "$(report)" == *"extra: tcp:0-21"* ]]
  [[ "$(report)" == *"extra: udp:0-65535"* ]]
}

@test "firewall-auditor: policy accept ended by an unconditional reject drops by default (control)" {
  linux_only
  # The shape firewalld writes: policy accept, then a final reject rule.
  printf 'tcp 22 ssh\n' >"$POLICY"
  audit "$(fixture firewalld-reject)"
  [ "$status" -eq 0 ]
  [[ "$(report)" == *'"agreed": 1'* ]]
  [[ "$(report)" == *'"extra": 0'* ]]
}

@test "firewall-auditor: a policy range is agreed only when every port in it is open" {
  linux_only
  printf 'tcp 8000-8100 app\ntcp 8050-8200 more\n' >"$POLICY"
  audit "$(fixture jumps)"
  [ "$status" -eq 1 ]
  [[ "$(report)" == *'"agreed": 1'* ]]
  [[ "$(report)" == *"missing: tcp:8101-8200"* ]]
}

@test "firewall-auditor: IPv4 without any input chain is unfiltered" {
  linux_only
  printf 'tcp 22 ssh\n' >"$POLICY"
  audit "$(fixture ipv6-only)"
  [ "$status" -eq 1 ]
  [[ "$output" == *"UNFILTERED ipv4"* ]]
  [[ "$output" != *"UNFILTERED ipv6"* ]]
}

@test "firewall-auditor: the live ruleset is read as JSON; an empty one is unfiltered" {
  linux_only
  stand_in nft "cat $(printf '%q' "$(fixture empty)")"
  printf 'tcp 22 ssh\n' >"$POLICY"
  PATH="$TEST_TMPDIR/bin:$PATH" run "$SCRIPT" --policy "$POLICY" \
    --json-report="$TEST_TMPDIR/r.json"
  [ "$status" -eq 1 ]
  [ "$(cat "$TEST_TMPDIR/nft.argv")" = "$(printf '%s\n' -j list ruleset --end--)" ]
  [[ "$output" == *"UNFILTERED ipv4"* ]]
  [[ "$output" == *"UNFILTERED ipv6"* ]]
}

@test "firewall-auditor: nft printing nothing is a ruleset that could not be read, not a clean one" {
  linux_only
  stand_in nft 'exit 0'
  printf 'tcp 22 ssh\n' >"$POLICY"
  PATH="$TEST_TMPDIR/bin:$PATH" run "$SCRIPT" --policy "$POLICY"
  [ "$status" -eq 2 ]
  [[ "$output" == *"could not be judged"* ]]
}

@test "firewall-auditor: iptables-nft -S fixture parses (control)" {
  linux_only
  printf 'tcp 22 ssh\n' >"$POLICY"
  printf -- '-P INPUT DROP\n-A INPUT -p tcp -m tcp --dport 22 -j ACCEPT\n-A INPUT -p tcp -m tcp --dport 80 -j ACCEPT\n' \
    >"$RULESET"
  audit "$RULESET"
  [ "$status" -eq 1 ]
  [[ "$(report)" == *'"extra": 1'* ]]
  [[ "$(report)" == *"extra: tcp:80"* ]]
}

@test "firewall-auditor: iptables rule order decides as nft's does" {
  linux_only
  printf 'tcp 22 ssh\n' >"$POLICY"
  printf -- '-P INPUT DROP\n-A INPUT -p tcp -m tcp --dport 22 -j DROP\n-A INPUT -p tcp -m tcp --dport 22 -j ACCEPT\n' \
    >"$RULESET"
  audit "$RULESET"
  [ "$status" -eq 1 ]
  [[ "$(report)" == *"missing: tcp:22"* ]]
  [[ "$(report)" == *'"agreed": 0'* ]]
}

@test "firewall-auditor: iptables --ctstate NEW accept opens every port; ESTABLISHED does not" {
  linux_only
  printf 'tcp 22 ssh\n' >"$POLICY"
  cat >"$RULESET" <<'EOF'
-P INPUT DROP
-A INPUT -m conntrack --ctstate RELATED,ESTABLISHED -j ACCEPT
-A INPUT -i lo -j ACCEPT
-A INPUT -p tcp -m tcp --dport 22 -m comment --comment "ssh from anywhere" -j ACCEPT
EOF
  audit "$RULESET"
  [ "$status" -eq 0 ]
  printf -- '-P INPUT DROP\n-A INPUT -m conntrack --ctstate NEW -j ACCEPT\n' >"$RULESET"
  audit "$RULESET"
  [ "$status" -eq 1 ]
  [[ "$(report)" == *"extra: tcp:0-21"* ]]
}

@test "firewall-auditor: an iptables OUTPUT accept rule does not open an inbound port (control)" {
  linux_only
  printf 'tcp 22 ssh\ntcp 443 https\n' >"$POLICY"
  printf -- '-P INPUT DROP\n-A INPUT -p tcp -m tcp --dport 22 -j ACCEPT\n-A OUTPUT -p tcp -m tcp --dport 443 -j ACCEPT\n' \
    >"$RULESET"
  audit "$RULESET"
  [ "$status" -eq 1 ]
  [[ "$(report)" == *"missing: tcp:443"* ]]
}

@test "firewall-auditor: iptables chains reached only from FORWARD, multiport and ranges" {
  linux_only
  printf 'tcp 22 ssh\n' >"$POLICY"
  cat >"$RULESET" <<'EOF'
-P INPUT DROP
-P FORWARD DROP
-N LAN
-N WAN
-A INPUT -j WAN
-A FORWARD -j LAN
-A LAN -p tcp -m tcp --dport 3306 -j ACCEPT
-A WAN -p tcp -m multiport --dports 22,80 -j ACCEPT
-A WAN -p udp -m udp --dport 6000:6010 -j ACCEPT
EOF
  audit "$RULESET"
  [ "$status" -eq 1 ]
  [[ "$(report)" == *"extra: tcp:80"* ]]
  [[ "$(report)" == *"extra: udp:6000-6010"* ]]
  [[ "$(findings)" != *"3306"* ]]
}

@test "firewall-auditor: an iptables source match on a port's path is not judged" {
  linux_only
  printf 'tcp 22 ssh\n' >"$POLICY"
  printf -- '-P INPUT DROP\n-A INPUT -s 10.0.0.0/8 -p tcp -m tcp --dport 5432 -j ACCEPT\n' >"$RULESET"
  audit "$RULESET"
  [ "$status" -eq 2 ]
  [[ "$output" == *"not judged: tcp:5432"*'"-s"'*"10.0.0.0/8"* ]]
  [[ "$(report)" == *'"unjudged": 1'* ]]
}

@test "firewall-auditor: iptables INPUT policy ACCEPT with no final drop opens every port" {
  linux_only
  printf 'tcp 22 ssh\n' >"$POLICY"
  printf -- '-P INPUT ACCEPT\n-A INPUT -p tcp -m tcp --dport 22 -j ACCEPT\n' >"$RULESET"
  audit "$RULESET"
  [ "$status" -eq 1 ]
  [[ "$(report)" == *"extra: tcp:0-21"* ]]
}

@test "firewall-auditor: a ruleset it cannot read is an error, not drift (control)" {
  linux_only
  stand_in nft 'echo "Operation not permitted (you must be root)" >&2; exit 1'
  stand_in iptables-nft 'echo "Permission denied (you must be root)" >&2; exit 4'
  printf 'tcp 22 ssh\n' >"$POLICY"
  PATH="$TEST_TMPDIR/bin:$PATH" run "$SCRIPT" --policy "$POLICY"
  [ "$status" -eq 2 ]
  [[ "$output" == *"iptables-nft -S failed (exit 4)"* ]]
  [[ "$output" != *"MISSING"* ]]
}

@test "firewall-auditor: off Linux the policy is still read first, and its errors named" {
  stand_in uname 'echo Darwin'
  printf 'tcp 22 ssh\nsctp 9 x\n' >"$POLICY"
  PATH="$TEST_TMPDIR/bin:$PATH" audit "$(fixture order)"
  [ "$status" -eq 2 ]
  [[ "$output" == *"line 2"* ]]
  [[ "$output" == *"Linux only"* ]]
}
