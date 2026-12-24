import Foundation
import XCTest
@testable import Stat3Sources
import Stat3Model

final class OTLPProtobufTests: XCTestCase {
    private typealias T = OTLPTestSupport

    private func decode(_ data: Data, now: Date = T.fixedNow) throws -> OTLPDecodeOutcome {
        try OTLPMetricsDecoder.decodeProtobufOutcome(data, now: now)
    }

    @discardableResult
    private func assertParity(
        pb: Data, json: Data, now: Date = T.fixedNow, samples: Int, rejected: Int,
        unavailableEmpty: Bool = false, errorContaining: [String] = [], errorExcluding: [String] = [],
        file: StaticString = #filePath, line: UInt = #line
    ) throws -> (pb: OTLPDecodeOutcome, json: OTLPDecodeOutcome) {
        let pbOutcome = try decode(pb, now: now), jsonOutcome = try OTLPMetricsDecoder.decodeOutcome(json, now: now)
        try T.assertOutcome(pbOutcome, samples: samples, rejected: rejected, unavailableEmpty: unavailableEmpty, errorContaining: errorContaining, errorExcluding: errorExcluding, file: file, line: line)
        try T.assertOutcome(jsonOutcome, samples: samples, rejected: rejected, unavailableEmpty: unavailableEmpty, file: file, line: line)
        XCTAssertEqual(pbOutcome.errorMessage, jsonOutcome.errorMessage, file: file, line: line)
        return (pbOutcome, jsonOutcome)
    }

    private func assertDecodeError(
        _ data: Data, maxDepth: Int = 32, equals expected: OTLPProtobufError,
        file: StaticString = #filePath, line: UInt = #line
    ) {
        XCTAssertThrowsError(try OTLPProtobufDecoder.decodeOutcome(data, maxDepth: maxDepth), file: file, line: line) {
            XCTAssertEqual($0 as? OTLPProtobufError, expected, file: file, line: line)
        }
    }

    func testGaugeAndSumsDecodeIdenticallyToJSONSemantics() throws {
        let batch = try decode(T.protobufFixturePayload()).batch
        XCTAssertEqual([batch.descriptors.count, batch.samples.count, batch.unavailable.count], [5, 5, 1])

        let expectedResource = ResourceID(rawValue: "otlp-pb-service:mac-studio")
        try T.assertCoreFixtureSamples(in: batch, expectedResource: expectedResource)

        let deltaDesc = try T.descriptor("custom.fast.events", in: batch)
        XCTAssertEqual([deltaDesc.temporality.rawValue, deltaDesc.unit.ucum], [Temporality.delta.rawValue, "1/s"])
        T.assertScalar(try T.sample("custom.fast.events", in: batch).value, equals: 50_000_000)

        let queueDesc = try T.descriptor("custom.queue.length", in: batch)
        XCTAssertFalse(queueDesc.isMonotonic || queueDesc.storesRate)
        XCTAssertEqual(queueDesc.unit.ucum, "{item}")
        XCTAssertEqual(try T.sample("custom.queue.length", in: batch).value, .scalar(-4))
        T.assertSourceError(batch.unavailable[T.otlpID("custom.no.temp", resource: expectedResource)], containing: "temporality")
    }

