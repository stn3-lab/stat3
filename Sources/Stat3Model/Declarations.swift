import Foundation

/// A format choice a declaration can name without knowing `MetricFormat`'s associated values.
public struct DeclaredFormat: Hashable, Sendable, Codable {
    public enum Kind: String, CaseIterable, Codable, Sendable {
        case number, percent, ratio, bytes, bytesPerSecond, duration, temperature, power, frequency
    }

    public var kind: Kind
    @Defaulted public var fractionDigits: Int

    public init(kind: Kind, fractionDigits: Int = 0) { (self.kind, self.fractionDigits) = (kind, fractionDigits) }
    public var isValid: Bool { (0...6).contains(fractionDigits) }

    public var metricFormat: MetricFormat {
        switch kind {
        case .number: .number(fractionDigits: fractionDigits)
        case .percent: .percent(fractionDigits: fractionDigits)
        case .ratio: .ratio(fractionDigits: fractionDigits)
        case .bytes: .bytes
        case .bytesPerSecond: .bytesPerSecond
        case .duration: .duration
        case .temperature: .temperature
        case .power: .power
        case .frequency: .frequency
        }
    }
}

private func resolvedDisplayText(key: LocalizationKey?, literal: String?) -> DisplayText? {
    key.map(DisplayText.localized) ?? literal.map(DisplayText.literal)
}

/// One metric a source says it emits: OTel descriptor fields plus display policy.
public struct DeclaredMetric: Hashable, Sendable, Codable {
    public var name: MetricName, titleKey: LocalizationKey?, unit: MetricUnit, format: DeclaredFormat?
    @Defaulted public var shape: MetricShape
    @Defaulted public var instrument: Instrument
    @Defaulted public var temporality: Temporality
    @Defaulted public var isMonotonic: Bool
    @Defaulted public var semantics: MetricSemantics
    private var rawTitle: String?

    public var title: String {
        get { rawTitle ?? name.rawValue }
        set { rawTitle = newValue }
    }

    public init(
        name: MetricName, title: String, titleKey: LocalizationKey? = nil, unit: MetricUnit,
        shape: MetricShape = .scalar, instrument: Instrument = .gauge,
        temporality: Temporality = .unspecified, isMonotonic: Bool = false,
        semantics: MetricSemantics = .other, format: DeclaredFormat? = nil
    ) {
        (self.name, self.rawTitle, self.titleKey, self.unit, self.format) = (name, title, titleKey, unit, format)
        (self.shape, self.instrument, self.temporality, self.isMonotonic, self.semantics) =
            (shape, instrument, temporality, isMonotonic, semantics)
    }

    private enum CodingKeys: String, CodingKey {
        case name, rawTitle = "title", titleKey, unit, shape, instrument, temporality, isMonotonic, semantics, format
    }

    public var template: MetricTemplate? {
        try? MetricTemplate(name: name, instrument: instrument, temporality: temporality,
                            isMonotonic: isMonotonic, unit: unit, shape: shape, semantics: semantics)
    }

    public var displayTitle: DisplayText { resolvedDisplayText(key: titleKey, literal: title) ?? .literal(title) }
    public var display: MetricDisplay {
        MetricDisplay(title: displayTitle, format: format?.metricFormat ?? MetricFormat.defaultFor(unit: unit, semantics: semantics), role: .primary)
    }
}

/// One metric a declared chart draws. Omitting `resource` binds every resource the source reports.
public struct DeclaredRef: Hashable, Sendable, Codable {
    public var name: MetricName, resource: ResourceID?, attributes: MetricAttributes?
    @Defaulted public var aggregation: Aggregation

    public init(
        name: MetricName, resource: ResourceID? = nil,
        attributes: MetricAttributes? = nil, aggregation: Aggregation = .single
    ) {
        (self.name, self.resource, self.attributes, self.aggregation) = (name, resource, attributes, aggregation)
    }

    public func reference(source: SourceID) -> MetricRef {
        MetricRef(source: source, resource: resource.map(ResourceSelector.id) ?? .all, name: name, attributes: attributes, aggregation: aggregation)
    }
}

/// A chart a source wants installed on a surface.
public struct DeclaredChart: Hashable, Sendable, Codable, Identifiable {
    public var id: String, title: String?, titleKey: LocalizationKey?, chart: ChartKind, surface: SurfaceKind, metrics: [DeclaredRef]

    public init(
        id: String, title: String? = nil, titleKey: LocalizationKey? = nil,
        chart: ChartKind, surface: SurfaceKind, metrics: [DeclaredRef]
    ) {
        (self.id, self.title, self.titleKey, self.chart, self.surface, self.metrics) = (id, title, titleKey, chart, surface, metrics)
    }

    private struct LayoutEnvelope: Codable { var chart: ChartKind, metrics: [DeclaredRef] }
    private struct Wire: Codable {
        var id: String, title: String?, titleKey: LocalizationKey?, surface: SurfaceKind
        var layout: LayoutEnvelope?, chart: ChartKind?, metrics: [DeclaredRef]?
    }

