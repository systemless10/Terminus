import CoreText
import Foundation
import QuartzCore
import SwiftUI
import UIKit

// MARK: - Native CoreAnimation Clock Model & Store

enum NativeDateStyle: String, Codable, CaseIterable, Identifiable {
    case japanese
    case english

    var id: String { rawValue }

    var label: String {
        switch self {
        case .japanese: return "12月28日 · MON"
        case .english: return "MON · DEC 28"
        }
    }
}

struct NativeClockConfig: Codable, Equatable {
    var enabled: Bool = true
    /// Normalized screen center X (0..1). Defaults to Kotone v10 bottom-left lockup.
    var x: Double = 0.369
    /// Normalized screen center Y (0..1). Defaults to Kotone v10 bottom-dock row.
    var y: Double = 0.889
    /// Visual scale multiplier (1.0 = ~61 pt = 184 px @3x).
    var scale: Double = 1.0
    /// Upward tilt angle in degrees (+14.8 tilts upward left-to-right like キミとセミブルー).
    var tiltDegrees: Double = 0.0
    var fillHex: String = "#416AF8"
    var rimHex: String = "#2240B4"
    var showDroplets: Bool = true
    var showDate: Bool = true
    var dateStyle: NativeDateStyle = .japanese
    var use24Hour: Bool = false

    static let kotonePreset = NativeClockConfig()

    var fillUIColor: UIColor { UIColor(driftHex: fillHex) ?? UIColor(red: 65/255, green: 106/255, blue: 248/255, alpha: 1) }
    var rimUIColor: UIColor { UIColor(driftHex: rimHex) ?? UIColor(red: 34/255, green: 64/255, blue: 180/255, alpha: 1) }
}

@MainActor
final class WidgetStore: ObservableObject {
    static let shared = WidgetStore()

    @Published var config: NativeClockConfig {
        didSet { save() }
    }

    private let manifestURL: URL

    /// Compatibility shim used by WallpaperPreviewSheet in content_view.swift.
    var enabledWidgets: [String] {
        config.enabled ? ["native.clock"] : []
    }

    private init() {
        let docs = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
        let dir = docs.appendingPathComponent("Widgets", isDirectory: true)
        manifestURL = dir.appendingPathComponent("native_clock.json")
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        if let data = try? Data(contentsOf: manifestURL),
           let decoded = try? JSONDecoder().decode(NativeClockConfig.self, from: data) {
            config = decoded
        } else {
            config = .kotonePreset
        }
    }

    private func save() {
        if let data = try? JSONEncoder().encode(config) {
            try? data.write(to: manifestURL, options: .atomic)
        }
    }

    func resetToKotonePreset() {
        config = .kotonePreset
    }
}

// MARK: - Hex Color Helpers

extension UIColor {
    convenience init?(driftHex: String) {
        var cleaned = driftHex.trimmingCharacters(in: .whitespacesAndNewlines)
        if cleaned.hasPrefix("#") { cleaned.removeFirst() }
        guard cleaned.count == 6, let val = UInt64(cleaned, radix: 16) else { return nil }
        let r = CGFloat((val >> 16) & 0xFF) / 255.0
        let g = CGFloat((val >> 8) & 0xFF) / 255.0
        let b = CGFloat(val & 0xFF) / 255.0
        self.init(red: r, green: g, blue: b, alpha: 1.0)
    }

    var driftHexString: String {
        var r: CGFloat = 0, g: CGFloat = 0, b: CGFloat = 0, a: CGFloat = 0
        guard getRed(&r, green: &g, blue: &b, alpha: &a) else { return "#416AF8" }
        return String(format: "#%02X%02X%02X",
                      Int(round(min(max(r, 0), 1) * 255)),
                      Int(round(min(max(g, 0), 1) * 255)),
                      Int(round(min(max(b, 0), 1) * 255)))
    }
}

// MARK: - Bundled Font Loader (CoreText variable weight support)

private enum DriftFonts {
    private static let quicksandCG: CGFont? = loadBundledCGFont("Quicksand", ext: "ttf")
    private static let zenMaruCG: CGFont? = loadBundledCGFont("ZenMaruGothic-Bold", ext: "ttf")

    private static func loadBundledCGFont(_ name: String, ext: String) -> CGFont? {
        guard let url = Bundle.main.url(forResource: name, withExtension: ext),
              let provider = CGDataProvider(url: url as CFURL),
              let font = CGFont(provider) else { return nil }
        return font
    }

    /// Quicksand variable font at SemiBold tube weight (620), matching the
    /// exact stroke weight of the wallpaper's キミとセミブルー lettering.
    static func quicksandTube(size: CGFloat, weight: Double = 620.0) -> CTFont {
        if let cg = quicksandCG {
            let base = CTFontCreateWithGraphicsFont(cg, size, nil, nil)
            // 'wght' four-char code = 0x77676874
            let axisKey = NSNumber(value: 0x77676874 as UInt32)
            let attrs: [CFString: Any] = [
                kCTFontVariationAttribute: [axisKey: NSNumber(value: weight)]
            ]
            let desc = CTFontDescriptorCreateWithAttributes(attrs as CFDictionary)
            return CTFontCreateCopyWithAttributes(base, size, nil, desc)
        }
        let sys = UIFont.systemFont(ofSize: size, weight: .semibold)
        if let rounded = sys.fontDescriptor.withDesign(.rounded) {
            return UIFont(descriptor: rounded, size: size) as CTFont
        }
        return sys as CTFont
    }

