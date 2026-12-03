"""Conditions of the form `NAME<op>VALUE`, as filter and matcher options take them.

`csv-transform --where`, `structured-log-grep --field` and the matchers of
`alertmanager-silence` all read a name, an operator from a fixed set and a
value. The value may itself hold operators (`expr=up!=1`), so the split is at
the first operator in the text; the operator set and what each operator means
stay with the caller.
"""

from __future__ import annotations

from collections.abc import Sequence


def split_condition(text: str, operators: Sequence[str]) -> tuple[str, str, str]:
    """Split `text` into `(name, operator, value)` at its first operator.

    The split is at the first position where any of `operators` occurs, with
    the longest operator that matches there, so `a>=1` with `>`, `>=` and `=`
    gives `("a", ">=", "1")` and `expr=up!=1` with `=` and `!=` gives
    `("expr", "=", "up!=1")`. Whitespace around the name and the value is
    stripped; an empty value is returned as it is, for the caller to judge.

    Args:
        text: The condition as given on the command line.
        operators: The operators the caller accepts.

    Returns:
        The name, the operator and the value.

    Raises:
        ValueError: No operator occurs in `text`, or the name before the
            first one is empty. The message names `text`.
    """
    for position in range(len(text)):
        matches = [op for op in operators if op and text.startswith(op, position)]
        if not matches:
            continue
        operator = max(matches, key=len)
        name = text[:position].strip()
        if not name:
            msg = f"empty name before {operator!r} in {text!r}"
            raise ValueError(msg)
        return name, operator, text[position + len(operator) :].strip()
    msg = f"no operator ({', '.join(operators)}) in {text!r}"
    raise ValueError(msg)
