// Copyright (c) 2026 Fancy (zyfzsi) <https://github.com/zyfzsi/NinebotDash>
// SPDX-License-Identifier: GPL-3.0-only
// Licensed under the GNU General Public License v3.0 with additional terms under Section 7 (see NOTICE).
// Modified 2026-12-04 by chang797 for upstream review.

#if os(iOS)
import CoreGraphics
import Darwin
import Foundation
import Network
import SwiftUI
import UIKit

#if canImport(NinebotDashCore)
import NinebotDashCore
#endif

/// Isolated 30 FPS preview frame store so updating the rendered CGImage only invalidates
/// the preview canvas instead of re-evaluating the entire ContentView & log list every 33 ms.
@MainActor
final class DashboardPreviewStore: ObservableObject {
    @Published var image: CGImage?
}

/// Dedicated non-MainActor offscreen rendering & streaming loop so lock-screen/background
/// frames keep running smoothly with clean actor isolation.
private final class RenderPipeline {
    private let queue = DispatchQueue(label: "NinebotDash.render", qos: .userInitiated)
    private let lock = NSLock()

    private let renderer: DashboardRenderer
    private let simulator = DemoRideSimulator()
    private let displayAnimator = DisplayTelemetryAnimator()
    private let nitroEngine = NitroBoostEngine()
    private let frameGate = DashboardFrameGate(idleKeepaliveInterval: 0.5)
    private let batteryResolver = BatteryTelemetryResolver()
    private let streamer: NinebotStreamer
    private let previewServer: HTTPPreviewServer
    private let sensorProvider: LocationMotionProvider
    private let bleClient: NinebotBLETelemetryClient
    private let externalControllerClient: ExternalControllerBLEClient
    private let smartBMSClient: SmartBMSBLEClient
    private let bleTransport: CoreBluetoothTransport
    private let navEngine: CyclingNavigationEngine
    private let tileProcessor: DarkMapTileProcessor
    /// Amap weather + rain alert (Spec §5.2); reuses the rider's navigation Amap Key.
    private let weatherService = AmapWeatherService(client: AmapWebServiceClient())
    /// Demo-mode rain alert anchor so the shared banner can be previewed without a Key.
    private var demoWeatherSinceSec: Double = 0

    private var themeSelection: ThemeSelection = .builtin(.cyberSport)
    private var themeDescriptor: AnyThemeDescriptor = AnyThemeDescriptor(builtin: .cyberSport)
    private var dashboardModel: NinebotDashboardModel = .fiveInch
    private var phoneDashboardProfile: DashScreenProfile? = nil
    private var demoMode: Bool = false
    private var demoNavigationEnabled: Bool = false
    private var demoTirePressureEnabled: Bool = true
    private var demoNitroState: String = "auto"
    private var ninebotRangeMode: NinebotRangeMode = .standard
    private var preferBLE: Bool = true
    private var controllerConfig: ExternalControllerConfig = .default
    private var bmsConfig: BMSConfig = .default
    private var maxScaleKmh: Double = 80
    private var streaming: Bool = false
    private var antiPreemptKeepalive: Bool = false
    private var appForeground: Bool = true
    private var targetIP: String = "192.168.1.1"
    private var batteryLevel: Double = 0.85
    private var isCharging: Bool = false
    private var batterySettings: BatterySettingsConfig = .default
    private var xiaohaReading: XiaohaBatteryReading?
    private var amapKey: String = ""
    private var darkMapBackdropEnabled: Bool = true
    private var navNorthUpEnabled: Bool = false
    private var navSimpleModeEnabled: Bool = false
    private var weatherAlertEnabled: Bool = true
    private var nitroConfig: NitroBoostConfig = .default
    private var activeWallpaperThemeId: String? = nil
    private var activeWallpaperPresentation: WallpaperPresentation = WallpaperPresentation()
    private var wasNitroActive: Bool = false
    private var bleSpeedHistory: [Double] = []
    private var lastBLEHistoryAt: Double = 0

    private var timer: DispatchSourceTimer?
    private var configuredFps: Int = 15
    private var isTimerPaused: Bool = false
    private var lastTickUptime: Double = ProcessInfo.processInfo.systemUptime
    private var lastHTTPPreviewEncodeUptime: Double = 0
    private var lastHTTPStatusUpdateUptime: Double = 0
    private var cachedLocalIP: String = LocalNetworkAddress.preferredIPv4()
    private var lastLocalIPRefreshUptime: Double = 0
    private var lastReportedSource: TelemetrySource?
    private var lastReportedBattery: ResolvedBatteryState?
    private var lastReportedNavUptime: Double = 0
    private var lastReportedNavStatus: NavigationStatus?
    private var lastBLEDiagLogUptime: Double = 0
    private var lastNinebotYieldMode: Bool = false
    private var loggedXiaohaBgHold: Bool = false
    private var lastSnapshot: TelemetrySnapshot?
    private var wasStreamerReady: Bool = false

    private var pendingPreviewImage: CGImage?
    private var isDeliveringPreview: Bool = false

    var onPreviewImage: (@MainActor (CGImage) -> Void)?
    var onTelemetrySourceChanged: ((TelemetrySource) -> Void)?
    var onResolvedBatteryChanged: ((ResolvedBatteryState) -> Void)?
    var onNavigationHUDChanged: ((NavigationHUDState) -> Void)?
    var onNavigationArrived: ((String) -> Void)?
    var onRequestReroute: ((NavigationGeoPoint) -> Void)?
    var onDiagnosticLog: ((String, String) -> Void)?

    init(
        hotThemeStore: HotThemeStore,
        streamer: NinebotStreamer,
        previewServer: HTTPPreviewServer,
        sensorProvider: LocationMotionProvider,
        bleClient: NinebotBLETelemetryClient,
        externalControllerClient: ExternalControllerBLEClient,
        smartBMSClient: SmartBMSBLEClient,
        bleTransport: CoreBluetoothTransport,
        navEngine: CyclingNavigationEngine,
        tileProcessor: DarkMapTileProcessor
    ) {
        self.renderer = DashboardRenderer(hotThemeStore: hotThemeStore)
        self.streamer = streamer
        self.previewServer = previewServer
        self.sensorProvider = sensorProvider
        self.bleClient = bleClient
        self.externalControllerClient = externalControllerClient
        self.smartBMSClient = smartBMSClient
        self.bleTransport = bleTransport
        self.navEngine = navEngine
        self.tileProcessor = tileProcessor
    }

    func evictHotThemeSprites(installId: String) {
        renderer.evictHotThemeSprites(installId: installId)
    }

    func update(
        themeSelection: ThemeSelection? = nil,
        themeDescriptor: AnyThemeDescriptor? = nil,
        dashboardModel: NinebotDashboardModel? = nil,
        demoMode: Bool? = nil,
        demoNavigationEnabled: Bool? = nil,
        demoTirePressureEnabled: Bool? = nil,
        demoNitroState: String? = nil,
        ninebotRangeMode: NinebotRangeMode? = nil,
        preferBLE: Bool? = nil,
        controllerConfig: ExternalControllerConfig? = nil,
        bmsConfig: BMSConfig? = nil,
        maxScaleKmh: Double? = nil,
        streaming: Bool? = nil,
        antiPreemptKeepalive: Bool? = nil,
        appForeground: Bool? = nil,
        targetIP: String? = nil,
        batteryLevel: Double? = nil,
        isCharging: Bool? = nil,
        batterySettings: BatterySettingsConfig? = nil,
        xiaohaReading: XiaohaBatteryReading? = nil,
        clearXiaohaReading: Bool = false,
        amapKey: String? = nil,
        darkMapBackdropEnabled: Bool? = nil,
        navNorthUpEnabled: Bool? = nil,
        navSimpleModeEnabled: Bool? = nil,
        weatherAlertEnabled: Bool? = nil,
        nitroConfig: NitroBoostConfig? = nil,
        phoneDashboardProfile: DashScreenProfile? = nil,
        clearPhoneDashboardProfile: Bool = false
    ) {
        lock.withLock {
            if let themeSelection { self.themeSelection = themeSelection }
            if let themeDescriptor { self.themeDescriptor = themeDescriptor }
            if let dashboardModel { self.dashboardModel = dashboardModel }
            if clearPhoneDashboardProfile {
                self.phoneDashboardProfile = nil
            } else if let phoneDashboardProfile {
                self.phoneDashboardProfile = phoneDashboardProfile
            }
            if let demoMode { self.demoMode = demoMode }
            if let demoNavigationEnabled { self.demoNavigationEnabled = demoNavigationEnabled }
            if let demoTirePressureEnabled { self.demoTirePressureEnabled = demoTirePressureEnabled }
            if let demoNitroState { self.demoNitroState = demoNitroState }
            if let ninebotRangeMode { self.ninebotRangeMode = ninebotRangeMode }
            if let preferBLE { self.preferBLE = preferBLE }
            if let controllerConfig { self.controllerConfig = controllerConfig }
            if let bmsConfig { self.bmsConfig = bmsConfig }
            if let maxScaleKmh { self.maxScaleKmh = maxScaleKmh }
            if let streaming { self.streaming = streaming }
            if let antiPreemptKeepalive { self.antiPreemptKeepalive = antiPreemptKeepalive }
            if let appForeground { self.appForeground = appForeground }
            if let targetIP { self.targetIP = targetIP }
            if let batteryLevel { self.batteryLevel = batteryLevel }
            if let isCharging { self.isCharging = isCharging }
            if let batterySettings { self.batterySettings = batterySettings }
            if clearXiaohaReading {
                self.xiaohaReading = nil
            } else if let xiaohaReading {
                self.xiaohaReading = xiaohaReading
            }
            if let amapKey { self.amapKey = amapKey }
            if let darkMapBackdropEnabled { self.darkMapBackdropEnabled = darkMapBackdropEnabled }
            if let navNorthUpEnabled { self.navNorthUpEnabled = navNorthUpEnabled }
            if let navSimpleModeEnabled { self.navSimpleModeEnabled = navSimpleModeEnabled }
            if let weatherAlertEnabled { self.weatherAlertEnabled = weatherAlertEnabled }
            if let nitroConfig { self.nitroConfig = nitroConfig }
        }
        if weatherAlertEnabled == false {
            weatherService.clear()
        }
    }

    func resetBatteryEstimator() {
        queue.async { [weak self] in
            self?.batteryResolver.resetEstimator()
        }
    }

    func resetSimulator() {
        queue.async { [weak self] in
            self?.simulator.reset()
            self?.displayAnimator.reset()
            self?.nitroEngine.reset()
            self?.wasNitroActive = false
            self?.frameGate.reset()
            self?.bleSpeedHistory.removeAll()
        }
    }

    func resetFrameGate() {
        queue.async { [weak self] in
            self?.frameGate.reset()
        }
    }

    func releaseOversizedBuffers() {
        queue.async { [weak self] in
            self?.renderer.releaseOversizedPixelBufferPools()
        }
    }

    func setCustomWallpaper(
        _ image: CGImage?,
        forThemeId themeId: String?,
        supportsWallpaper: Bool,
        config: CustomWallpaperConfig
    ) {
        let presentation = config.toPresentation(hasImage: image != nil)
        renderer.setCustomWallpaper(
            image,
            forThemeId: themeId,
            supportsCustomWallpaper: supportsWallpaper,
            config: config
        )
        lock.withLock {
            self.activeWallpaperThemeId = (image != nil && supportsWallpaper) ? themeId : nil
            self.activeWallpaperPresentation = presentation
        }
        queue.async { [weak self] in
            self?.frameGate.reset()
        }
    }

    func startTimer(fps: Int) {
        queue.async { [weak self] in
            guard let self else { return }
            self.configuredFps = max(12, min(60, fps))
            self.rebuildTimerOnQueue()
        }
    }

    func setPaused(_ paused: Bool) {
        queue.async { [weak self] in
            guard let self, self.isTimerPaused != paused else { return }
            self.isTimerPaused = paused
            if !paused {
                self.frameGate.reset()
            }
            self.rebuildTimerOnQueue()
        }
    }

    private func rebuildTimerOnQueue() {
        timer?.cancel()
        timer = nil
        guard !isTimerPaused else { return }

        lastTickUptime = ProcessInfo.processInfo.systemUptime
        // Exact nanosecond cadence avoids integer-ms truncation drift (e.g. 33 ms -> 30.3+ FPS)
        // that can gradually build up a decode queue on the Ninebot 5-inch TFT receiver.
        let intervalNs = Int((1_000_000_000.0 / Double(configuredFps)).rounded())
        let timerLeeway: DispatchTimeInterval = configuredFps >= 60 ? .microseconds(500) : .milliseconds(2)
        let t = DispatchSource.makeTimerSource(queue: queue)
        t.schedule(deadline: .now(), repeating: .nanoseconds(intervalNs), leeway: timerLeeway)
        t.setEventHandler(handler: { [weak self] in
            self?.tickOnQueue()
        })
        timer = t
        t.resume()
    }

    private func tickOnQueue() {
        let now = ProcessInfo.processInfo.systemUptime
        let dt = now - lastTickUptime
        lastTickUptime = now

        var curWeatherAlert = true
        var curNitroCfg = NitroBoostConfig.default
        var curDemoNitroState = "auto"
        var curPhoneProfile: DashScreenProfile? = nil
        var curNorthUp = false
        var curWallpaperThemeId: String? = nil
        var curWallpaperPresentation = WallpaperPresentation()
        var curSelection: ThemeSelection = .builtin(.cyberSport)
        let (curThemeDesc, curModel, curDemo, curDemoNav, curDemoTire, curRangeMode, curPreferBLE, curCtrlCfg, curBmsCfg, curMaxScale, curStreaming, curAntiPreempt, curForeground, curTarget, curBat, curChg, curBatCfg, curXiaoha, curAmapKey, curDarkMap, curSimpleNav) = lock.withLock {
            curWeatherAlert = weatherAlertEnabled
            curNitroCfg = nitroConfig
            curDemoNitroState = demoNitroState
            curPhoneProfile = phoneDashboardProfile
            curNorthUp = navNorthUpEnabled
            curWallpaperThemeId = activeWallpaperThemeId
            curWallpaperPresentation = activeWallpaperPresentation
            curSelection = themeSelection
            return (themeDescriptor, dashboardModel, demoMode, demoNavigationEnabled, demoTirePressureEnabled, ninebotRangeMode, preferBLE, controllerConfig, bmsConfig, maxScaleKmh, streaming, antiPreemptKeepalive, appForeground, targetIP, batteryLevel, isCharging, batterySettings, xiaohaReading, amapKey, darkMapBackdropEnabled, navSimpleModeEnabled)
        }
        let hasHTTPStream = previewServer.hasActiveStreamClients
        let streamerReady = curStreaming && streamer.acceptsVideoFrames
        if streamerReady && !wasStreamerReady {
            frameGate.reset()
        }
        wasStreamerReady = streamerReady
        if !BackgroundPowerPolicy.shouldRunRenderLoop(
            appForeground: curForeground,
            isStreaming: curStreaming,
            streamerAcceptsVideoFrames: streamerReady,
            hasHTTPStreamClients: hasHTTPStream
        ) {
            return
        }
        let stats = streamer.stats

        var snap: TelemetrySnapshot
        var rawBLESpeedForDiag: Double?
        var compensatedSpeedForDiag: Double?
        var diagRawGpsKmh: Double = 0
        var diagForwardAccelMps2: Double = 0
        var bleSpeedAgeSec: TimeInterval?
        var activeDirectSpeedHz: Double = 0
        var sourceSwitchReason: String?
        let resolvedBat: ResolvedBatteryState

        if curDemo {
            if lastNinebotYieldMode {
                lastNinebotYieldMode = false
                bleClient.setExternalControllerYieldMode(false)
            }
            snap = simulator.advance(
                dt: dt,
                dashboardConnected: stats.isConnected,
                batteryLevel: curBat >= 0 ? curBat : 0.85,
                navSimpleMode: curSimpleNav,
                includeNavigation: curDemoNav,
                includeTirePressure: curDemoTire
            )
            snap.maxScaleKmh = curMaxScale
            snap.isCharging = curChg
            resolvedBat = batteryResolver.resolve(
                isDemoMode: true,
                demoPercent: snap.vehicleBatteryPercent,
                demoVoltage: snap.vehicleBatteryVoltage,
                bleConnected: false,
                bleBatteryPercent: nil,
                bleVoltageVolts: nil,
                blePowerWatts: nil,
                xiaohaReading: nil,
                config: curBatCfg,
                uptime: now
            )
            sourceSwitchReason = "已进入模拟骑行模式"
        } else {
            let baseSnap = sensorProvider.currentSnapshot(
                dashboardConnected: stats.isConnected,
                maxScaleKmh: curMaxScale,
                batteryLevel: curBat,
                isCharging: curChg
            )
            let bleConnected = bleClient.state.isConnected
            let ble = bleClient.telemetry
            let ctrlConnected = externalControllerClient.state.isConnected
            let ctrl = externalControllerClient.telemetry
            let bmsStateSnapshot = smartBMSClient.state
            let bmsConnected = bmsStateSnapshot.isConnected
            let bmsTel = smartBMSClient.telemetry
            let bmsPowerFallback: Double? = (curBmsCfg.enabled && curBmsCfg.usePowerFallbackWhenNoVehicleOrController && bmsConnected)
                ? bmsTel.dischargePowerWatts
                : nil

            var ctrlImuDeltaKmh: Double = 0
            if curCtrlCfg.enabled && curCtrlCfg.useControllerSpeed && ctrlConnected {
                let rawAge = ctrl.lastSpeedUpdatedUptime.map { max(0, now - $0) } ?? 0
                let leadWindow = min(1.0, TelemetrySourceArbiter.defaultControllerBaseLagSec + min(rawAge, 0.45))
                let lead = sensorProvider.controllerLeadDiagnostics(windowSec: leadWindow, nowUptime: now)
                diagRawGpsKmh = lead.rawGpsSpeedKmh
                diagForwardAccelMps2 = lead.forwardAccelMps2
                if curCtrlCfg.imuLeadCompensationEnabled {
                    ctrlImuDeltaKmh = lead.imuDeltaKmh
                }
            }

            let arb = TelemetrySourceArbiter.merge(
                baseGpsSnapshot: baseSnap,
                nowUptime: now,
                preferNinebotBLE: curPreferBLE,
                ninebotConnected: bleConnected,
                ninebotTelemetry: ble,
                ninebotSpeedHz: bleClient.speedPollHz,
                ninebotRangeMode: curRangeMode,
                controllerEnabled: curCtrlCfg.enabled,
                useControllerSpeed: curCtrlCfg.useControllerSpeed,
                controllerConnected: ctrlConnected,
                controllerTelemetry: ctrl,
                controllerSpeedHz: externalControllerClient.speedPollHz,
                controllerImuDeltaKmh: ctrlImuDeltaKmh,
                bmsPowerFallbackWatts: bmsPowerFallback,
                bmsPeakPowerWatts: bmsPowerFallback != nil ? bmsTel.peakPowerWatts : 0,
                bmsPeakRegenWatts: bmsPowerFallback != nil ? bmsTel.peakRegenWatts : 0,
                speedHistory: &bleSpeedHistory,
                lastHistoryUptime: &lastBLEHistoryAt
            )
            snap = arb.snapshot
            rawBLESpeedForDiag = arb.rawDirectSpeedForDiag
            compensatedSpeedForDiag = arb.compensatedDirectSpeedForDiag
            bleSpeedAgeSec = arb.directSpeedAgeSec
            activeDirectSpeedHz = arb.activeDirectSpeedHz
            sourceSwitchReason = arb.sourceSwitchReason

            if arb.controllerOwnsSpeedAndPower != lastNinebotYieldMode {
                lastNinebotYieldMode = arb.controllerOwnsSpeedAndPower
                bleClient.setExternalControllerYieldMode(arb.controllerOwnsSpeedAndPower)
            }

            let allowXiaohaBgHold = curStreaming && !curForeground && bleTransport.isXiaohaBackgroundScanRestricted
            let bmsDevName: String? = {
                if case .connected(let name) = bmsStateSnapshot { return name }
                return curBmsCfg.deviceNameHint.isEmpty ? nil : curBmsCfg.deviceNameHint
            }()
            resolvedBat = batteryResolver.resolve(
                isDemoMode: false,
                demoPercent: nil,
                demoVoltage: nil,
                bleConnected: arb.effectiveBleConnectedForBattery,
                bleBatteryPercent: arb.effectiveBleBatteryPercent,
                bleVoltageVolts: arb.effectiveBleVoltageVolts,
                blePowerWatts: arb.effectiveBlePowerWatts,
                xiaohaReading: curXiaoha,
                config: curBatCfg,
                uptime: now,
                allowStaleXiaohaHold: allowXiaohaBgHold,
                bmsEnabled: curBmsCfg.enabled,
                bmsConnected: bmsConnected,
                bmsTelemetry: bmsTel,
                bmsDeviceName: bmsDevName
            )
            if allowXiaohaBgHold,
               resolvedBat.sourceKind == .xiaohaBLE,
               let age = resolvedBat.xiaohaAgeSec,
               age > batteryResolver.xiaohaStaleTimeoutSec {
                if !loggedXiaohaBgHold {
                    loggedXiaohaBgHold = true
                    let pctText = resolvedBat.percent.map { "\($0)%" } ?? "--"
                    onDiagnosticLog?("小哈广播无 Service UUID，锁屏期间保持最近电量 \(pctText)（最长 30 分钟，解锁/回到前台自动刷新）", "BAT")
                }
            } else if curForeground || (resolvedBat.xiaohaAgeSec ?? 0) <= batteryResolver.xiaohaStaleTimeoutSec {
                loggedXiaohaBgHold = false
            }
        }

        snap.vehicleBatteryPercent = resolvedBat.percent
        snap.vehicleBatteryVoltage = resolvedBat.voltageVolts
        snap.batterySourceKind = resolvedBat.sourceKind
        snap.batteryNominalVoltage = resolvedBat.nominalVoltage
        snap.batteryIsEstimated = resolvedBat.isEstimated

        // Step dual-mode Nitro Boost engine (factory DIS 0x01:0x5E or cross-power algorithmic boost)
        let nbConnForNitro = !curDemo && bleClient.state.isConnected
        let freshNbForNitro = nbConnForNitro ? bleClient.telemetry.freshReadings(at: now) : VehicleBLETelemetry()
        let nitroReading = nitroEngine.step(
            config: curNitroCfg,
            dt: dt,
            speedKmh: snap.speedKmh,
            vehiclePowerWatts: snap.vehiclePowerWatts,
            longitudinalG: snap.longitudinalG,
            batteryNominalVoltage: snap.batteryNominalVoltage,
            batteryVoltageVolts: snap.vehicleBatteryVoltage,
            bleConnected: nbConnForNitro,
            factoryNosPercent: freshNbForNitro.nosPercent,
            factoryNosOpen: freshNbForNitro.nosOpen,
            factoryNosUpdatedUptime: freshNbForNitro.lastNosUpdatedUptime,
            isSimulated: curDemo
        )
        if curDemo && curDemoNitroState == "force" {
            snap.nitro = NitroReading(
                isEnabled: true,
                hasTank: true,
                isOpen: true,
                isActive: true,
                levelPercent: 82.0,
                intensity: 1.0,
                isFactorySource: false,
                colorId: curNitroCfg.colorPreset.rawValue,
                strobeDelaySec: curNitroCfg.strobeDelaySec
            )
        } else if curDemo && curDemoNitroState == "off" {
            snap.nitro = NitroReading(
                colorId: curNitroCfg.colorPreset.rawValue,
                strobeDelaySec: curNitroCfg.strobeDelaySec
            )
        } else {
            snap.nitro = nitroReading
        }
        if nitroReading.isActive && !wasNitroActive {
            let srcLabel = nitroReading.isFactorySource ? "原厂 0x5E 直读" : "算法自适应爆发"
            onDiagnosticLog?("氮气加速已触发（\(srcLabel) · 余量 \(Int(nitroReading.levelPercent.rounded()))%）", "NOS")
        }
        wasNitroActive = nitroReading.isActive

        // Notify UI only when meaningful battery telemetry changes (ignore sub-second Xiaoha age churn)
        let batSignatureChanged: Bool
        if let prev = lastReportedBattery {
            let prevV = prev.voltageVolts.map { Int(($0 * 10.0).rounded()) }
            let curV = resolvedBat.voltageVolts.map { Int(($0 * 10.0).rounded()) }
            batSignatureChanged = prev.percent != resolvedBat.percent
                || prevV != curV
                || prev.sourceKind != resolvedBat.sourceKind
                || prev.nominalVoltage != resolvedBat.nominalVoltage
                || prev.isEstimated != resolvedBat.isEstimated
                || prev.xiaohaDeviceName != resolvedBat.xiaohaDeviceName
                || prev.bmsDeviceName != resolvedBat.bmsDeviceName
                || prev.bmsProtocolLabel != resolvedBat.bmsProtocolLabel
        } else {
            batSignatureChanged = true
        }
        if batSignatureChanged {
            lastReportedBattery = resolvedBat
            onResolvedBatteryChanged?(resolvedBat)
        }

        if lastReportedSource != snap.telemetrySource {
            let prev = lastReportedSource
            lastReportedSource = snap.telemetrySource
            onTelemetrySourceChanged?(snap.telemetrySource)
            if prev != nil, let reason = sourceSwitchReason {
                onDiagnosticLog?(reason, "BLE")
            }
        }

        // BLE uses ultra-low-latency 25 ms first-order tracking; GPS+IMU keeps smooth anti-jump spring.
        snap = displayAnimator.step(target: snap, dt: dt)

        // Inject live Amap cycling navigation state + dark street map backdrop ONLY outside Demo mode
        // (Demo mode and live guidance are strictly mutually exclusive).
        if !curDemo {
            let liveCoord = sensorProvider.latestCoordinate
            let wgsPt = liveCoord.map { NavigationGeoPoint(latitude: $0.latitude, longitude: $0.longitude) }
            let tileQueryGcj = wgsPt.map { GeoCoordMath.wgs84ToGcj02($0) } ?? navEngine.currentRoute?.origin
            var tileAlign: NavigationTileAlignment?
            let navStatusNow = navEngine.currentStatus
            let navSessionActive = navStatusNow == .planning
                || navStatusNow == .navigating
                || navStatusNow == .rerouting
            let fullScreenMap = curThemeDesc.capabilities.usesFullScreenMap
            let effectiveSimpleNav = curSimpleNav && !fullScreenMap
            let wantsMapTiles = curThemeDesc.capabilities.usesMapBackdrop
                && (fullScreenMap || (navSessionActive && !effectiveSimpleNav && curDarkMap))
            if wantsMapTiles, let tileGcj = tileQueryGcj, !curAmapKey.isEmpty {
                let tileStyle: MapTileStyleMode = (fullScreenMap && curThemeDesc.isLightAppearance)
                    ? .originalDaylight
                    : .darkCockpit
                let tile = tileProcessor.resolveTile(
                    for: tileGcj,
                    apiKey: curAmapKey,
                    enabled: true,
                    uptime: now,
                    styleMode: tileStyle,
                    fullScreenCoverage: fullScreenMap
                )
                renderer.setDynamicMapBackdrop(tile?.image)
                if let tile {
                    tileAlign = NavigationTileAlignment(
                        zoom: tile.cell.zoom,
                        centerWorldPx: tile.cell.centerWorldPx,
                        token: tile.token,
                        tileSizePx: tile.tileSizePx
                    )
                }
            } else {
                renderer.setDynamicMapBackdrop(nil)
            }
            let navOut = navEngine.update(
                wgs84Point: wgsPt,
                gpsAccuracyMeters: liveCoord?.accuracyMeters ?? snap.gpsAccuracyMeters,
                headingDegrees: liveCoord?.courseDegrees ?? snap.headingDegrees,
                speedKmh: snap.speedKmh,
                uptime: now,
                tileAlignment: tileAlign,
                fixUptime: liveCoord?.fixUptime,
                simpleMode: effectiveSimpleNav,
                hasValidCourse: liveCoord?.courseDegrees != nil,
                northUp: curNorthUp
            )
            if navOut.hudState.status == .arrived {
                let arrivedDestination = navOut.hudState.destinationName
                let travelMode = navOut.hudState.travelMode
                navEngine.stopNavigation()
                if !fullScreenMap {
                    tileProcessor.clearCache()
                    renderer.setDynamicMapBackdrop(nil)
                }
                let idleHud = navEngine.update(
                    wgs84Point: wgsPt,
                    gpsAccuracyMeters: liveCoord?.accuracyMeters ?? snap.gpsAccuracyMeters,
                    headingDegrees: liveCoord?.courseDegrees ?? snap.headingDegrees,
                    speedKmh: snap.speedKmh,
                    uptime: now,
                    tileAlignment: fullScreenMap ? tileAlign : nil,
                    fixUptime: liveCoord?.fixUptime,
                    simpleMode: effectiveSimpleNav,
                    hasValidCourse: liveCoord?.courseDegrees != nil,
                    northUp: curNorthUp
                ).hudState
                snap.navigation = fullScreenMap ? idleHud : NavigationHUDState(travelMode: travelMode)
                lastReportedNavStatus = .idle
                lastReportedNavUptime = now
                frameGate.reset()
                onNavigationArrived?(arrivedDestination)
            } else {
                snap.navigation = navOut.hudState
                if navOut.shouldRequestReroute, let gcj = navOut.currentGcj02 {
                    onRequestReroute?(gcj)
                }
                if lastReportedNavStatus != navOut.hudState.status || (now - lastReportedNavUptime) >= 0.6 {
                    lastReportedNavStatus = navOut.hudState.status
                    lastReportedNavUptime = now
                    onNavigationHUDChanged?(navOut.hudState)
                }
            }

            // Amap weather + rain alert (Spec §5.2): background refresh every 15 min, same Key as navigation.
            let weatherGcj = wgsPt.map { GeoCoordMath.wgs84ToGcj02($0) }
            if !curAmapKey.isEmpty && curWeatherAlert {
                if let gcj = weatherGcj, weatherService.needsRefresh(key: curAmapKey, gcj02: gcj, uptimeSec: now) {
                    weatherService.markAttempt(key: curAmapKey, uptimeSec: now)
                    let svc = weatherService
                    let key = curAmapKey
                    Task.detached(priority: .utility) {
                        await svc.refresh(key: key, gcj02: gcj)
                    }
                }
                snap.weather = weatherService.current
            } else if weatherService.current.hasData || weatherService.current.rainAlert != 0 {
                weatherService.clear()
            }
            demoWeatherSinceSec = 0
        } else if curWeatherAlert {
            // Simulated ride: sample banner only while the rain alert switch is on.
            renderer.setDynamicMapBackdrop(nil)
            if demoWeatherSinceSec <= 0 {
                demoWeatherSinceSec = snap.timestamp.timeIntervalSinceReferenceDate
            }
            snap.weather = WeatherReading(
                conditionText: "多云",
                temperatureC: 18,
                rainAlert: WeatherReading.alertRainLater,
                alertText: "今天白天有小雨 · 记得带雨具",
                alertSinceSec: demoWeatherSinceSec
            )
        } else {
            renderer.setDynamicMapBackdrop(nil)
            demoWeatherSinceSec = 0
        }

        let isExtCtrlDiag = snap.telemetrySource == .externalController
        let diagInterval: Double = isExtCtrlDiag ? 1.0 : 5.0
        let diagActiveMotion = (rawBLESpeedForDiag ?? 0) >= 0.5
            || snap.speedKmh >= 0.5
            || (isExtCtrlDiag && abs(snap.vehiclePowerWatts ?? 0) >= 100.0)
        if let rawBLE = rawBLESpeedForDiag,
           now - lastBLEDiagLogUptime >= diagInterval,
           diagActiveMotion {
            lastBLEDiagLogUptime = now
            let hz = activeDirectSpeedHz
            let ageMs = (bleSpeedAgeSec ?? 0) * 1000.0
            let pwrStr = TelemetrySnapshot.formatPower(snap.vehiclePowerWatts, compact: true)
            let gearSuffix: String = {
                guard snap.vehicleGear.hasData, let raw = snap.vehicleGear.rawValue else { return "" }
                return " | 档位=\(snap.vehicleGear.label)(\(raw))"
            }()
            if isExtCtrlDiag {
                let comp = compensatedSpeedForDiag ?? rawBLE
                let msg = String(
                    format: "外控 实时遥测：原始=%.1f -> 补偿=%.1f | 仪表=%.1f km/h | GPS=%.1f aFwd=%+.2fm/s² | 刷新=%.1fHz (%.0fms前) | 功率=%@%@",
                    rawBLE, comp, snap.speedKmh, diagRawGpsKmh, diagForwardAccelMps2, hz, ageMs, pwrStr, gearSuffix
                )
                onDiagnosticLog?(msg, "CTRL")
            } else {
                let msg = String(
                    format: "BLE 实时遥测：原始=%.1f | 仪表=%.1f km/h | 车速刷新=%.1fHz (%.0fms前) | 功率=%@%@",
                    rawBLE, snap.speedKmh, hz, ageMs, pwrStr, gearSuffix
                )
                onDiagnosticLog?(msg, "BLE")
            }
        }

        if curThemeDesc.capabilities.supportsCustomWallpaper && curWallpaperThemeId == curThemeDesc.id {
            snap.wallpaper = curWallpaperPresentation
        } else {
            snap.wallpaper = WallpaperPresentation()
        }

        lastSnapshot = snap

        let needHTTPJPEG = hasHTTPStream && (now - lastHTTPPreviewEncodeUptime) >= 0.065
        let needHTTPStatus = hasHTTPStream && (now - lastHTTPStatusUpdateUptime) >= 0.25
        let shouldSendNinebot = streamerReady && frameGate.shouldSend(
            snapshot: snap,
            themeId: curThemeDesc.id,
            capabilities: curThemeDesc.capabilities,
            uptime: now,
            antiPreempt: curAntiPreempt || stats.portConflictDetected,
            antiPreemptInterval: curModel.codec == .jpegUDP ? 0.30 : 0.20
        )

        if (needHTTPJPEG || needHTTPStatus) && (now - lastLocalIPRefreshUptime >= 5.0) {
            lastLocalIPRefreshUptime = now
            cachedLocalIP = LocalNetworkAddress.preferredIPv4()
        }

        let needRender = curForeground || needHTTPJPEG || shouldSendNinebot
        var cgImage: CGImage?
        if needRender {
            let activeProfile = (!curStreaming && curPhoneProfile != nil)
                ? curPhoneProfile!
                : curModel.screenProfile
            guard let pb = renderer.renderPixelBuffer(
                snapshot: snap,
                selection: curSelection,
                screenProfile: activeProfile
            ) else { return }
            if shouldSendNinebot {
                streamer.submitFrame(pb)
            }
            if curForeground || needHTTPJPEG {
                cgImage = renderer.makeCGImage(from: pb)
            }
            if curForeground, let cg = cgImage {
                deliverPreviewImage(cg)
            }
        }

        if needHTTPJPEG || needHTTPStatus {
            let payload = makePreviewStatusPayloadOnQueue(
                snap: snap,
                stats: stats,
                curThemeId: curThemeDesc.id,
                curDemo: curDemo,
                curDemoNav: curDemoNav,
                curDemoTire: curDemoTire,
                curDemoNitroState: curDemoNitroState,
                curNitroColor: curNitroCfg.colorPreset.rawValue,
                curTarget: curTarget
            )

            if needHTTPJPEG, let cg = cgImage, let jpg = renderer.encodeJPEG(from: cg, quality: 0.78) {
                lastHTTPPreviewEncodeUptime = now
                lastHTTPStatusUpdateUptime = now
                previewServer.updateFrame(jpeg: jpg, status: payload)
            } else if needHTTPStatus {
                lastHTTPStatusUpdateUptime = now
                previewServer.updateStatus(payload)
            }
        }
    }

