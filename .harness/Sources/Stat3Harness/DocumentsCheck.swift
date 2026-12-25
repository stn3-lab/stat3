import Foundation

public struct DocumentsCheck: HarnessCheck {
    public init() {}

    public let id = "documents"
    public let scopes = ["."]

    public static let budgets: [(path: String, budget: Int)] = [
        ("AGENTS.md", 80),
        ("README.md", 260),
    ]

    public func run(in repository: Repository, paths: [String]) -> [Finding] {
        var findings = structureAndBudgets(in: repository)

        let selected = selectedFiles(
            in: repository, paths: paths,
            extensions: ["md", "swift", "sh", "json", "plist", "yml", "yaml"]
        )
        let markdown = selected.filter { $0.hasSuffix(".md") }

        for path in markdown {
            findings += links(in: path, repository: repository)
            findings += staleCounts(in: path, repository: repository)
        }
        for path in selected {
            findings += draftFilename(path)
        }
        findings += english(in: repository, paths: selected)
        findings += citedTests(in: repository, documents: markdown)
        return findings
    }

    private func structureAndBudgets(in repository: Repository) -> [Finding] {
        var findings: [Finding] = []
        for entry in DocumentsCheck.budgets {
            guard let text = repository.text(entry.path) else {
                findings.append(Finding(
                    path: entry.path,
                    message: "the file is missing; it is part of the instruction layer",
                    fix: "restore \(entry.path); a reader must be able to find the project's entry point"
                ))
                continue
            }
            let count = DocumentsCheck.lineCount(text)
            if count > entry.budget {
                findings.append(Finding(
                    path: entry.path,
                    message: "\(count) lines, budget is \(entry.budget)",
                    fix: "delete detail or move it to `docs/`; keep only what an agent must know before writing code"
                ))
            }
        }

        for path in repository.allPaths() {
            let name = (path as NSString).lastPathComponent
            guard name.lowercased() == "agents.md", path != "AGENTS.md" else { continue }
            findings.append(Finding(
                path: path,
                message: name == "AGENTS.md"
                    ? "only the root AGENTS.md is loaded; a nested guide has no reader"
                    : "guide filenames are exactly `AGENTS.md`; an agent tool never loads another case",
                fix: name == "AGENTS.md"
                    ? "move the content to the root AGENTS.md or a `docs/` document, then delete this file"
                    : "rename it to `AGENTS.md` only if it belongs at the root; otherwise delete it"
            ))
        }
        return findings
    }

    static func lineCount(_ text: String) -> Int {
        let lines = text.split(separator: "\n", omittingEmptySubsequences: false)
        return lines.last?.isEmpty == true ? lines.count - 1 : lines.count
    }

    private func links(in path: String, repository: Repository) -> [Finding] {
        guard let text = repository.text(path) else { return [] }
        var findings: [Finding] = []
        let base = (path as NSString).deletingLastPathComponent
        var inFence = false

        for (number, line) in repository.lines(path) {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if trimmed.hasPrefix("```") || trimmed.hasPrefix("~~~") {
                inFence.toggle()
                continue
            }
            guard !inFence else { continue }

            for target in DocumentsCheck.linkTargets(in: line) {
                if target.hasPrefix("http://") || target.hasPrefix("https://")
                    || target.hasPrefix("mailto:") || target.hasPrefix("tel:") {
                    continue
                }
                if target.hasPrefix("#") {
                    if !DocumentsCheck.headingExists(target, text: text) {
                        findings.append(Finding(
                            path: path, line: number,
                            message: "anchor `\(target)` matches no heading in this file",
                            fix: "add `## \(target.dropFirst())` or point at a heading that exists"
                        ))
                    }
                    continue
                }

                var file = target
                var anchor: String?
                if let index = file.firstIndex(of: "#") {
                    anchor = String(file[file.index(after: index)...])
                    file = String(file[..<index])
                }
                guard !file.isEmpty else { continue }

                guard let resolved = DocumentsCheck.resolveInsideRoot(
                    file.hasPrefix("/") ? String(file.dropFirst()) : base + "/" + file
                ) else {
                    findings.append(Finding(
                        path: path, line: number,
                        message: "link target `\(target)` escapes above the repository root",
                        fix: "point at a file inside the repository; a link cannot resolve outside the working tree"
                    ))
                    continue
                }
                guard repository.exists(resolved) else {
                    findings.append(Finding(
                        path: path, line: number,
                        message: "link target `\(target)` is not a file in the working tree",
                        fix: "point at the file where it lives now, or remove the link; a directory is not a link target"
                    ))
                    continue
                }
                if let anchor, resolved.hasSuffix(".md") {
                    let targetText = repository.text(resolved) ?? ""
                    if !DocumentsCheck.headingExists("#" + anchor, text: targetText) {
                        findings.append(Finding(
                            path: path, line: number,
                            message: "anchor `#\(anchor)` matches no heading in \(resolved)",
                            fix: "add the heading to \(resolved) or drop the anchor from the link"
                        ))
                    }
                }
            }
        }
        return findings
    }

