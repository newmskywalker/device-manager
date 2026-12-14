import Foundation
import Synchronization

public struct ProcessResult: Sendable {
    public var status: Int32
    public var stdout: Data
    public var stderr: Data

    public var output: String { String(decoding: stdout, as: UTF8.self) }
    public var errorOutput: String { String(decoding: stderr, as: UTF8.self) }
    public var succeeded: Bool { status == 0 }
}

/// Small async wrapper around `Process`.
public enum Subprocess {
    /// Runs a program to completion and collects its output.
    public static func run(
        _ executable: URL, _ arguments: [String], environment: [String: String]? = nil,
        input: Data? = nil, currentDirectory: URL? = nil
    ) async throws -> ProcessResult {
        let process = Process()
        process.executableURL = executable
        process.arguments = arguments
        if let environment {
            process.environment = ProcessInfo.processInfo.environment.merging(environment) { $1 }
        }
        if let currentDirectory { process.currentDirectoryURL = currentDirectory }
        let outPipe = Pipe()
        let errPipe = Pipe()
        process.standardOutput = outPipe
        process.standardError = errPipe
        let inPipe = Pipe()
        process.standardInput = input == nil ? FileHandle.nullDevice : inPipe

        let out = Mutex(Data())
        let err = Mutex(Data())
        outPipe.fileHandleForReading.readabilityHandler = { handle in
            let chunk = handle.availableData
            out.withLock { $0.append(chunk) }
        }
        errPipe.fileHandleForReading.readabilityHandler = { handle in
            let chunk = handle.availableData
            err.withLock { $0.append(chunk) }
        }

        let box = ProcessBox(process)
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<ProcessResult, Error>) in
                process.terminationHandler = { finished in
                    outPipe.fileHandleForReading.readabilityHandler = nil
                    errPipe.fileHandleForReading.readabilityHandler = nil
                    let restOut = (try? outPipe.fileHandleForReading.readToEnd()) ?? nil
                    let restErr = (try? errPipe.fileHandleForReading.readToEnd()) ?? nil
                    let stdout = out.withLock { data -> Data in
                        if let restOut { data.append(restOut) }
                        return data
                    }
                    let stderr = err.withLock { data -> Data in
                        if let restErr { data.append(restErr) }
                        return data
                    }
                    continuation.resume(returning: ProcessResult(
                        status: finished.terminationStatus, stdout: stdout, stderr: stderr))
                }
                do {
                    try process.run()
                    if let input {
                        inPipe.fileHandleForWriting.write(input)
                        try? inPipe.fileHandleForWriting.close()
                    }
                } catch {
                    process.terminationHandler = nil
                    continuation.resume(throwing: error)
                }
            }
        } onCancel: {
            box.terminate()
        }
    }

    /// Runs a program and streams its stdout line by line. Cancelling the consumer terminates the process.
    public static func lines(
        _ executable: URL, _ arguments: [String], environment: [String: String]? = nil
    ) -> AsyncThrowingStream<String, Error> {
        AsyncThrowingStream { continuation in
            let process = Process()
            process.executableURL = executable
            process.arguments = arguments
            if let environment {
                process.environment = ProcessInfo.processInfo.environment.merging(environment) { $1 }
            }
            let outPipe = Pipe()
            process.standardOutput = outPipe
            process.standardError = outPipe
            process.standardInput = FileHandle.nullDevice
            let pending = Mutex(Data())

            outPipe.fileHandleForReading.readabilityHandler = { handle in
                let chunk = handle.availableData
                if chunk.isEmpty { return }
                let lines: [String] = pending.withLock { buffer in
                    buffer.append(chunk)
                    var result: [String] = []
                    while let newline = buffer.firstIndex(where: { $0 == 0x0A || $0 == 0x0D }) {
                        let lineData = buffer[buffer.startIndex..<newline]
                        buffer.removeSubrange(buffer.startIndex...newline)
                        if !lineData.isEmpty { result.append(String(decoding: lineData, as: UTF8.self)) }
                    }
                    return result
                }
                for line in lines { continuation.yield(line) }
            }
            process.terminationHandler = { finished in
                outPipe.fileHandleForReading.readabilityHandler = nil
                let rest = pending.withLock { String(decoding: $0, as: UTF8.self) }
                if !rest.isEmpty { continuation.yield(rest) }
                if finished.terminationStatus == 0 || finished.terminationReason == .uncaughtSignal {
                    continuation.finish()
                } else {
                    continuation.finish(throwing: DeviceManagerError(
                        "\(executable.lastPathComponent) exited with status \(finished.terminationStatus)."))
                }
            }
            let box = ProcessBox(process)
            continuation.onTermination = { _ in box.terminate() }
            do { try process.run() } catch { continuation.finish(throwing: error) }
        }
    }

    /// Starts a long-running program that outlives the call (e.g. an emulator). Output goes to `logFile`.
    @discardableResult
    public static func launch(
        _ executable: URL, _ arguments: [String], logFile: URL? = nil, environment: [String: String]? = nil
    ) throws -> Int32 {
        let process = Process()
        process.executableURL = executable
        process.arguments = arguments
        if let environment {
            process.environment = ProcessInfo.processInfo.environment.merging(environment) { $1 }
        }
        process.standardInput = FileHandle.nullDevice
        if let logFile {
            FileManager.default.createFile(atPath: logFile.path, contents: nil)
            let handle = try FileHandle(forWritingTo: logFile)
            process.standardOutput = handle
            process.standardError = handle
        } else {
            process.standardOutput = FileHandle.nullDevice
            process.standardError = FileHandle.nullDevice
        }
        try process.run()
        return process.processIdentifier
    }
}

/// `Process` isn't Sendable; this box only lets cancellation handlers terminate it.
private final class ProcessBox: @unchecked Sendable {
    let process: Process
    init(_ process: Process) { self.process = process }
    func terminate() { if process.isRunning { process.terminate() } }
}
