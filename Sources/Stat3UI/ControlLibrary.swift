import AppKit
import Stat3Charts
import Stat3Model

/// A control the library can place: a card carries its full tree, a tool restores a hidden slot,
/// and a row restores a hidden module detail row.
struct ControlLibraryItem: Hashable {
    enum Kind: Hashable { case card(CardPreset), tool(ToolSlot), row(id: String, title: DisplayText) }
    let kind: Kind, isApplied: Bool

    var meta: (payloadKind: ControlLibraryDragPayload.Kind, rawID: String, title: DisplayText, group: ControlLibraryCategory) {
        switch kind {
        case .card(let preset): (.card, preset.id, preset.title, .cards)
        case .tool(let slot): (.tool, slot.rawValue, .localized(slot.titleKey), .tools)
        case .row(let id, let title): (.row, id, title, .rows)
        }
    }
    var id: String { "\(meta.payloadKind.rawValue):\(meta.rawID)" }
    var title: DisplayText { meta.title }
    var group: ControlLibraryCategory { meta.group }

    @MainActor static func externalCardPresets(in snapshot: AppSnapshot) -> [CardPreset] {
        MetricCatalog.sections(in: snapshot).filter { $0.source != "local" }.flatMap(\.entries).compactMap { entry in
            let binding = ChartBinding(id: StableUIHash.uuid(for: entry.id), chart: MetricCatalog.defaultChart(for: entry.shape), metrics: [entry.ref], title: entry.title)
            let preset = CardPreset(id: "external:\(entry.id)", title: entry.title, layout: .chart(binding))
            return preset.isAvailable(on: .popup) ? preset : nil
        }
    }
    @MainActor static func cardPreset(id: String, in snapshot: AppSnapshot) -> CardPreset? {
        CardLibrary.presets.first { $0.id == id } ?? externalCardPresets(in: snapshot).first { $0.id == id }
    }
    static func cardMatchesPreset(_ card: Card, _ preset: CardPreset) -> Bool {
        if card.layout == preset.layout { return true }
        if case .chart(let lhs, _) = card.layout, case .chart(let rhs, _) = preset.layout { return lhs.metrics == rhs.metrics && lhs.chart == rhs.chart }
        return false
    }
    @MainActor static func catalog(cards: [Card], toolRow: ToolRow, snapshot: AppSnapshot = .empty) -> [ControlLibraryItem] {
        let row = toolRow.normalized()
        return (CardLibrary.presets(for: .popup) + externalCardPresets(in: snapshot)).map { preset in
            ControlLibraryItem(kind: .card(preset), isApplied: cards.contains { cardMatchesPreset($0, preset) })
        } + row.order.map { ControlLibraryItem(kind: .tool($0), isApplied: !row.hidden.contains($0)) }
    }
    static func catalog(rows: [PanelRow], order: [String], hidden: Set<String>) -> [ControlLibraryItem] {
        CatalogFilter.apply(rows, order: order, hidden: [], id: \.id).map { ControlLibraryItem(kind: .row(id: $0.id, title: $0.title), isApplied: !hidden.contains($0.id)) }
    }
}

enum ControlLibraryCategory: String, CaseIterable {
    case all, cards, tools, rows
    static let contentGroups: [ControlLibraryCategory] = [.cards, .tools, .rows]

    @MainActor
    var spec: (key: LocalizationKey, symbol: String, tint: NSColor, tileHeight: CGFloat) {
        switch self {
        case .all: ("library.all", "square.grid.2x2", DS.Color.libraryCategoryAllTint, 44)
        case .cards: ("library.cards", "rectangle.stack", DS.Color.data(.primary), 156)
        case .tools: ("library.tools", "wrench.and.screwdriver", DS.Color.data(.accent), 150)
        case .rows: ("library.rows", "list.bullet", DS.Color.controlAccent, 44)
        }
    }
    func includes(_ item: ControlLibraryItem) -> Bool { self == .all || self == item.group }
}

/// Pasteboard payload a tile drags and the popup accepts.
struct ControlLibraryDragPayload: Codable, Equatable {
    enum Kind: String, Codable { case card, tool, row }
    let kind: Kind, id: String
    init(kind: Kind, id: String) { (self.kind, self.id) = (kind, id) }
    init(item: ControlLibraryItem) { self.init(kind: item.meta.payloadKind, id: item.meta.rawID) }
}

