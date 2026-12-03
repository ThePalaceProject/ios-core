#!/usr/bin/env python3
"""Offline validation of scripts/ci-comment-only.py before it decides CI runs.

Three checks, each over this repository's own files and history:

  strip    Remove every comment from N tracked Swift files that have one (with
           swift-token-dump --strip-comments). Every pair must be accepted.
  mutants  Apply the mutants scripts/palace_mutate.py derives (the list its
           --dry-run prints) to N files. No mutant may be accepted unless it
           only edits comment text (listed for review).
  replay   For the last N pull requests merged into a branch (first-parent
           commits whose subject ends in "(#N)"), classify every changed Swift
           file and every whole change. Every accepted pair is printed for review.

    ci-comment-only-validate.py strip   --tool PATH [--count 500] [--seed 1]
    ci-comment-only-validate.py mutants --tool PATH [--count 300] [--seed 1]
    ci-comment-only-validate.py replay  --tool PATH [--count 200] [--ref origin/develop]

Each writes a JSON report with --report and exits 1 when its bar is missed.
"""
from __future__ import annotations

import argparse
import importlib.util
import json
import random
import re
import subprocess
import sys
import tempfile
from pathlib import Path

REPO = Path(__file__).resolve().parents[1]


def _load(name: str, file: str):
    spec = importlib.util.spec_from_file_location(name, REPO / "scripts" / file)
    mod = importlib.util.module_from_spec(spec)
    sys.modules[name] = mod
    spec.loader.exec_module(mod)
    return mod


co = _load("ci_comment_only", "ci-comment-only.py")


def git(*args: str) -> str:
    return subprocess.run(["git", "-C", str(REPO), *args], check=True, capture_output=True,
                          text=True).stdout


def eligible_files() -> list[str]:
    return sorted(p for p in git("ls-files", "*.swift").split("\n") if p and co.eligible_path(p))


def batched(items: list, size: int = 200):
    for i in range(0, len(items), size):
        yield items[i:i + size]


def compare(tool: str, pairs: list[tuple[bytes, bytes]]) -> list[str]:
    out: list[str] = []
    for chunk in batched(pairs):
        out.extend(co.compare_pairs(tool, chunk))
    return out


def has_comment(text: str) -> bool:
    return "//" in text or "/*" in text


def cmd_strip(a) -> dict:
    files = [f for f in eligible_files() if has_comment((REPO / f).read_text(errors="replace"))]
    random.Random(a.seed).shuffle(files)
    picked, pairs = [], []
    for f in files:
        if len(picked) == a.count:
            break
        before = (REPO / f).read_bytes()
        stripped = subprocess.run([a.tool, "--strip-comments", str(REPO / f)], capture_output=True,
                                  check=True, timeout=60).stdout
        if stripped == before:
            continue  # comment markers only inside strings
        picked.append(f)
        pairs.append((before, stripped))
    verdicts = compare(a.tool, pairs)
    refused = [{"path": f, "verdict": v} for f, v in zip(picked, verdicts) if v != "comment-only"]
    return {"check": "strip", "seed": a.seed, "files": len(picked),
            "accepted": len(picked) - len(refused), "refused": refused,
            "pass": len(picked) == a.count and not refused}


def apply(source: str, m) -> str | None:
    lines = source.splitlines(keepends=True)
    target = lines[m.line - 1]
    start, end = m.col - 1, m.col - 1 + len(m.original)
    if target[start:end] != m.original:
        return None
    lines[m.line - 1] = target[:start] + m.mutated + target[end:]
    out = "".join(lines)
    return None if out == source else out


