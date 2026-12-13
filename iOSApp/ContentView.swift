// Copyright (c) 2026 Fancy (zyfzsi) <https://github.com/zyfzsi/NinebotDash>
// SPDX-License-Identifier: GPL-3.0-only
// Licensed under the GNU General Public License v3.0 with additional terms under Section 7 (see NOTICE).
// Modified 2026-12-04 by chang797 for upstream review.

#if os(iOS)
import SwiftUI
import UIKit

#if canImport(NinebotDashCore)
import NinebotDashCore
#endif

// MARK: - Phone panel design tokens

enum DS {
    static let bg = Color(light: 0xF3F5FA, dark: 0x0B0E14)
    static let surface = Color(light: 0xFFFFFF, dark: 0x151A23)
    static let surfaceHigh = Color(light: 0xE9EDF7, dark: 0x1D2330)
    static let border = Color(light: 0xD3DAE7, dark: 0x292E37)
    static let separator = Color(light: 0xE0E5EF, dark: 0x252A32)

    private static let nightAccent: UInt32 = 0x22D3EE
    static let accent = Color(light: 0x874EFE, dark: nightAccent)
    static let accentText = Color(light: 0x713BD8, dark: nightAccent)
    static let blue = Color(light: 0x195BA3, dark: 0x60A5FA)
    static let green = Color(light: 0x116342, dark: 0x34D399)
    static let amber = Color(light: 0x814A09, dark: 0xFBBF24)
    static let red = Color(light: 0xA72E34, dark: 0xFA7777)
    static let purple = Color(light: 0x664297, dark: 0xAE98FC)

    static let textPrimary = Color(light: 0x192634, dark: 0xF1F5F9)
    static let textSecondary = Color(light: 0x435469, dark: 0xA1B0C3)
    static let textTertiary = Color(light: 0x536275, dark: 0x8B9BB0)
    static let onAccent = Color(light: 0xFFFFFF, dark: 0x04141A)

    static let cardRadius: CGFloat = 20
    static let innerRadius: CGFloat = 14
    static let smallRadius: CGFloat = 10
}

private extension Color {
    init(light: UInt32, dark: UInt32) {
        self.init(uiColor: UIColor { traits in
            let rgb = traits.userInterfaceStyle == .dark ? dark : light
            return UIColor(red: CGFloat((rgb >> 16) & 255) / 255,
                           green: CGFloat((rgb >> 8) & 255) / 255,
                           blue: CGFloat(rgb & 255) / 255,
                           alpha: 1)
        })
    }
}

private enum PanelAppearance: String, CaseIterable {
    case system, light, dark

    var title: String {
        switch self {
        case .system: return "跟随系统"
        case .light: return "浅色"
        case .dark: return "深色"
        }
    }

    var interfaceStyle: UIUserInterfaceStyle {
        switch self {
        case .system: return .unspecified
        case .light: return .light
        case .dark: return .dark
        }
    }
}

// Apply the override to the containing window so returning to System also clears it on iOS 18.
private struct PanelWindowAppearance: UIViewRepresentable {
    let style: UIUserInterfaceStyle

    final class AppearanceView: UIView {
        var style: UIUserInterfaceStyle = .unspecified { didSet { applyStyle() } }

        override func didMoveToWindow() {
            super.didMoveToWindow()
            applyStyle()
        }

        private func applyStyle() {
            guard let window, window.overrideUserInterfaceStyle != style else { return }
            window.overrideUserInterfaceStyle = style
        }
    }

    func makeUIView(context: Context) -> AppearanceView { AppearanceView() }
    func updateUIView(_ view: AppearanceView, context: Context) { view.style = style }
}

// MARK: - Home

private enum HomePrimaryTab: String, CaseIterable, Identifiable {
    case dashboard
    case themes

    var id: String { rawValue }

    var title: String {
        switch self {
        case .dashboard: return "仪表"
        case .themes: return "主题"
        }
    }

    func iconName(isSelected: Bool) -> String {
        switch self {
        case .dashboard:
            return "speedometer"
        case .themes:
            return isSelected ? "paintpalette.fill" : "paintpalette"
        }
    }
}

struct ContentView: View {
    @Environment(\.openURL) private var openURL
    @StateObject private var controller = DashboardController()
    @AppStorage("nd_panel_appearance") private var panelAppearance = PanelAppearance.system
    @State private var primaryTab: HomePrimaryTab = .dashboard
    @State private var hasVisitedThemesTab = false
    @Namespace private var primaryTabNamespace
    @State private var showSettings = false
    @State private var vehicleBluetoothPage: BLESettingsView.Page?
    @State private var showControllerSettings = false
    @State private var showBatterySettings = false
    @State private var showNavigationSheet = false
    @State private var showPhoneFullScreenDashboard = false
    @State private var showLogs = false
    @State private var confirmResetTrip = false
    @State private var copiedLogHint = false
    @State private var exportedShareItem: ShareableURL?
    @State private var homeViewportHeight: CGFloat = 0

    private func switchPrimaryTab(_ tab: HomePrimaryTab) {
        let changed = primaryTab != tab
        if tab == .themes {
            hasVisitedThemesTab = true
        }
        if changed {
            UISelectionFeedbackGenerator().selectionChanged()
        }
        withAnimation(.spring(response: 0.24, dampingFraction: 0.86)) {
            primaryTab = tab
        }
    }

    var body: some View {
        ZStack {
            VStack(spacing: 0) {
                topPrimaryTabBar

                ZStack {
                    dashboardPage
                        .opacity(primaryTab == .dashboard ? 1 : 0)
                        .allowsHitTesting(primaryTab == .dashboard)
                        .accessibilityHidden(primaryTab != .dashboard)

                    if hasVisitedThemesTab || primaryTab == .themes {
                        ThemeGalleryView(
                            controller: controller,
                            isActiveTab: primaryTab == .themes
                        )
                        .opacity(primaryTab == .themes ? 1 : 0)
                        .allowsHitTesting(primaryTab == .themes)
                        .accessibilityHidden(primaryTab != .themes)
                    }
                }
            }
            .background(DS.bg.ignoresSafeArea())
            .confirmationDialog("清零本次里程？", isPresented: $confirmResetTrip, titleVisibility: .visible) {
                Button("清零", role: .destructive) { controller.resetTrip() }
                Button("取消", role: .cancel) {}
            } message: {
                Text("将重置本次行程的里程、极速与功率峰值，此操作无法撤销。")
            }
            .sheet(isPresented: $showSettings) {
                SettingsSheet(
                    controller: controller,
                    appearance: $panelAppearance,
                    onOpenWhatsNew: { presentAfterSettings { controller.reopenWhatsNew() } },
                    onOpenWelcomeNotice: { presentAfterSettings { controller.reopenWelcomeNotice() } }
                )
            }
            .sheet(item: $vehicleBluetoothPage) { page in
                BLESettingsView(controller: controller, initialPage: page)
            }
            .sheet(isPresented: $showControllerSettings) {
                ExternalControllerSettingsView(controller: controller)
            }
            .sheet(isPresented: $showBatterySettings) {
                BatterySettingsView(controller: controller)
            }
            .sheet(isPresented: $showNavigationSheet) {
                NavigationSheetView(controller: controller)
            }
            .fullScreenCover(isPresented: $showPhoneFullScreenDashboard) {
                PhoneFullScreenDashboardView(controller: controller)
            }
            .sheet(item: $exportedShareItem) { item in
                ActivityShareSheet(items: [item.url]) {
                    exportedShareItem = nil
                }
                .ignoresSafeArea()
            }
            .tint(DS.accent)

            if controller.showWelcomeNotice {
                WelcomeNoticeOverlay {
                    controller.dismissWelcomeNotice()
                }
                .transition(.opacity)
                .zIndex(10)
            } else if controller.showWhatsNew {
                WhatsNewOverlayView(
                    release: WhatsNewCatalog.current,
                    selectedTheme: controller.selectedTheme,
                    onSelectTheme: { theme in
                        controller.selectedTheme = theme
                        controller.dismissWhatsNew()
                    },
                    onDismiss: {
                        controller.dismissWhatsNew()
                    }
                )
                .transition(.opacity)
                .zIndex(10)
            }
        }
        .background(PanelWindowAppearance(style: panelAppearance.interfaceStyle).frame(width: 0, height: 0))
        .animation(.easeInOut(duration: 0.2), value: controller.showWelcomeNotice)
        .animation(.easeInOut(duration: 0.2), value: controller.showWhatsNew)
        .onOpenURL { url in
            let ext = url.pathExtension.lowercased()
            guard ext == "zip" || ext == "ndtheme" else { return }
            do {
                let installed = try controller.importHotThemeFromLocalFileURL(url, activate: true)
                controller.pendingImportedThemeNotice = "已成功导入并切换热加载主题「\(installed.manifest.name)」v\(installed.manifest.version)"
            } catch {
                controller.pendingImportedThemeNotice = "导入主题包失败：\(error.localizedDescription)"
            }
        }
        .alert(
            "热加载主题导入",
            isPresented: Binding(
                get: { controller.pendingImportedThemeNotice != nil },
                set: { if !$0 { controller.pendingImportedThemeNotice = nil } }
            )
        ) {
            Button("知道了", role: .cancel) { controller.pendingImportedThemeNotice = nil }
        } message: {
            Text(controller.pendingImportedThemeNotice ?? "")
        }
        .onAppear {
            controller.onHomeAppear()
            #if DEBUG
            if ProcessInfo.processInfo.arguments.contains("-openThemesTab") {
                switchPrimaryTab(.themes)
            }
            if ProcessInfo.processInfo.arguments.contains("-showWhatsNew") {
                controller.reopenWhatsNew()
            }
            #endif
        }
        .onChange(of: controller.dashboardModel) { model in
            if model.brand == .zeeho {
                vehicleBluetoothPage = nil
            }
        }
    }

