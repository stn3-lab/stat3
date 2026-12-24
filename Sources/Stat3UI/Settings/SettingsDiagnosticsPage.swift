import AppKit
import Stat3Charts
import Stat3Model
import Stat3Sources
import Stat3Store

extension SettingsPageView {
    // MARK: diagnostics

    func buildDiagnostics() {
        let snapshot = currentSnapshot, localRow = infoRow("settings.diagnostics.health.local", detail: "")
        let sourceRows = snapshot.sourceHealth.keys.sorted { $0.rawValue < $1.rawValue }.map { ($0, SettingsRowView(title: sourceName($0), detail: "")) }
        func revealButton(id: String, url: @escaping () -> URL?) -> NSButton {
            actionButton("settings.diagnostics.reveal", id: id) { if let target = url() { NSWorkspace.shared.activateFileViewerSelecting([target]) } }
        }
        let historyReveal = revealButton(id: "diagnostics.history.reveal") { [weak self] in
            self?.controller?.historyDatabasePath.map { FileManager.default.fileExists(atPath: $0) ? URL(fileURLWithPath: $0) : URL(fileURLWithPath: $0).deletingLastPathComponent() }
        }
        let historyClear = actionButton("settings.diagnostics.history.clear", id: "diagnostics.history.clear") { [weak self] in
            guard let self else { return }
            self.confirmDestructiveAction(DestructiveConfirmation(
                title: L10n.shared.text("settings.diagnostics.history.clear.confirmTitle"),
                message: L10n.shared.text("settings.diagnostics.history.clear.confirmMessage"),
                confirmTitle: L10n.shared.text("settings.diagnostics.history.clear.confirmAction"),
                cancelTitle: L10n.shared.text("settings.confirm.cancel")
            )) { [weak self] in
                self?.controller?.onAction?(.clearHistory)
            }
        }
        let historyRow = infoRow("settings.diagnostics.history", detail: "", control: makeSettingsStack([historyReveal, historyClear]))
        let declarationReveal = revealButton(id: "diagnostics.declarations.reveal") { [weak self] in self?.controller?.declarationsDirectory }
        let declarationSummaryRow = infoRow("settings.diagnostics.declarations.folder", detail: "", control: declarationReveal)
        let policy = controller?.historyPolicy ?? RetentionPolicy(), presetState = localAIPresetState(snapshot)
        let presetButton = actionButton(presetState == .absent ? "settings.diagnostics.preset.install" : "settings.diagnostics.preset.reload", id: "diagnostics.preset") { [weak self] in
            self?.controller?.onAction?(.installLocalAIPreset)
        }
        presetButton.isEnabled = controller?.declarationsDirectory != nil
        let retentionUnits: (TimeInterval, TimeInterval) -> Int = { seconds, unit in
            guard seconds.isFinite, unit.isFinite, unit > 0, seconds > 0, (seconds / unit).isFinite else { return 0 }
            return seconds / unit >= Double(Int.max) ? Int.max : Int(seconds / unit)
        }
        addTitle("settings.page.diagnostics")
        addSection("settings.diagnostics.health", rows: [localRow] + sourceRows.map(\.1) + [
            historyRow,
            infoRow("settings.diagnostics.health.retention", detail: L10n.shared.text("settings.diagnostics.retention", retentionUnits(policy.rawWindow, 3600), retentionUnits(policy.minuteWindow, 3600), retentionUnits(policy.hourWindow, 86_400))),
            declarationSummaryRow,
            infoRow("settings.diagnostics.preset.title", detail: presetState.detail(status: controller?.localAIPresetStatus), control: presetButton),
        ])

        let declRows = snapshot.declarations.map { SettingsRowView(title: $0.displayTitle.map(L10n.shared.text) ?? sourceName($0.source), detail: "") }
            + (controller?.declarationRejected ?? []).map { SettingsRowView(title: $0.file, detail: "") }
        if !declRows.isEmpty { addSection("settings.diagnostics.declarations", rows: declRows) }

        let otlpRow = settingSwitch("settings.otlpEnabled", \.otlpEnabled, detail: "")
        addSection("settings.diagnostics.receiver", rows: [otlpRow, otlpPortRow()])
        disclosurePlate("settings.diagnostics.otlp.guide", toggling: \.showsOTLPGuide, on: .diagnostics)
        if showsOTLPGuide { addWide(otlpGuideView()) }

        disclosurePlate("settings.diagnostics.provenance", toggling: \.showsDiagnostics, on: .diagnostics)
        var machineLabel: NSTextField?
        if showsDiagnostics {
            ["settings.diagnostics.note", "settings.diagnostics.note.missingUnits"].forEach(addNote)
            if controller?.menuBarAreaEstimated == true { addNote("settings.diagnostics.note.estimatedWidth") }
            addGroup("settings.diagnostics.metrics")
            for row in MetricProvenance.all() {
                addInsetLabel(makeSettingsLabel("\(row.title) · \(row.name)"), top: 2)
                addNote(text: row.summary(sampleInterval: settings.sampleInterval.seconds))
            }
            if snapshot.machine != nil { machineLabel = addNote(text: "") }
        }

        bindLiveUpdater { [weak self] in
            guard let self else { return }
            let snapshot = self.currentSnapshot
            otlpRow.setDetail(self.otlpStatusText(snapshot))
            localRow.setDetail(self.localHealthText(snapshot))
            for (id, row) in sourceRows { if let health = snapshot.sourceHealth[id] { row.setDetail(self.healthText(health)) } }
            let summary = L10n.shared.text("settings.diagnostics.declarations.summary", snapshot.declarations.count, self.controller?.declarationRejected.count ?? 0)
            declarationSummaryRow.setDetail(self.controller?.declarationsDirectory.map { "\(($0.path as NSString).abbreviatingWithTildeInPath) · \(summary)" } ?? summary)
            let declDetails = snapshot.declarations.map {
                L10n.shared.text("settings.diagnostics.declaration.loaded", L10n.shared.text("settings.diagnostics.declaration.metrics", count: $0.metrics.count), L10n.shared.text("settings.diagnostics.declaration.charts", count: $0.charts.count))
            } + (self.controller?.declarationRejected ?? []).map { L10n.shared.text("settings.diagnostics.declaration.rejected", $0.issues.first?.description ?? "") }
            for (row, detail) in zip(declRows, declDetails) { row.setDetail(detail) }
            historyRow.setDetail(self.historyStatusDetail())
            let historyAvailable = self.controller?.historyDatabasePath != nil
            (historyReveal.isEnabled, historyClear.isEnabled, declarationReveal.isEnabled) = (historyAvailable, historyAvailable && self.controller?.onAction != nil, self.controller?.declarationsDirectory != nil)
            if let machine = snapshot.machine {
                let text = L10n.shared.text("settings.diagnostics.machine", machine.summary)
                if machineLabel?.stringValue != text { machineLabel?.stringValue = text }
            }
        }
    }

