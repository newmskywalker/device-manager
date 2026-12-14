import Foundation
import Observation

public struct HubAlert: Identifiable, Hashable, Sendable {
    public var id = UUID()
    public var title: String
    public var message: String
    public init(title: String, message: String) {
        self.title = title
        self.message = message
    }
}

/// User data the hub keeps about devices: tags and display-name aliases.
@MainActor @Observable
public final class HubStore {
    private struct Contents: Codable {
        var tags: [String: [String]] = [:]
        var aliases: [String: String] = [:]
    }

    private var contents = Contents()
    private let fileURL: URL?

    public init(fileURL: URL?) {
        self.fileURL = fileURL
        if let fileURL, let data = try? Data(contentsOf: fileURL),
           let decoded = try? JSONDecoder().decode(Contents.self, from: data) {
            contents = decoded
        }
    }

    public func tags(for id: DeviceID) -> [String] { contents.tags[id.rawValue] ?? [] }

    public var allTags: [String] { Array(Set(contents.tags.values.flatMap { $0 })).sorted() }

    public func addTag(_ tag: String, to id: DeviceID) {
        let tag = tag.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !tag.isEmpty else { return }
        var tags = contents.tags[id.rawValue] ?? []
        if !tags.contains(tag) { tags.append(tag) }
        contents.tags[id.rawValue] = tags
        save()
    }

    public func removeTag(_ tag: String, from id: DeviceID) {
        contents.tags[id.rawValue]?.removeAll { $0 == tag }
        save()
    }

    public func alias(for id: DeviceID) -> String? { contents.aliases[id.rawValue] }

    public func setAlias(_ alias: String?, for id: DeviceID) {
        contents.aliases[id.rawValue] = alias?.isEmpty == true ? nil : alias
        save()
    }

    private func save() {
        guard let fileURL else { return }
        try? FileManager.default.createDirectory(at: fileURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        if let data = try? JSONEncoder().encode(contents) { try? data.write(to: fileURL, options: .atomic) }
    }
}

/// Aggregates every plugin's devices, caches sessions and runs device operations with progress and errors.
@MainActor @Observable
public final class DeviceStore {
    /// Every installed plugin, enabled or not.
    public let allPlugins: [any PlatformPlugin]
    public let hub: HubStore
    /// Platforms the user turned off in Settings: not activated, and their devices aren't shown.
    public private(set) var disabledPlatforms: Set<PlatformID>

    public private(set) var devicesByPlatform: [PlatformID: [DeviceSnapshot]] = [:]
    /// Titles of operations in progress, per device (drives the "Starting…" style banners).
    public private(set) var activities: [DeviceID: String] = [:]
    public var alerts: [HubAlert] = []
    /// Increments after every successful device action, so views showing device state can reload.
    public private(set) var changeCount = 0
    public private(set) var setupIssues: [PlatformID: [SetupIssue]] = [:]
    /// Devices currently replaying a GPX route.
    public private(set) var routesPlaying: Set<DeviceID> = []

    @ObservationIgnored private var sessions: [DeviceID: any DeviceSession] = [:]
    @ObservationIgnored private var routeTasks: [DeviceID: Task<Void, Never>] = [:]
    @ObservationIgnored private var updateTasks: [PlatformID: Task<Void, Never>] = [:]
    @ObservationIgnored private var contextProvider: ((any PlatformPlugin) -> PluginContext)?

    public init(plugins: [any PlatformPlugin], hub: HubStore, disabledPlatforms: Set<PlatformID> = []) {
        self.allPlugins = plugins
        self.hub = hub
        self.disabledPlatforms = disabledPlatforms
    }

    /// The enabled plugins.
    public var plugins: [any PlatformPlugin] { allPlugins.filter { !disabledPlatforms.contains($0.id) } }

    // MARK: Activation

    public func activate(context: @escaping (any PlatformPlugin) -> PluginContext) async {
        contextProvider = context
        for plugin in plugins {
            await activate(plugin)
        }
    }

    private func activate(_ plugin: any PlatformPlugin) async {
        let platform = plugin.id
        do {
            try await plugin.activate(context: contextProvider?(plugin) ?? PluginContext(
                supportDirectory: FileManager.default.temporaryDirectory.appendingPathComponent(platform.rawValue)))
        } catch {
            report(error, title: "\(plugin.displayName) Unavailable")
        }
        let updates = plugin.deviceUpdates()
        updateTasks[platform]?.cancel()
        updateTasks[platform] = Task { [weak self] in
            for await devices in updates {
                guard let self, !self.disabledPlatforms.contains(platform) else { continue }
                self.apply(devices, platform: platform)
            }
        }
        await refreshSetupIssues(for: plugin)
    }

    /// Turns a platform on or off while Device Manager runs. Turning it off leaves its devices running.
    public func setPlatform(_ id: PlatformID, enabled: Bool) async {
        guard let plugin = allPlugins.first(where: { $0.id == id }),
              enabled == disabledPlatforms.contains(id) else { return }
        if enabled {
            disabledPlatforms.remove(id)
            await activate(plugin)
        } else {
            disabledPlatforms.insert(id)
            updateTasks.removeValue(forKey: id)?.cancel()
            devicesByPlatform[id] = nil
            setupIssues[id] = nil
            for deviceID in sessions.keys where deviceID.platform == id { sessions[deviceID] = nil }
            await plugin.deactivate(shutdownDevices: false)
        }
    }

