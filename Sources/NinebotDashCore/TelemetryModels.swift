// Copyright (c) 2026 Fancy (zyfzsi) <https://github.com/zyfzsi/NinebotDash>
// SPDX-License-Identifier: GPL-3.0-only
// Licensed under the GNU General Public License v3.0 with additional terms under Section 7 (see NOTICE).

import Foundation

/// Active primary speed/telemetry source feeding the dashboard.
public enum TelemetrySource: String, Codable, Sendable {
    case demo = "demo"
    case gpsIMU = "gps_imu"
    case vehicleBLE = "vehicle_ble"
    case externalController = "external_controller"

    public var isDirectBLE: Bool {
        self == .vehicleBLE || self == .externalController
    }

    public var shortLabel: String {
        switch self {
        case .demo: return "模拟"
        case .gpsIMU: return "GPS"
        case .vehicleBLE: return "BLE"
        case .externalController: return "外控"
        }
    }
}

/// Distribution source tier of a registered `DashboardTheme`.
public enum ThemeTier: String, CaseIterable, Codable, Sendable {
    case official = "official"
    case community = "community"

    public var displayName: String {
        switch self {
        case .official: return "官方内置"
        case .community: return "社区主题"
        }
    }

    public var shortBadge: String {
        switch self {
        case .official: return "官方"
        case .community: return "社区"
        }
    }
}

/// Visual style or primary purpose tags declared by a `DashboardTheme` for gallery filtering.
public enum ThemeStyleTag: String, CaseIterable, Codable, Sendable, Identifiable, Hashable {
    case racing = "racing"
    case mechanical = "mechanical"
    case scifi = "scifi"
    case minimal = "minimal"
    case pixel = "pixel"
    case navigation = "navigation"

    public var id: String { rawValue }

    public var displayName: String {
        switch self {
        case .racing: return "竞速"
        case .mechanical: return "机械"
        case .scifi: return "科幻"
        case .minimal: return "极简"
        case .pixel: return "像素"
        case .navigation: return "导航"
        }
    }
}

/// Extensible vehicle dashboard brand identifiers for explicit theme compatibility declarations.
public enum DashboardBrand: String, CaseIterable, Codable, Sendable, Identifiable, Hashable {
    case ninebot = "ninebot"
    case zeeho = "zeeho"
    /// Yadea (雅迪) 5-inch TFT dashboards: 800×384 panel fed by the Yadea TCP 8888 / UDP 8889 JPEG protocol.
    case yadea = "yadea"

    public var id: String { rawValue }

    public var displayName: String {
        switch self {
        case .ninebot: return "九号"
        case .zeeho: return "极核"
        case .yadea: return "雅迪"
        }
    }

    /// Whether the current app release ships direct hardware casting transport for this brand.
    public var isCastingSupported: Bool {
        switch self {
        case .ninebot: return true
        case .zeeho: return true
        case .yadea: return true
        }
    }

    /// User-facing badge label that distinguishes live-supported brands from pre-adapted responsive targets.
    public var badgeLabel: String {
        isCastingSupported ? displayName : "\(displayName)（预适配）"
    }
}

/// Extensible physical screen size classes for explicit theme compatibility declarations.
public enum DashboardScreenSize: String, CaseIterable, Codable, Sendable, Identifiable, Hashable {
    case fourThreeInch = "4.3inch"
    case fiveInch = "5inch"
    case sixTwoInch = "6.2inch"
    case sevenInch = "7inch"

    public var id: String { rawValue }

    public var displayName: String {
        switch self {
        case .fourThreeInch: return "4.3 寸"
        case .fiveInch: return "5 寸"
        case .sixTwoInch: return "6.2 寸"
        case .sevenInch: return "7 寸"
        }
    }

    public var shortLabel: String {
        switch self {
        case .fourThreeInch: return "4.3\""
        case .fiveInch: return "5\""
        case .sixTwoInch: return "6.2\""
        case .sevenInch: return "7\""
        }
    }
}

/// Explicit brand & screen-size compatibility matrix advertised by each `DashboardTheme`.
public struct ThemeCompatibility: Equatable, Sendable {
    public let brands: [DashboardBrand]
    public let screens: [DashboardScreenSize]
    public let supportsAllBrands: Bool
    public let supportsAllScreens: Bool

    public init(
        brands: [DashboardBrand] = DashboardBrand.allCases,
        screens: [DashboardScreenSize] = DashboardScreenSize.allCases,
        supportsAllBrands: Bool = true,
        supportsAllScreens: Bool = true
    ) {
        self.brands = brands
        self.screens = screens
        self.supportsAllBrands = supportsAllBrands
        self.supportsAllScreens = supportsAllScreens
    }

    public func supports(brand: DashboardBrand) -> Bool {
        supportsAllBrands || brands.contains(brand)
    }

    public func supports(screen: DashboardScreenSize) -> Bool {
        supportsAllScreens || screens.contains(screen)
    }

