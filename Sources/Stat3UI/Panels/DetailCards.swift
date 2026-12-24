import AppKit
import Stat3Charts
import Stat3Model
import Stat3Sources

/// Shared base for inline detail cards (`UptimeCardView`, `InterfaceCardView`, `VolumeCardView`).
@MainActor
class DetailCardView: FlippedLeafView {
    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        setAccessibilityElement(true)
        setAccessibilityRole(.group)
    }
    func drawCardPlate(_ rect: NSRect) { fillRounded(rect, radius: 10, color: DS.Color.ink(0.06)) }
    func applyAccessibility(_ label: String) {
        setAccessibilityLabel(label)
        needsDisplay = true
    }
    static func pairSummary(_ pairs: [(String, String)]) -> String { pairs.map { "\($0.0) \($0.1)" }.joined(separator: ", ") }
    static func wrappingParagraphStyle(isRTL: Bool, alignment: NSTextAlignment? = nil, lineBreakMode: NSLineBreakMode = .byWordWrapping, lineHeight: CGFloat? = nil) -> NSParagraphStyle {
        let p = NSMutableParagraphStyle()
        (p.alignment, p.baseWritingDirection, p.lineBreakMode) = (alignment ?? TextDraw.leadingAlignment(isRTL: isRTL), isRTL ? .rightToLeft : .leftToRight, lineBreakMode)
        if let lineHeight { (p.minimumLineHeight, p.maximumLineHeight) = (lineHeight, lineHeight) }
        return p
    }
    static func wrappedRowHeight(_ text: String, width: CGFloat, lineHeight: CGFloat) -> CGFloat {
        let box = (text as NSString).boundingRect(with: NSSize(width: width, height: .greatestFiniteMagnitude), options: [.usesLineFragmentOrigin, .usesFontLeading], attributes: [.font: DS.Font.body])
        return max(1, ceil(box.height / lineHeight)) * lineHeight
    }
    func drawWrappedText(_ text: String, in rect: NSRect, font: NSFont = DS.Font.body, color: NSColor = DS.Color.label) {
        NSAttributedString(string: text, attributes: [.font: font, .foregroundColor: color, .paragraphStyle: Self.wrappingParagraphStyle(isRTL: isRTL)])
            .draw(with: rect, options: [.usesLineFragmentOrigin, .usesFontLeading])
    }
    /// Draws stacked or leading/trailing key-value rows inside a card plate.
    func drawKeyValueRows(_ rows: [(String, String)], x: CGFloat, startY: CGFloat, width: CGFloat, container: NSRect, heights: [CGFloat], spacing: CGFloat = 0, stackedHeights: (CGFloat, CGFloat)? = nil) {
        var y = startY
        for ((label, value), height) in zip(rows, heights) {
            if let stacked = stackedHeights {
                drawText(label, in: NSRect(x: x, y: y, width: width, height: stacked.0), container: container, font: DS.Font.body)
                drawText(value, in: NSRect(x: x, y: y + stacked.0, width: width, height: stacked.1), container: container, font: DS.Font.blockLegendValue)
            } else if value.isEmpty {
                drawWrappedText(label, in: NSRect(x: x, y: y, width: width, height: height))
            } else {
                let labelW = TextDraw.width(label, font: DS.Font.body), valW = min(TextDraw.width(value, font: DS.Font.blockLegendValue), max(0, width - labelW - 8))
                drawText(label, in: NSRect(x: x, y: y, width: min(labelW, width), height: height), container: container, font: DS.Font.body)
                if valW > 0 { drawText(value, in: NSRect(x: x + width - valW, y: y, width: valW, height: height), container: container, font: DS.Font.blockLegendValue, edge: .trailing) }
            }
            y += height + spacing
        }
    }
}

/// Third-level uptime card (170×136): powered-on from `kern.boottime`; awake/sleeping stay "—".
@MainActor
final class UptimeCardView: DetailCardView {
    struct Row: Equatable { let label, value: String }
    static let width: CGFloat = 170, cardHeight: CGFloat = 120, sideInset: CGFloat = 8, verticalInset: CGFloat = 8
    static let labelLineHeight: CGFloat = 15, valueLineHeight: CGFloat = 17
    static let preferredSize = NSSize(width: width, height: cardHeight + verticalInset * 2)
    private(set) var rows: [Row] = []
    var measuredHeight: CGFloat { Self.preferredSize.height }
    var cardPlateRect: NSRect { NSRect(x: Self.sideInset, y: Self.verticalInset, width: max(0, bounds.width - Self.sideInset * 2), height: Self.cardHeight) }

