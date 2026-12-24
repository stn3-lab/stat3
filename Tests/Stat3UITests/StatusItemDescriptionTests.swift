import AppKit
import XCTest
@testable import Stat3Charts
@testable import Stat3Model
@testable import Stat3UI

/// The status item is an image, so its tooltip and VoiceOver value are the only place the cells
/// are spelled out. Accessibility text speaks `label value` for every cell and keeps a missing cell in
/// the sentence with `—` plus the reason that cell knows.
@MainActor
final class StatusItemDescriptionTests: XCTestCase {
    private typealias U = UITestSupport
    private var previousLanguage: AppLanguage!
    private let now = U.referenceDate
    private let notchedScreen = NSRect(x: 0, y: 0, width: 1_512, height: 982)
    private let notchLeft = NSRect(x: 0, y: 945, width: 656, height: 37), notchRight = NSRect(x: 856, y: 945, width: 656, height: 37)

    override func setUp() async throws {
        try await super.setUp()
        previousLanguage = L10n.shared.language
        L10n.shared.language = .english
    }
    override func tearDown() async throws {
        L10n.shared.language = previousLanguage
        try await super.tearDown()
    }

    func testTheEstimatedMenuBarWidthCapsAtAQuarterOfTheScreen() {
        for (maxX, minX, screenW, expected, msg) in [
            (CGFloat(1_400), CGFloat(0), CGFloat(1_600), CGFloat(400), "1300pt of free bar is capped at the promised quarter"),
            (120, 0, 1_000, 112, "a narrow free run stays the smaller of the two"),
            (10, 100, 800, 0, "a reading left of the screen never becomes negative width"),
        ] { XCTAssertEqual(StatusItemController.estimatedWidth(itemMaxX: maxX, screenMinX: minX, screenWidth: screenW), expected, msg) }
    }

    func testAvailableMenuBarWidthIncludesOwnWidthAndStaysStableAsItemGrows() {
        let compactScreen = NSRect(x: 0, y: 0, width: 1_000, height: 900)
        let cases: [(NSRect, NSRect, NSRect?, CGFloat, Bool)] = [
            (NSRect(x: 900, y: 945, width: 200, height: 37), notchedScreen, notchRight, CGFloat(1_100 - 856 - 8), false),
            (NSRect(x: 1_070, y: 945, width: 30, height: 37), notchedScreen, notchRight, CGFloat(1_100 - 856 - 8), false),
            (NSRect(x: 80, y: 945, width: 140, height: 37), compactScreen, .zero, CGFloat(220 - 8), true),
            (NSRect(x: 190, y: 945, width: 30, height: 37), compactScreen, nil, CGFloat(220 - 8), true),
        ]
        for (item, screen, right, expectedWidth, estimated) in cases {
            let result = StatusItemController.availableWidth(itemFrame: item, screenFrame: screen, auxiliaryTopRightArea: right)
            XCTAssertEqual(result.estimated, estimated)
            XCTAssertEqual(result.width, expectedWidth, accuracy: 0.001)
        }
    }

    func testAvailableMenuBarWidthSupportsRTLAndLeftOfNotchItemsWithoutCollapsing() {
        let cases: [(NSRect, NSRect?, NSRect?, Bool, CGFloat, Bool)] = [
            (NSRect(x: 400, y: 945, width: 30, height: 37), notchLeft, notchRight, true, CGFloat(656 - 400 - 8), false),
            (NSRect(x: 400, y: 945, width: 180, height: 37), notchLeft, notchRight, true, CGFloat(656 - 400 - 8), false),
            (NSRect(x: 100, y: 945, width: 40, height: 37), nil, nil, true, notchedScreen.width * 0.25, true),
            (NSRect(x: 1_400, y: 945, width: 40, height: 37), .zero, .zero, true, CGFloat(1_512 - 1_400 - 8), true),
            (NSRect(x: 400, y: 945, width: 80, height: 37), notchLeft, notchRight, false, notchedScreen.width * 0.25, true),
        ]
        for (item, left, right, isRTL, expectedWidth, estimated) in cases {
            let result = StatusItemController.availableWidth(itemFrame: item, screenFrame: notchedScreen, auxiliaryTopLeftArea: left, auxiliaryTopRightArea: right, isRTL: isRTL)
            XCTAssertEqual(result.estimated, estimated)
            XCTAssertEqual(result.width, expectedWidth, accuracy: 0.001)
        }
    }

