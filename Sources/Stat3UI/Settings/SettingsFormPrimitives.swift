import AppKit
import Stat3Charts
import Stat3Model

// MARK: - Settings form factories

@MainActor func makeSettingsLabel(_ text: String, font: NSFont = DS.Font.listRow, color: NSColor = DS.Color.label,
                                   wrapping: Bool = false, lines: Int = 1, compressible: Bool = false) -> NSTextField {
    let field = wrapping ? NSTextField(wrappingLabelWithString: text) : NSTextField(labelWithString: text)
    (field.font, field.textColor, field.lineBreakMode, field.maximumNumberOfLines) = (font, color, wrapping ? .byWordWrapping : .byTruncatingTail, lines)
    if compressible { field.setContentCompressionResistancePriority(.defaultLow, for: .horizontal) }
    return field
}
@MainActor func makeSettingsSwitch(label: String, isOn: Bool = false, controlSize: NSControl.ControlSize = .small) -> NSSwitch {
    let toggle = NSSwitch()
    (toggle.state, toggle.controlSize) = (isOn ? .on : .off, controlSize)
    toggle.setAccessibilityLabel(label)
    return toggle
}
@MainActor func makeSettingsPopup(label: String = "", values: [String] = [], selected: Int = 0, disabled: [Int] = []) -> NSPopUpButton {
    let popup = NSPopUpButton(frame: .zero, pullsDown: false)
    popup.addItems(withTitles: values)
    disabled.forEach { popup.item(at: $0)?.isEnabled = false }
    if !values.isEmpty { popup.selectItem(at: clamp(selected, 0, values.count - 1)) }
    if !label.isEmpty { popup.setAccessibilityLabel(label) }
    return popup
}
@MainActor func makeSettingsStack(_ views: [NSView], orientation: NSUserInterfaceLayoutOrientation = .horizontal,
                                  alignment: NSLayoutConstraint.Attribute = .centerY, spacing: CGFloat = 8) -> NSStackView {
    let stack = NSStackView(views: views)
    (stack.orientation, stack.alignment, stack.spacing, stack.translatesAutoresizingMaskIntoConstraints) = (orientation, alignment, spacing, false)
    return stack
}
@MainActor func makeSettingsSpacer() -> NSView {
    let spacer = NSView()
    spacer.setContentHuggingPriority(.defaultLow, for: .horizontal)
    return spacer
}
@MainActor func makeSymbolButton(_ title: String, symbol: String, tint: NSColor = DS.Color.secondaryLabel,
                                 controlSize: NSControl.ControlSize = .regular, font: NSFont = DS.Font.listRow,
                                 imagePosition: NSControl.ImagePosition = .imageLeading, tip: String? = nil) -> NSButton {
    let button = NSButton(title: title, target: nil, action: nil)
    (button.image, button.imagePosition, button.isBordered, button.controlSize, button.font, button.contentTintColor, button.toolTip) =
        (.sfSymbol(symbol, accessibilityDescription: tip), imagePosition, false, controlSize, font, tint, tip)
    button.setAccessibilityLabel(title)
    return button
}
@MainActor func disclosureChevronSymbol(expanded: Bool = false, isRTL: Bool) -> String { expanded ? "chevron.down" : (isRTL ? "chevron.left" : "chevron.right") }
@MainActor func makeInsetRow(_ content: NSView, leading: CGFloat = DS.Metrics.settingsRowLabelInset, trailing: CGFloat? = DS.Metrics.settingsRowLabelInset) -> NSView {
    let row = FlippedLeafView()
    content.pinCenterY(in: row, leading: leading, trailing: trailing)
    return row
}

// MARK: - Settings list & form rows

/// Shared drag-reorder base for rows with a leading grip zone.
@MainActor
class DraggableListRow: FlippedLeafView {
    var gripZone: CGFloat = 0, rowID = ""
    private(set) var isDragging = false
    private var didMove = false
    var onDrag: ((DraggableListRow, CGFloat) -> Void)?, onDrop: (() -> Void)?

    private func isInGripZone(_ x: CGFloat) -> Bool { isRTL ? x >= bounds.width - gripZone : x < gripZone }

