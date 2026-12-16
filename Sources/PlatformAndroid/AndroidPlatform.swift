import Foundation
import DeviceManagerCore
import Synchronization

/// Properties read once from a connected device.
struct DeviceProps: Sendable, Hashable {
    var model = ""
    var manufacturer = ""
    var release = ""
    var sdk = ""
    var characteristics = ""
    var deviceName: String?
    var displaySize: CGSizeValue?
    var density: Double?
    var all: [String: String] = [:]
}

/// The Android platform: emulators (AVDs) and physical devices over adb.
public final class AndroidPlatform: PlatformPlugin {
    public static let platformID: PlatformID = "android"
    public let id: PlatformID = AndroidPlatform.platformID
    public let displayName = "Android"

    struct State {
        var sdk: AndroidSDK?
        var adb: ADBClient?
        var supportDirectory: URL?
        var avds: [AVD] = []
        var emulators: [String: RunningEmulator] = [:]
        var adbDevices: [ADBDevice] = []
        var adbReady = false
        var props: [String: DeviceProps] = [:]
        var bootCompleted: Set<String> = []
        var probing: Set<String> = []
        var starting: [String: Date] = [:]
        var stopping: Set<String> = []
        var launched: [String: Int32] = [:]
        var connections: [Int32: EmulatorConnection] = [:]
        var sessions: [DeviceID: AndroidSession] = [:]
        var knownNetworkDevices: Set<String> = []
        var tasks: [Task<Void, Never>] = []
    }

    let state = Mutex(State())
    private let broadcaster = Broadcaster<[DeviceSnapshot]>()

    public init() {}

    var sdk: AndroidSDK? { state.withLock { $0.sdk } }

    func adb() throws -> ADBClient {
        guard let adb = state.withLock({ $0.adb }) else {
            throw DeviceManagerError("Android platform tools aren't installed.",
                              recovery: "Install them from Device Manager's setup banner or with sdkmanager \"platform-tools\".")
        }
        return adb
    }

    // MARK: PlatformPlugin

