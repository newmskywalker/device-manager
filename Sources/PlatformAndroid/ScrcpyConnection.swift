import CoreVideo
import DeviceManagerCore
import Foundation
import os
import Synchronization

let scrcpyLog = Logger(subsystem: "app.devicemanager.DeviceManager", category: "scrcpy")

/// Finds the bundled scrcpy server (see `ScrcpyProtocol.version`).
enum ScrcpyServer {
    static let fileName = "scrcpy-server"

    static func locate() -> URL? {
        let fm = FileManager.default
        if let path = ProcessInfo.processInfo.environment["DEVICE_MANAGER_SCRCPY_SERVER"], fm.fileExists(atPath: path) {
            return URL(fileURLWithPath: path)
        }
        // Inside Device Manager.app.
        if let url = Bundle.main.url(forResource: fileName, withExtension: nil) { return url }
        // Next to dmctl, as in the release zip; or, for builds and tests in the source tree, the repository's
        // Resources folder above the executable or the working directory.
        // The real path: when dmctl runs from the PATH, arguments[0] is just "dmctl", and it may be a symlink
        // (Scripts/install-dmctl.sh links it into a bin folder).
        let executable = (Bundle.main.executableURL ?? URL(fileURLWithPath: CommandLine.arguments[0]))
            .resolvingSymlinksInPath()
        if fm.fileExists(atPath: executable.deletingLastPathComponent().appendingPathComponent(fileName).path) {
            return executable.deletingLastPathComponent().appendingPathComponent(fileName)
        }
        for start in [executable.deletingLastPathComponent(), URL(fileURLWithPath: fm.currentDirectoryPath)] {
            var folder = start
            while folder.pathComponents.count > 1 {
                let candidate = folder.appendingPathComponent("Resources").appendingPathComponent(fileName)
                if fm.fileExists(atPath: candidate.path) { return candidate }
                folder.deleteLastPathComponent()
            }
        }
        return nil
    }
}

/// A scrcpy server running on one device: a video socket streaming H.264 and a control socket for input. Both are
/// adb streams straight to the server's abstract socket, so no port forwarding is set up.
final class ScrcpyConnection: @unchecked Sendable {
    let deviceName: String
    private let shell: ADBSocket
    private let video: ADBSocket
    private let control: ADBSocket
    private let size = Mutex<(width: Int, height: Int)?>(nil)
    private let closed = Atomic<Bool>(false)

    private init(deviceName: String, shell: ADBSocket, video: ADBSocket, control: ADBSocket) {
        self.deviceName = deviceName
        self.shell = shell
        self.video = video
        self.control = control
    }

    deinit { close() }

    /// Pushes the server, starts it and connects. `maxSize` caps the long side of the video (0 keeps the device's).
    static func start(adb: ADBClient, serial: String, server: URL, maxSize: Int = 0) async throws -> ScrcpyConnection {
        try await adb.push(serial, local: server, remote: ScrcpyProtocol.remotePath)
        let scid = UInt32.random(in: 1...0x7FFF_FFFF)
        let command = ScrcpyProtocol.serverCommand(scid: scid, maxSize: maxSize)
        let shell = try await adb.deviceService(serial, "shell,raw:\(command)")

        // The server's own output, kept to explain a failure.
        let output = Mutex("")
        Task.detached {
            while let chunk = try? await shell.readSome(), !chunk.isEmpty {
                let text = String(decoding: chunk, as: UTF8.self)
                output.withLock { $0 = String(($0 + text).suffix(2000)) }
            }
        }
        func failure(_ message: String) -> DeviceManagerError {
            let detail = output.withLock { $0 }.trimmingCharacters(in: .whitespacesAndNewlines)
            return DeviceManagerError(message, recovery: detail.isEmpty ? nil : detail)
        }

        // The server listens a moment after it starts. Each socket it accepts gets one dummy byte, sent only to the
        // first, which proves something accepted the connection.
        let socket = "localabstract:\(ScrcpyProtocol.socketName(scid: scid))"
        var video: ADBSocket?
        let deadline = ContinuousClock.now + .seconds(8)
        while video == nil {
            if let candidate = try? await adb.deviceService(serial, socket) {
                if let byte = try? await candidate.read(exactly: 1), byte.count == 1 {
                    video = candidate
                    break
                }
                candidate.close()
            }
            guard ContinuousClock.now < deadline else {
                shell.close()
                throw failure("The screen stream didn't start on the device.")
            }
            try await Task.sleep(for: .milliseconds(100))
        }
        guard let video else { throw failure("The screen stream didn't start on the device.") }
        let control: ADBSocket
        do {
            control = try await adb.deviceService(serial, socket)
        } catch {
            video.close()
            shell.close()
            throw failure("The device's input channel didn't open.")
        }

        // Once both sockets are open: the device name, then the codec.
        guard let meta = try await video.read(exactly: ScrcpyProtocol.deviceNameLength),
              let codec = try await video.read(exactly: 4) else {
            video.close(); control.close(); shell.close()
            throw failure("The screen stream closed while starting.")
        }
        let name = String(decoding: meta.prefix { $0 != 0 }, as: UTF8.self)
        let codecID = codec.reduce(UInt32(0)) { $0 << 8 | UInt32($1) }
        guard codecID == ScrcpyProtocol.h264CodecID else {
            video.close(); control.close(); shell.close()
            throw failure("The device sent video in an unexpected format.")
        }
        return ScrcpyConnection(deviceName: name, shell: shell, video: video, control: control)
    }