    static func zenMaruBold(size: CGFloat) -> CTFont {
        if let cg = zenMaruCG {
            return CTFontCreateWithGraphicsFont(cg, size, nil, nil)
        }
        let sys = UIFont.systemFont(ofSize: size, weight: .bold)
        if let rounded = sys.fontDescriptor.withDesign(.rounded) {
            return UIFont(descriptor: rounded, size: size) as CTFont
        }
        return sys as CTFont
    }
}

// MARK: - Native CoreAnimation Sprite Renderer & Archive Builder

enum NativeClockRenderer {

    private static func makeLine(_ text: String, font: CTFont, tracking: CGFloat) -> CTLine {
        let attrs: [NSAttributedString.Key: Any] = [
            .font: font,
            .kern: tracking,
            NSAttributedString.Key(kCTForegroundColorFromContextAttributeName as String): true,
        ]
        let attrStr = NSAttributedString(string: text, attributes: attrs)
        return CTLineCreateWithAttributedString(attrStr)
    }

    private static func drawOutlinedLine(_ line: CTLine,
                                         in ctx: CGContext,
                                         originX: CGFloat,
                                         baselineYFromBottom: CGFloat,
                                         fill: UIColor,
                                         rim: UIColor,
                                         rimWidth: CGFloat) {
        // Pass 1: Rounded outer rim stroke (2x width; fill covers inner half).
        ctx.setLineJoin(.round)
        ctx.setLineCap(.round)
        ctx.setLineWidth(rimWidth * 2.0)
        ctx.setStrokeColor(rim.cgColor)
        ctx.setTextDrawingMode(.stroke)
        ctx.textPosition = CGPoint(x: originX, y: baselineYFromBottom)
        CTLineDraw(line, ctx)

        // Pass 2: Crisp solid fill directly on top (zero fuzzy glow).
        ctx.setFillColor(fill.cgColor)
        ctx.setTextDrawingMode(.fill)
        ctx.textPosition = CGPoint(x: originX, y: baselineYFromBottom)
        CTLineDraw(line, ctx)
    }

    private static func drawDropletPair(in ctx: CGContext,
                                        x: CGFloat,
                                        y: CGFloat,
                                        rBig: CGFloat,
                                        angleDeg: CGFloat,
                                        fill: UIColor,
                                        rim: UIColor,
                                        rimWidth: CGFloat) {
        let rad = angleDeg * .pi / 180.0
        let dist = rBig * 2.3
        let rSm = rBig * 0.46
        let sx = x + cos(rad) * dist
        let sy = y + sin(rad) * dist

        let rects = [
            CGRect(x: x - rBig, y: y - rBig, width: rBig * 2, height: rBig * 2),
            CGRect(x: sx - rSm, y: sy - rSm, width: rSm * 2, height: rSm * 2),
        ]
        ctx.setLineWidth(rimWidth * 2.0)
        ctx.setStrokeColor(rim.cgColor)
        for r in rects { ctx.strokeEllipse(in: r) }
        ctx.setFillColor(fill.cgColor)
        for r in rects { ctx.fillEllipse(in: r) }
    }

    private static func renderTextSprite(_ text: String,
                                         font: CTFont,
                                         tracking: CGFloat,
                                         size: CGSize,
                                         scale: CGFloat,
                                         align: NSTextAlignment,
                                         verticalOffset: CGFloat = 0,
                                         fill: UIColor,
                                         rim: UIColor,
                                         rimWidth: CGFloat) -> UIImage {
        let fmt = UIGraphicsImageRendererFormat()
        fmt.scale = scale
        fmt.opaque = false
        let renderer = UIGraphicsImageRenderer(size: size, format: fmt)
        return renderer.image { uiCtx in
            let ctx = uiCtx.cgContext
            ctx.saveGState()
            ctx.translateBy(x: 0, y: size.height)
            ctx.scaleBy(x: 1, y: -1)
            ctx.textMatrix = .identity

            let line = makeLine(text, font: font, tracking: tracking)
            var ascent: CGFloat = 0
            var descent: CGFloat = 0
            var leading: CGFloat = 0
            let lineW = CGFloat(CTLineGetTypographicBounds(line, &ascent, &descent, &leading))
            let capH = CTFontGetCapHeight(font)

            let originX: CGFloat
            switch align {
            case .right:
                originX = size.width - lineW - rimWidth - 3.0
            case .left:
                originX = rimWidth + 3.0
            default:
                originX = (size.width - lineW) / 2.0
            }
            // Center cap height vertically inside sprite box.
            let baselineY = (size.height - capH) / 2.0 - verticalOffset
            drawOutlinedLine(line, in: ctx, originX: originX,
                             baselineYFromBottom: baselineY,
                             fill: fill, rim: rim, rimWidth: rimWidth)
            ctx.restoreGState()
        }
    }

