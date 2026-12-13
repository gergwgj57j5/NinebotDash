// Copyright (c) 2026 Fancy (zyfzsi) <https://github.com/zyfzsi/NinebotDash>
// SPDX-License-Identifier: GPL-3.0-only
// Licensed under the GNU General Public License v3.0 with additional terms under Section 7 (see NOTICE).

import Foundation

// MARK: - Cross-Platform DashCanvas Primitives (Swift Source-of-Truth <-> Kotlin Twin)
//
// All theme files under `Sources/NinebotDashCore/Themes/` (except this file) are automatically
// transpiled to Android Kotlin by `Tools/sync_themes.py`.
// Theme files MUST only use types & helpers declared here and `TelemetrySnapshot` fields,
// with `Double` coordinates and zero CoreGraphics/CoreText/UIKit APIs.

public let DASH_WIDTH: Double = 848.0
public let DASH_HEIGHT: Double = 480.0
public let DASH_PI: Double = 3.141592653589793

public let NINEBOT_TOP_BAR = DashRect(x: 0.0, y: 0.0, width: 848.0, height: 44.0)
public let NINEBOT_RIGHT_BOX = DashRect(x: 642.0, y: 44.0, width: 202.0, height: 216.0)
public let NINEBOT_LEFT_NAV_BOX = DashRect(x: 4.0, y: 44.0, width: 202.0, height: 216.0)

public struct DashColor: Equatable, Sendable {
    public let r: Double
    public let g: Double
    public let b: Double
    public let a: Double

    public init(r: Double, g: Double, b: Double, a: Double = 1.0) {
        self.r = r
        self.g = g
        self.b = b
        self.a = a
    }
}

public struct DashPoint: Equatable, Sendable {
    public let x: Double
    public let y: Double

    public init(x: Double, y: Double) {
        self.x = x
        self.y = y
    }
}

public struct DashRect: Equatable, Sendable {
    public let x: Double
    public let y: Double
    public let width: Double
    public let height: Double

    public init(x: Double, y: Double, width: Double, height: Double) {
        self.x = x
        self.y = y
        self.width = width
        self.height = height
    }

    public var minX: Double { x }
    public var minY: Double { y }
    public var maxX: Double { x + width }
    public var maxY: Double { y + height }
    public var midX: Double { x + width * 0.5 }
    public var midY: Double { y + height * 0.5 }

    public func insetBy(dx: Double, dy: Double) -> DashRect {
        DashRect(x: x + dx, y: y + dy, width: width - dx * 2.0, height: height - dy * 2.0)
    }
}

/// Primary placement of a vehicle dashboard's native floating overlay card (if any).
public enum KeepoutAnchor: String, Equatable, Sendable, Hashable {
    case none
    case topRight
    case topLeft
    case bottomRight
    case bottomLeft
}

/// Hardware screen resolution, physical size, and native firmware overlay keep-out topology.
/// Enables a single theme source file to reflow and auto-scale across arbitrary vehicle models.
public struct DashScreenProfile: Equatable, Sendable {
    public let id: String
    public let displayName: String
    public let width: Double
    public let height: Double
    public let physicalInches: Double
    public let topInset: Double
    public let bottomInset: Double
    public let leftInset: Double
    public let rightInset: Double
    public let floatingAnchor: KeepoutAnchor
    public let floatingKeepout: DashRect?
    public let extraKeepouts: [DashRect]
    public let brand: DashboardBrand?
    public let screenSize: DashboardScreenSize?
    /// HiDPI rasterization scale for local phone rendering (`1.0` for all vehicle casting profiles).
    public let backingScale: Double

    public var normalizedBackingScale: Double {
        (backingScale.isFinite && backingScale > 0.0) ? min(3.0, max(1.0, backingScale)) : 1.0
    }

    public var backingPixelWidth: Int {
        max(64, Int(((width * normalizedBackingScale) / 2.0).rounded()) * 2)
    }

