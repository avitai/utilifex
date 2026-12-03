# `monitoring`: guide

> Scripts for the **alerting / SLO / observability-pipeline** parts
> of monitoring. The four shipped here answer:
>
> *Can sane multi-window burn-rate alerts come from an SLO spec?*
> *Can the Prometheus rule tests run in CI without a Makefile?*
> *Can CI silence Alertmanager without installing `amtool`?*
> *Can the migration off Promtail happen before it actually breaks?*
>
> :warning: **Promtail is end of life (EOL) as of March 2, 2026**
> ([Grafana](https://grafana.com/docs/loki/latest/send-data/promtail/))
> and receives no more fixes; Grafana Alloy is its successor. If you're still on
> Promtail, [`promtail-to-alloy.sh`](promtail-to-alloy.sh) +
> [`recipes/promtail-eol-migration.md`](recipes/promtail-eol-migration.md)
> are your shortest path off it.

## What's in here

| Script | What it does |
|---|---|
| [`alert-rule-gen.py`](alert-rule-gen.py) | Read a TOML SLO spec, emit Prometheus recording rules (5m, 30m, 1h, 2h, 6h, 1d, 3d windows) + the Google SRE Workbook's multi-window, multi-burn-rate alerts for a 30-day SLO, as sloth renders them: page when 1h and 5m burn above 14.4x or 6h and 30m above 6x; ticket when 1d and 2h burn above 3x or 3d and 6h above 1x. With `--validate`, checks the rules with `promtool check rules` before writing them (exit 2 if promtool rejects them or is missing). |
| [`promtool-test-runner.sh`](promtool-test-runner.sh) | Walk a directory for `*test*.y*ml`, run `promtool test rules` against each (promtool's CLI doesn't accept globs/dirs), aggregate per-file pass/fail, optionally emit JUnit XML for CI. Exit 1 on a failed test file; exit 2 when no test file is found, a directory cannot be read, or promtool fails to run. |
| [`alertmanager-silence.py`](alertmanager-silence.py) | Pure-stdlib HTTP client for `POST`/`GET /api/v2/silences` and `DELETE /api/v2/silence/{id}`. Three subcommands: `add`, `list`, `expire`. Honors `ALERTMANAGER_URL` / `ALERTMANAGER_AUTH` env. `add` and `expire` change nothing without `--apply`. An Alertmanager that does not answer, or answers anything but the API's 200, exits 2 with a report. |
| [`promtail-to-alloy.sh`](promtail-to-alloy.sh) | Discover Promtail YAML configs, run `alloy convert --source-format=promtail` on each, emit per-file conversion status. Keeps an existing output unless `--overwrite`. Promtail is end of life (EOL) as of March 2, 2026, and Alloy is its successor. |

Every script supports `--help`, `--version`, `--dry-run`,
`--json-report=PATH`, `--log-level=LEVEL` (for
`alertmanager-silence.py`, before or after the subcommand, as for every
script; a `--dry-run` at either place counts, and `list --dry-run` sends no
request).

## Why these four (and not all the obvious tools)?

Left out on purpose: `dashboard-provisioner`, `metrics-reaper`, `node-exporter-installer`, `loki-tailer`, `prometheus-retention`. The reasons:

- **Dashboard provisioning** is a Grafana-API exercise; the API is
  stable but vendor-specific (Grafana OSS vs Cloud), so the wrapper
  becomes a thin curl shim that's not very generalizable.
- **`metrics-reaper`** would mutate Prometheus's TSDB via the admin
  API: usually disabled in production for safety; the wrapper would
  rarely run.
- **`node-exporter-installer`** belongs in the `system` category;
  the binary install is a one-liner anyway.
- **`loki-tailer`** is `logcli` already; a wrapper would add no value.
- **`prometheus-retention`** is now a config knob (`--storage.tsdb.retention.time`),
  not something to wrap.

The four shipped here address actual gaps in the upstream tooling:
multi-window burn-rate alert templating (laborious by hand),
recursive `promtool test rules` (upstream limitation), Alertmanager
silence CRUD without an extra binary, and the Promtail→Alloy
migration that every Promtail user must complete.

## Recommended adoption sequence

1. **First, `promtail-to-alloy.sh` if you're on Promtail.** Promtail
   is EOL. Run the converter, check the output into git, smoke-test
   one pipeline, then cut over service-by-service. Recipe:
   [`promtail-eol-migration.md`](recipes/promtail-eol-migration.md).
2. **Next, `alert-rule-gen.py` for one SLO.** Pick the most
   important user-facing SLI you have (request error ratio is
   usually it), write a 10-line TOML, generate the rules, deploy.
   You now have burn-rate alerting for that one path. Repeat
   for the next SLO.
3. **Then `promtool-test-runner.sh` in CI.** Add `*test*.yml`
   alongside every rule file, wire the runner into your PR pipeline.
   The runner emits JUnit so the PR-checks panel shows per-file pass
   marks. Recipe:
   [`slo-rollout.md`](recipes/slo-rollout.md).
4. **First incident, `alertmanager-silence.py`.** Replace the
   "someone clicks Silence in the UI and forgets why" pattern with
   a script that requires `--comment` and writes a JSON report. Wire
   it into deploy gates so a deploy creates the silence at start
   and expires it at end. Recipe:
   [`on-call-silence-runbook.md`](recipes/on-call-silence-runbook.md).

## Universal flags & contracts

- `--json-report=PATH` writes a schema-v1 JSON report. Same shape as
  every other category.
- `--dry-run` (or `-n`) prints what would be done without touching
  Alertmanager / writing rule files / running `alloy convert`.
- `--log-level=LEVEL` sets log verbosity (`DEBUG`, `INFO`, `WARN`,
  `ERROR`).

## Universal escape hatches

- `utilifex-monitoring-alert-rule-gen --output -` writes to stdout
  (the default; useful in pipes).
- `promtool-test-runner.sh --pattern '*.yaml'` overrides the default
  test-file glob.
- `utilifex-monitoring-alertmanager-silence add` requires
  `--comment`: silences without rationale rot, so this is enforced.
- `promtail-to-alloy.sh --suffix .alloy` keeps the original
  Promtail file in place while emitting the new Alloy config beside
  it. An existing Alloy file is replaced only with `--overwrite`, and
  a failed conversion never replaces it.

## See also

- [`decision-matrix.md`](decision-matrix.md): Prometheus vs
  VictoriaMetrics vs Mimir; Alloy vs Vector vs OTel Collector;
  Loki vs Tempo, exporters, Alertmanager.
- [`recipes/slo-rollout.md`](recipes/slo-rollout.md): go from
  zero to a tested SLO with multi-window burn-rate alerts.
- [`recipes/promtail-eol-migration.md`](recipes/promtail-eol-migration.md):
  the Promtail-to-Alloy cutover.
- [`recipes/on-call-silence-runbook.md`](recipes/on-call-silence-runbook.md):
  wire silence creation/expiry into deploys.
