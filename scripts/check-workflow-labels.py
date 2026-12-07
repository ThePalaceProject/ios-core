#!/usr/bin/env python3
"""check-workflow-labels.py — every pull-request label a workflow reads must exist.

A workflow condition such as `contains(github.event.pull_request.labels.*.name,
'full-ci')` is false for every pull request when the repository has no label of
that name, so the opt-in lane it guards never runs and nothing reports the gap.

USAGE

  check-workflow-labels.py                    # list labels with `gh api` ($GITHUB_REPOSITORY)
  check-workflow-labels.py --existing FILE    # one label name per line instead of `gh api`
  check-workflow-labels.py --workflows DIR    # default .github/workflows

Exit 0 when every referenced label exists, 1 when one is missing, 2 when the
label list could not be read.
"""

from __future__ import annotations

import argparse
import os
import re
import subprocess
import sys
from pathlib import Path

REPO_ROOT = Path(__file__).resolve().parent.parent

LABEL_READS = (
    re.compile(r"labels\.\*\.name\s*,\s*'([^']+)'"),
    re.compile(r"github\.event\.label\.name\s*==\s*'([^']+)'"),
)


def referenced_labels(workflows_dir: Path) -> dict[str, list[str]]:
    """Label name -> workflow files that read it."""
    found: dict[str, list[str]] = {}
    for path in sorted([*workflows_dir.glob("*.yml"), *workflows_dir.glob("*.yaml")]):
        names: set[str] = set()
        for line in path.read_text(errors="replace").splitlines():
            if line.lstrip().startswith("#"):
                continue
            for pattern in LABEL_READS:
                names.update(pattern.findall(line))
        for name in names:
            found.setdefault(name, []).append(path.name)
    return found


def existing_labels(existing_file: str | None) -> set[str] | None:
    if existing_file:
        return {l.strip() for l in Path(existing_file).read_text().splitlines() if l.strip()}
    repo = os.environ.get("GITHUB_REPOSITORY", "")
    if not repo:
        return None
    result = subprocess.run(
        ["gh", "api", "--paginate", f"repos/{repo}/labels", "--jq", ".[].name"],
        capture_output=True, text=True, check=False,
    )
    if result.returncode != 0:
        print(result.stderr, file=sys.stderr)
        return None
    return {l.strip() for l in result.stdout.splitlines() if l.strip()}


def main() -> int:
    ap = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    ap.add_argument("--existing", help="file with one existing label name per line")
    ap.add_argument("--workflows", default=str(REPO_ROOT / ".github" / "workflows"))
    args = ap.parse_args()

    wanted = referenced_labels(Path(args.workflows))
    have = existing_labels(args.existing)
    if have is None:
        print("[workflow-labels] could not read the repository's labels", file=sys.stderr)
        return 2

    missing = {name: files for name, files in wanted.items() if name not in have}
    if not missing:
        print(f"[workflow-labels] ok: {len(wanted)} label(s) read by workflows, all exist")
        return 0
    print("[workflow-labels] workflows read labels the repository does not have:", file=sys.stderr)
    for name, files in sorted(missing.items()):
        print(f"  '{name}' read by {', '.join(files)}", file=sys.stderr)
    print("  Create the label, or remove the condition that reads it.", file=sys.stderr)
    return 1


if __name__ == "__main__":
    sys.exit(main())