    func testTheTooltipAndVoiceOverValueSpellEveryVisibleCell() throws {
        let controller = makeStatusItem(cards: [U.card(BuiltinMetrics.cpuUtilization), U.card(BuiltinMetrics.gpuUtilization)],
                                        series: [U.series(BuiltinMetrics.cpuUtilization, 0.09, resource: "host", at: now, pointCount: 2)])
        let spoken = [
            L10n.shared.text("statusItem.entry", "CPU", "9%"),
            L10n.shared.text("statusItem.entryWithNote", "GPU", MetricFormatter.missing, L10n.shared.text("statusItem.note.gpuMissing")),
        ].joined(separator: L10n.shared.text("statusItem.joiner"))
        XCTAssertEqual(controller.button?.toolTip, L10n.shared.text("statusItem.summary", spoken))
        XCTAssertEqual(controller.button?.accessibilityLabel(), L10n.shared.text("statusItem.label"))
        XCTAssertEqual(controller.button?.accessibilityValue() as? String, spoken)
        XCTAssertEqual(controller.button?.accessibilityHelp(), L10n.shared.text("statusItem.help"))
    }

    func testAnEmptyLayoutNamesTheStateInsteadOfAnEmptySentence() {
        let controller = U.statusItemController()
        controller.update(snapshot: .empty, layout: nil, gap: 6)
        XCTAssertEqual([controller.button?.toolTip, controller.button?.accessibilityValue() as? String,
                        controller.button?.accessibilityLabel(), controller.button?.accessibilityHelp()],
                       [L10n.shared.text("statusItem.name"), L10n.shared.text("statusItem.empty"),
                        L10n.shared.text("statusItem.label"), L10n.shared.text("statusItem.help")])
    }

    func testATitledCardSpeaksItsElementNameNotTheFirstSeries() {
        let cpu = Card.singleChart(ChartBinding(chart: .stackedBars, metrics: [.local(BuiltinMetrics.cpuUser.name), .local(BuiltinMetrics.cpuSystem.name)], title: .localized("menu.cpu")))
        let controller = makeStatusItem(cards: [cpu], series: [U.series(BuiltinMetrics.cpuUser, 0.04, resource: "host", at: now, pointCount: 2),
                                                               U.series(BuiltinMetrics.cpuSystem, 0.05, resource: "host", at: now, pointCount: 2)])
        XCTAssertTrue(controller.button?.toolTip?.contains(L10n.shared.text("statusItem.entry", "CPU", "9%")) == true, "tooltip was \(controller.button?.toolTip ?? "nil")")
        XCTAssertFalse(controller.button?.toolTip?.contains("User 9%") == true)
    }

    func testAMissingLoadKeepsItsOwnReason() {
        let load = Card.singleChart(ChartBinding(chart: .value, metrics: [BuiltinMetrics.load1, BuiltinMetrics.load5, BuiltinMetrics.load15].map { .local($0.name) }))
        let tip = makeStatusItem(cards: [load], series: []).button?.toolTip
        XCTAssertTrue(tip?.contains(L10n.shared.text("statusItem.note.loadMissing")) == true && tip?.contains(MetricFormatter.missing) == true)
    }