    func testUnknownFieldsAndScalarAttributeTypesDecodeAccurately() throws {
        var writer = ProtobufTestWriter()
        writer.varint(99, 123_456)
        writer.fixed64(100, 0xDEAD_BEEF_CAFE_BABE)
        writer.bytes(101, Data([0x01, 0x02, 0x03]))
        writer.fixed32(102, 0x1234_5678)
        writer.message(1) { rm in
            rm.string(3, "https://opentelemetry.io/schemas/1.21.0")
            rm.message(1) { res in
                res.varint(2, 3)
                res.stringAttr(1, "service.name", "skipper")
            }
            rm.message(2) { sm in
                sm.message(1) {
                    $0.string(1, "meter")
                    $0.string(2, "1.0.0")
                }
                sm.fixed32(50, 99)
                sm.metric("custom.ok") { metric in
                    metric.string(2, "human description skipped")
                    metric.message(5) { gauge in
                        gauge.varint(77, 1)
                        gauge.dataPoint(double: 9.25, flags: 0) { dp in
                            dp.bytes(5, Data([0xAA, 0xBB]))
                            dp.fixed32(88, 42)
                            dp.keyValue(7, key: "str") { av in
                                av.string(1, "hello")
                                av.fixed32(90, 7)
                            }
                            dp.keyValue(7, key: "flag.on") { $0.bool(2, true) }
                            dp.keyValue(7, key: "flag.off") { $0.bool(2, false) }
                            dp.keyValue(7, key: "int.pos") { $0.int64(3, 42) }
                            dp.keyValue(7, key: "int.neg") { $0.int64(3, -9_007_199_254_740_993) }
                            dp.keyValue(7, key: "dbl") { $0.double(4, 3.5) }
                        }
                    }
                }
            }
        }
        let batch = try decode(writer.data).batch
        let sample = try XCTUnwrap(batch.samples.first)
        XCTAssertTrue(batch.samples.count == 1 && sample.series.metric.resource == "otlp-skipper" && sample.value == .scalar(9.25))
        for (key, expected) in [("str", "hello"), ("flag.on", "true"), ("flag.off", "false"), ("int.pos", "42"), ("int.neg", "-9007199254740993"), ("dbl", "3.5")] {
            XCTAssertEqual(sample.series.attributes[key], expected)
        }
    }

    func testHistogramExponentialHistogramAndSummarySurfaceUnsupported() throws {
        let payload = ProtobufTestWriter.request { sm in
            sm.metric("custom.latency", unit: "ms") { $0.message(9) { hist in
                hist.varint(2, 2)
                hist.message(1) { dp in
                    dp.fixed64(2, T.tsNanos(0))
                    dp.fixed64(3, T.tsNanos(5))
                    dp.fixed64(4, 42)
                    dp.double(5, 123.5)
                    dp.stringAttr(9, "route", "/metrics")
                }
            } }
            sm.unsupportedMetric("custom.exp.hist", field: 10, temporality: 2)
            sm.unsupportedMetric("custom.summary", field: 11, pointTimes: [T.tsNanos(0)])
        }
        let outcome = try decode(payload)
        try T.assertOutcome(outcome, samples: 0, rejected: 2, errorContaining: ["unsupported instrument"])
        XCTAssertTrue(outcome.batch.descriptors.isEmpty)
        for name in ["custom.latency", "custom.exp.hist", "custom.summary"] { XCTAssertEqual(outcome.batch.unavailable[T.otlpID(name)], .unsupported) }
    }

    func testEmptyPayloadAndMalformedWireRejection() throws {
        XCTAssertTrue(try OTLPMetricsDecoder.decodeProtobufOutcome(Data()).batch.isEmpty)
        let badPayloads: [(Data, OTLPProtobufError)] = [
            (Data([0x10, 0x80]), .truncated), (Data([0x19, 1, 2, 3, 4]), .truncated),
            (Data([0x10] + Array(repeating: UInt8(0x81), count: 10) + [0x01]), .malformedVarint),
            (Data([0x10] + Array(repeating: UInt8(0x80), count: 9) + [0x02]), .malformedVarint),
            (Data([0x0A, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0x01]), .truncated),
            (Data([0x00]), .invalidTag), (Data([0x08, 0x01]), .unexpectedWireType(field: 1, wireType: 0)),
            (ProtobufTestWriter.request { sm in sm.message(2) { $0.bytes(1, Data([0xFF, 0xFE])) } }, .invalidUTF8),
        ]
        for (data, expected) in badPayloads { assertDecodeError(data, equals: expected) }
        for wireType: UInt8 in [3, 4, 6, 7] {
            assertDecodeError(Data([UInt8((1 << 3) | wireType)]), equals: .unsupportedWireType(wireType))
        }
        assertDecodeError(T.protobufFixturePayload(), maxDepth: 2, equals: .maxDepthExceeded)
    }

    func testDeeplyNestedProtobufExceedingDefaultMaxDepthThrowsCleanly() throws {
        let shallowBatch = try OTLPMetricsDecoder.decodeProtobufOutcome(T.nestedArrayAttributePayload(levels: 4)).batch
        XCTAssertEqual(shallowBatch.samples.count, 1)

        let deep = T.nestedArrayAttributePayload(levels: 40)
        assertDecodeError(deep, equals: .maxDepthExceeded)
        XCTAssertThrowsError(try OTLPMetricsDecoder.decodeProtobufOutcome(deep)) { error in
            XCTAssertEqual(error as? OTLPProtobufError, .maxDepthExceeded)
        }
    }