    public var backingPixelHeight: Int {
        max(64, Int(((height * normalizedBackingScale) / 2.0).rounded()) * 2)
    }

    public init(
        id: String,
        displayName: String,
        width: Double,
        height: Double,
        physicalInches: Double,
        topInset: Double = 0.0,
        bottomInset: Double = 0.0,
        leftInset: Double = 0.0,
        rightInset: Double = 0.0,
        floatingAnchor: KeepoutAnchor = .none,
        floatingKeepout: DashRect? = nil,
        extraKeepouts: [DashRect] = [],
        brand: DashboardBrand? = nil,
        screenSize: DashboardScreenSize? = nil,
        backingScale: Double = 1.0
    ) {
        self.id = id
        self.displayName = displayName
        self.width = width
        self.height = height
        self.physicalInches = physicalInches
        self.topInset = topInset
        self.bottomInset = bottomInset
        self.leftInset = leftInset
        self.rightInset = rightInset
        self.floatingAnchor = floatingAnchor
        self.floatingKeepout = floatingKeepout
        self.extraKeepouts = extraKeepouts
        self.brand = brand
        self.screenSize = screenSize
        self.backingScale = (backingScale.isFinite && backingScale > 0.0) ? min(3.0, max(1.0, backingScale)) : 1.0
    }

    /// Returns whether this screen topology is covered by a theme's declared `ThemeCompatibility`.
    public func isCoveredBy(_ compatibility: ThemeCompatibility) -> Bool {
        let brandOK: Bool
        if let b = brand {
            brandOK = compatibility.supports(brand: b)
        } else {
            brandOK = compatibility.supportsAllBrands
        }
        let sizeOK: Bool
        if let sz = screenSize {
            sizeOK = compatibility.supports(screen: sz)
        } else {
            sizeOK = compatibility.supportsAllScreens
        }
        return brandOK && sizeOK
    }

    /// Reference Ninebot 5-inch TFT (`848x480`, top status bar `0..44` + upper-right floating box `642..844 x 44..260`).
    public static let fiveInch = DashScreenProfile(
        id: "5inch",
        displayName: "九号 5 寸 (848×480)",
        width: 848.0,
        height: 480.0,
        physicalInches: 5.0,
        topInset: 44.0,
        floatingAnchor: .topRight,
        floatingKeepout: NINEBOT_RIGHT_BOX,
        brand: .ninebot,
        screenSize: .fiveInch
    )

    /// Compact Ninebot 4.3-inch TFT (`480x272`, proportional top bar & upper-right keepout).
    public static let fourThreeInch = DashScreenProfile(
        id: "4.3inch",
        displayName: "九号 4.3 寸 (480×272)",
        width: 480.0,
        height: 272.0,
        physicalInches: 4.3,
        topInset: 28.0,
        floatingAnchor: .topRight,
        floatingKeepout: DashRect(x: 348.0, y: 28.0, width: 130.0, height: 124.0),
        brand: .ninebot,
        screenSize: .fourThreeInch
    )

    /// Widescreen Ninebot 7-inch TFT (`1024x600`, proportional top bar & upper-right keepout).
    public static let sevenInch = DashScreenProfile(
        id: "7inch",
        displayName: "九号 7 寸 (1024×600)",
        width: 1024.0,
        height: 600.0,
        physicalInches: 7.0,
        topInset: 58.0,
        floatingAnchor: .topRight,
        floatingKeepout: DashRect(x: 744.0, y: 58.0, width: 276.0, height: 274.0),
        brand: .ninebot,
        screenSize: .sevenInch
    )

    /// ZEEHO 6.2-inch TFT (`1024x480`, full-canvas profile for temporary casting tests without Ninebot keepouts).
    public static let zeehoSixTwoInch = DashScreenProfile(
        id: "zeeho_6.2inch",
        displayName: "极核 6.2 寸 (1024×480)",
        width: 1024.0,
        height: 480.0,
        physicalInches: 6.2,
        topInset: 0.0,
        floatingAnchor: .none,
        floatingKeepout: nil,
        brand: .zeeho,
        screenSize: .sixTwoInch
    )

