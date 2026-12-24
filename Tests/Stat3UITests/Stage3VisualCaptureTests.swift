import AppKit
import XCTest
import Stat3Charts
@testable import Stat3Model
import Stat3Sources
@testable import Stat3UI

/// Reproducible offscreen renders for Stage 3 and Stage 4 reviews. Nothing is written during a
/// normal `swift test`: set `STAT3_SNAPSHOT_DIR` (for example `/tmp/stat3-stage3-shots`) to opt in.
@MainActor
final class Stage3VisualCaptureTests: XCTestCase {
    private typealias U = UITestSupport
    private let now = UITestSupport.referenceDate
    private let sensorModel = "Mac16,11"

    override func setUp() {
        super.setUp()
        MainActor.assumeIsolated { U.ensureApplication() }
    }

    func testPopupSheetRendersInBothAppearances() throws {
        let cards = [BuiltinCards.gpu(), BuiltinCards.cpu(), BuiltinCards.power(), BuiltinCards.temperature()]
        let rows = cards.enumerated().map { PopupCardEntry(view: CardView(card: $0.element), cardIndex: $0.offset) }
        let content = U.popupContent(rows: rows)
        content.update(snapshot())
        content.layout()
        try U.captureSnapshot(content, name: "popup-dark", appearance: .darkAqua)
        try U.captureSnapshot(content, name: "popup-light", appearance: .aqua)

        let emptyRows = cards.enumerated().map { PopupCardEntry(view: CardView(card: $0.element), cardIndex: $0.offset) }
        let emptyContent = U.popupContent(rows: emptyRows)
        emptyContent.update(.empty)
        emptyContent.layout()
        try U.captureSnapshot(emptyContent, name: "popup-empty-dark", appearance: .darkAqua)
        try U.captureSnapshot(emptyContent, name: "popup-empty-light", appearance: .aqua)
    }

    func testModuleDetailPanelsRender() throws {
        let snap = richPanelSnapshot()
        let procs = U.sampleProcesses()
        let panels: [(PopupModule, AppSnapshot, [ProcessSample]?, String)] = [
            (.cpu, snap, procs, "panel-cpu-dark"),
            (.power, snap, nil, "panel-power-dark"),
            (.memory, snap, procs, "panel-memory-dark"),
            (.disk, snap, procs, "panel-disk-dark"),
            (.network, U.networkSnapshot(at: now), nil, "panel-network-dark"),
        ]
        for (module, panelSnap, processes, name) in panels {
            let view = U.modulePanel(module, snapshot: panelSnap, processes: processes, showsTrendViewport: true)
            try U.captureSnapshot(view, name: name, appearance: .darkAqua)
        }
    }

    func testDockTileStylesRender() throws {
        let cpuPoints = (0..<12).map { ChartPoint(timestamp: now.addingTimeInterval(Double($0 - 11) * 2), value: 0.25 + Double($0 % 5) * 0.12) }
        let memPoints = (0..<12).map { ChartPoint(timestamp: now.addingTimeInterval(Double($0 - 11) * 2), value: 0.58) }
        let cpuReading = ChartReading(series: [U.series(BuiltinMetrics.cpuUtilization, points: cpuPoints, at: now)])
        let memReading = ChartReading(series: [U.series(BuiltinMetrics.memoryUtilization, points: memPoints, at: now)])

        for style in DockIconStyle.allCases {
            let tile = DockTileView(frame: DS.Metrics.dockTileBounds)
            tile.style = style
            tile.title = "CPU"
            tile.secondaryTitle = "Memory"
            tile.reading = cpuReading
            tile.secondaryReading = memReading
            try U.captureSnapshot(tile, name: "dock-tile-\(style.rawValue)-dark", appearance: .darkAqua, vector: false)
            if style == .bars {
                try U.captureSnapshot(tile, name: "dock-tile-bars-light", appearance: .aqua, vector: false)
            }
        }
    }

