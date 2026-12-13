// Copyright (c) 2026 Fancy (zyfzsi) <https://github.com/zyfzsi/NinebotDash>
// SPDX-License-Identifier: GPL-3.0-only
// Licensed under the GNU General Public License v3.0 with additional terms under Section 7 (see NOTICE).

import Foundation

/// Transport and codec mode used by each supported TFT dashboard hardware family.
public enum NinebotTransportCodec: String, Codable, Sendable {
    /// 5-inch TFT: Annex-B H.264 Baseline over RTP/UDP 5012 (1380B payload) + 20B RTCP APP heartbeat on 5013.
    case h264UDP
    /// 4.3-inch TFT: Frame-by-frame JPEG q80 over RTP/UDP 5012 (1400B payload, SSRC) + 16B "mpv" heartbeat on 5013.
    case jpegUDP
    /// 7-inch TFT: Annex-B H.264 Baseline 3.1 RTP packets wrapped in KCP over UDP 5012 + 24B conv heartbeat on 5013.
    case h264KCP
    /// ZEEHO 6.2-inch TFT: Annex-B H.264 Baseline over PXC/MotoPlay reverse TCP (10930 announce -> 10922/10711/10710 pull).
    case h264ZeehoTCP
    /// Yadea (雅迪) TFT: frame-by-frame JPEG over UDP 8889 with a "YD"/"KJ" framed container,
    /// paired with a TCP 8888 control channel (start/heartbeat/end + panel geometry reply).
    case yadeaTCP
}

/// Supported dashboard screen profiles (aligned with `xmz28/CarWithin`).
/// Defaults to `.fiveInch` (848x480) to keep zero overhead and full backward compatibility.
public enum NinebotDashboardModel: String, CaseIterable, Codable, Identifiable, Sendable {
    case fiveInch = "5inch"
    case fourThreeInch = "4.3inch"
    case sevenInch = "7inch"
    case zeehoSixTwoInch = "zeeho6.2inch"
    case zeehoAE3FiveInch = "zeehoae3"
    /// Yadea (雅迪) 5-inch TFT: 800×480 panel driven by the Yadea TCP 8888 control / UDP 8889 JPEG protocol
    /// (reversed from the vendor YadaFlow app), so it uses its own render canvas and transport.
    case yadeaFiveInch = "yadea5inch"

    public var id: String { rawValue }

    public var brand: DashboardBrand {
        switch self {
        case .zeehoSixTwoInch, .zeehoAE3FiveInch: return .zeeho
        case .yadeaFiveInch: return .yadea
        case .fiveInch, .fourThreeInch, .sevenInch: return .ninebot
        }
    }

    /// Brand used when matching theme compatibility declarations.
    /// The Yadea 5-inch panel keeps a wide `800×480` canvas close to the Ninebot 5-inch layout, so themes
    /// that declare Ninebot support are considered compatible with it as well.
    public var themeCompatibilityBrand: DashboardBrand {
        self == .yadeaFiveInch ? .ninebot : brand
    }

    /// Whether this dashboard hardware supports the whitelisted BLE `0x23:0x06 idx=0xF7` (`setDashNaviTheme`)
    /// native projection overlay font color switch (verified on Ninebot 4.3-inch, 5-inch, and 7-inch TFT dashboards).
    public var supportsTFTNaviTheme: Bool {
        switch self {
        case .fourThreeInch, .fiveInch, .sevenInch:
            return true
        case .zeehoSixTwoInch, .zeehoAE3FiveInch, .yadeaFiveInch:
            return false
        }
    }

    public var screenSize: DashboardScreenSize {
        switch self {
        case .fiveInch: return .fiveInch
        case .fourThreeInch: return .fourThreeInch
        case .sevenInch: return .sevenInch
        case .yadeaFiveInch: return .fiveInch
        case .zeehoSixTwoInch, .zeehoAE3FiveInch: return .sixTwoInch
        }
    }

    public var displayName: String {
        switch self {
        case .fiveInch: return "九号 5 寸"
        case .fourThreeInch: return "九号 4.3 寸（实验）"
        case .sevenInch: return "九号 7 寸（实验）"
        case .zeehoSixTwoInch: return "极核 6.2 寸（实验）"
        case .zeehoAE3FiveInch: return "极核 AE3 5 寸（实验）"
        case .yadeaFiveInch: return "雅迪 5 寸（实验）"
        }
    }

    public var shortBadge: String {
        switch self {
        case .fiveInch: return "5 寸"
        case .fourThreeInch: return "4.3 寸"
        case .sevenInch: return "7 寸"
        case .zeehoSixTwoInch: return "极核 6.2\""
        case .zeehoAE3FiveInch: return "极核 AE3"
        case .yadeaFiveInch: return "雅迪 5\""
        }
    }

