"""Tests for `scripts/backup/restore-drill.py`.

The command-line tests drive the script against stand-in `restic` and `borg` commands first on
PATH; the stand-in restic reads `--include` the way restic does (Go `filepath.Match`, where a
backslash escapes the next character). Two tests run real restic on a fresh repository; they
skip where restic is absent, and CI's tools job installs it so that they run there.
"""

from __future__ import annotations

import hashlib
import importlib.util
import json
import os
import shutil
import subprocess
import sys
from pathlib import Path
from types import ModuleType
from typing import cast

import pytest

from script_runner import run_script, stand_in, tree_snapshot
from utilifex import __version__

REPO_ROOT = Path(__file__).resolve().parents[3]
SCRIPT_PATH = REPO_ROOT / "scripts" / "backup" / "restore-drill.py"


def _load_script_module() -> ModuleType:
    """Import the hyphenated script as a module for the manifest helper tests."""
    if "restore_drill" in sys.modules:
        return sys.modules["restore_drill"]
    spec = importlib.util.spec_from_file_location("restore_drill", SCRIPT_PATH)
    assert spec is not None
    assert spec.loader is not None
    module = importlib.util.module_from_spec(spec)
    sys.modules["restore_drill"] = module
    spec.loader.exec_module(module)
    return module


def _sha(text: str) -> str:
    return hashlib.sha256(text.encode()).hexdigest()


# -------------------- manifest format --------------------


def test_load_manifest_parses_lines(tmp_path: Path) -> None:
    mod = _load_script_module()
    p = tmp_path / "m.txt"
    p.write_text(f"# comment\n\n{'a' * 64}  path/one.txt\n{'b' * 64}  path/t wo.txt \n")
    parsed = mod._load_manifest(p)
    assert parsed == {"path/one.txt": "a" * 64, "path/t wo.txt ": "b" * 64}


def test_write_manifest_roundtrips(tmp_path: Path) -> None:
    mod = _load_script_module()
    p = tmp_path / "m.txt"
    payload = {"a/x": "1" * 64, "b/y": "2" * 64}
    mod._write_manifest(p, payload)
    assert mod._load_manifest(p) == payload


# Names a file system holds that a line-per-entry format must not split or change: newline,
# carriage return and backslash (the three sha256sum escapes); the other characters
# str.splitlines breaks a line at; spaces and "#" at either end; a carriage return last.
_AWKWARD_NAMES = [
    "data/new\nline",
    "data/car\rret",
    "data/ends-in-cr\r",
    "data/back\\slash",
    "data/\\n literally",
    "data/vt\x0bff\x0cfs\x1cgs\x1drs\x1e",
    "data/nel\x85ls ps ",
    " data/lead",
    "data/trail ",
    "#data/hash",
]


def test_write_manifest_roundtrips_every_file_name(tmp_path: Path) -> None:
    """The reviewer's case: a name holding a newline was written as two lines, which the next
    read refused, so every later run exited 2."""
    mod = _load_script_module()
    p = tmp_path / "m.txt"
    payload = {name: f"{i:064x}" for i, name in enumerate(_AWKWARD_NAMES)}
    mod._write_manifest(p, payload)
    assert mod._load_manifest(p) == payload


def test_load_manifest_reads_sha256sum_escaped_lines(tmp_path: Path) -> None:
    """GNU coreutils 9.4 manual, "Untagged output format": "if FILE contains a backslash,
    newline, or carriage return, the line is started with a backslash, and each problematic
    character in the file name is escaped with a backslash". These lines are what sha256sum 9.4
    printed for such names."""
    mod = _load_script_module()
    p = tmp_path / "m.txt"
    digest = hashlib.sha256(b"x").hexdigest()
    p.write_bytes(
        f"\\{digest}  back\\\\slash\n\\{digest}  car\\rret\n\\{digest}  new\\nline\n".encode()
    )
    assert mod._load_manifest(p) == {
        "back\\slash": digest,
        "car\rret": digest,
        "new\nline": digest,
    }


def test_load_manifest_reads_a_backslash_in_an_unescaped_line_as_itself(tmp_path: Path) -> None:
    """A line not started with a backslash is read as written, as sha256sum reads it: manifests
    written before names were escaped read as they did."""
    mod = _load_script_module()
    p = tmp_path / "m.txt"
    p.write_text(f"{'a' * 64}  data/a\\nb.txt\n", encoding="utf-8")
    assert mod._load_manifest(p) == {"data/a\\nb.txt": "a" * 64}


