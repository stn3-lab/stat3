import AppKit
import os
import XCTest
@testable import Stat3Charts
@testable import Stat3Model
import Stat3Sources
import Stat3Store
@testable import Stat3UI

/// Deterministic async polling helper that inherits the caller's actor isolation.
func waitUntil(timeout: TimeInterval = 2.0, pollInterval: Duration = .milliseconds(5),
               isolation: isolated (any Actor)? = #isolation, condition: () async -> Bool) async -> Bool {
    let deadline = Date().addingTimeInterval(timeout)
    while Date() < deadline {
        if await condition() { return true }
        try? await Task.sleep(for: pollInterval)
    }
    return await condition()
}

func assertEventually(_ message: String = "", timeout: TimeInterval = 2.0, pollInterval: Duration = .milliseconds(5),
                      isolation: isolated (any Actor)? = #isolation, file: StaticString = #filePath, line: UInt = #line,
                      _ condition: () async -> Bool) async {
    let matched = await waitUntil(timeout: timeout, pollInterval: pollInterval, isolation: isolation, condition: condition)
    XCTAssertTrue(matched, message, file: file, line: line)
}
func assertAsyncEqual<T: Equatable & Sendable>(_ actual: @autoclosure () async throws -> T, _ expected: T, _ message: String = "",
                                    isolation: isolated (any Actor)? = #isolation, file: StaticString = #filePath, line: UInt = #line) async rethrows {
    let value = try await actual()
    XCTAssertEqual(value, expected, message, file: file, line: line)
}
func assertAsyncNil<T: Sendable>(_ actual: @autoclosure () async throws -> T?, _ message: String = "",
                       isolation: isolated (any Actor)? = #isolation, file: StaticString = #filePath, line: UInt = #line) async rethrows {
    let value = try await actual()
    XCTAssertNil(value, message, file: file, line: line)
}
func assertAsyncNotNil<T: Sendable>(_ actual: @autoclosure () async throws -> T?, _ message: String = "",
                          isolation: isolated (any Actor)? = #isolation, file: StaticString = #filePath, line: UInt = #line) async rethrows {
    let value = try await actual()
    XCTAssertNotNil(value, message, file: file, line: line)
}
func unwrapAsync<T: Sendable>(_ actual: @autoclosure () async throws -> T?, _ message: String = "",
                    isolation: isolated (any Actor)? = #isolation, file: StaticString = #filePath, line: UInt = #line) async throws -> T {
    let value = try await actual()
    return try XCTUnwrap(value, message, file: file, line: line)
}

/// Shared offscreen rendering, view-tree inspection, controller, and snapshot fixture helpers for
/// `Stat3UITests`.
@MainActor
enum UITestSupport {
    private typealias M = BuiltinMetrics
    nonisolated static let referenceDate = Date(timeIntervalSince1970: 1_700_000_000)

    /// Offscreen text rendering needs the shared application's font machinery; without it AppKit
    /// draws missing-glyph boxes in a bare XCTest process.
    static func ensureApplication() {
        if NSApplication.shared.activationPolicy() != .accessory { NSApplication.shared.setActivationPolicy(.accessory) }
    }

    static func withLanguage<T>(_ language: AppLanguage, _ body: () throws -> T) rethrows -> T {
        let previous = L10n.shared.language
        L10n.shared.language = language
        defer { L10n.shared.language = previous }
        return try body()
    }

    static func withUnits<T>(_ units: DisplayUnits, _ body: () throws -> T) rethrows -> T {
        let previous = MetricFormatter.currentUnits
        MetricFormatter.currentUnits = units
        defer { MetricFormatter.currentUnits = previous }
        return try body()
    }

    @MainActor private struct VisualDefaultsScope {
        let theme: ColorTheme, chartStyle: ChartStyle, language: AppLanguage, appearance: NSAppearance?
        let increaseContrast: Bool?, units: DisplayUnits, restoreMenus: Bool, mainMenu: NSMenu?, windowsMenu: NSMenu?

        init(_ theme: ColorTheme, _ chartStyle: ChartStyle, _ language: AppLanguage, _ appearance: NSAppearance.Name?, _ increaseContrast: Bool?, _ restoreMenus: Bool) {
            ensureApplication()
            (self.theme, self.chartStyle, self.language, self.appearance, self.increaseContrast, self.units, self.restoreMenus) =
                (DS.theme, DS.chartStyle, L10n.shared.language, NSApp.appearance, DS.Color.increaseContrastOverride, MetricFormatter.currentUnits, restoreMenus)
            (mainMenu, windowsMenu) = restoreMenus ? (NSApp.mainMenu, NSApp.windowsMenu) : (nil, nil)
            (DS.theme, DS.chartStyle, L10n.shared.language, DS.Color.increaseContrastOverride) = (theme, chartStyle, language, increaseContrast)
            if let appearance { NSApp.appearance = NSAppearance(named: appearance) }
        }
        func restore() {
            (DS.theme, DS.chartStyle, L10n.shared.language, NSApp.appearance, DS.Color.increaseContrastOverride, MetricFormatter.currentUnits) =
                (theme, chartStyle, language, appearance, increaseContrast, units)
            if restoreMenus { (NSApp.mainMenu, NSApp.windowsMenu) = (mainMenu, windowsMenu) }
        }
    }

    static func withVisualDefaults<T>(theme: ColorTheme = .aurora, chartStyle: ChartStyle = .fineTicks, language: AppLanguage = .english,
                                      appearance: NSAppearance.Name? = .aqua, increaseContrast: Bool? = false, restoreMenus: Bool = false,
                                      _ body: @MainActor () throws -> T) rethrows -> T {
        let scope = VisualDefaultsScope(theme, chartStyle, language, appearance, increaseContrast, restoreMenus)
        defer { scope.restore() }
        return try body()
    }
    static func withVisualDefaults<T>(theme: ColorTheme = .aurora, chartStyle: ChartStyle = .fineTicks, language: AppLanguage = .english,
                                      appearance: NSAppearance.Name? = .aqua, increaseContrast: Bool? = false, restoreMenus: Bool = false,
                                      _ body: @MainActor () async throws -> T) async rethrows -> T {
        let scope = VisualDefaultsScope(theme, chartStyle, language, appearance, increaseContrast, restoreMenus)
        defer { scope.restore() }
        return try await body()
    }

    static func resolvedCGColor(on view: NSView, _ color: () -> NSColor) -> CGColor? {
        var resolved: CGColor?
        view.effectiveAppearance.performAsCurrentDrawingAppearance { resolved = color().cgColor }
        return resolved
    }

    static func layout(_ page: SettingsPageView, width: CGFloat = DS.Metrics.settingsContentMaxWidth) {
        page.frame = NSRect(x: 0, y: 0, width: width, height: page.contentHeight)
        page.layoutSubtreeIfNeeded()
    }

    // MARK: - View Hierarchy Queries

    static func views<T: NSView>(of type: T.Type, in view: NSView) -> [T] { ((view as? T).map { [$0] } ?? []) + view.subviews.flatMap { views(of: type, in: $0) } }
    static func controls<T: NSControl>(of type: T.Type, in view: NSView) -> [T] { views(of: type, in: view) }
    static func switches(in view: NSView) -> [NSSwitch] { views(of: NSSwitch.self, in: view) }
    static func buttons(in view: NSView) -> [NSButton] { views(of: NSButton.self, in: view) }
    static func popups(in view: NSView) -> [NSPopUpButton] { views(of: NSPopUpButton.self, in: view) }
    static func descendants(of view: NSView) -> [NSView] { views(of: NSView.self, in: view) }
    static func firstScrollView(in view: NSView) -> NSScrollView? { views(of: NSScrollView.self, in: view).first }