    public func supports(model: NinebotDashboardModel) -> Bool {
        // Themes declare compatibility per brand; the Yadea 5-inch panel is a wide 800×384 canvas laid out
        // like the Ninebot 5-inch cluster, so it matches Ninebot's declarations instead of requiring every
        // theme to add the new brand explicitly.
        supports(brand: model.themeCompatibilityBrand) && supports(screen: model.screenSize)
    }

    public var compactBrandsSummary: String {
        if supportsAllBrands {
            return "全品牌（\(DashboardBrand.allCases.map(\.displayName).joined(separator: "/"))等）"
        }
        return brands.map(\.badgeLabel).joined(separator: " · ")
    }

    public var compactScreensSummary: String {
        let list = screens.map(\.shortLabel).joined(separator: " / ")
        return supportsAllScreens ? "\(list) 全尺寸" : list
    }
}

/// Declarative runtime capabilities advertised by each `DashboardTheme`.
/// Host controllers, tile fetchers, and frame gates inspect this contract instead of hardcoding theme IDs.
public struct ThemeCapabilities: Equatable, Sendable {
    /// Built on `ReactiveThemeCore` + `ReactiveLayout`: renders natively at any `DashScreenProfile` resolution & keepout topology.
    public let isReactiveLayout: Bool
    /// Dynamically mounts a navigation viewport in-place when a route is active, without forcing a theme switch.
    public let supportsNavigation: Bool
    /// Consumes `__nav_map_backdrop` dark street map tiles when navigating in map mode.
    public let usesMapBackdrop: Bool
    /// Keeps a smooth ~12 FPS ambient cadence when parked instead of throttling to 2 FPS.
    public let isContinuousDynamic: Bool
    /// Uses full-screen 1024x1024 street map tiles across both free-ride cruise and turn-by-turn navigation.
    public let usesFullScreenMap: Bool
    /// Requires authenticated Ninebot BLE credentials for live vehicle-only telemetry (e.g. real-time gear shift FX); excludes ZEEHO.
    public let requiresNinebotBLE: Bool
    /// Reads/renders live vehicle gear (`s.vehicleGear` / `ctx.effectiveGear`); enables on-demand BLE gear polling (`0x01:0x09`).
    public let usesGear: Bool
    /// Declares its own custom Nitro effect (`// nitroEntry: <func>`) instead of using the built-in default Nitro overlay.
    public let hasCustomNitroEffect: Bool
    /// Opt-in CPU optimization for custom Nitro effects that paint 100% opaque across the full screen once `takeoverMix >= 0.645`.
    public let nitroOpaqueTakeover: Bool
    /// Opt-in contract: theme explicitly calls `drawThemeBackdrop(...)` and supports replacing its dark backdrop with a user static wallpaper.
    public let supportsCustomWallpaper: Bool

    public init(
        isReactiveLayout: Bool = false,
        supportsNavigation: Bool = false,
        usesMapBackdrop: Bool = false,
        isContinuousDynamic: Bool = false,
        usesFullScreenMap: Bool = false,
        requiresNinebotBLE: Bool = false,
        usesGear: Bool = false,
        hasCustomNitroEffect: Bool = false,
        nitroOpaqueTakeover: Bool = false,
        supportsCustomWallpaper: Bool = false
    ) {
        self.isReactiveLayout = isReactiveLayout
        self.supportsNavigation = supportsNavigation
        self.usesMapBackdrop = usesMapBackdrop
        self.isContinuousDynamic = isContinuousDynamic
        self.usesFullScreenMap = usesFullScreenMap
        self.requiresNinebotBLE = requiresNinebotBLE
        self.usesGear = usesGear
        self.hasCustomNitroEffect = hasCustomNitroEffect
        self.nitroOpaqueTakeover = nitroOpaqueTakeover
        self.supportsCustomWallpaper = supportsCustomWallpaper
    }
}

// NOTE: `DashboardTheme` and `dispatchRegisteredTheme(...)` are auto-generated in
// `Sources/NinebotDashCore/GeneratedThemeRegistry.swift` by `Tools/sync_themes.py`.

/// Factory Ninebot TPMS (`0x04:0x8A`, 10-byte M5 P layout) front/rear tire pressure & temperature snapshot.
public struct TirePressureReading: Equatable, Codable, Sendable {
    public static let payloadLength: Int = 10
    public static let samplePreview = TirePressureReading(
        frontPressureBar: 2.4,
        frontTemperatureC: 25.0,
        rearPressureBar: 2.6,
        rearTemperatureC: 30.0,
        isSamplePreview: true
    )

    public var frontPressureBar: Double?
    public var frontTemperatureC: Double?
    public var rearPressureBar: Double?
    public var rearTemperatureC: Double?
    public var isSamplePreview: Bool