    private var topPrimaryTabBar: some View {
        HStack(alignment: .center, spacing: 10) {
            HStack(spacing: 4) {
                ForEach(HomePrimaryTab.allCases) { tab in
                    let isSelected = primaryTab == tab
                    Button {
                        switchPrimaryTab(tab)
                    } label: {
                        HStack(spacing: 7) {
                            Image(systemName: tab.iconName(isSelected: isSelected))
                                .font(.system(size: 15, weight: .semibold))
                            Text(tab.title)
                                .font(.system(size: 16.5, weight: isSelected ? .bold : .semibold))
                        }
                        .foregroundStyle(isSelected ? DS.accentText : DS.textSecondary)
                        .frame(maxWidth: .infinity, minHeight: 36)
                        .background {
                            if isSelected {
                                RoundedRectangle(cornerRadius: 10.5, style: .continuous)
                                    .fill(DS.surface)
                                    .overlay(
                                        RoundedRectangle(cornerRadius: 10.5, style: .continuous)
                                            .fill(DS.accent.opacity(0.10))
                                    )
                                    .overlay(
                                        RoundedRectangle(cornerRadius: 10.5, style: .continuous)
                                            .stroke(DS.accent.opacity(0.48), lineWidth: 1.2)
                                    )
                                    .shadow(color: Color.black.opacity(0.08), radius: 4, y: 1.5)
                                    .matchedGeometryEffect(id: "primaryTabPill", in: primaryTabNamespace)
                            }
                        }
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityAddTraits(isSelected ? .isSelected : [])
                }
            }
            .padding(4)
            .frame(maxWidth: .infinity, minHeight: 44)
            .background(DS.surfaceHigh)
            .clipShape(RoundedRectangle(cornerRadius: DS.innerRadius, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: DS.innerRadius, style: .continuous)
                    .stroke(DS.border, lineWidth: 1)
            )

            Button {
                showSettings = true
            } label: {
                Image(systemName: "gearshape")
                    .font(.system(size: 18, weight: .semibold))
                    .foregroundStyle(DS.textPrimary)
                    .frame(width: 44, height: 44)
                    .background(DS.surfaceHigh)
                    .clipShape(RoundedRectangle(cornerRadius: DS.innerRadius, style: .continuous))
                    .overlay(
                        RoundedRectangle(cornerRadius: DS.innerRadius, style: .continuous)
                            .stroke(DS.border, lineWidth: 1)
                    )
                    .contentShape(Rectangle())
            }
            .buttonStyle(PressableButtonStyle())
            .accessibilityLabel("设置")
        }
        .padding(.horizontal, 16)
        .padding(.top, 6)
        .padding(.bottom, 6)
        .background(DS.bg)
    }

    private var dashboardPage: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 12) {
                if controller.isUpdateAvailable && !controller.updateBannerDismissed,
                   let release = controller.latestReleaseInfo {
                    updateNotificationBanner(release: release)
                }
                if !controller.availableHotThemeUpdates.isEmpty && !controller.hotThemeUpdateBannerDismissed {
                    hotThemeUpdateBanner
                }
                heroCard
                streamAlerts

                let favDescriptors = controller.allThemeDescriptors.filter { controller.isFavorite(id: $0.id) }
                if !favDescriptors.isEmpty {
                    FavoriteThemeStrip(
                        selectedId: controller.activeThemeDescriptor.id,
                        favorites: favDescriptors,
                        onSelect: { controller.selectThemeSelection($0.selection) },
                        onOpenGallery: { switchPrimaryTab(.themes) }
                    )
                }

                liveTelemetrySection

                SectionHeader(title: "车辆与导航")
                GroupCard {
                    navigationRow
                    if controller.dashboardModel.brand != .zeeho {
                        RowDivider()
                        bleRow
                    }
                    if controller.externalControllerConfig.enabled {
                        RowDivider()
                        externalControllerRow
                    }
                    RowDivider()
                    batteryRow
                }

                SectionHeader(title: "工具")
                GroupCard {
                    SwitchRow(
                        title: "模拟骑行（驱动投屏）",
                        subtitle: controller.isDemoMode
                            ? "正在用模拟数据驱动实车投屏，上车前请关闭"
                            : "无车桌面测试投屏时开启；挑表盘可在顶部「主题」页试看",
                        icon: "gauge.with.dots.needle.67percent",
                        tint: DS.purple,
                        accent: DS.purple,
                        isOn: $controller.isDemoMode
                    )
                    if controller.isDemoMode {
                        RowDivider()
                        SwitchRow(
                            title: "模拟胎压胎温",
                            subtitle: "预览仪表优先显示的 F / R 前后轮胎压与胎温组件",
                            icon: "tirepressure",
                            tint: DS.accent,
                            accent: DS.accent,
                            isOn: $controller.demoTirePressureEnabled
                        )
                        RowDivider()
                        SwitchRow(
                            title: "氮气加速穿梭特效",
                            subtitle: "加速波段自动演示全屏紫色流光穿梭与双侧爆闪灯带",
                            icon: "bolt.horizontal.fill",
                            tint: DS.purple,
                            accent: DS.purple,
                            isOn: $controller.nitroEnabled
                        )
                    }
                    RowDivider()
                    ListRow(
                        title: "清零 App 行程统计",
                        subtitle: "重置本机行程里程、极速与功率峰值",
                        icon: "arrow.counterclockwise",
                        tint: DS.amber,
                        action: { confirmResetTrip = true }
                    )
                    RowDivider()
                    logsRows
                }

                Text("NinebotDash v\(controller.currentAppShortVersion)　开源免费，谨防倒卖")
                    .font(.caption)
                    .foregroundStyle(DS.textTertiary)
                    .frame(maxWidth: .infinity)
                    .padding(.top, 8)
                    .padding(.bottom, 4)
            }
            .padding(.horizontal, 16)
            .padding(.top, 4)
            .padding(.bottom, 12)
        }
        .scrollIndicators(.hidden)
        .background(
            GeometryReader { geo in
                Color.clear
                    .onOpenURL { url in
            let ext = url.pathExtension.lowercased()
            guard ext == "zip" || ext == "ndtheme" else { return }
            do {
                let installed = try controller.importHotThemeFromLocalFileURL(url, activate: true)
                controller.pendingImportedThemeNotice = "已成功导入并切换热加载主题「\(installed.manifest.name)」v\(installed.manifest.version)"
            } catch {
                controller.pendingImportedThemeNotice = "导入主题包失败：\(error.localizedDescription)"
            }
        }
        .alert(
            "热加载主题导入",
            isPresented: Binding(
                get: { controller.pendingImportedThemeNotice != nil },
                set: { if !$0 { controller.pendingImportedThemeNotice = nil } }
            )
        ) {
            Button("知道了", role: .cancel) { controller.pendingImportedThemeNotice = nil }
        } message: {
            Text(controller.pendingImportedThemeNotice ?? "")
        }
        .onAppear { homeViewportHeight = geo.size.height }
                    .onChange(of: geo.size.height) { homeViewportHeight = $0 }
            }
        )
        .background(DS.bg.ignoresSafeArea())
        .safeAreaInset(edge: .bottom, spacing: 0) {
            streamActionBar
        }
    }

    private func presentAfterSettings(_ action: @escaping () -> Void) {
        showSettings = false
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.25, execute: action)
    }

    // MARK: Update banner

    private func updateNotificationBanner(release: AppReleaseInfo) -> some View {
        HStack(spacing: 12) {
            IconTile(systemName: "arrow.down.circle.fill", tint: DS.accentText)
            VStack(alignment: .leading, spacing: 2) {
                Text("发现新版本 \(release.tagName)")
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(DS.textPrimary)
                Text("当前 v\(controller.currentAppShortVersion)")
                    .font(.caption)
                    .foregroundStyle(DS.textSecondary)
            }
            Spacer(minLength: 4)
            PillButton(title: "更新") {
                if let url = URL(string: AppUpdateChecker.sanitizedReleaseURL(release.releaseURL)) {
                    openURL(url)
                }
            }
            Button {
                controller.dismissUpdateBanner()
            } label: {
                Image(systemName: "xmark")
                    .font(.caption.weight(.bold))
                    .foregroundStyle(DS.textTertiary)
                    .frame(width: 28, height: 28)
            }
            .accessibilityLabel("关闭更新提示")
        }
        .padding(.leading, 14)
        .padding(.trailing, 8)
        .padding(.vertical, 12)
        .background(DS.surface)
        .clipShape(RoundedRectangle(cornerRadius: DS.cardRadius, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: DS.cardRadius, style: .continuous)
                .stroke(DS.accent.opacity(0.35), lineWidth: 1)
        )
    }

    private var hotThemeUpdateBanner: some View {
        let count = controller.availableHotThemeUpdates.count
        return HStack(spacing: 12) {
            IconTile(systemName: "sparkles.rectangle.stack", tint: DS.purple)
            VStack(alignment: .leading, spacing: 2) {
                Text("发现 \(count) 个主题有更新")
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(DS.textPrimary)
                Text(controller.hotThemeUpdateSummaryText)
                    .font(.caption)
                    .foregroundStyle(DS.textSecondary)
                    .lineLimit(1)
            }
            .contentShape(Rectangle())
            .onTapGesture {
                switchPrimaryTab(.themes)
            }
            Spacer(minLength: 4)
            PillButton(title: controller.isUpdatingHotThemes ? "更新中…" : "一键更新") {
                guard !controller.isUpdatingHotThemes else { return }
                Task {
                    await controller.updateAllHotThemes()
                }
            }
            .disabled(controller.isUpdatingHotThemes)
            Button {
                controller.dismissHotThemeUpdateBanner()
            } label: {
                Image(systemName: "xmark")
                    .font(.caption.weight(.bold))
                    .foregroundStyle(DS.textTertiary)
                    .frame(width: 28, height: 28)
            }
            .accessibilityLabel("关闭主题更新提示")
        }
        .padding(.leading, 14)
        .padding(.trailing, 8)
        .padding(.vertical, 12)
        .background(DS.surface)
        .clipShape(RoundedRectangle(cornerRadius: DS.cardRadius, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: DS.cardRadius, style: .continuous)
                .stroke(DS.purple.opacity(0.42), lineWidth: 1)
        )
    }

    // MARK: Hero

    private var streamStatusColor: Color {
        if controller.isStreamingToNinebot {
            if controller.streamStats.unsupportedDashboardDetected { return DS.red }
            if controller.streamStats.portConflictDetected { return DS.amber }
            return controller.streamStats.isConnected ? DS.green : DS.amber
        }
        return DS.textTertiary
    }

    private var streamStatusTitle: String {
        controller.isStreamingToNinebot ? controller.streamStats.statusText : "未投屏"
    }

    private var streamStatusDetail: String {
        if controller.isStreamingToNinebot {
            let liveTarget = controller.streamStats.targetIP.isEmpty ? controller.targetIP : controller.streamStats.targetIP
            return "目标仪表：\(liveTarget)"
        }
        if controller.dashboardModel.brand == .zeeho {
            return "连上极核仪表 Wi-Fi 并开启仪表投屏后，直接点击下方按钮即可（支持自动查找 IP）"
        }
        if controller.hasEverConnectedBLE, let detected = controller.detectedDashboardWiFi {
            return "已检测到仪表 Wi-Fi（\(detected.gatewayIP)）"
                + (controller.hasValidBLECredentials ? "，开始投屏时同步连接蓝牙" : "")
        }
        if controller.hasValidBLECredentials && !isBLEKeyInvalid {
            return "已配置蓝牙凭证，开始投屏时会自动连接车辆"
        }
        return "先完成首页「九号车辆蓝牙」配对，点下方按钮即可自动开屏；若连不上请检查是否已连仪表 Wi-Fi"
    }

    private var previewAspectRatio: CGFloat {
        CGFloat(controller.dashboardModel.width) / CGFloat(max(1, controller.dashboardModel.height))
    }

    private var heroCard: some View {
        VStack(alignment: .leading, spacing: 0) {
            ZStack {
                LiveDashboardPreviewCanvas(store: controller.previewStore, aspectRatio: previewAspectRatio)
                    .aspectRatio(previewAspectRatio, contentMode: .fit)
                    .contentShape(Rectangle())
                    .onTapGesture {
                        showPhoneFullScreenDashboard = true
                    }
                VStack {
                    HStack(spacing: 6) {
                        if controller.isStreamingToNinebot {
                            OverlayBadge(text: "投屏中", dotColor: streamStatusColor)
                        }
                        OverlayBadge(text: controller.dashboardModel.shortBadge)
                        Spacer()
                        OverlayBadge(text: sourceBadgeTitle, dotColor: sourceBadgeColor)
                    }
                    Spacer()
                    HStack {
                        Spacer()
                        Button {
                            showPhoneFullScreenDashboard = true
                        } label: {
                            HStack(spacing: 4) {
                                Image(systemName: "arrow.up.left.and.arrow.down.right")
                                    .font(.system(size: 10, weight: .bold))
                                Text("全屏仪表")
                                    .font(.system(size: 11, weight: .semibold))
                            }
                            .foregroundStyle(.white.opacity(0.95))
                            .padding(.horizontal, 9)
                            .padding(.vertical, 5)
                            .background(.black.opacity(0.62), in: Capsule())
                            .overlay(
                                Capsule().stroke(.white.opacity(0.20), lineWidth: 0.8)
                            )
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel("进入手机全屏仪表")
                    }
                }
                .padding(8)
            }
            .environment(\.colorScheme, .dark) // The preview badges sit on a dark scrim over the instrument image.
            // Cap the preview height on wide / short windows so the theme strip below stays
            // visible on the same screen (Issue #20).
            .frame(maxWidth: homeViewportHeight > 0 ? max(200, homeViewportHeight * 0.36 * previewAspectRatio) : .infinity)
            .frame(maxWidth: .infinity)

            HStack(spacing: 10) {
                StatusDot(color: streamStatusColor, size: 9)
                VStack(alignment: .leading, spacing: 2) {
                    Text(streamStatusTitle)
                        .font(.headline)
                        .foregroundStyle(DS.textPrimary)
                        .lineLimit(1)
                    Text(streamStatusDetail)
                        .font(.footnote)
                        .foregroundStyle(DS.textSecondary)
                        .lineLimit(2)
                        .fixedSize(horizontal: false, vertical: true)
                }
                Spacer(minLength: 4)
                Button {
                    switchPrimaryTab(.themes)
                } label: {
                    HStack(spacing: 4) {
                        Text(controller.activeThemeDescriptor.displayName)
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(DS.accentText)
                            .lineLimit(1)
                        Image(systemName: "chevron.right")
                            .font(.system(size: 9, weight: .bold))
                            .foregroundStyle(DS.textTertiary)
                    }
                    .padding(.horizontal, 9)
                    .padding(.vertical, 5)
                    .background(DS.surfaceHigh)
                    .clipShape(Capsule())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("当前主题：\(controller.activeThemeDescriptor.displayName)，点击前往主题页")
            }
            .padding(.horizontal, 6)
            .padding(.top, 12)
            .padding(.bottom, 4)

            if controller.isStreamingToNinebot {
                streamStatsPills
                    .padding(.horizontal, 6)
                    .padding(.top, 6)
                    .padding(.bottom, 4)
            }
        }
        .padding(10)
        .background(DS.surface)
        .clipShape(RoundedRectangle(cornerRadius: DS.cardRadius, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: DS.cardRadius, style: .continuous)
                .stroke(DS.border, lineWidth: 1)
        )
    }

    private var streamStatsPills: some View {
        let s = controller.streamStats
        return ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 6) {
                PillLabel(text: String(format: "%.1f FPS", s.currentFps), color: DS.textSecondary, monospaced: true)
                PillLabel(text: String(format: "%.0f kbps", s.currentKbps), color: DS.textSecondary, monospaced: true)
                if s.currentRttMs > 0 {
                    PillLabel(text: String(format: "延迟 %.0f ms", s.currentRttMs), color: DS.textSecondary, monospaced: true)
                }
                PillLabel(text: "已发 \(s.framesSent) 帧", color: DS.textSecondary, monospaced: true)
                if s.congestionLevel > 0 {
                    PillLabel(text: "降档排空中", color: DS.amber)
                }
                if s.socketRecoveryCount > 0 {
                    PillLabel(text: "自愈 \(s.socketRecoveryCount) 次", color: DS.amber)
                }
            }
        }
    }

    @ViewBuilder
    private var streamAlerts: some View {
        if controller.isStreamingToNinebot && controller.streamStats.unsupportedDashboardDetected {
            let suggested = controller.streamStats.suggestedDashboardModel
            AlertCard(
                icon: "xmark.octagon.fill",
                color: DS.red,
                title: "仪表尺寸不匹配",
                message: controller.streamStats.unsupportedDashboardMessage ?? "检测到仪表尺寸设置不匹配，请在设置中切换对应尺寸。",
                actionTitle: suggested.map { "切换为\($0.shortActionTitle)并重连" },
                actionIcon: "arrow.left.arrow.right",
                action: suggested.map { model in { controller.switchDashboardModel(model) } }
            )
        }
        if controller.isStreamingToNinebot && controller.streamStats.portConflictDetected {
            let isZeeho = controller.dashboardModel.brand == .zeeho
            AlertCard(
                icon: "exclamationmark.triangle.fill",
                color: DS.amber,
                title: isZeeho ? "官方极核 App 仍在占用投屏端口" : "「九号出行」仍在占用投屏通道",
                message: isZeeho
                    ? (controller.streamStats.portConflictMessage ?? "请在后台彻底划掉官方极核 App 后点击下方按钮重新连接。")
                    : "仪表可能黑屏、卡顿或断联。\n推荐：后台上划彻底关闭「九号出行」，再点下方按钮重新接管；如尚未配对车辆蓝牙，建议在首页完成一键配对以自动开启仪表画面。",
                actionTitle: isZeeho ? "立即重试连接" : "重新接管投屏",
                actionIcon: "arrow.triangle.2.circlepath",
                action: { controller.retryExclusivePortRebind() }
            )
        }
    }

    // MARK: Live telemetry

    @ViewBuilder
    private var liveTelemetrySection: some View {
        let bleOn = controller.bleState.isConnected
        let ctrlOn = controller.controllerState.isConnected
        if bleOn || ctrlOn {
            SectionHeader(title: "实时数据") {
                PillLabel(
                    text: bleOn ? "车辆蓝牙" : controller.externalControllerConfig.kind.shortBadge,
                    color: DS.accentText
                )
            }
            if bleOn {
                let d = controller.bleTelemetry
                let power = Self.splitPower(d.powerWatts)
                let battery = batteryMetric
                let rangeVal = d.preferredRangeKm(mode: controller.vehicleProfile.rangeMode)
                HStack(spacing: 8) {
                    MetricTile(label: "车速", value: d.speedKmh.map { String(format: "%.1f", $0) } ?? "--", unit: "km/h", accent: DS.accentText)
                    MetricTile(label: "功率", value: power.value, unit: power.unit)
                    MetricTile(label: controller.resolvedBattery.isEstimated ? "电量(估)" : "电量", value: battery.value, unit: battery.unit, accent: DS.green)
                    MetricTile(label: "续航", value: rangeVal.map { String(format: "%.1f", $0) } ?? "--", unit: "km")
                }
                if d.tirePressure.hasSamples || d.tripDistanceKm != nil || d.tripDurationSec != nil {
                    HStack(spacing: 8) {
                        if d.tirePressure.hasSamples {
                            let fp = d.tirePressure.frontPressureBar.map { String(format: "%.1f", $0) } ?? "--"
                            let ft = d.tirePressure.frontTemperatureC.map { String(format: "%.0f℃", $0) } ?? ""
                            let rp = d.tirePressure.rearPressureBar.map { String(format: "%.1f", $0) } ?? "--"
                            let rt = d.tirePressure.rearTemperatureC.map { String(format: "%.0f℃", $0) } ?? ""
                            MetricTile(label: "前轮胎压", value: fp, unit: ft, accent: DS.accentText)
                            MetricTile(label: "后轮胎压", value: rp, unit: rt, accent: DS.accentText)
                        }
                        if let gDist = d.tripDistanceKm {
                            MetricTile(label: "原车里程", value: String(format: "%.1f", gDist), unit: "km", accent: DS.green)
                        }
                        if let gDur = d.tripDurationSec {
                            let sec = max(0, Int(gDur))
                            let durStr = sec >= 3600
                                ? String(format: "%d:%02d:%02d", sec / 3600, (sec % 3600) / 60, sec % 60)
                                : String(format: "%02d:%02d", sec / 60, sec % 60)
                            MetricTile(label: "运行时长", value: durStr, unit: "")
                        }
                    }
                }
                if controller.hasEverConnectedBLE && controller.bleProjectionTriggerEnabled {
                    Text("自动开屏：\(controller.tftProjectionState.statusText)")
                        .font(.caption)
                        .foregroundStyle(controller.tftProjectionState.isActiveOrStarting ? DS.green : DS.textSecondary)
                        .padding(.leading, 4)
                }
            } else {
                let t = controller.controllerTelemetry
                let power = Self.splitPower(t.powerWatts)
                HStack(spacing: 8) {
                    MetricTile(label: "车速", value: t.speedKmh.map { String(format: "%.1f", $0) } ?? "--", unit: "km/h", accent: DS.accentText)
                    MetricTile(label: "功率", value: power.value, unit: power.unit)
                    MetricTile(label: "电压", value: t.packVoltageVolts.map { String(format: "%.1f", $0) } ?? "--", unit: "V", accent: DS.green)
                }
            }
        }
    }

    private var batteryMetric: (value: String, unit: String) {
        let b = controller.resolvedBattery
        if let pct = b.percent { return ("\(b.isEstimated ? "~" : "")\(pct)", "%") }
        if let v = b.voltageVolts { return (String(format: "%.1f", v), "V") }
        return ("--", "%")
    }

    private static func splitPower(_ watts: Double?) -> (value: String, unit: String) {
        guard let watts, watts.isFinite else { return ("--", "W") }
        let rounded = watts.rounded()
        if abs(rounded) >= 1000 { return (String(format: "%.1f", rounded / 1000), "kW") }
        return (String(format: "%.0f", rounded), "W")
    }

    // MARK: Vehicle & navigation rows

    private var navTint: Color {
        switch controller.navHUDState.status {
        case .navigating: return DS.accentText
        case .rerouting, .planning: return DS.amber
        case .arrived: return DS.green
        case .error: return DS.red
        case .idle: return controller.amapKeyConfigured ? DS.accentText : DS.textTertiary
        }
    }

    private var navigationRow: some View {
        let active = controller.isNavigationActive
        let subtitle: String = active
            ? "前往 \(controller.navHUDState.destinationName)"
            : (controller.amapKeyConfigured ? "已就绪，搜索目的地即可开始" : "需先填写你自己的高德 Key")
        let buttonTitle = active ? "换地点" : (controller.amapKeyConfigured ? "去哪儿" : "去配置")
        return VStack(alignment: .leading, spacing: 0) {
            ListRow(
                title: "高德骑行导航",
                subtitle: subtitle,
                subtitleColor: active ? DS.textPrimary : DS.textSecondary,
                subtitleLineLimit: 1,
                icon: "location.north.line.fill",
                tint: navTint,
                badge: controller.navTravelMode.shortLabel,
                action: { showNavigationSheet = true }
            ) {
                PillButton(title: buttonTitle, filled: !active) { showNavigationSheet = true }
            }
            if active {
                VStack(alignment: .leading, spacing: 10) {
                    Text(controller.navigationSummaryLine)
                        .font(.footnote.weight(.medium).monospacedDigit())
                        .foregroundStyle(navTint)
                    HStack(spacing: 8) {
                        if !controller.activeThemeDescriptor.capabilities.supportsNavigation {
                            SecondaryButton(title: "切到导航仪表", color: DS.accentText) {
                                controller.selectThemeSelection(.builtin(.navHud))
                            }
                        }
                        SecondaryButton(title: "结束导航", color: DS.red) {
                            controller.stopNavigation()
                        }
                    }
                }
                .padding(.leading, 64)
                .padding(.trailing, 16)
                .padding(.bottom, 14)
                .transition(.opacity.combined(with: .move(edge: .top)))
            }
        }
        .animation(.easeInOut(duration: 0.2), value: active)
    }

    private var isBLEKeyInvalid: Bool {
        if case .keyInvalid = controller.bleState { return true }
        return false
    }

    private var bleTint: Color {
        switch controller.bleState {
        case .connected: return DS.green
        case .connecting, .authenticating, .reconnecting: return DS.amber
        case .keyInvalid, .error: return DS.red
        case .disconnected: return DS.blue
        }
    }

    private var bleSubtitleColor: Color {
        switch controller.bleState {
        case .keyInvalid, .error: return DS.red
        case .connected: return DS.green
        default: return DS.textSecondary
        }
    }

    private var bleRow: some View {
        let needsSetup = !controller.hasValidBLECredentials && !controller.isBLEActive
        return ListRow(
            title: "九号车辆蓝牙",
            subtitle: needsSetup ? "与车辆配对后，iPhone 会自动保存蓝牙凭证" : controller.bleState.statusText,
            subtitleColor: bleSubtitleColor,
            icon: "antenna.radiowaves.left.and.right",
            tint: bleTint,
            action: { vehicleBluetoothPage = needsSetup ? .pairing : .settings }
        ) {
            if needsSetup {
                PillButton(title: "配对") { vehicleBluetoothPage = .pairing }
            } else if controller.isBLEActive {
                PillButton(title: "断开", color: DS.red, filled: false) { controller.toggleBLEConnection() }
            } else {
                PillButton(title: "连接") { controller.toggleBLEConnection() }
            }
        }
    }

    private var externalControllerRow: some View {
        let cfg = controller.externalControllerConfig
        let tint: Color = {
            switch controller.controllerState {
            case .connected: return DS.green
            case .scanning, .connecting, .reconnecting: return DS.amber
            case .error: return DS.red
            case .disconnected: return DS.purple
            }
        }()
        let subtitleColor: Color = {
            switch controller.controllerState {
            case .connected: return DS.green
            case .error: return DS.red
            default: return DS.textSecondary
            }
        }()
        let subtitle: String = {
            if controller.controllerState.isConnected { return controller.controllerState.statusText }
            if !cfg.isDeviceConfigured { return "尚未选择控制器，点此扫描" }
            if let summary = cfg.lastAutoSyncedSummary, !summary.isEmpty { return "已同步：\(summary)" }
            return controller.controllerState.statusText
        }()
        return ListRow(
            title: "外接控制器",
            subtitle: subtitle,
            subtitleColor: subtitleColor,
            icon: "cpu",
            tint: tint,
            badge: cfg.kind.displayName,
            badgeColor: DS.purple,
            action: { showControllerSettings = true }
        ) {
            if !cfg.isDeviceConfigured && !controller.isControllerActive {
                PillButton(title: "配置", filled: false) { showControllerSettings = true }
            } else if controller.isControllerActive {
                PillButton(title: "断开", color: DS.red, filled: false) { controller.toggleExternalControllerConnection() }
            } else {
                PillButton(title: "连接") { controller.toggleExternalControllerConnection() }
            }
        }
    }

    private var batteryRow: some View {
        let b = controller.resolvedBattery
        let info: (String, Color) = {
            if controller.bmsConfig.enabled {
                if b.sourceKind == .smartBMS { return ("蓝牙 BMS/计量：\(b.summaryText)", DS.green) }
                return ("蓝牙 BMS/计量：\(controller.bmsState.statusText)", controller.bmsState.isConnected ? DS.green : DS.amber)
            }
            if controller.batterySettings.xiaohaEnabled {
                if b.sourceKind == .xiaohaBLE { return ("小哈锂电：\(b.summaryText)", DS.green) }
                return ("小哈锂电：等待电量广播…", DS.amber)
            }
            if controller.bleState.isConnected {
                if b.sourceKind == .none { return ("已连车辆蓝牙，等待电量/电压回传…", DS.amber) }
                return (b.summaryText, DS.green)
            }
            if b.sourceKind == .none {
                let emptyHint = controller.dashboardModel.brand == .zeeho
                    ? "未接入（可连蓝牙 BMS/计量模块或小哈锂电）"
                    : "未接入（可连车辆蓝牙、BMS/计量模块或小哈锂电）"
                return (emptyHint, DS.textSecondary)
            }
            return (b.summaryText, DS.textSecondary)
        }()
        return ListRow(
            title: "电量与电压",
            subtitle: info.0,
            subtitleColor: info.1,
            icon: "battery.75percent",
            tint: DS.green,
            badge: b.isEstimated ? "估算" : nil,
            badgeColor: DS.amber,
            action: { showBatterySettings = true }
        )
    }

    // MARK: Tools

    @ViewBuilder
    private var logsRows: some View {
        ListRow(
            title: "诊断日志",
            subtitle: "\(controller.logs.count) 条记录，\(controller.redactDiagnosticLogs ? "已默认脱敏，可直接导出提交" : "已关闭脱敏，请勿公开分享")",
            icon: "doc.text.magnifyingglass",
            tint: DS.textSecondary,
            showChevron: false,
            action: { withAnimation(.easeInOut(duration: 0.2)) { showLogs.toggle() } }
        ) {
            Image(systemName: "chevron.down")
                .font(.footnote.weight(.semibold))
                .foregroundStyle(DS.textTertiary)
                .rotationEffect(.degrees(showLogs ? 180 : 0))
        }
        if showLogs {
            VStack(spacing: 10) {
                HStack(spacing: 10) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("隐私脱敏（默认开启）")
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(DS.textPrimary)
                        Text(controller.redactDiagnosticLogs ? "自动隐藏 SN / MAC / 目的地 / IP，方便直接提交反馈" : "已关闭脱敏，请勿直接公开分享或提交")
                            .font(.caption2)
                            .foregroundStyle(controller.redactDiagnosticLogs ? DS.textSecondary : DS.amber)
                    }
                    Spacer(minLength: 8)
                    Toggle("", isOn: $controller.redactDiagnosticLogs)
                        .labelsHidden()
                        .tint(DS.accent)
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 8)
                .background(DS.bg)
                .clipShape(RoundedRectangle(cornerRadius: DS.smallRadius, style: .continuous))
                HStack(spacing: 8) {
                    Button {
                        guard exportedShareItem == nil,
                              let url = controller.exportDiagnosticFileURL() else { return }
                        exportedShareItem = ShareableURL(url: url)
                    } label: {
                        Label("导出", systemImage: "square.and.arrow.up")
                            .font(.subheadline.weight(.semibold))
                            .frame(maxWidth: .infinity, minHeight: 40)
                            .background(DS.accent)
                            .foregroundStyle(DS.onAccent)
                            .clipShape(RoundedRectangle(cornerRadius: DS.smallRadius, style: .continuous))
                    }
                    SecondaryButton(title: copiedLogHint ? "已复制" : "复制", icon: "doc.on.doc", color: DS.textPrimary) {
                        UIPasteboard.general.string = controller.exportDiagnosticText()
                        copiedLogHint = true
                        DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { copiedLogHint = false }
                    }
                    SecondaryButton(title: "清空", icon: "trash", color: DS.red) {
                        controller.clearLogs()
                    }
                }
                ScrollViewReader { proxy in
                    ScrollView {
                        LazyVStack(alignment: .leading, spacing: 4) {
                            if controller.logs.isEmpty {
                                Text("暂无诊断日志")
                                    .font(.caption2.monospaced())
                                    .foregroundStyle(DS.textSecondary)
                            }
                            ForEach(Array(controller.logs.enumerated()), id: \.offset) { idx, line in
                                Text(line)
                                    .font(.caption2.monospaced())
                                    .foregroundStyle(DS.textPrimary)
                                    .textSelection(.enabled)
                                    .frame(maxWidth: .infinity, alignment: .leading)
                                    .id(idx)
                            }
                        }
                    }
                    .frame(height: 200)
                    .padding(10)
                    .background(DS.bg)
                    .clipShape(RoundedRectangle(cornerRadius: DS.smallRadius, style: .continuous))
                    .onOpenURL { url in
            let ext = url.pathExtension.lowercased()
            guard ext == "zip" || ext == "ndtheme" else { return }
            do {
                let installed = try controller.importHotThemeFromLocalFileURL(url, activate: true)
                controller.pendingImportedThemeNotice = "已成功导入并切换热加载主题「\(installed.manifest.name)」v\(installed.manifest.version)"
            } catch {
                controller.pendingImportedThemeNotice = "导入主题包失败：\(error.localizedDescription)"
            }
        }
        .alert(
            "热加载主题导入",
            isPresented: Binding(
                get: { controller.pendingImportedThemeNotice != nil },
                set: { if !$0 { controller.pendingImportedThemeNotice = nil } }
            )
        ) {
            Button("知道了", role: .cancel) { controller.pendingImportedThemeNotice = nil }
        } message: {
            Text(controller.pendingImportedThemeNotice ?? "")
        }
        .onAppear {
                        if controller.logs.count > 0 { proxy.scrollTo(controller.logs.count - 1, anchor: .bottom) }
                    }
                    .onChange(of: controller.logs.count) { count in
                        if count > 0 {
                            withAnimation(.easeOut(duration: 0.15)) {
                                proxy.scrollTo(count - 1, anchor: .bottom)
                            }
                        }
                    }
                }
            }
            .padding(.horizontal, 16)
            .padding(.bottom, 16)
            .transition(.opacity)
        }
    }

    // MARK: Bottom primary action (thumb zone)

    private var streamActionBar: some View {
        let streaming = controller.isStreamingToNinebot
        return Button {
            controller.toggleNinebotStreaming()
        } label: {
            HStack(spacing: 8) {
                Image(systemName: streaming ? "stop.fill" : "play.fill")
                    .font(.body.weight(.bold))
                Text(streaming ? "停止投屏" : "开始投屏到\(controller.dashboardModel.shortActionTitle)")
                    .font(.headline)
            }
            .frame(maxWidth: .infinity, minHeight: 56)
            .background(streaming ? DS.red : DS.accent)
            .foregroundStyle(DS.onAccent)
            .clipShape(RoundedRectangle(cornerRadius: 18, style: .continuous))
            .shadow(color: (streaming ? DS.red : DS.accent).opacity(0.25), radius: 16, y: 6)
        }
        .buttonStyle(PressableButtonStyle())
        .animation(.easeInOut(duration: 0.2), value: streaming)
        .padding(.horizontal, 16)
        .padding(.top, 14)
        .padding(.bottom, 8)
        .background(
            LinearGradient(
                stops: [
                    .init(color: DS.bg.opacity(0), location: 0),
                    .init(color: DS.bg, location: 0.3),
                    .init(color: DS.bg, location: 1)
                ],
                startPoint: .top,
                endPoint: .bottom
            )
            .ignoresSafeArea(edges: .bottom)
        )
    }

    // MARK: Source badge

    private var sourceBadgeTitle: String {
        if controller.isDemoMode { return "模拟骑行" }
        if controller.activeTelemetrySource == .externalController && controller.controllerState.isConnected {
            return controller.externalControllerConfig.kind.shortBadge
        }
        if controller.activeTelemetrySource == .vehicleBLE && controller.bleState.isConnected {
            return "车辆蓝牙"
        }
        return "手机定位"
    }

    private var sourceBadgeColor: Color {
        if controller.isDemoMode { return DS.purple }
        if controller.activeTelemetrySource == .externalController && controller.controllerState.isConnected {
            return DS.accent
        }
        if controller.activeTelemetrySource == .vehicleBLE && controller.bleState.isConnected {
            return DS.accent
        }
        return DS.green
    }
}

