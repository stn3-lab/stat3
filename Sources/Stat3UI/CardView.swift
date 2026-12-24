import AppKit
import Stat3Charts
import Stat3Model
import Stat3Sources

/// One popup card shell owning chrome, hover/selection wash, and accessibility. Every card renders
/// its body uniformly through `CardCanvasView`.
@MainActor
final class CardView: FlippedLeafView {
    let card: Card, binding: ChartBinding
    var onPress: (() -> Void)?
    private let titleLabel = NSTextField(labelWithString: ""), canvas: CardCanvasView

    var isHovered = false { didSet { if isHovered != oldValue { needsDisplay = true } } }
    var drawsSurface = true { didSet { if drawsSurface != oldValue { needsDisplay = true } } }
    var isSelected = false { didSet { if isSelected != oldValue { needsDisplay = true } } }
    var cardWidth: CGFloat { DS.Metrics.popupWidth }

    var keyboardFocusRing = false {
        didSet {
            wantsLayer = true
            layer?.cornerRadius = DS.Metrics.cardCornerRadius
            layer?.borderWidth = keyboardFocusRing ? 2 : 0
            updateFocusRingColor()
        }
    }

    var reservesHeaderTrailingClearance = false {
        didSet {
            guard reservesHeaderTrailingClearance != oldValue else { return }
            canvas.reservesHeaderTrailingClearance = reservesHeaderTrailingClearance
            needsLayout = true
        }
    }

    var cardHeight: CGFloat { (card.height ?? Self.shapeHeight(for: card)) + canvas.batteryRowHeight }

    private var isSingleChart: Bool { if case .chart = card.layout { true } else { false } }

    static func shapeHeight(for card: Card) -> CGFloat {
        switch card.layout {
        case .row(let children, _) where !children.isEmpty && children.allSatisfy(\.isRing): 88
        case .volumeList: 84
        case .bandwidth: 100
        default:
            switch card.primaryChart?.chart {
            case .ring, .ringGroup: 112
            case .sparkline: 84
            case .line, .stackedBars, .mirroredBars, .detailCard, .bars, .value: 100
            default: 96
            }
        }
    }

    init(card: Card) {
        self.card = card
        binding = card.primaryChart ?? ChartBinding(chart: .value, metrics: [], title: card.title)
        let preferredRingSide: CGFloat? = if case .chart = card.layout {
            (binding.metrics.first?.name.rawValue ?? "").contains("memory") ? DS.Metrics.largeRing : DS.Metrics.sensorRing
        } else { nil }
        canvas = CardCanvasView(card: card, preferredRingSide: preferredRingSide)
        super.init(frame: .zero)
        wantsLayer = true
        setAccessibilityElement(true)
        setAccessibilityRole(.group)
        (titleLabel.font, titleLabel.textColor, titleLabel.lineBreakMode, titleLabel.isHidden) = (DS.Font.cardTitle, DS.Color.label, .byTruncatingTail, !isSingleChart || binding.chart == .ringGroup)
        [titleLabel, canvas].forEach(addSubview)
    }

    convenience init(binding: ChartBinding) { self.init(card: .singleChart(binding)) }
    override func accessibilityPerformPress() -> Bool {
        guard let onPress else { return false }
        onPress()
        return true
    }

    override func draw(_ dirtyRect: NSRect) {
        guard drawsSurface, isHovered || isSelected else { return }
        let dx = DS.Metrics.popupCardGap, dy = DS.Metrics.popupCardGap / 2
        let plate = NSRect(x: bounds.minX + dx, y: bounds.minY + dy, width: max(0, bounds.width - dx * 2), height: max(0, bounds.height - dy * 2))
        if plate.width > 0, plate.height > 0 { fillRounded(plate, radius: DS.Metrics.cardCornerRadius, color: DS.Color.cardHoverFill) }
    }

    override func layout() {
        let inset = DS.Metrics.popupInset, trailing = reservesHeaderTrailingClearance ? DS.Metrics.popupRemoveBadgeSize + DS.Metrics.popupRemoveBadgeInset : 0
        (titleLabel.frame, titleLabel.alignment) = (mirror(NSRect(x: inset, y: 8, width: max(0, bounds.width - inset * 2 - trailing), height: 16)), TextDraw.leadingAlignment(isRTL: isRTL))
        canvas.frame = !isSingleChart ? bounds : binding.chart == .ringGroup
            ? NSRect(x: bounds.minX + inset, y: bounds.minY + inset, width: max(0, bounds.width - inset * 2), height: max(0, bounds.height - inset * 2))
            : NSRect(x: inset, y: 28, width: max(0, bounds.width - inset * 2), height: max(0, bounds.height - 36))
    }

