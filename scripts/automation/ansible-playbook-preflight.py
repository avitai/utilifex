#!/usr/bin/env python3
r"""Purpose: SSH-ping every host in an Ansible inventory in parallel.

Tags: ansible, preflight, ssh, automation
Deps-Required: ssh
Deps-Optional: ansible-playbook
OS: both
Status: released

Reads an Ansible inventory (INI or simple-list format), opens an SSH
connection to every host in parallel, runs `true` (cheap), and
emits a per-host JSON-report with reachable / unreachable counts.

Optionally invokes `ansible-playbook --syntax-check` against a named
playbook to catch trivial YAML / role-reference errors before a real
run.

Inventory parser is intentionally minimal. It understands:

  - INI groups: `[webservers]` followed by hostnames per line.
  - Per-host variables: `web1 ansible_host=10.0.0.5 ansible_user=ubuntu
    ansible_port=2222`. ssh connects to ansible_host when it is set.
  - Group variables in `[group:vars]` (`[all:vars]` for every host), applied
    under the host's own; `[group:children]` sections naming member groups,
    so --limit on a parent group selects its children's hosts.
  - The 'all' implicit group (every listed host belongs to it).
  - Comments starting with `#` or `;`.
  - Host ranges (`web[01:20]`) and YAML inventories are NOT parsed; pass
    them through `ansible-inventory --list` if needed.

Exit 0 when every selected host answered (and the playbook passed its
syntax check), 1 when a host is unreachable or the playbook has a syntax
error, 2 when the inventory cannot be read, selects no host, names a host
starting with '-', or ssh or ansible-playbook is missing or fails to run.

Examples:
  ansible-playbook-preflight.py --inventory hosts.ini
  ansible-playbook-preflight.py --inventory hosts.ini --limit webservers \
      --playbook site.yml
  ansible-playbook-preflight.py --inventory hosts.ini --concurrency 8 \
      --json-report=/tmp/preflight.json
"""

from __future__ import annotations

import shutil
import subprocess
import time
from concurrent.futures import ThreadPoolExecutor
from dataclasses import dataclass
from pathlib import Path
from typing import Annotated, Final

import typer

from utilifex.cli import (
    MAX_TIMEOUT_SECONDS,
    DryRun,
    JsonReport,
    LogLevel,
    ShowVersion,
    build_app,
    fail,
    finalize_report,
    get_context,
    prepare_context,
)
from utilifex.files import input_problem
from utilifex.log import get_logger
from utilifex.report import Report

logger = get_logger(__name__)

app = build_app(
    name="ansible-playbook-preflight",
    category="automation",
    help_text="SSH-ping every host in an Ansible inventory in parallel.",
)

DEFAULT_CONCURRENCY: Final = 8
DEFAULT_TIMEOUT_S: Final = 10
# How long past ssh's own ConnectTimeout the ping waits for ssh to give up by itself.
SSH_GRACE_S: Final = 5
SYNTAX_CHECK_TIMEOUT_S: Final = 120
# ansible-playbook's exit statuses that mean the playbook itself is wrong: 1 (error) and
# 4 (parser error). 5 is bad options, 99 interrupted, 250 an unexpected error.
_PLAYBOOK_FINDINGS: Final = frozenset({1, 4})


@dataclass(frozen=True, slots=True)
class Host:
    """One inventory host with its own variables and the groups it is listed in."""

    name: str
    groups: frozenset[str]
    vars: dict[str, str]


@dataclass(slots=True)
class Inventory:
    """What an INI inventory says: hosts by group, variables, and child groups."""

    group_hosts: dict[str, list[str]]
    host_vars: dict[str, dict[str, str]]
    group_vars: dict[str, dict[str, str]]
    children: dict[str, list[str]]


@dataclass(slots=True)
class HostResult:
    """Outcome of an SSH ping."""

    host: str
    ok: bool
    rtt_ms: float
    message: str


def _unquote(value: str) -> str:
    if len(value) >= 2 and value[0] == value[-1] and value[0] in "'\"":  # noqa: PLR2004 - a pair of quotes
        return value[1:-1]
    return value


def _key_values(tokens: list[str]) -> dict[str, str]:
    out: dict[str, str] = {}
    for tok in tokens:
        if "=" in tok:
            k, _, v = tok.partition("=")
            out[k] = _unquote(v)
    return out


def _read_ini(text: str) -> Inventory:
    """Read the sections of a minimal Ansible INI inventory."""
    inv = Inventory(group_hosts={}, host_vars={}, group_vars={}, children={})
    group, kind = "ungrouped", "hosts"
    for raw_line in text.splitlines():
        stripped = raw_line.strip()
        if not stripped or stripped.startswith(("#", ";")):
            continue
        if stripped.startswith("[") and stripped.endswith("]"):
            group, _, kind = stripped[1:-1].partition(":")
            kind = kind or "hosts"
            continue
        tokens = stripped.split()
        if kind == "vars":
            inv.group_vars.setdefault(group, {}).update(_key_values(tokens))
        elif kind == "children":
            inv.children.setdefault(group, []).append(tokens[0])
        else:
            inv.group_hosts.setdefault(group, []).append(tokens[0])
            inv.host_vars.setdefault(tokens[0], {}).update(_key_values(tokens[1:]))
    return inv


