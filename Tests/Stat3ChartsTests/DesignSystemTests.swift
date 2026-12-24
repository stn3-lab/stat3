import AppKit
import XCTest
@testable import Stat3Charts
import Stat3Model

@MainActor
final class DesignSystemTests: XCTestCase {
    /// Every multi-colour theme names four different hues, so a stacked chart never collapses two
    /// series into one colour.
    func testMultiColourThemesProvideFourDistinctRoleColours() {
        for theme in ColorTheme.allCases where theme != .monochrome {
            var keys = Set<[Int]>()
            for colour in ColorRole.allCases.map({ theme.color(for: $0) }) {
                guard let srgb = colour.usingColorSpace(.sRGB) else { return XCTFail("\(theme) has a colour outside sRGB") }
                keys.insert([Int((srgb.redComponent * 255).rounded()), Int((srgb.greenComponent * 255).rounded()), Int((srgb.blueComponent * 255).rounded())])
            }
            XCTAssertEqual(keys.count, ColorRole.allCases.count, "\(theme) reuses a colour")
        }
    }

    /// The monochrome theme is deliberately not four hues: it is four readable neutral steps, in
    /// the same order, in both appearances.
    func testTheMonochromeThemeProvidesFourReadableNeutralSteps() throws {
        func steps(in appearance: NSAppearance.Name) throws -> [CGFloat] {
            try ColorRole.allCases.map { role in
                let colour = try XCTUnwrap(ChartsTestSupport.resolveColor(ColorTheme.monochrome.color(for: role), in: appearance))
                XCTAssertEqual(colour.redComponent, colour.greenComponent, accuracy: 0.001, "\(role) is not neutral")
                XCTAssertEqual(colour.greenComponent, colour.blueComponent, accuracy: 0.001, "\(role) is not neutral")
                XCTAssertTrue(colour.redComponent > 0.10 && colour.redComponent < 0.96, "\(role) out of readable range")
                return colour.redComponent
            }
        }
        let light = try steps(in: .aqua), dark = try steps(in: .darkAqua)
        for values in [light, dark] { XCTAssertEqual(Set(values.map { Int(($0 * 255).rounded()) }).count, 4, "the four roles must be four distinct steps") }
        XCTAssertEqual(light, light.sorted(), "light mode steps get lighter from primary to accent")
        XCTAssertEqual(dark, dark.sorted(by: >), "dark mode steps get darker from primary to accent")
    }

    func testThemeTitlesAreLocalizationKeys() { for theme in ColorTheme.allCases { XCTAssertTrue(theme.titleKey.isValid) } }

    func testTheSettingsNavigationTileKeepsItsGlyphNeutral() throws {
        XCTAssertEqual(try XCTUnwrap(ChartsTestSupport.resolveColor(DS.Color.label, in: .darkAqua)),
                       try XCTUnwrap(ChartsTestSupport.resolveColor(.labelColor, in: .darkAqua)), "the navigation tile tints the plate, not the symbol")
        let fill = try XCTUnwrap(ChartsTestSupport.resolveColor(DS.Color.settingsNavigationTileFill, in: .darkAqua))
        let accent = try XCTUnwrap(ChartsTestSupport.resolveColor(.controlAccentColor, in: .darkAqua))
        for (a, b) in [(fill.redComponent, accent.redComponent), (fill.greenComponent, accent.greenComponent), (fill.blueComponent, accent.blueComponent), (fill.alphaComponent, 0.12)] {
            XCTAssertEqual(a, b, accuracy: 0.001)
        }
    }

    func testInkTracksTheAppearance() throws {
        let token = DS.Color.ink(0.2)
        XCTAssertIdentical(token, DS.Color.ink(0.2), "DS.Color.ink(_:) must reuse cached dynamic token")
        XCTAssertLessThan(try XCTUnwrap(ChartsTestSupport.resolveColor(token, in: .aqua)).redComponent, 0.5)
        XCTAssertGreaterThan(try XCTUnwrap(ChartsTestSupport.resolveColor(token, in: .darkAqua)).redComponent, 0.5)
        defer { DS.Color.increaseContrastOverride = nil }
        DS.Color.increaseContrastOverride = false
        let standardAlpha = try XCTUnwrap(ChartsTestSupport.resolveColor(token, in: .darkAqua)).alphaComponent
        DS.Color.increaseContrastOverride = true
        let boostedAlpha = try XCTUnwrap(ChartsTestSupport.resolveColor(token, in: .darkAqua)).alphaComponent
        XCTAssertGreaterThan(boostedAlpha, standardAlpha, "cached ink token must resolve high-contrast override dynamically")
    }

    func testCachedDynamicColorsAdaptToAppearanceAndReuseInstance() {
        XCTAssertTrue(DS.Color.secondaryLabel === DS.Color.secondaryLabel && DS.Color.ringTrack === DS.Color.ringTrack
                      && DS.Color.settingsGroupFill === DS.Color.settingsGroupFill && ColorTheme.monochrome.color(for: .primary) === ColorTheme.monochrome.color(for: .primary))
        for (name, token) in [
            ("secondaryLabel", DS.Color.secondaryLabel), ("hoverRule", DS.Color.hoverRule), ("popupRule", DS.Color.popupRule),
            ("ringTrack", DS.Color.ringTrack), ("settingsGroupFill", DS.Color.settingsGroupFill),
            ("settingsGroupRim", DS.Color.settingsGroupRim), ("dockTileFillTop", DS.Color.dockTileFillTop),
        ] {
            XCTAssertNotEqual(ChartsTestSupport.resolveColor(token, in: .aqua), ChartsTestSupport.resolveColor(token, in: .darkAqua), "\(name) must resolve differently in .aqua vs .darkAqua")
        }
    }

