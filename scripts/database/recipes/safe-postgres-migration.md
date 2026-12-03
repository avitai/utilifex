# Recipe: wire `migration-safety-checker.py` (held) into a PR gate

**Uses held scripts.** This recipe uses `migration-safety-checker.py` (held), which is held because statements are matched by pattern, not parsed, so unsafe forms its README names pass.
`bin/install.sh` installs a held script only when given `--include-held`.

> **Outcome:** every PR that touches `migrations/*.sql` gets linted
> for zero-downtime hazards. Page-grade findings (CREATE INDEX
> without CONCURRENTLY, NOT NULL with volatile default,
> ADD CONSTRAINT UNIQUE, etc.) fail the PR check; the author has
> to refactor before merge.

## Why bother?

Three migration patterns reliably take Postgres production down:

1. **`CREATE INDEX` without `CONCURRENTLY`** locks the table for
   the duration of the build. On a 100M-row table, that's
   several minutes of every-write-blocked.
2. **`ALTER TABLE ... ADD COLUMN x NOT NULL DEFAULT now()`**: PG
   <11 rewrites the entire table. PG ≥11 with a *volatile*
   default still rewrites.
3. **`ALTER TABLE ... ADD CONSTRAINT UNIQUE`** acquires
   `ACCESS EXCLUSIVE`; the safe form is
   `CREATE UNIQUE INDEX CONCURRENTLY` followed by
   `ADD CONSTRAINT ... USING INDEX`.