// MARK: - Reusable components

private struct SectionHeader<Trailing: View>: View {
    let title: String
    let trailing: Trailing

    init(title: String, @ViewBuilder trailing: () -> Trailing) {
        self.title = title
        self.trailing = trailing()
    }

    var body: some View {
        HStack {
            Text(title)
                .font(.footnote.weight(.semibold))
                .foregroundStyle(DS.textSecondary)
                .tracking(0.5)
            Spacer()
            trailing
        }
        .padding(.horizontal, 4)
        .padding(.top, 10)
        .padding(.bottom, 2)
    }
}

extension SectionHeader where Trailing == EmptyView {
    init(title: String) {
        self.init(title: title) { EmptyView() }
    }
}

private struct GroupCard<Content: View>: View {
    @ViewBuilder let content: Content

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            content
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(DS.surface)
        .clipShape(RoundedRectangle(cornerRadius: DS.cardRadius, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: DS.cardRadius, style: .continuous)
                .stroke(DS.border, lineWidth: 1)
        )
    }
}

private struct RowDivider: View {
    var inset: CGFloat = 64

    var body: some View {
        Rectangle()
            .fill(DS.separator)
            .frame(height: 1)
            .padding(.leading, inset)
    }
}

private struct IconTile: View {
    let systemName: String
    let tint: Color
    var size: CGFloat = 34

