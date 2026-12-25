import AppKit
import os
import Stat3Model

public enum ColorTheme: String, CaseIterable, Codable, Sendable, PrefixedTitleKey {
    case reef       // Blue · red · teal · orange.
    case ember      // Red · orange · purple · teal.
    case aurora     // Indigo · pink · mint · orange — the default.
    case orchid     // Purple · pink · cyan · orange.
    case classic    // Blue · pink · teal · orange.
    case monochrome // Neutral ink only: four readable steps in both appearances.

    public static let titleKeyPrefix = "theme"
    public var descriptionKey: LocalizationKey { LocalizationKey(rawValue: "theme.description.\(rawValue)") }

    /// A theme picks one system colour per data role. Charts never name a colour.
    public func color(for role: ColorRole) -> NSColor {
        let (p0, p1, p2, p3): (NSColor, NSColor, NSColor, NSColor) = switch self {
        case .aurora: (.systemIndigo, .systemPink, .systemMint, .systemOrange)
        case .ember: (.systemRed, .systemOrange, .systemPurple, .systemTeal)
        case .reef: (.systemBlue, .systemRed, .systemTeal, .systemOrange)
        case .orchid: (.systemPurple, .systemPink, .systemCyan, .systemOrange)
        case .classic: (.systemBlue, .systemPink, .systemTeal, .systemOrange)
        case .monochrome: Self.monochromeColors
        }
        return switch role { case .primary: p0 case .secondary: p1 case .tertiary: p2 case .accent: p3 }
    }

    private static let monochromeColors: (NSColor, NSColor, NSColor, NSColor) = (
        monochromeStep(0.92, 0.16), monochromeStep(0.72, 0.38),
        monochromeStep(0.54, 0.56), monochromeStep(0.38, 0.72)
    )
    private static func monochromeStep(_ dark: CGFloat, _ light: CGFloat) -> NSColor {
        NSColor(name: nil) { NSColor(white: $0.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua ? dark : light, alpha: 1) }
    }
}

/// The only place in the app where colours and fonts are created.
@MainActor
public enum DS {
    public static var theme: ColorTheme = .aurora { didSet { onThemeChange?() } }
    /// How every instrument draws its marks; read at draw time so switches repaint live.
    public static var chartStyle: ChartStyle = .fineTicks { didSet { if chartStyle != oldValue { onChartStyleChange?() } } }
    public static var onThemeChange: (() -> Void)?
    public static var onChartStyleChange: (() -> Void)?

    @MainActor
    public enum Color {
        public static func data(_ role: ColorRole) -> NSColor { theme.color(for: role) }

        private nonisolated static let contrastOverride = OSAllocatedUnfairLock<Bool?>(initialState: nil)
        /// Test seam so contrast tokens can be verified without toggling system Accessibility.
        static var increaseContrastOverride: Bool? {
            get { contrastOverride.withLock { $0 } }
            set { contrastOverride.withLock { $0 = newValue } }
        }
        private nonisolated static let highContrastAppearances: Set<NSAppearance.Name> = [
            .accessibilityHighContrastAqua, .accessibilityHighContrastDarkAqua,
            .accessibilityHighContrastVibrantLight, .accessibilityHighContrastVibrantDark,
        ]
        private nonisolated static func isDark(_ appearance: NSAppearance) -> Bool {
            appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
        }
        public nonisolated static func isHighContrast(for appearance: NSAppearance) -> Bool {
            contrastOverride.withLock { $0 }
                ?? (NSWorkspace.shared.accessibilityDisplayShouldIncreaseContrast || highContrastAppearances.contains(appearance.name))
        }

