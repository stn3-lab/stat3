import AppKit
import Stat3Charts
import Stat3Model
import Stat3Sources
import Stat3Store

extension SettingsPageView {
    // MARK: modules

    private typealias CatalogBinding = (title: LocalizationKey, order: WritableKeyPath<ModulePanelSettings, [String]>, hidden: WritableKeyPath<ModulePanelSettings, Set<String>>)

    /// Process-row count choices (`0` = hide the process card).
    static let processRowChoices = [0, 3, 5, 8, 10, 15, 20]
    static func moduleTitleKey(_ module: PopupModule) -> LocalizationKey { moduleMeta(module).title }

    func buildModules() {
        addTitle("settings.page.modules")
        addSection("settings.modules.localGroup", rows: Self.moduleDisplayOrder.map { module in
            let meta = Self.moduleMeta(module)
            return SettingsRowButton.navigationRow(title: L10n.shared.text(meta.title), symbol: meta.symbol) { [weak self] in self?.controller?.selectModule(module) }
        })
    }

    private static func moduleMeta(_ module: PopupModule) -> (title: LocalizationKey, symbol: String) {
        switch module {
        case .cpu: ("metric.cpu.title", "cpu")
        case .gpu: ("module.gpu.title", "square.stack.3d.up")
        case .memory: ("metric.memory.title", "memorychip")
        case .disk: ("metric.disk.title", "internaldrive")
        case .network: ("metric.network.io.title", "network")
        case .power: ("module.power.title", "bolt.fill")
        case .sensors: ("module.sensors.title", "thermometer")
        }
    }

    private static func catalogBinding(for module: PopupModule) -> CatalogBinding? {
        switch module {
        case .disk: ("settings.modules.volumes", \.volumeOrder, \.hiddenVolumes)
        case .network: ("settings.modules.interfaces", \.interfaceOrder, \.hiddenInterfaces)
        case .sensors: ("settings.modules.sensors", \.sensorOrder, \.hiddenSensors)
        default: nil
        }
    }

