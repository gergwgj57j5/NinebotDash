// Copyright (c) 2026 Fancy (zyfzsi) <https://github.com/zyfzsi/NinebotDash>
// SPDX-License-Identifier: GPL-3.0-only
// Licensed under the GNU General Public License v3.0 with additional terms under Section 7 (see NOTICE).

import CoreMedia
import CoreVideo
import Foundation
import VideoToolbox

public struct NinebotStreamStats: Sendable {
    public var isRunning: Bool = false
    public var isConnected: Bool = false
    public var statusText: String = "未启动"
    public var dashboardModel: NinebotDashboardModel = .fiveInch
    public var suggestedDashboardModel: NinebotDashboardModel? = nil
    public var framesSent: UInt64 = 0
    public var packetsSent: UInt64 = 0
    public var bytesSent: UInt64 = 0
    public var droppedStaleFrames: UInt64 = 0
    public var skippedCongestionFrames: UInt64 = 0
    public var dashboardLossReports: UInt64 = 0
    public var congestionLevel: Int = 0
    public var activeBitrateKbps: Int = 0
    public var portConflictDetected: Bool = false
    public var portConflictMessage: String? = nil
    public var unsupportedDashboardDetected: Bool = false
    public var unsupportedDashboardMessage: String? = nil
    public var socketRecoveryCount: Int = 0
    public var lastControlReport: String? = nil
    public var currentFps: Double = 0
    public var currentKbps: Double = 0
    public var currentRttMs: Double = 0
    public var targetIP: String = "192.168.1.1"
    public var localIP: String = ""
}

/// Manages UDP 5012 video streaming (5" H.264/UDP, 4.3" JPEG/UDP, 7" H.264/KCP-UDP) +
/// UDP 5013 event-driven heartbeat/RTCP feedback for Ninebot TFT dashboards.
public final class NinebotStreamer {
    public static let width = 848
    public static let height = 480

    /// Low-latency bitrate matched to target FPS & dashboard model.
    public static func recommendedBitrate(forFps fps: Int, model: NinebotDashboardModel = .fiveInch) -> Int {
        model.recommendedBitrate(forFps: fps)
    }

    private let queue = DispatchQueue(label: "NinebotDash.streamer", qos: .userInitiated)
    private let lock = NSLock()

    private var videoSocket: NinebotUDPSocket?
    private var controlSocket: NinebotUDPSocket?
    private var heartbeatTimer: DispatchSourceTimer?
    private var kcpTimer: DispatchSourceTimer?
    private var encoder: NinebotH264Encoder?
    private let packetizer = NinebotPacketizer()
    private var jpegPacketizer = NinebotJPEGPacketizer()
    private let frameScaler = NinebotFrameScaler()
    private var kcpSession: NinebotKCP?
    private var kcpAcknowledged = false
    private var kcpSessionStartedAt: Double = -.infinity
    private var kcpFirstFrameEnqueuedAt: Double?
    private var kcpLastProbeWindowAt: Double = -.infinity
    private var kcpRapidResyncWindowStart: Double = -.infinity
    private var kcpRapidResyncCount: Int = 0
    private var lastKcpConcurrentWarnTime: Double = -.infinity
    private var congestionGovernor = NinebotCongestionGovernor(baseBitrate: 900_000)
    private let heartbeatPacer = NinebotHeartbeatPacer()

    private var active = false
    private var isProcessingFrame = false
    private var pendingFrame: CVPixelBuffer?
    private var droppedStaleFrames: UInt64 = 0
    private var skippedCongestionFrames: UInt64 = 0
    private var dashboardLossReports: UInt64 = 0
    private var startedAt: Double = 0
    private var heartbeatCounter: UInt32 = 0
    private var heartbeatSentAt: [UInt32: Double] = [:]
    private var lastHeartbeatReply: Double?
    private var lastAcceptedJpegHeartbeatSentAt: Double = -.infinity
    private var smoothedRttMs: Double = 0
    private var windowPeakRttMs: Double = 0
    private var lastKeyframeTime: Double = -.infinity
    private var framesSinceLastKeyframe: Int = 0
    private var lastEncodedFrameTime: Double = -.infinity
    private var pendingLossRecoveryIDR: Bool = false
    private var lastJpegSendTime: Double = -.infinity
    private var lastJpegBackoffUntil: Double = -.infinity
    private var lastJpegTimestampMs: UInt32 = 0
    private var lastEncoderErrorTime: Double = -.infinity
    private var consecutiveEncoderErrors: Int = 0
    private var latestEncoded: Result<EncodedH264Frame, Error>?

    private var activeModel: NinebotDashboardModel = .fiveInch
    private var targetFps: Int = 15
    private var baseBitrate: Int = 900_000
    private var activeBitrate: Int = 900_000
    private var activeTargetIP: String = "192.168.1.1"
    private var explicitLocalIP: String?
    private var activeVideoPort: UInt16 = NinebotPacketizer.videoPort
    private var activeControlPort: UInt16 = NinebotPacketizer.controlPort

    private var statsWindowStart: Double = 0
    private var windowFrames: UInt64 = 0
    private var windowBytes: UInt64 = 0
    private var lastSummaryLogTime: Double = 0
    private var lastTransientErrorLogTime: Double = -.infinity
    private var lastNonTransientErrorLogTime: Double = -.infinity
    private var lastLossLogTime: Double = -.infinity
    private var lastUnknownControlLogTime: Double = -.infinity
    private var unknownControlLogCount: Int = 0
    private var loggedFirstFrame = false
    private var loggedNoReplyHint = false
    private var unsupportedDashboardDetected = false
    private var unsupportedDashboardMessage: String?
    private var suggestedDashboardModel: NinebotDashboardModel?
    private var lastUnsupportedLogTime: Double = -.infinity
    private var socketRecoveryCount: Int = 0
    private var lastSocketRecoveryTime: Double = -.infinity
    private var consecutiveLinkErrors: Int = 0
    private var consecutiveNoReplyRecoveries: Int = 0
    private var awaitingWiFiLink: Bool = false
    private var powerSavingEnabled: Bool = true
    private var _acceptsVideoFrames: Bool = false
    private var loggedFiveInchPowerPause: Bool = false
    private var fiveInchGraceUntil: Double = -.infinity
    private var currentStats = NinebotStreamStats()
    private let zeehoStreamer = ZeehoPXCStreamer()
    private let yadeaStreamer = YadeaStreamer()
    private var usingZeeho: Bool = false
    private var usingYadea: Bool = false
    private var startGeneration: UInt64 = 0

    public var onStats: ((NinebotStreamStats) -> Void)?
    public var onLog: ((String) -> Void)?
    public var onVideoDemandChanged: ((Bool) -> Void)?
    public var onFatalStartFailure: ((UInt64, String) -> Void)?

    public init() {
        zeehoStreamer.onStats = { [weak self] stats in
            guard let self else { return }
            let isZeeho = self.lock.withLock { () -> Bool in
                guard self.usingZeeho else { return false }
                self.currentStats = stats
                return true
            }
            if isZeeho {
                self.onStats?(stats)
            }
        }
        zeehoStreamer.onLog = { [weak self] msg in
            self?.onLog?(msg)
        }
        zeehoStreamer.onVideoDemandChanged = { [weak self] accepts in
            guard let self, self.lock.withLock({ self.usingZeeho }) else { return }
            self.onVideoDemandChanged?(accepts)
        }
        yadeaStreamer.onStats = { [weak self] stats in
            guard let self else { return }
            let isYadea = self.lock.withLock { () -> Bool in
                guard self.usingYadea else { return false }
                self.currentStats = stats
                return true
            }
            if isYadea {
                self.onStats?(stats)
            }
        }
        yadeaStreamer.onLog = { [weak self] msg in
            self?.onLog?(msg)
        }
        yadeaStreamer.onVideoDemandChanged = { [weak self] accepts in
            guard let self, self.lock.withLock({ self.usingYadea }) else { return }
            self.onVideoDemandChanged?(accepts)
        }
    }

    deinit {
        stop()
    }

    public var stats: NinebotStreamStats {
        let (isZeeho, isYadea) = lock.withLock { (usingZeeho, usingYadea) }
        if isYadea { return yadeaStreamer.stats }
        return isZeeho ? zeehoStreamer.stats : lock.withLock { currentStats }
    }

    /// True only while this streamer is actively able to encode & transmit frames to the dashboard.
    /// Upstream render pipelines check this to avoid rendering offscreen frames into the void.
    public var acceptsVideoFrames: Bool {
        let (isZeeho, isYadea) = lock.withLock { (usingZeeho, usingYadea) }
        if isYadea { return yadeaStreamer.acceptsVideoFrames }
        return isZeeho ? zeehoStreamer.acceptsVideoFrames : lock.withLock { _acceptsVideoFrames }
    }

    /// Enables or disables Power Saving Mode video gating for 5-inch H.264/UDP dashboards.
    /// When enabled (default), 5-inch pauses rendering & H.264 encoding once startup grace expires
    /// with no 5013 heartbeat reply (unless a port conflict prevents receiving 5013 replies),
    /// waking immediately on the next 5013 reply.
    public func setPowerSavingEnabled(_ enabled: Bool) {
        let changed = lock.withLock { () -> Bool in
            guard powerSavingEnabled != enabled else { return false }
            powerSavingEnabled = enabled
            return true
        }
        guard changed else { return }
        queue.async { [weak self] in
            guard let self else { return }
            self.syncVideoDemandOnQueue(now: ProcessInfo.processInfo.systemUptime)
        }
    }

    /// Re-opens a brief 4.0s startup/recovery grace window for 5-inch H.264/UDP when an external
    /// wake trigger occurs (e.g. BLE `0x23:0x71` projection ACK) so initial IDR frames reach the screen immediately.
    public func notifyExternalWakeTrigger() {
        queue.async { [weak self] in
            guard let self, self.lock.withLock({ self.active && !self.usingZeeho && !self.usingYadea }) else { return }
            let now = ProcessInfo.processInfo.systemUptime
            self.fiveInchGraceUntil = max(self.fiveInchGraceUntil, now + 4.0)
            self.lastKeyframeTime = -.infinity
            self.framesSinceLastKeyframe = 0
            self.syncVideoDemandOnQueue(now: now)
        }
    }

    /// 4.3-inch JPEG/RTP dashboard heartbeat validity window (aligned with CarWithin PR #78).
    public static let jpegReplyTimeoutSec: Double = 4.0

    /// Startup grace window during which 5-inch H.264/UDP may send initial frames before the first 5013 reply.
    public static let fiveInchStartupGraceSec: Double = 5.0

    /// 5-inch H.264/UDP video-pause heartbeat silence tolerance (6.0s prevents transient 2.4 GHz hiccups from pausing active video).
    public static let fiveInchVideoSilencePauseSec: Double = 6.0

    /// 7-inch KCP initial unacked probe window before pausing video demand until peer ACK arrives.
    public static let sevenInchKcpUnackedGraceSec: Double = 2.0

