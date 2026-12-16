import CoreGraphics
import CoreVideo
import Foundation

/// Every feature the UI can enable. A plugin lists the ones a device supports in `DeviceSnapshot.capabilities`;
/// the device's session then conforms to the matching protocol below.
public enum CapabilityID: String, Codable, Sendable, CaseIterable {
    // Lifecycle
    case start, shutdown, forceShutdown, restart, resetContent, rename, remove
    // Display & input
    case display, touch, keyboard, scroll, hardwareButtons, rotation, fold
    // Simulation
    case appearance, accessibility, battery, location, biometrics, clipboard
    case slowAnimations, memoryWarning, softwareKeyboard, shake, sound
    // Inspectors & tools
    case apps, reports, diagnostics, shell, info, logs, snapshots

    public var title: String {
        switch self {
        case .start: "Start"
        case .shutdown: "Shut Down"
        case .forceShutdown: "Force Shut Down"
        case .restart: "Restart"
        case .resetContent: "Reset Content and Settings"
        case .rename: "Rename"
        case .remove: "Remove"
        case .display: "Live Display"
        case .touch: "Touch Input"
        case .keyboard: "Keyboard Input"
        case .scroll: "Scroll Input"
        case .hardwareButtons: "Hardware Buttons"
        case .rotation: "Orientation Control"
        case .fold: "Open and Close"
        case .appearance: "Appearance"
        case .accessibility: "Accessibility Settings"
        case .battery: "Battery Simulation"
        case .location: "Location Simulation"
        case .biometrics: "Biometric Simulation"
        case .clipboard: "Clipboard Sync"
        case .slowAnimations: "Slow Animations"
        case .memoryWarning: "Memory Warning Simulation"
        case .softwareKeyboard: "Software Keyboard Control"
        case .shake: "Shake Gesture"
        case .sound: "Sound Controls"
        case .apps: "App Management"
        case .reports: "Crash & Diagnostic Reports"
        case .diagnostics: "Diagnostics Collection"
        case .shell: "Shell Access"
        case .info: "Device Information"
        case .logs: "Log Streaming"
        case .snapshots: "Snapshots"
        }
    }
}

/// A live connection to one device. Sessions conform to the capability protocols they support.
public protocol DeviceSession: AnyObject, Sendable {
    var deviceID: DeviceID { get }
}

extension DeviceSession {
    /// Returns this session as the given capability, e.g. `session.capability((any BatterySimulation).self)`.
    public func capability<C>(_ type: C.Type) -> C? { self as? C }
}

// MARK: - Lifecycle

public protocol LifecycleControl: Sendable {
    func start() async throws
    func shutdown(force: Bool) async throws
    func restart() async throws
    func resetContentAndSettings() async throws
    func rename(to name: String) async throws
    func remove() async throws
}

// MARK: - Display

public struct DisplayFrame: @unchecked Sendable {
    public enum Content {
        case image(CGImage)
        case pixelBuffer(CVPixelBuffer)
    }

    public let content: Content
    public let sequence: UInt64
    /// How far the device is turned from its natural orientation, in 90° counter-clockwise steps, when the platform
    /// reports it (the emulator does). The image is already in that orientation; the UI uses this to animate turns.
    public var quarterTurns: Int?
    /// The outline of the screen this frame came from, as shown, when it isn't a plain rounded rectangle
    /// (a foldable's outer screen is square on the hinge side). `nil` uses the device's corner fraction.
    public var shape: ScreenShape?

    public init(image: CGImage, sequence: UInt64) {
        self.content = .image(image)
        self.sequence = sequence
    }

    public init(pixelBuffer: CVPixelBuffer, sequence: UInt64) {
        self.content = .pixelBuffer(pixelBuffer)
        self.sequence = sequence
    }

    public var size: CGSize {
        switch content {
        case .image(let image): CGSize(width: image.width, height: image.height)
        case .pixelBuffer(let buffer):
            CGSize(width: CVPixelBufferGetWidth(buffer), height: CVPixelBufferGetHeight(buffer))
        }
    }

    /// A CGImage for screenshots and recording.
    public func makeCGImage() -> CGImage? {
        switch content {
        case .image(let image): return image
        case .pixelBuffer(let buffer):
            return CGImage.make(from: buffer)
        }
    }
}

public protocol DisplayStreaming: Sendable {
    /// A stream of frames, emitted when the screen changes. Cancelling the consuming task stops streaming.
    func displayFrames() -> AsyncThrowingStream<DisplayFrame, Error>
}