    public init(from decoder: Decoder) throws {
        let w = try Wire(from: decoder)
        guard let chart = w.layout?.chart ?? w.chart, let metrics = w.layout?.metrics ?? w.metrics else {
            throw DecodingError.dataCorrupted(.init(codingPath: decoder.codingPath, debugDescription: "declared chart needs chart and metrics"))
        }
        self.init(id: w.id, title: w.title, titleKey: w.titleKey, chart: chart, surface: w.surface, metrics: metrics)
    }

    public func encode(to encoder: Encoder) throws {
        try Wire(id: id, title: title, titleKey: titleKey, surface: surface, layout: LayoutEnvelope(chart: chart, metrics: metrics), chart: nil, metrics: nil).encode(to: encoder)
    }

    public var isValid: Bool {
        !id.isBlank && id.count <= 128 && !metrics.isEmpty && (titleKey.map(\.isValid) ?? title.map { !$0.isBlank } ?? true)
    }

    public var displayTitle: DisplayText? { resolvedDisplayText(key: titleKey, literal: title) }
}

/// A declaration file under `~/Library/Application Support/Stat3/declarations/<name>.json`.
public struct SourceDeclaration: Hashable, Sendable, Codable {
    /// 1: legacy `charts` array. 2: `cards` array with explicit `layout` objects.
    public static let currentSchemaVersion = 2

    public var schemaVersion: Int, source: SourceID, title: String?, titleKey: LocalizationKey?
    public var metrics: [DeclaredMetric], charts: [DeclaredChart]

    public init(
        schemaVersion: Int = SourceDeclaration.currentSchemaVersion, source: SourceID,
        title: String? = nil, titleKey: LocalizationKey? = nil,
        metrics: [DeclaredMetric] = [], charts: [DeclaredChart] = []
    ) {
        (self.schemaVersion, self.source, self.title, self.titleKey, self.metrics, self.charts) =
            (schemaVersion, source, title, titleKey, metrics, charts)
    }

    private struct Wire: Codable {
        var schemaVersion: Int?, source: SourceID, title: String?, titleKey: LocalizationKey?
        var metrics: [DeclaredMetric]?, cards: [DeclaredChart]?, charts: [DeclaredChart]?
    }

    public init(from decoder: Decoder) throws {
        let w = try Wire(from: decoder), version = w.schemaVersion ?? Self.currentSchemaVersion
        self.init(
            schemaVersion: version == 1 ? Self.currentSchemaVersion : version,
            source: w.source, title: w.title, titleKey: w.titleKey,
            metrics: w.metrics ?? [], charts: w.cards ?? w.charts ?? []
        )
    }

    public func encode(to encoder: Encoder) throws {
        try Wire(schemaVersion: schemaVersion, source: source, title: title, titleKey: titleKey, metrics: metrics, cards: charts, charts: nil).encode(to: encoder)
    }

    public var displayTitle: DisplayText? { resolvedDisplayText(key: titleKey, literal: title) }

    /// Everything wrong with this declaration, in declaration order. Empty means installable.
    public func issues() -> [DeclarationIssue] {
        var issues: [DeclarationIssue] = []
        func check(_ ok: Bool, _ path: String, _ message: String) { if !ok { issues.append(DeclarationIssue(path: path, message: message)) } }
        func validateTitle(_ title: String?, _ titleKey: LocalizationKey?, prefix: String = "") {
            if let titleKey { check(titleKey.isValid, "\(prefix)titleKey", "invalid localization key") }
            else if let title { check(!title.isBlank, "\(prefix)title", "title cannot be blank") }
        }

        check(schemaVersion == Self.currentSchemaVersion, "schemaVersion", "expected \(Self.currentSchemaVersion), found \(schemaVersion)")
        check(source.isValid, "source", "invalid source id")
        validateTitle(title, titleKey)

        var declared: [MetricName: DeclaredMetric] = [:], chartIDs: Set<String> = []
        for (index, metric) in metrics.enumerated() {
            let path = "metrics[\(index)]"
            check(metric.name.isValid, "\(path).name", "invalid metric name")
            check(declared.updateValue(metric, forKey: metric.name) == nil, "\(path).name", "duplicate metric \(metric.name.rawValue)")
            validateTitle(metric.title, metric.titleKey, prefix: "\(path).")
            check(metric.template != nil, path, "descriptor is inconsistent (instrument, temporality, unit and shape)")
            check(metric.format?.isValid ?? true, "\(path).format.fractionDigits", "fraction digits must be 0...6")
        }
        for (index, chart) in charts.enumerated() {
            let path = "charts[\(index)]"
            guard chart.isValid else {
                check(false, path, "a chart needs a non-empty id and at least one metric")
                continue
            }
            check(chartIDs.insert(chart.id).inserted, "\(path).id", "duplicate chart id \(chart.id)")
            let capability = ChartRegistry.capability(for: chart.chart)
            let arity = (chart.chart == .value && chart.surface == .dock) ? 1...2 : capability.arity
            check(arity.contains(chart.metrics.count), "\(path).metrics", "\(chart.chart.rawValue) takes \(arity), not \(chart.metrics.count)")
            check(capability.placements.contains(chart.surface.placement), "\(path).surface", "\(chart.chart.rawValue) cannot live on \(chart.surface.rawValue)")
            for (metricIndex, ref) in chart.metrics.enumerated() {
                let metricPath = "\(path).metrics[\(metricIndex)]"
                check(ref.resource?.isValid ?? true, "\(metricPath).resource", "invalid resource id")
                guard let metric = declared[ref.name] else {
                    check(false, "\(metricPath).name", "\(ref.name.rawValue) is not declared in this file")
                    continue
                }
                if let template = metric.template {
                    let shape = template.shape.effective(hasAttributes: ref.attributes != nil, aggregation: ref.aggregation)
                    check(capability.shapes.contains(shape), metricPath, "\(chart.chart.rawValue) cannot render \(shape.rawValue) data")
                }
            }
        }
        return issues
    }

