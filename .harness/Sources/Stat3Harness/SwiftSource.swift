import Foundation

struct SwiftStringLiteral {
    let value: String
    let line: Int
    let containsInterpolation: Bool
    let start: Int
    let end: Int
}

struct SwiftScan {
    let code: String
    let structure: String
    let literals: [SwiftStringLiteral]
}

enum SwiftSource {
    static func scan(_ text: String) -> SwiftScan {
        var scanner = Scanner(text)
        return scanner.run()
    }

    static func urlLiterals(
        in literals: [SwiftStringLiteral]
    ) -> [(url: String, line: Int, interpolated: Bool)] {
        literals.compactMap { literal in
            let value = literal.value.trimmingCharacters(in: .whitespacesAndNewlines)
            let lower = value.lowercased()
            let namesURL = lower.contains("http://") || lower.contains("https://")
            guard namesURL || (literal.containsInterpolation && value.contains("://")) else {
                return nil
            }
            return (value, literal.line, literal.containsInterpolation)
        }
    }

    static func contains(_ needle: String, in text: String) -> Bool {
        !lineNumbers(containing: needle, in: text).isEmpty
    }

    static func lineNumbers(containing needle: String, in text: String) -> [Int] {
        guard let needleData = needle.data(using: .utf8), !needleData.isEmpty else { return [] }
        let data = Data(text.utf8)
        if let paren = needle.firstIndex(of: "(") {
            guard let base = String(needle[..<paren]).data(using: .utf8),
                  let tail = String(needle[paren...]).data(using: .utf8) else { return [] }
            return compoundMatches(base: base, tail: tail, in: data)
        }
        let identifier = needle.allSatisfy { $0.isLetter || $0.isNumber || $0 == "_" }
        return exactMatches(needleData, identifier: identifier, in: data)
    }

    /// `socket(AF_INET,` also matches `socket ( AF_INET ,`, but never `socket(AF_ROUTE,`.
    private static func compoundMatches(base: Data, tail: Data, in data: Data) -> [Int] {
        let tokens = compoundTokens(in: tail)
        guard !base.isEmpty, !tokens.isEmpty else { return [] }
        var result: [Int] = []
        var start = 0
        while start < data.count, let range = data.range(of: base, in: start..<data.count) {
            let before = range.lowerBound == 0 || !isIdentifierByte(data[range.lowerBound - 1])
            if before, matchesTokens(tokens, startingAt: range.upperBound, in: data) {
                result.append(line(at: range.lowerBound, in: data))
            }
            start = range.upperBound
        }
        return result
    }

    private static func compoundTokens(in tail: Data) -> [Data] {
        var tokens: [Data] = []
        var current = Data()
        for byte in tail {
            if isSpace(byte) {
                if !current.isEmpty {
                    tokens.append(current)
                    current = Data()
                }
            } else if isIdentifierByte(byte) {
                current.append(byte)
            } else {
                if !current.isEmpty {
                    tokens.append(current)
                    current = Data()
                }
                tokens.append(Data([byte]))
            }
        }
        if !current.isEmpty {
            tokens.append(current)
        }
        return tokens
    }

    private static func matchesTokens(_ tokens: [Data], startingAt offset: Int, in data: Data) -> Bool {
        var cursor = offset
        for token in tokens {
            while cursor < data.count, isSpace(data[cursor]) { cursor += 1 }
            let end = cursor + token.count
            guard end <= data.count else { return false }
            for index in 0..<token.count where data[cursor + index] != token[index] {
                return false
            }
            cursor = end
        }
        return true
    }

    private static func exactMatches(_ needle: Data, identifier: Bool, in data: Data) -> [Int] {
        var result: [Int] = []
        var start = 0
        while start < data.count, let range = data.range(of: needle, in: start..<data.count) {
            let before = range.lowerBound == 0 || !isIdentifierByte(data[range.lowerBound - 1])
            let after = !identifier || range.upperBound == data.count
                || !isIdentifierByte(data[range.upperBound])
            if before && after {
                result.append(line(at: range.lowerBound, in: data))
            }
            start = range.upperBound
        }
        return result
    }

    private static func line(at offset: Int, in data: Data) -> Int {
        data[..<offset].reduce(1) { $0 + ($1 == 0x0A ? 1 : 0) }
    }

    private static func isIdentifierByte(_ byte: UInt8) -> Bool {
        byte == 0x5F || (0x30...0x39).contains(byte) || (0x41...0x5A).contains(byte)
            || (0x61...0x7A).contains(byte) || byte >= 0x80
    }

    private static func isSpace(_ byte: UInt8) -> Bool {
        byte == 0x20 || byte == 0x09 || byte == 0x0D || byte == 0x0A
    }
}

private struct Scanner {
    let characters: [Character]
    var code: [Character]
    var structure: [Character]
    let lineNumbers: [Int]
    var index = 0
    var literals: [SwiftStringLiteral] = []

    init(_ text: String) {
        characters = Array(text)
        code = characters
        structure = characters
        var numbers: [Int] = []
        numbers.reserveCapacity(characters.count)
        var line = 1
        for character in characters {
            numbers.append(line)
            if character == "\n" { line += 1 }
        }
        lineNumbers = numbers
    }

