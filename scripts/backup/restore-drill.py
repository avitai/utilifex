#!/usr/bin/env python3
"""Purpose: pick N random snapshots, restore to tmp, checksum, emit JSON.

Tags: backup, restic, borg, verification, drill
Deps-Required:
Deps-Optional: restic borg
OS: both
Status: released

A backup you have never restored is a wish, not a backup. This script
performs the restore drill that the rest of your scheduling (restic
snapshots, borg archives, rclone-copy off-sites) implicitly assumes is
working.

Algorithm:

    1. List all snapshots in the repo (`restic snapshots --json`,
       `borg list --json`).
    2. Pick N at random (deterministic with --seed).
    3. For each:
         a. Pick K random regular files from the snapshot (`restic ls
            --json`, `borg list --json-lines`). A snapshot with no regular
            file is a finding.
         b. Restore those files to a fresh tmpdir: restic with one
            `--include` per file, escaped for Go's filepath.Match (a
            backslash before each backslash, `*`, `?` and `[`); borg with one `pf:` path,
            borg's literal full-path pattern, per file.
         c. Compute a sha256 of each restored file.
         d. Compare against a checksum manifest at --manifest PATH, in
            sha256sum's format: "<sha256>  <relative/path>" lines, and a
            name holding a backslash, newline or carriage return written as
            sha256sum writes it (GNU coreutils, "Untagged output format"):
            the line starts with a backslash and those characters are
            written as a backslash followed by a backslash, "n" or "r".
            Every name round-trips, and a line that does not start with a
            backslash is read as written, as manifests written before this
            escaping were. A name that is not UTF-8 is read but not
            recorded (exit 2, the manifest kept). With --record-manifest the
            observed checksums are merged into PATH, keeping the entries of
            files not sampled, and only when nothing mismatched and nothing
            failed: a drill that found a problem never rewrites the record.
    4. Emit a schema-v1 JSON report. Exit 0 when every drill matched, 1 when
       a file mismatched, was missing from the manifest, was not restored,
       or a snapshot held no file; 2 when the drill could not run (a tool
       failed, the manifest could not be read, invalid arguments).
"""

from __future__ import annotations

import hashlib
import json
import random
import re
import shutil
import tempfile
import time
from collections.abc import Callable
from dataclasses import dataclass
from pathlib import Path
from typing import Annotated, Final, Literal, cast

import typer

from utilifex.cli import (
    DryRun,
    JsonReport,
    LogLevel,
    ShowVersion,
    build_app,
    fail,
    finalize_report,
    get_context,
    prepare_context,
    record_error,
)
from utilifex.files import replace_on_success
from utilifex.log import get_logger
from utilifex.portable import remote_refusal
from utilifex.proc import ProcessError, run
from utilifex.report import Report

ToolName = Literal["restic", "borg"]

logger = get_logger(__name__)
app = build_app(
    name="restore-drill",
    category="backup",
    help_text="Restore N random snapshots to tmp and checksum the result.",
)

CHUNK_SIZE: Final = 65_536
# GNU coreutils manual, "Untagged output format": "if FILE contains a backslash, newline, or
# carriage return, the line is started with a backslash, and each problematic character in the
# file name is escaped with a backslash"; "any other backslash escape sequences are reserved".
_MANIFEST_LINE: Final = re.compile(r"(\\?)([0-9a-f]{64})  (.+)", re.DOTALL)
_ESCAPED: Final = {"\\": "\\\\", "\n": "\\n", "\r": "\\r"}
_UNESCAPED: Final = {"\\": "\\", "n": "\n", "r": "\r"}
_ESCAPED_NAME: Final = re.compile(r"(?:[^\\]|\\[\\nr])+", re.DOTALL)
# Go's filepath.Match, which restic's --include follows: '\\' escapes the next character.
_GO_PATTERN_META: Final = re.compile(r"([*?\[\\])")
# restic's documented exit statuses (Scripting, "Exit codes").
_RESTIC_STATUS: Final = {
    1: "command failed",
    2: "Go runtime error",
    3: "some data could not be read",
    10: "repository does not exist",
    11: "failed to lock repository",
    12: "wrong password",
    130: "cancelled",
}


class ManifestError(ValueError):
    """A manifest line that is not `<sha256>  <path>`."""


@dataclass(frozen=True, slots=True)
class DrillOutcome:
    """Result of one restore-drill iteration."""

    snapshot_id: str
    files_checked: int
    files_matched: int
    files_mismatched: int
    files_missing_in_manifest: int
    duration_seconds: int
    files_not_restored: int = 0
    is_empty: bool = False
    files_unreadable: tuple[str, ...] = ()


