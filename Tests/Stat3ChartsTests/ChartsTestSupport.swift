import AppKit
import XCTest
@testable import Stat3Charts
import Stat3Model

/// Shared offscreen rendering, RGBA pixel inspection, and series fixture helpers for `Stat3ChartsTests`.
enum ChartsTestSupport {
    static let referenceDate = Date(timeIntervalSince1970: 1_700_000_000)

    /// Folds a clock offset in degrees into `0..<360`.
    static func position(_ degrees: CGFloat) -> CGFloat {
        let wrapped = degrees.truncatingRemainder(dividingBy: 360)
        return wrapped < 0 ? wrapped + 360 : wrapped
    }

    static func series(
        _ points: [ChartPoint], source: SourceID = "local", resource: ResourceID = "host",
        name: MetricName = BuiltinMetrics.cpuUtilization.name, title: DisplayText = .literal("Series"),
        format: MetricFormat = .ratio(fractionDigits: 0), role: ColorRole = .primary,
        freshness: Freshness? = nil, expectedInterval: TimeInterval? = 2
    ) -> ChartSeries {
        ChartSeries(
            key: SeriesKey(metric: MetricIdentity(source: source, resource: resource, name: name)),
            display: MetricDisplay(title: title, format: format, role: role), points: points, latest: points.last,
            freshness: freshness ?? .fresh(receivedAt: points.last?.timestamp ?? referenceDate), expectedInterval: expectedInterval
        )
    }

    /// Raw sRGB 8-bit premultiplied RGBA buffer for fast pixel checks without per-pixel `NSColor` bridging.
    struct PixelGrid {
        let width: Int, height: Int, scale: CGFloat, bytes: [UInt8]

        @inline(__always) func rgba(x: Int, y: Int) -> (r: Int, g: Int, b: Int, a: Int) {
            let i = (y * width + x) * 4
            return (Int(bytes[i]), Int(bytes[i + 1]), Int(bytes[i + 2]), Int(bytes[i + 3]))
        }
        /// True for opaque-ish red ink in sRGB (premultiplied or straight, matching `r > 0.6, g < 0.4, b < 0.4`).
        @inline(__always) func isRed(x: Int, y: Int, minAlpha: Int = 102, maxGreenRatio: Double = 0.4) -> Bool {
            let p = rgba(x: x, y: y)
            guard p.a > minAlpha else { return false }
            let a = Double(p.a)
            return Double(p.r) > a * 0.6 && Double(p.g) < a * maxGreenRatio && Double(p.b) < a * 0.4
        }
        @inline(__always) func hasAlpha(x: Int, y: Int, threshold: Int = 90) -> Bool { rgba(x: x, y: y).a > threshold }
        func countPixels(x: Range<Int>, y: Range<Int>, where predicate: (Int, Int) -> Bool) -> Int {
            y.reduce(0) { sum, py in sum + x.count { px in predicate(px, py) } }
        }
    }

    @MainActor
    final class DrawingProbeView: NSView {
        private let flippedHost: Bool, render: @MainActor (NSRect, Bool) -> Void
        init(frame: NSRect = .zero, isFlipped: Bool = false, draw: @escaping @MainActor (NSRect, Bool) -> Void) {
            (self.flippedHost, self.render) = (isFlipped, draw)
            super.init(frame: frame)
        }
        @available(*, unavailable) required init?(coder: NSCoder) { fatalError("DrawingProbeView is created in code") }
        override var isFlipped: Bool { flippedHost }
        override func draw(_ dirtyRect: NSRect) { render(bounds, isFlipped) }
    }

    @MainActor
    static func resolveColor(_ color: NSColor, in appearance: NSAppearance.Name) -> NSColor? {
        var resolved: NSColor?
        NSAppearance(named: appearance)?.performAsCurrentDrawingAppearance { resolved = color.usingColorSpace(.sRGB) }
        return resolved
    }

    @MainActor
    static func renderBitmap(_ view: NSView, appearance: NSAppearance.Name = .aqua) -> NSBitmapImageRep? {
        view.appearance = NSAppearance(named: appearance)
        guard let rep = view.bitmapImageRepForCachingDisplay(in: view.bounds) else { return nil }
        view.cacheDisplay(in: view.bounds, to: rep)
        return rep
    }

    @MainActor
    static func rasterizeRGBA(_ view: NSView, appearance: NSAppearance.Name = .aqua) -> PixelGrid? {
        guard let rep = renderBitmap(view, appearance: appearance), let cgImage = rep.cgImage,
              let srgb = CGColorSpace(name: CGColorSpace.sRGB) else { return nil }
        let width = rep.pixelsWide, height = rep.pixelsHigh
        var bytes = [UInt8](repeating: 0, count: width * height * 4)
        let ok = bytes.withUnsafeMutableBytes { buf -> Bool in
            guard let ctx = CGContext(data: buf.baseAddress, width: width, height: height, bitsPerComponent: 8,
                                      bytesPerRow: width * 4, space: srgb, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return false }
            ctx.draw(cgImage, in: CGRect(x: 0, y: 0, width: width, height: height))
            return true
        }
        return ok ? PixelGrid(width: width, height: height, scale: view.bounds.width > 0 ? CGFloat(width) / view.bounds.width : 1, bytes: bytes) : nil
    }
}
