import AppKit
import XCTest
@testable import Stat3UI
@testable import Stat3Charts
import Stat3Model

@MainActor
final class ControlLibraryTests: XCTestCase {
    private typealias U = UITestSupport
    private let defaultFrame = NSRect(x: 0, y: 0, width: DS.Metrics.libraryWidth, height: DS.Metrics.libraryHeight)

    private func catalog(cards: [Card] = [], toolRow: ToolRow = .factory, snapshot: AppSnapshot = .empty) -> [ControlLibraryItem] { ControlLibraryItem.catalog(cards: cards, toolRow: toolRow, snapshot: snapshot) }
    private func cpuRowCatalog(order: [String] = [], hidden: Set<String> = []) -> [ControlLibraryItem] { ControlLibraryItem.catalog(rows: PanelCatalog.rows(for: .cpu), order: order, hidden: hidden) }
    private func library(cards: [Card] = [], toolRow: ToolRow = .factory, items: [ControlLibraryItem]? = nil) -> ControlLibraryView {
        let view = ControlLibraryView(frame: defaultFrame)
        view.update(items: items ?? catalog(cards: cards, toolRow: toolRow))
        view.layoutSubtreeIfNeeded()
        return view
    }
    private func firstView<T: NSView>(_ type: T.Type, in view: NSView, where predicate: (T) -> Bool = { _ in true }) throws -> T { try XCTUnwrap(U.views(of: type, in: view).first(where: predicate)) }
    private func searchField(in view: NSView) throws -> NSSearchField { try firstView(NSSearchField.self, in: view) }
    private func sidebarRow(_ category: ControlLibraryCategory, in view: NSView) throws -> SelectableRowButton { try firstView(SelectableRowButton.self, in: view) { $0.rowID == category.rawValue } }
    private func doneButton(in view: NSView) throws -> DonePillButton { try firstView(DonePillButton.self, in: view) }
    private func typeQuery(_ query: String, in view: ControlLibraryView) throws {
        try searchField(in: view).stringValue = query
        view.controlTextDidChange(Notification(name: NSControl.textDidChangeNotification))
    }
    private func snapshot(cpuValue: Double, revision: UInt64, at date: Date) -> AppSnapshot {
        U.snapshot([U.series(BuiltinMetrics.cpuUtilization, cpuValue, resource: "test-mac", at: date, expectedInterval: 1)], at: date, revision: revision)
    }

    func testCatalogFamiliesFilteringAndRowTileWidth() throws {
        let items = catalog()
        XCTAssertTrue(items.count == CardLibrary.presets.count + ToolSlot.allCases.count
                      && Set(items.filter { $0.group == .cards }.map(\.id)) == Set(CardLibrary.presets.map { "card:" + $0.id })
                      && Set(items.filter { $0.group == .tools }.map(\.id)) == Set(ToolSlot.allCases.map { "tool:" + $0.rawValue }))

        let rows = cpuRowCatalog(order: ["cpu.load", "cpu.cores"], hidden: ["cpu.uptime"])
        XCTAssertTrue(rows.map(\.id) == ["row:cpu.load", "row:cpu.cores", "row:cpu.processes", "row:cpu.uptime"]
                      && rows.filter { !$0.isApplied }.map(\.id) == ["row:cpu.uptime"] && rows.allSatisfy { $0.group == .rows })

        let rowView = library(items: cpuRowCatalog(hidden: ["cpu.uptime"]))
        rowView.select(.rows)
        rowView.layoutSubtreeIfNeeded()
        XCTAssertEqual(rowView.filteredItems.count, PanelCatalog.rows(for: .cpu).count)
        XCTAssertEqual(try XCTUnwrap(rowView.tile(for: "row:cpu.cores")).frame.width, DS.Metrics.libraryWidth - DS.Metrics.librarySidebarWidth - 1 - DS.Metrics.libraryInset * 2, accuracy: 1)

        let view = library(toolRow: ToolRow(order: ToolSlot.allCases, hidden: [.pause]))
        for (category, count, expectedGroup) in [(ControlLibraryCategory.all, 15, nil as ControlLibraryCategory?), (.cards, 7, .cards), (.tools, 8, .tools), (.all, 15, nil)] {
            view.select(category)
            XCTAssertTrue(view.filteredItems.count == count && (expectedGroup == nil || view.filteredItems.allSatisfy { $0.group == expectedGroup }))
        }
        for (query, expectedIDs) in [(L10n.shared.text("popup.cpu"), ["card:cpu.card"]), ("no such control", [])] {
            try typeQuery(query, in: view)
            XCTAssertEqual(view.filteredItems.map(\.id), expectedIDs)
        }
    }