    /// Renders a fresh JPEG on demand for `GET /frame.jpg` when 0 MJPEG `/stream` clients are active,
    /// avoiding periodic background rendering/encoding when nobody is watching the HTTP preview.
    func renderOnDemandJPEG() -> Data? {
        queue.sync {
            let now = ProcessInfo.processInfo.systemUptime
            let (curSelection, curModel, curStreaming, curPhoneProfile) = lock.withLock {
                (themeSelection, dashboardModel, streaming, phoneDashboardProfile)
            }
            let stats = streamer.stats
            let snap = onDemandSnapshotOnQueue(now: now, stats: stats)
            let activeProfile = (!curStreaming && curPhoneProfile != nil)
                ? curPhoneProfile!
                : curModel.screenProfile
            guard let pb = renderer.renderPixelBuffer(
                snapshot: snap,
                selection: curSelection,
                screenProfile: activeProfile
            ),
                  let cg = renderer.makeCGImage(from: pb),
                  let jpg = renderer.encodeJPEG(from: cg, quality: 0.78) else {
                return nil
            }
            lastHTTPPreviewEncodeUptime = now
            return jpg
        }
    }

    /// Builds a fresh status payload on demand for `GET /api/status` when 0 MJPEG `/stream` clients are active.
    func buildOnDemandStatus() -> PreviewStatusPayload {
        queue.sync {
            let now = ProcessInfo.processInfo.systemUptime
            var curDemoNitroState = "auto"
            var curNitroColor = NitroColorPreset.purple.rawValue
            let (curThemeId, curDemo, curDemoNav, curDemoTire, curTarget) = lock.withLock {
                curDemoNitroState = demoNitroState
                curNitroColor = nitroConfig.colorPreset.rawValue
                return (themeDescriptor.id, demoMode, demoNavigationEnabled, demoTirePressureEnabled, targetIP)
            }
            let stats = streamer.stats
            let snap = onDemandSnapshotOnQueue(now: now, stats: stats)
            if now - lastLocalIPRefreshUptime >= 5.0 {
                lastLocalIPRefreshUptime = now
                cachedLocalIP = LocalNetworkAddress.preferredIPv4()
            }
            lastHTTPStatusUpdateUptime = now
            return makePreviewStatusPayloadOnQueue(
                snap: snap,
                stats: stats,
                curThemeId: curThemeId,
                curDemo: curDemo,
                curDemoNav: curDemoNav,
                curDemoTire: curDemoTire,
                curDemoNitroState: curDemoNitroState,
                curNitroColor: curNitroColor,
                curTarget: curTarget
            )
        }
    }

    private func onDemandSnapshotOnQueue(
        now: Double,
        stats: NinebotStreamStats
    ) -> TelemetrySnapshot {
        var curThemeDesc = AnyThemeDescriptor(builtin: .motoSport)
        var curDarkMap = true
        var curNorthUp = false
        var curWallpaperThemeId: String? = nil
        var curWallpaperPresentation = WallpaperPresentation()
        let (curDemo, curDemoNav, curDemoTire, curRangeMode, curPreferBLE, curCtrlCfg, curBmsCfg, curMaxScale, curBat, curChg, curBatCfg, curXiaoha, curSimpleNav, curForeground, curStreaming, curWeatherAlert, curAmapKey) = lock.withLock {
            curThemeDesc = themeDescriptor
            curDarkMap = darkMapBackdropEnabled
            curNorthUp = navNorthUpEnabled
            curWallpaperThemeId = activeWallpaperThemeId
            curWallpaperPresentation = activeWallpaperPresentation
            return (demoMode, demoNavigationEnabled, demoTirePressureEnabled, ninebotRangeMode, preferBLE, controllerConfig, bmsConfig, maxScaleKmh, batteryLevel, isCharging, batterySettings, xiaohaReading, navSimpleModeEnabled, appForeground, streaming, weatherAlertEnabled, amapKey)
        }
        var snap: TelemetrySnapshot
        let resolvedBat: ResolvedBatteryState
        if curDemo {
            snap = simulator.advance(
                dt: 0.016,
                dashboardConnected: stats.isConnected,
                batteryLevel: curBat >= 0 ? curBat : 0.85,
                navSimpleMode: curSimpleNav,
                includeNavigation: curDemoNav,
                includeTirePressure: curDemoTire
            )
            snap.maxScaleKmh = curMaxScale
            snap.isCharging = curChg
            resolvedBat = batteryResolver.resolve(
                isDemoMode: true,
                demoPercent: snap.vehicleBatteryPercent,
                demoVoltage: snap.vehicleBatteryVoltage,
                bleConnected: false,
                bleBatteryPercent: nil,
                bleVoltageVolts: nil,
                blePowerWatts: nil,
                xiaohaReading: nil,
                config: curBatCfg,
                uptime: now
            )
        } else {
            let baseSnap = sensorProvider.currentSnapshot(
                dashboardConnected: stats.isConnected,
                maxScaleKmh: curMaxScale,
                batteryLevel: curBat,
                isCharging: curChg
            )
            let bleConnected = bleClient.state.isConnected
            let ble = bleClient.telemetry
            let ctrlConnected = externalControllerClient.state.isConnected
            let ctrl = externalControllerClient.telemetry
            let bmsStateSnapshot = smartBMSClient.state
            let bmsConnected = bmsStateSnapshot.isConnected
            let bmsTel = smartBMSClient.telemetry
            let bmsPowerFallback: Double? = (curBmsCfg.enabled && curBmsCfg.usePowerFallbackWhenNoVehicleOrController && bmsConnected)
                ? bmsTel.dischargePowerWatts
                : nil
            var tempHistory = bleSpeedHistory
            var tempHistoryAt = lastBLEHistoryAt
            let arb = TelemetrySourceArbiter.merge(
                baseGpsSnapshot: baseSnap,
                nowUptime: now,
                preferNinebotBLE: curPreferBLE,
                ninebotConnected: bleConnected,
                ninebotTelemetry: ble,
                ninebotSpeedHz: bleClient.speedPollHz,
                ninebotRangeMode: curRangeMode,
                controllerEnabled: curCtrlCfg.enabled,
                useControllerSpeed: curCtrlCfg.useControllerSpeed,
                controllerConnected: ctrlConnected,
                controllerTelemetry: ctrl,
                controllerSpeedHz: externalControllerClient.speedPollHz,
                controllerImuDeltaKmh: 0,
                bmsPowerFallbackWatts: bmsPowerFallback,
                bmsPeakPowerWatts: bmsPowerFallback != nil ? bmsTel.peakPowerWatts : 0,
                bmsPeakRegenWatts: bmsPowerFallback != nil ? bmsTel.peakRegenWatts : 0,
                speedHistory: &tempHistory,
                lastHistoryUptime: &tempHistoryAt
            )
            snap = arb.snapshot
            let bmsDevName: String? = {
                if case .connected(let name) = bmsStateSnapshot { return name }
                return curBmsCfg.deviceNameHint.isEmpty ? nil : curBmsCfg.deviceNameHint
            }()
            let allowXiaohaBgHold = !curForeground && (curStreaming || bleTransport.isXiaohaBackgroundScanRestricted)
            resolvedBat = batteryResolver.resolve(
                isDemoMode: false,
                demoPercent: nil,
                demoVoltage: nil,
                bleConnected: arb.effectiveBleConnectedForBattery,
                bleBatteryPercent: arb.effectiveBleBatteryPercent,
                bleVoltageVolts: arb.effectiveBleVoltageVolts,
                blePowerWatts: arb.effectiveBlePowerWatts,
                xiaohaReading: curXiaoha,
                config: curBatCfg,
                uptime: now,
                allowStaleXiaohaHold: allowXiaohaBgHold,
                bmsEnabled: curBmsCfg.enabled,
                bmsConnected: bmsConnected,
                bmsTelemetry: bmsTel,
                bmsDeviceName: bmsDevName
            )
        }
        snap.vehicleBatteryPercent = resolvedBat.percent
        snap.vehicleBatteryVoltage = resolvedBat.voltageVolts
        snap.batterySourceKind = resolvedBat.sourceKind
        snap.batteryNominalVoltage = resolvedBat.nominalVoltage
        snap.batteryIsEstimated = resolvedBat.isEstimated
        if !curDemo {
            let navStatusNow = navEngine.currentStatus
            let navSessionActive = navStatusNow == .planning
                || navStatusNow == .navigating
                || navStatusNow == .rerouting
            let fullScreenMap = curThemeDesc.capabilities.usesFullScreenMap
            if navStatusNow != .idle || fullScreenMap {
                let liveCoord = sensorProvider.latestCoordinate
                let wgsPt = liveCoord.map { NavigationGeoPoint(latitude: $0.latitude, longitude: $0.longitude) }
                let tileQueryGcj = wgsPt.map { GeoCoordMath.wgs84ToGcj02($0) } ?? navEngine.currentRoute?.origin
                let effectiveSimpleNav = curSimpleNav && !fullScreenMap
                let wantsMapTiles = curThemeDesc.capabilities.usesMapBackdrop
                    && (fullScreenMap || (navSessionActive && !effectiveSimpleNav && curDarkMap))
                var tileAlign: NavigationTileAlignment?
                if wantsMapTiles, let tileGcj = tileQueryGcj, !curAmapKey.isEmpty {
                    let tileStyle: MapTileStyleMode = (fullScreenMap && curThemeDesc.isLightAppearance)
                        ? .originalDaylight
                        : .darkCockpit
                    let tile = tileProcessor.resolveTile(
                        for: tileGcj,
                        apiKey: curAmapKey,
                        enabled: true,
                        uptime: now,
                        styleMode: tileStyle,
                        fullScreenCoverage: fullScreenMap
                    )
                    renderer.setDynamicMapBackdrop(tile?.image)
                    if let tile {
                        tileAlign = NavigationTileAlignment(
                            zoom: tile.cell.zoom,
                            centerWorldPx: tile.cell.centerWorldPx,
                            token: tile.token,
                            tileSizePx: tile.tileSizePx
                        )
                    }
                } else {
                    renderer.setDynamicMapBackdrop(nil)
                }
                let navOut = navEngine.update(
                    wgs84Point: wgsPt,
                    gpsAccuracyMeters: liveCoord?.accuracyMeters ?? snap.gpsAccuracyMeters,
                    headingDegrees: liveCoord?.courseDegrees ?? snap.headingDegrees,
                    speedKmh: snap.speedKmh,
                    uptime: now,
                    tileAlignment: tileAlign,
                    fixUptime: liveCoord?.fixUptime,
                    simpleMode: effectiveSimpleNav,
                    hasValidCourse: liveCoord?.courseDegrees != nil,
                    northUp: curNorthUp
                )
                if navOut.hudState.status == .arrived {
                    let arrivedDestination = navOut.hudState.destinationName
                    let travelMode = navOut.hudState.travelMode
                    navEngine.stopNavigation()
                    if !fullScreenMap {
                        tileProcessor.clearCache()
                        renderer.setDynamicMapBackdrop(nil)
                    }
                    let idleHud = navEngine.update(
                        wgs84Point: wgsPt,
                        gpsAccuracyMeters: liveCoord?.accuracyMeters ?? snap.gpsAccuracyMeters,
                        headingDegrees: liveCoord?.courseDegrees ?? snap.headingDegrees,
                        speedKmh: snap.speedKmh,
                        uptime: now,
                        tileAlignment: fullScreenMap ? tileAlign : nil,
                        fixUptime: liveCoord?.fixUptime,
                        simpleMode: effectiveSimpleNav,
                        hasValidCourse: liveCoord?.courseDegrees != nil,
                        northUp: curNorthUp
                    ).hudState
                    snap.navigation = fullScreenMap ? idleHud : NavigationHUDState(travelMode: travelMode)
                    lastReportedNavStatus = .idle
                    lastReportedNavUptime = now
                    frameGate.reset()
                    onNavigationArrived?(arrivedDestination)
                } else {
                    snap.navigation = navOut.hudState
                    if navOut.shouldRequestReroute, let gcj = navOut.currentGcj02 {
                        onRequestReroute?(gcj)
                    }
                }
            }
            if !curAmapKey.isEmpty && curWeatherAlert {
                snap.weather = weatherService.current
            }
        } else if curWeatherAlert {
            if demoWeatherSinceSec <= 0 {
                demoWeatherSinceSec = snap.timestamp.timeIntervalSinceReferenceDate
            }
            snap.weather = WeatherReading(
                conditionText: "多云",
                temperatureC: 18,
                rainAlert: WeatherReading.alertRainLater,
                alertText: "今天白天有小雨 · 记得带雨具",
                alertSinceSec: demoWeatherSinceSec
            )
        }
        if curThemeDesc.capabilities.supportsCustomWallpaper && curWallpaperThemeId == curThemeDesc.id {
            snap.wallpaper = curWallpaperPresentation
        } else {
            snap.wallpaper = WallpaperPresentation()
        }

        lastSnapshot = snap
        return snap
    }

    private func makePreviewStatusPayloadOnQueue(
        snap: TelemetrySnapshot,
        stats: NinebotStreamStats,
        curThemeId: String,
        curDemo: Bool,
        curDemoNav: Bool,
        curDemoTire: Bool,
        curDemoNitroState: String,
        curNitroColor: String,
        curTarget: String
    ) -> PreviewStatusPayload {
        PreviewStatusPayload(
            theme: curThemeId,
            demoMode: curDemo,
            demoNavEnabled: curDemoNav,
            demoTirePressureEnabled: curDemoTire,
            demoNitroState: curDemoNitroState,
            nitroColor: curNitroColor,
            nitroActive: snap.nitro.isActive,
            speedKmh: snap.speedKmh,
            maxSpeedKmh: snap.maxSpeedKmh,
            tripDistanceKm: snap.tripDistanceKm,
            leanAngleDeg: snap.leanAngleDeg,
            vehiclePowerWatts: snap.vehiclePowerWatts,
            vehicleBatteryPercent: snap.vehicleBatteryPercent,
            vehicleBatteryVoltage: snap.vehicleBatteryVoltage,
            batterySource: snap.batterySourceKind.rawValue,
            batteryEstimated: snap.batteryIsEstimated,
            vehicleRangeKm: snap.vehicleRangeKm,
            frontTireBar: snap.tirePressure.frontPressureBar,
            rearTireBar: snap.tirePressure.rearPressureBar,
            frontTireTempC: snap.tirePressure.frontTemperatureC,
            rearTireTempC: snap.tirePressure.rearTemperatureC,
            vehicleGearLabel: snap.vehicleGear.hasData ? snap.vehicleGear.label : nil,
            vehicleGearRaw: snap.vehicleGear.rawValue,
            vehicleGearSource: snap.vehicleGear.source.rawValue,
            bleConnected: snap.bleConnected,
            telemetrySource: snap.telemetrySource.rawValue,
            ninebotRunning: stats.isRunning,
            ninebotConnected: stats.isConnected,
            ninebotStatus: stats.isRunning ? stats.statusText : "未推流（HTTP 预览中）",
            ninebotTargetIP: curTarget,
            currentFps: stats.currentFps,
            currentKbps: stats.currentKbps,
            framesSent: stats.framesSent,
            localIP: cachedLocalIP,
            httpPort: previewServer.port
        )
    }

    /// Latest-frame-wins MainActor preview delivery so slow UI frames never build up a stale backlog.
    private func deliverPreviewImage(_ cg: CGImage) {
        let shouldDispatch: Bool = lock.withLock {
            pendingPreviewImage = cg
            if isDeliveringPreview {
                return false
            }
            isDeliveringPreview = true
            return true
        }
        guard shouldDispatch else { return }
        Task { @MainActor [weak self] in
            guard let self else { return }
            let latest: CGImage? = self.lock.withLock {
                defer {
                    self.pendingPreviewImage = nil
                    self.isDeliveringPreview = false
                }
                return self.pendingPreviewImage
            }
            if let latest {
                self.onPreviewImage?(latest)
            }
        }
    }
}

/// Publish one snapshot for a burst of advertisements. Only the open picker observes it.
@MainActor
final class AccessoryDeviceScan: ObservableObject {
    @Published private(set) var snapshot = AccessoryScanResults()
    private var results: AccessoryScanResults?
    private var pendingUpdate: Task<Void, Never>?

    func start(matching: @escaping (BLEDiscoveredDevice) -> Bool = { _ in false }) {
        guard results == nil else { return }
        snapshot = AccessoryScanResults(matching: matching)
        results = snapshot
    }

    func stop() {
        pendingUpdate?.cancel()
        pendingUpdate = nil
        results = nil
    }

    func receive(_ device: BLEDiscoveredDevice) {
        guard results?.record(device) == true, pendingUpdate == nil else { return }
        pendingUpdate = Task { [weak self] in
            do { try await Task.sleep(nanoseconds: 350_000_000) } catch { return }
            guard let self, !Task.isCancelled, let results = self.results else { return }
            self.snapshot = results
            self.pendingUpdate = nil
        }
    }
}

enum GitImportOutcome: Sendable {
    case installed(InstalledHotTheme, usedNodeName: String)
    case monorepoSelection(source: ParsedGitSource, ref: String, subpaths: [String])
}

@MainActor
final class DashboardController: ObservableObject {
    let hotThemeStore = HotThemeStore()
    lazy var themeRegistryClient = ThemeRegistryClient(
        accelerator: GitAccelerator(config: gitAccelerationConfig)
    )

    private var isSyncingThemeSelection: Bool = false

    @Published private(set) var activeThemeSelection: ThemeSelection = .builtin(.cyberSport)
    @Published private(set) var installedHotThemes: [InstalledHotTheme] = []
    @Published private(set) var availableHotThemeUpdates: [String: ThemeRegistryEntry] = [:]
    @Published private(set) var hotThemeChangeCounter: Int = 0
    @Published private(set) var isCheckingHotThemeUpdates: Bool = false
    @Published private(set) var isUpdatingHotThemes: Bool = false
    @Published var hotThemeUpdateBannerDismissed: Bool = false
    @Published var pendingImportedThemeNotice: String? = nil
    private var hasTriggeredInitialHotThemeUpdateCheck: Bool = false

    @Published var gitAccelerationConfig: GitAccelerationConfig = GitAccelerationConfig() {
        didSet {
            guard oldValue != gitAccelerationConfig else { return }
            themeRegistryClient.accelerator.config = gitAccelerationConfig
            if let data = try? JSONEncoder().encode(gitAccelerationConfig) {
                UserDefaults.standard.set(data, forKey: "nd_git_accel_config")
            }
        }
    }

    var activeThemeDescriptor: AnyThemeDescriptor {
        let upd = activeThemeSelection.hotInstallId.flatMap { availableHotThemeUpdates[$0]?.version }
        switch activeThemeSelection {
        case .builtin(let t):
            return AnyThemeDescriptor(builtin: t)
        case .hot(let installId):
            if let installed = hotThemeStore.installedTheme(for: installId) {
                return AnyThemeDescriptor(hot: installed, hasUpdate: upd != nil, availableUpdateVersion: upd)
            }
            return AnyThemeDescriptor(builtin: .cyberSport)
        }
    }

    var allThemeDescriptors: [AnyThemeDescriptor] {
        let updVersions = availableHotThemeUpdates.mapValues(\.version)
        return hotThemeStore.allDescriptors(updateVersions: updVersions)
    }

    @Published var selectedTheme: DashboardTheme = .cyberSport {
        didSet {
            guard !isSyncingThemeSelection else { return }
            selectThemeSelection(.builtin(selectedTheme))
        }
    }

    func selectThemeSelection(_ selection: ThemeSelection) {
        let resolved: ThemeSelection
        switch selection {
        case .builtin(let t):
            resolved = .builtin(t)
        case .hot(let installId):
            resolved = hotThemeStore.isInstalled(installId) ? .hot(installId) : .builtin(.cyberSport)
        }
        activeThemeSelection = resolved
        if case .builtin(let t) = resolved, selectedTheme != t {
            isSyncingThemeSelection = true
            selectedTheme = t
            isSyncingThemeSelection = false
        }
        let desc = activeThemeDescriptor
        UserDefaults.standard.set(resolved.storageKey, forKey: "nd_theme")
        pipeline.update(themeSelection: resolved, themeDescriptor: desc)
        syncActiveThemeWallpaperToPipeline()
        syncGearPollingModeToBLEClient()
        syncTFTNaviThemeToBLEClient(forceSend: false)
    }

    func refreshInstalledHotThemesList() {
        let installed = hotThemeStore.installedThemes()
        installedHotThemes = installed
        var nextIds = Set(wallpaperThemesWithImage.map(\.rawValue))
        for hot in installed where wallpaperStore.hasImage(forThemeId: hot.installId, supportsCustomWallpaper: hot.manifest.resolvedCapabilities.supportsCustomWallpaper) {
            nextIds.insert(hot.installId)
        }
        wallpaperThemeIdsWithImage = nextIds
        hotThemeChangeCounter &+= 1
        if case .hot = activeThemeSelection {
            syncActiveThemeWallpaperToPipeline()
        }
    }

    func refreshThemeRegistry(force: Bool = false) async throws -> RegistryFetchResult {
        let res = try await themeRegistryClient.fetchRegistryIndex(forceRefresh: force)
        let updates = ThemeRegistryClient.availableUpdates(installed: hotThemeStore.installedThemes(), index: res.index)
        var merged = availableHotThemeUpdates
        let registryIds = Set(res.index.themes.map(\.installId))
        for id in registryIds {
            if let upd = updates[id] {
                merged[id] = upd
            } else {
                merged.removeValue(forKey: id)
            }
        }
        availableHotThemeUpdates = merged
        hotThemeChangeCounter &+= 1
        return res
    }

    var hotThemeUpdateSummaryText: String {
        let sorted = availableHotThemeUpdates.values.sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
        guard !sorted.isEmpty else { return "" }
        if sorted.count == 1, let only = sorted.first {
            return "\(only.name) → v\(only.version)"
        }
        let preview = sorted.prefix(2).map { "\($0.name) v\($0.version)" }.joined(separator: "、")
        return sorted.count > 2 ? "\(preview) 等 \(sorted.count) 个主题" : preview
    }

    func dismissHotThemeUpdateBanner() {
        hotThemeUpdateBannerDismissed = true
    }

    func checkHotThemeUpdates(manual: Bool = false) {
        guard !isCheckingHotThemeUpdates else { return }
        hasTriggeredInitialHotThemeUpdateCheck = true
        let installed = hotThemeStore.installedThemes()
        let hasOnlineThemes = installed.contains { $0.sourceKind == .registry || $0.sourceKind == .git }
        guard manual || hasOnlineThemes else { return }

        isCheckingHotThemeUpdates = true
        let client = themeRegistryClient
        Task { [weak self] in
            let updates = await client.checkInstalledThemeUpdates(installed: installed, forceRefresh: true)
            await MainActor.run {
                guard let self else { return }
                self.isCheckingHotThemeUpdates = false
                let previousKeys = Set(self.availableHotThemeUpdates.keys)
                let newKeys = Set(updates.keys)
                self.availableHotThemeUpdates = updates
                if !updates.isEmpty && (manual || newKeys != previousKeys) {
                    self.hotThemeUpdateBannerDismissed = false
                }
                self.hotThemeChangeCounter &+= 1
                if !updates.isEmpty {
                    let summary = self.hotThemeUpdateSummaryText
                    self.appendLog("发现 \(updates.count) 个热加载主题有更新：\(summary)", category: "UPD")
                } else if manual {
                    self.appendLog("已安装的热加载主题均已是最新版本", category: "UPD")
                }
            }
        }
    }

    @discardableResult
    func updateInstalledHotTheme(installId: String) async throws -> InstalledHotTheme? {
        guard let entry = availableHotThemeUpdates[installId] else { return nil }
        let shouldActivate = (activeThemeSelection == .hot(installId))
        if entry.commitSha.isEmpty {
            let outcome = try await importHotThemeFromGitURL(
                entry.repo,
                selectedSubpath: entry.subpath.isEmpty ? nil : entry.subpath,
                activate: shouldActivate
            )
            availableHotThemeUpdates.removeValue(forKey: installId)
            hotThemeChangeCounter &+= 1
            if case .installed(let inst, _) = outcome {
                return inst
            }
            return hotThemeStore.installedTheme(for: installId)
        } else {
            return try await installHotThemeFromRegistry(entry, activate: shouldActivate)
        }
    }

