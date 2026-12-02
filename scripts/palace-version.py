#!/usr/bin/env python3
"""Print the Palace app's version and build number, read from the project file.

  palace-version.py [--project Palace.xcodeproj] [--configuration Release]
                    [--field marketing|build|archive]

Without --field it prints `VERSION_NUM=<marketing>` and `BUILD_NUM=<build>`.
`archive` prints `Palace-<marketing>.<build>`, the ARCHIVE_NAME that
xcode-settings.sh builds.

The values come from the Palace target's build configuration in
project.pbxproj: MARKETING_VERSION and CURRENT_PROJECT_VERSION, the same
settings `xcodebuild -showBuildSettings -target Palace` reports for the
default (Release) configuration. Reading the file needs no Xcode, so a job
that only needs the version can run on Linux instead of a macOS runner. A
value that is missing, or written as a build-setting reference instead of a
literal, is an error: the caller must not guess a version.
"""
from __future__ import annotations

import argparse
import re
import sys
from pathlib import Path

TARGET = "Palace"
OBJECT = re.compile(r"^\t\t([0-9A-F]{24}) (?:/\*.*?\*/ )?= \{(.*?)^\t\t\};", re.M | re.S)


def _objects(text: str) -> dict[str, str]:
    """object id -> its `{ ... };` body, from the flat objects section."""
    return {m.group(1): m.group(2) for m in OBJECT.finditer(text)}


def _field(body: str, key: str) -> str | None:
    m = re.search(rf"^\s*{re.escape(key)} = (.*?);\s*$", body, re.M)
    return m.group(1).strip().strip('"') if m else None


def _fail(msg: str):
    raise SystemExit(f"palace-version: {msg}")


def read(project: Path, configuration: str = "Release") -> tuple[str, str]:
    pbx = project / "project.pbxproj" if project.is_dir() else project
    objects = _objects(pbx.read_text())
    targets = [b for b in objects.values()
               if _field(b, "isa") == "PBXNativeTarget" and _field(b, "name") == TARGET]
    if len(targets) != 1:
        _fail(f"expected one native target named {TARGET}, found {len(targets)}")
    list_id = (_field(targets[0], "buildConfigurationList") or "").split(" ")[0]
    listing = re.search(r"buildConfigurations = \((.*?)\);", objects.get(list_id, ""), re.S)
    if not listing:
        _fail(f"the {TARGET} target has no build configuration list")
    configs = [objects[i] for i in re.findall(r"[0-9A-F]{24}", listing.group(1))
               if i in objects and _field(objects[i], "name") == configuration]
    if len(configs) != 1:
        _fail(f"no {configuration} configuration for the {TARGET} target")
    version = _field(configs[0], "MARKETING_VERSION")
    build = _field(configs[0], "CURRENT_PROJECT_VERSION")
    for key, value in (("MARKETING_VERSION", version), ("CURRENT_PROJECT_VERSION", build)):
        if not value or "$" in value:
            _fail(f"{key} for {TARGET}/{configuration} is {value!r}, not a literal")
    return version, build


def main(argv: list[str]) -> int:
    ap = argparse.ArgumentParser()
    ap.add_argument("--project", default="Palace.xcodeproj")
    ap.add_argument("--configuration", default="Release")
    ap.add_argument("--field", choices=("marketing", "build", "archive"))
    a = ap.parse_args(argv)
    version, build = read(Path(a.project), a.configuration)
    if a.field == "marketing":
        print(version)
    elif a.field == "build":
        print(build)
    elif a.field == "archive":
        print(f"Palace-{version}.{build}")
    else:
        print(f"VERSION_NUM={version}\nBUILD_NUM={build}")
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