    private func localHealthText(_ snapshot: AppSnapshot) -> String {
        if settings.collectionPaused { return L10n.shared.text("settings.diagnostics.health.paused") }
        if let error = snapshot.storeError { return L10n.shared.text("settings.diagnostics.health.storeError", error) }
        let count = snapshot.series.count { $0.key.metric.source == "local" }, missing = snapshot.unavailable.keys.count { $0.source == "local" }
        return count == 0 ? L10n.shared.text("settings.diagnostics.health.empty") : L10n.shared.text("settings.diagnostics.health.ok", count, missing)
    }

    private func localAIPresetState(_ snapshot: AppSnapshot) -> LocalAIPresetState {
        guard let dir = controller?.declarationsDirectory,
              FileManager.default.fileExists(atPath: dir.appendingPathComponent(LocalAIPreset.fileName).path) else { return .absent }
        if let rejection = controller?.declarationRejected.first(where: { $0.file == LocalAIPreset.fileName }) {
            return .rejected(rejection.issues.first ?? DeclarationIssue(path: LocalAIPreset.fileName, message: "declaration rejected"))
        }
        return snapshot.declarations.contains(where: LocalAIPreset.isPreset) ? .loaded : .pending
    }

    /// Compact quick-connect guide under the receiver: endpoint, environment, smoke command, and copy buttons.
    private func otlpGuideView() -> NSView {
        let inset = DS.Metrics.settingsRowLabelInset, guide = FlippedStackView.vertical(spacing: 4)
        guide.edgeInsets = NSEdgeInsets(top: 6, left: inset, bottom: 8, right: inset)
        let port = effectiveOTLPPort, command = LocalOTLPGuide.testCommand(port: port)
        otlpGuideCommand = command
        var commandLabel: NSTextField?
        for (caption, code) in [("settings.diagnostics.otlp.endpoint" as LocalizationKey, LocalOTLPGuide.endpoint(port: port)),
                                ("settings.diagnostics.otlp.environment", LocalOTLPGuide.environment(port: port)),
                                ("settings.diagnostics.otlp.command", command)] {
            let title = makeSettingsLabel(L10n.shared.text(caption), font: DS.Font.note, color: DS.Color.secondaryLabel)
            let label = makeSettingsLabel(code, font: DS.Font.code, wrapping: true, lines: 0, compressible: true)
            label.isSelectable = true
            if caption == "settings.diagnostics.otlp.command" { commandLabel = label }
            [title, label].forEach(guide.addArrangedSubview)
            guide.setCustomSpacing(2, after: title)
            label.widthAnchor.constraint(equalTo: guide.widthAnchor, constant: -2 * inset).isActive = true
            guide.setCustomSpacing(8, after: label)
        }
        let feedback = makeSettingsLabel("", font: DS.Font.note, color: DS.Color.secondaryLabel), smokeCommandLabel = commandLabel
        func copyText(_ text: String) {
            let pb = controller?.pasteboard ?? .general
            feedback.stringValue = L10n.shared.text((controller?.copyText?(text, pb) ?? LocalOTLPGuide.copy(text, to: pb)) ? "settings.diagnostics.otlp.copied" : "settings.diagnostics.otlp.copyFailed")
        }
        [makeSettingsStack([
            actionButton("settings.diagnostics.otlp.copyEnvironment", id: "diagnostics.otlp.copyEnv") { [weak self] in
                if let self { copyText(LocalOTLPGuide.environment(port: self.effectiveOTLPPort)) }
            },
            actionButton("settings.diagnostics.otlp.copyCommand", id: "diagnostics.otlp.copyCmd") { [weak self, weak smokeCommandLabel] in
                guard let self else { return }
                let fresh = LocalOTLPGuide.testCommand(port: self.effectiveOTLPPort, now: Date())
                self.otlpGuideCommand = fresh
                smokeCommandLabel?.stringValue = fresh
                copyText(fresh)
            },
        ]), feedback].forEach(guide.addArrangedSubview)
        return guide
    }

