import AppKit
import XCTest
@testable import Stat3UI
import Stat3Charts
import Stat3Model

/// The picker is how a chart gets its data. It has to list every source, not just the local
/// collectors, otherwise an external metric can be received and stored but never drawn.
@MainActor
final class MetricCatalogTests: XCTestCase {
    private typealias U = UITestSupport
    private let now = U.referenceDate

    private func otlpSection(in snapshot: AppSnapshot) -> MetricCatalogSection? { MetricCatalog.sections(in: snapshot).first { $0.source == "otlp" } }
    private func sampleSeries(source: SourceID, resource: ResourceID, name: MetricName, title: String? = nil) -> ChartSeries {
        title.map { U.customSeries(source: source, resource: resource, name: name, points: [ChartPoint(timestamp: now, value: 1)], title: $0, at: now, expectedInterval: nil) }
            ?? U.series(name: name, 1, source: source, resource: resource, at: now, expectedInterval: nil)
    }

    func testLocalBuiltinsComeFirstAndAppearOnce() {
        let sections = MetricCatalog.sections(in: AppSnapshot(series: [sampleSeries(source: "local", resource: "local", name: BuiltinMetrics.cpuUtilization.name)], hostResource: "local"))
        let cpu = sections.first?.entries.filter { $0.ref.name == BuiltinMetrics.cpuUtilization.name }
        XCTAssertTrue(sections.first?.source == "local" && sections.first?.title == .localized("settings.modules.local")
                      && cpu?.count == 1 && cpu?.first?.title == .localized("metric.cpu.utilization.title")
                      && cpu?.first?.ref == .local(BuiltinMetrics.cpuUtilization.name))
    }

    func testAnExternalMetricAppearsUnderItsOwnSource() throws {
        let descriptor = try U.otlpDescriptor("custom.push", resource: "host", unit: .bytes)
        let otlp = otlpSection(in: AppSnapshot(series: [sampleSeries(source: "otlp", resource: "host", name: descriptor.identity.name, title: "Push")],
                                               descriptors: [descriptor.identity: descriptor], hostResource: "local"))
        XCTAssertTrue(otlp?.title == .localized("settings.diagnostics.source.otlp") && otlp?.entries.map(\.title) == [.literal("Push")]
                      && otlp?.entries.first?.ref == U.otlpRef("custom.push", resource: "host") && otlp?.entries.first?.unit == .bytes)
    }

    func testAMetricThatHasNotReportedYetIsStillBindable() throws {
        let descriptor = try U.otlpDescriptor("custom.future", resource: "host")
        let entry = otlpSection(in: AppSnapshot(descriptors: [descriptor.identity: descriptor], hostResource: "local"))?.entries.first
        XCTAssertTrue(entry?.title == .literal("custom.future") && entry?.ref.name == descriptor.identity.name)
    }

    func testTheSameNameFromTwoHostsIsDisambiguated() {
        let name = MetricName(rawValue: "custom.load")
        let snapshot = AppSnapshot(series: [sampleSeries(source: "otlp", resource: "alpha", name: name, title: "Load"), sampleSeries(source: "otlp", resource: "beta", name: name, title: "Load")], hostResource: "local")
        XCTAssertEqual(otlpSection(in: snapshot)?.entries.map { L10n.shared.text($0.title) }, ["Load · alpha", "Load · beta"])
    }

    func testADeclaredMetricIsListedBeforeItReports() {
        let entry = otlpSection(in: AppSnapshot(declarations: [SourceDeclaration(source: "otlp", metrics: [DeclaredMetric(name: "build.queue", title: "Build queue", unit: .one)])]))?.entries.first
        XCTAssertTrue(entry?.title == .literal("Build queue") && entry?.ref == MetricRef(source: "otlp", resource: .all, name: "build.queue"))
    }

    func testADeclaredTitleWinsOverTheReportedOne() {
        let name = MetricName(rawValue: "build.queue"), declaration = SourceDeclaration(source: "otlp", metrics: [DeclaredMetric(name: name, title: "Build queue", unit: .one)])
        let snapshot = AppSnapshot(series: [sampleSeries(source: "otlp", resource: "builder", name: name, title: "queue")], hostResource: "local", declarations: [declaration])
        XCTAssertEqual(otlpSection(in: snapshot)?.entries.map(\.title), [.literal("Build queue")], "one entry, titled by the declaration")
    }

