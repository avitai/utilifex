# Recipe: rewriting git history safely

> History rewriting is a one-way ticket. Practice on a clone first
> and **always** keep an unrewritten copy somewhere until you've
> verified the result.

## When to rewrite

Reasonable cases:

- Removing an accidentally-committed secret or large file from the
  whole history (the past `git rm` doesn't help: the blob is still
  in the pack).
- Migrating away from a contributor's email address that's been
  retired.
- Surgical removal of a file with the wrong license that crept in.

Cases where rewriting is the wrong tool:

- "Clean up the last 5 commits before merging." → Use
  `git rebase -i` or `lazygit`. Don't rewrite the rest of history.
- "Undo a bad commit that's already on main." → `git revert`.
- "Someone pushed an embarrassing typo." → leave it.

## The right tool: `git-filter-repo`

The git documentation says use of `git-filter-branch` **is not
recommended** and
[points to `git-filter-repo`](https://git-scm.com/docs/git-filter-branch#_warning)
instead, because filter-branch:

- runs far slower on real repos;
- has dangerous defaults (e.g. doesn't update tags or refs);
- silently corrupts history under common edge cases.

Install:

```bash
pip install git-filter-repo            # cross-platform
brew install git-filter-repo           # macOS
apt install git-filter-repo            # Debian/Ubuntu
```

## Procedure: removing a file from all history

```bash
# 1. Mirror-clone the repo (so we can compare with the original later)
git clone --mirror git@github.com:org/repo.git repo-rewrite.git
cd repo-rewrite.git

# 2. Run the filter
git filter-repo --invert-paths --path secrets/credentials.txt

# 3. Inspect: the file should be gone, history smaller
git log --all --oneline | wc -l    # drops only by commits that touched nothing but that file
du -sh objects/                    # objects size should drop
git log --all --diff-filter=D --summary | grep credentials.txt  # nothing

# 4. Compare with the original (different REPO at this point)
git log --all --oneline > /tmp/rewritten.txt
git --git-dir=/path/to/original.git log --all --oneline > /tmp/original.txt
diff /tmp/original.txt /tmp/rewritten.txt | head    # SHAs differ from the first commit that touched the file; messages do not

# 5. filter-repo removed the origin remote; add it back, then
#    force-push (this is the irreversible step)
git remote add origin git@github.com:org/repo.git
git push --mirror --force origin
```

## Procedure: replacing an email address

```bash
git filter-repo --email-callback '
    return email.replace(b"old@example.com", b"new@example.com")
'
```

The callback runs on every commit's author + committer email. Equivalent
to `git-filter-branch --env-filter`, but much faster.

## After-the-fact: every clone is now stale

After force-pushing rewritten history, every existing clone (CI runner,
teammate's laptop, your mirror) needs to be re-fetched or re-cloned.
There is **no** way to hide this fact:

```bash
# Each developer must:
git fetch origin
git reset --hard origin/main         # destroys local commits!
# OR (safer if they have unmerged work), with old-main naming the
# pre-rewrite main, for example their local main before the reset:
git rebase --onto origin/main old-main
```

Communicate the rewrite **before** doing it. A surprise force-push of
main is a very expensive way to lose people's afternoon.

## After-the-fact: rotate the secrets

Filter-repo only removes the blob from history. **The secret is still
compromised.** Always rotate (revoke + reissue) the leaked credential
before assuming the cleanup helped.

This is one of the few things `utilifex` should NOT automate: it
requires human judgment about which credentials, who they belong to,
and what the rotation flow is. But [`scripts/security/`](../../security/)
ships `secret-scan-pre-commit.sh`, which runs `gitleaks` (or
`trufflehog`) to catch new leaks at commit time.

## Auxiliary: removing a single commit cleanly

If you just want to drop one commit from history (and you're comfortable
that downstream consumers will re-fetch), `git rebase -i` is simpler
than filter-repo:

```bash
git rebase -i <commit>^
# In the editor, change "pick" to "drop" for the offending commit.
git push --force-with-lease
```

`utilifex-git-safe-rebase-onto-main` (held) is not a substitute here: it
runs `git rebase --autosquash` of the current branch onto a base
branch and has no way to pick a commit to drop. What it adds is
refusing to start on a dirty tree, on the base branch itself or on a
detached `HEAD`; predicting conflicts first with `git merge-tree`
and stopping above `--max-conflicts`; and
printing the recovery commands when the rebase fails. Like any
rebase, it leaves out commits whose changes are already upstream,
and `--autosquash` folds `fixup!` and `squash!` commits into their
targets.

## Don't do these

- **`git push --force` to a shared branch** without coordinating.
  Use `--force-with-lease` and tell the team.
- **`git filter-branch`**: see above. Just use `git-filter-repo`.
- **BFG Repo-Cleaner** unless you can't install filter-repo. It works,
  but filter-repo is the tool the git documentation points to.
- **Rewriting history that's already merged into other long-lived
  branches.** Filter-repo can do this but the cost (everyone re-clones
  every branch) is rarely worth it.

## Sources

- [Pro Git: Rewriting History](https://git-scm.com/book/en/v2/Git-Tools-Rewriting-History)
- [git-filter-repo manpage](https://htmlpreview.github.io/?https://github.com/newren/git-filter-repo/blob/docs/html/git-filter-repo.html)
- [Why filter-branch is not recommended](https://git-scm.com/docs/git-filter-branch#_warning)
