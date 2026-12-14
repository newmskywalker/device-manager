import Foundation

/// Identifies a platform plugin ("android", "fake", later "apple-simulator").
public struct PlatformID: RawRepresentable, Hashable, Codable, Sendable, ExpressibleByStringLiteral, CustomStringConvertible {
    public let rawValue: String
    public init(rawValue: String) { self.rawValue = rawValue }
    public init(stringLiteral value: String) { self.rawValue = value }
    public var description: String { rawValue }
}

/// Stable identity of a device across launches: `<platform>/<platform-local id>`.
public struct DeviceID: RawRepresentable, Hashable, Codable, Sendable, CustomStringConvertible, Comparable {
    public let rawValue: String
    public init(rawValue: String) { self.rawValue = rawValue }
    public init(platform: PlatformID, local: String) { self.rawValue = "\(platform.rawValue)/\(local)" }

    public var platform: PlatformID {
        PlatformID(rawValue: String(rawValue.prefix { $0 != "/" }))
    }
    public var local: String {
        guard let slash = rawValue.firstIndex(of: "/") else { return rawValue }
        return String(rawValue[rawValue.index(after: slash)...])
    }
    public var description: String { rawValue }
    public static func < (lhs: DeviceID, rhs: DeviceID) -> Bool { lhs.rawValue < rhs.rawValue }
}

public enum DeviceKind: String, Codable, Sendable, CaseIterable {
    case physical
    case virtual

    public var groupTitle: String {
        switch self {
        case .physical: "Physical Devices"
        case .virtual: "Virtual Devices"
        }
    }
}

public enum FormFactor: String, Codable, Sendable, CaseIterable {
    case phone, tablet, foldable, watch, tv, automotive, xr, desktop, unknown

    public var systemImage: String {
        switch self {
        case .phone, .unknown: "smartphone"
        case .tablet: "ipad.landscape"
        case .foldable: "rectangle.split.2x1"
        case .watch: "applewatch"
        case .tv: "tv"
        case .automotive: "car"
        case .xr: "visionpro"
        case .desktop: "desktopcomputer"
        }
    }
}

/// Lifecycle and connection state. Mirrors the overlays Device Hub shows.
public enum DeviceState: Hashable, Codable, Sendable {
    case shutdown
    case booting
    case booted
    case shuttingDown
    case offline
    /// Waiting for the user to accept a trust / "Allow USB debugging" prompt on the device.
    case unauthorized
    case recovery
    case bootloader
    case sideload
    case error(String)

    public var title: String {
        switch self {
        case .shutdown: "Shut Down"
        case .booting: "Starting"
        case .booted: "Running"
        case .shuttingDown: "Shutting Down"
        case .offline: "Offline"
        case .unauthorized: "Waiting for Authorization"
        case .recovery: "Recovery Mode"
        case .bootloader: "Bootloader"
        case .sideload: "Sideload Mode"
        case .error: "Error"
        }
    }

    public var isRunning: Bool { self == .booted }
    public var isTransitioning: Bool { self == .booting || self == .shuttingDown }
}

public enum ConnectionTransport: String, Codable, Sendable {
    case usb, network, emulator, local, remote

    public var title: String {
        switch self {
        case .usb: "Wired Connection"
        case .network: "Local Network Connection"
        case .emulator: "Virtual Device"
        case .local: "Local"
        case .remote: "Remote Connection"
        }
    }
}

public struct ConnectionInfo: Hashable, Codable, Sendable {
    public var transport: ConnectionTransport
    public var address: String?
    public var lastConnected: Date?

    public init(transport: ConnectionTransport, address: String? = nil, lastConnected: Date? = nil) {
        self.transport = transport
        self.address = address
        self.lastConnected = lastConnected
    }
}

/// An immutable description of a device, published by its plugin.
public struct DeviceSnapshot: Identifiable, Hashable, Sendable {
    public var id: DeviceID
    public var name: String
    public var model: String
    public var osName: String
    public var osVersion: String
    public var kind: DeviceKind
    public var formFactor: FormFactor
    public var state: DeviceState
    public var connection: ConnectionInfo?
    public var capabilities: Set<CapabilityID>
    /// Native display size in pixels, when known.
    public var displaySize: CGSizeValue?
    /// Display density in dots per inch, when known (used for "Physical Size" zoom).
    public var displayDPI: Double?
    /// Corner radius of the screen as a fraction of the shorter side (0...0.5). Used to draw bezels.
    public var screenCornerFraction: Double
    /// The biometric sensor the device simulates, if any (names the Device › biometrics menu).
    public var biometricKind: BiometricKind?

    public init(
        id: DeviceID, name: String, model: String = "", osName: String = "", osVersion: String = "",
        kind: DeviceKind, formFactor: FormFactor = .phone, state: DeviceState,
        connection: ConnectionInfo? = nil, capabilities: Set<CapabilityID> = [],
        displaySize: CGSizeValue? = nil, displayDPI: Double? = nil, screenCornerFraction: Double = 0.08,
        biometricKind: BiometricKind? = nil
    ) {
        self.biometricKind = biometricKind
        self.id = id
        self.name = name
        self.model = model
        self.osName = osName
        self.osVersion = osVersion
        self.kind = kind
        self.formFactor = formFactor
        self.state = state
        self.connection = connection
        self.capabilities = capabilities
        self.displaySize = displaySize
        self.displayDPI = displayDPI
        self.screenCornerFraction = screenCornerFraction
    }

    public func supports(_ capability: CapabilityID) -> Bool { capabilities.contains(capability) }

    public var osDescription: String {
        [osName, osVersion].filter { !$0.isEmpty }.joined(separator: " ")
    }
}

/// A Sendable, Codable size (CGSize is fine too, but this keeps the core free of CoreGraphics in signatures).
public struct CGSizeValue: Hashable, Codable, Sendable {
    public var width: Double
    public var height: Double
    public init(width: Double, height: Double) {
        self.width = width
        self.height = height
    }
}

public struct DeviceManagerError: LocalizedError, Sendable, Hashable {
    public var message: String
    public var recovery: String?

    public init(_ message: String, recovery: String? = nil) {
        self.message = message
        self.recovery = recovery
    }

    public var errorDescription: String? { message }
    public var recoverySuggestion: String? { recovery }

    public static func unsupported(_ feature: String) -> DeviceManagerError {
        DeviceManagerError("This device doesn't support \(feature).")
    }
}