    func testAllSettingsPagesRenderInEnglishAndSimplifiedChinese() throws {
        let pages: [SettingsWindowController.Page] = [.menuBar, .popup, .edgeStrip, .dock, .modules, .general]
        let snap = richPanelSnapshot(machine: true)
        for (language, suffix) in [(AppLanguage.english, "en"), (.simplifiedChinese, "zh")] {
            try U.withLanguage(language) {
                for pageKind in pages {
                    let (controller, _) = try U.settingsWindow(page: pageKind, fresh: true) {
                        $0.currentConfiguration = .factory
                        $0.update(snapshot: snap, layout: Configuration.factory.layout(for: .menuBar))
                    }
                    defer { controller.window?.close() }
                    let page = try XCTUnwrap(controller.pageView)
                    U.layout(page)
                    try U.captureSnapshot(page, name: "settings-\(pageKind.rawValue)-\(suffix)", appearance: .darkAqua, vector: false)
                }
            }
        }
    }

    func testTemperatureDetailRendersGroupedAndExpanded() throws {
        let view = U.modulePanel(.sensors, snapshot: snapshot(), fanCount: 1)
        try U.captureSnapshot(view, name: "sensors-grouped", appearance: .darkAqua)
        try U.captureSnapshot(view, name: "sensors-grouped-light", appearance: .aqua)

        view.toggleSensorGroup("efficiency")
        view.toggleSensorGroup("performance")
        view.frame = NSRect(origin: .zero, size: view.preferredSize)
        view.layoutSubtreeIfNeeded()
        try U.captureSnapshot(view, name: "sensors-expanded", appearance: .darkAqua)
    }

    func testSettingsOverviewAndScreenEdgeStageRender() throws {
        let (controller, _) = try U.settingsWindow(page: .overview) {
            $0.currentConfiguration = .factory
            $0.update(snapshot: snapshot(), layout: Configuration.factory.layout(for: .menuBar))
        }
        let page = try XCTUnwrap(controller.pageView)
        U.layout(page)
        try U.captureSnapshot(page, name: "settings-overview", appearance: .darkAqua, vector: false)

        let stage = EdgePreviewView(
            edge: .right, offset: 0.5,
            references: [
                .local(BuiltinMetrics.cpuUtilization.name), .local(BuiltinMetrics.memoryPressure.name),
                .local(BuiltinMetrics.gpuUtilization.name), .local(BuiltinMetrics.cpuTemperature.name),
            ],
            snapshot: snapshot(), beat: .hover
        )
        stage.frame = NSRect(x: 0, y: 0, width: 600, height: 190)
        stage.layoutSubtreeIfNeeded()
        try U.captureSnapshot(stage, name: "screen-edge", appearance: .darkAqua, vector: false)
    }

    func testDiagnosticsRendersInEnglishAndSimplifiedChinese() throws {
        for (language, name) in [(AppLanguage.english, "diagnostics-en"), (.simplifiedChinese, "diagnostics-zh")] {
            try U.withLanguage(language) {
                let (controller, _) = try U.settingsWindow(page: .diagnostics) {
                    $0.declarationsDirectory = URL(fileURLWithPath: "/tmp/stat3-declarations")
                    $0.historyDatabasePath = "/tmp/stat3-history.sqlite"
                    $0.historyDatabaseSize = 2_048_000
                    $0.update(snapshot: snapshot(machine: true), layout: Configuration.factory.layout(for: .menuBar))
                }
                let page = try XCTUnwrap(controller.pageView)
                U.layout(page)
                try U.captureSnapshot(page, name: name, appearance: .darkAqua)
            }
        }

        try U.withLanguage(.english) {
            let (controller, _) = try U.settingsWindow(page: .diagnostics)
            let page = try XCTUnwrap(controller.pageView)
            U.buttonTitled("settings.diagnostics.provenance", in: page)?.performClick(nil)
            U.layout(page)
            try U.captureSnapshot(page, name: "diagnostics-expanded-en", appearance: .darkAqua)
        }
    }