    /// Pure decision function governing whether the streamer currently needs rendered video frames.
    public static func shouldAcceptVideoFrame(
        active: Bool,
        codec: NinebotTransportCodec,
        awaitingLink: Bool,
        unsupportedDashboardDetected: Bool,
        isConnected: Bool,
        portConflictDetected: Bool,
        powerSavingEnabled: Bool,
        elapsedSinceStartSec: Double,
        hasKcpSession: Bool,
        zeehoConnected: Bool = false,
        hasVideoSocket: Bool = true,
        inFiveInchGraceWindow: Bool? = nil,
        kcpAcknowledged: Bool = true,
        kcpElapsedSec: Double = 0.0
    ) -> Bool {
        guard active, !awaitingLink, !unsupportedDashboardDetected else { return false }
        switch codec {
        case .h264ZeehoTCP:
            return zeehoConnected
        case .yadeaTCP:
            return true
        case .jpegUDP:
            return hasVideoSocket && isConnected
        case .h264KCP:
            guard hasVideoSocket && hasKcpSession else { return false }
            return kcpAcknowledged || (kcpElapsedSec >= 0 && kcpElapsedSec < sevenInchKcpUnackedGraceSec)
        case .h264UDP:
            guard hasVideoSocket else { return false }
            if !powerSavingEnabled { return true }
            if isConnected || portConflictDetected { return true }
            if let explicitGrace = inFiveInchGraceWindow {
                return explicitGrace
            }
            return elapsedSinceStartSec >= 0 && elapsedSinceStartSec < fiveInchStartupGraceSec
        }
    }

    public static func recoveryCooldownSec(
        inStartupHandshake: Bool,
        consecutiveNoReplyRecoveries: Int
    ) -> Double {
        if inStartupHandshake { return 2.0 }
        switch consecutiveNoReplyRecoveries {
        case ...2: return 6.0
        case 3: return 15.0
        default: return 30.0
        }
    }

    /// Validates that a 4.3-inch UDP 5013 reply matches a recent, unconsumed probe sent in the current
    /// session and is not older than an already accepted reply (prevents duplicate/stale replays from
    /// opening the video gate or prolonging a timed-out session).
    public static func isValidFourThreeHeartbeatReply(
        sentAt: Double?,
        lastAcceptedSentAt: Double,
        now: Double
    ) -> Bool {
        guard let sentAt, sentAt.isFinite else { return false }
        return sentAt >= lastAcceptedSentAt && (now - sentAt) < jpegReplyTimeoutSec
    }

    /// Returns true only when the 4.3-inch dashboard has acknowledged a recent 5013 heartbeat within
    /// `jpegReplyTimeoutSec` and no model mismatch has been detected.
    public static func canSendFourThreeJpegFrame(
        lastHeartbeatReply: Double?,
        now: Double,
        unsupportedDashboardDetected: Bool
    ) -> Bool {
        guard !unsupportedDashboardDetected, let lastHeartbeatReply else { return false }
        return (now - lastHeartbeatReply) < jpegReplyTimeoutSec
    }

    /// Sends the 72-byte 4.3-inch RTCP SR+BYE teardown packet only when a live heartbeat session is active.
    public static func shouldSendFourThreeBye(
        lastHeartbeatReply: Double?,
        now: Double
    ) -> Bool {
        guard let lastHeartbeatReply else { return false }
        return (now - lastHeartbeatReply) < jpegReplyTimeoutSec
    }

    @discardableResult
    public func start(
        targetIP: String = "192.168.1.1",
        localIP: String? = nil,
        model: NinebotDashboardModel = .fiveInch,
        fps: Int = 15,
        bitrate: Int? = nil,
        videoPort: UInt16 = NinebotPacketizer.videoPort,
        controlPort: UInt16 = NinebotPacketizer.controlPort
    ) -> UInt64 {
        let clampedFps = max(8, min(model.maxFps, fps))
        if model.codec == .yadeaTCP {
            let (myGen, hadYadeaDemand): (UInt64, Bool) = lock.withLock {
                startGeneration &+= 1
                active = false
                let prev = _acceptsVideoFrames
                _acceptsVideoFrames = false
                usingZeeho = false
                usingYadea = true
                return (startGeneration, prev)
            }
            if hadYadeaDemand {
                notifyVideoDemand(false)
            }
            queue.async { [weak self] in
                self?.stopOnQueue(publishFinalStats: false)
            }
            zeehoStreamer.stop()
            yadeaStreamer.start(
                targetIP: targetIP,
                localIP: localIP,
                model: model,
                fps: clampedFps,
                bitrate: bitrate
            )
            return myGen
        }
        if model.codec == .h264ZeehoTCP {
            let (myGen, hadNinebotDemand): (UInt64, Bool) = lock.withLock {
                startGeneration &+= 1
                active = false
                let prev = _acceptsVideoFrames
                _acceptsVideoFrames = false
                usingZeeho = true
                return (startGeneration, prev)
            }
            if hadNinebotDemand {
                notifyVideoDemand(false)
            }
            queue.async { [weak self] in
                self?.stopOnQueue(publishFinalStats: false)
            }
            zeehoStreamer.start(
                targetIP: targetIP,
                localIP: localIP,
                model: model,
                fps: clampedFps,
                bitrate: bitrate
            )
            return myGen
        }

        let resolvedBitrate = bitrate ?? model.recommendedBitrate(forFps: clampedFps)
        let (myGen, wasZeeho): (UInt64, Bool) = lock.withLock {
            startGeneration &+= 1
            active = false
            let prev = usingZeeho
            usingZeeho = false
            usingYadea = false
            return (startGeneration, prev)
        }
        if wasZeeho {
            zeehoStreamer.stop()
        }
        yadeaStreamer.stop()
        queue.async { [weak self] in
            guard let self, self.lock.withLock({ self.startGeneration == myGen }) else { return }
            self.stopOnQueue(publishFinalStats: false)
            self.startOnQueue(
                expectedGen: myGen,
                targetIP: targetIP,
                localIP: localIP,
                model: model,
                fps: clampedFps,
                bitrate: resolvedBitrate,
                videoPort: videoPort,
                controlPort: controlPort
            )
        }
        return myGen
    }

    /// Updates encoder FPS & matched bitrate live while streaming without dropping the session.
    public func updateFps(_ fps: Int, bitrate: Int? = nil) {
        if lock.withLock({ usingZeeho }) {
            zeehoStreamer.updateFps(fps, bitrate: bitrate)
            return
        }
        if lock.withLock({ usingYadea }) {
            yadeaStreamer.updateFps(fps, bitrate: bitrate)
            return
        }
        queue.async { [weak self] in
            guard let self else { return }
            let clampedFps = max(8, min(self.activeModel.maxFps, fps))
            let resolvedBitrate = bitrate ?? self.activeModel.recommendedBitrate(forFps: clampedFps)
            guard self.targetFps != clampedFps || self.baseBitrate != resolvedBitrate else { return }
            self.targetFps = clampedFps
            self.baseBitrate = resolvedBitrate
            if self.activeModel.codec != .jpegUDP {
                self.congestionGovernor.reset(baseBitrate: max(450_000, resolvedBitrate))
                self.activeBitrate = self.congestionGovernor.effectiveBitrate
            } else {
                self.activeBitrate = 0
            }
            self.lock.withLock {
                self.currentStats.congestionLevel = 0
                self.currentStats.activeBitrateKbps = self.activeBitrate / 1000
            }
            if self.encoder != nil {
                self.encoder?.invalidate()
                self.encoder = nil
                self.lastKeyframeTime = -.infinity
                self.framesSinceLastKeyframe = 0
                self.lastEncodedFrameTime = -.infinity
                self.pendingLossRecoveryIDR = false
                self.consecutiveEncoderErrors = 0
                self.emitLog("推流参数已实时更新：\(clampedFps) FPS，\(resolvedBitrate / 1000) kbps")
            } else if self.activeModel.codec == .jpegUDP {
                self.emitLog("4.3 寸 JPEG 帧率上限已更新：\(clampedFps) FPS")
            }
            self.publishStats()
        }
    }

    public func stop() {
        let (wasZeeho, wasYadea, hadDemand): (Bool, Bool, Bool) = lock.withLock {
            startGeneration &+= 1
            active = false
            let prevZeeho = usingZeeho
            let prevYadea = usingYadea
            let prevDemand = prevYadea ? yadeaStreamer.acceptsVideoFrames
                : (prevZeeho ? zeehoStreamer.acceptsVideoFrames : _acceptsVideoFrames)
            _acceptsVideoFrames = false
            usingZeeho = false
            usingYadea = false
            return (prevZeeho, prevYadea, prevDemand)
        }
        if wasYadea {
            yadeaStreamer.stop()
            let stoppedStats = yadeaStreamer.stats
            lock.withLock { currentStats = stoppedStats }
            if hadDemand {
                notifyVideoDemand(false)
            }
            publishStats()
            return
        }
        if wasZeeho {
            zeehoStreamer.stop()
            let stoppedStats = zeehoStreamer.stats
            lock.withLock { currentStats = stoppedStats }
            if hadDemand {
                notifyVideoDemand(false)
            }
            publishStats()
            return
        }
        if hadDemand {
            notifyVideoDemand(false)
        }
        queue.async { [weak self] in
            self?.stopOnQueue(publishFinalStats: true)
        }
    }

    /// Submits a rendered BGRA pixel buffer using a latest-frame-wins policy.
    /// If the encoder/sender is still busy, older unencoded frames are replaced immediately
    /// so latency never accumulates in a FIFO backlog.
    public func submitFrame(_ pixelBuffer: CVPixelBuffer) {
        if lock.withLock({ usingZeeho }) {
            zeehoStreamer.submitFrame(pixelBuffer)
            return
        }
        if lock.withLock({ usingYadea }) {
            yadeaStreamer.submitFrame(pixelBuffer)
            return
        }
        let shouldDispatch: Bool = lock.withLock {
            guard active && _acceptsVideoFrames else { return false }
            if isProcessingFrame {
                if pendingFrame != nil { droppedStaleFrames += 1 }
                pendingFrame = pixelBuffer
                return false
            }
            isProcessingFrame = true
            pendingFrame = pixelBuffer
            return true
        }
        guard shouldDispatch else { return }
        queue.async { [weak self] in
            self?.drainFramesOnQueue()
        }
    }

    private func drainFramesOnQueue() {
        while true {
            let next: CVPixelBuffer? = lock.withLock {
                guard active, let frame = pendingFrame else {
                    pendingFrame = nil
                    isProcessingFrame = false
                    return nil
                }
                pendingFrame = nil
                return frame
            }
            guard let frame = next else { return }
            processFrameOnQueue(frame)
        }
    }

    /// Manual heartbeat tick (optional; the streamer already runs an independent 1s heartbeat timer).
    public func pollHeartbeat() {
        guard lock.withLock({ active && !usingZeeho && !usingYadea }) else { return }
        queue.async { [weak self] in
            self?.sendHeartbeatAndRefreshOnQueue(now: ProcessInfo.processInfo.systemUptime)
        }
    }

