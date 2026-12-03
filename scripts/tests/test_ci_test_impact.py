"""Tests for scripts/ci-test-impact.py: the full-suite triggers and the project-file diff parser.

A path the selector does not understand must give a full proposal. Each trigger
has a test that it does, and the project-file parser has a test for each kind of
line it accepts and for each way a diff can do more than add Swift files.
"""
from __future__ import annotations

import datetime as dt
import importlib.util
import json
import subprocess
import sys
from pathlib import Path

import pytest

REPO = Path(__file__).resolve().parents[2]
SCRIPT = REPO / "scripts" / "ci-test-impact.py"
spec = importlib.util.spec_from_file_location("ci_test_impact", SCRIPT)
imp = importlib.util.module_from_spec(spec)
sys.modules["ci_test_impact"] = imp
spec.loader.exec_module(imp)

INDEX = imp.TestIndex(
    classes_by_file={"PalaceTests/Book/TPPBookTests.swift": ["TPPBookTests"],
                     "PalaceTests/Two/TwoTests.swift": ["FirstTests", "SecondTests"]},
    bases={"PalaceTestCase"},
    declared_in={"TPPBookTests": "PalaceTests/Book/TPPBookTests.swift",
                 "FirstTests": "PalaceTests/Two/TwoTests.swift",
                 "SecondTests": "PalaceTests/Two/TwoTests.swift",
                 "PalaceTestCase": "PalaceTests/PalaceTestCase.swift"})


def _classify(paths, project_diff=None):
    return imp.classify(paths, project_diff=project_diff, index=INDEX, relevant=set())


def _one(path, project_diff=None):
    (c,) = _classify([path], project_diff)
    return c


# --------------------------------------------------------------------------
# Path kinds
# --------------------------------------------------------------------------

@pytest.mark.parametrize("path,kind,detail", [
    ("Palace/Packages/PalaceAuth/Sources/PalaceAuth/Token.swift", "package", "PalaceAuth"),
    ("Palace/Packages/PalaceAuth/Tests/PalaceAuthTests/TokenTests.swift", "package", "PalaceAuth"),
    ("Palace/Book/TPPBook.swift", "app", ""),
    ("PalaceTests/Book/TPPBookTests.swift", "test", "TPPBookTests"),
    ("PalaceTests/Two/TwoTests.swift", "test", "FirstTests,SecondTests"),
    ("PalaceUITests/Support/JourneyTestCase.swift", "build", ""),
    ("docs/README.md", "ignored", ""),
    ("README.md", "ignored", ""),
])
def test_classify_path_kinds(path, kind, detail):
    c = _one(path)
    assert (c.kind, c.detail) == (kind, detail)


@pytest.mark.parametrize("path,reason", [
    ("Palace/Packages/PalaceAuth/Package.swift", "Package.swift changed"),
    ("Palace/Packages/PalaceAuth/Package.resolved", "Package.resolved changed"),
    ("Palace.xcodeproj/project.xcworkspace/xcshareddata/swiftpm/Package.resolved", "Package.resolved"),
    ("Palace.xcodeproj/xcshareddata/xcschemes/Palace.xcscheme", "scheme"),
    ("ios-audiobooktoolkit", "submodule"),
    ("mobile-specs/bookmarks/x.json", "submodule"),
    (".github/workflows/unit-testing.yml", "unit-test workflow"),
    (".github/actions/checkout-adobe/action.yml", "unit-test workflow"),
    ("scripts/xcode-test-optimized.sh", "unit-test workflow"),
    ("PalaceTests/Mocks/TPPBookRegistryMock.swift", "shared test mock"),
    ("PalaceTests/PalaceTestCase.swift", "test base class"),
    ("PalaceTests/Helpers/Fixture.swift", "no test class"),
    ("PalaceTests/Fixtures/feed.json", "resource"),
    ("PalaceTests/en.lproj/Localizable.strings", "resource"),
    ("Palace/en.lproj/Localizable.strings", "resource"),
    ("Palace/Info.plist", "resource"),
    ("Palace/Palace-Bridging-Header.h", "Objective-C"),
    ("Palace/OPDS/TPPOPDSFeed.m", "Objective-C"),
    ("PalaceConfig/Debug.xcconfig", "setting"),
    ("Palace/Assets.xcassets/Contents.json", "resource"),
    ("Palace/Packages/PalaceAuth/Sources/PalaceAuth/Resources/x.json", "resource"),
    ("Palace/Packages/PalaceAuth/README.swift", "outside Sources and Tests"),
    ("Tools/Something.swift", "does not know"),
    ("Palace.xcodeproj/project.pbxproj", "diff is not available"),
])
def test_classify_full_triggers(path, reason):
    c = _one(path)
    assert c.kind == "full", c
    assert reason in c.detail, c.detail


# --------------------------------------------------------------------------
# Project-file diffs
# --------------------------------------------------------------------------

A, B, C, D, G = ("A" * 24, "B" * 24, "C" * 24, "D" * 24, "E" * 24)
HEADER = ("diff --git a/Palace.xcodeproj/project.pbxproj b/Palace.xcodeproj/project.pbxproj\n"
          "index 1..2 100644\n--- a/Palace.xcodeproj/project.pbxproj\n"
          "+++ b/Palace.xcodeproj/project.pbxproj\n")
BUILD = f"+\t\t{A} /* New.swift in Sources */ = {{isa = PBXBuildFile; fileRef = {B} /* New.swift */; }};"
REF = (f'+\t\t{B} /* New.swift */ = {{isa = PBXFileReference; lastKnownFileType = sourcecode.swift; '
       f'path = New.swift; sourceTree = "<group>"; }};')