    public init(
        frontPressureBar: Double? = nil,
        frontTemperatureC: Double? = nil,
        rearPressureBar: Double? = nil,
        rearTemperatureC: Double? = nil,
        isSamplePreview: Bool = false
    ) {
        self.frontPressureBar = frontPressureBar
        self.frontTemperatureC = frontTemperatureC
        self.rearPressureBar = rearPressureBar
        self.rearTemperatureC = rearTemperatureC
        self.isSamplePreview = isSamplePreview
    }

    public var hasSamples: Bool {
        frontPressureBar != nil || frontTemperatureC != nil ||
        rearPressureBar != nil || rearTemperatureC != nil
    }

    /// Decodes a 10-byte `rTirePressureRealTimeInfo` payload from BLE board `0x04` register `0x8A`.
    /// Each word stores rear in the low byte and front in the high byte; `0` means no sensor sample.
    public static func decode(_ data: Data) -> TirePressureReading? {
        guard data.count >= payloadLength else { return nil }
        let b = Array(data.prefix(6))
        func sample(_ idx: Int) -> Double? {
            b[idx] == 0 ? nil : Double(b[idx])
        }
        return TirePressureReading(
            frontPressureBar: sample(3).map { $0 / 50.0 },
            frontTemperatureC: sample(5).map { $0 - 40.0 },
            rearPressureBar: sample(2).map { $0 / 50.0 },
            rearTemperatureC: sample(4).map { $0 - 40.0 },
            isSamplePreview: false
        )
    }
}

/// Range register preference on authenticated Ninebot V2 vehicles (`0x25` standard vs `0xAF` precise).
public enum NinebotRangeMode: String, CaseIterable, Codable, Sendable, Identifiable {
    case standard = "standard"
    case precise = "precise"

    public var id: String { rawValue }

    public var displayName: String {
        switch self {
        case .standard: return "常规续航 (0x25)"
        case .precise: return "精准续航 (0xAF)"
        }
    }

    public var shortLabel: String {
        switch self {
        case .standard: return "常规"
        case .precise: return "精准"
        }
    }
}

/// Amap weather + rain alert (Spec §5.2). Empty (`hasData == false`, `rainAlert == 0`) until the rider
/// has an Amap Key and a GPS fix. Exact twin of Kotlin `WeatherReading`.
///
/// - `rainAlert`: 0 = none, 1 = rain expected later today, 2 = raining now.
/// - `alertSinceSec`: `snapshotClockSec` value when the current alert level/wording first appeared.
public struct WeatherReading: Equatable, Sendable {
    public static let alertNone: Int = 0
    public static let alertRainLater: Int = 1
    public static let alertRainingNow: Int = 2

    public var conditionText: String
    public var temperatureC: Double?
    public var rainAlert: Int
    public var alertText: String
    public var alertSinceSec: Double

    public init(
        conditionText: String = "",
        temperatureC: Double? = nil,
        rainAlert: Int = 0,
        alertText: String = "",
        alertSinceSec: Double = 0
    ) {
        self.conditionText = conditionText
        self.temperatureC = temperatureC
        self.rainAlert = rainAlert
        self.alertText = alertText
        self.alertSinceSec = alertSinceSec
    }

    public var hasData: Bool {
        !conditionText.isEmpty || temperatureC != nil
    }

    /// Keep in sync with `weatherBannerShowSec` / `weatherBannerRepeatSec` (Spec §3.4).
    public static let bannerShowSec: Double = 12.0
    public static let bannerRepeatSec: Double = 600.0

    /// True while the shared rain banner is on screen or fading (same window as
    /// `weatherAlertBannerAlpha`), so the frame gate keeps a smooth cadence at a standstill.
    /// `clockSec` is the snapshot clock (`timeIntervalSinceReferenceDate` on iOS).
    public func bannerActive(clockSec: Double) -> Bool {
        if rainAlert <= 0 || alertSinceSec <= 0 || alertText.isEmpty { return false }
        let age = clockSec - alertSinceSec
        if age < 0 { return false }
        return age.truncatingRemainder(dividingBy: WeatherReading.bannerRepeatSec) < WeatherReading.bannerShowSec + 0.5
    }
}

/// Live Nitro Boost (`氮气模式`) state carried in `TelemetrySnapshot` (exact twin of Kotlin `NitroReading`).
///
/// Mirrors the official 3-state progress semantics (`isOpen == false` -> disabled gray;
/// `isOpen && (isActive || levelPercent >= 99.5)` -> surge/full highlight; else -> accumulation)
/// while `isActive` drives either the active theme's declared custom Nitro effect (`// nitroEntry:`)
/// or the built-in default 3-stage strobe -> warp -> Pure Nitro overlay.
public struct NitroReading: Equatable, Sendable {
    public var isEnabled: Bool
    public var hasTank: Bool
    public var isOpen: Bool
    public var isActive: Bool
    public var levelPercent: Double
    public var intensity: Double
    public var isFactorySource: Bool
    public var colorId: String
    /// Strobe pre-entry hold duration in seconds (`0.0...3.0`; `0.0` skips strobe and enters Pure Nitro immediately).
    public var strobeDelaySec: Double