    func updateAllHotThemes() async {
        guard !isUpdatingHotThemes else { return }
        let pendingIds = Array(availableHotThemeUpdates.keys)
        guard !pendingIds.isEmpty else { return }
        isUpdatingHotThemes = true
        defer { isUpdatingHotThemes = false }

        var succeeded = 0
        var failedNames: [String] = []
        for id in pendingIds {
            let name = availableHotThemeUpdates[id]?.name ?? id
            do {
                _ = try await updateInstalledHotTheme(installId: id)
                succeeded += 1
            } catch {
                failedNames.append("\(name)（\(error.localizedDescription)）")
            }
        }
        if failedNames.isEmpty {
            appendLog("已完成 \(succeeded) 个热加载主题更新", category: "UPD")
        } else {
            let msg = succeeded > 0
                ? "已更新 \(succeeded) 个主题，以下更新失败：\(failedNames.joined(separator: "；"))"
                : "主题更新失败：\(failedNames.joined(separator: "；"))"
            pendingImportedThemeNotice = msg
            appendLog(msg, category: "UPD")
        }
    }

    @discardableResult
    func installHotThemeFromRegistry(_ entry: ThemeRegistryEntry, activate: Bool = true) async throws -> InstalledHotTheme {
        let downloaded = try await themeRegistryClient.downloadTheme(from: entry)
        let store = hotThemeStore
        let installed = try await Task.detached(priority: .userInitiated) {
            try store.installFromFileMap(
                downloaded.files,
                sourceKind: downloaded.sourceKind,
                sourceURL: downloaded.sourceURL,
                ownerSlug: downloaded.ownerSlug,
                subpath: downloaded.subpath,
                originSubpath: downloaded.originSubpath,
                sourceRef: downloaded.sourceRef,
                commitSha: downloaded.commitSha,
                overrideInstallId: downloaded.overrideInstallId
            )
        }.value
        pipeline.evictHotThemeSprites(installId: installed.installId)
        availableHotThemeUpdates.removeValue(forKey: installed.installId)
        refreshInstalledHotThemesList()
        if activate {
            selectThemeSelection(.hot(installed.installId))
        }
        appendLog("已从官方市场安装热加载主题「\(installed.manifest.name)」v\(installed.manifest.version)（节点：\(downloaded.usedNodeName)）", category: "SYS")
        return installed
    }

    func importHotThemeFromGitURL(
        _ rawURL: String,
        selectedSubpath: String? = nil,
        activate: Bool = true
    ) async throws -> GitImportOutcome {
        let result = try await themeRegistryClient.importFromURL(rawURL, selectedSubpath: selectedSubpath)
        switch result {
        case .monorepoSelection(let source, let ref, let subpaths):
            return .monorepoSelection(source: source, ref: ref, subpaths: subpaths)
        case .package(let downloaded):
            let store = hotThemeStore
            let installed = try await Task.detached(priority: .userInitiated) {
                try store.installFromFileMap(
                    downloaded.files,
                    sourceKind: downloaded.sourceKind,
                    sourceURL: downloaded.sourceURL,
                    ownerSlug: downloaded.ownerSlug,
                    subpath: downloaded.subpath,
                    originSubpath: downloaded.originSubpath,
                    sourceRef: downloaded.sourceRef,
                    commitSha: downloaded.commitSha,
                    overrideInstallId: downloaded.overrideInstallId
                )
            }.value
            pipeline.evictHotThemeSprites(installId: installed.installId)
            availableHotThemeUpdates.removeValue(forKey: installed.installId)
            refreshInstalledHotThemesList()
            if activate {
                selectThemeSelection(.hot(installed.installId))
            }
            appendLog("已从 Git/链接导入热加载主题「\(installed.manifest.name)」v\(installed.manifest.version)（节点：\(downloaded.usedNodeName)）", category: "SYS")
            return .installed(installed, usedNodeName: downloaded.usedNodeName)
        }
    }

    @discardableResult
    func importHotThemeFromLocalFileURL(_ url: URL, activate: Bool = true) throws -> InstalledHotTheme {
        let scoped = url.startAccessingSecurityScopedResource()
        defer {
            if scoped { url.stopAccessingSecurityScopedResource() }
        }
        let data = try Data(contentsOf: url)
        let installed = try hotThemeStore.installFromZipData(
            data,
            sourceKind: .zip,
            sourceURL: url.lastPathComponent,
            ownerSlug: "local"
        )
        pipeline.evictHotThemeSprites(installId: installed.installId)
        refreshInstalledHotThemesList()
        if activate {
            selectThemeSelection(.hot(installed.installId))
        }
        appendLog("已从本地压缩包导入热加载主题「\(installed.manifest.name)」v\(installed.manifest.version)", category: "SYS")
        return installed
    }

    func uninstallHotTheme(installId: String) {
        let name = hotThemeStore.installedTheme(for: installId)?.manifest.name ?? installId
        let wasActive = (activeThemeSelection == .hot(installId))
        pipeline.evictHotThemeSprites(installId: installId)
        hotThemeStore.uninstall(installId: installId)
        availableHotThemeUpdates.removeValue(forKey: installId)
        wallpaperThemeIdsWithImage.remove(installId)
        wallpaperConfigsById.removeValue(forKey: installId)
        let store = wallpaperStore
        wallpaperIOQueue.async { store.clearWallpaper(forThemeId: installId) }
        if favoriteThemeIds.contains(installId) {
            toggleFavorite(id: installId)
        }
        refreshInstalledHotThemesList()
        if wasActive {
            selectThemeSelection(.builtin(.cyberSport))
        }
        appendLog("已卸载热加载主题「\(name)」", category: "SYS")
    }

    /// Per-theme custom static wallpaper store & published metadata (only the active theme's
    /// single decoded image is held in the live renderer; others stay on disk until needed).
    let wallpaperStore = CustomWallpaperStore()
    @Published private(set) var wallpaperThemesWithImage: Set<DashboardTheme> = []
    @Published private(set) var wallpaperConfigs: [DashboardTheme: CustomWallpaperConfig] = [:]
    @Published private(set) var wallpaperThemeIdsWithImage: Set<String> = []
    @Published private(set) var wallpaperConfigsById: [String: CustomWallpaperConfig] = [:]
    @Published private(set) var wallpaperChangeCounter: Int = 0
    private let wallpaperIOQueue = DispatchQueue(label: "NinebotDash.wallpaperIO", qos: .userInitiated)
    private var wallpaperLoadGeneration: UInt64 = 0

    func wallpaperConfig(forThemeId themeId: String) -> CustomWallpaperConfig {
        (wallpaperConfigsById[themeId] ?? wallpaperStore.config(forThemeId: themeId)).clamped()
    }

    func hasCustomWallpaperImage(forThemeId themeId: String, supportsWallpaper: Bool) -> Bool {
        supportsWallpaper && wallpaperThemeIdsWithImage.contains(themeId)
    }

    func hasCustomWallpaperImage(for descriptor: AnyThemeDescriptor) -> Bool {
        hasCustomWallpaperImage(forThemeId: descriptor.id, supportsWallpaper: descriptor.capabilities.supportsCustomWallpaper)
    }

    func isCustomWallpaperActive(for descriptor: AnyThemeDescriptor) -> Bool {
        hasCustomWallpaperImage(for: descriptor)
            && wallpaperConfig(forThemeId: descriptor.id).isEnabled
    }

    func wallpaperConfig(for theme: DashboardTheme) -> CustomWallpaperConfig {
        (wallpaperConfigs[theme] ?? wallpaperStore.config(for: theme)).clamped()
    }

    func hasCustomWallpaperImage(for theme: DashboardTheme) -> Bool {
        theme.capabilities.supportsCustomWallpaper && wallpaperThemesWithImage.contains(theme)
    }

    func isCustomWallpaperActive(for theme: DashboardTheme) -> Bool {
        hasCustomWallpaperImage(for: theme) && wallpaperConfig(for: theme).isEnabled
    }

    func loadCustomWallpaperImage(for descriptor: AnyThemeDescriptor) async -> CGImage? {
        guard descriptor.capabilities.supportsCustomWallpaper else { return nil }
        let store = wallpaperStore
        let themeId = descriptor.id
        return await withCheckedContinuation { cont in
            wallpaperIOQueue.async {
                cont.resume(returning: store.loadImage(forThemeId: themeId, supportsCustomWallpaper: true))
            }
        }
    }

    func loadCustomWallpaperImage(for theme: DashboardTheme) async -> CGImage? {
        await loadCustomWallpaperImage(for: AnyThemeDescriptor(builtin: theme))
    }

    func importCustomWallpaper(data: Data, for descriptor: AnyThemeDescriptor) async throws -> (CGImage, CustomWallpaperConfig) {
        let store = wallpaperStore
        let themeId = descriptor.id
        let supports = descriptor.capabilities.supportsCustomWallpaper
        let result: (image: CGImage, config: CustomWallpaperConfig) = try await withCheckedThrowingContinuation { cont in
            wallpaperIOQueue.async {
                do {
                    cont.resume(returning: try store.saveImportedImage(data: data, forThemeId: themeId, supportsCustomWallpaper: supports))
                } catch {
                    cont.resume(throwing: error)
                }
            }
        }
        if let builtin = descriptor.selection.builtinTheme {
            wallpaperThemesWithImage.insert(builtin)
            wallpaperConfigs[builtin] = result.config
        }
        wallpaperThemeIdsWithImage.insert(themeId)
        wallpaperConfigsById[themeId] = result.config
        wallpaperChangeCounter &+= 1
        if activeThemeSelection == descriptor.selection {
            wallpaperLoadGeneration &+= 1
            pipeline.setCustomWallpaper(result.image, forThemeId: themeId, supportsWallpaper: true, config: result.config)
        }
        appendLog("已为「\(descriptor.displayName)」保存自定义静态壁纸（亮度 \(Int((result.config.imageLuminance * 100.0).rounded()))%）", category: "SYS")
        return (result.image, result.config)
    }

    func importCustomWallpaper(data: Data, for theme: DashboardTheme) async throws -> (CGImage, CustomWallpaperConfig) {
        try await importCustomWallpaper(data: data, for: AnyThemeDescriptor(builtin: theme))
    }

    func updateCustomWallpaperConfig(
        _ config: CustomWallpaperConfig,
        for descriptor: AnyThemeDescriptor,
        loadedImage: CGImage? = nil
    ) {
        guard descriptor.capabilities.supportsCustomWallpaper else { return }
        let themeId = descriptor.id
        let prevRev = wallpaperConfigsById[themeId]?.revision ?? 0
        var next = config.clamped()
        next.revision = max(prevRev + 1, next.revision)
        if let builtin = descriptor.selection.builtinTheme {
            wallpaperConfigs[builtin] = next
        }
        wallpaperConfigsById[themeId] = next
        wallpaperChangeCounter &+= 1

        let store = wallpaperStore
        wallpaperIOQueue.async {
            _ = store.updateConfig(next, forThemeId: themeId, supportsCustomWallpaper: true)
        }

        if activeThemeSelection == descriptor.selection {
            if !next.isEnabled || !wallpaperThemeIdsWithImage.contains(themeId) {
                wallpaperLoadGeneration &+= 1
                pipeline.setCustomWallpaper(nil, forThemeId: nil, supportsWallpaper: false, config: next)
            } else if let img = loadedImage {
                wallpaperLoadGeneration &+= 1
                pipeline.setCustomWallpaper(img, forThemeId: themeId, supportsWallpaper: true, config: next)
            } else {
                syncActiveThemeWallpaperToPipeline()
            }
        }
    }

    func updateCustomWallpaperConfig(
        _ config: CustomWallpaperConfig,
        for theme: DashboardTheme,
        loadedImage: CGImage? = nil
    ) {
        updateCustomWallpaperConfig(config, for: AnyThemeDescriptor(builtin: theme), loadedImage: loadedImage)
    }

    func clearCustomWallpaper(for descriptor: AnyThemeDescriptor) {
        let themeId = descriptor.id
        if let builtin = descriptor.selection.builtinTheme {
            wallpaperThemesWithImage.remove(builtin)
            wallpaperConfigs.removeValue(forKey: builtin)
        }
        wallpaperThemeIdsWithImage.remove(themeId)
        wallpaperConfigsById.removeValue(forKey: themeId)
        wallpaperChangeCounter &+= 1
        let store = wallpaperStore
        wallpaperIOQueue.async {
            store.clearWallpaper(forThemeId: themeId)
        }
        if activeThemeSelection == descriptor.selection {
            wallpaperLoadGeneration &+= 1
            pipeline.setCustomWallpaper(nil, forThemeId: nil, supportsWallpaper: false, config: CustomWallpaperConfig(isEnabled: false))
        }
        appendLog("已清除「\(descriptor.displayName)」自定义壁纸，恢复纯黑背景", category: "SYS")
    }

    func clearCustomWallpaper(for theme: DashboardTheme) {
        clearCustomWallpaper(for: AnyThemeDescriptor(builtin: theme))
    }

    private func syncActiveThemeWallpaperToPipeline() {
        wallpaperLoadGeneration &+= 1
        let gen = wallpaperLoadGeneration
        let desc = activeThemeDescriptor
        let targetId = desc.id
        guard desc.capabilities.supportsCustomWallpaper,
              wallpaperThemeIdsWithImage.contains(targetId) else {
            pipeline.setCustomWallpaper(nil, forThemeId: nil, supportsWallpaper: false, config: CustomWallpaperConfig(isEnabled: false))
            return
        }
        let cfg = wallpaperConfig(forThemeId: targetId)
        guard cfg.isEnabled else {
            pipeline.setCustomWallpaper(nil, forThemeId: nil, supportsWallpaper: false, config: cfg)
            return
        }
        let store = wallpaperStore
        wallpaperIOQueue.async { [weak self] in
            let decoded = store.loadImage(forThemeId: targetId, supportsCustomWallpaper: true)
            Task { @MainActor [weak self] in
                guard let self, self.wallpaperLoadGeneration == gen, self.activeThemeDescriptor.id == targetId else { return }
                let latestCfg = self.wallpaperConfig(forThemeId: targetId)
                if let decoded, latestCfg.isEnabled {
                    self.pipeline.setCustomWallpaper(decoded, forThemeId: targetId, supportsWallpaper: true, config: latestCfg)
                } else {
                    self.pipeline.setCustomWallpaper(nil, forThemeId: nil, supportsWallpaper: false, config: latestCfg)
                }
            }
        }
    }

    private var bleGearDiagnosticProbeActive: Bool = false
    private var lastAppliedGearPollingMode: NinebotGearPollingMode?

    /// Temporarily enables standard gear polling while the user expands "高级车型参数" in BLE settings.
    func setBLEGearDiagnosticProbeActive(_ active: Bool) {
        guard bleGearDiagnosticProbeActive != active else { return }
        bleGearDiagnosticProbeActive = active
        syncGearPollingModeToBLEClient()
    }

    /// Resolves and applies demand-driven `DIS 0x01:0x09` polling mode (`.off` for non-gear themes;
    /// vehicle gear is strictly read from Ninebot BLE and never suppressed by external controllers).
    private func syncGearPollingModeToBLEClient() {
        let mode = NinebotBLETelemetryClient.resolveGearPollingMode(
            themeCapabilities: activeThemeDescriptor.capabilities,
            diagnosticProbeActive: bleGearDiagnosticProbeActive
        )
        guard mode != lastAppliedGearPollingMode else { return }
        lastAppliedGearPollingMode = mode
        bleClient.setGearPollingMode(mode)
    }

    /// User-starred themes (supports both built-in IDs and hot-loaded `installId`s).
    @Published private(set) var favoriteThemeIds: Set<String> = [] {
        didSet {
            guard oldValue != favoriteThemeIds else { return }
            UserDefaults.standard.set(
                ThemeFavorites.encodeIds(favoriteThemeIds, orderedCatalogIds: allThemeDescriptors.map(\.id)),
                forKey: ThemeFavorites.storageKey
            )
            favoriteThemes = Set(favoriteThemeIds.compactMap { DashboardTheme.fromSaved($0) })
        }
    }

    @Published private(set) var favoriteThemes: Set<DashboardTheme> = []

    func isFavorite(id: String) -> Bool {
        favoriteThemeIds.contains(id)
    }

    func toggleFavorite(id: String) {
        favoriteThemeIds = ThemeFavorites.togglingId(id, in: favoriteThemeIds)
    }

    func toggleFavorite(_ theme: DashboardTheme) {
        toggleFavorite(id: theme.rawValue)
    }

    @Published var isDemoMode: Bool = false {
        didSet {
            UserDefaults.standard.set(isDemoMode, forKey: "nd_demo")
            pipeline.update(demoMode: isDemoMode)
            if isDemoMode && (isNavigationActive || activeDestinationPOI != nil) {
                stopNavigation()
            }
        }
    }

    @Published var demoNavigationEnabled: Bool = false {
        didSet {
            guard oldValue != demoNavigationEnabled else { return }
            pipeline.update(demoNavigationEnabled: demoNavigationEnabled)
            appendLog("模拟导航路线演示：\(demoNavigationEnabled ? "已开启（触发动态组件挂载与布局重排）" : "已关闭（收起地图恢复巡航布局）")", category: "NAV")
        }
    }

    @Published var demoTirePressureEnabled: Bool = true {
        didSet {
            guard oldValue != demoTirePressureEnabled else { return }
            pipeline.update(demoTirePressureEnabled: demoTirePressureEnabled)
            appendLog("模拟胎压胎温示例：\(demoTirePressureEnabled ? "已开启" : "已隐藏")", category: "BLE")
        }
    }

    @Published var targetIP: String = "192.168.1.1" {
        didSet {
            UserDefaults.standard.set(targetIP, forKey: "nd_target_ip")
            pipeline.update(targetIP: targetIP)
        }
    }

    @Published var dashboardModel: NinebotDashboardModel = .fiveInch {
        didSet {
            guard oldValue != dashboardModel else { return }
            UserDefaults.standard.set(dashboardModel.rawValue, forKey: "nd_dashboard_model")
            pipeline.update(dashboardModel: dashboardModel)
            if NinebotDashboardModel.isKnownDefaultIP(targetIP) && targetIP != dashboardModel.defaultIP {
                targetIP = dashboardModel.defaultIP
            }
            if !dashboardModel.availableFpsOptions.contains(targetFps) {
                let fallbackFps = dashboardModel.availableFpsOptions.last ?? 30
                targetFps = fallbackFps
            }
            appendLog("仪表尺寸已切换为：\(dashboardModel.displayName)（\(dashboardModel.specSummary)）", category: "NINEBOT")
            if dashboardModel.brand == .zeeho {
                pendingAutoCastWiFiKey = nil
                lastIdle5013Reachable = nil
                bleTransport.stopScan()
                if isBLEActive {
                    bleClient.disconnect()
                }
            } else if !isStreamingToNinebot {
                evaluateDashboardWiFiAutoTrigger(reason: "切换为九号仪表")
            }
            syncTFTNaviThemeToBLEClient(forceSend: false)
            if isStreamingToNinebot {
                let cleanedIP = targetIP.trimmingCharacters(in: .whitespacesAndNewlines)
                if !cleanedIP.isEmpty || dashboardModel.brand == .zeeho {
                    pipeline.resetFrameGate()
                    activeStreamStartGen = streamer.start(targetIP: cleanedIP, model: dashboardModel, fps: targetFps)
                }
            }
        }
    }

    @Published var httpPort: Int = 9888 {
        didSet { UserDefaults.standard.set(httpPort, forKey: "nd_http_port") }
    }

    @Published var targetFps: Int = 15 {
        didSet {
            UserDefaults.standard.set(targetFps, forKey: "nd_fps")
            pipeline.startTimer(fps: effectiveRenderFps)
            if isStreamingToNinebot {
                streamer.updateFps(targetFps)
            }
        }
    }

    @Published private(set) var isPhoneDashboardActive: Bool = false
    @Published var phoneDashboardHiDPIEnabled: Bool = true {
        didSet {
            guard oldValue != phoneDashboardHiDPIEnabled else { return }
            UserDefaults.standard.set(phoneDashboardHiDPIEnabled, forKey: "nd_phone_dash_hidpi")
            appendLog(
                "手机全屏仪表画质切换为：\(phoneDashboardHiDPIEnabled ? "原生高清" : "1x 省电")",
                category: "SYS"
            )
        }
    }
    private var activePhoneDashboardProfile: DashScreenProfile? = nil

    private var effectiveRenderFps: Int {
        (isPhoneDashboardActive && !isStreamingToNinebot) ? max(targetFps, 30) : targetFps
    }

    private func syncIdleTimerDisabled() {
        UIApplication.shared.isIdleTimerDisabled = isStreamingToNinebot || isPhoneDashboardActive
    }

    func setPhoneDashboardActive(_ active: Bool, profile: DashScreenProfile? = nil) {
        if active {
            let resolved = profile ?? activePhoneDashboardProfile ?? DashScreenProfile.phoneFullScreen()
            let wasActive = isPhoneDashboardActive
            let profileChanged = activePhoneDashboardProfile != resolved
            isPhoneDashboardActive = true
            activePhoneDashboardProfile = resolved
            if !wasActive || profileChanged {
                pipeline.update(phoneDashboardProfile: resolved)
            }
            if !wasActive {
                sensorProvider.start()
                pipeline.startTimer(fps: effectiveRenderFps)
                syncIdleTimerDisabled()
                let qualityTag = resolved.normalizedBackingScale > 1.01 ? "原生高清" : "1x 省电"
                appendLog(
                    "进入手机全屏仪表（\(resolved.backingPixelWidth)×\(resolved.backingPixelHeight) · \(qualityTag)，\(effectiveRenderFps) FPS）",
                    category: "SYS"
                )
            }
        } else {
            guard isPhoneDashboardActive || activePhoneDashboardProfile != nil else { return }
            isPhoneDashboardActive = false
            activePhoneDashboardProfile = nil
            pipeline.update(clearPhoneDashboardProfile: true)
            pipeline.releaseOversizedBuffers()
            pipeline.startTimer(fps: effectiveRenderFps)
            syncIdleTimerDisabled()
            appendLog("退出手机全屏仪表", category: "SYS")
        }
    }

    func updatePhoneDashboardProfile(_ profile: DashScreenProfile) {
        guard isPhoneDashboardActive, activePhoneDashboardProfile != profile else { return }
        let prev = activePhoneDashboardProfile
        activePhoneDashboardProfile = profile
        pipeline.update(phoneDashboardProfile: profile)
        if profile.normalizedBackingScale <= 1.01 {
            pipeline.releaseOversizedBuffers()
        }
        if let prev,
           (prev.backingPixelWidth != profile.backingPixelWidth || prev.backingPixelHeight != profile.backingPixelHeight) {
            let qualityTag = profile.normalizedBackingScale > 1.01 ? "原生高清" : "1x 省电"
            appendLog(
                "手机全屏仪表分辨率已更新：\(profile.backingPixelWidth)×\(profile.backingPixelHeight)（\(qualityTag)）",
                category: "SYS"
            )
        }
    }

    /// Rain alert banner (Amap weather, Spec §5.2). Off = no weather requests at all.
    @Published var weatherAlertEnabled: Bool = true {
        didSet {
            UserDefaults.standard.set(weatherAlertEnabled, forKey: "nd_weather_alert")
            pipeline.update(weatherAlertEnabled: weatherAlertEnabled)
            appendLog("下雨天气提醒已\(weatherAlertEnabled ? "开启（每 15 分钟用定位查一次高德天气）" : "关闭（不再请求天气）")", category: "NAV")
        }
    }

    @Published var nitroEnabled: Bool = false {
        didSet {
            guard oldValue != nitroEnabled else { return }
            UserDefaults.standard.set(nitroEnabled, forKey: "nd_nitro_enabled")
            syncNitroConfigToPipeline()
            appendLog("氮气加速特效已\(nitroEnabled ? "开启" : "关闭")", category: "NOS")
        }
    }

    @Published var nitroMode: NitroTriggerMode = .auto {
        didSet {
            guard oldValue != nitroMode else { return }
            UserDefaults.standard.set(nitroMode.rawValue, forKey: "nd_nitro_mode")
            syncNitroConfigToPipeline()
            appendLog("氮气触发方式切换为：\(nitroMode.displayName)", category: "NOS")
        }
    }

    @Published var nitroSensitivity: NitroSensitivity = .standard {
        didSet {
            guard oldValue != nitroSensitivity else { return }
            UserDefaults.standard.set(nitroSensitivity.rawValue, forKey: "nd_nitro_sensitivity")
            syncNitroConfigToPipeline()
            appendLog("算法氮气灵敏度切换为：\(nitroSensitivity.displayName)", category: "NOS")
        }
    }

    @Published var nitroAlgorithmCooldownEnabled: Bool = true {
        didSet {
            guard oldValue != nitroAlgorithmCooldownEnabled else { return }
            UserDefaults.standard.set(nitroAlgorithmCooldownEnabled, forKey: "nd_nitro_cooldown")
            syncNitroConfigToPipeline()
            appendLog("算法氮气蓄力冷却已\(nitroAlgorithmCooldownEnabled ? "开启（蓄力满格爆发/静置3s回充）" : "关闭（无限爆发模式）")", category: "NOS")
        }
    }

    @Published var nitroColorPreset: NitroColorPreset = .purple {
        didSet {
            guard oldValue != nitroColorPreset else { return }
            UserDefaults.standard.set(nitroColorPreset.rawValue, forKey: "nd_nitro_color")
            syncNitroConfigToPipeline()
            appendLog("氮气特效配色切换为：\(nitroColorPreset.displayName)", category: "NOS")
        }
    }

    @Published var nitroStrobeDelaySec: Double = NitroBoostConfig.defaultStrobeDelaySec {
        didSet {
            let snapped = min(
                max((nitroStrobeDelaySec * 10.0).rounded() / 10.0, NitroBoostConfig.minStrobeDelaySec),
                NitroBoostConfig.maxStrobeDelaySec
            )
            if abs(snapped - nitroStrobeDelaySec) > 1e-6 {
                nitroStrobeDelaySec = snapped
                return
            }
            guard abs(oldValue - nitroStrobeDelaySec) > 1e-6 else { return }
            UserDefaults.standard.set(nitroStrobeDelaySec, forKey: "nd_nitro_strobe_delay_sec")
            syncNitroConfigToPipeline()
        }
    }

    func logNitroStrobeDelayChange() {
        let label: String
        if NitroBoostConfig.isInfiniteStrobeDelay(nitroStrobeDelaySec) {
            label = "无限（仅双侧爆闪）"
        } else if nitroStrobeDelaySec <= 0.01 {
            label = "立即进入（0.0秒）"
        } else {
            label = String(format: "%.1f 秒", nitroStrobeDelaySec)
        }
        appendLog("氮气爆闪延迟调整为：\(label)", category: "NOS")
    }

    private var demoNitroPreviewState: String = "auto"

    private func currentNitroConfig() -> NitroBoostConfig {
        NitroBoostConfig(
            enabled: nitroEnabled,
            mode: nitroMode,
            sensitivity: nitroSensitivity,
            algorithmCooldownEnabled: nitroAlgorithmCooldownEnabled,
            colorPreset: nitroColorPreset,
            strobeDelaySec: nitroStrobeDelaySec
        )
    }

    private func syncNitroConfigToPipeline() {
        let cfg = currentNitroConfig()
        pipeline.update(nitroConfig: cfg)
        bleClient.setNitroPollingEnabled(cfg.enabled && cfg.mode != .algorithmOnly)
    }

    @Published var imuFusionEnabled: Bool = true {
        didSet {
            UserDefaults.standard.set(imuFusionEnabled, forKey: "nd_imu_fusion")
            sensorProvider.imuFusionEnabled = imuFusionEnabled
            appendLog("IMU 惯导加速融合已\(imuFusionEnabled ? "开启（50Hz Smith Predictor）" : "关闭（纯直通 GPS）")", category: "GPS")
        }
    }

    @Published var gpsLagCompensationSec: Double = 1.4 {
        didSet {
            UserDefaults.standard.set(gpsLagCompensationSec, forKey: "nd_gps_lag_comp")
            sensorProvider.gpsInternalLagSeconds = gpsLagCompensationSec
            appendLog(String(format: "GPS 内部延迟补偿已调整为 %.1f 秒", gpsLagCompensationSec), category: "GPS")
        }
    }

    @Published var maxScaleKmh: Double = 80 {
        didSet {
            UserDefaults.standard.set(maxScaleKmh, forKey: "nd_max_scale")
            pipeline.update(maxScaleKmh: maxScaleKmh)
        }
    }

    @Published var keepAliveEnabled: Bool = true {
        didSet { UserDefaults.standard.set(keepAliveEnabled, forKey: "nd_keep_alive") }
    }

    @Published var powerSavingEnabled: Bool = true {
        didSet {
            guard oldValue != powerSavingEnabled else { return }
            UserDefaults.standard.set(powerSavingEnabled, forKey: "nd_power_saving")
            streamer.setPowerSavingEnabled(powerSavingEnabled)
            syncBackgroundPowerState()
            appendLog(
                powerSavingEnabled
                    ? "省电模式已开启（无心跳自动停渲染编码 · 未推流退后台蓝牙低功耗待机）"
                    : "省电模式已关闭（兼容模式：5 寸无心跳仍继续推流，退后台保持原速蓝牙）",
                category: "SYS"
            )
        }
    }

    @Published var antiPreemptKeepalive: Bool = false {
        didSet {
            UserDefaults.standard.set(antiPreemptKeepalive, forKey: "nd_anti_preempt")
            pipeline.update(antiPreemptKeepalive: antiPreemptKeepalive)
            appendLog("防官方投屏抢屏（5 FPS 持续刷新）：\(antiPreemptKeepalive ? "已开启" : "已关闭")", category: "NINEBOT")
        }
    }

