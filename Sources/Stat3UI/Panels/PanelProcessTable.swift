import AppKit
import Stat3Charts
import Stat3Model
import Stat3Sources

@MainActor
enum ProcessPresentationCache {
    struct Key: Hashable { let pid: Int32, name: String }
    struct Entry: Equatable { let displayName: String, iconPath: String? }

    static var entries: [Key: Entry] = [:], icons: [String: NSImage] = [:], missingIcons: Set<String> = []

    static func store<K: Hashable, V>(_ value: V, for key: K, in table: inout [K: V]) {
        if table.count >= ModulePanelView.maxCachedIcons, table[key] == nil { table.removeAll(keepingCapacity: true) }
        table[key] = value
    }
    static func recordMissingIcon(forPath path: String) {
        if missingIcons.count >= ModulePanelView.maxCachedIcons, !missingIcons.contains(path) { missingIcons.removeAll(keepingCapacity: true) }
        missingIcons.insert(path)
    }
    static func reset() {
        entries.removeAll(keepingCapacity: true)
        icons.removeAll(keepingCapacity: true)
        missingIcons.removeAll(keepingCapacity: true)
    }
}

extension ModulePanelView {
    func samples(for row: PanelRow) -> [ProcessSample] {
        guard case .processes(let sort, let limit) = row.content else { return [] }
        return ProcessSample.top(processes ?? [], by: sort, count: limit)
    }
    static let processRowPitch: CGFloat = 18

    func processCardHeight(sort: ProcessSample.Sort, count: Int) -> CGFloat {
        let layout = processLayout(sort: sort)
        return layout.top + 20 + CGFloat(count) * Self.processRowPitch + layout.bottom
    }
    func processLayout(sort: ProcessSample.Sort) -> (top: CGFloat, bottom: CGFloat) { sort == .cpu ? (8, 8) : (6, 6) }

    enum ProcessColumns {
        case single, singleWide, readWrite
        var valueWidth: CGFloat { self == .single ? 60 : (self == .singleWide ? 92 : 54) }
        var count: Int { self == .readWrite ? 2 : 1 }
        var gap: CGFloat { 6 }
        var totalWidth: CGFloat { valueWidth * CGFloat(count) + gap * CGFloat(count - 1) }
        @MainActor func valueRect(index: Int, in content: NSRect, isRTL: Bool = false) -> NSRect {
            TextDraw.flipRect(NSRect(x: content.maxX - totalWidth + CGFloat(index) * (valueWidth + gap), y: content.minY, width: valueWidth, height: max(16, min(content.height, ModulePanelView.processRowPitch))), in: content, isRTL: isRTL)
        }
    }

    static func processColumns(for sort: ProcessSample.Sort, format: ProcessFormat?) -> ProcessColumns { sort == .memory && format == .sizeAndPercent ? .singleWide : .single }

    enum ProcessTitleRow: Equatable {
        case readWriteHeaders, scope(LocalizationKey), reason(LocalizationKey), dash
        init(columns: ProcessColumns, hasRows: Bool, placeholder: LocalizationKey?) {
            self = hasRows ? (columns == .readWrite ? .readWriteHeaders : .scope("panel.processes.scope.user")) : (placeholder.map(Self.reason) ?? .dash)
        }
        @MainActor var trailing: (text: String, font: NSFont, color: NSColor)? {
            switch self {
            case .readWriteHeaders: nil
            case .scope(let key): (L10n.shared.text(key), DS.Font.sectionHeader, DS.Color.secondaryLabel)
            case .reason(let key): (L10n.shared.text(key), DS.Font.blockLegendValue, DS.Color.label)
            case .dash: (MetricFormatter.missing, DS.Font.blockLegendValue, DS.Color.label)
            }
        }
    }

