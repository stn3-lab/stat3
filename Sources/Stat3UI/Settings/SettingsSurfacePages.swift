import AppKit
import Stat3Charts
import Stat3Model

struct DockMetricOption: Equatable { let ref: MetricRef, title: String, bindingTitle: DisplayText? }

extension SettingsPageView {
    // MARK: - Overview

    func buildOverview() {
        let badge = OverviewStatusView(running: false, text: "")
        addTitle("settings.page.overview", trailing: badge)

        let (menuPreview, popupPreview) = (MenuBarPreviewView(), PopupPreviewView())
        let edgePreview = EdgePreviewView(edge: settings.edgeStripEdge, offset: settings.edgeStripOffset,
                                          references: [], snapshot: .empty, enabled: settings.edgeStripEnabled)
        let dockPreview = DockPreviewView(state: dockPreviewState), customize = L10n.shared.text("settings.customize")
        let cards: [SettingsOverviewCard] = [
            (.menuBar, "menubar.rectangle", menuPreview as NSView, \UserSettings.menuBarItemVisible),
            (.popup, "rectangle.3.group", popupPreview, \.popupEnabled),
            (.edgeStrip, "rectangle.portrait.and.arrow.right", edgePreview, \.edgeStripEnabled),
            (.dock, "dock.rectangle", dockPreview, \.dockTileEnabled),
        ].map { page, symbol, preview, toggle in
            SettingsOverviewCard(title: L10n.shared.text(page.titleKey), symbol: symbol, actionTitle: customize, preview: preview,
                                 action: { [weak self] in self?.controller?.select(page) },
                                 onToggle: { [weak self] value in self?.commit { $0[keyPath: toggle] = value } })
        }
        bindLiveUpdater { [weak self] in
            guard let self else { return }
            let snapshot = self.currentSnapshot, menu = self.surfaceLayout(.menuBar), popup = self.surfaceLayout(.popup), s = self.settings
            badge.update(running: !s.collectionPaused, text: L10n.shared.text(s.collectionPaused ? "settings.status.paused" : "settings.status.running"))
            menuPreview.update(cards: menu.cards, modes: menu.menuBarModes, options: menu.menuBarOptions, snapshot: snapshot, gap: s.menuBarSpacing.gap, monochrome: s.menuBarMonochrome, enabled: s.menuBarItemVisible)
            popupPreview.update(cards: popup.cards, snapshot: snapshot, enabled: s.popupEnabled)
            edgePreview.update(edge: s.edgeStripEdge, offset: s.edgeStripOffset, references: EdgeStripItems.references(in: self.surfaceLayout(.edgeStrip)), snapshot: snapshot, enabled: s.edgeStripEnabled)
            dockPreview.update(self.dockPreviewState)
            let edgeKey = LocalizationKey(rawValue: "settings.overview.edge\(s.edgeStripEdge.rawValue.capitalized)")
            zip(cards, [
                (s.menuBarItemVisible, L10n.shared.text("settings.items.count", count: menu.cards.count)),
                (s.popupEnabled, L10n.shared.text("settings.cards.count", count: popup.cards.count)),
                (s.edgeStripEnabled, L10n.shared.text(edgeKey)),
                (s.dockTileEnabled, self.dockPrimaryTitle),
            ]).forEach { $0.update(on: $1.0, detail: $1.1) }
        }
        let gap: CGFloat = 12, rows = [Array(cards[0...1]), Array(cards[2...3])].map { pair -> NSStackView in
            let row = makeSettingsStack(pair, spacing: gap)
            row.distribution = .fillEqually
            row.pin(height: 224)
            return row
        }
        let grid = FlippedStackView.vertical(views: rows, spacing: gap)
        NSLayoutConstraint.activate(rows.map { $0.widthAnchor.constraint(equalTo: grid.widthAnchor) })
        addWide(grid)
    }

    // MARK: - Popup

