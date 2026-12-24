import AppKit
import Stat3Charts
import Stat3Model
import Stat3Sources
import Stat3Store

/// Deterministic FNV-1a hashes for UI identities (focus tags and synthetic external chart UUIDs).
enum StableUIHash {
    static func tag(for key: String) -> Int { Int(StableHash.fnv1a64(key) & 0x7FFF_FFFF) }
    static func uuid(for key: String) -> UUID {
        var pair = (StableHash.fnv1a64(key).bigEndian, StableHash.fnv1a64(key.utf8.lazy.map { $0 &+ 0x5a }, seed: 0x84222325cbf29ce4).bigEndian)
        return withUnsafeBytes(of: &pair) { UUID(uuid: $0.load(as: uuid_t.self)) }
    }
}

/// One settings page: 44pt top inset, 22pt title, 16pt gap, grouped plates 600pt wide and 44pt rows.
@MainActor
final class SettingsPageView: FlippedLeafView, NSSearchFieldDelegate {
    static let moduleDisplayOrder: [PopupModule] = [.cpu, .gpu, .memory, .disk, .network, .power, .sensors]

    weak var controller: SettingsWindowController?
    var settings = UserSettings.factory
    nonisolated(unsafe) var metricPickerPopover: NSPopover?
    var showsDiagnostics = false, showsOTLPGuide = false
    var catalogSearch: [PopupModule: String] = [:], showAllCatalogs: Set<PopupModule> = []
    var edgeDemoBeat: EdgeDemoBeat = .hover, loginItemError: (status: LoginItemStatus, message: String)?
    var otlpGuideCommand = "", liveUpdater: (() -> Void)?
    var currentEventType: () -> NSEvent.EventType? = { NSApp?.currentEvent?.type }
    weak var dockMetricPopup: NSPopUpButton?, dockSecondaryMetricPopup: NSPopUpButton?
    let observers = ObserverBag()

    private let stack = FlippedStackView.vertical()
    enum HeaderContent { case plain, title, wide }
    private var headerContent: HeaderContent = .plain, structure: [String] = []
    private var controlActions: [ObjectIdentifier: (NSControl) -> Void] = [:], controlSyncers: [() -> Void] = []

