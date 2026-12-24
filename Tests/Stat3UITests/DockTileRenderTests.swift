import AppKit
import XCTest
@testable import Stat3Charts
@testable import Stat3Model
@testable import Stat3UI

/// The Dock hands `DockTileView` a 128pt canvas, while settings previews reuse the same view at
/// shelf size. These tests pin scaling, styles, RingScale, VoiceOver, non-finite safety, and caching.
@MainActor
final class DockTileRenderTests: XCTestCase {
    private typealias U = UITestSupport
    private let now = U.referenceDate

    private func reading(value: Double, points: Int = 10, name: MetricName = "local.cpu.usage") -> ChartReading {
        let samples = (0..<points).map { ChartPoint(timestamp: now.addingTimeInterval(Double($0) * 2), value: value) }
        return ChartReading(series: [U.customSeries(source: "local", resource: "local", name: name, points: samples, title: "CPU", format: .percent(fractionDigits: 0), at: now)])
    }
    private func localSeries(_ metric: BuiltinMetric, _ value: Double) -> ChartSeries { U.series(name: metric.name, value, at: now, expectedInterval: 1) }
    private func makeTile(style: DockIconStyle = .bars, appearance: NSAppearance.Name = .aqua, primary: ChartReading? = nil,
                          secondary: ChartReading? = nil, title: String = "CPU", secondaryTitle: String = "Memory",
                          descriptor: MetricDescriptor? = nil, frame: NSRect = DS.Metrics.dockTileBounds) -> DockTileView {
        let view = DockTileView(frame: frame)
        (view.appearance, view.style, view.title, view.secondaryTitle, view.descriptor) = (NSAppearance(named: appearance), style, title, secondaryTitle, descriptor)
        if let primary { view.reading = primary }
        if let secondary { view.secondaryReading = secondary }
        return view
    }
    private func previewState(style: DockIconStyle = .bars, primary: ChartReading, secondary: ChartReading = ChartReading(),
                              secondaryTitle: String = "Memory", descriptor: MetricDescriptor? = nil) -> DockPreviewState {
        DockPreviewState(style: style, reading: primary, secondaryReading: secondary, title: "CPU",
                         secondaryTitle: secondaryTitle, role: .primary, secondaryRole: .secondary, enabled: true, descriptor: descriptor)
    }

    func testTheSmallPreviewKeepsThe128PointProportions() {
        for size in [CGFloat(128), 52, 40] {
            let view = DockTileView(frame: NSRect(x: 0, y: 0, width: size, height: size)), factor = size / DS.Metrics.dockTileSize
            U.assertApprox([(view.canvasScale, factor), (view.plotRect.height, DS.Metrics.dockIconBarAreaHeight * factor)], accuracy: 0.001)
            let plate = view.bounds.insetBy(dx: DS.Metrics.dockIconPlateInset * factor, dy: DS.Metrics.dockIconPlateInset * factor)
            XCTAssertTrue(view.plotRect.minY >= plate.minY && view.plotRect.maxY <= plate.maxY)
            let line = NSAttributedString(string: "88%", attributes: [.font: DS.Font.dockTileValue(height: plate.height)])
            XCTAssertGreaterThanOrEqual(plate.maxY - DS.Metrics.dockIconValueTopInset * factor - line.size().height, view.plotRect.maxY - 0.5, "reading must not overlap bars (\(size)pt)")

            // Dual mode title and value rectangles stay inside each row and never overlap.
            let dualContent = plate.insetBy(dx: 13 * factor, dy: 13 * factor)
            let rowRect = NSRect(x: dualContent.minX, y: dualContent.minY, width: dualContent.width, height: dualContent.height / 2)
            let dual = DockTileView.dualTextRects(in: rowRect, textX: rowRect.minX + 6, textW: max(8, rowRect.width - 6),
                                                  labelFont: DS.Font.dockTileDualLabel(height: plate.height),
                                                  valueFont: DS.Font.dockTileDualValue(height: plate.height))
            XCTAssertGreaterThanOrEqual(dual.title.minY, dual.value.maxY - 0.01, "dual value must not overlap title (\(size)pt)")
            XCTAssertTrue(dual.value.minY >= rowRect.minY - 0.01 && dual.title.maxY <= rowRect.maxY + 0.01, "dual text stays inside row (\(size)pt)")
        }
    }

