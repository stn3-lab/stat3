import AppKit
import Stat3Charts
import Stat3Model
import Stat3Sources

/// Shared throttled, cancellable history-query runner for embedded module trends and metric drill-downs.
@MainActor
final class HistoryFetchScheduler {
    nonisolated(unsafe) private(set) var task: Task<Void, Never>?
    private(set) var token = 0
    private var lastFetchAt: TimeInterval?

    static func refreshInterval(for window: HistoryWindow) -> TimeInterval {
        switch window {
        case .minute, .fiveMinutes: 0
        case .hour: 10
        case .day: 30
        case .week: 120
        }
    }
    deinit { task?.cancel() }

    func cancel() {
        task?.cancel()
        (task, token, lastFetchAt) = (nil, token + 1, nil)
    }

    /// Merges live snapshot points into a cached history reading during throttled ticks so the
    /// header readout, freshness, and rightmost bars stay live without issuing SQLite queries.
    static func mergingLiveTail(_ live: ChartReading, into existing: ChartReading, window: HistoryWindow) -> ChartReading {
        guard !existing.series.isEmpty else { return live }
        guard !live.series.isEmpty else { return existing }
        let liveByKey = Dictionary(live.series.map { ($0.key, $0) }, uniquingKeysWith: { _, latest in latest })
        let existingKeys = Set(existing.series.map(\.key))
        let merged = existing.series.map { current -> ChartSeries in
            guard let fresh = liveByKey[current.key] else { return current }
            let cutoff = (fresh.latest?.timestamp ?? current.latest?.timestamp).map { $0.addingTimeInterval(-window.seconds) }
            var points = current.points
            if let lastTS = points.last?.timestamp {
                if let freshLatest = fresh.latest?.timestamp, freshLatest < lastTS {
                    points = fresh.points
                } else {
                    let newer = fresh.points.filter { $0.timestamp > lastTS }
                    if !newer.isEmpty {
                        points.append(contentsOf: newer)
                    } else if let latest = fresh.latest, latest.timestamp == lastTS, latest != points.last {
                        points[points.count - 1] = latest
                    }
                }
            } else {
                points = fresh.points
            }
            if let cutoff {
                if let firstKeep = points.firstIndex(where: { $0.timestamp >= cutoff }) {
                    if firstKeep > 0 { points.removeFirst(firstKeep) }
                } else {
                    points.removeAll()
                }
            }
            let latest = points.last ?? fresh.latest.flatMap { point in (cutoff.map { point.timestamp >= $0 } ?? true) ? point : nil }
            return ChartSeries(
                key: current.key, display: fresh.display, points: points,
                latest: latest, freshness: fresh.freshness,
                expectedInterval: current.expectedInterval ?? fresh.expectedInterval
            )
        }
        let added = live.series.filter { !existingKeys.contains($0.key) }
        return ChartReading(series: merged + added)
    }

    func request(
        refs: [MetricRef], window: HistoryWindow, force: Bool, now: TimeInterval,
        provider: (([MetricRef], HistoryWindow) async -> ChartReading)?,
        fallback: @escaping @MainActor () -> AppSnapshot,
        onThrottled: (@MainActor () -> Void)? = nil,
        apply: @escaping @MainActor (ChartReading) -> Void
    ) {
        guard let provider else { return cancel() }
        let interval = Self.refreshInterval(for: window)
        if !force, interval > 0, let last = lastFetchAt, now >= last, now - last < interval {
            onThrottled?()
            return
        }
        cancel()
        lastFetchAt = now
        let requestToken = token
        task = Task { @MainActor [weak self] in
            let fetched = await provider(refs, window)
            guard !Task.isCancelled, let self, self.token == requestToken else { return }
            self.task = nil
            apply(fetched.series.isEmpty ? fallback().reading(for: refs) : fetched)
        }
    }
}