    /// Manually triggers an immediate socket rebuild to reclaim exclusive ports
    /// (for example right after the user swipes away the official app).
    public func retryExclusivePortRebind() {
        if lock.withLock({ usingZeeho }) {
            zeehoStreamer.retryNow()
            return
        }
        if lock.withLock({ usingYadea }) {
            yadeaStreamer.retryNow()
            return
        }
        guard lock.withLock({ active }) else { return }
        queue.async { [weak self] in
            guard let self else { return }
            self.attemptSocketRecoveryOnQueue(reason: "用户手动抢回 5012/5013 独占端口", at: ProcessInfo.processInfo.systemUptime, force: true)
        }
    }

    private func openSocketsOnQueue(
        targetIP: String,
        localIP: String?,
        videoPort: UInt16,
        controlPort: UInt16
    ) throws -> (resolvedLocal: String?, vSock: NinebotUDPSocket, cSock: NinebotUDPSocket, conflict: Bool, conflictMsg: String?) {
        let resolvedLocal = localIP ?? LocalNetworkAddress.wifiIPv4()
        let videoSendBuf: Int32 = activeModel.codec == .h264KCP ? (256 * 1024) : (64 * 1024)
        let vSock = try NinebotUDPSocket(
            localIP: resolvedLocal,
            localPort: videoPort,
            remoteIP: targetIP,
            remotePort: videoPort,
            allowEphemeralFallback: true,
            sendBufferSize: videoSendBuf
        )
        let cSock: NinebotUDPSocket
        do {
            cSock = try NinebotUDPSocket(
                localIP: resolvedLocal,
                localPort: controlPort,
                remoteIP: targetIP,
                remotePort: controlPort,
                allowEphemeralFallback: true
            )
        } catch {
            vSock.close()
            throw error
        }

        let conflict = vSock.fellBackToEphemeralPort || cSock.fellBackToEphemeralPort
        var conflictMsg: String?
        if conflict {
            var occupied: [String] = []
            if vSock.fellBackToEphemeralPort { occupied.append("\(videoPort)") }
            if cSock.fellBackToEphemeralPort { occupied.append("\(controlPort)") }
            conflictMsg = "检测到端口 \(occupied.joined(separator: "/")) 被占用（九号出行仍在后台），已临时改用随机端口 \(vSock.boundPort)/\(cSock.boundPort)；请上划彻底关闭「九号出行」后再抢回端口或重启投屏"
        }

        cSock.startReading(on: queue) { [weak self] packet, receivedAt in
            guard let self, self.lock.withLock({ self.active }), self.controlSocket === cSock else { return }
            self.handleControlPacketOnQueue(packet, at: receivedAt)
            self.refreshConnectionStateOnQueue(now: receivedAt)
        }
        vSock.startReading(on: queue) { [weak self] packet, receivedAt in
            guard let self, self.lock.withLock({ self.active }), self.videoSocket === vSock else { return }
            if self.activeModel.codec == .h264KCP {
                self.handleKCPVideoPacketOnQueue(packet, at: receivedAt)
            } else {
                self.handleControlPacketOnQueue(packet, at: receivedAt)
                self.refreshConnectionStateOnQueue(now: receivedAt)
            }
        }
        return (resolvedLocal, vSock, cSock, conflict, conflictMsg)
    }

    private func startOnQueue(
        expectedGen: UInt64,
        targetIP: String,
        localIP: String?,
        model: NinebotDashboardModel,
        fps: Int,
        bitrate: Int,
        videoPort: UInt16,
        controlPort: UInt16
    ) {
        guard lock.withLock({ startGeneration == expectedGen }) else { return }
        self.activeModel = model
        self.targetFps = max(8, min(model.maxFps, fps))
        self.baseBitrate = bitrate
        self.activeTargetIP = targetIP
        self.explicitLocalIP = localIP
        self.activeVideoPort = videoPort
        self.activeControlPort = controlPort
        self.congestionGovernor.reset(baseBitrate: max(450_000, bitrate))
        if model.codec != .jpegUDP {
            self.activeBitrate = self.congestionGovernor.effectiveBitrate
        } else {
            self.activeBitrate = 0
            self.jpegPacketizer = NinebotJPEGPacketizer()
        }
        self.kcpTimer?.cancel()
        self.kcpTimer = nil
        self.kcpSession = nil
        self.kcpAcknowledged = false
        self.kcpFirstFrameEnqueuedAt = nil
        self.kcpLastProbeWindowAt = -.infinity
        self.encoder?.invalidate()
        self.encoder = nil

        do {
            let opened = try openSocketsOnQueue(
                targetIP: targetIP,
                localIP: localIP,
                videoPort: videoPort,
                controlPort: controlPort
            )
            self.videoSocket = opened.vSock
            self.controlSocket = opened.cSock

            let now = ProcessInfo.processInfo.systemUptime
            startedAt = now
            fiveInchGraceUntil = now + Self.fiveInchStartupGraceSec
            // Match CarWithin: 4.3-inch JPEG heartbeat starts counter at 0 (UInt32.max &+ 1 == 0)
            heartbeatCounter = (model.codec == .jpegUDP) ? .max : 0
            heartbeatSentAt.removeAll(keepingCapacity: true)
            heartbeatPacer.reset()
            lastHeartbeatReply = nil
            lastAcceptedJpegHeartbeatSentAt = -.infinity
            smoothedRttMs = 0
            windowPeakRttMs = 0
            lastKeyframeTime = -.infinity
            framesSinceLastKeyframe = 0
            lastEncodedFrameTime = -.infinity
            pendingLossRecoveryIDR = false
            lastJpegSendTime = -.infinity
            lastJpegBackoffUntil = -.infinity
            lastJpegTimestampMs = 0
            consecutiveEncoderErrors = 0
            droppedStaleFrames = 0
            skippedCongestionFrames = 0
            dashboardLossReports = 0
            statsWindowStart = now
            lastSummaryLogTime = now
            lastTransientErrorLogTime = -.infinity
            lastNonTransientErrorLogTime = -.infinity
            lastLossLogTime = -.infinity
            lastUnknownControlLogTime = -.infinity
            unknownControlLogCount = 0
            loggedFirstFrame = false
            loggedNoReplyHint = false
            unsupportedDashboardDetected = false
            unsupportedDashboardMessage = nil
            suggestedDashboardModel = nil
            lastUnsupportedLogTime = -.infinity
            socketRecoveryCount = 0
            // Allow immediate first self-heal if iOS/BSD hits transient EPIPE/Broken pipe right on startup,
            // while keeping the 6.0s cooldown between subsequent rebuilds.
            lastSocketRecoveryTime = now - 5.5
            consecutiveLinkErrors = 0
            consecutiveNoReplyRecoveries = 0
            awaitingWiFiLink = false
            loggedFiveInchPowerPause = false
            windowFrames = 0
            windowBytes = 0

            lock.withLock {
                active = true
                currentStats = NinebotStreamStats(
                    isRunning: true,
                    isConnected: false,
                    statusText: opened.conflict ? "投屏通道被占用 · 正在等待仪表回应…" : "等待\(model.shortActionTitle)回应…",
                    dashboardModel: model,
                    suggestedDashboardModel: nil,
                    activeBitrateKbps: self.activeBitrate / 1000,
                    portConflictDetected: opened.conflict,
                    portConflictMessage: opened.conflictMsg,
                    unsupportedDashboardDetected: false,
                    unsupportedDashboardMessage: nil,
                    socketRecoveryCount: 0,
                    targetIP: targetIP,
                    localIP: opened.resolvedLocal ?? "auto"
                )
            }
            syncVideoDemandOnQueue(now: now)

            // Independent 1.0s heartbeat timer so RTT & keepalive run smoothly even while parked.
            rescheduleHeartbeatTimerOnQueue(initialDelaySec: 0.0)

            let allIPs = LocalNetworkAddress.allIPv4().joined(separator: ", ")
            let codecLabel: String
            switch model.codec {
            case .h264UDP: codecLabel = "H.264 Baseline · \(self.activeBitrate / 1000) kbps"
            case .jpegUDP: codecLabel = "JPEG q\(self.congestionGovernor.effectiveJpegQualityPercent) · 最高 \(self.targetFps) FPS"
            case .h264KCP: codecLabel = "H.264 Baseline 3.1 / KCP · \(self.activeBitrate / 1000) kbps"
            case .h264ZeehoTCP: codecLabel = "H.264 Baseline / PXC TCP · \(self.activeBitrate / 1000) kbps"
            case .yadeaTCP: codecLabel = "JPEG / 雅迪 TCP8888 + UDP8889 · \(self.targetFps) FPS"
            }
            emitLog("\(model.displayName)推流已启动：本地 \(opened.resolvedLocal ?? "auto"):\(opened.vSock.boundPort)/\(opened.cSock.boundPort) -> 仪表 \(targetIP) (UDP \(videoPort)/\(controlPort), \(model.width)×\(model.height) @ \(self.targetFps) FPS, \(codecLabel); 全部网卡 IP: \(allIPs.isEmpty ? "无" : allIPs))")
            if let conflictMsg = opened.conflictMsg {
                emitLog("⚠️ \(conflictMsg)")
            }
            publishStats()
        } catch {
            let errMsg = error.localizedDescription
            let stillCurrent = lock.withLock { startGeneration == expectedGen }
            guard stillCurrent else { return }
            emitLog("启动九号推流失败：\(errMsg)")
            lock.withLock {
                active = false
                currentStats.isRunning = false
                currentStats.isConnected = false
                currentStats.statusText = "推流失败：\(errMsg)"
            }
            publishStats()
            stopOnQueue(publishFinalStats: true)
            DispatchQueue.main.async { [weak self] in
                self?.onFatalStartFailure?(expectedGen, errMsg)
            }
        }
    }

    private func rescheduleHeartbeatTimerOnQueue(initialDelaySec: Double) {
        heartbeatTimer?.cancel()
        heartbeatTimer = nil
        guard lock.withLock({ active }) else { return }
        let delayMs = max(0, Int((initialDelaySec * 1000.0).rounded()))
        let hbTimer = DispatchSource.makeTimerSource(queue: queue)
        hbTimer.schedule(deadline: .now() + .milliseconds(delayMs), repeating: .seconds(1), leeway: .milliseconds(25))
        hbTimer.setEventHandler { [weak self] in
            guard let self else { return }
            self.sendHeartbeatAndRefreshOnQueue(now: ProcessInfo.processInfo.systemUptime)
        }
        heartbeatTimer = hbTimer
        hbTimer.resume()
    }

    private static func isSameSubnet24(_ ipA: String, _ ipB: String) -> Bool {
        let a = ipA.split(separator: ".")
        let b = ipB.split(separator: ".")
        guard a.count == 4, b.count == 4 else { return false }
        return a[0] == b[0] && a[1] == b[1] && a[2] == b[2]
    }

    private func currentReachableDashboardLocalIPv4() -> String? {
        if let explicitLocalIP { return explicitLocalIP }
        if activeTargetIP.hasPrefix("127.") { return "127.0.0.1" }
        if let wifi = LocalNetworkAddress.wifiIPv4() { return wifi }
        return LocalNetworkAddress.allIPv4().first(where: { Self.isSameSubnet24($0, activeTargetIP) })
    }

