# `text-processing`: third-party tools decision matrix

> The four scripts in this category are validation/transform glue.
> This matrix picks the bigger pieces of the modern-Unix
> text-processing ecosystem alongside them.

## Quick verdict

- **Use [`ripgrep`](https://github.com/BurntSushi/ripgrep) over
  `grep` everywhere.** Much faster on large trees; respects
  `.gitignore`; UTF-8 by default; packaged by the major
  distributions.
- **Use [`fd`](https://github.com/sharkdp/fd) over `find`** for
  daily filename queries. Modern syntax, sensible defaults,
  `.gitignore`-aware.
- **Use [`mikefarah/yq`](https://github.com/mikefarah/yq) for
  YAML/JSON/XML/TOML/CSV/INI**: Go binary, jq-like syntax,
  multi-format. Avoid `kislyuk/yq` (Python wrapper around jq;
  YAML-read only) unless you specifically want jq-syntax compatibility.
- **Use [`jq`](https://jqlang.github.io/jq/) for arbitrary JSON
  transformation.** The reference. `yq` extends it for
  non-JSON formats.
- **Use [`dasel`](https://github.com/TomWright/dasel)** when you
  need a single binary that handles JSON/YAML/TOML/XML and you
  prefer XPath-ish selectors over jq syntax.
- **Use [`miller`](https://miller.readthedocs.io/) (`mlr`) for
  CSV/TSV/JSON/NDJSON pipelines.** Awk-like, format-aware. The
  swiss-army knife for tabular data; superset of what
  `csv-transform.py` does.
- **Use [`qsv`](https://github.com/dathere/qsv) over `xsv`.**
  `xsv` is unmaintained; `qsv` is the actively-developed Rust
  fork. csvkit is the Python alternative for those who prefer
  Python ergonomics.
- **Use [`gron`](https://github.com/tomnomnom/gron)** for the
  flatten-and-grep workflow when you want a single Go binary.
  The toolkit's `json-flatten.py` (held) does the same job in Python, with a
  `--unflatten` round trip.
- **Use [`jless`](https://jless.io/) for interactive JSON exploration.**
  Vim-keys; great for poking at API responses.
- **Use [`jc`](https://github.com/kellyjonbrazil/jc)** when you
  need to JSONify any-and-every Unix command's output (`ifconfig`,
  `df`, `dig`, `ps`, `mount`, …). Many parsers in one tool.
- **Use [`sd`](https://github.com/chmln/sd)** as a `sed -i` replacement
  with sane regex syntax (Rust regex, no `\\1` escaping nonsense).

## Comparison

### Search / find

| Tool | Replaces | Strengths | Weaknesses |
|---|---|---|---|
| **ripgrep** (`rg`) | `grep` | Fast; gitignore-aware; UTF-8 | Different default behavior than grep |
| **fd** | `find` | Modern flags; gitignore-aware; smart-case | New mental model |
| **grep** (GNU) | n/a | Universal; ubiquitous | Slow on large trees; tricky escapes |
| **find** (POSIX) | n/a | Universal | Hostile UX |
| **ag** (the_silver_searcher) | grep | Fast; largely superseded by rg | Less active |

### JSON / YAML / TOML processors

| Tool | Formats | Syntax | Notes |
|---|---|---|---|
| **jq** | JSON | jq DSL | The reference |
| **mikefarah/yq** (Go) | YAML, JSON, XML, TOML, CSV, INI, properties | jq-like (own DSL) | Single binary; broadest format support |
| **kislyuk/yq** (Python) | YAML (read), JSON | jq syntax via shell-out | Requires jq; YAML-write iffy |
| **dasel** | JSON, YAML, TOML, XML | XPath-ish | One binary; less expressive than jq |
| **gojq** | JSON | jq syntax | jq-compatible Go port; embeddable |
| **jaq** | JSON | jq syntax | Rust port; faster on big inputs |
| **`json-flatten.py` (held)** (this) | JSON in/out (gron-style flat) | flat path = value | Python; round-trips |

### CSV / tabular

| Tool | Strengths | Weaknesses |
|---|---|---|
| **miller** (`mlr`) | Awk-like; CSV/TSV/JSON/NDJSON; streaming; rich aggregates | Learning curve |
| **qsv** | Rust; fast; xsv-compatible flags; actively developed | CSV/TSV-only |
| **xsv** | Predecessor to qsv | Unmaintained: use qsv |
| **csvkit** (Python) | csvcut/csvgrep/csvjson; Python-friendly | Slower than Rust tools on big files |
| **csvtk** | Go; bioinformatics-flavored | Smaller community |
| **xan** | Rust; modern; replaces xsv with extensions | Newer; smaller community |
| **`csv-transform.py`** (this) | Python csv module; safe `--where` (no eval) | Smaller op set than miller |

### JSON exploration / debugging

| Tool | Use for | Notes |
|---|---|---|
| **jless** | interactive JSON pager | Vim-keys; closes the gap that `less` doesn't pretty-print JSON |
| **fx** | interactive JSON | Has a JS-expression mode |
| **jq** | non-interactive transforms | the reference |
| **gron** | grep-able flat JSON | Go binary; `json-flatten.py` (held) covers the same workflow in Python |

### Stream / replacement

| Tool | Replaces | Strengths | Notes |
|---|---|---|---|
| **sd** | `sed -i` | Rust regex; no `\\1`-escape mess | Single binary |
| **awk** | n/a | Field-aware; ubiquitous | The classic |
| **gawk** | n/a | GNU awk; richer than POSIX | Installed by default on many distributions |

### Anything-to-JSON

| Tool | What it does |
|---|---|
| **jc** | JSONifies the output of many Unix commands (ifconfig, dig, df, ps, mount, …). Useful when piping classic-CLI output into a JSON-aware processor. |

## When does a toolkit script overlap with the third-party tool?

| Toolkit script | Overlaps with | Difference |
|---|---|---|
| `config-validator.sh` (held) | `pre-commit-hooks/check-yaml`, `pre-commit-hooks/check-json` | One script for all four formats; auto-detects by extension; emits structured JSON. |
| `csv-transform.py` | miller, qsv, csvkit | Smaller scope (no aggregations / sorting); Python `csv` module; `--where` is sandboxed by design. |
| `json-flatten.py` (held) | gron | Python; round-trips via `--unflatten`. No Go binary required. |
| `structured-log-grep.py` | `jq` for NDJSON, `lnav` for live tailing | Auto-detects NDJSON vs logfmt; safe operator-allowed-list filter; `--count BY` summarization. |

## What this toolkit does not replace

- **The general-purpose tools.** `rg` / `fd` / `jq` / `yq` /
  `miller` are foundational; learn them.
- **A regex IDE.** Use [regex101.com](https://regex101.com/), or
  run `rg` against a sample file.
- **A JSON schema validator.** [`check-jsonschema`](https://github.com/python-jsonschema/check-jsonschema)
  is the right tool.

## Migration triggers

| If you're using… | …and you hit this pain | …switch to |
|---|---|---|
| `grep` recursive | "Too slow on big repos" | `rg` |
| `find . -name` | "Why is this so verbose?" | `fd` |
| `python -m json.tool < file` repeated | "Is this JSON valid? AND YAML?" | `config-validator.sh` (held) |
| `awk -F,` for CSV | "Quoted fields break it" | `csv-transform.py` (small) or `miller` (full) |
| `jq` against deeply-nested JSON | "Just grep all email fields" | `utilifex-text-processing-json-flatten \| rg '\.email = '` (held) |
| `grep error app.log` | "Only level=error AND service=api" | `structured-log-grep.py` |
