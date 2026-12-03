# Recipe: go from zero to a 4-peer WireGuard network

**Uses held scripts.** This recipe uses `wireguard-peer-gen.py` (held), which is held because `--overwrite` replaces a private key the help says is kept when names differ in case.
`bin/install.sh` installs a held script only when given `--include-held`.

> **Outcome:** one TOML, one command, five files (one server +
> four peer configs). All keys minted; configs are
> `wg-quick`-ready. The layout is hub-and-spoke: every peer talks
> to the server, and peers reach each other through it.

## Why bother?

Manual WireGuard config has a sharp learning curve: keys per
peer, AllowedIPs maths, the `[Interface]` vs `[Peer]` distinction.
Once you've done it three times you have a working mental model;
once you've done it ten times you want a generator.

`wireguard-peer-gen.py` (held) (installed as
`utilifex-networking-wireguard-peer-gen` (held)) is that generator: a
30-line TOML in,
ready-to-deploy configs out. It deliberately doesn't manage the
*lifecycle* (Tailscale's job; or Headscale's). It just gets you to
the working configs faster.

## Prerequisites

- `wireguard-tools` (`wg`, `wg-quick`) installed on the *generation
  host* (not necessarily on the deploy targets: keys can travel).
- One Linux server reachable from the peers (the "endpoint"). Open
  UDP 51820 in the server's firewall.
- For per-peer deploy: scp / config-mgmt / SaaS-secret store:
  whatever the org uses.

## Steps

### 1. Author the TOML spec

`wg-mesh.toml`:

```toml
[server]
name        = "wg0"
listen_port = 51820
address     = "10.42.0.1/24"
dns         = "10.42.0.1"
endpoint    = "vpn.example.com:51820"
save_config = true

[[peer]]
name        = "alice-laptop"
address     = "10.42.0.2/32"
allowed_ips = "10.42.0.0/24"

[[peer]]
name        = "bob-desktop"
address     = "10.42.0.3/32"
allowed_ips = "10.42.0.0/24"

[[peer]]
name        = "ci-runner-1"
address     = "10.42.0.4/32"
allowed_ips = "10.42.0.0/24, 192.168.50.0/24"  # split-tunnel office LAN

[[peer]]
name        = "ci-runner-2"
address     = "10.42.0.5/32"
allowed_ips = "10.42.0.0/24, 192.168.50.0/24"
```

Notes on the fields:

- **`address` (server)**: the gateway IP within the VPN subnet.
  `/24` routes the whole VPN subnet to the server's interface.
- **`address` (peer)**: `/32` for end-clients (single IP);
  `/24` only for sub-routers.
- **`allowed_ips` (peer)**: what each peer should send through the
  tunnel. `10.42.0.0/24` means "VPN traffic only" (split tunnel).
  Add `0.0.0.0/0` if you want the server to be the peer's default
  route (full-tunnel: slower, but works for hostile networks).
- **`endpoint`**: what every peer dials *out* to. Must be
  reachable from peers; for road warriors, that's a public DNS
  name + port forward.

### 2. Generate

```bash
# wireguard-peer-gen.py is held, not yet released (its --help says why)
utilifex-networking-wireguard-peer-gen \
    --spec wg-mesh.toml \
    --output ./wg-out/ \
    --json-report=/tmp/wg.json
```

Output:

```text
ls ./wg-out/
alice-laptop.conf  bob-desktop.conf  ci-runner-1.conf  ci-runner-2.conf  wg0.conf
```

The generator creates the output directory if needed. Each file is
mode 0600 (private keys live inside).

### 3. Deploy the server config

On the server:

```bash
sudo install -m 0600 -o root -g root \
    ./wg-out/wg0.conf /etc/wireguard/wg0.conf
sudo systemctl enable --now wg-quick@wg0.service
sudo wg show wg0          # confirms peers configured
```

Open UDP 51820 in the server's firewall:

```bash
sudo nft add rule inet filter input udp dport 51820 accept
```

(Or run the toolkit's [firewall-auditor.sh](../firewall-auditor.sh) (held) with
51820 added to `/etc/firewall.policy` and let your config-mgmt
add the rule.)