@dataclass(slots=True)
class DrillRun:
    """Everything the drills of one run found."""

    outcomes: list[DrillOutcome]
    observed: dict[str, str]
    errors: list[str]
    exit_code: int = 0


def _sha256(path: Path) -> str:
    """Streaming sha256 for files of any size."""
    h = hashlib.sha256()
    with path.open("rb") as fh:
        while chunk := fh.read(CHUNK_SIZE):
            h.update(chunk)
    return h.hexdigest()


def _manifest_line(rel: str, sha: str) -> str:
    """One manifest line for `rel`, escaped as sha256sum escapes a name that needs it."""
    if not any(c in rel for c in _ESCAPED):
        return f"{sha}  {rel}\n"
    return "\\" + sha + "  " + "".join(_ESCAPED.get(c, c) for c in rel) + "\n"


def _manifest_name(escaped: bool, name: str, where: str) -> str:
    """The file name a manifest line holds, its escapes undone when the line is escaped."""
    if not escaped:
        return name
    if _ESCAPED_NAME.fullmatch(name) is None:
        raise ManifestError(f"{where}: an escape other than \\\\, \\n or \\r: {name!r}")
    return re.sub(r"\\([\\nr])", lambda m: _UNESCAPED[m.group(1)], name)


def _load_manifest(path: Path) -> dict[str, str]:
    """Parse a sha256sum-format manifest, `<sha256><two spaces><relative/path>`, into a dict.

    Lines end at a newline only (str.splitlines would also end one at a form feed or U+2028,
    which a name may hold), and one carriage return before it is a CRLF line end, which
    `sha256sum -c` (9.4) also accepts: a name's own carriage return is always escaped. A name
    that is not UTF-8 is read as os.fsdecode reads it.

    Raises:
        ManifestError: for a line that is neither blank, a comment, nor that form.
    """
    out: dict[str, str] = {}
    text = path.read_text(encoding="utf-8", errors="surrogateescape")
    for number, line in enumerate(text.split("\n"), start=1):
        raw = line.removesuffix("\r")
        if not raw.strip() or raw.lstrip().startswith("#"):
            continue
        match = _MANIFEST_LINE.fullmatch(raw)
        if match is None:
            raise ManifestError(f"{path}:{number}: not '<sha256>  <path>': {raw!r}")
        name = _manifest_name(bool(match.group(1)), match.group(3), f"{path}:{number}")
        out[name] = match.group(2)
    return out


def _write_manifest(path: Path, observed: dict[str, str]) -> None:
    """Write sha256sum-format lines, sorted by relative path, replacing PATH atomically.

    Raises:
        ManifestError: a name that is not UTF-8, which the UTF-8 writer cannot hold; nothing
            is written.
    """
    for rel in observed:
        try:
            rel.encode("utf-8")
        except UnicodeEncodeError as e:
            raise ManifestError(f"cannot record {rel!r}: the name is not UTF-8") from e
    path.parent.mkdir(parents=True, exist_ok=True)
    rendered = "".join(_manifest_line(rel, sha) for rel, sha in sorted(observed.items()))
    with replace_on_success(path) as handle:
        handle.write(rendered)


def _unreadable(what: str, why: str) -> ProcessError:
    """The error for a tool that exited 0 with output the drill cannot read."""
    return ProcessError(cmd=what.split(), returncode=0, stderr=why)


def _parse_json(text: str, what: str) -> object:
    try:
        return cast("object", json.loads(text))
    except json.JSONDecodeError as e:
        raise _unreadable(what, f"unreadable JSON: {e}") from e


def _json_lines(text: str, what: str) -> list[dict[str, object]]:
    """Each non-blank line of `text` as a JSON object.

    Lines end at a newline only: a Go or Python JSON encoder writes U+0085 in a name as it is,
    and str.splitlines would end a line there.
    """
    entries: list[dict[str, object]] = []
    for line in text.split("\n"):
        if not line.strip():
            continue
        entry = _parse_json(line, what)
        if not isinstance(entry, dict):
            raise _unreadable(what, f"a line that is not a JSON object: {line!r}")
        entries.append(cast("dict[str, object]", entry))
    return entries


def _string_field(entry: dict[str, object], key: str, what: str) -> str:
    """`entry[key]`, which must be a string: an entry without it was not read."""
    value = entry.get(key)
    if not isinstance(value, str):
        raise _unreadable(what, f"an entry without a {key}: {entry!r}")
    return value