    func testAReadingRendersAtShelfSize() throws {
        let rep = try XCTUnwrap(U.renderBitmap(makeTile(primary: reading(value: 0.5), frame: NSRect(x: 0, y: 0, width: 40, height: 40)), appearance: .aqua))
        XCTAssertTrue(rep.pixelsWide > 0 && rep.pixelsHigh > 0)
    }

    func testAllFourDockStylesDrawDistinctMarksAndFollowLiveReadings() throws {
        let signatures = try DockIconStyle.allCases.map { style -> Data in
            let data = try U.renderPNG(makeTile(style: style, primary: reading(value: 0.42), secondary: reading(value: 0.64)))
            XCTAssertGreaterThan(data.count, 1_000, "\(style.rawValue) rendered blank")
            return data
        }
        XCTAssertTrue(DockIconStyle.allCases == [.bars, .history, .ring, .dual] && Set(signatures).count == DockIconStyle.allCases.count)
        for style in [DockIconStyle.ring, .dual] {
            let view = makeTile(style: style, primary: reading(value: 0.2), secondary: reading(value: 0.3)), before = try U.renderPNG(view)
            (view.reading, view.secondaryReading) = (reading(value: 0.8), reading(value: 0.9))
            XCTAssertNotEqual(before, try U.renderPNG(view), "\(style.rawValue) did not repaint a new reading")
        }
    }

    func testRingScaleUsesHonestDenominatorsFloorsAndVisualArcDifference() throws {
        let exactCases: [(BuiltinMetric, Double, Double)] = [
            (BuiltinMetrics.cpuTemperature, 35, 35.0 / 105.0), (BuiltinMetrics.cpuTemperature, 95, 95.0 / 105.0),
            (BuiltinMetrics.fanSpeed, 1_200, 0.3), (BuiltinMetrics.cpuFrequency, 3_200_000_000, 3_200_000_000 / 4_500_000_000),
        ]
        let fractions = try exactCases.map { metric, value, expected -> Double in
            let fraction = try XCTUnwrap(RingScale.fraction(for: localSeries(metric, value)))
            XCTAssertEqual(fraction, expected, accuracy: 0.001)
            return fraction
        }
        XCTAssertTrue(try fractions[1] > fractions[0] + 0.5 && XCTUnwrap(RingScale.fraction(for: localSeries(BuiltinMetrics.powerTotal, 5))) < 0.15)

        let count = U.customSeries(source: "local", resource: "local", name: "custom.count", points: [ChartPoint(timestamp: now, value: 1)],
                                   title: "Count", format: .number(fractionDigits: 0), role: .secondary, at: now, expectedInterval: 1)
        for (series, label) in [(localSeries(BuiltinMetrics.networkIO, 1_024), "1 KB/s is not a full rate ring"),
                                (localSeries(BuiltinMetrics.memoryUsed, 1_024), "1 KB is not a full byte ring"),
                                (count, "a single count is not a full default ring")] {
            let fraction = try XCTUnwrap(RingScale.fraction(for: series))
            XCTAssertTrue(fraction > 0 && fraction < 0.1, label)
        }

        let low = try U.renderPNG(makeTile(style: .ring, appearance: .darkAqua, primary: ChartReading(series: [localSeries(BuiltinMetrics.cpuTemperature, 35)])))
        let hot = makeTile(style: .ring, appearance: .darkAqua, primary: ChartReading(series: [localSeries(BuiltinMetrics.cpuTemperature, 95)]))
        let high = try U.renderPNG(hot)
        XCTAssertNotEqual(low, high, "35 °C and 95 °C must not draw the same arc")
        hot.reading = ChartReading(series: [localSeries(BuiltinMetrics.powerTotal, 5)])
        XCTAssertNotEqual(high, try U.renderPNG(hot), "5 W is not a near-full power ring")
    }

