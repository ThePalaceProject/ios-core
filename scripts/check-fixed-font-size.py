#!/usr/bin/env python3
"""Block new accessibility regressions in app code under Palace/.

Three rules on added lines, and one on removed lines:

fixed font size: a font built with a point size (`.system(size:)`,
  `UIFont(name:size:)`, `UIFont.systemFont(ofSize:)` and its bold, italic and
  monospaced variants, `UIFont(descriptor:size:)`, `withSize(_:)`,
  `Font.custom(_:fixedSize:)`) does not grow with the patron's text-size
  setting. Use a text style (`.font(.body)`,
  `UIFont.preferredFont(forTextStyle:)`) or scale the font
  (`UIFontMetrics.default.scaledFont(for:)` on the same line).
screen title: VoiceOver announces a screen by its navigation title. A new
  SwiftUI view that owns a NavigationStack/NavigationView, or that some
  `.navigationDestination` or `NavigationLink(destination:)` in Palace/ pushes,
  must set a non-empty `.navigationTitle` / `.navigationBarTitle` (or a
  principal toolbar item, or hide the navigation bar), in its own body, in a
  view it shows (sheets and covers excluded), or on the push site. A new
  direct subclass of UIViewController, UITableViewController or
  UICollectionViewController must set `title` or `navigationItem.title`/
  `titleView` in the class, or the code that creates it must. A view that no
  navigation pushes, or that sits inside a pushed view, is a child component
  and is not checked; a child view controller (`addChild`) needs the escape.
reduce motion: a new `withAnimation`, `.animation(...)` (other than `nil` or
  `.none`), `UIView.animate(...)`, `animateKeyframes(...)` or
  `transition(with:...)` must sit in a type that reads Reduce Motion:
  `@Environment(\\.accessibilityReduceMotion)`,
  `UIAccessibility.isReduceMotionEnabled`, the app's `reducedMotion`
  preference, or a helper that takes a `reduceMotion` value such as
  `PalaceMotion.resolved(_:reduceMotion:)`. The
  type is the outermost type around the call, with its extensions in the same
  file. `.accessibleAnimation(_:value:)` and `withAccessibleAnimation` already
  check the setting and are not matched.
removed accessibility: a diff that deletes `.accessibilityLabel`,
  `.accessibilityHint` or `.accessibilityIdentifier` (or the UIKit property)
  must set the same kind again in that file, or move the same value to another
  file in the diff. An added `.accessibilityHidden(true)` in the file covers
  every removed label and hint there, and an added
  `// a11y-check: removed-label: <reason>` covers every removal in its file.
  The finding names the line in the base version.

  check-fixed-font-size.py               # list every finding in the tree (exit 0)
  check-fixed-font-size.py --diff FILE   # fail on lines a unified diff adds
  check-fixed-font-size.py --base REF    # fail on lines changed since merge-base with REF

The findings already in the tree are the baseline: only diff and base modes
fail, and only on added lines (for a screen, the line that declares the type).
A case that must stay takes an escape comment with a reason on the same line or
in the comment and attribute lines directly above it:
`// fixed-font-size: <reason>` (only the line directly above counts for this
one), `// a11y-check: screen-title: <reason>`, or
`// a11y-check: reduce-motion: <reason>`.

Limits: the font patterns match one line, so a call split with `size:` on the
next line is not seen. The screen-title rule reads Swift only and does not
follow a view pushed by a UIHostingController. One Reduce Motion read anywhere
in a type covers every animation in it. Editing a line that holds a baseline
case (a declaration or an animation) reports that case again. Diff mode reads the working-tree
file, so after a partial stage the line numbers can differ from the staged text.

Exit codes: 0 clean, 1 findings (diff and base modes), 2 input error.
"""

from __future__ import annotations

import argparse
import bisect
import re
import subprocess
import sys
from pathlib import Path

ROOT_DIR = "Palace"
EXTENSIONS = {".swift", ".m", ".mm", ".h"}
# Swift package test targets live under Palace/Packages/<Name>/Tests/.
EXCLUDED_PARTS = {"Tests", "Preview Content"}

