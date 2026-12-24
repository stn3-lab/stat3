import AppKit
import Stat3Charts
import Stat3Model
import Stat3Sources

/// Draws the whole status item: every element in user order inside one image so widths stay
/// stable and colours remain under our control.
@MainActor
enum MenuBarStrip {
    static let defaultRowGap: CGFloat = 6
    private static let font = DS.Font.menuBar, graphWidth: CGFloat = 40, compactGraphWidth: CGFloat = 30
    private static let glyphGraphWidth: CGFloat = 16, symbolWidth: CGFloat = 15, maxCoresWidth: CGFloat = 60, lineColumns = 60

    static let memoryMetrics: Set<MetricName> = [
        BuiltinMetrics.memoryUtilization.name, BuiltinMetrics.memoryPressure.name, BuiltinMetrics.memoryComposition.name,
        BuiltinMetrics.memoryUsed.name, BuiltinMetrics.memoryLimit.name,
    ]
    static let gpuMetrics: Set<MetricName> = [BuiltinMetrics.gpuUtilization.name, BuiltinMetrics.gpuMemoryUtilization.name, BuiltinMetrics.gpuMemoryUsed.name]
    static let networkMetrics: Set<MetricName> = [BuiltinMetrics.networkIO.name, BuiltinMetrics.networkInterfaceIO.name]

    static func ink(_ role: ColorRole, monochrome: Bool = false) -> NSColor { monochrome ? ColorTheme.monochrome.color(for: role) : DS.Color.data(role) }
    struct ResolvedCell: Equatable { let cell: Cell, width: CGFloat }

    /// One card's element computed once per tick, caching each presentation's resolved cell and width on demand.
    @MainActor
    final class MeasuredCard {
        let card: Card, binding: ChartBinding, mode: MenuBarMode, element: Element
        private(set) var cache: [MenuBarPresentation: ResolvedCell]
        var fullWidth: CGFloat { element.width }

        init(card: Card, binding: ChartBinding, mode: MenuBarMode, element: Element) {
            (self.card, self.binding, self.mode, self.element) = (card, binding, mode, element)
            cache = [.full: ResolvedCell(cell: element.resolvedCell, width: element.width)]
        }
        var widths: [MenuBarPresentation: CGFloat] { Dictionary(uniqueKeysWithValues: MenuBarPresentation.allCases.map { ($0, resolved(for: $0).width) }) }
        func resolved(for presentation: MenuBarPresentation) -> ResolvedCell {
            if let hit = cache[presentation] { return hit }
            let cell = element.cell(for: presentation), entry = ResolvedCell(cell: cell, width: cell.width)
            cache[presentation] = entry
            return entry
        }
    }

    static func modeChoices(for card: Card, snapshot: AppSnapshot) -> [MenuBarMode] {
        card.primaryChart.map { MenuBarModeCatalog.choices(for: $0.metrics, descriptors: snapshot.descriptors, hasHistory: bindingSeries(for: $0, snapshot: snapshot).hasHistory) } ?? []
    }
    /// Computes each card's element once and measures its preferred `.full` width.
    static func measure(cards: [Card], modes: [String: MenuBarMode] = [:], options: [String: MenuBarOptions] = [:],
                        snapshot: AppSnapshot, monochrome: Bool = false) -> [MeasuredCard] {
        cards.compactMap { card in
            guard let binding = card.primaryChart else { return nil }
            let (rawSeries, hasHistory) = bindingSeries(for: binding, snapshot: snapshot)
            let choices = MenuBarModeCatalog.choices(for: binding.metrics, descriptors: snapshot.descriptors, hasHistory: hasHistory)
            let mode = MenuBarModeCatalog.resolved(stored: modes[card.id.uuidString], chart: binding.chart, choices: choices)
            return MeasuredCard(card: card, binding: binding, mode: mode, element: element(
                for: binding, options: options[card.id.uuidString] ?? .default, snapshot: snapshot,
                mode: mode, presentation: .full, monochrome: monochrome, preloadedSeries: rawSeries
            ))
        }
    }
    static func cellRect(for cell: Cell, originX x: CGFloat, width: CGFloat, layout: CGFloat, height: CGFloat) -> NSRect {
        let anchorsTrailing: Bool = switch cell {
        case .text(_, .right), .bandwidth, .activity: true
        case .graph(_, _, .some, _, _), .cores(_, .some, _, _), .dial(_, _, .some, _, _): true
        default: false
        }
        return NSRect(x: x, y: 0, width: anchorsTrailing ? max(width, layout) : width, height: height)
    }