    func testRingDockTileForwardsMetricDescriptorForOTLPNumberMetrics() throws {
        let cases: [(MetricName, MetricUnit, MetricSemantics, Double, Double)] = [
            ("ai.gpu.util", .ratio, .utilization, 0.5, 0.5),
            ("ai.gpu.temp", .celsius, .temperature, 52.5, 52.5 / RingScale.temperatureCeilingCelsius),
            ("ai.gpu.power", .watt, .power, 30, 30.0 / RingScale.powerCeilingWatts),
            ("ai.gpu.freq", .hertz, .frequency, 2_250_000_000, 0.5),
        ]
        let tile = DockTileView(frame: DS.Metrics.dockTileBounds), settings = U.settings { ($0.dockTileEnabled, $0.dockIconStyle) = (true, .ring) }
        tile.appearance = NSAppearance(named: .darkAqua)
        var displays = 0
        tile.displayHandler = { displays += 1 }
        for (name, unit, semantics, value, expected) in cases {
            let desc = try U.otlpDescriptor(name, unit: unit, semantics: semantics)
            let series = U.customSeries(resource: "worker-1", name: name, points: [ChartPoint(timestamp: now, value: value)], title: "AI", format: .number(fractionDigits: 2), at: now)
            let layout = SurfaceLayout(surface: .dock, cards: [.singleChart(ChartBinding(chart: .ring, metrics: [U.otlpRef(name)]))])
            let state = DockPreviewState.resolve(layout: layout, settings: settings, snapshot: AppSnapshot(series: [series], descriptors: [desc.identity: desc], generatedAt: now))
            XCTAssertEqual(state.descriptor, desc)
            guard case .ring(let actual) = tile.visualFingerprint(for: state).plot else { return XCTFail("expected ring fingerprint for \(name.rawValue)") }
            XCTAssertEqual(try XCTUnwrap(actual), expected, accuracy: 0.001, name.rawValue)
            if name == "ai.gpu.util" {
                let withoutDesc = previewState(style: .ring, primary: ChartReading(series: [series]), descriptor: nil)
                XCTAssertEqual(try XCTUnwrap(RingScale.fraction(for: series)), 0.005, accuracy: 0.0001)
                XCTAssertTrue(tile.updateDockTile(withoutDesc))
                let fallbackPNG = try U.renderPNG(tile)
                XCTAssertTrue(tile.updateDockTile(state) && tile.descriptor == desc)
                XCTAssertNotEqual(fallbackPNG, try U.renderPNG(tile), "OTLP utilization ring must render descriptor-scaled arc instead of countFloor=100")
            }
        }
        let (session, presenter) = try U.presenter(prefix: "stat3-dock-descriptor", in: self)
        defer {
            session.updateSettings { $0.dockTileEnabled = false }
            presenter.applySettings(.empty)
        }
        let desc = try U.otlpDescriptor("ai.gpu.util", unit: .ratio, semantics: .utilization)
        let series = U.customSeries(resource: "worker-1", name: "ai.gpu.util", points: [ChartPoint(timestamp: now, value: 0.5)], title: "AI", format: .number(fractionDigits: 2), at: now)
        session.setLayout(SurfaceLayout(surface: .dock, cards: [.singleChart(ChartBinding(chart: .ring, metrics: [U.otlpRef("ai.gpu.util")]))]))
        session.updateSettings { ($0.dockTileEnabled, $0.dockIconStyle) = (true, .ring) }
        presenter.applySettings(AppSnapshot(series: [series], descriptors: [desc.identity: desc], generatedAt: now))
        XCTAssertEqual(presenter.dockTileView?.descriptor, desc)
        XCTAssertGreaterThan(displays, 0)
    }

    func testDockStylesDecodeBackwardCompatiblyAndExposeSettingsControls() throws {
        for (json, expectedStyle) in DockIconStyle.allCases.map({ ("{\"dockIconStyle\":\"\($0.rawValue)\"}", $0) }) + [("{}", DockIconStyle.bars)] {
            let decoded = try U.decode(UserSettings.self, json)
            XCTAssertTrue(decoded.dockIconStyle == expectedStyle && decoded.dockSecondaryMetric == .memory)
        }
        let (_, content) = try U.settingsWindow(settings: U.settings { $0.dockIconStyle = .dual }, page: .dock)
        XCTAssertEqual(U.views(of: NSSegmentedControl.self, in: content).first { $0.segmentCount == DockIconStyle.allCases.count }?.segmentCount, 4)
        XCTAssertEqual(U.popupLabeled("settings.dock.secondaryMetric", in: content)?.isEnabled, true, "the Dual style enables the secondary picker")
    }