    @Published var preferBLETelemetry: Bool = true {
        didSet {
            UserDefaults.standard.set(preferBLETelemetry, forKey: "nd_prefer_ble")
            pipeline.update(preferBLE: preferBLETelemetry)
            appendLog("BLE 遥测优先级：\(preferBLETelemetry ? "BLE 优先（断连回退 GPS+IMU）" : "仅使用 GPS+IMU")", category: "BLE")
        }
    }

    /// Persisted unlock flag: hides & disables BLE auto-cast and 0x23:0x71 auto-open-screen settings
    /// until the user has completed at least one real BLE connection.
    @Published var hasEverConnectedBLE: Bool = false {
        didSet {
            if oldValue != hasEverConnectedBLE {
                syncWiFiPollTimer()
            }
        }
    }

    /// Switchable feature #1 (iOS): Auto-connect BLE & auto-start casting when dashboard Wi-Fi is detected (default OFF).
    @Published var autoConnectAndCastOnDashboardWiFi: Bool = false {
        didSet {
            guard oldValue != autoConnectAndCastOnDashboardWiFi else { return }
            UserDefaults.standard.set(autoConnectAndCastOnDashboardWiFi, forKey: "nd_auto_cast_on_dash_wifi")
            syncWiFiPollTimer()
            appendLog("检测到仪表 Wi-Fi 自动连蓝牙并投屏：\(autoConnectAndCastOnDashboardWiFi ? "已开启" : "已关闭")", category: "NINEBOT")
            if autoConnectAndCastOnDashboardWiFi && hasEverConnectedBLE {
                userManuallyStoppedForWiFiKey = nil
                stoppedByDashboardExitForWiFiKey = nil
                confirmedPowerOffSinceDashboardExit = false
                lastIdle5013Reachable = nil
                autoTriggeredForWiFiKey = nil
                lastBlockedAutoTriggerLogKey = nil
                evaluateDashboardWiFiAutoTrigger(reason: "开启自动联动开关")
            } else {
                pendingAutoCastWiFiKey = nil
                cancelPendingAutoCastDelay()
            }
        }
    }

    /// Yadea (雅迪) needs no BLE handshake: the panel is reachable over TCP 8888 from its own hotspot, so it can
    /// be recognised by a port probe and starts casting automatically (default ON, the panel boots with the bike).
    @Published var autoCastOnYadeaHotspot: Bool = true {
        didSet {
            guard oldValue != autoCastOnYadeaHotspot else { return }
            UserDefaults.standard.set(autoCastOnYadeaHotspot, forKey: "nd_yadea_autocast")
            syncWiFiPollTimer()
            appendLog("连上雅迪仪表热点自动投屏：\(autoCastOnYadeaHotspot ? "已开启" : "已关闭")", category: "NINEBOT")
            if autoCastOnYadeaHotspot {
                lastYadeaManualStopUptime = -.infinity
                yadeaHotspotStreak = 0
                evaluateYadeaHotspotAutoTrigger(reason: "开启自动投屏开关")
            }
        }
    }

    /// Opt-in experimental BLE TFT projection trigger (`0x23:0x71`, default OFF -> strictly read-only).
    @Published var bleProjectionTriggerEnabled: Bool = false {
        didSet {
            guard oldValue != bleProjectionTriggerEnabled else { return }
            UserDefaults.standard.set(bleProjectionTriggerEnabled, forKey: "nd_ble_tft_trigger")
            let effective = hasEverConnectedBLE && bleProjectionTriggerEnabled
            bleClient.configureTFTProjection(enabled: effective, mode: bleProjectionMode)
            let offStatus = effectiveTFTNaviThemeAppearance != nil ? "已关闭（仍保留仪表字体颜色同步）" : "已关闭（恢复 100% 严格只读）"
            appendLog("BLE 直启 TFT 投屏（0x23:0x71 白名单）：\(effective ? "已开启（\(bleProjectionMode.shortName)）" : offStatus)", category: "BLE")
            if effective && isStreamingToNinebot && bleState.isConnected {
                bleClient.requestTFTProjectionStart(mode: bleProjectionMode, resetDashboardExit: true)
            }
        }
    }

    @Published var bleProjectionMode: NinebotTFTProjectionMode = .simpleNavi {
        didSet {
            guard oldValue != bleProjectionMode else { return }
            UserDefaults.standard.set(bleProjectionMode.rawValue, forKey: "nd_ble_tft_mode")
            bleClient.configureTFTProjection(enabled: hasEverConnectedBLE && bleProjectionTriggerEnabled, mode: bleProjectionMode)
            appendLog("BLE 0x23:0x71 开屏模式切换为：\(bleProjectionMode.displayName)", category: "BLE")
        }
    }

    /// Opt-in whitelisted 5-inch / 7-inch TFT projection overlay font color (`0x23:0x06 idx=0xF7`, default `.off` -> strictly read-only).
    @Published var bleTFTNaviThemeMode: NinebotTFTNaviThemeMode = .off {
        didSet {
            guard oldValue != bleTFTNaviThemeMode else { return }
            UserDefaults.standard.set(bleTFTNaviThemeMode.rawValue, forKey: "nd_ble_tft_navi_theme_mode")
            syncTFTNaviThemeToBLEClient(forceSend: true)
            let resolvedText = effectiveTFTNaviThemeAppearance?.displayName ?? "不控制"
            appendLog("TFT 投屏字体颜色模式切换为：\(bleTFTNaviThemeMode.displayName)（当前目标：\(resolvedText)）", category: "BLE")
        }
    }

    /// Effective Ninebot 5-inch / 7-inch TFT overlay font appearance resolved from user mode, vehicle model, strict 0x23 TFT board, and current theme light/dark metadata.
    var effectiveTFTNaviThemeAppearance: NinebotTFTNaviThemeAppearance? {
        guard hasEverConnectedBLE,
              dashboardModel.supportsTFTNaviTheme,
              vehicleProfile.tftBoard == 0x23 else { return nil }
        return bleTFTNaviThemeMode.resolvedAppearance(forLightTheme: activeThemeDescriptor.isLightAppearance)
    }

    private func syncTFTNaviThemeToBLEClient(forceSend: Bool) {
        bleClient.configureTFTNaviTheme(effectiveTFTNaviThemeAppearance, forceSend: forceSend)
    }

    @Published var isStreamingToNinebot: Bool = false
    @Published var httpPreviewEnabled: Bool = false
    @Published var isPreviewServerRunning: Bool = false
    @Published var activeHttpPort: UInt16 = 9888
    @Published var localIP: String = LocalNetworkAddress.preferredIPv4()
    @Published var detectedDashboardWiFi: DetectedDashboardWiFi?
    @Published var streamStats = NinebotStreamStats()
    @Published var activeTelemetrySource: TelemetrySource = .gpsIMU
    @Published var logs: [String] = []
    /// Privacy redaction for diagnostic log viewing & export (enabled by default so logs are safe to submit).
    @Published var redactDiagnosticLogs: Bool = true {
        didSet {
            logStore.isRedactionEnabled = redactDiagnosticLogs
            logs = logStore.allEntries(redacted: redactDiagnosticLogs)
        }
    }
    @Published var showWelcomeNotice: Bool = false
    @Published var showWhatsNew: Bool = false
    @Published var isCheckingForUpdates: Bool = false
    @Published var latestReleaseInfo: AppReleaseInfo?
    @Published var isUpdateAvailable: Bool = false
    @Published var updateBannerDismissed: Bool = false
    @Published var updateStatusText: String = "尚未检测"

    let previewStore = DashboardPreviewStore()

    @Published var bleCredentials: NinebotBLECredentials?
    @Published var pairedBLECredentials: NinebotBLECredentials?
    @Published var activeBLECredentialSource: NinebotBLECredentialSource?
    @Published var vehicleProfile: NinebotVehicleProfile = .defaultTwoWheeler
    @Published var bleState: NinebotBLEConnectionState = .disconnected
    @Published var blePairingState: NinebotBLEPairingState = .idle
    @Published var bleTelemetry = VehicleBLETelemetry()
    @Published var tftProjectionState: NinebotTFTProjectionState = .idle
    @Published var discoveredBLEDevices: [BLEDiscoveredDevice] = []

    // Unified abstracted battery settings & live state
    @Published var batterySettings: BatterySettingsConfig = .default
    @Published var resolvedBattery = ResolvedBatteryState()
    @Published var latestXiaohaReading: XiaohaBatteryReading?
    @Published var discoveredXiaohaReadings: [XiaohaBatteryReading] = []

    // Independent external motor controller (FarDriver / future Votol / VESC / Lingbo...)
    @Published var externalControllerConfig: ExternalControllerConfig = .default
    @Published var controllerState: ExternalControllerConnectionState = .disconnected
    @Published var controllerTelemetry = ExternalControllerTelemetry()
    let controllerDeviceScan = AccessoryDeviceScan()

    // Independent Bluetooth Smart BMS / metering module (JK / JBD / ANT / Daly / TianPower / Yanyang / Lanbao / LuXing)
    @Published var bmsConfig: BMSConfig = .default
    @Published var bmsState: BMSConnectionState = .disconnected
    @Published var bmsTelemetry = BMSTelemetry()
    let bmsDeviceScan = AccessoryDeviceScan()

    // Amap cycling navigation state (user-provided Web Service key stored securely in Keychain)
    @Published var amapKeyConfigured: Bool = false
    @Published var amapKeyMasked: String = "(未配置)"
    @Published var navTravelMode: NavigationTravelMode = .electrobike {
        didSet {
            UserDefaults.standard.set(navTravelMode.rawValue, forKey: "nd_nav_travel_mode")
            navEngine.setTravelMode(navTravelMode)
            guard oldValue != navTravelMode else { return }
            if let candPoi = navCandidateDestination {
                previewNavigationRoutes(to: candPoi)
            } else if let destPoi = activeDestinationPOI, isNavigationActive {
                startNavigation(to: destPoi, autoSwitchTheme: false)
            }
        }
    }
    @Published var navMotorcycleAvoidHighway: Bool = true {
        didSet {
            UserDefaults.standard.set(navMotorcycleAvoidHighway, forKey: "nd_nav_moto_avoid_highway")
            guard oldValue != navMotorcycleAvoidHighway else { return }
            if navTravelMode == .motorcycle {
                if let candPoi = navCandidateDestination {
                    previewNavigationRoutes(to: candPoi)
                } else if let destPoi = activeDestinationPOI, isNavigationActive {
                    startNavigation(to: destPoi, autoSwitchTheme: false)
                }
            }
        }
    }
    @Published var voiceNavEnabled: Bool = false {
        didSet {
            UserDefaults.standard.set(voiceNavEnabled, forKey: "nd_voice_nav")
            voiceNav.isEnabled = voiceNavEnabled
        }
    }

    @Published var voiceVolume: Double = 0.8 {
        didSet {
            let clamped = max(0.3, min(1.0, voiceVolume))
            UserDefaults.standard.set(clamped, forKey: "nd_voice_volume")
            voiceNav.volume = Float(clamped)
        }
    }

    @Published var voiceSpeechRate: Double = 0.51 {
        didSet {
            let clamped = max(0.42, min(0.60, voiceSpeechRate))
            UserDefaults.standard.set(clamped, forKey: "nd_voice_rate")
            voiceNav.rate = Float(clamped)
        }
    }

    @Published var voiceDensity: VoiceAnnounceDensity = .standard {
        didSet {
            UserDefaults.standard.set(voiceDensity.rawValue, forKey: "nd_voice_density")
            voiceNav.density = voiceDensity
        }
    }

    func playVoiceSample() {
        voiceNav.playSample()
    }

    @Published var navDarkMapBackdropEnabled: Bool = true {
        didSet {
            UserDefaults.standard.set(navDarkMapBackdropEnabled, forKey: "nd_nav_dark_map")
            pipeline.update(darkMapBackdropEnabled: navDarkMapBackdropEnabled)
            if !navDarkMapBackdropEnabled {
                tileProcessor.clearCache()
            }
        }
    }

    @Published var navNorthUpEnabled: Bool = false {
        didSet {
            UserDefaults.standard.set(navNorthUpEnabled, forKey: "nd_nav_north_up")
            navEngine.setNorthUp(navNorthUpEnabled)
            pipeline.update(navNorthUpEnabled: navNorthUpEnabled)
        }
    }
    @Published var navSimpleModeEnabled: Bool = false {
        didSet {
            UserDefaults.standard.set(navSimpleModeEnabled, forKey: "nd_nav_simple_mode")
            pipeline.update(navSimpleModeEnabled: navSimpleModeEnabled)
            if navSimpleModeEnabled {
                tileProcessor.clearCache()
            }
        }
    }
    @Published var navHUDState: NavigationHUDState = NavigationHUDState()
    @Published var navSearchResults: [NavigationPOI] = []
    @Published var navRecentDestinations: [NavigationPOI] = []
    @Published var navCandidateDestination: NavigationPOI?
    @Published var navCandidateRoutes: [NavigationRoute] = []
    @Published var navSelectedCandidateIndex: Int = 0
    @Published var isLoadingCandidateRoutes: Bool = false
    @Published var isSearchingNavPOI: Bool = false
    @Published var isValidatingAmapKey: Bool = false
    @Published var isPlanningNavRoute: Bool = false
    @Published var navErrorMessage: String?
    @Published var navInfoMessage: String?

    private var storedAmapKey: String = ""
    private var isReroutingInFlight: Bool = false
    private var activeDestinationPOI: NavigationPOI?
    private var navSessionID: UInt64 = 0
    private var navRouteRequestID: UInt64 = 0
    private var navCandidateRequestID: UInt64 = 0
    private var navSearchRequestID: UInt64 = 0
    private var amapKeyMutationID: UInt64 = 0
    private var activeRouteTask: Task<Void, Never>?
    private var activeCandidateTask: Task<Void, Never>?
    private var activeSearchTask: Task<Void, Never>?
    private var activeKeyValidationTask: Task<Void, Never>?
    private let amapClient = AmapWebServiceClient()
    private let navEngine = CyclingNavigationEngine()
    private lazy var tileProcessor = DarkMapTileProcessor(client: amapClient)

    private let streamer = NinebotStreamer()
    private let previewServer = HTTPPreviewServer()
    private let sensorProvider = LocationMotionProvider()
    private let keepAlive = BackgroundKeepAlive()
    /// Turn-by-turn voice coach. Owns the synthesizer, bounded priority queue and the audio
    /// session hand-off. Default off so navigation never interrupts the rider's music/calls
    /// until they explicitly enable it.
    private let voiceNav = VoiceNavigationManager()
    private let logStore = DiagnosticLogStore(maxEntries: 1500)
    private let credentialStore = KeychainCredentialStore()
    private let bleTransport = CoreBluetoothTransport()
    private let wifiMonitor = NWPathMonitor()
    private let wifiMonitorQueue = DispatchQueue(label: "NinebotDash.wifi.monitor", qos: .utility)
    private var wifiPollTimer: Timer?
    private var lastPeriodicWiFiCheckUptime: TimeInterval = 0
    private var lifecycleObservers: [NSObjectProtocol] = []
    private var userManuallyStoppedForWiFiKey: String?
    private var stoppedByDashboardExitForWiFiKey: String?
    private var autoTriggeredForWiFiKey: String?
    private var yadeaProbeInFlight = false
    private var yadeaHotspotStreak = 0
    private var lastYadeaManualStopUptime: TimeInterval = -.infinity

    private var pendingAutoCastWiFiKey: String? {
        didSet {
            if oldValue != pendingAutoCastWiFiKey {
                syncBackgroundPowerState()
            }
        }
    }
    private var autoCastDelayTargetKey: String? {
        didSet {
            if oldValue != autoCastDelayTargetKey {
                syncBackgroundPowerState()
            }
        }
    }
    private var autoCastDelayWorkItem: DispatchWorkItem?
    private var autoCastDelayEpoch: UInt64 = 0
    private var autoCastDelayTargetUptime: TimeInterval = -.infinity
    private var vehicleBootGuard = NinebotVehicleBootGuard()
    private var lastManualStreamStartUptime: TimeInterval = -.infinity
    private var lastBlockedAutoTriggerLogKey: String?
    private var lastObservedDisStatusRaw: UInt16?
    private var lastObservedVehiclePoweredOn: Bool?
    private var lastObservedVehicleSN: String?
    private var confirmedPowerOffSinceDashboardExit: Bool = false
    private let idle5013ProbeQueue = DispatchQueue(label: "NinebotDash.idle5013.probe", qos: .utility)
    private var lastIdle5013ProbeUptime: TimeInterval = 0
    private var lastIdle5013Reachable: Bool?
    private var idle5013Counter: UInt32 = 9000
    private var wasStreamHeartbeatConnected: Bool = false
    private var activeStreamStartGen: UInt64 = 0
    private var disableDemoOnceBLEConnects: Bool = false
    private var disableDemoOnceControllerConnects: Bool = false
    private var isInBackgroundState: Bool = false
    private var hasTriggeredInitialUpdateCheck: Bool = false
    private let pairingEpochLock = NSLock()
    private var _pairingSessionEpoch: UInt64 = 0
    private lazy var bleTransportSwitch = NinebotBLETransportSwitch(underlying: bleTransport)
    private lazy var bleClient = NinebotBLETelemetryClient(transport: bleTransportSwitch.telemetryPort)
    private lazy var blePairingClient = NinebotBLEPairingClient(transport: bleTransportSwitch.pairingPort)
    private lazy var externalControllerClient = ExternalControllerBLEClient(transport: bleTransport.controllerChannel)
    private lazy var smartBMSClient = SmartBMSBLEClient(transport: bleTransport.bmsChannel)
    private lazy var pipeline = RenderPipeline(
        hotThemeStore: hotThemeStore,
        streamer: streamer,
        previewServer: previewServer,
        sensorProvider: sensorProvider,
        bleClient: bleClient,
        externalControllerClient: externalControllerClient,
        smartBMSClient: smartBMSClient,
        bleTransport: bleTransport,
        navEngine: navEngine,
        tileProcessor: tileProcessor
    )

    deinit {
        wifiMonitor.cancel()
        wifiPollTimer?.invalidate()
        autoCastDelayWorkItem?.cancel()
        for token in lifecycleObservers {
            NotificationCenter.default.removeObserver(token)
        }
    }

    init() {
        UIDevice.current.isBatteryMonitoringEnabled = true

        let d = UserDefaults.standard
        if let rawAccel = d.data(forKey: "nd_git_accel_config"),
           let decoded = try? JSONDecoder().decode(GitAccelerationConfig.self, from: rawAccel) {
            gitAccelerationConfig = decoded
        }
        installedHotThemes = hotThemeStore.installedThemes()
        let restoredSelection = ThemeSelection.fromSaved(
            d.string(forKey: "nd_theme"),
            isInstalledHotTheme: { hotThemeStore.isInstalled($0) }
        )
        activeThemeSelection = restoredSelection
        if case .builtin(let t) = restoredSelection {
            isSyncingThemeSelection = true
            selectedTheme = t
            isSyncingThemeSelection = false
        }
        favoriteThemeIds = ThemeFavorites.decodeIds(d.string(forKey: ThemeFavorites.storageKey))
        favoriteThemes = Set(favoriteThemeIds.compactMap { DashboardTheme.fromSaved($0) })
        if d.object(forKey: "nd_demo") != nil {
            isDemoMode = d.bool(forKey: "nd_demo")
        }
        let hasSeenWelcome = d.bool(forKey: "nd_has_seen_welcome_guide_v1")
        showWelcomeNotice = !hasSeenWelcome
        showWhatsNew = WhatsNewPolicy.shouldPresentOnLaunch(
            hasSeenWelcome: hasSeenWelcome,
            lastSeenKey: d.string(forKey: WhatsNewPolicy.seenReleaseKeyStorageKey),
            currentKey: WhatsNewCatalog.current.releaseKey
        )
        if let savedModel = d.string(forKey: "nd_dashboard_model"),
           let m = NinebotDashboardModel(rawValue: savedModel) {
            dashboardModel = m
        }
        if let ip = d.string(forKey: "nd_target_ip"), !ip.isEmpty {
            targetIP = ip
        } else {
            targetIP = dashboardModel.defaultIP
        }
        if d.object(forKey: "nd_http_port") != nil {
            httpPort = max(1024, min(65535, d.integer(forKey: "nd_http_port")))
        }
        if d.object(forKey: "nd_fps") != nil {
            let maxSelectableFps = dashboardModel.availableFpsOptions.last ?? 30
            let saved = max(12, min(maxSelectableFps, d.integer(forKey: "nd_fps")))
            if !d.bool(forKey: "nd_fps_v8_migrated") && saved >= 25 {
                targetFps = 15
                d.set(15, forKey: "nd_fps")
                d.set(true, forKey: "nd_fps_v8_migrated")
            } else {
                targetFps = saved
                if !d.bool(forKey: "nd_fps_v8_migrated") {
                    d.set(true, forKey: "nd_fps_v8_migrated")
                }
            }
        } else {
            d.set(true, forKey: "nd_fps_v8_migrated")
        }
        if d.object(forKey: "nd_max_scale") != nil {
            maxScaleKmh = max(25, min(160, d.double(forKey: "nd_max_scale")))
        }
        if d.object(forKey: "nd_keep_alive") != nil {
            keepAliveEnabled = d.bool(forKey: "nd_keep_alive")
        }
        if d.object(forKey: "nd_power_saving") != nil {
            powerSavingEnabled = d.bool(forKey: "nd_power_saving")
        }
        if d.object(forKey: "nd_http_preview_enabled") != nil {
            httpPreviewEnabled = d.bool(forKey: "nd_http_preview_enabled")
        }
        streamer.setPowerSavingEnabled(powerSavingEnabled)
        if d.object(forKey: "nd_anti_preempt") != nil {
            antiPreemptKeepalive = d.bool(forKey: "nd_anti_preempt")
        }
        if d.object(forKey: "nd_imu_fusion") != nil {
            imuFusionEnabled = d.bool(forKey: "nd_imu_fusion")
        }
        if d.object(forKey: "nd_weather_alert") != nil {
            weatherAlertEnabled = d.bool(forKey: "nd_weather_alert")
        }
        if d.object(forKey: "nd_phone_dash_hidpi") != nil {
            phoneDashboardHiDPIEnabled = d.bool(forKey: "nd_phone_dash_hidpi")
        }
        if d.object(forKey: "nd_nitro_enabled") != nil {
            nitroEnabled = d.bool(forKey: "nd_nitro_enabled")
        }
        if let savedNitroMode = d.string(forKey: "nd_nitro_mode") {
            nitroMode = NitroTriggerMode.fromRaw(savedNitroMode)
        }
        if let savedNitroSens = d.string(forKey: "nd_nitro_sensitivity") {
            nitroSensitivity = NitroSensitivity.fromRaw(savedNitroSens)
        }
        if d.object(forKey: "nd_nitro_cooldown") != nil {
            nitroAlgorithmCooldownEnabled = d.bool(forKey: "nd_nitro_cooldown")
        }
        if let savedNitroColor = d.string(forKey: "nd_nitro_color") {
            nitroColorPreset = NitroColorPreset.fromRaw(savedNitroColor)
        }
        if d.object(forKey: "nd_nitro_strobe_delay_sec") != nil {
            let rawDelay = d.double(forKey: "nd_nitro_strobe_delay_sec")
            nitroStrobeDelaySec = NitroBoostConfig.clampStrobeDelay(
                rawDelay.isFinite ? (rawDelay * 10.0).rounded() / 10.0 : rawDelay
            )
        }
        if d.object(forKey: "nd_gps_lag_comp") != nil {
            gpsLagCompensationSec = min(max(d.double(forKey: "nd_gps_lag_comp"), 0.4), 2.4)
        }
        if d.object(forKey: "nd_prefer_ble") != nil {
            preferBLETelemetry = d.bool(forKey: "nd_prefer_ble")
        }
        if d.object(forKey: "nd_has_ever_connected_ble") != nil {
            hasEverConnectedBLE = d.bool(forKey: "nd_has_ever_connected_ble")
        }
        if d.object(forKey: "nd_yadea_autocast") != nil {
            autoCastOnYadeaHotspot = d.bool(forKey: "nd_yadea_autocast")
        }
        if d.object(forKey: "nd_auto_cast_on_dash_wifi") != nil {
            autoConnectAndCastOnDashboardWiFi = d.bool(forKey: "nd_auto_cast_on_dash_wifi")
        }
        if !d.bool(forKey: "nd_ble_tft_mode_v2_default01") {
            bleProjectionMode = .simpleNavi
            d.set(NinebotTFTProjectionMode.simpleNavi.rawValue, forKey: "nd_ble_tft_mode")
            d.set(true, forKey: "nd_ble_tft_mode_v2_default01")
        } else if let savedMode = d.string(forKey: "nd_ble_tft_mode"),
                  let mode = NinebotTFTProjectionMode(rawValue: savedMode) {
            bleProjectionMode = mode
        }
        if d.object(forKey: "nd_ble_tft_trigger") != nil {
            bleProjectionTriggerEnabled = d.bool(forKey: "nd_ble_tft_trigger")
        }
        if let savedNaviTheme = d.string(forKey: "nd_ble_tft_navi_theme_mode"),
           let mode = NinebotTFTNaviThemeMode(rawValue: savedNaviTheme) {
            bleTFTNaviThemeMode = mode
        }
        if !hasEverConnectedBLE {
            autoConnectAndCastOnDashboardWiFi = false
            bleProjectionTriggerEnabled = false
            bleTFTNaviThemeMode = .off
        }
        sensorProvider.imuFusionEnabled = imuFusionEnabled
        sensorProvider.gpsInternalLagSeconds = gpsLagCompensationSec

        loadStoredBLEConfig()
        loadStoredBatterySettings()
        loadStoredNavigationConfig()
        loadStoredExternalControllerConfig()
        loadStoredBMSConfig()
        wallpaperThemesWithImage = wallpaperStore.themesWithImage()
        wallpaperConfigs = wallpaperStore.allConfigs()
        wallpaperConfigsById = wallpaperStore.allConfigsById()
        var wpIds = Set(wallpaperThemesWithImage.map(\.rawValue))
        for hot in installedHotThemes where wallpaperStore.hasImage(forThemeId: hot.installId, supportsCustomWallpaper: hot.manifest.resolvedCapabilities.supportsCustomWallpaper) {
            wpIds.insert(hot.installId)
        }
        wallpaperThemeIdsWithImage = wpIds

        let inBackground = UIApplication.shared.applicationState == .background
        isInBackgroundState = inBackground
        pipeline.update(
            themeSelection: activeThemeSelection,
            themeDescriptor: activeThemeDescriptor,
            dashboardModel: dashboardModel,
            demoMode: isDemoMode,
            demoNavigationEnabled: demoNavigationEnabled,
            preferBLE: preferBLETelemetry,
            controllerConfig: externalControllerConfig,
            bmsConfig: bmsConfig,
            maxScaleKmh: maxScaleKmh,
            streaming: false,
            antiPreemptKeepalive: antiPreemptKeepalive,
            appForeground: !inBackground,
            targetIP: targetIP,
            batterySettings: batterySettings,
            amapKey: storedAmapKey,
            darkMapBackdropEnabled: navDarkMapBackdropEnabled,
            navSimpleModeEnabled: navSimpleModeEnabled,
            weatherAlertEnabled: weatherAlertEnabled,
            nitroConfig: currentNitroConfig()
        )
        activeTelemetrySource = isDemoMode ? .demo : .gpsIMU
        syncBatteryToPipeline()
        observeBatteryChanges()
        observeAppLifecycle()

        setupCallbacks()
        bleClient.configureTFTProjection(enabled: hasEverConnectedBLE && bleProjectionTriggerEnabled, mode: bleProjectionMode)
        syncTFTNaviThemeToBLEClient(forceSend: false)
        bleClient.setNitroPollingEnabled(nitroEnabled && nitroMode != .algorithmOnly)
        syncGearPollingModeToBLEClient()
        syncActiveThemeWallpaperToPipeline()
        applyXiaohaScannerConfig()
        startDashboardWiFiMonitor()
        logEnvironmentSnapshot(reason: "应用启动")
        sensorProvider.start()
        if httpPreviewEnabled {
            startPreviewServer()
        }
        pipeline.startTimer(fps: effectiveRenderFps)
        syncBackgroundPowerState()
    }

    var httpPreviewURLString: String {
        "http://\(localIP):\(activeHttpPort)"
    }

    var currentAppShortVersion: String {
        Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "1.0.0"
    }

    var appVersionLabel: String {
        let ver = currentAppShortVersion
        let build = Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "1"
        return "\(ver) (build \(build))"
    }

    func onHomeAppear() {
        if !hasTriggeredInitialUpdateCheck {
            checkForUpdates(manual: false)
        }
        if !hasTriggeredInitialHotThemeUpdateCheck {
            checkHotThemeUpdates(manual: false)
        }
    }

    func dismissWelcomeNotice() {
        let d = UserDefaults.standard
        d.set(true, forKey: "nd_has_seen_welcome_guide_v1")
        if WhatsNewPolicy.shouldRecordSeenOnWelcomeDismiss(
            existingSeenKey: d.string(forKey: WhatsNewPolicy.seenReleaseKeyStorageKey),
            currentKey: WhatsNewCatalog.current.releaseKey
        ) {
            d.set(WhatsNewCatalog.current.releaseKey, forKey: WhatsNewPolicy.seenReleaseKeyStorageKey)
        }
        showWelcomeNotice = false
    }

    func reopenWelcomeNotice() {
        showWelcomeNotice = true
    }

    func dismissWhatsNew() {
        UserDefaults.standard.set(
            WhatsNewCatalog.current.releaseKey,
            forKey: WhatsNewPolicy.seenReleaseKeyStorageKey
        )
        showWhatsNew = false
    }

    func reopenWhatsNew() {
        showWhatsNew = true
    }