    func testNoRecordedValueFlagField8SkipsDatapointWithoutFabricatingZero() throws {
        let payload = ProtobufTestWriter.request { sm in
            sm.gaugeMetric("custom.pb.gauge") { gauge in
                gauge.dataPoint(double: 0.0, flags: 1, attrs: [("slot", "stale")])
                gauge.dataPoint(int: 0, flags: 3, attrs: [("slot", "masked")])
                gauge.dataPoint(time: T.tsNanos(1), double: 7.25, flags: 0, attrs: [("slot", "live")])
            }
        }
        let batch = try decode(payload).batch
        XCTAssertEqual(batch.samples.count, 1)
        let sample = try XCTUnwrap(batch.samples.first)
        XCTAssertEqual(sample.series.attributes["slot"], "live")
        XCTAssertEqual(sample.value, .scalar(7.25))
    }

    func testDecodeProtobufOutcomeCountsUnsupportedAndInvalidPointsAndEncodesPartialSuccess() throws {
        let payload = ProtobufTestWriter.request { sm in
            sm.gaugeMetric("bad name!") { $0.dataPoint(double: 1.0) }
            sm.gaugeMetric("custom.bad.unit", unit: "bad unit") { $0.dataPoint(double: 1.0) }
            sm.sumMetric("custom.no.temp", temporality: nil, monotonic: true) { $0.dataPoint(int: 1) }
            sm.sumMetric("custom.nonmono.delta", temporality: 1, monotonic: false) { $0.dataPoint(startTime: T.tsNanos(0), time: T.tsNanos(2), int: 2) }
            sm.sumMetric("custom.mono.delta", temporality: 1, monotonic: true) { $0.dataPoint(time: T.tsNanos(2), int: 5) }
            sm.unsupportedMetric("custom.hist", field: 9, temporality: 2, pointTimes: [T.tsNanos(0), T.tsNanos(1)])
            sm.unsupportedMetric("custom.exp.hist", field: 10, temporality: 2, pointTimes: [T.tsNanos(0)])
            sm.unsupportedMetric("custom.summary", field: 11, pointTimes: [T.tsNanos(0)])
            sm.gaugeMetric("custom.pb.mixed") { gauge in
                gauge.dataPoint(double: .nan)
                gauge.dataPoint(double: nil, int: nil)
                gauge.dataPoint(time: 0, double: 2.0)
                gauge.dataPoint(double: 0.0, flags: 1)
                gauge.dataPoint(time: T.tsNanos(1), double: 6.5)
            }
        }

        let outcome = try decode(payload)
        try T.assertOutcome(outcome, samples: 1, rejected: 12, errorContaining: ["12"])
        XCTAssertEqual(outcome.batch.samples.first?.value, .scalar(6.5))

        let message = try XCTUnwrap(outcome.errorMessage)
        XCTAssertTrue(OTLPProtobufEncoder.encodeExportResponse(rejectedDataPoints: 0, errorMessage: nil).isEmpty)
        let decoded = try T.decodePartialSuccessResponse(OTLPProtobufEncoder.encodeExportResponse(rejectedDataPoints: 150, errorMessage: message))
        XCTAssertEqual(decoded?.rejectedDataPoints, 150)
        XCTAssertEqual(decoded?.errorMessage, message)
    }