    public var shortActionTitle: String {
        switch self {
        case .fiveInch: return "九号 5 寸仪表"
        case .fourThreeInch: return "九号 4.3 寸仪表"
        case .sevenInch: return "九号 7 寸仪表"
        case .zeehoSixTwoInch: return "极核 6.2 寸仪表"
        case .zeehoAE3FiveInch: return "极核 AE3 5 寸仪表"
        case .yadeaFiveInch: return "雅迪 5 寸仪表"
        }
    }

    /// Clean brand + size label without experimental suffixes, used in compact Settings rows and grouped pickers.
    public var compactTitle: String {
        switch self {
        case .fiveInch: return "九号 5 寸"
        case .fourThreeInch: return "九号 4.3 寸"
        case .sevenInch: return "九号 7 寸"
        case .zeehoSixTwoInch: return "极核 6.2 寸"
        case .zeehoAE3FiveInch: return "极核 AE3 5 寸"
        case .yadeaFiveInch: return "雅迪 5 寸"
        }
    }

    /// Canonical `W×H` pixel resolution label (e.g. `848×480`, `1600×770`).
    public var resolutionText: String {
        "\(width)×\(height)"
    }

    /// Concise, scannable `<resolution> · <trait>` subtitle shown in Settings rows and grouped model pickers.
    public var pickerSubtitle: String {
        switch self {
        case .fiveInch:
            return "\(resolutionText) · 主力推荐（默认）"
        case .fourThreeInch:
            return "\(resolutionText) · 紧凑小屏（实验）"
        case .sevenInch:
            return "\(resolutionText) · 宽幅大屏（实验）"
        case .zeehoSixTwoInch:
            return "\(resolutionText) · 支持 60 FPS（实验）"
        case .zeehoAE3FiveInch:
            return "\(resolutionText) · 原生高清 60 FPS（实验）"
        case .yadeaFiveInch:
            return "\(resolutionText) · TCP 8888 / UDP 8889（实验）"
        }
    }

    /// Brand-grouped model list in canonical `DashboardBrand` order for Settings menus and dialogs.
    public struct BrandModelGroup: Identifiable, Equatable, Sendable {
        public let brand: DashboardBrand
        public let models: [NinebotDashboardModel]
        public var id: DashboardBrand { brand }

        public init(brand: DashboardBrand, models: [NinebotDashboardModel]) {
            self.brand = brand
            self.models = models
        }
    }

    public static var groupedByBrand: [BrandModelGroup] {
        DashboardBrand.allCases.compactMap { brand in
            let models = allCases.filter { $0.brand == brand }
            return models.isEmpty ? nil : BrandModelGroup(brand: brand, models: models)
        }
    }

    public var width: Int {
        switch self {
        case .fiveInch: return 848
        case .fourThreeInch: return 480
        case .sevenInch: return 1024
        case .zeehoSixTwoInch: return 1024
        case .zeehoAE3FiveInch: return 1600
        case .yadeaFiveInch: return 800
        }
    }

    public var height: Int {
        switch self {
        case .fiveInch: return 480
        case .fourThreeInch: return 272
        case .sevenInch: return 600
        case .zeehoSixTwoInch: return 480
        case .zeehoAE3FiveInch: return 770
        case .yadeaFiveInch: return 480
        }
    }

    public var codec: NinebotTransportCodec {
        switch self {
        case .fiveInch: return .h264UDP
        case .fourThreeInch: return .jpegUDP
        case .sevenInch: return .h264KCP
        case .yadeaFiveInch: return .yadeaTCP
        case .zeehoSixTwoInch, .zeehoAE3FiveInch: return .h264ZeehoTCP
        }
    }

    /// Default AP gateway IPv4 when connecting over Wi-Fi hotspot (CarWithin verified defaults).
    public var defaultIP: String {
        switch self {
        case .fiveInch: return "192.168.1.1"
        case .fourThreeInch: return "192.168.169.1"
        case .sevenInch: return "192.168.1.1"
        case .zeehoSixTwoInch: return "192.168.0.1"
        case .zeehoAE3FiveInch: return "192.168.49.1"
        case .yadeaFiveInch: return "192.168.1.1"
        }
    }

    public var maxFps: Int {
        switch self {
        case .fiveInch: return 30
        case .fourThreeInch: return 10
        case .sevenInch: return 25
        case .zeehoSixTwoInch, .zeehoAE3FiveInch: return 60
        case .yadeaFiveInch: return 30
        }
    }