# -------------------- restic adapters --------------------


def _restic_snapshots(repo: str) -> list[str]:
    """Return restic snapshot IDs (short form); an entry without one ends the listing."""
    result = run(["restic", f"--repo={repo}", "snapshots", "--json"], capture=True)
    snapshots = _parse_json(result.stdout, "restic snapshots")
    if not isinstance(snapshots, list):
        raise _unreadable("restic snapshots", "not a JSON list")
    ids: list[str] = []
    for raw_snap in cast("list[object]", snapshots):
        if not isinstance(raw_snap, dict):
            raise _unreadable("restic snapshots", f"a snapshot that is not an object: {raw_snap!r}")
        ids.append(
            _string_field(cast("dict[str, object]", raw_snap), "short_id", "restic snapshots")
        )
    return ids


def _restic_list_files(repo: str, snapshot: str) -> list[str]:
    """Return regular-file paths inside a restic snapshot.

    `restic ls --json` prints one JSON object a line: the snapshot (`struct_type` "snapshot"),
    then each node (`struct_type` "node") with its `type` and `path`. Output without the
    snapshot line, or a node without its type or path, was not read. The text form has no
    stable column count and does not mark directories.
    """
    result = run(["restic", f"--repo={repo}", "ls", "--json", "--", snapshot], capture=True)
    entries = _json_lines(result.stdout, "restic ls")
    if not entries or entries[0].get("struct_type") != "snapshot":
        raise _unreadable("restic ls", f"printed no snapshot before its nodes for {snapshot}")
    paths: list[str] = []
    for node in entries[1:]:
        kind = _string_field(node, "type", "restic ls")
        path = _string_field(node, "path", "restic ls")
        if node.get("struct_type") == "node" and kind == "file":
            paths.append(path)
    return paths


def _restic_restore(repo: str, snapshot: str, target: Path, includes: list[str]) -> None:
    """Restore selected files from a restic snapshot into `target`.

    restic reads --include as a Go filepath.Match pattern, where a backslash escapes the next
    character; glob.escape would leave a backslash in a name as an escape.
    """
    cmd = ["restic", f"--repo={repo}", "restore", f"--target={target}"]
    for inc in includes:
        escaped = _GO_PATTERN_META.sub(r"\\\1", inc)
        cmd.append(f"--include={escaped}")
    cmd.extend(["--", snapshot])
    run(cmd)


# -------------------- borg adapters --------------------


def _borg_snapshots(repo: str) -> list[str]:
    """Return borg archive names."""
    result = run(["borg", "list", "--json", "--", repo], capture=True)
    listing = _parse_json(result.stdout, "borg list")
    archives_raw = (
        cast("dict[str, object]", listing).get("archives") if isinstance(listing, dict) else None
    )
    if not isinstance(archives_raw, list):
        raise _unreadable("borg list", "no 'archives' list")
    out: list[str] = []
    for raw_arch in cast("list[object]", archives_raw):
        if not isinstance(raw_arch, dict):
            raise _unreadable("borg list", f"an archive that is not an object: {raw_arch!r}")
        out.append(_string_field(cast("dict[str, object]", raw_arch), "name", "borg list"))
    return out


def _borg_list_files(repo: str, archive: str) -> list[str]:
    """Return regular-file paths inside a borg archive, one JSON object a line.

    The `type` key is the first character of the file mode, `-` for a regular file (borg's
    list documentation does not spell the values out; the text format's mode column shows it).
    borg prints nothing before the items, so a listing with no item at all cannot be told from
    one that did not run: it is not read as an archive without files.
    """
    result = run(["borg", "list", "--json-lines", "--", f"{repo}::{archive}"], capture=True)
    items = _json_lines(result.stdout, "borg list")
    if not items:
        raise _unreadable("borg list", f"printed no item for {archive}")
    paths: list[str] = []
    for item in items:
        kind = _string_field(item, "type", "borg list")
        path = _string_field(item, "path", "borg list")
        if kind == "-":
            paths.append(path)
    return paths


def _borg_restore(repo: str, archive: str, target: Path, includes: list[str]) -> None:
    """Extract selected files from a borg archive into `target`.

    borg's extract documentation: PATH arguments default to `pp:`, a path-prefix match, which
    would also extract `a.txt.bak/...` for `a.txt`; `pf:` matches one full path literally.
    """
    target.mkdir(parents=True, exist_ok=True)
    cmd = ["borg", "extract", "--", f"{repo}::{archive}"]
    cmd.extend(f"pf:{inc}" for inc in includes)
    run(cmd, cwd=target)