    public var isInstallable: Bool { issues().isEmpty }
}

public struct DeclarationIssue: Hashable, Sendable, CustomStringConvertible {
    public let path: String, message: String
    public init(path: String, message: String) { (self.path, self.message) = (path, message) }
    public var description: String { "\(path): \(message)" }
}

/// Applies declarations to a configuration once, keyed by `source|chartId`.
public enum DeclaredChartInstaller {
    public static func origin(source: SourceID, chart: DeclaredChart) -> String { "\(source.rawValue)|\(chart.id)" }

    public static func install(
        _ declarations: [SourceDeclaration], into configuration: Configuration
    ) -> (configuration: Configuration, installed: [Card]) {
        var configuration = configuration, installed: [Card] = []
        var present = Set(configuration.installedDeclarations).union(configuration.layouts.flatMap { $0.cards.compactMap(\.origin) })

        for declaration in declarations where declaration.isInstallable {
            for chart in declaration.charts {
                let origin = origin(source: declaration.source, chart: chart)
                guard present.insert(origin).inserted else { continue }
                let card = Card.singleChart(ChartBinding(
                    chart: chart.chart,
                    metrics: chart.metrics.map { $0.reference(source: declaration.source) },
                    title: chart.displayTitle
                ), origin: origin)
                var layout = configuration.layout(for: chart.surface) ?? SurfaceLayout(surface: chart.surface)
                if chart.surface == .dock, !layout.cards.isEmpty { layout.cards[0] = card } else { layout.cards.append(card) }
                configuration.setLayout(layout)
                configuration.installedDeclarations.append(origin)
                installed.append(card)
            }
        }
        return (configuration, installed)
    }
}

extension String {
    var isBlank: Bool { trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
}

extension MetricShape: DefaultCodableValue { public static let defaultValue = Self.scalar }
extension Instrument: DefaultCodableValue { public static let defaultValue = Self.gauge }
extension Temporality: DefaultCodableValue { public static let defaultValue = Self.unspecified }
extension MetricSemantics: DefaultCodableValue { public static let defaultValue = Self.other }

/// Opt-in Local AI preset written once into the declarations directory without overwriting user edits.
public enum LocalAIPreset {
    public static let fileName = "local-ai-agent.json", resourceName = "local-ai-agent"
    public static let titleKey: LocalizationKey = "stat3.preset.local_ai.name"
    public static let smokeMetric = MetricName(rawValue: "ai.requests.active")

    public static var json: String {
        [Bundle.main, Bundle.module].lazy.compactMap {
            $0.url(forResource: resourceName, withExtension: "json").flatMap { try? String(contentsOf: $0, encoding: .utf8) }
        }.first ?? ""
    }

    public static func declaration() throws -> SourceDeclaration { try decodePreset(from: json) }
    private static func decodePreset(from text: String) throws -> SourceDeclaration {
        guard !text.isEmpty else { throw LocalAIPresetError.missingResource }
        let declaration = try JSONDecoder().decode(SourceDeclaration.self, from: Data(text.utf8))
        guard declaration.isInstallable else { throw LocalAIPresetError.invalidPreset }
        return declaration
    }
    public static func isPreset(_ declaration: SourceDeclaration) -> Bool {
        declaration.titleKey == titleKey || declaration.charts.contains { $0.id.hasPrefix("local-ai.") }
    }

    public static func install(in directory: URL) throws -> LocalAIPresetInstall {
        let text = json
        _ = try decodePreset(from: text)
        let url = directory.appendingPathComponent(fileName)
        if FileManager.default.fileExists(atPath: url.path) { return .alreadyInstalled }
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try Data(text.utf8).write(to: url, options: .atomic)
        return .installed
    }
}

public enum LocalAIPresetInstall: Equatable, Sendable { case installed, alreadyInstalled }
public enum LocalAIPresetError: Error, Equatable, Sendable { case missingResource, invalidPreset }