    func buildModuleDetail(_ module: PopupModule) {
        let snapshot = currentSnapshot, historyPolicy = controller?.historyPolicy ?? RetentionPolicy()
        let titleKey = Self.moduleTitleKey(module), backTitle = L10n.shared.text("settings.modules.back")
        let back = chevronButton(backTitle, key: "settings.modules.back", controlSize: .small, symbol: { disclosureChevronSymbol(isRTL: !$0.isRTL) }) {
            $0.controller?.selectModule(nil)
        }
        back.setAccessibilityLabel("\(backTitle) \(L10n.shared.text(titleKey))")
        addSectionView(back, fullWidth: false, spacingAfter: 8)
        addTitle(titleKey)

        let panel = settings[panel: module], sensorModel = Sysctl.modelIdentifier()
        let catalog = PanelCatalog.rows(for: module, sensorModel: sensorModel), windows = HistoryWindow.allCases
        func countPopup(_ key: LocalizationKey, _ path: WritableKeyPath<UserSettings, Int>, choices: [Int], zeroKey: LocalizationKey) -> SettingsRowView {
            settingChoice(key, path, choices: choices) { $0 == 0 ? L10n.shared.text(zeroKey) : L10n.shared.text("settings.modules.rowsFormat", count: $0) }
        }
        var menuRows: [NSView] = [
            settingChoice("settings.modules.duration", \.[panel: module].historyWindow, choices: windows,
                          style: .popup(disabled: windows.indices.filter { !windows[$0].isAvailable(historyPolicy) })) { w in
                let title = L10n.shared.text(w.titleKey)
                return w.isAvailable(historyPolicy) ? title : L10n.shared.text("history.window.unavailableTitle", title, L10n.shared.text("history.window.unavailable"))
            },
        ]
        if catalog.contains(where: { $0.id.hasSuffix(".processes") }) {
            menuRows.append(countPopup("settings.modules.processRows", \.[panel: module].processCount, choices: Self.processRowChoices, zeroKey: "settings.modules.rowsHidden"))
        }
        if module == .cpu || module == .memory {
            let fallback = ProcessFormat.default(for: module)
            menuRows.append(choiceRow("settings.modules.processFormat", choices: ProcessFormat.choices(for: module), label: processFormatTitle,
                                      read: { $0.settings[panel: module].processFormat ?? fallback }) { page, chosen in
                page.updatePanel(for: module) { $0.processFormat = chosen == fallback ? nil : chosen }
            })
        }
        switch module {
        case .cpu: menuRows.append(settingSwitch("settings.row.combineProcesses", \.combineProcesses))
        case .network:
            menuRows += [
                settingChoice("settings.modules.bandwidthFormat", \.bandwidthFormat),
                settingChoice("settings.modules.bandwidthMode", \.[panel: .network].bandwidthMode, default: .combined),
                settingChoice("settings.modules.graphType", \.[panel: .network].networkGraph, default: .centered),
            ]
        case .sensors:
            menuRows.append(settingChoice("settings.modules.sensorDisplay", \.[panel: .sensors].sensorsDisplayMode,
                                          default: .grouped, clearsOnDefault: false))
            if panel.effectiveSensorsDisplayMode == .all {
                menuRows.append(countPopup("settings.modules.temperatureRows", \.[panel: .sensors].temperatureRows,
                                           choices: ModulePanelSettings.temperatureRowChoices, zeroKey: "settings.modules.rowsAll"))
            }
            menuRows.append(settingSwitch("settings.row.monitorFrequency", \.monitorFrequency))
        case .disk:
            menuRows += [
                settingChoice("settings.modules.processSort", \.[panel: .disk].diskSort, default: .automatic),
                settingChoice("settings.modules.activityGraph", \.[panel: .disk].diskActivityGraph, default: .centered),
                settingChoice("settings.modules.activityPlacement", \.[panel: .disk].diskActivityPlacement, default: .combined) {
                    // Rewriting rowOrder on placement change keeps the layout predictable; a later drag still wins.
                    $0[panel: .disk].rowOrder = PanelCatalog.diskOrder(placement: $1)
                },
                settingChoice("settings.modules.purgeable", \.[panel: .disk].showPurgeable, choices: [true, false]) {
                    L10n.shared.text($0 ? "settings.modules.show" : "settings.modules.hide")
                },
            ]
        case .gpu, .memory, .power: break
        }
        addSection("settings.modules.menuGroup", rows: menuRows)

        if module == .sensors, !snapshot.fanIndices.isEmpty {
            let fans = snapshot.fanIndices
            addSection("settings.group.fans", gap: DS.Metrics.settingsGroupGap, rows: fans.map { index in
                let label = L10n.shared.text(PanelCatalog.fanTitle(index: index, in: fans))
                return switchRow(label, key: "fan.\(index)", read: { !$0.settings.panelSettings(for: .sensors).hiddenFans.contains(index) }) { page, on in
                    page.updatePanel(for: .sensors) { Self.setMembership([index], included: !on, in: &$0.hiddenFans) }
                }
            })
        }

        let orderedRows = PanelCatalog.orderedRows(for: module, order: panel.rowOrder, sensorModel: sensorModel)
        let visibleRowCount = orderedRows.count { !panel.hiddenRows.contains($0.id) }
        let list = PanelRowListView(
            items: orderedRows.map { row in
                let isVisible = !panel.hiddenRows.contains(row.id)
                let coupling: String? = switch (module, row.id) {
                case (.network, "network.publicIP") where !panel.showsPublicIP: L10n.shared.text("settings.modules.hint.publicIP")
                case (.sensors, "sensors.frequency") where !settings.monitorFrequency: L10n.shared.text("settings.modules.hint.frequency")
                case (.sensors, "sensors.fans") where !snapshot.fanIndices.isEmpty && snapshot.fanIndices.allSatisfy(panel.hiddenFans.contains): L10n.shared.text("settings.modules.hint.fans")
                default: nil
                }
                return PanelRowListView.Item(id: row.id, title: L10n.shared.text(row.title), isOn: isVisible, isEnabled: coupling == nil && !(isVisible && visibleRowCount <= 1), hint: coupling)
            },
            onReorder: { [weak self] ids in self?.updatePanel(for: module) { $0.rowOrder = ids == catalog.map(\.id) ? [] : ids } }
        )
        list.onToggle = { [weak self, weak list] id, isOn in
            guard let self else { return }
            let hidden = self.settings.panelSettings(for: module).hiddenRows, visible = catalog.filter { !hidden.contains($0.id) }
            if !isOn, visible.count <= 1, visible.contains(where: { $0.id == id }) {
                if let box = list?.firstDescendant(where: { ($0 as? NSButton)?.identifier?.rawValue == id }) as? NSButton { (box.state, box.isEnabled) = (.on, false) }
                return
            }
            self.updatePanel(for: module) { Self.setMembership([id], included: !isOn, in: &$0.hiddenRows) }
        }
        addSection("settings.modules.panelRows", gap: DS.Metrics.settingsGroupGap, rows: [list])

        if let binding = Self.catalogBinding(for: module) { addCatalogFilter(binding, module: module, panel: panel) }
        if module == .network {
            addSection("settings.modules.publicIP", gap: DS.Metrics.settingsGroupGap, rows: [settingSwitch("settings.modules.publicIP.toggle", \.[panel: .network].showsPublicIP)], note: "settings.modules.publicIP.note")
            let filterPath: WritableKeyPath<UserSettings, NetworkAddressFilter> = \.[panel: .network].addressFilter
            let addressRows: [(LocalizationKey, WritableKeyPath<NetworkAddressFilter, Bool>)] = [
                ("settings.modules.address.privateIPv4", \.privateIPv4), ("settings.modules.address.securedIPv6", \.securedIPv6),
                ("settings.modules.address.temporaryIPv6", \.temporaryIPv6), ("settings.modules.address.dynamicIPv6", \.dynamicIPv6),
                ("settings.modules.address.publicIPv4", \.publicIPv4), ("settings.modules.address.publicIPv6", \.publicIPv6),
            ]
            addSection("settings.modules.addresses", gap: DS.Metrics.settingsGroupGap, rows: addressRows.map { settingSwitch($0.0, filterPath.appending(path: $0.1)) })
        }
    }