    private static func renderStaticColonAndDroplets(clockFont: CTFont,
                                                     boxSize: CGSize,
                                                     clockCenterY: CGFloat,
                                                     colonCenterX: CGFloat,
                                                     clockHalfW: CGFloat,
                                                     scale: CGFloat,
                                                     showDroplets: Bool,
                                                     fill: UIColor,
                                                     rim: UIColor,
                                                     rimWidth: CGFloat,
                                                     sizeMult: CGFloat) -> UIImage {
        let fmt = UIGraphicsImageRendererFormat()
        fmt.scale = scale
        fmt.opaque = false
        let renderer = UIGraphicsImageRenderer(size: boxSize, format: fmt)
        return renderer.image { uiCtx in
            let ctx = uiCtx.cgContext
            // Draw droplets in standard UIKit top-down coordinates first.
            if showDroplets {
                let lx = colonCenterX - clockHalfW
                let rx = colonCenterX + clockHalfW
                let s = sizeMult
                drawDropletPair(in: ctx, x: lx - 8 * s, y: clockCenterY - 19 * s,
                                rBig: 3.1 * s, angleDeg: -142,
                                fill: fill, rim: rim, rimWidth: rimWidth)
                drawDropletPair(in: ctx, x: rx + 8 * s, y: clockCenterY - 19 * s,
                                rBig: 2.9 * s, angleDeg: -32,
                                fill: fill, rim: rim, rimWidth: rimWidth)
                drawDropletPair(in: ctx, x: lx - 5 * s, y: clockCenterY + 20 * s,
                                rBig: 2.5 * s, angleDeg: 152,
                                fill: fill, rim: rim, rimWidth: rimWidth)
            }

            // Draw optically centered ":" in flipped CoreText coordinates.
            ctx.saveGState()
            ctx.translateBy(x: 0, y: boxSize.height)
            ctx.scaleBy(x: 1, y: -1)
            ctx.textMatrix = .identity

            let line = makeLine(":", font: clockFont, tracking: 0)
            let lineW = CGFloat(CTLineGetTypographicBounds(line, nil, nil, nil))
            let capH = CTFontGetCapHeight(clockFont)
            let originX = colonCenterX - lineW / 2.0
            // Raise colon slightly (~5.5% of font size) for optical balance.
            let colonLift = CTFontGetSize(clockFont) * 0.055
            let baselineY = (boxSize.height - clockCenterY) - capH / 2.0 + colonLift
            drawOutlinedLine(line, in: ctx, originX: originX,
                             baselineYFromBottom: baselineY,
                             fill: fill, rim: rim, rimWidth: rimWidth)
            ctx.restoreGState()
        }
    }

    static func formatDate(_ date: Date, style: NativeDateStyle) -> String {
        let cal = Calendar.current
        let comps = cal.dateComponents([.month, .day, .weekday], from: date)
        let m = comps.month ?? 1
        let d = comps.day ?? 1
        let weekdays = ["SUN", "MON", "TUE", "WED", "THU", "FRI", "SAT"]
        let wd = weekdays[max(0, min(6, (comps.weekday ?? 1) - 1))]
        switch style {
        case .japanese:
            return "\(m)月\(d)日 · \(wd)"
        case .english:
            let months = ["JAN", "FEB", "MAR", "APR", "MAY", "JUN",
                          "JUL", "AUG", "SEP", "OCT", "NOV", "DEC"]
            let mon = months[max(0, min(11, m - 1))]
            return "\(wd) · \(mon) \(d)"
        }
    }

    /// Creates a live preview image of the configured clock at the current time.
    static func renderLivePreviewImage(config: NativeClockConfig,
                                       now: Date = Date(),
                                       scale: CGFloat = UIScreen.main.scale) -> UIImage {
        let s = CGFloat(config.scale)
        let clockSize = 61.3 * s
        let dateSize = 13.3 * s
        let boxSize = CGSize(width: 210 * s, height: 112 * s)
        let clockCenterY = 44 * s
        let clockFont = DriftFonts.quicksandTube(size: clockSize, weight: 620)
        let dateFont = DriftFonts.zenMaruBold(size: dateSize)
        let fill = config.fillUIColor
        let rim = config.rimUIColor
        let clockRim = max(1.1, 1.65 * s)
        let dateRim = max(0.75, 1.0 * s)

        let cal = Calendar.current
        let comps = cal.dateComponents([.hour, .minute], from: now)
        let rawH = comps.hour ?? 10
        let rawM = comps.minute ?? 42
        let hStr: String
        if config.use24Hour {
            hStr = String(format: "%02d", rawH)
        } else {
            let h12 = rawH % 12
            hStr = "\(h12 == 0 ? 12 : h12)"
        }
        let m1Str = "\(rawM / 10)"
        let m0Str = "\(rawM % 10)"

        let colonX = boxSize.width * 0.5
        let digitH = clockSize * 1.15
        let hourW = clockSize * 1.28
        let minW = clockSize * 0.68
        let colonGap = clockSize * 0.14

        let staticImg = renderStaticColonAndDroplets(
            clockFont: clockFont, boxSize: boxSize, clockCenterY: clockCenterY,
            colonCenterX: colonX, clockHalfW: clockSize * 1.24, scale: scale,
            showDroplets: config.showDroplets, fill: fill, rim: rim,
            rimWidth: clockRim, sizeMult: s
        )
        let hImg = renderTextSprite(hStr, font: clockFont, tracking: -1.3 * s,
                                    size: CGSize(width: hourW, height: digitH),
                                    scale: scale, align: .right,
                                    fill: fill, rim: rim, rimWidth: clockRim)
        let m1Img = renderTextSprite(m1Str, font: clockFont, tracking: 0,
                                     size: CGSize(width: minW, height: digitH),
                                     scale: scale, align: .center,
                                     fill: fill, rim: rim, rimWidth: clockRim)
        let m0Img = renderTextSprite(m0Str, font: clockFont, tracking: 0,
                                     size: CGSize(width: minW, height: digitH),
                                     scale: scale, align: .center,
                                     fill: fill, rim: rim, rimWidth: clockRim)

        let fmt = UIGraphicsImageRendererFormat()
        fmt.scale = scale
        fmt.opaque = false
        let renderer = UIGraphicsImageRenderer(size: boxSize, format: fmt)
        return renderer.image { _ in
            staticImg.draw(in: CGRect(origin: .zero, size: boxSize))
            hImg.draw(in: CGRect(x: colonX - colonGap - hourW,
                                 y: clockCenterY - digitH / 2.0,
                                 width: hourW, height: digitH))
            let mStep = clockSize * 0.57
            m1Img.draw(in: CGRect(x: colonX + colonGap - (minW - mStep) / 2.0,
                                  y: clockCenterY - digitH / 2.0,
                                  width: minW, height: digitH))
            m0Img.draw(in: CGRect(x: colonX + colonGap + mStep - (minW - mStep) / 2.0,
                                  y: clockCenterY - digitH / 2.0,
                                  width: minW, height: digitH))
            if config.showDate {
                let dStr = formatDate(now, style: config.dateStyle)
                let dBox = CGSize(width: boxSize.width, height: 26 * s)
                let dImg = renderTextSprite(dStr, font: dateFont, tracking: 0.85 * s,
                                            size: dBox, scale: scale, align: .center,
                                            fill: fill, rim: rim, rimWidth: dateRim)
                dImg.draw(in: CGRect(x: 0, y: clockCenterY + 41 * s - dBox.height / 2.0,
                                     width: dBox.width, height: dBox.height))
            }
        }
    }