// MARK: - Input

/// A touch contact in normalized coordinates (0...1) relative to the frame currently being displayed.
public struct TouchContact: Hashable, Sendable {
    public var id: Int
    public var x: Double
    public var y: Double
    public init(id: Int, x: Double, y: Double) {
        self.id = id
        self.x = x
        self.y = y
    }
}

public enum TouchPhase: Sendable { case began, moved, ended }

public protocol TouchInput: Sendable {
    func sendTouches(_ contacts: [TouchContact], phase: TouchPhase) async throws
}

public protocol ScrollInput: Sendable {
    /// Scroll by a delta in points at a normalized location.
    func sendScroll(dx: Double, dy: Double, x: Double, y: Double) async throws
}

public struct KeyModifiers: OptionSet, Hashable, Sendable {
    public let rawValue: Int
    public init(rawValue: Int) { self.rawValue = rawValue }
    public static let shift = KeyModifiers(rawValue: 1 << 0)
    public static let control = KeyModifiers(rawValue: 1 << 1)
    public static let option = KeyModifiers(rawValue: 1 << 2)
    public static let command = KeyModifiers(rawValue: 1 << 3)
    public static let capsLock = KeyModifiers(rawValue: 1 << 4)
}

/// A key event from the Mac keyboard. Plugins translate the macOS virtual key code to their platform.
public struct KeyPress: Hashable, Sendable {
    public var macKeyCode: UInt16
    public var characters: String
    public var modifiers: KeyModifiers
    public var isDown: Bool
    public init(macKeyCode: UInt16, characters: String, modifiers: KeyModifiers, isDown: Bool) {
        self.macKeyCode = macKeyCode
        self.characters = characters
        self.modifiers = modifiers
        self.isDown = isDown
    }
}

public protocol KeyInput: Sendable {
    func sendKey(_ key: KeyPress) async throws
    func sendText(_ text: String) async throws
}

public enum HardwareButton: String, CaseIterable, Hashable, Sendable {
    case home, back, appSwitch, power, volumeUp, volumeDown, assistant
    case dpadUp, dpadDown, dpadLeft, dpadRight, dpadCenter, playPause
    /// Android's Menu key (keycode 82), which opens app menus such as React Native's developer menu. Not shown in
    /// the action bar; `dmctl press <device> menu` sends it.
    case menu

    public var title: String {
        switch self {
        case .home: "Home"
        case .back: "Back"
        case .appSwitch: "App Switcher"
        case .power: "Lock"
        case .volumeUp: "Increase Volume"
        case .volumeDown: "Decrease Volume"
        case .assistant: "Assistant"
        case .dpadUp: "Up"
        case .dpadDown: "Down"
        case .dpadLeft: "Left"
        case .dpadRight: "Right"
        case .dpadCenter: "Select"
        case .playPause: "Play/Pause"
        case .menu: "Menu"
        }
    }

    public var systemImage: String {
        switch self {
        case .home: "circle"
        case .back: "arrowtriangle.backward"
        case .appSwitch: "square.on.square"
        case .power: "lock"
        case .volumeUp: "speaker.plus"
        case .volumeDown: "speaker.minus"
        case .assistant: "mic"
        case .dpadUp: "chevron.up"
        case .dpadDown: "chevron.down"
        case .dpadLeft: "chevron.left"
        case .dpadRight: "chevron.right"
        case .dpadCenter: "circle.circle"
        case .playPause: "playpause"
        case .menu: "line.3.horizontal"
        }
    }
}

public protocol HardwareButtons: Sendable {
    var supportedButtons: Set<HardwareButton> { get }
    func press(_ button: HardwareButton) async throws
}

public enum DeviceOrientation: String, CaseIterable, Hashable, Sendable, Codable {
    case portrait, landscapeLeft, portraitUpsideDown, landscapeRight

    public var title: String {
        switch self {
        case .portrait: "Portrait"
        case .landscapeLeft: "Landscape Left"
        case .portraitUpsideDown: "Portrait Upside Down"
        case .landscapeRight: "Landscape Right"
        }
    }

    /// Rotating the device counter-clockwise (the "Rotate Left" button).
    public var rotatedLeft: DeviceOrientation {
        switch self {
        case .portrait: .landscapeLeft
        case .landscapeLeft: .portraitUpsideDown
        case .portraitUpsideDown: .landscapeRight
        case .landscapeRight: .portrait
        }
    }

