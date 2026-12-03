# Ship a single-host observability stack (LGTM)

**Uses held scripts.** This recipe uses `compose-lint.sh` (held), which is held because files are found by a few fixed names, so others such as `Dockerfile.prod` and `docker-compose.override.yml` are not checked.
`bin/install.sh` installs a held script only when given `--include-held`.

> **Outcome:** one VM running **Loki + Grafana + Tempo + Mimir**
> with **Grafana Alloy** as the agent. Metrics, logs, and traces
> from the host itself plus any apps you point at it. Total
> footprint ~2 GB RAM at idle; scales to a small fleet before
> you need to break out into a multi-tenant deployment.
>
> **Time:** 60 minutes for the first time; 5 minutes once you have
> the compose file.

This recipe pulls scripts from
[`monitoring/`](https://github.com/avitai/utilifex/tree/main/scripts/monitoring),
[`docker/`](https://github.com/avitai/utilifex/tree/main/scripts/docker),
[`system/`](https://github.com/avitai/utilifex/tree/main/scripts/system), and
[`performance/`](https://github.com/avitai/utilifex/tree/main/scripts/performance).
Python scripts run through the `utilifex-<category>-<name>`
launchers that `bin/install.sh --include-held` writes into `~/.local/bin`; shell
scripts run from the root of the clone.

## Why this stack

- **Promtail is end-of-life.** Grafana Alloy (built on the
  OpenTelemetry Collector) is the supported successor. New
  deployments should start on Alloy.
- **The LGTM stack** (Loki + Grafana + Tempo + Mimir) is the
  default OSS observability shape, sized to fit on one host until
  you outgrow it.
- **VictoriaMetrics** is a credible single-binary alternative to
  Mimir for metrics; covered in the
  [monitoring decision matrix](https://github.com/avitai/utilifex/blob/main/scripts/monitoring/decision-matrix.md).

Out of scope: multi-tenant deployments, Pyroscope continuous
profiling (use [Parca](https://www.parca.dev/) standalone if you
want it), commercial dashboards.

## Prerequisites

- A Linux host with 4 GB RAM, 50 GB disk (more if you want >30
  days log retention).
- Docker / Podman (this recipe uses Docker Compose syntax; Podman with
  `podman-compose` works the same).
- A reverse proxy in front (Caddy is easiest; nginx works too)
  plus the [cert-renewal-runbook](https://github.com/avitai/utilifex/blob/main/scripts/security/recipes/cert-renewal-runbook.md)
  for TLS.
- Apps already emit Prometheus metrics on a `/metrics` endpoint,
  ship logs to journald, and (optionally) emit OTLP traces.

## Steps

### 1. Author the compose file

`/srv/observability/docker-compose.yml`:

```yaml
services:
  prometheus:
    image: prom/prometheus:latest
    restart: unless-stopped
    command:
      - --config.file=/etc/prometheus/prometheus.yml
      - --storage.tsdb.path=/prometheus
      - --storage.tsdb.retention.time=90d
      - --web.enable-remote-write-receiver
    volumes:
      - ./prometheus.yml:/etc/prometheus/prometheus.yml:ro
      - prom-data:/prometheus
    ports: ["9090:9090"]

  node-exporter:
    image: prom/node-exporter:latest
    restart: unless-stopped
    command: ["--path.rootfs=/host"]
    pid: host
    volumes:
      - /:/host:ro,rslave

  loki:
    image: grafana/loki:latest
    restart: unless-stopped
    command: -config.file=/etc/loki/local-config.yaml
    volumes:
      - ./loki.yaml:/etc/loki/local-config.yaml:ro
      - loki-data:/loki
    ports: ["3100:3100"]

  tempo:
    image: grafana/tempo:latest
    restart: unless-stopped
    command: -config.file=/etc/tempo.yaml
    volumes:
      - ./tempo.yaml:/etc/tempo.yaml:ro
      - tempo-data:/var/tempo
    ports: ["3200:3200", "4317:4317", "4318:4318"]

  alloy:
    image: grafana/alloy:latest
    restart: unless-stopped
    command:
      - run
      - --server.http.listen-addr=0.0.0.0:12345
      - --storage.path=/var/lib/alloy/data
      - /etc/alloy/config.alloy
    volumes:
      - ./alloy.alloy:/etc/alloy/config.alloy:ro
      - /var/log:/var/log:ro
      - /var/lib/alloy:/var/lib/alloy
    ports: ["12345:12345"]

  grafana:
    image: grafana/grafana-oss:latest
    restart: unless-stopped
    environment:
      - GF_SECURITY_ADMIN_PASSWORD__FILE=/run/secrets/admin_pwd
    secrets: [admin_pwd]
    volumes:
      - grafana-data:/var/lib/grafana
      - ./grafana-datasources.yml:/etc/grafana/provisioning/datasources/datasources.yml:ro
    ports: ["3000:3000"]

secrets:
  admin_pwd:
    file: ./admin_pwd

volumes:
  prom-data: {}
  loki-data: {}
  tempo-data: {}
  grafana-data: {}
```

The bare-minimum config files (`prometheus.yml`, `loki.yaml`,
`tempo.yaml`, `alloy.alloy`, `grafana-datasources.yml`) are at the
end of this recipe. They use single-binary mode for everything;
swap in distributed mode when you outgrow it.

### 2. Lint the compose file

```bash
# compose-lint.sh is held, not yet released (its --help says why)
scripts/docker/compose-lint.sh \
    --path /srv/observability \
    --json-report=/tmp/compose.json
```

It runs `docker compose config -q` on every compose file under
`--path` (and hadolint on any Dockerfile), so YAML errors and
references to undefined volumes or secrets fail before anything
starts.

### 3. Vuln-scan the images before starting them

```bash
for img in prom/prometheus prom/node-exporter grafana/loki grafana/tempo grafana/alloy grafana/grafana-oss; do
  scripts/docker/image-vuln-scan.sh "$img:latest" \
      --fail-on critical \
      --json-report="/tmp/vuln-${img##*/}.json"
done
```

Stock images are usually clean of CRITICAL CVEs. If anything
fails, pin the next earlier minor; subscribe to the project's
security mailing list.

### 4. Author the alloy config

`/srv/observability/alloy.alloy`:

```hcl
// Scrape the host's journald.
loki.source.journal "host" {
  forward_to    = [loki.write.default.receiver]
  relabel_rules = loki.relabel.host.rules
  labels = {
    job  = "systemd-journal",
    host = constants.hostname,
  }
}
loki.relabel "host" {
  forward_to = [loki.write.default.receiver]
  rule {
    source_labels = ["__journal__systemd_unit"]
    target_label  = "unit"
  }
}

// Scrape /metrics on this host's exporters.
prometheus.scrape "node" {
  targets = [
    { __address__ = "node-exporter:9100" },
  ]
  forward_to    = [prometheus.remote_write.default.receiver]
  scrape_interval = "30s"
}

// Where to send everything.
loki.write "default" {
  endpoint { url = "http://loki:3100/loki/api/v1/push" }
}
prometheus.remote_write "default" {
  endpoint { url = "http://prometheus:9090/api/v1/write" }
}
```

For the Promtail-to-Alloy migration if you have an existing
Promtail config, skip authoring this file by hand and run:

```bash
scripts/monitoring/promtail-to-alloy.sh \
    --path /etc/promtail \
    --json-report=/tmp/p2a.json
```

(Recipe: [`promtail-eol-migration.md`](https://github.com/avitai/utilifex/blob/main/scripts/monitoring/recipes/promtail-eol-migration.md).)

### 5. Stand it up

```bash
cd /srv/observability
echo "$(openssl rand -hex 16)" > admin_pwd && chmod 600 admin_pwd
docker compose pull
docker compose up -d
docker compose ps
```

Within ~30 s, all six services should report `healthy` (or
`running` if the image doesn't have a healthcheck). Browse to
`http://your-host:3000`, log in as `admin` with the password
from `admin_pwd`.

### 6. Provision a baseline alert

For the headline "is the host up?" alert, generate the rules from
an SLO spec. The generator substitutes each evaluation window
(5m, 30m, 1h, 6h) for the literal `%WINDOW%`, which the `sli`
expression must contain:

```bash
cat > slos.toml <<'EOF'
[[slo]]
name        = "host-up"
description = "host is reachable from Prometheus"
objective   = 99.9
slo_window  = "30d"
sli         = '''
  1 - avg_over_time(up{job="node"}[%WINDOW%])
'''

[slo.labels]
team = "infra"
severity_page = "page"
EOF

mkdir -p prometheus/rules
utilifex-monitoring-alert-rule-gen \
    --spec slos.toml \
    --output prometheus/rules/host-up.yml \
    --validate
```

`--validate` runs `promtool check rules` on the output. Mount
`prometheus/rules/` into the Prometheus container at
`/etc/prometheus/rules/` and reload.

### 7. Validate the rule with `promtool test`

```bash
scripts/monitoring/promtool-test-runner.sh \
    --path prometheus/rules \
    --junit-out /tmp/promtool.xml \
    --json-report=/tmp/promtool.json
```

The runner closes the gap that `promtool test rules` doesn't
accept globs / dirs: it runs every unit-test file under `--path`
(by default, names matching `*test*.y*ml`), so write a test file
for the rule next to it first. Wire into CI for any future rule
changes
([`slo-rollout.md`](https://github.com/avitai/utilifex/blob/main/scripts/monitoring/recipes/slo-rollout.md)).

### 8. Wire silence-during-deploy into your deploy script

Per [`monitoring/recipes/on-call-silence-runbook.md`](https://github.com/avitai/utilifex/blob/main/scripts/monitoring/recipes/on-call-silence-runbook.md).
This assumes an Alertmanager at `localhost:9093`; the compose file
above does not run one.

```bash
utilifex-monitoring-alertmanager-silence add \
    --url http://localhost:9093 \
    --matcher "service=$SVC" \
    --duration 30m \
    --author "$USER" \
    --comment "deploy $(git rev-parse --short HEAD)" \
    --apply \
    --json-report=/tmp/silence.json
SILENCE_ID=$(jq -r '.params.silence_id' /tmp/silence.json)
trap 'utilifex-monitoring-alertmanager-silence expire \
       --url http://localhost:9093 --id "$SILENCE_ID" --apply' EXIT
./deploy.sh
```

The command logs to stderr and prints nothing on stdout, so the
silence ID comes from the JSON report.

### 9. Resource ceilings via cgroups

The compose file doesn't set memory limits: fine on a dedicated
observability host, dangerous on a shared one. Sample one
service for a few minutes, then set a limit. With Docker's
systemd cgroup driver on a cgroup v2 host, each container's
cgroup is `system.slice/docker-<container-id>.scope`:

```bash
cid=$(docker inspect -f '{{.Id}}' \
    "$(docker compose -f /srv/observability/docker-compose.yml ps -q loki)")
scripts/system/cgroup-snapshot.sh \
    --cgroup "system.slice/docker-${cid}.scope" \
    --duration 600 \
    --interval 5 \
    --json-report=/tmp/loki-cgroup.json
jq '.counts.mem_max_bytes' /tmp/loki-cgroup.json
```

Use the result + ~30% headroom as `mem_limit:` in the compose
file. Loki's heaviest moments are during compaction; let the
sample run for an hour (`--duration 3600`) to catch one.

### 10. Probe the compose's hot paths

```bash
scripts/performance/hyperfine-runner.sh \
    --command 'curl -s http://localhost:9090/-/ready' \
    --command 'curl -s http://localhost:3100/ready' \
    --command 'curl -s http://localhost:3000/api/health' \
    --warmup 3 --min-runs 20 \
    --hyperfine-json /var/log/observability-baseline.json
```

That's the readiness baseline. Re-run it quarterly and compare
the new JSON with the old one using
`utilifex-performance-bench-regression-check --baseline OLD.json --current NEW.json`
to catch latency creep.

## Verification

- `docker compose ps`: all six services up and healthy.
- Grafana Explore → Loki query `{job="systemd-journal"}` returns
  recent journal lines.
- Prometheus → Status → Targets shows the `prometheus` and `node`
  targets `up`.
- Stopping node-exporter (`docker compose stop node-exporter`)
  makes the host-up burn-rate alert fire within a few minutes:
  the generated rules need both their 5m and 1h error ratios over
  the threshold, then hold for `for: 2m`.

## Rollback

`docker compose down -v` removes the entire stack and its
volumes. Don't run that on a host whose backups you haven't
verified: you'll lose 30+ days of metric history.

## Anti-patterns

- **Putting Grafana on the public internet without auth.** The
  default `admin / admin` is a meme for a reason; rotate it
  immediately and front Grafana with auth (Caddy + OIDC, or
  Tailscale/Headscale).
- **Skipping step 9.** Loki's compactor + index-build can use
  far more memory than Loki at idle. Cap memory.
- **Mixing single-binary Loki with `replication_factor=3`.**
  That's a distributed-mode setting; on single-binary it
  silently fails.
- **Forgetting Promtail is EOL.** A new deployment that uses
  Promtail starts on unsupported software. Use Alloy from day one.
- **No log retention policy.** Loki defaults to "forever";
  `retention_period` in `loki.yaml` is required for any
  long-running deployment.

## Reference configs (minimum-viable)

`prometheus.yml`:

```yaml
global:
  scrape_interval: 30s
scrape_configs:
  - job_name: prometheus
    static_configs: [{targets: [localhost:9090]}]
  - job_name: node
    static_configs: [{targets: [node-exporter:9100]}]
rule_files:
  - /etc/prometheus/rules/*.yml
```

`loki.yaml` (single-binary mode):

```yaml
auth_enabled: false
server:
  http_listen_port: 3100
common:
  ring:
    kvstore: { store: inmemory }
  replication_factor: 1
  path_prefix: /loki
schema_config:
  configs:
    - from: 2026-01-01
      store: tsdb
      object_store: filesystem
      schema: v13
      index: { prefix: index_, period: 24h }
storage_config:
  filesystem: { directory: /loki/chunks }
  tsdb_shipper: { active_index_directory: /loki/index }
limits_config:
  retention_period: 30d
compactor:
  retention_enabled: true
  delete_request_store: filesystem
```

`tempo.yaml`:

```yaml
server:
  http_listen_port: 3200
distributor:
  receivers:
    otlp:
      protocols:
        grpc: { endpoint: 0.0.0.0:4317 }
        http: { endpoint: 0.0.0.0:4318 }
storage:
  trace:
    backend: local
    local: { path: /var/tempo/blocks }
```

`grafana-datasources.yml`:

```yaml
apiVersion: 1
datasources:
  - name: Prometheus
    type: prometheus
    url: http://prometheus:9090
    isDefault: true
  - name: Loki
    type: loki
    url: http://loki:3100
  - name: Tempo
    type: tempo
    url: http://tempo:3200
```

## See also

- [`monitoring/recipes/promtail-eol-migration.md`](https://github.com/avitai/utilifex/blob/main/scripts/monitoring/recipes/promtail-eol-migration.md)
- [`monitoring/recipes/slo-rollout.md`](https://github.com/avitai/utilifex/blob/main/scripts/monitoring/recipes/slo-rollout.md)
- [`monitoring/recipes/on-call-silence-runbook.md`](https://github.com/avitai/utilifex/blob/main/scripts/monitoring/recipes/on-call-silence-runbook.md)
- [`docker/recipes/ci-image-pipeline.md`](https://github.com/avitai/utilifex/blob/main/scripts/docker/recipes/ci-image-pipeline.md)
- [`performance/recipes/ci-perf-gates.md`](https://github.com/avitai/utilifex/blob/main/scripts/performance/recipes/ci-perf-gates.md)
- [Grafana LGTM stack docs](https://grafana.com/docs/)
- [Grafana Alloy migration from Promtail](https://grafana.com/docs/alloy/latest/set-up/migrate/from-promtail/)
