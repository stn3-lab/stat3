import XCTest
@testable import Stat3Charts
import Stat3Model

final class MetricFormatterTests: XCTestCase {
    private let formatter = MetricFormatter(locale: Locale(identifier: "en_US_POSIX"))
    private let english = MetricFormatter(locale: Locale(identifier: "en"))

    private func posix(units: DisplayUnits) -> MetricFormatter {
        MetricFormatter(locale: Locale(identifier: "en_US_POSIX"), units: units)
    }

    func testSharedFormatterTracksLiveDefaultsAndIsSendable() {
        let savedUnits = MetricFormatter.currentUnits
        let savedLocale = MetricFormatter.currentLocale
        defer {
            MetricFormatter.currentUnits = savedUnits
            MetricFormatter.currentLocale = savedLocale
        }
        let shared: any Sendable = MetricFormatter.shared
        XCTAssertNotNil(shared as? MetricFormatter)
        MetricFormatter.currentLocale = Locale(identifier: "en_US_POSIX")
        for (units, expectedTemp, expectedBytes) in [
            (DisplayUnits(temperature: .fahrenheit, space: .megabytes), "212°", "512 MB"),
            (DisplayUnits(temperature: .celsius, space: .gigabytes), "100°", "0.51 GB"),
        ] {
            MetricFormatter.currentUnits = units
            XCTAssertEqual(MetricFormatter.shared.string(value: 100, format: .temperature), expectedTemp)
            XCTAssertEqual(MetricFormatter.shared.string(value: 512_000_000, format: .bytes), expectedBytes)
        }
    }

    func testCoreFormatsPowerFrequencyAndNormalization() {
        let celsius = posix(units: DisplayUnits(temperature: .celsius))
        let cases: [(Double, MetricFormat, String)] = [
            (0.4123, .ratio(fractionDigits: 0), "41%"), (41.23, .percent(fractionDigits: 1), "41.2%"),
            (1_234.5, .number(fractionDigits: 1), "1,234.5"), (12.34, .number(fractionDigits: 1), "12.3"),
            (12.4, .power, "12.4 W"), (0.812, .power, "812 mW"), (0, .power, "0 W"),
            (3_200_000_000, .frequency, "3.20 GHz"), (1_600_000, .frequency, "1.6 MHz"),
            (.nan, .number(fractionDigits: 0), MetricFormatter.missing), (.infinity, .power, MetricFormatter.missing),
            (-0.0, .power, "0 W"), (-0.0001, .power, "0 mW"), (-0.00049, .power, "0 mW"),
            (-0.001, .power, "-1 mW"), (-0.812, .power, "-812 mW"),
            (-0.0, .number(fractionDigits: 0), "0"), (-0.0, .number(fractionDigits: 2), "0.00"),
            (-0.001, .number(fractionDigits: 1), "0.0"), (-0.4, .number(fractionDigits: 0), "0"),
            (-0.5, .number(fractionDigits: 0), "0"), (-0.6, .number(fractionDigits: 0), "-1"),
            (-Double.leastNonzeroMagnitude, .number(fractionDigits: 0), "0"),
            (-0.0, .percent(fractionDigits: 0), "0%"), (-0.01, .percent(fractionDigits: 0), "0%"),
            (-0.0, .ratio(fractionDigits: 0), "0%"), (-0.0001, .ratio(fractionDigits: 0), "0%"),
            (-0.0, .bytes, "0 B"), (-0.0, .bytesPerSecond, "0 KB/s"),
            (-0.0, .temperature, "0°"), (-0.1, .temperature, "0°"),
            (-0.0, .frequency, "0.0 MHz"), (-10_000, .frequency, "0.0 MHz"), (-0.0, .duration, "0 seconds"),
            (-1.0, .number(fractionDigits: -3), "-1"), (12.34, .number(fractionDigits: -2), "12"),
            (42.7, .percent(fractionDigits: -1), "43%"), (0.42, .ratio(fractionDigits: -5), "42%"),
        ]
        for (value, format, expected) in cases {
            let target = format == .duration ? english : (format == .temperature ? celsius : formatter)
            XCTAssertEqual(target.string(value: value, format: format), expected, "value=\(value) format=\(format)")
        }
        XCTAssertTrue(formatter.string(value: 2_000_000, format: .bytes).contains("MB"))
        XCTAssertTrue(formatter.string(value: 2_000_000, format: .bytesPerSecond).hasSuffix("/s"))
        XCTAssertEqual(MetricFormatter.pageDelta(-0.0), "0 KB")
    }

