# Recipe: lay down a hardened `sshd_config` and verify

> **Outcome:** every prod host has post-quantum kex, modern
> ciphers, ETM MACs, no SSHv1, no `PermitRootLogin yes`,
> no `PasswordAuthentication yes`. The auditor enforces the
> baseline; a weekly timer alerts on drift.

## Why bother?

`sntrup761x25519-sha512@openssh.com` is a hybrid post-quantum
key exchange that current OpenSSH releases ship. Distribution
defaults lag behind, and a host's configuration drifts; the
auditor shows where it differs from the allow-list.

The cost is small: one `sshd_config.d/` drop-in.

## Prerequisites

- An OpenSSH server that reads `/etc/ssh/sshd_config.d/` (an
  `Include` line in `sshd_config`) and supports every algorithm
  in the drop-in below: `ssh -Q kex`, `ssh -Q cipher` and
  `ssh -Q mac` list what a build supports.
- Root on the target host (drops in `/etc/ssh/sshd_config.d/`).
- A root-owned install of utilifex, because the weekly drift check
  in step 7 runs as root, and root must never run a clone, `.venv`
  or launcher that an ordinary user can write. Set it up once. Root
  needs `uv` on its `PATH` for this (`sudo uv --version` must work):

  ```bash
  sudo git clone https://github.com/avitai/utilifex.git /opt/utilifex
  cd /opt/utilifex && sudo uv sync --locked && sudo bin/install.sh --prefix /usr/local/bin
  ```

  The clone is root-owned and lives in `/opt/utilifex`; the launchers
  this writes into `/usr/local/bin` name that clone and its `.venv`.

  The commands below call the launchers it writes, named
  `utilifex-<category>-<name>`, by their full path in
  `/usr/local/bin`.
- Console / out-of-band access in case sshd refuses to reload.

## Steps

### 1. Audit before changes

On a host with sshd installed, every value the auditor judges is
one sshd prints: `sshd -G -f <config>` for the global settings,
compiled-in defaults included, and `sshd -T -f <config> -C SPEC` for
a connection each Match block matches (SPEC built from the block's
plain user, host or address criteria; a block naming a group or a
pattern is not judged unless `--connection SPEC` names one):

```bash
sudo /usr/local/bin/utilifex-security-sshd-config-auditor \
    --json-report=/tmp/sshd-before.json
```

Read the JSON: `errors[]` lists each weak algorithm and each
policy value outside the allow-list (`counts.errors`), and each
setting that could not be judged (`counts.unjudged`, exit 2).
With `--no-sshd`, or where sshd is not installed, the auditor
reads the file with its own reader and says so (first value wins,
`Include` read in place), judging an unset policy keyword by its
documented default. That reader is not sshd: a line it cannot read
with certainty (a quoted keyword, a trailing backslash, a keyword
sshd_config(5) does not list) is named and not judged, and an
algorithm list left to the compiled-in default cannot be judged.

### 2. Drop in the baseline

`/etc/ssh/sshd_config.d/00-utilifex-hardening.conf`:

```ini
# utilifex hardening baseline.

# Post-quantum kex first; falls back to the listed alternatives.
KexAlgorithms sntrup761x25519-sha512@openssh.com,curve25519-sha256,curve25519-sha256@libssh.org,diffie-hellman-group18-sha512,diffie-hellman-group16-sha512

# Modern AEAD ciphers; no CBC.
Ciphers chacha20-poly1305@openssh.com,aes256-gcm@openssh.com,aes128-gcm@openssh.com,aes256-ctr,aes128-ctr

# ETM (encrypt-then-MAC) variants only; no MD5 or SHA-1.
MACs hmac-sha2-256-etm@openssh.com,hmac-sha2-512-etm@openssh.com,umac-128-etm@openssh.com

# Modern host keys; no ssh-rsa with SHA-1.
HostKeyAlgorithms ssh-ed25519,ssh-ed25519-cert-v01@openssh.com,rsa-sha2-512,rsa-sha2-512-cert-v01@openssh.com,rsa-sha2-256,rsa-sha2-256-cert-v01@openssh.com

# Authentication policy.
PermitRootLogin no
PasswordAuthentication no
ChallengeResponseAuthentication no
PermitEmptyPasswords no
X11Forwarding no
```

Notes:

- sshd keeps the first value it reads for each keyword, and the
  `Include` line usually sits near the top of `sshd_config`, so a
  drop-in named `00-...` wins over later files and over the main
  file's own settings.
- The `KexAlgorithms` order matters: the first algorithm both
  sides support is used. Clients without
  `sntrup761x25519-sha512@openssh.com` fall through to
  `curve25519-sha256`.