    var currentSnapshot: AppSnapshot { controller?.snapshot ?? .empty }
    var currentConfiguration: Configuration { controller?.currentConfiguration ?? Configuration(layouts: []) }
    var isDraggingChecklist: Bool { firstDescendant { ($0 as? DraggableListRow)?.isDragging == true } != nil }
    var contentHeight: CGFloat {
        layoutSubtreeIfNeeded()
        return ceil(stack.frame.maxY + 20)
    }

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        stack.pinEdges(to: self, top: 44, leading: 20, bottom: nil, trailing: 20)
    }
    deinit {
        guard let popover = metricPickerPopover else { return }
        runOnMain {
            popover.animates = false
            popover.close()
        }
    }

    func closeMetricPickerPopover() {
        guard let popover = metricPickerPopover else { return }
        (metricPickerPopover, popover.animates) = (nil, false)
        popover.close()
    }
    override var userInterfaceLayoutDirection: NSUserInterfaceLayoutDirection {
        didSet { if userInterfaceLayoutDirection != oldValue { controlSyncers.forEach { $0() } } }
    }
    override func draw(_ dirtyRect: NSRect) { Schematic.fillRect(bounds, color: DS.Color.settingsWindowBackground) }

    func show() {
        loginItemError = nil
        if let controller { settings = controller.settings }
        rebuild()
    }
    @discardableResult
    func refresh() -> Bool {
        if let controller { settings = controller.settings }
        guard structureToken() != structure else {
            controlSyncers.forEach { $0() }
            liveUpdater?()
            return false
        }
        rebuild()
        return true
    }
    func bindLiveUpdater(_ sync: @escaping () -> Void) {
        sync()
        liveUpdater = sync
    }

    private func rebuild() {
        observers.removeAll()
        closeMetricPickerPopover()
        (liveUpdater, otlpGuideCommand, headerContent, controlActions, controlSyncers) = (nil, "", .plain, [:], [])
        stack.clearArrangedSubviews()
        // Removing an active field editor (e.g. catalog search) can fire its action re-entrantly.
        if !stack.arrangedSubviews.isEmpty { stack.clearArrangedSubviews() }
        switch controller?.selectedPage ?? .overview {
        case .overview: buildOverview()
        case .menuBar: buildMenuBar()
        case .popup: buildPopup()
        case .edgeStrip: buildEdgeStrip()
        case .dock: buildDock()
        case .modules: if let openModule = controller?.openModule { buildModuleDetail(openModule) } else { buildModules() }
        case .diagnostics: buildDiagnostics()
        case .general: buildGeneral()
        }
        structure = structureToken()
    }

    private func structureToken() -> [String] {
        let page = controller?.selectedPage ?? .overview
        return switch page {
        case .overview, .dock: []
        case .general: [controller?.loginItemService.status == .requiresApproval ? "login:approval" : "login:normal"]
        case .menuBar, .edgeStrip: surfaceLayout(page == .menuBar ? .menuBar : .edgeStrip).cards.map(\.id.uuidString)
        case .popup: surfaceLayout(.popup).cards.map { "\($0.id.uuidString)|\(String(describing: $0.title))" }
        case .modules: (controller?.openModule).map(moduleDetailStructureRows) ?? []
        case .diagnostics: diagnosticsStructureRows()
        }
    }

    func control(_ control: NSControl, textView: NSTextView, doCommandBy commandSelector: Selector) -> Bool {
        window?.handleTabCommand(commandSelector) ?? false
    }

    // MARK: - Closure action dispatch

    func bindAction(_ control: NSControl, key: String? = nil, handler: @escaping (NSControl) -> Void) {
        if let key { control.tag = StableUIHash.tag(for: key) }
        (control.target, control.action) = (self, #selector(dispatchControlAction(_:)))
        controlActions[ObjectIdentifier(control)] = handler
    }
    @objc private func dispatchControlAction(_ sender: NSControl) { controlActions[ObjectIdentifier(sender)]?(sender) }
    func menuItem(title: String, checked: Bool = false, run: @escaping () -> Void) -> NSMenuItem {
        let item = NSMenuItem(title: title, action: #selector(invokeMenuAction(_:)), keyEquivalent: "")
        (item.target, item.state, item.representedObject) = (self, checked ? .on : .off, run)
        return item
    }
    @objc private func invokeMenuAction(_ sender: NSMenuItem) { (sender.representedObject as? () -> Void)?() }

    // MARK: - Layout primitives

    func addSectionView(_ view: NSView, fullWidth: Bool = true, spacingAfter: CGFloat = 0, header: HeaderContent? = nil) {
        view.translatesAutoresizingMaskIntoConstraints = false
        stack.addArrangedSubview(view)
        if fullWidth { view.widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true }
        if spacingAfter > 0 { stack.setCustomSpacing(spacingAfter, after: view) }
        if let header { headerContent = header }
    }

    func addTitle(_ key: LocalizationKey, trailing: NSView? = nil) {
        let title = makeSettingsLabel(L10n.shared.text(key), font: DS.Font.settingsPageTitle, compressible: true)
        let row: NSView = trailing.map { makeSettingsStack([title, makeSettingsSpacer(), $0]) } ?? title
        row.pin(height: 26)
        addSectionView(row, spacingAfter: 16, header: .title)
    }
    func addGroup(_ key: LocalizationKey, gap: CGFloat? = nil) {
        if let previous = stack.arrangedSubviews.last, headerContent != .title {
            stack.setCustomSpacing(headerContent == .wide ? 8 : (gap ?? (16 + DS.Metrics.settingsGroupGap)), after: previous)
        }
        let label = makeSettingsLabel(L10n.shared.text(key), font: DS.Font.cardTitle, color: DS.Color.secondaryLabel)
        label.pin(height: 16)
        addSectionView(label, spacingAfter: 8, header: .plain)
    }
    func addSection(_ key: LocalizationKey, gap: CGFloat? = nil, rows: [NSView], note: LocalizationKey? = nil) {
        addGroup(key, gap: gap)
        addPlate(rows)
        if let note { addNote(note) }
    }
    func addPlate(_ rows: [NSView]) {
        guard !rows.isEmpty else { return }
        if let previous = stack.arrangedSubviews.last, previous is GroupPlateView {
            stack.setCustomSpacing(12, after: previous)
        }
        addSectionView(GroupPlateView(rows: rows), header: .plain)
    }
    func addWide(_ view: NSView, height: CGFloat? = nil) {
        if let height { view.pin(height: height) }
        addSectionView(view, header: .wide)
    }
    func addNote(_ key: LocalizationKey) { addNote(text: L10n.shared.text(key)) }
    @discardableResult func addNote(text: String) -> NSTextField {
        addInsetLabel(makeSettingsLabel(text, font: DS.Font.note, color: DS.Color.secondaryLabel, wrapping: true, lines: 0, compressible: true), top: 8, bottom: 2)
    }
    @discardableResult func addInsetLabel(_ label: NSTextField, top: CGFloat, bottom: CGFloat = 0) -> NSTextField {
        let container = NSView(), inset = DS.Metrics.settingsRowLabelInset
        label.pinEdges(to: container, top: top, leading: inset, bottom: bottom, trailing: inset)
        addSectionView(container)
        return label
    }
    func chevronButton(_ title: String, key: String, controlSize: NSControl.ControlSize = .regular,
                       symbol: @escaping (SettingsPageView) -> String, onTap: @escaping (SettingsPageView) -> Void) -> NSButton {
        let button = makeSymbolButton(title, symbol: symbol(self), controlSize: controlSize)
        bindAction(button, key: key) { [weak self] _ in if let self { onTap(self) } }
        syncControl(button) { $1.image = .sfSymbol(symbol($0)) }
        return button
    }
    func disclosurePlate(_ key: LocalizationKey, toggling path: ReferenceWritableKeyPath<SettingsPageView, Bool>, on page: SettingsWindowController.Page) {
        let title = L10n.shared.text(key)
        let button = chevronButton(title, key: key.rawValue, symbol: { disclosureChevronSymbol(expanded: $0[keyPath: path], isRTL: $0.isRTL) }) {
            $0[keyPath: path].toggle()
            $0.controller?.select(page)
        }
        (button.bezelStyle, button.imageScaling, button.attributedTitle) = (.inline, .scaleProportionallyDown, NSAttributedString(string: title, attributes: [.font: DS.Font.cardTitle, .foregroundColor: DS.Color.label]))
        addPlate([makeInsetRow(button, trailing: nil)])
    }

    // MARK: - Control row builders

    func infoRow(_ key: LocalizationKey, detail: String? = nil, control: NSView? = nil, controlWidth: CGFloat? = nil, wrapsDetail: Bool = false) -> SettingsRowView {
        SettingsRowView(title: L10n.shared.text(key), detail: detail, control: control, controlWidth: controlWidth, wrapsDetail: wrapsDetail)
    }
    func syncControl<C: NSControl>(_ control: C?, _ apply: @escaping (SettingsPageView, C) -> Void) {
        if let control { controlSyncers.append { [weak self, weak control] in if let self, let control { apply(self, control) } } }
    }
    func boundSwitch(label: String, key: String, isOn: Bool? = nil, controlSize: NSControl.ControlSize = .small,
                     read: ((SettingsPageView) -> Bool)? = nil, onChange: @escaping (SettingsPageView, Bool) -> Void) -> NSSwitch {
        let toggle = makeSettingsSwitch(label: label, isOn: isOn ?? read?(self) ?? false, controlSize: controlSize)
        bindAction(toggle, key: key) { [weak self] in if let self, let sw = $0 as? NSSwitch { onChange(self, sw.state == .on) } }
        if let read {
            syncControl(toggle) { page, control in
                let target: NSControl.StateValue = read(page) ? .on : .off
                if control.state != target { control.state = target }
            }
        }
        return toggle
    }
    func addSurfaceTitle(_ key: LocalizationKey, enabled path: WritableKeyPath<UserSettings, Bool>) {
        let name = L10n.shared.text("settings.display")
        let toggle = boundSwitch(label: name, key: "header.settings.display", controlSize: .regular, read: { $0.settings[keyPath: path] }) { page, on in page.commit { $0[keyPath: path] = on } }
        addTitle(key, trailing: makeSettingsStack([makeSettingsLabel(name, color: DS.Color.secondaryLabel), toggle]))
    }
    func switchRow(_ title: String, key: String? = nil, detail: String? = nil,
                   read: @escaping (SettingsPageView) -> Bool, write: @escaping (SettingsPageView, Bool) -> Void) -> SettingsRowView {
        SettingsRowView(title: title, detail: detail, control: boundSwitch(label: title, key: key ?? title, read: read, onChange: write))
    }
    func settingSwitch(_ key: LocalizationKey, _ path: WritableKeyPath<UserSettings, Bool>, detail: String? = nil) -> SettingsRowView {
        switchRow(L10n.shared.text(key), key: key.rawValue, detail: detail, read: { $0.settings[keyPath: path] }) { page, on in page.commit { $0[keyPath: path] = on } }
    }

    enum ChoiceControl { case popup(disabled: [Int] = []), segmented(width: CGFloat? = nil) }

    func choiceRow<T: Equatable>(
        _ key: LocalizationKey, choices: [T], style: ChoiceControl = .popup(), label: (T) -> String,
        read: @escaping (SettingsPageView) -> T, write: @escaping (SettingsPageView, T) -> Void
    ) -> SettingsRowView {
        let title = L10n.shared.text(key), labels = choices.map(label), initial = choices.firstIndex(of: read(self)) ?? 0
        let control: NSControl, width: CGFloat?
        switch style {
        case .popup(let disabled): (control, width) = (makeSettingsPopup(label: title, values: labels, selected: initial, disabled: disabled), 160)
        case .segmented(let customWidth):
            let seg = NSSegmentedControl(labels: labels, trackingMode: .selectOne, target: nil, action: nil)
            (seg.segmentStyle, seg.selectedSegment) = (.rounded, initial)
            seg.setAccessibilityLabel(title)
            (control, width) = (seg, customWidth)
        }
        bindAction(control, key: key.rawValue) { [weak self] sender in
            let index = (sender as? NSPopUpButton)?.indexOfSelectedItem ?? (sender as? NSSegmentedControl)?.selectedSegment ?? -1
            if let self, choices.indices.contains(index) { write(self, choices[index]) }
        }
        syncControl(control) { page, control in
            guard let index = choices.firstIndex(of: read(page)) else { return }
            if let popup = control as? NSPopUpButton, popup.indexOfSelectedItem != index { popup.selectItem(at: index) }
            else if let seg = control as? NSSegmentedControl, seg.selectedSegment != index { seg.selectedSegment = index }
        }
        return SettingsRowView(title: title, control: control, controlWidth: width)
    }
    func dynamicPopupRow(_ key: LocalizationKey, onSelect: @escaping (SettingsPageView, Int) -> Void) -> (row: SettingsRowView, popup: NSPopUpButton) {
        let title = L10n.shared.text(key), popup = makeSettingsPopup(label: title)
        bindAction(popup, key: key.rawValue) { [weak self] in if let self, let p = $0 as? NSPopUpButton { onSelect(self, p.indexOfSelectedItem) } }
        return (SettingsRowView(title: title, control: popup, controlWidth: 160), popup)
    }
    func settingChoice<T: Equatable>(_ key: LocalizationKey, _ path: WritableKeyPath<UserSettings, T>, choices: [T],
                                     style: ChoiceControl = .popup(), label: (T) -> String, after: ((T) -> Void)? = nil) -> SettingsRowView {
        choiceRow(key, choices: choices, style: style, label: label, read: { $0.settings[keyPath: path] }) { page, chosen in
            page.commit { $0[keyPath: path] = chosen }
            after?(chosen)
        }
    }
    func settingChoice<T: CaseIterable & Equatable & PrefixedTitleKey>(_ key: LocalizationKey, _ path: WritableKeyPath<UserSettings, T>,
                                                                       style: ChoiceControl = .popup(), after: ((T) -> Void)? = nil) -> SettingsRowView {
        settingChoice(key, path, choices: Array(T.allCases), style: style, label: { L10n.shared.text($0.titleKey) }, after: after)
    }
    func settingChoice<T: CaseIterable & Equatable & PrefixedTitleKey>(_ key: LocalizationKey, _ path: WritableKeyPath<UserSettings, T?>, default fallback: T,
                                                                       clearsOnDefault: Bool = true, extra: ((inout UserSettings, T) -> Void)? = nil) -> SettingsRowView {
        choiceRow(key, choices: Array(T.allCases), label: { L10n.shared.text($0.titleKey) }, read: { $0.settings[keyPath: path] ?? fallback }) { page, chosen in
            page.commit {
                $0[keyPath: path] = (clearsOnDefault && chosen == fallback) ? nil : chosen
                extra?(&$0, chosen)
            }
        }
    }
    func actionButton(_ key: LocalizationKey, id: String? = nil, onTap: @escaping () -> Void) -> NSButton {
        let title = L10n.shared.text(key), button = NSButton(title: title, target: nil, action: nil)
        (button.bezelStyle, button.controlSize, button.font, button.contentTintColor) = (.rounded, .small, DS.Font.listRow, DS.Color.controlAccent)
        button.setAccessibilityLabel(title)
        bindAction(button, key: id ?? key.rawValue) { _ in onTap() }
        return button
    }

    // MARK: - Surface & catalog helpers

    func cardTitle(_ card: Card) -> String { currentSnapshot.resolvedTitle(explicit: card.primaryChart?.title ?? card.title, ref: card.primaryChart?.metrics.first) }
    func surfaceLayout(_ surface: SurfaceKind) -> SurfaceLayout { currentConfiguration.layout(for: surface) ?? SurfaceLayout(surface: surface) }
    func updateLayout(_ layout: SurfaceLayout) { controller?.applyLayout(layout) }
    func commit(_ mutate: (inout UserSettings) -> Void, persist: Bool = true) {
        mutate(&settings)
        if persist { controller?.applySettings(settings) }
        else { controller?.previewSettings(settings) }
    }
    static func shouldPersistSliderChange(eventType: NSEvent.EventType?) -> Bool {
        eventType != .leftMouseDown && eventType != .leftMouseDragged
    }
    func scanSeriesCatalog(matching predicate: (MetricName) -> Bool, idAttribute: String,
                           titleFor: (ChartSeries, String) -> String = { _, id in id }) -> [(id: String, title: String)] {
        var seen = Set<String>()
        return currentSnapshot.series.compactMap { series in
            guard series.key.metric.source == "local", predicate(series.key.metric.name),
                  let id = series.key.attributes[idAttribute], seen.insert(id).inserted else { return nil }
            return (id, titleFor(series, id))
        }
    }
    func scanDiskVolumes(matching predicate: (MetricName) -> Bool) -> [(id: String, title: String)] { scanSeriesCatalog(matching: predicate, idAttribute: "mount") { $0.key.attributes["volume"] ?? $1 } }

    func sensorCatalog(liveOnly: Bool) -> [(id: String, title: String)] {
        let table = SensorNameTable.entries(forModel: Sysctl.modelIdentifier())
        if !liveOnly, let table { return table.map { ($0.key, $0.name) } }
        let lookup = Dictionary((table ?? []).enumerated().map { ($1.key, (order: $0, name: $1.name)) }, uniquingKeysWith: { _, latest in latest })
        let live = scanSeriesCatalog(matching: { $0 == BuiltinMetrics.temperature.name }, idAttribute: "sensor") { lookup[$1]?.name ?? $1 }
        return liveOnly ? live.sorted {
            let (lo, ro) = (lookup[$0.id]?.order ?? .max, lookup[$1.id]?.order ?? .max)
            return lo != ro ? lo < ro : $0.title.localizedStandardCompare($1.title) == .orderedAscending
        } : live
    }

    /// Shared Content section for reorderable surface slots + "+ Add metric…" footer.
    @discardableResult
    func addSlotListSection(surface: SurfaceKind, chart: ChartKind, cards: [Card], row: (Card) -> SurfaceSlotRow) -> [SurfaceSlotRow] {
        let rows = cards.map { card -> SurfaceSlotRow in
            let view = row(card)
            view.onDrag = { dragged, y in GroupPlateView.enclosing(dragged).map { $0.moveRow(dragged, toY: y, limit: $0.orderedRows.count { $0 is SurfaceSlotRow }) } }
            view.onDrop = { [weak self, weak view] in
                guard let self, let view, let plate = GroupPlateView.enclosing(view) else { return }
                let ids = plate.orderedRows.compactMap { ($0 as? SurfaceSlotRow)?.slotID }, layout = self.surfaceLayout(surface)
                if ids != layout.cards.map(\.id), let reordered = layout.reordered(by: ids) { self.updateLayout(reordered) }
            }
            return view
        }
        let add = makeSymbolButton(L10n.shared.text("settings.menubar.add"), symbol: "plus", tint: DS.Color.controlAccent)
        add.alignment = .left
        bindAction(add, key: "settings.menubar.add") { [weak self] in if let button = $0 as? NSButton { self?.presentMetricMenu(from: button, surface: surface, chart: chart) } }
        addSection("settings.group.content", rows: rows + [makeInsetRow(add, trailing: nil)])
        return rows
    }
    func removeSlot(id: UUID, on surface: SurfaceKind) {
        let layout = surfaceLayout(surface)
        if let index = layout.cards.firstIndex(where: { $0.id == id }), surface != .menuBar || layout.cards.count > 1 { updateLayout(layout.removingCard(at: index)) }
    }

    // MARK: - General

    func buildGeneral() {
        addTitle("settings.page.general")
        addGroup("settings.group.appearance")
        let preview = ThemePreviewCard()
        addWide(preview, height: DS.Metrics.settingsThemePreviewHeight)
        addPlate([settingChoice("settings.appearanceMode", \.appearance, style: .segmented(width: 200)), settingChoice("settings.chartStyle", \.chartStyle, style: .segmented(width: 260))])
        addSection("settings.group.theme", rows: ColorTheme.allCases.map { theme in
            SettingsRowButton.themeRow(title: L10n.shared.text(theme.titleKey), detail: L10n.shared.text(theme.descriptionKey),
                                       theme: theme, selected: settings.theme == theme) { [weak self] picked in self?.commit { $0.theme = picked } }
        })
        addSection("settings.group.units", rows: [settingChoice("settings.units.temperature", \.temperatureUnit), settingChoice("settings.units.space", \.spaceUnit), settingChoice("settings.units.bandwidth", \.bandwidthFormat)], note: "settings.units.note")

        let loginSwitch = boundSwitch(label: L10n.shared.text("settings.row.launchAtLogin"), key: "settings.row.launchAtLogin",
                                      read: { $0.controller?.loginItemService.isEnabled == true }) { $0.toggleLaunchAtLogin($1) }
        let loginControl: NSView = controller?.loginItemService.status == .requiresApproval
            ? makeSettingsStack([actionButton("settings.row.launchAtLogin.openSettings", id: "general.loginItems") { [weak self] in self?.controller?.loginItemService.openSystemSettingsLoginItems() }, loginSwitch])
            : loginSwitch
        let loginRow = infoRow("settings.row.launchAtLogin", detail: "", control: loginControl, wrapsDetail: true)
        addSection("settings.group.general", rows: [settingChoice("settings.language", \.language), settingChoice("settings.sample", \.sampleInterval), settingSwitch("settings.row.pause", \.collectionPaused), loginRow])

        let configurationRow = infoRow("settings.configuration.title", detail: "", control: makeSettingsStack([
            actionButton("settings.configuration.export", id: "general.export") { [weak self] in
                self?.runBackupPanel(open: false, failedKey: "settings.configuration.exportFailed") { url in
                    guard let self else { return }
                    try ConfigurationBackup(settings: self.settings, configuration: self.currentConfiguration).write(to: url)
                    self.controller?.setBackupStatus("settings.configuration.exported")
                }
            },
            actionButton("settings.configuration.import", id: "general.import") { [weak self] in
                self?.runBackupPanel(open: true, failedKey: "settings.configuration.importFailed") { try self?.importConfiguration(from: $0) }
            },
            actionButton("settings.configuration.reset", id: "general.reset") { [weak self] in
                guard let self else { return }
                self.confirmDestructiveAction(DestructiveConfirmation(
                    title: L10n.shared.text("settings.configuration.reset.confirmTitle"),
                    message: L10n.shared.text("settings.configuration.reset.confirmMessage"),
                    confirmTitle: L10n.shared.text("settings.configuration.reset.confirmAction"),
                    cancelTitle: L10n.shared.text("settings.confirm.cancel")
                )) { [weak self] in
                    self?.applyConfiguration(.factory, .factory, status: "settings.configuration.resetDone") { $0.onAction?(.resetConfiguration) }
                }
            },
        ]), wrapsDetail: true)
        addSection("settings.group.configuration", rows: [configurationRow])
        let info = Bundle.main.infoDictionary, version = info?["CFBundleShortVersionString"] as? String, build = info?["CFBundleVersion"] as? String
        addSection("settings.group.about", rows: [
            infoRow("settings.row.version", detail: version.map { v in build.map { "\(v) (\($0))" } ?? v } ?? MetricFormatter.missing),
            infoRow("settings.row.quit", control: actionButton("settings.row.quit", id: "general.quit") { NSApp.terminate(nil) }),
        ])
        bindLiveUpdater { [weak self] in
            guard let self else { return }
            preview.needsDisplay = true
            loginRow.setDetail(self.loginItemDetail())
            configurationRow.setDetail(L10n.shared.text(self.controller?.backupStatus ?? "settings.configuration.note"))
        }
    }

    private func toggleLaunchAtLogin(_ on: Bool) {
        guard let controller else { return }
        let service = controller.loginItemService
        do {
            try service.setEnabled(on)
            loginItemError = nil
        } catch {
            let reason = error.localizedDescription.trimmingCharacters(in: .whitespacesAndNewlines)
            loginItemError = (on && service.status == .requiresApproval) ? nil
                : (service.status, L10n.shared.text("settings.row.launchAtLogin.failed", reason.isEmpty ? String(describing: error) : reason))
        }
        controller.refreshInPlace()
    }
    private func loginItemDetail() -> String {
        let status = controller?.loginItemService.status ?? .notRegistered
        if let recorded = loginItemError, recorded.status == status { return recorded.message }
        loginItemError = nil
        return L10n.shared.text(status == .requiresApproval ? "settings.row.launchAtLogin.requiresApproval" : "settings.row.launchAtLogin.note")
    }
    /// Reads and validates the whole file before applying anything: a corrupt backup leaves disk untouched.
    func importConfiguration(from url: URL) throws {
        let backup = try ConfigurationBackup.decoded(contentsOf: url)
        applyConfiguration(backup.settings, backup.configuration, status: "settings.configuration.imported") { $0.onAction?(.applyBackup(backup)) }
    }
    private func runBackupPanel(open: Bool, failedKey: LocalizationKey, perform: (URL) throws -> Void) {
        let panel: NSSavePanel = open ? NSOpenPanel() : NSSavePanel()
        if let openPanel = panel as? NSOpenPanel { (openPanel.canChooseFiles, openPanel.canChooseDirectories, openPanel.allowsMultipleSelection) = (true, false, false) }
        else { (panel.nameFieldStringValue, panel.canCreateDirectories) = ("Stat3 Configuration.json", true) }
        guard panel.runModal() == .OK, let url = panel.url else { return }
        do { try perform(url) } catch { controller?.setBackupStatus(failedKey) }
    }
    private func applyConfiguration(_ newSettings: UserSettings, _ newConfiguration: Configuration,
                                    status: LocalizationKey, persist: (SettingsWindowController) -> Void) {
        guard let controller else { return }
        var pinned = newSettings
        (pinned.settingsPage, controller.currentConfiguration) = (controller.selectedPage.rawValue, newConfiguration)
        persist(controller)
        controller.applySettings(pinned)
        controller.setBackupStatus(status)
    }

    func confirmDestructiveAction(_ confirmation: DestructiveConfirmation, perform: @escaping @MainActor () -> Void) {
        let finish: @MainActor (Bool) -> Void = { confirmed in if confirmed { perform() } }
        if let hook = controller?.confirmDestructiveAction {
            return hook(confirmation, window ?? controller?.window, finish)
        }
        if WindowPresentation.isTestHost { return finish(true) }
        Self.presentConfirmationSheet(confirmation, on: window ?? controller?.window, completion: finish)
    }

    static func makeConfirmationSheet(_ confirmation: DestructiveConfirmation, onFinish: @escaping @MainActor (Bool) -> Void) -> NSPanel {
        ConfirmationSheetPanel(confirmation: confirmation, onFinish: onFinish)
    }

    private static func presentConfirmationSheet(_ confirmation: DestructiveConfirmation, on hostWindow: NSWindow?, completion: @escaping @MainActor (Bool) -> Void) {
        var resolved = false
        weak var sheetRef: NSPanel?
        let sheet = makeConfirmationSheet(confirmation) { [weak hostWindow] confirmed in
            guard !resolved else { return }
            resolved = true
            let response: NSApplication.ModalResponse = confirmed ? .OK : .cancel
            if let hostWindow, hostWindow.isVisible, let sheet = sheetRef {
                hostWindow.endSheet(sheet, returnCode: response)
            } else {
                sheetRef?.orderOut(nil)
                NSApp.stopModal(withCode: response)
            }
        }
        sheetRef = sheet
        if let hostWindow, hostWindow.isVisible {
            hostWindow.beginSheet(sheet) { response in
                MainActor.assumeIsolated { completion(response == .OK) }
            }
        } else {
            let response = NSApp.runModal(for: sheet)
            sheet.orderOut(nil)
            completion(response == .OK)
        }
    }
}

@MainActor
private final class ConfirmationSheetPanel: NSPanel {
    private let onFinish: @MainActor (Bool) -> Void

    init(confirmation: DestructiveConfirmation, onFinish: @escaping @MainActor (Bool) -> Void) {
        self.onFinish = onFinish
        super.init(contentRect: NSRect(x: 0, y: 0, width: 340, height: 152), styleMask: [.titled], backing: .buffered, defer: false)
        (isReleasedWhenClosed, backgroundColor) = (false, DS.Color.settingsWindowBackground)

        let title = makeSettingsLabel(confirmation.title, font: DS.Font.settingsGroup, wrapping: true, lines: 0)
        let message = makeSettingsLabel(confirmation.message, font: DS.Font.body, color: DS.Color.secondaryLabel, wrapping: true, lines: 0)
        let cancel = NSButton(title: confirmation.cancelTitle, target: self, action: #selector(cancelPressed))
        let confirm = NSButton(title: confirmation.confirmTitle, target: self, action: #selector(confirmPressed))
        (cancel.bezelStyle, cancel.keyEquivalent, confirm.bezelStyle, confirm.hasDestructiveAction) = (.rounded, "\u{1b}", .rounded, true)
        cancel.setAccessibilityIdentifier("settings.confirm.cancel")
        confirm.setAccessibilityIdentifier("settings.confirm.destructive")

        let buttons = makeSettingsStack([makeSettingsSpacer(), cancel, confirm], spacing: 8)
        let body = FlippedStackView.vertical(views: [title, message, buttons], spacing: 10)
        body.setCustomSpacing(16, after: message)
        let container = FlippedLeafView(frame: NSRect(x: 0, y: 0, width: 340, height: 152))
        body.pinEdges(to: container, top: 18, leading: 20, bottom: 18, trailing: 20)
        NSLayoutConstraint.activate([title, message, buttons].map { $0.widthAnchor.constraint(equalTo: body.widthAnchor) })
        contentView = container
        container.layoutSubtreeIfNeeded()
        setContentSize(NSSize(width: 340, height: max(136, ceil(container.fittingSize.height))))
    }

    @objc private func cancelPressed() { onFinish(false) }
    @objc private func confirmPressed() { onFinish(true) }
}