    /// Returns the outermost `.app` bundle path when an executable lives inside a `.app/Contents/...` bundle.
    static func enclosingAppBundlePath(forExecutablePath path: String) -> String? {
        guard path.hasPrefix("/"), let marker = path.range(of: ".app/Contents/", options: .caseInsensitive), marker.upperBound < path.endIndex else { return nil }
        let before = path[..<marker.lowerBound]
        return !before.isEmpty && before.last != "/" ? String(path[..<path.index(marker.lowerBound, offsetBy: 4)]) : nil
    }
    static func processHeaderTitle(base title: String, titleRow: ProcessTitleRow) -> String {
        titleRow == .readWriteHeaders ? L10n.shared.text("panel.processes.scope.title", title, L10n.shared.text("panel.processes.scope.user")) : title
    }
    static func processPresentation(
        for sample: ProcessSample, executablePath: (Int32) -> String? = ProcessPaths.executablePath(pid:),
        runningApp: @MainActor (Int32) -> (localizedName: String?, bundlePath: String?, icon: NSImage?)? = { NSRunningApplication(processIdentifier: $0).map { ($0.localizedName, $0.bundleURL?.path, $0.icon) } },
        iconLoader: @MainActor (String) -> NSImage? = { NSWorkspace.shared.icon(forFile: $0) }
    ) -> (displayName: String, icon: NSImage?) {
        let key = ProcessPresentationCache.Key(pid: sample.pid, name: sample.name)
        var preloadedApp: (localizedName: String?, bundlePath: String?, icon: NSImage?)??
        let entry = ProcessPresentationCache.entries[key] ?? {
            let app = runningApp(sample.pid), execPath = executablePath(sample.pid)
            preloadedApp = app
            let created = ProcessPresentationCache.Entry(displayName: app?.localizedName.flatMap { $0.isEmpty ? nil : $0 } ?? sample.name,
                                                         iconPath: execPath.flatMap(enclosingAppBundlePath(forExecutablePath:)) ?? execPath)
            ProcessPresentationCache.store(created, for: key, in: &ProcessPresentationCache.entries)
            return created
        }()
        let icon = entry.iconPath.flatMap { path -> NSImage? in
            if let cached = ProcessPresentationCache.icons[path] { return cached }
            if ProcessPresentationCache.missingIcons.contains(path) { return nil }
            let resolvedApp = preloadedApp ?? runningApp(sample.pid)
            let useAppIcon = path.lowercased().hasSuffix(".app") && (resolvedApp?.bundlePath.map { URL(fileURLWithPath: $0).standardizedFileURL.path == URL(fileURLWithPath: path).standardizedFileURL.path } ?? false)
            guard let icon = ((useAppIcon ? resolvedApp?.icon : nil) ?? iconLoader(path))?.copy() as? NSImage else {
                ProcessPresentationCache.recordMissingIcon(forPath: path)
                return nil
            }
            icon.size = NSSize(width: processIconSize, height: processIconSize)
            ProcessPresentationCache.store(icon, for: path, in: &ProcessPresentationCache.icons)
            return icon
        }
        return (entry.displayName, icon)
    }

    static func resetProcessPresentationCache() { ProcessPresentationCache.reset() }

    static func processPlaceholder(for samples: [ProcessSample]?, rows: [ProcessSample]) -> LocalizationKey? {
        guard rows.isEmpty else { return nil }
        guard let samples else { return "panel.processes.loading" }
        return samples.isEmpty ? "panel.processes.empty" : nil
    }

    static func processHeaderLeadingWidth(for titleRow: ProcessTitleRow, columns: ProcessColumns, width: CGFloat) -> CGFloat {
        let trailingWidth = titleRow.trailing.map { TextDraw.width($0.text, font: $0.font) } ?? columns.totalWidth
        return max(0, width - trailingWidth - 6)
    }