    @discardableResult
    func installChrome(gripZone: CGFloat, gripLeading: CGFloat, contentLeading: CGFloat,
                       trailing: CGFloat = DS.Metrics.settingsRowLabelInset, spacing: CGFloat, views: [NSView]) -> NSStackView {
        self.gripZone = gripZone
        let grip = NSImageView(image: .sfSymbol("line.3.horizontal") ?? NSImage()), content = makeSettingsStack(views, spacing: spacing)
        grip.contentTintColor = DS.Color.tertiaryLabel
        grip.setAccessibilityLabel(L10n.shared.text("settings.slot.reorder"))
        grip.pin(width: 12, height: 16)
        grip.pinCenterY(in: self, leading: gripLeading, trailing: nil)
        content.pinCenterY(in: self, leading: contentLeading, trailing: trailing)
        return content
    }

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    override func hitTest(_ point: NSPoint) -> NSView? { super.hitTest(point).map { isInGripZone(convert(point, from: superview).x) ? self : $0 } }
    override func viewWillMove(toWindow newWindow: NSWindow?) {
        super.viewWillMove(toWindow: newWindow)
        if newWindow == nil { (isDragging, didMove) = (false, false) }
    }
    override func mouseDown(with event: NSEvent) { (didMove, isDragging) = (false, isInGripZone(convert(event.locationInWindow, from: nil).x)) }
    override func mouseDragged(with event: NSEvent) {
        guard isDragging, let superview else { return }
        didMove = true
        onDrag?(self, superview.convert(event.locationInWindow, from: nil).y)
    }
    override func mouseUp(with event: NSEvent) {
        let shouldDrop = isDragging && didMove
        (isDragging, didMove) = (false, false)
        if shouldDrop { onDrop?() }
    }
}

/// Panel-row checklist: one 24pt row per catalog row with a reorder grip and visibility checkbox.
@MainActor
final class PanelRowListView: FlippedLeafView {
    struct Item {
        let id: String, title: String, isOn: Bool
        var isEnabled = true, hint: String?
    }
    static let rowHeight: CGFloat = 24
    private lazy var stack = FlippedStackView.vertical(in: self)
    var onToggle: ((String, Bool) -> Void)?, onReorder: (([String]) -> Void)?

    convenience init(items: [Item], onToggle: ((String, Bool) -> Void)? = nil, onReorder: (([String]) -> Void)? = nil) {
        self.init(frame: .zero)
        (self.onToggle, self.onReorder) = (onToggle, onReorder)
        for item in items {
            let row = DraggableListRow(), box = NSButton(checkboxWithTitle: item.title, target: self, action: #selector(toggled(_:)))
            (row.rowID, box.state, box.font, box.isEnabled, box.identifier, box.toolTip) = (item.id, item.isOn ? .on : .off, DS.Font.listRow, item.isEnabled, NSUserInterfaceItemIdentifier(item.id), item.hint)
            let hintViews: [NSView] = item.hint.map { [makeSettingsSpacer(), makeSettingsLabel($0, font: DS.Font.note, color: DS.Color.tertiaryLabel, compressible: true)] } ?? []
            row.installChrome(gripZone: 20, gripLeading: 10, contentLeading: 24, trailing: 10, spacing: 8, views: [box] + hintViews)
            row.onDrag = { [weak self] dragged, y in self?.stack.moveArrangedSubview(dragged, toY: y, rowHeight: Self.rowHeight) }
            row.onDrop = { [weak self] in if let self { self.onReorder?(self.stack.arrangedSubviews.compactMap { ($0 as? DraggableListRow)?.rowID }) } }
            stack.addFullWidth(row, height: Self.rowHeight)
        }
    }
    @objc private func toggled(_ sender: NSButton) { if let id = sender.identifier?.rawValue { onToggle?(id, sender.state == .on) } }
    override var intrinsicContentSize: NSSize { NSSize(width: NSView.noIntrinsicMetric, height: CGFloat(stack.arrangedSubviews.count) * Self.rowHeight) }
}

/// A rounded plate with rows stacked by Auto Layout and hairlines inset 14pt from the leading edge.
@MainActor
final class GroupPlateView: FlippedLeafView {
    private lazy var stack = FlippedStackView.vertical(in: self)