_VARIANT = r"(?:bold|italic|monospaced|monospacedDigit)?"
PATTERNS = [
    (re.compile(r"\.system\(\s*size\s*:"), ".system(size:)"),
    (re.compile(r"\bfixedSize\s*:"), "Font.custom(_:fixedSize:)"),
    (re.compile(r"\bUIFont\(\s*name\s*:.*\bsize\s*:"), "UIFont(name:size:)"),
    (re.compile(rf"\b{_VARIANT}[sS]ystemFont\(\s*ofSize\s*:"), "UIFont.systemFont(ofSize:)"),
    (re.compile(rf"\b{_VARIANT}[sS]ystemFontOfSize\s*:"), "[UIFont systemFontOfSize:]"),
    (re.compile(r"\bfontWithName\s*:.*\bsize\s*:"), "[UIFont fontWithName:size:]"),
    (re.compile(r"\bUIFont\(\s*descriptor\s*:.*\bsize\s*:"), "UIFont(descriptor:size:)"),
    (re.compile(r"\bfontWithDescriptor\s*:.*\bsize\s*:"), "[UIFont fontWithDescriptor:size:]"),
    (re.compile(r"\.withSize\(\s*\d"), "withSize(_:) with a literal size"),
]
# A fixed size wrapped in UIFontMetrics on the same line scales with the setting.
SCALED = re.compile(r"\bUIFontMetrics\b|\bscaledFont\s*\(")
ESCAPE = re.compile(r"//\s*fixed-font-size\s*:\s*\S")
STRING = re.compile(r'"(?:[^"\\\n]|\\.)*"')

RULE_ESCAPE = {
    "screen-title": re.compile(r"//\s*a11y-check\s*:\s*screen-title\s*:\s*\S"),
    "reduce-motion": re.compile(r"//\s*a11y-check\s*:\s*reduce-motion\s*:\s*\S"),
}

# --- screen title ---------------------------------------------------------
DECL = re.compile(r"\b(struct|class|enum|extension|actor)\s+([A-Za-z_][\w.]*)([^{;]*)\{")
NOT_A_NAME = {"func", "var", "let", "subscript", "init", "deinit", "case", "override"}
VC_BASES = {"UIViewController", "UITableViewController", "UICollectionViewController"}
VIEW_CONFORMANCE = re.compile(r"(?:(?<![\w.])|(?<=SwiftUI\.))View\b")
OWNS_STACK = re.compile(r"\bNavigation(?:Stack|View)\s*[({]")
SWIFTUI_TITLE = re.compile(
    r"\.navigation(?:Bar)?Title\s*\((?!\s*\"\"\s*[,)])"
    r"|ToolbarItem(?:Group)?\s*\(\s*placement\s*:\s*\.principal"
    r"|\.navigationBarHidden\s*\(\s*true"
    r"|\.toolbar(?:Visibility)?\s*\(\s*\.hidden\s*,\s*for\s*:\s*\.navigationBar")
VC_TITLE = re.compile(
    r"\bself\s*\.\s*title\s*=[^=]|(?<![\w.])(?<!let )(?<!var )title\s*=[^=]"
    r"|\bnavigationItem\s*\.\s*title(?:View)?\b|\boverride\s+var\s+title\b"
    r"|\bsetNavigationBarHidden\s*\(\s*true|\bisNavigationBarHidden\s*=\s*true")
PRESENTS = re.compile(r"\.(?:sheet|fullScreenCover|popover)\s*\(")
DEST_START = re.compile(r"\.navigationDestination\s*\(|\bNavigationLink\s*[({]")
VIEW_CALL = re.compile(r"(?<![\w.])([A-Z]\w*)\s*[({]")
BARE_IDENT = re.compile(r"\s*(?:self\s*\.\s*)?([a-z_]\w*)\s*(\(|$|[,)])")

# --- reduce motion ----------------------------------------------------------
MOTION_SWIFT = [
    (re.compile(r"(?<![\w.])withAnimation\s*[({]"), "withAnimation"),
    (re.compile(r"\.animation\s*\(\s*(?!nil\b|\.none\b|\))"), ".animation(_:)"),
    (re.compile(r"\bUIView\s*\.\s*animate(?:Keyframes)?\s*\("), "UIView.animate"),
    (re.compile(r"(?<!UIView\.)\banimateKeyframes\s*\("), "animateKeyframes"),
    (re.compile(r"\btransition\s*\(\s*with\s*:"), "UIView.transition(with:)"),
]
MOTION_OBJC = [
    (re.compile(r"\[\s*UIView\s+(?:animateWithDuration|animateKeyframesWithDuration"
                r"|transitionWithView|transitionFromView)\b"), "[UIView animate...]"),
]
MOTION_GUARD = re.compile(
    r"\baccessibilityReduceMotion\b|\bisReduceMotionEnabled\b"
    r"|\bUIAccessibilityIsReduceMotionEnabled\b|\breduced?Motion\b")


