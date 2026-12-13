// Copyright (c) 2026 Fancy (zyfzsi) <https://github.com/zyfzsi/NinebotDash>
// SPDX-License-Identifier: GPL-3.0-only
// Licensed under the GNU General Public License v3.0 with additional terms under Section 7 (see NOTICE).

import Foundation

/// Wire protocol for Yadea (雅迪) TFT dashboards.
///
/// Transport layout (verified against the shipping YadaFlow implementation):
/// - TCP `8888`: control channel. The phone sends a `heartbeat` + `start` pair, the dashboard replies with
///   `navReply` (type `0x20`) carrying the panel geometry (`uint16 width`, `uint16 height`, …, `fps` at byte 7),
///   and keeps the link alive with key events the phone only has to log.
/// - UDP `8889`: one JPEG frame per chunk burst, each datagram a self-contained `image` frame (`0x1A`).
///
/// Every frame is `59 44 | u32 length | u8 type | u32 payloadLength | payload | u8 checksum | 4B 4A`
/// where `length = payloadLength + 8` and `checksum` is the 8-bit sum of every byte from the length field
/// up to (excluding) the checksum itself.
public enum YadeaProtocol {
    public static let controlPort: UInt16 = 8888
    public static let imagePort: UInt16 = 8889
    /// JPEG bytes per UDP datagram (1469-byte datagram payload, keeps the IP packet under a 1500-byte MTU).
    public static let chunkSize = 1434
    public static let maxJPEGBytes = 81_920
    public static let maxFrameBytes = 51_200

    public enum MessageType: UInt8 {
        case start = 0x10
        case end = 0x13
        case image = 0x1A
        case heartbeat = 0x1F
        case navReply = 0x20
    }

    private static let magic: (UInt8, UInt8) = (0x59, 0x44)   // "YD"
    private static let tail: (UInt8, UInt8) = (0x4B, 0x4A)    // "KJ"

    // MARK: - Frame builders

    public static func frame(type: MessageType, payload: Data = Data()) -> Data {
        var out = Data(capacity: payload.count + 15)
        out.append(magic.0)
        out.append(magic.1)
        out.appendBigEndian32(UInt32(payload.count + 8))
        out.append(type.rawValue)
        out.appendBigEndian32(UInt32(payload.count))
        out.append(payload)
        var checksum: UInt32 = 0
        for index in 2..<out.count {
            checksum &+= UInt32(out[index])
        }
        out.append(UInt8(truncatingIfNeeded: checksum))
        out.append(tail.0)
        out.append(tail.1)
        // The vendor app allocates `payload + 15` and ships the whole backing store, so every frame it puts
        // on the wire is one byte longer than the fields above. The dashboard's parser sizes frames from the
        // length field plus 7 (not 6), i.e. it waits for exactly this spare byte before dispatching.
        out.append(0x00)
        return out
    }

    /// `0x10` projection start with the fixed 8-byte capability block used by the vendor app.
    public static func start() -> Data {
        frame(type: .start, payload: Data([0x05, 0x9A, 0xF0, 0xFF, 0x00, 0x00, 0x05, 0x9A]))
    }

    /// `0x13` projection teardown, sent once when the user stops casting.
    public static func end() -> Data {
        frame(type: .end)
    }

    /// `0x1F` one-second keep-alive carrying the local wall clock (`YY%100 MM DD hh mm ss FF FF`).
    public static func heartbeat(date: Date = Date(), calendar: Calendar = .current) -> Data {
        let parts = calendar.dateComponents([.year, .month, .day, .hour, .minute, .second], from: date)
        let payload = Data([
            UInt8(truncatingIfNeeded: (parts.year ?? 2000) % 100),
            UInt8(truncatingIfNeeded: parts.month ?? 1),
            UInt8(truncatingIfNeeded: parts.day ?? 1),
            UInt8(truncatingIfNeeded: parts.hour ?? 0),
            UInt8(truncatingIfNeeded: parts.minute ?? 0),
            UInt8(truncatingIfNeeded: parts.second ?? 0),
            0xFF,
            0xFF
        ])
        return frame(type: .heartbeat, payload: payload)
    }

    /// `heartbeat + start`, written as a single TCP segment on connect (matches the vendor app).
    public static func startup(date: Date = Date(), calendar: Calendar = .current) -> Data {
        var out = heartbeat(date: date, calendar: calendar)
        out.append(start())
        return out
    }

