# Recipe: wire `hyperfine` + `bench-regression-check` into a CI perf gate

> **Outcome:** every PR that touches the hot path is benchmarked
> against an in-repo baseline. PRs that regress beyond `--max-pct`
> fail with a per-command line item showing baseline → current
> delta.

## Why bother?

You can't see a 10% performance regression eyeballing `time ./bin`.
Hyperfine sees it; CI sees it; humans don't. Codifying the gate
turns "the build is slow now and nobody knows when it started" into
"PR #1234 is the regression."

The three pieces:

1. **Frozen baseline JSON** in the repo (`bench/baseline.json`).
   Updated only by deliberate "now-the-faster-thing-is-the-baseline"
   PRs.
2. **CI step that runs `hyperfine-runner.sh`** to produce a current
   run's JSON.
3. **CI step that runs `bench-regression-check.py`** to compare,
   exiting non-zero on regression.

## Prerequisites

- `hyperfine` available on the runner (`cargo install hyperfine`,
  or distro package).
- A workload that runs deterministically. CPU-noisy machines (laptops
  on battery, autoscaled containers) are a common reason perf gates
  flake; pin the runner where you can.
- utilifex installed on the runner (`bin/install.sh
  --only=performance`), which writes the `utilifex-performance-*`
  launchers to `~/.local/bin`. Its Python scripts run with the
  clone's `.venv`, which needs Python 3.11+.

## Steps

### 1. Pick the workloads

Two or three commands, max. Each must be:

- **Deterministic.** Same input → same elapsed time within a few
  percent.
- **Hot-path-relevant.** "How fast does the compile run?" /
  "How fast does the smoke test run?", not "how fast does --version
  print?".
- **Fast.** Sub-1-second is best. Cap at 30 seconds; long
  benchmarks add CI minutes without proportional signal.

For a Rust CLI as an example: building the binary is too slow;
running the binary against a fixed corpus is right.

### 2. Establish the baseline

```bash
mkdir -p bench
utilifex-performance-hyperfine-runner \
    --command './target/release/mybin --quiet < bench/corpus-1k.txt' \
    --command './target/release/mybin --quiet < bench/corpus-10k.txt' \
    --warmup 3 --min-runs 30 \
    --hyperfine-json bench/baseline.json \
    --markdown-out bench/baseline.md
git add bench/baseline.{json,md}
git commit -m "perf: establish baseline (mybin@$(git rev-parse --short HEAD))"
```

`--min-runs 30` is higher than the script default to make the
baseline tighter. CI runs use the lower default to save minutes.

### 3. Wire the CI gate

The workflow pins its clone to a commit: replace `<commit>` with the full hash of a utilifex commit
you have reviewed. `bin/install.sh` builds the Python scripts'
environment with `uv`, so the job installs `uv` first.

`.github/workflows/perf.yml`:

```yaml
on:
  pull_request:
    paths: ['src/**', 'bench/**']

jobs:
  perf:
    runs-on: ubuntu-24.04
    steps:
      - uses: actions/checkout@v4
      - name: install hyperfine
        run: cargo install --quiet hyperfine
      - name: setup python
        uses: actions/setup-python@v5
        with: { python-version: "3.12" }
      - name: install utilifex
        run: |
          python -m pip install uv
          git clone https://github.com/avitai/utilifex.git "$RUNNER_TEMP/utilifex"
          git -C "$RUNNER_TEMP/utilifex" checkout <commit>
          "$RUNNER_TEMP/utilifex/bin/install.sh" --only=performance
          echo "$HOME/.local/bin" >> "$GITHUB_PATH"
      - name: build release
        run: cargo build --release
      - name: bench
        run: |
          mkdir -p artifacts
          utilifex-performance-hyperfine-runner \
              --command './target/release/mybin --quiet < bench/corpus-1k.txt' \
              --command './target/release/mybin --quiet < bench/corpus-10k.txt' \
              --warmup 3 --min-runs 10 \
              --hyperfine-json artifacts/current.json \
              --markdown-out artifacts/current.md
      - name: regression gate
        run: |
          utilifex-performance-bench-regression-check \
              --baseline bench/baseline.json \
              --current artifacts/current.json \
              --max-pct 10 \
              --json-report=artifacts/regress.json
      - uses: actions/upload-artifact@v4
        if: always()
        with:
          name: bench-results
          path: artifacts/
```

### 4. Update the baseline deliberately

When a PR is *intentionally* a perf change (refactor, optimization),
the right move is:

1. Open the PR; the regression gate fails (CI red).
2. Re-run the benchmark on the new code.
3. Commit the new `bench/baseline.json` in the same PR.
4. Re-run CI; gate passes.

Never sneak baseline updates into unrelated PRs: the whole point of
the gate is that baseline changes are auditable.

The baseline is also the list of what is gated. A command that is in
`bench/baseline.json` but missing from the current run could not be
compared, so the gate exits 2; renaming or removing a benchmark
therefore updates the baseline in the same PR. A new command with no
baseline is a warning, or with `--strict` exits 2 as well.

### 5. Tune the noise floor

If CI flakes red, look at the JSON report:

```bash
jq '[.errors[]]' artifacts/regress.json
```

If you see "12.3%" deltas on a workload that runs in 50ms, you're
at the noise floor of the CI runner. Either:

- Pin a more stable runner (self-hosted, dedicated).
- Increase `--min-runs 30` (longer CI, less variance).
- Raise `--max-pct 15` (accept more noise; weaker gate).
- Set `--noise-threshold-s 0.020` (ignore <20ms absolute changes).

## Verification

- Initial CI run on an unchanged PR is green and shows zero
  regressions.
- A deliberate sleep injected into the hot path turns CI red with a
  `regression '<command>': <base>ms -> <current>ms (+N%)` entry in
  the JSON report's `errors`.
- The workflow run's `bench-results` artifact includes `current.md`:
  reviewers can see the absolute numbers, not just pass/fail.

## Rollback

The gate is opt-in. To remove it, delete the `perf.yml` workflow.
Baselines stay in the repo as a permanent record; harmless if
unused.

## Anti-patterns

- **Treating CI runners as benchmark machines.** They aren't:
  they're shared, frequency-scaled, and contended. The gate detects
  *order-of-magnitude* regressions reliably; sub-5% deltas are noise.
- **Baseline as a moving average.** Don't auto-update the baseline
  on every green run: the regression budget melts away over many
  small steps.
- **One baseline for fifty workloads.** If you have many workloads,
  each gets its own baseline file. Hyperfine cleanly handles
  multi-command JSON, but PRs touching only "feature X" should run
  only "feature X" benchmarks, against a baseline holding only those:
  a baseline command the run leaves out exits 2.
- **Gating on `--max-pct 1`.** No real CI runner is that stable.
  Start at 10%, tighten only if the runner permits.