    func update(bootTime: Date?) {
        rows = Self.rows(bootTime: bootTime)
        applyAccessibility(Self.pairSummary(rows.map { ($0.label, $0.value) }))
    }
    static func rows(bootTime: Date?) -> [Row] {
        let t: (LocalizationKey) -> String = L10n.shared.text, unavailable = t("panel.uptime.unavailable")
        return [Row(label: t("panel.uptime.poweredOn"), value: MetricFormatter.poweredOn(bootTime)), Row(label: t("panel.uptime.awake"), value: unavailable), Row(label: t("panel.uptime.sleeping"), value: unavailable)]
    }
    override func draw(_ dirtyRect: NSRect) {
        super.draw(dirtyRect)
        let card = cardPlateRect
        drawCardPlate(card)
        let rowHeight = Self.labelLineHeight + Self.valueLineHeight
        drawKeyValueRows(rows.map { ($0.label, $0.value) }, x: card.minX + 8, startY: card.minY + 6, width: max(0, card.width - 16), container: card, heights: Array(repeating: rowHeight, count: rows.count), spacing: 6, stackedHeights: (Self.labelLineHeight, Self.valueLineHeight))
    }
}

/// Third-level network interface detail card stacked on one continuous plate.
@MainActor
final class InterfaceCardView: DetailCardView {
    struct Row: Equatable { let name, value: String }
    struct Section: Equatable { let title: String, rows: [Row] }
    private(set) var interface: NetworkInterfaceInfo?, sections: [Section] = []
    static let width: CGFloat = 255, inset: CGFloat = 8
    static var preferredSize: NSSize { NSSize(width: width, height: 419) }

    func update(interface: NetworkInterfaceInfo?) {
        (self.interface, sections) = (interface, interface.map(Self.sections(for:)) ?? [])
        applyAccessibility(sections.map { ([$0.title] + $0.rows.map { "\($0.name) \($0.value)" }).joined(separator: ", ") }.joined(separator: "; "))
    }
    static func sections(for interface: NetworkInterfaceInfo) -> [Section] {
        let t: (LocalizationKey) -> String = L10n.shared.text, dash = MetricFormatter.missing
        let missing: (String?) -> String = { ($0?.isEmpty == false ? $0 : nil) ?? dash }
        let joined: ([String]?) -> String = { ($0?.isEmpty == false ? $0?.joined(separator: ", ") : nil) ?? dash }
        let unit: (Int?, String) -> String = { v, u in v.map { "\($0) \(u)" } ?? dash }
        let section: (String, [(String, String)]) -> Section = { Section(title: $0, rows: $1.map(Row.init)) }
        var result = [section(t("interface.card.interface"), [("BSD", interface.name), (t("interface.card.mac"), missing(interface.macAddress))])]
        if let wifi = interface.wifi {
            let rate = wifi.transmitRateMbps.flatMap { $0.isFinite && $0 >= 0 ? String(format: "%.0f Mbps", $0.rounded() == 0 ? 0 : $0.rounded()) : nil } ?? dash
            result.append(section("Wi-Fi", [(t("interface.card.mode"), wifi.band.map { "\(wifi.phyMode) (\($0))" } ?? wifi.phyMode), (t("interface.card.transmitRate"), rate),
                                            ("RSSI", unit(wifi.rssi, "dBm")), (t("interface.card.noise"), unit(wifi.noise, "dBm")), ("SNR", unit(wifi.snr, "dB")), (t("interface.card.channel"), missing(wifi.channel))]))
        }
        let primary = [interface.ipv4?.primaryAddress ?? interface.addresses.first { $0.kind == .ipv4 }?.text, interface.ipv6?.primaryAddress ?? interface.addresses.first { $0.kind != .ipv4 }?.text].compactMap { $0 }
        return result + [
            section(t("interface.card.addresses"), (primary.isEmpty ? [dash] : primary).map { ($0, "") }),
            section("IPv4", [(t("interface.card.subnetMask"), missing(interface.ipv4?.subnetMask)), (t("interface.card.router"), missing(interface.ipv4?.router)), ("DNS", joined(interface.ipv4?.dns))]),
            section("IPv6", [(t("interface.card.router"), missing(interface.ipv6?.router)), ("DNS", joined(interface.ipv6?.dns))]),
        ]
    }
    private static func rowHeights(of section: Section) -> [CGFloat] {
        section.rows.map { $0.value.isEmpty && !$0.name.isEmpty ? wrappedRowHeight($0.name, width: width - inset * 2 - 18, lineHeight: 15) : 15 }
    }
    var measuredHeight: CGFloat { sections.isEmpty ? Self.preferredSize.height : Self.inset * 2 + sections.reduce(0) { $0 + 27 + Self.rowHeights(of: $1).reduce(0, +) } }
    override func draw(_ dirtyRect: NSRect) {
        super.draw(dirtyRect)
        let cardW = max(0, bounds.width - Self.inset * 2)
        drawCardPlate(NSRect(x: Self.inset, y: Self.inset, width: cardW, height: max(0, bounds.height - Self.inset * 2)))
        var top = Self.inset
        for (index, section) in sections.enumerated() {
            let heights = Self.rowHeights(of: section), height = 27 + heights.reduce(0, +), card = NSRect(x: Self.inset, y: top, width: cardW, height: height), textX = card.minX + 9, textW = max(0, card.width - 18)
            drawText(section.title, in: NSRect(x: textX, y: card.minY + 4, width: textW, height: 17), container: card, font: DS.Font.body)
            drawKeyValueRows(section.rows.map { ($0.name, $0.value) }, x: textX, startY: card.minY + 24, width: textW, container: card, heights: heights)
            if index < sections.count - 1 { drawHairline(x: card.minX, y: card.maxY - 0.5, width: card.width) }
            top += height
        }
    }
}

