import XCTest
@testable import Stat3Model

final class PanelCatalogTests: XCTestCase {
    private typealias M = ModelTestSupport
    /// A fixed recipe file keeps these checks independent of the host Mac's `hw.model`.
    private let sensorModel = "Mac16,11"

    private func rowContent(
        _ module: PopupModule, id: String, settings: ModulePanelSettings? = nil,
        fanCount: Int = 1, fanIndices: [Int]? = nil, sensorModel: String? = nil
    ) -> PanelRowContent? {
        let model = if let fanIndices {
            PanelCatalog.model(for: module, settings: settings ?? .default(for: module), fanIndices: fanIndices, sensorModel: sensorModel ?? self.sensorModel)
        } else {
            PanelCatalog.model(for: module, settings: settings ?? .default(for: module), fanCount: fanCount, sensorModel: sensorModel ?? self.sensorModel)
        }
        return model.rows.first { $0.id == id }?.content
    }

    private func readouts(
        _ module: PopupModule, id: String, settings: ModulePanelSettings? = nil,
        fanCount: Int = 1, fanIndices: [Int]? = nil, message: String = "expected a readout list",
        file: StaticString = #filePath, line: UInt = #line
    ) throws -> [PanelReadout] {
        guard case .readouts(let lines)? = rowContent(module, id: id, settings: settings, fanCount: fanCount, fanIndices: fanIndices) else {
            XCTFail(message, file: file, line: line)
            throw CancellationError()
        }
        return lines
    }

    func testPopupModuleInferenceAcrossMetricsAndBindings() {
        let inferred: [(MetricName, PopupModule?)] = [
            ("system.cpu.utilization", .cpu), ("system.cpu.core.utilization", .cpu),
            ("system.cpu.load_average.1m", .cpu), ("system.cpu.load_average.5m", .cpu),
            ("system.cpu.load_average.15m", .cpu), ("system.uptime", .cpu),
            ("system.gpu.utilization", .gpu), ("system.memory.pressure", .memory),
            ("system.disk.io.rate", .disk), ("system.network.io.rate", .network),
            ("system.temperature.cpu", .sensors), ("system.fan.speed", .sensors),
            ("system.power.usage", .power), ("system.battery.power", .power),
            (BuiltinMetrics.cpuPerformanceUtilization.name, .cpu), (BuiltinMetrics.cpuEfficiencyUtilization.name, .cpu),
            (BuiltinMetrics.memoryPageIns.name, .memory), (BuiltinMetrics.memoryPageOuts.name, .memory),
            (BuiltinMetrics.memorySwapUsed.name, .memory), (BuiltinMetrics.memorySwapLimit.name, .memory),
            (BuiltinMetrics.diskVolumeUsed.name, .disk), (BuiltinMetrics.diskVolumePurgeable.name, .disk),
            (BuiltinMetrics.networkInterfaceIO.name, .network), ("custom.metric", nil),
        ]
        for (metric, expected) in inferred { XCTAssertEqual(PopupModule.of(metric), expected, metric.rawValue) }
        for metric in BuiltinMetrics.all { XCTAssertEqual(PopupModule.of(metric.name), metric.module, metric.name.rawValue) }
        let gpu = M.binding(.ringGroup, [BuiltinMetrics.gpuUtilization.ref(), BuiltinMetrics.gpuMemoryUtilization.ref()])
        XCTAssertEqual(PopupModule.of(gpu), .gpu)
        XCTAssertNil(PopupModule.of(M.binding(.line, [.local("custom.metric")])))
    }

    func testEveryModuleCatalogRowIsUniqueAndWellFormed() {
        for module in PopupModule.allCases {
            let model = PanelCatalog.model(for: module)
            XCTAssertEqual(model.module, module)
            XCTAssertFalse(model.rows.isEmpty, "\(module) has no panel rows")
            XCTAssertEqual(Set(model.rows.map(\.id)).count, model.rows.count, "\(module) has duplicate row ids")
            for row in PanelCatalog.rows(for: module) {
                XCTAssertFalse(row.id.isEmpty)
                if let value = row.value { XCTAssertTrue(value.isValid, "\(row.id) has an invalid value ref") }
                for ref in row.detail { XCTAssertTrue(ref.isValid, "\(row.id) has an invalid detail ref") }
                if !row.hasDetail { XCTAssertNil(row.scaleMaximum, "\(row.id) has a scale but no chart") }
                else { XCTAssertFalse(row.detail.isEmpty) }
            }
        }
    }

