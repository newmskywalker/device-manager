import CoreGraphics
import EmulatorProtos
import Foundation
import GRPCCore
import GRPCNIOTransportHTTP2
import DeviceManagerCore
import SwiftProtobuf
import Synchronization

typealias EmuController = Android_Emulation_Control_EmulatorController.Client<HTTP2ClientTransport.Posix>
typealias EmuSnapshots = Android_Emulation_Control_SnapshotService.Client<HTTP2ClientTransport.Posix>

/// A gRPC connection to one running emulator.
final class EmulatorConnection: Sendable {
    let emulator: RunningEmulator
    private let client: GRPCClient<HTTP2ClientTransport.Posix>
    let controller: EmuController
    let snapshots: EmuSnapshots
    private let runTask: Task<Void, Never>

    init(emulator: RunningEmulator) throws {
        self.emulator = emulator
        let transport = try HTTP2ClientTransport.Posix(
            target: .ipv4(address: "127.0.0.1", port: emulator.grpcPort),
            transportSecurity: .plaintext)
        let client = GRPCClient(transport: transport)
        self.client = client
        controller = EmuController(wrapping: client)
        snapshots = EmuSnapshots(wrapping: client)
        runTask = Task.detached { try? await client.runConnections() }
    }

    deinit {
        client.beginGracefulShutdown()
        runTask.cancel()
    }

    func close() { client.beginGracefulShutdown() }

    var metadata: Metadata {
        var metadata: Metadata = [:]
        if let token = emulator.grpcToken { metadata.addString("Bearer \(token)", forKey: "authorization") }
        return metadata
    }

    var options: CallOptions {
        var options = CallOptions.defaults
        options.maxResponseMessageBytes = 128 * 1024 * 1024
        options.maxRequestMessageBytes = 16 * 1024 * 1024
        return options
    }

    // MARK: Screen