    private static func makeDiscreteAnimation(duration: CFTimeInterval,
                                              elapsedInCycle: CFTimeInterval,
                                              nowMedia: CFTimeInterval) -> CAKeyframeAnimation {
        let anim = CAKeyframeAnimation(keyPath: "contents")
        anim.calculationMode = .discrete
        anim.duration = duration
        anim.repeatCount = .greatestFiniteMagnitude
        anim.isRemovedOnCompletion = false
        anim.fillMode = .both

        // Anchor animation to absolute CACurrentMediaTime() so transfer delay
        // between Drift and SpringBoard introduces zero clock drift.
        if nowMedia > elapsedInCycle + 1.0 {
            anim.beginTime = nowMedia - elapsedInCycle
            anim.timeOffset = 0
        } else {
            anim.beginTime = 0.001
            anim.timeOffset = elapsedInCycle - nowMedia + 0.001
        }
        return anim
    }

    /// Builds the NSKeyedArchiver binary payload (widget.caar) containing:
    /// - Mini-dock layout insets & icon scale (for SBDockIconListView 2x2 mode)
    /// - Native CALayer tree + CAKeyframeAnimations + 3x UIImage sprites (zero WebKit)
    static func writeArchive(to url: URL,
                             config: NativeClockConfig,
                             includeClock: Bool,
                             miniDock2x2: Bool,
                             screenBounds: CGRect = UIScreen.main.bounds,
                             screenScale: CGFloat = UIScreen.main.scale) throws {
        let screenW = screenBounds.width
        let screenH = screenBounds.height

        // 2x2 mini-dock insets matching v10 bottom-right lockup (~x=750..1000 px on 1206w).
        let leftInset = round(screenW * 0.622)
        let rightInset = round(screenW * 0.171)
        let miniInsets = UIEdgeInsets(top: 2, left: leftInset, bottom: 14, right: rightInset)

        let payload = NSMutableDictionary()
        payload["miniDockInsets"] = NSValue(uiEdgeInsets: miniInsets)
        payload["miniDockScale"] = NSNumber(value: 0.64 as Double)
        payload["normalDockScale"] = NSNumber(value: 1.0 as Double)

        if includeClock {
            let s = CGFloat(config.scale)
            let clockSize = 61.3 * s
            let dateSize = 13.3 * s
            let boxSize = CGSize(width: 210 * s, height: 112 * s)
            let clockCenterY = 44 * s
            let clockFont = DriftFonts.quicksandTube(size: clockSize, weight: 620)
            let dateFont = DriftFonts.zenMaruBold(size: dateSize)
            let fill = config.fillUIColor
            let rim = config.rimUIColor
            let clockRim = max(1.1, 1.65 * s)
            let dateRim = max(0.75, 1.0 * s)

            let rootLayer = CALayer()
            rootLayer.name = "DriftWidgetLayer"
            rootLayer.bounds = CGRect(origin: .zero, size: boxSize)
            rootLayer.position = CGPoint(x: CGFloat(config.x) * screenW,
                                         y: CGFloat(config.y) * screenH)
            rootLayer.contentsScale = screenScale
            rootLayer.allowsEdgeAntialiasing = true
            if abs(config.tiltDegrees) > 0.05 {
                // Negative Z-rotation in UIKit coordinates tilts upward left-to-right.
                let rad = CGFloat(-config.tiltDegrees * .pi / 180.0)
                rootLayer.transform = CATransform3DMakeRotation(rad, 0, 0, 1)
            }

            let colonX = boxSize.width * 0.5
            let digitH = clockSize * 1.15
            let hourW = clockSize * 1.28
            let minW = clockSize * 0.68
            let colonGap = clockSize * 0.14
            let mStep = clockSize * 0.57

            // 1. Static colon + droplets layer
            let staticLayer = CALayer()
            staticLayer.frame = CGRect(origin: .zero, size: boxSize)
            staticLayer.contentsScale = screenScale
            staticLayer.contentsGravity = .resizeAspect
            staticLayer.allowsEdgeAntialiasing = true
            rootLayer.addSublayer(staticLayer)

            let staticImg = renderStaticColonAndDroplets(
                clockFont: clockFont, boxSize: boxSize, clockCenterY: clockCenterY,
                colonCenterX: colonX, clockHalfW: clockSize * 1.24, scale: screenScale,
                showDroplets: config.showDroplets, fill: fill, rim: rim,
                rimWidth: clockRim, sizeMult: s
            )

            // 2. Compute exact local time relative to today's local midnight
            let now = Date()
            let nowMedia = CACurrentMediaTime()
            let cal = Calendar.current
            let comps = cal.dateComponents([.hour, .minute, .second, .nanosecond], from: now)
            let hSec: Double = Double(comps.hour ?? 0) * 3600.0
            let mSec: Double = Double(comps.minute ?? 0) * 60.0
            let sSec: Double = Double(comps.second ?? 0)
            let nsSec: Double = Double(comps.nanosecond ?? 0) / 1_000_000_000.0
            let secSinceMidnight: Double = hSec + mSec + sSec + nsSec

            // 3. Hours layer (12 frames for 12h, 24 frames for 24h)
            let hoursLayer = CALayer()
            hoursLayer.frame = CGRect(x: colonX - colonGap - hourW,
                                      y: clockCenterY - digitH / 2.0,
                                      width: hourW, height: digitH)
            hoursLayer.contentsScale = screenScale
            hoursLayer.contentsGravity = .resizeAspect
            hoursLayer.allowsEdgeAntialiasing = true
            rootLayer.addSublayer(hoursLayer)

            let hourLabels: [String] = config.use24Hour
                ? (0..<24).map { String(format: "%02d", $0) }
                : ["12", "1", "2", "3", "4", "5", "6", "7", "8", "9", "10", "11"]
            let hourImages = hourLabels.map {
                renderTextSprite($0, font: clockFont, tracking: -1.3 * s,
                                 size: CGSize(width: hourW, height: digitH),
                                 scale: screenScale, align: .right,
                                 fill: fill, rim: rim, rimWidth: clockRim)
            }
            let hourDuration: CFTimeInterval = config.use24Hour ? 86400.0 : 43200.0
            let hourAnim = makeDiscreteAnimation(
                duration: hourDuration,
                elapsedInCycle: secSinceMidnight.truncatingRemainder(dividingBy: hourDuration),
                nowMedia: nowMedia
            )

            // 4. Minutes tens layer (0..5, 3600s cycle)
            let minTensLayer = CALayer()
            minTensLayer.frame = CGRect(x: colonX + colonGap - (minW - mStep) / 2.0,
                                        y: clockCenterY - digitH / 2.0,
                                        width: minW, height: digitH)
            minTensLayer.contentsScale = screenScale
            minTensLayer.contentsGravity = .resizeAspect
            minTensLayer.allowsEdgeAntialiasing = true
            rootLayer.addSublayer(minTensLayer)

            let minTensImages = (0..<6).map {
                renderTextSprite("\($0)", font: clockFont, tracking: 0,
                                 size: CGSize(width: minW, height: digitH),
                                 scale: screenScale, align: .center,
                                 fill: fill, rim: rim, rimWidth: clockRim)
            }
            let minTensAnim = makeDiscreteAnimation(
                duration: 3600.0,
                elapsedInCycle: secSinceMidnight.truncatingRemainder(dividingBy: 3600.0),
                nowMedia: nowMedia
            )

            // 5. Minutes ones layer (0..9, 600s cycle)
            let minOnesLayer = CALayer()
            minOnesLayer.frame = CGRect(x: colonX + colonGap + mStep - (minW - mStep) / 2.0,
                                        y: clockCenterY - digitH / 2.0,
                                        width: minW, height: digitH)
            minOnesLayer.contentsScale = screenScale
            minOnesLayer.contentsGravity = .resizeAspect
            minOnesLayer.allowsEdgeAntialiasing = true
            rootLayer.addSublayer(minOnesLayer)

            let minOnesImages = (0..<10).map {
                renderTextSprite("\($0)", font: clockFont, tracking: 0,
                                 size: CGSize(width: minW, height: digitH),
                                 scale: screenScale, align: .center,
                                 fill: fill, rim: rim, rimWidth: clockRim)
            }
            let minOnesAnim = makeDiscreteAnimation(
                duration: 600.0,
                elapsedInCycle: secSinceMidnight.truncatingRemainder(dividingBy: 600.0),
                nowMedia: nowMedia
            )

            var animEntries: [[String: Any]] = [
                ["layer": hoursLayer, "key": "drift.h", "anim": hourAnim, "images": hourImages],
                ["layer": minTensLayer, "key": "drift.m1", "anim": minTensAnim, "images": minTensImages],
                ["layer": minOnesLayer, "key": "drift.m0", "anim": minOnesAnim, "images": minOnesImages],
            ]

            // 6. Optional 14-day rolling date layer (advances automatically at midnight!)
            if config.showDate {
                let dBox = CGSize(width: boxSize.width, height: 26 * s)
                let dateLayer = CALayer()
                dateLayer.frame = CGRect(x: 0, y: clockCenterY + 41 * s - dBox.height / 2.0,
                                         width: dBox.width, height: dBox.height)
                dateLayer.contentsScale = screenScale
                dateLayer.contentsGravity = .resizeAspect
                dateLayer.allowsEdgeAntialiasing = true
                rootLayer.addSublayer(dateLayer)

                let startOfToday = cal.startOfDay(for: now)
                let dayCount = 14
                let dateImages: [UIImage] = (0..<dayCount).map { offset in
                    let day = cal.date(byAdding: .day, value: offset, to: startOfToday) ?? now
                    let label = formatDate(day, style: config.dateStyle)
                    return renderTextSprite(label, font: dateFont, tracking: 0.85 * s,
                                            size: dBox, scale: screenScale, align: .center,
                                            fill: fill, rim: rim, rimWidth: dateRim)
                }
                let dateAnim = makeDiscreteAnimation(
                    duration: Double(dayCount) * 86400.0,
                    elapsedInCycle: secSinceMidnight,
                    nowMedia: nowMedia
                )
                animEntries.append([
                    "layer": dateLayer,
                    "key": "drift.d",
                    "anim": dateAnim,
                    "images": dateImages,
                ])
            }

            payload["root"] = rootLayer
            payload["static"] = [
                ["layer": staticLayer, "image": staticImg]
            ]
            payload["anims"] = animEntries
        }

        let archiver = NSKeyedArchiver(requiringSecureCoding: false)
        archiver.encode(payload, forKey: "driftPayload")
        archiver.finishEncoding()
        try archiver.encodedData.write(to: url, options: .atomic)
    }
}

