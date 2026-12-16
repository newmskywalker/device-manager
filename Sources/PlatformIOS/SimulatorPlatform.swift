import Foundation
import DeviceManagerCore
import Synchronization

/// The iOS platform: Xcode's iOS and iPadOS simulators, managed with `simctl` and driven through the simulator
/// frameworks (see `SimulatorBridge`).
public final class SimulatorPlatform: PlatformPlugin {
    public static let platformID: PlatformID = "ios"
    public let id: PlatformID = SimulatorPlatform.platformID
    public let displayName = "iOS Simulators"

    struct State {
        var simctl: Simctl?
        var bridge: SimulatorBridge?
        var deviceTypes: [String: SimDeviceType] = [:]
        var profiles: [String: SimDeviceProfile] = [:]
        var runtimes: [String: SimRuntime] = [:]
        var devices: [String: [SimDeviceRecord]] = [:]
        var sessions: [String: SimulatorSession] = [:]
        /// Simulators Device Manager booted, shut down on quit when "Stop virtual devices on quit" is on.
        var bootedByDeviceManager: Set<String> = []
        /// Simulators being booted or shut down, with when that started.
        var transitions: [String: (state: DeviceState, since: Date)] = [:]
        /// Simulators whose boot Device Manager started and that iOS hasn't finished booting (`simctl bootstatus`).
        /// simctl reports them as Booted before the home screen is up, so they stay Starting until then.
        var bootPending: Set<String> = []
        var lastCatalogRefresh = Date.distantPast
        var poll: Task<Void, Never>?
    }

    let state = Mutex(State())
    private let broadcaster = Broadcaster<[DeviceSnapshot]>()

    public init() {}

    var simctl: Simctl? { state.withLock { $0.simctl } }
    var bridge: SimulatorBridge? { state.withLock { $0.bridge } }

    func requireSimctl() throws -> Simctl {
        guard let simctl else {
            throw DeviceManagerError("Xcode isn't installed.", recovery: "Install Xcode to use iOS simulators.")
        }
        return simctl
    }

    // MARK: PlatformPlugin

