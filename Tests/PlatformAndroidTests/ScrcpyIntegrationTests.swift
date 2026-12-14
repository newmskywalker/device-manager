import CoreVideo
import DeviceManagerCore
import Foundation
@testable import PlatformAndroid
import Synchronization
import Testing

/// Runs scrcpy against a live device or emulator: `DEVICE_MANAGER_SCRCPY_SERIAL=emulator-5560 swift test --filter
/// ScrcpyIntegration`. It opens Settings, presses Home and turns the screen, so use a throwaway device; rotation is put back.
@Suite(.serialized, .enabled(if: ProcessInfo.processInfo.environment["DEVICE_MANAGER_SCRCPY_SERIAL"] != nil))
struct ScrcpyIntegrationTests {
    static let serial = ProcessInfo.processInfo.environment["DEVICE_MANAGER_SCRCPY_SERIAL"] ?? ""

    func connect() async throws -> (ADBClient, ScrcpyConnection) {
        let sdk = try #require(AndroidSDK.locate())
        let adb = ADBClient(adbPath: sdk.adb)
        let server = try #require(ScrcpyServer.locate(), "Resources/scrcpy-server is missing")
        return (adb, try await ScrcpyConnection.start(adb: adb, serial: Self.serial, server: server))
    }

    /// Collects frames in the background and counts them.
    final class Counter: @unchecked Sendable {
        let frames = Atomic<Int>(0)
        let last = Mutex<(Int, Int)>((0, 0))
        var task: Task<Void, Never>?
        init(_ connection: ScrcpyConnection) {
            task = Task { [self] in
                do {
                    for try await frame in connection.frames() {
                        frames.add(1, ordering: .relaxed)
                        if case .pixelBuffer(let buffer) = frame.content {
                            last.withLock { $0 = (CVPixelBufferGetWidth(buffer), CVPixelBufferGetHeight(buffer)) }
                        }
                    }
                } catch {}
            }
        }
    }

    func waitFor(_ seconds: Double, _ condition: () async throws -> Bool) async throws -> Bool {
        let deadline = Date.now.addingTimeInterval(seconds)
        while Date.now < deadline {
            if try await condition() { return true }
            try await Task.sleep(for: .milliseconds(200))
        }
        return false
    }

    @Test func streamsFramesWhileTheScreenMoves() async throws {
        let (_, connection) = try await connect()
        defer { connection.close() }
        let counter = Counter(connection)
        #expect(try await waitFor(5) { connection.videoSize != nil })
        let (width, height) = try #require(connection.videoSize)
        #expect(width > 0 && height > 0)

        // Swipe between home screen pages for two seconds with the control socket, which keeps the encoder busy.
        let start = counter.frames.load(ordering: .relaxed)
        let began = Date.now
        while Date.now.timeIntervalSince(began) < 2 {
            for (from, to) in [(0.8, 0.2), (0.2, 0.8)] {
                try await connection.sendTouches([TouchContact(id: 0, x: from, y: 0.5)], action: .down)
                for step in 1...10 {
                    let x = from + (to - from) * Double(step) / 10
                    try await Task.sleep(for: .milliseconds(16))
                    try await connection.sendTouches([TouchContact(id: 0, x: x, y: 0.5)], action: .move)
                }
                try await connection.sendTouches([TouchContact(id: 0, x: to, y: 0.5)], action: .up)
                try await Task.sleep(for: .milliseconds(150))
            }
        }
        let count = counter.frames.load(ordering: .relaxed) - start
        let fps = Double(count) / Date.now.timeIntervalSince(began)
        print("scrcpy: \(count) frames in 2 s while swiping, \(Int(fps)) fps at \(width)x\(height)")
        #expect(fps > 15)
        counter.task?.cancel()
    }

    /// The input dispatcher's last few events, which show injected touches with their coordinates.
    func recentInput(_ adb: ADBClient) async throws -> String {
        try await adb.run(Self.serial, "dumpsys input | grep -A12 RecentQueue")
    }

