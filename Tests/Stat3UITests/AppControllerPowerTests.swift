import AppKit
import Darwin
import os
import XCTest
@testable import Stat3Charts
@testable import Stat3Model
@testable import Stat3Sources
@testable import Stat3Store
@testable import Stat3UI

private typealias U = UITestSupport
private typealias M = BuiltinMetrics

private func statusMenuBar(_ mode: MenuBarMode, card: Card = U.mirroredNetworkCard()) -> SurfaceLayout {
    var layout = SurfaceLayout(surface: .menuBar, cards: [card])
    layout.setMenuBarMode(mode, for: card.id)
    return layout
}

@MainActor
final class AppControllerPowerTests: XCTestCase {
    private var previousMainMenu: NSMenu?, previousWindowsMenu: NSMenu?

    override func setUp() async throws {
        try await super.setUp()
        U.ensureApplication()
        (previousMainMenu, previousWindowsMenu) = (NSApp.mainMenu, NSApp.windowsMenu)
    }

    override func tearDown() async throws {
        (NSApp.mainMenu, NSApp.windowsMenu) = (previousMainMenu, previousWindowsMenu)
        try await super.tearDown()
    }

    private func startApp(prefix: String, source: TestMetricSource = TestMetricSource(), prepareFiles: ((ConfigurationStore) throws -> Void)? = nil) async throws -> (AppController, ConfigurationStore, NotificationCenter, TestMetricSource) {
        let (app, files, workspace, _) = try U.testApp(prefix: prefix, prepareFiles: prepareFiles, sourceFactory: { _ in source }, in: self)
        app.start()
        await assertEventually { await source.didStart }
        return (app, files, workspace, source)
    }
    private func withStartedApp(prefix: String, source: TestMetricSource = TestMetricSource(), prepareFiles: ((ConfigurationStore) throws -> Void)? = nil,
                                _ body: (AppController, ConfigurationStore, NotificationCenter, TestMetricSource) async throws -> Void) async throws {
        let (app, files, workspace, active) = try await startApp(prefix: prefix, source: source, prepareFiles: prepareFiles)
        var failure: Error?
        do { try await body(app, files, workspace, active) } catch { failure = error }
        await app.stopAndFlush()
        if let failure { throw failure }
    }
    private func pauseApp(_ app: AppController, source: TestMetricSource) async {
        app.togglePause()
        await assertEventually { await source.isPaused }
    }
    private func emitCPUAndAwaitTimer(in app: AppController, source: TestMetricSource, value: Double) async throws -> SeriesKey {
        let key = try await U.emitLocal(source, M.cpuUtilization, value: value)
        await assertEventually { app.snapshot.series.first { $0.key == key }?.latest?.value == value && app.freshnessTimer?.isValid == true }
        return key
    }
    private func startTwoSources(prefix: String, first: TestMetricSource, second: TestMetricSource, waitFor ready: () async -> Bool) async throws -> (app: AppController, files: ConfigurationStore) {
        var created = 0
        let (app, files, _, _) = try U.testApp(prefix: prefix, sourceFactory: { _ in
            created += 1
            return created == 1 ? first : second
        }, in: self)
        app.start()
        await assertEventually { await ready() }
        return (app, files)
    }
    private func updateSettings(_ app: AppController, files: ConfigurationStore, _ mutate: (inout UserSettings) -> Void) {
        var next = files.loadSettings()
        mutate(&next)
        app.updateSettings(next)
    }
    private func assertStatusUpdates(_ app: AppController, by delta: Int, _ msg: String = "", line: UInt = #line, perform: () throws -> Void) rethrows {
        let before = app.surfaces.statusItemUpdateCount
        try perform()
        XCTAssertEqual(app.surfaces.statusItemUpdateCount, before + delta, msg, line: line)
    }
    private func assertDisplayEnvRefreshes(_ app: AppController, workspace: NotificationCenter, context: String, line: UInt = #line) {
        assertStatusUpdates(app, by: 1, "\(context): High Contrast", line: line) {
            DS.Color.increaseContrastOverride = true
            U.post(workspace, NSWorkspace.accessibilityDisplayOptionsDidChangeNotification)
        }
        assertStatusUpdates(app, by: 1, "\(context): Appearance", line: line) { NSApp.appearance = NSAppearance(named: .darkAqua) }
    }

    func testFreshnessTimerToleranceAndLowPowerPropagation() async throws {
        for (delay, lowPower, expected) in [(0.05, false, 0.025), (1.0, false, 0.10), (10.0, false, 0.50), (1.0, true, 0.20), (10.0, true, 1.00)] {
            XCTAssertEqual(AppController.freshnessTimerTolerance(for: delay, lowPowerMode: lowPower), expected, accuracy: 1e-6)
        }
        var simulatedLowPower = false
        let source = LocalSystemSource(interval: 1, lowPowerModeProvider: { false }) { SystemSampler(resource: "local", interval: 1) }
        let (controller, _, _, powerCenter) = try U.testApp(prefix: "stat3-lowpower", lowPowerModeProvider: { simulatedLowPower }, sourceFactory: { _ in source }, in: self)
        controller.start()
        XCTAssertTrue(!controller.isLowPowerMode && !controller.observers.isEmpty)
        await assertEventually("live snapshot should arm freshnessTimer") { controller.freshnessTimer?.isValid == true }
        XCTAssertGreaterThan(try XCTUnwrap(controller.freshnessTimer?.tolerance), 0)
        for expected in [true, false] {
            simulatedLowPower = expected
            U.post(powerCenter, .NSProcessInfoPowerStateDidChange)
            XCTAssertEqual(controller.isLowPowerMode, expected)
            await assertEventually("Low Power Mode (\(expected))", timeout: 1.0) { await source.effectiveLowPowerMode == expected }
        }
        await controller.stopAndFlush()
        XCTAssertTrue(controller.observers.isEmpty && controller.appearanceObservation == nil && DS.onThemeChange == nil && DS.onChartStyleChange == nil)
        simulatedLowPower = true
        U.post(powerCenter, .NSProcessInfoPowerStateDidChange)
        XCTAssertFalse(controller.isLowPowerMode, "stopped controller must ignore power state notifications")
    }