    public func activate(context: PluginContext) async throws {
        state.withLock { $0.poll?.cancel() }
        let simctl = await Simctl.locate(preferred: context.settings["ios.developerDir"])
        let bridge = simctl.flatMap { SimulatorBridge.load(developerDir: $0.developerDir) }
        state.withLock {
            $0.simctl = simctl
            $0.bridge = bridge
            $0.lastCatalogRefresh = .distantPast
        }
        await refresh()
        let poll = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(2))
                guard let self, !Task.isCancelled else { return }
                await self.refresh()
            }
        }
        state.withLock { $0.poll = poll }
    }

    public func deviceUpdates() -> AsyncStream<[DeviceSnapshot]> { broadcaster.stream() }

    public func session(for id: DeviceID) async throws -> any DeviceSession {
        let udid = id.local
        return try state.withLock { state in
            if let session = state.sessions[udid] { return session }
            guard let simctl = state.simctl else { throw DeviceManagerError("Xcode isn't installed.") }
            let typeID = state.devices.values.flatMap { $0 }.first { $0.udid == udid }?.deviceTypeIdentifier
            let profile = typeID.flatMap { state.profiles[$0] } ?? SimDeviceProfile()
            let session = SimulatorSession(id: id, simctl: simctl, bridge: state.bridge, profile: profile,
                                           platform: self)
            state.sessions[udid] = session
            return session
        }
    }

    public var creators: [any DeviceCreator] { [SimulatorCreator(platform: self)] }

    public func setupIssues() async -> [SetupIssue] {
        guard simctl != nil else {
            return [SetupIssue(id: "ios.noXcode", title: "Xcode Isn't Installed",
                               message: "Install Xcode from the App Store to use iOS simulators.")]
        }
        var issues: [SetupIssue] = []
        let runtimes = state.withLock { $0.runtimes.values }
        if !runtimes.contains(where: { SimulatorParsing.isSupported($0) && $0.isAvailable != false }) {
            issues.append(SetupIssue(id: "ios.noRuntime", title: "No iOS Simulator Runtime",
                                     message: "Download the iOS platform to create and run iOS simulators.",
                                     fixTitle: "Download iOS"))
        }
        if bridge == nil {
            issues.append(SetupIssue(
                id: "ios.noBridge", title: "Simulator Screens Unavailable",
                message: "This version of Xcode doesn't offer the simulator frameworks Device Manager uses to show "
                    + "screens and send input. Simulators can still be started, stopped and managed."))
        }
        return issues
    }

    public func fixSetupIssue(_ issue: SetupIssue) async throws {
        guard issue.id == "ios.noRuntime", let simctl else { return }
        let xcodebuild = simctl.developerDir.appendingPathComponent("usr/bin/xcodebuild")
        let result = try await Subprocess.run(xcodebuild, ["-downloadPlatform", "iOS"])
        if !result.succeeded {
            throw DeviceManagerError(Simctl.errorMessage(result.errorOutput.isEmpty ? result.output : result.errorOutput))
        }
        state.withLock { $0.lastCatalogRefresh = .distantPast }
        await refresh()
    }

    public func deactivate(shutdownDevices: Bool) async {
        let (poll, simctl, booted, sessions) = state.withLock { state in
            let result = (state.poll, state.simctl, state.bootedByDeviceManager, Array(state.sessions.values))
            state.poll = nil
            state.sessions = [:]
            return result
        }
        poll?.cancel()
        for session in sessions { session.close() }
        guard shutdownDevices, let simctl else { return }
        await withTaskGroup(of: Void.self) { group in
            for udid in booted {
                group.addTask { _ = try? await simctl.run(["shutdown", udid]) }
            }
        }
        state.withLock { $0.bootedByDeviceManager = [] }
    }

    // MARK: Device list

    func refresh() async {
        guard let simctl else {
            broadcaster.send([])
            return
        }
        let needsCatalog = state.withLock { Date().timeIntervalSince($0.lastCatalogRefresh) > 60 }
        do {
            if needsCatalog {
                let list = try await simctl.list()
                let types = Dictionary((list.devicetypes ?? []).map { ($0.identifier, $0) }) { a, _ in a }
                var profiles: [String: SimDeviceProfile] = [:]
                for type in types.values {
                    if let path = type.bundlePath { profiles[type.identifier] = SimDeviceProfile.load(bundlePath: path) }
                }
                state.withLock {
                    $0.deviceTypes = types
                    $0.profiles = profiles
                    $0.runtimes = Dictionary((list.runtimes ?? []).map { ($0.identifier, $0) }) { a, _ in a }
                    $0.devices = list.devices ?? [:]
                    $0.lastCatalogRefresh = Date()
                }
            } else {
                let devices = try await simctl.listDevices()
                state.withLock { $0.devices = devices }
            }
        } catch {
            // CoreSimulator restarting; keep the last list.
        }
        publish()
    }

    func publish() {
        broadcaster.send(state.withLock { SimulatorPlatform.snapshots(from: &$0) })
    }

    static func snapshots(from state: inout State) -> [DeviceSnapshot] {
        var result: [DeviceSnapshot] = []
        let bridgeAvailable = state.bridge != nil
        let canTurn = state.simctl?.hasDevicectl ?? false
        for (runtimeID, records) in state.devices {
            let runtime = state.runtimes[runtimeID]
            if let runtime {
                guard SimulatorParsing.isSupported(runtime) else { continue }
            } else if !runtimeID.contains("SimRuntime.iOS") {
                continue
            }
            for record in records where record.isAvailable != false {
                let type = record.deviceTypeIdentifier.flatMap { state.deviceTypes[$0] }
                let profile = record.deviceTypeIdentifier.flatMap { state.profiles[$0] } ?? SimDeviceProfile()
                var deviceState = SimulatorParsing.deviceState(record.state)
                // Keep showing "Starting"/"Shutting Down" from the moment Device Manager asked until simctl agrees.
                if let transition = state.transitions[record.udid] {
                    let settled = transition.state == .booting
                        ? deviceState == .booted && !state.bootPending.contains(record.udid)
                        : deviceState == .shutdown
                    if settled || Date().timeIntervalSince(transition.since) > 180 {
                        state.transitions[record.udid] = nil
                    } else if !deviceState.isTransitioning {
                        deviceState = transition.state
                    }
                }
                result.append(snapshot(
                    record: record, runtime: runtime, runtimeID: runtimeID, type: type, profile: profile,
                    state: deviceState, bridgeAvailable: bridgeAvailable, canTurn: canTurn))
            }
        }
        return result.sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
    }

    static func snapshot(record: SimDeviceRecord, runtime: SimRuntime?, runtimeID: String, type: SimDeviceType?,
                         profile: SimDeviceProfile, state: DeviceState, bridgeAvailable: Bool,
                         canTurn: Bool = false) -> DeviceSnapshot {
        let family = type?.productFamily
        let formFactor = SimulatorParsing.formFactor(family: family)
        var capabilities: Set<CapabilityID> = [.info, .rename]
        switch state {
        case .booted:
            capabilities.formUnion([
                .shutdown, .restart, .resetContent, .appearance, .accessibility, .battery, .location,
                .clipboard, .shake, .apps, .reports, .logs,
            ])
            if bridgeAvailable {
                capabilities.formUnion([.display, .touch, .keyboard, .scroll, .hardwareButtons, .memoryWarning])
                // Phones and iPads turn with devicectl; the Duo turns, opens and closes through its input connection.
                if profile.isFoldable {
                    capabilities.formUnion([.fold, .rotation])
                } else if canTurn, formFactor == .phone || formFactor == .tablet {
                    capabilities.insert(.rotation)
                }
            }
            if profile.biometric != nil { capabilities.insert(.biometrics) }
        case .shutdown:
            capabilities.formUnion([.start, .resetContent, .remove])
        default:
            capabilities.insert(.forceShutdown)
        }
        let version = runtime.map(SimulatorParsing.version(of:)) ?? ""
        return DeviceSnapshot(
            id: DeviceID(platform: platformID, local: record.udid), name: record.name,
            model: type?.name ?? "Simulator", osName: family == "iPad" ? "iPadOS" : "iOS", osVersion: version,
            kind: .virtual, formFactor: formFactor, state: state,
            connection: ConnectionInfo(transport: .local), capabilities: capabilities,
            displaySize: profile.pixelSize, displayDPI: profile.pitch,
            screenCornerFraction: profile.cornerFraction, biometricKind: state == .booted ? profile.biometric : nil)
    }

    // MARK: Helpers for sessions

    func markTransition(_ udid: String, _ state: DeviceState, bootedByDeviceManager: Bool? = nil) {
        self.state.withLock {
            $0.transitions[udid] = (state, Date())
            if let booted = bootedByDeviceManager {
                if booted { $0.bootedByDeviceManager.insert(udid) } else { $0.bootedByDeviceManager.remove(udid) }
            }
        }
        publish()
    }

    func clearTransition(_ udid: String) {
        state.withLock {
            $0.transitions[udid] = nil
            $0.bootPending.remove(udid)
        }
    }

    /// Keeps a simulator Starting until iOS has finished booting, then lets it show as Running.
    func waitForBootToFinish(_ udid: String) {
        guard let simctl else { return }
        state.withLock { _ = $0.bootPending.insert(udid) }
        Task {
            _ = try? await simctl.run(["bootstatus", udid, "-b"])
            state.withLock { _ = $0.bootPending.remove(udid) }
            publish()
        }
    }

    func forgetSession(_ udid: String) {
        let session = state.withLock { $0.sessions.removeValue(forKey: udid) }
        session?.close()
    }

    func record(udid: String) -> (record: SimDeviceRecord, runtime: SimRuntime?, type: SimDeviceType?)? {
        state.withLock { state in
            for (runtimeID, records) in state.devices {
                if let record = records.first(where: { $0.udid == udid }) {
                    return (record, state.runtimes[runtimeID],
                            record.deviceTypeIdentifier.flatMap { state.deviceTypes[$0] })
                }
            }
            return nil
        }
    }

    var catalog: (types: [SimDeviceType], runtimes: [SimRuntime]) {
        state.withLock { (Array($0.deviceTypes.values), Array($0.runtimes.values)) }
    }
}