    func testBudgetHiddenSlotsAreOmittedFromVoiceOverAndTooltip() throws {
        let cpu = U.card(BuiltinMetrics.cpuUtilization), gpu = U.card(BuiltinMetrics.gpuUtilization)
        let series = [U.series(BuiltinMetrics.cpuUtilization, 0.25, resource: "host", at: now, pointCount: 2),
                      U.series(BuiltinMetrics.gpuUtilization, 0.50, resource: "host", at: now, pointCount: 2)]
        let cpuWidth = try XCTUnwrap(MenuBarStrip.measure(cards: [cpu], modes: [:], options: [:], snapshot: U.snapshot(series, hostResource: "host", at: now)).first?.fullWidth)
        let controller = makeStatusItem(cards: [cpu, gpu], series: series, availableWidth: cpuWidth)
        let expectedCPU = L10n.shared.text("statusItem.entry", "CPU", "25%")
        XCTAssertEqual(controller.button?.accessibilityValue() as? String, expectedCPU)
        XCTAssertEqual(controller.button?.toolTip, L10n.shared.text("statusItem.summary", expectedCPU))
        XCTAssertFalse(controller.button?.toolTip?.contains("GPU") == true)
    }

    private func makeStatusItem(cards: [Card], series: [ChartSeries], availableWidth: CGFloat? = nil) -> StatusItemController {
        let controller = U.statusItemController(availableWidthProvider: { availableWidth.map { ($0, false) } })
        controller.update(snapshot: U.snapshot(series, hostResource: "host", at: now), layout: U.menuBarLayout(cards), gap: 6)
        return controller
    }
}

/// With no reading to draw, the status item shows the product's own mark. The mark is a template,
/// so AppKit owns its colour and the accessibility text still says what is missing.
@MainActor
final class StatusItemGlyphTests: XCTestCase {
    private func assertTemplateMark(_ controller: StatusItemController, expectToolTip: String? = nil, file: StaticString = #filePath, line: UInt = #line) throws {
        let button = try XCTUnwrap(controller.button, file: file, line: line), image = try XCTUnwrap(button.image, file: file, line: line)
        XCTAssertTrue(image.isTemplate && image.size == NSSize(width: 18, height: 18) && button.imagePosition == .imageOnly && button.title.isEmpty, file: file, line: line)
        XCTAssertEqual([button.accessibilityLabel(), button.accessibilityValue() as? String, button.accessibilityHelp()],
                       [L10n.shared.text("statusItem.label"), L10n.shared.text("statusItem.empty"), L10n.shared.text("statusItem.help")], file: file, line: line)
        if let expectToolTip { XCTAssertEqual(button.toolTip, expectToolTip, file: file, line: line) }
    }

    func testTheInitialItemIsTheTemplateMark() throws { try assertTemplateMark(UITestSupport.statusItemController()) }

    func testAnEmptyLayoutKeepsTheTemplateMarkAndItsDescription() throws {
        let controller = UITestSupport.statusItemController()
        controller.update(snapshot: .empty, layout: nil, gap: 6)
        try assertTemplateMark(controller, expectToolTip: L10n.shared.text("statusItem.name"))
    }

    func testSafeModeClearsTheTemplateMark() {
        let controller = UITestSupport.statusItemController()
        XCTAssertNotNil(controller.button?.image)
        controller.setSafeMode(badge: "Stat3", tooltip: "unsupported machine")
        XCTAssertTrue(controller.button?.image == nil && controller.button?.imagePosition == .noImage && controller.button?.title == " Stat3")
    }

    func testTheGaugeArcsAreStrokedNotFilled() throws {
        let rep = try UITestSupport.renderImage(MenuBarGlyph.image(), scale: 8)
        XCTAssertEqual(alpha(rep, x: 9, y: 15.4), 1, accuracy: 0.2, "the top arc's centreline draws")
        XCTAssertEqual(alpha(rep, x: 9, y: 12.0), 0, "the crown's interior stays empty")
    }

    func testTheCrownArcsStaySeparated() throws {
        let rep = try UITestSupport.renderImage(MenuBarGlyph.image(), scale: 8), angle = 41.0 * CGFloat.pi / 180
        XCTAssertEqual(alpha(rep, x: 9 + 6.4 * cos(angle), y: 9 + 6.4 * sin(angle)), 0, "the middle of the gap between two arcs stays empty")
    }

    func testThePulseSitsInsideTheCrown() throws {
        let rep = try UITestSupport.renderImage(MenuBarGlyph.image(), scale: 8)
        XCTAssertEqual(alpha(rep, x: 5.5, y: 8.92), 1, accuracy: 0.2, "the pulse lead-in draws")
        XCTAssertEqual(alpha(rep, x: 7.578, y: 11.9), 1, accuracy: 0.2, "the pulse peak draws")
        XCTAssertEqual(alpha(rep, x: 9, y: 12.6), 0, "the pulse stays clear of the crown")
    }

