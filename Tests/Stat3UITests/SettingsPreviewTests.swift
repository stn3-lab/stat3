import AppKit
import XCTest
import Stat3Charts
@testable import Stat3Model
@testable import Stat3UI

/// Live surface preview and stage geometry/rendering tests for Settings.
@MainActor
final class SettingsPreviewTests: XCTestCase {
    private typealias U = UITestSupport
    private let now = UITestSupport.referenceDate
    private let tile = NSRect(x: 20, y: 40, width: 170, height: 120)
    private let references: [MetricRef] = [.local(BuiltinMetrics.cpuUtilization.name), .local(BuiltinMetrics.memoryPressure.name)]

    private var sampleSnapshot: AppSnapshot {
        U.snapshot([
            U.series(BuiltinMetrics.cpuUtilization, 0.42, at: now, expectedInterval: 1),
            U.series(BuiltinMetrics.memoryPressure, 0.55, at: now, expectedInterval: 1),
            U.series(BuiltinMetrics.cpuUser, 0.20, at: now, expectedInterval: 1),
            U.series(BuiltinMetrics.cpuSystem, 0.22, at: now, expectedInterval: 1),
        ], at: now)
    }

    private func layoutView<V: NSView>(_ view: V, width: CGFloat = 264, height: CGFloat = 120) -> V {
        view.frame = NSRect(x: 0, y: 0, width: width, height: height)
        view.layoutSubtreeIfNeeded()
        return view
    }

    private func points(_ values: [Double]) -> [ChartPoint] {
        values.enumerated().map { ChartPoint(timestamp: now.addingTimeInterval(Double($0.offset)), value: $0.element) }
    }

    func testTheEdgePreviewIsLive() {
        let view = EdgePreviewView(edge: .right, offset: 0.5, references: [], snapshot: .empty, enabled: true)
        XCTAssertFalse(view.isHovered)
    }

    func testTheStripHugsTheChosenEdge() {
        let right = EdgePreviewView.stripRect(in: tile, edge: .right, expanded: false)
        let left = EdgePreviewView.stripRect(in: tile, edge: .left, expanded: false)
        let top = EdgePreviewView.stripRect(in: tile, edge: .top, expanded: false)
        U.assertApprox([(right.maxX, tile.maxX - 2), (right.midY, tile.midY), (left.minX, tile.minX + 2), (left.midY, tile.midY), (top.maxY, tile.maxY - 2), (top.midX, tile.midX)], accuracy: 0.001)
        XCTAssertGreaterThan(top.width, top.height)
    }

    func testTheExpandedPillIsWiderAndBothStayInsideTheSlice() {
        for edge in EdgeStripEdge.allCases {
            let collapsed = EdgePreviewView.stripRect(in: tile, edge: edge, expanded: false), expanded = EdgePreviewView.stripRect(in: tile, edge: edge, expanded: true), vertical = edge != .top
            U.assertApprox([(vertical ? collapsed.width : collapsed.height, 9), (vertical ? expanded.width : expanded.height, vertical ? EdgePreviewView.expandedVerticalThickness : 38)], accuracy: 0.001)
            for rect in [collapsed, expanded] { U.assertRect(rect, inside: tile) }
        }
    }

    func testTheOffsetMovesBothStatesAlongTheEdge() {
        XCTAssertGreaterThan(EdgePreviewView.stripRect(in: tile, edge: .right, expanded: false, offset: 0.1).minY, EdgePreviewView.stripRect(in: tile, edge: .right, expanded: false, offset: 0.9).minY)
        XCTAssertLessThan(EdgePreviewView.stripRect(in: tile, edge: .top, expanded: true, offset: 0.1, items: 2).minX, EdgePreviewView.stripRect(in: tile, edge: .top, expanded: true, offset: 0.9, items: 2).minX)
    }

    func testLiveUpdateChangesEdgePositionAndItemsInPlace() {
        let view = EdgePreviewView(edge: .right, offset: 0.5, references: [references[0]], snapshot: .empty, enabled: true), sameView = view
        view.update(edge: .left, offset: 0.2, references: references, snapshot: .empty, enabled: false)
        XCTAssertTrue(view === sameView && view.edge == .left && view.references == references && !view.enabled)
        XCTAssertEqual(view.offset, 0.2, accuracy: 0.0001)
    }

    func testTheOverviewSizedPreviewStillAnchorsToTheEdge() {
        let small = NSRect(x: 0, y: 16, width: 92, height: 78), strip = EdgePreviewView.stripRect(in: small, edge: .right, expanded: false)
        XCTAssertEqual(strip.maxX, small.maxX - 2, accuracy: 0.001)
        XCTAssertGreaterThan(strip.height, 40)
        U.assertRect(strip, inside: small)
    }