        private static func dynamic(
            dark: @autoclosure @escaping @Sendable () -> NSColor, light: @autoclosure @escaping @Sendable () -> NSColor,
            hcDark: (@Sendable () -> NSColor)? = nil, hcLight: (@Sendable () -> NSColor)? = nil
        ) -> NSColor {
            NSColor(name: nil) { appearance in
                let darkMode = isDark(appearance)
                if isHighContrast(for: appearance), let override = darkMode ? hcDark : hcLight { return override() }
                return darkMode ? dark() : light()
            }
        }
        private static func neutral(dark: CGFloat, light: CGFloat, highContrastDark: CGFloat? = nil, highContrastLight: CGFloat? = nil) -> NSColor {
            NSColor(name: nil) { appearance in
                let hc = isHighContrast(for: appearance)
                let white = isDark(appearance) ? (hc ? highContrastDark ?? dark : dark) : (hc ? highContrastLight ?? light : light)
                return NSColor(white: white, alpha: 1)
            }
        }
        private static func tinted(_ base: NSColor, alpha: CGFloat, highContrastAlpha: CGFloat? = nil) -> NSColor {
            NSColor(name: nil) { base.withAlphaComponent(isHighContrast(for: $0) ? highContrastAlpha ?? alpha : alpha) }
        }
        private static func darkLabel(_ darkAlpha: CGFloat, light: @autoclosure @escaping @Sendable () -> NSColor) -> NSColor {
            dynamic(dark: NSColor.labelColor.withAlphaComponent(darkAlpha), light: light())
        }
        private static var inkCache: [UInt64: NSColor] = [:]

        public static func ink(_ alpha: CGFloat) -> NSColor {
            let clamped = alpha.isFinite ? min(1, max(0, alpha)) : 0
            let normalized = clamped == 0 ? 0 : clamped
            let key = Double(normalized).bitPattern
            if let cached = inkCache[key] { return cached }
            let color = NSColor(name: NSColor.Name("stat3.ink.\(normalized)")) { appearance in
                let effective = isHighContrast(for: appearance) ? min(1, max(normalized * 2.2, normalized + 0.14)) : normalized
                return NSColor(white: isDark(appearance) ? 1 : 0, alpha: effective)
            }
            if inkCache.count < 64 { inkCache[key] = color }
            return color
        }

        public static let label = NSColor.labelColor
        /// Calibrated neutral text steps meeting WCAG 2.1 AA against `panelSurfaceBacking`.
        public static let secondaryLabel = neutral(dark: 0.62, light: 0.32, highContrastDark: 0.84, highContrastLight: 0.16)
        public static let tertiaryLabel = neutral(dark: 0.60, light: 0.40, highContrastDark: 0.80, highContrastLight: 0.20)
        public static let mutedLabel = neutral(dark: 0.58, light: 0.38, highContrastDark: 0.78, highContrastLight: 0.20)
        public static let axisLabel = neutral(dark: 0.62, light: 0.40, highContrastDark: 0.82, highContrastLight: 0.20)
        /// Mid-tone backing used to verify contrast on translucent popups and detail sheets.
        public static let panelSurfaceBacking = neutral(dark: 0.1725, light: 0.925)

        // MARK: Seamless sheet
        public static let popupRule = ink(0.098), cardHoverFill = ink(0.055), hoverRule = neutral(dark: 0.85, light: 0.35, highContrastDark: 0.95, highContrastLight: 0.15)
        public static let hoverBoxRim = dynamic(dark: NSColor.white.withAlphaComponent(0.18), light: NSColor.clear, hcDark: { NSColor.white.withAlphaComponent(0.55) }, hcLight: { NSColor.black.withAlphaComponent(0.45) })
        /// Unlit ring track: dark ink so it never reads as a bright halo on dark popups.
        public static let ringTrack = dynamic(dark: NSColor(white: 0, alpha: 0.36), light: NSColor(white: 0, alpha: 0.10), hcDark: { NSColor(white: 0, alpha: 0.62) }, hcLight: { NSColor(white: 0, alpha: 0.28) })