    private func alpha(_ rep: NSBitmapImageRep, x: CGFloat, y: CGFloat) -> CGFloat {
        let factor = CGFloat(rep.pixelsWide) / MenuBarGlyph.size.width, column = Int(x * factor), row = Int((MenuBarGlyph.size.height - y) * factor)
        guard (0..<rep.pixelsWide).contains(column), (0..<rep.pixelsHigh).contains(row) else { return 0 }
        return rep.colorAt(x: column, y: row)?.alphaComponent ?? 0
    }
}

/// Status item strip caching, invalidation triggers, multi-display width budget, and width-reserve clamping.
@MainActor
final class StatusItemCacheTests: XCTestCase {
    private typealias U = UITestSupport
    private let now = U.referenceDate

    private func cpuSnapshot(_ value: Double, at date: Date? = nil) -> AppSnapshot {
        let ts = date ?? now
        return U.snapshot([U.series(BuiltinMetrics.cpuUtilization, value, resource: "host", at: ts, pointCount: 2)], hostResource: "host", at: ts)
    }

    func testUnchangedVisualStateSkipsRedundantImageRasterization() throws {
        try U.withVisualDefaults {
            let controller = U.statusItemController(), layout = U.menuBarLayout([U.card(BuiltinMetrics.cpuUtilization)])
            let firstSnapshot = cpuSnapshot(0.091)
            controller.update(snapshot: firstSnapshot, layout: layout, gap: 6, monochrome: false)
            let firstImage = try XCTUnwrap(controller.button?.image), rendersAfterFirst = controller.renderCount

            for snap in [firstSnapshot, cpuSnapshot(0.094, at: now.addingTimeInterval(1))] {
                controller.update(snapshot: snap, layout: layout, gap: 6, monochrome: false)
                XCTAssertEqual(controller.renderCount, rendersAfterFirst)
                XCTAssertTrue(controller.button?.image === firstImage)
            }
        }
    }

    func testVisualStateChangesImmediatelyInvalidateCacheAndRerender() throws {
        try U.withVisualDefaults {
            let controller = U.statusItemController()
            let cpu = U.card(BuiltinMetrics.cpuUtilization), memory = U.card(BuiltinMetrics.memoryUtilization)
            let layout = U.menuBarLayout([cpu]), expandedLayout = U.menuBarLayout([cpu, memory]), snap42 = cpuSnapshot(0.42)

            controller.update(snapshot: cpuSnapshot(0.10), layout: layout, gap: 6, monochrome: false)
            var lastCount = controller.renderCount, lastImage = try XCTUnwrap(controller.button?.image)

            @MainActor func expectRerender(_ label: String, _ action: () -> Void) throws {
                action()
                XCTAssertEqual(controller.renderCount, lastCount + 1, "\(label) must invalidate cache and re-render")
                let current = try XCTUnwrap(controller.button?.image)
                XCTAssertFalse(current === lastImage, "\(label) must allocate a freshly rendered image")
                (lastCount, lastImage) = (controller.renderCount, current)
            }

            let transitions: [(String, @MainActor () -> Void, SurfaceLayout, CGFloat, Bool)] = [
                ("value change", {}, layout, 6, false),
                ("appearance change", { NSApp.appearance = NSAppearance(named: .darkAqua) }, layout, 6, false),
                ("theme change", { DS.theme = .ember }, layout, 6, false),
                ("monochrome toggle", {}, layout, 6, true),
                ("spacing change", {}, layout, 10, true),
                ("language change", { L10n.shared.language = .simplifiedChinese }, layout, 10, true),
                ("layout change", {}, expandedLayout, 10, true),
                ("increaseContrast override", { DS.Color.increaseContrastOverride = true }, expandedLayout, 10, true),
            ]
            for (label, mutate, nextLayout, gap, mono) in transitions {
                try expectRerender(label) {
                    mutate()
                    controller.update(snapshot: snap42, layout: nextLayout, gap: gap, monochrome: mono)
                }
            }

            for highlighted in [true, false] {
                controller.setDropHighlighted(highlighted)
                controller.update(snapshot: snap42, layout: expandedLayout, gap: 10, monochrome: true)
                XCTAssertEqual(controller.renderCount, lastCount)
                XCTAssertTrue(controller.button?.image === lastImage)
            }

            controller.setSafeMode(badge: "Stat3", tooltip: "unsupported")
            XCTAssertEqual(controller.renderCount, lastCount + 1)
            XCTAssertNil(controller.button?.image)
            lastCount = controller.renderCount

            controller.setSafeMode(badge: "Stat3", tooltip: "unsupported")
            XCTAssertEqual(controller.renderCount, lastCount)

            controller.update(snapshot: snap42, layout: expandedLayout, gap: 10, monochrome: true)
            XCTAssertEqual(controller.renderCount, lastCount + 1)
            XCTAssertNotNil(controller.button?.image)
        }
    }