    /// ZEEHO AE3 5-inch TFT (`1600x770`, native full-canvas responsive layout without 6.2" top-bar crop).
    public static let zeehoAE3FiveInch = DashScreenProfile(
        id: "zeeho_ae3",
        displayName: "极核 AE3 5 寸 (1600×770)",
        width: 1600.0,
        height: 770.0,
        physicalInches: 5.0,
        topInset: 0.0,
        floatingAnchor: .none,
        floatingKeepout: nil,
        brand: .zeeho,
        screenSize: .sixTwoInch
    )

    /// Yadea (雅迪) 5-inch TFT (`800x480`, native full-canvas because the dashboard draws its own chrome).
    public static let yadeaFiveInch = DashScreenProfile(
        id: "yadea_5inch",
        displayName: "雅迪 5 寸 (800×480)",
        width: 800.0,
        height: 480.0,
        physicalInches: 5.0,
        topInset: 0.0,
        floatingAnchor: .none,
        floatingKeepout: nil,
        brand: .ninebot,
        screenSize: .fiveInch
    )

    /// Future-model topology preset: Widescreen full-canvas with top status bar only (zero floating card, e.g. ZEEHO pre-adaptation).
    public static let cleanFullScreen = DashScreenProfile(
        id: "clean_full",
        displayName: "全宽无悬浮框 / 极核预适配 (1024×600)",
        width: 1024.0,
        height: 600.0,
        physicalInches: 7.0,
        topInset: 36.0,
        floatingAnchor: .none,
        floatingKeepout: nil,
        brand: .zeeho,
        screenSize: .sevenInch
    )

    /// Future-model topology preset: Upper-left native card + bottom status dock (`960x540`),
    /// exercising automatic left->right navigation mirroring and bottom dock avoidance.
    public static let topLeftKeepout = DashScreenProfile(
        id: "top_left_dock",
        displayName: "左上遮挡+底栏 (960×540)",
        width: 960.0,
        height: 540.0,
        physicalInches: 6.0,
        topInset: 44.0,
        bottomInset: 34.0,
        floatingAnchor: .topLeft,
        floatingKeepout: DashRect(x: 4.0, y: 44.0, width: 248.0, height: 236.0)
    )

    /// Future-model topology preset: Lower-right native card (`960x540`).
    public static let bottomRightKeepout = DashScreenProfile(
        id: "bottom_right_card",
        displayName: "右下遮挡 (960×540)",
        width: 960.0,
        height: 540.0,
        physicalInches: 6.0,
        topInset: 44.0,
        floatingAnchor: .bottomRight,
        floatingKeepout: DashRect(x: 704.0, y: 312.0, width: 252.0, height: 224.0)
    )

    /// Future-model topology preset: Ultra-wide bar with left/right native edge bars (`1024x420`).
    public static let ultraWideSideBar = DashScreenProfile(
        id: "wide_sidebar",
        displayName: "超宽双侧栏 (1024×420)",
        width: 1024.0,
        height: 420.0,
        physicalInches: 6.5,
        topInset: 36.0,
        leftInset: 48.0,
        rightInset: 48.0,
        floatingAnchor: .none,
        floatingKeepout: nil
    )

