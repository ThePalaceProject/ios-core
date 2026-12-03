#!/usr/bin/env python3
"""Build the coverage map: for each source file, the test classes that ran its code.

A test run with PALACE_COVERAGE_MAP_DIR set (PalaceTests/Coverage/
CoverageMapObserver.swift) leaves one <Class>.idx per test class: the indices
of the app image's profile counters that moved while the class ran, and
_launch.idx for the counters that moved before the first class. This script
turns those indices into file names, offline, from the same app binary:

  __llvm_prf_data   one 64-byte record per function: its name hash (MD5 of
                    the profile name) and where its counters start, relative
                    to the record
  __llvm_covfun     one record per function: its name hash and the files its
                    code is in, as indices into its translation unit's list
  __llvm_covmap     the file list of every translation unit, keyed by the
                    MD5 of its encoded bytes; the first entry is the
                    compilation directory

Paths are made relative to the source root: --source-root, or by default the
compilation directory that holds the most of the binary's files. Xcode
compiles some files from the checkout and some from Palace.xcodeproj, so
either can be a unit's compilation directory. A file outside the root (a
prebuilt library's sources) is left out.

The map lists every file the coverage mapping names, with an empty class list
for a file no class reached, so a file missing from the map is one the binary
did not compile (new, or declarations only). Any record that does not match
the binary (another UUID, another counter count, an index out of range) stops
the build: a map from the wrong binary would select the wrong classes.

    python3 scripts/ci-coverage-map.py build --binary Palace.debug.dylib \\
        --records DIR [--records DIR ...] --commit SHA [--date ISO] --suite-passed true|false --out MAP
    python3 scripts/ci-coverage-map.py show --map MAP FILE ...
"""
from __future__ import annotations

import argparse
import datetime as dt
import hashlib
import json
import re
import struct
import sys
import zlib
from pathlib import Path

SCHEMA = 1
LAUNCH = "_launch"
CLASS_NAME = re.compile(r"^[A-Za-z_][A-Za-z0-9_]*$")
# NameRef, FuncHash, CounterPtr, BitmapPtr, FunctionPointer, Values (8 bytes
# each), then NumCounters (4 bytes) at 48, then value-site and bitmap counts.
PRF_DATA_RECORD = 64
COUNTER_SIZE = 8
# From version 6 the first entry of a file list is the compilation directory.
COVMAP_VERSION_MIN = 6
_MH_MAGIC_64 = 0xFEEDFACF
_LC_SEGMENT_64 = 0x19
_LC_UUID = 0x1B


class MapError(Exception):
    """The inputs cannot give a correct map; no map is written."""


# --------------------------------------------------------------------------
# The binary
# --------------------------------------------------------------------------

def name_hash(data: bytes) -> int:
    """The profile runtime's name reference: the low 64 bits of MD5, little-endian."""
    return struct.unpack("<Q", hashlib.md5(data).digest()[:8])[0]


def read_macho(raw: bytes) -> tuple[str, dict[tuple[str, str], tuple[int, bytes]]]:
    """-> (UUID as lowercase hex, {(segment, section): (address, bytes)}) of a thin 64-bit Mach-O."""
    if len(raw) < 32 or struct.unpack_from("<I", raw, 0)[0] != _MH_MAGIC_64:
        raise MapError("the binary is not a thin 64-bit Mach-O")
    ncmds = struct.unpack_from("<I", raw, 16)[0]
    off, uuid, sections = 32, None, {}
    for _ in range(ncmds):
        if off + 8 > len(raw):
            raise MapError("truncated load commands")
        cmd, size = struct.unpack_from("<II", raw, off)
        if size < 8:
            raise MapError("malformed load command")
        if cmd == _LC_SEGMENT_64:
            nsects = struct.unpack_from("<I", raw, off + 64)[0]
            for k in range(nsects):
                s = off + 72 + k * 80
                sect = raw[s:s + 16].rstrip(b"\0").decode()
                seg = raw[s + 16:s + 32].rstrip(b"\0").decode()
                addr, sz, fileoff = struct.unpack_from("<QQI", raw, s + 32)
                if fileoff + sz > len(raw):
                    raise MapError(f"section {seg},{sect} runs past the end of the file")
                sections[(seg, sect)] = (addr, raw[fileoff:fileoff + sz])
        elif cmd == _LC_UUID:
            uuid = raw[off + 8:off + 24].hex()
        off += size
    if uuid is None:
        raise MapError("the binary has no LC_UUID")
    return uuid, sections


