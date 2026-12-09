"""scripts/ci-preflight-wait.py decides whether the macOS jobs may start.

Each case drives the poll against a stub check-runs API and a fake clock:
green starts macOS, red at the deadline does not, and an API error, an absent
check or a check still running at the deadline starts macOS (fail open).
"""
from __future__ import annotations

import importlib.util
import json
import subprocess
import sys
import threading
from http.server import BaseHTTPRequestHandler, HTTPServer
from pathlib import Path

import pytest

_SCRIPT = Path(__file__).resolve().parents[2] / "scripts" / "ci-preflight-wait.py"
_spec = importlib.util.spec_from_file_location("ci_preflight_wait", _SCRIPT)
pw = importlib.util.module_from_spec(_spec)
_spec.loader.exec_module(pw)

CHECKS = ["tooling-integrity", "flake-lint", "pr-text"]


def run(name, conclusion, started="2026-12-02T10:00:00Z", rid=1, status="completed"):
    return {"name": name, "id": rid, "status": status,
            "conclusion": conclusion if status == "completed" else None, "started_at": started}


class Clock:
    def __init__(self):
        self.t = 0.0
        self.sleeps = 0

    def now(self):
        return self.t

    def sleep(self, s):
        self.sleeps += 1
        self.t += s


def drive(script, deadline=600, interval=30):
    """`script(poll_index)` returns {name: [runs]} for that poll, or raises."""
    clock, polls, lines = Clock(), [0], []

    def fetch():
        return [r for runs in script(clock.sleeps).values() for r in runs]

    rc = pw.wait(fetch, CHECKS, deadline_s=deadline, interval_s=interval,
                 now=clock.now, sleep=clock.sleep, log=lines.append)
    return rc, clock, "\n".join(lines)


def all_green(_i):
    return {n: [run(n, "success")] for n in CHECKS}


def test_all_green_starts_macos_without_waiting():
    rc, clock, out = drive(all_green)
    assert rc == 0
    assert clock.sleeps == 0
    assert "Every cheap check passed" in out


@pytest.mark.parametrize("red_check", CHECKS)
@pytest.mark.parametrize("conclusion", ["failure", "timed_out", "action_required", "startup_failure"])
def test_a_red_check_at_the_deadline_blocks_macos(red_check, conclusion):
    def script(_i):
        d = all_green(0)
        d[red_check] = [run(red_check, conclusion)]
        return d
    rc, clock, out = drive(script, deadline=600, interval=30)
    assert rc == 1
    assert f"red at the deadline: {red_check}" in out
    assert clock.t >= 600, "a red check must not end the wait before the deadline"


def test_a_red_check_superseded_by_a_newer_green_run_starts_macos():
    """A PR text edit or a re-run makes a newer run on the same commit."""
    def script(i):
        d = all_green(0)
        d["pr-text"] = [run("pr-text", "failure", "2026-12-02T10:00:00Z", 1)]
        if i >= 3:
            d["pr-text"].append(run("pr-text", "success", "2026-12-02T10:02:00Z", 2))
        return d
    rc, clock, _ = drive(script)
    assert rc == 0
    assert clock.sleeps == 3


def test_the_newest_run_decides_even_when_listed_first():
    runs = [run("pr-text", "failure", "2026-12-02T10:05:00Z", 9),
            run("pr-text", "success", "2026-12-02T10:00:00Z", 3)]
    assert pw.state(pw.newest(runs)) == "red"


def test_the_higher_id_decides_whatever_the_start_times():
    runs = [run("x", "success", "2026-12-02T09:00:00Z", rid=5),
            run("x", "failure", "2026-12-02T10:00:00Z", rid=4)]
    assert pw.state(pw.newest(runs)) == "green"


def test_a_queued_rerun_supersedes_an_older_red_run():
    """A re-run that has not started has no start time; it is still the newest."""
    runs = [run("pr-text", "failure", rid=7),
            {"name": "pr-text", "id": 8, "status": "queued", "conclusion": None, "started_at": None}]
    assert pw.state(pw.newest(runs)) == "pending"


