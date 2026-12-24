import XCTest
@testable import Stat3Model

final class DescriptorTests: XCTestCase {
    private typealias M = ModelTestSupport

    func testDescriptorValidationRules() throws {
        XCTAssertNoThrow(try M.descriptor())
        // A monotonic sum is stored as a rate, so its unit must be per-second; a non-monotonic sum keeps a plain unit.
        XCTAssertNoThrow(try M.descriptor(instrument: .sum, temporality: .cumulative, isMonotonic: true, unit: .bytesPerSecond, semantics: .rate))
        XCTAssertNoThrow(try M.descriptor(instrument: .sum, temporality: .cumulative, unit: .count, semantics: .count))
        XCTAssertNoThrow(try M.descriptor(instrument: .histogram, temporality: .delta, unit: .second, shape: .distribution, semantics: .duration))

        let invalid: [(Instrument, Temporality, Bool, MetricUnit, MetricShape, MetricSemantics, MetricDescriptorError)] = [
            (.sum, .cumulative, true, .bytes, .scalar, .memory, .rateRequiresPerSecondUnit),
            (.gauge, .unspecified, true, .percent, .scalar, .utilization, .onlySumsCanBeMonotonic),
            (.gauge, .cumulative, false, .percent, .scalar, .utilization, .gaugeHasNoTemporality),
            (.sum, .unspecified, false, .percent, .scalar, .utilization, .sumRequiresTemporality),
            (.histogram, .unspecified, false, .percent, .scalar, .utilization, .histogramRequiresDistribution),
            (.gauge, .unspecified, false, .percent, .distribution, .utilization, .distributionRequiresHistogram),
            (.sum, .delta, false, .percent, .distribution, .utilization, .distributionRequiresHistogram),
        ]
        for (inst, temp, mono, unit, shape, sem, expected) in invalid {
            M.assertThrows(try M.descriptor(instrument: inst, temporality: temp, isMonotonic: mono, unit: unit, shape: shape, semantics: sem), expected)
        }
        for identity in [M.identity(source: ""), M.identity(resource: ""), M.identity(name: ""), M.identity(name: "system cpu")] {
            XCTAssertFalse(identity.isValid, "\(identity) should not identify a series")
            M.assertThrows(try M.descriptor(identity: identity), MetricDescriptorError.invalidIdentity)
        }
    }

    func testDescriptorCodingAndInvalidDecode() throws {
        let original = try M.descriptor(
            instrument: .sum, temporality: .delta, isMonotonic: true,
            unit: .bytesPerSecond, shape: .multiSeries, semantics: .rate
        )
        XCTAssertEqual(try M.roundTrip(original), original)
        XCTAssertEqual(try M.jsonObject(original)["unit"] as? String, "By/s")

        let badJSON = """
        {"identity":{"source":"local","resource":"host-1","name":"system.cpu.utilization"},
         "instrument":"gauge","temporality":"cumulative","isMonotonic":false,
         "unit":"%","shape":"scalar","semantics":"utilization"}
        """
        XCTAssertThrowsError(try M.decode(MetricDescriptor.self, badJSON)) { error in
            guard case DecodingError.dataCorrupted = error else {
                return XCTFail("expected a dataCorrupted error, got \(error)")
            }
        }
    }

    func testUnitsValidationConstantsAndCoding() throws {
        for raw in ["1", "%", "By", "By/s", "Cel", "[degF]", "W", "Hz", "s", "{thread}", "{packet}/s", "m/s^2"] {
            XCTAssertEqual(try MetricUnit(raw).ucum, raw)
        }
        for raw in ["", "By / s", " By/s", "By/s ", "\u{00B0}C"] { XCTAssertThrowsError(try MetricUnit(raw), raw) }
        for raw in ["{", "}", "a{b", "a}b"] { M.assertThrows(try MetricUnit(raw), MetricUnitError.unbalancedBraces) }
        M.assertThrows(try MetricUnit("{}"), MetricUnitError.emptyAnnotation)

        let data = try JSONEncoder().encode(MetricUnit.celsius)
        XCTAssertEqual(String(decoding: data, as: UTF8.self), "\"Cel\"")
        XCTAssertEqual(try M.roundTrip(MetricUnit.celsius), .celsius)
        XCTAssertEqual(try M.roundTrip(MetricUnit.bytesPerSecond), .bytesPerSecond)
        XCTAssertThrowsError(try M.decode(MetricUnit.self, "\"By / s\""))

        let constants: [(MetricUnit, String)] = [
            (.one, "1"), (.percent, "%"), (.bytes, "By"), (.celsius, "Cel"),
            (.watt, "W"), (.hertz, "Hz"), (.count, "{count}"),
        ]
        for (unit, spelling) in constants { XCTAssertEqual(unit.ucum, spelling) }
    }