    @Test func touchesKeysAndTextReachTheDevice() async throws {
        let (adb, connection) = try await connect()
        defer { connection.close() }
        let counter = Counter(connection)
        defer { counter.task?.cancel() }
        #expect(try await waitFor(5) { connection.videoSize != nil })
        let (width, height) = try #require(connection.videoSize)

        try await connection.pressKey(3) // Home
        #expect(try await waitFor(5) { try await recentInput(adb).contains("keyCode=HOME(3)") })

        // One finger at the middle of the screen, in the video's pixels.
        try await connection.sendTouches([TouchContact(id: 0, x: 0.5, y: 0.25)], action: .down)
        try await connection.sendTouches([TouchContact(id: 0, x: 0.5, y: 0.25)], action: .up)
        func point(_ x: Double, _ y: Double) -> String {
            String(format: "(%.1f, %.1f)", (x * Double(width)).rounded(), (y * Double(height)).rounded())
        }
        #expect(try await waitFor(3) {
            let log = try await recentInput(adb)
            return log.contains("source=TOUCHSCREEN, displayId=0, action=DOWN")
                && log.contains("pointers=[0: \(point(0.5, 0.25))]")
        })

        // Two fingers: the second goes down as a pointer of the same gesture.
        let fingers = [TouchContact(id: 10, x: 0.3, y: 0.3), TouchContact(id: 11, x: 0.7, y: 0.3)]
        try await connection.sendTouches(fingers, action: .down)
        try await connection.sendTouches(fingers.map { TouchContact(id: $0.id, x: $0.x, y: 0.35) }, action: .move)
        try await connection.sendTouches(fingers.map { TouchContact(id: $0.id, x: $0.x, y: 0.35) }, action: .up)
        #expect(try await waitFor(3) {
            let log = try await recentInput(adb)
            return log.contains("action=POINTER_DOWN(1)")
                && log.contains("pointers=[0: \(point(0.3, 0.3)), 1: \(point(0.7, 0.3))]")
        })
        print("scrcpy: one- and two-finger touches arrived at the video's coordinates")

        // ASCII text arrives as key presses.
        try await connection.sendText("dm")
        #expect(try await waitFor(3) {
            let log = try await recentInput(adb)
            return log.contains("keyCode=D(32)") && log.contains("keyCode=M(41)")
        })
        try await connection.pressKey(3)
    }

    @Test func rotationStartsANewSessionAtTheNewSize() async throws {
        let (adb, connection) = try await connect()
        defer { connection.close() }
        let counter = Counter(connection)
        defer { counter.task?.cancel() }
        #expect(try await waitFor(5) { connection.videoSize != nil })
        let (width, height) = try #require(connection.videoSize)

        let accelerometer = try await adb.run(Self.serial, "settings get system accelerometer_rotation")
        let rotation = try await adb.run(Self.serial, "settings get system user_rotation")
        defer {
            Task {
                try? await adb.run(Self.serial, "settings put system user_rotation \(rotation.trimmingCharacters(in: .whitespacesAndNewlines))")
                try? await adb.run(Self.serial, "settings put system accelerometer_rotation \(accelerometer.trimmingCharacters(in: .whitespacesAndNewlines))")
            }
        }
        // The home screen stays upright; Settings turns.
        try await adb.run(Self.serial, "am start -W -a android.settings.SETTINGS")
        try await adb.run(Self.serial, "settings put system accelerometer_rotation 0")
        try await adb.run(Self.serial, "settings put system user_rotation 1")
        #expect(try await waitFor(8) {
            connection.videoSize.map { $0 == (height, width) } ?? false && counter.last.withLock { $0 } == (height, width)
        })
        print("scrcpy: \(width)x\(height) turned to \(counter.last.withLock { $0 })")
        try await adb.run(Self.serial, "settings put system user_rotation 0")
        #expect(try await waitFor(8) { counter.last.withLock { $0 } == (width, height) })
        try await connection.pressKey(3)
    }
}
