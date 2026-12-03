# Recipe: go from zero to a tested SLO with multi-window burn-rate alerts

> **Outcome:** one user-facing SLI, one SLO, seven recording rules,
> two alert rules (page + ticket), unit-tested, deployed.

## Why bother?

Threshold alerts ("CPU > 80%") page you on noise and miss real
issues. The Google SRE workbook's *Alerting on SLOs* prescription is
better in every dimension:

- **Aligned with users.** You alert when *user requests* are failing,
  not when a CPU is busy.
- **Burn-rate-aware.** You distinguish "fast burn" (page someone
  now) from "slow burn" (file a ticket; the budget erodes over days).
- **Multi-window.** A long and a short window must both exceed the
  threshold before an alert fires, which removes the most common
  class of false positives.

The generator's thresholds are the Workbook's four tiers for a
30-day SLO, the same ones the generator sloth ships:

| Alert | Long / short window | Burn rate | Error budget spent |
|---|---|---|---|
| page | 1h / 5m | 14.4 | 2% in 1 hour |
| page | 6h / 30m | 6 | 5% in 6 hours |
| ticket | 1d / 2h | 3 | 10% in 1 day |
| ticket | 3d / 6h | 1 | 10% in 3 days |

Both windows of a tier must exceed the threshold (`and`); either tier
of a severity fires its alert (`or`). See
`sre.google/workbook/alerting-on-slos`.

## Prerequisites

- Prometheus running with rule files mounted.
- A Grafana / Alertmanager pipeline you can deploy rule-file changes
  to (typical: PR to a `prometheus-rules` repo, CI runs `promtool
  check rules`, deploy applies).
- `promtool` installed locally (it ships in the Prometheus release
  tarball).
- utilifex installed with `bin/install.sh`, which writes launchers
  named `utilifex-monitoring-<name>` into `~/.local/bin` (on your
  `PATH`). Every utilifex command below uses those names.

## Steps

### 1. Pick one SLI

Start with the SLI that maps cleanest to user pain. For most
HTTP services that's:

> *Fraction of requests that returned 2xx within 1 second.*

Anything else (CPU, memory, disk) is a *signal*, not an SLI. Wait
until you have one user-aligned SLO before adding more.

### 2. Write a 10-line spec

`slos.toml`:

```toml
[[slo]]
name = "api-availability"
description = "API requests that do not return 5xx"
objective = 99.9
slo_window = "30d"
sli = '''
sum(rate(http_requests_total{job="api",code=~"5.."}[%WINDOW%]))
/
sum(rate(http_requests_total{job="api"}[%WINDOW%]))
'''

[slo.labels]
team = "platform"
service = "api"
```

The `%WINDOW%` placeholder is substituted with `5m`, `30m`, `1h`,
`2h`, `6h`, `1d` and `3d` so you only write the SLI
numerator/denominator once. `slo_window` must be `30d`, the period
the tiers are calculated for. `sli` is
the *error* ratio (bad requests over all requests): the alerts fire
when it exceeds the error budget times the burn rate.

### 3. Generate the rules

```bash
utilifex-monitoring-alert-rule-gen \
    --spec slos.toml \
    --output prometheus/rules/api-availability.yml \
    --validate
```

`--validate` runs `promtool check rules` on the rules before they are
written. If `promtool` rejects them, or is not installed, the script
exits 2 and leaves the output file as it was.

### 4. Write a rule-test file

`prometheus/rules/api-availability_test.yml`:

```yaml
rule_files:
  - api-availability.yml
evaluation_interval: 30s
tests:
  # Happy path: zero errors → error ratio 0. The 500 series must exist
  # (at a flat count): with no 5xx series at all, the numerator `sum`
  # is empty and the ratio returns no sample.
  - interval: 30s
    input_series:
      - series: 'http_requests_total{job="api",code="200"}'
        values: '0+1x120'
      - series: 'http_requests_total{job="api",code="500"}'
        values: '0+0x120'
    promql_expr_test:
      - expr: slo:sli_error:ratio_rate5m{slo="api-availability"}
        eval_time: 5m
        exp_samples:
          - labels: 'slo:sli_error:ratio_rate5m{slo="api-availability",window="5m"}'
            value: 0
  # Page-worthy burn: 100% errors for >5 minutes.
  - interval: 30s
    input_series:
      - series: 'http_requests_total{job="api",code="500"}'
        values: '0+1x120'
    alert_rule_test:
      - eval_time: 7m
        alertname: SLO_BurnRate_api_availability_page
        exp_alerts:
          - exp_labels:
              severity: page
              slo: api-availability
              service: api
              team: platform
            exp_annotations:
              summary: 'SLO error budget burn (page) for api-availability'
              description: 'API requests that do not return 5xx; error budget burning at 14.4x over 1h/5m, 6x over 6h/30m.'
```