    func testAMultiSeriesMetricStartsWithALine() {
        XCTAssertEqual([MetricCatalog.defaultChart(for: .multiSeries), MetricCatalog.defaultChart(for: .scalar)], [.line, .value])
    }

    func testMultiHostDescriptorsKeepIndependentUnitsAndDeterministicOrder() throws {
        let name = MetricName(rawValue: "custom.shared")
        let specs: [(ResourceID, MetricUnit, MetricSemantics)] = [
            ("zeta", .watt, .power), ("alpha", .bytes, .memory), ("mid", .celsius, .temperature),
        ]
        let descriptors = Dictionary(uniqueKeysWithValues: try specs.map { resource, unit, semantics in
            let descriptor = try U.otlpDescriptor(name, resource: resource, unit: unit, semantics: semantics)
            return (descriptor.identity, descriptor)
        })

        let entries = try XCTUnwrap(otlpSection(in: AppSnapshot(descriptors: descriptors, hostResource: "local"))?.entries)
        XCTAssertTrue(entries.map(\.ref.resource) == [.id("alpha"), .id("mid"), .id("zeta")]
                      && entries.map { L10n.shared.text($0.title) } == ["custom.shared · alpha", "custom.shared · mid", "custom.shared · zeta"]
                      && entries.map(\.unit) == [.bytes, .celsius, .watt])

        let seriesSnapshot = AppSnapshot(
            series: [sampleSeries(source: "otlp", resource: "alpha", name: name, title: "Alpha Load"), sampleSeries(source: "otlp", resource: "zeta", name: name, title: "Zeta Load")],
            descriptors: descriptors, hostResource: "local"
        )
        let seriesEntries = try XCTUnwrap(otlpSection(in: seriesSnapshot)?.entries)
        XCTAssertTrue(seriesEntries.map(\.ref.resource) == [.id("alpha"), .id("zeta"), .id("mid")]
                      && seriesEntries.map { L10n.shared.text($0.title) } == ["Alpha Load · alpha", "Zeta Load · zeta", "custom.shared · mid"]
                      && seriesEntries.map(\.unit) == [.bytes, .watt, .celsius])
    }

    func testSourceOrderingSatisfiesStrictWeakOrderingIncludingDuplicateLocalEntries() throws {
        let local = SourceID(rawValue: "local")
        let samples: [SourceID] = [local, "alpha", "otlp", "zeta"]
        for a in samples {
            XCTAssertFalse(MetricCatalog.sourcePrecedes(a, a), "irreflexivity failed for \(a.rawValue)")
            for b in samples where MetricCatalog.sourcePrecedes(a, b) {
                XCTAssertFalse(MetricCatalog.sourcePrecedes(b, a), "asymmetry failed for \(a.rawValue), \(b.rawValue)")
                for c in samples where MetricCatalog.sourcePrecedes(b, c) {
                    XCTAssertTrue(MetricCatalog.sourcePrecedes(a, c), "transitivity failed for \(a.rawValue), \(b.rawValue), \(c.rawValue)")
                }
            }
        }

        let withDuplicates: [SourceID] = ["zeta", local, "alpha", local, "otlp", local]
        XCTAssertEqual(
            withDuplicates.sorted(by: MetricCatalog.sourcePrecedes),
            [local, local, local, "alpha", "otlp", "zeta"]
        )

        let snapshot = AppSnapshot(
            series: [
                sampleSeries(source: "zeta", resource: "h", name: "custom.z"),
                sampleSeries(source: "alpha", resource: "h", name: "custom.a"),
                sampleSeries(source: "otlp", resource: "h", name: "custom.o"),
            ],
            hostResource: "local"
        )
        XCTAssertEqual(MetricCatalog.sections(in: snapshot).map(\.source), [local, "alpha", "otlp", "zeta"])
    }
}

/// "+ Add Metric…" picker flipped top-alignment, group order, search filtering, IME-safe Escape, and RTL rows.
@MainActor
final class MetricPickerTests: XCTestCase {
    private func entry(_ name: String, id: String) -> MetricCatalogEntry {
        MetricCatalogEntry(ref: .local(MetricName(rawValue: name)), title: .literal(name), shape: .scalar, unit: .one, id: id)
    }