    /// Full-screen landscape phone dashboard preset (zero vehicle overlay keepouts;
    /// dynamically adapts canvas width and safe-area margins to the mounted phone screen).
    /// When `targetPixelHeight` exceeds the `540` logical height, `backingScale` scales vector
    /// rasterization up to native screen sharpness (capped at 1440px height) with zero layout drift.
    public static func phoneFullScreen(
        aspectRatio: Double = 16.0 / 9.0,
        leftSafeFraction: Double = 0.0,
        rightSafeFraction: Double = 0.0,
        topSafeFraction: Double = 0.0,
        bottomSafeFraction: Double = 0.0,
        targetPixelHeight: Double? = nil
    ) -> DashScreenProfile {
        let safeAspect = aspectRatio.isFinite ? aspectRatio : (16.0 / 9.0)
        let clampedAspect = min(2.25, max(1.55, safeAspect))
        let baseH = 540.0
        let evenW = max(840.0, floor((baseH * clampedAspect) / 2.0 + 0.5) * 2.0)
        let lFrac = min(0.085, max(0.0, leftSafeFraction.isFinite ? leftSafeFraction : 0.0))
        let rFrac = min(0.085, max(0.0, rightSafeFraction.isFinite ? rightSafeFraction : 0.0))
        let tFrac = min(0.05, max(0.0, topSafeFraction.isFinite ? topSafeFraction : 0.0))
        let bFrac = min(0.06, max(0.0, bottomSafeFraction.isFinite ? bottomSafeFraction : 0.0))
        let leftInset = max(12.0, floor(evenW * lFrac + 0.5))
        let rightInset = max(12.0, floor(evenW * rFrac + 0.5))
        let topInset = max(8.0, floor(baseH * tFrac + 0.5))
        let bottomInset = max(10.0, floor(baseH * bFrac + 0.5))
        let maxPhonePixelH = 1440.0
        let resolvedScale: Double
        if let targetH = targetPixelHeight, targetH.isFinite, targetH > baseH {
            resolvedScale = min(maxPhonePixelH, targetH) / baseH
        } else {
            resolvedScale = 1.0
        }
        let pixW = max(64, Int(((evenW * resolvedScale) / 2.0).rounded()) * 2)
        let pixH = max(64, Int(((baseH * resolvedScale) / 2.0).rounded()) * 2)
        return DashScreenProfile(
            id: "phone_full",
            displayName: "手机全屏仪表 (\(pixW)×\(pixH))",
            width: evenW,
            height: baseH,
            physicalInches: 6.1,
            topInset: topInset,
            bottomInset: bottomInset,
            leftInset: leftInset,
            rightInset: rightInset,
            floatingAnchor: .none,
            floatingKeepout: nil,
            backingScale: resolvedScale
        )
    }

    public static let allPreviewProfiles: [DashScreenProfile] = [
        .fiveInch,
        .fourThreeInch,
        .sevenInch,
        .zeehoSixTwoInch,
        .zeehoAE3FiveInch,
        .yadeaFiveInch,
        .cleanFullScreen,
        .topLeftKeepout,
        .bottomRightKeepout,
        .ultraWideSideBar
    ]

    public static func fromKey(_ raw: String?) -> DashScreenProfile? {
        guard let k = raw?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(), !k.isEmpty else {
            return nil
        }
        switch k {
        case "5inch", "5", "848x480": return .fiveInch
        case "4.3inch", "4.3", "480x272": return .fourThreeInch
        case "7inch", "7", "1024x600": return .sevenInch
        case "zeeho6.2inch", "zeeho_6.2inch", "zeeho62", "6.2inch", "6.2", "1024x480": return .zeehoSixTwoInch
        case "zeehoae3", "zeeho_ae3", "ae3", "1600x770": return .zeehoAE3FiveInch
        case "yadea5inch", "yadea_5inch", "yadea", "800x480", "800x384": return .yadeaFiveInch
        case "clean", "clean_full", "fullscreen", "zeeho": return .cleanFullScreen
        case "phone", "phone_full", "phone_fullscreen": return .phoneFullScreen()
        case "topleft", "top_left", "top_left_dock": return .topLeftKeepout
        case "bottomright", "bottom_right", "bottom_right_card": return .bottomRightKeepout
        case "wide", "wide_sidebar", "ultrawide": return .ultraWideSideBar
        default: return allPreviewProfiles.first { $0.id == k }
        }
    }
}

public enum DashFontWeight: String, Sendable, Hashable {
    case medium
    case semibold
    case bold
    case heavy
}

public enum DashFontDesign: String, Sendable, Hashable {
    case standard
    case mecha
    case serifOS
}