    func dismissUpdateBanner() {
        updateBannerDismissed = true
    }

    func checkForUpdates(manual: Bool = false) {
        guard !isCheckingForUpdates else { return }
        hasTriggeredInitialUpdateCheck = true
        isCheckingForUpdates = true
        updateStatusText = "正在检查新版本…"
        let currentVer = currentAppShortVersion

        Task { [weak self] in
            let result = await AppUpdateChecker.checkLatestRelease(currentVersion: currentVer)
            await MainActor.run {
                guard let self else { return }
                self.isCheckingForUpdates = false
                if let latest = result.latestRelease {
                    self.latestReleaseInfo = latest
                    self.isUpdateAvailable = result.isUpdateAvailable
                    if result.isUpdateAvailable {
                        if manual {
                            self.updateBannerDismissed = false
                        }
                        self.updateStatusText = "发现新版本 \(latest.tagName)"
                        self.appendLog(
                            "发现新版本 \(latest.tagName)（当前 v\(currentVer)，源：\(latest.sourceName)），请前往 GitHub 下载：\(latest.releaseURL)",
                            category: "UPD"
                        )
                        UpdateNotificationManager.shared.postUpdateNotification(
                            currentVersion: currentVer,
                            release: latest,
                            force: manual
                        )
                    } else {
                        self.updateStatusText = "已是最新版本 \(latest.tagName)"
                        self.appendLog(
                            "版本检测完成（\(latest.sourceName)）：当前 v\(currentVer)，Git 最新 \(latest.tagName)（已是最新）",
                            category: "UPD"
                        )
                    }
                } else {
                    self.updateStatusText = manual ? "检查失败，请检查网络连接" : "暂未连网"
                    self.appendLog(
                        "版本检测暂未连通（\(result.errorSummary ?? "网络不可用")），可连外网后在设置页手动检查",
                        category: "UPD"
                    )
                }
            }
        }
    }

    func toggleNinebotStreaming() {
        if isStreamingToNinebot {
            stopNinebotStreaming()
        } else {
            startNinebotStreaming()
        }
    }

    func startNinebotStreaming(isAutoInitiated: Bool = false) {
        refreshLocalIP()
        let cleanedIP = targetIP.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleanedIP.isEmpty || dashboardModel.brand == .zeeho else {
            appendLog("请先填写有效的仪表 IP 地址（默认 \(dashboardModel.defaultIP)）", category: "NINEBOT")
            return
        }
        cancelPendingAutoCastDelay()
        lastManualStreamStartUptime = isAutoInitiated ? -.infinity : ProcessInfo.processInfo.systemUptime
        userManuallyStoppedForWiFiKey = nil
        stoppedByDashboardExitForWiFiKey = nil
        confirmedPowerOffSinceDashboardExit = false
        lastIdle5013Reachable = nil
        lastBlockedAutoTriggerLogKey = nil
        pendingAutoCastWiFiKey = nil
        wasStreamHeartbeatConnected = false
        logEnvironmentSnapshot(reason: "启动仪表投屏")
        pipeline.resetFrameGate()
        pipeline.update(streaming: true, targetIP: cleanedIP)
        isStreamingToNinebot = true
        pipeline.startTimer(fps: effectiveRenderFps)
        sensorProvider.setBackgroundLocationEnabled(true)
        syncIdleTimerDisabled()
        if keepAliveEnabled {
            keepAlive.start()
            appendLog("后台静音保活：\(keepAlive.isRunning ? "已开启" : "开启失败")", category: "SYS")
        }
        streamer.setPowerSavingEnabled(powerSavingEnabled)
        activeStreamStartGen = streamer.start(targetIP: cleanedIP, model: dashboardModel, fps: targetFps)
        syncBackgroundPowerState()

        // Permanent feature #2: When valid BLE credentials exist, auto-connect BLE alongside starting cast
        // (and fire whitelisted 0x23:0x71 start for Ninebot models when experimental switch is ON).
        autoLinkBLEForStreaming()
    }

    func switchDashboardModel(_ model: NinebotDashboardModel) {
        dashboardModel = model
        yadeaHotspotStreak = 0
        syncWiFiPollTimer()
        if model.codec == .yadeaTCP {
            evaluateYadeaHotspotAutoTrigger(reason: "切换到雅迪仪表")
        }
    }

    func stopNinebotStreaming(
        sendBLEStop: Bool = true,
        recordManualStop: Bool = true,
        fromDashboardExit: Bool = false
    ) {
        let liveKey = LocalNetworkAddress.detectDashboardWiFi(
            wifiIP: LocalNetworkAddress.wifiIPv4(),
            configuredTargetIP: targetIP
        )?.sessionKey ?? detectedDashboardWiFi?.sessionKey
        if fromDashboardExit {
            stoppedByDashboardExitForWiFiKey = liveKey
        } else if recordManualStop, let key = liveKey {
            userManuallyStoppedForWiFiKey = key
            stoppedByDashboardExitForWiFiKey = nil
        }
        if recordManualStop, dashboardModel.codec == .yadeaTCP {
            // Do not fight a deliberate stop: hold off the hotspot auto-start for a while.
            lastYadeaManualStopUptime = ProcessInfo.processInfo.systemUptime
            yadeaHotspotStreak = 0
        }
        lastBlockedAutoTriggerLogKey = nil
        pendingAutoCastWiFiKey = nil
        cancelPendingAutoCastDelay()
        lastManualStreamStartUptime = -.infinity
        wasStreamHeartbeatConnected = false
        pipeline.update(streaming: false)
        isStreamingToNinebot = false
        pipeline.startTimer(fps: effectiveRenderFps)
        streamer.stop()
        keepAlive.stop()
        sensorProvider.setBackgroundLocationEnabled(false)
        syncBackgroundPowerState()
        syncIdleTimerDisabled()
        // Decision #1: Cancel any queued 0x23:0x71 start and send graceful [0x00] exit if started,
        // while keeping BLE telemetry connected.
        if sendBLEStop && dashboardModel.brand == .ninebot && hasEverConnectedBLE && bleProjectionTriggerEnabled {
            bleClient.cancelPendingOrStopTFTProjection()
        }
        appendLog("已停止\(dashboardModel.shortActionTitle)推流（蓝牙遥测保持当前连接状态）", category: "NINEBOT")
    }

    func retryExclusivePortRebind() {
        streamer.retryExclusivePortRebind()
    }

    func setPreviewServerEnabled(_ enabled: Bool) {
        UserDefaults.standard.set(enabled, forKey: "nd_http_preview_enabled")
        httpPreviewEnabled = enabled
        if enabled {
            startPreviewServer()
        } else {
            previewServer.stop()
            isPreviewServerRunning = false
            syncBackgroundPowerState()
            appendLog("已关闭 HTTP 预览服务", category: "HTTP")
        }
    }

    func togglePreviewServer() {
        setPreviewServerEnabled(!isPreviewServerRunning)
    }

    func startPreviewServer() {
        if !httpPreviewEnabled {
            httpPreviewEnabled = true
            UserDefaults.standard.set(true, forKey: "nd_http_preview_enabled")
        }
        refreshLocalIP()
        let p = UInt16(max(1024, min(65535, httpPort)))
        previewServer.start(port: p)
    }

    func zeroLeanAngle() {
        sensorProvider.zeroLeanAngle()
    }

    func resetTrip() {
        sensorProvider.resetTrip()
        bleClient.resetTripPeaks()
        externalControllerClient.resetTripAndPeaks()
        smartBMSClient.resetTripPeaks()
        pipeline.resetSimulator()
        appendLog("已重置行程里程、极速与功率峰值统计", category: "SYS")
    }

    // MARK: - Offline Read-Only BLE Controls

    /// Ordered BLE credential candidates: manual offline credential ALWAYS takes priority over one-click paired key.
    var orderedBLECandidates: [NinebotBLECredentialCandidate] {
        NinebotBLECredentialPriorityResolver.orderedCandidates(
            manual: bleCredentials,
            paired: pairedBLECredentials
        )
    }

    var primaryBLECandidate: NinebotBLECredentialCandidate? {
        orderedBLECandidates.first
    }

    var hasValidBLECredentials: Bool {
        !orderedBLECandidates.isEmpty
    }

    var isBLEActive: Bool {
        switch bleState {
        case .connecting, .authenticating, .connected, .reconnecting:
            return true
        case .disconnected, .keyInvalid, .error:
            return false
        }
    }

    var isBLEPairingActive: Bool {
        blePairingState.isActive
    }

    func toggleBLEConnection() {
        if isBLEActive {
            bleClient.disconnect()
        } else {
            connectBLE()
        }
    }

    func connectBLE(disableDemoImmediately: Bool = true) {
        let candidates = orderedBLECandidates
        guard !candidates.isEmpty else {
            appendLog("尚未配置有效的车辆 SN / 离线蓝牙凭证，请先完成一键配对或导入凭证", category: "BLE")
            return
        }
        if isBLEPairingActive {
            blePairingClient.cancelPairing()
        }
        bleTransportSwitch.setActiveMode(.telemetry)
        if isDemoMode {
            if disableDemoImmediately {
                isDemoMode = false
                disableDemoOnceBLEConnects = false
                appendLog("连接车辆蓝牙时已自动关闭模拟骑行模式", category: "BLE")
            } else {
                disableDemoOnceBLEConnects = true
            }
        }
        bleClient.connect(candidates: candidates, profile: vehicleProfile)
    }

    private func currentPairingSessionEpoch() -> UInt64 {
        pairingEpochLock.withLock { _pairingSessionEpoch }
    }

    @discardableResult
    private func advancePairingSessionEpoch() -> UInt64 {
        pairingEpochLock.withLock {
            _pairingSessionEpoch &+= 1
            return _pairingSessionEpoch
        }
    }

    /// Starts explicit, owner-confirmed Ninebot BLE one-click pairing (`0x5B -> 0x5C -> P button -> 0x5D`).
    func startOneClickBLEPairing(device: BLEDiscoveredDevice) {
        let rawName = device.name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard device.supportsOneClickPairing, !rawName.isEmpty else {
            blePairingState = .failed(message: "当前设备暂不支持一键蓝牙配对，请重新扫描并选择九号车辆")
            return
        }
        advancePairingSessionEpoch()
        cancelPendingAutoCastDelay()
        bleTransport.stopScan()
        bleClient.disconnect()
        bleTransportSwitch.setActiveMode(.pairing)
        let target = NinebotBLEPairingTarget(
            deviceID: device.id,
            bleName: rawName,
            fallbackSN: device.looksLikeNinebotSN ? rawName.uppercased() : nil,
            bleBoard: vehicleProfile.bleBoard,
            advertisedSNLength: device.ninebotAdvertisement?.advertisedSNLength
        )
        blePairingClient.startPairing(target: target)
    }

    /// Re-pairs the currently saved Ninebot vehicle without deleting credentials or rescanning.
    func rePairSavedBLEVehicle() {
        guard let creds = pairedBLECredentials ?? bleCredentials else {
            blePairingState = .failed(message: "尚无已保存车辆，请先扫描并选择九号车辆配对")
            return
        }
        advancePairingSessionEpoch()
        cancelPendingAutoCastDelay()
        bleTransport.stopScan()
        bleClient.disconnect()
        bleTransportSwitch.setActiveMode(.pairing)
        let target = NinebotBLEPairingTarget(
            deviceID: creds.preferredPeripheralID,
            bleName: creds.effectiveBLEName,
            fallbackSN: creds.sn,
            bleBoard: vehicleProfile.bleBoard,
            advertisedSNLength: creds.advertisedSNLength
        )
        blePairingClient.startPairing(target: target)
    }

    func cancelBLEPairing() {
        advancePairingSessionEpoch()
        let wasActive = blePairingState.isActive
        blePairingClient.cancelPairing()
        bleTransportSwitch.setActiveMode(.telemetry)
        if wasActive {
            blePairingState = .idle
        }
    }

    func clearBLEPairingTerminalState() {
        advancePairingSessionEpoch()
        blePairingClient.clearTerminalState()
        if !blePairingState.isActive {
            blePairingState = .idle
        }
    }

    /// Permanent feature #2: Auto-connect BLE whenever valid non-expired credentials exist on cast start,
    /// AND independently auto-connect external motor controller when enabled & configured.
    private func autoLinkBLEForStreaming() {
        if externalControllerConfig.enabled && externalControllerConfig.autoConnectOnStream && externalControllerConfig.isDeviceConfigured {
            if controllerState.isConnected {
                if isDemoMode {
                    isDemoMode = false
                    appendLog("外接控制器已在线，开始投屏时已切换为实车遥测模式", category: "CTRL")
                }
            } else if !isControllerActive {
                appendLog("开启投屏时自动同步连接外接控制器（\(externalControllerConfig.kind.displayName)）", category: "CTRL")
                connectExternalController(disableDemoImmediately: false)
            }
        }

        if bmsConfig.enabled && bmsConfig.autoConnectOnStream && bmsConfig.isDeviceConfigured {
            if !isBMSActive {
                appendLog("开启投屏时自动同步连接蓝牙 BMS（\(bmsConfig.kind.displayName)）", category: "BMS")
                connectBMS()
            }
        }

        guard dashboardModel.brand == .ninebot else { return }
        guard !isBLEPairingActive else { return }
        guard let primary = primaryBLECandidate else { return }
        if case .keyInvalid = bleState {
            appendLog("蓝牙密钥此前被车机拒绝，本次仅启动仪表投屏（请在蓝牙设置页核对凭证或重新配对）", category: "BLE")
            return
        }
        if bleState.isConnected {
            if isDemoMode {
                isDemoMode = false
                appendLog("车辆蓝牙已在线，开始投屏时已切换为实车遥测模式", category: "BLE")
            }
            if hasEverConnectedBLE && bleProjectionTriggerEnabled {
                bleClient.requestTFTProjectionStart(mode: bleProjectionMode, resetDashboardExit: true)
            } else if effectiveTFTNaviThemeAppearance != nil {
                bleClient.resendTFTNaviThemeIfConfigured(reason: "开始投屏同步")
            }
            return
        }
        if !isBLEActive {
            appendLog("检测到已保存蓝牙密钥（SN=\(primary.credentials.sn) · 优先\(primary.source.displayName)），开启投屏时自动同步连接车辆蓝牙", category: "BLE")
            connectBLE(disableDemoImmediately: false)
        }
    }

    func triggerTFTProjectionStartNow() {
        guard hasEverConnectedBLE && bleProjectionTriggerEnabled else {
            appendLog("请先成功连接一次车辆蓝牙并开启「BLE 直启 TFT 投屏（0x23:0x71）」开关", category: "BLE")
            return
        }
        guard bleState.isConnected else {
            appendLog("请先连接车辆蓝牙后再手动测试 0x23:0x71 开屏", category: "BLE")
            return
        }
        bleClient.requestTFTProjectionStart(mode: bleProjectionMode, resetDashboardExit: true)
    }

    func triggerTFTProjectionStopNow() {
        guard bleProjectionTriggerEnabled else { return }
        guard bleState.isConnected else {
            appendLog("蓝牙未连接，无法发送 0x23:0x71 退屏指令", category: "BLE")
            return
        }
        bleClient.requestTFTProjectionStop()
    }

    func triggerTFTNaviThemeSyncNow() {
        guard dashboardModel.supportsTFTNaviTheme else {
            appendLog("当前仪表尺寸为 \(dashboardModel.displayName)，仪表字体颜色同步仅支持九号 4.3 寸 / 5 寸 / 7 寸屏", category: "BLE")
            return
        }
        guard vehicleProfile.tftBoard == 0x23 else {
            appendLog("当前已自定义屏幕模块地址，为确保安全已自动停用字体颜色同步", category: "BLE")
            return
        }
        guard let appearance = effectiveTFTNaviThemeAppearance else {
            appendLog("请先选择「跟随当前主题」或固定白字/黑字模式后再手动同步", category: "BLE")
            return
        }
        guard bleState.isConnected else {
            appendLog("请先连接车辆蓝牙后再手动同步仪表字体颜色", category: "BLE")
            return
        }
        bleClient.configureTFTNaviTheme(appearance, forceSend: true)
    }

    func saveBLECredentials(_ credentials: NinebotBLECredentials) {
        let previousSN = bleCredentials?.sn
        let switchedVehicle = (previousSN != nil && !previousSN!.isEmpty && previousSN != credentials.sn)
        let shouldDisconnectExisting = switchedVehicle || (isBLEActive && activeBLECredentialSource == .oneClickPaired)
        if shouldDisconnectExisting {
            // Invalidate any in-flight connection so stale callbacks cannot cross-contaminate slots,
            // and allow the higher-priority offline credential to take effect on next connect.
            if switchedVehicle {
                bleClient.configureTFTNaviTheme(nil)
            }
            bleClient.disconnect()
        }
        do {
            try credentialStore.saveCredentials(credentials)
            bleCredentials = credentials
            if switchedVehicle && bleTFTNaviThemeMode.isEnabled {
                bleTFTNaviThemeMode = .off
                UserDefaults.standard.set(NinebotTFTNaviThemeMode.off.rawValue, forKey: "nd_ble_tft_navi_theme_mode")
                bleClient.configureTFTNaviTheme(nil)
                appendLog("检测到更换车辆凭证，已断开旧连接并自动关闭仪表字体颜色同步，连上新车后请按需重新开启", category: "BLE")
            } else if switchedVehicle {
                appendLog("检测到更换车辆凭证，已断开旧车辆蓝牙连接", category: "BLE")
            }
            if case .keyInvalid = bleState {
                bleState = .disconnected
            }
            appendLog("已保存手动离线蓝牙凭证到钥匙串（优先读取）：SN=\(credentials.sn) | 状态=\(credentials.authorizationStatusSummary())", category: "BLE")
            evaluateDashboardWiFiAutoTrigger(reason: "已保存离线蓝牙凭证")
        } catch {
            appendLog("保存离线蓝牙凭证到钥匙串失败：\(error.localizedDescription)", category: "BLE")
        }
    }

    private func applySavedPairedBLECredentials(_ credentials: NinebotBLECredentials, switchedVehicle: Bool) {
        pairedBLECredentials = credentials
        if switchedVehicle, bleTFTNaviThemeMode.isEnabled {
            bleTFTNaviThemeMode = .off
            UserDefaults.standard.set(NinebotTFTNaviThemeMode.off.rawValue, forKey: "nd_ble_tft_navi_theme_mode")
            bleClient.configureTFTNaviTheme(nil)
            appendLog("检测到一键配对更换车辆，已自动关闭仪表字体颜色同步，连上新车后请按需重新开启", category: "BLE")
        }
        if case .keyInvalid = bleState {
            bleState = .disconnected
        }
        let priorityHint = (bleCredentials?.isConfigured == true) ? "（备用，离线凭证优先）" : ""
        appendLog("已保存本机一键配对密钥到钥匙串\(priorityHint)：SN=\(credentials.sn)", category: "BLE")
    }

    private func handleBLEPairingState(_ state: NinebotBLEPairingState, sessionEpoch: UInt64) async {
        guard sessionEpoch == currentPairingSessionEpoch(), state == blePairingClient.state else { return }
        if !state.isActive {
            bleTransportSwitch.setActiveMode(.telemetry)
        }
        guard case .succeeded(let credentials) = state else {
            blePairingState = state
            return
        }

        let persistResult = NinebotBLEPairingPersistence.commitPairedCredentials(
            credentials,
            previousPaired: pairedBLECredentials,
            to: credentialStore,
            platformFailureMessage: "车辆已确认配对，但 iPhone 未能将蓝牙凭证存入钥匙串。请解锁 iPhone 后重新配对。"
        )
        switch persistResult {
        case .saved(let savedCreds, let switchedVehicle):
            applySavedPairedBLECredentials(savedCreds, switchedVehicle: switchedVehicle)
        case .failed(let userMessage, let errorDetail):
            advancePairingSessionEpoch()
            blePairingClient.clearTerminalState()
            blePairingState = .failed(message: userMessage)
            appendLog("保存本机配对密钥到钥匙串失败：\(errorDetail)", category: "BLE")
            return
        }

        blePairingState = state
        if !hasEverConnectedBLE {
            hasEverConnectedBLE = true
            UserDefaults.standard.set(true, forKey: "nd_has_ever_connected_ble")
        }
        bleProjectionTriggerEnabled = true
        UserDefaults.standard.set(true, forKey: "nd_ble_tft_trigger")
        bleClient.configureTFTProjection(enabled: true, mode: bleProjectionMode)
        syncWiFiPollTimer()
        evaluateDashboardWiFiAutoTrigger(reason: "已保存本机配对密钥")
        appendLog("一键蓝牙配对成功（SN=\(credentials.sn)），已保存为本机配对密钥并自动开启「投屏时自动开启仪表画面」，即将自动建立蓝牙连接", category: "BLE")
        try? await Task.sleep(nanoseconds: 350_000_000)
        guard sessionEpoch == currentPairingSessionEpoch(),
              blePairingClient.state == state,
              pairedBLECredentials == credentials,
              !isBLEActive else { return }
        connectBLE(disableDemoImmediately: false)
    }

    func clearBLECredentials() {
        let hasRemainingPaired = pairedBLECredentials?.isConfigured == true
        if !hasRemainingPaired {
            // Synchronously revoke write authorization and connection request BEFORE deleting the last credentials
            // so any concurrent in-flight auth callback cannot emit a stale 0x06 frame or resurrect state.
            advancePairingSessionEpoch()
            blePairingClient.cancelPairing()
            blePairingClient.clearTerminalState()
            bleTransportSwitch.setActiveMode(.telemetry)
            blePairingState = .idle
            bleClient.configureTFTNaviTheme(nil)
            bleClient.configureTFTProjection(enabled: false, mode: bleProjectionMode)
            bleClient.disconnect()
            hasEverConnectedBLE = false
            UserDefaults.standard.set(false, forKey: "nd_has_ever_connected_ble")
            autoConnectAndCastOnDashboardWiFi = false
            bleProjectionTriggerEnabled = false
            bleTFTNaviThemeMode = .off
            UserDefaults.standard.set(NinebotTFTNaviThemeMode.off.rawValue, forKey: "nd_ble_tft_navi_theme_mode")
            pendingAutoCastWiFiKey = nil
        } else if isBLEActive && activeBLECredentialSource != .oneClickPaired {
            bleClient.disconnect()
        }
        do {
            try credentialStore.deleteCredentials()
            bleCredentials = nil
            if case .keyInvalid = bleState {
                bleState = .disconnected
            }
            if hasRemainingPaired {
                appendLog("已清除手动离线蓝牙凭证（保留本机一键配对密钥）", category: "BLE")
            } else {
                appendLog("已清除钥匙串中的离线蓝牙凭证（已重新锁定自动联动与仪表显示实验设置）", category: "BLE")
            }
        } catch {
            appendLog("清除离线蓝牙凭证失败：\(error.localizedDescription)", category: "BLE")
        }
    }

    func clearPairedBLECredentials() {
        advancePairingSessionEpoch()
        blePairingClient.cancelPairing()
        blePairingClient.clearTerminalState()
        bleTransportSwitch.setActiveMode(.telemetry)
        blePairingState = .idle
        let hasRemainingOffline = bleCredentials?.isConfigured == true
        if !hasRemainingOffline {
            bleClient.configureTFTNaviTheme(nil)
            bleClient.configureTFTProjection(enabled: false, mode: bleProjectionMode)
            bleClient.disconnect()
            hasEverConnectedBLE = false
            UserDefaults.standard.set(false, forKey: "nd_has_ever_connected_ble")
            autoConnectAndCastOnDashboardWiFi = false
            bleProjectionTriggerEnabled = false
            bleTFTNaviThemeMode = .off
            UserDefaults.standard.set(NinebotTFTNaviThemeMode.off.rawValue, forKey: "nd_ble_tft_navi_theme_mode")
            pendingAutoCastWiFiKey = nil
        } else if isBLEActive && activeBLECredentialSource == .oneClickPaired {
            bleClient.disconnect()
        }
        do {
            try credentialStore.deletePairedCredentials()
            pairedBLECredentials = nil
            if case .keyInvalid = bleState {
                bleState = .disconnected
            }
            if hasRemainingOffline {
                appendLog("已删除本机一键配对密钥（保留手动离线凭证）", category: "BLE")
            } else {
                appendLog("已删除本机一键配对密钥（已重新锁定自动联动与仪表显示实验设置）", category: "BLE")
            }
        } catch {
            appendLog("删除本机配对密钥失败：\(error.localizedDescription)", category: "BLE")
        }
    }

    func updateVehicleProfile(_ profile: NinebotVehicleProfile) {
        vehicleProfile = profile
        bleClient.updateProfile(profile)
        syncTFTNaviThemeToBLEClient(forceSend: false)
        pipeline.update(ninebotRangeMode: profile.rangeMode)
        do {
            try credentialStore.saveProfile(profile)
        } catch {
            appendLog("保存车型 Profile 失败：\(error.localizedDescription)", category: "BLE")
        }
        appendLog(String(format: "已应用车型 Profile：%@ (BLE=0x%02X DIS=0x%02X VCU=0x%02X TFT=0x%02X 功率解析=%@ 续航模式=%@)",
                         profile.preset.displayName, profile.bleBoard, profile.disBoard, profile.vcuBoard, profile.tftBoard,
                         profile.powerDecodingMode.diagnosticLabel, profile.rangeMode.displayName),
                  category: "BLE")
    }

    func startBLEScan() {
        discoveredBLEDevices.removeAll()
        discoveredXiaohaReadings.removeAll()
        bleTransport.startScan()
        appendLog("开始扫描附近九号车辆与小哈锂电广播…", category: "BLE")
    }

    func stopBLEScan() {
        bleTransport.stopScan()
    }

    // MARK: - Independent External Motor Controller Controls

    var isControllerActive: Bool {
        controllerState.isActive
    }

    func toggleExternalControllerConnection() {
        if isControllerActive {
            disconnectExternalController()
        } else {
            connectExternalController()
        }
    }

    func connectExternalController(disableDemoImmediately: Bool = true) {
        guard externalControllerConfig.enabled else {
            appendLog("尚未启用外接控制器，请在「设置 → 外接控制器」中开启", category: "CTRL")
            return
        }
        guard externalControllerConfig.isDeviceConfigured else {
            appendLog("尚未选择目标控制器，请先在「设置 → 外接控制器」中扫描选择", category: "CTRL")
            return
        }
        if isDemoMode {
            if disableDemoImmediately {
                isDemoMode = false
                disableDemoOnceControllerConnects = false
                appendLog("连接外接控制器时已自动关闭模拟骑行模式", category: "CTRL")
            } else {
                disableDemoOnceControllerConnects = true
            }
        }
        externalControllerClient.connect(config: externalControllerConfig)
    }

    func disconnectExternalController() {
        disableDemoOnceControllerConnects = false
        externalControllerClient.disconnect()
    }

    func updateExternalControllerConfig(_ updated: ExternalControllerConfig) {
        let prev = externalControllerConfig
        let normalized = updated.normalized()
        externalControllerConfig = normalized
        persistExternalControllerConfig(normalized)
        pipeline.update(controllerConfig: normalized)
        externalControllerClient.updateConfig(normalized)
        syncGearPollingModeToBLEClient()
        if prev.enabled && !normalized.enabled {
            appendLog("已关闭外接控制器连接并断开链路", category: "CTRL")
        }
    }

    func selectExternalControllerDevice(_ device: BLEDiscoveredDevice) {
        guard !device.isNinebotCandidate else {
            appendLog("已忽略九号车辆主蓝牙设备（不可作为外接控制器）：\(device.name)", category: "CTRL")
            return
        }
        var next = externalControllerConfig
        next.kind = ExternalControllerRegistry.selectionKind(for: device, current: next.kind)
        let resolvedNameHint = device.nameSource == .placeholder ? "" : device.name
        let changedDevice = next.deviceNameHint.caseInsensitiveCompare(resolvedNameHint) != .orderedSame
            || next.preferredDeviceID != device.id
        next.deviceNameHint = resolvedNameHint
        next.preferredDeviceID = device.id
        if changedDevice {
            next.lingboBondPassword = ""
            next.yanxinPassword = ""
            next.lastAutoSyncedSummary = nil
            next.manualOverridePolePairs = false
            next.manualOverrideWheelCircumference = false
            next.manualOverrideGearRatio = false
        }
        updateExternalControllerConfig(next)
        appendLog("已选择外接控制器：\(device.name)（\(next.kind.displayName)）", category: "CTRL")
    }

    func requestReSyncControllerParams() {
        externalControllerClient.requestReSyncAutoParams()
    }

    func startExternalControllerScan() {
        let savedID = externalControllerConfig.preferredDeviceID
        controllerDeviceScan.start { $0.id == savedID || ExternalControllerRegistry.matchedKind(for: $0) != nil }
        bleTransport.controllerChannel.startScan()
        appendLog("开始扫描附近外接控制器…", category: "CTRL")
    }

    func stopExternalControllerScan() {
        controllerDeviceScan.stop()
        bleTransport.controllerChannel.stopScan()
    }

    private func loadStoredExternalControllerConfig() {
        if let data = UserDefaults.standard.data(forKey: "nd_ext_controller_config"),
           let decoded = try? JSONDecoder().decode(ExternalControllerConfig.self, from: data) {
            externalControllerConfig = decoded.normalized()
            externalControllerClient.updateConfig(externalControllerConfig)
        }
    }

    private func persistExternalControllerConfig(_ config: ExternalControllerConfig) {
        if let data = try? JSONEncoder().encode(config) {
            UserDefaults.standard.set(data, forKey: "nd_ext_controller_config")
        }
    }

    // MARK: - Bluetooth Smart BMS / Metering Module (JK / JBD / ANT / Daly / TianPower / Yanyang / Lanbao / LuXing)

    var isBMSActive: Bool {
        bmsState.isActive
    }

    func toggleBMSConnection() {
        if isBMSActive {
            disconnectBMS()
        } else {
            connectBMS()
        }
    }