Atlas's `migrate lint` was the de-facto checker until it [went
paywalled](https://dev.to/mickelsamuel/atlas-paywalled-their-migration-linter-here-are-your-free-alternatives-4god).
[Squawk](https://squawkhq.com/) is the most established free
alternative. The toolkit's `migration-safety-checker.py` (held) is the Python option
with its rules in plain view; it needs no database connection.

## Prerequisites

- Postgres-flavored migrations under `migrations/` (or wherever
  your tool puts them). The checker scans every `.sql` file under
  the path, recursively.
- utilifex installed with `bin/install.sh --include-held`, locally and on the CI
  runner, so the `utilifex-database-migration-safety-checker` (held)
  command exists. The installer needs `uv` to build the environment.
- A migration framework you trust (dbmate, sqitch, Flyway, etc.):
  the linter is *complementary*, not a migration runner.

## Steps

### 1. Run it locally first

```bash
# migration-safety-checker.py is held, not yet released (its --help says why)
utilifex-database-migration-safety-checker --path migrations/
```

Output for a clean tree:

```text
INFO summary: 12 files; 0 page, 0 ticket, 0 info
```

For a dangerous one:

```text
ERROR migrations/V001__add_index.sql:1 [page] PG-INDEX-NOCONCURRENT: ...
ERROR migrations/V003__big_default.sql:5 [page] PG-NOTNULL-DEFAULT: ...
WARNING migrations/V005__retire.sql:2 [ticket] PG-DROP-COLUMN: ...
```

### 2. Refactor the dangerous ones

The most common refactors:

| Hazard | Safe pattern |
|---|---|
| `CREATE INDEX foo ON ...` | `CREATE INDEX CONCURRENTLY foo ON ...` (must be its own transaction; can't be inside `BEGIN/COMMIT`) |
| `ADD COLUMN x NOT NULL DEFAULT now()` | (a) `ADD COLUMN x TIMESTAMPTZ`. (b) deploy app to write; backfill in batches. (c) `ALTER COLUMN x SET NOT NULL`. |
| `ADD CONSTRAINT uq UNIQUE (col)` | `CREATE UNIQUE INDEX CONCURRENTLY idx_uq ON t (col); ALTER TABLE t ADD CONSTRAINT uq UNIQUE USING INDEX idx_uq;` |
| `ALTER COLUMN TYPE` (rewrite) | (a) add new column. (b) backfill. (c) swap reads and writes. (d) drop old. |
| `DROP COLUMN x` | (a) deploy app to ignore the column. (b) drop the column in a separate migration. |

Land **`SET lock_timeout = '5s';`** at the top of every migration
file. A wedged lock then aborts after 5s instead of hanging the
deploy.

### 3. Wire into CI

The workflow pins its clone to a commit: replace `<commit>` with the full hash of a utilifex commit
you have reviewed.

`.github/workflows/migrations.yml`:

```yaml
# migration-safety-checker.py is held, not yet released (its --help says why)
on:
  pull_request:
    paths: ['migrations/**']

jobs:
  lint:
    runs-on: ubuntu-latest
    steps:
      - uses: actions/checkout@v4
      - uses: actions/setup-python@v5
        with: { python-version: "3.12" }
      - name: install utilifex
        run: |
          pip install uv
          git clone https://github.com/avitai/utilifex.git "$RUNNER_TEMP/utilifex"
          git -C "$RUNNER_TEMP/utilifex" checkout <commit>
          "$RUNNER_TEMP/utilifex/bin/install.sh" --only=database --include-held
      - name: lint migrations
        run: |
          "$HOME/.local/bin/utilifex-database-migration-safety-checker" \
              --path migrations/ \
              --fail-on page \
              --json-report=migration-lint.json
      - uses: actions/upload-artifact@v4
        if: always()
        with:
          name: migration-lint
          path: migration-lint.json
```

`--fail-on page` lets `ticket`-grade findings (DROP COLUMN, ALTER
COLUMN TYPE) merge with a warning; tighten to `--fail-on ticket`
once your team is comfortable with the rule set.

### 4. Add a pre-commit hook

`.pre-commit-config.yaml`:

```yaml
# migration-safety-checker.py is held, not yet released (its --help says why)
- repo: local
  hooks:
    - id: migration-safety
      name: lint Postgres migrations
      language: system
      entry: utilifex-database-migration-safety-checker
      args: ['--path', 'migrations/', '--fail-on', 'page']
      files: ^migrations/.*\.sql$
      pass_filenames: false
```

Now the linter runs on `git commit` for any change touching
`migrations/`, before CI even sees the PR.

### 5. Document the rules

Land a `migrations/README.md` with:

- The list of rules and their fixes (table above).
- The team's policy on `--fail-on` level.
- An override mechanism: each migration that *intentionally*
  triggers a rule should comment the reason, e.g.:

  ```sql
  -- linter: allow PG-DROP-COLUMN; column was deprecated 6 months ago.
  ALTER TABLE legacy DROP COLUMN deprecated_field;
  ```

  (The linter strips SQL comments before matching and has no
  inline overrides, so this comment does not silence the finding:
  record the reason in the PR description as well.)

## Verification

- A migration with `CREATE INDEX foo ON t (...)` causes CI to red.
- The same migration changed to `CREATE INDEX CONCURRENTLY foo ON
  t (...)` passes.
- `migration-lint.json` is uploaded as a PR artifact;
  reviewers can scan `errors[]` and `warnings[]` directly.

## Rollback

Delete the workflow / pre-commit hook entry. The linter has no
runtime side effects; nothing else to clean up.

## Anti-patterns

- **`--fail-on info`** as the default. The `info`-grade rules
  (missing `lock_timeout`, unbounded `UPDATE`) are *advisory*,
  not gates. Tighten only if your team is mature enough to
  refactor every advisory.
- **Disabling the linter "just for this one PR".** The linter
  doesn't know about your particular operation's safety; if you
  *know* a finding is fine, document it in the PR description, not
  by removing the gate.
- **Trusting the linter to catch everything.** It catches the
  *common* hazards. A migration can still acquire a long lock for
  reasons the linter doesn't model (e.g., a heavy `UPDATE` that
  needs vacuum aware planning). Read the migration before merging.
- **Putting `CREATE INDEX CONCURRENTLY` inside `BEGIN/COMMIT`**.
  Postgres rejects it; CONCURRENTLY requires its own transaction.
  Migration tools usually wrap each file in a transaction by
  default: disable that for index files.
