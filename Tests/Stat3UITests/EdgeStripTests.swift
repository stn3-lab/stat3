import AppKit
import XCTest
@testable import Stat3Charts
@testable import Stat3Model
@testable import Stat3UI

@MainActor
final class EdgeStripTests: XCTestCase {
    private typealias U = UITestSupport
    private typealias M = BuiltinMetrics
    private let geometry = EdgeStripScreenGeometry(frame: NSRect(x: 0, y: 0, width: 1512, height: 982), visibleFrame: NSRect(x: 0, y: 0, width: 1512, height: 957))
    private let now = U.referenceDate, cpuRef = MetricRef.local(M.cpuUtilization.name), memRef = MetricRef.local(M.memoryPressure.name), gpuRef = MetricRef.local(M.gpuUtilization.name)
    private var openControllers: [EdgeStripController] = []

    override func tearDown() async throws {
        openControllers.forEach { $0.close() }
        openControllers.removeAll()
        try await super.tearDown()
    }

    private func edgeLayout(_ cards: [Card]) -> SurfaceLayout { SurfaceLayout(surface: .edgeStrip, cards: cards) }
    private func ringLayout(_ refs: [MetricRef]) -> SurfaceLayout { edgeLayout([.singleChart(ChartBinding(chart: .ringGroup, metrics: refs))]) }
    private func cpuEdgeLayout() -> SurfaceLayout { edgeLayout([U.card(M.cpuUtilization, chart: .ringGroup)]) }
    private func series(_ name: MetricName, _ value: Double, offset: TimeInterval = 0) -> ChartSeries { U.series(name: name, value, at: now.addingTimeInterval(offset), expectedInterval: 1) }
    private func metricSnapshot(_ pairs: [(MetricName, Double)], offset: TimeInterval = 0) -> AppSnapshot { U.snapshot(pairs.map { series($0.0, $0.1, offset: offset) }, at: now.addingTimeInterval(offset)) }
    private func cpuSnapshot(_ value: Double, offset: TimeInterval = 0) -> AppSnapshot { metricSnapshot([(M.cpuUtilization.name, value)], offset: offset) }
    private func otlpSnap(_ series: [ChartSeries], _ descriptors: [MetricDescriptor] = [], declarations: [SourceDeclaration] = [], offset: TimeInterval = 0) -> AppSnapshot {
        AppSnapshot(series: series, descriptors: Dictionary(uniqueKeysWithValues: descriptors.map { ($0.identity, $0) }), hostResource: "local", declarations: declarations, generatedAt: now.addingTimeInterval(offset))
    }
    private func postScreenChange() { NotificationCenter.default.post(name: NSApplication.didChangeScreenParametersNotification, object: nil) }
    private func triggerScreenRecovery(on controller: EdgeStripController) async {
        let before = controller.screenRecoveryCount
        postScreenChange()
        await assertEventually { controller.screenRecoveryCount > before }
    }
    private func stripFrame(_ state: EdgeStripState, edge: EdgeStripEdge, offset: Double = 0.5, items: Int? = nil, in geo: EdgeStripScreenGeometry? = nil) -> NSRect {
        EdgeStripLayout.frame(size: items.map { EdgeStripLayout.size(state, edge: edge, items: $0) } ?? EdgeStripLayout.size(state, edge: edge), edge: edge, offset: offset, geometry: geo ?? geometry)
    }
    private func makeContent(references: [MetricRef] = [], frame: NSRect? = nil, edge: EdgeStripEdge = .right, snapshot: AppSnapshot? = nil, paused: Bool = false) -> EdgeStripContentView {
        let content = EdgeStripContentView()
        content.edge = edge
        if let frame { content.frame = frame }
        if !references.isEmpty { content.configure(references: references) }
        if let snapshot { content.update(snapshot: snapshot, paused: paused) }
        if frame != nil { content.layoutSubtreeIfNeeded() }
        return content
    }
    private func visibleController(layout: SurfaceLayout? = nil, snapshot: AppSnapshot? = nil, value: Double = 0.4, edge: EdgeStripEdge = .right, offset: Double = 0.5,
                                   display: EdgeStripDisplay = .main, displayIdentifier: String? = nil, autoHideInFullScreen: Bool = true) -> EdgeStripController {
        let controller = EdgeStripController()
        controller.setVisible(true, layout: layout ?? cpuEdgeLayout(), snapshot: snapshot ?? cpuSnapshot(value), edge: edge, offset: offset, display: display, displayIdentifier: displayIdentifier, autoHideInFullScreen: autoHideInFullScreen)
        openControllers.append(controller)
        return controller
    }
    @discardableResult private func assertMiniRingsFit(count: Int, in rect: NSRect, container: NSRect, vertical: Bool = true, file: StaticString = #filePath, line: UInt = #line) throws -> EdgeStripMiniRingLayout {
        let layout = try XCTUnwrap(EdgeStripMiniRingLayout(count: count, in: rect, vertical: vertical), file: file, line: line)
        XCTAssertTrue(layout.centres.count == count && (0..<count).map(layout.ringRect(at:)).allSatisfy { $0.minY >= container.minY && $0.maxY <= container.maxY }, file: file, line: line)
        return layout
    }

