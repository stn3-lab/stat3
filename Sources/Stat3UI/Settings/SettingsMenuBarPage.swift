import AppKit
import Stat3Charts
import Stat3Model
import Stat3Sources
import Stat3Store

extension SettingsPageView {
    // MARK: menu bar

    func buildMenuBar() {
        addSurfaceTitle("settings.page.menuBar", enabled: \.menuBarItemVisible)
        let scene = MenuBarPreviewView(showsDesktop: true)
        addWide(scene, height: 92)

        let widthLabel = makeSettingsLabel(L10n.shared.text("settings.menubar.width")), widthMeter = MenuBarWidthMeter()
        widthLabel.lockPriorities(for: .horizontal)
        widthMeter.pin(height: 24)
        addSection("settings.display", rows: [
            makeInsetRow(makeSettingsStack([widthLabel, widthMeter], spacing: 10)),
            settingChoice("settings.spacing", \.menuBarSpacing),
            settingSwitch("settings.row.monochromeMenuBar", \.menuBarMonochrome),
        ], note: "settings.menubar.cue")

        let slotRows = addSlotListSection(surface: .menuBar, chart: .sparkline, cards: surfaceLayout(.menuBar).cards) { card in
            SurfaceSlotRow(
                slotID: card.id,
                onMode: { [weak self] index in
                    guard let self else { return }
                    var layout = self.surfaceLayout(.menuBar)
                    guard let target = layout.cards.first(where: { $0.id == card.id }) else { return }
                    let choices = MenuBarStrip.modeChoices(for: target, snapshot: self.currentSnapshot)
                    guard choices.indices.contains(index) else { return }
                    layout.setMenuBarMode(choices[index], for: card.id)
                    self.updateLayout(layout)
                },
                onOptions: { [weak self] sender in self?.presentMenuBarOptions(for: card.id, from: sender) },
                onRemove: { [weak self] in self?.removeSlot(id: card.id, on: .menuBar) }
            )
        }
        bindLiveUpdater { [weak self] in
            guard let self else { return }
            let snapshot = self.currentSnapshot, layout = self.surfaceLayout(.menuBar), cards = layout.cards
            let stripWidth = scene.update(cards: cards, modes: layout.menuBarModes, options: layout.menuBarOptions, snapshot: snapshot, gap: self.settings.menuBarSpacing.gap, monochrome: self.settings.menuBarMonochrome)
            widthMeter.update(used: stripWidth, available: self.controller?.menuBarAvailableWidth, estimated: self.controller?.menuBarAreaEstimated ?? false)
            for (row, card) in zip(slotRows, cards) {
                let choices = MenuBarStrip.modeChoices(for: card, snapshot: snapshot)
                let mode = MenuBarModeCatalog.resolved(stored: layout.menuBarMode(for: card.id), chart: card.primaryChart?.chart ?? .value, choices: choices)
                row.update(title: self.cardTitle(card), modeTitles: choices.map { L10n.shared.text($0.titleKey ?? "settings.mode.value") }, selected: choices.firstIndex(of: mode) ?? 0, removeEnabled: cards.count > 1)
            }
        }
    }