    static func image(measured: [MeasuredCard], gap: CGFloat = defaultRowGap, presentations: [UUID: MenuBarPresentation] = [:],
                      reservedWidths: [UUID: CGFloat] = [:], monochrome: Bool = false) -> NSImage? {
        let drawable: [(cell: Cell, width: CGFloat, layout: CGFloat)] = measured.compactMap { item in
            let presentation = presentations[item.card.id] ?? .full
            guard presentation.isVisible else { return nil }
            let resolved = item.resolved(for: presentation)
            return (resolved.cell, resolved.width, ceil(max(reservedWidths[item.card.id] ?? 0, resolved.width)))
        }
        guard !drawable.isEmpty else { return nil }
        let rowGap = max(0, gap), height: CGFloat = 18
        let width = ceil(drawable.reduce(0) { $0 + $1.layout } + rowGap * CGFloat(max(0, drawable.count - 1)))
        guard width > 0 else { return nil }
        return NSImage(size: NSSize(width: width, height: height), flipped: false) { _ in
            MainActor.assumeIsolated {
                NSGraphicsContext.current?.imageInterpolation = .high
                var x: CGFloat = 0
                for part in drawable {
                    draw(cell: part.cell, in: cellRect(for: part.cell, originX: x, width: part.width, layout: part.layout, height: height), monochrome: monochrome)
                    x += part.layout + rowGap
                }
            }
            return true
        }
    }
    static func image(cards: [Card], modes: [String: MenuBarMode] = [:], options: [String: MenuBarOptions] = [:], snapshot: AppSnapshot,
                      gap: CGFloat = defaultRowGap, presentations: [UUID: MenuBarPresentation] = [:], reservedWidths: [UUID: CGFloat] = [:], monochrome: Bool = false) -> NSImage? {
        image(measured: measure(cards: cards.filter { (presentations[$0.id] ?? .full).isVisible }, modes: modes, options: options, snapshot: snapshot, monochrome: monochrome),
              gap: gap, presentations: presentations, reservedWidths: reservedWidths, monochrome: monochrome)
    }

    static func fraction(_ value: Double, format: MetricFormat) -> CGFloat? {
        guard value.isFinite else { return nil }
        switch format {
        case .ratio: return unitClamp(CGFloat(value))
        case .percent: return unitClamp(CGFloat(value / 100))
        default: return nil
        }
    }
    static func fraction(for series: ChartSeries, descriptor: MetricDescriptor? = nil) -> CGFloat? {
        if case .bytes = series.display.format { return nil }
        return RingScale.fraction(for: series, descriptor: descriptor).map { CGFloat($0) }
    }
    enum GraphStyle: Equatable { case area, bars }
    enum ActivityKind { case network, disk }

    /// One stacked layer of a menu-bar graph; unbounded gauges auto-scale against `historyMax`.
    struct Layer: Equatable {
        let points: [ChartPoint], colorRole: ColorRole, format: MetricFormat, fullScale: Double?, historyMax: Double?
        init(points: [ChartPoint], format: MetricFormat = .ratio(fractionDigits: 0), fullScale: Double? = nil, colorRole: ColorRole = .primary) {
            (self.points, self.colorRole, self.format, self.fullScale) = (points, colorRole, format, fullScale)
            historyMax = points.lazy.map(\.value).filter(\.isFinite).max()
        }
    }

    /// Single source of truth for a cell's presentation step: drives measurement, visual diffing, and drawing.
    enum Cell: Equatable {
        case empty, text(String, NSTextAlignment), twoRows(String, String)
        case symbol(String, active: Bool, trailing: String?, width: CGFloat), dot(active: Bool, diameter: CGFloat)
        case graph(GraphStyle, width: CGFloat, trailing: String?, mirrored: Bool, layers: [Layer])
        case bandwidth(up: String, down: String, arrows: Bool), cores(width: CGFloat, trailing: String?, colorRole: ColorRole, cores: [Double])
        case meter(label: String?, compact: Bool, ratio: CGFloat?, colorRole: ColorRole)
        case dial(filled: Bool, diameter: CGFloat, trailing: String?, ratio: CGFloat?, colorRole: ColorRole)
        case activity(up: String?, down: String?, compact: Bool, colorRole: ColorRole, upActive: Bool?, downActive: Bool?)

        fileprivate var trailingLayout: (text: String, after: CGFloat, gap: CGFloat, alignment: NSTextAlignment)? {
            switch self {
            case .symbol(_, _, let t?, let w): (t, w, 3, .left)
            case .graph(_, let w, let t?, _, _), .cores(let w, let t?, _, _): (t, w, 0, .right)
            case .dial(_, _, let t?, _, _): (t, 17, 0, .right)
            default: nil
            }
        }

        @MainActor
        var width: CGFloat {
            if let trailing = trailingLayout { return trailing.after + trailing.gap + textWidth(trailing.text) }
            return switch self {
            case .empty: 0
            case .text(let s, _): textWidth(s)
            case .twoRows(let a, let b): max(textWidth(a), textWidth(b))
            case .symbol(_, _, _, let w), .dot(_, let w), .graph(_, let w, _, _, _), .cores(let w, _, _, _), .dial(_, let w, _, _, _): w
            case .bandwidth(let u, let d, let a): max(compactGraphWidth + 12, max(textWidth(u), textWidth(d)) + (a ? 9 : 0))
            case .meter(let l, _, _, _): l.map { textWidth($0) + 11 } ?? 6
            case .activity(let u, let d, let c, _, _, _):
                if let u, let d { max(c ? 30 : 46, textWidth(u) + 10, textWidth(d) + 10) } else { c ? 6 : 10 }
            }
        }
    }