    public init(
        isEnabled: Bool = false,
        hasTank: Bool = false,
        isOpen: Bool = false,
        isActive: Bool = false,
        levelPercent: Double = 0,
        intensity: Double = 0,
        isFactorySource: Bool = false,
        colorId: String = "purple",
        strobeDelaySec: Double = 2.0
    ) {
        self.isEnabled = isEnabled
        self.hasTank = hasTank
        self.isOpen = isOpen
        self.isActive = isActive
        self.levelPercent = levelPercent
        self.intensity = intensity
        self.isFactorySource = isFactorySource
        self.colorId = colorId
        self.strobeDelaySec = strobeDelaySec
    }
}

/// Origin of the active `VehicleGearReading` snapshot (exact twin of Kotlin `VehicleGearSource`).
public enum VehicleGearSource: String, Codable, Sendable, Equatable {
    case none = "none"
    case ninebotBLE = "ninebot_ble"
    case externalController = "external_controller"
    case demo = "demo"
}

/// Unified live vehicle gear / riding-mode snapshot carried in `TelemetrySnapshot`
/// (exact twin of Kotlin `VehicleGearReading`).
///
/// Sources:
/// - Ninebot BLE `DIS 0x01:0x09` (`set_gear`, verified on Mz330 / DIS_3.1.5 / DIS_v601).
/// - External motor controllers (FarDriver / LingBo / Suniu / SPD / AUSI / APT `gear` field).
/// - Built-in `DemoRideSimulator`.
///
/// Note for theme authors: only the currently active gear is reported (the vehicle's custom
/// enabled-gear list is not fetched by default). Themes that render unselected gear slots in a
/// gear ladder should render the complete standard set (`A / E / D / S / X1 / X2`) to avoid
/// missing slots or layout jumps on vehicles with custom gear setups.
public struct VehicleGearReading: Equatable, Codable, Sendable {
    public static let samplePreview = VehicleGearReading(
        rawValue: 3,
        label: "S",
        source: .demo,
        isSamplePreview: true
    )

    /// Raw numeric gear value reported by the active source (`DIS:0x09` `set_gear` or controller gear).
    public var rawValue: Int?
    /// Compact display label (e.g. `"A"`, `"E"`, `"D"`, `"S"`, `"X1"`, `"X2"`, `"1"`, `"2"`, `"3"`).
    public var label: String
    /// Origin of this gear reading.
    public var source: VehicleGearSource
    /// True when generated by `DemoRideSimulator` rather than a live vehicle link.
    public var isSamplePreview: Bool

    public init(
        rawValue: Int? = nil,
        label: String = "",
        source: VehicleGearSource = .none,
        isSamplePreview: Bool = false
    ) {
        self.rawValue = rawValue
        self.label = label
        self.source = source
        self.isSamplePreview = isSamplePreview
    }

    public var hasData: Bool {
        rawValue != nil && !label.isEmpty && source != .none
    }

    /// Maps Ninebot `DIS 0x01:0x09` (`set_gear`) raw byte to a compact gear label.
    ///
    /// Verified on real Mz330 + firmware (`MZ3_30_original`, `DIS_WMDLB25FKA0960`, `DIS_3.1.5`):
    /// - `0` -> `"A"` (Assist / walk mode; firmware auto-resets to default riding gear on power-off)
    /// - `1` -> `"E"` (Eco / Gear 1; skipped in enabled-gear bitmask on A/D/S/X1/X2 models)
    /// - `2` -> `"D"` (Drive / Gear 2; verified power-off default reset `0 -> 2` on Mz330)
    /// - `3` -> `"S"` (Sport / Gear 3; verified in live shift capture)
    /// - `5` -> `"X1"` (Custom 1; firmware remaps `set_gear 5 -> report_gear 4`)
    /// - `6` -> `"X2"` (Custom 2; firmware remaps `set_gear 6 -> report_gear 5`)
    /// - `4` -> `"4"` (Reserved / extended slot; firmware remaps `set_gear 4 -> report_gear 6`, pending full-sweep confirmation)
    public static func ninebotLabel(forRaw raw: Int, usesDz110PMk2GearLabels: Bool = false) -> String? {
        guard (0...15).contains(raw) else { return nil }
        switch raw {
        case 0: return "A"
        case 1: return "E"
        case 2: return usesDz110PMk2GearLabels ? "C" : "D"
        case 3: return usesDz110PMk2GearLabels ? "F" : "S"
        case 4: return "4"
        case 5: return usesDz110PMk2GearLabels ? "x1" : "X1"
        case 6: return usesDz110PMk2GearLabels ? "x2" : "X2"
        default: return "G\(raw)"
        }
    }