    func buildPopup() {
        addSurfaceTitle("settings.page.popup", enabled: \.popupEnabled)
        let stage = PopupPreviewView(mode: settings.popupNavigationMode)
        addWide(stage, height: 190)
        addSection("settings.group.popupNavigation", rows: [
            settingChoice("settings.popup.navigation", \.popupNavigationMode, style: .segmented(width: 220)) { stage.setMode($0) },
        ], note: "settings.popup.navigation.note")
        addSection("settings.group.structure", rows: [
            SettingsRowButton.navigationRow(title: L10n.shared.text("settings.popup.edit"), symbol: "rectangle.3.group") { [weak self] in
                self?.controller?.onAction?(.editPopup)
            },
        ])
        bindLiveUpdater { [weak self] in
            guard let self else { return }
            stage.update(mode: self.settings.popupNavigationMode, cards: self.surfaceLayout(.popup).cards, snapshot: self.currentSnapshot)
        }
    }

    // MARK: - Screen Edge

    func buildEdgeStrip() {
        addSurfaceTitle("settings.page.edgeStrip", enabled: \.edgeStripEnabled)
        let stage = EdgePreviewView(beat: edgeDemoBeat)
        addWide(stage, height: 190)

        let refreshStage: () -> Void = { [weak self] in
            guard let self else { return }
            stage.update(edge: self.settings.edgeStripEdge, offset: self.settings.edgeStripOffset,
                         references: EdgeStripItems.references(in: self.surfaceLayout(.edgeStrip)), snapshot: self.currentSnapshot)
        }
        addSection("settings.group.demo", rows: [
            choiceRow("settings.edge.demo", choices: EdgeDemoBeat.allCases, style: .segmented(),
                      label: { L10n.shared.text($0.titleKey) }, read: \.edgeDemoBeat) { page, beat in
                page.edgeDemoBeat = beat
                stage.setBeat(beat)
            },
        ])

        let slotRows = addSlotListSection(surface: .edgeStrip, chart: .ringGroup, cards: surfaceLayout(.edgeStrip).cards) { card in
            SurfaceSlotRow(slotID: card.id, removeKey: "settings.edgeStrip.remove") { [weak self] in self?.removeSlot(id: card.id, on: .edgeStrip) }
        }
        let (display, displayPopup) = dynamicPopupRow("settings.edge.display") { page, index in
            let modes = Self.edgeDisplayModes, displays = Self.edgeDisplays()
            if modes.indices.contains(index) {
                page.commit { ($0.edgeStripDisplay, $0.edgeStripDisplayID) = (modes[index], nil) }
            } else if displays.indices.contains(index - modes.count) {
                page.commit { ($0.edgeStripDisplay, $0.edgeStripDisplayID) = (.specific, displays[index - modes.count].id) }
            }
        }
        syncEdgeDisplays(displayPopup)
        observers.observeScreenParameters { [weak self, weak displayPopup] in self?.syncEdgeDisplays(displayPopup) }

        addSection("settings.group.position", rows: [
            settingChoice("settings.edge.direction", \.edgeStripEdge) { _ in refreshStage() },
            display,
            offsetSliderRow { [weak self] value, persist in
                self?.commit({ $0.edgeStripOffset = value }, persist: persist)
                refreshStage()
            },
            settingSwitch("settings.edge.autoHideFullScreen", \.autoHideInFullScreen),
        ])

        bindLiveUpdater { [weak self, weak displayPopup] in
            guard let self else { return }
            zip(slotRows, self.surfaceLayout(.edgeStrip).cards).forEach { $0.update(title: self.cardTitle($1), removeEnabled: true) }
            self.syncEdgeDisplays(displayPopup)
            refreshStage()
        }
    }

    private static let edgeDisplayModes: [EdgeStripDisplay] = [.primary, .main, .active]
    private static func edgeDisplays() -> [(id: String, title: String)] {
        NSScreen.screens.compactMap { screen in EdgeStripScreens.identifier(for: screen).map { ($0, screen.localizedName) } }
    }
    private func syncEdgeDisplays(_ popup: NSPopUpButton?) {
        guard let popup else { return }
        let modes = Self.edgeDisplayModes, displays = Self.edgeDisplays()
        var titles = modes.map { L10n.shared.text($0.titleKey) } + displays.map(\.title)
        let selected: Int = modes.firstIndex(of: settings.edgeStripDisplay)
            ?? settings.edgeStripDisplayID.flatMap { id in displays.firstIndex { $0.id == id }.map { modes.count + $0 } }
            ?? {
                titles.append(L10n.shared.text("settings.edgeStrip.display.disconnected"))
                return titles.count - 1
            }()
        popup.syncItems(titles: titles, selecting: selected)
    }
    private static func formattedEdgeOffset(_ value: Double) -> String { "\(Int((UserSettings.clampedEdgeStripOffset(value) * 100).rounded()))%" }