    func drawProcessTable(title: String, lines: [ProcessSample], sort: ProcessSample.Sort, columns: ProcessColumns, in frame: NSRect) {
        let content = contentRect(in: frame), layout = processLayout(sort: sort)
        let titleRow = ProcessTitleRow(columns: columns, hasRows: !lines.isEmpty, placeholder: Self.processPlaceholder(for: processes, rows: lines))
        let titleRect = NSRect(x: content.minX, y: content.minY + layout.top, width: content.width, height: 16)
        let leadingWidth = Self.processHeaderLeadingWidth(for: titleRow, columns: columns, width: content.width)
        drawText(Self.processHeaderTitle(base: title, titleRow: titleRow), in: NSRect(x: titleRect.minX, y: titleRect.minY, width: leadingWidth, height: titleRect.height), container: content, font: DS.Font.sectionHeader, color: DS.Color.secondaryLabel)
        if let trailing = titleRow.trailing {
            let trailingWidth = min(titleRect.width, TextDraw.width(trailing.text, font: trailing.font))
            drawText(trailing.text, in: NSRect(x: titleRect.maxX - trailingWidth, y: titleRect.minY, width: trailingWidth, height: titleRect.height), container: content, font: trailing.font, color: trailing.color, edge: .trailing)
        } else {
            for (i, key) in [LocalizationKey("panel.processes.read.short"), "panel.processes.write.short"].enumerated() {
                var header = columns.valueRect(index: i, in: content)
                header.origin.y = titleRect.minY
                drawText(L10n.shared.text(key), in: header, container: content, font: DS.Font.sectionHeader, color: DS.Color.secondaryLabel, edge: .trailing)
            }
        }
        guard !lines.isEmpty else { return }
        let valuesW = columns.totalWidth, rowH = Self.processRowPitch, pitch = max(1, (frame.height - layout.top - 20 - layout.bottom) / CGFloat(lines.count))
        for (idx, sample) in lines.enumerated() {
            let line = NSRect(x: content.minX, y: content.minY + layout.top + 20 + CGFloat(idx) * pitch, width: content.width, height: rowH)
            var nameX = line.minX
            let presentation = Self.processPresentation(for: sample)
            if let icon = presentation.icon {
                let side = Self.processIconSize
                icon.draw(in: mirror(NSRect(x: line.minX, y: line.midY - side / 2, width: side, height: side), in: line))
                nameX += side + 4.5
            }
            drawText(presentation.displayName, in: NSRect(x: nameX, y: line.minY, width: max(0, line.maxX - nameX - valuesW - 6), height: rowH), container: line, font: DS.Font.listRow, verticallyCentered: true)
            let values = columns == .readWrite
                ? [Self.processRate(sample.diskReadBytesPerSecond), Self.processRate(sample.diskWrittenBytesPerSecond)]
                : [processValue(sample, sort: sort)]
            for (i, value) in values.enumerated() {
                drawText(value, in: columns.valueRect(index: i, in: line), container: line, font: DS.Font.processValue, edge: .trailing, verticallyCentered: true)
            }
        }
    }

    static let maxCachedIcons = 256
    private static let processIconSize: CGFloat = 15

    static func processRate(_ value: Double?) -> String {
        guard let value, value.isFinite, value > 0 else { return MetricFormatter.missing }
        let formatter = MetricFormatter.shared
        return switch value {
        case 1e9...: "\(formatter.string(value: value / 1e9, format: .number(fractionDigits: 1)))G"
        case 1e6...: "\(formatter.string(value: value / 1e6, format: .number(fractionDigits: 1)))M"
        case 1e3...: "\(formatter.string(value: value / 1e3, format: .number(fractionDigits: 0)))K"
        default: "\(formatter.string(value: value, format: .number(fractionDigits: 0)))B"
        }
    }
    func processValue(_ sample: ProcessSample, sort: ProcessSample.Sort) -> String {
        let formatter = MetricFormatter.shared
        switch sort {
        case .cpu:
            let cores = Double(max(1, ProcessInfo.processInfo.activeProcessorCount))
            return formatter.string(value: processFormat == .percentPerCore ? sample.cpuFraction : sample.cpuFraction / cores, format: .ratio(fractionDigits: 1))
        case .memory:
            let bytes = formatter.string(value: Double(sample.memoryBytes), format: .bytes)
            let percent = memoryLimit.map { formatter.string(value: Double(sample.memoryBytes) / $0, format: .ratio(fractionDigits: 1)) }
            return switch processFormat {
            case .usePercent: percent ?? MetricFormatter.missing
            case .sizeAndPercent: percent.map { "\(bytes) (\($0))" } ?? bytes
            default: bytes
            }
        case .disk:
            return sample.diskBytesPerSecond.map { formatter.string(value: $0, format: .bytesPerSecond) } ?? MetricFormatter.missing
        }
    }
    var memoryLimit: Double? { latestValue(.local(BuiltinMetrics.memoryLimit.name)).flatMap { $0 > 0 ? $0 : nil } }
}
