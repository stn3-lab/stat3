import AppKit
import Stat3Charts
import Stat3Model

/// One metric a chart can bind to. `id` is stable across snapshots (source + resource + metric name).
public struct MetricCatalogEntry: Hashable, Sendable, Identifiable {
    public let ref: MetricRef, title: DisplayText, shape: MetricShape, unit: MetricUnit, id: String
    public init(ref: MetricRef, title: DisplayText, shape: MetricShape, unit: MetricUnit, id: String) {
        (self.ref, self.title, self.shape, self.unit, self.id) = (ref, title, shape, unit, id)
    }
}

public struct MetricCatalogSection: Hashable, Sendable, Identifiable {
    public let source: SourceID, title: DisplayText, entries: [MetricCatalogEntry]
    public var id: SourceID { source }
    public init(source: SourceID, title: DisplayText, entries: [MetricCatalogEntry]) { (self.source, self.title, self.entries) = (source, title, entries) }
}

/// Every metric any source has reported plus local built-ins and declared metrics, grouped by source.
@MainActor
public enum MetricCatalog {
    public static func sections(in snapshot: AppSnapshot) -> [MetricCatalogSection] {
        var entriesBySource: [SourceID: [MetricCatalogEntry]] = [:], seen: Set<String> = [], covered: Set<String> = []
        let declaredList = snapshot.declarations.filter(\.isInstallable).flatMap { d in d.metrics.map { (source: d.source, metric: $0) } }
        let declared = Dictionary(declaredList.map { (key(source: $0.source, name: $0.metric.name), $0.metric) }, uniquingKeysWith: { _, latest in latest })
        let builtinNames = Set(BuiltinMetrics.all.map(\.name))

        func add(_ entry: MetricCatalogEntry) {
            guard seen.insert(entry.id).inserted else { return }
            entriesBySource[entry.ref.source, default: []].append(entry)
            covered.insert(key(source: entry.ref.source, name: entry.ref.name))
        }
        func addIdentity(_ identity: MetricIdentity, title: DisplayText, shape: MetricShape, unit: MetricUnit) {
            if identity.source == "local", builtinNames.contains(identity.name) { return }
            add(MetricCatalogEntry(
                ref: MetricRef(source: identity.source, resource: .id(identity.resource), name: identity.name),
                title: title, shape: shape, unit: unit,
                id: "\(identity.source.rawValue)|\(identity.resource.rawValue)|\(identity.name.rawValue)"
            ))
        }

        for metric in BuiltinMetrics.all {
            add(MetricCatalogEntry(ref: .local(metric.name), title: metric.display.title, shape: metric.template.shape,
                                   unit: metric.template.unit, id: "local|\(metric.name.rawValue)"))
        }
        for series in snapshot.series {
            let id = series.key.metric, descriptor = snapshot.descriptors[id], decl = declared[key(source: id.source, name: id.name)]
            addIdentity(id, title: decl?.displayTitle ?? series.display.title,
                        shape: descriptor?.shape ?? decl?.shape ?? .scalar, unit: descriptor?.unit ?? decl?.unit ?? .one)
        }
        for (id, descriptor) in snapshot.descriptors.sorted(by: {
            ($0.key.name.rawValue, $0.key.resource.rawValue, $0.key.source.rawValue) < ($1.key.name.rawValue, $1.key.resource.rawValue, $1.key.source.rawValue)
        }) {
            let decl = declared[key(source: id.source, name: id.name)]
            addIdentity(id, title: decl?.displayTitle ?? BuiltinMetrics.display(for: id.name)?.title ?? .literal(id.name.rawValue),
                        shape: descriptor.shape, unit: descriptor.unit)
        }
        for entry in declaredList.sorted(by: { key(source: $0.source, name: $0.metric.name) < key(source: $1.source, name: $1.metric.name) }) {
            guard !covered.contains(key(source: entry.source, name: entry.metric.name)) else { continue }
            add(MetricCatalogEntry(ref: MetricRef(source: entry.source, resource: .all, name: entry.metric.name),
                                   title: entry.metric.displayTitle, shape: entry.metric.shape, unit: entry.metric.unit,
                                   id: "\(entry.source.rawValue)|*|\(entry.metric.name.rawValue)"))
        }

        return entriesBySource.keys
            .sorted(by: Self.sourcePrecedes)
            .map { MetricCatalogSection(source: $0, title: sourceTitle($0), entries: disambiguated(entriesBySource[$0] ?? [])) }
            .filter { !$0.entries.isEmpty }
    }

