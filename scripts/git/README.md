# `git`: guide

> Workflow shortcuts for the operations that bite teams every week:
> branch hygiene, safe rebases, signed-commit verification, and
> worktree management.

## What's in here

| Script | What it does |
|---|---|
| [`nuke-merged-branches.sh`](nuke-merged-branches.sh) | Delete local (and optionally remote) branches whose tips are reachable from the base branch. Never touches a branch checked out in any worktree, the base branch, or anything matching a `--protect` pattern. Safe by default (uses `git branch -d`, not `-D`). With `--remote`: fetches the remote first, judges each branch against the remote's base, deletes it with `--force-with-lease` on the commit judged merged (a branch moved since is kept), and never deletes the remote's default branch. A deletion git refuses is reported, the rest still run, and the exit status is 2. |
| [`safe-rebase-onto-main.sh`](safe-rebase-onto-main.sh) (held) | Rebase current branch onto `main` (or any base) with: dirty-tree refusal, optional fetch first (then the rebase goes onto the fetched `REMOTE/BASE`), the base always resolved as a branch (`refs/heads/BASE`, `refs/remotes/REMOTE/BASE`), never a tag of the same name, in-memory conflict pre-flight via `git merge-tree`, abort (exit 1) if conflicts exceed `--max-conflicts`, recovery hints and exit 2 when the rebase stops, optional `--force-with-lease` push (never plain `--force`; a rejected push exits 2). |
| [`signed-commit-verifier.sh`](signed-commit-verifier.sh) (held) | Walk a revision range and bucket every commit into good / untrusted / unsigned / bad / unchecked from git's `%G?` letter. Designed as a CI gate or pre-merge hook. Exit 1 on any policy violation, exit 2 when a signature cannot be checked (a missing key); configurable via `--allow-untrusted` and `--tolerate-unsigned`. |
| [`worktree-helper.sh`](worktree-helper.sh) | Friendly `git worktree` wrapper: `create NAME` makes a sibling worktree at `../<repo>-<NAME>`; `list` shows state (clean/dirty/prunable/bare/unreadable); `clean` prunes dead worktrees and removes the empty directory a pruned worktree left behind; `switch NAME` prints the one `cd` line that enters it, alone on standard output, for `eval "$(worktree-helper.sh switch NAME)"`. |

All four emit the schema-v1 JSON report described in
[`docs/architecture.md`](../../docs/architecture.md), and every one
reads the exit status of each git command it runs: a git failure ends
the run with exit 2 and the reason, never a success.

## Why these four?

These four target the git operations with the highest pain-to-fix
ratio:

- **Branch sprawl**: every multi-developer team accumulates merged
  branches that nobody dares delete in case something is still using
  them. `nuke-merged-branches.sh` is the safe cleanup.
- **Rebase fear**: teams discourage rebasing because they've been
  burned by force-push accidents. `safe-rebase-onto-main.sh` (held) makes
  rebasing feel safe again (lease-only push, conflict pre-flight).
- **Unsigned commits in "must be signed" repos**: codebases that
  *say* they require signed commits often have many unsigned commits
  that crept in. `signed-commit-verifier.sh` (held) is the audit + CI gate.
- **Worktree friction**: `git worktree` is genuinely useful for
  multi-PR review, but the CLI is awkward enough that most people
  don't bother. `worktree-helper.sh` reduces friction to one command.

## Recommended setup

For a team that hasn't yet adopted these:

1. **Branch hygiene first.** Run `utilifex-git-nuke-merged-branches --dry-run`
   on your local. Look at the list. Run for real. Repeat weekly via
   a systemd timer or a quick alias.
2. **Then rebase confidently.** Replace your `git rebase` with
   `utilifex-git-safe-rebase-onto-main --fetch` (held). The conflict pre-flight
   catches most "wait, this is going to be ugly" moments before you
   start. With `--fetch` the rebase goes onto the fetched
   `origin/main`, so a stale local `main` does not matter.
3. **Then adopt commit signing.** Configure git to sign commits
   (`git config commit.gpgsign true`); use
   `utilifex-git-signed-commit-verifier --tolerate-unsigned --since "$(git log -1 --format=%cI HEAD~10)"` (held)
   to monitor without failing on unsigned commits (bad or untrusted
   signatures still fail). Once history has stayed clean for a while,
   drop `--tolerate-unsigned` and wire it into CI.
4. **Then discover worktrees.** `utilifex-git-worktree-helper create review`
   when you need to review a PR without disturbing your current work.
   Keeps your build cache, branch state, and editor session intact.

## Decision: which third-party tool?

[`decision-matrix.md`](decision-matrix.md) compares the modern git
ecosystem: `gh` (GitHub CLI), `lazygit` (TUI), `jj` (jujutsu, a
git-compatible VCS), `tig` (read-only TUI), `delta` (diff renderer), `gitleaks`
(secret scanner), `git-filter-repo` (history rewriting). The scripts
in this category complement these tools rather than replacing them.

## Recipes

- [`recipes/daily-hygiene.md`](recipes/daily-hygiene.md): a 30-second
  morning routine: fetch, prune, nuke merged, audit signing.
- [`recipes/team-workflow.md`](recipes/team-workflow.md): branch
  protection + signed-commit gate in CI for a team that's adopting
  these scripts.
- [`recipes/history-rewrite.md`](recipes/history-rewrite.md): when
  and how to use `git-filter-repo` (and why you should never use
  `git-filter-branch`).

## Universal flags

Every script supports `--help`, `--version`, `--dry-run`,
`--json-report=PATH`, `--log-level=LEVEL`, anywhere before `--`: before or
after `worktree-helper.sh`'s subcommand alike, so
`worktree-helper.sh clean --dry-run` is a dry run. See
[`docs/style.md`](../../docs/style.md#universal-cli-flags).

## Compatibility notes

- `safe-rebase-onto-main.sh` (held) uses `git merge-tree --write-tree
  --name-only` (git 2.38+) for the conflict pre-flight, letting
  merge-tree find the merge bases itself (no `--merge-base`, which
  git 2.38 and 2.39 lack), and on older git the deprecated
  three-argument `git merge-tree`. Which one is read from
  `git merge-tree -h`.
- `--update-refs` (rebase) is detected at runtime from `git rebase -h`
  and skipped on git before 2.38. git 2.43 and earlier apply
  `--autosquash` only to an interactive rebase, so there `fixup!`
  commits are left as they are.
- `nuke-merged-branches.sh` needs git 2.23+ (`%(worktreepath)` of
  `git for-each-ref`), `signed-commit-verifier.sh` (held) git 2.24+
  (`--end-of-options`, so a `--range` value is never read as an
  option), and `worktree-helper.sh` git 2.36+ (`git worktree list
  --porcelain -z`).
- `signed-commit-verifier.sh` (held) reads each commit's signature status
  from git's `%G?` log placeholder, documented in `man git-log`.

## Sources

- [Pro Git book](https://git-scm.com/book): the canonical reference.
- [git-worktree manpage](https://git-scm.com/docs/git-worktree)
- [Atlassian: Merging vs. rebasing](https://www.atlassian.com/git/tutorials/merging-vs-rebasing)
- [`gh` CLI docs](https://cli.github.com/manual/)
- [lazygit](https://github.com/jesseduffield/lazygit)
- [jujutsu (jj)](https://github.com/jj-vcs/jj)
