// Copyright (c) 2026 Fancy (zyfzsi) <https://github.com/zyfzsi/NinebotDash>
// SPDX-License-Identifier: GPL-3.0-only
// Licensed under the GNU General Public License v3.0 with additional terms under Section 7 (see NOTICE).

import Darwin
import Foundation

public enum NinebotUDPError: LocalizedError {
    case invalidIPv4(String)
    case syscall(String, Int32)
    case shortSend(expected: Int, actual: Int)
    case closed

    public var isTransient: Bool {
        guard case .syscall(_, let code) = self else { return false }
        return code == EAGAIN
            || code == EWOULDBLOCK
            || code == ENOBUFS
            || code == EINTR
            || code == ECONNREFUSED
            || code == EHOSTUNREACH
            || code == ENETUNREACH
            || code == EHOSTDOWN
            || code == ENETDOWN
            || code == EADDRNOTAVAIL
            || code == EPIPE
    }

    /// True when the underlying network interface / route broke (e.g. Wi-Fi flickered or IP changed)
    /// and the connected UDP socket should be rebuilt on the refreshed interface.
    public var isLinkBroken: Bool {
        guard case .syscall(_, let code) = self else { return false }
        return code == EHOSTUNREACH
            || code == ENETUNREACH
            || code == EHOSTDOWN
            || code == ENETDOWN
            || code == EADDRNOTAVAIL
            || code == EPIPE
    }

    public var errorDescription: String? {
        switch self {
        case .invalidIPv4(let ip): return "无效的 IPv4 地址：\(ip)"
        case .syscall(let op, let code): return "\(op)失败：\(String(cString: strerror(code))) (errno \(code))"
        case .shortSend(let exp, let act): return "UDP 发送不完整（\(act)/\(exp) 字节）"
        case .closed: return "UDP Socket 已关闭"
        }
    }
}

/// Non-blocking connected POSIX UDP socket for Ninebot 5-inch dashboard video/control channels.
public final class NinebotUDPSocket {
    public let localPort: UInt16
    public let boundPort: UInt16
    public let remotePort: UInt16
    /// True if `localPort` was occupied (e.g. official Ninebot app still open in background)
    /// and the socket fell back to an OS-assigned ephemeral local port.
    public let fellBackToEphemeralPort: Bool

    private let lock = NSLock()
    private let sourceQueueKey = DispatchSpecificKey<Bool>()
    private var fd: Int32 = -1
    private var readSource: DispatchSourceRead?
    private var readQueue: DispatchQueue?
    private var closeSemaphore: DispatchSemaphore?