def code_part(line: str) -> str:
    """The line with string contents blanked and any trailing // comment removed."""
    stripped = STRING.sub('""', line)
    cut = stripped.find("//")
    return stripped if cut == -1 else stripped[:cut]


def scan_lines(rel: str, lines: list[str], only: set[int] | None = None) -> list[str]:
    findings = []
    for idx, line in enumerate(lines, 1):
        if only is not None and idx not in only:
            continue
        code = code_part(line)
        if code.lstrip().startswith("*") or SCALED.search(code):
            continue
        prev = lines[idx - 2] if idx > 1 else ""
        if ESCAPE.search(line) or (ESCAPE.search(prev) and not code_part(prev).strip()):
            continue
        for rx, label in PATTERNS:
            if rx.search(code):
                findings.append(f"{rel}:{idx}: fixed font size: {label}")
                break
    return findings


def blank(text: str) -> str:
    """Same-length text with comments replaced by spaces and string literal
    contents (interpolations included) by underscores, newlines kept, so
    offsets and line numbers still line up and `""` stays distinct."""
    out = list(text)
    n = len(text)

    def wipe(a: int, b: int, fill: str = " ") -> None:
        for k in range(a, min(b, n)):
            if out[k] != "\n":
                out[k] = fill

    def string_end(i: int) -> int:
        """Index just past the string literal whose opening quote(s) start at i."""
        multi = text.startswith('"""', i)
        hashes = 0  # raw string #"..."#: only \#( interpolates
        while i - hashes > 0 and text[i - hashes - 1] == "#":
            hashes += 1
        close = ('"""' if multi else '"') + "#" * hashes
        j = i + (3 if multi else 1)
        while j < n:
            if hashes and text.startswith(close, j):
                return j + len(close)
            if hashes and not text.startswith("\\" + "#" * hashes, j):
                if text[j] == "\n" and not multi:
                    return j + 1
                j += 1
                continue
            if text.startswith("\\" + "#" * hashes + "(", j):
                depth, j = 1, j + 2 + hashes
                while j < n and depth:
                    if text[j] == '"':
                        j = string_end(j)
                        continue
                    depth += {"(": 1, ")": -1}.get(text[j], 0)
                    j += 1
            elif text[j] == "\\":
                j += 2
            elif multi and text.startswith('"""', j):
                return j + 3
            elif not multi and text[j] in '"\n':
                return j + 1
            else:
                j += 1
        return n

    i = 0
    while i < n:
        if text.startswith("//", i):
            j = text.find("\n", i)
            j = n if j == -1 else j
            wipe(i, j)
            i = j
        elif text.startswith("/*", i):
            depth, j = 1, i + 2
            while j < n and depth:
                if text.startswith("/*", j):
                    depth, j = depth + 1, j + 2
                elif text.startswith("*/", j):
                    depth, j = depth - 1, j + 2
                else:
                    j += 1
            wipe(i, j)
            i = j
        elif text[i] == '"':
            q = 3 if text.startswith('"""', i) else 1
            j = string_end(i)
            close = q if text[j - q:j] == '"' * q else 0
            wipe(i + q, j - close, "_")
            i = j
        else:
            i += 1
    return "".join(out)


