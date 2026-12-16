import SwiftUI
import UIKit
import PalaceCatalog

/// A view that shows a book description written in HTML as text.
struct HTMLTextView: View {
    let htmlContent: String

    @State private var attributedString = AttributedString("")

    var body: some View {
        Text(attributedString)
            .font(.palaceFont(size: 17))
            .frame(maxWidth: .infinity, alignment: .leading)
            .onAppear {
                attributedString = Self.makeAttributedString(from: htmlContent)
            }
            .onChange(of: htmlContent) { _, newContent in
                attributedString = Self.makeAttributedString(from: newContent)
            }
    }

    /// Converts a description to text with line breaks and links.
    ///
    /// Does not use `NSAttributedString`'s HTML document type: that starts a
    /// WebKit web view for each call, and WebKit ends the process when it cannot
    /// allocate one on a device that is low on memory. No font is set, so the
    /// view's scalable font applies to every run.
    nonisolated static func makeAttributedString(from html: String) -> AttributedString {
        guard html.contains("<") else { return AttributedString(html.stringByDecodingHTMLEntities) }
        var parser = DescriptionHTMLParser()
        return parser.parse(html)
    }
}

/// Reads the HTML that book descriptions use. Unknown tags are dropped and
/// their text is kept, so a malformed description still shows its words.
private struct DescriptionHTMLParser {
    private static let blockTags: Set<String> = [
        "address", "article", "aside", "blockquote", "body", "dd", "div", "dl", "dt", "figcaption", "figure",
        "footer", "h1", "h2", "h3", "h4", "h5", "h6", "header", "hr", "li", "main", "nav", "ol", "p", "pre",
        "section", "table", "td", "th", "tr", "ul"
    ]
    /// Elements whose content is not text for the reader.
    private static let hiddenTags: Set<String> = ["head", "script", "style", "title"]
    private static let linkSchemes: Set<String> = ["http", "https", "mailto", "tel"]
    private static let whitespace: Set<Character> = [" ", "\t", "\n", "\r", "\r\n", "\u{0C}"]

    private var output = AttributedString()
    /// Text not yet in `output`; all of it has the current `link`.
    private var buffer = ""
    /// The last character written; `nil` at the start.
    private var lastCharacter: Character?
    /// Whitespace between words is written as one space when the next word arrives.
    private var hasPendingSpace = false
    private var link: URL?
    /// The last ">" in the input. No tag can end after it, so a "<" there is
    /// text and is not searched for an end again.
    private var lastTagEnd: String.Index?
    /// Hidden elements already found to have no closing tag further on.
    private var unclosedHiddenTags: Set<String> = []

    mutating func parse(_ html: String) -> AttributedString {
        lastTagEnd = html.lastIndex(of: ">")
        var rest = html[...]
        while let tagStart = rest.firstIndex(of: "<") {
            append(text: rest[..<tagStart])
            rest = consumeMarkup(in: rest[tagStart...])
        }
        append(text: rest)
        flush()
        while output.characters.last == "\n" {
            output.characters.removeLast()
        }
        return output
    }

    /// `rest` starts at a "<". Returns what follows the markup.
    private mutating func consumeMarkup(in rest: Substring) -> Substring {
        if rest.hasPrefix("<!--") {
            guard let end = rest.range(of: "-->") else { return "" }
            return rest[end.upperBound...]
        }
        let afterBracket = rest.dropFirst()
        guard let lastTagEnd, rest.startIndex < lastTagEnd,
              let first = afterBracket.first,
              first.isASCII && first.isLetter || "/!?".contains(first),
              let end = Self.tagEnd(in: afterBracket) else {
            // A "<" that starts no tag is text, as in "5 < 6".
            append(text: "<")
            return afterBracket
        }
        let tag = afterBracket[..<end]
        let remainder = afterBracket[afterBracket.index(after: end)...]
        let isClosing = first == "/"
        let name = tag.drop { $0 == "/" }.prefix { $0.isLetter || $0.isNumber }.lowercased()

        if Self.hiddenTags.contains(name), !isClosing {
            guard !unclosedHiddenTags.contains(name) else { return remainder }
            guard let close = remainder.range(of: "</\(name)", options: .caseInsensitive),
                  let closeEnd = remainder[close.upperBound...].firstIndex(of: ">") else {
                // The closing tag is missing: keep what follows readable.
                unclosedHiddenTags.insert(name)
                return remainder
            }
            return remainder[remainder.index(after: closeEnd)...]
        }
        handle(name, isClosing: isClosing, tag: tag)
        return remainder
    }

