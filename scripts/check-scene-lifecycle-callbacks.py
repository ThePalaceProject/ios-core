#!/usr/bin/env python3
"""
check-scene-lifecycle-callbacks.py: in a scene-based app, lifecycle work belongs
in the scene delegate.

When an app's Info.plist declares `UIApplicationSceneManifest`, UIKit sends
foreground, background, URL-open and user-activity events to the
`UIWindowSceneDelegate`, not to the `UIApplicationDelegate`. An app-delegate
method with one of these signatures compiles and is never called:

  applicationDidBecomeActive(_: UIApplication)
  applicationWillResignActive(_: UIApplication)
  applicationDidEnterBackground(_: UIApplication)
  applicationWillEnterForeground(_: UIApplication)
  application(_: UIApplication, open: URL, options:)
  application(_: UIApplication, continue: NSUserActivity, restorationHandler:)

The scene equivalents are sceneDidBecomeActive, sceneWillResignActive,
sceneDidEnterBackground, sceneWillEnterForeground, scene(_:openURLContexts:)
and scene(_:continue:), plus the URL contexts and user activities in
scene(_:willConnectTo:options:) for a cold launch.

`applicationWillTerminate(_:)` and the launch methods are still called, so they
are allowed. A method of the same name on another type (no `UIApplication`
parameter) is not matched.

LIMIT: line-based, not an AST. It matches a declaration whose parameter list
names `UIApplication` on the same line or the next few lines.

Usage: check-scene-lifecycle-callbacks.py [--root DIR] [--quiet]
Exit 0 clean (or not a scene-based app), 1 on findings, 2 on usage error.
"""
from __future__ import annotations

import argparse
import pathlib
import re
import sys

SOURCE_DIR = "Palace"
PLIST_GLOBS = ("PalaceConfig/*.plist", "*.plist")
SCENE_KEY = "UIApplicationSceneManifest"

# Name -> the scene callback to use instead.
_LIFECYCLE = {
    "applicationDidBecomeActive": "sceneDidBecomeActive(_:)",
    "applicationWillResignActive": "sceneWillResignActive(_:)",
    "applicationDidEnterBackground": "sceneDidEnterBackground(_:)",
    "applicationWillEnterForeground": "sceneWillEnterForeground(_:)",
}
_LIFECYCLE_DECL = re.compile(
    r"\bfunc\s+(" + "|".join(_LIFECYCLE) + r")\s*\(\s*_\s+\w+\s*:\s*UIApplication\s*\)")
# application(_:open:options:) and application(_:continue:restorationHandler:).
_APPLICATION_DECL = re.compile(
    r"\bfunc\s+application\s*\(\s*_\s+\w+\s*:\s*UIApplication\s*,\s*(open|continue)\s+\w+\s*:")
_ARGUMENT_SCENE = {
    "open": "scene(_:openURLContexts:) and the URL contexts in scene(_:willConnectTo:options:)",
    "continue": "scene(_:continue:) and the user activities in scene(_:willConnectTo:options:)",
}
# How many lines a declaration may span before its parameter list closes.
_SPAN = 4


def is_scene_based(root: pathlib.Path) -> bool:
    for pattern in PLIST_GLOBS:
        for plist in root.glob(pattern):
            try:
                if SCENE_KEY in plist.read_text(errors="replace"):
                    return True
            except OSError:
                continue
    return False


def _strip_comment(line: str) -> str:
    # Drop a trailing `//` comment. A `//` inside a string on a declaration
    # line could only hide a match, never add one.
    idx = line.find("//")
    return line if idx < 0 else line[:idx]


def findings_in(path: pathlib.Path, rel: str) -> list[str]:
    code = [_strip_comment(l) for l in path.read_text(errors="replace").splitlines()]
    out = []
    in_block = False
    for i, line in enumerate(code):
        stripped = line.strip()
        if in_block:
            if "*/" in stripped:
                in_block = False
            continue
        if stripped.startswith("/*"):
            in_block = "*/" not in stripped
            continue
        if "func " not in line:
            continue
        window = " ".join(code[i:i + _SPAN])
        m = _LIFECYCLE_DECL.search(window)
        if m and m.start() < len(line):
            name = m.group(1)
            out.append(f"{rel}:{i + 1}: {name}(_:) is not called in a scene-based app; "
                       f"use SceneDelegate.{_LIFECYCLE[name]}")
            continue
        m = _APPLICATION_DECL.search(window)
        if m and m.start() < len(line):
            label = m.group(1)
            out.append(f"{rel}:{i + 1}: application(_:{label}:...) is not called in a "
                       f"scene-based app; use SceneDelegate {_ARGUMENT_SCENE[label]}")
    return out


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(description=__doc__.split("\n\n")[0])
    parser.add_argument("--root", default=".", help="repository root (default: .)")
    parser.add_argument("--quiet", action="store_true", help="print nothing on a clean run")
    args = parser.parse_args(argv)
    root = pathlib.Path(args.root)
    src = root / SOURCE_DIR
    if not src.is_dir():
        print(f"[scene-lifecycle] no {SOURCE_DIR}/ under {root}", file=sys.stderr)
        return 2
    if not is_scene_based(root):
        if not args.quiet:
            print(f"[scene-lifecycle] OK: no Info.plist declares {SCENE_KEY}; nothing to check")
        return 0
    findings: list[str] = []
    for path in sorted(src.rglob("*.swift")):
        findings.extend(findings_in(path, str(path.relative_to(root))))
    if findings:
        print("[scene-lifecycle] FAIL: app-delegate lifecycle callbacks in a scene-based app:")
        for f in findings:
            print(f"  {f}")
        print("UIKit calls the scene delegate for these events. Move the work there.")
        return 1
    if not args.quiet:
        print("[scene-lifecycle] OK: no app-delegate lifecycle callbacks in a scene-based app")
    return 0


if __name__ == "__main__":
    sys.exit(main())