    func testMainMenuCachingPurityAndHiddenMinimize() async throws {
        let before = NSApp.windowsMenu, menu = MainMenu(), built = menu.make()
        XCTAssertTrue(NSApp.windowsMenu === before && NSApp.windowsMenu !== built.items.last?.submenu && built.items.count == 4)
        menu.install()
        XCTAssertIdentical(NSApp.windowsMenu, NSApp.mainMenu?.items.last?.submenu)

        let (_, presenter) = try U.presenter(prefix: "stat3-mainmenu-cache", in: self)
        try U.withLanguage(.english) {
            NSApp.mainMenu = nil
            presenter.applySettings(.empty)
            let firstMenu = try XCTUnwrap(NSApp.mainMenu)
            for (mutate, sameAsFirst, msg) in [
                ({}, true, "unchanged language must not rebuild NSApp.mainMenu"),
                ({ L10n.shared.language = .simplifiedChinese }, false, "language change must reinstall localized NSApp.mainMenu"),
                ({ NSApp.mainMenu = nil }, false, "nil NSApp.mainMenu must be reinstalled"),
            ] as [(() -> Void, Bool, String)] {
                mutate()
                presenter.applySettings(.empty)
                XCTAssertEqual(try XCTUnwrap(NSApp.mainMenu) === firstMenu, sameAsFirst, msg)
            }
        }
        try await withStartedApp(prefix: "stat3-minimize-hidden") { app, _, _, _ in
            app.showSettings(page: .overview)
            let window = try XCTUnwrap(app.surfaces.settingsWindow?.window)
            window.orderOut(nil)
            XCTAssertTrue(!window.isVisible && !window.isMiniaturized)
            let minimize = try XCTUnwrap(NSApp.mainMenu?.items.last?.submenu?.items.first { $0.keyEquivalent == "m" })
            _ = (minimize.target as? NSObject)?.perform(try XCTUnwrap(minimize.action), with: minimize)
            XCTAssertTrue(!window.isMiniaturized && !window.isVisible, "Cmd-M must not miniaturize a hidden Settings window")
        }
    }

    func testExternalAppControllerEditsAndSettingsPauseSyncCoordinatorAndPopup() async throws {
        try U.withSettingsApp(prefix: "stat3-external-settings-sync", page: .general, in: self) { app, files, generalPage in
            let pauseSwitch = try XCTUnwrap(U.switchLabeled("settings.row.pause", in: generalPage))
            XCTAssertEqual(pauseSwitch.state, .off)
            app.togglePause()
            XCTAssertTrue(pauseSwitch === U.switchLabeled("settings.row.pause", in: generalPage) && pauseSwitch.state == .on && files.loadSettings().collectionPaused)

            app.showSettings(page: .edgeStrip)
            let edgePage = try XCTUnwrap(app.settingsPageView), direction = try XCTUnwrap(U.popupLabeled("settings.edge.direction", in: edgePage))
            let slider = try XCTUnwrap(U.sliderLabeled("settings.edge.offset", in: edgePage)), stage = try XCTUnwrap(U.views(of: EdgePreviewView.self, in: edgePage).first)
            app.handleEdgeStripMove(edge: .left, offset: 0.25)
            let persisted = files.loadSettings()
            XCTAssertTrue(direction === U.popupLabeled("settings.edge.direction", in: edgePage) && slider === U.sliderLabeled("settings.edge.offset", in: edgePage)
                          && direction.indexOfSelectedItem == EdgeStripEdge.allCases.firstIndex(of: .left) && abs(slider.doubleValue - 0.25) < 0.0001
                          && stage.edge == .left && abs(stage.offset - 0.25) < 0.0001 && persisted.edgeStripEdge == .left && abs(persisted.edgeStripOffset - 0.25) < 0.0001)
        }

        try await withStartedApp(prefix: "stat3-settings-pause-sync") { syncApp, syncFiles, _, source in
            let backupURL = try U.writeBackup(settings: U.settings { $0.collectionPaused = true }, in: syncFiles.directory, named: "paused-backup.json")
            for (expected, label, perform) in [
                (true, "Settings General pause switch", { U.setSwitch(try XCTUnwrap(U.switchLabeled("settings.row.pause", in: $0)), .on) }),
                (false, "Settings Reset", { try XCTUnwrap(U.buttonTitled("settings.configuration.reset", in: $0)).performClick(nil) }),
                (true, "Settings Import", { try $0.importConfiguration(from: backupURL) }),
            ] as [(Bool, String, (SettingsPageView) throws -> Void)] {
                syncApp.showSettings(page: .general)
                try perform(try XCTUnwrap(syncApp.settingsPageView))
                await assertEventually(label) { await source.isPaused == expected }
                syncApp.togglePopup()
                XCTAssertEqual(syncApp.surfaces.popup.content?.isPaused, expected, label)
            }
        }
    }

    func testStopTimeoutsRestartSequencingStaleClearAndDeinitCancellation() async throws {
        let gate = AsyncGate()
        for (task, timeout, expectCancel, msg) in [
            (Task.detached(priority: .utility) {}, Duration.seconds(5), false, "fast completion must not cancel"),
            (Task.detached(priority: .utility) { await gate.wait() }, .milliseconds(80), true, "timed-out wait must cancel"),
        ] {
            let start = ContinuousClock.now
            await AppController.wait(for: task, timeout: timeout)
            XCTAssertTrue(ContinuousClock.now - start < .milliseconds(800) && task.isCancelled == expectCancel, msg)
            if expectCancel {
                await gate.release()
                await task.value
            }
        }

        let (wedgedApp, _, _, wedgedSource) = try await startApp(prefix: "stat3-wedged-stop", source: TestMetricSource(gateStop: true)), stopStart = ContinuousClock.now
        await wedgedApp.stopAndFlush(timeout: .milliseconds(80))
        XCTAssertTrue(ContinuousClock.now - stopStart < .milliseconds(800) && wedgedApp.coordinator == nil)
        await wedgedSource.releaseStop()

        let log = OSAllocatedUnfairLock(initialState: [String]()), s1 = TestMetricSource(label: "1", gateStop: true, log: log), s2 = TestMetricSource(label: "2", log: log)
        let (seqApp, _) = try await startTwoSources(prefix: "stat3-stop-then-start", first: s1, second: s2) { await s1.didStart }
        seqApp.stop()
        await assertEventually("first stop in flight") { await s1.didEnterStop }
        seqApp.start()
        try? await Task.sleep(for: .milliseconds(50))
        await assertAsyncEqual(await s2.didStart, false, "startCoordinator() must await pendingStopTask")
        await s1.releaseStop()
        await assertEventually { await s2.didStart }
        XCTAssertEqual(log.withLock { $0 }, ["start-1", "stop-begin-1", "stop-end-1", "start-2"])
        await seqApp.stopAndFlush()

        let c1 = TestMetricSource(label: "1", gateSetDemand: true), c2 = TestMetricSource(label: "2", gateSetDemand: true)
        let (clearApp, clearFiles) = try await startTwoSources(prefix: "stat3-stale-clear", first: c1, second: c2) { await c1.didEnterSetDemand }
        clearApp.showSettings(page: .general)
        XCTAssertEqual(clearApp.surfaces.settingsWindow?.historyClearFailed, false)
        clearApp.clearHistory()
        updateSettings(clearApp, files: clearFiles) { $0.sampleInterval = .fast }
        await c1.releaseSetDemand()
        await clearApp.waitForPendingRestart()
        await assertEventually { await c2.didEnterSetDemand }
        await U.drainMainTasks()
        XCTAssertEqual(clearApp.surfaces.settingsWindow?.historyClearFailed, false, "stale clearHistory() must not surface error")
        await c2.releaseSetDemand()
        await assertEventually { await c2.didStart }
        try FileManager.default.removeItem(at: clearFiles.directory)
        clearApp.clearHistory()
        await assertEventually { clearApp.surfaces.settingsWindow?.historyClearFailed == true }
        await clearApp.stopAndFlush()

        defer { (DS.onThemeChange, DS.onChartStyleChange) = (nil, nil) }
        let d1 = TestMetricSource(label: "1", gateStop: true), d2 = TestMetricSource(label: "2")
        var (deinitApp, deinitFiles): (AppController?, ConfigurationStore) = try await startTwoSources(prefix: "stat3-deinit-restart", first: d1, second: d2) { await d1.didStart }
        weak var weakApp = deinitApp
        if let deinitApp { updateSettings(deinitApp, files: deinitFiles) { $0.sampleInterval = .fast } }
        await assertEventually { await d1.didEnterStop }
        let pendingRestart = try XCTUnwrap(deinitApp?.restartTask)
        XCTAssertFalse(pendingRestart.isCancelled)
        deinitApp = nil
        XCTAssertTrue(weakApp == nil && pendingRestart.isCancelled)
        await d1.releaseStop()
        await pendingRestart.value
        await assertAsyncEqual(await d2.didStart, false, "cancelled restartTask must not start replacement")
    }