    @MainActor
    struct Element {
        let mode: MenuBarMode, rendersAs: MenuBarMode
        fileprivate(set) var width: CGFloat = 0, resolvedCell: Cell = .empty
        let readout, label: String
        fileprivate let symbol: String, mirrored: Bool, colorRole: ColorRole, rateOptions: NetworkMenuBarOptions?
        let ratio: CGFloat?, layers: [Layer], cores: [Double]
        let network: NetworkDetails?, uploadBytes, downloadBytes, activityThreshold: Double?
        let activityKind: ActivityKind?, used, free: String?
        var showArrows: Bool { rateOptions?.showArrows ?? true }

        private func transferReadout(_ bytes: Double?, compact: Bool = false) -> String {
            let value = formatRate(bytes, options: rateOptions) ?? MetricFormatter.missing
            return compact ? shortReading(value) : value
        }
        func cell(for step: MenuBarPresentation) -> Cell {
            guard step != .hidden else { return .empty }
            let (compact, full, icon, abbr) = (step == .compact, step == .full, step == .iconOnly, step == .abbreviated)
            let stripped = abbreviatedText(readout), fallbackSymbol = Cell.symbol(symbol, active: true, trailing: nil, width: symbolWidth)
            let connected = network?.connected ?? []
            switch rendersAs {
            case .networkStatus: return .dot(active: !connected.isEmpty, diameter: icon ? 12 : 14)
            case .wifiStatus: return .symbol("wifi", active: connected.contains(where: \.isWiFi), trailing: nil, width: 14)
            case .vpnStatus: return .symbol("lock.fill", active: connected.contains(where: \.isVPN), trailing: nil, width: 14)
            case .icon: return .symbol(symbol, active: true, trailing: icon ? nil : (full ? readout : stripped), width: symbolWidth)
            case .bandwidth where abbr: return .text("\(shortReading(transferReadout(downloadBytes)))↓", .right)
            case .label where abbr: return .text(String(label.prefix(3)), .left)
            case .usedFree where abbr: return .text((used ?? MetricFormatter.missing).replacingOccurrences(of: " ", with: ""), .right)
            case _ where abbr: return .text(stripped, .right)
            case .graph, .history:
                return .graph(rendersAs == .graph ? .bars : .area, width: full ? graphWidth : (compact ? compactGraphWidth : glyphGraphWidth), trailing: full ? readout : nil, mirrored: mirrored, layers: layers)
            case .cores: return .cores(width: min(maxCoresWidth, 3 * CGFloat(max(1, cores.count))), trailing: full ? readout : nil, colorRole: colorRole, cores: cores)
            case .bar, .labeledBar: return .meter(label: full && rendersAs == .labeledBar ? label : nil, compact: icon, ratio: ratio, colorRole: colorRole)
            case .pie, .circular: return .dial(filled: rendersAs == .pie, diameter: icon ? 12 : 14, trailing: full ? readout : nil, ratio: ratio, colorRole: colorRole)
            case _ where icon: return fallbackSymbol
            case .bandwidth: return .bandwidth(up: transferReadout(uploadBytes, compact: compact), down: transferReadout(downloadBytes, compact: compact), arrows: showArrows)
            case .label: return .text(label, .left)
            case .labeledValue: return full ? .twoRows(label, readout) : .text(readout, .right)
            case .value: return .text(readout, .right)
            case .usedFree:
                return .twoRows(L10n.shared.text("menubar.usedFree.used", compact ? shortReading(used) : (used ?? MetricFormatter.missing)),
                                L10n.shared.text("menubar.usedFree.free", compact ? shortReading(free) : (free ?? MetricFormatter.missing)))
            case .activity:
                let threshold = activityThreshold ?? ActivityThreshold.automatic.bytesPerSecond, showText = activityKind != .network
                return .activity(up: showText ? transferReadout(uploadBytes, compact: compact) : nil,
                                 down: showText ? transferReadout(downloadBytes, compact: compact) : nil,
                                 compact: compact, colorRole: colorRole,
                                 upActive: uploadBytes.map { $0 >= threshold }, downActive: downloadBytes.map { $0 >= threshold })
            default: return fallbackSymbol
            }
        }
    }