    public init(
        localIP: String?,
        localPort: UInt16,
        remoteIP: String,
        remotePort: UInt16,
        allowEphemeralFallback: Bool = false,
        sendBufferSize: Int32 = 64 * 1024
    ) throws {
        self.localPort = localPort
        self.remotePort = remotePort

        let sock = Darwin.socket(AF_INET, SOCK_DGRAM, 0)
        guard sock >= 0 else { throw NinebotUDPError.syscall("创建 UDP Socket", errno) }

        do {
            // Intentionally omit both SO_REUSEADDR and SO_REUSEPORT on UDP:
            // UDP has no TIME_WAIT state, and exclusive bind ensures we reliably detect EADDRINUSE
            // even if the official Ninebot app holds 0.0.0.0:5012/5013 while we bind en0.
            // Keep 5-inch send buffer compact (64 KB) to avoid bufferbloat; 7-inch KCP uses 256 KB (CarWithin).
            var sendBuf: Int32 = max(32 * 1024, sendBufferSize)
            _ = setsockopt(sock, SOL_SOCKET, SO_SNDBUF, &sendBuf, socklen_t(MemoryLayout<Int32>.size))
            var noSigPipe: Int32 = 1
            _ = setsockopt(sock, SOL_SOCKET, SO_NOSIGPIPE, &noSigPipe, socklen_t(MemoryLayout<Int32>.size))

            let bindIP = localIP ?? "0.0.0.0"
            var usedEphemeral = false

            var bindErr: Int32 = 0
            var bound = false
            let maxAttempts = (localPort != 0) ? 2 : 1
            for attempt in 0..<maxAttempts {
                var localAddr = try Self.makeAddr(ip: bindIP, port: localPort)
                let rc = withUnsafePointer(to: &localAddr) {
                    $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                        Darwin.bind(sock, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
                    }
                }
                if rc == 0 {
                    bound = true
                    break
                }
                bindErr = errno
                if bindErr == EADDRINUSE && attempt + 1 < maxAttempts {
                    usleep(50_000)
                } else {
                    break
                }
            }

            if !bound {
                if bindErr == EADDRINUSE && allowEphemeralFallback && localPort != 0 {
                    var fallbackAddr = try Self.makeAddr(ip: bindIP, port: 0)
                    let fbRc = withUnsafePointer(to: &fallbackAddr) {
                        $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                            Darwin.bind(sock, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
                        }
                    }
                    guard fbRc == 0 else {
                        throw NinebotUDPError.syscall("降级绑定 \(bindIP):0", errno)
                    }
                    usedEphemeral = true
                } else {
                    throw NinebotUDPError.syscall("绑定 \(bindIP):\(localPort)", bindErr)
                }
            }

            // Pin non-loopback sockets to the owning interface (e.g. Wi-Fi en0) so dual-homed iOS
            // (cellular + no-internet dashboard AP) does not route connected UDP into transient EPIPE.
            if let ip = localIP, let idx = Self.interfaceIndex(forIPv4: ip) {
                var ifIdx = idx
                _ = setsockopt(sock, IPPROTO_IP, IP_BOUND_IF, &ifIdx, socklen_t(MemoryLayout<UInt32>.size))
            }

            var remoteAddr = try Self.makeAddr(ip: remoteIP, port: remotePort)
            let connRes = withUnsafePointer(to: &remoteAddr) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    Darwin.connect(sock, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
                }
            }
            guard connRes == 0 else {
                throw NinebotUDPError.syscall("连接 \(remoteIP):\(remotePort)", errno)
            }

            let flags = fcntl(sock, F_GETFL, 0)
            if flags >= 0 {
                _ = fcntl(sock, F_SETFL, flags | O_NONBLOCK)
            }
            self.boundPort = Self.queryLocalPort(of: sock)
            self.fellBackToEphemeralPort = usedEphemeral
            self.fd = sock
        } catch {
            Darwin.close(sock)
            throw error
        }
    }

    deinit {
        close()
    }

    /// Installs an event-driven read handler on an internal high-priority I/O queue so incoming UDP
    /// packets (e.g., 5013 pong & RTCP feedback) are read and timestamped with sub-millisecond accuracy
    /// without waiting for video encoding, then delivered to `targetQueue`.
    public func startReading(on targetQueue: DispatchQueue, handler: @escaping (Data, Double) -> Void) {
        lock.lock()
        guard fd >= 0, readSource == nil else {
            lock.unlock()
            return
        }
        let capturedFD = fd
        let sQueue = DispatchQueue(label: "NinebotDash.udp.read.\(boundPort)", qos: .userInteractive)
        sQueue.setSpecific(key: sourceQueueKey, value: true)
        let sem = DispatchSemaphore(value: 0)
        let source = DispatchSource.makeReadSource(fileDescriptor: capturedFD, queue: sQueue)
        source.setEventHandler { [weak self] in
            guard let self else { return }
            var batch: [(Data, Double)] = []
            batch.reserveCapacity(4)
            for _ in 0..<16 {
                guard let pkt = try? self.receive() else { break }
                batch.append((pkt, ProcessInfo.processInfo.systemUptime))
            }
            guard !batch.isEmpty else { return }
            targetQueue.async {
                for (pkt, receivedAt) in batch {
                    handler(pkt, receivedAt)
                }
            }
        }
        source.setCancelHandler {
            Darwin.close(capturedFD)
            sem.signal()
        }
        readSource = source
        readQueue = sQueue
        closeSemaphore = sem
        lock.unlock()
        source.resume()
    }

    public func send(_ data: Data) throws {
        lock.lock()
        defer { lock.unlock() }
        guard fd >= 0 else { throw NinebotUDPError.closed }

        var attempt = 0
        while true {
            let (written, err): (Int, Int32) = data.withUnsafeBytes { raw in
                guard let base = raw.baseAddress else { return (0, 0) }
                let n = Darwin.send(fd, base, raw.count, 0)
                return (n, n < 0 ? errno : 0)
            }
            if written >= 0 {
                guard written == data.count else {
                    throw NinebotUDPError.shortSend(expected: data.count, actual: written)
                }
                return
            }
            let retryable = (err == EAGAIN || err == EWOULDBLOCK || err == ENOBUFS || err == EINTR)
            guard retryable, attempt < 2 else {
                throw NinebotUDPError.syscall("发送 UDP 数据", err)
            }
            attempt += 1
            usleep(500)
        }
    }

    public func receive() throws -> Data? {
        lock.lock()
        defer { lock.unlock() }
        guard fd >= 0 else { throw NinebotUDPError.closed }

        var buf = [UInt8](repeating: 0, count: 2048)
        let n = Darwin.recv(fd, &buf, buf.count, MSG_DONTWAIT)
        if n > 0 { return Data(buf.prefix(n)) }
        if n == 0 { return nil }
        let err = errno
        if err == EAGAIN || err == EWOULDBLOCK || err == EINTR || err == ECONNREFUSED {
            return nil
        }
        throw NinebotUDPError.syscall("接收 UDP 数据", err)
    }

    public func close() {
        lock.lock()
        let current = fd
        let source = readSource
        let sem = closeSemaphore
        fd = -1
        readSource = nil
        readQueue = nil
        closeSemaphore = nil
        lock.unlock()

        if let source {
            // Cancel handler owns Darwin.close(current) once kqueue detaches the descriptor.
            // Wait synchronously (when off the source queue) so the local UDP port is immediately free on return.
            source.cancel()
            if let sem, DispatchQueue.getSpecific(key: sourceQueueKey) != true {
                _ = sem.wait(timeout: .now() + 0.25)
            }
        } else if current >= 0 {
            Darwin.close(current)
        }
    }

    private static func queryLocalPort(of fd: Int32) -> UInt16 {
        var addr = sockaddr_in()
        var len = socklen_t(MemoryLayout<sockaddr_in>.size)
        let rc = withUnsafeMutablePointer(to: &addr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.getsockname(fd, $0, &len)
            }
        }
        guard rc == 0 else { return 0 }
        return UInt16(bigEndian: addr.sin_port)
    }

    private static func interfaceIndex(forIPv4 ip: String) -> UInt32? {
        guard !ip.isEmpty, ip != "0.0.0.0", ip != "127.0.0.1" else { return nil }
        var ifaddr: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&ifaddr) == 0, let first = ifaddr else { return nil }
        defer { freeifaddrs(first) }
        var ptr: UnsafeMutablePointer<ifaddrs>? = first
        while let current = ptr {
            defer { ptr = current.pointee.ifa_next }
            guard let addr = current.pointee.ifa_addr,
                  addr.pointee.sa_family == UInt8(AF_INET),
                  (current.pointee.ifa_flags & UInt32(IFF_UP)) != 0,
                  (current.pointee.ifa_flags & UInt32(IFF_LOOPBACK)) == 0 else { continue }
            var host = [CChar](repeating: 0, count: Int(NI_MAXHOST))
            if getnameinfo(addr, socklen_t(addr.pointee.sa_len), &host, socklen_t(host.count), nil, 0, NI_NUMERICHOST) == 0,
               String(cString: host) == ip {
                let idx = if_nametoindex(current.pointee.ifa_name)
                if idx > 0 { return idx }
            }
        }
        return nil
    }

    private static func makeAddr(ip: String, port: UInt16) throws -> sockaddr_in {
        var addr = sockaddr_in()
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = port.bigEndian
        guard inet_pton(AF_INET, ip, &addr.sin_addr) == 1 else {
            throw NinebotUDPError.invalidIPv4(ip)
        }
        return addr
    }
}