def test_deadline_zero_stops_on_a_red_check_beside_pending_and_absent_ones():
    """The build's one poll: red beside a running and an absent check stops it."""
    def script(_i):
        return {"tooling-integrity": [run("tooling-integrity", None, status="in_progress")],
                "flake-lint": [run("flake-lint", "failure")]}
    rc, clock, out = drive(script, deadline=0, interval=20)
    assert rc == 1
    assert clock.sleeps == 0, "deadline 0 polls once and never sleeps"
    assert "red at the deadline: flake-lint" in out


def test_deadline_zero_carries_on_when_nothing_is_red_yet():
    def script(_i):
        return {"tooling-integrity": [run("tooling-integrity", None, status="in_progress")],
                "flake-lint": [run("flake-lint", "success")]}
    rc, clock, _ = drive(script, deadline=0, interval=20)
    assert rc == 0
    assert clock.sleeps == 0


def test_an_absent_check_at_the_deadline_starts_macos():
    def script(_i):
        d = all_green(0)
        del d["pr-text"]
        return d
    rc, clock, out = drive(script)
    assert rc == 0
    assert clock.t >= 600
    assert "pr-text=absent" in out


def test_a_check_still_running_at_the_deadline_starts_macos():
    def script(_i):
        d = all_green(0)
        d["tooling-integrity"] = [run("tooling-integrity", None, status="in_progress")]
        return d
    rc, _, out = drive(script)
    assert rc == 0
    assert "tooling-integrity=pending" in out


def test_red_beside_a_pending_check_at_the_deadline_still_blocks():
    def script(_i):
        return {"tooling-integrity": [run("tooling-integrity", None, status="queued")],
                "flake-lint": [run("flake-lint", "failure")],
                "pr-text": []}
    rc, _, out = drive(script)
    assert rc == 1
    assert "flake-lint" in out


def test_a_cancelled_run_is_not_red():
    def script(_i):
        d = all_green(0)
        d["flake-lint"] = [run("flake-lint", "cancelled")]
        return d
    rc, _, _ = drive(script)
    assert rc == 0


@pytest.mark.parametrize("conclusion", ["skipped", "neutral"])
def test_skipped_and_neutral_count_as_green(conclusion):
    def script(_i):
        d = all_green(0)
        d["pr-text"] = [run("pr-text", conclusion)]
        return d
    rc, clock, _ = drive(script)
    assert rc == 0 and clock.sleeps == 0


def test_an_api_error_starts_macos_at_once():
    def script(_i):
        raise pw.ApiError("HTTP 502")
    rc, clock, out = drive(script)
    assert rc == 0
    assert clock.sleeps == 0
    assert "could not read the check runs" in out


def test_an_api_error_after_a_red_poll_still_starts_macos():
    def script(i):
        if i == 2:
            raise pw.ApiError("rate limited")
        d = all_green(0)
        d["pr-text"] = [run("pr-text", "failure")]
        return d
    rc, clock, _ = drive(script)
    assert rc == 0
    assert clock.sleeps == 2


# --- the real HTTP client against a loopback stub ---------------------------

class _Stub(BaseHTTPRequestHandler):
    responses: dict = {}
    seen: list = []

    def do_GET(self):  # noqa: N802 - http.server API
        _Stub.seen.append((self.path, self.headers.get("Authorization")))
        status, body = _Stub.responses.get("status", 200), _Stub.responses.get("body")
        pages = _Stub.responses.get("pages")
        if pages is not None:
            n = int(self.path.rsplit("page=", 1)[1])
            body = pages[n - 1] if n <= len(pages) else {"total_count": 0, "check_runs": []}
        self.send_response(status)
        self.send_header("Content-Type", "application/json")
        self.end_headers()
        self.wfile.write(body.encode() if isinstance(body, str) else json.dumps(body).encode())

    def log_message(self, *_a):
        pass