    func update(_ snapshot: AppSnapshot, diskSettings: ModulePanelSettings? = nil) {
        let resolvedTitle = snapshot.resolvedTitle(explicit: card.title ?? binding.title, reading: snapshot.reading(for: binding.metrics), ref: binding.metrics.first)
        titleLabel.stringValue = resolvedTitle
        setAccessibilityLabel(speechLabel(title: resolvedTitle, snapshot: snapshot))
        canvas.update(snapshot, diskSettings: diskSettings)
    }

    private func updateFocusRingColor() { withAppearance { layer?.borderColor = keyboardFocusRing ? DS.Color.data(.accent).withAlphaComponent(0.9).cgColor : nil } }
    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        updateFocusRingColor()
        needsDisplay = true
    }
    func refreshTheme() {
        updateFocusRingColor()
        markForDisplayRecursively()
    }

    private func speechLabel(title: String, snapshot: AppSnapshot) -> String {
        let leaves = card.layout.leaves
        let compositions = leaves.compactMap { if case .ring(let leaf) = $0 { leaf.composition } else { nil } }
        let compositionRefs = Set(compositions.map(\.metric))
        var seen = Set<SeriesKey>()
        var values = snapshot.reading(for: card.layout.metricRefs.filter { !compositionRefs.contains($0) }).series
            .filter { seen.insert($0.key).inserted }
            .map { "\(L10n.shared.text($0.display.title)) \(ReadingText.value(for: $0))" }
        values += compositions.flatMap { comp -> [String] in
            let reading = snapshot.reading(for: [comp.metric])
            return (reading.series.first?.display.components ?? []).compactMap { component in
                guard let series = componentSeries(in: reading, key: component.key), availableValue(series) != nil else { return nil }
                return "\(L10n.shared.text(component.title)) \(ReadingText.value(for: series))"
            }
        }
        if snapshot.battery != nil, leaves.contains(.battery) {
            let text = snapshot.liveBattery.map(BatteryLeafView.rowText) ?? MetricFormatter.missing
            values.append("\(L10n.shared.text("popup.power.battery")) \(text)")
        }
        let body = values.isEmpty ? MetricFormatter.missing : values.joined(separator: " · ")
        return L10n.shared.text("popup.card.accessibility", title, body)
    }
}

extension AppSnapshot {
    /// Shared title resolution across popup cards, metric drill-downs, settings previews, and strips.
    @MainActor
    func resolvedTitle(
        explicit: DisplayText? = nil, reading: ChartReading? = nil, ref: MetricRef?,
        preferShort: Bool = false, preferDisplayOverExplicit: Bool = false, fallback: String = ""
    ) -> String {
        let pick: (MetricDisplay) -> DisplayText = { preferShort ? ($0.shortTitle ?? $0.title) : $0.title }
        let display = reading?.primary.map { pick($0.display) }
        let preferredDisplay = (preferDisplayOverExplicit && ref.map { display != .literal($0.name.rawValue) } == true) ? display : nil
        let refFallback: () -> DisplayText? = {
            ref.map { r in
                declarations.lazy.filter { $0.isInstallable && $0.source == r.source }.flatMap(\.metrics).first { $0.name == r.name }?.displayTitle
                    ?? BuiltinMetrics.display(for: r.name).map(pick) ?? .literal(r.name.rawValue)
            }
        }
        guard let chosen = preferredDisplay ?? explicit ?? display ?? refFallback() else { return fallback }
        let base = L10n.shared.text(chosen)
        return ref.map { disambiguatedTitle(base, for: $0) } ?? base
    }

    private func live<T>(_ value: T?, gating names: [MetricName]) -> T? {
        guard let value else { return nil }
        let series = reading(for: names.map { .local($0) }).series
        return (series.isEmpty || series.contains(where: \.isAvailable)) ? value : nil
    }
    var liveBattery: BatteryStatus? { live(battery, gating: [BuiltinMetrics.batteryLevel.name, BuiltinMetrics.batteryPower.name]) }
    var liveVolumeActivity: [String: VolumeActivity] {
        volumeActivity.isEmpty ? [:] : (live(volumeActivity, gating: [
            BuiltinMetrics.diskIO.name, BuiltinMetrics.diskVolumeUtilization.name, BuiltinMetrics.diskVolumeAvailable.name, BuiltinMetrics.diskVolumeUsed.name,
        ]) ?? [:])
    }
    var liveDiskByteTotals: DiskByteTotals? { live(diskByteTotals, gating: [BuiltinMetrics.diskIO.name]) }
    var liveNetwork: NetworkDetails? { live(network, gating: [BuiltinMetrics.networkIO.name, BuiltinMetrics.networkInterfaceIO.name]) }
}