# -------------------- core drill --------------------


def _checksum_tree(root: Path) -> tuple[dict[str, str], dict[str, str]]:
    """sha256 every regular file under `root`, keyed by relative path; links are not followed.

    Returns the checksums and, for each file that could not be read (a restored mode of 000,
    say), the reason: such a file was restored but not checked.
    """
    out: dict[str, str] = {}
    unreadable: dict[str, str] = {}
    for path in sorted(root.rglob("*")):
        if path.is_symlink() or not path.is_file():
            continue
        rel = str(path.relative_to(root))
        try:
            out[rel] = _sha256(path)
        except OSError as e:
            unreadable[rel] = e.strerror or str(e)
    return out, unreadable


def _diff_against_manifest(
    observed: dict[str, str],
    manifest: dict[str, str],
) -> tuple[int, int, int]:
    """Compare observed checksums against the manifest: `(matched, mismatched, missing)`."""
    matched = mismatched = missing = 0
    for rel, sha in observed.items():
        expected = manifest.get(rel)
        if expected is None:
            missing += 1
        elif expected == sha:
            matched += 1
        else:
            mismatched += 1
            logger.error("checksum mismatch: %s (manifest %s, restored %s)", rel, expected, sha)
    return matched, mismatched, missing


@dataclass(frozen=True, slots=True)
class DrillPlan:
    """What every drill of the run shares."""

    tool: ToolName
    repo: str
    files_per_snapshot: int
    rng: random.Random
    manifest: dict[str, str]


def _run_one_drill(plan: DrillPlan, snapshot: str) -> tuple[DrillOutcome, dict[str, str]]:
    """Restore one snapshot's sample, checksum it, diff against the manifest."""
    list_fn = _restic_list_files if plan.tool == "restic" else _borg_list_files
    restore_fn = _restic_restore if plan.tool == "restic" else _borg_restore

    files = list_fn(plan.repo, snapshot)
    if not files:
        logger.error("snapshot %s contains no regular files", snapshot)
        return DrillOutcome(snapshot, 0, 0, 0, 0, 0, is_empty=True), {}

    take = len(files) if plan.files_per_snapshot <= 0 else min(plan.files_per_snapshot, len(files))
    sample = plan.rng.sample(files, k=take)

    t0 = time.monotonic()
    with tempfile.TemporaryDirectory(prefix="utilifex-drill-") as tmp:
        target = Path(tmp)
        restore_fn(plan.repo, snapshot, target, sample)
        observed, unreadable = _checksum_tree(target)
    duration = int(time.monotonic() - t0)
    # Restored paths are relative to the target; a sampled file that is absent was not restored.
    not_restored = [
        f for f in sample if f.lstrip("/") not in observed and f.lstrip("/") not in unreadable
    ]
    for f in not_restored:
        logger.error("snapshot %s: sampled file not restored: %s", snapshot, f)
    for rel, reason in unreadable.items():
        logger.error("snapshot %s: restored file could not be read: %s (%s)", snapshot, rel, reason)

    matched, mismatched, missing = _diff_against_manifest(observed, plan.manifest)
    outcome = DrillOutcome(
        snapshot_id=snapshot,
        files_checked=len(observed),
        files_matched=matched,
        files_mismatched=mismatched,
        files_missing_in_manifest=missing,
        duration_seconds=duration,
        files_not_restored=len(not_restored),
        files_unreadable=tuple(f"{rel} ({reason})" for rel, reason in sorted(unreadable.items())),
    )
    return outcome, observed


def _process_error_text(e: ProcessError, tool: ToolName) -> str:
    """The error with restic's documented meaning of its status, where it has one."""
    meaning = _RESTIC_STATUS.get(e.returncode) if tool == "restic" else None
    return f"{e} ({meaning})" if meaning else str(e)


def _outcome_findings(outcome: DrillOutcome, *, compare_manifest: bool) -> list[str]:
    """The findings (exit 1) one drill produced, as report errors."""
    found: list[str] = []
    sid = outcome.snapshot_id
    if outcome.is_empty:
        found.append(f"snapshot {sid}: no regular files to restore")
    if outcome.files_mismatched:
        found.append(f"snapshot {sid}: {outcome.files_mismatched} mismatch(es)")
    if outcome.files_not_restored:
        found.append(f"snapshot {sid}: {outcome.files_not_restored} sampled file(s) not restored")
    if compare_manifest and outcome.files_missing_in_manifest:
        found.append(
            f"snapshot {sid}: {outcome.files_missing_in_manifest} file(s) not in the manifest"
        )
    return found