    public var rotatedRight: DeviceOrientation {
        switch self {
        case .portrait: .landscapeRight
        case .landscapeRight: .portraitUpsideDown
        case .portraitUpsideDown: .landscapeLeft
        case .landscapeLeft: .portrait
        }
    }

    public var isLandscape: Bool { self == .landscapeLeft || self == .landscapeRight }
}

public protocol OrientationControl: Sendable {
    func orientation() async throws -> DeviceOrientation
    func setOrientation(_ orientation: DeviceOrientation) async throws
}

/// Opening and closing a foldable device, such as the iPhone Duo.
public protocol FoldControl: Sendable {
    /// The hinge angle in degrees: 0 is closed, 180 is open flat.
    func hingeAngle() async throws -> Double
    func setHingeAngle(_ degrees: Double) async throws
}

extension FoldControl {
    public static var closedAngle: Double { 0 }
    public static var openAngle: Double { 180 }

    /// Opens a closed device and closes an open (or partly open) one.
    public func toggleFold() async throws {
        let angle = try await hingeAngle()
        try await setHingeAngle(angle > 0 ? Self.closedAngle : Self.openAngle)
    }
}

// MARK: - Simulation

public enum Appearance: String, CaseIterable, Hashable, Sendable, Codable {
    case light, dark, automatic
    public var title: String {
        switch self {
        case .light: "Light"
        case .dark: "Dark"
        case .automatic: "Auto"
        }
    }
}

public protocol AppearanceControl: Sendable {
    /// The appearances this device can be set to (all of them unless a platform says otherwise).
    var supportedAppearances: [Appearance] { get }
    func appearance() async throws -> Appearance
    func setAppearance(_ appearance: Appearance) async throws
}

public extension AppearanceControl {
    var supportedAppearances: [Appearance] { Appearance.allCases }
}

public enum ColorFilter: String, CaseIterable, Hashable, Sendable, Codable {
    case none, grayscale, protanopia, deuteranopia, tritanopia
    public var title: String {
        switch self {
        case .none: "None"
        case .grayscale: "Grayscale"
        case .protanopia: "Protanopia (Red/Green)"
        case .deuteranopia: "Deuteranopia (Green/Red)"
        case .tritanopia: "Tritanopia (Blue/Yellow)"
        }
    }
}

/// Text sizes in the same 12 steps Device Hub uses.
public enum TextSize: Int, CaseIterable, Hashable, Sendable, Codable, Comparable {
    case extraSmall, small, medium, large, extraLarge, extraExtraLarge, extraExtraExtraLarge
    case accessibilityMedium, accessibilityLarge, accessibilityExtraLarge
    case accessibilityExtraExtraLarge, accessibilityExtraExtraExtraLarge

    public static let `default`: TextSize = .large

    public var title: String {
        switch self {
        case .extraSmall: "Extra Small"
        case .small: "Small"
        case .medium: "Medium"
        case .large: "Large (Default)"
        case .extraLarge: "Extra Large"
        case .extraExtraLarge: "Extra Extra Large"
        case .extraExtraExtraLarge: "Extra Extra Extra Large"
        case .accessibilityMedium: "Accessibility Medium"
        case .accessibilityLarge: "Accessibility Large"
        case .accessibilityExtraLarge: "Accessibility Extra Large"
        case .accessibilityExtraExtraLarge: "Accessibility Extra Extra Large"
        case .accessibilityExtraExtraExtraLarge: "Accessibility Extra Extra Extra Large"
        }
    }

    public var larger: TextSize? { TextSize(rawValue: rawValue + 1) }
    public var smaller: TextSize? { TextSize(rawValue: rawValue - 1) }
    public static func < (lhs: TextSize, rhs: TextSize) -> Bool { lhs.rawValue < rhs.rawValue }
}

public enum AccessibilityFeature: String, CaseIterable, Hashable, Sendable {
    case reduceMotion, reduceTransparency, increaseContrast, showBorders, textSize, colorFilter, screenReader
}

public struct AccessibilityState: Hashable, Sendable {
    public var reduceMotion: Bool?
    public var reduceTransparency: Bool?
    public var increaseContrast: Bool?
    public var showBorders: Bool?
    public var textSize: TextSize?
    public var colorFilter: ColorFilter?
    public var screenReader: Bool?
    public init() {}
}

public enum AccessibilityChange: Hashable, Sendable {
    case reduceMotion(Bool)
    case reduceTransparency(Bool)
    case increaseContrast(Bool)
    case showBorders(Bool)
    case textSize(TextSize)
    case colorFilter(ColorFilter)
    case screenReader(Bool)
}

