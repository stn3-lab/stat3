import Foundation

/// Per-machine SMC sensor names in display order. Unknown models return `nil` so the collector
/// falls back to the keys it can read without inventing names.
public enum SensorNameTable {
    public struct Entry: Hashable, Sendable {
        public let key: String, name: String
        public init(key: String, name: String) { (self.key, self.name) = (key, name) }
    }

    /// The chip zone a named sensor belongs to; unrecognised names fall into `.system`.
    public enum Domain: String, CaseIterable, Sendable {
        case efficiency, performance, graphics, system

        public var titleKey: LocalizationKey {
            switch self {
            case .efficiency: "panel.efficiency.cores"
            case .performance: "panel.performance.cores"
            case .graphics: "panel.graphics"
            case .system: "panel.sensors.system"
            }
        }

        public static func of(sensorName: String) -> Domain {
            let name = sensorName.lowercased()
            if name.contains("efficiency") || name.contains("e-core") || name.contains("ecore") { return .efficiency }
            if name.contains("performance") || name.contains("p-core") || name.contains("pcore") { return .performance }
            if name.contains("graphics") || name.contains("gpu") { return .graphics }
            return .system
        }
    }

    /// `nil` when the model is unknown. The caller must not invent names in that case.
    public static func entries(forModel model: String?) -> [Entry]? { model.flatMap { tables[$0] } }

    /// Measured per-model tables (airflow, E cores, P cores, graphics, memory, Wi-Fi).
    /// `internal` so tests can validate every table's structure regardless of host model.
    static let tables: [String: [Entry]] = [
        "Mac16,11": [
            Entry(key: "Ta0p", name: "Airflow"),
            Entry(key: "Te05", name: "CPU Efficiency Core 1"),
            Entry(key: "Te0S", name: "CPU Efficiency Core 2"),
            Entry(key: "Tex0", name: "CPU Efficiency Core 3"),
            Entry(key: "Tex2", name: "CPU Efficiency Core 4"),
            Entry(key: "Tp01", name: "CPU Performance Core 1"),
            Entry(key: "Tp09", name: "CPU Performance Core 2"),
            Entry(key: "Tp0H", name: "CPU Performance Core 3"),
            Entry(key: "Tp0P", name: "CPU Performance Core 4"),
            Entry(key: "Tp0X", name: "CPU Performance Core 5"),
            Entry(key: "Tp1j", name: "CPU Performance Core 6"),
            Entry(key: "Tp1t", name: "CPU Performance Core 7"),
            Entry(key: "Tp1z", name: "CPU Performance Core 8"),
            Entry(key: "Tp25", name: "CPU Performance Core 9"),
            Entry(key: "Tp2B", name: "CPU Performance Core 10"),
            Entry(key: "Tg05", name: "Graphics 1"),
            Entry(key: "Tg1V", name: "Graphics 2"),
            Entry(key: "Tm1p", name: "Memory"),
            Entry(key: "TW0P", name: "Wi-Fi"),
        ],
    ]
}