    func testIdentifiersValidationIdentityAndCoding() throws {
        for name in ["system.cpu.utilization", "system.memory.usage", "a", "a-b.c_d", "net.rx.bytes"] {
            XCTAssertTrue(MetricName(rawValue: name).isValid, name)
        }
        for name in ["", ".", "system..cpu", "system.cpu ", " system.cpu", "system/cpu", "\u{7CFB}\u{7EDF}.cpu", String(repeating: "a", count: 256)] {
            XCTAssertFalse(MetricName(rawValue: name).isValid, name)
        }

        for (raw, expected) in [("local", true), ("host-1:studio", true), ("", false), ("local host", false), ("local/host", false)] {
            XCTAssertEqual(SourceID(rawValue: raw).isValid, expected)
        }
        XCTAssertTrue(ResourceID(rawValue: "0A1B2C3D").isValid && !ResourceID(rawValue: "resource name").isValid)

        XCTAssertEqual(String(decoding: try JSONEncoder().encode(SourceID(rawValue: "local")), as: UTF8.self), "\"local\"")
        XCTAssertEqual(try M.roundTrip(SourceID(rawValue: "local")), SourceID(rawValue: "local"))
        XCTAssertEqual(String(decoding: try JSONEncoder().encode(MetricName(rawValue: "system.cpu.utilization")), as: UTF8.self), "\"system.cpu.utilization\"")

        let base = M.identity()
        XCTAssertTrue(base.isValid)
        for other in [M.identity(source: "otlp"), M.identity(resource: "host-2"), M.identity(name: "system.memory.usage")] { XCTAssertNotEqual(base, other) }
    }