REF_QUOTED = (f'+\t\t{B} /* New+X.swift */ = {{isa = PBXFileReference; includeInIndex = 1; '
              f'lastKnownFileType = sourcecode.swift; path = "New+X.swift"; sourceTree = "<group>"; }};')
GROUP_ENTRY = f"+\t\t\t\t{B} /* New.swift */,"
PHASE_ENTRY = f"+\t\t\t\t{A} /* New.swift in Sources */,"
NEW_GROUP = "\n".join([
    f"+\t\t{G} /* Dir */ = {{", "+\t\t\tisa = PBXGroup;", "+\t\t\tchildren = (",
    f"+\t\t\t\t{B} /* New.swift */,", "+\t\t\t);", "+\t\t\tpath = Dir;",
    '+\t\t\tsourceTree = "<group>";', "+\t\t};"])
GROUP_IN_PARENT = f"+\t\t\t\t{G} /* Dir */,"


def _diff(*lines, context=True):
    body = "@@ -1,3 +1,4 @@\n"
    if context:
        body += " \t\t/* Begin PBXBuildFile section */\n"
    return HEADER + body + "\n".join(lines) + "\n"


def test_project_diff_AddingASwiftFile_IsAccepted():
    r = imp.parse_project_diff(_diff(BUILD, REF, GROUP_ENTRY, PHASE_ENTRY))
    assert r.ok and r.new_swift == ["New.swift"]


def test_project_diff_AQuotedPath_IsAccepted():
    r = imp.parse_project_diff(_diff(BUILD.replace("New.swift", "New+X.swift"), REF_QUOTED))
    assert r.ok and r.new_swift == ["New+X.swift"]


def test_project_diff_ANewGroupHoldingTheFile_IsAccepted():
    r = imp.parse_project_diff(_diff(BUILD, REF, NEW_GROUP, GROUP_IN_PARENT, PHASE_ENTRY))
    assert r.ok, r.reason


@pytest.mark.parametrize("lines,reason", [
    ((BUILD, REF, f"-\t\t\t\t{C} /* Old.swift */,"), "removes or edits"),
    ((), "adds no line"),
    ((BUILD,), "existing file"),     # an existing file added to another target
    ((f"+\t\t\t\t{C} /* Old.swift in Sources */,",), "existing object"),
    ((GROUP_IN_PARENT,), "existing object"),
    ((f"+\t\t\t\tSWIFT_VERSION = 6.0;",), "not a Swift file"),
    ((f"+\t\t\t\tOTHER_SWIFT_FLAGS = \"-DDEBUG\";",), "not a Swift file"),
    ((f'+\t\t{B} /* x.json */ = {{isa = PBXFileReference; lastKnownFileType = text.json; '
      f'path = x.json; sourceTree = "<group>"; }};',), "not a Swift file"),
    ((f"+\t\t{A} /* New.swift in Resources */ = {{isa = PBXBuildFile; fileRef = {B} /* New.swift */; }};",
      REF), "not a Swift file"),
    ((f"+\t\t{A} /* X.framework in Frameworks */ = {{isa = PBXBuildFile; fileRef = {B} /* X.framework */; }};",),
     "not a Swift file"),
    ((f"+\t\t{G} /* Dir */ = {{", "+\t\t\tisa = PBXGroup;", "+\t\t\tchildren = ("), "not closed"),
    ((f"+\t\t{G} /* Dir */ = {{", "+\t\t\tisa = PBXGroup;", "+\t\t\tsettings = x;", "+\t\t};"),
     "unexpected line"),
    ((f"+\t\t{G} /* Palace */ = {{", "+\t\t\tisa = PBXNativeTarget;", "+\t\t};"), "not a Swift file"),
])
def test_project_diff_AnythingButAddingSwiftFiles_IsRejected(lines, reason):
    r = imp.parse_project_diff(_diff(*lines))
    assert not r.ok and reason in r.reason, r.reason


def test_project_diff_ABinaryDiff_IsRejected():
    assert not imp.parse_project_diff("Binary files a/x and b/x differ\n").ok


def test_project_diff_AnUnrecognisedLine_IsRejected():
    assert not imp.parse_project_diff(_diff(BUILD, REF) + "garbage\n").ok


def test_classify_UsesTheProjectDiff():
    good = _classify(["Palace.xcodeproj/project.pbxproj", "Palace/Book/New.swift"],
                     _diff(BUILD, REF, GROUP_ENTRY, PHASE_ENTRY))[0]
    assert good.kind == "project"
    bad = _one("Palace.xcodeproj/project.pbxproj", _diff(BUILD))
    assert bad.kind == "full" and "existing file" in bad.detail


# --------------------------------------------------------------------------
# Proposals
# --------------------------------------------------------------------------

def test_propose_AnyFullTrigger_GivesAFullProposalWithEveryReason():
    doc = imp.propose("package", _classify([
        "Palace/Packages/PalaceAuth/Sources/PalaceAuth/Token.swift",
        "PalaceTests/Mocks/M.swift", "Palace/Info.plist"]))
    assert doc["mode"] == "full" and doc["stage"] == "package"
    assert len(doc["reasons"]) == 2


def test_propose_AnAppChangeBeforeTheImpactStage_GivesFull():
    doc = imp.propose("package", _classify(["Palace/Book/TPPBook.swift"]))
    assert doc["mode"] == "full" and "impact stage" in doc["reasons"][0]


def test_propose_NothingRelevant_GivesFull():
    doc = imp.propose("package", _classify(["docs/README.md"]))
    assert doc["mode"] == "full"