class Source:
    """One file, blanked, with its brace pairs and type declarations."""

    def __init__(self, rel: str, text: str):
        self.rel = rel
        self.lines = text.splitlines()
        self.code = blank(text)
        self.starts = [0] + [m.end() for m in re.finditer("\n", text)]
        self.match: dict[int, int] = {}
        stack: dict[str, list[int]] = {"{": [], "(": []}
        pairs = {"}": "{", ")": "("}
        for i, ch in enumerate(self.code):
            if ch in stack:
                stack[ch].append(i)
            elif ch in pairs and stack[pairs[ch]]:
                self.match[stack[pairs[ch]].pop()] = i
        self.decls = []  # (kind, name, inherits, start, end, line)
        for m in DECL.finditer(self.code):
            name = m.group(2)
            if name in NOT_A_NAME:
                continue
            brace = m.end() - 1
            end = self.match.get(brace, len(self.code))
            self.decls.append((m.group(1), name, m.group(3), m.start(), end,
                               self.line_of(m.start())))

    def line_of(self, offset: int) -> int:
        return bisect.bisect_right(self.starts, offset)

    def outermost(self, offset: int):
        hits = [d for d in self.decls if d[3] <= offset <= d[4]]
        return min(hits, key=lambda d: d[3]) if hits else None

    def type_text(self, name: str, own_screen: bool = False) -> str:
        """Every declaration and extension of `name` in this file. With
        `own_screen`, the content of sheets, covers and popovers (other
        screens it presents) is left out."""
        code = self.own_screen_code() if own_screen else self.code
        base = name.split(".")[-1]
        return "\n".join(code[d[3]:d[4]] for d in self.decls
                         if d[1] == name or d[1].split(".")[-1] == base)

    def own_screen_code(self) -> str:
        if not hasattr(self, "_own"):
            out = list(self.code)
            for m in PRESENTS.finditer(self.code):
                for k in range(m.end() - 1, min(self.call_end(m.end() - 1) + 1, len(out))):
                    if out[k] != "\n":
                        out[k] = " "
            self._own = "".join(out)
        return self._own

    def escaped(self, line_no: int, rule: str) -> bool:
        rx = RULE_ESCAPE[rule]
        if rx.search(self.lines[line_no - 1]):
            return True
        k = line_no - 2
        while k >= 0:
            s = self.lines[k].strip()
            if not (s.startswith(("//", "/*", "*", "@"))):
                return False
            if rx.search(s):
                return True
            k -= 1
        return False

    def call_end(self, i: int) -> int:
        """End of a call or trailing closure that opens at the first ( or { at/after i."""
        while i < len(self.code) and self.code[i] not in "({":
            i += 1
        if i >= len(self.code):
            return i
        end = self.match.get(i, len(self.code) - 1)
        j = end + 1
        while j < len(self.code) and self.code[j] in " \t":
            j += 1
        if self.code[end] == ")" and j < len(self.code) and self.code[j] == "{":
            end = self.match.get(j, end)
        return end

    def chain_end(self, i: int) -> int:
        """End of the modifier chain that starts after offset i (`.a(...).b {...}`)."""
        n = len(self.code)
        while True:
            j = i + 1
            while j < n and self.code[j].isspace():
                j += 1
            if j >= n or self.code[j] != ".":
                return i
            m = re.match(r"\.\s*\w+", self.code[j:])
            if not m:
                return i
            k = j + m.end()
            while k < n and self.code[k] in " \t":
                k += 1
            i = self.call_end(k) if k < n and self.code[k] in "({" else k - 1


def destination_regions(src: Source) -> list[tuple[int, int]]:
    """Spans of code that a navigation push renders as the destination screen."""
    regions = []
    for m in DEST_START.finditer(src.code):
        open_at = m.end() - 1
        close = src.match.get(open_at, len(src.code) - 1)
        if m.group(0).startswith(".navigationDestination"):
            regions.append((open_at, src.call_end(open_at)))
        elif src.code[open_at] == "{":  # NavigationLink { destination } label: { ... }
            regions.append((open_at, close))
        else:
            arg = re.search(r"\bdestination\s*:", src.code[open_at:close])
            if not arg:  # NavigationLink("Title") { destination }
                after = re.match(r"\s*\{", src.code[close + 1:])
                # With a labeled argument (value:) the closure is the label.
                if after and not re.search(r"\b\w+\s*:", src.code[open_at + 1:close]):
                    brace = close + after.end()
                    regions.append((brace, src.match.get(brace, brace)))
                continue
            a = open_at + arg.end()
            depth, b = 0, a
            while b < close:
                ch = src.code[b]
                if ch in "([{":
                    depth += 1
                elif ch in ")]}":
                    depth -= 1
                elif ch == "," and depth == 0:
                    break
                b += 1
            regions.append((a, b))
            ident = BARE_IDENT.match(src.code[a:b])
            if ident:  # destination: someView / makeView(...) -> that member's body
                member = re.search(rf"\b(?:var|func)\s+{ident.group(1)}\b[^{{]*\{{", src.code)
                if member:
                    regions.append((member.end() - 1, src.match.get(member.end() - 1, b)))
    return regions


