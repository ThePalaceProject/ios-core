"""scripts/palace-version.py and the Linux check-version job that uses it.

Palace Build's check-version job took a macOS runner only to read the app's
version and build number with `xcodebuild -showBuildSettings`. They are read
from project.pbxproj now, so the job runs on Linux. These tests read the real
project file; on a Mac with Xcode they also compare against xcodebuild.
"""
from __future__ import annotations

import importlib.util
import os
import re
import shutil
import stat
import subprocess
import sys
from pathlib import Path

import pytest
import yaml

REPO = Path(__file__).resolve().parents[2]
SCRIPT = REPO / "scripts" / "palace-version.py"
CHECK = REPO / "scripts" / "ios-check-version.sh"
PROJECT = REPO / "Palace.xcodeproj"

spec = importlib.util.spec_from_file_location("palace_version", SCRIPT)
pv = importlib.util.module_from_spec(spec)
spec.loader.exec_module(pv)


def test_the_real_project_gives_the_palace_targets_version():
    version, build = pv.read(PROJECT)
    assert re.fullmatch(r"\d+(\.\d+){1,2}", version), version
    assert re.fullmatch(r"\d+", build), build
    # The project also has targets at the template's 1.0 (1); Palace's is not that.
    assert (version, build) != ("1.0", "1")
    text = (PROJECT / "project.pbxproj").read_text()
    assert f"MARKETING_VERSION = {version};" in text and f"CURRENT_PROJECT_VERSION = {build};" in text


@pytest.mark.skipif(shutil.which("xcodebuild") is None, reason="needs Xcode")
def test_it_matches_xcodebuild():
    out = subprocess.run(["xcodebuild", "-project", str(PROJECT), "-showBuildSettings", "-target", "Palace"],
                         capture_output=True, text=True, timeout=600).stdout
    want = {k: v for k, v in re.findall(r"^\s*(MARKETING_VERSION|CURRENT_PROJECT_VERSION) = (\S+)", out, re.M)}
    assert pv.read(PROJECT) == (want["MARKETING_VERSION"], want["CURRENT_PROJECT_VERSION"])


def _project(tmp_path, version="2.0.1", build="77", target="Palace"):
    text = f"""// !$*UTF8*$!
{{
	objects = {{
		AAAAAAAAAAAAAAAAAAAAAAA1 /* {target} */ = {{
			isa = PBXNativeTarget;
			buildConfigurationList = AAAAAAAAAAAAAAAAAAAAAAA2 /* Build configuration list for PBXNativeTarget "{target}" */;
			name = {target};
		}};
		AAAAAAAAAAAAAAAAAAAAAAA2 /* Build configuration list */ = {{
			isa = XCConfigurationList;
			buildConfigurations = (
				AAAAAAAAAAAAAAAAAAAAAAA3 /* Debug */,
				AAAAAAAAAAAAAAAAAAAAAAA4 /* Release */,
			);
		}};
		AAAAAAAAAAAAAAAAAAAAAAA3 /* Debug */ = {{
			isa = XCBuildConfiguration;
			buildSettings = {{
				CURRENT_PROJECT_VERSION = 9;
				MARKETING_VERSION = 9.9;
			}};
			name = Debug;
		}};
		AAAAAAAAAAAAAAAAAAAAAAA4 /* Release */ = {{
			isa = XCBuildConfiguration;
			buildSettings = {{
				CURRENT_PROJECT_VERSION = {build};
				MARKETING_VERSION = {version};
			}};
			name = Release;
		}};
	}};
}}
"""
    p = tmp_path / "project.pbxproj"
    p.write_text(text)
    return p


def test_it_reads_the_release_configuration(tmp_path):
    assert pv.read(_project(tmp_path)) == ("2.0.1", "77")
    assert pv.read(_project(tmp_path), "Debug") == ("9.9", "9")


@pytest.mark.parametrize("kw,message", [
    ({"target": "Other"}, "expected one native target"),
    ({"version": "$(APP_VERSION)"}, "not a literal"),
    ({"build": "$(BUILD)"}, "not a literal"),
])
def test_it_refuses_to_guess(tmp_path, kw, message):
    with pytest.raises(SystemExit) as e:
        pv.read(_project(tmp_path, **kw))
    assert message in str(e.value)


def _check(tmp_path, code):
    b = tmp_path / "bin"
    b.mkdir()
    c = b / "curl"
    c.write_text(f"#!/bin/bash\necho \"$*\" >> {tmp_path}/curl.log\nprintf '{code}'\n")
    c.chmod(c.stat().st_mode | stat.S_IEXEC)
    out = tmp_path / "out"
    out.write_text("")
    r = subprocess.run(["bash", str(CHECK)], cwd=REPO, capture_output=True, text=True,
                       env={**os.environ, "PATH": f"{b}:{os.environ['PATH']}", "GITHUB_OUTPUT": str(out)})
    return r, out.read_text(), (tmp_path / "curl.log").read_text() if (tmp_path / "curl.log").exists() else ""


@pytest.mark.parametrize("code,changed", [("404", "1"), ("200", "0")])
def test_the_check_script_needs_no_xcode(tmp_path, code, changed):
    version, build = pv.read(PROJECT)
    r, out, curl = _check(tmp_path, code)
    assert r.returncode == 0, r.stdout + r.stderr
    assert f"version_changed={changed}" in out
    assert f"Palace-{version}.{build}.zip" in curl
    code = [l for l in CHECK.read_text().splitlines() if not l.lstrip().startswith("#")]
    assert not any(re.search(r"^\s*(source|\.)\s.*xcode-settings\.sh", l) for l in code), \
        "sourcing xcode-settings.sh runs xcodebuild"


def test_an_unexpected_answer_fails_the_check(tmp_path):
    r, out, _ = _check(tmp_path, "500")
    assert r.returncode == 1 and "version_changed" not in out


def test_the_check_version_job_runs_on_linux():
    wf = yaml.safe_load((REPO / ".github/workflows/upload-on-merge.yml").read_text())
    job = wf["jobs"]["check-version"]
    assert job["runs-on"] == "ubuntu-latest"
    uses = [s.get("uses", "") for s in job["steps"]]
    assert not any("setup-xcode" in u for u in uses)
    checkout = next(s for s in job["steps"] if "actions/checkout" in s.get("uses", ""))
    assert "submodules" not in checkout.get("with", {}) and "token" not in checkout.get("with", {})
    assert any(s.get("run") == "./scripts/ios-check-version.sh" for s in job["steps"])
    assert "macos" in str(wf["jobs"]["upload-build"]["runs-on"]), "the upload itself still builds on macOS"


def test_two_targets_named_palace_is_an_error(tmp_path):
    p = _project(tmp_path)
    text = p.read_text().replace("\tobjects = {\n", "\tobjects = {\n"
        "\t\tBBBBBBBBBBBBBBBBBBBBBBB1 /* Palace */ = {\n\t\t\tisa = PBXNativeTarget;\n"
        "\t\t\tbuildConfigurationList = AAAAAAAAAAAAAAAAAAAAAAA2;\n\t\t\tname = Palace;\n\t\t};\n", 1)
    p.write_text(text)
    with pytest.raises(SystemExit) as e:
        pv.read(p)
    assert "expected one native target named Palace, found 2" in str(e.value)
