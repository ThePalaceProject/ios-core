"""Tests for scripts/ci-coverage-map.py: counter records to a file -> test class map.

The fixture is a small Mach-O built here with the same profile and coverage
sections the compiler writes, so each rule runs without a simulator build:
indices map to the function that owns them, functions to their files, and any
record that does not match the binary stops the build.
"""
from __future__ import annotations

import importlib.util
import json
import struct
import subprocess
import sys
import zlib
from pathlib import Path

import pytest

REPO = Path(__file__).resolve().parents[2]
SCRIPT = REPO / "scripts" / "ci-coverage-map.py"
spec = importlib.util.spec_from_file_location("ci_coverage_map", SCRIPT)
cmap = importlib.util.module_from_spec(spec)
sys.modules["ci_coverage_map"] = cmap
spec.loader.exec_module(cmap)

UUID = bytes(range(16))
UUID_HEX = UUID.hex()
ROOT = "/build/checkout"
COMMIT = "a" * 40


# --------------------------------------------------------------------------
# Fixture binary
# --------------------------------------------------------------------------

def uleb(n: int) -> bytes:
    out = bytearray()
    while True:
        byte = n & 0x7F
        n >>= 7
        out.append(byte | (0x80 if n else 0))
        if not n:
            return bytes(out)


def pad8(b: bytes) -> bytes:
    return b + b"\0" * (-len(b) % 8)


def file_list(names: list[str], compress: bool = False) -> bytes:
    body = b"".join(uleb(len(n.encode())) + n.encode() for n in names)
    if compress:
        packed = zlib.compress(body)
        return uleb(len(names)) + uleb(len(body)) + uleb(len(packed)) + packed
    return uleb(len(names)) + uleb(len(body)) + uleb(0) + body


def macho(sections: dict[tuple[str, str], tuple[int, bytes]], uuid: bytes = UUID) -> bytes:
    segs: dict[str, list[tuple[str, int, bytes]]] = {}
    for (seg, sect), (addr, data) in sections.items():
        segs.setdefault(seg, []).append((sect, addr, data))
    cmds_size = sum(72 + 80 * len(v) for v in segs.values()) + 24
    data_off = 32 + cmds_size
    cmds, payload = bytearray(), bytearray()
    for seg, sects in segs.items():
        cmd = struct.pack("<II16sQQQQiiII", 0x19, 72 + 80 * len(sects), seg.encode(), 0, 0, 0, 0, 7, 7,
                          len(sects), 0)
        for sect, addr, data in sects:
            off = data_off + len(payload)
            payload += data
            cmd += struct.pack("<16s16sQQIIIIIIII", sect.encode(), seg.encode(), addr, len(data), off,
                               0, 0, 0, 0, 0, 0, 0)
        cmds += cmd
    cmds += struct.pack("<II16s", 0x1B, 24, uuid)
    header = struct.pack("<IiiIIIII", 0xFEEDFACF, 0x0100000C, 0, 6, len(segs) + 1, len(cmds), 0, 0)
    return header + bytes(cmds) + bytes(payload)


def binary(functions, units, *, counters_addr=0x1000, data_addr=0x8000, compress=False, uuid=UUID,
           drop=()):
    """functions: [(name, counter count, unit key, [file index, ...])]; units: {key: [root, file, ...]}."""
    encoded = {k: file_list(v, compress) for k, v in units.items()}
    covmap = b"".join(pad8(struct.pack("<IIII", 0, len(e), 0, 5) + e) for e in encoded.values())
    covfun, data, first = b"", b"", 0
    for k, (name, count, unit, ids) in enumerate(functions):
        ref = cmap.name_hash(name.encode())
        body = uleb(len(ids)) + b"".join(uleb(i) for i in ids) + b"\x00"
        covfun += pad8(struct.pack("<QIQQ", ref, len(body), 1, cmap.name_hash(encoded[unit])) + body)
        rel = counters_addr + first * 8 - (data_addr + k * 64)
        data += struct.pack("<QQqqQQIHHHI", ref, 1, rel, 0, 0, 0, count, 0, 0, 0, 0).ljust(64, b"\0")
        first += count
    sections = {("__DATA", "__llvm_prf_cnts"): (counters_addr, b"\0" * 8 * first),
                ("__DATA", "__llvm_prf_data"): (data_addr, data),
                ("__LLVM_COV", "__llvm_covmap"): (0x20000, covmap),
                ("__LLVM_COV", "__llvm_covfun"): (0x30000, covfun)}
    for d in drop:
        sections.pop(d)
    return macho(sections, uuid)


# Counters: alpha 0-1, beta 2-4, gamma 5, vendor 6.
FUNCS = [("alpha", 2, "app", [1]), ("beta", 3, "app", [2]), ("gamma", 1, "proj", [1]),
         ("vendor", 1, "pkg", [1])]