    func testMenuBarRateOptionsVolumeSpaceAndPageDelta() {
        let rateCases: [(Double, NetworkRateDecimals, NetworkUnitSize, String)] = [
            (22_000, .automatic, .automatic, "22 KB/s"), (22_000, .automatic, .magnitude, "22 K"),
            (22_000, .automatic, .magnitudeAndUnit, "22 KB"), (22_000, .automatic, .fullRate, "22 KB/s"),
            (2_222_000, .two, .automatic, "2.22 MB/s"), (2_222_000, .zero, .automatic, "2 MB/s"),
            (22_000, .one, .magnitudeAndUnit, "22.0 KB"),
        ]
        for (value, decimals, units, expected) in rateCases {
            XCTAssertEqual(formatter.rate(value, decimals: decimals, units: units), expected)
        }
        for (bytes, expected) in [(417_200_000_000, "417.2 GB"), (210_000_000_000, "210 GB"), (31_000_000, "31 MB")] as [(UInt64, String)] {
            XCTAssertEqual(formatter.volumeSpace(bytes), expected)
        }
        // Kernel page counts formatted through the byte formatter (count / 1024, minimum unit KB).
        for (pages, expected) in [(57_800.0, "56 KB"), (96_180, "94 KB"), (0, "0 KB"), (8, "0 KB")] {
            XCTAssertEqual(MetricFormatter.pageDelta(pages), expected)
        }
    }

    /// The disk activity card's cumulative row: decimal, always two decimals, a raw byte count
    /// below 1 KB, and the dash when the counters are unreadable (never zero).
    func testCumulativeByteTotalsFollowTheReference() {
        let cases: [(UInt64?, String)] = [
            (898_450_000_000, "898.45 GB"), (1_534_000_000_000, "1.53 TB"), (552_520_000_000, "552.52 GB"),
            (1_000, "1.00 KB"), (999, "999 B"), (0, "0 B"), (nil, MetricFormatter.missing),
        ]
        for (bytes, expected) in cases { XCTAssertEqual(MetricFormatter.decimalBytes(bytes), expected) }
        XCTAssertNotEqual(
            MetricFormatter.decimalBytes(898_450_000_000),
            formatter.volumeSpace(898_450_000_000),
            "the totals row is decimal with two decimals, not the ring legend's notation"
        )
    }

    func testDurationFormattingBoundariesLocalizationAndOverflow() {
        let hm = formatter.string(value: 3_660, format: .duration)
        XCTAssertTrue(hm.contains("h") && hm.contains("m"), hm)

        // Escaped so the source-guard stays English-only while the formatter still emits CJK units.
        let chineseText = MetricFormatter(locale: Locale(identifier: "zh-Hans")).string(value: 3 * 86_400 + 20 * 3_600, format: .duration)
        XCTAssertTrue(chineseText.contains("\u{5929}") && chineseText.contains("\u{5C0F}\u{65F6}") && !chineseText.contains("days"), chineseText)
        XCTAssertTrue(english.string(value: 3 * 86_400 + 20 * 3_600, format: .duration).contains("days"))

        let englishCases: [(Double, String)] = [
            (0, "0 seconds"), (0.00004, "< 0.1 ms"), (0.00005, "< 0.1 ms"), (0.00009, "< 0.1 ms"),
            (0.0001, "0.1 ms"), (0.0004, "0.4 ms"), (0.5, "500 ms"), (0.9994, "999 ms"),
            (0.9999, "1 second"), (12.0, "12 seconds"), (59.0, "59 seconds"), (59.4, "59 seconds"),
            (59.6, "1 minute"), (125, "2 minutes"),
        ]
        for (seconds, expected) in englishCases {
            XCTAssertEqual(english.string(value: seconds, format: .duration), expected)
        }
        XCTAssertEqual(formatter.string(value: 0.5, format: .duration), "500 ms")
        XCTAssertFalse(formatter.string(value: 12, format: .duration).contains("0 m"))
        XCTAssertTrue(formatter.string(value: 59, format: .duration).contains("59"))
        XCTAssertTrue(formatter.string(value: 125, format: .duration).contains("2"))

        for invalid in [1e20, .greatestFiniteMagnitude, .infinity, .nan] as [Double] {
            XCTAssertEqual(english.string(value: invalid, format: .duration), MetricFormatter.missing)
        }
        let upperBound = english.string(value: 1e12, format: .duration)
        XCTAssertTrue(upperBound != MetricFormatter.missing && !upperBound.hasPrefix("0 "), upperBound)
    }