    func testCPUPowerAndSensorsReferenceGrammar() {
        let cpuRows = PanelCatalog.rows(for: .cpu)
        XCTAssertEqual(cpuRows.map(\.id), ["cpu.cores", "cpu.processes", "cpu.load", "cpu.uptime"])
        XCTAssertFalse(cpuRows.map(\.id).contains("cpu.frequency"))
        guard case .coreRings(let clusters) = cpuRows[0].content else { return XCTFail("the core section is a ring grid") }
        XCTAssertEqual(clusters.map { $0.value.attributes?["cluster"] }, ["E", "P"])
        XCTAssertTrue(clusters.allSatisfy { $0.value.aggregation == .average })
        XCTAssertFalse(cpuRows[0].hasDetail)
        guard case .metrics(let load) = cpuRows[2].content else { return XCTFail("load carries three readings") }
        XCTAssertEqual(load.map(\.name.rawValue), [
            "system.cpu.load_average.1m", "system.cpu.load_average.5m", "system.cpu.load_average.15m",
        ])

        let powerRows = PanelCatalog.rows(for: .power)
        XCTAssertEqual(powerRows.map(\.id), ["power.flow"])
        guard case .powerFlow(_, let components) = powerRows[0].content else { return XCTFail("the power panel is the flow diagram") }
        XCTAssertEqual(components.map { $0.value.attributes?["component"] }, ["cpu", "gpu", "ane", "memory"])

        let entries = SensorNameTable.entries(forModel: sensorModel)
        let sensorRows = PanelCatalog.rows(for: .sensors, sensorModel: sensorModel)
        XCTAssertEqual(sensorRows.map(\.id), ["sensors.temperature", "sensors.fans", "sensors.frequency"])
        XCTAssertFalse(sensorRows.map(\.id).contains("sensors.rings"))
        switch sensorRows[0].content {
        case .readouts(let lines):
            XCTAssertEqual(lines.count, entries?.count ?? lines.count)
            XCTAssertEqual(lines.first?.scaleMaximum, 100)
            if let first = entries?.first {
                XCTAssertEqual(lines.first?.title, .literal(first.name))
                XCTAssertEqual(lines.first?.value.attributes?["sensor"], first.key)
            }
        case .sensorReadings(let maximum):
            XCTAssertEqual(maximum, 100)
        default:
            XCTFail("the temperature card is a readout list")
        }
        guard case .readouts(let fans) = sensorRows[1].content else { return XCTFail("the fan card is a readout list") }
        XCTAssertTrue(fans.count == 1 && fans[0].value.name.rawValue == "system.fan.speed"
                      && fans[0].value.attributes?["fan"] == "0" && fans[0].fraction?.name.rawValue == "system.fan.utilization")
        guard case .readouts(let frequency) = sensorRows[2].content else { return XCTFail("the frequency card is a readout list") }
        XCTAssertEqual(frequency.map(\.value.attributes?["cluster"]), ["E", "P", nil])
        XCTAssertEqual(frequency.last?.value.name.rawValue, "system.gpu.frequency")
    }

    func testMemoryAndProcessRowReferenceGrammar() {
        let rows = PanelCatalog.rows(for: .memory)
        XCTAssertEqual(rows.map(\.id), ["memory.composition", "memory.processes", "memory.pages", "memory.swap"])
        XCTAssertNil(rows[0].value)
        XCTAssertEqual(rows[0].detail.count, 3, "the history card plots app / wired / compressed")
        guard case .composition(let items) = rows[0].content else { return XCTFail("the first card is the composition list") }
        XCTAssertEqual(items.map(\.value.attributes?["state"]), ["app", "wired", "compressed", "free"])
        XCTAssertNil(items.last?.role, "free space is neutral, not a data role")
        guard case .lines(let pages) = rows[2].content else { return XCTFail("the page card is a title-less readout list") }
        XCTAssertEqual(pages.map(\.value.name.rawValue), ["system.memory.page.ins", "system.memory.page.outs"])
        guard case .swap(let used, let total) = rows[3].content else { return XCTFail("the last card is the swap bar") }
        XCTAssertEqual(used.name.rawValue, "system.memory.swap.usage")
        XCTAssertEqual(total.name.rawValue, "system.memory.swap.limit")

        for (module, id, expected) in [
            (PopupModule.cpu, "cpu.processes", PanelRowContent.processes(sort: .cpu, limit: 8)),
            (.memory, "memory.processes", .processes(sort: .memory, limit: 5)),
            (.disk, "disk.processes", .readWriteProcesses(limit: 5, order: .automatic)),
            (.network, "network.processes", nil),
        ] as [(PopupModule, String, PanelRowContent?)] {
            XCTAssertEqual(rowContent(module, id: id), expected)
        }
        XCTAssertFalse(PanelCatalog.rows(for: .cpu).first { $0.id == "cpu.processes" }?.hasDetail ?? true)
    }