    static func linkTargets(in line: String) -> [String] {
        let prose = strippingInlineCode(line)
        guard let regex = try? NSRegularExpression(
            pattern: #"\]\(\s*(?:<([^>]+)>|([^)\s]+))\s*\)"#
        ) else { return [] }
        let range = NSRange(prose.startIndex..<prose.endIndex, in: prose)
        return regex.matches(in: prose, range: range).compactMap { match in
            Range(match.range(at: 1), in: prose).map { String(prose[$0]) }
                ?? Range(match.range(at: 2), in: prose).map { String(prose[$0]) }
        }
    }

    static func headings(in text: String) -> [String] {
        var result: [String] = []
        var inFence = false
        for line in text.split(separator: "\n", omittingEmptySubsequences: false) {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if trimmed.hasPrefix("```") || trimmed.hasPrefix("~~~") {
                inFence.toggle()
                continue
            }
            guard !inFence, trimmed.hasPrefix("#") else { continue }
            result.append(String(trimmed.drop { $0 == "#" }.trimmingCharacters(in: .whitespaces)))
        }
        return result
    }

    static func headingExists(_ anchor: String, text: String) -> Bool {
        let slug = String(anchor.dropFirst())
        return headings(in: text).contains { DocumentsCheck.slug($0) == slug }
    }

    static func slug(_ heading: String) -> String {
        heading.lowercased()
            .map { character -> Character in
                character.isLetter || character.isNumber || character == " " || character == "-"
                    ? character
                    : " "
            }
            .reduce(into: "") { result, character in
                if character == " " {
                    if !result.hasSuffix("-") { result.append("-") }
                } else {
                    result.append(character)
                }
            }
            .trimmingCharacters(in: CharacterSet(charactersIn: "-"))
    }

    static func resolveInsideRoot(_ path: String) -> String? {
        var parts: [String] = []
        for part in path.split(separator: "/") {
            if part == "." { continue }
            if part == ".." {
                guard !parts.isEmpty else { return nil }
                parts.removeLast()
                continue
            }
            parts.append(String(part))
        }
        return parts.joined(separator: "/")
    }

    private func staleCounts(in path: String, repository: Repository) -> [Finding] {
        guard let regex = try? NSRegularExpression(
            pattern: #"\b\d{2,} (?:tests|test cases|lines)\b|\b(?:Status|status):[^.]*?\b20\d{2}-\d{2}-\d{2}\b"#
        ) else { return [] }
        return repository.lines(path).compactMap { number, line in
            guard !line.trimmingCharacters(in: .whitespaces).hasPrefix("|") else { return nil }
            let range = NSRange(line.startIndex..<line.endIndex, in: line)
            guard regex.firstMatch(in: line, range: range) != nil else { return nil }
            return Finding(
                path: path, line: number,
                message: "states a fact that expires: a count or a status date",
                fix: "let the command print its own count, and say what is true rather than when it became so"
            )
        }
    }

    private func draftFilename(_ path: String) -> [Finding] {
        let name = path.split(separator: "/").last.map(String.init) ?? path
        let stem = name.split(separator: ".").first.map(String.init)?.lowercased() ?? name
        let words = Set(stem.split(whereSeparator: { !$0.isLetter && !$0.isNumber }).map(String.init))
        let draftWords: Set<String> = ["todo", "wip", "draft", "scratch", "temp", "tmp", "untitled"]
        guard let word = words.intersection(draftWords).first else { return [] }
        return [Finding(
            path: path,
            message: "`\(word)` filenames are intermediate documents",
            fix: "finish it into a result or a record, or keep it in .harness/scratch which is ignored"
        )]
    }

    private static let localizedDocumentPaths: Set<String> = [
        "README.zh-CN.md",
        "docs/LAUNCH_KIT.md",
    ]
    private static let readmeLanguageSwitcherLine =
        "English | [\u{7B80}\u{4F53}\u{4E2D}\u{6587}](README.zh-CN.md)"

