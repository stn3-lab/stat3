import AppKit
import Stat3Charts
import Stat3Model

@MainActor
final class StatusItemController: NSObject {
    nonisolated(unsafe) private let statusItem: NSStatusItem
    private let observers = ObserverBag()
    private let onToggle, onSettings, onEditPopup, onEditMenuBar, onWillShowMenu: () -> Void
    private var stabilizer = MenuBarStabilizer(), widthReserve = MenuBarWidthReserve()
    private var lastRenderState: RenderState?, lastInput: LastInput?
    /// Count of actual button visual redraws/rasterizations (excluding cache hits).
    private(set) var renderCount = 0
    /// Optional backing-scale override for tests exercising 1×↔2× display changes.
    var backingScaleProvider: ((NSStatusBarButton) -> CGFloat)?
    /// Optional available menu bar width override for tests exercising notch width budgets.
    var availableWidthProvider: (() -> (width: CGFloat, estimated: Bool)?)?
    /// Presents the right-click recovery menu (injectable in tests to avoid modal tracking).
    var menuPresenter: (NSMenu, NSStatusBarButton) -> Void = { menu, button in
        _ = menu.popUp(positioning: nil, at: NSPoint(x: 0, y: button.isFlipped ? button.bounds.height + 2 : -2), in: button)
    }

    private enum LastInput {
        case strip(snapshot: AppSnapshot, layout: SurfaceLayout?, gap: CGFloat, monochrome: Bool)
        case safeMode(badge: String, tooltip: String)
    }
    private struct SlotFingerprint: Equatable {
        let id: UUID, presentation: MenuBarPresentation, elementWidth: CGFloat, reservedWidth: CGFloat, cell: MenuBarStrip.Cell, label: String, readout: String, statusNote: String?
    }
    private struct StripFingerprint: Equatable { let slots: [SlotFingerprint], gap: CGFloat, monochrome: Bool, environment: SurfaceRenderKey }
    private enum RenderState: Equatable { case noReading(SurfaceRenderKey), safeMode(badge: String, tooltip: String, environment: SurfaceRenderKey), strip(StripFingerprint) }
    private struct LayoutPlan { let presentations: [UUID: MenuBarPresentation], reservedWidths: [UUID: CGFloat], hasVisibleSlot: Bool }