enum ControlLibraryPasteboard {
    static let type = NSPasteboard.PasteboardType("dev.stat3.control-library")

    static func item(_ payload: ControlLibraryDragPayload) -> NSPasteboardItem {
        let item = NSPasteboardItem()
        if let data = try? JSONEncoder().encode(payload), let text = String(data: data, encoding: .utf8) { item.setString(text, forType: type) }
        return item
    }
    static func payload(from pasteboard: NSPasteboard) -> ControlLibraryDragPayload? {
        pasteboard.string(forType: type)?.data(using: .utf8).flatMap { try? JSONDecoder().decode(ControlLibraryDragPayload.self, from: $0) }
    }
    @MainActor static func payload(from info: NSDraggingInfo) -> ControlLibraryDragPayload? { payload(from: info.draggingPasteboard) }
}

/// Screen-centred sheet for arranging popup cards, tools, and detail rows.
@MainActor
final class ControlLibraryWindow: TabLoopWindow {
    private static let defaultSize = NSSize(width: DS.Metrics.libraryWidth, height: DS.Metrics.libraryHeight)

    let library = ControlLibraryView()
    var onAdd: ((ControlLibraryItem) -> Void)? { get { library.onAdd } set { library.onAdd = newValue } }
    var onDone: (() -> Void)? { get { library.onDone } set { library.onDone = newValue } }
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { true }
    static func centeredFrame(size: NSSize, screen: NSRect, margin: CGFloat = 6) -> NSRect {
        screen.centered(size: NSSize(width: min(size.width, max(1, screen.width - margin * 2)), height: min(size.height, max(1, screen.height - margin * 2))))
    }
    init() {
        let frame = NSRect(origin: .zero, size: Self.defaultSize)
        super.init(contentRect: frame, styleMask: [.borderless], backing: .buffered, defer: false)
        (title, isOpaque, backgroundColor, hasShadow, hidesOnDeactivate) = (L10n.shared.text("tool.editMenu"), false, .clear, true, false)
        (isReleasedWhenClosed, animationBehavior, isMovableByWindowBackground) = (false, .none, false)
        (level, collectionBehavior) = (NSWindow.Level(rawValue: NSWindow.Level.popUpMenu.rawValue + 1), [.transient, .moveToActiveSpace, .fullScreenAuxiliary])
        contentView = AccessibleMaterialView(frame: frame, cornerRadius: 16, continuous: true, masksToRoundedBounds: true, hosting: library)
        WindowPresentation.configure(self)
    }
    func center(on screen: NSRect) { setFrame(Self.centeredFrame(size: Self.defaultSize, screen: screen), display: false) }
    func present() {
        title = L10n.shared.text("tool.editMenu")
        library.rebuildKeyViewLoop()
        WindowPresentation.present(self, makeKey: true, regardless: true)
        library.focusSearchField()
    }
    func update(items: [ControlLibraryItem], resetFilter: Bool = false) { library.update(items: items, resetFilter: resetFilter) }
    func update(snapshot: AppSnapshot, diskSettings: ModulePanelSettings? = nil) { library.update(snapshot: snapshot, diskSettings: diskSettings) }
}

@MainActor
final class ControlLibraryView: FlippedLeafView, NSSearchFieldDelegate {
    private static let footerHeight: CGFloat = 52
    var onAdd: ((ControlLibraryItem) -> Void)?, onDone: (() -> Void)?
    /// Injectable display scale for tests; defaults to the hosting window or main screen scale.
    var backingScaleProvider: (() -> CGFloat)?

    private(set) var items: [ControlLibraryItem] = [], category: ControlLibraryCategory = .all, filteredItems: [ControlLibraryItem] = []
    private var snapshot = AppSnapshot.empty, diskSettings: ModulePanelSettings?, lastChromeKey: SurfaceRenderKey?
    private let search = makeSmallSearchField(), document = SectionDocument(), done = DonePillButton(), scroll: NSScrollView
    private var categoryRows: [SelectableRowButton] = [], tiles: [String: ControlLibraryTile] = [:]

