# Recipe: turn `dns-health.sh` into a 60-second triage script

> **Outcome:** when "the site is slow / wrong / intermittent", you
> run one command and know within a minute whether the problem is
> your local resolver, an upstream resolver, or the authoritative
> answer itself.

## Why bother?

DNS-related incidents have three layers, each with its own
"obvious" answer:

1. **Local resolver caching the wrong answer** ("it's a propagation
   issue").
2. **Upstream resolver returning the wrong answer**
   ("CloudFlare/Google must be broken").
3. **Authoritative server actually returning the wrong answer**
   ("did someone misconfigure the zone?").

It is easy to guess the wrong layer. `dns-health.sh` queries
several resolvers side by side and shows you which one disagrees.

## Prerequisites

- `dig` installed (every distro's `bind-utils` / `dnsutils`).
- A short list of known-good resolvers (Cloudflare 1.1.1.1,
  Google 8.8.8.8, Quad9 9.9.9.9 are the standard public ones).

## Steps

### 1. Run the matrix

```bash
scripts/networking/dns-health.sh \
    --name api.example.com \
    --resolver 1.1.1.1 \
    --resolver 8.8.8.8 \
    --resolver 9.9.9.9 \
    --resolver "$(grep -m1 nameserver /etc/resolv.conf | awk '{print $2}')" \
    --runs 5 \
    --json-report=/tmp/dns.json
```

Five runs per resolver: enough to spot variance, fast enough to
finish in seconds when every resolver answers.

### 2. Read the output

The on-screen output looks like this (timestamps and level tags
omitted):

```text
api.example.com @1.1.1.1  mean=12ms max=18ms  -> 192.0.2.10
api.example.com @8.8.8.8  mean=15ms max=20ms  -> 192.0.2.10
api.example.com @9.9.9.9  mean=14ms max=22ms  -> 192.0.2.10
api.example.com @127.0.0.53 mean=2ms max=3ms  -> 192.0.2.10
```

If all four agree on the answer and your local resolver is fastest
(it's caching), DNS is healthy. Look elsewhere for the bug.

### 3. Triage by mismatch pattern

| Picture | Diagnosis | Next step |
|---|---|---|
| All four agree, all fast | DNS healthy | Look at TLS / app layer. |
| All four agree, **local** slow | Local resolver overloaded / not caching | Restart `systemd-resolved`; check `/etc/resolv.conf`. |
| **Local disagrees** with the three publics | Local cache is stale | Flush: `sudo resolvectl flush-caches` (systemd-resolved) or `sudo systemd-resolve --flush-caches`. |
| **Public resolvers disagree** with each other | Authoritative is in a transient state (mid-propagation, multi-master split-brain) | Wait, or query the authoritative directly: `dig @ns1.example.com api.example.com`. |
| All resolvers agree on the **wrong** answer | Cache poisoning, misconfigured A record, or the change you made hasn't propagated yet | Check the zone authority: `dig SOA example.com +short`. |
| A resolver reports `FAIL ... (status SERVFAIL)` | That resolver answered but could not resolve the name (often a DNSSEC validation failure or an unreachable authority) | Compare with the others; query the authority directly (step 4). |
| `FAIL ... (status NXDOMAIN)` | The resolver says the name does not exist | Check the record and the zone at the authority. |

### 4. If authoritative looks wrong, check it directly

```bash
# Find the authority:
dig SOA example.com +short
# Returns: ns1.example.com. dns.example.com. 2026042701 ...

# Query it directly:
dig @ns1.example.com api.example.com
```

The authoritative answer is the truth; if it disagrees with what
the public resolvers serve, it's a propagation issue (wait), or
your zone's TTL is so high that nobody's seen the change yet
(reduce TTL before the *next* change, not this one).

### 5. Capture the trace

For postmortem (or arguments with the DNS provider), save the
JSON:

```bash
cp /tmp/dns.json incident-2026-04-27-dns.json
```

The JSON has the run's timestamps, query and failure counts
(`counts.failed`: no reply or a status other than NOERROR;
`counts.nodata`: NOERROR with no record of the queried type, RFC
2308's NODATA, a CNAME chain that ends without one included;
`counts.errors`: dig itself failed or printed what the script could
not read, exit 2), average and maximum latency over the answered
queries, the inconsistency count (answer sets that differ between
resolvers, or between runs of one resolver; a CNAME to the same
addresses agrees with the addresses), and an error entry for each
failed query or mismatched name: it's the evidence trail. The per-resolver lines are in the script's log.

### 6. Run continuously during the incident

If the issue is intermittent, loop:

```bash
while true; do
  scripts/networking/dns-health.sh \
      --name api.example.com \
      --resolver 1.1.1.1 --resolver 8.8.8.8 --resolver 9.9.9.9 \
      --runs 1 \
      --json-report=/tmp/dns-$(date +%H%M%S).json
  sleep 30
done
```

After it stabilizes, scan all the JSONs for the moment of
divergence:

```bash
for f in /tmp/dns-*.json; do
  jq -r '"\(.started_at) inconsistencies=\(.counts.inconsistencies)"' "$f"
done
```

## Verification

- During a healthy run, `inconsistencies == 0` across all
  resolvers.
- During an artificial incident (block 1.1.1.1 with
  `nft add rule … drop` on udp/53), the affected resolver shows up
  as a failed query or as an answer mismatch, and the script exits 1.

## Rollback

`dns-health.sh` is read-only: there's nothing to roll back. If
you flushed caches as part of triage:

```bash
# Re-prime the local cache by querying common names
# (warmup-names.txt: your own list, one name per line):
for name in $(awk '$1 != "#"' warmup-names.txt); do
  dig +short "$name" >/dev/null
done
```

(Optional: most resolvers re-cache on demand.)

## Anti-patterns

- **One resolver, one query.** You'll see latency but not
  consistency. Always cross-resolver.
- **Trusting `127.0.0.53` alone.** systemd-resolved's stub resolver caches
  aggressively; if it has the answer, it's not asking upstream
  again. Always include at least one *external* resolver.
- **Not testing AAAA.** IPv6 has its own DNS path; IPv4 can be
  fine while IPv6 is not. `--type AAAA` is a separate run.
- **Running from inside the VPN.** If your VPN routes DNS through
  a corporate resolver, you're testing one path. Run from a
  no-VPN host as a control.
- **Editing `/etc/hosts`** during triage. That distorts every
  subsequent query. Use the resolver-level diagnostic instead.
