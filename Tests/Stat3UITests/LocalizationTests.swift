import XCTest
@testable import Stat3UI
import Stat3Charts
import Stat3Model

@MainActor
final class LocalizationTests: XCTestCase {
    private func assertKeysExistInBothLanguages(_ keys: some Sequence<String>, file: StaticString = #filePath, line: UInt = #line) throws {
        for language in ResolvedLanguage.allCases {
            let table = try XCTUnwrap(L10n.tables[language], file: file, line: line)
            for key in keys { XCTAssertNotNil(table[key], "\(language.rawValue) is missing \(key)", file: file, line: line) }
        }
    }

    func testLocaleTablesHaveIdenticalKeys() throws {
        XCTAssertEqual(Set(try XCTUnwrap(L10n.tables[.english]).keys), Set(try XCTUnwrap(L10n.tables[.simplifiedChinese]).keys))
    }

    func testEveryReferencedKeyExistsInBothLanguages() throws {
        let keys = try scannedSourceKeys().union(dynamicRuntimeKeys())
        XCTAssertFalse(keys.isEmpty)
        try assertKeysExistInBothLanguages(keys.sorted())
    }

    func testCatalogHasNoDeadKeys() throws {
        var referenced = try allSourceDottedLiterals().union(dynamicRuntimeKeys())
        for key in Array(referenced) {
            referenced.insert("\(key).one")
            referenced.insert("\(key).other")
        }
        for language in ResolvedLanguage.allCases {
            let dead = Set(try XCTUnwrap(L10n.tables[language]).keys).subtracting(referenced).sorted()
            XCTAssertTrue(dead.isEmpty, "\(language.rawValue) has unreferenced keys: \(dead)")
        }
    }

    func testTheNetworkPairUsesTheReferencesUploadAndDownloadWords() throws {
        let chinese = try XCTUnwrap(L10n.tables[.simplifiedChinese]), english = try XCTUnwrap(L10n.tables[.english])
        XCTAssertEqual([chinese["metric.network.transmit"], chinese["metric.network.receive"], english["metric.network.transmit"], english["metric.network.receive"]],
                       ["\u{4E0A}\u{4F20}", "\u{4E0B}\u{8F7D}", "Upload", "Download"])
    }

    func testEveryBuiltinDisplayKeyExistsInBothLanguages() throws {
        var keys = Set<String>()
        for metric in BuiltinMetrics.all {
            let d = metric.display
            for item in [d.title, d.shortTitle, d.groupTitle].compactMap({ $0 }) + d.components.map(\.title) {
                if case .localized(let key) = item { keys.insert(key.rawValue) }
            }
        }
        try assertKeysExistInBothLanguages(keys)
    }

    func testEveryPanelRowTitleExistsInBothLanguages() throws {
        let keys = Set(PopupModule.allCases.flatMap { PanelCatalog.rows(for: $0) }.compactMap { if case .localized(let key) = $0.title { key.rawValue } else { nil } })
        try assertKeysExistInBothLanguages(keys)
    }

    func testHistoryWindowTitlesResolve() {
        let localization = L10n(language: .english)
        for window in HistoryWindow.allCases { XCTAssertNotEqual(localization.text(window.titleKey), window.titleKey.rawValue) }
    }

    private var sourcesRoot: URL {
        URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .appendingPathComponent("Sources")
    }

    private func sourceFiles(withExtension ext: String) -> [URL] {
        FileManager.default.enumerator(at: sourcesRoot, includingPropertiesForKeys: nil)?
            .compactMap { $0 as? URL }
            .filter {
                $0.pathExtension == ext
                    && $0.lastPathComponent != "en.json"
                    && $0.lastPathComponent != "zh-Hans.json"
            } ?? []
    }

