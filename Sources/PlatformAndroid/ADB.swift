import Foundation
import DeviceManagerCore
import Network
import Synchronization

/// A device as reported by the adb server (`host:track-devices-l`).
public struct ADBDevice: Hashable, Sendable {
    public var serial: String
    /// "device", "offline", "unauthorized", "recovery", "bootloader", "sideload", "authorizing", "connecting"…
    public var state: String
    public var properties: [String: String]

    public var isEmulator: Bool { serial.hasPrefix("emulator-") }
    public var isNetwork: Bool { serial.contains(":") || serial.contains("._adb-tls-connect._tcp") }
    public var model: String { properties["model"]?.replacingOccurrences(of: "_", with: " ") ?? "" }

    /// Parses one line of `devices -l` output.
    public static func parse(line: String) -> ADBDevice? {
        let fields = line.split(whereSeparator: { $0 == " " || $0 == "\t" }).map(String.init)
        guard fields.count >= 2 else { return nil }
        var properties: [String: String] = [:]
        for field in fields.dropFirst(2) {
            if let colon = field.firstIndex(of: ":") {
                properties[String(field[..<colon])] = String(field[field.index(after: colon)...])
            }
        }
        return ADBDevice(serial: fields[0], state: fields[1], properties: properties)
    }

    public static func parse(list: String) -> [ADBDevice] {
        list.split(whereSeparator: \.isNewline).compactMap { parse(line: String($0)) }
    }
}

public struct ShellResult: Sendable {
    public var stdout: String
    public var stderr: String
    public var exitCode: Int
}

/// A minimal client for the adb host protocol (the adb server on localhost:5037).
///
/// Speaking the protocol directly avoids spawning a process for every command and gives us streams.
public struct ADBClient: Sendable {
    public var host = "127.0.0.1"
    public var port: UInt16 = 5037
    /// Path to the `adb` binary, used to start the server and for commands that are simpler via the CLI.
    public var adbPath: URL

    public init(adbPath: URL) {
        self.adbPath = adbPath
    }

    // MARK: Server

    public func startServer() async throws {
        let result = try await Subprocess.run(adbPath, ["start-server"])
        if !result.succeeded { throw DeviceManagerError("Couldn't start the adb server.", recovery: result.errorOutput) }
    }

    func connect() async throws -> ADBSocket {
        let socket = ADBSocket(host: host, port: port)
        do {
            try await socket.open()
        } catch {
            try await startServer()
            try await socket.open()
        }
        return socket
    }

    /// Opens a socket, sends a host request and checks the reply.
    func hostRequest(_ request: String) async throws -> ADBSocket {
        let socket = try await connect()
        do {
            try await socket.request(request)
            return socket
        } catch {
            socket.close()
            throw error
        }
    }

    /// Opens a socket connected to a service on one device.
    func deviceService(_ serial: String, _ service: String) async throws -> ADBSocket {
        let socket = try await hostRequest("host:transport:\(serial)")
        do {
            try await socket.request(service)
            return socket
        } catch {
            socket.close()
            throw error
        }
    }

    // MARK: Host services

    public func devices() async throws -> [ADBDevice] {
        let socket = try await hostRequest("host:devices-l")
        defer { socket.close() }
        let payload = try await socket.readLengthPrefixed()
        return ADBDevice.parse(list: payload)
    }