    func testTheEdgeStageSwitchesAcrossAllFourBeats() throws {
        let stage = layoutView(EdgePreviewView(edge: .right, offset: 0.5, references: references, snapshot: sampleSnapshot, beat: .hover), width: 600, height: 190)
        XCTAssertEqual(EdgeDemoBeat.allCases.count, 4)
        for beat in EdgeDemoBeat.allCases {
            stage.setBeat(beat)
            XCTAssertTrue(try stage.beat == beat && U.renderPNG(stage).count > 500)
        }
    }

    func testThePopupStageSwitchesBothModes() throws {
        let stage = layoutView(PopupPreviewView(mode: .dualColumn, cards: [.singleChart(U.binding(BuiltinMetrics.cpuUtilization))], snapshot: sampleSnapshot), width: 600, height: 190)
        XCTAssertEqual(PopupNavigationMode.allCases.count, 2)
        for mode in PopupNavigationMode.allCases {
            stage.setMode(mode)
            XCTAssertTrue(try stage.mode == mode && U.renderPNG(stage).count > 500)
        }
    }

    func testTheStageReleasesCleanlyWhenRemovedFromItsWindow() {
        U.ensureApplication()
        weak var weakStage: EdgePreviewView?
        autoreleasepool {
            let stage = EdgePreviewView(edge: .right, offset: 0.5, references: references, snapshot: sampleSnapshot, beat: .hover)
            stage.frame = NSRect(x: 0, y: 0, width: 600, height: 190)
            weakStage = stage
            let window = U.hostWindow(for: stage, defer: false)
            WindowPresentation.present(window)
            window.contentView = nil
        }
        XCTAssertNil(weakStage)
    }

    func testTheOverviewEdgePreviewExpandsOnlyWhileHovered() throws {
        let view = EdgePreviewView(edge: .right, offset: 0.5, references: references, snapshot: sampleSnapshot, enabled: true)
        view.frame = NSRect(x: 0, y: 0, width: 280, height: 120)
        XCTAssertFalse(view.isHovered)
        view.setHovered(true)
        XCTAssertTrue(view.isHovered)
        _ = try XCTUnwrap(U.renderBitmap(view, appearance: nil))
        view.setHovered(false)
        XCTAssertFalse(view.isHovered)
    }

    func testOverviewPreviewsUpdateInPlaceWhenLayoutAndSnapshotChange() throws {
        let (controller, content) = try U.settingsWindow(page: .overview, orderFront: true)
        defer { controller.window?.close() }

        let menu = try XCTUnwrap(U.views(of: MenuBarPreviewView.self, in: content).first), popup = try XCTUnwrap(U.views(of: PopupPreviewView.self, in: content).first)
        let edge = try XCTUnwrap(U.views(of: EdgePreviewView.self, in: content).first), dock = try XCTUnwrap(U.views(of: DockPreviewView.self, in: content).first)
        let dockTile = try XCTUnwrap(U.views(of: DockTileView.self, in: dock).first)

        let menuLayout = SurfaceLayout(surface: .menuBar, cards: [
            .singleChart(ChartBinding(chart: .stackedBars, metrics: [.local(BuiltinMetrics.cpuUser.name), .local(BuiltinMetrics.cpuSystem.name)])),
            U.card(BuiltinMetrics.memoryUtilization), U.card(BuiltinMetrics.gpuUtilization, chart: .ring),
        ])
        let popupLayout = SurfaceLayout(surface: .popup, cards: [.singleChart(U.binding(BuiltinMetrics.cpuUtilization)), .singleChart(U.binding(BuiltinMetrics.memoryPressure, chart: .ring))])
        let edgeLayout = SurfaceLayout(surface: .edgeStrip, cards: [U.card(BuiltinMetrics.cpuUtilization, chart: .ringGroup), U.card(BuiltinMetrics.memoryPressure, chart: .ringGroup)])
        var configuration = controller.currentConfiguration
        for layout in [menuLayout, popupLayout, edgeLayout] { configuration.setLayout(layout) }
        controller.currentConfiguration = configuration
        controller.update(snapshot: sampleSnapshot, layout: menuLayout)
        content.layoutSubtreeIfNeeded()

        XCTAssertTrue(menu === U.views(of: MenuBarPreviewView.self, in: content).first && popup === U.views(of: PopupPreviewView.self, in: content).first
                      && edge === U.views(of: EdgePreviewView.self, in: content).first && dock === U.views(of: DockPreviewView.self, in: content).first
                      && dockTile === U.views(of: DockTileView.self, in: dock).first)
        XCTAssertEqual([menu.cards.count, popup.cards.count, edge.references.count], [3, 2, 2])
        XCTAssertEqual(dock.state.reading.primaryValue, 0.42)
    }

