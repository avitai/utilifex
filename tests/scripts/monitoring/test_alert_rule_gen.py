"""Tests for `scripts/monitoring/alert-rule-gen.py`, through its command line.

The expected tiers are those of the Google SRE Workbook, "Alerting on SLOs"
(https://sre.google/workbook/alerting-on-slos/), section "Multiwindow,
Multi-Burn-Rate Alerts", for a 30-day SLO:

    Page    1 hour  / 5 minutes   burn rate 14.4   2% of the budget
    Page    6 hours / 30 minutes  burn rate 6      5%
    Ticket  1 day   / 2 hours     burn rate 3     10%
    Ticket  3 days  / 6 hours     burn rate 1     10%

The Workbook's rules join the two windows of a tier with `and` and the two
tiers of a severity with `or` ("expr: ( ...ratio_rate1h... > (14.4*0.001) and
...ratio_rate5m... > (14.4*0.001) ) or ( ...ratio_rate6h... > (6*0.001) and
...ratio_rate30m... > (6*0.001) )", "severity: page"). The maintained generator
sloth ships the same numbers in internal/alert/windows/google-30d.yaml and
renders each side as `max(...) without (sloth_window)`.

`promtool` is not installed where these tests run, so the rule file is checked
by a YAML parse plus the label-set rule of PromQL's `and`: it keeps "the
elements of vector1 for which there are elements in vector2 with exactly
matching label sets", and an aggregation's `without` "removes the listed labels"
(https://prometheus.io/docs/prometheus/latest/querying/operators/).
"""

from __future__ import annotations

import json
import re
from pathlib import Path
from typing import Any, cast

import pytest
import yaml

from script_runner import run_script, stand_in, tree_snapshot

REPO_ROOT = Path(__file__).resolve().parents[3]
SCRIPT_PATH = REPO_ROOT / "scripts" / "monitoring" / "alert-rule-gen.py"

WORKBOOK_TIERS: dict[str, set[tuple[str, str, float]]] = {
    "page": {("1h", "5m", 14.4), ("6h", "30m", 6.0)},
    "ticket": {("1d", "2h", 3.0), ("3d", "6h", 1.0)},
}
RECORDING_WINDOWS = {"5m", "30m", "1h", "2h", "6h", "1d", "3d"}

# One side of a tier: max(<record>{slo="<name>"} > (<factor> * <budget>)) without (window)
SIDE_RE = re.compile(
    r"max\((?P<record>slo:sli_error:ratio_rate(?P<window>\w+))\{slo=\"(?P<slo>[^\"]+)\"\}"
    r" > \((?P<factor>[\d.]+) \* (?P<budget>[\d.]+)\)\) without \((?P<without>[^)]*)\)"
)


def _spec_text(name: str = "api", obj: float = 99.9, extra: str = "") -> str:
    return (
        "[[slo]]\n"
        f'name = "{name}"\n'
        f'description = "{name} availability"\n'
        f"objective = {obj}\n"
        'slo_window = "30d"\n'
        'sli = """\n'
        'sum(rate(http_requests_total{job="api",code=~"5.."}[%WINDOW%]))\n'
        "/\n"
        'sum(rate(http_requests_total{job="api"}[%WINDOW%]))\n'
        '"""\n'
        f"{extra}"
    )


def _generate(tmp_path: Path, spec_text: str, *args: str) -> tuple[int, str, dict[str, Any]]:
    """Run the script on `spec_text`; return its status, its stderr and its report."""
    spec = tmp_path / "s.toml"
    spec.write_text(spec_text, encoding="utf-8")
    report = tmp_path / "r.json"
    result = run_script(SCRIPT_PATH, "--spec", str(spec), "--json-report", str(report), *args)
    payload = cast("dict[str, Any]", json.loads(report.read_text(encoding="utf-8")))
    return result.returncode, result.stderr, payload


def _rules(tmp_path: Path, spec_text: str) -> list[dict[str, Any]]:
    out = tmp_path / "rules.yml"
    rc, err, _ = _generate(tmp_path, spec_text, "--output", str(out))
    assert rc == 0, err
    loaded = cast("dict[str, Any]", yaml.safe_load(out.read_text(encoding="utf-8")))
    return [rule for group in loaded["groups"] for rule in group["rules"]]


