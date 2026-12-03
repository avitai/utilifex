# `monitoring`: third-party tools decision matrix

> The four scripts in this category are alert / SLO glue. This matrix
> picks the bigger pieces of the observability stack alongside them.
>
> **Promtail and Grafana Agent are both end-of-life** (Grafana:
> "Promtail is end of life (EOL) as of March 2, 2026"). The supported
> successor for both is **Grafana Alloy**. If you're still running
> either, treat this as a current-quarter migration, not a "someday"
> ticket.

## Quick verdict

- **Use Prometheus** for the metrics control plane on a single host
  (it's the boring, well-known choice; no operational tax).
- **Add VictoriaMetrics as long-term storage** when you outgrow
  Prometheus's local TSDB but aren't yet at multi-tenant scale. Single
  binary, ~10× compression, ~4-5× less RAM than Prometheus, drop-in
  remote-write target.
- **Use Mimir** only if you're a multi-tenant platform with 500+
  internal users and a dedicated SRE team. Otherwise, the operational
  complexity (microservices, object storage, dedicated team) eats any
  storage-cost savings.
- **Use Grafana Alloy** for collection (logs / metrics / traces).
  OpenTelemetry-native, built on the OTel Collector, supersedes
  Promtail and Grafana Agent. There's no reason to start a new project
  on either of the deprecated agents.
- **Use Vector** for vendor-neutral routing and transformation. It's
  the right call when you have multiple destinations (Loki + S3 +
  Splunk simultaneously) and want a single config language for the
  topology.
- **Use OpenTelemetry Collector** when your priority is *vendor
  portability*: tomorrow's exporter swap is a config change, not a
  re-deployment.
- **Use Loki + Tempo for self-hosted logs/traces.** They share Loki's
  cheap-label-index storage model, so the cost profile is predictable.
- **Use `node_exporter` for host metrics, `blackbox_exporter` for
  external probes.** Both Prometheus-team-maintained, both stable,
  both expected by every dashboard you'll find online.
- **Use Alertmanager + multi-window burn-rate alerts** (per Google
  SRE workbook). `alert-rule-gen.py` emits the Workbook's four tiers
  for a 30-day SLO: a page alert (14.4× over 1h and 5m, or 6× over 6h
  and 30m) and a ticket alert (3× over 1d and 2h, or 1× over 3d and
  6h).

## Comparison

### Time-series databases (metrics control plane)

| Tool | Replaces | Strengths | Weaknesses |
|---|---|---|---|
| **Prometheus** | n/a (the reference) | The reference; every dashboard / alert in the world targets it | Local-only TSDB; no multi-tenancy; HA needs Thanos/Mimir/VM |
| **VictoriaMetrics** | Prometheus + Thanos for long-term | Single binary; 10× better compression; 4-5× less RAM; PromQL/MetricsQL | Smaller community than Prometheus; some vendor-specific extensions |
| **Grafana Mimir** | Cortex; vertical-scale Prometheus | Horizontally scalable, multi-tenant; object-storage-backed; Grafana-team-maintained | Heavy ops; microservice topology; only worthwhile at >500-tenant scale |
| **Thanos** | n/a | Long-term Prometheus storage via object stores; predates Mimir | Mimir is the more actively developed Grafana-team alternative |

### Collectors / agents

| Tool | Status | Replaces | Strengths |
|---|---|---|---|
| **Grafana Alloy** | **active**; the supported successor | Grafana Agent; Promtail | OTel-native; HCL-style config; one agent for logs+metrics+traces; auto-clustering |
| **OpenTelemetry Collector** | **active** | telemetry shim layer | Vendor-neutral; broadest exporter ecosystem; CNCF project |
| **Vector** | **active** | Logstash, Fluentd | Rust; fast log router; YAML/TOML config; rich VRL transforms |
| **Promtail** | :rotating_light: **end-of-life** | n/a | Was the canonical Loki client |
| **Grafana Agent** | :rotating_light: **end-of-life** | n/a | Was the previous unified Grafana agent |
| **Fluent Bit** | active (CNCF) | Fluentd | C, fast; on-host log forwarding; common in Kubernetes |
| **node_exporter** | active | host-metrics agents | Standard Prometheus host exporter; expected by every dashboard |
| **blackbox_exporter** | active | uptime checkers | HTTP/TCP/ICMP/DNS probes from the Prometheus side |

### Logs and traces

| Tool | Replaces | Strengths | Weaknesses |
|---|---|---|---|
| **Loki** | ELK for cost | Indexes labels not full content; cheap S3-backed storage | High-cardinality label sets bite hard; LogQL has a learning curve |
| **Tempo** | Jaeger / Zipkin | Pairs with Loki; same storage model; no sample limits at scale | Smaller adoption than Jaeger |
| **Jaeger** | Zipkin | CNCF graduated; mature; multi-storage backends | Storage cost can balloon without sampling |
| **Elastic / OpenSearch** | Loki at high-cardinality scale | Full-text search; rich query language | 5-10× higher cost than Loki for raw log volume; ops-heavy |

### Alerting

| Tool | Replaces | Strengths | Weaknesses |
|---|---|---|---|
| **Alertmanager** | n/a (the reference) | Standard for Prometheus alerts; v2 API for scripting | Routing config is YAML-fragile; silences need governance |
| **`amtool`** | n/a | First-party CLI | Requires installing the alertmanager binary; the toolkit's HTTP-API script bypasses it |
| **Grafana Alerting** | partial Alertmanager replacement | UI-driven; multi-datasource | Ties you to Grafana; HCL/JSON-as-code is awkward |

## When does a toolkit script overlap with the third-party tool?

| Toolkit script | Overlaps with | Difference |
|---|---|---|
| `alert-rule-gen.py` | hand-written rule YAML; `slok/sloth`; `globocom/slo-generator` | A small TOML→YAML translator emitting sloth's 30-day tiers; no daemon, no extra deploy, easy to vendor. Sloth and slo-generator are heavier and worth picking up if SLOs become your full-time job. |
| `promtool-test-runner.sh` | hand-rolled Makefile glue | Closes the upstream gap that `promtool test rules` doesn't accept globs/dirs. |
| `alertmanager-silence.py` | `amtool silence add` | No `amtool` binary required; talks v2 API directly; designed for CI use. |
| `promtail-to-alloy.sh` | running `alloy convert` by hand | Walks a tree, batches conversions, captures the per-file outcome in JSON. |

## What this toolkit does not replace

- **Prometheus / VictoriaMetrics / Mimir.** Storage is hard; pick the
  upstream and run it.
- **The Alertmanager router config.** YAML by design; tooling is
  `promtool` + `amtool check-config`, not this toolkit.
- **Dashboard provisioning.** Grafana provisioning is a separate
  surface area; defer to its own provider.
- **`alloy run`.** The toolkit helps you migrate to it; running it is its job.

## Migration triggers

| If you're using… | …and you hit this pain | …switch to | Recipe |
|---|---|---|---|
| Promtail | "It's EOL; logs stop someday" | Grafana Alloy | [`promtail-eol-migration.md`](recipes/promtail-eol-migration.md) |
| Threshold alerts ("CPU > 80%") | "Pages fire on noise / real issues get missed" | SLO + multi-window burn rate | [`slo-rollout.md`](recipes/slo-rollout.md) |
| Silences-from-the-UI-only | "Why was this silenced again?" | `utilifex-monitoring-alertmanager-silence add --comment …` | [`on-call-silence-runbook.md`](recipes/on-call-silence-runbook.md) |
| Local-disk Prometheus only | "90 days are needed, single host stores 15" | VictoriaMetrics remote-write | n/a (storage, not scripting) |