public enum DashTextAlign: String, Sendable, Hashable {
    case left
    case center
    case right
}

public enum DashLineCap: String, Sendable, Hashable {
    case butt
    case round
    case square
}

public enum DashLineJoin: String, Sendable, Hashable {
    case miter
    case round
    case bevel
}

public enum DashPathOp: Sendable {
    case moveTo(x: Double, y: Double)
    case lineTo(x: Double, y: Double)
    case quadTo(cpx: Double, cpy: Double, x: Double, y: Double)
    case addRect(rect: DashRect)
    case addRoundedRect(rect: DashRect, radius: Double)
    case close
}

public final class DashPath {
    public private(set) var ops: [DashPathOp] = []

    public init() {}

    public func moveTo(_ x: Double, _ y: Double) {
        ops.append(.moveTo(x: x, y: y))
    }

    public func lineTo(_ x: Double, _ y: Double) {
        ops.append(.lineTo(x: x, y: y))
    }

    public func quadTo(_ cpx: Double, _ cpy: Double, _ x: Double, _ y: Double) {
        ops.append(.quadTo(cpx: cpx, cpy: cpy, x: x, y: y))
    }

    public func addRect(_ rect: DashRect) {
        ops.append(.addRect(rect: rect))
    }

    public func addRoundedRect(_ rect: DashRect, _ radius: Double) {
        ops.append(.addRoundedRect(rect: rect, radius: radius))
    }

    public func addPath(_ other: DashPath) {
        ops.append(contentsOf: other.ops)
    }

    public func close() {
        ops.append(.close)
    }
}

public protocol DashCanvas: AnyObject {
    var screen: DashScreenProfile { get }
    func save()
    func restore()
    func translate(dx: Double, dy: Double)
    func scale(sx: Double, sy: Double)
    func clipRect(rect: DashRect)
    func clipPath(path: DashPath, evenOdd: Bool)
    func clipStrokedPath(path: DashPath, lineWidth: Double, cap: DashLineCap, join: DashLineJoin)
    func clipOutKeepouts()
    func clipOutNinebotKeepouts()
    func setShadow(blur: Double, color: DashColor)
    func clearShadow()
    func setFontDesign(design: DashFontDesign)
    func fillRect(rect: DashRect, color: DashColor)
    func fillPath(path: DashPath, color: DashColor)
    func strokePath(path: DashPath, color: DashColor, lineWidth: Double, cap: DashLineCap, join: DashLineJoin, dash: [Double]?)
    func fillCircle(cx: Double, cy: Double, radius: Double, color: DashColor)
    func drawLine(x1: Double, y1: Double, x2: Double, y2: Double, color: DashColor, width: Double, cap: DashLineCap)
    func drawArc(cx: Double, cy: Double, radius: Double, startDeg: Double, endDeg: Double, color: DashColor, lineWidth: Double, cap: DashLineCap)
    func drawPill(rect: DashRect, fill: DashColor, stroke: DashColor, radius: Double)
    func drawSolidCard(rect: DashRect, fill: DashColor, stroke: DashColor, radius: Double)
    func drawGlassCard(rect: DashRect)
    func fillLinearGradient(rect: DashRect, x1: Double, y1: Double, x2: Double, y2: Double, colors: [DashColor], locations: [Double]?)
    func drawRadialGlow(cx: Double, cy: Double, radius: Double, innerColor: DashColor, outerColor: DashColor)
    func drawRadialGradient(cx: Double, cy: Double, radius: Double, colors: [DashColor], locations: [Double])
    func drawText(
        text: String,
        x: Double,
        y: Double,
        size: Double,
        weight: DashFontWeight,
        color: DashColor,
        align: DashTextAlign,
        monoDigits: Bool,
        glowColor: DashColor?,
        skew: Double,
        kern: Double,
        strokeColor: DashColor?,
        strokeWidthPercent: Double
    )
    func drawGradientText(
        text: String,
        x: Double,
        y: Double,
        size: Double,
        colors: [DashColor],
        glowColor: DashColor,
        skew: Double,
        align: DashTextAlign,
        kern: Double,
        horizontal: Bool
    )
    func drawImage(
        name: String,
        cx: Double,
        cy: Double,
        width: Double,
        height: Double,
        anchorX: Double,
        anchorY: Double,
        rotationDeg: Double,
        scaleX: Double,
        scaleY: Double,
        alpha: Double,
        additive: Bool
    )
    /// True when the renderer has an active static custom wallpaper bound for this frame.
    var hasCustomWallpaper: Bool { get }
    /// Draws the active custom wallpaper full-bleed inside `rect` with bounded AspectFill pan/zoom.
    func drawCustomWallpaper(rect: DashRect)
}