    func connectBMS() {
        guard bmsConfig.enabled else {
            appendLog("尚未启用蓝牙 BMS / 计量模块，请在「电量设置」中开启", category: "BMS")
            return
        }
        guard bmsConfig.isDeviceConfigured else {
            appendLog("尚未选择目标 BMS / 计量模块，请先扫描并选择设备", category: "BMS")
            return
        }
        smartBMSClient.connect(config: bmsConfig)
    }

    func disconnectBMS() {
        smartBMSClient.disconnect()
    }

    func updateBMSConfig(_ updated: BMSConfig) {
        let prev = bmsConfig
        let normalized = updated.normalized()
        bmsConfig = normalized
        persistBMSConfig(normalized)
        pipeline.update(bmsConfig: normalized)
        smartBMSClient.updateConfig(normalized)
        if prev.enabled && !normalized.enabled {
            smartBMSClient.disconnect()
            appendLog("已关闭蓝牙 BMS / 计量模块连接并断开链路", category: "BMS")
        } else if (prev.kind != normalized.kind || prev.lanbaoMatchCode != normalized.lanbaoMatchCode) && isBMSActive {
            smartBMSClient.connect(config: normalized)
        }
    }

    func selectBMSDevice(_ device: BLEDiscoveredDevice) {
        guard !device.isNinebotCandidate else {
            appendLog("已忽略九号车辆主蓝牙设备（不可作为独立 BMS）：\(device.name)", category: "BMS")
            return
        }
        var next = bmsConfig
        next.enabled = true
        next.deviceNameHint = device.nameSource == .placeholder ? "" : device.name
        next.preferredDeviceID = device.id
        if next.kind != .auto, let inferred = BMSDriverRegistry.inferKind(for: device), inferred.score >= 85 {
            next.kind = inferred.kind
        }
        updateBMSConfig(next)
        appendLog("已选择蓝牙 BMS / 计量模块：\(device.name)（协议：\(next.kind.displayName)）", category: "BMS")
    }

    func startBMSScan() {
        let savedID = bmsConfig.preferredDeviceID
        bmsDeviceScan.start { $0.id == savedID || BMSDriverRegistry.inferKind(for: $0) != nil }
        bleTransport.bmsChannel.startScan()
        appendLog("开始扫描附近蓝牙 BMS / 计量模块…", category: "BMS")
    }

    func stopBMSScan() {
        bmsDeviceScan.stop()
        bleTransport.bmsChannel.stopScan()
    }

    private func loadStoredBMSConfig() {
        if let data = UserDefaults.standard.data(forKey: "nd_smart_bms_config"),
           let decoded = try? JSONDecoder().decode(BMSConfig.self, from: data) {
            bmsConfig = decoded.normalized()
            smartBMSClient.updateConfig(bmsConfig)
        }
    }

    private func persistBMSConfig(_ config: BMSConfig) {
        if let data = try? JSONEncoder().encode(config) {
            UserDefaults.standard.set(data, forKey: "nd_smart_bms_config")
        }
    }

    // MARK: - Abstracted Battery & Xiaoha Settings

    func updateBatterySettings(_ updated: BatterySettingsConfig, resetEstimator: Bool = false) {
        let clamped = BatterySettingsConfig(
            xiaohaEnabled: updated.xiaohaEnabled,
            xiaohaBoundPrefix: updated.xiaohaBoundPrefix,
            xiaohaBoundDeviceID: updated.xiaohaBoundDeviceID,
            xiaohaScanIntervalSec: updated.xiaohaScanIntervalSec,
            voltagePlatform: updated.voltagePlatform,
            batteryChemistry: updated.batteryChemistry,
            batteryCapacityAh: updated.batteryCapacityAh,
            forceVoltageSimulation: updated.forceVoltageSimulation,
            preferIntegratedSOC: updated.preferIntegratedSOC
        )
        let xiaohaTurnedOff = batterySettings.xiaohaEnabled && !clamped.xiaohaEnabled
        let bindingChanged = batterySettings.xiaohaBoundPrefix != clamped.xiaohaBoundPrefix
            || batterySettings.xiaohaBoundDeviceID != clamped.xiaohaBoundDeviceID

        batterySettings = clamped
        if let data = try? JSONEncoder().encode(clamped) {
            UserDefaults.standard.set(data, forKey: "nd_battery_settings")
        }
        if xiaohaTurnedOff || bindingChanged {
            latestXiaohaReading = nil
            pipeline.update(batterySettings: clamped, clearXiaohaReading: true)
        } else {
            pipeline.update(batterySettings: clamped)
        }
        if resetEstimator {
            pipeline.resetBatteryEstimator()
        }
        applyXiaohaScannerConfig()
        appendLog(
            String(
                format: "电量配置已更新：小哈=%@ | 平台=%@ | 体系=%@ | 容量=%.0fAh | 强制电压估算=%@ | BMS能量积分=%@",
                clamped.xiaohaEnabled ? "开(\(Int(clamped.xiaohaScanIntervalSec))s)" : "关",
                clamped.voltagePlatform.displayName,
                clamped.batteryChemistry.displayName,
                clamped.batteryCapacityAh,
                clamped.forceVoltageSimulation ? "开" : "关",
                clamped.preferIntegratedSOC ? "开" : "关"
            ),
            category: "BAT"
        )
    }

    func bindXiaohaBattery(_ reading: XiaohaBatteryReading) {
        var next = batterySettings
        next.xiaohaEnabled = true
        next.xiaohaBoundPrefix = reading.devicePrefix
        next.xiaohaBoundDeviceID = reading.deviceID
        updateBatterySettings(next)
        latestXiaohaReading = reading
        pipeline.update(xiaohaReading: reading)
        appendLog("已绑定小哈锂电：\(reading.devicePrefix)（当前 \(reading.percent)%，RSSI=\(reading.rssi) dBm）", category: "BAT")
    }

    func unbindXiaohaBattery() {
        var next = batterySettings
        next.xiaohaBoundPrefix = nil
        next.xiaohaBoundDeviceID = nil
        updateBatterySettings(next)
        appendLog("已解除小哈电池绑定，切换为自动匹配信号最强的小哈广播", category: "BAT")
    }

    func triggerXiaohaScanNow() {
        bleTransport.triggerXiaohaScanNow()
        appendLog("已触发一次小哈锂电蓝牙广播扫描", category: "BAT")
    }

    private func loadStoredBatterySettings() {
        if let data = UserDefaults.standard.data(forKey: "nd_battery_settings"),
           let decoded = try? JSONDecoder().decode(BatterySettingsConfig.self, from: data) {
            batterySettings = decoded
        }
    }

    private func applyXiaohaScannerConfig() {
        bleTransport.configureXiaohaScan(
            enabled: batterySettings.xiaohaEnabled,
            intervalSec: batterySettings.xiaohaScanIntervalSec,
            boundPrefix: batterySettings.xiaohaBoundPrefix,
            boundDeviceID: batterySettings.xiaohaBoundDeviceID
        )
    }

    private func loadStoredBLEConfig() {
        do {
            var loadedManual = try credentialStore.loadCredentials()
            if !hasEverConnectedBLE,
               var manual = loadedManual,
               manual.protocolKind == .v2Auth,
               NinebotBLECredentials.preferredManualOfflineProtocol(sn: manual.sn, bleKeyHex: manual.bleKeyHex) == .shortFrameAuth {
                manual.protocolKind = .shortFrameAuth
                loadedManual = manual
                try? credentialStore.saveCredentials(manual)
            }
            bleCredentials = loadedManual
            pairedBLECredentials = try credentialStore.loadPairedCredentials()
            if let savedProfile = try credentialStore.loadProfile() {
                vehicleProfile = savedProfile
                bleClient.updateProfile(savedProfile)
                pipeline.update(ninebotRangeMode: savedProfile.rangeMode)
            }
        } catch {
            appendLog("读取钥匙串 BLE 配置失败：\(error.localizedDescription)", category: "BLE")
        }
    }

    func refreshLocalIP() {
        localIP = LocalNetworkAddress.preferredIPv4()
    }

    /// Generates complete diagnostic text report (device/network header + all timestamped logs).
    func exportDiagnosticText() -> String {
        logStore.buildExportText(metadata: currentExportMetadata(), redacted: redactDiagnosticLogs)
    }

    /// Writes complete diagnostic log report into a shareable temporary `.txt` file.
    func exportDiagnosticFileURL() -> URL? {
        do {
            let url = try logStore.writeExportFile(metadata: currentExportMetadata(), redacted: redactDiagnosticLogs)
            appendLog("已生成导出日志文件：\(url.lastPathComponent)", category: "LOG")
            return url
        } catch {
            appendLog("导出日志文件失败：\(error.localizedDescription)", category: "LOG")
            return nil
        }
    }

    func clearLogs() {
        logStore.clear()
        logs = []
        appendLog("日志已清空", category: "LOG")
    }

    private func syncBatteryToPipeline() {
        let level = Double(UIDevice.current.batteryLevel)
        let state = UIDevice.current.batteryState
        let charging = (state == .charging || state == .full)
        pipeline.update(batteryLevel: level, isCharging: charging)
    }