def _alerts(rules: list[dict[str, Any]]) -> dict[str, dict[str, Any]]:
    return {str(rule["labels"]["severity"]): rule for rule in rules if "alert" in rule}


def _tiers(expr: str) -> list[tuple[dict[str, str], dict[str, str]]]:
    """The `and` pairs of an alert expression, split on its top-level `or`."""
    pairs: list[tuple[dict[str, str], dict[str, str]]] = []
    for branch in re.split(r"\n\s*or\s*\n", expr.strip()):
        sides = [m.groupdict() for m in SIDE_RE.finditer(branch)]
        assert len(sides) == 2, branch
        assert re.search(r"\)\s*and\s*max\(", branch), branch
        pairs.append((sides[0], sides[1]))
    return pairs


def test_alerts_implement_the_workbook_tiers(tmp_path: Path) -> None:
    """Each severity carries exactly the Workbook's two tiers, at 14.4, 6, 3 and 1."""
    alerts = _alerts(_rules(tmp_path, _spec_text()))
    assert set(alerts) == {"page", "ticket"}
    for severity, expected in WORKBOOK_TIERS.items():
        found: set[tuple[str, str, float]] = set()
        for long_side, short_side in _tiers(str(alerts[severity]["expr"])):
            assert long_side["factor"] == short_side["factor"]
            assert long_side["budget"] == short_side["budget"] == "0.001"
            found.add((long_side["window"], short_side["window"], float(long_side["factor"])))
        assert found == expected, severity


def test_budget_is_exact_for_four_nines(tmp_path: Path) -> None:
    alerts = _alerts(_rules(tmp_path, _spec_text(obj=99.99)))
    sides = [side for pair in _tiers(str(alerts["page"]["expr"])) for side in pair]
    assert {side["budget"] for side in sides} == {"0.0001"}


def test_recording_rules_cover_every_window_the_alerts_read(tmp_path: Path) -> None:
    rules = _rules(tmp_path, _spec_text())
    recorded = {str(rule["record"]): rule for rule in rules if "record" in rule}
    assert {name.removeprefix("slo:sli_error:ratio_rate") for name in recorded} == (
        RECORDING_WINDOWS
    )
    for name, rule in recorded.items():
        window = name.removeprefix("slo:sli_error:ratio_rate")
        assert rule["labels"] == {"slo": "api", "window": window}
        assert f"[{window}]" in rule["expr"]
        assert "%WINDOW%" not in rule["expr"]
    read = {
        side["record"]
        for alert in _alerts(rules).values()
        for pair in _tiers(str(alert["expr"]))
        for side in pair
    }
    assert read <= set(recorded)


def test_and_operands_have_matching_label_sets(tmp_path: Path) -> None:
    """Both sides of each `and` keep the same labels, or the alert never fires."""
    rules = _rules(tmp_path, _spec_text())
    recorded = {
        str(rule["record"]): {str(k): str(v) for k, v in rule["labels"].items()}
        for rule in rules
        if "record" in rule
    }
    for alert in _alerts(rules).values():
        for long_side, short_side in _tiers(str(alert["expr"])):
            kept: list[dict[str, str]] = []
            for side in (long_side, short_side):
                dropped = {name.strip() for name in side["without"].split(",")}
                kept.append({k: v for k, v in recorded[side["record"]].items() if k not in dropped})
            assert kept[0] == kept[1], alert["alert"]


def test_alert_labels_carry_user_labels_and_severity(tmp_path: Path) -> None:
    extra = (
        "[slo.labels]\n"
        'team = "platform"\n'
        'note = "a\\\\b \\"c\\" it\'s"\n'
        'severity_page = "pager"\n'
        'severity_ticket = "slack"\n'
    )
    alerts = _alerts(_rules(tmp_path, _spec_text(extra=extra)))
    assert set(alerts) == {"pager", "slack"}
    page = alerts["pager"]["labels"]
    assert page == {"team": "platform", "note": 'a\\b "c" it\'s', "slo": "api", "severity": "pager"}
    assert "for" not in alerts["pager"]