    private final class SectionDocument: FlippedLeafView {
        var sections: [(y: CGFloat, key: LocalizationKey, separatorY: CGFloat?)] = [] { didSet { needsDisplay = true } }
        override func draw(_ dirtyRect: NSRect) {
            super.draw(dirtyRect)
            let inset = DS.Metrics.libraryInset, width = max(0, bounds.width - inset * 2)
            for s in sections {
                if let sepY = s.separatorY, sepY >= dirtyRect.minY - 1, sepY <= dirtyRect.maxY + 1 { drawHairline(x: inset, y: sepY, width: width, color: DS.Color.ink(0.10)) }
                drawText(L10n.shared.text(s.key), in: NSRect(x: inset, y: s.y, width: width, height: 18), font: DS.Font.bodySemibold, color: DS.Color.secondaryLabel)
            }
        }
    }

    override init(frame frameRect: NSRect) {
        scroll = makeOverlayScrollView(document: document)
        super.init(frame: frameRect)
        (wantsLayer, search.delegate, done.onPress) = (true, self, { [weak self] in self?.onDone?() })
        categoryRows = ControlLibraryCategory.allCases.map { category in
            SelectableRowButton(
                id: category.rawValue, title: .localized(category.spec.key),
                icon: .tile(symbol: category.spec.symbol, tint: { category.spec.tint }),
                cornerRadius: 10, selectedFill: { DS.Color.ink(0.11) }, isSelected: category == .all
            ) { [weak self] in self?.select(category) }
        }
        ([search, scroll, done] + categoryRows).forEach(addSubview)
        applyChromeAppearance()
    }