extension ModulePanelView {
    static func defaultTrendTarget(for module: PopupModule) -> PanelDetailTarget {
        if module == .disk || module == .network {
            let (metric, dirs): (MetricName, [String]) = module == .disk
                ? (BuiltinMetrics.diskIO.name, ["read", "write"])
                : (BuiltinMetrics.networkIO.name, ["transmit", "receive"])
            return PanelDetailTarget(title: title(for: metric, fallback: module.titleKey),
                                     refs: dirs.map { .local(metric, attributes: ["direction": $0]) },
                                     scaleMaximum: nil, chart: .mirroredBars(.centered))
        }
        return PanelDetailTarget(title: title(for: module.primaryMetricName, fallback: module.titleKey),
                                 refs: [.local(module.primaryMetricName)], scaleMaximum: module == .sensors ? 100 : nil, chart: .bars)
    }
    static func title(for name: MetricName, fallback: LocalizationKey) -> String {
        BuiltinMetrics.display(for: name).map { L10n.shared.text($0.shortTitle ?? $0.title) } ?? L10n.shared.text(fallback)
    }

    func buildTrendViewport() {
        let viewport = HistoryPanelView(
            title: L10n.shared.text(model.module.titleKey), reading: ChartReading(), window: trendWindow,
            scaleMaximum: nil, chart: .bars, cardHeight: DS.Metrics.moduleTrendViewportHeight, honorsFreshness: true,
            rangeAvailability: { [weak self] in self?.historyWindowAvailability?($0) ?? true }
        )
        viewport.showsHeaderReading = true
        viewport.setAccessibilityLabel(L10n.shared.text("popup.trend.accessibility"))
        viewport.onWindowChange = { [weak self] window in
            guard let self else { return }
            self.trendWindow = window
            self.onTrendWindowChange?(window)
            self.requestTrend(force: true)
        }
        addSubview(viewport)
        trendViewport = viewport
        applyTrend(Self.defaultTrendTarget(for: model.module))
    }
    func configureTrend(
        provider: (([MetricRef], HistoryWindow) async -> ChartReading)?, availability: ((HistoryWindow) -> Bool)?,
        window: HistoryWindow? = nil, onWindowChange: ((HistoryWindow) -> Void)? = nil
    ) {
        (historyProvider, historyWindowAvailability) = (provider, availability)
        trendViewport?.refreshRangeAvailability()
        if let window {
            trendWindow = window
            trendViewport?.historyWindow = window
        }
        if let onWindowChange { self.onTrendWindowChange = onWindowChange }
        requestTrend(force: true)
    }
    func applyTrend(_ target: PanelDetailTarget) {
        trendTarget = target
        guard let viewport = trendViewport else { return }
        (viewport.scaleMaximum, viewport.chart, viewport.reading) = (target.scaleMaximum, target.chart, snapshot.reading(for: target.refs))
        _ = syncTrendViewportChrome(includeTitle: true)
    }
    @discardableResult
    func syncTrendViewportChrome(includeTitle: Bool = false, forceRedraw: Bool = false) -> Bool {
        guard let viewport = trendViewport else { return false }
        let scaleHeader = trendTarget.flatMap(PopupPanels.scaleHeaderText(for:)), showsTotals = trendTarget?.showsDiskTotals ?? false
        if includeTitle, let target = trendTarget { viewport.title = target.title }
        if viewport.scaleHeaderText != scaleHeader { viewport.scaleHeaderText = scaleHeader }
        viewport.unavailableReasonText = trendTarget.flatMap(reason(for:))
        let totals = showsTotals ? snapshot.liveDiskByteTotals : nil
        if forceRedraw || viewport.byteTotals != totals { viewport.byteTotals = totals }
        let resized = viewport.showsDiskTotals != showsTotals
        if resized {
            viewport.showsDiskTotals = showsTotals
            if inlineCard == nil { viewport.frame = NSRect(x: 0, y: 0, width: bounds.width, height: trendViewportHeight) }
            invalidateRows()
            (needsLayout, needsDisplay) = (true, true)
            onSizeChange?()
        }
        if forceRedraw { viewport.needsDisplay = true }
        return resized
    }
    private func selectTrend(_ target: PanelDetailTarget) {
        applyTrend(target)
        requestTrend(force: true)
    }
    func reason(for target: PanelDetailTarget) -> String? { snapshot.unavailableText(for: target.refs) }