    private func enterAwaitingWiFiLinkOnQueue(reason: String, at now: Double) {
        let newlyEntered = !awaitingWiFiLink
        awaitingWiFiLink = true
        consecutiveLinkErrors = 0
        consecutiveNoReplyRecoveries = 0
        lastHeartbeatReply = nil
        lastAcceptedJpegHeartbeatSentAt = -.infinity
        heartbeatSentAt.removeAll(keepingCapacity: true)
        heartbeatPacer.reset()

        kcpTimer?.cancel()
        kcpTimer = nil
        kcpSession = nil
        kcpAcknowledged = false

        controlSocket?.close()
        videoSocket?.close()
        controlSocket = nil
        videoSocket = nil
        encoder?.invalidate()
        encoder = nil

        lock.withLock {
            currentStats.isConnected = false
            currentStats.localIP = "auto"
            currentStats.currentFps = 0
            currentStats.currentKbps = 0
            currentStats.statusText = "仪表 Wi-Fi 已断开，等待 Wi-Fi 重连…"
        }
        syncVideoDemandOnQueue(now: now)
        if newlyEntered {
            emitLog("⚠️ \(reason)（en0 已断开），已暂停视频发包并等待仪表 Wi-Fi 重连…")
        }
        publishStats()
    }

    private func attemptSocketRecoveryOnQueue(reason: String, at now: Double, force: Bool = false, bypassDebounce: Bool = false) {
        guard lock.withLock({ active }) else { return }
        let inStartupHandshake = (lastHeartbeatReply == nil && (now - startedAt) < 15.0)
        if force {
            if !bypassDebounce && (now - lastSocketRecoveryTime) < 1.5 {
                return
            }
        } else {
            let cooldown = Self.recoveryCooldownSec(
                inStartupHandshake: inStartupHandshake,
                consecutiveNoReplyRecoveries: consecutiveNoReplyRecoveries
            )
            guard !unsupportedDashboardDetected, (now - lastSocketRecoveryTime) >= cooldown else { return }
        }
        if !force &&
            explicitLocalIP == nil &&
            !activeTargetIP.hasPrefix("127.") &&
            currentReachableDashboardLocalIPv4() == nil {
            enterAwaitingWiFiLinkOnQueue(reason: reason, at: now)
            return
        }
        lastSocketRecoveryTime = now
        consecutiveLinkErrors = 0
        if !force {
            consecutiveNoReplyRecoveries += 1
        }
        let wasAwaitingLink = awaitingWiFiLink
        awaitingWiFiLink = false

        // Reset KCP on socket rebuild so next 24B heartbeat re-establishes cleanly
        kcpTimer?.cancel()
        kcpTimer = nil
        kcpSession = nil
        kcpAcknowledged = false

        // Close old sockets WITHOUT sending BYE so we never kick the dashboard out of projection mode.
        controlSocket?.close()
        videoSocket?.close()
        controlSocket = nil
        videoSocket = nil

        do {
            let opened = try openSocketsOnQueue(
                targetIP: activeTargetIP,
                localIP: explicitLocalIP,
                videoPort: activeVideoPort,
                controlPort: activeControlPort
            )
            self.videoSocket = opened.vSock
            self.controlSocket = opened.cSock
            self.socketRecoveryCount += 1
            self.lastKeyframeTime = -.infinity
            self.framesSinceLastKeyframe = 0
            self.heartbeatSentAt.removeAll(keepingCapacity: true)
            self.heartbeatPacer.clearInFlightHistory()
            if wasAwaitingLink || force {
                self.fiveInchGraceUntil = max(self.fiveInchGraceUntil, now + 4.0)
            }

            lock.withLock {
                currentStats.portConflictDetected = opened.conflict
                currentStats.portConflictMessage = opened.conflictMsg
                currentStats.socketRecoveryCount = socketRecoveryCount
                currentStats.localIP = opened.resolvedLocal ?? "auto"
            }

            // Respect 5013 heartbeat spacing & reschedule the 1s timer so recovery never double-sends inside 1 second.
            if heartbeatPacer.canSendImmediateRecovery(at: now) {
                heartbeatCounter &+= 1
                heartbeatSentAt[heartbeatCounter] = now
                let immediateHB = activeModel.codec == .jpegUDP
                    ? NinebotJPEGPacketizer.makeHeartbeat(counter: heartbeatCounter)
                    : NinebotPacketizer.makeHeartbeat(counter: heartbeatCounter)
                if (try? opened.cSock.send(immediateHB)) != nil {
                    heartbeatPacer.recordSent(at: now, counter: heartbeatCounter)
                }
                rescheduleHeartbeatTimerOnQueue(initialDelaySec: 1.0)
            } else {
                let nextDelay = max(0.2, heartbeatPacer.remainingDelayUntilNextSend(at: now) + 0.15)
                rescheduleHeartbeatTimerOnQueue(initialDelaySec: nextDelay)
            }

            let portState = opened.conflict
                ? "仍被占用，临时端口 \(opened.vSock.boundPort)/\(opened.cSock.boundPort)"
                : "已恢复独占 \(opened.vSock.boundPort)/\(opened.cSock.boundPort)"
            emitLog("🔄 自愈重建 UDP Socket（第 \(socketRecoveryCount) 次，原因：\(reason)）：本地 \(opened.resolvedLocal ?? "auto")，\(portState)")
            syncVideoDemandOnQueue(now: now)
            publishStats()
        } catch {
            emitLog("UDP Socket 自愈重建失败（\(reason)）：\(error.localizedDescription)")
            syncVideoDemandOnQueue(now: now)
        }
    }

    private func stopOnQueue(publishFinalStats: Bool = true) {
        heartbeatTimer?.cancel()
        heartbeatTimer = nil
        heartbeatPacer.reset()
        awaitingWiFiLink = false
        consecutiveNoReplyRecoveries = 0
        kcpTimer?.cancel()
        kcpTimer = nil
        kcpSession = nil
        kcpAcknowledged = false

        let finalSnap = lock.withLock { currentStats }
        let stopNow = ProcessInfo.processInfo.systemUptime
        if let cSock = controlSocket {
            if activeModel.codec == .jpegUDP {
                if Self.shouldSendFourThreeBye(lastHeartbeatReply: lastHeartbeatReply, now: stopNow) {
                    let unixMs = UInt64(Date().timeIntervalSince1970 * 1_000)
                    let bye = jpegPacketizer.makeBye(timestampMs: lastJpegTimestampMs, unixMilliseconds: unixMs)
                    try? cSock.send(bye)
                    emitLog("已发送 4.3 寸停止信号 (72B RTCP SR+BYE)，本次累计发送 \(finalSnap.framesSent) 帧 / \(finalSnap.packetsSent) 包 (\(finalSnap.bytesSent / 1024) KB)")
                } else {
                    emitLog("已停止 4.3 寸推流（未收到有效仪表心跳或已超时，未发送 BYE），本次累计发送 \(finalSnap.framesSent) 帧 / \(finalSnap.packetsSent) 包 (\(finalSnap.bytesSent / 1024) KB)")
                }
            } else {
                try? cSock.send(NinebotPacketizer.byePacket)
                emitLog("已发送停止信号 (BYE 80 cb 00 00)，本次累计发送 \(finalSnap.framesSent) 帧 / \(finalSnap.packetsSent) 包 (\(finalSnap.bytesSent / 1024) KB)，拥塞跳过 \(finalSnap.skippedCongestionFrames) 帧，仪表丢包报告 \(finalSnap.dashboardLossReports) 次")
            }
        }
        lastHeartbeatReply = nil
        lastAcceptedJpegHeartbeatSentAt = -.infinity
        heartbeatSentAt.removeAll(keepingCapacity: true)
        controlSocket?.close()
        videoSocket?.close()
        controlSocket = nil
        videoSocket = nil
        encoder?.invalidate()
        encoder = nil

        let demandCleared: Bool = lock.withLock {
            active = false
            pendingFrame = nil
            isProcessingFrame = false
            let prevDemand = _acceptsVideoFrames
            _acceptsVideoFrames = false
            guard !usingZeeho, !usingYadea else { return false }
            currentStats.isRunning = false
            currentStats.isConnected = false
            currentStats.currentFps = 0
            currentStats.currentKbps = 0
            currentStats.currentRttMs = 0
            currentStats.congestionLevel = 0
            currentStats.portConflictDetected = false
            currentStats.portConflictMessage = nil
            currentStats.unsupportedDashboardDetected = false
            currentStats.unsupportedDashboardMessage = nil
            currentStats.suggestedDashboardModel = nil
            if !currentStats.statusText.hasPrefix("推流失败") {
                currentStats.statusText = "已停止"
            }
            return prevDemand
        }
        if demandCleared {
            notifyVideoDemand(false)
        }
        if publishFinalStats {
            publishStats()
        }
    }

    private func sendHeartbeatAndRefreshOnQueue(now: Double) {
        guard lock.withLock({ active }) else { return }
        if awaitingWiFiLink {
            if let candidateWifi = currentReachableDashboardLocalIPv4() {
                emitLog("检测到本机 Wi-Fi 已恢复 (\(candidateWifi))，立即重建 UDP 通道恢复推流…")
                awaitingWiFiLink = false
                consecutiveNoReplyRecoveries = 0
                attemptSocketRecoveryOnQueue(
                    reason: "检测到本机 Wi-Fi 已恢复 (\(candidateWifi))",
                    at: now,
                    force: true,
                    bypassDebounce: true
                )
            }
            return
        }
        if controlSocket == nil {
            attemptSocketRecoveryOnQueue(reason: "控制通道 Socket 为空", at: now)
        }
        guard let controlSocket else {
            refreshConnectionStateOnQueue(now: now)
            return
        }

        if heartbeatPacer.consumePeriodicTick(at: now) {
            heartbeatCounter &+= 1
            heartbeatSentAt[heartbeatCounter] = now
            if heartbeatSentAt.count > 16 {
                let oldestAllowed = heartbeatCounter &- 16
                heartbeatSentAt = heartbeatSentAt.filter { heartbeatCounter &- $0.key <= 16 && $0.key != oldestAllowed }
            }
            do {
                let hbPacket = activeModel.codec == .jpegUDP
                    ? NinebotJPEGPacketizer.makeHeartbeat(counter: heartbeatCounter)
                    : NinebotPacketizer.makeHeartbeat(counter: heartbeatCounter)
                try controlSocket.send(hbPacket)
                heartbeatPacer.recordSent(at: now, counter: heartbeatCounter)
                consecutiveLinkErrors = 0
                let isFirst = (activeModel.codec == .jpegUDP && heartbeatCounter == 0) || (activeModel.codec != .jpegUDP && heartbeatCounter == 1)
                if isFirst {
                    emitLog("已发送首个 UDP 5013 心跳包（\(activeModel.shortBadge)，\(hbPacket.count)B，counter=\(heartbeatCounter)）")
                }
            } catch let err as NinebotUDPError where err.isLinkBroken {
                consecutiveLinkErrors += 1
                if now - lastTransientErrorLogTime >= 5.0 {
                    lastTransientErrorLogTime = now
                    emitLog("心跳链路受阻（\(err.localizedDescription)），准备自愈重连")
                }
                if consecutiveLinkErrors >= 3 {
                    attemptSocketRecoveryOnQueue(reason: "心跳连续 \(consecutiveLinkErrors) 次网卡/路由异常", at: now)
                }
            } catch let err as NinebotUDPError where err.isTransient {
                if now - lastTransientErrorLogTime >= 5.0 {
                    lastTransientErrorLogTime = now
                    emitLog("心跳暂时不可达（可能仪表未开投屏）：\(err.localizedDescription)")
                }
            } catch {
                if now - lastNonTransientErrorLogTime >= 5.0 {
                    lastNonTransientErrorLogTime = now
                    emitLog("心跳发送异常：\(error.localizedDescription)")
                }
            }
        }

        refreshConnectionStateOnQueue(now: now)
        evaluateProactiveRecoveryOnQueue(now: now)
    }

