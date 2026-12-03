# `git`: third-party tools decision matrix

> The four scripts in this category complement, not replace, the
> modern git ecosystem. This matrix is for choosing which of those
> tools to install.

## Quick verdict

- **Install [`gh`](https://cli.github.com/) first** if you use
  GitHub. PR creation, issue triage, and Actions queries all become
  scriptable.
- **Install [`lazygit`](https://github.com/jesseduffield/lazygit)** if
  you live in the terminal and rebase / cherry-pick frequently. It
  doesn't replace git: it makes the dangerous operations feel safe.
- **Install [`gitleaks`](https://github.com/gitleaks/gitleaks) as a
  pre-commit hook** on every repo that's ever had a credential checked
  in. Pair with the toolkit's `signed-commit-verifier.sh` (held) and you've covered
  most "secrets and signatures" governance.
- **Install [`delta`](https://github.com/dandavison/delta)** if you
  read more than 10 minutes of `git diff` per day. It's a small
  config change for a large quality-of-life improvement.
- **Try [`jj` (jujutsu)](https://github.com/jj-vcs/jj)** if you've
  outgrown git's mental model. It's git-compatible (operates on the
  same `.git` repos) so the cost of trying is low.
- **`tig`** is fine but `lazygit` covers most of its use cases with a
  more modern UX.
- **`git-filter-repo`** when you have to rewrite history. Never use
  `git-filter-branch` (the git documentation recommends against it:
  slow and error-prone).

## Comparison

| Tool | Replaces | Strengths | Weaknesses |
|---|---|---|---|
| **`gh`** | manually opening github.com | First-class PR/issue/Actions; Tab-completion; `--json` output with `--jq` filters | GitHub-only |
| **`lazygit`** | partially: `git add -p`, `git rebase -i`, `git stash` | Visual rebases; safe interactive cherry-picks; great `add -p` UX | Another binary |
| **`jj`** | `git` itself for daily ops (still uses git's storage) | First-class conflicts; operation log with undo; cleaner branchless model | Smaller community; some workflows lag git |
| **`tig`** | `git log --graph` reading | Lightweight, no config needed | Read-mostly; lazygit covers same uses |
| **`delta`** | the default diff renderer | Side-by-side diff with syntax highlight; line-level word diff | Configuration boilerplate; slightly slower |
| **`gitleaks`** | manual greps for secrets | Pre-commit + CI integration; large rule library | False-positive tuning takes time |
| **`git-filter-repo`** | `git-filter-branch` | Far faster; safer defaults | Single-shot tool; not a daily driver |
| **`git absorb`** | `git commit --fixup` workflows | Auto-routes new changes to the matching old commit | Niche; only useful with a stack of WIP commits |

## How they compose with `utilifex`'s scripts

| `utilifex` script | Pairs well with | Why |
|---|---|---|
| `nuke-merged-branches.sh` | `gh pr list --state merged` | Validate the local-merge claim against the actual GitHub merge state. |
| `safe-rebase-onto-main.sh` (held) | `lazygit` | Use this script for the bulk rebase; drop into `lazygit` if conflicts need interactive resolution. |
| `signed-commit-verifier.sh` (held) | `gitleaks`, `commitlint` | Three orthogonal commit-policy gates: signed, secret-free, well-formatted. |
| `worktree-helper.sh` | `gh pr checkout` (in a fresh worktree) | `utilifex-git-worktree-helper create review-42`, then `gh pr checkout 42` and `gh pr review` inside the new worktree. |

## When to migrate to `jj`

If you find yourself doing several of these regularly, `jj` is worth
the half-day learning curve:

- Frequent merge conflicts during rebase: jj's first-class conflict
  representation eliminates "was this already resolved?" stress.
- Long rebases of 10+ commits: jj's operation log lets you undo any
  step.
- Large stacks of WIP commits: jj's branchless workflow handles
  these natively (no `git rebase -i` choreography).

`jj` operates on a regular git repo; you can mix and match with
git-using teammates. Start with one repo, see how it feels.

## What this toolkit does not recommend

- **`git-flow`**: heavy ceremony, doesn't match modern small-PR workflows.
- **`hub`**: superseded by `gh`.
- **`fugitive` (Vim)**: great if you live in Vim, but binds you to one
  editor; lazygit is editor-agnostic.

## Sources

- [Pro Git](https://git-scm.com/book): canonical reference.
- [GitHub CLI manual](https://cli.github.com/manual/)
- [Introducing Jujutsu](https://github.com/jj-vcs/jj/blob/main/docs/tutorial.md)
