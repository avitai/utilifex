# `networking`: third-party tools decision matrix

> The four scripts in this category are protocol-agnostic glue.
> This matrix picks the larger pieces of the networking ecosystem
> alongside them.

## Quick verdict

- **Use [`nftables`](https://www.nftables.org/) over iptables.**
  Default on current major distributions; iptables is in legacy
  maintenance mode, so new `iptables` rules target a legacy
  interface. The compatibility layer (`iptables-nft`) exists but
  **emit nftables natively for new rules.**
- **Use [`ss`](https://man.archlinux.org/man/ss.8) over `netstat`.**
  Newer, faster (kernel-direct via netlink), more output. `netstat`
  (net-tools) is deprecated.
- **Use [`dog`](https://github.com/ogham/dog) over `dig`** for
  daily-driver DNS queries: colorized, more humane output. Use
  `dig` for scripting (it's stable, ubiquitous, and `+short` /
  `+stats` flags are well-documented). The toolkit's `dns-health.sh` uses dig.
- **Use [`mtr`](https://www.bitwizard.nl/mtr/) over `traceroute`**:
  it's `traceroute + ping` in one screen. Standard on every distro.
- **Use [WireGuard](https://www.wireguard.com/) for VPNs.** In the
  kernel since 5.6, dead-simple config. Skip OpenVPN / IPsec for new
  deployments.
- **Use [Tailscale](https://tailscale.com/) when you want managed
  WireGuard.** It's a control plane on top of WireGuard; NAT
  traversal, ACLs, MagicDNS. A fit for orgs that don't want to run
  their own coordinator.
- **Use [Headscale](https://github.com/juanfont/headscale)** if you
  want Tailscale's UX without the SaaS dependency. Self-hosted,
  open-source, control-plane-compatible.
- **Use `iperf3`** for bandwidth tests. `iperf2` is the older,
  multi-cast-capable variant: modern UDP/TCP throughput tests want
  iperf3.
- **Use `nmap`** for service discovery + light security scanning.
  CIDR sweeps, version probes, NSE scripts. Always run with
  `--max-rate` on shared infrastructure to avoid IDS noise.
- **Use [`tshark`](https://www.wireshark.org/docs/man-pages/tshark.html)
  for scriptable PCAP analysis.** Full Wireshark dissectors, command
  line. `tcpdump` for capture; `tshark`/`Wireshark` for analysis.

## Comparison

### Firewalling

| Tool | Status | Strengths | Weaknesses |
|---|---|---|---|
| **nftables** | default on current distros | Cleaner syntax; sets/maps/meters; one-pass evaluation; Netfilter project's actively-developed path | Learning curve if you knew iptables |
| **iptables-nft** | compatibility layer | iptables syntax → nftables rules; useful for legacy automation | Translation can produce surprising rule layouts |
| **iptables-legacy** | :rotating_light: deprecated | The previous default | Use only on RHEL 7 / CentOS 7 era hosts you can't upgrade |
| **firewalld** | active | Distro-friendly abstraction over nftables; D-Bus API | Extra layer; production tooling often bypasses it |
| **ufw** | active | Trivial syntax for laptops/desktops | Hides the underlying rules; not a server tool |
| **eBPF / Cilium** | active | L3-L7 in the kernel; per-pod policy | Kubernetes-shaped problem |

### Diagnosis (read-only)

| Tool | Replaces | Strengths |
|---|---|---|
| **`ss`** | `netstat` | Faster (netlink); broader output; part of iproute2 |
| **`dog`** | `dig` for daily use | Rust; pretty output; DNS-over-TLS/HTTPS support |
| **`dig`** | n/a (the reference) | Ubiquitous; stable; well-known `+stats` syntax |
| **`mtr`** | `traceroute + ping` | Live RTT per hop, packet-loss percentage |
| **`tcpdump`** | n/a (the reference) | Raw packet capture; in every distro |
| **`tshark`** | scripted Wireshark | Full Wireshark dissectors on the CLI |
| **`Wireshark`** | n/a | The reference packet analyzer (GUI) |
| **`pwru`** | guesswork on packet drops | eBPF-based "where is this packet getting dropped?" |

### Bandwidth / latency benchmarks

| Tool | Use for | Notes |
|---|---|---|
| **`iperf3`** | TCP/UDP throughput | Standard; pairs with the toolkit's `port-reachability.sh` for "is the link up?" |
| **`hyperfine`** | wallclock-only, command-level | Covered in [performance/](../performance/) |
| **`netperf`** | latency + jitter benchmarks | Niche; iperf3 covers most needs |

### VPN / mesh networking

| Tool | Replaces | Strengths | Weaknesses |
|---|---|---|---|
| **WireGuard** | OpenVPN, IPsec for new deploys | Kernel-side; fast; tiny attack surface | Manual config / coordinator |
| **Tailscale** | manual WireGuard mesh | NAT traversal; ACLs; MagicDNS; managed control plane | Hosted control plane is SaaS |
| **Headscale** | Tailscale control plane | Self-hosted; protocol-compatible | Smaller community; less polish |
| **NetBird** | Tailscale-style mesh | Self-hosted-or-cloud; native ACL UI | Smaller; less mature |
| **OpenVPN** | n/a (legacy) | Mature, ubiquitous | Slow vs WireGuard; bigger attack surface |

### Service discovery / scanning

| Tool | Use for | Caveats |
|---|---|---|
| **`nmap`** | port + service discovery; NSE scripts | Use `--max-rate` on shared networks |
| **`masscan`** | high-rate IP/port sweeps | Internet-scale only; don't scan random ranges |
| **`port-reachability.sh`** (this) | "is one specific port up?" | Per-target latency; CI-friendly |

## When does a toolkit script overlap with the third-party tool?

| Toolkit script | Overlaps with | Difference |
|---|---|---|
| `port-reachability.sh` | `nc -zv host port` in a shell loop | Parallel job-pool, schema-v1 JSON, exit 1 if any target is unreachable. |
| `dns-health.sh` | manual `for r in ...; do dig @$r ...; done` | Per-resolver latency aggregation **and** cross-resolver consistency check. |
| `firewall-auditor.sh` (held) | `nft list ruleset \| grep accept` | Diffs against an explicit policy and emits the drift; suitable for CI gating. |
| `wireguard-peer-gen.py` (held) | hand-running `wg genkey` per peer | One TOML, all configs; keeps existing keys, and refuses a change to an existing config without `--overwrite`. |

## What this toolkit does not replace

- **The kernel networking stack.** The scripts *use* it.
- **Wireshark.** It's the reference; for ad-hoc PCAP exploration
  it has no peer.
- **Tailscale's control plane.** If you want managed mesh, run
  Tailscale (or self-host Headscale). The toolkit helps you mint manual
  WireGuard configs; the coordinator is a separate concern.

## Migration triggers

| If you're using… | …and you hit this pain | …switch to | Recipe |
|---|---|---|---|
| `iptables -L` | Performance / clarity | `nft list ruleset` + `firewall-auditor.sh` (held) | [`nftables-policy-gate.md`](recipes/nftables-policy-gate.md) |
| Manual `dig` triage | "It's slow only sometimes" | `dns-health.sh` daily cron | [`dns-incident-triage.md`](recipes/dns-incident-triage.md) |
| `nc -zv` in a shell loop | Slow, no JSON | `port-reachability.sh` | - |
| OpenVPN | Connection drops, latency | WireGuard via `wireguard-peer-gen.py` (held) | [`wireguard-mesh-bootstrap.md`](recipes/wireguard-mesh-bootstrap.md) |
| Hand-rolled mesh WireGuard | "NAT traversal is needed" | Tailscale or self-hosted Headscale | - |