    var body: some View {
        Image(systemName: systemName)
            .font(.system(size: size * 0.46, weight: .semibold))
            .foregroundStyle(tint)
            .frame(width: size, height: size)
            .background(tint.opacity(0.16))
            .clipShape(RoundedRectangle(cornerRadius: size * 0.3, style: .continuous))
    }
}

private struct StatusDot: View {
    let color: Color
    var size: CGFloat = 8

    var body: some View {
        Circle()
            .fill(color)
            .frame(width: size, height: size)
            .padding(3)
            .background(Circle().fill(color.opacity(0.18)))
            .animation(.easeInOut(duration: 0.25), value: color)
    }
}

private struct PillLabel: View {
    @Environment(\.colorScheme) private var scheme
    let text: String
    let color: Color
    var monospaced: Bool = false

    var body: some View {
        Text(text)
            .font(monospaced ? .caption2.weight(.semibold).monospacedDigit() : .caption2.weight(.semibold))
            .lineLimit(1)
            .padding(.horizontal, 8)
            .padding(.vertical, 3)
            .foregroundStyle(color)
            .background(color.opacity(scheme == .light ? 0.10 : 0.16))
            .clipShape(Capsule())
    }
}

private struct OverlayBadge: View {
    let text: String
    var dotColor: Color? = nil