    func testClearHistoryAwaitsPendingCoordinatorStart() async throws {
        let source = TestMetricSource(gateSetDemand: true), cpu = try M.cpuUtilization.descriptor(source: "local", resource: "local"), cpuKey = SeriesKey(metric: cpu.identity)
        let (app, files, _, _) = try U.testApp(prefix: "stat3-clear-awaits-start", prepareFiles: { files in
            let store = try MetricStore(url: files.directory.appendingPathComponent("history.sqlite"))
            defer { store.close() }
            try store.register(source: "local", kind: SourceKind.local.rawValue)
            try store.register(resource: "local", source: "local")
            _ = try store.write(SampleBatch(descriptors: [cpu], samples: [try Sample(series: cpuKey, timestamp: Date(), value: .scalar(0.55))]))
        }, sourceFactory: { _ in source }, in: self)
        app.start()
        await assertEventually { await source.didEnterSetDemand }
        app.showSettings(page: .general)
        app.clearHistory()
        await source.releaseSetDemand()
        await assertEventually { await source.didStart }
        await assertEventually("clearHistory() queued during startCoordinator() must delete stored history cleanly") {
            let store = try? MetricStore(url: files.directory.appendingPathComponent("history.sqlite"))
            defer { store?.close() }
            return (try? store?.latest(for: cpuKey)) == nil
        }
        await U.drainMainTasks()
        XCTAssertEqual(app.surfaces.settingsWindow?.historyClearFailed, false)
        await app.stopAndFlush()
    }

    func testPowerSuspensionManualPauseDarkScreenAndFreshnessTimerClobber() async throws {
        func assertPower(_ app: AppController, suspended: Bool, paused: Bool? = nil, timer: Bool? = nil, updates: Int? = nil, line: UInt = #line) {
            XCTAssertTrue(app.isSuspendedForPower == suspended && (paused == nil || app.effectivePaused == paused)
                          && (timer == nil || (app.freshnessTimer?.isValid == true) == timer) && (updates == nil || app.surfaces.statusItemUpdateCount == updates), line: line)
        }
        try await withStartedApp(prefix: "stat3-fus-suspend") { app, _, center, source in
            _ = try await emitCPUAndAwaitTimer(in: app, source: source, value: 0.25)
            for (note, suspended) in [(NSWorkspace.sessionDidResignActiveNotification, true), (NSWorkspace.sessionDidBecomeActiveNotification, false)] {
                U.post(center, note)
                assertPower(app, suspended: suspended, paused: suspended, timer: !suspended)
                await assertEventually { await source.isPaused == suspended }
            }
            U.post(center, NSWorkspace.sessionDidResignActiveNotification)
            assertPower(app, suspended: true)
            await app.stopAndFlush()
            assertPower(app, suspended: false, timer: false)
        }
        try await withStartedApp(prefix: "stat3-dark-defer") { app, _, center, source in
            _ = try await emitCPUAndAwaitTimer(in: app, source: source, value: 0.30)
            let before = app.surfaces.statusItemUpdateCount
            U.post(center, NSWorkspace.screensDidSleepNotification)
            assertPower(app, suspended: true, timer: false)
            let otlpKey = try await U.emitSample(source, descriptor: U.otlpDescriptor("tokens.rate", resource: "worker", unit: .count, semantics: .count), value: 42.0)
            await assertEventually { app.snapshot.series.first { $0.key == otlpKey }?.latest?.value == 42.0 }
            await U.drainMainTasks()
            assertPower(app, suspended: true, timer: false, updates: before)
            for (names, suspended, timer, delta) in [([NSWorkspace.willSleepNotification, NSWorkspace.didWakeNotification], true, false, 0), ([NSWorkspace.screensDidWakeNotification], false, true, 1)] {
                names.forEach { center.post(name: $0, object: nil) }
                assertPower(app, suspended: suspended, timer: timer, updates: before + delta)
            }
        }
        try await withStartedApp(prefix: "stat3-manual-pause-wake") { app, _, center, source in
            U.post(center, NSWorkspace.willSleepNotification)
            await assertEventually { await source.isPaused }
            app.togglePause()
            XCTAssertTrue(app.effectivePaused)
            U.post(center, NSWorkspace.didWakeNotification)
            assertPower(app, suspended: false, paused: true)
            try? await Task.sleep(for: .milliseconds(50))
            await assertAsyncEqual(await source.isPaused, true)
            app.togglePause()
            XCTAssertFalse(app.effectivePaused)
            await assertEventually { await !source.isPaused }
        }
        try await withStartedApp(prefix: "stat3-freshness-timer-clobber") { app, _, center, source in
            _ = try await emitCPUAndAwaitTimer(in: app, source: source, value: 0.4)
            let firstTimer = try XCTUnwrap(app.freshnessTimer)
            firstTimer.fire()
            XCTAssertTrue(app.freshnessTimer == nil)
            U.post(center, NSWorkspace.sessionDidResignActiveNotification, NSWorkspace.sessionDidBecomeActiveNotification)
            let secondTimer = try XCTUnwrap(app.freshnessTimer)
            await U.drainMainTasks()
            XCTAssertTrue(firstTimer !== secondTimer && app.freshnessTimer === secondTimer && secondTimer.isValid)
        }
    }

