#!/usr/bin/env bash
#
# Purpose: audit nftables (or iptables-nft) ruleset against an allow-list
# Tags: firewall, nftables, iptables, audit, networking
# Deps-Required: python3
# Deps-Optional: nft iptables-nft
# OS: linux
# Status: held
# Held-Reason: the iptables reader misreads options that take two values, such as `--tcp-flags`, and can report agreement that is not there.
#
# Description:
#   Reads the host's packet-filter ruleset in nft's own JSON form
#   ('nft -j list ruleset', libnftables-json(5)) and judges every TCP
#   and UDP port for a new connection from anywhere (any interface
#   but lo): open, closed, or not judged. Compares the open ports
#   with a line-based policy file and reports drift both ways:
#
#     - 'extra'   ports the firewall accepts that the policy does not name.
#     - 'missing' ports the policy names that the firewall does not accept.
#
#   Rules run in order, as nft runs them: a drop or reject ends the
#   packet, an accept ends its chain (a later input base chain may still
#   drop it), jump, goto and return are followed, and a base chain's
#   policy decides what falls off its end. Judged: input-hook filter base
#   chains of ip, ip6 and inet tables, and matches on tcp/udp/th dport,
#   meta l4proto, meta nfproto, ct state, and iif/iifname lo (anonymous
#   sets, ranges and verdict maps of those included). Not judged, by
#   name and with exit 2: anything else on a port's path (a named set
#   or map, a source address, another interface, a rate limit, a queue,
#   a table flag libnftables-json(5) does not list). A dormant table is
#   skipped. Chains on other hooks (prerouting, ingress, NAT) are not
#   read.
#
#   Falls back to 'iptables-nft -S' (IPv4 only), judged the same way;
#   never reads pure 'iptables-legacy' (see decision-matrix.md).
#   A ruleset that cannot be read is an error (exit 2), not drift.
#
#   Read-only: never writes a rule.
#
# Policy file format (whitespace-delimited; '#' comments):
#
#     # proto port description
#     tcp 22  ssh
#     tcp 443 https
#     udp 53  dns-from-resolver
#     udp 6000-6010 a-range
#
# Examples:
#   firewall-auditor.sh --policy /etc/firewall.policy
#   nft -j list ruleset >ruleset.json
#   firewall-auditor.sh --policy fw.policy --ruleset ruleset.json \
#     --json-report=/tmp/fw.json
#
set -Eeuo pipefail