    func testAutomaticTemperatureFollowsTheRegion() {
        let cases: [(String, String, Double, String)] = [
            ("en_US", "en_US", 0, "32°"), ("en_GB", "en_GB", 0, "0°"),
            // English UI on a metric-region Mac keeps Celsius because region is separate from UI locale.
            ("en_US", "zh_CN", 48, "48°"),
        ]
        for (ui, region, value, expected) in cases {
            let f = MetricFormatter(locale: Locale(identifier: ui), units: DisplayUnits(temperature: .auto), region: Locale(identifier: region))
            XCTAssertEqual(f.string(value: value, format: .temperature), expected)
        }
    }

    func testDisplayUnitsOverridesAndScalingOverflow() {
        let unitCases: [(DisplayUnits, Double, MetricFormat, String)] = [
            (DisplayUnits(temperature: .celsius), 21.4, .temperature, "21°"),
            (DisplayUnits(temperature: .fahrenheit), 100, .temperature, "212°"),
            (DisplayUnits(temperature: .kelvin), 0, .temperature, "273K"),
            (DisplayUnits(space: .gigabytes), 512_000_000, .bytes, "0.51 GB"),
            (DisplayUnits(space: .megabytes), 512_000_000, .bytes, "512 MB"),
            (DisplayUnits(bandwidth: .kilobits), 1_000_000, .bytesPerSecond, "8.0 Mb/s"),
            (DisplayUnits(bandwidth: .kilobits), 125_000_000, .bytesPerSecond, "1.0 Gb/s"),
            (DisplayUnits(bandwidth: .kilobits), 12_500_000_000, .bytesPerSecond, "100.0 Gb/s"),
            (DisplayUnits(bandwidth: .megabytes), 1_500_000, .bytesPerSecond, "1.5 MB/s"),
            (DisplayUnits(bandwidth: .automatic), 500, .bytesPerSecond, "500 B/s"),
            (DisplayUnits(bandwidth: .automatic), 1_000, .bytesPerSecond, "1 KB/s"),
            (DisplayUnits(bandwidth: .automatic), 500_000, .bytesPerSecond, "500 KB/s"),
            (DisplayUnits(bandwidth: .automatic), 1_500_000, .bytesPerSecond, "1.5 MB/s"),
            (DisplayUnits(bandwidth: .automatic), 0, .bytesPerSecond, "0 KB/s"),
            (DisplayUnits(), .greatestFiniteMagnitude, .ratio(fractionDigits: 0), MetricFormatter.missing),
            (DisplayUnits(), -.greatestFiniteMagnitude, .ratio(fractionDigits: 1), MetricFormatter.missing),
            (DisplayUnits(bandwidth: .kilobits), .greatestFiniteMagnitude, .bytesPerSecond, MetricFormatter.missing),
            (DisplayUnits(bandwidth: .megabits), .greatestFiniteMagnitude, .bytesPerSecond, MetricFormatter.missing),
            (DisplayUnits(temperature: .fahrenheit), .greatestFiniteMagnitude, .temperature, MetricFormatter.missing),
            (DisplayUnits(temperature: .fahrenheit), -.greatestFiniteMagnitude, .temperature, MetricFormatter.missing),
        ]
        for (units, value, format, expected) in unitCases {
            XCTAssertEqual(posix(units: units).string(value: value, format: format), expected)
        }
        for family in [BandwidthFormat.kilobits, .megabits] {
            XCTAssertEqual(posix(units: DisplayUnits(bandwidth: family)).rate(.greatestFiniteMagnitude, decimals: .one, units: .fullRate), MetricFormatter.missing)
        }
    }
}
