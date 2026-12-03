# Recipe: daily cert-expiry monitoring + ACME-renewal pipeline

**Uses held scripts.** This recipe uses `cert-expiry-monitor.sh` (held), which is held because a certificate inside a PKCS#7 block is not judged when the bundle also holds a plain certificate.
`bin/install.sh` installs a held script only when given `--include-held`.

> **Outcome:** every endpoint and local cert your team owns is
> probed daily; alerts fire at least 30 days before expiry; an ACME
> client (Caddy / certbot / acme.sh) on a renewal schedule keeps
> things current.

## Why bother?

An expired certificate takes its service down, and renewal
automation fails quietly: a DNS challenge stops validating, a load
balancer never reloads the new cert. The monitor is the independent
check that renewal actually happened:

- Manual renewal on a fixed calendar breaks as soon as a
  certificate's lifetime is shorter than the calendar interval.
- The warning window must leave room for a failed renewal to be
  noticed and retried: on a 90-day certificate, a 30-day warning
  leaves a third of its life as buffer.

Daily monitoring is the baseline.

## Prerequisites

- `openssl` installed.
- utilifex installed with `bin/install.sh --include-held` as your user, which
  writes launchers named `utilifex-<category>-<name>` into
  `~/.local/bin` (on your `PATH`). Step 2 runs one as you.
- A root-owned install of utilifex for the timer and the renewal
  hook, which run as root: root must never run a clone, `.venv` or
  launcher that an ordinary user can write. Set it up once. Root
  needs `uv` on its `PATH` for this (`sudo uv --version` must work):

  ```bash
  sudo git clone https://github.com/avitai/utilifex.git /opt/utilifex
  cd /opt/utilifex && sudo uv sync --locked && sudo bin/install.sh --include-held --prefix /usr/local/bin
  ```

  The clone is root-owned and lives in `/opt/utilifex`; the launchers
  this writes into `/usr/local/bin` name that clone and its `.venv`.

  The commands that run as root call its launchers by full path in
  `/usr/local/bin`.
- A list of endpoints + local cert paths to monitor.
- An alert pipeline (the JSON report has `errors[]` and
  `warnings[]` arrays you can hook into).

## Steps

### 1. Build the targets file

`/etc/cert-targets.txt`:

```text
# Public-facing endpoints
api.example.com:443
www.example.com:443
mail.example.com:465

# Internal mTLS
internal-api.svc:8443

# Comments and blank lines OK; a host alone means port 443,
# and an IPv6 address goes in brackets: [2001:db8::10]:443
```

For local cert files (e.g., custom CA, internal services), pass
them via repeatable `--file`:

```bash
--file /etc/ssl/certs/internal-ca.pem \
--file /var/lib/myapp/server.crt
```

### 2. Run it manually

```bash
# cert-expiry-monitor.sh is held, not yet released (its --help says why)
utilifex-security-cert-expiry-monitor \
    --targets-file /etc/cert-targets.txt \
    --warn-days 30 \
    --json-report=/tmp/cert-expiry.json
```

The script exits 0 when every cert is outside the warning window;
1 when at least one has expired or is inside it, or an endpoint did
not answer; and 2 when a target is invalid or a file, a probe or a
date could not be read. It needs `timeout(1)` (or coreutils'
`gtimeout`) to probe endpoints. The first run usually surfaces:

- A 14-day cert you forgot about (page-grade alert).
- An `UNREACHABLE` line (counted in `counts.unreachable`) for an
  endpoint behind a WAF that drops unauthenticated probes.

### 3. Schedule daily via systemd timer

Use [`automation/systemd-timer-builder.py`](../../automation/systemd-timer-builder.py)
with this spec, saved as `/etc/utilifex-timers/cert-expiry.toml`:

```toml
# cert-expiry-monitor.sh is held, not yet released (its --help says why)
name        = "cert-expiry-monitor"
description = "Daily TLS cert expiry probe"
exec        = "/usr/local/bin/utilifex-security-cert-expiry-monitor --targets-file /etc/cert-targets.txt --warn-days 30 --json-report=/var/log/cert-expiry.json"
on_calendar = "*-*-* 06:00:00"
persistent  = true
randomized_delay_sec = 1800
```