    func testRowDragPreviewArtworkIconAndNonRetention() throws {
        try U.withVisualDefaults(appearance: .aqua) {
            let view = library(items: cpuRowCatalog(hidden: ["cpu.uptime"]))
            view.select(.rows)
            view.layoutSubtreeIfNeeded()

            let rowTile = try XCTUnwrap(view.tile(for: "row:cpu.uptime")), pillDrag = try XCTUnwrap(rowTile.dragPreview())
            XCTAssertTrue(pillDrag.image.size.width > DS.Metrics.libraryGlyphBox * 2 && pillDrag.frame.size == pillDrag.image.size)
            XCTAssertGreaterThan(U.opaquePixelCount(in: try U.renderImage(pillDrag.image, scale: 2)), 100)

            let compactDrag = try XCTUnwrap(ControlLibraryTile(item: rowTile.item).dragPreview()), compactBitmap = try U.renderImage(compactDrag.image, scale: 2)
            XCTAssertTrue(compactDrag.image.size == NSSize(width: DS.Metrics.libraryGlyphBox, height: DS.Metrics.libraryGlyphBox) && U.opaquePixelCount(in: compactBitmap) > 40)

            let questionImage = NSImage(size: compactDrag.image.size, flipped: true) { rect in
                MainActor.assumeIsolated {
                    Schematic.dot(in: rect, color: DS.Color.data(.accent).withAlphaComponent(0.16))
                    NSView.drawSymbol("questionmark", in: rect.insetBy(dx: 14, dy: 14), color: DS.Color.data(.accent), fraction: 1)
                }
                return true
            }
            XCTAssertNotEqual(compactBitmap.tiffRepresentation, try U.renderImage(questionImage, scale: 2).tiffRepresentation, ".row drag preview must render the row icon instead of the questionmark fallback")

            weak var weakTile: ControlLibraryTile?
            var previewImage: NSImage?
            autoreleasepool {
                let tile = ControlLibraryTile(item: ControlLibraryItem(kind: .row(id: "cpu.uptime", title: .literal("Uptime")), isApplied: false))
                tile.frame = NSRect(x: 0, y: 0, width: 280, height: 44)
                weakTile = tile
                previewImage = tile.dragPreview()?.image
            }
            XCTAssertNil(weakTile, "dragPreview drawing handler must not strongly retain ControlLibraryTile")
            XCTAssertGreaterThan(U.opaquePixelCount(in: try U.renderImage(try XCTUnwrap(previewImage), scale: 2)), 40)
        }
    }

    func testScopeSwitchReopenAndSinglePassResetFilterAvoidStaleRasterization() throws {
        let snap = snapshot(cpuValue: 42, revision: 1, at: Date(timeIntervalSince1970: 4_000))
        let view = ControlLibraryView(frame: defaultFrame), standaloneSearch = try searchField(in: view)
        view.update(snapshot: snap)
        standaloneSearch.stringValue = "no-such-control"
        view.select(.tools)
        view.update(items: catalog())
        XCTAssertEqual(view.cachedTileCountForTesting, 0, "filtered-out cards must not be rasterized yet")

        view.update(items: cpuRowCatalog(), resetFilter: true)
        XCTAssertTrue(standaloneSearch.stringValue.isEmpty && view.category == .all && view.filteredItems.count == PanelCatalog.rows(for: .cpu).count && view.tile(for: "card:cpu.card") == nil)

        try typeQuery("no-such-row", in: view)
        view.update(items: catalog(), resetFilter: true)
        XCTAssertTrue(standaloneSearch.stringValue.isEmpty && view.category == .all && view.tile(for: "card:cpu.card")?.previewRenderCount == 1)

        let controller = PopupController(), layout = SurfaceLayout(surface: .popup, cards: [BuiltinCards.cpu()])
        controller.beginEditing(layout: layout, snapshot: snap, button: nil)
        defer { controller.close() }
        let libraryView = try XCTUnwrap(controller.library?.library), search = try searchField(in: libraryView)
        XCTAssertEqual(try XCTUnwrap(libraryView.tile(for: "card:cpu.card")).previewRenderCount, 1)

        try typeQuery("no-such-row-query", in: libraryView)
        XCTAssertTrue(libraryView.filteredItems.isEmpty)
        controller.editingScopeChanged(.cpu)
        XCTAssertTrue(search.stringValue.isEmpty && libraryView.category == .all && libraryView.filteredItems.count == PanelCatalog.rows(for: .cpu).count)

        try typeQuery("uptime-stale", in: libraryView)
        controller.editingScopeChanged(nil)
        XCTAssertTrue(search.stringValue.isEmpty && libraryView.category == .all && !libraryView.filteredItems.isEmpty)

        let rendersBeforeReopen = try XCTUnwrap(libraryView.tile(for: "card:cpu.card")).previewRenderCount
        search.stringValue = "stale-before-close"
        libraryView.select(.tools)
        controller.endEditing()
        controller.beginEditing(layout: layout, snapshot: snap, button: nil)
        XCTAssertTrue(search.stringValue.isEmpty && libraryView.category == .all && libraryView.filteredItems.count == CardLibrary.presets.count + ToolSlot.allCases.count)
        XCTAssertEqual(try XCTUnwrap(libraryView.tile(for: "card:cpu.card")).previewRenderCount, rendersBeforeReopen, "reopening with a stale filter must not re-rasterize unchanged cards")
    }