    /// The per-element inspector opened from a row's slider button.
    private func presentMenuBarOptions(for cardID: UUID, from sender: NSButton) {
        let layout = surfaceLayout(.menuBar)
        guard let card = layout.cards.first(where: { $0.id == cardID }), let binding = card.primaryChart else { return }
        let snapshot = currentSnapshot, current = layout.menuBarOptions(for: card.id) ?? .default
        let names = Set(binding.metrics.map(\.name)), menu = NSMenu(), autoTitle = L10n.shared.text("settings.menubar.option.automatic")

        func optionItem(_ title: String, checked: Bool, _ apply: @escaping (inout MenuBarOptions) -> Void) -> NSMenuItem {
            menuItem(title: title, checked: checked) { [weak self] in
                guard let self else { return }
                var updated = self.surfaceLayout(.menuBar)
                guard updated.cards.contains(where: { $0.id == card.id }) else { return }
                var options = updated.menuBarOptions(for: card.id) ?? .default
                apply(&options)
                updated.setMenuBarOptions(options, for: card.id)
                self.updateLayout(updated)
            }
        }
        func addSubmenu<T: Equatable>(_ titleKey: LocalizationKey, _ path: WritableKeyPath<MenuBarOptions, T>, auto: T? = nil, options: [(String, T)]) {
            let all = (auto.map { [(autoTitle, $0)] } ?? []) + options
            menu.addSubmenu(title: L10n.shared.text(titleKey),
                            items: all.map { title, option in optionItem(title, checked: current[keyPath: path] == option) { $0[keyPath: path] = option } })
        }
        func addDisplay<T: Equatable>(when metrics: Set<MetricName>, _ path: WritableKeyPath<MenuBarOptions, T>, auto: T, cases: [(LocalizationKey, T)]) {
            guard !names.isDisjoint(with: metrics) else { return }
            addSubmenu("settings.menubar.option.display", path, auto: auto, options: cases.map { (L10n.shared.text($0.0), $0.1) })
        }

        addDisplay(when: MenuBarModeCatalog.cpuMetricNames, \.cpuBreakdown, auto: .automatic, cases: [
            ("settings.menubar.option.cpu.performanceAndEfficiency", .performanceAndEfficiencyCores),
            ("settings.menubar.option.cpu.performance", .performanceCores),
            ("settings.menubar.option.cpu.efficiency", .efficiencyCores),
            ("settings.menubar.option.cpu.userAndSystem", .userAndSystem),
        ])
        addDisplay(when: MenuBarStrip.memoryMetrics, \.memoryDisplay, auto: .automatic, cases: [
            ("settings.menubar.option.memory.pressure", .pressure), ("settings.menubar.option.memory.memory", .memory),
            ("settings.menubar.option.memory.composition", .appWiredCompressed),
        ])
        addDisplay(when: MenuBarStrip.gpuMetrics, \.gpuDisplay, auto: .automatic, cases: [
            ("settings.menubar.option.gpu.processor", .processor), ("settings.menubar.option.gpu.memory", .memory),
        ])

        switch binding.metrics.compactMap({ MenuBarSource.forMetric($0.name) }).first {
        case .diskVolume:
            let volumes = scanDiskVolumes { MenuBarSource.forMetric($0) == .diskVolume }.sorted {
                ($0.id == "/" || $1.id == "/") ? ($0.id == "/" && $1.id != "/") : $0.title.localizedStandardCompare($1.title) == .orderedAscending
            }
            if !volumes.isEmpty { addSubmenu("settings.menubar.option.volume", \.volume, auto: .some(nil), options: volumes.map { ("\($0.title) (\($0.id))", Optional($0.id)) }) }
        case .temperature:
            let sensors = sensorCatalog(liveOnly: true)
            if !sensors.isEmpty { addSubmenu("settings.menubar.option.sensor", \.sensor, auto: .some(nil), options: sensors.map { ($0.title, Optional($0.id)) }) }
        default: break
        }

        let thresholds: [(String, ActivityThreshold)] = [("1 KB", .oneKB), ("10 KB", .tenKB), ("100 KB", .hundredKB), ("1 MB", .oneMB)]
        if !names.isDisjoint(with: MenuBarStrip.networkMetrics) {
            menu.addSeparatorIfNeeded()
            let interfaces = (snapshot.network?.interfaces ?? []).sorted { $0.name < $1.name }
            addSubmenu("settings.menubar.option.interface", \.network.primaryInterface, auto: .some(nil),
                       options: interfaces.map { iface in (iface.serviceName.map { "\($0) (\(iface.name))" } ?? iface.name, Optional(iface.name)) })
            addSubmenu("settings.menubar.option.units", \.network.units, auto: .automatic, options: [("M", .magnitude), ("MB", .magnitudeAndUnit), ("MB/s", .fullRate)])
            addSubmenu("settings.menubar.option.decimals", \.network.decimals, auto: .automatic, options: [("0 (2 MB/s)", .zero), ("1 (2.2 MB/s)", .one), ("2 (2.22 MB/s)", .two)])
            menu.addItem(optionItem(L10n.shared.text("settings.menubar.option.arrows"), checked: current.network.showArrows) { $0.network.showArrows.toggle() })
            addSubmenu("settings.menubar.option.threshold", \.network.activityThreshold, auto: .automatic, options: thresholds)
        }
        if names.contains(BuiltinMetrics.diskIO.name) {
            menu.addSeparatorIfNeeded()
            addSubmenu("settings.menubar.option.threshold", \.diskActivityThreshold, auto: .automatic, options: thresholds)
        }

        menu.addSeparatorIfNeeded()
        menu.addItem(optionItem(L10n.shared.text("settings.menubar.option.reset"), checked: false) { $0 = .default })
        menu.popUp(positioning: nil, at: NSPoint(x: sender.bounds.minX, y: sender.bounds.maxY + 4), in: sender)
    }

