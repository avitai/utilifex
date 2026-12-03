# Quarterly disaster-recovery drill

**Uses held scripts.** This recipe uses `deploy-preflight.sh` (held), which is held because `cmd NAME` passes for a file on PATH that is not executable.
This recipe uses `cert-expiry-monitor.sh` (held), which is held because a certificate inside a PKCS#7 block is not judged when the bundle also holds a plain certificate.
`bin/install.sh` installs a held script only when given `--include-held`.

> **Outcome:** a once-a-quarter, scheduled, opinionated DR exercise
> that proves the backups actually restore, the database cuts over
> within the documented RTO, the deploy automation runs against the
> recovered host, and the application *actually serves traffic*
> after the dust settles. Findings get logged. The next drill
> retests them.
>
> **Time:** 4-6 hours per drill on a tabletop run; 1-2 hours of
> setup the first time. Plan a half-day; expect to find one
> embarrassing thing.

This recipe composes scripts from
[`backup/`](https://github.com/avitai/utilifex/tree/main/scripts/backup),
[`database/`](https://github.com/avitai/utilifex/tree/main/scripts/database),
[`automation/`](https://github.com/avitai/utilifex/tree/main/scripts/automation),
[`monitoring/`](https://github.com/avitai/utilifex/tree/main/scripts/monitoring),
[`networking/`](https://github.com/avitai/utilifex/tree/main/scripts/networking),
and [`security/`](https://github.com/avitai/utilifex/tree/main/scripts/security).

## Why a *drill*, not a *test*

**Annual** DR testing isn't enough; treat **quarterly** as the
floor for any system that promises a non-trivial RTO. The reasons
are uncomfortable:

- Backups silently break. A `pg_dump` cron job that hasn't been
  read in 18 months and a restic repo whose passphrase nobody
  remembers are both *technically* "backed up", until the day
  you need them.
- "Restore completed" ≠ "system works." A common drill finding is
  a team marking a drill green because `pg_restore` returned 0,
  then discovering the *application* couldn't connect because a
  secret rotated, a CA expired, or a DNS record pointed at a
  decommissioned host.
- Documented RTO drifts from real RTO. The drill is the only
  thing that surfaces the gap before an outage does.

A *test* asks "did the script run?" A *drill* asks "if production
exploded right now, would users still be served, and how long
would they wait?" This recipe is the second.

## Prerequisites

- Backups already running per
  [`backup/recipes/db-aware.md`](https://github.com/avitai/utilifex/blob/main/scripts/backup/recipes/db-aware.md)
  (or `linux-server.md` for stateless hosts): restic snapshots
  plus a `pg_dump` cadence appropriate to the data.
- utilifex installed with `bin/install.sh --include-held`, which writes the
  `utilifex-<category>-<name>` launchers into `~/.local/bin` (on
  your `PATH`). Every utilifex command below, Python or shell, uses
  those names.
- A **non-production** environment that is structurally identical
  to prod: same OS family, same package versions, same network
  shape (firewall rules, DNS, TLS termination). Running a drill
  in prod is a separate, scarier exercise: start here.
- A spec file for `utilifex-automation-deploy-preflight` (held) covering
  the recovered host (recipe:
  [`automation/recipes/zero-downtime-deploy.md`](https://github.com/avitai/utilifex/blob/main/scripts/automation/recipes/zero-downtime-deploy.md)).
- An Ansible inventory or equivalent so the recovered host can be
  re-converged automatically (recipe:
  [`automation/recipes/ansible-fleet-bootstrap.md`](https://github.com/avitai/utilifex/blob/main/scripts/automation/recipes/ansible-fleet-bootstrap.md)).
- A documented RTO and RPO, written down somewhere a non-author
  could read it. ("RTO 1 hour, RPO 15 minutes" is fine; "things
  get backed up" is not.)

## The drill, end to end

### 1. Schedule it on a calendar, and silence alerting

DR drills that get cancelled "because something came up" never
happen. Put the drill on a recurring calendar event, name an
owner, and treat it like the on-call rotation: rotating
responsibility prevents the institutional knowledge from
collecting in one head.

Five minutes before the drill begins, silence alerting on the
target environment so the drill itself doesn't page the on-call:

```bash
utilifex-monitoring-alertmanager-silence add \
    --url "$AM_URL" \
    --matcher 'env=staging-dr' \
    --duration 6h \
    --comment 'quarterly DR drill (ticket DR-2026-Q2)' \
    --apply \
    --json-report=/tmp/dr/silence.json
ID=$(jq -r '.params.silence_id' /tmp/dr/silence.json)
```

The command logs to stderr and prints nothing on stdout, so the
silence ID comes from the JSON report. As the
[on-call silence runbook](https://github.com/avitai/utilifex/blob/main/scripts/monitoring/recipes/on-call-silence-runbook.md)
recommends, wire an EXIT trap if you script the drill so the
silence expires even if you bail out.

### 2. Pick a scenario

Generic "restore the latest backup" drills miss real-world
failure modes. Rotate through these scenarios across quarters:

| Quarter | Scenario | Tests |
|---|---|---|
| Q1 | Whole-host loss (replace the VM) | Backups + cloud-init + Ansible + DNS |
| Q2 | Database-only corruption (restore PG to point-in-time) | PITR window, replication catch-up |
| Q3 | Region failover (warm standby in another region) | Replication, DNS, TLS in the new region |
| Q4 | Ransomware / encryption (immutable-snapshot recovery) | Restic snapshot pinning, off-site age |

The annual cadence guarantees each scenario gets tested every
year; the quarterly cadence guarantees it gets tested *recently*.

### 3. Take a fresh "before" snapshot of the failure-domain

Before introducing the failure, capture the state you'll compare
against. For a database-only scenario, record replication lag.
The monitor reads `pg_stat_replication`, so point the standard
`PG*` variables at the primary:

```bash
PGHOST="$PG_PRIMARY_HOST" PGUSER=ops PGDATABASE=appdb \
utilifex-database-replication-lag-monitor \
    --kind postgres \
    --json-report=/tmp/dr/lag-before.json
```

For a host-loss scenario, snapshot the user-facing state: a
synthetic checkout, a metric query, anything that an automated
post-recovery probe can compare against.

### 4. Verify the *backups themselves* are restorable

Before the drill simulates the failure, run the standing
restore-drill against the same repos the drill will recover from.
This is the cheap version of the drill, and the one that catches
"the backup didn't work" before you've already torn down prod.

```bash
utilifex-backup-restore-drill \
    --tool restic \
    --repo "$RESTIC_REPO" \
    --num-snapshots 3 --files-per-snapshot 5 \
    --json-report=/tmp/dr/restore-drill.json
```

If this fails, **stop the drill and fix the backups**. There's
no point continuing the exercise; you've already found the real
finding.

The script (recipe:
[`backup/recipes/linux-server.md`](https://github.com/avitai/utilifex/blob/main/scripts/backup/recipes/linux-server.md))
picks N random snapshots, restores K random files from each and
checksums them; it exits 2 when a snapshot cannot be listed or a
restore fails. A green run means the encryption keys still work and
the chunks the restorer asked for are still there. It passes no
`--manifest`: the sample changes from run to run, so a manifest
recorded on an earlier run would fail files it never saw.

### 5. Introduce the failure

This is the moment that turns a *test* into a *drill*. Be
deliberate about the failure injection:

- **Whole-host loss**: stop the VM and detach its volumes. Do
  *not* delete them yet: you want them around if the drill
  uncovers an "actually, that was needed" gap that lets you keep
  the drill productive instead of becoming the second incident.
- **Database corruption**: in the staging DB, `DROP TABLE`
  something important (or run a deliberately bad migration).
- **Region failover**: block egress from the primary region's
  network at the firewall.

Note the wall-clock time you injected the failure: this is
T₀, the point your real RTO will be measured from.

### 6. Recover the host (if applicable)

For host-loss and region-failover scenarios, stand up the
replacement host first.

Provision the replacement (cloud-init / Terraform / clicking in a
console: whichever your prod path uses). Then:

```bash
# deploy-preflight.sh is held, not yet released (its --help says why)
# Confirm the replacement is healthy enough to receive a deploy.
utilifex-automation-deploy-preflight \
    --spec /etc/dr/preflight.spec \
    --json-report=/tmp/dr/preflight.json
```

The preflight spec supports five checks, one per line: free disk
(`disk PATH MEGABYTES`), RAM (`mem MEGABYTES`), required commands
(`cmd docker`, `cmd psql`), writable directories
(`dir PATH writable`) and local TCP ports (`port open NUMBER` or
`port closed NUMBER`). Cover every hard prerequisite for the
deploy that fits those checks. If the spec is short, your
post-incident playbook probably has gaps: write a richer spec and
re-run the drill.

### 7. Pre-converge fleet config (optional but typical)

If you use Ansible (or pyinfra / Salt / Puppet), run the
playbook against the recovered host *before* loading data:

```bash
utilifex-automation-ansible-playbook-preflight \
    --playbook playbooks/recover-host.yml \
    --inventory inventories/dr.ini \
    --json-report=/tmp/dr/ansible-preflight.json

ansible-playbook -i inventories/dr.ini playbooks/recover-host.yml
```

The preflight (recipe:
[`automation/recipes/ansible-fleet-bootstrap.md`](https://github.com/avitai/utilifex/blob/main/scripts/automation/recipes/ansible-fleet-bootstrap.md))
SSH-pings every host in the inventory in parallel and runs
`ansible-playbook --syntax-check` on the playbook, catching
unreachable hosts and syntax errors: the things that would
otherwise eat 20 minutes mid-drill.

### 8. Restore the data

For Postgres:

```bash
# Restore the latest logical dump.
pg_restore --clean --if-exists \
    --dbname="$PG_TARGET_DSN" /var/lib/dr/pg/latest.dump

# Spot-check row counts and the newest row of the canonical tables.
psql "$PG_TARGET_DSN" -c "SELECT count(*) FROM users;"
psql "$PG_TARGET_DSN" -c "SELECT max(created_at) FROM events;"
```

The `max(created_at)` query is the cheapest way to estimate
**actual RPO**: it tells you the timestamp of the latest event
that survived, which against the wall-clock time of the failure
gives you the data-loss window in seconds.

For block-level snapshots, attach the most recent snapshot,
mount it, and run the same checks against the data on it before
declaring it intact.

### 9. Validate the *application*, not just the database

This is the step that quarterly drills routinely skip and
quarterly drill *findings* routinely catch.

```bash
# cert-expiry-monitor.sh is held, not yet released (its --help says why)
# Application-level smoke: real HTTP, real DNS, real TLS.
utilifex-networking-port-reachability \
    --target dr.example.com:443 \
    --json-report=/tmp/dr/reach.json

utilifex-security-cert-expiry-monitor \
    --target dr.example.com:443 --warn-days 30 \
    --json-report=/tmp/dr/cert.json

# Hit a synthetic endpoint that exercises DB + cache + queue.
curl -fsS "https://dr.example.com/healthz/deep" | jq .
```

If the synthetic check passes, the system *works*: not "the
restore script returned 0", but *works*. That's the bar.
Common failure modes this step catches:

- The restored DB has a stale connection-string secret in the
  app config.
- The TLS cert on the recovered host has expired (the recovered
  image was older than the cert).
- DNS still points at the dead host.
- The application's startup migration script tried to apply a
  migration that's *already* applied in the restored DB.

### 10. Record T-final and compute RTO

Note the wall-clock time the deep healthcheck went green: this
is T_end. Real RTO = T_end − T₀ (from step 5).

Real RPO = (failure timestamp) − (max timestamp in the
canonical-event table from step 8).

Write both numbers down. Compare to the documented RTO/RPO.

### 11. Post-mortem the drill (mandatory)

Within 24 hours of the drill, hold a 30-minute post-mortem with
everyone who participated, scoped to:

- **What broke?** Every "huh, that's weird" moment is a finding.
- **Was anything unexpectedly *easy*?** Easy steps you didn't
  expect to be easy are documentation gold: capture *why*.
- **What was the actual RTO/RPO?** If it was worse than
  documented, the documentation gets updated *or* the system
  gets work to close the gap. Pick one before the meeting ends.
- **What goes on the followup list?** Each finding becomes a
  tracked ticket with an owner and a deadline. The next quarter's
  drill checks that the followups landed.

The post-mortem doc lives in the same place as your incident
post-mortems. Drill post-mortems and incident post-mortems share
a template for a reason: they're after-the-fact reviews of
"what happens when prod isn't there." Practicing on drills makes
incidents cheaper.

### 12. Lift the alerting silence

Last step before closing the drill ticket:

```bash
utilifex-monitoring-alertmanager-silence expire \
    --url "$AM_URL" --id "$ID" --apply
```

(If you wired the EXIT trap in step 1, this is automatic, but
verify the silence is gone before walking away.)

## Verification

A drill counts as *successful* when:

- `utilifex-backup-restore-drill` is green for the source repos (step 4).
- The deploy preflight is green on the recovered host (step 6).
- `psql` row counts match (or are within RPO of) pre-failure
  numbers (step 8).
- The deep `/healthz` endpoint returns 200 (step 9).
- Real RTO ≤ documented RTO, OR documentation has been updated
  and a ticket exists for the gap (step 11).
- Findings have owners and deadlines (step 11).

A drill counts as *complete but not successful* when one of the
above failed and the failure has a ticket. That's still a useful
drill: the gap is now visible.

## Rollback

DR drills run in a non-prod environment. "Rollback" means:

- Re-attach the original VM volumes if you detached them
  (step 5). Do not delete them until the post-mortem signs off.
- Tear down the recovered host once findings are captured.
- Lift the Alertmanager silence (step 12).
- If the drill was a region-failover scenario, re-route the
  test traffic and unblock egress.

## Anti-patterns

- **Annual-only DR testing.** "Testing once a year" leaves the
  backups unproven for most of the year. Quarterly is the floor.
- **"The script returned 0" as a green light.** A `pg_restore`
  exit code says nothing about whether the application can
  serve users. Step 9 is non-negotiable.
- **Skipping the post-mortem because "everything worked."**
  Especially because everything worked. The drill where nothing
  was found is the drill where you didn't push hard enough; pick
  a meaner scenario for next quarter.
- **Treating findings as known issues instead of work.** If a
  drill finds the same thing two quarters in a row, the followup
  isn't real. Escalate it.
- **Drilling against a "prod-like" environment that diverged six
  months ago.** A staging environment that hasn't been re-paved
  off prod's image in months gives you a green drill that doesn't
  generalize. Re-pave staging from prod's image at least
  quarterly: the drill is a great forcing function for it.
- **Calling the drill "production-tested" because staging
  passed.** Staging-first is the right cadence; eventually you
  do need to drill against prod (game-day style, with a small
  blast radius and a rollback plan). Plan that exercise once
  the staging drill has been green for three consecutive
  quarters.
- **Letting one engineer own every drill.** When that engineer
  leaves, the institutional memory of *why* a step exists leaves
  with them. Rotate the drill lead each quarter; the
  outgoing lead documents what the incoming lead needs to know.

## See also

- [`backup/recipes/db-aware.md`](https://github.com/avitai/utilifex/blob/main/scripts/backup/recipes/db-aware.md)
- [`backup/recipes/linux-server.md`](https://github.com/avitai/utilifex/blob/main/scripts/backup/recipes/linux-server.md)
- [`database/recipes/replication-incident-triage.md`](https://github.com/avitai/utilifex/blob/main/scripts/database/recipes/replication-incident-triage.md)
- [`automation/recipes/zero-downtime-deploy.md`](https://github.com/avitai/utilifex/blob/main/scripts/automation/recipes/zero-downtime-deploy.md)
- [`automation/recipes/ansible-fleet-bootstrap.md`](https://github.com/avitai/utilifex/blob/main/scripts/automation/recipes/ansible-fleet-bootstrap.md)
- [`monitoring/recipes/on-call-silence-runbook.md`](https://github.com/avitai/utilifex/blob/main/scripts/monitoring/recipes/on-call-silence-runbook.md)
- [`docs/recipes/postgres-region-migration.md`](postgres-region-migration.md)
- [NIST SP 800-34 Rev. 1: Contingency Planning Guide for Federal Information Systems](https://csrc.nist.gov/pubs/sp/800/34/r1/upd1/final)