    public var recommendedFps: Int {
        switch self {
        case .fiveInch: return 15
        case .fourThreeInch: return 10
        case .sevenInch: return 20
        case .zeehoSixTwoInch: return 25
        case .zeehoAE3FiveInch: return 30
        case .yadeaFiveInch: return 10
        }
    }

    /// Selectable FPS options exposed in Settings UI. ZEEHO models add 60 FPS on top of the standard 12-30 choices.
    public var availableFpsOptions: [Int] {
        switch self {
        case .zeehoSixTwoInch, .zeehoAE3FiveInch: return [12, 15, 20, 25, 30, 60]
        case .yadeaFiveInch: return [8, 10, 12, 15, 20]
        case .fiveInch, .fourThreeInch, .sevenInch: return [12, 15, 20, 25, 30]
        }
    }

    public var specSummary: String {
        switch self {
        case .fiveInch:
            return "主力推荐 · 原生清晰度（默认）"
        case .fourThreeInch:
            return "实验支持 · 原生紧凑自适应显示"
        case .sevenInch:
            return "实验支持 · 原生大屏宽幅显示"
        case .zeehoSixTwoInch:
            return "实验测试 · 极核 6.2 寸 (1024×480) · PXC/TCP 直连，支持 60 FPS"
        case .zeehoAE3FiveInch:
            return "实验测试 · 极核 AE3 5 寸 (1600×770) · PXC/TCP 原生渲染，支持 60 FPS"
        case .yadeaFiveInch:
            return "实验测试 · 雅迪 5 寸 (800×480) · TCP 8888 控制 + UDP 8889 JPEG 分片"
        }
    }

    /// Canonical screen resolution and native overlay keep-out topology for offscreen theme rendering.
    public var screenProfile: DashScreenProfile {
        switch self {
        case .fiveInch: return .fiveInch
        case .fourThreeInch: return .fourThreeInch
        case .sevenInch: return .sevenInch
        case .zeehoSixTwoInch: return .zeehoSixTwoInch
        case .zeehoAE3FiveInch: return .zeehoAE3FiveInch
        case .yadeaFiveInch: return .yadeaFiveInch
        }
    }

    /// Returns true if `ip` matches any dashboard model's built-in AP or P2P Direct default IP, so switching models
    /// can safely switch default IP (`192.168.1.1` <-> `192.168.169.1` <-> `192.168.0.1` <-> `192.168.49.1`) without clobbering custom user IPs.
    public static func isKnownDefaultIP(_ ip: String) -> Bool {
        let trimmed = ip.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty || trimmed == "192.168.49.1" || allCases.contains { $0.defaultIP == trimmed }
    }

    /// Recommended H.264 target bitrate for the given model and FPS (0 for JPEG-only 4.3-inch).
    public func recommendedBitrate(forFps fps: Int) -> Int {
        switch self {
        case .fiveInch:
            switch fps {
            case ...13: return 750_000
            case 14...17: return 900_000
            case 18...22: return 1_100_000
            case 23...27: return 1_300_000
            default: return 1_450_000
            }
        case .fourThreeInch, .yadeaFiveInch:
            return 0
        case .sevenInch:
            switch fps {
            case ...15: return 1_350_000
            case 16...20: return 1_700_000
            default: return 2_100_000
            }
        case .zeehoSixTwoInch, .zeehoAE3FiveInch:
            // Aligned with CarWithin's verified 2.5 Mbps @ 25 FPS baseline, scaling smoothly to 6 Mbps @ 60 FPS
            // (higher-res negotiated panels like AE3 1600x770 scale up automatically by pixel area in the streamer).
            switch fps {
            case ...13: return 1_500_000
            case 14...17: return 1_800_000
            case 18...22: return 2_200_000
            case 23...27: return 2_500_000
            case 28...35: return 3_000_000
            default: return 6_000_000
            }
        }
    }

    /// Computes a centered AspectFit destination rectangle inside `targetWidth x targetHeight`
    /// so `848x480` master renders never stretch circular dials on 4.3-inch or 7-inch displays.
    public static func aspectFitRect(
        sourceWidth: Int,
        sourceHeight: Int,
        targetWidth: Int,
        targetHeight: Int
    ) -> (x: Double, y: Double, width: Double, height: Double) {
        guard sourceWidth > 0, sourceHeight > 0, targetWidth > 0, targetHeight > 0 else {
            return (0, 0, Double(max(0, targetWidth)), Double(max(0, targetHeight)))
        }
        let sw = Double(sourceWidth)
        let sh = Double(sourceHeight)
        let tw = Double(targetWidth)
        let th = Double(targetHeight)
        let scale = min(tw / sw, th / sh)
        let dw = sw * scale
        let dh = sh * scale
        return ((tw - dw) * 0.5, (th - dh) * 0.5, dw, dh)
    }
}