    func testAllLivePreviewsRenderAtOverviewSize() throws {
        let snapshot = sampleSnapshot
        let previews: [(String, NSView)] = [
            ("menu", MenuBarPreviewView(
                cards: [.singleChart(ChartBinding(chart: .stackedBars, metrics: [.local(BuiltinMetrics.cpuUser.name), .local(BuiltinMetrics.cpuSystem.name)]))],
                snapshot: snapshot, monochrome: false, enabled: true
            )),
            ("popup", PopupPreviewView(
                cards: [.singleChart(U.binding(BuiltinMetrics.cpuUtilization)), .singleChart(U.binding(BuiltinMetrics.memoryPressure, chart: .ring))],
                snapshot: snapshot, enabled: true
            )),
            ("edge", EdgePreviewView(edge: .right, offset: 0.35, references: references, snapshot: snapshot, enabled: true)),
            ("dock", DockPreviewView(state: DockPreviewState(
                style: .dual, reading: snapshot.reading(for: [references[0]]), secondaryReading: snapshot.reading(for: [references[1]]),
                title: "CPU", secondaryTitle: "Memory", role: .primary, secondaryRole: .secondary, enabled: true
            ))),
        ]
        for (name, view) in previews {
            XCTAssertGreaterThan(try U.renderPNG(layoutView(view)).count, 1_000, "\(name) rendered blank")
        }
    }

    func testPopupPreviewUpdatesItsCardsAndReadingsInPlace() throws {
        let first = Card.singleChart(U.binding(BuiltinMetrics.cpuUtilization))
        let view = layoutView(PopupPreviewView(cards: [first], snapshot: .empty, enabled: true))
        let second = Card.singleChart(U.binding(BuiltinMetrics.memoryPressure, chart: .ring))
        view.update(cards: [first, second], snapshot: U.snapshot([U.series(BuiltinMetrics.cpuUtilization, 0.42, at: now, expectedInterval: 1)], at: now), enabled: true)
        XCTAssertEqual(view.cards.count, 2)
        XCTAssertFalse(view.isSchematic)
    }

    func testPopupPreviewTitleReadsSnapshotAndBindingDisplayTextForExternalCards() {
        let ref = U.otlpRef("ai.tokens.rate")
        let externalSeries = U.customSeries(
            resource: "worker-1", name: "ai.tokens.rate", points: [ChartPoint(timestamp: now, value: 37.0)],
            title: "Tokens per Second", shortTitle: "Tokens/s", role: .accent, at: now
        )
        let untitledBinding = ChartBinding(chart: .value, metrics: [ref]), untitledCard = Card.singleChart(untitledBinding)
        let view = PopupPreviewView(cards: [untitledCard], snapshot: U.snapshot([externalSeries], at: now), enabled: true)
        XCTAssertEqual(view.previewTitle(for: untitledCard, binding: untitledBinding), "Tokens/s")

        let titledBinding = ChartBinding(chart: .value, metrics: [ref], title: .literal("Custom Binding")), titledCard = Card.singleChart(titledBinding)
        let emptyView = PopupPreviewView(cards: [titledCard], snapshot: .empty, enabled: true)
        XCTAssertEqual(emptyView.previewTitle(for: titledCard, binding: titledBinding), "Custom Binding")
    }