    func testTheFansCardListsOneLinePerFanAndHonoursTheHiddenFanSwitches() throws {
        let fans = try readouts(.sensors, id: "sensors.fans", fanCount: 2)
        XCTAssertEqual(fans.map(\.title), [.counted("panel.fan.numbered", 1), .counted("panel.fan.numbered", 2)])
        XCTAssertEqual([fans.map { $0.value.attributes?["fan"] }, fans.map { $0.fraction?.attributes?["fan"] }], [["0", "1"], ["0", "1"]])

        for (shown, message) in [
            (try readouts(.sensors, id: "sensors.fans", settings: ModulePanelSettings(processCount: 0, hiddenFans: [0]), fanCount: 2), "hiding the first fan does not renumber the second"),
            (try readouts(.sensors, id: "sensors.fans", settings: ModulePanelSettings(processCount: 0, hiddenFans: [0]), fanIndices: [1]), "sparse fan indices keep SMC numbering"),
        ] {
            XCTAssertEqual(shown.map(\.title), [.counted("panel.fan.numbered", 2)], message)
            XCTAssertEqual([shown.map { $0.value.attributes?["fan"] }, shown.map { $0.fraction?.attributes?["fan"] }], [["1"], ["1"]])
        }
        XCTAssertNil(rowContent(.sensors, id: "sensors.fans", fanCount: 0), "a machine with no fans draws no fan section, not an empty heading")
        XCTAssertNil(rowContent(.sensors, id: "sensors.fans", settings: ModulePanelSettings(processCount: 0, hiddenFans: [1]), fanIndices: [1]))
        XCTAssertNil(rowContent(.sensors, id: "sensors.fans", fanIndices: []))
    }

    func testTheTemperatureRowLimitAppliesAfterTheDetailLevelAndFilter() throws {
        var settings = ModulePanelSettings(processCount: 0, sensorsDisplayMode: .all)
        func temperatureReadouts() throws -> [PanelReadout] { try readouts(.sensors, id: "sensors.temperature", settings: settings) }

        let every = try temperatureReadouts()
        XCTAssertGreaterThan(every.count, 3)

        settings.temperatureRows = 3
        XCTAssertEqual(try temperatureReadouts(), Array(every.prefix(3)))

        settings.temperatureRows = 0
        XCTAssertEqual(try temperatureReadouts().count, every.count, "zero keeps every line")

        settings.temperatureRows = 2
        settings.hiddenSensors = [every[0].value.attributes?["sensor"] ?? ""]
        XCTAssertEqual(try temperatureReadouts(), Array(every.dropFirst().prefix(2)),
                       "the limit counts the lines left after the sensor filter")
    }

    func testFactoryTemperatureCardGroupingAndDisplayModeRoundTrip() throws {
        let entries = try XCTUnwrap(SensorNameTable.entries(forModel: sensorModel))
        guard case .sensorGroups(let groups)? = rowContent(.sensors, id: "sensors.temperature") else {
            return XCTFail("the factory temperature card is the grouped summary")
        }
        XCTAssertEqual(groups.map(\.id), ["efficiency", "performance", "graphics", "system"])
        XCTAssertEqual(groups.map(\.title), [
            .localized("panel.efficiency.cores"), .localized("panel.performance.cores"),
            .localized("panel.graphics"), .localized("panel.sensors.system"),
        ])
        let members = groups.flatMap(\.members)
        XCTAssertEqual(members.count, entries.count)
        XCTAssertTrue(members.allSatisfy { $0.scaleMaximum == 100 })

        var all = ModulePanelSettings.default(for: .sensors)
        all.sensorsDisplayMode = .all
        let flat = try readouts(.sensors, id: "sensors.temperature", settings: all, message: "All Sensors is the flat readout list")
        XCTAssertEqual(Set(flat.map(\.value)), Set(members.map(\.value)))

        XCTAssertNil(try M.decode(ModulePanelSettings.self, "{}").sensorsDisplayMode)
        guard case .sensorGroups? = rowContent(.sensors, id: "sensors.temperature", settings: ModulePanelSettings(processCount: 0))
        else { return XCTFail("the factory config opens on the grouped summary") }
        var roundTrip = ModulePanelSettings(processCount: 0, sensorsDisplayMode: .all)
        XCTAssertEqual(try M.roundTrip(roundTrip).sensorsDisplayMode, .all)
        roundTrip.sensorsDisplayMode = nil
        XCTAssertNil(try M.roundTrip(roundTrip).sensorsDisplayMode, "the grouped factory choice is the absent key")
    }

