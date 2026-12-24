import Foundation

public struct LayerImportsCheck: HarnessCheck {
    public init() {}

    public let id = "layers"
    public let scopes = ["Sources", "docs/ARCHITECTURE.md", "Package.swift"]

    public static let allowedExternalPackages: Set<String> = []
    private static let sqliteModules: Set<String> = ["SQLite3", "SQLite"]

    struct Row {
        let internalDependencies: Set<String>
        let platformImports: Set<String>
    }

    struct Table {
        var rows: [String: Row] = [:]
        var exceptions: [String: Set<String>] = [:]
    }

    struct Package {
        var targets: [String: Set<String>] = [:]
        var findings: [Finding] = []
    }

    public func run(in repository: Repository, paths: [String]) -> [Finding] {
        let parsed = parseDocument(in: repository)
        var findings = parsed.findings
        guard let table = parsed.table else { return findings }

        if let package = parsePackage(in: repository) {
            findings += package.findings
            findings += compare(table: table, package: package)
        } else {
            findings += [Finding(
                path: "Package.swift",
                message: "Package.swift is missing, so the target graph cannot be checked",
                fix: "restore Package.swift with the product targets listed in docs/ARCHITECTURE.md §2"
            )]
        }

        let selected = selectedFiles(
            in: repository, paths: paths, extensions: ["swift"], under: "Sources"
        )
        var unknownModules: Set<String> = []

        for path in selected {
            guard let module = moduleName(for: path) else { continue }
            guard let row = table.rows[module] else {
                unknownModules.insert(module)
                continue
            }
            let code = repository.scan(path)?.structure ?? ""

            for (number, line) in code.split(separator: "\n", omittingEmptySubsequences: false).enumerated() {
                for imported in importNames(in: String(line)) {
                    if module == "Stat3UI", LayerImportsCheck.sqliteModules.contains(imported) {
                        findings.append(Finding(
                            path: path, line: number + 1,
                            message: "Stat3UI must not import \(imported); it runs no SQL",
                            fix: "go through `Stat3Store`'s API; a view never opens a database"
                        ))
                        continue
                    }
                    if imported.hasPrefix("Stat3") {
                        guard !row.internalDependencies.contains(imported) else { continue }
                    } else {
                        guard !row.platformImports.contains(imported) else { continue }
                    }
                    if table.exceptions[path]?.contains(imported) == true { continue }

                    findings.append(Finding(
                        path: path, line: number + 1,
                        message: "\(module) must not import \(imported)",
                        fix: "remove the import, move the code into an allowed layer, or add `\(imported)` to the `\(module)` row in docs/ARCHITECTURE.md §2"
                    ))
                }
            }
        }

        for module in unknownModules.sorted() {
            findings.append(Finding(
                path: "docs/ARCHITECTURE.md",
                message: "target \(module) has no row in the layer table",
                fix: "add `| `\(module)` | — | `Foundation` |` under the table in §2, listing the imports it really needs"
            ))
        }
        return findings
    }