    static func sourcePrecedes(_ lhs: SourceID, _ rhs: SourceID) -> Bool {
        let local = SourceID(rawValue: "local")
        return (lhs != local ? 1 : 0, lhs.rawValue) < (rhs != local ? 1 : 0, rhs.rawValue)
    }
    public static func defaultChart(for shape: MetricShape) -> ChartKind { shape == .multiSeries ? .line : .value }
    private static func key(source: SourceID, name: MetricName) -> String { "\(source.rawValue)|\(name.rawValue)" }
    private static func sourceTitle(_ source: SourceID) -> DisplayText {
        source.rawValue == "local" ? .localized("settings.modules.local") : (source.rawValue == "otlp" ? .localized("settings.diagnostics.source.otlp") : .literal(source.rawValue))
    }
    private static func disambiguated(_ entries: [MetricCatalogEntry]) -> [MetricCatalogEntry] {
        let counts = Dictionary(grouping: entries, by: \.ref.name).mapValues(\.count)
        return entries.map { entry in
            guard counts[entry.ref.name, default: 0] > 1, case .id(let resource) = entry.ref.resource else { return entry }
            return MetricCatalogEntry(ref: entry.ref, title: .literal("\(L10n.shared.text(entry.title)) · \(resource.rawValue)"),
                                      shape: entry.shape, unit: entry.unit, id: entry.id)
        }
    }
}

/// One metric the picker offers, already filtered to what the target surface can draw.
struct MetricPickerItem { let title: String, entry: MetricCatalogEntry }
/// A titled set of items shown in order; empty groups under search are hidden.
struct MetricPickerGroup { let title: String, items: [MetricPickerItem] }

/// The grouped, searchable "+ Add Metric…" picker popover. Escape closes it unless IME is active.
@MainActor
final class MetricPickerController: NSViewController, NSSearchFieldDelegate {
    private let groups: [MetricPickerGroup], onPick: (MetricCatalogEntry) -> Void, onDismiss: () -> Void
    private let searchField = makeSmallSearchField(), stack = FlippedStackView.vertical(spacing: 2), scroll: NSScrollView

    private(set) var visibleGroupTitles: [String] = [], visibleItemTitles: [String] = []
    var isScrollDocumentFlipped: Bool { stack.isFlipped }
    var scrollOrigin: NSPoint { scroll.contentView.bounds.origin }
    var firstGroupMinY: CGFloat? { stack.frame.minY }
    var rowButtons: [NSButton] { stack.arrangedSubviews.compactMap { $0 as? NSButton } }
    var searchText: String {
        get { searchField.stringValue }
        set {
            searchField.stringValue = newValue
            rebuild()
        }
    }

    @discardableResult
    func cancelOperation(textView: NSTextView? = nil) -> Bool {
        control(searchField, textView: textView ?? (searchField.currentEditor() as? NSTextView) ?? NSTextView(),
                doCommandBy: #selector(NSResponder.cancelOperation(_:)))
    }

    init(groups: [MetricPickerGroup], onPick: @escaping (MetricCatalogEntry) -> Void, onDismiss: @escaping () -> Void) {
        (self.groups, self.onPick, self.onDismiss) = (groups, onPick, onDismiss)
        // A flipped stack puts the first group (`Pinned`) at y = 0 instead of AppKit's bottom-left origin.
        scroll = makeOverlayScrollView(document: stack)
        super.init(nibName: nil, bundle: nil)
    }
    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("MetricPickerController is created in code") }