    /// Builds a `VehicleGearReading` from a Ninebot `DIS 0x01:0x09` (`set_gear`) raw value.
    public static func fromNinebotRaw(_ raw: Int, usesDz110PMk2GearLabels: Bool = false) -> VehicleGearReading {
        guard let label = ninebotLabel(forRaw: raw, usesDz110PMk2GearLabels: usesDz110PMk2GearLabels) else { return VehicleGearReading() }
        return VehicleGearReading(
            rawValue: raw,
            label: label,
            source: .ninebotBLE,
            isSamplePreview: false
        )
    }

    /// Maps an external motor controller's integer gear (`-1` = R, `0` = N, `1..15` = numeric gear) to a compact label.
    public static func externalControllerLabel(forRaw raw: Int) -> String? {
        if raw == -1 { return "R" }
        if raw == 0 { return "N" }
        guard (1...15).contains(raw) else { return nil }
        return "\(raw)"
    }

    /// Builds a `VehicleGearReading` from an external motor controller's decoded `gear` value.
    public static func fromExternalControllerRaw(_ raw: Int) -> VehicleGearReading {
        guard let label = externalControllerLabel(forRaw: raw) else { return VehicleGearReading() }
        return VehicleGearReading(
            rawValue: raw,
            label: label,
            source: .externalController,
            isSamplePreview: false
        )
    }
}

/// Per-theme persisted static wallpaper framing and riding-safety scrim configuration
/// (exact twin of Kotlin `CustomWallpaperConfig`).
public struct CustomWallpaperConfig: Equatable, Codable, Sendable {
    public static let minZoom: Double = 1.0
    public static let maxZoom: Double = 4.0
    public static let minDimStrength: Double = 0.0
    public static let recommendedSafeDimStrength: Double = 0.38
    public static let maxDimStrength: Double = 0.85
    public static let defaultDimStrength: Double = 0.55
    public static let defaultImageLuminance: Double = 0.45

    public var isEnabled: Bool
    public var zoom: Double
    public var offsetX: Double
    public var offsetY: Double
    public var dimStrength: Double
    public var dynamicRidingVeil: Bool
    public var imageLuminance: Double
    public var revision: Int

    public init(
        isEnabled: Bool = true,
        zoom: Double = 1.0,
        offsetX: Double = 0.0,
        offsetY: Double = 0.0,
        dimStrength: Double = CustomWallpaperConfig.defaultDimStrength,
        dynamicRidingVeil: Bool = true,
        imageLuminance: Double = CustomWallpaperConfig.defaultImageLuminance,
        revision: Int = 0
    ) {
        self.isEnabled = isEnabled
        self.zoom = zoom
        self.offsetX = offsetX
        self.offsetY = offsetY
        self.dimStrength = dimStrength
        self.dynamicRidingVeil = dynamicRidingVeil
        self.imageLuminance = imageLuminance
        self.revision = revision
    }

    public func clamped() -> CustomWallpaperConfig {
        CustomWallpaperConfig(
            isEnabled: isEnabled,
            zoom: zoom.isFinite ? min(max(zoom, Self.minZoom), Self.maxZoom) : Self.minZoom,
            offsetX: offsetX.isFinite ? min(max(offsetX, -1.0), 1.0) : 0.0,
            offsetY: offsetY.isFinite ? min(max(offsetY, -1.0), 1.0) : 0.0,
            dimStrength: dimStrength.isFinite ? min(max(dimStrength, Self.minDimStrength), Self.maxDimStrength) : Self.defaultDimStrength,
            dynamicRidingVeil: dynamicRidingVeil,
            imageLuminance: imageLuminance.isFinite ? min(max(imageLuminance, 0.0), 1.0) : Self.defaultImageLuminance,
            revision: max(0, revision)
        )
    }

    public func toPresentation(hasImage: Bool) -> WallpaperPresentation {
        let c = clamped()
        return WallpaperPresentation(
            hasWallpaper: hasImage && c.isEnabled,
            dimStrength: c.dimStrength,
            dynamicRidingVeil: c.dynamicRidingVeil,
            imageLuminance: c.imageLuminance,
            revision: c.revision
        )
    }
}

/// Lightweight per-frame static wallpaper readability state carried in `TelemetrySnapshot`
/// (exact twin of Kotlin `WallpaperPresentation`).
public struct WallpaperPresentation: Equatable, Sendable {
    public var hasWallpaper: Bool
    public var dimStrength: Double
    public var dynamicRidingVeil: Bool
    public var imageLuminance: Double
    public var revision: Int

    public init(
        hasWallpaper: Bool = false,
        dimStrength: Double = CustomWallpaperConfig.defaultDimStrength,
        dynamicRidingVeil: Bool = true,
        imageLuminance: Double = CustomWallpaperConfig.defaultImageLuminance,
        revision: Int = 0
    ) {
        self.hasWallpaper = hasWallpaper
        self.dimStrength = dimStrength
        self.dynamicRidingVeil = dynamicRidingVeil
        self.imageLuminance = imageLuminance
        self.revision = revision
    }
}