/// Third-level volume detail card (220 × 256): 174pt ring with interior legend over a note plate.
@MainActor
final class VolumeCardView: DetailCardView {
    static var preferredSize: NSSize { NSSize(width: 220, height: 256) }
    private(set) var usage: VolumeUsage?, showPurgeable = true
    private var mountPoint: String?, cachedIcon: NSImage?
    var listedSegments: [VolumeUsage.Segment] { usage?.pieces(showingPurgeable: showPurgeable).map(\.segment) ?? [] }
    var usageCard: NSRect { NSRect(x: 8, y: 8, width: bounds.width - 16, height: 200) }
    var noteCard: NSRect { NSRect(x: 8, y: usageCard.maxY, width: bounds.width - 16, height: 39.5) }

    func update(usage: VolumeUsage?, mountPoint: String?, showPurgeable: Bool) {
        (self.usage, self.showPurgeable) = (usage, showPurgeable)
        if self.mountPoint != mountPoint { (self.mountPoint, cachedIcon) = (mountPoint, mountPoint.map { Self.fileIcon(forPath: $0, size: 16) }) }
        applyAccessibility(usage.map { Self.pairSummary($0.pieces(showingPurgeable: showPurgeable).map { (L10n.shared.text(Self.segmentStyle($0.segment).title), $0.bytes.map(MetricFormatter.shared.volumeSpace) ?? MetricFormatter.missing) }) } ?? L10n.shared.text("volume.card.unreadable"))
    }
    override func draw(_ dirtyRect: NSRect) {
        super.draw(dirtyRect)
        let usageRect = usageCard, noteRect = noteCard, size: CGFloat = 174, pieces = usage?.pieces(showingPurgeable: showPurgeable) ?? []
        drawCardPlate(NSRect(x: usageRect.minX, y: usageRect.minY, width: usageRect.width, height: usageRect.height + noteRect.height))
        drawHairline(x: usageRect.minX, y: noteRect.minY, width: usageRect.width)
        cachedIcon?.draw(in: mirror(NSRect(x: usageRect.minX + 9, y: usageRect.minY + 9, width: 16, height: 16), in: usageRect))
        let ring = NSRect(x: usageRect.midX - size / 2, y: usageRect.minY + 4 + (usageRect.height - 7 - size) / 2, width: size, height: size)
        DialDraw.draw(center: NSPoint(x: ring.midX, y: ring.midY), diameter: ring.width, fractions: pieces.filter { $0.fraction > 0 }.map { ($0.fraction, Self.segmentStyle($0.segment).color) }, trackColor: DS.Color.ringTrack, isFlipped: isFlipped)
        if usage == nil {
            TextDraw.draw(MetricFormatter.missing, in: NSRect(x: ring.minX, y: ring.midY - 12, width: ring.width, height: 24), font: DS.Font.ringValue(size: 26), color: DS.Color.tertiaryLabel, alignment: .center)
        } else {
            let lineH: CGFloat = 15, gap: CGFloat = 7.5, textW = ring.width * 0.74, textX = ring.midX - textW / 2, paragraph = Self.wrappingParagraphStyle(isRTL: isRTL, alignment: .center, lineBreakMode: .byTruncatingTail, lineHeight: lineH)
            var y = ring.midY - (lineH * CGFloat(pieces.count * 2) + gap * CGFloat(max(0, pieces.count - 1))) / 2
            for piece in pieces {
                let style = Self.segmentStyle(piece.segment), name = NSMutableAttributedString(string: "● ", attributes: [.font: DS.Font.sensorRingDetail, .foregroundColor: style.color, .paragraphStyle: paragraph])
                name.append(NSAttributedString(string: L10n.shared.text(style.title), attributes: [.font: DS.Font.body, .foregroundColor: DS.Color.label, .paragraphStyle: paragraph]))
                name.draw(in: NSRect(x: textX, y: y, width: textW, height: lineH))
                TextDraw.draw(piece.bytes.map(MetricFormatter.shared.volumeSpace) ?? MetricFormatter.missing, in: NSRect(x: textX, y: y + lineH, width: textW, height: lineH), font: DS.Font.blockLegendValue, color: DS.Color.label, alignment: .center)
                y += lineH * 2 + gap
            }
        }
        drawWrappedText(L10n.shared.text(showPurgeable ? "volume.card.note" : "volume.card.noteHidden"), in: NSRect(x: noteRect.minX + 7, y: noteRect.minY + 4, width: noteRect.width - 14, height: noteRect.height - 7), font: DS.Font.caption, color: DS.Color.secondaryLabel)
    }
    private static func segmentStyle(_ segment: VolumeUsage.Segment) -> (title: LocalizationKey, color: NSColor) {
        switch segment {
        case .used: ("metric.disk.volume.used.title", DS.Color.data(.primary))
        case .purgeable: ("metric.disk.volume.purgeable.title", DS.Color.data(.secondary))
        case .free: ("metric.disk.volume.free.title", DS.Color.ink(0.28))
        }
    }
}