    func testProtobufEnforcesDataPointAttributeAndTimestampCaps() throws {
        let cap = OTLPMetricsDecoder.maxDataPointsPerRequest, attrCap = OTLPMetricsDecoder.maxAttributesPerEntity

        // 1. Over-cap protobuf data points cap accepted samples and report exact excess via rejectedDataPoints.
        let overPoints = ProtobufTestWriter.request { sm in
            sm.gaugeMetric("custom.pb.cap.one") { gauge in
                gauge.dataPoint(double: 0.0, flags: 1)
                gauge.sequentialPoints(count: cap + 3)
            }
            sm.gaugeMetric("custom.pb.cap.two") { $0.sequentialPoints(count: 2, double: 2.0) }
        }
        try T.assertOutcome(try decode(overPoints), samples: cap, rejected: 5, errorContaining: ["limit exceeded"])

        // 2. Attribute cap (64 allowed, 65 and 100 rejected) + resource attribute cap + out-of-bounds timestamps.
        let mixedPayload = ProtobufTestWriter.request(
            resource: { for i in 0..<(attrCap + 20) { $0.stringAttr(1, "r\(i)", "rv\(i)") } },
            metrics: { sm in
                sm.gaugeMetric("custom.pb.limits") { gauge in
                    for (offset, val, count) in [(0, 5.0, attrCap), (1, 6.0, attrCap + 1), (2, 7.0, attrCap + 36)] {
                        gauge.dataPoint(time: T.tsNanos(UInt64(offset)), double: val, attrs: (0..<count).map { ("k\($0)", "v\($0)") })
                    }
                    gauge.dataPoint(time: 1, double: 8.0)
                    gauge.dataPoint(time: UInt64.max, double: 9.0)
                }
            }
        )
        let mixedOutcome = try decode(mixedPayload)
        try T.assertOutcome(mixedOutcome, samples: 1, rejected: 4, errorContaining: ["too many attributes", "timestamp out of bounds"])
        XCTAssertEqual(mixedOutcome.batch.samples.first?.value, .scalar(5.0))
        XCTAssertEqual(mixedOutcome.batch.samples.first?.series.attributes.values.count, attrCap)
    }

    func testOverflowLeavingZeroPointsDoesNotRegisterPhantomDescriptors() throws {
        let cap = OTLPMetricsDecoder.maxDataPointsPerRequest
        let payload = ProtobufTestWriter.request { sm in
            // Fill the protobuf point budget with 1 invalid (.nan) + (cap - 1) valid points so
            // OTLPMetricsDecoder.samples.count stays below cap when evaluating the trailing metric.
            sm.gaugeMetric("custom.pb.budget.filler") { gauge in
                gauge.dataPoint(double: .nan)
                gauge.sequentialPoints(count: cap - 1, offset: 1)
            }
            sm.gaugeMetric("custom.pb.overflow.phantom") { gauge in
                gauge.dataPoint(double: 2.0)
                gauge.dataPoint(time: T.baseTimeNanos + 1, double: 3.0)
            }
        }
        let outcome = try decode(payload)
        try T.assertOutcome(outcome, samples: cap - 1, rejected: 3, unavailableEmpty: true, errorContaining: ["limit exceeded"])
        XCTAssertEqual(outcome.batch.descriptors.map(\.identity.name.rawValue), ["custom.pb.budget.filler"])
    }

    func testOverflowExcludesNoRecordedValueIdenticallyToJSON() throws {
        let cap = OTLPMetricsDecoder.maxDataPointsPerRequest, baseTS = T.baseTimeNanos

        // Mix mid-metric and pre-metric overflow (gauge + sum) with NO_RECORDED_VALUE points (flags 1 & 3).
        let pbPayload = ProtobufTestWriter.request { sm in
            sm.gaugeMetric("custom.overflow.one") { gauge in
                gauge.sequentialPoints(count: cap)
                gauge.dataPoint(time: baseTS + UInt64(cap), double: 0.0, flags: 1)
                gauge.dataPoint(time: baseTS + UInt64(cap + 1), int: 0, flags: 3)
                gauge.dataPoint(time: baseTS + UInt64(cap + 2), double: 2.0)
            }
            sm.gaugeMetric("custom.overflow.gauge") { gauge in
                gauge.dataPoint(double: 0.0, flags: 1)
                gauge.dataPoint(time: baseTS + 1, double: 0.0, flags: 3)
                gauge.dataPoint(time: baseTS + 2, double: 3.0)
            }
            sm.sumMetric("custom.overflow.sum", temporality: 2, monotonic: true) { sum in
                sum.dataPoint(int: 0, flags: 1)
                sum.dataPoint(time: baseTS + 1, int: 4)
            }
            sm.gaugeMetric("custom.overflow.stale.only") { $0.dataPoint(double: 0.0, flags: 1) }
        }

        let jsonPayload = T.jsonMetricsData([
            T.jsonGauge("custom.overflow.one", points: T.jsonSequentialPoints(count: cap) + [
                T.jsonPoint(time: "\(baseTS + UInt64(cap))", double: "0", flags: 1),
                T.jsonPoint(time: "\(baseTS + UInt64(cap + 1))", int: "0", flags: 3),
                T.jsonPoint(time: "\(baseTS + UInt64(cap + 2))", double: "2"),
            ]),
            T.jsonGauge("custom.overflow.gauge", points: [
                T.jsonPoint(double: "0", flags: 1), T.jsonPoint(time: "\(baseTS + 1)", double: "0", flags: 3), T.jsonPoint(time: "\(baseTS + 2)", double: "3"),
            ]),
            T.jsonSum("custom.overflow.sum", monotonic: true, temporality: "2", points: [
                T.jsonPoint(int: "0", flags: 1), T.jsonPoint(time: "\(baseTS + 1)", int: "4"),
            ]),
            T.jsonGauge("custom.overflow.stale.only", points: [T.jsonPoint(double: "0", flags: 1)]),
        ])
        try assertParity(pb: pbPayload, json: jsonPayload, samples: cap, rejected: 3)

        // When every post-cap point carries NO_RECORDED_VALUE, neither decoder reports rejections.
        let staleOnlyPB = ProtobufTestWriter.request { sm in
            sm.gaugeMetric("custom.cap.exact") { gauge in
                gauge.sequentialPoints(count: cap)
                gauge.dataPoint(time: baseTS + UInt64(cap), double: 0.0, flags: 1)
            }
            sm.gaugeMetric("custom.cap.trailing.stale") { $0.dataPoint(double: 0.0, flags: 3) }
        }
        try T.assertOutcome(try decode(staleOnlyPB), samples: cap, rejected: 0)
    }

