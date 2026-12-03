"""Tests for `utilifex.conditions`."""

from __future__ import annotations

import pytest

from utilifex.conditions import split_condition

# The operator sets of the scripts that parse conditions.
WHERE_OPS = ("=~", "!~", "!=", "<=", ">=", "<", ">", "=")  # csv-transform --where
FIELD_OPS = ("=~", "!~", "!=", "=", "~")  # structured-log-grep --field
MATCHER_OPS = ("=~", "!~", "!=", "=")  # alertmanager-silence matchers


@pytest.mark.parametrize(
    ("text", "operators", "expected"),
    [
        ("age=18", WHERE_OPS, ("age", "=", "18")),
        ("age>=18", WHERE_OPS, ("age", ">=", "18")),
        ("age<18", WHERE_OPS, ("age", "<", "18")),
        ("age!=30", WHERE_OPS, ("age", "!=", "30")),
        ("email=~@example\\.com$", WHERE_OPS, ("email", "=~", "@example\\.com$")),
        ("level=error", FIELD_OPS, ("level", "=", "error")),
        ("msg=~timeout|connect", FIELD_OPS, ("msg", "=~", "timeout|connect")),
        ("alertname=DiskFull", MATCHER_OPS, ("alertname", "=", "DiskFull")),
        ("severity!=info", MATCHER_OPS, ("severity", "!=", "info")),
        ("region=~eu-.*", MATCHER_OPS, ("region", "=~", "eu-.*")),
        ("region!~us-.*", MATCHER_OPS, ("region", "!~", "us-.*")),
    ],
)
def test_splits_name_operator_value(
    text: str, operators: tuple[str, ...], expected: tuple[str, str, str]
) -> None:
    assert split_condition(text, operators) == expected


def test_takes_the_longest_operator_at_the_first_position() -> None:
    assert split_condition("a>=1", (">", ">=", "=")) == ("a", ">=", "1")
    assert split_condition("a=~b", ("=", "=~")) == ("a", "=~", "b")


@pytest.mark.parametrize(
    ("text", "operators", "expected"),
    [
        ("expr=up!=1", ("=", "!="), ("expr", "=", "up!=1")),
        ("expr=up!=1", MATCHER_OPS, ("expr", "=", "up!=1")),
        ("path!=a=~b", MATCHER_OPS, ("path", "!=", "a=~b")),
        ("name=a<b", WHERE_OPS, ("name", "=", "a<b")),
        ("path!=a=b", WHERE_OPS, ("path", "!=", "a=b")),
        ("score>=1=~2", WHERE_OPS, ("score", ">=", "1=~2")),
        ("url=a=~b", FIELD_OPS, ("url", "=", "a=~b")),
        ("msg!=a=b", FIELD_OPS, ("msg", "!=", "a=b")),
    ],
)
def test_an_operator_inside_the_value_stays_in_the_value(
    text: str, operators: tuple[str, ...], expected: tuple[str, str, str]
) -> None:
    assert split_condition(text, operators) == expected


def test_strips_whitespace_around_name_and_value() -> None:
    assert split_condition("  age >= 18 ", WHERE_OPS) == ("age", ">=", "18")


def test_an_empty_value_is_kept() -> None:
    assert split_condition("error_code~", FIELD_OPS) == ("error_code", "~", "")
    assert split_condition("col=", WHERE_OPS) == ("col", "=", "")


def test_a_value_after_a_suffix_operator_is_returned_for_the_caller_to_judge() -> None:
    assert split_condition("msg~foo", FIELD_OPS) == ("msg", "~", "foo")


@pytest.mark.parametrize("text", ["just-a-key", "", "   "])
def test_raises_naming_the_text_when_no_operator_occurs(text: str) -> None:
    with pytest.raises(ValueError, match="no operator") as excinfo:
        split_condition(text, WHERE_OPS)
    assert repr(text) in str(excinfo.value)


@pytest.mark.parametrize("text", ["=18", "  =18", ">=18", "~", "!=a=b"])
def test_raises_naming_the_text_when_the_name_is_empty(text: str) -> None:
    with pytest.raises(ValueError, match="empty name") as excinfo:
        split_condition(text, WHERE_OPS + ("~",))
    assert repr(text) in str(excinfo.value)
