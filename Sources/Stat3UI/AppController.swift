import AppKit
import Stat3Charts
import Stat3Model
import Stat3Sources
import Stat3Store

/// Composition root for the UI. Owns lifecycle, coordinator plumbing, and surface wiring while
/// every surface reads from the coordinator's latest immutable snapshot.
@MainActor
public final class AppController {
    enum DockClickDestination: Equatable { case popup, settings }

    let surfaces: SurfacePresenter
    private let session: ConfigurationSession, loginItemService: LoginItemService
    private let workspaceNotificationCenter: NotificationCenter, powerStateNotificationCenter: NotificationCenter
    private let lowPowerModeProvider: () -> Bool, sourceFactory: ((UserSettings) -> any MetricSource)?
    private let machineIdentity = MachineIdentity.current()

    private(set) var snapshot: AppSnapshot
    private(set) var coordinator: AppCoordinator?
    private weak var localSource: LocalSystemSource?, otlpReceiver: OTLPReceiver?
    nonisolated(unsafe) private(set) var restartTask: Task<Void, Never>?
    private var coordinatorCommandTask: Task<Void, Never>?, pendingStopTask: Task<Void, Never>?
    nonisolated(unsafe) private var languageRebuildWork: DispatchWorkItem?
    /// One-shot timer armed strictly for the nearest upcoming `Freshness.staleAfter` deadline.
    nonisolated(unsafe) private(set) var freshnessTimer: Timer?
    nonisolated(unsafe) private(set) var appearanceObservation: NSKeyValueObservation?
    let observers = ObserverBag()
    private static let powerPairs: [(suspend: Notification.Name, resume: Notification.Name)] = [
        (NSWorkspace.willSleepNotification, NSWorkspace.didWakeNotification),
        (NSWorkspace.screensDidSleepNotification, NSWorkspace.screensDidWakeNotification),
        (NSWorkspace.sessionDidResignActiveNotification, NSWorkspace.sessionDidBecomeActiveNotification),
    ]

    private var suspendedPowerCauses: Set<Notification.Name> = []
    private(set) var isLowPowerMode = false
    private var hasDeferredSurfaceUpdate = false, hasDeferredEnvironmentUpdate = false, lastDemand: CollectionDemand?
    /// Invalidates snapshots queued by a coordinator that has been replaced.
    private var coordinatorEpoch = 0
    /// Suppresses redundant `DS.onThemeChange` / `DS.onChartStyleChange` repaints during `applySettings`.
    private var isApplyingSettings = false

    private(set) var coordinatorRestartCount = 0, coordinatorStartCount = 0
    var isSuspendedForPower: Bool { !suspendedPowerCauses.isEmpty }
    var effectivePaused: Bool { settings.collectionPaused || isSuspendedForPower }
    var settingsPageView: SettingsPageView? { surfaces.settingsWindow?.pageView }
    private var settings: UserSettings { session.settings }
    private var initialOTLPState: OTLPListenerState { settings.otlpEnabled ? .starting : .stopped }

    func waitForPendingRestart() async { await restartTask?.value }

    public convenience init(
        files: ConfigurationStore = ConfigurationStore(), machine: MachineSupport = .current(), loginItem: LoginItemService? = nil
    ) {
        self.init(files: files, machine: machine, loginItem: loginItem, workspaceNotificationCenter: NSWorkspace.shared.notificationCenter)
    }

    init(
        files: ConfigurationStore = ConfigurationStore(), machine: MachineSupport = .current(), loginItem: LoginItemService? = nil,
        workspaceNotificationCenter: NotificationCenter, powerStateNotificationCenter: NotificationCenter = .default,
        lowPowerModeProvider: @escaping () -> Bool = { ProcessInfo.processInfo.isLowPowerModeEnabled },
        sourceFactory: ((UserSettings) -> any MetricSource)? = nil
    ) {
        let session = ConfigurationSession(files: files)
        (self.session, self.surfaces, self.loginItemService) = (session, SurfacePresenter(session: session, machine: machine), loginItem ?? NoopLoginItemService())
        (self.workspaceNotificationCenter, self.powerStateNotificationCenter) = (workspaceNotificationCenter, powerStateNotificationCenter)
        (self.lowPowerModeProvider, self.isLowPowerMode, self.sourceFactory) = (lowPowerModeProvider, lowPowerModeProvider(), sourceFactory)
        self.snapshot = AppSnapshot(declarations: session.declarations, machine: machineIdentity)
        surfaces.onToggle = { [weak self] in self?.togglePopup() }
        surfaces.onSettings = { [weak self] in self?.showSettings() }
        surfaces.onEditPopup = { [weak self] in self?.editPopupLayout() }
        surfaces.onEditMenuBar = { [weak self] in self?.showSettings(page: .menuBar) }
        surfaces.onVisibilityChange = { [weak self] in self?.updateCollectionDemand() }
    }