def test_load_manifest_reads_a_crlf_line_end_as_sha256sum_does(tmp_path: Path) -> None:
    """Measured: `sha256sum -c` (9.4) reports "a: OK" for a line "<sha>  a\\r\\n"."""
    mod = _load_script_module()
    p = tmp_path / "m.txt"
    p.write_bytes(f"{'a' * 64}  data/a.txt\r\n\\{'b' * 64}  data/c\\r\r\n".encode())
    assert mod._load_manifest(p) == {"data/a.txt": "a" * 64, "data/c\r": "b" * 64}


def test_load_manifest_reads_a_name_that_is_not_utf8(tmp_path: Path) -> None:
    """sha256sum writes a name's bytes as they are; the name reads as os.fsdecode gives it."""
    mod = _load_script_module()
    p = tmp_path / "m.txt"
    p.write_bytes(b"a" * 64 + b"  data/latin1-\xe9\n")
    assert mod._load_manifest(p) == {os.fsdecode(b"data/latin1-\xe9"): "a" * 64}


def test_write_manifest_refuses_a_name_that_is_not_utf8_and_keeps_the_old_one(
    tmp_path: Path,
) -> None:
    mod = _load_script_module()
    p = tmp_path / "m.txt"
    p.write_text(f"{'a' * 64}  data/a.txt\n", encoding="utf-8")
    with pytest.raises(mod.ManifestError, match="not UTF-8"):
        mod._write_manifest(p, {os.fsdecode(b"data/latin1-\xe9"): "b" * 64})
    assert p.read_text(encoding="utf-8") == f"{'a' * 64}  data/a.txt\n"


def test_load_manifest_refuses_an_unknown_escape(tmp_path: Path) -> None:
    """The manual: "any other backslash escape sequences are reserved for future use"."""
    mod = _load_script_module()
    p = tmp_path / "m.txt"
    p.write_text(f"\\{'a' * 64}  data/a\\tb.txt\n", encoding="utf-8")
    with pytest.raises(mod.ManifestError, match="escape"):
        mod._load_manifest(p)


# -------------------- stand-in restic and borg --------------------

_FAKE_RESTIC = r"""
import json, os, re, sys
from pathlib import Path

args = sys.argv[1:]
with open(os.environ["ARGV_LOG"], "a") as log:
    log.write(json.dumps(args) + "\n")
cmd = next(a for a in args if a in ("snapshots", "ls", "restore"))
rc = int(os.environ.get("FAKE_" + cmd.upper() + "_RC", "0"))
if rc:
    sys.stderr.write("fake restic failure\n")
    sys.exit(rc)
files = [f for f in os.environ.get("FAKE_FILES", "").split("\n") if f]
if "FAKE_FILES_JSON" in os.environ:
    files = json.loads(os.environ["FAKE_FILES_JSON"])
suffix = os.environ.get("FAKE_CONTENT_SUFFIX", "")
# FAKE_<COMMAND>_STDOUT: what the command prints instead, exiting 0.
if "FAKE_" + cmd.upper() + "_STDOUT" in os.environ:
    sys.stdout.write(os.environ["FAKE_" + cmd.upper() + "_STDOUT"])
    sys.exit(0)


def go_match(pattern, name):
    # filepath.Match: '\\' escapes the next character, '[...]' is a class, '*' and '?' stay
    # inside one path element.
    out, i = "", 0
    while i < len(pattern):
        c = pattern[i]
        if c == "\\" and i + 1 < len(pattern):
            out += re.escape(pattern[i + 1]); i += 2; continue
        if c == "[":
            j = pattern.index("]", i + 2)
            out += "[" + pattern[i + 1 : j] + "]"; i = j + 1; continue
        out += "[^/]*" if c == "*" else "[^/]" if c == "?" else re.escape(c)
        i += 1
    return re.fullmatch(out, name) is not None


if cmd == "snapshots":
    ids = os.environ.get("FAKE_SNAPSHOTS", "abc12345")
    print(json.dumps([{"short_id": s} for s in ids.split(",") if s]))
elif cmd == "ls":
    # restic is a Go program: encoding/json leaves non-ASCII characters as they are, U+0085
    # among them, so ensure_ascii=False.
    print(json.dumps({"struct_type": "snapshot", "short_id": "abc12345"}))
    print(json.dumps({"struct_type": "node", "type": "dir", "path": "/data"}))
    for f in files:
        print(json.dumps({"struct_type": "node", "type": "file", "path": f}, ensure_ascii=False))
elif cmd == "restore":
    target = Path(next(a.split("=", 1)[1] for a in args if a.startswith("--target=")))
    includes = [a.split("=", 1)[1] for a in args if a.startswith("--include=")]
    for f in files:
        # A file whose name holds "lost" is never restored: a restore that drops a file.
        if "lost" not in f and any(go_match(inc, f) for inc in includes):
            out = target / f.lstrip("/")
            out.parent.mkdir(parents=True, exist_ok=True)
            out.write_text("content of " + f + suffix)
            # A file whose name holds "locked" is restored without read permission, as restic
            # restores a file's recorded mode.
            if "locked" in f:
                out.chmod(0)
"""

