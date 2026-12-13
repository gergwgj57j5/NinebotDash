// Copyright (c) 2026 Fancy (zyfzsi) <https://github.com/zyfzsi/NinebotDash>
// SPDX-License-Identifier: GPL-3.0-only
// Licensed under the GNU General Public License v3.0 with additional terms under Section 7 (see NOTICE).

import CoreVideo
import Darwin
import Foundation

/// 雅迪 TFT casting transport: TCP `8888` control channel + UDP `8889` JPEG frame bursts.
///
/// The dashboard answers the `start` frame with its own panel geometry, so the encoder is sized from the
/// negotiated reply (`800x384` on the 5-inch panel) instead of trusting the local model constants.
public final class YadeaStreamer: @unchecked Sendable {
    private let stateLock = NSLock()
    private let frameLock = NSLock()
    private let frameScaler = NinebotFrameScaler()

    private var generation: UInt64 = 0
    private var active = false
    private var activeModel: NinebotDashboardModel = .yadeaFiveInch
    private var targetFps: Int = 10
    private var currentStats = NinebotStreamStats()
    private var _acceptsVideoFrames = false

    private var latestFrame: CVPixelBuffer?
    private var latestFrameSerial: UInt64 = 0

    public var onStats: ((NinebotStreamStats) -> Void)?
    public var onLog: ((String) -> Void)?
    public var onVideoDemandChanged: ((Bool) -> Void)?

    public init() {}

    deinit {
        stop()
    }

    public var stats: NinebotStreamStats {
        stateLock.withLock { currentStats }
    }

    public var acceptsVideoFrames: Bool {
        stateLock.withLock { _acceptsVideoFrames }
    }

    // MARK: - Public API