    deinit {
        languageRebuildWork?.cancel()
        restartTask?.cancel()
        appearanceObservation?.invalidate()
        if let timer = freshnessTimer {
            nonisolated(unsafe) let target = timer
            runOnMain { target.invalidate() }
        }
    }

    private func cancelTimersAndObservers() {
        languageRebuildWork?.cancel()
        restartTask?.cancel()
        (languageRebuildWork, restartTask) = (nil, nil)
        invalidateFreshnessTimer()
        removeObservers()
    }

    public func start() {
        guard coordinator == nil else { return }
        let onThemeChange: () -> Void = { [weak self] in if let self, !self.isApplyingSettings { self.surfaces.themeDidChange(self.snapshot) } }
        (DS.onThemeChange, DS.onChartStyleChange) = (onThemeChange, onThemeChange)
        (surfaces.mainMenu.onSettings, surfaces.mainMenu.onEditMenuBar, surfaces.mainMenu.onCloseWindow) =
            ({ [weak self] in self?.showSettings() }, { [weak self] in self?.showSettings(page: .menuBar) }, { [weak self] in self?.surfaces.closeActiveWindow() })
        surfaces.mainMenu.onMinimize = { [weak self] in if let w = self?.surfaces.settingsWindow?.window, w.isVisible { w.miniaturize(nil) } }
        let popup = surfaces.popup
        popup.dataSource = makePopupDataSource()
        popup.onAction = { [weak self] in self?.handlePopupAction($0) }
        popup.setNavigationMode(settings.popupNavigationMode)
        popup.setPaused(settings.collectionPaused)
        surfaces.onEdgeStripMove = { [weak self] in self?.handleEdgeStripMove(edge: $0, offset: $1) }
        applySettings()
        isLowPowerMode = lowPowerModeProvider()
        installObservers(includePower: surfaces.safeModeReason == nil)
        if let reason = surfaces.safeModeReason { surfaces.popup.setSafeMode(reason) } else { startCoordinator() }
    }

    private func layout(for surface: SurfaceKind) -> SurfaceLayout { session.configuration.layout(for: surface) ?? SurfaceLayout(surface: surface) }
    private func mutateExternalSettings(_ mutate: (inout UserSettings) -> Void) {
        session.updateSettings(mutate)
        surfaces.settingsWindow?.syncSettings(settings)
    }
    func handleEdgeStripMove(edge: EdgeStripEdge, offset: Double) {
        mutateExternalSettings { ($0.edgeStripEdge, $0.edgeStripOffset) = (edge, offset) }
    }
    public func handleDockClick() {
        let dest = Self.dockClickDestination(action: settings.dockClickAction, popupEnabled: settings.popupEnabled,
                                             menuBarItemVisible: settings.menuBarItemVisible, hasStatusItem: surfaces.statusItem.button != nil)
        dest == .popup ? togglePopup() : showSettings()
    }
    /// Dock click falls back to Settings when there is no usable popup anchor.
    nonisolated static func dockClickDestination(
        action: DockClickAction, popupEnabled: Bool, menuBarItemVisible: Bool, hasStatusItem: Bool
    ) -> DockClickDestination {
        action == .togglePopup && popupEnabled && menuBarItemVisible && hasStatusItem ? .popup : .settings
    }