    func testPixelMatrixBarsDrawVisibleUpwardBricksInUnflippedDockTile() throws {
        try U.withVisualDefaults {
            @MainActor func render(style: ChartStyle, value: Double) throws -> U.PixelGrid {
                DS.chartStyle = style
                return try XCTUnwrap(U.rasterizeRGBA(makeTile(style: .bars, primary: reading(value: value)), appearance: .darkAqua))
            }
            let empty = try render(style: .pixelMatrix, value: 0), pixel = try render(style: .pixelMatrix, value: 75), fine = try render(style: .fineTicks, value: 75)
            let view = DockTileView(frame: DS.Metrics.dockTileBounds), scale = pixel.scale, plot = view.plotRect
            XCTAssertFalse(view.isFlipped, "DockTileView is an unflipped host")
            let xRange = Int((plot.minX * scale).rounded(.up))...(Int((plot.maxX * scale).rounded(.down)) - 1)
            let yRange = Int(((view.bounds.height - plot.maxY) * scale).rounded(.up))...(Int(((view.bounds.height - plot.minY) * scale).rounded(.down)) - 1)
            XCTAssertTrue(empty.differingPixelCount(from: pixel, xRange: xRange, yRange: yRange) > 50 && fine.differingPixelCount(from: pixel, xRange: xRange, yRange: yRange) > 10)
        }
    }

    func testTheDockPreviewEmbedsTheLiveTileAndUpdatesInPlace() throws {
        let state = previewState(primary: reading(value: 0.42), secondary: reading(value: 0.64)), preview = DockPreviewView(state: state)
        preview.frame = NSRect(x: 0, y: 0, width: 320, height: 108)
        preview.layoutSubtreeIfNeeded()
        let tile = try XCTUnwrap(U.views(of: DockTileView.self, in: preview).first)
        XCTAssertTrue(!preview.isSchematic && U.views(of: DockTileView.self, in: preview).count == 1 && tile.style == .bars)

        var next = state
        (next.style, next.reading) = (.dual, reading(value: 0.78))
        preview.update(next)
        preview.layoutSubtreeIfNeeded()
        XCTAssertTrue(try XCTUnwrap(U.views(of: DockTileView.self, in: preview).first) === tile && tile.style == .dual && preview.state.style == .dual && preview.state.reading == next.reading)
        XCTAssertFalse(U.texts(in: preview, includeButtons: false, includeEmpty: true).contains(L10n.shared.text("settings.schematic")))
    }

    func testDockTileVoiceOverNonFiniteAndDegenerateBoundsSafety() {
        let view = DockTileView(frame: DS.Metrics.dockTileBounds)
        XCTAssertTrue(view.isAccessibilityElement() && view.accessibilityRole() == .valueIndicator && view.accessibilityLabel() == "CPU" && view.accessibilityValue() as? String == MetricFormatter.missing)
        view.reading = reading(value: 42)
        XCTAssertEqual(view.accessibilityValue() as? String, "42%")
        (view.style, view.secondaryTitle, view.secondaryReading) = (.dual, "Memory", reading(value: 64))
        XCTAssertEqual([view.accessibilityLabel(), view.accessibilityValue() as? String], ["CPU · Memory", "CPU 42% · Memory 64%"])

        for bad in [Double.nan, .infinity, -.infinity] {
            let badTile = makeTile(style: .bars, primary: reading(value: bad))
            XCTAssertEqual(badTile.accessibilityValue() as? String, MetricFormatter.missing)
            for style in [DockIconStyle.bars, .ring] {
                badTile.style = style
                XCTAssertNotNil(U.renderBitmap(badTile, appearance: .darkAqua))
            }
        }
        let dualBad = makeTile(style: .dual, primary: reading(value: 42), secondary: reading(value: .nan))
        XCTAssertTrue(dualBad.accessibilityValue() as? String == "CPU 42% · Memory \(MetricFormatter.missing)" && U.renderBitmap(dualBad, appearance: .darkAqua) != nil)

        for (w, h) in [(0.0, 0.0), (0.2, 0.2), (1.0, 1.0), (4.0, 4.0), (128.0, 6.0), (6.0, 128.0)] {
            for style in DockIconStyle.allCases {
                let tile = makeTile(style: style, primary: reading(value: 65), secondary: reading(value: 45), frame: NSRect(x: 0, y: 0, width: w, height: h))
                XCTAssertTrue(tile.canvasScale.isFinite && tile.canvasScale > 0 && tile.plotRect.width >= 0 && tile.plotRect.height >= 0)
                if w >= 1 && h >= 1 { XCTAssertNotNil(U.renderBitmap(tile, appearance: .darkAqua)) } else { tile.draw(tile.bounds) }
            }
        }
    }

