# Recipe: wire `firewall-auditor.sh` (held) into a weekly drift alarm

**Uses held scripts.** This recipe uses `firewall-auditor.sh` (held), which is held because the iptables reader misreads options that take two values, such as `--tcp-flags`, and can report agreement that is not there.
`bin/install.sh` installs a held script only when given `--include-held`.

> **Outcome:** every host's allowed-inbound-ports are checked
> against an in-repo policy file. Drift (someone opened port 8080
> for "five minutes" three weeks ago) gets paged on weekly.

## Why bother?

The firewall is the perimeter, and the place where a "just for
debugging" rule outlives its rationale by years. By the time
someone notices `tcp:9999` is open everywhere, half the fleet has
inherited it through a config-management run.

Codifying *which* ports are allowed in version control turns this
from forensics into a normal alert.

## Prerequisites

- nftables-based host (every modern distro). `nft` available; CAP_NET_ADMIN
  on the auditor.
- Write access to a config repo for the policy file.
- A root-owned install of utilifex, because the auditor and its
  timer run as root, and root must never run a clone, `.venv` or
  launcher that an ordinary user can write. Set it up once. Root
  needs `uv` on its `PATH` for this (`sudo uv --version` must work):

  ```bash
  sudo git clone https://github.com/avitai/utilifex.git /opt/utilifex
  cd /opt/utilifex && sudo uv sync --locked && sudo bin/install.sh --include-held --prefix /usr/local/bin
  ```

  The clone is root-owned and lives in `/opt/utilifex`; the launchers
  this writes into `/usr/local/bin` name that clone and its `.venv`.

  The commands below call its launchers by full path in
  `/usr/local/bin`.

## Steps

### 1. Author the policy file

`/etc/firewall.policy`:

```text
# /etc/firewall.policy, managed by the perimeter team.
# Format: <proto> <port> <description>
# Anything not listed is drift.

tcp 22   ssh
tcp 80   http-redirect
tcp 443  https
udp 53   dns-resolver-only
```

The format is intentionally tiny: protocol, port, free-text
description. The auditor only consumes `proto:port`; the
description is for humans reviewing the file.

Land it in your config-management repo (Ansible, NixOS, Salt). The
deployed `/etc/firewall.policy` should be a managed file with a
`Last reviewed:` comment.

### 2. Run the auditor manually

Run it as root from the root-owned install:

```bash
# firewall-auditor.sh is held, not yet released (its --help says why)
sudo /usr/local/bin/utilifex-networking-firewall-auditor \
    --policy /etc/firewall.policy \
    --json-report=/tmp/fw.json
jq . /tmp/fw.json
```

Read the report:

- `counts.agreed`: policy entries whose every port is open (good).
- `counts.extra`: port ranges open in firewall but **not** in policy
  (drift). An input chain whose policy is `accept`, or a rule such
  as `ct state new accept`, shows here as wide ranges
  (`tcp:0-21`, `tcp:23-65535`).
- `counts.missing`: ports in policy but **not** open in firewall
  (under-provisioning).
- `counts.unfiltered`: IP versions (IPv4, IPv6) with no input chain
  at all (a finding, exit 1).
- `counts.unjudged`: port ranges whose path holds a construct the
  auditor does not model, each named with the rule that holds it:
  a named set (`dport @ports`) or map, a source address, an
  interface other than `lo`, a rate limit, a queue, a table flag
  libnftables-json(5) does not list. The run exits 2, since the
  result is incomplete.

The auditor reads nft's own JSON (`nft -j list ruleset`) and runs
every tcp and udp port, as a new connection from any interface but
`lo`, through each `type filter` base chain on the `input` hook of
an `ip`, `ip6` or `inet` table, rule by rule and in order, following
`jump`, `goto` and `return`. nft(8): "accept and drop are absolute
verdicts", so a `drop` before an `accept` of the same port closes
it, and an `accept` "can still be dropped" by a later base chain: a
port is open when every input chain of its IP version accepts it.
It judges matches on the port (`tcp`/`udp`/`th dport`, ranges and
anonymous sets), `meta l4proto`, `meta nfproto`, `ct state` and
`iif`/`iifname lo`, and anonymous verdict maps on those; a dormant
table is skipped. Chains on other hooks (prerouting, ingress, NAT)
are not read. To audit a ruleset captured elsewhere, give the JSON
with `--ruleset`.