    func refreshLocalization() {
        invalidateRows()
        if let target = lockedTrend ?? trendTarget {
            let updated = relocalizedTarget(target)
            if lockedTrend != nil { lockedTrend = updated }
            trendTarget = updated
        }
        syncTrendViewportChrome(includeTitle: true, forceRedraw: true)
        trendViewport?.refreshRangeAvailability()
        _ = refreshInlineCard()
        rebuildAccessibilityRows()
        markForDisplayRecursively()
    }
    private func relocalizedTarget(_ target: PanelDetailTarget) -> PanelDetailTarget {
        if let row = lockedRow, rows.indices.contains(row),
           let rowTarget = detailTarget(row: row, line: nil), rowTarget.refs == target.refs { return rowTarget }
        let defaultTarget = Self.defaultTrendTarget(for: model.module)
        if defaultTarget.refs == target.refs, defaultTarget.chart == target.chart { return defaultTarget }
        var updated = target
        if let ref = target.refs.first, ref.attributes?["sensor"] == nil {
            if ref.name == BuiltinMetrics.cpuCoreUtilization.name, let index = ref.attributes?["cpu"].flatMap(Int.init) {
                updated.title = L10n.shared.text("panel.core.numbered", count: index + 1)
            } else if let base = BuiltinMetrics.display(for: ref.name) {
                let resolved = SnapshotBuilder.display(for: base, attributes: ref.attributes ?? [:])
                updated.title = L10n.shared.text(resolved.shortTitle ?? resolved.title)
            }
        }
        return updated
    }
    func cancelTrend() { trendFetcher.cancel() }
    func requestTrend(force: Bool = true) {
        guard showsTrendViewport, let target = trendTarget else { return cancelTrend() }
        let window = trendWindow
        trendFetcher.request(
            refs: target.refs, window: window, force: force, now: now(), provider: historyProvider,
            fallback: { [weak self] in self?.snapshot ?? .empty },
            onThrottled: { [weak self] in
                guard let self, self.trendTarget?.refs == target.refs, let viewport = self.trendViewport else { return }
                viewport.reading = HistoryFetchScheduler.mergingLiveTail(self.snapshot.reading(for: target.refs), into: viewport.reading, window: window)
                viewport.unavailableReasonText = self.reason(for: target)
            }
        ) { [weak self] reading in
            guard let self, self.trendTarget?.refs == target.refs else { return }
            self.trendViewport?.reading = reading
            self.trendViewport?.unavailableReasonText = self.reason(for: target)
        }
    }
    func showDefaultTrend(refresh: Bool = false) {
        let target = Self.defaultTrendTarget(for: model.module)
        if target != trendTarget { selectTrend(target) }
        else if refresh {
            trendViewport?.unavailableReasonText = reason(for: target)
            requestTrend(force: true)
        }
    }
    func previewTrend(_ target: PanelDetailTarget?) {
        guard showsTrendViewport, lockedTrend == nil, inlineCard == nil else { return }
        guard let target, !target.refs.isEmpty else { return showDefaultTrend() }
        if target != trendTarget { selectTrend(target) }
    }
    func toggleSensorGroupIfHeader(row index: Int, line: Int?, toggleFocusedWhenNil: Bool) -> Bool {
        guard case .sensorGroups(let groups) = rows[index].content else { return false }
        if let line {
            let lines = sensorGroupLines(groups)
            guard lines.indices.contains(line), lines[line].member == nil else { return false }
            toggleSensorGroup(lines[line].group.id)
            return true
        }
        guard toggleFocusedWhenNil else { return false }
        if let target = groups.first(where: { expandedSensorGroups.contains($0.id) }) ?? groups.first { toggleSensorGroup(target.id) }
        return true
    }
    func activateDetail(row index: Int, line: Int? = nil) {
        guard rows.indices.contains(index) else { return }
        let toggled = toggleSensorGroupIfHeader(row: index, line: line, toggleFocusedWhenNil: true)
        guard !toggled, showsTrendViewport else { return }
        guard let target = detailTarget(row: index, line: line) else {
            if hasLockedTrend { resetTrend() }
            return
        }
        if let card = inlineCard(for: target) { return toggleInline(card, row: index, target: target) }
        guard !target.refs.isEmpty else { return }
        if lockedTrend == target { return resetTrend() }
        hideInline()
        (lockedTrend, lockedRow) = (target, index)
        setHighlighted(row: index, line: line)
        selectTrend(target)
        needsDisplay = true
    }
    func resetTrend() {
        guard hasLockedTrend else { return }
        let wasInline = inlineCard != nil
        (lockedTrend, lockedRow) = (nil, nil)
        hideInline()
        showDefaultTrend(refresh: wasInline)
        needsDisplay = true
    }
    var hasLockedTrend: Bool { lockedTrend != nil || inlineCard != nil }