_FAKE_BORG = r"""
import json, os, sys
from pathlib import Path

args = sys.argv[1:]
with open(os.environ["ARGV_LOG"], "a") as log:
    log.write(json.dumps([os.getcwd()] + args) + "\n")
files = [f for f in os.environ.get("FAKE_FILES", "").split("\n") if f]
if args[0] == "list" and "--json-lines" in args and "FAKE_ITEMS_STDOUT" in os.environ:
    sys.stdout.write(os.environ["FAKE_ITEMS_STDOUT"])
elif args[0] == "list" and "--json" in args:
    print(json.dumps({"archives": [{"name": "host-2026-01-01T00-00-00Z"}]}))
elif args[0] == "list":
    print(json.dumps({"type": "d", "path": "data"}))
    for f in files:
        print(json.dumps({"type": "-", "path": f}))
elif args[0] == "extract":
    for p in args[args.index("--") + 2 :]:
        assert p.startswith("pf:"), p
        out = Path.cwd() / p[3:]
        out.parent.mkdir(parents=True, exist_ok=True)
        out.write_text("content of " + p[3:])
"""


def _fake_env(tmp_path: Path, files: list[str], **extra: str) -> dict[str, str]:
    """A PATH whose first entry holds stand-in `restic` and `borg` serving `files`."""
    bin_dir = tmp_path / "bin"
    for name, body in (("restic", _FAKE_RESTIC), ("borg", _FAKE_BORG)):
        stand_in(bin_dir, name, body)
    return {
        **os.environ,
        "PATH": f"{bin_dir}{os.pathsep}{os.environ['PATH']}",
        "FAKE_FILES": "\n".join(files),
        "ARGV_LOG": str(tmp_path / "argv.log"),
        **extra,
    }


def _calls(tmp_path: Path) -> list[list[str]]:
    log = tmp_path / "argv.log"
    if not log.is_file():
        return []
    return [json.loads(line) for line in log.read_text(encoding="utf-8").splitlines()]


def _drill(tmp_path: Path, env: dict[str, str], *args: str) -> tuple[int, dict[str, object]]:
    report = tmp_path / "r.json"
    result = run_script(
        SCRIPT_PATH, "--repo", "/repo", "-K", "0", "--json-report", str(report), *args, env=env
    )
    payload: dict[str, object] = json.loads(report.read_text(encoding="utf-8"))
    return result.returncode, payload


def _errors(payload: dict[str, object]) -> list[str]:
    errors = payload["errors"]
    assert isinstance(errors, list)
    return [str(e) for e in cast("list[object]", errors)]


def _counts(payload: dict[str, object]) -> dict[str, int]:
    counts = payload["counts"]
    assert isinstance(counts, dict)
    return counts  # type: ignore[return-value]


# -------------------- CLI --------------------


def test_help_exits_zero() -> None:
    result = run_script(SCRIPT_PATH, "--help")
    assert result.returncode == 0
    assert "restore" in result.stdout.lower()


def test_help_says_how_a_manifest_holds_an_awkward_name() -> None:
    result = run_script(SCRIPT_PATH, "--help")
    assert result.returncode == 0
    assert "sha256sum" in result.stdout
    assert "backslash" in result.stdout


def test_version_prints_the_script_name_and_version() -> None:
    # docs/style.md, "Universal CLI flags": `<name> <version>`, as a shell script prints it.
    result = run_script(SCRIPT_PATH, "--version")
    assert result.returncode == 0
    assert result.stdout == f"restore-drill {__version__}\n"