    /// The size of the video right now, which touch coordinates are given in.
    var videoSize: (width: Int, height: Int)? { size.withLock { $0 } }

    /// Decoded frames, upright (the video turns with the device). Ends when the server stops.
    func frames() -> AsyncThrowingStream<DisplayFrame, Error> {
        AsyncThrowingStream(bufferingPolicy: .bufferingNewest(1)) { continuation in
            let task = Task.detached { [self] in
                let decoder = H264Decoder()
                var sequence: UInt64 = 0
                var askedForKeyFrame = false
                do {
                    reading: while !Task.isCancelled {
                        guard let headerData = try await video.read(exactly: 12),
                              let header = ScrcpyProtocol.parseHeader(headerData) else { break }
                        switch header {
                        case let .session(width, height):
                            size.withLock { $0 = (width, height) }
                        case let .media(count, config, _, _):
                            guard let payload = try await video.read(exactly: count) else { break reading }
                            if config {
                                try decoder.configure(payload)
                                continue
                            }
                            if let picture = try decoder.decode(payload) {
                                sequence += 1
                                continuation.yield(DisplayFrame(pixelBuffer: picture, sequence: sequence))
                            }
                            if decoder.needsKeyFrame, !askedForKeyFrame {
                                askedForKeyFrame = true
                                try? await control.send(ScrcpyProtocol.resetVideo())
                            } else if !decoder.needsKeyFrame {
                                askedForKeyFrame = false
                            }
                        }
                    }
                    continuation.finish()
                } catch {
                    continuation.finish(throwing: closed.load(ordering: .relaxed) ? CancellationError() : error)
                }
            }
            continuation.onTermination = { [weak self] _ in
                task.cancel()
                self?.close()
            }
        }
    }

    // MARK: Input

    func send(_ message: Data) async throws {
        guard !closed.load(ordering: .relaxed) else { throw DeviceManagerError("The device's input channel is closed.") }
        try await control.send(message)
    }

    /// Touches given as fractions of the picture; each contact's `id` is its finger.
    func sendTouches(_ contacts: [TouchContact], action: ScrcpyProtocol.Action) async throws {
        guard let (width, height) = videoSize else { return }
        for contact in contacts {
            let x = Int((contact.x * Double(width)).rounded()), y = Int((contact.y * Double(height)).rounded())
            try await send(ScrcpyProtocol.touch(action, pointer: Int64(contact.id), x: min(max(x, 0), width - 1),
                                                y: min(max(y, 0), height - 1), width: width, height: height))
        }
    }

    func sendScroll(dx: Double, dy: Double, x: Double, y: Double) async throws {
        guard let (width, height) = videoSize else { return }
        try await send(ScrcpyProtocol.scroll(x: Int(x * Double(width)), y: Int(y * Double(height)),
                                             width: width, height: height, dx: -dx, dy: dy))
    }

    func pressKey(_ keyCode: Int) async throws {
        try await send(ScrcpyProtocol.key(.down, keyCode: keyCode))
        try await send(ScrcpyProtocol.key(.up, keyCode: keyCode))
    }

    func sendText(_ text: String) async throws {
        for message in ScrcpyProtocol.text(text) { try await send(message) }
    }

    func close() {
        guard !closed.exchange(true, ordering: .relaxed) else { return }
        video.close()
        control.close()
        shell.close()
    }
}