    public func activate(context: PluginContext) async throws {
        let sdk = AndroidSDK.locate(preferred: context.settings["android.sdkPath"])
        try? FileManager.default.createDirectory(at: context.supportDirectory, withIntermediateDirectories: true)
        state.withLock {
            $0.sdk = sdk
            $0.supportDirectory = context.supportDirectory
            if let sdk, sdk.hasPlatformTools { $0.adb = ADBClient(adbPath: sdk.adb) }
        }
        refreshLocal()
        publish()

        let poll = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(2))
                guard let self else { return }
                self.refreshLocal()
                await self.probeDevices()
                self.publish()
            }
        }
        var tasks = [poll]
        if let adb = state.withLock({ $0.adb }) {
            tasks.append(Task { [weak self] in
                for await devices in adb.trackDevices() {
                    guard let self else { return }
                    self.state.withLock {
                        $0.adbDevices = devices
                        $0.adbReady = true
                        let serials = Set(devices.filter { $0.state == "device" }.map(\.serial))
                        $0.bootCompleted.formIntersection(serials)
                        $0.props = $0.props.filter { serials.contains($0.key) }
                        for device in devices where device.isNetwork && !device.isEmulator {
                            $0.knownNetworkDevices.insert(device.serial)
                        }
                    }
                    self.publish()
                    await self.probeDevices()
                    self.publish()
                }
            })
        }
        state.withLock { $0.tasks = tasks }
    }

    public func deviceUpdates() -> AsyncStream<[DeviceSnapshot]> { broadcaster.stream() }

    public func session(for id: DeviceID) async throws -> any DeviceSession {
        state.withLock { state in
            if let session = state.sessions[id] { return session }
            let session = AndroidSession(deviceID: id, platform: self)
            state.sessions[id] = session
            return session
        }
    }

    public var creators: [any DeviceCreator] { [AndroidDeviceCreator(platform: self)] }
    public var pairers: [any DevicePairer] { [WirelessPairer(platform: self)] }

    public func actions(for devices: [DeviceSnapshot]) -> [PluginAction] {
        var actions: [PluginAction] = []
        let withoutKeyboard = devices.filter {
            $0.kind == .virtual && avd(named: Self.avdName($0.id))?.config["hw.keyboard"]?.lowercased() != "yes"
        }
        if !withoutKeyboard.isEmpty {
            actions.append(PluginAction(id: "android.enableKeyboard", title: "Enable Hardware Keyboard",
                                        systemImage: "keyboard", placement: .deviceMenu) { [weak self] ids in
                for id in ids { try self?.setAVDConfig(Self.avdName(id), key: "hw.keyboard", value: "yes") }
            })
        }
        let avds = devices.filter { $0.kind == .virtual && $0.state == .shutdown }
        guard !avds.isEmpty else { return actions }
        return actions + [
            PluginAction(id: "android.coldBoot", title: "Cold Boot", systemImage: "snowflake", placement: .deviceMenu) {
                [weak self] ids in
                for id in ids { try await self?.startAVD(Self.avdName(id), arguments: ["-no-snapshot-load"]) }
            },
            PluginAction(id: "android.bootWithWindow", title: "Start with Emulator Window",
                         systemImage: "macwindow", placement: .deviceMenu) { [weak self] ids in
                for id in ids { try await self?.startAVD(Self.avdName(id), showWindow: true) }
            },
        ]
    }

    public func setupIssues() async -> [SetupIssue] {
        guard let sdk else {
            return [SetupIssue(
                id: "android.sdk", title: "Android SDK Not Found",
                message: "Install the Android command-line tools (for example `brew install --cask android-commandlinetools`) "
                    + "or choose the SDK location in Device Manager Settings › Platforms.")]
        }
        var issues: [SetupIssue] = []
        if !sdk.hasPlatformTools {
            issues.append(SetupIssue(id: "android.platform-tools", title: "Android Platform Tools Missing",
                                     message: "adb is needed to connect to Android devices.",
                                     fixTitle: sdk.tool("sdkmanager") == nil ? nil : "Install"))
        }
        if !sdk.hasEmulator {
            issues.append(SetupIssue(id: "android.emulator", title: "Android Emulator Missing",
                                     message: "The emulator is needed to run virtual devices.",
                                     fixTitle: sdk.tool("sdkmanager") == nil ? nil : "Install"))
        }
        return issues
    }

    public func fixSetupIssue(_ issue: SetupIssue) async throws {
        let package = issue.id == "android.emulator" ? "emulator" : "platform-tools"
        try await installPackages([package]) { _ in }
        if package == "platform-tools", let sdk {
            state.withLock { $0.adb = ADBClient(adbPath: sdk.adb) }
        }
    }

    public func deactivate(shutdownDevices: Bool) async {
        let (tasks, launched, connections, adb) = state.withLock {
            ($0.tasks, $0.launched, $0.connections, $0.adb)
        }
        tasks.forEach { $0.cancel() }
        if shutdownDevices {
            // Only stop emulators that Device Manager started.
            for (name, pid) in launched where kill(pid, 0) == 0 {
                if let emulator = state.withLock({ $0.emulators[name] }), let adb {
                    _ = try? await adb.cli(["-s", emulator.serial, "emu", "kill"])
                } else {
                    kill(pid, SIGTERM)
                }
            }
        }
        connections.values.forEach { $0.close() }
        broadcaster.finish()
    }

    // MARK: Discovery

    static func avdName(_ id: DeviceID) -> String {
        id.local.hasPrefix("avd:") ? String(id.local.dropFirst(4)) : id.local
    }

    static func deviceID(avd name: String) -> DeviceID { DeviceID(platform: platformID, local: "avd:\(name)") }
    static func deviceID(serial: String) -> DeviceID { DeviceID(platform: platformID, local: serial) }

    private func refreshLocal() {
        let avds = AVD.all()
        let emulators = RunningEmulator.discover()
        state.withLock { state in
            state.avds = avds
            state.emulators = emulators
            for (name, started) in state.starting {
                let pid = state.launched[name]
                let alive = pid.map { kill($0, 0) == 0 } ?? false
                if emulators[name] != nil && state.bootCompleted.contains(emulators[name]!.serial) {
                    state.starting[name] = nil
                } else if !alive && Date.now.timeIntervalSince(started) > 5 {
                    state.starting[name] = nil
                }
            }
            state.stopping = state.stopping.filter { emulators[$0] != nil }
            let livePids = Set(emulators.values.map(\.pid))
            for (pid, connection) in state.connections where !livePids.contains(pid) {
                connection.close()
                state.connections[pid] = nil
            }
        }
    }

    /// Reads properties of newly connected devices and boot completion of starting emulators.
    private func probeDevices() async {
        guard let adb = try? adb() else { return }
        let toProbe: [ADBDevice] = state.withLock { state in
            let candidates = state.adbDevices.filter { device in
                device.state == "device" && !state.probing.contains(device.serial)
                    && (state.props[device.serial] == nil || !state.bootCompleted.contains(device.serial))
            }
            candidates.forEach { state.probing.insert($0.serial) }
            return candidates
        }
        await withTaskGroup(of: Void.self) { group in
            for device in toProbe {
                group.addTask { [weak self] in
                    guard let self else { return }
                    defer { self.state.withLock { _ = $0.probing.remove(device.serial) } }
                    let booted = (try? await adb.run(device.serial, "getprop sys.boot_completed"))?
                        .trimmingCharacters(in: .whitespacesAndNewlines) == "1"
                    guard booted else { return }
                    let props = await Self.readProps(adb: adb, serial: device.serial)
                    self.state.withLock {
                        $0.props[device.serial] = props
                        $0.bootCompleted.insert(device.serial)
                    }
                }
            }
        }
    }

    static func readProps(adb: ADBClient, serial: String) async -> DeviceProps {
        let all = AndroidParsing.getprop((try? await adb.run(serial, "getprop")) ?? "")
        var props = DeviceProps()
        props.all = all
        props.model = all["ro.product.model"] ?? ""
        props.manufacturer = all["ro.product.manufacturer"] ?? ""
        props.release = all["ro.build.version.release"] ?? ""
        props.sdk = all["ro.build.version.sdk"] ?? ""
        props.characteristics = all["ro.build.characteristics"] ?? ""
        let name = (try? await adb.run(serial, "settings get global device_name"))?
            .trimmingCharacters(in: .whitespacesAndNewlines)
        props.deviceName = (name?.isEmpty == false && name != "null") ? name : nil
        props.displaySize = AndroidParsing.wmSize((try? await adb.run(serial, "wm size")) ?? "")
        props.density = AndroidParsing.wmDensity((try? await adb.run(serial, "wm density")) ?? "")
        return props
    }

    static let runningEmulatorCapabilities: Set<CapabilityID> = [
        .shutdown, .forceShutdown, .restart, .resetContent, .rename, .display, .touch, .keyboard, .scroll,
        .hardwareButtons, .rotation, .appearance, .accessibility, .battery, .location, .biometrics, .clipboard,
        .slowAnimations, .memoryWarning, .softwareKeyboard, .shake, .sound, .apps, .reports, .diagnostics, .shell,
        .info, .logs, .snapshots,
    ]
    static let stoppedEmulatorCapabilities: Set<CapabilityID> = [.start, .rename, .remove, .resetContent, .info]
    static let physicalCapabilities: Set<CapabilityID> = [
        .restart, .display, .touch, .keyboard, .scroll, .hardwareButtons, .rotation, .appearance, .accessibility,
        .battery, .slowAnimations, .memoryWarning, .sound, .apps, .reports, .diagnostics, .shell, .info, .logs,
    ]

    func snapshots() -> [DeviceSnapshot] {
        state.withLock { state in
            var result: [DeviceSnapshot] = []
            for avd in state.avds {
                let emulator = state.emulators[avd.name]
                let props = emulator.flatMap { state.props[$0.serial] }
                let deviceState: DeviceState
                if state.stopping.contains(avd.name) {
                    deviceState = .shuttingDown
                } else if let emulator {
                    deviceState = state.bootCompleted.contains(emulator.serial) ? .booted : .booting
                } else if state.starting[avd.name] != nil {
                    deviceState = .booting
                } else {
                    deviceState = .shutdown
                }
                var capabilities = deviceState == .booted ? Self.runningEmulatorCapabilities
                    : deviceState == .shutdown ? Self.stoppedEmulatorCapabilities : [.forceShutdown, .info]
                if avd.formFactor != .phone && avd.formFactor != .foldable && avd.formFactor != .tablet {
                    capabilities.remove(.biometrics)
                }
                result.append(DeviceSnapshot(
                    id: Self.deviceID(avd: avd.name), name: avd.displayName,
                    model: DeviceProfiles.title(avd.deviceName.isEmpty ? "Android Emulator" : avd.deviceName),
                    osName: Self.osName(avd.formFactor), osVersion: props?.release ?? "API \(avd.apiLevel)",
                    kind: .virtual, formFactor: avd.formFactor, state: deviceState,
                    connection: ConnectionInfo(transport: .emulator, address: emulator?.serial),
                    capabilities: capabilities, displaySize: props?.displaySize ?? avd.displaySize,
                    displayDPI: props?.density ?? avd.density,
                    screenCornerFraction: avd.formFactor == .watch ? 0.5 : avd.formFactor == .tv ? 0.01 : 0.09,
                    biometricKind: capabilities.contains(.biometrics) ? .fingerprint : nil))
            }
            var seen: Set<String> = []
            for device in state.adbDevices where !device.isEmulator {
                seen.insert(device.serial)
                let props = state.props[device.serial]
                let deviceState: DeviceState = switch device.state {
                case "device": state.bootCompleted.contains(device.serial) ? .booted : .booting
                case "unauthorized", "authorizing": .unauthorized
                case "recovery", "rescue": .recovery
                case "bootloader": .bootloader
                case "sideload": .sideload
                case "connecting": .booting
                default: .offline
                }
                let form: FormFactor = props.map {
                    $0.characteristics.contains("tablet") ? .tablet
                        : $0.characteristics.contains("watch") ? .watch
                        : $0.characteristics.contains("tv") ? .tv
                        : $0.characteristics.contains("automotive") ? .automotive : .phone
                } ?? .phone
                var capabilities: Set<CapabilityID> = deviceState == .booted ? Self.physicalCapabilities : [.info]
                if device.isNetwork { capabilities.insert(.remove) }
                let model = props.map { "\($0.manufacturer.capitalized) \($0.model)".trimmingCharacters(in: .whitespaces) }
                    ?? device.model
                result.append(DeviceSnapshot(
                    id: Self.deviceID(serial: device.serial),
                    name: props?.deviceName ?? (model.isEmpty ? device.serial : model),
                    model: model.isEmpty ? "Android Device" : model,
                    osName: Self.osName(form), osVersion: props?.release ?? "",
                    kind: .physical, formFactor: form, state: deviceState,
                    connection: ConnectionInfo(transport: device.isNetwork ? .network : .usb, address: device.serial,
                                               lastConnected: .now),
                    capabilities: capabilities, displaySize: props?.displaySize, displayDPI: props?.density,
                    screenCornerFraction: form == .watch ? 0.5 : 0.07))
            }
            // Wireless devices that dropped off stay listed as offline until removed.
            for serial in state.knownNetworkDevices where !seen.contains(serial) {
                result.append(DeviceSnapshot(
                    id: Self.deviceID(serial: serial), name: serial, model: "Android Device", osName: "Android",
                    kind: .physical, state: .offline, connection: ConnectionInfo(transport: .network, address: serial),
                    capabilities: [.remove, .info]))
            }
            return result
        }
    }

    static func osName(_ form: FormFactor) -> String {
        switch form {
        case .watch: "Wear OS"
        case .tv: "Android TV"
        case .automotive: "Android Automotive"
        case .xr: "Android XR"
        default: "Android"
        }
    }

    func publish() { broadcaster.send(snapshots()) }

    // MARK: Emulator lifecycle

    func emulator(forAVD name: String) -> RunningEmulator? { state.withLock { $0.emulators[name] } }
    func avd(named name: String) -> AVD? { state.withLock { $0.avds.first { $0.name == name } } }
    func props(serial: String) -> DeviceProps? { state.withLock { $0.props[serial] } }

    func connection(forAVD name: String) throws -> EmulatorConnection {
        guard let emulator = emulator(forAVD: name) else { throw DeviceManagerError("\(name) isn't running.") }
        if let existing = state.withLock({ $0.connections[emulator.pid] }) { return existing }
        let connection = try EmulatorConnection(emulator: emulator)
        state.withLock { $0.connections[emulator.pid] = connection }
        return connection
    }

    func startAVD(_ name: String, arguments extra: [String] = [], showWindow: Bool = false) async throws {
        guard let sdk, sdk.hasEmulator else { throw DeviceManagerError("The Android Emulator isn't installed.") }
        guard emulator(forAVD: name) == nil else { return }
        if state.withLock({ $0.starting[name] != nil }) { return }
        let logDirectory = state.withLock { $0.supportDirectory } ?? FileManager.default.temporaryDirectory
        let log = logDirectory.appendingPathComponent("emulator-\(name).log")
        var arguments = ["-avd", name, "-grpc-use-token", "-no-boot-anim"]
        if !showWindow { arguments.append("-qt-hide-window") }
        arguments += extra
        let pid = try Subprocess.launch(sdk.emulator, arguments, logFile: log, environment: sdk.environment)
        state.withLock {
            $0.starting[name] = .now
            $0.launched[name] = pid
        }
        publish()
        // Return once the emulator has registered itself (its discovery file appears when its gRPC server is up,
        // a few seconds in), so callers know the boot has really begun. Surface early failures (bad config,
        // missing image) instead of spinning forever.
        let deadline = Date.now.addingTimeInterval(60)
        while Date.now < deadline {
            try await Task.sleep(for: .milliseconds(500))
            if RunningEmulator.discover()[name] != nil {
                refreshLocal()
                publish()
                return
            }
            if kill(pid, 0) != 0 { break }
        }
        if kill(pid, 0) == 0 { return }  // Slow, but still going.
        state.withLock { $0.starting[name] = nil }
        publish()
        let tail = ((try? String(contentsOf: log, encoding: .utf8)) ?? "")
            .split(whereSeparator: \.isNewline).suffix(6).joined(separator: "\n")
        throw DeviceManagerError("The emulator for “\(name)” quit unexpectedly.", recovery: tail)
    }

    func stopAVD(_ name: String, force: Bool) async throws {
        guard let emulator = emulator(forAVD: name) else { return }
        state.withLock { _ = $0.stopping.insert(name) }
        publish()
        if force {
            kill(emulator.pid, SIGKILL)
        } else {
            do {
                try await adb().cli(["-s", emulator.serial, "emu", "kill"])
            } catch {
                kill(emulator.pid, SIGTERM)
            }
        }
        for _ in 0..<60 where kill(emulator.pid, 0) == 0 {
            try await Task.sleep(for: .milliseconds(500))
        }
        if kill(emulator.pid, 0) == 0 { kill(emulator.pid, SIGKILL) }
        refreshLocal()
        publish()
    }

    func wipeAVD(_ name: String) async throws {
        guard let avd = avd(named: name) else { throw DeviceManagerError("“\(name)” no longer exists.") }
        let wasRunning = emulator(forAVD: name) != nil
        if wasRunning { try await stopAVD(name, force: false) }
        let fm = FileManager.default
        for file in (try? fm.contentsOfDirectory(atPath: avd.directory.path)) ?? []
        where file.hasPrefix("userdata-qemu.img") || file.hasPrefix("cache.img") || file == "snapshots"
            || file.hasSuffix(".lock") || file == "encryptionkey.img" || file.hasPrefix("sdcard.img.qcow2") {
            try? fm.removeItem(at: avd.directory.appendingPathComponent(file))
        }
        if wasRunning { try await startAVD(name) }
    }

    func renameAVD(_ name: String, to displayName: String) throws {
        try setAVDConfig(name, key: "avd.ini.displayname", value: displayName)
    }

    /// Edits one `config.ini` key in place, keeping the file's other lines and order.
    /// Hardware changes take effect the next time the device starts.
    func setAVDConfig(_ name: String, key: String, value: String) throws {
        guard let avd = avd(named: name) else { throw DeviceManagerError("“\(name)” no longer exists.") }
        let configURL = avd.directory.appendingPathComponent("config.ini")
        let text = try String(contentsOf: configURL, encoding: .utf8)
        var lines = text.split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
        let entry = "\(key)=\(value)"
        if let index = lines.firstIndex(where: { $0.split(separator: "=").first?.trimmingCharacters(in: .whitespaces) == key }) {
            lines[index] = entry
        } else {
            lines.insert(entry, at: 0)
        }
        try lines.joined(separator: "\n").write(to: configURL, atomically: true, encoding: .utf8)
        refreshLocal()
        publish()
    }

    func deleteAVD(_ name: String) async throws {
        guard let avd = avd(named: name) else { return }
        if emulator(forAVD: name) != nil { throw DeviceManagerError("Shut down “\(avd.displayName)” before removing it.") }
        if let sdk, let avdmanager = sdk.tool("avdmanager") {
            let result = try await Subprocess.run(avdmanager, ["delete", "avd", "-n", name], environment: sdk.environment)
            if !result.succeeded {
                try FileManager.default.removeItem(at: avd.directory)
                try? FileManager.default.removeItem(at: avd.avdDirectory.appendingPathComponent("\(name).ini"))
            }
        } else {
            try FileManager.default.removeItem(at: avd.directory)
            try? FileManager.default.removeItem(at: avd.avdDirectory.appendingPathComponent("\(name).ini"))
        }
        refreshLocal()
        publish()
    }

    func forgetNetworkDevice(_ serial: String) async throws {
        _ = try? await adb().cli(["disconnect", serial])
        state.withLock { _ = $0.knownNetworkDevices.remove(serial) }
        publish()
    }

    // MARK: SDK packages

    func installPackages(_ packages: [String], progress: @escaping @Sendable (String) -> Void) async throws {
        guard let sdk, let sdkmanager = sdk.tool("sdkmanager") else {
            throw DeviceManagerError("sdkmanager wasn't found.", recovery: "Install the Android command-line tools.")
        }
        progress("Downloading \(packages.joined(separator: ", "))…")
        // Accept licenses non-interactively; the user chose to install these packages.
        let yes = Data(String(repeating: "y\n", count: 20).utf8)
        _ = try? await Subprocess.run(sdkmanager, ["--licenses", "--sdk_root=\(sdk.root.path)"],
                                      environment: sdk.environment, input: yes)
        let result = try await Subprocess.run(sdkmanager, ["--sdk_root=\(sdk.root.path)"] + packages,
                                              environment: sdk.environment, input: yes)
        if !result.succeeded {
            throw DeviceManagerError("Couldn't install \(packages.joined(separator: ", ")).",
                              recovery: result.errorOutput.split(whereSeparator: \.isNewline).suffix(4).joined(separator: "\n"))
        }
    }

    func createAVD(name: String, profile: String, image: SystemImage, progress: @escaping @Sendable (String) -> Void)
        async throws {
        guard let sdk, let avdmanager = sdk.tool("avdmanager") else {
            throw DeviceManagerError("avdmanager wasn't found.", recovery: "Install the Android command-line tools.")
        }
        if !image.installed { try await installPackages([image.id], progress: progress) }
        progress("Creating \(name)…")
        let result = try await Subprocess.run(
            avdmanager, ["create", "avd", "-n", name, "-k", image.id, "-d", profile],
            environment: sdk.environment, input: Data("no\n".utf8))
        if !result.succeeded {
            let lines = (result.errorOutput + "\n" + result.output).split(whereSeparator: \.isNewline)
            let errors = lines.filter { $0.localizedCaseInsensitiveContains("error") }
            throw DeviceManagerError("Couldn't create the virtual device.",
                              recovery: (errors.isEmpty ? Array(lines.suffix(4)) : errors).joined(separator: "\n"))
        }
        // Enable the host keyboard and set the display name.
        let configURL = AVD.avdHome.appendingPathComponent("\(name).avd/config.ini")
        var config = IniFile.read(configURL)
        config["hw.keyboard"] = "yes"
        config["avd.ini.displayname"] = name.replacingOccurrences(of: "_", with: " ")
        try? IniFile.write(config, to: configURL)
        refreshLocal()
        publish()
    }
}