def test_missing_repo_exits_two() -> None:
    result = run_script(SCRIPT_PATH, "--tool", "restic")
    assert result.returncode == 2


@pytest.mark.parametrize(
    ("tool", "repo"),
    [
        ("restic", "sftp:-oProxyCommand=touch MARKER:/repo"),
        ("restic", "sftp://-oX/repo"),
        ("borg", "-oProxyCommand=x@host:repo"),
        ("borg", "ssh://u@-oX:22/repo"),
    ],
)
def test_a_repo_whose_host_or_user_begins_with_a_dash_is_refused(
    tmp_path: Path, tool: str, repo: str
) -> None:
    """restic's sftp backend and borg start ssh with the host as an argument (remote_refusal)."""
    env = _fake_env(tmp_path, ["a.txt"])
    report = tmp_path / "r.json"
    result = run_script(
        SCRIPT_PATH,
        "--tool",
        tool,
        "--repo",
        repo,
        "--json-report",
        str(report),
        env=env,
        cwd=tmp_path,
    )
    assert result.returncode == 2
    assert 'begins with "-"' in result.stderr
    assert _calls(tmp_path) == []
    assert not (tmp_path / "MARKER").exists()
    assert any('begins with "-"' in e for e in _errors(json.loads(report.read_text())))


def test_dry_run_emits_v1_report(tmp_path: Path) -> None:
    report = tmp_path / "r.json"
    result = run_script(
        SCRIPT_PATH,
        "--dry-run",
        "--tool",
        "restic",
        "--repo",
        str(tmp_path / "no-such-repo"),
        "--json-report",
        str(report),
    )
    assert result.returncode == 0
    payload = json.loads(report.read_text(encoding="utf-8"))
    assert payload["schema_version"] == 1
    assert payload["name"] == "restore-drill"
    assert payload["category"] == "backup"
    assert payload["status"] == "dry-run"


def test_a_clean_drill_restores_every_sampled_file(tmp_path: Path) -> None:
    env = _fake_env(tmp_path, ["/data/a.txt", "/data/with space/c d.txt"])
    rc, payload = _drill(tmp_path, env)
    assert rc == 0
    assert payload["status"] == "success"
    assert _counts(payload)["files_checked"] == 2


def test_a_path_holding_a_backslash_is_restored(tmp_path: Path) -> None:
    """restic matches --include with Go's filepath.Match, where '\\' escapes the next character:
    glob.escape leaves a backslash alone, so `b\\c.txt` became a pattern for `bc.txt`."""
    files = ["/data/b\\c.txt", "/data/a[1].txt", "/data/q?.txt", "/data/s*.txt"]
    env = _fake_env(tmp_path, files)
    rc, payload = _drill(tmp_path, env)
    assert _counts(payload)["files_not_restored"] == 0
    assert rc == 0
    includes = [a for call in _calls(tmp_path) for a in call if a.startswith("--include=")]
    assert "--include=/data/b\\\\c.txt" in includes
    assert "--include=/data/a\\[1].txt" in includes


def test_a_sampled_file_the_restore_did_not_return_fails_the_drill(tmp_path: Path) -> None:
    env = _fake_env(tmp_path, ["/data/a.txt", "/data/lost.txt"])
    rc, payload = _drill(tmp_path, env)
    assert rc == 1
    assert payload["status"] == "failure"
    assert _counts(payload)["files_not_restored"] == 1
    assert any("not restored" in e for e in _errors(payload))


def test_a_restored_file_that_cannot_be_read_is_status_two_not_a_traceback(
    tmp_path: Path,
) -> None:
    """A restored file the drill may not open (its recorded mode is 000) was not checked: the
    run reports it and exits 2, after the other files."""
    env = _fake_env(tmp_path, ["/data/a.txt", "/data/locked.txt"])
    rc, payload = _drill(tmp_path, env)
    assert rc == 2
    assert payload["status"] == "failure"
    assert any("locked.txt" in e and "could not be read" in e for e in _errors(payload))
    assert _counts(payload)["files_checked"] == 1


def test_a_snapshot_with_no_files_is_a_finding_not_a_pass(tmp_path: Path) -> None:
    env = _fake_env(tmp_path, [])
    rc, payload = _drill(tmp_path, env)
    assert rc == 1
    assert payload["status"] == "failure"
    assert _counts(payload)["snapshots_empty"] == 1