    func testThemeDependentColorsUpdateLiveOnThemeSwitch() {
        let saved = DS.theme
        defer { DS.theme = saved }
        DS.theme = .aurora
        let (auroraPrimary, auroraAccent) = (DS.Color.data(.primary), DS.Color.data(.accent))
        DS.theme = .ember
        XCTAssertTrue(DS.Color.data(.primary) != auroraPrimary && DS.Color.data(.accent) != auroraAccent)
    }
}

/// The translucent popup resolves to a mid grey in both appearances. These checks pin the WCAG
/// 2.1 ratios of the text tokens against that backing so a future "subtle" tweak cannot return
/// the legends to the roughly 2.3:1 they measured on screen.
@MainActor
final class DesignSystemContrastTests: XCTestCase {
    private func luminance(_ color: NSColor) -> Double {
        guard let srgb = color.usingColorSpace(.sRGB) else { return 0 }
        func linear(_ c: CGFloat) -> Double {
            let v = Double(c)
            return v <= 0.03928 ? v / 12.92 : pow((v + 0.055) / 1.055, 2.4)
        }
        return 0.2126 * linear(srgb.redComponent) + 0.7152 * linear(srgb.greenComponent) + 0.0722 * linear(srgb.blueComponent)
    }

    /// Text tokens may carry alpha. WCAG is computed on what the eye sees, so composite the
    /// foreground over the backing before measuring either luminance.
    private func composite(_ foreground: NSColor, over background: NSColor) -> NSColor {
        guard let f = foreground.usingColorSpace(.sRGB), let b = background.usingColorSpace(.sRGB) else { return foreground }
        let a = f.alphaComponent
        return NSColor(srgbRed: f.redComponent * a + b.redComponent * (1 - a), green: f.greenComponent * a + b.greenComponent * (1 - a), blue: f.blueComponent * a + b.blueComponent * (1 - a), alpha: 1)
    }

    private func contrast(_ foreground: NSColor, _ background: NSColor) -> Double {
        let first = luminance(composite(foreground, over: background)), second = luminance(background)
        return (max(first, second) + 0.05) / (min(first, second) + 0.05)
    }

    func testTextLegendAndAxisTokensClearWCAGOnTheTranslucentPanel() {
        for appearance in [NSAppearance.Name.darkAqua, .aqua] {
            NSAppearance(named: appearance)!.performAsCurrentDrawingAppearance {
                let backing = DS.Color.panelSurfaceBacking
                for (name, token) in [("primary", DS.Color.label), ("secondary", DS.Color.secondaryLabel), ("tertiary", DS.Color.tertiaryLabel), ("muted", DS.Color.mutedLabel), ("axis", DS.Color.axisLabel)] {
                    XCTAssertGreaterThanOrEqual(contrast(token, backing), 4.5, "\(appearance): \(name) text needs WCAG AA contrast")
                }
            }
        }
    }

    /// A chart reads its label tokens from `ChartAppearance`, so the calibrated ink reaches every
    /// chart legend/axis without a second colour source.
    func testChartAppearanceCarriesTheCalibratedTokens() {
        NSAppearance(named: .darkAqua)!.performAsCurrentDrawingAppearance {
            let appearance = ChartAppearance.default
            XCTAssertEqual([appearance.secondaryLabel, appearance.tertiaryLabel, appearance.mutedLabel, appearance.axisLabel],
                           [DS.Color.secondaryLabel, DS.Color.tertiaryLabel, DS.Color.mutedLabel, DS.Color.axisLabel])
        }
    }

    func testHighContrastAppearanceBoostsBordersTracksAndSecondaryInk() throws {
        defer { DS.Color.increaseContrastOverride = nil }
        func resolve(_ color: NSColor, in name: NSAppearance.Name, highContrast: Bool) throws -> NSColor {
            DS.Color.increaseContrastOverride = highContrast
            return try XCTUnwrap(ChartsTestSupport.resolveColor(color, in: name))
        }
        let boostedTokens = [DS.Color.popupRule, DS.Color.ringTrack, DS.Color.dockTileRim, DS.Color.EdgeStripInk.onBlack.rim(lifted: false)]
        for appearance in [NSAppearance.Name.darkAqua, .aqua] {
            for token in boostedTokens {
                XCTAssertGreaterThan(try resolve(token, in: appearance, highContrast: true).alphaComponent, try resolve(token, in: appearance, highContrast: false).alphaComponent)
            }
            let backing = try resolve(DS.Color.panelSurfaceBacking, in: appearance, highContrast: false)
            XCTAssertGreaterThan(contrast(try resolve(DS.Color.secondaryLabel, in: appearance, highContrast: true), backing),
                                 contrast(try resolve(DS.Color.secondaryLabel, in: appearance, highContrast: false), backing))
        }
        let standardAqua = try XCTUnwrap(NSAppearance(named: .aqua))
        DS.Color.increaseContrastOverride = true
        XCTAssertTrue(DS.Color.isHighContrast(for: standardAqua))
        DS.Color.increaseContrastOverride = false
        XCTAssertFalse(DS.Color.isHighContrast(for: standardAqua))
        DS.Color.increaseContrastOverride = nil
        XCTAssertEqual(DS.Color.isHighContrast(for: standardAqua), NSWorkspace.shared.accessibilityDisplayShouldIncreaseContrast)
    }
}
