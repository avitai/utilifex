# Recipe: signed-commit + branch hygiene policy for a team

**Uses held scripts.** This recipe uses `signed-commit-verifier.sh` (held), which is held because `--since` stops at the first older commit, so a commit behind a backdated one is not checked.
`bin/install.sh` installs a held script only when given `--include-held`.

> Goal: every PR that lands on `main` consists of signed commits with
> clean rebases, and stale branches don't accumulate. Enforced by CI;
> not by trust.

## The policy

| Rule | Where enforced |
|---|---|
| Every commit on `main` is GPG- or SSH-signed | GitHub Actions PR check (this recipe) |
| `main` is fast-forward-only (no merge commits) | GitHub branch protection: "Require linear history" |
| PR branches are deleted on merge | GitHub repo setting: "Automatically delete head branches" |
| Force-push to `main` is forbidden | GitHub branch protection: "Allow force pushes: nobody" |
| Commits are routed to PRs (no direct push) | GitHub branch protection: "Require pull request reviews" |
| Stale local branches don't accumulate | `nuke-merged-branches.sh`, run by each contributor weekly |

## CI workflow: signature gate

Add `.github/workflows/signature-gate.yml`. The workflow pins its
checkout to a commit: replace
`<commit>` with the full hash of a utilifex commit you have reviewed.

```yaml
# signed-commit-verifier.sh is held, not yet released (its --help says why)
name: Signature gate

on:
  pull_request:
    branches: [main]

permissions:
  contents: read

jobs:
  verify:
    runs-on: ubuntu-latest
    steps:
      - uses: actions/checkout@v4
        with:
          fetch-depth: 0   # the check walks history; a shallow checkout breaks it.

      - uses: actions/checkout@v4
        with:
          repository: avitai/utilifex
          ref: <commit>
          path: ./.utilifex

      - name: Verify all PR commits are signed
        run: |
          ./.utilifex/scripts/git/signed-commit-verifier.sh \
              --range "origin/${{ github.base_ref }}..${{ github.event.pull_request.head.sha }}" \
              --json-report /tmp/sigs.json
          jq '.counts' /tmp/sigs.json

      - name: Upload report
        if: always()
        uses: actions/upload-artifact@v4
        with:
          name: signature-report
          path: /tmp/sigs.json
```

The second checkout puts the `utilifex` clone in `./.utilifex`, and the
step runs the shell script from it directly (a shell script finds its
`lib/bash/` by walking up from its own directory, so no install is
needed). The range ends at the PR's head commit because `HEAD` in a
`pull_request` checkout is GitHub's test merge commit, which is not
part of the PR.

The job fails if any commit in the PR is unsigned, untrusted, or has
a bad signature (exit 1), or has a signature the runner cannot check
(exit 2). What the runner can check depends on the kind of signature,
so give the job the team's public keys first:

- **GPG:** a signature whose public key the runner has not imported
  is git's `E` (cannot be checked), which the verifier reports as
  unchecked and exits 2. `gpg --import` a keyring kept in the
  repository.
- **SSH:** git checks it only against the allowed-signers file named
  by `gpg.ssh.allowedSignersFile`. Without that setting git reports
  `N`, so the commit counts as unsigned; with it set but the signer's
  key absent from the file, git reports `U`, untrusted. Set it to an
  allowed-signers file kept in the repository.

The artifact lets reviewers see exactly which commit to fix.

## Branch protection (one-time GitHub setup)

Settings → Branches → Add rule for `main`:

- ✓ Require a pull request before merging
- ✓ Require status checks to pass: select **`Signature gate / verify`**
- ✓ Require signed commits
- ✓ Require linear history
- ✓ Restrict who can push to matching branches
- ✓ Allow force pushes: **nobody**
- ✓ Allow deletions: **nobody**

The "Require signed commits" GitHub-native check is fine, but it
doesn't tell you *which* commit failed. Pair with the toolkit's verifier for
actionable feedback.

## Per-developer setup

Each contributor configures git to sign commits. Two paths:

**SSH signing (newer, simpler):**

```bash
# Use your existing SSH key as the signing key.
git config --global gpg.format ssh
git config --global user.signingkey ~/.ssh/id_ed25519.pub
git config --global commit.gpgsign true
git config --global tag.gpgsign true

# Tell GitHub about the SSH signing key:
gh ssh-key add ~/.ssh/id_ed25519.pub --type signing
```

**GPG signing (traditional):**

```bash
# Generate a key:
gpg --full-generate-key   # choose ed25519, no expiry
gpg --list-secret-keys --keyid-format=long
# Copy the long key id (after sec ed25519/) and run:
git config --global user.signingkey "<KEY-ID>"
git config --global commit.gpgsign true

# Export public key and add to GitHub:
gpg --armor --export "<KEY-ID>" | gh gpg-key add -
```

## Adopting incrementally

If you're turning this on for a long-lived codebase that has
unsigned commits, **do not** flip "Require signed commits" first.

Instead, in this order:

1. Ship the `signed-commit-verifier.sh` (held) workflow with
   `--tolerate-unsigned` so unsigned commits do not fail it (bad or
   untrusted signatures still do).
2. Every contributor configures signing. Existing unsigned commits
   stay unsigned (rewriting history is more disruptive than living
   with the asymmetry).
3. Once everyone signs, drop `--tolerate-unsigned` from the workflow.
   PRs from then on must consist of signed commits. Old unsigned
   commits on `main` are unaffected because the verifier walks only
   the PR's range.
4. Last, turn on GitHub's "Require signed commits" branch protection
   as the redundant double-check.

## Branch hygiene at the team level

GitHub's "Automatically delete head branches" setting kills merged PR
branches on the remote. Local branches are the developer's
responsibility: see [`daily-hygiene.md`](daily-hygiene.md).

For long-lived release branches, set a repo-wide convention:

```bash
# In each developer's shell rc:
alias git-clean='utilifex-git-nuke-merged-branches \
    --base main \
    --protect "release/*" \
    --protect "wip-*"'
```

## Reading the JSON reports

The CI artifact lets you build a dashboard or Slack notifier:

```bash
jq -r '.counts | "good=\(.good) violations=\(.violations)"' sigs.json
```

Write the counts as a metric file for the Prometheus node exporter's
textfile collector to get a gauge of signed PR commits.
