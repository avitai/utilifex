# Recipe: wire silence creation/expiry into deploys

> **Outcome:** every deploy creates a scoped Alertmanager silence at
> start, expires it at end. Forgotten silences ("why is nobody getting
> paged?") become impossible because the deploy's own teardown is the
> silence's expiry.

## Problem

The "Silence in the UI, forget about it" pattern is a common
operational hole. Three failure modes:

1. **Silence outlives the deploy.** Engineer silences alerts at
   13:00, deploy finishes at 13:30, silence expires at 14:00, but
   between 13:30 and 14:00 a real incident is masked.
2. **Silence created without rationale.** Six months later, a
   `comment: "test"` silence is still active and nobody knows what
   it covered.
3. **Silence requires UI access.** Locked-down prod requires a Jira
   ticket to open the Alertmanager UI; the deploy script can't
   silence its own deploy.

`alertmanager-silence.py` (installed as
`utilifex-monitoring-alertmanager-silence`) fixes all three: comments
are required, expiry is bound to the deploy duration, and creation is
one HTTP call with no `amtool` install needed.

## Prerequisites

- Alertmanager v2 API reachable from the runner. URL passed via
  `--url http://am.internal` or `ALERTMANAGER_URL` env var.
- Auth: pass `--user user:pass` or set `ALERTMANAGER_AUTH=user:pass`
  in the runner environment. Anonymous works for unauthenticated AMs.
- The script's `add` and `expire` are dry-run by default; pass
  `--apply` to actually mutate.

## Steps

### 1. Decide the scope

A silence applies to whichever alerts match its `--matcher` set.
Be specific: `--matcher service=api` is much better than
`--matcher severity=page`. Multi-matcher AND-semantics:

```bash
--matcher service=api \
--matcher region=eu-west-1 \
--matcher alertname=HighLatency
```

silences only `HighLatency` alerts on the `api` service in
`eu-west-1`. The other regions' `HighLatency` alerts continue to
page.

### 2. Wire into the deploy script

Pseudo-code:

```bash
#!/usr/bin/env bash
set -Eeuo pipefail

DEPLOY_ID="$(date -u +%Y%m%dT%H%M%S)-$RANDOM"
SERVICE="api"
REGION="eu-west-1"

# 1. Open a silence covering deploy-window alerts. The command logs to
#    stderr; the new silence ID is in the JSON report's params.
utilifex-monitoring-alertmanager-silence add \
    --url "$AM_URL" \
    --matcher "service=$SERVICE" \
    --matcher "region=$REGION" \
    --matcher "alertname=~^(HighLatency|HighErrorRate)$" \
    --duration 30m \
    --author "$USER" \
    --comment "deploy $DEPLOY_ID rolling out service=$SERVICE region=$REGION" \
    --apply \
    --json-report=/tmp/silence.json
SILENCE_ID="$(jq -r '.params.silence_id' /tmp/silence.json)"

trap 'utilifex-monitoring-alertmanager-silence expire \
       --url "$AM_URL" --id "$SILENCE_ID" --apply' EXIT

# 2. Run the deploy.
./deploy.sh "$@"

# 3. Trap fires on exit, expiring the silence early.
```

Two pieces of magic:

- **`--duration 30m`** is a *failsafe*. If the deploy crashes mid-flow
  and the trap doesn't run, the silence expires on its own.
- **`trap '...' EXIT`** runs on any exit (success or failure), so
  the silence is removed the moment the deploy script returns.

If Alertmanager does not answer, answers anything but the API's 200,
or answers without a silence ID, `add` exits 2 and writes the reason
into the report's `errors`; under `set -e` the deploy then stops
before it starts, rather than running without a silence it cannot
later expire.

### 3. Make the comment useful

A useful comment answers "what is this and when does it get unsilenced?"
in one line:

- :white_check_mark: `"deploy 20260427T1300-4321 rolling out api eu-west-1; auto-expires 30m"`
- :x: `"test"`
- :x: `"silenced by ops"`
- :x: `""` (blocked by the script: `--comment` is required for `add`)

### 4. Audit weekly

Run a weekly report of all active silences:

```bash
utilifex-monitoring-alertmanager-silence list \
    --url "$AM_URL" \
    --json-report=/tmp/silences.json
jq '[.["counts"]["active"], .["counts"]["total"]]' /tmp/silences.json
```

If `active > 5`, you have a silence-leak problem. Review who's
creating long-lived silences and why.

### 5. Provide an emergency expire

Sometimes "expire all silences for service=X" is the right move
(e.g., a cleanup after a botched deploy left silences behind):

```bash
# Fetch the raw silence array from the API.
curl -s "$AM_URL/api/v2/silences" > /tmp/silences.json

# Pick out active silences whose comments mention the dead deploy.
for id in $(jq -r '.[] | select(.status.state == "active") | select(.comment | test("deploy 20260427T13.*")) | .id' /tmp/silences.json); do
    utilifex-monitoring-alertmanager-silence expire \
        --url "$AM_URL" --id "$id" --apply
done
```

(`list` logs each silence and writes only counts to its JSON report,
so this step reads the raw array with `curl`. Add `-u user:pass` if
your Alertmanager needs authentication.)

## Verification

After step 2:

- `curl -s http://am/api/v2/silences | jq '.[] | select(.status.state == "active") | select(.comment | contains(env.DEPLOY_ID)) | .id'`
  returns one ID.
- After the deploy script exits, the same query returns nothing
  (the trap expired the silence; Alertmanager still lists it, with
  state `expired`).
- Alertmanager metric `alertmanager_silences{state="active"}` is
  back to its pre-deploy value.

## Rollback

If the deploy goes catastrophically wrong:

```bash
# Expire the silence immediately so on-call gets paged on real impact.
utilifex-monitoring-alertmanager-silence expire \
    --url "$AM_URL" --id "$SILENCE_ID" --apply
```

Don't leave the silence in place while everything is broken: keep
page paths open while you debug.

## Anti-patterns

- **`--duration 24h` "to be safe".** That's not a silence; it's a
  service-degradation acceptance. Page paths must close behind the
  deploy.
- **`--matcher severity=page`.** Silences *all* pages everywhere; you
  will miss something unrelated.
- **No `trap`.** A crashed deploy script leaves the silence in place
  until `--duration` expires.
- **Reusing one silence for multiple deploys.** Each silence is a
  unique audit trail; create one per deploy and let the trap clean up.
- **Silencing instead of fixing.** Recurring silences for the same
  matcher are a sign the alert needs tuning, not a longer silence.