// MARK: - Applying Wallpaper + Native Widget + Dock Options Together

@MainActor
enum BackdropApplier {
    static func apply(wallpaper: LocalWallpaper,
                      includeWidgets: Bool,
                      hideDockPill: Bool = UserDefaults.standard.bool(forKey: "drift_hide_dock_pill"),
                      widgetsAboveIcons: Bool = UserDefaults.standard.bool(forKey: "drift_widgets_above_icons"),
                      miniDock2x2: Bool = UserDefaults.standard.bool(forKey: "drift_mini_dock_2x2"),
                      onPhase: @escaping (DemoPhase) -> Void) {
        FrameCatalogueService.shared.clearMemoryCaches()
        let config = WidgetStore.shared.config
        let wantClock = includeWidgets && config.enabled
        var archivePath = ""

        if wantClock || miniDock2x2 {
            let url = FileManager.default.temporaryDirectory
                .appendingPathComponent("drift-widget.caar")
            do {
                try NativeClockRenderer.writeArchive(
                    to: url,
                    config: config,
                    includeClock: wantClock,
                    miniDock2x2: miniDock2x2
                )
                archivePath = url.path
            } catch {
                NSLog("[Drift] Failed to build native widget archive: %@", error.localizedDescription)
            }
        }

        RemoteCallRunSetup(wallpaper.playbackURL.path,
                           archivePath,
                           hideDockPill,
                           widgetsAboveIcons,
                           miniDock2x2) { phase in
            onPhase(phase)
        }
    }
}