    func testConfiguredSlotsReadingsMiniRingsAndNonPercentScales() throws {
        let layout = edgeLayout([.singleChart(ChartBinding(chart: .ringGroup, metrics: [cpuRef, memRef])), U.card(M.gpuUtilization, chart: .ringGroup)])
        let three = EdgeStripLayout.size(.expanded, edge: .right, items: 3)
        XCTAssertTrue(EdgeStripItems.references(in: layout) == [cpuRef, memRef, gpuRef] && three.height > EdgeStripLayout.size(.expanded, edge: .right, items: 2).height)
        XCTAssertEqual(three.height, DS.Metrics.edgeStripLength(items: 3), accuracy: 0.001)

        let content = makeContent(references: [cpuRef, memRef, gpuRef], snapshot: metricSnapshot([(M.cpuUtilization.name, 0.42), (M.memoryPressure.name, 0.55), (M.gpuUtilization.name, 0.12)]))
        XCTAssertTrue(content.items.filter { !$0.isHidden }.count == 3 && content.items.prefix(3).map(\.value.stringValue) == ["42%", "55%", "12%"]
                      && content.items[1].label.stringValue == L10n.shared.text("metric.memory.pressure.short") && content.miniRings.count == 3)
        XCTAssertTrue(EdgeStripItem.labelHeight >= 13 && EdgeStripItem.valueHeight >= 16 && content.items[0].value.lineBreakMode == .byTruncatingTail)

        func fraction(_ metric: BuiltinMetric, _ value: Double, role: ColorRole) throws -> Double { try XCTUnwrap(EdgeStripItems.reading(ChartReading(series: [series(metric.name, value)]), color: DS.Color.data(role)).fraction) }
        XCTAssertGreaterThan(try fraction(M.cpuTemperature, 95, role: .primary), try fraction(M.cpuTemperature, 40, role: .primary) + 0.4)
        XCTAssertLessThan(try fraction(M.powerTotal, 5, role: .secondary), 0.15)
        for (metric, value, role, expected) in [(M.cpuTemperature, 40.0, ColorRole.primary, 40.0 / 105.0), (M.fanSpeed, 1_200.0, .tertiary, 0.3), (M.cpuFrequency, 3.2e9, .accent, 3.2 / 4.5)] {
            XCTAssertEqual(try fraction(metric, value, role: role), expected, accuracy: 0.001)
        }

        let eightBounds = NSRect(origin: .zero, size: EdgeStripLayout.size(.collapsed, edge: .right, items: 8))
        try assertMiniRingsFit(count: 8, in: eightBounds, container: eightBounds)
        XCTAssertEqual(try XCTUnwrap(EdgeStripMiniRingLayout(count: 4, in: NSRect(x: 0, y: 0, width: DS.Metrics.edgeStripRailThickness, height: DS.Metrics.edgeStripRailLength), vertical: true)).diameter, DS.Metrics.edgeStripMiniRingMax)

        let sixteen = makeContent(references: Array(repeating: cpuRef, count: 16), frame: NSRect(x: 0, y: 0, width: 28, height: EdgeStripLayout.size(.collapsed, edge: .right, items: 16).height))
        XCTAssertTrue(sixteen.miniRings.frame.height > 0 && sixteen.miniRings.frame.height == sixteen.bounds.height && sixteen.miniRings.visibleCount == 16)
        try assertMiniRingsFit(count: 16, in: sixteen.miniRings.ringBounds, container: sixteen.miniRings.bounds)

        let clamped = makeContent(frame: NSRect(x: 0, y: 0, width: 28, height: 120))
        clamped.miniRings.count = 16
        clamped.layoutSubtreeIfNeeded()
        let cue = clamped.miniRings.cueRect
        XCTAssertTrue(clamped.miniRings.frame.height > 0 && clamped.miniRings.visibleCount < 16 && clamped.miniRings.overflowCount > 0 && cue.width > 0 && cue.height > 0 && cue.minY >= clamped.miniRings.bounds.minY && cue.maxY <= clamped.miniRings.bounds.maxY)
        XCTAssertFalse(try assertMiniRingsFit(count: clamped.miniRings.visibleCount, in: clamped.miniRings.ringBounds, container: clamped.miniRings.bounds).ringRect(at: clamped.miniRings.visibleCount - 1).intersects(cue))
    }