    private func parseDocument(in repository: Repository) -> (table: Table?, findings: [Finding]) {
        let path = "docs/ARCHITECTURE.md"
        guard repository.text(path) != nil else {
            return (nil, [Finding(
                path: path,
                message: "the architecture document is missing, so the layer table cannot be read",
                fix: "restore docs/ARCHITECTURE.md with §2 and its layer table"
            )])
        }

        let lines = repository.lines(path)
        guard let sectionIndex = lines.firstIndex(where: { isSectionTwo($0.text) }) else {
            return (nil, [Finding(
                path: path,
                message: "section `## 2` is missing, so the layer table cannot be located",
                fix: "add `## 2. Layers and module graph` with the layer table under it"
            )])
        }
        let sectionEnd = lines[(sectionIndex + 1)...].firstIndex(where: {
            $0.text.trimmingCharacters(in: .whitespaces).hasPrefix("## ")
        }) ?? lines.count

        guard let headerIndex = (sectionIndex..<sectionEnd).first(where: {
            isLayerHeader(lines[$0].text)
        }) else {
            return (nil, [Finding(
                path: path,
                message: "§2 has no layer table; expected the header `| Target | Internal dependencies | Platform imports |`",
                fix: "add that header under `## 2. Layers and module graph`, one row per target, e.g. `| `Stat3Model` | — | `Foundation` |`"
            )])
        }

        var table = Table()
        var findings: [Finding] = []
        let separatorIndex = headerIndex + 1
        let hasSeparator = separatorIndex < sectionEnd
            && isSeparatorRow(lines[separatorIndex].text)
        if !hasSeparator {
            findings.append(Finding(
                path: path, line: lines[headerIndex].number,
                message: "the layer table header is not followed immediately by `| --- | --- | --- |`",
                fix: "put the separator on the line directly under the header so Markdown renders a table"
            ))
        }

        var index = hasSeparator ? headerIndex + 2 : headerIndex + 1
        var rows = 0
        while index < sectionEnd {
            let line = lines[index]
            let trimmed = line.text.trimmingCharacters(in: .whitespaces)
            guard trimmed.hasPrefix("|") else { break }
            let cells = tableCells(trimmed)
            if cells.allSatisfy({ isSeparator($0) }) {
                index += 1
                continue
            }
            guard cells.count == 3 else {
                findings.append(Finding(
                    path: path, line: line.number,
                    message: "layer table row is malformed: \(trimmed)",
                    fix: "write `| `Target` | `Stat3Dep`, … or — | `Foundation`, … |`; every row has exactly three cells"
                ))
                index += 1
                continue
            }

            let target = unquote(cells[0])
            guard target.range(of: #"^[A-Za-z][A-Za-z0-9]*$"#, options: .regularExpression) != nil else {
                findings.append(Finding(
                    path: path, line: line.number,
                    message: "layer table target `\(target)` is not a module name",
                    fix: "name the SwiftPM target without backticks around the pipes, e.g. `Stat3Model`"
                ))
                index += 1
                continue
            }

            guard let internalDependencies = parseList(cells[1]),
                  let platformImports = parseList(cells[2]) else {
                findings.append(Finding(
                    path: path, line: line.number,
                    message: "layer table row for \(target) has an empty or malformed import cell",
                    fix: "write `—` for no imports, or a comma-separated list of module names"
                ))
                index += 1
                continue
            }

            for dependency in internalDependencies where !dependency.hasPrefix("Stat3") {
                findings.append(Finding(
                    path: path, line: line.number,
                    message: "\(target) lists `\(dependency)` as an internal dependency, but it is not a Stat3 target",
                    fix: "move `\(dependency)` to the platform imports cell"
                ))
            }
            for platform in platformImports where platform.hasPrefix("Stat3") {
                findings.append(Finding(
                    path: path, line: line.number,
                    message: "\(target) lists `\(platform)` as a platform import, but it is a Stat3 target",
                    fix: "move `\(platform)` to the internal dependencies cell"
                ))
            }
            if table.rows[target] != nil {
                findings.append(Finding(
                    path: path, line: line.number,
                    message: "the layer table defines \(target) more than once",
                    fix: "merge the rows; one target has one row"
                ))
            } else {
                table.rows[target] = Row(
                    internalDependencies: internalDependencies,
                    platformImports: platformImports
                )
            }
            rows += 1
            index += 1
        }

        if rows == 0 {
            findings.append(Finding(
                path: path, line: lines[headerIndex].number,
                message: "the layer table has no target rows",
                fix: "add one row per target, starting with `| `Stat3Model` | — | `Foundation` |`"
            ))
        }

        let exceptions = parseExceptions(
            in: repository, section: sectionIndex..<sectionEnd, findings: &findings
        )
        table.exceptions = exceptions
        return (table, findings)
    }

    private func isSectionTwo(_ line: String) -> Bool {
        line.trimmingCharacters(in: .whitespaces).range(
            of: #"^##\s+2(?:[.\s]|$)"#, options: .regularExpression
        ) != nil
    }

    private func parseExceptions(
        in repository: Repository,
        section: Range<Int>,
        findings: inout [Finding]
    ) -> [String: Set<String>] {
        let path = "docs/ARCHITECTURE.md"
        let lines = repository.lines(path)
        guard let headerIndex = section.first(where: { isExceptionHeader(lines[$0].text) }) else {
            return [:]
        }

        var result: [String: Set<String>] = [:]
        var index = headerIndex + 1
        let hasSeparator = index < section.upperBound && isSeparatorRow(lines[index].text)
        if !hasSeparator {
            findings.append(Finding(
                path: path, line: lines[headerIndex].number,
                message: "the import-exception header is not followed immediately by a separator row",
                fix: "add `| --- | --- | --- |` under the header"
            ))
        } else {
            index += 1
        }

        while index < section.upperBound {
            let line = lines[index]
            let trimmed = line.text.trimmingCharacters(in: .whitespaces)
            guard trimmed.hasPrefix("|") else { break }
            let cells = tableCells(trimmed)
            if cells.allSatisfy({ isSeparator($0) }) {
                index += 1
                continue
            }
            guard cells.count == 3 else {
                findings.append(Finding(
                    path: path, line: line.number,
                    message: "import-exception row is malformed: \(trimmed)",
                    fix: "write `| `Sources/Module/File.swift` | `Import` | why the exception is narrow |`"
                ))
                index += 1
                continue
            }
            let file = unquote(cells[0])
            let importName = unquote(cells[1])
            guard file.contains("/"), file.hasSuffix(".swift"),
                  importName.range(of: #"^[A-Za-z_][A-Za-z0-9_]*$"#, options: .regularExpression) != nil else {
                findings.append(Finding(
                    path: path, line: line.number,
                    message: "import-exception row names `\(file)` and `\(importName)`, which are not a file and an import",
                    fix: "write `| `Sources/Module/File.swift` | `Import` | why the exception is narrow |`"
                ))
                index += 1
                continue
            }
            result[file, default: []].insert(importName)
            index += 1
        }
        return result
    }