class Navigation:
    """Which SwiftUI views Palace/ pushes, and whether a push site titles them."""

    def __init__(self, sources: list[Source]):
        self.pushed: set[str] = set()
        self.titled_at_site: set[str] = set()
        # A title set anywhere inside a screen's content titles the screen, so a
        # view whose own body titles itself also titles any view that wraps it.
        self.self_titled: set[str] = set()
        views: dict[str, str] = {}
        for src in sources:
            for kind, name, inherits, *_ in src.decls:
                if kind == "struct" and VIEW_CONFORMANCE.search(inherits):
                    views[name] = views.get(name, "") + src.type_text(name, own_screen=True)
        calls = {name: {m.group(1) for m in VIEW_CALL.finditer(text)} for name, text in views.items()}
        self.self_titled = {name for name, text in views.items() if SWIFTUI_TITLE.search(text)}
        grew = True
        while grew:  # a view that shows a titled view, at any depth, is titled
            more = {name for name, called in calls.items()
                    if name not in self.self_titled and called & self.self_titled}
            self.self_titled |= more
            grew = bool(more)
        for src in sources:
            for a, b in destination_regions(src):
                # Only the outermost views in a destination are the screen; views
                # nested inside them (a VStack's rows) are its children.
                covered = -1
                for m in VIEW_CALL.finditer(src.code, a, b + 1):
                    if m.start() <= covered:
                        continue
                    covered = src.chain_end(src.call_end(m.end() - 1))
                    self.pushed.add(m.group(1))
                    if SWIFTUI_TITLE.search(src.code[m.start():covered + 1]):
                        self.titled_at_site.add(m.group(1))


class Construction:
    """Whether code that creates a view controller sets its title."""

    def __init__(self, sources: list[Source]):
        self.sources = sources
        self.cache: dict[str, bool] = {}

    def sets_title(self, name: str) -> bool:
        if name not in self.cache:
            rx = re.compile(rf"\b(\w+)\s*=\s*{re.escape(name)}\s*\(")
            hit = False
            for src in self.sources:
                for m in rx.finditer(src.code):
                    var = re.escape(m.group(1))
                    if re.search(rf"\b{var}\s*\.\s*(?:title\s*=[^=]|navigationItem\s*\.\s*title)",
                                 src.code[m.end():]):
                        hit = True
                        break
                if hit:
                    break
            self.cache[name] = hit
        return self.cache[name]


def owns_stack_with_content(src: Source, name: str) -> bool:
    """The view builds a navigation stack around a concrete view of its own,
    not only around content a caller passes in."""
    base = name.split(".")[-1]
    for d in src.decls:
        if d[1].split(".")[-1] != base:
            continue
        for m in OWNS_STACK.finditer(src.own_screen_code(), d[3], d[4]):
            end = src.call_end(m.end() - 1)
            if VIEW_CALL.search(src.code, m.end(), end + 1):
                return True
    return False


def scan_screen_titles(src: Source, nav: Navigation, built: Construction,
                       only: set[int] | None) -> list[str]:
    findings = []
    for kind, name, inherits, start, end, line in src.decls:
        if only is not None and line not in only:
            continue
        if kind == "extension" or src.escaped(line, "screen-title"):
            continue
        clause = re.sub(r"^\s*<[^>]*>", "", inherits)  # generic parameters
        supers = [s.strip() for s in clause.lstrip(" :").split(",")] if clause.strip() else []
        body = src.type_text(name)
        if kind == "struct" and VIEW_CONFORMANCE.search(inherits):
            body = src.type_text(name, own_screen=True)
            if not (owns_stack_with_content(src, name) or name in nav.pushed):
                continue
            if SWIFTUI_TITLE.search(body) or name in nav.titled_at_site:
                continue
            if any(m.group(1) in nav.self_titled for m in VIEW_CALL.finditer(body)):
                continue
            findings.append(f"{src.rel}:{line}: screen title: SwiftUI view {name} is shown in "
                            "a navigation stack and sets no .navigationTitle")
        elif kind == "class" and supers and re.sub(r"<.*", "", supers[0]) in VC_BASES:
            if VC_TITLE.search(body) or built.sets_title(name):
                continue
            findings.append(f"{src.rel}:{line}: screen title: view controller {name} never "
                            "sets title or navigationItem.title")
    return findings