def test_cli_ASelectorFailure_WritesAFullProposal(tmp_path):
    out = tmp_path / "p.json"
    r = subprocess.run([sys.executable, str(SCRIPT), "propose", "--stage", "package",
                        "--changed", str(tmp_path / "absent.txt"), "--out", str(out)],
                       capture_output=True, text=True)
    assert r.returncode == 0, r.stderr
    doc = json.loads(out.read_text())
    assert doc["mode"] == "full" and "selector failed" in doc["reasons"][0]


def test_cli_AProjectChangeWithoutItsDiff_IsFull(tmp_path):
    changed = tmp_path / "c.txt"
    changed.write_text("Palace.xcodeproj/project.pbxproj\n")
    out = tmp_path / "p.json"
    subprocess.run([sys.executable, str(SCRIPT), "propose", "--stage", "package", "--changed",
                    str(changed), "--pbxproj-diff", str(tmp_path / "absent.diff"), "--out", str(out)],
                   check=True, capture_output=True)
    assert "diff is not available" in json.loads(out.read_text())["reasons"][0]


# --------------------------------------------------------------------------
# The test index against the tree
# --------------------------------------------------------------------------

def test_build_test_index_FindsTheTreesTestClassesAndBases():
    """Guards the index against matching nothing: the tree has over a thousand
    test classes and the shared base classes."""
    ix = imp.build_test_index(REPO)
    total = sum(len(v) for v in ix.classes_by_file.values())
    assert total > 1000
    assert {"PalaceTestCase", "PalaceWiringTestCase"} <= ix.bases
    assert "PalaceTestCase" not in {c for v in ix.classes_by_file.values() for c in v}


def test_build_test_index_InheritedTestsMakeATestClass(tmp_path):
    root = tmp_path / "PalaceTests"
    root.mkdir()
    (root / "Base.swift").write_text(
        "class SharedTests: XCTestCase {\n    func testShared() {}\n}\n"
        "class Helper: XCTestCase {\n}\n")
    (root / "Sub.swift").write_text("final class OnTests: SharedTests {\n}\n"
                                    "@MainActor final class OwnTests: XCTestCase {\n"
                                    "    func testA() async throws {}\n}\n"
                                    "class NotATest: NSObject {\n    func testX() {}\n}\n")
    ix = imp.build_test_index(tmp_path)
    assert ix.classes_by_file == {"PalaceTests/Base.swift": ["SharedTests"],
                                  "PalaceTests/Sub.swift": ["OnTests", "OwnTests"]}
    assert ix.bases == {"SharedTests"}


def test_classify_AProjectReferenceToAFileTheChangeDoesNotAdd_IsFull():
    """Adding a reference to an existing source compiles it into a target; only
    a reference to a file this change adds is a new file."""
    diff = _diff(BUILD, REF, GROUP_ENTRY, PHASE_ENTRY)
    alone = imp.classify(["Palace.xcodeproj/project.pbxproj"], project_diff=diff, index=INDEX, relevant=set())
    assert alone[0].kind == "full" and "does not add" in alone[0].detail
    paired = imp.classify(["Palace.xcodeproj/project.pbxproj", "Palace/Book/New.swift"],
                          project_diff=diff, index=INDEX, relevant=set())
    assert paired[0].kind == "project"


def _test_tree(tmp_path, files):
    for rel, text in files.items():
        p = tmp_path / rel
        p.parent.mkdir(parents=True, exist_ok=True)
        p.write_text(text)
    return imp.build_test_index(tmp_path)


T = "final class {c}: XCTestCase {{\n    func testA() {{ {body} }}\n}}\n"


@pytest.mark.parametrize("helper", [
    "final class MockThing {}\n",
    "struct MockThing {}\n",
    "enum MockThing { case a }\n",
    "func MockThing() {}\n",
])
def test_a_test_file_whose_helper_another_test_uses_is_shared(tmp_path, helper):
    ix = _test_tree(tmp_path, {
        "PalaceTests/ATests.swift": T.format(c="ATests", body="") + helper,
        "PalaceTests/BTests.swift": T.format(c="BTests", body="_ = MockThing()"),
    })
    assert "MockThing" in ix.shared["PalaceTests/ATests.swift"]
    assert "PalaceTests/BTests.swift" not in ix.shared
    a, b = imp.classify(["PalaceTests/ATests.swift", "PalaceTests/BTests.swift"], project_diff=None,
                        index=ix, relevant=set())
    assert a.kind == "full" and "other tests depend on" in a.detail
    assert b.kind == "test"


def test_a_private_helper_with_the_same_name_elsewhere_is_not_shared(tmp_path):
    ix = _test_tree(tmp_path, {
        "PalaceTests/ATests.swift": T.format(c="ATests", body="") + "private final class SpyDelegate {}\n",
        "PalaceTests/BTests.swift": T.format(c="BTests", body="") + "private final class SpyDelegate {}\n",
    })
    assert ix.shared == {}


@pytest.mark.parametrize("extension,shared", [
    ("extension XCTestCase {\n    func wait() {}\n}\n", True),
    ("extension TPPBook {\n    static func fixture() {}\n}\n", True),
    ("extension ATests {\n    func helper() {}\n}\n", False),
])
def test_an_extension_of_a_type_the_file_does_not_declare_is_shared(tmp_path, extension, shared):
    ix = _test_tree(tmp_path, {"PalaceTests/ATests.swift": T.format(c="ATests", body="") + extension})
    assert ("PalaceTests/ATests.swift" in ix.shared) == shared
# --------------------------------------------------------------------------
# Stage 1: package selection, on a small tree
# --------------------------------------------------------------------------

def _write(root: Path, rel: str, text: str):
    p = root / rel
    p.parent.mkdir(parents=True, exist_ok=True)
    p.write_text(text)