    private func offsetSliderRow(onChange: @escaping (Double, Bool) -> Void) -> NSView {
        let title = L10n.shared.text("settings.edge.offset"), clamped = UserSettings.clampedEdgeStripOffset(settings.edgeStripOffset)
        let slider = NSSlider(), percent = makeSettingsLabel(Self.formattedEdgeOffset(clamped), font: DS.Font.headerDetail, color: DS.Color.secondaryLabel)
        (slider.minValue, slider.maxValue, slider.doubleValue, slider.isContinuous, slider.numberOfTickMarks, slider.tickMarkPosition, slider.allowsTickMarkValuesOnly) = (0, 1, clamped, true, 3, .below, false)
        slider.setAccessibilityLabel(title)
        slider.pin(width: 160)
        percent.alignment = TextDraw.trailingAlignment(isRTL: isRTL)
        percent.pin(width: 38)
        bindAction(slider, key: "settings.edge.offset") { [weak self] sender in
            guard let self, let slider = sender as? NSSlider else { return }
            let value = UserSettings.clampedEdgeStripOffset(slider.doubleValue)
            percent.stringValue = Self.formattedEdgeOffset(value)
            onChange(value, Self.shouldPersistSliderChange(eventType: self.currentEventType()))
        }
        syncControl(slider) { [weak percent] page, slider in
            let target = UserSettings.clampedEdgeStripOffset(page.settings.edgeStripOffset), text = Self.formattedEdgeOffset(target)
            if slider.doubleValue != target { slider.doubleValue = target }
            if let percent {
                percent.alignment = TextDraw.trailingAlignment(isRTL: page.isRTL)
                if percent.stringValue != text { percent.stringValue = text }
            }
        }
        return makeInsetRow(makeSettingsStack([makeSettingsLabel(title), makeSettingsSpacer(), slider, percent]))
    }

    // MARK: - Dock

    private var dockPrimaryBinding: ChartBinding? { surfaceLayout(.dock).cards.compactMap(\.primaryChart).first }
    var dockPrimaryRef: MetricRef { dockPrimaryBinding?.metrics.first ?? .local(BuiltinMetrics.cpuUtilization.name) }
    var dockSecondaryRef: MetricRef { dockPrimaryBinding?.metrics.dropFirst().first ?? .local(settings.dockSecondaryMetric.metricName) }
    var dockPrimaryTitle: String { dockMetricTitle(for: dockPrimaryRef, bindingTitle: dockPrimaryBinding?.title) }
    /// The one value both the overview preview and the Dock page hand to the real tile.
    var dockPreviewState: DockPreviewState { .resolve(layout: surfaceLayout(.dock), settings: settings, snapshot: currentSnapshot) }

    private func dockMetricTitle(for ref: MetricRef, bindingTitle: DisplayText? = nil) -> String {
        currentSnapshot.resolvedTitle(explicit: bindingTitle, reading: currentSnapshot.reading(for: [ref]), ref: ref)
    }

    /// Built-in Dock metrics plus compatible external/OTLP scalar metrics in the current snapshot or declarations.
    func dockMetricOptions() -> [DockMetricOption] {
        let snapshot = currentSnapshot
        var options = DockIconMetric.allCases.map { DockMetricOption(ref: .local($0.metricName), title: L10n.shared.text($0.titleKey), bindingTitle: nil) }
        var seen = Set(options.map(\.ref))
        for entry in MetricCatalog.sections(in: snapshot).filter({ $0.source != "local" }).flatMap(\.entries) {
            guard let descriptor = dockDescriptor(for: entry, snapshot: snapshot),
                  !ChartRegistry.matching(descriptor: descriptor, on: .dock, history: false).isEmpty,
                  seen.insert(entry.ref).inserted else { continue }
            options.append(DockMetricOption(ref: entry.ref, title: L10n.shared.text(entry.title), bindingTitle: entry.title))
        }
        for (index, ref) in (dockPrimaryBinding?.metrics.prefix(2) ?? []).enumerated() where seen.insert(ref).inserted {
            let title = index == 0 ? dockPrimaryBinding?.title : nil
            options.append(DockMetricOption(ref: ref, title: dockMetricTitle(for: ref, bindingTitle: title), bindingTitle: title))
        }
        return options
    }