    private func scannedSourceKeys() throws -> Set<String> {
        let keyGroup = #"([a-z][a-zA-Z0-9_-]*(?:\.[a-zA-Z0-9_-]+)+)"#
        let swiftPatterns = try [
            #"\btext\(\s*""# + keyGroup + #"""#,
            #"\.(?:localized|counted)\(\s*""# + keyGroup + #"""#,
            #"LocalizationKey\(\s*(?:(?:rawValue|stringLiteral)\s*:\s*)?""# + keyGroup + #"""#,
        ].map { try NSRegularExpression(pattern: $0) }
        let jsonPattern = try NSRegularExpression(pattern: #""titleKey"\s*:\s*""# + keyGroup + #"""#)

        var keys = Set<String>()
        for url in sourceFiles(withExtension: "swift") {
            let source = try String(contentsOf: url, encoding: .utf8)
            let range = NSRange(source.startIndex..<source.endIndex, in: source)
            for pattern in swiftPatterns {
                for match in pattern.matches(in: source, range: range) {
                    if let keyRange = Range(match.range(at: 1), in: source) {
                        keys.insert(String(source[keyRange]))
                    }
                }
            }
        }
        for url in sourceFiles(withExtension: "json") {
            let source = try String(contentsOf: url, encoding: .utf8)
            let range = NSRange(source.startIndex..<source.endIndex, in: source)
            for match in jsonPattern.matches(in: source, range: range) {
                if let keyRange = Range(match.range(at: 1), in: source) {
                    keys.insert(String(source[keyRange]))
                }
            }
        }
        return keys
    }

    private func allSourceDottedLiterals() throws -> Set<String> {
        let pattern = try NSRegularExpression(pattern: #""([a-z][a-zA-Z0-9_-]*(?:\.[a-zA-Z0-9_-]+)+)""#)
        var literals = Set<String>()
        for ext in ["swift", "json"] {
            for url in sourceFiles(withExtension: ext) {
                let source = try String(contentsOf: url, encoding: .utf8)
                for line in source.split(separator: "\n", omittingEmptySubsequences: false) {
                    let trimmed = line.drop(while: { $0 == " " || $0 == "\t" })
                    if trimmed.hasPrefix("//") { continue }
                    let lineString = String(line)
                    let range = NSRange(lineString.startIndex..<lineString.endIndex, in: lineString)
                    for match in pattern.matches(in: lineString, range: range) {
                        if let keyRange = Range(match.range(at: 1), in: lineString) {
                            literals.insert(String(lineString[keyRange]))
                        }
                    }
                }
            }
        }
        return literals
    }

    private func dynamicRuntimeKeys() -> Set<String> {
        var keys = Set<String>()
        for page in SettingsWindowController.Page.allCases { keys.insert(page.titleKey.rawValue) }
        for mode in AppearanceMode.allCases { keys.insert(mode.titleKey.rawValue) }
        for edge in EdgeStripEdge.allCases {
            keys.insert(edge.titleKey.rawValue)
            keys.insert("settings.overview.edge\(edge.rawValue.capitalized)")
        }
        for style in DockIconStyle.allCases { keys.insert(style.titleKey.rawValue) }
        for display in EdgeStripDisplay.allCases { keys.insert(display.titleKey.rawValue) }
        for metric in DockIconMetric.allCases { keys.insert(metric.titleKey.rawValue) }
        for interval in SampleInterval.allCases { keys.insert(interval.titleKey.rawValue) }
        for mode in PopupNavigationMode.allCases { keys.insert(mode.titleKey.rawValue) }
        for spacing in MenuBarSpacing.allCases { keys.insert(spacing.titleKey.rawValue) }
        for beat in EdgeDemoBeat.allCases { keys.insert(beat.titleKey.rawValue) }
        for slot in ToolSlot.allCases { keys.insert(slot.titleKey.rawValue) }
        for language in AppLanguage.allCases { keys.insert(language.titleKey.rawValue) }
        for style in ChartStyle.allCases { keys.insert(style.titleKey.rawValue) }
        for theme in ColorTheme.allCases {
            keys.insert(theme.titleKey.rawValue)
            keys.insert(theme.descriptionKey.rawValue)
        }
        for graph in MirroredGraphStyle.allCases { keys.insert(graph.titleKey.rawValue) }
        for placement in DiskActivityPlacement.allCases { keys.insert(placement.titleKey.rawValue) }
        for sort in ProcessSample.DiskProcessSort.allCases { keys.insert(sort.titleKey.rawValue) }
        for window in HistoryWindow.allCases {
            keys.insert(window.titleKey.rawValue)
            keys.insert(window.selectorKey.rawValue)
        }
        for mode in NetworkBandwidthMode.allCases { keys.insert(mode.titleKey.rawValue) }
        for mode in SensorsDisplayMode.allCases { keys.insert(mode.titleKey.rawValue) }
        for volumeClass in VolumeClass.allCases { keys.insert(volumeClass.titleKey.rawValue) }
        for mode in MenuBarMode.allCases { if let key = mode.titleKey { keys.insert(key.rawValue) } }
        for format in BandwidthFormat.allCases { keys.insert(format.titleKey.rawValue) }
        for unit in SpaceUnit.allCases { keys.insert(unit.titleKey.rawValue) }
        for unit in TemperatureUnit.allCases { keys.insert(unit.titleKey.rawValue) }
        for token in ["core", "state", "volume", "interface", "sensor", "fan", "component"] {
            keys.insert("settings.diagnostics.dimension.\(token)")
        }
        for metric in BuiltinMetrics.all {
            if case .localized(let key)? = metric.display.groupTitle { keys.insert(key.rawValue) }
        }
        return keys
    }

    func testFactoryTitlesExistInBothLanguages() throws {
        for layout in Configuration.factory.layouts {
            for card in layout.cards {
                guard case .localized(let key)? = card.primaryChart?.title ?? card.title else { continue }
                for language in ResolvedLanguage.allCases {
                    let table = try XCTUnwrap(L10n.tables[language])
                    XCTAssertNotNil(table[key.rawValue], "\(language.rawValue) is missing \(key.rawValue)")
                }
            }
        }
    }

    func testLanguageResolution() {
        let localization = L10n(language: .english)
        XCTAssertEqual(localization.resolved, .english)
        XCTAssertEqual(localization.text("menu.cpu"), "CPU")

        localization.language = .simplifiedChinese
        XCTAssertEqual(localization.resolved, .simplifiedChinese)
        XCTAssertEqual(localization.text("popup.memory"), "\u{5185}\u{5B58}")
    }

    /// A template with two or more arguments must use positional specifiers (`%1$@`), so a language
    /// may reorder them without silently printing the arguments in the wrong places.
    func testFormatStringsUsePositionalArguments() throws {
        for language in ResolvedLanguage.allCases {
            let table = try XCTUnwrap(L10n.tables[language])
            for (key, value) in table {
                // Any printf conversion: `%%` is a literal percent sign and has no letter.
                let placeholders = value.matches(of: #/%(?:\d+\$)?[-+0-9.#]*[a-zA-Z@]/#)
                guard placeholders.count > 1 else { continue }
                let allPositional = placeholders.allSatisfy { $0.output.contains("$") }
                XCTAssertTrue(allPositional, "\(language.rawValue) \"\(key)\" needs %1$@-style arguments: \(value)")
                let positions = placeholders.compactMap { match -> Int? in
                    guard let dollar = match.output.firstIndex(of: "$") else { return nil }
                    return Int(match.output[..<dollar].dropFirst())
                }
                XCTAssertTrue(
                    positions.allSatisfy { (1...placeholders.count).contains($0) },
                    "\(language.rawValue) \"\(key)\" has an out-of-range argument position: \(value)"
                )
            }
        }
    }

    func testLiteralTextIsNotTranslated() {
        let localization = L10n(language: .simplifiedChinese)
        XCTAssertEqual(localization.text(.literal("studio.local")), "studio.local")
        XCTAssertEqual(localization.text(.localized("popup.disk")), "\u{78C1}\u{76D8}")
    }


    func testEnglishCountsAreSingularForOneAndPluralOtherwise() {
        let english = L10n(language: .english)
        for (key, cases) in [
            ("settings.items.count", [(0, "0 items"), (1, "1 item"), (2, "2 items")]),
            ("settings.cards.count", [(0, "0 cards"), (1, "1 card"), (2, "2 cards")]),
            ("settings.diagnostics.source.ok", [(0, "0 batches received"), (1, "1 batch received"), (2, "2 batches received")]),
            ("settings.modules.rowsFormat", [(1, "1 row")]),
            ("settings.diagnostics.precision.decimals", [(1, "1 decimal place")]),
            ("settings.diagnostics.declaration.metrics", [(1, "1 metric")]),
            ("settings.diagnostics.declaration.charts", [(2, "2 charts")]),
        ] as [(LocalizationKey, [(Int, String)])] {
            for (count, expected) in cases { XCTAssertEqual(english.text(key, count: count), expected) }
        }
    }

    func testChineseCountsKeepTheirLexicon() {
        let chinese = L10n(language: .simplifiedChinese)
        for count in [0, 1, 2] {
            XCTAssertEqual([chinese.text("settings.items.count", count: count), chinese.text("settings.cards.count", count: count),
                            chinese.text("settings.diagnostics.source.ok", count: count), chinese.text("settings.modules.rowsFormat", count: count)],
                           ["\(count) \u{9879}", "\(count) \u{5F20}\u{5361}", "\u{5DF2}\u{6536} \(count) \u{6279}", "\(count) \u{884C}"])
        }
    }

    func testCountedRowsTextFormatsPerLanguage() {
        let localization = L10n(language: .english)
        XCTAssertEqual(localization.text("settings.modules.rowsFormat", count: 20), "20 rows")
        localization.language = .simplifiedChinese
        XCTAssertEqual(localization.text("settings.modules.rowsFormat", count: 5), "5 \u{884C}")
    }

    func testCrossLocaleFormatSpecifierParity() throws {
        let english = try XCTUnwrap(L10n.tables[.english])
        let chinese = try XCTUnwrap(L10n.tables[.simplifiedChinese])
        for (key, enValue) in english {
            let zhValue = try XCTUnwrap(chinese[key], "zh-Hans is missing \(key)")
            XCTAssertEqual(
                Self.formatSpecifiers(in: enValue),
                Self.formatSpecifiers(in: zhValue),
                "Format specifiers mismatch for \"\(key)\": en=\"\(enValue)\" vs zh-Hans=\"\(zhValue)\""
            )
        }
    }

    func testPseudoLocalizationPreservesPlaceholdersAndExpandsStrings() throws {
        let english = try XCTUnwrap(L10n.tables[.english])
        for (key, value) in english {
            let pseudo = Self.pseudoLocalize(value)
            XCTAssertTrue(pseudo.hasPrefix("[") && pseudo.hasSuffix("]"), "Missing bounds for \"\(key)\"")
            XCTAssertGreaterThan(pseudo.count, value.count, "No expansion for \"\(key)\"")
            XCTAssertEqual(
                Self.formatSpecifiers(in: pseudo),
                Self.formatSpecifiers(in: value),
                "Pseudo-localization corrupted placeholders for \"\(key)\": \(pseudo)"
            )
        }
    }

    private struct FormatSpecifier: Equatable, Comparable {
        let position: Int
        let type: String
        static func < (lhs: Self, rhs: Self) -> Bool {
            lhs.position != rhs.position ? lhs.position < rhs.position : lhs.type < rhs.type
        }
    }

    private static let specifierRegex = #/%(?:\d+\$)?[-+0-9.#]*[a-zA-Z@]/#

    private static func formatSpecifiers(in template: String) -> [FormatSpecifier] {
        let stripped = template.replacingOccurrences(of: "%%", with: "")
        return stripped.matches(of: specifierRegex).enumerated().map { index, match in
            let body = match.output.dropFirst()
            if let dollar = body.firstIndex(of: "$"), let pos = Int(body[..<dollar]) {
                return FormatSpecifier(position: pos, type: String(body[body.index(after: dollar)...]))
            }
            return FormatSpecifier(position: index + 1, type: String(body))
        }.sorted()
    }

    private static func pseudoLocalize(_ text: String) -> String {
        let map: [Character: String] = [
            "a": "\u{00E5}\u{00E5}", "e": "\u{00E9}\u{00E9}", "i": "\u{00EE}",
            "o": "\u{00F6}\u{00F6}", "u": "\u{00FC}",
            "A": "\u{00C5}", "E": "\u{00C9}", "I": "\u{00CE}", "O": "\u{00D6}", "U": "\u{00DC}",
        ]
        let tokenRegex = #/%%|%(?:\d+\$)?[-+0-9.#]*[a-zA-Z@]/#
        var out = "["
        var cursor = text.startIndex
        for match in text.matches(of: tokenRegex) {
            for ch in text[cursor..<match.range.lowerBound] {
                out.append(map[ch] ?? String(ch))
            }
            out.append(contentsOf: match.output)
            cursor = match.range.upperBound
        }
        for ch in text[cursor...] {
            out.append(map[ch] ?? String(ch))
        }
        out.append("]")
        return out
    }

    func testEveryThemeTitleResolves() {
        let localization = L10n(language: .english)
        for theme in ColorTheme.allCases {
            XCTAssertNotEqual(localization.text(theme.titleKey), theme.titleKey.rawValue)
        }
    }
}