@pytest.fixture
def tree(tmp_path):
    """Logging <- Network <- Catalog; Prefs stands alone. Logging and Prefs
    have wired package tests."""
    r = tmp_path
    pkg = 'let p = Package(name: "{n}", dependencies: [{deps}], targets: [.target(name: "{n}"){tt}])\n'
    _write(r, "Palace/Packages/PalaceLogging/Package.swift",
           pkg.format(n="PalaceLogging", deps="", tt=', .testTarget(name: "PalaceLoggingTests")'))
    _write(r, "Palace/Packages/PalaceNetwork/Package.swift",
           pkg.format(n="PalaceNetwork", deps='.package(path: "../PalaceLogging")', tt=""))
    _write(r, "Palace/Packages/PalaceCatalog/Package.swift",
           pkg.format(n="PalaceCatalog", deps='.package(path: "../PalaceNetwork")', tt=""))
    _write(r, "Palace/Packages/PalacePrefs/Package.swift",
           pkg.format(n="PalacePrefs", deps="", tt=', .testTarget(name: "PalacePrefsTests")'))
    _write(r, ".github/workflows/unit-testing.yml",
           "run: swift test --enable-code-coverage --package-path Palace/Packages/PalaceLogging\n"
           "run: swift test --enable-code-coverage --package-path Palace/Packages/PalacePrefs\n")
    _write(r, "Palace/Catalog/CatalogStore.swift",
           "import PalaceCatalog\nfinal class CatalogStore {\n    class func make() {}\n"
           "    enum Error {}\n}\n")
    _write(r, "Palace/Settings/Prefs.swift",
           "import PalacePrefs\nstruct PrefsView {}\nlet x = isLCPAudiobookStreamingEnabled\n")
    _write(r, "Palace/Book/Book.swift", "struct Book {}\n")
    t = "import XCTest\n{imp}\nfinal class {c}: XCTestCase {{\n    func testA() {{ {body} }}\n}}\n"
    _write(r, "PalaceTests/ImportsNetworkTests.swift", t.format(imp="import PalaceNetwork", c="ImportsNetworkTests", body=""))
    _write(r, "PalaceTests/UsesStoreTests.swift", t.format(imp="@testable import Palace", c="UsesStoreTests", body="_ = CatalogStore.self"))
    _write(r, "PalaceTests/UsesPrefsTests.swift", t.format(imp="@testable import Palace", c="UsesPrefsTests", body="_ = PrefsView()"))
    _write(r, "PalaceTests/BookTests.swift", t.format(imp="@testable import Palace", c="BookTests", body="_ = Book(); let e: Error? = nil"))
    _write(r, "PalaceTests/SignInFlowTests.swift", t.format(imp="", c="SignInFlowTests", body=""))
    _write(r, "scripts/ci-test-safety-set.txt", "class SignIn\n")
    return r


def _sel(tree, packages):
    g = imp.read_package_graph(tree)
    return imp.package_selection(packages, g, imp.read_sources(tree / "Palace", tree, skip=imp.PACKAGES_DIR),
                                 imp.read_sources(tree / "PalaceTests", tree), imp.build_test_index(tree))


def test_package_graph_ReadsDependenciesModulesAndWiredTests(tree):
    g = imp.read_package_graph(tree)
    assert g.deps["PalaceCatalog"] == {"PalaceNetwork"}
    assert g.modules["PalaceLogging"] == {"PalaceLogging"}
    assert g.wired == {"PalaceLogging", "PalacePrefs"}
    assert g.users_closure({"PalaceLogging"}) == {"PalaceLogging", "PalaceNetwork", "PalaceCatalog"}
    assert g.users_closure({"PalaceCatalog"}) == {"PalaceCatalog"}


def test_package_selection_FollowsUsersImportsAndAppTypes(tree):
    classes, extras, _ = _sel(tree, {"PalaceLogging"})
    # Network imports nothing changed directly, but Logging sits under it; the
    # store imports Catalog, which sits above both.
    assert set(classes) == {"ImportsNetworkTests", "UsesStoreTests"}
    assert extras == ["packages"]


def test_package_selection_AnUnrelatedPackageSelectsOnlyItsUsers(tree):
    classes, extras, _ = _sel(tree, {"PalacePrefs"})
    assert set(classes) == {"UsesPrefsTests"}
    assert extras == ["packages", "streaming-on"]      # Prefs.swift reads the flag


def test_package_selection_NestedAndMemberNamesDoNotSelect(tree):
    """`class func` and a nested `Error` are not type names a test can reach."""
    classes, _, _ = _sel(tree, {"PalaceCatalog"})
    assert "BookTests" not in classes


def test_package_selection_APackageWithoutWiredTestsRunsNoPackageLeg(tree):
    _, extras, _ = _sel(tree, {"PalaceCatalog"})
    assert "packages" not in extras


def test_propose_APackageChange_SelectsUsersPlusTheSafetySet(tree):
    changes = imp.classify(["Palace/Packages/PalaceCatalog/Sources/PalaceCatalog/X.swift"],
                           project_diff=None, repo=tree, relevant=set())
    doc = imp.propose("package", changes, repo=tree)
    assert doc["mode"] == "selected"
    assert set(doc["classes"]) == {"PalaceTests/UsesStoreTests", "PalaceTests/SignInFlowTests"}
    assert doc["classes"]["PalaceTests/SignInFlowTests"] == "safety set: class SignIn"


def test_propose_ATestOnlyChange_SelectsItsClassesPlusTheSafetySet(tree):
    changes = imp.classify(["PalaceTests/BookTests.swift"], project_diff=None, repo=tree, relevant=set())
    doc = imp.propose("package", changes, repo=tree)
    assert set(doc["classes"]) == {"PalaceTests/BookTests", "PalaceTests/SignInFlowTests"}
    assert doc["extras"] == []