    func testPopupPreviewDrawMarkSkipsStaleReadingsAndHandlesOverflowRanges() throws {
        let huge = Double.greatestFiniteMagnitude
        let heights = try XCTUnwrap(PopupPreviewView.normalizedBarHeights(for: [-huge, 0, huge, .nan, .infinity], maxHeight: 20))
        XCTAssertTrue(heights.count == 3 && heights.allSatisfy(\.isFinite))
        U.assertApprox([(heights[0], 1), (heights[1], 10), (heights[2], 20)], accuracy: 0.001)
        XCTAssertNil(PopupPreviewView.normalizedBarHeights(for: [5, 5], maxHeight: 20))
        XCTAssertEqual(try XCTUnwrap(BarPlotDraw.normalizedFraction(for: 0, in: -huge...huge)), 0.5, accuracy: 0.001)

        try U.withVisualDefaults {
            for chart in [ChartKind.bars, .sparkline] {
                let card = Card.singleChart(U.binding(BuiltinMetrics.cpuUtilization, chart: chart)), samplePoints = points([0.15, 0.85, 0.35, 0.95])
                @MainActor func renderMark(_ snapshot: AppSnapshot) throws -> U.PixelGrid {
                    try XCTUnwrap(U.rasterizeRGBA(layoutView(PopupPreviewView(cards: [card], snapshot: snapshot, enabled: true)), appearance: .aqua))
                }
                let emptyGrid = try renderMark(.empty)
                let staleGrid = try renderMark(U.snapshot([U.series(BuiltinMetrics.cpuUtilization, points: samplePoints, at: now, freshness: .stale(lastSeen: now.addingTimeInterval(-30), reason: .intervalMissed), expectedInterval: 1)], at: now))
                let freshGrid = try renderMark(U.snapshot([U.series(BuiltinMetrics.cpuUtilization, points: samplePoints, at: now, expectedInterval: 1)], at: now))
                let extremeGrid = try renderMark(U.snapshot([U.series(BuiltinMetrics.cpuUtilization, points: points([-huge, 0, huge]), at: now, expectedInterval: 1)], at: now))
                let xRange = Int(18 * emptyGrid.scale)...Int(50 * emptyGrid.scale), yRange = Int(40 * emptyGrid.scale)...Int(80 * emptyGrid.scale)
                XCTAssertTrue(staleGrid.differingPixelCount(from: emptyGrid, xRange: xRange, yRange: yRange) == 0
                              && freshGrid.differingPixelCount(from: emptyGrid, xRange: xRange, yRange: yRange) > 10
                              && extremeGrid.differingPixelCount(from: emptyGrid, xRange: xRange, yRange: yRange) > 5)
            }
        }
    }

    func testThemePreviewCardRendersAcrossChartStylesAndThemes() throws {
        let card = ThemePreviewCard()
        card.frame = NSRect(x: 0, y: 0, width: 560, height: DS.Metrics.settingsThemePreviewHeight)
        XCTAssertTrue(card.isSchematic)
        for style in ChartStyle.allCases {
            try U.withVisualDefaults(theme: .aurora, chartStyle: style) {
                XCTAssertGreaterThan(try U.renderPNG(card).count, 1_500, "ThemePreviewCard rendered blank for \(style)")
            }
        }
    }

    func testEdgeAndPopupPreviewsForwardDescriptorScalingAndSnapshotTitles() throws {
        let ref = U.otlpRef("ai.gpu.util")
        let identity = MetricIdentity(source: "otlp", resource: "worker-1", name: "ai.gpu.util")
        let descriptor = try MetricDescriptor(
            identity: identity, instrument: .gauge, unit: .ratio, shape: .scalar, semantics: .utilization
        )
        let series = U.customSeries(
            resource: "worker-1", name: "ai.gpu.util", points: [ChartPoint(timestamp: now, value: 0.42)],
            title: "AI Utilization", shortTitle: "AI Util", format: .number(fractionDigits: 2), role: .accent, at: now
        )
        let snapshot = AppSnapshot(series: [series], descriptors: [identity: descriptor], generatedAt: now)

        let edge = layoutView(EdgePreviewView(edge: .right, offset: 0.5, references: [ref], snapshot: snapshot, enabled: true))
        let item = edge.previewItem(at: 0)
        XCTAssertEqual(try XCTUnwrap(item.reading.fraction), 0.42, accuracy: 0.001)
        XCTAssertEqual(item.label, "AI Util")
        edge.setHovered(true)
        XCTAssertGreaterThan(try U.renderPNG(edge).count, 500)

        let card = Card.singleChart(ChartBinding(chart: .ring, metrics: [ref]))
        let popup = layoutView(PopupPreviewView(cards: [card], snapshot: snapshot, enabled: true))
        let summary = popup.cardSummary(card)
        XCTAssertEqual(try XCTUnwrap(summary.item.fraction), 0.42, accuracy: 0.001)
        XCTAssertEqual(summary.title, "AI Util")
        XCTAssertGreaterThan(try U.renderPNG(popup).count, 500)
    }

