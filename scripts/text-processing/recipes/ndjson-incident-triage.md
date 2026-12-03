# Recipe: turn `structured-log-grep.py` into a quick triage script

> **Outcome:** when an incident's first sign is "the logs look
> weird", you can pin down which service, which level, and which
> error message dominates with a handful of commands.

## Why bother?

`grep error app.log` over-matches. Modern apps emit NDJSON or
logfmt, where every line has a structured `level=error` field
(plus 10 others). `structured-log-grep.py` filters by field, not
by substring; you can AND multiple clauses, summarize, and
re-emit matches as NDJSON for the next stage of the pipeline.

## Prerequisites

- Logs in NDJSON (one JSON object per line) or logfmt (`key=value
  key="value with spaces"`). Both auto-detected per-line.
- utilifex installed with `bin/install.sh`, which writes the
  `utilifex-text-processing-structured-log-grep` launcher into
  `~/.local/bin`.

## Steps

### 1. Quick volume check

```bash
utilifex-text-processing-structured-log-grep --count level < /var/log/app.ndjson
```

Output (count, a tab, then the value; most common first):

```text
8421    info
1287    warn
312     error
9       fatal
```

If `error` + `fatal` is dominant relative to `info`, you have an
incident. If they're tiny percentages, dig at a specific facet.

### 2. Narrow to one service

```bash
utilifex-text-processing-structured-log-grep \
    --field service=api \
    --field 'level=~^(error|fatal)$' \
    < /var/log/app.ndjson \
| head -50
```

The `=~` operator does regex; `^(error|fatal)$` is the precise
"either of two values" pattern.

### 3. Find the most common error message

```bash
utilifex-text-processing-structured-log-grep \
    --field service=api \
    --field 'level=~^(error|fatal)$' \
    --count msg \
    < /var/log/app.ndjson
```

The top of the table is your top-1 error message. Often the next
message is a follow-on; the *third* line is sometimes the actual
new bug.

### 4. Get a sample of one specific message

```bash
utilifex-text-processing-structured-log-grep \
    --field service=api \
    --field 'msg=connection timeout' \
    < /var/log/app.ndjson \
| tail -10 \
| jq .
```

The pretty-printed last 10 give you ts/trace_id/user_id to
pivot on.

### 5. Trace one user through the logs

If a user reported a bug:

```bash
utilifex-text-processing-structured-log-grep \
    --field 'user_id=42' \
    --field 'ts=~^2026-04-27T14:' \
    --json-out \
    < /var/log/app.ndjson \
| jq -s 'sort_by(.ts) | .[]'
```

Field values are compared as strings, so `user_id=42` matches a
JSON number 42. `--json-out` re-emits every match as one JSON
object, which matters when the input mixes logfmt and JSON lines:
jq's `-s` (slurp) can then build a sortable array. Every value in
that output is a string.

### 6. Make it a one-page runbook

In your repo's `docs/runbooks/` add a page with these commands:

```bash
# When the logs look weird
LOG=/var/log/app.ndjson
SLG=utilifex-text-processing-structured-log-grep

"$SLG" --count level < "$LOG"

# Then narrow:
"$SLG" --field "service=$BAD_SERVICE" \
       --field 'level=~^(error|fatal)$' < "$LOG"

# Then enumerate top messages:
"$SLG" --field "service=$BAD_SERVICE" \
       --field 'level=~^(error|fatal)$' --count msg < "$LOG" | head -10

# Then sample one:
"$SLG" --field "service=$BAD_SERVICE" --field "msg=$TOP_MSG" < "$LOG" | tail -5
```

That's the entire workflow; on-call should not have to invent it
mid-incident.

## Verification

- A clean log: `--count level` shows `info` dominant; `error` and
  `fatal` zero or low.
- An injected-error log: the same query shows `error` line
  count > 0; subsequent narrowing finds the synthetic message.

## Rollback

The tool is read-only. There's nothing to roll back.

## Anti-patterns

- **Treating it like jq.** It's a *filter*, not a transformer.
  For projections / merges, use `jq` after.
- **`grep error` instead of `--field level=error`.** `error` matches
  rows where the *message* contains "error", common false-match
  on lines like `"msg":"setting up error_handler"`.
- **Counting on `msg`** (the human-readable text) instead of on
  `error_code` (the machine identifier). Messages drift; codes
  are stable.
- **Filtering on a nested JSON field.** Only top-level keys are
  fields; a nested object is compared as its compact JSON text.
  Filter nested fields with `jq` instead, for example
  `jq -c 'select(.http.status == 500)' < /var/log/app.ndjson`.
- **Logfmt lines that start with `{`.** The per-line detector
  treats any line whose first non-blank character is `{` as JSON;
  such a logfmt line fails to parse and is counted in
  `counts.lines_unparseable`. So is a plain-text line with no
  `key=value` pair. The other lines are still filtered and printed,
  and the run exits 2, since an unparsed line might have matched. If
  you control the source, emit NDJSON.