# The script's own directory and name by parameter expansion: no command runs before the
# library loads, so a system without coreutils on PATH meets the library's own message.
SCRIPT_DIR=.
[[ ${BASH_SOURCE[0]} != */* ]] || SCRIPT_DIR="${BASH_SOURCE[0]%/*}/"
[[ $SCRIPT_DIR == /* ]] || SCRIPT_DIR="./$SCRIPT_DIR"
SCRIPT_DIR="$(cd -- "$SCRIPT_DIR" && pwd)"
SCRIPT_NAME="${0##*/}"
SCRIPT_NAME="${SCRIPT_NAME%.sh}"

LIB_BASH="${UTILIFEX_LIB_BASH:-}"
if [[ -z $LIB_BASH ]]; then
  d="$SCRIPT_DIR"
  while [[ -n $d && $d != "/" ]]; do
    if [[ -d "$d/lib/bash" ]]; then
      LIB_BASH="$d/lib/bash"
      break
    fi
    d="${d%/*}"
  done
fi
[[ -d $LIB_BASH ]] || {
  printf '[ERROR] cannot locate lib/bash/; set UTILIFEX_LIB_BASH\n' >&2
  exit 2
}

# shellcheck source=/dev/null
. "$LIB_BASH/portable.sh"
# shellcheck source=/dev/null
. "$LIB_BASH/log.sh"
# shellcheck source=/dev/null
. "$LIB_BASH/traps.sh"
# shellcheck source=/dev/null
. "$LIB_BASH/dryrun.sh"
# shellcheck source=/dev/null
. "$LIB_BASH/json.sh"
# shellcheck source=/dev/null
. "$LIB_BASH/args.sh"

POLICY_FILE=""
RULESET_FILE=""
POLICY_ERRORS=0
POLICY_SET=""
FORMAT=""

# Reads a ruleset and the policy's "proto:port" entries; prints one tab-separated line each:
#   AGREED proto:ports            a policy entry every one of whose ports is open
#   MISSING proto:ports           ports of a policy entry that are closed
#   EXTRA proto:ports             open ports no policy entry names
#   UNJUDGED proto:ports REASON   ports whose path holds a construct it does not model
#   UNFILTERED ipv4|ipv6          no input base chain filters that IP version
#   DORMANT family table          a table flagged dormant, whose chains are not evaluated
# Every tcp and udp port, 0 to 65535, is judged for a new connection (ct state new) from an
# interface other than lo, for each IP version: its input base chains are run in priority
# order, rule by rule. nft(8), VERDICT STATEMENT: "accept and drop are absolute verdicts -
# they terminate ruleset evaluation immediately"; an accept "can still be dropped later by ...
# another ... base chain that has a higher priority number"; a drop is final. A port is open
# when every input base chain of a version ends in accept (by a rule or by its policy) and
# in one version at least. Exits 3, naming the fault, for a ruleset it cannot read.
# shellcheck disable=SC2016 # Python source, no shell expansion intended
readonly EVALUATE_PY='
import json
import shlex
import sys

UNKNOWN = "unknown"
ABSENT = "absent"
LO = "lo-not"
PORTS = 65536
OTHER_L4 = {"icmp", "icmpv6", "igmp", "sctp", "dccp", "udplite", "ah", "esp", "comp", "gre"}
TERMINAL = {"accept", "drop", "reject", "return", "continue", "jump", "goto", "vmap", "queue"}
PASSIVE = {"counter", "log"}
DOCUMENTED_FLAGS = {"owner", "persist"}


class Unjudged(Exception):
    pass


def show(obj):
    return json.dumps(obj, separators=(",", ":"), sort_keys=True)


def key_value(left, pkt):
    version, proto, port = pkt
    if not isinstance(left, dict):
        return UNKNOWN
    if "payload" in left:
        return payload_value(left["payload"], version, proto, port)
    if "meta" in left:
        key = left["meta"].get("key")
        values = {"l4proto": proto, "nfproto": f"ipv{version}", "iif": LO, "iifname": LO}
        return values.get(key, UNKNOWN)
    if "ct" in left and left["ct"].get("key") == "state" and "dir" not in left["ct"]:
        return "new"
    return UNKNOWN


def payload_value(payload, version, proto, port):
    protocol, field = payload.get("protocol"), payload.get("field")
    if protocol in ("tcp", "udp"):
        if protocol != proto:
            return ABSENT
        return port if field == "dport" else UNKNOWN
    if protocol == "th":
        return port if field == "dport" else UNKNOWN
    if protocol in OTHER_L4:
        return ABSENT
    if protocol in ("ip", "ip6"):
        if protocol != ("ip" if version == 4 else "ip6"):
            return ABSENT
        return proto if (protocol, field) == ("ip", "protocol") else UNKNOWN
    return UNKNOWN


def elements(right):
    if isinstance(right, dict) and "set" in right:
        right = right["set"]
    if isinstance(right, list):
        return right
    return [right]


def contains_one(value, element):
    if isinstance(element, dict) and "range" in element:
        low, high = element["range"]
        if isinstance(value, int) and isinstance(low, int) and isinstance(high, int):
            return low <= value <= high
        raise Unjudged("a range of something other than numbers: " + show(element))
    if isinstance(element, (dict, list)):
        raise Unjudged("an element it does not model: " + show(element))
    if value == LO:
        if element == "lo":
            return False
        raise Unjudged("an interface other than lo: " + show(element))
    if isinstance(element, int) and isinstance(value, str):
        return {6: "tcp", 17: "udp"}.get(element) == value
    return value == element


def contains(value, right):
    if isinstance(right, str) and right.startswith("@"):
        raise Unjudged("a named set or map: " + right)
    return any(contains_one(value, element) for element in elements(right))


def compare(op, value, right):
    if op in ("==", "in"):
        return contains(value, right)
    if op == "!=":
        return not contains(value, right)
    bounds = {
        "<": lambda a, b: a < b,
        ">": lambda a, b: a > b,
        "<=": lambda a, b: a <= b,
        ">=": lambda a, b: a >= b,
    }
    if op in bounds and isinstance(value, int) and isinstance(right, int):
        return bounds[op](value, right)
    raise Unjudged("a comparison it does not model: " + op + " " + show(right))


def match(expr, pkt):
    value = key_value(expr.get("left"), pkt)
    if value == ABSENT:
        return False
    if value == UNKNOWN:
        raise Unjudged(
            "a match on something other than protocol, port, ct state or lo: " + show(expr)
        )
    return compare(expr.get("op"), value, expr.get("right"))


def conditions_hold(exprs, pkt):
    """False when a match fails; True when all hold; raise Unjudged when one cannot be told."""
    unknown, statement = None, None
    for expr in exprs:
        name = next(iter(expr), None)
        if name == "match":
            try:
                if not match(expr["match"], pkt):
                    if statement is not None:
                        raise statement
                    return False
            except Unjudged as error:
                unknown = unknown or error
        elif name not in PASSIVE and name not in TERMINAL:
            statement = statement or Unjudged("a statement it does not model: " + show(expr))
    unknown = statement or unknown
    if unknown is not None:
        if any(next(iter(e), None) not in ("match",) + tuple(PASSIVE) for e in exprs):
            raise unknown
        return False
    return True


def verdict(exprs, pkt):
    for expr in exprs:
        name = next(iter(expr), None)
        if name == "vmap":
            return vmap_verdict(expr["vmap"], pkt)
        if name in TERMINAL:
            return expr
    return None


def vmap_verdict(vmap, pkt):
    value = key_value(vmap.get("key"), pkt)
    if value == ABSENT:
        return None
    if value == UNKNOWN:
        raise Unjudged("a verdict map on something it does not model: " + show(vmap))
    data = vmap.get("data")
    if isinstance(data, str):
        raise Unjudged("a named verdict map: " + data)
    for pair in elements(data):
        if contains(value, pair[0]):
            return pair[1]
    return None


class Ruleset:
    def __init__(self):
        self.chains = {}
        self.bases = []
        self.notes = []

    def add_chain(self, key, base):
        self.chains.setdefault(key, [])
        if base is not None:
            self.bases.append(base)

    def run_chain(self, key, pkt, depth):
        if key not in self.chains:
            raise Unjudged("a jump to a chain that is not in the ruleset: " + key[2])
        if depth > 64:
            raise Unjudged("more than 64 nested jumps at " + key[2])
        for rule in self.chains[key]:
            outcome = self.run_rule(key, rule, pkt, depth)
            if outcome is not None:
                return outcome
        return "return"

    def run_rule(self, key, rule, pkt, depth):
        try:
            if not conditions_hold(rule, pkt):
                return None
            decision = verdict(rule, pkt)
        except Unjudged as error:
            raise Unjudged("{} {}: {}".format(" ".join(key[:2]), key[2], error)) from None
        if decision is None or "continue" in decision:
            return None
        name = next(iter(decision))
        if name in ("accept", "drop", "return"):
            return name
        if name == "reject":
            return "drop"
        target = (key[0], key[1], (decision[name] or {}).get("target"))
        if name == "goto":
            return self.run_chain(target, pkt, depth + 1)
        if name == "jump":
            outcome = self.run_chain(target, pkt, depth + 1)
            return None if outcome == "return" else outcome
        raise Unjudged(
            "{} {}: a verdict it does not model: {}".format(
                " ".join(key[:2]), key[2], show(decision)
            )
        )

    def judge(self, version, proto, port):
        """open, closed, or (unjudged, reason) for one packet."""
        pkt = (version, proto, port)
        bases = sorted(
            (b for b in self.bases if version in b["versions"]), key=lambda b: (b["prio"], b["key"])
        )
        for base in bases:
            if base.get("unjudged"):
                return ("unjudged", base["unjudged"])
            try:
                outcome = self.run_chain(base["key"], pkt, 0)
            except Unjudged as error:
                return ("unjudged", str(error))
            if outcome == "return":
                outcome = base["policy"]
            if outcome == "drop":
                return "closed"
        return "open"


def versions_of(family):
    return {"ip": (4,), "ip6": (6,), "inet": (4, 6)}.get(family, ())


def table_flags(table):
    flags = table.get("flags", [])
    return [flags] if isinstance(flags, str) else list(flags)


def load_nft(text):
    data = json.loads(text)
    items = data["nftables"] if isinstance(data, dict) else None
    if not isinstance(items, list):
        raise ValueError("no nftables array at the top")
    ruleset, tables = Ruleset(), {}
    for item in items:
        if not isinstance(item, dict):
            raise ValueError("an element that is not an object: " + show(item))
        if "table" in item:
            add_table(ruleset, tables, item["table"])
        elif "chain" in item:
            add_nft_chain(ruleset, tables, item["chain"])
        elif "rule" in item:
            rule = item["rule"]
            key = (rule["family"], rule["table"], rule["chain"])
            ruleset.chains.setdefault(key, []).append(rule["expr"])
    return ruleset


def add_table(ruleset, tables, table):
    flags = table_flags(table)
    name = "{} {}".format(table["family"], table["name"])
    state = "active"
    if "dormant" in flags:
        state = "dormant"
        ruleset.notes.append("DORMANT\t" + name)
    elif any(flag not in DOCUMENTED_FLAGS for flag in flags):
        state = f"table {name} has flags {show(flags)}, which libnftables-json(5) does not list"
    tables[(table["family"], table["name"])] = state


def add_nft_chain(ruleset, tables, chain):
    key = (chain["family"], chain["table"], chain["name"])
    base = None
    state = tables.get(key[:2], "active")
    is_input = chain.get("type") == "filter" and chain.get("hook") == "input"
    if is_input and versions_of(chain["family"]) and state != "dormant":
        base = {
            "key": key,
            "prio": chain.get("prio", 0),
            "policy": chain.get("policy", "accept"),
            "versions": versions_of(chain["family"]),
        }
        if state != "active":
            base["unjudged"] = state
    ruleset.add_chain(key, base)


IPT_TARGETS = {
    "ACCEPT": {"accept": None},
    "DROP": {"drop": None},
    "REJECT": {"drop": None},
    "RETURN": {"return": None},
}
IPT_SKIP = {"-m": 1, "--comment": 1, "--reject-with": 1}


def ipt_match(left, negated, right):
    return {"match": {"op": "!=" if negated else "==", "left": left, "right": right}}


def ipt_ports(value):
    parts = []
    for part in value.split(","):
        low, _, high = part.partition(":")
        if not low.isdigit() or (high and not high.isdigit()):
            return {"set": [{"iptables ports": value}]}
        parts.append({"range": [int(low), int(high)]} if high else int(low))
    return {"set": parts}


def ipt_option(option, value, proto, negated):
    if option == "-p" and value.lower() == "all":
        return {"counter": None}
    if option == "-p":
        return ipt_match({"meta": {"key": "l4proto"}}, negated, value.lower())
    if option in ("--dport", "--destination-port", "--dports", "--destination-ports"):
        left = {"payload": {"protocol": proto or "?", "field": "dport"}}
        return ipt_match(left, negated, ipt_ports(value))
    if option in ("--ctstate", "--state"):
        return ipt_match({"ct": {"key": "state"}}, negated, value.lower().split(","))
    if option in ("-i", "--in-interface"):
        return ipt_match({"meta": {"key": "iifname"}}, negated, value)
    return ipt_match({"iptables": option}, negated, value)


def ipt_rule(words, userchains):
    exprs, proto, negated, i = [], None, False, 0
    while i < len(words):
        word = words[i]
        if word == "!":
            negated, i = True, i + 1
            continue
        value = words[i + 1] if i + 1 < len(words) else ""
        if word in IPT_SKIP or word.startswith("--log-"):
            i += 2
        elif word in ("-j", "-g"):
            exprs.append(ipt_target(word, value, userchains))
            i += 2
        else:
            if word == "-p":
                proto = value.lower()
            exprs.append(ipt_option(word, value, proto, negated))
            i += 2
        negated = False
    return exprs


def ipt_target(option, target, userchains):
    if target in userchains:
        return {"goto" if option == "-g" else "jump": {"target": target}}
    if target == "LOG":
        return {"log": {}}
    return IPT_TARGETS.get(target, {"iptables": "-j " + target})


def load_iptables(text):
    ruleset, policies, userchains, lines = Ruleset(), {}, set(), []
    for number, line in enumerate(text.splitlines(), 1):
        words = shlex.split(line)
        if not words:
            continue
        if words[0] == "-P" and len(words) == 3:
            policies[words[1]] = words[2].lower()
        elif words[0] == "-N" and len(words) == 2:
            userchains.add(words[1])
        elif words[0] == "-A" and len(words) >= 2:
            lines.append(words)
        else:
            raise ValueError(f"line {number} is not -P, -N or -A: {line}")
    for words in lines:
        key = ("ip", "filter", words[1])
        ruleset.chains.setdefault(key, []).append(ipt_rule(words[2:], userchains))
    if "INPUT" in policies:
        ruleset.add_chain(
            ("ip", "filter", "INPUT"),
            {
                "key": ("ip", "filter", "INPUT"),
                "prio": 0,
                "versions": (4,),
                "policy": "drop" if policies["INPUT"] == "drop" else "accept",
            },
        )
    return ruleset


def collect_ints(obj, out):
    if isinstance(obj, bool):
        return
    if isinstance(obj, int):
        if 0 <= obj < PORTS:
            out.update((obj, obj + 1))
    elif isinstance(obj, dict):
        for value in obj.values():
            collect_ints(value, out)
    elif isinstance(obj, list):
        for value in obj:
            collect_ints(value, out)


def pieces(ruleset, policy):
    bounds = {0, PORTS}
    collect_ints(list(ruleset.chains.values()), bounds)
    for _, low, high in policy:
        bounds.update((low, high + 1))
    edges = sorted(bound for bound in bounds if 0 <= bound <= PORTS)
    return list(zip(edges, edges[1:], strict=False))


def answer(ruleset, versions, proto, port):
    answers = [ruleset.judge(version, proto, port) for version in versions]
    for item in answers:
        if isinstance(item, tuple):
            return item
    return "open" if "open" in answers else "closed"


def span(proto, low, high):
    return f"{proto}:{low}" if low == high else f"{proto}:{low}-{high}"


def merged(ruleset, versions, policy):
    """Runs of (proto, low, high, answer) over the whole port space."""
    runs = []
    for proto in ("tcp", "udp"):
        for low, end in pieces(ruleset, policy):
            result = answer(ruleset, versions, proto, low)
            if runs and runs[-1][0] == proto and runs[-1][3] == result:
                runs[-1][2] = end - 1
            else:
                runs.append([proto, low, end - 1, result])
    return runs


def covered(runs, proto, low, high, wanted):
    return [
        (max(low, r[1]), min(high, r[2]))
        for r in runs
        if r[0] == proto and r[3] == wanted and r[1] <= high and r[2] >= low
    ]


def report(runs, policy):
    for proto, low, high, result in runs:
        if isinstance(result, tuple):
            print(f"UNJUDGED\t{span(proto, low, high)}\t{result[1]}")
    for proto, low, high in policy:
        closed = covered(runs, proto, low, high, "closed")
        open_ = sum(b - a + 1 for a, b in covered(runs, proto, low, high, "open"))
        for a, b in closed:
            print("MISSING\t" + span(proto, a, b))
        if open_ == high - low + 1:
            print("AGREED\t" + span(proto, low, high))
    for proto, low, high, result in runs:
        if result != "open":
            continue
        for a, b in uncovered(proto, low, high, policy):
            print("EXTRA\t" + span(proto, a, b))


def uncovered(proto, low, high, policy):
    spans, start = [], low
    for p, a, b in sorted(policy):
        if p != proto or b < start or a > high:
            continue
        if a > start:
            spans.append((start, a - 1))
        start = max(start, b + 1)
    if start <= high:
        spans.append((start, high))
    return spans


def read_policy(entries):
    policy = []
    for entry in entries:
        proto, _, ports = entry.partition(":")
        low, _, high = ports.partition("-")
        policy.append((proto, int(low), int(high or low)))
    return policy


def main(argv):
    form, path, entries = argv[1], argv[2], argv[3:]
    try:
        with open(path, encoding="utf-8") as handle:
            text = handle.read()
        ruleset = load_nft(text) if form == "nft" else load_iptables(text)
    except (OSError, ValueError, KeyError, TypeError, AttributeError) as error:
        print(
            f"the ruleset could not be read: {type(error).__name__}: {error}",
            file=sys.stderr,
        )
        return 3
    versions = (4, 6) if form == "nft" else (4,)
    for version in versions:
        if not any(version in base["versions"] for base in ruleset.bases):
            print(f"UNFILTERED\tipv{version}")
    for note in ruleset.notes:
        print(note)
    report(merged(ruleset, versions, read_policy(entries)), read_policy(entries))
    return 0


sys.exit(main(sys.argv))
'

# shellcheck disable=SC2317 # called by args_parse_common (lib/bash/args.sh) for --help
# shellcheck disable=SC2329 # args_parse_common calls usage for -h and --help
usage() {
  cat <<USAGE
$SCRIPT_NAME: audit firewall ruleset against an allow-list policy.

Usage:
  $SCRIPT_NAME --policy PATH [--ruleset PATH] [OPTIONS]

Options:
  --policy PATH     Allow-list policy (whitespace: 'proto port desc';
                    # comments). proto is tcp or udp; port is a number
                    or a range such as 6000-6010.
  --ruleset PATH    Read the ruleset from this file instead of the host:
                    the JSON 'nft -j list ruleset' prints, or the text
                    'iptables-nft -S' prints (a first line starting with
                    '-'). The text 'nft list ruleset' prints is refused:
                    its meaning is nft's to decide, so give the JSON.

Universal options:
  -h, --help, --version, -n / --dry-run, --json-report=PATH, --log-level=LEVEL

Notes:
  - Reads 'nft -j list ruleset' first; falls back to 'iptables-nft -S'
    (IPv4 only).
  - Every tcp and udp port is judged for a new connection from any
    interface but lo: open, closed, or not judged. Rules run in order: a
    drop or reject is final, an accept ends its chain, and a port is open
    when every input base chain of an IP version accepts it.
  - Judged: filter base chains on the input hook (ip, ip6, inet), the
    chains they jump or go to, and matches on tcp/udp/th dport, meta
    l4proto, meta nfproto, ct state and iif/iifname lo. Any other
    construct on a port's path is named and not judged. Dormant tables
    are skipped. Chains on other hooks (prerouting, ingress, NAT) are
    not read: a port judged open may still be dropped or redirected there.
  - Exits 1 on drift and on an IP version with no input chain (every port
    open); 2 when the ruleset or the policy cannot be read, or a port is
    not judged.
  - Read-only: never modifies firewall state.
  - Run as root (or with NET_ADMIN) to read the live ruleset.
USAGE
}

# The options that take their value as the next word: args_parse_common never reads that
# value as a universal flag.
args_value_options --policy --ruleset

parse_local_flags() {
  while [[ $# -gt 0 ]]; do
    case "$1" in
      --policy)
        require_value "$@"
        POLICY_FILE="$2"
        shift 2
        ;;
      --policy=*)
        POLICY_FILE="${1#*=}"
        shift
        ;;
      --ruleset)
        require_value "$@"
        RULESET_FILE="$2"
        shift 2
        ;;
      --ruleset=*)
        RULESET_FILE="${1#*=}"
        shift
        ;;
      *) die "unknown argument: $1" ;;
    esac
  done
}