def cmd_mutants(a) -> dict:
    pm = _load("palace_mutate", "palace_mutate.py")
    files = eligible_files()
    random.Random(a.seed).shuffle(files)
    picked, pairs, owners = [], [], []
    skipped = 0
    for f in files:
        if len(picked) == a.count:
            break
        source = (REPO / f).read_text()
        mutants = pm.discover_mutations(source)
        if not mutants:
            continue
        picked.append(f)
        for m in mutants:
            mutated = apply(source, m)
            if mutated is None:
                skipped += 1
                continue
            pairs.append((source.encode(), mutated.encode()))
            owners.append({"path": f, "line": m.line, "op": m.op, "original": m.original,
                           "mutated": m.mutated})
    verdicts = compare(a.tool, pairs)
    accepted = [(o, pair) for o, pair, v in zip(owners, pairs, verdicts) if v == "comment-only"]
    # palace_mutate also matches operators in comment text. A mutant whose
    # comment-stripped file equals the original's changed a comment only, and
    # accepting it is right; it is listed for review, not counted as wrong.
    in_comment, wrong = [], []
    for o, (before, after) in accepted:
        (in_comment if strip_bytes(a.tool, before) == strip_bytes(a.tool, after) else wrong).append(o)
    unparsed = sum(1 for v in verdicts if v.startswith("not parsed"))
    return {"check": "mutants", "seed": a.seed, "files": len(picked), "mutants": len(pairs),
            "not_applied": skipped, "refused_as_code": sum(1 for v in verdicts if v == "code"),
            "refused_unparsed": unparsed, "accepted_mutant_inside_a_comment": in_comment,
            "wrong_accepts": wrong, "pass": len(picked) == a.count and not wrong}


def strip_bytes(tool: str, source: bytes) -> bytes:
    with tempfile.NamedTemporaryFile(suffix=".swift") as f:
        f.write(source)
        f.flush()
        return subprocess.run([tool, "--strip-comments", f.name], capture_output=True,
                              check=True, timeout=60).stdout


PR_SUBJECT = re.compile(r"\(#(\d+)\)\s*$")


def cmd_replay(a) -> dict:
    log = git("log", "--first-parent", "--format=%H%x09%s", a.ref, "-n", str(a.count * 3))
    commits = []
    for line in log.splitlines():
        sha, _, subject = line.partition("\t")
        m = PR_SUBJECT.search(subject)
        if m:
            commits.append((sha, int(m.group(1)), subject))
        if len(commits) == a.count:
            break
    per_file, pairs, owners = [], [], []
    whole = []
    for sha, pr, subject in commits:
        rep = co.classify(str(REPO), f"{sha}^1", sha, a.tool)
        whole.append({"pr": pr, "sha": sha, "comment_only": rep["comment_only"], "reason": rep["reason"]})
        for e in co.changed_entries(str(REPO), f"{sha}^1", sha):
            if e["status"] == "M" and co.eligible_path(e["path"]):
                pairs.append((git("show", f"{sha}^1:{e['path']}").encode(),
                              git("show", f"{sha}:{e['path']}").encode()))
                owners.append({"pr": pr, "sha": sha, "path": e["path"]})
    verdicts = compare(a.tool, pairs)
    for o, v in zip(owners, verdicts):
        per_file.append({**o, "verdict": v})
    accepted_files = [p for p in per_file if p["verdict"] == "comment-only"]
    return {"check": "replay", "ref": a.ref, "prs": len(commits),
            "oldest": commits[-1][1] if commits else None, "newest": commits[0][1] if commits else None,
            "swift_file_pairs": len(per_file),
            "file_pairs_accepted": accepted_files,
            "file_pairs_unparsed": sum(1 for p in per_file if p["verdict"].startswith("not parsed")),
            "prs_accepted": [w for w in whole if w["comment_only"]],
            "pass": len(commits) == a.count}


def main(argv: list[str] | None = None) -> int:
    p = argparse.ArgumentParser(description="Validate the comment-only classifier offline.")
    sub = p.add_subparsers(dest="cmd", required=True)
    for name, default in (("strip", 500), ("mutants", 300), ("replay", 200)):
        s = sub.add_parser(name)
        s.add_argument("--tool", required=True)
        s.add_argument("--count", type=int, default=default)
        s.add_argument("--seed", type=int, default=1)
        s.add_argument("--ref", default="origin/develop")
        s.add_argument("--report")
    a = p.parse_args(argv)
    report = {"strip": cmd_strip, "mutants": cmd_mutants, "replay": cmd_replay}[a.cmd](a)
    text = json.dumps(report, indent=2)
    if a.report:
        Path(a.report).write_text(text + "\n")
    summary = {k: (len(v) if isinstance(v, list) else v) for k, v in report.items()}
    print(json.dumps(summary))
    return 0 if report["pass"] else 1


if __name__ == "__main__":
    sys.exit(main())
