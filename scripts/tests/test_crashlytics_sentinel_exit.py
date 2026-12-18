"""The sentinel exits 2 when no crash data could be fetched, so its job fails."""
import importlib.util
import pathlib

SCRIPT = pathlib.Path(__file__).resolve().parents[1] / "crashlytics-sentinel.py"


def load():
    spec = importlib.util.spec_from_file_location("crashlytics_sentinel", SCRIPT)
    mod = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(mod)
    return mod


def test_failed_fetch_exits_2(monkeypatch, tmp_path):
    mod = load()
    monkeypatch.setattr(mod, "fetch_top_issues_from_firebase", lambda **_: [])
    assert mod.main(["--baseline", str(tmp_path / "b.json")]) == 2


def test_refresh_with_failed_fetch_does_not_write_baseline(monkeypatch, tmp_path):
    mod = load()
    monkeypatch.setattr(mod, "fetch_top_issues_from_firebase", lambda **_: [])
    baseline = tmp_path / "b.json"
    assert mod.main(["--baseline", str(baseline), "--refresh-baseline"]) == 2
    assert not baseline.exists()