# parse_policy FILE: set POLICY_SET to the "proto:port" entries, one per line, sorted;
# report each line that is not one.
parse_policy() {
  local file="$1" line stripped proto port rest number=0
  while IFS= read -r line || [[ -n $line ]]; do
    number=$((number + 1))
    stripped="${line#"${line%%[![:space:]]*}"}"
    [[ -z $stripped || $stripped == \#* ]] && continue
    read -r proto port rest <<<"$stripped"
    if [[ $proto =~ ^(tcp|udp)$ && $port =~ ^[0-9]+(-[0-9]+)?$ ]]; then
      POLICY_SET+="$proto:$port"$'\n'
    else
      POLICY_ERRORS=$((POLICY_ERRORS + 1))
      warn "policy $file line $number is not 'tcp|udp PORT [description]': $stripped"
      report_add_error "policy line $number unreadable: $stripped"
    fi
  done <"$file"
  POLICY_SET="$(LC_ALL=C sort -u <<<"${POLICY_SET%$'\n'}")"
}

# read_live OUT: the live ruleset into OUT; sets FORMAT to nft or iptables.
read_live() {
  local out="$1" rc=0 message
  if have nft; then
    nft -j list ruleset >"$out" 2>"$out.err" || rc=$?
    if ((rc == 0)); then
      report_set_param source "nft-json-list-ruleset"
      FORMAT=nft
      return 0
    fi
    message="$(<"$out.err")"
    warn "nft -j list ruleset failed (exit $rc: ${message##*$'\n'}); falling back to iptables-nft"
  fi
  have iptables-nft || fail "no readable ruleset: install nftables (preferred) or iptables-nft, and run as root"
  rc=0
  iptables-nft -S >"$out" 2>"$out.err" || rc=$?
  if ((rc != 0)); then
    message="$(<"$out.err")"
    fail "iptables-nft -S failed (exit $rc): ${message##*$'\n'}; the ruleset could not be read (try sudo)"
  fi
  report_set_param source "iptables-nft-S"
  FORMAT=iptables
}

# fixture_format FILE: nft for JSON (a first non-blank character '{'), iptables for a first
# non-blank line starting with '-'; anything else is refused.
fixture_format() {
  local line
  while IFS= read -r line || [[ -n $line ]]; do
    line="${line#"${line%%[![:space:]]*}"}"
    [[ -n $line ]] || continue
    case "$line" in
      \{*) printf 'nft' ;;
      -*) printf 'iptables' ;;
      *) printf 'text' ;;
    esac
    return 0
  done <"$1"
  printf 'empty'
}