    private func handleKCPVideoPacketOnQueue(_ packet: Data, at now: Double) {
        guard let kcp = kcpSession, packet.count <= NinebotKCP.mtu else { return }
        let acked = kcp.input(packet, at: now)
        if let resync = kcp.consumePendingResync() {
            lastKeyframeTime = -.infinity
            framesSinceLastKeyframe = 0
            pendingLossRecoveryIDR = false
            if now - kcpRapidResyncWindowStart > 3.0 {
                kcpRapidResyncWindowStart = now
                kcpRapidResyncCount = 1
            } else {
                kcpRapidResyncCount += 1
            }
            if kcpRapidResyncCount <= 3 {
                emitLog("⚠️ 检测到 7 寸 KCP 对端序号领先（本地 sn=\(resync.fromSn) < 仪表 rcv_nxt=\(resync.toUna)，rmtWnd=\(kcp.lastPeerWnd)），已自动对齐至 \(resync.toUna) 并重发关键帧")
            }
            if kcpRapidResyncCount >= 3 && (now - lastKcpConcurrentWarnTime) >= 10.0 {
                lastKcpConcurrentWarnTime = now
                emitLog("⚠️ 7 寸 KCP 对端序号持续自行增长（3 秒内对齐 \(kcpRapidResyncCount) 次），疑似另一路推流共用 conv=\(kcp.conversation)（如「九号出行」仍在后台投屏），两路并发会破坏 KCP 视频流；请彻底划掉九号出行后台或改用 BLE 开屏")
            }
        }
        if acked, !kcpAcknowledged {
            kcpAcknowledged = true
            emitLog("九号 7 寸仪表已确认收到 KCP 视频数据 (conv=\(kcp.conversation), cmd=\(kcp.lastPeerCmd), sn=\(kcp.lastPeerSn), una=\(kcp.lastPeerUna), rmtWnd=\(kcp.lastPeerWnd))")
            refreshConnectionStateOnQueue(now: now)
        }
    }

    private func ensureKCPSessionOnQueue(conversation: UInt32, at now: Double) {
        if let existing = kcpSession, existing.conversation == conversation { return }
        kcpTimer?.cancel()
        kcpTimer = nil
        kcpAcknowledged = false
        kcpSessionStartedAt = now
        kcpFirstFrameEnqueuedAt = nil
        kcpLastProbeWindowAt = -.infinity
        kcpRapidResyncWindowStart = -.infinity
        kcpRapidResyncCount = 0
        lastKcpConcurrentWarnTime = -.infinity
        // Force a fresh IDR keyframe on the new KCP session and discard any stale queued frame.
        lock.withLock { pendingFrame = nil }
        lastKeyframeTime = -.infinity
        framesSinceLastKeyframe = 0
        pendingLossRecoveryIDR = true

        let session = NinebotKCP(conversation: conversation) { [weak self] datagram in
            guard let self, let vSock = self.videoSocket, self.lock.withLock({ self.active }) else { return }
            do {
                try vSock.send(datagram)
                self.consecutiveLinkErrors = 0
            } catch let err as NinebotUDPError where err.isLinkBroken {
                self.consecutiveLinkErrors += 1
                if self.consecutiveLinkErrors >= 3 {
                    self.attemptSocketRecoveryOnQueue(reason: "7 寸 KCP 连续网卡/路由异常", at: ProcessInfo.processInfo.systemUptime)
                }
            } catch {
                // Transient backpressure handled natively by KCP retransmission
            }
        }
        session.update(at: now)
        self.kcpSession = session

        let timer = DispatchSource.makeTimerSource(queue: queue)
        timer.schedule(deadline: .now() + .milliseconds(10), repeating: .milliseconds(10), leeway: .milliseconds(2))
        timer.setEventHandler { [weak self] in
            guard let self, self.lock.withLock({ self.active }), let kcp = self.kcpSession else { return }
            let ts = ProcessInfo.processInfo.systemUptime
            if kcp.update(at: ts) {
                self.emitLog("⚠️ 九号 7 寸 KCP 8 秒内未收到数据确认，正在重置 KCP 会话等待重连…")
                self.kcpTimer?.cancel()
                self.kcpTimer = nil
                self.kcpSession = nil
                self.kcpAcknowledged = false
                self.kcpFirstFrameEnqueuedAt = nil
                self.kcpLastProbeWindowAt = -.infinity
                self.lastKeyframeTime = -.infinity
                self.refreshConnectionStateOnQueue(now: ts)
            }
        }
        self.kcpTimer = timer
        timer.resume()
        emitLog("九号 7 寸已协商 KCP 会话号：\(conversation)（MTU 1400 / nodelay / wnd 256）")
        syncVideoDemandOnQueue(now: now)
    }

    private func evaluateProactiveRecoveryOnQueue(now: Double) {
        guard !unsupportedDashboardDetected && !awaitingWiFiLink else { return }
        let latestWifi = currentReachableDashboardLocalIPv4()
        let (curLocal, hasConflict) = lock.withLock { (currentStats.localIP, currentStats.portConflictDetected) }
        let disconnected4s = (lastHeartbeatReply != nil && (now - lastHeartbeatReply!) >= 4.0)
        let disconnected8s = (lastHeartbeatReply != nil && (now - lastHeartbeatReply!) >= 8.0) ||
            (lastHeartbeatReply == nil && (now - startedAt) >= 8.0)

        // Immediately bypass stepped cooldown when Wi-Fi/target-subnet IP comes back or changes while disconnected.
        if let latestWifi, latestWifi != curLocal, (disconnected4s || lastHeartbeatReply == nil), (now - lastSocketRecoveryTime) >= 2.0 {
            consecutiveNoReplyRecoveries = 0
            attemptSocketRecoveryOnQueue(
                reason: "检测到本机 Wi-Fi IP 变化 (\(curLocal) -> \(latestWifi))",
                at: now,
                force: true
            )
            return
        }

        // Pause blind video transmission & socket rebuild loops whenever Wi-Fi & target-subnet interfaces disappear completely.
        if explicitLocalIP == nil && !activeTargetIP.hasPrefix("127.") && latestWifi == nil && (disconnected4s || disconnected8s) {
            enterAwaitingWiFiLinkOnQueue(reason: "仪表 Wi-Fi 已断开", at: now)
            return
        }

        guard disconnected8s else { return }
        let inStartupHandshake = (lastHeartbeatReply == nil && (now - startedAt) < 15.0)
        let cooldown = Self.recoveryCooldownSec(
            inStartupHandshake: inStartupHandshake,
            consecutiveNoReplyRecoveries: consecutiveNoReplyRecoveries
        )
        guard (now - lastSocketRecoveryTime) >= cooldown else { return }

        if let lastReply = lastHeartbeatReply, (now - lastReply) >= 8.0 {
            attemptSocketRecoveryOnQueue(reason: "心跳失联已满 \(Int(now - lastReply))s", at: now)
            return
        }
        if lastHeartbeatReply == nil, (now - startedAt) >= 8.0, hasConflict {
            attemptSocketRecoveryOnQueue(reason: "端口冲突且 8s 无回应，重试抢回 5012/5013", at: now)
        }
    }

    @discardableResult
    private func acceptHeartbeatReplyOnQueue(echoed: UInt32, byteCount: Int, at now: Double, note: String = "") -> Bool {
        guard heartbeatCounter &- echoed < 16 || echoed == 0 else { return false }
        let isFourThreeJpeg = (activeModel.codec == .jpegUDP)
        let matchedSentAt = heartbeatSentAt.removeValue(forKey: echoed)
        if isFourThreeJpeg {
            guard Self.isValidFourThreeHeartbeatReply(
                sentAt: matchedSentAt,
                lastAcceptedSentAt: lastAcceptedJpegHeartbeatSentAt,
                now: now
            ) else {
                return false
            }
        }
        consecutiveLinkErrors = 0
        consecutiveNoReplyRecoveries = 0
        awaitingWiFiLink = false
        if unsupportedDashboardDetected {
            unsupportedDashboardDetected = false
            unsupportedDashboardMessage = nil
            suggestedDashboardModel = nil
            lock.withLock {
                currentStats.unsupportedDashboardDetected = false
                currentStats.unsupportedDashboardMessage = nil
                currentStats.suggestedDashboardModel = nil
            }
        }
        let replyValidWindowSec = (!isFourThreeJpeg && heartbeatPacer.isDraining)
            ? Self.fiveInchVideoSilencePauseSec
            : Self.jpegReplyTimeoutSec
        let wasConnected = (lastHeartbeatReply != nil && now - lastHeartbeatReply! < replyValidWindowSec)
        if isFourThreeJpeg, let sentAt = matchedSentAt {
            lastAcceptedJpegHeartbeatSentAt = sentAt
            lastHeartbeatReply = sentAt
        } else {
            lastHeartbeatReply = now
        }
        var measuredRttMs: Double?
        var replyDecision: NinebotHeartbeatPacer.ReplyDecision?
        if let sentAt = matchedSentAt {
            let rawRttMs = max(0, (now - sentAt) * 1000.0)
            let decision = heartbeatPacer.recordReply(
                echoed: echoed,
                currentCounter: heartbeatCounter,
                rttMs: rawRttMs,
                at: now
            )
            let effectiveRttMs = decision.effectiveRttMs
            measuredRttMs = effectiveRttMs
            replyDecision = decision
            if decision.newlyPinnedPipelineLag {
                smoothedRttMs = effectiveRttMs
                windowPeakRttMs = effectiveRttMs
                emitLog(String(format: "ℹ️ 检测到仪表 5013 固定队列偏移（常驻 %d 包，实测无线 RTT %.1fms），已切换稳态保活", decision.pinnedPipelineLag, effectiveRttMs))
            } else if decision.snapSmoothedRtt {
                smoothedRttMs = effectiveRttMs
                windowPeakRttMs = effectiveRttMs
                emitLog(String(format: "✅ 仪表 5013 心跳队列已排空，RTT 恢复至 %.1fms", effectiveRttMs))
            } else {
                smoothedRttMs = smoothedRttMs == 0 ? effectiveRttMs : (smoothedRttMs * 0.65 + effectiveRttMs * 0.35)
                windowPeakRttMs = max(windowPeakRttMs, effectiveRttMs)
            }
            if decision.startedDrainSkipTicks > 0 {
                emitLog("⚠️ 检测到仪表 5013 心跳队列积压（落后 \(decision.lagPackets) 包，RTT \(Int(rawRttMs))ms），暂停发心跳 \(decision.startedDrainSkipTicks) 秒以排空车机缓冲")
            }
            lock.withLock { currentStats.currentRttMs = smoothedRttMs }
        }
        if !wasConnected {
            let rttNote = measuredRttMs.map { String(format: "，RTT %.1fms", $0) } ?? ""
            if isFourThreeJpeg {
                lastJpegSendTime = -.infinity
                emitLog("收到\(activeModel.shortActionTitle)心跳回应 (counter=\(echoed), \(byteCount)B\(rttNote)\(note))，开始发送 JPEG 画面")
            } else {
                emitLog("收到\(activeModel.shortActionTitle)心跳回应 (counter=\(echoed), \(byteCount)B\(rttNote)\(note))，立即发送关键帧")
                lastKeyframeTime = -.infinity
            }
        }
        if let rttMs = measuredRttMs,
           replyDecision?.feedCongestionGovernor != false,
           let adjustment = congestionGovernor.recordRtt(rttMs, at: now) {
            applyCongestionAdjustmentOnQueue(adjustment)
        }
        return true
    }