    static func draw(cell: Cell, in rect: NSRect, monochrome: Bool = false) {
        let tint: (ColorRole) -> NSColor = { ink($0, monochrome: monochrome) }
        switch cell {
        case .empty: break
        case .text(let text, let align): drawText(text, in: rect, alignment: align)
        case .twoRows(let top, let bottom): drawTwoRows(top: top, bottom: bottom, in: rect, alignment: .left)
        case .symbol(let name, let active, let trailing, let w):
            let iconRect = trailing != nil ? NSRect(x: rect.minX, y: rect.midY - 6, width: w, height: 13) : rect
            NSView.drawSymbol(name, in: iconRect, color: active ? DS.Color.label : DS.Color.tertiaryLabel, pointSize: 10, fitAspect: true)
        case .dot(let active, let requested):
            let d = max(2, min(requested - 6, rect.width, rect.height - 4))
            drawCircle(in: rect.centered(size: NSSize(width: d, height: d)), filled: active, color: monochrome ? tint(.primary) : DS.Color.statusOn, lineWidth: 1.5)
        case .graph(let style, let w, _, let mirrored, let layers):
            drawGraph(layers: layers, style: style, mirrored: mirrored, width: w, monochrome: monochrome, in: rect)
        case .bandwidth(let up, let down, let arrows):
            let rowHeight: CGFloat = 9, bottom = rect.midY - rowHeight, x = rect.minX + (arrows ? 7 : 0)
            if arrows {
                for (glyph, y) in [("↑", rect.midY), ("↓", bottom)] {
                    TextDraw.draw(glyph, in: NSRect(x: rect.minX, y: y, width: 7, height: rowHeight), font: DS.Font.menuBarArrow, color: DS.Color.secondaryLabel, verticallyCentered: true)
                }
            }
            drawTwoRows(top: up, bottom: down, in: NSRect(x: x, y: bottom, width: max(0, rect.maxX - x), height: rowHeight * 2), alignment: .right)
        case .cores(let w, _, let role, let cores):
            let bounds = NSRect(x: rect.minX, y: rect.minY, width: max(0, w), height: max(0, rect.height))
            guard !cores.isEmpty, bounds.width.isFinite, bounds.height.isFinite, bounds.width > 0, bounds.height > 0 else { break }
            let baseline: CGFloat = 0.5, drawable = max(0, bounds.height - baseline), columns = max(1, Int(min(bounds.width, CGFloat(cores.count))))
            let pitch = bounds.width / CGFloat(columns), barWidth = min(1.5, max(0.5, pitch * 0.6))
            tint(role).setFill()
            for col in 0..<columns {
                let start = col * cores.count / columns, end = max(start + 1, (col + 1) * cores.count / columns)
                guard let ratio = fraction(cores[start..<end].reduce(0, +) / Double(end - start), format: BuiltinMetrics.cpuCoreUtilization.display.format), ratio > 0 else { continue }
                let x = bounds.minX + CGFloat(col) * pitch
                NSRect(x: x, y: bounds.minY + baseline, width: min(barWidth, max(0, bounds.maxX - x)), height: (max(0.5, drawable * ratio) * 2).rounded() / 2).fill()
            }
            Schematic.fillRect(NSRect(x: bounds.minX, y: bounds.minY, width: bounds.width, height: baseline), color: DS.Color.tertiaryLabel)
        case .meter(let label, let compact, let ratio, let role):
            let labelW = label.map(textWidth) ?? 0, barH = max(0, compact ? min(rect.height, 12) : rect.height - 2)
            let bar = NSRect(x: rect.minX + labelW + (label == nil ? 0 : 4), y: compact ? rect.midY - barH / 2 : rect.minY + 1, width: compact ? 4 : 5, height: barH)
            if let label { drawText(label, in: NSRect(x: rect.minX, y: rect.minY, width: labelW, height: max(0, rect.height)), alignment: .left) }
            guard barH > 0 else { break }
            Schematic.rounded(bar, radius: 2, fill: DS.Color.tertiaryLabel.withAlphaComponent(0.25), stroke: nil)
            let fillH = max(0, bar.height * unitClamp(ratio ?? 0))
            if fillH > 0 { Schematic.rounded(NSRect(x: bar.minX, y: bar.minY, width: bar.width, height: fillH), radius: 2, fill: tint(role), stroke: nil) }
        case .dial(let filled, let d, _, let ratio, let role):
            let diameter = max(0, d), value = unitClamp(ratio ?? 0), color = tint(role), center = NSPoint(x: rect.minX + diameter / 2, y: rect.midY)
            if !filled {
                if diameter > 0 { NSView.drawSingleDial(center: center, diameter: diameter, fraction: Double(value), color: color, track: DS.Color.tertiaryLabel.withAlphaComponent(0.25), isFlipped: false) }
            } else if diameter / 2 - 1 > 0 {
                let radius = diameter / 2 - 1, path: NSBezierPath
                if value <= 0 || value >= 1 {
                    path = NSBezierPath(ovalIn: NSRect(x: center.x - radius, y: center.y - radius, width: radius * 2, height: radius * 2))
                } else {
                    path = NSBezierPath()
                    path.move(to: center)
                    path.appendArc(withCenter: center, radius: radius, startAngle: 90, endAngle: 90 - 360 * value, clockwise: true)
                    path.close()
                }
                if value > 0 {
                    color.withAlphaComponent(0.2).setFill()
                    path.fill()
                }
                path.lineWidth = 1
                color.setStroke()
                path.stroke()
            }
        case .activity(let up, let down, let compact, let role, let upActive, let downActive):
            let dot: CGFloat = compact ? 3 : 5
            for (y, text, active, dotColor) in [(rect.midY, up, upActive, tint(role)), (rect.minY, down, downActive, tint(.secondary))] {
                if let text { drawText(text, in: NSRect(x: rect.minX, y: y, width: max(0, rect.width - 8), height: max(0, rect.height / 2)), alignment: .right) }
                if active != nil || text == nil { drawCircle(in: NSRect(x: rect.maxX - dot - 1, y: y + 2, width: dot, height: dot), filled: active ?? false, color: dotColor, lineWidth: 1) }
            }
        }
        if let trailing = cell.trailingLayout {
            let x = trailing.after + trailing.gap
            drawText(trailing.text, in: NSRect(x: rect.minX + x, y: rect.minY, width: max(0, rect.width - x), height: max(0, rect.height)), alignment: trailing.alignment)
        }
    }