UNITS = {"app": [ROOT, f"{ROOT}/Palace/A.swift", "Palace/B.swift"],
         "proj": [f"{ROOT}/Palace.xcodeproj", f"{ROOT}/Palace/C.swift"],
         "pkg": ["/dd/SourcePackages", "/dd/SourcePackages/checkouts/Vendor/V.swift"]}


def record(directory: Path, name: str, indices, *, uuid=UUID_HEX, counters=7):
    path = directory / f"{name}.idx"
    with path.open("a") as fh:
        fh.write(f"# uuid {uuid} counters {counters}\n" + "".join(f"{i}\n" for i in indices))


@pytest.fixture
def records(tmp_path):
    d = tmp_path / "records"
    d.mkdir()
    record(d, "_launch", [2])
    return d


def load(**kw):
    return cmap.Binary(binary(FUNCS, UNITS, **kw))


# --------------------------------------------------------------------------
# Indices to files
# --------------------------------------------------------------------------

def test_binary_paths_are_relative_to_the_checkout_whichever_unit_directory_compiled_them():
    b = load()
    assert b.root == ROOT
    assert b.all_files == ["Palace/A.swift", "Palace/B.swift", "Palace/C.swift"]
    assert b.owner[0] == b.owner[1] == {"Palace/A.swift"}
    assert b.owner[4] == {"Palace/B.swift"}
    assert b.owner[5] == {"Palace/C.swift"}
    assert b.owner[6] == frozenset()   # a package checkout outside the tree


def test_binary_reads_compressed_file_lists():
    assert load(compress=True).all_files == ["Palace/A.swift", "Palace/B.swift", "Palace/C.swift"]


def test_binary_with_explicit_source_root_drops_files_outside_it():
    b = cmap.Binary(binary(FUNCS, UNITS), root=f"{ROOT}/Palace.xcodeproj")
    assert b.all_files == []


def test_build_maps_each_class_to_the_files_its_counters_belong_to(records):
    record(records, "AlphaTests", [1])
    record(records, "BothTests", [0, 5, 6])

    doc = cmap.build(load(), records, commit=COMMIT, date="2026-12-02T00:00:00+00:00", suite_passed=True)

    assert doc["files"] == {"Palace/A.swift": ["AlphaTests", "BothTests"], "Palace/B.swift": [],
                            "Palace/C.swift": ["BothTests"]}
    assert doc["classes"] == ["AlphaTests", "BothTests"]
    assert doc["launch_files"] == ["Palace/B.swift"]
    assert (doc["commit"], doc["suite_passed"], doc["binary_uuid"]) == (COMMIT, True, UUID_HEX)


def test_build_unions_a_class_recorded_twice(records):
    record(records, "TwiceTests", [0])
    record(records, "TwiceTests", [5])

    doc = cmap.build(load(), records, commit=COMMIT, date="d", suite_passed=True)

    assert doc["files"]["Palace/A.swift"] == ["TwiceTests"]
    assert doc["files"]["Palace/C.swift"] == ["TwiceTests"]


# --------------------------------------------------------------------------
# Inputs that cannot give a correct map
# --------------------------------------------------------------------------

@pytest.mark.parametrize("kw, fragment", [
    ({"uuid": "f" * 32}, "recorded from binary"),
    ({"counters": 8}, "recorded from binary"),
])
def test_build_rejects_a_record_from_another_binary(records, kw, fragment):
    record(records, "OtherTests", [0], **kw)
    with pytest.raises(cmap.MapError, match=fragment):
        cmap.build(load(), records, commit=COMMIT, date="d", suite_passed=True)


@pytest.mark.parametrize("text, fragment", [
    ("# uuid {u} counters 7\n7\n", "not a counter index"),
    ("# uuid {u} counters 7\n-1\n", "not a counter index"),
    ("0\n", "before any header"),
    ("", "no header"),
    ("# made by hand\n0\n", "unreadable header"),
])
def test_build_rejects_a_malformed_record(records, text, fragment):
    (records / "BadTests.idx").write_text(text.format(u=UUID_HEX))
    with pytest.raises(cmap.MapError, match=fragment):
        cmap.build(load(), records, commit=COMMIT, date="d", suite_passed=True)


def test_build_without_the_launch_record_fails(tmp_path):
    record(tmp_path, "AlphaTests", [0])
    with pytest.raises(cmap.MapError, match="_launch.idx"):
        cmap.build(load(), tmp_path, commit=COMMIT, date="d", suite_passed=True)


def test_build_with_no_class_record_fails(records):
    with pytest.raises(cmap.MapError, match="no class records"):
        cmap.build(load(), records, commit=COMMIT, date="d", suite_passed=True)