    func testDiskPanelExpandsVolumesAndKeepsTheActivityPair() {
        let rows = PanelCatalog.rows(for: .disk)
        XCTAssertEqual(rows.map(\.id), ["disk.volumes", "disk.networkVolumes", "disk.removableVolumes", "disk.activity", "disk.processes"])
        XCTAssertEqual(rows.prefix(3).map(\.content), [.volumeList(.local), .volumeList(.network), .volumeList(.removable)])

        guard case .diskActivity(let read, let write, let graph) = rows[3].content else { return XCTFail("the activity card takes the read/write pair") }
        XCTAssertTrue(read.attributes?["direction"] == "read" && write.attributes?["direction"] == "write" && graph == .centered && rows[3].detail == [read, write])

        guard case .diskActivity(_, _, let chosen)? = rowContent(
            .disk, id: "disk.activity", settings: ModulePanelSettings(processCount: 0, diskActivityGraph: .stacked)
        ) else { return XCTFail("the activity card takes the read/write pair") }
        XCTAssertEqual(chosen, .stacked)
    }

    func testDiskAndNetworkPanelLayoutOptions() {
        XCTAssertEqual(PanelCatalog.diskOrder(placement: .combined), [
            "disk.volumes", "disk.networkVolumes", "disk.removableVolumes", "disk.activity", "disk.processes",
        ])
        XCTAssertEqual(PanelCatalog.diskOrder(placement: .separate), [
            "disk.volumes", "disk.activity", "disk.networkVolumes", "disk.removableVolumes", "disk.processes",
        ])

        var disk = ModulePanelSettings.default(for: .disk)
        XCTAssertEqual(rowContent(.disk, id: "disk.processes", settings: disk), .readWriteProcesses(limit: 5, order: .automatic))
        disk.diskSort = .write
        XCTAssertEqual(rowContent(.disk, id: "disk.processes", settings: disk), .readWriteProcesses(limit: 5, order: .write))

        var network = ModulePanelSettings.default(for: .network)
        network.bandwidthMode = .separate
        network.networkGraph = .stacked
        XCTAssertNil(rowContent(.network, id: "network.bandwidth", settings: network), "separate mode removes the whole-machine bandwidth card")
        XCTAssertEqual(rowContent(.network, id: "network.interfaces", settings: network), .interfaceListWithBandwidth(graph: .stacked),
                       "the graph type still governs each separate card")
    }