def scan_motion(src: Source, only: set[int] | None) -> list[str]:
    objc = Path(src.rel).suffix != ".swift"
    findings = []
    for rx, label in (MOTION_OBJC if objc else MOTION_SWIFT):
        for m in rx.finditer(src.code):
            line = src.line_of(m.start())
            if only is not None and line not in only:
                continue
            if src.escaped(line, "reduce-motion"):
                continue
            outer = None if objc else src.outermost(m.start())
            scope = src.type_text(outer[1]) if outer else src.code
            if MOTION_GUARD.search(scope):
                continue
            where = f" in {outer[1]}" if outer else ""
            findings.append((line, f"{src.rel}:{line}: reduce motion: {label} with no "
                                   f"Reduce Motion check{where}"))
    return [f for _, f in sorted(set(findings))]


# --- removed accessibility --------------------------------------------------
# VoiceOver and UI tests find a control by its label, hint and identifier. The
# rule pairs each removed one with an added one of the same kind in the same
# file (a reworded label, a modifier moved within the view); a removed label or
# hint is also covered by an added `.accessibilityHidden(true)` there (the
# element no longer needs a name). Then it pairs with an added one in another file of
# the diff (a view moved or extracted) that has the same argument, or the same
# qualified name before the argument list (`Strings.Generic.timeElapsedLabel(...)`
# called with a renamed variable). What is left was deleted. Diff and base modes
# only; a deleted file is skipped.
A11Y_ATTR = re.compile(
    r"(?:\.|\b)accessibility(Label|Hint|Identifier)\s*(?:\(|=(?!=))"
    r"|\bsetAccessibility(Label|Hint|Identifier)\s*:")
A11Y_HIDDEN = re.compile(r"\.accessibilityHidden\(\s*true\s*\)|\bisAccessibilityElement\s*=\s*false\b")
A11Y_REMOVAL_ESCAPE = re.compile(r"//\s*a11y-check\s*:\s*removed-label\s*:\s*\S")
QUALIFIED_HEAD = re.compile(r"[A-Za-z_]\w*(?:\.[A-Za-z_]\w*)+")


def a11y_attrs(line: str) -> list[tuple[str, str]]:
    """(kind, normalized argument text) for each label, hint or identifier set on a
    line, plus ("hidden", "") for an element hidden from VoiceOver."""
    code = line.split("//", 1)[0] if not line.lstrip().startswith("*") else ""
    out = []
    for m in A11Y_ATTR.finditer(code):
        kind = (m.group(1) or m.group(2)).lower()
        out.append((kind, re.sub(r"\s+", "", code[m.end():])))
    out += [("hidden", "") for _ in A11Y_HIDDEN.finditer(code)]
    return out


def _head(arg: str) -> str | None:
    m = QUALIFIED_HEAD.match(arg)
    return m.group(0) if m else None