    init(
        onToggle: @escaping () -> Void, onSettings: @escaping () -> Void, onEditPopup: @escaping () -> Void,
        onEditMenuBar: @escaping () -> Void, onWillShowMenu: @escaping () -> Void = {}
    ) {
        (self.onToggle, self.onSettings, self.onEditPopup, self.onEditMenuBar, self.onWillShowMenu) = (onToggle, onSettings, onEditPopup, onEditMenuBar, onWillShowMenu)
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        super.init()
        guard let button = statusItem.button else { return }
        (button.target, button.action, button.imagePosition, button.font) = (self, #selector(clicked), .imageOnly, DS.Font.menuBar)
        button.sendAction(on: [.leftMouseUp, .rightMouseUp])
        observers.add(NSApplication.didChangeScreenParametersNotification) { [weak self] in self?.screenParametersDidChange() }
        showNoReading()
    }

    deinit {
        nonisolated(unsafe) let item = statusItem
        runOnMain { NSStatusBar.system.removeStatusItem(item) }
    }

    var button: NSStatusBarButton? { statusItem.button }
    var attachedMenu: NSMenu? { statusItem.menu }
    func setDropHighlighted(_ highlighted: Bool) { statusItem.button?.highlight(highlighted) }
    func setVisible(_ visible: Bool) { statusItem.isVisible = visible }

    struct ScreenMetrics {
        let frame: NSRect
        var auxiliaryTopLeftArea: NSRect? = nil, auxiliaryTopRightArea: NSRect? = nil
    }

    /// Usable width and whether it is a conservative estimate (notch safe area when available,
    /// otherwise capped at 25% of screen width).
    func availableMenuBarWidth() -> (width: CGFloat, estimated: Bool)? {
        if let availableWidthProvider { return availableWidthProvider() }
        guard statusItem.isVisible, let button = statusItem.button, let window = button.window else { return nil }
        return Self.availableMenuBarWidth(
            itemFrame: window.convertToScreen(button.convert(button.bounds, to: nil)), isVisible: statusItem.isVisible,
            windowScreen: window.screen.map(ScreenMetrics.init), screens: NSScreen.screens.map(ScreenMetrics.init), isRTL: button.isRTL
        )
    }

    static func availableMenuBarWidth(
        itemFrame: NSRect, isVisible: Bool = true, windowScreen: ScreenMetrics? = nil, screens: [ScreenMetrics], isRTL: Bool = false
    ) -> (width: CGFloat, estimated: Bool)? {
        guard isVisible, itemFrame.width.isFinite, itemFrame.width > 0,
              let screen = windowScreen ?? PopupPlacement.bestMatching(for: itemFrame, in: screens, frame: \.frame) else { return nil }
        return availableWidth(itemFrame: itemFrame, screenFrame: screen.frame,
                              auxiliaryTopLeftArea: screen.auxiliaryTopLeftArea, auxiliaryTopRightArea: screen.auxiliaryTopRightArea, isRTL: isRTL)
    }

    static func availableWidth(
        itemFrame: NSRect, screenFrame: NSRect, auxiliaryTopLeftArea: NSRect? = nil, auxiliaryTopRightArea: NSRect?, isRTL: Bool = false
    ) -> (width: CGFloat, estimated: Bool) {
        if isRTL, let safeMaxX = auxiliaryTopLeftArea.flatMap({ $0.isEmpty ? nil : $0.maxX }), itemFrame.minX < safeMaxX {
            return (max(0, safeMaxX - itemFrame.minX - 8), false)
        }
        if !isRTL, let safeMinX = auxiliaryTopRightArea.flatMap({ $0.isEmpty ? nil : $0.minX }), itemFrame.maxX > safeMinX {
            return (max(0, itemFrame.maxX - safeMinX - 8), false)
        }
        return (estimatedWidth(freeRun: isRTL ? screenFrame.maxX - itemFrame.minX : itemFrame.maxX - screenFrame.minX, screenWidth: screenFrame.width), true)
    }

    static func estimatedWidth(itemMaxX: CGFloat, screenMinX: CGFloat, screenWidth: CGFloat) -> CGFloat { estimatedWidth(freeRun: itemMaxX - screenMinX, screenWidth: screenWidth) }
    private static func estimatedWidth(freeRun: CGFloat, screenWidth: CGFloat) -> CGFloat { max(0, min(freeRun - 8, screenWidth * 0.25)) }

    func setSafeMode(badge: String, tooltip: String) {
        lastInput = .safeMode(badge: badge, tooltip: tooltip)
        guard let button = statusItem.button else { return }
        widthReserve = MenuBarWidthReserve()
        let nextState: RenderState = .safeMode(badge: badge, tooltip: tooltip, environment: renderKey(for: button))
        guard nextState != lastRenderState else { return }
        stabilizer.reset()
        commit(button: button, image: nil, position: .noImage, title: " " + badge, toolTip: tooltip, length: NSStatusItem.variableLength, state: nextState)
        button.setAccessibilityLabel(tooltip)
        button.setAccessibilityValue(nil)
        button.setAccessibilityHelp(nil)
    }

    func update(snapshot: AppSnapshot, layout: SurfaceLayout?, gap: CGFloat, monochrome: Bool = false) {
        lastInput = .strip(snapshot: snapshot, layout: layout, gap: gap, monochrome: monochrome)
        guard let button = statusItem.button else { return }
        guard let layout, !layout.cards.isEmpty else { return resetToNoReading() }
        let measured = MenuBarStrip.measure(cards: layout.cards, modes: layout.menuBarModes, options: layout.menuBarOptions, snapshot: snapshot, monochrome: monochrome)
        let plan = layoutPlan(measured: measured, gap: gap)
        guard plan.hasVisibleSlot else { return resetToNoReading() }
        let fingerprint = StripFingerprint(
            slots: measured.map { item in
                let p = plan.presentations[item.card.id] ?? .full
                let resolved = item.resolved(for: p)
                return SlotFingerprint(
                    id: item.card.id, presentation: p, elementWidth: resolved.width, reservedWidth: plan.reservedWidths[item.card.id] ?? 0,
                    cell: resolved.cell, label: item.element.label, readout: item.element.readout,
                    statusNote: statusNote(for: item.card, binding: item.binding, element: item.element, layout: layout)
                )
            },
            gap: gap, monochrome: monochrome, environment: renderKey(for: button)
        )
        let nextState: RenderState = .strip(fingerprint)
        guard nextState != lastRenderState else { return }
        guard let image = MenuBarStrip.image(measured: measured, gap: gap, presentations: plan.presentations, reservedWidths: plan.reservedWidths, monochrome: monochrome) else {
            return resetToNoReading()
        }
        // Pin the item to the image's width so `variableLength` does not add extra air on both sides.
        let described = fingerprint.slots.filter(\.presentation.isVisible).map { slot in
            slot.statusNote.map { L10n.shared.text("statusItem.entryWithNote", slot.label, slot.readout, $0) }
                ?? L10n.shared.text("statusItem.entry", slot.label, slot.readout)
        }
        let joined = described.joined(separator: L10n.shared.text("statusItem.joiner"))
        commit(button: button, image: image, position: .imageOnly, title: "", toolTip: L10n.shared.text("statusItem.summary", joined), length: image.size.width, state: nextState)
        applyAccessibility(to: button, value: described.isEmpty ? L10n.shared.text("statusItem.empty") : joined)
    }

    private func resetToNoReading() {
        stabilizer.reset()
        showNoReading()
    }
    /// Nothing to show yet, or nothing that survived the width budget: the product's own mark stands in.
    private func showNoReading() {
        guard let button = statusItem.button else { return }
        widthReserve = MenuBarWidthReserve()
        let nextState: RenderState = .noReading(renderKey(for: button))
        guard nextState != lastRenderState else { return }
        commit(button: button, image: MenuBarGlyph.image(), position: .imageOnly, title: "", toolTip: L10n.shared.text("statusItem.name"), length: NSStatusItem.variableLength, state: nextState)
        applyAccessibility(to: button, value: L10n.shared.text("statusItem.empty"))
    }
    private func commit(
        button: NSStatusBarButton, image: NSImage?, position: NSControl.ImagePosition,
        title: String, toolTip: String, length: CGFloat, state: RenderState
    ) {
        if statusItem.length != length { statusItem.length = length }
        (button.title, button.image, button.imagePosition, button.toolTip) = (title, image, position, toolTip)
        button.needsDisplay = true
        lastRenderState = state
        renderCount += 1
    }
    private func applyAccessibility(to button: NSStatusBarButton, value: String) {
        button.setAccessibilityLabel(L10n.shared.text("statusItem.label"))
        button.setAccessibilityValue(value)
        button.setAccessibilityHelp(L10n.shared.text("statusItem.help"))
    }
    private static func statusNoteKey(for card: Card, binding: ChartBinding, element: MenuBarStrip.Element, layout: SurfaceLayout) -> LocalizationKey? {
        guard element.readout == MetricFormatter.missing else { return nil }
        let names = Set(binding.metrics.map(\.name))
        if names.contains(BuiltinMetrics.gpuUtilization.name) { return "statusItem.note.gpuMissing" }
        if !names.isDisjoint(with: [BuiltinMetrics.load1.name, BuiltinMetrics.load5.name, BuiltinMetrics.load15.name]) { return "statusItem.note.loadMissing" }
        return (layout.menuBarOptions[card.id.uuidString] ?? .default).volume != nil && names.contains(where: { MenuBarSource.forMetric($0) == .diskVolume }) ? "statusItem.note.volumeMissing" : nil
    }
    private func statusNote(for card: Card, binding: ChartBinding, element: MenuBarStrip.Element, layout: SurfaceLayout) -> String? {
        Self.statusNoteKey(for: card, binding: binding, element: element, layout: layout).map(L10n.shared.text)
    }

    static func clampReservedWidths(_ slots: [(id: UUID, measured: CGFloat, reserved: CGFloat)], gap: CGFloat, available: CGFloat?) -> [UUID: CGFloat] {
        guard !slots.isEmpty else { return [:] }
        let base = Dictionary(slots.map { ($0.id, max(0, max($0.measured, $0.reserved))) }, uniquingKeysWith: max)
        guard let available, available.isFinite, available > 0 else { return base }
        let measuredByID = Dictionary(slots.map { ($0.id, max(0, $0.measured)) }, uniquingKeysWith: max)
        let counts = Dictionary(slots.map { ($0.id, 1) }, uniquingKeysWith: +)
        let measuredTotal = slots.reduce(CGFloat(0)) { $0 + (measuredByID[$1.id] ?? 0) } + max(0, gap) * CGFloat(max(0, slots.count - 1))
        var remaining = max(0, available - measuredTotal), clamped: [UUID: CGFloat] = [:]
        for slot in slots where clamped[slot.id] == nil {
            let measured = measuredByID[slot.id] ?? 0, count = CGFloat(counts[slot.id] ?? 1)
            let extra = min(max(0, (base[slot.id] ?? measured) - measured), remaining / count)
            clamped[slot.id] = extra > 0 ? measured + extra : measured
            remaining = max(0, remaining - extra * count)
        }
        return clamped
    }

    private func layoutPlan(measured: [MenuBarStrip.MeasuredCard], gap: CGFloat) -> LayoutPlan {
        let now = ProcessInfo.processInfo.systemUptime, availableWidth = availableMenuBarWidth().map(\.width)
        let presentations: [UUID: MenuBarPresentation]
        if let available = availableWidth.map(Double.init) {
            if !stabilizer.applied.isEmpty, Set(stabilizer.applied.keys) != Set(measured.map(\.card.id)) { stabilizer.reset() }
            let fullTotal = measured.reduce(0.0) { $0 + Double($1.fullWidth) } + max(0, Double(gap)) * Double(max(0, measured.count - 1))
            let needsFallbacks = fullTotal > available || stabilizer.applied.values.contains { $0 != .full }
            var seen = Set<UUID>()
            let uniqueCells = measured.enumerated().compactMap { index, item -> MenuBarBudget.Cell? in
                seen.insert(item.card.id).inserted ? MenuBarBudget.Cell(
                    id: item.card.id, priority: MenuBarPriority.at(position: index),
                    widths: needsFallbacks ? item.widths.mapValues(Double.init) : [.full: Double(item.fullWidth)]
                ) : nil
            }
            presentations = stabilizer.settle(wanted: MenuBarBudget.plan(uniqueCells, gap: Double(gap), available: available),
                                              cells: uniqueCells, available: available, now: now, gap: Double(gap))
        } else {
            stabilizer.reset()
            presentations = Dictionary(measured.map { ($0.card.id, MenuBarPresentation.full) }, uniquingKeysWith: { first, _ in first })
        }
        let visibleSlots: [(id: UUID, measured: CGFloat, reserved: CGFloat)] = measured.compactMap { item in
            let presentation = presentations[item.card.id] ?? .full
            guard presentation.isVisible else { return nil }
            let width = item.resolved(for: presentation).width
            let reserved = CGFloat(widthReserve.reserve(key: "\(item.card.id.uuidString)|\(item.mode.rawValue)|\(presentation.rawValue)", measured: Double(width), now: now))
            return (item.card.id, width, reserved)
        }
        return LayoutPlan(presentations: presentations, reservedWidths: Self.clampReservedWidths(visibleSlots, gap: gap, available: availableWidth), hasVisibleSlot: !visibleSlots.isEmpty)
    }

    /// Always-reachable right-click recovery menu built on demand with current localization.
    func contextMenu() -> NSMenu {
        let menu = NSMenu()
        let specs: [(LocalizationKey, String, Int)?] = [
            ("menu.editPopup", "", 0), ("menu.editMenuBar", "e", 1), ("menu.settings", ",", 2), nil, ("menu.quit", "q", 3),
        ]
        menu.items = specs.map { spec in
            guard let (key, equiv, tag) = spec else { return .separator() }
            let item = NSMenuItem(title: L10n.shared.text(key), action: #selector(contextMenuAction(_:)), keyEquivalent: equiv)
            (item.target, item.tag) = (self, tag)
            return item
        }
        return menu
    }
    func showContextMenu() {
        onWillShowMenu()
        guard let button = statusItem.button else { return }
        button.highlight(true)
        defer { button.highlight(false) }
        menuPresenter(contextMenu(), button)
    }
    @objc private func clicked() {
        let event = NSApp.currentEvent
        if event?.type == .rightMouseUp || event?.modifierFlags.contains(.control) == true { showContextMenu() } else { onToggle() }
    }
    private func renderKey(for button: NSStatusBarButton) -> SurfaceRenderKey { SurfaceRenderKey.current(for: button, backingScaleFactor: backingScaleProvider?(button)) }
    private func screenParametersDidChange() {
        (stabilizer, widthReserve, lastRenderState) = (MenuBarStabilizer(), MenuBarWidthReserve(), nil)
        guard statusItem.isVisible else { return }
        switch lastInput {
        case .strip(let snapshot, let layout, let gap, let monochrome): update(snapshot: snapshot, layout: layout, gap: gap, monochrome: monochrome)
        case .safeMode(let badge, let tooltip): setSafeMode(badge: badge, tooltip: tooltip)
        case nil: showNoReading()
        }
    }
    @objc private func contextMenuAction(_ sender: NSMenuItem) { [onEditPopup, onEditMenuBar, onSettings, { NSApp.terminate(nil) }][clamp(sender.tag, 0, 3)]() }
}

extension StatusItemController.ScreenMetrics {
    @MainActor init(_ screen: NSScreen) { self.init(frame: screen.frame, auxiliaryTopLeftArea: screen.auxiliaryTopLeftArea, auxiliaryTopRightArea: screen.auxiliaryTopRightArea) }
}