    private var effectiveOTLPPort: UInt16 { UserSettings.clampedOTLPPort(settings.otlpPort) }

    private func otlpPortRow() -> SettingsRowView {
        let title = L10n.shared.text("settings.otlp.port"), field = NSTextField()
        let detail = L10n.shared.text("settings.otlp.port.detail", Int(UserSettings.validOTLPPortRange.lowerBound), Int(UserSettings.validOTLPPortRange.upperBound), Int(UserSettings.defaultOTLPPort))
        (field.delegate, field.isEditable, field.isSelectable, field.isBezeled, field.bezelStyle) = (self, true, true, true, .roundedBezel)
        (field.controlSize, field.font, field.textColor, field.alignment, field.stringValue, field.placeholderString) = (.small, DS.Font.listRow, DS.Color.label, .right, String(effectiveOTLPPort), String(UserSettings.defaultOTLPPort))
        field.cell?.sendsActionOnEndEditing = true
        field.setAccessibilityLabel(title)
        field.setAccessibilityIdentifier("settings.otlp.port")
        bindAction(field, key: "settings.otlp.port") { [weak self] sender in
            guard let self, let textField = sender as? NSTextField else { return }
            let resolved = UserSettings.parsedOTLPPort(textField.stringValue) ?? self.effectiveOTLPPort
            textField.stringValue = String(resolved)
            if self.settings.otlpPort != resolved { self.commit { $0.otlpPort = resolved } }
        }
        return SettingsRowView(title: title, detail: detail, control: field, controlWidth: 84)
    }

    private func otlpStatusText(_ snapshot: AppSnapshot) -> String {
        guard settings.otlpEnabled else { return L10n.shared.text("settings.otlp.status.off") }
        let port = Int(effectiveOTLPPort)
        func issue(_ value: OTLPListenerIssue) -> String {
            switch value {
            case .addressInUse: L10n.shared.text("settings.otlp.issue.addressInUse")
            case .permissionDenied: L10n.shared.text("settings.otlp.issue.permissionDenied")
            case .addressUnavailable: L10n.shared.text("settings.otlp.issue.addressUnavailable")
            case .networkDown: L10n.shared.text("settings.otlp.issue.networkDown")
            case .other(let detail): detail
            }
        }
        return switch snapshot.otlpListener {
        case .listening(let bound): L10n.shared.text("settings.otlp.status.listening", Int(bound))
        case .waiting(let err): L10n.shared.text("settings.otlp.status.waiting", port, issue(err))
        case .failed(let err): L10n.shared.text("settings.otlp.status.failed", issue(err))
        case .stopped: L10n.shared.text("settings.otlp.status.stopped")
        case .starting, nil: L10n.shared.text("settings.otlp.status.starting", port)
        }
    }