    private func snapshot(machine: Bool = false) -> AppSnapshot {
        let scalars: [(BuiltinMetric, Double)] = [
            (BuiltinMetrics.cpuUtilization, 0.42), (BuiltinMetrics.cpuUser, 0.21), (BuiltinMetrics.cpuSystem, 0.12),
            (BuiltinMetrics.cpuFrequency, 3_450_000_000), (BuiltinMetrics.cpuTemperature, 49),
            (BuiltinMetrics.gpuUtilization, 0.23), (BuiltinMetrics.gpuMemoryUtilization, 0.38),
            (BuiltinMetrics.gpuFrequency, 1_380_000_000), (BuiltinMetrics.gpuTemperature, 43),
            (BuiltinMetrics.memoryPressure, 0.31), (BuiltinMetrics.memoryUtilization, 0.54),
            (BuiltinMetrics.powerTotal, 12.4),
        ]
        var series = scalars.map { U.series($0.0, $0.1, at: now) }
        for (component, value) in [("cpu", 4.2), ("gpu", 3.1), ("ane", 0.8), ("memory", 2.1)] {
            series.append(U.series(BuiltinMetrics.powerComponents, value, attributes: ["component": component], at: now))
        }
        if let entries = SensorNameTable.entries(forModel: sensorModel) {
            for (index, entry) in entries.enumerated() {
                series.append(U.series(BuiltinMetrics.temperature, 36 + Double(index % 12),
                                       attributes: ["sensor": entry.key], at: now))
            }
        }
        let identity = machine
            ? MachineIdentity(hostName: "studio", cpuModel: "Apple M4 Pro", osVersion: "Version 27.0", architecture: "arm64")
            : nil
        return U.snapshot(series, machine: identity, at: now)
    }

    private func richPanelSnapshot(machine: Bool = false) -> AppSnapshot {
        let base = snapshot(machine: machine)
        let panel = U.panelSnapshot(at: now)
        let cores = U.cpuCoreSeries(count: 10, efficiencyCount: 4, at: now, wave: true) { Double(18 + ($0 * 7) % 65) / 100 }
        let extras: [ChartSeries] = [
            U.panelWaveSeries(BuiltinMetrics.cpuUtilization, 0.42, at: now),
            U.panelWaveSeries(BuiltinMetrics.powerTotal, 14.6, at: now),
            U.series(BuiltinMetrics.load1, 2.34, at: now),
            U.series(BuiltinMetrics.load5, 1.98, at: now),
            U.series(BuiltinMetrics.load15, 1.72, at: now),
            U.series(BuiltinMetrics.uptime, 86_400 * 3 + 7_200, at: now),
        ] + U.powerComponents([("cpu", 5.2), ("gpu", 3.4), ("ane", 0.9), ("memory", 2.3)], wave: true, at: now)
        let existingKeys = Set(extras.map(\.key) + cores.map(\.key))
        let merged = extras + cores + panel.series.filter { !existingKeys.contains($0.key) } + base.series.filter { !existingKeys.contains($0.key) }
        let battery = BatteryStatus(percent: 84, state: .pluggedIn, watts: 14.6, minutesRemaining: nil)
        return AppSnapshot(
            series: merged, hostResource: "local",
            network: U.networkSnapshot(at: now).network,
            machine: base.machine, battery: battery, generatedAt: now
        )
    }
}

/// Offscreen renders for the Stage 4 onboarding section.
@MainActor
final class Stage4VisualCaptureTests: XCTestCase {
    private typealias U = UITestSupport

    override func setUp() {
        super.setUp()
        MainActor.assumeIsolated { U.ensureApplication() }
    }

    func testTheLocalOTLPGuideAndInstalledPresetRenderExpanded() throws {
        for (language, suffix) in [(AppLanguage.english, "en"), (.simplifiedChinese, "zh")] {
            try U.withLanguage(language) {
                let directory = try U.tempDirectory(prefix: "stat3-stage4-\(suffix)", in: self)
                let (controller, _) = try U.settingsWindow(page: .diagnostics) { $0.declarationsDirectory = directory }
                let page = try XCTUnwrap(controller.pageView)
                U.buttonTitled("settings.diagnostics.otlp.guide", in: page)?.performClick(nil)
                U.layout(page)
                try U.captureSnapshot(page, name: "diagnostics-otlp-guide-\(suffix)")
                try U.captureSnapshot(page, name: "diagnostics-otlp-guide-buttons-\(suffix)",
                                      vector: false, compositeBacking: false)

                XCTAssertEqual(try LocalAIPreset.install(in: directory), .installed)
                controller.update(snapshot: AppSnapshot(declarations: [try LocalAIPreset.declaration()]), layout: nil)
                controller.select(.diagnostics)
                U.layout(page)
                try U.captureSnapshot(page, name: "diagnostics-preset-installed-\(suffix)")
            }
        }
    }
}