        // MARK: Settings window
        public static let settingsGroupFill = darkLabel(0.03, light: .windowBackgroundColor), settingsNavigationTileFill = tinted(.controlAccentColor, alpha: 0.12)
        public static let controlAccent = NSColor.controlAccentColor, controlBackground = NSColor.controlBackgroundColor
        public static let settingsGroupRim = tinted(.labelColor, alpha: 0.12, highContrastAlpha: 0.35), settingsGroupHighlight = tinted(.white, alpha: 0.04, highContrastAlpha: 0.12)
        public static let settingsSidebarScrim = dynamic(dark: NSColor.black.withAlphaComponent(0.36), light: NSColor.black.withAlphaComponent(0.02))
        public static let settingsSidebarReducedBackground = tinted(.underPageBackgroundColor, alpha: 1)
        public static let settingsSidebarSelectedFill = darkLabel(0.10, light: NSColor.windowBackgroundColor.withAlphaComponent(0.96))
        public static let settingsSidebarSelectedRim = tinted(.labelColor, alpha: 0.08, highContrastAlpha: 0.30)
        public static let statusOn = NSColor.systemGreen, statusOff = NSColor.tertiaryLabelColor, libraryCategoryAllTint = NSColor.systemGray
        public static let overviewChipFill = tinted(.labelColor, alpha: 0.08)

        public static let settingsOverviewBackdropTop = darkLabel(0.065, light: .windowBackgroundColor)
        public static let settingsOverviewBackdropBottom = darkLabel(0.025, light: NSColor.underPageBackgroundColor.withAlphaComponent(0.55))
        public static let previewScreenTop = darkLabel(0.12, light: NSColor.underPageBackgroundColor.withAlphaComponent(0.72)), previewScreenBottom = darkLabel(0.06, light: .windowBackgroundColor)
        public static let previewMenuBarFill = tinted(.windowBackgroundColor, alpha: 0.72), previewMenuBarInk = tinted(.labelColor, alpha: 0.85)
        public static let previewDockShelfTop = darkLabel(0.13, light: NSColor.windowBackgroundColor.withAlphaComponent(0.94))
        public static let previewDockShelfBottom = darkLabel(0.065, light: NSColor.underPageBackgroundColor.withAlphaComponent(0.82))
        public static let previewDockRunningDot = tinted(.labelColor, alpha: 0.55)

        // MARK: Dock tile
        public static let dockTileFillTop = neutral(dark: 0.17, light: 1.0), dockTileFillBottom = neutral(dark: 0.07, light: 0.90)
        public static let dockTileRim = tinted(.labelColor, alpha: 0.10, highContrastAlpha: 0.35), dockTileTrack = tinted(.labelColor, alpha: 0.20, highContrastAlpha: 0.42), dockTileBed = tinted(.labelColor, alpha: 0.05, highContrastAlpha: 0.14)

        // MARK: Edge strip
        /// Edge strip ink: fixed light ink on the black resting backdrop, dynamic ink when pinned.
        @MainActor
        public enum EdgeStripInk {
            case onBlack, onSurface
            private static let onBlackValue = NSColor.white.withAlphaComponent(0.95)
            private static let onBlackSecondary = DS.Color.tinted(.white, alpha: 0.72, highContrastAlpha: 0.90)
            private static let onBlackTrack = DS.Color.tinted(.white, alpha: 0.30, highContrastAlpha: 0.48)

            public var value: NSColor { self == .onBlack ? Self.onBlackValue : DS.Color.label }
            public var secondary: NSColor { self == .onBlack ? Self.onBlackSecondary : DS.Color.secondaryLabel }
            public var track: NSColor { self == .onBlack ? Self.onBlackTrack : DS.Color.ringTrack }
            public func rim(lifted: Bool, flash: CGFloat = 0) -> NSColor {
                let t = min(1, max(0, flash))
                let (base, high, peak, color): (CGFloat, CGFloat, CGFloat, NSColor) = self == .onBlack
                    ? (lifted ? 0.30 : 0.14, lifted ? 0.50 : 0.32, 0.65, .white)
                    : (lifted ? 0.18 : 0.08, lifted ? 0.38 : 0.25, 0.45, .labelColor)
                return DS.Color.tinted(color, alpha: base + (peak - base) * t, highContrastAlpha: high + (peak - high) * t)
            }
        }