    var body: some View {
        HStack(spacing: 5) {
            if let dotColor {
                Circle().fill(dotColor).frame(width: 6, height: 6)
            }
            Text(text)
                .font(.caption2.weight(.semibold))
                .foregroundStyle(.white.opacity(0.92))
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 3)
        .background(Color.black.opacity(0.55))
        .clipShape(Capsule())
    }
}

private struct PillButton: View {
    let title: String
    var color: Color = DS.accent
    var filled: Bool = true
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            Text(title)
                .font(.subheadline.weight(.semibold))
                .lineLimit(1)
                .padding(.horizontal, 14)
                .frame(minWidth: 64, minHeight: 32)
                .foregroundStyle(filled ? DS.onAccent : color)
                .background(filled ? color : Color.clear)
                .clipShape(Capsule())
                .overlay(
                    Capsule().stroke(filled ? Color.clear : color.opacity(0.55), lineWidth: 1)
                )
        }
        .buttonStyle(PressableButtonStyle())
    }
}

private struct SecondaryButton: View {
    let title: String
    var icon: String? = nil
    let color: Color
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            HStack(spacing: 6) {
                if let icon {
                    Image(systemName: icon)
                }
                Text(title)
            }
            .font(.subheadline.weight(.semibold))
            .foregroundStyle(color)
            .frame(maxWidth: .infinity, minHeight: 40)
            .overlay(
                RoundedRectangle(cornerRadius: DS.smallRadius, style: .continuous)
                    .stroke(color.opacity(0.45), lineWidth: 1)
            )
            .contentShape(Rectangle())
        }
        .buttonStyle(PressableButtonStyle())
    }
}

private struct PressableButtonStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .opacity(configuration.isPressed ? 0.75 : 1)
            .scaleEffect(configuration.isPressed ? 0.98 : 1)
            .animation(.easeOut(duration: 0.12), value: configuration.isPressed)
    }
}

/// Standard list row: icon tile, title (+ badge), status subtitle and trailing accessory.
private struct ListRow<Trailing: View>: View {
    let title: String
    var subtitle: String? = nil
    var subtitleColor: Color = DS.textSecondary
    var subtitleLineLimit: Int = 2
    let icon: String
    let tint: Color
    var badge: String? = nil
    var badgeColor: Color = DS.accentText
    var showChevron: Bool = true
    var action: (() -> Void)? = nil
    let trailing: Trailing

    init(
        title: String,
        subtitle: String? = nil,
        subtitleColor: Color = DS.textSecondary,
        subtitleLineLimit: Int = 2,
        icon: String,
        tint: Color,
        badge: String? = nil,
        badgeColor: Color = DS.accentText,
        showChevron: Bool = true,
        action: (() -> Void)? = nil,
        @ViewBuilder trailing: () -> Trailing
    ) {
        self.title = title
        self.subtitle = subtitle
        self.subtitleColor = subtitleColor
        self.subtitleLineLimit = subtitleLineLimit
        self.icon = icon
        self.tint = tint
        self.badge = badge
        self.badgeColor = badgeColor
        self.showChevron = showChevron
        self.action = action
        self.trailing = trailing()
    }

    var body: some View {
        HStack(spacing: 14) {
            IconTile(systemName: icon, tint: tint)
            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 6) {
                    Text(title)
                        .font(.body.weight(.medium))
                        .foregroundStyle(DS.textPrimary)
                        .lineLimit(1)
                    if let badge {
                        PillLabel(text: badge, color: badgeColor)
                    }
                }
                if let subtitle, !subtitle.isEmpty {
                    Text(subtitle)
                        .font(.footnote)
                        .foregroundStyle(subtitleColor)
                        .lineLimit(subtitleLineLimit)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            Spacer(minLength: 4)
            trailing
            if Trailing.self == EmptyView.self && showChevron && action != nil {
                Image(systemName: "chevron.right")
                    .font(.footnote.weight(.semibold))
                    .foregroundStyle(DS.textTertiary)
            }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 12)
        .frame(minHeight: 60)
        .contentShape(Rectangle())
        .onTapGesture { action?() }
    }
}

extension ListRow where Trailing == EmptyView {
    init(
        title: String,
        subtitle: String? = nil,
        subtitleColor: Color = DS.textSecondary,
        subtitleLineLimit: Int = 2,
        icon: String,
        tint: Color,
        badge: String? = nil,
        badgeColor: Color = DS.accentText,
        showChevron: Bool = true,
        action: (() -> Void)? = nil
    ) {
        self.init(
            title: title,
            subtitle: subtitle,
            subtitleColor: subtitleColor,
            subtitleLineLimit: subtitleLineLimit,
            icon: icon,
            tint: tint,
            badge: badge,
            badgeColor: badgeColor,
            showChevron: showChevron,
            action: action
        ) { EmptyView() }
    }
}

private struct SwitchRow: View {
    let title: String
    var subtitle: String? = nil
    let icon: String
    let tint: Color
    var accent: Color = DS.accent
    @Binding var isOn: Bool

    var body: some View {
        HStack(spacing: 14) {
            IconTile(systemName: icon, tint: tint)
            VStack(alignment: .leading, spacing: 2) {
                Text(title)
                    .font(.body.weight(.medium))
                    .foregroundStyle(DS.textPrimary)
                if let subtitle, !subtitle.isEmpty {
                    Text(subtitle)
                        .font(.footnote)
                        .foregroundStyle(DS.textSecondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            Spacer(minLength: 4)
            Toggle("", isOn: $isOn)
                .labelsHidden()
                .tint(accent)
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 12)
        .frame(minHeight: 60)
    }
}

private struct MetricTile: View {
    let label: String
    let value: String
    var unit: String? = nil
    var accent: Color = DS.textPrimary

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(label)
                .font(.caption)
                .foregroundStyle(DS.textSecondary)
            HStack(alignment: .lastTextBaseline, spacing: 3) {
                Text(value)
                    .font(.title3.weight(.bold).monospacedDigit())
                    .foregroundStyle(accent)
                    .lineLimit(1)
                    .minimumScaleFactor(0.6)
                if let unit {
                    Text(unit)
                        .font(.caption2)
                        .foregroundStyle(DS.textSecondary)
                        .lineLimit(1)
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, 12)
        .padding(.vertical, 10)
        .background(DS.surface)
        .clipShape(RoundedRectangle(cornerRadius: DS.innerRadius, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: DS.innerRadius, style: .continuous)
                .stroke(DS.border, lineWidth: 1)
        )
    }
}

private struct AlertCard: View {
    let icon: String
    let color: Color
    let title: String
    let message: String
    var actionTitle: String? = nil
    var actionIcon: String? = nil
    var action: (() -> Void)? = nil

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(alignment: .top, spacing: 10) {
                Image(systemName: icon)
                    .font(.body)
                    .foregroundStyle(color)
                VStack(alignment: .leading, spacing: 3) {
                    Text(title)
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(color)
                    Text(message)
                        .font(.footnote)
                        .foregroundStyle(DS.textPrimary.opacity(0.86))
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            if let actionTitle, let action {
                Button(action: action) {
                    HStack(spacing: 6) {
                        if let actionIcon { Image(systemName: actionIcon) }
                        Text(actionTitle)
                    }
                    .font(.subheadline.weight(.semibold))
                    .frame(maxWidth: .infinity, minHeight: 42)
                    .background(color)
                    .foregroundStyle(DS.onAccent)
                    .clipShape(RoundedRectangle(cornerRadius: DS.smallRadius, style: .continuous))
                }
                .buttonStyle(PressableButtonStyle())
            }
        }
        .padding(14)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(color.opacity(0.12))
        .clipShape(RoundedRectangle(cornerRadius: DS.cardRadius, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: DS.cardRadius, style: .continuous)
                .stroke(color.opacity(0.4), lineWidth: 1)
        )
    }
}

// MARK: - Favorite theme quick strip

private struct FavoriteThemeStrip: View {
    let selectedId: String
    let favorites: [AnyThemeDescriptor]
    let onSelect: (AnyThemeDescriptor) -> Void
    let onOpenGallery: () -> Void

    var body: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 8) {
                HStack(spacing: 4) {
                    Image(systemName: "star.fill")
                        .font(.caption2)
                        .foregroundStyle(DS.amber)
                    Text("收藏")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(DS.textSecondary)
                }
                .padding(.leading, 2)

                ForEach(favorites) { item in
                    let isSelected = item.id == selectedId
                    Button {
                        withAnimation(.easeInOut(duration: 0.16)) { onSelect(item) }
                    } label: {
                        HStack(spacing: 5) {
                            if isSelected {
                                Circle()
                                    .fill(DS.accent)
                                    .frame(width: 6, height: 6)
                            }
                            Text(item.displayName)
                                .font(.caption.weight(isSelected ? .bold : .medium))
                                .foregroundStyle(isSelected ? DS.accentText : DS.textPrimary)
                                .lineLimit(1)
                        }
                        .padding(.horizontal, 11)
                        .padding(.vertical, 6)
                        .background(isSelected ? DS.accent.opacity(0.12) : DS.surface)
                        .clipShape(Capsule())
                        .overlay(
                            Capsule()
                                .stroke(isSelected ? DS.accent : DS.border, lineWidth: isSelected ? 1.3 : 1)
                        )
                    }
                    .buttonStyle(.plain)
                }

                Button(action: onOpenGallery) {
                    HStack(spacing: 3) {
                        Text("全部")
                        Image(systemName: "chevron.right")
                            .font(.system(size: 9, weight: .bold))
                    }
                    .font(.caption.weight(.medium))
                    .foregroundStyle(DS.textTertiary)
                    .padding(.horizontal, 8)
                    .padding(.vertical, 6)
                }
                .buttonStyle(.plain)
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 1)
        }
        .padding(.horizontal, -16)
    }
}