    func testAttributesIdentityCanonicalJSONMutationAndCoding() throws {
        let first: MetricAttributes = ["core": "0", "state": "user"], second: MetricAttributes = ["state": "user", "core": "0"]
        XCTAssertTrue(first == second && first.hashValue == second.hashValue && first.canonicalJSON == second.canonicalJSON && second.canonicalJSON == #"{"core":"0","state":"user"}"#)

        let disk: MetricAttributes = ["kind": "ssd", "name": "disk0"], unicode: MetricAttributes = ["name": "\u{4E3B}\u{673A}"]
        XCTAssertEqual(try M.jsonObject(disk) as? [String: String], disk.values)
        for attrs in [disk, unicode] { XCTAssertEqual(try M.roundTrip(attrs), attrs) }

        let dupes: MetricAttributes = ["core": "0", "core": "1"]
        XCTAssertTrue(dupes["core"] == "1" && dupes.values.count == 1)

        var mutated: MetricAttributes = ["state": "user"]
        mutated["core"] = "0"
        XCTAssertTrue(mutated == first && mutated.hashValue == first.hashValue && mutated.canonicalJSON == first.canonicalJSON)
        (mutated["core"], mutated["state"]) = (nil, nil)
        XCTAssertTrue(mutated == .empty && mutated.hashValue == MetricAttributes.empty.hashValue && mutated.canonicalJSON == "{}")
    }

    func testCanonicalJSONMatchesJSONEncoderSortedKeysByteForByte() throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        func foundationJSON(_ values: [String: String]) throws -> String {
            String(decoding: try encoder.encode(values), as: UTF8.self)
        }

        let allControlChars = String((0x00...0x1F).compactMap { UnicodeScalar($0).map(Character.init) })
        let cases: [[String: String]] = [
            [:],
            ["cpu": "0"],
            ["mount": "/Volumes/Macintosh HD/Data", "volume": "Data"],
            ["quote": #"he said "hi" \ slash / end"#, "ctrl": allControlChars, "del": "\u{007F}"],
            ["k/with/slash": "a/b\\c\"d", "k\nnewline": "line1\r\nline2\t\u{0008}\u{000C}\u{000B}\u{001F}\u{0000}"],
            ["unicode": "\u{4E3B}\u{673A}\u{1F600}\u{2028}\u{2029}\u{00A0}", "ascii": "plain", "Z": "1", "a": "2", "_": "3", "-": "4"],
            ["": "empty-key", "a": "", "ab": "1", "a\u{0301}": "2", "b": "3", "\u{00E9}": "4", "\u{E000}": "5", "\u{FFFF}": "6", "\u{10000}": "7"],
        ]
        for values in cases {
            XCTAssertEqual(MetricAttributes(values).canonicalJSON, try foundationJSON(values), "mismatch for \(values)")
        }
        // Exhaustively verify every single ASCII byte 0x00...0x7F in both key and value positions.
        for code in 0...127 {
            let ch = String(UnicodeScalar(code)!)
            let dict = ["k\(ch)": "v\(ch)"]
            XCTAssertEqual(MetricAttributes(dict).canonicalJSON, try foundationJSON(dict), "ASCII byte 0x\(String(code, radix: 16))")
        }
    }

    func testDisplayLocalizationKeysFormatsComponentsAndCoding() throws {
        for key in ["metric.cpu.utilization.title", "metric.gpu-ane.title", "ui.settings.general", "a"] {
            XCTAssertTrue(LocalizationKey(rawValue: key).isValid, key)
        }
        for key in ["", "Metric.CPU", "metric..title", "metric.cpu title", "1metric", "metric.cpu.", ".metric"] {
            XCTAssertFalse(LocalizationKey(rawValue: key).isValid, key)
        }

        for original in [DisplayText.localized("metric.cpu.title"), .literal("Studio Mac")] {
            XCTAssertEqual(try M.roundTrip(original), original)
        }
        XCTAssertThrowsError(try M.decode(DisplayText.self, "{}"))

        let textCases: [(DisplayText, Bool)] = [
            (.literal("CPU"), true), (.literal(""), false), (.literal("   "), false),
            (.localized("metric.cpu.title"), true), (.localized(LocalizationKey(rawValue: "Metric.CPU")), false),
        ]
        for (text, valid) in textCases { XCTAssertEqual(text.isValid, valid) }

        let formatCases: [(MetricFormat, Bool)] = [
            (.number(fractionDigits: 0), true), (.percent(fractionDigits: 6), true),
            (.percent(fractionDigits: -1), false), (.ratio(fractionDigits: 7), false), (.bytes, true),
        ]
        for (format, valid) in formatCases { XCTAssertEqual(format.isValid, valid) }

        let userComp = MetricComponent(key: "user", title: .localized("metric.cpu.user"), role: .primary)
        let sysComp = MetricComponent(key: "system", title: .localized("metric.cpu.system"), role: .secondary)
        let dupComp = MetricComponent(key: "user", title: .localized("metric.cpu.system"), role: .secondary)
        XCTAssertTrue(MetricDisplay(
            title: .localized("metric.cpu.title"), shortTitle: .literal("CPU"), groupTitle: .localized("metric.group.cpu"),
            format: .percent(fractionDigits: 0), role: .primary, components: [userComp, sysComp]
        ).isValid)
        XCTAssertFalse(MetricDisplay(
            title: .localized("metric.cpu.title"), format: .percent(fractionDigits: 0), role: .primary, components: [userComp, dupComp]
        ).isValid)
        let roundTripDisplay = MetricDisplay(
            title: .localized("metric.cpu.title"), shortTitle: .literal("CPU"),
            format: .percent(fractionDigits: 1), role: .secondary, components: [userComp]
        )
        XCTAssertEqual(try M.roundTrip(roundTripDisplay), roundTripDisplay)
    }

    func testBuiltinMetricsDefinitionsAndLocalizationKeys() throws {
        let names = BuiltinMetrics.all.map(\.name)
        XCTAssertEqual(Set(names).count, names.count)

        for metric in BuiltinMetrics.all {
            XCTAssertTrue(metric.display.isValid, metric.name.rawValue)
            XCTAssertTrue(metric.template.name.isValid, metric.name.rawValue)
            XCTAssertNotNil(BuiltinMetrics.display(for: metric.name))
            XCTAssertNotNil(BuiltinMetrics.template(for: metric.name))

            let descriptor = try metric.descriptor(source: "local", resource: "host-1")
            XCTAssertEqual(descriptor.identity.name, metric.name)
            XCTAssertEqual(descriptor.instrument, .gauge)

            guard case .localized(let titleKey) = metric.display.title else {
                return XCTFail("built-in \(metric.name.rawValue) needs a localization key")
            }
            XCTAssertTrue(titleKey.isValid, titleKey.rawValue)
            if case .localized(let groupKey)? = metric.display.groupTitle { XCTAssertTrue(groupKey.isValid, groupKey.rawValue) }
            for component in metric.display.components {
                guard case .localized(let key) = component.title else {
                    return XCTFail("component \(component.key) needs a localization key")
                }
                XCTAssertTrue(key.isValid, key.rawValue)
            }
        }

        for (metric, keys) in [
            (BuiltinMetrics.diskIO, ["read", "write"]),
            (BuiltinMetrics.networkIO, ["receive", "transmit"]),
            (BuiltinMetrics.powerComponents, ["cpu", "gpu", "ane", "memory"]),
        ] { XCTAssertEqual(metric.display.components.map(\.key), keys) }
        XCTAssertEqual([BuiltinMetrics.temperature.template.shape, BuiltinMetrics.fanSpeed.template.shape], [.multiSeries, .multiSeries])
    }

    func testStableHashFNV1a64VectorsIncrementalAndCustomSeed() {
        // Official IETF / Fowler-Noll-Vo 64-bit FNV-1a reference vectors.
        for (input, expected) in [("", UInt64(0xcbf2_9ce4_8422_2325)), ("a", 0xaf63_dc4c_8601_ec8c), ("foobar", 0x8594_4171_f739_67e8)] {
            XCTAssertEqual(StableHash.fnv1a64(input), expected)
        }
        XCTAssertEqual(StableHash.fnv1a64(Array("foobar".utf8)), 0x8594_4171_f739_67e8)

        var incremental = StableHash.fnv1a64OffsetBasis
        StableHash.update(&incremental, text: "foo")
        StableHash.update(&incremental, bytes: Array("bar".utf8))
        XCTAssertEqual(incremental, StableHash.fnv1a64("foobar"))

        let customSeed: UInt64 = 0x8422_2325_cbf2_9ce4
        let salted = StableHash.fnv1a64("cpu.card".utf8.map { $0 &+ 0x5a }, seed: customSeed)
        XCTAssertNotEqual(salted, StableHash.fnv1a64("cpu.card"))
        XCTAssertEqual(salted, "cpu.card".utf8.reduce(customSeed) { ($0 ^ UInt64($1 &+ 0x5a)) &* StableHash.fnv1a64Prime })
    }

    func testProcessSampleTieBreakingIsDeterministicAcrossInputOrders() {
        let ps = [Int32(10), 20, 30].map { ProcessSample(pid: $0, name: "worker", cpuFraction: 0, memoryBytes: 512, diskReadBytesPerSecond: 0, diskWrittenBytesPerSecond: 0) }
        for order in [[ps[2], ps[0], ps[1]], [ps[1], ps[2], ps[0]], ps] {
            for sort in ProcessSample.Sort.allCases { XCTAssertEqual(ProcessSample.top(order, by: sort, count: 3).map(\.pid), [10, 20, 30]) }
            for diskOrder in ProcessSample.DiskProcessSort.allCases { XCTAssertEqual(ProcessSample.topDisk(order, order: diskOrder, count: 3).map(\.pid), [10, 20, 30]) }
            XCTAssertEqual(ProcessSample.combined(order).map(\.pid), [10])
        }
    }
}