    nonisolated static func tempDirectory(prefix: String, in testCase: XCTestCase) throws -> URL {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("\(prefix)-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        testCase.addTeardownBlock { try? FileManager.default.removeItem(at: directory) }
        return directory
    }

    private static var reusableFactorySettings: [AppLanguage: SettingsWindowController] = [:]

    private static func resetSettingsController(_ c: SettingsWindowController) {
        c.window?.orderOut(nil)
        c.window?.makeFirstResponder(nil)
        c.window?.contentView?.appearance = nil
        c.pageView?.appearance = nil
        (c.historyPolicy, c.snapshot, c.currentConfiguration, c.declarationRejected) = (RetentionPolicy(), .empty, Configuration(layouts: []), [])
        (c.menuBarAvailableWidth, c.menuBarAreaEstimated, c.loginItemService, c.declarationsDirectory) = (nil, false, NoopLoginItemService(), nil)
        (c.historyDatabasePath, c.historyDatabaseSize, c.historyClearFailed, c.backupStatus, c.localAIPresetStatus) = (nil, nil, false, nil, nil)
        (c.pasteboard, c.copyText, c.onAction) = (.general, nil, nil)
        if let p = c.pageView { (p.showsDiagnostics, p.showsOTLPGuide, p.catalogSearch, p.showAllCatalogs, p.edgeDemoBeat) = (false, false, [:], [], .hover) }
    }

    static func settingsWindow(settings: UserSettings = .factory, page: SettingsWindowController.Page? = nil, module: PopupModule? = nil,
                               width: CGFloat = 848, height: CGFloat = 640, orderFront: Bool = false, fresh: Bool = false,
                               configure: (SettingsWindowController) -> Void = { _ in }, onChange: ((UserSettings) -> Void)? = nil) throws -> (controller: SettingsWindowController, content: NSView) {
        let initialPage = page ?? (module != nil ? .modules : .overview), language = L10n.shared.language, forceFresh = fresh || onChange != nil
        let controller: SettingsWindowController, reused: Bool
        if !forceFresh, settings == .factory, let cached = reusableFactorySettings[language], cached.pageView != nil {
            resetSettingsController(cached)
            (controller, reused) = (cached, true)
        } else {
            controller = SettingsWindowController(settings: settings, initialPage: initialPage, onChange: onChange ?? { _ in })
            if !forceFresh, settings == .factory { reusableFactorySettings[language] = controller }
            reused = false
        }
        configure(controller)
        if orderFront, let window = controller.window { WindowPresentation.present(window) }
        if let module { controller.selectModule(module) } else if reused, controller.selectedPage == initialPage { controller.pageView?.show() } else { controller.select(initialPage) }
        let targetSize = NSSize(width: width, height: height), content = try XCTUnwrap(controller.window?.contentView)
        if let window = controller.window, window.frame.size != targetSize { window.setFrame(NSRect(origin: .zero, size: targetSize), display: false) }
        if content.frame.size != targetSize { content.frame = NSRect(origin: .zero, size: targetSize) }
        content.layoutSubtreeIfNeeded()
        return (controller, content)
    }

    static func trigger(_ control: NSControl) { control.sendAction(control.action, to: control.target) }
    static func setSwitch(_ toggle: NSSwitch, _ state: NSControl.StateValue) {
        toggle.state = state
        trigger(toggle)
    }
    static func selectPopup(_ popup: NSPopUpButton, at index: Int) {
        popup.selectItem(at: index)
        trigger(popup)
    }
    static func selectSegment(_ control: NSSegmentedControl, at index: Int) {
        control.selectedSegment = index
        trigger(control)
    }
    static func settings(_ configure: (inout UserSettings) -> Void) -> UserSettings {
        var value = UserSettings.factory
        configure(&value)
        return value
    }
    static func settings(for module: PopupModule, _ edit: (inout ModulePanelSettings) -> Void) -> UserSettings {
        settings {
            var panel = $0.panelSettings(for: module)
            edit(&panel)
            $0.setPanelSettings(panel, for: module)
        }
    }
    static func laidOutContent(of controller: SettingsWindowController, size: NSSize? = nil) throws -> NSView {
        let content = try XCTUnwrap(controller.window?.contentView)
        if let size { content.frame = NSRect(origin: .zero, size: size) }
        content.layoutSubtreeIfNeeded()
        return content
    }
    static func writeBackup(settings: UserSettings, configuration: Configuration = .factory, in directory: URL, named name: String) throws -> URL {
        let url = directory.appendingPathComponent(name)
        try ConfigurationBackup(settings: settings, configuration: configuration).encoded().write(to: url, options: .atomic)
        return url
    }
    static func decode<T: Decodable>(_ type: T.Type, _ json: String) throws -> T { try JSONDecoder().decode(type, from: Data(json.utf8)) }
    static func roundTrip<T: Codable>(_ value: T) throws -> T { try JSONDecoder().decode(T.self, from: JSONEncoder().encode(value)) }
    static func presenter(prefix: String, in testCase: XCTestCase) throws -> (session: ConfigurationSession, presenter: SurfacePresenter) {
        let session = ConfigurationSession(files: ConfigurationStore(directory: try tempDirectory(prefix: prefix, in: testCase)))
        return (session, SurfacePresenter(session: session, machine: .appleSilicon))
    }
    static func withSettingsApp(prefix: String, page: SettingsWindowController.Page, start: Bool = true, configure: (inout UserSettings) -> Void = { _ in },
                                in testCase: XCTestCase, _ body: (AppController, ConfigurationStore, SettingsPageView) throws -> Void) throws {
        let (app, files) = try appController(prefix: prefix, configure: configure, in: testCase)
        if start { app.start() }
        defer { app.stop() }
        app.showSettings(page: page)
        try body(app, files, try XCTUnwrap(app.settingsPageView))
    }
    static func otlpDescriptor(_ name: MetricName, resource: ResourceID = "worker-1", instrument: Instrument = .gauge,
                               unit: MetricUnit = .one, shape: MetricShape = .scalar, semantics: MetricSemantics = .other) throws -> MetricDescriptor {
        try MetricDescriptor(identity: MetricIdentity(source: "otlp", resource: resource, name: name),
                             instrument: instrument, unit: unit, shape: shape, semantics: semantics)
    }
    nonisolated static func otlpRef(_ name: MetricName, resource: ResourceID = "worker-1") -> MetricRef {
        MetricRef(source: "otlp", resource: .id(resource), name: name)
    }
    static func renderScaledBitmap(_ view: NSView, appearance: NSAppearance.Name? = .darkAqua) throws -> (rep: NSBitmapImageRep, scale: CGFloat) {
        let rep = try XCTUnwrap(renderBitmap(view, appearance: appearance))
        return (rep, CGFloat(rep.pixelsWide) / view.bounds.width)
    }
    private static func firstLabeled<T: NSControl>(_ type: T.Type, _ key: LocalizationKey, in view: NSView) -> T? {
        let label = L10n.shared.text(key)
        return controls(of: type, in: view).first { $0.accessibilityLabel() == label }
    }
    static func switchLabeled(_ key: LocalizationKey, in view: NSView) -> NSSwitch? { firstLabeled(NSSwitch.self, key, in: view) }
    static func popupLabeled(_ key: LocalizationKey, in view: NSView) -> NSPopUpButton? { firstLabeled(NSPopUpButton.self, key, in: view) }
    static func segmentedLabeled(_ key: LocalizationKey, in view: NSView) -> NSSegmentedControl? { firstLabeled(NSSegmentedControl.self, key, in: view) }
    static func sliderLabeled(_ key: LocalizationKey, in view: NSView) -> NSSlider? { firstLabeled(NSSlider.self, key, in: view) }
    static func navigationButtons(in view: NSView) -> [SettingsRowButton] { views(of: SettingsRowButton.self, in: view) }
    static func buttonTitled(_ key: LocalizationKey, in view: NSView) -> NSButton? { buttons(in: view).first { $0.title == L10n.shared.text(key) } }
    static func buttonsWithToolTip(_ key: LocalizationKey, in view: NSView) -> [NSButton] { buttons(in: view).filter { $0.toolTip == L10n.shared.text(key) } }
    static func buttonWithToolTip(_ key: LocalizationKey, in view: NSView) -> NSButton? { buttonsWithToolTip(key, in: view).first }
    static func otlpSnapshot(received: Int = 0, dropped: Int = 0, listener: OTLPListenerState? = .listening(port: 4318), includeHealth: Bool = true) -> AppSnapshot {
        AppSnapshot(sourceHealth: includeHealth ? ["otlp": SourceHealth(receivedBatches: received, droppedBatches: dropped)] : [:], otlpListener: listener)
    }
    nonisolated static func iface(_ name: String, service: String? = "Wi-Fi", ip: String? = nil, addresses: [NetworkAddress] = [],
                                  up: Bool = true, wifi: Bool = false, vpn: Bool = false, mac: String? = nil,
                                  ipv4: NetworkIPv4? = nil, ipv6: NetworkIPv6? = nil, wifiInfo: NetworkWiFi? = nil) -> NetworkInterfaceInfo {
        NetworkInterfaceInfo(name: name, serviceName: service, addresses: (ip.map { [NetworkAddress(text: $0, kind: .ipv4)] } ?? []) + addresses,
                             isUp: up, macAddress: mac, ipv4: ipv4, ipv6: ipv6, wifi: wifiInfo, isWiFi: wifi, isVPN: vpn)
    }
    nonisolated static func points(_ offsets: [(TimeInterval, Double)], from base: Date = referenceDate) -> [ChartPoint] {
        offsets.map { ChartPoint(timestamp: base.addingTimeInterval($0.0), value: $0.1) }
    }
    static func diskIO(_ direction: String, _ value: Double, at now: Date = referenceDate, freshness: Freshness? = nil, wave: Bool = false) -> ChartSeries {
        wave ? panelWaveSeries(M.diskIO, value, attributes: ["direction": direction], at: now) : series(M.diskIO, value, attributes: ["direction": direction], at: now, freshness: freshness)
    }
    static func networkIO(_ direction: String, _ value: Double, at now: Date = referenceDate, freshness: Freshness? = nil, pointCount: Int = 1) -> ChartSeries {
        series(M.networkIO, value, attributes: ["direction": direction], at: now, freshness: freshness, pointCount: pointCount)
    }
    static func networkIO(_ direction: String, points offsets: [(TimeInterval, Double)], at now: Date = referenceDate) -> ChartSeries {
        series(M.networkIO, points: points(offsets, from: now), attributes: ["direction": direction], at: now)
    }
    nonisolated static func mirroredNetworkCard(_ metric: BuiltinMetric = M.networkIO) -> Card {
        .singleChart(ChartBinding(chart: .mirroredBars, metrics: [.local(metric.name, attributes: ["direction": "transmit"]), .local(metric.name, attributes: ["direction": "receive"])]))
    }
    static func networkInterfacesSnapshot(includeInactive: Bool = true) -> AppSnapshot {
        AppSnapshot(network: NetworkDetails(interfaces: [iface("en0", ip: "192.168.1.20", wifi: true)] + (includeInactive ? [iface("en9", service: "Thunderbolt", up: false)] : []), location: nil))
    }
    static func anchoredStatusBarButton(frame: NSRect) -> (window: NSWindow, button: NSStatusBarButton) {
        let window = NSWindow(contentRect: frame, styleMask: .borderless, backing: .buffered, defer: false), button = NSStatusBarButton(frame: NSRect(x: 0, y: 6, width: frame.width, height: 24))
        WindowPresentation.configure(window)
        window.contentView?.addSubview(button)
        return (window, button)
    }
    static func drainMainTasks() async {
        await Task.yield()
        await Task.yield()
    }
    static func post(_ center: NotificationCenter, _ names: Notification.Name...) { names.forEach { center.post(name: $0, object: nil) } }
    nonisolated static func config(with layouts: [SurfaceLayout]) -> Configuration {
        var c = Configuration.factory
        layouts.forEach { c.setLayout($0) }
        return c
    }
    static func emitSample(_ source: TestMetricSource, descriptor: MetricDescriptor, value: Double, interval: TimeInterval = 5) async throws -> SeriesKey {
        let key = SeriesKey(metric: descriptor.identity, attributes: .empty)
        await source.emit(SourceBatch(descriptors: [descriptor], samples: [try Sample(series: key, timestamp: Date(), value: .scalar(value))], expectedIntervals: [key: interval]))
        return key
    }
    static func emitLocal(_ source: TestMetricSource, _ metric: BuiltinMetric, value: Double) async throws -> SeriesKey {
        try await emitSample(source, descriptor: metric.descriptor(source: "local", resource: "local"), value: value)
    }
    static func hostWindow(for view: NSView, defer flag: Bool = true) -> NSWindow {
        let window = NSWindow(contentRect: view.frame, styleMask: [.borderless], backing: .buffered, defer: flag)
        window.isReleasedWhenClosed = false
        window.contentView = view
        WindowPresentation.configure(window)
        return window
    }
    static func modulePanel(_ module: PopupModule, snapshot: AppSnapshot = .empty, processes: [ProcessSample]? = nil, settings: ModulePanelSettings? = nil,
                            fanCount: Int = 1, sensorModel: String? = nil, showsTrendViewport: Bool = false, hosted: Bool = false) -> ModulePanelView {
        let resolved = settings ?? .default(for: module)
        let view = ModulePanelView(model: PanelCatalog.model(for: module, settings: resolved, fanCount: fanCount, sensorModel: sensorModel),
                                   snapshot: snapshot, processes: processes, settings: resolved, showsTrendViewport: showsTrendViewport)
        view.frame = NSRect(origin: .zero, size: view.preferredSize)
        if hosted { _ = hostWindow(for: view) }
        view.layoutSubtreeIfNeeded()
        return view
    }
    static func rowIndex(_ id: String, in view: ModulePanelView) throws -> Int { try XCTUnwrap(view.rows.firstIndex { $0.id == id }) }
    static func historyCard(title: String, series: [ChartSeries] = [], window: HistoryWindow = .hour, scaleMaximum: Double? = nil,
                            showsDiskTotals: Bool = false, chart: HistoryChartKind = .bars, honorsFreshness: Bool = false) -> HistoryPanelView {
        let card = HistoryPanelView(title: title, reading: ChartReading(series: series), window: window,
                                    scaleMaximum: scaleMaximum, showsDiskTotals: showsDiskTotals, chart: chart, honorsFreshness: honorsFreshness)
        card.frame = NSRect(origin: .zero, size: HistoryPanelView.preferredSize(showsDiskTotals: showsDiskTotals))
        return card
    }
    static func bitmap(_ image: NSImage) throws -> NSBitmapImageRep { try XCTUnwrap(NSBitmapImageRep(data: try XCTUnwrap(image.tiffRepresentation))) }
    static func colorDistance(_ a: NSColor, _ b: NSColor) -> CGFloat {
        abs(a.redComponent - b.redComponent) + abs(a.greenComponent - b.greenComponent) + abs(a.blueComponent - b.blueComponent)
    }
    static func srgbPixel(_ rep: NSBitmapImageRep, scale: CGFloat, _ x: CGFloat, _ y: CGFloat) throws -> NSColor {
        let px = max(0, min(rep.pixelsWide - 1, Int(floor(x * scale))))
        let py = max(0, min(rep.pixelsHigh - 1, Int(floor(y * scale))))
        return try XCTUnwrap(rep.colorAt(x: px, y: py)?.usingColorSpace(.sRGB))
    }
    static func assertApprox(_ pairs: [(CGFloat, CGFloat)], accuracy: CGFloat = 0.5, file: StaticString = #filePath, line: UInt = #line) {
        for (a, b) in pairs { XCTAssertEqual(a, b, accuracy: accuracy, file: file, line: line) }
    }
    static func assertPixelRole(_ rep: NSBitmapImageRep, scale: CGFloat, at point: NSPoint, role: ColorRole,
                                matches: Bool = true, accuracy: CGFloat = 0.03, file: StaticString = #filePath, line: UInt = #line) throws {
        let actual = try srgbPixel(rep, scale: scale, point.x, point.y), expected = try XCTUnwrap(matches ? srgbColor(role) : DS.Color.data(role).usingColorSpace(.sRGB), file: file, line: line)
        if matches { assertApprox([(actual.redComponent, expected.redComponent), (actual.greenComponent, expected.greenComponent), (actual.blueComponent, expected.blueComponent)], accuracy: accuracy, file: file, line: line) }
        else { XCTAssertGreaterThan(colorDistance(actual, expected), 0.1, file: file, line: line) }
    }
    static func assertRect(_ rect: NSRect, inside container: NSRect, accuracy: CGFloat = 0, _ message: String = "", file: StaticString = #filePath, line: UInt = #line) {
        let suffix = message.isEmpty ? "" : " (\(message))"
        for (label, ok) in [("minX", rect.minX >= container.minX - accuracy), ("maxX", rect.maxX <= container.maxX + accuracy),
                            ("minY", rect.minY >= container.minY - accuracy), ("maxY", rect.maxY <= container.maxY + accuracy)] { XCTAssertTrue(ok, "\(label)\(suffix)", file: file, line: line) }
    }
    static func opaquePixelCount(in rep: NSBitmapImageRep, xRange: Range<Int>? = nil, yRange: Range<Int>? = nil, minAlpha: CGFloat = 0.05) -> Int {
        let xs = (xRange ?? 0..<rep.pixelsWide).clamped(to: 0..<rep.pixelsWide), ys = (yRange ?? 0..<rep.pixelsHigh).clamped(to: 0..<rep.pixelsHigh)
        return ys.reduce(0) { sum, y in sum + xs.count { (rep.colorAt(x: $0, y: y)?.alphaComponent ?? 0) > minAlpha } }
    }
    static func inkCount(in rep: NSBitmapImageRep, viewWidth: CGFloat, rect: NSRect, minAlpha: CGFloat = 0.2) -> Int {
        let scale = CGFloat(rep.pixelsWide) / viewWidth
        return opaquePixelCount(in: rep, xRange: Int(rect.minX * scale)..<Int(rect.maxX * scale), yRange: Int(rect.minY * scale)..<Int(rect.maxY * scale), minAlpha: minAlpha)
    }
    static func cardView(_ card: Card, snapshot: AppSnapshot? = nil, width: CGFloat = DS.Metrics.popupWidth, height: CGFloat? = nil) -> CardView {
        let view = CardView(card: card)
        view.frame = NSRect(x: 0, y: 0, width: width, height: height ?? view.cardHeight)
        if let snapshot { view.update(snapshot) }
        view.layoutSubtreeIfNeeded()
        return view
    }
    static func withFreshProcessCache<T>(_ body: @MainActor () throws -> T) rethrows -> T {
        ModulePanelView.resetProcessPresentationCache()
        defer { ModulePanelView.resetProcessPresentationCache() }
        return try body()
    }
    static func fillProcessCache(count: Int, pidBase: Int, prefix: String = "tool", dir: String = "/usr/bin", icon: NSImage?) {
        for i in 0..<count {
            _ = ModulePanelView.processPresentation(for: ProcessSample(pid: Int32(pidBase + i), name: "\(prefix)-\(i)", cpuFraction: 0.01, memoryBytes: 1),
                                                    executablePath: { _ in "\(dir)/\(prefix)-\(i)" }, runningApp: { _ in nil }, iconLoader: { _ in icon })
        }
    }
    static func solidIcon(_ color: NSColor, size: CGFloat = 16) -> NSImage {
        NSImage(size: NSSize(width: size, height: size), flipped: false) { rect in
            color.setFill()
            rect.fill()
            return true
        }
    }

    final class FakeLoginItemService: LoginItemService {
        var status: LoginItemStatus, nextError: Error?, openSettingsCalls = 0
        var isEnabled: Bool {
            get { status == .enabled }
            set { status = newValue ? .enabled : .notRegistered }
        }
        init(status: LoginItemStatus = .notRegistered) { self.status = status }
        func setEnabled(_ enabled: Bool) throws {
            if let nextError { throw nextError }
            status = enabled ? .enabled : .notRegistered
        }
        func openSystemSettingsLoginItems() { openSettingsCalls += 1 }
    }

    static func menuBarLayout(_ cards: [Card]) -> SurfaceLayout { SurfaceLayout(surface: .menuBar, cards: cards) }

    /// Raw sRGB 8-bit RGBA raster buffer for fast pixel assertions without per-pixel `NSColor` overhead.
    struct PixelGrid {
        let width, height: Int, scale: CGFloat, bytes: [UInt8]
        @inline(__always) func rgba(x: Int, y: Int) -> (r: Int, g: Int, b: Int, a: Int) {
            let i = (y * width + x) * 4
            return (Int(bytes[i]), Int(bytes[i + 1]), Int(bytes[i + 2]), Int(bytes[i + 3]))
        }
        func differingPixelCount(from other: PixelGrid, xRange: ClosedRange<Int>, yRange: ClosedRange<Int>, threshold: Int = 38) -> Int {
            yRange.reduce(0) { sum, y in
                sum + xRange.count { x in
                    let i = (y * width + x) * 4
                    return abs(Int(bytes[i]) - Int(other.bytes[i])) + abs(Int(bytes[i + 1]) - Int(other.bytes[i + 1])) + abs(Int(bytes[i + 2]) - Int(other.bytes[i + 2])) > threshold
                }
            }
        }
        func pixelRanges(for rect: NSRect?) -> (xs: Range<Int>, ys: Range<Int>) {
            guard let rect else { return (0..<width, 0..<height) }
            return (max(0, Int(floor(rect.minX * scale)))..<min(width, Int(ceil(rect.maxX * scale))),
                    max(0, Int(floor(rect.minY * scale)))..<min(height, Int(ceil(rect.maxY * scale))))
        }
        func count(in rect: NSRect? = nil, stride step: Int = 1, where predicate: ((r: Int, g: Int, b: Int, a: Int)) -> Bool) -> Int {
            let (xs, ys) = pixelRanges(for: rect)
            var total = 0
            for y in Swift.stride(from: ys.lowerBound, to: ys.upperBound, by: step) {
                for x in Swift.stride(from: xs.lowerBound, to: xs.upperBound, by: step) where predicate(rgba(x: x, y: y)) { total += 1 }
            }
            return total
        }
        func horizontalCentroid(in rect: NSRect? = nil, minAlpha: Int = 24) -> (centroid: CGFloat, count: Int) {
            let (xs, ys) = pixelRanges(for: rect)
            var weightedX = 0.0, matched = 0
            for y in ys {
                for x in xs where rgba(x: x, y: y).a > minAlpha {
                    weightedX += Double(x) / Double(scale)
                    matched += 1
                }
            }
            return (matched > 0 ? CGFloat(weightedX / Double(matched)) : 0, matched)
        }
    }

    static func rasterizeRGBA(_ view: NSView, appearance: NSAppearance.Name = .aqua, opaqueBackground: NSColor? = nil) -> PixelGrid? {
        guard let rep = renderBitmap(view, appearance: appearance), let cgImage = rep.cgImage,
              let srgb = CGColorSpace(name: CGColorSpace.sRGB) else { return nil }
        let width = rep.pixelsWide, height = rep.pixelsHigh, rect = CGRect(x: 0, y: 0, width: width, height: height)
        var bytes = [UInt8](repeating: 0, count: width * height * 4)
        let ok = bytes.withUnsafeMutableBytes { buf -> Bool in
            guard let ctx = CGContext(data: buf.baseAddress, width: width, height: height, bitsPerComponent: 8,
                                      bytesPerRow: width * 4, space: srgb, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return false }
            if let bg = opaqueBackground {
                ctx.setFillColor(bg.cgColor)
                ctx.fill(rect)
            }
            ctx.draw(cgImage, in: rect)
            return true
        }
        return ok ? PixelGrid(width: width, height: height, scale: view.bounds.width > 0 ? CGFloat(width) / view.bounds.width : 1, bytes: bytes) : nil
    }

    static func texts(in view: NSView, includeButtons: Bool = true, includeEmpty: Bool = false) -> [String] {
        var result: [String] = []
        if let text = (view as? NSTextField)?.stringValue, includeEmpty || !text.isEmpty { result.append(text) }
        if includeButtons, let title = (view as? NSButton)?.title, includeEmpty || !title.isEmpty { result.append(title) }
        return result + view.subviews.flatMap { texts(in: $0, includeButtons: includeButtons, includeEmpty: includeEmpty) }
    }

    // MARK: - Offscreen Rendering & Visual Capture

    static func renderBitmap(_ view: NSView, appearance: NSAppearance.Name? = .aqua) -> NSBitmapImageRep? {
        if let appearance { view.appearance = NSAppearance(named: appearance) }
        guard let rep = view.bitmapImageRepForCachingDisplay(in: view.bounds) else { return nil }
        view.cacheDisplay(in: view.bounds, to: rep)
        return rep
    }
    static func renderPNG(_ view: NSView, appearance: NSAppearance.Name? = nil) throws -> Data {
        try XCTUnwrap(try XCTUnwrap(renderBitmap(view, appearance: appearance)).representation(using: .png, properties: [:]))
    }
    static func renderImage(_ image: NSImage, scale: CGFloat) throws -> NSBitmapImageRep {
        let rep = try XCTUnwrap(NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: Int(image.size.width * scale), pixelsHigh: Int(image.size.height * scale),
                                                 bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0))
        rep.size = image.size
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
        image.draw(in: NSRect(origin: .zero, size: image.size))
        NSGraphicsContext.restoreGraphicsState()
        return rep
    }
    private static func compositePNG(size: NSSize, background: NSColor, appearance: NSAppearance.Name? = nil, draw: @escaping () -> Void) -> Data? {
        let image = NSImage(size: size, flipped: false) { rect in
            background.setFill()
            rect.fill()
            NSGraphicsContext.current?.imageInterpolation = .high
            draw()
            return true
        }
        var tiff: Data?
        if let appearance, let resolved = NSAppearance(named: appearance) { resolved.performAsCurrentDrawingAppearance { tiff = image.tiffRepresentation } } else { tiff = image.tiffRepresentation }
        return tiff.flatMap(NSBitmapImageRep.init)?.representation(using: .png, properties: [:])
    }
    private static func writeCapturedPNG(_ png: Data?, to path: String, named name: String, file: StaticString, line: UInt) throws {
        guard let png else { return XCTFail("could not encode \(name)", file: file, line: line) }
        let directory = URL(fileURLWithPath: path, isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try png.write(to: directory.appendingPathComponent("\(name).png"))
    }
    static func saveRender(_ view: NSView, named name: String, respectDarkEnv: Bool = false, file: StaticString = #filePath, line: UInt = #line) {
        guard let dir = ProcessInfo.processInfo.environment["STAT3_RENDER_DIR"] else { return }
        let dark = respectDarkEnv && ProcessInfo.processInfo.environment["STAT3_RENDER_APPEARANCE"] == "dark", rect = NSRect(origin: .zero, size: view.bounds.size)
        guard let rep = renderBitmap(view, appearance: dark ? .darkAqua : .aqua) else { return XCTFail("could not allocate a bitmap for \(name)", file: file, line: line) }
        try? writeCapturedPNG(compositePNG(size: rect.size, background: dark ? NSColor(white: 0.12, alpha: 1) : .windowBackgroundColor) { rep.draw(in: rect) }, to: dir, named: name, file: file, line: line)
    }
    static func captureSnapshot(_ view: NSView, name: String, appearance: NSAppearance.Name = .darkAqua, vector: Bool = true, compositeBacking: Bool = true, file: StaticString = #filePath, line: UInt = #line) throws {
        guard let path = ProcessInfo.processInfo.environment["STAT3_SNAPSHOT_DIR"], !path.isEmpty else { return }
        view.appearance = NSAppearance(named: appearance)
        view.layoutSubtreeIfNeeded()
        let rect = NSRect(origin: .zero, size: view.bounds.size), encoded: Data?
        if vector {
            var pdf: Data?
            NSAppearance(named: appearance)?.performAsCurrentDrawingAppearance { pdf = view.dataWithPDF(inside: view.bounds) }
            guard let img = pdf.flatMap(NSImage.init(data:)) else { return XCTFail("could not rasterize \(name)", file: file, line: line) }
            encoded = compositePNG(size: rect.size, background: DS.Color.panelSurfaceBacking, appearance: appearance) { img.draw(in: rect) }
        } else if let rep = renderBitmap(view, appearance: nil) {
            encoded = compositeBacking ? compositePNG(size: rect.size, background: DS.Color.panelSurfaceBacking) { rep.draw(in: rect) } : try XCTUnwrap(rep.representation(using: .png, properties: [:]), file: file, line: line)
        } else {
            if compositeBacking { XCTFail("could not allocate a bitmap for \(name)", file: file, line: line) }
            return
        }
        try writeCapturedPNG(encoded, to: path, named: name, file: file, line: line)
    }

    // MARK: - Controllers & UI Fixtures

    static func statusItemController(onToggle: @escaping () -> Void = {}, onSettings: @escaping () -> Void = {},
                                     onEditPopup: @escaping () -> Void = {}, onEditMenuBar: @escaping () -> Void = {},
                                     availableWidthProvider: (() -> (width: CGFloat, estimated: Bool)?)? = { nil }) -> StatusItemController {
        let controller = StatusItemController(onToggle: onToggle, onSettings: onSettings, onEditPopup: onEditPopup, onEditMenuBar: onEditMenuBar)
        controller.availableWidthProvider = availableWidthProvider
        return controller
    }
    static func appController(prefix: String, configure: (inout UserSettings) -> Void = { _ in }, in testCase: XCTestCase) throws -> (controller: AppController, files: ConfigurationStore) {
        let files = ConfigurationStore(directory: try tempDirectory(prefix: prefix, in: testCase))
        try files.saveSettings(settings(configure))
        return (AppController(files: files, machine: .appleSilicon), files)
    }
    static func testApp(prefix: String, lowPowerModeProvider: @escaping () -> Bool = { false }, prepareFiles: ((ConfigurationStore) throws -> Void)? = nil,
                        sourceFactory: @escaping (UserSettings) -> any MetricSource, in testCase: XCTestCase) throws -> (app: AppController, files: ConfigurationStore, workspace: NotificationCenter, power: NotificationCenter) {
        let files = ConfigurationStore(directory: try tempDirectory(prefix: prefix, in: testCase))
        try prepareFiles?(files)
        let workspace = NotificationCenter(), power = NotificationCenter()
        return (AppController(files: files, machine: .appleSilicon, workspaceNotificationCenter: workspace, powerStateNotificationCenter: power,
                              lowPowerModeProvider: lowPowerModeProvider, sourceFactory: sourceFactory), files, workspace, power)
    }
    static func popupEntries(_ count: Int) -> [PopupCardEntry] {
        (0..<count).map { PopupCardEntry(view: CardView(binding: binding(M.cpuUtilization, chart: .value)), cardIndex: $0) }
    }
    static func popupContent(rows: [PopupCardEntry], isEditing: Bool = false, toolRow: ToolRow = .factory) -> PopupContentView {
        let content = PopupContentView(rows: rows, isEditing: isEditing, toolRow: toolRow)
        content.frame = NSRect(origin: .zero, size: content.contentSize)
        content.layout()
        return content
    }
    static func popupContent(_ count: Int, isEditing: Bool = false, toolRow: ToolRow = .factory) -> PopupContentView { popupContent(rows: popupEntries(count), isEditing: isEditing, toolRow: toolRow) }
    static func hostedPopupContent(_ count: Int, isEditing: Bool = false, toolRow: ToolRow = .factory, defer flag: Bool = true) -> (content: PopupContentView, window: NSWindow) {
        let content = popupContent(count, isEditing: isEditing, toolRow: toolRow), window = hostWindow(for: content, defer: flag)
        content.layout()
        return (content, window)
    }
    static func popupLayout(modules: [PopupModule]) -> SurfaceLayout {
        SurfaceLayout(surface: .popup, cards: modules.map { .singleChart(ChartBinding(chart: .value, metrics: [.local($0.primaryMetricName)], title: .localized($0.titleKey))) })
    }
    static func popupController(mode: PopupNavigationMode = .dualColumn, layout: SurfaceLayout, snapshot: AppSnapshot = .empty) -> PopupController {
        let controller = PopupController()
        controller.setNavigationMode(mode)
        controller.present(layout: layout, snapshot: snapshot)
        return controller
    }
    static func tokenSeries(resource: ResourceID = "worker-1", name: MetricName = "ai.tokens.rate", value: Double,
                            shortTitle: String? = nil, role: ColorRole = .primary, attributes: MetricAttributes = [:], at stamp: Date = referenceDate) -> ChartSeries {
        customSeries(resource: resource, name: name, points: [ChartPoint(timestamp: stamp, value: value)],
                     title: "Tokens/s", shortTitle: shortTitle, role: role, attributes: attributes, at: stamp)
    }
    static func otlpTokenSnapshot(metric: MetricName = "ai.tokens.rate", value: Double, at stamp: Date = referenceDate, includePrior: Bool = false) -> AppSnapshot {
        snapshot([customSeries(resource: "worker-1", name: metric, points: points((includePrior ? [(-10, value - 5)] : []) + [(0, value)], from: stamp), title: "Tokens/s", role: .accent, at: stamp)], at: stamp)
    }
    static func windowCenter(of view: NSView) -> NSPoint { view.convert(NSPoint(x: view.bounds.midX, y: view.bounds.midY), to: nil) }
    private static func emitMouse(_ type: NSEvent.EventType, to view: NSView, at point: NSPoint, windowNumber: Int) -> Bool {
        let isMove = type == .mouseMoved
        guard let event = NSEvent.mouseEvent(with: type, location: point, modifierFlags: [], timestamp: 0, windowNumber: windowNumber,
                                             context: nil, eventNumber: 0, clickCount: isMove ? 0 : 1, pressure: isMove ? 0 : 1) else { return false }
        switch type {
        case .leftMouseDown: view.mouseDown(with: event)
        case .leftMouseDragged: view.mouseDragged(with: event)
        case .leftMouseUp: view.mouseUp(with: event)
        case .mouseMoved: view.mouseMoved(with: event)
        default: break
        }
        return true
    }
    static func sendWindowMouse(_ type: NSEvent.EventType, to view: NSView, at point: NSPoint, windowNumber: Int) throws {
        XCTAssertTrue(emitMouse(type, to: view, at: point, windowNumber: windowNumber), "could not synthesize \(type)")
    }
    static func dragInWindow(_ view: NSView, from start: NSPoint, to end: NSPoint, windowNumber: Int, release: Bool = true) throws {
        for (type, point) in [(.leftMouseDown, start), (.leftMouseDragged, end)] + (release ? [(.leftMouseUp, end)] : []) as [(NSEvent.EventType, NSPoint)] {
            try sendWindowMouse(type, to: view, at: point, windowNumber: windowNumber)
        }
    }
    static func sendMouse(_ type: NSEvent.EventType, to view: NSView, flippedPoint: NSPoint, window: NSWindow? = nil) {
        let pt = NSPoint(x: flippedPoint.x, y: view.bounds.height - flippedPoint.y)
        if !emitMouse(type, to: view, at: pt, windowNumber: (window ?? view.window)?.windowNumber ?? 0) { XCTFail("could not synthesize \(type)") }
    }
    static func click(_ view: NSView, at flippedPoint: NSPoint, window: NSWindow? = nil, up: Bool = true) {
        sendMouse(.leftMouseDown, to: view, flippedPoint: flippedPoint, window: window)
        if up { sendMouse(.leftMouseUp, to: view, flippedPoint: flippedPoint, window: window) }
    }
    static func drag(_ view: NSView, from start: NSPoint, to end: NSPoint, window: NSWindow? = nil) {
        for (type, point) in [(.leftMouseDown, start), (.leftMouseDragged, end), (.leftMouseUp, end)] as [(NSEvent.EventType, NSPoint)] { sendMouse(type, to: view, flippedPoint: point, window: window) }
    }
    static func key(_ chars: String, code: UInt16, modifiers: NSEvent.ModifierFlags = [], in window: NSWindow) throws -> NSEvent {
        try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: modifiers, timestamp: 0, windowNumber: window.windowNumber,
                                       context: nil, characters: chars, charactersIgnoringModifiers: chars, isARepeat: false, keyCode: code))
    }
    static func tabEvent(in window: NSWindow, shift: Bool = false) throws -> NSEvent { try key("\t", code: 48, modifiers: shift ? [.shift] : [], in: window) }
    static func binding(_ metric: BuiltinMetric, chart: ChartKind = .bars, attributes: MetricAttributes? = nil) -> ChartBinding { ChartBinding(chart: chart, metrics: [.local(metric.name, attributes: attributes)]) }
    static func card(_ metric: BuiltinMetric, chart: ChartKind = .value, attributes: MetricAttributes? = nil) -> Card { .singleChart(binding(metric, chart: chart, attributes: attributes)) }
    static func srgbColor(_ role: ColorRole, appearance: NSAppearance.Name = .darkAqua) -> NSColor? {
        var resolved: NSColor?
        NSAppearance(named: appearance)?.performAsCurrentDrawingAppearance { resolved = DS.Color.data(role).usingColorSpace(.sRGB) }
        return resolved
    }

    // MARK: - Series & Snapshot Builders

    private static func makeSeries(source: SourceID = "local", resource: ResourceID = "local", name: MetricName, display: MetricDisplay,
                                   points: [ChartPoint], attributes: MetricAttributes = [:], at now: Date = referenceDate,
                                   freshness: Freshness? = nil, expectedInterval: TimeInterval? = 2) -> ChartSeries {
        ChartSeries(key: SeriesKey(metric: MetricIdentity(source: source, resource: resource, name: name), attributes: attributes),
                    display: display, points: points, latest: points.last,
                    freshness: freshness ?? .fresh(receivedAt: points.last?.timestamp ?? now), expectedInterval: expectedInterval)
    }
    static func customSeries(source: SourceID = "otlp", resource: ResourceID = "host", name: MetricName, points: [ChartPoint],
                             title: String? = nil, shortTitle: String? = nil, format: MetricFormat = .number(fractionDigits: 1),
                             role: ColorRole = .primary, attributes: MetricAttributes = [:], at now: Date = referenceDate,
                             freshness: Freshness? = nil, expectedInterval: TimeInterval? = 2) -> ChartSeries {
        makeSeries(source: source, resource: resource, name: name,
                   display: MetricDisplay(title: .literal(title ?? name.rawValue), shortTitle: shortTitle.map { .literal($0) }, format: format, role: role),
                   points: points, attributes: attributes, at: now, freshness: freshness, expectedInterval: expectedInterval)
    }
    static func series(_ metric: BuiltinMetric, points: [ChartPoint], attributes: MetricAttributes = [:], resource: ResourceID = "local",
                       at now: Date = referenceDate, freshness: Freshness? = nil, expectedInterval: TimeInterval? = 2) -> ChartSeries {
        makeSeries(resource: resource, name: metric.name, display: metric.display, points: points, attributes: attributes, at: now, freshness: freshness, expectedInterval: expectedInterval)
    }
    static func series(_ metric: BuiltinMetric, _ value: Double, attributes: MetricAttributes = [:], resource: ResourceID = "local",
                       at now: Date = referenceDate, freshness: Freshness? = nil, expectedInterval: TimeInterval? = 2, pointCount: Int = 1, step: TimeInterval = 2) -> ChartSeries {
        let total = max(1, pointCount), pts = (0..<total).map { ChartPoint(timestamp: now.addingTimeInterval(-Double(total - 1 - $0) * step), value: value) }
        return series(metric, points: pts, attributes: attributes, resource: resource, at: now, freshness: freshness, expectedInterval: expectedInterval)
    }
    static func series(name: MetricName, values: [Double], attributes: MetricAttributes = [:], source: SourceID = "local", resource: ResourceID = "local",
                       at now: Date = referenceDate, step: TimeInterval = 1, freshness: Freshness? = nil, expectedInterval: TimeInterval? = 1, fallbackFormat: MetricFormat = .number(fractionDigits: 2)) -> ChartSeries {
        let pts = values.enumerated().map { ChartPoint(timestamp: now.addingTimeInterval(Double($0.offset) * step), value: $0.element) }
        return makeSeries(source: source, resource: resource, name: name, display: M.display(for: name) ?? MetricDisplay(title: .literal(name.rawValue), format: fallbackFormat, role: .primary), points: pts, attributes: attributes, at: now, freshness: freshness, expectedInterval: expectedInterval)
    }
    static func series(name: MetricName, _ value: Double, attributes: MetricAttributes = [:], source: SourceID = "local", resource: ResourceID = "local",
                       at now: Date = referenceDate, freshness: Freshness? = nil, expectedInterval: TimeInterval? = 2, fallbackFormat: MetricFormat = .number(fractionDigits: 1)) -> ChartSeries {
        series(name: name, values: [value], attributes: attributes, source: source, resource: resource, at: now, freshness: freshness, expectedInterval: expectedInterval, fallbackFormat: fallbackFormat)
    }
    static func waveSeries(_ metric: BuiltinMetric, _ value: Double, attributes: MetricAttributes = [:], count: Int, step: TimeInterval,
                           endingAt end: Date = Date(), waveBase: Double = 0.8, waveDivisor: Double = 20, expectedInterval: TimeInterval = 2) -> ChartSeries {
        let pts = (0..<count).map { ChartPoint(timestamp: end.addingTimeInterval(-Double(count - 1 - $0) * step), value: value * (waveBase + Double($0 % 5) / waveDivisor)) }
        return series(metric, points: pts, attributes: attributes, at: end, freshness: .fresh(receivedAt: pts.last?.timestamp ?? end), expectedInterval: expectedInterval)
    }
    static func snapshot(_ series: [ChartSeries], hostResource: ResourceID = "local", network: NetworkDetails? = nil, machine: MachineIdentity? = nil, at now: Date = referenceDate, revision: UInt64 = 0) -> AppSnapshot {
        AppSnapshot(series: series, hostResource: hostResource, network: network, machine: machine, generatedAt: now, revision: revision)
    }
    static func panelWaveSeries(_ metric: BuiltinMetric, _ value: Double, attributes: MetricAttributes = [:], at now: Date = referenceDate) -> ChartSeries {
        waveSeries(metric, value, attributes: attributes, count: 30, step: 1, endingAt: now.addingTimeInterval(29), waveBase: 0.7, waveDivisor: 10, expectedInterval: 1)
    }
    static func cpuCoreSeries(count: Int, efficiencyCount: Int, at now: Date = referenceDate, wave: Bool = false, freshness: Freshness? = nil, value: (Int) -> Double) -> [ChartSeries] {
        (0..<count).map { i in
            let attrs: MetricAttributes = ["cpu": String(i), "cluster": i < efficiencyCount ? "E" : "P"]
            return wave ? panelWaveSeries(M.cpuCoreUtilization, value(i), attributes: attrs, at: now) : series(M.cpuCoreUtilization, value(i), attributes: attrs, at: now, freshness: freshness)
        }
    }
    static func cpuSnapshot(coreCount: Int = 4, efficiencyCount: Int = 2, utilization: Double = 0.3, at now: Date = referenceDate) -> AppSnapshot {
        snapshot(cpuCoreSeries(count: coreCount, efficiencyCount: efficiencyCount, at: now) { Double(10 + $0 * 10) / 100 } + [series(M.cpuUtilization, utilization, at: now)], at: now)
    }
    static func stale(_ offset: TimeInterval = -600, reason: StaleReason = .intervalMissed, at now: Date = referenceDate) -> Freshness { .stale(lastSeen: now.addingTimeInterval(offset), reason: reason) }
    static func powerComponents(_ values: [(String, Double)], wave: Bool = false, at now: Date = referenceDate) -> [ChartSeries] { makeMetrics(values.map { (M.powerComponents, $1, ["component": $0]) }, wave: wave, at: now) }
    private static func makeMetrics(_ entries: [(BuiltinMetric, Double, MetricAttributes)], wave: Bool, at now: Date) -> [ChartSeries] { entries.map { wave ? panelWaveSeries($0, $1, attributes: $2, at: now) : series($0, $1, attributes: $2, at: now) } }
    private static func diskSeries(includeSecondaryVolume: Bool = true, wave: Bool = false, at now: Date = referenceDate) -> [ChartSeries] {
        let root: MetricAttributes = ["volume": "Macintosh HD", "mount": "/"], other: MetricAttributes = ["volume": "docking", "mount": "/Volumes/docking"]
        return makeMetrics([
            (M.diskVolumeUtilization, 0.86, root), (M.diskVolumeAvailable, 210e9, root), (M.diskVolumeUsed, 1_290e9, root), (M.diskVolumePurgeable, 24e9, root),
            (M.diskIO, 1_200_000, ["direction": "read"]), (M.diskIO, 340_000, ["direction": "write"]),
        ] + (includeSecondaryVolume ? [(M.diskVolumeUtilization, 0.18, other), (M.diskVolumeAvailable, 60e9, other), (M.diskVolumeUsed, 13e9, other)] : []), wave: wave, at: now)
    }
    static func diskSnapshot(includeSecondaryVolume: Bool = true, wave: Bool = false, at now: Date = referenceDate) -> AppSnapshot { snapshot(diskSeries(includeSecondaryVolume: includeSecondaryVolume, wave: wave, at: now), at: now) }
    private static func memorySeries(wave: Bool = true, at now: Date = referenceDate) -> [ChartSeries] {
        makeMetrics([
            (M.memoryPressure, 0.23, [:]), (M.memoryUtilization, 0.56, [:]), (M.memoryLimit, 16e9, [:]),
            (M.memoryPageIns, 57_800, [:]), (M.memoryPageOuts, 96_180, [:]), (M.memorySwapUsed, 900e6, [:]), (M.memorySwapLimit, 2e9, [:]),
        ] + [("app", 6e9), ("wired", 1.5e9), ("compressed", 1e9), ("free", 7.5e9)].map { (M.memoryComposition, $1, ["state": $0]) }, wave: wave, at: now)
    }
    static func memorySnapshot(wave: Bool = true, at now: Date = referenceDate) -> AppSnapshot { snapshot(memorySeries(wave: wave, at: now), at: now) }
    static func panelSnapshot(at now: Date = referenceDate) -> AppSnapshot { snapshot(memorySeries(wave: true, at: now) + diskSeries(wave: true, at: now), at: now) }
    static func networkSnapshot(inactive: [NetworkInterfaceInfo] = [iface("en5", service: "Ethernet")], at now: Date = referenceDate) -> AppSnapshot {
        let entries: [(BuiltinMetric, Double, MetricAttributes)] = [(M.networkIO, 112_000, ["direction": "receive"]), (M.networkIO, 7_000, ["direction": "transmit"])]
            + [("en0", 112_000.0, 7_000.0), ("en1", 40_000.0, 2_000.0)].flatMap { n, rx, tx -> [(BuiltinMetric, Double, MetricAttributes)] in [(M.networkInterfaceIO, rx, ["direction": "receive", "interface": n]), (M.networkInterfaceIO, tx, ["direction": "transmit", "interface": n])] }
        return snapshot(makeMetrics(entries, wave: true, at: now), network: NetworkDetails(interfaces: [iface("en0", ip: "192.168.1.5", wifi: true), iface("en1", service: "Thunderbolt Ethernet", ip: "203.0.113.9")] + inactive, location: "Automatic"), at: now)
    }
    static func sampleProcesses() -> [ProcessSample] {
        [(100, "kernel_task", 0.1, 900_000_000, 120_000, 300_000), (101, "WindowServer", 0.2, 500_000_000, 40_000, 10_000),
         (102, "mds_stores", 0.3, 200_000_000, 90_000, 1_000), (103, "zsh", 0.01, 40_000_000, nil, nil), (104, "Finder", 0.02, 120_000_000, 2_000, 1_500)]
            .map { ProcessSample(pid: $0.0, name: $0.1, cpuFraction: $0.2, memoryBytes: $0.3, diskReadBytesPerSecond: $0.4, diskWrittenBytesPerSecond: $0.5) }
    }
}

