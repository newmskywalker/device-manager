import AppKit
import CoreGraphics
import Foundation
import DeviceManagerCore
import Synchronization

/// A fake device that keeps simulated state in memory and draws it on its screen.
final class FakeSession: DeviceSession, @unchecked Sendable {
    struct State {
        var appearance: Appearance = .light
        var accessibility: AccessibilityState = {
            var state = AccessibilityState()
            state.reduceMotion = false
            state.reduceTransparency = false
            state.increaseContrast = false
            state.showBorders = false
            state.textSize = .default
            state.colorFilter = ColorFilter.none
            state.screenReader = false
            return state
        }()
        var battery = BatteryStatus(level: 100, isCharging: false)
        var location: Coordinate?
        var orientation: DeviceOrientation = .portrait
        var slowAnimations = false
        var clipboard = ""
        var touches: [TouchContact] = []
        var lastEvent = "Ready"
        var keyboardVisible = false
        var apps: [AppInfo] = [
            AppInfo(id: "com.demo.settings", name: "Settings", version: "1.0", isSystem: true),
            AppInfo(id: "com.demo.camera", name: "Camera", version: "1.0", isSystem: true),
            AppInfo(id: "com.example.todo", name: "Todo", version: "2.3", isSystem: false, isDebuggable: true),
            AppInfo(id: "com.example.weather", name: "Weather", version: "5.1", isSystem: false),
        ]
        var snapshots: [SnapshotInfo] = [SnapshotInfo(id: "default", name: "Quick Boot", date: .now)]
    }

    let deviceID: DeviceID
    private let size: CGSizeValue
    private let state = Mutex(State())
    private let changes = Broadcaster<Int>(initial: 0)
    private let version = Atomic<Int>(0)
    private let name: Mutex<String>
    weak var platform: FakePlatform?

    init(id: DeviceID, name: String, size: CGSizeValue) {
        self.deviceID = id
        self.size = size
        self.name = Mutex(name)
    }

    private func mutate(_ event: String, _ body: (inout State) -> Void) {
        state.withLock {
            body(&$0)
            $0.lastEvent = event
        }
        changes.send(version.add(1, ordering: .relaxed).newValue)
    }

    // MARK: Rendering

    func render() -> CGImage? {
        let state = state.withLock { $0 }
        let portrait = !state.orientation.isLandscape
        let width = Int(portrait ? size.width : size.height) / 3
        let height = Int(portrait ? size.height : size.width) / 3
        guard let context = CGContext(
            data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
            space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else { return nil }
        let dark = state.appearance == .dark
        let top = dark ? CGColor(red: 0.08, green: 0.1, blue: 0.2, alpha: 1) : CGColor(red: 0.55, green: 0.75, blue: 1, alpha: 1)
        let bottom = dark ? CGColor(red: 0.02, green: 0.02, blue: 0.05, alpha: 1) : CGColor(red: 0.95, green: 0.85, blue: 1, alpha: 1)
        if let gradient = CGGradient(colorsSpace: nil, colors: [top, bottom] as CFArray, locations: [0, 1]) {
            context.drawLinearGradient(gradient, start: CGPoint(x: 0, y: height), end: .zero, options: [])
        }
        let ink: NSColor = dark ? .white : .black
        let scale = state.accessibility.textSize.map { 0.8 + Double($0.rawValue) * 0.08 } ?? 1
        let now = Date.now.formatted(date: .omitted, time: .standard)
        var lines = [
            (name.withLock { $0 }, 28.0),
            (now, 44.0),
            ("Battery \(state.battery.level)%\(state.battery.isCharging ? " ⚡︎" : "")", 16.0),
            ("Appearance: \(state.appearance.title)", 16.0),
            ("Orientation: \(state.orientation.title)", 16.0),
            ("Text size: \(state.accessibility.textSize?.title ?? "-")", 16.0),
            ("Color filter: \(state.accessibility.colorFilter?.title ?? "-")", 16.0),
            ("Last event: \(state.lastEvent)", 14.0),
        ]
        if let location = state.location {
            lines.append((String(format: "📍 %.4f, %.4f", location.latitude, location.longitude), 16))
        }
        if state.keyboardVisible { lines.append(("⌨︎ Keyboard visible", 16)) }
        var y = Double(height) - 60
        for (text, fontSize) in lines {
            let attributed = NSAttributedString(string: text, attributes: [
                .font: NSFont.systemFont(ofSize: fontSize * scale, weight: fontSize > 20 ? .semibold : .regular),
                .foregroundColor: ink,
            ])
            let line = CTLineCreateWithAttributedString(attributed)
            let bounds = CTLineGetBoundsWithOptions(line, [])
            context.textPosition = CGPoint(x: (Double(width) - bounds.width) / 2, y: y)
            CTLineDraw(line, context)
            y -= fontSize * scale * 1.8
        }
        context.setFillColor(CGColor(red: 1, green: 0.3, blue: 0.3, alpha: 0.7))
        for touch in state.touches {
            let point = CGPoint(x: touch.x * Double(width), y: (1 - touch.y) * Double(height))
            context.fillEllipse(in: CGRect(x: point.x - 18, y: point.y - 18, width: 36, height: 36))
        }
        if state.accessibility.showBorders == true {
            context.setStrokeColor(CGColor(red: 1, green: 0, blue: 1, alpha: 1))
            context.stroke(CGRect(x: 8, y: 8, width: width - 16, height: height - 16), width: 2)
        }
        return context.makeImage()
    }
}

// MARK: - Capabilities

extension FakeSession: LifecycleControl {
    func start() async throws {
        platform?.setState(.booting, for: deviceID)
        try await Task.sleep(for: platform?.bootDuration ?? .zero)
        platform?.setState(.booted, for: deviceID)
    }