def _drill_all(plan: DrillPlan, chosen: list[str], *, compare_manifest: bool) -> DrillRun:
    """Drill each chosen snapshot; a snapshot that cannot be drilled does not stop the rest."""
    result = DrillRun(outcomes=[], observed={}, errors=[])
    for snap in chosen:
        try:
            outcome, observed = _run_one_drill(plan, snap)
        except ProcessError as e:
            _could_not_drill(result, f"drill {snap}: {_process_error_text(e, plan.tool)}")
            continue
        except OSError as e:
            # The temporary restore directory or a restored tree that could not be walked.
            _could_not_drill(result, f"drill {snap}: {e}")
            continue
        result.outcomes.append(outcome)
        result.observed.update(observed)
        findings = _outcome_findings(outcome, compare_manifest=compare_manifest)
        result.errors.extend(findings)
        if findings:
            result.exit_code = max(result.exit_code, 1)
        for unreadable in outcome.files_unreadable:
            _could_not_drill(
                result, f"snapshot {snap}: restored file could not be read: {unreadable}"
            )
    return result


def _could_not_drill(result: DrillRun, message: str) -> None:
    """Record something the drill could not do: the run finishes the rest and exits 2."""
    logger.error("%s", message)
    result.errors.append(message)
    result.exit_code = 2


def _record_counts(report: Report, drills: DrillRun) -> None:
    outcomes = drills.outcomes
    report.set_count("snapshots_drilled", len(outcomes))
    report.set_count("snapshots_empty", sum(o.is_empty for o in outcomes))
    report.set_count("files_checked", sum(o.files_checked for o in outcomes))
    report.set_count("files_matched", sum(o.files_matched for o in outcomes))
    report.set_count("files_mismatched", sum(o.files_mismatched for o in outcomes))
    report.set_count(
        "files_missing_in_manifest", sum(o.files_missing_in_manifest for o in outcomes)
    )
    report.set_count("files_not_restored", sum(o.files_not_restored for o in outcomes))


def _record_manifest(manifest: Path, recorded: dict[str, str], drills: DrillRun) -> str | None:
    """Merge the observed checksums into the manifest; return why it was not, if it was not."""
    if drills.exit_code != 0:
        return f"manifest not updated: the drill found problems ({manifest} kept as it was)"
    merged = {**recorded, **drills.observed}
    _write_manifest(manifest, merged)
    logger.info("wrote %d entries to %s", len(merged), manifest)
    return None


def _record_manifest_or_error(
    report: Report, manifest: Path, recorded: dict[str, str], drills: DrillRun
) -> int:
    """Record the manifest; return the run's exit status, 2 when it could not be written."""
    try:
        refused = _record_manifest(manifest, recorded, drills)
    except (OSError, ManifestError) as e:
        record_error(report, f"could not write the manifest {manifest}: {e}")
        return 2
    if refused:
        record_error(report, refused)
    return drills.exit_code


def _read_manifest_or_fail(
    report: Report, manifest: Path | None, *, record: bool, json_report: Path | None
) -> dict[str, str]:
    """Validate the manifest options and read the manifest; end the run when that fails."""
    if manifest is None:
        if record:
            fail(report, "--record-manifest requires --manifest PATH", json_report=json_report)
        return {}
    if not manifest.is_file():
        if record:
            return {}
        fail(
            report,
            f"manifest not found: {manifest} (pass --record-manifest to create it)",
            json_report=json_report,
        )
    try:
        return _load_manifest(manifest)
    except (OSError, UnicodeDecodeError, ManifestError) as e:
        fail(report, f"could not read the manifest: {e}", json_report=json_report)


def _choose_snapshots(
    report: Report, plan: DrillPlan, count: int, json_report: Path | None
) -> list[str]:
    list_snapshots: Callable[[str], list[str]] = (
        _restic_snapshots if plan.tool == "restic" else _borg_snapshots
    )
    try:
        all_snapshots = list_snapshots(plan.repo)
    except ProcessError as e:
        fail(
            report,
            f"could not list snapshots: {_process_error_text(e, plan.tool)}",
            json_report=json_report,
        )
    if not all_snapshots:
        fail(
            report,
            f"no snapshots found in {plan.tool} repo at {plan.repo}",
            json_report=json_report,
        )
    return plan.rng.sample(all_snapshots, k=min(count, len(all_snapshots)))