    var cachedTileCountForTesting: Int { tiles.count }
    func tile(for id: String) -> ControlLibraryTile? { tiles[id] }
    func controlTextDidChange(_ notification: Notification) { applyFilter() }
    @discardableResult func focusSearchField() -> Bool { window?.makeFirstResponder(search) ?? false }
    func control(_ control: NSControl, textView: NSTextView, doCommandBy commandSelector: Selector) -> Bool { window?.handleTabCommand(commandSelector) ?? false }
    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        rebuildKeyViewLoop()
    }
    override func viewDidChangeBackingProperties() {
        super.viewDidChangeBackingProperties()
        update(snapshot: snapshot, diskSettings: diskSettings)
    }
    private func visibleTiles(in category: ControlLibraryCategory) -> [ControlLibraryTile] { filteredItems.filter { $0.group == category }.compactMap { tiles[$0.id] } }
    func rebuildKeyViewLoop() { window?.installKeyViewLoop([search] + categoryRows + ControlLibraryCategory.contentGroups.flatMap(visibleTiles(in:)) + [done]) }
    func update(items: [ControlLibraryItem], resetFilter: Bool = false) {
        applyChromeAppearance(force: false)
        if resetFilter {
            search.stringValue = ""
            select(.all, apply: false)
        }
        self.items = items
        applyFilter(pruningTo: Set(items.map(\.id)))
    }
    func update(snapshot: AppSnapshot, diskSettings: ModulePanelSettings? = nil) {
        (self.snapshot, self.diskSettings) = (snapshot, diskSettings)
        applyChromeAppearance(force: false)
        let availability = SnapshotAvailability(snapshot: snapshot), scale = backingScaleProvider?()
        tiles.values.filter { $0.superview === document }.forEach { $0.update(item: $0.item, snapshot: snapshot, availability: availability, backingScale: scale, diskSettings: diskSettings) }
    }
    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        applyChromeAppearance()
        update(snapshot: snapshot, diskSettings: diskSettings)
        markForDisplayRecursively()
    }
    private func applyChromeAppearance(force: Bool = true) {
        let key = SurfaceRenderKey.current(for: self)
        guard force || key != lastChromeKey else { return }
        lastChromeKey = key
        let searchTitle = L10n.shared.text("library.search")
        window?.title = L10n.shared.text("tool.editMenu")
        search.placeholderString = searchTitle
        search.setAccessibilityLabel(searchTitle)
        (categoryRows + [done] as [LibraryChromeButton]).forEach { $0.refreshAppearance() }
        (document.needsDisplay, needsDisplay) = (true, true)
    }
    /// Test seam: the same path a click and accessibility press take.
    @discardableResult func activate(_ id: String) -> Bool {
        guard let item = items.first(where: { $0.id == id }), !item.isApplied else { return false }
        onAdd?(item)
        return true
    }
    func select(_ category: ControlLibraryCategory, apply: Bool = true) {
        self.category = category
        categoryRows.forEach { $0.isSelected = $0.rowID == category.rawValue }
        if apply { applyFilter() }
    }
    private func applyFilter(pruningTo activeIDs: Set<String>? = nil) {
        let query = search.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        filteredItems = items.filter { category.includes($0) && (query.isEmpty || L10n.shared.text($0.title).localizedCaseInsensitiveContains(query)) }
        let availability = SnapshotAvailability(snapshot: snapshot), scale = backingScaleProvider?(), visibleKeys = Set(filteredItems.map(\.id))
        for item in filteredItems {
            let tile = tiles[item.id] ?? {
                let t = ControlLibraryTile(item: item)
                t.onAdd = { [weak self] in _ = self?.activate($0.id) }
                tiles[item.id] = t
                return t
            }()
            if tile.superview !== document { document.addSubview(tile) }
            tile.update(item: item, snapshot: snapshot, availability: availability, backingScale: scale, diskSettings: diskSettings)
        }
        for (id, tile) in tiles where !visibleKeys.contains(id) || activeIDs?.contains(id) == false {
            tile.removeFromSuperview()
            if activeIDs?.contains(id) == false { tiles.removeValue(forKey: id) }
        }
        rebuildKeyViewLoop()
        (needsLayout, needsDisplay) = (true, true)
    }

    override func layout() {
        super.layout()
        let (inset, sidebar) = (DS.Metrics.libraryInset, DS.Metrics.librarySidebarWidth), rowH: CGFloat = 46, body = max(0, bounds.height - Self.footerHeight)
        search.frame = mirror(NSRect(x: inset, y: inset, width: max(0, sidebar - inset * 2), height: 28))
        for (index, row) in categoryRows.enumerated() {
            syncDirection(to: row)
            row.frame = mirror(NSRect(x: 8, y: search.frame.maxY + 14 + CGFloat(index) * (rowH + 4), width: max(0, sidebar - 16), height: rowH))
        }
        scroll.frame = mirror(NSRect(x: sidebar + 1, y: 0, width: max(0, bounds.width - sidebar - 1), height: body))
        syncDirection(to: document)
        layoutDocument(width: scroll.contentSize.width, height: body)
        let doneWidth = min(80, max(0, bounds.width - inset))
        done.frame = mirror(NSRect(x: max(0, bounds.width - inset - doneWidth), y: body + 13, width: doneWidth, height: 26))
        needsDisplay = true
    }

    private func layoutDocument(width: CGFloat, height: CGFloat) {
        let inset = DS.Metrics.libraryInset, gap: CGFloat = 14
        let safeWidth = max(0, width), safeHeight = max(0, height), contentWidth = max(0, safeWidth - inset * 2)
        let container = NSRect(x: 0, y: 0, width: safeWidth, height: 0)
        var y = inset, sections: [(y: CGFloat, key: LocalizationKey, separatorY: CGFloat?)] = []
        for category in ControlLibraryCategory.contentGroups {
            let groupTiles = visibleTiles(in: category)
            guard !groupTiles.isEmpty else { continue }
            sections.append((y, category.spec.key, y > inset ? y - 8 : nil))
            y += 30
            let cols = category == .tools ? 3 : 1, tileHeight = category.spec.tileHeight
            let tileWidth = max(0, (contentWidth - gap * CGFloat(cols - 1)) / CGFloat(cols))
            for (index, tile) in groupTiles.enumerated() {
                syncDirection(to: tile)
                tile.frame = TextDraw.flipRect(NSRect(x: inset + CGFloat(index % cols) * (tileWidth + gap), y: y + CGFloat(index / cols) * (tileHeight + gap), width: tileWidth, height: tileHeight), in: container, isRTL: isRTL)
            }
            y += CGFloat((groupTiles.count + cols - 1) / cols) * (tileHeight + gap) + 8
        }
        (document.sections, document.frame) = (sections, NSRect(x: 0, y: 0, width: safeWidth, height: max(y, safeHeight)))
    }

    override func draw(_ dirtyRect: NSRect) {
        super.draw(dirtyRect)
        let (inset, sidebar) = (DS.Metrics.libraryInset, DS.Metrics.librarySidebarWidth)
        let body = max(0, bounds.height - Self.footerHeight), contentX = sidebar + 1 + inset, divider = mirror(NSRect(x: sidebar, y: 0, width: 1, height: max(0, bounds.height)))
        drawHairline(x: divider.minX, y: divider.minY, width: divider.width, height: divider.height, color: DS.Color.ink(0.10))
        drawHairline(x: 0, y: body, width: max(0, bounds.width), color: DS.Color.ink(0.10))
        let contentWidth = max(0, bounds.width - contentX - inset)
        drawText(L10n.shared.text("library.hint"), in: NSRect(x: contentX, y: body + 18, width: min(280, contentWidth), height: 16), font: DS.Font.control, color: DS.Color.secondaryLabel)
        if filteredItems.isEmpty { drawText(L10n.shared.text("library.empty"), in: NSRect(x: contentX, y: body / 2 - 10, width: contentWidth, height: 20), font: DS.Font.control, color: DS.Color.secondaryLabel, edge: .center) }
    }

    /// Return and Escape finish, except Escape yields to active IME composition and Return stays
    /// inside the search field, focused sidebar buttons, focused tiles, or the Done button.
    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        guard event.hasNoUserModifiers else { return super.performKeyEquivalent(with: event) }
        let responder = window?.firstResponder
        let searchFocused = responder === search || responder === search.currentEditor() || (responder as? NSTextView)?.delegate as AnyObject? === search
        let isEscape = event.keyCode == 53 && (responder as? NSTextView)?.hasMarkedText() != true
        let isReturn = [36, 76].contains(event.keyCode) && !(responder is ControlLibraryTile) && !(responder is FocusableLibraryButton) && !searchFocused
        guard isEscape || isReturn else { return super.performKeyEquivalent(with: event) }
        onDone?()
        return true
    }
}

