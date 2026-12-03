# Security Policy

## Supported Versions

utilifex is in early development. Security fixes target the latest released
version and the current `main` branch.

## Reporting a Vulnerability

Please report suspected vulnerabilities privately by emailing
<security@avitai.bio>. Do not open a public issue, pull request or
discussion for a suspected vulnerability.

Include:

- The affected script, helper or tool, and the utilifex version it prints
  for `--version` or the commit of your clone.
- The operating system and its version, and the version of bash or Python
  that ran it.
- A minimal reproduction or proof of impact.
- Any known mitigations.

Reports are acknowledged as soon as practical and investigated privately,
and disclosure is coordinated with the reporter once a fix or mitigation is
available.

Every script carries a release status in its header, `released` or `held`.
A held script is one a review has not yet released: its known fault is
stated in its header's `Held-Reason:` and in its category's index under
"Held, not yet released", and it says so whenever it runs. That documented
fault is not a vulnerability report. A way to make a released script lose
or overwrite data it was not asked to touch, or run a value as a command,
is a vulnerability: report it as above.

## Scope

Security-sensitive areas include:

- scripts that delete, overwrite, sync or push data: dump rotation,
  snapshots and off-site copies, file transfer, registry and branch
  cleanup;
- scripts that audit security settings and report a result (SSH server,
  firewall, file permission, certificate and secret-scan audits), where a
  clean result the script did not obtain is the fault;
- anything that passes a user's value to another program: an option, a file
  name, a file's contents or an environment variable that reaches a shell,
  `ssh`, `rsync`, `rclone`, `find` or another tool as code or as an option;
- `bin/install.sh` and the launchers it writes;
- CI and release automation under `.github/`.

The [threat model](https://github.com/avitai/utilifex/blob/main/docs/threat-model.md)
says what the scripts assume and what they enforce.
