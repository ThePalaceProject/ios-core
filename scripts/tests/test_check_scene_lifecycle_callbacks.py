"""Tests for scripts/check-scene-lifecycle-callbacks.py."""
from __future__ import annotations

import pathlib
import subprocess
import sys

import pytest

REPO = pathlib.Path(__file__).resolve().parents[2]
SCRIPT = REPO / "scripts" / "check-scene-lifecycle-callbacks.py"

SCENE_PLIST = """<?xml version="1.0" encoding="UTF-8"?>
<plist version="1.0"><dict>
  <key>UIApplicationSceneManifest</key>
  <dict><key>UIApplicationSupportsMultipleScenes</key><false/></dict>
</dict></plist>
"""
PLAIN_PLIST = """<?xml version="1.0" encoding="UTF-8"?>
<plist version="1.0"><dict><key>CFBundleName</key><string>App</string></dict></plist>
"""


def make_tree(tmp_path: pathlib.Path, swift: str, plist: str = SCENE_PLIST) -> pathlib.Path:
    (tmp_path / "PalaceConfig").mkdir()
    (tmp_path / "PalaceConfig" / "Palace-Info.plist").write_text(plist)
    (tmp_path / "Palace").mkdir()
    (tmp_path / "Palace" / "AppDelegate.swift").write_text(swift)
    return tmp_path


def run(root: pathlib.Path) -> subprocess.CompletedProcess:
    return subprocess.run([sys.executable, str(SCRIPT), "--root", str(root)],
                          capture_output=True, text=True)


@pytest.mark.parametrize("decl,name", [
    ("func applicationDidBecomeActive(_ application: UIApplication) {}", "applicationDidBecomeActive"),
    ("func applicationWillResignActive(_ application: UIApplication) {}", "applicationWillResignActive"),
    ("func applicationDidEnterBackground(_ application: UIApplication) {}", "applicationDidEnterBackground"),
    ("func applicationWillEnterForeground(_ app: UIApplication) {}", "applicationWillEnterForeground"),
    ("func application(_ app: UIApplication, open url: URL, options: [UIApplication.OpenURLOptionsKey: Any] = [:]) -> Bool { false }",
     "application(_:open:"),
    ("func application(_ application: UIApplication, continue userActivity: NSUserActivity, "
     "restorationHandler: @escaping ([UIUserActivityRestoring]?) -> Void) -> Bool { false }",
     "application(_:continue:"),
])
def test_each_lifecycle_callback_in_a_scene_app_fails(tmp_path, decl, name):
    root = make_tree(tmp_path, f"class AppDelegate: NSObject, UIApplicationDelegate {{\n    {decl}\n}}\n")
    r = run(root)
    assert r.returncode == 1, r.stdout + r.stderr
    assert name in r.stdout
    assert "Palace/AppDelegate.swift:2" in r.stdout


def test_a_declaration_split_over_lines_fails(tmp_path):
    root = make_tree(tmp_path, (
        "class AppDelegate {\n"
        "    func application(\n"
        "        _ application: UIApplication,\n"
        "        continue userActivity: NSUserActivity,\n"
        "        restorationHandler: @escaping ([UIUserActivityRestoring]?) -> Void\n"
        "    ) -> Bool { false }\n"
        "}\n"))
    r = run(root)
    assert r.returncode == 1, r.stdout
    assert "AppDelegate.swift:2" in r.stdout


def test_methods_uikit_still_calls_pass(tmp_path):
    root = make_tree(tmp_path, (
        "class AppDelegate {\n"
        "    func applicationWillTerminate(_ application: UIApplication) {}\n"
        "    func application(_ application: UIApplication, didFinishLaunchingWithOptions o: [UIApplication.LaunchOptionsKey: Any]?) -> Bool { true }\n"
        "    func application(_ application: UIApplication, configurationForConnecting s: UISceneSession, options: UIScene.ConnectionOptions) -> UISceneConfiguration { fatalError() }\n"
        "}\n"))
    r = run(root)
    assert r.returncode == 0, r.stdout


def test_same_name_without_a_UIApplication_parameter_passes(tmp_path):
    root = make_tree(tmp_path, (
        "final class FirebaseManager {\n"
        "    func applicationDidEnterBackground() {}\n"
        "    func applicationDidBecomeActive() {}\n"
        "}\n"))
    r = run(root)
    assert r.returncode == 0, r.stdout


def test_a_callback_in_a_comment_passes(tmp_path):
    root = make_tree(tmp_path, (
        "class AppDelegate {\n"
        "    // func applicationDidEnterBackground(_ application: UIApplication) {}\n"
        "    /*\n"
        "     func applicationDidBecomeActive(_ application: UIApplication) {}\n"
        "     */\n"
        "}\n"))
    r = run(root)
    assert r.returncode == 0, r.stdout


def test_an_app_without_a_scene_manifest_passes(tmp_path):
    root = make_tree(tmp_path,
                     "class AppDelegate {\n    func applicationDidEnterBackground(_ application: UIApplication) {}\n}\n",
                     plist=PLAIN_PLIST)
    r = run(root)
    assert r.returncode == 0, r.stdout
    assert "nothing to check" in r.stdout


def test_a_missing_source_directory_is_a_usage_error(tmp_path):
    r = run(tmp_path)
    assert r.returncode == 2


def test_the_live_tree_has_no_app_delegate_lifecycle_callbacks():
    r = run(REPO)
    assert r.returncode == 0, r.stdout
    # A moved Info.plist would turn the scan off and still exit 0.
    assert "nothing to check" not in r.stdout, r.stdout