    func testWakeNotificationRecoversFailedOTLPReceiverWithoutRestartingCoordinator() async throws {
        let receiver = OTLPReceiver.ephemeralForTesting()
        let (app, _, workspaceCenter, _) = try U.testApp(prefix: "stat3-wake-otlp", sourceFactory: { _ in receiver }, in: self)
        app.start()
        await assertEventually("OTLP receiver must start listening") {
            guard let port = receiver.boundPort else { return false }
            return receiver.listenerState == .listening(port: port) && app.snapshot.otlpListener == .listening(port: port)
        }
        XCTAssertEqual([app.coordinatorStartCount, app.coordinatorRestartCount], [1, 0])

        for (simulated, recovers) in [(OTLPListenerState.failed(.networkDown), true), (.failed(.addressInUse), false)] {
            U.post(workspaceCenter, NSWorkspace.willSleepNotification)
            receiver.simulateListenerStateForTesting(simulated)
            await assertEventually { app.snapshot.otlpListener == simulated }
            U.post(workspaceCenter, NSWorkspace.didWakeNotification)
            if recovers {
                await assertEventually {
                    guard let port = receiver.boundPort else { return false }
                    return receiver.listenerState == .listening(port: port) && app.snapshot.otlpListener == .listening(port: port)
                }
            } else {
                try? await Task.sleep(for: .milliseconds(80))
                XCTAssertEqual(receiver.listenerState, simulated)
            }
            XCTAssertEqual([app.coordinatorStartCount, app.coordinatorRestartCount], [1, 0])
        }
        await app.stopAndFlush()
    }

    func testDisplayEnvironmentAppearanceAndUnitChangesRefreshPausedAndSafeModeSurfaces() async throws {
        try await U.withVisualDefaults(appearance: .aqua, increaseContrast: false, restoreMenus: true) {
            try await withStartedApp(prefix: "stat3-paused-display-env") { app, _, workspace, source in
                await pauseApp(app, source: source)
                XCTAssertNotNil(app.appearanceObservation)
                assertDisplayEnvRefreshes(app, workspace: workspace, context: "paused")
                U.post(workspace, NSWorkspace.screensDidSleepNotification)
                assertStatusUpdates(app, by: 0, "defer while suspended") {
                    DS.Color.increaseContrastOverride = false
                    U.post(workspace, NSWorkspace.accessibilityDisplayOptionsDidChangeNotification)
                }
                assertStatusUpdates(app, by: 1, "flush on wake") { U.post(workspace, NSWorkspace.screensDidWakeNotification) }
                await app.stopAndFlush()
                XCTAssertTrue(app.observers.isEmpty && app.appearanceObservation == nil)
                assertStatusUpdates(app, by: 0, "stopped ignores changes") {
                    DS.Color.increaseContrastOverride = true
                    U.post(workspace, NSWorkspace.accessibilityDisplayOptionsDidChangeNotification)
                    NSApp.appearance = NSAppearance(named: .aqua)
                }
            }

            (NSApp.appearance, DS.Color.increaseContrastOverride) = (NSAppearance(named: .aqua), false)
            let files = ConfigurationStore(directory: try U.tempDirectory(prefix: "stat3-safemode-env", in: self)), workspace = NotificationCenter()
            var safeApp: AppController? = AppController(files: files, machine: .intel(machine: "x86_64"), workspaceNotificationCenter: workspace)
            weak var weakApp = safeApp
            safeApp?.start()
            XCTAssertTrue(safeApp?.surfaces.safeModeReason != nil && safeApp?.appearanceObservation != nil)
            assertDisplayEnvRefreshes(try XCTUnwrap(safeApp), workspace: workspace, context: "safe mode")
            safeApp = nil
            XCTAssertNil(weakApp, "AppController must deallocate without retain cycles")
            U.post(workspace, NSWorkspace.accessibilityDisplayOptionsDidChangeNotification)
            NSApp.appearance = NSAppearance(named: .aqua)

            (NSApp.appearance, DS.Color.increaseContrastOverride) = (NSAppearance(named: .aqua), false)
            try await withStartedApp(prefix: "stat3-settings-appearance-paused") { app, _, _, source in
                await pauseApp(app, source: source)
                app.showSettings(page: .general)
                app.togglePopup()
                XCTAssertTrue(app.surfaces.popup.isVisible)
                let settingsContent = try XCTUnwrap(app.surfaces.settingsWindow?.window?.contentView), appearanceControl = try XCTUnwrap(U.segmentedLabeled("settings.appearanceMode", in: settingsContent))
                let plate = try XCTUnwrap(U.views(of: GroupPlateView.self, in: settingsContent).first), popupCard = try XCTUnwrap(U.views(of: CardView.self, in: try XCTUnwrap(app.surfaces.popup.panel.contentView)).first)
                let sidebar = try XCTUnwrap(U.views(of: NSVisualEffectView.self, in: settingsContent).first { $0.material == .sidebar }?.subviews.first)
                var lightScrim: CGColor?
                for (mode, expectedAppearance, label) in [(AppearanceMode.light, NSAppearance.Name?.some(.aqua), "Light"), (.dark, .darkAqua, "Dark"), (.system, nil, "System")] {
                    (plate.needsDisplay, popupCard.needsDisplay) = (false, false)
                    try assertStatusUpdates(app, by: 1, label) { U.selectSegment(appearanceControl, at: try XCTUnwrap(AppearanceMode.allCases.firstIndex(of: mode))) }
                    XCTAssertTrue(NSApp.appearance?.name == expectedAppearance && plate.needsDisplay && popupCard.needsDisplay)
                    if mode == .light { lightScrim = sidebar.layer?.backgroundColor }
                    if mode == .dark { XCTAssertTrue(sidebar.layer?.backgroundColor != lightScrim && appearanceControl === U.segmentedLabeled("settings.appearanceMode", in: settingsContent)) }
                }
            }

            let readings: [(BuiltinMetric, Double)] = [(M.cpuTemperature, 50), (M.networkIO, 125_000), (M.diskVolumeAvailable, 1e9)]
            try await withStartedApp(prefix: "stat3-units-open-popup", prepareFiles: { files in
                try files.saveSettings(U.settings { ($0.temperatureUnit, $0.spaceUnit, $0.bandwidthFormat) = (.celsius, .gigabytes, .kilobytes) })
                try files.saveConfiguration(U.config(with: [SurfaceLayout(surface: .popup, cards: readings.map { .singleChart(U.binding($0.0, chart: .value)) })]))
            }) { app, files, _, source in
                var keys: [SeriesKey] = []
                for (metric, value) in readings { keys.append(try await U.emitLocal(source, metric, value: value)) }
                await assertEventually { keys.allSatisfy { key in app.snapshot.series.contains { $0.key == key } } }
                await pauseApp(app, source: source)
                app.togglePopup()
                XCTAssertTrue(app.surfaces.popup.isVisible)
                let popupContent = try XCTUnwrap(app.surfaces.popup.panel.contentView)
                @MainActor func labels() -> String { U.views(of: CardView.self, in: popupContent).compactMap { $0.accessibilityLabel() }.joined(separator: "\n") }
                func formatted() -> [String] { readings.map { MetricFormatter.shared.string(value: $1, format: $0.display.format) } }
                let beforeValues = formatted(), beforeLabels = labels()
                XCTAssertTrue(beforeValues.allSatisfy(beforeLabels.contains), beforeLabels)
                updateSettings(app, files: files) { ($0.temperatureUnit, $0.spaceUnit, $0.bandwidthFormat) = (.fahrenheit, .megabytes, .megabits) }
                let afterValues = formatted(), afterLabels = labels()
                XCTAssertTrue(zip(beforeValues, afterValues).allSatisfy { $0 != $1 && afterLabels.contains($1) } && !afterLabels.contains(beforeValues[0]), afterLabels)
            }
        }
    }