    override func loadView() {
        let root = NSView(frame: NSRect(x: 0, y: 0, width: 300, height: 380)), searchTitle = L10n.shared.text("settings.add.search")
        (searchField.placeholderString, searchField.delegate, stack.edgeInsets) = (searchTitle, self, NSEdgeInsets(top: 4, left: 4, bottom: 8, right: 4))
        searchField.setAccessibilityLabel(searchTitle)
        searchField.pinEdges(to: root, top: 10, leading: 10, bottom: nil, trailing: 10)
        scroll.translatesAutoresizingMaskIntoConstraints = false
        root.addSubview(scroll)
        NSLayoutConstraint.activate([
            stack.widthAnchor.constraint(equalTo: scroll.contentView.widthAnchor), scroll.topAnchor.constraint(equalTo: searchField.bottomAnchor, constant: 8),
            scroll.leadingAnchor.constraint(equalTo: root.leadingAnchor), scroll.trailingAnchor.constraint(equalTo: root.trailingAnchor), scroll.bottomAnchor.constraint(equalTo: root.bottomAnchor),
        ])
        view = root
        rebuild()
    }
    override func viewDidAppear() {
        super.viewDidAppear()
        view.window?.makeFirstResponder(searchField)
    }
    override func viewDidLayout() {
        super.viewDidLayout()
        syncLayoutDirection()
    }
    func controlTextDidChange(_ notification: Notification) { rebuild() }
    func control(_ control: NSControl, textView: NSTextView, doCommandBy commandSelector: Selector) -> Bool {
        guard commandSelector == #selector(NSResponder.cancelOperation(_:)), !textView.hasMarkedText() else { return false }
        onDismiss()
        return true
    }

    private func rebuild() {
        stack.clearArrangedSubviews()
        let query = searchField.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        (visibleGroupTitles, visibleItemTitles) = ([], [])
        let horizontalInset = stack.edgeInsets.left + stack.edgeInsets.right
        for group in groups {
            let items = query.isEmpty ? group.items : group.items.filter {
                $0.title.localizedCaseInsensitiveContains(query) || $0.entry.ref.name.rawValue.localizedCaseInsensitiveContains(query)
            }
            guard !items.isEmpty else { continue }
            visibleGroupTitles.append(group.title)
            visibleItemTitles += items.map(\.title)
            addRow(makeSettingsLabel(group.title, font: DS.Font.cardTitle, color: DS.Color.secondaryLabel), inset: horizontalInset)
            for item in items {
                let button = SelectableRowButton(id: item.entry.id, title: .literal(item.title), cornerRadius: 5,
                                                 showsHoverHighlight: true, usesPointingCursor: true) { [weak self] in self?.onPick(item.entry) }
                button.pin(height: 26)
                addRow(button, inset: horizontalInset)
            }
        }
        if visibleGroupTitles.isEmpty {
            addRow(makeSettingsLabel(L10n.shared.text("settings.add.empty"), font: DS.Font.note, color: DS.Color.secondaryLabel), inset: horizontalInset)
        }
        syncLayoutDirection()
        stack.layoutSubtreeIfNeeded()
        scroll.contentView.scroll(to: .zero)
        scroll.reflectScrolledClipView(scroll.contentView)
    }

    private func addRow(_ subview: NSView, inset: CGFloat) {
        subview.translatesAutoresizingMaskIntoConstraints = false
        stack.addArrangedSubview(subview)
        let constraint = subview.widthAnchor.constraint(equalTo: stack.widthAnchor, constant: -inset)
        constraint.priority = .defaultHigh
        constraint.isActive = true
    }
    private func syncLayoutDirection() {
        let alignment = TextDraw.leadingAlignment(isRTL: view.isRTL)
        stack.userInterfaceLayoutDirection = view.userInterfaceLayoutDirection
        for subview in stack.arrangedSubviews {
            view.syncDirection(to: subview)
            (subview as? NSTextField)?.alignment = alignment
        }
    }
}