# -------------------- CLI --------------------


@app.callback(invoke_without_command=True)
def main(  # pyright: ignore[reportUnusedFunction] -- Typer registers it through the decorator
    ctx: typer.Context,
    tool: Annotated[
        ToolName,
        typer.Option("--tool", help="restic or borg."),
    ] = "restic",
    repo: Annotated[
        str,
        typer.Option("--repo", help="Repo path or remote (e.g. rest:url)."),
    ] = "",
    num_snapshots: Annotated[
        int,
        typer.Option("--num-snapshots", "-N", min=1, help="How many snapshots to drill."),
    ] = 1,
    files_per_snapshot: Annotated[
        int,
        typer.Option(
            "--files-per-snapshot",
            "-K",
            min=0,
            help="How many files from each snapshot. 0 means all files.",
        ),
    ] = 5,
    seed: Annotated[
        int | None,
        typer.Option("--seed", help="Deterministic random seed."),
    ] = None,
    manifest: Annotated[
        Path | None,
        typer.Option(
            "--manifest",
            help=(
                "Path to a sha256 manifest to compare against, in sha256sum's format:"
                " '<sha256>  <path>' lines; a name holding a backslash, newline or carriage"
                " return is written as sha256sum writes it, the line started with a backslash"
                " and those characters escaped as \\\\, \\n and \\r."
            ),
        ),
    ] = None,
    record_manifest: Annotated[
        bool,
        typer.Option(
            "--record-manifest/--no-record-manifest",
            help=(
                "Merge the observed checksums into --manifest at the end, keeping entries not"
                " sampled. Never written when the drill found a problem."
            ),
        ),
    ] = False,
    dry_run: DryRun = False,
    json_report: JsonReport = None,
    log_level: LogLevel = "INFO",
    version: ShowVersion = False,
) -> None:
    """Restore N random snapshots, checksum, compare to a manifest.

    Exit 0 when every drill matched; 1 when a file mismatched, was not restored, was missing
    from a manifest compared against, or a snapshot held no file; 2 when the drill could not
    run.
    """
    del version  # consumed by its eager callback
    prepare_context(
        ctx,
        name="restore-drill",
        category="backup",
        dry_run=dry_run,
        json_report=json_report,
        log_level=log_level,
    )
    cli = get_context(ctx)
    report = Report.start("restore-drill", "backup")
    if not repo:
        fail(report, "--repo is required", json_report=cli.json_report)
    # A host or user restic or borg hands to ssh must not read as an option.
    if (refusal := remote_refusal(repo)) is not None:
        fail(report, f"--repo: {refusal}; nothing was done", json_report=cli.json_report)
    for key, value in (
        ("tool", tool),
        ("repo", repo),
        ("num_snapshots", num_snapshots),
        ("files_per_snapshot", files_per_snapshot),
        ("manifest", str(manifest) if manifest else ""),
        ("record_manifest", record_manifest),
        ("dry_run", cli.dry_run),
    ):
        report.set_param(key, value)

    if shutil.which(tool) is None and not cli.dry_run:
        fail(report, f"{tool} not installed", json_report=cli.json_report)
    recorded = _read_manifest_or_fail(
        report, manifest, record=record_manifest, json_report=cli.json_report
    )

    if cli.dry_run:
        logger.info(
            "DRY-RUN: would restore %d random snapshots from %s repo at %s",
            num_snapshots,
            tool,
            repo,
        )
        finalize_report(report, "dry-run", 0, json_report=cli.json_report)
        return

    plan = DrillPlan(tool, repo, files_per_snapshot, random.Random(seed), recorded)
    chosen = _choose_snapshots(report, plan, num_snapshots, cli.json_report)
    drills = _drill_all(plan, chosen, compare_manifest=manifest is not None and not record_manifest)
    _record_counts(report, drills)
    for message in drills.errors:
        report.add_error(message)
    rc = drills.exit_code
    if record_manifest and manifest is not None:
        rc = _record_manifest_or_error(report, manifest, recorded, drills)

    finalize_report(report, "success" if rc == 0 else "failure", rc, json_report=cli.json_report)
    logger.info(
        "drill complete: %d snapshots, %d files checked, exit %d",
        len(drills.outcomes),
        sum(o.files_checked for o in drills.outcomes),
        rc,
    )
    if rc != 0:
        raise typer.Exit(code=rc)


if __name__ == "__main__":
    app()