    func testCardToolTilesActivationDragPayloadAndExternalOTLP() throws {
        let cpu = try XCTUnwrap(CardLibrary.presets.first { $0.id == "cpu.card" })
        let appliedView = library(cards: [cpu.card()]), cpuTile = try XCTUnwrap(appliedView.tile(for: "card:cpu.card")), preview = try XCTUnwrap(cpuTile.preview)
        XCTAssertTrue(cpuTile.item.isApplied && !cpuTile.isAccessibilityEnabled() && !appliedView.activate("card:cpu.card"))
        U.assertApprox([(preview.size.width, DS.Metrics.popupWidth), (preview.size.height, 120)], accuracy: 0.01)

        var added: ControlLibraryItem?
        let freshView = library(toolRow: ToolRow(order: ToolSlot.allCases, hidden: [.pause, .terminal]))
        freshView.onAdd = { added = $0 }
        XCTAssertTrue(freshView.activate("card:gpu.card"))
        guard case .card(let preset)? = added?.kind else { return XCTFail("expected card item") }
        XCTAssertTrue(preset.id == "gpu.card" && preset.layout == BuiltinCards.gpu().layout)

        let pause = try XCTUnwrap(freshView.tile(for: "tool:tool.pause")), quitTile = try XCTUnwrap(freshView.tile(for: "tool:tool.quit"))
        XCTAssertTrue(!pause.item.isApplied && pause.isAccessibilityEnabled() && freshView.activate("tool:tool.pause") && quitTile.item.isApplied && !quitTile.isAccessibilityEnabled() && !freshView.activate("tool:tool.quit"))
        guard case .tool(.pause)? = added?.kind else { return XCTFail("expected pause tool item") }

        let payload = ControlLibraryDragPayload(item: try XCTUnwrap(catalog().first { $0.id == "card:power.card" })), pasteboard = NSPasteboard(name: NSPasteboard.Name("stat3.control-library.test"))
        pasteboard.clearContents()
        XCTAssertTrue(payload.kind == .card && payload.id == "power.card" && pasteboard.writeObjects([ControlLibraryPasteboard.item(payload)]) && ControlLibraryPasteboard.payload(from: pasteboard) == payload)

        let content = U.popupContent(3, isEditing: true), gpuPayload = ControlLibraryDragPayload(kind: .card, id: "gpu.card")
        var drop: (ControlLibraryDragPayload, Int)?
        content.onDropControl = { drop = ($0, $1) }
        for (y, expectedRow): (CGFloat, Int) in [(0, 0), (9_000, 3)] { XCTAssertTrue(content.acceptLibraryDrop(gpuPayload, at: NSPoint(x: 10, y: y)) && drop?.0 == gpuPayload && drop?.1 == expectedRow) }

        let now = U.referenceDate, descriptor = try U.otlpDescriptor("ai.tokens.rate", semantics: .rate)
        let snap = AppSnapshot(series: [U.tokenSeries(resource: "worker-1", value: 42.5, role: .accent, at: now)], descriptors: [descriptor.identity: descriptor], hostResource: "local", generatedAt: now)
        let items = catalog(snapshot: snap), otlpItem = try XCTUnwrap(items.first { $0.id == "card:external:otlp|worker-1|ai.tokens.rate" })
        XCTAssertTrue(otlpItem.group == .cards && otlpItem.title == .literal("Tokens/s") && !otlpItem.isApplied)

        let controller = PopupController()
        controller.beginEditing(layout: SurfaceLayout(surface: .popup, cards: [BuiltinCards.cpu()]), snapshot: snap, button: nil)
        defer { controller.close() }
        controller.addFromLibrary(otlpItem)
        let afterAdd = try XCTUnwrap(controller.currentLayout)
        XCTAssertTrue(afterAdd.cards.count == 2 && afterAdd.cards.last?.primaryChart?.metrics.first?.name == "ai.tokens.rate"
                      && afterAdd.cards.last?.title == .literal("Tokens/s") && catalog(cards: afterAdd.cards, snapshot: snap).first { $0.id == otlpItem.id }?.isApplied == true)
        controller.undoEdit()
        XCTAssertEqual(controller.currentLayout?.cards.count, 1)
        controller.dropControl(ControlLibraryDragPayload(item: otlpItem), at: 0)
        let afterDrop = try XCTUnwrap(controller.currentLayout)
        XCTAssertTrue(afterDrop.cards.count == 2 && afterDrop.cards.first?.primaryChart?.metrics.first?.name == "ai.tokens.rate")

        let libraryView = library(items: items), countWithExternal = libraryView.cachedTileCountForTesting
        XCTAssertNotNil(libraryView.tile(for: otlpItem.id))
        libraryView.update(items: catalog())
        XCTAssertTrue(libraryView.tile(for: otlpItem.id) == nil && libraryView.cachedTileCountForTesting == countWithExternal - 1)
    }