    public func start(
        targetIP: String,
        localIP: String? = nil,
        model: NinebotDashboardModel = .yadeaFiveInch,
        fps: Int = 10,
        bitrate: Int? = nil
    ) {
        let clampedFps = max(5, min(model.maxFps, fps))
        let cleanedIP = targetIP.trimmingCharacters(in: .whitespacesAndNewlines)
        let resolvedIP = cleanedIP.isEmpty ? model.defaultIP : cleanedIP

        let myGen: UInt64
        let demandChanged: Bool
        stateLock.lock()
        generation &+= 1
        myGen = generation
        active = true
        activeModel = model
        targetFps = clampedFps
        demandChanged = _acceptsVideoFrames
        _acceptsVideoFrames = false
        currentStats = NinebotStreamStats(
            isRunning: true,
            isConnected: false,
            statusText: "正在连接雅迪仪表…",
            dashboardModel: model,
            activeBitrateKbps: 0,
            targetIP: resolvedIP,
            localIP: localIP ?? LocalNetworkAddress.wifiIPv4() ?? "auto"
        )
        stateLock.unlock()

        frameLock.lock()
        latestFrame = nil
        latestFrameSerial = 0
        frameLock.unlock()

        if demandChanged { onVideoDemandChanged?(false) }
        publishStats()

        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            self?.runLoop(generation: myGen, targetIP: resolvedIP, explicitLocalIP: localIP)
        }
    }

    public func updateFps(_ fps: Int, bitrate: Int? = nil) {
        let updated: Int? = stateLock.withLock {
            guard active else { return nil }
            let clamped = max(5, min(activeModel.maxFps, fps))
            guard targetFps != clamped else { return nil }
            targetFps = clamped
            return clamped
        }
        if let updated {
            emitLog("雅迪推流帧率已更新：\(updated) FPS")
            publishStats()
        }
    }

    public func submitFrame(_ pixelBuffer: CVPixelBuffer) {
        guard stateLock.withLock({ active }) else { return }
        frameLock.lock()
        latestFrame = pixelBuffer
        latestFrameSerial &+= 1
        frameLock.unlock()
    }

    public func retryNow() {
        // The control loop owns its sockets; a manual retry simply drops the current session.
        let socket = stateLock.withLock { controlSocket }
        socket?.close()
    }

    public func stop() {
        let socket: YadeaSocket?
        let demandChanged: Bool
        stateLock.lock()
        generation &+= 1
        active = false
        demandChanged = _acceptsVideoFrames
        _acceptsVideoFrames = false
        socket = controlSocket
        controlSocket = nil
        currentStats.isRunning = false
        currentStats.isConnected = false
        currentStats.currentFps = 0
        currentStats.currentKbps = 0
        if !currentStats.statusText.hasPrefix("雅迪投屏失败") {
            currentStats.statusText = "已停止"
        }
        stateLock.unlock()

        // Give the session loop a chance to push the `0x13` teardown frame and close the sockets itself.
        if let socket {
            DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + 0.5) {
                socket.close()
            }
        }
        frameLock.lock()
        latestFrame = nil
        frameLock.unlock()
        if demandChanged { onVideoDemandChanged?(false) }
        publishStats()
    }

    // MARK: - Session loop

    private var controlSocket: YadeaSocket?

    private func isCurrent(_ gen: UInt64) -> Bool {
        stateLock.withLock { active && generation == gen }
    }

    private func runLoop(generation gen: UInt64, targetIP: String, explicitLocalIP: String?) {
        var reconnects = 0
        var coldAttempts = 0
        var firstFrameAt: Double?
        while isCurrent(gen) {
            do {
                try sessionOnce(generation: gen, targetIP: targetIP, explicitLocalIP: explicitLocalIP, firstFrameAt: &firstFrameAt)
                break
            } catch {
                guard isCurrent(gen) else { break }
                let message = (error as? LocalizedError)?.errorDescription ?? "\(error)"
                let retryable = !(error is YadeaClosedError)
                let elapsed = firstFrameAt.map { ProcessInfo.processInfo.systemUptime - $0 } ?? 0
                if retryable, elapsed >= 3 {
                    // Mid-stream drop: a short reconnect is enough, the panel keeps its last picture.
                    if reconnects < 3 {
                        reconnects += 1
                        emitLog("雅迪自动重连 \(reconnects)/3 · \(message)")
                        Thread.sleep(forTimeInterval: Double(reconnects) * 0.4)
                        continue
                    }
                    fail("雅迪投屏失败 · \(message)")
                    break
                }
                if retryable, coldAttempts < 40 {
                    // Never streamed yet: the phone is most likely not on the dashboard hotspot, or the
                    // dashboard is still booting. Keep waiting for up to roughly a minute instead of
                    // giving up on the first timeout (the vendor app behaves the same way).
                    coldAttempts += 1
                    if coldAttempts == 1 || coldAttempts % 5 == 0 {
                        emitLog("雅迪等待仪表 \(coldAttempts)/40 · \(message)")
                    }
                    update(status: "等待仪表连接 · 确认 Wi-Fi 已连上仪表热点", connected: false)
                    Thread.sleep(forTimeInterval: 1.5)
                    continue
                }
                fail("雅迪投屏失败 · \(message)")
                break
            }
        }
    }

    private func sessionOnce(
        generation gen: UInt64,
        targetIP: String,
        explicitLocalIP: String?,
        firstFrameAt: inout Double?
    ) throws {
        let localIP = explicitLocalIP?.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty
            ?? LocalNetworkAddress.wifiIPv4()
            ?? "0.0.0.0"

        update(status: "TCP 建链", connected: false)
        let control = try YadeaSocket.tcpConnect(localIP: localIP, remoteIP: targetIP, port: YadeaProtocol.controlPort, timeout: 3.0)
        stateLock.withLock { controlSocket = control }
        defer {
            control.close()
            stateLock.withLock { if controlSocket === control { controlSocket = nil } }
        }
        guard isCurrent(gen) else { return }

        let video = try YadeaSocket.udpSocket(localIP: localIP, remoteIP: targetIP, port: YadeaProtocol.imagePort)
        defer { video.close() }

        try control.write(YadeaProtocol.startup())
        update(status: "已连接 TCP，等待仪表应答", connected: true)
        emitLog("雅迪控制 TCP \(YadeaProtocol.controlPort) · JPEG UDP \(YadeaProtocol.imagePort) · \(targetIP)")
        markAcceptsFrames(true)

        var reader = YadeaControlReader()
        var width = activeModel.width
        var height = activeModel.height
        var fps = max(5, targetFps)
        var negotiated = false
        var outputStarted = false
        let sessionStartedAt = ProcessInfo.processInfo.systemUptime
        var sequence: UInt32 = 0
        var lastEncodedSerial: UInt64 = 0
        var nextHeartbeatAt = ProcessInfo.processInfo.systemUptime + 1.0
        var nextFrameAt = 0.0
        var windowStart = ProcessInfo.processInfo.systemUptime
        var windowFrames = 0
        var windowBytes = 0
        var lastStatsAt = 0.0
        var rawChunksLogged = 0
        var receivedBytes = 0
        var loggedControlTypes: Set<UInt8> = []
        var lastEncodeMs = 0.0
        var lastEncodeLogAt = ProcessInfo.processInfo.systemUptime

        while isCurrent(gen) {
            let now = ProcessInfo.processInfo.systemUptime

            if let chunk = try control.readSome(max: 4096, timeout: 0.02) {
                if chunk.isEmpty {
                    emitLog("雅迪控制连接被仪表关闭（本次收到 \(receivedBytes) 字节上行数据）")
                    throw YadeaClosedError()
                }
                receivedBytes += chunk.count
                if rawChunksLogged < 3 {
                    rawChunksLogged += 1
                    let hex = chunk.prefix(24).map { String(format: "%02X", $0) }.joined(separator: " ")
                    emitLog("雅迪上行原始 \(chunk.count)B: \(hex)")
                }
                var sawReply = false
                for message in reader.accept(chunk) {
                    if message.type == YadeaProtocol.MessageType.navReply.rawValue, message.payload.count >= 8 {
                        let w = Int(message.payload.bigEndian16(at: 0))
                        let h = Int(message.payload.bigEndian16(at: 2))
                        if (320..<1921).contains(w), (160..<1081).contains(h) {
                            width = w
                            height = h
                        }
                        let reported = Int(message.payload[7])
                        fps = (1..<31).contains(reported) ? reported : max(5, targetFps)
                        if !negotiated {
                            negotiated = true
                            sawReply = true
                            emitLog("雅迪仪表已应答 · \(width)×\(height) · \(fps) FPS")
                            update(status: "仪表已应答，首帧尚未发出", connected: true)
                        }
                        outputStarted = true
                        nextHeartbeatAt = now
                    } else if message.type != YadeaProtocol.MessageType.navReply.rawValue {
                        if loggedControlTypes.insert(message.type).inserted {
                            emitLog("仪表上行 \(message.token)（类型 0x\(String(format: "%02X", message.type)) 不在已知列表，已忽略）")
                        }
                    }
                }
                if sawReply { publishStats() }
            }

            if now >= nextHeartbeatAt {
                try control.write(YadeaProtocol.heartbeat())
                nextHeartbeatAt = now + 1.0
            }

            let interval = 1.0 / Double(fps)
            if now >= nextFrameAt {
                nextFrameAt = now + interval
                frameLock.lock()
                let frame = latestFrame
                let serial = latestFrameSerial
                frameLock.unlock()
                if !outputStarted, now - sessionStartedAt >= 4.0 {
                    // The vendor app falls back to the configured geometry when the panel never answers.
                    outputStarted = true
                    emitLog("雅迪未收到应答，按默认参数 \(width)×\(height) · \(fps) FPS 试发")
                }
                if let frame, serial != lastEncodedSerial, outputStarted {
                    lastEncodedSerial = serial
                    if let jpeg = frameScaler.encodeScaledJPEG(
                        from: frame,
                        width: width,
                        height: height,
                        quality: 0.50
                    ) {
                        let encodeStart = ProcessInfo.processInfo.systemUptime
                        let packets = try YadeaProtocol.imageChunks(
                            jpeg: jpeg,
                            sequence: sequence,
                            timestampMs: UInt32(truncatingIfNeeded: Int(Date().timeIntervalSince1970 * 1000))
                        )
                        var sentBytes = 0
                        for (index, packet) in packets.enumerated() {
                            guard isCurrent(gen) else { return }
                            try video.write(packet)
                            sentBytes += packet.count
                            if jpeg.count > 28_680, index % 8 == 7 {
                                // Keep the 2.4 GHz airtime breathing like the vendor sender does.
                                usleep(500)
                            }
                        }
                        lastEncodeMs = (ProcessInfo.processInfo.systemUptime - encodeStart) * 1000
                        sequence &+= 1
                        windowFrames += 1
                        windowBytes += sentBytes
                        if firstFrameAt == nil {
                            firstFrameAt = now
                            emitLog("雅迪首帧已发送 · \(width)×\(height) · \(jpeg.count)B / \(packets.count) 包")
                        }
                    }
                }
            }

            if now - lastEncodeLogAt >= 5.0 {
                lastEncodeLogAt = now
                emitLog("雅迪编码耗时 \(Int(lastEncodeMs))ms · 当前 \(Int(fps)) FPS · 丢片 \(video.droppedDatagrams) 次")
            }

            if now - lastStatsAt >= 0.5 {
                lastStatsAt = now
                let elapsed = max(0.001, now - windowStart)
                let fpsValue = Double(windowFrames) / elapsed
                let kbps = Double(windowBytes * 8) / elapsed / 1000.0
                windowStart = now
                windowFrames = 0
                windowBytes = 0
                stateLock.lock()
                currentStats.currentFps = fpsValue
                currentStats.currentKbps = kbps
                currentStats.framesSent = UInt64(sequence)
                currentStats.isConnected = true
                currentStats.statusText = "雅迪 \(width)×\(height) · 已发 \(sequence) 帧"
                stateLock.unlock()
                publishStats()
            }
        }

        if isCurrent(gen) { return }
        try? control.write(YadeaProtocol.end())
    }

    // MARK: - Helpers

    private func fail(_ reason: String) {
        for line in reason.split(separator: "\n") {
            emitLog(String(line))
        }
        stateLock.lock()
        currentStats.statusText = reason.components(separatedBy: " · ").first ?? "雅迪投屏失败"
        currentStats.isConnected = false
        stateLock.unlock()
        markAcceptsFrames(false)
        publishStats()
    }

    private func update(status: String, connected: Bool) {
        stateLock.lock()
        currentStats.statusText = status
        currentStats.isConnected = connected
        stateLock.unlock()
        publishStats()
    }

    private func markAcceptsFrames(_ accepts: Bool) {
        let changed = stateLock.withLock { () -> Bool in
            guard _acceptsVideoFrames != accepts else { return false }
            _acceptsVideoFrames = accepts
            return true
        }
        if changed { onVideoDemandChanged?(accepts) }
    }

    private func publishStats() {
        let snapshot = stateLock.withLock { currentStats }
        onStats?(snapshot)
    }

    private func emitLog(_ message: String) {
        onLog?(message)
    }
}