    func testDeltaSumTimestampValidationMatchesJSONParity() throws {
        let pbPayload = ProtobufTestWriter.request { sm in
            sm.sumMetric("custom.delta.bad.ts", unit: "By", temporality: 1, monotonic: true) { sum in
                sum.dataPoint(startTime: T.baseTimeNanos, time: nil, int: 10)
                sum.dataPoint(startTime: T.baseTimeNanos, time: 0, int: 10)
                sum.dataPoint(time: 100, int: 10)
                sum.dataPoint(startTime: T.beyondFutureSkewNanos, time: T.beyondFutureSkewNanos, int: 10)
            }
        }
        try assertParity(
            pb: pbPayload, json: T.deltaSumBadTimestampsJSON(beyondFutureSkew: T.beyondFutureSkewNanos),
            samples: 0, rejected: 4, unavailableEmpty: true,
            errorContaining: ["missing timestamp", "timestamp out of bounds"], errorExcluding: ["invalid delta interval"]
        )
    }

    func testNoRecordedValueAndOverflowAttributeShapeMatchesJSONParity() throws {
        let cap = OTLPMetricsDecoder.maxDataPointsPerRequest
        let pbPayload = ProtobufTestWriter.request { sm in
            sm.gaugeMetric("custom.stale.attrs") { gauge in
                gauge.dataPoint(double: 0.0, flags: 1, attrs: [("slot", "stale")])
                gauge.dataPoint(time: T.tsNanos(1), double: 4.5)
            }
            sm.gaugeMetric("custom.overflow.attrs") { gauge in
                gauge.sequentialPoints(count: cap - 1)
                gauge.dataPoint(time: T.baseTimeNanos + UInt64(cap), double: 0.0, flags: 1, attrs: [("slot", "stale")])
                gauge.dataPoint(time: T.baseTimeNanos + UInt64(cap + 1), double: 2.0, attrs: [("slot", "overflow")])
            }
        }
        let jsonPayload = T.jsonMetricsData([T.staleAttrsGaugeJSON, T.overflowAttrsGaugeJSON(validCount: cap - 1)])
        let (pbOutcome, jsonOutcome) = try assertParity(pb: pbPayload, json: jsonPayload, samples: cap, rejected: 1)
        for name in ["custom.stale.attrs", "custom.overflow.attrs"] {
            XCTAssertEqual(try T.descriptor(name, in: pbOutcome.batch).shape, .scalar, "protobuf shape mismatch for \(name)")
            XCTAssertEqual(try T.descriptor(name, in: jsonOutcome.batch).shape, .scalar, "json shape mismatch for \(name)")
        }
    }