/// Shared harness for Settings UI tests: manages window creation, control lookups, state updates, and assertions.
@MainActor
final class SettingsTestHarness {
    typealias Page = SettingsWindowController.Page
    let controller: SettingsWindowController, window: NSWindow
    private(set) var content: NSView, written: UserSettings?, writeCount = 0
    private let closesWindow: Bool

    init(settings: UserSettings = .factory, page: Page? = nil, module: PopupModule? = nil, width: CGFloat = 848, height: CGFloat = 640,
         orderFront: Bool = false, fresh: Bool = false, trackChanges: Bool = false,
         configure: (SettingsWindowController) -> Void = { _ in }, onChange: ((UserSettings) -> Void)? = nil) throws {
        weak var weakSelf: SettingsTestHarness?
        let callback: ((UserSettings) -> Void)? = (trackChanges || onChange != nil) ? { updated in
            weakSelf?.written = updated
            weakSelf?.writeCount += 1
            onChange?(updated)
        } : nil
        let (controller, content) = try UITestSupport.settingsWindow(settings: settings, page: page, module: module, width: width, height: height,
                                                                     orderFront: orderFront, fresh: fresh, configure: configure, onChange: callback)
        (self.controller, self.window, self.content) = (controller, try XCTUnwrap(controller.window), content)
        self.closesWindow = fresh || trackChanges || onChange != nil || settings != .factory
        weakSelf = self
    }

