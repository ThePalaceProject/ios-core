"""setup-repo-nodrm.sh is the first script a newcomer runs, so it must work with
both BSD sed (macOS) and GNU sed, which reads `-i ''` as a script argument."""
import os
import shutil
import stat
import subprocess
from pathlib import Path

import pytest

_REPO = Path(__file__).resolve().parents[2]
_SCRIPT = _REPO / "scripts" / "setup-repo-nodrm.sh"
_REAL_SED = shutil.which("sed")

_CARTFILE = 'github "readium/lcp-swift" "1.0"\ngithub "kean/Nuke" "12.0"\n'

# Mirrors GNU sed: after a bare `-i`, an empty argument is taken as the script,
# so the real script is read as a file name and sed exits 2.
_GNU_SED_SHIM = f"""#!/bin/bash
prev=""
for a in "$@"; do
  if [ "$prev" = "-i" ] && [ -z "$a" ]; then
    echo "sed: can't read s#.*lcp.*##: No such file or directory" >&2
    exit 2
  fi
  prev="$a"
done
exec {_REAL_SED} "$@"
"""


def _executable(path, text):
    path.write_text(text)
    path.chmod(path.stat().st_mode | stat.S_IXUSR)


def _fixture_repo(tmp_path):
    root = tmp_path / "repo"
    (root / "scripts").mkdir(parents=True)
    shutil.copy(_SCRIPT, root / "scripts" / "setup-repo-nodrm.sh")
    _executable(root / "scripts" / "fetch-nodrm-submodules.sh", "#!/bin/bash\nexit 0\n")
    (root / "Cartfile").write_text(_CARTFILE)
    (root / "Cartfile.resolved").write_text(_CARTFILE)
    infra = root / "Palace" / "AppInfrastructure"
    infra.mkdir(parents=True)
    (infra / "APIKeys.swift.example").write_text("// keys\n")
    config = root / "PalaceConfig"
    config.mkdir()
    for name in ("GoogleService-Info.plist", "ReaderClientCert.sig"):
        (config / f"{name}.example").write_text("x\n")
    return root


def _run(root, path_prefix=None):
    env = dict(os.environ)
    if path_prefix:
        env["PATH"] = f"{path_prefix}:{env['PATH']}"
    return subprocess.run(["bash", "scripts/setup-repo-nodrm.sh"], cwd=root,
                          env=env, capture_output=True, text=True)


@pytest.mark.parametrize("sed_flavour", ["host", "gnu"])
def test_setup_removes_lcp_lines_with_either_sed(tmp_path, sed_flavour):
    root = _fixture_repo(tmp_path)
    shim_dir = None
    if sed_flavour == "gnu":
        shim_dir = tmp_path / "bin"
        shim_dir.mkdir()
        _executable(shim_dir / "sed", _GNU_SED_SHIM)

    result = _run(root, shim_dir)

    assert result.returncode == 0, result.stderr
    for name in ("Cartfile", "Cartfile.resolved"):
        text = (root / name).read_text()
        assert "lcp" not in text
        assert 'github "kean/Nuke" "12.0"' in text
        assert not (root / f"{name}.bak").exists()