/// Result of matching local Wi-Fi (`en0`) IPv4 against known Ninebot dashboard subnets.
public struct DetectedDashboardWiFi: Equatable, Sendable {
    public let localIP: String
    public let gatewayIP: String
    /// True for unambiguous Ninebot dashboard subnets (`192.168.49.x` Wi-Fi Direct SoftAP, `192.168.169.x` 4.3" AP).
    /// False for `192.168.1.x` or custom `/24` subnets that may collide with a home router (so iOS verifies BLE vehicle connection first).
    public let isUnambiguousDashboardSubnet: Bool
    public let suggestedModel: NinebotDashboardModel?

    public init(
        localIP: String,
        gatewayIP: String,
        isUnambiguousDashboardSubnet: Bool,
        suggestedModel: NinebotDashboardModel? = nil
    ) {
        self.localIP = localIP
        self.gatewayIP = gatewayIP
        self.isUnambiguousDashboardSubnet = isUnambiguousDashboardSubnet
        self.suggestedModel = suggestedModel
    }

    public var sessionKey: String {
        "\(localIP)->\(gatewayIP)"
    }
}

/// Discovers local IPv4 addresses (prioritizing Wi-Fi en0).
public enum LocalNetworkAddress {
    public static func wifiIPv4() -> String? {
        allIPv4(interfaceFilter: "en0").first
    }

    /// `<wifi /24>.1` — the address a dashboard hotspot normally hands out for the panel itself.
    public static func gatewayCandidate(from ip: String) -> String? {
        let parts = ip.split(separator: ".")
        guard parts.count == 4 else { return nil }
        return "\(parts[0]).\(parts[1]).\(parts[2]).1"
    }