// MARK: - Preview canvas

private struct LiveDashboardPreviewCanvas: View {
    @ObservedObject var store: DashboardPreviewStore
    var aspectRatio: CGFloat = 848.0 / 480.0

    var body: some View {
        ZStack {
            RoundedRectangle(cornerRadius: DS.innerRadius, style: .continuous)
                .fill(Color.black)
            if let img = store.image {
                Image(decorative: img, scale: 1.0)
                    .resizable()
                    .aspectRatio(aspectRatio, contentMode: .fit)
                    .clipShape(RoundedRectangle(cornerRadius: DS.innerRadius, style: .continuous))
            } else {
                ProgressView()
                    .tint(DS.accent)
            }
        }
    }
}

private struct ShareableURL: Identifiable, Equatable {
    let url: URL
    var id: String { url.path }
}

private struct ActivityShareSheet: UIViewControllerRepresentable {
    let items: [Any]
    let onComplete: () -> Void

    func makeUIViewController(context: Context) -> UIActivityViewController {
        let controller = UIActivityViewController(activityItems: items, applicationActivities: nil)
        controller.completionWithItemsHandler = { _, _, _, _ in
            DispatchQueue.main.async {
                onComplete()
            }
        }
        return controller
    }

    func updateUIViewController(_ uiViewController: UIActivityViewController, context: Context) {}
}

// MARK: - Welcome notice

private struct WelcomeNoticeOverlay: View {
    let onConfirm: () -> Void

    private let steps: [(number: String, title: String, detail: String)] = [
        ("1", "一键配对车辆蓝牙（免开九号出行）", "给车辆通电并靠近车头，提前彻底关闭官方「九号出行」后台；在首页点击「九号车辆蓝牙 → 配对」选中车辆，等提示车机就绪后短按车上 P 键确认，会自动开启「投屏时自动开启仪表画面」。"),
        ("2", "点击「开始投屏」自动开屏", "回到首页直接点「开始投屏」，仪表会自动进入投屏画面，并同步读取实车车速、功率、电量与胎压（极核仪表请在设置切换车型后直接投屏）。"),
        ("3", "连不上？检查或主动连接仪表 Wi-Fi", "若一直等待仪表回应或连不上，请打开手机「设置 → Wi-Fi」，检查是否已连上仪表发出的 Wi-Fi 热点，未连接时请主动点连一次再回到本 App 投屏。")
    ]

    var body: some View {
        ZStack {
            Color.black.opacity(0.72)
                .ignoresSafeArea()

            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    HStack(spacing: 12) {
                        IconTile(systemName: "checkmark.shield.fill", tint: DS.accent, size: 40)
                        VStack(alignment: .leading, spacing: 2) {
                            Text("欢迎使用 NinebotDash")
                                .font(.headline.weight(.bold))
                                .foregroundStyle(DS.textPrimary)
                            Text("开源免费，首次使用请花 30 秒看完")
                                .font(.footnote)
                                .foregroundStyle(DS.textSecondary)
                        }
                    }

                    HStack(alignment: .top, spacing: 10) {
                        Image(systemName: "exclamationmark.triangle.fill")
                            .font(.subheadline)
                            .foregroundStyle(DS.amber)
                        VStack(alignment: .leading, spacing: 3) {
                            Text("免费声明，谨防被骗")
                                .font(.subheadline.weight(.semibold))
                                .foregroundStyle(DS.amber)
                            Text("本软件完全免费开源，不收取任何费用！如您通过付费购买或他人倒卖渠道获取，请提高警惕谨防被骗。")
                                .font(.footnote)
                                .foregroundStyle(DS.textPrimary.opacity(0.9))
                                .fixedSize(horizontal: false, vertical: true)
                        }
                    }
                    .padding(12)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(DS.amber.opacity(0.12))
                    .clipShape(RoundedRectangle(cornerRadius: DS.innerRadius, style: .continuous))
                    .overlay(
                        RoundedRectangle(cornerRadius: DS.innerRadius, style: .continuous)
                            .stroke(DS.amber.opacity(0.4), lineWidth: 1)
                    )

                    Text("推荐投屏步骤")
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(DS.textPrimary)

                    VStack(alignment: .leading, spacing: 12) {
                        ForEach(steps, id: \.number) { step in
                            HStack(alignment: .top, spacing: 12) {
                                Text(step.number)
                                    .font(.caption.weight(.bold))
                                    .foregroundStyle(DS.accentText)
                                    .frame(width: 24, height: 24)
                                    .background(DS.accent.opacity(0.16))
                                    .clipShape(Circle())

                                VStack(alignment: .leading, spacing: 2) {
                                    Text(step.title)
                                        .font(.subheadline.weight(.semibold))
                                        .foregroundStyle(DS.textPrimary)
                                    Text(step.detail)
                                        .font(.footnote)
                                        .foregroundStyle(DS.textSecondary)
                                        .fixedSize(horizontal: false, vertical: true)
                                }
                            }
                        }
                    }

                    Text("模拟骑行默认关闭，如需在家预览仪表效果，可在首页「工具」中开启。")
                        .font(.caption)
                        .foregroundStyle(DS.textTertiary)
                        .fixedSize(horizontal: false, vertical: true)

                    Button(action: onConfirm) {
                        Text("我已知晓，开始使用")
                            .font(.headline)
                            .frame(maxWidth: .infinity, minHeight: 50)
                            .background(DS.accent)
                            .foregroundStyle(DS.onAccent)
                            .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
                    }
                    .buttonStyle(PressableButtonStyle())
                }
                .padding(20)
                .background(DS.surface)
                .clipShape(RoundedRectangle(cornerRadius: 24, style: .continuous))
                .overlay(
                    RoundedRectangle(cornerRadius: 24, style: .continuous)
                        .stroke(DS.border, lineWidth: 1)
                )
                .padding(.horizontal, 20)
                .padding(.vertical, 36)
            }
            .scrollIndicators(.hidden)
        }
    }
}

// MARK: - Settings

/// Native grouped `Form` with system-style colored icon tiles.
private struct SettingsLabel: View {
    let title: String
    var subtitle: String? = nil
    let icon: String
    let tint: Color

    var body: some View {
        HStack(spacing: 12) {
            Image(systemName: icon)
                .font(.system(size: 14, weight: .semibold))
                .foregroundStyle(DS.onAccent)
                .frame(width: 29, height: 29)
                .background(tint)
                .clipShape(RoundedRectangle(cornerRadius: 7, style: .continuous))
            VStack(alignment: .leading, spacing: 2) {
                Text(title)
                    .foregroundStyle(.primary)
                if let subtitle, !subtitle.isEmpty {
                    Text(subtitle)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
        }
    }
}

private struct SettingsNavRow: View {
    let title: String
    var subtitle: String? = nil
    let icon: String
    let tint: Color
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            HStack {
                SettingsLabel(title: title, subtitle: subtitle, icon: icon, tint: tint)
                Spacer()
                Image(systemName: "chevron.right")
                    .font(.footnote.weight(.semibold))
                    .foregroundStyle(.tertiary)
            }
        }
        .tint(.primary)
    }
}

private struct SettingsSheet: View {
    private enum Subpage: Hashable {
        case navigation
        case battery
        case ble
        case bikeLaunchAutomation
        case externalController
        case customWallpaper
    }

    @Environment(\.openURL) private var openURL
    @ObservedObject var controller: DashboardController
    @Binding var appearance: PanelAppearance
    let onOpenWhatsNew: () -> Void
    let onOpenWelcomeNotice: () -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var navigationPath: [Subpage] = []
    @State private var copiedURLHint = false