    func testLifecyclePreferencesGeometryAndSettingsPageWrites() throws {
        let hidden = EdgeStripLayout.collectionBehavior(autoHideInFullScreen: true)
        XCTAssertTrue(hidden.contains(.canJoinAllSpaces) && !hidden.contains(.fullScreenAuxiliary) && EdgeStripLayout.collectionBehavior(autoHideInFullScreen: false).contains(.fullScreenAuxiliary))
        let controller = EdgeStripController()
        for autoHide in [true, false] {
            controller.applyAutoHideInFullScreen(autoHide)
            XCTAssertEqual(controller.panel.collectionBehavior.contains(.fullScreenAuxiliary), !autoHide)
        }
        for open in [false, true, false] {
            if open { controller.setVisible(true, layout: cpuEdgeLayout(), snapshot: cpuSnapshot(0.4), edge: .right, offset: 0.5) }
            else {
                XCTAssertEqual(controller.observers.count, 2)
                controller.close()
            }
            XCTAssertEqual(controller.observers.count == 2, open)
        }
        let dualController = visibleController(layout: edgeLayout([U.card(M.cpuUtilization, chart: .ringGroup), U.card(M.memoryUtilization, chart: .ringGroup)]), snapshot: metricSnapshot([(M.cpuUtilization.name, 20), (M.memoryUtilization.name, 60)]))
        let paused = visibleController(display: .specific, displayIdentifier: "not-connected")
        paused.setPaused(true)
        let before = paused.screenRecoveryCount
        postScreenChange()
        RunLoop.main.run(until: Date())
        XCTAssertTrue(dualController.references == [cpuRef, .local(M.memoryUtilization.name)] && dualController.isVisible && paused.screenRecoveryCount > before && paused.isVisible)

        let decoded = try U.decode(UserSettings.self, "{}")
        let roundTripped = try U.roundTrip(U.settings { ($0.edgeStripDisplay, $0.edgeStripDisplayID, $0.autoHideInFullScreen) = (.specific, "42", false) })
        XCTAssertTrue(decoded.edgeStripDisplay == .main && decoded.edgeStripDisplayID == nil && decoded.autoHideInFullScreen && roundTripped.edgeStripDisplay == .specific && roundTripped.edgeStripDisplayID == "42" && !roundTripped.autoHideInFullScreen)

        let h = try SettingsTestHarness(settings: U.settings { ($0.edgeStripEnabled, $0.edgeStripEdge, $0.edgeStripOffset) = (true, .right, 0.5) }, page: .edgeStrip, trackChanges: true)
        defer { h.close() }
        U.selectPopup(try h.popup("settings.edge.direction"), at: EdgeStripEdge.allCases.firstIndex(of: .top) ?? 2)
        XCTAssertEqual(h.written?.edgeStripEdge, .top)
        U.selectPopup(try h.popup("settings.edge.display"), at: 0)
        XCTAssertTrue(h.written?.edgeStripDisplay == .primary && h.written?.edgeStripDisplayID == nil)
        try h.setSwitch("settings.edge.autoHideFullScreen", .off)
        XCTAssertEqual(h.written?.autoHideInFullScreen, false)
        let slider = try h.slider("settings.edge.offset")
        slider.doubleValue = 0.25
        U.trigger(slider)
        XCTAssertEqual(try XCTUnwrap(h.written?.edgeStripOffset), 0.25, accuracy: 0.0001)

        let allowed = NSRect(x: geometry.visibleFrame.minX, y: geometry.visibleFrame.minY, width: geometry.visibleFrame.width, height: geometry.frame.maxY - geometry.visibleFrame.minY)
        for edge in EdgeStripEdge.allCases {
            for state in [EdgeStripState.collapsed, .expanded] {
                let size = EdgeStripLayout.size(state, edge: edge)
                for step in 0...4 {
                    let frame = EdgeStripLayout.frame(size: size, edge: edge, offset: Double(step) / 4, geometry: geometry)
                    XCTAssertEqual(frame.size, size)
                    U.assertRect(frame, inside: allowed)
                }
            }
            let collapsed = stripFrame(.collapsed, edge: edge, offset: 0.42), expanded = stripFrame(.expanded, edge: edge, offset: 0.42)
            XCTAssertEqual(edge == .top ? collapsed.midX : collapsed.midY, edge == .top ? expanded.midX : expanded.midY, accuracy: 0.001)
            for offset in [0.1, 0.25, 0.5, 0.75, 0.9] { XCTAssertEqual(EdgeStripLayout.offset(of: stripFrame(.collapsed, edge: edge, offset: offset), on: edge, geometry: geometry), offset, accuracy: 0.002) }
        }
        let right = stripFrame(.collapsed, edge: .right), left = stripFrame(.collapsed, edge: .left), island = stripFrame(.collapsed, edge: .top)
        XCTAssertTrue([right.maxX, left.minX, right.midY, island.midX] == [geometry.visibleFrame.maxX, geometry.visibleFrame.minX, left.midY, geometry.frame.midX] && island.maxY >= geometry.visibleFrame.maxY)
    }