    func testOmittedAttributeKeyMatchesJSONParity() throws {
        let pbPayload = ProtobufTestWriter.request(
            resource: { $0.message(1) { $0.message(2) { $0.string(1, "res-anon") } } },
            metrics: { sm in
                sm.gaugeMetric("custom.empty.key") { $0.dataPoint(double: 3.25) { $0.message(7) { $0.message(2) { $0.string(1, "anon") } } } }
            }
        )
        let pbBatch = try decode(pbPayload).batch, jsonBatch = try OTLPMetricsDecoder.decode(T.omittedAttributeKeyJSON)
        let pbSample = try XCTUnwrap(pbBatch.samples.first), jsonSample = try XCTUnwrap(jsonBatch.samples.first)
        XCTAssertEqual([pbSample.series.attributes[""], jsonSample.series.attributes[""]], ["anon", "anon"])
        XCTAssertEqual(pbSample.series.metric.resource, jsonSample.series.metric.resource)
        XCTAssertEqual([pbBatch.descriptors.first?.shape, jsonBatch.descriptors.first?.shape], [.multiSeries, .multiSeries])
    }

    func testFahrenheitAndKelvinTemperaturesNormalizeToCelsiusInProtobuf() throws {
        let pbPayload = ProtobufTestWriter.request { sm in
            sm.gaugeMetric("custom.die.temp_f", unit: "[degF]") { $0.dataPoint(double: 80.0) }
            sm.gaugeMetric("custom.ambient.temp_k", unit: "K") { $0.dataPoint(time: T.tsNanos(1), double: 300.15) }
        }
        let batch = try decode(pbPayload).batch
        try T.assertTemperatureDescriptors(["custom.die.temp_f", "custom.ambient.temp_k"], in: batch)
        T.assertScalar(try T.sample("custom.die.temp_f", in: batch).value, equals: (80.0 - 32.0) * 5.0 / 9.0)
        T.assertScalar(try T.sample("custom.ambient.temp_k", in: batch).value, equals: 27.0)
    }

    func testProtobufAttributeByteCapsMatchJSONParity() throws {
        let (pbOutcome, _) = try assertParity(
            pb: T.AttributeByteCapCases.pbPayload("custom.pb.attr.bytes"), json: T.jsonMetricsData([T.AttributeByteCapCases.jsonGauge("custom.pb.attr.bytes")]),
            samples: 3, rejected: 4, errorContaining: ["attribute size limit exceeded"]
        )
        XCTAssertEqual(pbOutcome.batch.samples.map(\.value), [.scalar(1), .scalar(2), .scalar(3)])

        let pbResPayload = ProtobufTestWriter.request(
            resource: {
                $0.stringAttr(1, "pad", T.AttributeByteCapCases.overVal)
                $0.stringAttr(1, "service.name", "good-pb")
            },
            metrics: { $0.gaugeMetric("custom.pb.res.capped") { $0.dataPoint(time: T.tsNanos(0), double: 9) } }
        )
        let jsonResPayload = T.jsonMetricsData(
            [T.jsonGauge("custom.pb.res.capped", points: [T.jsonPoint(time: T.ts(0), double: "9")])],
            resource: T.jsonResource([T.jsonAttr("pad", string: T.AttributeByteCapCases.overVal), T.jsonAttr("service.name", string: "good-pb")])
        )
        let (pbRes, jsonRes) = try assertParity(pb: pbResPayload, json: jsonResPayload, samples: 1, rejected: 0)
        XCTAssertEqual(pbRes.batch.samples.first?.series.metric.resource, ResourceID(rawValue: "otlp-good-pb"))
        XCTAssertEqual(pbRes.batch.samples.first?.series.metric.resource, jsonRes.batch.samples.first?.series.metric.resource)
    }