    private func english(in repository: Repository, paths: [String]) -> [Finding] {
        var findings: [Finding] = []
        let allowed: [String] = ["Resources/en.json", "Resources/zh-Hans.json"]

        for path in paths {
            if allowed.contains(where: { path.hasSuffix($0) })
                || DocumentsCheck.localizedDocumentPaths.contains(path) { continue }
            guard let text = repository.text(path) else { continue }

            for (number, line) in text.split(separator: "\n", omittingEmptySubsequences: false).enumerated() {
                guard line.utf8.contains(where: { $0 >= 0x80 }) else { continue }
                if path == "README.md",
                   line.trimmingCharacters(in: .whitespaces) == DocumentsCheck.readmeLanguageSwitcherLine {
                    continue
                }
                let prose = DocumentsCheck.strippingInlineCode(String(line))
                let words = prose.split(whereSeparator: { $0 == " " || $0 == "\t" })
                var nonLatinWords: Set<String> = []
                for word in words {
                    let letters = word.filter { $0.isLetter }
                    guard letters.count > 1,
                          letters.unicodeScalars.allSatisfy({
                              !(0x0000...0x024F).contains($0.value)
                          })
                    else { continue }
                    nonLatinWords.insert(String(letters))
                }
                let cjkCount = prose.unicodeScalars.filter {
                    (0x3040...0x30FF).contains($0.value)
                        || (0x3400...0x4DBF).contains($0.value)
                        || (0x4E00...0x9FFF).contains($0.value)
                        || (0xAC00...0xD7AF).contains($0.value)
                }.count
                guard !nonLatinWords.isEmpty || cjkCount > 0 else { continue }
                findings.append(Finding(
                    path: path, line: number + 1,
                    message: "non-English text outside a localized resource",
                    fix: "write it in English, or move the display string to Sources/Stat3UI/Resources/en.json and zh-Hans.json"
                ))
            }
        }
        return findings
    }

    static func strippingInlineCode(_ line: String) -> String {
        let chars = Array(line)
        var result = ""
        result.reserveCapacity(chars.count)
        var openTicks = 0
        var index = 0
        while index < chars.count {
            if chars[index] == "`" {
                var end = index
                while end < chars.count, chars[end] == "`" { end += 1 }
                let count = end - index
                if openTicks == 0 {
                    openTicks = count
                } else if count == openTicks {
                    openTicks = 0
                }
                result.append(String(repeating: " ", count: count))
                index = end
            } else {
                result.append(openTicks > 0 ? " " : chars[index])
                index += 1
            }
        }
        return result
    }

    private func citedTests(in repository: Repository, documents: [String]) -> [Finding] {
        guard documents.contains(where: {
            guard let text = repository.text($0) else { return false }
            return text.contains("`test") || text.contains("Tests.")
        }) else { return [] }
        let names = DocumentsCheck.testNames(in: repository)
        guard let regex = try? NSRegularExpression(
            pattern: #"`([A-Za-z][A-Za-z0-9_]*Tests)\.(test[A-Za-z0-9_]+)`|`(test[A-Za-z][A-Za-z0-9_]*)`"#
        ) else { return [] }

        var findings: [Finding] = []
        for path in documents {
            var inFence = false
            for (number, line) in repository.lines(path) {
                let trimmed = line.trimmingCharacters(in: .whitespaces)
                if trimmed.hasPrefix("```") || trimmed.hasPrefix("~~~") {
                    inFence.toggle()
                    continue
                }
                guard !inFence else { continue }

                let range = NSRange(line.startIndex..<line.endIndex, in: line)
                for match in regex.matches(in: line, range: range) {
                    let citedClass = Range(match.range(at: 1), in: line).map { String(line[$0]) }
                    let method = Range(match.range(at: 2), in: line).map { String(line[$0]) }
                        ?? Range(match.range(at: 3), in: line).map { String(line[$0]) }
                    guard let method else { continue }
                    guard let owners = names[method], !owners.isEmpty else {
                        findings.append(Finding(
                            path: path, line: number,
                            message: "cites a missing test: \(method)",
                            fix: "cite a live method under `Tests/**` as `Class.\(method)`, or drop the citation"
                        ))
                        continue
                    }
                    if let citedClass, !owners.contains(citedClass) {
                        let actual = owners.sorted()
                        let ownerList = actual.joined(separator: ", ")
                        let suggestion = actual.map { "`\($0).\(method)`" }.joined(separator: " or ")
                        findings.append(Finding(
                            path: path, line: number,
                            message: "\(method) is in \(ownerList), not \(citedClass)",
                            fix: "cite \(suggestion)"
                        ))
                    }
                }
            }
        }
        return findings
    }