    func testSplitValueAndUnitPreservesSpaceAndNBSPGroupingSeparators() {
        for (input, number, unit) in [
            ("42%", "42", "%"), ("42.5 GB", "42.5", " GB"), ("-12.4 W", "-12.4", " W"), ("+3.5 W", "+3.5", " W"),
            ("\u{2212}12,4 W", "\u{2212}12,4", " W"), (MetricFormatter.missing, MetricFormatter.missing, ""), ("-foo", "-foo", ""), ("", "", ""),
            ("1\u{202F}234 W", "1\u{202F}234", " W"), ("1\u{202F}234,5\u{202F}%", "1\u{202F}234,5", "\u{202F}%"),
            ("1\u{202F}234", "1\u{202F}234", ""), ("1\u{00A0}234\u{00A0}MB", "1\u{00A0}234", "\u{00A0}MB"),
            ("1\u{00A0}234\u{00A0}567 B", "1\u{00A0}234\u{00A0}567", " B"), ("1 234 MB", "1 234", " MB"),
        ] {
            let shared = ReadingText.splitValueAndUnit(input)
            XCTAssertEqual([shared.number, shared.unit], [number, unit], "split mismatch for \(input.debugDescription)")
        }
        let frenchSplit = ReadingText.splitValueAndUnit(MetricFormatter(locale: Locale(identifier: "fr_FR")).string(value: 1_234.5, format: .power))
        XCTAssertTrue(frenchSplit.unit == " W" && frenchSplit.number.contains("234"), "grouped French digits stay in number: \(frenchSplit)")
    }