    func testTopEdgeStripAvoidsCameraNotchUsingAuxiliaryTopAreas() {
        let notched = EdgeStripScreenGeometry(frame: NSRect(x: 0, y: 0, width: 1512, height: 982), visibleFrame: NSRect(x: 0, y: 0, width: 1512, height: 945),
                                              auxiliaryTopLeftArea: NSRect(x: 0, y: 945, width: 656, height: 37), auxiliaryTopRightArea: NSRect(x: 856, y: 945, width: 656, height: 37))
        let notchRect = NSRect(x: 656, y: 945, width: 200, height: 37)
        for state in [EdgeStripState.collapsed, .expanded] {
            for offset in [0.0, 0.1, 0.45, 0.5, 0.55, 0.9, 1.0] {
                let frame = stripFrame(state, edge: .top, offset: offset, items: 4, in: notched)
                XCTAssertTrue(!frame.intersects(notchRect) && frame.minX >= notched.frame.minX && frame.maxX <= notched.frame.maxX)
            }
        }
        let oversized = EdgeStripLayout.frame(size: NSSize(width: 700, height: 24), edge: .top, offset: 0.5, geometry: notched)
        XCTAssertTrue(stripFrame(.collapsed, edge: .top, offset: 0.45, items: 4, in: notched).maxX <= 656 && stripFrame(.collapsed, edge: .top, offset: 0.5, items: 4, in: notched).minX >= 856 && !oversized.intersects(notchRect) && oversized.maxY <= 945)
    }

