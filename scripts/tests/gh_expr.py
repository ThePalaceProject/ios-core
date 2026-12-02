"""Evaluate a GitHub Actions `if:` expression for the workflow tests.

The subset these workflows use: ==, !=, &&, ||, !, parentheses, 'string'
literals, true/false, dotted context names, always(), cancelled(),
contains(<context>, 'x') and startsWith(<context>, 'x'). A context name is
looked up in the dict the test passes; an unknown one fails the test rather
than reading as empty, so a condition cannot pass by naming something the test
did not think of. `labels.*.name` is passed as a list.

Tests evaluate a job's condition under concrete events (a pull request, a
labelled one, a schedule, a dispatch, the merge queue) instead of grepping for
text, so a condition that reads right but evaluates wrong is caught.
"""
from __future__ import annotations

import re

TOKEN = re.compile(
    r"'[^']*'|==|!=|&&|\|\||!|\(|\)|,"
    r"|[A-Za-z_][\w\-]*(?:\.(?:\*|[A-Za-z_][\w\-]*))*")
FUNCS = {"always", "cancelled", "contains", "startsWith", "endsWith", "success", "failure"}


def evaluate(expr, ctx: dict) -> bool:
    if expr in (None, ""):
        return True
    text = " ".join(str(expr).split()).replace("${{", "").replace("}}", "")
    out = []
    for tok in TOKEN.findall(text):
        if tok.startswith("'"):
            out.append(repr(tok[1:-1]))
        elif tok == "&&":
            out.append(" and ")
        elif tok == "||":
            out.append(" or ")
        elif tok == "!":
            out.append(" not ")
        elif tok in ("==", "!=", "(", ")", ","):
            out.append(f" {tok} ")
        elif tok in ("true", "false"):
            out.append(f" {tok == 'true'} ")
        elif tok in FUNCS:
            out.append(f" _{tok}")
        else:
            assert tok in ctx, f"no context value for {tok}"
            out.append(f" {ctx[tok]!r} ")
    env = {
        "_always": lambda: True, "_cancelled": lambda: False,
        "_success": lambda: True, "_failure": lambda: False,
        "_contains": lambda hay, needle: (needle in hay) if isinstance(hay, (list, tuple))
                     else str(needle).lower() in str(hay).lower(),
        "_startsWith": lambda s, p: str(s).lower().startswith(str(p).lower()),
        "_endsWith": lambda s, p: str(s).lower().endswith(str(p).lower()),
    }
    return bool(eval("".join(out), {"__builtins__": {}}, env))  # noqa: S307 - test-only, workflow text
