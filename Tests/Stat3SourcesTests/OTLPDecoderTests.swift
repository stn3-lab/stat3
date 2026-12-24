import Foundation
import XCTest
@testable import Stat3Sources
import Stat3Model

final class OTLPDecoderTests: XCTestCase {
    private typealias T = OTLPTestSupport

    private func decodeMetrics(_ metrics: [String], resource: String = "{}") throws -> SourceBatch {
        try OTLPMetricsDecoder.decode(T.jsonMetricsData(metrics, resource: resource))
    }
    private func decodeOutcome(_ metrics: [String], resource: String = "{}", now: Date = T.fixedNow) throws -> OTLPDecodeOutcome {
        try OTLPMetricsDecoder.decodeOutcome(T.jsonMetricsData(metrics, resource: resource), now: now)
    }

    func testGaugeBecomesASampleAndACumulativeSumKeepsItsTotal() throws {
        let batch = try OTLPMetricsDecoder.decode(T.jsonFixtureData), second = try OTLPMetricsDecoder.decode(T.jsonFixtureData)
        XCTAssertEqual([batch.descriptors.count, batch.samples.count], [3, 3])
        XCTAssertTrue(batch.unavailable.isEmpty)
        XCTAssertFalse(batch.samples.contains { $0.series.metric.name.rawValue == "bad name!" })

        let firstResource = try XCTUnwrap(batch.samples.first?.series.metric.resource)
        XCTAssertEqual(firstResource, try XCTUnwrap(second.samples.first?.series.metric.resource))
        XCTAssertTrue(firstResource.rawValue.hasPrefix("otlp-"))
        try T.assertCoreFixtureSamples(in: batch)
    }

    func testADeltaSumIsDividedByItsOwnInterval() throws {
        let batch = try decodeMetrics([
            T.jsonSum("custom.network.bytes", unit: "By", monotonic: true, temporality: "1", points: [T.jsonPoint(start: T.ts(0), time: T.ts(2), int: "10")]),
        ])
        let desc = try XCTUnwrap(batch.descriptors.first)
        XCTAssertEqual(desc.temporality, .delta)
        XCTAssertEqual(desc.unit.ucum, "By/s")
        XCTAssertEqual(try XCTUnwrap(batch.samples.first).value, .scalar(5))
    }

