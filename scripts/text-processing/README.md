# `text-processing`: guide

> Multi-format config validation, CSV transforms, JSON flattening,
> structured-log filtering. Python (run with the clone's own
> environment) + bash; the four shipped here answer:
>
> *Did someone commit broken JSON/YAML/TOML?*
> *Can this CSV be reshaped without a spreadsheet?*
> *Can this nested API response be `grep`ped?*
> *Can NDJSON / logfmt logs be filtered by field?*

## What's in here

| Script | What it does |
|---|---|
| [`config-validator.sh`](config-validator.sh) (held) | Walk a tree (`--path`, default `.`), validate every recognized config file by extension: `.json` (Python; NaN, Infinity and a repeated name are invalid), `.yaml`/`.yml` (Python PyYAML's safe loader; a repeated mapping key is invalid, which yq does not check, so yq is not used), `.toml` (Python `tomllib`), `.xml` (`xmllint`). Exits 1 if any file is invalid; exits 2 if any file could not be checked (its validator missing or failing to run) or a directory could not be read. |
| [`csv-transform.py`](csv-transform.py) | Stream CSV through column transforms: `--select`, `--drop`, `--rename`, `--cast`, `--where COL OP VALUE`. Operators: `=`, `!=`, `=~`, `!~`, `<`, `>`, `<=`, `>=`. `--where` and `--cast` name input columns, whatever `--select`, `--drop` and `--rename` do; a column an option names that the header lacks exits 2. A record with the wrong number of fields exits 2 after the rest are written; `--output` is replaced only after a complete run. **No `eval`**: a closed operator allow-list. |
| [`json-flatten.py`](json-flatten.py) (held) | Convert nested JSON to dotted-path flat lines (gron-style: `.a.b[0] = 1`). Reversible: `--unflatten` reconstructs the structure. Input with a repeated key or NaN, which would not round-trip, exits 2. |
| [`structured-log-grep.py`](structured-log-grep.py) | Filter NDJSON or logfmt log streams by top-level `--field NAME OP VALUE`. Operators: `=`, `!=`, `=~`, `!~`, `NAME~` (non-empty). `--count BY` prints unique-value counts; `--json-out` re-emits matches as NDJSON (JSON input keeps its types; logfmt values are strings). A line that is neither JSON nor logfmt is counted and the run exits 2 after filtering the rest. |

Every script supports `--help`, `--version`, `--dry-run`,
`--json-report=PATH`, `--log-level=LEVEL`.

## Why these four (and not all the obvious tools)?

Left out on purpose: `log-pipeline.sh`, `regex-tester.py`, `any-to-json.sh`. The reasons:

- **`log-pipeline.sh`** would be a thin `rg → jq` wrapper; no
  value-add over the raw pipe.
- **`regex-tester.py`** duplicates online regex testers such as
  [regex101](https://regex101.com/).
- **`any-to-json.sh`** would re-wrap [`jc`](https://github.com/kellyjonbrazil/jc),
  which already JSONifies the output of many Unix commands. Use
  `jc` directly; the decision matrix covers it.

The four shipped here cover **the validation / transform / flatten /
grep** quadrants of structured-data wrangling without overlap.

> **No `eval()` in any filter.** Both `csv-transform.py`'s `--where` and
> `structured-log-grep.py`'s `--field` use a closed allow-list of
> operators. Arbitrary-expression filtering belongs to
> [`miller`](https://miller.readthedocs.io/), [`jq`](https://jqlang.github.io/jq/),
> or [`xan`](https://github.com/medialab/xan).

## Recommended adoption sequence

Commands on this page use the names `bin/install.sh` gives the
scripts, `utilifex-text-processing-<name>`.

1. **First: `config-validator.sh` (held) as a pre-commit hook.** Catches
   broken JSON/YAML/TOML before the diff lands. Recipe:
   [`pre-commit-config-lint.md`](recipes/pre-commit-config-lint.md).
2. **First "shape this CSV": `csv-transform.py`.** Streams; works
   on multi-GB files. Recipe:
   [`csv-pipeline.md`](recipes/csv-pipeline.md).
3. **First "what's in this nested JSON?": `json-flatten.py` (held).** Pipe
   to `grep`/`rg` for fast exploration; pipe back through
   `--unflatten` to rebuild the JSON.
4. **First incident: `structured-log-grep.py`.** Tail your NDJSON
   logs through it during triage. Recipe:
   [`ndjson-incident-triage.md`](recipes/ndjson-incident-triage.md).

## Universal flags & contracts

- `--json-report=PATH` writes a schema-v1 JSON report. Same shape
  as every other category.
- `--dry-run` prints what would happen without validating /
  filtering / writing.

## Universal escape hatches

- `utilifex-text-processing-config-validator --include-pattern '*.yaml'` (held) to focus on one
  format.
- `utilifex-text-processing-csv-transform --where 'count<=10'` for
  sub-N filtering; combine with `--cast count=int`.
- `utilifex-text-processing-json-flatten --unflatten` (held) round-trips
  back to JSON; use it to reconstruct after `sed`-style edits on
  flat lines.
- `utilifex-text-processing-structured-log-grep --field 'msg=~timeout' --count service`
  finds which service produces the most timeouts.

## See also

- [`decision-matrix.md`](decision-matrix.md): ripgrep, fd, jq vs
  yq vs dasel, mikefarah/yq vs kislyuk/yq, miller vs xsv vs csvkit
  vs xan, jc, gron, jless, sd.
- [`recipes/pre-commit-config-lint.md`](recipes/pre-commit-config-lint.md):
  wire `config-validator.sh` (held) into your repo's pre-commit hooks.
- [`recipes/csv-pipeline.md`](recipes/csv-pipeline.md): compose
  `csv-transform.py` with `awk` / `miller` for richer pipelines.
- [`recipes/ndjson-incident-triage.md`](recipes/ndjson-incident-triage.md):
  turn `structured-log-grep.py` into a quick triage script.