def test_propose_AnUnknownPackage_IsFull(tree):
    changes = [imp.Change("Palace/Packages/PalaceGhost/Sources/G/G.swift", "package", "PalaceGhost")]
    doc = imp.propose("package", changes, repo=tree)
    assert doc["mode"] == "full" and "PalaceGhost" in doc["reasons"][0]


def test_propose_AnAppChangeWithoutACoverageMap_IsFull(tree):
    changes = imp.classify(["Palace/Book/Book.swift"], project_diff=None, repo=tree, relevant=set())
    doc = imp.propose("impact", changes, repo=tree)
    assert doc["mode"] == "full"
    assert doc["reasons"] == ["app source change: the coverage map is absent or unreadable"]


def test_propose_ABrokenSafetySetFailsTheSelector(tree):
    (tree / "scripts/ci-test-safety-set.txt").write_text("nonsense\n")
    changes = imp.classify(["PalaceTests/BookTests.swift"], project_diff=None, repo=tree, relevant=set())
    with pytest.raises(imp.SafetySetError):
        imp.propose("package", changes, repo=tree)


def _graph(deps, wired=()):
    return imp.PackageGraph({p: set(d) for p, d in deps.items()}, {p: {p} for p in deps}, set(wired))


def test_package_selection_ATestableImportSelects(tree):
    (tree / "PalaceTests/TestableTests.swift").write_text(
        "@testable import PalaceCatalog\nfinal class TestableTests: XCTestCase {\n    func testA() {}\n}\n")
    classes, _, _ = _sel(tree, {"PalaceCatalog"})
    assert classes["TestableTests"] == "imports PalaceCatalog"


def test_package_selection_RunsThePackageLegWhenAWiredUserIsAffected():
    """A change to an unwired package still reaches the tests of a wired package above it."""
    g = _graph({"PalaceNetwork": [], "PalaceAuth": ["PalaceNetwork"]}, wired=["PalaceAuth"])
    _, extras, _ = imp.package_selection({"PalaceNetwork"}, g, {}, {}, imp.TestIndex({}, set(), {}))
    assert extras == ["packages"]


def test_package_selection_AFeatureFlagChangeRunsTheFlagOnLeg():
    g = _graph({"PalaceFeatureFlags": [], "PalaceCatalog": ["PalaceFeatureFlags"]})
    _, extras, _ = imp.package_selection({"PalaceFeatureFlags"}, g, {}, {}, imp.TestIndex({}, set(), {}))
    assert extras == ["streaming-on"]


def test_package_selection_AnExtensionOnlyAppFileSelectsTestsOfTheExtendedType(tree):
    (tree / "Palace/Book/Book+Catalog.swift").write_text(
        "import PalaceCatalog\nextension Book {\n    func catalogEntry() {}\n}\n")
    classes, _, _ = _sel(tree, {"PalaceCatalog"})
    assert "BookTests" in classes


# --------------------------------------------------------------------------
# The static reference map
# --------------------------------------------------------------------------

def _refs(tree):
    return imp.build_reference_map(tree)


def test_reference_map_ListsTheTestsThatNameEachFilesTypes(tree):
    refs = _refs(tree)
    assert set(refs["Palace/Book/Book.swift"]) == {"BookTests"}
    assert set(refs["Palace/Catalog/CatalogStore.swift"]) == {"UsesStoreTests"}
    assert refs["Palace/Book/Book.swift"]["BookTests"] == "names Book, declared in Palace/Book/Book.swift"


def test_reference_map_ANestedTypeNameDoesNotSelect(tree):
    """BookTests names `Error`, which CatalogStore.swift declares only inside CatalogStore."""
    assert "BookTests" not in _refs(tree)["Palace/Catalog/CatalogStore.swift"]


def test_reference_map_ATopLevelFunctionNamedByATestSelectsIt(tree):
    _write(tree, "Palace/Utilities/Format.swift", "import Foundation\n\nfunc formatDuration(_ s: Int) -> String { \"\" }\n")
    _write(tree, "PalaceTests/FormatTests.swift",
           "import XCTest\nfinal class FormatTests: XCTestCase {\n    func testA() { _ = formatDuration(1) }\n}\n")
    assert set(_refs(tree)["Palace/Utilities/Format.swift"]) == {"FormatTests"}


@pytest.mark.parametrize("decl", ["let accountKeyName = \"k\"", "var accountKeyName = 0",
                                  "public let accountKeyName = 1"])
def test_reference_map_ATopLevelConstantOrVariableNamedByATestSelectsIt(tree, decl):
    _write(tree, "Palace/Utilities/Keys.swift", f"import Foundation\n\n{decl}\n")
    _write(tree, "PalaceTests/KeysTests.swift",
           "import XCTest\nfinal class KeysTests: XCTestCase {\n    func testA() { _ = accountKeyName }\n}\n")
    assert set(_refs(tree)["Palace/Utilities/Keys.swift"]) == {"KeysTests"}


def test_reference_map_AMemberNameDoesNotSelect(tree):
    """Only top-level names count: a test calling a member named like it uses the owning type's name."""
    _write(tree, "Palace/Utilities/Shelf.swift",
           "struct Shelf {\n    func arrange() {}\n    let width = 1\n    var height = 2\n}\n")
    _write(tree, "PalaceTests/ArrangeTests.swift",
           "import XCTest\nfinal class ArrangeTests: XCTestCase {\n"
           "    func testA() { arrange(); _ = width; _ = height }\n}\n")
    assert "ArrangeTests" not in _refs(tree)["Palace/Utilities/Shelf.swift"]