- `PermitRootLogin no` requires another path for emergency
  access. Either: (a) keep a console-access plan, or (b) use
  `prohibit-password` to allow key-only root for break-glass.
  `sshd -G` prints that setting as `without-password`, its
  deprecated alias, which the auditor accepts.
- `ChallengeResponseAuthentication` is a deprecated alias of
  `KbdInteractiveAuthentication`; the auditor reads either.
- `PasswordAuthentication no` requires that every legitimate
  user already has a key in `~/.ssh/authorized_keys`. **Test on
  one host first**; locking yourself out of a remote box is the
  classic SSH-hardening footgun.

### 3. Validate the config syntactically

```bash
sudo sshd -t -f /etc/ssh/sshd_config
```

This is sshd's built-in dry-run. If the config is malformed
sshd refuses to reload: better to find that out *before*
restarting the daemon.

### 4. Reload (don't restart)

```bash
sudo systemctl reload sshd
# OR if your distro splits ssh.service vs sshd.service:
sudo systemctl reload ssh
```

`reload` keeps existing sessions alive. A `restart` with a bad
config leaves no daemon to reconnect to, which is how people lock
themselves out.

### 5. Re-audit

```bash
sudo /usr/local/bin/utilifex-security-sshd-config-auditor \
    --json-report=/tmp/sshd-after.json
diff <(jq .counts /tmp/sshd-before.json) \
     <(jq .counts /tmp/sshd-after.json)
```

`errors` should be 0.

### 6. Verify with a connection from outside

From another host:

```bash
ssh -vv user@target 2>&1 | grep -E '^debug1: kex: (algorithm|server->client|client->server)'
```

Expected lines (the algorithm is `curve25519-sha256` for a client
without `sntrup761x25519`):

```text
debug1: kex: algorithm: sntrup761x25519-sha512@openssh.com
debug1: kex: server->client cipher: chacha20-poly1305@openssh.com MAC: <implicit> compression: none
debug1: kex: client->server cipher: chacha20-poly1305@openssh.com MAC: <implicit> compression: none
```

(With AEAD ciphers like ChaCha20-Poly1305 and AES-GCM, the MAC is
implicit: the authentication is built into the cipher.)

### 7. Schedule weekly drift check

Use
[`automation/systemd-timer-builder.py`](../../automation/systemd-timer-builder.py)
from the root-owned install with this spec, saved as
`/etc/utilifex-timers/sshd-audit.toml`. The unit runs as root:

```toml
name        = "sshd-audit"
description = "Weekly sshd_config drift check"
exec        = "/usr/local/bin/utilifex-security-sshd-config-auditor --json-report=/var/log/sshd-audit.json"
on_calendar = "Sun *-*-* 04:00:00"
persistent  = true
```

```bash
sudo /usr/local/bin/utilifex-automation-systemd-timer-builder \
    --spec /etc/utilifex-timers/sshd-audit.toml \
    --output /etc/systemd/system/ \
    --enable --system
```

Alert on `counts.errors > 0`. Drift sources to look out for:

- A package or cloud image adds a file under
  `/etc/ssh/sshd_config.d/` that sorts before yours (cloud-init
  writes `50-cloud-init.conf`), or a setting lands in
  `sshd_config` above its `Include` line; either one overrides
  your drop-in.
- Someone temporarily added `PasswordAuthentication yes` for a
  one-off and forgot to revert it.

## Verification

- After the drop-in: auditor exits 0; new ssh connections
  negotiate the modern algorithms.
- An attempted password-auth login is rejected:
  `Permission denied (publickey).`
- A weekly timer run produces a JSON with `errors: 0`.

## Rollback

Drop-ins are removable:

```bash
sudo rm /etc/ssh/sshd_config.d/00-utilifex-hardening.conf
sudo sshd -t   # validate the resulting effective config
sudo systemctl reload sshd
```

If you locked yourself out before reload completed: console
access (cloud serial console, KVM, IPMI) is your friend. Your
recovery plan must exist *before* you push hardening.

## Anti-patterns

- **Restarting instead of reloading.** A bad config kills
  in-flight sessions; reload at least preserves them.
- **`Ciphers aes256-gcm@openssh.com` (one cipher only).** Older
  clients can't negotiate; you've broken backward compat. Always
  list 2-3 modern options.
- **`PasswordAuthentication no` without verifying every user
  has key-auth working.** That's how lockouts happen.
- **`PermitRootLogin no` with no break-glass key.** Out-of-band
  console is the only way back; some cloud VMs don't have one.
- **Editing `/etc/ssh/sshd_config` directly instead of using
  `sshd_config.d/`.** Distro updates clobber your changes.
- **Skipping `sshd -t`.** A typo aborts the reload silently;
  next reboot fails to start sshd; that's the hardest lockout
  to recover from.