    func testModulePanelRowOrderingProcessCountsFormatsAndHistoryWindows() throws {
        let customized = PanelCatalog.model(for: .cpu, settings: ModulePanelSettings(processCount: 20, hiddenRows: ["cpu.load"]))
        XCTAssertFalse(customized.rows.contains { $0.id == "cpu.load" })
        XCTAssertEqual(customized.rows.first(where: { $0.id == "cpu.processes" })?.content, .processes(sort: .cpu, limit: 20))

        XCTAssertFalse(PanelCatalog.model(for: .memory, settings: ModulePanelSettings(processCount: 0)).rows.map(\.id).contains("memory.processes"),
                       "0 rows means the card is hidden, not an empty card")
        XCTAssertEqual(
            PanelCatalog.model(for: .cpu, settings: ModulePanelSettings(processCount: 8, rowOrder: ["cpu.uptime", "cpu.processes"])).rows.map(\.id),
            ["cpu.uptime", "cpu.processes", "cpu.cores", "cpu.load"],
            "unlisted rows keep catalog order after the explicitly ordered ones"
        )

        for (module, count) in [(.cpu, 8), (.memory, 5), (.disk, 5), (.gpu, 0), (.network, 0)] as [(PopupModule, Int)] {
            XCTAssertEqual(ModulePanelSettings.default(for: module).processCount, count)
        }
        XCTAssertEqual(ProcessFormat.default(for: .cpu), .percentPerCore)
        XCTAssertEqual([ProcessFormat.choices(for: .cpu), ProcessFormat.choices(for: .memory)], [[.percentPerCore, .percentOfMachine], [.size, .usePercent, .sizeAndPercent]])
        var chosen = ModulePanelSettings.default(for: .memory)
        XCTAssertTrue(chosen.processFormat == nil && chosen.processFormat(for: .memory) == .size && chosen.processFormat(for: .cpu) == .percentPerCore)
        chosen.processFormat = .sizeAndPercent
        XCTAssertEqual(chosen.processFormat(for: .memory), .sizeAndPercent)
        let savedMachine = try M.decode(ModulePanelSettings.self, #"{"processCount":8,"processFormat":"percentOfMachine"}"#)
        XCTAssertTrue(savedMachine.processFormat == .percentOfMachine && savedMachine.processFormat(for: .cpu) == .percentOfMachine)

        let windows: [(HistoryWindow, TimeInterval)] = [(.minute, 60), (.fiveMinutes, 300), (.hour, 3_600), (.day, 86_400), (.week, 7 * 86_400)]
        for (window, seconds) in windows { XCTAssertEqual(window.seconds, seconds) }
        XCTAssertEqual(HistoryWindow.allCases, windows.map(\.0), "the picker keeps the canonical window order")
    }

    func testModulePanelSettingsCodingClampingAndValidation() throws {
        let older = try M.decode(ModulePanelSettings.self, #"{"processCount":20,"hiddenRows":["cpu.load"]}"#)
        XCTAssertTrue(older.processCount == 20 && older.historyWindow == .hour)
        let nulled = try M.decode(ModulePanelSettings.self, #"{"processCount":null,"showPurgeable":null}"#)
        XCTAssertTrue(nulled.processCount == 8 && nulled.showPurgeable)
        XCTAssertThrowsError(try M.decode(ModulePanelSettings.self, #"{"processCount":"eight"}"#)) { error in
            guard case DecodingError.typeMismatch = error else { return XCTFail("expected a type mismatch, got \(error)") }
        }
        for style in MirroredGraphStyle.allCases {
            let decoded = try M.decode(ModulePanelSettings.self, #"{"processCount":0,"networkGraph":"\#(style.rawValue)","diskActivityGraph":"\#(style.rawValue)"}"#)
            let roundTripped = try M.roundTrip(decoded)
            XCTAssertEqual([decoded.networkGraph, decoded.diskActivityGraph, roundTripped.networkGraph, roundTripped.diskActivityGraph], [style, style, style, style])
        }
        for (input, expected) in [(-10, 0), (-5, 0), (0, 0), (12, 12), (20, 20), (500, 20), (999, 20)] {
            XCTAssertEqual([ModulePanelSettings(processCount: input).processCount, try M.decode(ModulePanelSettings.self, #"{"processCount":\#(input)}"#).processCount], [expected, expected])
        }
    }

    func testCatalogFilterSplicingPreservesHiddenAndInactiveSlots() {
        let cases: [(visible: [String], existing: [String], all: [String], expected: [String])] = [
            (["en1", "en0"], ["en9", "en0", "en8", "en1"], [], ["en9", "en1", "en8", "en0"]),
            (["c", "a", "new"], ["a", "hidden"], ["a", "b", "c"], ["c", "hidden", "b", "a", "new"]),
            (["b", "b", "a"], ["a", "a", "hidden", "b"], [], ["b", "hidden", "a"]),
            ([], ["a", "b"], ["b", "c"], ["a", "b", "c"]),
        ]
        for c in cases {
            XCTAssertEqual(CatalogFilter.splicing(visibleOrder: c.visible, into: c.existing, allIDs: c.all), c.expected)
        }
    }

    func testSensorNameTableIntegrityDomainsAndCatalogLookup() throws {
        for (model, entries) in SensorNameTable.tables {
            XCTAssertFalse(entries.isEmpty, "\(model) has no sensors")
            XCTAssertEqual(Set(entries.map(\.key)).count, entries.count, "\(model) repeats a key")
            XCTAssertEqual(Set(entries.map(\.name)).count, entries.count, "\(model) repeats a name")
            for entry in entries {
                XCTAssertEqual(entry.key.count, 4, "\(entry.key) is not an SMC key")
                XCTAssertTrue(entry.key.hasPrefix("T"), "\(entry.key) is not a temperature key")
                XCTAssertFalse(entry.name.isEmpty)
            }
        }
        XCTAssertNil(SensorNameTable.entries(forModel: nil))
        XCTAssertNil(SensorNameTable.entries(forModel: "Mac0,1"))

        let domains: [(String, SensorNameTable.Domain)] = [
            ("CPU Efficiency Core 1", .efficiency), ("E-core 2", .efficiency), ("ecore 3", .efficiency),
            ("CPU Performance Core 1", .performance), ("P-core 6", .performance), ("pcore 7", .performance),
            ("Graphics 1", .graphics), ("GPU 2", .graphics), ("Memory", .system),
        ]
        for (name, expected) in domains { XCTAssertEqual(SensorNameTable.Domain.of(sensorName: name), expected) }

        let entries = try XCTUnwrap(SensorNameTable.entries(forModel: "Mac16,11"))
        XCTAssertEqual(entries.first?.name, "Airflow")
        XCTAssertTrue(entries.contains { $0.name == "Memory" })
        XCTAssertTrue(entries.contains { $0.name == "Wi-Fi" })

        let knownTemp = try XCTUnwrap(PanelCatalog.rows(for: .sensors, sensorModel: "Mac16,11").first { $0.id == "sensors.temperature" })
        if case .readouts(let lines) = knownTemp.content { XCTAssertEqual(lines.count, entries.count) }
        else { XCTFail("expected named readouts for a known sensor model") }
        let unknownTemp = try XCTUnwrap(PanelCatalog.rows(for: .sensors, sensorModel: nil).first { $0.id == "sensors.temperature" })
        guard case .sensorReadings = unknownTemp.content else { return XCTFail("expected fallback sensorReadings when sensorModel is nil") }
    }
}

final class CatalogFilterTests: XCTestCase {
    func testOrderFilteringAndTemperaturePanelIntegration() throws {
        XCTAssertEqual(CatalogFilter.sanitized(["b", "gone", "b", "a"], known: ["a", "b", "c"]), ["b", "a", "c"])
        XCTAssertEqual(CatalogFilter.apply(["a", "b", "c"], order: [], hidden: ["b"], id: { $0 }), ["a", "c"])
        XCTAssertEqual(CatalogFilter.apply(["a", "b", "c"], order: ["c", "a"], hidden: [], id: { $0 }), ["c", "a", "b"])
        XCTAssertEqual(CatalogFilter.apply(["a", "b", "c"], order: ["b", "a"], hidden: ["b"], id: { $0 }), ["a", "c"])

        let table = try XCTUnwrap(SensorNameTable.entries(forModel: "Mac16,11"))
        XCTAssertGreaterThanOrEqual(table.count, 3)
        let hiddenKey = table[1].key, movedKey = table[2].key
        let settings = ModulePanelSettings(processCount: 0, sensorsDisplayMode: .all, hiddenSensors: [hiddenKey], sensorOrder: [movedKey])
        let row = try XCTUnwrap(PanelCatalog.model(for: .sensors, settings: settings, sensorModel: "Mac16,11").rows.first { $0.id == "sensors.temperature" })
        guard case .readouts(let lines) = row.content else { return XCTFail("the detailed temperature card is a readout list") }
        XCTAssertEqual(lines.first?.value.attributes?["sensor"], movedKey)
        XCTAssertFalse(lines.contains { $0.value.attributes?["sensor"] == hiddenKey })
        XCTAssertEqual(lines.count, table.count - 1)
    }
}

final class NetworkAddressFilterTests: XCTestCase {
    func testDefaultsIPv6FallbackAndTolerantDecoding() throws {
        let defaults = NetworkAddressFilter.default
        let noIPv6 = NetworkAddressFilter(privateIPv4: true, securedIPv6: false, temporaryIPv6: false, dynamicIPv6: false)
        for (kind, expectDefault, expectNoIPv6) in [
            (NetworkAddressKind.ipv4, true, true), (.securedIPv6, true, false),
            (.temporaryIPv6, false, false), (.dynamicIPv6, false, false), (.otherIPv6, true, false),
        ] {
            XCTAssertEqual(defaults.shows(kind), expectDefault, "default \(kind)")
            XCTAssertEqual(noIPv6.shows(kind), expectNoIPv6, "noIPv6 \(kind)")
        }

        let decoded = try ModelTestSupport.decode(NetworkAddressFilter.self, #"{"temporaryIPv6": true}"#)
        XCTAssertEqual([decoded.privateIPv4, decoded.securedIPv6, decoded.temporaryIPv6, decoded.dynamicIPv6], [true, true, true, false])
    }
}

final class VolumeUsageTests: XCTestCase {
    private func assertSlices(
        _ usage: VolumeUsage, showingPurgeable: Bool, segments: [VolumeUsage.Segment], bytes: [UInt64?],
        file: StaticString = #filePath, line: UInt = #line
    ) {
        let pieces = usage.pieces(showingPurgeable: showingPurgeable)
        XCTAssertEqual(pieces.map(\.segment), segments, file: file, line: line)
        XCTAssertEqual(pieces.map(\.bytes), bytes, file: file, line: line)
        XCTAssertEqual(pieces.map(\.fraction).reduce(0, +), 1, accuracy: 1e-9, file: file, line: line)
    }

    func testVolumeUsageSlicesMissingPurgeableZeroSizeAndSettingsRoundTrip() throws {
        let usage = try XCTUnwrap(VolumeUsage(totalBytes: 500_000_000_000, purgeableBytes: 25_000_000_000, availableBytes: 75_000_000_000))
        assertSlices(usage, showingPurgeable: true, segments: [.used, .purgeable, .free], bytes: [400_000_000_000, 25_000_000_000, 75_000_000_000])

        let unknownPurgeable = try XCTUnwrap(VolumeUsage(totalBytes: 100_000_000_000, purgeableBytes: nil, availableBytes: 40_000_000_000))
        let piece = try XCTUnwrap(unknownPurgeable.pieces(showingPurgeable: true).first { $0.segment == .purgeable })
        XCTAssertNil(piece.bytes, "no data is not zero bytes")
        XCTAssertEqual(piece.fraction, 0)
        XCTAssertNil(VolumeUsage(totalBytes: 0, purgeableBytes: 0, availableBytes: 0))

        let clamped = try XCTUnwrap(VolumeUsage(totalBytes: 500_000_000_000, purgeableBytes: 120_000_000_000, availableBytes: 450_000_000_000))
        XCTAssertEqual([clamped.usedBytes, clamped.purgeableBytes], [50_000_000_000, 50_000_000_000])
        assertSlices(clamped, showingPurgeable: true, segments: [.used, .purgeable, .free], bytes: [0, 50_000_000_000, 450_000_000_000])
        XCTAssertEqual(clamped.pieces(showingPurgeable: true).compactMap(\.bytes).reduce(0, +), clamped.totalBytes)

        XCTAssertTrue(try ModelTestSupport.decode(ModulePanelSettings.self, #"{"processCount": 5}"#).showPurgeable)
        var settings = ModulePanelSettings.default(for: .disk)
        settings.showPurgeable = false
        XCTAssertEqual(try ModelTestSupport.roundTrip(settings), settings)
    }

    func testHidingPurgeableKeepsItsBytesInUsedAndLeavesFreeAvailable() throws {
        let usage = try XCTUnwrap(VolumeUsage(totalBytes: 500_000_000_000, purgeableBytes: 25_000_000_000, availableBytes: 75_000_000_000))
        assertSlices(usage, showingPurgeable: false, segments: [.used, .free], bytes: [425_000_000_000, 75_000_000_000])
    }

    func testAStoredVolumeOrderCannotCrossItsClassGroup() {
        let classes: [String: VolumeClass] = ["/": .local, "/Volumes/docking": .local, "/Volumes/studio": .network, "/Volumes/USB": .removable]
        XCTAssertEqual(
            VolumeClass.grouped(["/Volumes/studio", "/Volumes/docking", "/", "/Volumes/USB"], classes: classes),
            ["/Volumes/docking", "/", "/Volumes/studio", "/Volumes/USB"]
        )
        XCTAssertEqual(VolumeClass.grouped(["/Volumes/unknown", "/"], classes: classes), ["/Volumes/unknown", "/"])
    }
}
