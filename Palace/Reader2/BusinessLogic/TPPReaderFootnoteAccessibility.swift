//
//  TPPReaderFootnoteAccessibility.swift
//  Palace
//
//  "Properly handle footnotes with VoiceOver in the iOS reader" (DAISY
//  reading-420). EPUBs mark a footnote reference with `epub:type="doc-noteref"`,
//  the note with `doc-footnote` (or `doc-endnote` / `doc-rearnote`), and the
//  return link with `doc-backlink`. These live INLINE in the spine HTML — not in
//  the Readium manifest — so they are surfaced to VoiceOver by annotating the
//  rendered DOM (see TPPEPUBViewController), not by parsing `publication`.
//
//  This type is the pure core: it classifies `epub:type` / ARIA `role` into a
//  footnote Role and composes the VoiceOver label; `annotationJavaScript()`
//  applies the same rule in the DOM.
//

import Foundation
import WebKit

enum TPPReaderFootnoteAccessibility {

  /// The footnote role a DOM element plays, derived from its `epub:type`
  /// (preferred) or ARIA `role`.
  enum Role: Equatable {
    /// An inline reference TO a note (`doc-noteref`). Activating it navigates to
    /// the note.
    case reference
    /// The note content itself (`doc-footnote` / `doc-endnote` / `doc-rearnote`).
    case note
    /// The return link back to the reference (`doc-backlink`).
    case backlink
  }

  /// Classify a footnote role from a (possibly space-separated, possibly
  /// `doc-`-prefixed) `epub:type` or ARIA `role` token list. Returns nil when no
  /// footnote-related token is present.
  ///
  /// EPUB `epub:type` and the matching DAISY ARIA `role` values share the same
  /// `doc-*` vocabulary, so one classifier serves both. Matching is
  /// case-insensitive and tolerant of the optional `doc-` prefix.
  static func role(forEPUBType epubType: String?) -> Role? {
    guard let epubType else { return nil }
    let tokens = epubType
      .lowercased()
      .split { $0 == " " || $0 == "\t" || $0 == "\n" }
      .map { $0.hasPrefix("doc-") ? String($0.dropFirst(4)) : String($0) }
    let set = Set(tokens)
    // Reference is checked first: a single element is never both a ref and a note.
    if set.contains("noteref") { return .reference }
    if set.contains("backlink") { return .backlink }
    if set.contains("footnote") || set.contains("endnote") || set.contains("rearnote") {
      return .note
    }
    return nil
  }