@pytest.fixture
def stub_api():
    server = HTTPServer(("127.0.0.1", 0), _Stub)
    t = threading.Thread(target=server.serve_forever, daemon=True)
    t.start()
    _Stub.seen = []
    yield server, f"http://127.0.0.1:{server.server_address[1]}"
    server.shutdown()


def _cli(api, *extra, token="t0ken"):
    env = {"PATH": "/usr/bin:/bin", "GITHUB_API_URL": api}
    if token:
        env["GH_TOKEN"] = token
    return subprocess.run([sys.executable, str(_SCRIPT), "--repo", "o/r", "--sha", "abc123",
                           "--check", "tooling-integrity", "--check", "pr-text",
                           "--deadline-minutes", "0", "--interval-seconds", "0", *extra],
                          capture_output=True, text=True, env=env, timeout=60)


def test_cli_reads_all_check_runs_of_the_head_commit_in_one_request(stub_api):
    """One listing per poll: the token's rate limit is shared by every workflow."""
    _, api = stub_api
    _Stub.responses = {"body": {"total_count": 3, "check_runs": [
        run("tooling-integrity", "success"), run("pr-text", "success"),
        run("flake-lint", "failure")]}}
    r = _cli(api)
    assert r.returncode == 0, r.stdout + r.stderr
    assert [p for p, _ in _Stub.seen] == [
        "/repos/o/r/commits/abc123/check-runs?filter=all&per_page=100&page=1"]
    assert all(auth == "Bearer t0ken" for _, auth in _Stub.seen)


def test_cli_reads_every_page_when_the_commit_has_more_runs(stub_api):
    _, api = stub_api
    filler = [run(f"other-{i}", "success", rid=i) for i in range(100)]
    _Stub.responses = {"pages": [
        {"total_count": 102, "check_runs": filler},
        {"total_count": 102, "check_runs": [run("tooling-integrity", "failure", rid=500),
                                            run("pr-text", "success", rid=501)]}]}
    r = _cli(api)
    assert r.returncode == 1, r.stdout
    assert "red at the deadline: tooling-integrity" in r.stdout
    assert len(_Stub.seen) == 2


def test_cli_fails_open_past_the_page_limit(stub_api):
    _, api = stub_api
    _Stub.responses = {"body": {"total_count": 10_000,
                                "check_runs": [run("pr-text", "failure", rid=1)] * 100}}
    r = _cli(api)
    assert r.returncode == 0, r.stdout
    assert "could not read the check runs" in r.stdout
    assert len(_Stub.seen) == pw.MAX_PAGES


def test_cli_filters_runs_by_exact_name(stub_api):
    """A run named differently in the response cannot stand in for the check."""
    _, api = stub_api
    _Stub.responses = {"body": {"total_count": 2, "check_runs": [
        run("pr-text-other", "failure"), run("tooling-integrity", "failure")]}}
    r = _cli(api)
    assert r.returncode == 1, r.stdout
    assert "red at the deadline: tooling-integrity" in r.stdout
    assert "pr-text=absent" in r.stdout


@pytest.mark.parametrize("status,body", [(500, {"message": "boom"}), (200, "not json"),
                                         (200, {"no": "runs"})])
def test_cli_fails_open_on_a_bad_response(stub_api, status, body):
    _, api = stub_api
    _Stub.responses = {"status": status, "body": body}
    r = _cli(api)
    assert r.returncode == 0, r.stdout
    assert "could not read the check runs" in r.stdout


def test_cli_fails_open_when_the_api_is_unreachable():
    r = _cli("http://127.0.0.1:9")
    assert r.returncode == 0
    assert "could not read the check runs" in r.stdout


def test_cli_fails_open_without_a_token():
    r = _cli("http://127.0.0.1:9", token="")
    assert r.returncode == 0
    assert "GH_TOKEN is not set" in r.stdout