    convenience init(rows: [NSView]) {
        self.init(frame: .zero)
        wantsLayer = true
        rows.forEach {
            let intrinsicHeight = $0.intrinsicContentSize.height
            stack.addFullWidth($0, height: intrinsicHeight == NSView.noIntrinsicMetric || intrinsicHeight <= 0 ? DS.Metrics.settingsRowHeight : nil)
        }
    }
    var orderedRows: [NSView] { stack.arrangedSubviews }
    static func enclosing(_ view: NSView) -> GroupPlateView? { sequence(first: view, next: \.superview).dropFirst().first { $0 is GroupPlateView } as? GroupPlateView }
    func moveRow(_ row: NSView, toY y: CGFloat, limit: Int) { if stack.moveArrangedSubview(row, toY: y, rowHeight: DS.Metrics.settingsRowHeight, limit: limit) { needsDisplay = true } }
    override func draw(_ dirtyRect: NSRect) {
        Schematic.card(in: bounds, radius: DS.Metrics.settingsGroupRadius)
        stack.arrangedSubviews.dropLast().forEach { drawHairline(x: isRTL ? 0 : 14, y: $0.frame.maxY - 0.5, width: bounds.width - 14) }
    }
}

/// One labelled row inside a plate: name on the left, optional detail below, control on the right.
@MainActor
final class SettingsRowView: FlippedLeafView {
    static let multiLineHeight: CGFloat = 64
    private(set) var control: NSView?
    private var detailLabel: NSTextField?, wrapsDetail = false

    convenience init(title: String, detail: String? = nil, control: NSView? = nil, controlWidth: CGFloat? = nil, wrapsDetail: Bool = false) {
        self.init(frame: .zero)
        let (titleLabel, inset) = (makeSettingsLabel(title, compressible: true), DS.Metrics.settingsRowLabelInset)
        let subtitle = detail.map { makeSettingsLabel($0, font: DS.Font.note, color: DS.Color.secondaryLabel, wrapping: wrapsDetail, lines: wrapsDetail ? 2 : 1, compressible: true) }
        (self.wrapsDetail, self.control, detailLabel) = (wrapsDetail, control, subtitle)

        // Keep labels direct subviews via NSLayoutGuide so callers inspecting `label.superview` hit the row.
        let textGroup = NSLayoutGuide(), labels = [titleLabel, subtitle].compactMap { $0 }
        addLayoutGuide(textGroup)
        labels.forEach {
            $0.translatesAutoresizingMaskIntoConstraints = false
            addSubview($0)
        }
        var constraints = [
            textGroup.leadingAnchor.constraint(equalTo: leadingAnchor, constant: inset),
            textGroup.centerYAnchor.constraint(equalTo: centerYAnchor),
            textGroup.trailingAnchor.constraint(lessThanOrEqualTo: control?.leadingAnchor ?? trailingAnchor, constant: control != nil ? -8 : -inset),
            titleLabel.topAnchor.constraint(equalTo: textGroup.topAnchor),
            (subtitle ?? titleLabel).bottomAnchor.constraint(equalTo: textGroup.bottomAnchor),
        ] + labels.flatMap { [$0.leadingAnchor.constraint(equalTo: textGroup.leadingAnchor), $0.trailingAnchor.constraint(lessThanOrEqualTo: textGroup.trailingAnchor)] }
            + (subtitle.map { [$0.topAnchor.constraint(equalTo: titleLabel.bottomAnchor, constant: 1)] } ?? [])
        if let control {
            control.pin(width: controlWidth)
            control.lockPriorities(for: .horizontal)
            addSubview(control)
            constraints += [control.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -inset), control.centerYAnchor.constraint(equalTo: centerYAnchor)]
                + (controlWidth != nil ? [control.heightAnchor.constraint(greaterThanOrEqualToConstant: 24)] : [])
        }
        NSLayoutConstraint.activate(constraints)
    }
    func setDetail(_ text: String) {
        guard let detailLabel, detailLabel.stringValue != text else { return }
        detailLabel.stringValue = text
        invalidateIntrinsicContentSize()
    }
    override var intrinsicContentSize: NSSize {
        NSSize(width: NSView.noIntrinsicMetric, height: (wrapsDetail && detailLabel?.stringValue.isEmpty == false) ? Self.multiLineHeight : DS.Metrics.settingsRowHeight)
    }
}

