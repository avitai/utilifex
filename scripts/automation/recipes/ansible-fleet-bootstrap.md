# Recipe: bootstrap a fresh Ansible fleet from inventory to first apply

> **Outcome:** every host in your inventory is reachable, the
> playbook compiles, and the first `ansible-playbook` run is
> green-on-the-first-try. The preflight script catches dead hosts
> and broken playbooks before a real run pollutes change-management
> with half-applied state.

## Problem

A first-time apply against a fresh fleet fails the same way every
time:

1. Three hosts are unreachable (firewall, DNS typo, missing host
   key).
2. The playbook references a role that's no longer in
   `requirements.yml`.

You burn 20 minutes to discover problem #1, then re-run, then
discover problem #2.

`ansible-playbook-preflight.py` catches both before a single host
has anything applied.

## Prerequisites

- An Ansible inventory file in INI format (the script doesn't read
  YAML inventories: pipe through `ansible-inventory --list` if
  needed).
- SSH access from the controller to the inventoried hosts. The script
  connects to the inventory hostname, with `ansible_user` and
  `ansible_port` from the host line.
- utilifex installed on the controller with `bin/install.sh`, so the
  `utilifex-automation-ansible-playbook-preflight` command exists.
- (Optional) `ansible-playbook` installed on the controller for the
  `--syntax-check` step.

## Steps

### 1. Ping the fleet

```bash
utilifex-automation-ansible-playbook-preflight \
    --inventory inventories/prod/hosts.ini \
    --concurrency 16 \
    --json-report=/tmp/preflight.json
```

`--concurrency 16` says "open 16 simultaneous SSH connections."
Tune it to your fleet size: 4 for laptops, 64 for fleets >100
hosts.

The output looks like:

```text
inventory: 42 hosts in 5 groups; selected 42 for preflight
OK   web-01.prod                    [webservers] 81ms ok
OK   web-02.prod                    [webservers] 79ms ok
FAIL db-04.prod                     [dbservers]  10001ms timed out after 10s
OK   ...
summary: 41 reachable / 1 unreachable
```

### 2. Triage unreachable hosts

`jq -r '.errors[]' /tmp/preflight.json` to get the list. For each:

- DNS typo → fix the inventory.
- Wrong port → set `ansible_port=2222` in the inventory line.
- Wrong user → set `ansible_user=ubuntu` in the inventory line.
- Host actually down → mark in your CMDB; ask the on-call.
- New host without your key → bootstrap via `ssh-copy-id` (or your
  Terraform user-data) and re-run.

Re-run preflight after every fix until `unreachable == 0`.

### 3. Syntax-check the playbook

```bash
utilifex-automation-ansible-playbook-preflight \
    --inventory inventories/prod/hosts.ini \
    --playbook site.yml \
    --json-report=/tmp/preflight.json
```

The SSH ping runs again first; the syntax check runs after it, even
when some hosts are unreachable. Catches:

- Roles in `roles/` that don't exist on disk.
- YAML syntax errors that would die mid-run.
- Missing `requirements.yml` collections that haven't been
  `ansible-galaxy install`'d.

If the syntax-check fails, fix the playbook until it passes.

### 4. Apply for real

Only now run the actual playbook:

```bash
ansible-playbook -i inventories/prod/hosts.ini site.yml \
    --check --diff
# Review the diff, then drop --check
ansible-playbook -i inventories/prod/hosts.ini site.yml --diff
```

### 5. Wire the preflight into CI

Add to `.github/workflows/ansible.yml`. The workflow pins its clone to
a commit: replace `<commit>` with
the full hash of a utilifex commit you have reviewed.

```yaml
on:
  pull_request:
    paths:
      - 'inventories/**'
      - 'site.yml'
      - 'roles/**'
      - 'requirements.yml'

jobs:
  preflight:
    runs-on: ubuntu-latest
    steps:
      - uses: actions/checkout@v4
      - uses: actions/setup-python@v5
        with: { python-version: "3.12" }
      - name: install ansible and uv
        run: pip install ansible uv
      - name: install utilifex
        run: |
          git clone https://github.com/avitai/utilifex.git "$RUNNER_TEMP/utilifex"
          git -C "$RUNNER_TEMP/utilifex" checkout <commit>
          "$RUNNER_TEMP/utilifex/bin/install.sh" --only=automation
      - name: galaxy install
        run: ansible-galaxy install -r requirements.yml
      - name: preflight
        env:
          ANSIBLE_HOST_KEY_CHECKING: 'False'
        run: |
          "$HOME/.local/bin/utilifex-automation-ansible-playbook-preflight" \
              --inventory inventories/prod/hosts.ini \
              --playbook site.yml \
              --concurrency 8 \
              --json-report=preflight.json
      - uses: actions/upload-artifact@v4
        if: always()
        with: { name: preflight-report, path: preflight.json }
```

The script always SSH-pings the selected hosts, and an unreachable
host fails the job. If your CI runner has no network path to the
fleet, run this job on a self-hosted runner that does, and run a plain
`ansible-playbook --syntax-check -i inventories/prod/hosts.ini site.yml`
on the public runner.

## Verification

- `jq .counts /tmp/preflight.json` includes `hosts_reachable: 42`,
  `hosts_unreachable: 0` and `playbook_ok: 1`.
- The actual `ansible-playbook` run completes without
  "UNREACHABLE!" lines.

## Rollback

The preflight has no side effects (only SSH `true` and
`ansible-playbook --syntax-check`), so there's nothing to roll back.
You're free to remove the CI step at any time.

## Anti-patterns

- **Skipping preflight because "it's just one host."** That's
  exactly when the typo hides: you're on autopilot for one host,
  but in a 50-host playbook one bad inventory line poisons three
  group memberships.
- **Running preflight as root.** The SSH `true` runs as the inventory
  user, but with root's SSH keys and config; running preflight as
  root only obscures permission issues that would surface during the
  real apply.
- **Setting `ANSIBLE_HOST_KEY_CHECKING=False` in CI without
  documenting it.** The setting turns off Ansible's host-key check
  (the preflight's own SSH uses `StrictHostKeyChecking=accept-new`
  regardless) and so bypasses MITM protection. Document the
  rationale (e.g., "self-hosted runner is on a private VLAN; trust
  is established at network level") in `SECURITY.md`.
- **Using preflight as a substitute for `--check`.** Preflight tells
  you the host is reachable and the playbook compiles, not what
  the playbook will *do*. `ansible-playbook --check --diff` is still
  the right tool for "what would change?"