    public func stop() {
        (DS.onThemeChange, DS.onChartStyleChange) = (nil, nil)
        cancelTimersAndObservers()
        (suspendedPowerCauses, hasDeferredSurfaceUpdate, hasDeferredEnvironmentUpdate) = ([], false, false)
        session.flushPendingSettingsIfNeeded()
        surfaces.closeAll()
        surfaces.setSuspendedForPower(false)
        _ = detachCoordinator()
    }

    /// Stops collection and awaits SQLite metadata flush up to `timeout` without blocking `@MainActor`.
    public func stopAndFlush(timeout: Duration = .seconds(2)) async {
        stop()
        guard let stopTask = pendingStopTask else { return }
        await Self.wait(for: stopTask, timeout: timeout)
        if pendingStopTask == stopTask { pendingStopTask = nil }
    }

    /// Synchronous bounded fallback for `applicationWillTerminate`. Because `pendingStopTask` and
    /// `MetricStore.close()` never touch `@MainActor`, waiting up to `timeout` cannot deadlock.
    public func stopAndWaitForFlush(timeout: TimeInterval = 2) {
        stop()
        guard let stopTask = pendingStopTask else { return }
        let semaphore = DispatchSemaphore(value: 0)
        Task.detached(priority: .utility) {
            await stopTask.value
            semaphore.signal()
        }
        let safeTimeout = timeout.isFinite ? min(max(0, timeout), 60) : 0
        _ = semaphore.wait(timeout: .now() + safeTimeout)
        if pendingStopTask == stopTask { pendingStopTask = nil }
    }

    nonisolated static func wait(for task: Task<Void, Never>, timeout: Duration) async {
        let (stream, continuation) = AsyncStream.makeStream(of: Bool.self, bufferingPolicy: .bufferingOldest(1))
        let waiter = Task.detached(priority: .utility) {
            await task.value
            continuation.yield(true)
        }
        let timer = Task.detached(priority: .utility) {
            if (try? await Task.sleep(for: timeout)) != nil { continuation.yield(false) }
        }
        defer {
            waiter.cancel()
            timer.cancel()
            continuation.finish()
        }
        if await stream.first(where: { _ in true }) == false { task.cancel() }
    }

    /// Detaches the active coordinator and queues its off-`@MainActor` shutdown after any prior work.
    private func detachCoordinator() -> Task<Void, Never>? {
        coordinatorEpoch &+= 1
        let (previous, priorStop, previousCommand) = (coordinator, pendingStopTask, coordinatorCommandTask)
        otlpReceiver?.onListenerStateChange = nil
        (coordinator, localSource, otlpReceiver, coordinatorCommandTask) = (nil, nil, nil, nil)
        guard priorStop != nil || previous != nil else { return nil }
        let stopTask = Task.detached(priority: .utility) {
            await priorStop?.value
            await previousCommand?.value
            await previous?.stop()
        }
        pendingStopTask = stopTask
        return stopTask
    }

    private func invalidateFreshnessTimer() {
        freshnessTimer?.invalidate()
        freshnessTimer = nil
    }
    nonisolated static func freshnessTimerTolerance(for delay: TimeInterval, lowPowerMode: Bool = false) -> TimeInterval {
        let clamped = delay.isFinite ? max(0.05, delay) : 0.05
        let raw = lowPowerMode ? min(max(clamped * 0.20, 0.10), 1.0) : min(max(clamped * 0.10, 0.05), 0.5)
        return min(raw, clamped * 0.5)
    }
    private func scheduleFreshnessTimer(for snapshot: AppSnapshot, now: Date = Date()) {
        invalidateFreshnessTimer()
        guard !isSuspendedForPower, let deadline = SnapshotBuilder.nextStalenessDeadline(for: snapshot) else { return }
        // Fire slightly past the strict `now > deadline` boundary so the reading flips on one shot.
        let rawDelay = deadline.timeIntervalSince(now) + 0.05
        guard rawDelay.isFinite else { return }
        let delay = max(0.05, rawDelay)
        let timer = Timer.scheduledTimer(withTimeInterval: delay, repeats: false) { [weak self] firedTimer in
            let firedID = ObjectIdentifier(firedTimer)
            MainActor.assumeIsolated {
                guard let self, self.freshnessTimer.map(ObjectIdentifier.init) == firedID else { return }
                self.freshnessTimer = nil
                Task { @MainActor [weak self] in await self?.refreshFreshness() }
            }
        }
        timer.tolerance = Self.freshnessTimerTolerance(for: delay, lowPowerMode: isLowPowerMode)
        freshnessTimer = timer
    }
    private func refreshFreshness() async {
        guard !isSuspendedForPower, let coordinator else { return }
        let epoch = coordinatorEpoch
        if let updated = await coordinator.currentSnapshot(ifChangedSince: snapshot.revision) { apply(updated, epoch: epoch) }
    }