    private func observeBatteryChanges() {
        let nc = NotificationCenter.default
        let levelObs = nc.addObserver(forName: UIDevice.batteryLevelDidChangeNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.syncBatteryToPipeline()
            }
        }
        let stateObs = nc.addObserver(forName: UIDevice.batteryStateDidChangeNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.syncBatteryToPipeline()
            }
        }
        lifecycleObservers.append(contentsOf: [levelObs, stateObs])
    }

    private func observeAppLifecycle() {
        let nc = NotificationCenter.default
        let fg = nc.addObserver(forName: UIApplication.willEnterForegroundNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.handleEnterForeground()
            }
        }
        let active = nc.addObserver(forName: UIApplication.didBecomeActiveNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.handleEnterForeground()
            }
        }
        let bg = nc.addObserver(forName: UIApplication.didEnterBackgroundNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.handleEnterBackground()
            }
        }
        lifecycleObservers.append(contentsOf: [fg, active, bg])
    }

    private func syncBackgroundPowerState() {
        let appForeground = !isInBackgroundState
        let hasHTTPClients = previewServer.hasActiveStreamClients
        let streamerReady = isStreamingToNinebot && streamer.acceptsVideoFrames
        let needRender = BackgroundPowerPolicy.shouldRunRenderLoop(
            appForeground: appForeground,
            isStreaming: isStreamingToNinebot,
            streamerAcceptsVideoFrames: streamerReady,
            hasHTTPStreamClients: hasHTTPClients
        )
        pipeline.setPaused(!needRender)

        let bleStandby = BackgroundPowerPolicy.shouldUseBLEBackgroundStandby(
            appForeground: appForeground,
            isStreaming: isStreamingToNinebot,
            hasHTTPStreamClients: hasHTTPClients,
            powerSavingEnabled: powerSavingEnabled
        )
        bleClient.setBackgroundStandbyMode(bleStandby)
        externalControllerClient.setBackgroundStandbyMode(bleStandby)
        smartBMSClient.setBackgroundStandbyMode(bleStandby)
        // Pause Xiaoha when backgrounded without HTTP viewers and without active streaming (or during cold-wait under Power Saving Mode).
        let pauseXiaoha = isInBackgroundState && !hasHTTPClients && (!isStreamingToNinebot || (powerSavingEnabled && !streamerReady))
        // Allow brief background BLE scan when verifying a newly-joined ambiguous 192.168.1.x dashboard Wi-Fi
        // or while waiting out the 3s vehicle boot settle window.
        let allowBgConnectScan = !bleStandby || (pendingAutoCastWiFiKey != nil) || (autoCastDelayTargetKey != nil)
        bleTransport.setAppBackgroundState(
            inBackground: isInBackgroundState,
            pauseXiaoha: pauseXiaoha,
            allowBackgroundConnectScan: allowBgConnectScan
        )
        syncWiFiPollTimer()
    }

    /// Probes `<wifi /24>.1:8888` (and the configured target) and starts casting once the panel answers twice in a
    /// row. Yadea has no BLE credential gate, so a reachable control port is proof enough.
    func evaluateYadeaHotspotAutoTrigger(reason: String) {
        guard dashboardModel.codec == .yadeaTCP else { return }
        guard autoCastOnYadeaHotspot, !isStreamingToNinebot else { return }
        let now = ProcessInfo.processInfo.systemUptime
        guard now - lastYadeaManualStopUptime >= 90 else { return }
        guard let wifiIP = LocalNetworkAddress.wifiIPv4(),
              let gateway = LocalNetworkAddress.gatewayCandidate(from: wifiIP),
              gateway != wifiIP else { return }

        var candidates: [String] = []
        let configured = targetIP.trimmingCharacters(in: .whitespacesAndNewlines)
        if !configured.isEmpty, configured != gateway { candidates.append(configured) }
        candidates.append(gateway)

        guard !yadeaProbeInFlight else { return }
        yadeaProbeInFlight = true
        DispatchQueue.global(qos: .utility).async {
            let hit = candidates.first {
                LocalNetworkAddress.probeTCP(host: $0, port: YadeaProtocol.controlPort, timeout: 0.6)
            }
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                self.yadeaProbeInFlight = false
                guard let hit else {
                    self.yadeaHotspotStreak = 0
                    return
                }
                guard !self.isStreamingToNinebot, self.autoCastOnYadeaHotspot else { return }
                self.yadeaHotspotStreak += 1
                guard self.yadeaHotspotStreak >= 2 else { return }
                self.yadeaHotspotStreak = 0
                if self.targetIP != hit {
                    self.targetIP = hit
                    self.appendLog("[\(reason)] 检测到雅迪仪表热点（本机 \(wifiIP) → \(hit)），已对齐目标 IP 并自动开始投屏", category: "NINEBOT")
                } else {
                    self.appendLog("[\(reason)] 检测到雅迪仪表热点（\(hit):\(YadeaProtocol.controlPort) 可连接），自动开始投屏", category: "NINEBOT")
                }
                self.startNinebotStreaming(isAutoInitiated: true)
            }
        }
    }

    private func syncWiFiPollTimer() {
        let yadeaAutoCast = dashboardModel.codec == .yadeaTCP && autoCastOnYadeaHotspot
        let shouldPoll = (!isInBackgroundState || !powerSavingEnabled)
            && ((hasEverConnectedBLE && autoConnectAndCastOnDashboardWiFi) || yadeaAutoCast)
        if shouldPoll {
            guard wifiPollTimer == nil else { return }
            wifiPollTimer = Timer.scheduledTimer(withTimeInterval: 2.0, repeats: true) { [weak self] _ in
                Task { @MainActor [weak self] in
                    guard let self else { return }
                    let stillWanted = (!self.isInBackgroundState || !self.powerSavingEnabled)
                        && ((self.hasEverConnectedBLE && self.autoConnectAndCastOnDashboardWiFi)
                            || (self.dashboardModel.codec == .yadeaTCP && self.autoCastOnYadeaHotspot))
                    guard stillWanted else {
                        self.syncWiFiPollTimer()
                        return
                    }
                    self.lastPeriodicWiFiCheckUptime = ProcessInfo.processInfo.systemUptime
                    if self.dashboardModel.codec == .yadeaTCP {
                        self.evaluateYadeaHotspotAutoTrigger(reason: "Wi-Fi 状态巡检")
                    } else {
                        self.evaluateDashboardWiFiAutoTrigger(reason: "Wi-Fi 状态巡检")
                    }
                }
            }
        } else {
            wifiPollTimer?.invalidate()
            wifiPollTimer = nil
        }
    }

    private func handleEnterForeground() {
        let wasBackground = isInBackgroundState
        isInBackgroundState = false
        pipeline.update(appForeground: true)
        sensorProvider.resumeFromBackgroundIfNeeded()
        syncBackgroundPowerState()
        if wasBackground && isStreamingToNinebot {
            appendLog("应用回到前台（投屏运行中）", category: "SYS")
            if keepAliveEnabled && !keepAlive.isRunning {
                keepAlive.start()
            }
        }
        refreshLocalIP()
        evaluateDashboardWiFiAutoTrigger(reason: "回到前台")
    }

    private func startDashboardWiFiMonitor() {
        wifiMonitor.pathUpdateHandler = { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.refreshLocalIP()
                self.evaluateDashboardWiFiAutoTrigger(reason: "Wi-Fi 网络变化")
            }
        }
        wifiMonitor.start(queue: wifiMonitorQueue)
        syncWiFiPollTimer()
        evaluateDashboardWiFiAutoTrigger(reason: "应用启动")
    }

    /// Switchable feature #1 (iOS): Automatically detects Ninebot dashboard Wi-Fi (`en0` in 192.168.49.x /
    /// 192.168.169.x / 192.168.1.x or configured target subnet), connects BLE, and starts casting.
    /// For ambiguous `192.168.1.x` subnets (which can overlap with home routers), waits for BLE vehicle
    /// authentication before launching UDP streaming to avoid false triggers at home.
    func evaluateDashboardWiFiAutoTrigger(reason: String) {
        if dashboardModel.codec == .yadeaTCP {
            evaluateYadeaHotspotAutoTrigger(reason: reason)
        }
        let now = ProcessInfo.processInfo.systemUptime
        let detected = LocalNetworkAddress.detectDashboardWiFi(
            wifiIP: LocalNetworkAddress.wifiIPv4(),
            configuredTargetIP: targetIP
        )
        let prevKey = detectedDashboardWiFi?.sessionKey
        detectedDashboardWiFi = detected
        vehicleBootGuard.observeDashboardLink(sessionKey: detected?.sessionKey, now: now, armSettleIfNew: true)

        guard let detected else {
            cancelPendingAutoCastDelay()
            if let oldKey = prevKey {
                userManuallyStoppedForWiFiKey = nil
                stoppedByDashboardExitForWiFiKey = nil
                confirmedPowerOffSinceDashboardExit = false
                lastIdle5013Reachable = nil
                autoTriggeredForWiFiKey = nil
                pendingAutoCastWiFiKey = nil
                lastBlockedAutoTriggerLogKey = nil
                if hasEverConnectedBLE && autoConnectAndCastOnDashboardWiFi {
                    appendLog("[\(reason)] 仪表 Wi-Fi 已断开（原 \(oldKey)），已重置自动联动状态等待下次开机", category: "NINEBOT")
                }
            }
            return
        }

        let key = detected.sessionKey
        if autoCastDelayTargetKey != nil && autoCastDelayTargetKey != key {
            cancelPendingAutoCastDelay()
        }
        if userManuallyStoppedForWiFiKey != nil && userManuallyStoppedForWiFiKey != key {
            userManuallyStoppedForWiFiKey = nil
        }
        if stoppedByDashboardExitForWiFiKey != nil && stoppedByDashboardExitForWiFiKey != key {
            stoppedByDashboardExitForWiFiKey = nil
            confirmedPowerOffSinceDashboardExit = false
            lastIdle5013Reachable = nil
        }
        if autoTriggeredForWiFiKey != nil && autoTriggeredForWiFiKey != key {
            autoTriggeredForWiFiKey = nil
        }
        if pendingAutoCastWiFiKey != nil && pendingAutoCastWiFiKey != key {
            pendingAutoCastWiFiKey = nil
        }
        if lastBlockedAutoTriggerLogKey != nil && lastBlockedAutoTriggerLogKey != key {
            lastBlockedAutoTriggerLogKey = nil
        }

        guard hasEverConnectedBLE && autoConnectAndCastOnDashboardWiFi else { return }
        guard !isStreamingToNinebot else { return }
        if userManuallyStoppedForWiFiKey == key || stoppedByDashboardExitForWiFiKey == key {
            cancelPendingAutoCastDelay()
            if reason == "回到前台" && lastBlockedAutoTriggerLogKey != key {
                lastBlockedAutoTriggerLogKey = key
                let blockWhy = userManuallyStoppedForWiFiKey == key
                    ? "本次 Wi-Fi 会话曾手动停止"
                    : "车机曾发 0xFF 退屏且期间未监测到 Wi-Fi 断连或主电源重启"
                appendLog("[\(reason)] 检测到仪表 Wi-Fi（en0=\(detected.localIP)），因\(blockWhy)跳过自动重投", category: "NINEBOT")
            }
            return
        }
        guard autoTriggeredForWiFiKey != key else { return }
        guard dashboardModel.brand == .ninebot else { return }
        guard !isBLEPairingActive else { return }
        guard hasValidBLECredentials else { return }
        if case .keyInvalid = bleState { return }

        if vehicleBootGuard.isConfirmedPoweredOff || bleTelemetry.effectiveVehiclePoweredOn == false {
            cancelPendingAutoCastDelay()
            if lastBlockedAutoTriggerLogKey != key {
                lastBlockedAutoTriggerLogKey = key
                appendLog("[\(reason)] 检测到仪表 Wi-Fi（en0=\(detected.localIP)），但车辆当前处于关机/锁车状态，等待开机后再自动投屏", category: "NINEBOT")
            }
            return
        }

        if NinebotDashboardModel.isKnownDefaultIP(targetIP) && targetIP != detected.gatewayIP {
            targetIP = detected.gatewayIP
            appendLog("检测到仪表 Wi-Fi（en0=\(detected.localIP)），已自动对齐目标 IP -> \(detected.gatewayIP)", category: "NINEBOT")
        }

        let bootWaitSec = vehicleBootGuard.remainingDelay(now: now)
        if detected.isUnambiguousDashboardSubnet || bleState.isConnected {
            if bootWaitSec > 0.05 {
                bleClient.deferTFTWrites(for: bootWaitSec, reason: "车机启动缓冲")
                if !isBLEActive && !bleState.isConnected {
                    connectBLE(disableDemoImmediately: false)
                }
                scheduleDelayedAutoCast(
                    forKey: key,
                    targetUptime: vehicleBootGuard.bootReadyAtUptime,
                    delaySec: bootWaitSec,
                    reason: reason
                )
                return
            }
            cancelPendingAutoCastDelay()
            autoTriggeredForWiFiKey = key
            pendingAutoCastWiFiKey = nil
            if detected.isUnambiguousDashboardSubnet {
                appendLog("[\(reason)] 检测到九号仪表专属 Wi-Fi（en0=\(detected.localIP) -> \(detected.gatewayIP)），自动连蓝牙并开启投屏", category: "NINEBOT")
            } else {
                appendLog("[\(reason)] 检测到仪表 Wi-Fi（en0=\(detected.localIP) -> \(detected.gatewayIP)）且车辆蓝牙已在线，自动开启投屏", category: "NINEBOT")
            }
            startNinebotStreaming(isAutoInitiated: true)
        } else if pendingAutoCastWiFiKey != key {
            pendingAutoCastWiFiKey = key
            appendLog("[\(reason)] 检测到疑似仪表 Wi-Fi（en0=\(detected.localIP) -> \(detected.gatewayIP)），先自动连接蓝牙确认实车在线后再启动投屏（防家用路由器误触）", category: "NINEBOT")
            if bootWaitSec > 0.05 {
                bleClient.deferTFTWrites(for: bootWaitSec, reason: "车机启动缓冲")
            }
            if !isBLEActive {
                connectBLE(disableDemoImmediately: false)
            }
        }
    }

    private func handleEnterBackground() {
        let changed = !isInBackgroundState
        isInBackgroundState = true
        pipeline.update(appForeground: false)
        if isStreamingToNinebot {
            if changed {
                appendLog("应用切入后台/锁屏（投屏保持运行，后台保活=\(keepAlive.isRunning ? "开" : "关")，省电模式=\(powerSavingEnabled ? "开" : "关")）", category: "SYS")
            }
        } else {
            sensorProvider.pauseForBackground()
        }
        syncBackgroundPowerState()
    }

    private func currentExportMetadata() -> [(String, String)] {
        let stats = streamer.stats
        let wifi = LocalNetworkAddress.wifiIPv4() ?? "未连接"
        let allIPs = LocalNetworkAddress.allIPv4().joined(separator: ", ")
        let device = UIDevice.current
        let bleStats = bleClient.readStats
        let bleMeta: String
        let candidates = orderedBLECandidates
        if let primary = candidates.first {
            let slotSummary = candidates.map { "\($0.source.displayName)(\($0.credentials.sn))" }.joined(separator: " → ")
            let activeTag = activeBLECredentialSource.map { " | 当前=\($0.displayName)" } ?? ""
            bleMeta = "\(bleState.statusText) | 顺序=\(slotSummary)\(activeTag) | 凭证=\(primary.credentials.authorizationStatusSummary()) | 读成功=\(bleStats.ok)/失败=\(bleStats.fail) | 功率解析=\(vehicleProfile.powerDecodingMode.diagnosticLabel)"
        } else {
            bleMeta = "未配置蓝牙密钥"
        }
        let ctrlStats = externalControllerClient.frameStats
        let ctrlMeta: String
        if externalControllerConfig.enabled {
            let proto = controllerTelemetry.detectedProtocolLabel ?? "待识别"
            let mos = controllerTelemetry.controllerTempC.map { "\($0)°C" } ?? "--"
            let mot = controllerTelemetry.motorTempC.map { "\($0)°C" } ?? "--"
            ctrlMeta = "\(externalControllerConfig.kind.displayName) | \(controllerState.statusText) | 协议=\(proto) | 有效帧=\(ctrlStats.valid)/丢弃=\(ctrlStats.dropped)B | 极对=\(externalControllerConfig.motorPolePairs) 传动比=\(String(format: "%.2f", externalControllerConfig.gearRatio)) 周长=\(String(format: "%.2f", externalControllerConfig.wheelCircumferenceMeters))m 微调=\(Int((externalControllerConfig.speedCalibrationFactor * 100).rounded()))% 防延迟=\(externalControllerConfig.imuLeadCompensationEnabled ? "开" : "关") | MOS=\(mos) 电机=\(mot)"
        } else {
            ctrlMeta = "未启用"
        }
        let bmsStats = smartBMSClient.frameStats
        let bmsMeta: String
        if bmsConfig.enabled {
            let proto = bmsTelemetry.detectedProtocolLabel ?? bmsConfig.kind.displayName
            let socStr = bmsTelemetry.socPercent.map { "\($0)%" } ?? "--"
            let voltStr = bmsTelemetry.packVoltageVolts.map { String(format: "%.2fV", $0) } ?? "--"
            let curStr = bmsTelemetry.currentAmps.map { String(format: "%+.1fA", $0) } ?? "--"
            let deltaStr = bmsTelemetry.deltaCellMillivolts.map { "\($0)mV" } ?? "--"
            bmsMeta = "\(bmsState.statusText) | 协议=\(proto) | SOC=\(socStr) 电压=\(voltStr) 电流=\(curStr) 压差=\(deltaStr) | 有效帧=\(bmsStats.valid)/丢弃=\(bmsStats.dropped)B"
        } else {
            bmsMeta = "未启用"
        }
        let isZeeho = dashboardModel.brand == .zeeho
        let isYadea = dashboardModel.codec == .yadeaTCP
        let targetPortLabel = isYadea
            ? "TCP 8888 控制 + UDP 8889 图片"
            : (isZeeho
                ? "TCP 10930 → 10922/10711/10710"
                : (dashboardModel == .sevenInch ? "UDP 5013/5014 KCP" : "UDP 5012/5013"))
        let portCheckLabel = stats.portConflictDetected
            ? (stats.portConflictMessage ?? "端口被占用")
            : (isYadea ? "不占用 5012/5013（雅迪走 8888/8889）" : (isZeeho ? "正常独占 TCP 10922/10711/10710" : "正常独占 5012/5013"))
        return [
            ("应用版本", "NinebotDash \(appVersionLabel)"),
            ("设备与系统", "\(device.model) · \(device.systemName) \(device.systemVersion)"),
            ("本机 Wi-Fi (en0)", wifi),
            ("全部活跃 IPv4", allIPs.isEmpty ? "无" : allIPs),
            ("\(dashboardModel.brand.displayName)目标 IP", "\(targetIP) (\(targetPortLabel))"),
            ("仪表型号", "\(dashboardModel.displayName) (\(dashboardModel.width)×\(dashboardModel.height) · \(dashboardModel.codec.rawValue))"),
            ("推流状态", "\(stats.statusText) | 运行=\(stats.isRunning) | 心跳=\(stats.isConnected)"),
            ("端口占用检查", portCheckLabel),
            ("链路自愈与防抢屏", "自愈重建=\(stats.socketRecoveryCount) 次 | 防抢屏5FPS=\(antiPreemptKeepalive ? "开" : "关")\(stats.unsupportedDashboardDetected ? " | 协议拦截=\(stats.unsupportedDashboardMessage ?? "不支持")" : "")"),
            ("自适应流控", String(format: "档位=L%d | 码率上限=%d kbps | RTT=%.1fms | 拥塞跳过=%llu 帧 | 丢旧帧=%llu 帧 | 仪表丢包=%llu 次",
                                stats.congestionLevel, stats.activeBitrateKbps, stats.currentRttMs,
                                stats.skippedCongestionFrames, stats.droppedStaleFrames, stats.dashboardLossReports)),
            ("仪表控制反馈", stats.lastControlReport ?? "无"),
            ("累计统计", String(format: "%.1f FPS | %.0f kbps | %llu 帧 / %llu 包 / %llu KB",
                                stats.currentFps, stats.currentKbps, stats.framesSent, stats.packetsSent, stats.bytesSent / 1024)),
            ("蓝牙只读遥测", bleMeta),
            ("外接控制器", ctrlMeta),
            ("蓝牙 BMS / 计量模块", bmsMeta),
            ("BLE 0x23:0x71 开屏", "开关=\(bleProjectionTriggerEnabled ? "开(\(bleProjectionMode.shortName))" : "关") | 状态=\(tftProjectionState.statusText) | 探活应答=\(bleClient.tftProjectionStats.keepaliveRepliesSent) 次 | 退屏ACK=\(bleClient.tftProjectionStats.exitAcksSent) 次 | 仪表WiFi自动联动=\(autoConnectAndCastOnDashboardWiFi ? "开" : "关")"),
            ("TFT字体颜色", "模式=\(bleTFTNaviThemeMode.shortName) | 当前目标=\(effectiveTFTNaviThemeAppearance?.displayName ?? "不控制") | 已提交=\(bleClient.tftNaviThemeStats.sentCount) 次 | 最近=\(bleClient.tftNaviThemeStats.lastEventSummary ?? "无")"),
            ("电量来源与电压", "\(resolvedBattery.summaryText) | 电压寄存器=\(bleTelemetry.activeVoltageSourceDesc ?? String(format: "0x%02X:0x%02X", vehicleProfile.voltageReg.board, vehicleProfile.voltageReg.register)) | 小哈=\(batterySettings.xiaohaEnabled ? "开" : "关") | 容量=\(Int(batterySettings.batteryCapacityAh))Ah | BMS能量积分=\(batterySettings.preferIntegratedSOC ? "开" : "关")"),
            ("主题与模式", "\(activeThemeDescriptor.displayName) (\(activeThemeDescriptor.id)) · 模拟骑行=\(isDemoMode) · BLE优先=\(preferBLETelemetry) · IMU融合=\(imuFusionEnabled) · 省电模式=\(powerSavingEnabled ? "开" : "关") · 帧率=\(targetFps) FPS"),
            ("HTTP 预览", isPreviewServerRunning ? "http://\(localIP):\(activeHttpPort)" : "已关闭")
        ]
    }

    private func logEnvironmentSnapshot(reason: String) {
        let wifi = LocalNetworkAddress.wifiIPv4() ?? "无"
        let allIPs = LocalNetworkAddress.allIPv4().joined(separator: ", ")
        let dev = UIDevice.current
        appendLog("\(reason) | NinebotDash \(appVersionLabel) | \(dev.model) \(dev.systemName) \(dev.systemVersion) | en0=\(wifi) | IPs=[\(allIPs)] | 目标=\(targetIP) | 主题=\(activeThemeDescriptor.id) | 模拟=\(isDemoMode)", category: "SYS")
    }

    private func setupCallbacks() {
        AudioSessionCoordinator.shared.onLog = { [weak self] msg in
            Task { @MainActor in self?.appendLog(msg, category: "NAV") }
        }
        voiceNav.onLog = { [weak self] msg in
            self?.appendLog(msg, category: "NAV")
        }
        pipeline.onPreviewImage = { [weak self] cg in
            self?.previewStore.image = cg
        }
        pipeline.onTelemetrySourceChanged = { [weak self] source in
            Task { @MainActor [weak self] in
                guard let self, self.activeTelemetrySource != source else { return }
                self.activeTelemetrySource = source
            }
        }
        pipeline.onResolvedBatteryChanged = { [weak self] bat in
            Task { @MainActor [weak self] in
                self?.resolvedBattery = bat
            }
        }
        pipeline.onDiagnosticLog = { [weak self] msg, cat in
            Task { @MainActor [weak self] in
                self?.appendLog(msg, category: cat)
            }
        }
        streamer.onStats = { [weak self] stats in
            Task { @MainActor in
                guard let self else { return }
                let wasConnected = self.wasStreamHeartbeatConnected
                self.wasStreamHeartbeatConnected = stats.isConnected
                self.streamStats = stats
                if stats.isConnected && !wasConnected,
                   self.dashboardModel.brand == .ninebot,
                   self.isStreamingToNinebot,
                   self.hasEverConnectedBLE,
                   self.bleProjectionTriggerEnabled,
                   self.bleState.isConnected,
                   !self.vehicleBootGuard.isConfirmedPoweredOff,
                   self.bleTelemetry.effectiveVehiclePoweredOn != false,
                   case .noAckFallback = self.tftProjectionState {
                    self.appendLog(String(
                        format: "仪表 5013 心跳已上线，延迟 %.1fs 等待车机稳定后补发 0x23:0x71 开屏指令",
                        NinebotVehicleBootGuard.defaultSettleDelaySec
                    ), category: "BLE")
                    self.bleClient.requestTFTProjectionStart(
                        mode: self.bleProjectionMode,
                        resetDashboardExit: false,
                        delaySec: NinebotVehicleBootGuard.defaultSettleDelaySec
                    )
                }
            }
        }
        streamer.onLog = { [weak self] msg in
            Task { @MainActor in
                self?.appendLog(msg, category: "NINEBOT")
            }
        }
        keepAlive.onLog = { [weak self] msg in
            Task { @MainActor in
                self?.appendLog(msg, category: "SYS")
            }
        }
        sensorProvider.onLog = { [weak self] msg in
            Task { @MainActor in
                self?.appendLog(msg, category: "GPS")
            }
        }
        blePairingClient.connectedDeviceIDProvider = { [weak self] in
            self?.bleTransport.connectedPeripheralID
        }
        blePairingClient.onStateChanged = { [weak self] state in
            guard let self else { return }
            let emittedEpoch = self.currentPairingSessionEpoch()
            Task { @MainActor [weak self] in
                await self?.handleBLEPairingState(state, sessionEpoch: emittedEpoch)
            }
        }
        blePairingClient.onReadyForButtonPress = {
            Task { @MainActor in
                UINotificationFeedbackGenerator().notificationOccurred(.success)
            }
        }
        blePairingClient.onLog = { [weak self] msg in
            Task { @MainActor in
                self?.appendLog(msg, category: "BLE")
            }
        }
        bleClient.onActiveCredentialSourceChanged = { [weak self] source in
            Task { @MainActor [weak self] in
                self?.activeBLECredentialSource = source
            }
        }
        bleClient.onCredentialProtocolResolved = { [weak self] source, resolvedKind in
            Task { @MainActor [weak self] in
                guard let self, source == .manualOffline else { return }
                guard var creds = self.bleCredentials, creds.protocolKind != resolvedKind else { return }
                creds.protocolKind = resolvedKind
                self.bleCredentials = creds
                try? self.credentialStore.saveCredentials(creds)
            }
        }
        bleClient.onStateChanged = { [weak self] newState in
            Task { @MainActor [weak self] in
                guard let self else { return }
                if newState.isConnected && (!self.hasValidBLECredentials || !self.bleClient.isConnectionRequested) {
                    // Discard stale connected callback from a session that was already disconnected or cleared.
                    return
                }
                let wasConnected = self.bleState.isConnected
                self.bleState = newState
                if newState.isConnected && !wasConnected {
                    let connectedSN: String = {
                        if case .connected(let sn, _) = newState { return sn.uppercased() }
                        return ""
                    }()
                    let activeSource = self.bleClient.activeCredentialSource
                        ?? self.activeBLECredentialSource
                        ?? self.primaryBLECandidate?.source
                    if self.activeBLECredentialSource != activeSource {
                        self.activeBLECredentialSource = activeSource
                    }
                    if let connectedID = self.bleTransport.connectedPeripheralID,
                       !connectedID.isEmpty,
                       let activeSource {
                        switch activeSource {
                        case .manualOffline:
                            if var creds = self.bleCredentials,
                               (connectedSN.isEmpty || creds.sn == connectedSN),
                               creds.preferredPeripheralID != connectedID {
                                creds.preferredPeripheralID = connectedID
                                self.bleCredentials = creds
                                self.bleClient.updatePreferredPeripheralID(connectedID)
                                do {
                                    try self.credentialStore.saveCredentials(creds)
                                    self.appendLog("已自动记住离线凭证对应的车辆蓝牙设备 UUID，后续重启将免扫描直连", category: "BLE")
                                } catch {
                                    self.appendLog("自动保存车辆蓝牙 UUID 到钥匙串失败：\(error.localizedDescription)", category: "BLE")
                                }
                            }
                        case .oneClickPaired:
                            if var creds = self.pairedBLECredentials,
                               (connectedSN.isEmpty || creds.sn == connectedSN),
                               creds.preferredPeripheralID != connectedID {
                                creds.preferredPeripheralID = connectedID
                                self.pairedBLECredentials = creds
                                self.bleClient.updatePreferredPeripheralID(connectedID)
                                do {
                                    try self.credentialStore.savePairedCredentials(creds)
                                    self.appendLog("已自动记住本机配对密钥对应的车辆蓝牙设备 UUID，后续重启将免扫描直连", category: "BLE")
                                } catch {
                                    self.appendLog("自动保存本机配对蓝牙 UUID 到钥匙串失败：\(error.localizedDescription)", category: "BLE")
                                }
                            }
                        }
                    }
                    if !self.hasEverConnectedBLE {
                        self.hasEverConnectedBLE = true
                        UserDefaults.standard.set(true, forKey: "nd_has_ever_connected_ble")
                        self.appendLog("首次成功连接车辆蓝牙，已解锁自动联动与 BLE 0x23:0x71 开屏设置", category: "BLE")
                    }
                    if self.disableDemoOnceBLEConnects {
                        self.disableDemoOnceBLEConnects = false
                        if self.isDemoMode {
                            self.isDemoMode = false
                            self.appendLog("车辆蓝牙已认证上线，已自动关闭模拟骑行模式并切换为实车遥测", category: "BLE")
                        }
                    }
                    if self.dashboardModel.brand == .ninebot,
                       let pendingKey = self.pendingAutoCastWiFiKey,
                       self.hasEverConnectedBLE,
                       self.autoConnectAndCastOnDashboardWiFi,
                       !self.isStreamingToNinebot,
                       self.userManuallyStoppedForWiFiKey != pendingKey,
                       self.stoppedByDashboardExitForWiFiKey != pendingKey,
                       self.detectedDashboardWiFi?.sessionKey == pendingKey {
                        self.evaluateDashboardWiFiAutoTrigger(reason: "车辆蓝牙已确认在线")
                    } else if self.dashboardModel.brand == .ninebot && self.isStreamingToNinebot && self.hasEverConnectedBLE && self.bleProjectionTriggerEnabled {
                        let now = ProcessInfo.processInfo.systemUptime
                        let isPoweredOff = self.vehicleBootGuard.isConfirmedPoweredOff || self.bleTelemetry.effectiveVehiclePoweredOn == false
                        let allowManualStart = self.bleTelemetry.effectiveVehiclePoweredOn != false && self.isRecentManualStreamStart(now: now)
                        if !isPoweredOff || allowManualStart {
                            let delaySec = self.isRecentManualStreamStart(now: now) ? 0 : NinebotVehicleBootGuard.defaultSettleDelaySec
                            self.bleClient.requestTFTProjectionStart(
                                mode: self.bleProjectionMode,
                                resetDashboardExit: false,
                                delaySec: delaySec
                            )
                        }
                    }
                } else if !newState.isConnected {
                    self.lastObservedDisStatusRaw = nil
                    if !self.isBLEActive {
                        // Only clear power-off memory on explicit disconnect / terminal failure;
                        // preserve across transient drops so subsequent OFF->ON auto-cast still triggers.
                        self.lastObservedVehiclePoweredOn = nil
                        self.lastObservedVehicleSN = nil
                        self.vehicleBootGuard.resetPowerMemory()
                        self.disableDemoOnceBLEConnects = false
                    }
                }
                if case .connected(let connectedSN, _) = newState {
                    if let prevSN = self.lastObservedVehicleSN, prevSN != connectedSN {
                        self.lastObservedDisStatusRaw = nil
                        self.lastObservedVehiclePoweredOn = nil
                        self.vehicleBootGuard.resetPowerMemory()
                    }
                    self.lastObservedVehicleSN = connectedSN
                }
            }
        }
        bleClient.onTelemetryUpdated = { [weak self] data in
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.bleTelemetry = data

                // 1. Primary power/lock detection via real-scooter verified DIS 0x01:0xB2 bit 1 (0x0002):
                //    0 = unlocked/powered on (e.g. 0xD801), 1 = locked/powered off (e.g. 0xD803).
                //    Falls back to VCU 0x09:0x03 != 0 only if DIS 0x01:0xB2 is unavailable.
                if let rawStatus = data.disStatusRaw {
                    let isOn = (rawStatus & 0x0002) == 0
                    if let prevRaw = self.lastObservedDisStatusRaw {
                        let prevOn = (prevRaw & 0x0002) == 0
                        self.lastObservedDisStatusRaw = rawStatus
                        if prevOn != isOn {
                            self.appendLog(
                                String(
                                    format: "车辆电源/锁车状态变化：%@ -> %@ (DIS 0xB2: 0x%04X -> 0x%04X)",
                                    prevOn ? "开机" : "关机锁车",
                                    isOn ? "开机" : "关机锁车",
                                    prevRaw, rawStatus
                                ),
                                category: "BLE"
                            )
                        }
                    } else {
                        self.lastObservedDisStatusRaw = rawStatus
                        self.appendLog(
                            String(
                                format: "已读取车辆电源/锁车状态：%@ (DIS 0xB2=0x%04X)",
                                isOn ? "开机" : "关机锁车",
                                rawStatus
                            ),
                            category: "BLE"
                        )
                    }
                    self.handleObservedVehiclePowerState(isOn: isOn, triggerReason: "车机解锁开机")
                } else if !data.disStatusSupported, let rawPower = data.mainPowerRaw {
                    let isOn = rawPower != 0
                    if let prev = self.lastObservedVehiclePoweredOn, prev != isOn {
                        self.appendLog(
                            "车辆主电源状态变化：\(prev ? "开机" : "关机") -> \(isOn ? "开机" : "关机") (VCU 0x03=\(rawPower))",
                            category: "BLE"
                        )
                    } else if self.lastObservedVehiclePoweredOn == nil {
                        self.appendLog(
                            "已读取车辆主电源状态：\(isOn ? "开机" : "关机") (VCU 0x03=\(rawPower))",
                            category: "BLE"
                        )
                    }
                    self.handleObservedVehiclePowerState(isOn: isOn, triggerReason: "车机重新开机")
                }

                // 2. Drive lightweight 2s en0 Wi-Fi monitoring even while locked/backgrounded
                //    (NWPathMonitor often misses no-internet SoftAP drop/rejoin while cellular is default route).
                let now = ProcessInfo.processInfo.systemUptime
                if self.dashboardModel.brand == .ninebot && self.hasEverConnectedBLE && self.autoConnectAndCastOnDashboardWiFi {
                    if now - self.lastPeriodicWiFiCheckUptime >= 2.0 {
                        self.lastPeriodicWiFiCheckUptime = now
                        self.evaluateDashboardWiFiAutoTrigger(reason: "Wi-Fi 状态巡检")
                    }

                    // 3. Lightweight 3s idle UDP 5013 probe after 0xFF exit for fast wake (~2.6s faster than BLE poll).
                    if !self.isStreamingToNinebot,
                       self.stoppedByDashboardExitForWiFiKey != nil,
                       let dashWiFi = self.detectedDashboardWiFi,
                       now - self.lastIdle5013ProbeUptime >= 3.0 {
                        self.lastIdle5013ProbeUptime = now
                        self.idle5013Counter &+= 1
                        self.probeIdleDashboard5013(targetIP: dashWiFi.gatewayIP, counter: self.idle5013Counter)
                    }
                }
            }
        }
        bleClient.onTFTProjectionStateChanged = { [weak self] state in
            Task { @MainActor [weak self] in
                guard let self else { return }
                let wasActive: Bool
                if case .active = self.tftProjectionState { wasActive = true } else { wasActive = false }
                self.tftProjectionState = state
                if !wasActive, case .active = state, self.isStreamingToNinebot {
                    self.streamer.notifyExternalWakeTrigger()
                }
            }
        }
        bleClient.onTFTDashboardExited = { [weak self] in
            Task { @MainActor [weak self] in
                guard let self else { return }
                if self.dashboardModel.brand == .ninebot && self.isStreamingToNinebot {
                    self.confirmedPowerOffSinceDashboardExit = (self.bleTelemetry.effectiveVehiclePoweredOn == false)
                    self.lastIdle5013Reachable = nil
                    self.lastIdle5013ProbeUptime = 0
                    self.appendLog("收到车机 0x23:0x71/0xFF 退出通知，已回空载荷 ACK 并自动停止推流（保留蓝牙遥测）", category: "BLE")
                    self.stopNinebotStreaming(sendBLEStop: false, recordManualStop: false, fromDashboardExit: true)
                }
            }
        }
        bleClient.onLog = { [weak self] msg in
            Task { @MainActor in
                self?.appendLog(msg, category: "BLE")
            }
        }
        externalControllerClient.onStateChanged = { [weak self] newState in
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.controllerState = newState
                self.syncGearPollingModeToBLEClient()
                if newState.isConnected && self.disableDemoOnceControllerConnects {
                    self.disableDemoOnceControllerConnects = false
                    if self.isDemoMode {
                        self.isDemoMode = false
                        self.appendLog("外接控制器已上线，已自动关闭模拟骑行模式并切换为实车遥测", category: "CTRL")
                    }
                } else if !newState.isActive {
                    self.disableDemoOnceControllerConnects = false
                }
            }
        }
        externalControllerClient.onTelemetryUpdated = { [weak self] data in
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.controllerTelemetry = data
                self.syncGearPollingModeToBLEClient()
            }
        }
        externalControllerClient.onConnectedDeviceUpdated = { [weak self] devName, devID in
            Task { @MainActor [weak self] in
                guard let self else { return }
                var next = self.externalControllerConfig
                var changed = false
                if !devID.isEmpty && next.preferredDeviceID != devID {
                    next.preferredDeviceID = devID
                    changed = true
                }
                if next.deviceNameHint.isEmpty && !devName.isEmpty {
                    next.deviceNameHint = devName
                    changed = true
                }
                if changed {
                    self.externalControllerConfig = next
                    self.persistExternalControllerConfig(next)
                    self.pipeline.update(controllerConfig: next)
                }
            }
        }
        externalControllerClient.onAutoParamsDetected = { [weak self] params, force in
            Task { @MainActor [weak self] in
                guard let self else { return }
                let (updated, changedFields) = self.externalControllerConfig.applyingAutoParams(
                    params,
                    forceOverwriteManual: force
                )
                if updated != self.externalControllerConfig {
                    self.externalControllerConfig = updated
                    self.persistExternalControllerConfig(updated)
                    self.pipeline.update(controllerConfig: updated)
                    self.externalControllerClient.updateConfig(updated)
                    if !changedFields.isEmpty {
                        self.appendLog("已自动读取并写入控制器参数：\(changedFields.joined(separator: " · "))", category: "CTRL")
                    }
                }
            }
        }
        externalControllerClient.onLog = { [weak self] msg in
            Task { @MainActor in
                self?.appendLog(msg, category: "CTRL")
            }
        }
        bleTransport.controllerChannel.onDiscoveredDevice = { [weak self] device in
            Task { @MainActor [weak self] in
                self?.controllerDeviceScan.receive(device)
            }
        }
        smartBMSClient.onStateChanged = { [weak self] newState in
            Task { @MainActor [weak self] in
                self?.bmsState = newState
            }
        }
        smartBMSClient.onTelemetryUpdated = { [weak self] data in
            Task { @MainActor [weak self] in
                self?.bmsTelemetry = data
            }
        }
        smartBMSClient.onConnectedDeviceUpdated = { [weak self] devName, devID in
            Task { @MainActor [weak self] in
                guard let self else { return }
                var next = self.bmsConfig
                var changed = false
                if !devID.isEmpty && next.preferredDeviceID != devID {
                    next.preferredDeviceID = devID
                    changed = true
                }
                if next.deviceNameHint.isEmpty && !devName.isEmpty {
                    next.deviceNameHint = devName
                    changed = true
                }
                if changed {
                    self.bmsConfig = next
                    self.persistBMSConfig(next)
                    self.pipeline.update(bmsConfig: next)
                }
            }
        }
        smartBMSClient.onLog = { [weak self] msg in
            Task { @MainActor in
                self?.appendLog(msg, category: "BMS")
            }
        }
        bleTransport.bmsChannel.onDiscoveredDevice = { [weak self] device in
            Task { @MainActor [weak self] in
                self?.bmsDeviceScan.receive(device)
            }
        }
        bleTransport.onXiaohaReading = { [weak self] reading in
            Task { @MainActor [weak self] in
                guard let self else { return }
                let prevPct = self.latestXiaohaReading?.percent
                let prevPrefix = self.latestXiaohaReading?.devicePrefix
                self.latestXiaohaReading = reading
                self.pipeline.update(xiaohaReading: reading)
                if prevPct != reading.percent || prevPrefix != reading.devicePrefix {
                    self.appendLog("小哈锂电广播更新：\(reading.rawName) -> \(reading.percent)% (RSSI=\(reading.rssi) dBm)", category: "BAT")
                }
            }
        }
        bleTransport.onDiscoveredDevice = { [weak self] device in
            Task { @MainActor [weak self] in
                guard let self else { return }
                if let idx = self.discoveredBLEDevices.firstIndex(where: { $0.id == device.id }) {
                    self.discoveredBLEDevices[idx] = device
                } else {
                    self.discoveredBLEDevices.append(device)
                }
                self.discoveredBLEDevices.sort { lhs, rhs in
                    let lPair = lhs.ninebotAdvertisement?.supportsLocalPairing == true
                    let rPair = rhs.ninebotAdvertisement?.supportsLocalPairing == true
                    if lPair != rPair { return lPair }
                    if lhs.looksLikeNinebotSN != rhs.looksLikeNinebotSN {
                        return lhs.looksLikeNinebotSN
                    }
                    if lhs.advertisesNUS != rhs.advertisesNUS {
                        return lhs.advertisesNUS
                    }
                    return lhs.rssi > rhs.rssi
                }
                if let xh = device.xiaohaReading {
                    if let idx = self.discoveredXiaohaReadings.firstIndex(where: { $0.devicePrefix == xh.devicePrefix }) {
                        self.discoveredXiaohaReadings[idx] = xh
                    } else {
                        self.discoveredXiaohaReadings.append(xh)
                    }
                    self.discoveredXiaohaReadings.sort { $0.rssi > $1.rssi }
                }
            }
        }
        let pipelineRef = pipeline
        streamer.onVideoDemandChanged = { [weak self] _ in
            Task { @MainActor in
                self?.syncBackgroundPowerState()
            }
        }
        streamer.onFatalStartFailure = { [weak self] failedGen, _ in
            Task { @MainActor [weak self] in
                guard let self, failedGen == self.activeStreamStartGen, self.isStreamingToNinebot else { return }
                self.stopNinebotStreaming(sendBLEStop: true, recordManualStop: false)
            }
        }
        previewServer.onStreamClientCountChanged = { [weak self] _ in
            Task { @MainActor in
                self?.syncBackgroundPowerState()
            }
        }
        previewServer.onRequestSnapshot = { [weak pipelineRef] in
            pipelineRef?.renderOnDemandJPEG()
        }
        previewServer.onRequestStatus = { [weak pipelineRef] in
            pipelineRef?.buildOnDemandStatus()
        }
        previewServer.onLog = { [weak self] msg in
            Task { @MainActor in
                self?.appendLog(msg, category: "HTTP")
            }
        }
        pipeline.onNavigationHUDChanged = { [weak self] hud in
            Task { @MainActor in
                self?.navHUDState = hud
                self?.voiceNav.consumeHUD(hud)
            }
        }
        pipeline.onNavigationArrived = { [weak self] destinationName in
            Task { @MainActor in
                self?.handleNavigationArrived(destinationName: destinationName)
            }
        }
        pipeline.onRequestReroute = { [weak self] gcj in
            Task { @MainActor in
                self?.triggerAutomaticReroute(fromGcj02: gcj)
            }
        }
        tileProcessor.onLog = { [weak self] msg in
            Task { @MainActor in
                self?.appendLog(msg, category: "NAV")
            }
        }
        previewServer.onReady = { [weak self] actualPort in
            Task { @MainActor in
                guard let self, self.httpPreviewEnabled else { return }
                self.activeHttpPort = actualPort
                self.isPreviewServerRunning = true
                self.refreshLocalIP()
            }
        }
        // Keep LAN HTTP preview strictly read-only for theme selection (theme switching is in-app only).
        previewServer.onSelectTheme = nil
        previewServer.onSetDemoMode = { [weak self] enabled in
            Task { @MainActor in
                self?.isDemoMode = enabled
                self?.appendLog("通过 HTTP 预览页切换模拟骑行：\(enabled ? "开" : "关")", category: "HTTP")
            }
        }
        previewServer.onAction = { [weak self] action in
            Task { @MainActor in
                guard let self else { return }
                if action == "zero_lean" {
                    self.zeroLeanAngle()
                } else if action == "reset_trip" {
                    self.resetTrip()
                } else if action == "toggle_demo_nav" {
                    if !self.isDemoMode {
                        self.isDemoMode = true
                    }
                    self.demoNavigationEnabled.toggle()
                } else if action == "toggle_demo_tpms" {
                    if !self.isDemoMode {
                        self.isDemoMode = true
                    }
                    self.demoTirePressureEnabled.toggle()
                } else if action == "toggle_demo_nitro" {
                    if !self.isDemoMode {
                        self.isDemoMode = true
                    }
                    switch self.demoNitroPreviewState {
                    case "auto": self.demoNitroPreviewState = "force"
                    case "force": self.demoNitroPreviewState = "off"
                    default: self.demoNitroPreviewState = "auto"
                    }
                    self.pipeline.update(demoNitroState: self.demoNitroPreviewState)
                } else if action.hasPrefix("nitro_color_") {
                    let key = String(action.dropFirst("nitro_color_".count))
                    self.nitroColorPreset = NitroColorPreset.fromRaw(key)
                }
            }
        }
        previewServer.onRequestLogs = { [weak self] in
            guard let self else { return "" }
            let stats = self.streamer.stats
            let wifi = LocalNetworkAddress.wifiIPv4() ?? "未连接"
            let allIPs = LocalNetworkAddress.allIPv4().joined(separator: ", ")
            return self.logStore.buildExportText(metadata: [
                ("应用", "NinebotDash"),
                ("本机 Wi-Fi (en0)", wifi),
                ("全部活跃 IPv4", allIPs.isEmpty ? "无" : allIPs),
                ("九号目标 IP", "\(stats.targetIP) (UDP 5012/5013)"),
                ("推流状态", "\(stats.statusText) · 帧=\(stats.framesSent) · 包=\(stats.packetsSent)")
            ])
        }
    }

    func appendLog(_ message: String, category: String = "APP") {
        let line = logStore.append(message, category: category)
        let displayLine = redactDiagnosticLogs ? DiagnosticLogSanitizer.redact(line) : line
        logs.append(displayLine)
        if logs.count > 1500 {
            logs.removeFirst(logs.count - 1500)
        }
    }

    // MARK: - Amap Cycling Navigation Controls

    var isNavigationActive: Bool {
        navHUDState.status == .navigating
            || navHUDState.status == .rerouting
            || navHUDState.status == .planning
    }

    var navigationSummaryLine: String {
        switch navHUDState.status {
        case .planning:
            return "正在规划\(navTravelMode.displayName)路线…"
        case .rerouting:
            return "已偏航 · 正在重新规划路线…"
        case .arrived:
            return "已到达目的地"
        case .navigating:
            let safeRemDist = navHUDState.remainingDistanceMeters.isFinite ? max(0.0, min(navHUDState.remainingDistanceMeters, 1e8)) : 0.0
            let safeRemDur = navHUDState.remainingDurationSeconds.isFinite ? max(0.0, min(navHUDState.remainingDurationSeconds, 1e7)) : 0.0
            let safeTurnDist = navHUDState.nextTurnDistanceMeters.isFinite ? max(0.0, min(navHUDState.nextTurnDistanceMeters, 1e8)) : 0.0
            let remDist = safeRemDist >= 1000.0
                ? String(format: "%.1f 公里", safeRemDist / 1000.0)
                : "\(max(10, Int((safeRemDist / 10.0).rounded()) * 10)) 米"
            let remMin = max(1, Int(ceil(safeRemDur / 60.0)))
            let remTime: String
            if remMin >= 60 {
                let h = remMin / 60
                let m = remMin % 60
                remTime = m == 0 ? "约 \(h) 小时" : "约 \(h) 小时 \(m) 分钟"
            } else {
                remTime = "约 \(remMin) 分钟"
            }
            let nextAction = navHUDState.maneuver.shortChineseAction
            let turnDist = safeTurnDist >= 1000.0
                ? String(format: "%.1f 公里", safeTurnDist / 1000.0)
                : "\(max(5, Int((safeTurnDist / 5.0).rounded()) * 5)) 米"
            return "剩余 \(remDist) · \(remTime) · \(turnDist)后\(nextAction)"
        default:
            return amapKeyConfigured ? "已就绪 · 点击搜索目的地开始导航" : "请先配置您自己的高德地图 Key"
        }
    }

    func clearNavigationMessages() {
        navErrorMessage = nil
        navInfoMessage = nil
    }

    func cancelNavigationSearch(clearResults: Bool) {
        navSearchRequestID &+= 1
        activeSearchTask?.cancel()
        activeSearchTask = nil
        isSearchingNavPOI = false
        if clearResults {
            navSearchResults = []
        }
    }

    private func loadStoredNavigationConfig() {
        let d = UserDefaults.standard
        if let savedMode = d.string(forKey: "nd_nav_travel_mode"),
           let mode = NavigationTravelMode(rawValue: savedMode) {
            navTravelMode = mode
            navEngine.setTravelMode(mode)
        }
        if d.object(forKey: "nd_nav_moto_avoid_highway") != nil {
            navMotorcycleAvoidHighway = d.bool(forKey: "nd_nav_moto_avoid_highway")
        }
        if d.object(forKey: "nd_nav_dark_map") != nil {
            navDarkMapBackdropEnabled = d.bool(forKey: "nd_nav_dark_map")
        }
        if d.object(forKey: "nd_nav_north_up") != nil {
            navNorthUpEnabled = d.bool(forKey: "nd_nav_north_up")
        }
        if d.object(forKey: "nd_voice_nav") != nil {
            voiceNavEnabled = d.bool(forKey: "nd_voice_nav")
        }
        if d.object(forKey: "nd_voice_volume") != nil {
            voiceVolume = max(0.3, min(1.0, d.double(forKey: "nd_voice_volume")))
        }
        if d.object(forKey: "nd_voice_rate") != nil {
            voiceSpeechRate = max(0.42, min(0.60, d.double(forKey: "nd_voice_rate")))
        }
        if let savedDensity = d.string(forKey: "nd_voice_density") {
            voiceDensity = VoiceAnnounceDensity(rawValue: savedDensity) ?? voiceDensity
        }
        if d.object(forKey: "nd_nav_simple_mode") != nil {
            navSimpleModeEnabled = d.bool(forKey: "nd_nav_simple_mode")
        }
        if let data = d.data(forKey: "nd_nav_recent_pois"),
           let decoded = try? JSONDecoder().decode([NavigationPOI].self, from: data) {
            // Strip any legacy search-time straight-line distance from recent entries
            navRecentDestinations = decoded.map {
                NavigationPOI(
                    id: $0.id,
                    name: $0.name,
                    address: $0.address,
                    district: $0.district,
                    coordinate: $0.coordinate,
                    distanceMeters: nil
                )
            }
        }
        if let key = try? credentialStore.loadAmapKey(), !key.isEmpty {
            storedAmapKey = key
            amapKeyConfigured = true
            amapKeyMasked = AmapKeyRedactor.mask(key)
        }
    }

    private func uiMessageForNavError(_ error: Error, fallback: String) -> String {
        if let amapErr = error as? AmapNavigationError, let msg = amapErr.errorDescription {
            return msg
        }
        return fallback
    }

    private func diagnosticCategoryForNavError(_ error: Error) -> String {
        if let amapErr = error as? AmapNavigationError {
            return amapErr.diagnosticCategory
        }
        return "unexpected_error"
    }

    func saveAndValidateAmapKey(_ rawKey: String, completion: ((Bool) -> Void)? = nil) {
        let cleaned = AmapWebServiceClient.normalizedKey(rawKey)
        navErrorMessage = nil
        navInfoMessage = nil
        guard AmapWebServiceClient.isPlausibleKey(cleaned) else {
            navErrorMessage = "高德地图 Key 格式无效，请确认已完整复制"
            completion?(false)
            return
        }
        amapKeyMutationID &+= 1
        let mutationID = amapKeyMutationID
        activeKeyValidationTask?.cancel()
        isValidatingAmapKey = true

        activeKeyValidationTask = Task { [weak self] in
            guard let self else { return }
            do {
                try await amapClient.validateKey(cleaned)
                guard !Task.isCancelled, self.amapKeyMutationID == mutationID else { return }
                do {
                    try credentialStore.saveAmapKey(cleaned)
                } catch {
                    guard self.amapKeyMutationID == mutationID else { return }
                    self.isValidatingAmapKey = false
                    self.navErrorMessage = "保存高德地图 Key 失败，请稍后重试"
                    self.appendLog("高德地图 Key 本机保存失败（storage_write_error）", category: "NAV")
                    completion?(false)
                    return
                }
                guard self.amapKeyMutationID == mutationID else { return }
                storedAmapKey = cleaned
                amapKeyConfigured = true
                amapKeyMasked = AmapKeyRedactor.mask(cleaned)
                pipeline.update(amapKey: cleaned)
                tileProcessor.clearCache()
                isValidatingAmapKey = false
                navInfoMessage = "高德地图 Key 验证通过并已加密保存"
                appendLog("高德地图 Key 验证通过并已加密保存", category: "NAV")
                completion?(true)
            } catch is CancellationError {
                guard self.amapKeyMutationID == mutationID else { return }
                self.isValidatingAmapKey = false
                completion?(false)
            } catch {
                guard self.amapKeyMutationID == mutationID else { return }
                isValidatingAmapKey = false
                navErrorMessage = uiMessageForNavError(error, fallback: "高德地图 Key 验证失败，请稍后重试")
                appendLog("高德地图 Key 验证失败（code=\(diagnosticCategoryForNavError(error))）", category: "NAV")
                completion?(false)
            }
        }
    }

    func clearAmapKey() {
        amapKeyMutationID &+= 1
        activeKeyValidationTask?.cancel()
        activeKeyValidationTask = nil
        isValidatingAmapKey = false
        cancelNavigationSearch(clearResults: true)
        clearNavigationCandidates()
        stopNavigation()

        do {
            try credentialStore.deleteAmapKey()
        } catch {
            navErrorMessage = "清除本机高德地图 Key 失败，请稍后重试"
            appendLog("清除高德地图 Key 失败（storage_delete_error）", category: "NAV")
            return
        }

        storedAmapKey = ""
        amapKeyConfigured = false
        amapKeyMasked = "(未配置)"
        navErrorMessage = nil
        navInfoMessage = "已清除本机保存的高德地图 Key"
        pipeline.update(amapKey: "")
        tileProcessor.clearCache()
        appendLog("已清除本机保存的高德地图 Key", category: "NAV")
    }

    func searchNavigationSuggestions(_ keywords: String) {
        let key = storedAmapKey
        guard !key.isEmpty else { return }
        let trimmed = keywords.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            cancelNavigationSearch(clearResults: true)
            return
        }
        navSearchRequestID &+= 1
        let reqID = navSearchRequestID
        activeSearchTask?.cancel()
        let near = currentRiderGcj02()
        isSearchingNavPOI = true
        navErrorMessage = nil

        activeSearchTask = Task { [weak self] in
            guard let self else { return }
            do {
                let list = try await amapClient.searchInputTips(key: key, keywords: trimmed, nearGcj02: near)
                guard !Task.isCancelled, self.navSearchRequestID == reqID, !self.storedAmapKey.isEmpty else { return }
                navSearchResults = list
                isSearchingNavPOI = false
            } catch is CancellationError {
                guard self.navSearchRequestID == reqID else { return }
                isSearchingNavPOI = false
            } catch {
                guard self.navSearchRequestID == reqID else { return }
                isSearchingNavPOI = false
                navErrorMessage = uiMessageForNavError(error, fallback: "地点联想失败，请稍后重试")
            }
        }
    }

    func searchNavigationPlaces(_ keywords: String) {
        let key = storedAmapKey
        guard !key.isEmpty else {
            navErrorMessage = "请先配置高德地图 Key"
            return
        }
        let trimmed = keywords.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            cancelNavigationSearch(clearResults: true)
            return
        }
        navSearchRequestID &+= 1
        let reqID = navSearchRequestID
        activeSearchTask?.cancel()
        let near = currentRiderGcj02()
        isSearchingNavPOI = true
        navErrorMessage = nil
        navInfoMessage = nil

        activeSearchTask = Task { [weak self] in
            guard let self else { return }
            do {
                let list = try await amapClient.searchPlaceText(key: key, keywords: trimmed, nearGcj02: near)
                guard !Task.isCancelled, self.navSearchRequestID == reqID, !self.storedAmapKey.isEmpty else { return }
                navSearchResults = list
                isSearchingNavPOI = false
                if list.isEmpty {
                    navErrorMessage = "未搜索到相关地点，请换个关键词试试"
                }
            } catch is CancellationError {
                guard self.navSearchRequestID == reqID else { return }
                isSearchingNavPOI = false
            } catch {
                guard self.navSearchRequestID == reqID else { return }
                isSearchingNavPOI = false
                navErrorMessage = uiMessageForNavError(error, fallback: "地点搜索失败，请稍后重试")
                appendLog("高德地点搜索失败（code=\(diagnosticCategoryForNavError(error))）", category: "NAV")
            }
        }
    }

    func clearNavigationCandidates() {
        navCandidateRequestID &+= 1
        activeCandidateTask?.cancel()
        activeCandidateTask = nil
        isLoadingCandidateRoutes = false
        navCandidateDestination = nil
        navCandidateRoutes = []
        navSelectedCandidateIndex = 0
    }

    func selectCandidateRoute(index: Int) {
        guard !navCandidateRoutes.isEmpty else { return }
        navSelectedCandidateIndex = max(0, min(navCandidateRoutes.count - 1, index))
    }

    /// Fetches up to 3 alternative Amap routes for user selection without disturbing any active navigation session.
    func previewNavigationRoutes(to poi: NavigationPOI) {
        let key = storedAmapKey
        guard !key.isEmpty else {
            navErrorMessage = "请先配置高德地图 Key"
            return
        }
        guard let originGcj = currentRiderGcj02() else {
            navErrorMessage = "暂未获取到当前位置，请确认已开启定位权限并等待定位成功"
            appendLog("规划可选路线失败：尚无有效 GPS 坐标", category: "NAV")
            return
        }

        cancelNavigationSearch(clearResults: false)
        activeCandidateTask?.cancel()
        navCandidateRequestID &+= 1
        let reqID = navCandidateRequestID
        let mode = navTravelMode
        let avoidHighway = navMotorcycleAvoidHighway

        navCandidateDestination = poi
        navCandidateRoutes = []
        navSelectedCandidateIndex = 0
        isLoadingCandidateRoutes = true
        navErrorMessage = nil
        navInfoMessage = nil
        navSearchResults = []

        activeCandidateTask = Task { [weak self] in
            guard let self else { return }
            do {
                let routes = try await amapClient.planRouteOptions(
                    key: key,
                    originGcj02: originGcj,
                    destinationGcj02: poi.coordinate,
                    destinationName: poi.name,
                    mode: mode,
                    avoidHighwayForMotorcycle: avoidHighway,
                    maxAlternatives: 3
                )
                guard !Task.isCancelled,
                      self.navCandidateRequestID == reqID,
                      !self.storedAmapKey.isEmpty else { return }
                navCandidateRoutes = routes
                navSelectedCandidateIndex = 0
                isLoadingCandidateRoutes = false
                appendLog("高德\(mode.displayName)备选路线已获取：\(poi.name) | 共 \(routes.count) 条方案", category: "NAV")
            } catch is CancellationError {
                guard self.navCandidateRequestID == reqID else { return }
                isLoadingCandidateRoutes = false
            } catch {
                guard self.navCandidateRequestID == reqID else { return }
                isLoadingCandidateRoutes = false
                navCandidateDestination = nil
                navCandidateRoutes = []
                navSelectedCandidateIndex = 0
                navErrorMessage = uiMessageForNavError(error, fallback: "路线规划失败，请稍后重试")
                appendLog("高德\(mode.displayName)多路线算路失败（code=\(diagnosticCategoryForNavError(error))）", category: "NAV")
            }
        }
    }

    @discardableResult
    func confirmCandidateRouteSelection(autoSwitchTheme: Bool = true) -> Bool {
        guard let poi = navCandidateDestination,
              !navCandidateRoutes.isEmpty else { return false }
        let idx = max(0, min(navCandidateRoutes.count - 1, navSelectedCandidateIndex))
        let route = navCandidateRoutes[idx]

        cancelNavigationSearch(clearResults: true)
        activeRouteTask?.cancel()
        activeRouteTask = nil
        navSessionID &+= 1
        navRouteRequestID &+= 1
        activeDestinationPOI = poi
        isPlanningNavRoute = false
        isReroutingInFlight = false
        navErrorMessage = nil

        navEngine.startRoute(route, at: ProcessInfo.processInfo.systemUptime, isReroute: false)
        voiceNav.setSessionActive(true)
        voiceNav.beginSession(
            destination: route.destinationName,
            totalMeters: route.totalDistanceMeters,
            isReroute: false
        )
        recordRecentDestination(poi)
        clearNavigationCandidates()

        if autoSwitchTheme {
            if !activeThemeDescriptor.capabilities.supportsNavigation {
                selectThemeSelection(.builtin(.navHud))
            }
            if isDemoMode {
                isDemoMode = false
            }
        }

        if route.usedLongDistanceFallback {
            navInfoMessage = "路线已就绪：\(poi.name)（超出\(route.travelMode.shortLabel)单次距离上限，已自动切换不走高速远距离路线，请注意限行标志）"
        } else {
            navInfoMessage = "路线已就绪：\(poi.name)"
        }
        appendLog(
            String(
                format: "已确认高德%@方案 %d：%@%@ | 总距=%.0fm | 耗时=%.0fs | 分段=%d",
                route.travelMode.displayName,
                idx + 1,
                poi.name,
                route.usedLongDistanceFallback ? "(远距离不走高速回退)" : "",
                route.totalDistanceMeters,
                route.totalDurationSeconds,
                route.steps.count
            ),
            category: "NAV"
        )
        return true
    }

    func startNavigation(to poi: NavigationPOI, autoSwitchTheme: Bool) {
        let key = storedAmapKey
        guard !key.isEmpty else {
            navErrorMessage = "请先配置高德地图 Key"
            return
        }
        guard let originGcj = currentRiderGcj02() else {
            navErrorMessage = "暂未获取到当前位置，请确认已开启定位权限并等待定位成功"
            appendLog("发起导航失败：尚无有效 GPS 坐标", category: "NAV")
            return
        }

        cancelNavigationSearch(clearResults: false)
        activeRouteTask?.cancel()
        navSessionID &+= 1
        navRouteRequestID &+= 1
        let sessionID = navSessionID
        let reqID = navRouteRequestID
        let mode = navTravelMode
        let avoidHighway = navMotorcycleAvoidHighway

        activeDestinationPOI = poi
        navErrorMessage = nil
        navInfoMessage = nil
        isPlanningNavRoute = true
        isReroutingInFlight = false
        navEngine.markPlanning(destinationName: poi.name, mode: mode)
        navHUDState = NavigationHUDState(status: .planning, travelMode: mode, destinationName: poi.name)
        if autoSwitchTheme {
            if !activeThemeDescriptor.capabilities.supportsNavigation {
                selectThemeSelection(.builtin(.navHud))
            }
            if isDemoMode {
                isDemoMode = false
            }
        }

        activeRouteTask = Task { [weak self] in
            guard let self else { return }
            do {
                let route = try await amapClient.planCyclingRoute(
                    key: key,
                    originGcj02: originGcj,
                    destinationGcj02: poi.coordinate,
                    destinationName: poi.name,
                    mode: mode,
                    avoidHighwayForMotorcycle: avoidHighway
                )
                guard !Task.isCancelled,
                      self.navSessionID == sessionID,
                      self.navRouteRequestID == reqID,
                      !self.storedAmapKey.isEmpty,
                      !self.isDemoMode else { return }
                navEngine.startRoute(route, at: ProcessInfo.processInfo.systemUptime, isReroute: false)
                voiceNav.setSessionActive(true)
                voiceNav.beginSession(
                    destination: route.destinationName,
                    totalMeters: route.totalDistanceMeters,
                    isReroute: false
                )
                recordRecentDestination(poi)
                isPlanningNavRoute = false
                navSearchResults = []
                if route.usedLongDistanceFallback {
                    navInfoMessage = "路线已就绪：\(poi.name)（超出\(mode.shortLabel)单次距离上限，已自动切换不走高速远距离路线，请注意限行标志）"
                } else {
                    navInfoMessage = "路线已就绪：\(poi.name)"
                }
                appendLog(
                    String(
                        format: "高德%@规划成功%@：%@ | 总距=%.0fm | 耗时=%.0fs | 分段=%d",
                        mode.displayName,
                        route.usedLongDistanceFallback ? "(远距离不走高速回退)" : "",
                        poi.name,
                        route.totalDistanceMeters,
                        route.totalDurationSeconds,
                        route.steps.count
                    ),
                    category: "NAV"
                )
            } catch is CancellationError {
                guard self.navSessionID == sessionID, self.navRouteRequestID == reqID else { return }
                self.isPlanningNavRoute = false
            } catch {
                guard self.navSessionID == sessionID, self.navRouteRequestID == reqID else { return }
                navEngine.markPlanningFailed()
                if navEngine.currentRoute == nil {
                    activeDestinationPOI = nil
                    navHUDState = NavigationHUDState(status: .error, travelMode: mode)
                }
                isPlanningNavRoute = false
                navErrorMessage = uiMessageForNavError(error, fallback: "路线规划失败，请稍后重试")
                appendLog("高德\(mode.displayName)算路失败（code=\(diagnosticCategoryForNavError(error))）", category: "NAV")
            }
        }
    }

    func stopNavigation() {
        navSessionID &+= 1
        navRouteRequestID &+= 1
        activeRouteTask?.cancel()
        activeRouteTask = nil
        activeDestinationPOI = nil
        navEngine.stopNavigation()
        voiceNav.endSession()
        voiceNav.setSessionActive(false)
        tileProcessor.clearCache()
        pipeline.resetFrameGate()
        navHUDState = NavigationHUDState(travelMode: navTravelMode)
        isPlanningNavRoute = false
        isReroutingInFlight = false
        navInfoMessage = nil
        appendLog("已结束高德骑行导航", category: "NAV")
    }

    private func handleNavigationArrived(destinationName: String) {
        let label = destinationName.isEmpty ? "目的地" : "「\(destinationName)」"
        appendLog("已到达终点\(label)，已自动停止导航", category: "NAV")
        // Do not clobber a brand-new route planning session started before this MainActor task ran.
        guard navEngine.currentStatus == .idle && navEngine.currentRoute == nil && !isPlanningNavRoute else {
            return
        }
        navSessionID &+= 1
        navRouteRequestID &+= 1
        activeRouteTask?.cancel()
        activeRouteTask = nil
        activeDestinationPOI = nil
        voiceNav.announceArrival(destination: destinationName)
        voiceNav.endSession(keepSpeaking: true)
        tileProcessor.clearCache()
        pipeline.resetFrameGate()
        navHUDState = NavigationHUDState(travelMode: navTravelMode)
        isPlanningNavRoute = false
        isReroutingInFlight = false
        navInfoMessage = "已到达\(label)，导航已自动结束"
    }

    func clearRecentNavDestinations() {
        navRecentDestinations = []
        UserDefaults.standard.removeObject(forKey: "nd_nav_recent_pois")
    }

    private func triggerAutomaticReroute(fromGcj02 originGcj: NavigationGeoPoint) {
        let key = storedAmapKey
        guard !isReroutingInFlight,
              !isPlanningNavRoute,
              !isDemoMode,
              !key.isEmpty,
              let current = navEngine.currentRoute else { return }

        navRouteRequestID &+= 1
        let sessionID = navSessionID
        let reqID = navRouteRequestID
        isReroutingInFlight = true
        appendLog("检测到偏航，自动重新规划至「\(current.destinationName)」", category: "NAV")

        let avoidHighway = navMotorcycleAvoidHighway
        activeRouteTask?.cancel()
        activeRouteTask = Task { [weak self] in
            guard let self else { return }
            do {
                let route = try await amapClient.planCyclingRoute(
                    key: key,
                    originGcj02: originGcj,
                    destinationGcj02: current.destination,
                    destinationName: current.destinationName,
                    mode: current.travelMode,
                    avoidHighwayForMotorcycle: avoidHighway
                )
                guard !Task.isCancelled,
                      self.navSessionID == sessionID,
                      self.navRouteRequestID == reqID,
                      !self.storedAmapKey.isEmpty,
                      !self.isDemoMode,
                      self.navEngine.currentRoute != nil else { return }
                navEngine.startRoute(route, at: ProcessInfo.processInfo.systemUptime, isReroute: true)
                voiceNav.setSessionActive(true)
                voiceNav.beginSession(destination: route.destinationName,
                                      totalMeters: route.totalDistanceMeters,
                                      isReroute: true)
                isReroutingInFlight = false
                appendLog(String(format: "偏航重算成功：新距离=%.0fm", route.totalDistanceMeters), category: "NAV")
            } catch is CancellationError {
                guard self.navSessionID == sessionID, self.navRouteRequestID == reqID else { return }
                self.isReroutingInFlight = false
            } catch {
                guard self.navSessionID == sessionID, self.navRouteRequestID == reqID else { return }
                if self.navEngine.currentRoute != nil {
                    navEngine.markRerouteFailed()
                }
                isReroutingInFlight = false
                appendLog("偏航重算失败（保留原路线等待恢复，code=\(diagnosticCategoryForNavError(error))）", category: "NAV")
            }
        }
    }

    private func currentRiderGcj02() -> NavigationGeoPoint? {
        guard let coord = sensorProvider.latestCoordinate else { return nil }
        return GeoCoordMath.wgs84ToGcj02(
            NavigationGeoPoint(latitude: coord.latitude, longitude: coord.longitude)
        )
    }

    private func recentDedupKey(_ poi: NavigationPOI) -> String {
        let trimmedID = poi.id.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmedID.isEmpty && !trimmedID.hasPrefix("replan_") && !trimmedID.hasPrefix("tip_") && !trimmedID.hasPrefix("poi_") {
            return "id:\(trimmedID)"
        }
        return String(format: "geo:%.4f,%.4f|%@", poi.coordinate.latitude, poi.coordinate.longitude, poi.name)
    }

    private func recordRecentDestination(_ poi: NavigationPOI) {
        let sanitized = NavigationPOI(
            id: poi.id,
            name: poi.name,
            address: poi.address,
            district: poi.district,
            coordinate: poi.coordinate,
            distanceMeters: nil
        )
        let targetKey = recentDedupKey(sanitized)
        var list = navRecentDestinations.filter { recentDedupKey($0) != targetKey }
        list.insert(sanitized, at: 0)
        if list.count > 8 {
            list = Array(list.prefix(8))
        }
        navRecentDestinations = list
        if let data = try? JSONEncoder().encode(list) {
            UserDefaults.standard.set(data, forKey: "nd_nav_recent_pois")
        }
    }

    private func isRecentManualStreamStart(now: TimeInterval) -> Bool {
        lastManualStreamStartUptime.isFinite && now >= lastManualStreamStartUptime && (now - lastManualStreamStartUptime) <= 8.0
    }

    private func cancelPendingAutoCastDelay() {
        autoCastDelayEpoch &+= 1
        autoCastDelayWorkItem?.cancel()
        autoCastDelayWorkItem = nil
        autoCastDelayTargetKey = nil
        autoCastDelayTargetUptime = -.infinity
    }

    private func scheduleDelayedAutoCast(
        forKey key: String,
        targetUptime: TimeInterval,
        delaySec: TimeInterval,
        reason: String
    ) {
        if autoCastDelayWorkItem != nil,
           autoCastDelayTargetKey == key,
           autoCastDelayTargetUptime >= targetUptime - 0.05 {
            return
        }
        autoCastDelayEpoch &+= 1
        let expectedEpoch = autoCastDelayEpoch
        autoCastDelayWorkItem?.cancel()
        autoCastDelayTargetKey = key
        autoCastDelayTargetUptime = targetUptime
        appendLog(
            String(format: "[%@] 检测到仪表启动，将在 %.1fs 后自动开启投屏（等待车机完全开机）", reason, delaySec),
            category: "NINEBOT"
        )
        let workItem = DispatchWorkItem { [weak self] in
            Task { @MainActor [weak self] in
                guard let self, self.autoCastDelayEpoch == expectedEpoch, self.autoCastDelayTargetKey == key else { return }
                self.autoCastDelayWorkItem = nil
                self.autoCastDelayTargetKey = nil
                self.autoCastDelayTargetUptime = -.infinity
                self.evaluateDashboardWiFiAutoTrigger(reason: "车机启动缓冲完成")
            }
        }
        autoCastDelayWorkItem = workItem
        DispatchQueue.main.asyncAfter(deadline: .now() + max(0.05, delaySec) + 0.02, execute: workItem)
    }

    private func handleObservedVehiclePowerState(isOn: Bool, triggerReason: String) {
        let now = ProcessInfo.processInfo.systemUptime
        let prevOn = lastObservedVehiclePoweredOn
        lastObservedVehiclePoweredOn = isOn
        vehicleBootGuard.observeVehiclePowerState(isOn: isOn, now: now)
        if !isOn {
            cancelPendingAutoCastDelay()
            if stoppedByDashboardExitForWiFiKey != nil {
                confirmedPowerOffSinceDashboardExit = true
            }
        }
        if prevOn == false && isOn {
            stoppedByDashboardExitForWiFiKey = nil
            confirmedPowerOffSinceDashboardExit = false
            lastIdle5013Reachable = nil
            autoTriggeredForWiFiKey = nil
            lastBlockedAutoTriggerLogKey = nil
            if dashboardModel.brand == .ninebot && hasEverConnectedBLE && autoConnectAndCastOnDashboardWiFi && !isStreamingToNinebot {
                evaluateDashboardWiFiAutoTrigger(reason: triggerReason)
            } else if dashboardModel.brand == .ninebot,
                      isStreamingToNinebot,
                      hasEverConnectedBLE,
                      bleProjectionTriggerEnabled,
                      bleState.isConnected {
                let delaySec = max(vehicleBootGuard.remainingDelay(now: now), NinebotVehicleBootGuard.defaultSettleDelaySec)
                appendLog(
                    String(format: "推流期间检测到车辆重新开机，将在 %.1fs 后补发 0x23:0x71 开屏指令", delaySec),
                    category: "BLE"
                )
                bleClient.requestTFTProjectionStart(
                    mode: bleProjectionMode,
                    resetDashboardExit: true,
                    delaySec: delaySec
                )
            }
        }
    }

    /// Lightweight single-shot UDP 5013 heartbeat probe while idle after 0xFF dashboard exit.
    /// Closes socket immediately after at most 300ms so port 5013 is never held.
    private func probeIdleDashboard5013(targetIP: String, counter: UInt32) {
        idle5013ProbeQueue.async { [weak self] in
            let fd = Darwin.socket(AF_INET, SOCK_DGRAM, IPPROTO_UDP)
            guard fd >= 0 else { return }
            defer { Darwin.close(fd) }

            var reuse: Int32 = 1
            _ = Darwin.setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &reuse, socklen_t(MemoryLayout<Int32>.size))
            _ = Darwin.setsockopt(fd, SOL_SOCKET, SO_REUSEPORT, &reuse, socklen_t(MemoryLayout<Int32>.size))
            var tv = timeval(tv_sec: 0, tv_usec: 300_000)
            _ = Darwin.setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))

            var localAddr = sockaddr_in()
            localAddr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
            localAddr.sin_family = sa_family_t(AF_INET)
            localAddr.sin_port = NinebotPacketizer.controlPort.bigEndian
            localAddr.sin_addr = in_addr(s_addr: INADDR_ANY)
            let bindResult = withUnsafePointer(to: &localAddr) { ptr in
                ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sa in
                    Darwin.bind(fd, sa, socklen_t(MemoryLayout<sockaddr_in>.size))
                }
            }
            if bindResult != 0 {
                localAddr.sin_port = 0
                _ = withUnsafePointer(to: &localAddr) { ptr in
                    ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sa in
                        Darwin.bind(fd, sa, socklen_t(MemoryLayout<sockaddr_in>.size))
                    }
                }
            }

            var dst = sockaddr_in()
            dst.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
            dst.sin_family = sa_family_t(AF_INET)
            dst.sin_port = NinebotPacketizer.controlPort.bigEndian
            guard Darwin.inet_pton(AF_INET, targetIP, &dst.sin_addr) == 1 else { return }

            let pkt = NinebotPacketizer.makeHeartbeat(counter: counter)
            let sentAt = ProcessInfo.processInfo.systemUptime
            let sentLen = pkt.withUnsafeBytes { rawBuf -> Int in
                guard let base = rawBuf.baseAddress else { return -1 }
                return withUnsafePointer(to: &dst) { dstPtr in
                    dstPtr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sa in
                        Darwin.sendto(fd, base, pkt.count, 0, sa, socklen_t(MemoryLayout<sockaddr_in>.size))
                    }
                }
            }
            guard sentLen == pkt.count else { return }

            var recvBuf = [UInt8](repeating: 0, count: 128)
            let recvLen = Darwin.recv(fd, &recvBuf, recvBuf.count, 0)
            let rttMs = (ProcessInfo.processInfo.systemUptime - sentAt) * 1000.0
            let reachable: Bool
            let replyDesc: String
            if recvLen > 0 {
                let data = Data(recvBuf.prefix(recvLen))
                if let echoCtr = NinebotPacketizer.parseHeartbeatReply(data) {
                    reachable = true
                    replyDesc = String(format: "ctr=%u, RTT=%.1fms", echoCtr, rttMs)
                } else {
                    reachable = false
                    replyDesc = "非心跳回包(\(recvLen)B)"
                }
            } else {
                reachable = false
                replyDesc = "无回应"
            }

            Task { @MainActor [weak self] in
                guard let self,
                      self.dashboardModel.brand == .ninebot,
                      !self.isStreamingToNinebot,
                      self.stoppedByDashboardExitForWiFiKey != nil,
                      self.hasEverConnectedBLE,
                      self.autoConnectAndCastOnDashboardWiFi else { return }
                let prev = self.lastIdle5013Reachable
                self.lastIdle5013Reachable = reachable
                if !reachable {
                    if prev == nil || prev == true {
                        self.appendLog("0xFF 退屏后 5013 探活：仪表已休眠(\(replyDesc))", category: "NINEBOT")
                    }
                    return
                }
                // `false -> true` transition: dashboard projection service rebooted and came back online!
                if prev == false {
                    self.appendLog("0xFF 退屏后 5013 探活：仪表已重新上线(\(replyDesc))", category: "NINEBOT")
                    // Guard against handlebar manual exit when DIS 0x01:0xB2 is supported:
                    // only fast-wake on 5013 recovery once power-off/lock was confirmed via DIS 0x01:0xB2.
                    let allowFastWake = (!self.bleTelemetry.disStatusSupported && self.bleTelemetry.disStatusRaw == nil) || self.confirmedPowerOffSinceDashboardExit
                    if allowFastWake {
                        self.stoppedByDashboardExitForWiFiKey = nil
                        self.confirmedPowerOffSinceDashboardExit = false
                        self.lastIdle5013Reachable = nil
                        self.autoTriggeredForWiFiKey = nil
                        self.lastBlockedAutoTriggerLogKey = nil
                        self.vehicleBootGuard.armBootSettle(now: ProcessInfo.processInfo.systemUptime)
                        self.evaluateDashboardWiFiAutoTrigger(reason: "车机 5013 重启上线")
                    }
                }
            }
        }
    }
}
#endif
