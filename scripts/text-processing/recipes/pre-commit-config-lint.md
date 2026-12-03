# Recipe: wire `config-validator.sh` (held) into pre-commit

**Uses held scripts.** This recipe uses `config-validator.sh` (held), which is held because duplicate keys in a mapping reached only through a YAML merge pass, and a symlinked file is skipped without a word.
`bin/install.sh` installs a held script only when given `--include-held`.

> **Outcome:** every JSON / YAML / TOML / XML config file in your
> repo is validated on `git commit`. Bad files never reach `main`.

## Why bother?

A YAML file that's syntactically broken makes the deploy fail at
the worst possible moment: usually with a stack-trace from
whatever consumes it, two layers removed from the file's author.
A fast hook catches it at commit time instead.

`pre-commit-hooks/check-yaml` and friends do this for individual
formats. `config-validator.sh` (held) does all four formats in one shot,
picks the validator by file extension, and emits structured JSON
output suitable for CI artifacts.

## Prerequisites

- `pre-commit` installed (`pipx install pre-commit` or `uv tool
  install pre-commit`).
- utilifex installed with `bin/install.sh --include-held` on the developer
  machines, which writes the `utilifex-text-processing-config-validator` (held)
  launcher into `~/.local/bin` (on your `PATH`).
- The clone's Python environment, built by `uv sync --locked`: the script
  reads JSON, YAML (with PyYAML) and TOML (with `tomllib`) under the
  clone's own `.venv/bin/python`, never a `python3` on `PATH`, and exits 2
  when that environment or PyYAML is missing (`yq` is not used: it does
  not refuse a repeated mapping key).
- For XML: `libxml2-utils` (`xmllint`) installed.

## Steps

### 1. Add the hook

`.pre-commit-config.yaml` (append):

```yaml
# config-validator.sh is held, not yet released (its --help says why)
- repo: local
  hooks:
    - id: validate-configs
      name: validate JSON / YAML / TOML / XML
      language: system
      entry: utilifex-text-processing-config-validator
      args: ['--path', '.']
      files: '\.(json|ya?ml|toml|xml)$'
      pass_filenames: false
```

Notes:

- `pass_filenames: false` is intentional: the script walks
  `--path .` and finds files itself. (Pre-commit by default
  passes the changed-file list as positional args, which the
  script rejects as unknown arguments.)
- The `files:` regex limits the hook to commits that *touch*
  config files; it doesn't restrict what the validator scans.

### 2. Test locally

```bash
pre-commit run --all-files validate-configs
```

A green run reads:

```text
validate JSON / YAML / TOML / XML.....................................Passed
```

A failure reads:

```text
validate JSON / YAML / TOML / XML.....................................Failed
- hook id: validate-configs
- exit code: 1
<timestamp> [WARN] FAIL ./config/broken.yaml: <first parser error line>
```

Exit code 2 instead means a file could not be checked: a line reads
`UNCHECKED <file>: ...` and names what was missing (`xmllint`, or
the clone's environment, which `uv sync --locked` in the clone makes)
or a directory the scan could not read. Install the validator rather than skipping the
file: an unchecked file is not a valid one.

### 3. Wire CI to also run it

The workflow pins its clone to a commit: replace `<commit>` with the full hash of a utilifex commit
you have reviewed.

`.github/workflows/lint.yml`:

```yaml
# config-validator.sh is held, not yet released (its --help says why)
- name: fetch utilifex
  run: |
    pip install uv
    git clone https://github.com/avitai/utilifex.git "$RUNNER_TEMP/utilifex"
    git -C "$RUNNER_TEMP/utilifex" checkout <commit>
    # The validator reads JSON, YAML and TOML under the clone's interpreter.
    (cd "$RUNNER_TEMP/utilifex" && uv sync --locked)
- name: validate configs
  run: |
    "$RUNNER_TEMP/utilifex/scripts/text-processing/config-validator.sh" \
        --path . \
        --json-report=config-lint.json
- uses: actions/upload-artifact@v4
  if: always()
  with:
    name: config-lint
    path: config-lint.json
```

### 4. Tune the file-set

If your repo has third-party JSON/YAML you don't want to validate
(vendored test fixtures, Helm chart upstreams), narrow the scan
with `--path` and `--include-pattern`. The pattern is a file-name
glob (matched with `find -name`), so it cannot contain `/`:

```bash
# config-validator.sh is held, not yet released (its --help says why)
utilifex-text-processing-config-validator \
    --path config \
    --include-pattern '*.yaml'
```

The script already skips `.git`, `node_modules`, `.venv`, `venv`,
`__pycache__`, `site`, `.ruff_cache`, `.pytest_cache`. To skip
more, edit `SKIP_DIRS` in the script.

## Verification

- A clean repo: `pre-commit run --all-files validate-configs` is
  green.
- Inject a broken file: the hook fails on commit *and* CI fails on
  push.
- The CI artifact contains `errors[]` with the parser's first
  error line.

## Rollback

Remove the hook entry from `.pre-commit-config.yaml`. The script
changes nothing in the repository it scans.

## Anti-patterns

- **Treating it as a security tool.** It validates *syntax*, not
  schema or trust. Use [`check-jsonschema`](https://github.com/python-jsonschema/check-jsonschema)
  for schema validation.
- **Letting it validate megabyte-scale generated files.** Skip
  them via `SKIP_DIRS`; pre-commit re-runs on every relevant
  commit.
- **Including binary YAML/JSON exports** (Kubernetes secret
  outputs, etc.). Keep them outside the scanned `--path`, or skip
  their directory via `SKIP_DIRS`.
- **Disabling it for "just this commit".** If a config file is
  legitimately incomplete, mark it `*.yaml.partial` (not in the
  validator's pattern list).