def removed_a11y_findings(diff_text: str) -> list[str]:
    removed: list[tuple[str, int, str, str, str]] = []   # (rel, old line, kind, arg, text)
    added: dict[str, list[tuple[str, str]]] = {}         # rel -> [(kind, arg)]
    escaped: set[str] = set()
    old_path = new_path = None
    old_line = new_line = 0
    for raw in diff_text.splitlines():
        if raw.startswith("--- "):
            p = raw[4:].strip()
            old_path = p[2:] if p.startswith("a/") else None
            continue
        if raw.startswith("+++ "):
            p = raw[4:].strip()
            new_path = p[2:] if p.startswith("b/") else None
            continue
        if raw.startswith("@@"):
            m = re.match(r"@@ -(\d+)(?:,\d+)? \+(\d+)", raw)
            old_line, new_line = (int(m.group(1)), int(m.group(2))) if m else (0, 0)
            continue
        if raw.startswith("-"):
            if old_path and new_path and in_scope(old_path):
                for kind, arg in a11y_attrs(raw[1:]):
                    if kind != "hidden":
                        removed.append((new_path, old_line, kind, arg, raw[1:].strip()))
            old_line += 1
        elif raw.startswith("+"):
            if new_path and in_scope(new_path):
                if A11Y_REMOVAL_ESCAPE.search(raw):
                    escaped.add(new_path)
                added.setdefault(new_path, []).extend(a11y_attrs(raw[1:]))
            new_line += 1
        elif raw.startswith(" "):
            old_line += 1
            new_line += 1
    left = []
    for rel, ln, kind, arg, text in removed:
        same = added.get(rel, [])
        hit = next((i for i, a in enumerate(same) if a[0] == kind), None)
        if hit is not None:
            same.pop(hit)
        elif kind in ("label", "hint") and any(a[0] == "hidden" for a in same):
            pass  # one hidden element needs neither its label nor its hint
        else:
            left.append((rel, ln, kind, arg, text))
    findings = []
    for rel, ln, kind, arg, text in left:
        moved = next(((r, i) for r, items in added.items() for i, a in enumerate(items)
                      if a == (kind, arg)), None)
        head = _head(arg)
        if moved is None and head:
            moved = next(((r, i) for r, items in added.items() for i, a in enumerate(items)
                          if a[0] == kind and _head(a[1]) == head), None)
        if moved is not None:
            added[moved[0]].pop(moved[1])
            continue
        if rel in escaped:
            continue
        findings.append(f"{rel}:{ln}: removed accessibility {kind}: {text[:80]} "
                        "(line number in the base version)")
    return findings


def in_scope(rel: str) -> bool:
    p = Path(rel)
    return (len(p.parts) > 1 and p.parts[0] == ROOT_DIR and p.suffix in EXTENSIONS
            and not EXCLUDED_PARTS & set(p.parts))


def read(root: Path, rel: str) -> str | None:
    try:
        return (root / rel).read_text(encoding="utf-8", errors="replace")
    except OSError:
        return None


class Tree:
    """Swift sources under Palace/, read once and only when a rule needs them."""

    def __init__(self, root: Path):
        self.root = root
        self._sources: list[Source] | None = None
        self._nav: Navigation | None = None
        self._built: Construction | None = None

    @property
    def sources(self) -> list[Source]:
        if self._sources is None:
            base = self.root / ROOT_DIR
            self._sources = []
            for path in sorted(base.rglob("*.swift")) if base.is_dir() else []:
                rel = path.relative_to(self.root).as_posix()
                text = read(self.root, rel) if in_scope(rel) else None
                if text is not None:
                    self._sources.append(Source(rel, text))
        return self._sources

    def source(self, rel: str, text: str) -> Source:
        if self._sources is not None:
            for s in self._sources:
                if s.rel == rel:
                    return s
        return Source(rel, text)

    @property
    def nav(self) -> Navigation:
        if self._nav is None:
            self._nav = Navigation(self.sources)
        return self._nav

    @property
    def built(self) -> Construction:
        if self._built is None:
            self._built = Construction(self.sources)
        return self._built


def scan_file(root: Path, rel: str, only: set[int] | None = None,
              tree: Tree | None = None) -> list[str]:
    text = read(root, rel)
    if text is None:
        return []
    findings = scan_lines(rel, text.splitlines(), only)
    tree = tree or Tree(root)
    src = tree.source(rel, text)
    if rel.endswith(".swift"):
        if any(d[0] in ("struct", "class") for d in src.decls
               if only is None or d[5] in only):
            findings += scan_screen_titles(src, tree.nav, tree.built, only)
    if not rel.endswith(".h"):
        findings += scan_motion(src, only)
    return findings


def added_lines(diff_text: str) -> dict[str, set[int]]:
    files: dict[str, set[int]] = {}
    current = None
    new_line = 0
    prev = ""
    for raw in diff_text.splitlines():
        is_header = raw.startswith("+++ ") and prev.startswith("--- ")
        prev = raw
        if is_header:
            target = raw[4:].strip()
            current = target[2:] if target.startswith("b/") else None
            if current is not None:
                files.setdefault(current, set())
            continue
        if raw.startswith("@@"):
            m = re.match(r"@@ -\d+(?:,\d+)? \+(\d+)", raw)
            new_line = int(m.group(1)) if m else 0
            continue
        if current is None or raw.startswith("--- "):
            continue
        if raw.startswith("+"):
            files[current].add(new_line)
            new_line += 1
        elif not (raw.startswith("-") or raw.startswith("\\")):
            new_line += 1
    return files