    private func installObservers(includePower: Bool) {
        guard observers.isEmpty, appearanceObservation == nil else { return }
        observers.observeScreenParameters(workspaceCenter: workspaceNotificationCenter) { [weak self] in self?.surfaces.clampOpenWindowsToScreens() }
        observers.add(NSWorkspace.accessibilityDisplayOptionsDidChangeNotification, center: workspaceNotificationCenter) { [weak self] in self?.handleDisplayEnvironmentChange() }
        appearanceObservation = NSApp?.observe(\.effectiveAppearance, options: []) { [weak self] _, _ in
            if Thread.isMainThread { MainActor.assumeIsolated { self?.handleDisplayEnvironmentChange() } }
            else { Task { @MainActor [weak self] in if let self, self.appearanceObservation != nil { self.handleDisplayEnvironmentChange() } } }
        }
        guard includePower else { return }
        for name in Self.powerPairs.flatMap({ [$0.suspend, $0.resume] }) {
            observers.add(name, center: workspaceNotificationCenter) { [weak self] in self?.handlePowerNotification(name) }
        }
        observers.add(.NSProcessInfoPowerStateDidChange, center: powerStateNotificationCenter) { [weak self] in self?.handleLowPowerModeChange() }
    }

    private func removeObservers() {
        observers.removeAll()
        appearanceObservation?.invalidate()
        appearanceObservation = nil
    }

    nonisolated static func clampedWindowFrame(_ frame: NSRect, screens: [NSRect]) -> NSRect? {
        guard let target = PopupPlacement.bestMatching(for: frame, in: screens, frame: { $0 }) ?? screens.first else { return nil }
        let width = min(frame.width, target.width), height = min(frame.height, target.height)
        return NSRect(x: min(max(frame.minX, target.minX), target.maxX - width),
                      y: min(max(frame.minY, target.minY), target.maxY - height), width: width, height: height)
    }

    private func handlePowerNotification(_ name: Notification.Name) {
        let wasSuspended = isSuspendedForPower, wasPaused = effectivePaused
        guard let pair = Self.powerPairs.first(where: { $0.suspend == name || $0.resume == name }) else { return }
        if name == pair.suspend { suspendedPowerCauses.insert(pair.suspend) } else { suspendedPowerCauses.remove(pair.suspend) }
        syncPauseState(wasPaused: wasPaused, updateSurfaces: false)
        if name == NSWorkspace.willSleepNotification, wasPaused { enqueueCoordinatorCommand { _ = await $0.flush() } }
        if name == NSWorkspace.didWakeNotification, let receiver = otlpReceiver { enqueueCoordinatorCommand { _ in await receiver.recoverAfterWake() } }
        let nowSuspended = isSuspendedForPower
        if nowSuspended, !wasSuspended {
            invalidateFreshnessTimer()
            surfaces.setSuspendedForPower(true)
        } else if !nowSuspended, wasSuspended {
            surfaces.setSuspendedForPower(false)
            if hasDeferredEnvironmentUpdate {
                let syncSnapshot = hasDeferredSurfaceUpdate
                (hasDeferredSurfaceUpdate, hasDeferredEnvironmentUpdate) = (false, false)
                surfaces.displayEnvironmentDidChange(snapshot, syncSnapshot: syncSnapshot)
            } else if hasDeferredSurfaceUpdate { presentSnapshot() }
            scheduleFreshnessTimer(for: snapshot)
            Task { @MainActor [weak self] in await self?.refreshFreshness() }
        }
    }

    private func handleDisplayEnvironmentChange() {
        guard !isApplyingSettings else { return }
        guard !isSuspendedForPower else { return hasDeferredEnvironmentUpdate = true }
        surfaces.displayEnvironmentDidChange(snapshot)
    }