def test_a_repository_with_no_snapshots_is_status_two(tmp_path: Path) -> None:
    env = _fake_env(tmp_path, ["/data/a.txt"], FAKE_SNAPSHOTS="")
    rc, payload = _drill(tmp_path, env)
    assert rc == 2
    assert payload["status"] == "failure"


def test_a_failing_snapshot_listing_is_status_two_with_restic_s_meaning(tmp_path: Path) -> None:
    env = _fake_env(tmp_path, ["/data/a.txt"], FAKE_SNAPSHOTS_RC="12")
    rc, payload = _drill(tmp_path, env)
    assert rc == 2
    assert any("wrong password" in e for e in _errors(payload))


def test_a_failed_restore_is_status_two_after_the_other_snapshots(tmp_path: Path) -> None:
    env = _fake_env(tmp_path, ["/data/a.txt"], FAKE_RESTORE_RC="1", FAKE_SNAPSHOTS="s1,s2")
    rc, payload = _drill(tmp_path, env, "-N", "2")
    assert rc == 2
    assert payload["status"] == "failure"
    restores = [c for c in _calls(tmp_path) if "restore" in c]
    assert len(restores) == 2


def test_a_manifest_that_does_not_exist_is_a_hard_failure(tmp_path: Path) -> None:
    env = _fake_env(tmp_path, ["/data/a.txt"])
    result = run_script(
        SCRIPT_PATH, "--repo", "/repo", "-K", "0", "--manifest", str(tmp_path / "typo.txt"), env=env
    )
    assert result.returncode == 2
    assert "manifest not found" in result.stderr + result.stdout


def test_a_manifest_line_that_cannot_be_read_is_a_hard_failure(tmp_path: Path) -> None:
    env = _fake_env(tmp_path, ["/data/a.txt"])
    manifest = tmp_path / "m.txt"
    manifest.write_text("abc123  data/a.txt\n", encoding="utf-8")
    result = run_script(SCRIPT_PATH, "--repo", "/repo", "--manifest", str(manifest), env=env)
    assert result.returncode == 2
    assert _calls(tmp_path) == []


def test_record_manifest_without_manifest_is_refused_before_any_restore(tmp_path: Path) -> None:
    env = _fake_env(tmp_path, ["/data/a.txt"])
    result = run_script(SCRIPT_PATH, "--repo", "/repo", "--record-manifest", env=env)
    assert result.returncode == 2
    assert _calls(tmp_path) == []


def test_files_absent_from_an_existing_manifest_fail_the_drill(tmp_path: Path) -> None:
    env = _fake_env(tmp_path, ["/data/a.txt"])
    manifest = tmp_path / "m.txt"
    manifest.write_text("# recorded elsewhere\n", encoding="utf-8")
    rc, payload = _drill(tmp_path, env, "--manifest", str(manifest))
    assert _counts(payload)["files_missing_in_manifest"] == 1
    assert rc == 1


def test_a_mismatch_is_a_finding(tmp_path: Path) -> None:
    env = _fake_env(tmp_path, ["/data/a.txt"], FAKE_CONTENT_SUFFIX=" changed")
    manifest = tmp_path / "m.txt"
    manifest.write_text(f"{_sha('content of /data/a.txt')}  data/a.txt\n", encoding="utf-8")
    rc, payload = _drill(tmp_path, env, "--manifest", str(manifest))
    assert rc == 1
    assert _counts(payload)["files_mismatched"] == 1


def test_record_manifest_never_overwrites_after_a_mismatch(tmp_path: Path) -> None:
    env = _fake_env(tmp_path, ["/data/a.txt"], FAKE_CONTENT_SUFFIX=" changed")
    manifest = tmp_path / "m.txt"
    recorded = f"{_sha('content of /data/a.txt')}  data/a.txt\n"
    manifest.write_text(recorded, encoding="utf-8")
    rc, payload = _drill(tmp_path, env, "--manifest", str(manifest), "--record-manifest")
    assert rc == 1
    assert manifest.read_text(encoding="utf-8") == recorded
    assert any("not updated" in e for e in _errors(payload))