The first run usually shows several `extra` entries. Triage each:

- **Real legitimate use** → add to the policy file.
- **Forgotten debug rule** → remove the rule from the firewall.
- **Container runtime opening ports automatically** (Docker, k8s
  service) → add the rule with a comment explaining who manages
  it (this prevents the next person assuming it's a leak).

### 3. Wire into a cron / systemd timer

Generate the timer with `systemd-timer-builder.py` (`exec` is a
single-line TOML string here, so it stays on one line):

```toml
# firewall-auditor.sh is held, not yet released (its --help says why)
# /etc/utilifex-timers/firewall-audit.toml
name        = "firewall-audit"
description = "Weekly firewall-vs-policy audit"
exec        = "/usr/local/bin/utilifex-networking-firewall-auditor --policy /etc/firewall.policy --json-report=/var/log/firewall-audit.json"
on_calendar = "Sun *-*-* 04:00:00"
persistent  = true
```

```bash
sudo /usr/local/bin/utilifex-automation-systemd-timer-builder \
    --spec /etc/utilifex-timers/firewall-audit.toml \
    --output /etc/systemd/system/ \
    --enable --system
```

### 4. Alert on drift

The auditor's JSON lists every finding (extra, missing, default
accept, unfiltered) in `errors`, and rules that accept any port in
`warnings`. A simple alerting hook on a logging pipeline (your own
script):

```bash
#!/usr/bin/env bash
# firewall-audit-alert.sh
JSON="${1:-/var/log/firewall-audit.json}"
STATUS=$(jq -r '.exit_code' "$JSON")
if [ "$STATUS" -ne 0 ]; then
    # Whatever your alert hook is (2: the ruleset could not be judged in full):
    echo "firewall audit on $(hostname) exited $STATUS"
    jq '.errors[]?, .warnings[]?' "$JSON"
    exit 1
fi
```

Route its output and exit code into your alerting system, or chain
it to the existing log-shipping pipeline.

### 5. Audit the audit (once)

The policy file itself is a security-critical artifact. Track it:

- Every change goes through PR review.
- The auditor itself doesn't *enforce*: it observes. Enforcement
  happens via your config management (the actual nftables rules
  must match policy via Ansible / Nix / Puppet).
- Quarterly: review the past weekly results and look for "this
  rule keeps re-appearing": that's config-management drift you need
  to fix at the source. The timer above overwrites one JSON file
  each week, so ship each run's report to your log pipeline to keep
  the history.

## Verification

- After the first manual run, drift goes to zero on the second run
  (you've either added the entries to policy or removed the rules).
- The weekly timer's JSON shows `agreed > 0` and
  `extra == 0 && missing == 0`.
- A deliberate `nft add rule inet filter input tcp dport 8080 accept`
  creates an `extra` entry on the next run.

## Rollback

The auditor is read-only. To stop running it:

```bash
sudo systemctl disable --now firewall-audit.timer
sudo rm /etc/systemd/system/firewall-audit.{service,timer}
sudo systemctl daemon-reload
```

The firewall itself stays exactly as the auditor found it.

## Anti-patterns

- **Auto-adding `extra` entries to policy.** Defeats the gate.
  The policy file is *intent*, not a snapshot.
- **`firewall-auditor.sh --apply` (held)**: there is no `--apply`. The
  auditor is read-only by design; it doesn't have an authority to
  decide whether to remove a rule (automated firewall surgery is
  not to be trusted).
- **Per-host policy files**. Land one policy per *role*
  (web-frontend.policy, db-backend.policy) in the config repo;
  per-host drift is a config-mgmt failure.
- **Ignoring `missing`**: a service that *should* be exposed but
  isn't is just as bad as a leak. Read both sides.
- **Skipping the description column.** Six months later "tcp 47000"
  in the policy file with no comment is a mystery. Always include
  the role.