    public func refreshSetupIssues(for plugin: any PlatformPlugin) async {
        setupIssues[plugin.id] = await plugin.setupIssues()
    }

    public var allSetupIssues: [(any PlatformPlugin, SetupIssue)] {
        plugins.flatMap { plugin in (setupIssues[plugin.id] ?? []).map { (plugin, $0) } }
    }

    public func fix(_ issue: SetupIssue, plugin: any PlatformPlugin) {
        Task {
            do {
                try await plugin.fixSetupIssue(issue)
            } catch {
                report(error, title: issue.title)
            }
            await refreshSetupIssues(for: plugin)
        }
    }

    public func deactivate(shutdownDevices: Bool) async {
        for task in routeTasks.values { task.cancel() }
        for task in updateTasks.values { task.cancel() }
        await withTaskGroup(of: Void.self) { group in
            for plugin in plugins {
                group.addTask { await plugin.deactivate(shutdownDevices: shutdownDevices) }
            }
        }
    }

    private func apply(_ devices: [DeviceSnapshot], platform: PlatformID) {
        devicesByPlatform[platform] = devices
        let known = Set(devices.map(\.id))
        for id in sessions.keys where id.platform == platform && !known.contains(id) {
            sessions[id] = nil
        }
    }

    // MARK: Queries

    /// All devices, with user aliases applied.
    public var devices: [DeviceSnapshot] {
        plugins.flatMap { devicesByPlatform[$0.id] ?? [] }.map { device in
            var device = device
            if let alias = hub.alias(for: device.id) { device.name = alias }
            return device
        }
    }

    public func device(_ id: DeviceID) -> DeviceSnapshot? { devices.first { $0.id == id } }


    public func plugin(for id: DeviceID) -> (any PlatformPlugin)? { plugins.first { $0.id == id.platform } }

    public func session(for id: DeviceID) async throws -> any DeviceSession {
        if let session = sessions[id] { return session }
        guard let plugin = plugin(for: id) else { throw DeviceManagerError("No plugin handles \(id).") }
        let session = try await plugin.session(for: id)
        sessions[id] = session
        return session
    }

    public func pluginActions(for devices: [DeviceSnapshot]) -> [PluginAction] {
        let platforms = Set(devices.map(\.id.platform))
        return plugins.filter { platforms.contains($0.id) }.flatMap { plugin in
            plugin.actions(for: devices.filter { $0.id.platform == plugin.id })
        }
    }

    // MARK: Operations

    /// Runs `body` against every given device that supports `capability`, in parallel, reporting failures.
    public func perform<C: Sendable>(
        _ title: String,
        _ capability: C.Type,
        requires capabilityID: CapabilityID? = nil,
        on ids: [DeviceID],
        trackActivity: Bool = false,
        _ body: @escaping @Sendable (C) async throws -> Void
    ) {
        let targets = ids.compactMap(device).filter { device in
            capabilityID.map(device.supports) ?? true
        }
        for device in targets {
            if trackActivity { activities[device.id] = title }
            Task {
                defer { if trackActivity { self.activities[device.id] = nil } }
                do {
                    let session = try await session(for: device.id)
                    guard let feature = session.capability(capability) else {
                        throw DeviceManagerError.unsupported(title.lowercased())
                    }
                    try await body(feature)
                    self.changeCount += 1
                } catch is CancellationError {
                } catch {
                    report(error, title: "\(title) Failed", device: device)
                }
            }
        }
    }

    /// Runs a capability call and returns its value (for inspectors). Errors are rethrown to the caller.
    public func value<C: Sendable, T: Sendable>(
        _ capability: C.Type, of id: DeviceID, _ body: @escaping @Sendable (C) async throws -> T
    ) async throws -> T {
        let session = try await session(for: id)
        guard let feature = session.capability(capability) else { throw DeviceManagerError.unsupported("this feature") }
        return try await body(feature)
    }

    public func setActivity(_ title: String?, for id: DeviceID) { activities[id] = title }

    public func report(_ error: Error, title: String, device: DeviceSnapshot? = nil) {
        var message = error.localizedDescription
        if let recovery = (error as? LocalizedError)?.recoverySuggestion { message += "\n\n" + recovery }
        if let device { message = "\(device.name): \(message)" }
        alerts.append(HubAlert(title: title, message: message))
    }

    // MARK: Location routes

    public func playRoute(_ points: [RoutePoint], loop: Bool, on ids: [DeviceID]) {
        for id in ids {
            routeTasks[id]?.cancel()
            routesPlaying.insert(id)
            routeTasks[id] = Task {
                do {
                    let session = try await session(for: id)
                    guard let location = session.capability((any LocationSimulation).self) else {
                        throw DeviceManagerError.unsupported("location simulation")
                    }
                    try await RoutePlayer.play(points, loop: loop) { try await location.setLocation($0) }
                } catch is CancellationError {
                } catch {
                    report(error, title: "Route Playback Failed", device: device(id))
                }
                routesPlaying.remove(id)
            }
        }
    }

    public func stopRoute(on ids: [DeviceID]) {
        for id in ids {
            routeTasks[id]?.cancel()
            routeTasks[id] = nil
            routesPlaying.remove(id)
        }
    }
}