/// The accent pill used by both the control library footer and the popup editor.
@MainActor
final class DonePillButton: FocusableLibraryButton {
    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        layer?.masksToBounds = true
        refreshAppearance()
    }
    override var isHighlighted: Bool { didSet { layer?.opacity = isHighlighted ? 0.85 : 1 } }
    override func layout() {
        super.layout()
        layer?.cornerRadius = max(0, bounds.height) / 2
    }
    override func refreshAppearance() {
        let title = L10n.shared.text("popup.edit.done")
        withAppearance { layer?.backgroundColor = DS.Color.controlAccent.cgColor }
        attributedTitle = TextDraw.attributed(title, attributes: [.font: DS.Font.bodySemibold, .foregroundColor: DS.Color.onDarkInk], alignment: .center)
        setAccessibilityLabel(title)
    }
}

/// Captures only snapshot availability structure so card previews stay cached across 1–2s ticks.
fileprivate struct SnapshotAvailability: Hashable {
    let availableSeries: Set<SeriesKey>, unavailable: [MetricIdentity: UnavailableReason]
    let hasBattery: Bool, hasNetwork: Bool, volumeMounts: Set<String>

    init(snapshot: AppSnapshot) {
        availableSeries = Set(snapshot.series.filter(\.isAvailable).map(\.key))
        (unavailable, hasBattery, hasNetwork, volumeMounts) = (snapshot.unavailable, snapshot.battery != nil, snapshot.network != nil, Set(snapshot.volumeClasses.keys))
    }
}

/// One library tile: card tiles draw a cached `CardView` raster, tool tiles draw an icon plate,
/// and row tiles draw a compact single-line item. Supports keyboard focus, click, and drag.
@MainActor
final class ControlLibraryTile: FlippedLeafView, NSDraggingSource {
    private struct DiskPreviewKey: Equatable { let volumeOrder: [String], hiddenVolumes: Set<String> }
    private enum CacheKey: Equatable { case card(CardPreset, SurfaceRenderKey, SnapshotAvailability, DiskPreviewKey?), tool(ToolSlot, SurfaceRenderKey), row(SurfaceRenderKey) }

    private static let tileRadius: CGFloat = 22
    private(set) var item: ControlLibraryItem, preview: NSImage?, previewRenderCount = 0
    private(set) var hovered = false { didSet { needsDisplay = true } }
    private(set) var mouseDownPoint: NSPoint?
    var onAdd: ((ControlLibraryItem) -> Void)?
    private var cacheKey: CacheKey?, toolImage: NSImage?, toolIsAppIcon = false, tracking: NSTrackingArea?