    /// Splits one JPEG into `0x1A` datagrams: `u16 crc16 | u16 chunkLength | u32 sequence | u32 totalBytes
    /// | u32 offset | u32 timestampMs | jpeg[offset..<offset+chunkLength]`.
    public static func imageChunks(jpeg: Data, sequence: UInt32, timestampMs: UInt32) throws -> [Data] {
        guard !jpeg.isEmpty, jpeg.count <= maxJPEGBytes else {
            throw YadeaProtocolError.invalidJPEGLength
        }
        let crc = crc16(jpeg)
        var packets: [Data] = []
        packets.reserveCapacity((jpeg.count + chunkSize - 1) / chunkSize)
        var offset = 0
        while offset < jpeg.count {
            let length = min(chunkSize, jpeg.count - offset)
            var payload = Data(capacity: length + 20)
            payload.append(UInt8(truncatingIfNeeded: crc))
            payload.append(UInt8(truncatingIfNeeded: crc >> 8))
            payload.appendBigEndian16(UInt16(length))
            payload.appendBigEndian32(sequence)
            payload.appendBigEndian32(UInt32(jpeg.count))
            payload.appendBigEndian32(UInt32(offset))
            payload.appendBigEndian32(timestampMs)
            payload.append(jpeg.subdata(in: offset..<(offset + length)))
            packets.append(frame(type: .image, payload: payload))
            offset += length
        }
        return packets
    }

    /// CRC-16/ARC (init `0xFFFF`, reflected polynomial `0xA001`), little-endian on the wire.
    public static func crc16(_ data: Data) -> UInt16 {
        var crc: UInt16 = 0xFFFF
        for byte in data {
            crc ^= UInt16(byte)
            for _ in 0..<8 {
                crc = (crc & 1) == 1 ? (crc >> 1) ^ 0xA001 : (crc >> 1)
            }
        }
        return crc
    }
}

public enum YadeaProtocolError: LocalizedError {
    case invalidJPEGLength
    case controlLinkClosed
    case connectFailed(String, Int32)

    public var errorDescription: String? {
        switch self {
        case .invalidJPEGLength: return "雅迪 JPEG 长度异常"
        case .controlLinkClosed: return "仪表关闭了控制连接"
        case let .connectFailed(op, code): return "\(op) 失败 (errno \(code))"
        }
    }
}

/// One decoded control frame coming up from the dashboard.
public struct YadeaControlMessage: Sendable {
    public let type: UInt8
    public let payload: Data

    public init(type: UInt8, payload: Data) {
        self.type = type
        self.payload = payload
    }

    /// `type` + first 11 payload bytes rendered as uppercase hex, used for "仪表上行 …" diagnostic logs.
    public var token: String {
        let head = payload.prefix(11).map { String(format: "%02X", $0) }
        return ([String(format: "%02X", type)] + head).joined(separator: " ")
    }
}

/// Incremental control-frame parser that tolerates split TCP segments and unknown key-event payloads.
public struct YadeaControlReader {
    private var pending: [UInt8] = []

    public init() {}

    public mutating func accept(_ data: Data) -> [YadeaControlMessage] {
        pending.append(contentsOf: data)
        var messages: [YadeaControlMessage] = []
        var offset = 0
        while offset + 1 < pending.count {
            guard pending[offset] == 0x59, pending[offset + 1] == 0x44 else {
                offset += 1
                continue
            }
            guard pending.count - offset >= 12 else { break }
            let declared = Int(be32(offset + 2))
            guard declared >= 6, declared <= 65_536 else {
                offset += 1
                continue
            }
            // `declared` counts the bytes after the 6-byte `magic + length` prefix; some firmware revisions
            // leave one spare byte in front of the trailer, so accept both shapes.
            var end = offset + 6 + declared
            if !hasTail(end) {
                end += 1
                guard end <= pending.count else { break }
                if !hasTail(end) {
                    offset += 1
                    continue
                }
            }
            let payloadLength = Int(be32(offset + 7))
            if payloadLength >= 0, payloadLength <= end - offset - 13 {
                let start = offset + 11
                let payload = Data(pending[start..<(start + payloadLength)])
                messages.append(YadeaControlMessage(type: pending[offset + 6], payload: payload))
            }
            offset = end
        }
        if offset > 0 {
            pending.removeFirst(min(offset, pending.count))
        }
        return messages
    }

    private func hasTail(_ end: Int) -> Bool {
        guard end >= 2, end <= pending.count else { return false }
        return pending[end - 2] == 0x4B && pending[end - 1] == 0x4A
    }

    private func be32(_ index: Int) -> UInt32 {
        guard index + 3 < pending.count else { return 0 }
        return (UInt32(pending[index]) << 24)
            | (UInt32(pending[index + 1]) << 16)
            | (UInt32(pending[index + 2]) << 8)
            | UInt32(pending[index + 3])
    }
}

extension Data {
    mutating func appendBigEndian16(_ value: UInt16) {
        append(UInt8(truncatingIfNeeded: value >> 8))
        append(UInt8(truncatingIfNeeded: value))
    }

    mutating func appendBigEndian32(_ value: UInt32) {
        append(UInt8(truncatingIfNeeded: value >> 24))
        append(UInt8(truncatingIfNeeded: value >> 16))
        append(UInt8(truncatingIfNeeded: value >> 8))
        append(UInt8(truncatingIfNeeded: value))
    }

    func bigEndian16(at index: Int) -> UInt16 {
        let bytes = [UInt8](self)
        guard index + 1 < bytes.count else { return 0 }
        return (UInt16(bytes[index]) << 8) | UInt16(bytes[index + 1])
    }
}