    func testOTLPResolutionDeclarationsDegenerateBoundsAndOverflowSafety() throws {
        let tempRef = U.otlpRef("ai.die.thermal", resource: "gpu-box"), ratioRef = U.otlpRef("ai.kv.occupancy", resource: "gpu-box")
        let tempDesc = try U.otlpDescriptor("ai.die.thermal", resource: "gpu-box", unit: .fahrenheit, semantics: .temperature), ratioDesc = try U.otlpDescriptor("ai.kv.occupancy", resource: "gpu-box", unit: .one, semantics: .ratio)
        let tempSeries = U.customSeries(resource: "gpu-box", name: "ai.die.thermal", points: [ChartPoint(timestamp: now, value: 110.5)], title: "GPU Die Temp", shortTitle: "Die", format: .temperature, at: now)
        let ratioSeries = U.customSeries(resource: "gpu-box", name: "ai.kv.occupancy", points: [ChartPoint(timestamp: now, value: 0.65)], title: "KV Cache Occupancy", shortTitle: "KV", format: .number(fractionDigits: 2), role: .secondary, at: now)
        let snapshot = otlpSnap([tempSeries, ratioSeries], [tempDesc, ratioDesc]), content = makeContent(references: [tempRef, ratioRef], snapshot: snapshot)

        for (idx, ref, desc, short, full, symbol, frac) in [(0, tempRef, tempDesc, "Die", "GPU Die Temp", "thermometer", 110.5 / 221.0), (1, ratioRef, ratioDesc, "KV", "KV Cache Occupancy", "chart.bar.fill", 0.65)] {
            let item = content.items[idx]
            XCTAssertEqual([EdgeStripItems.label(for: ref, snapshot: snapshot), EdgeStripItems.name(for: ref, snapshot: snapshot), EdgeStripItems.symbol(for: ref, descriptor: desc), item.label.stringValue, item.accessibilityLabel() ?? ""], [short, full, symbol, short, full])
            XCTAssertEqual(try XCTUnwrap(item.fraction), frac, accuracy: 0.001)
        }
        XCTAssertTrue(EdgeStripItems.name(for: ratioRef, snapshot: snapshot) != L10n.shared.text("metric.cpu.utilization.title") && content.items[0].isAccessibilityElement() && content.items[0].accessibilityRole() == .valueIndicator
                      && [content.items[0].accessibilityValue() as? String, content.items[1].accessibilityValue() as? String] == [content.items[0].value.stringValue, "0.65"])
        content.setPaused(true)
        (content.edge, content.frame) = (.right, NSRect(origin: .zero, size: EdgeStripLayout.size(.expanded, edge: .right, items: 2)))
        content.layout()
        XCTAssertTrue(content.caption.stringValue == L10n.shared.text("popup.source.paused") && content.caption.lineBreakMode == .byTruncatingTail && content.caption.frame.minX >= 0 && content.caption.frame.maxX <= content.stack.bounds.width && content.items[0].accessibilityValue() as? String == L10n.shared.text("settings.status.paused"))

        let rateMetric = MetricName("ai.tokens.rate"), rateRef = U.otlpRef(rateMetric, resource: "worker-1")
        func declSnap(_ title: String, offset: TimeInterval = 0) -> AppSnapshot { otlpSnap([], declarations: [SourceDeclaration(source: "otlp", metrics: [DeclaredMetric(name: rateMetric, title: title, unit: .one)])], offset: offset) }
        let declContent = makeContent(references: [rateRef], snapshot: declSnap("Tokens/s")), item = try XCTUnwrap(declContent.items.first)
        XCTAssertEqual([item.label.stringValue, item.accessibilityLabel() ?? ""], ["Tokens/s", "Tokens/s"])
        item.setAccessibilityLabel("SENTINEL")
        declContent.update(snapshot: declSnap("Tokens/s", offset: 1), paused: false)
        XCTAssertEqual(item.accessibilityLabel(), "SENTINEL")
        declContent.update(snapshot: declSnap("Throughput", offset: 2), paused: false)
        XCTAssertEqual([item.label.stringValue, item.accessibilityLabel() ?? ""], ["Throughput", "Throughput"])

        let controller = visibleController(layout: ringLayout([tempRef]), snapshot: .empty)
        XCTAssertEqual(controller.content.accessibilityLabel(), "ai.die.thermal")
        controller.update(otlpSnap([tempSeries], [tempDesc]))
        XCTAssertEqual(controller.content.accessibilityLabel(), "GPU Die Temp")

        let tile = NSRect(x: 0, y: 0, width: 100, height: 80)
        U.assertRect(EdgePreviewView.overflowIndicatorRect(in: tile, strip: EdgePreviewView.stripRect(in: tile, edge: .right, expanded: true, offset: 0.5, items: 8), edge: .right, width: 18), inside: tile)
        for bad in [CGFloat.nan, .infinity, -.infinity, -.greatestFiniteMagnitude, -10, 0, .greatestFiniteMagnitude] { XCTAssertNil(EdgeStripLayout.safePixelDimension(bad)) }
        XCTAssertEqual(EdgeStripLayout.safePixelDimension(28.9), 28)

        let degContent = makeContent(references: [cpuRef])
        for width in [CGFloat(0), -12, .nan, .infinity, .greatestFiniteMagnitude] {
            let deg = NSRect(x: 0, y: 0, width: width, height: 100)
            XCTAssertTrue(EdgeStripLayout.silhouettePath(in: deg, edge: .right).isEmpty && EdgeStripMiniRingLayout.capacity(in: deg, vertical: true) >= 0 && EdgeStripMiniRingLayout.capacity(in: deg, vertical: false) >= 0 && EdgeStripMiniRingLayout(count: 2, in: NSRect(x: 0, y: 0, width: deg.width, height: 0), vertical: true) == nil)
        }
        for viewBounds in [NSRect.zero, NSRect(x: 0, y: 0, width: 100_000, height: 100)] {
            degContent.frame = viewBounds
            degContent.layout()
        }
        for thick in [CGFloat(4), 8, 10] {
            for (rect, vertical) in [(NSRect(x: 0, y: 0, width: thick, height: 100), true), (NSRect(x: 0, y: 0, width: 100, height: thick), false)] {
                XCTAssertTrue(EdgeStripMiniRingLayout.capacity(in: rect, vertical: vertical) == 0 && EdgeStripMiniRingLayout(count: 3, in: rect, vertical: vertical) == nil)
            }
        }
        let narrow = NSRect(x: 0, y: 0, width: 14, height: 100), narrowLayout = try XCTUnwrap(EdgeStripMiniRingLayout(count: 3, in: narrow, vertical: true))
        XCTAssertEqual(narrowLayout.diameter, 4, accuracy: 0.001)
        for index in 0..<3 { U.assertRect(narrowLayout.ringRect(at: index), inside: narrow) }

        let vBounds = NSRect(x: 20, y: 10, width: 28, height: 120), hBounds = NSRect(x: 20, y: 10, width: 120, height: 22), narrowH = NSRect(x: 20, y: 10, width: 6, height: 22)
        let vCue = EdgeStripMiniRingLayout.cueRect(in: vBounds, vertical: true, overflowCount: 3), hCue = EdgeStripMiniRingLayout.cueRect(in: hBounds, vertical: false, overflowCount: 3)
        U.assertApprox([(vCue.minY, vBounds.minY + 1), (vCue.midX, vBounds.midX), (hCue.midY, hBounds.midY), (EdgeStripMiniRingLayout.cueRect(in: narrowH, vertical: false, overflowCount: 99).minX, narrowH.minX + 1)], accuracy: 0.001)
        XCTAssertTrue(hCue.minX >= hBounds.minX + 1 && hCue.maxX <= hBounds.maxX)
        for (negative, expected) in [(-1, 3), (-4, 0), (-5, 3), (Int.min, 0), (Int.min + 1, 1)] { XCTAssertEqual(EdgeStripItems.color(for: negative), EdgeStripItems.color(for: expected)) }
        let emptyGeo = EdgeStripScreenGeometry(frame: NSRect(x: 0, y: 0, width: -10, height: -20), visibleFrame: NSRect(x: 0, y: 0, width: -10, height: -20))
        for edge in EdgeStripEdge.allCases {
            for frame in [EdgeStripLayout.frame(size: NSSize(width: -30, height: -40), edge: edge, offset: 0.5, geometry: geometry), EdgeStripLayout.frame(size: NSSize(width: 40, height: 100), edge: edge, offset: 0.5, geometry: emptyGeo)] {
                XCTAssertTrue(frame.width >= 0 && frame.height >= 0)
            }
        }
    }