    func toggleInline(_ card: NSView, row: Int, target: PanelDetailTarget) {
        if inlineRow == row { return resetTrend() }
        hideInline(notify: false)
        (lockedTrend, lockedRow) = (nil, row)
        cancelTrend()
        trendViewport?.isHidden = true
        card.frame = NSRect(x: 0, y: 0, width: bounds.width, height: card.frame.height)
        (inlineHeight, inlineCard, inlineTarget, inlineRow) = (card.frame.height, card, target, row)
        addSubview(card)
        (needsLayout, needsDisplay) = (true, true)
        onSizeChange?()
    }
    func hideInline(notify: Bool = true) {
        guard inlineCard != nil else { return }
        inlineCard?.removeFromSuperview()
        (inlineCard, inlineTarget, inlineRow, inlineHeight) = (nil, nil, nil, 0)
        trendViewport?.isHidden = false
        needsLayout = true
        if notify { onSizeChange?() }
    }
    private func inlineCard(for target: PanelDetailTarget) -> NSView? {
        let frame = NSRect(x: 0, y: 0, width: bounds.width, height: 0)
        guard let card: NSView = target.interface != nil ? InterfaceCardView(frame: frame)
            : target.mountPoint != nil ? VolumeCardView(frame: frame)
            : target.isUptime ? UptimeCardView(frame: frame) : nil else { return nil }
        card.frame.size.height = updateInlineCard(card, target: target, live: false)
        return card
    }
    @discardableResult
    func refreshInlineCard() -> Bool {
        guard let card = inlineCard, let target = inlineTarget else { return false }
        let height = updateInlineCard(card, target: target, live: true)
        guard height != inlineHeight else { return false }
        (inlineHeight, card.frame.size.height, needsLayout) = (height, height, true)
        onSizeChange?()
        return true
    }
    private func updateInlineCard(_ card: NSView, target: PanelDetailTarget, live: Bool) -> CGFloat {
        switch card {
        case let volume as VolumeCardView:
            guard let mount = target.mountPoint else { return card.frame.height }
            volume.update(usage: live ? Self.volumeUsage(in: snapshot, mount: mount) : target.usage, mountPoint: mount, showPurgeable: (settings ?? .default(for: .disk)).showPurgeable)
            return VolumeCardView.preferredSize.height
        case let iface as InterfaceCardView:
            guard let info = target.interface else { return card.frame.height }
            iface.update(interface: live ? snapshot.liveNetwork?.interfaces.first { $0.name == info.name } : info)
            return iface.measuredHeight
        case let uptime as UptimeCardView:
            uptime.update(bootTime: snapshot.bootTime)
            return uptime.measuredHeight
        default: return card.frame.height
        }
    }
}