    private func handleLowPowerModeChange() {
        let enabled = lowPowerModeProvider()
        guard enabled != isLowPowerMode else { return }
        isLowPowerMode = enabled
        if let timer = freshnessTimer, timer.isValid {
            timer.tolerance = Self.freshnessTimerTolerance(for: max(0.05, timer.fireDate.timeIntervalSinceNow), lowPowerMode: enabled)
        }
        if let local = localSource { enqueueCoordinatorCommand { _ in await local.setLowPowerMode(enabled) } }
    }

    /// Serializes coordinator state updates in FIFO order off `@MainActor` after coordinator startup.
    private func enqueueCoordinatorCommand(_ operation: @escaping @Sendable (AppCoordinator) async -> Void) {
        guard let coordinator else { return }
        let previous = coordinatorCommandTask
        coordinatorCommandTask = Task.detached(priority: .utility) {
            await previous?.value
            await operation(coordinator)
        }
    }

    private func apply(_ snapshot: AppSnapshot, epoch: Int) {
        guard epoch == coordinatorEpoch else { return }
        var snapshot = snapshot
        if snapshot.otlpListener == nil { snapshot.otlpListener = initialOTLPState }
        (snapshot.declarations, snapshot.machine) = (session.declarations, machineIdentity)
        guard snapshot.revision >= self.snapshot.revision else { return }
        if snapshot.revision == self.snapshot.revision,
           snapshot.generatedAt <= self.snapshot.generatedAt, self.snapshot.generatedAt.timeIntervalSince(snapshot.generatedAt) <= 1,
           snapshot.series == self.snapshot.series, snapshot.otlpListener == self.snapshot.otlpListener,
           snapshot.storeError == self.snapshot.storeError { return }
        self.snapshot = snapshot
        presentSnapshot(scheduleTimer: true)
    }

    private func presentSnapshot(otlpListener: OTLPListenerState? = nil, scheduleTimer: Bool = false) {
        if let otlpListener { snapshot.otlpListener = otlpListener }
        guard !isSuspendedForPower else { return hasDeferredSurfaceUpdate = true }
        hasDeferredSurfaceUpdate = false
        surfaces.update(snapshot)
        if scheduleTimer { scheduleFreshnessTimer(for: snapshot) }
    }

    private func updateCollectionDemand() {
        let demand = currentDemand()
        guard demand != lastDemand else { return }
        lastDemand = demand
        enqueueCoordinatorCommand { await $0.setDemand(demand) }
    }

    private func currentDemand() -> CollectionDemand {
        let menuBarLayout = settings.menuBarItemVisible ? layout(for: .menuBar) : nil
        let dockMetrics = settings.dockTileEnabled ? layout(for: .dock).metrics : []
        let dock = !settings.dockTileEnabled ? []
            : settings.dockIconStyle != .dual ? Array(dockMetrics.prefix(1))
            : dockMetrics.count < 2 ? dockMetrics + [.local(settings.dockSecondaryMetric.metricName)] : dockMetrics
        return ViewingDemand.compute(
            menuBar: menuBarLayout?.metrics ?? [], menuBarUsesNetworkStatus: ViewingDemand.menuBarUsesNetworkStatus(menuBarLayout),
            popup: surfaces.popup.isVisible ? layout(for: .popup).metrics : nil,
            edgeStrip: settings.edgeStripEnabled ? layout(for: .edgeStrip).metrics : [],
            dock: dock, settingsOpen: surfaces.isSettingsVisible
        )
    }

    func togglePopup() {
        guard settings.popupEnabled else { return showSettings() }
        surfaces.popup.toggle(layout: layout(for: .popup), snapshot: snapshot, button: surfaces.statusItem.button)
    }
    func togglePause() {
        let wasPaused = effectivePaused
        mutateExternalSettings { $0.collectionPaused.toggle() }
        syncPauseState(wasPaused: wasPaused)
    }
    private func syncPauseState(wasPaused: Bool, updateSurfaces: Bool = true) {
        if updateSurfaces { surfaces.setPaused(settings.collectionPaused) }
        let nowPaused = effectivePaused
        if nowPaused != wasPaused { enqueueCoordinatorCommand { await $0.setPaused(nowPaused) } }
    }

