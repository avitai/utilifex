# `networking`: guide

> TCP probes, DNS health, firewall audits, WireGuard config gen.
> The four shipped here answer:
>
> *Is the deploy target reachable from this CI runner?*
> *Is DNS in the bad state again?*
> *Did the firewall drift from policy?*
> *Can WireGuard server and peer configs come from one spec?*

## What's in here

| Script | What it does |
|---|---|
| [`port-reachability.sh`](port-reachability.sh) | Parallel TCP probe across many `host:port` (or `[IPv6]:port`) pairs (CLI-repeatable or one-per-line file). Per-target latency in ms (bash 5 or later); concurrency tunable. Probes with bash `/dev/tcp` under `timeout`, or with `nc -z -w` where `timeout` is missing. A target that is not a host name or address with a valid port is refused (exit 2) and the rest are still probed. |
| [`dns-health.sh`](dns-health.sh) | `dig @resolver name` matrix: per-resolver mean/max latency over `--runs`, plus a *consistency check*: every run of every resolver must return the same sorted set of records of the queried type, those at the end of a CNAME chain included. A query fails on no reply or on a response status other than NOERROR (dig exits 0 for SERVFAIL and NXDOMAIN, so the status is read from the header); NODATA (NOERROR, no record of the type, a CNAME chain that ends without one included) is its own finding. Exits 1 on any failed query, NODATA or inconsistency, 2 when dig fails or its output cannot be read. |
| [`firewall-auditor.sh`](firewall-auditor.sh) (held) | Read-only audit of nft's own JSON, `nft -j list ruleset` (preferred), or `iptables-nft -S` (fallback). Runs every tcp and udp port through the input base chains rule by rule, in order, and calls each open, closed or not judged; compares the open ports with an allow-list policy file and reports drift in both directions and IP versions with no input chain. A port whose path holds a construct it does not model (a named set or map, a source address, another interface) is named and not judged (exit 2). |
| [`wireguard-peer-gen.py`](wireguard-peer-gen.py) (held) | Read a TOML spec describing one server + N peers; mint keys via `wg genkey`/`wg pubkey`; emit `wg-quick`-compatible `<server-name>.conf` + `<peer-name>.conf` files (mode 0600). Keeps existing private keys; a run that would change an existing config writes nothing and exits 2 unless `--overwrite`. |

Every script supports `--help`, `--version`, `--dry-run`,
`--json-report=PATH`, `--log-level=LEVEL`.

## Why these four (and not all the obvious tools)?

Left out on purpose: `pcap-analyzer`, `ssh-tunnel-manager`,
`tailscale-fleet-audit`. The reasons:

- **`pcap-analyzer`** without `scapy`/`dpkt` would be a thin shim
  over `tshark`; no value-add. Use `tshark -z` directly.
- **`ssh-tunnel-manager`** duplicates `autossh` + a systemd unit;
  the better path is to generate the unit via the
  [automation/](../automation/systemd-timer-builder.py) tooling.
- **`tailscale-fleet-audit`** is vendor-specific (Tailscale's
  `tailscale status` is the right tool); covered in the matrix.

The four shipped here cover the **protocol-agnostic, CI-applicable**
core of the workflow. Every one runs in seconds; only the firewall
auditor's read of the live ruleset needs root.

> :warning: **nftables-primary.** nftables is the default packet
> filter on current major distributions, and iptables is in legacy
> maintenance mode. The firewall auditor tries
> `nft -j list ruleset` first; the fallback is `iptables-nft -S`
> (the compatibility layer that translates iptables syntax to
> nftables rules behind the scenes).

## Recommended adoption sequence

1. **First, `port-reachability.sh` in your CI smoke job.** Three
   targets minimum: registry, DB, internal API. Fail the deploy
   if any is unreachable.
2. **Next, `dns-health.sh` from one trusted host.** Daily cron;
   shoot a JSON to your monitoring stack. The first time DNS goes
   wonky you'll thank yourself for the trend graph.
3. **Then `firewall-auditor.sh` (held) on every prod host weekly.**
   Cron + `--policy /etc/firewall.policy`. Drift is paged on; the
   policy file lives in your config repo. Recipe:
   [`nftables-policy-gate.md`](recipes/nftables-policy-gate.md).
4. **First VPN need, `wireguard-peer-gen.py` (held).** Single TOML
   spec, one command, configs ready for `wg-quick up`. Recipe:
   [`wireguard-mesh-bootstrap.md`](recipes/wireguard-mesh-bootstrap.md).

## Universal flags & contracts

- `--json-report=PATH` writes a schema-v1 JSON report. Same shape
  as every other category.
- `--dry-run` prints what would be probed / queried / generated
  without probing, querying, or writing configs.
- `--log-level=LEVEL` sets log verbosity (`DEBUG`, `INFO`, `WARN`,
  `ERROR`).

## Universal escape hatches

- `port-reachability.sh --concurrency 32` for big fan-out probes
  on networks with low jitter.
- `dns-health.sh --type AAAA` to specifically test IPv6 resolution.
- `firewall-auditor.sh --ruleset ruleset.json` (held) to judge a ruleset
  captured with `nft -j list ruleset` (or `iptables-nft -S`), for
  example from a CI runner without NET_ADMIN. The text of
  `nft list ruleset` is refused: give the JSON.
- `utilifex-networking-wireguard-peer-gen --overwrite` (held) when the spec
  changed in a way that changes an existing config (a new peer
  changes the server config). Private keys in existing configs are
  kept either way, so `--overwrite` never rotates a key; without it,
  such a run writes nothing and exits 2, and a re-run of an
  unchanged spec changes nothing. To rotate a key, delete that
  config and re-run with `--overwrite`.

## A word on permissions

- `port-reachability.sh` and `dns-health.sh`: read-only network
  probes; no root needed.
- `firewall-auditor.sh` (held): needs CAP_NET_ADMIN (or root) to read the
  live ruleset. Without privileges, use `--ruleset PATH` against a
  dump captured with `nft -j list ruleset`.
- `wireguard-peer-gen.py` (held): only invokes `wg genkey`/`wg pubkey` (no
  privileges needed for key gen). Installing the configs into
  `/etc/wireguard/` and running `wg-quick up` is a separate root
  step.

## See also

- [`decision-matrix.md`](decision-matrix.md): nftables vs iptables;
  ss vs netstat; dig vs dog; tcpdump vs tshark vs Wireshark; mtr;
  WireGuard vs Tailscale vs Headscale vs NetBird; Cilium / pwru;
  iperf3; nmap.
- [`recipes/nftables-policy-gate.md`](recipes/nftables-policy-gate.md):
  wire `firewall-auditor.sh` (held) into a weekly drift alarm.
- [`recipes/dns-incident-triage.md`](recipes/dns-incident-triage.md):
  turn `dns-health.sh` into a 60-second triage script.
- [`recipes/wireguard-mesh-bootstrap.md`](recipes/wireguard-mesh-bootstrap.md):
  go from zero to a 4-peer hub-and-spoke WireGuard network.