    private func reportModelMismatchOnQueue(detected: NinebotDashboardModel, byteCount: Int, at now: Double) {
        let hint = "检测到\(detected.shortActionTitle)，当前选择为「\(activeModel.shortBadge)」，请切换为「\(detected.displayName)」"
        unsupportedDashboardDetected = true
        unsupportedDashboardMessage = hint
        suggestedDashboardModel = detected
        lastHeartbeatReply = nil
        consecutiveLinkErrors = 0
        lock.withLock {
            currentStats.isConnected = false
            currentStats.unsupportedDashboardDetected = true
            currentStats.unsupportedDashboardMessage = hint
            currentStats.suggestedDashboardModel = detected
            currentStats.statusText = hint
        }
        if now - lastUnsupportedLogTime >= 10.0 {
            lastUnsupportedLogTime = now
            emitLog("⚠️ \(hint)")
        }
        syncVideoDemandOnQueue(now: now)
        publishStats()
    }

    private func handleControlPacketOnQueue(_ packet: Data, at now: Double) {
        switch NinebotPacketizer.parseControlMessage(packet) {
        case .heartbeatReply(let echoed, let byteCount):
            if activeModel == .sevenInch {
                reportModelMismatchOnQueue(detected: .fiveInch, byteCount: byteCount, at: now)
            } else {
                // Both 5-inch H.264 and 4.3-inch JPEG (per CarWithin) accept 20-byte RTCP pong
                acceptHeartbeatReplyOnQueue(echoed: echoed, byteCount: byteCount, at: now)
            }

        case .sevenInchHeartbeatReply(let echoed, let conversation, let byteCount):
            if activeModel == .sevenInch {
                let bytes = [UInt8](packet)
                let modeField: UInt32 = bytes.count >= 20
                    ? (UInt32(bytes[16]) | (UInt32(bytes[17]) << 8) | (UInt32(bytes[18]) << 16) | (UInt32(bytes[19]) << 24))
                    : 0
                let sevenReplyWindowSec = heartbeatPacer.isDraining ? Self.fiveInchVideoSilencePauseSec : 4.0
                let wasConnected = (lastHeartbeatReply != nil && now - lastHeartbeatReply! < sevenReplyWindowSec)
                let hexNote = !wasConnected
                    ? ", mode=\(modeField), hex=\(bytes.prefix(24).map { String(format: "%02x", $0) }.joined(separator: " "))"
                    : ""
                let accepted = acceptHeartbeatReplyOnQueue(echoed: echoed, byteCount: byteCount, at: now, note: ", conv=\(conversation)\(hexNote)")
                if accepted {
                    if !wasConnected && modeField != 2 {
                        emitLog("⚠️ 7 寸 24B 心跳 mode=\(modeField)（正常投屏态通常为 2）；若屏幕未切换，请先开本 App 投屏再开「九号出行」投屏导航并保持后台，或启用 BLE 开屏")
                    }
                    ensureKCPSessionOnQueue(conversation: conversation, at: now)
                }
            } else {
                reportModelMismatchOnQueue(detected: .sevenInch, byteCount: byteCount, at: now)
            }

        case .fourThreeHeartbeatReply(let echoed, let byteCount):
            if activeModel == .fourThreeInch {
                acceptHeartbeatReplyOnQueue(echoed: echoed, byteCount: byteCount, at: now)
            } else {
                reportModelMismatchOnQueue(detected: .fourThreeInch, byteCount: byteCount, at: now)
            }

        case .appLossReport(let value):
            dashboardLossReports += 1
            pendingLossRecoveryIDR = true
            let reportText = "仪表丢包报告 #\(value)"
            lock.withLock {
                currentStats.dashboardLossReports = dashboardLossReports
                currentStats.lastControlReport = reportText
            }
            if now - lastLossLogTime >= 5.0 {
                lastLossLogTime = now
                emitLog("收到仪表 5013 丢包报告 (value=\(value)，累计 \(dashboardLossReports) 次)")
            }
            if let adjustment = congestionGovernor.recordLossReport(at: now, detail: reportText) {
                applyCongestionAdjustmentOnQueue(adjustment)
            }

        case .appRequestFps(let fps):
            let reportText = "仪表请求帧率 \(fps) FPS"
            lock.withLock { currentStats.lastControlReport = reportText }
            emitLog("收到仪表 5013 请求帧率：\(fps) FPS（当前推流设定 \(targetFps) FPS）")

        case .appRequestBitrate(let bps):
            let reportText = "仪表请求码率 \(bps / 1000) kbps"
            lock.withLock { currentStats.lastControlReport = reportText }
            emitLog("收到仪表 5013 请求码率：\(bps / 1000) kbps")
            if let adjustment = congestionGovernor.applyDashboardBitrateRequest(Int(bps), at: now) {
                applyCongestionAdjustmentOnQueue(adjustment)
            }

        case .appModeChange(let mode):
            emitLog("收到仪表 5013 模式通知：mode=\(mode)")

        case .receiverReport(let fractionLost, let cumulativeLost):
            let pct = Int((Double(fractionLost) * 100.0 / 256.0).rounded())
            if now - lastLossLogTime >= 5.0 {
                lastLossLogTime = now
                emitLog("收到仪表 RTCP RR：丢包率 \(pct)%，累计丢包 \(cumulativeLost)")
            }
            if fractionLost >= 13 {
                dashboardLossReports += 1
                pendingLossRecoveryIDR = true
                lock.withLock {
                    currentStats.dashboardLossReports = dashboardLossReports
                    currentStats.lastControlReport = "RTCP 丢包率 \(pct)%"
                }
                if let adjustment = congestionGovernor.recordLossReport(at: now, detail: "RTCP 丢包 \(pct)%") {
                    applyCongestionAdjustmentOnQueue(adjustment)
                }
            }

        case .unknown(let length, let hexPreview):
            unknownControlLogCount += 1
            if unknownControlLogCount <= 5 || (now - lastUnknownControlLogTime) >= 15.0 {
                lastUnknownControlLogTime = now
                emitLog("收到未知 5013 报文 (\(length)B): \(hexPreview)")
            }
        }
    }

    private func applyCongestionAdjustmentOnQueue(_ adj: NinebotCongestionGovernor.Adjustment) {
        let drainNote = adj.drainingQueue ? "，开启隔帧排空仪表缓冲" : ""
        if activeModel.codec == .jpegUDP {
            lock.withLock {
                currentStats.congestionLevel = adj.level
            }
            emitLog("自适应流控调整：档位 \(adj.level) -> JPEG q\(congestionGovernor.effectiveJpegQualityPercent)\(drainNote)（\(adj.reason)）")
            publishStats()
            return
        }
        let prevBitrate = activeBitrate
        activeBitrate = adj.targetBitrate
        _ = encoder?.updateBitrate(adj.targetBitrate)
        if adj.targetBitrate > prevBitrate {
            // Immediately refresh with a crisp IDR at the higher bitrate so clarity snaps back at once.
            lastKeyframeTime = -.infinity
            framesSinceLastKeyframe = 0
            pendingLossRecoveryIDR = false
        }
        lock.withLock {
            currentStats.congestionLevel = adj.level
            currentStats.activeBitrateKbps = adj.targetBitrate / 1000
        }
        emitLog("自适应流控调整：档位 \(adj.level) -> \(adj.targetBitrate / 1000) kbps\(drainNote)（\(adj.reason)）")
        publishStats()
    }

    private func shouldForceKeyframeOnQueue(at now: Double) -> Bool {
        if !lastKeyframeTime.isFinite {
            return true
        }
        let elapsed = now - lastKeyframeTime
        if activeModel.codec == .h264KCP {
            // Fast 0.5s IDR during initial 3s handshake or loss recovery; steady-state 1.0s (>=2 P-frames)
            // keeps 1024x600 KCP recovery snappy without saturating 2.4 GHz link with back-to-back IDRs.
            if !kcpAcknowledged || (now - kcpSessionStartedAt) < 3.0 || pendingLossRecoveryIDR {
                return elapsed >= 0.5
            }
            return elapsed >= 1.0 && framesSinceLastKeyframe >= 2
        }
        if pendingLossRecoveryIDR && elapsed >= 0.8 {
            return true
        }
        // Normal 1.5s IDR cadence + at least 3 intervening P-frames so 2 FPS standstill keepalive
        // never degrades into 100% all-intra low-budget keyframes and always refines crisp HUD text.
        return elapsed >= 1.5 && framesSinceLastKeyframe >= 3
    }

