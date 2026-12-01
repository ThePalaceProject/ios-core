"""The `not`, `guard` and `stmt` operators fire on the Swift shapes reviewers
had to mutate by hand, and stay off strings, comments, declarations, block
openers and multi-line expressions.
"""
import importlib.util
import os
import sys

import pytest

HERE = os.path.dirname(os.path.abspath(__file__))
SPEC = importlib.util.spec_from_file_location(
    "palace_mutate", os.path.join(HERE, "..", "palace_mutate.py"))
pm = importlib.util.module_from_spec(SPEC)
sys.modules["palace_mutate"] = pm
SPEC.loader.exec_module(pm)


def _ops(source: str, op: str):
    return [m for m in pm.discover_mutations(source) if m.op == op]


def _applied(tmp_path, source: str, mutation) -> str:
    path = tmp_path / "Subject.swift"
    path.write_text(source)
    pm.apply_mutation(str(path), mutation)
    return path.read_text()


# --- not -------------------------------------------------------------------

def test_not_removes_a_prefix_not(tmp_path):
    src = "        if !isExpired(fetched) { return }\n"
    [m] = _ops(src, "not")
    assert _applied(tmp_path, src, m) == "        if isExpired(fetched) { return }\n"


@pytest.mark.parametrize("src", [
    "    if a != b { go() }\n",
    "    let z = value!\n",
    "    let z = try! load()\n",
    "    let z = x as! String\n",
    "    let z = handler!()\n",
    "    let s = \"!bang\"\n",
    "    // if !x { }\n",
    "    /* !x */ go()\n",
])
def test_not_skips_near_misses(src):
    assert _ops(src, "not") == []


# --- guard -----------------------------------------------------------------

def test_guard_negates_a_single_line_condition(tmp_path):
    src = "        guard isUsable(fetched) else {\n            return nil\n        }\n"
    [m] = _ops(src, "guard")
    assert _applied(tmp_path, src, m).splitlines()[0] == \
        "        guard !(isUsable(fetched)) else {"


@pytest.mark.parametrize("src", [
    "    guard let x = y else { return }\n",
    "    guard case .a = k else { return }\n",
    "    guard a, b else { return }\n",
    "    guard a,\n          b else { return }\n",
    "    // guard a else { return }\n",
    "    guard !items.isEmpty else { return }\n",
])
def test_guard_skips_bindings_and_multiple_clauses(src):
    assert _ops(src, "guard") == []


def test_guard_keeps_commas_nested_in_a_call(tmp_path):
    src = "    guard f(a, b) else { return }\n"
    [m] = _ops(src, "guard")
    assert "guard !(f(a, b)) else" in _applied(tmp_path, src, m)


# --- stmt ------------------------------------------------------------------

STMT_SOURCE = """\
func load() {
    request.cachePolicy = cachePolicy
    dismisser.dismissWhenSettled()
    completion?()
    switch k {
    case .a:
        doIt()
    default:
        break
    }
}
"""


def test_stmt_deletes_calls_and_assignments():
    found = {m.original for m in _ops(STMT_SOURCE, "stmt")}
    assert found == {"request.cachePolicy = cachePolicy",
                     "dismisser.dismissWhenSettled()", "completion?()", "doIt()"}


def test_stmt_replaces_the_statement_with_an_empty_tuple(tmp_path):
    [m] = [m for m in _ops(STMT_SOURCE, "stmt") if m.original.startswith("request")]
    got = _applied(tmp_path, STMT_SOURCE, m)
    assert got.splitlines()[1] == "    ()"
    assert got.replace("    ()\n", "    request.cachePolicy = cachePolicy\n", 1) == STMT_SOURCE


@pytest.mark.parametrize("src", [
    "func f() {\n    let x = make()\n    go(x)\n}\n",
    "func f() -> Int {\n    return compute()\n}\n",
    "func f() {\n    defer { cleanup() }\n}\n",
    "func f() {\n    queue.async { work = 1 }\n}\n",
    "func f() {\n    throw makeError()\n}\n",
    "func f() {\n    let s = \"a = b()\"\n}\n",
    "func f() {\n    // a = b()\n}\n",
    "func f() {\n    foo(a,\n        b)\n}\n",
    "func f() {\n    value = base\n        .chained()\n}\n",
    "func f() {\n    let total = a +\n        compute()\n}\n",
    "func f() {\n    flag = a &&\n        b\n}\n",
    "var body: some View {\n    VStack {\n        Text(\"x\")\n    }\n}\n",
    "let v = items.map {\n    $0.name()\n}\n",
    "init(a: Int,\n     b: Int) {\n    self.a = a\n}\n",
    "init(a: Int) {\n    super.init(a: a)\n}\n",
    "init(\n    now: @escaping () -> Date = { Date() }\n) {\n    self.now = now\n}\n",
    "init(\n    make: () -> Int = {\n        build()\n    }\n) {\n    self.make = make\n}\n",
    "init(w: () -> Void = { x in\n    go(x)\n}) {\n    self.w = w\n}\n",
    "init(a: Int?) {\n    if let a {\n        self.a = a\n    } else {\n        self.a = 0\n    }\n}\n",
    "func f() {\n    Log.info(#file, \"x\")\n}\n",
])
def test_stmt_skips_declarations_openers_and_continuations(src):
    found = [m.original for m in _ops(src, "stmt") if m.original != "go(x)"]
    assert found == []


def test_stmt_deletes_the_body_of_a_void_closure_but_not_its_opener():
    src = "func f() {\n    queue.async {\n        work = 1\n    }\n}\n"
    assert [m.original for m in _ops(src, "stmt")] == ["work = 1"]