  /// The VoiceOver label for a footnote element.
  ///
  /// - `reference`: a marker (e.g. "3", "*", "a") yields `Footnote 3`; an empty
  ///   or whitespace-only marker yields the generic `Footnote reference`.
  ///   VoiceOver appends "link" itself because the element is an `<a>`.
  /// - `note`: `Footnote` (announced as focus reaches the note content).
  /// - `backlink`: `Back to reference`.
  static func accessibilityLabel(role: Role, marker: String?) -> String {
    switch role {
    case .reference:
      let trimmed = (marker ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
      if trimmed.isEmpty {
        return Strings.TPPBaseReaderViewController.footnoteReferenceGeneric
      }
      return String(format: Strings.TPPBaseReaderViewController.footnoteReferenceNumbered, trimmed)
    case .note:
      return Strings.TPPBaseReaderViewController.footnoteContent
    case .backlink:
      return Strings.TPPBaseReaderViewController.footnoteBacklink
    }
  }

  /// The EPUB Open Container Format namespace that `epub:type` lives in.
  /// Readium serves spine documents as `application/xhtml+xml`, so WKWebView
  /// parses them as XML and `epub:type` becomes a NAMESPACED attribute.
  static let epubOPSNamespace = "http://www.idpf.org/2007/ops"

  /// JavaScript that annotates inline footnote elements in the rendered Readium
  /// WKWebView with `aria-label`s, mirroring `accessibilityLabel(role:marker:)`.
  /// Idempotent: re-running only re-labels.
  ///
  /// Two DOM details that label nothing when wrong (exercised in a real
  /// `WKWebView` by `TPPReaderFootnoteAccessibilityDOMTests`):
  ///
  /// 1. A CSS attribute selector with no namespace component matches ONLY
  ///    attributes in no namespace, so `[epub\:type]` matches nothing in an
  ///    XML-parsed document — which is every Readium spine resource. Element
  ///    selection therefore does not filter on that attribute at all; it walks
  ///    every element and resolves the attribute per-element, where
  ///    `getAttributeNS` can ask for the OPS namespace explicitly.
  /// 2. `epub:type` and `role` are CONCATENATED into one token list, not
  ///    `||`-chained: an element carrying an unrelated `epub:type` (say
  ///    `"chapter"`) alongside `role="doc-noteref"` must still classify as a
  ///    reference.
  ///
  /// A reference that draws text with `::before` / `::after` (the DAISY test
  /// books put square brackets around the number this way) is read by
  /// VoiceOver piece by piece, and its `aria-label` is not spoken. The script
  /// re-declares each such pseudo-element's `content` with an empty
  /// alternative text (`content: "[" / ""`), so the brackets still draw and
  /// VoiceOver reads the label. A linked stylesheet can load after the script
  /// runs at the end of parsing, so this step runs again on `load`.
  ///
  /// Returns the element count it labelled (for logging / verification).
  static func annotationJavaScript() -> String {
    // Localized label templates passed into the DOM so wording stays centralized.
    let numbered = jsString(Strings.TPPBaseReaderViewController.footnoteReferenceNumbered)
    let generic = jsString(Strings.TPPBaseReaderViewController.footnoteReferenceGeneric)
    let note = jsString(Strings.TPPBaseReaderViewController.footnoteContent)
    let backlink = jsString(Strings.TPPBaseReaderViewController.footnoteBacklink)
    return """
    (function() {
      var NUMBERED = \(numbered), GENERIC = \(generic), NOTE = \(note), BACKLINK = \(backlink);
      \(roleOfJavaScript)
      var GENERATED = 'data-pp-noteref-generated';
      function generatedContentStyle() {
        var style = document.querySelector('style[' + GENERATED + '-style]');
        if (!style) {
          style = document.createElementNS('http://www.w3.org/1999/xhtml', 'style');
          style.setAttribute(GENERATED + '-style', '');
          document.documentElement.appendChild(style);
        }
        return style;
      }
      function quietGeneratedContent(ref) {
        var els = [ref].concat(Array.prototype.slice.call(ref.getElementsByTagName('*')));
        for (var e = 0; e < els.length; e++) {
          var el = els[e];
          if (el.hasAttribute(GENERATED)) continue;
          var rules = [];
          ['::before', '::after'].forEach(function(pseudo) {
            var content = getComputedStyle(el, pseudo).content;
            if (content && content !== 'none' && content !== 'normal') {
              rules.push(pseudo + ' { content: ' + content + ' / "" !important; }');
            }
          });
          if (!rules.length) continue;
          var key = String(document.querySelectorAll('[' + GENERATED + ']').length + 1);
          el.setAttribute(GENERATED, key);
          var style = generatedContentStyle();
          for (var k = 0; k < rules.length; k++) {
            style.appendChild(document.createTextNode('[' + GENERATED + '="' + key + '"]' + rules[k]));
          }
        }
      }
      var nodes = document.querySelectorAll('*');
      var n = 0, refs = [];
      for (var i = 0; i < nodes.length; i++) {
        var el = nodes[i], r = roleOf(el);
        if (!r) continue;
        var label;
        if (r === 'reference') {
          var marker = (el.textContent || '').trim();
          label = marker ? NUMBERED.replace('%@', marker) : GENERIC;
          refs.push(el);
        } else if (r === 'note') {
          label = NOTE;
        } else {
          label = BACKLINK;
        }
        el.setAttribute('aria-label', label);
        n++;
      }
      function quietAll() { for (var q = 0; q < refs.length; q++) quietGeneratedContent(refs[q]); }
      quietAll();
      if (document.readyState !== 'complete') window.addEventListener('load', quietAll);
      return n;
    })()
    """
  }

  /// JS `roleOf(el)`: the footnote role of a DOM element, mirroring
  /// `role(forEPUBType:)`. `getAttributeNS` finds the XML-parsed (namespaced)
  /// attribute; the `getAttribute` fallback covers HTML-parsed resources, where
  /// the literal attribute name is `epub:type` and `getAttributeNS` returns null.
  private static var roleOfJavaScript: String {
    """
    var OPS = \(jsString(epubOPSNamespace));
    function roleOf(el) {
      var et = el.getAttributeNS(OPS, 'type') || el.getAttribute('epub:type') || '';
      var t = (et + ' ' + (el.getAttribute('role') || '')).toLowerCase();
      if (!t.trim()) return null;
      var toks = t.split(/\\s+/).map(function(x){ return x.indexOf('doc-') === 0 ? x.slice(4) : x; });
      if (toks.indexOf('noteref') >= 0) return 'reference';
      if (toks.indexOf('backlink') >= 0) return 'backlink';
      if (toks.indexOf('footnote') >= 0 || toks.indexOf('endnote') >= 0 || toks.indexOf('rearnote') >= 0) return 'note';
      return null;
    }
    """
  }

  /// The annotation as a user script, added to every Readium spread web view
  /// through `EPUBNavigatorDelegate.navigator(_:setupUserScripts:)`.
  ///
  /// Readium builds a new web view whenever it reloads its spreads: when
  /// VoiceOver turns on (it forces scroll mode), when a layout setting such as
  /// spread or scroll changes, and when the WebContent process restarts. The
  /// chapter address does not change, so a chapter-change callback never
  /// labels the new document, and VoiceOver reads a footnote reference as a
  /// plain link. A user script runs in each document as it loads.
  static func userScript() -> WKUserScript {
    WKUserScript(source: annotationJavaScript(), injectionTime: .atDocumentEnd, forMainFrameOnly: false)
  }

  /// JavaScript that moves focus, and so VoiceOver focus, to the element a
  /// followed in-page link points at. Readium scrolls to the target but leaves
  /// VoiceOver on the link, so the next swipe reads on past the reference.
  ///
  /// For a note (`doc-footnote` / `doc-endnote` / `doc-rearnote`) it focuses a
  /// visually hidden "Footnote" label inserted as the note's first child, so
  /// VoiceOver announces the note on arrival and the next swipe reads its
  /// content. The label is removed when it loses focus, so it stays out of
  /// Readium's first-visible-element and selection text afterwards. Any other
  /// target is focused itself. `preventScroll` keeps the position Readium
  /// scrolled to.
  ///
  /// Returns `"note"`, `"target"`, or null when no element has the id.
  static func focusTargetJavaScript(elementID: String) -> String {
    let note = jsString(Strings.TPPBaseReaderViewController.footnoteContent)
    return """
    (function() {
      var ID = \(jsString(elementID)), NOTE = \(note);
      var XHTML = 'http://www.w3.org/1999/xhtml';
      \(roleOfJavaScript)
      var target = document.getElementById(ID);
      if (!target) return null;
      var kind = 'target', el = target;
      if (roleOf(target) === 'note') {
        kind = 'note';
        var label = null;
        for (var c = target.firstElementChild; c; c = c.nextElementSibling) {
          if (c.hasAttribute('data-pp-footnote-label')) { label = c; break; }
        }
        if (!label) {
          label = document.createElementNS(XHTML, 'span');
          label.setAttribute('data-pp-footnote-label', '');
          label.setAttribute('style', 'position:absolute;width:1px;height:1px;margin:-1px;padding:0;border:0;overflow:hidden;clip:rect(0,0,0,0);white-space:nowrap;');
          label.textContent = NOTE;
          label.addEventListener('blur', function() {
            if (label.parentNode) label.parentNode.removeChild(label);
          });
          target.insertBefore(label, target.firstChild);
        }
        el = label;
      }
      var natively = (el.localName === 'a' && el.hasAttribute('href'));
      if (!natively && !el.hasAttribute('tabindex')) el.setAttribute('tabindex', '-1');
      el.focus({ preventScroll: true });
      return kind;
    })()
    """
  }

  /// Decides which element, if any, gets focus after a navigator jump.
  ///
  /// Readium reports the link a patron follows (`shouldNavigateToLink`) and
  /// then the jump it makes (`didJumpTo`). Table-of-contents jumps and the
  /// reading-position restore report a jump with no followed link, so only a
  /// jump that lands on the fragment of the link just followed, with VoiceOver
  /// on, moves focus.
  struct LinkFocus: Equatable {
    private var pendingFragment: String?
    private var focusedJumpDocument: String?

    mutating func linkActivated(href: String, voiceOverRunning: Bool) {
      pendingFragment = nil
      focusedJumpDocument = nil
      guard voiceOverRunning, let hash = href.firstIndex(of: "#") else { return }
      let raw = String(href[href.index(after: hash)...])
      let fragment = raw.removingPercentEncoding ?? raw
      pendingFragment = fragment.isEmpty ? nil : fragment
    }

    /// The element id to focus after a jump to `fragments`, consumed once.
    mutating func fragmentToFocus(afterJumpTo fragments: [String]) -> String? {
      defer { pendingFragment = nil }
      guard let pendingFragment, fragments.contains(pendingFragment) else { return nil }
      return pendingFragment
    }

    /// Records the document a followed link's jump moved focus into.
    mutating func recordFocusedJump(toHREF href: String) {
      focusedJumpDocument = Self.document(of: href)
    }

    /// Whether a location change lands in the document the last focused link
    /// jump moved into. A link to another document also changes the chapter,
    /// and the reader's chapter announcement would then be spoken after the
    /// link target and replace it. Consumed by the first location change.
    mutating func locationChangeLandsOnFocusedLink(href: String) -> Bool {
      defer { focusedJumpDocument = nil }
      guard let focusedJumpDocument else { return false }
      return focusedJumpDocument == Self.document(of: href)
    }

    private static func document(of href: String) -> String {
      href.split(separator: "#", maxSplits: 1, omittingEmptySubsequences: false).first.map(String.init) ?? href
    }
  }

  /// JSON-encode a Swift string into a JS string literal (safe interpolation).
  /// `$` is written as `\u0024` because Readium wraps fixed-layout scripts in a
  /// template literal, where `${` would start an interpolation.
  private static func jsString(_ s: String) -> String {
    let data = (try? JSONEncoder().encode(s)) ?? Data()
    let literal = String(data: data, encoding: .utf8) ?? "\"\""
    return literal.replacingOccurrences(of: "$", with: "\\u0024")
  }
}
