# Recipe: migrate off Promtail before it actually breaks

> **Outcome:** every Promtail config in your fleet is converted to
> Grafana Alloy, validated, smoke-tested, and rolled out
> service-by-service. The original Promtail YAML stays in place
> until you've verified two clean weeks of Alloy operation.

## Why bother?

Grafana's documentation says it plainly: "Promtail is end of life
(EOL) as of March 2, 2026", with no future support or updates, and
Grafana Alloy is its successor
([Promtail page](https://grafana.com/docs/loki/latest/send-data/promtail/),
[migration guide](https://grafana.com/docs/loki/latest/setup/migrate/migrate-to-alloy/)).
Every day on Promtail is a day on unsupported software shipping logs
to your central observability stack. The migration itself is mostly
mechanical: Alloy ships a `convert` command that translates Promtail
YAML (Promtail v2.8.x, per its documentation) into Alloy's
configuration syntax.

## Prerequisites

- Grafana Alloy installed on a workstation (`brew install grafana/grafana/alloy`,
  or download from `grafana.com/docs/alloy/latest/set-up/install/`).
- Read access to wherever your Promtail configs live (typically
  `/etc/promtail/`, `/etc/loki/`, or a config-management repo).
- Loki you can point Alloy at; ideally a non-prod Loki for the
  smoke test.

## Steps

### 1. Inventory

```bash
scripts/monitoring/promtail-to-alloy.sh \
    --path config-management/ \
    --pattern 'promtail*.y*ml' \
    --dry-run \
    --json-report=/tmp/inventory.json
```

The dry-run lists what *would* be converted. Read
`counts.files_found` in the JSON: if the count looks right, proceed. If you have non-standard names
(e.g., `loki-agent.yaml`), pass `--pattern 'loki-agent*.y*ml'`.

### 2. Convert in bulk

```bash
scripts/monitoring/promtail-to-alloy.sh \
    --path config-management/ \
    --suffix .alloy \
    --json-report=/tmp/convert.json
```

Each `promtail.yml` produces a sibling `promtail.yml.alloy` (Alloy
configuration syntax). An existing `.alloy` file is kept, and the run
exits 2, unless you pass `--overwrite`; a conversion is written to a
temporary file first, so a failed one never replaces an earlier
output. Read the JSON report:

- `counts.converted`: clean conversions.
- `counts.warned`: conversions where `alloy convert` succeeded but
  printed a diagnostic (the report's `warnings` holds its first line).
  **Do not trust these without reading the warning.**
- `counts.failed`: cases where `alloy convert` exited non-zero (the
  run then exits 2). The source YAML is likely malformed or uses a
  Promtail feature Alloy doesn't understand.
- `counts.skipped_existing`: outputs left as they were because they
  already existed.

### 3. Inspect the diff

For each converted file, eyeball the result:

```bash
$EDITOR config-management/promtail.yml config-management/promtail.yml.alloy
```

Spot-check:

- All scrape jobs are present.
- Label sets match (Loki indexes labels: drift here breaks
  dashboards).
- `clients[].url` ↔ `loki.write "x" { endpoint { url = "..." } }`.
- `pipeline_stages` ↔ `loki.process "x" { stage.* {} }`.

### 4. Smoke-test on one host

Pick a non-prod host running Promtail. Stop Promtail, start Alloy
pointing at the converted config, watch for 24 hours:

```bash
# 1. Stop Promtail.
sudo systemctl stop promtail

# 2. Run Alloy in the foreground first.
alloy run config-management/promtail.yml.alloy

# 3. In another terminal, confirm logs are flowing:
logcli query '{job="syslog"}' --limit 10
```

If logs stop flowing, the most likely cause is a `clients[].url`
mismatch (Alloy sends to `loki.write` blocks; the URL must point to
`/loki/api/v1/push`).

### 5. Promote

After a 24-hour clean run on the test host:

```bash
# Move the new config into place; keep the old one with a .promtail-backup suffix.
sudo mv /etc/promtail/promtail.yml{,.promtail-backup}
sudo mv config-management/promtail.yml.alloy /etc/alloy/config.alloy

# Disable promtail; enable alloy.
sudo systemctl disable --now promtail
sudo systemctl enable --now alloy
```

### 6. Roll out

Service by service, repeat steps 4-5. Each promotion buys you 24
hours of soak time. Don't fan-out promote: Loki labels are the
*query identity*, and a label drift on one service makes its
dashboards silently empty.

### 7. Two-week verification

After the last host is on Alloy, leave the `.promtail-backup`
files in place for two weeks. Watch:

- Loki ingestion rate (`rate(loki_distributor_lines_received_total[5m])`)
  matches the pre-migration baseline.
- Per-service dashboards still populate.
- No new high-cardinality label series appeared (Alloy's defaults
  occasionally add extra labels Promtail didn't).

After two clean weeks: `rm /etc/promtail/promtail.yml.promtail-backup`
and `apt remove --purge promtail`.

## Verification

- `loki_distributor_lines_received_total` keeps increasing after
  each host's cutover.
- `journalctl -u alloy.service --since "5 min ago"` is clean
  (no "could not parse line" warnings).

## Rollback

Within the two-week verification window:

```bash
sudo systemctl disable --now alloy
sudo mv /etc/promtail/promtail.yml.promtail-backup /etc/promtail/promtail.yml
sudo systemctl enable --now promtail
```

Promtail is end-of-life but still runs: it keeps working for your
rollback window even without upstream support.

## Anti-patterns

- **Big-bang fleet conversion.** You will discover one Promtail
  feature Alloy formats differently, and 200 services will go silent.
- **Editing the converted file before smoke-test.** Land the
  generator's output verbatim, smoke-test, *then* tweak.
- **Skipping the 24-hour soak.** Most migration bugs surface in the
  log-rotation cycle, not in the first hour.
- **Removing Promtail packages immediately.** Packages are tiny;
  keeping them around buys cheap rollback insurance.
- **Not capturing the migration in version control.** `git diff` is
  your only artifact when "everything's broken" turns into "what
  changed?"