    func testSplitRepeatedMetricDataSubmessagesMergeAllDataPoints() throws {
        let payload = ProtobufTestWriter.request { sm in
            sm.metric("custom.split.gauge") { metric in
                metric.message(5) { gauge in
                    gauge.dataPoint(time: T.tsNanos(0), double: 1.5, attrs: [("slot", "a")])
                    gauge.dataPoint(time: T.tsNanos(1), double: 2.5, attrs: [("slot", "b")])
                }
                metric.message(5) { gauge in
                    gauge.dataPoint(time: T.tsNanos(2), double: 3.5)
                }
            }
            sm.metric("custom.split.delta") { metric in
                metric.message(7) { sum in
                    sum.varint(2, 1)
                    sum.bool(3, true)
                    sum.dataPoint(startTime: T.tsNanos(0), time: T.tsNanos(2), int: 10)
                }
                metric.message(7) { sum in
                    sum.dataPoint(startTime: T.tsNanos(2), time: T.tsNanos(4), int: 20)
                }
            }
            sm.metric("custom.split.sum.meta_second") { metric in
                metric.message(7) { sum in
                    sum.dataPoint(time: T.tsNanos(0), int: 7)
                }
                metric.message(7) { sum in
                    sum.varint(2, 2)
                    sum.bool(3, true)
                    sum.dataPoint(time: T.tsNanos(1), int: 11)
                }
            }
            sm.metric("custom.split.hist", unit: "ms") { metric in
                metric.message(9) { hist in
                    hist.varint(2, 2)
                    hist.message(1) { $0.fixed64(3, T.tsNanos(0)) }
                    hist.message(1) { $0.fixed64(3, T.tsNanos(1)) }
                }
                metric.message(9) { hist in
                    hist.message(1) { $0.fixed64(3, T.tsNanos(2)) }
                }
            }
            sm.metric("custom.oneof.replaced") { metric in
                metric.message(5) { $0.dataPoint(time: T.tsNanos(0), double: 99.0) }
                metric.message(7) { sum in
                    sum.varint(2, 2)
                    sum.bool(3, false)
                    sum.dataPoint(time: T.tsNanos(1), int: 42)
                }
            }
        }

        let outcome = try decode(payload)
        try T.assertOutcome(outcome, samples: 8, rejected: 3, errorContaining: ["unsupported instrument"])
        let batch = outcome.batch
        func values(_ name: String) -> [SampleValue] { batch.samples.filter { $0.series.metric.name.rawValue == name }.map(\.value) }
        XCTAssertEqual(values("custom.split.gauge"), [.scalar(1.5), .scalar(2.5), .scalar(3.5)])
        XCTAssertEqual(try T.descriptor("custom.split.gauge", in: batch).shape, .multiSeries)
        XCTAssertEqual(values("custom.split.delta"), [.scalar(5.0), .scalar(10.0)])
        XCTAssertEqual(try T.descriptor("custom.split.delta", in: batch).unit.ucum, "1/s")
        XCTAssertEqual(values("custom.split.sum.meta_second"), [.scalar(7.0), .scalar(11.0)])
        XCTAssertTrue(try T.descriptor("custom.split.sum.meta_second", in: batch).storesRate)
        XCTAssertEqual(values("custom.oneof.replaced"), [.scalar(42.0)])
        XCTAssertEqual(try T.descriptor("custom.oneof.replaced", in: batch).instrument, .sum)
        XCTAssertEqual(batch.unavailable[T.otlpID("custom.split.hist")], .unsupported)
    }