    func testBackingScaleFactorAndScreenHotPlugInvalidateStatusItemCache() throws {
        try U.withVisualDefaults {
            let probeView = NSView(frame: NSRect(x: 0, y: 0, width: 40, height: 18))
            XCTAssertNotEqual(SurfaceRenderKey.current(for: probeView, backingScaleFactor: 1.0),
                              SurfaceRenderKey.current(for: probeView, backingScaleFactor: 2.0))
            var scale: CGFloat = 1.0
            let controller = U.statusItemController(), layout = U.menuBarLayout([U.card(BuiltinMetrics.cpuUtilization)]), snap = cpuSnapshot(0.35)
            controller.backingScaleProvider = { _ in scale }

            controller.update(snapshot: snap, layout: layout, gap: 6, monochrome: false)
            let countAt1x = controller.renderCount, imageAt1x = try XCTUnwrap(controller.button?.image)

            scale = 2.0
            controller.update(snapshot: snap, layout: layout, gap: 6, monochrome: false)
            XCTAssertEqual(controller.renderCount, countAt1x + 1)
            XCTAssertFalse(try XCTUnwrap(controller.button?.image) === imageAt1x)

            let beforeHotPlug = controller.renderCount
            NotificationCenter.default.post(name: NSApplication.didChangeScreenParametersNotification, object: nil)
            XCTAssertEqual(controller.renderCount, beforeHotPlug + 1)
        }
    }

    func testDeallocatingStatusItemControllerCleansUpStatusItem() {
        weak var weakController: StatusItemController?
        autoreleasepool {
            let controller = U.statusItemController()
            weakController = controller
            XCTAssertNotNil(controller.button)
        }
        XCTAssertNil(weakController)
    }

    func testDuplicateSlotIDsDoNotTrapStatusItemUpdate() {
        U.withVisualDefaults {
            let controller = U.statusItemController(), card = U.card(BuiltinMetrics.cpuUtilization)
            controller.update(snapshot: cpuSnapshot(0.42), layout: U.menuBarLayout([card, card]), gap: 6, monochrome: false)
            XCTAssertNotNil(controller.button?.image)
        }
    }