def test_reference_map_FollowsOneHopThroughATestMock(tree):
    """A protocol has no code to record; tests reach it through a mock."""
    _write(tree, "Palace/Network/Executing.swift", "protocol RequestExecuting {}\n")
    _write(tree, "PalaceTests/Mocks/ExecutorMock.swift",
           "@testable import Palace\nfinal class ExecutorMock: RequestExecuting {}\n")
    _write(tree, "PalaceTests/UsesMockTests.swift",
           "import XCTest\nfinal class UsesMockTests: XCTestCase {\n    func testA() { _ = ExecutorMock() }\n}\n")
    refs = _refs(tree)["Palace/Network/Executing.swift"]
    assert refs == {"UsesMockTests": "names ExecutorMock from PalaceTests/Mocks/ExecutorMock.swift, "
                                     "which names RequestExecuting from Palace/Network/Executing.swift"}


def test_reference_map_FollowsAHelperInATestFileWithTestClasses(tree):
    _write(tree, "Palace/Network/Executing.swift", "protocol RequestExecuting {}\n")
    _write(tree, "PalaceTests/HelperOwnerTests.swift",
           "import XCTest\nfinal class StubExecutor: RequestExecuting {}\n"
           "final class HelperOwnerTests: XCTestCase {\n    func testA() {}\n}\n")
    _write(tree, "PalaceTests/UsesStubTests.swift",
           "import XCTest\nfinal class UsesStubTests: XCTestCase {\n    func testA() { _ = StubExecutor() }\n}\n")
    assert "UsesStubTests" in _refs(tree)["Palace/Network/Executing.swift"]


def test_reference_map_FollowsAHelperFunctionInASupportFile(tree):
    _write(tree, "Palace/Network/Executing.swift", "protocol RequestExecuting {}\n")
    _write(tree, "PalaceTests/Mocks/Factory.swift", "func makeExecutor() -> RequestExecuting? { nil }\n")
    _write(tree, "PalaceTests/UsesFactoryFuncTests.swift",
           "import XCTest\nfinal class UsesFactoryFuncTests: XCTestCase {\n    func testA() { _ = makeExecutor() }\n}\n")
    assert "UsesFactoryFuncTests" in _refs(tree)["Palace/Network/Executing.swift"]


def test_reference_map_DoesNotFollowASecondHop(tree):
    _write(tree, "Palace/Network/Executing.swift", "protocol RequestExecuting {}\n")
    _write(tree, "PalaceTests/Mocks/ExecutorMock.swift", "final class ExecutorMock: RequestExecuting {}\n")
    _write(tree, "PalaceTests/Mocks/Factory.swift", "func makeFactory() -> ExecutorMock { ExecutorMock() }\n")
    _write(tree, "PalaceTests/UsesFactoryTests.swift",
           "import XCTest\nfinal class UsesFactoryTests: XCTestCase {\n    func testA() { _ = makeFactory() }\n}\n")
    assert "UsesFactoryTests" not in _refs(tree)["Palace/Network/Executing.swift"]


@pytest.mark.parametrize("decl", [
    "nonisolated(unsafe) var sharedCounter = 0",
    "private(set) var sharedCounter = 0",
    "package let sharedCounter = 0",
    "#if DEBUG\n    func sharedCounter() {}\n#endif",
    "distributed actor SharedCounter {}",
])
def test_reference_map_AFileWithATopLevelDeclarationItCannotReadIsLeftOut(tree, decl):
    _write(tree, "Palace/Utilities/Odd.swift", f"struct Readable {{}}\n{decl}\n")
    assert "Palace/Utilities/Odd.swift" not in _refs(tree)


def test_reference_map_ABraceInATopLevelStringDoesNotHideAnUnreadDeclaration(tree):
    _write(tree, "Palace/Utilities/Odd.swift",
           'struct Readable {}\nlet template = "{name"\nprivate(set) var sharedCounter = 0\n')
    assert "Palace/Utilities/Odd.swift" not in _refs(tree)


def test_reference_map_AKeywordInATopLevelStringIsNotADeclaration(tree):
    _write(tree, "Palace/Utilities/Words.swift",
           'struct Words {}\nlet phrase = Words.self; let label = "var class func"\n')
    assert "Palace/Utilities/Words.swift" in _refs(tree)


def test_reference_map_MembersStringsAndCommentsAreNotUnreadDeclarations(tree):
    _write(tree, "Palace/Utilities/Fine.swift",
           "/* let commented = 1\n var block = 2 */\n"
           "struct Fine {\n    let width = 1\n    func f() { let s = \"//{\"; _ = s }\n}\n"
           "// var trailing = 3\nextension Fine {\n    var height: Int { 2 }\n}\n")
    assert "Palace/Utilities/Fine.swift" in _refs(tree)


def test_reference_map_AFileThatDeclaresNoNameIsLeftOut(tree):
    _write(tree, "Palace/Utilities/Empty.swift", "import Foundation\n// nothing here yet\n")
    assert "Palace/Utilities/Empty.swift" not in _refs(tree)


def test_reference_map_AFileNoTestNamesIsListedWithNoClasses(tree):
    _write(tree, "Palace/Utilities/Lonely.swift", "struct Lonely {}\n")
    assert _refs(tree)["Palace/Utilities/Lonely.swift"] == {}


def test_reference_map_ATestSupportFileNamingATypeSelectsNothing(tree):
    _write(tree, "Palace/Utilities/Lonely.swift", "struct Lonely {}\n")
    _write(tree, "PalaceTests/Support/LonelyFactory.swift", "@testable import Palace\nfunc makeLonely() -> Lonely { Lonely() }\n")
    assert _refs(tree)["Palace/Utilities/Lonely.swift"] == {}


def test_reference_map_PackageSourcesAreNotAppFiles(tree):
    _write(tree, "Palace/Packages/PalaceCatalog/Sources/PalaceCatalog/Feed.swift", "public struct Feed {}\n")
    assert not any(f.startswith("Palace/Packages/") for f in _refs(tree))


