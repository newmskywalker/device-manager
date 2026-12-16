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

    /// Starts a long-running program that outlives the call (e.g. an emulator) and returns its pid. Output goes to
    /// `logFile`.
    ///
    /// The program is fully detached: `/bin/sh`, spawned in a new session, starts it in the background and exits at
    /// once, so the program belongs to launchd rather than to the caller. Whatever kills the caller's process group
    /// or process tree when it finishes (a terminal closing, an agent's shell tool ending its command) can't reach
    /// it, and nothing needs to reap it.
    @discardableResult
    public static func launch(
        _ executable: URL, _ arguments: [String], logFile: URL? = nil, environment: [String: String]? = nil
    ) throws -> Int32 {
        var variables = ProcessInfo.processInfo.environment.merging(environment ?? [:]) { $1 }
        if let logFile {
            FileManager.default.createFile(atPath: logFile.path, contents: nil)
            variables["DEVICE_MANAGER_LAUNCH_LOG"] = logFile.path
        } else {
            variables["DEVICE_MANAGER_LAUNCH_LOG"] = "/dev/null"
        }
        let script = #""$0" "$@" </dev/null >>"$DEVICE_MANAGER_LAUNCH_LOG" 2>&1 & echo $!"#
        let argv = ["/bin/sh", "-c", script, executable.path] + arguments
        let envp = variables.map { "\($0.key)=\($0.value)" }

        var pipe: [Int32] = [0, 0]
        guard Darwin.pipe(&pipe) == 0 else { throw SubprocessError.launchFailed(executable.path, errno) }
        defer { close(pipe[0]) }
        var actions: posix_spawn_file_actions_t?
        posix_spawn_file_actions_init(&actions)
        defer { posix_spawn_file_actions_destroy(&actions) }
        posix_spawn_file_actions_adddup2(&actions, pipe[1], STDOUT_FILENO)
        posix_spawn_file_actions_addclose(&actions, pipe[0])
        posix_spawn_file_actions_addclose(&actions, pipe[1])
        posix_spawn_file_actions_addopen(&actions, STDIN_FILENO, "/dev/null", O_RDONLY, 0)
        var attributes: posix_spawnattr_t?
        posix_spawnattr_init(&attributes)
        defer { posix_spawnattr_destroy(&attributes) }
        posix_spawnattr_setflags(&attributes, Int16(POSIX_SPAWN_SETSID | POSIX_SPAWN_CLOEXEC_DEFAULT))
        // CLOEXEC_DEFAULT closes every descriptor the actions above don't name; keep stderr for the shell.
        posix_spawn_file_actions_addinherit_np(&actions, STDERR_FILENO)

        var shell: pid_t = 0
        let status = withCStrings(argv) { cArgv in
            withCStrings(envp) { cEnvp in posix_spawn(&shell, "/bin/sh", &actions, &attributes, cArgv, cEnvp) }
        }
        close(pipe[1])
        guard status == 0 else { throw SubprocessError.launchFailed(executable.path, status) }
        var shellStatus: Int32 = 0
        waitpid(shell, &shellStatus, 0)

        var output = Data()
        var buffer = [UInt8](repeating: 0, count: 64)
        while true {
            let count = read(pipe[0], &buffer, buffer.count)
            if count <= 0 { break }
            output.append(contentsOf: buffer[..<count])
        }
        guard let pid = Int32(String(decoding: output, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines))
        else { throw SubprocessError.launchFailed(executable.path, shellStatus) }
        return pid
    }

    private static func withCStrings<R>(_ strings: [String], _ body: (UnsafePointer<UnsafeMutablePointer<CChar>?>) -> R) -> R {
        var pointers: [UnsafeMutablePointer<CChar>?] = strings.map { strdup($0) }
        pointers.append(nil)
        defer { pointers.forEach { free($0) } }
        return pointers.withUnsafeBufferPointer { body($0.baseAddress!) }
    }
}

public enum SubprocessError: Error, CustomStringConvertible {
    case launchFailed(String, Int32)

    public var description: String {
        switch self {
        case let .launchFailed(path, code): "Couldn't start \(path) (\(code))."
        }
    }
}

/// `Process` isn't Sendable; this box only lets cancellation handlers terminate it.
private final class ProcessBox: @unchecked Sendable {
    let process: Process
    init(_ process: Process) { self.process = process }
    func terminate() { if process.isRunning { process.terminate() } }
}