    /// One runtime catalog as a drag-to-order, checkbox-to-hide list.
    private func addCatalogFilter(_ binding: CatalogBinding, module: PopupModule, panel: ModulePanelSettings) {
        let state = catalogState(for: module, binding: binding, panel: panel)
        guard !state.entries.isEmpty else { return }
        let hidden = panel[keyPath: binding.hidden], ids = state.displayed.map(\.id)
        let setVisibility: ([String], Bool) -> Void = { [weak self] targets, visible in
            self?.updatePanel(for: module) { Self.setMembership(targets, included: !visible, in: &$0[keyPath: binding.hidden]) }
        }

        let searchTitle = L10n.shared.text("settings.modules.filter.search")
        let searchField = makeSmallSearchField(placeholder: searchTitle, value: catalogSearch[module] ?? "")
        (searchField.delegate, searchField.font, searchField.translatesAutoresizingMaskIntoConstraints) = (self, DS.Font.listRow, false)
        searchField.setAccessibilityLabel(searchTitle)
        searchField.setContentHuggingPriority(.defaultLow, for: .horizontal)
        searchField.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        let preferredSearchWidth = searchField.widthAnchor.constraint(equalToConstant: 200)
        preferredSearchWidth.priority = .defaultHigh
        NSLayoutConstraint.activate([
            searchField.widthAnchor.constraint(greaterThanOrEqualToConstant: 110),
            searchField.widthAnchor.constraint(lessThanOrEqualToConstant: 220),
            preferredSearchWidth,
        ])
        bindAction(searchField, key: "catalog.search") { [weak self] sender in
            guard let self, let field = sender as? NSSearchField, (self.catalogSearch[module] ?? "") != field.stringValue else { return }
            self.catalogSearch[module] = field.stringValue
            self.controller?.refreshInPlace()
        }

        var views: [NSView] = [searchField], showAllSwitch: NSSwitch?
        if !state.activeIDs.isEmpty {
            let title = L10n.shared.text("settings.modules.filter.showAll")
            let toggle = boundSwitch(label: title, key: "catalog.showAll", isOn: showAllCatalogs.contains(module)) { page, on in
                Self.setMembership([module], included: on, in: &page.showAllCatalogs)
                page.controller?.refreshInPlace()
            }
            let showAllLabel = makeSettingsLabel(title, color: DS.Color.secondaryLabel)
            [toggle as NSView, showAllLabel].forEach { $0.lockPriorities(for: .horizontal) }
            showAllSwitch = toggle
            views += [toggle, showAllLabel]
        }
        let selectAllButton = actionButton("settings.modules.filter.selectAll", id: "catalog.selectAll") { setVisibility(ids, true) }
        let selectNoneButton = actionButton("settings.modules.filter.selectNone", id: "catalog.selectNone") { setVisibility(ids, false) }
        [selectAllButton, selectNoneButton].forEach { $0.lockPriorities(for: .horizontal) }
        views += [makeSettingsSpacer(), selectAllButton, selectNoneButton]
        let filterStack = makeSettingsStack(views, spacing: 8)
        filterStack.setCustomSpacing(12, after: searchField)
        if let showAllSwitch { filterStack.setCustomSpacing(6, after: showAllSwitch) }
        addSection(binding.title, gap: DS.Metrics.settingsGroupGap, rows: [makeInsetRow(filterStack)])

        guard !state.displayed.isEmpty else { return addNote("settings.modules.filter.empty") }
        addPlate([PanelRowListView(
            items: state.displayed.map { PanelRowListView.Item(id: $0.id, title: $0.title, isOn: !hidden.contains($0.id)) },
            onToggle: { setVisibility([$0], $1) },
            onReorder: { [weak self] ordered in
                guard let self else { return }
                let known = self.catalogEntries(for: module).map(\.id)
                self.updatePanel(for: module) { panel in
                    let merged = CatalogFilter.splicing(visibleOrder: ordered, into: panel[keyPath: binding.order], allIDs: known)
                    panel[keyPath: binding.order] = module == .disk ? VolumeClass.grouped(merged, classes: self.currentSnapshot.volumeClasses) : merged
                }
            }
        )])
    }