    func testDiskCardPreviewHonorsHiddenAndReorderedDiskSettings() throws {
        try U.withVisualDefaults(appearance: .aqua) {
            let snap = U.diskSnapshot(includeSecondaryVolume: true)
            let hiddenDocking = ModulePanelSettings(processCount: 5, hiddenVolumes: ["/Volumes/docking"])
            let reordered = ModulePanelSettings(processCount: 5, volumeOrder: ["/Volumes/docking", "/"])

            @MainActor func referenceDiskTIFF(_ settings: ModulePanelSettings?) throws -> Data {
                let card = CardView(card: BuiltinCards.disk())
                (card.appearance, card.frame) = (NSAppearance(named: .aqua), NSRect(x: 0, y: 0, width: DS.Metrics.popupWidth, height: card.cardHeight))
                card.update(snap, diskSettings: settings)
                card.frame.size.height = card.cardHeight
                card.layoutSubtreeIfNeeded()
                return try XCTUnwrap(card.cachedBitmap(scale: 1)?.tiffRepresentation)
            }
            let defaultTIFF = try referenceDiskTIFF(nil), hiddenTIFF = try referenceDiskTIFF(hiddenDocking), reorderedTIFF = try referenceDiskTIFF(reordered)
            XCTAssertTrue(defaultTIFF != hiddenTIFF && defaultTIFF != reorderedTIFF && hiddenTIFF != reorderedTIFF)

            let view = ControlLibraryView(frame: defaultFrame)
            (view.appearance, view.backingScaleProvider) = (NSAppearance(named: .aqua), { 1 })
            view.update(items: catalog())
            view.update(snapshot: snap)
            let diskTile = try XCTUnwrap(view.tile(for: "card:disk.card")), cpuTile = try XCTUnwrap(view.tile(for: "card:cpu.card"))
            let initialCPURenders = cpuTile.previewRenderCount
            XCTAssertEqual(try XCTUnwrap(diskTile.preview?.representations.first as? NSBitmapImageRep).tiffRepresentation, defaultTIFF)

            for (settings, expectedTIFF, expectedDelta) in [(hiddenDocking, hiddenTIFF, 1), (reordered, reorderedTIFF, 2)] {
                let baseRenders = diskTile.previewRenderCount
                view.update(snapshot: snap, diskSettings: settings)
                XCTAssertEqual(try XCTUnwrap(diskTile.preview?.representations.first as? NSBitmapImageRep).tiffRepresentation, expectedTIFF)
                XCTAssertTrue(diskTile.previewRenderCount == baseRenders + 1 && cpuTile.previewRenderCount == initialCPURenders, "step \(expectedDelta)")
            }

            // PopupController threads dataSource.moduleSettings(.disk) into the Control Library window.
            let controller = PopupController()
            controller.dataSource.moduleSettings = { $0 == .disk ? hiddenDocking : .default(for: $0) }
            controller.beginEditing(layout: SurfaceLayout(surface: .popup, cards: [BuiltinCards.cpu()]), snapshot: snap, button: nil)
            defer { controller.close() }
            let lib = try XCTUnwrap(controller.library?.library)
            (lib.appearance, lib.backingScaleProvider) = (NSAppearance(named: .aqua), { 1 })
            controller.update(snap)
            XCTAssertEqual(try XCTUnwrap(lib.tile(for: "card:disk.card")?.preview?.representations.first as? NSBitmapImageRep).tiffRepresentation, hiddenTIFF)
        }
    }