    /// One element per slot, drawn strictly from the slot's own bound references.
    static func element(
        for binding: ChartBinding, options: MenuBarOptions = .default, snapshot: AppSnapshot,
        mode: MenuBarMode? = nil, presentation: MenuBarPresentation = .full, monochrome: Bool = false, preloadedSeries: [ChartSeries]? = nil
    ) -> Element {
        let names = Set(binding.metrics.map(\.name)), isNetwork = !names.isDisjoint(with: networkMetrics), isDisk = names.contains(BuiltinMetrics.diskIO.name)
        let series: [ChartSeries]
        if isNetwork, let interface = options.network.primaryInterface {
            series = ["transmit", "receive"].compactMap { snapshot.matchingSeries(for: .local(BuiltinMetrics.networkInterfaceIO.name, attributes: ["interface": interface, "direction": $0])).first }
        } else {
            let loaded = preloadedSeries ?? bindingSeries(for: binding, snapshot: snapshot).series
            series = switch binding.metrics.compactMap({ MenuBarSource.forMetric($0.name) }).first {
            case .diskVolume: selectVolume(from: loaded, preferredMount: options.volume)
            case .temperature: options.sensor.map { sensor in loaded.filter { $0.key.attributes["sensor"] == sensor } } ?? loaded
            default: loaded
            }
        }
        let primary = series.first, resolved = mode ?? MenuBarMode.defaultMode(for: binding.chart)
        let titleRef = binding.metrics.first { BuiltinMetrics.display(for: $0.name) != nil } ?? binding.metrics.first
        let title = snapshot.resolvedTitle(explicit: binding.title, reading: ChartReading(series: series), ref: titleRef, preferShort: true, fallback: L10n.shared.text("settings.mode.value"))
        let direction: (String) -> ChartSeries? = { dir in series.first { $0.key.attributes["direction"] == dir } }
        let paired: (up: ChartSeries, down: ChartSeries)? = (isNetwork ? ("transmit", "receive") : (isDisk ? ("read", "write") : nil))
            .flatMap { up, down in direction(up).flatMap { u in direction(down).map { (u, $0) } } }
        let upload = availableValue(paired?.up ?? direction("transmit") ?? direction("read") ?? primary)
        let down = availableValue(paired?.down ?? direction("receive") ?? direction("write") ?? series.dropFirst().first)
        let seriesReadout: (Int) -> String? = { i in series.indices.contains(i) ? availableValue(series[i]).map { MetricFormatter.shared.string(value: $0, format: series[i].display.format) } : nil }
        let value = isNetwork
            ? (formatRate(down, options: options.network) ?? formatRate(upload, options: options.network) ?? MetricFormatter.missing)
            : (binding.chart == .mirroredBars ? (seriesReadout(1) ?? seriesReadout(0)) : seriesReadout(0)) ?? MetricFormatter.missing
        let isStacked = binding.chart == .stackedBars
        let availableStacked = isStacked ? series.prefix(2).filter(\.isAvailable) : []
        let stacked = isStacked ? stackedSum(availableStacked.compactMap(availableValue), expectedCount: availableStacked.count, format: availableStacked.first?.display.format) : nil
        let needsGraph = resolved == .graph || resolved == .history, needsRatio = resolved == .pie || resolved == .circular || resolved == .bar || resolved == .labeledBar
        let primaryDescriptor = primary.flatMap { snapshot.descriptors[$0.key.metric] }
        let ratio = !needsRatio ? nil : (isStacked ? stacked.flatMap { fraction($0.value, format: $0.format) } : primary.flatMap { fraction(for: $0, descriptor: primaryDescriptor) })
        let cores = resolved == .cores ? snapshot.matchingSeries(for: .local(BuiltinMetrics.cpuCoreUtilization.name)).compactMap(availableValue) : []
        let (used, free) = resolved == .usedFree ? usedFree(names: names, options: options, snapshot: snapshot) : (nil, nil)
        var layers: [Layer] = [], mirrored = false, overrideReadout: String?, usedOverrideLayers = false
        if needsGraph {
            if let override = overrideLayers(names: names, options: options, snapshot: snapshot) {
                (layers, overrideReadout, usedOverrideLayers) = (override.layers, override.readout, true)
            } else if let paired, availableValue(paired.up) != nil || availableValue(paired.down) != nil {
                (layers, mirrored) = ([makeLayer(paired.up), makeLayer(paired.down)], true)
            } else {
                layers = (isStacked ? [0, 1] : [0]).compactMap { series.indices.contains($0) && availableValue(series[$0]) != nil ? makeLayer(series[$0]) : nil }
            }
        }
        let stackedValue = (needsGraph && usedOverrideLayers)
            ? stackedSum(layers.compactMap { $0.points.last?.value }.filter(\.isFinite), expectedCount: layers.count, format: layers.first?.format)
            : stacked
        let displayValue = isStacked
            ? ((needsGraph && usedOverrideLayers ? overrideReadout : nil)
                ?? stackedValue.map { MetricFormatter.shared.string(value: $0.value, format: $0.format) } ?? MetricFormatter.missing)
            : value
        let missingShape = (needsGraph && !layers.contains { !$0.points.isEmpty }) || (resolved == .cores && cores.isEmpty)
            || (needsRatio && ratio == nil) || (resolved == .activity && !isNetwork && !isDisk)
        let colorRole = layers.first?.colorRole ?? (paired?.up ?? primary)?.display.role ?? .primary
        var built = Element(
            mode: resolved, rendersAs: missingShape && displayValue != MetricFormatter.missing ? .value : resolved,
            readout: displayValue, label: title, symbol: symbol(for: binding.metrics.first?.name, semantics: primaryDescriptor?.semantics),
            mirrored: mirrored, colorRole: colorRole, rateOptions: isNetwork ? options.network : nil,
            ratio: ratio, layers: layers, cores: cores, network: snapshot.liveNetwork, uploadBytes: upload, downloadBytes: down,
            activityThreshold: isNetwork ? options.network.activityThreshold.bytesPerSecond : (isDisk ? options.diskActivityThreshold.bytesPerSecond : nil),
            activityKind: isNetwork ? .network : (isDisk ? .disk : nil), used: used, free: free
        )
        let cell = built.cell(for: presentation)
        (built.resolvedCell, built.width) = (cell, cell.width)
        return built
    }