    func shutdown(force: Bool) async throws {
        platform?.setState(.shuttingDown, for: deviceID)
        try await Task.sleep(for: .milliseconds(force ? 50 : 300))
        platform?.setState(.shutdown, for: deviceID)
    }

    func restart() async throws {
        try await shutdown(force: false)
        try await start()
    }

    func resetContentAndSettings() async throws { mutate("Reset") { $0 = State() } }

    func rename(to name: String) async throws {
        self.name.withLock { $0 = name }
        platform?.rename(deviceID, to: name)
    }

    func remove() async throws { platform?.remove(deviceID) }
}

extension FakeSession: DisplayStreaming {
    func displayFrames() -> AsyncThrowingStream<DisplayFrame, Error> {
        let changes = changes.stream()
        return AsyncThrowingStream { continuation in
            let task = Task {
                var sequence: UInt64 = 0
                // Re-render on every state change and once a second for the clock.
                let ticker = Task {
                    while !Task.isCancelled {
                        try? await Task.sleep(for: .seconds(1))
                        self.changes.send(self.version.load(ordering: .relaxed))
                    }
                }
                defer { ticker.cancel() }
                for await _ in changes {
                    guard let image = render() else { continue }
                    sequence += 1
                    continuation.yield(DisplayFrame(image: image, sequence: sequence))
                }
                continuation.finish()
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }
}

extension FakeSession: TouchInput, ScrollInput, KeyInput, HardwareButtons {
    func sendTouches(_ contacts: [TouchContact], phase: TouchPhase) async throws {
        mutate(phase == .ended ? "Touch ended" : "Touch \(contacts.count)") {
            $0.touches = phase == .ended ? [] : contacts
        }
    }

    func sendScroll(dx: Double, dy: Double, x: Double, y: Double) async throws {
        mutate(String(format: "Scroll %.0f, %.0f", dx, dy)) { _ in }
    }

    func sendKey(_ key: KeyPress) async throws {
        if key.isDown { mutate("Key \(key.characters.isEmpty ? "#\(key.macKeyCode)" : key.characters)") { _ in } }
    }

    func sendText(_ text: String) async throws { mutate("Typed \(text)") { _ in } }

    var supportedButtons: Set<HardwareButton> {
        [.home, .back, .appSwitch, .power, .volumeUp, .volumeDown, .assistant]
    }

    func press(_ button: HardwareButton) async throws { mutate("Pressed \(button.title)") { _ in } }
}

extension FakeSession: OrientationControl, AppearanceControl, AccessibilityControl {
    func orientation() async throws -> DeviceOrientation { state.withLock { $0.orientation } }
    func setOrientation(_ orientation: DeviceOrientation) async throws {
        mutate("Rotated") { $0.orientation = orientation }
    }

    func appearance() async throws -> Appearance { state.withLock { $0.appearance } }
    func setAppearance(_ appearance: Appearance) async throws {
        mutate("Appearance") { $0.appearance = appearance }
    }

    var supportedAccessibilityFeatures: Set<AccessibilityFeature> { Set(AccessibilityFeature.allCases) }
    var screenReaderName: String { "Screen Reader" }
    func accessibilityState() async throws -> AccessibilityState { state.withLock { $0.accessibility } }
    func applyAccessibility(_ change: AccessibilityChange) async throws {
        mutate("Accessibility") {
            switch change {
            case .reduceMotion(let v): $0.accessibility.reduceMotion = v
            case .reduceTransparency(let v): $0.accessibility.reduceTransparency = v
            case .increaseContrast(let v): $0.accessibility.increaseContrast = v
            case .showBorders(let v): $0.accessibility.showBorders = v
            case .textSize(let v): $0.accessibility.textSize = v
            case .colorFilter(let v): $0.accessibility.colorFilter = v
            case .screenReader(let v): $0.accessibility.screenReader = v
            }
        }
    }
}

extension FakeSession: BatterySimulation, LocationSimulation, BiometricSimulation, ClipboardSync {
    func battery() async throws -> BatteryStatus { state.withLock { $0.battery } }
    func setBattery(_ status: BatteryStatus) async throws { mutate("Battery") { $0.battery = status } }
    func setLocation(_ coordinate: Coordinate?) async throws { mutate("Location") { $0.location = coordinate } }
    var biometricKind: BiometricKind { .fingerprint }
    func simulateBiometric(matching: Bool) async throws {
        mutate(matching ? "Biometric match" : "Biometric non-match") { _ in }
    }
    func clipboard() async throws -> String { state.withLock { $0.clipboard } }
    func setClipboard(_ text: String) async throws { mutate("Clipboard") { $0.clipboard = text } }
}

extension FakeSession: AnimationSpeedControl, MemoryWarningSimulation, SoftwareKeyboardControl, ShakeSimulation {
    func slowAnimations() async throws -> Bool { state.withLock { $0.slowAnimations } }
    func setSlowAnimations(_ enabled: Bool) async throws { mutate("Slow animations") { $0.slowAnimations = enabled } }
    func simulateMemoryWarning() async throws { mutate("Memory warning") { _ in } }
    func toggleSoftwareKeyboard() async throws { mutate("Keyboard") { $0.keyboardVisible.toggle() } }
    func shake() async throws { mutate("Shake") { _ in } }
}

extension FakeSession: AppManagement {
    var installableFileExtensions: [String] { ["app", "zip"] }
    func listApps() async throws -> [AppInfo] { state.withLock { $0.apps } }
    func install(_ files: [URL]) async throws {
        mutate("Installed") { state in
            for file in files {
                let id = "com.local." + file.deletingPathExtension().lastPathComponent.lowercased()
                state.apps.append(AppInfo(id: id, name: file.deletingPathExtension().lastPathComponent, isSystem: false))
            }
        }
    }
    func uninstall(_ appID: String) async throws { mutate("Uninstalled") { $0.apps.removeAll { $0.id == appID } } }
    func launch(_ appID: String) async throws { mutate("Launched \(appID)") { _ in } }
    func terminate(_ appID: String) async throws { mutate("Stopped \(appID)") { _ in } }
    func clearData(_ appID: String) async throws { mutate("Cleared \(appID)") { _ in } }
    func downloadDataContainer(_ appID: String, to directory: URL) async throws -> URL {
        let url = directory.appendingPathComponent("\(appID).txt")
        try Data("Demo data container for \(appID)\n".utf8).write(to: url)
        return url
    }
}

extension FakeSession: ReportsProvider, DiagnosticsCollection, DeviceInfoProvider, ShellAccess, LogStreaming,
    SnapshotManagement {
    func reports(in category: ReportCategory) async throws -> [ReportItem] {
        guard category == .crash else { return [] }
        return [ReportItem(id: "crash-1", category: .crash, title: "Todo crashed", process: "com.example.todo",
                           date: .now.addingTimeInterval(-3600), byteCount: 812)]
    }

    func fetchReport(_ report: ReportItem, to directory: URL) async throws -> URL {
        let url = directory.appendingPathComponent("\(report.id).txt")
        try Data("Demo crash report\n".utf8).write(to: url)
        return url
    }

    var diagnosticsName: String { "diagnostics bundle" }
    func collectDiagnostics(into directory: URL, progress: @escaping @Sendable (String) -> Void) async throws -> URL {
        for step in ["Collecting logs…", "Collecting state…", "Compressing…"] {
            progress(step)
            try await Task.sleep(for: .milliseconds(200))
        }
        let url = directory.appendingPathComponent("demo-diagnostics.txt")
        try Data("Demo diagnostics\n".utf8).write(to: url)
        return url
    }

    func deviceInfo() async throws -> [InfoSection] {
        [
            InfoSection("Essential Properties", [
                InfoRow("Name", name.withLock { $0 }), InfoRow("Model", "Demo"), InfoRow("Identifier", deviceID.local),
            ]),
            InfoSection("Displays", [InfoRow("Resolution", "\(Int(size.width)) × \(Int(size.height))")]),
        ]
    }

    func shellCommandLine() async throws -> [String] { ["/bin/zsh", "-c", "echo 'Demo device shell'; exec zsh"] }

    func logStream() -> AsyncThrowingStream<LogEntry, Error> {
        AsyncThrowingStream { continuation in
            let task = Task {
                var id: UInt64 = 0
                let levels: [LogLevel] = [.info, .debug, .warning, .error, .verbose]
                while !Task.isCancelled {
                    id += 1
                    continuation.yield(LogEntry(
                        id: id, date: Date.now.formatted(date: .omitted, time: .standard),
                        level: levels[Int(id) % levels.count], tag: "Demo", pid: 1234, message: "Log line \(id)"))
                    try? await Task.sleep(for: .milliseconds(500))
                }
                continuation.finish()
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }

    func snapshots() async throws -> [SnapshotInfo] { state.withLock { $0.snapshots } }
    func saveSnapshot(named name: String) async throws {
        mutate("Saved snapshot") { $0.snapshots.append(SnapshotInfo(id: UUID().uuidString, name: name, date: .now)) }
    }
    func loadSnapshot(_ id: String) async throws { mutate("Loaded snapshot") { _ in } }
    func deleteSnapshot(_ id: String) async throws { mutate("Deleted snapshot") { $0.snapshots.removeAll { $0.id == id } } }
}