    func testPreviewCachingInvalidationDimmingAndBackingScaleChange() throws {
        try U.withVisualDefaults(appearance: nil, increaseContrast: nil) {
            let view = library(), baseSnapshot = snapshot(cpuValue: 35, revision: 1, at: Date(timeIntervalSince1970: 2_000))
            view.appearance = NSAppearance(named: .aqua)
            view.update(snapshot: baseSnapshot)
            let tile = try XCTUnwrap(view.tile(for: "card:cpu.card"))
            var previousPreview = try XCTUnwrap(tile.preview), expectedRenders = tile.previewRenderCount

            for step in 2...6 { view.update(snapshot: snapshot(cpuValue: Double(step * 11), revision: UInt64(step), at: Date(timeIntervalSince1970: 2_000 + Double(step)))) }
            XCTAssertTrue(tile.previewRenderCount == expectedRenders && tile.preview === previousPreview)

            let cpu = try XCTUnwrap(CardLibrary.presets.first { $0.id == "cpu.card" })
            for (cards, applied, fullOpacity) in [([], false, true), ([cpu.card()], true, false), ([], false, true)] {
                view.update(items: catalog(cards: cards))
                XCTAssertTrue(tile.item.isApplied == applied && tile.isAccessibilityEnabled() == !applied && tile.previewRenderCount == expectedRenders && tile.preview === previousPreview)
                if fullOpacity { XCTAssertEqual(tile.previewOpacity, 1, accuracy: 0.001) } else { XCTAssertLessThan(tile.previewOpacity, 1) }
            }

            @MainActor func expectInvalidation(_ snap: AppSnapshot? = baseSnapshot, _ action: () -> Void) throws {
                action()
                if let snap { view.update(snapshot: snap) }
                expectedRenders += 1
                XCTAssertTrue(tile.previewRenderCount == expectedRenders && tile.preview !== previousPreview)
                previousPreview = try XCTUnwrap(tile.preview)
            }
            try expectInvalidation { DS.theme = .ember }
            try expectInvalidation { DS.chartStyle = .pixelMatrix }
            try expectInvalidation(nil) {
                view.appearance = NSAppearance(named: .darkAqua)
                view.viewDidChangeEffectiveAppearance()
            }
            try expectInvalidation { L10n.shared.language = .simplifiedChinese }
            var unavailableSnapshot = baseSnapshot
            unavailableSnapshot.unavailable[MetricIdentity(source: "local", resource: ResourceID(rawValue: "test-mac"), name: BuiltinMetrics.cpuUtilization.name)] = .noData
            try expectInvalidation(unavailableSnapshot) {}
            try expectInvalidation(unavailableSnapshot) { DS.Color.increaseContrastOverride = true }
        }

        var scale: CGFloat = 1
        let scaledView = ControlLibraryView(frame: defaultFrame)
        scaledView.backingScaleProvider = { scale }
        scaledView.update(items: catalog())
        scaledView.update(snapshot: snapshot(cpuValue: 35, revision: 1, at: Date(timeIntervalSince1970: 3_000)))
        let scaledTile = try XCTUnwrap(scaledView.tile(for: "card:cpu.card")), firstPreview = try XCTUnwrap(scaledTile.preview), rendersAt1x = scaledTile.previewRenderCount
        XCTAssertEqual(try XCTUnwrap(firstPreview.representations.first as? NSBitmapImageRep).pixelsWide, Int(DS.Metrics.popupWidth))
        scaledView.update(snapshot: snapshot(cpuValue: 45, revision: 2, at: Date(timeIntervalSince1970: 3_001)))
        XCTAssertEqual(scaledTile.previewRenderCount, rendersAt1x)
        scale = 2
        scaledView.viewDidChangeBackingProperties()
        let secondPreview = try XCTUnwrap(scaledTile.preview)
        XCTAssertTrue(scaledTile.previewRenderCount == rendersAt1x + 1 && secondPreview !== firstPreview)
        XCTAssertEqual(try XCTUnwrap(secondPreview.representations.first as? NSBitmapImageRep).pixelsWide, Int(DS.Metrics.popupWidth * 2))
    }

