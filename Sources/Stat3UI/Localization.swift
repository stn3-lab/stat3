import Foundation
import Stat3Model

/// The language the user picked. `system` follows the first preferred language.
public enum AppLanguage: String, CaseIterable, Codable, Sendable, PrefixedTitleKey {
    case system, english, simplifiedChinese
    public static let titleKeyPrefix = "language"
}

public enum ResolvedLanguage: String, CaseIterable, Sendable {
    case english = "en", simplifiedChinese = "zh-Hans"
    public var localeIdentifier: String { rawValue }
}

/// The only place that turns a `LocalizationKey` into text. Views never concatenate strings and
/// never carry English copy of their own.
@MainActor
public final class L10n {
    public static let shared = L10n()
    public var language: AppLanguage
    private static var cachedSystemLanguage: ResolvedLanguage = resolveSystemLanguage()
    private static let localeObserver: NSObjectProtocol = NotificationCenter.default.addObserver(
        forName: NSLocale.currentLocaleDidChangeNotification, object: nil, queue: nil
    ) { _ in
        if Thread.isMainThread { MainActor.assumeIsolated { L10n.refreshSystemLanguage() } }
        else { Task { @MainActor in L10n.refreshSystemLanguage() } }
    }

    public init(language: AppLanguage = .system) {
        self.language = language
        _ = Self.localeObserver
    }

    private static func resolveSystemLanguage() -> ResolvedLanguage {
        (Locale.preferredLanguages.first ?? "en").hasPrefix("zh") ? .simplifiedChinese : .english
    }

    static func refreshSystemLanguage() { cachedSystemLanguage = resolveSystemLanguage() }

    public var resolved: ResolvedLanguage {
        switch language {
        case .english: .english
        case .simplifiedChinese: .simplifiedChinese
        case .system: Self.cachedSystemLanguage
        }
    }

    public func text(_ key: LocalizationKey) -> String { Self.tables[resolved]?[key.rawValue] ?? Self.tables[.english]?[key.rawValue] ?? key.rawValue }
    public func text(_ key: LocalizationKey, count: Int) -> String {
        let pluralKey = key.rawValue + (count == 1 ? ".one" : ".other")
        return String(format: Self.tables[resolved]?[pluralKey] ?? Self.tables[.english]?[pluralKey] ?? text(key), count)
    }
    public func text(_ key: LocalizationKey, _ arguments: CVarArg...) -> String { String(format: text(key), arguments: arguments) }
    public func text(_ text: DisplayText) -> String {
        switch text {
        case .localized(let key): self.text(key)
        case .counted(let key, let count): self.text(key, count: count)
        case .literal(let value): value
        }
    }

    static let tables: [ResolvedLanguage: [String: String]] = Dictionary(uniqueKeysWithValues: ResolvedLanguage.allCases.map { language in
        let url = Bundle.main.url(forResource: language.rawValue, withExtension: "json") ?? Bundle.module.url(forResource: language.rawValue, withExtension: "json")
        return (language, url.flatMap { try? Data(contentsOf: $0) }.flatMap { try? JSONDecoder().decode([String: String].self, from: $0) } ?? [:])
    })
}