    var body: some View {
        NavigationStack(path: $navigationPath) {
            Form {
                Section("面板外观") {
                    Picker("面板外观", selection: $appearance) {
                        ForEach(PanelAppearance.allCases, id: \.self) { choice in
                            Text(choice.title).tag(choice)
                        }
                    }
                    .pickerStyle(.segmented)
                }

                Section("功能") {
                    NavigationLink(value: Subpage.navigation) {
                        SettingsLabel(
                            title: "高德骑行导航",
                            subtitle: controller.amapKeyConfigured
                                ? "已配置 Key，\(controller.navTravelMode.displayName)"
                                : "尚未配置高德 Key",
                            icon: "location.north.line.fill",
                            tint: DS.accent
                        )
                    }
                    NavigationLink(value: Subpage.battery) {
                        SettingsLabel(
                            title: "电量与电压",
                            subtitle: (controller.bleState.isConnected && controller.resolvedBattery.sourceKind == .none)
                                ? "已连车辆蓝牙，等待电量/电压回传…"
                                : controller.resolvedBattery.summaryText,
                            icon: "battery.75percent",
                            tint: DS.green
                        )
                    }
                    if controller.dashboardModel.brand != .zeeho {
                        NavigationLink(value: Subpage.ble) {
                            SettingsLabel(
                                title: "九号车辆蓝牙",
                                subtitle: controller.hasValidBLECredentials
                                    ? "已保存凭证，\(controller.bleState.statusText)"
                                    : "按车上 P 键配对，或导入已有凭证",
                                icon: "antenna.radiowaves.left.and.right",
                                tint: DS.blue
                            )
                        }
                        NavigationLink(value: Subpage.bikeLaunchAutomation) {
                            SettingsLabel(
                                title: "连接车辆蓝牙时打开 App",
                                subtitle: "通过系统「快捷指令」上车自动拉起 App",
                                icon: "bolt.circle.fill",
                                tint: DS.amber
                            )
                        }
                    }
                    NavigationLink(value: Subpage.externalController) {
                        SettingsLabel(
                            title: "外接控制器",
                            subtitle: controller.externalControllerConfig.enabled
                                ? "\(controller.externalControllerConfig.kind.displayName)，\(controller.controllerState.statusText)"
                                : (controller.dashboardModel.brand == .zeeho ? "未启用" : "未启用（可与九号蓝牙同时连接）"),
                            icon: "cpu",
                            tint: DS.purple
                        )
                    }
                }

                Section {
                    Menu {
                        ForEach(NinebotDashboardModel.groupedByBrand) { group in
                            Section(group.brand.displayName) {
                                ForEach(group.models) { model in
                                    Button {
                                        controller.dashboardModel = model
                                    } label: {
                                        Text(model.compactTitle)
                                        Text(model.pickerSubtitle)
                                        if model == controller.dashboardModel {
                                            Image(systemName: "checkmark")
                                        }
                                    }
                                }
                            }
                        }
                    } label: {
                        HStack(spacing: 12) {
                            SettingsLabel(
                                title: "仪表尺寸",
                                subtitle: controller.dashboardModel.pickerSubtitle,
                                icon: "display",
                                tint: DS.accent
                            )
                            Spacer(minLength: 8)
                            HStack(spacing: 4) {
                                Text(controller.dashboardModel.compactTitle)
                                    .font(.subheadline.weight(.semibold))
                                    .foregroundStyle(DS.accentText)
                                    .lineLimit(1)
                                Image(systemName: "chevron.up.chevron.down")
                                    .font(.caption.weight(.semibold))
                                    .foregroundStyle(.tertiary)
                            }
                            .fixedSize(horizontal: true, vertical: false)
                        }
                        .padding(.vertical, 2)
                        .contentShape(Rectangle())
                    }
                    .tint(.primary)

                    HStack {
                        Text("仪表地址")
                        Spacer()
                        TextField(
                            controller.dashboardModel.brand == .zeeho
                                ? "自动查找（默认 \(controller.dashboardModel.defaultIP)）"
                                : controller.dashboardModel.defaultIP,
                            text: $controller.targetIP
                        )
                            .multilineTextAlignment(.trailing)
                            .keyboardType(.decimalPad)
                            .font(.body.monospacedDigit())
                            .foregroundStyle(.secondary)
                    }

                    VStack(alignment: .leading, spacing: 8) {
                        Text("画面帧率")
                        Picker("画面帧率", selection: $controller.targetFps) {
                            ForEach(controller.dashboardModel.availableFpsOptions, id: \.self) { fps in
                                Text("\(fps)").tag(fps)
                            }
                        }
                        .pickerStyle(.segmented)
                        .labelsHidden()
                        Text(fpsHint)
                            .font(.caption)
                            .foregroundStyle(fpsHintIsWarning ? DS.amber : Color.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    .padding(.vertical, 4)

                    Toggle(isOn: $controller.keepAliveEnabled) {
                        SettingsLabel(title: "锁屏后台保活", subtitle: "息屏装兜骑行时保持仪表画面不断连", icon: "lock.iphone", tint: DS.accent)
                    }
                    Toggle(isOn: $controller.powerSavingEnabled) {
                        SettingsLabel(
                            title: "省电模式",
                            subtitle: "无心跳回应时自动暂停渲染与 H.264 编码，未推流退后台蓝牙自动降频待机（推荐开启）",
                            icon: "leaf.fill",
                            tint: DS.green
                        )
                    }
                    if controller.dashboardModel.codec == .yadeaTCP {
                        Toggle(isOn: $controller.autoCastOnYadeaHotspot) {
                            SettingsLabel(
                                title: "连上雅迪热点自动投屏",
                                subtitle: "手机连到仪表热点后自动探测 8888 端口开播；手动停止后 90 秒内不自动重投",
                                icon: "play.circle.fill",
                                tint: DS.green
                            )
                        }
                    }
                    if controller.dashboardModel.brand != .zeeho && controller.hasEverConnectedBLE {
                        Toggle(isOn: $controller.autoConnectAndCastOnDashboardWiFi) {
                            SettingsLabel(
                                title: "连上仪表 Wi-Fi 自动投屏",
                                subtitle: "需已保存有效蓝牙凭证；确认车辆在线后自动连蓝牙并开播（防家用路由误触）",
                                icon: "play.circle.fill",
                                tint: DS.green
                            )
                        }
                        if let detected = controller.detectedDashboardWiFi {
                            LabeledContent("已检测到仪表 Wi-Fi", value: detected.gatewayIP)
                                .font(.caption.monospacedDigit())
                        }
                    }
                    Toggle(isOn: $controller.antiPreemptKeepalive) {
                        SettingsLabel(title: "防官方投屏抢屏", subtitle: "停车时保持画面持续刷新，避免后台「九号出行」抢回画面", icon: "shield.lefthalf.filled", tint: DS.amber)
                    }
                } header: {
                    Text("仪表与投屏")
                }

                Section("测速与表盘") {
                    if controller.dashboardModel.brand != .zeeho {
                        Toggle(isOn: $controller.preferBLETelemetry) {
                            SettingsLabel(title: "优先使用车辆蓝牙数据", subtitle: "连上车辆蓝牙后，用车辆车速与电量替代手机测速", icon: "antenna.radiowaves.left.and.right", tint: DS.blue)
                        }
                    }
                    Toggle(isOn: $controller.weatherAlertEnabled) {
                        SettingsLabel(title: "下雨天气提醒", subtitle: "填了高德 Key 时，每 15 分钟用当前位置查一次高德天气，要下雨时仪表顶部弹提示", icon: "cloud.rain", tint: DS.accent)
                    }
                    let supportedWallpapers = controller.allThemeDescriptors.filter { $0.capabilities.supportsCustomWallpaper }
                    let supportedWallpaperCount = supportedWallpapers.count
                    let activeWallpaperCount = supportedWallpapers.filter { controller.isCustomWallpaperActive(for: $0) }.count
                    let activeDesc = controller.activeThemeDescriptor
                    let wallpaperSubtitle: String = {
                        if activeDesc.capabilities.supportsCustomWallpaper {
                            if controller.isCustomWallpaperActive(for: activeDesc) {
                                return "当前「\(activeDesc.displayName)」已启用壁纸 · 共 \(activeWallpaperCount) 款主题生效"
                            }
                            return "为「\(activeDesc.displayName)」等 \(supportedWallpaperCount) 款暗色主题分别设置静态照片壁纸"
                        }
                        if activeWallpaperCount > 0 {
                            return "已为 \(activeWallpaperCount) 款暗色主题配置壁纸（当前主题使用专属背景）"
                        }
                        return "支持为 \(supportedWallpaperCount) 款暗色主题独立配置静态壁纸，带避让框裁切与骑行护读遮罩"
                    }()
                    SettingsNavRow(
                        title: "主题自定义壁纸",
                        subtitle: wallpaperSubtitle,
                        icon: "photo.on.rectangle.angled",
                        tint: activeWallpaperCount > 0 ? DS.green : DS.accent
                    ) {
                        navigationPath.append(.customWallpaper)
                    }
                    let nitroRGB = controller.nitroColorPreset.swatchRGB
                    let nitroTint = Color(red: nitroRGB.r / 255.0, green: nitroRGB.g / 255.0, blue: nitroRGB.b / 255.0)
                    let nitroInfinite = NitroBoostConfig.isInfiniteStrobeDelay(controller.nitroStrobeDelaySec)
                    let nitroImmediate = !nitroInfinite && controller.nitroStrobeDelaySec <= 0.01
                    let nitroDelayBrief = activeDesc.capabilities.hasCustomNitroEffect
                        ? "当前主题内置专属氮气特效（其他主题使用默认氮气）"
                        : (nitroInfinite
                            ? "仅双侧爆闪，保持原主题不切入整屏氮气画面"
                            : (nitroImmediate
                                ? "检测到触发立即进入纯氮气"
                                : String(format: "双侧先爆闪 %.1f 秒再穿梭进入纯氮气", controller.nitroStrobeDelaySec)))
                    Toggle(isOn: $controller.nitroEnabled) {
                        SettingsLabel(
                            title: "氮气加速特效",
                            subtitle: "触发原厂氮气或爆发加速时，\(nitroDelayBrief)",
                            icon: "bolt.horizontal.fill",
                            tint: nitroTint
                        )
                    }
                    if controller.nitroEnabled {
                        VStack(alignment: .leading, spacing: 8) {
                            Text("氮气特效配色")
                            LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 6), count: 4), spacing: 6) {
                                ForEach(NitroColorPreset.allCases) { preset in
                                    let rgb = preset.swatchRGB
                                    let swatch = Color(red: rgb.r / 255.0, green: rgb.g / 255.0, blue: rgb.b / 255.0)
                                    let isSel = controller.nitroColorPreset == preset
                                    Button {
                                        controller.nitroColorPreset = preset
                                    } label: {
                                        HStack(spacing: 5) {
                                            if preset.isRainbow {
                                                Circle()
                                                    .fill(
                                                        AngularGradient(
                                                            colors: [.cyan, .purple, .pink, .orange, .yellow, .green, .cyan],
                                                            center: .center
                                                        )
                                                    )
                                                    .frame(width: 9, height: 9)
                                            } else {
                                                Circle()
                                                    .fill(swatch)
                                                    .frame(width: 9, height: 9)
                                            }
                                            Text(preset.shortLabel)
                                                .font(.caption.weight(isSel ? .semibold : .medium))
                                                .foregroundStyle(isSel ? .primary : .secondary)
                                                .lineLimit(1)
                                        }
                                        .frame(maxWidth: .infinity)
                                        .padding(.vertical, 8)
                                        .padding(.horizontal, 4)
                                        .background(
                                            RoundedRectangle(cornerRadius: 9, style: .continuous)
                                                .fill(isSel ? swatch.opacity(0.18) : Color.secondary.opacity(0.08))
                                        )
                                        .overlay(
                                            RoundedRectangle(cornerRadius: 9, style: .continuous)
                                                .strokeBorder(isSel ? swatch.opacity(0.85) : Color.secondary.opacity(0.22), lineWidth: 1)
                                        )
                                    }
                                    .buttonStyle(.plain)
                                }
                            }
                            Text(controller.nitroColorPreset.displayName)
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                        }
                        .padding(.vertical, 4)

                        VStack(alignment: .leading, spacing: 8) {
                            Text("氮气触发方式")
                            Picker("氮气触发方式", selection: $controller.nitroMode) {
                                ForEach(NitroTriggerMode.allCases) { mode in
                                    Text(mode.shortLabel).tag(mode)
                                }
                            }
                            .pickerStyle(.segmented)
                            .labelsHidden()
                            Text(controller.nitroMode.displayName)
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                        }
                        .padding(.vertical, 4)

                        VStack(alignment: .leading, spacing: 6) {
                            HStack {
                                Text("爆闪延迟")
                                Spacer()
                                Text(nitroInfinite
                                    ? "无限 · 仅爆闪"
                                    : (nitroImmediate
                                        ? "0.0 秒 · 立即进入"
                                        : String(format: "%.1f 秒", controller.nitroStrobeDelaySec)))
                                    .font(.caption.monospacedDigit().weight(.semibold))
                                    .foregroundStyle(nitroTint)
                            }
                            Slider(
                                value: $controller.nitroStrobeDelaySec,
                                in: NitroBoostConfig.minStrobeDelaySec...NitroBoostConfig.maxStrobeDelaySec,
                                step: 0.1
                            ) { editing in
                                if !editing {
                                    controller.logNitroStrobeDelayChange()
                                }
                            }
                            .tint(nitroTint)
                            Text(nitroInfinite
                                ? "无限：仅显示左右双侧爆闪，保持原主题不进入整屏氮气画面"
                                : (nitroImmediate
                                    ? "0 秒：检测到触发立即切入纯氮气穿梭画面，跳过双侧爆闪"
                                    : String(format: "触发后先双侧爆闪 %.1f 秒再穿梭进入纯氮气（最左 0 秒立即进入，最右无限仅爆闪）", controller.nitroStrobeDelaySec)))
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                        }
                        .padding(.vertical, 4)

                        if controller.nitroMode != .factoryOnly {
                            Toggle(isOn: $controller.nitroAlgorithmCooldownEnabled) {
                                SettingsLabel(
                                    title: "算法氮气蓄力冷却",
                                    subtitle: controller.nitroAlgorithmCooldownEnabled
                                        ? (nitroInfinite
                                            ? "触发后仅双侧爆闪，静置 3 秒后回充"
                                            : (nitroImmediate
                                                ? "触发立即进纯氮气，静置 3 秒后回充"
                                                : String(format: "先爆闪 %.1f 秒再进纯氮气，静置 3 秒后回充", controller.nitroStrobeDelaySec)))
                                        : (nitroInfinite
                                            ? "已关闭冷却：持续加速期间保持双侧爆闪"
                                            : (nitroImmediate
                                                ? "已关闭冷却：加速触发后立即进入纯氮气"
                                                : String(format: "已关闭冷却：持续加速爆闪 %.1f 秒后进入纯氮气", controller.nitroStrobeDelaySec))),
                                    icon: "flame.fill",
                                    tint: nitroTint
                                )
                            }
                            VStack(alignment: .leading, spacing: 8) {
                                Text("算法触发灵敏度")
                                Picker("算法触发灵敏度", selection: $controller.nitroSensitivity) {
                                    ForEach(NitroSensitivity.allCases) { sens in
                                        Text(sens.shortLabel).tag(sens)
                                    }
                                }
                                .pickerStyle(.segmented)
                                .labelsHidden()
                                Text(controller.nitroSensitivity.displayName)
                                    .font(.caption2)
                                    .foregroundStyle(.secondary)
                            }
                            .padding(.vertical, 4)
                        }
                    }
                    Toggle(isOn: $controller.imuFusionEnabled) {
                        SettingsLabel(title: "车速灵敏度优化", subtitle: "融合手机惯导，让起步、刹车时车速更跟手（推荐）", icon: "gyroscope", tint: DS.accent)
                    }
                    if controller.imuFusionEnabled {
                        VStack(alignment: .leading, spacing: 8) {
                            Text("加速跟手度")
                            Picker("加速跟手度", selection: $controller.gpsLagCompensationSec) {
                                Text("轻度").tag(0.8)
                                Text("标准").tag(1.4)
                                Text("激进").tag(2.0)
                            }
                            .pickerStyle(.segmented)
                            .labelsHidden()
                        }
                        .padding(.vertical, 4)
                    }
                    VStack(alignment: .leading, spacing: 8) {
                        Text("速度表满刻度（km/h）")
                        Picker("速度表满刻度", selection: $controller.maxScaleKmh) {
                            Text("25").tag(25.0)
                            Text("60").tag(60.0)
                            Text("80").tag(80.0)
                            Text("100").tag(100.0)
                            Text("120").tag(120.0)
                        }
                        .pickerStyle(.segmented)
                        .labelsHidden()
                        if controller.maxScaleKmh == 25.0 {
                            Text("25 档量程为 0–25 km/h，超过 25 km/h 时仪表实时车速上限显示 25。")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                    }
                    .padding(.vertical, 4)
                }

                Section("网页预览服务") {
                    Toggle(isOn: Binding(
                        get: { controller.isPreviewServerRunning },
                        set: { controller.setPreviewServerEnabled($0) }
                    )) {
                        SettingsLabel(
                            title: "网页预览",
                            subtitle: controller.isPreviewServerRunning
                                ? "同一局域网浏览器可查看画面与导出日志"
                                : "默认关闭，调试时开启局域网浏览器预览与日志下载",
                            icon: "globe",
                            tint: DS.accent
                        )
                    }
                    if controller.isPreviewServerRunning {
                        HStack(spacing: 8) {
                            Text(controller.httpPreviewURLString)
                                .font(.footnote.monospaced())
                                .foregroundStyle(DS.accentText)
                                .lineLimit(1)
                                .truncationMode(.middle)
                                .frame(maxWidth: .infinity, alignment: .leading)
                            Button {
                                UIPasteboard.general.string = controller.httpPreviewURLString
                                copiedURLHint = true
                                DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { copiedURLHint = false }
                            } label: {
                                Image(systemName: copiedURLHint ? "checkmark" : "doc.on.doc")
                                    .foregroundStyle(copiedURLHint ? DS.green : DS.textSecondary)
                            }
                            .buttonStyle(.borderless)
                            .accessibilityLabel("复制地址")
                            if let url = URL(string: "http://127.0.0.1:\(controller.activeHttpPort)") {
                                Link(destination: url) {
                                    Image(systemName: "arrow.up.right.square")
                                        .foregroundStyle(DS.textSecondary)
                                }
                                .accessibilityLabel("本机打开")
                            }
                        }
                        HStack {
                            Text("服务端口")
                            Spacer()
                            TextField("9888", value: $controller.httpPort, format: .number.grouping(.never))
                                .multilineTextAlignment(.trailing)
                                .keyboardType(.numberPad)
                                .font(.body.monospacedDigit())
                                .foregroundStyle(.secondary)
                        }
                        Button("应用端口并重启预览服务") {
                            controller.startPreviewServer()
                        }
                    }
                }

                Section("关于") {
                    LabeledContent("版本", value: controller.appVersionLabel)
                    Button {
                        if controller.isUpdateAvailable {
                            let target = AppUpdateChecker.sanitizedReleaseURL(controller.latestReleaseInfo?.releaseURL)
                            if let url = URL(string: target) { openURL(url) }
                        } else {
                            controller.checkForUpdates(manual: true)
                        }
                    } label: {
                        HStack {
                            SettingsLabel(
                                title: controller.isUpdateAvailable ? "下载新版本" : "检查更新",
                                subtitle: controller.updateStatusText,
                                icon: "arrow.triangle.2.circlepath",
                                tint: DS.accent
                            )
                            Spacer()
                            if controller.isCheckingForUpdates {
                                ProgressView()
                            }
                        }
                    }
                    .tint(.primary)
                    .disabled(controller.isCheckingForUpdates)

                    SettingsNavRow(title: "GitHub 发布页", icon: "arrow.up.right.square", tint: DS.textTertiary) {
                        let target = AppUpdateChecker.sanitizedReleaseURL(controller.latestReleaseInfo?.releaseURL)
                        if let url = URL(string: target) { openURL(url) }
                    }
                    SettingsNavRow(
                        title: "本次更新内容",
                        subtitle: "\(WhatsNewCatalog.current.versionBadge) 社区致谢与新功能",
                        icon: "sparkles",
                        tint: DS.purple,
                        action: onOpenWhatsNew
                    )
                    SettingsNavRow(title: "免费声明与使用步骤", icon: "info.circle", tint: DS.amber, action: onOpenWelcomeNotice)
                    LabeledContent("本机地址", value: controller.localIP)
                }
            }
            .navigationTitle("设置")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .navigationBarTrailing) {
                    Button("完成") { dismiss() }
                        .fontWeight(.semibold)
                }
            }
            .navigationDestination(for: Subpage.self) { subpage in
                switch subpage {
                case .navigation:
                    NavigationSheetView(
                        controller: controller,
                        embedsInNavigationStack: false,
                        onDone: popSubpage
                    )
                case .battery:
                    BatterySettingsView(
                        controller: controller,
                        embedsInNavigationStack: false,
                        onDone: popSubpage
                    )
                case .ble:
                    BLESettingsView(
                        controller: controller,
                        initialPage: .settings,
                        embedsInNavigationStack: false,
                        onDone: popSubpage
                    )
                case .bikeLaunchAutomation:
                    BikeLaunchAutomationView(onDone: popSubpage)
                case .externalController:
                    ExternalControllerSettingsView(
                        controller: controller,
                        embedsInNavigationStack: false,
                        onDone: popSubpage
                    )
                case .customWallpaper:
                    CustomWallpaperEditorView(
                        controller: controller,
                        initialSelection: controller.activeThemeSelection,
                        initialScreenProfile: controller.dashboardModel.screenProfile,
                        embedsInNavigationStack: false,
                        allowThemeSwitching: true,
                        onDone: popSubpage
                    )
                }
            }
        }
        .tint(DS.accent)
        .onChange(of: controller.dashboardModel) { model in
            if model.brand == .zeeho {
                navigationPath.removeAll { $0 == .ble || $0 == .bikeLaunchAutomation }
            }
        }
    }

    private func popSubpage() {
        guard !navigationPath.isEmpty else { return }
        navigationPath.removeLast()
    }

    private var fpsHintIsWarning: Bool {
        if controller.dashboardModel.brand == .zeeho {
            return controller.targetFps >= 60
        }
        return controller.targetFps > 15
    }

    private var fpsHint: String {
        switch controller.dashboardModel {
        case .zeehoSixTwoInch:
            if controller.targetFps >= 60 {
                return "60 FPS 为极核实验高帧率，实际帧率取决于仪表拉帧上限与 Wi-Fi 稳定性。"
            }
            return "极核 6.2 寸支持最高 60 FPS（常用 25 / 30 FPS，可切换 60 FPS 测试）。"
        case .zeehoAE3FiveInch:
            if controller.targetFps >= 60 {
                return "60 FPS 为极核实验高帧率，实际帧率取决于仪表拉帧上限与 Wi-Fi 稳定性。"
            }
            return "极核 AE3 支持最高 60 FPS（推荐 30 FPS，1600×770 原生渲染）。"
        case .fourThreeInch:
            if controller.targetFps > 15 {
                return "高于 15 FPS 会明显增加仪表画面与车速显示延迟；4.3 寸仪表最高自动限制为 10 FPS。"
            }
            return "4.3 寸仪表最高自动限制为 10 FPS。"
        case .sevenInch:
            if controller.targetFps > 15 {
                return "高于 15 FPS 会明显增加仪表画面与车速显示延迟；7 寸仪表最高自动限制为 25 FPS。"
            }
            return "7 寸仪表最高自动限制为 25 FPS，画面自动等比适配。"
        case .fiveInch:
            if controller.targetFps > 15 {
                return "高于 15 FPS 会明显增加仪表画面与车速显示延迟，建议切回 15。"
            }
            return "推荐 15 FPS，延迟最低。"
        case .yadeaFiveInch:
            if controller.targetFps > 15 {
                return "雅迪 5 寸每帧都是整张 JPEG 分片发送，超过 15 FPS 会明显占用 2.4G 带宽并增加车身延迟，建议 10 FPS。"
            }
            return "雅迪 5 寸默认 10 FPS、800×480，帧率会优先采用仪表回包里的建议值。"
        }
    }
}