def _git(root: Path, *args: str) -> str:
    return subprocess.run(["git", *args], cwd=root, capture_output=True, text=True,
                          check=True).stdout


def _toplevel() -> str:
    r = subprocess.run(["git", "rev-parse", "--show-toplevel"], capture_output=True, text=True)
    return r.stdout.strip() if r.returncode == 0 and r.stdout.strip() else "."


def _counts(findings: list[str]) -> str:
    def n(tag: str) -> int:
        return sum(1 for f in findings if f": {tag}: " in f)
    return (f"{n('fixed font size')} fixed font size(s), {n('screen title')} untitled "
            f"screen(s), {n('reduce motion')} unguarded animation(s)")


def main(argv=None) -> int:
    ap = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    group = ap.add_mutually_exclusive_group()
    group.add_argument("--diff", help="unified diff file; check only added lines")
    group.add_argument("--base", help="git ref; check lines changed since its merge-base")
    ap.add_argument("--root", help="repository root (default: git toplevel, else cwd)")
    ap.add_argument("--quiet", action="store_true", help="print findings only")
    args = ap.parse_args(argv)
    root = Path(args.root or _toplevel()).resolve()
    tree = Tree(root)

    if not (args.diff or args.base):
        findings = []
        base = root / ROOT_DIR
        for path in sorted(base.rglob("*")) if base.is_dir() else []:
            rel = path.relative_to(root).as_posix()
            if path.is_file() and in_scope(rel):
                findings += scan_file(root, rel, tree=tree)
        for f in findings:
            print(f)
        if not args.quiet:
            print(f"check-fixed-font-size: {_counts(findings)} in the tree "
                  "(the baseline; --diff and --base fail only on added ones)")
        return 0

    untracked: list[str] = []
    if args.diff:
        try:
            diff_text = Path(args.diff).read_text(encoding="utf-8", errors="replace")
        except OSError as e:
            print(f"check-fixed-font-size: {e}", file=sys.stderr)
            return 2
    else:
        try:
            mb = _git(root, "merge-base", args.base, "HEAD").strip()
            diff_text = _git(root, "diff", "--unified=0", mb, "--", ROOT_DIR)
            untracked = _git(root, "ls-files", "--others", "--exclude-standard", "--",
                             ROOT_DIR).splitlines()
        except subprocess.CalledProcessError as e:
            print(f"check-fixed-font-size: git failed: {e.stderr.strip()}", file=sys.stderr)
            return 2

    changed: dict[str, set[int] | None] = dict(added_lines(diff_text))
    for rel in untracked:
        changed[rel] = None  # a new file not yet added to git is wholly added
    findings = []
    for rel, lines in sorted(changed.items()):
        if in_scope(rel) and (lines is None or lines):
            findings += scan_file(root, rel, lines, tree)
    # An untracked new file is wholly added; it may hold a label moved out of
    # an edited view, so the removal rule sees its lines too.
    for rel in untracked:
        text = read(root, rel) if in_scope(rel) else None
        if text:
            lines = text.splitlines()
            diff_text += (f"\n--- /dev/null\n+++ b/{rel}\n@@ -0,0 +1,{len(lines)} @@\n"
                          + "".join(f"+{line}\n" for line in lines))
    findings += removed_a11y_findings(diff_text)

    for f in findings:
        print(f)
    if findings:
        if not args.quiet:
            removed = sum(1 for f in findings if ": removed accessibility " in f)
            print(f"check-fixed-font-size: new findings: {_counts(findings)}, {removed} removed "
                  "accessibility label(s), hint(s) or identifier(s). Fixed font size: "
                  "use a text style, @ScaledMetric or UIFontMetrics, or add "
                  "`// fixed-font-size: <reason>`. Screen title: set .navigationTitle or "
                  "title. Reduce motion: use .accessibleAnimation / withAccessibleAnimation "
                  "or read accessibilityReduceMotion. Removed accessibility label, hint or "
                  "identifier: set it again on the view. Otherwise add "
                  "`// a11y-check: <screen-title|reduce-motion|removed-label>: <reason>`.")
        return 1
    if not args.quiet:
        print("check-fixed-font-size: no new fixed font sizes, untitled screens, "
              "unguarded animations or removed accessibility labels")
    return 0


if __name__ == "__main__":
    sys.exit(main())