Then:

```bash
sudo /usr/local/bin/utilifex-automation-systemd-timer-builder \
    --spec /etc/utilifex-timers/cert-expiry.toml \
    --output /etc/systemd/system/ \
    --enable --system
```

### 4. Wire the alert

The script's JSON report has `counts.warned`, `counts.expired`,
`counts.unreachable`, `counts.errors` and `counts.invalid` plus
per-finding `errors[]` and `warnings[]`.
Pipe it to your alert system however you alert today (a
Prometheus Pushgateway push, or just a Slack/email hook):

```bash
#!/usr/bin/env bash
# /usr/local/bin/cert-alert.sh
JSON=/var/log/cert-expiry.json
EXPIRED=$(jq -r '.counts.expired // 0' "$JSON")
WARNED=$(jq -r '.counts.warned // 0' "$JSON")
STATUS=$(jq -r '.exit_code' "$JSON")
if [ "$EXPIRED" -gt 0 ] || [ "$STATUS" -eq 2 ]; then
    PRIORITY=page  # expired, or the check itself could not run
elif [ "$WARNED" -gt 0 ]; then
    PRIORITY=ticket  # warning window: file a ticket
else
    exit 0
fi
your-alert-tool --priority="$PRIORITY" \
                --summary="cert expiry $(hostname)" \
                --json-attachment="$JSON"
```

### 5. Pair with auto-renewal

The monitor *detects*; ACME tools *fix*. Pair it with one of:

- **Caddy**: obtains and renews certs automatically by default.
- **certbot**: `certbot renew` on a daily schedule; runs its
  renewal hooks.
- **acme.sh**: pure shell; cron-friendly.

Renewal failures should *also* alert (typically the ACME tool
already does this; verify the alert path).

### 6. Re-run the monitor right after renewal

A typical hook script:

```bash
#!/usr/bin/env bash
# cert-expiry-monitor.sh is held, not yet released (its --help says why)
# /etc/letsencrypt/renewal-hooks/post/recheck-monitor.sh
sleep 60   # give the new cert time to propagate
/usr/local/bin/utilifex-security-cert-expiry-monitor \
    --targets-file /etc/cert-targets.txt \
    --json-report=/var/log/cert-expiry.json
```

This catches "renewal succeeded but the LB didn't reload" right
after the renewal, not the next morning.

## Verification

- A clean run: `jq '.counts' /var/log/cert-expiry.json` shows
  `expired: 0, warned: 0, unreachable: 0, errors: 0`.
- A staging endpoint with a 5-day cert: alert fires; running the
  recheck script after renewal clears the alert.
- A wedged renewal (e.g., DNS challenge fails): the next day's
  monitor still shows the warning; the ACME tool's own log shows
  the cause.

## Rollback

Disable the timer:

```bash
sudo systemctl disable --now cert-expiry-monitor.timer
sudo rm /etc/systemd/system/cert-expiry-monitor.{service,timer}
sudo systemctl daemon-reload
```

The monitor itself has no state; nothing else to clean up.

## Anti-patterns

- **`--warn-days 7`** with a 90-day cert. You have only 7 of its
  90 days as buffer; a one-week DNS-validation outage
  expires it.
- **Probing public endpoints from one DC only.** A geo-DNS-routed
  endpoint may show a different cert from another region. Probe
  from at least two locations.
- **Forgetting client certs.** mTLS internal services have their
  own expiry. Add them via `--file`.
- **`--warn-days 30` with no auto-renewal.** The warning becomes
  the renewal schedule, and every cert spends its last 30 days
  alerting. Auto-renew well before the window; alert if renewal
  doesn't happen.
- **Running the monitor weekly instead of daily.** Six days of
  unnoticed breakage eat into the warning window before anyone
  looks.