    private func compare(table: Table, package: Package) -> [Finding] {
        var findings: [Finding] = []
        let tableTargets = Set(table.rows.keys)
        let packageTargets = Set(package.targets.keys)

        for target in packageTargets.subtracting(tableTargets).sorted() {
            findings.append(Finding(
                path: "docs/ARCHITECTURE.md",
                message: "Package.swift target \(target) has no row in §2",
                fix: "add a row for `\(target)` and the imports it really needs"
            ))
        }
        for target in tableTargets.subtracting(packageTargets).sorted() {
            findings.append(Finding(
                path: "Package.swift",
                message: "§2 lists target \(target), but Package.swift has no such target",
                fix: "add the target to Package.swift, or delete its row from §2"
            ))
        }
        for target in tableTargets.intersection(packageTargets).sorted() {
            let documented = table.rows[target]?.internalDependencies ?? []
            let declared = (package.targets[target] ?? []).filter {
                packageTargets.contains($0) || $0.hasPrefix("Stat3")
            }
            guard documented != declared else { continue }
            let expected = documented.sorted().joined(separator: ", ")
            let actual = declared.sorted().joined(separator: ", ")
            findings.append(Finding(
                path: "docs/ARCHITECTURE.md",
                message: "§2 says \(target) depends on [\(expected)], but Package.swift declares [\(actual)]",
                fix: "make the internal-dependency cell and Package.swift's `dependencies:` list agree"
            ))
        }
        return findings
    }