    func testKeyboardActivationFocusDismissGuardsAndDetachReset() throws {
        let view = library(), window = U.hostWindow(for: view, defer: false)
        defer { window.close() }
        let tile = try XCTUnwrap(view.tile(for: "card:gpu.card"))
        XCTAssertTrue(tile.acceptsFirstResponder && window.makeFirstResponder(tile))

        var addedIDs: [String] = []
        view.onAdd = { addedIDs.append($0.id) }
        for (chars, code) in [(" ", UInt16(49)), ("\r", UInt16(36))] { tile.keyDown(with: try U.key(chars, code: code, in: window)) }
        XCTAssertEqual(addedIDs, ["card:gpu.card", "card:gpu.card"])

        addedIDs.removeAll()
        let centerInWindow = U.windowCenter(of: tile)
        tile.mouseEntered(with: try XCTUnwrap(NSEvent.enterExitEvent(with: .mouseEntered, location: centerInWindow, modifierFlags: [], timestamp: 0, windowNumber: window.windowNumber, context: nil, eventNumber: 0, trackingNumber: 0, userData: nil)))
        try U.sendWindowMouse(.leftMouseDown, to: tile, at: centerInWindow, windowNumber: window.windowNumber)
        XCTAssertTrue(tile.hovered && tile.mouseDownPoint != nil)

        tile.needsDisplay = false
        view.select(.tools)
        XCTAssertTrue(tile.window == nil && !tile.hovered && tile.mouseDownPoint == nil)
        view.select(.all)
        XCTAssertTrue(tile.needsDisplay && !tile.hovered)
        try U.sendWindowMouse(.leftMouseUp, to: tile, at: centerInWindow, windowNumber: window.windowNumber)
        XCTAssertTrue(addedIDs.isEmpty, "a stray mouseUp after reattaching must not activate the tile")

        var doneCount = 0
        view.onDone = { doneCount += 1 }
        XCTAssertTrue(try window.makeFirstResponder(try sidebarRow(.cards, in: view)) && !view.performKeyEquivalent(with: U.key("\r", code: 36, in: window)) && doneCount == 0)
        XCTAssertTrue(try view.focusSearchField() && !view.performKeyEquivalent(with: U.key("\r", code: 36, in: window)) && doneCount == 0)

        let editor = try XCTUnwrap(window.firstResponder as? NSTextView), escapeEvent = try U.key("\u{1b}", code: 53, in: window)
        editor.setMarkedText("ni", selectedRange: NSRange(location: 2, length: 0), replacementRange: NSRange(location: NSNotFound, length: 0))
        XCTAssertTrue(editor.hasMarkedText() && !view.performKeyEquivalent(with: escapeEvent) && doneCount == 0)
        editor.unmarkText()
        XCTAssertTrue(view.performKeyEquivalent(with: escapeEvent) && doneCount == 1)
    }