    /// The ">" that ends a tag, ignoring one inside a quoted attribute. With an
    /// unclosed quote the first ">" ends the tag, so the text after it is kept.
    private static func tagEnd(in tag: Substring) -> Substring.Index? {
        var quote: Character?
        for index in tag.indices {
            let character = tag[index]
            if let open = quote {
                if character == open { quote = nil }
            } else if character == "\"" || character == "'" {
                quote = character
            } else if character == ">" {
                return index
            }
        }
        return tag.firstIndex(of: ">")
    }

    private mutating func handle(_ name: String, isClosing: Bool, tag: Substring) {
        switch name {
        case "br":
            appendLineBreak()
        case "a":
            setLink(isClosing ? nil : Self.linkTarget(in: tag))
        default:
            guard Self.blockTags.contains(name) else { return }
            startNewLine()
        }
    }

    private mutating func append(text: Substring) {
        // Decoded after the markup is split, so "&lt;b&gt;" stays text.
        for character in String(text).stringByDecodingHTMLEntities {
            if Self.whitespace.contains(character) {
                hasPendingSpace = true
            } else if !Self.isControl(character) {
                write(character)
            }
        }
    }

    private static func isControl(_ character: Character) -> Bool {
        character == "\u{FEFF}" || character.unicodeScalars.allSatisfy { $0.properties.generalCategory == .control }
    }

    private mutating func write(_ character: Character) {
        writePendingSpace()
        write(String(character))
    }

    private mutating func writePendingSpace() {
        if hasPendingSpace, let lastCharacter, lastCharacter != "\n", lastCharacter != " " {
            write(" " as String)
        }
        hasPendingSpace = false
    }

    private mutating func write(_ string: String) {
        buffer += string
        lastCharacter = string.last
    }

    /// The space before a link is written first, so it is not part of the link.
    private mutating func setLink(_ newLink: URL?) {
        if newLink != nil {
            writePendingSpace()
        }
        flush()
        link = newLink
    }

    private mutating func flush() {
        guard !buffer.isEmpty else { return }
        var run = AttributedString(buffer)
        if let link {
            run.link = link
            run.uiKit.foregroundColor = .label
            run.uiKit.underlineStyle = .single
        }
        output.append(run)
        buffer = ""
    }

    /// Starts a line unless one was just started.
    private mutating func startNewLine() {
        if let lastCharacter, lastCharacter != "\n" {
            appendLineBreak()
        }
        hasPendingSpace = false
    }

    private mutating func appendLineBreak() {
        hasPendingSpace = false
        write("\n" as String)
    }

    /// The `href` of an anchor, for addresses that can open outside the app.
    private static func linkTarget(in tag: Substring) -> URL? {
        guard let attribute = tag.range(of: #"\shref\s*=\s*("[^"]*"|'[^']*'|[^\s>]+)"#, options: [.regularExpression, .caseInsensitive]),
              let equals = tag[attribute].firstIndex(of: "=") else { return nil }
        let value = tag[attribute][tag.index(after: equals)...]
            .trimmingCharacters(in: CharacterSet(charactersIn: "\"'").union(.whitespacesAndNewlines))
        guard let url = URL(string: value.stringByDecodingHTMLEntities),
              let scheme = url.scheme?.lowercased(), linkSchemes.contains(scheme) else { return nil }
        return url
    }
}