    private static func stackedSum(_ values: [Double], expectedCount: Int, format: MetricFormat?) -> (value: Double, format: MetricFormat)? {
        let total = values.reduce(0, +)
        guard let format, values.count == expectedCount, total.isFinite else { return nil }
        return (total, format)
    }
    private static func selectVolume(from candidates: [ChartSeries], preferredMount: String?) -> [ChartSeries] {
        if let mount = preferredMount { return candidates.filter { $0.key.attributes["mount"] == mount } }
        return candidates.first { $0.key.attributes["mount"] == "/" }.map { boot in [boot] + candidates.filter { $0.key != boot.key } } ?? candidates
    }
    private static func bindingSeries(for binding: ChartBinding, snapshot: AppSnapshot) -> (series: [ChartSeries], hasHistory: Bool) {
        var resolved: [ChartSeries] = [], hasHistory = false
        for ref in binding.metrics {
            let matching = snapshot.matchingSeries(for: ref)
            hasHistory = hasHistory || (matching.first?.points.count ?? 0) > 1
            resolved += (ref.aggregation == .single || matching.count <= 1) ? matching : snapshot.reading(for: ref).series
        }
        return (resolved, hasHistory)
    }
    private static func overrideLayers(names: Set<MetricName>, options: MenuBarOptions, snapshot: AppSnapshot) -> (layers: [Layer], readout: String?)? {
        let specs: [(BuiltinMetric, MetricAttributes)], fullScale: Double?, readout: String?
        if !names.isDisjoint(with: MenuBarModeCatalog.cpuMetricNames), options.cpuBreakdown != .automatic {
            let cpu: [BuiltinMetric] = switch options.cpuBreakdown {
            case .performanceAndEfficiencyCores: [BuiltinMetrics.cpuEfficiencyUtilization, BuiltinMetrics.cpuPerformanceUtilization]
            case .performanceCores: [BuiltinMetrics.cpuPerformanceUtilization]
            case .efficiencyCores: [BuiltinMetrics.cpuEfficiencyUtilization]
            case .userAndSystem: [BuiltinMetrics.cpuUser, BuiltinMetrics.cpuSystem]
            case .automatic: []
            }
            let overall = options.cpuBreakdown == .performanceAndEfficiencyCores ? ReadingText.value(for: availableSeries(BuiltinMetrics.cpuUtilization, in: snapshot)) : nil
            (specs, fullScale, readout) = (cpu.map { ($0, [:]) }, nil, overall)
        } else if !names.isDisjoint(with: memoryMetrics), options.memoryDisplay != .automatic {
            if options.memoryDisplay == .appWiredCompressed {
                guard let total = availableSeries(BuiltinMetrics.memoryLimit, in: snapshot)?.latest?.value, total > 0 else { return nil }
                (specs, fullScale, readout) = (["app", "wired", "compressed"].map { (BuiltinMetrics.memoryComposition, ["state": $0]) }, total, nil)
            } else {
                (specs, fullScale, readout) = ([(options.memoryDisplay == .pressure ? BuiltinMetrics.memoryPressure : BuiltinMetrics.memoryUtilization, [:])], nil, nil)
            }
        } else if !names.isDisjoint(with: gpuMetrics), options.gpuDisplay != .automatic {
            (specs, fullScale, readout) = ([(options.gpuDisplay == .processor ? BuiltinMetrics.gpuUtilization : BuiltinMetrics.gpuMemoryUtilization, [:])], nil, nil)
        } else { return nil }
        let chosen = specs.compactMap { availableSeries($0.0, attributes: $0.1, in: snapshot) }
        return chosen.count == specs.count ? (chosen.map { makeLayer($0, fullScale: fullScale) }, readout) : nil
    }
    private static func makeLayer(_ series: ChartSeries, fullScale: Double? = nil) -> Layer { Layer(points: availableValue(series) != nil ? Array(series.points.suffix(120)) : [], format: series.display.format, fullScale: fullScale, colorRole: series.display.role) }
    private static func availableSeries(_ metric: BuiltinMetric, attributes: MetricAttributes = [:], in snapshot: AppSnapshot) -> ChartSeries? { snapshot.matchingSeries(for: .local(metric.name, attributes: attributes)).first.flatMap { availableValue($0) != nil && !$0.points.isEmpty ? $0 : nil } }
    private static func formatRate(_ bytes: Double?, options: NetworkMenuBarOptions?) -> String? { bytes.map { b in options.map { MetricFormatter.shared.rate(b, decimals: $0.decimals, units: $0.units) } ?? MetricFormatter.shared.string(value: b, format: .bytesPerSecond) } }
    private static func usedFree(names: Set<MetricName>, options: MenuBarOptions, snapshot: AppSnapshot) -> (used: String?, free: String?) {
        let fmt = MetricFormatter.shared
        func latest(_ metric: BuiltinMetric, attributes: MetricAttributes = [:]) -> (Double, MetricFormat)? { availableSeries(metric, attributes: attributes, in: snapshot).flatMap { s in availableValue(s).map { ($0, s.display.format) } } }
        if names.contains(where: { MenuBarSource.forMetric($0) == .diskVolume }) {
            guard let target = selectVolume(from: snapshot.matchingSeries(for: .local(BuiltinMetrics.diskVolumeUsed.name)).filter { availableValue($0) != nil }, preferredMount: options.volume).first,
                  let usedVal = availableValue(target), let freeVal = latest(BuiltinMetrics.diskVolumeAvailable, attributes: target.key.attributes["mount"].map { ["mount": $0] } ?? [:])
            else { return (nil, nil) }
            return (fmt.string(value: usedVal, format: target.display.format), fmt.string(value: freeVal.0, format: freeVal.1))
        }
        if !names.isDisjoint(with: memoryMetrics), let used = latest(BuiltinMetrics.memoryUsed), let limit = latest(BuiltinMetrics.memoryLimit), (limit.0 - used.0).isFinite {
            return (fmt.string(value: used.0, format: used.1), fmt.string(value: max(0, limit.0 - used.0), format: used.1))
        }
        return (nil, nil)
    }