    private func refreshConnectionStateOnQueue(now: Double) {
        let replyValidWindowSec = (activeModel.codec != .jpegUDP && heartbeatPacer.isDraining)
            ? Self.fiveInchVideoSilencePauseSec
            : 4.0
        let connected = !unsupportedDashboardDetected && (lastHeartbeatReply != nil && now - lastHeartbeatReply! < replyValidWindowSec)
        var shouldPublish = false
        var heartbeatJustLost = false
        lock.withLock {
            if currentStats.isConnected && !connected {
                heartbeatJustLost = true
            }
            let newStatus: String
            if unsupportedDashboardDetected {
                newStatus = unsupportedDashboardMessage ?? "仪表尺寸不匹配"
            } else if connected {
                if currentStats.portConflictDetected {
                    newStatus = "投屏通道被占用 · 可能黑屏或卡顿（请关闭九号出行）"
                } else if activeModel.codec == .h264KCP && !kcpAcknowledged {
                    newStatus = currentStats.framesSent > 0 ? "7 寸已回应 · 正在同步画面…" : "7 寸已回应 · 准备画面…"
                } else if activeModel.codec == .jpegUDP {
                    newStatus = currentStats.framesSent > 0 ? "4.3 寸已回应 · 已发送画面（需仪表在投屏页）" : "4.3 寸已回应 · 准备画面"
                } else {
                    newStatus = currentStats.framesSent > 0 ? "\(activeModel.shortBadge)仪表已回应 · 正在推流" : "\(activeModel.shortBadge)仪表已回应 · 准备画面"
                }
            } else if now - startedAt > 4.0 {
                newStatus = currentStats.portConflictDetected
                    ? "投屏通道被占用 · 请划掉九号出行后点击重连"
                    : "未收到仪表回应，正在自动重连并检查 Wi-Fi"
            } else {
                newStatus = currentStats.portConflictDetected ? "投屏通道被占用 · 正在等待仪表回应…" : "等待九号仪表回应…"
            }
            if currentStats.isConnected != connected || currentStats.statusText != newStatus {
                currentStats.isConnected = connected
                currentStats.statusText = newStatus
                shouldPublish = true
            }
        }
        if heartbeatJustLost && !unsupportedDashboardDetected {
            if activeModel.codec == .jpegUDP {
                emitLog("超过 4 秒未收到 4.3 寸仪表心跳回应，已暂停发送 JPEG 画面（8 秒无回应将自动重建 UDP Socket 重连…）")
            } else {
                emitLog("超过 4 秒未收到仪表心跳回应，8 秒无回应将自动重建 UDP Socket 重连…")
            }
        } else if !connected && !unsupportedDashboardDetected && !loggedNoReplyHint && now - startedAt > 5.0 {
            loggedNoReplyHint = true
            let s = lock.withLock { currentStats }
            emitLog("5 秒仍未收到仪表回应：请确认 iPhone 已连上九号仪表 Wi-Fi、仪表处于投屏状态，且目标 IP=\(s.targetIP)（当前本机=\(s.localIP)）")
        }
        syncVideoDemandOnQueue(now: now)
        if shouldPublish { publishStats() }
    }

    private func syncVideoDemandOnQueue(now: Double) {
        let isActive = lock.withLock { active && !usingZeeho && !usingYadea }
        let isFourThree = activeModel.codec == .jpegUDP
        let isConnectedNow: Bool
        if isFourThree {
            isConnectedNow = Self.canSendFourThreeJpegFrame(
                lastHeartbeatReply: lastHeartbeatReply,
                now: now,
                unsupportedDashboardDetected: unsupportedDashboardDetected
            )
        } else if activeModel.codec == .h264UDP {
            isConnectedNow = !unsupportedDashboardDetected && (lastHeartbeatReply != nil && (now - lastHeartbeatReply!) < Self.fiveInchVideoSilencePauseSec)
        } else {
            isConnectedNow = !unsupportedDashboardDetected && (lastHeartbeatReply != nil && (now - lastHeartbeatReply!) < 4.0)
        }
        let (hasConflict, isPowerSaving) = lock.withLock { (currentStats.portConflictDetected, powerSavingEnabled) }
        var kcpElapsedForGate = 0.0
        if activeModel.codec == .h264KCP, kcpSession != nil, !kcpAcknowledged {
            if let firstAt = kcpFirstFrameEnqueuedAt {
                let windowStart = max(firstAt, kcpLastProbeWindowAt)
                if (now - windowStart) >= 6.0 {
                    // Re-open a brief IDR probe window every 6s so an unacked KCP session
                    // with an empty send queue never stalls permanently in black screen.
                    kcpLastProbeWindowAt = now
                    lastKeyframeTime = -.infinity
                    framesSinceLastKeyframe = 0
                    pendingLossRecoveryIDR = true
                    kcpElapsedForGate = 0.0
                } else {
                    kcpElapsedForGate = max(0.0, now - windowStart)
                }
            } else {
                // Keep demand open until at least one IDR frame is actually enqueued into KCP.
                kcpElapsedForGate = 0.0
            }
        }
        let next = Self.shouldAcceptVideoFrame(
            active: isActive,
            codec: activeModel.codec,
            awaitingLink: awaitingWiFiLink,
            unsupportedDashboardDetected: unsupportedDashboardDetected,
            isConnected: isConnectedNow,
            portConflictDetected: hasConflict,
            powerSavingEnabled: isPowerSaving,
            elapsedSinceStartSec: now - startedAt,
            hasKcpSession: kcpSession != nil,
            hasVideoSocket: videoSocket != nil,
            inFiveInchGraceWindow: now < fiveInchGraceUntil,
            kcpAcknowledged: kcpAcknowledged,
            kcpElapsedSec: kcpElapsedForGate
        )
        let prev = lock.withLock { () -> Bool in
            let old = _acceptsVideoFrames
            _acceptsVideoFrames = next
            if !next {
                pendingFrame = nil
            }
            return old
        }
        guard prev != next else { return }
        if !next {
            encoder?.invalidate()
            encoder = nil
            lastKeyframeTime = -.infinity
            framesSinceLastKeyframe = 0
            if isActive && activeModel.codec == .h264UDP && isPowerSaving && !awaitingWiFiLink && !unsupportedDashboardDetected && !loggedFiveInchPowerPause {
                loggedFiveInchPowerPause = true
                emitLog("⚡ 省电模式：未收到仪表 5013 心跳回应，已暂停视频渲染与 H.264 编码（继续 1Hz 心跳探活，收到回包立即恢复）")
            }
        } else {
            lastKeyframeTime = -.infinity
            framesSinceLastKeyframe = 0
            if loggedFiveInchPowerPause {
                loggedFiveInchPowerPause = false
                emitLog("⚡ 省电模式：仪表已就绪，已恢复视频渲染与 H.264 推流")
            }
        }
        notifyVideoDemand(next)
    }

    private func processFrameOnQueue(_ pixelBuffer: CVPixelBuffer) {
        guard !awaitingWiFiLink, !unsupportedDashboardDetected else { return }
        guard lock.withLock({ active && _acceptsVideoFrames }), let videoSocket else { return }
        let now = ProcessInfo.processInfo.systemUptime

        // 1. 4.3-inch JPEG/RTP path (480x272, <=10 FPS, 1400B chunks, SSRC)
        if activeModel.codec == .jpegUDP {
            processJPEGFrameOnQueue(pixelBuffer, videoSocket: videoSocket, now: now)
            return
        }

        // 2. 7-inch KCP gate: wait for negotiated conv & throttle under KCP backpressure
        if activeModel.codec == .h264KCP {
            guard let kcp = kcpSession, kcp.canAcceptFrame else { return }
        }

        // 1.5s IDR cadence + >=3 intervening P-frames prevents 2 FPS standstill keepalive from turning
        // into 100% low-budget keyframes, while explicit dashboard loss reports still trigger fast <=0.8s IDR.
        let forceIDR = shouldForceKeyframeOnQueue(at: now)
        if congestionGovernor.shouldSkipFrameForDrain(isKeyframe: forceIDR) {
            skippedCongestionFrames += 1
            lock.withLock { currentStats.skippedCongestionFrames = skippedCongestionFrames }
            return
        }

        let encodeBuffer: CVPixelBuffer
        if activeModel.width == Self.width && activeModel.height == Self.height {
            encodeBuffer = pixelBuffer
        } else {
            guard let scaled = frameScaler.scalePixelBuffer(pixelBuffer, toWidth: activeModel.width, height: activeModel.height) else {
                return
            }
            encodeBuffer = scaled
        }

        guard let encoded = encodeFrame(encodeBuffer, at: now, forceIDR: forceIDR) else { return }
        let tsMs = UInt32(truncatingIfNeeded: Int64(max(0, now - startedAt) * 1000.0))
        let maxRtpPayload = activeModel.codec == .h264KCP
            ? NinebotPacketizer.kcpMaxPayloadSize
            : NinebotPacketizer.maxPayloadSize
        let packets = packetizer.makeVideoPackets(
            annexB: encoded.annexB,
            timestampMs: tsMs,
            isKeyframe: encoded.isKeyframe,
            repeatKeyframe: false,
            maxPayloadSize: maxRtpPayload
        )

        var frameBytes: UInt64 = 0
        if activeModel.codec == .h264KCP {
            guard let kcp = kcpSession else { return }
            if !kcp.enqueueFrame(packets) {
                skippedCongestionFrames += 1
                lastKeyframeTime = -.infinity
                lock.withLock { currentStats.skippedCongestionFrames = skippedCongestionFrames }
                return
            }
            if kcpFirstFrameEnqueuedAt == nil {
                kcpFirstFrameEnqueuedAt = now
                kcpLastProbeWindowAt = now
            }
            kcp.flush(at: now)
            for packet in packets { frameBytes += UInt64(packet.count) }
            if encoded.isKeyframe {
                lastKeyframeTime = now
                framesSinceLastKeyframe = 0
                pendingLossRecoveryIDR = false
            } else {
                framesSinceLastKeyframe += 1
            }
            if !loggedFirstFrame {
                loggedFirstFrame = true
                let hasSPS = AnnexBConverter.containsNALType(7, in: encoded.annexB)
                let hasPPS = AnnexBConverter.containsNALType(8, in: encoded.annexB)
                emitLog("首帧 7 寸 H.264/KCP 已入队：\(activeModel.width)×\(activeModel.height)，\(encoded.annexB.count) 字节，\(packets.count) 个 RTP 包，SPS=\(hasSPS)，PPS=\(hasPPS)")
            }
            recordSentFrameMetricsOnQueue(packetCount: packets.count, frameBytes: frameBytes, now: now)
            return
        }

        do {
            for (index, packet) in packets.enumerated() {
                guard lock.withLock({ active }) else { return }
                try videoSocket.send(packet)
                frameBytes += UInt64(packet.count)
                // Keep small P-frames zero-sleep; pace larger multi-packet bursts (e.g. 8-14 packet IDRs)
                // over ~2 ms so the Ninebot embedded Wi-Fi RX FIFO never drops tail fragments.
                if packets.count > 4, index + 1 < packets.count, (index + 1).isMultiple(of: 2) {
                    usleep(450)
                }
            }
            consecutiveLinkErrors = 0
            if encoded.isKeyframe {
                lastKeyframeTime = now
                framesSinceLastKeyframe = 0
                pendingLossRecoveryIDR = false
            } else {
                framesSinceLastKeyframe += 1
            }
            if !loggedFirstFrame {
                loggedFirstFrame = true
                let hasSPS = AnnexBConverter.containsNALType(7, in: encoded.annexB)
                let hasPPS = AnnexBConverter.containsNALType(8, in: encoded.annexB)
                emitLog("首帧 H.264 已发出：\(activeModel.width)×\(activeModel.height)，\(encoded.annexB.count) 字节，\(packets.count) 个 UDP 包，关键帧=\(encoded.isKeyframe)，SPS=\(hasSPS)，PPS=\(hasPPS)")
            }
            recordSentFrameMetricsOnQueue(packetCount: packets.count, frameBytes: frameBytes, now: now)
        } catch let err as NinebotUDPError where err.isLinkBroken {
            consecutiveLinkErrors += 1
            if now - lastTransientErrorLogTime >= 5.0 {
                lastTransientErrorLogTime = now
                emitLog("视频 UDP 网卡/路由中断：\(err.localizedDescription)")
            }
            if consecutiveLinkErrors >= 3 {
                attemptSocketRecoveryOnQueue(reason: "视频通道连续 \(consecutiveLinkErrors) 次网卡/路由异常", at: now)
            }
        } catch let err as NinebotUDPError where err.isTransient {
            // Do not blindly force a huge IDR burst on transient socket congestion; let the 0.5s IDR cadence recover.
            if now - lastTransientErrorLogTime >= 5.0 {
                lastTransientErrorLogTime = now
                emitLog("视频 UDP 暂时发送受阻（等待下一关键帧自动恢复）：\(err.localizedDescription)")
            }
        } catch {
            if now - lastNonTransientErrorLogTime >= 5.0 {
                lastNonTransientErrorLogTime = now
                emitLog("视频发送失败：\(error.localizedDescription)")
            }
        }
    }

