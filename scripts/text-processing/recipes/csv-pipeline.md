# Recipe: compose `csv-transform.py` with `awk` / `miller`

> **Outcome:** you have a vocabulary of small, testable CSV
> transforms (select, rename, cast, filter) and you compose them
> into pipelines that scale to multi-GB files without loading
> them into memory.

## Why bother?

A spreadsheet works for small files. `pandas` works until the
file is bigger than RAM. The CLI pipeline works at any size:

```text
input.csv | select cols | filter rows | cast types | output.csv
```

`csv-transform.py` is one composable step in that pipeline. It's
deliberately small: for aggregations / sorts / joins, reach for
[`miller`](https://miller.readthedocs.io/) or
[`qsv`](https://github.com/dathere/qsv).

## Prerequisites

- utilifex installed with `bin/install.sh`, which writes the
  `utilifex-text-processing-csv-transform` launcher into
  `~/.local/bin`; it runs the script with the clone's own
  environment.
- A CSV-flavored input (UTF-8, comma-separated, RFC 4180).

## Steps

### 1. Inspect the schema

```bash
head -1 input.csv | tr ',' '\n' | nl
# 1  id
# 2  name
# 3  email
# 4  age
# 5  signup_date
# 6  ...
```

### 2. Pick columns + filter

```bash
utilifex-text-processing-csv-transform \
    --select id,name,email,age \
    --where 'age>=18' \
    --cast age=int \
    --input input.csv \
    --output adults.csv
```

Reads (the script applies cast, filter, select, drop and rename
in that order, whatever the order on the command line):

- `--cast age=int` normalises the age to an integer (`18.0`
  becomes `18`; a non-numeric value becomes empty, and the report's
  `counts.cast_failures` says how many did).
- `--where 'age>=18'` filters rows numerically. `--where` and
  `--cast` name input columns, so they may test a column that
  `--select` leaves out.
- `--select` keeps four columns in that order.

A column any option names must be in the input's header row, or the
run exits 2 before reading a record. A record with too many or too
few fields is left out and named in the report's `errors`; the rest
are written and the run exits 2.

### 3. Compose with `awk` for line-level transformations

`csv-transform.py` is column-aware. For row-level math, pipe
through `awk` (plain `-F,` splitting assumes no quoted commas in
these columns):

```bash
utilifex-text-processing-csv-transform \
    --select user_id,event,bytes \
    --cast bytes=int \
    --input traffic.csv \
| awk -F, 'NR==1 {print "user_id,bytes"; next}
           {sum[$1]+=$3} END {
             for (u in sum) print u","sum[u]
           }' > per-user-bytes.csv
```

(The awk part aggregates by user; `csv-transform.py` doesn't.)

### 4. Compose with `miller` for richer ops

When you need joins, sorts, group-by, or category aggregations:

```bash
utilifex-text-processing-csv-transform --select user_id,event,bytes --cast bytes=int < traffic.csv \
| mlr --csv stats1 -a sum,count -f bytes -g user_id \
| mlr --csv sort -nr bytes_sum
```

### 5. Pipeline it in a Makefile

```makefile
adults.csv: input.csv
 utilifex-text-processing-csv-transform \
     --select id,name,email,age \
     --where 'age>=18' \
     --cast age=int \
     --input $< \
     --output $@
```

Recipe lines in a Makefile must start with a tab character; the
indented lines above stand for tabs. The script writes `--output`
to a temporary file and renames it into place only after a complete
run, so a failed run leaves the old target as it was.

### 6. Use regex for free-form filtering

```bash
# Email ends with @example.com:
utilifex-text-processing-csv-transform --where 'email=~@example\.com$' < users.csv
# Email does NOT end with @internal:
utilifex-text-processing-csv-transform --where 'email!~@internal$' < users.csv
```

## Verification

- Row counts add up: `wc -l input.csv adults.csv` shows fewer
  rows in `adults.csv`.
- Columns dropped: `head -1 adults.csv` shows only the selected
  set.
- Type-cast worked: `awk -F, 'NR>1 && $4 !~ /^[0-9]+$/' adults.csv`
  prints nothing (every `age` is a whole number).

## Rollback

The script writes to stdout or to the `--output` file and never
touches its input, so there's nothing to roll back unless you
overwrote the input. Never point `--output` or a `>` redirection
at the input file.

## Anti-patterns

- **`--output input.csv`** (overwriting the input). The input is
  replaced only after a complete run, but the original is then gone;
  write to a new file and compare first.
- **Trying to do aggregations with `--where`.** `--where` is
  per-row; for sum/count/mean, use `miller stats1` or `awk`.
- **Skipping `--cast` and trying to numeric-`--where`.** Without
  `--cast`, every value is a string; numeric ops (`>`, `<`, etc.)
  still work because the script casts both sides to float, but
  a value that isn't numeric silently fails the test and the row
  is dropped.
  Cast explicitly to make the schema obvious.
- **`--rename` before `--where`.** `--where` runs against
  pre-rename column names so users can match the input schema;
  use the original name in `--where`.