    static func symbol(for name: MetricName?, semantics: MetricSemantics? = nil) -> String {
        let raw = name?.rawValue ?? ""
        let rules: [([String], MetricSemantics?, String)] = [
            (["temperature"], .temperature, "thermometer"), (["fan"], nil, "fanblades"), (["power", "battery"], .power, "bolt.fill"),
            (["memory"], .memory, "memorychip"), (["gpu"], nil, "display"), (["cpu"], nil, "cpu"),
            (["disk", "volume"], nil, "internaldrive"), (["network", "net"], nil, "network"),
        ]
        return rules.first { keys, sem, _ in keys.contains(where: raw.contains) || (sem != nil && sem == semantics) }?.2 ?? "chart.bar.fill"
    }

    private static func drawTwoRows(top: String, bottom: String, in rect: NSRect, alignment: NSTextAlignment) {
        let half = max(0, rect.height / 2), width = max(0, rect.width)
        drawText(top, in: NSRect(x: rect.minX, y: rect.midY, width: width, height: half), alignment: alignment)
        drawText(bottom, in: NSRect(x: rect.minX, y: rect.minY, width: width, height: half), alignment: alignment)
    }
    private static func drawCircle(in frame: NSRect, filled: Bool, color: NSColor, lineWidth: CGFloat) {
        guard frame.width > 0, frame.height > 0 else { return }
        if filled { return Schematic.dot(in: frame, color: color) }
        let oval = frame.insetBy(dx: lineWidth / 2, dy: lineWidth / 2)
        if oval.width > 0, oval.height > 0 { Schematic.rounded(oval, radius: min(oval.width, oval.height) / 2, stroke: DS.Color.tertiaryLabel, lineWidth: lineWidth) }
    }
    private static func drawGraph(layers: [Layer], style: GraphStyle, mirrored: Bool, width: CGFloat, monochrome: Bool, in rect: NSRect) {
        let clampedWidth = max(0, width)
        guard clampedWidth.isFinite, rect.height.isFinite, clampedWidth > 0, rect.height > 0 else { return }
        let color: (Layer) -> NSColor = { ink($0.colorRole, monochrome: monochrome) }
        let columns = style == .bars ? max(1, Int(min(10, clampedWidth / DS.Metrics.barPitch))) : lineColumns
        let band: (CGFloat, CGFloat) -> NSRect = { NSRect(x: rect.minX, y: $0, width: clampedWidth, height: max(0, $1)) }
        let area = band(2, rect.height - 4)
        if mirrored, layers.count >= 2 {
            let (upColor, downColor) = (color(layers[0]), color(layers[1]))
            let layout = BarColumns.make(points: [layers[0].points, layers[1].points], columns: columns), scale = ChartScale.niceCeiling(layout.peak())
            if style == .bars {
                return BarPlotDraw.drawMirrored(layout: layout, in: band(0, rect.height), upScale: scale, downScale: scale,
                                                upColor: upColor, downColor: downColor, rule: .solid(thickness: 1), isFlipped: false)
            }
            let middle = area.midY, span = max(0, area.height / 2 - 1)
            for (series, growsUp, tint) in [(0, true, upColor), (1, false, downColor)] {
                let base = growsUp ? middle + 1 : middle - 1
                BarPlotDraw.drawArea(layout: layout, series: series, in: area, baseline: base, fill: .solid(tint.withAlphaComponent(0.86)), strokeColor: tint, lineWidth: 1) { value in
                    base + (growsUp ? 1 : -1) * span * CGFloat(scale > 0 ? unitClamp(value / scale) : 0)
                }
            }
            return Schematic.fillRect(band(middle - 0.5, 1), color: DS.Color.tertiaryLabel)
        }
        guard layers.contains(where: { !$0.points.isEmpty }) else { return }
        if style == .bars {
            let baseline: CGFloat = 0.5
            let normalized = layers.map { l in l.points.compactMap { pt in normalize(pt.value, layer: l).map { ChartPoint(timestamp: pt.timestamp, value: Double($0)) } } }
            BarPlotDraw.drawStacked(layout: BarColumns.make(points: normalized, columns: columns), series: layers.enumerated().map { ($0.offset, color($0.element)) },
                                    scale: 1, in: band(baseline, rect.height - baseline), isFlipped: false)
            return Schematic.fillRect(band(0, baseline), color: DS.Color.tertiaryLabel)
        }
        if layers.count > 1 {
            BarPlotDraw.drawStackedArea(layout: BarColumns.make(points: layers.map(\.points), columns: columns), in: area, layers: layers.map { l in (color(l), { normalize($0, layer: l) }) })
        } else if let layer = layers.first {
            BarPlotDraw.drawLine(layout: BarColumns.make(points: [layer.points], columns: columns), series: 0, in: area, color: color(layer), lineWidth: 1, lineJoin: .miter, anchor: .center) {
                normalize($0, layer: layer).map { area.minY + area.height * $0 }
            }
        }
    }