// MARK: - Widgets Tab UI

private enum WidgetApplyPhase: Int {
    case idle = 0
    case kaslr = 1
    case exploit = 2
    case find = 3
    case remote = 4
    case done = 5
    case failed = 6
    case remote2 = 7
    case remote3 = 8
    case findBridge = 9
    case findAttach = 10
    case findVerify = 11
    case findSession = 12

    var isRunning: Bool {
        switch self {
        case .kaslr, .exploit, .find, .findBridge, .findAttach,
             .findVerify, .findSession, .remote, .remote2, .remote3:
            return true
        case .idle, .done, .failed: return false
        }
    }

    var statusText: String {
        switch self {
        case .idle: return ""
        case .kaslr: return "Defeating kASLR…"
        case .exploit: return "Running kernel exploit…"
        case .find: return "Locating SpringBoard…"
        case .findBridge: return "Preparing kernel bridge…"
        case .findAttach: return "Attaching to SpringBoard…"
        case .findVerify: return "Verifying SpringBoard access…"
        case .findSession: return "Opening fast transfer session…"
        case .remote: return "Transferring setup (1/3)…"
        case .remote2: return "Saving in SpringBoard (2/3)…"
        case .remote3: return "Installing native overlay (3/3)…"
        case .done: return "Home Screen setup applied"
        case .failed: return "Failed — reboot and try again"
        }
    }
}

struct WidgetsTabView: View {
    @ObservedObject var store: WidgetStore
    @ObservedObject var library: WallpaperLibraryStore
    let onShowLogs: () -> Void

    @State private var applyPhase: WidgetApplyPhase = .idle
    @State private var dragStartPosition: CGPoint?
    @State private var previewImage: UIImage?
    @State private var errorMessage: String?

    @AppStorage("drift_hide_dock_pill") private var hideDockPill = true
    @AppStorage("drift_mini_dock_2x2") private var miniDock2x2 = true
    @AppStorage("drift_widgets_above_icons") private var widgetsAboveIcons = false

    private var previewWallpaper: LocalWallpaper? {
        if let active = library.wallpapers.first(where: { $0.id == library.activeWallpaperID }) {
            return active
        }
        return library.wallpapers.first(where: { $0.source == .bundled }) ?? library.wallpapers.first
    }

    private var fillColorBinding: Binding<Color> {
        Binding(
            get: { Color(uiColor: store.config.fillUIColor) },
            set: { store.config.fillHex = UIColor($0).driftHexString }
        )
    }