def test_build_rejects_a_record_not_named_after_a_class(records):
    record(records, "Not-A-Class", [0])
    with pytest.raises(cmap.MapError, match="not named after a test class"):
        cmap.build(load(), records, commit=COMMIT, date="d", suite_passed=True)


def test_binary_that_is_not_a_macho_fails():
    with pytest.raises(cmap.MapError, match="Mach-O"):
        cmap.Binary(b"\x7fELF" + b"\0" * 64)


def test_binary_without_coverage_sections_fails():
    raw = binary(FUNCS, UNITS, drop=[("__LLVM_COV", "__llvm_covfun")])
    with pytest.raises(cmap.MapError, match="code coverage"):
        cmap.Binary(raw)


def test_binary_with_a_partial_profile_record_fails():
    fl = file_list(UNITS["app"])
    raw = macho({("__DATA", "__llvm_prf_cnts"): (0x1000, b"\0" * 8),
                 ("__DATA", "__llvm_prf_data"): (0x8000, b"\0" * 60),
                 ("__LLVM_COV", "__llvm_covmap"): (0x20000, pad8(struct.pack("<IIII", 0, len(fl), 0, 5) + fl)),
                 ("__LLVM_COV", "__llvm_covfun"): (0x30000, b"")})
    with pytest.raises(cmap.MapError, match="64-byte records"):
        cmap.Binary(raw)


def test_binary_with_counters_outside_the_section_fails():
    raw = bytearray(binary([("alpha", 2, "app", [1])], {"app": UNITS["app"]}))
    # Point the record past the two counters it owns.
    data = cmap.read_macho(bytes(raw))[1][("__DATA", "__llvm_prf_data")][1]
    at = bytes(raw).find(data)
    struct.pack_into("<q", raw, at + 16, struct.unpack_from("<q", raw, at + 16)[0] + 8)
    with pytest.raises(cmap.MapError, match="outside the section"):
        cmap.Binary(bytes(raw))


# --------------------------------------------------------------------------
# Command line
# --------------------------------------------------------------------------

def run(*args):
    return subprocess.run([sys.executable, str(SCRIPT), *args], capture_output=True, text=True)


def test_cli_build_writes_the_map(tmp_path, records):
    (tmp_path / "bin").write_bytes(binary(FUNCS, UNITS))
    record(records, "AlphaTests", [0])
    out = tmp_path / "map.json"

    r = run("build", "--binary", str(tmp_path / "bin"), "--records", str(records), "--commit", COMMIT,
            "--date", "2026-12-02T07:00:00+00:00", "--suite-passed", "false", "--out", str(out))

    assert r.returncode == 0, r.stdout + r.stderr
    doc = json.loads(out.read_text())
    assert doc["files"]["Palace/A.swift"] == ["AlphaTests"]
    assert (doc["date"], doc["suite_passed"]) == ("2026-12-02T07:00:00+00:00", False)


@pytest.mark.parametrize("commit", ["abc123", "A" * 40, ""])
def test_cli_build_with_a_short_commit_writes_nothing(tmp_path, records, commit):
    (tmp_path / "bin").write_bytes(binary(FUNCS, UNITS))
    record(records, "AlphaTests", [0])
    out = tmp_path / "map.json"

    r = run("build", "--binary", str(tmp_path / "bin"), "--records", str(records), "--commit", commit,
            "--suite-passed", "true", "--out", str(out))

    assert r.returncode == 2
    assert not out.exists()


def test_cli_build_from_the_wrong_binary_writes_nothing(tmp_path, records):
    (tmp_path / "bin").write_bytes(binary(FUNCS, UNITS, uuid=b"\xff" * 16))
    record(records, "AlphaTests", [0])
    out = tmp_path / "map.json"

    r = run("build", "--binary", str(tmp_path / "bin"), "--records", str(records), "--commit", COMMIT,
            "--suite-passed", "true", "--out", str(out))

    assert r.returncode == 2
    assert "recorded from binary" in r.stdout
    assert not out.exists()


def test_build_unions_records_from_several_shards(tmp_path, records):
    other = tmp_path / "shard2"
    other.mkdir()
    record(other, "_launch", [5])
    record(records, "SplitTests", [0])
    record(other, "SplitTests", [2])
    record(other, "OnlyHereTests", [6])

    doc = cmap.build(load(), [records, other], commit=COMMIT, date="d", suite_passed=True)

    assert doc["files"]["Palace/A.swift"] == ["SplitTests"]
    assert doc["files"]["Palace/B.swift"] == ["SplitTests"]
    assert doc["launch_files"] == ["Palace/B.swift", "Palace/C.swift"]
    assert doc["classes"] == ["OnlyHereTests", "SplitTests"]