    /// Normalizes a point into `0…1`. Bounded formats use their fixed ceiling; unbounded gauges
    /// auto-scale against their observed history max and return `nil` when no finite history exists.
    static func normalize(_ value: Double, layer: Layer?) -> CGFloat? {
        guard value.isFinite else { return nil }
        if let fullScale = layer?.fullScale, fullScale.isFinite, fullScale > 0 { return CGFloat(unitClamp(value / fullScale)) }
        guard let format = layer?.format else { return CGFloat(unitClamp(value)) }
        if let bounded = fraction(value, format: format) { return bounded }
        return layer?.historyMax.flatMap { $0.isFinite ? ($0 > 0 ? CGFloat(unitClamp(value / $0)) : 0) : nil }
    }

    private static func drawText(_ text: String, in rect: NSRect, alignment: NSTextAlignment) { TextDraw.draw(text, in: rect, font: font, color: DS.Color.label, alignment: alignment, verticallyCentered: true) }
    private static func textWidth(_ text: String) -> CGFloat { ceil(TextDraw.size(text, font: font).width + 0.5) }
    static func shortReading(_ text: String?) -> String {
        guard let text, !text.isEmpty else { return MetricFormatter.missing }
        let (number, unit) = ReadingText.splitValueAndUnit(text)
        guard number.contains(where: \.isNumber) else { return text }
        let dot = number.lastIndex(of: "."), comma = number.lastIndex(of: ",")
        let split: String.Index? = if let dot, let comma { max(dot, comma) }
            else if let sep = dot ?? comma, number.filter({ $0 == number[sep] }).count == 1,
                    number[number.index(after: sep)...].count != 3 || ["0", "-0", "+0", "\u{2212}0"].contains(String(number[..<sep])) { sep }
            else { nil }
        let whole = split.map { String(number[..<$0]) } ?? number
        let scale = unit.trimmingCharacters(in: .whitespaces).first.map { String($0).uppercased() } ?? ""
        return whole.isEmpty ? text : whole + scale
    }
    static func abbreviatedText(_ text: String) -> String { text.replacingOccurrences(of: "%", with: "") }
}