    private func dockDescriptor(for entry: MetricCatalogEntry, snapshot: AppSnapshot) -> MetricDescriptor? {
        let resource: ResourceID = if case .id(let id) = entry.ref.resource { id } else { "declared" }
        let identity = MetricIdentity(source: entry.ref.source, resource: resource, name: entry.ref.name)
        if case .id = entry.ref.resource, let descriptor = snapshot.descriptors[identity] { return descriptor }
        return snapshot.declarations.lazy.filter { $0.isInstallable && $0.source == entry.ref.source }
            .flatMap(\.metrics).first { $0.name == entry.ref.name }
            .flatMap { try? $0.template?.descriptor(source: entry.ref.source, resource: resource) }
            ?? (try? MetricDescriptor(identity: identity, instrument: .gauge, unit: entry.unit, shape: entry.shape, semantics: .other))
    }

    func buildDock() {
        addSurfaceTitle("settings.page.dock", enabled: \.dockTileEnabled)
        let scene = DockPreviewView(state: dockPreviewState)
        addWide(scene, height: 108)

        func metricRow(_ key: LocalizationKey, pick: @escaping (SettingsPageView, DockMetricOption) -> Void) -> (row: SettingsRowView, popup: NSPopUpButton) {
            dynamicPopupRow(key) { page, index in
                let current = page.dockMetricOptions()
                if current.indices.contains(index) { pick(page, current[index]) }
            }
        }
        let primary = metricRow("settings.dock.metric") { page, chosen in
            page.writeDockCard(metrics: page.settings.dockIconStyle == .dual ? [chosen.ref, page.dockSecondaryRef] : [chosen.ref], title: chosen.bindingTitle)
        }
        let secondary = metricRow("settings.dock.secondaryMetric") { page, chosen in
            page.writeDockCard(metrics: [page.dockPrimaryRef, chosen.ref], title: page.dockPrimaryBinding?.title)
            if let builtin = DockIconMetric.allCases.first(where: { .local($0.metricName) == chosen.ref }), page.settings.dockSecondaryMetric != builtin {
                page.commit { $0.dockSecondaryMetric = builtin }
            }
        }
        (dockMetricPopup, dockSecondaryMetricPopup) = (primary.popup, secondary.popup)
        let stylesRow = settingChoice("settings.dock.style", \.dockIconStyle, style: .segmented()) { [weak self] style in
            guard let self else { return }
            secondary.popup.isEnabled = style == .dual
            let count = self.dockPrimaryBinding?.metrics.count ?? 0
            if (style == .dual && count < 2) || (style != .dual && count > 1) {
                self.writeDockCard(metrics: style == .dual ? [self.dockPrimaryRef, self.dockSecondaryRef] : [self.dockPrimaryRef], title: self.dockPrimaryBinding?.title)
            }
        }
        addSection("settings.group.icon", rows: [primary.row, stylesRow, secondary.row])
        addSection("settings.group.behavior", rows: [settingChoice("settings.dock.click", \.dockClickAction, choices: DockClickAction.allCases) { L10n.shared.text($0.titleKey) }], note: "settings.dock.behaviorNote")
        bindLiveUpdater { [weak self] in
            guard let self else { return }
            scene.update(self.dockPreviewState)
            let options = self.dockMetricOptions(), titles = options.map(\.title)
            primary.popup.syncItems(titles: titles, selecting: options.firstIndex { $0.ref == self.dockPrimaryRef } ?? 0)
            secondary.popup.syncItems(titles: titles, selecting: options.firstIndex { $0.ref == self.dockSecondaryRef } ?? 1)
            secondary.popup.isEnabled = self.settings.dockIconStyle == .dual
        }
    }

    private func writeDockCard(metrics: [MetricRef], title: DisplayText?) {
        var layout = surfaceLayout(.dock)
        if var first = layout.cards.first, case .chart(let existing, let subCard) = first.layout {
            (first.layout, first.title) = (.chart(ChartBinding(id: existing.id, chart: metrics.count > 1 ? .value : existing.chart, metrics: metrics, title: title), subCard: subCard), title)
            layout.cards[0] = first
        } else {
            layout.cards = [.singleChart(ChartBinding(chart: .value, metrics: metrics, title: title))] + layout.cards.dropFirst()
        }
        updateLayout(layout)
    }
}