Each side of the alert is `max(...) without (window)`, which drops
the recording rules' `window` label, so the alert carries `slo` plus
the labels from the spec. `promtool` compares the full label and
annotation sets, so the test lists every one the generator emits.

### 5. Run it locally

```bash
utilifex-monitoring-promtool-test-runner \
    --path prometheus/rules \
    --junit-out /tmp/promtool.xml \
    --json-report=/tmp/promtool.json
```

A green run logs (timestamps and level tags omitted):

```text
PASS prometheus/rules/api-availability_test.yml
summary: 1 passed, 0 failed, 0 not run across 1 file(s)
```

### 6. Wire into CI

The workflow installs utilifex the same way, and pins its clone to a
commit: replace `<commit>` with the
full hash of a utilifex commit you have reviewed. `bin/install.sh`
builds the Python scripts' environment with `uv`, so the job installs
`uv` first.

`.github/workflows/prometheus-rules.yml`:

```yaml
on:
  pull_request:
    paths: ['prometheus/rules/**']
jobs:
  test:
    runs-on: ubuntu-latest
    steps:
      - uses: actions/checkout@v4
      - name: install promtool
        run: |
          PROM_VER=2.54.1
          curl -sLO "https://github.com/prometheus/prometheus/releases/download/v${PROM_VER}/prometheus-${PROM_VER}.linux-amd64.tar.gz"
          tar xf prometheus-*.tar.gz
          sudo install prometheus-*/promtool /usr/local/bin/
      - uses: actions/setup-python@v5
        with: { python-version: "3.12" }
      - name: install utilifex
        run: |
          python -m pip install uv
          git clone https://github.com/avitai/utilifex.git "$RUNNER_TEMP/utilifex"
          git -C "$RUNNER_TEMP/utilifex" checkout <commit>
          "$RUNNER_TEMP/utilifex/bin/install.sh" --only=monitoring
          echo "$HOME/.local/bin" >> "$GITHUB_PATH"
      - name: test rules
        run: |
          utilifex-monitoring-promtool-test-runner \
            --path prometheus/rules \
            --junit-out junit.xml \
            --json-report=report.json
      - uses: actions/upload-artifact@v4
        if: always()
        with: { name: rule-tests, path: 'junit.xml' }
```

### 7. Deploy and watch

Merge the PR. Whatever ships rule files to Prometheus picks the new
file up; `prometheus_rule_evaluation_failures_total` is the
canary metric: keep it at 0.

## Verification

- `up{job="prometheus"} == 1` (Prometheus is itself green).
- `prometheus_rule_evaluations_total{rule_group=~".*api-availability.*"}`
  is increasing.
- `count(slo:sli_error:ratio_rate5m{slo="api-availability"})` returns
  a single sample.
- Trigger the alert deliberately (deploy a 500-only build to staging)
  and confirm the page fires within a few minutes.

## Rollback

Delete the rule file from your prometheus-rules repo. Prometheus
evicts the rule group on the next reload. No state to clean up.

## Anti-patterns

- **Pasting the burn-rate math by hand.** It's four tiers of two
  windows and a threshold each, and you will get one wrong; let the
  generator emit them.
- **Skipping the rule-test file.** A subtle PromQL typo only surfaces
  at 03:00 on a Sunday otherwise.
- **One spec, twenty SLOs, one PR.** Land one SLO at a time. Each
  needs a calibration window where you watch the burn rates against
  reality before adding the next.
- **Setting `objective = 99.99`** without first hitting 99.9 in
  reality. Higher SLOs require disproportionately tighter operations;
  measure before promising.
