//
//  HTMLTextViewTests.swift
//  PalaceTests
//
//  The text a book description's HTML becomes. The expected strings match what
//  the system HTML reader produces, without its trailing line break.
//

import ObjectiveC
import XCTest
@testable import Palace

@MainActor
final class HTMLTextViewTests: XCTestCase {

    private func text(_ html: String) -> String {
        String(HTMLTextView.makeAttributedString(from: html).characters)
    }

    private func links(_ html: String) -> [String: String] {
        let result = HTMLTextView.makeAttributedString(from: html)
        return result.runs.reduce(into: [:]) { links, run in
            if let link = run.link { links[String(result[run.range].characters)] = link.absoluteString }
        }
    }

    // MARK: - Low memory

    /// The system HTML reader starts a WebKit web view, and WebKit ends the
    /// process when it cannot allocate one on a device that is low on memory.
    func testDescription_isBuiltWithoutTheSystemHTMLReader() throws {
        let selector = NSSelectorFromString("initWithData:options:documentAttributes:error:")
        let method = try XCTUnwrap(class_getInstanceMethod(NSAttributedString.self, selector))
        let readerCalls = LockIsolated(0)
        let block: @convention(block) (AnyObject, AnyObject?, AnyObject?, UnsafeRawPointer?, UnsafeRawPointer?) -> AnyObject? = { _, _, _, _, _ in
            readerCalls.withValue { $0 += 1 }
            return nil
        }
        let original = method_setImplementation(method, imp_implementationWithBlock(block))
        defer { method_setImplementation(method, original) }
        _ = try? NSAttributedString(data: Data("<p>x</p>".utf8), options: [.documentType: NSAttributedString.DocumentType.html], documentAttributes: nil)
        XCTAssertEqual(readerCalls.value, 1, "the spy must see a call to the system reader")

        XCTAssertEqual(text("<p><b>A</b> gripping story.</p>"), "A gripping story.")

        XCTAssertEqual(readerCalls.value, 1)
    }

    // MARK: - Text and line breaks

    func testPlainText_isUnchanged() {
        XCTAssertEqual(text(""), "")
        XCTAssertEqual(text("Two\n\nparagraphs > one & more"), "Two\n\nparagraphs > one & more")
    }

    func testParagraphsAndBreaks_startNewLines() {
        XCTAssertEqual(text("<p>One</p>\n  <p>Two  three\n four</p>"), "One\nTwo three four")
        XCTAssertEqual(text("a<br>b<br/><br />c"), "a\nb\n\nc")
        XCTAssertEqual(text("<p>a<br></p><p>b</p>"), "a\nb")
        XCTAssertEqual(text("<p>a</p><br><p>b</p>"), "a\n\nb")
        XCTAssertEqual(text("<h1>Title</h1><div>x<div>y</div></div>z"), "Title\nx\ny\nz")
        XCTAssertEqual(text("<table><tr><td>a</td><td>b</td></tr></table>"), "a\nb")
    }

    func testEmptyParagraphs_addNoBlankLines() {
        XCTAssertEqual(text("<p></p><p>a</p><p> </p><p>b</p><p></p>"), "a\nb")
        XCTAssertEqual(text("<p></p>"), "")
    }

    func testInlineTags_keepTheSpacesBetweenWords() {
        XCTAssertEqual(text("<b>Bo</b>ld <i> it </i> x"), "Bold it x")
    }

    func testLists_startEachItemOnItsOwnLine() {
        XCTAssertEqual(
            text("<p>Intro:</p>\n<ul>\n <li>First</li>\n <li>Second</li>\n</ul><p>After</p>"),
            "Intro:\nFirst\nSecond\nAfter"
        )
        XCTAssertEqual(text("<ol><li>A<ul><li>B</li></ul></li><li>C</li></ol>"), "A\nB\nC")
    }

    /// Guards the text kept from a very long run of tags that never end. It has no
    /// time limit: searching to the end for each tag would pass, but take minutes.
    func testManyTagsThatNeverEnd_areReadInOnePass() {
        XCTAssertEqual(text(String(repeating: "<a ", count: 100_000)).count, 299_999)
        XCTAssertEqual(text(String(repeating: "<title>a", count: 100_000)).count, 100_000)
    }