def test_record_manifest_keeps_the_entries_it_did_not_sample(tmp_path: Path) -> None:
    env = _fake_env(tmp_path, ["/data/a.txt"])
    manifest = tmp_path / "m.txt"
    other = f"{'f' * 64}  data/other.txt\n"
    manifest.write_text(other, encoding="utf-8")
    rc, _ = _drill(tmp_path, env, "--manifest", str(manifest), "--record-manifest")
    assert rc == 0
    text = manifest.read_text(encoding="utf-8")
    assert other in text
    assert f"{_sha('content of /data/a.txt')}  data/a.txt\n" in text


def test_a_recorded_manifest_holding_a_newline_name_is_read_back_by_the_next_run(
    tmp_path: Path,
) -> None:
    """The reviewer's case: --record-manifest replaced a good manifest with one the next run
    refused ("not '<sha256>  <path>'"), so every later drill exited 2."""
    names = ["/data/new\nline", "/data/a.txt", "/data/nel\x85ls ps"]
    env = _fake_env(tmp_path, [], FAKE_FILES_JSON=json.dumps(names))
    manifest = tmp_path / "m.txt"
    other = f"{'f' * 64}  data/other.txt\n"
    manifest.write_text(other, encoding="utf-8")
    rc, _ = _drill(tmp_path, env, "--manifest", str(manifest), "--record-manifest")
    assert rc == 0
    rc, payload = _drill(tmp_path, env, "--manifest", str(manifest))
    assert rc == 0, _errors(payload)
    assert _counts(payload)["files_matched"] == 3
    assert other in manifest.read_text(encoding="utf-8")


def test_a_restic_ls_that_prints_nothing_is_status_two_not_an_empty_snapshot(
    tmp_path: Path,
) -> None:
    """`restic ls --json` prints the snapshot before its nodes; without it the listing was not
    read, which is not a snapshot holding no file (exit 1)."""
    env = _fake_env(tmp_path, ["/data/a.txt"], FAKE_LS_STDOUT="")
    rc, payload = _drill(tmp_path, env)
    assert rc == 2
    assert any("restic ls" in e and "no snapshot" in e for e in _errors(payload))
    assert _counts(payload).get("snapshots_empty", 0) == 0


def test_a_restic_ls_node_without_a_path_is_status_two(tmp_path: Path) -> None:
    out = '{"struct_type": "snapshot"}\n{"struct_type": "node", "type": "file"}\n'
    env = _fake_env(tmp_path, ["/data/a.txt"], FAKE_LS_STDOUT=out)
    rc, payload = _drill(tmp_path, env)
    assert rc == 2
    assert any("restic ls" in e for e in _errors(payload))


def test_a_restic_snapshot_without_an_id_is_status_two(tmp_path: Path) -> None:
    """One snapshot of two listed without its short_id was dropped, and the drill chose among
    the rest as though the listing were whole."""
    out = json.dumps([{"short_id": "abc12345"}, {"id": "no-short-id"}])
    env = _fake_env(tmp_path, ["/data/a.txt"], FAKE_SNAPSHOTS_STDOUT=out)
    rc, payload = _drill(tmp_path, env)
    assert rc == 2
    assert any("short_id" in e for e in _errors(payload))
    assert not [c for c in _calls(tmp_path) if "restore" in c]


def test_a_borg_listing_that_prints_nothing_is_status_two_not_an_empty_archive(
    tmp_path: Path,
) -> None:
    env = _fake_env(tmp_path, ["data/a.txt"], FAKE_ITEMS_STDOUT="")
    rc, payload = _drill(tmp_path, env, "--tool", "borg")
    assert rc == 2
    assert any("borg list" in e and "no item" in e for e in _errors(payload))
    assert _counts(payload).get("snapshots_empty", 0) == 0


def test_a_borg_item_without_a_type_is_status_two(tmp_path: Path) -> None:
    env = _fake_env(tmp_path, ["data/a.txt"], FAKE_ITEMS_STDOUT='{"path": "data/a.txt"}\n')
    rc, payload = _drill(tmp_path, env, "--tool", "borg")
    assert rc == 2
    assert any("borg list" in e for e in _errors(payload))


def test_a_manifest_that_cannot_be_written_is_reported_and_exits_2(tmp_path: Path) -> None:
    # A manifest reached through a symbolic link is read, and its rewrite refused: the refusal
    # was an uncaught OSError, a traceback with exit 1.
    env = _fake_env(tmp_path, ["/data/a.txt"])
    real = tmp_path / "real-manifest.txt"
    real.write_text(f"{'f' * 64}  data/other.txt\n", encoding="utf-8")
    manifest = tmp_path / "m.txt"
    manifest.symlink_to(real)
    rc, payload = _drill(tmp_path, env, "--manifest", str(manifest), "--record-manifest")
    assert rc == 2
    assert any("symbolic link" in e for e in _errors(payload))
    assert payload["status"] == "failure"
    assert manifest.is_symlink()