public protocol AccessibilityControl: Sendable {
    var supportedAccessibilityFeatures: Set<AccessibilityFeature> { get }
    /// Name of the platform's screen reader ("VoiceOver", "TalkBack").
    var screenReaderName: String { get }
    func accessibilityState() async throws -> AccessibilityState
    func applyAccessibility(_ change: AccessibilityChange) async throws
}

public struct BatteryStatus: Hashable, Sendable {
    public var level: Int
    public var isCharging: Bool
    public init(level: Int, isCharging: Bool) {
        self.level = level
        self.isCharging = isCharging
    }
}

public protocol BatterySimulation: Sendable {
    func battery() async throws -> BatteryStatus
    func setBattery(_ status: BatteryStatus) async throws
}

public struct Coordinate: Hashable, Sendable, Codable {
    public var latitude: Double
    public var longitude: Double
    public var altitude: Double?
    public init(latitude: Double, longitude: Double, altitude: Double? = nil) {
        self.latitude = latitude
        self.longitude = longitude
        self.altitude = altitude
    }
}

public protocol LocationSimulation: Sendable {
    /// Sets the simulated location; `nil` stops simulating where the platform allows it.
    func setLocation(_ coordinate: Coordinate?) async throws
}

public enum BiometricKind: String, Hashable, Sendable {
    case faceID, touchID, opticID, fingerprint
    public var title: String {
        switch self {
        case .faceID: "Face ID"
        case .touchID: "Touch ID"
        case .opticID: "Optic ID"
        case .fingerprint: "Fingerprint"
        }
    }
}

public protocol BiometricSimulation: Sendable {
    var biometricKind: BiometricKind { get }
    /// Simulates presenting a matching (enrolled) or non-matching biometric.
    func simulateBiometric(matching: Bool) async throws
}

public protocol ClipboardSync: Sendable {
    func clipboard() async throws -> String
    func setClipboard(_ text: String) async throws
}

public protocol AnimationSpeedControl: Sendable {
    func slowAnimations() async throws -> Bool
    func setSlowAnimations(_ enabled: Bool) async throws
}

public protocol MemoryWarningSimulation: Sendable {
    func simulateMemoryWarning() async throws
}

public protocol SoftwareKeyboardControl: Sendable {
    func toggleSoftwareKeyboard() async throws
}

public protocol ShakeSimulation: Sendable {
    func shake() async throws
}

// MARK: - Apps

public enum AppFilter: String, CaseIterable, Hashable, Sendable {
    case all, defaultApps, developer, hidden, removable

    public var title: String {
        switch self {
        case .all: "All Apps"
        case .defaultApps: "Default"
        case .developer: "Developer"
        case .hidden: "Hidden"
        case .removable: "Removable"
        }
    }
}

public struct AppInfo: Identifiable, Hashable, Sendable {
    /// Bundle identifier / package name.
    public var id: String
    public var name: String
    public var version: String?
    public var isSystem: Bool
    public var isDebuggable: Bool
    public var isHidden: Bool
    public var path: String?

    public init(id: String, name: String, version: String? = nil, isSystem: Bool, isDebuggable: Bool = false,
                isHidden: Bool = false, path: String? = nil) {
        self.id = id
        self.name = name
        self.version = version
        self.isSystem = isSystem
        self.isDebuggable = isDebuggable
        self.isHidden = isHidden
        self.path = path
    }

    public func matches(_ filter: AppFilter) -> Bool {
        switch filter {
        case .all: true
        case .defaultApps: isSystem
        case .developer: isDebuggable
        case .hidden: isHidden
        case .removable: !isSystem
        }
    }
}

public protocol AppManagement: Sendable {
    /// File extensions accepted by `install`.
    var installableFileExtensions: [String] { get }
    func listApps() async throws -> [AppInfo]
    func install(_ files: [URL]) async throws
    func uninstall(_ appID: String) async throws
    func launch(_ appID: String) async throws
    func terminate(_ appID: String) async throws
    func clearData(_ appID: String) async throws
    /// Downloads the app's data container to a local file and returns its URL.
    func downloadDataContainer(_ appID: String, to directory: URL) async throws -> URL
}

// MARK: - Reports, diagnostics, info, logs

public enum ReportCategory: String, CaseIterable, Hashable, Sendable {
    case crash, spin, diagnostic, log
    public var title: String {
        switch self {
        case .crash: "Crash Reports"
        case .spin: "Spin Reports"
        case .diagnostic: "Diagnostic Reports"
        case .log: "Log Reports"
        }
    }
}