public extension DashCanvas {
    func clipOutNinebotKeepouts() {
        clipOutKeepouts()
    }

    func setFontDesign(design: DashFontDesign) {}

    func clipPath(path: DashPath) {
        clipPath(path: path, evenOdd: false)
    }

    func clipStrokedPath(path: DashPath, lineWidth: Double, cap: DashLineCap = DashLineCap.butt, join: DashLineJoin = DashLineJoin.miter) {
        clipStrokedPath(path: path, lineWidth: lineWidth, cap: cap, join: join)
    }

    func strokePath(path: DashPath, color: DashColor, lineWidth: Double, cap: DashLineCap = DashLineCap.butt, join: DashLineJoin = DashLineJoin.miter, dash: [Double]? = nil) {
        strokePath(path: path, color: color, lineWidth: lineWidth, cap: cap, join: join, dash: dash)
    }

    func drawLine(x1: Double, y1: Double, x2: Double, y2: Double, color: DashColor, width: Double) {
        drawLine(x1: x1, y1: y1, x2: x2, y2: y2, color: color, width: width, cap: DashLineCap.round)
    }

    func drawSolidCard(rect: DashRect, fill: DashColor, stroke: DashColor) {
        drawSolidCard(rect: rect, fill: fill, stroke: stroke, radius: 14.0)
    }

    func fillLinearGradient(rect: DashRect, x1: Double, y1: Double, x2: Double, y2: Double, colors: [DashColor]) {
        fillLinearGradient(rect: rect, x1: x1, y1: y1, x2: x2, y2: y2, colors: colors, locations: nil)
    }

    func drawText(
        text: String,
        x: Double,
        y: Double,
        size: Double,
        weight: DashFontWeight,
        color: DashColor,
        align: DashTextAlign,
        monoDigits: Bool = false,
        glowColor: DashColor? = nil,
        skew: Double = 0.0,
        kern: Double = 0.0,
        strokeColor: DashColor? = nil,
        strokeWidthPercent: Double = 0.0
    ) {
        drawText(
            text: text, x: x, y: y, size: size, weight: weight, color: color, align: align,
            monoDigits: monoDigits, glowColor: glowColor, skew: skew, kern: kern,
            strokeColor: strokeColor, strokeWidthPercent: strokeWidthPercent
        )
    }

    func drawGradientText(
        text: String,
        x: Double,
        y: Double,
        size: Double,
        colors: [DashColor],
        glowColor: DashColor,
        skew: Double = 0.0,
        align: DashTextAlign = DashTextAlign.center,
        kern: Double = 0.0,
        horizontal: Bool = false
    ) {
        drawGradientText(
            text: text, x: x, y: y, size: size, colors: colors, glowColor: glowColor,
            skew: skew, align: align, kern: kern, horizontal: horizontal
        )
    }

    func drawImage(
        name: String,
        cx: Double,
        cy: Double,
        width: Double,
        height: Double,
        anchorX: Double = 0.5,
        anchorY: Double = 0.5,
        rotationDeg: Double = 0.0,
        scaleX: Double = 1.0,
        scaleY: Double = 1.0,
        alpha: Double = 1.0,
        additive: Bool = false
    ) {
        drawImage(
            name: name, cx: cx, cy: cy, width: width, height: height,
            anchorX: anchorX, anchorY: anchorY, rotationDeg: rotationDeg,
            scaleX: scaleX, scaleY: scaleY, alpha: alpha, additive: additive
        )
    }