private struct YadeaClosedError: LocalizedError {
    var errorDescription: String? { "仪表关闭了控制连接" }
}

private extension String {
    var nilIfEmpty: String? { isEmpty ? nil : self }
}

// MARK: - Sockets

/// Minimal blocking IPv4 socket with `poll(2)` based timeouts, shared by the TCP control and UDP image
/// channels. Each call duplicates nothing: the session loop is the only owner and serialises all I/O.
final class YadeaSocket: @unchecked Sendable {
    private var descriptor: Int32
    private let isDatagram: Bool

    private init(descriptor: Int32, isDatagram: Bool) {
        self.descriptor = descriptor
        self.isDatagram = isDatagram
    }

    deinit { close() }

    static func tcpConnect(localIP: String, remoteIP: String, port: UInt16, timeout: TimeInterval) throws -> YadeaSocket {
        let fd = socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else { throw YadeaProtocolError.connectFailed("创建 TCP", errno) }
        let sock = YadeaSocket(descriptor: fd, isDatagram: false)
        do {
            try sock.configure()
            // Non-blocking from the start so `connect` honours the 3s budget instead of the ~75s kernel default.
            sock.setNonBlocking()
            if let local = sock.address(ip: localIP, port: 0) {
                var addr = local
                let bound = withUnsafePointer(to: &addr) {
                    $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                        bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
                    }
                }
                if bound != 0, errno != EADDRINUSE {
                    throw YadeaProtocolError.connectFailed("绑定本机地址 \(localIP)", errno)
                }
            }
            guard var remote = sock.address(ip: remoteIP, port: port) else {
                throw YadeaProtocolError.connectFailed("解析仪表地址 \(remoteIP)", EINVAL)
            }
            let result = withUnsafePointer(to: &remote) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    Darwin.connect(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
                }
            }
            if result != 0 {
                guard errno == EINPROGRESS else {
                    throw YadeaProtocolError.connectFailed("连接 TCP\(port)", errno)
                }
                try sock.wait(events: Int16(POLLOUT), deadline: Date().addingTimeInterval(timeout), operation: "连接 TCP\(port)")
                var error: Int32 = 0
                var size = socklen_t(MemoryLayout<Int32>.size)
                guard getsockopt(fd, SOL_SOCKET, SO_ERROR, &error, &size) == 0, error == 0 else {
                    throw YadeaProtocolError.connectFailed("连接 TCP\(port)", error)
                }
            }
            sock.setNonBlocking()
            return sock
        } catch {
            sock.close()
            throw error
        }
    }

    static func udpSocket(localIP: String, remoteIP: String, port: UInt16) throws -> YadeaSocket {
        let fd = socket(AF_INET, SOCK_DGRAM, 0)
        guard fd >= 0 else { throw YadeaProtocolError.connectFailed("创建 UDP", errno) }
        let sock = YadeaSocket(descriptor: fd, isDatagram: true)
        do {
            try sock.configure()
            if var local = sock.address(ip: localIP, port: 0) {
                let bound = withUnsafePointer(to: &local) {
                    $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                        bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
                    }
                }
                if bound != 0, errno != EADDRINUSE {
                    throw YadeaProtocolError.connectFailed("绑定图片通道 \(localIP)", errno)
                }
            }
            guard var remote = sock.address(ip: remoteIP, port: port) else {
                throw YadeaProtocolError.connectFailed("解析仪表地址 \(remoteIP)", EINVAL)
            }
            let connected = withUnsafePointer(to: &remote) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    Darwin.connect(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
                }
            }
            guard connected == 0 else {
                throw YadeaProtocolError.connectFailed("UDP 目标 \(remoteIP):\(port)", errno)
            }
            sock.setNonBlocking()
            return sock
        } catch {
            sock.close()
            throw error
        }
    }

    func readSome(max: Int, timeout: TimeInterval) throws -> Data? {
        let fd = descriptor
        guard fd >= 0 else { throw YadeaClosedError() }
        try wait(events: Int16(POLLIN), deadline: Date().addingTimeInterval(timeout), operation: "接收仪表数据", quietTimeout: true)
        var buffer = [UInt8](repeating: 0, count: max)
        let received = buffer.withUnsafeMutableBytes { raw in
            recv(fd, raw.baseAddress, max, 0)
        }
        if received > 0 {
            return Data(buffer[0..<received])
        }
        if received == 0 { return Data() }
        if errno == EAGAIN || errno == EWOULDBLOCK || errno == EINTR { return nil }
        throw YadeaProtocolError.connectFailed("接收仪表数据", errno)
    }

    private(set) var droppedDatagrams = 0

    func write(_ data: Data) throws {
        let fd = descriptor
        guard fd >= 0 else { throw YadeaClosedError() }
        if isDatagram {
            let sent = data.withUnsafeBytes { raw in
                send(fd, raw.baseAddress, data.count, 0)
            }
            if sent < 0, errno != EAGAIN, errno != EWOULDBLOCK {
                // `ENOBUFS` (55) means the Wi-Fi driver momentarily refused the datagram — the vendor app
                // drops that slice and keeps going. Tearing the session down here would blank the panel.
                if errno == ENOBUFS {
                    droppedDatagrams &+= 1
                    return
                }
                throw YadeaProtocolError.connectFailed("发送图片分片", errno)
            }
            return
        }
        var offset = 0
        let bytes = [UInt8](data)
        while offset < bytes.count {
            try wait(events: Int16(POLLOUT), deadline: Date().addingTimeInterval(3.0), operation: "发送控制帧")
            let sent = bytes.withUnsafeBytes { raw -> Int in
                send(fd, raw.baseAddress!.advanced(by: offset), bytes.count - offset, 0)
            }
            if sent > 0 {
                offset += sent
                continue
            }
            if sent < 0, errno == EAGAIN || errno == EWOULDBLOCK || errno == EINTR { continue }
            throw YadeaClosedError()
        }
    }

    func close() {
        guard descriptor >= 0 else { return }
        shutdown(descriptor, SHUT_RDWR)
        Darwin.close(descriptor)
        descriptor = -1
    }

    // MARK: Internals

    private func configure() throws {
        var enabled: Int32 = 1
        setsockopt(descriptor, SOL_SOCKET, SO_NOSIGPIPE, &enabled, socklen_t(MemoryLayout<Int32>.size))
        setsockopt(descriptor, SOL_SOCKET, SO_REUSEADDR, &enabled, socklen_t(MemoryLayout<Int32>.size))
        if !isDatagram {
            setsockopt(descriptor, IPPROTO_TCP, TCP_NODELAY, &enabled, socklen_t(MemoryLayout<Int32>.size))
        }
    }

    private func setNonBlocking() {
        let flags = fcntl(descriptor, F_GETFL, 0)
        _ = fcntl(descriptor, F_SETFL, flags | O_NONBLOCK)
    }

    private func address(ip: String, port: UInt16) -> sockaddr_in? {
        var addr = sockaddr_in()
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = port.bigEndian
        guard inet_pton(AF_INET, ip, &addr.sin_addr) == 1 else { return nil }
        return addr
    }

    private func wait(
        events: Int16,
        deadline: Date,
        operation: String,
        quietTimeout: Bool = false
    ) throws {
        while true {
            let remaining = deadline.timeIntervalSinceNow
            if quietTimeout, remaining <= 0 { return }
            if !quietTimeout, remaining <= 0 {
                throw YadeaProtocolError.connectFailed(operation, ETIMEDOUT)
            }
            var descriptorSet = pollfd(fd: descriptor, events: events, revents: 0)
            let timeoutMs = Int32(max(0, min(50.0, remaining) * 1000))
            let ready = poll(&descriptorSet, 1, timeoutMs)
            if ready > 0 {
                if descriptorSet.revents & Int16(POLLNVAL) != 0 {
                    throw YadeaClosedError()
                }
                return
            }
            if ready < 0, errno != EINTR {
                throw YadeaProtocolError.connectFailed(operation, errno)
            }
        }
    }
}