    /// Emits the full device list whenever it changes. Reconnects if the server restarts.
    public func trackDevices() -> AsyncStream<[ADBDevice]> {
        AsyncStream { continuation in
            let task = Task {
                while !Task.isCancelled {
                    do {
                        let socket = try await hostRequest("host:track-devices-l")
                        defer { socket.close() }
                        while !Task.isCancelled {
                            let payload = try await socket.readLengthPrefixed()
                            continuation.yield(ADBDevice.parse(list: payload))
                        }
                    } catch {
                        continuation.yield([])
                        try? await Task.sleep(for: .seconds(2))
                    }
                }
                continuation.finish()
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }

    // MARK: Device services

    /// Runs a shell command with the v2 protocol (separate stdout/stderr and an exit code).
    public func shell(_ serial: String, _ command: String) async throws -> ShellResult {
        let socket = try await deviceService(serial, "shell,v2,raw:\(command)")
        defer { socket.close() }
        var stdout = Data()
        var stderr = Data()
        var exitCode = 0
        while true {
            guard let header = try await socket.read(exactly: 5) else { break }
            let id = header[header.startIndex]
            let length = Int(header.loadLittleEndianUInt32(at: 1))
            let body = length > 0 ? (try await socket.read(exactly: length) ?? Data()) : Data()
            switch id {
            case 1: stdout.append(body)
            case 2: stderr.append(body)
            case 3:
                exitCode = Int(body.first ?? 0)
                return ShellResult(stdout: String(decoding: stdout, as: UTF8.self),
                                   stderr: String(decoding: stderr, as: UTF8.self), exitCode: exitCode)
            default: break
            }
        }
        return ShellResult(stdout: String(decoding: stdout, as: UTF8.self),
                           stderr: String(decoding: stderr, as: UTF8.self), exitCode: exitCode)
    }

    /// Runs a shell command and returns stdout, throwing if it fails.
    @discardableResult
    public func run(_ serial: String, _ command: String) async throws -> String {
        let result = try await shell(serial, command)
        if result.exitCode != 0 {
            let message = [result.stderr, result.stdout].first { !$0.isEmpty } ?? "exit status \(result.exitCode)"
            throw DeviceManagerError("`\(command)` failed.", recovery: message.trimmingCharacters(in: .whitespacesAndNewlines))
        }
        return result.stdout
    }

    /// Binary-safe command output (`exec:`), e.g. `screencap -p` or `tar`.
    public func exec(_ serial: String, _ command: String) async throws -> Data {
        let socket = try await deviceService(serial, "exec:\(command)")
        defer { socket.close() }
        return try await socket.readToEnd()
    }

    /// Streams the output of a long-running command line by line (e.g. logcat).
    public func lines(_ serial: String, _ command: String) -> AsyncThrowingStream<String, Error> {
        AsyncThrowingStream { continuation in
            let task = Task {
                do {
                    let socket = try await deviceService(serial, "shell,raw:\(command)")
                    defer { socket.close() }
                    var buffer = Data()
                    while !Task.isCancelled, let chunk = try await socket.readSome() {
                        buffer.append(chunk)
                        while let newline = buffer.firstIndex(of: 0x0A) {
                            let line = buffer[buffer.startIndex..<newline]
                            buffer.removeSubrange(buffer.startIndex...newline)
                            continuation.yield(String(decoding: line, as: UTF8.self)
                                .trimmingCharacters(in: CharacterSet(charactersIn: "\r")))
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

    /// Pushes a local file with the sync protocol.
    public func push(_ serial: String, local: URL, remote: String, mode: Int = 0o644) async throws {
        let data = try Data(contentsOf: local)
        let socket = try await deviceService(serial, "sync:")
        defer { socket.close() }
        let spec = Data("\(remote),\(mode)".utf8)
        try await socket.send(syncHeader("SEND", UInt32(spec.count)) + spec)
        var offset = 0
        while offset < data.count {
            let chunk = data[offset..<min(offset + 64 * 1024, data.count)]
            try await socket.send(syncHeader("DATA", UInt32(chunk.count)) + chunk)
            offset += chunk.count
        }
        try await socket.send(syncHeader("DONE", UInt32(Date.now.timeIntervalSince1970)))
        guard let reply = try await socket.read(exactly: 8) else { throw DeviceManagerError("Push failed: connection closed.") }
        let id = String(decoding: reply.prefix(4), as: UTF8.self)
        if id != "OKAY" {
            let length = Int(reply.loadLittleEndianUInt32(at: 4))
            let message = try await socket.read(exactly: length).map { String(decoding: $0, as: UTF8.self) } ?? ""
            throw DeviceManagerError("Push failed.", recovery: message)
        }
    }

    /// Pulls a remote file with the sync protocol.
    public func pull(_ serial: String, remote: String) async throws -> Data {
        let socket = try await deviceService(serial, "sync:")
        defer { socket.close() }
        let path = Data(remote.utf8)
        try await socket.send(syncHeader("RECV", UInt32(path.count)) + path)
        var result = Data()
        while true {
            guard let header = try await socket.read(exactly: 8) else { break }
            let id = String(decoding: header.prefix(4), as: UTF8.self)
            let length = Int(header.loadLittleEndianUInt32(at: 4))
            switch id {
            case "DATA": result.append(try await socket.read(exactly: length) ?? Data())
            case "DONE": return result
            case "FAIL":
                let message = try await socket.read(exactly: length).map { String(decoding: $0, as: UTF8.self) } ?? ""
                throw DeviceManagerError("Couldn't read \(remote).", recovery: message)
            default: throw DeviceManagerError("Unexpected sync reply \(id).")
            }
        }
        return result
    }

    private func syncHeader(_ id: String, _ value: UInt32) -> Data {
        var data = Data(id.utf8)
        withUnsafeBytes(of: value.littleEndian) { data.append(contentsOf: $0) }
        return data
    }

    // MARK: CLI-backed commands

    /// Runs the adb CLI (used for install, pair/connect, emu console commands and bug reports).
    @discardableResult
    public func cli(_ arguments: [String]) async throws -> String {
        let result = try await Subprocess.run(adbPath, arguments)
        let output = result.output + result.errorOutput
        if !result.succeeded || output.contains("error:") || output.hasPrefix("Failed") {
            throw DeviceManagerError("adb \(arguments.first ?? "") failed.",
                              recovery: output.trimmingCharacters(in: .whitespacesAndNewlines))
        }
        return output
    }
}

// MARK: - Socket

/// An async wrapper around a TCP connection to the adb server.
final class ADBSocket: @unchecked Sendable {
    private let connection: NWConnection
    private let queue = DispatchQueue(label: "devicemanager.adb.socket")
    private let opened = Mutex(false)

    init(host: String, port: UInt16) {
        connection = NWConnection(host: NWEndpoint.Host(host), port: NWEndpoint.Port(rawValue: port)!, using: .tcp)
    }

    func open() async throws {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            let resumed = Mutex(false)
            connection.stateUpdateHandler = { [weak self] state in
                let resume: (Result<Void, Error>) -> Void = { result in
                    let first = resumed.withLock { done -> Bool in
                        defer { done = true }
                        return !done
                    }
                    if first { continuation.resume(with: result) }
                }
                switch state {
                case .ready:
                    self?.opened.withLock { $0 = true }
                    resume(.success(()))
                case .failed(let error): resume(.failure(error))
                case .waiting(let error):
                    self?.connection.cancel()
                    resume(.failure(error))
                case .cancelled: resume(.failure(DeviceManagerError("The adb server isn't running.")))
                default: break
                }
            }
            connection.start(queue: queue)
        }
    }

    func close() { connection.cancel() }

    func send(_ data: Data) async throws {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            connection.send(content: data, completion: .contentProcessed { error in
                if let error { continuation.resume(throwing: error) } else { continuation.resume() }
            })
        }
    }

    /// Reads exactly `count` bytes, or nil at end of stream.
    func read(exactly count: Int) async throws -> Data? {
        if count == 0 { return Data() }
        return try await withCheckedThrowingContinuation { continuation in
            connection.receive(minimumIncompleteLength: count, maximumLength: count) { data, _, isComplete, error in
                if let error { continuation.resume(throwing: error); return }
                if let data, data.count == count { continuation.resume(returning: data); return }
                if isComplete { continuation.resume(returning: nil); return }
                continuation.resume(returning: data)
            }
        }
    }

    /// Reads whatever is available, or nil at end of stream.
    func readSome() async throws -> Data? {
        try await withCheckedThrowingContinuation { continuation in
            connection.receive(minimumIncompleteLength: 1, maximumLength: 256 * 1024) { data, _, isComplete, error in
                if let error { continuation.resume(throwing: error); return }
                if let data, !data.isEmpty { continuation.resume(returning: data); return }
                continuation.resume(returning: isComplete ? nil : Data())
            }
        }
    }

    func readToEnd() async throws -> Data {
        var result = Data()
        while let chunk = try await readSome() { result.append(chunk) }
        return result
    }

    /// Sends a length-prefixed request and reads OKAY/FAIL.
    func request(_ request: String) async throws {
        let body = Data(request.utf8)
        try await send(Data(String(format: "%04x", body.count).utf8) + body)
        guard let status = try await read(exactly: 4) else { throw DeviceManagerError("The adb server closed the connection.") }
        switch String(decoding: status, as: UTF8.self) {
        case "OKAY": return
        case "FAIL":
            let message = (try? await readLengthPrefixed()) ?? "unknown error"
            throw DeviceManagerError(message.prefix(1).uppercased() + message.dropFirst())
        default:
            throw DeviceManagerError("Unexpected reply from the adb server.")
        }
    }

    func readLengthPrefixed() async throws -> String {
        guard let lengthData = try await read(exactly: 4),
              let length = Int(String(decoding: lengthData, as: UTF8.self), radix: 16)
        else { throw DeviceManagerError("The adb server closed the connection.") }
        guard let payload = try await read(exactly: length) else { throw DeviceManagerError("Truncated adb reply.") }
        return String(decoding: payload, as: UTF8.self)
    }
}

extension Data {
    func loadLittleEndianUInt32(at offset: Int) -> UInt32 {
        var value: UInt32 = 0
        for index in 0..<4 { value |= UInt32(self[startIndex + offset + index]) << (8 * index) }
        return value
    }
}
