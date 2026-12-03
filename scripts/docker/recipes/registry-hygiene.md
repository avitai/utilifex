# Recipe: keep a self-hosted registry from drowning in stale tags

> **Outcome:** your `distribution/distribution` (or Harbor, or
> Quay-self-hosted) registry stays under a known-size budget. Old
> ephemeral tags get pruned weekly; release tags are protected; disk
> is actually reclaimed.

## Problem

Self-hosted registries don't have automated retention by default. CI
pushes one tag per commit, you have 50 services, and the registry's
disk is nearly full within three months. You need:

1. A repeatable way to identify "deletable" tags.
2. A safety net so release tags don't get nuked.
3. Actual disk reclaim: deleting a manifest doesn't free space.

## Prerequisites

- A registry that serves the v2 `_catalog`, tags and manifests
  endpoints (for example `distribution/distribution`).
- `REGISTRY_STORAGE_DELETE_ENABLED=true` set on the registry container.
  (For `distribution/distribution`: `REGISTRY_STORAGE_DELETE_ENABLED=true`
  in the env; for Harbor, enable in admin settings.)
- HTTP credentials with delete permission. Set `REGISTRY_AUTH=user:pass`
  in the env (or a bearer token in `REGISTRY_TOKEN`).

## Steps

### 1. Inventory: what's actually in there?

```bash
utilifex-docker-registry-cleanup \
    --registry https://reg.internal \
    --age 0 --keep-last 0 \
    --json-report=/tmp/registry-inventory.json
```

Without `--apply` this is a dry run. `--age 0 --keep-last 0` makes
every tag "old", so the log lists each repository's tags on
`WOULD-DELETE <repo>:<tags> (<digest>)` lines, one per manifest (an image
that records no creation date is always kept and not listed). The run
ends with status `dry-run` and exit 0; any repository, tag or manifest
it could not read is in `errors` and makes it exit 2. Read the log and
`/tmp/registry-inventory.json` to confirm:

- The registry is reachable.
- Auth is working (no errors in the report).
- The list of repositories matches your expectations
  (`counts.repos_scanned` in the report).

### 2. Plan: what would be deleted?

Pick reasonable defaults for your team:

```bash
utilifex-docker-registry-cleanup \
    --registry https://reg.internal \
    --age 60 \
    --keep '^(latest|stable|v\d+\.\d+\.\d+)$' \
    --keep-last 5 \
    --json-report=/tmp/registry-plan.json
```

Options:

- `--age 60`: any tag whose image was created more than 60 days ago is fair game.
- `--keep '^(latest|stable|v\d+\.\d+\.\d+)$'`: never touch
  `latest`, `stable`, or anything matching semver `vX.Y.Z`.
- `--keep-last 5`: even for non-protected tags, retain the 5 newest.

Read the `WOULD-DELETE <repo>:<tags> (<digest>)` lines in the log, and
`counts.tags_would_delete` in the JSON (`counts.tags_deleted` stays 0
without `--apply`). If anything looks wrong, tighten the
keep regex or extend `--keep-last`.

### 3. Apply

```bash
utilifex-docker-registry-cleanup \
    --registry https://reg.internal \
    --age 60 \
    --keep '^(latest|stable|v\d+\.\d+\.\d+)$' \
    --keep-last 5 \
    --apply \
    --json-report=/tmp/registry-applied.json
```

Compare `counts.tags_deleted` in the `applied` JSON against
`counts.tags_would_delete` in the `plan` JSON: they should match. A
run with any error exits 2 and lists each in `errors`: a refused
DELETE (the most common cause is `REGISTRY_STORAGE_DELETE_ENABLED=true`
not being set), or a tag or manifest that could not be read. A
repository with an unreadable tag has nothing deleted in it, because
the unread tag might be one the policy keeps.

### 4. Reclaim disk

Deleting manifests does **not** free disk. The registry's garbage
collector walks the blob store and removes blobs not referenced by
any remaining manifest.

For `distribution/distribution`:

```bash
docker exec registry registry garbage-collect \
    /etc/docker/registry/config.yml \
    --delete-untagged
```

Run this with the registry **read-only** (`REGISTRY_STORAGE_MAINTENANCE_READONLY_ENABLED=true`)
to avoid deleting blobs being uploaded concurrently. Restart in
read-write mode after. Check `du -sh /var/lib/registry`.

For Harbor, the GC is in the admin UI: *Garbage Collection → Run Now*.

### 5. Schedule

Once you've manually validated steps 1-4 once, automate steps 2 + 3 on
a weekly cron. Keep step 4 manual (or on a longer monthly cadence) to
preserve the read-only window.

The script reads its credential from `--user` or the environment
(`REGISTRY_AUTH`, or `REGISTRY_TOKEN` for a bearer token). Keep it
out of the crontab, which `crontab -l` prints in full, and out of
the command line, which other users can see in the process list.
Put it in a file that only you can read: create the file, then edit
it to hold one line, `REGISTRY_AUTH='user:pass'`, with your
credentials in place of `user:pass` (the cron line reads the file
with the shell, hence the quotes).

```bash
install -d -m 700 ~/.config/utilifex
install -m 600 /dev/null ~/.config/utilifex/registry.env
"${EDITOR:-vi}" ~/.config/utilifex/registry.env
```

Then add this line to your own crontab (`crontab -e`). Cron runs it
with `/bin/sh` and a minimal `PATH` that does not include
`~/.local/bin`, so the launcher is named through `$HOME`, which cron
sets:

```cron
0 6 * * SUN  set -a; . "$HOME/.config/utilifex/registry.env"; set +a; "$HOME/.local/bin/utilifex-docker-registry-cleanup" --registry https://reg.internal --age 60 --keep '^(latest|stable|v\d+\.\d+\.\d+)$' --keep-last 5 --apply --json-report="$HOME/registry-cleanup.json"
```

Cron does not join lines ending in `\`, so the entry stays on one
line. It contains no `%`, which cron would treat as a newline.

## Verification

After applying, confirm via the API:

```bash
curl -u "$REGISTRY_AUTH" https://reg.internal/v2/myorg/api/tags/list | jq .tags
```

Tags older than 60 days that didn't match `--keep` should be gone.
`v1.2.3`-style tags should still be there.

After GC:

```bash
du -sh /var/lib/registry  # should shrink
```

## Rollback

You can't un-delete. Mitigations:

- Always dry-run first; review the JSON.
- Tighten `--age` or `--keep-last` if the plan looks aggressive.
- For an absolute floor: `--keep '^v|^stable|^latest|^prod-'` is a
  good catch-all.

## Anti-patterns

- **Running `--apply` on cron without a `--keep` regex.** You will
  delete release tags and a customer will hit a 404 trying to
  rollback. Always pin release tags via `--keep`.
- **Using `latest` as the only protection.** If your CI overwrites
  `latest` on every push, the prior `latest` is still anchored only
  by SHA tags. Both must be in the keep list.
- **Skipping the GC step.** Manifest deletion alone gives you nothing
  but a slightly tidier tag list. The blobs keep all of their disk
  space until GC runs.
- **Running GC while CI is pushing.** Concurrent push-during-GC can
  delete blobs of in-flight uploads. Always set
  `REGISTRY_STORAGE_MAINTENANCE_READONLY_ENABLED=true` first.
