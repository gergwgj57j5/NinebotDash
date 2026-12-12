// Copyright (c) 2026 Fancy (zyfzsi) <https://github.com/zyfzsi/NinebotDash>
// SPDX-License-Identifier: GPL-3.0-only
// Licensed under the GNU General Public License v3.0 with additional terms under Section 7 (see NOTICE).

#if canImport(XCTest)
import CoreMedia
import CoreVideo
import Darwin
import Foundation
import ImageIO
import VideoToolbox
import XCTest
@testable import NinebotDashCore

final class NinebotDashCoreTests: XCTestCase {
    func testHeartbeatPacketAndReplyParsing() {
        let hb = NinebotPacketizer.makeHeartbeat(counter: 42)
        XCTAssertEqual(hb.count, 20)
        XCTAssertEqual(hb[0], 0x85)
        XCTAssertEqual(hb[1], 0xCC)
        XCTAssertEqual(hb[3], 0x04)
        XCTAssertEqual(hb[12], 42)
        XCTAssertEqual(hb[16], 0x02)

        var reply = [UInt8](hb)
        reply[7] = 0x01
        XCTAssertEqual(NinebotPacketizer.parseHeartbeatReply(Data(reply)), 42)

        reply[7] = 0x00
        XCTAssertNil(NinebotPacketizer.parseHeartbeatReply(Data(reply)))
    }

    func testAVCCLengthBetween256And511ConvertsCleanly() throws {
        let payload = Data(repeating: 0x41, count: 300)
        var avcc = Data([0x00, 0x00, 0x01, 0x2C])
        avcc.append(payload)

        let annexB = try AnnexBConverter.avccToAnnexB(avcc)
        XCTAssertEqual(annexB.count, 4 + 300)
        XCTAssertEqual([UInt8](annexB.prefix(4)), [0x00, 0x00, 0x00, 0x01])
        XCTAssertEqual(annexB[4], 0x41)
    }

    func testVideoPacketizerFragmentationAndFlags() {
        let packetizer = NinebotPacketizer()
        let fakeFrame = Data(repeating: 0x65, count: 3000)
        let packets = packetizer.makeVideoPackets(annexB: fakeFrame, timestampMs: 12345, isKeyframe: true)
        XCTAssertEqual(packets.count, 3)
        XCTAssertEqual(packets[0].count, 20 + 1380)
        XCTAssertEqual(packets[2].count, 20 + 240)
        XCTAssertEqual(packets[0][0], 0x90)
        XCTAssertEqual(packets[0][1], 0x20)
        XCTAssertEqual(packets[0][17], 0x11)
        XCTAssertEqual(packets[1][17], 0x01)
        XCTAssertEqual(packets[2][1], 0xA0)
        XCTAssertEqual(packets[2][17], 0x09)
    }

    func testRendererAndVideoToolboxH264Encoding() throws {
        let renderer = DashboardRenderer()
        let sim = DemoRideSimulator()
        var snap = TelemetrySnapshot()
        for _ in 0..<50 { snap = sim.advance(dt: 0.04, dashboardConnected: true) }

        var encodedFrames: [EncodedH264Frame] = []
        let encoder = try NinebotH264Encoder(width: 848, height: 480, fps: 30, bitrate: 1_500_000) { result in
            if case .success(let frame) = result { encodedFrames.append(frame) }
        }

        for (i, theme) in DashboardTheme.allCases.enumerated() {
            let pb = try XCTUnwrap(renderer.renderPixelBuffer(snapshot: snap, theme: theme))
            XCTAssertEqual(CVPixelBufferGetWidth(pb), 848)
            XCTAssertEqual(CVPixelBufferGetHeight(pb), 480)
            let cg = try XCTUnwrap(renderer.makeCGImage(from: pb))
            let jpg = try XCTUnwrap(renderer.encodeJPEG(from: cg))
            XCTAssertGreaterThan(jpg.count, 5_000)
            try encoder.encode(pb, pts: CMTime(value: CMTimeValue(i), timescale: 30), forceKeyframe: i == 0)
            encoder.flush()
        }

        let first = try XCTUnwrap(encodedFrames.first)
        XCTAssertTrue(first.isKeyframe)
        XCTAssertTrue(AnnexBConverter.containsNALType(7, in: first.annexB))
        XCTAssertTrue(AnnexBConverter.containsNALType(8, in: first.annexB))
    }

    func testGPSOnlySpeedFollowsFixesWithoutMotionSamples() {
        let fusion = SpeedFusionEngine()
        fusion.fusionEnabled = false

        for (index, kmh) in [54.0, 63.0, 0.0].enumerated() {
            fusion.ingestGPSSpeed(gpsSpeedMps: kmh / 3.6, speedAccuracyMps: 0.4,
                                  fixAgeSeconds: 0, uptime: 100 + Double(index))
            XCTAssertEqual(fusion.speedKmh, kmh, accuracy: 0.001)
        }
    }

    func testGPSOnlySpeedDiscardsPendingCorrectionAfterMotionSamplesStop() {
        let fusion = SpeedFusionEngine()
        fusion.fusionEnabled = false

        fusion.ingestGPSSpeed(gpsSpeedMps: 15, speedAccuracyMps: 0.4, fixAgeSeconds: 0, uptime: 100)
        fusion.ingestHorizontalWorldAccel(axMps2: 0, ayMps2: 0, rotationRateMag: 0, uptime: 100.98)
        fusion.ingestGPSSpeed(gpsSpeedMps: 20, speedAccuracyMps: 0.4, fixAgeSeconds: 0, uptime: 101)
        XCTAssertEqual(fusion.speedKmh, 54, accuracy: 0.001)
        fusion.ingestHorizontalWorldAccel(axMps2: 0, ayMps2: 0, rotationRateMag: 0, uptime: 101.02)
        XCTAssertGreaterThan(fusion.speedKmh, 54)
        XCTAssertLessThan(fusion.speedKmh, 72)

        fusion.ingestGPSSpeed(gpsSpeedMps: 10, speedAccuracyMps: 0.4, fixAgeSeconds: 0, uptime: 102)
        XCTAssertEqual(fusion.speedKmh, 36, accuracy: 0.001)
        fusion.ingestHorizontalWorldAccel(axMps2: 0, ayMps2: 0, rotationRateMag: 0, uptime: 102.02)
        XCTAssertEqual(fusion.speedKmh, 36, accuracy: 0.001)
    }

    func testSpeedFusionSmithPredictorBeatsLaggedGPSAndZUPTStopsCleanly() {
        let fusion = SpeedFusionEngine()
        fusion.gpsInternalLagSeconds = 1.4

        var t = 10.0
        fusion.ingestGPSSpeed(gpsSpeedMps: 0.0, speedAccuracyMps: 0.4, fixAgeSeconds: 0.08, uptime: t)
        for _ in 0..<100 {
            t += 0.02
            fusion.ingestHorizontalWorldAccel(axMps2: 0.0, ayMps2: 0.0, rotationRateMag: 0.02, uptime: t)
        }
        // High-gyro phone shake while parked must be ignored
        for _ in 0..<25 {
            t += 0.02
            fusion.ingestHorizontalWorldAccel(axMps2: 4.0, ayMps2: -2.0, rotationRateMag: 3.0, uptime: t)
        }
        XCTAssertEqual(fusion.speedKmh, 0.0)

        // Launch from 0 km/h at +2.5 m/s² while GPS lags 1.5s behind
        let launchStart = t
        for step in 1...150 {
            t += 0.02
            let elapsed = t - launchStart
            fusion.ingestHorizontalWorldAccel(axMps2: 2.5, ayMps2: 0.0, rotationRateMag: 0.08, uptime: t)
            if step % 50 == 0 {
                let delayedGPS = max(0.0, (elapsed - 1.5) * 2.5)
                fusion.ingestGPSSpeed(gpsSpeedMps: delayedGPS, speedAccuracyMps: 0.9, fixAgeSeconds: 0.08, uptime: t)
                if step == 50 {
                    XCTAssertGreaterThan(fusion.speedKmh, 6.5)
                } else if step == 100 {
                    XCTAssertGreaterThan(fusion.speedKmh, 14.0)
                }
            }
        }

        // Hard brake to dead stop while lagged GPS still coasts down
        let brakeStart = t
        for step in 1...150 {
            t += 0.02
            let elapsed = t - brakeStart
            let accel = elapsed < 1.5 ? -5.0 : 0.0
            fusion.ingestHorizontalWorldAccel(axMps2: accel, ayMps2: 0.0, rotationRateMag: 0.05, uptime: t)
            if step % 50 == 0 {
                let staleGPS = max(0.0, 7.5 - max(0.0, elapsed - 1.2) * 3.5)
                fusion.ingestGPSSpeed(gpsSpeedMps: staleGPS, speedAccuracyMps: 0.9, fixAgeSeconds: 0.08, uptime: t)
            }
        }
        XCTAssertEqual(fusion.speedKmh, 0.0)
    }

    func testAntiJumpGPSSlewAndSmooth30FPSDisplayAnimator() {
        let fusion = SpeedFusionEngine()
        var t = 20.0
        fusion.ingestGPSSpeed(gpsSpeedMps: 26.0 / 3.6, speedAccuracyMps: 0.8, fixAgeSeconds: 0.08, uptime: t)
        for _ in 0..<25 {
            t += 0.02
            fusion.ingestHorizontalWorldAccel(axMps2: 1.8, ayMps2: 0.0, rotationRateMag: 0.2, uptime: t)
        }
        let beforeJump = fusion.speedKmh
        fusion.ingestGPSSpeed(gpsSpeedMps: 45.0 / 3.6, speedAccuracyMps: 0.8, fixAgeSeconds: 0.08, uptime: t)
        XCTAssertLessThan(abs(fusion.speedKmh - beforeJump), 0.5)

        let animator = DisplayTelemetryAnimator()
        _ = animator.step(target: TelemetrySnapshot(speedKmh: 26.0), dt: 1.0 / 30.0)
        var prev = 26.0
        var maxStep = 0.0
        for _ in 0..<24 {
            let out = animator.step(target: TelemetrySnapshot(speedKmh: 45.0), dt: 1.0 / 30.0)
            let d = out.speedKmh - prev
            XCTAssertGreaterThanOrEqual(d, -0.001)
            maxStep = max(maxStep, d)
            prev = out.speedKmh
        }
        XCTAssertLessThanOrEqual(maxStep, 1.8)
        XCTAssertGreaterThanOrEqual(prev, 44.0)
        XCTAssertLessThanOrEqual(prev, 45.05)
    }

    func testSwitchToSlowerSpeedSourceDropsImmediately() {
        for fallback in [TelemetrySource.gpsIMU, .vehicleBLE] {
            let animator = DisplayTelemetryAnimator()
            let dt = 1.0 / 30
            func step(_ speed: Double, source: TelemetrySource) -> Double {
                animator.step(target: TelemetrySnapshot(speedKmh: speed, telemetrySource: source), dt: dt).speedKmh
            }
            _ = step(10, source: .externalController)
            var previous = step(30, source: .externalController)
            for _ in 0..<40 {
                let speed = step(12, source: fallback)
                XCTAssertLessThanOrEqual(speed, previous + 0.0001)
                XCTAssertGreaterThanOrEqual(speed, 12 - 0.0001)
                previous = speed
            }
            XCTAssertEqual(previous, 12, accuracy: 0.01)
        }
    }

    func testBLEUltraLowLatencySpeedTrackingAndInstantStop() {
        let animator = DisplayTelemetryAnimator()
        let dt = 1.0 / 30.0
        _ = animator.step(target: TelemetrySnapshot(speedKmh: 0.0, telemetrySource: .vehicleBLE, bleConnected: true), dt: dt)

        // Rapid throttle jump 0 -> 50 km/h in BLE mode glides smoothly across frames (~60ms tau)
        // and reaches > 48 km/h within 6 frames (200 ms) with zero overshoot
        var latest = 0.0
        for _ in 0..<6 {
            let out = animator.step(target: TelemetrySnapshot(speedKmh: 50.0, telemetrySource: .vehicleBLE, bleConnected: true), dt: dt)
            XCTAssertGreaterThanOrEqual(out.speedKmh, latest)
            XCTAssertLessThanOrEqual(out.speedKmh, 50.01)
            latest = out.speedKmh
        }
        XCTAssertGreaterThan(latest, 48.0)

        // Stopping from 4 km/h -> 0 km/h in BLE mode drops to 0 within 2 frames (67 ms)
        let stopAnimator = DisplayTelemetryAnimator()
        _ = stopAnimator.step(target: TelemetrySnapshot(speedKmh: 4.0, telemetrySource: .vehicleBLE, bleConnected: true), dt: dt)
        var afterStop = 4.0
        for _ in 0..<2 {
            afterStop = stopAnimator.step(target: TelemetrySnapshot(speedKmh: 0.0, telemetrySource: .vehicleBLE, bleConnected: true), dt: dt).speedKmh
        }
        XCTAssertEqual(afterStop, 0.0)

        // Verify FPS-matched streaming bitrate recommendations keep crisp HUD quality within Wi-Fi budget
        XCTAssertGreaterThanOrEqual(NinebotStreamer.recommendedBitrate(forFps: 15), 850_000)
        XCTAssertLessThanOrEqual(NinebotStreamer.recommendedBitrate(forFps: 20), 1_150_000)
        XCTAssertLessThanOrEqual(NinebotStreamer.recommendedBitrate(forFps: 30), 1_500_000)
    }

    func testBLESpeedPriorityUnderUnsupportedRegistersAndTransientUDPErrors() throws {
        // Verify unreachable host/network UDP errors are transient & link-broken while EAGAIN/ENOBUFS are transient-only
        XCTAssertTrue(NinebotUDPError.syscall("send", EHOSTUNREACH).isTransient)
        XCTAssertTrue(NinebotUDPError.syscall("send", ENETUNREACH).isTransient)
        XCTAssertTrue(NinebotUDPError.syscall("send", EHOSTDOWN).isTransient)
        XCTAssertTrue(NinebotUDPError.syscall("send", EHOSTUNREACH).isLinkBroken)
        XCTAssertTrue(NinebotUDPError.syscall("send", ENETUNREACH).isLinkBroken)
        XCTAssertTrue(NinebotUDPError.syscall("send", EADDRNOTAVAIL).isLinkBroken)
        XCTAssertTrue(NinebotUDPError.syscall("send", EPIPE).isLinkBroken)
        XCTAssertFalse(NinebotUDPError.syscall("send", EAGAIN).isLinkBroken)
        XCTAssertFalse(NinebotUDPError.syscall("send", ENOBUFS).isLinkBroken)

        let transport = MockBLETransport()
        let vehicle = try MockNinebotV2VehicleResponder(sn: Self.vecSN, bleKeyHex: Self.vecBLEKeyHex16)
        vehicle.setRegister(board: 0x01, register: 0x26, uint16LE: 250) // 25.0 km/h
        // Drop power + several low-frequency registers to simulate partial vehicle support
        vehicle.dropRegister(board: 0x01, register: 0xBD)
        vehicle.dropRegister(board: 0x01, register: 0xAF)
        vehicle.dropRegister(board: 0x01, register: 0x24)
        vehicle.dropRegister(board: 0x09, register: 0x03)
        vehicle.attach(to: transport)

        let timing = NinebotBLETelemetryClient.TimingConfig(
            authTimeoutSec: 1.0,
            requestTimeoutSec: 0.05,
            pollIntervalSec: 0.01,
            registerCooldownSec: 5.0,
            maxRegisterCooldownSec: 60.0,
            maxConsecutiveTimeouts: 4,
            maxConsecutiveMACErrors: 2,
            reconnectBaseDelaySec: 0.06,
            reconnectMaxDelaySec: 0.12
        )
        let client = NinebotBLETelemetryClient(transport: transport, timing: timing)
        client.connect(credentials: NinebotBLECredentials(sn: Self.vecSN, bleKeyHex: Self.vecBLEKeyHex16), profile: .defaultTwoWheeler)

        let deadline1 = Date().addingTimeInterval(2.0)
        while Date() < deadline1 {
            if client.state.isConnected, let spd = client.telemetry.speedKmh, abs(spd - 25.0) < 0.01, client.telemetry.lastSpeedUpdatedUptime != nil {
                break
            }
            Thread.sleep(forTimeInterval: 0.015)
        }
        XCTAssertTrue(client.state.isConnected)
        XCTAssertEqual(client.telemetry.speedKmh ?? -1, 25.0, accuracy: 0.01)
        XCTAssertNotNil(client.telemetry.lastSpeedUpdatedUptime)

        // Vehicle stops -> speed must update to 0.0 promptly even while unsupported registers exist
        vehicle.setRegister(board: 0x01, register: 0x26, uint16LE: 0)
        let stopRequestedAt = ProcessInfo.processInfo.systemUptime
        var settledToZeroAt: TimeInterval?
        let deadline2 = Date().addingTimeInterval(1.5)
        while Date() < deadline2 {
            if let spd = client.telemetry.speedKmh, spd == 0.0 {
                settledToZeroAt = ProcessInfo.processInfo.systemUptime
                break
            }
            Thread.sleep(forTimeInterval: 0.015)
        }
        let elapsed = (settledToZeroAt ?? 99.0) - stopRequestedAt
        XCTAssertNotNil(settledToZeroAt, "BLE speed must promptly update to 0.0 km/h")
        XCTAssertLessThan(elapsed, 0.45, "Stop update took too long: \(elapsed)s")

        client.disconnect()
        client.syncBarrier()
        XCTAssertNil(client.telemetry.speedKmh, "Disconnect must clear stale live speed")
    }

    // MARK: - BLE V2 (0x5B PRE_COMM -> 0x5D AUTH -> 5A A5 Read-Only) Crypto & Mock Transport Tests

    private static let vecSN = "TEST0000000001"
    private static let vecBLEKeyHex16 = "00112233445566778899aabbccddeeff"
    private static let vecBLEKeyHex32 = "00112233445566778899aabbccddeeff112233445566778899aabbccddeeff00"
    private static let vecAuthParam = Data([
        0x10, 0x11, 0x12, 0x13, 0x14, 0x15, 0x16, 0x17,
        0x18, 0x19, 0x1A, 0x1B, 0x1C, 0x1D, 0x1E, 0x1F
    ])

    func testV2PreCommAndAuthHandshakeAndRejections() throws {
        let snData = try XCTUnwrap(Self.vecSN.data(using: .ascii))
        let key16 = try XCTUnwrap(Data(ninebotHexString: Self.vecBLEKeyHex16))
        let key32 = try XCTUnwrap(Data(ninebotHexString: Self.vecBLEKeyHex32))

        // 1. Key derivation parity: 16-byte and 32-byte V2 keys derive the exact same session AES key
        XCTAssertEqual(
            NinebotV2SessionCipher.deriveKey(first: key16, second: Self.vecAuthParam),
            NinebotV2SessionCipher.deriveKey(first: key32, second: Self.vecAuthParam)
        )
        // BLE broadcast names longer than 16 UTF-8 bytes use the last 16 bytes
        XCTAssertEqual(
            NinebotV2SessionCipher.bleNameKeyMaterial("NINEBOT_0123456789ABCDEF"),
            Data("0123456789ABCDEF".utf8)
        )

        // 2. 0x5B PRE_COMM round-trip & checksum rejection
        let session = try NinebotV2ReadOnlySession(bleName: Self.vecSN, sn: Self.vecSN, bleKey: key16)
        let preComm5B = try session.makePreCommChallenge(bleBoard: 0x04)
        XCTAssertEqual(preComm5B.count, 13)
        XCTAssertEqual(preComm5B[0], 0x5A)
        XCTAssertEqual(preComm5B[1], 0xA5)
        XCTAssertEqual(preComm5B[2], 0x00)

        let vehiclePre = NinebotV2SessionCipher()
        vehiclePre.configurePreComm(bleName: Self.vecSN)
        let (dec5B, ctr5B) = try vehiclePre.decryptFrame(preComm5B)
        XCTAssertEqual(ctr5B, 0)
        XCTAssertEqual([UInt8](dec5B), [0x5A, 0xA5, 0x00, 0x3E, 0x04, 0x5B, 0x00])

        let paired5B = try vehiclePre.encryptMockVehiclePreCommResponse(
            sourceBoard: 0x04,
            pairedIndex: 1,
            authParam: Self.vecAuthParam,
            vehicleSN: snData
        )
        var badCRC5B = paired5B
        badCRC5B[badCRC5B.count - 3] ^= 0x01
        XCTAssertThrowsError(try session.handlePreCommResponse(badCRC5B, bleBoard: 0x04)) { error in
            XCTAssertEqual(error as? NinebotV2CryptoError, .checksumMismatch)
        }

        // 3. Unpaired vehicle (`0x5B idx == 0`) rejected immediately without ever generating `0x5C SET_PWD`
        let unpaired5B = try vehiclePre.encryptMockVehiclePreCommResponse(
            sourceBoard: 0x04,
            pairedIndex: 0,
            authParam: Self.vecAuthParam,
            vehicleSN: snData
        )
        XCTAssertThrowsError(try session.handlePreCommResponse(unpaired5B, bleBoard: 0x04)) { error in
            XCTAssertEqual(error as? NinebotV2CryptoError, .vehicleNotPaired)
        }
        XCTAssertFalse(session.isAuthenticated)

        // 4. Valid 0x5B -> builds encrypted 0x5D AUTH (serial == 2) -> vehicle verifies & replies
        session.reset()
        _ = try session.makePreCommChallenge(bleBoard: 0x04)
        let auth5D = try session.handlePreCommResponse(paired5B, bleBoard: 0x04)

        let vehicleSession = NinebotV2SessionCipher()
        try vehicleSession.activateAuthSession(bleKey: key16, authParam: Self.vecAuthParam)
        let (dec5D, ctr5D) = try vehicleSession.decryptFrame(auth5D)
        XCTAssertEqual(ctr5D, 2)
        XCTAssertEqual(dec5D[3], 0x3E)
        XCTAssertEqual(dec5D[4], 0x04)
        XCTAssertEqual(dec5D[5], 0x5D)
        XCTAssertEqual(dec5D[6], 0x00)
        XCTAssertEqual(Data(dec5D.suffix(snData.count)), snData)

        // Wrong-key vehicle cannot verify 0x5D MAC
        let wrongKeyVehicle = NinebotV2SessionCipher()
        try wrongKeyVehicle.activateAuthSession(bleKey: Data(repeating: 0xAA, count: 16), authParam: Self.vecAuthParam)
        XCTAssertThrowsError(try wrongKeyVehicle.decryptFrame(auth5D)) { error in
            XCTAssertEqual(error as? NinebotV2CryptoError, .macVerificationFailed)
        }

        // 5. Rejected 0x5D response (`idx != 1`) throws `.authRejected`
        let rej5D = try vehicleSession.encryptMockVehicleAuthResponse(sourceBoard: 0x04, authIndex: 0, counter: 2)
        XCTAssertThrowsError(try session.handleAuthResponse(rej5D, bleBoard: 0x04)) { error in
            XCTAssertEqual(error as? NinebotV2CryptoError, .authRejected(index: 0))
        }
        XCTAssertFalse(session.isAuthenticated)

        // 6. Accepted 0x5D response (`idx == 1`) transitions session to authenticated
        session.reset()
        _ = try session.makePreCommChallenge(bleBoard: 0x04)
        _ = try session.handlePreCommResponse(paired5B, bleBoard: 0x04)
        let ok5D = try vehicleSession.encryptMockVehicleAuthResponse(sourceBoard: 0x04, authIndex: 1, counter: 2)
        let info = try session.handleAuthResponse(ok5D, bleBoard: 0x04)
        XCTAssertTrue(session.isAuthenticated)
        XCTAssertEqual(info.sn, Self.vecSN)
        XCTAssertEqual(info.preCommIndex, 1)
        XCTAssertEqual(info.authIndex, 1)
    }

    func testV2SessionCipherRoundTripRolloverAndRejections() throws {
        let key16 = try XCTUnwrap(Data(ninebotHexString: Self.vecBLEKeyHex16))
        let client = NinebotV2SessionCipher()
        let vehicle = NinebotV2SessionCipher()
        try client.activateAuthSession(bleKey: key16, authParam: Self.vecAuthParam)
        try vehicle.activateAuthSession(bleKey: key16, authParam: Self.vecAuthParam)
        XCTAssertEqual(client.aesKey, vehicle.aesKey)
        XCTAssertEqual(client.aesKey.count, 16)

        let (txSpeed, ctr2) = try client.encryptRead(board: 0x01, register: 0x26, readLength: 2)
        XCTAssertEqual(ctr2, 2)
        let (vehPlainSpeed, vehCtr2) = try vehicle.decryptFrame(txSpeed)
        XCTAssertEqual(vehCtr2, 2)
        XCTAssertEqual([UInt8](vehPlainSpeed), [0x5A, 0xA5, 0x01, 0x3E, 0x01, 0x01, 0x26, 0x02])

        let rxWire = try vehicle.encryptMockVehicleReadResponse(sourceBoard: 0x01, register: 0x26, payload: Data([0xFF, 0x00]), counter: 2)
        let (rxPlain, rxCtr) = try client.decryptFrame(rxWire)
        XCTAssertEqual(rxCtr, 2)
        XCTAssertEqual(rxPlain.ninebotHexString, "5aa502013e0426ff00")

        // Next outbound serial increments monotonically to 3
        let (txPower, ctr3) = try client.encryptRead(board: 0x01, register: 0xBD, readLength: 2)
        XCTAssertEqual(ctr3, 3)
        let (vehPlainPower, vehCtr3) = try vehicle.decryptFrame(txPower)
        XCTAssertEqual(vehCtr3, 3)
        XCTAssertEqual([UInt8](vehPlainPower), [0x5A, 0xA5, 0x01, 0x3E, 0x01, 0x01, 0xBD, 0x02])

        // Bad MAC rejected
        var badMAC = try vehicle.encryptMockVehicleReadResponse(sourceBoard: 0x01, register: 0xBD, payload: Data([0x94, 0xFD]), counter: 3)
        badMAC[badMAC.count - 3] ^= 0x01
        XCTAssertThrowsError(try client.decryptFrame(badMAC)) { error in
            XCTAssertEqual(error as? NinebotV2CryptoError, .macVerificationFailed)
        }

        // Serial == 0 downgrade rejected once counters are non-zero
        let preCommClient = NinebotV2SessionCipher()
        preCommClient.configurePreComm(bleName: Self.vecSN)
        let (preCommWire, _) = try preCommClient.encryptPreComm(bleBoard: 0x04)
        XCTAssertThrowsError(try client.decryptFrame(preCommWire)) { error in
            XCTAssertEqual(error as? NinebotV2CryptoError, .counterZeroDowngrade)
        }

        // Stale / replayed serial rejected
        XCTAssertThrowsError(try client.decryptFrame(rxWire)) { error in
            XCTAssertEqual(error as? NinebotV2CryptoError, .staleSerial)
        }

        // 16-bit serial rollover (0xFFFF -> 0x10000) works cleanly across both TX and RX
        let rolloverTx = NinebotV2SessionCipher(txCounter: 0x0000_FFFE, rxCounter: 0x0000_FFFE)
        let rolloverRx = NinebotV2SessionCipher(txCounter: 0x0000_FFFE, rxCounter: 0x0000_FFFE)
        try rolloverTx.setKeyAndAuthParamForTesting(first: key16, second: Self.vecAuthParam, authParam: Self.vecAuthParam)
        try rolloverRx.setKeyAndAuthParamForTesting(first: key16, second: Self.vecAuthParam, authParam: Self.vecAuthParam)

        let (wireFFFF, ctrFFFF) = try rolloverTx.encryptRead(board: 0x01, register: 0x26, readLength: 2)
        XCTAssertEqual(ctrFFFF, 0x0000_FFFF)
        let (_, decCtrFFFF) = try rolloverRx.decryptFrame(wireFFFF)
        XCTAssertEqual(decCtrFFFF, 0x0000_FFFF)

        let (wire10000, ctr10000) = try rolloverTx.encryptRead(board: 0x01, register: 0x26, readLength: 2)
        XCTAssertEqual(ctr10000, 0x0001_0000)
        // Wire low-16 bits wrapped to 0x0000, yet high bits roll over to 0x0001_0000 (NOT serial=0 downgrade!)
        XCTAssertEqual(wire10000[wire10000.count - 2], 0x00)
        XCTAssertEqual(wire10000[wire10000.count - 1], 0x00)
        let (_, decCtr10000) = try rolloverRx.decryptFrame(wire10000)
        XCTAssertEqual(decCtr10000, 0x0001_0000)

        // Serial exhaustion at UInt32.max is safely trapped
        let exhausted = NinebotV2SessionCipher(txCounter: UInt32.max, rxCounter: UInt32.max)
        try exhausted.setKeyAndAuthParamForTesting(first: key16, second: Self.vecAuthParam, authParam: Self.vecAuthParam)
        XCTAssertThrowsError(try exhausted.encryptRead(board: 0x01, register: 0x26, readLength: 2)) { error in
            XCTAssertEqual(error as? NinebotV2CryptoError, .serialExhausted)
        }

        // Signed negative regen power decoding
        var tel = VehicleBLETelemetry()
        let rawRegen = UInt16(bitPattern: Int16(-620))
        XCTAssertTrue(tel.applyDecodedPayload(Data([UInt8(rawRegen & 0xFF), UInt8(rawRegen >> 8)]), for: .power))
        XCTAssertEqual(tel.powerWatts, -620.0)
        XCTAssertEqual(tel.peakRegenWatts, -620.0)
    }

    func testFrameAccumulatorSplitCoalescedAndFalseSyncResync() throws {
        let snData = try XCTUnwrap(Self.vecSN.data(using: .ascii))
        let key16 = try XCTUnwrap(Data(ninebotHexString: Self.vecBLEKeyHex16))
        let preCipher = NinebotV2SessionCipher()
        preCipher.configurePreComm(bleName: Self.vecSN)
        let frame5B = try preCipher.encryptMockVehiclePreCommResponse(
            sourceBoard: 0x04,
            pairedIndex: 1,
            authParam: Self.vecAuthParam,
            vehicleSN: snData
        )
        let sessCipher = NinebotV2SessionCipher()
        try sessCipher.activateAuthSession(bleKey: key16, authParam: Self.vecAuthParam)
        let rxWire = try sessCipher.encryptMockVehicleReadResponse(
            sourceBoard: 0x01,
            register: 0x26,
            payload: Data([0xFF, 0x00]),
            counter: 2
        )

        let acc = NinebotFrameAccumulator()
        // Leading noise + stray 0x5A + false sync header with invalid LEN=250 (>242) must resync cleanly
        let stream = Data([0x00, 0xFF, 0x5A, 0x5A, 0xA5, 0xFA]) + frame5B + rxWire
        acc.append(Data(stream.prefix(16)))
        XCTAssertNil(acc.extractNextFrame())
        acc.append(Data(stream[16..<42]))
        XCTAssertNil(acc.extractNextFrame())
        acc.append(Data(stream[42..<stream.count]))

        XCTAssertEqual(acc.extractNextFrame(), frame5B)
        XCTAssertEqual(acc.extractNextFrame(), rxWire)
        XCTAssertNil(acc.extractNextFrame())
    }

    func testMockTransportSerialPollingReadOnlyAuditAndSingleRegisterDegradation() throws {
        let transport = MockBLETransport()
        let vehicle = try MockNinebotV2VehicleResponder(sn: Self.vecSN, bleKeyHex: Self.vecBLEKeyHex16)
        let profile = NinebotVehicleProfile.defaultTwoWheeler
        vehicle.splitAuthIntoChunks = 3
        vehicle.setRegister(board: 0x01, register: 0x26, uint16LE: 432) // 43.2 km/h
        vehicle.setRegister(board: 0x01, register: 0xBD, int16LE: -540) // -540 W regen
        vehicle.setRegister(board: 0x01, register: 0xB5, uint16LE: 84)  // 84 %
        vehicle.setRegister(board: 0x01, register: 0x25, uint16LE: 615) // 61.5 km
        vehicle.setRegister(board: profile.voltageReg.board, register: profile.voltageReg.register, uint16LE: 6000) // 60 V
        let mainPower = profile.mainPowerReg
        vehicle.setRegister(board: mainPower.board, register: mainPower.register, uint16LE: 1)
        vehicle.attach(to: transport)

        let timing = NinebotBLETelemetryClient.TimingConfig(
            authTimeoutSec: 1.0,
            requestTimeoutSec: 0.05,
            pollIntervalSec: 0.01,
            registerCooldownSec: 10.0,
            maxConsecutiveTimeouts: 4,
            maxConsecutiveMACErrors: 2,
            reconnectBaseDelaySec: 0.06,
            reconnectMaxDelaySec: 0.12
        )
        let client = NinebotBLETelemetryClient(transport: transport, timing: timing)
        let degraded = expectation(description: "A missing main-power reading clears while range stays available")
        var droppingMainPower = false
        client.onTelemetryUpdated = { [weak client] snapshot in
            if !droppingMainPower, snapshot.mainPowerRaw == 1 {
                droppingMainPower = true
                vehicle.dropRegister(board: mainPower.board, register: mainPower.register)
            } else if droppingMainPower, snapshot.mainPowerRaw == nil, snapshot.remainingRangeKm != nil {
                client?.onTelemetryUpdated = nil
                degraded.fulfill()
            }
        }
        client.connect(credentials: NinebotBLECredentials(sn: Self.vecSN, bleKeyHex: Self.vecBLEKeyHex16), profile: profile)
        wait(for: [degraded], timeout: 20)

        XCTAssertTrue(client.state.isConnected)
        XCTAssertGreaterThanOrEqual(client.readStats.ok, 12)
        XCTAssertEqual(client.telemetry.speedKmh ?? -1, 43.2, accuracy: 0.01)
        XCTAssertEqual(client.telemetry.powerWatts, -540.0)
        XCTAssertEqual(client.telemetry.batteryPercent, 84)
        XCTAssertEqual(client.telemetry.remainingRangeKm ?? -1, 61.5, accuracy: 0.01)
        XCTAssertNil(client.telemetry.mainPowerRaw)

        client.disconnect()
        client.syncBarrier()
        XCTAssertFalse(vehicle.auditedRequests.isEmpty)
        for req in vehicle.auditedRequests {
            XCTAssertNotEqual(req.command, 0x5C, "SET_PWD (0x5C) must NEVER be transmitted")
            if !req.isHandshake {
                XCTAssertEqual(req.command, 0x01, "Only read-only cmd=0x01 is permitted")
            }
        }
        // Pure polling session counters stay strictly +1 starting at 2 (0x5D)
        let ctrs = try XCTUnwrap(vehicle.seenCountersPerSession.first)
        XCTAssertEqual(ctrs.first, 2)
        for i in 1..<ctrs.count {
            XCTAssertEqual(ctrs[i], ctrs[i - 1] + 1)
        }
    }

    func testMockTransportReconnectCounterResetAndKeyInvalidStopsLoop() throws {
        let fastTiming = NinebotBLETelemetryClient.TimingConfig(
            authTimeoutSec: 1.0,
            requestTimeoutSec: 0.05,
            pollIntervalSec: 0.01,
            registerCooldownSec: 10.0,
            maxConsecutiveTimeouts: 4,
            maxConsecutiveMACErrors: 2,
            reconnectBaseDelaySec: 0.06,
            reconnectMaxDelaySec: 0.12
        )

        // Part A: Session MAC failure auto-reconnect resets 0x5D counter cleanly back to 2
        let transport = MockBLETransport()
        let vehicle = try MockNinebotV2VehicleResponder(sn: Self.vecSN, bleKeyHex: Self.vecBLEKeyHex16)
        vehicle.setRegister(board: 0x01, register: 0x26, uint16LE: 255)
        vehicle.corruptNextMACCount = 2
        vehicle.attach(to: transport)

        let client = NinebotBLETelemetryClient(transport: transport, timing: fastTiming)
        client.connect(credentials: NinebotBLECredentials(sn: Self.vecSN, bleKeyHex: Self.vecBLEKeyHex16), profile: .defaultTwoWheeler)

        let deadline = Date().addingTimeInterval(2.5)
        while Date() < deadline {
            if transport.connectCount >= 2 && client.state.isConnected && client.telemetry.speedKmh != nil {
                break
            }
            Thread.sleep(forTimeInterval: 0.02)
        }
        XCTAssertGreaterThanOrEqual(transport.connectCount, 2)
        XCTAssertGreaterThanOrEqual(vehicle.seenCountersPerSession.count, 2)
        XCTAssertEqual(vehicle.seenCountersPerSession[1].first, 2)
        XCTAssertEqual(client.telemetry.speedKmh ?? -1, 25.5, accuracy: 0.01)
        client.disconnect()
        client.syncBarrier()

        // Part B: Unpaired vehicle (`0x5B idx == 0`) halts immediately with zero 0x5C and zero retry loop
        let unpairedTransport = MockBLETransport()
        let unpairedVehicle = try MockNinebotV2VehicleResponder(sn: Self.vecSN, bleKeyHex: Self.vecBLEKeyHex16)
        unpairedVehicle.preCommIndexToReturn = 0
        unpairedVehicle.attach(to: unpairedTransport)

        let unpairedClient = NinebotBLETelemetryClient(transport: unpairedTransport, timing: fastTiming)
        unpairedClient.connect(credentials: NinebotBLECredentials(sn: Self.vecSN, bleKeyHex: Self.vecBLEKeyHex16), profile: .defaultTwoWheeler)
        Thread.sleep(forTimeInterval: 0.25)
        unpairedClient.syncBarrier()
        if case .keyInvalid(let msg) = unpairedClient.state {
            XCTAssertTrue(msg.contains("配对"))
            XCTAssertFalse(msg.contains("0x5B"))
            XCTAssertFalse(msg.contains("0x5C"))
        } else {
            XCTFail("Expected .keyInvalid for unpaired vehicle, got \(unpairedClient.state)")
        }
        XCTAssertEqual(unpairedTransport.connectCount, 1)
        XCTAssertFalse(unpairedVehicle.auditedRequests.contains { $0.command == 0x5C })

        // Part C: `0x5D idx != 1` auth rejection halts auto-reconnect immediately
        let badTransport = MockBLETransport()
        let badVehicle = try MockNinebotV2VehicleResponder(sn: Self.vecSN, bleKeyHex: Self.vecBLEKeyHex16)
        badVehicle.authIndexToReturn = 0
        badVehicle.attach(to: badTransport)

        let badClient = NinebotBLETelemetryClient(transport: badTransport, timing: fastTiming)
        badClient.connect(credentials: NinebotBLECredentials(sn: Self.vecSN, bleKeyHex: Self.vecBLEKeyHex16), profile: .defaultTwoWheeler)
        Thread.sleep(forTimeInterval: 0.25)
        badClient.syncBarrier()
        if case .keyInvalid(let msg) = badClient.state {
            XCTAssertTrue(msg.contains("不匹配"))
            XCTAssertFalse(msg.contains("0x5D"))
            XCTAssertFalse(msg.lowercased().contains("v2"))
        } else {
            XCTFail("Expected .keyInvalid, got \(badClient.state)")
        }
        XCTAssertEqual(badTransport.connectCount, 1)

        // Part D: Consecutive `0x5D` MAC failures (e.g. wrong key) stop retry loop after 2 attempts
        let macTransport = MockBLETransport()
        let macVehicle = try MockNinebotV2VehicleResponder(sn: Self.vecSN, bleKeyHex: Self.vecBLEKeyHex16)
        macVehicle.corruptAuthMAC = true
        macVehicle.attach(to: macTransport)

        let macClient = NinebotBLETelemetryClient(transport: macTransport, timing: fastTiming)
        macClient.connect(credentials: NinebotBLECredentials(sn: Self.vecSN, bleKeyHex: Self.vecBLEKeyHex16), profile: .defaultTwoWheeler)
        let macDeadline = Date().addingTimeInterval(1.5)
        while Date() < macDeadline {
            if case .keyInvalid = macClient.state { break }
            Thread.sleep(forTimeInterval: 0.02)
        }
        macClient.syncBarrier()
        if case .keyInvalid(let msg) = macClient.state {
            XCTAssertTrue(msg.contains("不匹配"))
            XCTAssertFalse(msg.contains("MAC"))
        } else {
            XCTFail("Expected .keyInvalid after consecutive 0x5D MAC failures, got \(macClient.state)")
        }
        XCTAssertEqual(macTransport.connectCount, 2)
    }

    func testCredentialParserAndStorePersistence() throws {
        let raw16 = try NinebotBLECredentialParser.parseKeyInput(" 0x0011 2233-4455:6677 8899AABBCCDDEEFF ")
        XCTAssertEqual(raw16.bleKeyHex, Self.vecBLEKeyHex16)

        let raw32 = try NinebotBLECredentialParser.parseKeyInput(" \(Self.vecBLEKeyHex32.uppercased()) ")
        XCTAssertEqual(raw32.bleKeyHex, Self.vecBLEKeyHex32)

        let creds = NinebotBLECredentials(
            sn: Self.vecSN,
            bleKeyHex: raw16.bleKeyHex,
            preferredDeviceName: "Test0000000001"
        )
        XCTAssertTrue(creds.isConfigured)
        XCTAssertEqual(creds.maskedBLEKey, "0011****eeff")
        XCTAssertEqual(creds.effectiveBLEName, "Test0000000001")
        XCTAssertEqual(creds.authorizationStatusSummary(), "已配置")

        let creds32 = NinebotBLECredentials(sn: Self.vecSN, bleKeyHex: raw32.bleKeyHex)
        XCTAssertTrue(creds32.isConfigured)
        XCTAssertEqual(creds32.effectiveBLEName, Self.vecSN)

        let store = InMemoryNinebotCredentialStore()
        try store.saveCredentials(creds)
        try store.saveProfile(.scooterGT3)
        XCTAssertEqual(try store.loadCredentials(), creds)
        XCTAssertEqual(try store.loadProfile()?.vcuBoard, 0x16)
        try store.deleteCredentials()
        XCTAssertNil(try store.loadCredentials())

        // Stored JSON with unknown extra keys & unknown legacy protocolKind still decodes cleanly to `.v2Auth`
        let legacyEncoded = #"{"sn":"TEST0000000001","bleKeyHex":"00112233445566778899aabbccddeeff","protocolKind":"unknown_old","extraField":123}"#
        let decodedLegacy = try JSONDecoder().decode(NinebotBLECredentials.self, from: Data(legacyEncoded.utf8))
        XCTAssertEqual(decodedLegacy.sn, Self.vecSN)
        XCTAssertEqual(decodedLegacy.bleKeyHex, Self.vecBLEKeyHex16)
        XCTAssertEqual(decodedLegacy.protocolKind, .v2Auth)

        XCTAssertThrowsError(try NinebotBLECredentialParser.parseKeyInput("")) { error in
            XCTAssertEqual(error as? NinebotBLEConfigError, .emptyInput)
        }
        XCTAssertThrowsError(try NinebotBLECredentialParser.parseKeyInput("bad-key")) { error in
            XCTAssertEqual(error as? NinebotBLEConfigError, .invalidHexKey)
        }
        XCTAssertThrowsError(try NinebotBLECredentialParser.parseKeyInput(#"{"key":"00112233445566778899aabbccddeeff"}"#)) { error in
            XCTAssertEqual(error as? NinebotBLEConfigError, .invalidHexKey)
        }

        // UI-facing BLE error messages must not expose internal protocol or field identifiers
        let errTransport = MockBLETransport()
        let errClient = NinebotBLETelemetryClient(transport: errTransport)
        errClient.connect(credentials: NinebotBLECredentials(sn: "BAD", bleKeyHex: "bad"), profile: .defaultTwoWheeler)
        errClient.syncBarrier()
        if case .error(let msg) = errClient.state {
            XCTAssertFalse(msg.lowercased().contains("hex"))
            XCTAssertFalse(msg.contains("0x5B"))
            XCTAssertFalse(msg.contains("0x5D"))
            XCTAssertFalse(msg.contains("V2"))
        } else {
            XCTFail("Expected .error for invalid credentials, got \(errClient.state)")
        }
    }

    func testControlMessageParsingAllVariants() {
        // 20-byte 5-inch pong
        var pong20 = [UInt8](NinebotPacketizer.makeHeartbeat(counter: 99))
        pong20[7] = 0x01
        XCTAssertEqual(
            NinebotPacketizer.parseControlMessage(Data(pong20)),
            .heartbeatReply(counter: 99, byteCount: 20)
        )

        // 24-byte 7-inch KCP pong (subtype 5, SSRC != 0, conversation LE32 at bytes 20..23)
        var pong24 = pong20 + [0x78, 0x56, 0x34, 0x12]
        pong24[3] = 0x05
        XCTAssertEqual(
            NinebotPacketizer.parseControlMessage(Data(pong24)),
            .sevenInchHeartbeatReply(counter: 99, conversation: 0x1234_5678, byteCount: 24)
        )

        // 16-byte 4.3-inch JPEG "mpv" reply
        var pong16 = [UInt8](repeating: 0, count: 16)
        pong16[0] = 0x85; pong16[1] = 0xCC; pong16[2] = 0x00; pong16[3] = 0x03
        pong16[7] = 0x01
        pong16[8] = 0x6D; pong16[9] = 0x70; pong16[10] = 0x76 // "mpv"
        pong16[12] = 7
        XCTAssertEqual(
            NinebotPacketizer.parseControlMessage(Data(pong16)),
            .fourThreeHeartbeatReply(counter: 7, byteCount: 16)
        )

        // SSRC == 0 echo (own probe) must NOT be treated as pong
        let ownProbe = NinebotPacketizer.makeHeartbeat(counter: 99)
        if case .heartbeatReply = NinebotPacketizer.parseControlMessage(ownProbe) {
            XCTFail("Own SSRC=0 heartbeat probe must not parse as heartbeatReply")
        }

        // RTCP APP subtypes 1 (loss), 2 (fps), 3 (bitrate), 4 (mode)
        var appLoss = [UInt8](repeating: 0, count: 16)
        appLoss[0] = 0x81; appLoss[1] = 0xCC; appLoss[12] = 0x07
        XCTAssertEqual(NinebotPacketizer.parseControlMessage(Data(appLoss)), .appLossReport(value: 7))

        var appFps = [UInt8](repeating: 0, count: 16)
        appFps[0] = 0x82; appFps[1] = 0xCC; appFps[12] = 15
        XCTAssertEqual(NinebotPacketizer.parseControlMessage(Data(appFps)), .appRequestFps(fps: 15))

        var appBitrate = [UInt8](repeating: 0, count: 16)
        appBitrate[0] = 0x83; appBitrate[1] = 0xCC
        let bps: UInt32 = 600_000
        appBitrate[12] = UInt8(bps & 0xFF)
        appBitrate[13] = UInt8((bps >> 8) & 0xFF)
        appBitrate[14] = UInt8((bps >> 16) & 0xFF)
        appBitrate[15] = UInt8((bps >> 24) & 0xFF)
        XCTAssertEqual(NinebotPacketizer.parseControlMessage(Data(appBitrate)), .appRequestBitrate(bps: 600_000))

        var appMode = [UInt8](repeating: 0, count: 16)
        appMode[0] = 0x84; appMode[1] = 0xCC; appMode[12] = 2
        XCTAssertEqual(NinebotPacketizer.parseControlMessage(Data(appMode)), .appModeChange(mode: 2))

        // RTCP Receiver Report (PT=201 / 0xC9) with fractionLost & signed 24-bit cumulativeLost
        var rr = [UInt8](repeating: 0, count: 32)
        rr[0] = 0x81; rr[1] = 0xC9
        rr[12] = 26 // ~10%
        rr[13] = 0x00; rr[14] = 0x01; rr[15] = 0x05 // 261
        XCTAssertEqual(
            NinebotPacketizer.parseControlMessage(Data(rr)),
            .receiverReport(fractionLost: 26, cumulativeLost: 261)
        )
        // Negative signed 24-bit cumulativeLost (-1 = 0xFFFFFF)
        rr[13] = 0xFF; rr[14] = 0xFF; rr[15] = 0xFF
        XCTAssertEqual(
            NinebotPacketizer.parseControlMessage(Data(rr)),
            .receiverReport(fractionLost: 26, cumulativeLost: -1)
        )

        // Unknown packet falls back to hex preview
        if case .unknown(let len, let hex) = NinebotPacketizer.parseControlMessage(Data([0xDE, 0xAD, 0xBE, 0xEF])) {
            XCTAssertEqual(len, 4)
            XCTAssertEqual(hex, "de ad be ef")
        } else {
            XCTFail("Expected .unknown control message")
        }
    }

    func testCongestionGovernorEscalationDrainAndRecovery() {
        let gov = NinebotCongestionGovernor(baseBitrate: 900_000)
        XCTAssertEqual(gov.level, 0)
        XCTAssertEqual(gov.effectiveBitrate, 900_000)
        XCTAssertFalse(gov.isDrainingQueue)

        // Single mild high RTT (>=90ms) does not escalate immediately
        XCTAssertNil(gov.recordRtt(95.0, at: 10.0))
        XCTAssertEqual(gov.level, 0)

        // Second consecutive high RTT escalates to level 1 (82%)
        let adj1 = gov.recordRtt(100.0, at: 11.0)
        XCTAssertEqual(adj1?.level, 1)
        XCTAssertEqual(adj1?.targetBitrate, 738_000)
        XCTAssertEqual(adj1?.drainingQueue, false)

        // Lone transient 220ms wireless jitter spike at L1 stays at L1 (never triggers half-FPS drain)
        XCTAssertNil(gov.recordRtt(220.0, at: 14.0))
        XCTAssertEqual(gov.level, 1)
        XCTAssertFalse(gov.isDrainingQueue)
        // Next normal RTT clears the transient counter
        XCTAssertNil(gov.recordRtt(55.0, at: 14.5))

        // Severe >=260ms RTT after cooldown escalates to level 2 (65%) & activates queue drain
        let adj2 = gov.recordRtt(280.0, at: 15.0)
        XCTAssertEqual(adj2?.level, 2)
        XCTAssertEqual(adj2?.targetBitrate, 585_000)
        XCTAssertEqual(adj2?.drainingQueue, true)

        // Queue drain alternates P-frame skips, NEVER skips keyframes
        XCTAssertFalse(gov.shouldSkipFrameForDrain(isKeyframe: true))
        XCTAssertTrue(gov.shouldSkipFrameForDrain(isKeyframe: false))
        XCTAssertFalse(gov.shouldSkipFrameForDrain(isKeyframe: false))
        XCTAssertTrue(gov.shouldSkipFrameForDrain(isKeyframe: false))
        XCTAssertFalse(gov.shouldSkipFrameForDrain(isKeyframe: true))

        // Dashboard bitrate ceiling caps effectiveBitrate without raising above base
        let capAdj = gov.applyDashboardBitrateRequest(520_000, at: 16.0)
        XCTAssertEqual(capAdj?.targetBitrate, 520_000)
        XCTAssertEqual(gov.effectiveBitrate, 520_000)

        // Explicit loss report escalates to level 3 (50% = 450k < 520k cap)
        let lossAdj = gov.recordLossReport(at: 18.0, detail: "test loss")
        XCTAssertEqual(lossAdj?.level, 3)
        XCTAssertEqual(lossAdj?.targetBitrate, 450_000)

        // Realistic healthy scooter Wi-Fi RTT (<70ms): L3->L2->L1 drain exits faster (3.5s), L1->L0 still waits 6.0s
        XCTAssertNil(gov.recordRtt(55.0, at: 20.5))
        let rec1 = gov.recordRtt(55.0, at: 21.6) // 21.6 - 18.0 = 3.6 >= 3.5
        XCTAssertEqual(rec1?.level, 2)
        let rec2 = gov.recordRtt(52.0, at: 25.2) // 25.2 - 21.6 = 3.6 >= 3.5 (exits half-FPS drain)
        XCTAssertEqual(rec2?.level, 1)
        XCTAssertFalse(gov.isDrainingQueue)
        XCTAssertNil(gov.recordRtt(48.0, at: 29.0)) // L1->L0 must still wait full 6.0s
        let rec3 = gov.recordRtt(48.0, at: 31.3) // 31.3 - 25.2 = 6.1 >= 6.0
        XCTAssertEqual(rec3?.level, 0)
        XCTAssertEqual(gov.effectiveBitrate, 900_000)
        XCTAssertFalse(gov.isDrainingQueue)

        // Verify L0->L1 still reacts to a single >=180ms spike and L1->L2 reacts to 2x consecutive >=120ms
        let gov2 = NinebotCongestionGovernor(baseBitrate: 900_000)
        XCTAssertEqual(gov2.recordRtt(185.0, at: 1.0)?.level, 1)
        XCTAssertNil(gov2.recordRtt(130.0, at: 4.0))
        XCTAssertEqual(gov2.recordRtt(125.0, at: 5.0)?.level, 2)

        // Stale dashboard bitrate cap applied while already at level 0 expires cleanly after 10s of healthy RTT
        let l0Cap = gov.applyDashboardBitrateRequest(550_000, at: 40.0)
        XCTAssertEqual(l0Cap?.targetBitrate, 550_000)
        XCTAssertNil(gov.recordRtt(50.0, at: 46.0))
        let capCleared = gov.recordRtt(50.0, at: 50.5)
        XCTAssertEqual(capCleared?.level, 0)
        XCTAssertEqual(capCleared?.targetBitrate, 900_000)
        XCTAssertNil(gov.dashboardBitrateCap)
    }

    func testDashboardFrameGatePreservesMotionAndFXWhileThrottlingIdle() {
        let gate = DashboardFrameGate(idleKeepaliveInterval: 0.5)
        var snap = TelemetrySnapshot(
            speedKmh: 0,
            longitudinalG: 0.02, // tiny parked IMU noise within ±0.08g deadband
            telemetrySource: .vehicleBLE,
            vehiclePowerWatts: 0,
            peakPowerWatts: 2500,
            vehicleBatteryPercent: 85,
            vehicleRangeKm: 52.0,
            bleConnected: true,
            isSimulated: false,
            dashboardConnected: true,
            maxScaleKmh: 80
        )

        // First parked frame sends immediately
        XCTAssertTrue(gate.shouldSend(snapshot: snap, theme: .hyperdrive, uptime: 100.0))

        // Parked idle with tiny IMU jitter suppresses intermediate frames (<0.5s)
        snap.longitudinalG = -0.03
        XCTAssertFalse(gate.shouldSend(snapshot: snap, theme: .hyperdrive, uptime: 100.07))
        XCTAssertFalse(gate.shouldSend(snapshot: snap, theme: .hyperdrive, uptime: 100.25))
        // Keepalive fires at 0.5s (2 FPS)
        XCTAssertTrue(gate.shouldSend(snapshot: snap, theme: .hyperdrive, uptime: 100.51))

        // Theme change while parked wakes immediately
        XCTAssertTrue(gate.shouldSend(snapshot: snap, theme: .motoSport, uptime: 100.58))

        // Twist throttle (power > 25W) immediately unlocks full FPS
        snap.vehiclePowerWatts = 650
        XCTAssertTrue(gate.shouldSend(snapshot: snap, theme: .motoSport, uptime: 100.65))
        XCTAssertTrue(gate.shouldSend(snapshot: snap, theme: .motoSport, uptime: 100.72))

        // Release throttle back to 0W -> PowerFX peak-hold decay keeps full FPS for ~1.8s
        snap.vehiclePowerWatts = 0
        XCTAssertTrue(gate.shouldSend(snapshot: snap, theme: .motoSport, uptime: 101.20))
        XCTAssertTrue(gate.shouldSend(snapshot: snap, theme: .motoSport, uptime: 101.27))

        // After decay window expires (>1.8s after last power), settles back to 2 FPS idle keepalive
        XCTAssertTrue(gate.shouldSend(snapshot: snap, theme: .motoSport, uptime: 102.60))
        XCTAssertFalse(gate.shouldSend(snapshot: snap, theme: .motoSport, uptime: 102.67))

        // Moving (speed >= 0.4 km/h) always streams full FPS (including hyperdrive dynamic warp streaks)
        snap.speedKmh = 18.5
        XCTAssertTrue(gate.shouldSend(snapshot: snap, theme: .hyperdrive, uptime: 102.74))
        XCTAssertTrue(gate.shouldSend(snapshot: snap, theme: .hyperdrive, uptime: 102.81))

        // Anti-preempt mode tightens standstill keepalive from 0.5s (2 FPS) to 0.2s (5 FPS)
        let antiGate = DashboardFrameGate(idleKeepaliveInterval: 0.5)
        let parked = TelemetrySnapshot(speedKmh: 0, longitudinalG: 0.01, vehiclePowerWatts: 0, isSimulated: false)
        XCTAssertTrue(antiGate.shouldSend(snapshot: parked, theme: .cyberSport, uptime: 200.0, antiPreempt: true))
        XCTAssertFalse(antiGate.shouldSend(snapshot: parked, theme: .cyberSport, uptime: 200.10, antiPreempt: true))
        XCTAssertTrue(antiGate.shouldSend(snapshot: parked, theme: .cyberSport, uptime: 200.21, antiPreempt: true))

        // 4.3-inch JPEG anti-preempt uses gentler 0.30s (~3.3 FPS) standstill interval to avoid flooding weak Wi-Fi
        let jpegAntiGate = DashboardFrameGate(idleKeepaliveInterval: 0.5)
        XCTAssertTrue(jpegAntiGate.shouldSend(snapshot: parked, theme: .cyberSport, uptime: 300.0, antiPreempt: true, antiPreemptInterval: 0.30))
        XCTAssertFalse(jpegAntiGate.shouldSend(snapshot: parked, theme: .cyberSport, uptime: 300.22, antiPreempt: true, antiPreemptInterval: 0.30))
        XCTAssertTrue(jpegAntiGate.shouldSend(snapshot: parked, theme: .cyberSport, uptime: 300.31, antiPreempt: true, antiPreemptInterval: 0.30))
    }

    func testFourThreeJpegCongestionQualityLadderAndSteppedRecoveryCooldown() {
        let gov = NinebotCongestionGovernor(baseBitrate: 900_000)
        XCTAssertEqual(gov.effectiveJpegQualityPercent, 60)
        XCTAssertEqual(gov.effectiveJpegQuality, 0.60, accuracy: 0.001)
        XCTAssertFalse(gov.shouldSkipFrameForDrain(isKeyframe: false))

        // L0 -> L1 on high RTT (e.g. 4.3-inch JPEG buildup)
        let adj1 = gov.recordRtt(240.0, at: 10.0)
        XCTAssertEqual(adj1?.level, 1)
        XCTAssertEqual(gov.effectiveJpegQualityPercent, 50)
        XCTAssertFalse(gov.isDrainingQueue)

        // L1 -> L2 on ENOBUFS send congestion -> quality q42 + alternate-frame drain enabled
        let adj2 = gov.recordLossReport(at: 12.0, detail: "发送缓冲拥塞")
        XCTAssertEqual(adj2?.level, 2)
        XCTAssertEqual(gov.effectiveJpegQualityPercent, 42)
        XCTAssertTrue(gov.isDrainingQueue)
        XCTAssertTrue(gov.shouldSkipFrameForDrain(isKeyframe: false))
        XCTAssertFalse(gov.shouldSkipFrameForDrain(isKeyframe: false))

        // L2 -> L3 on sustained severe RTT -> quality q34
        let adj3 = gov.recordRtt(420.0, at: 15.0)
        XCTAssertEqual(adj3?.level, 3)
        XCTAssertEqual(gov.effectiveJpegQualityPercent, 34)

        // Clean RTT steps back down smoothly
        XCTAssertNil(gov.recordRtt(25.0, at: 16.0))
        let down2 = gov.recordRtt(25.0, at: 20.0)
        XCTAssertEqual(down2?.level, 2)
        XCTAssertEqual(gov.effectiveJpegQualityPercent, 42)

        // iOS stepped socket-recovery cooldown mirrors Android (prevents 112x rebuild storms)
        XCTAssertEqual(NinebotStreamer.recoveryCooldownSec(inStartupHandshake: true, consecutiveNoReplyRecoveries: 0), 2.0, accuracy: 0.001)
        XCTAssertEqual(NinebotStreamer.recoveryCooldownSec(inStartupHandshake: false, consecutiveNoReplyRecoveries: 0), 6.0, accuracy: 0.001)
        XCTAssertEqual(NinebotStreamer.recoveryCooldownSec(inStartupHandshake: false, consecutiveNoReplyRecoveries: 2), 6.0, accuracy: 0.001)
        XCTAssertEqual(NinebotStreamer.recoveryCooldownSec(inStartupHandshake: false, consecutiveNoReplyRecoveries: 3), 15.0, accuracy: 0.001)
        XCTAssertEqual(NinebotStreamer.recoveryCooldownSec(inStartupHandshake: false, consecutiveNoReplyRecoveries: 4), 30.0, accuracy: 0.001)
        XCTAssertEqual(NinebotStreamer.recoveryCooldownSec(inStartupHandshake: false, consecutiveNoReplyRecoveries: 50), 30.0, accuracy: 0.001)
    }

    func testUDPSocketConflictDetectionEphemeralFallbackAndEventDrivenReceive() throws {
        // 1. Occupy a local port on wildcard 0.0.0.0 (simulating official Ninebot app in background)
        let holder = try NinebotUDPSocket(localIP: "0.0.0.0", localPort: 0, remoteIP: "127.0.0.1", remotePort: 9)
        let occupiedPort = holder.boundPort
        XCTAssertGreaterThan(occupiedPort, 0)
        XCTAssertFalse(holder.fellBackToEphemeralPort)

        // 2. Exclusive bind on 127.0.0.1:<occupiedPort> with fallback MUST detect conflict and pick ephemeral port
        let fallbackSock = try NinebotUDPSocket(
            localIP: "127.0.0.1",
            localPort: occupiedPort,
            remoteIP: "127.0.0.1",
            remotePort: 9,
            allowEphemeralFallback: true
        )
        XCTAssertTrue(fallbackSock.fellBackToEphemeralPort, "Wildcard holder must trigger EADDRINUSE conflict detection")
        XCTAssertNotEqual(fallbackSock.boundPort, occupiedPort)
        XCTAssertGreaterThan(fallbackSock.boundPort, 0)
        fallbackSock.close()
        holder.close()

        // 3. Event-driven loopback receive + synchronous port release on close()
        let receiver = try NinebotUDPSocket(localIP: "127.0.0.1", localPort: 0, remoteIP: "127.0.0.1", remotePort: 9)
        let rxPort = receiver.boundPort
        let sender = try NinebotUDPSocket(localIP: "127.0.0.1", localPort: 0, remoteIP: "127.0.0.1", remotePort: rxPort)
        let recvQueue = DispatchQueue(label: "NinebotDash.test.udp")
        let sem = DispatchSemaphore(value: 0)
        var receivedPacket: Data?
        var receivedAt: Double = 0
        // Re-bind receiver connected to sender's port so connected UDP socket accepts datagrams from sender
        receiver.close()
        let connectedReceiver = try NinebotUDPSocket(
            localIP: "127.0.0.1",
            localPort: rxPort,
            remoteIP: "127.0.0.1",
            remotePort: sender.boundPort
        )
        connectedReceiver.startReading(on: recvQueue) { pkt, ts in
            receivedPacket = pkt
            receivedAt = ts
            sem.signal()
        }

        let probe = NinebotPacketizer.makeHeartbeat(counter: 7)
        try sender.send(probe)
        XCTAssertEqual(sem.wait(timeout: .now() + 2.0), .success)
        XCTAssertEqual(receivedPacket, probe)
        XCTAssertGreaterThan(receivedAt, 0)

        // Closing socket with active readSource releases port synchronously for immediate rebind
        connectedReceiver.close()
        let rebound = try NinebotUDPSocket(
            localIP: "127.0.0.1",
            localPort: rxPort,
            remoteIP: "127.0.0.1",
            remotePort: sender.boundPort,
            allowEphemeralFallback: true
        )
        XCTAssertFalse(rebound.fellBackToEphemeralPort, "Synchronous close() must free UDP port immediately")
        XCTAssertEqual(rebound.boundPort, rxPort)
        rebound.close()
        sender.close()
    }

    func testEncoderLiveBitrateUpdate() throws {
        let renderer = DashboardRenderer()
        var frames: [EncodedH264Frame] = []
        let encoder = try NinebotH264Encoder(width: 848, height: 480, fps: 15, bitrate: 1_150_000) { result in
            if case .success(let f) = result { frames.append(f) }
        }
        let pb = try XCTUnwrap(renderer.renderPixelBuffer(snapshot: TelemetrySnapshot(speedKmh: 0), theme: .hyperdrive))
        // Simulate parked 2 FPS cadence: 1 crisp IDR + intervening P-frames with actual 0.5s duration
        try encoder.encode(pb, pts: CMTime(seconds: 0.0, preferredTimescale: 1_000_000), forceKeyframe: true, frameDurationSec: 0.5)
        encoder.flush()
        XCTAssertTrue(encoder.updateBitrate(805_000))
        try encoder.encode(pb, pts: CMTime(seconds: 0.5, preferredTimescale: 1_000_000), forceKeyframe: false, frameDurationSec: 0.5)
        encoder.flush()
        XCTAssertTrue(encoder.updateBitrate(1_150_000))
        try encoder.encode(pb, pts: CMTime(seconds: 1.0, preferredTimescale: 1_000_000), forceKeyframe: false, frameDurationSec: 0.5)
        encoder.flush()
        XCTAssertGreaterThanOrEqual(frames.count, 3)
        XCTAssertTrue(frames[0].isKeyframe)
        XCTAssertGreaterThan(frames[0].annexB.count, 10_000, "Parked IDR should carry crisp quality budget (got \(frames[0].annexB.count)B)")
        XCTAssertFalse(frames[1].isKeyframe, "Intervening parked frame must be a refinement P-frame, not forced all-intra IDR")
    }

    func testLegacyThemeKeyMigrationAndFallback() throws {
        XCTAssertEqual(DashboardTheme.fromSaved("motosport"), .motoSport)
        XCTAssertEqual(DashboardTheme.fromSaved("bmw"), .motoSport)
        XCTAssertEqual(DashboardTheme.fromSaved(" BMW "), .motoSport)
        XCTAssertEqual(DashboardTheme.fromSaved("warp"), .warpTunnel)
        XCTAssertEqual(DashboardTheme.fromSaved("apex"), .apexDial)
        XCTAssertTrue(DashboardTheme.warpTunnel.isContinuousDynamic)
        XCTAssertTrue(DashboardTheme.firefly.isContinuousDynamic)
        XCTAssertTrue(DashboardTheme.auroraChord.isContinuousDynamic)
        XCTAssertTrue(DashboardTheme.pureMap.isContinuousDynamic)
        XCTAssertTrue(DashboardTheme.hajimiao.isContinuousDynamic)
        XCTAssertTrue(DashboardTheme.bigFish.isContinuousDynamic)
        XCTAssertTrue(DashboardTheme.claudeNoble.isContinuousDynamic)
        XCTAssertTrue(DashboardTheme.pureMap.isLightAppearance)
        XCTAssertTrue(DashboardTheme.pureMap.capabilities.usesFullScreenMap)
        XCTAssertTrue(DashboardTheme.gearShift.isContinuousDynamic)
        XCTAssertTrue(DashboardTheme.gearShift.capabilities.requiresNinebotBLE)
        XCTAssertFalse(DashboardTheme.gearShift.compatibility.supports(brand: .zeeho))
        XCTAssertTrue(DashboardTheme.gearShift.compatibility.supports(brand: .ninebot))
        XCTAssertTrue(DashboardTheme.freedom.isContinuousDynamic)
        XCTAssertTrue(DashboardTheme.freedom.capabilities.usesGear)
        XCTAssertTrue(DashboardTheme.freedom.capabilities.hasCustomNitroEffect)
        XCTAssertTrue(DashboardTheme.freedom.capabilities.nitroOpaqueTakeover)
        XCTAssertFalse(DashboardTheme.freedom.capabilities.requiresNinebotBLE)
        XCTAssertTrue(DashboardTheme.freedom.compatibility.supportsAllBrands)
        XCTAssertTrue(DashboardTheme.freedom.compatibility.supportsAllScreens)
        XCTAssertEqual(DashboardTheme.fromSaved("freedom"), .freedom)
        XCTAssertFalse(DashboardTheme.navHud.capabilities.usesFullScreenMap)
        XCTAssertFalse(DashboardTheme.hyperdrive.isContinuousDynamic)
        XCTAssertFalse(DashboardTheme.apexDial.isContinuousDynamic)
        XCTAssertEqual(DashboardTheme.fromSaved("firefly"), .firefly)
        XCTAssertEqual(DashboardTheme.fromSaved("aurorachord"), .auroraChord)
        XCTAssertEqual(DashboardTheme.fromSaved("puremap"), .pureMap)
        XCTAssertEqual(DashboardTheme.fromSaved("gearshift"), .gearShift)
        XCTAssertEqual(DashboardTheme.fromSaved("hajimiao"), .hajimiao)
        XCTAssertEqual(DashboardTheme.fromSaved("bigfish"), .bigFish)
        XCTAssertEqual(DashboardTheme.fromSaved("claudenoble"), .claudeNoble)
        XCTAssertEqual(DashboardTheme.hajimiao.tier, .community)
        XCTAssertEqual(DashboardTheme.bigFish.tier, .community)
        XCTAssertEqual(DashboardTheme.claudeNoble.tier, .community)
        XCTAssertNil(DashboardTheme.fromSaved(""))
        XCTAssertEqual(DashboardTheme.officialThemes.count, 16)
        XCTAssertEqual(
            DashboardTheme.allCases.count,
            DashboardTheme.officialThemes.count + DashboardTheme.communityThemes.count
        )

        let renderer = DashboardRenderer()
        let gpsSnap = TelemetrySnapshot(
            speedKmh: 46.0, maxSpeedKmh: 58.0, avgSpeedKmh: 32.0,
            tripDistanceKm: 6.5, tripDurationSec: 720, altitudeMeters: 112.0,
            headingDegrees: 220.0, gpsAccuracyMeters: 4.0, hasGPSFix: true,
            longitudinalG: 0.28, telemetrySource: .gpsIMU, bleConnected: false,
            batteryLevel: 0.78, speedHistory: [10, 22, 36, 46],
            isSimulated: false, dashboardConnected: true, maxScaleKmh: 80
        )
        let pb = try XCTUnwrap(renderer.renderPixelBuffer(snapshot: gpsSnap, theme: .motoSport))
        let cg = try XCTUnwrap(renderer.makeCGImage(from: pb))
        let jpg = try XCTUnwrap(renderer.encodeJPEG(from: cg, quality: 0.85))
        XCTAssertGreaterThan(jpg.count, 20_000)
    }

    // MARK: - Battery Abstraction, Xiaoha Broadcast, Voltage Estimator & BLE Voltage Probing Tests

    func testXiaohaAdvertisementParserAndBinding() {
        // Real hardware verified broadcast from rider's Xiaoha battery
        let real = XiaohaAdvertisementParser.parse(
            name: "HBB1000000001SOC046",
            deviceID: "DEV-UUID-1",
            rssi: -62,
            advertisedServiceUUIDs: ["FFE0"],
            uptime: 120.0
        )
        XCTAssertNotNil(real)
        XCTAssertEqual(real?.percent, 46)
        XCTAssertEqual(real?.devicePrefix, "HBB1000000001")
        XCTAssertEqual(real?.advertisedServiceUUIDs, ["FFE0"])

        // Edge cases: 0%, 51%, 100%, lowercase & whitespace
        XCTAssertEqual(XiaohaAdvertisementParser.parse(name: "HBB12345SOC051", deviceID: "A", rssi: -70, uptime: 1)?.percent, 51)
        XCTAssertEqual(XiaohaAdvertisementParser.parse(name: "  hbb999soc000 ", deviceID: "A", rssi: -70, uptime: 1)?.percent, 0)
        XCTAssertEqual(XiaohaAdvertisementParser.parse(name: "HBB999SOC100", deviceID: "A", rssi: -70, uptime: 1)?.percent, 100)

        // Invalid names rejected
        XCTAssertNil(XiaohaAdvertisementParser.parse(name: "HBB999SOC150", deviceID: "A", rssi: -70, uptime: 1))
        XCTAssertNil(XiaohaAdvertisementParser.parse(name: "NINEBOT_1234", deviceID: "A", rssi: -70, uptime: 1))
        XCTAssertNil(XiaohaAdvertisementParser.parse(name: "HBB_NO_SOC", deviceID: "A", rssi: -70, uptime: 1))
        XCTAssertNil(XiaohaAdvertisementParser.parse(name: "", deviceID: "A", rssi: -70, uptime: 1))

        // Binding match logic
        let neighbor = XiaohaAdvertisementParser.parse(name: "HBB1111111111SOC088", deviceID: "DEV-UUID-2", rssi: -55, uptime: 121.0)!
        XCTAssertTrue(XiaohaAdvertisementParser.matchesBinding(real!, boundPrefix: nil, boundDeviceID: nil))
        XCTAssertTrue(XiaohaAdvertisementParser.matchesBinding(real!, boundPrefix: "HBB1000000001", boundDeviceID: nil))
        XCTAssertFalse(XiaohaAdvertisementParser.matchesBinding(neighbor, boundPrefix: "HBB1000000001", boundDeviceID: nil))
        XCTAssertTrue(XiaohaAdvertisementParser.matchesBinding(real!, boundPrefix: nil, boundDeviceID: "DEV-UUID-1"))
        XCTAssertFalse(XiaohaAdvertisementParser.matchesBinding(neighbor, boundPrefix: nil, boundDeviceID: "DEV-UUID-1"))
    }

    func testVoltageBatteryEstimatorAutoPlatformSagHysteresisAndAhRate() {
        // 1. Auto-detect 72V on real hardware measurement (73.89V @ 46% real Xiaoha SOC)
        let est72 = VoltageBatteryEstimator()
        let cfg = BatterySettingsConfig(voltagePlatform: .auto48Or72, batteryChemistry: .ternaryLithium, batteryCapacityAh: 50)
        let r72 = est72.update(voltageVolts: 73.89, powerWatts: 0, config: cfg, uptime: 10.0)
        XCTAssertEqual(r72.nominalVoltage, 72)
        XCTAssertTrue(r72.percent >= 40 && r72.percent <= 52, "Expected ~45% for 73.89V 20S NCM, got \(r72.percent)")

        // Heavy load sag down to 58.5V under 2500W must NOT falsely flip locked 72V platform to 48V
        let sagged = est72.update(voltageVolts: 58.5, powerWatts: 2500, config: cfg, uptime: 12.0)
        XCTAssertEqual(sagged.nominalVoltage, 72)

        // 2. Auto-detect 60V pack (NCM, LFP, Lead-Acid) + load-sag lock
        let est60 = VoltageBatteryEstimator()
        let r60 = est60.update(voltageVolts: 61.5, powerWatts: 0, config: cfg, uptime: 10.0)
        XCTAssertEqual(r60.nominalVoltage, 60)
        XCTAssertTrue(r60.percent >= 55 && r60.percent <= 75, "Expected ~65% for 61.5V 16S NCM, got \(r60.percent)")
        let sag60 = est60.update(voltageVolts: 49.0, powerWatts: 2000, config: cfg, uptime: 12.0)
        XCTAssertEqual(sag60.nominalVoltage, 60)
        XCTAssertEqual(VoltageBatteryEstimator.detectNominalVoltage(voltage: 69.5, chemistry: .lfp), 60)
        XCTAssertEqual(VoltageBatteryEstimator.detectNominalVoltage(voltage: 60.5, chemistry: .leadAcid), 60)

        // 3. Auto-detect 48V pack
        let est48 = VoltageBatteryEstimator()
        let r48 = est48.update(voltageVolts: 51.2, powerWatts: 0, config: cfg, uptime: 10.0)
        XCTAssertEqual(r48.nominalVoltage, 48)
        XCTAssertTrue(r48.percent >= 60 && r48.percent <= 85)

        // 3. Capacity Ah scales discharge rate proportionally under identical power load
        let estSmall = VoltageBatteryEstimator()
        let estLarge = VoltageBatteryEstimator()
        let cfg20 = BatterySettingsConfig(voltagePlatform: .v72, batteryChemistry: .ternaryLithium, batteryCapacityAh: 20)
        let cfg60 = BatterySettingsConfig(voltagePlatform: .v72, batteryChemistry: .ternaryLithium, batteryCapacityAh: 60)
        var lastSmall = estSmall.update(voltageVolts: 79.0, powerWatts: 0, config: cfg20, uptime: 0)
        var lastLarge = estLarge.update(voltageVolts: 79.0, powerWatts: 0, config: cfg60, uptime: 0)
        var t = 0.0
        for step in 1...600 { // 10 minutes at 1440 W = 240 Wh with physically realistic terminal sag
            t += 1.0
            let frac = Double(step) / 600.0
            // 20Ah pack OCV drops ~3x faster and sags more under 19A than 60Ah pack
            let vSmall = 79.0 - 3.2 * frac - 3.3
            let vLarge = 79.0 - 1.1 * frac - 1.1
            lastSmall = estSmall.update(voltageVolts: vSmall, powerWatts: 1440, config: cfg20, uptime: t)
            lastLarge = estLarge.update(voltageVolts: vLarge, powerWatts: 1440, config: cfg60, uptime: t)
        }
        // 20Ah 72V = 1440Wh (240Wh -> ~17.7% drop), 60Ah 72V = 4320Wh (240Wh -> ~5.9% drop)
        XCTAssertLessThan(lastSmall.percent, lastLarge.percent)
        XCTAssertGreaterThan(lastLarge.percent - lastSmall.percent, 7)

        // 4. Recharge jump while parked for several seconds snaps SOC upward cleanly
        var recharged = lastSmall
        for _ in 0..<15 {
            t += 1.0
            recharged = estSmall.update(voltageVolts: 83.2, powerWatts: 0, config: cfg20, uptime: t)
        }
        XCTAssertGreaterThan(recharged.percent, 90)
    }

    func testBatteryTelemetryResolverMatrixAndZeroPhoneFallback() {
        let resolver = BatteryTelemetryResolver()
        var cfg = BatterySettingsConfig(xiaohaEnabled: true, voltagePlatform: .auto48Or72, batteryChemistry: .ternaryLithium, batteryCapacityAh: 50)

        // Case 1: Pure GPS / disconnected (no BLE, no Xiaoha) -> .none, percent == nil (NEVER phone battery!)
        let disconnected = resolver.resolve(
            isDemoMode: false, demoPercent: nil, demoVoltage: nil,
            bleConnected: false, bleBatteryPercent: nil, bleVoltageVolts: nil, blePowerWatts: nil,
            xiaohaReading: nil, config: cfg, uptime: 100.0
        )
        XCTAssertEqual(disconnected.sourceKind, .none)
        XCTAssertNil(disconnected.percent)
        XCTAssertNil(disconnected.voltageVolts)
        XCTAssertFalse(disconnected.hasAnyData)

        // Case 2: Disconnected from vehicle BLE, Xiaoha enabled & fresh -> .xiaohaBLE
        let xiaoha = XiaohaAdvertisementParser.parse(name: "HBB1000000001SOC051", deviceID: "X1", rssi: -60, uptime: 95.0)!
        let xiaohaOnly = resolver.resolve(
            isDemoMode: false, demoPercent: nil, demoVoltage: nil,
            bleConnected: false, bleBatteryPercent: nil, bleVoltageVolts: nil, blePowerWatts: nil,
            xiaohaReading: xiaoha, config: cfg, uptime: 100.0
        )
        XCTAssertEqual(xiaohaOnly.sourceKind, .xiaohaBLE)
        XCTAssertEqual(xiaohaOnly.percent, 51)
        XCTAssertNil(xiaohaOnly.voltageVolts)
        XCTAssertFalse(xiaohaOnly.isEstimated)

        // Case 3: Xiaoha stale (> TTL) -> falls back to .none
        let xiaohaStale = resolver.resolve(
            isDemoMode: false, demoPercent: nil, demoVoltage: nil,
            bleConnected: false, bleBatteryPercent: nil, bleVoltageVolts: nil, blePowerWatts: nil,
            xiaohaReading: xiaoha, config: cfg, uptime: 500.0
        )
        XCTAssertEqual(xiaohaStale.sourceKind, .none)
        XCTAssertNil(xiaohaStale.percent)

        // Case 4: BLE connected WITHOUT metering module (0xB5 == 0%) + 73.89V -> .voltageEstimated + mandatory voltage
        cfg.xiaohaEnabled = false
        let noMeter = resolver.resolve(
            isDemoMode: false, demoPercent: nil, demoVoltage: nil,
            bleConnected: true, bleBatteryPercent: 0, bleVoltageVolts: 73.89, blePowerWatts: 0,
            xiaohaReading: nil, config: cfg, uptime: 110.0
        )
        XCTAssertEqual(noMeter.sourceKind, .voltageEstimated)
        XCTAssertTrue(noMeter.isEstimated)
        XCTAssertTrue(noMeter.alwaysShowVoltage)
        XCTAssertEqual(noMeter.voltageVolts ?? 0, 73.89, accuracy: 0.01)
        XCTAssertEqual(noMeter.nominalVoltage, 72)
        XCTAssertNotNil(noMeter.percent)

        // Case 5: BLE connected WITH Xiaoha enabled -> Xiaoha SOC + live BLE voltage combined!
        cfg.xiaohaEnabled = true
        let combo = resolver.resolve(
            isDemoMode: false, demoPercent: nil, demoVoltage: nil,
            bleConnected: true, bleBatteryPercent: 0, bleVoltageVolts: 73.89, blePowerWatts: 0,
            xiaohaReading: xiaoha, config: cfg, uptime: 110.0
        )
        XCTAssertEqual(combo.sourceKind, .xiaohaBLE)
        XCTAssertEqual(combo.percent, 51)
        XCTAssertEqual(combo.voltageVolts ?? 0, 73.89, accuracy: 0.01)
        XCTAssertFalse(combo.isEstimated)

        // Case 6: BLE connected WITH factory metering module (0xB5 == 84%) -> .vehicleBLE + live voltage
        cfg.xiaohaEnabled = false
        let native = resolver.resolve(
            isDemoMode: false, demoPercent: nil, demoVoltage: nil,
            bleConnected: true, bleBatteryPercent: 84, bleVoltageVolts: 78.5, blePowerWatts: 400,
            xiaohaReading: nil, config: cfg, uptime: 120.0
        )
        XCTAssertEqual(native.sourceKind, .vehicleBLE)
        XCTAssertEqual(native.percent, 84)
        XCTAssertEqual(native.voltageVolts ?? 0, 78.5, accuracy: 0.01)
        XCTAssertFalse(native.isEstimated)

        // Verify resolveBatteryPresentation NEVER leaks phone batteryLevel when disconnected
        let gpsSnapWithHighPhoneBattery = TelemetrySnapshot(
            speedKmh: 28.0,
            telemetrySource: .gpsIMU,
            vehicleBatteryPercent: nil,
            vehicleBatteryVoltage: nil,
            batterySourceKind: .none,
            bleConnected: false,
            batteryLevel: 0.99
        )
        let pres = resolveBatteryPresentation(s: gpsSnapWithHighPhoneBattery)
        XCTAssertFalse(pres.hasData)
        XCTAssertNil(pres.percent)
        XCTAssertEqual(pres.percentText, "--")
        XCTAssertEqual(pres.compactLabel, "电量 --")
    }

    func testBLEVoltagePollingFallbackProbeAndNeverProbesDis0x1A() throws {
        let timing = NinebotBLETelemetryClient.TimingConfig(
            authTimeoutSec: 1.0,
            requestTimeoutSec: 0.05,
            pollIntervalSec: 0.01,
            registerCooldownSec: 10.0,
            maxConsecutiveTimeouts: 4,
            maxConsecutiveMACErrors: 2,
            reconnectBaseDelaySec: 0.06,
            reconnectMaxDelaySec: 0.12
        )

        // Part A: Real-vehicle primary register DIS 0x01:0x33 returns 73.90 V (7390)
        do {
            let transport = MockBLETransport()
            let vehicle = try MockNinebotV2VehicleResponder(sn: Self.vecSN, bleKeyHex: Self.vecBLEKeyHex16)
            vehicle.setRegister(board: 0x01, register: 0x26, uint16LE: 120)
            vehicle.setRegister(board: 0x01, register: 0xB5, uint16LE: 0)    // no metering module
            vehicle.setRegister(board: 0x01, register: 0x33, uint16LE: 7390) // 73.90 V
            vehicle.attach(to: transport)

            let client = NinebotBLETelemetryClient(transport: transport, timing: timing)
            client.connect(credentials: NinebotBLECredentials(sn: Self.vecSN, bleKeyHex: Self.vecBLEKeyHex16), profile: .defaultTwoWheeler)

            let deadline = Date().addingTimeInterval(2.5)
            while Date() < deadline {
                if client.telemetry.packVoltageVolts != nil && client.telemetry.batteryPercent != nil { break }
                Thread.sleep(forTimeInterval: 0.015)
            }
            XCTAssertTrue(client.state.isConnected)
            XCTAssertEqual(client.telemetry.packVoltageVolts ?? 0, 73.90, accuracy: 0.01)
            XCTAssertEqual(client.telemetry.batteryPercent, 0)
            XCTAssertTrue(client.telemetry.activeVoltageSourceDesc?.contains("0x01:0x33") == true)
            client.disconnect()
            client.syncBarrier()
            XCTAssertNil(client.telemetry.packVoltageVolts)
            XCTAssertNil(client.telemetry.batteryPercent)
        }

        // Part B: DIS 0x01:0x33 times out, BMS 0x07/0x06/0x05:0x1A time out -> falls back to DIS 0x01:0xB1 (71.41V)
        // WITHOUT dropping the link AND NEVER probing DIS 0x01:0x1A (dashboard firmware version)!
        do {
            let transport = MockBLETransport()
            let vehicle = try MockNinebotV2VehicleResponder(sn: Self.vecSN, bleKeyHex: Self.vecBLEKeyHex16)
            vehicle.setRegister(board: 0x01, register: 0x26, uint16LE: 200)
            vehicle.setRegister(board: 0x01, register: 0xB5, uint16LE: 0)
            vehicle.dropRegister(board: 0x01, register: 0x33)
            vehicle.dropRegister(board: 0x07, register: 0x1A)
            vehicle.dropRegister(board: 0x06, register: 0x1A)
            vehicle.dropRegister(board: 0x05, register: 0x1A)
            vehicle.setRegister(board: 0x01, register: 0xB1, uint16LE: 7141) // 71.41 V lead-acid fallback
            vehicle.attach(to: transport)

            let client = NinebotBLETelemetryClient(transport: transport, timing: timing)
            client.connect(credentials: NinebotBLECredentials(sn: Self.vecSN, bleKeyHex: Self.vecBLEKeyHex16), profile: .defaultTwoWheeler)

            let deadline = Date().addingTimeInterval(3.5)
            while Date() < deadline {
                if let v = client.telemetry.packVoltageVolts, v > 70.0 { break }
                Thread.sleep(forTimeInterval: 0.02)
            }
            XCTAssertTrue(client.state.isConnected)
            XCTAssertEqual(transport.connectCount, 1, "Fallback probe timeouts must not trigger reconnect")
            XCTAssertEqual(client.telemetry.packVoltageVolts ?? 0, 71.41, accuracy: 0.01)
            XCTAssertTrue(client.telemetry.activeVoltageSourceDesc?.contains("0x01:0xB1") == true)

            for req in vehicle.auditedRequests where !req.isHandshake {
                XCTAssertEqual(req.command, 0x01, "Strictly read-only")
                XCTAssertFalse(req.board == 0x01 && req.register == 0x1A, "Must NEVER probe DIS 0x01:0x1A as voltage")
            }
            client.disconnect()
            client.syncBarrier()
        }
    }

    func testBladeSportThemePowerBandDualModeSmoothSwitchAndKeepouts() throws {
        final class TestMockCanvas: DashCanvas {
            var screen: DashScreenProfile = .fiveInch
            func save() {}
            func restore() {}
            func translate(dx: Double, dy: Double) {}
            func scale(sx: Double, sy: Double) {}
            func clipRect(rect: DashRect) {}
            func clipPath(path: DashPath, evenOdd: Bool) {}
            func clipStrokedPath(path: DashPath, lineWidth: Double, cap: DashLineCap, join: DashLineJoin) {}
            func clipOutKeepouts() {}
            func clipOutNinebotKeepouts() {}
            func setShadow(blur: Double, color: DashColor) {}
            func clearShadow() {}
            func fillRect(rect: DashRect, color: DashColor) {}
            func fillPath(path: DashPath, color: DashColor) {}
            func strokePath(path: DashPath, color: DashColor, lineWidth: Double, cap: DashLineCap, join: DashLineJoin, dash: [Double]?) {}
            func fillCircle(cx: Double, cy: Double, radius: Double, color: DashColor) {}
            func drawLine(x1: Double, y1: Double, x2: Double, y2: Double, color: DashColor, width: Double, cap: DashLineCap) {}
            func drawArc(cx: Double, cy: Double, radius: Double, startDeg: Double, endDeg: Double, color: DashColor, lineWidth: Double, cap: DashLineCap) {}
            func drawPill(rect: DashRect, fill: DashColor, stroke: DashColor, radius: Double) {}
            func drawSolidCard(rect: DashRect, fill: DashColor, stroke: DashColor, radius: Double) {}
            func drawGlassCard(rect: DashRect) {}
            func fillLinearGradient(rect: DashRect, x1: Double, y1: Double, x2: Double, y2: Double, colors: [DashColor], locations: [Double]?) {}
            func drawRadialGlow(cx: Double, cy: Double, radius: Double, innerColor: DashColor, outerColor: DashColor) {}
            func drawRadialGradient(cx: Double, cy: Double, radius: Double, colors: [DashColor], locations: [Double]) {}
            func drawText(text: String, x: Double, y: Double, size: Double, weight: DashFontWeight, color: DashColor, align: DashTextAlign, monoDigits: Bool, glowColor: DashColor?, skew: Double, kern: Double, strokeColor: DashColor?, strokeWidthPercent: Double) {}
            func drawGradientText(text: String, x: Double, y: Double, size: Double, colors: [DashColor], glowColor: DashColor, skew: Double, align: DashTextAlign, kern: Double, horizontal: Bool) {}
            func drawImage(name: String, cx: Double, cy: Double, width: Double, height: Double, anchorX: Double, anchorY: Double, rotationDeg: Double, scaleX: Double, scaleY: Double, alpha: Double, additive: Bool) {}
        }

        // 1. ReactiveThemeState: snaps on first frame, cross-fades power <-> G-force, snaps after long gaps
        let mockCanvas = TestMockCanvas()
        let fx = ReactiveThemeState()
        let power = PowerFXState()
        let t0 = Date(timeIntervalSinceReferenceDate: 1_000)
        let ble = TelemetrySnapshot(
            speedKmh: 45, longitudinalG: 0.1, telemetrySource: .vehicleBLE,
            vehiclePowerWatts: 1500, peakPowerWatts: 2800, vehicleBatteryPercent: 80, bleConnected: true, timestamp: t0
        )
        _ = beginReactiveThemeFrame(themeKey: "blade", canvas: mockCanvas, state: fx, powerFX: power, s: ble)
        XCTAssertEqual(fx.powerMix, 1.0, accuracy: 1e-9)
        XCTAssertEqual(fx.scaleKW, 3.0, accuracy: 1e-9)
        XCTAssertEqual(fx.loadOutFrac, 0.5, accuracy: 1e-6)

        var gps = TelemetrySnapshot(speedKmh: 45, longitudinalG: 0.4, telemetrySource: .gpsIMU, bleConnected: false)
        gps.timestamp = t0.addingTimeInterval(0.05)
        _ = beginReactiveThemeFrame(themeKey: "blade", canvas: mockCanvas, state: fx, powerFX: power, s: gps)
        XCTAssertGreaterThan(fx.powerMix, 0.5, "power -> accel switch must cross-fade, not hard cut")
        XCTAssertLessThan(fx.powerMix, 1.0)
        for i in 2...35 {
            gps.timestamp = t0.addingTimeInterval(0.05 * Double(i))
            _ = beginReactiveThemeFrame(themeKey: "blade", canvas: mockCanvas, state: fx, powerFX: power, s: gps)
        }
        XCTAssertLessThan(fx.powerMix, 0.01)
        XCTAssertEqual(fx.loadOutFrac, 0.37 / 0.55, accuracy: 0.02)

        gps.timestamp = t0.addingTimeInterval(10.0)
        gps.longitudinalG = -0.60
        _ = beginReactiveThemeFrame(themeKey: "blade", canvas: mockCanvas, state: fx, powerFX: power, s: gps)
        XCTAssertEqual(fx.loadOutFrac, 0.0, accuracy: 1e-9)
        XCTAssertEqual(fx.loadRegenFrac, 1.0, accuracy: 1e-9)

        // 2. Rendered frames keep both native keep-out zones completely empty (pure black) in both modes
        let renderer = DashboardRenderer()
        for snap in [ble, gps] {
            let pb = try XCTUnwrap(renderer.renderPixelBuffer(snapshot: snap, theme: .bladeSport))
            CVPixelBufferLockBaseAddress(pb, .readOnly)
            defer { CVPixelBufferUnlockBaseAddress(pb, .readOnly) }
            let base = try XCTUnwrap(CVPixelBufferGetBaseAddress(pb)).assumingMemoryBound(to: UInt8.self)
            let bpr = CVPixelBufferGetBytesPerRow(pb)
            var lit = 0
            for y in stride(from: 0, to: 260, by: 2) {
                for x in stride(from: 0, to: 848, by: 2) {
                    let inTop = y < 44
                    let inBox = x >= 642 && x < 844 && y >= 44
                    guard inTop || inBox else { continue }
                    let o = y * bpr + x * 4
                    if Int(base[o]) + Int(base[o + 1]) + Int(base[o + 2]) > 12 { lit += 1 }
                }
            }
            XCTAssertEqual(lit, 0, "blade theme drew into a native keep-out zone")
        }
    }

    func testKinetikRaceThemePowerRingDualModeSmoothSwitchAndKeepouts() throws {
        // 1. Animation state: snaps on first frame, smoothly cross-fades power -> G-force, snaps after long gaps
        let fx = KinetikFXState()
        let power = PowerFXState()
        let t0 = Date(timeIntervalSinceReferenceDate: 2_000)
        let ble = TelemetrySnapshot(
            speedKmh: 58, maxSpeedKmh: 74, avgSpeedKmh: 46, tripDistanceKm: 18.4,
            longitudinalG: 0.12, telemetrySource: .vehicleBLE,
            vehiclePowerWatts: 1800, peakPowerWatts: 3000, peakRegenWatts: -620,
            vehicleBatteryPercent: 78, vehicleBatteryVoltage: 76.8,
            batterySourceKind: .vehicleBLE, vehicleRangeKm: 52.0,
            bleConnected: true, timestamp: t0
        )
        let rBle = computePowerReading(state: power, s: ble)
        updateKinetikFX(fx: fx, s: ble, reading: rBle, bat: resolveBatteryPresentation(s: ble))
        XCTAssertEqual(fx.powerMix, 1.0, accuracy: 1e-9)
        XCTAssertEqual(fx.scaleKW, 3.0, accuracy: 1e-9)
        XCTAssertEqual(fx.outputFill, 0.6, accuracy: 1e-6)
        XCTAssertEqual(fx.regenFill, 0.0, accuracy: 1e-9)

        // Switching to GPS-only (no power) must cross-fade smoothly rather than hard-cutting in one frame
        var gps = TelemetrySnapshot(
            speedKmh: 58, maxSpeedKmh: 74, avgSpeedKmh: 46, tripDistanceKm: 18.4,
            longitudinalG: 0.34, telemetrySource: .gpsIMU, bleConnected: false,
            timestamp: t0.addingTimeInterval(0.05)
        )
        updateKinetikFX(fx: fx, s: gps, reading: computePowerReading(state: power, s: gps), bat: resolveBatteryPresentation(s: gps))
        XCTAssertGreaterThan(fx.powerMix, 0.5, "power -> G-force switch must cross-fade smoothly")
        XCTAssertLessThan(fx.powerMix, 1.0)
        for i in 2...30 {
            gps.timestamp = t0.addingTimeInterval(0.05 * Double(i))
            updateKinetikFX(fx: fx, s: gps, reading: computePowerReading(state: power, s: gps), bat: resolveBatteryPresentation(s: gps))
        }
        XCTAssertLessThan(fx.powerMix, 0.01)
        let expectedG = (0.34 - 0.03) / (0.65 - 0.03)
        XCTAssertEqual(fx.outputFill, expectedG, accuracy: 0.015)
        XCTAssertEqual(fx.holdFill, expectedG, accuracy: 0.015, "peak hold must share G-force deadzone scale")

        // Long gap (> 2s) snaps directly to braking G-force target without stale state
        gps.timestamp = t0.addingTimeInterval(10.0)
        gps.longitudinalG = -0.65
        updateKinetikFX(fx: fx, s: gps, reading: computePowerReading(state: power, s: gps), bat: resolveBatteryPresentation(s: gps))
        XCTAssertEqual(fx.outputFill, 0.0, accuracy: 1e-9)
        XCTAssertEqual(fx.regenFill, 1.0, accuracy: 1e-9)

        // 2. Rendered frames keep both Ninebot native keep-out zones strictly empty (pure black)
        let renderer = DashboardRenderer()
        let redlineBle = TelemetrySnapshot(
            speedKmh: 74, maxSpeedKmh: 76, avgSpeedKmh: 48, tripDistanceKm: 28.9,
            longitudinalG: 0.58, telemetrySource: .vehicleBLE,
            vehiclePowerWatts: 3300, peakPowerWatts: 3400,
            vehicleBatteryPercent: 72, vehicleRangeKm: 48.5,
            bleConnected: true, timestamp: t0.addingTimeInterval(20.0)
        )
        for snap in [ble, redlineBle, gps] {
            let pb = try XCTUnwrap(renderer.renderPixelBuffer(snapshot: snap, theme: .kinetikRace))
            CVPixelBufferLockBaseAddress(pb, .readOnly)
            defer { CVPixelBufferUnlockBaseAddress(pb, .readOnly) }
            let base = try XCTUnwrap(CVPixelBufferGetBaseAddress(pb)).assumingMemoryBound(to: UInt8.self)
            let bpr = CVPixelBufferGetBytesPerRow(pb)
            var lit = 0
            for y in stride(from: 0, to: 260, by: 2) {
                for x in stride(from: 0, to: 848, by: 2) {
                    let inTop = y < 44
                    let inBox = x >= 642 && x < 844 && y >= 44
                    guard inTop || inBox else { continue }
                    let o = y * bpr + x * 4
                    if Int(base[o]) + Int(base[o + 1]) + Int(base[o + 2]) > 12 { lit += 1 }
                }
            }
            XCTAssertEqual(lit, 0, "kinetik theme drew into a native keep-out zone")
        }
    }

    func testVirtualCockpitThemeDualModeSmoothSwitchAndKeepouts() throws {
        // 1. Animation state: snaps on first frame, smoothly cross-fades power -> G-force, snaps after long gaps
        let fx = VirtualCockpitFXState()
        let power = PowerFXState()
        let t0 = Date(timeIntervalSinceReferenceDate: 3_000)
        let ble = TelemetrySnapshot(
            speedKmh: 48, maxSpeedKmh: 76, avgSpeedKmh: 44, tripDistanceKm: 15.2,
            headingDegrees: 128, longitudinalG: 0.14, telemetrySource: .vehicleBLE,
            vehiclePowerWatts: 1500, peakPowerWatts: 3000, peakRegenWatts: -620,
            vehicleBatteryPercent: 80, vehicleBatteryVoltage: 77.2,
            batterySourceKind: .vehicleBLE, vehicleRangeKm: 56.0,
            bleConnected: true, timestamp: t0, maxScaleKmh: 80
        )
        let rBle = computePowerReading(state: power, s: ble)
        updateVirtualCockpitFX(fx: fx, s: ble, reading: rBle, bat: resolveBatteryPresentation(s: ble))
        XCTAssertEqual(fx.powerMix, 1.0, accuracy: 1e-9)
        XCTAssertEqual(fx.speedFrac, 0.6, accuracy: 1e-6)
        XCTAssertEqual(fx.powerOutFill, 0.5, accuracy: 1e-6)
        XCTAssertEqual(fx.batFill, 0.8, accuracy: 1e-6)

        // Switching to GPS-only (no power, no battery) must cross-fade smoothly rather than hard-cutting
        var gps = TelemetrySnapshot(
            speedKmh: 52, maxSpeedKmh: 62, avgSpeedKmh: 35, tripDistanceKm: 8.4,
            headingDegrees: 215, longitudinalG: 0.36, telemetrySource: .gpsIMU,
            bleConnected: false, timestamp: t0.addingTimeInterval(0.05), maxScaleKmh: 80
        )
        updateVirtualCockpitFX(fx: fx, s: gps, reading: computePowerReading(state: power, s: gps), bat: resolveBatteryPresentation(s: gps))
        XCTAssertGreaterThan(fx.powerMix, 0.5, "power -> G-force switch must cross-fade smoothly")
        XCTAssertLessThan(fx.powerMix, 1.0)
        for i in 2...30 {
            gps.timestamp = t0.addingTimeInterval(0.05 * Double(i))
            updateVirtualCockpitFX(fx: fx, s: gps, reading: computePowerReading(state: power, s: gps), bat: resolveBatteryPresentation(s: gps))
        }
        XCTAssertLessThan(fx.powerMix, 0.01)
        let expectedG = (0.36 - 0.03) / (0.65 - 0.03)
        XCTAssertEqual(fx.powerOutFill, expectedG, accuracy: 0.015)

        // Long gap (> 2s) snaps directly to braking G-force target
        gps.timestamp = t0.addingTimeInterval(10.0)
        gps.longitudinalG = -0.65
        updateVirtualCockpitFX(fx: fx, s: gps, reading: computePowerReading(state: power, s: gps), bat: resolveBatteryPresentation(s: gps))
        XCTAssertEqual(fx.powerOutFill, 0.0, accuracy: 1e-9)
        XCTAssertEqual(fx.powerRegFill, 1.0, accuracy: 1e-9)

        // 2. Rendered frames keep both Ninebot native keep-out zones strictly empty (pure black)
        let renderer = DashboardRenderer()
        let redlineBle = TelemetrySnapshot(
            speedKmh: 74, maxSpeedKmh: 76, avgSpeedKmh: 48, tripDistanceKm: 28.9,
            headingDegrees: 285, longitudinalG: 0.58, telemetrySource: .vehicleBLE,
            vehiclePowerWatts: 3250, peakPowerWatts: 3420,
            vehicleBatteryPercent: 72, vehicleRangeKm: 48.5,
            bleConnected: true, timestamp: t0.addingTimeInterval(20.0), maxScaleKmh: 80
        )
        for snap in [ble, redlineBle, gps] {
            let pb = try XCTUnwrap(renderer.renderPixelBuffer(snapshot: snap, theme: .virtualCockpit))
            CVPixelBufferLockBaseAddress(pb, .readOnly)
            defer { CVPixelBufferUnlockBaseAddress(pb, .readOnly) }
            let base = try XCTUnwrap(CVPixelBufferGetBaseAddress(pb)).assumingMemoryBound(to: UInt8.self)
            let bpr = CVPixelBufferGetBytesPerRow(pb)
            var lit = 0
            for y in stride(from: 0, to: 260, by: 2) {
                for x in stride(from: 0, to: 848, by: 2) {
                    let inTop = y < 44
                    let inBox = x >= 642 && x < 844 && y >= 44
                    guard inTop || inBox else { continue }
                    let o = y * bpr + x * 4
                    if Int(base[o]) + Int(base[o + 1]) + Int(base[o + 2]) > 12 { lit += 1 }
                }
            }
            XCTAssertEqual(lit, 0, "cockpit theme drew into a native keep-out zone")
        }
    }

    func testWarpTunnelThemeDynamicMotionDualModeKeepoutsAndFrameGate() throws {
        let fx = WarpTunnelFXState()
        let power = PowerFXState()
        let t0 = Date(timeIntervalSinceReferenceDate: 4_000)

        // 1. First frame snaps cleanly, then continuous ambient tunnel motion advances even at 0 km/h
        var idle = TelemetrySnapshot(
            speedKmh: 0, maxSpeedKmh: 0, avgSpeedKmh: 0, tripDistanceKm: 0,
            headingDegrees: 90, longitudinalG: 0, telemetrySource: .vehicleBLE,
            vehiclePowerWatts: 0, peakPowerWatts: 0, peakRegenWatts: 0,
            vehicleBatteryPercent: 86, vehicleRangeKm: 64.0,
            bleConnected: true, timestamp: t0, maxScaleKmh: 80
        )
        updateWarpTunnelFX(fx: fx, s: idle, reading: computePowerReading(state: power, s: idle), bat: resolveBatteryPresentation(s: idle))
        XCTAssertEqual(fx.powerMix, 1.0, accuracy: 1e-9)
        XCTAssertEqual(fx.speedFrac, 0.0, accuracy: 1e-9)
        let idlePhase0 = fx.warpPhase
        let idleStar0 = fx.starPhase

        idle.timestamp = t0.addingTimeInterval(0.10)
        updateWarpTunnelFX(fx: fx, s: idle, reading: computePowerReading(state: power, s: idle), bat: resolveBatteryPresentation(s: idle))
        let idleDelta = (fx.warpPhase - idlePhase0 + 1.0).truncatingRemainder(dividingBy: 1.0)
        XCTAssertGreaterThan(idleDelta, 0.005, "dynamic warp tunnel must drift smoothly even when parked")
        XCTAssertNotEqual(fx.starPhase, idleStar0)

        // 2. High-speed cruise + right turn accelerates tunnel velocity & banks vanishing point subtly
        let fast = TelemetrySnapshot(
            speedKmh: 64, maxSpeedKmh: 68, avgSpeedKmh: 45, tripDistanceKm: 18.2,
            headingDegrees: 112, longitudinalG: 0.45, telemetrySource: .vehicleBLE,
            vehiclePowerWatts: 2400, peakPowerWatts: 3000, peakRegenWatts: -600,
            vehicleBatteryPercent: 78, vehicleBatteryVoltage: 77.6,
            batterySourceKind: .vehicleBLE, vehicleRangeKm: 52.0,
            bleConnected: true, timestamp: t0.addingTimeInterval(0.20), maxScaleKmh: 80
        )
        let phaseBeforeFast = fx.warpPhase
        updateWarpTunnelFX(fx: fx, s: fast, reading: computePowerReading(state: power, s: fast), bat: resolveBatteryPresentation(s: fast))
        let fastDelta = (fx.warpPhase - phaseBeforeFast + 1.0).truncatingRemainder(dividingBy: 1.0)
        XCTAssertGreaterThan(fastDelta, idleDelta * 2.0, "warp tunnel must accelerate noticeably with speed & power")
        XCTAssertLessThan(abs(fx.rollOffset), 14.01)
        XCTAssertNotEqual(fx.rollOffset, 0.0, "turning at speed introduces damped vanishing-point parallax")

        // 3. Smooth cross-fade from BLE power -> GPS-only G-force (no single-frame hard cut)
        var gps = TelemetrySnapshot(
            speedKmh: 52, maxSpeedKmh: 62, avgSpeedKmh: 36, tripDistanceKm: 9.1,
            headingDegrees: 112, longitudinalG: 0.36, telemetrySource: .gpsIMU,
            bleConnected: false, batteryLevel: 0.80,
            timestamp: t0.addingTimeInterval(0.25), maxScaleKmh: 80
        )
        updateWarpTunnelFX(fx: fx, s: gps, reading: computePowerReading(state: power, s: gps), bat: resolveBatteryPresentation(s: gps))
        XCTAssertGreaterThan(fx.powerMix, 0.5)
        XCTAssertLessThan(fx.powerMix, 1.0)
        for i in 2...30 {
            gps.timestamp = t0.addingTimeInterval(0.20 + 0.05 * Double(i))
            updateWarpTunnelFX(fx: fx, s: gps, reading: computePowerReading(state: power, s: gps), bat: resolveBatteryPresentation(s: gps))
        }
        XCTAssertLessThan(fx.powerMix, 0.01)

        // 4. DashboardFrameGate keeps smooth ~12.5 FPS idle cadence for continuous dynamic warp theme
        let gate = DashboardFrameGate(idleKeepaliveInterval: 0.5)
        let parked = TelemetrySnapshot(speedKmh: 0.0, longitudinalG: 0.0, vehiclePowerWatts: 0.0, isSimulated: false)
        XCTAssertTrue(gate.shouldSend(snapshot: parked, theme: .warpTunnel, uptime: 300.0))
        XCTAssertFalse(gate.shouldSend(snapshot: parked, theme: .warpTunnel, uptime: 300.04))
        XCTAssertTrue(gate.shouldSend(snapshot: parked, theme: .warpTunnel, uptime: 300.09))

        // 5. Spec v3.3: Continuous dynamic warp tunnel expands FX full-screen across keep-out zones
        let renderer = DashboardRenderer()
        let redline = TelemetrySnapshot(
            speedKmh: 76, maxSpeedKmh: 78, avgSpeedKmh: 50, tripDistanceKm: 28.9,
            headingDegrees: 285, longitudinalG: 0.62, telemetrySource: .vehicleBLE,
            vehiclePowerWatts: 3350, peakPowerWatts: 3500,
            vehicleBatteryPercent: 72, vehicleRangeKm: 48.5,
            bleConnected: true, timestamp: t0.addingTimeInterval(20.0), maxScaleKmh: 80
        )
        let regen = TelemetrySnapshot(
            speedKmh: 32, maxSpeedKmh: 78, avgSpeedKmh: 44, tripDistanceKm: 29.4,
            headingDegrees: 305, longitudinalG: -0.58, telemetrySource: .vehicleBLE,
            vehiclePowerWatts: -720, peakPowerWatts: 3500, peakRegenWatts: -840,
            vehicleBatteryPercent: 73, vehicleRangeKm: 49.0,
            bleConnected: true, timestamp: t0.addingTimeInterval(30.0), maxScaleKmh: 80
        )
        for snap in [idle, fast, redline, regen, gps] {
            let pb = try XCTUnwrap(renderer.renderPixelBuffer(snapshot: snap, theme: .warpTunnel))
            CVPixelBufferLockBaseAddress(pb, .readOnly)
            defer { CVPixelBufferUnlockBaseAddress(pb, .readOnly) }
            let base = try XCTUnwrap(CVPixelBufferGetBaseAddress(pb)).assumingMemoryBound(to: UInt8.self)
            let bpr = CVPixelBufferGetBytesPerRow(pb)
            var lit = 0
            for y in stride(from: 0, to: 260, by: 2) {
                for x in stride(from: 0, to: 848, by: 2) {
                    let inTop = y < 44
                    let inBox = x >= 642 && x < 844 && y >= 44
                    guard inTop || inBox else { continue }
                    let o = y * bpr + x * 4
                    if Int(base[o]) + Int(base[o + 1]) + Int(base[o + 2]) > 12 { lit += 1 }
                }
            }
            XCTAssertGreaterThan(lit, 0, "continuousDynamic warp tunnel must spread FX full-screen across keep-out zones per Spec v3.3")
        }
    }

    func testAuroraChordContinuousDynamicMotionAndFullScreenSpread() throws {
        let gate = DashboardFrameGate(idleKeepaliveInterval: 0.5)
        let t0 = Date(timeIntervalSinceReferenceDate: 50_000.0)
        let parked0 = TelemetrySnapshot(speedKmh: 0.0, longitudinalG: 0.0, vehiclePowerWatts: 0.0, timestamp: t0, isSimulated: false)
        XCTAssertTrue(gate.shouldSend(snapshot: parked0, theme: .auroraChord, uptime: 500.0))
        XCTAssertFalse(gate.shouldSend(snapshot: parked0, theme: .auroraChord, uptime: 500.04))
        XCTAssertTrue(gate.shouldSend(snapshot: parked0, theme: .auroraChord, uptime: 500.09))

        let renderer = DashboardRenderer()
        let pb0 = try XCTUnwrap(renderer.renderPixelBuffer(snapshot: parked0, theme: .auroraChord))
        let cg0 = try XCTUnwrap(renderer.makeCGImage(from: pb0))
        let jpg0 = try XCTUnwrap(renderer.encodeJPEG(from: cg0, quality: 0.85))

        var parked1 = parked0
        parked1.timestamp = t0.addingTimeInterval(0.35)
        let pb1 = try XCTUnwrap(renderer.renderPixelBuffer(snapshot: parked1, theme: .auroraChord))
        let cg1 = try XCTUnwrap(renderer.makeCGImage(from: pb1))
        let jpg1 = try XCTUnwrap(renderer.encodeJPEG(from: cg1, quality: 0.85))
        XCTAssertNotEqual(jpg0, jpg1, "AuroraChord must continuously animate even when parked at 0 km/h")

        let regen = TelemetrySnapshot(
            speedKmh: 34.0, maxSpeedKmh: 72.0, avgSpeedKmh: 40.0, tripDistanceKm: 16.4,
            headingDegrees: 305.0, longitudinalG: -0.45, telemetrySource: .vehicleBLE,
            vehiclePowerWatts: -680.0, peakPowerWatts: 3200.0, peakRegenWatts: -750.0,
            vehicleBatteryPercent: 76, vehicleBatteryVoltage: 77.2, vehicleRangeKm: 51.0,
            bleConnected: true, timestamp: t0.addingTimeInterval(1.2), tirePressure: .samplePreview
        )
        let pbRegen = try XCTUnwrap(renderer.renderPixelBuffer(snapshot: regen, theme: .auroraChord))
        CVPixelBufferLockBaseAddress(pbRegen, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(pbRegen, .readOnly) }
        let base = try XCTUnwrap(CVPixelBufferGetBaseAddress(pbRegen)).assumingMemoryBound(to: UInt8.self)
        let bpr = CVPixelBufferGetBytesPerRow(pbRegen)
        var keepoutLit = 0
        for y in stride(from: 0, to: 260, by: 2) {
            for x in stride(from: 0, to: 848, by: 2) {
                let inTop = y < 44
                let inBox = x >= 642 && x < 844 && y >= 44
                guard inTop || inBox else { continue }
                let o = y * bpr + x * 4
                if Int(base[o]) + Int(base[o + 1]) + Int(base[o + 2]) > 12 {
                    keepoutLit += 1
                }
            }
        }
        XCTAssertGreaterThan(keepoutLit, 0, "AuroraChord must spread full-screen dynamic field across keep-out zones per Spec v3.3")

        // Verify 60 consecutive 30-FPS frames across multiple warpPhase 1->0 wraps & drive->regen transitions have zero twitch spikes
        let smoothRenderer = DashboardRenderer()
        var prevBytes: [UInt8]? = nil
        var maxFrameMeanAbsDiff = 0.0
        for f in 0..<60 {
            let tSec = Double(f) / 30.0
            let power = 700.0 * cos(tSec * 2.2) // crosses +700W -> 0W -> -700W smoothly
            let frameSnap = TelemetrySnapshot(
                speedKmh: 46.0,
                maxSpeedKmh: 68.0,
                avgSpeedKmh: 38.0,
                tripDistanceKm: 12.0 + tSec * 0.012,
                headingDegrees: 120.0,
                longitudinalG: power / 2200.0,
                telemetrySource: .vehicleBLE,
                vehiclePowerWatts: power,
                peakPowerWatts: 2800.0,
                vehicleBatteryPercent: 82,
                vehicleRangeKm: 54.0,
                bleConnected: true,
                timestamp: t0.addingTimeInterval(10.0 + tSec),
                tirePressure: .samplePreview
            )
            let pb = try XCTUnwrap(smoothRenderer.renderPixelBuffer(snapshot: frameSnap, theme: .auroraChord))
            CVPixelBufferLockBaseAddress(pb, .readOnly)
            let ptr = try XCTUnwrap(CVPixelBufferGetBaseAddress(pb)).assumingMemoryBound(to: UInt8.self)
            let rowBytes = CVPixelBufferGetBytesPerRow(pb)
            // Sample pure background field above midLoadSlot (y: 0..<265, excluding hero speed & header text)
            var cur: [UInt8] = []
            cur.reserveCapacity(3600 * 3)
            for y in stride(from: 0, to: 265, by: 4) {
                for x in stride(from: 0, to: 848, by: 4) {
                    if y >= 50 && y <= 258 && x <= 610 { continue }
                    let o = y * rowBytes + x * 4
                    cur.append(ptr[o])
                    cur.append(ptr[o + 1])
                    cur.append(ptr[o + 2])
                }
            }
            CVPixelBufferUnlockBaseAddress(pb, .readOnly)
            if let prev = prevBytes {
                var diffSum = 0
                for idx in 0..<cur.count {
                    diffSum += abs(Int(cur[idx]) - Int(prev[idx]))
                }
                let mad = Double(diffSum) / Double(cur.count)
                if mad > maxFrameMeanAbsDiff {
                    maxFrameMeanAbsDiff = mad
                }
            }
            prevBytes = cur
        }
        XCTAssertLessThan(maxFrameMeanAbsDiff, 0.8, "AuroraChord background silk transition must remain ultra-silky (<0.8 gray/frame) with zero wrap or power twitch (maxMAD=\(maxFrameMeanAbsDiff))")
    }

    func testPureMapThemeDaylightBackdropLeftSpeedAndFreeRideTileProjection() throws {
        XCTAssertEqual(
            NinebotTFTNaviThemeMode.followTheme.resolvedAppearance(forLightTheme: DashboardTheme.pureMap.isLightAppearance),
            .dayBlack
        )

        let gate = DashboardFrameGate(idleKeepaliveInterval: 0.5)
        let t0 = Date(timeIntervalSinceReferenceDate: 60_000.0)
        let parked0 = TelemetrySnapshot(speedKmh: 0.0, longitudinalG: 0.0, vehiclePowerWatts: 0.0, timestamp: t0, isSimulated: false)
        XCTAssertTrue(gate.shouldSend(snapshot: parked0, theme: .pureMap, uptime: 600.0))
        XCTAssertFalse(gate.shouldSend(snapshot: parked0, theme: .pureMap, uptime: 600.04))
        XCTAssertTrue(gate.shouldSend(snapshot: parked0, theme: .pureMap, uptime: 600.09))

        let renderer = DashboardRenderer()
        let pb0 = try XCTUnwrap(renderer.renderPixelBuffer(snapshot: parked0, theme: .pureMap))
        let cg0 = try XCTUnwrap(renderer.makeCGImage(from: pb0))
        let jpg0 = try XCTUnwrap(renderer.encodeJPEG(from: cg0, quality: 0.88))

        var parked1 = parked0
        parked1.timestamp = t0.addingTimeInterval(0.45)
        let pb1 = try XCTUnwrap(renderer.renderPixelBuffer(snapshot: parked1, theme: .pureMap))
        let cg1 = try XCTUnwrap(renderer.makeCGImage(from: pb1))
        let jpg1 = try XCTUnwrap(renderer.encodeJPEG(from: cg1, quality: 0.88))
        XCTAssertNotEqual(jpg0, jpg1, "PureMap must continuously animate its GPS location beacon even when parked at 0 km/h")

        let cs = CGColorSpaceCreateDeviceRGB()
        let bmpCtx = try XCTUnwrap(CGContext(
            data: nil, width: 16, height: 16, bitsPerComponent: 8, bytesPerRow: 64,
            space: cs, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ))
        bmpCtx.setFillColor(red: 246.0 / 255.0, green: 244.0 / 255.0, blue: 237.0 / 255.0, alpha: 1.0)
        bmpCtx.fill(CGRect(x: 0, y: 0, width: 16, height: 16))
        let srcImg = try XCTUnwrap(bmpCtx.makeImage())
        let pngData = try XCTUnwrap(renderer.encodeJPEG(from: srcImg, quality: 1.0))
        let decodedDay = try XCTUnwrap(DarkMapTileProcessor.decodeOriginalDaylight(pngData: pngData))
        XCTAssertEqual(decodedDay.width, 16)
        XCTAssertEqual(decodedDay.height, 16)

        let engine = CyclingNavigationEngine()
        let wgs = NavigationGeoPoint(latitude: 39.9896, longitude: 116.4810)
        let gcj = GeoCoordMath.wgs84ToGcj02(wgs)
        let cell = GeoCoordMath.quantizedTileCell(for: gcj, zoom: 16, gridStepPx: DarkMapTileProcessor.fullScreenGridStepPx)
        let align1024 = NavigationTileAlignment(zoom: cell.zoom, centerWorldPx: cell.centerWorldPx, token: 7, tileSizePx: 1024)
        let freeRideOut = engine.update(
            wgs84Point: wgs,
            gpsAccuracyMeters: 4.0,
            headingDegrees: 65.0,
            speedKmh: 28.0,
            uptime: 20.0,
            tileAlignment: align1024,
            simpleMode: false
        )
        XCTAssertEqual(freeRideOut.hudState.status, .idle)
        XCTAssertTrue(freeRideOut.hudState.hasMapBackdrop, "PureMap free-ride cruise must project live 1024x1024 street tiles even when status == .idle")
        XCTAssertEqual(freeRideOut.hudState.mapBackdropTilePx, 1024.0, accuracy: 0.01)
    }

    func testAllSixThemesRenderNoBatteryXiaohaAndVoltageEstimatedStates() throws {
        let renderer = DashboardRenderer()
        let snaps: [TelemetrySnapshot] = [
            TelemetrySnapshot(
                speedKmh: 38.0, telemetrySource: .gpsIMU,
                vehicleBatteryPercent: nil, vehicleBatteryVoltage: nil,
                batterySourceKind: .none, bleConnected: false, batteryLevel: 0.99
            ),
            TelemetrySnapshot(
                speedKmh: 38.0, telemetrySource: .gpsIMU,
                vehicleBatteryPercent: 46, vehicleBatteryVoltage: nil,
                batterySourceKind: .xiaohaBLE, bleConnected: false, batteryLevel: 0.99
            ),
            TelemetrySnapshot(
                speedKmh: 42.0, telemetrySource: .vehicleBLE,
                vehiclePowerWatts: 1200, vehicleBatteryPercent: 45,
                vehicleBatteryVoltage: 73.9, batterySourceKind: .voltageEstimated,
                batteryNominalVoltage: 72, batteryIsEstimated: true, bleConnected: true, batteryLevel: 0.99
            )
        ]
        for snap in snaps {
            for theme in DashboardTheme.allCases {
                let pb = try XCTUnwrap(renderer.renderPixelBuffer(snapshot: snap, theme: theme))
                let cg = try XCTUnwrap(renderer.makeCGImage(from: pb))
                let jpg = try XCTUnwrap(renderer.encodeJPEG(from: cg, quality: 0.85))
                XCTAssertGreaterThan(jpg.count, 5_000, "Failed rendering \(theme.rawValue) for \(snap.batterySourceKind.rawValue)")
            }
        }
    }

    func testMultiScreenModelsJPEGPacketizerScalerAndKCPLoopback() throws {
        // 1. Model presets & AspectFit geometry
        XCTAssertEqual(NinebotDashboardModel.fiveInch.defaultIP, "192.168.1.1")
        XCTAssertEqual(NinebotDashboardModel.fourThreeInch.defaultIP, "192.168.169.1")
        XCTAssertEqual(NinebotDashboardModel.fourThreeInch.maxFps, 10)
        XCTAssertEqual(NinebotDashboardModel.sevenInch.width, 1024)
        XCTAssertEqual(NinebotDashboardModel.sevenInch.height, 600)
        XCTAssertTrue(NinebotDashboardModel.isKnownDefaultIP("192.168.1.1"))
        XCTAssertTrue(NinebotDashboardModel.isKnownDefaultIP("192.168.169.1"))
        XCTAssertFalse(NinebotDashboardModel.isKnownDefaultIP("192.168.50.99"))

        let brandGroups = NinebotDashboardModel.groupedByBrand
        XCTAssertEqual(brandGroups.map(\.brand), [.ninebot, .zeeho, .yadea])
        XCTAssertEqual(brandGroups[0].models, [.fiveInch, .fourThreeInch, .sevenInch])
        XCTAssertEqual(brandGroups[1].models, [.zeehoSixTwoInch, .zeehoAE3FiveInch])
        XCTAssertEqual(brandGroups[2].models, [.yadeaFiveInch])
        XCTAssertEqual(brandGroups.flatMap(\.models), NinebotDashboardModel.allCases)
        for m in NinebotDashboardModel.allCases {
            XCTAssertFalse(m.compactTitle.isEmpty)
            XCTAssertTrue(m.pickerSubtitle.hasPrefix(m.resolutionText))
        }

        let fit43 = NinebotDashboardModel.aspectFitRect(sourceWidth: 848, sourceHeight: 480, targetWidth: 480, targetHeight: 272)
        XCTAssertEqual(fit43.width, 480.0, accuracy: 0.5)
        XCTAssertEqual(fit43.height, 271.7, accuracy: 0.5)

        let fit7 = NinebotDashboardModel.aspectFitRect(sourceWidth: 848, sourceHeight: 480, targetWidth: 1024, targetHeight: 600)
        XCTAssertEqual(fit7.width, 1024.0, accuracy: 0.5)
        XCTAssertEqual(fit7.height, 579.6, accuracy: 0.5)
        XCTAssertEqual(fit7.y, 10.2, accuracy: 0.5)

        // 2. 4.3-inch JPEG RTP packetizer (1400B payload, SSRC, 16B "mpv" heartbeat, 72B RTCP SR+BYE)
        let jpegPkt = NinebotJPEGPacketizer(ssrc: 0x1122_3344)
        XCTAssertThrowsError(try jpegPkt.makeVideoPackets(jpeg: Data([0x00, 0x01, 0x02, 0x03]), timestampMs: 100))

        var fakeJpeg = Data([0xFF, 0xD8])
        fakeJpeg.append(Data(repeating: 0x5A, count: 2996))
        fakeJpeg.append(contentsOf: [0xFF, 0xD9])
        let jPackets = try jpegPkt.makeVideoPackets(jpeg: fakeJpeg, timestampMs: 1234)
        XCTAssertEqual(jPackets.count, 3)
        XCTAssertEqual(jPackets[0].count, 1420)
        XCTAssertEqual(jPackets[2].count, 220)
        XCTAssertEqual(jPackets[0][0], 0x90)
        XCTAssertEqual(jPackets[0][1], 0x20)
        XCTAssertEqual(jPackets[2][1], 0xA0)
        XCTAssertEqual([UInt8](jPackets[0][8..<12]), [0x11, 0x22, 0x33, 0x44])
        XCTAssertEqual(jPackets[0][15], 0x01)
        XCTAssertEqual(jPackets[0][17], 0x01)

        let hb43 = NinebotJPEGPacketizer.makeHeartbeat(counter: 0)
        XCTAssertEqual(hb43.count, 16)
        XCTAssertEqual(hb43[0], 0x85)
        XCTAssertEqual(hb43[1], 0xCC)
        XCTAssertEqual(hb43[3], 0x03)
        XCTAssertEqual([UInt8](hb43[8..<11]), [0x6D, 0x70, 0x76])

        let bye72 = jpegPkt.makeBye(timestampMs: 1234, unixMilliseconds: 1_700_000_000_500)
        XCTAssertEqual(bye72.count, 72)
        XCTAssertEqual(bye72[0], 0x80)
        XCTAssertEqual(bye72[1], 200)
        XCTAssertEqual(bye72[28], 0x81)
        XCTAssertEqual(bye72[29], 203)
        XCTAssertTrue(String(data: bye72[37..<58], encoding: .utf8) == "jlibrtp says bye bye!")

        // 3. Pure-CPU FrameScaler (5" zero-copy, 4.3" JPEG 480x272, 7" 1024x600 H.264 Baseline 3.1)
        let renderer = DashboardRenderer()
        let scaler = NinebotFrameScaler()
        let masterPB = try XCTUnwrap(renderer.renderPixelBuffer(snapshot: TelemetrySnapshot(speedKmh: 54.0), theme: .motoSport))
        let samePB = try XCTUnwrap(scaler.scalePixelBuffer(masterPB, toWidth: 848, height: 480))
        XCTAssertTrue(samePB === masterPB, "5-inch must stay zero-copy")

        let scaledJpg = try XCTUnwrap(scaler.encodeScaledJPEG(from: masterPB, width: 480, height: 272, quality: 0.80))
        XCTAssertGreaterThan(scaledJpg.count, 2_000)
        XCTAssertEqual(scaledJpg[0], 0xFF)
        XCTAssertEqual(scaledJpg[1], 0xD8)
        XCTAssertEqual(scaledJpg[scaledJpg.count - 2], 0xFF)
        XCTAssertEqual(scaledJpg[scaledJpg.count - 1], 0xD9)

        let pb7 = try XCTUnwrap(scaler.scalePixelBuffer(masterPB, toWidth: 1024, height: 600))
        XCTAssertEqual(CVPixelBufferGetWidth(pb7), 1024)
        XCTAssertEqual(CVPixelBufferGetHeight(pb7), 600)
        var encoded7: [EncodedH264Frame] = []
        let enc7 = try NinebotH264Encoder(
            width: 1024,
            height: 600,
            fps: 20,
            bitrate: 1_600_000,
            profileLevel: kVTProfileLevel_H264_Baseline_3_1
        ) { res in
            if case .success(let f) = res { encoded7.append(f) }
        }
        try enc7.encode(pb7, pts: CMTime(value: 0, timescale: 20), forceKeyframe: true)
        enc7.flush()
        let first7 = try XCTUnwrap(encoded7.first)
        XCTAssertTrue(first7.isKeyframe)
        XCTAssertTrue(AnnexBConverter.containsNALType(7, in: first7.annexB))
        XCTAssertTrue(AnnexBConverter.containsNALType(8, in: first7.annexB))

        // 4. Pure-Swift KCP loopback with 1400B RTP fragmentation & simulated first-datagram packet loss
        var clientToServer: [Data] = []
        var serverToClient: [Data] = []
        var droppedFirst = false
        let kcpClient = NinebotKCP(conversation: 77) { dgram in
            if !droppedFirst {
                droppedFirst = true
                return // simulate UDP packet drop of fragment 0
            }
            clientToServer.append(dgram)
        }
        let kcpServer = NinebotKCP(conversation: 77) { dgram in
            serverToClient.append(dgram)
        }

        let msg1 = Data((0..<1400).map { UInt8($0 & 0xFF) }) // splits into 2 KCP fragments (frg=1, 0)
        let msg2 = Data((0..<800).map { UInt8((255 - $0) & 0xFF) })
        XCTAssertTrue(kcpClient.enqueueFrame([msg1, msg2]))
        var simTime = 1.0
        var received: [Data] = []
        for _ in 0..<40 {
            simTime += 0.015
            _ = kcpClient.update(at: simTime)
            while !clientToServer.isEmpty {
                let d = clientToServer.removeFirst()
                XCTAssertLessThanOrEqual(d.count, NinebotKCP.mtu)
                kcpServer.input(d, at: simTime)
            }
            while let m = kcpServer.receive() {
                received.append(m)
            }
            _ = kcpServer.update(at: simTime)
            while !serverToClient.isEmpty {
                let d = serverToClient.removeFirst()
                kcpClient.input(d, at: simTime)
            }
            if received.count == 2 && kcpClient.waitSendCount == 0 { break }
        }
        XCTAssertEqual(received, [msg1, msg2])
        XCTAssertEqual(kcpClient.waitSendCount, 0)
        XCTAssertTrue(kcpClient.hasReceivedAck)

        // 5. Stale peer `rcv_nxt` (`una > sndNxt`) auto-alignment on reused conv=0
        var c2sStale: [Data] = []
        let freshClient = NinebotKCP(conversation: 0) { c2sStale.append($0) }
        freshClient.update(at: 10.0)
        let probeMsg = Data((0..<400).map { UInt8($0 & 0xFF) })
        XCTAssertTrue(freshClient.enqueueFrame([probeMsg]))
        freshClient.flush(at: 10.01)
        XCTAssertEqual(c2sStale.count, 1)

        // Simulate a 7-inch dashboard that already advanced rcv_nxt to 5000 from an earlier conv=0 session:
        // ikcp_input still returns CMD_ACK(sn=0, una=5000) while discarding sn=0.
        var staleAck = [UInt8](repeating: 0, count: 24)
        staleAck[4] = 82 // CMD_ACK
        staleAck[6] = 0x00; staleAck[7] = 0x28 // wnd = 10240
        let remoteUna: UInt32 = 5000
        staleAck[16] = UInt8(remoteUna & 0xFF)
        staleAck[17] = UInt8((remoteUna >> 8) & 0xFF)
        staleAck[18] = UInt8((remoteUna >> 16) & 0xFF)
        staleAck[19] = UInt8((remoteUna >> 24) & 0xFF)
        XCTAssertTrue(freshClient.input(Data(staleAck), at: 10.02))
        let resync = freshClient.consumePendingResync()
        XCTAssertEqual(resync?.fromSn, 1)
        XCTAssertEqual(resync?.toUna, 5000)
        XCTAssertEqual(freshClient.waitSendCount, 0)
        XCTAssertEqual(freshClient.lastPeerUna, 5000)
        XCTAssertEqual(freshClient.lastPeerWnd, 10240)

        // Next IDR packet must start at sn == 5000 so dashboard accepts it immediately
        c2sStale.removeAll()
        XCTAssertTrue(freshClient.enqueueFrame([probeMsg]))
        freshClient.flush(at: 10.03)
        XCTAssertEqual(c2sStale.count, 1)
        let nextHdr = [UInt8](c2sStale[0])
        let nextSn = UInt32(nextHdr[12]) | (UInt32(nextHdr[13]) << 8) | (UInt32(nextHdr[14]) << 16) | (UInt32(nextHdr[15]) << 24)
        XCTAssertEqual(nextSn, 5000)

        // 6. 7-inch KCP single-segment RTP framing: every RTP packet <= MSS (1376B) => frg == 0, 1:1 segment count
        let kcpPkt = NinebotPacketizer()
        let bigIdr = Data(repeating: 0x65, count: 21_569)
        let rtpForKcp = kcpPkt.makeVideoPackets(
            annexB: bigIdr,
            timestampMs: 42,
            isKeyframe: true,
            maxPayloadSize: NinebotPacketizer.kcpMaxPayloadSize
        )
        XCTAssertEqual(rtpForKcp.count, 16)
        for pkt in rtpForKcp {
            XCTAssertLessThanOrEqual(pkt.count, NinebotKCP.mss)
        }
        var kcpDgrams: [Data] = []
        let singleSegKcp = NinebotKCP(conversation: 3) { kcpDgrams.append($0) }
        singleSegKcp.update(at: 1.0)
        XCTAssertTrue(singleSegKcp.enqueueFrame(rtpForKcp))
        XCTAssertEqual(singleSegKcp.waitSendCount, rtpForKcp.count, "Each 7-inch RTP packet must occupy exactly 1 KCP segment")
        singleSegKcp.flush(at: 1.01)
        XCTAssertEqual(kcpDgrams.count, rtpForKcp.count)
        for d in kcpDgrams {
            XCTAssertLessThanOrEqual(d.count, NinebotKCP.mtu)
            XCTAssertEqual(d[5], 0, "KCP frg byte must be 0 (no 24-byte tail fragmentation)")
        }
    }

    func testTFTProjectionWhitelistCryptoSerialKeepaliveExitAndFallback() throws {
        // 1. Whitelisted 0x23:0x71 encryption/decryption (including 0-byte 0xFF ACK) + forbidden-board rejection
        let keyData = try XCTUnwrap(Data(ninebotHexString: Self.vecBLEKeyHex16))
        let txCipher = NinebotV2SessionCipher()
        let rxCipher = NinebotV2SessionCipher()
        try txCipher.activateAuthSession(bleKey: keyData, authParam: Self.vecAuthParam)
        try rxCipher.activateAuthSession(bleKey: keyData, authParam: Self.vecAuthParam)

        let (wireStart, ctrStart) = try txCipher.encryptTFTProjectionCommand(tftBoard: 0x23, command: .start(.mapNavi))
        let (plainStart, decCtrStart) = try rxCipher.decryptFrame(wireStart)
        XCTAssertEqual(decCtrStart, ctrStart)
        XCTAssertEqual([UInt8](plainStart), [0x5A, 0xA5, 0x01, 0x3E, 0x23, 0x71, 0x00, 0x02])

        let (wireSimple, _) = try txCipher.encryptTFTProjectionCommand(tftBoard: 0x23, command: .start(.simpleNavi))
        XCTAssertEqual([UInt8](try rxCipher.decryptFrame(wireSimple).plain), [0x5A, 0xA5, 0x01, 0x3E, 0x23, 0x71, 0x00, 0x01])

        let (wireStop, _) = try txCipher.encryptTFTProjectionCommand(tftBoard: 0x23, command: .stop)
        XCTAssertEqual([UInt8](try rxCipher.decryptFrame(wireStop).plain), [0x5A, 0xA5, 0x01, 0x3E, 0x23, 0x71, 0x00, 0x00])

        let (wireKeepalive, _) = try txCipher.encryptTFTProjectionCommand(tftBoard: 0x23, command: .keepaliveReply)
        XCTAssertEqual([UInt8](try rxCipher.decryptFrame(wireKeepalive).plain), [0x5A, 0xA5, 0x01, 0x3E, 0x23, 0x71, 0x30, 0x01])

        // 0-byte payload exit ACK (`5A A5 00 3E 23 71 FF`, 13 bytes total on wire)
        let (wireExitAck, _) = try txCipher.encryptTFTProjectionCommand(tftBoard: 0x23, command: .exitAck)
        XCTAssertEqual(wireExitAck.count, 13)
        XCTAssertEqual([UInt8](try rxCipher.decryptFrame(wireExitAck).plain), [0x5A, 0xA5, 0x00, 0x3E, 0x23, 0x71, 0xFF])

        for forbidden: UInt8 in [0x01, 0x04, 0x09, 0x16, 0x3E] {
            XCTAssertThrowsError(try txCipher.encryptTFTProjectionCommand(tftBoard: forbidden, command: .start(.mapNavi))) { err in
                XCTAssertEqual(err as? NinebotV2CryptoError, .forbiddenTargetBoard(forbidden))
            }
        }

        // 2. Dashboard Wi-Fi subnet auto-detection helper (iOS Feature #1)
        let direct49 = LocalNetworkAddress.detectDashboardWiFi(wifiIP: "192.168.49.128", configuredTargetIP: "192.168.1.1")
        XCTAssertEqual(direct49?.gatewayIP, "192.168.49.1")
        XCTAssertEqual(direct49?.isUnambiguousDashboardSubnet, true)
        XCTAssertTrue(NinebotDashboardModel.isKnownDefaultIP("192.168.49.1"))

        // Verify DIS 0x01:0xB9 single-trip distance unit is 0.1 km (raw 68 -> 6.8 km on Mz330 / Mmax90)
        var telCheck = VehicleBLETelemetry()
        XCTAssertTrue(telCheck.applyDecodedPayload(Data([68, 0]), for: .tripDistance))
        XCTAssertEqual(telCheck.tripDistanceKm ?? -1, 6.8, accuracy: 0.001)

        let ap43 = LocalNetworkAddress.detectDashboardWiFi(wifiIP: "192.168.169.42", configuredTargetIP: "192.168.1.1")
        XCTAssertEqual(ap43?.gatewayIP, "192.168.169.1")
        XCTAssertEqual(ap43?.isUnambiguousDashboardSubnet, true)
        XCTAssertEqual(ap43?.suggestedModel, .fourThreeInch)

        let homeOrAp = LocalNetworkAddress.detectDashboardWiFi(wifiIP: "192.168.1.88", configuredTargetIP: "192.168.1.1")
        XCTAssertEqual(homeOrAp?.gatewayIP, "192.168.1.1")
        XCTAssertEqual(homeOrAp?.isUnambiguousDashboardSubnet, false)
        XCTAssertNil(LocalNetworkAddress.detectDashboardWiFi(wifiIP: "10.0.0.15", configuredTargetIP: "192.168.1.1"))

        // 3. Full client state machine: default OFF read-only, opt-in ON 0x71 empty ACK, 0x30 keepalive, 0xFF exit ACK, timeout fallback
        let transport = MockBLETransport()
        let vehicle = try MockNinebotV2VehicleResponder(sn: Self.vecSN, bleKeyHex: Self.vecBLEKeyHex16)
        vehicle.setRegister(board: 0x01, register: 0x26, uint16LE: 365) // 36.5 km/h
        vehicle.setRegister(board: 0x01, register: 0xBD, int16LE: 120)  // 1200 W
        vehicle.attach(to: transport)

        let timing = NinebotBLETelemetryClient.TimingConfig(
            authTimeoutSec: 1.0,
            requestTimeoutSec: 0.12,
            pollIntervalSec: 0.01,
            registerCooldownSec: 5.0,
            maxRegisterCooldownSec: 30.0,
            maxConsecutiveTimeouts: 4,
            maxConsecutiveMACErrors: 2,
            reconnectBaseDelaySec: 0.1,
            reconnectMaxDelaySec: 0.2,
            tftCommandTimeoutSec: 0.06,
            tftRetryDelaySec: 0.06,
            tftMaxStartAttempts: 2
        )
        let client = NinebotBLETelemetryClient(transport: transport, timing: timing)
        var exitNotifiedCount = 0
        client.onTFTDashboardExited = { exitNotifiedCount += 1 }

        client.connect(credentials: NinebotBLECredentials(sn: Self.vecSN, bleKeyHex: Self.vecBLEKeyHex16), profile: .defaultTwoWheeler)
        let waitConnected = Date().addingTimeInterval(2.0)
        while Date() < waitConnected && !(client.state.isConnected && (client.telemetry.speedKmh ?? 0) > 30.0) {
            Thread.sleep(forTimeInterval: 0.01)
        }
        XCTAssertTrue(client.state.isConnected)

        // Default OFF -> requesting start MUST emit zero 0x71 frames (100% strictly read-only)
        client.requestTFTProjectionStart(mode: .mapNavi)
        Thread.sleep(forTimeInterval: 0.05)
        client.syncBarrier()
        XCTAssertTrue(vehicle.auditedRequests.filter { !$0.isHandshake }.allSatisfy { $0.command == 0x01 })

        // Enable opt-in TFT projection -> start MapNavi (0x02) -> receives Mz330 empty-payload ACK
        client.configureTFTProjection(enabled: true, mode: .mapNavi)
        client.requestTFTProjectionStart(mode: .mapNavi, resetDashboardExit: true)
        let waitActive = Date().addingTimeInterval(1.5)
        while Date() < waitActive && client.tftProjectionState != .active(mode: .mapNavi, keepaliveReplies: 0) {
            Thread.sleep(forTimeInterval: 0.01)
        }
        XCTAssertEqual(client.tftProjectionState, .active(mode: .mapNavi, keepaliveReplies: 0))
        XCTAssertTrue(vehicle.auditedRequests.contains {
            $0.board == 0x23 && $0.command == 0x71 && $0.register == 0x00 && $0.payload == Data([0x02])
        })

        // Inject unsolicited 0x71/0x30 keepalive inquiry -> client automatically replies [0x01]
        vehicle.injectTFTKeepaliveInquiry(to: transport)
        let waitKeepalive = Date().addingTimeInterval(1.5)
        while Date() < waitKeepalive && client.tftProjectionStats.keepaliveRepliesSent < 1 {
            Thread.sleep(forTimeInterval: 0.01)
        }
        XCTAssertEqual(client.tftProjectionStats.keepaliveRepliesSent, 1)
        XCTAssertEqual(client.tftProjectionState, .active(mode: .mapNavi, keepaliveReplies: 1))
        XCTAssertTrue(vehicle.auditedRequests.contains {
            $0.board == 0x23 && $0.command == 0x71 && $0.register == 0x30 && $0.payload == Data([0x01])
        })

        // Graceful stop -> sends [0x00] and returns to .idle while keeping BLE connected
        client.requestTFTProjectionStop()
        let waitStop = Date().addingTimeInterval(1.5)
        while Date() < waitStop && client.tftProjectionState != .idle {
            Thread.sleep(forTimeInterval: 0.01)
        }
        XCTAssertEqual(client.tftProjectionState, .idle)
        XCTAssertTrue(client.state.isConnected)
        XCTAssertTrue(vehicle.auditedRequests.contains {
            $0.board == 0x23 && $0.command == 0x71 && $0.register == 0x00 && $0.payload == Data([0x00])
        })

        // Re-start then inject dashboard-initiated exit (0xFF [0x00]) -> sends empty 0xFF ACK + fires callback + locks retry
        client.requestTFTProjectionStart(mode: .mapNavi, resetDashboardExit: true)
        let waitRestart = Date().addingTimeInterval(1.5)
        while Date() < waitRestart && !client.tftProjectionState.isActiveOrStarting {
            Thread.sleep(forTimeInterval: 0.01)
        }
        vehicle.injectTFTDashboardExit(to: transport)
        let waitExit = Date().addingTimeInterval(1.5)
        while Date() < waitExit && (client.tftProjectionStats.exitAcksSent < 1 || exitNotifiedCount < 1) {
            Thread.sleep(forTimeInterval: 0.01)
        }
        XCTAssertEqual(client.tftProjectionState, .dashboardExited)
        XCTAssertEqual(exitNotifiedCount, 1)
        XCTAssertEqual(client.tftProjectionStats.exitAcksSent, 1)
        XCTAssertTrue(vehicle.auditedRequests.contains {
            $0.board == 0x23 && $0.command == 0x71 && $0.register == 0xFF && $0.payload.isEmpty
        })

        // Verify all counters in this session remained strictly monotonically increasing with zero reordering
        let ctrs = try XCTUnwrap(vehicle.seenCountersPerSession.last)
        XCTAssertGreaterThan(ctrs.count, 8)
        for i in 1..<ctrs.count {
            XCTAssertGreaterThan(ctrs[i], ctrs[i - 1], "V2 counter must stay strictly monotonic across telemetry + 0x71")
        }

        // Timeout fallback: drop 0x71 replies -> 2 attempts -> .noAckFallback while BLE stays connected
        vehicle.dropTFTProjectionCommands = true
        client.requestTFTProjectionStart(mode: .simpleNavi, resetDashboardExit: true)
        let waitFallback = Date().addingTimeInterval(1.5)
        var reachedFallback = false
        while Date() < waitFallback {
            if case .noAckFallback = client.tftProjectionState {
                reachedFallback = true
                break
            }
            Thread.sleep(forTimeInterval: 0.015)
        }
        XCTAssertTrue(reachedFallback, "Expected graceful .noAckFallback after 2 unresponsive 0x71 attempts")
        XCTAssertTrue(client.state.isConnected, "Unresponsive TFT 0x71 must never disconnect BLE telemetry")
        client.disconnect()
        client.syncBarrier()
    }

    func testTFTNaviThemeWhitelistCryptoAutoSendSwitchAndPostOpenRefresh() throws {
        // 1. Whitelisted 0x23:0x06 idx=0xF7 encryption/decryption + forbidden-board rejection
        let keyData = try XCTUnwrap(Data(ninebotHexString: Self.vecBLEKeyHex16))
        let txCipher = NinebotV2SessionCipher()
        let rxCipher = NinebotV2SessionCipher()
        try txCipher.activateAuthSession(bleKey: keyData, authParam: Self.vecAuthParam)
        try rxCipher.activateAuthSession(bleKey: keyData, authParam: Self.vecAuthParam)

        let (wireNight, ctrNight) = try txCipher.encryptTFTNaviThemeCommand(tftBoard: 0x23, appearance: .nightWhite)
        let (plainNight, decCtrNight) = try rxCipher.decryptFrame(wireNight)
        XCTAssertEqual(decCtrNight, ctrNight)
        XCTAssertEqual([UInt8](plainNight), [0x5A, 0xA5, 0x04, 0x3E, 0x23, 0x06, 0xF7, 0x01, 0x00, 0x01, 0x00])

        let (wireDay, ctrDay) = try txCipher.encryptTFTNaviThemeCommand(tftBoard: 0x23, appearance: .dayBlack)
        let (plainDay, decCtrDay) = try rxCipher.decryptFrame(wireDay)
        XCTAssertEqual(decCtrDay, ctrDay)
        XCTAssertEqual([UInt8](plainDay), [0x5A, 0xA5, 0x04, 0x3E, 0x23, 0x06, 0xF7, 0x01, 0x00, 0x00, 0x00])

        // Strict single-board whitelist: ONLY 0x23 is allowed (all 255 other addresses including 0x07 BMS must fail without consuming txCounter)
        let counterBeforeInvalid = txCipher.txCounter
        for boardInt in 0...255 where boardInt != 0x23 {
            let forbidden = UInt8(boardInt)
            XCTAssertThrowsError(try txCipher.encryptTFTNaviThemeCommand(tftBoard: forbidden, appearance: .nightWhite)) { err in
                XCTAssertEqual(err as? NinebotV2CryptoError, .forbiddenTargetBoard(forbidden))
            }
        }
        XCTAssertEqual(txCipher.txCounter, counterBeforeInvalid, "Rejected board must never consume txCounter")

        // Unauthenticated / pre-comm cipher must NEVER build a serial=0 0x06/0xF7 frame
        let unauthCipher = NinebotV2SessionCipher()
        XCTAssertThrowsError(try unauthCipher.encryptTFTNaviThemeCommand(tftBoard: 0x23, appearance: .nightWhite)) { err in
            XCTAssertEqual(err as? NinebotV2CryptoError, .notAuthenticated)
        }
        unauthCipher.configurePreComm(bleName: Self.vecSN)
        XCTAssertThrowsError(try unauthCipher.encryptTFTNaviThemeCommand(tftBoard: 0x23, appearance: .dayBlack)) { err in
            XCTAssertEqual(err as? NinebotV2CryptoError, .notAuthenticated)
        }
        XCTAssertEqual(unauthCipher.txCounter, 0)

        // 2. Mode resolution against theme isLightAppearance metadata & hardware model capability (5-inch + 7-inch)
        XCTAssertTrue(NinebotDashboardModel.fiveInch.supportsTFTNaviTheme)
        XCTAssertTrue(NinebotDashboardModel.sevenInch.supportsTFTNaviTheme)
        XCTAssertTrue(NinebotDashboardModel.fourThreeInch.supportsTFTNaviTheme)
        XCTAssertFalse(NinebotDashboardModel.zeehoSixTwoInch.supportsTFTNaviTheme)
        XCTAssertFalse(NinebotDashboardModel.zeehoAE3FiveInch.supportsTFTNaviTheme)
        XCTAssertNil(NinebotTFTNaviThemeMode.off.resolvedAppearance(forLightTheme: false))
        XCTAssertNil(NinebotTFTNaviThemeMode.off.resolvedAppearance(forLightTheme: true))
        XCTAssertEqual(NinebotTFTNaviThemeMode.followTheme.resolvedAppearance(forLightTheme: DashboardTheme.cyberSport.isLightAppearance), .nightWhite)
        XCTAssertEqual(NinebotTFTNaviThemeMode.followTheme.resolvedAppearance(forLightTheme: DashboardTheme.daylightClean.isLightAppearance), .dayBlack)
        XCTAssertEqual(NinebotTFTNaviThemeMode.nightWhite.resolvedAppearance(forLightTheme: true), .nightWhite)
        XCTAssertEqual(NinebotTFTNaviThemeMode.dayBlack.resolvedAppearance(forLightTheme: false), .dayBlack)

        // 3. Full client flow: pre-connect config -> auto-send on V2 auth -> live switch -> no dup when unchanged -> post-0x71 ACK refresh -> OFF stops writes
        let transport = MockBLETransport()
        let vehicle = try MockNinebotV2VehicleResponder(sn: Self.vecSN, bleKeyHex: Self.vecBLEKeyHex16)
        vehicle.setRegister(board: 0x01, register: 0x26, uint16LE: 295) // 29.5 km/h
        vehicle.attach(to: transport)

        let timing = NinebotBLETelemetryClient.TimingConfig(
            authTimeoutSec: 1.0,
            requestTimeoutSec: 0.12,
            pollIntervalSec: 0.01,
            registerCooldownSec: 5.0,
            maxRegisterCooldownSec: 30.0,
            maxConsecutiveTimeouts: 4,
            maxConsecutiveMACErrors: 2,
            reconnectBaseDelaySec: 0.1,
            reconnectMaxDelaySec: 0.2,
            tftCommandTimeoutSec: 0.06,
            tftRetryDelaySec: 0.06,
            tftMaxStartAttempts: 2
        )
        let client = NinebotBLETelemetryClient(transport: transport, timing: timing)

        // Pre-configured before connect -> must auto-send immediately once V2 auth completes
        client.configureTFTNaviTheme(.nightWhite)
        client.connect(credentials: NinebotBLECredentials(sn: Self.vecSN, bleKeyHex: Self.vecBLEKeyHex16), profile: .defaultTwoWheeler)

        let waitAuthSend = Date().addingTimeInterval(2.0)
        while Date() < waitAuthSend && !(client.state.isConnected && client.tftNaviThemeStats.sentCount >= 1 && (client.telemetry.speedKmh ?? 0) > 25.0) {
            Thread.sleep(forTimeInterval: 0.01)
        }
        XCTAssertTrue(client.state.isConnected)
        XCTAssertEqual(client.tftNaviThemeStats.sentCount, 1)
        XCTAssertEqual(client.tftNaviThemeStats.lastSentAppearance, .nightWhite)

        // Switching to dayBlack sends immediately; re-applying same appearance without forceSend does NOT duplicate
        client.configureTFTNaviTheme(.dayBlack)
        let waitDay = Date().addingTimeInterval(1.5)
        while Date() < waitDay && client.tftNaviThemeStats.sentCount < 2 {
            Thread.sleep(forTimeInterval: 0.01)
        }
        XCTAssertEqual(client.tftNaviThemeStats.sentCount, 2)
        XCTAssertEqual(client.tftNaviThemeStats.lastSentAppearance, .dayBlack)

        client.configureTFTNaviTheme(.dayBlack, forceSend: false)
        Thread.sleep(forTimeInterval: 0.05)
        client.syncBarrier()
        XCTAssertEqual(client.tftNaviThemeStats.sentCount, 2, "Unchanged appearance without forceSend must not emit duplicate writeNR frames")

        // Enabling 0x71 and opening screen must automatically re-send 0x23:0x06 idx=0xF7 after 0x71 ACK succeeds
        client.configureTFTProjection(enabled: true, mode: .simpleNavi)
        client.requestTFTProjectionStart(mode: .simpleNavi, resetDashboardExit: true)
        let waitPostOpen = Date().addingTimeInterval(1.5)
        while Date() < waitPostOpen && (client.tftProjectionState != .active(mode: .simpleNavi, keepaliveReplies: 0) || client.tftNaviThemeStats.sentCount < 3) {
            Thread.sleep(forTimeInterval: 0.01)
        }
        XCTAssertEqual(client.tftProjectionState, .active(mode: .simpleNavi, keepaliveReplies: 0))
        XCTAssertEqual(client.tftNaviThemeStats.sentCount, 3, "Successful 0x71 open-screen ACK must auto-refresh 0x23:0x06/0xF7")

        let naviFrames = vehicle.auditedRequests.filter { $0.board == 0x23 && $0.command == 0x06 && $0.register == 0xF7 }
        XCTAssertEqual(naviFrames.count, 3)
        XCTAssertEqual(naviFrames[0].payload, Data([0x01, 0x00, 0x01, 0x00]))
        XCTAssertEqual(naviFrames[1].payload, Data([0x01, 0x00, 0x00, 0x00]))
        XCTAssertEqual(naviFrames[2].payload, Data([0x01, 0x00, 0x00, 0x00]))

        // Verify post-open 0x06/0xF7 counter is strictly after 0x71 start counter
        let startFrames = vehicle.auditedRequests.filter { $0.board == 0x23 && $0.command == 0x71 && $0.register == 0x00 && $0.payload == Data([0x01]) }
        XCTAssertEqual(startFrames.count, 1)
        XCTAssertGreaterThan(naviFrames[2].counter, startFrames[0].counter)

        // Turning OFF (`nil`) prevents any further 0x06 frames even on another confirmed 0x71 start
        client.configureTFTNaviTheme(nil)
        client.requestTFTProjectionStart(mode: .mapNavi, resetDashboardExit: true)
        let waitOff = Date().addingTimeInterval(1.5)
        while Date() < waitOff && client.tftProjectionState != .active(mode: .mapNavi, keepaliveReplies: 0) {
            Thread.sleep(forTimeInterval: 0.01)
        }
        XCTAssertEqual(client.tftProjectionState, .active(mode: .mapNavi, keepaliveReplies: 0), "Second 0x71 start must actually complete before asserting zero extra 0x06 frames")
        Thread.sleep(forTimeInterval: 0.05)
        client.syncBarrier()
        XCTAssertEqual(client.tftNaviThemeStats.sentCount, 3)

        // All counters in session must remain strictly monotonic
        let ctrs = try XCTUnwrap(vehicle.seenCountersPerSession.last)
        XCTAssertGreaterThan(ctrs.count, 8)
        for i in 1..<ctrs.count {
            XCTAssertGreaterThan(ctrs[i], ctrs[i - 1], "V2 counter must stay strictly monotonic across telemetry + 0x71 + 0x06/0xF7")
        }

        client.disconnect()
        client.syncBarrier()
    }

    func testTFTNaviThemeSecurityRevocationPacingDelayedAckAndExitRecovery() throws {
        // A. Custom non-0x23 tftBoard profile (e.g. 0x07 BMS) must never transmit 0x06/0xF7
        do {
            let transport = MockBLETransport()
            let vehicle = try MockNinebotV2VehicleResponder(sn: Self.vecSN, bleKeyHex: Self.vecBLEKeyHex16)
            vehicle.setRegister(board: 0x01, register: 0x26, uint16LE: 150)
            vehicle.attach(to: transport)
            let timing = NinebotBLETelemetryClient.TimingConfig(
                authTimeoutSec: 1.0, requestTimeoutSec: 0.12, pollIntervalSec: 0.01,
                registerCooldownSec: 5.0, maxRegisterCooldownSec: 30.0,
                maxConsecutiveTimeouts: 4, maxConsecutiveMACErrors: 2,
                reconnectBaseDelaySec: 0.1, reconnectMaxDelaySec: 0.2,
                tftCommandTimeoutSec: 0.06, tftRetryDelaySec: 0.06, tftMaxStartAttempts: 2
            )
            let client = NinebotBLETelemetryClient(transport: transport, timing: timing)
            var badProfile = NinebotVehicleProfile.defaultTwoWheeler
            badProfile.tftBoard = 0x07
            client.configureTFTNaviTheme(.nightWhite)
            client.connect(credentials: NinebotBLECredentials(sn: Self.vecSN, bleKeyHex: Self.vecBLEKeyHex16), profile: badProfile)
            let deadline = Date().addingTimeInterval(1.5)
            while Date() < deadline && !(client.state.isConnected && (client.telemetry.speedKmh ?? 0) > 10.0) {
                Thread.sleep(forTimeInterval: 0.01)
            }
            XCTAssertTrue(client.state.isConnected)
            XCTAssertEqual(client.tftNaviThemeStats.sentCount, 0)
            XCTAssertTrue(vehicle.auditedRequests.filter { $0.command == 0x06 }.isEmpty)
            client.disconnect()
            client.syncBarrier()
        }

        // B. Synchronous revocation inside onStateChanged(.connected) must execute and emit ZERO 0x06 frames
        do {
            let transport = MockBLETransport()
            let vehicle = try MockNinebotV2VehicleResponder(sn: Self.vecSN, bleKeyHex: Self.vecBLEKeyHex16)
            vehicle.attach(to: transport)
            let timing = NinebotBLETelemetryClient.TimingConfig(
                authTimeoutSec: 1.0, requestTimeoutSec: 0.12, pollIntervalSec: 0.01,
                registerCooldownSec: 5.0, maxRegisterCooldownSec: 30.0,
                maxConsecutiveTimeouts: 4, maxConsecutiveMACErrors: 2,
                reconnectBaseDelaySec: 0.1, reconnectMaxDelaySec: 0.2,
                tftCommandTimeoutSec: 0.06, tftRetryDelaySec: 0.06, tftMaxStartAttempts: 2
            )
            let client = NinebotBLETelemetryClient(transport: transport, timing: timing)
            client.configureTFTNaviTheme(.nightWhite)
            let revLock = NSLock()
            var revocationTriggered = false
            client.onStateChanged = { st in
                if st.isConnected {
                    client.configureTFTNaviTheme(nil)
                    client.disconnect()
                    revLock.withLock { revocationTriggered = true }
                }
            }
            client.connect(credentials: NinebotBLECredentials(sn: Self.vecSN, bleKeyHex: Self.vecBLEKeyHex16), profile: .defaultTwoWheeler)
            let deadline = Date().addingTimeInterval(2.0)
            while Date() < deadline && !(revLock.withLock({ revocationTriggered }) && client.state == .disconnected) {
                Thread.sleep(forTimeInterval: 0.01)
            }
            client.syncBarrier()
            XCTAssertTrue(revLock.withLock { revocationTriggered }, "Connected callback must actually fire before asserting revocation")
            XCTAssertEqual(client.state, .disconnected)
            XCTAssertEqual(client.tftNaviThemeStats.sentCount, 0)
            XCTAssertTrue(vehicle.auditedRequests.filter { $0.command == 0x06 }.isEmpty, "Revoked session must emit zero 0x06 frames")
        }

        // C. Minimum inter-frame pacing (>= pollIntervalSec) + delayed 0x71 ACK in .starting retry window + 0xFF exit without telemetry stall
        do {
            let transport = MockBLETransport()
            let vehicle = try MockNinebotV2VehicleResponder(sn: Self.vecSN, bleKeyHex: Self.vecBLEKeyHex16)
            vehicle.setRegister(board: 0x01, register: 0x26, uint16LE: 220)
            vehicle.attach(to: transport)
            let timing = NinebotBLETelemetryClient.TimingConfig(
                authTimeoutSec: 1.0, requestTimeoutSec: 0.15, pollIntervalSec: 0.07,
                registerCooldownSec: 5.0, maxRegisterCooldownSec: 30.0,
                maxConsecutiveTimeouts: 4, maxConsecutiveMACErrors: 2,
                reconnectBaseDelaySec: 0.1, reconnectMaxDelaySec: 0.2,
                tftCommandTimeoutSec: 0.07, tftRetryDelaySec: 0.50, tftMaxStartAttempts: 2
            )
            let client = NinebotBLETelemetryClient(transport: transport, timing: timing)
            client.configureTFTProjection(enabled: true, mode: .simpleNavi)
            client.configureTFTNaviTheme(.nightWhite)
            client.onStateChanged = { st in
                if st.isConnected {
                    // Immediately enqueue 0x71 right as auth succeeds -> must respect pollIntervalSec after auth 0x06/0xF7
                    client.requestTFTProjectionStart(mode: .simpleNavi, resetDashboardExit: true)
                }
            }
            client.connect(credentials: NinebotBLECredentials(sn: Self.vecSN, bleKeyHex: Self.vecBLEKeyHex16), profile: .defaultTwoWheeler)
            let waitPacing = Date().addingTimeInterval(2.0)
            while Date() < waitPacing && (client.tftProjectionState != .active(mode: .simpleNavi, keepaliveReplies: 0) || client.tftNaviThemeStats.sentCount < 2) {
                Thread.sleep(forTimeInterval: 0.01)
            }
            XCTAssertEqual(client.tftProjectionState, .active(mode: .simpleNavi, keepaliveReplies: 0))
            let reqsAfterPacing = vehicle.auditedRequests
            if let firstNavi = reqsAfterPacing.first(where: { $0.command == 0x06 && $0.register == 0xF7 }),
               let firstStart = reqsAfterPacing.first(where: { $0.command == 0x71 && $0.register == 0x00 && $0.counter > firstNavi.counter }) {
                let gap = firstStart.receivedAtUptime - firstNavi.receivedAtUptime
                XCTAssertGreaterThanOrEqual(gap, timing.pollIntervalSec * 0.7, "Must enforce minimum spacing between fire-and-forget 0x06 and next 0x71 (got \(gap)s)")
            } else {
                XCTFail("Expected auth 0x06/0xF7 followed by 0x71 start")
            }

            // Delayed 0x71 ACK during `.starting` retry window (between attempt #1 timeout and attempt #2 retry)
            let countBeforeDelayed = client.tftNaviThemeStats.sentCount
            vehicle.dropTFTProjectionCommands = true
            client.requestTFTProjectionStart(mode: .mapNavi, resetDashboardExit: true)
            // Wait past attempt #1 timeout (0.07s) while still inside 0.50s retry gap
            Thread.sleep(forTimeInterval: 0.16)
            if case .starting(let mode, let attempt, _) = client.tftProjectionState {
                XCTAssertEqual(mode, .mapNavi)
                XCTAssertEqual(attempt, 1)
            } else {
                XCTFail("Expected .starting retry window state, got \(client.tftProjectionState)")
            }
            vehicle.dropTFTProjectionCommands = false
            vehicle.injectTFTStartAck(to: transport)
            let waitDelayedAck = Date().addingTimeInterval(1.5)
            while Date() < waitDelayedAck && (client.tftProjectionState != .active(mode: .mapNavi, keepaliveReplies: 0) || client.tftNaviThemeStats.sentCount <= countBeforeDelayed) {
                Thread.sleep(forTimeInterval: 0.01)
            }
            XCTAssertEqual(client.tftProjectionState, .active(mode: .mapNavi, keepaliveReplies: 0), "Delayed 0x71 ACK in .starting window must promote to .active")
            XCTAssertGreaterThan(client.tftNaviThemeStats.sentCount, countBeforeDelayed, "Delayed 0x71 ACK must also trigger post-open 0x06/0xF7 refresh")

            // 0xFF dashboard exit while tftProjectionEnabled is toggled OFF mid-flight must NOT stall telemetry polling
            vehicle.dropTFTProjectionCommands = true
            client.requestTFTProjectionStart(mode: .simpleNavi, resetDashboardExit: true)
            let waitInFlightStart = Date().addingTimeInterval(1.5)
            while Date() < waitInFlightStart {
                if case .starting(let mode, _, _) = client.tftProjectionState, mode == .simpleNavi { break }
                Thread.sleep(forTimeInterval: 0.005)
            }
            if case .starting(let mode, _, _) = client.tftProjectionState {
                XCTAssertEqual(mode, .simpleNavi)
            } else {
                XCTFail("Expected in-flight .starting(.simpleNavi) before injecting 0xFF, got \(client.tftProjectionState)")
            }
            client.configureTFTProjection(enabled: false, mode: .simpleNavi)
            vehicle.injectTFTDashboardExit(to: transport)
            let readsAfterExit = client.readStats.ok
            let waitPollingAlive = Date().addingTimeInterval(1.5)
            while Date() < waitPollingAlive && client.readStats.ok <= readsAfterExit + 1 {
                Thread.sleep(forTimeInterval: 0.015)
            }
            XCTAssertGreaterThan(client.readStats.ok, readsAfterExit + 1, "Telemetry polling must keep running after 0xFF clears in-flight start with projection disabled")

            // Back-to-back theme switch (dayBlack followed immediately by another dayBlack without forceSend) must NOT swallow the transition
            let beforeRapid = client.tftNaviThemeStats.sentCount
            client.configureTFTNaviTheme(.dayBlack, forceSend: false)
            client.configureTFTNaviTheme(.dayBlack, forceSend: false)
            let waitRapid = Date().addingTimeInterval(1.5)
            while Date() < waitRapid && client.tftNaviThemeStats.sentCount <= beforeRapid {
                Thread.sleep(forTimeInterval: 0.01)
            }
            XCTAssertEqual(client.tftNaviThemeStats.sentCount, beforeRapid + 1, "Second same-appearance update must not invalidate first queued transition")
            XCTAssertEqual(client.tftNaviThemeStats.lastSentAppearance, .dayBlack)

            client.disconnect()
            client.syncBarrier()
        }
    }

    func testVehicleBootGuardAndBLEBootSettleDelay() throws {
        // 1. Default 3.0s settle delay constants
        XCTAssertEqual(NinebotVehicleBootGuard.defaultSettleDelaySec, 3.0, accuracy: 0.001)
        XCTAssertEqual(NinebotBLETelemetryClient.TimingConfig.standard.tftBootSettleDelaySec, 3.0, accuracy: 0.001)

        // 2. Pure NinebotVehicleBootGuard state transitions
        do {
            var guardState = NinebotVehicleBootGuard()
            XCTAssertEqual(guardState.remainingDelay(now: 10.0), 0.0, accuracy: 0.001)
            XCTAssertFalse(guardState.isConfirmedPoweredOff)

            // Initial ON reading without prior OFF does NOT force a manual boot delay
            XCTAssertEqual(guardState.observeVehiclePowerState(isOn: true, now: 10.0), .initialPowerOn)
            XCTAssertEqual(guardState.remainingDelay(now: 10.0), 0.0, accuracy: 0.001)
            XCTAssertEqual(guardState.observeVehiclePowerState(isOn: true, now: 11.0), .unchanged)

            // Power OFF -> ON opens a fresh 3.0s settle window
            XCTAssertEqual(guardState.observeVehiclePowerState(isOn: false, now: 20.0), .poweredOff)
            XCTAssertTrue(guardState.isConfirmedPoweredOff)
            XCTAssertEqual(guardState.observeVehiclePowerState(isOn: true, now: 25.0), .booted(readyAt: 28.0))
            XCTAssertFalse(guardState.isConfirmedPoweredOff)
            XCTAssertEqual(guardState.remainingDelay(now: 25.5), 2.5, accuracy: 0.001)
            XCTAssertEqual(guardState.remainingDelay(now: 28.0), 0.0, accuracy: 0.001)

            // Brand-new dashboard link arms 3.0s once; repeated polls of same key do NOT reset countdown
            XCTAssertTrue(guardState.observeDashboardLink(sessionKey: "192.168.49.1|en0", now: 30.0))
            XCTAssertEqual(guardState.remainingDelay(now: 30.0), 3.0, accuracy: 0.001)
            XCTAssertFalse(guardState.observeDashboardLink(sessionKey: "192.168.49.1|en0", now: 31.5))
            XCTAssertEqual(guardState.remainingDelay(now: 31.5), 1.5, accuracy: 0.001)

            // Link disconnect clears session key; armSettleIfNew=false avoids double-delaying BLE-initiated P2P
            XCTAssertFalse(guardState.observeDashboardLink(sessionKey: nil, now: 35.0))
            XCTAssertTrue(guardState.observeDashboardLink(sessionKey: "192.168.49.1|p2p0", now: 36.0, armSettleIfNew: false))
            XCTAssertEqual(guardState.remainingDelay(now: 36.0), 0.0, accuracy: 0.001)

            // Explicit armBootSettle (e.g. 5013 probe recovery) extends window cleanly
            guardState.armBootSettle(now: 40.0)
            XCTAssertEqual(guardState.remainingDelay(now: 41.0), 2.0, accuracy: 0.001)
        }

        // 3. Explicit delaySec + deferTFTWrites holds BOTH 0x23:0x71 and 0x23:0x06/0xF7 while telemetry keeps polling
        do {
            let transport = MockBLETransport()
            let vehicle = try MockNinebotV2VehicleResponder(sn: Self.vecSN, bleKeyHex: Self.vecBLEKeyHex16)
            vehicle.setRegister(board: 0x01, register: 0x26, uint16LE: 185)
            vehicle.attach(to: transport)
            let timing = NinebotBLETelemetryClient.TimingConfig(
                authTimeoutSec: 1.0, requestTimeoutSec: 0.15, pollIntervalSec: 0.015,
                registerCooldownSec: 5.0, maxRegisterCooldownSec: 30.0,
                maxConsecutiveTimeouts: 4, maxConsecutiveMACErrors: 2,
                reconnectBaseDelaySec: 0.1, reconnectMaxDelaySec: 0.2,
                tftCommandTimeoutSec: 0.15, tftRetryDelaySec: 0.15, tftMaxStartAttempts: 2,
                tftBootSettleDelaySec: 0.28
            )
            let client = NinebotBLETelemetryClient(transport: transport, timing: timing)
            client.configureTFTProjection(enabled: true, mode: .simpleNavi)
            client.configureTFTNaviTheme(.nightWhite)
            client.deferTFTWrites(for: 0.28, reason: "测试启动缓冲")
            client.connect(credentials: NinebotBLECredentials(sn: Self.vecSN, bleKeyHex: Self.vecBLEKeyHex16), profile: .defaultTwoWheeler)
            let waitAuth = Date().addingTimeInterval(2.0)
            while Date() < waitAuth && !client.state.isConnected {
                Thread.sleep(forTimeInterval: 0.01)
            }
            XCTAssertTrue(client.state.isConnected)
            let requestIssuedAt = ProcessInfo.processInfo.systemUptime
            client.requestTFTProjectionStart(mode: .simpleNavi, resetDashboardExit: true, delaySec: 0.28)
            client.syncBarrier()

            // Midway through settle delay: telemetry must keep advancing while ZERO 0x23 writes are emitted
            Thread.sleep(forTimeInterval: 0.11)
            XCTAssertGreaterThan(client.readStats.ok, 0, "Read-only telemetry polling must remain active during TFT boot settle")
            XCTAssertEqual(client.tftProjectionState, .idle, "Deferred start must keep state .idle before wire transmission")
            XCTAssertTrue(vehicle.auditedRequests.filter { $0.board == 0x23 }.isEmpty, "Zero 0x23 writes allowed during boot settle window")

            // After settle window completes: 0x23:0x71 and 0x23:0x06/0xF7 must both flush cleanly
            let waitFlush = Date().addingTimeInterval(2.0)
            while Date() < waitFlush && (client.tftProjectionState != .active(mode: .simpleNavi, keepaliveReplies: 0) || client.tftNaviThemeStats.sentCount < 1) {
                Thread.sleep(forTimeInterval: 0.01)
            }
            XCTAssertEqual(client.tftProjectionState, .active(mode: .simpleNavi, keepaliveReplies: 0))
            XCTAssertGreaterThanOrEqual(client.tftNaviThemeStats.sentCount, 1)
            let firstStart = vehicle.auditedRequests.first(where: { $0.board == 0x23 && $0.command == 0x71 && $0.register == 0x00 })
            XCTAssertNotNil(firstStart)
            if let firstStart {
                XCTAssertGreaterThanOrEqual(firstStart.receivedAtUptime - requestIssuedAt, 0.22, "0x23:0x71 start must wait for boot settle delay")
            }

            // Cancelling a deferred start before wire transmission emits ZERO 0x71 frames (not even 0x00 stop)
            let tftCountBeforeCancel = vehicle.auditedRequests.filter { $0.board == 0x23 && $0.command == 0x71 }.count
            client.requestTFTProjectionStop()
            let waitStop = Date().addingTimeInterval(1.5)
            while Date() < waitStop && client.tftProjectionState != .idle {
                Thread.sleep(forTimeInterval: 0.01)
            }
            let tftCountAfterStop = vehicle.auditedRequests.filter { $0.board == 0x23 && $0.command == 0x71 }.count
            XCTAssertGreaterThan(tftCountAfterStop, tftCountBeforeCancel)

            client.requestTFTProjectionStart(mode: .mapNavi, resetDashboardExit: true, delaySec: 0.40)
            client.syncBarrier()
            client.cancelPendingOrStopTFTProjection()
            client.syncBarrier()
            Thread.sleep(forTimeInterval: 0.12)
            let tftCountAfterDeferredCancel = vehicle.auditedRequests.filter { $0.board == 0x23 && $0.command == 0x71 }.count
            XCTAssertEqual(tftCountAfterDeferredCancel, tftCountAfterStop, "Cancelling a deferred start before transmission must send zero wire frames")

            client.disconnect()
            client.syncBarrier()
        }

        // 4. Observed DIS 0x01:0xB2 OFF -> ON transition auto-arms boot settle delay inside BLE client,
        //    and flipping back to OFF during the settle window cancels pending 0x23:0x71 start automatically
        do {
            let transport = MockBLETransport()
            let vehicle = try MockNinebotV2VehicleResponder(sn: Self.vecSN, bleKeyHex: Self.vecBLEKeyHex16)
            vehicle.setRegister(board: 0x01, register: 0x26, uint16LE: 0)
            vehicle.setRegister(board: 0x01, register: 0xB2, uint16LE: 0xD803) // locked / powered off
            vehicle.attach(to: transport)
            let timing = NinebotBLETelemetryClient.TimingConfig(
                authTimeoutSec: 1.0, requestTimeoutSec: 0.15, pollIntervalSec: 0.012,
                backgroundStandbyPollIntervalSec: 0.02,
                registerCooldownSec: 5.0, maxRegisterCooldownSec: 30.0,
                maxConsecutiveTimeouts: 4, maxConsecutiveMACErrors: 2,
                reconnectBaseDelaySec: 0.1, reconnectMaxDelaySec: 0.2,
                tftCommandTimeoutSec: 0.15, tftRetryDelaySec: 0.15, tftMaxStartAttempts: 2,
                tftBootSettleDelaySec: 0.28
            )
            let client = NinebotBLETelemetryClient(transport: transport, timing: timing)
            client.configureTFTProjection(enabled: true, mode: .simpleNavi)
            client.setBackgroundStandbyMode(true) // polls DIS 0x01:0xB2 immediately
            client.connect(credentials: NinebotBLECredentials(sn: Self.vecSN, bleKeyHex: Self.vecBLEKeyHex16), profile: .defaultTwoWheeler)
            let waitOff = Date().addingTimeInterval(2.0)
            while Date() < waitOff && client.telemetry.effectiveVehiclePoweredOn != false {
                Thread.sleep(forTimeInterval: 0.01)
            }
            XCTAssertEqual(client.telemetry.effectiveVehiclePoweredOn, false)

            // Unlock vehicle -> DIS 0x01:0xB2 flips 0xD803 -> 0xD801
            let bootTriggeredAt = ProcessInfo.processInfo.systemUptime
            vehicle.setRegister(board: 0x01, register: 0xB2, uint16LE: 0xD801)
            let waitOn = Date().addingTimeInterval(2.0)
            while Date() < waitOn && client.telemetry.effectiveVehiclePoweredOn != true {
                Thread.sleep(forTimeInterval: 0.005)
            }
            XCTAssertEqual(client.telemetry.effectiveVehiclePoweredOn, true)

            // Even with delaySec: 0, internal boot guard holds 0x23:0x71 for tftBootSettleDelaySec
            client.requestTFTProjectionStart(mode: .simpleNavi, resetDashboardExit: true, delaySec: 0)
            client.syncBarrier()
            Thread.sleep(forTimeInterval: 0.10)
            XCTAssertTrue(vehicle.auditedRequests.filter { $0.board == 0x23 && $0.command == 0x71 }.isEmpty, "Internal OFF->ON boot guard must defer 0x23:0x71")

            let waitActive = Date().addingTimeInterval(2.0)
            while Date() < waitActive && client.tftProjectionState != .active(mode: .simpleNavi, keepaliveReplies: 0) {
                Thread.sleep(forTimeInterval: 0.01)
            }
            XCTAssertEqual(client.tftProjectionState, .active(mode: .simpleNavi, keepaliveReplies: 0))
            if let bootStart = vehicle.auditedRequests.first(where: { $0.board == 0x23 && $0.command == 0x71 && $0.register == 0x00 }) {
                XCTAssertGreaterThanOrEqual(bootStart.receivedAtUptime - bootTriggeredAt, 0.22, "Boot-guarded 0x23:0x71 must fire only after settle window")
            } else {
                XCTFail("Expected 0x23:0x71 start after boot settle window")
            }

            // Second check: power OFF during a deferred start cancels it with zero wire transmission
            let countBeforeOffCancel = vehicle.auditedRequests.filter { $0.board == 0x23 && $0.command == 0x71 }.count
            client.requestTFTProjectionStart(mode: .mapNavi, resetDashboardExit: true, delaySec: 0.45)
            client.syncBarrier()
            vehicle.setRegister(board: 0x01, register: 0xB2, uint16LE: 0xD803)
            let waitBackOff = Date().addingTimeInterval(2.0)
            while Date() < waitBackOff && client.telemetry.effectiveVehiclePoweredOn != false {
                Thread.sleep(forTimeInterval: 0.01)
            }
            Thread.sleep(forTimeInterval: 0.50)
            let countAfterOffCancel = vehicle.auditedRequests.filter { $0.board == 0x23 && $0.command == 0x71 }.count
            XCTAssertEqual(countAfterOffCancel, countBeforeOffCancel, "Powering OFF during boot settle must cancel pending 0x23:0x71 start")

            client.disconnect()
            client.syncBarrier()
        }
    }

    func testSpeedFusionTurnRealignmentConflictGuardAndCalmCruiseBias() {
        // Part A: 90° right turn + acceleration WITH GPS course in an arbitrarily rotated horizontal IMU plane
        do {
            let fusion = SpeedFusionEngine()
            fusion.gpsInternalLagSeconds = 1.4
            let northAngle = 1.1 // arbitrary horizontal plane azimuth for true North (rad)
            let eastAngle = northAngle - .pi / 2.0

            var t = 10.0
            fusion.ingestGPSSpeed(gpsSpeedMps: 0.0, speedAccuracyMps: 0.5, fixAgeSeconds: 0.05, uptime: t, courseDegrees: 0.0, courseAccuracyDeg: 8.0)

            // Straight launch heading North (course = 0°) -> calibrates worldNorthOffsetRad
            for step in 1...150 {
                t += 0.02
                fusion.ingestHorizontalWorldAccel(
                    axMps2: cos(northAngle) * 2.4,
                    ayMps2: sin(northAngle) * 2.4,
                    rotationRateMag: 0.08,
                    uptime: t
                )
                if step % 50 == 0 {
                    let gpsMps = Double(step / 50) * 2.2
                    fusion.ingestGPSSpeed(gpsSpeedMps: gpsMps, speedAccuracyMps: 0.6, fixAgeSeconds: 0.05, uptime: t, courseDegrees: 0.0, courseAccuracyDeg: 8.0)
                }
            }

            // Cornering slow-down then accelerating out of 90° right turn (course = 90° East)
            let exitGps = [3.6, 5.8, 7.8, 9.0] // 13.0 -> 20.9 -> 28.1 -> 32.4 km/h
            for (idx, gpsMps) in exitGps.enumerated() {
                for _ in 0..<50 {
                    t += 0.02
                    let aMag = idx == 0 ? 0.5 : 2.2
                    fusion.ingestHorizontalWorldAccel(
                        axMps2: cos(eastAngle) * aMag,
                        ayMps2: sin(eastAngle) * aMag,
                        rotationRateMag: idx == 0 ? 0.85 : 0.12,
                        uptime: t
                    )
                }
                fusion.ingestGPSSpeed(gpsSpeedMps: gpsMps, speedAccuracyMps: 0.7, fixAgeSeconds: 0.05, uptime: t, courseDegrees: 90.0, courseAccuracyDeg: 10.0)
                if idx >= 1 {
                    XCTAssertGreaterThanOrEqual(fusion.diagnostics.imuDeltaKmhOverTau, -0.01, "Turn exit acceleration must not produce negative ΔIMU")
                }
            }
            for _ in 0..<25 {
                t += 0.02
                fusion.ingestHorizontalWorldAccel(axMps2: 0.0, ayMps2: 0.0, rotationRateMag: 0.05, uptime: t)
            }
            XCTAssertGreaterThan(fusion.speedKmh, 29.0, "Post-turn speed must track 32.4 km/h instead of stalling in teens (got \(fusion.speedKmh))")
        }

        // Part B: 90° turn + acceleration WITHOUT GPS course (perpendicular re-alignment + trend-conflict guard)
        do {
            let fusion = SpeedFusionEngine()
            var t = 20.0
            fusion.ingestGPSSpeed(gpsSpeedMps: 0.0, speedAccuracyMps: 0.6, fixAgeSeconds: 0.05, uptime: t)
            for step in 1...100 {
                t += 0.02
                fusion.ingestHorizontalWorldAccel(axMps2: 2.5, ayMps2: 0.0, rotationRateMag: 0.08, uptime: t)
                if step % 50 == 0 {
                    fusion.ingestGPSSpeed(gpsSpeedMps: Double(step / 50) * 2.2, speedAccuracyMps: 0.6, fixAgeSeconds: 0.05, uptime: t)
                }
            }
            // Now accelerate perpendicular (+Y) after a 90° turn while GPS climbs 3.8 -> 6.8 -> 8.5 m/s
            let climbGps = [3.8, 6.8, 8.5]
            for (idx, gpsMps) in climbGps.enumerated() {
                for _ in 0..<50 {
                    t += 0.02
                    fusion.ingestHorizontalWorldAccel(axMps2: 0.0, ayMps2: 2.5, rotationRateMag: 0.15, uptime: t)
                }
                fusion.ingestGPSSpeed(gpsSpeedMps: gpsMps, speedAccuracyMps: 0.8, fixAgeSeconds: 0.05, uptime: t)
                if idx >= 1 {
                    XCTAssertGreaterThanOrEqual(fusion.diagnostics.imuDeltaKmhOverTau, -0.01)
                }
            }
            for _ in 0..<25 {
                t += 0.02
                fusion.ingestHorizontalWorldAccel(axMps2: 0.0, ayMps2: 0.0, rotationRateMag: 0.05, uptime: t)
            }
            XCTAssertGreaterThan(fusion.speedKmh, 26.0, "Course-free 90° turn exit must catch up smoothly (got \(fusion.speedKmh))")
        }

        // Part C: Steady cruise with -0.25 m/s² pitch bias must not continuously leak downward
        do {
            let fusion = SpeedFusionEngine()
            var t = 30.0
            let cruiseMps = 25.0 / 3.6
            fusion.ingestGPSSpeed(gpsSpeedMps: cruiseMps, speedAccuracyMps: 0.5, fixAgeSeconds: 0.05, uptime: t)
            for step in 1...250 {
                t += 0.02
                fusion.ingestHorizontalWorldAccel(axMps2: -0.25, ayMps2: 0.0, rotationRateMag: 0.05, uptime: t)
                if step % 50 == 0 {
                    fusion.ingestGPSSpeed(gpsSpeedMps: cruiseMps, speedAccuracyMps: 0.5, fixAgeSeconds: 0.05, uptime: t)
                }
            }
            XCTAssertGreaterThanOrEqual(fusion.speedKmh, 23.8)
            XCTAssertLessThanOrEqual(fusion.speedKmh, 25.8)
            XCTAssertLessThan(abs(fusion.diagnostics.imuDeltaKmhOverTau), 0.5)
        }
    }

    func testBatteryTelemetryResolverBackgroundXiaohaHoldAndBLEYield() throws {
        let resolver = BatteryTelemetryResolver(xiaohaStaleTimeoutSec: 180.0, xiaohaBackgroundHoldTimeoutSec: 1800.0)
        let cfg = BatterySettingsConfig(xiaohaEnabled: true)
        let xiaoha = try XCTUnwrap(XiaohaAdvertisementParser.parse(
            name: "HBB1000000002SOC078",
            deviceID: "XH-1",
            rssi: -62,
            uptime: 100.0
        ))

        // Default (foreground / unrestricted): stale at +500s expires to .none
        let expiredDefault = resolver.resolve(
            isDemoMode: false, demoPercent: nil, demoVoltage: nil,
            bleConnected: false, bleBatteryPercent: nil, bleVoltageVolts: nil, blePowerWatts: nil,
            xiaohaReading: xiaoha, config: cfg, uptime: 600.0
        )
        XCTAssertEqual(expiredDefault.sourceKind, .none)
        XCTAssertNil(expiredDefault.percent)

        // Restricted background streaming hold: keeps 78% within 1800s when no live BLE battery exists
        let held = resolver.resolve(
            isDemoMode: false, demoPercent: nil, demoVoltage: nil,
            bleConnected: false, bleBatteryPercent: nil, bleVoltageVolts: nil, blePowerWatts: nil,
            xiaohaReading: xiaoha, config: cfg, uptime: 600.0,
            allowStaleXiaohaHold: true
        )
        XCTAssertEqual(held.sourceKind, .xiaohaBLE)
        XCTAssertEqual(held.percent, 78)
        XCTAssertEqual(held.xiaohaAgeSec ?? 0, 500.0, accuracy: 0.1)

        // If Ninebot vehicle BLE IS online, fresh BLE battery still takes priority over stale held Xiaoha
        let bleWins = resolver.resolve(
            isDemoMode: false, demoPercent: nil, demoVoltage: nil,
            bleConnected: true, bleBatteryPercent: 82, bleVoltageVolts: 76.5, blePowerWatts: 300,
            xiaohaReading: xiaoha, config: cfg, uptime: 600.0,
            allowStaleXiaohaHold: true
        )
        XCTAssertEqual(bleWins.sourceKind, .vehicleBLE)
        XCTAssertEqual(bleWins.percent, 82)

        // Beyond 1800s cap, even background hold expires cleanly to .none
        let expiredHold = resolver.resolve(
            isDemoMode: false, demoPercent: nil, demoVoltage: nil,
            bleConnected: false, bleBatteryPercent: nil, bleVoltageVolts: nil, blePowerWatts: nil,
            xiaohaReading: xiaoha, config: cfg, uptime: 2000.0,
            allowStaleXiaohaHold: true
        )
        XCTAssertEqual(expiredHold.sourceKind, .none)
        XCTAssertNil(expiredHold.percent)
    }

    func testHeartbeatPacerSpacingAndBacklogAutoDrain() {
        let pacer = NinebotHeartbeatPacer()

        // 1. Spacing guard blocks double-sends inside 0.85s (e.g. recovery + periodic timer overlap)
        XCTAssertTrue(pacer.consumePeriodicTick(at: 10.0))
        pacer.recordSent(at: 10.0)
        XCTAssertFalse(pacer.canSendImmediateRecovery(at: 10.2))
        XCTAssertFalse(pacer.consumePeriodicTick(at: 10.5))
        XCTAssertEqual(pacer.remainingDelayUntilNextSend(at: 10.2), 0.65, accuracy: 0.01)
        XCTAssertTrue(pacer.canSendImmediateRecovery(at: 10.9))

        // 2. Normal healthy replies (lag=0, low RTT) feed congestion governor and never trigger drain
        let ok = pacer.recordReply(echoed: 5, currentCounter: 5, rttMs: 42.0, at: 15.0)
        XCTAssertTrue(ok.feedCongestionGovernor)
        XCTAssertEqual(ok.startedDrainSkipTicks, 0)
        XCTAssertFalse(ok.finishedDrain)
        XCTAssertFalse(pacer.isDraining)

        // 3. Simulate dashboard 5013 RX queue lagging by 2 packets (~2050 ms RTT) for 3 consecutive replies
        let b1 = pacer.recordReply(echoed: 18, currentCounter: 20, rttMs: 2030.0, at: 20.0)
        XCTAssertEqual(b1.startedDrainSkipTicks, 0)
        XCTAssertTrue(b1.feedCongestionGovernor)

        let b2 = pacer.recordReply(echoed: 19, currentCounter: 21, rttMs: 2045.0, at: 21.0)
        XCTAssertEqual(b2.startedDrainSkipTicks, 0)
        XCTAssertTrue(b2.feedCongestionGovernor)

        let b3 = pacer.recordReply(echoed: 20, currentCounter: 22, rttMs: 2060.0, at: 22.0)
        XCTAssertEqual(b3.startedDrainSkipTicks, 2)
        XCTAssertEqual(b3.lagPackets, 2)
        XCTAssertFalse(b3.feedCongestionGovernor)
        XCTAssertTrue(pacer.isDraining)

        // 4. While draining, next 2 periodic ticks are skipped and stale flushing pongs do NOT poison governor
        XCTAssertFalse(pacer.consumePeriodicTick(at: 23.0))
        let flush1 = pacer.recordReply(echoed: 21, currentCounter: 22, rttMs: 1050.0, at: 23.1)
        XCTAssertFalse(flush1.feedCongestionGovernor)
        XCTAssertFalse(flush1.finishedDrain)

        XCTAssertFalse(pacer.consumePeriodicTick(at: 24.0))
        // Next tick at 25.0s resumes sending
        XCTAssertTrue(pacer.consumePeriodicTick(at: 25.0))
        pacer.recordSent(at: 25.0)

        // 5. Fresh reply (lag=0, 45ms) exits drain cleanly and requests smoothed RTT snap
        let recovered = pacer.recordReply(echoed: 23, currentCounter: 23, rttMs: 45.0, at: 25.05)
        XCTAssertTrue(recovered.feedCongestionGovernor)
        XCTAssertTrue(recovered.snapSmoothedRtt)
        XCTAssertTrue(recovered.finishedDrain)
        XCTAssertFalse(pacer.isDraining)

        // 6. Drain cooldown (12s) prevents immediate re-triggering before t=34s
        _ = pacer.recordReply(echoed: 24, currentCounter: 26, rttMs: 2000.0, at: 26.0)
        _ = pacer.recordReply(echoed: 25, currentCounter: 27, rttMs: 2000.0, at: 27.0)
        let cooled = pacer.recordReply(echoed: 26, currentCounter: 28, rttMs: 2000.0, at: 28.0)
        XCTAssertEqual(cooled.startedDrainSkipTicks, 0)

        // 7. Deep backlog (e.g. 7-inch 11-packet queue) chains rapid continuation drains without 12s stall
        let deepPacer = NinebotHeartbeatPacer()
        _ = deepPacer.recordReply(echoed: 10, currentCounter: 21, rttMs: 11_050.0, at: 100.0)
        _ = deepPacer.recordReply(echoed: 11, currentCounter: 22, rttMs: 11_050.0, at: 101.0)
        let d1 = deepPacer.recordReply(echoed: 12, currentCounter: 23, rttMs: 11_050.0, at: 102.0)
        XCTAssertEqual(d1.startedDrainSkipTicks, 3)
        XCTAssertFalse(d1.feedCongestionGovernor)
        // Consume all 3 skipped ticks
        XCTAssertFalse(deepPacer.consumePeriodicTick(at: 103.0))
        XCTAssertFalse(deepPacer.consumePeriodicTick(at: 104.0))
        XCTAssertFalse(deepPacer.consumePeriodicTick(at: 105.0))
        // After drainingUntil (106.5s) expires while lag=8 persists, continuation drain starts in 2 replies (< 12s)
        let cont1 = deepPacer.recordReply(echoed: 15, currentCounter: 23, rttMs: 8_050.0, at: 106.8)
        XCTAssertEqual(cont1.startedDrainSkipTicks, 0)
        XCTAssertFalse(cont1.feedCongestionGovernor)
        let cont2 = deepPacer.recordReply(echoed: 16, currentCounter: 24, rttMs: 8_050.0, at: 107.8)
        XCTAssertEqual(cont2.startedDrainSkipTicks, 3)
        XCTAssertFalse(cont2.feedCongestionGovernor)

        // 8. Edge-triggered (`EPOLLET`) 5-inch dashboard fixed 3-packet pipeline:
        // zero replies arrive while paused, and resuming TX pops counter-3 in ~25ms without shrinking lag.
        // Pacer must pin pipeline lag=3, stop repeating 3s pauses, and report true ~25ms wireless RTT.
        let epollPacer = NinebotHeartbeatPacer()
        for c: UInt32 in 1...4 {
            let t = Double(c)
            XCTAssertTrue(epollPacer.consumePeriodicTick(at: t))
            epollPacer.recordSent(at: t, counter: c)
        }
        _ = epollPacer.recordReply(echoed: 1, currentCounter: 4, rttMs: 3020.0, at: 4.02)
        XCTAssertTrue(epollPacer.consumePeriodicTick(at: 5.0))
        epollPacer.recordSent(at: 5.0, counter: 5)
        _ = epollPacer.recordReply(echoed: 2, currentCounter: 5, rttMs: 3020.0, at: 5.02)
        XCTAssertTrue(epollPacer.consumePeriodicTick(at: 6.0))
        epollPacer.recordSent(at: 6.0, counter: 6)
        let probeStart = epollPacer.recordReply(echoed: 3, currentCounter: 6, rttMs: 3060.0, at: 6.06)
        XCTAssertEqual(probeStart.startedDrainSkipTicks, 3)
        // 3 ticks skipped (7.0, 8.0, 9.0) with zero autonomous replies from dashboard
        XCTAssertFalse(epollPacer.consumePeriodicTick(at: 7.0))
        XCTAssertFalse(epollPacer.consumePeriodicTick(at: 8.0))
        XCTAssertFalse(epollPacer.consumePeriodicTick(at: 9.0))
        // Resume TX at 10.0s (counter=7) -> dashboard immediately echoes counter=4 at 10.025s (lag still 3!)
        // Probe #1 records candidate but waits for 12s cooldown + Probe #2 before pinning (zero false positives)
        XCTAssertTrue(epollPacer.consumePeriodicTick(at: 10.0))
        epollPacer.recordSent(at: 10.0, counter: 7)
        let afterProbe1 = epollPacer.recordReply(echoed: 4, currentCounter: 7, rttMs: 6025.0, at: 10.025)
        XCTAssertFalse(afterProbe1.newlyPinnedPipelineLag)
        XCTAssertEqual(afterProbe1.pinnedPipelineLag, 0)

        // Advance past 12s cooldown from 6.06s (11.0..19.0 -> 19.02 >= 18.06) -> Probe #2 triggers at t=19.02
        var lastProbe2Trigger: NinebotHeartbeatPacer.ReplyDecision?
        for step in 0..<9 {
            let sendT = 11.0 + Double(step)
            let ctr = UInt32(8 + step)
            XCTAssertTrue(epollPacer.consumePeriodicTick(at: sendT))
            epollPacer.recordSent(at: sendT, counter: ctr)
            lastProbe2Trigger = epollPacer.recordReply(echoed: ctr - 3, currentCounter: ctr, rttMs: 3020.0, at: sendT + 0.02)
            XCTAssertFalse(lastProbe2Trigger?.feedCongestionGovernor ?? true)
        }
        XCTAssertEqual(lastProbe2Trigger?.startedDrainSkipTicks, 3)
        XCTAssertFalse(epollPacer.consumePeriodicTick(at: 20.0))
        XCTAssertFalse(epollPacer.consumePeriodicTick(at: 21.0))
        XCTAssertFalse(epollPacer.consumePeriodicTick(at: 22.0))

        // Probe #2 resume at 23.0s (counter=17, echoed=14 in 25ms) -> 2nd confirmation pins pipeline lag=3!
        XCTAssertTrue(epollPacer.consumePeriodicTick(at: 23.0))
        epollPacer.recordSent(at: 23.0, counter: 17)
        let pinned = epollPacer.recordReply(echoed: 14, currentCounter: 17, rttMs: 6025.0, at: 23.025)
        XCTAssertTrue(pinned.newlyPinnedPipelineLag)
        XCTAssertEqual(pinned.pinnedPipelineLag, 3)
        XCTAssertTrue(pinned.snapSmoothedRtt)
        XCTAssertEqual(pinned.effectiveRttMs, 25.0, accuracy: 0.5)
        XCTAssertFalse(epollPacer.isDraining)

        // Steady 1Hz ticks thereafter never trigger another 3s pause and keep reporting ~20ms wireless RTT
        for step in 0..<15 {
            let sendT = 24.0 + Double(step)
            let ctr = UInt32(18 + step)
            XCTAssertTrue(epollPacer.consumePeriodicTick(at: sendT))
            epollPacer.recordSent(at: sendT, counter: ctr)
            let dec = epollPacer.recordReply(echoed: ctr - 3, currentCounter: ctr, rttMs: 3020.0, at: sendT + 0.02)
            XCTAssertEqual(dec.startedDrainSkipTicks, 0)
            XCTAssertEqual(dec.effectiveRttMs, 20.0, accuracy: 0.5)
            XCTAssertTrue(dec.feedCongestionGovernor)
        }

        // If genuine Wi-Fi congestion later adds 2 extra queued packets on top of pinned lag=3 (total lag=5),
        // effective RTT reflects the 2s excess delay and drains only the 2 excess packets!
        epollPacer.recordSent(at: 50.0, counter: 44)
        epollPacer.recordSent(at: 51.0, counter: 45)
        epollPacer.recordSent(at: 52.0, counter: 46)
        let realCong1 = epollPacer.recordReply(echoed: 41, currentCounter: 46, rttMs: 5040.0, at: 52.04)
        XCTAssertEqual(realCong1.effectiveRttMs, 2040.0, accuracy: 1.0)
        epollPacer.recordSent(at: 53.0, counter: 47)
        _ = epollPacer.recordReply(echoed: 42, currentCounter: 47, rttMs: 5040.0, at: 53.04)
        epollPacer.recordSent(at: 54.0, counter: 48)
        let realCong3 = epollPacer.recordReply(echoed: 43, currentCounter: 48, rttMs: 5040.0, at: 54.04)
        XCTAssertEqual(realCong3.startedDrainSkipTicks, 2)
    }

    func testDISStatus0xB2LockBitDecodingAndPowerCyclePolling() {
        // 1. Direct decoding of real mzmix25 DIS 0x01:0xB2 values (0xD801 unlocked/on <-> 0xD803 locked/off)
        var tel = VehicleBLETelemetry()
        XCTAssertTrue(tel.applyDecodedPayload(Data([0x7E, 0x05]), for: .mainPower)) // VCU 0x03 = 1406 (non-zero even when off)
        XCTAssertEqual(tel.effectiveVehiclePoweredOn, true)

        XCTAssertTrue(tel.applyDecodedPayload(Data([0x01, 0xD8]), for: .disStatus)) // 0xD801: bit 1 == 0 -> unlocked/on
        XCTAssertEqual(tel.disStatusRaw, 0xD801)
        XCTAssertEqual(tel.isVehicleLocked, false)
        XCTAssertEqual(tel.effectiveVehiclePoweredOn, true)

        XCTAssertTrue(tel.applyDecodedPayload(Data([0x03, 0xD8]), for: .disStatus)) // 0xD803: bit 1 == 1 -> locked/off
        XCTAssertEqual(tel.disStatusRaw, 0xD803)
        XCTAssertTrue(tel.disStatusSupported)
        XCTAssertEqual(tel.isVehicleLocked, true)
        XCTAssertEqual(tel.effectiveVehiclePoweredOn, false, "DIS 0x01:0xB2 lock bit must override non-zero VCU 0x03")

        // Transient DIS 0x01:0xB2 timeout degradation must NOT fall back to constantly non-zero VCU 0x03
        tel.clearField(.disStatus)
        XCTAssertNil(tel.disStatusRaw)
        XCTAssertTrue(tel.disStatusSupported)
        XCTAssertEqual(tel.mainPowerRaw, 0x057E)
        XCTAssertNil(tel.effectiveVehiclePoweredOn, "Timeout clearing 0xB2 must yield nil instead of false ON from VCU 0x03")

        // Transient BLE reconnect clears live readings while keeping disStatusSupported so early VCU 0x03 cannot fabricate ON
        tel.clearLiveReadings()
        XCTAssertNil(tel.disStatusRaw)
        XCTAssertNil(tel.mainPowerRaw)
        XCTAssertTrue(tel.disStatusSupported)
        XCTAssertNil(tel.effectiveVehiclePoweredOn)
        XCTAssertTrue(tel.applyDecodedPayload(Data([0x5E, 0x05]), for: .mainPower)) // VCU 0x03 = 1374
        XCTAssertNil(tel.effectiveVehiclePoweredOn, "VCU 0x03 arriving before 0xB2 after reconnect must not fabricate ON")

        // Explicit new-session reset clears vehicle capability memory so non-0xB2 models fall back to VCU 0x03 cleanly
        tel.clearLiveReadings(resetVehicleCapabilities: true)
        XCTAssertFalse(tel.disStatusSupported)
        XCTAssertTrue(tel.applyDecodedPayload(Data([0x01, 0x00]), for: .mainPower))
        XCTAssertEqual(tel.effectiveVehiclePoweredOn, true)

        // 2. Backwards-compatible profile decoding fills default DIS 0x01:0xB2 when missing from older JSON
        let legacyJSON = #"{"preset":"mainstream_2w","bleBoard":4,"disBoard":1,"vcuBoard":9,"tftBoard":35}"#.data(using: .utf8)!
        let decodedProfile = try? JSONDecoder().decode(NinebotVehicleProfile.self, from: legacyJSON)
        XCTAssertEqual(decodedProfile?.disStatusReg, NinebotRegisterSpec(board: 0x01, register: 0xB2, length: 2))

        // 3. End-to-end read-only BLE polling catches 0xD801 -> 0xD803 -> 0xD801 transition
        let transport = MockBLETransport()
        let vehicle = try! MockNinebotV2VehicleResponder(sn: Self.vecSN, bleKeyHex: Self.vecBLEKeyHex16)
        vehicle.setRegister(board: 0x01, register: 0x26, uint16LE: 0)
        vehicle.setRegister(board: 0x01, register: 0xB2, uint16LE: 0xD801) // unlocked/on
        vehicle.setRegister(board: 0x09, register: 0x03, uint16LE: 0x057E) // constant 1406
        vehicle.attach(to: transport)

        let fastTiming = NinebotBLETelemetryClient.TimingConfig(
            authTimeoutSec: 1.0,
            requestTimeoutSec: 0.2,
            pollIntervalSec: 0.005
        )
        let client = NinebotBLETelemetryClient(transport: transport, timing: fastTiming)
        client.connect(
            credentials: NinebotBLECredentials(sn: Self.vecSN, bleKeyHex: Self.vecBLEKeyHex16),
            profile: .defaultTwoWheeler
        )

        // A full polling cycle can take longer on shared CI runners.
        func waitFor(_ predicate: () -> Bool, timeout: TimeInterval = 5.0) -> Bool {
            let deadline = ProcessInfo.processInfo.systemUptime + timeout
            while ProcessInfo.processInfo.systemUptime < deadline {
                if predicate() { return true }
                Thread.sleep(forTimeInterval: 0.01)
            }
            return predicate()
        }

        XCTAssertTrue(waitFor { client.telemetry.disStatusRaw == 0xD801 })
        XCTAssertEqual(client.telemetry.effectiveVehiclePoweredOn, true)

        vehicle.setRegister(board: 0x01, register: 0xB2, uint16LE: 0xD803) // power off / lock
        XCTAssertTrue(waitFor { client.telemetry.disStatusRaw == 0xD803 })
        XCTAssertEqual(client.telemetry.isVehicleLocked, true)
        XCTAssertEqual(client.telemetry.effectiveVehiclePoweredOn, false)

        vehicle.setRegister(board: 0x01, register: 0xB2, uint16LE: 0xD801) // power back on / unlock
        XCTAssertTrue(waitFor { client.telemetry.disStatusRaw == 0xD801 })
        XCTAssertEqual(client.telemetry.isVehicleLocked, false)
        XCTAssertEqual(client.telemetry.effectiveVehiclePoweredOn, true)

        for req in vehicle.auditedRequests where !req.isHandshake {
            XCTAssertEqual(req.command, 0x01, "DIS 0xB2 polling must remain strictly read-only cmd=0x01")
        }
        client.disconnect()
        client.syncBarrier()

        // 4. Regression (real-log 14:16:39): once DIS 0x01:0xB2 confirms locked while VCU 0x03=1374 stays non-zero,
        //    dropping DIS 0x01:0xB2 (timeout degradation) must NEVER fabricate a false OFF->ON power-on transition.
        let dropTransport = MockBLETransport()
        let dropVehicle = try! MockNinebotV2VehicleResponder(sn: Self.vecSN, bleKeyHex: Self.vecBLEKeyHex16)
        dropVehicle.setRegister(board: 0x01, register: 0x26, uint16LE: 0)
        dropVehicle.setRegister(board: 0x01, register: 0xB2, uint16LE: 0x9842) // locked/off
        dropVehicle.setRegister(board: 0x09, register: 0x03, uint16LE: 1374)   // non-zero even when locked
        dropVehicle.attach(to: dropTransport)

        let dropTiming = NinebotBLETelemetryClient.TimingConfig(
            authTimeoutSec: 1.0,
            requestTimeoutSec: 0.04,
            pollIntervalSec: 0.008,
            backgroundStandbyPollIntervalSec: 0.015,
            registerCooldownSec: 0.12,
            maxRegisterCooldownSec: 0.25,
            maxConsecutiveTimeouts: 10
        )
        let dropClient = NinebotBLETelemetryClient(transport: dropTransport, timing: dropTiming)
        let logLock = NSLock()
        var observedTrueDuringDrop = false
        var dropLogs: [String] = []
        var disDropped = false
        dropClient.onLog = { msg in
            logLock.withLock { dropLogs.append(msg) }
        }
        dropClient.onTelemetryUpdated = { snap in
            logLock.withLock {
                if disDropped && snap.effectiveVehiclePoweredOn == true {
                    observedTrueDuringDrop = true
                }
            }
        }
        dropClient.setBackgroundStandbyMode(true)
        dropClient.connect(
            credentials: NinebotBLECredentials(sn: Self.vecSN, bleKeyHex: Self.vecBLEKeyHex16),
            profile: .defaultTwoWheeler
        )
        XCTAssertTrue(waitFor { dropClient.telemetry.disStatusRaw == 0x9842 })
        XCTAssertEqual(dropClient.telemetry.effectiveVehiclePoweredOn, false)
        XCTAssertTrue(dropClient.telemetry.disStatusSupported)

        logLock.withLock { disDropped = true }
        dropVehicle.dropRegister(board: 0x01, register: 0xB2)
        XCTAssertTrue(waitFor { dropClient.telemetry.disStatusRaw == nil && dropClient.telemetry.mainPowerRaw == 1374 })
        XCTAssertTrue(dropClient.telemetry.disStatusSupported)
        XCTAssertNil(dropClient.telemetry.effectiveVehiclePoweredOn)
        XCTAssertFalse(logLock.withLock { observedTrueDuringDrop }, "0xB2 timeout degradation must never emit effectiveVehiclePoweredOn == true from VCU 0x03")
        XCTAssertFalse(
            logLock.withLock { dropLogs.contains { $0.contains("检测到车辆开机") } },
            "0xB2 timeout degradation must not falsely trigger boot guard"
        )

        logLock.withLock { disDropped = false }
        dropVehicle.restoreRegister(board: 0x01, register: 0xB2)
        dropVehicle.setRegister(board: 0x01, register: 0xB2, uint16LE: 0xD841) // real unlock / power on
        XCTAssertTrue(waitFor { dropClient.telemetry.disStatusRaw == 0xD841 })
        XCTAssertEqual(dropClient.telemetry.effectiveVehiclePoweredOn, true)
        dropClient.disconnect()
        dropClient.syncBarrier()
    }

    func testAppUpdateCheckerSemVerAndParsersAndURLPinning() {
        // 1. Semantic version parsing & comparison
        let v135 = AppSemanticVersion.parse("v1.3.5")
        let v1310 = AppSemanticVersion.parse("1.3.10")
        let v135Beta2 = AppSemanticVersion.parse("v1.3.5-beta.2")
        let v135Beta10 = AppSemanticVersion.parse("v1.3.5-beta.10")
        let v167 = AppSemanticVersion.parse("1.6.7")
        let v1671 = AppSemanticVersion.parse("v1.6.7.1")
        let v1672 = AppSemanticVersion.parse("1.6.7.2")
        let v168 = AppSemanticVersion.parse("1.6.8")
        XCTAssertNotNil(v135)
        XCTAssertNotNil(v1310)
        XCTAssertNotNil(v135Beta2)
        XCTAssertNotNil(v135Beta10)
        XCTAssertNotNil(v167)
        XCTAssertNotNil(v1671)
        XCTAssertNotNil(v1672)
        XCTAssertNotNil(v168)
        XCTAssertTrue(v1310! > v135!)
        XCTAssertTrue(v135! > v135Beta10!)
        XCTAssertTrue(v135Beta10! > v135Beta2!)
        XCTAssertTrue(v1671! > v167!)
        XCTAssertTrue(v1672! > v1671!)
        XCTAssertTrue(v168! > v1672!)
        XCTAssertEqual(v1671?.coreString, "1.6.7.1")
        XCTAssertEqual(v1671?.normalizedTag, "v1.6.7.1")
        XCTAssertTrue(AppUpdateChecker.isNewer(remote: v1671!, thanCurrent: "1.6.7"))
        XCTAssertFalse(AppUpdateChecker.isNewer(remote: v1671!, thanCurrent: "1.6.7.1"))
        XCTAssertFalse(AppUpdateChecker.isNewer(remote: v135!, thanCurrent: "1.3.5"))
        XCTAssertTrue(AppUpdateChecker.isNewer(remote: v1310!, thanCurrent: "1.3.5"))
        XCTAssertNil(AppSemanticVersion.parse("404"))
        XCTAssertNil(AppSemanticVersion.parse(""))
        XCTAssertNil(AppSemanticVersion.parse("not-a-version"))

        // 2. jsDelivr parser ignores prerelease for stable installs and picks highest version
        let jsDelivrJSON = Data("""
        {
          "type": "gh",
          "name": "zyfzsi/NinebotDash",
          "versions": [
            { "version": "1.3.6-beta.1" },
            { "version": "1.3.4" },
            { "version": "1.3.5" }
          ]
        }
        """.utf8)
        let stableParsed = AppUpdateChecker.parseJsDelivrVersions(data: jsDelivrJSON, allowPrerelease: false)
        XCTAssertEqual(stableParsed?.version, v135)
        XCTAssertEqual(stableParsed?.releaseURL, AppUpdateChecker.defaultReleasesPageURL)

        let betaParsed = AppUpdateChecker.parseJsDelivrVersions(data: jsDelivrJSON, allowPrerelease: true)
        XCTAssertEqual(betaParsed?.tagName, "v1.3.6-beta.1")

        // 3. GitHub Releases Atom parser extracts tag, title, and pinned URL
        let atomXML = """
        <?xml version="1.0" encoding="UTF-8"?>
        <feed xmlns="http://www.w3.org/2005/Atom">
          <entry>
            <id>tag:github.com,2008:Repository/1/v1.3.7-beta.1</id>
            <link rel="alternate" type="text/html" href="https://github.com/zyfzsi/NinebotDash/releases/tag/v1.3.7-beta.1"/>
            <title>NinebotDash v1.3.7-beta.1</title>
          </entry>
          <entry>
            <id>tag:github.com,2008:Repository/1/v1.3.6</id>
            <link rel="alternate" type="text/html" href="https://github.com/zyfzsi/NinebotDash/releases/tag/v1.3.6"/>
            <title>NinebotDash v1.3.6 (Build 15)</title>
          </entry>
        </feed>
        """
        let atomParsed = AppUpdateChecker.parseGitHubReleasesAtom(xmlText: atomXML, allowPrerelease: false, sourceName: "gh-proxy.com")
        XCTAssertEqual(atomParsed?.tagName, "v1.3.6")
        XCTAssertEqual(atomParsed?.title, "NinebotDash v1.3.6 (Build 15)")
        XCTAssertEqual(atomParsed?.releaseURL, "https://github.com/zyfzsi/NinebotDash/releases/tag/v1.3.6")
        XCTAssertEqual(atomParsed?.sourceName, "gh-proxy.com")

        // 4. Shields JSON parser
        let shieldsJSON = Data(#"{"label":"release","message":"v1.3.6","value":"v1.3.6"}"#.utf8)
        let shieldsParsed = AppUpdateChecker.parseShieldsReleaseJSON(data: shieldsJSON, allowPrerelease: false)
        XCTAssertEqual(shieldsParsed?.tagName, "v1.3.6")
        XCTAssertEqual(shieldsParsed?.releaseURL, AppUpdateChecker.defaultReleasesPageURL)

        // 5. GitHub Latest Release JSON parser + strict URL pinning against proxy hijack
        let ghHijackedJSON = Data("""
        {
          "tag_name": "v1.3.6",
          "name": "NinebotDash v1.3.6",
          "html_url": "https://evil.example.com/phishing.apk",
          "draft": false,
          "prerelease": false
        }
        """.utf8)
        let ghParsed = AppUpdateChecker.parseGitHubLatestReleaseJSON(data: ghHijackedJSON, allowPrerelease: false)
        XCTAssertEqual(ghParsed?.tagName, "v1.3.6")
        XCTAssertEqual(ghParsed?.releaseURL, AppUpdateChecker.defaultReleasesPageURL)

        let ghDraftJSON = Data(#"{"tag_name":"v1.4.0","draft":true,"prerelease":false}"#.utf8)
        XCTAssertNil(AppUpdateChecker.parseGitHubLatestReleaseJSON(data: ghDraftJSON, allowPrerelease: true))
    }

    func testV2HandshakeDiagnosticsRedaction32ByteKeyAndMixedCaseBLEName() throws {
        let fastTiming = NinebotBLETelemetryClient.TimingConfig(
            authTimeoutSec: 1.0,
            requestTimeoutSec: 0.05,
            pollIntervalSec: 0.01,
            registerCooldownSec: 10.0,
            maxConsecutiveTimeouts: 4,
            maxConsecutiveMACErrors: 2,
            reconnectBaseDelaySec: 0.06,
            reconnectMaxDelaySec: 0.12
        )

        // 1. 32-byte (64-HEX) V2 key + mixed-case advertised BLE name connects & reads telemetry with sanitized logs
        let mixedBleName = "Ninebot_Test01"
        let okTransport = MockBLETransport()
        let okVehicle = try MockNinebotV2VehicleResponder(sn: Self.vecSN, bleKeyHex: Self.vecBLEKeyHex32, bleName: mixedBleName)
        okVehicle.setRegister(board: 0x01, register: 0x26, uint16LE: 325) // 32.5 km/h
        okVehicle.attach(to: okTransport)

        var okLogs: [String] = []
        let okClient = NinebotBLETelemetryClient(transport: okTransport, timing: fastTiming)
        okClient.onLog = { okLogs.append($0) }
        okClient.connect(
            credentials: NinebotBLECredentials(
                sn: Self.vecSN,
                bleKeyHex: Self.vecBLEKeyHex32,
                preferredDeviceName: mixedBleName
            ),
            profile: .defaultTwoWheeler
        )

        let deadline = Date().addingTimeInterval(2.0)
        while Date() < deadline {
            if okClient.state.isConnected, let spd = okClient.telemetry.speedKmh, abs(spd - 32.5) < 0.01 {
                break
            }
            Thread.sleep(forTimeInterval: 0.015)
        }
        okClient.syncBarrier()
        XCTAssertTrue(okClient.state.isConnected)
        XCTAssertEqual(okClient.telemetry.speedKmh ?? -1, 32.5, accuracy: 0.01)

        let joinedOkLogs = okLogs.joined(separator: "\n").lowercased()
        XCTAssertTrue(okLogs.contains { $0.contains("0x5B") && $0.contains("0x5D") })
        // Strictly zero secret key bytes or authParam bytes in logs
        XCTAssertFalse(joinedOkLogs.contains(Self.vecBLEKeyHex16))
        XCTAssertFalse(joinedOkLogs.contains(Self.vecBLEKeyHex32))
        XCTAssertFalse(joinedOkLogs.contains(Self.vecAuthParam.ninebotHexString))
        for req in okVehicle.auditedRequests {
            XCTAssertNotEqual(req.command, 0x5C, "SET_PWD (0x5C) must NEVER be sent")
            if !req.isHandshake {
                XCTAssertEqual(req.command, 0x01)
            }
        }
        okClient.disconnect()
        okClient.syncBarrier()

        // 2. Rejected 0x5D logs sanitized diagnostic summary while UI message stays plain Chinese
        let rejTransport = MockBLETransport()
        let rejVehicle = try MockNinebotV2VehicleResponder(sn: Self.vecSN, bleKeyHex: Self.vecBLEKeyHex16)
        rejVehicle.authIndexToReturn = 2
        rejVehicle.attach(to: rejTransport)

        var rejLogs: [String] = []
        let rejClient = NinebotBLETelemetryClient(transport: rejTransport, timing: fastTiming)
        rejClient.onLog = { rejLogs.append($0) }
        rejClient.connect(credentials: NinebotBLECredentials(sn: Self.vecSN, bleKeyHex: Self.vecBLEKeyHex16), profile: .defaultTwoWheeler)
        Thread.sleep(forTimeInterval: 0.25)
        rejClient.syncBarrier()

        if case .keyInvalid(let uiMsg) = rejClient.state {
            XCTAssertTrue(uiMsg.contains("不匹配"))
            XCTAssertFalse(uiMsg.contains("0x5B"))
            XCTAssertFalse(uiMsg.contains("0x5D"))
            XCTAssertFalse(uiMsg.contains("0x5C"))
            XCTAssertFalse(uiMsg.contains("V2"))
        } else {
            XCTFail("Expected .keyInvalid, got \(rejClient.state)")
        }
        XCTAssertEqual(rejTransport.connectCount, 1)
        XCTAssertTrue(rejLogs.contains { $0.contains("0x5D摘要：") && $0.contains("idx=2") })
        XCTAssertFalse(rejLogs.joined(separator: "\n").lowercased().contains(Self.vecBLEKeyHex16))
        rejClient.disconnect()
        rejClient.syncBarrier()
    }

    func testAmapGeoMathAndNavigationParsers() throws {
        // 1. WGS-84 -> GCJ-02 inside mainland China shifts ~300-700m, outside China passes through unchanged
        let beijingWgs = NavigationGeoPoint(latitude: 39.9087, longitude: 116.3975)
        let beijingGcj = GeoCoordMath.wgs84ToGcj02(beijingWgs)
        let shift = GeoCoordMath.haversineMeters(beijingWgs, beijingGcj)
        XCTAssertGreaterThan(shift, 200.0)
        XCTAssertLessThan(shift, 900.0)

        let nyWgs = NavigationGeoPoint(latitude: 40.7128, longitude: -74.0060)
        XCTAssertEqual(GeoCoordMath.wgs84ToGcj02(nyWgs), nyWgs)

        // 2. Web Mercator pixel round-trip accuracy
        let px = GeoCoordMath.latLngToWorldPx(beijingGcj, zoom: 16)
        let back = GeoCoordMath.worldPxToLatLng(px, zoom: 16)
        XCTAssertEqual(back.latitude, beijingGcj.latitude, accuracy: 1e-6)
        XCTAssertEqual(back.longitude, beijingGcj.longitude, accuracy: 1e-6)

        // 3. Key redactor never exposes middle characters
        XCTAssertEqual(AmapKeyRedactor.mask("abcdef1234567890wxyz"), "abcd****wxyz")
        XCTAssertEqual(AmapKeyRedactor.mask(""), "(未配置)")

        // 4. Inputtips parser handles array-typed empty fields (`city: []`, `address: []`) & drops empty locations
        let tipsJSON = """
        {"status":"1","info":"OK","infocode":"10000","tips":[
          {"id":"B01","name":"天安门","district":"北京市东城区","location":"116.397463,39.909187","address":"长安街北侧","city":[]},
          {"id":"B02","name":"朝阳区","district":"北京市","location":"","address":[]}
        ]}
        """.data(using: .utf8)!
        let tips = try AmapWebServiceClient.parseInputTipsResponse(tipsJSON, nearGcj02: beijingGcj)
        XCTAssertEqual(tips.count, 1)
        XCTAssertEqual(tips[0].name, "天安门")
        XCTAssertNotNil(tips[0].distanceMeters)

        // 5. Place/Text v5 parser
        let placeJSON = """
        {"status":"1","info":"OK","infocode":"10000","pois":[
          {"id":"P1","name":"三里屯","address":"工体北路","cityname":"北京市","adname":"朝阳区","location":"116.455294,39.937492"}
        ]}
        """.data(using: .utf8)!
        let pois = try AmapWebServiceClient.parsePlaceTextResponse(placeJSON, nearGcj02: beijingGcj)
        XCTAssertEqual(pois.count, 1)
        XCTAssertEqual(pois[0].district, "北京市朝阳区")

        // 6. Direction v5 electrobike parser handles mixed String/Int distance & nested cost.duration + navi.action
        let dirJSON = """
        {"status":"1","info":"OK","infocode":"10000","route":{
          "origin":"116.481028,39.989643","destination":"116.480000,39.992000",
          "paths":[{"distance":"320","duration":"62","steps":[
            {"instruction":"向北骑行120米左转","orientation":"北","road_name":"阜荣街","step_distance":120,
             "cost":{"duration":"24"},"navi":{"action":"左转","assistant_action":""},
             "polyline":"116.481028,39.989643;116.481028,39.990723"},
            {"instruction":"沿望京街向西骑行200米到达目的地","orientation":"西","road_name":"望京街","step_distance":"200",
             "cost":{"duration":"38"},"navi":{"action":"","assistant_action":"到达目的地"},
             "polyline":"116.481028,39.990723;116.478700,39.990723"}
          ]}]
        }}
        """.data(using: .utf8)!
        let route = try AmapWebServiceClient.parseDirectionV5Response(
            dirJSON,
            mode: .electrobike,
            fallbackOrigin: beijingGcj,
            fallbackDestination: beijingGcj,
            destinationName: "望京SOHO"
        )
        XCTAssertEqual(route.steps.count, 2)
        XCTAssertEqual(route.totalDistanceMeters, 320.0, accuracy: 0.1)
        XCTAssertEqual(route.totalDurationSeconds, 62.0, accuracy: 0.1)
        XCTAssertEqual(route.steps[0].maneuver, .left)
        XCTAssertEqual(route.steps[1].maneuver, .arrive)

        // 7. Key platform mismatch infocode maps to friendly Chinese guidance
        let errJSON = #"{"status":"0","info":"USERKEY_PLAT_NOMATCH","infocode":"10009"}"#.data(using: .utf8)!
        XCTAssertThrowsError(try AmapWebServiceClient.parseInputTipsResponse(errJSON)) { err in
            XCTAssertTrue(err.localizedDescription.contains("Web服务"))
        }
    }

    func testCyclingNavigationEngineProgressionOffRouteAndArrival() {
        // Use coordinates outside China so WGS-84 == GCJ-02 for exact geometric assertions
        let p0 = NavigationGeoPoint(latitude: 35.0000, longitude: 139.0000)
        let p1 = NavigationGeoPoint(latitude: 35.0020, longitude: 139.0000) // ~222 m North
        let p2 = NavigationGeoPoint(latitude: 35.0020, longitude: 138.9980) // ~182 m West

        let route = NavigationRoute(
            travelMode: .electrobike,
            origin: p0,
            destination: p2,
            destinationName: "测试目的地",
            totalDistanceMeters: 404.0,
            totalDurationSeconds: 80.0,
            steps: [
                NavigationRouteStep(
                    instruction: "向北骑行222米左转", roadName: "主干道", orientation: "北",
                    distanceMeters: 222.0, durationSeconds: 44.0, maneuver: .left, rawAction: "左转",
                    polyline: [p0, p1]
                ),
                NavigationRouteStep(
                    instruction: "向西骑行182米到达目的地", roadName: "西街", orientation: "西",
                    distanceMeters: 182.0, durationSeconds: 36.0, maneuver: .arrive, rawAction: "到达目的地",
                    polyline: [p1, p2]
                )
            ]
        )

        let engine = CyclingNavigationEngine()
        engine.startRoute(route, at: 10.0)

        // Midpoint of leg 1 heading North (0 deg): turn vertex p1 must project straight ahead (-Y, x ≈ 0)
        let mid1 = NavigationGeoPoint(latitude: 35.0010, longitude: 139.0000)
        let out1 = engine.update(wgs84Point: mid1, gpsAccuracyMeters: 5.0, headingDegrees: 0.0, speedKmh: 28.0, uptime: 12.0)
        XCTAssertEqual(out1.hudState.status, .navigating)
        XCTAssertEqual(out1.hudState.maneuver, .left)
        XCTAssertEqual(out1.hudState.nextRoadName, "西街")
        XCTAssertGreaterThan(out1.hudState.nextTurnDistanceMeters, 90.0)
        XCTAssertLessThan(out1.hudState.nextTurnDistanceMeters, 130.0)
        XCTAssertTrue(out1.hudState.hasNextTurnPoint)
        XCTAssertEqual(out1.hudState.nextTurnX, 0.0, accuracy: 2.0)
        XCTAssertLessThan(out1.hudState.nextTurnY, -40.0)
        XCTAssertFalse(out1.shouldRequestReroute)

        // Off-route ~120 m East sustained for >= 4s -> triggers automatic reroute once, then respects cooldown
        let offPt = NavigationGeoPoint(latitude: 35.0010, longitude: 139.0013)
        let off1 = engine.update(wgs84Point: offPt, gpsAccuracyMeters: 6.0, headingDegrees: 90.0, speedKmh: 20.0, uptime: 26.0)
        XCTAssertFalse(off1.shouldRequestReroute)
        let off2 = engine.update(wgs84Point: offPt, gpsAccuracyMeters: 6.0, headingDegrees: 90.0, speedKmh: 20.0, uptime: 30.5)
        XCTAssertTrue(off2.shouldRequestReroute)
        XCTAssertEqual(off2.hudState.status, .rerouting)
        // Within 15s cooldown: must not spam reroute
        let off3 = engine.update(wgs84Point: offPt, gpsAccuracyMeters: 6.0, headingDegrees: 90.0, speedKmh: 20.0, uptime: 35.0)
        XCTAssertFalse(off3.shouldRequestReroute)

        // Snap back onto leg 2 and arrive at destination
        let onLeg2 = NavigationGeoPoint(latitude: 35.0020, longitude: 138.9990)
        let back = engine.update(wgs84Point: onLeg2, gpsAccuracyMeters: 5.0, headingDegrees: 270.0, speedKmh: 20.0, uptime: 38.0)
        XCTAssertEqual(back.hudState.status, .navigating)

        let arrived = engine.update(wgs84Point: p2, gpsAccuracyMeters: 5.0, headingDegrees: 270.0, speedKmh: 5.0, uptime: 45.0)
        XCTAssertEqual(arrived.hudState.status, .arrived)
        XCTAssertNil(engine.currentRoute)
        XCTAssertEqual(engine.currentStatus, .idle)

        // Subsequent updates after arrival stay idle with no active route or reroute
        let afterArrival = engine.update(wgs84Point: p2, gpsAccuracyMeters: 5.0, headingDegrees: 270.0, speedKmh: 0.0, uptime: 46.0)
        XCTAssertEqual(afterArrival.hudState.status, .idle)
        XCTAssertEqual(afterArrival.hudState.destinationName, "")
        XCTAssertFalse(afterArrival.shouldRequestReroute)
    }

    func testNavHudThemeKeepoutZeroOverlapAndFrameGateNavSensitivity() throws {
        let renderer = DashboardRenderer()
        let sim = DemoRideSimulator()
        var snap = TelemetrySnapshot()
        for _ in 0..<80 { snap = sim.advance(dt: 0.04, dashboardConnected: true) }

        let pb = try XCTUnwrap(renderer.renderPixelBuffer(snapshot: snap, theme: .navHud, drawKeepoutGuides: false))
        CVPixelBufferLockBaseAddress(pb, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(pb, .readOnly) }
        let base = try XCTUnwrap(CVPixelBufferGetBaseAddress(pb)).assumingMemoryBound(to: UInt8.self)
        let bpr = CVPixelBufferGetBytesPerRow(pb)

        // Top forbidden bar (0..848 x 0..44) must be strictly pure black (0 non-black pixels)
        for y in 0..<44 {
            for x in 0..<848 {
                let off = y * bpr + x * 4
                XCTAssertEqual(base[off], 0, "Top bar pixel (\(x),\(y)) B non-zero")
                XCTAssertEqual(base[off + 1], 0, "Top bar pixel (\(x),\(y)) G non-zero")
                XCTAssertEqual(base[off + 2], 0, "Top bar pixel (\(x),\(y)) R non-zero")
            }
        }
        // Right forbidden floating box (642..844 x 44..260) must be strictly pure black
        for y in 44..<260 {
            for x in 642..<844 {
                let off = y * bpr + x * 4
                XCTAssertEqual(base[off], 0, "Right box pixel (\(x),\(y)) B non-zero")
                XCTAssertEqual(base[off + 1], 0, "Right box pixel (\(x),\(y)) G non-zero")
                XCTAssertEqual(base[off + 2], 0, "Right box pixel (\(x),\(y)) R non-zero")
            }
        }
        // Left symmetric navigation box (4..206 x 44..260) must have rich drawn content
        var litLeftPixels = 0
        for y in 44..<260 {
            for x in 4..<206 {
                let off = y * bpr + x * 4
                if base[off] > 20 || base[off + 1] > 20 || base[off + 2] > 20 {
                    litLeftPixels += 1
                }
            }
        }
        XCTAssertGreaterThan(litLeftPixels, 3000)

        // Frame gate must immediately wake when parked navigation tile token or road name updates
        let gate = DashboardFrameGate(idleKeepaliveInterval: 0.5)
        var parkedNav = TelemetrySnapshot(
            speedKmh: 0.0, longitudinalG: 0.0, vehiclePowerWatts: 0.0, isSimulated: false,
            navigation: NavigationHUDState(status: .navigating, maneuver: .left, nextTurnDistanceMeters: 120.0, nextRoadName: "阜荣街", mapBackdropToken: 1)
        )
        XCTAssertTrue(gate.shouldSend(snapshot: parkedNav, theme: .navHud, uptime: 50.0))
        XCTAssertFalse(gate.shouldSend(snapshot: parkedNav, theme: .navHud, uptime: 50.1))
        parkedNav.navigation = NavigationHUDState(status: .navigating, maneuver: .left, nextTurnDistanceMeters: 120.0, nextRoadName: "阜荣街", mapBackdropToken: 2)
        XCTAssertTrue(gate.shouldSend(snapshot: parkedNav, theme: .navHud, uptime: 50.15))
        parkedNav.navigation = NavigationHUDState(status: .navigating, maneuver: .left, nextTurnDistanceMeters: 120.0, nextRoadName: "望京街", mapBackdropToken: 2)
        XCTAssertTrue(gate.shouldSend(snapshot: parkedNav, theme: .navHud, uptime: 50.2))
        // Toggling Simple Mode while parked must immediately wake frame gate
        parkedNav.navigation = NavigationHUDState(status: .navigating, maneuver: .left, nextTurnDistanceMeters: 120.0, nextRoadName: "望京街", mapBackdropToken: 2, simpleMode: true)
        XCTAssertTrue(gate.shouldSend(snapshot: parkedNav, theme: .navHud, uptime: 50.25))

        // Simple mode renders large arrow + distance inside left box with strictly 0 keepout bleed and suppresses backdrop in engine
        let simpleEngine = CyclingNavigationEngine()
        let simpleOut = simpleEngine.update(
            wgs84Point: NavigationGeoPoint(latitude: 39.9087, longitude: 116.3975),
            gpsAccuracyMeters: 5.0,
            headingDegrees: 0.0,
            speedKmh: 20.0,
            uptime: 1.0,
            tileAlignment: NavigationTileAlignment(zoom: 16, centerWorldPx: GeoCoordMath.MercatorPixel(x: 0.0, y: 0.0), token: 7),
            simpleMode: true
        )
        XCTAssertTrue(simpleOut.hudState.simpleMode)
        XCTAssertFalse(simpleOut.hudState.hasMapBackdrop)

        var simpleSnap = snap
        simpleSnap.navigation = NavigationHUDState(
            status: .navigating,
            travelMode: .electrobike,
            destinationName: "三里屯",
            maneuver: .left,
            nextTurnDistanceMeters: 120.0,
            nextRoadName: "工体北路",
            remainingDistanceMeters: 4200.0,
            remainingDurationSeconds: 780.0,
            simpleMode: true
        )
        let simplePB = try XCTUnwrap(renderer.renderPixelBuffer(snapshot: simpleSnap, theme: .navHud, drawKeepoutGuides: false))
        CVPixelBufferLockBaseAddress(simplePB, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(simplePB, .readOnly) }
        let simpleBase = try XCTUnwrap(CVPixelBufferGetBaseAddress(simplePB)).assumingMemoryBound(to: UInt8.self)
        let simpleBpr = CVPixelBufferGetBytesPerRow(simplePB)
        for y in 0..<44 {
            for x in 0..<848 {
                let off = y * simpleBpr + x * 4
                XCTAssertEqual(simpleBase[off] | simpleBase[off + 1] | simpleBase[off + 2], 0)
            }
        }
        for y in 44..<260 {
            for x in 642..<844 {
                let off = y * simpleBpr + x * 4
                XCTAssertEqual(simpleBase[off] | simpleBase[off + 1] | simpleBase[off + 2], 0)
            }
        }
        var litSimpleLeft = 0
        for y in 48..<256 {
            for x in 8..<202 {
                let off = y * simpleBpr + x * 4
                if simpleBase[off] > 25 || simpleBase[off + 1] > 25 || simpleBase[off + 2] > 25 {
                    litSimpleLeft += 1
                }
            }
        }
        XCTAssertGreaterThan(litSimpleLeft, 2500)

        // Asymmetric bitmap tile anchor + rotation verification: render real dynamic backdrop with nonzero offset & heading
        let cs = CGColorSpaceCreateDeviceRGB()
        var tileBytes = [UInt8](repeating: 0, count: 512 * 512 * 4)
        for y in 0..<512 {
            for x in 0..<512 {
                let off = (y * 512 + x) * 4
                tileBytes[off] = x < 256 ? 30 : 90
                tileBytes[off + 1] = y < 256 ? 40 : 110
                tileBytes[off + 2] = 140
                tileBytes[off + 3] = 255
            }
        }
        let tileCtx = try XCTUnwrap(CGContext(
            data: &tileBytes,
            width: 512,
            height: 512,
            bitsPerComponent: 8,
            bytesPerRow: 512 * 4,
            space: cs,
            bitmapInfo: CGBitmapInfo.byteOrder32Big.rawValue | CGImageAlphaInfo.premultipliedLast.rawValue
        ))
        let tileImg = try XCTUnwrap(tileCtx.makeImage())
        renderer.setDynamicMapBackdrop(tileImg)
        defer { renderer.setDynamicMapBackdrop(nil) }
        var mapSnap = snap
        mapSnap.navigation = NavigationHUDState(
            status: .navigating,
            travelMode: .electrobike,
            destinationName: "三里屯",
            maneuver: .slightRight,
            nextTurnDistanceMeters: 85.0,
            nextRoadName: "工体北路",
            remainingDistanceMeters: 1200.0,
            remainingDurationSeconds: 240.0,
            hasMapBackdrop: true,
            mapBackdropOffsetX: 38.0,
            mapBackdropOffsetY: -26.0,
            mapBackdropScale: 1.25,
            mapBackdropToken: 9,
            mapHeadingDeg: 90.0,
            upcomingPoints: [NavigationMapPoint(x: 0.0, y: 0.0), NavigationMapPoint(x: 0.0, y: -60.0), NavigationMapPoint(x: 40.0, y: -90.0)]
        )
        let mapPB = try XCTUnwrap(renderer.renderPixelBuffer(snapshot: mapSnap, theme: .navHud, drawKeepoutGuides: false))
        CVPixelBufferLockBaseAddress(mapPB, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(mapPB, .readOnly) }
        let mapBase = try XCTUnwrap(CVPixelBufferGetBaseAddress(mapPB)).assumingMemoryBound(to: UInt8.self)
        let mapBpr = CVPixelBufferGetBytesPerRow(mapPB)
        // Top keepout and right keepout remain strictly 0 non-black pixels even with rotated 512x512 backdrop
        for y in 0..<44 {
            for x in 0..<848 {
                let off = y * mapBpr + x * 4
                XCTAssertEqual(mapBase[off] | mapBase[off + 1] | mapBase[off + 2], 0)
            }
        }
        for y in 44..<260 {
            for x in 642..<844 {
                let off = y * mapBpr + x * 4
                XCTAssertEqual(mapBase[off] | mapBase[off + 1] | mapBase[off + 2], 0)
            }
        }
    }

    func testNavigationEdgeCasesUTurnStaleFixArrivalAndMercatorAlignment() throws {
        // 1. GCJ-02 excludes Seoul & Hanoi while keeping Beijing & Mohe inside mainland bounds
        XCTAssertTrue(GeoCoordMath.isOutOfChina(lat: 37.5665, lng: 126.9780), "Seoul must not be shifted")
        XCTAssertTrue(GeoCoordMath.isOutOfChina(lat: 21.0285, lng: 105.8542), "Hanoi must not be shifted")
        XCTAssertFalse(GeoCoordMath.isOutOfChina(lat: 39.9042, lng: 116.4074), "Beijing must use GCJ-02")
        XCTAssertFalse(GeoCoordMath.isOutOfChina(lat: 53.4500, lng: 122.3600), "Mohe must use GCJ-02")

        // 2. Query encoding encodes literal '+' as %2B and error messages never leak raw text / HTTP
        let queryURL = try XCTUnwrap(AmapWebServiceClient.buildQueryURL(path: "/v5/place/text", params: [("keywords", "A+B")]))
        XCTAssertTrue(queryURL.absoluteString.contains("keywords=A%2BB"))
        let secretEchoJSON = #"{"status":"0","info":"ECHO_SECRET_KEY_123456","infocode":"99999"}"#.data(using: .utf8)!
        XCTAssertThrowsError(try AmapWebServiceClient.parseInputTipsResponse(secretEchoJSON)) { err in
            XCTAssertFalse(err.localizedDescription.contains("ECHO_SECRET_KEY"))
            XCTAssertFalse(err.localizedDescription.contains("HTTP"))
        }

        // 3. Non-finite duration string ("Infinity") must be filtered safely (no crash)
        let infDurJSON = """
        {"status":"1","info":"OK","infocode":"10000","route":{
          "origin":"116.481028,39.989643","destination":"116.481028,39.991643",
          "paths":[{"distance":"222","duration":"Infinity","steps":[
            {"instruction":"直行","road_name":"测试路","step_distance":[],
             "cost":{"duration":"Infinity"},"navi":{"action":"直行"},
             "polyline":"116.481028,39.989643;116.481028,39.991643"}
          ]}]
        }}
        """.data(using: .utf8)!
        let infRoute = try AmapWebServiceClient.parseDirectionV5Response(
            infDurJSON, mode: .electrobike,
            fallbackOrigin: NavigationGeoPoint(latitude: 39.989643, longitude: 116.481028),
            fallbackDestination: NavigationGeoPoint(latitude: 39.991643, longitude: 116.481028),
            destinationName: "终点"
        )
        XCTAssertTrue(infRoute.totalDurationSeconds.isFinite)
        XCTAssertGreaterThan(infRoute.steps[0].distanceMeters, 200.0)

        // 4. Out-and-back U-turn route: holds 掉头 3 m before junction and progresses monotonically on return leg
        let a = NavigationGeoPoint(latitude: 35.0000, longitude: 139.0000)
        let b = NavigationGeoPoint(latitude: 35.0020, longitude: 139.0000) // 222 m North
        let uTurnRoute = NavigationRoute(
            travelMode: .electrobike, origin: a, destination: a, destinationName: "折返终点",
            totalDistanceMeters: 444.0, totalDurationSeconds: 90.0,
            steps: [
                NavigationRouteStep(instruction: "向北222米掉头", roadName: "中轴路", orientation: "北", distanceMeters: 222.0, durationSeconds: 45.0, maneuver: .uTurn, rawAction: "掉头", polyline: [a, b]),
                NavigationRouteStep(instruction: "向南222米到达", roadName: "中轴路", orientation: "南", distanceMeters: 222.0, durationSeconds: 45.0, maneuver: .arrive, rawAction: "到达目的地", polyline: [b, a])
            ]
        )
        let uEngine = CyclingNavigationEngine()
        uEngine.startRoute(uTurnRoute, at: 10.0)

        // Start point (origin == destination!) must NEVER immediately fire ARRIVED
        let atStart = uEngine.update(wgs84Point: a, gpsAccuracyMeters: 5.0, headingDegrees: 0.0, speedKmh: 15.0, uptime: 11.0, fixUptime: 11.0)
        XCTAssertEqual(atStart.hudState.status, .navigating)
        XCTAssertEqual(atStart.hudState.maneuver, .uTurn)

        // 3 m before U-turn (still northbound): must STILL show 掉头 (not premature 到达)
        let nearTurn = NavigationGeoPoint(latitude: 35.001973, longitude: 139.0000)
        let beforeTurn = uEngine.update(wgs84Point: nearTurn, gpsAccuracyMeters: 4.0, headingDegrees: 0.0, speedKmh: 16.0, uptime: 20.0, fixUptime: 20.0)
        XCTAssertEqual(beforeTurn.hudState.maneuver, .uTurn)

        // After U-turn heading South (180 deg) halfway back: progress must advance past 0.5 and stay monotonic
        let ret1 = uEngine.update(wgs84Point: NavigationGeoPoint(latitude: 35.0015, longitude: 139.0000), gpsAccuracyMeters: 4.0, headingDegrees: 180.0, speedKmh: 18.0, uptime: 26.0, fixUptime: 26.0)
        let ret2 = uEngine.update(wgs84Point: NavigationGeoPoint(latitude: 35.0008, longitude: 139.0000), gpsAccuracyMeters: 4.0, headingDegrees: 180.0, speedKmh: 18.0, uptime: 32.0, fixUptime: 32.0)
        XCTAssertGreaterThan(ret1.hudState.routeProgress, 0.55)
        XCTAssertGreaterThan(ret2.hudState.routeProgress, ret1.hudState.routeProgress)

        // 5. Stale GPS fix (fixUptime unchanged for 5s while off-route) must NOT trigger reroute
        let offPt = NavigationGeoPoint(latitude: 35.0010, longitude: 139.0015)
        let stale1 = uEngine.update(wgs84Point: offPt, gpsAccuracyMeters: 5.0, headingDegrees: 90.0, speedKmh: 15.0, uptime: 40.0, fixUptime: 40.0)
        XCTAssertFalse(stale1.shouldRequestReroute)
        let stale2 = uEngine.update(wgs84Point: offPt, gpsAccuracyMeters: 5.0, headingDegrees: 90.0, speedKmh: 15.0, uptime: 46.0, fixUptime: 40.0)
        XCTAssertFalse(stale2.shouldRequestReroute)

        // 6. Road-endpoint arrival fires cleanly even if destination pin is 46 m off-road
        let offRoadDest = NavigationGeoPoint(latitude: 35.0020, longitude: 139.00051) // ~46 m East of b
        let offRoadRoute = NavigationRoute(
            travelMode: .electrobike, origin: a, destination: offRoadDest, destinationName: "园区内部",
            totalDistanceMeters: 222.0, totalDurationSeconds: 45.0,
            steps: [NavigationRouteStep(instruction: "直行", roadName: "园区路", orientation: "北", distanceMeters: 222.0, durationSeconds: 45.0, maneuver: .arrive, rawAction: "到达", polyline: [a, b])]
        )
        let endEngine = CyclingNavigationEngine()
        endEngine.startRoute(offRoadRoute, at: 10.0)
        _ = endEngine.update(wgs84Point: NavigationGeoPoint(latitude: 35.0012, longitude: 139.0000), gpsAccuracyMeters: 4.0, headingDegrees: 0.0, speedKmh: 20.0, uptime: 15.0, fixUptime: 15.0)
        let atRoadEnd = endEngine.update(wgs84Point: b, gpsAccuracyMeters: 4.0, headingDegrees: 0.0, speedKmh: 6.0, uptime: 22.0, fixUptime: 22.0)
        XCTAssertEqual(atRoadEnd.hudState.status, .arrived)

        // 7. Standstill compass jitter (0 -> 180 deg at 0 km/h) must NOT rotate free-ride camera
        let idleEngine = CyclingNavigationEngine()
        let h1 = idleEngine.update(wgs84Point: a, gpsAccuracyMeters: 5.0, headingDegrees: 10.0, speedKmh: 0.0, uptime: 10.0, fixUptime: 10.0)
        let h2 = idleEngine.update(wgs84Point: a, gpsAccuracyMeters: 5.0, headingDegrees: 185.0, speedKmh: 0.0, uptime: 12.0, fixUptime: 12.0)
        XCTAssertEqual(h1.hudState.mapHeadingDeg, h2.hudState.mapHeadingDeg, accuracy: 0.1)

        // 8. Unified Mercator alignment at high latitude (53.45 N) & off-route split stays glued to road
        let hiStart = NavigationGeoPoint(latitude: 53.4500, longitude: 139.0000)
        let hiEnd = NavigationGeoPoint(latitude: 53.45225, longitude: 139.0000) // ~250 m North
        let hiRoute = NavigationRoute(
            travelMode: .electrobike, origin: hiStart, destination: hiEnd, destinationName: "北极点",
            totalDistanceMeters: 250.0, totalDurationSeconds: 45.0,
            steps: [NavigationRouteStep(instruction: "直行", roadName: "北纬路", orientation: "北", distanceMeters: 250.0, durationSeconds: 45.0, maneuver: .straight, rawAction: "直行", polyline: [hiStart, hiEnd])]
        )
        let hiEngine = CyclingNavigationEngine()
        hiEngine.startRoute(hiRoute, at: 10.0)
        let cell = GeoCoordMath.quantizedTileCell(for: hiStart, zoom: 16, gridStepPx: 128.0)
        let align = NavigationTileAlignment(zoom: 16, centerWorldPx: cell.centerWorldPx, token: 1)
        let hiOut = hiEngine.update(wgs84Point: hiStart, gpsAccuracyMeters: 4.0, headingDegrees: 0.0, speedKmh: 45.0, uptime: 12.0, tileAlignment: align, fixUptime: 12.0)
        let expectedEndY = (GeoCoordMath.latLngToWorldPx(hiEnd, zoom: 16).y - GeoCoordMath.latLngToWorldPx(hiStart, zoom: 16).y) * hiOut.hudState.mapBackdropScale
        XCTAssertEqual(hiOut.hudState.destY, expectedEndY, accuracy: 0.05)

        // Off-route 27 m East: upcoming route first vertex must be ~27 m West (NOT (0,0) on the rider!)
        let off27m = NavigationGeoPoint(latitude: 53.4505, longitude: 139.00041)
        let offOut = hiEngine.update(wgs84Point: off27m, gpsAccuracyMeters: 4.0, headingDegrees: 0.0, speedKmh: 20.0, uptime: 14.0, tileAlignment: align, fixUptime: 14.0)
        let firstUpcoming = try XCTUnwrap(offOut.hudState.upcomingPoints.first)
        XCTAssertLessThan(firstUpcoming.x, -10.0, "Off-route polyline must split on the projected road, not at raw rider (0,0)")
    }

    func testNavigationLaneAccuracyHeadingGuardAndBorderBounds() throws {
        // 1. Border cities inside mainland China MUST still receive GCJ-02 offset (while excluding Seoul/Hanoi/Taipei)
        XCTAssertFalse(GeoCoordMath.isOutOfChina(lat: 22.01, lng: 100.79), "Xishuangbanna / Jinghong must use GCJ-02")
        XCTAssertFalse(GeoCoordMath.isOutOfChina(lat: 21.48, lng: 101.56), "Mengla must use GCJ-02")
        XCTAssertFalse(GeoCoordMath.isOutOfChina(lat: 21.54, lng: 107.97), "Dongxing must use GCJ-02")
        XCTAssertFalse(GeoCoordMath.isOutOfChina(lat: 39.95, lng: 124.35), "Dandong must use GCJ-02")
        XCTAssertTrue(GeoCoordMath.isOutOfChina(lat: 37.5665, lng: 126.9780), "Seoul must stay WGS-84")
        XCTAssertTrue(GeoCoordMath.isOutOfChina(lat: 21.0285, lng: 105.8542), "Hanoi must stay WGS-84")
        XCTAssertTrue(GeoCoordMath.isOutOfChina(lat: 25.0330, lng: 121.5654), "Taipei must stay WGS-84")

        // 2. Lane-faithful positioning on a wide road (route runs North along right carriageway; rider is 14 m West on left side)
        // Use coordinates outside China so WGS-84 == GCJ-02 for exact geometric assertions.
        let rStart = NavigationGeoPoint(latitude: 35.0000, longitude: 139.0000)
        let rEnd = NavigationGeoPoint(latitude: 35.0040, longitude: 139.0000)
        let northRoute = NavigationRoute(
            travelMode: .electrobike, origin: rStart, destination: rEnd, destinationName: "北向主干道",
            totalDistanceMeters: 444.0, totalDurationSeconds: 80.0,
            steps: [NavigationRouteStep(instruction: "向北直行", roadName: "主干道", orientation: "北", distanceMeters: 444.0, durationSeconds: 80.0, maneuver: .straight, rawAction: "直行", polyline: [rStart, rEnd])]
        )
        let engine = CyclingNavigationEngine()
        engine.startRoute(northRoute, at: 10.0)

        let metersPerDegLng = 111_319.49 * cos(35.0010 * .pi / 180.0)
        let leftSide14m = NavigationGeoPoint(latitude: 35.0010, longitude: 139.0000 - 14.0 / metersPerDegLng)

        // 2a. Stationary on the left side of the road: must NOT teleport rider across road onto right-side route centerline
        let parkedLeft = engine.update(
            wgs84Point: leftSide14m,
            gpsAccuracyMeters: 4.0,
            headingDegrees: 0.0,
            speedKmh: 0.0,
            uptime: 11.0,
            fixUptime: 11.0,
            hasValidCourse: false
        )
        let parkedFirst = try XCTUnwrap(parkedLeft.hudState.upcomingPoints.first)
        XCTAssertGreaterThan(parkedFirst.x, 5.0, "Stationary rider on left side of road must see right-side route to their right (+X), not snapped onto route")
        XCTAssertFalse(parkedLeft.shouldRequestReroute)

        // 2b. Moving North at 25 km/h on the left side (14 m >= 7.5 m): must preserve true left-side lane position
        let movingLeft = engine.update(
            wgs84Point: leftSide14m,
            gpsAccuracyMeters: 4.0,
            headingDegrees: 0.0,
            speedKmh: 25.0,
            uptime: 12.0,
            fixUptime: 12.0,
            hasValidCourse: true
        )
        let movingLeftFirst = try XCTUnwrap(movingLeft.hudState.upcomingPoints.first)
        XCTAssertGreaterThan(movingLeftFirst.x, 5.0, "Rider moving on left side of wide road must NOT be hard-snapped onto right carriageway")
        XCTAssertLessThan(movingLeft.hudState.offRouteMeters, 20.0)

        // 2c. Moving North right inside the planned lane (2.5 m <= 3.5 m): gentle soft snap absorbs minor single-lane GPS jitter
        let sameLane2_5m = NavigationGeoPoint(latitude: 35.0015, longitude: 139.0000 - 2.5 / metersPerDegLng)
        var lastInLane = movingLeft
        for step in 0..<8 {
            let t = 13.0 + Double(step) * 0.5
            lastInLane = engine.update(
                wgs84Point: sameLane2_5m,
                gpsAccuracyMeters: 4.0,
                headingDegrees: 0.0,
                speedKmh: 25.0,
                uptime: t,
                fixUptime: t,
                hasValidCourse: true
            )
        }
        let inLaneFirst = try XCTUnwrap(lastInLane.hudState.upcomingPoints.first)
        XCTAssertEqual(inLaneFirst.x, 0.0, accuracy: 0.5, "Minor single-lane GPS jitter (<= 3.5 m) while moving along route should smoothly center on lane")

        // 2d. North-Up mode while moving Southbound: map stays at 0° North, riderHeadingDeg stays ~180° South,
        // road snapping STILL works (must use true riderHeading, NOT cameraHeading=0°), and idle cruise honors northUp too!
        let southNorthUpRoute = NavigationRoute(
            travelMode: .electrobike, origin: rEnd, destination: rStart, destinationName: "北向朝上南行测试",
            totalDistanceMeters: 444.0, totalDurationSeconds: 80.0,
            steps: [NavigationRouteStep(instruction: "向南直行", roadName: "主干道", orientation: "南", distanceMeters: 444.0, durationSeconds: 80.0, maneuver: .straight, rawAction: "直行", polyline: [rEnd, rStart])]
        )
        let northUpEngine = CyclingNavigationEngine()
        northUpEngine.setNorthUp(true)
        // Cruise / idle mode honors northUp
        let idleNorthUp = northUpEngine.update(
            wgs84Point: rEnd,
            gpsAccuracyMeters: 4.0,
            headingDegrees: 135.0,
            speedKmh: 20.0,
            uptime: 1.0,
            fixUptime: 1.0,
            hasValidCourse: true
        )
        XCTAssertTrue(idleNorthUp.hudState.isNorthUp)
        XCTAssertEqual(idleNorthUp.hudState.mapHeadingDeg, 0.0, accuracy: 0.001)
        XCTAssertEqual(idleNorthUp.hudState.riderHeadingDeg, 135.0, accuracy: 1.0)

        northUpEngine.startRoute(southNorthUpRoute, at: 10.0, isReroute: false)
        let southLane2m = NavigationGeoPoint(latitude: 35.0025, longitude: 139.0000 - 2.0 / metersPerDegLng)
        var lastSouthNorthUp = idleNorthUp
        for step in 0..<8 {
            let t = 11.0 + Double(step) * 0.5
            lastSouthNorthUp = northUpEngine.update(
                wgs84Point: southLane2m,
                gpsAccuracyMeters: 4.0,
                headingDegrees: 180.0,
                speedKmh: 25.0,
                uptime: t,
                fixUptime: t,
                hasValidCourse: true
            )
        }
        XCTAssertTrue(lastSouthNorthUp.hudState.isNorthUp)
        XCTAssertEqual(lastSouthNorthUp.hudState.mapHeadingDeg, 0.0, accuracy: 0.001)
        XCTAssertEqual(lastSouthNorthUp.hudState.riderHeadingDeg, 180.0, accuracy: 1.5)
        let southFirst = try XCTUnwrap(lastSouthNorthUp.hudState.upcomingPoints.first)
        XCTAssertEqual(southFirst.x, 0.0, accuracy: 0.6, "Southbound soft road snapping must stay active in North-Up mode")
        // Verify PureMap & NavHud render cleanly with rotated North-Up rider arrow
        let nuRenderer = DashboardRenderer()
        let nuSnap = TelemetrySnapshot(
            speedKmh: 25.0,
            headingDegrees: 180.0,
            telemetrySource: .gpsIMU,
            navigation: lastSouthNorthUp.hudState
        )
        XCTAssertNotNil(nuRenderer.renderPixelBuffer(snapshot: nuSnap, theme: .pureMap))
        XCTAssertNotNil(nuRenderer.renderPixelBuffer(snapshot: nuSnap, theme: .navHud))

        // 3. BLE wheel speed without valid GNSS course (`hasValidCourse == false`) must NOT latch default 0° North on a Southbound route
        let southRoute = NavigationRoute(
            travelMode: .electrobike, origin: rEnd, destination: rStart, destinationName: "南向主干道",
            totalDistanceMeters: 444.0, totalDurationSeconds: 80.0,
            steps: [NavigationRouteStep(instruction: "向南直行", roadName: "主干道", orientation: "南", distanceMeters: 444.0, durationSeconds: 80.0, maneuver: .straight, rawAction: "直行", polyline: [rEnd, rStart])]
        )
        engine.startRoute(southRoute, at: 30.0, isReroute: false)
        // Fresh route start must also clear previous trip's Northbound (0°) heading and follow the Southbound (180°) route!
        let bleOnlySouth = engine.update(
            wgs84Point: NavigationGeoPoint(latitude: 35.0030, longitude: 139.0000),
            gpsAccuracyMeters: 5.0,
            headingDegrees: 0.0, // fallback 0° North (Android default / pocket compass)
            speedKmh: 18.0,      // BLE wheel speed > 3 km/h
            uptime: 31.0,
            fixUptime: 31.0,
            hasValidCourse: false
        )
        XCTAssertEqual(bleOnlySouth.hudState.mapHeadingDeg, 180.0, accuracy: 2.0, "Fallback heading with hasValidCourse=false must never flip a Southbound route to North-up")

        // Once valid GNSS course arrives (180°), engine immediately snaps to it without slow 180° spin
        let gnssLockedSouth = engine.update(
            wgs84Point: NavigationGeoPoint(latitude: 35.0025, longitude: 139.0000),
            gpsAccuracyMeters: 5.0,
            headingDegrees: 182.0,
            speedKmh: 18.0,
            uptime: 32.0,
            fixUptime: 32.0,
            hasValidCourse: true
        )
        XCTAssertEqual(gnssLockedSouth.hudState.mapHeadingDeg, 182.0, accuracy: 0.5)
    }

    func testAmapLongDistanceFallbackAndMotorcycleRouting() async throws {
        // 1. Corrected Amap infocode messages (20800 = OUT_OF_SERVICE, 20803 = OVER_DIRECTION_RANGE, 30001 = engine timeout)
        XCTAssertTrue(AmapWebServiceClient.friendlyErrorMessage(infocode: "20800").contains("中国大陆"))
        XCTAssertTrue(AmapWebServiceClient.friendlyErrorMessage(infocode: "20803").contains("距离过远"))
        XCTAssertFalse(AmapWebServiceClient.friendlyErrorMessage(infocode: "20803").contains("过近"))
        XCTAssertTrue(AmapWebServiceClient.friendlyErrorMessage(infocode: "30001").contains("超时"))

        // 2. Motorcycle mode metadata & v5 direction request builder (avoid highway = 35, allow highway = 32)
        XCTAssertEqual(NavigationTravelMode.motorcycle.rawValue, "motorcycle")
        XCTAssertEqual(NavigationTravelMode.motorcycle.shortLabel, "摩托车")
        XCTAssertEqual(NavigationTravelMode.motorcycle.displayName, "摩托车导航")

        let bj = NavigationGeoPoint(latitude: 39.9042, longitude: 116.4074)
        let tj = NavigationGeoPoint(latitude: 39.1256, longitude: 117.1909) // ~110 km SE
        let nearBj = NavigationGeoPoint(latitude: 39.9300, longitude: 116.4074) // ~2.9 km N

        let motoNoHwy = AmapWebServiceClient.buildDirectionRequest(
            key: "testkey1234567890", originGcj02: bj, destinationGcj02: tj, mode: .motorcycle, avoidHighwayForMotorcycle: true
        )
        XCTAssertEqual(motoNoHwy.path, "/v5/direction/driving")
        XCTAssertTrue(motoNoHwy.params.contains(where: { $0.0 == "strategy" && $0.1 == "35" }))
        XCTAssertTrue(motoNoHwy.params.contains(where: { $0.0 == "show_fields" && $0.1 == "cost,navi,polyline" }))

        let motoAllowHwy = AmapWebServiceClient.buildDirectionRequest(
            key: "testkey1234567890", originGcj02: bj, destinationGcj02: tj, mode: .motorcycle, avoidHighwayForMotorcycle: false
        )
        XCTAssertEqual(motoAllowHwy.path, "/v5/direction/driving")
        XCTAssertTrue(motoAllowHwy.params.contains(where: { $0.0 == "strategy" && $0.1 == "32" }))

        // 3. Driving v5 parser handles nested path.cost.duration, step.cost.navi, and instruction fallback when assistant_action is non-turn text
        let drivingJSON = """
        {"status":"1","info":"OK","infocode":"10000","route":{
          "origin":"116.407400,39.904200","destination":"117.190900,39.125600",
          "paths":[{"distance":"125000","cost":{"duration":"9600"},"steps":[
            {"instruction":"沿京津公路向东南行驶50000米右转进入主路","orientation":"东南","road_name":"京津公路","step_distance":"50000",
             "cost":{"duration":"3800","navi":{"action":"","assistant_action":"进入主路"}},
             "polyline":"116.407400,39.904200;116.800000,39.500000"},
            {"instruction":"沿津京线行驶75000米左转到达天津站","orientation":"东南","road_name":"津京线","step_distance":"75000",
             "cost":{"duration":"5800"},"navi":{"action":"2","assistant_action":""},
             "polyline":"116.800000,39.500000;117.190900,39.125600"}
          ]}]
        }}
        """.data(using: .utf8)!
        let parsedMoto = try AmapWebServiceClient.parseDirectionV5Response(
            drivingJSON,
            mode: .motorcycle,
            fallbackOrigin: bj,
            fallbackDestination: tj,
            destinationName: "天津站"
        )
        XCTAssertEqual(parsedMoto.travelMode, .motorcycle)
        XCTAssertEqual(parsedMoto.totalDistanceMeters, 125_000.0, accuracy: 0.1)
        XCTAssertEqual(parsedMoto.totalDurationSeconds, 9_600.0, accuracy: 0.1)
        XCTAssertEqual(parsedMoto.steps.count, 2)
        XCTAssertEqual(parsedMoto.steps[0].maneuver, .right)
        XCTAssertEqual(parsedMoto.steps[1].maneuver, .arrive)
        XCTAssertFalse(parsedMoto.usedLongDistanceFallback)

        // 4. End-to-end long-distance fallback: electrobike 20803 -> transparent retry via /v5/direction/driving?strategy=35
        final class URLRecorder: @unchecked Sendable {
            private let lock = NSLock()
            var urls: [URL] = []
            func append(_ u: URL) { lock.withLock { urls.append(u) } }
            func snapshot() -> [URL] { lock.withLock { urls } }
        }
        let recorder = URLRecorder()
        let overRangeJSON = #"{"status":"0","info":"OVER_DIRECTION_RANGE","infocode":"20803"}"#.data(using: .utf8)!
        let fallbackClient = AmapWebServiceClient(customDataLoader: { url in
            recorder.append(url)
            if url.path == "/v5/direction/electrobike" {
                return overRangeJSON
            }
            return drivingJSON
        })
        let fallbackRoute = try await fallbackClient.planCyclingRoute(
            key: "testkey1234567890",
            originGcj02: bj,
            destinationGcj02: tj,
            destinationName: "天津站",
            mode: .electrobike
        )
        XCTAssertTrue(fallbackRoute.usedLongDistanceFallback)
        XCTAssertEqual(fallbackRoute.travelMode, .electrobike)
        XCTAssertEqual(fallbackRoute.totalDistanceMeters, 125_000.0, accuracy: 0.1)
        let calledPaths = recorder.snapshot().map(\.path)
        XCTAssertEqual(calledPaths, ["/v5/direction/electrobike", "/v5/direction/driving"])
        XCTAssertTrue(recorder.snapshot()[1].absoluteString.contains("strategy=35"))

        // 5. Short-distance 20802 / 20801 or disabled fallback must NOT silently switch endpoints
        let routeFailJSON = #"{"status":"0","info":"ROUTE_FAIL","infocode":"20802"}"#.data(using: .utf8)!
        let strictClient = AmapWebServiceClient(customDataLoader: { url in
            if url.path == "/v5/direction/electrobike" { return routeFailJSON }
            return drivingJSON
        })
        do {
            _ = try await strictClient.planCyclingRoute(
                key: "testkey1234567890",
                originGcj02: bj,
                destinationGcj02: nearBj,
                destinationName: "近处测试",
                mode: .electrobike
            )
            XCTFail("Short-distance 20802 should throw instead of falling back")
        } catch let err as AmapNavigationError {
            XCTAssertEqual(err.diagnosticCategory, "infocode_20802")
        }

        // Long-distance (>30 km) 20802 DOES fall back cleanly
        let long20802Route = try await strictClient.planCyclingRoute(
            key: "testkey1234567890",
            originGcj02: bj,
            destinationGcj02: tj,
            destinationName: "天津站",
            mode: .electrobike
        )
        XCTAssertTrue(long20802Route.usedLongDistanceFallback)

        // Direct motorcycle mode hits /v5/direction/driving once without fallback
        let motoRecorder = URLRecorder()
        let motoClient = AmapWebServiceClient(customDataLoader: { url in
            motoRecorder.append(url)
            return drivingJSON
        })
        let directMoto = try await motoClient.planCyclingRoute(
            key: "testkey1234567890",
            originGcj02: bj,
            destinationGcj02: tj,
            destinationName: "天津站",
            mode: .motorcycle,
            avoidHighwayForMotorcycle: false
        )
        XCTAssertFalse(directMoto.usedLongDistanceFallback)
        XCTAssertEqual(directMoto.travelMode, .motorcycle)
        XCTAssertEqual(motoRecorder.snapshot().count, 1)
        XCTAssertEqual(motoRecorder.snapshot()[0].path, "/v5/direction/driving")
        XCTAssertTrue(motoRecorder.snapshot()[0].absoluteString.contains("strategy=32"))

        // 6. Legacy NavigationRoute JSON missing usedLongDistanceFallback decodes cleanly to false
        var routeDict = try XCTUnwrap(
            JSONSerialization.jsonObject(with: JSONEncoder().encode(parsedMoto)) as? [String: Any]
        )
        routeDict.removeValue(forKey: "usedLongDistanceFallback")
        let legacyDecoded = try JSONDecoder().decode(NavigationRoute.self, from: JSONSerialization.data(withJSONObject: routeDict))
        XCTAssertFalse(legacyDecoded.usedLongDistanceFallback)

        // 7. CyclingNavigationEngine handles a 200 km / 2,000-vertex motorcycle route cleanly (recovery + wider off-route threshold + high-speed zoom)
        var longPts: [NavigationGeoPoint] = []
        longPts.reserveCapacity(2001)
        for i in 0...2000 {
            longPts.append(NavigationGeoPoint(latitude: 35.0 + Double(i) * 0.0009, longitude: 139.0))
        }
        let longRoute = NavigationRoute(
            travelMode: .motorcycle,
            origin: longPts.first!,
            destination: longPts.last!,
            destinationName: "长途摩旅终点",
            totalDistanceMeters: 200_000.0,
            totalDurationSeconds: 10_000.0,
            steps: [
                NavigationRouteStep(
                    instruction: "沿国道向北行驶200公里到达终点",
                    roadName: "G108国道",
                    orientation: "北",
                    distanceMeters: 200_000.0,
                    durationSeconds: 10_000.0,
                    maneuver: .arrive,
                    rawAction: "到达目的地",
                    polyline: longPts
                )
            ]
        )
        let motoEngine = CyclingNavigationEngine()
        motoEngine.startRoute(longRoute, at: 10.0)
        // Jump to midpoint (~100 km North) -> AABB-pruned full-route recovery snaps immediately
        let midPt = longPts[1000]
        let midOut = motoEngine.update(wgs84Point: midPt, gpsAccuracyMeters: 5.0, headingDegrees: 0.0, speedKmh: 90.0, uptime: 12.0, fixUptime: 12.0)
        XCTAssertEqual(midOut.hudState.status, .navigating)
        XCTAssertEqual(midOut.hudState.travelMode, .motorcycle)
        XCTAssertEqual(midOut.hudState.routeProgress, 0.5, accuracy: 0.02)
        XCTAssertGreaterThan(midOut.hudState.mapScaleMetersPerPx, 2.3)

        // 50 m East of road stays on-route for motorcycle (effective threshold = 45 * 1.25 = 56.25 m)
        let slightlyWide = NavigationGeoPoint(latitude: midPt.latitude, longitude: midPt.longitude + 0.00055) // ~50 m
        let wideOut = motoEngine.update(wgs84Point: slightlyWide, gpsAccuracyMeters: 5.0, headingDegrees: 0.0, speedKmh: 85.0, uptime: 14.0, fixUptime: 14.0)
        XCTAssertFalse(wideOut.shouldRequestReroute)
        XCTAssertEqual(wideOut.hudState.status, .navigating)

        // 150 m East sustained 4.5s triggers reroute once (and repeated frames at same coord reuse cache)
        let farOff = NavigationGeoPoint(latitude: midPt.latitude, longitude: midPt.longitude + 0.00165)
        let offA = motoEngine.update(wgs84Point: farOff, gpsAccuracyMeters: 5.0, headingDegrees: 90.0, speedKmh: 60.0, uptime: 20.0, fixUptime: 20.0)
        XCTAssertFalse(offA.shouldRequestReroute)
        let offB = motoEngine.update(wgs84Point: farOff, gpsAccuracyMeters: 5.0, headingDegrees: 90.0, speedKmh: 60.0, uptime: 22.0, fixUptime: 22.0)
        XCTAssertFalse(offB.shouldRequestReroute)
        let offC = motoEngine.update(wgs84Point: farOff, gpsAccuracyMeters: 5.0, headingDegrees: 90.0, speedKmh: 60.0, uptime: 24.5, fixUptime: 24.5)
        XCTAssertTrue(offC.shouldRequestReroute)
        XCTAssertEqual(offC.hudState.status, .rerouting)
    }

    func testAmapMultiRouteSelectionParsingFallbackAndLabels() async throws {
        let bj = NavigationGeoPoint(latitude: 39.989643, longitude: 116.481028)
        let dest = NavigationGeoPoint(latitude: 39.937492, longitude: 116.455294)

        // 1. buildDirectionRequest includes alternative_route=3 only when > 1
        let ebikeMulti = AmapWebServiceClient.buildDirectionRequest(
            key: "testkey1234567890", originGcj02: bj, destinationGcj02: dest, mode: .electrobike, alternativeRouteCount: 3
        )
        XCTAssertTrue(ebikeMulti.params.contains(where: { $0.0 == "alternative_route" && $0.1 == "3" }))
        let ebikeSingle = AmapWebServiceClient.buildDirectionRequest(
            key: "testkey1234567890", originGcj02: bj, destinationGcj02: dest, mode: .electrobike, alternativeRouteCount: 1
        )
        XCTAssertFalse(ebikeSingle.params.contains(where: { $0.0 == "alternative_route" }))
        let motoMulti = AmapWebServiceClient.buildDirectionRequest(
            key: "testkey1234567890", originGcj02: bj, destinationGcj02: dest, mode: .motorcycle, avoidHighwayForMotorcycle: true, alternativeRouteCount: 3
        )
        XCTAssertEqual(motoMulti.path, "/v5/direction/driving")
        XCTAssertTrue(motoMulti.params.contains(where: { $0.0 == "strategy" && $0.1 == "35" }))
        XCTAssertTrue(motoMulti.params.contains(where: { $0.0 == "alternative_route" && $0.1 == "3" }))

        // 2. parseDirectionV5Routes returns up to 3 distinct routes, deduplicating exact duplicates & filtering numeric strategy codes
        let multiJSON = """
        {"status":"1","info":"OK","infocode":"10000","count":"4","route":{
          "origin":"116.481028,39.989643","destination":"116.455294,39.937492",
          "paths":[
            {"distance":"7800","strategy":"0","cost":{"duration":"1320","traffic_lights":"14","tolls":"0"},"steps":[
              {"instruction":"沿望京街行驶","road_name":"望京街","step_distance":"2600","cost":{"duration":"440"},"navi":{"action":"直行"},"polyline":"116.481028,39.989643;116.475000,39.970000"},
              {"instruction":"沿无名道路行驶","road_name":"无名道路","step_distance":"1200","cost":{"duration":"200"},"navi":{"action":"左转"},"polyline":"116.475000,39.970000;116.468000,39.955000"},
              {"instruction":"沿三里屯路行驶","road_name":"三里屯路","step_distance":"4000","cost":{"duration":"680"},"navi":{"action":"到达目的地"},"polyline":"116.468000,39.955000;116.455294,39.937492"}
            ]},
            {"distance":"7800","strategy":"0","cost":{"duration":"1320","traffic_lights":"14","tolls":"0"},"steps":[
              {"instruction":"沿望京街行驶","road_name":"望京街","step_distance":"2600","cost":{"duration":"440"},"navi":{"action":"直行"},"polyline":"116.481028,39.989643;116.475000,39.970000"},
              {"instruction":"沿无名道路行驶","road_name":"无名道路","step_distance":"1200","cost":{"duration":"200"},"navi":{"action":"左转"},"polyline":"116.475000,39.970000;116.468000,39.955000"},
              {"instruction":"沿三里屯路行驶","road_name":"三里屯路","step_distance":"4000","cost":{"duration":"680"},"navi":{"action":"到达目的地"},"polyline":"116.468000,39.955000;116.455294,39.937492"}
            ]},
            {"distance":"7100","strategy":"","cost":{"duration":"1440","traffic_lights":"16","tolls":"0"},"steps":[
              {"instruction":"沿酒仙桥路行驶","road_name":"酒仙桥路","step_distance":"7100","cost":{"duration":"1440"},"navi":{"action":"到达目的地"},"polyline":"116.481028,39.989643;116.485000,39.960000;116.455294,39.937492"}
            ]},
            {"distance":"8300","strategy":"","cost":{"duration":"1380","traffic_lights":"8","tolls":"12"},"steps":[
              {"instruction":"沿东四环辅路行驶","road_name":"东四环辅路","step_distance":"8300","cost":{"duration":"1380"},"navi":{"action":"到达目的地"},"polyline":"116.481028,39.989643;116.492000,39.960000;116.455294,39.937492"}
            ]},
            {"distance":"9500","strategy":"备选四","cost":{"duration":"1700","traffic_lights":"20"},"steps":[
              {"instruction":"沿东五环行驶","road_name":"东五环","step_distance":"9500","cost":{"duration":"1700"},"navi":{"action":"到达目的地"},"polyline":"116.481028,39.989643;116.510000,39.960000;116.455294,39.937492"}
            ]}
          ]
        }}
        """.data(using: .utf8)!

        let parsed = try AmapWebServiceClient.parseDirectionV5Routes(
            multiJSON, mode: .electrobike, fallbackOrigin: bj, fallbackDestination: dest, destinationName: "三里屯", maxRoutes: 3
        )
        XCTAssertEqual(parsed.count, 3)
        XCTAssertEqual(parsed[0].strategyLabel, "") // numeric "0" stripped
        XCTAssertEqual(parsed[0].viaRoads, ["望京街", "三里屯路"]) // "无名道路" excluded, traversal order preserved
        XCTAssertEqual(parsed[0].trafficLightsCount, 14)
        XCTAssertEqual(parsed[2].trafficLightsCount, 8)
        XCTAssertEqual(parsed[2].tollsYuan ?? -1, 12.0, accuracy: 0.01)

        // 3. Candidate labels differentiate recommended, shortest distance, fewest traffic lights
        let labels = NavigationRoute.assignCandidateLabels(for: parsed)
        XCTAssertEqual(labels, ["推荐路线", "距离最短", "红绿灯最少"])

        // 4. Overview downsampling caps vertex count while preserving endpoints
        let densePts = (0...400).map { i in NavigationGeoPoint(latitude: 39.9 + Double(i) * 0.0005, longitude: 116.4) }
        let denseRoute = NavigationRoute(
            travelMode: .motorcycle, origin: densePts.first!, destination: densePts.last!, destinationName: "终点",
            totalDistanceMeters: 22_000, totalDurationSeconds: 1800,
            steps: [NavigationRouteStep(instruction: "直行", roadName: "京密路", orientation: "北", distanceMeters: 22_000, durationSeconds: 1800, maneuver: .arrive, rawAction: "到达", polyline: densePts)]
        )
        let sampled = denseRoute.sampledOverviewPoints(maxPoints: 60)
        XCTAssertEqual(sampled.count, 60)
        XCTAssertEqual(sampled.first, densePts.first)
        XCTAssertEqual(sampled.last, densePts.last)

        // 5. Defensive retry on 20000 when alternative_route=3 is rejected + long-distance 20803 fallback returning 3 routes
        final class MultiURLRecorder: @unchecked Sendable {
            private let lock = NSLock()
            var urls: [URL] = []
            func append(_ u: URL) { lock.withLock { urls.append(u) } }
            func snapshot() -> [URL] { lock.withLock { urls } }
        }
        let rec20000 = MultiURLRecorder()
        let invalidParamJSON = #"{"status":"0","info":"INVALID_PARAMS","infocode":"20000"}"#.data(using: .utf8)!
        let retryClient = AmapWebServiceClient(customDataLoader: { url in
            rec20000.append(url)
            if url.absoluteString.contains("alternative_route=3") {
                return invalidParamJSON
            }
            return multiJSON
        })
        let recovered = try await retryClient.planRouteOptions(
            key: "testkey1234567890", originGcj02: bj, destinationGcj02: dest, destinationName: "三里屯", mode: .motorcycle, maxAlternatives: 3
        )
        XCTAssertEqual(recovered.count, 3)
        XCTAssertEqual(rec20000.snapshot().count, 2)
        XCTAssertTrue(rec20000.snapshot()[0].absoluteString.contains("alternative_route=3"))
        XCTAssertFalse(rec20000.snapshot()[1].absoluteString.contains("alternative_route"))

        let recFallback = MultiURLRecorder()
        let overRangeJSON = #"{"status":"0","info":"OVER_DIRECTION_RANGE","infocode":"20803"}"#.data(using: .utf8)!
        let fbClient = AmapWebServiceClient(customDataLoader: { url in
            recFallback.append(url)
            if url.path == "/v5/direction/electrobike" { return overRangeJSON }
            return multiJSON
        })
        let fbRoutes = try await fbClient.planRouteOptions(
            key: "testkey1234567890", originGcj02: bj, destinationGcj02: NavigationGeoPoint(latitude: 39.1256, longitude: 117.1909),
            destinationName: "天津站", mode: .electrobike, maxAlternatives: 3
        )
        XCTAssertEqual(fbRoutes.count, 3)
        XCTAssertTrue(fbRoutes.allSatisfy { $0.usedLongDistanceFallback && $0.travelMode == .electrobike })
        XCTAssertEqual(recFallback.snapshot().map(\.path), ["/v5/direction/electrobike", "/v5/direction/driving"])
        XCTAssertTrue(recFallback.snapshot()[1].absoluteString.contains("alternative_route=3"))
    }

    func testPowerDecodingModeStandardVsUnsignedTenthWattAndBackwardCompat() throws {
        // Default factory profile must remain .standard (signed Int16 * 1 W, zero change for stock users)
        XCTAssertEqual(NinebotVehicleProfile.defaultTwoWheeler.powerDecodingMode, .standard)
        XCTAssertEqual(NinebotVehicleProfile.scooterGT3.powerDecodingMode, .standard)

        // Standard mode: signed Int16 * 1 W preserves negative regen and positive discharge
        var stdTel = VehicleBLETelemetry()
        XCTAssertTrue(stdTel.applyDecodedPayload(Data([0xB0, 0x04]), for: .power, powerDecodingMode: .standard)) // +1200 W
        XCTAssertEqual(stdTel.powerWatts ?? -1, 1200.0, accuracy: 0.01)
        XCTAssertTrue(stdTel.applyDecodedPayload(Data([0xE4, 0xFD]), for: .power, powerDecodingMode: .standard)) // -540 W regen
        XCTAssertEqual(stdTel.powerWatts ?? 0, -540.0, accuracy: 0.01)
        XCTAssertEqual(stdTel.peakRegenWatts, -540.0, accuracy: 0.01)

        // Opt-in SPD mode: unsigned UInt16 * 0.1 W handles real field samples without Int16 wraparound
        var spdTel = VehicleBLETelemetry()
        // 28000 (0x6D60) -> 2800.0 W (instead of 28.0 kW)
        XCTAssertTrue(spdTel.applyDecodedPayload(Data([0x60, 0x6D]), for: .power, powerDecodingMode: .unsignedTenthWatt))
        XCTAssertEqual(spdTel.powerWatts ?? -1, 2800.0, accuracy: 0.01)
        // 39336 (0x99A8, signed -26200) -> 3933.6 W (instead of -26.2 kW)
        XCTAssertTrue(spdTel.applyDecodedPayload(Data([0xA8, 0x99]), for: .power, powerDecodingMode: .unsignedTenthWatt))
        XCTAssertEqual(spdTel.powerWatts ?? -1, 3933.6, accuracy: 0.01)
        // 49736 (0xC248, signed -15800) -> 4973.6 W (instead of -15.8 kW)
        XCTAssertTrue(spdTel.applyDecodedPayload(Data([0x48, 0xC2]), for: .power, powerDecodingMode: .unsignedTenthWatt))
        XCTAssertEqual(spdTel.powerWatts ?? -1, 4973.6, accuracy: 0.01)
        XCTAssertEqual(spdTel.peakPowerWatts, 4973.6, accuracy: 0.01)
        XCTAssertEqual(spdTel.peakRegenWatts, 0.0, accuracy: 0.01)

        // Codable backward compatibility: legacy saved profile JSON missing `powerDecodingMode` decodes to `.standard`
        var legacyDict = try XCTUnwrap(
            JSONSerialization.jsonObject(with: JSONEncoder().encode(NinebotVehicleProfile.defaultTwoWheeler)) as? [String: Any]
        )
        legacyDict.removeValue(forKey: "powerDecodingMode")
        let legacyData = try JSONSerialization.data(withJSONObject: legacyDict)
        let decodedLegacy = try JSONDecoder().decode(NinebotVehicleProfile.self, from: legacyData)
        XCTAssertEqual(decodedLegacy.powerDecodingMode, .standard)

        // Round-trip persistence of `.unsignedTenthWatt`
        var spdProfile = NinebotVehicleProfile.defaultTwoWheeler
        spdProfile.powerDecodingMode = .unsignedTenthWatt
        let roundTripped = try JSONDecoder().decode(NinebotVehicleProfile.self, from: JSONEncoder().encode(spdProfile))
        XCTAssertEqual(roundTripped.powerDecodingMode, .unsignedTenthWatt)

        // Switching powerDecodingMode live on client clears stale power/peaks and re-decodes cleanly
        let transport = MockBLETransport()
        let vehicle = try MockNinebotV2VehicleResponder(sn: Self.vecSN, bleKeyHex: Self.vecBLEKeyHex16)
        vehicle.setRegister(board: 0x01, register: 0x26, uint16LE: 320)    // 32.0 km/h
        vehicle.setRegister(board: 0x01, register: 0xBD, uint16LE: 39336)  // signed -26200 vs unsigned 3933.6 W
        vehicle.attach(to: transport)

        let timing = NinebotBLETelemetryClient.TimingConfig(
            authTimeoutSec: 1.0, requestTimeoutSec: 0.05, pollIntervalSec: 0.01,
            registerCooldownSec: 10.0, maxConsecutiveTimeouts: 4, maxConsecutiveMACErrors: 2,
            reconnectBaseDelaySec: 0.06, reconnectMaxDelaySec: 0.12
        )
        let client = NinebotBLETelemetryClient(transport: transport, timing: timing)
        client.connect(credentials: NinebotBLECredentials(sn: Self.vecSN, bleKeyHex: Self.vecBLEKeyHex16), profile: .defaultTwoWheeler)

        let d1 = Date().addingTimeInterval(2.0)
        while Date() < d1 {
            if client.telemetry.powerWatts != nil { break }
            Thread.sleep(forTimeInterval: 0.015)
        }
        XCTAssertEqual(client.telemetry.powerWatts ?? 0, -26200.0, accuracy: 0.1)

        // Switch to SPD compatibility mode: stale -26.2kW peak must clear and next sample becomes +3933.6 W
        client.updateProfile(spdProfile)
        let d2 = Date().addingTimeInterval(2.0)
        while Date() < d2 {
            if let p = client.telemetry.powerWatts, p > 0 { break }
            Thread.sleep(forTimeInterval: 0.015)
        }
        XCTAssertEqual(client.telemetry.powerWatts ?? -1, 3933.6, accuracy: 0.1)
        XCTAssertEqual(client.telemetry.peakRegenWatts, 0.0, accuracy: 0.01)
        client.disconnect()
        client.syncBarrier()
    }

    func testBLEHighFrequencyPollingPrioritizesSpeedTwoToOneAndTightAnimatorTau() throws {
        // 1. Tighter 40 ms BLE animator tau responds decisively on the very first low-speed step
        let animator = DisplayTelemetryAnimator()
        XCTAssertEqual(animator.bleSpeedTau, 0.040, accuracy: 1e-6)
        _ = animator.step(target: TelemetrySnapshot(speedKmh: 0.0, telemetrySource: .vehicleBLE, bleConnected: true), dt: 1.0 / 30.0)
        let after50ms = animator.step(target: TelemetrySnapshot(speedKmh: 15.0, telemetrySource: .vehicleBLE, bleConnected: true), dt: 0.05)
        XCTAssertGreaterThan(after50ms.speedKmh, 10.0, "40ms BLE tau should reach >10 km/h in 50ms from 0->15, got \(after50ms.speedKmh)")

        // 2. BLE high-frequency polling schedules speed:power at 2:1 while preserving low-frequency fields
        let transport = MockBLETransport()
        let vehicle = try MockNinebotV2VehicleResponder(sn: Self.vecSN, bleKeyHex: Self.vecBLEKeyHex16)
        vehicle.setRegister(board: 0x01, register: 0x26, uint16LE: 140) // 14.0 km/h
        vehicle.setRegister(board: 0x01, register: 0xBD, int16LE: 850)  // 850 W
        vehicle.setRegister(board: 0x01, register: 0xB5, uint16LE: 92)  // 92 %
        vehicle.attach(to: transport)

        let timing = NinebotBLETelemetryClient.TimingConfig(
            authTimeoutSec: 1.0, requestTimeoutSec: 0.05, pollIntervalSec: 0.008,
            registerCooldownSec: 10.0, maxConsecutiveTimeouts: 4, maxConsecutiveMACErrors: 2,
            reconnectBaseDelaySec: 0.06, reconnectMaxDelaySec: 0.12
        )
        let client = NinebotBLETelemetryClient(transport: transport, timing: timing)
        client.connect(credentials: NinebotBLECredentials(sn: Self.vecSN, bleKeyHex: Self.vecBLEKeyHex16), profile: .defaultTwoWheeler)

        let deadline = Date().addingTimeInterval(2.5)
        while Date() < deadline {
            if client.readStats.ok >= 24 && client.telemetry.batteryPercent != nil { break }
            Thread.sleep(forTimeInterval: 0.015)
        }
        client.disconnect()
        client.syncBarrier()

        let speedPolls = vehicle.auditedRequests.filter { !$0.isHandshake && $0.board == 0x01 && $0.register == 0x26 }.count
        let powerPolls = vehicle.auditedRequests.filter { !$0.isHandshake && $0.board == 0x01 && $0.register == 0xBD }.count
        XCTAssertGreaterThanOrEqual(powerPolls, 3)
        XCTAssertGreaterThan(speedPolls, powerPolls, "Speed polls (\(speedPolls)) should outnumber power polls (\(powerPolls)) under 2:1 scheduling")
        let ratio = Double(speedPolls) / Double(max(1, powerPolls))
        XCTAssertTrue(ratio >= 1.5 && ratio <= 2.6, "Expected ~2:1 speed:power ratio, got \(speedPolls):\(powerPolls)")
    }

    // MARK: - External Motor Controller (FarDriver Dual-Format, Auto-Params & Dual-BLE Arbiter)

    func testFarDriverDualFormatChecksumsResyncAndSpeedPowerDecoding() throws {
        // 1. New-format CRC-16 (seed 0x7F3C) & corruption rejection
        let speedFrame = MockFarDriverFrameBuilder.newSpeedFrame(rawRpm: 2000, gear: 3, brake: true)
        XCTAssertEqual(speedFrame.count, 16)
        XCTAssertTrue(FarDriverChecksum.isNewFormat([UInt8](speedFrame)))
        XCTAssertTrue(FarDriverChecksum.isValidFrame([UInt8](speedFrame)))
        var badNew = [UInt8](speedFrame)
        badNew[8] ^= 0x04
        XCTAssertFalse(FarDriverChecksum.isValidFrame(badNew))

        // 2. Legacy-format 16-bit Sum & corruption rejection
        let legacySpeed = MockFarDriverFrameBuilder.buildLegacyFrame(index: 0) { f in
            f[4] = 0x02 // gear 3
            f[6] = 0x07; f[7] = 0xD0 // 2000 BE
            f[9] = 0x80 // brake active
        }
        XCTAssertTrue(FarDriverChecksum.isLegacyFormat([UInt8](legacySpeed)))
        XCTAssertTrue(FarDriverChecksum.isValidFrame([UInt8](legacySpeed)))
        var badLegacy = [UInt8](legacySpeed)
        badLegacy[7] ^= 0x01
        XCTAssertFalse(FarDriverChecksum.isValidFrame(badLegacy))

        // 3. Stream accumulator: AT+VERSION detection + garbage prefix + spurious 0xAA + 3-chunk split + coalesced frames
        let elecFrame = MockFarDriverFrameBuilder.newElectricalFrame(voltageVolts: 72.5, lineCurrentAmps: 50.0)
        let acc = FarDriverFrameAccumulator()
        let atRes = acc.feed(Data("AT+VERSION\r\n".utf8))
        XCTAssertTrue(atRes.frames.isEmpty)
        XCTAssertTrue(atRes.sawATVersion)

        var stream = Data([0x00, 0xAA, 0x99, 0x11]) // garbage + spurious 0xAA
        stream.append(speedFrame)
        stream.append(elecFrame)

        let r1 = acc.feed(stream.prefix(9))
        let r2 = acc.feed(stream.subdata(in: 9..<25))
        let r3 = acc.feed(stream.subdata(in: 25..<stream.count))
        let extracted = r1.frames + r2.frames + r3.frames
        XCTAssertEqual(extracted.count, 2)
        XCTAssertTrue(FarDriverChecksum.isNewFormat(extracted[0]))
        XCTAssertTrue(FarDriverChecksum.isNewFormat(extracted[1]))
        XCTAssertGreaterThan(r1.droppedBytes + r2.droppedBytes + r3.droppedBytes, 0)

        // 4. Hub motor (20 pole pairs) speed, drive power, negative regen power, temps, SOC=0 -> nil
        let driver = FarDriverControllerDriver()
        var cfg = ExternalControllerConfig(
            enabled: true,
            kind: .fardriver,
            deviceNameHint: "YuanQu680",
            wheelCircumferenceMeters: 1.42,
            motorPolePairs: 20,
            gearRatio: 1.0,
            speedCalibrationFactor: 1.0
        )
        var tel = ExternalControllerTelemetry()
        let now = Date()
        let res1 = driver.ingestNotification(
            speedFrame + elecFrame + MockFarDriverFrameBuilder.newMosTempFrame(mosTempC: 48) +
                MockFarDriverFrameBuilder.newSocAndMotorTempFrame(soc: 0, motorTempC: 62),
            into: &tel,
            config: cfg,
            now: now,
            uptime: 100.0
        )
        XCTAssertEqual(res1.validFrames, 4)
        XCTAssertTrue(res1.speedUpdated)
        // Hub: motorRpm = 2000 * 4 / 20 = 400 RPM -> 400 * 1.42 * 60 / 1000 = 34.08 km/h
        XCTAssertEqual(tel.motorRpm ?? 0, 400.0, accuracy: 0.01)
        XCTAssertEqual(tel.speedKmh ?? 0, 34.08, accuracy: 0.02)
        XCTAssertEqual(tel.gear, 3)
        XCTAssertEqual(tel.brakeActive, true)
        XCTAssertEqual(tel.packVoltageVolts ?? 0, 72.5, accuracy: 0.05)
        XCTAssertEqual(tel.lineCurrentAmps ?? 0, 50.0, accuracy: 0.05)
        XCTAssertEqual(tel.powerWatts ?? 0, 3625.0, accuracy: 1.0)
        XCTAssertEqual(tel.peakPowerWatts, 3625.0, accuracy: 1.0)
        XCTAssertEqual(tel.controllerTempC, 48)
        XCTAssertEqual(tel.motorTempC, 62)
        XCTAssertNil(tel.batteryPercent, "SOC=0 must remain nil so voltage simulation or Xiaoha handles battery")

        // Negative regen power & negative rawRpm clamp to 0 km/h
        let regenFrame = MockFarDriverFrameBuilder.newElectricalFrame(voltageVolts: 74.0, lineCurrentAmps: -12.5)
        let reverseSpeed = MockFarDriverFrameBuilder.newSpeedFrame(rawRpm: -150, gear: 1, brake: true)
        let socFrame = MockFarDriverFrameBuilder.newSocAndMotorTempFrame(soc: 78, motorTempC: 64)
        _ = driver.ingestNotification(regenFrame + reverseSpeed + socFrame, into: &tel, config: cfg, now: now, uptime: 101.0)
        XCTAssertEqual(tel.speedKmh ?? -1, 0.0, accuracy: 0.001)
        XCTAssertEqual(tel.powerWatts ?? 0, -925.0, accuracy: 1.0)
        XCTAssertEqual(tel.peakRegenWatts, -925.0, accuracy: 1.0)
        XCTAssertEqual(tel.peakPowerWatts, 3625.0, accuracy: 1.0)
        XCTAssertEqual(tel.batteryPercent, 78)

        // 5. Mid-drive motor (< 16 pole pairs, gearRatio=4.0) + live calibration recompute
        cfg.motorPolePairs = 5
        cfg.gearRatio = 4.0
        cfg.speedCalibrationFactor = 1.05
        var midTel = ExternalControllerTelemetry()
        _ = driver.ingestNotification(speedFrame, into: &midTel, config: cfg, now: now, uptime: 102.0)
        // Mid-drive: motorRpm = 2000, wheelRpm = 500 -> 500 * 1.42 * 60 / 1000 * 1.05 = 44.73 km/h
        XCTAssertEqual(midTel.speedKmh ?? 0, 44.73, accuracy: 0.02)
        cfg.speedCalibrationFactor = 1.0
        driver.recomputeDerivedMetrics(into: &midTel, config: cfg)
        XCTAssertEqual(midTel.speedKmh ?? 0, 42.60, accuracy: 0.02)

        // 6. Legacy frame decoding (speed + voltage/current + pole pairs)
        let legacyDriver = FarDriverControllerDriver()
        let legacyElec = MockFarDriverFrameBuilder.buildLegacyFrame(index: 1) { f in
            let v: UInt16 = 720 // 72.0V
            let a = UInt16(bitPattern: Int16(80)) // 20.0A
            f[2] = UInt8(v >> 8); f[3] = UInt8(v & 0xFF)
            f[4] = UInt8(a >> 8); f[5] = UInt8(a & 0xFF)
        }
        let legacyPoles = MockFarDriverFrameBuilder.buildLegacyFrame(index: 8) { f in
            f[10] = 28
        }
        let hubCfg = ExternalControllerConfig(enabled: true, wheelCircumferenceMeters: 1.42, motorPolePairs: 20)
        var legacyTel = ExternalControllerTelemetry()
        let lRes = legacyDriver.ingestNotification(legacySpeed + legacyElec + legacyPoles, into: &legacyTel, config: hubCfg, now: now, uptime: 105.0)
        XCTAssertEqual(lRes.validFrames, 3)
        XCTAssertEqual(legacyTel.speedKmh ?? 0, 34.08, accuracy: 0.02)
        XCTAssertEqual(legacyTel.powerWatts ?? 0, 1440.0, accuracy: 1.0)
        XCTAssertEqual(legacyTel.autoParams.motorPolePairs, 28)
    }

    func testFarDriverAutoReadParametersWritebackAndManualOverrideProtection() {
        let driver = FarDriverControllerDriver()
        let baseCfg = ExternalControllerConfig(
            enabled: true,
            kind: .fardriver,
            deviceNameHint: "YuanQu72680",
            autoSyncParamsOnConnect: true,
            wheelCircumferenceMeters: 1.42,
            motorPolePairs: 20,
            gearRatio: 1.0
        )

        // Feed passive 0x12 (24 pole pairs, 72V) + 0xD0 (90/90-12 -> ~1.4665m) + 0xA0 ("ND72680")
        let paramChunk = MockFarDriverFrameBuilder.newMotorParamsFrame(polePairs: 24, ratedVoltageVolts: 72.0) +
            MockFarDriverFrameBuilder.newWheelParamsFrame(rimInches: 12, widthMm: 90, aspectRatioPercent: 90, rateRatio: 1000) +
            MockFarDriverFrameBuilder.newModelNameFrame(modelName: "ND72680")
        var paramTel = ExternalControllerTelemetry()
        let res = driver.ingestNotification(paramChunk, into: &paramTel, config: baseCfg, now: Date(), uptime: 10.0)
        XCTAssertTrue(res.autoParamsUpdated)
        XCTAssertEqual(paramTel.autoParams.controllerModel, "ND72680")
        XCTAssertEqual(paramTel.autoParams.motorPolePairs, 24)
        XCTAssertEqual(paramTel.autoParams.tireSpecText, "90/90-12")
        XCTAssertEqual(paramTel.autoParams.wheelCircumferenceMeters ?? 0, 1.4665, accuracy: 0.005)
        XCTAssertNil(paramTel.autoParams.gearRatio, "Hub motor (>=16 pole pairs) must not overwrite gearRatio")

        // Auto-apply writes both polePairs & wheelCircumferenceMeters
        let (autoApplied, changed1) = baseCfg.applyingAutoParams(paramTel.autoParams)
        XCTAssertEqual(autoApplied.motorPolePairs, 24)
        XCTAssertEqual(autoApplied.wheelCircumferenceMeters, 1.47, accuracy: 0.005)
        XCTAssertEqual(changed1.count, 2)
        XCTAssertTrue(autoApplied.lastAutoSyncedSummary?.contains("ND72680") == true)

        // Manual override protection: user edited wheel circumference to 1.55m -> auto sync must NOT overwrite it
        var manualCfg = baseCfg
        manualCfg.wheelCircumferenceMeters = 1.55
        manualCfg.manualOverrideWheelCircumference = true
        let (protectedCfg, changed2) = manualCfg.applyingAutoParams(paramTel.autoParams, forceOverwriteManual: false)
        XCTAssertEqual(protectedCfg.motorPolePairs, 24, "Unmodified polePairs still auto-syncs")
        XCTAssertEqual(protectedCfg.wheelCircumferenceMeters, 1.55, accuracy: 0.001, "Manual wheel circumference must be preserved")
        XCTAssertEqual(changed2.count, 1)

        // Explicit force re-sync overwrites manual overrides and clears flags
        let (forcedCfg, _) = protectedCfg.applyingAutoParams(paramTel.autoParams, forceOverwriteManual: true)
        XCTAssertEqual(forcedCfg.wheelCircumferenceMeters, 1.47, accuracy: 0.005)
        XCTAssertFalse(forcedCfg.manualOverrideWheelCircumference)

        // Zero / invalid parameter frame is cleanly rejected
        let zeroDriver = FarDriverControllerDriver()
        let invalidChunk = MockFarDriverFrameBuilder.newMotorParamsFrame(polePairs: 0, ratedVoltageVolts: 0.0) +
            MockFarDriverFrameBuilder.newWheelParamsFrame(rimInches: 0, widthMm: 0, aspectRatioPercent: 0, rateRatio: 0)
        var invalidTel = ExternalControllerTelemetry()
        let invalidRes = zeroDriver.ingestNotification(invalidChunk, into: &invalidTel, config: baseCfg, now: Date(), uptime: 12.0)
        XCTAssertFalse(invalidRes.autoParamsUpdated)
        XCTAssertFalse(invalidTel.autoParams.hasAnyValue)

        // Mid-drive (<16 pole pairs) extracts gear ratio from RateRatio
        let midDriver = FarDriverControllerDriver()
        let midChunk = MockFarDriverFrameBuilder.newMotorParamsFrame(polePairs: 5, ratedVoltageVolts: 72.0) +
            MockFarDriverFrameBuilder.newWheelParamsFrame(rimInches: 14, widthMm: 80, aspectRatioPercent: 90, rateRatio: 4500)
        var midTel = ExternalControllerTelemetry()
        _ = midDriver.ingestNotification(midChunk, into: &midTel, config: baseCfg, now: Date(), uptime: 14.0)
        XCTAssertEqual(midTel.autoParams.motorPolePairs, 5)
        XCTAssertEqual(midTel.autoParams.gearRatio ?? 0, 4.5, accuracy: 0.01)
    }

    func testExternalControllerBLEClientEndToEndWatchdogAndReadOnlyAudit() {
        let transport = MockControllerBLETransport()
        var mockClock: TimeInterval = 100.0
        let clockLock = NSLock()
        let timing = ExternalControllerBLEClient.TimingConfig(
            staleFrameTimeoutSec: 0.25,
            watchdogTickSec: 0.04,
            reconnectBaseDelaySec: 0.05,
            reconnectMaxDelaySec: 0.12
        )
        let client = ExternalControllerBLEClient(
            transport: transport,
            timing: timing,
            uptimeProvider: { clockLock.withLock { mockClock } }
        )

        var detectedAutoEvents: [(ExternalControllerAutoParams, Bool)] = []
        client.onAutoParamsDetected = { params, force in
            detectedAutoEvents.append((params, force))
        }

        let cfg = ExternalControllerConfig(
            enabled: true,
            kind: .fardriver,
            deviceNameHint: "YuanQuND72680",
            wheelCircumferenceMeters: 1.42,
            motorPolePairs: 20
        )
        client.connect(config: cfg)
        client.syncBarrier()
        client.syncBarrier()
        XCTAssertTrue(client.state.isConnected)
        XCTAssertEqual(transport.connectCount, 1)

        // Feed passive auto-params + 3 speed/power packets across 2 seconds of ride time
        transport.simulateNotification(
            MockFarDriverFrameBuilder.newMotorParamsFrame(polePairs: 20, ratedVoltageVolts: 72.0) +
            MockFarDriverFrameBuilder.newModelNameFrame(modelName: "ND72680")
        )
        for step in 0..<3 {
            clockLock.withLock { mockClock = 100.0 + Double(step) * 1.0 }
            transport.simulateNotification(
                MockFarDriverFrameBuilder.newSpeedFrame(rawRpm: 2500) +
                MockFarDriverFrameBuilder.newElectricalFrame(voltageVolts: 75.0, lineCurrentAmps: 40.0)
            )
            client.syncBarrier()
        }

        XCTAssertEqual(detectedAutoEvents.count, 1)
        XCTAssertEqual(detectedAutoEvents.first?.0.controllerModel, "ND72680")
        XCTAssertEqual(detectedAutoEvents.first?.1, false)
        XCTAssertGreaterThan(client.telemetry.speedKmh ?? 0, 40.0)
        XCTAssertEqual(client.telemetry.powerWatts ?? 0, 3000.0, accuracy: 1.0)
        XCTAssertGreaterThan(client.telemetry.tripDistanceKm, 0.02)
        XCTAssertGreaterThan(client.telemetry.tripMaxSpeedKmh, 40.0)

        // Explicit manual re-sync forces overwrite flag
        client.requestReSyncAutoParams()
        client.syncBarrier()
        XCTAssertEqual(detectedAutoEvents.count, 2)
        XCTAssertEqual(detectedAutoEvents.last?.1, true)

        // Advance clock past staleFrameTimeoutSec -> watchdog triggers auto-reconnect
        clockLock.withLock { mockClock += 1.0 }
        let deadline = Date().addingTimeInterval(1.5)
        while Date() < deadline && transport.connectCount < 2 {
            Thread.sleep(forTimeInterval: 0.02)
        }
        XCTAssertGreaterThanOrEqual(transport.connectCount, 2, "Stale frame watchdog must auto-reconnect")

        // Strict read-only audit: ANY outbound bytes may ONLY be the read-only keepalive constant
        for frame in transport.writtenFrames {
            XCTAssertEqual(frame, FarDriverBLEConstants.readOnlyKeepalivePacket, "External controller client must remain 100% read-only")
        }

        client.disconnect()
        client.syncBarrier()
        XCTAssertEqual(client.state, .disconnected)
        XCTAssertNil(client.telemetry.speedKmh)
    }

    func testDualBLETelemetrySourceArbiterBatteryIntegrationAndAnimator() throws {
        let baseGPS = TelemetrySnapshot(
            speedKmh: 18.0,
            maxSpeedKmh: 22.0,
            avgSpeedKmh: 15.0,
            tripDistanceKm: 1.2,
            tripDurationSec: 280.0,
            telemetrySource: .gpsIMU,
            bleConnected: false
        )
        var nbTel = VehicleBLETelemetry()
        nbTel.speedKmh = 32.0
        nbTel.powerWatts = 1100.0
        nbTel.peakPowerWatts = 1500.0
        nbTel.peakRegenWatts = -200.0
        nbTel.batteryPercent = 82
        nbTel.packVoltageVolts = 75.0
        nbTel.remainingRangeKm = 54.0
        nbTel.disStatusRaw = 0xD801 // unlocked / power ON
        nbTel.lastSpeedUpdatedUptime = 99.8

        var ctrlTel = ExternalControllerTelemetry()
        ctrlTel.speedKmh = 58.4
        ctrlTel.powerWatts = 3850.0
        ctrlTel.peakPowerWatts = 4200.0
        ctrlTel.peakRegenWatts = -850.0
        ctrlTel.packVoltageVolts = 76.2
        ctrlTel.batteryPercent = nil
        ctrlTel.tripDistanceKm = 6.4
        ctrlTel.tripMaxSpeedKmh = 62.0
        ctrlTel.tripAvgSpeedKmh = 41.0
        ctrlTel.tripDurationSec = 560.0
        ctrlTel.lastSpeedUpdatedUptime = 99.9

        var history: [Double] = []
        var lastHist = 0.0

        // 1. Both Ninebot BLE + External Controller connected -> External Controller wins speed & power,
        // while Ninebot preserves vehicleMainPowerOn, vehicleRangeKm, and BMS SOC!
        let dual = TelemetrySourceArbiter.merge(
            baseGpsSnapshot: baseGPS,
            nowUptime: 100.0,
            preferNinebotBLE: true,
            ninebotConnected: true,
            ninebotTelemetry: nbTel,
            ninebotSpeedHz: 10.0,
            controllerEnabled: true,
            useControllerSpeed: true,
            controllerConnected: true,
            controllerTelemetry: ctrlTel,
            controllerSpeedHz: 16.0,
            speedHistory: &history,
            lastHistoryUptime: &lastHist
        )
        XCTAssertEqual(dual.snapshot.telemetrySource, .externalController)
        XCTAssertEqual(dual.snapshot.speedKmh, 58.4, accuracy: 0.01)
        XCTAssertEqual(dual.snapshot.vehiclePowerWatts ?? 0, 3850.0, accuracy: 0.1)
        XCTAssertEqual(dual.snapshot.vehicleMainPowerOn, true)
        XCTAssertEqual(dual.snapshot.vehicleRangeKm ?? 0, 54.0, accuracy: 0.01)
        XCTAssertEqual(dual.effectiveBleVoltageVolts ?? 0, 76.2, accuracy: 0.01)
        XCTAssertEqual(dual.effectiveBleBatteryPercent, 82)
        XCTAssertEqual(dual.activeDirectSpeedHz, 16.0, accuracy: 0.01)

        // 2. External Controller disconnects -> seamlessly falls back to Ninebot BLE
        let nbFallback = TelemetrySourceArbiter.merge(
            baseGpsSnapshot: baseGPS,
            nowUptime: 101.0,
            preferNinebotBLE: true,
            ninebotConnected: true,
            ninebotTelemetry: nbTel,
            ninebotSpeedHz: 10.0,
            controllerEnabled: true,
            useControllerSpeed: true,
            controllerConnected: false,
            controllerTelemetry: ExternalControllerTelemetry(),
            controllerSpeedHz: 0.0,
            speedHistory: &history,
            lastHistoryUptime: &lastHist
        )
        XCTAssertEqual(nbFallback.snapshot.telemetrySource, .vehicleBLE)
        XCTAssertEqual(nbFallback.snapshot.speedKmh, 32.0, accuracy: 0.01)
        XCTAssertEqual(nbFallback.snapshot.vehiclePowerWatts ?? 0, 1100.0, accuracy: 0.1)

        // 3. useControllerSpeed = false -> speed falls back to Ninebot BLE while retaining controller power & voltage
        let hybrid = TelemetrySourceArbiter.merge(
            baseGpsSnapshot: baseGPS,
            nowUptime: 101.5,
            preferNinebotBLE: true,
            ninebotConnected: true,
            ninebotTelemetry: nbTel,
            ninebotSpeedHz: 10.0,
            controllerEnabled: true,
            useControllerSpeed: false,
            controllerConnected: true,
            controllerTelemetry: ctrlTel,
            controllerSpeedHz: 16.0,
            speedHistory: &history,
            lastHistoryUptime: &lastHist
        )
        XCTAssertEqual(hybrid.snapshot.telemetrySource, .vehicleBLE)
        XCTAssertEqual(hybrid.snapshot.speedKmh, 32.0, accuracy: 0.01)
        XCTAssertEqual(hybrid.snapshot.vehiclePowerWatts ?? 0, 3850.0, accuracy: 0.1)
        XCTAssertEqual(hybrid.effectiveBleVoltageVolts ?? 0, 76.2, accuracy: 0.01)

        // 4. FarDriver-only (Ninebot offline) with 73.9V & nil SOC -> BatteryTelemetryResolver voltage estimation + Xiaoha combo
        let fdOnly = TelemetrySourceArbiter.merge(
            baseGpsSnapshot: baseGPS,
            nowUptime: 102.0,
            preferNinebotBLE: true,
            ninebotConnected: false,
            ninebotTelemetry: VehicleBLETelemetry(),
            ninebotSpeedHz: 0.0,
            controllerEnabled: true,
            useControllerSpeed: true,
            controllerConnected: true,
            controllerTelemetry: ctrlTel,
            controllerSpeedHz: 16.0,
            speedHistory: &history,
            lastHistoryUptime: &lastHist
        )
        let resolver = BatteryTelemetryResolver()
        let batEst = resolver.resolve(
            isDemoMode: false, demoPercent: nil, demoVoltage: nil,
            bleConnected: fdOnly.effectiveBleConnectedForBattery,
            bleBatteryPercent: fdOnly.effectiveBleBatteryPercent,
            bleVoltageVolts: fdOnly.effectiveBleVoltageVolts,
            blePowerWatts: fdOnly.effectiveBlePowerWatts,
            xiaohaReading: nil,
            config: BatterySettingsConfig(xiaohaEnabled: false, voltagePlatform: .auto48Or72),
            uptime: 102.0
        )
        XCTAssertEqual(batEst.sourceKind, .voltageEstimated)
        XCTAssertEqual(batEst.nominalVoltage, 72)
        XCTAssertEqual(batEst.voltageVolts ?? 0, 76.2, accuracy: 0.01)

        // 5. DisplayTelemetryAnimator low-latency BLE tracking + all themes render .externalController cleanly
        let anim = DisplayTelemetryAnimator()
        _ = anim.step(target: TelemetrySnapshot(speedKmh: 0, telemetrySource: .externalController, bleConnected: true), dt: 1.0 / 30.0)
        var tracked = 0.0
        for _ in 0..<6 {
            tracked = anim.step(target: TelemetrySnapshot(speedKmh: 50.0, telemetrySource: .externalController, bleConnected: true), dt: 1.0 / 30.0).speedKmh
        }
        XCTAssertGreaterThan(tracked, 48.0, "External controller must use low-latency direct-BLE animator tracking")

        let renderer = DashboardRenderer()
        for theme in DashboardTheme.allCases {
            let pb = try XCTUnwrap(renderer.renderPixelBuffer(snapshot: dual.snapshot, theme: theme))
            XCTAssertEqual(CVPixelBufferGetWidth(pb), 848)
            XCTAssertEqual(CVPixelBufferGetHeight(pb), 480)
        }
    }

    func testFarDriverScannerFilteringImuLeadCompensationAndNinebotYieldMode() throws {
        // 1. Scanner false-positive filtering: CONTROLDM359 matches, while ANT BMS / APT / LED with FFE0 do NOT
        let fdDevice = BLEDiscoveredDevice(id: "1", name: "CONTROLDM359", rssi: -68, advertisesNUS: false, advertisedServiceUUIDs: ["FFE0"])
        let yqDevice = BLEDiscoveredDevice(id: "2", name: "YuanQuFOC680", rssi: -60, advertisesNUS: false, advertisedServiceUUIDs: [])
        let antBms = BLEDiscoveredDevice(id: "3", name: "ANT@BLE24AAUB-NC28", rssi: -65, advertisesNUS: false, advertisedServiceUUIDs: ["FFE0"])
        let aptCtrl = BLEDiscoveredDevice(id: "4", name: "APTNeoPolo", rssi: -78, advertisesNUS: false, advertisedServiceUUIDs: ["FFE0"])
        let ledStrip = BLEDiscoveredDevice(id: "5", name: "LEDDMX-00-126D", rssi: -55, advertisesNUS: false, advertisedServiceUUIDs: ["FFE0"])
        let yadea = BLEDiscoveredDevice(id: "6", name: "YD_2353", rssi: -70, advertisesNUS: false, advertisedServiceUUIDs: ["FFE0"])
        XCTAssertEqual(ExternalControllerRegistry.matchedKind(for: fdDevice), .fardriver)
        XCTAssertEqual(ExternalControllerRegistry.matchedKind(for: yqDevice), .fardriver)
        XCTAssertFalse(FarDriverControllerDriver().matchesDiscoveredDevice(aptCtrl))
        XCTAssertEqual(ExternalControllerRegistry.matchedKind(for: aptCtrl), .aptA8)
        XCTAssertNil(ExternalControllerRegistry.matchedKind(for: antBms))
        XCTAssertNil(ExternalControllerRegistry.matchedKind(for: ledStrip))
        XCTAssertNil(ExternalControllerRegistry.matchedKind(for: yadea))

        // 2. Backward-compatible JSON decode of ExternalControllerConfig without imuLeadCompensationEnabled (defaults OFF)
        let legacyJSON = #"{"enabled":true,"kind":"fardriver","deviceNameHint":"CONTROLDM359","useControllerSpeed":true,"autoConnectOnStream":true,"autoSyncParamsOnConnect":true,"manualOverridePolePairs":false,"manualOverrideWheelCircumference":false,"manualOverrideGearRatio":false,"wheelCircumferenceMeters":1.56,"motorPolePairs":4,"gearRatio":4.0,"speedCalibrationFactor":1.0}"#
        let decodedCfg = try JSONDecoder().decode(ExternalControllerConfig.self, from: Data(legacyJSON.utf8))
        XCTAssertFalse(decodedCfg.imuLeadCompensationEnabled)
        XCTAssertFalse(ExternalControllerConfig.default.imuLeadCompensationEnabled)
        XCTAssertEqual(NinebotBLETelemetryClient.TimingConfig.standard.authTimeoutSec, 2.5, accuracy: 0.001)
        XCTAssertEqual(decodedCfg.wheelCircumferenceMeters, 1.56, accuracy: 0.001)

        // 3. SpeedFusionEngine trailing IMU delta & Arbiter lead compensation + parked zero-guard
        let fusion = SpeedFusionEngine()
        var t = 10.0
        fusion.ingestGPSSpeed(gpsSpeedMps: 4.0, speedAccuracyMps: 0.5, fixAgeSeconds: 0.05, uptime: t)
        for _ in 1...40 {
            t += 0.02
            fusion.ingestHorizontalWorldAccel(axMps2: 3.0, ayMps2: 0.0, rotationRateMag: 0.05, uptime: t)
        }
        let deltaKmh = fusion.recentForwardDeltaKmh(windowSec: 0.6, nowUptime: t)
        XCTAssertGreaterThan(deltaKmh, 4.5, "50Hz +3.0 m/s² over 0.6s should yield strong positive lead delta (got \(deltaKmh))")
        fusion.fusionEnabled = false
        XCTAssertEqual(fusion.recentForwardDeltaKmh(windowSec: 0.6, nowUptime: t), 0.0, accuracy: 1e-9)

        var hist: [Double] = []
        var lastH = 0.0
        var ctrlMoving = ExternalControllerTelemetry()
        ctrlMoving.speedKmh = 20.3
        ctrlMoving.powerWatts = 4000.0
        ctrlMoving.lastSpeedUpdatedUptime = 100.0
        let ledRes = TelemetrySourceArbiter.merge(
            baseGpsSnapshot: TelemetrySnapshot(speedKmh: 21.0, telemetrySource: .gpsIMU),
            nowUptime: 100.05,
            preferNinebotBLE: true,
            ninebotConnected: true,
            ninebotTelemetry: VehicleBLETelemetry(),
            ninebotSpeedHz: 0,
            controllerEnabled: true,
            useControllerSpeed: true,
            controllerConnected: true,
            controllerTelemetry: ctrlMoving,
            controllerSpeedHz: 5.5,
            controllerImuDeltaKmh: 6.5,
            speedHistory: &hist,
            lastHistoryUptime: &lastH
        )
        XCTAssertEqual(ledRes.rawDirectSpeedForDiag ?? 0, 20.3, accuracy: 0.01)
        XCTAssertEqual(ledRes.compensatedDirectSpeedForDiag ?? 0, 26.8, accuracy: 0.01)
        XCTAssertEqual(ledRes.snapshot.speedKmh, 26.8, accuracy: 0.01)
        XCTAssertTrue(ledRes.controllerOwnsSpeedAndPower)

        // Parked hand-shake guard: 0 km/h + 0W power must ignore positive IMU shake
        var ctrlParked = ExternalControllerTelemetry()
        ctrlParked.speedKmh = 0.0
        ctrlParked.powerWatts = 0.0
        ctrlParked.lastSpeedUpdatedUptime = 101.0
        let parkedRes = TelemetrySourceArbiter.merge(
            baseGpsSnapshot: TelemetrySnapshot(speedKmh: 0, telemetrySource: .gpsIMU),
            nowUptime: 101.05,
            preferNinebotBLE: true,
            ninebotConnected: false,
            ninebotTelemetry: VehicleBLETelemetry(),
            ninebotSpeedHz: 0,
            controllerEnabled: true,
            useControllerSpeed: true,
            controllerConnected: true,
            controllerTelemetry: ctrlParked,
            controllerSpeedHz: 5.0,
            controllerImuDeltaKmh: 4.2,
            speedHistory: &hist,
            lastHistoryUptime: &lastH
        )
        XCTAssertEqual(parkedRes.snapshot.speedKmh, 0.0, accuracy: 0.001)

        // 4. DisplayTelemetryAnimator 22ms ultra-crisp tracking for .externalController
        let anim = DisplayTelemetryAnimator()
        _ = anim.step(target: TelemetrySnapshot(speedKmh: 0, telemetrySource: .externalController, bleConnected: true), dt: 1.0 / 30.0)
        var fast = 0.0
        for _ in 0..<3 {
            fast = anim.step(target: TelemetrySnapshot(speedKmh: 50.0, telemetrySource: .externalController, bleConnected: true), dt: 1.0 / 30.0).speedKmh
        }
        XCTAssertGreaterThan(fast, 48.0, "22ms externalController tau should reach >48 km/h in 3 frames (got \(fast))")

        // 5. Ninebot BLE yield mode skips speed/power polling while preserving low-freq metadata & 0x71 commands
        let transport = MockBLETransport()
        let vehicle = try MockNinebotV2VehicleResponder(sn: Self.vecSN, bleKeyHex: Self.vecBLEKeyHex16)
        vehicle.setRegister(board: 0x01, register: 0x26, uint16LE: 250)
        vehicle.setRegister(board: 0x01, register: 0xB5, uint16LE: 65)
        vehicle.setRegister(board: 0x01, register: 0xB2, uint16LE: 0xD801)
        vehicle.attach(to: transport)

        let fastTiming = NinebotBLETelemetryClient.TimingConfig(
            authTimeoutSec: 1.0,
            requestTimeoutSec: 0.1,
            pollIntervalSec: 0.01,
            registerCooldownSec: 5.0,
            maxConsecutiveTimeouts: 4,
            maxConsecutiveMACErrors: 2,
            reconnectBaseDelaySec: 0.1,
            reconnectMaxDelaySec: 0.2
        )
        let nbClient = NinebotBLETelemetryClient(transport: transport, timing: fastTiming)
        nbClient.setExternalControllerYieldMode(true)
        nbClient.connect(credentials: NinebotBLECredentials(sn: Self.vecSN, bleKeyHex: Self.vecBLEKeyHex16), profile: .defaultTwoWheeler)
        let deadline = Date().addingTimeInterval(2.0)
        while Date() < deadline && !(nbClient.state.isConnected && nbClient.readStats.ok >= 1) {
            Thread.sleep(forTimeInterval: 0.015)
        }
        nbClient.syncBarrier()
        XCTAssertTrue(nbClient.state.isConnected)
        let readReqs = vehicle.auditedRequests.filter { !$0.isHandshake && $0.command == 0x01 }
        XCTAssertFalse(readReqs.isEmpty)
        XCTAssertFalse(readReqs.contains { $0.board == 0x01 && ($0.register == 0x26 || $0.register == 0xBD) },
                       "Yield mode must skip Ninebot speed (0x26) & power (0xBD) polling")
        nbClient.disconnect()
        nbClient.syncBarrier()
    }

    func testStandardGearPollingLeavesTurnsForRangeAndTPMSOnSlowLink() throws {
        let transport = MockBLETransport()
        let vehicle = try MockNinebotV2VehicleResponder(sn: Self.vecSN, bleKeyHex: Self.vecBLEKeyHex16)
        vehicle.setRegister(board: 0x01, register: 0x26, uint16LE: 432)
        vehicle.setRegister(board: 0x01, register: 0x09, uint16LE: 3)
        vehicle.setRegister(board: 0x01, register: 0x25, uint16LE: 615)
        vehicle.setRawRegister(board: 0x04, register: 0x8A, data: Data([1, 0, 130, 120, 70, 65, 0, 0, 0, 0]))
        vehicle.attach(to: transport)

        var profile = NinebotVehicleProfile.defaultTwoWheeler
        profile.batteryReg.enabled = false
        profile.voltageReg.enabled = false
        profile.disStatusReg.enabled = false
        profile.estimatedRangeReg.enabled = false
        profile.tripDistanceReg.enabled = false
        profile.tripDurationReg.enabled = false
        profile.tripMaxSpeedReg.enabled = false
        profile.tripAvgSpeedReg.enabled = false
        profile.mainPowerReg.enabled = false
        let timing = NinebotBLETelemetryClient.TimingConfig(pollIntervalSec: 0.24)
        let client = NinebotBLETelemetryClient(transport: transport, timing: timing)
        defer { client.disconnect() }
        client.setGearPollingMode(.standard)
        client.connect(credentials: NinebotBLECredentials(sn: Self.vecSN, bleKeyHex: Self.vecBLEKeyHex16), profile: profile)

        let deadline = Date().addingTimeInterval(6)
        while Date() < deadline && (client.telemetry.remainingRangeKm == nil || !client.telemetry.tirePressure.hasSamples) {
            Thread.sleep(forTimeInterval: 0.01)
        }

        XCTAssertEqual(client.telemetry.speedKmh ?? -1, 43.2, accuracy: 0.001)
        XCTAssertEqual(client.telemetry.gearRaw, 3)
        XCTAssertEqual(client.telemetry.remainingRangeKm ?? -1, 61.5, accuracy: 0.001)
        XCTAssertEqual(client.telemetry.tirePressure.frontPressureBar ?? -1, 2.4, accuracy: 0.001)
        XCTAssertEqual(client.telemetry.tirePressure.rearPressureBar ?? -1, 2.6, accuracy: 0.001)
    }

    func testExternalControllerYieldModePreservesTPMSWithoutNosStarvationOrTransientDrop() throws {
        // 1. Regression for Issue #85: Yield mode + active NOS + active gear must NEVER starve TPMS (0x04:0x8A)
        let transport = MockBLETransport()
        let vehicle = try MockNinebotV2VehicleResponder(sn: Self.vecSN, bleKeyHex: Self.vecBLEKeyHex16)
        vehicle.setRegister(board: 0x01, register: 0xB2, uint16LE: 0)      // unlocked / powered on
        vehicle.setRegister(board: 0x01, register: 0xB5, uint16LE: 82)     // 82% battery
        vehicle.setRegister(board: 0x01, register: 0x33, uint16LE: 7420)   // 74.20V
        vehicle.setRegister(board: 0x01, register: 0x5E, uint16LE: 0x0132) // 50% NOS open
        vehicle.setRegister(board: 0x01, register: 0x09, uint16LE: 2)      // Gear D
        vehicle.setRawRegister(board: 0x04, register: 0x8A, data: Data([1, 0, 130, 120, 70, 65, 0, 0, 0, 0])) // F=2.4 R=2.6
        vehicle.attach(to: transport)

        let fastTiming = NinebotBLETelemetryClient.TimingConfig(
            authTimeoutSec: 1.0,
            requestTimeoutSec: 0.05,
            pollIntervalSec: 0.01,
            backgroundStandbyPollIntervalSec: 0.05,
            externalControllerYieldPollIntervalSec: 0.015,
            tirePressureRefreshIntervalSec: 0.06,
            tirePressureRetryCooldownSec: 0.16,
            registerCooldownSec: 0.40,
            maxRegisterCooldownSec: 2.0,
            maxConsecutiveTimeouts: 4,
            maxConsecutiveMACErrors: 2,
            reconnectBaseDelaySec: 0.1,
            reconnectMaxDelaySec: 0.2
        )
        let client = NinebotBLETelemetryClient(transport: transport, timing: fastTiming)
        client.setExternalControllerYieldMode(true)
        client.setNitroPollingEnabled(true)
        client.setGearPollingMode(.standard)
        client.connect(credentials: NinebotBLECredentials(sn: Self.vecSN, bleKeyHex: Self.vecBLEKeyHex16), profile: .defaultTwoWheeler)

        let d1 = Date().addingTimeInterval(2.5)
        while Date() < d1 && !(client.telemetry.tirePressure.hasSamples
            && client.telemetry.nosPercent == 50
            && client.telemetry.gearRaw == 2
            && client.telemetry.batteryPercent == 82) {
            Thread.sleep(forTimeInterval: 0.01)
        }
        client.syncBarrier()
        XCTAssertTrue(client.telemetry.tirePressure.hasSamples, "TPMS must not be starved by NOS/gear in external-controller yield mode")
        XCTAssertEqual(client.telemetry.tirePressure.frontPressureBar ?? -1, 2.4, accuracy: 0.001)
        XCTAssertEqual(client.telemetry.tirePressure.rearPressureBar ?? -1, 2.6, accuracy: 0.001)
        XCTAssertEqual(client.telemetry.nosPercent, 50)
        XCTAssertEqual(client.telemetry.gearRaw, 2)
        let readReqs = vehicle.auditedRequests.filter { !$0.isHandshake && $0.command == 0x01 }
        XCTAssertFalse(readReqs.contains { $0.board == 0x01 && ($0.register == 0x26 || $0.register == 0xBD) },
                       "Yield mode must keep skipping Ninebot speed/power")
        XCTAssertFalse(readReqs.contains { $0.board == 0x01 && ($0.register == 0xB9 || $0.register == 0xBA) },
                       "Yield mode must skip controller-owned trip distance/duration registers")

        // 2. Single transient TPMS timeout must preserve existing reading and recover on fast retry cooldown
        let failsBefore = client.readStats.fail
        vehicle.dropRegister(board: 0x04, register: 0x8A)
        let dTimeout = Date().addingTimeInterval(1.5)
        while Date() < dTimeout && client.readStats.fail <= failsBefore {
            Thread.sleep(forTimeInterval: 0.01)
        }
        XCTAssertGreaterThan(client.readStats.fail, failsBefore, "Expected simulated TPMS timeout")
        XCTAssertTrue(client.telemetry.tirePressure.hasSamples, "Single transient TPMS timeout must not clear confirmed readings")
        XCTAssertEqual(client.telemetry.tirePressure.frontPressureBar ?? -1, 2.4, accuracy: 0.001)

        // Restore with updated values (F=2.5, R=2.7) and confirm recovery
        vehicle.setRawRegister(board: 0x04, register: 0x8A, data: Data([1, 0, 135, 125, 72, 66, 0, 0, 0, 0]))
        vehicle.restoreRegister(board: 0x04, register: 0x8A)
        let dRecover = Date().addingTimeInterval(2.0)
        while Date() < dRecover && abs((client.telemetry.tirePressure.frontPressureBar ?? 0) - 2.5) > 0.005 {
            Thread.sleep(forTimeInterval: 0.01)
        }
        XCTAssertEqual(client.telemetry.tirePressure.frontPressureBar ?? -1, 2.5, accuracy: 0.001)
        XCTAssertEqual(client.telemetry.tirePressure.rearPressureBar ?? -1, 2.7, accuracy: 0.001)

        // Single transient all-zero TPMS payload must also preserve existing reading until verified
        let tpReqsBeforeZero = vehicle.auditedRequests.filter { !$0.isHandshake && $0.board == 0x04 && $0.register == 0x8A }.count
        vehicle.setRawRegister(board: 0x04, register: 0x8A, data: Data(repeating: 0, count: 10))
        let dZero = Date().addingTimeInterval(1.5)
        while Date() < dZero && vehicle.auditedRequests.filter({ !$0.isHandshake && $0.board == 0x04 && $0.register == 0x8A }).count <= tpReqsBeforeZero {
            Thread.sleep(forTimeInterval: 0.01)
        }
        client.syncBarrier()
        XCTAssertEqual(client.telemetry.tirePressure.frontPressureBar ?? -1, 2.5, accuracy: 0.001,
                       "Single transient all-zero TPMS reply must not wipe confirmed readings")

        client.disconnect()
        client.syncBarrier()

        // 3. Cold-boot all-zero TPMS fast retry + standby wake clears stale TPMS cooldown immediately
        let t2 = MockBLETransport()
        let v2 = try MockNinebotV2VehicleResponder(sn: Self.vecSN, bleKeyHex: Self.vecBLEKeyHex16)
        v2.setRegister(board: 0x01, register: 0xB2, uint16LE: 0)
        v2.setRegister(board: 0x01, register: 0xB5, uint16LE: 80)
        v2.setRegister(board: 0x01, register: 0x33, uint16LE: 7300)
        v2.setRawRegister(board: 0x04, register: 0x8A, data: Data(repeating: 0, count: 10))
        v2.attach(to: t2)

        let longRefreshTiming = NinebotBLETelemetryClient.TimingConfig(
            authTimeoutSec: 1.0,
            requestTimeoutSec: 0.05,
            pollIntervalSec: 0.01,
            backgroundStandbyPollIntervalSec: 0.05,
            externalControllerYieldPollIntervalSec: 0.015,
            tirePressureRefreshIntervalSec: 5.0,
            tirePressureRetryCooldownSec: 0.04,
            registerCooldownSec: 0.2,
            maxRegisterCooldownSec: 2.0,
            maxConsecutiveTimeouts: 4,
            maxConsecutiveMACErrors: 2,
            reconnectBaseDelaySec: 0.1,
            reconnectMaxDelaySec: 0.2
        )
        let c2 = NinebotBLETelemetryClient(transport: t2, timing: longRefreshTiming)
        c2.setExternalControllerYieldMode(true)
        c2.connect(credentials: NinebotBLECredentials(sn: Self.vecSN, bleKeyHex: Self.vecBLEKeyHex16), profile: .defaultTwoWheeler)

        let dFirstZero = Date().addingTimeInterval(1.5)
        while Date() < dFirstZero && v2.auditedRequests.filter({ !$0.isHandshake && $0.board == 0x04 && $0.register == 0x8A }).isEmpty {
            Thread.sleep(forTimeInterval: 0.01)
        }
        XCTAssertFalse(v2.auditedRequests.filter { !$0.isHandshake && $0.board == 0x04 && $0.register == 0x8A }.isEmpty)

        // Sensor wakes up right after initial cold-boot all-zero frame -> must pick up well under 5.0s refresh interval
        v2.setRawRegister(board: 0x04, register: 0x8A, data: Data([1, 0, 125, 115, 68, 63, 0, 0, 0, 0])) // F=2.3 R=2.5
        let dWakeSample = Date().addingTimeInterval(1.5)
        while Date() < dWakeSample && abs((c2.telemetry.tirePressure.frontPressureBar ?? 0) - 2.3) > 0.005 {
            Thread.sleep(forTimeInterval: 0.01)
        }
        XCTAssertEqual(c2.telemetry.tirePressure.frontPressureBar ?? -1, 2.3, accuracy: 0.001)

        // Leaving background standby clears the 5.0s TPMS cooldown so auto-cast wake refreshes immediately
        v2.setRawRegister(board: 0x04, register: 0x8A, data: Data([1, 0, 120, 110, 66, 61, 0, 0, 0, 0])) // F=2.2 R=2.4
        c2.setBackgroundStandbyMode(true)
        c2.syncBarrier()
        c2.setBackgroundStandbyMode(false)
        let dStandbyWake = Date().addingTimeInterval(1.5)
        while Date() < dStandbyWake && abs((c2.telemetry.tirePressure.frontPressureBar ?? 0) - 2.2) > 0.005 {
            Thread.sleep(forTimeInterval: 0.01)
        }
        XCTAssertEqual(c2.telemetry.tirePressure.frontPressureBar ?? -1, 2.2, accuracy: 0.001)

        c2.disconnect()
        c2.syncBarrier()
    }

    func testReactiveMultiScreenKeepoutMirroringAndComponentHotPlug() throws {
        final class TopologyProbeCanvas: DashCanvas {
            var screen: DashScreenProfile
            init(screen: DashScreenProfile) { self.screen = screen }
            func save() {}
            func restore() {}
            func translate(dx: Double, dy: Double) {}
            func scale(sx: Double, sy: Double) {}
            func clipRect(rect: DashRect) {}
            func clipPath(path: DashPath, evenOdd: Bool) {}
            func clipStrokedPath(path: DashPath, lineWidth: Double, cap: DashLineCap, join: DashLineJoin) {}
            func clipOutKeepouts() {}
            func clipOutNinebotKeepouts() {}
            func setShadow(blur: Double, color: DashColor) {}
            func clearShadow() {}
            func fillRect(rect: DashRect, color: DashColor) {}
            func fillPath(path: DashPath, color: DashColor) {}
            func strokePath(path: DashPath, color: DashColor, lineWidth: Double, cap: DashLineCap, join: DashLineJoin, dash: [Double]?) {}
            func fillCircle(cx: Double, cy: Double, radius: Double, color: DashColor) {}
            func drawLine(x1: Double, y1: Double, x2: Double, y2: Double, color: DashColor, width: Double, cap: DashLineCap) {}
            func drawArc(cx: Double, cy: Double, radius: Double, startDeg: Double, endDeg: Double, color: DashColor, lineWidth: Double, cap: DashLineCap) {}
            func drawPill(rect: DashRect, fill: DashColor, stroke: DashColor, radius: Double) {}
            func drawSolidCard(rect: DashRect, fill: DashColor, stroke: DashColor, radius: Double) {}
            func drawGlassCard(rect: DashRect) {}
            func fillLinearGradient(rect: DashRect, x1: Double, y1: Double, x2: Double, y2: Double, colors: [DashColor], locations: [Double]?) {}
            func drawRadialGlow(cx: Double, cy: Double, radius: Double, innerColor: DashColor, outerColor: DashColor) {}
            func drawRadialGradient(cx: Double, cy: Double, radius: Double, colors: [DashColor], locations: [Double]) {}
            func drawText(text: String, x: Double, y: Double, size: Double, weight: DashFontWeight, color: DashColor, align: DashTextAlign, monoDigits: Bool, glowColor: DashColor?, skew: Double, kern: Double, strokeColor: DashColor?, strokeWidthPercent: Double) {}
            func drawGradientText(text: String, x: Double, y: Double, size: Double, colors: [DashColor], glowColor: DashColor, skew: Double, align: DashTextAlign, kern: Double, horizontal: Bool) {}
            func drawImage(name: String, cx: Double, cy: Double, width: Double, height: Double, anchorX: Double, anchorY: Double, rotationDeg: Double, scaleX: Double, scaleY: Double, alpha: Double, additive: Bool) {}
        }

        // 1. Dynamic Navigation Mount / Collapse & Whole-Page Reflow on 5-inch
        let canvas5 = TopologyProbeCanvas(screen: .fiveInch)
        let fx = ReactiveThemeState()
        let pfx = PowerFXState()
        let t0 = Date(timeIntervalSinceReferenceDate: 20_000)

        let cruiseSnap = TelemetrySnapshot(
            speedKmh: 52.0, maxSpeedKmh: 68.0, avgSpeedKmh: 38.0, tripDistanceKm: 9.4,
            vehiclePowerWatts: 1680, peakPowerWatts: 2900, vehicleBatteryPercent: 82,
            vehicleBatteryVoltage: 78.2, bleConnected: true, timestamp: t0, navigation: nil
        )
        let ctxCruise = beginReactiveThemeFrame(themeKey: "blade", canvas: canvas5, state: fx, powerFX: pfx, s: cruiseSnap)
        let stageCruise = resolveResponsiveStage(ctx: ctxCruise, policy: .expandHeroWhenNoNav)
        XCTAssertFalse(stageCruise.navSlot.isVisible, "Navigation slot must collapse & hide when idle")
        XCTAssertGreaterThan(stageCruise.upperHeroSlot.rect.width, 560.0, "Hero slot must expand across unobstructed width when nav is hidden")

        var navSnap = cruiseSnap
        navSnap.timestamp = t0.addingTimeInterval(0.05)
        navSnap.navigation = CyclingNavigationEngine.makeDemoHUDState(elapsedSec: 12.0, speedKmh: 52.0, headingDegrees: 88.0)
        let ctxMid = beginReactiveThemeFrame(themeKey: "blade", canvas: canvas5, state: fx, powerFX: pfx, s: navSnap)
        let stageMid = resolveResponsiveStage(ctx: ctxMid, policy: .expandHeroWhenNoNav)
        XCTAssertGreaterThan(ctxMid.fx.navMix, 0.05)
        XCTAssertLessThan(ctxMid.fx.navMix, 0.95, "Navigation mount must animate smoothly, not snap in 1 frame")
        XCTAssertLessThan(stageMid.upperHeroSlot.rect.width, stageCruise.upperHeroSlot.rect.width)

        for step in 2...35 {
            navSnap.timestamp = t0.addingTimeInterval(0.05 * Double(step))
            _ = beginReactiveThemeFrame(themeKey: "blade", canvas: canvas5, state: fx, powerFX: pfx, s: navSnap)
        }
        let ctxFullNav = beginReactiveThemeFrame(themeKey: "blade", canvas: canvas5, state: fx, powerFX: pfx, s: navSnap)
        let stageFullNav = resolveResponsiveStage(ctx: ctxFullNav, policy: .expandHeroWhenNoNav)
        XCTAssertTrue(stageFullNav.navSlot.isVisible)
        XCTAssertEqual(DashScreenProfile.fiveInch.topInset, 44.0, accuracy: 0.01)
        XCTAssertEqual(DashScreenProfile.fiveInch.floatingKeepout, DashRect(x: 642.0, y: 44.0, width: 202.0, height: 216.0))
        XCTAssertEqual(NINEBOT_TOP_BAR, DashRect(x: 0.0, y: 0.0, width: 848.0, height: 44.0))
        XCTAssertEqual(NINEBOT_LEFT_NAV_BOX, DashRect(x: 4.0, y: 44.0, width: 202.0, height: 216.0))
        XCTAssertEqual(stageFullNav.navSlot.rect.x, 4.0, accuracy: 0.5)
        XCTAssertEqual(stageFullNav.navSlot.rect.y, 44.0, accuracy: 0.5)
        XCTAssertEqual(stageFullNav.navSlot.rect.width, 202.0, accuracy: 0.5)
        XCTAssertEqual(stageFullNav.navSlot.rect.height, 216.0, accuracy: 0.5)
        XCTAssertGreaterThan(stageFullNav.upperHeroSlot.rect.minX, stageFullNav.navSlot.rect.maxX)

        // 2. Future Vehicle Model with Top-Left Native Keepout + Bottom Dock -> Automatic Right-Side Nav Mirroring!
        let canvasTopLeft = TopologyProbeCanvas(screen: .topLeftKeepout)
        let ctxMirrored = beginReactiveThemeFrame(themeKey: "navhud", canvas: canvasTopLeft, state: fx, powerFX: pfx, s: navSnap)
        let stageMirrored = resolveResponsiveStage(ctx: ctxMirrored, policy: .swapUpperLeftWidget)
        XCTAssertFalse(stageMirrored.navDockedLeft, "Top-left vehicle keepout must automatically mirror navigation widget to top-right")
        XCTAssertGreaterThan(stageMirrored.navSlot.rect.minX, 680.0)
        XCTAssertEqual(stageMirrored.workRect.maxY, 540.0 - 34.0, accuracy: 0.01, "Bottom dock inset must lift lower slots automatically")

        // 3. Auto-Registry & Full Matrix Pixel Audit: All Registered Themes x Declared Screen Topologies x (Cruise + GPS-Only + Nav+TPMS)
        XCTAssertEqual(DashboardTheme.officialThemes.count, 16)
        XCTAssertEqual(
            DashboardTheme.allCases.count,
            DashboardTheme.officialThemes.count + DashboardTheme.communityThemes.count
        )
        for theme in DashboardTheme.allCases {
            XCTAssertFalse(theme.author.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty, "\(theme.rawValue) must declare author")
            XCTAssertGreaterThanOrEqual(theme.themeDescription.count, 10, "\(theme.rawValue) must declare gallery themeDescription")
            XCTAssertFalse(theme.compatibility.brands.isEmpty, "\(theme.rawValue) must declare compatible brands")
            XCTAssertFalse(theme.compatibility.screens.isEmpty, "\(theme.rawValue) must declare compatible screens")
            if let url = theme.authorURL {
                XCTAssertTrue(url.hasPrefix("https://github.com/"), "\(theme.rawValue) authorURL must be a GitHub URL")
            }
            if theme.compatibility.supportsAllBrands || theme.compatibility.supportsAllScreens || theme.compatibility.screens.count > 1 {
                XCTAssertTrue(theme.capabilities.isReactiveLayout, "\(theme.rawValue) must be reactive to claim multi-screen/cross-brand support")
            }
            XCTAssertTrue(theme.capabilities.supportsNavigation, "\(theme.rawValue) must support pluggable navigation")
            XCTAssertTrue(theme.capabilities.usesMapBackdrop, "\(theme.rawValue) must advertise map backdrop support")
            if theme.tier == .official {
                XCTAssertEqual(theme.isContinuousDynamic, theme == .warpTunnel || theme == .firefly || theme == .auroraChord || theme == .pureMap || theme == .gearShift || theme == .freedom)
            }
            XCTAssertLessThanOrEqual(theme.styleTags.count, 3, "\(theme.rawValue) may declare at most 3 style tags")
            XCTAssertEqual(Set(theme.styleTags).count, theme.styleTags.count, "\(theme.rawValue) styleTags must be unique")
            XCTAssertFalse(theme.primaryStyleLabel.isEmpty, "\(theme.rawValue) primaryStyleLabel must be non-empty")
        }
        for styleTag in ThemeStyleTag.allCases {
            XCTAssertTrue(
                DashboardTheme.allCases.contains { $0.styleTags.contains(styleTag) },
                "Every ThemeStyleTag (\(styleTag.rawValue)) must match at least one registered theme"
            )
        }
        XCTAssertEqual(DashboardTheme.pocketArcade.primaryStyleLabel, "像素")
        XCTAssertEqual(DashboardTheme.virtualCockpit.primaryStyleLabel, "机械")
        XCTAssertEqual(DashboardTheme.moon.primaryStyleLabel, "极简")
        XCTAssertEqual(DashboardTheme.navHud.primaryStyleLabel, "导航")
        XCTAssertEqual(DashboardTheme.warpTunnel.primaryStyleLabel, "科幻")
        XCTAssertEqual(DashboardTheme.firefly.primaryStyleLabel, "科幻")
        XCTAssertEqual(DashboardTheme.trackPro.primaryStyleLabel, "竞速")

        // Verify explicit brand & screen compatibility matching matrix (future-proofing Ninebot / ZEEHO / X-inch)
        let ninebot5Only = ThemeCompatibility(brands: [.ninebot], screens: [.fiveInch], supportsAllBrands: false, supportsAllScreens: false)
        XCTAssertTrue(DashScreenProfile.fiveInch.isCoveredBy(ninebot5Only))
        XCTAssertFalse(DashScreenProfile.fourThreeInch.isCoveredBy(ninebot5Only))
        XCTAssertFalse(DashScreenProfile.sevenInch.isCoveredBy(ninebot5Only))
        XCTAssertFalse(DashScreenProfile.cleanFullScreen.isCoveredBy(ninebot5Only))
        XCTAssertFalse(DashScreenProfile.topLeftKeepout.isCoveredBy(ninebot5Only))
        XCTAssertTrue(ninebot5Only.supports(model: .fiveInch))
        XCTAssertFalse(ninebot5Only.supports(model: .fourThreeInch))

        let zeeho7 = ThemeCompatibility(brands: [.zeeho], screens: [.sevenInch], supportsAllBrands: false, supportsAllScreens: false)
        XCTAssertTrue(DashScreenProfile.cleanFullScreen.isCoveredBy(zeeho7))
        XCTAssertFalse(DashScreenProfile.sevenInch.isCoveredBy(zeeho7))
        XCTAssertFalse(zeeho7.supports(model: .sevenInch))

        let gpsOnlySnap = TelemetrySnapshot(
            speedKmh: 44.0, maxSpeedKmh: 58.0, avgSpeedKmh: 31.0, tripDistanceKm: 6.2,
            longitudinalG: 0.28, telemetrySource: .gpsIMU, vehiclePowerWatts: nil,
            vehicleBatteryPercent: nil, vehicleBatteryVoltage: nil, batterySourceKind: .none,
            bleConnected: false, batteryLevel: 0.99, timestamp: t0, navigation: nil
        )
        navSnap.tirePressure = .samplePreview
        let renderer = DashboardRenderer()
        for theme in DashboardTheme.allCases {
            let coveredProfiles = DashScreenProfile.allPreviewProfiles.filter { $0.isCoveredBy(theme.compatibility) }
            XCTAssertFalse(coveredProfiles.isEmpty, "\(theme.rawValue) must cover at least one preview screen profile")
            for sp in coveredProfiles {
                let expectedW = Int(sp.width.rounded())
                let expectedH = Int(sp.height.rounded())
                for sample in [cruiseSnap, gpsOnlySnap, navSnap] {
                    let pb = try XCTUnwrap(renderer.renderPixelBuffer(snapshot: sample, theme: theme, screenProfile: sp, drawKeepoutGuides: false))
                    XCTAssertEqual(CVPixelBufferGetWidth(pb), expectedW)
                    XCTAssertEqual(CVPixelBufferGetHeight(pb), expectedH)

                    CVPixelBufferLockBaseAddress(pb, .readOnly)
                    defer { CVPixelBufferUnlockBaseAddress(pb, .readOnly) }
                    let base = try XCTUnwrap(CVPixelBufferGetBaseAddress(pb)).assumingMemoryBound(to: UInt8.self)
                    let bpr = CVPixelBufferGetBytesPerRow(pb)

                    // Spec v3.3: Static themes keep pure backdrop inside keepouts; continuousDynamic themes spread FX full-screen!
                    let refB = Int(base[0])
                    let refG = Int(base[1])
                    let refR = Int(base[2])
                    let hasKeepoutZones = sp.topInset > 0 || sp.bottomInset > 0 || sp.leftInset > 0 || sp.rightInset > 0 || sp.floatingKeepout != nil || !sp.extraKeepouts.isEmpty
                    if !theme.isContinuousDynamic && !theme.isLightAppearance && (sp.topInset > 0 || sp.leftInset > 0) {
                        XCTAssertEqual(refR + refG + refB, 0, "\(theme.rawValue) must paint pure black in keepouts")
                    }

                    var keepoutLeaks = 0
                    var keepoutLit = 0
                    let topLim = Int(sp.topInset.rounded())
                    let botStart = expectedH - Int(sp.bottomInset.rounded())
                    let leftLim = Int(sp.leftInset.rounded())
                    let rightStart = expectedW - Int(sp.rightInset.rounded())
                    for y in stride(from: 0, to: expectedH, by: 2) {
                        for x in stride(from: 0, to: expectedW, by: 2) {
                            let inTop = y < topLim
                            let inBot = y >= botStart && sp.bottomInset > 0
                            let inLeft = x < leftLim && sp.leftInset > 0
                            let inRight = x >= rightStart && sp.rightInset > 0
                            var inFloat = false
                            if let fk = sp.floatingKeepout {
                                inFloat = Double(x) >= fk.minX && Double(x) < fk.maxX && Double(y) >= fk.minY && Double(y) < fk.maxY
                            }
                            var inExtra = false
                            for ex in sp.extraKeepouts {
                                if Double(x) >= ex.minX && Double(x) < ex.maxX && Double(y) >= ex.minY && Double(y) < ex.maxY {
                                    inExtra = true
                                    break
                                }
                            }
                            guard inTop || inBot || inLeft || inRight || inFloat || inExtra else { continue }
                            let off = y * bpr + x * 4
                            let diff = abs(Int(base[off]) - refB) + abs(Int(base[off + 1]) - refG) + abs(Int(base[off + 2]) - refR)
                            if diff > 6 {
                                keepoutLeaks += 1
                            }
                            if Int(base[off]) + Int(base[off + 1]) + Int(base[off + 2]) > 10 {
                                keepoutLit += 1
                            }
                        }
                    }
                    if theme.isContinuousDynamic {
                        if hasKeepoutZones {
                            XCTAssertGreaterThan(keepoutLit, 0, "Dynamic theme \(theme.rawValue) must spread full-screen FX across keepouts on screen=\(sp.id)")
                        }
                    } else {
                        XCTAssertEqual(keepoutLeaks, 0, "Keepout leak (\(keepoutLeaks) px) in theme=\(theme.rawValue) screen=\(sp.id)")
                    }
                }
            }
        }
    }

    func testFactoryTPMSRealVehicleSentinelGuardsAndGen2TripSync() throws {
        // 1. Factory 10-byte TPMS (`0x04:0x8A` M5 P layout) decode
        XCTAssertNil(TirePressureReading.decode(Data([0, 0, 130, 120, 70, 65])))
        let emptyTp = try XCTUnwrap(TirePressureReading.decode(Data(repeating: 0, count: 10)))
        XCTAssertFalse(emptyTp.hasSamples)

        // b[2]=130 -> rear 2.6 bar, b[3]=120 -> front 2.4 bar, b[4]=70 -> rear 30°C, b[5]=65 -> front 25°C
        let rawTp = Data([0x01, 0x00, 130, 120, 70, 65, 0x00, 0x00, 0x00, 0x00])
        let tp = try XCTUnwrap(TirePressureReading.decode(rawTp))
        XCTAssertTrue(tp.hasSamples)
        XCTAssertEqual(tp.frontPressureBar ?? -1, 2.4, accuracy: 0.001)
        XCTAssertEqual(tp.rearPressureBar ?? -1, 2.6, accuracy: 0.001)
        XCTAssertEqual(tp.frontTemperatureC ?? -1, 25.0, accuracy: 0.001)
        XCTAssertEqual(tp.rearTemperatureC ?? -1, 30.0, accuracy: 0.001)

        // 2. Real-vehicle sentinel rejection (`0xFFFF`, `0xB5 > 100`, `0x26 > 3000`) & 1-byte battery
        var veh = VehicleBLETelemetry()
        let ffff = Data([0xFF, 0xFF])
        XCTAssertFalse(veh.applyDecodedPayload(ffff, for: .remainingRange, uptime: 10.0))
        XCTAssertFalse(veh.applyDecodedPayload(ffff, for: .estimatedRange, uptime: 10.0))
        XCTAssertFalse(veh.applyDecodedPayload(ffff, for: .tripDistance, uptime: 10.0))
        XCTAssertFalse(veh.applyDecodedPayload(ffff, for: .tripDuration, uptime: 10.0))
        XCTAssertFalse(veh.applyDecodedPayload(Data([0xBB, 0x0B]), for: .speed, uptime: 10.0)) // 3003 > 3000
        XCTAssertFalse(veh.applyDecodedPayload(Data([0xFF, 0x00]), for: .battery, uptime: 10.0)) // 255 > 100
        XCTAssertTrue(veh.applyDecodedPayload(Data([88]), for: .battery, uptime: 10.0))
        XCTAssertEqual(veh.batteryPercent, 88)

        // Range mode preference (`standard` 0x25 vs `precise` 0xAF)
        XCTAssertTrue(veh.applyDecodedPayload(Data([0xFC, 0x01]), for: .remainingRange, uptime: 10.0)) // 50.8 km
        XCTAssertTrue(veh.applyDecodedPayload(Data([0xAC, 0x01]), for: .estimatedRange, uptime: 10.0)) // 42.8 km
        XCTAssertEqual(veh.preferredRangeKm(mode: .standard) ?? -1, 50.8, accuracy: 0.01)
        XCTAssertEqual(veh.preferredRangeKm(mode: .precise) ?? -1, 42.8, accuracy: 0.01)

        // 3. Gen2 trip distance (`0xB9`) & running time (`0xBA`) + TPMS sync even when `preferNinebotBLE == false`!
        XCTAssertTrue(veh.applyDecodedPayload(Data([186, 0]), for: .tripDistance, uptime: 10.0)) // 18.6 km
        XCTAssertTrue(veh.applyDecodedPayload(Data([0x8C, 0x05]), for: .tripDuration, uptime: 10.0)) // 1420 s
        XCTAssertTrue(veh.applyDecodedPayload(rawTp, for: .tirePressure, uptime: 10.0))
        XCTAssertTrue(veh.applyDecodedPayload(Data([0xFA, 0x00]), for: .speed, uptime: 10.0)) // 25.0 km/h

        var hist: [Double] = []
        var lastH: TimeInterval = 0
        let baseGps = TelemetrySnapshot(
            speedKmh: 31.5, tripDistanceKm: 4.2, tripDurationSec: 320,
            telemetrySource: .gpsIMU
        )
        let merged = TelemetrySourceArbiter.merge(
            baseGpsSnapshot: baseGps,
            nowUptime: 12.0,
            preferNinebotBLE: false,
            ninebotConnected: true,
            ninebotTelemetry: veh,
            ninebotSpeedHz: 4.5,
            ninebotRangeMode: .precise,
            controllerEnabled: false,
            useControllerSpeed: false,
            controllerConnected: false,
            controllerTelemetry: ExternalControllerTelemetry(),
            controllerSpeedHz: 0,
            speedHistory: &hist,
            lastHistoryUptime: &lastH
        )
        XCTAssertEqual(merged.snapshot.telemetrySource, .gpsIMU, "GPS speed preference must be respected")
        XCTAssertEqual(merged.snapshot.speedKmh, 31.5, accuracy: 0.01)
        XCTAssertEqual(merged.snapshot.vehicleRangeKm ?? -1, 42.8, accuracy: 0.01)
        XCTAssertEqual(merged.snapshot.displayedTripDistanceKm, 18.6, accuracy: 0.01)
        XCTAssertEqual(merged.snapshot.displayedTripDurationSec, 1420.0, accuracy: 0.01)
        XCTAssertTrue(merged.snapshot.usesVehicleTripDistance)
        XCTAssertTrue(merged.snapshot.usesVehicleRunningTime)
        XCTAssertEqual(merged.snapshot.tirePressure.frontPressureBar ?? -1, 2.4, accuracy: 0.001)
        XCTAssertEqual(merged.snapshot.tirePressure.rearPressureBar ?? -1, 2.6, accuracy: 0.001)

        // Freshness expiry (> 15s for Gen2 trip, > 75s for TPMS) cleanly falls back to local GPS trip
        let expiredMerge = TelemetrySourceArbiter.merge(
            baseGpsSnapshot: baseGps,
            nowUptime: 90.0,
            preferNinebotBLE: false,
            ninebotConnected: true,
            ninebotTelemetry: veh,
            ninebotSpeedHz: 0,
            ninebotRangeMode: .precise,
            controllerEnabled: false,
            useControllerSpeed: false,
            controllerConnected: false,
            controllerTelemetry: ExternalControllerTelemetry(),
            controllerSpeedHz: 0,
            speedHistory: &hist,
            lastHistoryUptime: &lastH
        )
        XCTAssertEqual(expiredMerge.snapshot.displayedTripDistanceKm, 4.2, accuracy: 0.01)
        XCTAssertEqual(expiredMerge.snapshot.displayedTripDurationSec, 320.0, accuracy: 0.01)
        XCTAssertFalse(expiredMerge.snapshot.tirePressure.hasSamples)
    }

    func testSpecV32FramelessClusterZeroWebCardsAndCompactTPMSSizing() throws {
        final class SpecV32AuditCanvas: DashCanvas {
            var screen: DashScreenProfile = .fiveInch
            var solidCards = 0
            var glassCards = 0
            var borderedPills = 0
            var tpmsSizes: [Double] = []
            var texts: [String] = []
            var clipStack: [Bool] = [false]
            var scaleYStack: [Double] = [1.0]
            var measureScaledTPMS = false
            var unclippedTexts: [String] = []
            var lastSpeedX: Double = -1.0
            var lastSpeedSize: Double = 0.0

            func reset() {
                solidCards = 0
                glassCards = 0
                borderedPills = 0
                tpmsSizes.removeAll()
                texts.removeAll()
                clipStack = [false]
                scaleYStack = [1.0]
                unclippedTexts.removeAll()
                lastSpeedX = -1.0
                lastSpeedSize = 0.0
            }
            func save() {
                clipStack.append(clipStack.last ?? false)
                scaleYStack.append(scaleYStack.last ?? 1.0)
            }
            func restore() {
                if clipStack.count > 1 {
                    clipStack.removeLast()
                    scaleYStack.removeLast()
                }
            }
            func translate(dx: Double, dy: Double) {}
            func scale(sx: Double, sy: Double) {
                scaleYStack[scaleYStack.count - 1] *= sy
            }
            func clipRect(rect: DashRect) {}
            func clipPath(path: DashPath, evenOdd: Bool) {}
            func clipStrokedPath(path: DashPath, lineWidth: Double, cap: DashLineCap, join: DashLineJoin) {}
            func clipOutKeepouts() {
                clipStack[clipStack.count - 1] = true
            }
            func setShadow(blur: Double, color: DashColor) {}
            func clearShadow() {}
            func fillRect(rect: DashRect, color: DashColor) {}
            func fillPath(path: DashPath, color: DashColor) {}
            func strokePath(path: DashPath, color: DashColor, lineWidth: Double, cap: DashLineCap, join: DashLineJoin, dash: [Double]?) {}
            func fillCircle(cx: Double, cy: Double, radius: Double, color: DashColor) {}
            func drawLine(x1: Double, y1: Double, x2: Double, y2: Double, color: DashColor, width: Double, cap: DashLineCap) {}
            func drawArc(cx: Double, cy: Double, radius: Double, startDeg: Double, endDeg: Double, color: DashColor, lineWidth: Double, cap: DashLineCap) {}
            func drawPill(rect: DashRect, fill: DashColor, stroke: DashColor, radius: Double) {
                if fill != stroke {
                    borderedPills += 1
                }
            }
            func drawSolidCard(rect: DashRect, fill: DashColor, stroke: DashColor, radius: Double) {
                solidCards += 1
            }
            func drawGlassCard(rect: DashRect) {
                glassCards += 1
            }
            func fillLinearGradient(rect: DashRect, x1: Double, y1: Double, x2: Double, y2: Double, colors: [DashColor], locations: [Double]?) {}
            func drawRadialGlow(cx: Double, cy: Double, radius: Double, innerColor: DashColor, outerColor: DashColor) {}
            func drawRadialGradient(cx: Double, cy: Double, radius: Double, colors: [DashColor], locations: [Double]) {}
            func drawText(text: String, x: Double, y: Double, size: Double, weight: DashFontWeight, color: DashColor, align: DashTextAlign, monoDigits: Bool, glowColor: DashColor?, skew: Double, kern: Double, strokeColor: DashColor?, strokeWidthPercent: Double) {
                texts.append(text)
                if !(clipStack.last ?? false) {
                    unclippedTexts.append(text)
                }
                if text == "2.4" || text == "2.6" {
                    tpmsSizes.append(measureScaledTPMS ? size * (scaleYStack.last ?? 1.0) : size)
                }
                if text == "52" {
                    lastSpeedX = x
                    lastSpeedSize = size
                }
            }
            func drawGradientText(text: String, x: Double, y: Double, size: Double, colors: [DashColor], glowColor: DashColor, skew: Double, align: DashTextAlign, kern: Double, horizontal: Bool) {
                texts.append(text)
                if !(clipStack.last ?? false) {
                    unclippedTexts.append(text)
                }
            }
            func drawImage(name: String, cx: Double, cy: Double, width: Double, height: Double, anchorX: Double, anchorY: Double, rotationDeg: Double, scaleX: Double, scaleY: Double, alpha: Double, additive: Bool) {}
        }

        let canvas = SpecV32AuditCanvas()
        let snap = TelemetrySnapshot(
            speedKmh: 52.0, maxSpeedKmh: 68.4, avgSpeedKmh: 34.2, tripDistanceKm: 12.6,
            telemetrySource: .vehicleBLE, vehiclePowerWatts: 1350, peakPowerWatts: 3100,
            vehicleBatteryPercent: 84, vehicleBatteryVoltage: 78.6, vehicleRangeKm: 56.0,
            bleConnected: true,
            navigation: CyclingNavigationEngine.makeDemoHUDState(elapsedSec: 10.0, speedKmh: 52.0, headingDegrees: 95.0),
            tirePressure: .samplePreview
        )
        for theme in DashboardTheme.allCases {
            canvas.reset()
            // SIX STARS authors text in a 1024×600 grid and scales it to the physical 5-inch canvas.
            canvas.measureScaledTPMS = theme == .sixStars
            dispatchRegisteredTheme(theme: theme, canvas: canvas, powerFX: PowerFXState(), reactiveFX: ReactiveThemeState(), snapshot: snap)
            XCTAssertEqual(canvas.solidCards, 0, "\(theme.rawValue) must not draw web-style solidCards in Spec v3.3")
            XCTAssertEqual(canvas.glassCards, 0, "\(theme.rawValue) must not draw web-style glassCards in Spec v3.3")
            XCTAssertEqual(canvas.borderedPills, 0, "\(theme.rawValue) must not draw bordered pills in Spec v3.3")
            XCTAssertTrue(canvas.unclippedTexts.isEmpty, "\(theme.rawValue) must draw all readable text inside clipOutKeepouts() (unclipped: \(canvas.unclippedTexts))")
            XCTAssertFalse(
                canvas.texts.contains { $0.lowercased() == "bar" || $0.lowercased().contains(" bar") || $0.lowercased().hasSuffix("bar") },
                "\(theme.rawValue) must omit all 'bar' units from TPMS per Spec v3.3 (texts: \(canvas.texts))"
            )
            XCTAssertEqual(canvas.tpmsSizes.count, 2, "\(theme.rawValue) must render F/R 2.4 & 2.6 TPMS")
            for sz in canvas.tpmsSizes {
                XCTAssertGreaterThanOrEqual(sz, 16.0, "\(theme.rawValue) TPMS font size (\(sz)pt) must be enlarged (>= 16pt) per Spec v3.3")
                XCTAssertLessThanOrEqual(sz, 19.0, "\(theme.rawValue) TPMS font size (\(sz)pt) must stay subordinate (<= 19pt) per Spec v3.3")
            }
            if theme == .lightDots {
                // LightDots stays dead-center (x=424 on 848x480) with enlarged speed even when navigation is active
                XCTAssertEqual(canvas.lastSpeedX, 424.0, accuracy: 0.5)
                XCTAssertGreaterThanOrEqual(canvas.lastSpeedSize, 128.0)
                var noNavSnap = snap
                noNavSnap.navigation = nil
                canvas.reset()
                dispatchRegisteredTheme(theme: .lightDots, canvas: canvas, powerFX: PowerFXState(), reactiveFX: ReactiveThemeState(), snapshot: noNavSnap)
                XCTAssertEqual(canvas.lastSpeedX, 424.0, accuracy: 0.5)
                XCTAssertGreaterThanOrEqual(canvas.lastSpeedSize, 128.0)
            }
            if theme == .pureMap {
                XCTAssertLessThan(canvas.lastSpeedX, 60.0)
                XCTAssertGreaterThanOrEqual(canvas.lastSpeedSize, 90.0)
                var noNavSnap = snap
                noNavSnap.navigation = nil
                canvas.reset()
                dispatchRegisteredTheme(theme: .pureMap, canvas: canvas, powerFX: PowerFXState(), reactiveFX: ReactiveThemeState(), snapshot: noNavSnap)
                XCTAssertLessThan(canvas.lastSpeedX, 60.0)
                XCTAssertGreaterThanOrEqual(canvas.lastSpeedSize, 90.0)
            }
        }
    }

    func testFireflyThemeLive2DAnimationDualModeAndIdleCadence() throws {
        let renderer = DashboardRenderer()
        let baseDate = Date(timeIntervalSinceReferenceDate: 1000.0)

        var jpegSizes: [Int] = []
        for step in 0..<20 {
            let t = baseDate.addingTimeInterval(Double(step) * 0.18)
            let spd = Double(step) * 3.5
            let snap = TelemetrySnapshot(
                speedKmh: spd,
                maxSpeedKmh: max(spd, 60.0),
                avgSpeedKmh: 38.5,
                tripDistanceKm: 12.4 + Double(step) * 0.02,
                tripDurationSec: 900.0 + Double(step) * 0.18,
                altitudeMeters: 52.0,
                headingDegrees: 145.0,
                gpsAccuracyMeters: 3.0,
                hasGPSFix: true,
                longitudinalG: step < 10 ? 0.45 : -0.35,
                telemetrySource: .vehicleBLE,
                vehiclePowerWatts: step < 10 ? 2600.0 : -520.0,
                peakPowerWatts: 3200.0,
                peakRegenWatts: -720.0,
                vehicleBatteryPercent: 80,
                vehicleRangeKm: 56.0,
                vehicleMainPowerOn: true,
                bleConnected: true,
                batteryLevel: 0.85,
                speedHistory: [12, 24, 38, 48, spd],
                timestamp: t,
                isSimulated: false,
                dashboardConnected: true,
                maxScaleKmh: 80
            )
            let pb = try XCTUnwrap(renderer.renderPixelBuffer(snapshot: snap, theme: .firefly))
            let cg = try XCTUnwrap(renderer.makeCGImage(from: pb))
            let jpg = try XCTUnwrap(renderer.encodeJPEG(from: cg, quality: 0.85))
            XCTAssertGreaterThan(jpg.count, 20_000)
            jpegSizes.append(jpg.count)
        }
        XCTAssertGreaterThan(Set(jpegSizes).count, 5, "Live2D motion & SAM awakening must produce distinct animated frames")

        // Continuous dynamic theme keeps smooth ~12.5 FPS idle cadence when parked
        let gate = DashboardFrameGate(idleKeepaliveInterval: 0.5)
        let idleSnap = TelemetrySnapshot(speedKmh: 0, longitudinalG: 0.01, vehiclePowerWatts: 0, isSimulated: false)
        XCTAssertTrue(gate.shouldSend(snapshot: idleSnap, theme: .firefly, uptime: 10.0))
        XCTAssertFalse(gate.shouldSend(snapshot: idleSnap, theme: .firefly, uptime: 10.04))
        XCTAssertTrue(gate.shouldSend(snapshot: idleSnap, theme: .firefly, uptime: 10.09))
    }

    func testDiagnosticLogDefaultRedactionAndOptOut() {
        let store = DiagnosticLogStore()
        XCTAssertTrue(store.isRedactionEnabled)

        store.append("正在连接九号 BLE：SN=N3GTC2345A1234 · 密钥=ab••cd · 协议=V2(0x5B/0x5D)", category: "BLE")
        store.append("扫描命中目标车辆 N3GTC2345A1234 (RSSI=-62 dBm, AA:BB:CC:DD:EE:FF)，正在建链…", category: "BLE")
        store.append("高德骑行规划成功：望京SOHO T1 | 总距=3200m | 耗时=620s | 分段=8", category: "NAV")
        store.append("检测到偏航，自动重新规划至「我家小区东门」", category: "NAV")
        store.append("已到达终点「我家小区东门」，已自动停止导航", category: "NAV")
        store.append("暗黑街道底图加载降级（cell=15_26982_12415, code=timeout）", category: "NAV")
        store.append("小哈锂电广播更新：HBB1000000001SOC046 -> 46% (RSSI=-65 dBm)", category: "BAT")
        store.append("外设 UUID=550E8400-E29B-41D4-A716-446655440000 | NUS=6E400001-B5A3-F393-E0A9-E50E24DCCA9E | SIG=0000FFE0-0000-1000-8000-00805F9B34FB", category: "BLE")
        store.append("极核仪表报告 HUName=ZEEHO_AE8_998877 | P2P=DIRECT-AB-Ninebot1234 | api_key=a1b2c3d4e5f6g7h8 | lat=39.904211, lon=116.407394", category: "SYS")

        let report = store.buildExportText(metadata: [
            ("本机 Wi-Fi (en0)", "192.168.31.108"),
            ("全部活跃 IPv4", "en0=192.168.31.108, pdp_ip0=223.104.55.12"),
            ("九号目标 IP", "192.168.49.1 (UDP 5012/5013)"),
            ("蓝牙只读遥测", "已连接 | SN=N3GTC2345A1234 | 读成功=10/失败=0")
        ])

        // Header declares default redaction enabled
        XCTAssertTrue(report.contains("隐私脱敏: 已开启"))

        // Sensitive values must NOT leak
        XCTAssertFalse(report.contains("N3GTC2345A1234"))
        XCTAssertFalse(report.contains("AA:BB:CC:DD:EE:FF"))
        XCTAssertFalse(report.contains("望京SOHO"))
        XCTAssertFalse(report.contains("我家小区东门"))
        XCTAssertFalse(report.contains("15_26982_12415"))
        XCTAssertFalse(report.contains("HBB1000000001SOC046"))
        XCTAssertFalse(report.contains("550E8400-E29B-41D4-A716-446655440000"))
        XCTAssertFalse(report.contains("ZEEHO_AE8_998877"))
        XCTAssertFalse(report.contains("a1b2c3d4e5f6g7h8"))
        XCTAssertFalse(report.contains("39.904211"))
        XCTAssertFalse(report.contains("192.168.31.108"))
        XCTAssertFalse(report.contains("223.104.55.12"))

        // Diagnostic utility must remain intact
        XCTAssertTrue(report.contains("SN=N3G***34"))
        XCTAssertTrue(report.contains("AA:BB:**:**:**:FF"))
        XCTAssertTrue(report.contains("高德骑行规划成功：<已脱敏目的地> | 总距=3200m"))
        XCTAssertTrue(report.contains("cell=15_*_*"))
        XCTAssertTrue(report.contains("6E400001-B5A3-F393-E0A9-E50E24DCCA9E"))
        XCTAssertTrue(report.contains("0000FFE0-0000-1000-8000-00805F9B34FB"))
        XCTAssertTrue(report.contains("192.168.31.*"))
        XCTAssertTrue(report.contains("223.*.*.*"))
        XCTAssertTrue(report.contains("192.168.49.1"))

        // Idempotency
        XCTAssertEqual(DiagnosticLogSanitizer.redact(report), report)

        // Opt-out returns raw text when explicitly disabled
        let rawReport = store.buildExportText(
            metadata: [("蓝牙只读遥测", "SN=N3GTC2345A1234")],
            redacted: false
        )
        XCTAssertTrue(rawReport.contains("隐私脱敏: 未开启"))
        XCTAssertTrue(rawReport.contains("N3GTC2345A1234"))
        XCTAssertTrue(rawReport.contains("AA:BB:CC:DD:EE:FF"))
    }

    func testFourThreeInchHeartbeatGatePolicy() {
        // 1. Reply validation: requires matching unconsumed sentAt, monotonic order, and < 4.0s age
        XCTAssertFalse(NinebotStreamer.isValidFourThreeHeartbeatReply(sentAt: nil, lastAcceptedSentAt: -.infinity, now: 10.0))
        XCTAssertFalse(NinebotStreamer.isValidFourThreeHeartbeatReply(sentAt: .nan, lastAcceptedSentAt: -.infinity, now: 10.0))
        XCTAssertTrue(NinebotStreamer.isValidFourThreeHeartbeatReply(sentAt: 10.0, lastAcceptedSentAt: -.infinity, now: 10.02))
        // Stale reply (>= 4.0s old) must be rejected
        XCTAssertFalse(NinebotStreamer.isValidFourThreeHeartbeatReply(sentAt: 10.0, lastAcceptedSentAt: -.infinity, now: 14.0))
        XCTAssertFalse(NinebotStreamer.isValidFourThreeHeartbeatReply(sentAt: 10.0, lastAcceptedSentAt: -.infinity, now: 14.5))
        // Out-of-order older probe reply must be rejected after a newer probe was accepted
        XCTAssertFalse(NinebotStreamer.isValidFourThreeHeartbeatReply(sentAt: 10.0, lastAcceptedSentAt: 11.0, now: 11.05))
        // Fresh newer probe accepted cleanly
        XCTAssertTrue(NinebotStreamer.isValidFourThreeHeartbeatReply(sentAt: 12.0, lastAcceptedSentAt: 11.0, now: 12.03))

        // 2. Video frame gate: blocks before first reply, allows within 4.0s, pauses at >= 4.0s or on model mismatch
        XCTAssertFalse(NinebotStreamer.canSendFourThreeJpegFrame(lastHeartbeatReply: nil, now: 10.0, unsupportedDashboardDetected: false))
        XCTAssertTrue(NinebotStreamer.canSendFourThreeJpegFrame(lastHeartbeatReply: 10.0, now: 10.5, unsupportedDashboardDetected: false))
        XCTAssertTrue(NinebotStreamer.canSendFourThreeJpegFrame(lastHeartbeatReply: 10.0, now: 13.99, unsupportedDashboardDetected: false))
        XCTAssertFalse(NinebotStreamer.canSendFourThreeJpegFrame(lastHeartbeatReply: 10.0, now: 14.0, unsupportedDashboardDetected: false))
        XCTAssertFalse(NinebotStreamer.canSendFourThreeJpegFrame(lastHeartbeatReply: 10.0, now: 10.5, unsupportedDashboardDetected: true))

        // 3. Conditional 72B BYE: only sent while heartbeat session is live
        XCTAssertFalse(NinebotStreamer.shouldSendFourThreeBye(lastHeartbeatReply: nil, now: 10.0))
        XCTAssertTrue(NinebotStreamer.shouldSendFourThreeBye(lastHeartbeatReply: 10.0, now: 12.5))
        XCTAssertFalse(NinebotStreamer.shouldSendFourThreeBye(lastHeartbeatReply: 10.0, now: 14.0))
    }

    func testFourThreeInchLoopbackWaitsForValidHeartbeatBeforeSendingJPEG() throws {
        func bindLoopbackUDP() throws -> (fd: Int32, port: UInt16) {
            let fd = Darwin.socket(AF_INET, SOCK_DGRAM, 0)
            XCTAssertGreaterThanOrEqual(fd, 0)
            var addr = sockaddr_in()
            addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
            addr.sin_family = sa_family_t(AF_INET)
            addr.sin_port = 0
            addr.sin_addr.s_addr = inet_addr("127.0.0.1")
            var len = socklen_t(MemoryLayout<sockaddr_in>.size)
            let rc = withUnsafeMutablePointer(to: &addr) { ptr -> Int32 in
                ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sa in
                    guard Darwin.bind(fd, sa, len) == 0 else { return -1 }
                    return Darwin.getsockname(fd, sa, &len)
                }
            }
            XCTAssertEqual(rc, 0)
            return (fd, UInt16(bigEndian: addr.sin_port))
        }

        func pollRecv(_ fd: Int32, timeoutMs: Int32) -> (Data, sockaddr_in)? {
            var pfd = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
            guard Darwin.poll(&pfd, 1, timeoutMs) > 0, (pfd.revents & Int16(POLLIN)) != 0 else { return nil }
            var buf = [UInt8](repeating: 0, count: 2048)
            var peer = sockaddr_in()
            var peerLen = socklen_t(MemoryLayout<sockaddr_in>.size)
            let n = withUnsafeMutablePointer(to: &peer) { ptr in
                ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sa in
                    Darwin.recvfrom(fd, &buf, buf.count, 0, sa, &peerLen)
                }
            }
            guard n > 0 else { return nil }
            return (Data(buf.prefix(n)), peer)
        }

        func replyTo(_ fd: Int32, peer: sockaddr_in, payload: Data) {
            var target = peer
            let len = socklen_t(MemoryLayout<sockaddr_in>.size)
            _ = withUnsafePointer(to: &target) { ptr in
                ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sa in
                    payload.withUnsafeBytes { raw in
                        Darwin.sendto(fd, raw.baseAddress, raw.count, 0, sa, len)
                    }
                }
            }
        }

        let controlMock = try bindLoopbackUDP()
        let videoMock = try bindLoopbackUDP()
        defer {
            Darwin.close(controlMock.fd)
            Darwin.close(videoMock.fd)
        }

        let renderer = DashboardRenderer()
        let pb = try XCTUnwrap(renderer.renderPixelBuffer(
            snapshot: TelemetrySnapshot(speedKmh: 28.0),
            theme: .cyberSport,
            screenProfile: .fourThreeInch
        ))

        let streamer = NinebotStreamer()
        defer { streamer.stop() }
        streamer.start(
            targetIP: "127.0.0.1",
            localIP: "127.0.0.1",
            model: .fourThreeInch,
            fps: 10,
            videoPort: videoMock.port,
            controlPort: controlMock.port
        )

        // 1. Receive initial 16-byte 4.3-inch "mpv" heartbeat (counter=0)
        let hbRecv = try XCTUnwrap(pollRecv(controlMock.fd, timeoutMs: 1500), "Expected initial 4.3-inch heartbeat")
        XCTAssertEqual(hbRecv.0, NinebotJPEGPacketizer.makeHeartbeat(counter: 0))

        // 2. Submit frames BEFORE any heartbeat reply -> MUST send 0 video datagrams
        streamer.submitFrame(pb)
        XCTAssertNil(pollRecv(videoMock.fd, timeoutMs: 250), "Must not transmit 4.3-inch JPEG frames before valid heartbeat reply")
        XCTAssertEqual(streamer.stats.framesSent, 0)

        // 3. Send an unmatched counter=99 reply -> MUST still stay gated and send 0 frames
        var bogusPong = [UInt8](NinebotPacketizer.makeHeartbeat(counter: 99))
        bogusPong[7] = 0x01
        replyTo(controlMock.fd, peer: hbRecv.1, payload: Data(bogusPong))
        usleep(80_000)
        streamer.submitFrame(pb)
        XCTAssertNil(pollRecv(videoMock.fd, timeoutMs: 200), "Unmatched heartbeat counter must not unlock 4.3-inch JPEG output")
        XCTAssertEqual(streamer.stats.framesSent, 0)

        // 4. Send valid 20-byte pong matching counter=0 -> gate unlocks and JPEG frame arrives cleanly
        var validPong = [UInt8](NinebotPacketizer.makeHeartbeat(counter: 0))
        validPong[7] = 0x01
        replyTo(controlMock.fd, peer: hbRecv.1, payload: Data(validPong))

        let connectDeadline = ProcessInfo.processInfo.systemUptime + 1.5
        while !streamer.stats.isConnected && ProcessInfo.processInfo.systemUptime < connectDeadline {
            usleep(15_000)
        }
        XCTAssertTrue(streamer.stats.isConnected, "Expected 4.3-inch streamer to become connected after valid counter=0 pong")

        streamer.submitFrame(pb)
        var reassembledJPEG = Data()
        var packetCount = 0
        let videoDeadline = ProcessInfo.processInfo.systemUptime + 1.5
        while ProcessInfo.processInfo.systemUptime < videoDeadline {
            guard let pkt = pollRecv(videoMock.fd, timeoutMs: 200)?.0 else {
                if packetCount > 0 { break }
                continue
            }
            XCTAssertGreaterThan(pkt.count, NinebotJPEGPacketizer.headerSize)
            XCTAssertEqual(pkt[0], 0x90)
            reassembledJPEG.append(pkt.dropFirst(NinebotJPEGPacketizer.headerSize))
            packetCount += 1
            if (pkt[1] & 0x80) != 0 { break }
        }
        XCTAssertGreaterThan(packetCount, 0, "Expected fragmented 4.3-inch JPEG packets after valid heartbeat reply")
        XCTAssertGreaterThanOrEqual(reassembledJPEG.count, 4)
        XCTAssertEqual(reassembledJPEG[0], 0xFF)
        XCTAssertEqual(reassembledJPEG[1], 0xD8)
        XCTAssertEqual(reassembledJPEG[reassembledJPEG.count - 2], 0xFF)
        XCTAssertEqual(reassembledJPEG[reassembledJPEG.count - 1], 0xD9)

        // Drain any periodic heartbeat on controlMock before stopping
        while pollRecv(controlMock.fd, timeoutMs: 10) != nil {}

        // 5. Clean stop while connected MUST send 72-byte RTCP SR+BYE
        streamer.stop()
        var receivedBye = false
        let byeDeadline = ProcessInfo.processInfo.systemUptime + 1.5
        while ProcessInfo.processInfo.systemUptime < byeDeadline {
            if let pkt = pollRecv(controlMock.fd, timeoutMs: 200)?.0, pkt.count == 72, pkt[0] == 0x80, pkt[1] == 200 {
                receivedBye = true
                break
            }
        }
        XCTAssertTrue(receivedBye, "Expected 72-byte RTCP SR+BYE when stopping a connected 4.3-inch session")

        // 6. Second session stopped WITHOUT any heartbeat reply MUST NOT send 72-byte BYE
        streamer.start(
            targetIP: "127.0.0.1",
            localIP: "127.0.0.1",
            model: .fourThreeInch,
            fps: 10,
            videoPort: videoMock.port,
            controlPort: controlMock.port
        )
        _ = try XCTUnwrap(pollRecv(controlMock.fd, timeoutMs: 1500))
        streamer.stop()
        var unexpectedBye = false
        let silentDeadline = ProcessInfo.processInfo.systemUptime + 0.35
        while ProcessInfo.processInfo.systemUptime < silentDeadline {
            if let pkt = pollRecv(controlMock.fd, timeoutMs: 100)?.0, pkt.count == 72, pkt[0] == 0x80, pkt[1] == 200 {
                unexpectedBye = true
                break
            }
        }
        XCTAssertFalse(unexpectedBye, "Must not send 72-byte RTCP SR+BYE when 4.3-inch dashboard never acknowledged heartbeat")
    }

    // MARK: - Dual-Mode Nitro Boost (`DIS 0x01:0x5E` + Cross-Power Algorithmic + Frameless Shuttle Overlay)

    func testFactoryNosRegisterDecodingAndFreshness() {
        XCTAssertEqual(NinebotVehicleProfile.defaultTwoWheeler.nosReg, NinebotRegisterSpec(board: 0x01, register: 0x5E))
        XCTAssertEqual(NinebotVehicleProfile.scooterGT3.nosReg, NinebotRegisterSpec(board: 0x01, register: 0x5E))

        var tel = VehicleBLETelemetry()
        XCTAssertTrue(tel.applyDecodedPayload(Data([85, 1]), for: .nos, uptime: 100.0))
        XCTAssertEqual(tel.nosPercent, 85)
        XCTAssertEqual(tel.nosOpen, true)
        XCTAssertEqual(tel.lastNosUpdatedUptime ?? -1, 100.0, accuracy: 1e-6)

        // Fresh at +5.5s, stale beyond 6.0s
        XCTAssertEqual(tel.freshReadings(at: 105.5).nosPercent, 85)
        XCTAssertEqual(tel.freshReadings(at: 105.5).nosOpen, true)
        XCTAssertNil(tel.freshReadings(at: 106.5).nosPercent)
        XCTAssertNil(tel.freshReadings(at: 106.5).nosOpen)

        // Non-NOS vehicle returning [0, 0]
        XCTAssertTrue(tel.applyDecodedPayload(Data([0, 0]), for: .nos, uptime: 108.0))
        XCTAssertEqual(tel.nosPercent, 0)
        XCTAssertEqual(tel.nosOpen, false)

        // Invalid payloads rejected cleanly
        XCTAssertFalse(tel.applyDecodedPayload(Data([0xFF, 0xFF]), for: .nos, uptime: 109.0))
        XCTAssertFalse(tel.applyDecodedPayload(Data([101, 1]), for: .nos, uptime: 109.0))
        XCTAssertFalse(tel.applyDecodedPayload(Data([80, 2]), for: .nos, uptime: 109.0))
        XCTAssertFalse(tel.applyDecodedPayload(Data([80]), for: .nos, uptime: 109.0))
    }

    func testFactoryNitroOfficialEMADecayAndSafetyCutoffs() {
        let defaultCfg = NitroBoostConfig.default
        XCTAssertFalse(defaultCfg.enabled)
        XCTAssertEqual(defaultCfg.mode, .auto)
        XCTAssertEqual(defaultCfg.sensitivity, .standard)
        XCTAssertTrue(defaultCfg.algorithmCooldownEnabled)

        let cfg = NitroBoostConfig(enabled: true)
        let engine = NitroBoostEngine()

        // 0. Default disabled config stays strictly inactive even on hard pull
        let disabledRead = engine.step(
            config: defaultCfg, dt: 1.0 / 30.0, speedKmh: 48.0, vehiclePowerWatts: 2900, longitudinalG: 0.40,
            batteryNominalVoltage: 72, batteryVoltageVolts: 75.5, bleConnected: true,
            factoryNosPercent: 90, factoryNosOpen: true, factoryNosUpdatedUptime: 9.5, isSimulated: false
        )
        XCTAssertFalse(disabledRead.isEnabled)
        XCTAssertFalse(disabledRead.isActive)

        // 1. First valid factory sample seeds EMA without false-triggering
        let seed = engine.step(
            config: cfg, dt: 1.0 / 30.0, speedKmh: 38.0, vehiclePowerWatts: 1900, longitudinalG: 0.22,
            batteryNominalVoltage: 72, batteryVoltageVolts: 76.4, bleConnected: true,
            factoryNosPercent: 100, factoryNosOpen: true, factoryNosUpdatedUptime: 10.0, isSimulated: false
        )
        XCTAssertTrue(seed.isFactorySource)
        XCTAssertTrue(seed.hasTank)
        XCTAssertTrue(seed.isOpen)
        XCTAssertFalse(seed.isActive)
        XCTAssertEqual(seed.levelPercent, 100.0, accuracy: 0.01)

        // 2. Next BLE poll drops 100 -> 94: smoothed = 0.2*94 + 0.8*100 = 98.8 < 100 -> active!
        let fire = engine.step(
            config: cfg, dt: 1.0 / 30.0, speedKmh: 42.0, vehiclePowerWatts: 2450, longitudinalG: 0.30,
            batteryNominalVoltage: 72, batteryVoltageVolts: 75.8, bleConnected: true,
            factoryNosPercent: 94, factoryNosOpen: true, factoryNosUpdatedUptime: 10.42, isSimulated: false
        )
        XCTAssertTrue(fire.isActive)
        XCTAssertTrue(fire.isFactorySource)

        // 3. Twelve 30-FPS render frames between BLE polls (same factoryNosUpdatedUptime) stay steady without flickering
        for _ in 0..<12 {
            let mid = engine.step(
                config: cfg, dt: 1.0 / 30.0, speedKmh: 44.0, vehiclePowerWatts: 2500, longitudinalG: 0.28,
                batteryNominalVoltage: 72, batteryVoltageVolts: 75.6, bleConnected: true,
                factoryNosPercent: 94, factoryNosOpen: true, factoryNosUpdatedUptime: 10.42, isSimulated: false
            )
            XCTAssertTrue(mid.isActive)
        }

        // 4. Tank recharging (94 -> 96) immediately exits boost
        let rechg = engine.step(
            config: cfg, dt: 1.0 / 30.0, speedKmh: 45.0, vehiclePowerWatts: 900, longitudinalG: 0.04,
            batteryNominalVoltage: 72, batteryVoltageVolts: 76.2, bleConnected: true,
            factoryNosPercent: 96, factoryNosOpen: true, factoryNosUpdatedUptime: 10.84, isSimulated: false
        )
        XCTAssertFalse(rechg.isActive)

        // 5. Drain again (96 -> 88 -> active), then 2 consecutive flat polls (88, 88) clear asymptotic tail
        let fire2 = engine.step(
            config: cfg, dt: 1.0 / 30.0, speedKmh: 48.0, vehiclePowerWatts: 2600, longitudinalG: 0.31,
            batteryNominalVoltage: 72, batteryVoltageVolts: 75.2, bleConnected: true,
            factoryNosPercent: 88, factoryNosOpen: true, factoryNosUpdatedUptime: 11.26, isSimulated: false
        )
        XCTAssertTrue(fire2.isActive)
        _ = engine.step(
            config: cfg, dt: 1.0 / 30.0, speedKmh: 48.0, vehiclePowerWatts: 1100, longitudinalG: 0.02,
            batteryNominalVoltage: 72, batteryVoltageVolts: 75.9, bleConnected: true,
            factoryNosPercent: 88, factoryNosOpen: true, factoryNosUpdatedUptime: 11.68, isSimulated: false
        )
        let flatCutoff = engine.step(
            config: cfg, dt: 1.0 / 30.0, speedKmh: 48.0, vehiclePowerWatts: 1100, longitudinalG: 0.02,
            batteryNominalVoltage: 72, batteryVoltageVolts: 75.9, bleConnected: true,
            factoryNosPercent: 88, factoryNosOpen: true, factoryNosUpdatedUptime: 12.10, isSimulated: false
        )
        XCTAssertFalse(flatCutoff.isActive)

        // 6. Immediate single-frame safety cutoff on regen braking or standstill
        let fire3 = engine.step(
            config: cfg, dt: 1.0 / 30.0, speedKmh: 50.0, vehiclePowerWatts: 2700, longitudinalG: 0.34,
            batteryNominalVoltage: 72, batteryVoltageVolts: 75.0, bleConnected: true,
            factoryNosPercent: 80, factoryNosOpen: true, factoryNosUpdatedUptime: 12.52, isSimulated: false
        )
        XCTAssertTrue(fire3.isActive)
        let brakeCut = engine.step(
            config: cfg, dt: 1.0 / 30.0, speedKmh: 46.0, vehiclePowerWatts: -220, longitudinalG: -0.28,
            batteryNominalVoltage: 72, batteryVoltageVolts: 76.5, bleConnected: true,
            factoryNosPercent: 80, factoryNosOpen: true, factoryNosUpdatedUptime: 12.52, isSimulated: false
        )
        XCTAssertFalse(brakeCut.isActive)
    }

    func testCrossPowerAlgorithmicAdaptationAndOptionalCooldown() {
        let autoCfg = NitroBoostConfig(enabled: true)

        // A) 48V commuter e-bike (~680W sustained full throttle) in .auto mode with non-NOS [0,0] BLE register
        let e48 = NitroBoostEngine()
        var r48 = NitroReading()
        for i in 0..<22 {
            r48 = e48.step(
                config: autoCfg, dt: 0.05, speedKmh: 14.0 + Double(i) * 0.9,
                vehiclePowerWatts: 680.0, longitudinalG: 0.18,
                batteryNominalVoltage: 48, batteryVoltageVolts: 51.0, bleConnected: true,
                factoryNosPercent: 0, factoryNosOpen: false, factoryNosUpdatedUptime: 10.0 + Double(i) * 0.05, isSimulated: false
            )
        }
        XCTAssertTrue(r48.isActive, "48V e-bike sustained full-throttle (~680W) must trigger algorithmic Nitro")
        XCTAssertFalse(r48.isFactorySource)

        // B) 72V e-motorcycle: 680W gentle cruise must NOT false-trigger, while sustained 2200W pull triggers
        let e72 = NitroBoostEngine()
        for i in 0..<15 {
            let gentle = e72.step(
                config: autoCfg, dt: 0.05, speedKmh: 24.0 + Double(i) * 0.05,
                vehiclePowerWatts: 680.0, longitudinalG: 0.03,
                batteryNominalVoltage: 72, batteryVoltageVolts: 78.0, bleConnected: false,
                factoryNosPercent: nil, factoryNosOpen: nil, factoryNosUpdatedUptime: nil, isSimulated: false
            )
            XCTAssertFalse(gentle.isActive, "72V gentle 680W cruise must not false-trigger")
        }
        var r72 = NitroReading()
        for i in 0..<22 {
            r72 = e72.step(
                config: autoCfg, dt: 0.05, speedKmh: 26.0 + Double(i) * 1.4,
                vehiclePowerWatts: 2200.0, longitudinalG: 0.28,
                batteryNominalVoltage: 72, batteryVoltageVolts: 76.0, bleConnected: false,
                factoryNosPercent: nil, factoryNosOpen: nil, factoryNosUpdatedUptime: nil, isSimulated: false
            )
        }
        XCTAssertTrue(r72.isActive, "72V sustained 2200W pull must trigger cleanly")

        // C) 12 kW high-power external controller adapts learnedPeakWatts so 2500W light cruise exits after 1.6s grace
        let eHigh = NitroBoostEngine()
        let noCooldownCfg = NitroBoostConfig(enabled: true, mode: .algorithmOnly, sensitivity: .standard, algorithmCooldownEnabled: false)
        for i in 0..<30 {
            _ = eHigh.step(
                config: noCooldownCfg, dt: 0.05, speedKmh: 35.0 + Double(i) * 1.2,
                vehiclePowerWatts: 12_000.0, longitudinalG: 0.55,
                batteryNominalVoltage: 72, batteryVoltageVolts: 80.0, bleConnected: false,
                factoryNosPercent: nil, factoryNosOpen: nil, factoryNosUpdatedUptime: nil, isSimulated: false
            )
        }
        // Settle at 2,500 W (~21% of 12 kW) steady cruise past 1.6s urban grace
        var highCruise = NitroReading()
        for _ in 0..<38 {
            highCruise = eHigh.step(
                config: noCooldownCfg, dt: 0.05, speedKmh: 62.0,
                vehiclePowerWatts: 2_500.0, longitudinalG: 0.02,
                batteryNominalVoltage: 72, batteryVoltageVolts: 81.0, bleConnected: false,
                factoryNosPercent: nil, factoryNosOpen: nil, factoryNosUpdatedUptime: nil, isSimulated: false
            )
        }
        XCTAssertFalse(highCruise.isActive, "12kW controller cruising at 2500W (~21%) past grace must exit boost cleanly")

        // D) Pure GPS+IMU vehicle (no power telemetry) triggers on sustained longitudinalG + speed climb
        let eGPS = NitroBoostEngine()
        var rGPS = NitroReading()
        for i in 0..<22 {
            rGPS = eGPS.step(
                config: autoCfg, dt: 0.05, speedKmh: 16.0 + Double(i) * 1.1,
                vehiclePowerWatts: nil, longitudinalG: 0.24,
                batteryNominalVoltage: nil, batteryVoltageVolts: nil, bleConnected: false,
                factoryNosPercent: nil, factoryNosOpen: nil, factoryNosUpdatedUptime: nil, isSimulated: false
            )
        }
        XCTAssertTrue(rGPS.isActive, "Pure GPS+IMU sustained strong acceleration must trigger algorithmic Nitro")

        // E) Cooldown ON (~12.8s full drain = 2s strobe + 0.72s warp + ~10.1s pure Nitro -> 0% lock -> 3s idle pause -> regen unlock past 60%) vs Cooldown OFF
        let eCool = NitroBoostEngine()
        let coolCfg = NitroBoostConfig(enabled: true, mode: .algorithmOnly, sensitivity: .standard, algorithmCooldownEnabled: true)
        var coolState = NitroReading()
        var activeSteps = 0
        var hadIgnited = false
        for i in 0..<320 { // Accelerates to 48 km/h then holds steady 260W top-speed throttle through full ~12.8s burst
            let toppedOut = Double(i) * 0.05 >= 3.2
            coolState = eCool.step(
                config: coolCfg, dt: 0.05, speedKmh: min(48.0, 20.0 + Double(i) * 0.45),
                vehiclePowerWatts: toppedOut ? 260.0 : 2800.0, longitudinalG: toppedOut ? 0.0 : 0.34,
                batteryNominalVoltage: 72, batteryVoltageVolts: 75.0, bleConnected: false,
                factoryNosPercent: nil, factoryNosOpen: nil, factoryNosUpdatedUptime: nil, isSimulated: false
            )
            if coolState.isActive {
                hadIgnited = true
                activeSteps += 1
            } else if hadIgnited {
                break
            }
        }
        let activeBurstSec = Double(activeSteps) * 0.05
        let pureNitroSec = activeBurstSec - 2.72
        XCTAssertGreaterThanOrEqual(pureNitroSec, 9.9, "Pure Nitro after 2s strobe + 0.72s warp must last ~10 seconds (got \(pureNitroSec)s)")
        XCTAssertLessThanOrEqual(pureNitroSec, 10.4)
        XCTAssertFalse(coolState.isActive, "Depleted virtual tank must stop active Nitro")
        XCTAssertFalse(coolState.isOpen, "Depleted virtual tank must enter cooldown lock (<60%)")
        XCTAssertEqual(coolState.levelPercent, 0.0, accuracy: 0.01, "Tank must wait out 3s post-burst idle pause before recharging")

        // 2.9s of regen braking (still inside the 3.0s idle pause): remains locked at 0%
        for _ in 0..<58 {
            coolState = eCool.step(
                config: coolCfg, dt: 0.05, speedKmh: 42.0,
                vehiclePowerWatts: -450.0, longitudinalG: -0.22,
                batteryNominalVoltage: 72, batteryVoltageVolts: 77.5, bleConnected: false,
                factoryNosPercent: nil, factoryNosOpen: nil, factoryNosUpdatedUptime: nil, isSimulated: false
            )
        }
        XCTAssertFalse(coolState.isOpen)
        XCTAssertEqual(coolState.levelPercent, 0.0, accuracy: 0.01, "No recharge before 3.0s idle pause completes")

        // +0.5s crosses 3.0s idle pause (`静置3s回充`) -> begins recharging immediately
        for _ in 0..<10 {
            coolState = eCool.step(
                config: coolCfg, dt: 0.05, speedKmh: 40.0,
                vehiclePowerWatts: -450.0, longitudinalG: -0.22,
                batteryNominalVoltage: 72, batteryVoltageVolts: 77.5, bleConnected: false,
                factoryNosPercent: nil, factoryNosOpen: nil, factoryNosUpdatedUptime: nil, isSimulated: false
            )
        }
        XCTAssertGreaterThan(coolState.levelPercent, 1.5, "Must begin recharging right after 3.0s idle pause")

        // Additional 7.5s of regen braking clears 10s post-burst cooldown and >=60% unlock threshold
        for _ in 0..<150 {
            coolState = eCool.step(
                config: coolCfg, dt: 0.05, speedKmh: 38.0,
                vehiclePowerWatts: -450.0, longitudinalG: -0.22,
                batteryNominalVoltage: 72, batteryVoltageVolts: 77.5, bleConnected: false,
                factoryNosPercent: nil, factoryNosOpen: nil, factoryNosUpdatedUptime: nil, isSimulated: false
            )
        }
        XCTAssertTrue(coolState.isOpen, "Regen recharge past 60% and 10s cooldown must unlock algorithmic Nitro")
        XCTAssertGreaterThanOrEqual(coolState.levelPercent, NitroBoostEngine.unlockThresholdPercent)

        // Zero-cooldown mode stays active across 10 full seconds without ever draining or locking
        let eUnlimited = NitroBoostEngine()
        var unlimState = NitroReading()
        for i in 0..<200 {
            unlimState = eUnlimited.step(
                config: noCooldownCfg, dt: 0.05, speedKmh: 22.0 + min(60.0, Double(i) * 0.5),
                vehiclePowerWatts: 2800.0, longitudinalG: 0.34,
                batteryNominalVoltage: 72, batteryVoltageVolts: 75.0, bleConnected: false,
                factoryNosPercent: nil, factoryNosOpen: nil, factoryNosUpdatedUptime: nil, isSimulated: false
            )
        }
        XCTAssertTrue(unlimState.isActive, "Zero-cooldown mode must stay active during sustained burst")
        XCTAssertTrue(unlimState.isOpen)
        XCTAssertEqual(unlimState.levelPercent, 100.0, accuracy: 0.01)
    }

    func testUrbanFrequentThrottleWeavingPumpGraceAndCooldown() {
        let cfg = NitroBoostConfig(enabled: true, mode: .algorithmOnly, sensitivity: .standard, algorithmCooldownEnabled: true)
        let engine = NitroBoostEngine()
        let dt = 1.0 / 15.0 // Real 15 FPS dashboard cadence

        var read = NitroReading()
        var speed = 20.0

        // 1. Repeated short 0.4s urban lane-weaving throttle blips followed by 0.6s coast must NOT false-trigger Nitro!
        for _ in 0..<3 {
            for _ in 0..<6 { // 0.40s brief twist
                speed += 0.7
                read = engine.step(
                    config: cfg, dt: dt, speedKmh: speed, vehiclePowerWatts: 3600.0, longitudinalG: 0.28,
                    batteryNominalVoltage: 72, batteryVoltageVolts: 75.2, bleConnected: true,
                    factoryNosPercent: 0, factoryNosOpen: false, factoryNosUpdatedUptime: 1.0, isSimulated: false
                )
                XCTAssertFalse(read.isActive, "Short 0.4s city throttle blip must not false-trigger Nitro")
            }
            for _ in 0..<9 { // 0.60s ease off
                read = engine.step(
                    config: cfg, dt: dt, speedKmh: speed, vehiclePowerWatts: 250.0, longitudinalG: 0.0,
                    batteryNominalVoltage: 72, batteryVoltageVolts: 76.0, bleConnected: true,
                    factoryNosPercent: 0, factoryNosOpen: false, factoryNosUpdatedUptime: 1.5, isSimulated: false
                )
                XCTAssertFalse(read.isActive)
            }
        }

        // 2. Committed ~1.1s hard overtake pull ignites Nitro cleanly
        for _ in 0..<17 {
            speed += 0.9
            read = engine.step(
                config: cfg, dt: dt, speedKmh: speed, vehiclePowerWatts: 3650.0, longitudinalG: 0.30,
                batteryNominalVoltage: 72, batteryVoltageVolts: 74.8, bleConnected: true,
                factoryNosPercent: 0, factoryNosOpen: false, factoryNosUpdatedUptime: 2.0, isSimulated: false
            )
        }
        XCTAssertTrue(read.isActive, "Committed urban overtake pull must ignite Nitro")

        // 3. Mid-Nitro urban pump-throttle: rolling off to 0 W for 1.0s (< 1.6s grace, no braking) then twisting back on
        //    MUST keep the SAME Nitro session continuously active without aborting the 2s strobe or Pure Nitro!
        for _ in 0..<15 { // 1.0s roll-off while passing traffic
            read = engine.step(
                config: cfg, dt: dt, speedKmh: speed, vehiclePowerWatts: 0.0, longitudinalG: -0.03,
                batteryNominalVoltage: 72, batteryVoltageVolts: 76.0, bleConnected: true,
                factoryNosPercent: 0, factoryNosOpen: false, factoryNosUpdatedUptime: 3.0, isSimulated: false
            )
            XCTAssertTrue(read.isActive, "1.0s urban throttle feathering without braking must keep Nitro active")
        }
        // Twist back onto moderate-high throttle (2200 W >= 50% hold) -> recovers grace & stays active
        for _ in 0..<15 {
            speed += 0.5
            read = engine.step(
                config: cfg, dt: dt, speedKmh: speed, vehiclePowerWatts: 2200.0, longitudinalG: 0.16,
                batteryNominalVoltage: 72, batteryVoltageVolts: 75.4, bleConnected: true,
                factoryNosPercent: 0, factoryNosOpen: false, factoryNosUpdatedUptime: 4.0, isSimulated: false
            )
            XCTAssertTrue(read.isActive, "Re-applying throttle after brief feathering must sustain Nitro seamlessly")
        }

        // 4. Touching regen brakes (-280 W) exits IMMEDIATELY on the very next frame for rider safety!
        read = engine.step(
            config: cfg, dt: dt, speedKmh: speed - 0.5, vehiclePowerWatts: -280.0, longitudinalG: -0.22,
            batteryNominalVoltage: 72, batteryVoltageVolts: 76.8, bleConnected: true,
            factoryNosPercent: 0, factoryNosOpen: false, factoryNosUpdatedUptime: 5.0, isSimulated: false
        )
        XCTAssertFalse(read.isActive, "Real regen braking must immediately exit Nitro with zero delay")
        XCTAssertFalse(read.isOpen, "Post-burst 10s cooldown must block immediate re-trigger")
        let exitLevel = read.levelPercent

        // 5. During 3.0s idle pause (`静置3s`), tank stays flat (no instant recharge), then recharges after 3.0s while 10s cooldown blocks early re-fire
        for _ in 0..<42 { // 2.8s inside 3.0s pause
            read = engine.step(
                config: cfg, dt: dt, speedKmh: 36.0, vehiclePowerWatts: 400.0, longitudinalG: 0.0,
                batteryNominalVoltage: 72, batteryVoltageVolts: 76.2, bleConnected: true,
                factoryNosPercent: 0, factoryNosOpen: false, factoryNosUpdatedUptime: 6.0, isSimulated: false
            )
        }
        XCTAssertEqual(read.levelPercent, exitLevel, accuracy: 0.05)

        for _ in 0..<12 { // +0.8s -> 3.6s total (> 3.0s pause): tank starts recharging!
            read = engine.step(
                config: cfg, dt: dt, speedKmh: 36.0, vehiclePowerWatts: 400.0, longitudinalG: 0.0,
                batteryNominalVoltage: 72, batteryVoltageVolts: 76.2, bleConnected: true,
                factoryNosPercent: 0, factoryNosOpen: false, factoryNosUpdatedUptime: 6.5, isSimulated: false
            )
        }
        XCTAssertGreaterThan(read.levelPercent, exitLevel + 1.0)

        var earlyPunch = 36.0
        for _ in 0..<20 { // Still at ~4.9s < 10s post-burst cooldown
            earlyPunch += 0.9
            read = engine.step(
                config: cfg, dt: dt, speedKmh: earlyPunch, vehiclePowerWatts: 3650.0, longitudinalG: 0.32,
                batteryNominalVoltage: 72, batteryVoltageVolts: 74.8, bleConnected: true,
                factoryNosPercent: 0, factoryNosOpen: false, factoryNosUpdatedUptime: 7.0, isSimulated: false
            )
            XCTAssertFalse(read.isActive, "Must not re-trigger inside 10s urban post-burst cooldown")
        }
    }

    func testNitroPureTakeoverFullBleedEdgesAndFrameGate() throws {
        let renderer = DashboardRenderer()
        let baseSnap = TelemetrySnapshot(
            speedKmh: 62.5, maxSpeedKmh: 74.0, avgSpeedKmh: 41.2, tripDistanceKm: 14.8,
            tripDurationSec: 1280, hasGPSFix: true, longitudinalG: 0.38,
            telemetrySource: .vehicleBLE, vehiclePowerWatts: 2850, peakPowerWatts: 3200,
            vehicleBatteryPercent: 82, vehicleBatteryVoltage: 76.4,
            batterySourceKind: .vehicleBLE, batteryNominalVoltage: 72,
            vehicleRangeKm: 58.0, vehicleMainPowerOn: true, bleConnected: true,
            timestamp: Date(timeIntervalSince1970: 1_700_000_200.0),
            isSimulated: false, dashboardConnected: true, maxScaleKmh: 80
        )
        var nitroSnap = baseSnap
        nitroSnap.nitro = NitroReading(
            isEnabled: true, hasTank: true, isOpen: true, isActive: true,
            levelPercent: 76.0, intensity: 1.0, isFactorySource: true
        )

        let pbCyber = try XCTUnwrap(renderer.renderPixelBuffer(snapshot: nitroSnap, theme: .cyberSport, screenProfile: .fiveInch, drawKeepoutGuides: false))
        let pbDaylight = try XCTUnwrap(renderer.renderPixelBuffer(snapshot: nitroSnap, theme: .daylightClean, screenProfile: .fiveInch, drawKeepoutGuides: false))

        CVPixelBufferLockBaseAddress(pbCyber, .readOnly)
        CVPixelBufferLockBaseAddress(pbDaylight, .readOnly)
        defer {
            CVPixelBufferUnlockBaseAddress(pbDaylight, .readOnly)
            CVPixelBufferUnlockBaseAddress(pbCyber, .readOnly)
        }
        let pCyber = CVPixelBufferGetBaseAddress(pbCyber)!.assumingMemoryBound(to: UInt8.self)
        let pDaylight = CVPixelBufferGetBaseAddress(pbDaylight)!.assumingMemoryBound(to: UInt8.self)
        let bpr = CVPixelBufferGetBytesPerRow(pbCyber)

        // 1. Static Stage 3 Pure Nitro takeover: left & right rails stay STEADILY LIT (refined neon rim, zero flashing), dark == light theme 100% identical
        for sampleY in [4, 240, 475] {
            let oL = sampleY * bpr + 1 * 4
            let oR = sampleY * bpr + 846 * 4
            XCTAssertGreaterThan(pCyber[oL], 130, "Stage 3 pure Nitro must keep left rail steadily lit at y=\(sampleY)")
            XCTAssertGreaterThan(pCyber[oR], 130, "Stage 3 pure Nitro must keep right rail steadily lit at y=\(sampleY)")
        }

        // 2. Pure Nitro takeover completely replaces underlying theme (daylight white == cyberSport dark!)
        var diffPixels = 0
        for y in stride(from: 0, to: 480, by: 4) {
            for x in stride(from: 0, to: 848, by: 4) {
                let o = y * bpr + x * 4
                if pCyber[o] != pDaylight[o] || pCyber[o + 1] != pDaylight[o + 1] || pCyber[o + 2] != pDaylight[o + 2] {
                    diffPixels += 1
                }
            }
        }
        XCTAssertEqual(diffPixels, 0, "Active Nitro must forcibly switch to pure Nitro rendering regardless of theme")

        // 3. Centered giant speed numeral renders bright white/lavender pixels near screen center
        var brightCenterPixels = 0
        for y in 160..<260 {
            for x in 330..<518 {
                let o = y * bpr + x * 4
                if pCyber[o] > 220 && pCyber[o + 1] > 220 && pCyber[o + 2] > 220 {
                    brightCenterPixels += 1
                }
            }
        }
        XCTAssertGreaterThan(brightCenterPixels, 800, "Centered giant speed numeral must render prominently")

        // 4. Verify Three-Stage Choreography:
        //    Stage 1 (0..2.00s): Left/right explosive strobe (`strobeMix == 1, shuttleMix == 0, takeoverMix == 0`)
        //    Stage 2 (2.00..2.72s): Shuttle warp burst + dissolve (`shuttleMix -> 1, 0 < takeoverMix < 1, strobeMix -> 0`)
        //    Stage 3 (>=2.72s): Steady Pure Nitro (`takeoverMix == 1, strobeMix == 0` — zero flashing!)
        let fxTest = NitroOverlayFXState()
        var seqSnap = baseSnap
        seqSnap.timestamp = Date(timeIntervalSince1970: 1_700_000_500.0)
        seqSnap.nitro = NitroReading()
        stepNitroOverlayFX(fx: fxTest, s: seqSnap, themeKey: "cyber")
        XCTAssertEqual(fxTest.strobeMix, 0.0, accuracy: 0.001)
        XCTAssertEqual(fxTest.shuttleMix, 0.0, accuracy: 0.001)
        XCTAssertEqual(fxTest.takeoverMix, 0.0, accuracy: 0.001)

        // Ignite Nitro and advance 1.80s inside Stage 1 ("左右先爆闪 2 秒"), checking real ON/OFF pulse swings
        seqSnap.nitro = NitroReading(isEnabled: true, hasTank: true, isOpen: true, isActive: true, levelPercent: 90, intensity: 1.0, isFactorySource: false)
        var maxPulse = 0.0
        var minPulse = 1.0
        for i in 1...36 { // 36 * 0.05s = 1.80s (< 2.00s)
            seqSnap.timestamp = Date(timeIntervalSince1970: 1_700_000_500.0 + Double(i) * 0.05)
            stepNitroOverlayFX(fx: fxTest, s: seqSnap, themeKey: "cyber")
            let p = nitroStrobePulseWave(phase: fxTest.strobePhase)
            if p > maxPulse { maxPulse = p }
            if p < minPulse { minPulse = p }
        }
        XCTAssertGreaterThan(maxPulse, 0.95, "Strobe must reach full bright ON peak")
        XCTAssertEqual(minPulse, 0.0, accuracy: 0.001, "Strobe must turn completely OFF (0%) between flashes")
        XCTAssertEqual(fxTest.strobeMix, 1.0, accuracy: 0.001)
        XCTAssertEqual(fxTest.shuttleMix, 0.0, accuracy: 0.001, "No radial shuttle streaks yet during 2s pre-strobe")
        XCTAssertEqual(fxTest.takeoverMix, 0.0, accuracy: 0.001, "Original theme stays 100% uncovered during 2s pre-strobe")

        // Advance to +2.35s (Stage 2 mid-dissolve: "后再穿梭进入氮气")
        for i in 37...48 {
            seqSnap.timestamp = Date(timeIntervalSince1970: 1_700_000_500.0 + Double(i) * 0.05)
            stepNitroOverlayFX(fx: fxTest, s: seqSnap, themeKey: "cyber")
        }
        XCTAssertEqual(fxTest.shuttleMix, 1.0, accuracy: 0.01, "Shuttle streaks active during Stage 2 warp entry")
        XCTAssertEqual(fxTest.strobeMix, 0.0, accuracy: 0.01, "Left/right strobe extinguished during warp entry")
        XCTAssertGreaterThan(fxTest.takeoverMix, 0.25)
        XCTAssertLessThan(fxTest.takeoverMix, 0.85)

        // Advance to +2.90s (Stage 3: 100% Steady Pure Nitro Mode — side rails steadily lit, zero flashing)
        for i in 49...60 {
            seqSnap.timestamp = Date(timeIntervalSince1970: 1_700_000_500.0 + Double(i) * 0.05)
            stepNitroOverlayFX(fx: fxTest, s: seqSnap, themeKey: "cyber")
        }
        XCTAssertEqual(fxTest.strobeMix, 0.0, accuracy: 0.001)
        XCTAssertEqual(fxTest.edgeSteadyMix, 1.0, accuracy: 0.001, "Side rails locked at 100% steady glow in Stage 3")
        XCTAssertEqual(fxTest.takeoverMix, 1.0, accuracy: 0.001, "Reached 100% Pure Nitro takeover")

        // Ease off throttle -> smooth exit reveals original theme while shuttle streaks linger slightly longer
        seqSnap.nitro.isActive = false
        for i in 61...64 {
            seqSnap.timestamp = Date(timeIntervalSince1970: 1_700_000_500.0 + Double(i) * 0.05)
            stepNitroOverlayFX(fx: fxTest, s: seqSnap, themeKey: "cyber")
        }
        XCTAssertLessThan(fxTest.takeoverMix, 0.40)
        XCTAssertGreaterThan(fxTest.shuttleMix, fxTest.takeoverMix, "Residual shuttle streaks linger smoothly as original theme re-emerges")

        // Verify DashboardFrameGate maintains full FPS during Nitro and its 0.85s fade-out tail
        let gate = DashboardFrameGate(idleKeepaliveInterval: 0.5)
        var parkedNitro = TelemetrySnapshot(speedKmh: 0, longitudinalG: 0, vehiclePowerWatts: 0, isSimulated: false)
        parkedNitro.nitro = NitroReading(isEnabled: true, hasTank: true, isOpen: true, isActive: true, levelPercent: 80, intensity: 1.0, isFactorySource: true)
        XCTAssertTrue(gate.shouldSend(snapshot: parkedNitro, theme: .cyberSport, uptime: 50.0))
        XCTAssertTrue(gate.shouldSend(snapshot: parkedNitro, theme: .cyberSport, uptime: 50.04))
        parkedNitro.nitro.isActive = false
        XCTAssertTrue(gate.shouldSend(snapshot: parkedNitro, theme: .cyberSport, uptime: 50.35), "Fade-out tail (<0.85s) must keep full FPS")
        XCTAssertTrue(gate.shouldSend(snapshot: parkedNitro, theme: .cyberSport, uptime: 50.80), "Late fade-out tail (0.76s < 0.85s) still keeps full FPS")
        XCTAssertFalse(gate.shouldSend(snapshot: parkedNitro, theme: .cyberSport, uptime: 51.05), "After fade-out completes (1.01s > 0.85s) and within 0.5s idle window, gate throttles")

        // 5. Verify all 8 NitroColorPreset palettes default to purple, propagate through NitroBoostEngine,
        //    render 8 distinct RGB signatures, and maintain 100% theme-independent Stage 3 takeover (including RGB Prism)
        XCTAssertEqual(NitroBoostConfig.default.colorPreset, .purple)
        XCTAssertEqual(NitroColorPreset.allCases.count, 8)
        XCTAssertEqual(NitroColorPreset.fromRaw(nil), .purple)
        XCTAssertEqual(NitroColorPreset.fromRaw("unknown"), .purple)
        XCTAssertEqual(NitroColorPreset.fromRaw("PRISM"), .prism)

        let colorEngine = NitroBoostEngine()
        let cyanOut = colorEngine.step(
            config: NitroBoostConfig(enabled: true, colorPreset: .cyan),
            dt: 0.05, speedKmh: 38.0, vehiclePowerWatts: 2200.0, longitudinalG: 0.25,
            batteryNominalVoltage: 72, batteryVoltageVolts: 76.0, bleConnected: true,
            factoryNosPercent: 92, factoryNosOpen: true, factoryNosUpdatedUptime: 12.0, isSimulated: false
        )
        XCTAssertEqual(cyanOut.colorId, "cyan")

        var paletteSignatures = Set<String>()
        for preset in NitroColorPreset.allCases {
            let palRendererA = DashboardRenderer()
            let palRendererB = DashboardRenderer()
            var palSnap = baseSnap
            palSnap.nitro = NitroReading(
                isEnabled: true, hasTank: true, isOpen: true, isActive: true,
                levelPercent: 80.0, intensity: 1.0, isFactorySource: false,
                colorId: preset.rawValue
            )
            let pbDark = try XCTUnwrap(palRendererA.renderPixelBuffer(snapshot: palSnap, theme: .cyberSport, screenProfile: .fiveInch, drawKeepoutGuides: false))
            let pbLight = try XCTUnwrap(palRendererB.renderPixelBuffer(snapshot: palSnap, theme: .daylightClean, screenProfile: .fiveInch, drawKeepoutGuides: false))
            CVPixelBufferLockBaseAddress(pbDark, .readOnly)
            CVPixelBufferLockBaseAddress(pbLight, .readOnly)
            let ptrD = CVPixelBufferGetBaseAddress(pbDark)!.assumingMemoryBound(to: UInt8.self)
            let ptrL = CVPixelBufferGetBaseAddress(pbLight)!.assumingMemoryBound(to: UInt8.self)
            let rowB = CVPixelBufferGetBytesPerRow(pbDark)
            var sumB = 0, sumG = 0, sumR = 0, bleedDiff = 0
            for y in stride(from: 0, to: 480, by: 8) {
                for x in stride(from: 0, to: 848, by: 8) {
                    let o = y * rowB + x * 4
                    sumB += Int(ptrD[o])
                    sumG += Int(ptrD[o + 1])
                    sumR += Int(ptrD[o + 2])
                    if ptrD[o] != ptrL[o] || ptrD[o + 1] != ptrL[o + 1] || ptrD[o + 2] != ptrL[o + 2] {
                        bleedDiff += 1
                    }
                }
            }
            CVPixelBufferUnlockBaseAddress(pbLight, .readOnly)
            CVPixelBufferUnlockBaseAddress(pbDark, .readOnly)
            XCTAssertEqual(bleedDiff, 0, "Preset \(preset.rawValue) must replace underlying theme 100% in Stage 3")
            paletteSignatures.insert("\(sumR)-\(sumG)-\(sumB)")
        }
        XCTAssertEqual(paletteSignatures.count, 8, "All 8 Nitro color presets must render distinct visual palettes")
    }

    func testNitroStrobeDelaySliderAndRealtimeSensitivity() throws {
        // 1. Strobe delay config defaults, bounds, and propagation into NitroReading
        XCTAssertEqual(NitroBoostConfig.default.strobeDelaySec, 2.0, accuracy: 1e-6)
        XCTAssertEqual(NitroBoostConfig.minStrobeDelaySec, 0.0, accuracy: 1e-6)
        XCTAssertEqual(NitroBoostConfig.maxFiniteStrobeDelaySec, 3.0, accuracy: 1e-6)
        XCTAssertEqual(NitroBoostConfig.infiniteStrobeDelaySec, 3.1, accuracy: 1e-6)
        XCTAssertEqual(NitroBoostConfig.maxStrobeDelaySec, NitroBoostConfig.infiniteStrobeDelaySec, accuracy: 1e-6)
        XCTAssertFalse(NitroBoostConfig.isInfiniteStrobeDelay(3.0))
        XCTAssertTrue(NitroBoostConfig.isInfiniteStrobeDelay(NitroBoostConfig.infiniteStrobeDelaySec))
        XCTAssertTrue(NitroBoostConfig.isInfiniteStrobeDelay(.infinity))
        XCTAssertEqual(NitroSensitivity.allCases.count, 4)
        XCTAssertEqual(NitroSensitivity.fromRaw("realtime"), .realtime)
        XCTAssertEqual(NitroSensitivity.fromRaw("REALTIME"), .realtime)

        let clampEngine = NitroBoostEngine()
        let lowOut = clampEngine.step(
            config: NitroBoostConfig(enabled: true, strobeDelaySec: -1.5),
            dt: 0.05, speedKmh: 0, vehiclePowerWatts: 0, longitudinalG: 0,
            batteryNominalVoltage: 72, batteryVoltageVolts: 76, bleConnected: false,
            factoryNosPercent: nil, factoryNosOpen: nil, factoryNosUpdatedUptime: nil, isSimulated: false
        )
        XCTAssertEqual(lowOut.strobeDelaySec, 0.0, accuracy: 1e-6)
        let finiteMaxOut = clampEngine.step(
            config: NitroBoostConfig(enabled: true, strobeDelaySec: 3.0),
            dt: 0.05, speedKmh: 0, vehiclePowerWatts: 0, longitudinalG: 0,
            batteryNominalVoltage: 72, batteryVoltageVolts: 76, bleConnected: false,
            factoryNosPercent: nil, factoryNosOpen: nil, factoryNosUpdatedUptime: nil, isSimulated: false
        )
        XCTAssertEqual(finiteMaxOut.strobeDelaySec, 3.0, accuracy: 1e-6)
        XCTAssertFalse(NitroBoostConfig.isInfiniteStrobeDelay(finiteMaxOut.strobeDelaySec))
        let highOut = clampEngine.step(
            config: NitroBoostConfig(enabled: true, strobeDelaySec: 8.0),
            dt: 0.05, speedKmh: 0, vehiclePowerWatts: 0, longitudinalG: 0,
            batteryNominalVoltage: 72, batteryVoltageVolts: 76, bleConnected: false,
            factoryNosPercent: nil, factoryNosOpen: nil, factoryNosUpdatedUptime: nil, isSimulated: false
        )
        XCTAssertEqual(highOut.strobeDelaySec, NitroBoostConfig.infiniteStrobeDelaySec, accuracy: 1e-6)
        XCTAssertTrue(NitroBoostConfig.isInfiniteStrobeDelay(highOut.strobeDelaySec))

        // 2. Realtime sensitivity with BLE power: triggers on gentle acceleration (far below 72V 1800W floor)
        //    with zero debounce, stays off at standstill, exits on steady cruise & braking, and re-ignites cleanly.
        let rtBle = NitroBoostEngine()
        let rtCfgUnlimited = NitroBoostConfig(
            enabled: true,
            mode: .algorithmOnly,
            sensitivity: .realtime,
            algorithmCooldownEnabled: false,
            strobeDelaySec: 0.0
        )
        let idleRead = rtBle.step(
            config: rtCfgUnlimited, dt: 0.05, speedKmh: 1.5, vehiclePowerWatts: 180, longitudinalG: 0.08,
            batteryNominalVoltage: 72, batteryVoltageVolts: 76.0, bleConnected: true,
            factoryNosPercent: nil, factoryNosOpen: nil, factoryNosUpdatedUptime: nil, isSimulated: false
        )
        XCTAssertFalse(idleRead.isActive, "Realtime mode must not false-trigger below 3 km/h standstill threshold")

        rtBle.reset()
        var rtRead = NitroReading()
        for i in 0..<8 {
            rtRead = rtBle.step(
                config: rtCfgUnlimited, dt: 0.05, speedKmh: 6.0 + Double(i) * 0.4,
                vehiclePowerWatts: 340.0 + Double(i) * 20.0, longitudinalG: 0.07,
                batteryNominalVoltage: 72, batteryVoltageVolts: 75.8, bleConnected: true,
                factoryNosPercent: nil, factoryNosOpen: nil, factoryNosUpdatedUptime: nil, isSimulated: false
            )
        }
        XCTAssertTrue(rtRead.isActive, "Realtime mode must trigger promptly on gentle 340W acceleration on a 72V bike")
        XCTAssertEqual(rtRead.strobeDelaySec, 0.0, accuracy: 1e-6)

        // Steady cruise (zero accel, flat watts) exits promptly within ~1.2s
        for _ in 0..<24 {
            rtRead = rtBle.step(
                config: rtCfgUnlimited, dt: 0.05, speedKmh: 8.8,
                vehiclePowerWatts: 220.0, longitudinalG: 0.0,
                batteryNominalVoltage: 72, batteryVoltageVolts: 75.8, bleConnected: true,
                factoryNosPercent: nil, factoryNosOpen: nil, factoryNosUpdatedUptime: nil, isSimulated: false
            )
        }
        XCTAssertFalse(rtRead.isActive, "Realtime mode must exit cleanly once the rider settles into steady cruise")

        // Immediate re-ignition on next gentle acceleration in unlimited mode (zero refractory wait)
        for i in 1...4 {
            rtRead = rtBle.step(
                config: rtCfgUnlimited, dt: 0.05, speedKmh: 8.8 + Double(i) * 0.5,
                vehiclePowerWatts: 420.0 + Double(i) * 35.0, longitudinalG: 0.09,
                batteryNominalVoltage: 72, batteryVoltageVolts: 75.5, bleConnected: true,
                factoryNosPercent: nil, factoryNosOpen: nil, factoryNosUpdatedUptime: nil, isSimulated: false
            )
        }
        XCTAssertTrue(rtRead.isActive, "Realtime unlimited mode must re-ignite immediately on renewed acceleration")

        // Immediate cutoff on regen braking
        let brakeRead = rtBle.step(
            config: rtCfgUnlimited, dt: 0.05, speedKmh: 11.0,
            vehiclePowerWatts: -120.0, longitudinalG: -0.18,
            batteryNominalVoltage: 72, batteryVoltageVolts: 76.2, bleConnected: true,
            factoryNosPercent: nil, factoryNosOpen: nil, factoryNosUpdatedUptime: nil, isSimulated: false
        )
        XCTAssertFalse(brakeRead.isActive, "Realtime mode must cut off immediately on regen braking")

        // 3. Realtime sensitivity on pure GPS+IMU (no BLE power)
        let rtGps = NitroBoostEngine()
        var gpsRead = NitroReading()
        for i in 0..<10 {
            gpsRead = rtGps.step(
                config: rtCfgUnlimited, dt: 0.05, speedKmh: 8.0 + Double(i) * 0.35,
                vehiclePowerWatts: nil, longitudinalG: 0.09,
                batteryNominalVoltage: nil, batteryVoltageVolts: nil, bleConnected: false,
                factoryNosPercent: nil, factoryNosOpen: nil, factoryNosUpdatedUptime: nil, isSimulated: false
            )
        }
        XCTAssertTrue(gpsRead.isActive, "Realtime GPS+IMU fallback must trigger on gentle acceleration")

        // 4. Overlay state machine: 0.0s = immediate entry into Pure Nitro on frame 1 (zero strobe, zero NaN)
        let fxImmediate = NitroOverlayFXState()
        var immSnap = TelemetrySnapshot(
            speedKmh: 58.0, longitudinalG: 0.20, vehiclePowerWatts: 2100.0,
            timestamp: Date(timeIntervalSince1970: 1_700_001_000.0), isSimulated: false
        )
        immSnap.nitro = NitroReading(strobeDelaySec: 0.0)
        stepNitroOverlayFX(fx: fxImmediate, s: immSnap, themeKey: "cyber")
        XCTAssertEqual(fxImmediate.takeoverMix, 0.0, accuracy: 1e-6)

        immSnap.timestamp = Date(timeIntervalSince1970: 1_700_001_000.0 + 1.0 / 15.0)
        immSnap.nitro = NitroReading(
            isEnabled: true, hasTank: true, isOpen: true, isActive: true,
            levelPercent: 95.0, intensity: 1.0, isFactorySource: false,
            colorId: "purple", strobeDelaySec: 0.0
        )
        stepNitroOverlayFX(fx: fxImmediate, s: immSnap, themeKey: "cyber")
        XCTAssertEqual(fxImmediate.strobeMix, 0.0, accuracy: 1e-6, "0.0s delay must skip pre-strobe flashing")
        XCTAssertEqual(fxImmediate.edgeSteadyMix, 1.0, accuracy: 1e-6)
        XCTAssertEqual(fxImmediate.shuttleMix, 1.0, accuracy: 1e-6)
        XCTAssertEqual(fxImmediate.takeoverMix, 1.0, accuracy: 1e-6, "0.0s delay must enter Pure Nitro on frame 1")
        XCTAssertFalse(fxImmediate.strobePhase.isNaN)

        // Pixel-level check: on a live renderer primed with inactive frame, 0.0s delay takes over 100% on frame 1
        let immRendA = DashboardRenderer()
        let immRendB = DashboardRenderer()
        var liveSnap = immSnap
        liveSnap.timestamp = Date(timeIntervalSince1970: 1_700_001_100.0)
        liveSnap.nitro = NitroReading(strobeDelaySec: 0.0)
        _ = immRendA.renderPixelBuffer(snapshot: liveSnap, theme: .cyberSport, screenProfile: .fiveInch, drawKeepoutGuides: false)
        _ = immRendB.renderPixelBuffer(snapshot: liveSnap, theme: .daylightClean, screenProfile: .fiveInch, drawKeepoutGuides: false)

        liveSnap.timestamp = Date(timeIntervalSince1970: 1_700_001_100.0 + 1.0 / 15.0)
        liveSnap.nitro = NitroReading(
            isEnabled: true, hasTank: true, isOpen: true, isActive: true,
            levelPercent: 95.0, intensity: 1.0, isFactorySource: false,
            colorId: "purple", strobeDelaySec: 0.0
        )
        let pbA = try XCTUnwrap(immRendA.renderPixelBuffer(snapshot: liveSnap, theme: .cyberSport, screenProfile: .fiveInch, drawKeepoutGuides: false))
        let pbB = try XCTUnwrap(immRendB.renderPixelBuffer(snapshot: liveSnap, theme: .daylightClean, screenProfile: .fiveInch, drawKeepoutGuides: false))
        CVPixelBufferLockBaseAddress(pbA, .readOnly)
        CVPixelBufferLockBaseAddress(pbB, .readOnly)
        defer {
            CVPixelBufferUnlockBaseAddress(pbB, .readOnly)
            CVPixelBufferUnlockBaseAddress(pbA, .readOnly)
        }
        let ptrA = CVPixelBufferGetBaseAddress(pbA)!.assumingMemoryBound(to: UInt8.self)
        let ptrB = CVPixelBufferGetBaseAddress(pbB)!.assumingMemoryBound(to: UInt8.self)
        let bprImm = CVPixelBufferGetBytesPerRow(pbA)
        var immDiff = 0
        for y in stride(from: 0, to: 480, by: 8) {
            for x in stride(from: 0, to: 848, by: 8) {
                let o = y * bprImm + x * 4
                if ptrA[o] != ptrB[o] || ptrA[o + 1] != ptrB[o + 1] || ptrA[o + 2] != ptrB[o + 2] {
                    immDiff += 1
                }
            }
        }
        XCTAssertEqual(immDiff, 0, "0.0s strobe delay must render 100% theme-independent Pure Nitro on the first active frame")

        // 5. Custom delays (0.8s and 3.0s) honor configured pre-strobe hold before entering Stage 2 dissolve
        let fxShort = NitroOverlayFXState()
        var delaySnap = TelemetrySnapshot(
            speedKmh: 52.0, longitudinalG: 0.22, vehiclePowerWatts: 1800.0,
            timestamp: Date(timeIntervalSince1970: 1_700_002_000.0), isSimulated: false
        )
        delaySnap.nitro = NitroReading(strobeDelaySec: 0.8)
        stepNitroOverlayFX(fx: fxShort, s: delaySnap, themeKey: "cyber")

        delaySnap.nitro = NitroReading(
            isEnabled: true, hasTank: true, isOpen: true, isActive: true,
            levelPercent: 90.0, intensity: 1.0, isFactorySource: false, strobeDelaySec: 0.8
        )
        for step in 1...10 { // +0.50s < 0.8s -> still Stage 1 strobe
            delaySnap.timestamp = Date(timeIntervalSince1970: 1_700_002_000.0 + Double(step) * 0.05)
            stepNitroOverlayFX(fx: fxShort, s: delaySnap, themeKey: "cyber")
        }
        XCTAssertEqual(fxShort.strobeMix, 1.0, accuracy: 1e-6, "At 0.5s with 0.8s delay, must still be in Stage 1 strobe")
        XCTAssertEqual(fxShort.takeoverMix, 0.0, accuracy: 1e-6)

        for step in 11...25 { // +1.25s -> inside Stage 2 dissolve (0.45s past 0.8s)
            delaySnap.timestamp = Date(timeIntervalSince1970: 1_700_002_000.0 + Double(step) * 0.05)
            stepNitroOverlayFX(fx: fxShort, s: delaySnap, themeKey: "cyber")
        }
        XCTAssertGreaterThan(fxShort.takeoverMix, 0.4, "Past 0.8s delay, must dissolve into Pure Nitro")

        let fxLong = NitroOverlayFXState()
        delaySnap.timestamp = Date(timeIntervalSince1970: 1_700_003_000.0)
        delaySnap.nitro = NitroReading(strobeDelaySec: 3.0)
        stepNitroOverlayFX(fx: fxLong, s: delaySnap, themeKey: "cyber")
        delaySnap.nitro = NitroReading(
            isEnabled: true, hasTank: true, isOpen: true, isActive: true,
            levelPercent: 90.0, intensity: 1.0, isFactorySource: false, strobeDelaySec: 3.0
        )
        for step in 1...50 { // +2.50s < 3.0s -> still Stage 1 strobe
            delaySnap.timestamp = Date(timeIntervalSince1970: 1_700_003_000.0 + Double(step) * 0.05)
            stepNitroOverlayFX(fx: fxLong, s: delaySnap, themeKey: "cyber")
        }
        XCTAssertEqual(fxLong.strobeMix, 1.0, accuracy: 1e-6, "At 2.5s with 3.0s delay, must still be in Stage 1 strobe")
        XCTAssertEqual(fxLong.takeoverMix, 0.0, accuracy: 1e-6)

        for step in 51...80 { // +4.00s > 3.72s -> Stage 3 steady Pure Nitro
            delaySnap.timestamp = Date(timeIntervalSince1970: 1_700_003_000.0 + Double(step) * 0.05)
            stepNitroOverlayFX(fx: fxLong, s: delaySnap, themeKey: "cyber")
        }
        XCTAssertEqual(fxLong.takeoverMix, 1.0, accuracy: 1e-6, "Past 3.0s + 0.72s dissolve, must lock at 100% Pure Nitro")
        XCTAssertEqual(fxLong.strobeMix, 0.0, accuracy: 1e-6)

        // Infinite strobe delay (Issue #138): stay in Stage 1 dual-edge strobe indefinitely, never enter full-screen takeover
        let fxInfinite = NitroOverlayFXState()
        delaySnap.timestamp = Date(timeIntervalSince1970: 1_700_004_000.0)
        delaySnap.nitro = NitroReading(strobeDelaySec: NitroBoostConfig.infiniteStrobeDelaySec)
        stepNitroOverlayFX(fx: fxInfinite, s: delaySnap, themeKey: "cyber")
        delaySnap.nitro = NitroReading(
            isEnabled: true, hasTank: true, isOpen: true, isActive: true,
            levelPercent: 90.0, intensity: 1.0, isFactorySource: false,
            strobeDelaySec: NitroBoostConfig.infiniteStrobeDelaySec
        )
        for step in 1...240 { // +12.0s sustained Nitro -> must remain pure Stage 1 edge strobe!
            delaySnap.timestamp = Date(timeIntervalSince1970: 1_700_004_000.0 + Double(step) * 0.05)
            stepNitroOverlayFX(fx: fxInfinite, s: delaySnap, themeKey: "cyber")
        }
        XCTAssertEqual(fxInfinite.strobeMix, 1.0, accuracy: 1e-6, "Infinite delay must keep dual-edge strobe active")
        XCTAssertEqual(fxInfinite.takeoverMix, 0.0, accuracy: 1e-6, "Infinite delay must never enter full-screen takeover")
        XCTAssertEqual(fxInfinite.shuttleMix, 0.0, accuracy: 1e-6)
        XCTAssertEqual(fxInfinite.edgeSteadyMix, 0.0, accuracy: 1e-6)
        XCTAssertFalse(defaultNitroEffectIsFullyOpaque(fxInfinite))

        // Static snapshot under infinite delay also stays in Stage 1 strobe (never opaque takeover)
        let fxInfiniteSnap = NitroOverlayFXState()
        stepNitroOverlayFX(fx: fxInfiniteSnap, s: delaySnap, themeKey: "cyber")
        XCTAssertEqual(fxInfiniteSnap.strobeMix, 1.0, accuracy: 1e-6)
        XCTAssertEqual(fxInfiniteSnap.takeoverMix, 0.0, accuracy: 1e-6)
        XCTAssertFalse(defaultNitroEffectIsFullyOpaque(fxInfiniteSnap))
    }

    func testPluggableNitroEffectDispatchDefaultAndCustomOverride() throws {
        // 1. Themes declaring `// nitroEntry:` opt into custom Nitro effects; others default to built-in Nitro
        let customNitroThemes: Set<DashboardTheme> = [.freedom, .outProud, .sixStars]
        for theme in DashboardTheme.allCases {
            if customNitroThemes.contains(theme) {
                XCTAssertTrue(theme.capabilities.hasCustomNitroEffect, "\(theme.rawValue) declares custom nitroEntry")
                XCTAssertEqual(theme.capabilities.nitroOpaqueTakeover, theme == .freedom, theme.rawValue)
            } else {
                XCTAssertFalse(theme.capabilities.hasCustomNitroEffect, "\(theme.rawValue) has no nitroEntry and must use default Nitro")
                XCTAssertFalse(theme.capabilities.nitroOpaqueTakeover)
            }
        }

        let fx = NitroOverlayFXState()
        XCTAssertFalse(isNitroOverlayFXVisible(fx))
        XCTAssertFalse(shouldSkipBaseThemeForNitro(theme: .cyberSport, nitroFX: fx))

        // 2. Verify new immediate `activeMix`, `effectTime`, `dt`, and `didSnap` channels alongside 3-stage state machine
        let baseT = 1_700_004_000.0
        var snap = TelemetrySnapshot(
            speedKmh: 58.0, maxSpeedKmh: 68.0, avgSpeedKmh: 40.0, tripDistanceKm: 9.2,
            hasGPSFix: true, longitudinalG: 0.34,
            telemetrySource: .vehicleBLE, vehiclePowerWatts: 2400.0, peakPowerWatts: 3000.0,
            vehicleBatteryPercent: 80, vehicleBatteryVoltage: 76.0,
            batterySourceKind: .vehicleBLE, batteryNominalVoltage: 72,
            vehicleRangeKm: 52.0, vehicleMainPowerOn: true, bleConnected: true,
            timestamp: Date(timeIntervalSince1970: baseT), isSimulated: false, dashboardConnected: true, maxScaleKmh: 80
        )
        stepNitroOverlayFX(fx: fx, s: snap, themeKey: "cyber")
        XCTAssertTrue(fx.didSnap)
        XCTAssertEqual(fx.activeMix, 0.0, accuracy: 1e-6)
        XCTAssertEqual(fx.effectTime, 0.0, accuracy: 1e-6)
        XCTAssertFalse(isNitroOverlayFXVisible(fx))

        // Trigger with default 2.0s strobeDelaySec: Stage 1 has takeoverMix == 0, yet activeMix ramps up immediately!
        snap.nitro = NitroReading(
            isEnabled: true, hasTank: true, isOpen: true, isActive: true,
            levelPercent: 88.0, intensity: 1.0, isFactorySource: false,
            colorId: "gold", strobeDelaySec: 2.0
        )
        for step in 1...6 { // 0.30s into Stage 1
            snap.timestamp = Date(timeIntervalSince1970: baseT + Double(step) * 0.05)
            stepNitroOverlayFX(fx: fx, s: snap, themeKey: "cyber")
        }
        XCTAssertFalse(fx.didSnap)
        XCTAssertEqual(fx.dt, 0.05, accuracy: 1e-6)
        XCTAssertEqual(fx.strobeMix, 1.0, accuracy: 1e-6)
        XCTAssertEqual(fx.takeoverMix, 0.0, accuracy: 1e-6)
        XCTAssertGreaterThan(fx.activeMix, 0.85, "Immediate activeMix must ramp up promptly during Stage 1 for 1-stage custom Nitro effects")
        XCTAssertEqual(fx.effectTime, 0.30, accuracy: 1e-4)
        XCTAssertTrue(isNitroOverlayFXVisible(fx))
        XCTAssertFalse(shouldSkipBaseThemeForNitro(theme: .cyberSport, nitroFX: fx))

        // Fade out cleanly back to 0
        snap.nitro.isActive = false
        for step in 7...50 { // +2.20s
            snap.timestamp = Date(timeIntervalSince1970: baseT + Double(step) * 0.05)
            stepNitroOverlayFX(fx: fx, s: snap, themeKey: "cyber")
        }
        XCTAssertEqual(fx.activeMix, 0.0, accuracy: 1e-6)
        XCTAssertEqual(fx.effectTime, 0.0, accuracy: 1e-6)
        XCTAssertFalse(isNitroOverlayFXVisible(fx))

        // 3. ReactiveThemeState.nitroMix & DashReactiveSignals.isNitroActive stay in sync for base-theme coordination
        let rState = ReactiveThemeState()
        let pState = PowerFXState()
        var reactiveSnap = snap
        reactiveSnap.nitro = NitroReading(isEnabled: true, hasTank: true, isOpen: true, isActive: true, levelPercent: 90.0, intensity: 1.0)
        final class DummyCanvas: DashCanvas {
            var screen: DashScreenProfile = .fiveInch
            func save() {}
            func restore() {}
            func translate(dx: Double, dy: Double) {}
            func scale(sx: Double, sy: Double) {}
            func clipRect(rect: DashRect) {}
            func clipPath(path: DashPath, evenOdd: Bool) {}
            func clipStrokedPath(path: DashPath, lineWidth: Double, cap: DashLineCap, join: DashLineJoin) {}
            func clipOutKeepouts() {}
            func clipOutNinebotKeepouts() {}
            func setShadow(blur: Double, color: DashColor) {}
            func clearShadow() {}
            func fillRect(rect: DashRect, color: DashColor) {}
            func fillPath(path: DashPath, color: DashColor) {}
            func strokePath(path: DashPath, color: DashColor, lineWidth: Double, cap: DashLineCap, join: DashLineJoin, dash: [Double]?) {}
            func fillCircle(cx: Double, cy: Double, radius: Double, color: DashColor) {}
            func drawLine(x1: Double, y1: Double, x2: Double, y2: Double, color: DashColor, width: Double, cap: DashLineCap) {}
            func drawArc(cx: Double, cy: Double, radius: Double, startDeg: Double, endDeg: Double, color: DashColor, lineWidth: Double, cap: DashLineCap) {}
            func drawPill(rect: DashRect, fill: DashColor, stroke: DashColor, radius: Double) {}
            func drawSolidCard(rect: DashRect, fill: DashColor, stroke: DashColor, radius: Double) {}
            func drawGlassCard(rect: DashRect) {}
            func fillLinearGradient(rect: DashRect, x1: Double, y1: Double, x2: Double, y2: Double, colors: [DashColor], locations: [Double]?) {}
            func drawRadialGlow(cx: Double, cy: Double, radius: Double, innerColor: DashColor, outerColor: DashColor) {}
            func drawRadialGradient(cx: Double, cy: Double, radius: Double, colors: [DashColor], locations: [Double]) {}
            func drawText(text: String, x: Double, y: Double, size: Double, weight: DashFontWeight, color: DashColor, align: DashTextAlign, monoDigits: Bool, glowColor: DashColor?, skew: Double, kern: Double, strokeColor: DashColor?, strokeWidthPercent: Double) {}
            func drawGradientText(text: String, x: Double, y: Double, size: Double, colors: [DashColor], glowColor: DashColor, skew: Double, align: DashTextAlign, kern: Double, horizontal: Bool) {}
            func drawImage(name: String, cx: Double, cy: Double, width: Double, height: Double, anchorX: Double, anchorY: Double, rotationDeg: Double, scaleX: Double, scaleY: Double, alpha: Double, additive: Bool) {}
        }
        let rCtxOn = beginReactiveThemeFrame(themeKey: "cyber", canvas: DummyCanvas(), state: rState, powerFX: pState, s: reactiveSnap)
        XCTAssertTrue(rCtxOn.signals.isNitroActive)
        XCTAssertEqual(rCtxOn.fx.nitroMix, 1.0, accuracy: 1e-6)

        // 4. Custom Layered Nitro (`opaqueTakeover: false`): skips when inactive, replaces default when active, preserves base theme underneath
        let layeredA = DashboardRenderer()
        let layeredB = DashboardRenderer()
        var layeredCalls = 0
        var lastSchemeWasGold = false
        let layeredHook = NitroEffectOverride(opaqueTakeover: false) { canvas, ctx in
            layeredCalls += 1
            lastSchemeWasGold = (!ctx.scheme.isPrism && ctx.scheme.voidR == 11.0)
            // Paint only a crisp green signature strip along the top-left corner, leaving rest of base theme visible
            canvas.fillRect(
                rect: DashRect(x: 0.0, y: 0.0, width: 120.0, height: 60.0),
                color: rgba(16.0, 232.0, 128.0, 1.0)
            )
        }
        layeredA.nitroEffectOverride = layeredHook
        layeredB.nitroEffectOverride = layeredHook

        var idleSnap = snap
        idleSnap.nitro = NitroReading(isEnabled: true, hasTank: true, isOpen: true, isActive: false, colorId: "gold")
        _ = layeredA.renderPixelBuffer(snapshot: idleSnap, theme: .cyberSport, screenProfile: .fiveInch, drawKeepoutGuides: false)
        XCTAssertEqual(layeredCalls, 0, "Custom Nitro hook must not run while Nitro is inactive")

        var activeSnap = snap
        activeSnap.timestamp = Date(timeIntervalSince1970: baseT + 100.0)
        activeSnap.nitro = NitroReading(
            isEnabled: true, hasTank: true, isOpen: true, isActive: true,
            levelPercent: 85.0, intensity: 1.0, isFactorySource: true, colorId: "gold"
        )
        let pbLayerDark = try XCTUnwrap(layeredA.renderPixelBuffer(snapshot: activeSnap, theme: .cyberSport, screenProfile: .fiveInch, drawKeepoutGuides: false))
        let pbLayerLight = try XCTUnwrap(layeredB.renderPixelBuffer(snapshot: activeSnap, theme: .daylightClean, screenProfile: .fiveInch, drawKeepoutGuides: false))
        XCTAssertEqual(layeredCalls, 2, "Custom Nitro hook must run once per active Nitro frame")
        XCTAssertTrue(lastSchemeWasGold, "NitroEffectContext must resolve user's colorId into ctx.scheme")

        CVPixelBufferLockBaseAddress(pbLayerDark, .readOnly)
        CVPixelBufferLockBaseAddress(pbLayerLight, .readOnly)
        let ptrLD = CVPixelBufferGetBaseAddress(pbLayerDark)!.assumingMemoryBound(to: UInt8.self)
        let ptrLL = CVPixelBufferGetBaseAddress(pbLayerLight)!.assumingMemoryBound(to: UInt8.self)
        let bprL = CVPixelBufferGetBytesPerRow(pbLayerDark)

        // Top-left signature green strip must match our custom Nitro effect (BGRA)
        let stripOffset = 20 * bprL + 40 * 4
        XCTAssertGreaterThan(ptrLD[stripOffset + 1], 215, "Custom Nitro green strip must be rendered")
        XCTAssertLessThan(ptrLD[stripOffset + 2], 40, "Custom Nitro must replace default purple/gold overlay")

        // Outside the strip, base theme MUST remain visible (daylightClean white != cyberSport dark!)
        var layerDiff = 0
        for y in stride(from: 80, to: 460, by: 8) {
            for x in stride(from: 160, to: 700, by: 8) {
                let o = y * bprL + x * 4
                if ptrLD[o] != ptrLL[o] || ptrLD[o + 1] != ptrLL[o + 1] || ptrLD[o + 2] != ptrLL[o + 2] {
                    layerDiff += 1
                }
            }
        }
        CVPixelBufferUnlockBaseAddress(pbLayerLight, .readOnly)
        CVPixelBufferUnlockBaseAddress(pbLayerDark, .readOnly)
        XCTAssertGreaterThan(layerDiff, 1000, "Layered custom Nitro (opaqueTakeover=false) must keep underlying base theme rendered")

        // 5. Custom Opaque Takeover Nitro (`opaqueTakeover: true`): skips base theme at Stage 3 (dark == light 100% identical)
        let takeoverA = DashboardRenderer()
        let takeoverB = DashboardRenderer()
        let takeoverHook = NitroEffectOverride(opaqueTakeover: true) { canvas, ctx in
            canvas.fillRect(
                rect: DashRect(x: 0.0, y: 0.0, width: ctx.screen.width, height: ctx.screen.height),
                color: rgba(12.0, 96.0, 188.0, 1.0)
            )
        }
        takeoverA.nitroEffectOverride = takeoverHook
        takeoverB.nitroEffectOverride = takeoverHook
        let pbTakeDark = try XCTUnwrap(takeoverA.renderPixelBuffer(snapshot: activeSnap, theme: .cyberSport, screenProfile: .fiveInch, drawKeepoutGuides: false))
        let pbTakeLight = try XCTUnwrap(takeoverB.renderPixelBuffer(snapshot: activeSnap, theme: .daylightClean, screenProfile: .fiveInch, drawKeepoutGuides: false))
        CVPixelBufferLockBaseAddress(pbTakeDark, .readOnly)
        CVPixelBufferLockBaseAddress(pbTakeLight, .readOnly)
        let ptrTD = CVPixelBufferGetBaseAddress(pbTakeDark)!.assumingMemoryBound(to: UInt8.self)
        let ptrTL = CVPixelBufferGetBaseAddress(pbTakeLight)!.assumingMemoryBound(to: UInt8.self)
        let bprT = CVPixelBufferGetBytesPerRow(pbTakeDark)
        var takeDiff = 0
        for y in stride(from: 0, to: 480, by: 8) {
            for x in stride(from: 0, to: 848, by: 8) {
                let o = y * bprT + x * 4
                if ptrTD[o] != ptrTL[o] || ptrTD[o + 1] != ptrTL[o + 1] || ptrTD[o + 2] != ptrTL[o + 2] {
                    takeDiff += 1
                }
            }
        }
        let midOff = 240 * bprT + 424 * 4
        let midB = ptrTD[midOff]
        let midG = ptrTD[midOff + 1]
        let midR = ptrTD[midOff + 2]
        CVPixelBufferUnlockBaseAddress(pbTakeLight, .readOnly)
        CVPixelBufferUnlockBaseAddress(pbTakeDark, .readOnly)
        XCTAssertEqual(takeDiff, 0, "Opaque takeover custom Nitro must replace underlying theme identically across dark/light themes")
        XCTAssertGreaterThan(midB, 175, "Custom takeover color must be drawn instead of Fancy's default Nitro")
        XCTAssertGreaterThan(midG, 85)
        XCTAssertLessThan(midR, 25)
    }

    func testLingBoControllerProtocolBondingAdaptivePollAndReverseSpeed() throws {
        // 1. Checksum & request frame byte-exact verification
        XCTAssertTrue(LingBoChecksum.isValidFrame(Array(LingBoBLEConstants.readParamSlotPacket)))
        XCTAssertTrue(LingBoChecksum.isValidFrame(Array(LingBoBLEConstants.readMotorCoeffPacket)))
        XCTAssertTrue(LingBoChecksum.isValidFrame(Array(LingBoBLEConstants.readRealtimePacket)))

        // 2. Optional 6-digit bonding password attaches FFC0 + AT+BOND=<6>\r\n before subscribe
        let driver = LingBoControllerDriver()
        let noPwdProfile = driver.bleProfile(for: ExternalControllerConfig(enabled: true, kind: .lingbo, lingboBondPassword: ""))
        XCTAssertNil(noPwdProfile.preSubscribeAuxiliaryPayload)
        XCTAssertTrue(noPwdProfile.auxiliaryWriteServiceUUIDs.isEmpty)

        let shortPwdProfile = driver.bleProfile(for: ExternalControllerConfig(enabled: true, kind: .lingbo, lingboBondPassword: "1234"))
        XCTAssertNil(shortPwdProfile.preSubscribeAuxiliaryPayload)

        let pwdCfg = ExternalControllerConfig(
            enabled: true,
            kind: .lingbo,
            deviceNameHint: "LingBo_72182",
            wheelCircumferenceMeters: 1.42,
            gearRatio: 1.0,
            speedCalibrationFactor: 1.0,
            lingboBondPassword: "123456"
        )
        let bondProfile = driver.bleProfile(for: pwdCfg)
        XCTAssertEqual(bondProfile.auxiliaryWriteServiceUUIDs, [LingBoBLEConstants.atBondServiceUUID])
        XCTAssertEqual(bondProfile.preSubscribeAuxiliaryPayload, Data("AT+BOND=123456\r\n".utf8))

        // 3. Stream resync with garbage + split packet + discarded error bit7=1 + motor coeff 0x20 + long/short 0x22
        let coeffFrame = MockLingBoFrameBuilder.motorCoeffReply(iBase: 640)
        let errFrame = MockLingBoFrameBuilder.buildReplyFrame(cmd: 0x22, payload: [UInt8](repeating: 0, count: 18), errorFlag: true)
        let longRealtime = MockLingBoFrameBuilder.realtimeReply(
            rpm: 500,
            phaseCurrentSq: 10_000, // sqrt=100 -> 100 * 640 / 1024 = 62.5 A
            voltageVolts: 73.25,
            busCurrentAmps: 42.5,
            mosTempC: 46,
            motorTempC: 68,
            faultBits: 0x0001_0004,
            gear: 3,
            longFrame: true
        )
        var mixed = Data([0x11, 0xAA, 0x00, 0xFF]) // leading noise
        mixed.append(errFrame)
        mixed.append(coeffFrame)
        mixed.append(longRealtime)

        var tel = ExternalControllerTelemetry()
        let now = Date()
        let part1 = driver.ingestNotification(mixed.prefix(15), into: &tel, config: pwdCfg, now: now, uptime: 10.0)
        let part2 = driver.ingestNotification(mixed.dropFirst(15), into: &tel, config: pwdCfg, now: now, uptime: 10.1)
        XCTAssertEqual(part1.validFrames + part2.validFrames, 2) // 0x20 + 0x22 (error frame ignored)
        XCTAssertTrue(part2.speedUpdated)
        // 500 rpm * 1.42m * 60 / 1000 = 42.60 km/h
        XCTAssertEqual(tel.motorRpm ?? 0, 500.0, accuracy: 0.01)
        XCTAssertEqual(tel.speedKmh ?? 0, 42.60, accuracy: 0.02)
        XCTAssertEqual(tel.packVoltageVolts ?? 0, 73.25, accuracy: 0.02)
        XCTAssertEqual(tel.lineCurrentAmps ?? 0, 42.5, accuracy: 0.05)
        XCTAssertEqual(tel.powerWatts ?? 0, 73.25 * 42.5, accuracy: 2.0)
        XCTAssertEqual(tel.phaseACurrentAmps ?? 0, 62.5, accuracy: 0.1)
        XCTAssertEqual(tel.controllerTempC, 46)
        XCTAssertEqual(tel.motorTempC, 68)
        XCTAssertEqual(tel.gear, 3)
        XCTAssertEqual(tel.faultFlags, 0x8004) // preserves upper-16-bit fault via bit15

        // 4. Short frame (18B) + reverse negative RPM displays positive speed magnitude + regen negative power
        let shortReverse = MockLingBoFrameBuilder.realtimeReply(
            rpm: -120,
            phaseCurrentSq: 2_500,
            voltageVolts: 74.0,
            busCurrentAmps: -10.0,
            mosTempC: -5,
            motorTempC: 30,
            faultBits: 0,
            gear: nil,
            longFrame: false
        )
        let revRes = driver.ingestNotification(shortReverse, into: &tel, config: pwdCfg, now: now, uptime: 11.0)
        XCTAssertEqual(revRes.validFrames, 1)
        XCTAssertEqual(tel.motorRpm ?? 0, 120.0, accuracy: 0.01)
        XCTAssertEqual(tel.speedKmh ?? 0, 120.0 * 1.42 * 60.0 / 1000.0, accuracy: 0.02)
        XCTAssertEqual(tel.powerWatts ?? 0, -740.0, accuracy: 1.0)
        XCTAssertEqual(tel.controllerTempC, -5)

        // 5. Adaptive poll cadence: 100 ms moving vs 300 ms when < 3 km/h
        let idleTel = ExternalControllerTelemetry()
        let planTooSoonIdle = driver.nextReadOnlyFrames(
            uptime: 11.15, connectedAtUptime: 10.0, lastValidFrameUptime: 11.0,
            lastWriteUptime: 11.0, currentTelemetry: idleTel, config: pwdCfg
        )
        XCTAssertTrue(planTooSoonIdle.frames.isEmpty, "Idle (<3 km/h) must wait ~300 ms")
        let planDueIdle = driver.nextReadOnlyFrames(
            uptime: 11.30, connectedAtUptime: 10.0, lastValidFrameUptime: 11.0,
            lastWriteUptime: 11.0, currentTelemetry: idleTel, config: pwdCfg
        )
        XCTAssertEqual(planDueIdle.frames.first?.data, LingBoBLEConstants.readRealtimePacket)

        let planDueMoving = driver.nextReadOnlyFrames(
            uptime: 11.10, connectedAtUptime: 10.0, lastValidFrameUptime: 11.0,
            lastWriteUptime: 11.0, currentTelemetry: tel, config: pwdCfg
        )
        XCTAssertEqual(planDueMoving.frames.first?.data, LingBoBLEConstants.readRealtimePacket)

        // 6. End-to-end client initial burst + write-mode auto-flip when controller stays silent
        let transport = MockControllerBLETransport()
        var mockClock: TimeInterval = 50.0
        let clockLock = NSLock()
        let client = ExternalControllerBLEClient(
            transport: transport,
            timing: ExternalControllerBLEClient.TimingConfig(
                staleFrameTimeoutSec: 5.0,
                watchdogTickSec: 0.05,
                reconnectBaseDelaySec: 0.1,
                reconnectMaxDelaySec: 0.2,
                writeModeFlipTimeoutSec: 0.2
            ),
            uptimeProvider: { clockLock.withLock { mockClock } }
        )
        client.connect(config: pwdCfg)
        client.syncBarrier()
        client.syncBarrier()
        XCTAssertEqual(transport.lastConnectedProfile?.preSubscribeAuxiliaryPayload, Data("AT+BOND=123456\r\n".utf8))
        XCTAssertEqual(transport.writtenFrames.first, LingBoBLEConstants.readParamSlotPacket)
        XCTAssertEqual(transport.writtenPreferWithResponseModes.first, false)

        // Advance past writeModeFlipTimeoutSec -> client flips to Write With Response automatically
        clockLock.withLock { mockClock = 50.35 }
        let deadline = Date().addingTimeInterval(1.0)
        while Date() < deadline && !transport.writtenPreferWithResponseModes.contains(true) {
            Thread.sleep(forTimeInterval: 0.02)
        }
        XCTAssertTrue(transport.writtenPreferWithResponseModes.contains(true), "Client must auto-flip write mode when silent")
        client.disconnect()
        client.syncBarrier()
    }

    func testAPTAllVariantsLegacyAusiA8CSVAndRegressionChecks() throws {
        // 1. APT Legacy (FD4855 / FD4860): warmup drops first 3 frames, sign-magnitude, reverse speed, brake bits, tier switch
        let legacyCfg = ExternalControllerConfig(
            enabled: true,
            kind: .aptLegacy,
            deviceNameHint: "APTNeoPolo",
            wheelCircumferenceMeters: 1.42,
            gearRatio: 1.0,
            speedCalibrationFactor: 1.0
        )
        let legacyDriver = APTControllerDriver(kind: .aptLegacy)
        XCTAssertEqual(legacyDriver.initialReadOnlyFrames(config: legacyCfg).first?.data, APTBLEConstants.cmdRealtimeV5)

        // Verify 1.8s tier switch FD4855 -> FD4860
        let switchPlan = legacyDriver.nextReadOnlyFrames(
            uptime: 11.9, connectedAtUptime: 10.0, lastValidFrameUptime: nil,
            lastWriteUptime: 11.8, currentTelemetry: ExternalControllerTelemetry(), config: legacyCfg
        )
        XCTAssertEqual(switchPlan.frames.first?.data, APTBLEConstants.cmdRealtimeV6)

        let sampleLegacy = MockAPTFrameBuilder.buildLegacyRealtimeFrame(
            head: 0xDF,
            voltageVolts: 72.45,
            busCurrentAmps: -18.5, // sign-magnitude negative regen
            rpm: -400,             // reverse negative RPM -> positive speed magnitude!
            mosTempC: 42,
            motorTempC: 64,
            brakeInControl: true,
            nowError: 0x0010,
            iqAct: -120,
            gear: 3
        )
        var tel = ExternalControllerTelemetry()
        let now = Date()
        // Feed garbage + 3 warmup frames: validFrames increments, live telemetry stays nil during warmup
        let warmupChunk = Data([0x01, 0x02, 0xDF, 0xFF, 0xFF]) + sampleLegacy + sampleLegacy + sampleLegacy
        let warmRes = legacyDriver.ingestNotification(warmupChunk, into: &tel, config: legacyCfg, now: now, uptime: 12.0)
        XCTAssertEqual(warmRes.validFrames, 3)
        XCTAssertFalse(warmRes.telemetryUpdated, "First 3 APT legacy frames after connect must be discarded for warmup")
        XCTAssertNil(tel.speedKmh)

        // 4th valid frame updates live telemetry
        let liveRes = legacyDriver.ingestNotification(sampleLegacy, into: &tel, config: legacyCfg, now: now, uptime: 12.1)
        XCTAssertEqual(liveRes.validFrames, 1)
        XCTAssertTrue(liveRes.speedUpdated)
        XCTAssertEqual(tel.packVoltageVolts ?? 0, 72.45, accuracy: 0.02)
        XCTAssertEqual(tel.lineCurrentAmps ?? 0, -18.5, accuracy: 0.05)
        XCTAssertEqual(tel.powerWatts ?? 0, 72.45 * -18.5, accuracy: 2.0)
        XCTAssertEqual(tel.motorRpm ?? 0, 400.0, accuracy: 0.01)
        XCTAssertEqual(tel.speedKmh ?? 0, 400.0 * 1.42 * 60.0 / 1000.0, accuracy: 0.02)
        XCTAssertEqual(tel.controllerTempC, 42)
        XCTAssertEqual(tel.motorTempC, 64)
        XCTAssertEqual(tel.brakeActive, true)
        XCTAssertEqual(tel.faultFlags, 0x0010)
        XCTAssertEqual(tel.phaseACurrentAmps ?? 0, 120.0, accuracy: 0.1)
        XCTAssertEqual(tel.gear, 3)

        // 2. APT AUSI (FD4856): starts on FD4856 and falls back to FD4855 -> FD4860
        let ausiCfg = ExternalControllerConfig(enabled: true, kind: .aptAusi, deviceNameHint: "APT_AUSI_01")
        let ausiDriver = APTControllerDriver(kind: .aptAusi)
        XCTAssertEqual(ausiDriver.initialReadOnlyFrames(config: ausiCfg).first?.data, APTBLEConstants.cmdRealtimeAusi)
        let ausiFallback1 = ausiDriver.nextReadOnlyFrames(
            uptime: 21.9, connectedAtUptime: 20.0, lastValidFrameUptime: nil,
            lastWriteUptime: 21.8, currentTelemetry: ExternalControllerTelemetry(), config: ausiCfg
        )
        XCTAssertEqual(ausiFallback1.frames.first?.data, APTBLEConstants.cmdRealtimeV5)

        // 3. APT New (A8 CSV): exact init checksum, concatenated & 20B split frames, and apt.mjs bug regressions!
        XCTAssertEqual(APTBLEConstants.a8InitFrameString, "A8,02,01,22,0A,2A,59,A6")
        let a8Cfg = ExternalControllerConfig(
            enabled: true,
            kind: .aptA8,
            deviceNameHint: "APT_A8_01",
            wheelCircumferenceMeters: 1.42,
            gearRatio: 1.0,
            speedCalibrationFactor: 1.0
        )
        let a8Driver = APTControllerDriver(kind: .aptA8)
        XCTAssertEqual(a8Driver.initialReadOnlyFrames(config: a8Cfg).first?.data, APTBLEConstants.a8InitPacket)

        // Regression test #1 & #2: prefix [0x01, 0x02, 0x24, 0x01, 0x00, 0x00] (off = 6) with tight 27B payload.
        // Verifies NO double-offset `has(off + 25)` bug and NO false lock onto `24,01` (LE = 29.2V) at off = 2!
        let a8Frame1 = MockAPTFrameBuilder.buildA8RealtimeFrame(
            prefixBytes: [0x01, 0x02, 0x24, 0x01, 0x00, 0x00],
            littleEndian: false,
            voltageVolts: 76.8,
            busCurrentAmps: 52.0,
            rpm: 600,
            mosTempC: 48,
            motorTempC: 72,
            phasePeakAmps: 0.0, // forces fallback to |iqActRaw|/10 to prove tail iqActRaw at off+21 wasn't zeroed!
            throttleVolts: 2.15,
            gear: 3,
            statusBits: (1 << 4), // brake
            faultBits: (1 << 2),
            portBits: 0,
            iqRefRaw: 900,
            iqActRaw: -855, // -> 85.5 A
            idRefRaw: -120,
            idActRaw: -115,
            appendNewline: false // no newline -> test concatenated A8,...A8,... splitting!
        )
        let a8Frame2 = MockAPTFrameBuilder.buildA8RealtimeFrame(
            prefixBytes: [0x24, 0x01],
            littleEndian: true,
            voltageVolts: 75.5,
            busCurrentAmps: -12.0,
            rpm: -250, // reverse negative RPM -> positive speed!
            mosTempC: 49,
            motorTempC: 73,
            phasePeakAmps: 112.5,
            throttleVolts: 0.85,
            gear: 1,
            statusBits: 0,
            faultBits: 0,
            portBits: (1 << 5), // IO brake
            iqRefRaw: 0,
            iqActRaw: 0,
            idRefRaw: 0,
            idActRaw: 0,
            appendNewline: true
        )

        // Direct payload unit check verifying off=6 & tail fields (iqActRaw/idRefRaw/idActRaw) intact
        let parsedFrame1 = try XCTUnwrap(APTA8Codec.parseFrame(String(decoding: a8Frame1, as: UTF8.self)))
        let sample1 = try XCTUnwrap(APTA8Codec.parseRealtimePayload(parsedFrame1.payload))
        XCTAssertEqual(sample1.offset, 6)
        XCTAssertFalse(sample1.isLittleEndian)
        XCTAssertEqual(sample1.voltageVolts, 76.8, accuracy: 0.05)
        XCTAssertEqual(sample1.iqActRaw, -855)
        XCTAssertEqual(sample1.idRefRaw, -120)
        XCTAssertEqual(sample1.idActRaw, -115)
        XCTAssertEqual(sample1.phaseCurrentAmps, 85.5, accuracy: 0.05)

        // Regression test #3: payload shorter than 12 bytes must safely return nil
        XCTAssertNil(APTA8Codec.parseRealtimePayload([0x24, 0x01, 0x02, 0xBC, 0x00, 0x64, 0x01, 0x90]))

        // Regression test #4: payload containing literal byte 0xA8 (e.g. 42.4V -> 0x01A8 -> ",A8,") must NOT false-split
        let a8WithLiteralA8Byte = MockAPTFrameBuilder.buildA8RealtimeFrame(
            prefixBytes: [0x24, 0x01],
            littleEndian: false,
            voltageVolts: 42.4, // 424 = 0x01A8 -> produces ",01,A8," inside CSV payload!
            busCurrentAmps: 15.0,
            rpm: 300,
            mosTempC: 35,
            motorTempC: 45,
            phasePeakAmps: 42.4,
            appendNewline: true
        )
        let litAcc = APTA8FrameAccumulator()
        let litRes = litAcc.feed(a8WithLiteralA8Byte)
        XCTAssertEqual(litRes.frames.count, 1, "Literal 0xA8 byte inside CSV payload must not split the frame")
        XCTAssertEqual(APTA8Codec.parseRealtimePayload(litRes.frames[0].payload)?.voltageVolts ?? 0, 42.4, accuracy: 0.05)

        // Verify BE off=6 frame in its own session (each controller uses a consistent layout per session)
        let a8BeDriver = APTControllerDriver(kind: .aptA8)
        var a8BeTel = ExternalControllerTelemetry()
        let beRes = a8BeDriver.ingestNotification(a8Frame1 + Data("\r\n".utf8), into: &a8BeTel, config: a8Cfg, now: now, uptime: 29.0)
        XCTAssertEqual(beRes.validFrames, 1)
        XCTAssertEqual(a8BeTel.packVoltageVolts ?? 0, 76.8, accuracy: 0.05)
        XCTAssertEqual(a8BeTel.phaseACurrentAmps ?? 0, 85.5, accuracy: 0.05)

        // Stream two concatenated same-layout (LE off=2) frames split into 20-byte BLE notifications
        let a8Frame1LE = MockAPTFrameBuilder.buildA8RealtimeFrame(
            prefixBytes: [0x24, 0x01],
            littleEndian: true,
            voltageVolts: 76.2,
            busCurrentAmps: 28.0,
            rpm: 480,
            mosTempC: 46,
            motorTempC: 68,
            phasePeakAmps: 75.0,
            throttleVolts: 1.95,
            gear: 2,
            statusBits: 0,
            faultBits: 0,
            portBits: 0,
            appendNewline: false
        )
        let combinedA8 = a8Frame1LE + a8Frame2
        var a8Tel = ExternalControllerTelemetry()
        var totalA8Frames = 0
        var offset = 0
        while offset < combinedA8.count {
            let end = min(offset + 20, combinedA8.count)
            let r = a8Driver.ingestNotification(combinedA8.subdata(in: offset..<end), into: &a8Tel, config: a8Cfg, now: now, uptime: 30.0)
            totalA8Frames += r.validFrames
            offset = end
        }
        XCTAssertEqual(totalA8Frames, 2, "Must cleanly split concatenated A8,...A8,... across 20B BLE chunks")
        XCTAssertEqual(a8Tel.packVoltageVolts ?? 0, 75.5, accuracy: 0.05)
        XCTAssertEqual(a8Tel.lineCurrentAmps ?? 0, -12.0, accuracy: 0.05)
        XCTAssertEqual(a8Tel.motorRpm ?? 0, 250.0, accuracy: 0.01)
        XCTAssertEqual(a8Tel.speedKmh ?? 0, 250.0 * 1.42 * 60.0 / 1000.0, accuracy: 0.02)
        XCTAssertEqual(a8Tel.phaseACurrentAmps ?? 0, 112.5, accuracy: 0.05)
        XCTAssertEqual(a8Tel.brakeActive, true)

        // Active A8 mode MUST poll `a8RealtimePacket` (`A8 02 01 24 01 1B 8C 95`) every 80 ms!
        XCTAssertEqual(APTBLEConstants.a8InitPacket, Data([0xA8, 0x02, 0x01, 0x22, 0x0A, 0x2A, 0x95, 0x8A]))
        XCTAssertEqual(APTBLEConstants.a8RealtimePacket, Data([0xA8, 0x02, 0x01, 0x24, 0x01, 0x1B, 0x8C, 0x95]))
        let activePlan = a8Driver.nextReadOnlyFrames(
            uptime: 31.0, connectedAtUptime: 29.0, lastValidFrameUptime: 30.0,
            lastWriteUptime: 30.90, currentTelemetry: a8Tel, config: a8Cfg
        )
        XCTAssertEqual(activePlan.frames.first?.data, APTBLEConstants.a8RealtimePacket)
        let throttledPlan = a8Driver.nextReadOnlyFrames(
            uptime: 30.95, connectedAtUptime: 29.0, lastValidFrameUptime: 30.0,
            lastWriteUptime: 30.90, currentTelemetry: a8Tel, config: a8Cfg
        )
        XCTAssertTrue(throttledPlan.frames.isEmpty)

        // Binary A8 `24 01 1B` 30-byte payload (with embedded 0xA8 byte: 42.4V = 0x01A8) split across 20B BLE chunks
        let binA8Frame = MockAPTFrameBuilder.buildA8BinaryRealtimeFrame(
            prefixBytes: [0x24, 0x01, 0x1B],
            littleEndian: false,
            voltageVolts: 42.4,
            busCurrentAmps: 25.0,
            rpm: 500,
            mosTempC: 41,
            motorTempC: 56,
            phasePeakAmps: 68.5,
            throttleVolts: 1.85,
            gear: 3,
            statusBits: (1 << 4)
        )
        let binA8Driver = APTControllerDriver(kind: .aptA8)
        var binA8Tel = ExternalControllerTelemetry()
        _ = binA8Driver.ingestNotification(binA8Frame.prefix(20), into: &binA8Tel, config: a8Cfg, now: now, uptime: 32.0)
        XCTAssertNil(binA8Tel.speedKmh)
        let binA8Res = binA8Driver.ingestNotification(binA8Frame.dropFirst(20), into: &binA8Tel, config: a8Cfg, now: now, uptime: 32.05)
        XCTAssertTrue(binA8Res.speedUpdated)
        XCTAssertEqual(binA8Tel.packVoltageVolts ?? 0, 42.4, accuracy: 0.05)
        XCTAssertEqual(binA8Tel.lineCurrentAmps ?? 0, 25.0, accuracy: 0.05)
        XCTAssertEqual(binA8Tel.speedKmh ?? 0, 500.0 * 1.42 * 60.0 / 1000.0, accuracy: 0.02)
        XCTAssertEqual(binA8Tel.phaseACurrentAmps ?? 0, 68.5, accuracy: 0.05)
        XCTAssertEqual(binA8Tel.gear, 3)
        XCTAssertEqual(binA8Tel.brakeActive, true)

        // Parked 72V scooter tie-break: 77.0V (0x0302) / 0A / 0RPM withholds first 2 frames then resolves BE on 3rd frame
        let parkedBE = MockAPTFrameBuilder.buildA8BinaryRealtimeFrame(
            prefixBytes: [0x24, 0x01, 0x1B],
            littleEndian: false,
            voltageVolts: 77.0,
            busCurrentAmps: 0.0,
            rpm: 0,
            mosTempC: 28,
            motorTempC: 30,
            phasePeakAmps: 0.0,
            throttleVolts: 0.0
        )
        let parkedDriver = APTControllerDriver(kind: .aptA8)
        var parkedTel = ExternalControllerTelemetry()
        XCTAssertFalse(parkedDriver.ingestNotification(parkedBE, into: &parkedTel, config: a8Cfg, now: now, uptime: 40.0).speedUpdated)
        XCTAssertFalse(parkedDriver.ingestNotification(parkedBE, into: &parkedTel, config: a8Cfg, now: now, uptime: 40.08).speedUpdated)
        let parkedThird = parkedDriver.ingestNotification(parkedBE, into: &parkedTel, config: a8Cfg, now: now, uptime: 40.16)
        XCTAssertTrue(parkedThird.speedUpdated)
        XCTAssertEqual(parkedTel.packVoltageVolts ?? 0, 77.0, accuracy: 0.05)
        XCTAssertEqual(parkedTel.speedKmh ?? -1, 0.0, accuracy: 0.01)

        // 4. Discovery matching & Ninebot NUS isolation
        let lbDev = BLEDiscoveredDevice(id: "lb", name: "LingBo_72182", rssi: -62, advertisesNUS: false, advertisedServiceUUIDs: ["FFF0"])
        let aptA8Dev = BLEDiscoveredDevice(id: "a8", name: "APT_A8_Controller", rssi: -64, advertisesNUS: false, advertisedServiceUUIDs: ["FFF0"])
        let aptAusiDev = BLEDiscoveredDevice(id: "au", name: "APT_AUSI_72", rssi: -65, advertisesNUS: false, advertisedServiceUUIDs: ["FFF0"])
        let ninebotNUS = BLEDiscoveredDevice(id: "nb", name: "N4GSD2501A1234", rssi: -55, advertisesNUS: true, advertisedServiceUUIDs: [NinebotNUSConstants.serviceUUID])
        XCTAssertEqual(ExternalControllerRegistry.matchedKind(for: lbDev), .lingbo)
        XCTAssertEqual(ExternalControllerRegistry.matchedKind(for: aptA8Dev), .aptA8)
        XCTAssertEqual(ExternalControllerRegistry.matchedKind(for: aptAusiDev), .aptAusi)
        XCTAssertNil(ExternalControllerRegistry.matchedKind(for: ninebotNUS))
        XCTAssertFalse(ExternalControllerRegistry.allCandidateServiceUUIDs.contains(NinebotNUSConstants.serviceUUID.uppercased()))

        // 5. Backward-compatible ExternalControllerConfig JSON without lingboBondPassword
        let oldJson = #"{"enabled":true,"kind":"lingbo","deviceNameHint":"LingBo_72182"}"#
        let decoded = try JSONDecoder().decode(ExternalControllerConfig.self, from: Data(oldJson.utf8))
        XCTAssertEqual(decoded.kind, .lingbo)
        XCTAssertEqual(decoded.lingboBondPassword, "")
    }

    func testLingBoAndAPTCodexReviewRegressions() throws {
        let now = Date()

        // P1 #1: A8 ambiguous LE frame withheld on cold start; once session layout locks, exact same frame decodes cleanly
        let a8Cfg = ExternalControllerConfig(
            enabled: true,
            kind: .aptA8,
            deviceNameHint: "APT_A8_LE",
            wheelCircumferenceMeters: 1.42,
            gearRatio: 1.0,
            speedCalibrationFactor: 1.0
        )
        let ambiguousParkedLE = MockAPTFrameBuilder.buildA8RealtimeFrame(
            prefixBytes: [0x24, 0x01],
            littleEndian: true,
            voltageVolts: 77.0, // 0x0302 -> LE bytes 02,03; BE reads 0x0203 = 51.5V (symmetric score!)
            busCurrentAmps: 0.0,
            rpm: 0,
            mosTempC: 30,
            motorTempC: 35,
            phasePeakAmps: 0.0,
            throttleVolts: 0.0,
            appendNewline: true
        )
        let ambParsed = try XCTUnwrap(APTA8Codec.parseFrame(String(decoding: ambiguousParkedLE, as: UTF8.self)))
        XCTAssertNil(
            APTA8Codec.parseRealtimePayload(ambParsed.payload),
            "Cold-start ambiguous LE/BE frame must be withheld rather than guessing BE"
        )
        // Codex counterexample (77V, 1A, 5RPM, peak=0, thrV=0): BE reads 256A with peak=0 & iqAct=0 -> penalized, LE wins!
        let codexLE = MockAPTFrameBuilder.buildA8RealtimeFrame(
            prefixBytes: [0x24, 0x01],
            littleEndian: true,
            voltageVolts: 77.0,
            busCurrentAmps: 1.0,
            rpm: 5,
            mosTempC: 30,
            motorTempC: 35,
            phasePeakAmps: 0.0,
            throttleVolts: 0.0,
            appendNewline: true
        )
        let codexParsed = try XCTUnwrap(APTA8Codec.parseFrame(String(decoding: codexLE, as: UTF8.self)))
        if let codexSample = APTA8Codec.parseRealtimePayload(codexParsed.payload) {
            XCTAssertTrue(codexSample.isLittleEndian, "Must NEVER decode LE 77V/1A/5RPM as BE 51.5V/256A/1280RPM")
            XCTAssertEqual(codexSample.voltageVolts, 77.0, accuracy: 0.05)
            XCTAssertEqual(codexSample.busCurrentAmps, 1.0, accuracy: 0.05)
            XCTAssertEqual(codexSample.rawRpm, 5)
        }
        // Session lock progression: withheld cold-start -> unambiguous LE locks session -> exact same frame now decodes!
        let lockDriver = APTControllerDriver(kind: .aptA8)
        var lockTel = ExternalControllerTelemetry()
        let withheldRes = lockDriver.ingestNotification(ambiguousParkedLE, into: &lockTel, config: a8Cfg, now: now, uptime: 1.0)
        XCTAssertFalse(withheldRes.telemetryUpdated)
        XCTAssertNil(lockTel.packVoltageVolts)

        let unambiguousLE = MockAPTFrameBuilder.buildA8RealtimeFrame(
            prefixBytes: [0x24, 0x01],
            littleEndian: true,
            voltageVolts: 76.5,
            busCurrentAmps: 14.0,
            rpm: 180,
            mosTempC: 34,
            motorTempC: 42,
            phasePeakAmps: 45.0,
            throttleVolts: 1.25,
            appendNewline: true
        )
        let lockedRes = lockDriver.ingestNotification(unambiguousLE, into: &lockTel, config: a8Cfg, now: now, uptime: 1.1)
        XCTAssertTrue(lockedRes.telemetryUpdated)
        XCTAssertEqual(lockTel.packVoltageVolts ?? 0, 76.5, accuracy: 0.05)

        let unlockedAfterConfirm = lockDriver.ingestNotification(ambiguousParkedLE, into: &lockTel, config: a8Cfg, now: now, uptime: 1.2)
        XCTAssertTrue(unlockedAfterConfirm.telemetryUpdated)
        XCTAssertEqual(lockTel.packVoltageVolts ?? 0, 77.0, accuracy: 0.05)
        XCTAssertEqual(lockTel.lineCurrentAmps ?? 0, 0.0, accuracy: 0.05)

        // P1 #2: Exhaustive byte-split invariance for APTA8FrameAccumulator across ALL split positions
        // Case A: Frame whose early prefix satisfies [sum, 255-sum]
        let earlyPrefixBytes: [UInt8] = [0x02, 0x01, 0x22, 0x0A, 0x2A, 0x59, 0xA6, 0x11, 0x22, 0x33]
        let earlyPrefixFrame = Data((APTA8Codec.buildFrame(fields: earlyPrefixBytes.map { String(format: "%02X", $0) }) + "\r\n").utf8)
        // Case B: Frame containing literal `,A8,` inside payload (42.4V = 0x01A8)
        let literalA8Frame = MockAPTFrameBuilder.buildA8RealtimeFrame(
            prefixBytes: [0x24, 0x01],
            littleEndian: false,
            voltageVolts: 42.4,
            busCurrentAmps: 15.0,
            rpm: 300,
            mosTempC: 35,
            motorTempC: 45,
            phasePeakAmps: 42.4,
            appendNewline: true
        )
        // Case C: Truncated frame ending in `,` immediately followed by real A8 frame
        let truncatedThenReal = Data("A8,24,01,02,FF,".utf8) + literalA8Frame

        for (label, stream) in [("earlyPrefix", earlyPrefixFrame), ("literalA8", literalA8Frame), ("truncatedComma", truncatedThenReal)] {
            let baselineAcc = APTA8FrameAccumulator()
            let baseline = baselineAcc.feed(stream).frames
            XCTAssertEqual(baseline.count, 1, "Baseline for \(label) must yield exactly 1 frame")
            for splitAt in 1..<stream.count {
                let acc = APTA8FrameAccumulator()
                let r1 = acc.feed(stream.subdata(in: 0..<splitAt))
                let r2 = acc.feed(stream.subdata(in: splitAt..<stream.count))
                let all = r1.frames + r2.frames
                XCTAssertEqual(all, baseline, "Split at byte \(splitAt) diverged for \(label)")
            }
        }

        // P1 #3: Legacy APT strict 0xDF framing, parameter-header rejection, misaligned 0xF2 recovery, and warmup tier lock
        let legacyCfg = ExternalControllerConfig(enabled: true, kind: .aptLegacy, deviceNameHint: "APTNeoPolo")
        let paramHeaderF2 = MockAPTFrameBuilder.buildLegacyRealtimeFrame(head: 0xF2, voltageVolts: 72.0, busCurrentAmps: 10.0, rpm: 300, mosTempC: 40, motorTempC: 55)
        let paramHeaderF0 = MockAPTFrameBuilder.buildLegacyRealtimeFrame(head: 0xF0, voltageVolts: 72.0, busCurrentAmps: 10.0, rpm: 300, mosTempC: 40, motorTempC: 55)
        let accLegacy = APTLegacyFrameAccumulator()
        XCTAssertTrue(accLegacy.feed(paramHeaderF2 + paramHeaderF0).frames.isEmpty, "Parameter-table headers 0xF2/0xF0 must never decode as realtime")

        // Misaligned stream (first 4 bytes lost, 0xF2 byte inside current field) followed by 2 valid 0xDF frames
        let goodDF = MockAPTFrameBuilder.buildLegacyRealtimeFrame(
            head: 0xDF,
            voltageVolts: 72.0,
            busCurrentAmps: 24.2, // 242 = 0x00F2 -> byte[4] = 0xF2!
            rpm: 300,
            mosTempC: 40,
            motorTempC: 55
        )
        let misaligned = goodDF.dropFirst(4) + goodDF + goodDF
        let resynced = accLegacy.feed(Data(misaligned))
        XCTAssertEqual(resynced.frames.count, 2, "Must skip misaligned 0xF2 and recover onto 0xDF frames with boundary confirmation")
        XCTAssertTrue(resynced.frames.allSatisfy { $0[0] == 0xDF })

        // Warmup frames (< 3) must NOT prematurely lock tier
        let tierDriver = APTControllerDriver(kind: .aptLegacy)
        var tierTel = ExternalControllerTelemetry()
        _ = tierDriver.initialReadOnlyFrames(config: legacyCfg)
        _ = tierDriver.ingestNotification(goodDF + goodDF, into: &tierTel, config: legacyCfg, now: now, uptime: 10.2)
        let afterWarmupStall = tierDriver.nextReadOnlyFrames(
            uptime: 12.1, connectedAtUptime: 10.0, lastValidFrameUptime: nil,
            lastWriteUptime: 12.0, currentTelemetry: tierTel, config: legacyCfg
        )
        XCTAssertEqual(afterWarmupStall.frames.first?.data, APTBLEConstants.cmdRealtimeV6, "Must still advance tier when only warmup frames arrived")

        // P1 #7: Ninebot NUS isolation on matching AND client connect
        let aptWithNus = BLEDiscoveredDevice(
            id: "fake-apt",
            name: "APT-72V",
            rssi: -60,
            advertisesNUS: true,
            advertisedServiceUUIDs: [NinebotNUSConstants.serviceUUID]
        )
        XCTAssertNil(ExternalControllerRegistry.matchedKind(for: aptWithNus), "NUS-advertising device must never match APT")
        let nbTransport = MockControllerBLETransport()
        let nbClient = ExternalControllerBLEClient(transport: nbTransport)
        nbClient.connect(config: ExternalControllerConfig(enabled: true, kind: .aptLegacy, deviceNameHint: "N4GSD2501A1234"))
        nbClient.syncBarrier()
        XCTAssertEqual(nbTransport.connectCount, 0, "Client must refuse connecting to a Ninebot SN")
        if case .error = nbClient.state {
            // expected
        } else {
            XCTFail("Expected .error state when connecting to Ninebot SN, got \(nbClient.state)")
        }

        // P1 #8: Info-only A8 frame & 0x20-only LingBo reply must NOT count as realtime liveness (still triggers write-mode flip!)
        let a8SilentTransport = MockControllerBLETransport()
        var a8Clock: TimeInterval = 100.0
        let a8ClockLock = NSLock()
        let a8Client = ExternalControllerBLEClient(
            transport: a8SilentTransport,
            timing: ExternalControllerBLEClient.TimingConfig(
                staleFrameTimeoutSec: 6.0,
                watchdogTickSec: 0.04,
                reconnectBaseDelaySec: 0.2,
                reconnectMaxDelaySec: 0.4,
                writeModeFlipTimeoutSec: 0.2
            ),
            uptimeProvider: { a8ClockLock.withLock { a8Clock } }
        )
        a8Client.connect(config: a8Cfg)
        a8Client.syncBarrier()
        a8Client.syncBarrier()
        // Feed non-realtime info reply only -> increments validFrames but NOT lastRealtimeUptime
        a8SilentTransport.simulateNotification(Data((APTBLEConstants.a8InitFrameString + "\r\n").utf8))
        a8Client.syncBarrier()
        XCTAssertGreaterThanOrEqual(a8Client.frameStats.valid, 1)
        // Advance past writeModeFlipTimeoutSec + extraHandshakeGraceSec (0.2 + 0.0 for A8)
        a8ClockLock.withLock { a8Clock = 101.6 }
        let flipDeadline = Date().addingTimeInterval(1.0)
        while Date() < flipDeadline && !a8SilentTransport.writtenPreferWithResponseModes.contains(true) {
            Thread.sleep(forTimeInterval: 0.02)
        }
        XCTAssertTrue(a8SilentTransport.writtenPreferWithResponseModes.contains(true), "Info-only A8 reply must not suppress write-mode flip")
        a8Client.disconnect()
        a8Client.syncBarrier()

        // P1 #9: Atomic updateConfig switching kind / device reconnects cleanly and never writes new-driver frames to old link
        let switchTransport = MockControllerBLETransport()
        let switchClient = ExternalControllerBLEClient(transport: switchTransport)
        switchClient.connect(config: ExternalControllerConfig(enabled: true, kind: .aptLegacy, deviceNameHint: "APT_OLD"))
        switchClient.syncBarrier()
        switchClient.syncBarrier()
        XCTAssertEqual(switchTransport.connectCount, 1)
        XCTAssertEqual(switchTransport.lastConnectedNameHint, "APT_OLD")
        switchTransport.clearRecordedWrites()
        switchClient.updateConfig(ExternalControllerConfig(enabled: true, kind: .lingbo, deviceNameHint: "LingBo_NEW", lingboBondPassword: "012345"))
        switchClient.syncBarrier()
        switchClient.syncBarrier()
        XCTAssertEqual(switchTransport.connectCount, 2, "Switching kind/target while active must reconnect atomically")
        XCTAssertEqual(switchTransport.lastConnectedNameHint, "LingBo_NEW")
        XCTAssertEqual(switchTransport.lastConnectedProfile?.preSubscribeAuxiliaryPayload, Data("AT+BOND=012345\r\n".utf8))
        switchClient.disconnect()
        switchClient.syncBarrier()

        // P2 #11: APT write-mode flip resets tier dwell so new mode gets full 1.8s on tier 0
        let flipTierDriver = APTControllerDriver(kind: .aptLegacy)
        _ = flipTierDriver.initialReadOnlyFrames(config: legacyCfg)
        _ = flipTierDriver.nextReadOnlyFrames(uptime: 10.1, connectedAtUptime: 10.0, lastValidFrameUptime: nil, lastWriteUptime: 10.0, currentTelemetry: ExternalControllerTelemetry(), config: legacyCfg)
        flipTierDriver.onWriteModeFlipped(uptime: 11.5)
        let afterFlip = flipTierDriver.nextReadOnlyFrames(uptime: 12.2, connectedAtUptime: 10.0, lastValidFrameUptime: nil, lastWriteUptime: 11.5, currentTelemetry: ExternalControllerTelemetry(), config: legacyCfg)
        XCTAssertEqual(afterFlip.frames.first?.data, APTBLEConstants.cmdRealtimeV5, "Write-mode flip must reset tier dwell back to tier 0")

        // P2 #12: LingBo iBase=0 keeps default 512 & retries 0x20; out-of-range voltage/temp clears live fields & power; short frame clears gear
        let lbCfg = ExternalControllerConfig(enabled: true, kind: .lingbo, deviceNameHint: "LingBo_72")
        let lbDriver = LingBoControllerDriver()
        var lbTel = ExternalControllerTelemetry()
        let zeroIBase = MockLingBoFrameBuilder.motorCoeffReply(iBase: 0)
        _ = lbDriver.ingestNotification(zeroIBase, into: &lbTel, config: lbCfg, now: now, uptime: 10.0)
        // Because iBase=0 was rejected, 0x20 should still be retried after 3.0s
        let retryCoeff = lbDriver.nextReadOnlyFrames(uptime: 13.5, connectedAtUptime: 10.0, lastValidFrameUptime: 10.0, lastWriteUptime: 10.0, currentTelemetry: lbTel, config: lbCfg)
        XCTAssertEqual(retryCoeff.frames.first?.data, LingBoBLEConstants.readMotorCoeffPacket, "Zero iBase must NOT mark motor coeffs as loaded")

        let validLong = MockLingBoFrameBuilder.realtimeReply(rpm: 400, phaseCurrentSq: 10_000, voltageVolts: 72.0, busCurrentAmps: 20.0, mosTempC: 40, motorTempC: 55, gear: 3, longFrame: true)
        _ = lbDriver.ingestNotification(validLong, into: &lbTel, config: lbCfg, now: now, uptime: 14.0)
        XCTAssertEqual(lbTel.gear, 3)
        XCTAssertEqual(lbTel.packVoltageVolts ?? 0, 72.0, accuracy: 0.05)
        // Out-of-range voltage (155V > 150V) and mosTemp (170°C > 160°C) on short frame must clear stale voltage/power/mosTemp/gear!
        let badRangeShort = MockLingBoFrameBuilder.realtimeReply(rpm: 400, phaseCurrentSq: 10_000, voltageVolts: 155.0, busCurrentAmps: 25.0, mosTempC: 170, motorTempC: 55, gear: nil, longFrame: false)
        _ = lbDriver.ingestNotification(badRangeShort, into: &lbTel, config: lbCfg, now: now, uptime: 14.1)
        XCTAssertNil(lbTel.packVoltageVolts, "Out-of-range voltage must clear stale voltage")
        XCTAssertNil(lbTel.powerWatts, "Out-of-range voltage must clear power rather than mixing stale voltage with new current")
        XCTAssertNil(lbTel.controllerTempC, "Out-of-range MOS temp must clear stale temp")
        XCTAssertNil(lbTel.gear, "Short frame without gear byte must clear stale gear")

        // P2 #13: Strict APT token boundaries & neutral scanner badge
        let usbAdapter = BLEDiscoveredDevice(id: "usb", name: "USB Adapter", rssi: -60, advertisesNUS: false)
        let hexSuffixAPT = BLEDiscoveredDevice(id: "hex", name: "APT-72-7FA8", rssi: -60, advertisesNUS: false)
        let realA8 = BLEDiscoveredDevice(id: "a8", name: "APT_A8_72", rssi: -60, advertisesNUS: false)
        XCTAssertNil(ExternalControllerRegistry.matchedKind(for: usbAdapter), "'USB Adapter' must not false-match APT")
        XCTAssertNil(ExternalControllerRegistry.scannerBadgeText(for: usbAdapter))
        XCTAssertEqual(ExternalControllerRegistry.matchedKind(for: hexSuffixAPT), .aptLegacy)
        XCTAssertFalse(APTControllerDriver.hasExplicitVariantHint(deviceName: hexSuffixAPT.name))
        XCTAssertEqual(ExternalControllerRegistry.scannerBadgeText(for: hexSuffixAPT), "APT 控制器")
        XCTAssertTrue(APTControllerDriver.hasExplicitVariantHint(deviceName: realA8.name))
        XCTAssertEqual(ExternalControllerRegistry.scannerBadgeText(for: realA8), "APT 新版控制器")

        // P2 #14: Strict 6-digit LingBo PIN normalization
        XCTAssertEqual(ExternalControllerConfig(lingboBondPassword: "012345").normalized().lingboBondPassword, "012345")
        XCTAssertEqual(ExternalControllerConfig(lingboBondPassword: "1234567").normalized().lingboBondPassword, "")
        XCTAssertEqual(ExternalControllerConfig(lingboBondPassword: "12ab56").normalized().lingboBondPassword, "")
        XCTAssertNil(LingBoBLEConstants.makeBondPayload(password: "12ab3456"))

        // --- Codex Round-2 Repro Regression Guards ---

        // Repro #1: Valid 25.8V / 5 RPM LE frame must NEVER lock BE (51.3V / 1280 RPM / 109.1 km/h)!
        let lowVolt5RpmLE = MockAPTFrameBuilder.buildA8RealtimeFrame(
            prefixBytes: [0x24, 0x01],
            littleEndian: true,
            voltageVolts: 25.8, // 0x0102 -> LE 02,01; BE reads 0x0201 = 51.3V
            busCurrentAmps: 0.0,
            rpm: 5,             // LE 05,00; BE reads 1280 RPM (109.1 km/h!)
            mosTempC: 30,
            motorTempC: 35,
            phasePeakAmps: 0.0,
            throttleVolts: 0.0,
            appendNewline: true
        )
        let r2Driver = APTControllerDriver(kind: .aptA8)
        var r2Tel = ExternalControllerTelemetry()
        let r2First = r2Driver.ingestNotification(lowVolt5RpmLE, into: &r2Tel, config: a8Cfg, now: now, uptime: 50.0)
        XCTAssertFalse(r2First.telemetryUpdated, "25.8V/5RPM LE frame does not eliminate BE -> must withhold rather than locking BE")
        XCTAssertNil(r2Tel.speedKmh)
        let r2Confirm = r2Driver.ingestNotification(unambiguousLE, into: &r2Tel, config: a8Cfg, now: now, uptime: 50.1)
        XCTAssertTrue(r2Confirm.telemetryUpdated)
        XCTAssertEqual(r2Tel.packVoltageVolts ?? 0, 76.5, accuracy: 0.05)
        let r2Second = r2Driver.ingestNotification(lowVolt5RpmLE, into: &r2Tel, config: a8Cfg, now: now, uptime: 50.2)
        XCTAssertTrue(r2Second.telemetryUpdated)
        XCTAssertEqual(r2Tel.packVoltageVolts ?? 0, 25.8, accuracy: 0.05)
        XCTAssertEqual(r2Tel.motorRpm ?? 0, 5.0, accuracy: 0.01)

        // Repro #2: Truncated `A8,02,01,` prefix + 3 valid A8 frames WITHOUT newlines must resync & emit 2 closed frames immediately!
        let nf1 = MockAPTFrameBuilder.buildA8RealtimeFrame(prefixBytes: [0x24, 0x01], littleEndian: true, voltageVolts: 72.1, busCurrentAmps: 10.0, rpm: 100, mosTempC: 30, motorTempC: 35, phasePeakAmps: 20.0, throttleVolts: 1.0, appendNewline: false)
        let nf2 = MockAPTFrameBuilder.buildA8RealtimeFrame(prefixBytes: [0x24, 0x01], littleEndian: true, voltageVolts: 72.2, busCurrentAmps: 11.0, rpm: 110, mosTempC: 30, motorTempC: 35, phasePeakAmps: 22.0, throttleVolts: 1.1, appendNewline: false)
        let nf3 = MockAPTFrameBuilder.buildA8RealtimeFrame(prefixBytes: [0x24, 0x01], littleEndian: true, voltageVolts: 72.3, busCurrentAmps: 12.0, rpm: 120, mosTempC: 30, motorTempC: 35, phasePeakAmps: 24.0, throttleVolts: 1.2, appendNewline: false)
        let nfAcc = APTA8FrameAccumulator()
        let nfRes = nfAcc.feed(Data("A8,02,01,".utf8) + nf1 + nf2 + nf3)
        XCTAssertEqual(nfRes.frames.count, 2, "Must recover past truncated prefix and emit 2 closed frames without waiting for newline")
        let nfFinal = nfAcc.feed(Data("\n".utf8))
        XCTAssertEqual(nfFinal.frames.count, 1, "Trailing 3rd frame emits upon newline")

        // Repro #3: Legacy APT boundary confirmation must be 100% chunk-size invariant!
        let badSecondFrame = Data([0xDF] + [UInt8](repeating: 0xFF, count: 31))
        let legacyStreamBad2 = Data([0x01, 0x02, 0x03]) + goodDF + badSecondFrame
        let wholeBadRes = APTLegacyFrameAccumulator().feed(legacyStreamBad2).frames.count
        XCTAssertEqual(wholeBadRes, 0)
        // Splitting immediately after the 0xDF byte of badSecondFrame MUST yield the exact same 0 frames!
        let splitAtNextHead = 3 + 32 + 1
        let splitBadAcc = APTLegacyFrameAccumulator()
        let splitBadCount = splitBadAcc.feed(legacyStreamBad2.subdata(in: 0..<splitAtNextHead)).frames.count
            + splitBadAcc.feed(legacyStreamBad2.subdata(in: splitAtNextHead..<legacyStreamBad2.count)).frames.count
        XCTAssertEqual(splitBadCount, wholeBadRes, "Legacy boundary confirmation must never depend on chunk split point")

        // Repro #6: Stale `onConnected` from previous attemptToken queued behind target change is dropped!
        let staleTransport = MockControllerBLETransport()
        let staleClient = ExternalControllerBLEClient(transport: staleTransport)
        var reportedDeviceIDs: [String] = []
        let reportedLock = NSLock()
        staleClient.onConnectedDeviceUpdated = { _, devID in
            reportedLock.withLock { reportedDeviceIDs.append(devID) }
        }
        staleClient.connect(config: ExternalControllerConfig(enabled: true, kind: .aptLegacy, deviceNameHint: "APT_OLD", preferredDeviceID: "OLD-ID"))
        staleClient.syncBarrier()
        staleClient.syncBarrier()
        let oldAttempt = staleTransport.lastAttemptToken
        staleTransport.clearRecordedWrites()
        staleClient.updateConfig(ExternalControllerConfig(enabled: true, kind: .aptA8, deviceNameHint: "APT_A8_NEW", preferredDeviceID: "NEW-ID"))
        // Immediately inject a stale onConnected from oldAttempt
        staleTransport.simulateStaleConnected(attemptToken: oldAttempt, deviceName: "APT_OLD", deviceID: "OLD-ID")
        staleClient.syncBarrier()
        staleClient.syncBarrier()
        let idsSnapshot = reportedLock.withLock { reportedDeviceIDs }
        XCTAssertEqual(idsSnapshot, ["OLD-ID", "NEW-ID"], "Stale onConnected from replaced attempt must NOT re-emit OLD-ID")
        XCTAssertEqual(staleTransport.writtenFrames.filter { $0 == APTBLEConstants.a8InitPacket }.count, 1, "New driver init must be sent exactly once")
        staleClient.disconnect()
        staleClient.syncBarrier()

        // Repro #7 & #11: Zero Ninebot NUS UUID in APT/LingBo/Suniu profiles + exact 20ms APT tick for 80ms/100ms/120ms
        XCTAssertFalse(APTBLEConstants.fallbackServiceUUIDs.contains(NinebotNUSConstants.serviceUUID))
        XCTAssertFalse(LingBoBLEConstants.fallbackServiceUUIDs.contains(NinebotNUSConstants.serviceUUID))
        XCTAssertFalse(SuniuBLEConstants.fallbackServiceUUIDs.contains(NinebotNUSConstants.serviceUUID))
        XCTAssertEqual(APTControllerDriver(kind: .aptLegacy).preferredTickIntervalSec, 0.02, accuracy: 0.001)
        XCTAssertEqual(APTControllerDriver(kind: .aptAusi).preferredTickIntervalSec, 0.02, accuracy: 0.001)
        XCTAssertEqual(APTControllerDriver(kind: .aptA8).preferredTickIntervalSec, 0.02, accuracy: 0.001)

        // --- Codex Round-3 Repro Regression Guards ---

        // Repro #1b: Valid LE frame (37.8V, 2.3A, -77 RPM) at offset 6 with prefix [01,02,24,01,03,02]
        // must NEVER lock onto offset 4 (51.5V, 37.8A, 23 RPM) via marker bonus!
        let offsetAmbiguousLE = MockAPTFrameBuilder.buildA8RealtimeFrame(
            prefixBytes: [0x01, 0x02, 0x24, 0x01, 0x03, 0x02],
            littleEndian: true,
            voltageVolts: 37.8,
            busCurrentAmps: 2.3,
            rpm: -77,
            mosTempC: 35,
            motorTempC: 40,
            phasePeakAmps: 45.0,
            throttleVolts: 0.90,
            appendNewline: true
        )
        let offParsed = try XCTUnwrap(APTA8Codec.parseFrame(String(decoding: offsetAmbiguousLE, as: UTF8.self)))
        if let parsedSample = APTA8Codec.parseRealtimePayload(offParsed.payload) {
            XCTAssertEqual(parsedSample.offset, 6, "Must NEVER lock onto wrong offset 4")
            XCTAssertEqual(parsedSample.voltageVolts, 37.8, accuracy: 0.05)
        }

        // Repro #14b: Name-only LingBo connection pins resolved peripheral ID in activeConfig before automatic reconnect!
        let pinTransport = MockControllerBLETransport()
        pinTransport.simulatedDeviceID = "LB-RESOLVED-01"
        let pinClient = ExternalControllerBLEClient(
            transport: pinTransport,
            timing: ExternalControllerBLEClient.TimingConfig(
                staleFrameTimeoutSec: 5.0,
                watchdogTickSec: 0.05,
                reconnectBaseDelaySec: 0.05,
                reconnectMaxDelaySec: 0.1,
                writeModeFlipTimeoutSec: 2.0
            )
        )
        pinClient.connect(config: ExternalControllerConfig(
            enabled: true,
            kind: .lingbo,
            deviceNameHint: "LingBo_Generic",
            preferredDeviceID: nil,
            lingboBondPassword: "012345"
        ))
        pinClient.syncBarrier()
        pinClient.syncBarrier()
        XCTAssertNil(pinTransport.lastConnectedDeviceID)
        // Unexpected disconnect triggers automatic reconnect which MUST now carry resolved "LB-RESOLVED-01"
        pinTransport.simulateUnexpectedDisconnect(reason: "瞬断")
        let pinReconnectDeadline = Date().addingTimeInterval(1.0)
        while Date() < pinReconnectDeadline && pinTransport.connectCount < 2 {
            Thread.sleep(forTimeInterval: 0.02)
        }
        XCTAssertGreaterThanOrEqual(pinTransport.connectCount, 2)
        XCTAssertEqual(pinTransport.lastConnectedDeviceID, "LB-RESOLVED-01", "Automatic reconnect must pin resolved ID to protect LingBo PIN")
        pinClient.disconnect()
        pinClient.syncBarrier()
    }

    func testBackgroundPowerPolicyAndVideoDemandGate() throws {
        // 1. BackgroundPowerPolicy render loop gate
        XCTAssertTrue(BackgroundPowerPolicy.shouldRunRenderLoop(
            appForeground: true,
            isStreaming: false,
            streamerAcceptsVideoFrames: false,
            hasHTTPStreamClients: false
        ))
        XCTAssertFalse(BackgroundPowerPolicy.shouldRunRenderLoop(
            appForeground: false,
            isStreaming: false,
            streamerAcceptsVideoFrames: false,
            hasHTTPStreamClients: false
        ))
        XCTAssertFalse(BackgroundPowerPolicy.shouldRunRenderLoop(
            appForeground: false,
            isStreaming: true,
            streamerAcceptsVideoFrames: false,
            hasHTTPStreamClients: false
        ))
        XCTAssertTrue(BackgroundPowerPolicy.shouldRunRenderLoop(
            appForeground: false,
            isStreaming: true,
            streamerAcceptsVideoFrames: true,
            hasHTTPStreamClients: false
        ))
        XCTAssertTrue(BackgroundPowerPolicy.shouldRunRenderLoop(
            appForeground: false,
            isStreaming: false,
            streamerAcceptsVideoFrames: false,
            hasHTTPStreamClients: true
        ))

        // 2. BackgroundPowerPolicy BLE standby & sensor pause
        XCTAssertTrue(BackgroundPowerPolicy.shouldUseBLEBackgroundStandby(
            appForeground: false,
            isStreaming: false,
            hasHTTPStreamClients: false,
            powerSavingEnabled: true
        ))
        XCTAssertFalse(BackgroundPowerPolicy.shouldUseBLEBackgroundStandby(
            appForeground: false,
            isStreaming: false,
            hasHTTPStreamClients: false,
            powerSavingEnabled: false
        ))
        XCTAssertFalse(BackgroundPowerPolicy.shouldUseBLEBackgroundStandby(
            appForeground: true,
            isStreaming: false,
            hasHTTPStreamClients: false,
            powerSavingEnabled: true
        ))
        XCTAssertFalse(BackgroundPowerPolicy.shouldUseBLEBackgroundStandby(
            appForeground: false,
            isStreaming: true,
            hasHTTPStreamClients: false,
            powerSavingEnabled: true
        ))
        XCTAssertFalse(BackgroundPowerPolicy.shouldUseBLEBackgroundStandby(
            appForeground: false,
            isStreaming: false,
            hasHTTPStreamClients: true,
            powerSavingEnabled: true
        ))
        XCTAssertTrue(BackgroundPowerPolicy.shouldPauseSensorsInBackground(appForeground: false, isStreaming: false))
        XCTAssertFalse(BackgroundPowerPolicy.shouldPauseSensorsInBackground(appForeground: false, isStreaming: true))
        XCTAssertFalse(BackgroundPowerPolicy.shouldPauseSensorsInBackground(appForeground: true, isStreaming: false))
        XCTAssertFalse(BackgroundPowerPolicy.shouldPauseSensorsInBackground(
            appForeground: false, isStreaming: false, hasHTTPStreamClients: true, powerSavingEnabled: true
        ))
        XCTAssertFalse(BackgroundPowerPolicy.shouldPauseSensorsInBackground(
            appForeground: false, isStreaming: false, hasHTTPStreamClients: false, powerSavingEnabled: false
        ))

        // 3. NinebotStreamer.shouldAcceptVideoFrame full codec matrix
        // Stopped / awaitingLink / unsupportedDashboard always block
        XCTAssertFalse(NinebotStreamer.shouldAcceptVideoFrame(
            active: false, codec: .h264UDP, awaitingLink: false, unsupportedDashboardDetected: false,
            isConnected: true, portConflictDetected: false, powerSavingEnabled: true,
            elapsedSinceStartSec: 1.0, hasKcpSession: false, zeehoConnected: false
        ))
        XCTAssertFalse(NinebotStreamer.shouldAcceptVideoFrame(
            active: true, codec: .h264UDP, awaitingLink: true, unsupportedDashboardDetected: false,
            isConnected: true, portConflictDetected: false, powerSavingEnabled: false,
            elapsedSinceStartSec: 1.0, hasKcpSession: false, zeehoConnected: false
        ))
        XCTAssertFalse(NinebotStreamer.shouldAcceptVideoFrame(
            active: true, codec: .h264UDP, awaitingLink: false, unsupportedDashboardDetected: true,
            isConnected: true, portConflictDetected: false, powerSavingEnabled: false,
            elapsedSinceStartSec: 1.0, hasKcpSession: false, zeehoConnected: false
        ))

        // 5-inch H.264/UDP: 5.0s startup grace, then heartbeat-gated when powerSaving ON, open on portConflict or powerSaving OFF
        XCTAssertTrue(NinebotStreamer.shouldAcceptVideoFrame(
            active: true, codec: .h264UDP, awaitingLink: false, unsupportedDashboardDetected: false,
            isConnected: false, portConflictDetected: false, powerSavingEnabled: true,
            elapsedSinceStartSec: 4.9, hasKcpSession: false, zeehoConnected: false
        ))
        XCTAssertFalse(NinebotStreamer.shouldAcceptVideoFrame(
            active: true, codec: .h264UDP, awaitingLink: false, unsupportedDashboardDetected: false,
            isConnected: false, portConflictDetected: false, powerSavingEnabled: true,
            elapsedSinceStartSec: 5.0, hasKcpSession: false, zeehoConnected: false
        ))
        XCTAssertTrue(NinebotStreamer.shouldAcceptVideoFrame(
            active: true, codec: .h264UDP, awaitingLink: false, unsupportedDashboardDetected: false,
            isConnected: true, portConflictDetected: false, powerSavingEnabled: true,
            elapsedSinceStartSec: 10.0, hasKcpSession: false, zeehoConnected: false
        ))
        XCTAssertTrue(NinebotStreamer.shouldAcceptVideoFrame(
            active: true, codec: .h264UDP, awaitingLink: false, unsupportedDashboardDetected: false,
            isConnected: false, portConflictDetected: true, powerSavingEnabled: true,
            elapsedSinceStartSec: 10.0, hasKcpSession: false, zeehoConnected: false
        ))
        XCTAssertTrue(NinebotStreamer.shouldAcceptVideoFrame(
            active: true, codec: .h264UDP, awaitingLink: false, unsupportedDashboardDetected: false,
            isConnected: false, portConflictDetected: false, powerSavingEnabled: false,
            elapsedSinceStartSec: 10.0, hasKcpSession: false, zeehoConnected: false
        ))

        // 4.3-inch JPEG/UDP, 7-inch KCP, Zeeho TCP always require readiness even if powerSaving OFF
        XCTAssertFalse(NinebotStreamer.shouldAcceptVideoFrame(
            active: true, codec: .jpegUDP, awaitingLink: false, unsupportedDashboardDetected: false,
            isConnected: false, portConflictDetected: false, powerSavingEnabled: false,
            elapsedSinceStartSec: 0.5, hasKcpSession: false, zeehoConnected: false
        ))
        XCTAssertTrue(NinebotStreamer.shouldAcceptVideoFrame(
            active: true, codec: .jpegUDP, awaitingLink: false, unsupportedDashboardDetected: false,
            isConnected: true, portConflictDetected: false, powerSavingEnabled: true,
            elapsedSinceStartSec: 10.0, hasKcpSession: false, zeehoConnected: false
        ))
        XCTAssertFalse(NinebotStreamer.shouldAcceptVideoFrame(
            active: true, codec: .h264KCP, awaitingLink: false, unsupportedDashboardDetected: false,
            isConnected: false, portConflictDetected: false, powerSavingEnabled: false,
            elapsedSinceStartSec: 0.5, hasKcpSession: false, zeehoConnected: false
        ))
        XCTAssertTrue(NinebotStreamer.shouldAcceptVideoFrame(
            active: true, codec: .h264KCP, awaitingLink: false, unsupportedDashboardDetected: false,
            isConnected: false, portConflictDetected: false, powerSavingEnabled: true,
            elapsedSinceStartSec: 10.0, hasKcpSession: true, zeehoConnected: false
        ))
        XCTAssertFalse(NinebotStreamer.shouldAcceptVideoFrame(
            active: true, codec: .h264ZeehoTCP, awaitingLink: false, unsupportedDashboardDetected: false,
            isConnected: false, portConflictDetected: false, powerSavingEnabled: false,
            elapsedSinceStartSec: 0.5, hasKcpSession: false, zeehoConnected: false
        ))
        XCTAssertTrue(NinebotStreamer.shouldAcceptVideoFrame(
            active: true, codec: .h264ZeehoTCP, awaitingLink: false, unsupportedDashboardDetected: false,
            isConnected: false, portConflictDetected: false, powerSavingEnabled: true,
            elapsedSinceStartSec: 10.0, hasKcpSession: false, zeehoConnected: true
        ))

        // Round-2 gates: missing videoSocket blocks UDP/KCP; explicit 5" grace overrides elapsed; 7" KCP unacked pauses at 2.0s
        XCTAssertFalse(NinebotStreamer.shouldAcceptVideoFrame(
            active: true, codec: .h264UDP, awaitingLink: false, unsupportedDashboardDetected: false,
            isConnected: true, portConflictDetected: false, powerSavingEnabled: false,
            elapsedSinceStartSec: 1.0, hasKcpSession: false, zeehoConnected: false,
            hasVideoSocket: false
        ))
        XCTAssertFalse(NinebotStreamer.shouldAcceptVideoFrame(
            active: true, codec: .jpegUDP, awaitingLink: false, unsupportedDashboardDetected: false,
            isConnected: true, portConflictDetected: false, powerSavingEnabled: false,
            elapsedSinceStartSec: 1.0, hasKcpSession: false, zeehoConnected: false,
            hasVideoSocket: false
        ))
        XCTAssertFalse(NinebotStreamer.shouldAcceptVideoFrame(
            active: true, codec: .h264KCP, awaitingLink: false, unsupportedDashboardDetected: false,
            isConnected: false, portConflictDetected: false, powerSavingEnabled: false,
            elapsedSinceStartSec: 1.0, hasKcpSession: true, zeehoConnected: false,
            hasVideoSocket: false
        ))
        XCTAssertTrue(NinebotStreamer.shouldAcceptVideoFrame(
            active: true, codec: .h264UDP, awaitingLink: false, unsupportedDashboardDetected: false,
            isConnected: false, portConflictDetected: false, powerSavingEnabled: true,
            elapsedSinceStartSec: 25.0, hasKcpSession: false, zeehoConnected: false,
            hasVideoSocket: true, inFiveInchGraceWindow: true
        ))
        XCTAssertFalse(NinebotStreamer.shouldAcceptVideoFrame(
            active: true, codec: .h264UDP, awaitingLink: false, unsupportedDashboardDetected: false,
            isConnected: false, portConflictDetected: false, powerSavingEnabled: true,
            elapsedSinceStartSec: 1.0, hasKcpSession: false, zeehoConnected: false,
            hasVideoSocket: true, inFiveInchGraceWindow: false
        ))
        XCTAssertTrue(NinebotStreamer.shouldAcceptVideoFrame(
            active: true, codec: .h264KCP, awaitingLink: false, unsupportedDashboardDetected: false,
            isConnected: false, portConflictDetected: false, powerSavingEnabled: true,
            elapsedSinceStartSec: 10.0, hasKcpSession: true, zeehoConnected: false,
            hasVideoSocket: true, kcpAcknowledged: false, kcpElapsedSec: 1.5
        ))
        XCTAssertFalse(NinebotStreamer.shouldAcceptVideoFrame(
            active: true, codec: .h264KCP, awaitingLink: false, unsupportedDashboardDetected: false,
            isConnected: false, portConflictDetected: false, powerSavingEnabled: true,
            elapsedSinceStartSec: 10.0, hasKcpSession: true, zeehoConnected: false,
            hasVideoSocket: true, kcpAcknowledged: false, kcpElapsedSec: 2.0
        ))
        XCTAssertTrue(NinebotStreamer.shouldAcceptVideoFrame(
            active: true, codec: .h264KCP, awaitingLink: false, unsupportedDashboardDetected: false,
            isConnected: false, portConflictDetected: false, powerSavingEnabled: true,
            elapsedSinceStartSec: 10.0, hasKcpSession: true, zeehoConnected: false,
            hasVideoSocket: true, kcpAcknowledged: true, kcpElapsedSec: 12.0
        ))

        // 4. NinebotBLETelemetryClient Scheme-A background standby mode
        XCTAssertEqual(NinebotBLETelemetryClient.TimingConfig.standard.backgroundStandbyPollIntervalSec, 2.0, accuracy: 0.001)

        let transport = MockBLETransport()
        let vehicle = try MockNinebotV2VehicleResponder(sn: Self.vecSN, bleKeyHex: Self.vecBLEKeyHex16)
        vehicle.setRegister(board: 0x01, register: 0x26, uint16LE: 280)    // 28.0 km/h
        vehicle.setRegister(board: 0x01, register: 0xBD, int16LE: 90)      // 900 W
        vehicle.setRegister(board: 0x01, register: 0xB2, uint16LE: 0xD803) // locked (bit1 = 1 -> poweredOff)
        vehicle.setRegister(board: 0x09, register: 0x03, uint16LE: 1)      // mainPower = ON fallback
        vehicle.attach(to: transport)

        let timing = NinebotBLETelemetryClient.TimingConfig(
            authTimeoutSec: 1.0,
            requestTimeoutSec: 0.08,
            pollIntervalSec: 0.01,
            backgroundStandbyPollIntervalSec: 0.22,
            registerCooldownSec: 5.0,
            maxRegisterCooldownSec: 30.0,
            maxConsecutiveTimeouts: 4,
            maxConsecutiveMACErrors: 2,
            reconnectBaseDelaySec: 0.1,
            reconnectMaxDelaySec: 0.2
        )
        let client = NinebotBLETelemetryClient(transport: transport, timing: timing)
        client.connect(credentials: NinebotBLECredentials(sn: Self.vecSN, bleKeyHex: Self.vecBLEKeyHex16), profile: .defaultTwoWheeler)
        let waitConn = Date().addingTimeInterval(2.0)
        while Date() < waitConn && !(client.state.isConnected && (client.telemetry.speedKmh ?? 0) > 20.0) {
            Thread.sleep(forTimeInterval: 0.01)
        }
        XCTAssertTrue(client.state.isConnected)

        // Enter Scheme-A standby -> wait one cycle to flush any in-flight active read, then audit reads
        client.setBackgroundStandbyMode(true)
        client.syncBarrier()
        Thread.sleep(forTimeInterval: 0.05)
        let standbyBaselineCount = vehicle.auditedRequests.count

        // Vehicle powers on (unlocks: bit1 = 0) while in background standby -> must still be detected!
        vehicle.setRegister(board: 0x01, register: 0xB2, uint16LE: 0xD801)
        Thread.sleep(forTimeInterval: 0.35)
        client.syncBarrier()
        let standbyReads = Array(vehicle.auditedRequests.dropFirst(standbyBaselineCount)).filter { !$0.isHandshake && $0.command == 0x01 }
        XCTAssertGreaterThanOrEqual(standbyReads.count, 1, "Standby must keep polling power/lock register")
        XCTAssertLessThanOrEqual(standbyReads.count, 4, "Standby must throttle cadence instead of 25Hz polling")
        XCTAssertTrue(
            standbyReads.allSatisfy {
                ($0.board == 0x01 && $0.register == 0xB2) ||
                ($0.board == 0x09 && $0.register == 0x03) ||
                ($0.board == 0x01 && $0.register == 0xB5)
            },
            "Standby must only poll power/battery registers, got: \(standbyReads.map { String(format: "0x%02X:0x%02X", $0.board, $0.register) })"
        )
        XCTAssertFalse(
            standbyReads.contains { ($0.board == 0x01 && $0.register == 0x26) || ($0.board == 0x01 && $0.register == 0xBD) },
            "Standby must never poll high-frequency speed or power registers"
        )
        XCTAssertEqual(client.telemetry.effectiveVehiclePoweredOn, true)

        // Exit standby -> immediately resumes high-frequency speed reads
        let resumeBaseline = vehicle.auditedRequests.count
        client.setBackgroundStandbyMode(false)
        let waitResume = Date().addingTimeInterval(1.0)
        var sawSpeedAfterResume = false
        while Date() < waitResume {
            let resumed = Array(vehicle.auditedRequests.dropFirst(resumeBaseline))
            if resumed.contains(where: { !$0.isHandshake && $0.command == 0x01 && $0.board == 0x01 && $0.register == 0x26 }) {
                sawSpeedAfterResume = true
                break
            }
            Thread.sleep(forTimeInterval: 0.01)
        }
        XCTAssertTrue(sawSpeedAfterResume, "Exiting standby must immediately resume speed polling")
        client.disconnect()
        client.syncBarrier()

        // 5. HTTPPreviewServer on-demand snapshot/status when 0 /stream clients are connected
        let server = HTTPPreviewServer()
        let readyExp = expectation(description: "HTTPPreviewServer ready")
        var boundPort: UInt16 = 0
        var snapshotCalls = 0
        var statusCalls = 0
        let cbLock = NSLock()

        server.onReady = { actual in
            boundPort = actual
            readyExp.fulfill()
        }
        server.onRequestSnapshot = {
            cbLock.withLock { snapshotCalls += 1 }
            return Data([0xFF, 0xD8, 0xFF, 0xD9])
        }
        server.onRequestStatus = {
            cbLock.withLock { statusCalls += 1 }
            return PreviewStatusPayload(
                theme: DashboardTheme.cyberSport.rawValue,
                demoMode: false,
                speedKmh: 42.5,
                maxSpeedKmh: 50.0,
                tripDistanceKm: 1.2,
                ninebotRunning: false,
                ninebotConnected: false,
                ninebotStatus: "按需状态",
                ninebotTargetIP: "192.168.1.1",
                currentFps: 0,
                currentKbps: 0,
                framesSent: 0,
                localIP: "127.0.0.1",
                httpPort: boundPort
            )
        }
        server.start(port: 0)
        wait(for: [readyExp], timeout: 3.0)
        XCTAssertGreaterThan(boundPort, 0)
        defer { server.stop() }

        let jpegExp = expectation(description: "GET /frame.jpg")
        var fetchedJpeg: Data?
        URLSession.shared.dataTask(with: URL(string: "http://127.0.0.1:\(boundPort)/frame.jpg")!) { data, _, _ in
            fetchedJpeg = data
            jpegExp.fulfill()
        }.resume()
        wait(for: [jpegExp], timeout: 3.0)
        XCTAssertEqual(fetchedJpeg, Data([0xFF, 0xD8, 0xFF, 0xD9]))
        XCTAssertEqual(cbLock.withLock { snapshotCalls }, 1)

        let statusExp = expectation(description: "GET /api/status")
        var fetchedStatus: Data?
        URLSession.shared.dataTask(with: URL(string: "http://127.0.0.1:\(boundPort)/api/status")!) { data, _, _ in
            fetchedStatus = data
            statusExp.fulfill()
        }.resume()
        wait(for: [statusExp], timeout: 3.0)
        let decodedStatus = try JSONDecoder().decode(PreviewStatusPayload.self, from: XCTUnwrap(fetchedStatus))
        XCTAssertEqual(decodedStatus.speedKmh, 42.5, accuracy: 0.01)
        XCTAssertEqual(decodedStatus.ninebotStatus, "按需状态")
        XCTAssertEqual(cbLock.withLock { statusCalls }, 1)

        // Pre-existing cached frame with 0 /stream clients must not bypass on-demand callback
        server.updateFrame(jpeg: Data([0x01, 0x02]), status: PreviewStatusPayload(
            theme: DashboardTheme.cyberSport.rawValue, demoMode: false, speedKmh: 99.0,
            maxSpeedKmh: 99.0, tripDistanceKm: 0, ninebotRunning: false, ninebotConnected: false,
            ninebotStatus: "旧缓存", ninebotTargetIP: "192.168.1.1", currentFps: 0, currentKbps: 0,
            framesSent: 0, localIP: "127.0.0.1", httpPort: boundPort
        ))
        let jpegExp2 = expectation(description: "GET /frame.jpg ignores unprimed cache and survives duplicate query keys")
        var fetchedJpeg2: Data?
        URLSession.shared.dataTask(with: URL(string: "http://127.0.0.1:\(boundPort)/frame.jpg?theme=cyber&theme=track")!) { data, _, _ in
            fetchedJpeg2 = data
            jpegExp2.fulfill()
        }.resume()
        wait(for: [jpegExp2], timeout: 3.0)
        XCTAssertEqual(fetchedJpeg2, Data([0xFF, 0xD8, 0xFF, 0xD9]))
        XCTAssertEqual(cbLock.withLock { snapshotCalls }, 2)

        // 6. NinebotBLETelemetryClient standby falls back immediately to VCU 0x09:0x03 when 0x01:0xB2 is unsupported
        let noB2Transport = MockBLETransport()
        let noB2Vehicle = try MockNinebotV2VehicleResponder(sn: Self.vecSN, bleKeyHex: Self.vecBLEKeyHex16)
        noB2Vehicle.setRegister(board: 0x01, register: 0x26, uint16LE: 120)
        noB2Vehicle.dropRegister(board: 0x01, register: 0xB2)
        noB2Vehicle.setRegister(board: 0x09, register: 0x03, uint16LE: 1)
        noB2Vehicle.attach(to: noB2Transport)
        let noB2Timing = NinebotBLETelemetryClient.TimingConfig(
            authTimeoutSec: 1.0,
            requestTimeoutSec: 0.04,
            pollIntervalSec: 0.01,
            backgroundStandbyPollIntervalSec: 0.08,
            registerCooldownSec: 5.0,
            maxRegisterCooldownSec: 30.0,
            maxConsecutiveTimeouts: 4,
            maxConsecutiveMACErrors: 2,
            reconnectBaseDelaySec: 0.1,
            reconnectMaxDelaySec: 0.2
        )
        let noB2Client = NinebotBLETelemetryClient(transport: noB2Transport, timing: noB2Timing)
        noB2Client.connect(credentials: NinebotBLECredentials(sn: Self.vecSN, bleKeyHex: Self.vecBLEKeyHex16), profile: .defaultTwoWheeler)
        let waitNoB2Conn = Date().addingTimeInterval(2.0)
        while Date() < waitNoB2Conn && !noB2Client.state.isConnected {
            Thread.sleep(forTimeInterval: 0.01)
        }
        XCTAssertTrue(noB2Client.state.isConnected)
        noB2Client.setBackgroundStandbyMode(true)
        let waitMainPower = Date().addingTimeInterval(1.0)
        while Date() < waitMainPower && noB2Client.telemetry.mainPowerRaw == nil {
            Thread.sleep(forTimeInterval: 0.02)
        }
        noB2Client.syncBarrier()
        XCTAssertEqual(noB2Client.telemetry.mainPowerRaw, 1)
        XCTAssertEqual(noB2Client.telemetry.effectiveVehiclePoweredOn, true)
        noB2Client.disconnect()
        noB2Client.syncBarrier()

        // 7. ExternalControllerBLEClient background standby pauses writes & defers reconnect until exit
        let ctrlTransport = MockControllerBLETransport()
        let ctrlClient = ExternalControllerBLEClient(
            transport: ctrlTransport,
            timing: ExternalControllerBLEClient.TimingConfig(
                staleFrameTimeoutSec: 5.0,
                watchdogTickSec: 0.04,
                reconnectBaseDelaySec: 0.04,
                reconnectMaxDelaySec: 0.08,
                writeModeFlipTimeoutSec: 2.0
            )
        )
        ctrlClient.connect(config: ExternalControllerConfig(
            enabled: true,
            kind: .lingbo,
            deviceNameHint: "LingBo_Standby",
            preferredDeviceID: "LB-STANDBY-01",
            lingboBondPassword: "012345"
        ))
        ctrlClient.syncBarrier()
        Thread.sleep(forTimeInterval: 0.12)
        ctrlClient.syncBarrier()
        XCTAssertGreaterThan(ctrlTransport.writtenFrames.count, 0)

        ctrlClient.setBackgroundStandbyMode(true)
        ctrlClient.syncBarrier()
        let writesAtStandby = ctrlTransport.writtenFrames.count
        Thread.sleep(forTimeInterval: 0.2)
        ctrlClient.syncBarrier()
        XCTAssertEqual(ctrlTransport.writtenFrames.count, writesAtStandby, "Controller must not emit BLE writes in standby")

        let connectsBeforeDrop = ctrlTransport.connectCount
        ctrlTransport.simulateUnexpectedDisconnect(reason: "后台断链")
        Thread.sleep(forTimeInterval: 0.18)
        ctrlClient.syncBarrier()
        XCTAssertEqual(ctrlTransport.connectCount, connectsBeforeDrop, "Controller must defer reconnect during standby")

        ctrlClient.setBackgroundStandbyMode(false)
        let waitCtrlReconn = Date().addingTimeInterval(1.0)
        while Date() < waitCtrlReconn && ctrlTransport.connectCount <= connectsBeforeDrop {
            Thread.sleep(forTimeInterval: 0.02)
        }
        XCTAssertGreaterThan(ctrlTransport.connectCount, connectsBeforeDrop, "Exiting standby must trigger deferred reconnect")
        ctrlClient.disconnect()
        ctrlClient.syncBarrier()

        // 8. ExternalControllerBLEClient connecting while ALREADY in standby must defer initialReadOnlyFrames until wake
        let standbyCtrlTransport = MockControllerBLETransport()
        let standbyCtrlClient = ExternalControllerBLEClient(
            transport: standbyCtrlTransport,
            timing: ExternalControllerBLEClient.TimingConfig(
                staleFrameTimeoutSec: 5.0,
                watchdogTickSec: 0.04,
                reconnectBaseDelaySec: 0.04,
                reconnectMaxDelaySec: 0.08,
                writeModeFlipTimeoutSec: 2.0
            )
        )
        standbyCtrlClient.setBackgroundStandbyMode(true)
        standbyCtrlClient.connect(config: ExternalControllerConfig(
            enabled: true,
            kind: .lingbo,
            deviceNameHint: "LingBo_BgConnect",
            preferredDeviceID: "LB-BG-01",
            lingboBondPassword: "012345"
        ))
        standbyCtrlClient.syncBarrier()
        Thread.sleep(forTimeInterval: 0.12)
        standbyCtrlClient.syncBarrier()
        XCTAssertTrue(standbyCtrlClient.state.isConnected)
        XCTAssertEqual(standbyCtrlTransport.writtenFrames.count, 0, "Connected-in-standby controller must not emit initial frames yet")

        standbyCtrlClient.setBackgroundStandbyMode(false)
        standbyCtrlClient.syncBarrier()
        Thread.sleep(forTimeInterval: 0.05)
        standbyCtrlClient.syncBarrier()
        XCTAssertTrue(
            standbyCtrlTransport.writtenFrames.contains(LingBoBLEConstants.readParamSlotPacket),
            "Exiting standby after background connect must immediately send initialReadOnlyFrames (readParamSlotPacket)"
        )
        standbyCtrlClient.disconnect()
        standbyCtrlClient.syncBarrier()
    }

    func testDiagnosticLogStoreCachesPerEntryRedactionAndPreservesRawMode() {
        let store = DiagnosticLogStore(maxEntries: 1200)
        for i in 0..<1200 {
            store.append("SN=23DFB2625J0862 MAC=FD:CC:11:22:33:C0 IP=192.168.1.42 frame=\(i)", category: "BLE")
        }
        let redacted = store.allEntries(redacted: true)
        XCTAssertEqual(redacted.count, 1200)
        XCTAssertTrue(redacted[0].contains("SN=23D***62"))
        XCTAssertTrue(redacted[0].contains("FD:CC:**:**:**:C0"))
        XCTAssertTrue(redacted[0].contains("192.168.1.*"))

        let unredacted = store.allEntries(redacted: false)
        XCTAssertTrue(unredacted[0].contains("SN=23DFB2625J0862"))
        XCTAssertTrue(unredacted[0].contains("192.168.1.42"))
    }

    // MARK: - Vehicle Gear Data Source (`DIS 0x01:0x09` + External Controller Priority + Frame Gate)

    func testVehicleGearProfileDecodeMappingAndFreshness() throws {
        // 1. Default profile & board override remap
        var profile = NinebotVehicleProfile.defaultTwoWheeler
        XCTAssertEqual(profile.gearReg, NinebotRegisterSpec(board: 0x01, register: 0x09, length: 2))
        XCTAssertEqual(NinebotVehicleProfile.scooterGT3.gearReg, NinebotRegisterSpec(board: 0x01, register: 0x09, length: 2))
        XCTAssertEqual(profile.spec(for: .gear), NinebotRegisterSpec(board: 0x01, register: 0x09, length: 2))

        profile.applyBoardOverrides(ble: 0x04, dis: 0x11, vcu: 0x09, tft: 0x23)
        XCTAssertEqual(profile.gearReg.board, 0x11)
        XCTAssertEqual(profile.gearReg.register, 0x09)

        // Codable backward-compat: legacy JSON without `gearReg` decodes cleanly to DIS:0x09
        let legacyJSON = """
        {"preset":"mainstream_2w","bleBoard":4,"disBoard":1,"vcuBoard":9,"tftBoard":35}
        """.data(using: .utf8)!
        let decodedLegacy = try JSONDecoder().decode(NinebotVehicleProfile.self, from: legacyJSON)
        XCTAssertEqual(decodedLegacy.gearReg, NinebotRegisterSpec(board: 0x01, register: 0x09, length: 2))

        // 2. Payload decode & sentinel rejection
        var tel = VehicleBLETelemetry()
        XCTAssertFalse(tel.gearReading.hasData)
        XCTAssertTrue(tel.applyDecodedPayload(Data([0x05, 0x00]), for: .gear, uptime: 100.0))
        XCTAssertEqual(tel.gearRaw, 5)
        XCTAssertEqual(tel.gearReading, VehicleGearReading(rawValue: 5, label: "X1", source: .ninebotBLE, isSamplePreview: false))

        XCTAssertTrue(tel.applyDecodedPayload(Data([0x00]), for: .gear, uptime: 101.0))
        XCTAssertEqual(tel.gearRaw, 0)
        XCTAssertEqual(tel.gearReading.label, "A")

        XCTAssertTrue(tel.applyDecodedPayload(Data([0x02, 0x00]), for: .gear, uptime: 102.0))
        XCTAssertEqual(tel.gearReading.label, "D")
        XCTAssertTrue(tel.applyDecodedPayload(Data([0x03, 0x00]), for: .gear, uptime: 103.0))
        XCTAssertEqual(tel.gearReading.label, "S")
        XCTAssertTrue(tel.applyDecodedPayload(Data([0x06, 0x00]), for: .gear, uptime: 104.0))
        XCTAssertEqual(tel.gearReading.label, "X2")

        // Reject invalid payloads (empty, >2B, 0xFFFF, non-zero high byte, >15)
        XCTAssertFalse(tel.applyDecodedPayload(Data(), for: .gear, uptime: 105.0))
        XCTAssertFalse(tel.applyDecodedPayload(Data([0x01, 0x00, 0x00]), for: .gear, uptime: 105.0))
        XCTAssertFalse(tel.applyDecodedPayload(Data([0xFF, 0xFF]), for: .gear, uptime: 105.0))
        XCTAssertFalse(tel.applyDecodedPayload(Data([0x02, 0x01]), for: .gear, uptime: 105.0))
        XCTAssertFalse(tel.applyDecodedPayload(Data([0x10, 0x00]), for: .gear, uptime: 105.0))

        // 3. Freshness window (15s) & clear helpers
        XCTAssertEqual(tel.freshReadings(at: 118.0).gearRaw, 6)
        XCTAssertNil(tel.freshReadings(at: 119.5).gearRaw)

        tel.clearField(.gear)
        XCTAssertNil(tel.gearRaw)
        XCTAssertFalse(tel.gearReading.hasData)

        // 4. External controller labels & DemoRideSimulator emission
        XCTAssertEqual(VehicleGearReading.fromExternalControllerRaw(-1).label, "R")
        XCTAssertEqual(VehicleGearReading.fromExternalControllerRaw(0).label, "N")
        XCTAssertEqual(VehicleGearReading.fromExternalControllerRaw(3).label, "3")
        XCTAssertFalse(VehicleGearReading.fromExternalControllerRaw(-2).hasData)

        let sim = DemoRideSimulator()
        let demoSnap = sim.advance(dt: 0.05, dashboardConnected: true)
        XCTAssertTrue(demoSnap.vehicleGear.hasData)
        XCTAssertEqual(demoSnap.vehicleGear.source, .demo)
        XCTAssertTrue(demoSnap.vehicleGear.isSamplePreview)
    }

    func testVehicleGearBLEClientPollingTransitionLogsAndNitroCoexistence() throws {
        let transport = MockBLETransport()
        let vehicle = try MockNinebotV2VehicleResponder(sn: Self.vecSN, bleKeyHex: Self.vecBLEKeyHex16)
        vehicle.setRegister(board: 0x01, register: 0x26, uint16LE: 280) // 28.0 km/h
        vehicle.setRegister(board: 0x01, register: 0xBD, int16LE: 950)  // 950 W
        vehicle.setRegister(board: 0x01, register: 0x09, uint16LE: 5)   // raw=5 -> X1
        vehicle.setRegister(board: 0x01, register: 0x5E, uint16LE: 80 | (1 << 8)) // NOS 80% open
        vehicle.attach(to: transport)

        let timing = NinebotBLETelemetryClient.TimingConfig(
            authTimeoutSec: 1.0,
            requestTimeoutSec: 0.08,
            pollIntervalSec: 0.01,
            registerCooldownSec: 5.0,
            maxRegisterCooldownSec: 60.0,
            maxConsecutiveTimeouts: 4,
            maxConsecutiveMACErrors: 2,
            reconnectBaseDelaySec: 0.06,
            reconnectMaxDelaySec: 0.12
        )
        let client = NinebotBLETelemetryClient(transport: transport, timing: timing)
        let logsLock = NSLock()
        var logs: [String] = []
        client.onLog = { msg in
            logsLock.withLock { logs.append(msg) }
        }
        client.setNitroPollingEnabled(true)
        client.setGearPollingMode(.fast)
        client.connect(
            credentials: NinebotBLECredentials(sn: Self.vecSN, bleKeyHex: Self.vecBLEKeyHex16),
            profile: .defaultTwoWheeler
        )

        // Wait until speed, NOS (0x5E), and initial gear (0x09 = 5) all arrive together
        let deadline1 = Date().addingTimeInterval(2.5)
        while Date() < deadline1 {
            let t = client.telemetry
            if t.speedKmh != nil && t.nosPercent == 80 && t.nosOpen == true && t.gearRaw == 5 {
                break
            }
            Thread.sleep(forTimeInterval: 0.015)
        }
        XCTAssertEqual(client.telemetry.gearRaw, 5)
        XCTAssertEqual(client.telemetry.gearReading.label, "X1")
        XCTAssertEqual(client.telemetry.nosPercent, 80)
        XCTAssertEqual(client.telemetry.nosOpen, true)

        // Simulate handlebar gear shift 5 -> 3 -> 0 (matching real Mz330 capture!) under fast gear polling
        let shiftStart = Date()
        vehicle.setRegister(board: 0x01, register: 0x09, uint16LE: 3)
        let deadline2 = Date().addingTimeInterval(1.2)
        while Date() < deadline2 && client.telemetry.gearRaw != 3 {
            Thread.sleep(forTimeInterval: 0.015)
        }
        XCTAssertEqual(client.telemetry.gearRaw, 3)
        XCTAssertEqual(client.telemetry.gearReading.label, "S")

        vehicle.setRegister(board: 0x01, register: 0x09, uint16LE: 0)
        let deadline3 = Date().addingTimeInterval(1.2)
        while Date() < deadline3 && client.telemetry.gearRaw != 0 {
            Thread.sleep(forTimeInterval: 0.015)
        }
        let twoShiftsSec = Date().timeIntervalSince(shiftStart)
        XCTAssertEqual(client.telemetry.gearRaw, 0)
        XCTAssertEqual(client.telemetry.gearReading.label, "A")
        XCTAssertLessThan(twoShiftsSec, 1.0, "Fast gear polling should surface two consecutive shifts well under 1.0s, took \(twoShiftsSec)s")
        let speedPolls = vehicle.auditedRequests.filter { !$0.isHandshake && $0.board == 0x01 && $0.register == 0x26 }.count
        let gearPolls = vehicle.auditedRequests.filter { !$0.isHandshake && $0.board == 0x01 && $0.register == 0x09 }.count
        XCTAssertGreaterThanOrEqual(gearPolls, 3)
        XCTAssertGreaterThan(speedPolls, gearPolls, "Fast gear polling must never starve live speed polls (\(speedPolls) vs \(gearPolls))")

        let capturedLogs = logsLock.withLock { logs }
        XCTAssertTrue(capturedLogs.contains { $0.contains("原厂档位 (0x01:0x09) 已识别：raw=5 -> X1") })
        XCTAssertTrue(capturedLogs.contains { $0.contains("原厂档位切换 (0x01:0x09)：raw=5(X1) -> raw=3(S)") })
        XCTAssertTrue(capturedLogs.contains { $0.contains("原厂档位切换 (0x01:0x09)：raw=3(S) -> raw=0(A)") })

        client.disconnect()
        client.syncBarrier()
        XCTAssertNil(client.telemetry.gearRaw)
    }

    func testDz110PMk2GearLabelsBLEClientAndGearThemes() throws {
        XCTAssertEqual(
            [1, 2, 3, 5, 6].map { VehicleGearReading.ninebotLabel(forRaw: $0, usesDz110PMk2GearLabels: true) },
            ["E", "C", "F", "x1", "x2"]
        )
        let transport = MockBLETransport()
        let vehicle = try MockNinebotV2VehicleResponder(sn: "N4DI0000000000", bleKeyHex: Self.vecBLEKeyHex16)
        vehicle.setRegister(board: 0x01, register: 0x26, uint16LE: 280)
        vehicle.setRegister(board: 0x01, register: 0xBD, int16LE: 950)
        vehicle.setRegister(board: 0x01, register: 0x09, uint16LE: 5) // x1
        vehicle.attach(to: transport)

        let timing = NinebotBLETelemetryClient.TimingConfig(
            authTimeoutSec: 1.0,
            requestTimeoutSec: 0.08,
            pollIntervalSec: 0.01,
            registerCooldownSec: 5.0,
            maxRegisterCooldownSec: 60.0,
            maxConsecutiveTimeouts: 4,
            maxConsecutiveMACErrors: 2,
            reconnectBaseDelaySec: 0.06,
            reconnectMaxDelaySec: 0.12
        )
        let client = NinebotBLETelemetryClient(transport: transport, timing: timing)
        let logsLock = NSLock()
        var logs: [String] = []
        client.onLog = { msg in
            logsLock.withLock { logs.append(msg) }
        }
        client.setGearPollingMode(.fast)
        client.connect(
            credentials: NinebotBLECredentials(sn: "N4DI0000000000", bleKeyHex: Self.vecBLEKeyHex16),
            profile: .defaultTwoWheeler
        )

        let deadline1 = Date().addingTimeInterval(2.5)
        while Date() < deadline1 && client.telemetry.gearRaw != 5 {
            Thread.sleep(forTimeInterval: 0.015)
        }
        XCTAssertEqual(client.telemetry.gearReading.label, "x1")

        vehicle.setRegister(board: 0x01, register: 0x09, uint16LE: 3) // F
        let deadline2 = Date().addingTimeInterval(1.2)
        while Date() < deadline2 && client.telemetry.gearRaw != 3 {
            Thread.sleep(forTimeInterval: 0.015)
        }
        XCTAssertEqual(client.telemetry.gearReading.label, "F")

        vehicle.setRegister(board: 0x01, register: 0x09, uint16LE: 2) // C
        let deadline3 = Date().addingTimeInterval(1.2)
        while Date() < deadline3 && client.telemetry.gearRaw != 2 {
            Thread.sleep(forTimeInterval: 0.015)
        }
        XCTAssertEqual(client.telemetry.gearReading.label, "C")

        let capturedLogs = logsLock.withLock { logs }
        XCTAssertTrue(capturedLogs.contains { $0.contains("原厂档位 (0x01:0x09) 已识别：raw=5 -> x1") })
        XCTAssertTrue(capturedLogs.contains { $0.contains("原厂档位切换 (0x01:0x09)：raw=5(x1) -> raw=3(F)") })
        XCTAssertTrue(capturedLogs.contains { $0.contains("原厂档位切换 (0x01:0x09)：raw=3(F) -> raw=2(C)") })

        client.disconnect()
        client.syncBarrier()

        // Verify GearShift, MotoSport, and FreedomGundam themes map C/F/x1/x2 natively without losing highlights or mode tags
        let canvas = StubGearDashCanvas()
        let fusionSnap = TelemetrySnapshot(
            speedKmh: 45,
            telemetrySource: .vehicleBLE,
            bleConnected: true,
            vehicleGear: VehicleGearReading.fromNinebotRaw(3, usesDz110PMk2GearLabels: true)
        )
        dispatchRegisteredTheme(theme: .gearShift, canvas: canvas, powerFX: PowerFXState(), reactiveFX: ReactiveThemeState(), snapshot: fusionSnap)
        XCTAssertTrue(canvas.recordedTexts.contains("C"), "GearShift rail should switch to Dz110P Mk2 ladder")
        XCTAssertTrue(canvas.recordedTexts.contains("F"))
        XCTAssertTrue(canvas.recordedTexts.contains("x1"))
        XCTAssertTrue(canvas.recordedTexts.contains("x2"))
        XCTAssertFalse(canvas.recordedTexts.contains("D"), "GearShift rail should not show standard D when rendering Dz110P Mk2")

        canvas.recordedTexts.removeAll()
        let cruiseSnap = TelemetrySnapshot(
            speedKmh: 28,
            telemetrySource: .vehicleBLE,
            bleConnected: true,
            vehicleGear: VehicleGearReading.fromNinebotRaw(2, usesDz110PMk2GearLabels: true)
        )
        dispatchRegisteredTheme(theme: .motoSport, canvas: canvas, powerFX: PowerFXState(), reactiveFX: ReactiveThemeState(), snapshot: cruiseSnap)
        XCTAssertTrue(canvas.recordedTexts.contains("C"))

        canvas.recordedTexts.removeAll()
        let x2Snap = TelemetrySnapshot(
            speedKmh: 36,
            telemetrySource: .vehicleBLE,
            bleConnected: true,
            vehicleGear: VehicleGearReading.fromNinebotRaw(6, usesDz110PMk2GearLabels: true)
        )
        dispatchRegisteredTheme(theme: .freedom, canvas: canvas, powerFX: PowerFXState(), reactiveFX: ReactiveThemeState(), snapshot: x2Snap)
        XCTAssertTrue(canvas.recordedTexts.contains { $0.contains("FULL BURST") || $0.contains("OS-05") || $0.contains("x2") })
    }

    func testDemandDrivenGearPollingPolicyZeroReadsWhenOffAndDynamicToggle() throws {
        // 1. Declarative `usesGear` theme capability contract: only gear-aware themes opt into DIS 0x01:0x09 polling
        XCTAssertTrue(DashboardTheme.gearShift.capabilities.usesGear)
        XCTAssertTrue(DashboardTheme.gearShift.capabilities.requiresNinebotBLE)
        XCTAssertTrue(DashboardTheme.motoSport.capabilities.usesGear)
        XCTAssertFalse(DashboardTheme.motoSport.capabilities.requiresNinebotBLE)
        let gearAwareThemes: Set<DashboardTheme> = [.gearShift, .motoSport, .freedom, .studio4580012345, .papaya720, .outProud, .sixStars]
        for theme in gearAwareThemes {
            XCTAssertTrue(theme.capabilities.usesGear)
        }
        for theme in DashboardTheme.allCases where !gearAwareThemes.contains(theme) {
            XCTAssertFalse(theme.capabilities.usesGear, "\(theme.rawValue) does not render gear and must stay usesGear=false")
        }

        // 2. Policy truth table: non-gear themes -> .off; BLE advanced diagnostics -> .standard; motoSport -> .standard; gearShift -> .fast
        let nonGearCaps = DashboardTheme.cyberSport.capabilities
        let gearBadgeCaps = DashboardTheme.motoSport.capabilities
        let gearCinemaCaps = DashboardTheme.gearShift.capabilities

        XCTAssertEqual(NinebotBLETelemetryClient.resolveGearPollingMode(themeCapabilities: nonGearCaps, diagnosticProbeActive: false), .off)
        XCTAssertEqual(NinebotBLETelemetryClient.resolveGearPollingMode(themeCapabilities: nonGearCaps, diagnosticProbeActive: true), .standard)
        XCTAssertEqual(NinebotBLETelemetryClient.resolveGearPollingMode(themeCapabilities: gearBadgeCaps, diagnosticProbeActive: false), .standard)
        XCTAssertEqual(NinebotBLETelemetryClient.resolveGearPollingMode(themeCapabilities: gearBadgeCaps, diagnosticProbeActive: true), .standard)
        XCTAssertEqual(NinebotBLETelemetryClient.resolveGearPollingMode(themeCapabilities: gearCinemaCaps, diagnosticProbeActive: false), .fast)
        XCTAssertEqual(NinebotBLETelemetryClient.resolveGearPollingMode(themeCapabilities: gearCinemaCaps, diagnosticProbeActive: true), .fast)

        // 3. Default `.off` mode MUST send ZERO `0x01:0x09` reads even on a scooter that supports gear
        let transport = MockBLETransport()
        let vehicle = try MockNinebotV2VehicleResponder(sn: Self.vecSN, bleKeyHex: Self.vecBLEKeyHex16)
        vehicle.setRegister(board: 0x01, register: 0x26, uint16LE: 220) // 22.0 km/h
        vehicle.setRegister(board: 0x01, register: 0xBD, int16LE: 650)  // 650 W
        vehicle.setRegister(board: 0x01, register: 0xB5, uint16LE: 88)  // 88%
        vehicle.setRegister(board: 0x01, register: 0x09, uint16LE: 3)   // S
        vehicle.attach(to: transport)

        let timing = NinebotBLETelemetryClient.TimingConfig(
            authTimeoutSec: 1.0,
            requestTimeoutSec: 0.08,
            pollIntervalSec: 0.008,
            registerCooldownSec: 5.0,
            maxRegisterCooldownSec: 60.0,
            maxConsecutiveTimeouts: 4,
            maxConsecutiveMACErrors: 2,
            reconnectBaseDelaySec: 0.06,
            reconnectMaxDelaySec: 0.12
        )
        let client = NinebotBLETelemetryClient(transport: transport, timing: timing)
        client.connect(credentials: NinebotBLECredentials(sn: Self.vecSN, bleKeyHex: Self.vecBLEKeyHex16), profile: .defaultTwoWheeler)

        let dOff = Date().addingTimeInterval(2.0)
        while Date() < dOff && client.readStats.ok < 20 {
            Thread.sleep(forTimeInterval: 0.015)
        }
        XCTAssertGreaterThanOrEqual(client.readStats.ok, 20)
        let gearPollsWhileOff = vehicle.auditedRequests.filter { !$0.isHandshake && $0.board == 0x01 && $0.register == 0x09 }.count
        XCTAssertEqual(gearPollsWhileOff, 0, "Default `.off` mode must emit ZERO 0x01:0x09 gear reads, got \(gearPollsWhileOff)")
        XCTAssertNil(client.telemetry.gearRaw)

        // 4. Mid-session switch `.off -> .fast` immediately reads gear within ~100ms
        client.setGearPollingMode(.fast)
        let dFast = Date().addingTimeInterval(1.0)
        while Date() < dFast && client.telemetry.gearRaw != 3 {
            Thread.sleep(forTimeInterval: 0.015)
        }
        XCTAssertEqual(client.telemetry.gearRaw, 3)
        XCTAssertEqual(client.telemetry.gearReading.label, "S")

        // 5. Switching back `.fast -> .off` immediately clears cached gear AND stops future `0x01:0x09` reads
        client.setGearPollingMode(.off)
        client.syncBarrier()
        XCTAssertNil(client.telemetry.gearRaw, "Switching gear polling `.off` must clear stale gear telemetry")
        let countRightAfterOff = vehicle.auditedRequests.filter { !$0.isHandshake && $0.board == 0x01 && $0.register == 0x09 }.count
        let readsBefore = client.readStats.ok
        let dQuiet = Date().addingTimeInterval(1.5)
        while Date() < dQuiet && (client.readStats.ok - readsBefore) < 16 {
            Thread.sleep(forTimeInterval: 0.015)
        }
        let countLaterAfterOff = vehicle.auditedRequests.filter { !$0.isHandshake && $0.board == 0x01 && $0.register == 0x09 }.count
        XCTAssertLessThanOrEqual(countLaterAfterOff - countRightAfterOff, 0, "No new 0x01:0x09 reads should be issued after turning `.off`")
        XCTAssertNil(client.telemetry.gearRaw)

        client.disconnect()
        client.syncBarrier()
    }

    func testVehicleGearArbiterPriorityAndParkedFrameGate() {
        var nb = VehicleBLETelemetry()
        XCTAssertTrue(nb.applyDecodedPayload(Data([0x02, 0x00]), for: .gear, uptime: 50.0))

        var history: [Double] = []
        var lastHistory = 0.0
        let nbOnly = TelemetrySourceArbiter.merge(
            baseGpsSnapshot: TelemetrySnapshot(),
            nowUptime: 51.0,
            preferNinebotBLE: true,
            ninebotConnected: true,
            ninebotTelemetry: nb,
            ninebotSpeedHz: 6.0,
            controllerEnabled: false,
            useControllerSpeed: false,
            controllerConnected: false,
            controllerTelemetry: ExternalControllerTelemetry(),
            controllerSpeedHz: 0,
            speedHistory: &history,
            lastHistoryUptime: &lastHistory
        )
        XCTAssertEqual(nbOnly.snapshot.vehicleGear.rawValue, 2)
        XCTAssertEqual(nbOnly.snapshot.vehicleGear.label, "D")
        XCTAssertEqual(nbOnly.snapshot.vehicleGear.source, .ninebotBLE)

        // External controller online WITHOUT gear falls back to Ninebot BLE gear
        let ctrlNoGear = TelemetrySourceArbiter.merge(
            baseGpsSnapshot: TelemetrySnapshot(),
            nowUptime: 51.0,
            preferNinebotBLE: true,
            ninebotConnected: true,
            ninebotTelemetry: nb,
            ninebotSpeedHz: 6.0,
            controllerEnabled: true,
            useControllerSpeed: true,
            controllerConnected: true,
            controllerTelemetry: ExternalControllerTelemetry(),
            controllerSpeedHz: 10.0,
            speedHistory: &history,
            lastHistoryUptime: &lastHistory
        )
        XCTAssertEqual(ctrlNoGear.snapshot.vehicleGear.label, "D")
        XCTAssertEqual(ctrlNoGear.snapshot.vehicleGear.source, .ninebotBLE)

        // External controller online WITH a gear value MUST NOT override Ninebot BLE gear
        var ext = ExternalControllerTelemetry()
        ext.gear = 4
        let nbStillWins = TelemetrySourceArbiter.merge(
            baseGpsSnapshot: TelemetrySnapshot(),
            nowUptime: 51.0,
            preferNinebotBLE: true,
            ninebotConnected: true,
            ninebotTelemetry: nb,
            ninebotSpeedHz: 6.0,
            controllerEnabled: true,
            useControllerSpeed: true,
            controllerConnected: true,
            controllerTelemetry: ext,
            controllerSpeedHz: 10.0,
            speedHistory: &history,
            lastHistoryUptime: &lastHistory
        )
        XCTAssertEqual(nbStillWins.snapshot.vehicleGear.rawValue, 2)
        XCTAssertEqual(nbStillWins.snapshot.vehicleGear.label, "D")
        XCTAssertEqual(nbStillWins.snapshot.vehicleGear.source, .ninebotBLE)

        // External controller online alone (Ninebot BLE disconnected) MUST leave vehicleGear empty
        let ctrlAloneNoGear = TelemetrySourceArbiter.merge(
            baseGpsSnapshot: TelemetrySnapshot(),
            nowUptime: 51.0,
            preferNinebotBLE: true,
            ninebotConnected: false,
            ninebotTelemetry: VehicleBLETelemetry(),
            ninebotSpeedHz: 0,
            controllerEnabled: true,
            useControllerSpeed: true,
            controllerConnected: true,
            controllerTelemetry: ext,
            controllerSpeedHz: 10.0,
            speedHistory: &history,
            lastHistoryUptime: &lastHistory
        )
        XCTAssertFalse(ctrlAloneNoGear.snapshot.vehicleGear.hasData)
        XCTAssertEqual(ctrlAloneNoGear.snapshot.vehicleGear.source, .none)

        // Frame gate must immediately emit AND hold full FPS for 0.90s on a parked gear transition
        let gate = DashboardFrameGate(idleKeepaliveInterval: 0.5)
        var parked = TelemetrySnapshot(speedKmh: 0, vehicleGear: VehicleGearReading.fromNinebotRaw(2))
        XCTAssertTrue(gate.shouldSend(snapshot: parked, theme: .cyberSport, uptime: 10.0))
        XCTAssertFalse(gate.shouldSend(snapshot: parked, theme: .cyberSport, uptime: 10.1))
        parked.vehicleGear = VehicleGearReading.fromNinebotRaw(5)
        XCTAssertTrue(gate.shouldSend(snapshot: parked, theme: .cyberSport, uptime: 10.15))
        XCTAssertTrue(gate.shouldSend(snapshot: parked, theme: .cyberSport, uptime: 10.20), "Parked gear-shift animation must keep full FPS at +50ms")
        XCTAssertTrue(gate.shouldSend(snapshot: parked, theme: .cyberSport, uptime: 10.95), "Parked gear-shift animation must keep full FPS at +800ms")
        XCTAssertFalse(gate.shouldSend(snapshot: parked, theme: .cyberSport, uptime: 11.10), "Frame gate returns to idle throttle once 0.90s gear transition finishes")

        // Gear-cinema themes (`requiresNinebotBLE`, e.g. `gearShift`) hold full FPS across their full 1.18s shift animation (1.25s gate)
        let gearGate = DashboardFrameGate(idleKeepaliveInterval: 0.5)
        var parkedGS = TelemetrySnapshot(speedKmh: 0, vehicleGear: VehicleGearReading.fromNinebotRaw(2))
        XCTAssertTrue(gearGate.shouldSend(snapshot: parkedGS, theme: .gearShift, uptime: 20.0))
        parkedGS.vehicleGear = VehicleGearReading.fromNinebotRaw(3)
        XCTAssertTrue(gearGate.shouldSend(snapshot: parkedGS, theme: .gearShift, uptime: 20.10))
        XCTAssertTrue(gearGate.shouldSend(snapshot: parkedGS, theme: .gearShift, uptime: 21.20), "GearShift 1.18s cinema shift must hold full FPS at +1.10s")
        XCTAssertTrue(gearGate.shouldSend(snapshot: parkedGS, theme: .gearShift, uptime: 21.33), "GearShift continues smoothly at +1.23s (< 1.25s)")
        XCTAssertFalse(gearGate.shouldSend(snapshot: parkedGS, theme: .gearShift, uptime: 21.38), "After 1.25s shift completes (+1.28s), continuousDynamic returns to its 0.08s idle cadence")

        // ReactiveThemeState gear-shift animation bus (upshift +1, progress/pulse decay, downshift -1)
        let rxState = ReactiveThemeState()
        let pfx = PowerFXState()
        let t0 = Date(timeIntervalSince1970: 1_700_000_500.0)
        let renderer = DashboardRenderer()
        let snapD = TelemetrySnapshot(speedKmh: 0, timestamp: t0, vehicleGear: VehicleGearReading.fromNinebotRaw(2))
        XCTAssertNotNil(renderer.renderPixelBuffer(snapshot: snapD, theme: .cyberSport, screenProfile: .fiveInch))
        // Drive ReactiveThemeState directly through a fake canvas-free frame via a tiny stub? Use beginReactiveThemeFrame via renderer?
        // Actually we can inspect via a minimal DashCanvas spy or directly render; let's verify ReactiveThemeState via a stub canvas!
        let stubCanvas = StubGearDashCanvas()
        let ctx0 = beginReactiveThemeFrame(themeKey: "gear_test", canvas: stubCanvas, state: rxState, powerFX: pfx, s: snapD)
        XCTAssertTrue(ctx0.signals.hasVehicleGear)
        XCTAssertEqual(ctx0.effectiveGear.label, "D")
        XCTAssertEqual(ctx0.fx.gearMix, 1.0, accuracy: 0.001)
        XCTAssertEqual(ctx0.fx.gearShiftProgress, 1.0, accuracy: 0.001)

        // Shift D(2) -> X1(5) at t0 + 0.05s
        let snapX1 = TelemetrySnapshot(speedKmh: 0, timestamp: t0.addingTimeInterval(0.05), vehicleGear: VehicleGearReading.fromNinebotRaw(5))
        let ctx1 = beginReactiveThemeFrame(themeKey: "gear_test", canvas: stubCanvas, state: rxState, powerFX: pfx, s: snapX1)
        let pulse1 = ctx1.fx.gearShiftPulse
        XCTAssertEqual(ctx1.fx.previousGearLabel, "D")
        XCTAssertEqual(ctx1.fx.activeGearLabel, "X1")
        XCTAssertEqual(ctx1.fx.gearShiftDirection, 1)
        XCTAssertGreaterThan(pulse1, 0.70)
        XCTAssertLessThan(ctx1.fx.gearShiftProgress, 0.20)

        // Advance +0.30s -> progress mid-flight, pulse decaying
        let snapX1Mid = TelemetrySnapshot(speedKmh: 0, timestamp: t0.addingTimeInterval(0.35), vehicleGear: VehicleGearReading.fromNinebotRaw(5))
        let ctx2 = beginReactiveThemeFrame(themeKey: "gear_test", canvas: stubCanvas, state: rxState, powerFX: pfx, s: snapX1Mid)
        XCTAssertGreaterThan(ctx2.fx.gearShiftProgress, 0.50)
        XCTAssertLessThan(ctx2.fx.gearShiftProgress, 0.80)
        XCTAssertLessThan(ctx2.fx.gearShiftPulse, pulse1)

        // Downshift X1(5) -> A(0) at t0 + 0.45s
        let snapA = TelemetrySnapshot(speedKmh: 0, timestamp: t0.addingTimeInterval(0.45), vehicleGear: VehicleGearReading.fromNinebotRaw(0))
        let ctx3 = beginReactiveThemeFrame(themeKey: "gear_test", canvas: stubCanvas, state: rxState, powerFX: pfx, s: snapA)
        XCTAssertEqual(ctx3.fx.previousGearLabel, "X1")
        XCTAssertEqual(ctx3.fx.activeGearLabel, "A")
        XCTAssertEqual(ctx3.fx.gearShiftDirection, -1)
    }

    func testCommunitySportsThemesShowVehicleModeIndependentlyOfWatts() {
        for theme in [DashboardTheme.studio4580012345, .papaya720] {
            let canvas = StubGearDashCanvas()
            canvas.screen = .fourThreeInch
            func showsMode(_ s: TelemetrySnapshot, _ label: String) -> Bool {
                canvas.recordedGearLabels.removeAll()
                dispatchRegisteredTheme(theme: theme, canvas: canvas, powerFX: PowerFXState(),
                                        reactiveFX: ReactiveThemeState(), snapshot: s)
                return canvas.recordedGearLabels.contains(label)
            }
            var s = TelemetrySnapshot(speedKmh: 0, telemetrySource: .vehicleBLE, vehiclePowerWatts: 1650,
                                      bleConnected: true, vehicleGear: VehicleGearReading.fromNinebotRaw(2))
            XCTAssertTrue(showsMode(s, "D"))
            s.vehicleGear = VehicleGearReading.fromNinebotRaw(3)
            XCTAssertTrue(showsMode(s, "S"))
            s.vehicleMainPowerOn = false
            XCTAssertTrue(showsMode(s, "P"))
            s.vehicleMainPowerOn = true
            s.vehicleGear = VehicleGearReading.fromExternalControllerRaw(2)
            XCTAssertTrue(showsMode(s, s.vehicleGear.label))
            XCTAssertFalse(showsMode(TelemetrySnapshot(telemetrySource: .gpsIMU), "P"))
            XCTAssertTrue(canvas.recordedGearLabels.isEmpty)
        }
    }

    func testSixStarsRangeSlotKeepsVehicleMetricInBLEModeAndFallsBackInGPSMode() {
        let canvas = StubGearDashCanvas()
        canvas.screen = .sevenInch

        func renderedTexts(_ snapshot: TelemetrySnapshot) -> [String] {
            canvas.recordedTexts.removeAll()
            dispatchRegisteredTheme(theme: .sixStars, canvas: canvas, powerFX: PowerFXState(),
                                    reactiveFX: ReactiveThemeState(), snapshot: snapshot)
            return canvas.recordedTexts
        }

        var snapshot = TelemetrySnapshot(avgSpeedKmh: 24.5, telemetrySource: .vehicleBLE,
                                         vehicleRangeKm: 61.5, bleConnected: true)
        let available = renderedTexts(snapshot)
        XCTAssertTrue(available.contains("续航"))
        XCTAssertTrue(available.contains("61.5 km"))
        XCTAssertFalse(available.contains("均速"))

        snapshot.vehicleRangeKm = nil
        let missingInBLE = renderedTexts(snapshot)
        XCTAssertTrue(missingInBLE.contains("续航"))
        XCTAssertTrue(missingInBLE.contains("--"))
        XCTAssertFalse(missingInBLE.contains("均速"))

        snapshot.bleConnected = false
        snapshot.telemetrySource = .gpsIMU
        let gpsOnly = renderedTexts(snapshot)
        XCTAssertTrue(gpsOnly.contains("均速"))
        XCTAssertTrue(gpsOnly.contains("24.5 km/h"))
        XCTAssertFalse(gpsOnly.contains("续航"))
    }

    func testOutProudRangeSlotKeepsVehicleMetricInBLEModeAndFallsBackInGPSMode() {
        let canvas = StubGearDashCanvas()
        canvas.screen = .sevenInch

        func renderedTexts(_ snapshot: TelemetrySnapshot) -> [String] {
            canvas.recordedTexts.removeAll()
            dispatchRegisteredTheme(theme: .outProud, canvas: canvas, powerFX: PowerFXState(),
                                    reactiveFX: ReactiveThemeState(), snapshot: snapshot)
            return canvas.recordedTexts
        }

        var snapshot = TelemetrySnapshot(avgSpeedKmh: 24.5, telemetrySource: .vehicleBLE,
                                         vehicleRangeKm: 61.5, bleConnected: true)
        let available = renderedTexts(snapshot)
        XCTAssertTrue(available.contains("61.5 km"))
        XCTAssertFalse(available.contains("均速"))

        snapshot.vehicleRangeKm = nil
        let missingInBLE = renderedTexts(snapshot)
        XCTAssertTrue(missingInBLE.contains("续航 --"))
        XCTAssertFalse(missingInBLE.contains("均速"))

        snapshot.bleConnected = false
        snapshot.telemetrySource = .gpsIMU
        let gpsOnly = renderedTexts(snapshot)
        XCTAssertTrue(gpsOnly.contains("均速 24.5 km/h"))
        XCTAssertFalse(gpsOnly.contains("续航 --"))
    }

    func testSportsThemesDrawCurrentSpeedBesideKmh() {
        let canvas = StubGearDashCanvas()
        canvas.screen = .fourThreeInch
        for theme in [DashboardTheme.motoSport, .studio4580012345, .papaya720] {
            let fx = ReactiveThemeState()
            let power = PowerFXState()
            var s = TelemetrySnapshot(maxSpeedKmh: 125, avgSpeedKmh: 37, vehiclePowerWatts: 1650)
            let samples: [(TelemetrySource, Double, String)] = [
                (.externalController, 48.49, "48"), (.externalController, 48.5, "49"),
                (.vehicleBLE, 99.5, "100"), (.gpsIMU, 7, "7"), (.gpsIMU, -0.3, "0")
            ]
            for (source, speed, expected) in samples {
                s.telemetrySource = source
                s.speedKmh = speed
                s.timestamp = s.timestamp.addingTimeInterval(0.033)
                canvas.recordedTexts.removeAll()
                dispatchRegisteredTheme(theme: theme, canvas: canvas, powerFX: power, reactiveFX: fx, snapshot: s)
                let labels = canvas.recordedTexts
                XCTAssertTrue(zip(labels, labels.dropFirst()).contains { $0.0 == expected && $0.1 == "km/h" },
                              "\(theme.rawValue) expected \(expected) km/h for \(source)")
            }
        }
    }

    func testPapaya720PowerAndOptionalWheelReadings() throws {
        let canvas = StubGearDashCanvas()
        canvas.screen = .fourThreeInch
        let state = ReactiveThemeState()
        let power = PowerFXState()
        func render(_ snapshot: TelemetrySnapshot) -> [String] {
            canvas.recordedTexts.removeAll()
            dispatchRegisteredTheme(theme: .papaya720, canvas: canvas, powerFX: power, reactiveFX: state, snapshot: snapshot)
            return canvas.recordedTexts
        }

        let start = Date(timeIntervalSinceReferenceDate: 50_000)
        var s = TelemetrySnapshot(speedKmh: 48, maxSpeedKmh: 62, telemetrySource: .externalController,
                                  vehiclePowerWatts: 650, vehicleBatteryPercent: 76, vehicleBatteryVoltage: 73.9,
                                  timestamp: start, tirePressure: TirePressureReading(frontPressureBar: 2.3, frontTemperatureC: 25, rearTemperatureC: 32))
        let drive = render(s)
        XCTAssertEqual(state.virtualPowerGear, 1)
        XCTAssertEqual(state.powerDialNeedleFrac, 0.65, accuracy: 0.001)
        XCTAssertTrue(["×100 W", "48", "km/h", "2.3", "F 25°C", "32°C", "R", "76%", "73.9V"].allSatisfy(drive.contains))

        s.vehiclePowerWatts = 1_650
        for step in 1...90 {
            s.timestamp = start.addingTimeInterval(Double(step) / 30)
            _ = render(s)
        }
        XCTAssertEqual(state.virtualPowerGear, 2)
        XCTAssertEqual(state.powerDialNeedleFrac, 0.65, accuracy: 0.02)
        s.vehiclePowerWatts = -240
        var braking: [String] = []
        for step in 91...120 {
            s.timestamp = start.addingTimeInterval(Double(step) / 30)
            braking = render(s)
        }
        XCTAssertTrue(braking.contains("REG"))

        var phone = TelemetrySnapshot(speedKmh: 32, maxSpeedKmh: 62, longitudinalG: -0.23,
                                      batteryLevel: 0.99, timestamp: start.addingTimeInterval(10))
        let gps = render(phone)
        XCTAssertTrue(["×0.1 G", "-0.23G", "MAX km/h", "62"].allSatisfy(gps.contains))
        XCTAssertFalse(gps.contains("99%"))
        phone.vehicleBatteryPercent = 70
        phone.batteryIsEstimated = true
        let pack = render(phone)
        XCTAssertTrue(pack.contains("~70%"))
        XCTAssertFalse(pack.contains("MAX km/h"))
    }

    func testGialloThemeVirtualGearHysteresisRegenGpsAndClockFallbacks() throws {
        let canvas = StubGearDashCanvas()
        let t0 = Date(timeIntervalSinceReferenceDate: 50_000.0)

        // 1. Snap at 650 W (stock Ninebot BLE without pack voltage): gear 1, ×100 W, TIME fallback, zero "—"
        let rx1 = ReactiveThemeState()
        let pfx1 = PowerFXState()
        canvas.recordedTexts.removeAll()
        drawStudio4580012345Theme(
            canvas: canvas, powerFX: pfx1, reactiveFX: rx1,
            s: TelemetrySnapshot(speedKmh: 48.0, tripDistanceKm: 5.2, telemetrySource: .vehicleBLE, vehiclePowerWatts: 650.0, vehicleBatteryPercent: 84, bleConnected: true, timestamp: t0)
        )
        XCTAssertTrue(canvas.recordedTexts.contains("×100 W"))
        XCTAssertTrue(canvas.recordedTexts.contains("1"))
        XCTAssertTrue(canvas.recordedTexts.contains("BATTERY"))
        XCTAssertTrue(canvas.recordedTexts.contains("TIME"))
        XCTAssertFalse(canvas.recordedTexts.contains("—"))

        // 2. Hysteresis + mechanical shift kinematics: upshift whips back to 0 across multiple frames, then climbs smoothly
        let rxHyst = ReactiveThemeState()
        let pfxHyst = PowerFXState()
        drawStudio4580012345Theme(
            canvas: canvas, powerFX: pfxHyst, reactiveFX: rxHyst,
            s: TelemetrySnapshot(speedKmh: 45.0, telemetrySource: .vehicleBLE, vehiclePowerWatts: 990.0, vehicleBatteryPercent: 80, bleConnected: true, timestamp: t0)
        )
        XCTAssertEqual(rxHyst.virtualPowerGear, 1)
        for step in 1...15 {
            drawStudio4580012345Theme(
                canvas: canvas, powerFX: pfxHyst, reactiveFX: rxHyst,
                s: TelemetrySnapshot(speedKmh: 46.0, telemetrySource: .vehicleBLE, vehiclePowerWatts: 1040.0, vehicleBatteryPercent: 80, bleConnected: true, timestamp: t0.addingTimeInterval(Double(step) * (1.0 / 30.0)))
            )
        }
        XCTAssertEqual(rxHyst.virtualPowerGear, 1, "1040 W is within +65 W upshift hysteresis band and must stay in gear 1")

        var prevFrac = rxHyst.powerDialNeedleFrac
        var touchedDialHeadOnUpshift = false
        for step in 16...75 {
            drawStudio4580012345Theme(
                canvas: canvas, powerFX: pfxHyst, reactiveFX: rxHyst,
                s: TelemetrySnapshot(speedKmh: 52.0, telemetrySource: .vehicleBLE, vehiclePowerWatts: 1450.0, vehicleBatteryPercent: 80, bleConnected: true, timestamp: t0.addingTimeInterval(Double(step) * (1.0 / 30.0)))
            )
            XCTAssertLessThanOrEqual(abs(rxHyst.powerDialNeedleFrac - prevFrac), 0.221, "Needle must never teleport in 1 frame")
            if rxHyst.virtualPowerGear == 2 && rxHyst.powerDialNeedleFrac <= 0.025 {
                touchedDialHeadOnUpshift = true
            }
            prevFrac = rxHyst.powerDialNeedleFrac
        }
        XCTAssertEqual(rxHyst.virtualPowerGear, 2)
        XCTAssertTrue(touchedDialHeadOnUpshift, "Upshift must whip needle back to dial head (0) before climbing")
        XCTAssertGreaterThan(rxHyst.powerDialNeedleFrac, 0.35, "After returning to 0, needle must climb smoothly toward new gear reading")

        // Downshift under active throttle (Gear 2 -> Gear 1: 1450 W -> 600 W) also whips back to 0 then climbs smoothly
        var touchedDialHeadOnDownshift = false
        for step in 76...140 {
            drawStudio4580012345Theme(
                canvas: canvas, powerFX: pfxHyst, reactiveFX: rxHyst,
                s: TelemetrySnapshot(speedKmh: 38.0, telemetrySource: .vehicleBLE, vehiclePowerWatts: 600.0, vehicleBatteryPercent: 80, bleConnected: true, timestamp: t0.addingTimeInterval(Double(step) * (1.0 / 30.0)))
            )
            XCTAssertLessThanOrEqual(abs(rxHyst.powerDialNeedleFrac - prevFrac), 0.221)
            if rxHyst.virtualPowerGear == 1 && rxHyst.powerDialNeedleFrac <= 0.025 {
                touchedDialHeadOnDownshift = true
            }
            prevFrac = rxHyst.powerDialNeedleFrac
        }
        XCTAssertEqual(rxHyst.virtualPowerGear, 1)
        XCTAssertTrue(touchedDialHeadOnDownshift, "Downshift must also snap needle back to dial head (0) before climbing")
        XCTAssertGreaterThan(rxHyst.powerDialNeedleFrac, 0.45)

        // 3. Regenerative braking (-420 W): needle rests at 0 while LCD shows REG
        let rxRegen = ReactiveThemeState()
        canvas.recordedTexts.removeAll()
        drawStudio4580012345Theme(
            canvas: canvas, powerFX: PowerFXState(), reactiveFX: rxRegen,
            s: TelemetrySnapshot(speedKmh: 36.0, telemetrySource: .vehicleBLE, vehiclePowerWatts: -420.0, vehicleBatteryPercent: 79, bleConnected: true, timestamp: t0)
        )
        XCTAssertEqual(rxRegen.powerDialNeedleFrac, 0.0, accuracy: 1e-6)
        XCTAssertTrue(canvas.recordedTexts.contains("REG"))
        XCTAssertFalse(canvas.recordedTexts.contains("—"))

        // 3b. 60-second (1800 frames @ 30 FPS) DemoRideSimulator + DisplayTelemetryAnimator stress audit: zero 360-wrap or jumps
        let sim = DemoRideSimulator()
        let dispAnim = DisplayTelemetryAnimator()
        let rxSim = ReactiveThemeState()
        let pfxSim = PowerFXState()
        var lastSimNeedle: Double?
        for frame in 0..<1800 {
            var rawSnap = sim.advance(dt: 1.0 / 30.0, dashboardConnected: true)
            rawSnap.timestamp = t0.addingTimeInterval(Double(frame) * (1.0 / 30.0))
            let animSnap = dispAnim.step(target: rawSnap, dt: 1.0 / 30.0)
            drawStudio4580012345Theme(canvas: canvas, powerFX: pfxSim, reactiveFX: rxSim, s: animSnap)
            XCTAssertGreaterThanOrEqual(rxSim.powerDialNeedleFrac, 0.0)
            XCTAssertLessThanOrEqual(rxSim.powerDialNeedleFrac, 1.0)
            if let prev = lastSimNeedle {
                XCTAssertLessThanOrEqual(abs(rxSim.powerDialNeedleFrac - prev), 0.221, "Frame \(frame) exceeded mechanical slew limit")
            }
            lastSimNeedle = rxSim.powerDialNeedleFrac
        }

        // 4. Phone-only GPS+IMU mode: switches dial to ×0.1 G, sub-window to +0.28G, left top to MAX, right to TIME
        canvas.recordedTexts.removeAll()
        drawStudio4580012345Theme(
            canvas: canvas, powerFX: PowerFXState(), reactiveFX: ReactiveThemeState(),
            s: TelemetrySnapshot(speedKmh: 44.0, maxSpeedKmh: 58.0, tripDistanceKm: 6.2, longitudinalG: 0.28, telemetrySource: .gpsIMU, vehiclePowerWatts: nil, bleConnected: false, timestamp: t0)
        )
        XCTAssertTrue(canvas.recordedTexts.contains("×0.1 G"))
        XCTAssertTrue(canvas.recordedTexts.contains("+0.28G"))
        XCTAssertTrue(canvas.recordedTexts.contains("MAX"))
        XCTAssertTrue(canvas.recordedTexts.contains("58 km/h"))
        XCTAssertTrue(canvas.recordedTexts.contains("TIME"))
        XCTAssertFalse(canvas.recordedTexts.contains("—"))

        // 5. Smart BMS / Voltage mode: shows both VOLTAGE and TIME side by side
        canvas.recordedTexts.removeAll()
        drawStudio4580012345Theme(
            canvas: canvas, powerFX: PowerFXState(), reactiveFX: ReactiveThemeState(),
            s: TelemetrySnapshot(speedKmh: 42.0, telemetrySource: .vehicleBLE, vehiclePowerWatts: 1350.0, vehicleBatteryPercent: 75, vehicleBatteryVoltage: 73.9, batterySourceKind: .smartBMS, bleConnected: true, timestamp: t0)
        )
        XCTAssertTrue(canvas.recordedTexts.contains("VOLTAGE"))
        XCTAssertTrue(canvas.recordedTexts.contains("73.9V"))
        XCTAssertTrue(canvas.recordedTexts.contains("TIME"))
        XCTAssertTrue(canvas.recordedTexts.contains("2"))
        XCTAssertFalse(canvas.recordedTexts.contains("—"))
    }
    func testGearShiftThemeNinebotBLEExclusiveFullScreenShockwaveAndColorMorph() throws {
        // 1. Explicit Ninebot-BLE-exclusive compatibility contract (strictly excludes ZEEHO!)
        XCTAssertTrue(DashboardTheme.gearShift.capabilities.requiresNinebotBLE)
        XCTAssertTrue(DashboardTheme.gearShift.capabilities.isContinuousDynamic)
        XCTAssertTrue(DashboardTheme.gearShift.capabilities.isReactiveLayout)
        XCTAssertTrue(DashboardTheme.gearShift.compatibility.supports(brand: .ninebot))
        XCTAssertFalse(DashboardTheme.gearShift.compatibility.supports(brand: .zeeho))
        XCTAssertFalse(DashboardTheme.gearShift.compatibility.supportsAllBrands)
        XCTAssertTrue(DashboardTheme.gearShift.compatibility.supports(model: .fourThreeInch))
        XCTAssertTrue(DashboardTheme.gearShift.compatibility.supports(model: .fiveInch))
        XCTAssertTrue(DashboardTheme.gearShift.compatibility.supports(model: .sevenInch))
        XCTAssertFalse(DashboardTheme.gearShift.compatibility.supports(model: .zeehoSixTwoInch))
        XCTAssertFalse(DashboardTheme.gearShift.compatibility.supports(model: .zeehoAE3FiveInch))

        // 2. Live D -> S shift emits giant centered glyph + shift trail + mode banner strictly inside clipOutKeepouts()
        final class ShiftProbeCanvas: DashCanvas {
            var screen: DashScreenProfile = .fiveInch
            var clipStack: [Bool] = [false]
            var unclippedTexts: [String] = []
            var recordedTexts: [(text: String, size: Double, x: Double, y: Double)] = []
            var recordedGradients: [(text: String, size: Double, x: Double, y: Double)] = []

            func reset() {
                clipStack = [false]
                unclippedTexts.removeAll()
                recordedTexts.removeAll()
                recordedGradients.removeAll()
            }
            func save() { clipStack.append(clipStack.last ?? false) }
            func restore() { if clipStack.count > 1 { clipStack.removeLast() } }
            func translate(dx: Double, dy: Double) {}
            func scale(sx: Double, sy: Double) {}
            func clipRect(rect: DashRect) {}
            func clipPath(path: DashPath, evenOdd: Bool) {}
            func clipStrokedPath(path: DashPath, lineWidth: Double, cap: DashLineCap, join: DashLineJoin) {}
            func clipOutKeepouts() { clipStack[clipStack.count - 1] = true }
            func clipOutNinebotKeepouts() { clipOutKeepouts() }
            func setShadow(blur: Double, color: DashColor) {}
            func clearShadow() {}
            func fillRect(rect: DashRect, color: DashColor) {}
            func fillPath(path: DashPath, color: DashColor) {}
            func strokePath(path: DashPath, color: DashColor, lineWidth: Double, cap: DashLineCap, join: DashLineJoin, dash: [Double]?) {}
            func fillCircle(cx: Double, cy: Double, radius: Double, color: DashColor) {}
            func drawLine(x1: Double, y1: Double, x2: Double, y2: Double, color: DashColor, width: Double, cap: DashLineCap) {}
            func drawArc(cx: Double, cy: Double, radius: Double, startDeg: Double, endDeg: Double, color: DashColor, lineWidth: Double, cap: DashLineCap) {}
            func drawPill(rect: DashRect, fill: DashColor, stroke: DashColor, radius: Double) {}
            func drawSolidCard(rect: DashRect, fill: DashColor, stroke: DashColor, radius: Double) {}
            func drawGlassCard(rect: DashRect) {}
            func fillLinearGradient(rect: DashRect, x1: Double, y1: Double, x2: Double, y2: Double, colors: [DashColor], locations: [Double]?) {}
            func drawRadialGlow(cx: Double, cy: Double, radius: Double, innerColor: DashColor, outerColor: DashColor) {}
            func drawRadialGradient(cx: Double, cy: Double, radius: Double, colors: [DashColor], locations: [Double]) {}
            func drawText(text: String, x: Double, y: Double, size: Double, weight: DashFontWeight, color: DashColor, align: DashTextAlign, monoDigits: Bool, glowColor: DashColor?, skew: Double, kern: Double, strokeColor: DashColor?, strokeWidthPercent: Double) {
                recordedTexts.append((text, size, x, y))
                if !(clipStack.last ?? false) { unclippedTexts.append(text) }
            }
            func drawGradientText(text: String, x: Double, y: Double, size: Double, colors: [DashColor], glowColor: DashColor, skew: Double, align: DashTextAlign, kern: Double, horizontal: Bool) {
                recordedGradients.append((text, size, x, y))
                if !(clipStack.last ?? false) { unclippedTexts.append(text) }
            }
            func drawImage(name: String, cx: Double, cy: Double, width: Double, height: Double, anchorX: Double, anchorY: Double, rotationDeg: Double, scaleX: Double, scaleY: Double, alpha: Double, additive: Bool) {}
        }

        let probe = ShiftProbeCanvas()
        let pfx = PowerFXState()
        let rfx = ReactiveThemeState()
        let t0 = Date(timeIntervalSince1970: 1_700_005_000.0)
        var snap = TelemetrySnapshot(
            speedKmh: 48.0, maxSpeedKmh: 62.0, avgSpeedKmh: 35.0, tripDistanceKm: 10.2,
            telemetrySource: .vehicleBLE, vehiclePowerWatts: 1500, peakPowerWatts: 2800,
            vehicleBatteryPercent: 84, vehicleBatteryVoltage: 78.6, vehicleRangeKm: 52.0,
            bleConnected: true, timestamp: t0, tirePressure: .samplePreview,
            vehicleGear: VehicleGearReading.fromNinebotRaw(2)
        )
        drawGearShiftTheme(canvas: probe, powerFX: pfx, reactiveFX: rfx, s: snap)
        XCTAssertTrue(probe.unclippedTexts.isEmpty)
        XCTAssertFalse(probe.recordedGradients.contains { $0.text == "D" && $0.size >= 140.0 }, "Steady state must not show giant shift takeover")

        // Shift D (2) -> S (3) and step forward 0.25s into peak centered hero + radial expansion
        snap.vehicleGear = VehicleGearReading.fromNinebotRaw(3)
        for step in 1...8 {
            snap.timestamp = t0.addingTimeInterval(Double(step) * 0.033)
            probe.reset()
            drawGearShiftTheme(canvas: probe, powerFX: pfx, reactiveFX: rfx, s: snap)
        }
        XCTAssertTrue(probe.unclippedTexts.isEmpty, "Shift takeover text must stay clipped out of keepouts: \(probe.unclippedTexts)")
        let giantS = probe.recordedGradients.first { $0.text == "S" && $0.size >= 150.0 }
        XCTAssertNotNil(giantS, "Shift takeover must draw giant centered 'S' emblem")
        if let g = giantS {
            XCTAssertEqual(g.x, 424.0, accuracy: 2.0, "Giant gear emblem must be centered horizontally on 848px screen")
            XCTAssertEqual(g.y, 240.0, accuracy: 2.0, "Giant gear emblem must be centered vertically on 480px screen")
        }
        XCTAssertTrue(probe.recordedTexts.contains { $0.text.contains("D") && $0.text.contains("S") }, "Should show D ▸ S transition echo")
        XCTAssertTrue(probe.recordedTexts.contains { $0.text.contains("S P O R T") }, "Should show spaced SPORT mode callout")

        // 3. Global color morph pixel verification: steady D (cyan) vs steady S (blazing red-orange) differ markedly in R vs B channel balance
        let renderer = DashboardRenderer()
        func avgRB(_ pb: CVPixelBuffer) throws -> (r: Double, b: Double) {
            CVPixelBufferLockBaseAddress(pb, .readOnly)
            defer { CVPixelBufferUnlockBaseAddress(pb, .readOnly) }
            let base = try XCTUnwrap(CVPixelBufferGetBaseAddress(pb)).assumingMemoryBound(to: UInt8.self)
            let bpr = CVPixelBufferGetBytesPerRow(pb)
            var sumR = 0.0
            var sumB = 0.0
            var n = 0.0
            for y in stride(from: 0, to: 480, by: 4) {
                for x in stride(from: 0, to: 848, by: 4) {
                    let off = y * bpr + x * 4
                    sumB += Double(base[off])
                    sumR += Double(base[off + 2])
                    n += 1.0
                }
            }
            return (sumR / n, sumB / n)
        }

        var dSnap = snap
        dSnap.vehicleGear = VehicleGearReading.fromNinebotRaw(2)
        dSnap.timestamp = t0.addingTimeInterval(20.0) // snap
        let pbD = try XCTUnwrap(renderer.renderPixelBuffer(snapshot: dSnap, theme: .gearShift))
        let rbD = try avgRB(pbD)

        var sSnap = snap
        sSnap.vehicleGear = VehicleGearReading.fromNinebotRaw(3)
        sSnap.timestamp = t0.addingTimeInterval(30.0) // snap
        let pbS = try XCTUnwrap(renderer.renderPixelBuffer(snapshot: sSnap, theme: .gearShift))
        let rbS = try avgRB(pbS)

        XCTAssertGreaterThan(rbD.b, rbD.r, "Drive (D) domain must be cyan/blue dominant")
        XCTAssertGreaterThan(rbS.r, rbS.b, "Sport (S) domain must be fiery red/orange dominant")
    }

    func testSpriteSubdirectoryDiscoveryAndBoundedLRUCache() throws {
        let budget = 4 * 1024 * 1024 // 4 MiB tight budget to force LRU eviction across 360x510 sprites
        let renderer = DashboardRenderer(spriteCacheByteLimit: budget)
        let themes: [DashboardTheme] = [.firefly, .freedom, .hajimiao, .bigFish, .claudeNoble]
        let tierSpeeds: [Double] = [10.0, 38.0, 62.0]
        var t = Date(timeIntervalSince1970: 1_760_000_000)

        for theme in themes {
            for spd in tierSpeeds {
                t = t.addingTimeInterval(3.0) // snap rheostat tier cleanly
                let snap = TelemetrySnapshot(
                    speedKmh: spd,
                    maxSpeedKmh: max(62.0, spd),
                    avgSpeedKmh: 28.0,
                    tripDistanceKm: 12.4,
                    headingDegrees: 120.0,
                    gpsAccuracyMeters: 4.0,
                    hasGPSFix: true,
                    longitudinalG: 0.12,
                    telemetrySource: .vehicleBLE,
                    vehiclePowerWatts: spd > 50 ? 2600.0 : 980.0,
                    vehicleBatteryPercent: 82,
                    vehicleRangeKm: 54.0,
                    bleConnected: true,
                    timestamp: t,
                    isSimulated: false,
                    maxScaleKmh: 80.0
                )
                let pb = try XCTUnwrap(renderer.renderPixelBuffer(snapshot: snap, theme: theme))
                XCTAssertEqual(CVPixelBufferGetWidth(pb), DashboardRenderer.width)
                XCTAssertGreaterThan(renderer.spriteCacheEntryCount, 0, "\(theme.rawValue) must load sprites from subdirectory")
                XCTAssertLessThanOrEqual(
                    renderer.spriteCacheByteCount,
                    budget,
                    "LRU sprite cache must remain within \(budget) bytes after rendering \(theme.rawValue) at \(spd) km/h"
                )
            }
        }

        // Re-render an earlier evicted theme to ensure sprites reload cleanly from disk
        t = t.addingTimeInterval(3.0)
        let reloadSnap = TelemetrySnapshot(
            speedKmh: 42.0,
            maxSpeedKmh: 62.0,
            avgSpeedKmh: 28.0,
            tripDistanceKm: 12.4,
            headingDegrees: 120.0,
            gpsAccuracyMeters: 4.0,
            hasGPSFix: true,
            telemetrySource: .vehicleBLE,
            vehiclePowerWatts: 1100.0,
            vehicleBatteryPercent: 82,
            vehicleRangeKm: 54.0,
            bleConnected: true,
            timestamp: t,
            isSimulated: false,
            maxScaleKmh: 80.0
        )
        XCTAssertNotNil(renderer.renderPixelBuffer(snapshot: reloadSnap, theme: .hajimiao))
        XCTAssertLessThanOrEqual(renderer.spriteCacheByteCount, budget)

        renderer.clearSpriteCache()
        XCTAssertEqual(renderer.spriteCacheByteCount, 0)
        XCTAssertEqual(renderer.spriteCacheEntryCount, 0)
    }

    func testMotoSportGearBadgeAllGearsParkHiddenAndShiftAnimation() throws {
        // 1. Verify all 7 Ninebot/Park gear labels (P/A/E/D/S/X1/X2) and external controller labels render cleanly
        let probe = StubGearDashCanvas()
        let pfx = PowerFXState()
        let rfx = ReactiveThemeState()
        var t = Date(timeIntervalSinceReferenceDate: 750_000_000)

        // 1a. Pure GPS-only mode (no gear, no BLE lock) MUST hide badge cleanly (zero gear letters)
        let gpsSnap = TelemetrySnapshot(
            speedKmh: 48.0,
            telemetrySource: .gpsIMU,
            bleConnected: false,
            timestamp: t,
            maxScaleKmh: 80.0
        )
        probe.recordedTexts.removeAll()
        drawMotoSportTheme(canvas: probe, powerFX: pfx, reactiveFX: rfx, s: gpsSnap)
        for gearToken in ["P", "A", "E", "D", "S", "X1", "X2"] {
            XCTAssertFalse(probe.recordedTexts.contains(gearToken), "GPS-only MotoSport must hide gear badge (found \(gearToken))")
        }

        // 1b. Locked/powered-off vehicle at 0 km/h shows Park badge "P"
        t = t.addingTimeInterval(3.0)
        let parkSnap = TelemetrySnapshot(
            speedKmh: 0.0,
            telemetrySource: .vehicleBLE,
            vehiclePowerWatts: 0.0,
            vehicleBatteryPercent: 86,
            vehicleMainPowerOn: false,
            bleConnected: true,
            timestamp: t,
            maxScaleKmh: 80.0,
            vehicleGear: VehicleGearReading.fromNinebotRaw(2)
        )
        probe.recordedTexts.removeAll()
        drawMotoSportTheme(canvas: probe, powerFX: pfx, reactiveFX: rfx, s: parkSnap)
        XCTAssertTrue(probe.recordedTexts.contains("P"), "Locked vehicle at 0 km/h should render Park badge P, got \(probe.recordedTexts)")

        // 1c. All Ninebot live gears A / E / D / S / X1 / X2 render their exact label
        let ninebotGears: [(Int, String)] = [(0, "A"), (1, "E"), (2, "D"), (3, "S"), (5, "X1"), (6, "X2")]
        for (raw, expected) in ninebotGears {
            t = t.addingTimeInterval(3.0) // snap steady state
            let snap = TelemetrySnapshot(
                speedKmh: 48.0,
                telemetrySource: .vehicleBLE,
                vehiclePowerWatts: 1200.0,
                vehicleBatteryPercent: 84,
                vehicleMainPowerOn: true,
                bleConnected: true,
                timestamp: t,
                maxScaleKmh: 80.0,
                vehicleGear: VehicleGearReading.fromNinebotRaw(raw)
            )
            probe.recordedTexts.removeAll()
            drawMotoSportTheme(canvas: probe, powerFX: pfx, reactiveFX: rfx, s: snap)
            XCTAssertTrue(probe.recordedTexts.contains(expected), "Expected MotoSport gear \(expected), got \(probe.recordedTexts)")
        }

        // 1d. External controller gears (R / N / 1 / 2 / 3) render cleanly
        for (raw, expected) in [(-1, "R"), (0, "N"), (1, "1"), (2, "2"), (3, "3")] {
            t = t.addingTimeInterval(3.0)
            let snap = TelemetrySnapshot(
                speedKmh: 36.0,
                telemetrySource: .externalController,
                vehiclePowerWatts: 950.0,
                vehicleBatteryPercent: 80,
                vehicleMainPowerOn: true,
                bleConnected: true,
                timestamp: t,
                maxScaleKmh: 80.0,
                vehicleGear: VehicleGearReading.fromExternalControllerRaw(raw)
            )
            probe.recordedTexts.removeAll()
            drawMotoSportTheme(canvas: probe, powerFX: pfx, reactiveFX: rfx, s: snap)
            XCTAssertTrue(probe.recordedTexts.contains(expected), "Expected external gear \(expected), got \(probe.recordedTexts)")
        }

        // 2. Live upshift D -> S animation emits both outgoing "D" and incoming "S" during slot-roll window (t=0.066s), then settles cleanly to "S"
        t = t.addingTimeInterval(3.0)
        let dSnap = TelemetrySnapshot(
            speedKmh: 48.0,
            telemetrySource: .vehicleBLE,
            vehiclePowerWatts: 1200.0,
            vehicleBatteryPercent: 84,
            vehicleMainPowerOn: true,
            bleConnected: true,
            timestamp: t,
            maxScaleKmh: 80.0,
            vehicleGear: VehicleGearReading.fromNinebotRaw(2)
        )
        drawMotoSportTheme(canvas: probe, powerFX: pfx, reactiveFX: rfx, s: dSnap)

        var shiftSnap = dSnap
        shiftSnap.vehicleGear = VehicleGearReading.fromNinebotRaw(3)
        for step in 1...2 {
            t = t.addingTimeInterval(0.033)
            shiftSnap.timestamp = t
            probe.recordedTexts.removeAll()
            drawMotoSportTheme(canvas: probe, powerFX: pfx, reactiveFX: rfx, s: shiftSnap)
            if step == 2 {
                XCTAssertEqual(rfx.gearShiftDirection, 1)
                XCTAssertTrue(probe.recordedTexts.contains("D"), "Outgoing gear D should roll out during early shift, got \(probe.recordedTexts)")
                XCTAssertTrue(probe.recordedTexts.contains("S"), "Incoming gear S should roll in during early shift, got \(probe.recordedTexts)")
            }
        }
        t = t.addingTimeInterval(0.75)
        shiftSnap.timestamp = t
        probe.recordedTexts.removeAll()
        drawMotoSportTheme(canvas: probe, powerFX: pfx, reactiveFX: rfx, s: shiftSnap)
        XCTAssertTrue(probe.recordedTexts.contains("S"))
        XCTAssertFalse(probe.recordedTexts.contains("D"))

        // 3. Offscreen pixel-buffer render sanity across Park, D, and S shift frames
        let renderer = DashboardRenderer()
        for snap in [parkSnap, dSnap, shiftSnap] {
            let pb = try XCTUnwrap(renderer.renderPixelBuffer(snapshot: snap, theme: .motoSport))
            XCTAssertEqual(CVPixelBufferGetWidth(pb), DashboardRenderer.width)
        }
    }

    func testPhoneFullScreenProfileAndAllThemesRenderCleanly() throws {
        // 1. Default 16:9 & ultra-wide 19.5:9 profiles clamp aspect & safe insets with zero vehicle keepout
        let p169 = DashScreenProfile.phoneFullScreen()
        XCTAssertEqual(p169.id, "phone_full")
        XCTAssertEqual(p169.width, 960.0)
        XCTAssertEqual(p169.height, 540.0)
        XCTAssertEqual(p169.floatingAnchor, .none)
        XCTAssertNil(p169.floatingKeepout)
        XCTAssertEqual(p169.leftInset, 12.0)
        XCTAssertEqual(p169.rightInset, 12.0)
        XCTAssertEqual(p169.topInset, 8.0)
        XCTAssertEqual(p169.bottomInset, 10.0)
        XCTAssertEqual(DashScreenProfile.fromKey("phone"), p169)
        XCTAssertEqual(DashScreenProfile.fromKey("phone_full"), p169)

        let pNotch = DashScreenProfile.phoneFullScreen(
            aspectRatio: 19.5 / 9.0,
            leftSafeFraction: 0.07,
            rightSafeFraction: 0.02,
            topSafeFraction: 0.0,
            bottomSafeFraction: 0.05
        )
        XCTAssertEqual(pNotch.width, 1170.0)
        XCTAssertEqual(pNotch.height, 540.0)
        XCTAssertEqual(Int(pNotch.width) % 2, 0)
        XCTAssertGreaterThanOrEqual(pNotch.leftInset, 70.0)
        XCTAssertLessThanOrEqual(pNotch.leftInset, 100.0)
        XCTAssertEqual(pNotch.bottomInset, 27.0)
        XCTAssertNil(pNotch.floatingKeepout)

        // 2. Extreme / NaN inputs clamp safely without crashing
        let pClampedHigh = DashScreenProfile.phoneFullScreen(
            aspectRatio: 4.5,
            leftSafeFraction: 0.5,
            rightSafeFraction: .nan,
            topSafeFraction: -1.0,
            bottomSafeFraction: 0.5
        )
        XCTAssertEqual(pClampedHigh.width, 1216.0)
        XCTAssertEqual(pClampedHigh.height, 540.0)
        XCTAssertLessThanOrEqual(pClampedHigh.leftInset, pClampedHigh.width * 0.09)
        XCTAssertEqual(pClampedHigh.rightInset, 12.0)

        let pNaN = DashScreenProfile.phoneFullScreen(aspectRatio: .nan)
        XCTAssertEqual(pNaN.width, 960.0)

        // 3. Every registered theme renders cleanly into the full-screen phone landscape buffer
        let renderer = DashboardRenderer()
        let snap = TelemetrySnapshot(
            speedKmh: 48.0,
            maxSpeedKmh: 62.0,
            avgSpeedKmh: 36.0,
            tripDistanceKm: 12.6,
            longitudinalG: 0.24,
            telemetrySource: .vehicleBLE,
            vehiclePowerWatts: 1350.0,
            peakPowerWatts: 2200.0,
            vehicleBatteryPercent: 84,
            vehicleRangeKm: 48.0,
            vehicleMainPowerOn: true,
            bleConnected: true,
            maxScaleKmh: 80.0,
            tirePressure: TirePressureReading(frontPressureBar: 2.4, frontTemperatureC: 25, rearPressureBar: 2.6, rearTemperatureC: 30),
            vehicleGear: VehicleGearReading.fromNinebotRaw(3)
        )
        for theme in DashboardTheme.allCases {
            let pb = try XCTUnwrap(
                renderer.renderPixelBuffer(snapshot: snap, theme: theme, screenProfile: pNotch),
                "Failed to render \(theme.rawValue) for phoneFullScreen"
            )
            XCTAssertEqual(CVPixelBufferGetWidth(pb), 1170)
            XCTAssertEqual(CVPixelBufferGetHeight(pb), 540)
        }

        // 4. Native HiDPI backing scale (Issue #117): logical layout stays at 540px while backing rasterizes crisply
        XCTAssertEqual(p169.backingScale, 1.0, accuracy: 1e-6)
        XCTAssertEqual(p169.backingPixelWidth, 960)
        XCTAssertEqual(p169.backingPixelHeight, 540)
        for castProfile in [DashScreenProfile.fourThreeInch, .fiveInch, .sevenInch, .zeehoSixTwoInch, .zeehoAE3FiveInch] {
            XCTAssertEqual(castProfile.backingScale, 1.0, accuracy: 1e-6)
            XCTAssertEqual(castProfile.backingPixelWidth, Int(castProfile.width))
            XCTAssertEqual(castProfile.backingPixelHeight, Int(castProfile.height))
        }

        let pRetinaAir = DashScreenProfile.phoneFullScreen(
            aspectRatio: 2736.0 / 1260.0,
            leftSafeFraction: 0.06,
            rightSafeFraction: 0.02,
            bottomSafeFraction: 0.05,
            targetPixelHeight: 1260.0
        )
        XCTAssertEqual(pRetinaAir.height, 540.0)
        XCTAssertEqual(pRetinaAir.backingPixelHeight, 1260)
        XCTAssertEqual(pRetinaAir.backingPixelWidth % 2, 0)
        XCTAssertGreaterThanOrEqual(pRetinaAir.backingPixelWidth, 2730)
        XCTAssertEqual(pRetinaAir.backingScale, 1260.0 / 540.0, accuracy: 1e-4)

        let pCapped4K = DashScreenProfile.phoneFullScreen(aspectRatio: 16.0 / 9.0, targetPixelHeight: 2400.0)
        XCTAssertEqual(pCapped4K.backingPixelHeight, 1440)
        XCTAssertEqual(pCapped4K.backingPixelWidth, 2560)

        let pSub540 = DashScreenProfile.phoneFullScreen(aspectRatio: 16.0 / 9.0, targetPixelHeight: 320.0)
        XCTAssertEqual(pSub540.backingScale, 1.0, accuracy: 1e-6)
        XCTAssertEqual(pSub540.backingPixelHeight, 540)
        let pNaNTarget = DashScreenProfile.phoneFullScreen(aspectRatio: 16.0 / 9.0, targetPixelHeight: .nan)
        XCTAssertEqual(pNaNTarget.backingScale, 1.0, accuracy: 1e-6)

        let hiDpiPB = try XCTUnwrap(renderer.renderPixelBuffer(snapshot: snap, theme: .outProud, screenProfile: pRetinaAir))
        XCTAssertEqual(CVPixelBufferGetWidth(hiDpiPB), pRetinaAir.backingPixelWidth)
        XCTAssertEqual(CVPixelBufferGetHeight(hiDpiPB), 1260)
        let hiDpiCG = try XCTUnwrap(renderer.makeCGImage(from: hiDpiPB))
        XCTAssertEqual(hiDpiCG.width, pRetinaAir.backingPixelWidth)
        XCTAssertEqual(hiDpiCG.height, 1260)

        // Casting profile stays unaffected at exact 848x480 and oversized HiDPI pools release cleanly
        renderer.releaseOversizedPixelBufferPools()
        let castPB = try XCTUnwrap(renderer.renderPixelBuffer(snapshot: snap, theme: .outProud, screenProfile: .fiveInch))
        XCTAssertEqual(CVPixelBufferGetWidth(castPB), 848)
        XCTAssertEqual(CVPixelBufferGetHeight(castPB), 480)
    }

    func testFreedomGundamThemeBootShiftOverdriveRegenAndCustomNitro() throws {
        // 1. Capabilities & compatibility contract
        let caps = DashboardTheme.freedom.capabilities
        XCTAssertTrue(caps.isReactiveLayout)
        XCTAssertTrue(caps.supportsNavigation)
        XCTAssertTrue(caps.usesMapBackdrop)
        XCTAssertTrue(caps.isContinuousDynamic)
        XCTAssertTrue(caps.usesGear)
        XCTAssertFalse(caps.requiresNinebotBLE)
        XCTAssertTrue(caps.hasCustomNitroEffect)
        XCTAssertTrue(caps.nitroOpaqueTakeover)

        // 2a. Un-cast preview / simulated riding (`dashboardConnected == false`) must NEVER trigger SEED OS boot,
        //     even across live frames and long >2s pauses (such as returning from Stage-3 opaque Nitro).
        let baseT = 1_700_120_000.0
        let canvas = StubGearDashCanvas()
        let pfx = PowerFXState()
        let rfx = ReactiveThemeState()
        var snap = TelemetrySnapshot(
            speedKmh: 0.0, maxSpeedKmh: 56.0, avgSpeedKmh: 28.0, tripDistanceKm: 8.4,
            hasGPSFix: true, longitudinalG: 0.0,
            telemetrySource: .vehicleBLE, vehiclePowerWatts: 0.0, peakPowerWatts: 2800.0,
            vehicleBatteryPercent: 86, vehicleBatteryVoltage: 78.2,
            batterySourceKind: .vehicleBLE, batteryNominalVoltage: 72,
            vehicleRangeKm: 52.0, vehicleMainPowerOn: true, bleConnected: true,
            timestamp: Date(timeIntervalSince1970: baseT - 20.0), isSimulated: true, dashboardConnected: false,
            maxScaleKmh: 80.0,
            tirePressure: TirePressureReading(frontPressureBar: 2.4, frontTemperatureC: 26, rearPressureBar: 2.5, rearTemperatureC: 29),
            vehicleGear: VehicleGearReading.fromNinebotRaw(2)
        )
        drawFreedomGundamTheme(canvas: canvas, powerFX: pfx, reactiveFX: rfx, s: snap)
        XCTAssertFalse(rfx.freedomFX.bootActive, "Cold start without casting must not boot")
        snap.timestamp = Date(timeIntervalSince1970: baseT - 19.95)
        drawFreedomGundamTheme(canvas: canvas, powerFX: pfx, reactiveFX: rfx, s: snap)
        XCTAssertFalse(rfx.freedomFX.bootActive, "Simulated riding without casting must NOT trigger SEED OS boot")
        snap.timestamp = Date(timeIntervalSince1970: baseT - 11.0)
        drawFreedomGundamTheme(canvas: canvas, powerFX: pfx, reactiveFX: rfx, s: snap)
        snap.timestamp = Date(timeIntervalSince1970: baseT - 10.95)
        drawFreedomGundamTheme(canvas: canvas, powerFX: pfx, reactiveFX: rfx, s: snap)
        XCTAssertFalse(rfx.freedomFX.bootActive, "Returning after >2s gap without casting must NOT trigger boot")

        // 2b. Moment casting connects (`dashboardConnected`: false -> true) MUST trigger SEED OS boot immediately!
        snap.isSimulated = false
        snap.dashboardConnected = true
        snap.timestamp = Date(timeIntervalSince1970: baseT - 10.90)
        canvas.recordedTexts.removeAll()
        drawFreedomGundamTheme(canvas: canvas, powerFX: pfx, reactiveFX: rfx, s: snap)
        XCTAssertTrue(rfx.freedomFX.bootActive, "Casting transition false -> true must trigger SEED OS boot immediately")
        XCTAssertTrue(canvas.recordedTexts.contains { $0.contains("MOBILE SUIT NEO OPERATION SYSTEM") }, "Boot Phase 1 must display SEED OS title")

        // Also verify fresh renderer while already casting (`dashboardConnected == true`):
        // Static first frame (gallery thumbnail) skips boot; immediate live second frame triggers 2.85s boot!
        let pfxCast = PowerFXState()
        let rfxCast = ReactiveThemeState()
        snap.timestamp = Date(timeIntervalSince1970: baseT)
        drawFreedomGundamTheme(canvas: canvas, powerFX: pfxCast, reactiveFX: rfxCast, s: snap)
        XCTAssertFalse(rfxCast.freedomFX.bootActive, "Single-frame static gallery snapshot skips boot")
        snap.timestamp = Date(timeIntervalSince1970: baseT + 0.20)
        canvas.recordedTexts.removeAll()
        drawFreedomGundamTheme(canvas: canvas, powerFX: pfxCast, reactiveFX: rfxCast, s: snap)
        XCTAssertTrue(rfxCast.freedomFX.bootActive, "First live continuous frame while casting must trigger SEED OS boot")
        XCTAssertTrue(canvas.recordedTexts.contains { $0.contains("MOBILE SUIT NEO OPERATION SYSTEM") }, "Boot Phase 1 must display SEED OS title")

        // Advance through Phase 2 (G.U.N.D.A.M sweep) -> Phase 3 (`G.U.N.D.A.M Complex` white top banner) -> Phase 4 iris -> complete at 2.85s
        var sawComplexBanner = false
        for step in 5...62 {
            snap.timestamp = Date(timeIntervalSince1970: baseT + Double(step) * 0.05)
            drawFreedomGundamTheme(canvas: canvas, powerFX: pfxCast, reactiveFX: rfxCast, s: snap)
            if canvas.recordedTexts.contains(where: { $0.contains("G.U.N.D.A.M Complex") }) {
                sawComplexBanner = true
            }
        }
        XCTAssertTrue(sawComplexBanner, "Boot Phase 3 must slam `G.U.N.D.A.M Complex` white top banner")
        XCTAssertFalse(rfxCast.freedomFX.bootActive, "SEED OS boot sequence must finish cleanly after ~2.85s")
        XCTAssertLessThan(rfxCast.freedomFX.syncBannerElapsed, 1.0, "Post-boot optical lock confirmation strip must trigger")

        // 2c. While casting stays connected (`dashboardConnected == true`), returning from a +8.0s Stage-3 opaque Nitro takeover
        //     must NEVER re-trigger SEED OS boot!
        snap.isSimulated = true
        snap.speedKmh = 52.0
        snap.timestamp = Date(timeIntervalSince1970: baseT + 12.0)
        drawFreedomGundamTheme(canvas: canvas, powerFX: pfxCast, reactiveFX: rfxCast, s: snap)
        XCTAssertFalse(rfxCast.freedomFX.bootActive, "Long gap (+8s after Nitro) while casting must not re-trigger boot")
        snap.timestamp = Date(timeIntervalSince1970: baseT + 12.05)
        drawFreedomGundamTheme(canvas: canvas, powerFX: pfxCast, reactiveFX: rfxCast, s: snap)
        XCTAssertFalse(rfxCast.freedomFX.bootActive, "Frame right after +8s Nitro gap while casting must not re-trigger boot")
        snap.isSimulated = false

        // 3. Gear shift (`D -> S`) + Full Burst overdrive + Standby lock (and NO regen text)
        snap.speedKmh = 62.0
        snap.vehiclePowerWatts = 2900.0
        snap.vehicleGear = VehicleGearReading.fromNinebotRaw(3)
        canvas.recordedTexts.removeAll()
        for step in 242...250 {
            snap.timestamp = Date(timeIntervalSince1970: baseT + Double(step) * 0.05)
            drawFreedomGundamTheme(canvas: canvas, powerFX: pfxCast, reactiveFX: rfxCast, s: snap)
        }
        XCTAssertGreaterThan(rfxCast.freedomFX.overdriveMix, 0.70, "High power must ramp Full Burst overdriveMix")
        XCTAssertTrue(canvas.recordedTexts.contains { $0.contains("MODE SHIFT") }, "Gear shift sub-monitor must render")

        // Negative watts & hard deceleration at high animTime must NOT render removed DEUTERION RECHARGE banner
        // AND must keep vent/wing/bokeh flow accumulators strictly increasing outward (NEVER sucking back inward!).
        rfxCast.freedomFX.animTime = 45.0
        var prevVentAccum = rfxCast.freedomFX.ventFlowAccum
        var prevWingAccum = rfxCast.freedomFX.wingFlowAccum
        var prevBokehAccum = rfxCast.freedomFX.bokehFlowAccum
        canvas.recordedTexts.removeAll()
        for step in 251...265 {
            let frac = Double(step - 251) / 14.0
            snap.speedKmh = 68.0 - frac * 56.0
            snap.vehiclePowerWatts = 2900.0 - frac * 3850.0
            snap.timestamp = Date(timeIntervalSince1970: baseT + Double(step) * 0.05)
            drawFreedomGundamTheme(canvas: canvas, powerFX: pfxCast, reactiveFX: rfxCast, s: snap)
            XCTAssertGreaterThan(rfxCast.freedomFX.ventFlowAccum, prevVentAccum, "Red vent exhaust must NEVER reverse inward during decel/regen")
            XCTAssertGreaterThan(rfxCast.freedomFX.wingFlowAccum, prevWingAccum, "Wing plasma flames must NEVER reverse inward during decel/regen")
            XCTAssertGreaterThan(rfxCast.freedomFX.bokehFlowAccum, prevBokehAccum, "Floating bokeh motes must NEVER reverse during decel/regen")
            prevVentAccum = rfxCast.freedomFX.ventFlowAccum
            prevWingAccum = rfxCast.freedomFX.wingFlowAccum
            prevBokehAccum = rfxCast.freedomFX.bokehFlowAccum
        }
        XCTAssertFalse(canvas.recordedTexts.contains { $0.contains("DEUTERION RECHARGE") }, "Charging/regen banner must be removed")

        // Standby lock when vehicleMainPowerOn == false, then wake triggers SEED OS boot again while casting
        snap.speedKmh = 0.0
        snap.vehiclePowerWatts = 0.0
        snap.vehicleMainPowerOn = false
        for step in 266...280 {
            snap.timestamp = Date(timeIntervalSince1970: baseT + Double(step) * 0.05)
            drawFreedomGundamTheme(canvas: canvas, powerFX: pfxCast, reactiveFX: rfxCast, s: snap)
        }
        XCTAssertGreaterThan(rfxCast.freedomFX.standbyMix, 0.80)
        snap.vehicleMainPowerOn = true
        snap.timestamp = Date(timeIntervalSince1970: baseT + 281.0 * 0.05)
        drawFreedomGundamTheme(canvas: canvas, powerFX: pfxCast, reactiveFX: rfxCast, s: snap)
        XCTAssertTrue(rfxCast.freedomFX.bootActive, "Powering main power OFF -> ON while casting must re-run SEED OS boot sequence")

        // 4. Mid-ride live switch safety (speed >= 8 km/h while casting never blocks screen with boot terminal)
        let rfxMid = ReactiveThemeState()
        let pfxMid = PowerFXState()
        var fastSnap = snap
        fastSnap.speedKmh = 46.0
        fastSnap.isSimulated = false
        fastSnap.dashboardConnected = true
        fastSnap.timestamp = Date(timeIntervalSince1970: baseT)
        drawFreedomGundamTheme(canvas: canvas, powerFX: pfxMid, reactiveFX: rfxMid, s: fastSnap)
        fastSnap.timestamp = Date(timeIntervalSince1970: baseT + 0.05)
        drawFreedomGundamTheme(canvas: canvas, powerFX: pfxMid, reactiveFX: rfxMid, s: fastSnap)
        XCTAssertFalse(rfxMid.freedomFX.bootActive, "Live switch at 46 km/h must skip blocking boot terminal for safety")
        XCTAssertLessThan(rfxMid.freedomFX.psSweepElapsed, 0.5, "Live switch at speed should trigger quick PS Armor sweep")

        // 5. Custom SEED Nitro Effect (`drawFreedomNitroEffect`):
        //    - Stage-1 pre-takeover (strobeDelaySec=2.0) MUST show ZERO outside-Nitro enemy targets!
        //    - Stage-3 takeover MUST lock strictly Right -> Left -> Final Green Circle Lock-Down (~1.75s) -> Thickened Sustained Full Burst (>=2.24s)!
        let nitroCanvas = StubGearDashCanvas()
        let nitroSeqFX = NitroOverlayFXState()
        var stage1Snap = snap
        stage1Snap.speedKmh = 68.0
        stage1Snap.vehiclePowerWatts = 3100.0
        stage1Snap.nitro = NitroReading(
            isEnabled: true, hasTank: true, isOpen: true, isActive: false,
            levelPercent: 84.0, intensity: 1.0, isFactorySource: false,
            colorId: "purple", strobeDelaySec: 2.0
        )
        stage1Snap.timestamp = Date(timeIntervalSince1970: baseT + 400.0)
        stepNitroOverlayFX(fx: nitroSeqFX, s: stage1Snap, themeKey: DashboardTheme.freedom.rawValue)
        stage1Snap.nitro.isActive = true
        for step in 1...30 {
            stage1Snap.timestamp = Date(timeIntervalSince1970: baseT + 400.0 + Double(step) * 0.05)
            stepNitroOverlayFX(fx: nitroSeqFX, s: stage1Snap, themeKey: DashboardTheme.freedom.rawValue)
            if step == 10 || step == 30 {
                // t = 0.50s and 1.50s inside 2.0s Stage-1 pre-strobe (`takeoverMix == 0.0`)
                XCTAssertEqual(nitroSeqFX.takeoverMix, 0.0, accuracy: 1e-6)
                nitroCanvas.recordedTexts.removeAll()
                nitroCanvas.recordedArcs.removeAll()
                let nCtx = makeNitroEffectContext(canvas: nitroCanvas, nitroFX: nitroSeqFX, powerFX: pfxCast, reactiveFX: rfxCast, s: stage1Snap, isLightTheme: false)
                drawFreedomNitroEffect(canvas: nitroCanvas, ctx: nCtx)
                let hasCrimsonTarget = nitroCanvas.recordedArcs.contains { $0.color.r > 240.0 && $0.color.g < 60.0 && $0.color.b < 90.0 }
                XCTAssertFalse(hasCrimsonTarget, "Stage-1 pre-takeover outside Nitro must draw ZERO enemy target reticles")
                XCTAssertFalse(nitroCanvas.recordedTexts.contains { $0.contains("MULTI LOCK-ON") }, "Stage-1 pre-takeover must not show cockpit lock-on HUD")
            }
        }

        // Immediate takeover (strobeDelaySec=0.0): verify Right -> Left order, Final Green Circle Lock-Down, and Sustained Firing!
        let lockSeqFX = NitroOverlayFXState()
        var lockSnap = stage1Snap
        lockSnap.nitro.strobeDelaySec = 0.0
        lockSnap.nitro.isActive = false
        lockSnap.timestamp = Date(timeIntervalSince1970: baseT + 500.0)
        stepNitroOverlayFX(fx: lockSeqFX, s: lockSnap, themeKey: DashboardTheme.freedom.rawValue)
        lockSnap.nitro.isActive = true
        let wFive = DashScreenProfile.fiveInch.width
        for step in 1...100 {
            lockSnap.timestamp = Date(timeIntervalSince1970: baseT + 500.0 + Double(step) * 0.05)
            stepNitroOverlayFX(fx: lockSeqFX, s: lockSnap, themeKey: DashboardTheme.freedom.rawValue)
            if step == 12 {
                // t = 0.60s: early lock-on -> far-right locked, far-left NOT locked yet!
                nitroCanvas.recordedTexts.removeAll()
                nitroCanvas.recordedArcs.removeAll()
                let nCtx = makeNitroEffectContext(canvas: nitroCanvas, nitroFX: lockSeqFX, powerFX: pfxCast, reactiveFX: rfxCast, s: lockSnap, isLightTheme: false)
                drawFreedomNitroEffect(canvas: nitroCanvas, ctx: nCtx)
                XCTAssertTrue(nitroCanvas.recordedTexts.contains { $0.contains("MULTI LOCK-ON") })
                let rightLocked = nitroCanvas.recordedArcs.contains { $0.color.r > 240.0 && $0.color.g < 60.0 && $0.cx > wFive * 0.70 }
                let leftLocked = nitroCanvas.recordedArcs.contains { $0.color.r > 240.0 && $0.color.g < 60.0 && $0.cx < wFive * 0.30 }
                XCTAssertTrue(rightLocked, "Right-to-Left lock-on must acquire far-right target first by 0.60s")
                XCTAssertFalse(leftLocked, "Right-to-Left lock-on must NOT acquire far-left target yet at 0.60s")
            } else if step == 35 {
                // t = 1.75s: Climax Final Green Circle Lock-Down actively contracting on far-left target before firing!
                nitroCanvas.recordedTexts.removeAll()
                nitroCanvas.recordedArcs.removeAll()
                let nCtx = makeNitroEffectContext(canvas: nitroCanvas, nitroFX: lockSeqFX, powerFX: pfxCast, reactiveFX: rfxCast, s: lockSnap, isLightTheme: false)
                drawFreedomNitroEffect(canvas: nitroCanvas, ctx: nCtx)
                let hasFinalGreenCircle = nitroCanvas.recordedArcs.contains {
                    $0.color.g > 235.0 && $0.color.r < 100.0 && $0.cx < wFive * 0.30 && $0.radius > 16.0
                }
                XCTAssertTrue(hasFinalGreenCircle, "Final green circle must actively contract on far-left target at 1.75s")
                XCTAssertFalse(nitroCanvas.recordedTexts.contains { $0.contains("HiMAT FULL BURST") }, "Cannons must wait until final green lock-down completes at 2.24s")
            } else if step == 51 || step == 100 {
                // t = 2.55s and 5.00s: Sustained Full Burst firing with all 5 crimson void locks held!
                nitroCanvas.recordedTexts.removeAll()
                nitroCanvas.recordedArcs.removeAll()
                let nCtx = makeNitroEffectContext(canvas: nitroCanvas, nitroFX: lockSeqFX, powerFX: pfxCast, reactiveFX: rfxCast, s: lockSnap, isLightTheme: false)
                drawFreedomNitroEffect(canvas: nitroCanvas, ctx: nCtx)
                XCTAssertTrue(nitroCanvas.recordedTexts.contains { $0.contains("HiMAT FULL BURST") })
                let farRightHeld = nitroCanvas.recordedArcs.contains { $0.color.r > 240.0 && $0.color.g < 60.0 && $0.cx > wFive * 0.70 }
                let farLeftHeld = nitroCanvas.recordedArcs.contains { $0.color.r > 240.0 && $0.color.g < 60.0 && $0.cx < wFive * 0.30 }
                XCTAssertTrue(farRightHeld && farLeftHeld, "All 5 right-to-left void locks must stay continuously locked during sustained firing")
            }
        }

        let nitroFX = NitroOverlayFXState()
        var nitroSnap = snap
        nitroSnap.speedKmh = 68.0
        nitroSnap.vehiclePowerWatts = 3100.0
        nitroSnap.nitro = NitroReading(
            isEnabled: true, hasTank: true, isOpen: true, isActive: true,
            levelPercent: 84.0, intensity: 1.0, isFactorySource: false,
            colorId: "purple", strobeDelaySec: 2.0
        )
        stepNitroOverlayFX(fx: nitroFX, s: nitroSnap, themeKey: DashboardTheme.freedom.rawValue)
        XCTAssertTrue(shouldSkipBaseThemeForNitro(theme: .freedom, nitroFX: nitroFX))

        let renderer = DashboardRenderer()
        for profile in [DashScreenProfile.fiveInch, .fourThreeInch, .sevenInch, .cleanFullScreen, .topLeftKeepout] {
            let pb = try XCTUnwrap(renderer.renderPixelBuffer(snapshot: nitroSnap, theme: .freedom, screenProfile: profile))
            XCTAssertEqual(CVPixelBufferGetWidth(pb), Int(profile.width))
            XCTAssertEqual(CVPixelBufferGetHeight(pb), Int(profile.height))
        }

        // Optional visual audit hook (only writes files when FREEDOM_DUMP_FX_DIR env var is explicitly set)
        if let dumpDir = ProcessInfo.processInfo.environment["FREEDOM_DUMP_FX_DIR"], !dumpDir.isEmpty {
            try FileManager.default.createDirectory(atPath: dumpDir, withIntermediateDirectories: true)
            func saveFrame(_ name: String, _ r: DashboardRenderer, _ s: TelemetrySnapshot, _ p: DashScreenProfile = .fiveInch) throws {
                let pb = try XCTUnwrap(r.renderPixelBuffer(snapshot: s, theme: .freedom, screenProfile: p))
                let cg = try XCTUnwrap(r.makeCGImage(from: pb))
                let jpg = try XCTUnwrap(r.encodeJPEG(from: cg, quality: 0.92))
                try jpg.write(to: URL(fileURLWithPath: "\(dumpDir)/\(name).jpg"))
            }
            let rSeq = DashboardRenderer()
            var seq = snap
            seq.speedKmh = 0.0
            seq.vehiclePowerWatts = 0.0
            seq.vehicleMainPowerOn = true
            seq.vehicleGear = VehicleGearReading.fromNinebotRaw(2)
            seq.nitro = NitroReading(isEnabled: true, hasTank: true, isOpen: true, isActive: false, levelPercent: 84.0, colorId: "purple")
            seq.timestamp = Date(timeIntervalSince1970: baseT)
            _ = rSeq.renderPixelBuffer(snapshot: seq, theme: .freedom, screenProfile: .fiveInch)
            // Boot Phase 1 (0.25s): ZAFT crest + MOBILE SUIT NEO OPERATION SYSTEM
            for k in 1...5 {
                seq.timestamp = Date(timeIntervalSince1970: baseT + Double(k) * 0.05)
                _ = rSeq.renderPixelBuffer(snapshot: seq, theme: .freedom, screenProfile: .fiveInch)
            }
            try saveFrame("01_seed_boot_phase1_zaft_5inch", rSeq, seq, .fiveInch)
            // Boot Phase 2 (1.30s): Royal-blue OS box + G.U.N.D.A.M mid-sweep!
            for k in 6...26 {
                seq.timestamp = Date(timeIntervalSince1970: baseT + Double(k) * 0.05)
                _ = rSeq.renderPixelBuffer(snapshot: seq, theme: .freedom, screenProfile: .fiveInch)
            }
            try saveFrame("02_seed_boot_phase2_sweep_5inch", rSeq, seq, .fiveInch)
            // Boot Phase 3 (2.05s): Solid white `G.U.N.D.A.M Complex` top bar + neon red lines!
            for k in 27...41 {
                seq.timestamp = Date(timeIntervalSince1970: baseT + Double(k) * 0.05)
                _ = rSeq.renderPixelBuffer(snapshot: seq, theme: .freedom, screenProfile: .fiveInch)
            }
            try saveFrame("03_seed_boot_phase3_banner_5inch", rSeq, seq, .fiveInch)
            // Also capture cleanFullScreen Phase 3
            let rClean = DashboardRenderer()
            var cSeq = seq
            cSeq.timestamp = Date(timeIntervalSince1970: baseT)
            _ = rClean.renderPixelBuffer(snapshot: cSeq, theme: .freedom, screenProfile: .cleanFullScreen)
            for k in 1...41 {
                cSeq.timestamp = Date(timeIntervalSince1970: baseT + Double(k) * 0.05)
                _ = rClean.renderPixelBuffer(snapshot: cSeq, theme: .freedom, screenProfile: .cleanFullScreen)
            }
            try saveFrame("04_seed_boot_phase3_clean", rClean, cSeq, .cleanFullScreen)
            // Boot Phase 4 (2.50s): Panoramic emerald/amber notched circular optical iris!
            for k in 42...50 {
                seq.timestamp = Date(timeIntervalSince1970: baseT + Double(k) * 0.05)
                _ = rSeq.renderPixelBuffer(snapshot: seq, theme: .freedom, screenProfile: .fiveInch)
            }
            try saveFrame("05_seed_boot_phase4_iris_5inch", rSeq, seq, .fiveInch)
            // Live Cruise + 3-step Wing Flame Continuous Motion Strip (0.08s spacing -> proves smooth continuous flow & zero bleed!)
            seq.speedKmh = 58.0
            seq.vehiclePowerWatts = 1480.0
            for k in 51...115 {
                seq.timestamp = Date(timeIntervalSince1970: baseT + Double(k) * 0.05)
                _ = rSeq.renderPixelBuffer(snapshot: seq, theme: .freedom, screenProfile: .fiveInch)
            }
            try saveFrame("06_cruise_5inch", rSeq, seq, .fiveInch)
            try saveFrame("06a_wing_t0", rSeq, seq, .fiveInch)
            seq.timestamp = Date(timeIntervalSince1970: baseT + 115.0 * 0.05 + 0.08)
            try saveFrame("06b_wing_t1", rSeq, seq, .fiveInch)
            seq.timestamp = Date(timeIntervalSince1970: baseT + 115.0 * 0.05 + 0.16)
            try saveFrame("06c_wing_t2", rSeq, seq, .fiveInch)
            let rFull = DashboardRenderer()
            var fSnap = seq
            fSnap.timestamp = Date(timeIntervalSince1970: baseT + 100.0)
            try saveFrame("07_cruise_clean_full", rFull, fSnap, .cleanFullScreen)
            let rZeeho = DashboardRenderer()
            try saveFrame("07b_cruise_zeeho_62", rZeeho, fSnap, .zeehoSixTwoInch)
            // Gear Shift D -> S (crimson eye surge ONLY on eye, zero forehead flare!)
            seq.vehicleGear = VehicleGearReading.fromNinebotRaw(3)
            for k in 116...120 {
                seq.timestamp = Date(timeIntervalSince1970: baseT + Double(k) * 0.05)
                _ = rSeq.renderPixelBuffer(snapshot: seq, theme: .freedom, screenProfile: .fiveInch)
            }
            seq.timestamp = Date(timeIntervalSince1970: baseT + 121.0 * 0.05)
            try saveFrame("08_gear_shift_S_crimson", rSeq, seq, .fiveInch)
            // Steady S-Gear Cruise (1.8s after shift: eye stays ALWAYS-LIT crimson with no wide horizontal bar!)
            for k in 122...158 {
                seq.timestamp = Date(timeIntervalSince1970: baseT + Double(k) * 0.05)
                _ = rSeq.renderPixelBuffer(snapshot: seq, theme: .freedom, screenProfile: .fiveInch)
            }
            try saveFrame("06b_cruise_S_steady_crimson_eye", rSeq, seq, .fiveInch)
            // Gear Shift S -> E and settle to Steady E-Gear Cruise (always-lit emerald eye!)
            seq.vehicleGear = VehicleGearReading.fromNinebotRaw(1)
            for k in 159...163 {
                seq.timestamp = Date(timeIntervalSince1970: baseT + Double(k) * 0.05)
                _ = rSeq.renderPixelBuffer(snapshot: seq, theme: .freedom, screenProfile: .fiveInch)
            }
            seq.timestamp = Date(timeIntervalSince1970: baseT + 164.0 * 0.05)
            try saveFrame("08b_gear_shift_E_emerald", rSeq, seq, .fiveInch)
            for k in 165...200 {
                seq.timestamp = Date(timeIntervalSince1970: baseT + Double(k) * 0.05)
                _ = rSeq.renderPixelBuffer(snapshot: seq, theme: .freedom, screenProfile: .fiveInch)
            }
            try saveFrame("06c_cruise_E_steady_emerald_eye", rSeq, seq, .fiveInch)
            // Full Burst Overdrive (2950W + X2 gear)
            seq.speedKmh = 68.0
            seq.vehiclePowerWatts = 2950.0
            seq.vehicleGear = VehicleGearReading.fromNinebotRaw(4)
            for k in 201...240 {
                seq.timestamp = Date(timeIntervalSince1970: baseT + Double(k) * 0.05)
                _ = rSeq.renderPixelBuffer(snapshot: seq, theme: .freedom, screenProfile: .fiveInch)
            }
            try saveFrame("09_full_burst_overdrive", rSeq, seq, .fiveInch)
            // Phase Shift Armor Deactivated Standby
            seq.speedKmh = 0.0
            seq.vehiclePowerWatts = 0.0
            seq.vehicleMainPowerOn = false
            for k in 241...270 {
                seq.timestamp = Date(timeIntervalSince1970: baseT + Double(k) * 0.05)
                _ = rSeq.renderPixelBuffer(snapshot: seq, theme: .freedom, screenProfile: .fiveInch)
            }
            try saveFrame("10_standby_lock", rSeq, seq, .fiveInch)
            // First-Person Cockpit "五彩大炮" V7 Choreography:
            //   11a: Stage-1 pre-strobe (strobeDelaySec=2.0, t=0.80s) -> ZERO enemy targets outside Nitro!
            //   11b: Right-to-Left mid-lock (rawT=1.02s)
            //   11c: Climax Final Double Green Circle Lock-Down on far-left target (rawT=1.78s)
            //   11d: Anime f_34 Amber Bow-Tie Lock Confirm Snap (rawT=2.04s)
            //   12:  Thickened 5-Color Rainbow Cannons firing (rawT=2.65s)
            //   13:  Thickened 5-Color Rainbow Cannons sustained hold (rawT=5.20s)
            let rStage1 = DashboardRenderer()
            var s1Seq = nitroSnap
            s1Seq.nitro = NitroReading(
                isEnabled: true, hasTank: true, isOpen: true, isActive: false,
                levelPercent: 84.0, intensity: 1.0, isFactorySource: false,
                colorId: "purple", strobeDelaySec: 2.0
            )
            s1Seq.timestamp = Date(timeIntervalSince1970: baseT + 280.0)
            _ = rStage1.renderPixelBuffer(snapshot: s1Seq, theme: .freedom, screenProfile: .fiveInch)
            s1Seq.nitro.isActive = true
            for k in 1...15 {
                s1Seq.timestamp = Date(timeIntervalSince1970: baseT + 280.0 + Double(k) * 0.05)
                _ = rStage1.renderPixelBuffer(snapshot: s1Seq, theme: .freedom, screenProfile: .fiveInch)
            }
            s1Seq.timestamp = Date(timeIntervalSince1970: baseT + 280.80)
            try saveFrame("11a_nitro_stage1_clean_no_targets_5inch", rStage1, s1Seq, .fiveInch)

            let rNitroSeq = DashboardRenderer()
            var nSeq = nitroSnap
            nSeq.nitro = NitroReading(
                isEnabled: true, hasTank: true, isOpen: true, isActive: true,
                levelPercent: 84.0, intensity: 1.0, isFactorySource: false,
                colorId: "purple", strobeDelaySec: 0.0
            )
            // Prime inactive -> active transition so effectTime starts cleanly at 0.0s
            var nPrime = nSeq
            nPrime.nitro.isActive = false
            nPrime.timestamp = Date(timeIntervalSince1970: baseT + 300.0)
            _ = rNitroSeq.renderPixelBuffer(snapshot: nPrime, theme: .freedom, screenProfile: .fiveInch)
            // Step to rawT = 1.02s (Right-to-Left mid-lock: far-right & mid-right locked, center acquiring, left untouched!)
            for k in 1...20 {
                nSeq.timestamp = Date(timeIntervalSince1970: baseT + 300.0 + Double(k) * 0.05)
                _ = rNitroSeq.renderPixelBuffer(snapshot: nSeq, theme: .freedom, screenProfile: .fiveInch)
            }
            nSeq.timestamp = Date(timeIntervalSince1970: baseT + 301.02)
            try saveFrame("11b_nitro_lock_right_to_left_mid_5inch", rNitroSeq, nSeq, .fiveInch)
            // Step to rawT = 1.78s (Climax Final Double Neon-Green Circle locking down on far-left target!)
            for k in 21...35 {
                nSeq.timestamp = Date(timeIntervalSince1970: baseT + 300.0 + Double(k) * 0.05)
                _ = rNitroSeq.renderPixelBuffer(snapshot: nSeq, theme: .freedom, screenProfile: .fiveInch)
            }
            nSeq.timestamp = Date(timeIntervalSince1970: baseT + 301.78)
            try saveFrame("11c_nitro_final_green_circle_lockdown_5inch", rNitroSeq, nSeq, .fiveInch)
            // Step to rawT = 2.04s (Anime f_34 Amber Bow-Tie Confirmation Snap + 5th Crimson Lock!)
            for k in 36...40 {
                nSeq.timestamp = Date(timeIntervalSince1970: baseT + 300.0 + Double(k) * 0.05)
                _ = rNitroSeq.renderPixelBuffer(snapshot: nSeq, theme: .freedom, screenProfile: .fiveInch)
            }
            nSeq.timestamp = Date(timeIntervalSince1970: baseT + 302.04)
            try saveFrame("11d_nitro_final_lock_confirm_5inch", rNitroSeq, nSeq, .fiveInch)
            // Step to rawT = 2.65s (All 5 Thickened Rainbow Cannons continuously firing + Thick Golden Railgun Lightning!)
            for k in 41...52 {
                nSeq.timestamp = Date(timeIntervalSince1970: baseT + 300.0 + Double(k) * 0.05)
                _ = rNitroSeq.renderPixelBuffer(snapshot: nSeq, theme: .freedom, screenProfile: .fiveInch)
            }
            nSeq.timestamp = Date(timeIntervalSince1970: baseT + 302.65)
            try saveFrame("12_nitro_thick_5color_lasers_5inch", rNitroSeq, nSeq, .fiveInch)
            // Step to rawT = 5.20s (Sustained hold long after ignition!)
            for k in 53...103 {
                nSeq.timestamp = Date(timeIntervalSince1970: baseT + 300.0 + Double(k) * 0.05)
                _ = rNitroSeq.renderPixelBuffer(snapshot: nSeq, theme: .freedom, screenProfile: .fiveInch)
            }
            nSeq.timestamp = Date(timeIntervalSince1970: baseT + 305.20)
            try saveFrame("13_nitro_thick_5color_hold_5inch", rNitroSeq, nSeq, .fiveInch)
            // Full-width Rainbow Cannon Nitro static snapshot (`fx.didSnap == true` -> instant Full Burst!)
            let rNitroFull = DashboardRenderer()
            try saveFrame("14_nitro_clean_full", rNitroFull, nitroSnap, .cleanFullScreen)
            // Navigation Mounted on 5-inch (verify zero overlap between Nav, Floating Speed, and 3/4 Freedom Gundam)
            let rNav = DashboardRenderer()
            var navSnap = fSnap
            navSnap.navigation = NavigationHUDState(
                status: .navigating,
                maneuver: .right,
                nextTurnDistanceMeters: 180.0,
                nextRoadName: "滨海大道"
            )
            navSnap.timestamp = Date(timeIntervalSince1970: baseT + 200.0)
            try saveFrame("15_nav_5inch", rNav, navSnap, .fiveInch)
        }
    }

    func testCustomWallpaperGeometryStoreScrimAndPerThemeIsolation() throws {
        // 1. Registry capability matrix: exactly 9 dark official themes opt in, all light/scene/community stay false.
        let expectedSupported: Set<DashboardTheme> = [
            .apexDial, .bladeSport, .cyberSport, .hyperdrive, .kinetikRace,
            .motoSport, .navHud, .trackPro, .virtualCockpit
        ]
        let actualSupported = Set(DashboardTheme.allCases.filter { $0.capabilities.supportsCustomWallpaper })
        XCTAssertEqual(actualSupported, expectedSupported)
        for t in actualSupported {
            XCTAssertFalse(t.isLightAppearance)
            XCTAssertFalse(t.capabilities.usesFullScreenMap)
        }

        // 2. Clamping bounds enforcement (dimStrength allows 0%..85% and clamps negative values to 0%)
        let unsafeCfg = CustomWallpaperConfig(
            isEnabled: true,
            zoom: 9.0,
            offsetX: -5.0,
            offsetY: .nan,
            dimStrength: -0.25,
            dynamicRidingVeil: true,
            imageLuminance: 2.5,
            revision: -4
        ).clamped()
        XCTAssertEqual(unsafeCfg.zoom, CustomWallpaperConfig.maxZoom, accuracy: 1e-6)
        XCTAssertEqual(unsafeCfg.offsetX, -1.0, accuracy: 1e-6)
        XCTAssertEqual(unsafeCfg.offsetY, 0.0, accuracy: 1e-6)
        XCTAssertEqual(unsafeCfg.dimStrength, CustomWallpaperConfig.minDimStrength, accuracy: 1e-6)
        XCTAssertEqual(CustomWallpaperConfig.minDimStrength, 0.0, accuracy: 1e-6)
        XCTAssertEqual(CustomWallpaperConfig(dimStrength: 0.0).clamped().dimStrength, 0.0, accuracy: 1e-6)
        XCTAssertEqual(unsafeCfg.imageLuminance, 1.0, accuracy: 1e-6)
        XCTAssertEqual(unsafeCfg.revision, 0)

        // 3. computeWallpaperDrawRect guarantees zero uncovered margins across all screen profiles, orientations, zoom & pan
        let imageDims: [(Double, Double)] = [(1600, 900), (900, 1600), (1000, 1000), (480, 272)]
        let profiles: [DashScreenProfile] = [.fourThreeInch, .fiveInch, .sevenInch, .zeehoSixTwoInch, .zeehoAE3FiveInch, .phoneFullScreen(aspectRatio: 21.0 / 9.0)]
        for (iw, ih) in imageDims {
            for sp in profiles {
                let target = DashRect(x: 0, y: 0, width: sp.width, height: sp.height)
                for z in [1.0, 1.75, 4.0] {
                    for ox in [-1.0, 0.0, 1.0] {
                        for oy in [-1.0, 0.0, 1.0] {
                            let r = computeWallpaperDrawRect(
                                imageWidth: iw, imageHeight: ih,
                                target: target, zoom: z, offsetX: ox, offsetY: oy
                            )
                            XCTAssertLessThanOrEqual(r.minX, target.minX + 1e-6)
                            XCTAssertLessThanOrEqual(r.minY, target.minY + 1e-6)
                            XCTAssertGreaterThanOrEqual(r.maxX, target.maxX - 1e-6)
                            XCTAssertGreaterThanOrEqual(r.maxY, target.maxY - 1e-6)
                            XCTAssertEqual(r.width / r.height, iw / ih, accuracy: 1e-4)
                        }
                    }
                }
            }
        }

        // 4. Per-theme CustomWallpaperStore sanitization (downsample <=1600, transparent PNG -> black, luminance, isolation)
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("NinebotDashWallpaperTest-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }
        let store = CustomWallpaperStore(baseDirectory: tempDir)

        func makeEncodedImage(width: Int, height: Int, r: CGFloat, g: CGFloat, b: CGFloat, a: CGFloat, asPNG: Bool) throws -> Data {
            let srgb = CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()
            let ctx = try XCTUnwrap(CGContext(
                data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width * 4,
                space: srgb,
                bitmapInfo: CGBitmapInfo.byteOrder32Big.rawValue | CGImageAlphaInfo.premultipliedLast.rawValue
            ))
            ctx.clear(CGRect(x: 0, y: 0, width: width, height: height))
            ctx.setFillColor(red: r, green: g, blue: b, alpha: a)
            ctx.fill(CGRect(x: 0, y: 0, width: width, height: height))
            let cg = try XCTUnwrap(ctx.makeImage())
            let out = NSMutableData()
            let uti = (asPNG ? "public.png" : "public.jpeg") as CFString
            let dest = try XCTUnwrap(CGImageDestinationCreateWithData(out, uti, 1, nil))
            CGImageDestinationAddImage(dest, cg, nil)
            XCTAssertTrue(CGImageDestinationFinalize(dest))
            return out as Data
        }

        // Reject unsupported light theme
        let whiteLarge = try makeEncodedImage(width: 2400, height: 1200, r: 1, g: 1, b: 1, a: 1, asPNG: false)
        XCTAssertThrowsError(try store.saveImportedImage(data: whiteLarge, for: .daylightClean))

        // Import oversized white photo for cyberSport -> downsampled to <=1600, luminance ~1.0
        let savedCyber = try store.saveImportedImage(data: whiteLarge, for: .cyberSport)
        XCTAssertEqual(max(savedCyber.image.width, savedCyber.image.height), CustomWallpaperStore.maxPixelDimension)
        XCTAssertGreaterThan(savedCyber.config.imageLuminance, 0.95)
        XCTAssertTrue(store.hasImage(for: .cyberSport))
        XCTAssertFalse(store.hasImage(for: .navHud))

        // Import fully transparent PNG for navHud -> flattened onto pure black, luminance ~0.0
        let transparentPNG = try makeEncodedImage(width: 400, height: 300, r: 0, g: 0, b: 0, a: 0, asPNG: true)
        let savedNav = try store.saveImportedImage(data: transparentPNG, for: .navHud)
        XCTAssertLessThan(savedNav.config.imageLuminance, 0.02)
        XCTAssertEqual(store.themesWithImage(), Set([.cyberSport, .navHud]))

        // Reload store from disk and confirm per-theme persistence
        let reloadedStore = CustomWallpaperStore(baseDirectory: tempDir)
        XCTAssertEqual(reloadedStore.themesWithImage(), Set([.cyberSport, .navHud]))
        XCTAssertGreaterThan(reloadedStore.config(for: .cyberSport).imageLuminance, 0.95)
        XCTAssertLessThan(reloadedStore.config(for: .navHud).imageLuminance, 0.02)
        XCTAssertNotNil(reloadedStore.loadImage(for: .cyberSport))

        // 5. Render verification across all 9 themes on 4.3" & 5":
        //    - Pure white wallpaper under recommended dimming (0.38) while riding keeps corner/backdrop safely attenuated
        //    - Parked (0 km/h, dynamicRidingVeil=true) is visibly brighter than riding (48 km/h)
        //    - Zero dimming (0.0) renders raw un-attenuated wallpaper cleanly
        //    - Binding wallpaper for theme A never leaks to theme B
        let renderer = DashboardRenderer()
        let safeDimCfg = CustomWallpaperConfig(
            isEnabled: true, zoom: 1.0, offsetX: 0.0, offsetY: 0.0,
            dimStrength: CustomWallpaperConfig.recommendedSafeDimStrength,
            dynamicRidingVeil: true, imageLuminance: 1.0, revision: 2
        )
        let zeroDimCfg = CustomWallpaperConfig(
            isEnabled: true, zoom: 1.0, offsetX: 0.0, offsetY: 0.0,
            dimStrength: 0.0,
            dynamicRidingVeil: true, imageLuminance: 1.0, revision: 3
        )
        func cornerLuma(_ pb: CVPixelBuffer) -> Double {
            CVPixelBufferLockBaseAddress(pb, .readOnly)
            defer { CVPixelBufferUnlockBaseAddress(pb, .readOnly) }
            guard let base = CVPixelBufferGetBaseAddress(pb)?.assumingMemoryBound(to: UInt8.self) else { return 0 }
            let bpr = CVPixelBufferGetBytesPerRow(pb)
            let off = 10 * bpr + 12 * 4
            let b = Double(base[off]) / 255.0
            let g = Double(base[off + 1]) / 255.0
            let r = Double(base[off + 2]) / 255.0
            return 0.2126 * r + 0.7152 * g + 0.0722 * b
        }

        for theme in expectedSupported {
            renderer.setCustomWallpaper(savedCyber.image, for: theme, config: safeDimCfg)
            let parkedSnap = TelemetrySnapshot(
                speedKmh: 0.0, timestamp: Date(timeIntervalSinceReferenceDate: 1000.0),
                wallpaper: safeDimCfg.toPresentation(hasImage: true)
            )
            let ridingSnap = TelemetrySnapshot(
                speedKmh: 48.0, timestamp: Date(timeIntervalSinceReferenceDate: 1010.0),
                wallpaper: safeDimCfg.toPresentation(hasImage: true)
            )
            let pbParked = try XCTUnwrap(renderer.renderPixelBuffer(snapshot: parkedSnap, theme: theme, screenProfile: .fourThreeInch))
            let pbRiding = try XCTUnwrap(renderer.renderPixelBuffer(snapshot: ridingSnap, theme: theme, screenProfile: .fourThreeInch))
            let lumaParked = cornerLuma(pbParked)
            let lumaRiding = cornerLuma(pbRiding)
            XCTAssertGreaterThan(lumaParked, 0.12, "\(theme.rawValue) parked wallpaper must be visibly present in full-bleed backdrop")
            XCTAssertGreaterThan(lumaRiding, 0.05, "\(theme.rawValue) riding wallpaper must remain visible")
            XCTAssertLessThan(lumaRiding, 0.45, "\(theme.rawValue) pure-white wallpaper must be attenuated by safety scrim at 38% while riding")
            XCTAssertGreaterThan(lumaParked, lumaRiding + 0.04, "\(theme.rawValue) parked showcase must be brighter than riding protection")
        }

        // Verify 0% dimStrength renders un-dimmed white backdrop cleanly
        renderer.setCustomWallpaper(savedCyber.image, for: .cyberSport, config: zeroDimCfg)
        let zeroDimSnap = TelemetrySnapshot(
            speedKmh: 48.0, timestamp: Date(timeIntervalSinceReferenceDate: 1500.0),
            wallpaper: zeroDimCfg.toPresentation(hasImage: true)
        )
        let pbZeroDim = try XCTUnwrap(renderer.renderPixelBuffer(snapshot: zeroDimSnap, theme: .cyberSport, screenProfile: .fourThreeInch))
        XCTAssertGreaterThan(cornerLuma(pbZeroDim), 0.90, "0% dimStrength must render unmodified raw wallpaper without forced dark veil")

        // Theme isolation: wallpaper bound for cyberSport must NOT render on navHud
        renderer.setCustomWallpaper(savedCyber.image, for: .cyberSport, config: safeDimCfg)
        let navSnap = TelemetrySnapshot(speedKmh: 48.0, timestamp: Date(timeIntervalSinceReferenceDate: 2000.0))
        let pbNavClean = try XCTUnwrap(renderer.renderPixelBuffer(snapshot: navSnap, theme: .navHud, screenProfile: .fiveInch))
        XCTAssertEqual(cornerLuma(pbNavClean), 0.0, accuracy: 0.001, "Wallpaper bound for cyberSport must not leak to navHud")

        // Clearing removes file & config
        store.clearWallpaper(for: .cyberSport)
        XCTAssertFalse(store.hasImage(for: .cyberSport))
        XCTAssertTrue(store.hasImage(for: .navHud))

        // 6. DashboardFrameGate wakes immediately on wallpaper revision change & keeps smooth parked<->riding veil transition
        let gate = DashboardFrameGate(idleKeepaliveInterval: 0.5)
        var wpSnap = TelemetrySnapshot(
            speedKmh: 0.0,
            wallpaper: WallpaperPresentation(hasWallpaper: true, dimStrength: 0.55, dynamicRidingVeil: true, imageLuminance: 0.5, revision: 1)
        )
        XCTAssertTrue(gate.shouldSend(snapshot: wpSnap, theme: .cyberSport, uptime: 10.0))
        XCTAssertFalse(gate.shouldSend(snapshot: wpSnap, theme: .cyberSport, uptime: 10.1))
        wpSnap.wallpaper.revision = 2
        XCTAssertTrue(gate.shouldSend(snapshot: wpSnap, theme: .cyberSport, uptime: 10.12), "Wallpaper revision bump must wake parked frame gate immediately")
        wpSnap.speedKmh = 20.0
        XCTAssertTrue(gate.shouldSend(snapshot: wpSnap, theme: .cyberSport, uptime: 11.0))
        wpSnap.speedKmh = 0.0
        XCTAssertTrue(gate.shouldSend(snapshot: wpSnap, theme: .cyberSport, uptime: 12.0))
        XCTAssertTrue(gate.shouldSend(snapshot: wpSnap, theme: .cyberSport, uptime: 12.1), "Veil ease window should allow smooth parked reveal frames")
        XCTAssertTrue(gate.shouldSend(snapshot: wpSnap, theme: .cyberSport, uptime: 15.0))
        XCTAssertFalse(gate.shouldSend(snapshot: wpSnap, theme: .cyberSport, uptime: 15.1), "After 2.6s veil ease window completes, parked gate must throttle back to idle")
    }

    func testSlowBleWithNosAndGearDoesNotStarvePowerOrLowFreqBattery() throws {
        // Reproduces Issue #136: ~6 Hz lock-screen / HarmonyOS BLE link with BOTH factory NOS (0x5E)
        // and real gear (0x09, e.g. OUT & PROUD theme) active must still poll live motor power (0xBD)
        // and low-frequency battery/voltage (0xB5/0x33) without starving either to `--`.
        let transport = MockBLETransport()
        let vehicle = try MockNinebotV2VehicleResponder(sn: Self.vecSN, bleKeyHex: Self.vecBLEKeyHex16)
        vehicle.setRegister(board: 0x01, register: 0x26, uint16LE: 320) // 32.0 km/h
        vehicle.setRegister(board: 0x01, register: 0xBD, int16LE: 1150) // 1150 W
        vehicle.setRegister(board: 0x01, register: 0xB5, uint16LE: 27)  // 27 %
        vehicle.setRegister(board: 0x01, register: 0x33, uint16LE: 7400) // 74.00 V
        vehicle.setRegister(board: 0x01, register: 0x5E, uint16LE: 100) // Factory NOS 100% present ([100, 0])
        vehicle.setRegister(board: 0x01, register: 0x09, uint16LE: 2)   // Gear D
        vehicle.attach(to: transport)

        let timing = NinebotBLETelemetryClient.TimingConfig(
            authTimeoutSec: 1.0, requestTimeoutSec: 0.4, pollIntervalSec: 0.16,
            registerCooldownSec: 10.0, maxConsecutiveTimeouts: 4, maxConsecutiveMACErrors: 2,
            reconnectBaseDelaySec: 0.06, reconnectMaxDelaySec: 0.12
        )
        let client = NinebotBLETelemetryClient(transport: transport, timing: timing)
        client.setNitroPollingEnabled(true)
        client.setGearPollingMode(.standard)
        client.connect(credentials: NinebotBLECredentials(sn: Self.vecSN, bleKeyHex: Self.vecBLEKeyHex16), profile: .defaultTwoWheeler)

        let deadline = Date().addingTimeInterval(4.5)
        while Date() < deadline {
            if client.readStats.ok >= 18 && client.telemetry.powerWatts != nil && client.telemetry.batteryPercent != nil {
                break
            }
            Thread.sleep(forTimeInterval: 0.03)
        }
        let snap = client.telemetry
        client.disconnect()
        client.syncBarrier()

        let reqs = vehicle.auditedRequests.filter { !$0.isHandshake }
        let speedPolls = reqs.filter { $0.board == 0x01 && $0.register == 0x26 }.count
        let powerPolls = reqs.filter { $0.board == 0x01 && $0.register == 0xBD }.count
        let batteryPolls = reqs.filter { $0.board == 0x01 && $0.register == 0xB5 }.count
        let nosPolls = reqs.filter { $0.board == 0x01 && $0.register == 0x5E }.count
        let gearPolls = reqs.filter { $0.board == 0x01 && $0.register == 0x09 }.count

        XCTAssertGreaterThanOrEqual(speedPolls, 3)
        XCTAssertGreaterThanOrEqual(powerPolls, 2, "Slow BLE (~6 Hz) with NOS+GEAR active must not starve 0x01:0xBD power")
        XCTAssertGreaterThanOrEqual(batteryPolls, 1, "Slow BLE (~6 Hz) with NOS+GEAR active must not starve low-freq battery")
        XCTAssertGreaterThanOrEqual(nosPolls, 1)
        XCTAssertGreaterThanOrEqual(gearPolls, 1)
        XCTAssertEqual(snap.powerWatts ?? 0, 1150.0, accuracy: 0.5)
        XCTAssertEqual(snap.batteryPercent, 27)

        // Slow-changing low-frequency registers remain fresh across 30s slow-link laps and expire at 46s
        var tel = VehicleBLETelemetry()
        XCTAssertTrue(tel.applyDecodedPayload(Data([27, 0]), for: .battery, uptime: 100.0))
        XCTAssertTrue(tel.applyDecodedPayload(Data([0xE8, 0x1C]), for: .voltage, voltageScale: 0.01, uptime: 100.0))
        XCTAssertEqual(tel.freshReadings(at: 130.0).batteryPercent, 27)
        XCTAssertNotNil(tel.freshReadings(at: 130.0).packVoltageVolts)
        XCTAssertNil(tel.freshReadings(at: 146.0).batteryPercent)
        XCTAssertNil(tel.freshReadings(at: 146.0).packVoltageVolts)
    }
}

private final class StubGearDashCanvas: DashCanvas {
    var screen: DashScreenProfile = .fiveInch
    var recordedGearLabels: [String] = []
    var recordedTexts: [String] = []
    var recordedArcs: [(cx: Double, cy: Double, radius: Double, color: DashColor)] = []
    func save() {}
    func restore() {}
    func translate(dx: Double, dy: Double) {}
    func scale(sx: Double, sy: Double) {}
    func clipRect(rect: DashRect) {}
    func clipPath(path: DashPath, evenOdd: Bool) {}
    func clipStrokedPath(path: DashPath, lineWidth: Double, cap: DashLineCap, join: DashLineJoin) {}
    func clipOutKeepouts() {}
    func clipOutNinebotKeepouts() {}
    func setShadow(blur: Double, color: DashColor) {}
    func clearShadow() {}
    func fillRect(rect: DashRect, color: DashColor) {}
    func fillPath(path: DashPath, color: DashColor) {}
    func strokePath(path: DashPath, color: DashColor, lineWidth: Double, cap: DashLineCap, join: DashLineJoin, dash: [Double]?) {}
    func fillCircle(cx: Double, cy: Double, radius: Double, color: DashColor) {}
    func drawLine(x1: Double, y1: Double, x2: Double, y2: Double, color: DashColor, width: Double, cap: DashLineCap) {}
    func drawArc(cx: Double, cy: Double, radius: Double, startDeg: Double, endDeg: Double, color: DashColor, lineWidth: Double, cap: DashLineCap) {
        recordedArcs.append((cx: cx, cy: cy, radius: radius, color: color))
    }
    func drawPill(rect: DashRect, fill: DashColor, stroke: DashColor, radius: Double) {}
    func drawSolidCard(rect: DashRect, fill: DashColor, stroke: DashColor, radius: Double) {}
    func drawGlassCard(rect: DashRect) {}
    func fillLinearGradient(rect: DashRect, x1: Double, y1: Double, x2: Double, y2: Double, colors: [DashColor], locations: [Double]?) {}
    func drawRadialGlow(cx: Double, cy: Double, radius: Double, innerColor: DashColor, outerColor: DashColor) {}
    func drawRadialGradient(cx: Double, cy: Double, radius: Double, colors: [DashColor], locations: [Double]) {}
    func drawText(text: String, x: Double, y: Double, size: Double, weight: DashFontWeight, color: DashColor, align: DashTextAlign, monoDigits: Bool, glowColor: DashColor?, skew: Double, kern: Double, strokeColor: DashColor?, strokeWidthPercent: Double) {
        recordedTexts.append(text)
        if skew == 0.14 && glowColor != nil { recordedGearLabels.append(text) }
    }
    func drawGradientText(text: String, x: Double, y: Double, size: Double, colors: [DashColor], glowColor: DashColor, skew: Double, align: DashTextAlign, kern: Double, horizontal: Bool) {}
    func drawImage(name: String, cx: Double, cy: Double, width: Double, height: Double, anchorX: Double, anchorY: Double, rotationDeg: Double, scaleX: Double, scaleY: Double, alpha: Double, additive: Bool) {}
}
#endif