/// Immutable telemetry frame consumed by the offscreen renderer.
public struct TelemetrySnapshot: Sendable {
    public var speedKmh: Double
    public var maxSpeedKmh: Double
    public var avgSpeedKmh: Double
    public var tripDistanceKm: Double
    public var tripDurationSec: TimeInterval
    public var altitudeMeters: Double
    public var headingDegrees: Double
    public var gpsAccuracyMeters: Double
    public var hasGPSFix: Bool

    /// Positive = accelerating, negative = braking, roughly in [-1.0, +1.0] g.
    public var longitudinalG: Double

    /// Optional live vehicle BLE / Xiaoha / voltage-estimated battery telemetry (nil degrades cleanly to `--`).
    public var telemetrySource: TelemetrySource
    public var vehiclePowerWatts: Double?
    public var peakPowerWatts: Double
    public var peakRegenWatts: Double
    public var vehicleBatteryPercent: Int?
    public var vehicleBatteryVoltage: Double?
    public var batterySourceKind: BatterySourceKind
    public var batteryNominalVoltage: Int?
    public var batteryIsEstimated: Bool
    public var vehicleRangeKm: Double?
    public var vehicleMainPowerOn: Bool?
    public var bleConnected: Bool

    /// Phone battery [0, 1], or -1 if unknown.
    public var batteryLevel: Double
    public var isCharging: Bool

    /// Recent speed history (km/h), oldest -> newest, up to 60 points.
    public var speedHistory: [Double]

    /// Timestamp rendered as HH:mm:ss or HH:mm.
    public var timestamp: Date

    /// Whether generated by the built-in ride simulator.
    public var isSimulated: Bool

    /// Streamer status shown subtly on status bar.
    public var dashboardConnected: Bool

    /// Speed scale ceiling for gauges (km/h), ideal for electric scooters / e-motorcycles.
    public var maxScaleKmh: Double

    /// Retained for source compatibility with optional user extensions.
    public var leanAngleDeg: Double
    public var maxLeftLeanDeg: Double
    public var maxRightLeanDeg: Double

    /// Optional live Amap cycling navigation HUD state consumed by navigation themes.
    public var navigation: NavigationHUDState?

    /// Factory Ninebot TPMS (`0x04:0x8A`) front/rear tire pressure & temperature (empty when unsupported).
    public var tirePressure: TirePressureReading

    /// Gen2 original vehicle single-trip distance (`0x01:0xB9`, `0.1 km`) & running time (`0x01:0xBA`, `1 s`).
    public var vehicleTripDistanceKm: Double?
    public var vehicleRunningTimeSec: TimeInterval?

    /// Amap weather + rain alert (empty until an Amap Key and GPS fix are available).
    public var weather: WeatherReading

    /// Global Nitro Boost (`氮气模式`) live state (factory `0x01:0x5E` or cross-power algorithmic boost).
    public var nitro: NitroReading

    /// Active vehicle gear / riding mode (Ninebot `DIS 0x01:0x09` or external controller gear).
    public var vehicleGear: VehicleGearReading

    /// Optional per-theme static custom wallpaper readability parameters (active only when theme declares `customWallpaper: true`).
    public var wallpaper: WallpaperPresentation