    func testAvailableMenuBarWidthMatchesMultiDisplayScreenAndGuardsHiddenOrZeroWidth() throws {
        let left = StatusItemController.ScreenMetrics(frame: NSRect(x: -1_920, y: 0, width: 1_920, height: 1_080))
        let main = StatusItemController.ScreenMetrics(frame: NSRect(x: 0, y: 0, width: 1_440, height: 900),
                                                      auxiliaryTopRightArea: NSRect(x: 900, y: 863, width: 540, height: 37))
        let leftItem = NSRect(x: -120, y: 1_056, width: 80, height: 24)
        let leftResult = try XCTUnwrap(StatusItemController.availableMenuBarWidth(itemFrame: leftItem, isVisible: true, windowScreen: nil, screens: [main, left]))
        XCTAssertTrue(leftResult.estimated)
        XCTAssertEqual(leftResult.width, StatusItemController.estimatedWidth(itemMaxX: leftItem.maxX, screenMinX: left.frame.minX, screenWidth: left.frame.width), accuracy: 0.01)
        XCTAssertGreaterThan(leftResult.width, 0)

        let mainItem = NSRect(x: 1_320, y: 863, width: 80, height: 37)
        let mainResult = try XCTUnwrap(StatusItemController.availableMenuBarWidth(itemFrame: mainItem, isVisible: true, windowScreen: nil, screens: [left, main]))
        XCTAssertFalse(mainResult.estimated)
        XCTAssertEqual(mainResult.width, 492, accuracy: 0.01)

        XCTAssertNil(StatusItemController.availableMenuBarWidth(itemFrame: NSRect(x: -120, y: 1_200, width: 80, height: 24), isVisible: true, windowScreen: nil, screens: [main, left]))
        XCTAssertNil(StatusItemController.availableMenuBarWidth(itemFrame: mainItem, isVisible: false, windowScreen: main, screens: [main]))
        XCTAssertNil(StatusItemController.availableMenuBarWidth(itemFrame: NSRect(x: 1_320, y: 863, width: 0, height: 37), isVisible: true, windowScreen: main, screens: [main]))

        let controller = U.statusItemController()
        defer { controller.setVisible(true) }
        controller.setVisible(false)
        XCTAssertNil(controller.availableMenuBarWidth())
    }

    func testWidthReserveClampsToAvailableMenuBarBudget() throws {
        let idA = UUID(), idB = UUID()
        let clamped = StatusItemController.clampReservedWidths([(id: idA, measured: 40, reserved: 60), (id: idB, measured: 40, reserved: 60)], gap: 6, available: 100)
        XCTAssertEqual(try XCTUnwrap(clamped[idA]), 54, accuracy: 0.001)
        XCTAssertEqual(try XCTUnwrap(clamped[idB]), 40, accuracy: 0.001)
        XCTAssertLessThanOrEqual((clamped[idA] ?? 0) + (clamped[idB] ?? 0) + 6, 100.001)
        XCTAssertEqual(try XCTUnwrap(StatusItemController.clampReservedWidths([(id: idA, measured: 40, reserved: 60)], gap: 6, available: nil)[idA]), 60, accuracy: 0.001)

        try U.withVisualDefaults {
            let controller = U.statusItemController()
            var budget: CGFloat = 200
            controller.availableWidthProvider = { (budget, false) }
            let cpu = U.card(BuiltinMetrics.cpuUtilization), mem = U.card(BuiltinMetrics.memoryUtilization)
            let layout = SurfaceLayout(surface: .menuBar, cards: [cpu, mem], menuBarModes: [cpu.id.uuidString: .value, mem.id.uuidString: .value])
            @MainActor func pairSnap(_ value: Double, offset: TimeInterval = 0) -> AppSnapshot {
                let ts = now.addingTimeInterval(offset)
                return U.snapshot([U.series(BuiltinMetrics.cpuUtilization, value, resource: "host", at: ts),
                                   U.series(BuiltinMetrics.memoryUtilization, value, resource: "host", at: ts)], hostResource: "host", at: ts)
            }
            let wideSnap = pairSnap(0.99), narrowSnap = pairSnap(0.05, offset: 1)
            let narrowMeasured = try XCTUnwrap(MenuBarStrip.image(cards: layout.cards, modes: layout.menuBarModes, snapshot: narrowSnap, gap: 6)).size.width
            controller.update(snapshot: wideSnap, layout: layout, gap: 6)
            let wideRendered = try XCTUnwrap(controller.button?.image?.size.width)
            XCTAssertGreaterThan(wideRendered, narrowMeasured + 2)

            budget = (narrowMeasured + wideRendered) / 2
            controller.update(snapshot: narrowSnap, layout: layout, gap: 6)
            let clampedRendered = try XCTUnwrap(controller.button?.image?.size.width)
            XCTAssertLessThanOrEqual(clampedRendered, budget + 0.001)
            XCTAssertGreaterThanOrEqual(clampedRendered, narrowMeasured - 0.001)
        }
    }
}