    /// Add-metric picker shared by Menu Bar and Screen Edge surfaces.
    func presentMetricMenu(from sender: NSButton, surface: SurfaceKind, chart: ChartKind) {
        closeMetricPickerPopover()
        let entries = MetricCatalog.sections(in: currentSnapshot).flatMap(\.entries).filter { $0.shape == .scalar || (surface == .menuBar && MenuBarSource.forMetric($0.ref.name) != nil) }
        let groups = metricPickerGroups(entries: entries)
        guard !groups.isEmpty else { return }

        let popover = NSPopover()
        (popover.behavior, popover.contentSize) = (.transient, NSSize(width: 300, height: 380))
        popover.contentViewController = MetricPickerController(
            groups: groups,
            onPick: { [weak self] entry in
                guard let self else { return }
                self.closeMetricPickerPopover()
                var layout = self.surfaceLayout(surface)
                layout.cards.append(.singleChart(ChartBinding(chart: chart, metrics: [entry.ref], title: entry.title)))
                self.updateLayout(layout)
            },
            onDismiss: { [weak self] in self?.closeMetricPickerPopover() }
        )
        metricPickerPopover = popover
        popover.show(relativeTo: sender.bounds, of: sender, preferredEdge: .maxY)
    }

    private func metricPickerGroups(entries: [MetricCatalogEntry]) -> [MetricPickerGroup] {
        let pinnedNames: [MetricName] = [
            BuiltinMetrics.cpuUtilization.name, BuiltinMetrics.memoryUtilization.name, BuiltinMetrics.gpuUtilization.name,
            BuiltinMetrics.networkIO.name, BuiltinMetrics.diskIO.name, BuiltinMetrics.powerTotal.name, BuiltinMetrics.cpuTemperature.name,
        ]
        let constantTitles: [MetricName: LocalizationKey] = [BuiltinMetrics.memoryLimit.name: "settings.add.totalRAM", BuiltinMetrics.memorySwapLimit.name: "settings.add.swapLimit"]
        let item: (MetricCatalogEntry) -> MetricPickerItem = { MetricPickerItem(title: constantTitles[$0.ref.name].map(L10n.shared.text) ?? L10n.shared.text($0.title), entry: $0) }
        let local = entries.filter { $0.ref.source.rawValue == "local" }
        let pinned = pinnedNames.compactMap { name in local.first { $0.ref.name == name && constantTitles[$0.ref.name] == nil }.map(item) }
        let pinnedIDs = Set(pinned.map(\.entry.id))
        var sections: [(LocalizationKey, [MetricPickerItem])] = [("settings.add.pinned", pinned)]
        for module in Self.moduleDisplayOrder {
            let moduleItems = local
                .filter { PopupModule.of($0.ref.name) == module && !pinnedIDs.contains($0.id) && constantTitles[$0.ref.name] == nil }
                .map(item)
            sections.append((Self.moduleTitleKey(module), moduleItems))
        }
        let more = local.filter { constantTitles[$0.ref.name] != nil }.map(item)
        let external = entries.filter { $0.ref.source.rawValue != "local" }.map(item)
        sections.append(("settings.add.more", more))
        sections.append(("settings.add.external", external))
        return sections.compactMap { $0.1.isEmpty ? nil : MetricPickerGroup(title: L10n.shared.text($0.0), items: $0.1) }
    }
}