For peers to reach each other through the server, enable IP
forwarding on it (and persist the setting under `/etc/sysctl.d/`):

```bash
sudo sysctl -w net.ipv4.ip_forward=1
```

### 4. Distribute peer configs

Each peer gets *only* their own config, never the server's
private key. For `alice-laptop`:

```bash
# From the generation host, securely:
scp ./wg-out/alice-laptop.conf alice@alice-laptop:/tmp/wg-alice.conf

# On Alice's laptop:
sudo install -m 0600 -o root -g root \
    /tmp/wg-alice.conf /etc/wireguard/wg0.conf
sudo systemctl enable --now wg-quick@wg0.service
sudo wg show wg0
```

For a mobile peer (listed in the spec like any other), generate a
QR code from its .conf:

```bash
qrencode -t ansiutf8 < ./wg-out/<peer-name>.conf
```

(WireGuard's mobile apps scan the QR code to import the config.)

### 5. Verify the mesh

From any peer:

```bash
ping -c 3 10.42.0.1                 # server
ping -c 3 10.42.0.2                 # alice
sudo wg show wg0                    # latest handshake per peer
```

A healthy peer shows:

```text
peer: <pubkey>
  endpoint: <server-ip>:51820
  latest handshake: 12 seconds ago
  transfer: 1.3 KiB received, 2.1 KiB sent
```

If `latest handshake` is missing or older than 3 minutes, check that
the peer can reach the endpoint and that UDP 51820 is open on the
server.

### 6. Add a new peer later

Re-run the generator with an **augmented** TOML: add the new
`[[peer]]` entry and leave the others. The generator reads the
private key out of every config already in `./wg-out/` and keeps it,
so the server and the existing peers keep their keys. Adding a peer
changes the server config, so without `--overwrite` the run writes
nothing and exits 2, naming `wg0.conf`:

```bash
# wireguard-peer-gen.py is held, not yet released (its --help says why)
utilifex-networking-wireguard-peer-gen \
    --spec wg-mesh.toml --output ./wg-out/ --overwrite
# logs (abbreviated):
#   wrote wg-out/wg0.conf
#   wrote wg-out/charlie-laptop.conf
#   unchanged: wg-out/alice-laptop.conf
#   ... (one line per unchanged peer)
```

Redeploy `wg0.conf` on the server (or add the peer to the running
interface with `sudo wg set wg0 peer <charlie-pubkey> allowed-ips
10.42.0.6/32`, where `<charlie-pubkey>` is the output of `wg pubkey`
fed the `PrivateKey` from `charlie-laptop.conf`), and give the new
peer its config. The other peers need nothing. Keep `./wg-out/`: it
holds the keys a later run reuses. To rotate one key, delete that
config and re-run with `--overwrite`.

## Verification

- `wg show wg0` on the server lists every peer.
- Each peer's `wg show wg0` lists the server with a recent
  handshake.
- Pings between any two peers work (assuming AllowedIPs covers
  both ends and the server forwards IP traffic).

## Rollback

```bash
sudo systemctl disable --now wg-quick@wg0.service
sudo rm /etc/wireguard/wg0.conf
sudo nft delete rule inet filter input udp dport 51820 accept
```

The `./wg-out/` directory still has every config; rolling forward
is just re-deploying.

## Anti-patterns

- **Reusing the same private key across peers.** The whole point
  of WireGuard's design is that each peer has its own key. The
  generator never reuses keys; if you copy a `.conf` file to
  another peer manually, you've lost the security property.
- **`AllowedIPs = 0.0.0.0/0`** for routine LAN-to-LAN. That sends
  *all* traffic over the tunnel, including DNS and external
  HTTPS. Use only for full-tunnel VPN scenarios.
- **No `PersistentKeepalive`.** Behind NAT, the connection times
  out; the generator writes `PersistentKeepalive = 25` into every
  peer config, which is right for almost all consumer NAT.
- **Committing `.conf` files.** Each contains a private key.
  `.gitignore` your output dir. For config-mgmt, encrypt at rest
  (sops/age/sealed-secrets).
- **Skipping the firewall.** Until UDP 51820 is open on the
  server, no peer can connect. Pair this recipe with the
  [nftables-policy-gate.md](nftables-policy-gate.md) recipe.