    var hasCustomWallpaper: Bool { false }

    func drawCustomWallpaper(rect: DashRect) {}
}

// MARK: - Platform-Agnostic Helpers (Identical Signatures in Swift & Kotlin)

public func rgba(_ r: Double, _ g: Double, _ b: Double, _ a: Double = 1.0) -> DashColor {
    DashColor(r: r, g: g, b: b, a: a)
}

public func withAlpha(_ c: DashColor, _ a: Double) -> DashColor {
    DashColor(r: c.r, g: c.g, b: c.b, a: a)
}

public func mixColor(_ a: DashColor, _ b: DashColor, _ k: Double) -> DashColor {
    let t = dClamp(k, 0.0, 1.0)
    return DashColor(
        r: a.r + (b.r - a.r) * t,
        g: a.g + (b.g - a.g) * t,
        b: a.b + (b.b - a.b) * t,
        a: a.a + (b.a - a.a) * t
    )
}

public func lightenColor(_ c: DashColor, _ k: Double) -> DashColor {
    let t = dClamp(k, 0.0, 1.0)
    return DashColor(
        r: c.r + (255.0 - c.r) * t,
        g: c.g + (255.0 - c.g) * t,
        b: c.b + (255.0 - c.b) * t,
        a: c.a
    )
}

public func dMin(_ a: Double, _ b: Double) -> Double { min(a, b) }
public func dMax(_ a: Double, _ b: Double) -> Double { max(a, b) }
public func dClamp(_ v: Double, _ lo: Double, _ hi: Double) -> Double { min(max(v, lo), hi) }
public func dLerp(_ a: Double, _ b: Double, _ t: Double) -> Double {
    a + (b - a) * dClamp(t, 0.0, 1.0)
}
public func smoothstep(_ t: Double) -> Double {
    let u = dClamp(t, 0.0, 1.0)
    return u * u * (3.0 - 2.0 * u)
}
public func lerpPoint(_ a: DashPoint, _ b: DashPoint, _ t: Double) -> DashPoint {
    DashPoint(x: dLerp(a.x, b.x, t), y: dLerp(a.y, b.y, t))
}
public func lerpRect(_ a: DashRect, _ b: DashRect, _ t: Double) -> DashRect {
    DashRect(
        x: dLerp(a.x, b.x, t),
        y: dLerp(a.y, b.y, t),
        width: dLerp(a.width, b.width, t),
        height: dLerp(a.height, b.height, t)
    )
}
public func strLen(_ s: String) -> Int { s.count }
public func iMin(_ a: Int, _ b: Int) -> Int { min(a, b) }
public func iMax(_ a: Int, _ b: Int) -> Int { max(a, b) }
public func iClamp(_ v: Int, _ lo: Int, _ hi: Int) -> Int { min(max(v, lo), hi) }
public func dAbs(_ v: Double) -> Double { abs(v) }
public func dSin(_ rad: Double) -> Double { sin(rad) }
public func dCos(_ rad: Double) -> Double { cos(rad) }
public func dExp(_ v: Double) -> Double { exp(v) }
public func dRem(_ a: Double, _ b: Double) -> Double { a.truncatingRemainder(dividingBy: b) }
public func roundInt(_ v: Double) -> Int { Int(v.rounded()) }
public func ceilInt(_ v: Double) -> Int { Int(v.rounded(.up)) }
public func ceilDouble(_ v: Double) -> Double { v.rounded(.up) }
public func floorInt(_ v: Double) -> Int { Int(floor(v)) }
public func toDouble(_ v: Int) -> Double { Double(v) }
public func toInt(_ v: Double) -> Int { Int(v) }