    var previewOpacity: CGFloat { item.isApplied ? 0.45 : 1 }
    override var acceptsFirstResponder: Bool { true }
    private var isRow: Bool { item.group == .rows }
    private static func insetOne(_ r: NSRect) -> NSRect { NSRect(x: r.minX + 1, y: r.minY + 1, width: max(0, r.width - 2), height: max(0, r.height - 2)) }

    init(item: ControlLibraryItem) {
        self.item = item
        super.init(frame: .zero)
        setAccessibilityElement(true)
        setAccessibilityRole(.button)
        syncAccessibility()
    }
    private func syncAccessibility() {
        setAccessibilityLabel(L10n.shared.text(item.title))
        setAccessibilityEnabled(!item.isApplied)
        setAccessibilityHelp(item.isApplied ? nil : L10n.shared.text("library.hint"))
    }
    private func redraw(_ ok: Bool) -> Bool {
        if ok { needsDisplay = true }
        return ok
    }
    override func becomeFirstResponder() -> Bool { redraw(super.becomeFirstResponder()) }
    override func resignFirstResponder() -> Bool { redraw(super.resignFirstResponder()) }
    override func viewWillMove(toWindow newWindow: NSWindow?) {
        super.viewWillMove(toWindow: newWindow)
        if newWindow == nil { (hovered, mouseDownPoint, needsDisplay) = (false, nil, true) }
    }
    fileprivate func update(item: ControlLibraryItem, snapshot: AppSnapshot, availability: SnapshotAvailability, backingScale: CGFloat?, diskSettings: ModulePanelSettings? = nil) {
        let previousItem = self.item
        self.item = item
        let renderKey = SurfaceRenderKey.current(for: self, backingScaleFactor: backingScale)
        let (key, missingAsset): (CacheKey, Bool) = switch item.kind {
        case .card(let preset):
            (.card(preset, renderKey, availability,
                   preset.layout.leaves.contains { if case .volumeList = $0 { true } else { false } }
                       ? DiskPreviewKey(volumeOrder: diskSettings?.volumeOrder ?? [], hiddenVolumes: diskSettings?.hiddenVolumes ?? []) : nil),
             preview == nil)
        case .tool(let slot): (.tool(slot, renderKey), toolImage == nil)
        case .row: (.row(renderKey), false)
        }
        let assetChanged = cacheKey != key || missingAsset
        if assetChanged {
            (preview, toolImage, toolIsAppIcon, cacheKey) = (nil, nil, false, key)
            if case .card(let preset) = item.kind {
                preview = Self.cardImage(for: preset, snapshot: snapshot, appearance: effectiveAppearance, backingScale: renderKey.backingScaleFactor, diskSettings: diskSettings)
                previewRenderCount += 1
            } else if case .tool(let slot) = item.kind {
                withAppearance { (toolImage, toolIsAppIcon) = Self.image(for: slot) }
            }
        }
        if previousItem != item || assetChanged {
            syncAccessibility()
            if previousItem.isApplied != item.isApplied { window?.invalidateCursorRects(for: self) }
            needsDisplay = true
        }
    }