    func testSettingsMenuBarStatusAndDualDockDriveCollectionDemand() async throws {
        let slowOnly = CollectionDemand(watchesSlowMetrics: true, watchesNetworkDetails: false)
        let netOnly = CollectionDemand(watchesSlowMetrics: false, watchesNetworkDetails: true)
        let config = U.config(with: [SurfaceLayout(surface: .menuBar, cards: [U.card(M.cpuUtilization)])])
        let demandCases: [(String, (ConfigurationStore) throws -> Void, CollectionDemand, [(String, (AppController, ConfigurationStore) -> Void, CollectionDemand, Bool)])] = [
            ("stat3-network-demand", { try $0.saveConfiguration(config) }, .idle, [
                ("open settings", { app, _ in app.showSettings(page: .modules, module: .network) }, .all, false),
                ("close settings", { app, _ in app.surfaces.settingsWindow?.window?.close() }, .idle, false),
            ]),
            ("stat3-status-demand", {
                var c = config
                c.setLayout(statusMenuBar(.wifiStatus))
                try $0.saveConfiguration(c)
            }, netOnly, [
                ("hide menu bar", { app, files in self.updateSettings(app, files: files) { $0.menuBarItemVisible = false } }, .idle, false),
            ]),
            ("stat3-dual-dock-demand", { files in
                try files.saveConfiguration(U.config(with: [SurfaceKind.menuBar, .dock].map { SurfaceLayout(surface: $0, cards: [U.card(M.cpuUtilization)]) }))
                try files.saveSettings(U.settings { ($0.dockTileEnabled, $0.dockIconStyle, $0.dockSecondaryMetric) = (true, .dual, .temperature) })
            }, slowOnly, [
                ("Non-dual Dock style must not watch dockSecondaryMetric", { app, files in self.updateSettings(app, files: files) { $0.dockIconStyle = .bars } }, .idle, false),
                ("Dual Dock with fast secondary metric must stay idle", { app, files in self.updateSettings(app, files: files) { ($0.dockIconStyle, $0.dockSecondaryMetric) = (.dual, .memory) } }, .idle, true),
                ("Dual Dock with slow secondary metric must watch slow metrics", { app, files in self.updateSettings(app, files: files) { $0.dockSecondaryMetric = .temperature } }, slowOnly, false),
                ("Disabled Dock tile must drop slow-metric demand", { app, files in self.updateSettings(app, files: files) { $0.dockTileEnabled = false } }, .idle, false),
            ]),
        ]
        for (prefix, prepare, initial, steps) in demandCases {
            try await withStartedApp(prefix: prefix, prepareFiles: prepare) { app, files, _, source in
                await assertEventually(prefix) { await source.lastDemand == initial }
                for (msg, action, expected, assertStable) in steps {
                    action(app, files)
                    if assertStable {
                        try? await Task.sleep(for: .milliseconds(50))
                        await assertAsyncEqual(await source.lastDemand, expected, msg)
                    } else { await assertEventually(msg) { await source.lastDemand == expected } }
                }
            }
        }
    }

    func testReplaceConfigurationRefreshesLiveSurfacesAndDemandWhilePaused() async throws {
        let initial = U.config(with: [SurfaceKind.menuBar, .dock, .edgeStrip, .popup].map { SurfaceLayout(surface: $0, cards: [U.card(M.cpuUtilization)]) })
        try await withStartedApp(prefix: "stat3-replace-config-paused", prepareFiles: { store in
            try store.saveConfiguration(initial)
            try store.saveSettings(U.settings { ($0.dockTileEnabled, $0.edgeStripEnabled) = (true, true) })
        }) { app, files, _, source in
            await assertEventually { await source.lastDemand == .idle }
            await pauseApp(app, source: source)
            app.showSettings(page: .general)
            app.togglePopup()
            XCTAssertTrue(app.surfaces.popup.isVisible && app.surfaces.dockTileView != nil && app.surfaces.edgeStripStorage?.isVisible == true)

            let gpuCard = U.card(M.gpuUtilization)
            let backup = U.config(with: [statusMenuBar(.wifiStatus), SurfaceLayout(surface: .dock, cards: [U.card(M.cpuTemperature)]),
                                         SurfaceLayout(surface: .edgeStrip, cards: [gpuCard]), SurfaceLayout(surface: .popup, cards: [gpuCard])])
            @MainActor func assertSurfaceRefresh(_ trigger: () -> Void) {
                let (statusBefore, dockBefore) = (app.surfaces.statusItemUpdateCount, app.surfaces.dockUpdateCount)
                trigger()
                XCTAssertTrue(app.surfaces.statusItemUpdateCount > statusBefore && app.surfaces.dockUpdateCount > dockBefore)
            }
            assertSurfaceRefresh { app.surfaces.settingsWindow?.onAction?(.applyBackup(ConfigurationBackup(settings: files.loadSettings(), configuration: backup))) }
            XCTAssertTrue(app.surfaces.edgeStripStorage?.isVisible == true && app.surfaces.popup.rows.map(\.view.card.id) == [gpuCard.id] && app.surfaces.settingsWindow?.currentConfiguration == backup)
            await assertEventually("replaceConfiguration must recompute CollectionDemand while paused") { await source.lastDemand == .all }

            app.togglePopup()
            app.surfaces.settingsWindow?.window?.close()
            assertSurfaceRefresh { app.surfaces.settingsWindow?.onAction?(.resetConfiguration) }
            XCTAssertEqual(files.loadConfiguration().layouts.map(\.metrics), Configuration.factory.layouts.map(\.metrics))
        }
    }

    func testStopCancelsPendingLanguageRebuild() async throws {
        try await U.withVisualDefaults(language: .english, restoreMenus: true) {
            try await withStartedApp(prefix: "stat3-stop-lang-rebuild", prepareFiles: { store in
                try store.saveSettings(U.settings { ($0.edgeStripEnabled, $0.dockTileEnabled) = (true, true) })
            }) { app, files, _, _ in
                XCTAssertTrue(app.surfaces.edgeStripStorage?.isVisible == true)
                updateSettings(app, files: files) { $0.language = .simplifiedChinese }
                app.stop()
                XCTAssertFalse(app.surfaces.edgeStripStorage?.isVisible == true)
                try? await Task.sleep(for: .milliseconds(25))
                await U.drainMainTasks()
                XCTAssertFalse(app.surfaces.edgeStripStorage?.isVisible == true, "stopped controller must not reopen EdgeStrip on queued language rebuild")
            }
        }
    }