    private func sourceName(_ id: SourceID) -> String { id.rawValue == "otlp" ? L10n.shared.text("settings.diagnostics.source.otlp") : id.rawValue }
    private func historyStatusDetail() -> String {
        if controller?.historyClearFailed == true { return L10n.shared.text("settings.diagnostics.history.clearFailed") }
        let bytes = MetricFormatter.decimalBytes(controller?.historyDatabaseSize.flatMap { $0 >= 0 ? UInt64($0) : nil })
        let path = controller?.historyDatabasePath.map { ($0 as NSString).abbreviatingWithTildeInPath } ?? L10n.shared.text("settings.diagnostics.history.unavailable")
        return L10n.shared.text("settings.diagnostics.history.detail", path, bytes)
    }

    func diagnosticsStructureRows() -> [String] {
        let snapshot = currentSnapshot, policy = controller?.historyPolicy ?? RetentionPolicy()
        var rows = [
            "history:\(policy.rawWindow)|\(policy.minuteWindow)|\(policy.hourWindow)",
            "provenance:\(showsDiagnostics)", "otlp-guide:\(showsOTLPGuide)", "otlp-port:\(effectiveOTLPPort)",
            "local-ai-preset:\(localAIPresetState(snapshot).structureToken)|\(controller?.localAIPresetStatus.map(String.init(describing:)) ?? "")",
        ] + snapshot.sourceHealth.keys.sorted { $0.rawValue < $1.rawValue }.map { "source:\($0.rawValue)" }
            + snapshot.declarations.map { "declaration:\($0.source.rawValue)|\($0.titleKey?.rawValue ?? "")|\($0.title ?? "")" }
            + (controller?.declarationRejected ?? []).map { "rejected:\($0.file)" }
        if showsDiagnostics {
            rows += ["interval:\(settings.sampleInterval.rawValue)"] + (snapshot.machine != nil ? ["machine"] : []) + (controller?.menuBarAreaEstimated == true ? ["estimated-width"] : [])
        }
        return rows
    }

    private func healthText(_ health: SourceHealth) -> String {
        switch health.notice {
        case .dropped: L10n.shared.text("settings.diagnostics.source.dropped", health.receivedBatches, health.droppedBatches)
        case .lagged: L10n.shared.text("settings.diagnostics.source.lag", String(format: "%+.1f", locale: Locale(identifier: L10n.shared.resolved.localeIdentifier), health.timestampLag ?? 0), health.receivedBatches)
        case .healthy: L10n.shared.text("settings.diagnostics.source.ok", count: health.receivedBatches)
        }
    }
}

private enum LocalAIPresetState: Equatable {
    case absent, pending, loaded, rejected(DeclarationIssue)
    var structureToken: String { if case .rejected(let issue) = self { "rejected:\(issue.description)" } else { String(describing: self) } }

    @MainActor func detail(status: LocalAIPresetStatus?) -> String {
        if case .rejected(let issue) = self { return L10n.shared.text("settings.diagnostics.preset.rejected", issue.description) }
        let key: LocalizationKey = switch (self, status) {
        case (.pending, _): "settings.diagnostics.preset.pending"
        case (.loaded, .installed): "settings.diagnostics.preset.added"
        case (.loaded, .alreadyInstalled): "settings.diagnostics.preset.unchanged"
        case (.loaded, .failed), (.absent, .failed): "settings.diagnostics.preset.failed"
        case (.loaded, nil): "settings.diagnostics.preset.installed"
        default: "settings.diagnostics.preset.detail"
        }
        return L10n.shared.text(key)
    }
}

/// One built-in metric's self-check row: contract declaration, source, and formatting.
@MainActor
struct MetricProvenance {
    let name, title, unit, instrument, source, precision: String
    let dimensions: [String], isSlow: Bool

    func cadence(for sampleInterval: TimeInterval) -> TimeInterval {
        isSlow ? LocalSystemSource.slowInterval(fast: sampleInterval, watched: true) : sampleInterval
    }