    func testCollapsedAccessibilityPressGuardsAndPausedIdentity() throws {
        func assertQuietUpdate(_ controller: EdgeStripController, snapshot: AppSnapshot, line: UInt = #line) throws {
            let content = controller.content, item = try XCTUnwrap(content.items.first, line: line)
            (item.needsDisplay, content.needsLayout) = (false, false)
            controller.update(snapshot)
            XCTAssertTrue(!item.needsDisplay && !content.needsLayout, line: line)
        }
        func collapse(_ content: EdgeStripContentView, line: UInt = #line) {
            XCTAssertTrue(content.accessibilityPerformPress(), line: line)
            EdgeStripAnimation.cancel()
            content.syncProgress()
            XCTAssertTrue(content.stack.isHidden, line: line)
        }

        let single = visibleController(value: 0.25), singleContent = single.content
        singleContent.layoutSubtreeIfNeeded()
        XCTAssertTrue(single.state == .collapsed && singleContent.stack.isHidden && singleContent.isAccessibilityElement())
        try assertQuietUpdate(single, snapshot: cpuSnapshot(0.75, offset: 1))
        XCTAssertTrue(singleContent.accessibilityPerformPress() && single.isPinned && single.state == .expanded && !singleContent.stack.isHidden && singleContent.items[0].value.stringValue == "75%")
        collapse(singleContent)
        XCTAssertTrue(!single.isPinned && single.state == .collapsed)

        let references = [cpuRef, memRef]
        func makeSnap(_ cpu: Double, _ mem: Double, offset: TimeInterval = 0) -> AppSnapshot { metricSnapshot([(M.cpuUtilization.name, cpu), (M.memoryPressure.name, mem)], offset: offset) }
        func summary(_ snap: AppSnapshot, _ cpuText: String, _ memText: String) -> String { [(references[0], cpuText), (references[1], memText)].map { L10n.shared.text("statusItem.entry", EdgeStripItems.name(for: $0.0, snapshot: snap), $0.1) }.joined(separator: L10n.shared.text("statusItem.joiner")) }
        let snap1 = makeSnap(0.42, 0.55), pair = visibleController(layout: ringLayout(references), snapshot: snap1), pairContent = pair.content
        pairContent.layoutSubtreeIfNeeded()
        XCTAssertTrue(pairContent.stack.isHidden && pairContent.accessibilityValue() as? String == summary(snap1, "42%", "55%"))

        let snap2 = makeSnap(0.78, 0.55, offset: 1), expected2 = summary(snap2, "78%", "55%")
        try assertQuietUpdate(pair, snapshot: snap2)
        XCTAssertEqual(pairContent.accessibilityValue() as? String, expected2)
        for (paused, expected) in [(true, L10n.shared.text("settings.status.paused")), (false, expected2)] {
            pair.setPaused(paused)
            XCTAssertEqual(pairContent.accessibilityValue() as? String, expected)
        }
        XCTAssertTrue(pairContent.accessibilityPerformPress() && !pairContent.stack.isHidden && pairContent.accessibilityValue() == nil)
        collapse(pairContent)
        XCTAssertEqual(pairContent.accessibilityValue() as? String, expected2)

        let controller = visibleController(), origin = NSPoint(x: 100, y: 100)
        @MainActor func hasPendingWork() -> Bool { controller.hoverWork != nil || controller.longPressWork != nil }
        controller.pressEnded(at: origin)
        controller.isLanding = true
        controller.pressBegan(at: origin)
        XCTAssertEqual([controller.isPinned, hasPendingWork(), controller.isDragging], [false, false, false])
        controller.isLanding = false
        controller.pressEnded(at: origin)
        XCTAssertFalse(controller.isPinned)
        for (moveTo, expectPending, expectPinned) in [(NSPoint(x: 110, y: 100), false, false), (NSPoint(x: 101, y: 101), true, true)] {
            controller.pressBegan(at: origin)
            XCTAssertTrue(hasPendingWork())
            controller.pressMoved(at: moveTo)
            XCTAssertEqual(hasPendingWork(), expectPending)
            controller.pressEnded(at: moveTo)
            XCTAssertEqual(controller.isPinned, expectPinned)
        }
        controller.hover(true)
        controller.hover(false)
        controller.pressBegan(at: origin)
        XCTAssertTrue(hasPendingWork())
        controller.close()
        XCTAssertEqual([controller.isVisible, hasPendingWork(), controller.isDragging, controller.isArming, controller.isLanding], [false, false, false, false, false])
        RunLoop.main.run(until: Date())
        XCTAssertEqual([controller.isVisible, controller.isDragging], [false, false])

        let pauseCtrl = visibleController(value: 0.65), item0 = try XCTUnwrap(pauseCtrl.content.items.first)
        XCTAssertEqual(try XCTUnwrap(item0.fraction), 0.65, accuracy: 0.001)
        pauseCtrl.setPaused(true)
        XCTAssertTrue(item0.fraction == nil && pauseCtrl.content.miniRings.readings.first?.fraction == nil)
        pauseCtrl.setPaused(false)
        XCTAssertEqual(try XCTUnwrap(item0.fraction), 0.65, accuracy: 0.001)

        let seriesA = U.tokenSeries(resource: "host-a", value: 42, shortTitle: "Tok", at: now), seriesB = U.tokenSeries(resource: "host-b", value: 84, shortTitle: "Tok", at: now)
        let idContent = makeContent(references: [U.otlpRef("ai.tokens.rate", resource: "host-a")], snapshot: otlpSnap([seriesA])), item = try XCTUnwrap(idContent.items.first)
        XCTAssertEqual([item.label.stringValue, item.accessibilityLabel() ?? ""], ["Tok", "Tokens/s"])
        idContent.update(snapshot: otlpSnap([seriesA, seriesB], offset: 1), paused: false)
        XCTAssertEqual([item.label.stringValue, item.accessibilityLabel() ?? "", idContent.accessibilityLabel() ?? ""], ["Tok · host-a", "Tokens/s · host-a", "Tokens/s · host-a"])
    }