    func testWindowGeometryFocusLanguageSwitchHighContrastAndTinyBounds() throws {
        let screen = NSRect(x: 0, y: 0, width: 1440, height: 900), frame = ControlLibraryWindow.centeredFrame(size: NSSize(width: 640, height: 788), screen: screen)
        XCTAssertEqual(frame.size, NSSize(width: 640, height: 788))
        U.assertApprox([(frame.midX, screen.midX), (frame.midY, screen.midY)], accuracy: 0.01)
        XCTAssertEqual(ControlLibraryWindow.centeredFrame(size: NSSize(width: 640, height: 788), screen: NSRect(x: 0, y: 0, width: 640, height: 600)).size, NSSize(width: 628, height: 588))

        try U.withVisualDefaults(theme: .aurora, language: .english, appearance: .aqua, increaseContrast: false) {
            let window = ControlLibraryWindow()
            defer { window.close() }
            XCTAssertTrue(window.collectionBehavior.contains([.transient, .moveToActiveSpace, .fullScreenAuxiliary]))
            window.update(items: catalog())
            window.present()

            let search = try searchField(in: window.library), allRow = try sidebarRow(.all, in: window.library)
            let cardsRow = try sidebarRow(.cards, in: window.library), done = try doneButton(in: window.library)
            XCTAssertTrue(window.firstResponder === search || window.firstResponder === search.currentEditor())
            let tab = try U.tabEvent(in: window), shiftTab = try U.tabEvent(in: window, shift: true)
            for (event, check): (NSEvent, () -> Bool) in [(tab, { window.firstResponder === allRow }), (shiftTab, { window.firstResponder === search || window.firstResponder === search.currentEditor() }), (shiftTab, { window.firstResponder === done })] {
                window.keyDown(with: event)
                XCTAssertTrue(check())
            }

            for language in [AppLanguage.english, .simplifiedChinese, .english] {
                L10n.shared.language = language
                window.update(items: catalog())
                XCTAssertEqual([window.title, search.placeholderString, search.accessibilityLabel(), cardsRow.attributedTitle.string, cardsRow.accessibilityLabel(), done.accessibilityLabel(), window.library.tile(for: "card:memory.card")?.accessibilityLabel()],
                               ["tool.editMenu", "library.search", "library.search", "library.cards", "library.cards", "popup.edit.done", "popup.memory"].map { L10n.shared.text(LocalizationKey(rawValue: $0)) })
            }

            let view = library(), hostWindow = U.hostWindow(for: view), selectedRow = try firstView(SelectableRowButton.self, in: view) { $0.isSelected }
            view.appearance = NSAppearance(named: .aqua)
            let normalAlpha = try XCTUnwrap(selectedRow.layer?.backgroundColor?.alpha)
            view.needsDisplay = false
            DS.Color.increaseContrastOverride = true
            view.update(snapshot: .empty)
            XCTAssertTrue(try view.needsDisplay && XCTUnwrap(selectedRow.layer?.backgroundColor?.alpha) > normalAlpha + 0.05)
            DS.Color.increaseContrastOverride = false
            view.update(snapshot: .empty)
            XCTAssertEqual(try XCTUnwrap(selectedRow.layer?.backgroundColor?.alpha), normalAlpha, accuracy: 0.01)
            withExtendedLifetime(hostWindow) {}

            let content = U.popupContent(1, isEditing: true), popupDone = try doneButton(in: content)
            popupDone.layer?.backgroundColor = nil
            L10n.shared.language = .simplifiedChinese
            content.refreshTheme()
            XCTAssertTrue(popupDone.layer?.backgroundColor != nil && [popupDone.attributedTitle.string, popupDone.accessibilityLabel()] == [L10n.shared.text("popup.edit.done"), L10n.shared.text("popup.edit.done")])
            popupDone.layer?.backgroundColor = nil
            content.appearance = NSAppearance(named: .darkAqua)
            content.viewDidChangeEffectiveAppearance()
            XCTAssertNotNil(popupDone.layer?.backgroundColor)
        }

        for size in [NSSize.zero, NSSize(width: 4, height: 4)] {
            let view = ControlLibraryView(frame: NSRect(origin: .zero, size: size))
            view.update(items: catalog() + cpuRowCatalog())
            view.layoutSubtreeIfNeeded()
            XCTAssertTrue(U.descendants(of: view).allSatisfy { $0.frame.width >= 0 && $0.frame.height >= 0 })
        }
        for item in [try XCTUnwrap(catalog().first { $0.group == .cards }), try XCTUnwrap(catalog().first { $0.group == .tools }), try XCTUnwrap(cpuRowCatalog().first)] {
            let tile = ControlLibraryTile(item: item)
            tile.frame = NSRect(x: 0, y: 0, width: 1, height: 1)
            let art = tile.artworkRect(in: .zero)
            XCTAssertTrue(art.width >= 0 && art.height >= 0 && U.renderBitmap(tile) != nil)
        }
    }
}