def _member_groups(inv: Inventory, group: str, seen: set[str] | None = None) -> set[str]:
    """`group` and every group nested under it through `:children`."""
    seen = set() if seen is None else seen
    if group in seen:
        return seen
    seen.add(group)
    for child in inv.children.get(group, []):
        _member_groups(inv, child, seen)
    return seen


def _hosts(inv: Inventory) -> list[Host]:
    """Every host once, in inventory order, with group variables under its own."""
    groups_of: dict[str, set[str]] = {}
    for group, names in inv.group_hosts.items():
        for name in names:
            groups_of.setdefault(name, set()).add(group)
    parents = {g: _member_groups(inv, g) for g in inv.children}
    hosts: list[Host] = []
    for name, own in groups_of.items():
        groups = set(own) | {"all"}
        groups |= {parent for parent, members in parents.items() if members & own}
        merged = dict(inv.group_vars.get("all", {}))
        for g in sorted(groups - {"all"}):
            merged.update(inv.group_vars.get(g, {}))
        merged.update(inv.host_vars.get(name, {}))
        hosts.append(Host(name=name, groups=frozenset(groups), vars=merged))
    return hosts


def _parse_ini_inventory(path: Path) -> list[Host]:
    """Parse a minimal Ansible INI inventory into its hosts."""
    return _hosts(_read_ini(path.read_text(encoding="utf-8")))


def _filter_hosts(hosts: list[Host], limit: str | None) -> list[Host]:
    """Apply --limit (group or host names, comma-separated); no limit selects every host."""
    wanted = {tok.strip() for tok in (limit or "all").split(",") if tok.strip()}
    return [h for h in hosts if h.name in wanted or h.groups & wanted]


def _ssh_ping(host: Host, timeout_s: int) -> HostResult:
    """Open an SSH connection to the host's address and run `true`."""
    address = host.vars.get("ansible_host", host.name)
    user = host.vars.get("ansible_user")
    port = host.vars.get("ansible_port", "22")
    target = f"{user}@{address}" if user else address
    cmd = ["ssh", "-o", f"ConnectTimeout={timeout_s}", "-o", "BatchMode=yes"]
    cmd += ["-o", "StrictHostKeyChecking=accept-new", "-p", port, "--", target, "true"]
    start = time.monotonic()
    try:
        proc = subprocess.run(  # noqa: S603 - argv list, no shell
            cmd, check=False, capture_output=True, text=True, timeout=timeout_s + SSH_GRACE_S
        )
    except subprocess.TimeoutExpired:
        elapsed = (time.monotonic() - start) * 1000
        return HostResult(
            host.name, ok=False, rtt_ms=elapsed, message=f"timed out after {timeout_s}s"
        )
    rtt = (time.monotonic() - start) * 1000
    if proc.returncode == 0:
        return HostResult(host.name, ok=True, rtt_ms=rtt, message="ok")
    return HostResult(
        host.name,
        ok=False,
        rtt_ms=rtt,
        message=(proc.stderr.strip() or f"rc={proc.returncode}")[:200],
    )


def _ping_hosts_in_parallel(
    hosts: list[Host], concurrency: int, timeout_s: int
) -> list[HostResult]:
    """Fan out SSH pings across a thread pool."""
    with ThreadPoolExecutor(max_workers=max(1, concurrency)) as pool:
        results = list(pool.map(_ssh_ping, hosts, [timeout_s] * len(hosts)))
    return sorted(results, key=lambda r: r.host)


def _syntax_check_playbook(playbook: Path, inventory: Path) -> tuple[int, str]:
    """Run `ansible-playbook --syntax-check`; (0 | 1 | 2, message) by the exit status's name."""
    cmd = ["ansible-playbook", "--syntax-check", "-i", str(inventory), "--", str(playbook)]
    try:
        proc = subprocess.run(  # noqa: S603 - argv list, no shell
            cmd, check=False, capture_output=True, text=True, timeout=SYNTAX_CHECK_TIMEOUT_S
        )
    except subprocess.TimeoutExpired:
        return 2, f"ansible-playbook --syntax-check did not finish in {SYNTAX_CHECK_TIMEOUT_S}s"
    if proc.returncode == 0:
        return 0, "ok"
    msg = (proc.stderr.strip() or proc.stdout.strip() or "no output")[:300]
    verdict = 1 if proc.returncode in _PLAYBOOK_FINDINGS else 2
    return verdict, f"exit {proc.returncode}: {msg}"