    private func catalogEntries(for module: PopupModule) -> [(id: String, title: String)] {
        switch module {
        case .disk:
            let raw = scanDiskVolumes { $0 == BuiltinMetrics.diskVolumeUtilization.name }
            let titles = Dictionary(raw.map { ($0.id, $0.title) }, uniquingKeysWith: { _, latest in latest })
            return VolumeClass.grouped(raw.map(\.id), classes: currentSnapshot.volumeClasses).map { ($0, titles[$0] ?? $0) }
        case .network: return (currentSnapshot.network?.interfaces ?? []).map { ($0.name, $0.displayName) }
        case .sensors: return sensorCatalog(liveOnly: false)
        default: return []
        }
    }

    private func catalogState(for module: PopupModule, binding: CatalogBinding, panel: ModulePanelSettings) -> (
        entries: [(id: String, title: String)], activeIDs: Set<String>, displayed: [(id: String, title: String)]
    ) {
        let entries = catalogEntries(for: module)
        let activeIDs: Set<String> = switch module {
        case .network: Set(currentSnapshot.network?.connected.map(\.name) ?? [])
        case .sensors: Set(sensorCatalog(liveOnly: true).map(\.id))
        default: []
        }
        let ordered = CatalogFilter.apply(entries, order: panel[keyPath: binding.order], hidden: [], id: \.id)
        let prioritized = activeIDs.isEmpty ? ordered : ordered.filter { activeIDs.contains($0.id) } + ordered.filter { !activeIDs.contains($0.id) }
        let search = catalogSearch[module] ?? "", showAll = showAllCatalogs.contains(module)
        let displayed = prioritized.filter {
            (showAll || activeIDs.isEmpty || activeIDs.contains($0.id))
                && (search.isEmpty || $0.title.localizedCaseInsensitiveContains(search) || $0.id.localizedCaseInsensitiveContains(search))
        }
        return (entries, activeIDs, displayed)
    }

    private func updatePanel(for module: PopupModule, _ mutate: (inout ModulePanelSettings) -> Void) { commit { mutate(&$0[panel: module]) } }
    private static func setMembership<T: Hashable>(_ ids: [T], included: Bool, in set: inout Set<T>) { if included { set.formUnion(ids) } else { set.subtract(ids) } }

    private func processFormatTitle(_ format: ProcessFormat) -> String {
        switch format {
        case .percentOfMachine: L10n.shared.text("process.format.machine")
        case .percentPerCore: L10n.shared.text("process.format.perCore", count: max(1, ProcessInfo.processInfo.processorCount) * 100)
        case .size: L10n.shared.text("process.format.size")
        case .usePercent: L10n.shared.text("process.format.percent")
        case .sizeAndPercent: L10n.shared.text("process.format.sizeAndPercent")
        }
    }

    func moduleDetailStructureRows(_ module: PopupModule) -> [String] {
        let policy = controller?.historyPolicy ?? RetentionPolicy(), panel = settings.panelSettings(for: module)
        var rows = ["module:\(module.rawValue)", "history:\(policy.rawWindow)|\(policy.minuteWindow)|\(policy.hourWindow)"]
        if module == .sensors { rows.append("sensorDisplay:\(panel.effectiveSensorsDisplayMode.rawValue)") }
        rows += currentSnapshot.fanIndices.map { "fan:\($0)" }
        if let binding = Self.catalogBinding(for: module) {
            let state = catalogState(for: module, binding: binding, panel: panel)
            rows.append("active:" + state.activeIDs.sorted().joined(separator: ","))
            rows += state.displayed.map { "catalog:\($0.id)|\($0.title)" }
        }
        return rows
    }
}