# list_drift NAME LABEL WHAT LINES: log and report each line of a drift class.
list_drift() {
  local name="$1" label="$2" what="$3" line n=0
  while IFS= read -r line; do
    [[ -n $line ]] || continue
    n=$((n + 1))
    warn "$label $line ($what)"
    report_add_error "$name: $line"
  done <<<"$4"
  report_set_count "$name" "$n"
  DRIFT=$((DRIFT + n))
}

main() {
  args_parse_common "$@"
  parse_local_flags "${ARGS_REMAINING[@]+"${ARGS_REMAINING[@]}"}"

  trap_init
  log_init "$SCRIPT_NAME"
  report_init "$SCRIPT_NAME" "networking"
  report_set_param policy "${POLICY_FILE:-}"
  report_set_param ruleset_file "${RULESET_FILE:-}"
  report_set_param dry_run "$DRY_RUN"

  dry_run_banner

  [[ -n $POLICY_FILE ]] || fail "--policy is required"
  [[ -f $POLICY_FILE && -r $POLICY_FILE ]] || fail "policy file not found or not readable: $POLICY_FILE"
  [[ -z $RULESET_FILE || (-f $RULESET_FILE && -r $RULESET_FILE) ]] ||
    fail "ruleset file not found or not readable: $RULESET_FILE"
  # The inputs are checked on any system, so a bad policy line is named before the
  # platform refusal: a usage error is a usage error everywhere.
  parse_policy "$POLICY_FILE"
  local os
  os="$(os_kind)"
  [[ $os == linux ]] || fail "Linux only (uses nftables/iptables)"

  if [[ -z $RULESET_FILE ]] && would_run; then
    note "DRY-RUN: would run 'nft -j list ruleset' (or 'iptables-nft -S') and judge it"
    report_finalize "dry-run" 0
    [[ -z $JSON_REPORT_PATH ]] || report_emit "$JSON_REPORT_PATH"
    exit 0
  fi
  have python3 || fail "python3 is not installed: it judges the ruleset"

  local work ruleset
  work="$(mktemp -d)"
  cleanup_push rm -rf -- "$work"
  if [[ -n $RULESET_FILE ]]; then
    ruleset="$RULESET_FILE"
    FORMAT="$(fixture_format "$RULESET_FILE")"
    case "$FORMAT" in
      text) fail "$RULESET_FILE is not JSON: give the output of 'nft -j list ruleset' (the text form of 'nft list ruleset' is not read) or of 'iptables-nft -S'" ;;
      empty) fail "$RULESET_FILE is empty: 'nft -j list ruleset' prints a JSON object even for an empty ruleset" ;;
      *) report_set_param source "fixture-$FORMAT" ;;
    esac
  else
    ruleset="$work/ruleset"
    read_live "$ruleset"
  fi
  [[ $FORMAT == nft ]] || report_add_warning "iptables-nft -S covers IPv4 only; IPv6 not read"
  local judged="" rc=0 policy_args=()
  [[ -z $POLICY_SET ]] || mapfile -t policy_args <<<"$POLICY_SET"
  judged="$(python3 -I -c "$EVALUATE_PY" "$FORMAT" "$ruleset" \
    "${policy_args[@]+"${policy_args[@]}"}" 2>"$work/judge.err")" || rc=$?
  ((rc == 0)) || fail "the ruleset could not be judged (exit $rc): $(<"$work/judge.err")"
  audit_model "$judged"
}