    func testHighVolumeOTLPBatchIngestThroughHTTPParserAndDecoders() throws {
        let metricCount = 10, seriesPerMetric = 10, pointsPerSeries = 10
        let expectedPoints = metricCount * seriesPerMetric * pointsPerSeries
        let expectedSeries = metricCount * seriesPerMetric

        let jsonMetrics: [String] = (0..<metricCount).map { metricIndex in
            var points: [String] = []
            points.reserveCapacity(seriesPerMetric * pointsPerSeries)
            for seriesIndex in 0..<seriesPerMetric {
                let attrs = [T.jsonAttr("slot", string: "s\(seriesIndex)")]
                for pointIndex in 0..<pointsPerSeries {
                    let offset = UInt64(pointIndex * 5 + seriesIndex)
                    let value = Double(metricIndex * 100 + seriesIndex * 10 + pointIndex) + 0.5
                    points.append(T.jsonPoint(time: T.ts(offset), double: String(value), attrs: attrs))
                }
            }
            return T.jsonGauge("custom.scale.m\(metricIndex)", points: points)
        }
        let jsonBody = T.jsonMetricsData(jsonMetrics, resource: T.jsonResource([T.jsonAttr("service.name", string: "scale-bench")]))

        let pbBody = ProtobufTestWriter.request(resource: { $0.stringAttr(1, "service.name", "scale-bench") }) { sm in
            for metricIndex in 0..<metricCount {
                sm.gaugeMetric("custom.scale.m\(metricIndex)") { gauge in
                    for seriesIndex in 0..<seriesPerMetric {
                        let attrs = [("slot", "s\(seriesIndex)")]
                        for pointIndex in 0..<pointsPerSeries {
                            let offset = UInt64(pointIndex * 5 + seriesIndex)
                            let value = Double(metricIndex * 100 + seriesIndex * 10 + pointIndex) + 0.5
                            gauge.dataPoint(time: T.tsNanos(offset), double: value, attrs: attrs)
                        }
                    }
                }
            }
        }

        func ingestIncrementally(
            rawRequest: Data, chunkSize: Int = 1_024, maxBodyBytes: Int = 1_048_576
        ) throws -> (request: OTLPHTTPRequest, headerParseCount: Int) {
            var buffer = ConnectionBuffer()
            var offset = rawRequest.startIndex
            var parsed: OTLPHTTPRequest?
            while offset < rawRequest.endIndex {
                let next = rawRequest.index(offset, offsetBy: min(chunkSize, rawRequest.distance(from: offset, to: rawRequest.endIndex)))
                buffer.data.append(rawRequest[offset..<next])
                offset = next
                switch OTLPHTTPParser.parse(&buffer, maxBodyBytes: maxBodyBytes) {
                case .incomplete: break
                case .request(let req):
                    XCTAssertNil(parsed, "expected exactly one parsed HTTP request")
                    parsed = req
                case .sendContinue, .errorResponse:
                    XCTFail("unexpected HTTP parse result while feeding valid high-volume request")
                }
            }
            return (try XCTUnwrap(parsed), buffer.headerParseCount)
        }

        let jsonRequest = T.httpRequest(
            port: 4_318, contentType: "application/json",
            headers: ["Content-Length: \(jsonBody.count)"], body: jsonBody
        )
        let pbRequest = T.httpRequest(
            port: 4_318, contentType: "application/x-protobuf",
            headers: ["Content-Length: \(pbBody.count)"], body: pbBody
        )
        let pbChunkedRequest = T.httpRequest(
            port: 4_318, contentType: "application/x-protobuf",
            headers: ["Transfer-Encoding: chunked"], body: T.encodeChunked(pbBody, chunkSize: 1_536)
        )

        let clock = ContinuousClock()
        let start = clock.now

        let parsedJSON = try ingestIncrementally(rawRequest: jsonRequest)
        let jsonOutcome = try OTLPMetricsDecoder.decodeOutcome(parsedJSON.request.rawBody, now: T.fixedNow)

        let parsedPB = try ingestIncrementally(rawRequest: pbRequest)
        let pbOutcome = try OTLPMetricsDecoder.decodeProtobufOutcome(parsedPB.request.rawBody, now: T.fixedNow)

        let parsedPBChunked = try ingestIncrementally(rawRequest: pbChunkedRequest)
        let pbChunkedOutcome = try OTLPMetricsDecoder.decodeProtobufOutcome(parsedPBChunked.request.rawBody, now: T.fixedNow)

        let elapsed = start.duration(to: clock.now)
        XCTAssertLessThan(elapsed, .seconds(1), "1,000-point JSON + protobuf + chunked OTLP ingest took \(elapsed)")

        for (label, headerParses, outcome) in [
            ("json", parsedJSON.headerParseCount, jsonOutcome),
            ("protobuf", parsedPB.headerParseCount, pbOutcome),
            ("protobuf-chunked", parsedPBChunked.headerParseCount, pbChunkedOutcome),
        ] {
            XCTAssertEqual(headerParses, 1, "\(label) must parse HTTP headers exactly once across incremental chunks")
            XCTAssertEqual(outcome.batch.samples.count, expectedPoints, "\(label) point count mismatch")
            XCTAssertEqual(outcome.rejectedDataPoints, 0, "\(label) unexpected rejections: \(outcome.errorMessage ?? "")")
            XCTAssertTrue(outcome.batch.unavailable.isEmpty, "\(label) unexpected unavailable entries")
            XCTAssertEqual(outcome.batch.descriptors.count, metricCount, "\(label) descriptor count mismatch")
            XCTAssertEqual(Set(outcome.batch.samples.map(\.series)).count, expectedSeries, "\(label) unique series count mismatch")
        }

        XCTAssertEqual(jsonOutcome.batch.samples.map(\.series), pbOutcome.batch.samples.map(\.series))
        XCTAssertEqual(jsonOutcome.batch.samples.map(\.value), pbOutcome.batch.samples.map(\.value))
        XCTAssertEqual(jsonOutcome.batch.samples.map(\.timestamp), pbOutcome.batch.samples.map(\.timestamp))
        XCTAssertEqual(pbOutcome.batch.samples.map(\.value), pbChunkedOutcome.batch.samples.map(\.value))
    }
}