def test_description_with_apostrophe_renders_valid_yaml(tmp_path: Path) -> None:
    spec = _spec_text().replace('description = "api availability"', 'description = "the API\'s"')
    alerts = _alerts(_rules(tmp_path, spec))
    assert alerts["page"]["annotations"]["description"].startswith("the API's; ")


def test_writes_rule_file_and_report(tmp_path: Path) -> None:
    out = tmp_path / "rules.yml"
    rc, err, payload = _generate(tmp_path, _spec_text(), "--output", str(out))
    assert rc == 0, err
    assert payload["status"] == "success"
    assert payload["counts"]["slos"] == 1
    assert out.read_text(encoding="utf-8").startswith("# Generated by")


def test_stdout_is_the_default_output(tmp_path: Path) -> None:
    spec = tmp_path / "s.toml"
    spec.write_text(_spec_text(), encoding="utf-8")
    result = run_script(SCRIPT_PATH, "--spec", str(spec))
    assert result.returncode == 0, result.stderr
    assert "SLO_BurnRate_api_page" in result.stdout


@pytest.mark.parametrize(
    ("spec_text", "message"),
    [
        (_spec_text(obj=100.0), "objective"),
        ('[[slo]]\nname = "x"\nobjective = 99.9\nsli = "rate(req[5m])"\n', "%WINDOW%"),
        (_spec_text() + _spec_text(), "duplicate"),
        (_spec_text().replace('slo_window = "30d"', 'slo_window = "28d"'), "30d"),
        (_spec_text(name="a b"), "name"),
        (_spec_text(extra='[slo.labels]\n"bad-key" = "x"\n'), "label name"),
        (_spec_text(extra='[slo.labels]\nseverity = "x"\n'), "severity"),
        (_spec_text(extra="[slo.labels]\nteam = 3\n"), "string"),
        ("not toml =", "could not parse spec"),
        ("[other]\n", "[[slo]]"),
    ],
    ids=[
        "objective-100",
        "no-window-marker",
        "duplicate-name",
        "window-28d",
        "name-with-space",
        "bad-label-name",
        "reserved-label",
        "non-string-label",
        "not-toml",
        "no-slo-table",
    ],
)
def test_bad_spec_exits_2_with_a_report(tmp_path: Path, spec_text: str, message: str) -> None:
    rc, err, payload = _generate(tmp_path, spec_text, "--output", str(tmp_path / "o.yml"))
    assert rc == 2
    assert payload["status"] == "failure"
    assert any(message in e for e in payload["errors"]), (payload["errors"], err)
    assert not (tmp_path / "o.yml").exists()


def test_missing_spec_errors(tmp_path: Path) -> None:
    result = run_script(SCRIPT_PATH, "--spec", str(tmp_path / "missing.toml"))
    assert result.returncode == 2


def test_unwritable_output_exits_2_without_a_traceback(tmp_path: Path) -> None:
    blocker = tmp_path / "file"
    blocker.write_text("x", encoding="utf-8")
    rc, err, payload = _generate(tmp_path, _spec_text(), "--output", str(blocker / "rules.yml"))
    assert rc == 2
    assert "Traceback" not in err
    assert payload["status"] == "failure"


def _stand_in_promtool(tmp_path: Path, exit_code: int) -> dict[str, str]:
    """A `promtool` first on PATH that records its arguments and exits `exit_code`.

    Prometheus documents `promtool check rules`: valid input "exits with a 0 return
    status"; otherwise "it prints an error message to standard error and exits with a
    1 return status".
    """
    bin_dir = tmp_path / "bin"
    log = tmp_path / "promtool.log"
    stand_in(
        bin_dir,
        "promtool",
        "import shutil, sys\n"
        f"open({str(log)!r}, 'a').write(' '.join(sys.argv[1:3]) + '\\n')\n"
        f"shutil.copy(sys.argv[3], {str(tmp_path / 'checked.yml')!r})\n"
        f"sys.exit({exit_code})\n",
    )
    return {"PATH": f"{bin_dir}:/usr/bin:/bin", "HOME": str(tmp_path)}