    func summary(sampleInterval: TimeInterval) -> String {
        let every = L10n.shared.text("settings.diagnostics.interval", String(format: "%g", cadence(for: sampleInterval)))
        return dimensions.isEmpty
            ? L10n.shared.text("settings.diagnostics.metricRow", unit, instrument, precision, every, source)
            : L10n.shared.text("settings.diagnostics.metricRowWithDimensions", unit, instrument, precision, dimensions.joined(separator: ", "), every, source)
    }

    static func all() -> [MetricProvenance] {
        BuiltinMetrics.all.map { metric in
            let formatKey: LocalizationKey = switch metric.display.format {
            case .number: "settings.diagnostics.format.number"
            case .percent, .ratio: "settings.diagnostics.format.percent"
            case .bytes: "settings.diagnostics.format.bytes"
            case .bytesPerSecond: "settings.diagnostics.format.bytesPerSecond"
            case .duration: "settings.diagnostics.format.duration"
            case .temperature: "settings.diagnostics.format.temperature"
            case .power: "settings.diagnostics.format.power"
            case .frequency: "settings.diagnostics.format.frequency"
            }
            let instrumentKey: LocalizationKey = metric.template.instrument == .gauge ? "settings.diagnostics.instrument.gauge"
                : (metric.template.instrument == .sum ? "settings.diagnostics.instrument.sum" : "settings.diagnostics.instrument.histogram")
            let precision: String = switch metric.display.format {
            case .number(let d), .percent(let d), .ratio(let d):
                d == 0 ? L10n.shared.text("settings.diagnostics.precision.whole") : L10n.shared.text("settings.diagnostics.precision.decimals", count: d)
            default: L10n.shared.text("settings.diagnostics.precision.auto")
            }
            return MetricProvenance(
                name: metric.name.rawValue, title: L10n.shared.text(metric.display.title), unit: L10n.shared.text(formatKey),
                instrument: L10n.shared.text(instrumentKey), source: L10n.shared.text(metric.provenanceSource ?? "settings.diagnostics.source.localCollector"),
                precision: precision, dimensions: metric.dimensions.map(L10n.shared.text), isSlow: metric.isSlow
            )
        }
    }
}

/// Quick-connect text for local OTLP tools (copied to pasteboard; never executed by the app).
public enum LocalOTLPGuide {
    private static let maxEpochSeconds: Double = 9_223_372_036

    public static func endpoint(port: UInt16 = UserSettings.defaultOTLPPort) -> String { "http://127.0.0.1:\(UserSettings.clampedOTLPPort(port))/v1/metrics" }
    public static func environment(port: UInt16 = UserSettings.defaultOTLPPort) -> String {
        let clamped = UserSettings.clampedOTLPPort(port)
        return "export OTEL_EXPORTER_OTLP_PROTOCOL=http/protobuf\nexport OTEL_EXPORTER_OTLP_ENDPOINT=http://127.0.0.1:\(clamped)\nexport OTEL_EXPORTER_OTLP_METRICS_ENDPOINT=\(endpoint(port: clamped))"
    }

    /// Real OTLP/HTTP JSON gauge request for `LocalAIPreset.smokeMetric` with a fresh timestamp.
    public static func payload(now: Date = Date()) -> String {
        let raw = now.timeIntervalSince1970
        let seconds = raw.isFinite ? min(max(0, raw), maxEpochSeconds) : (raw > 0 ? maxEpochSeconds : 0)
        return #"{"resourceMetrics":[{"resource":{"attributes":[{"key":"service.name","value":{"stringValue":"stat3-local-ai-smoke"}}]},"scopeMetrics":[{"scope":{"name":"stat3.local-ai"},"metrics":[{"name":"\#(LocalAIPreset.smokeMetric.rawValue)","unit":"1","gauge":{"dataPoints":[{"timeUnixNano":"\#(Int64((seconds * 1e9).rounded()))","asDouble":3}]}}]}]}]}"#
    }

    public static func testCommand(port: UInt16 = UserSettings.defaultOTLPPort, now: Date = Date()) -> String {
        "curl --fail-with-body -sS -X POST \(endpoint(port: port)) \\\n  -H 'Content-Type: application/json' \\\n  --data-binary '\(payload(now: now))'"
    }

    /// Copies one snippet. The return value lets a caller report a failed pasteboard write honestly.
    @discardableResult
    public static func copy(_ text: String, to pasteboard: NSPasteboard = .general) -> Bool {
        pasteboard.clearContents()
        return pasteboard.setString(text, forType: .string)
    }
}
