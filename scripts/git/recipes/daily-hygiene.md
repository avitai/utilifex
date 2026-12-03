# Recipe: 30-second daily git hygiene

**Uses held scripts.** This recipe uses `signed-commit-verifier.sh` (held), which is held because `--since` stops at the first older commit, so a commit behind a backdated one is not checked.
`bin/install.sh` installs a held script only when given `--include-held`.

> Run this every morning. It takes seconds and prevents the slow
> accumulation of mess that turns a clean repo into a swamp.

## The routine

```bash
# signed-commit-verifier.sh is held, not yet released (its --help says why)
# Fetch, prune, and clean. From your repo's root:
git fetch --all --prune
utilifex-git-nuke-merged-branches --base main
utilifex-git-worktree-helper clean
utilifex-git-signed-commit-verifier \
    --since "$(git log -1 --format=%cI HEAD~30)" \
    --tolerate-unsigned \
    --json-report /tmp/sigs.json
```

What each step does:

1. **`git fetch --all --prune`**: fetch all remotes, drop tracking
   refs for branches deleted upstream. Free, fast, idempotent.
2. **`utilifex-git-nuke-merged-branches`**: delete local branches whose
   tips are reachable from your local `main`. Never touches a branch
   checked out in any worktree, the base branch, or anything matching
   `--protect`, and refuses to run on a dirty working tree. A deletion
   git refuses is reported and makes the exit status 2. `git fetch` does not
   move your local `main`; fast-forward it first (for example
   `git fetch origin main:main` while another branch is checked out).
3. **`utilifex-git-worktree-helper clean`**: prune worktrees whose
   directories were deleted out from under git, and remove the empty
   directory a pruned worktree left behind (no other directory).
   Keeps `git worktree list` honest.
4. **`utilifex-git-signed-commit-verifier` (held)**: rolling 30-commit signing
   audit. With `--tolerate-unsigned`, unsigned commits do not fail it;
   bad or untrusted signatures still do (exit 1), and a signature git
   cannot check, such as one whose GPG key you have not imported,
   exits 2. Drop `--tolerate-unsigned` once your team is fully signed.

## As a shell function

Drop this in `~/.bashrc` or `~/.zshrc`:

```bash
# signed-commit-verifier.sh is held, not yet released (its --help says why)
git-hygiene() {
    git fetch --all --prune || return $?
    utilifex-git-nuke-merged-branches --base "${1:-main}" || return $?
    utilifex-git-worktree-helper clean || return $?
    utilifex-git-signed-commit-verifier \
        --since "$(git log -1 --format=%cI HEAD~30)" \
        --tolerate-unsigned \
        --json-report "/tmp/sigs-$(basename "$PWD").json"
}
```

Now `git-hygiene` (or `git-hygiene develop` for non-main bases) is one
command per morning.

## Pitfalls

- **Branches checked out in another worktree stay.** The script lists
  each one as skipped ("checked out in a worktree") and does not try to
  delete it.
- **Watch the protect list.** If your team uses naming conventions
  for long-lived branches (`release/*`, `wip-*`), pass them as
  `--protect` to the function above:

  ```bash
  utilifex-git-nuke-merged-branches \
      --base main \
      --protect 'release/*' --protect 'wip-*'
  ```

- **Unsigned commits are advisory with `--tolerate-unsigned`.** They
  never make the script exit non-zero; read `counts.unsigned` in the
  JSON report (or the log) to see drift.

## Wiring into pre-commit (optional)

If you want to see the merged branches each time you push, add this
hook entry to `.pre-commit-config.yaml` and install the pre-push hook
with `pre-commit install --hook-type pre-push`:

```yaml
- repo: local
  hooks:
    - id: git-hygiene
      name: list merged branches
      language: system
      entry: utilifex-git-nuke-merged-branches --dry-run --force --base main
      pass_filenames: false
      always_run: true
      verbose: true
      stages: [pre-push]
```

It deletes nothing: `--dry-run` only lists what would go, and `--force`
lets it run on a dirty working tree.