def test_cli_reference_map_WritesTheMapForTheTree(tmp_path):
    out = tmp_path / "refs.json"
    r = subprocess.run([sys.executable, str(SCRIPT), "reference-map", "--out", str(out)],
                       capture_output=True, text=True)
    assert r.returncode == 0, r.stdout + r.stderr
    doc = json.loads(out.read_text())
    assert doc["kind"] == "reference"
    assert doc["files"]["Palace/Accounts/Library/AccountsManager.swift"], "many tests name AccountsManager"



# --------------------------------------------------------------------------
# The impact stage: app changes through the coverage and reference maps
# --------------------------------------------------------------------------

NOW = dt.datetime(2026, 12, 2, 12, 0, tzinfo=dt.timezone.utc)
MAP_CLASSES = ["BookTests", "ImportsNetworkTests", "SignInFlowTests", "UsesPrefsTests", "UsesStoreTests"]


def _map(**over):
    doc = {"schema": 1, "kind": "coverage", "commit": "b" * 40, "date": "2026-12-02T07:00:00+00:00",
           "suite_passed": True, "classes": list(MAP_CLASSES), "launch_files": [],
           "files": {"Palace/Book/Book.swift": ["UsesStoreTests"],
                     "Palace/Catalog/CatalogStore.swift": ["UsesStoreTests"],
                     "Palace/Settings/Prefs.swift": []}}
    doc.update(over)
    return doc


def _impact(tree, paths, coverage=None, behind=3, now=NOW):
    changes = imp.classify(paths, project_diff=None, repo=tree, relevant=set())
    return imp.propose("impact", changes, repo=tree, coverage=_map() if coverage is None else coverage,
                       map_behind=behind, now=now)


def test_impact_AnAppChange_SelectsCoverageAndReferenceClassesPlusTheSafetySet(tree):
    doc = _impact(tree, ["Palace/Book/Book.swift"])
    assert doc["mode"] == "selected"
    assert doc["classes"] == {
        "PalaceTests/BookTests": "names Book, declared in Palace/Book/Book.swift",
        "PalaceTests/SignInFlowTests": "safety set: class SignIn",
        "PalaceTests/UsesStoreTests": "ran code in Palace/Book/Book.swift"}
    assert doc["map_commit"] == "b" * 40
    assert doc["extras"] == []
    assert doc["reasons"] == ["coverage map at bbbbbbbbbbbb (2026-12-02T07:00:00+00:00), 3 commit(s) behind the base"]


def test_impact_ATestClassTheMapDoesNotHold_IsSelectedAsNew(tree):
    doc = _impact(tree, ["Palace/Book/Book.swift"],
                  coverage=_map(classes=[c for c in MAP_CLASSES if c != "ImportsNetworkTests"]))
    assert doc["classes"]["PalaceTests/ImportsNetworkTests"] == "not in the coverage map at bbbbbbbbbbbb"


def test_impact_AFileMissingFromTheCoverageMap_IsFull(tree):
    _write(tree, "Palace/Book/Shelf.swift", "struct Shelf {}\n")
    doc = _impact(tree, ["Palace/Book/Shelf.swift"])
    assert doc["mode"] == "full"
    assert doc["reasons"] == ["Palace/Book/Shelf.swift: not in the coverage map (a new file, or no compiled code)"]


def test_impact_AFileMissingFromTheReferenceMap_IsFull(tree):
    _write(tree, "Palace/Book/Glue.swift", "import Foundation\n")
    doc = _impact(tree, ["Palace/Book/Glue.swift"],
                  coverage=_map(files={**_map()["files"], "Palace/Book/Glue.swift": ["BookTests"]}))
    assert doc["mode"] == "full"
    assert doc["reasons"] == ["Palace/Book/Glue.swift: declares no name the reference map can follow"]


def test_impact_AFileNoClassReached_StillSelectsItsReferencesAndTheSafetySet(tree):
    doc = _impact(tree, ["Palace/Settings/Prefs.swift"])
    assert set(doc["classes"]) == {"PalaceTests/UsesPrefsTests", "PalaceTests/SignInFlowTests"}


def test_impact_AFileThatReadsTheStreamingFlag_RunsTheFlagOnLeg(tree):
    assert _impact(tree, ["Palace/Settings/Prefs.swift"])["extras"] == ["streaming-on"]


def test_impact_AFileThatRunsAtLaunch_IsFull(tree):
    doc = _impact(tree, ["Palace/Book/Book.swift"], coverage=_map(launch_files=["Palace/Book/Book.swift"]))
    assert doc["mode"] == "full"
    assert doc["reasons"] == ["Palace/Book/Book.swift: runs at app launch, before any test class; "
                              "launch state is credited to no class"]


def test_impact_AFileUsedByAFlagReader_RunsTheFlagOnLeg(tree):
    """Prefs.swift reads the streaming flag; code it reaches only with the flag on is in no record."""
    _write(tree, "Palace/Settings/Prefs.swift",
           "import PalacePrefs\nstruct PrefsView { let b = Book() }\nlet x = isLCPAudiobookStreamingEnabled\n")
    assert _impact(tree, ["Palace/Book/Book.swift"])["extras"] == ["streaming-on"]


def test_impact_AFileNoFlagReaderUses_RunsNoFlagOnLeg(tree):
    assert _impact(tree, ["Palace/Catalog/CatalogStore.swift"])["extras"] == []