    func testDockTileFingerprintSkipsIdleRepaintsAndInvalidatesOnVisualChanges() throws {
        try U.withVisualDefaults(restoreMenus: true) {
            let (session, presenter) = try U.presenter(prefix: "stat3-dock-cache", in: self)
            defer {
                session.updateSettings { $0.dockTileEnabled = false }
                presenter.applySettings(.empty)
            }
            @MainActor func dockSnapshot(cpu: Double, memory: Double = 0.50, at date: Date, freshness: Freshness? = nil) -> AppSnapshot {
                U.snapshot([
                    U.series(BuiltinMetrics.cpuUtilization, cpu, resource: "local", at: date, freshness: freshness, expectedInterval: 2, pointCount: 10, step: 2),
                    U.series(BuiltinMetrics.memoryUtilization, memory, resource: "local", at: date, expectedInterval: 2, pointCount: 10, step: 2),
                ], hostResource: "local", at: date)
            }
            session.updateSettings { ($0.dockTileEnabled, $0.dockIconStyle) = (true, .bars) }
            let snap0 = dockSnapshot(cpu: 0.42, at: now)
            presenter.applySettings(snap0)
            let tile = try XCTUnwrap(presenter.dockTileView)
            var rawDisplayCalls = 0
            tile.displayHandler = {
                rawDisplayCalls += 1
                _ = U.renderBitmap(tile, appearance: nil)
            }
            tile.invalidateDisplayCache()

            let computesBeforeFirst = tile.barPlotComputeCount
            presenter.update(snap0)
            XCTAssertEqual([rawDisplayCalls, tile.barPlotComputeCount - computesBeforeFirst], [1, 1], "updateDockTile + draw(_:) must reuse cached BarColumns")
            var lastDisplay = presenter.dockDisplayCount
            for idle in [snap0, dockSnapshot(cpu: 0.42, at: now.addingTimeInterval(2))] {
                presenter.update(idle)
                XCTAssertEqual([rawDisplayCalls, presenter.dockDisplayCount], [1, lastDisplay])
            }

            @MainActor func expectRepaint(_ label: String, action: () -> Void) {
                let beforeRaw = rawDisplayCalls
                action()
                XCTAssertEqual([rawDisplayCalls, presenter.dockDisplayCount], [beforeRaw + 1, lastDisplay + 1], "\(label) must invalidate cache and repaint")
                lastDisplay = presenter.dockDisplayCount
            }
            let snap75 = dockSnapshot(cpu: 0.75, at: now.addingTimeInterval(4))
            expectRepaint("value change") { presenter.update(snap75) }
            expectRepaint("availability change") { presenter.update(dockSnapshot(cpu: 0.75, at: now.addingTimeInterval(6), freshness: .stale(lastSeen: now, reason: .intervalMissed))) }
            expectRepaint("style change") {
                session.updateSettings { $0.dockIconStyle = .dual }
                presenter.applyDockSetting(snap75)
            }
            let rawBeforeDualIdle = rawDisplayCalls
            presenter.update(dockSnapshot(cpu: 0.754, memory: 0.504, at: now.addingTimeInterval(8)))
            XCTAssertEqual(rawDisplayCalls, rawBeforeDualIdle, "unchanged dual readout must skip display()")

            expectRepaint("metric change") {
                session.updateSettings { $0.dockSecondaryMetric = .gpu }
                presenter.applyDockSetting(snap75)
            }
            for (label, mutate, apply) in [
                ("theme change", { DS.theme = .ember }, { presenter.themeDidChange(snap75) }),
                ("chartStyle change", { DS.chartStyle = .pixelMatrix }, { presenter.themeDidChange(snap75) }),
                ("appearance change", { NSApp.appearance = NSAppearance(named: .darkAqua) }, { presenter.update(snap75) }),
                ("language change", { L10n.shared.language = .simplifiedChinese }, { presenter.rebuildLocalized(snap75) }),
                ("increaseContrast override on", { DS.Color.increaseContrastOverride = true }, { presenter.update(snap75) }),
                ("increaseContrast override off", { DS.Color.increaseContrastOverride = false }, { presenter.update(snap75) }),
            ] as [(String, () -> Void, () -> Void)] {
                expectRepaint(label) {
                    mutate()
                    apply()
                }
            }

            let standalone = DockTileView(frame: DS.Metrics.dockTileBounds)
            var standaloneDisplays = 0
            standalone.displayHandler = { standaloneDisplays += 1 }
            let stateA = previewState(primary: reading(value: 42, name: "custom.metric.a"), secondary: reading(value: 64, name: "custom.secondary.a"), secondaryTitle: "Mem")
            let stateB = previewState(primary: reading(value: 42, name: "custom.metric.b"), secondary: reading(value: 64, name: "custom.secondary.b"), secondaryTitle: "Mem")
            XCTAssertTrue(standalone.updateDockTile(stateA) && !standalone.updateDockTile(stateB) && standaloneDisplays == 1)
        }
    }

    func testDualDockTileMirrorsMarkersAndTextInRTL() throws {
        try U.withVisualDefaults(theme: .aurora, appearance: .darkAqua) {
            let primary = reading(value: 42), secondary = reading(value: 64)
            let tile = makeTile(style: .dual, appearance: .darkAqua, primary: primary, secondary: secondary, title: "CPU", secondaryTitle: "Mem")
            let state = previewState(style: .dual, primary: primary, secondary: secondary, secondaryTitle: "Mem")

            tile.userInterfaceLayoutDirection = .leftToRight
            let ltrFingerprint = tile.visualFingerprint(for: state), (ltrRep, scale) = try U.renderScaledBitmap(tile, appearance: .darkAqua)
            tile.userInterfaceLayoutDirection = .rightToLeft
            let rtlFingerprint = tile.visualFingerprint(for: state), (rtlRep, _) = try U.renderScaledBitmap(tile, appearance: .darkAqua)
            XCTAssertTrue(ltrFingerprint != rtlFingerprint && ltrRep.tiffRepresentation != rtlRep.tiffRepresentation)

            let plateInset = DS.Metrics.dockIconPlateInset, leftX = plateInset + 14, rightX = DS.Metrics.dockTileSize - plateInset - 14
            let primaryY = plateInset + 32, secondaryY = DS.Metrics.dockTileSize - plateInset - 32
            for (y, expected) in [(primaryY, try XCTUnwrap(U.srgbColor(.primary))), (secondaryY, try XCTUnwrap(U.srgbColor(.secondary)))] {
                for (rep, nearX, farX) in [(ltrRep, leftX, rightX), (rtlRep, rightX, leftX)] {
                    XCTAssertTrue(try U.colorDistance(U.srgbPixel(rep, scale: scale, nearX, y), expected) < 0.15
                                  && U.colorDistance(U.srgbPixel(rep, scale: scale, farX, y), expected) > 0.15)
                }
            }
        }
    }
}