    /// Blocking TCP reachability probe with a short deadline; used to recognise a dashboard hotspot
    /// without relying on the SSID (which needs an entitlement and the location permission).
    public static func probeTCP(host: String, port: UInt16, timeout: TimeInterval = 0.6) -> Bool {
        let fd = socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else { return false }
        defer { close(fd) }
        var noPipe: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &noPipe, socklen_t(MemoryLayout<Int32>.size))
        let flags = fcntl(fd, F_GETFL, 0)
        _ = fcntl(fd, F_SETFL, flags | O_NONBLOCK)

        var addr = sockaddr_in()
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = port.bigEndian
        guard inet_pton(AF_INET, host, &addr.sin_addr) == 1 else { return false }

        let result = withUnsafePointer(to: &addr) { raw in
            raw.withMemoryRebound(to: sockaddr.self, capacity: 1) { sa in
                connect(fd, sa, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        if result == 0 { return true }
        guard errno == EINPROGRESS else { return false }

        var pfd = pollfd(fd: fd, events: Int16(POLLOUT), revents: 0)
        let ready = poll(&pfd, 1, Int32(timeout * 1000))
        guard ready > 0 else { return false }
        var soError: Int32 = 0
        var length = socklen_t(MemoryLayout<Int32>.size)
        guard getsockopt(fd, SOL_SOCKET, SO_ERROR, &soError, &length) == 0 else { return false }
        return soError == 0
    }

    /// Detects whether the current Wi-Fi IPv4 belongs to a Ninebot dashboard hotspot or Wi-Fi Direct SoftAP.
    public static func detectDashboardWiFi(
        wifiIP: String? = LocalNetworkAddress.wifiIPv4(),
        configuredTargetIP: String? = nil
    ) -> DetectedDashboardWiFi? {
        guard let ip = wifiIP?.trimmingCharacters(in: .whitespacesAndNewlines), !ip.isEmpty else {
            return nil
        }
        if ip.hasPrefix("192.168.49.") && ip != "192.168.49.1" {
            return DetectedDashboardWiFi(
                localIP: ip,
                gatewayIP: "192.168.49.1",
                isUnambiguousDashboardSubnet: true,
                suggestedModel: nil
            )
        }
        if ip.hasPrefix("192.168.169.") && ip != "192.168.169.1" {
            return DetectedDashboardWiFi(
                localIP: ip,
                gatewayIP: "192.168.169.1",
                isUnambiguousDashboardSubnet: true,
                suggestedModel: .fourThreeInch
            )
        }
        if ip.hasPrefix("192.168.1.") && ip != "192.168.1.1" {
            return DetectedDashboardWiFi(
                localIP: ip,
                gatewayIP: "192.168.1.1",
                isUnambiguousDashboardSubnet: false,
                suggestedModel: nil
            )
        }
        if let target = configuredTargetIP?.trimmingCharacters(in: .whitespacesAndNewlines),
           !target.isEmpty,
           ip != target {
            let ipParts = ip.split(separator: ".")
            let targetParts = target.split(separator: ".")
            if ipParts.count == 4, targetParts.count == 4,
               ipParts[0] == targetParts[0], ipParts[1] == targetParts[1], ipParts[2] == targetParts[2] {
                return DetectedDashboardWiFi(
                    localIP: ip,
                    gatewayIP: target,
                    isUnambiguousDashboardSubnet: false,
                    suggestedModel: nil
                )
            }
        }
        return nil
    }

    public static func preferredIPv4() -> String {
        if let wifi = wifiIPv4() { return wifi }
        return allIPv4(interfaceFilter: nil).first ?? "127.0.0.1"
    }

    public static func allIPv4(interfaceFilter: String? = nil) -> [String] {
        var ifaddr: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&ifaddr) == 0, let first = ifaddr else { return [] }
        defer { freeifaddrs(first) }

        var results: [String] = []
        var ptr: UnsafeMutablePointer<ifaddrs>? = first
        while let current = ptr {
            defer { ptr = current.pointee.ifa_next }
            let name = String(cString: current.pointee.ifa_name)
            guard interfaceFilter == nil || interfaceFilter == name else { continue }
            guard let addr = current.pointee.ifa_addr,
                  addr.pointee.sa_family == UInt8(AF_INET),
                  (current.pointee.ifa_flags & UInt32(IFF_UP)) != 0,
                  (current.pointee.ifa_flags & UInt32(IFF_LOOPBACK)) == 0 else { continue }

            var host = [CChar](repeating: 0, count: Int(NI_MAXHOST))
            if getnameinfo(addr, socklen_t(addr.pointee.sa_len), &host, socklen_t(host.count), nil, 0, NI_NUMERICHOST) == 0 {
                let ip = String(cString: host)
                if ip.hasPrefix("169.254.") || ip.hasPrefix("0.") { continue }
                if name == "en0" {
                    results.insert(ip, at: 0)
                } else {
                    results.append(ip)
                }
            }
        }
        return results
    }
}