/// The width row: one usage bar plus `used / available pt · estimated`.
@MainActor
final class MenuBarWidthMeter: FlippedLeafView {
    static let readoutWidth: CGFloat = 174, readoutGap: CGFloat = 8
    private var used: CGFloat = 0, available: CGFloat?, estimated = false

    convenience init() {
        self.init(frame: .zero)
        setAccessibilityElement(true)
        setAccessibilityRole(.staticText)
        setAccessibilityLabel(L10n.shared.text("settings.menubar.width"))
        setAccessibilityValue(readout)
    }
    func update(used: CGFloat, available: CGFloat?, estimated: Bool) {
        guard used != self.used || available != self.available || estimated != self.estimated else { return }
        (self.used, self.available, self.estimated) = (used, available, estimated)
        setAccessibilityValue(readout)
        needsDisplay = true
    }
    static func geometry(in bounds: NSRect, used: CGFloat, available: CGFloat?, isRTL: Bool) -> (track: NSRect, fill: NSRect?, readout: NSRect) {
        let lane = min(readoutWidth, max(0, bounds.width)), trackWidth = max(0, bounds.width - readoutWidth - readoutGap)
        let ltrTrack = NSRect(x: 0, y: bounds.midY - 2, width: trackWidth, height: 4)
        let ltrReadout = NSRect(x: bounds.width - lane, y: 0, width: lane, height: bounds.height)
        let ltrFill: NSRect? = (trackWidth > 0 && used.isFinite && used > 0)
            ? available.flatMap { ($0.isFinite && $0 > 0) ? NSRect(x: 0, y: ltrTrack.minY, width: trackWidth * min(1, used / $0), height: 4) : nil }
            : nil
        return (TextDraw.flipRect(ltrTrack, in: bounds, isRTL: isRTL),
                ltrFill.map { TextDraw.flipRect($0, in: bounds, isRTL: isRTL) },
                TextDraw.flipRect(ltrReadout, in: bounds, isRTL: isRTL))
    }
    override func draw(_ dirtyRect: NSRect) {
        let parts = Self.geometry(in: bounds, used: used, available: available, isRTL: isRTL)
        if parts.track.width > 0 { fillRounded(parts.track, radius: 2, color: DS.Color.overviewChipFill) }
        if let fill = parts.fill { fillRounded(fill, radius: 2, color: DS.Color.data(.accent)) }
        if parts.readout.width > 0 {
            TextDraw.draw(readout, in: parts.readout, font: DS.Font.blockLegendValue, color: DS.Color.secondaryLabel,
                          alignment: TextDraw.trailingAlignment(isRTL: isRTL), verticallyCentered: true)
        }
    }
    static func clampedPoints(_ value: CGFloat) -> Int? { value.isFinite ? Int(min(max(value, 0), 1_000_000).rounded()) : nil }
    var readout: String {
        let base = (Self.clampedPoints(used).map(String.init) ?? "—") + (available.flatMap(Self.clampedPoints).map { " / \($0) pt" } ?? " pt")
        return estimated ? "\(base) · \(L10n.shared.text("settings.menubar.estimated"))" : base
    }
}