public func fmt0(_ v: Double) -> String { String(format: "%.0f", v) }
public func fmt1(_ v: Double) -> String { String(format: "%.1f", v) }
public func fmt2(_ v: Double) -> String { String(format: "%.2f", v) }
public func fmtSigned2(_ v: Double) -> String { String(format: "%+.2f", v) }
public func fmtInt2(_ v: Int) -> String { String(format: "%02d", v) }
public func fmtDeg3(_ v: Double) -> String { String(format: "%03.0f", v) }

public func formatPowerCompact(_ watts: Double?) -> String {
    TelemetrySnapshot.formatPower(watts, compact: true)
}

public func snapshotClockSec(_ s: TelemetrySnapshot) -> Double {
    s.timestamp.timeIntervalSinceReferenceDate
}

/// Local wall-clock time of the snapshot formatted as `HH:mm` (24h).
public func snapshotClockText(_ s: TelemetrySnapshot) -> String {
    let parts = Calendar.current.dateComponents([.hour, .minute], from: s.timestamp)
    return String(format: "%02d:%02d", parts.hour ?? 0, parts.minute ?? 0)
}

public func listMaxDouble(_ values: [Double], _ fallback: Double) -> Double {
    values.max() ?? fallback
}

/// Safely truncates a label to at most `maxChars` characters, appending `…` if trimmed.
public func truncateLabel(_ text: String, _ maxChars: Int) -> String {
    guard maxChars > 1, text.count > maxChars else { return text }
    return String(text.prefix(maxChars - 1)) + "…"
}

/// Deterministic hash in [0, 1) matching across Swift & Kotlin (32-bit unsigned wrapping math).
public func hashUnit(_ i: Int, _ salt: Int) -> Double {
    var x = UInt32(truncatingIfNeeded: i &* 374_761_393 &+ salt &* 668_265_263)
    x = (x ^ (x >> 13)) &* 1_274_126_177
    x = x ^ (x >> 16)
    return Double(x & 0xFFFF) / 65_536.0
}

/// Computes a bounded AspectFill destination rectangle for drawing a custom wallpaper image
/// of size `imageWidth x imageHeight` inside `target` with `zoom` in `[1, 4]` and normalized
/// pan `offsetX`/`offsetY` in `[-1, 1]`. Guarantees zero uncovered black gaps on any aspect ratio.
public func computeWallpaperDrawRect(
    imageWidth: Double,
    imageHeight: Double,
    target: DashRect,
    zoom: Double,
    offsetX: Double,
    offsetY: Double
) -> DashRect {
    let safeImgW = dMax(1.0, imageWidth.isFinite ? imageWidth : 1.0)
    let safeImgH = dMax(1.0, imageHeight.isFinite ? imageHeight : 1.0)
    let safeTargetW = dMax(1.0, target.width.isFinite ? target.width : 1.0)
    let safeTargetH = dMax(1.0, target.height.isFinite ? target.height : 1.0)
    let safeZoom = dClamp(zoom.isFinite ? zoom : 1.0, CustomWallpaperConfig.minZoom, CustomWallpaperConfig.maxZoom)
    let safeOx = dClamp(offsetX.isFinite ? offsetX : 0.0, -1.0, 1.0)
    let safeOy = dClamp(offsetY.isFinite ? offsetY : 0.0, -1.0, 1.0)
    let baseScale = dMax(safeTargetW / safeImgW, safeTargetH / safeImgH)
    let scale = baseScale * safeZoom
    let drawW = safeImgW * scale
    let drawH = safeImgH * scale
    let maxShiftX = dMax(0.0, (drawW - safeTargetW) * 0.5)
    let maxShiftY = dMax(0.0, (drawH - safeTargetH) * 0.5)
    let drawX = target.minX + (safeTargetW - drawW) * 0.5 + safeOx * maxShiftX
    let drawY = target.minY + (safeTargetH - drawH) * 0.5 + safeOy * maxShiftY
    return DashRect(x: drawX, y: drawY, width: drawW, height: drawH)
}