    // MARK: - Characters

    /// Descriptions often mix a plain "&" with entities in one sentence.
    func testEntityAfterAPlainAmpersand_isDecoded() {
        XCTAssertEqual(text("<p>Tom & Jerry&#39;s</p>"), "Tom & Jerry's")
        XCTAssertEqual(text("<p>AT&T &mdash; x</p>"), "AT&T — x")
    }

    /// The line breaks of a description without markup are kept as typed.
    func testTextWithoutTags_hasItsEntitiesDecoded() {
        XCTAssertEqual(text("Tom &amp; Jerry&#39;s\n\nNext"), "Tom & Jerry's\n\nNext")
    }

    func testEntities_areDecodedAndNotReadAsTags() {
        XCTAssertEqual(text("<p>Tom &amp; Jerry &#169; &#x3C;b&#x3E; &lt;i&gt; &mdash; &eacute;</p>"), "Tom & Jerry © <b> <i> — é")
        XCTAssertEqual(text("<p>a&nbsp;b</p>"), "a\u{00A0}b")
    }

    func testUnicode_isKept() {
        XCTAssertEqual(text("<p>日本語 العربية 🎉📚</p>"), "日本語 العربية 🎉📚")
    }

    func testControlCharactersAndByteOrderMark_areRemoved() {
        XCTAssertEqual(text("\u{FEFF}<p>Con\u{0001}te\0nt</p>"), "Content")
    }

    // MARK: - Content that is not description text

    func testCommentsDeclarationsScriptsAndStyles_areNotShown() {
        XCTAssertEqual(text("<!DOCTYPE html><html><head><title>T</title></head><body>Content</body></html>"), "Content")
        XCTAssertEqual(text("<?xml version=\"1.0\"?><!-- a > b --><p>Content</p>"), "Content")
        XCTAssertEqual(text("<SCRIPT>if (a < b) alert('x')</script ><style>p{}</style><p>Safe</p>"), "Safe")
        XCTAssertEqual(text("<header>Shown</header>"), "Shown")
    }

    // MARK: - Malformed HTML

    func testMalformedHTML_keepsTheWords() {
        XCTAssertEqual(text("<p>Unclosed<div>div<span> span"), "Unclosed\ndiv span")
        XCTAssertEqual(text("</div></p>Text"), "Text")
        XCTAssertEqual(text("5 < 6 and <b>7</b> > 2"), "5 < 6 and 7 > 2")
        XCTAssertEqual(text("<p style=\"color:red>Missing quote</p>"), "Missing quote")
        XCTAssertEqual(text("<p title=\"a > b\">Quoted</p>"), "Quoted")
        XCTAssertEqual(text("<script>never closed<p>Content</p>"), "never closed\nContent")
        XCTAssertEqual(text("Before<!-- never closed"), "Before")
        XCTAssertEqual(text("Text <with"), "Text <with")
        XCTAssertEqual(text("<"), "<")
    }

    func testLongDescription_showsNoTags() {
        let words = String(repeating: "word ", count: 4_000)
        XCTAssertEqual(text("<p>\(words)</p><p>End</p>"), words.dropLast() + "\nEnd")
    }

    // MARK: - Links

    func testLink_opensItsAddressAndCoversOnlyItsText() {
        let html = "<p>Visit <a class='x' href=\"https://example.com/a?b=1&amp;c=2\">our site</a> now</p>"
        XCTAssertEqual(text(html), "Visit our site now")
        XCTAssertEqual(links(html), ["our site": "https://example.com/a?b=1&c=2"])
        XCTAssertEqual(links("<a href=https://example.com/b>b</a> <a HREF='mailto:a@example.com'>c</a>"),
                       ["b": "https://example.com/b", "c": "mailto:a@example.com"])
    }

    func testLink_withNoAddressToOpen_isText() {
        let html = "<a href='/rel'>r</a> <a href=\"javascript:alert(1)\">j</a> <a name=\"x\">n</a>"
        XCTAssertEqual(text(html), "r j n")
        XCTAssertEqual(links(html), [:])
    }
}