# audit_model JUDGED: report the evaluator's lines and exit.
audit_model() {
  local judged="$1" label where reason unjudged=0 unfiltered=0 n_both=0 extra="" missing=""
  while IFS=$'\t' read -r label where reason; do
    case "$label" in
      AGREED) n_both=$((n_both + 1)) ;;
      EXTRA) extra+="$where"$'\n' ;;
      MISSING) missing+="$where"$'\n' ;;
      UNFILTERED)
        unfiltered=$((unfiltered + 1))
        warn "UNFILTERED $where (no input chain: every port is open)"
        report_add_error "unfiltered $where: no input chain"
        ;;
      DORMANT) note "dormant table skipped (its chains are not evaluated): $where" ;;
      UNJUDGED)
        unjudged=$((unjudged + 1))
        record_error "not judged: $where: $reason"
        ;;
      "") ;;
      *) fail "the evaluator printed a line it should not: $label" ;;
    esac
  done <<<"$judged"

  DRIFT=0
  list_drift extra EXTRA "open in firewall, NOT in policy" "$extra"
  list_drift missing MISSING "in policy, NOT open in firewall" "$missing"
  report_set_count agreed "$n_both"
  report_set_count unfiltered "$unfiltered"
  report_set_count unjudged "$unjudged"
  report_set_count policy_errors "$POLICY_ERRORS"

  local rc=0 status="success"
  if ((unjudged > 0 || POLICY_ERRORS > 0)); then
    rc=2
  elif ((DRIFT > 0 || unfiltered > 0)); then
    rc=1
  fi
  ((rc == 0)) || status="failure"
  report_finalize "$status" "$rc"
  if [[ -n $JSON_REPORT_PATH ]]; then
    report_emit "$JSON_REPORT_PATH"
    note "wrote report to $JSON_REPORT_PATH"
  fi
  note "summary: agreed=$n_both drift=$DRIFT unfiltered=$unfiltered not-judged=$unjudged"
  exit "$rc"
}

main "$@"