public struct ReportItem: Identifiable, Hashable, Sendable {
    public var id: String
    public var category: ReportCategory
    public var title: String
    public var process: String?
    public var date: Date?
    public var byteCount: Int?
    public init(id: String, category: ReportCategory, title: String, process: String? = nil, date: Date? = nil,
                byteCount: Int? = nil) {
        self.id = id
        self.category = category
        self.title = title
        self.process = process
        self.date = date
        self.byteCount = byteCount
    }
}

public protocol ReportsProvider: Sendable {
    func reports(in category: ReportCategory) async throws -> [ReportItem]
    /// Writes the report to a local file and returns its URL.
    func fetchReport(_ report: ReportItem, to directory: URL) async throws -> URL
}

public protocol DiagnosticsCollection: Sendable {
    /// Name of the platform's diagnostic bundle ("sysdiagnose", "bug report").
    var diagnosticsName: String { get }
    func collectDiagnostics(into directory: URL, progress: @escaping @Sendable (String) -> Void) async throws -> URL
}

public protocol ShellAccess: Sendable {
    /// The command line that opens an interactive shell on the device.
    func shellCommandLine() async throws -> [String]
}

public struct InfoRow: Hashable, Sendable, Identifiable {
    public var label: String
    public var value: String
    public var id: String { label }
    public init(_ label: String, _ value: String) {
        self.label = label
        self.value = value
    }
}

public struct InfoSection: Hashable, Sendable, Identifiable {
    public var title: String
    public var rows: [InfoRow]
    public var id: String { title }
    public init(_ title: String, _ rows: [InfoRow]) {
        self.title = title
        self.rows = rows.filter { !$0.value.isEmpty }
    }
}

public protocol DeviceInfoProvider: Sendable {
    func deviceInfo() async throws -> [InfoSection]
}

public enum LogLevel: String, CaseIterable, Hashable, Sendable, Comparable {
    case verbose, debug, info, warning, error, fatal
    public static func < (lhs: LogLevel, rhs: LogLevel) -> Bool {
        allCases.firstIndex(of: lhs)! < allCases.firstIndex(of: rhs)!
    }
}

public struct LogEntry: Hashable, Sendable, Identifiable {
    public var id: UInt64
    public var date: String
    public var level: LogLevel
    public var tag: String
    public var pid: Int?
    public var message: String
    public init(id: UInt64, date: String, level: LogLevel, tag: String, pid: Int?, message: String) {
        self.id = id
        self.date = date
        self.level = level
        self.tag = tag
        self.pid = pid
        self.message = message
    }
}

public protocol LogStreaming: Sendable {
    func logStream() -> AsyncThrowingStream<LogEntry, Error>
}

public struct SnapshotInfo: Identifiable, Hashable, Sendable {
    public var id: String
    public var name: String
    public var date: Date?
    public var byteCount: Int?
    public init(id: String, name: String, date: Date? = nil, byteCount: Int? = nil) {
        self.id = id
        self.name = name
        self.date = date
        self.byteCount = byteCount
    }
}

public protocol SnapshotManagement: Sendable {
    func snapshots() async throws -> [SnapshotInfo]
    func saveSnapshot(named name: String) async throws
    func loadSnapshot(_ id: String) async throws
    func deleteSnapshot(_ id: String) async throws
}

// MARK: - Helpers

extension CGImage {
    /// Converts a pixel buffer to a CGImage (used for screenshots/recording of decoded video frames).
    public static func make(from buffer: CVPixelBuffer) -> CGImage? {
        CVPixelBufferLockBaseAddress(buffer, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(buffer, .readOnly) }
        let format = CVPixelBufferGetPixelFormatType(buffer)
        guard format == kCVPixelFormatType_32BGRA, let base = CVPixelBufferGetBaseAddress(buffer) else { return nil }
        let width = CVPixelBufferGetWidth(buffer)
        let height = CVPixelBufferGetHeight(buffer)
        let bytesPerRow = CVPixelBufferGetBytesPerRow(buffer)
        guard let context = CGContext(
            data: base, width: width, height: height, bitsPerComponent: 8, bytesPerRow: bytesPerRow,
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue
        ) else { return nil }
        return context.makeImage()
    }
}