    func testNonFiniteTimeoutsAndDelaysAreGuarded() async throws {
        for bad in [Double.nan, .infinity, -.infinity, -5.0] {
            for lowPower in [false, true] {
                let tolerance = AppController.freshnessTimerTolerance(for: bad, lowPowerMode: lowPower)
                XCTAssertTrue(tolerance.isFinite && tolerance > 0 && tolerance <= 0.025, "bad=\(bad) lowPower=\(lowPower) got=\(tolerance)")
            }
        }
        for badTimeout in [Double.nan, .infinity, -.infinity, -1.0] {
            let (app, _, _, source) = try await startApp(prefix: "stat3-nonfinite-stop", source: TestMetricSource(gateStop: true))
            let start = ContinuousClock.now
            app.stopAndWaitForFlush(timeout: badTimeout)
            XCTAssertLessThan(ContinuousClock.now - start, .milliseconds(500), "timeout=\(badTimeout) must not hang or trap")
            await source.releaseStop()
        }
    }

    func testSleepFlushesBufferedCoordinatorWritesEvenWhenAlreadyPaused() async throws {
        try await withStartedApp(prefix: "stat3-sleep-flush") { app, files, workspace, source in
            let cpuKey = try await emitCPUAndAwaitTimer(in: app, source: source, value: 0.37)
            let dbURL = files.directory.appendingPathComponent("history.sqlite")
            func latestOnDisk(_ key: SeriesKey) -> Double? {
                guard let store = try? MetricStore(url: dbURL) else { return nil }
                defer { store.close() }
                return (try? store.latest(for: key))?.point.value
            }
            XCTAssertNil(latestOnDisk(cpuKey), "single sample should stay buffered before flush")

            U.post(workspace, NSWorkspace.willSleepNotification)
            await assertEventually("system sleep must flush buffered samples to SQLite") { latestOnDisk(cpuKey) == 0.37 }
            U.post(workspace, NSWorkspace.didWakeNotification)
            await assertEventually { await !source.isPaused }

            // Even while manually paused, buffered external samples must flush on willSleepNotification.
            await pauseApp(app, source: source)
            let otlpKey = try await U.emitSample(source, descriptor: U.otlpDescriptor("sleep.flush.tokens", resource: "worker", unit: .count, semantics: .count), value: 77.0)
            await assertEventually { app.snapshot.series.first { $0.key == otlpKey }?.latest?.value == 77.0 }
            XCTAssertNil(latestOnDisk(otlpKey))
            U.post(workspace, NSWorkspace.willSleepNotification)
            await assertEventually("sleep while already paused must still flush buffered writes") { latestOnDisk(otlpKey) == 77.0 }
        }
    }

    func testDisplaySleepStopsPopupProcessTimerAndWakeResumesWhenVisibleAndUnpaused() async throws {
        let source = TestMetricSource(processes: U.sampleProcesses())
        try await withStartedApp(prefix: "stat3-display-sleep-process-timer", source: source) { app, _, workspace, _ in
            app.togglePopup()
            XCTAssertTrue(app.surfaces.popup.isVisible)
            app.surfaces.popup.clickCard(1) // CPU card opens a secondary detail panel with live process rows.
            XCTAssertTrue(app.surfaces.popup.panels.hasSecondary && app.surfaces.popup.panels.hasActiveProcessTimer)

            // Display sleep stops repeating 2 s processTimer without flipping user-visible paused chrome.
            U.post(workspace, NSWorkspace.screensDidSleepNotification)
            XCTAssertTrue(app.isSuspendedForPower && app.surfaces.popup.panels.hasSecondary)
            XCTAssertFalse(app.surfaces.popup.panels.hasActiveProcessTimer)
            XCTAssertFalse(app.surfaces.popup.isPaused)

            // Display wake resumes processTimer cleanly while detail panel is still open and unpaused.
            U.post(workspace, NSWorkspace.screensDidWakeNotification)
            XCTAssertTrue(!app.isSuspendedForPower && app.surfaces.popup.panels.hasActiveProcessTimer)

            // If user manually paused before wake, processTimer must remain stopped after wake until unpaused.
            app.togglePause()
            XCTAssertFalse(app.surfaces.popup.panels.hasActiveProcessTimer)
            U.post(workspace, NSWorkspace.screensDidSleepNotification, NSWorkspace.screensDidWakeNotification)
            XCTAssertFalse(app.surfaces.popup.panels.hasActiveProcessTimer)
            app.togglePause()
            XCTAssertTrue(app.surfaces.popup.panels.hasActiveProcessTimer)

            // Closing the popup while asleep must not re-arm processTimer on wake.
            U.post(workspace, NSWorkspace.screensDidSleepNotification)
            XCTAssertFalse(app.surfaces.popup.panels.hasActiveProcessTimer)
            app.surfaces.popup.close()
            U.post(workspace, NSWorkspace.screensDidWakeNotification)
            XCTAssertFalse(app.surfaces.popup.panels.hasActiveProcessTimer)
        }
    }
}

/// Safe mode: note replacement, hidden control bar, status item VoiceOver reset, collector suppression, and edit teardown.
@MainActor
final class SafeModeTests: XCTestCase {
    func testSafeModeNoteToolbarAndLocalization() {
        let entries = CardLibrary.presets.prefix(2).enumerated().map { PopupCardEntry(view: CardView(card: $0.element.card()), cardIndex: $0.offset) }, content = PopupContentView(rows: entries, isEditing: false)
        content.setSafeMode("This machine is not supported.")
        XCTAssertTrue(content.isSafeMode && entries.allSatisfy(\.view.isHidden) && content.contentSize.height < 160)
        content.setSafeMode(nil)
        XCTAssertTrue(!content.isSafeMode && entries.allSatisfy { !$0.view.isHidden })

        let empty = U.popupContent(0), titles = Set(PopupContentView.barControls.map { L10n.shared.text($0.titleKey) }).union([L10n.shared.text("popup.tools")])
        let bar = U.buttons(in: empty).filter { $0.toolTip.map(titles.contains) ?? false }, reason = String(format: L10n.shared.text("state.safeMode.intel"), "x86_64")
        XCTAssertTrue(bar.count == PopupContentView.barControls.count + 1 && bar.allSatisfy { !$0.isHidden })
        empty.setSafeMode(reason)
        empty.layout()
        XCTAssertTrue(empty.isSafeMode && bar.allSatisfy(\.isHidden)
                      && U.views(of: NSTextField.self, in: empty).filter { $0.stringValue == L10n.shared.text("popup.source.local") }.allSatisfy(\.isHidden)
                      && empty.subviews.contains { ($0 as? NSTextField)?.stringValue == reason })
    }

    func testSafeModeStatusItemBadgeAndVoiceOverReset() throws {
        let controller = U.statusItemController(), button = try XCTUnwrap(controller.button)
        XCTAssertTrue(button.accessibilityValue() as? String == L10n.shared.text("statusItem.empty") && button.accessibilityHelp() == L10n.shared.text("statusItem.help"))
        func assertSafeMode(_ tooltip: String, line: UInt = #line) {
            controller.setSafeMode(badge: "Stat3", tooltip: tooltip)
            XCTAssertTrue(button.title == " Stat3" && button.image == nil && button.toolTip == tooltip && button.accessibilityLabel() == tooltip
                          && button.accessibilityValue() as? String == nil && button.accessibilityHelp() == nil, line: line)
        }
        assertSafeMode("unsupported machine")
        controller.update(snapshot: U.snapshot([U.series(M.cpuUtilization, 0.42)]), layout: U.menuBarLayout([U.card(M.cpuUtilization)]), gap: 6)
        XCTAssertTrue(button.accessibilityValue() as? String != nil && button.accessibilityHelp() != nil)
        assertSafeMode("safe mode active")
    }