    /// Streams RGBA frames, scaled by the emulator to at most `maxWidth`.
    func frames(maxWidth: UInt32, onRotation: @escaping @Sendable (Int) -> Void = { _ in })
        -> AsyncThrowingStream<DisplayFrame, Error> {
        AsyncThrowingStream(bufferingPolicy: .bufferingNewest(2)) { continuation in
            let task = Task {
                do {
                    var format = Android_Emulation_Control_ImageFormat()
                    format.format = .rgba8888
                    format.width = maxWidth
                    try await controller.streamScreenshot(format, metadata: metadata, options: options) { response in
                        for try await image in response.messages {
                            onRotation(image.format.rotation.rotation.rawValue)
                            if let frame = Self.makeFrame(image) { continuation.yield(frame) }
                        }
                    }
                    continuation.finish()
                } catch {
                    continuation.finish(throwing: error)
                }
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }

    static func makeFrame(_ image: Android_Emulation_Control_Image) -> DisplayFrame? {
        let width = Int(image.format.width)
        let height = Int(image.format.height)
        let data = image.image
        guard width > 0, height > 0, data.count >= width * height * 4,
              let provider = CGDataProvider(data: data as CFData),
              let cgImage = CGImage(
                width: width, height: height, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: width * 4,
                space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.noneSkipLast.rawValue),
                provider: provider, decode: nil, shouldInterpolate: true, intent: .defaultIntent)
        else { return nil }
        var frame = DisplayFrame(image: cgImage, sequence: UInt64(image.seq))
        frame.quarterTurns = image.format.rotation.rotation.rawValue
        return frame
    }

    func screenshotPNG() async throws -> Data {
        var format = Android_Emulation_Control_ImageFormat()
        format.format = .png
        return try await controller.getScreenshot(format, metadata: metadata, options: options).image
    }

    // MARK: Input

    func sendTouches(_ points: [(id: Int32, x: Int32, y: Int32, down: Bool)]) async throws {
        var event = Android_Emulation_Control_TouchEvent()
        event.touches = points.map { point in
            var touch = Android_Emulation_Control_Touch()
            touch.identifier = point.id
            touch.x = point.x
            touch.y = point.y
            touch.pressure = point.down ? 1024 : 0
            touch.touchMajor = point.down ? 8 : 0
            return touch
        }
        _ = try await controller.sendTouch(event, metadata: metadata, options: options)
    }

    func sendMouseWheel(dx: Int32, dy: Int32) async throws {
        var event = Android_Emulation_Control_InputEvent()
        var wheel = Android_Emulation_Control_WheelEvent()
        wheel.dx = dx
        wheel.dy = dy
        event.wheelEvent = wheel
        let events = [event]
        _ = try await controller.streamInputEvent(metadata: metadata, options: options) { writer in
            try await writer.write(contentsOf: events)
        }
    }

    func sendMouseMove(x: Int32, y: Int32) async throws {
        var mouse = Android_Emulation_Control_MouseEvent()
        mouse.x = x
        mouse.y = y
        mouse.buttons = 0
        _ = try await controller.sendMouse(mouse, metadata: metadata, options: options)
    }

    /// `key` uses W3C names ("GoHome", "GoBack", "AppSwitch", "Power", "AudioVolumeUp"…).
    func pressKey(_ key: String) async throws {
        var event = Android_Emulation_Control_KeyboardEvent()
        event.eventType = .keypress
        event.key = key
        _ = try await controller.sendKey(event, metadata: metadata, options: options)
    }

    func sendMacKey(code: Int32, down: Bool) async throws {
        var event = Android_Emulation_Control_KeyboardEvent()
        event.codeType = .mac
        event.eventType = down ? .keydown : .keyup
        event.keyCode = code
        _ = try await controller.sendKey(event, metadata: metadata, options: options)
    }

    func sendText(_ text: String) async throws {
        var event = Android_Emulation_Control_KeyboardEvent()
        event.text = text
        _ = try await controller.sendKey(event, metadata: metadata, options: options)
    }

    // MARK: Sensors & state

    func battery() async throws -> Android_Emulation_Control_BatteryState {
        try await controller.getBattery(Google_Protobuf_Empty(), metadata: metadata, options: options)
    }

    func setBattery(level: Int, charging: Bool) async throws {
        var state = Android_Emulation_Control_BatteryState()
        state.hasBattery_p = true
        state.isPresent = true
        state.chargeLevel = Int32(level)
        state.charger = charging ? .ac : .none
        state.status = charging ? (level >= 100 ? .full : .charging) : .discharging
        state.health = .good
        _ = try await controller.setBattery(state, metadata: metadata, options: options)
    }

    func setGps(_ coordinate: Coordinate) async throws {
        var gps = Android_Emulation_Control_GpsState()
        gps.latitude = coordinate.latitude
        gps.longitude = coordinate.longitude
        gps.altitude = coordinate.altitude ?? 0
        gps.satellites = 12
        gps.passiveUpdate = false
        _ = try await controller.setGps(gps, metadata: metadata, options: options)
    }

    func gps() async throws -> Android_Emulation_Control_GpsState {
        try await controller.getGps(Google_Protobuf_Empty(), metadata: metadata, options: options)
    }

    func fingerprint(touchId: Int32) async throws {
        var finger = Android_Emulation_Control_Fingerprint()
        finger.isTouching = true
        finger.touchID = touchId
        _ = try await controller.sendFingerprint(finger, metadata: metadata, options: options)
        try await Task.sleep(for: .milliseconds(250))
        finger.isTouching = false
        _ = try await controller.sendFingerprint(finger, metadata: metadata, options: options)
    }

    /// Device rotation in degrees around z (0 portrait, 90 landscape left, 180, -90 landscape right).
    func rotationZ() async throws -> Double {
        var request = Android_Emulation_Control_PhysicalModelValue()
        request.target = .rotation
        let value = try await controller.getPhysicalModel(request, metadata: metadata, options: options)
        return Double(value.value.data.count > 2 ? value.value.data[2] : 0)
    }

    func setRotation(x: Float = 0, y: Float = 0, z: Float) async throws {
        var request = Android_Emulation_Control_PhysicalModelValue()
        request.target = .rotation
        request.interpolation = .step
        var parameters = Android_Emulation_Control_ParameterValue()
        parameters.data = [x, y, z]
        request.value = parameters
        _ = try await controller.setPhysicalModel(request, metadata: metadata, options: options)
    }

    func shake() async throws {
        // Jolt the device's position back and forth; the accelerometer reports the motion.
        for offset: Float in [0.05, -0.05, 0.05, -0.05, 0] {
            var request = Android_Emulation_Control_PhysicalModelValue()
            request.target = .position
            request.interpolation = .smooth
            var parameters = Android_Emulation_Control_ParameterValue()
            parameters.data = [offset, 0, 0]
            request.value = parameters
            _ = try await controller.setPhysicalModel(request, metadata: metadata, options: options)
            try await Task.sleep(for: .milliseconds(80))
        }
    }

    func clipboard() async throws -> String {
        try await controller.getClipboard(Google_Protobuf_Empty(), metadata: metadata, options: options).text
    }

    func setClipboard(_ text: String) async throws {
        var clip = Android_Emulation_Control_ClipData()
        clip.text = text
        _ = try await controller.setClipboard(clip, metadata: metadata, options: options)
    }

    func setVmState(_ state: Android_Emulation_Control_VmRunState.RunState) async throws {
        var request = Android_Emulation_Control_VmRunState()
        request.state = state
        _ = try await controller.setVmState(request, metadata: metadata, options: options)
    }

    func status() async throws -> Android_Emulation_Control_EmulatorStatus {
        try await controller.getStatus(Google_Protobuf_Empty(), metadata: metadata, options: options)
    }

    // MARK: Snapshots

    func listSnapshots() async throws -> [Android_Emulation_Control_SnapshotDetails] {
        var filter = Android_Emulation_Control_SnapshotFilter()
        filter.statusFilter = .all
        return try await snapshots.listSnapshots(filter, metadata: metadata, options: options).snapshots
    }

    func snapshotRequest(_ id: String) -> Android_Emulation_Control_SnapshotPackage {
        var package = Android_Emulation_Control_SnapshotPackage()
        package.snapshotID = id
        return package
    }

    func checked(_ reply: Android_Emulation_Control_SnapshotPackage) throws {
        if !reply.success { throw DeviceManagerError(reply.err.isEmpty ? "The snapshot operation failed." : String(decoding: reply.err, as: UTF8.self)) }
    }

    func saveSnapshot(_ id: String) async throws {
        try checked(try await snapshots.saveSnapshot(snapshotRequest(id), metadata: metadata, options: options))
    }

    func loadSnapshot(_ id: String) async throws {
        try checked(try await snapshots.loadSnapshot(snapshotRequest(id), metadata: metadata, options: options))
    }

    func deleteSnapshot(_ id: String) async throws {
        try checked(try await snapshots.deleteSnapshot(snapshotRequest(id), metadata: metadata, options: options))
    }
}