def test_borg_extracts_each_sampled_file_as_a_literal_path(tmp_path: Path) -> None:
    """borg's extract documentation: PATH arguments default to pp:, a path-prefix match, and
    pf: matches one full path; archived paths never start with '/'."""
    env = _fake_env(tmp_path, ["data/a.txt", "data/a.txt.bak", "data/x|y.txt"])
    rc, payload = _drill(tmp_path, env, "--tool", "borg")
    assert rc == 0, payload
    assert _counts(payload)["files_checked"] == 3
    extract = next(c for c in _calls(tmp_path) if "extract" in c)
    assert "pf:data/a.txt" in extract
    assert "pf:data/x|y.txt" in extract


# -------------------- real restic --------------------


def _restic_repo(tmp_path: Path, names: list[str]) -> dict[str, str]:
    restic = shutil.which("restic")
    assert restic is not None
    env: dict[str, str] = {**os.environ, "RESTIC_PASSWORD": "drill-test", "HOME": str(tmp_path)}
    src = tmp_path / "src"
    src.mkdir()
    for name in names:
        (src / name).write_text(name * 8, encoding="utf-8")
    repo = str(tmp_path / "repo")
    for argv in ([restic, "init", "--repo", repo], [restic, "--repo", repo, "backup", str(src)]):
        subprocess.run(argv, check=True, env=env, capture_output=True)  # noqa: S603 - argv from shutil.which
    return env


@pytest.mark.requires("restic")
def test_drill_against_real_restic_repo(tmp_path: Path) -> None:
    """End-to-end drill: init repo -> snapshot -> record a manifest -> compare against it."""
    env = _restic_repo(tmp_path, ["alpha.txt", "beta.txt"])
    manifest = tmp_path / "manifest.txt"
    report = tmp_path / "drill.json"
    base = ["--repo", str(tmp_path / "repo"), "-K", "0", "--seed", "42", "--manifest"]
    base += [str(manifest), "--json-report", str(report)]
    record = run_script(SCRIPT_PATH, *base, "--record-manifest", env=env)
    assert record.returncode == 0, record.stderr
    payload = json.loads(report.read_text(encoding="utf-8"))
    assert payload["counts"]["files_checked"] == 2
    verify = run_script(SCRIPT_PATH, *base, env=env)
    assert verify.returncode == 0, verify.stderr
    payload = json.loads(report.read_text(encoding="utf-8"))
    assert payload["counts"]["files_matched"] == 2


@pytest.mark.requires("restic")
def test_real_restic_restores_names_with_pattern_characters(tmp_path: Path) -> None:
    """Measured with restic 0.16.4: an --include from glob.escape restored no `b\\c.txt`."""
    env = _restic_repo(tmp_path, ["b\\c.txt", "bc.txt", "a[1].txt", "q?.txt", "s*.txt"])
    report = tmp_path / "r.json"
    result = run_script(
        SCRIPT_PATH,
        *("--repo", str(tmp_path / "repo"), "-K", "0", "--json-report", str(report)),
        env=env,
    )
    assert result.returncode == 0, result.stderr
    payload = json.loads(report.read_text(encoding="utf-8"))
    assert payload["counts"]["files_not_restored"] == 0
    assert payload["counts"]["files_checked"] == 5


def test_dry_run_restores_nothing_and_changes_nothing(tmp_path: Path) -> None:
    work = tmp_path / "work"
    temporary = tmp_path / "tmp"
    work.mkdir()
    temporary.mkdir()
    env = _fake_env(tmp_path, ["a.txt"], TMPDIR=str(temporary))
    before = (tree_snapshot(work), tree_snapshot(temporary))
    done = run_script(
        SCRIPT_PATH,
        "--tool",
        "restic",
        "--repo",
        str(work / "repo"),
        "--dry-run",
        env=env,
        cwd=work,
    )
    assert done.returncode == 0, done.stderr
    assert (tree_snapshot(work), tree_snapshot(temporary)) == before
    assert _calls(tmp_path) == []