/// A screen's outline: each corner's radius as a fraction of the screen's shorter side, and for a foldable, the edge
/// the hinge runs along.
public struct ScreenShape: Hashable, Sendable {
    /// Edges in clockwise order, so turning the picture a quarter turn clockwise adds one.
    public enum Edge: Int, Sendable, CaseIterable { case top, trailing, bottom, leading }

    public var topLeading: Double
    public var topTrailing: Double
    public var bottomTrailing: Double
    public var bottomLeading: Double
    public var hinge: Edge?

    public init(topLeading: Double, topTrailing: Double, bottomTrailing: Double, bottomLeading: Double,
                hinge: Edge? = nil) {
        self.topLeading = topLeading
        self.topTrailing = topTrailing
        self.bottomTrailing = bottomTrailing
        self.bottomLeading = bottomLeading
        self.hinge = hinge
    }

    public static func uniform(_ fraction: Double) -> ScreenShape {
        ScreenShape(topLeading: fraction, topTrailing: fraction, bottomTrailing: fraction, bottomLeading: fraction)
    }

    /// Corners clockwise from the top leading one.
    public var corners: [Double] { [topLeading, topTrailing, bottomTrailing, bottomLeading] }

    public var isUniform: Bool { hinge == nil && Set(corners).count == 1 }

    /// Whether a corner (index into `corners`) touches the hinge.
    public func isHingeCorner(_ index: Int) -> Bool {
        guard let hinge else { return false }
        // Edge n touches corners n and n + 1 (top: top leading and top trailing).
        let first = hinge.rawValue, second = (hinge.rawValue + 1) % 4
        return index == first || index == second
    }

    /// The shape after the picture turns `turns` quarter turns clockwise.
    public func turned(clockwise turns: Int) -> ScreenShape {
        let steps = ((turns % 4) + 4) % 4
        guard steps > 0 else { return self }
        let old = corners
        let new = (0..<4).map { old[($0 - steps + 4) % 4] }
        return ScreenShape(topLeading: new[0], topTrailing: new[1], bottomTrailing: new[2], bottomLeading: new[3],
                           hinge: hinge.map { Edge(rawValue: ($0.rawValue + steps) % 4)! })
    }

    /// Reads a shape from four corner radii (clockwise from top leading). A foldable's hinge side has two corners far
    /// tighter than the others; that edge becomes `hinge`.
    public static func from(corners: [Double], shortSide: Double) -> ScreenShape? {
        guard corners.count == 4, shortSide > 0 else { return nil }
        let fractions = corners.map { min(0.5, max(0, $0) / shortSide) }
        var shape = ScreenShape(topLeading: fractions[0], topTrailing: fractions[1], bottomTrailing: fractions[2],
                                bottomLeading: fractions[3])
        let largest = corners.max() ?? 0
        let tight = corners.indices.filter { corners[$0] < largest / 2 }
        if tight.count == 2, let edge = Edge.allCases.first(where: { shape.isEdge($0, corners: tight) }) {
            shape.hinge = edge
        }
        return shape
    }

    private func isEdge(_ edge: Edge, corners indices: [Int]) -> Bool {
        Set(indices) == [edge.rawValue, (edge.rawValue + 1) % 4]
    }
}

// MARK: - Links and the UI tree (used by dmctl)

/// Opens a URL on the device, as if it had been tapped: a web page in the browser, or a deep link into an app.
public protocol URLOpening: Sendable {
    func openURL(_ url: String) async throws
}

/// One element of the screen's UI tree. `frame` is in fractions of the screen as it looks now (0–1, top left
/// origin, rotation included), the same coordinates touch input takes.
public struct UIElement: Hashable, Sendable {
    public var role: String
    public var label: String
    public var identifier: String
    public var frame: CGRect
    public var isClickable: Bool
    public var isEnabled: Bool
    public var isFocused: Bool
    public var depth: Int

    public init(role: String, label: String, identifier: String, frame: CGRect, isClickable: Bool,
                isEnabled: Bool, isFocused: Bool, depth: Int) {
        self.role = role
        self.label = label
        self.identifier = identifier
        self.frame = frame
        self.isClickable = isClickable
        self.isEnabled = isEnabled
        self.isFocused = isFocused
        self.depth = depth
    }

    public var center: CGPoint { CGPoint(x: frame.midX, y: frame.midY) }
}

/// Reads the elements on screen (Android's UI Automator hierarchy), so automation can target them by label
/// instead of by measuring screenshots.
public protocol UIHierarchyInspection: Sendable {
    func uiElements() async throws -> [UIElement]
}