def test_stmt_deletes_an_assignment_in_a_closure_inside_an_init():
    src = "init() {\n    self.a = 1\n    observe { [weak self] _ in\n        self?.b = 2\n    }\n}\n"
    assert [m.original for m in _ops(src, "stmt")] == ["self?.b = 2"]


def test_stmt_still_deletes_a_call_inside_an_init():
    src = "init(a: Int) {\n    self.a = a\n    setUp()\n}\n"
    assert [m.original for m in _ops(src, "stmt")] == ["setUp()"]


def test_new_decision_ops_gate_critical_paths_but_stmt_does_not():
    assert {"not", "guard"} <= pm.CONSEQUENTIAL_OPS
    assert "stmt" not in pm.CONSEQUENTIAL_OPS


# --- code_mask -------------------------------------------------------------

def test_code_mask_covers_multiline_strings_and_nested_comments():
    src = 'a\n"""\n!x\n"""\n/* /* !y */ */ !z\n'
    mask = pm.code_mask(src)
    assert [i for i, c in enumerate(src) if c == "!" and mask[i]] == [src.index("!z")]


# --- review follow-ups -----------------------------------------------------

@pytest.mark.parametrize("src", [
    "func f() {\n    if !TPPProcessInfo.isRunningTests { go() }\n}\n",
    "func f() {\n    guard !isRunningUnderXCTest else { return }\n}\n",
    "func f() {\n    if !Self._isRunningUnderXCTest { go() }\n}\n",
])
def test_test_detection_guards_yield_no_mutants(src):
    assert pm.discover_mutations(src) == []


@pytest.mark.parametrize("src", [
    "func f() -> Int {\n    if a { return 1 }\n    fatalError(\"no\")\n}\n",
    "func f() {\n    preconditionFailure(\"no\")\n}\n",
    "func f() {\n    assertionFailure(\"no\")\n}\n",
    "func f() {\n    let title: String\n    if a {\n        title = x\n    } else {\n        title = y\n    }\n    use(title)\n}\n",
    "func f() {\n    let details: Details\n    do {\n        details = try load()\n    } catch {\n        return\n    }\n}\n",
    "func f() -> [Int] {\n    return items.lazy.compactMap { entry in\n        score(entry)\n    }\n}\n",
    "func f() -> Bool {\n    return items.allMatch { (a, b) in\n        same(a, b)\n    }\n}\n",
    "func f() {\n    _ = p.withMemoryRebound(to: T.self, capacity: 1) {\n        task_info(port, $0, &count)\n    }\n}\n",
])
def test_stmt_skips_never_returning_deferred_let_and_value_closures(src):
    found = [m.original for m in _ops(src, "stmt") if m.original not in ("use(title)",)]
    assert found == []


def test_stmt_still_deletes_an_assignment_in_a_parameter_closure():
    src = "func f() {\n    observe { [weak self] _ in\n        self?.b = 2\n    }\n}\n"
    assert [m.original for m in _ops(src, "stmt")] == ["self?.b = 2"]


def test_guard_span_includes_a_string_literal(tmp_path):
    src = '    guard s == "x" else { return }\n'
    [m] = _ops(src, "guard")
    assert 'guard !(s == "x") else' in _applied(tmp_path, src, m)


@pytest.mark.parametrize("src, expected", [
    ("func f() {\n    items.forEach { item in\n        process(item)\n    }\n}\n", ["process(item)"]),
    ("func f() {\n    c = p.sink { [weak self] _ in\n        self?.x()\n    }\n}\n", ["self?.x()"]),
    ("func f() {\n    Task { @MainActor in\n        refresh()\n    }\n}\n", ["refresh()"]),
])
def test_stmt_deletes_the_body_of_a_void_parameter_closure(src, expected):
    assert [m.original for m in _ops(src, "stmt")] == expected


@pytest.mark.parametrize("src", [
    "func f() -> [Int] {\n    return xs.map { x in\n        transform(x)\n    }\n}\n",
    "func f() {\n    let ys = xs.map { x in\n        f(x)\n    }\n}\n",
    "func f() {\n    let g = { (x: Int) -> Int in\n        h(x)\n    }\n}\n",
    "func f() {\n    let g: (Int) -> Int = { x in\n        h(x)\n    }\n}\n",
    "func f() {\n    p.onValue {\n        self.total = $0\n    }\n}\n",
])
def test_stmt_skips_the_value_of_a_value_closure(src):
    assert _ops(src, "stmt") == []


@pytest.mark.parametrize("src, expected", [
    ("func f() {\n    if let url = a,\n       let b = c {\n        setURL(url, forLicense: .privacyPolicy)\n    }\n}\n",
     ["setURL(url, forLicense: .privacyPolicy)"]),
    ("func f() {\n    let retry = UIAlertAction(title: t, style: .default) { _ in\n        retryAction()\n    }\n}\n",
     ["retryAction()"]),
    ("var show: (UIViewController) -> Void = { alert in\n    safelyPresent(alert)\n}\n",
     ["safelyPresent(alert)"]),
])
def test_stmt_deletes_the_body_of_a_void_closure_bound_to_a_name(src, expected):
    assert [m.original for m in _ops(src, "stmt")] == expected


@pytest.mark.parametrize("src", [
    "func f() -> [Int] {\n    return xs.map { x in\n        f(x)\n    }\n}\n",
    "func f() -> Int {\n    autoreleasepool {\n        work()\n    }\n}\n",
])
def test_stmt_still_skips_value_closures(src):
    assert _ops(src, "stmt") == []