    func testSafeModeSuppressesCollectorsSurfacesAndEditChrome() async throws {
        let files = ConfigurationStore(directory: try U.tempDirectory(prefix: "stat3-safemode-controller", in: self)), initial = U.settings { ($0.edgeStripEnabled, $0.dockTileEnabled) = (true, true) }
        try files.saveSettings(initial)
        let factoryCalls = OSAllocatedUnfairLock(initialState: 0)
        let controller = AppController(files: files, machine: .intel(machine: "x86_64"), workspaceNotificationCenter: NotificationCenter(), sourceFactory: { _ in
            factoryCalls.withLock { $0 += 1 }
            return LocalSystemSource(interval: 60)
        })
        defer { controller.stop() }
        func assertSuppressed() {
            XCTAssertEqual([controller.coordinatorStartCount, controller.coordinatorRestartCount, factoryCalls.withLock { $0 }], [0, 0, 0])
            XCTAssertFalse(controller.coordinator != nil || controller.surfaces.edgeStripStorage?.isVisible == true || controller.surfaces.dockTileView != nil || NSApp.dockTile.contentView != nil)
        }
        controller.start()
        XCTAssertNotNil(controller.surfaces.safeModeReason)
        assertSuppressed()
        var updated = initial
        for edit in [{ (s: inout UserSettings) in (s.sampleInterval, s.otlpEnabled, s.otlpPort, s.monitorFrequency) = (.fast, true, 4319, true) },
                     { (s: inout UserSettings) in (s.sampleInterval, s.otlpPort) = (.slow, 4320) }] {
            edit(&updated)
            controller.updateSettings(updated)
            await controller.waitForPendingRestart()
            assertSuppressed()
        }

        let session = ConfigurationSession(files: ConfigurationStore(directory: try U.tempDirectory(prefix: "stat3-safemode-presenter", in: self)))
        session.updateSettings { ($0.edgeStripEnabled, $0.dockTileEnabled) = (true, true) }
        NSApp.dockTile.contentView = DockTileView(frame: DS.Metrics.dockTileBounds)
        defer { NSApp.dockTile.contentView = nil }
        let presenter = SurfacePresenter(session: session, machine: .intel(machine: "x86_64"))
        XCTAssertTrue(presenter.isSafeMode)
        for action in [{ presenter.applySettings(.empty) }, { presenter.update(.empty) }, { presenter.themeDidChange(.empty) }, { presenter.rebuildLocalized(.empty) }] {
            action()
            XCTAssertTrue(presenter.dockTileView == nil && presenter.edgeStripStorage?.isVisible != true && NSApp.dockTile.contentView == nil && presenter.dockUpdateCount == 0)
        }
        let (content, window) = U.hostedPopupContent(2, isEditing: true), badges = U.buttonsWithToolTip("popup.edit.remove", in: content)
        var dropTargets: [SurfaceKind?] = [], hoverEvents: [Int?] = []
        (content.dropTargetAt, content.onDropTargetChanged, content.onHoverCard) = ({ _, _ in .menuBar }, { dropTargets.append($0) }, { hoverEvents.append($0) })
        XCTAssertTrue(badges.count == 2 && badges.allSatisfy { !$0.isHidden })
        content.setHoveredCard(0)
        content.setKeyboardCard(1)
        let frame = try XCTUnwrap(content.cardFrames[0]), start = content.convert(NSPoint(x: frame.midX, y: frame.midY), to: nil), subviewsBefore = content.subviews.count
        try U.dragInWindow(content, from: start, to: NSPoint(x: start.x + 12, y: start.y + 12), windowNumber: window.windowNumber, release: false)
        XCTAssertTrue(content.subviews.count == subviewsBefore + 1 && dropTargets == [.menuBar] && abs(content.rows[0].view.alphaValue - 0.3) < 0.01)
        content.setSafeMode("This machine is not supported.")
        XCTAssertTrue(badges.allSatisfy(\.isHidden) && dropTargets == [.menuBar, nil] && abs(content.rows[0].view.alphaValue - 1) < 0.01
                      && content.hoveredCard == nil && content.keyboardCard == nil && hoverEvents == [nil] && content.rows.allSatisfy { !$0.view.keyboardFocusRing && !$0.view.isHovered })
        content.setSafeMode(nil)
        XCTAssertTrue(badges.allSatisfy { !$0.isHidden } && content.subviews.count == subviewsBefore)
    }
}

/// Closing surfaces releases view trees and disabled surfaces skip tick work.
@MainActor
final class SurfaceReleaseTests: XCTestCase {
    func testClosingPopupAndDismissingHoverReleasesViewTrees() throws {
        let controller = PopupController(), layout = try XCTUnwrap(Configuration.factory.layout(for: .popup)), panels = PopupPanels()
        weak var weakContent: PopupContentView?, weakView: ModulePanelView?
        autoreleasepool {
            controller.show(layout: layout, snapshot: .empty, button: nil)
            weakContent = controller.content
            XCTAssertTrue(weakContent != nil && !controller.rows.isEmpty)
            controller.close()
        }
        autoreleasepool {
            panels.hover(module: .cpu, anchor: NSRect(x: -5_000, y: -5_000, width: 301, height: 200), snapshot: .empty)
            weakView = panels.secondaryView
            XCTAssertTrue(panels.hasSecondary && weakView != nil)
            panels.dismissForHover(pointer: NSPoint(x: -100_000, y: -100_000))
        }
        XCTAssertTrue(weakContent == nil && controller.content == nil && controller.rows.isEmpty && !controller.isVisible
                      && weakView == nil && panels.secondaryView == nil && !panels.hasSecondary)
    }

    func testClosingSettingsReleasesTreeAndRebuildsOnShowOrSelect() throws {
        let (controller, root) = try U.settingsWindow(page: .diagnostics, orderFront: true, fresh: true), page = try XCTUnwrap(controller.pageView)
        XCTAssertFalse(page.subviews.isEmpty || root.subviews.isEmpty)
        autoreleasepool { controller.window?.close() }
        XCTAssertTrue(controller.pageView == nil && controller.scroll == nil && page.subviews.isEmpty && root.subviews.isEmpty)
        for (reopen, expectedPage) in [({ controller.showWindow(nil) }, SettingsWindowController.Page.diagnostics), ({ controller.select(.overview) }, .overview)] {
            reopen()
            XCTAssertTrue(controller.selectedPage == expectedPage && controller.pageView != nil && controller.window?.contentView != nil)
            controller.window?.close()
        }
    }