        public static let settingsWindowBackground = NSColor.underPageBackgroundColor, black = NSColor.black, onDarkInk = NSColor.white, schematicInk = NSColor.secondaryLabelColor
    }

    @MainActor
    public enum Font {
        private static func sans(_ size: CGFloat, _ weight: NSFont.Weight = .regular) -> NSFont { .systemFont(ofSize: size, weight: weight) }
        private static func digits(_ size: CGFloat, _ weight: NSFont.Weight = .medium) -> NSFont { .monospacedDigitSystemFont(ofSize: size, weight: weight) }

        public static let cardTitle: NSFont = sans(13, .semibold)
        public static let value: NSFont = digits(22)
        public static let caption: NSFont = sans(10)
        public static let menuBar: NSFont = digits(9)
        public static let menuBarArrow: NSFont = sans(7, .semibold)
        public static func ringValue(size: CGFloat) -> NSFont { digits(size, .light) }
        public static func scaled(_ font: NSFont, to size: CGFloat) -> NSFont { NSFont(descriptor: font.fontDescriptor, size: size) ?? font }
        public static let sensorDialValue: NSFont = digits(17)
        public static let unitDialValue: NSFont = digits(15)
        public static let sensorRingCaption: NSFont = sans(10, .medium)
        public static let sensorRingDetail: NSFont = digits(9, .regular)
        private static let diskRingSmall: NSFont = digits(8), diskRingRegular: NSFont = digits(11)
        public static func diskRingValue(digits count: Int) -> NSFont { count >= 3 ? diskRingSmall : diskRingRegular }
        public static let control: NSFont = sans(11)
        public static let code: NSFont = .monospacedSystemFont(ofSize: 10, weight: .regular)
        public static let body: NSFont = sans(12)
        public static let bodySemibold: NSFont = sans(12, .semibold)
        public static let blockLegendValue: NSFont = digits(12)
        public static let largeValue: NSFont = digits(19)
        public static let memoryRingValue: NSFont = digits(24)
        public static let sectionHeader: NSFont = sans(11, .semibold)
        public static let coreBarLabel: NSFont = sans(7.5, .medium)
        public static let headerReading: NSFont = digits(14, .semibold)
        public static let headerDetail: NSFont = digits(11)
        public static let listRow: NSFont = sans(13)
        public static let processValue: NSFont = digits(11, .regular)
        public static let settingsPageTitle: NSFont = sans(22, .semibold)
        public static let settingsGroup: NSFont = sans(15, .semibold)
        public static func dockTileValue(height: CGFloat) -> NSFont { digits(max(9, height * 0.255), .semibold) }
        public static func dockTileUnit(height: CGFloat) -> NSFont { digits(max(7, height * 0.135)) }
        public static func dockTileLabel(height: CGFloat) -> NSFont { sans(max(6.5, height * 0.085), .medium) }
        public static func dockTileDualValue(height: CGFloat) -> NSFont { digits(max(9, height * 0.155), .semibold) }
        public static func dockTileDualLabel(height: CGFloat) -> NSFont { sans(max(6.5, height * 0.09), .medium) }
        public static let edgeStripValue: NSFont = digits(11, .semibold)
        public static let edgeStripLabel: NSFont = sans(8.5, .medium)
        public static let edgeStripCaption: NSFont = .preferredFont(forTextStyle: .caption2)
        public static let note: NSFont = .preferredFont(forTextStyle: .caption1)
    }

    public enum Metrics {
        // MARK: Popup shell & seamless sheet
        public static let cardCornerRadius: CGFloat = 10, popupCardGap: CGFloat = 4, cardSpacing: CGFloat = 0
        public static let popupInset: CGFloat = 12, popupWidth: CGFloat = 301, blockContentWidth: CGFloat = popupWidth - popupInset * 2
        public static let toolbarHeight: CGFloat = 33, popupRemoveBadgeSize: CGFloat = 16, popupRemoveBadgeInset: CGFloat = 6, popupEditCardSpacing: CGFloat = 5