    private static let testClassPattern = try? NSRegularExpression(
        pattern: #"^(?:@[A-Za-z_][A-Za-z0-9_]*(?:\([^)]*\))?\s+)*(?:(?:public|internal|private|fileprivate)\s+)?(?:final\s+)?class\s+([A-Za-z_][A-Za-z0-9_]*)"#
    )
    private static let testStructPattern = try? NSRegularExpression(
        pattern: #"^(?:@[A-Za-z_][A-Za-z0-9_]*(?:\([^)]*\))?\s+)*(?:(?:public|internal|private|fileprivate)\s+)?struct\s+([A-Za-z_][A-Za-z0-9_]*)"#
    )
    private static let testExtensionPattern = try? NSRegularExpression(
        pattern: #"^(?:@[A-Za-z_][A-Za-z0-9_]*(?:\([^)]*\))?\s+)*(?:(?:public|internal|private|fileprivate)\s+)?extension\s+([A-Za-z_][A-Za-z0-9_]*Tests)\b"#
    )
    private static let testFuncPattern = try? NSRegularExpression(
        pattern: #"^(?:@[A-Za-z_][A-Za-z0-9_]*(?:\([^)]*\))?\s+)*(?:(?:public|internal|private|fileprivate)\s+)?(?:static\s+)?func\s+([A-Za-z_][A-Za-z0-9_]*)"#
    )

    static func testNames(in repository: Repository) -> [String: Set<String>] {
        var result: [String: Set<String>] = [:]
        for path in repository.paths(withExtension: "swift", under: "Tests")
            + repository.paths(withExtension: "swift", under: ".harness/Tests") {
            let source = repository.scan(path)?.structure ?? repository.text(path) ?? ""
            var braceDepth = 0
            var scopeStack: [(name: String, openDepth: Int)] = []
            var pendingScope: String?
            var pendingSuite = false
            var pendingTest = false

            for rawLine in source.split(separator: "\n", omittingEmptySubsequences: false) {
                let line = String(rawLine)
                let text = line.trimmingCharacters(in: .whitespaces)
                if text.isEmpty { continue }

                if let className = firstCapture(in: text, using: testClassPattern) {
                    if braceDepth == 0 || pendingSuite || text.contains("@Suite") || className.hasSuffix("Tests") {
                        pendingScope = className
                    }
                    pendingSuite = false
                    pendingTest = false
                } else if let structName = firstCapture(in: text, using: testStructPattern) {
                    if pendingSuite || text.contains("@Suite") || structName.hasSuffix("Tests") {
                        pendingScope = structName
                    }
                    pendingSuite = false
                    pendingTest = false
                } else if let extensionName = firstCapture(in: text, using: testExtensionPattern) {
                    pendingScope = extensionName
                    pendingSuite = false
                    pendingTest = false
                } else if let funcName = firstCapture(in: text, using: testFuncPattern) {
                    let isTestMethod = funcName.hasPrefix("test") || pendingTest || text.contains("@Test")
                    if isTestMethod,
                       let activeScope = scopeStack.last,
                       braceDepth == activeScope.openDepth,
                       !funcName.isEmpty {
                        result[funcName, default: []].insert(activeScope.name)
                    }
                    pendingSuite = false
                    pendingTest = false
                } else if text.hasPrefix("@Suite") {
                    pendingSuite = true
                } else if text.hasPrefix("@Test") {
                    pendingTest = true
                } else if !text.hasPrefix("@") {
                    pendingSuite = false
                    pendingTest = false
                }

                updateBraces(in: line, braceDepth: &braceDepth, pendingScope: &pendingScope, scopeStack: &scopeStack)
            }
        }
        return result
    }

    private static func updateBraces(
        in line: String,
        braceDepth: inout Int,
        pendingScope: inout String?,
        scopeStack: inout [(name: String, openDepth: Int)]
    ) {
        for character in line {
            if character == "{" {
                braceDepth += 1
                if let name = pendingScope {
                    scopeStack.append((name, braceDepth))
                    pendingScope = nil
                }
            } else if character == "}" {
                braceDepth = max(0, braceDepth - 1)
                while let top = scopeStack.last, braceDepth < top.openDepth {
                    scopeStack.removeLast()
                }
            }
        }
    }

    private static func firstCapture(in text: String, using regex: NSRegularExpression?) -> String? {
        guard let regex else { return nil }
        let range = NSRange(text.startIndex..<text.endIndex, in: text)
        guard let match = regex.firstMatch(in: text, range: range),
              let capture = Range(match.range(at: 1), in: text) else { return nil }
        return String(text[capture])
    }
}