def test_validate_checks_the_rules_before_writing(tmp_path: Path) -> None:
    env = _stand_in_promtool(tmp_path, 0)
    spec = tmp_path / "s.toml"
    spec.write_text(_spec_text(), encoding="utf-8")
    out = tmp_path / "rules.yml"
    result = run_script(
        SCRIPT_PATH, "--spec", str(spec), "--output", str(out), "--validate", env=env
    )
    assert result.returncode == 0, result.stderr
    assert (tmp_path / "promtool.log").read_text(encoding="utf-8") == "check rules\n"
    assert (tmp_path / "checked.yml").read_text(encoding="utf-8") == out.read_text(encoding="utf-8")


def test_validate_on_stdout_still_runs_promtool(tmp_path: Path) -> None:
    env = _stand_in_promtool(tmp_path, 0)
    spec = tmp_path / "s.toml"
    spec.write_text(_spec_text(), encoding="utf-8")
    result = run_script(SCRIPT_PATH, "--spec", str(spec), "--validate", env=env)
    assert result.returncode == 0, result.stderr
    assert (tmp_path / "promtool.log").exists()
    assert "SLO_BurnRate_api_page" in result.stdout


def test_rules_promtool_rejects_exit_2_and_leave_the_output_alone(tmp_path: Path) -> None:
    env = _stand_in_promtool(tmp_path, 1)
    spec = tmp_path / "s.toml"
    spec.write_text(_spec_text(), encoding="utf-8")
    out = tmp_path / "rules.yml"
    out.write_text("previous\n", encoding="utf-8")
    result = run_script(
        SCRIPT_PATH, "--spec", str(spec), "--output", str(out), "--validate", env=env
    )
    assert result.returncode == 2
    assert out.read_text(encoding="utf-8") == "previous\n"


def test_validate_without_promtool_exits_2(tmp_path: Path) -> None:
    empty_bin = tmp_path / "empty-bin"
    empty_bin.mkdir()
    spec = tmp_path / "s.toml"
    spec.write_text(_spec_text(), encoding="utf-8")
    out = tmp_path / "rules.yml"
    result = run_script(
        SCRIPT_PATH,
        "--spec",
        str(spec),
        "--output",
        str(out),
        "--validate",
        env={"PATH": str(empty_bin), "HOME": str(tmp_path)},
    )
    assert result.returncode == 2
    assert "promtool" in result.stderr
    assert not out.exists()


def test_help_exits_zero() -> None:
    result = run_script(SCRIPT_PATH, "--help")
    assert result.returncode == 0
    assert "slo" in result.stdout.lower()


def test_dry_run_writes_no_rule_file_and_changes_nothing(tmp_path: Path) -> None:
    out = tmp_path / "rules"
    out.mkdir()
    spec = tmp_path / "s.toml"
    spec.write_text(_spec_text(), encoding="utf-8")
    before = tree_snapshot(tmp_path)
    done = run_script(
        SCRIPT_PATH, "--spec", str(spec), "--output", str(out / "slo.yml"), "--dry-run"
    )
    assert done.returncode == 0, done.stderr
    assert tree_snapshot(tmp_path) == before


def test_an_output_it_could_not_write_is_refused_before_promtool_runs(tmp_path: Path) -> None:
    # The rule file is written after the check; checked only then, an --output that is a
    # directory would be refused after promtool had run.
    env = _stand_in_promtool(tmp_path, 0)
    (tmp_path / "out.yml").mkdir()
    spec = tmp_path / "s.toml"
    spec.write_text(_spec_text(), encoding="utf-8")
    done = run_script(
        SCRIPT_PATH,
        "--spec",
        str(spec),
        "--output",
        str(tmp_path / "out.yml"),
        "--validate",
        env=env,
    )
    assert done.returncode == 2
    assert str(tmp_path / "out.yml") in done.stderr
    assert not (tmp_path / "promtool.log").exists()