def _uleb(b: bytes, i: int) -> tuple[int, int]:
    result = shift = 0
    while True:
        if i >= len(b):
            raise MapError("truncated LEB128 value")
        byte = b[i]
        i += 1
        result |= (byte & 0x7F) << shift
        shift += 7
        if byte < 0x80:
            return result, i


def function_counters(data_addr: int, data: bytes, counters_addr: int) -> list[tuple[int, int, int]]:
    """-> [(name hash, first counter index, counter count)] from __llvm_prf_data."""
    if len(data) % PRF_DATA_RECORD:
        raise MapError(f"__llvm_prf_data is {len(data)} bytes, not a whole number of "
                       f"{PRF_DATA_RECORD}-byte records")
    out = []
    for k in range(len(data) // PRF_DATA_RECORD):
        rec = data[k * PRF_DATA_RECORD:(k + 1) * PRF_DATA_RECORD]
        name_ref, _hash, counter_ptr = struct.unpack_from("<QQq", rec, 0)
        count = struct.unpack_from("<I", rec, 48)[0]
        byte = data_addr + k * PRF_DATA_RECORD + counter_ptr - counters_addr
        if byte % COUNTER_SIZE:
            raise MapError(f"record {k} points between counters")
        out.append((name_ref, byte // COUNTER_SIZE, count))
    return out


def _file_list(encoded: bytes) -> list[str]:
    n, i = _uleb(encoded, 0)
    plain, i = _uleb(encoded, i)
    packed, i = _uleb(encoded, i)
    try:
        body = zlib.decompress(encoded[i:i + packed]) if packed else encoded[i:i + plain]
    except zlib.error as exc:
        raise MapError(f"a compressed file list cannot be read: {exc}")
    names, j = [], 0
    for _ in range(n):
        length, j = _uleb(body, j)
        names.append(body[j:j + length].decode("utf-8", errors="replace"))
        j += length
    return names


def translation_units(covmap: bytes) -> dict[int, list[str]]:
    """-> {MD5 of the encoded file list: [compilation dir, file, ...]} from __llvm_covmap."""
    out, i = {}, 0
    while i + 16 <= len(covmap):
        _records, size, _coverage, version = struct.unpack_from("<IIII", covmap, i)
        i += 16
        if version + 1 < COVMAP_VERSION_MIN:   # the field holds the version minus one
            raise MapError(f"coverage mapping version {version + 1} is older than {COVMAP_VERSION_MIN}")
        encoded = covmap[i:i + size]
        i = (i + size + 7) & ~7
        out[name_hash(encoded)] = _file_list(encoded)
    return out


def source_root(units: dict[int, list[str]]) -> str:
    """-> the compilation directory that holds the most of the units' files."""
    files = [absolute(u[0], f) for u in units.values() for f in u[1:]]
    # An empty root ("/") would hold every file, so it is never chosen. A
    # parent of the checkout could still win; --source-root overrides.
    roots = {u[0].rstrip("/") for u in units.values()} - {""}
    if not roots:
        raise MapError("__llvm_covmap holds no file list")
    return max(sorted(roots), key=lambda r: sum(1 for f in files if f.startswith(r + "/")))


def absolute(directory: str, path: str) -> str:
    return path if path.startswith("/") else f"{directory.rstrip('/')}/{path}"


def function_files(covfun: bytes, units: dict[int, list[str]], root: str) -> dict[int, set[str]]:
    """-> {name hash: files its code is in, relative to `root`} from __llvm_covfun."""
    out: dict[int, set[str]] = {}
    i = 0
    while i + 28 <= len(covfun):
        name_ref, size, _hash, files_ref = struct.unpack_from("<QIQQ", covfun, i)
        i += 28
        body = covfun[i:i + size]
        i = (i + size + 7) & ~7
        unit = units.get(files_ref)
        if unit is None:
            raise MapError(f"a function names a file list {files_ref:#x} that __llvm_covmap does not hold")
        n, j = _uleb(body, 0)
        out.setdefault(name_ref, set())
        for _ in range(n):
            idx, j = _uleb(body, j)
            if not 0 < idx < len(unit):
                raise MapError(f"a function names file {idx} of a {len(unit)}-entry list")
            rel = relative(root, absolute(unit[0], unit[idx]))
            if rel:
                out[name_ref].add(rel)
    return out


def relative(root: str, path: str) -> str | None:
    """-> absolute `path` relative to `root`, or None when it is outside it."""
    prefix = root.rstrip("/") + "/"
    return path[len(prefix):] if path.startswith(prefix) else None


class Binary:
    def __init__(self, raw: bytes, root: str | None = None):
        self.uuid, sections = read_macho(raw)
        try:
            counters_addr, counters = sections[("__DATA", "__llvm_prf_cnts")]
            data_addr, data = sections[("__DATA", "__llvm_prf_data")]
            covmap = sections[("__LLVM_COV", "__llvm_covmap")][1]
            covfun = sections[("__LLVM_COV", "__llvm_covfun")][1]
        except KeyError as exc:
            raise MapError(f"the binary has no {exc.args[0][1]} section; was it built with code coverage?")
        self.counter_count = len(counters) // COUNTER_SIZE
        units = translation_units(covmap)
        self.root = root.rstrip("/") if root else source_root(units)
        files = function_files(covfun, units, self.root)
        # counter index -> the files of the function that owns it
        self.owner: list[frozenset[str] | None] = [None] * self.counter_count
        for name_ref, first, count in function_counters(data_addr, data, counters_addr):
            if first < 0 or first + count > self.counter_count:
                raise MapError(f"a function's counters {first}..{first + count} are outside the section")
            # None: the function has no coverage record, so its hits are
            # counted as unowned. An empty set: its code is outside the root.
            owned = frozenset(files[name_ref]) if name_ref in files else None
            for k in range(first, first + count):
                self.owner[k] = owned
        self.all_files = sorted(set().union(*files.values())) if files else []


# --------------------------------------------------------------------------
# The records
# --------------------------------------------------------------------------

def read_record(path: Path, uuid: str, counter_count: int) -> set[int]:
    """-> the counter indices in one <Class>.idx. Every header must name this binary."""
    indices: set[int] = set()
    headers = 0
    for n, line in enumerate(path.read_text(encoding="utf-8").splitlines(), 1):
        if line.startswith("#"):
            m = re.fullmatch(r"# uuid ([0-9a-f]{32}) counters (\d+)", line)
            if not m:
                raise MapError(f"{path.name}:{n}: unreadable header {line!r}")
            if m.group(1) != uuid or int(m.group(2)) != counter_count:
                raise MapError(f"{path.name}:{n}: recorded from binary {m.group(1)} with "
                               f"{m.group(2)} counters, not {uuid} with {counter_count}")
            headers += 1
        elif line.strip():
            if not re.fullmatch(r"[0-9]+", line) or int(line) >= counter_count:
                raise MapError(f"{path.name}:{n}: {line!r} is not a counter index")
            if not headers:
                raise MapError(f"{path.name}:{n}: an index before any header")
            indices.add(int(line))
    if not headers:
        raise MapError(f"{path.name} has no header")
    return indices


def build(binary: Binary, records: Path | list[Path], *, commit: str, date: str,
          suite_passed: bool) -> dict:
    """-> the map. `records` may be several directories (one per shard); a
    class or the launch record found in more than one is the union of them."""
    dirs = [records] if isinstance(records, Path) else list(records)
    # Every shard's test process writes a launch record first, so a directory
    # without one is a shard whose observer did not run; its classes would be
    # missing from the map.
    missing = [str(d) for d in dirs if not (d / f"{LAUNCH}.idx").is_file()]
    if not dirs or missing:
        raise MapError(f"no {LAUNCH}.idx in {', '.join(missing) or 'any directory'}; the observer did not run")
    indices: dict[str, set[int]] = {}
    for d in dirs:
        for path in sorted(d.glob("*.idx")):
            name = path.stem
            if name != LAUNCH and not CLASS_NAME.match(name):
                raise MapError(f"{path.name} is not named after a test class")
            indices.setdefault(name, set()).update(read_record(path, binary.uuid, binary.counter_count))
    by_file: dict[str, set[str]] = {f: set() for f in binary.all_files}
    launch: set[str] = set()
    unowned = 0
    for name, idxs in indices.items():
        reached: set[str] = set()
        for idx in idxs:
            owner = binary.owner[idx]
            if owner is None:
                unowned += 1
            else:
                reached |= owner
        if name == LAUNCH:
            launch = reached
            continue
        for f in reached:
            by_file.setdefault(f, set()).add(name)
    classes = sorted(n for n in indices if n != LAUNCH)
    if not classes:
        raise MapError(f"no class records in {', '.join(map(str, dirs))}")
    return {"schema": SCHEMA, "kind": "coverage", "commit": commit, "date": date,
            "suite_passed": suite_passed, "binary_uuid": binary.uuid, "source_root": binary.root,
            "classes": classes, "launch_files": sorted(launch),
            "unowned_counters": unowned,
            "files": {f: sorted(cs) for f, cs in sorted(by_file.items())}}


# --------------------------------------------------------------------------
# main
# --------------------------------------------------------------------------

def _bool(text: str) -> bool:
    if text not in ("true", "false"):
        raise argparse.ArgumentTypeError("true or false")
    return text == "true"


def main(argv: list[str]) -> int:
    ap = argparse.ArgumentParser(description=__doc__.split("\n\n")[0])
    sub = ap.add_subparsers(dest="cmd", required=True)
    b = sub.add_parser("build")
    b.add_argument("--binary", required=True, help="the app image the records came from")
    b.add_argument("--records", required=True, action="append",
                   help="a directory of <Class>.idx files; repeat for one per shard")
    b.add_argument("--source-root", help="the checkout the binary was built from; default: "
                   "the compilation directory that holds the most files")
    b.add_argument("--commit", required=True)
    b.add_argument("--date", help="ISO 8601, UTC; default now")
    b.add_argument("--suite-passed", required=True, type=_bool,
                   help="whether the run that wrote the records passed; the selector uses only a passed one")
    b.add_argument("--out", required=True)
    s = sub.add_parser("show")
    s.add_argument("--map", required=True)
    s.add_argument("paths", nargs="+")
    args = ap.parse_args(argv[1:])

    if args.cmd == "show":
        doc = json.loads(Path(args.map).read_text(encoding="utf-8"))
        for p in args.paths:
            cs = doc["files"].get(p)
            where = " (runs at launch)" if p in doc["launch_files"] else ""
            print(f"{p}: {'not in the map' if cs is None else f'{len(cs)} class(es)'}{where}")
            for c in cs or []:
                print(f"  {c}")
        return 0

    try:
        if not re.fullmatch(r"[0-9a-f]{40}", args.commit):
            raise MapError(f"--commit {args.commit!r} is not a full commit hash")
        date = args.date or dt.datetime.now(dt.timezone.utc).replace(microsecond=0).isoformat()
        binary = Binary(Path(args.binary).read_bytes(), args.source_root)
        doc = build(binary, [Path(r) for r in args.records], commit=args.commit, date=date,
                    suite_passed=args.suite_passed)
    except (MapError, OSError) as exc:
        print(f"::error::no coverage map: {exc}")
        return 2
    Path(args.out).write_text(json.dumps(doc, indent=1, sort_keys=True) + "\n", encoding="utf-8")
    reached = sum(1 for cs in doc["files"].values() if cs)
    print(f"coverage map at {doc['commit'][:12]}: {len(doc['classes'])} classes, {len(doc['files'])} files "
          f"({reached} reached by a class, {len(doc['launch_files'])} at launch), "
          f"{doc['unowned_counters']} counter hit(s) with no file")
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv))