    public init(
        speedKmh: Double = 0,
        maxSpeedKmh: Double = 0,
        avgSpeedKmh: Double = 0,
        tripDistanceKm: Double = 0,
        tripDurationSec: TimeInterval = 0,
        altitudeMeters: Double = 0,
        headingDegrees: Double = 0,
        gpsAccuracyMeters: Double = -1,
        hasGPSFix: Bool = false,
        leanAngleDeg: Double = 0,
        maxLeftLeanDeg: Double = 0,
        maxRightLeanDeg: Double = 0,
        longitudinalG: Double = 0,
        telemetrySource: TelemetrySource = .gpsIMU,
        vehiclePowerWatts: Double? = nil,
        peakPowerWatts: Double = 0,
        peakRegenWatts: Double = 0,
        vehicleBatteryPercent: Int? = nil,
        vehicleBatteryVoltage: Double? = nil,
        batterySourceKind: BatterySourceKind = .none,
        batteryNominalVoltage: Int? = nil,
        batteryIsEstimated: Bool = false,
        vehicleRangeKm: Double? = nil,
        vehicleMainPowerOn: Bool? = nil,
        bleConnected: Bool = false,
        batteryLevel: Double = -1,
        isCharging: Bool = false,
        speedHistory: [Double] = [],
        timestamp: Date = Date(),
        isSimulated: Bool = false,
        dashboardConnected: Bool = false,
        maxScaleKmh: Double = 80,
        navigation: NavigationHUDState? = nil,
        tirePressure: TirePressureReading = TirePressureReading(),
        vehicleTripDistanceKm: Double? = nil,
        vehicleRunningTimeSec: TimeInterval? = nil,
        weather: WeatherReading = WeatherReading(),
        nitro: NitroReading = NitroReading(),
        vehicleGear: VehicleGearReading = VehicleGearReading(),
        wallpaper: WallpaperPresentation = WallpaperPresentation()
    ) {
        self.speedKmh = speedKmh
        self.maxSpeedKmh = maxSpeedKmh
        self.avgSpeedKmh = avgSpeedKmh
        self.tripDistanceKm = tripDistanceKm
        self.tripDurationSec = tripDurationSec
        self.altitudeMeters = altitudeMeters
        self.headingDegrees = headingDegrees
        self.gpsAccuracyMeters = gpsAccuracyMeters
        self.hasGPSFix = hasGPSFix
        self.leanAngleDeg = leanAngleDeg
        self.maxLeftLeanDeg = maxLeftLeanDeg
        self.maxRightLeanDeg = maxRightLeanDeg
        self.longitudinalG = longitudinalG
        self.telemetrySource = telemetrySource
        self.vehiclePowerWatts = vehiclePowerWatts
        self.peakPowerWatts = peakPowerWatts
        self.peakRegenWatts = peakRegenWatts
        self.vehicleBatteryPercent = vehicleBatteryPercent
        self.vehicleBatteryVoltage = vehicleBatteryVoltage
        self.batterySourceKind = batterySourceKind
        self.batteryNominalVoltage = batteryNominalVoltage
        self.batteryIsEstimated = batteryIsEstimated
        self.vehicleRangeKm = vehicleRangeKm
        self.vehicleMainPowerOn = vehicleMainPowerOn
        self.bleConnected = bleConnected
        self.batteryLevel = batteryLevel
        self.isCharging = isCharging
        self.speedHistory = speedHistory
        self.timestamp = timestamp
        self.isSimulated = isSimulated
        self.dashboardConnected = dashboardConnected
        self.maxScaleKmh = maxScaleKmh
        self.navigation = navigation
        self.tirePressure = tirePressure
        self.vehicleTripDistanceKm = vehicleTripDistanceKm
        self.vehicleRunningTimeSec = vehicleRunningTimeSec
        self.weather = weather
        self.nitro = nitro
        self.vehicleGear = vehicleGear
        self.wallpaper = wallpaper
    }

    /// Prefers Gen2 original vehicle trip distance (`0x01:0xB9`) when live & non-simulated, falling back to App stats.
    public var displayedTripDistanceKm: Double {
        if !isSimulated, let vDist = vehicleTripDistanceKm {
            return max(0.0, vDist)
        }
        return max(0.0, tripDistanceKm)
    }

    public var usesVehicleTripDistance: Bool {
        !isSimulated && vehicleTripDistanceKm != nil
    }

    /// Prefers Gen2 original vehicle running time (`0x01:0xBA`) when live & non-simulated, falling back to App stats.
    public var displayedTripDurationSec: TimeInterval {
        if !isSimulated, let vDur = vehicleRunningTimeSec {
            return max(0.0, vDur)
        }
        return max(0.0, tripDurationSec)
    }

    public var usesVehicleRunningTime: Bool {
        !isSimulated && vehicleRunningTimeSec != nil
    }

    public var rideDurationLabel: String {
        usesVehicleRunningTime ? "运行时长" : "骑行时长"
    }

    public var compassLabel: String {
        let normalized = ((headingDegrees.truncatingRemainder(dividingBy: 360)) + 360)
            .truncatingRemainder(dividingBy: 360)
        let dirs = ["N", "NE", "E", "SE", "S", "SW", "W", "NW"]
        let idx = Int((normalized + 22.5) / 45.0) % 8
        return dirs[idx]
    }

    public var formattedDuration: String {
        let total = max(0, Int(displayedTripDurationSec))
        let hours = total / 3600
        let minutes = (total % 3600) / 60
        let seconds = total % 60
        if hours > 0 {
            return String(format: "%d:%02d:%02d", hours, minutes, seconds)
        }
        return String(format: "%02d:%02d", minutes, seconds)
    }

    public static func formatPower(_ watts: Double?, compact: Bool = false) -> String {
        guard let watts else { return compact ? "--" : "-- W" }
        let rounded = Int(watts.rounded())
        if abs(rounded) >= 1000 {
            let kw = Double(rounded) / 1000.0
            return compact ? String(format: "%.1fkW", kw) : String(format: "%.1f kW", kw)
        }
        return compact ? "\(rounded)W" : "\(rounded) W"
    }
}

/// Deterministic, smooth ride telemetry simulator for desk debugging & previewing.
public final class DemoRideSimulator {
    private var elapsed: TimeInterval = 0
    private var distanceKm: Double = 4.28
    private var maxSpeed: Double = 58.6
    private var peakPower: Double = 2860
    private var peakRegen: Double = -580
    private var lastSpeed: Double = 36.0
    private var history: [Double] = []
    private var lastHistoryTick: TimeInterval = -1

    public init() {
        for i in 0..<60 {
            let t = -Double(59 - i) * 0.35
            history.append(Self.speedAt(t))
        }
        lastSpeed = history.last ?? 36.0
    }