def _select_or_fail(
    report: Report, inventory: Path, limit: str | None, json_report: Path | None
) -> list[Host]:
    """Read the inventory and apply --limit; end the run when nothing usable is selected."""
    if (problem := input_problem(inventory)) is not None:
        fail(report, f"inventory {inventory}: {problem}", json_report=json_report)
    try:
        hosts = _parse_ini_inventory(inventory)
    except (OSError, UnicodeDecodeError) as e:
        fail(report, f"could not read inventory: {e}", json_report=json_report)
    selected = _filter_hosts(hosts, limit)
    report.set_count("hosts_total", len(hosts))
    report.set_count("hosts_selected", len(selected))
    if not selected:
        fail(
            report,
            f"--limit {limit or 'all'} selects no host in {inventory}",
            json_report=json_report,
        )
    dashed = [
        h.name
        for h in selected
        if h.name.startswith("-") or h.vars.get("ansible_host", "").startswith("-")
    ]
    if dashed:
        fail(
            report,
            f"host names may not start with '-': {', '.join(dashed)}",
            json_report=json_report,
        )
    logger.info("inventory: %d hosts; selected %d for preflight", len(hosts), len(selected))
    return selected


def _check_playbook(report: Report, playbook: Path, inventory: Path) -> int:
    if (problem := input_problem(playbook)) is not None:
        message = f"playbook {playbook}: {problem}"
        verdict = 2
    elif shutil.which("ansible-playbook") is None:
        message, verdict = "ansible-playbook not installed", 2
    else:
        verdict, message = _syntax_check_playbook(playbook, inventory)
    if verdict == 0:
        logger.info("playbook syntax-check: ok")
        report.set_count("playbook_ok", 1)
    else:
        logger.error("playbook syntax-check: %s", message)
        report.add_error(f"playbook: {message}")
    return verdict


def _ping_and_report(report: Report, selected: list[Host], concurrency: int, timeout: int) -> int:
    results = _ping_hosts_in_parallel(selected, concurrency, timeout)
    reachable = sum(1 for r in results if r.ok)
    report.set_count("hosts_reachable", reachable)
    report.set_count("hosts_unreachable", len(results) - reachable)
    for r in results:
        logger.info("%s %-30s %5.0fms %s", "OK" if r.ok else "FAIL", r.host, r.rtt_ms, r.message)
        if not r.ok:
            report.add_error(f"{r.host}: {r.message}")
    logger.info("summary: %d reachable / %d unreachable", reachable, len(results) - reachable)
    return 0 if reachable == len(results) else 1


@app.callback(invoke_without_command=True)
def main(  # pyright: ignore[reportUnusedFunction] -- Typer registers it through the decorator
    ctx: typer.Context,
    inventory: Annotated[
        Path,
        typer.Option("--inventory", "-i", help="Path to the Ansible inventory (INI)."),
    ] = Path("hosts.ini"),
    limit: Annotated[
        str | None,
        typer.Option("--limit", help="Comma-separated group / host names to include."),
    ] = None,
    playbook: Annotated[
        Path | None,
        typer.Option("--playbook", help="Optionally syntax-check this playbook."),
    ] = None,
    concurrency: Annotated[
        int,
        typer.Option("--concurrency", help="Parallel SSH pings.", min=1),
    ] = DEFAULT_CONCURRENCY,
    timeout: Annotated[
        int,
        typer.Option(
            "--timeout",
            help="SSH connect timeout (seconds).",
            min=1,
            max=MAX_TIMEOUT_SECONDS - SSH_GRACE_S,
        ),
    ] = DEFAULT_TIMEOUT_S,
    dry_run: DryRun = False,
    json_report: JsonReport = None,
    log_level: LogLevel = "INFO",
    show_version: ShowVersion = False,
) -> None:
    """Preflight an Ansible inventory by SSH-pinging every host.

    Exit 0 all reachable, 1 a host unreachable or a playbook syntax error, 2 not checked.
    """
    del show_version
    prepare_context(
        ctx,
        name="ansible-playbook-preflight",
        category="automation",
        dry_run=dry_run,
        json_report=json_report,
        log_level=log_level,
    )
    cli = get_context(ctx)
    report = Report.start("ansible-playbook-preflight", "automation")
    for key, value in (
        ("inventory", str(inventory)),
        ("limit", limit or ""),
        ("playbook", str(playbook) if playbook else ""),
        ("concurrency", concurrency),
        ("timeout", timeout),
        ("dry_run", cli.dry_run),
    ):
        report.set_param(key, value)

    selected = _select_or_fail(report, inventory, limit, cli.json_report)
    if cli.dry_run:
        for h in selected:
            logger.info("DRY-RUN: would ssh-ping %s", h.name)
        if playbook:
            logger.info("DRY-RUN: would syntax-check %s", playbook)
        finalize_report(report, "dry-run", 0, json_report=cli.json_report)
        return
    if shutil.which("ssh") is None:
        fail(report, "ssh not installed", json_report=cli.json_report)

    rc = _ping_and_report(report, selected, concurrency, timeout)
    if playbook:
        rc = max(rc, _check_playbook(report, playbook, inventory))
    finalize_report(report, "success" if rc == 0 else "failure", rc, json_report=cli.json_report)
    if rc != 0:
        raise typer.Exit(code=rc)


if __name__ == "__main__":
    app()