    mutating func run() -> SwiftScan {
        scanCode(stopAtInterpolationClose: false)
        return SwiftScan(code: String(code), structure: String(structure), literals: literals)
    }

    mutating func scanCode(stopAtInterpolationClose: Bool) {
        var depth = 0
        while index < characters.count {
            let character = characters[index]
            if character == "/", index + 1 < characters.count, characters[index + 1] == "/" {
                skipLineComment()
                continue
            }
            if character == "/", index + 1 < characters.count, characters[index + 1] == "*" {
                skipBlockComment()
                continue
            }
            if let opening = stringOpening() {
                scanString(opening)
                continue
            }
            if stopAtInterpolationClose {
                if character == "(" {
                    depth += 1
                } else if character == ")" {
                    if depth == 0 {
                        if structure[index] != "\n" { structure[index] = " " }
                        index += 1
                        return
                    }
                    depth -= 1
                }
            }
            index += 1
        }
    }

    private mutating func skipLineComment() {
        while index < characters.count, characters[index] != "\n" { blank() }
    }

    private mutating func skipBlockComment() {
        var depth = 0
        while index < characters.count {
            if characters[index] == "/", index + 1 < characters.count,
               characters[index + 1] == "*" {
                depth += 1
                blank()
                blank()
                continue
            }
            if characters[index] == "*", index + 1 < characters.count,
               characters[index + 1] == "/" {
                depth -= 1
                blank()
                blank()
                if depth == 0 { return }
                continue
            }
            if characters[index] == "\n" { index += 1 } else { blank() }
        }
    }

    private mutating func blank() {
        if code[index] != "\n" {
            code[index] = " "
            structure[index] = " "
        }
        index += 1
    }

    private mutating func blankStructure(_ range: Range<Int>) {
        for position in range where position < structure.count && structure[position] != "\n" {
            structure[position] = " "
        }
    }

    private struct Opening {
        let hashes: Int
        let multiline: Bool
    }

    private func stringOpening() -> Opening? {
        if characters[index] == "\"" {
            let multiline = index + 2 < characters.count
                && characters[index + 1] == "\"" && characters[index + 2] == "\""
            return Opening(hashes: 0, multiline: multiline)
        }
        guard characters[index] == "#" else { return nil }
        var cursor = index
        while cursor < characters.count, characters[cursor] == "#" { cursor += 1 }
        guard cursor < characters.count, characters[cursor] == "\"" else { return nil }
        let multiline = cursor + 2 < characters.count
            && characters[cursor + 1] == "\"" && characters[cursor + 2] == "\""
        return Opening(hashes: cursor - index, multiline: multiline)
    }

    private mutating func scanString(_ opening: Opening) {
        let start = index, quotes = opening.multiline ? 3 : 1
        var literalCursor = start
        index += opening.hashes + quotes
        var value = "", interpolated = false

        while index < characters.count {
            if characters[index] == "\"", matchesTerminator(quotes: quotes, hashes: opening.hashes) {
                index += quotes + opening.hashes
                break
            }
            if characters[index] == "\\", let escape = rawEscape(hashes: opening.hashes) {
                handleEscape(escape, value: &value, literalCursor: &literalCursor, interpolated: &interpolated)
                continue
            }
            value.append(characters[index])
            index += 1
        }

        blankStructure(literalCursor..<index)
        literals.append(SwiftStringLiteral(value: value, line: lineNumbers[start], containsInterpolation: interpolated, start: start, end: index))
    }

    private mutating func handleEscape(
        _ escape: Character, value: inout String, literalCursor: inout Int, interpolated: inout Bool
    ) {
        switch escape {
        case "(":
            interpolated = true
            blankStructure(literalCursor..<index)
            scanCode(stopAtInterpolationClose: true)
            literalCursor = index
        case "\"": value.append("\"")
        case "\\": value.append("\\")
        case "n": value.append("\n")
        case "t": value.append("\t")
        case "r": value.append("\r")
        case "0": value.append("\0")
        case "u":
            if let scalar = scanUnicodeEscape() { value.append(scalar) }
        default: value.append(escape)
        }
    }

    private mutating func rawEscape(hashes: Int) -> Character? {
        var cursor = index + 1
        var seen = 0
        while cursor < characters.count, characters[cursor] == "#" {
            seen += 1
            cursor += 1
        }
        guard seen == hashes, cursor < characters.count else { return nil }
        let escape = characters[cursor]
        index = cursor + 1
        return escape
    }

    private func matchesTerminator(quotes: Int, hashes: Int) -> Bool {
        guard index + quotes + hashes <= characters.count else { return false }
        for offset in 0..<quotes where characters[index + offset] != "\"" { return false }
        for offset in 0..<hashes where characters[index + quotes + offset] != "#" { return false }
        return true
    }

    private mutating func scanUnicodeEscape() -> Character? {
        guard index < characters.count, characters[index] == "{" else { return nil }
        index += 1
        var digits = ""
        while index < characters.count, characters[index] != "}" {
            digits.append(characters[index])
            index += 1
        }
        guard index < characters.count else { return nil }
        index += 1
        guard let value = UInt32(digits, radix: 16), let scalar = UnicodeScalar(value) else {
            return nil
        }
        return Character(scalar)
    }
}