        // MARK: Control library
        public static let libraryWidth: CGFloat = 640, libraryHeight: CGFloat = 788, libraryInset: CGFloat = 18
        public static let librarySidebarWidth: CGFloat = 200, libraryGlyphBox: CGFloat = 52

        // MARK: Second-level module panels
        public static func modulePanelWidth(_ module: PopupModule) -> CGFloat {
            switch module { case .disk, .network, .sensors: 301 case .memory: 270 case .cpu, .gpu, .power: 272 }
        }
        public static let moduleTrendViewportHeight: CGFloat = 156, moduleTrendViewportGap: CGFloat = 8, popupNavHeaderHeight: CGFloat = 36
        public static let popupDetailWidth: CGFloat = 340, powerBatteryRowHeight: CGFloat = 16, powerBatteryRowGap: CGFloat = 6, batteryGlyphWidth: CGFloat = 15
        public static let sectionTopPadding: CGFloat = 8, powerFlowSectionHeight: CGFloat = 194, powerFlowHeight: CGFloat = 120
        public static let powerFlowBarWidth: CGFloat = 7, powerFlowGap: CGFloat = 6, powerFlowLabelSpacing: CGFloat = 18
        public static let diskBarsHeight: CGFloat = 60, readoutSectionPadding: CGFloat = 4, readoutLineHeight: CGFloat = 17, readoutGaugeSize: CGFloat = 12
        public static let coreBarHeight: CGFloat = 44, coreBarGap: CGFloat = 3, coreClusterGap: CGFloat = 7
        public static let coreBarLabelHeight: CGFloat = 11, coreBarSectionPadding: CGFloat = 8.5, legendLineHeight: CGFloat = 14

        // MARK: Third-level history & shared chart geometry
        public static let historyTotalsHeight: CGFloat = 25, historyTotalsBottomMargin: CGFloat = 8, historyPlotInset: CGFloat = 16
        public static let historyTimeGutter: CGFloat = 12, historyLegendHeight: CGFloat = 15.5, historyLegendGap: CGFloat = 7, hoverBoxInset: CGFloat = 2
        public static let barPitch: CGFloat = 3.04, usageTimelineColumns = max(1, Int(blockContentWidth / barPitch)), barWidthRatio: CGFloat = 0.658
        public static let largeRing: CGFloat = 96, sensorRing: CGFloat = 72, diskRing: CGFloat = 30, legendDot: CGFloat = 9, activityDot: CGFloat = 8

        // MARK: Settings window
        public static let settingsContentMaxWidth: CGFloat = 640, settingsRowHeight: CGFloat = 44, settingsRowLabelInset: CGFloat = 14
        public static let settingsGroupRadius: CGFloat = 10, settingsGroupGap: CGFloat = 24, settingsThemePreviewHeight: CGFloat = 196

        // MARK: Dock tile
        public static let dockTileSize: CGFloat = 128, dockTileBounds = NSRect(x: 0, y: 0, width: dockTileSize, height: dockTileSize)
        public static let dockIconPlateInset: CGFloat = 12.5, dockIconBarAreaHeight: CGFloat = 34, dockIconValueTopInset: CGFloat = 17

        // MARK: Edge strip
        public static let edgeStripRailThickness: CGFloat = 28, edgeStripRailLength: CGFloat = 106, edgeStripMiniRingMax: CGFloat = 14
        public static let edgeStripThickness: CGFloat = 64, edgeStripRing: CGFloat = 44, edgeStripRingGap: CGFloat = 22
        public static let edgeStripLift: CGFloat = 8, edgeStripItemHeight: CGFloat = 79
        public static func edgeStripLength(items: Int) -> CGFloat {
            let count = CGFloat(max(1, items))
            return 90 + edgeStripItemHeight * count + edgeStripRingGap * max(0, count - 1)
        }
    }
}