/// Dock surface layout as source of truth: metric mapping, click fallback, OTLP selection, persistence, and popup syncing.
@MainActor
final class DockLayoutTests: XCTestCase {
    private typealias U = UITestSupport

    private func dockLayout(_ metrics: [MetricRef], title: DisplayText? = nil) -> SurfaceLayout {
        SurfaceLayout(surface: .dock, cards: [.singleChart(ChartBinding(chart: .value, metrics: metrics, title: title))])
    }

    func testDockMetricMappingAndClickDestinationDefaults() throws {
        XCTAssertEqual(
            Set([DockIconMetric.temperature, .gpuTemperature, .fan, .power, .frequency].map(\.metricName)),
            [BuiltinMetrics.cpuTemperature.name, BuiltinMetrics.gpuTemperature.name, BuiltinMetrics.fanSpeed.name, BuiltinMetrics.powerTotal.name, BuiltinMetrics.cpuFrequency.name]
        )
        XCTAssertEqual([UserSettings().dockClickAction, try U.decode(UserSettings.self, "{}").dockClickAction], [.togglePopup, .togglePopup])
        for (action, popup, visible, hasItem, expected) in [
            (DockClickAction.togglePopup, true, true, true, AppController.DockClickDestination.popup),
            (.togglePopup, false, true, true, .settings), (.togglePopup, true, false, false, .settings), (.openSettings, true, true, true, .settings),
        ] {
            XCTAssertEqual(AppController.dockClickDestination(action: action, popupEnabled: popup, menuBarItemVisible: visible, hasStatusItem: hasItem), expected)
        }
    }

    func testDockPageOffersSelectsAndPersistsExternalOTLPScalarMetric() throws {
        let scalar = try U.otlpDescriptor("ai.tokens.rate"), multi = try U.otlpDescriptor("ai.queue.buckets", shape: .multiSeries)
        let declaration = SourceDeclaration(source: "otlp", metrics: [
            DeclaredMetric(name: "ai.tokens.rate", title: "Tokens/s", unit: .one, shape: .scalar),
            DeclaredMetric(name: "ai.queue.buckets", title: "Queue Buckets", unit: .one, shape: .multiSeries),
        ])
        var updatedDockLayout: SurfaceLayout?
        let (controller, _) = try U.settingsWindow(page: .dock) {
            $0.currentConfiguration = Configuration(layouts: [Configuration.factory.layout(for: .dock)!])
            $0.snapshot = AppSnapshot(descriptors: [scalar.identity: scalar, multi.identity: multi], declarations: [declaration])
            $0.onAction = { if case .updateLayout(let layout) = $0, layout.surface == .dock { updatedDockLayout = layout } }
        }
        let pageView = try XCTUnwrap(controller.pageView), popup = try XCTUnwrap(pageView.dockMetricPopup), expectedRef = U.otlpRef("ai.tokens.rate")
        XCTAssertTrue(popup.itemTitles.contains("Tokens/s") && !popup.itemTitles.contains("Queue Buckets"))
        U.selectPopup(popup, at: try XCTUnwrap(popup.itemTitles.firstIndex(of: "Tokens/s")))
        XCTAssertTrue(try XCTUnwrap(updatedDockLayout?.cards.first?.primaryChart).metrics == [expectedRef] && pageView.dockPreviewState.title == "Tokens/s")

        let secondaryPopup = try XCTUnwrap(pageView.dockSecondaryMetricPopup)
        XCTAssertTrue(secondaryPopup.itemTitles.contains("Tokens/s"))
        U.selectPopup(secondaryPopup, at: try XCTUnwrap(secondaryPopup.itemTitles.firstIndex(of: "Tokens/s")))
        XCTAssertEqual(try XCTUnwrap(updatedDockLayout?.cards.first?.primaryChart).metrics.last, expectedRef)

        let store = ConfigurationStore(directory: try U.tempDirectory(prefix: "stat3-dock-persistence", in: self))
        ConfigurationSession(files: store).setLayout(dockLayout([expectedRef], title: .literal("Tokens/s")))
        XCTAssertEqual(ConfigurationSession(files: store).configuration.layout(for: .dock)?.cards.first?.primaryChart?.metrics, [expectedRef])
    }

