# Architecture

## Repository layout

```text
utilifex/
├── bin/               # The repository's own tools: install.sh, new-script, check-deps,
│                      # find-script, gen-index, threat-model-check, job
├── docs/              # This site (mkdocs-material)
├── lib/
│   └── bash/          # Sourced helpers: every shell script uses these
├── src/utilifex/      # Python package: the helpers the Python scripts import
│   └── job/           # The machine-sharing job tool behind bin/job
├── scripts/           # 13 categories of runnable scripts
└── tests/             # bats and pytest
```

Three rules govern this layout:

1. **`bin/` holds only entry points.** Library code stays under `lib/bash/`
   (shell) or `src/utilifex/` (Python).
2. **The shell and Python helpers agree where they overlap:** the log level
   names and the JSON report. `tests/lib/test_report_parity.py` checks the
   report (see [below](#json-report-schema-v1)).
3. **Categories are independent.** Scripts share code only through the
   helper libraries; no script sources or imports another. A defect in one
   script therefore stays in that script.

## Helper APIs

### Bash (`lib/bash/`)

Every helper guards against being sourced twice with an
`_UTILIFEX_*_LOADED` flag, so a script can source the same helper more than
once without side effects.

| Helper | Public API |
|---|---|
| `log.sh` | `log_init [NAME]` (under `$LOG_DIR`, by default `$XDG_STATE_HOME/utilifex/logs`; a relative `LOG_DIR` is ignored; appended to; never fails: a time `date` does not give leaves the run logging to the console, with one WARN, and a line without a time), `log_level_known LEVEL`, `debug`, `note`, `warn`, `die`, `fail MESSAGE [STATUS]`, `record_error MESSAGE`, `log` |
| `portable.sh` | `have`, `require`, `path_operand VAR PATH`, `physical_path PATH`, `overlap_refusal SRC DST`, `timeout_command`, `is_integer`, `now_iso`, `now_epoch`, `hash_key` (each of the three holds its command's output to its shape, a UTC time, a whole number, a hexadecimal digest, and returns 1 saying why when it is not), `is_local` (remote when a colon has no `/` before it, as rsync and rclone read a path), `either_is_remote`, `os_kind`, `sed_inplace`, `file_mode`, `file_size`, `file_mtime`, `count_lines`, `parse_size SIZE`; refuses a bash older than 4.3 |
| `traps.sh` | `trap_init`, `cleanup_push CMD [ARG...]` (stored word for word, run without `eval`), `cleanup_run`; an unexpected command failure exits 2, `HUP`, `INT` and `TERM` 130 (the report written as a failure), a closed standard output (`PIPE`) 141; the handlers act only in the shell that called `trap_init` |
| `files.sh` | `collect_files ARRAY ERRORS DIR [TEST...]` (`find -H` on `path_operand DIR`; a missing or non-directory DIR returns 1, and so does a `sort` that prints anything but the entries `find` listed, in byte order), `output_check DEST`, `output_begin VAR DEST`, `output_begin_partial VAR DEST`, `output_commit TMP DEST`, `output_commit_partial TMP DEST` (an empty series is never renamed over DEST) (a replaced file keeps its mode; a directory, a symbolic link, a file that is not a regular one or a missing or unwritable directory at DEST is refused) |
| `sampling.sh` | `sampling_validate DURATION INTERVAL`, `sampling_run DURATION INTERVAL CALLBACK` |
| `git.sh` | `git_require_work_tree`, `git_require_repository`, `git_require_remote NAME`, `git_tree_is_clean` (reads `git status --porcelain=v2 --branch`, whose branch header a clean tree prints too) |
| `dryrun.sh` | `dry_run_validate`, `xrun CMD ...`, `would_run`, `dry_run_banner` |
| `json.sh` | `report_init`, `report_set_param`, `report_set_count`, `report_add_error`, `report_add_warning`, `report_finalize`, `report_emit PATH`, `json_escape` |
| `args.sh` | `args_value_options OPTION...`, `args_stop_at_first_operand`, `args_parse_common "$@"` (universal flags anywhere before `--`, or before the first operand in a script that declared `args_stop_at_first_operand`, never as another option's value; marks a held script in its `--help` and with one WARN line, and exits 2 naming the file for a header whose `Status` is missing or neither `released` nor `held`; refuses a `DRY_RUN` that is not 0 or 1 and an unusable `--json-report` path before any work), `args_print_version`, `require_value "$@"`, `require_choice NAME VALUE CHOICE...`, `require_integer NAME VALUE [MIN [MAX]]`, `is_number`, `require_number NAME VALUE`, `severity_rank LEVEL`; sets `$ARGS_REMAINING` |
| `headers.sh` | `header_field VAR FILE FIELD`: a field of a script's header, by the rule `src/utilifex/headers.py` reads it; `header_status STATUS REASON FILE`: the release status, the one reader `args.sh` and `bin/install.sh` use, as `release_status` in `headers.py` is for `utilifex.cli` |
| `targets.sh` | `parse_host_port TARGET [DEFAULT_PORT]`; sets `$TARGET_HOST` and `$TARGET_PORT`; `remote_refusal SPEC` and `require_remote OPTION SPEC`: the host, user or remote name of a remote path handed to ssh, rsync, rclone, restic or borg, refused when it begins with `-` or holds a character `parse_host_port` refuses (`utilifex.portable.remote_refusal` for Python) |
| `template.sh` | A script skeleton that sources every helper above. |

### Python (`src/utilifex/`)

```python
from utilifex.cli import (
    DryRun, JsonReport, LogLevel, ShowVersion,
    build_app, fail, finalize_report, get_context, prepare_context, record_error,
)
from utilifex.conditions import split_condition
from utilifex.deps import check_deps, entries, missing_required
from utilifex.headers import parse_header, read_script, scripts, status_problems
from utilifex.log import configure, get_logger
from utilifex.portable import have, now_iso, os_kind, require, script_dir
from utilifex.proc import ProcessError, is_dry_run, run
from utilifex.report import SCHEMA_VERSION, Report
```

`src/utilifex/job/` is the `utilifex-job` command; its entry point is
`utilifex.job.cli.main`. The package declares it as its one console script
(`[project.scripts]` in `pyproject.toml`), so `pip install utilifex`
installs it; in a clone `bin/job` runs the same function, and
`bin/install.sh` installs it under the same name.

Pyright checks `src/`, `tests/` and `scripts/` in strict mode. The tests must cover at
least 80% of `src/utilifex/`, branches included.

## JSON report schema (v1)

A script run with `--json-report=PATH` writes this shape to `PATH`:

```json
{
  "schema_version": 1,
  "name": "ultra_copy",
  "category": "file-transfer",
  "version": "0.1.0",
  "started_at": "2026-04-27T10:30:00Z",
  "ended_at": "2026-04-27T10:35:01Z",
  "duration_seconds": 301,
  "exit_code": 0,
  "status": "success",
  "host": "build-host",
  "os": "linux",
  "user": "deploy",
  "log_file": "/home/me/.local/state/utilifex/logs/ultra_copy_20260427_103000.log",
  "params":   { "src": "/data/", "dst": "/backup/" },
  "counts":   { "files": 12345, "bytes": 8675309 },
  "errors":   [],
  "warnings": []
}
```

`status` is one of `success | failure | partial | dry-run | running | unknown`.

The schema version is `_UTILIFEX_REPORT_SCHEMA_VERSION` in
`lib/bash/json.sh` and `SCHEMA_VERSION` in `utilifex.report`. A breaking
change raises both and is marked **Breaking** in `CHANGELOG.md`.

`tests/lib/test_report_parity.py` writes a report from each language for
the same inputs and checks that:

- both have the same top-level keys;
- `schema_version` is `1` in both;
- `name`, `category`, `status`, `exit_code`, `params`, `counts` and
  `warnings` are equal;
- `errors` is empty in both after a successful run;
- `counts` values are whole numbers in both; `report_set_count` and `Report.set_count` refuse anything else.

## Dependencies on system commands

Each script names the commands it needs in its header: `Deps-Required` and
`Deps-Optional`. `bin/check-deps` reads them through `utilifex.deps` and
reports, for every command, whether it is on `PATH`; it does not check
versions. It exits 1 when a required command is missing, unless given
`--no-fail-on-missing`.

## Discovery

Every script starts with a header of seven fields: `Purpose`, `Tags`,
`Deps-Required`, `Deps-Optional`, `OS`, `Status` and, for a held script,
`Held-Reason`; a shell script that runs code under the clone's interpreter
adds `Python-Environment: required` (see the
[style guide](style.md#required-header)). One reader,
`src/utilifex/headers.py`, parses it for `find-script`, `gen-index`,
`threat-model-check` and `check-deps`, and looks for it in the first 60
lines of a script; `lib/bash/headers.sh` reads it by the same rule for the
shell library and `bin/install.sh`.

## Release status

`Status: released` marks a script that is ready to rely on; `Status: held`,
with a `Held-Reason`, one that is not.
A held script stays in the repository, its tests run in CI, and it is marked
wherever it is offered: its `--help` and every run say it is held
(`args_parse_common` for shell, `utilifex.cli` for Python, each reading the
running script's own header), `bin/install.sh` leaves it out unless given
`--include-held` and removes a launcher it wrote for it before it was held, `bin/gen-index` lists it under "Held, not yet released",
`bin/find-script` shows and filters the status, and a repository test fails
when a page, a template, another script's help or the Makefile's names it
without saying it is held. A `Status` that is missing or is neither value is
an error naming the file in all three readers (the shell and Python runtimes
and `bin/install.sh`), never read as either state. The
[style guide](style.md#release-status) has the rules and the
[contributing guide](development/contributing.md#from-held-to-released) how
a script is released.

The per-category pages under `docs/per-category/<category>.md` are generated
from the same headers by `bin/gen-index`. Edit the script header, not the
page, and run `make gen-index`.

## Why `src/utilifex/` and not `lib/python/`

Putting the Python package at `lib/python/utilifex/`, beside the shell
helpers, would keep both helper trees in one place. With hatchling, the
mappings for that location either build an empty wheel or, with
`force-include`, copy the files at build time, so an editable install does
not follow edits to the source. The standard `src/` layout works with an
editable install as it is. See
[ADR 0001](adr/0001-python-package-layout.md).

## What is deliberately left out

- **No backward-compatibility shims.** Before 1.0, a helper is renamed or
  the schema version raised rather than keeping two APIs side by side.
- **No cross-script imports.** Scripts are self-contained; shared code
  lives in `lib/bash/` or `src/utilifex/`.
- **No bash 3.** macOS's stock `/bin/bash` is 3.2, and the helpers use
  `local -n` name references, which need bash 4.3.
  [Dependencies](dependencies.md#bash) says how to install a newer bash on
  macOS.