    func testDragOrientationDeferralAndScreenRecovery() async throws {
        let controller = visibleController(), origin = NSPoint(x: 100, y: 100)
        controller.pressBegan(at: origin)
        await assertEventually { controller.isDragging }
        XCTAssertEqual(controller.content.edge, .right)
        controller.setVisible(true, layout: cpuEdgeLayout(), snapshot: cpuSnapshot(0.6), edge: .top, offset: 0.25)
        XCTAssertEqual([controller.content.edge, controller.edge], [.right, .right])
        controller.pressEnded(at: origin)
        XCTAssertTrue(!controller.isDragging && controller.edge == .top && controller.content.edge == .top)
        XCTAssertEqual(controller.offset, 0.25, accuracy: 0.0001)

        let screen = try XCTUnwrap(EdgeStripScreens.geometry(for: .main, displayID: nil))
        let orientCtrl = visibleController(layout: ringLayout([cpuRef, memRef, gpuRef, cpuRef]), snapshot: cpuSnapshot(0.5))
        let panel = try XCTUnwrap(orientCtrl.window), start = NSPoint(x: screen.visibleFrame.maxX - 10, y: screen.visibleFrame.midY)
        orientCtrl.pressBegan(at: start)
        await assertEventually { orientCtrl.isDragging }
        let startCentre = NSPoint(x: panel.frame.midX, y: panel.frame.midY)
        func pointFor(x: CGFloat, y: CGFloat) -> NSPoint { NSPoint(x: start.x + (x - startCentre.x), y: start.y + (y - startCentre.y)) }
        let centerPoint = pointFor(x: screen.visibleFrame.midX, y: screen.visibleFrame.midY)
        for (targetEdge, targetPoint, expectWide) in [(EdgeStripEdge.top, pointFor(x: screen.frame.midX, y: EdgeStripLayout.islandTop(screen)), true), (.left, pointFor(x: screen.visibleFrame.minX, y: screen.visibleFrame.midY), false)] {
            orientCtrl.pressMoved(at: targetPoint)
            XCTAssertTrue(orientCtrl.edge == targetEdge && !orientCtrl.content.isFloating)
            orientCtrl.pressMoved(at: centerPoint)
            XCTAssertTrue(orientCtrl.edge == targetEdge && orientCtrl.content.isFloating)
            let expected = EdgeStripLayout.lifted(NSRect(origin: .zero, size: EdgeStripLayout.size(.expanded, edge: targetEdge, items: 4)), edge: targetEdge, floating: true).size
            U.assertApprox([(panel.frame.width, expected.width), (panel.frame.height, expected.height)], accuracy: 1)
            XCTAssertTrue(expectWide ? panel.frame.width > panel.frame.height : panel.frame.height > panel.frame.width)
        }
        orientCtrl.pressEnded(at: centerPoint)

        let dragController = visibleController()
        XCTAssertTrue(dragController.hasPlaced)
        dragController.pressBegan(at: origin)
        await assertEventually { dragController.isDragging }
        await triggerScreenRecovery(on: dragController)
        XCTAssertTrue(dragController.isDragging && !dragController.hasPlaced)
        dragController.pressEnded(at: origin)
        await assertEventually { !dragController.isLanding }
        XCTAssertTrue(dragController.hasPlaced)

        let landController = visibleController(), landPanel = try XCTUnwrap(landController.window), strandedOrigin = NSPoint(x: -500, y: -500)
        landPanel.setFrameOrigin(strandedOrigin)
        landController.isLanding = true
        await triggerScreenRecovery(on: landController)
        XCTAssertTrue(!landController.hasPlaced && landPanel.frame.origin == strandedOrigin)
        landController.isLanding = false
        landController.setVisible(true, layout: cpuEdgeLayout(), snapshot: cpuSnapshot(0.4), edge: .right, offset: 0.5)
        XCTAssertTrue(landController.hasPlaced && landPanel.frame.origin != strandedOrigin)
    }

    func testSpecificDisconnectedDisplayDoesNotCancelInFlightAnimationAt1Hz() throws {
        let controller = visibleController(display: .specific, displayIdentifier: "not-connected")
        let panel = try XCTUnwrap(controller.window)
        let fallback = try XCTUnwrap(EdgeStripScreens.geometry(for: .specific, displayID: "not-connected"))
        let rest = panel.frame, midFlight = EdgeStripLayout.lifted(rest, edge: .right, by: 4)
        panel.setFrame(midFlight, display: false)
        controller.update(cpuSnapshot(0.65, offset: 1))
        XCTAssertEqual(panel.frame, midFlight, "1 Hz update must not cancel in-flight animation on fallback screen")
        panel.setFrameOrigin(NSPoint(x: -50_000, y: -50_000))
        controller.update(cpuSnapshot(0.75, offset: 2))
        XCTAssertEqual(panel.frame, rest, "1 Hz update must still re-place when panel is not on resolved screen")
        XCTAssertEqual(fallback.screenIdentifier, panel.screen.flatMap(EdgeStripScreens.identifier))
    }