    private func processJPEGFrameOnQueue(_ pixelBuffer: CVPixelBuffer, videoSocket: NinebotUDPSocket, now: Double) {
        // 4.3-inch JPEG dashboards (e.g. 2026 MZ130 / N385) require a live 5013 heartbeat reply
        // before accepting UDP 5012 JPEG frames and must pause immediately on >=4s heartbeat loss.
        guard Self.canSendFourThreeJpegFrame(
            lastHeartbeatReply: lastHeartbeatReply,
            now: now,
            unsupportedDashboardDetected: unsupportedDashboardDetected
        ) else {
            return
        }
        if now < lastJpegBackoffUntil {
            return
        }
        let capFps = max(1, min(targetFps, activeModel.maxFps))
        let minInterval = 1.0 / Double(capFps)
        if (now - lastJpegSendTime) < (minInterval * 0.92) {
            return
        }
        if congestionGovernor.shouldSkipFrameForDrain(isKeyframe: false) {
            lastJpegSendTime = now
            skippedCongestionFrames += 1
            lock.withLock { currentStats.skippedCongestionFrames = skippedCongestionFrames }
            return
        }
        let jpegQuality = congestionGovernor.effectiveJpegQuality
        guard let jpeg = frameScaler.encodeScaledJPEG(
            from: pixelBuffer,
            width: activeModel.width,
            height: activeModel.height,
            quality: jpegQuality
        ) else {
            return
        }

        let tsMs = UInt32(truncatingIfNeeded: UInt64(Date().timeIntervalSince1970 * 1_000))
        let packets: [Data]
        do {
            packets = try jpegPacketizer.makeVideoPackets(jpeg: jpeg, timestampMs: tsMs)
        } catch {
            return
        }

        var frameBytes: UInt64 = 0
        do {
            for (index, packet) in packets.enumerated() {
                guard lock.withLock({ active }) else { return }
                try videoSocket.send(packet)
                frameBytes += UInt64(packet.count)
                // Pace multi-packet JPEG frames (~10-16 packets) gently so weak 4.3-inch embedded Wi-Fi
                // FIFOs and iOS send buffers don't overflow with ENOBUFS (errno 55).
                if packets.count > 4, index + 1 < packets.count, (index + 1).isMultiple(of: 2) {
                    usleep(350)
                }
            }
            consecutiveLinkErrors = 0
            lastJpegSendTime = now
            lastJpegTimestampMs = tsMs
            if !loggedFirstFrame {
                loggedFirstFrame = true
                emitLog("首帧 4.3 寸 JPEG 已发出：\(activeModel.width)×\(activeModel.height)，q\(Int((jpegQuality * 100.0).rounded()))，\(jpeg.count) 字节，\(packets.count) 个 UDP 包 (SSRC=0x\(String(format: "%08X", jpegPacketizer.ssrc)))")
            }
            recordSentFrameMetricsOnQueue(packetCount: packets.count, frameBytes: frameBytes, now: now)
        } catch let err as NinebotUDPError where err.isLinkBroken {
            consecutiveLinkErrors += 1
            if now - lastTransientErrorLogTime >= 5.0 {
                lastTransientErrorLogTime = now
                emitLog("4.3 寸 JPEG UDP 网卡/路由中断：\(err.localizedDescription)")
            }
            if consecutiveLinkErrors >= 3 {
                attemptSocketRecoveryOnQueue(reason: "4.3 寸视频通道连续 \(consecutiveLinkErrors) 次网卡/路由异常", at: now)
            }
        } catch let err as NinebotUDPError where err.isTransient {
            lastJpegBackoffUntil = now + 0.25
            if let adj = congestionGovernor.recordLossReport(at: now, detail: "发送缓冲拥塞") {
                applyCongestionAdjustmentOnQueue(adj)
            }
            if now - lastTransientErrorLogTime >= 5.0 {
                lastTransientErrorLogTime = now
                emitLog("4.3 寸 JPEG UDP 暂时发送受阻：\(err.localizedDescription)")
            }
        } catch {
            if now - lastNonTransientErrorLogTime >= 5.0 {
                lastNonTransientErrorLogTime = now
                emitLog("4.3 寸 JPEG 发送失败：\(error.localizedDescription)")
            }
        }
    }

    private func recordSentFrameMetricsOnQueue(packetCount: Int, frameBytes: UInt64, now: Double) {
        windowFrames += 1
        windowBytes += frameBytes
        let elapsed = now - statsWindowStart
        let shouldRefreshMetrics = elapsed >= 1.0
        var summaryLine: String?

        lock.withLock {
            currentStats.framesSent += 1
            currentStats.packetsSent += UInt64(packetCount)
            currentStats.bytesSent += frameBytes
            currentStats.droppedStaleFrames = droppedStaleFrames
            currentStats.skippedCongestionFrames = skippedCongestionFrames
            currentStats.dashboardLossReports = dashboardLossReports
            currentStats.congestionLevel = congestionGovernor.level
            currentStats.activeBitrateKbps = activeBitrate / 1000
            if shouldRefreshMetrics {
                currentStats.currentFps = Double(windowFrames) / elapsed
                currentStats.currentKbps = (Double(windowBytes) * 8.0 / 1000.0) / elapsed
                currentStats.currentRttMs = smoothedRttMs
                statsWindowStart = now
                windowFrames = 0
                windowBytes = 0
                if now - lastSummaryLogTime >= 30.0 {
                    lastSummaryLogTime = now
                    let peakRtt = windowPeakRttMs
                    windowPeakRttMs = smoothedRttMs
                    let portNote = currentStats.portConflictDetected ? "端口冲突" : "端口正常"
                    summaryLine = String(
                        format: "推流统计[%@]：%.1f FPS | %.0f kbps (上限%dk) | RTT %.1fms(峰值%.0fms) | 流控L%d | 丢旧帧 %llu / 排空跳过 %llu / 仪表丢包 %llu | %@ | 累计 %llu 帧 / %llu 包 | 心跳%@",
                        activeModel.shortBadge,
                        currentStats.currentFps,
                        currentStats.currentKbps,
                        currentStats.activeBitrateKbps,
                        currentStats.currentRttMs,
                        peakRtt,
                        currentStats.congestionLevel,
                        currentStats.droppedStaleFrames,
                        currentStats.skippedCongestionFrames,
                        currentStats.dashboardLossReports,
                        portNote,
                        currentStats.framesSent,
                        currentStats.packetsSent,
                        currentStats.isConnected ? "正常" : "未回应"
                    )
                }
            }
        }
        if let summaryLine { emitLog(summaryLine) }
        if shouldRefreshMetrics {
            publishStats()
        }
    }

    private func createH264EncoderOnQueue() throws -> NinebotH264Encoder {
        let profile: CFString = activeModel == .sevenInch
            ? kVTProfileLevel_H264_Baseline_3_1
            : kVTProfileLevel_H264_Baseline_AutoLevel
        let created = try NinebotH264Encoder(
            width: activeModel.width,
            height: activeModel.height,
            fps: targetFps,
            bitrate: max(450_000, activeBitrate),
            profileLevel: profile
        ) { [weak self] result in
            guard let self else { return }
            self.lock.withLock { self.latestEncoded = result }
        }
        lastKeyframeTime = -.infinity
        framesSinceLastKeyframe = 0
        lastEncodedFrameTime = -.infinity
        pendingLossRecoveryIDR = false
        return created
    }

    private func sessionInvalidationStatus(for error: Error) -> OSStatus? {
        switch error {
        case NinebotEncoderError.encodeFailed(let st), NinebotEncoderError.outputFailed(let st):
            if st == kVTInvalidSessionErr || st == kVTVideoEncoderMalfunctionErr {
                return st
            }
            return nil
        default:
            return nil
        }
    }

    private func encodeFrame(_ pixelBuffer: CVPixelBuffer, at now: Double, forceIDR: Bool) -> EncodedH264Frame? {
        var retriedInvalidStatus: OSStatus? = nil
        while true {
            do {
                if encoder == nil {
                    if retriedInvalidStatus == nil && consecutiveEncoderErrors > 1 && now - lastEncoderErrorTime < 0.5 {
                        return nil
                    }
                    encoder = try createH264EncoderOnQueue()
                }
                guard let encoder else { return nil }

                let needKeyframe = (retriedInvalidStatus != nil) || forceIDR || !lastKeyframeTime.isFinite
                let actualDurationSec: Double? = lastEncodedFrameTime.isFinite ? max(0.01, now - lastEncodedFrameTime) : nil
                try encoder.encode(
                    pixelBuffer,
                    pts: CMTime(seconds: max(0, now - startedAt), preferredTimescale: 1_000_000),
                    forceKeyframe: needKeyframe,
                    frameDurationSec: actualDurationSec
                )
                encoder.flush()

                let result = lock.withLock { () -> Result<EncodedH264Frame, Error>? in
                    defer { latestEncoded = nil }
                    return latestEncoded
                }
                let frame = try result?.get()
                if frame != nil {
                    consecutiveEncoderErrors = 0
                    lastEncodedFrameTime = now
                    if let st = retriedInvalidStatus, now - lastEncoderErrorTime > 3.0 {
                        emitLog("H.264 编码会话失效 (\(st))，已同帧重建并补发关键帧")
                        lastEncoderErrorTime = now
                    }
                }
                return frame
            } catch NinebotEncoderError.frameDropped {
                return nil
            } catch {
                encoder?.invalidate()
                encoder = nil
                lock.withLock { latestEncoded = nil }

                if retriedInvalidStatus == nil, let st = sessionInvalidationStatus(for: error) {
                    retriedInvalidStatus = st
                    continue
                }

                consecutiveEncoderErrors += 1
                if now - lastEncoderErrorTime > 3.0 {
                    emitLog("H.264 编码恢复：\(error.localizedDescription)")
                }
                lastEncoderErrorTime = now
                return nil
            }
        }
    }

    private func publishStats() {
        let snap = stats
        DispatchQueue.main.async { [weak self] in
            self?.onStats?(snap)
        }
    }

    private func emitLog(_ msg: String) {
        DispatchQueue.main.async { [weak self] in
            self?.onLog?(msg)
        }
    }

    private func notifyVideoDemand(_ accepts: Bool) {
        DispatchQueue.main.async { [weak self] in
            self?.onVideoDemandChanged?(accepts)
        }
    }
}