    func testSurfacePresenterSkipsDisabledDockAndMenuBarUpdates() throws {
        let (session, presenter) = try U.presenter(prefix: "stat3-presenter-disabled", in: self)
        func apply(_ mutate: (inout UserSettings) -> Void) {
            session.updateSettings(mutate)
            presenter.applySettings(.empty)
        }
        defer { apply { ($0.dockTileEnabled, $0.menuBarItemVisible) = (false, true) } }
        for (enabled, expectedDelta, ticks) in [(true, 1, 1), (false, 0, 2)] {
            apply { $0.dockTileEnabled = enabled }
            let before = presenter.dockUpdateCount
            for _ in 0..<ticks { presenter.update(.empty) }
            XCTAssertTrue((presenter.dockTileView != nil) == enabled && (enabled || NSApp.dockTile.contentView == nil) && presenter.dockUpdateCount == before + expectedDelta)
        }
        apply { $0.menuBarItemVisible = false }
        let statusWhileHidden = presenter.statusItemUpdateCount
        for _ in 0..<2 { presenter.update(.empty) }
        XCTAssertEqual(presenter.statusItemUpdateCount, statusWhileHidden)
        apply { $0.menuBarItemVisible = true }
        XCTAssertEqual(presenter.statusItemUpdateCount, statusWhileHidden + 1)
    }
}

/// Demand computation across menu bar, popup, edge strip, dock, settings, and network-status modes.
final class ViewingDemandTests: XCTestCase {
    private let cpu = MetricRef.local(M.cpuUtilization.name), temperature = MetricRef.local(M.temperature.name)
    private let gpu = MetricRef.local(M.gpuUtilization.name), memory = MetricRef.local(M.memoryUtilization.name)

    func testViewingDemandSlowLaneAndNetworkDetailsRules() {
        for (menuBar, popup, edgeStrip, dock, settingsOpen, expectSlow, expectNet) in [
            ([cpu, memory], nil, [], [], false, false, false), ([cpu], [temperature], [], [], false, true, true),
            ([cpu], nil, [gpu], [], false, true, false), ([cpu], nil, [], [.local(M.cpuTemperature.name)], false, true, false),
            ([cpu], [cpu], [gpu], [], false, true, true), ([cpu], nil, [], [], true, true, true),
        ] as [([MetricRef], [MetricRef]?, [MetricRef], [MetricRef], Bool, Bool, Bool)] {
            let result = ViewingDemand.compute(menuBar: menuBar, menuBarUsesNetworkStatus: false, popup: popup, edgeStrip: edgeStrip, dock: dock, settingsOpen: settingsOpen)
            XCTAssertEqual([result.watchesSlowMetrics, result.watchesNetworkDetails], [expectSlow, expectNet])
        }
    }

    func testMenuBarNetworkStatusModesWatchNetworkDetailsOnlyWhenActive() {
        let networkCard = U.mirroredNetworkCard(M.networkIO), interfaceCard = U.mirroredNetworkCard(M.networkInterfaceIO)
        for mode in [MenuBarMode.networkStatus, .wifiStatus, .vpnStatus] {
            for card in [networkCard, interfaceCard] {
                let layout = statusMenuBar(mode, card: card)
                XCTAssertTrue(ViewingDemand.menuBarUsesNetworkStatus(layout))
                XCTAssertTrue(ViewingDemand.compute(menuBar: layout.metrics, menuBarUsesNetworkStatus: true, popup: nil, edgeStrip: [], dock: [], settingsOpen: false).watchesNetworkDetails)
            }
        }
        var nonNetwork = statusMenuBar(.networkStatus, card: .singleChart(ChartBinding(chart: .value, metrics: [cpu])))
        nonNetwork.menuBarModes[UUID().uuidString] = .wifiStatus
        for layout in [statusMenuBar(.bandwidth, card: networkCard), nonNetwork, nil] as [SurfaceLayout?] { XCTAssertFalse(ViewingDemand.menuBarUsesNetworkStatus(layout)) }
    }
}

/// Settings/configuration quarantine guards for unreadable vs corrupt files.
final class SettingsFileQuarantineTests: XCTestCase {
    private func quarantined(_ directory: URL, _ prefix: String) throws -> [String] {
        try FileManager.default.contentsOfDirectory(atPath: directory.path).filter { $0.hasPrefix(prefix) }.sorted()
    }
    private func exists(_ url: URL) -> Bool { FileManager.default.fileExists(atPath: url.path) }

    func testUnreadableFilesArePreservedWhileCorruptJSONQuarantines() throws {
        let directory = try U.tempDirectory(prefix: "stat3-unreadable-quarantine", in: self), store = ConfigurationStore(directory: directory)
        let savedSettings = UserSettings(theme: .ember, sampleInterval: .fast), urls = [store.settingsURL, store.configurationURL]
        try store.saveSettings(savedSettings)
        try store.saveConfiguration(U.config(with: [SurfaceLayout(surface: .dock, cards: [])]))

        defer { urls.forEach { chmod($0.path, 0o644) } }
        urls.forEach { XCTAssertEqual(chmod($0.path, 0), 0) }
        if geteuid() != 0 {
            XCTAssertTrue(store.loadSettings() == .factory && store.loadConfiguration().layouts.count == SurfaceKind.allCases.count)
            for (url, prefix) in [(store.settingsURL, "settings.json.corrupt-"), (store.configurationURL, "configuration.json.corrupt-")] {
                XCTAssertTrue(try exists(url) && quarantined(directory, prefix).isEmpty)
            }
        }
        urls.forEach { XCTAssertEqual(chmod($0.path, 0o644), 0) }
        XCTAssertTrue(store.loadSettings() == savedSettings && store.loadConfiguration().layout(for: .dock)?.cards.count == 0)

        let dirStore = ConfigurationStore(directory: try U.tempDirectory(prefix: "stat3-nonregular-quarantine", in: self))
        try FileManager.default.createDirectory(at: dirStore.settingsURL, withIntermediateDirectories: true)
        XCTAssertTrue(try dirStore.loadSettings() == .factory && exists(dirStore.settingsURL) && quarantined(dirStore.directory, "settings.json.corrupt-").isEmpty)

        let corruptDir = try U.tempDirectory(prefix: "stat3-corrupt-quarantine", in: self), corruptStore = ConfigurationStore(directory: corruptDir)
        let pairs = [(corruptStore.settingsURL, "settings.json.corrupt-", Data("{corrupt settings".utf8)), (corruptStore.configurationURL, "configuration.json.corrupt-", Data("{corrupt config".utf8))]
        for (url, _, raw) in pairs { try raw.write(to: url) }
        XCTAssertTrue(corruptStore.loadSettings() == .factory && corruptStore.loadConfiguration().layouts.count == SurfaceKind.allCases.count)
        for (url, prefix, raw) in pairs {
            let q = try quarantined(corruptDir, prefix)
            XCTAssertTrue(try !exists(url) && q.count == 1 && Data(contentsOf: corruptDir.appendingPathComponent(q[0])) == raw)
        }
    }
}