    func testMenuBarSpacingUpdatesPreviewAndWidthMeterImmediately() throws {
        let cards = [U.card(BuiltinMetrics.cpuUtilization), U.card(BuiltinMetrics.memoryPressure)]
        let preview = MenuBarPreviewView()
        let compactW = preview.update(cards: cards, modes: [:], options: [:], snapshot: sampleSnapshot, gap: MenuBarSpacing.compact.gap, monochrome: false)
        let regularW = preview.update(cards: cards, modes: [:], options: [:], snapshot: sampleSnapshot, gap: MenuBarSpacing.regular.gap, monochrome: false)
        XCTAssertEqual(regularW - compactW, MenuBarSpacing.regular.gap - MenuBarSpacing.compact.gap, accuracy: 0.01)

        let h = try SettingsTestHarness(settings: U.settings { $0.menuBarSpacing = .regular }, page: .menuBar, fresh: true) {
            $0.menuBarAvailableWidth = 300
            $0.update(snapshot: sampleSnapshot, layout: U.menuBarLayout(cards))
        }
        let scene = try XCTUnwrap(U.views(of: MenuBarPreviewView.self, in: h.content).first)
        let meter = try XCTUnwrap(U.views(of: MenuBarWidthMeter.self, in: h.content).first)
        let widthBefore = try XCTUnwrap(scene.stripImage?.size.width), readoutBefore = try XCTUnwrap(meter.accessibilityValue() as? String)
        let picker = try h.popup("settings.spacing")
        U.selectPopup(picker, at: try XCTUnwrap(MenuBarSpacing.allCases.firstIndex(of: .compact)))
        let widthAfter = try XCTUnwrap(scene.stripImage?.size.width), readoutAfter = try XCTUnwrap(meter.accessibilityValue() as? String)
        XCTAssertEqual(widthBefore - widthAfter, MenuBarSpacing.regular.gap - MenuBarSpacing.compact.gap, accuracy: 0.01)
        XCTAssertNotEqual(readoutBefore, readoutAfter)

        h.select(.overview)
        let overviewPreview = try XCTUnwrap(U.views(of: MenuBarPreviewView.self, in: h.content).first)
        let overviewCompact = try XCTUnwrap(overviewPreview.stripImage?.size.width)
        h.apply { $0.menuBarSpacing = .regular }
        let overviewRegular = try XCTUnwrap(overviewPreview.stripImage?.size.width)
        XCTAssertEqual(overviewRegular - overviewCompact, MenuBarSpacing.regular.gap - MenuBarSpacing.compact.gap, accuracy: 0.01)
    }
}

/// Pins that the bundled `Stat3.icns` resource loads via `Bundle.module`, scales cleanly to
/// requested sizes, and draws in the settings window across both appearances.
@MainActor
final class AppIconTests: XCTestCase {
    func testBundledModuleIconLoadsWithExpectedGridMargins() throws {
        let icon = try XCTUnwrap(AppIcon.moduleIcon(), "Stat3.icns must be bundled in Stat3UI")
        let bitmaps = icon.representations.compactMap { $0 as? NSBitmapImageRep }
        let largest = try XCTUnwrap(bitmaps.max { $0.pixelsWide < $1.pixelsWide })
        XCTAssertGreaterThanOrEqual(largest.pixelsWide, 256, "the bundled icon includes a 2x 128pt bitmap")
        XCTAssertEqual(largest.pixelsWide, largest.pixelsHigh)

        let corner = try XCTUnwrap(largest.colorAt(x: 2, y: 2))
        XCTAssertLessThan(corner.alphaComponent, 0.05, "outside the icon grid stays transparent")

        let center = try XCTUnwrap(largest.colorAt(x: largest.pixelsWide / 2, y: largest.pixelsHigh / 2))
        XCTAssertGreaterThan(center.alphaComponent, 0.95, "the icon plate is opaque at its centre")
    }

    func testImageRespectsRequestedSize() throws {
        let icon = AppIcon.image(size: 64)
        XCTAssertEqual(icon.size, NSSize(width: 64, height: 64))
        XCTAssertFalse(icon.representations.isEmpty)

        let clamped = AppIcon.image(size: 0)
        XCTAssertEqual(clamped.size, NSSize(width: 1, height: 1))
    }

    /// The settings window draws the brand row in both appearances; the material changes around
    /// it, the mark does not.
    func testTheSettingsWindowStillDrawsInBothAppearances() throws {
        let (_, content) = try UITestSupport.settingsWindow(page: .dock)
        let sidebar = try XCTUnwrap(UITestSupport.views(of: NSVisualEffectView.self, in: content).first)
        for appearance in [NSAppearance.Name.aqua, .darkAqua] {
            content.appearance = NSAppearance(named: appearance)
            content.layoutSubtreeIfNeeded()

            XCTAssertFalse(sidebar.dataWithPDF(inside: sidebar.bounds).isEmpty,
                           "the settings window draws in \(appearance.rawValue)")
            let rep = try XCTUnwrap(UITestSupport.renderBitmap(sidebar, appearance: appearance))
            XCTAssertGreaterThan(rep.pixelsWide, 0)
        }
    }
}