/// Surface slot row: reorder grip, metric title, optional mode popup, optional inspector, remove.
@MainActor
final class SurfaceSlotRow: DraggableListRow {
    private(set) var slotID = UUID()
    private let titleLabel = makeSettingsLabel("", compressible: true)
    private var popup: NSPopUpButton?, options: NSButton?, remove = NSButton(), removeKey: LocalizationKey = "settings.menuBar.remove"
    private var onMode: ((Int) -> Void)?, onOptions: ((NSButton) -> Void)?, onRemove: (() -> Void)?

    convenience init(slotID: UUID, removeKey: LocalizationKey = "settings.menuBar.remove", onMode: ((Int) -> Void)? = nil,
                     onOptions: ((NSButton) -> Void)? = nil, onRemove: @escaping () -> Void) {
        self.init(frame: .zero)
        (self.slotID, self.removeKey, self.onMode, self.onOptions, self.onRemove) = (slotID, removeKey, onMode, onOptions, onRemove)
        var arranged: [NSView] = [titleLabel, makeSettingsSpacer()]
        if onMode != nil {
            let picker = makeSettingsPopup()
            (picker.target, picker.action, popup) = (self, #selector(controlFired(_:)), picker)
            picker.pin(width: 128)
            arranged.append(picker)
        }
        func addIcon(_ symbol: String, tip: String? = nil) -> NSButton {
            let button = makeSymbolButton("", symbol: symbol, imagePosition: .imageOnly, tip: tip)
            (button.target, button.action) = (self, #selector(controlFired(_:)))
            button.pin(width: 20, height: 20)
            arranged.append(button)
            return button
        }
        options = onOptions != nil ? addIcon("slider.horizontal.3", tip: L10n.shared.text("settings.menubar.options")) : nil
        remove = addIcon("minus.circle")
        let content = installChrome(gripZone: 24, gripLeading: 8, contentLeading: 28, spacing: 10, views: arranged)
        if let options { content.setCustomSpacing(6, after: options) }
    }
    func update(title: String, modeTitles: [String] = [], selected: Int = 0, removeEnabled: Bool) {
        if titleLabel.stringValue != title { titleLabel.stringValue = title }
        if let popup {
            popup.syncItems(titles: modeTitles, selecting: selected)
            popup.setAccessibilityLabel(L10n.shared.text("settings.menubar.modeFor", title))
        }
        options?.setAccessibilityLabel(L10n.shared.text("settings.menubar.optionsFor", title))
        (remove.isEnabled, remove.contentTintColor) = (removeEnabled, removeEnabled ? DS.Color.secondaryLabel : DS.Color.tertiaryLabel)
        remove.setAccessibilityLabel(L10n.shared.text(removeKey, title))
    }
    @objc private func controlFired(_ sender: NSControl) {
        if let popup, sender === popup { onMode?(popup.indexOfSelectedItem) }
        else if let options, sender === options { onOptions?(options) }
        else if sender === remove { onRemove?() }
    }
}

/// Custom-drawn clickable settings row with `.button` accessibility.
@MainActor
final class SettingsRowButton: LibraryChromeButton {
    var drawContent: ((NSRect, Bool) -> Void)?
    private var rowHeight: CGFloat = DS.Metrics.settingsRowHeight

    convenience init(label: String, help: String = "", value: String = "", height: CGFloat = DS.Metrics.settingsRowHeight,
                     onPress: (() -> Void)? = nil, draw: ((NSRect, Bool) -> Void)? = nil) {
        self.init(frame: .zero)
        (self.onPress, self.drawContent, self.rowHeight, title, focusRingType, wantsLayer) = (onPress, draw, height, "", .none, false)
        setAccessibilityElement(true)
        setAccessibilityRole(.button)
        setAccessibilityLabel(label)
        setAccessibilityHelp(help)
        if !value.isEmpty { setAccessibilityValue(value) }
    }
    override var isFlipped: Bool { true }
    override var intrinsicContentSize: NSSize { NSSize(width: NSView.noIntrinsicMetric, height: rowHeight) }
    override func resetCursorRects() { addCursorRect(bounds, cursor: .pointingHand) }
    override func draw(_ dirtyRect: NSRect) { drawContent?(bounds, isRTL) }
    override func refreshAppearance() { needsDisplay = true }

    static func themeRow(title: String, detail: String, theme: ColorTheme, selected: Bool, onSelect: @escaping (ColorTheme) -> Void) -> SettingsRowButton {
        SettingsRowButton(label: title, help: detail, value: selected ? L10n.shared.text("settings.theme.selected") : "", height: 48, onPress: { onSelect(theme) }) { bounds, rtl in
            let inset = DS.Metrics.settingsRowLabelInset, roles: [ColorRole] = [.primary, .secondary, .tertiary, .accent]
            let x0 = bounds.width - inset - (18 + CGFloat(roles.count - 1) * 15 + 14), width = max(x0 - inset - 8, 1)
            TextDraw.draw(title, in: NSRect(x: inset, y: 7, width: width, height: 18), mirroredIn: bounds, isRTL: rtl, font: DS.Font.listRow, color: DS.Color.label)
            TextDraw.draw(detail, in: NSRect(x: inset, y: 25, width: width, height: 16), mirroredIn: bounds, isRTL: rtl, font: DS.Font.note, color: DS.Color.secondaryLabel)
            if selected { Schematic.flippedSymbol("checkmark", in: NSRect(x: x0 + 3, y: bounds.midY - 6, width: 12, height: 12), bounds: bounds, isRTL: rtl, color: DS.Color.label, pointSize: 12) }
            for (index, role) in roles.enumerated() {
                Schematic.dot(in: TextDraw.flipRect(NSRect(x: x0 + 18 + CGFloat(index) * 15, y: bounds.midY - 6, width: 12, height: 12), in: bounds, isRTL: rtl), color: theme.color(for: role))
            }
        }
    }

    static func navigationRow(title: String, symbol: String, onPress: @escaping () -> Void) -> SettingsRowButton {
        SettingsRowButton(label: title, onPress: onPress) { bounds, rtl in
            let ltrTile = NSRect(x: 11, y: (bounds.height - 32) / 2, width: 32, height: 32), tile = TextDraw.flipRect(ltrTile, in: bounds, isRTL: rtl)
            Schematic.rounded(tile, radius: 8, fill: DS.Color.settingsNavigationTileFill, stroke: nil)
            NSView.drawSymbol(symbol, in: tile.insetBy(dx: 8, dy: 8), color: DS.Color.label, pointSize: 16)
            TextDraw.draw(title, in: NSRect(x: ltrTile.maxX + 12, y: bounds.midY - 8, width: max(bounds.width - ltrTile.maxX - 60, 1), height: 18), mirroredIn: bounds, isRTL: rtl, font: DS.Font.cardTitle, color: DS.Color.label)
            Schematic.flippedSymbol(disclosureChevronSymbol(isRTL: rtl), in: NSRect(x: bounds.width - 24, y: bounds.midY - 7, width: 9, height: 14), bounds: bounds, isRTL: rtl, color: DS.Color.secondaryLabel, pointSize: 11)
        }
    }
}

/// The status badge on the overview title row: a dot and "Running" / "Sampling paused".
@MainActor
final class OverviewStatusView: FlippedLeafView {
    private var running = false, text = ""
    convenience init(running: Bool, text: String) {
        self.init(frame: .zero)
        lockPriorities(for: .horizontal)
        setAccessibilityElement(true)
        setAccessibilityRole(.staticText)
        update(running: running, text: text)
    }
    override var intrinsicContentSize: NSSize { NSSize(width: 11 + TextDraw.width(text, font: DS.Font.note), height: 16) }
    func update(running: Bool, text: String) {
        guard running != self.running || text != self.text else { return }
        (self.running, self.text, needsDisplay) = (running, text, true)
        setAccessibilityLabel(text)
        invalidateIntrinsicContentSize()
    }
    override func draw(_ dirtyRect: NSRect) {
        drawDot(color: running ? DS.Color.statusOn : DS.Color.statusOff, x: 0, y: bounds.midY - 3, size: 6)
        drawText(text, in: NSRect(x: 11, y: bounds.midY - 7, width: max(bounds.width - 11, 1), height: 15), font: DS.Font.note, color: DS.Color.secondaryLabel)
    }
}
