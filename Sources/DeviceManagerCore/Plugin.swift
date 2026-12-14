import Foundation

/// What a plugin needs from the host app.
public struct PluginContext: Sendable {
    /// A writable folder for this plugin's caches and state.
    public var supportDirectory: URL
    /// User-chosen overrides, e.g. `android.sdkPath`.
    public var settings: [String: String]

    public init(supportDirectory: URL, settings: [String: String] = [:]) {
        self.supportDirectory = supportDirectory
        self.settings = settings
    }
}

/// A problem that stops a plugin from working fully, shown as a banner with an optional fix.
public struct SetupIssue: Identifiable, Hashable, Sendable {
    public var id: String
    public var title: String
    public var message: String
    public var fixTitle: String?

    public init(id: String, title: String, message: String, fixTitle: String? = nil) {
        self.id = id
        self.title = title
        self.message = message
        self.fixTitle = fixTitle
    }
}

/// A platform: discovers devices, vends sessions and contributes creation, pairing and custom actions.
///
/// Adding a platform (for example Apple simulators) means implementing this protocol and the capability
/// protocols its sessions support. The core and UI need no changes.
public protocol PlatformPlugin: AnyObject, Sendable {
    var id: PlatformID { get }
    var displayName: String { get }

    func activate(context: PluginContext) async throws

    /// Every time the plugin's device list changes it yields the complete list of its devices.
    func deviceUpdates() -> AsyncStream<[DeviceSnapshot]>

    /// A session for a known device. Sessions are cached by the store; plugins may return the same instance.
    func session(for id: DeviceID) async throws -> any DeviceSession

    var creators: [any DeviceCreator] { get }
    var pairers: [any DevicePairer] { get }

    /// Extra, platform-specific menu commands for the selected devices.
    func actions(for devices: [DeviceSnapshot]) -> [PluginAction]

    func setupIssues() async -> [SetupIssue]
    func fixSetupIssue(_ issue: SetupIssue) async throws

    /// Called when the app quits. `shutdownDevices` follows the "Stop devices on quit" setting.
    func deactivate(shutdownDevices: Bool) async
}

extension PlatformPlugin {
    public var creators: [any DeviceCreator] { [] }
    public var pairers: [any DevicePairer] { [] }
    public func actions(for devices: [DeviceSnapshot]) -> [PluginAction] { [] }
    public func setupIssues() async -> [SetupIssue] { [] }
    public func fixSetupIssue(_ issue: SetupIssue) async throws {}
}

/// A platform-specific command contributed to the Device or Controls menu.
public struct PluginAction: Identifiable, Sendable {
    public enum Placement: Sendable { case deviceMenu, controlsMenu }

    public var id: String
    public var title: String
    public var systemImage: String
    public var placement: Placement
    public var perform: @Sendable ([DeviceID]) async throws -> Void

    public init(id: String, title: String, systemImage: String, placement: Placement,
                perform: @escaping @Sendable ([DeviceID]) async throws -> Void) {
        self.id = id
        self.title = title
        self.systemImage = systemImage
        self.placement = placement
        self.perform = perform
    }
}

// MARK: - Device creation (declarative form rendered by the core UI)

public struct FormChoice: Identifiable, Hashable, Sendable {
    public var id: String
    public var title: String
    public var subtitle: String?
    public var group: String?
    public init(id: String, title: String, subtitle: String? = nil, group: String? = nil) {
        self.id = id
        self.title = title
        self.subtitle = subtitle
        self.group = group
    }
}

public struct FormField: Identifiable, Hashable, Sendable {
    public enum Kind: Hashable, Sendable {
        case text(placeholder: String)
        case choice([FormChoice])
        case toggle
    }

    public var id: String
    public var label: String
    public var kind: Kind
    public var defaultValue: String
    public var help: String?

    public init(id: String, label: String, kind: Kind, defaultValue: String = "", help: String? = nil) {
        self.id = id
        self.label = label
        self.kind = kind
        self.defaultValue = defaultValue
        self.help = help
    }
}

public protocol DeviceCreator: Sendable {
    var title: String { get }
    var systemImage: String { get }
    /// Fields for the creation sheet. Called each time the sheet opens.
    func formFields() async throws -> [FormField]
    /// Creates the device. `progress` receives human-readable status lines.
    func create(values: [String: String], progress: @escaping @Sendable (String) -> Void) async throws
}

// MARK: - Pairing

public struct PairableDevice: Identifiable, Hashable, Sendable {
    public var id: String
    public var name: String
    public var address: String
    public init(id: String, name: String, address: String) {
        self.id = id
        self.name = name
        self.address = address
    }
}

public protocol DevicePairer: Sendable {
    var title: String { get }
    var instructions: String { get }
    /// Devices advertising that they are ready to pair. Updates until the consuming task is cancelled.
    func discover() -> AsyncStream<[PairableDevice]>
    func pair(address: String, code: String) async throws
    /// Connects to an address directly (for devices already paired).
    func connect(address: String) async throws
}
