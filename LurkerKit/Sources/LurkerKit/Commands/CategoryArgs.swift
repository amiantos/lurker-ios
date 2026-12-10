// Copyright (c) 2026 Brad Root
// SPDX-License-Identifier: MPL-2.0

import Foundation

/// Argument parsing for `/category` (lurker#1531): make, rename, delete and order custom
/// categories, and file buffers in them.
///
/// Ported from the web's `vue_client/src/lib/commands/category.ts`. Pure, like `RelayArgs`:
/// `CommandParser` resolves the names against the store.
///
/// Arguments are quote-aware, so a name with a space is `"Side Projects"`. Where the grammar
/// leaves no doubt the quotes may be left off: `/category add Side Projects` names one category.
public enum CategoryArgs {

    public enum Parsed: Equatable, Sendable {
        case list
        case add(name: String)
        case rename(name: String, to: String)
        case remove(name: String)
        /// `position` counts from 1, the top.
        case order(name: String, position: Int)
        /// The words after `move`, unquoted and in order. The last names the category and an
        /// earlier one the buffer, but an unquoted two-word category looks the same as a buffer
        /// and a category, so the caller, which knows the categories, tells them apart: see
        /// `splitMove`.
        case move(words: [String])
        case unmove(buffer: String?)
        /// Unusable input, with what to print after `/category: `. Never reaches the wire.
        case failure(message: String)
    }

    private static let addVerbs: Set<String> = ["add", "new", "create"]
    private static let removeVerbs: Set<String> = ["remove", "rm", "del", "delete"]

    static let usage = "usage: /category [list] · add <name> · rename <name> <new name> · remove <name> · "
        + "order <name> <position> · move [buffer] <name> · unmove [buffer]"

    public static func parse(_ argLine: String) -> Parsed {
        let tokens = tokenize(argLine)
        let sub = tokens.first ?? ""
        let rest = Array(tokens.dropFirst())
        let verb = sub.lowercased()
        // A subcommand that takes one name takes the rest of the line as typed, apostrophes and
        // all (`add Mom's Stuff`), unless it opens with a quote.
        let raw = BufferCategory.normalized(
            String(argLine.trimmingCharacters(in: .whitespacesAndNewlines).dropFirst(sub.count))
        )
        let quoted = raw.hasPrefix("\"") || raw.hasPrefix("'")
        let joined = quoted ? trimmed(rest.joined(separator: " ")) : raw

        if verb.isEmpty || verb == "list" || verb == "ls" { return .list }

        if addVerbs.contains(verb) {
            return joined.isEmpty ? .failure(message: "usage: /category add <name>") : .add(name: joined)
        }

        if verb == "rename" {
            // Two names, so a space in either needs its quotes.
            guard rest.count == 2, !trimmed(rest[0]).isEmpty, !trimmed(rest[1]).isEmpty else {
                return .failure(
                    message: "usage: /category rename <name> <new name> (quote a name with spaces)"
                )
            }
            return .rename(name: trimmed(rest[0]), to: trimmed(rest[1]))
        }

        if removeVerbs.contains(verb) {
            return joined.isEmpty ? .failure(message: "usage: /category remove <name>") : .remove(name: joined)
        }

        if verb == "order" {
            let words = raw.split(separator: " ").map(String.init)
            let last = quoted ? rest.last : words.last
            let name = quoted
                ? trimmed(rest.dropLast().joined(separator: " "))
                : words.dropLast().joined(separator: " ")
            // Digits only: `Int("+2")` would take a sign the web's reading doesn't.
            guard !name.isEmpty, let last, !last.isEmpty, last.allSatisfy(\.isASCIIDigit),
                  let position = Int(last), position >= 1
            else { return .failure(message: "usage: /category order <name> <position> (1 is the top)") }
            return .order(name: name, position: position)
        }

        if verb == "move" {
            let words = rest.map(trimmed).filter { !$0.isEmpty }
            return words.isEmpty ? .failure(message: "usage: /category move [buffer] <name>") : .move(words: words)
        }

        if verb == "unmove" {
            guard rest.count <= 1 else { return .failure(message: "usage: /category unmove [buffer]") }
            let buffer = rest.first.map(trimmed) ?? ""
            return .unmove(buffer: buffer.isEmpty ? nil : buffer)
        }

        return .failure(message: "unknown subcommand \"\(sub)\". \(usage)")
    }

    /// Which of `/category move`'s words name the buffer and which the category. All of them
    /// together, when that is a category: the buffer is the one the command was typed in.
    /// Otherwise the first is the buffer and the rest the category. `isCategory` answers for a
    /// name, without case.
    public static func splitMove(
        _ words: [String], isCategory: (String) -> Bool
    ) -> (buffer: String?, category: String) {
        let all = words.joined(separator: " ")
        if words.count == 1 || isCategory(all) { return (nil, all) }
        return (words[0], words.dropFirst().joined(separator: " "))
    }

    private static func trimmed(_ text: String) -> String {
        text.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// Split an argument line into tokens, honouring quotes and escapes: the web's
    /// `tokenizeArgs`.
    ///
    /// - Runs of whitespace separate tokens.
    /// - A `'` or `"` opens a quoted span. Whitespace inside it is kept, and the span joins the
    ///   token around it.
    /// - `\` takes the next character as it is.
    /// - `""` is a real, empty token.
    /// - An unterminated quote runs to the end of the line.
    ///
    /// Not `IgnoreArgs.tokenize`, which keeps a `(…)` group whole and reads no escapes.
    static func tokenize(_ argLine: String) -> [String] {
        var tokens: [String] = []
        var current = ""
        var inToken = false
        var quote: Character?
        var characters = argLine.makeIterator()
        while let character = characters.next() {
            if character == "\\" {
                // A trailing backslash has nothing to escape and stands for itself.
                current.append(characters.next() ?? character)
                inToken = true
            } else if let open = quote {
                if character == open { quote = nil } else { current.append(character) }
            } else if character == "\"" || character == "'" {
                quote = character
                inToken = true
            } else if character.isWhitespace {
                if inToken {
                    tokens.append(current)
                    current = ""
                    inToken = false
                }
            } else {
                current.append(character)
                inToken = true
            }
        }
        if inToken { tokens.append(current) }
        return tokens
    }
}

private extension Character {
    var isASCIIDigit: Bool { isASCII && isNumber }
}