    private static func speedAt(_ t: TimeInterval) -> Double {
        let wave1 = sin(t * 0.22 + 0.5)
        let wave2 = sin(t * 0.57 + 1.2)
        let wave3 = cos(t * 0.13)
        let raw = 38.0 + 21.0 * wave1 + 9.5 * wave2 + 6.0 * wave3
        return min(max(raw, 0), 76.0)
    }

    public func reset() {
        elapsed = 0
        distanceKm = 0
        maxSpeed = 0
        peakPower = 0
        peakRegen = 0
        lastSpeed = 0
        history.removeAll()
        lastHistoryTick = -1
    }

    public func advance(
        dt: TimeInterval,
        dashboardConnected: Bool,
        batteryLevel: Double = 0.84,
        navSimpleMode: Bool = false,
        includeNavigation: Bool = true,
        includeTirePressure: Bool = true
    ) -> TelemetrySnapshot {
        let step = min(max(dt, 0.001), 0.25)
        elapsed += step

        let speed = Self.speedAt(elapsed)
        let accelMps2 = ((speed - lastSpeed) / 3.6) / step
        let gForce = min(max(accelMps2 / 9.81 * 2.2, -1.0), 1.0)
        lastSpeed = speed

        // Realistic electric two-wheeler power profile: cruise drag + strong acceleration draw / regen braking
        let cruiseWatts = speed > 1.0 ? (140.0 + speed * 14.5 + speed * speed * 0.14) : 0.0
        let rawWatts: Double
        if accelMps2 < -0.25 && speed > 4.0 {
            rawWatts = max(-1100.0, accelMps2 * 460.0)
        } else {
            rawWatts = min(3600.0, max(0.0, cruiseWatts + accelMps2 * 920.0))
        }
        if rawWatts > peakPower { peakPower = rawWatts }
        if rawWatts < peakRegen { peakRegen = rawWatts }

        distanceKm += (speed / 3600.0) * step
        maxSpeed = max(maxSpeed, speed)

        let heading = (42.0 + elapsed * 4.5 + 35.0 * sin(elapsed * 0.18))
            .truncatingRemainder(dividingBy: 360)
        let altitude = 38.0 + 14.0 * sin(elapsed * 0.07)

        if elapsed - lastHistoryTick >= 0.35 || history.isEmpty {
            lastHistoryTick = elapsed
            history.append(speed)
            if history.count > 60 {
                history.removeFirst(history.count - 60)
            }
        }

        let avg = elapsed > 1 ? min(maxSpeed, max(28.4, (distanceKm / ((elapsed + 510) / 3600.0)))) : speed
        let demoGearRaw: Int = speed >= 58.0 ? 5 : (speed >= 32.0 ? 3 : 2)
        let demoGear = VehicleGearReading(
            rawValue: demoGearRaw,
            label: VehicleGearReading.ninebotLabel(forRaw: demoGearRaw) ?? "D",
            source: .demo,
            isSamplePreview: true
        )

        return TelemetrySnapshot(
            speedKmh: speed,
            maxSpeedKmh: maxSpeed,
            avgSpeedKmh: avg,
            tripDistanceKm: distanceKm,
            tripDurationSec: elapsed + 510,
            altitudeMeters: altitude,
            headingDegrees: heading < 0 ? heading + 360 : heading,
            gpsAccuracyMeters: 3.8,
            hasGPSFix: true,
            longitudinalG: gForce,
            telemetrySource: .demo,
            vehiclePowerWatts: rawWatts,
            peakPowerWatts: peakPower,
            peakRegenWatts: peakRegen,
            vehicleBatteryPercent: 86,
            vehicleBatteryVoltage: 79.4,
            batterySourceKind: .demo,
            batteryNominalVoltage: 72,
            batteryIsEstimated: false,
            vehicleRangeKm: max(12.0, 58.5 - distanceKm * 0.8),
            vehicleMainPowerOn: true,
            bleConnected: false,
            batteryLevel: batteryLevel,
            isCharging: false,
            speedHistory: history,
            timestamp: Date(),
            isSimulated: true,
            dashboardConnected: dashboardConnected,
            maxScaleKmh: 80,
            navigation: includeNavigation
                ? CyclingNavigationEngine.makeDemoHUDState(
                    elapsedSec: elapsed,
                    speedKmh: speed,
                    headingDegrees: heading < 0 ? heading + 360 : heading,
                    simpleMode: navSimpleMode
                )
                : nil,
            tirePressure: includeTirePressure
                ? TirePressureReading(
                    frontPressureBar: 2.4,
                    frontTemperatureC: 25.0 + min(4.0, elapsed * 0.02),
                    rearPressureBar: 2.6,
                    rearTemperatureC: 30.0 + min(5.0, elapsed * 0.025),
                    isSamplePreview: true
                )
                : TirePressureReading(),
            vehicleGear: demoGear
        )
    }
}
