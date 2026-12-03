# `lib/`: shared shell helpers

Every shell script in this repository sources the helpers in `lib/bash/`.
The Python helpers live in `src/utilifex/`, so the standard `src/` layout
works with `uv` and `hatchling` editable installs (see
[ADR 0001](https://github.com/avitai/utilifex/blob/main/docs/adr/0001-python-package-layout.md)).
Both carry the conventions every script follows, so a new script generated
by `bin/new-script` starts out following them.

## Structure

```text
utilifex/
├── bin/                     # install.sh, new-script, check-deps, find-script,
│                            # gen-index, threat-model-check, job
├── lib/
│   ├── bash/                # Sourced helpers: every shell script uses these
│   │   ├── log.sh           # log_init, note/warn/die/fail/record_error/debug/log, level filtering, log file
│   │   ├── portable.sh      # have/require, GNU-vs-BSD shims (sed -i, stat, wc), hash fallbacks, parse_size,
│   │   │                    # path_operand, physical_path/overlap_refusal, timeout_command, is_integer;
│   │   │                    # the clock and hash_key hold their command's output to its shape;
│   │   │                    # is_local: remote when a colon has no / before it, as rsync and rclone read it
│   │   ├── traps.sh         # ERR/HUP/INT/TERM/PIPE handlers and a cleanup stack of commands (cleanup_push)
│   │   ├── files.sh         # collect_files (find -H, NUL-separated; sort's output held to find's listing),
│   │   │                    # output_check, output_begin/output_commit
│   │   ├── sampling.sh      # A sample every INTERVAL seconds for DURATION, with no clock read
│   │   ├── git.sh           # The work-tree, repository, remote and clean-tree checks
│   │   ├── dryrun.sh        # `xrun`: print or run depending on $DRY_RUN (named to avoid bats' `run`);
│   │   │                    # dry_run_validate: DRY_RUN is 1, 0, empty or unset
│   │   ├── json.sh          # JSON report writer (needs no `jq`)
│   │   ├── args.sh          # Universal flag parser (-h, --version, --dry-run, ...), read anywhere before --
│   │   │                    # (args_stop_at_first_operand for a command wrapper); option and number checks;
│   │   │                    # a held script's --help and run say it is held
│   │   ├── headers.sh       # header_field: a script's header, read as headers.py reads it; header_status:
│   │   │                    # the release status, a missing or misspelt one an error, never either state
│   │   ├── targets.sh       # parse_host_port: host:port, host and [v6addr]:port targets; remote_refusal and
│   │   │                    # require_remote: no host, user or remote name beginning with - reaches ssh
│   │   └── template.sh      # A script skeleton that sources all of the above
│   └── README.md            # This file
└── src/utilifex/            # Python package
    ├── __init__.py
    ├── cli.py               # Typer base for Python scripts: the universal flags, fail, record_error,
    │                        # and ScriptApp: HUP/INT/TERM exit 130, an internal error exit 2;
    │                        # a held script's --help and run say it is held
    ├── conditions.py        # split_condition: NAME<op>VALUE filter and matcher arguments
    ├── deps.py              # The commands each script names in its header, and whether they are installed;
    │                        # DEVELOPMENT_PREREQUISITES, which make setup-check checks
    ├── files.py             # replace_on_success: an output written whole or not at all;
    │                        # check_destination, input_problem
    ├── headers.py           # Reads the script headers, for every tool that needs them; status_problems,
    │                        # release_status (the runtimes' reader of the status)
    ├── log.py               # Logging set-up matching log.sh
    ├── portable.py          # OS detection, command discovery, path helpers; is_local and remote_refusal
    │                        # as portable.sh and targets.sh decide them
    ├── redirects.py         # credential_safe_opener: HTTP redirects that keep credentials in their origin
    ├── proc.py              # Runs commands with logging, honouring --dry-run
    ├── report.py            # JSON report builder, the same fields as json.sh
    └── job/                 # The machine-sharing job tool behind bin/job
```

## JSON report schema (v1)

`lib/bash/json.sh` and `src/utilifex/report.py` write the same fields:
`schema_version`, `name`, `category`, `version`, `started_at`, `ended_at`,
`duration_seconds`, `exit_code`, `status`, `host`, `os`, `user`,
`log_file`, `params` (string to string), `counts` (string to a whole
number from -(2^63 - 1) to 2^63 - 1; both writers refuse anything else),
`errors` and `warnings` (lists of strings). `status` is one of `success`,
`failure`, `partial`, `dry-run`, `running` and `unknown`.
`tests/lib/test_report_parity.py` writes a report from each language and
checks that both have the same keys and the same values for `name`,
`category`, `status`, `exit_code`, `params`, `counts` and `warnings`.

## Versioning of helpers

The helpers are versioned with the repository (`VERSION` at the root). A
breaking change to the report schema raises the schema version constant in
both languages, and any breaking change to a helper is marked **Breaking**
in `CHANGELOG.md`.

## See also

- [`docs/style.md`](https://github.com/avitai/utilifex/blob/main/docs/style.md): code style for shell and Python.
- [`docs/architecture.md`](https://github.com/avitai/utilifex/blob/main/docs/architecture.md): the layout and the helper APIs.
- [`docs/dependencies.md`](https://github.com/avitai/utilifex/blob/main/docs/dependencies.md): the commands each category's scripts use.
