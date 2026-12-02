// Prints, for each Swift file named on the command line, its tokens with the
// comments and whitespace removed, as JSON on stdout:
//   [{"path": ..., "ok": true, "tokens": [[kind, newlineBefore, trivia], ...]}]
// `kind` is the token kind with its text, so `a -b` (prefix operator) and
// `a - b` (binary operator) differ. `newlineBefore` is true when a newline,
// including one inside a block comment, separates the token from the previous
// one, so joining `foo` and `(x)` onto one line differs (always false for the
// first token). `trivia` is the trivia text inside a string literal, where
// whitespace before the closing delimiter changes the string's value.
//
// A file is "ok": false (with "error") when it cannot be read as UTF-8, has any
// syntax error, or has trivia other than spaces, tabs, newlines and comments.
// The classifier treats such a file as a code change.
import Foundation
import SwiftParser
import SwiftSyntax

struct FileResult: Encodable {
    let path: String
    let ok: Bool
    let error: String?
    let tokens: [[String]]
}

let allowedTrivia: (TriviaPiece) -> Bool = { piece in
    switch piece {
    case .spaces, .tabs, .newlines, .carriageReturns, .carriageReturnLineFeeds,
         .lineComment, .blockComment, .docLineComment, .docBlockComment:
        return true
    default:
        return false
    }
}

func hasNewline(_ trivia: Trivia) -> Bool {
    trivia.contains { piece in
        switch piece {
        case .newlines, .carriageReturns, .carriageReturnLineFeeds:
            return true
        case .blockComment(let text), .docBlockComment(let text):
            return text.contains("\n") || text.contains("\r")
        default:
            return false
        }
    }
}

/// The trivia inside the string literal that contains `token`, or nil outside
/// one. Inside a literal, whitespace is part of the value (the indentation
/// before a closing `"""` sets how much is removed from every line). The
/// literal's first leading and last trailing trivia are outside it.
func innerTrivia(_ token: TokenSyntax) -> (leading: Trivia, trailing: Trivia)? {
    var node: Syntax? = Syntax(token)
    while let current = node {
        if current.is(StringLiteralExprSyntax.self) || current.is(SimpleStringLiteralExprSyntax.self) {
            let first = current.firstToken(viewMode: .all)?.id == token.id
            let last = current.lastToken(viewMode: .all)?.id == token.id
            return (first ? Trivia() : token.leadingTrivia, last ? Trivia() : token.trailingTrivia)
        }
        node = current.parent
    }
    return nil
}

func dump(path: String) -> FileResult {
    guard let data = FileManager.default.contents(atPath: path) else {
        return FileResult(path: path, ok: false, error: "unreadable", tokens: [])
    }
    guard let source = String(data: data, encoding: .utf8) else {
        return FileResult(path: path, ok: false, error: "not UTF-8", tokens: [])
    }
    // Foundation drops a leading byte-order mark while decoding; read the bytes.
    if data.range(of: Data([0xEF, 0xBB, 0xBF])) != nil {
        return FileResult(path: path, ok: false, error: "byte-order mark", tokens: [])
    }
    let tree = Parser.parse(source: source)
    if tree.hasError {
        return FileResult(path: path, ok: false, error: "syntax error", tokens: [])
    }
    if tree.description != source {
        return FileResult(path: path, ok: false, error: "parse does not round-trip", tokens: [])
    }
    var tokens: [[String]] = []
    var previousTrailing = Trivia()
    var first = true
    for token in tree.tokens(viewMode: .all) {
        if token.presence != .present {
            return FileResult(path: path, ok: false, error: "missing token", tokens: [])
        }
        let all = Array(token.leadingTrivia) + Array(token.trailingTrivia)
        let inner = innerTrivia(token)
        // A backslash line continuation in a multi-line string is trivia; inside
        // a literal it is recorded below, so it is allowed there and nowhere else.
        if let bad = all.first(where: { piece in
            if inner != nil, case .backslashes = piece { return false }
            if inner != nil, case .pounds = piece { return false }
            return !allowedTrivia(piece)
        }) {
            return FileResult(path: path, ok: false, error: "unusual trivia: \(bad)", tokens: [])
        }
        // Nothing precedes the first token, so a comment added above it is not a break.
        let newline = !first && (hasNewline(previousTrailing) || hasNewline(token.leadingTrivia))
        first = false
        var record = ["\(token.tokenKind)", newline ? "1" : "0"]
        if let inner {
            record.append(inner.leading.description + "\u{1}" + inner.trailing.description)
        }
        tokens.append(record)
        previousTrailing = token.trailingTrivia
    }
    return FileResult(path: path, ok: true, error: nil, tokens: tokens)
}

/// Removes every comment outside string literals, for the offline validation:
/// a line comment goes (its newline stays), a block comment becomes a space, or
/// a newline when it spans lines, so tokens stay apart and line breaks stay.
final class CommentStripper: SyntaxRewriter {
    override func visit(_ token: TokenSyntax) -> TokenSyntax {
        let inner = innerTrivia(token)
        return token
            .with(\.leadingTrivia, inner?.leading.isEmpty == false ? token.leadingTrivia : strip(token.leadingTrivia))
            .with(\.trailingTrivia, inner?.trailing.isEmpty == false ? token.trailingTrivia : strip(token.trailingTrivia))
    }

    private func strip(_ trivia: Trivia) -> Trivia {
        Trivia(pieces: trivia.compactMap { piece -> TriviaPiece? in
            switch piece {
            case .lineComment, .docLineComment:
                return nil
            case .blockComment(let text), .docBlockComment(let text):
                return text.contains("\n") || text.contains("\r") ? .newlines(1) : .spaces(1)
            default:
                return piece
            }
        })
    }
}

let arguments = Array(CommandLine.arguments.dropFirst())
if arguments.first == "--strip-comments", arguments.count == 2 {
    guard let data = FileManager.default.contents(atPath: arguments[1]),
          let source = String(data: data, encoding: .utf8) else { exit(1) }
    let stripped = CommentStripper().rewrite(Parser.parse(source: source))
    FileHandle.standardOutput.write(Data(stripped.description.utf8))
    exit(0)
}
let paths = arguments
if paths.isEmpty || paths.first?.hasPrefix("--") == true {
    FileHandle.standardError.write(Data("usage: swift-token-dump FILE... | --strip-comments FILE\n".utf8))
    exit(2)
}
let encoder = JSONEncoder()
let output = try encoder.encode(paths.map(dump(path:)))
FileHandle.standardOutput.write(output)
FileHandle.standardOutput.write(Data("\n".utf8))