def test_impact_AppAndTestAndPackageChangesUnionTheirSelections(tree):
    doc = _impact(tree, ["Palace/Settings/Prefs.swift", "PalaceTests/BookTests.swift",
                         "Palace/Packages/PalaceNetwork/Sources/PalaceNetwork/N.swift"])
    assert {"PalaceTests/UsesPrefsTests", "PalaceTests/BookTests", "PalaceTests/ImportsNetworkTests",
            "PalaceTests/SignInFlowTests"} <= set(doc["classes"])


def test_impact_AFullTriggerBesideAnAppChange_IsFull(tree):
    doc = _impact(tree, ["Palace/Book/Book.swift", "Palace/Info.plist"])
    assert doc["mode"] == "full"


def test_impact_TheMapIsNotNeededWithoutAnAppChange(tree):
    changes = imp.classify(["PalaceTests/BookTests.swift"], project_diff=None, repo=tree, relevant=set())
    doc = imp.propose("impact", changes, repo=tree, coverage=None, map_behind=None, now=NOW)
    assert doc["mode"] == "selected" and "map_commit" not in doc


@pytest.mark.parametrize("coverage, behind, now, fragment", [
    (None, 3, NOW, "is absent or unreadable"),
    ([], 3, NOW, "is not a schema-1 coverage map"),
    (_map(kind="reference"), 3, NOW, "is not a schema-1 coverage map"),
    (_map(schema=2), 3, NOW, "is not a schema-1 coverage map"),
    (_map(files={}), 3, NOW, "holds no files or no classes"),
    (_map(classes=[]), 3, NOW, "holds no files or no classes"),
    (_map(files={"Palace/Book/Book.swift": "UsesStoreTests"}), 3, NOW, "holds no files or no classes"),
    (_map(suite_passed=False), 3, NOW, "did not pass"),
    (_map(suite_passed="true"), 3, NOW, "did not pass"),
    (_map(suite_passed=1), 3, NOW, "did not pass"),
    (_map(classes="BookTests"), 3, NOW, "holds no files or no classes"),
    (_map(files=[["Palace/Book/Book.swift", ["UsesStoreTests"]]]), 3, NOW, "holds no files or no classes"),
    (_map(date="2026-12-02T13:06:00+00:00"), 3, NOW, "in the future"),
    ({k: v for k, v in _map().items() if k != "suite_passed"}, 3, NOW, "did not pass"),
    (_map(commit="b" * 12), 3, NOW, "names no commit"),
    (_map(date="last night"), 3, NOW, "unreadable date"),
    (_map(date="2026-12-02T07:00:00"), 3, NOW, "no time zone"),
    (_map(), 3, NOW + dt.timedelta(hours=72, minutes=1, seconds=-5 * 3600), "hours old"),
    (_map(date="2026-12-02T14:00:00+00:00"), 3, NOW, "in the future"),
    (_map(), None, NOW, "unknown number of commits"),
    (_map(), -1, NOW, "unknown number of commits"),
    (_map(), 151, NOW, "151 commits behind"),
])
def test_impact_EachCoverageMapGuard_FailsClosed(tree, coverage, behind, now, fragment):
    changes = imp.classify(["Palace/Book/Book.swift"], project_diff=None, repo=tree, relevant=set())
    doc = imp.propose("impact", changes, repo=tree, coverage=coverage, map_behind=behind, now=now)
    assert doc["mode"] == "full"
    assert len(doc["reasons"]) == 1 and fragment in doc["reasons"][0], doc["reasons"]


@pytest.mark.parametrize("age_hours, behind", [(72, 3), (0, 150), (-0.5, 0), (-0.9, 0)])
def test_impact_AMapAtEachLimit_IsUsed(tree, age_hours, behind):
    now = dt.datetime(2026, 12, 2, 7, 0, tzinfo=dt.timezone.utc) + dt.timedelta(hours=age_hours)
    assert _impact(tree, ["Palace/Book/Book.swift"], behind=behind, now=now)["mode"] == "selected"


def test_cli_impact_UsesTheMapFileAndItsDistance(tmp_path):
    changed = tmp_path / "changed.txt"
    changed.write_text("Palace/Accounts/Library/AccountsManager.swift\n")
    cov = tmp_path / "map.json"
    date = dt.datetime.now(dt.timezone.utc).replace(microsecond=0).isoformat()
    cov.write_text(json.dumps(_map(date=date, files={"Palace/Accounts/Library/AccountsManager.swift": ["SomeTests"]})))

    def run(*extra):
        out = tmp_path / "p.json"
        r = subprocess.run([sys.executable, str(SCRIPT), "propose", "--stage", "impact", "--changed", str(changed),
                            "--out", str(out), *extra], capture_output=True, text=True)
        assert r.returncode == 0, r.stdout + r.stderr
        return json.loads(out.read_text())

    selected = run("--coverage-map", str(cov), "--map-behind", "4")
    assert selected["mode"] == "selected"
    assert selected["classes"]["PalaceTests/SomeTests"] == "ran code in Palace/Accounts/Library/AccountsManager.swift"
    assert run("--coverage-map", str(cov))["mode"] == "full"                         # distance unknown
    assert run("--coverage-map", str(tmp_path / "absent.json"), "--map-behind", "4")["mode"] == "full"


def test_impact_APackageChangeBesideAnAppChange_KeepsThePackageLeg(tree):
    doc = _impact(tree, ["Palace/Catalog/CatalogStore.swift",
                         "Palace/Packages/PalaceLogging/Sources/PalaceLogging/L.swift"])
    assert doc["mode"] == "selected"
    assert "packages" in doc["extras"]


def test_read_coverage_map_MalformedOrMissingIsNone(tmp_path):
    bad = tmp_path / "bad.json"
    bad.write_text("{not json")
    assert imp.read_coverage_map(str(bad)) is None
    assert imp.read_coverage_map(str(tmp_path / "absent.json")) is None
    assert imp.read_coverage_map(None) is None