    func testThemeReduceTransparencyAndHighContrastUpdateLayersAndMiniRings() throws {
        let backdropView = makeContent(frame: NSRect(x: 0, y: 0, width: DS.Metrics.edgeStripThickness, height: 220))
        backdropView.appearance = NSAppearance(named: .darkAqua)
        backdropView.setPinned(true, animated: false)
        for reduced in [true, false] {
            backdropView.material.applyAccessibilityTransparency(reduceTransparency: reduced)
            XCTAssertTrue(backdropView.material.state == (reduced ? .inactive : .active) && backdropView.material.layer?.backgroundColor == nil && backdropView.material.isHidden == reduced
                          && (!reduced || (backdropView.backdropLayer.path != nil && backdropView.backdropLayer.fillColor == U.resolvedCGColor(on: backdropView) { DS.Color.panelSurfaceBacking })))
            XCTAssertEqual(backdropView.backdropLayer.opacity, reduced ? 1 : 0, accuracy: 0.001)
        }

        try U.withVisualDefaults(theme: .classic, appearance: .darkAqua, increaseContrast: false) {
            let controller = visibleController(value: 0.4), content = controller.content
            @MainActor func firstReading() throws -> EdgeStripItems.Reading { try XCTUnwrap(content.miniRings.readings.first) }
            var previousColor = try firstReading().color
            XCTAssertEqual(try XCTUnwrap(try firstReading().fraction), 0.4, accuracy: 0.001)
            for (theme, paused, expectedFraction): (ColorTheme, Bool, Double?) in [(.monochrome, false, 0.4), (.ember, true, nil)] {
                controller.setPaused(paused)
                DS.theme = theme
                controller.applyTheme()
                let reading = try firstReading()
                XCTAssertTrue(reading.color == EdgeStripItems.color(for: 0) && reading.color != previousColor)
                if let expectedFraction { XCTAssertEqual(try XCTUnwrap(reading.fraction), expectedFraction, accuracy: 0.001) } else { XCTAssertNil(reading.fraction) }
                previousColor = reading.color
            }

            content.appearance = NSAppearance(named: .darkAqua)
            content.setPinned(true, animated: false)
            content.material.applyAccessibilityTransparency(reduceTransparency: true)
            content.layoutSubtreeIfNeeded()
            var lastRim = content.rimLayer.strokeColor
            let darkBackdrop = content.backdropLayer.fillColor
            content.setStackHidden(false)
            (content.miniRings.needsDisplay, content.caption.needsDisplay) = (false, false)
            @MainActor func assertRimChanged(line: UInt = #line) {
                let expected = U.resolvedCGColor(on: content) { content.ink.rim(lifted: false) }
                XCTAssertTrue(content.rimLayer.strokeColor == expected && content.rimLayer.strokeColor != lastRim, line: line)
                lastRim = expected
            }
            DS.Color.increaseContrastOverride = true
            controller.applyTheme()
            assertRimChanged()
            XCTAssertTrue(content.miniRings.needsDisplay && content.caption.needsDisplay && content.miniRings.readings.first?.fraction == nil)
            content.appearance = NSAppearance(named: .aqua)
            assertRimChanged()
            content.material.applyAccessibilityTransparency(reduceTransparency: true)
            XCTAssertTrue(content.backdropLayer.fillColor == U.resolvedCGColor(on: content) { DS.Color.panelSurfaceBacking } && content.backdropLayer.fillColor != darkBackdrop)
            DS.Color.increaseContrastOverride = false
            content.material.applyAccessibilityTransparency(reduceTransparency: true)
            assertRimChanged()
        }
    }

    func testPlaceAndTeardownCancelInFlightPressBeganFade() throws {
        let controller = visibleController(value: 0.5)
        let readings = controller.content.readings
        controller.pressBegan(at: NSPoint(x: 100, y: 100))
        controller.close()
        XCTAssertEqual(readings.alphaValue, 1, accuracy: 0.001)
        XCTAssertTrue(readings.layer?.animationKeys()?.isEmpty ?? true, "teardown must cancel in-flight pressBegan fade animation")

        let replacer = visibleController(value: 0.5, edge: .right, offset: 0.5)
        let replaceReadings = replacer.content.readings
        replacer.pressBegan(at: NSPoint(x: 100, y: 100))
        replacer.setVisible(true, layout: cpuEdgeLayout(), snapshot: cpuSnapshot(0.6), edge: .left, offset: 0.25)
        XCTAssertEqual(replaceReadings.alphaValue, 1, accuracy: 0.001)
        XCTAssertTrue(replaceReadings.layer?.animationKeys()?.isEmpty ?? true, "place must cancel in-flight pressBegan fade animation")
    }
}