    func editPopupLayout() {
        guard surfaces.safeModeReason == nil else { return }
        guard settings.popupEnabled else { return showSettings(page: .popup) }
        surfaces.popup.beginEditing(layout: layout(for: .popup), snapshot: snapshot, button: surfaces.statusItem.button)
    }

    private func makePopupDataSource() -> PopupDataSource {
        PopupDataSource(
            moduleSettings: { [weak self] in self?.settings.panelSettings(for: $0) ?? .default(for: $0) },
            combineProcesses: { [weak self] in self?.settings.combineProcesses ?? false },
            toolRow: { [weak self] in self?.settings.toolRow ?? .factory },
            historyWindowAvailability: { [weak self] window in (self?.coordinator?.historyPolicy).map(window.isAvailable) ?? true },
            history: { [weak self] in await self?.coordinator?.history(for: $0, window: $1) ?? ChartReading() },
            processes: { [weak self] in await self?.coordinator?.processes() },
            surfaceAtPoint: { [weak self] in self?.surfaces.surface(at: $0) }
        )
    }

    private func handlePopupAction(_ action: PopupAction) {
        switch action {
        case .updateLayout(let layout): applyLayout(layout)
        case .requestEdit: editPopupLayout()
        case .requestSettings: showSettings()
        case .requestPause: togglePause()
        case .openProcessMonitor:
            if let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: "com.apple.ActivityMonitor") {
                NSWorkspace.shared.openApplication(at: url, configuration: NSWorkspace.OpenConfiguration())
            }
        case .openNetworkSettings: showSettings(page: .modules, module: .network)
        case .updateToolRow(let row): mutateExternalSettings { $0.toolRow = row }
        case .updateHistoryWindow(let module, let window): mutateExternalSettings { $0[panel: module].historyWindow = window }
        case .updatePanelRows(let module, let order, let hidden):
            mutateExternalSettings { ($0[panel: module].rowOrder, $0[panel: module].hiddenRows) = (order, Set(hidden)) }
        case .moveSlotToSurface(let id, let surface): move(slot: id, to: surface)
        case .changeDropTarget(let target): surfaces.highlightDropTarget(target)
        case .visibilityDidChange: updateCollectionDemand()
        }
    }

    private func handleSettingsAction(_ action: SettingsAction) {
        switch action {
        case .applyBackup(let backup): replaceConfiguration(backup.configuration)
        case .resetConfiguration: replaceConfiguration(.factory)
        case .clearHistory: clearHistory()
        case .installLocalAIPreset: installLocalAIPreset()
        case .selectPage(let page): persistSettingsPage(page)
        case .editPopup: editPopupLayout()
        case .updateLayout(let layout): applyLayout(layout)
        case .previewSettings(let updated): updateSettings(updated, persist: false)
        case .visibilityDidChange:
            if !surfaces.isSettingsVisible { session.flushPendingSettingsIfNeeded() }
        case .willShow: break
        }
    }

    private func move(slot id: UUID, to surface: SurfaceKind) {
        defer { surfaces.highlightDropTarget(nil) }
        guard let moved = SurfaceTransfer.moving(slot: id, from: layout(for: .popup), to: layout(for: surface)) else { return }
        session.updateConfiguration {
            $0.setLayout(moved.source)
            $0.setLayout(moved.destination)
        }
        refreshSurfacesAfterConfigurationChange()
    }
    private func refreshSurfacesAfterConfigurationChange(rebuildPopup: Bool = true, rebuildSettings: Bool = false) {
        applySettings()
        if rebuildPopup, surfaces.popup.isVisible { surfaces.popup.rebuild(layout: layout(for: .popup), snapshot: snapshot) }
        surfaces.syncSettingsWindow(snapshot, rebuild: rebuildSettings, refresh: !rebuildSettings)
    }
    private func replaceConfiguration(_ configuration: Configuration) {
        session.setConfiguration(configuration)
        refreshSurfacesAfterConfigurationChange()
    }
    private func installLocalAIPreset() {
        surfaces.settingsWindow?.localAIPresetStatus = session.installLocalAIPreset().map { $0 == .installed ? .installed : .alreadyInstalled } ?? .failed
        let declarations = session.declarations
        snapshot.declarations = declarations
        enqueueCoordinatorCommand { await $0.setDeclarations(declarations) }
        refreshSurfacesAfterConfigurationChange(rebuildSettings: true)
    }
    func clearHistory() {
        guard let coordinator else { return surfaces.refreshHistoryInfo() }
        let epoch = coordinatorEpoch, prior = coordinatorCommandTask
        Task { @MainActor [weak self] in
            await prior?.value
            guard let self, self.coordinatorEpoch == epoch else { return }
            let cleared = await coordinator.clearHistory()
            guard self.coordinatorEpoch == epoch else { return }
            self.surfaces.refreshHistoryInfo(clearFailed: !cleared)
        }
    }
    private func applyLayout(_ layout: SurfaceLayout) {
        session.setLayout(layout)
        refreshSurfacesAfterConfigurationChange(rebuildPopup: false)
    }

    private func persistSettingsPage(_ page: SettingsWindowController.Page) {
        if settings.settingsPage != page.rawValue { session.updateSettings { $0.settingsPage = page.rawValue } }
    }

    func showSettings(page: SettingsWindowController.Page? = nil, module: PopupModule? = nil) {
        let controller = surfaces.settingsWindow ?? {
            let initialPage = page ?? settings.settingsPage.flatMap(SettingsWindowController.Page.init(rawValue:)) ?? .overview
            persistSettingsPage(initialPage)
            let created = SettingsWindowController(settings: settings, initialPage: initialPage) { [weak self] in self?.updateSettings($0) }
            (created.historyPolicy, created.loginItemService) = (coordinator?.historyPolicy ?? RetentionPolicy(), loginItemService)
            created.onAction = { [weak self] in self?.handleSettingsAction($0) }
            surfaces.adopt(created)
            return created
        }()
        surfaces.presentSettingsWindow(controller, snapshot: snapshot, page: page, module: module)
    }

    func updateSettings(_ updated: UserSettings, persist: Bool = true) {
        var updated = updated
        updated.otlpPort = UserSettings.clampedOTLPPort(updated.otlpPort)
        let previously = settings, wasPaused = effectivePaused
        let receiverChanged = updated.otlpEnabled != previously.otlpEnabled || (updated.otlpEnabled && updated.otlpPort != previously.otlpPort)
        let themeChanged = updated.theme != previously.theme || updated.chartStyle != previously.chartStyle
        let appearanceChanged = updated.appearance != previously.appearance, languageChanged = updated.language != previously.language
        let publicIP = updated.panelSettings(for: .network).showsPublicIP
        session.setSettings(updated, persist: persist)
        applySettings(themeChanged: themeChanged, appearanceChanged: appearanceChanged)
        surfaces.settingsWindow?.syncSettings(settings, deferLanguageRebuild: languageChanged)
        if updated.collectionPaused != previously.collectionPaused { syncPauseState(wasPaused: wasPaused) }
        if updated.popupNavigationMode != previously.popupNavigationMode { surfaces.popup.setNavigationMode(settings.popupNavigationMode) }
        if receiverChanged || updated.sampleInterval != previously.sampleInterval { restartCoordinator() }
        if languageChanged {
            languageRebuildWork?.cancel()
            let work = DispatchWorkItem { [weak self] in
                MainActor.assumeIsolated {
                    guard let self else { return }
                    self.languageRebuildWork = nil
                    self.surfaces.rebuildLocalized(self.snapshot)
                }
            }
            languageRebuildWork = work
            DispatchQueue.main.async(execute: work)
        }
        let monitorFrequency = updated.monitorFrequency
        if monitorFrequency != previously.monitorFrequency { enqueueCoordinatorCommand { await $0.setFrequencyMonitored(monitorFrequency) } }
        if publicIP != previously.panelSettings(for: .network).showsPublicIP { enqueueCoordinatorCommand { await $0.setPublicIPEnabled(publicIP) } }
    }

    private func startCoordinator() {
        guard surfaces.safeModeReason == nil, coordinator == nil else { return }
        coordinatorStartCount += 1
        coordinatorEpoch &+= 1
        let epoch = coordinatorEpoch, initialDemand = currentDemand(), priorStop = pendingStopTask
        (pendingStopTask, lastDemand) = (nil, initialDemand)
        let (paused, monitorsFrequency, publicIPEnabled, lowPowerMode) = (effectivePaused, settings.monitorFrequency, settings.panelSettings(for: .network).showsPublicIP, isLowPowerMode)
        let source = makeSource(), local = localSource, receiver = otlpReceiver
        let coordinator = AppCoordinator(
            directory: session.directory, source: source, otlpReceiver: receiver, hostResource: "local", declarations: session.declarations
        ) { [weak self] snapshot in
            Task { @MainActor in self?.apply(snapshot, epoch: epoch) }
        }
        (self.coordinator, snapshot.revision) = (coordinator, 0)
        presentSnapshot(otlpListener: initialOTLPState)
        coordinatorCommandTask = Task.detached(priority: .utility) {
            await priorStop?.value
            await coordinator.setDemand(initialDemand)
            if let local { await local.setLowPowerMode(lowPowerMode) }
            if paused { await coordinator.setPaused(true) }
            await coordinator.setFrequencyMonitored(monitorsFrequency)
            await coordinator.setPublicIPEnabled(publicIPEnabled)
            await coordinator.start()
        }
    }

    private func makeSource() -> any MetricSource {
        if let source = sourceFactory?(settings) {
            (localSource, otlpReceiver) = (source as? LocalSystemSource, source as? OTLPReceiver)
            return source
        }
        let local = LocalSystemSource(interval: settings.sampleInterval.seconds)
        let receiver = settings.otlpEnabled
            ? (try? LoopbackEndpoint(port: UserSettings.clampedOTLPPort(settings.otlpPort))).map { OTLPReceiver(endpoint: $0) } ?? OTLPReceiver(port: OTLPReceiver.defaultPort)
            : nil
        (localSource, otlpReceiver) = (local, receiver)
        return receiver.map { MultiplexedSource(sources: [local, $0]) } ?? local
    }

    private func restartCoordinator() {
        guard surfaces.safeModeReason == nil else { return }
        coordinatorRestartCount += 1
        let stopPrevious = detachCoordinator(), epoch = coordinatorEpoch, previousRestart = restartTask
        previousRestart?.cancel()
        presentSnapshot(otlpListener: initialOTLPState)
        restartTask = Task { @MainActor [weak self] in
            await previousRestart?.value
            await stopPrevious?.value
            guard !Task.isCancelled, let self, self.coordinatorEpoch == epoch else { return }
            self.restartTask = nil
            self.startCoordinator()
        }
    }

    private func applySettings(themeChanged: Bool = false, appearanceChanged: Bool = false) {
        let effectiveThemeChanged = themeChanged || DS.theme != settings.theme || DS.chartStyle != settings.chartStyle
        let previousAppearance = NSApp.appearance?.name, previousEffective = NSApp.effectiveAppearance.name
        let targetAppearance = settings.appearance.appearance
        let nextUnits = DisplayUnits(temperature: settings.temperatureUnit, space: settings.spaceUnit, bandwidth: settings.bandwidthFormat)
        let unitsChanged = MetricFormatter.currentUnits != nextUnits
        isApplyingSettings = true
        defer { isApplyingSettings = false }
        L10n.shared.language = settings.language
        NSApp.appearance = targetAppearance
        let effectiveAppearanceChanged = appearanceChanged || previousAppearance != targetAppearance?.name || previousEffective != NSApp.effectiveAppearance.name
        if DS.theme != settings.theme { DS.theme = settings.theme }
        if DS.chartStyle != settings.chartStyle { DS.chartStyle = settings.chartStyle }
        MetricFormatter.currentUnits = nextUnits
        MetricFormatter.currentLocale = Locale(identifier: L10n.shared.resolved.localeIdentifier)
        surfaces.applySettings(snapshot, themeChanged: effectiveThemeChanged, appearanceChanged: effectiveAppearanceChanged, unitsChanged: unitsChanged)
        updateCollectionDemand()
    }
}