    func testADeltaSumWithoutItsIntervalProducesNoRate() throws {
        let batch = try decodeMetrics([
            T.jsonSum("custom.network.bytes", unit: "By", monotonic: true, temporality: #""AGGREGATION_TEMPORALITY_DELTA""#, points: [T.jsonPoint(time: T.ts(2), int: "10")]),
            T.jsonSum("custom.zero.start", unit: "By", monotonic: true, temporality: "1", points: [T.jsonPoint(start: "0", time: T.ts(2), int: "10")]),
            T.jsonSum("custom.inverted.interval", unit: "By", monotonic: true, temporality: "1", points: [T.jsonPoint(start: T.ts(2), time: T.ts(2), int: "10")]),
        ])
        XCTAssertTrue(batch.samples.isEmpty, "delta sums without a positive interval must not invent rates")
        for metricName in ["custom.network.bytes", "custom.zero.start", "custom.inverted.interval"] {
            T.assertSourceError(batch.unavailable[T.otlpID(metricName)], containing: "interval")
        }
    }

    func testNonMonotonicDeltaSumIsReportedUnsupportedRatherThanStoredAsGauge() throws {
        let batch = try decodeMetrics([
            T.jsonSum("custom.queue.delta", unit: "{item}", monotonic: false, temporality: "1", points: [T.jsonPoint(start: T.ts(0), time: T.ts(2), int: "-3")]),
            T.jsonSum("custom.queue.cumulative", unit: "{item}", monotonic: false, temporality: "2", points: [T.jsonPoint(time: T.ts(2), int: "12")]),
        ])
        let deltaID = T.otlpID("custom.queue.delta")
        XCTAssertEqual(batch.unavailable[deltaID], .unsupported)
        XCTAssertFalse(batch.descriptors.contains { $0.identity == deltaID })
        XCTAssertEqual(batch.samples.count, 1)
        XCTAssertEqual(batch.samples.first?.series.metric.name.rawValue, "custom.queue.cumulative")
        XCTAssertEqual(batch.samples.first?.value, .scalar(12))
    }

    func testANonMonotonicSumIsStoredAsReported() throws {
        let batch = try decodeMetrics([
            T.jsonSum("custom.queue.length", unit: "{item}", monotonic: false, temporality: "2", points: [T.jsonPoint(int: "12")]),
        ])
        let desc = try XCTUnwrap(batch.descriptors.first)
        XCTAssertFalse(desc.storesRate)
        XCTAssertEqual(desc.unit.ucum, "{item}", "a level is not a rate")
        XCTAssertEqual(batch.samples.first?.value, .scalar(12))
    }

    func testASumWithoutTemporalityIsReportedRatherThanGuessed() throws {
        let batch = try decodeMetrics([T.jsonSum("custom.counter", monotonic: true, temporality: nil, points: [T.jsonPoint(int: "3")])])
        XCTAssertTrue(batch.samples.isEmpty)
        XCTAssertTrue(batch.descriptors.isEmpty)
        T.assertSourceError(batch.unavailable.values.first, containing: "temporality")
    }

    func testDeltaSumPreservesSubMicrosecondUInt64NanoPrecision() throws {
        let batch = try decodeMetrics([
            T.jsonSum("custom.fast.events", monotonic: true, temporality: "1", points: [T.jsonPoint(start: T.ts(0), time: String(T.baseTimeNanos + 100), int: "5")]),
        ])
        T.assertScalar(batch.samples.first?.value, equals: 50_000_000)
    }

    func testInt64AttributesFormatAsIntegersWithoutTrailingDecimal() throws {
        let batch = try decodeMetrics([
            T.jsonGauge("custom.worker.load", points: [
                T.jsonPoint(int: "10", attrs: [
                    T.jsonAttr("worker.id", int: "42"), #"{"key":"slot","value":{"intValue":7}}"#, T.jsonAttr("offset", int: "-9007199254740993"),
                ]),
            ]),
        ])
        let first = try XCTUnwrap(batch.samples.first)
        for (key, expected) in [("worker.id", "42"), ("slot", "7"), ("offset", "-9007199254740993")] {
            XCTAssertEqual(first.series.attributes[key], expected)
        }
    }

    func testInvalidUnitAndUnsupportedShapesSurfaceInUnavailable() throws {
        let batch = try decodeMetrics([
            T.jsonGauge("custom.bad.unit", unit: "bad unit", points: [T.jsonPoint(double: "1")]),
            T.jsonUnsupported("custom.latency", kind: "histogram", points: [T.jsonHistPoint(count: "4", sum: 20)]),
            T.jsonUnsupported("custom.exp.hist", kind: "exponentialHistogram"),
            T.jsonUnsupported("custom.summary", kind: "summary"),
        ])
        XCTAssertTrue(batch.descriptors.isEmpty)
        XCTAssertTrue(batch.samples.isEmpty)
        T.assertSourceError(batch.unavailable[T.otlpID("custom.bad.unit")])
        for name in ["custom.latency", "custom.exp.hist", "custom.summary"] {
            XCTAssertEqual(batch.unavailable[T.otlpID(name)], .unsupported)
        }
    }

    func testMergingAttributedThenUnattributedMetricPreservesMultiSeriesShape() throws {
        let p0 = T.jsonPoint(double: "0.25", attrs: [T.jsonAttr("cpu", string: "0")])
        let p1 = T.jsonPoint(double: "0.50", attrs: [T.jsonAttr("cpu", string: "1")])
        for points in [[p0], [p0, p1]] {
            XCTAssertEqual(try decodeMetrics([T.jsonGauge("system.cpu.utilization", points: points)]).descriptors.first?.shape, .multiSeries)
        }
        let json = T.jsonRequest(scopes: [
            [T.jsonGauge("custom.merged", points: [T.jsonPoint(time: T.ts(0), double: "1.0", attrs: [T.jsonAttr("host", string: "a")])])],
            [T.jsonGauge("custom.merged", points: [T.jsonPoint(time: T.ts(1), double: "2.0")])],
        ])
        let pb = ProtobufTestWriter.request { sm in
            sm.gaugeMetric("custom.merged") { $0.dataPoint(double: 1.0, attrs: [("host", "a")]) }
            sm.gaugeMetric("custom.merged") { $0.dataPoint(time: T.tsNanos(1), double: 2.0) }
        }
        for batch in [try OTLPMetricsDecoder.decode(Data(json.utf8)), try OTLPMetricsDecoder.decodeProtobufOutcome(pb).batch] {
            XCTAssertEqual(batch.samples.count, 2)
            XCTAssertEqual(try T.descriptor("custom.merged", in: batch).shape, .multiSeries)
        }
    }

    func testResourceIDPrefersCanonicalAttributesAndIgnoresEphemeralPID() throws {
        let metric = [T.jsonGauge("custom.requests", points: [T.jsonPoint(double: "1")])]
        func resID(_ resource: String) throws -> ResourceID { try XCTUnwrap(try decodeMetrics(metric, resource: resource).samples.first?.series.metric.resource) }
        func pidResource(_ pid: String) -> String {
            T.jsonResource([T.jsonAttr("service.name", string: "inference-api"), T.jsonAttr("host.name", string: "mac-studio"), T.jsonAttr("process.pid", int: pid)])
        }
        let id1 = try resID(pidResource("1001")), id2 = try resID(pidResource("9999"))
        let fallbackID = try resID(T.jsonResource([T.jsonAttr("custom.env", string: "staging")]))
        XCTAssertEqual(id1, ResourceID(rawValue: "otlp-inference-api:mac-studio"))
        XCTAssertEqual(id1, id2)
        XCTAssertTrue(id1.isValid && fallbackID.isValid && fallbackID.rawValue.hasPrefix("otlp-"))
    }

    func testResourceIDDisambiguatesCanonicalSlotsAndNonASCIIServiceNames() throws {
        func id(_ attrs: [String: String]) -> ResourceID { OTLPMetricsDecoder.resourceID(for: MetricAttributes(attrs)) }
        let slotIDs = [
            id(["service.name": "a", "host.name": "b"]), id(["service.name": "a", "service.instance.id": "b"]),
            id(["host.name": "a", "service.instance.id": "b"]), id(["service.name": "a:b"]), id(["service.name": "a-b"]),
        ]
        XCTAssertEqual(slotIDs[0], ResourceID(rawValue: "otlp-a:b"))
        XCTAssertEqual(Set(slotIDs).count, slotIDs.count)
        XCTAssertTrue(slotIDs.allSatisfy { $0.isValid && $0.rawValue.hasPrefix("otlp-") })

        let singleSlotIDs = [id(["service.name": "x"]), id(["host.name": "x"]), id(["service.instance.id": "x"])]
        XCTAssertEqual(Set(singleSlotIDs).count, 3)
        XCTAssertTrue(singleSlotIDs.allSatisfy(\.isValid))

        for (nameA, nameB, host) in [("\u{6A21}\u{578B}\u{7532}", "\u{6A21}\u{578B}\u{4E59}", "mac-studio" as String?),
                                     ("\u{65E5}\u{672C}\u{8A9E}", "\u{4E2D}\u{6587}", nil)] {
            func attrs(_ name: String, _ pid: String) -> [String: String] {
                var dict = ["service.name": name, "process.pid": pid]
                if let host { dict["host.name"] = host }
                return dict
            }
            let a1 = id(attrs(nameA, "101")), a2 = id(attrs(nameA, "202")), b = id(attrs(nameB, "101"))
            XCTAssertEqual(a1, a2)
            XCTAssertNotEqual(a1, b)
            XCTAssertTrue([a1, b].allSatisfy { $0.isValid && $0.rawValue.hasPrefix("otlp-") })
        }
    }

    func testNoRecordedValueFlagsSkipDatapointWithoutFabricatingZero() throws {
        let batch = try decodeMetrics([
            T.jsonGauge("custom.gauge", points: [
                T.jsonPoint(double: "0.0", flags: 1, attrs: [T.jsonAttr("slot", string: "stale")]),
                T.jsonPoint(int: "0", flags: 3, attrs: [T.jsonAttr("slot", string: "stale-masked")]),
                T.jsonPoint(time: T.ts(1), double: "4.5", flags: 0, attrs: [T.jsonAttr("slot", string: "live")]),
            ]),
            T.jsonSum("custom.delta", monotonic: true, temporality: "1", points: [
                T.jsonPoint(start: T.ts(0), time: T.ts(2), int: "0", flags: 1),
            ]),
        ])
        XCTAssertEqual(batch.samples.count, 1)
        let first = try XCTUnwrap(batch.samples.first)
        XCTAssertEqual(first.series.metric.name.rawValue, "custom.gauge")
        XCTAssertEqual(first.series.attributes["slot"], "live")
        XCTAssertEqual(first.value, .scalar(4.5))
    }

    func testLenientJSONNonConformingFloatsAndLaterValidScopeClearingUnavailable() throws {
        let json = T.jsonRequest(scopes: [
            [
                #"{"unit":"1","gauge":{"dataPoints":[{"timeUnixNano":"1700000000000000000","asDouble":1}]}}"#,
                T.jsonUnsupported("custom.recovering", kind: "histogram"),
                T.jsonGauge("custom.floats", points: [
                    T.jsonPoint(double: #""NaN""#, attrs: [#"{"key":"bad.val"}"#, T.jsonAttr("k", string: "nan")]),
                    T.jsonPoint(double: #""Infinity""#, attrs: [T.jsonAttr("k", string: "inf")]),
                    T.jsonPoint(double: #""-Infinity""#, attrs: [T.jsonAttr("k", string: "ninf")]),
                    T.jsonPoint(time: T.ts(1), double: "2.5", attrs: [#"{"key":"omitted.val"}"#, T.jsonAttr("k", string: "ok")]),
                ]),
            ],
            [
                T.jsonGauge("custom.recovering", unit: "ms", points: [T.jsonPoint(time: T.ts(2), double: "12.0")]),
            ],
        ])
        let batch = try OTLPMetricsDecoder.decode(Data(json.utf8))
        XCTAssertTrue(batch.unavailable.isEmpty, "later valid descriptor must clear stale unavailable entry")
        XCTAssertEqual(batch.samples.count, 2)

        let floatSample = try T.sample("custom.floats", in: batch)
        XCTAssertEqual(floatSample.value, .scalar(2.5))
        XCTAssertEqual(floatSample.series.attributes["k"], "ok")
        XCTAssertNil(floatSample.series.attributes["omitted.val"])
        XCTAssertEqual(try T.sample("custom.recovering", in: batch).value, .scalar(12.0))
    }

    func testDecodeOutcomeCountsRejectedDataPointsAndExcludesNoRecordedValue() throws {
        let clean = try decodeOutcome([
            T.jsonGauge("custom.ok", points: [
                T.jsonPoint(double: "3.5"), T.jsonPoint(time: T.ts(1), double: "0.0", flags: 1), T.jsonPoint(time: T.ts(2), int: "0", flags: 3),
            ]),
            T.jsonSum("custom.delta.stale", monotonic: true, temporality: "1", points: [T.jsonPoint(time: T.ts(2), int: "0", flags: 1)]),
        ])
        try T.assertOutcome(clean, samples: 1, rejected: 0)

        let mixed = try decodeOutcome([
            T.jsonGauge("bad name!", points: [T.jsonPoint(double: "1")]),
            T.jsonGauge("custom.bad.unit", unit: "bad unit", points: [T.jsonPoint(double: "1")]),
            T.jsonSum("custom.no.temp", monotonic: true, temporality: nil, points: [T.jsonPoint(int: "1")]),
            T.jsonSum("custom.nonmono.delta", monotonic: false, temporality: "1", points: [T.jsonPoint(start: T.ts(0), time: T.ts(2), int: "2")]),
            T.jsonSum("custom.mono.delta", monotonic: true, temporality: "1", points: [
                T.jsonPoint(time: T.ts(2), int: "5"), T.jsonPoint(start: T.ts(2), time: T.ts(2), int: "5"),
                T.jsonPoint(start: T.ts(0), time: T.ts(2), int: "-1"), T.jsonPoint(start: T.ts(0), time: T.ts(2), int: "0", flags: 1),
            ]),
            T.jsonUnsupported("custom.hist", kind: "histogram", points: [T.jsonHistPoint(count: "4", sum: 20), T.jsonHistPoint(time: T.ts(1), count: "2", sum: 10)]),
            T.jsonUnsupported("custom.exp.hist", kind: "exponentialHistogram", points: [T.jsonHistPoint(count: "1")]),
            T.jsonUnsupported("custom.summary", kind: "summary", points: [T.jsonHistPoint(count: "1")]),
            T.jsonGauge("custom.gauge", points: [
                T.jsonPoint(double: #""NaN""#), T.jsonPoint(double: #""Infinity""#), T.jsonPoint(double: #""-Infinity""#),
                T.jsonPoint(time: nil, double: "4.0"), T.jsonPoint(), T.jsonPoint(double: "0.0", flags: 1), T.jsonPoint(time: T.ts(1), double: "9.25"),
            ]),
        ])
        try T.assertOutcome(mixed, samples: 1, rejected: 16, errorContaining: ["16"])
        XCTAssertEqual(mixed.batch.samples.first?.value, .scalar(9.25))
    }

    func testDuplicateIdentityValidThenInvalidPreservesValidDataAndCountsRejections() throws {
        let json = T.jsonRequest(scopes: [
            [
                T.jsonGauge("custom.dup.unit", points: [T.jsonPoint(double: "4.5")]),
                T.jsonGauge("custom.dup.temp", points: [T.jsonPoint(double: "8.0")]),
                T.jsonGauge("custom.dup.nonmono", points: [T.jsonPoint(double: "2.0")]),
                T.jsonGauge("custom.dup.inst", points: [T.jsonPoint(double: "11.0")]),
                T.jsonGauge("custom.dup.stale", points: [T.jsonPoint(double: "0.0", flags: 1)]),
            ],
            [
                T.jsonGauge("custom.dup.unit", unit: "bad unit", points: [T.jsonPoint(time: T.ts(1), double: "1.0"), T.jsonPoint(time: T.ts(2), double: "2.0")]),
                T.jsonSum("custom.dup.temp", monotonic: true, temporality: nil, points: [T.jsonPoint(time: T.ts(1), int: "1")]),
                T.jsonSum("custom.dup.nonmono", monotonic: false, temporality: "1", points: [T.jsonPoint(start: T.ts(0), time: T.ts(1), int: "3")]),
                T.jsonUnsupported("custom.dup.inst", kind: "histogram", points: [T.jsonHistPoint(time: T.ts(1), count: "2", sum: 4), T.jsonHistPoint(time: T.ts(2), count: "1", sum: 2)]),
                T.jsonUnsupported("custom.dup.stale", kind: "histogram", points: [T.jsonHistPoint(time: T.ts(1), count: "1", sum: 1)]),
            ],
        ])
        let outcome = try OTLPMetricsDecoder.decodeOutcome(Data(json.utf8))
        try T.assertOutcome(outcome, samples: 4, rejected: 7, unavailableEmpty: true, errorContaining: ["7"])
        XCTAssertEqual(outcome.batch.descriptors.count, 5)
    }

    func testDuplicateIdentityValidThenInvalidDeltaSumPreservesFirstDescriptorAndSamples() throws {
        let json = T.jsonRequest(scopes: [
            [
                T.jsonGauge("custom.dup.delta", unit: "By", points: [T.jsonPoint(double: "42.0")]),
                T.jsonGauge("custom.dup.stale.delta", unit: "By", points: [T.jsonPoint(double: "0.0", flags: 1)]),
            ],
            [
                T.jsonSum("custom.dup.delta", unit: "1", monotonic: true, temporality: "1", points: [
                    T.jsonPoint(time: T.ts(1), int: "5"), T.jsonPoint(start: T.ts(2), time: T.ts(2), int: "5"),
                ]),
                T.jsonSum("custom.dup.stale.delta", unit: "1", monotonic: true, temporality: "1", points: [T.jsonPoint(time: T.ts(1), int: "9")]),
            ],
        ])
        let outcome = try OTLPMetricsDecoder.decodeOutcome(Data(json.utf8))
        try T.assertOutcome(outcome, samples: 1, rejected: 3, unavailableEmpty: true)

        let liveDesc = try T.descriptor("custom.dup.delta", in: outcome.batch), staleDesc = try T.descriptor("custom.dup.stale.delta", in: outcome.batch)
        XCTAssertTrue(liveDesc.instrument == .gauge && liveDesc.temporality == .unspecified && !liveDesc.isMonotonic && liveDesc.unit == .bytes)
        XCTAssertTrue(staleDesc.instrument == .gauge && staleDesc.unit == .bytes
                      && outcome.batch.samples.first?.series.metric.name.rawValue == "custom.dup.delta"
                      && outcome.batch.samples.first?.value == .scalar(42.0))
    }

    func testTimestampBoundsRejectEpochAndFarFutureWhilePreservingValidWindow() throws {
        let withinFutureSkew = UInt64(T.fixedNow.timeIntervalSince1970 + 3_600) * 1_000_000_000
        let outcome = try decodeOutcome([
            T.jsonGauge("custom.ts", points: [
                T.jsonPoint(time: "1", double: "1"), T.jsonPoint(time: "1000000000", double: "2"),
                T.jsonPoint(time: "946684799999999999", double: "3"), T.jsonPoint(time: String(UInt64.max), double: "4"),
                T.jsonPoint(time: String(T.beyondFutureSkewNanos), double: "5"), T.jsonPoint(time: "1", double: "0", flags: 1),
                T.jsonPoint(time: "946684800000000000", double: "10"), T.jsonPoint(time: T.ts(0), double: "20"),
                T.jsonPoint(time: String(withinFutureSkew), double: "30"),
            ]),
        ])
        XCTAssertEqual(outcome.batch.samples.map(\.value), [.scalar(10), .scalar(20), .scalar(30)])
        try T.assertOutcome(outcome, samples: 3, rejected: 5, errorContaining: ["timestamp out of bounds"])
    }

    func testPerRequestDataPointAndAttributeCapsRejectExcessCleanly() throws {
        let cap = OTLPMetricsDecoder.maxDataPointsPerRequest, attrCap = OTLPMetricsDecoder.maxAttributesPerEntity
        let overPointOutcome = try decodeOutcome([
            T.jsonGauge("custom.cap.one", points: [T.jsonPoint(double: "0", flags: 1)] + T.jsonSequentialPoints(count: cap + 3)),
            T.jsonGauge("custom.cap.two", points: T.jsonSequentialPoints(count: 2, double: "2")),
        ])
        try T.assertOutcome(overPointOutcome, samples: cap, rejected: 5, errorContaining: ["limit exceeded"])
        XCTAssertEqual(overPointOutcome.batch.descriptors.count, 1)

        let attrOutcome = try decodeOutcome(
            [T.jsonGauge("custom.attrs", points: [
                T.jsonPoint(double: "7", attrs: T.jsonAttrs("k", valuePrefix: "v", count: attrCap)),
                T.jsonPoint(time: T.ts(1), double: "8", attrs: T.jsonAttrs("k", valuePrefix: "v", count: attrCap + 1)),
            ])],
            resource: T.jsonResource(T.jsonAttrs("r", valuePrefix: "rv", count: attrCap + 16))
        )
        try T.assertOutcome(attrOutcome, samples: 1, rejected: 1, errorContaining: ["too many attributes"])
        XCTAssertEqual(attrOutcome.batch.samples.first?.value, .scalar(7))
        XCTAssertEqual(attrOutcome.batch.samples.first?.series.attributes.values.count, attrCap)
        XCTAssertTrue(try XCTUnwrap(attrOutcome.batch.samples.first?.series.metric.resource.isValid))
    }

    func testDeltaSumValidatesTimestampBeforeEvaluatingInterval() throws {
        let outcome = try OTLPMetricsDecoder.decodeOutcome(T.deltaSumBadTimestampsJSON(beyondFutureSkew: T.beyondFutureSkewNanos), now: T.fixedNow)
        try T.assertOutcome(
            outcome, samples: 0, rejected: 4, unavailableEmpty: true,
            errorContaining: ["missing timestamp", "timestamp out of bounds"], errorExcluding: ["invalid delta interval"]
        )
    }

    func testNoRecordedValueAndOverflowAttributesDoNotForceMultiSeriesShape() throws {
        let cap = OTLPMetricsDecoder.maxDataPointsPerRequest
        let staleOutcome = try decodeOutcome([T.staleAttrsGaugeJSON])
        try T.assertOutcome(staleOutcome, samples: 1, rejected: 0)
        XCTAssertEqual(try T.descriptor("custom.stale.attrs", in: staleOutcome.batch).shape, .scalar)

        let overflowOutcome = try decodeOutcome([T.overflowAttrsGaugeJSON(validCount: cap)])
        try T.assertOutcome(overflowOutcome, samples: cap, rejected: 1)
        XCTAssertEqual(try T.descriptor("custom.overflow.attrs", in: overflowOutcome.batch).shape, .scalar)
    }

    func testOmittedAttributeKeyDefaultsToEmptyString() throws {
        let omittedOutcome = try OTLPMetricsDecoder.decodeOutcome(T.omittedAttributeKeyJSON)
        let explicitOutcome = try decodeOutcome(
            [T.jsonGauge("custom.empty.key", points: [T.jsonPoint(double: "3.25", attrs: [T.jsonAttr("", string: "anon")])])],
            resource: T.jsonResource([T.jsonAttr("", string: "res-anon")])
        )
        let sample = try XCTUnwrap(omittedOutcome.batch.samples.first)
        XCTAssertEqual(sample.series.attributes[""], "anon")
        XCTAssertEqual(try T.descriptor("custom.empty.key", in: omittedOutcome.batch).shape, .multiSeries)
        XCTAssertEqual(sample.series.metric.resource, explicitOutcome.batch.samples.first?.series.metric.resource)
        XCTAssertNotEqual(sample.series.metric.resource, "otlp")
    }

    func testFahrenheitAndKelvinTemperaturesNormalizeToCanonicalCelsius() throws {
        let batch = try decodeMetrics([
            T.jsonGauge("custom.die.temp_f", unit: "[degF]", points: [T.jsonPoint(double: "80.0")]),
            T.jsonGauge("custom.ambient.temp_k", unit: "K", points: [T.jsonPoint(time: T.ts(1), double: "300.15")]),
            T.jsonSum("custom.level.temp_f", unit: "[degF]", monotonic: false, temporality: "2", points: [T.jsonPoint(time: T.ts(2), int: "32")]),
            T.jsonSum("custom.delta.rate_f", unit: "[degF]", monotonic: true, temporality: "1", points: [T.jsonPoint(start: T.ts(0), time: T.ts(2), double: "10")]),
        ])

        try T.assertTemperatureDescriptors(["custom.die.temp_f", "custom.ambient.temp_k", "custom.level.temp_f"], in: batch)
        for (name, expected) in [("custom.die.temp_f", (80.0 - 32.0) * 5.0 / 9.0), ("custom.ambient.temp_k", 27.0), ("custom.level.temp_f", 0.0), ("custom.delta.rate_f", 5.0)] {
            T.assertScalar(try T.sample(name, in: batch).value, equals: expected)
        }
        let rateDesc = try T.descriptor("custom.delta.rate_f", in: batch)
        XCTAssertTrue(rateDesc.unit.ucum == "[degF]/s" && rateDesc.semantics == .rate)
    }

    func testAttributeByteCapsRejectOversizedPointAndResourceAttributesCleanly() throws {
        let pointOutcome = try decodeOutcome([T.AttributeByteCapCases.jsonGauge("custom.attr.bytes")])
        try T.assertOutcome(pointOutcome, samples: 3, rejected: 4, errorContaining: ["attribute size limit exceeded"])
        XCTAssertEqual(pointOutcome.batch.samples.map(\.value), [.scalar(1), .scalar(2), .scalar(3)])

        for (name, attrs, expectedResource) in [
            ("custom.res.capped", [T.jsonAttr("pad", string: T.AttributeByteCapCases.overVal), T.jsonAttr("service.name", string: "good-svc")], ResourceID(rawValue: "otlp-good-svc")),
            ("custom.res.only.over", [T.jsonAttr("service.name", string: T.AttributeByteCapCases.overVal)], ResourceID("otlp")),
        ] {
            let outcome = try decodeOutcome([T.jsonGauge(name, points: [T.jsonPoint(time: T.ts(0), double: "9")])], resource: T.jsonResource(attrs))
            try T.assertOutcome(outcome, samples: 1, rejected: 0)
            XCTAssertEqual(outcome.batch.samples.first?.series.metric.resource, expectedResource)
        }
    }
}