    func testDualDockPreviewOfflineFallbacksAndMultiHostDisambiguation() throws {
        let now = U.referenceDate, settings = U.settings { $0.dockIconStyle = .dual }
        let offlinePrimary = dockLayout([U.otlpRef("ai.tokens.rate"), .local(BuiltinMetrics.memoryUtilization.name)], title: .literal("Tokens/s"))
        let offlinePrimaryState = DockPreviewState.resolve(layout: offlinePrimary, settings: settings, snapshot: U.snapshot([U.series(BuiltinMetrics.memoryUtilization, 0.64, at: now)], at: now))
        XCTAssertTrue(offlinePrimaryState.reading.series.isEmpty && offlinePrimaryState.title == "Tokens/s" && offlinePrimaryState.secondaryReading.primary?.latest?.value == 0.64)

        let cpuSeries = U.series(BuiltinMetrics.cpuUtilization, 0.35, at: now)
        let offlineSecondary = dockLayout([.local(BuiltinMetrics.cpuUtilization.name), U.otlpRef("ai.queue.depth", resource: "worker-2")])
        let undeclaredTitle = DockPreviewState.resolve(layout: offlineSecondary, settings: settings, snapshot: U.snapshot([cpuSeries], at: now)).secondaryTitle
        XCTAssertTrue(undeclaredTitle == "ai.queue.depth" && undeclaredTitle != L10n.shared.text(DockIconMetric.memory.titleKey))

        let declaredSnapshot = AppSnapshot(series: [cpuSeries], hostResource: "local",
                                           declarations: [SourceDeclaration(source: "otlp", metrics: [DeclaredMetric(name: "ai.queue.depth", title: "Queue Depth", unit: .one, shape: .scalar)])], generatedAt: now)
        XCTAssertEqual(DockPreviewState.resolve(layout: offlineSecondary, settings: settings, snapshot: declaredSnapshot).secondaryTitle, "Queue Depth")

        let desc1 = try U.otlpDescriptor("ai.tokens.rate", resource: "worker-1"), desc2 = try U.otlpDescriptor("ai.tokens.rate", resource: "worker-2")
        let layout = dockLayout([U.otlpRef("ai.tokens.rate", resource: "worker-1"), U.otlpRef("ai.tokens.rate", resource: "worker-2")], title: .literal("Tokens/s · worker-1"))
        let (controller, _) = try U.settingsWindow(page: .dock) {
            $0.currentConfiguration = Configuration(layouts: [layout])
            $0.snapshot = AppSnapshot(series: [U.tokenSeries(resource: "worker-1", value: 40, at: now), U.tokenSeries(resource: "worker-2", value: 80, at: now)],
                                      descriptors: [desc1.identity: desc1, desc2.identity: desc2], hostResource: "local", generatedAt: now)
        }
        let pageView = try XCTUnwrap(controller.pageView)
        XCTAssertEqual([pageView.dockPrimaryTitle, pageView.dockPreviewState.title, pageView.dockPreviewState.secondaryTitle], ["Tokens/s · worker-1", "Tokens/s · worker-1", "Tokens/s · worker-2"])
    }

    func testPopUpSyncItemsPreservesDuplicateTitlesWithoutChurningMenu() throws {
        let popup = NSPopUpButton(frame: .zero, pullsDown: false), titles = ["CPU", "Tokens/s", "Tokens/s", "Memory"]
        popup.syncItems(titles: titles, selecting: 2)
        XCTAssertTrue(popup.itemTitles == titles && popup.indexOfSelectedItem == 2)
        let firstItems = try XCTUnwrap(popup.menu).items
        popup.syncItems(titles: titles, selecting: 2)
        let secondItems = try XCTUnwrap(popup.menu).items
        XCTAssertTrue(secondItems.count == firstItems.count && zip(firstItems, secondItems).allSatisfy { $0 === $1 })
    }
}