    private func relayout(_ body: () throws -> Void) rethrows {
        try body()
        content.layoutSubtreeIfNeeded()
    }
    private func mutateSettings(_ mutate: (inout UserSettings) -> Void, commit: (UserSettings) -> Void) {
        var next = controller.settings
        mutate(&next)
        relayout { commit(next) }
    }
    func close() { if closesWindow { window.close() } else { window.orderOut(nil) } }
    func pageView(file: StaticString = #filePath, line: UInt = #line) throws -> SettingsPageView { try XCTUnwrap(controller.pageView, file: file, line: line) }
    @discardableResult func layout(size: NSSize? = nil) throws -> NSView {
        content = try UITestSupport.laidOutContent(of: controller, size: size)
        return content
    }
    func select(_ page: Page) { relayout { controller.select(page) } }
    func selectModule(_ module: PopupModule) { relayout { controller.selectModule(module) } }
    func tick(_ snapshot: AppSnapshot = .empty, layout: SurfaceLayout? = nil) { relayout { controller.update(snapshot: snapshot, layout: layout) } }
    func apply(_ mutate: (inout UserSettings) -> Void) { mutateSettings(mutate) { controller.applySettings($0) } }
    func sync(_ mutate: (inout UserSettings) -> Void) { mutateSettings(mutate) { controller.syncSettings($0) } }
    func texts(includeButtons: Bool = false) -> [String] { UITestSupport.texts(in: content, includeButtons: includeButtons, includeEmpty: true) }
    func joinedTexts(includeButtons: Bool = false) -> String { texts(includeButtons: includeButtons).joined(separator: "\n") }
    func assertText(_ needle: String, joined: Bool = false, present: Bool = true, includeButtons: Bool = false, _ message: String = "", file: StaticString = #filePath, line: UInt = #line) {
        let found = joined ? joinedTexts(includeButtons: includeButtons).contains(needle) : texts(includeButtons: includeButtons).contains(needle)
        XCTAssertEqual(found, present, message.isEmpty ? needle : message, file: file, line: line)
    }
    func assertKey(_ key: LocalizationKey, joined: Bool = false, present: Bool = true, includeButtons: Bool = false, _ message: String = "", file: StaticString = #filePath, line: UInt = #line) {
        assertText(L10n.shared.text(key), joined: joined, present: present, includeButtons: includeButtons, message, file: file, line: line)
    }
    func switchControl(_ key: LocalizationKey, file: StaticString = #filePath, line: UInt = #line) throws -> NSSwitch { try XCTUnwrap(UITestSupport.switchLabeled(key, in: content), file: file, line: line) }
    func popup(_ key: LocalizationKey, file: StaticString = #filePath, line: UInt = #line) throws -> NSPopUpButton { try XCTUnwrap(UITestSupport.popupLabeled(key, in: content), file: file, line: line) }
    func segmented(_ key: LocalizationKey, file: StaticString = #filePath, line: UInt = #line) throws -> NSSegmentedControl { try XCTUnwrap(UITestSupport.segmentedLabeled(key, in: content), file: file, line: line) }
    func slider(_ key: LocalizationKey, file: StaticString = #filePath, line: UInt = #line) throws -> NSSlider { try XCTUnwrap(UITestSupport.sliderLabeled(key, in: content), file: file, line: line) }
    func button(_ key: LocalizationKey, file: StaticString = #filePath, line: UInt = #line) throws -> NSButton { try XCTUnwrap(UITestSupport.buttonTitled(key, in: content), file: file, line: line) }
    func textField(id: String, file: StaticString = #filePath, line: UInt = #line) throws -> NSTextField { try XCTUnwrap(UITestSupport.controls(of: NSTextField.self, in: content).first { $0.accessibilityIdentifier() == id }, file: file, line: line) }
    func setSearch(_ query: String, file: StaticString = #filePath, line: UInt = #line) throws {
        let search = try XCTUnwrap(UITestSupport.views(of: NSSearchField.self, in: content).first, file: file, line: line)
        search.stringValue = query
        relayout { UITestSupport.trigger(search) }
    }
    func click(_ key: LocalizationKey, file: StaticString = #filePath, line: UInt = #line) throws { try relayout { try button(key, file: file, line: line).performClick(nil) } }
    func setSwitch(_ key: LocalizationKey, _ state: NSControl.StateValue, file: StaticString = #filePath, line: UInt = #line) throws { try relayout { UITestSupport.setSwitch(try switchControl(key, file: file, line: line), state) } }
    private func assertControl<C: AnyObject, V: Equatable>(_ control: C, sameAs existing: C?, _ actual: V, _ expected: V, file: StaticString, line: UInt) {
        if let existing { XCTAssertTrue(control === existing, file: file, line: line) }
        XCTAssertEqual(actual, expected, file: file, line: line)
    }
    func assertSwitch(_ key: LocalizationKey, _ state: NSControl.StateValue, sameAs existing: NSSwitch? = nil, file: StaticString = #filePath, line: UInt = #line) throws {
        let c = try switchControl(key, file: file, line: line)
        assertControl(c, sameAs: existing, c.state, state, file: file, line: line)
    }
    func assertPopup<T: CaseIterable & Equatable>(_ key: LocalizationKey, selected value: T, sameAs existing: NSPopUpButton? = nil, file: StaticString = #filePath, line: UInt = #line) throws {
        let c = try popup(key, file: file, line: line)
        assertControl(c, sameAs: existing, c.indexOfSelectedItem, Array(T.allCases).firstIndex(of: value), file: file, line: line)
    }
    func assertSegmented<T: CaseIterable & Equatable>(_ key: LocalizationKey, selected value: T, sameAs existing: NSSegmentedControl? = nil, file: StaticString = #filePath, line: UInt = #line) throws {
        let c = try segmented(key, file: file, line: line)
        assertControl(c, sameAs: existing, c.selectedSegment, Array(T.allCases).firstIndex(of: value), file: file, line: line)
    }
}

actor AsyncGate {
    private var released = false, waiters: [CheckedContinuation<Void, Never>] = []
    var hasWaiters: Bool { !waiters.isEmpty }
    func wait() async { if !released { await withCheckedContinuation { waiters.append($0) } } }
    func release() {
        released = true
        defer { waiters.removeAll() }
        waiters.forEach { $0.resume() }
    }
}

/// Unified configurable in-memory `MetricSource` shared across coordinator and controller tests.
actor TestMetricSource: MetricSource {
    struct StartFailure: Error {}
    private struct Telemetry { var tracksHealth: Bool, health: SourceHealth, listenerState: OTLPListenerState? }

    nonisolated let id: SourceID, kind: SourceKind, batches: AsyncStream<SourceBatch>
    private let continuation: AsyncStream<SourceBatch>.Continuation
    private let label: String, processes: [ProcessSample]?, failStart: Bool, log: OSAllocatedUnfairLock<[String]>?, telemetry: OSAllocatedUnfairLock<Telemetry>
    private let startGate: AsyncGate?, stopGate: AsyncGate?, setDemandGate: AsyncGate?
    private(set) var isPaused = false, fetchCount = 0, lastDemand: CollectionDemand?, detailRequests = 0, startCount = 0, stopCount = 0, didEnterStop = false, didEnterSetDemand = false
    private var volumeClasses: [String: VolumeClass] = [:], volumeActivity: [String: VolumeActivity] = [:], byteTotals: DiskByteTotals?
    private var holdPublicIP = false, publicIPResult: PublicIPAddresses? = PublicIPAddresses(ipv4: "203.0.113.9"), publicIPContinuation: CheckedContinuation<PublicIPAddresses?, Never>?
    var didStart: Bool { startCount > 0 }
    var isStartSuspended: Bool { get async { await startGate?.hasWaiters ?? false } }

    init(id: SourceID = "local", kind: SourceKind = .local, label: String = "0", processes: [ProcessSample]? = nil, tracksHealth: Bool = false,
         listenerState: OTLPListenerState? = nil, failStart: Bool = false, gateStart: Bool = false, gateStop: Bool = false, gateSetDemand: Bool = false, log: OSAllocatedUnfairLock<[String]>? = nil) {
        (self.id, self.kind, self.label, self.processes, self.failStart, self.log) = (id, kind, label, processes, failStart, log)
        (startGate, stopGate, setDemandGate) = (gateStart ? AsyncGate() : nil, gateStop ? AsyncGate() : nil, gateSetDemand ? AsyncGate() : nil)
        telemetry = OSAllocatedUnfairLock(initialState: Telemetry(tracksHealth: tracksHealth, health: SourceHealth(receivedBatches: 0, droppedBatches: 0), listenerState: listenerState))
        (self.batches, self.continuation) = AsyncStream.makeStream(of: SourceBatch.self, bufferingPolicy: .bufferingNewest(8))
    }

    nonisolated var healthBySource: [SourceID: SourceHealth] { telemetry.withLock { $0.tracksHealth ? [id: $0.health] : [:] } }
    nonisolated var listenerState: OTLPListenerState? { telemetry.withLock(\.listenerState) }
    nonisolated func recordDrop() { telemetry.withLock { $0.health.droppedBatches += 1 } }
    nonisolated func setListenerState(_ state: OTLPListenerState) { telemetry.withLock { $0.listenerState = state } }

    func start() async throws {
        startCount += 1
        log?.withLock { $0.append("start-\(label)") }
        if failStart { throw StartFailure() }
        await startGate?.wait()
    }
    func resumeStart() async { await startGate?.release() }
    func stop() async {
        (stopCount, didEnterStop) = (stopCount + 1, true)
        log?.withLock { $0.append("stop-begin-\(label)") }
        await stopGate?.wait()
        continuation.finish()
        log?.withLock { $0.append("stop-end-\(label)") }
    }
    func releaseStop() async { await stopGate?.release() }
    func setDemand(_ demand: CollectionDemand) async {
        (lastDemand, didEnterSetDemand) = (demand, true)
        await setDemandGate?.wait()
    }
    func releaseSetDemand() async { await setDemandGate?.release() }
    func setPaused(_ paused: Bool) async { isPaused = paused }
    func sampleProcesses() async -> [ProcessSample]? { processes }
    func fetchPublicIP() async -> PublicIPAddresses? {
        fetchCount += 1
        return holdPublicIP ? await withCheckedContinuation { publicIPContinuation = $0 } : publicIPResult
    }
    func setPublicIPResult(_ result: PublicIPAddresses?) { publicIPResult = result }
    func suspendPublicIPFetch() { holdPublicIP = true }
    func resumePublicIPFetch(with result: PublicIPAddresses?) {
        holdPublicIP = false
        defer { publicIPContinuation = nil }
        publicIPContinuation?.resume(returning: result)
    }
    func emit(_ batch: SourceBatch) { continuation.yield(batch) }
    func push(_ details: SourceDetails? = nil) {
        if lastDemand?.watchesNetworkDetails == true { detailRequests += 1 }
        continuation.yield(SourceBatch(descriptors: [], samples: [], details: details ?? SourceDetails(volumeClasses: volumeClasses, volumeActivity: volumeActivity, diskByteTotals: byteTotals)))
    }
    func configureDisk(classes: [String: VolumeClass] = [:], activity: [String: VolumeActivity] = [:], totals: DiskByteTotals? = nil) {
        (volumeClasses, volumeActivity, byteTotals) = (classes, activity, totals)
    }
}