    private func picker(onPick: @escaping (MetricCatalogEntry) -> Void = { _ in }, onDismiss: @escaping () -> Void = {}) -> MetricPickerController {
        MetricPickerController(groups: [
            MetricPickerGroup(title: "Pinned", items: [
                MetricPickerItem(title: "CPU Usage", entry: entry("system.cpu.utilization", id: "cpu")),
                MetricPickerItem(title: "Memory Usage", entry: entry("system.memory.utilization", id: "memory")),
            ]),
            MetricPickerGroup(title: "Graphics", items: [MetricPickerItem(title: "GPU Usage", entry: entry("system.gpu.utilization", id: "gpu"))]),
            MetricPickerGroup(title: "External", items: [MetricPickerItem(title: "Build Queue", entry: entry("probe.push", id: "push"))]),
        ], onPick: onPick, onDismiss: onDismiss)
    }

    func testThePickerOpensWithThePinnedGroupAtTheTop() throws {
        let controller = picker(), view = controller.view
        view.frame = NSRect(x: 0, y: 0, width: 300, height: 380)
        view.layoutSubtreeIfNeeded()
        XCTAssertTrue(controller.isScrollDocumentFlipped)
        XCTAssertEqual(controller.visibleGroupTitles.first, "Pinned")
        XCTAssertEqual(controller.visibleItemTitles.first, "CPU Usage")
        XCTAssertEqual(controller.scrollOrigin, .zero)
        XCTAssertLessThan(try XCTUnwrap(controller.firstGroupMinY), 2)
    }

    func testThePickerKeepsTheCallersGroupOrder() {
        let controller = picker()
        _ = controller.view
        XCTAssertEqual(controller.visibleGroupTitles, ["Pinned", "Graphics", "External"])
        XCTAssertEqual(controller.visibleItemTitles, ["CPU Usage", "Memory Usage", "GPU Usage", "Build Queue"])
    }

    func testSearchFiltersByTitleAndMetricName() {
        let controller = picker()
        _ = controller.view
        for (query, groups, items) in [
            ("memory", ["Pinned"], ["Memory Usage"]),
            ("probe.push", ["External"], ["Build Queue"]),
            ("nothing-matches-this", [], []),
        ] {
            controller.searchText = query
            XCTAssertEqual(controller.visibleGroupTitles, groups)
            XCTAssertEqual(controller.visibleItemTitles, items)
        }
    }

    func testEscapeDismissesWithoutPicking() {
        var picked: MetricCatalogEntry?, dismissed = false
        let controller = picker(onPick: { picked = $0 }, onDismiss: { dismissed = true })
        _ = controller.view
        let editor = NSTextView()
        editor.setMarkedText("ni", selectedRange: NSRange(location: 2, length: 0), replacementRange: NSRange(location: NSNotFound, length: 0))
        XCTAssertTrue(editor.hasMarkedText())
        XCTAssertFalse(controller.cancelOperation(textView: editor))
        XCTAssertFalse(dismissed)
        XCTAssertNil(picked)

        editor.unmarkText()
        XCTAssertTrue(controller.cancelOperation(textView: editor))
        XCTAssertTrue(dismissed)
        XCTAssertNil(picked)
    }

    func testSearchTrimsWhitespaceBeforeFiltering() {
        let controller = picker()
        _ = controller.view
        controller.searchText = "  memory \n"
        XCTAssertEqual(controller.visibleGroupTitles, ["Pinned"])
        XCTAssertEqual(controller.visibleItemTitles, ["Memory Usage"])
        controller.searchText = "   \t  "
        XCTAssertEqual(controller.visibleGroupTitles, ["Pinned", "Graphics", "External"])
        XCTAssertEqual(controller.visibleItemTitles, ["CPU Usage", "Memory Usage", "GPU Usage", "Build Queue"])
    }

    func testRowButtonsStretchFullWidthAndRespectRTLAlignment() throws {
        let controller = picker(), view = controller.view
        view.frame = NSRect(x: 0, y: 0, width: 300, height: 380)
        view.layoutSubtreeIfNeeded()
        let buttons = controller.rowButtons
        XCTAssertEqual(buttons.count, 4)
        for (dir, alignment) in [(NSUserInterfaceLayoutDirection.leftToRight, NSTextAlignment.left), (.rightToLeft, .right)] {
            view.userInterfaceLayoutDirection = dir
            view.needsLayout = true
            view.layoutSubtreeIfNeeded()
            for button in buttons {
                XCTAssertEqual(button.alignment, alignment)
                XCTAssertEqual(button.frame.width, 292, accuracy: 1)
            }
        }
    }
}