    private var rimColorBinding: Binding<Color> {
        Binding(
            get: { Color(uiColor: store.config.rimUIColor) },
            set: { store.config.rimHex = UIColor($0).driftHexString }
        )
    }

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 20) {
                    previewSection
                    optionsSection
                    if applyPhase == .failed {
                        failedSection
                    } else {
                        applyButtonSection
                    }
                    styleSection
                }
                .padding(.horizontal, 16)
                .padding(.top, 8)
                .padding(.bottom, 32)
            }
            .background(Color(uiColor: .systemBackground))
            .navigationTitle("Widgets")
            .navigationBarTitleDisplayMode(.large)
            .toolbar {
                ToolbarItem(placement: .navigationBarLeading) {
                    Button(action: onShowLogs) {
                        Image(systemName: "doc.text")
                            .foregroundStyle(.secondary)
                    }
                    .accessibilityLabel("Logs")
                }
                ToolbarItem(placement: .navigationBarTrailing) {
                    Button("Reset") {
                        store.resetToKotonePreset()
                    }
                    .font(.subheadline.weight(.medium))
                }
            }
            .alert("Widget Error", isPresented: Binding(
                get: { errorMessage != nil },
                set: { if !$0 { errorMessage = nil } }
            )) {
                Button("OK", role: .cancel) {}
            } message: {
                Text(errorMessage ?? "")
            }
            .onAppear {
                library.reload()
                refreshPreviewImage()
            }
            .onChange(of: store.config) { _ in
                refreshPreviewImage()
            }
        }
    }

    private func refreshPreviewImage() {
        previewImage = NativeClockRenderer.renderLivePreviewImage(config: store.config)
    }

    private var previewSection: some View {
        let screenW = max(UIScreen.main.bounds.width, 390)
        let screenH = max(UIScreen.main.bounds.height, 844)
        let previewW: CGFloat = 236
        let previewH: CGFloat = previewW * (screenH / screenW)
        let ratio = previewW / screenW

        return VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text("Live Preview · Drag Clock to Move")
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(.secondary)
                Spacer()
                if let wallpaper = previewWallpaper {
                    Text(wallpaper.name)
                        .font(.caption)
                        .foregroundStyle(.tertiary)
                        .lineLimit(1)
                }
            }

            HStack {
                Spacer()
                ZStack {
                    Color.black
                    if applyPhase.isRunning {
                        VStack(spacing: 10) {
                            ProgressView().tint(.white)
                            Text(applyPhase.statusText)
                                .font(.caption)
                                .foregroundStyle(.white.opacity(0.85))
                                .multilineTextAlignment(.center)
                                .padding(.horizontal, 12)
                        }
                    } else {
                        if let wallpaper = previewWallpaper {
                            LoopingVideoView(url: wallpaper.playbackURL, isPlaying: !applyPhase.isRunning)
                        }

                        // Visual guide showing where the native 2x2 mini-dock sits on the bottom-right.
                        if miniDock2x2 {
                            miniDockPreviewGuide(previewW: previewW, previewH: previewH)
                                .allowsHitTesting(false)
                        }

                        if store.config.enabled, let img = previewImage {
                            let boxW = 210 * CGFloat(store.config.scale) * ratio
                            let boxH = 112 * CGFloat(store.config.scale) * ratio
                            Image(uiImage: img)
                                .resizable()
                                .interpolation(.high)
                                .frame(width: boxW, height: boxH)
                                .rotationEffect(.degrees(-store.config.tiltDegrees))
                                .position(
                                    x: CGFloat(store.config.x) * previewW,
                                    y: CGFloat(store.config.y) * previewH
                                )
                                .gesture(
                                    DragGesture()
                                        .onChanged { value in
                                            if dragStartPosition == nil {
                                                dragStartPosition = CGPoint(x: store.config.x, y: store.config.y)
                                            }
                                            guard let start = dragStartPosition else { return }
                                            let nx = start.x + Double(value.translation.width / previewW)
                                            let ny = start.y + Double(value.translation.height / previewH)
                                            store.config.x = min(max(nx, 0.12), 0.88)
                                            store.config.y = min(max(ny, 0.08), 0.94)
                                        }
                                        .onEnded { _ in
                                            dragStartPosition = nil
                                        }
                                )
                        }
                    }
                }
                .frame(width: previewW, height: previewH)
                .clipShape(RoundedRectangle(cornerRadius: 34, style: .continuous))
                .overlay(
                    RoundedRectangle(cornerRadius: 34, style: .continuous)
                        .strokeBorder(.white.opacity(0.16), lineWidth: 1)
                )
                .shadow(color: .black.opacity(0.35), radius: 18, y: 8)
                Spacer()
            }
        }
    }

    private func miniDockPreviewGuide(previewW: CGFloat, previewH: CGFloat) -> some View {
        let iconS = previewW * (114.0 / 1206.0)
        let gap = previewW * (22.0 / 1206.0)
        let cx = previewW * (875.0 / 1206.0)
        let cy = previewH * (2354.0 / 2622.0)
        let colors: [Color] = [
            Color(red: 52/255, green: 199/255, blue: 89/255),
            Color(red: 45/255, green: 136/255, blue: 255/255),
            Color(red: 250/255, green: 58/255, blue: 92/255),
            Color(red: 88/255, green: 101/255, blue: 242/255),
        ]
        return VStack(spacing: gap) {
            HStack(spacing: gap) {
                RoundedRectangle(cornerRadius: iconS * 0.25, style: .continuous)
                    .fill(colors[0].opacity(0.85))
                    .frame(width: iconS, height: iconS)
                RoundedRectangle(cornerRadius: iconS * 0.25, style: .continuous)
                    .fill(colors[1].opacity(0.85))
                    .frame(width: iconS, height: iconS)
            }
            HStack(spacing: gap) {
                RoundedRectangle(cornerRadius: iconS * 0.25, style: .continuous)
                    .fill(colors[2].opacity(0.85))
                    .frame(width: iconS, height: iconS)
                RoundedRectangle(cornerRadius: iconS * 0.25, style: .continuous)
                    .fill(colors[3].opacity(0.85))
                    .frame(width: iconS, height: iconS)
            }
        }
        .position(x: cx, y: cy)
    }

    private var optionsSection: some View {
        VStack(spacing: 0) {
            Toggle(isOn: $store.config.enabled) {
                VStack(alignment: .leading, spacing: 2) {
                    Text("Native Clock Widget")
                        .font(.body.weight(.medium))
                    Text("Zero-WebKit CoreAnimation clock & date (0% background CPU).")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 12)

            Divider().padding(.leading, 14)

            Toggle(isOn: $hideDockPill) {
                VStack(alignment: .leading, spacing: 2) {
                    Text("Hide Dock Pill")
                        .font(.body.weight(.medium))
                    Text("Hides the frosted dock platter while keeping dock icons tappable.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 12)

            Divider().padding(.leading, 14)

            Toggle(isOn: $miniDock2x2) {
                VStack(alignment: .leading, spacing: 2) {
                    Text("2×2 Mini-Dock (Bottom Right)")
                        .font(.body.weight(.medium))
                    Text("Reshapes your 4 real iOS dock apps into a compact 2×2 grid — inherits Liquid Glass & native animations.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 12)

            Divider().padding(.leading, 14)

            Toggle(isOn: $widgetsAboveIcons) {
                VStack(alignment: .leading, spacing: 2) {
                    Text("Clock Above Icons")
                        .font(.body.weight(.medium))
                    Text("Off keeps the clock behind app icons and above the video wallpaper.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 12)
        }
        .background(Color(uiColor: .secondarySystemGroupedBackground),
                    in: RoundedRectangle(cornerRadius: 16, style: .continuous))
    }

    private var styleSection: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("Clock Style")
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(.secondary)

            VStack(spacing: 14) {
                // Tilt slider + quick-snap angle presets
                VStack(alignment: .leading, spacing: 6) {
                    HStack {
                        Text("Tilt Angle")
                            .font(.subheadline.weight(.medium))
                        Spacer()
                        Text(String(format: "%.1f°", store.config.tiltDegrees))
                            .font(.caption.monospacedDigit())
                            .foregroundStyle(.secondary)
                    }
                    Slider(value: $store.config.tiltDegrees, in: -20...20, step: 0.5)
                    HStack(spacing: 8) {
                        let presets: [(deg: Double, title: String)] = [
                            (0.0, "0° Straight"), (4.5, "4.5°"), (14.8, "14.8° Match")
                        ]
                        ForEach(presets, id: \.deg) { preset in
                            Button(preset.title) {
                                store.config.tiltDegrees = preset.deg
                            }
                            .font(.caption.weight(.semibold))
                            .padding(.horizontal, 10)
                            .padding(.vertical, 5)
                            .background(
                                abs(store.config.tiltDegrees - preset.deg) < 0.3
                                ? Color.accentColor.opacity(0.25)
                                : Color(uiColor: .tertiarySystemFill),
                                in: Capsule()
                            )
                        }
                        Spacer()
                    }
                }

                Divider()

                // Scale slider
                VStack(alignment: .leading, spacing: 6) {
                    HStack {
                        Text("Size")
                            .font(.subheadline.weight(.medium))
                        Spacer()
                        Text(String(format: "%.2f×", store.config.scale))
                            .font(.caption.monospacedDigit())
                            .foregroundStyle(.secondary)
                    }
                    Slider(value: $store.config.scale, in: 0.65...1.45, step: 0.05)
                }

                Divider()

                // Fill & Rim colors
                ColorPicker("Text Color", selection: fillColorBinding, supportsOpacity: false)
                    .font(.subheadline.weight(.medium))
                ColorPicker("Outline Color", selection: rimColorBinding, supportsOpacity: false)
                    .font(.subheadline.weight(.medium))

                Divider()

                Toggle("Splash Droplets", isOn: $store.config.showDroplets)
                    .font(.subheadline.weight(.medium))
                Toggle("Show Date", isOn: $store.config.showDate)
                    .font(.subheadline.weight(.medium))
                if store.config.showDate {
                    Picker("Date Format", selection: $store.config.dateStyle) {
                        ForEach(NativeDateStyle.allCases) { style in
                            Text(style.label).tag(style)
                        }
                    }
                    .pickerStyle(.segmented)
                }
                Toggle("24-Hour Clock", isOn: $store.config.use24Hour)
                    .font(.subheadline.weight(.medium))
            }
            .padding(14)
            .background(Color(uiColor: .secondarySystemGroupedBackground),
                        in: RoundedRectangle(cornerRadius: 16, style: .continuous))
        }
    }

    private var applyButtonSection: some View {
        Button(action: applySetup) {
            HStack(spacing: 8) {
                if applyPhase.isRunning {
                    ProgressView().tint(.black)
                }
                Text(applyPhase.isRunning ? applyPhase.statusText : "Apply Home Screen Setup")
                    .font(.headline)
            }
            .frame(maxWidth: .infinity)
            .padding(.vertical, 15)
            .background(Color.white, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
            .foregroundStyle(.black)
        }
        .disabled(applyPhase.isRunning || previewWallpaper == nil)
    }

    private var failedSection: some View {
        VStack(spacing: 10) {
            Text(applyPhase.statusText)
                .font(.footnote.weight(.medium))
                .foregroundStyle(.red)
            Button("View Logs", action: onShowLogs)
                .font(.subheadline.weight(.semibold))
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 12)
        .background(Color(uiColor: .secondarySystemGroupedBackground),
                    in: RoundedRectangle(cornerRadius: 14, style: .continuous))
    }

    private func applySetup() {
        guard !applyPhase.isRunning, let wallpaper = previewWallpaper else { return }
        applyPhase = .kaslr
        UIApplication.shared.isIdleTimerDisabled = true

        BackdropApplier.apply(
            wallpaper: wallpaper,
            includeWidgets: store.config.enabled,
            hideDockPill: hideDockPill,
            widgetsAboveIcons: widgetsAboveIcons,
            miniDock2x2: miniDock2x2
        ) { newPhase in
            DispatchQueue.main.async {
                guard let mapped = WidgetApplyPhase(rawValue: Int(newPhase.rawValue)) else { return }
                applyPhase = mapped
                if mapped == .failed {
                    UIApplication.shared.isIdleTimerDisabled = false
                } else if mapped == .done {
                    library.activeWallpaperID = wallpaper.id
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.9) {
                        UIApplication.shared.perform(NSSelectorFromString("suspend"))
                        DispatchQueue.main.asyncAfter(deadline: .now() + 0.45) {
                            exit(0)
                        }
                    }
                }
            }
        }
    }
}
