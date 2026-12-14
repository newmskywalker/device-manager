import Foundation
import DeviceManagerCore

/// Runs Xcode's `simctl`.
struct Simctl: Sendable {
    let developerDir: URL
    var executable: URL { developerDir.appendingPathComponent("usr/bin/simctl") }

    /// Finds an Xcode with simulator support: `DEVELOPER_DIR`, then `xcode-select`, then /Applications/Xcode*.app.
    static func locate(preferred: String? = nil) async -> Simctl? {
        var candidates: [String] = []
        if let preferred, !preferred.isEmpty { candidates.append(preferred) }
        if let env = ProcessInfo.processInfo.environment["DEVELOPER_DIR"] { candidates.append(env) }
        if let selected = try? await Subprocess.run(URL(fileURLWithPath: "/usr/bin/xcode-select"), ["-p"]),
           selected.succeeded {
            candidates.append(selected.output.trimmingCharacters(in: .whitespacesAndNewlines))
        }
        candidates.append("/Applications/Xcode.app/Contents/Developer")
        if let apps = try? FileManager.default.contentsOfDirectory(atPath: "/Applications") {
            for app in apps.sorted() where app.hasPrefix("Xcode") && app.hasSuffix(".app") {
                candidates.append("/Applications/\(app)/Contents/Developer")
            }
        }
        for path in candidates {
            var dir = URL(fileURLWithPath: path)
            if dir.pathExtension == "app" { dir = dir.appendingPathComponent("Contents/Developer") }
            let simctl = Simctl(developerDir: dir)
            if FileManager.default.isExecutableFile(atPath: simctl.executable.path) { return simctl }
        }
        return nil
    }

    @discardableResult
    func run(_ arguments: [String], input: Data? = nil) async throws -> ProcessResult {
        let result = try await Subprocess.run(executable, arguments, input: input)
        guard result.succeeded else {
            let message = Simctl.errorMessage(result.errorOutput.isEmpty ? result.output : result.errorOutput)
            throw DeviceManagerError(message.isEmpty ? "simctl \(arguments.first ?? "") failed." : message)
        }
        return result
    }

    func list() async throws -> SimctlList {
        let result = try await run(["list", "--json", "devices", "devicetypes", "runtimes"])
        return try JSONDecoder().decode(SimctlList.self, from: result.stdout)
    }

    func listDevices() async throws -> [String: [SimDeviceRecord]] {
        let result = try await run(["list", "--json", "devices"])
        return try JSONDecoder().decode(SimctlList.self, from: result.stdout).devices ?? [:]
    }

    /// Xcode's `devicectl`, which (unlike `simctl`) can turn a simulator.
    var devicectlExecutable: URL { developerDir.appendingPathComponent("usr/bin/devicectl") }
    var hasDevicectl: Bool { FileManager.default.isExecutableFile(atPath: devicectlExecutable.path) }

    func orientation(_ udid: String) async throws -> DeviceOrientation {
        let result = try await devicectl(["device", "orientation", "get", "--device", udid, "--json-output", "-", "-q", "--timeout", "5"])
        guard let orientation = SimulatorParsing.orientation(fromDevicectlJSON: result.stdout) else {
            throw DeviceManagerError("Couldn't read the simulator's orientation.")
        }
        return orientation
    }

    func setOrientation(_ udid: String, _ orientation: DeviceOrientation) async throws {
        try await devicectl(["device", "orientation", "set", "--device", udid, orientation.rawValue, "-q", "--timeout", "10"])
    }

    @discardableResult
    private func devicectl(_ arguments: [String]) async throws -> ProcessResult {
        let result = try await Subprocess.run(devicectlExecutable, arguments)
        guard result.succeeded else {
            let message = Simctl.errorMessage(result.errorOutput.isEmpty ? result.output : result.errorOutput)
            throw DeviceManagerError(message.isEmpty ? "devicectl couldn't turn the simulator." : message)
        }
        return result
    }

    /// Runs a command inside the simulator (`simctl spawn`).
    @discardableResult
    func spawn(_ udid: String, _ arguments: [String]) async throws -> String {
        try await run(["spawn", udid] + arguments).output
    }

    /// The first meaningful line of simctl's error output, without the "An error was encountered…" preamble.
    static func errorMessage(_ output: String) -> String {
        let lines = output.split(separator: "\n").map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }
        if let line = lines.first(where: { !$0.hasPrefix("An error was encountered") && !$0.hasPrefix("Underlying error") }) {
            return line.replacingOccurrences(of: "Error Domain=", with: "")
        }
        return lines.first ?? ""
    }
}