private struct BikeLaunchAutomationView: View {
    @Environment(\.dismiss) private var dismiss
    @Environment(\.openURL) private var openURL
    var onDone: (() -> Void)? = nil
    @State private var showShortcutsUnavailable = false

    var body: some View {
        Form {
            Section("选择车辆的媒体控制蓝牙") {
                Text("九号车辆有「媒体控制」和「车机控制」两路蓝牙。先确认 iPhone「设置 → 蓝牙」里已配对车辆的媒体控制蓝牙（与本 App 的车机蓝牙互不冲突）。")
                Text("打开「快捷指令 → 自动化」轻点 +，选择「蓝牙」，选中车辆的媒体控制蓝牙并设为「连接时」触发。")
            }
            Section("添加打开 App 的操作") {
                Text("在 iOS 17 及以上建议选择「立即运行」（iOS 16 需轻点通知确认）。添加「打开 NinebotDash」操作并保存；自签安装包若暂时搜不到该操作，可直接选用系统自带的「打开 App → NinebotDash」。")
            }
            Section("备用：改用仪表 Wi-Fi 触发") {
                Text("如果未配对媒体控制蓝牙或在列表中找不到车辆，可将触发条件改为「无线局域网」，选择加入仪表 Wi-Fi 时运行。")
            }
            Section {
                Button("打开快捷指令") {
                    guard let url = URL(string: "shortcuts://") else { return }
                    openURL(url) { opened in
                        if !opened {
                            showShortcutsUnavailable = true
                        }
                    }
                }
            } footer: {
                Text("受 iOS 系统限制，手机锁屏时无法直接将 App 拉到前台，需解锁后运行。如需上车自动投屏，请先在「九号车辆蓝牙」成功连接一次车辆，再返回设置开启「连上仪表 Wi-Fi 自动投屏」。")
            }
        }
        .navigationTitle("连接车辆蓝牙时打开 App")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .navigationBarTrailing) {
                Button("完成") {
                    if let onDone {
                        onDone()
                    } else {
                        dismiss()
                    }
                }
            }
        }
        .alert("无法打开快捷指令", isPresented: $showShortcutsUnavailable) {
            Button("好", role: .cancel) {}
        } message: {
            Text("请在 iPhone 上安装或打开 Apple 的「快捷指令」，然后在「自动化」中添加车辆。")
        }
    }
}
#endif