def test_build_needs_a_launch_record_in_some_shard(tmp_path):
    a, b = tmp_path / "a", tmp_path / "b"
    a.mkdir(); b.mkdir()
    record(a, "AlphaTests", [0])
    with pytest.raises(cmap.MapError, match="_launch.idx"):
        cmap.build(load(), [a, b], commit=COMMIT, date="d", suite_passed=True)


def test_build_needs_a_launch_record_in_every_shard(tmp_path, records):
    """A shard directory without one is a shard whose observer did not run."""
    empty = tmp_path / "shard2"
    empty.mkdir()
    record(records, "AlphaTests", [0])
    with pytest.raises(cmap.MapError, match="shard2"):
        cmap.build(load(), [records, empty], commit=COMMIT, date="d", suite_passed=True)


def test_binary_function_without_a_coverage_record_owns_none():
    raw = bytearray(binary(FUNCS, UNITS))
    covfun = cmap.read_macho(bytes(raw))[1][("__LLVM_COV", "__llvm_covfun")][1]
    at = bytes(raw).find(covfun)
    # Rename the first coverage record (alpha) so no profile record matches it.
    struct.pack_into("<Q", raw, at, 12345)
    b = cmap.Binary(bytes(raw))
    assert b.owner[0] is None and b.owner[1] is None
    assert b.owner[2] == {"Palace/B.swift"}


def test_build_counts_hits_on_a_function_with_no_coverage_record(records):
    raw = bytearray(binary(FUNCS, UNITS))
    covfun = cmap.read_macho(bytes(raw))[1][("__LLVM_COV", "__llvm_covfun")][1]
    struct.pack_into("<Q", raw, bytes(raw).find(covfun), 12345)
    record(records, "AlphaTests", [0, 1, 5])

    doc = cmap.build(cmap.Binary(bytes(raw)), records, commit=COMMIT, date="d", suite_passed=True)

    assert doc["unowned_counters"] == 2
    assert doc["files"]["Palace/C.swift"] == ["AlphaTests"]


@pytest.mark.parametrize("ids", [[0], [3], [9]])
def test_binary_with_a_file_index_outside_its_list_fails(ids):
    with pytest.raises(cmap.MapError, match="names file"):
        cmap.Binary(binary([("alpha", 1, "app", ids)], {"app": UNITS["app"]}))


def test_binary_whose_function_names_an_absent_file_list_fails():
    raw = bytearray(binary(FUNCS, UNITS))
    covfun = cmap.read_macho(bytes(raw))[1][("__LLVM_COV", "__llvm_covfun")][1]
    at = bytes(raw).find(covfun)
    struct.pack_into("<Q", raw, at + 20, 999)   # FilenamesRef of the first record
    with pytest.raises(cmap.MapError, match="does not hold"):
        cmap.Binary(bytes(raw))


def _shift_first_counter_ptr(delta):
    raw = bytearray(binary(FUNCS, UNITS))
    data = cmap.read_macho(bytes(raw))[1][("__DATA", "__llvm_prf_data")][1]
    at = bytes(raw).find(data)
    struct.pack_into("<q", raw, at + 16, struct.unpack_from("<q", raw, at + 16)[0] + delta)
    return bytes(raw)


def test_binary_whose_record_points_between_counters_fails():
    with pytest.raises(cmap.MapError, match="between counters"):
        cmap.Binary(_shift_first_counter_ptr(4))


def test_binary_whose_record_points_before_the_counters_fails():
    with pytest.raises(cmap.MapError, match="outside the section"):
        cmap.Binary(_shift_first_counter_ptr(-8))


def test_binary_with_an_old_coverage_mapping_version_fails():
    fl = file_list(UNITS["app"])
    raw = macho({("__DATA", "__llvm_prf_cnts"): (0x1000, b""),
                 ("__DATA", "__llvm_prf_data"): (0x8000, b""),
                 ("__LLVM_COV", "__llvm_covmap"): (0x20000, pad8(struct.pack("<IIII", 0, len(fl), 0, 4) + fl)),
                 ("__LLVM_COV", "__llvm_covfun"): (0x30000, b"")})
    with pytest.raises(cmap.MapError, match="older than 6"):
        cmap.Binary(raw)


def test_source_root_ignores_an_empty_compilation_directory():
    units = {**UNITS, "slash": ["/", f"{ROOT}/Palace/A.swift", f"{ROOT}/Palace/B.swift", "/usr/x.h", "/usr/y.h"]}
    funcs = FUNCS + [("slashy", 1, "slash", [3])]
    assert cmap.Binary(binary(funcs, units)).root == ROOT


def test_build_rejects_a_non_ascii_digit_index(records):
    (records / "OddTests.idx").write_text(f"# uuid {UUID_HEX} counters 7\n²\n")
    with pytest.raises(cmap.MapError, match="not a counter index"):
        cmap.build(load(), records, commit=COMMIT, date="d", suite_passed=True)