    private static func drawRow(title: String, in container: NSRect, applied: Bool, isRTL: Bool) {
        let titleWidth = max(0, container.width - 76)
        let ltrIcon = titleWidth > 0 ? NSRect(x: container.minX + 12, y: container.midY - 8, width: 16, height: 16) : container.centered(size: NSSize(width: 16, height: 16))
        drawSymbol("rectangle.split.3x1", in: TextDraw.flipRect(ltrIcon, in: container, isRTL: isRTL),
                   color: applied ? DS.Color.secondaryLabel : DS.Color.data(.primary), fraction: applied ? 0.6 : 1)
        guard titleWidth > 0 else { return }
        TextDraw.draw(title, in: NSRect(x: ltrIcon.maxX + 10, y: container.midY - 8, width: titleWidth, height: 16),
                      mirroredIn: container, isRTL: isRTL, font: DS.Font.body, color: applied ? DS.Color.secondaryLabel : DS.Color.label)
    }
    private static func drawArtwork(title: String, isApplied: Bool, preview: NSImage?, toolImage: NSImage?, toolIsAppIcon: Bool, isRow: Bool = false, isRTL: Bool = false, in rect: NSRect, opacity: CGFloat) {
        guard rect.width > 0, rect.height > 0 else { return }
        if isRow {
            Schematic.rounded(rect, radius: tileRadius, fill: DS.Color.ink(0.06), stroke: nil)
            return drawRow(title: title, in: rect, applied: false, isRTL: isRTL)
        }
        let box = rect.centered(size: NSSize(width: DS.Metrics.libraryGlyphBox, height: DS.Metrics.libraryGlyphBox), rounded: true)
        if let image = preview ?? toolImage {
            let target = preview != nil ? rect : (toolIsAppIcon ? box : box.insetBy(dx: 12, dy: 12))
            image.draw(in: target, from: .zero, operation: .sourceOver, fraction: opacity, respectFlipped: true, hints: [.interpolation: NSImageInterpolation.high])
        } else {
            drawBadge("questionmark", in: box, inset: 14, fill: DS.Color.data(.accent).withAlphaComponent(isApplied ? 0.07 : 0.16), tint: DS.Color.data(.accent), fraction: isApplied ? 0.5 : 1)
        }
    }
    override func draw(_ dirtyRect: NSRect) {
        let container = Self.insetOne(bounds), artwork = artworkRect(in: container), showHover = hovered && !item.isApplied, title = L10n.shared.text(item.title)
        let focusRect = isRow ? container : (preview.map { fittedRect(for: $0, in: artwork) } ?? artwork), radius: CGFloat = (!isRow && preview != nil) ? 8 : Self.tileRadius
        if showHover { fillRounded(focusRect, radius: radius, color: DS.Color.ink(0.11)) }
        fillRounded(focusRect, radius: radius, color: DS.Color.ink(0.06))
        if isRow {
            Self.drawRow(title: title, in: container, applied: item.isApplied, isRTL: isRTL)
        } else {
            Self.drawArtwork(title: title, isApplied: item.isApplied, preview: preview, toolImage: toolImage, toolIsAppIcon: toolIsAppIcon, in: focusRect, opacity: previewOpacity)
            TextDraw.draw(title, in: NSRect(x: container.minX + 4, y: artwork.maxY + 8, width: max(0, container.width - 8), height: 18), font: DS.Font.body, color: item.isApplied ? DS.Color.secondaryLabel : DS.Color.label, alignment: .center)
        }
        if showHover { Self.drawBadge("plus", in: mirror(NSRect(x: bounds.maxX - 26, y: bounds.minY + 10, width: 16, height: 16)), inset: 3, fill: DS.Color.controlAccent, tint: DS.Color.onDarkInk, pointSize: 10, weight: .bold) }
        if window?.firstResponder === self { Schematic.rounded(Self.insetOne(focusRect), radius: radius, stroke: DS.Color.data(.accent).withAlphaComponent(0.9), lineWidth: 2) }
    }
    private static func drawBadge(_ symbol: String, in rect: NSRect, inset: CGFloat, fill: NSColor, tint: NSColor, fraction: CGFloat = 1, pointSize: CGFloat? = nil, weight: NSFont.Weight = .regular) {
        Schematic.dot(in: rect, color: fill)
        drawSymbol(symbol, in: rect.insetBy(dx: inset, dy: inset), color: tint, pointSize: pointSize, weight: weight, fraction: fraction)
    }
    func artworkRect(in container: NSRect) -> NSRect {
        if isRow { return container }
        guard preview != nil else {
            let side = max(0, min(container.width - 2, container.height - 26))
            return NSRect(x: (container.midX - side / 2).rounded(), y: container.minY, width: side, height: side)
        }
        let height = min(112, max(0, container.height)), width = max(0, container.width - 20)
        return NSRect(x: (container.midX - width / 2).rounded(), y: (container.minY + max((container.height - (height + 26)) / 2, 2)).rounded(), width: width, height: height)
    }
    private func fittedRect(for image: NSImage, in rect: NSRect) -> NSRect {
        guard image.size.width > 0, image.size.height > 0, rect.width > 0, rect.height > 0 else { return NSRect(x: rect.minX, y: rect.minY, width: max(0, rect.width), height: max(0, rect.height)) }
        let scale = min(rect.width / image.size.width, rect.height / image.size.height)
        return rect.centered(size: NSSize(width: image.size.width * scale, height: image.size.height * scale))
    }
    @discardableResult private func activateIfAvailable() -> Bool {
        guard !item.isApplied else { return false }
        onAdd?(item)
        return true
    }
    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        installTrackingArea(&tracking)
    }
    override func mouseEntered(with event: NSEvent) { hovered = true }
    override func mouseExited(with event: NSEvent) { hovered = false }
    override func resetCursorRects() { addCursorRect(bounds, cursor: item.isApplied ? .arrow : .openHand) }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    override func accessibilityPerformPress() -> Bool { activateIfAvailable() }
    func draggingSession(_ session: NSDraggingSession, sourceOperationMaskFor context: NSDraggingContext) -> NSDragOperation { .copy }
    override func keyDown(with event: NSEvent) { event.isPlainActivationKey ? _ = activateIfAvailable() : super.keyDown(with: event) }
    override func mouseDown(with event: NSEvent) { mouseDownPoint = item.isApplied ? nil : convert(event.locationInWindow, from: nil) }

    func dragPreview() -> (image: NSImage, frame: NSRect)? {
        let artwork = artworkRect(in: Self.insetOne(bounds)), glyph = NSSize(width: DS.Metrics.libraryGlyphBox, height: DS.Metrics.libraryGlyphBox)
        let size = isRow ? (artwork.width > 0 && artwork.height > 0 ? artwork.size : glyph) : (preview.map { fittedRect(for: $0, in: artwork).size } ?? glyph)
        guard size.width > 0, size.height > 0 else { return nil }
        let (row, title, applied, card, tool, appIcon, rtl) = (isRow, L10n.shared.text(item.title), item.isApplied, preview, toolImage, toolIsAppIcon, isRTL)
        let image = NSImage(size: size, flipped: true) { _ in
            MainActor.assumeIsolated {
                Self.drawArtwork(title: title, isApplied: applied, preview: card, toolImage: tool,
                                 toolIsAppIcon: appIcon, isRow: row, isRTL: rtl, in: NSRect(origin: .zero, size: size), opacity: 1)
            }
            return true
        }
        return (image, artwork.centered(size: image.size))
    }
    override func mouseDragged(with event: NSEvent) {
        guard !item.isApplied, let start = mouseDownPoint else { return }
        let point = convert(event.locationInWindow, from: nil)
        guard hypot(point.x - start.x, point.y - start.y) >= 3 else { return }
        mouseDownPoint = nil
        guard let drag = dragPreview() else { return }
        let dragItem = NSDraggingItem(pasteboardWriter: ControlLibraryPasteboard.item(ControlLibraryDragPayload(item: item)))
        dragItem.setDraggingFrame(drag.frame, contents: drag.image)
        beginDraggingSession(with: [dragItem], event: event, source: self)
    }
    override func mouseUp(with event: NSEvent) {
        let clicked = mouseDownPoint != nil
        mouseDownPoint = nil
        if clicked, !item.isApplied, bounds.contains(convert(event.locationInWindow, from: nil)) { activateIfAvailable() }
    }
    private static func cardImage(for preset: CardPreset, snapshot: AppSnapshot, appearance: NSAppearance, backingScale: CGFloat, diskSettings: ModulePanelSettings? = nil) -> NSImage? {
        let card = CardView(card: preset.card())
        (card.appearance, card.frame) = (appearance, NSRect(x: 0, y: 0, width: DS.Metrics.popupWidth, height: card.cardHeight))
        card.update(snapshot, diskSettings: diskSettings)
        card.frame.size.height = card.cardHeight
        card.layoutSubtreeIfNeeded()
        return card.cachedBitmap(scale: backingScale).map { rep in
            let image = NSImage(size: card.bounds.size)
            image.addRepresentation(rep)
            return image
        }
    }
    private static func image(for slot: ToolSlot) -> (NSImage?, Bool) {
        slot.bundleID.flatMap { NSWorkspace.shared.urlForApplication(withBundleIdentifier: $0) }
            .map { (fileIcon(forPath: $0.path, size: DS.Metrics.libraryGlyphBox), true) }
            ?? (.sfSymbol(slot.symbol, pointSize: 24, color: DS.Color.data(.accent)), false)
    }
}