    private func parsePackage(in repository: Repository) -> Package? {
        guard repository.text("Package.swift") != nil else { return nil }
        guard let scan = repository.scan("Package.swift") else { return nil }
        var package = Package()
        package.findings += externalDependencyFindings(in: scan)
        let structureChars = Array(scan.structure)
        let codeChars = Array(scan.code)
        var index = 0
        while index < structureChars.count {
            guard structureChars[index] == ".",
                  let declaration = targetDeclaration(at: index, in: structureChars) else {
                index += 1
                continue
            }
            let closeParen = matchingCloseParen(from: declaration.openParen, in: structureChars)
            if declaration.isTestTarget {
                index = closeParen + 1
                continue
            }
            let block = String(codeChars[index...closeParen])
            guard let name = firstMatch(#"name:\s*"([^"]+)""#, in: block) else {
                package.findings.append(Finding(
                    path: "Package.swift",
                    message: "a product target declaration has no `name:`",
                    fix: "declare `.target(name: \"Stat3Model\")` with a concrete name"
                ))
                index = closeParen + 1
                continue
            }
            var dependencies: Set<String> = []
            if let list = firstMatch(#"dependencies:\s*\[([^\]]*)\]"#, in: block) {
                dependencies = Set(matches(#""([^"]+)""#, in: list))
            }
            package.targets[name] = dependencies
            index = closeParen + 1
        }
        return package
    }

    private func targetDeclaration(
        at dotIndex: Int,
        in chars: [Character]
    ) -> (openParen: Int, isTestTarget: Bool)? {
        let candidates: [(keyword: String, isTestTarget: Bool)] = [
            ("executableTarget", false),
            ("target", false),
            ("testTarget", true),
        ]
        for candidate in candidates {
            let start = dotIndex + 1
            let word = Array(candidate.keyword)
            guard start + word.count <= chars.count else { continue }
            var matched = true
            for offset in 0..<word.count where chars[start + offset] != word[offset] {
                matched = false
                break
            }
            guard matched else { continue }
            var cursor = start + word.count
            while cursor < chars.count, chars[cursor].isWhitespace || chars[cursor].isNewline {
                cursor += 1
            }
            if cursor < chars.count, chars[cursor] == "(" {
                return (cursor, candidate.isTestTarget)
            }
        }
        return nil
    }

    private func matchingCloseParen(from openParen: Int, in chars: [Character]) -> Int {
        var depth = 0
        var cursor = openParen
        while cursor < chars.count {
            if chars[cursor] == "(" {
                depth += 1
            } else if chars[cursor] == ")" {
                depth -= 1
                if depth == 0 { return cursor }
            }
            cursor += 1
        }
        return max(openParen, chars.count - 1)
    }

    private func externalDependencyFindings(in scan: SwiftScan) -> [Finding] {
        var findings: [Finding] = []
        var reportedLines: Set<Int> = []
        let structureChars = Array(scan.structure)
        let codeChars = Array(scan.code)
        var parenDepth = 0
        var bracketDepth = 0
        var line = 1
        var index = 0

        while index < structureChars.count {
            let char = structureChars[index]
            if char == "\n" {
                line += 1
                index += 1
                continue
            }
            if char == "(" {
                parenDepth += 1
                index += 1
                continue
            }
            if char == ")" {
                parenDepth = max(0, parenDepth - 1)
                index += 1
                continue
            }
            if char == "[" {
                bracketDepth += 1
                index += 1
                continue
            }
            if char == "]" {
                bracketDepth = max(0, bracketDepth - 1)
                index += 1
                continue
            }

            if parenDepth == 1, bracketDepth == 0,
               matchesWord("dependencies", at: index, in: structureChars) {
                var cursor = index + "dependencies".count
                while cursor < structureChars.count,
                      structureChars[cursor].isWhitespace || structureChars[cursor].isNewline {
                    cursor += 1
                }
                if cursor < structureChars.count, structureChars[cursor] == ":" {
                    cursor += 1
                    while cursor < structureChars.count,
                          structureChars[cursor].isWhitespace || structureChars[cursor].isNewline {
                        cursor += 1
                    }
                    if cursor < structureChars.count, structureChars[cursor] == "[" {
                        let listStart = cursor + 1
                        var listDepth = 1
                        var listCursor = listStart
                        while listCursor < structureChars.count, listDepth > 0 {
                            if structureChars[listCursor] == "[" { listDepth += 1 }
                            else if structureChars[listCursor] == "]" { listDepth -= 1 }
                            listCursor += 1
                        }
                        let listEnd = listDepth == 0 ? listCursor - 1 : listCursor
                        let body = String(codeChars[listStart..<listEnd])
                            .trimmingCharacters(in: .whitespacesAndNewlines)
                        if !body.isEmpty {
                            let specs = matches(#""([^"]+)""#, in: body)
                            let unauthorized = specs.isEmpty
                                ? [body]
                                : specs.filter { !LayerImportsCheck.allowedExternalPackages.contains($0) }
                            if !unauthorized.isEmpty {
                                let depLine = lineForOffset(listStart, in: codeChars, body: body)
                                reportedLines.insert(depLine)
                                findings.append(Finding(
                                    path: "Package.swift",
                                    line: depLine,
                                    message: "unauthorized external SwiftPM dependency in top-level `dependencies:`",
                                    fix: "remove the external package dependency, or justify it in Package.swift and add it to LayerImportsCheck.allowedExternalPackages"
                                ))
                            }
                        }
                        while index < listCursor {
                            if structureChars[index] == "\n" { line += 1 }
                            index += 1
                        }
                        continue
                    }
                }
            }
            index += 1
        }

        let codeLines = scan.code.split(separator: "\n", omittingEmptySubsequences: false)
        for packageLine in SwiftSource.lineNumbers(containing: ".package(", in: scan.structure)
        where !reportedLines.contains(packageLine) {
            let lineText = packageLine > 0 && packageLine <= codeLines.count
                ? String(codeLines[packageLine - 1])
                : ""
            let specs = matches(#""([^"]+)""#, in: lineText)
            if specs.isEmpty || specs.contains(where: { !LayerImportsCheck.allowedExternalPackages.contains($0) }) {
                findings.append(Finding(
                    path: "Package.swift",
                    line: packageLine,
                    message: "unauthorized external SwiftPM dependency `.package(...)` in Package.swift",
                    fix: "remove the external package dependency, or justify it in Package.swift and add it to LayerImportsCheck.allowedExternalPackages"
                ))
            }
        }
        return findings
    }

    private func matchesWord(_ word: String, at index: Int, in chars: [Character]) -> Bool {
        let target = Array(word)
        guard index + target.count <= chars.count else { return false }
        if index > 0, chars[index - 1].isLetter || chars[index - 1].isNumber || chars[index - 1] == "_" {
            return false
        }
        for offset in 0..<target.count where chars[index + offset] != target[offset] {
            return false
        }
        let end = index + target.count
        if end < chars.count, chars[end].isLetter || chars[end].isNumber || chars[end] == "_" {
            return false
        }
        return true
    }

    private func lineForOffset(_ start: Int, in chars: [Character], body: String) -> Int {
        var cursor = start
        while cursor < chars.count, chars[cursor].isWhitespace || chars[cursor].isNewline {
            cursor += 1
        }
        var line = 1
        for pos in 0..<min(cursor, chars.count) where chars[pos] == "\n" {
            line += 1
        }
        return line
    }

    private func firstMatch(_ pattern: String, in text: String) -> String? {
        guard let regex = try? NSRegularExpression(pattern: pattern) else { return nil }
        let range = NSRange(text.startIndex..<text.endIndex, in: text)
        guard let match = regex.firstMatch(in: text, range: range),
              let value = Range(match.range(at: 1), in: text) else { return nil }
        return String(text[value])
    }

    private func matches(_ pattern: String, in text: String) -> [String] {
        guard let regex = try? NSRegularExpression(pattern: pattern) else { return [] }
        let range = NSRange(text.startIndex..<text.endIndex, in: text)
        return regex.matches(in: text, range: range).compactMap {
            Range($0.range(at: 1), in: text).map { String(text[$0]) }
        }
    }

    private func isLayerHeader(_ line: String) -> Bool {
        let cells = tableCells(line.trimmingCharacters(in: .whitespaces))
        guard cells.count == 3 else { return false }
        return unquote(cells[0]).lowercased() == "target"
            && unquote(cells[1]).lowercased() == "internal dependencies"
            && unquote(cells[2]).lowercased() == "platform imports"
    }

    private func isExceptionHeader(_ line: String) -> Bool {
        let cells = tableCells(line.trimmingCharacters(in: .whitespaces))
        guard cells.count == 3 else { return false }
        return unquote(cells[0]).lowercased() == "file"
            && unquote(cells[1]).lowercased() == "import"
    }

    private func isSeparatorRow(_ line: String) -> Bool {
        let cells = tableCells(line.trimmingCharacters(in: .whitespaces))
        return cells.count == 3 && cells.allSatisfy { isSeparator($0) }
    }

    private func tableCells(_ line: String) -> [String] {
        var body = line
        if body.hasPrefix("|") { body.removeFirst() }
        if body.hasSuffix("|") { body.removeLast() }
        return body.split(separator: "|", omittingEmptySubsequences: false)
            .map { $0.trimmingCharacters(in: .whitespaces) }
    }

    private func parseList(_ cell: String) -> Set<String>? {
        let value = unquote(cell.trimmingCharacters(in: .whitespaces))
        if value.isEmpty { return nil }
        if ["—", "–", "-", "none"].contains(value.lowercased()) { return [] }
        var result: Set<String> = []
        for part in value.split(separator: ",") {
            let name = unquote(part.trimmingCharacters(in: .whitespaces))
            guard !name.isEmpty,
                  name.range(of: #"^[A-Za-z_][A-Za-z0-9_]*$"#, options: .regularExpression) != nil
            else { return nil }
            result.insert(name)
        }
        return result
    }

    private func isSeparator(_ cell: String) -> Bool {
        let value = unquote(cell.trimmingCharacters(in: .whitespaces))
        return value.range(of: #"^:?-{2,}:?$"#, options: .regularExpression) != nil
    }

    private func unquote(_ value: String) -> String {
        value.trimmingCharacters(in: CharacterSet(charactersIn: " `"))
    }

    private func moduleName(for path: String) -> String? {
        let parts = path.split(separator: "/")
        guard parts.count > 2, parts[0] == "Sources" else { return nil }
        return String(parts[1])
    }

    private static let importPattern = try? NSRegularExpression(
        pattern: #"^\s*(?:(?:@[A-Za-z_][A-Za-z0-9_]*(?:\([^)]*\))?|(?:public|package|internal|fileprivate|private))\s+)*import\s+(?:(?:class|struct|enum|protocol|func|var|let|typealias|actor)\s+)?([A-Za-z_][A-Za-z0-9_]*)"#
    )

    private func importNames(in line: String) -> [String] {
        line.split(separator: ";").compactMap { importName(in: String($0)) }
    }

    private func importName(in statement: String) -> String? {
        guard let expression = LayerImportsCheck.importPattern else { return nil }
        let range = NSRange(statement.startIndex..<statement.endIndex, in: statement)
        guard let match = expression.firstMatch(in: statement, range: range),
              let imported = Range(match.range(at: 1), in: statement) else { return nil }
        return String(statement[imported])
    }
}
