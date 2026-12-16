import CoreGraphics
import Foundation
import DeviceManagerCore
import ImageIO
import Synchronization

/// One Android device (an AVD or an adb serial). Resolves the live emulator connection on each call,
/// so the session survives restarts.
public final class AndroidSession: DeviceSession {
    public let deviceID: DeviceID
    unowned let platform: AndroidPlatform
    let isVirtual: Bool
    let key: String
    /// Rotation of the most recent frame, in 90° counter-clockwise steps.
    let frameQuarterTurns = Atomic<Int>(0)
    /// The scrcpy stream showing the screen right now, which also carries input.
    let scrcpy = Mutex<ScrcpyConnection?>(nil)
    private let logCounter = Atomic<UInt64>(0)

    init(deviceID: DeviceID, platform: AndroidPlatform) {
        self.deviceID = deviceID
        self.platform = platform
        isVirtual = deviceID.local.hasPrefix("avd:")
        key = AndroidPlatform.avdName(deviceID)
    }

    var adb: ADBClient { get throws { try platform.adb() } }

    var serial: String {
        get throws {
            if isVirtual {
                guard let emulator = platform.emulator(forAVD: key) else {
                    throw DeviceManagerError("The device isn't running.")
                }
                return emulator.serial
            }
            return key
        }
    }

    var emulator: EmulatorConnection {
        get throws {
            guard isVirtual else { throw DeviceManagerError.unsupported("This feature") }
            return try platform.connection(forAVD: key)
        }
    }

    var displaySize: CGSizeValue? {
        if let serial = try? serial, let size = platform.props(serial: serial)?.displaySize { return size }
        return isVirtual ? platform.avd(named: key)?.displaySize : nil
    }

    /// Emulator keyboard events are only delivered when the AVD has a hardware keyboard.
    var usesEmulatorKeyboard: Bool {
        isVirtual && platform.avd(named: key)?.config["hw.keyboard"]?.lowercased() == "yes"
    }

    @discardableResult
    func sh(_ command: String) async throws -> String { try await adb.run(try serial, command) }

    /// Physical devices stream through scrcpy (hardware H.264 and a socket for input). Emulators have their own gRPC
    /// stream; `DEVICE_MANAGER_SCRCPY=1` sends them through scrcpy too, to test it without a phone.
    var usesScrcpy: Bool {
        !isVirtual || ProcessInfo.processInfo.environment["DEVICE_MANAGER_SCRCPY"] == "1"
    }

    /// The open scrcpy connection, if input can go through it.
    var activeScrcpy: ScrcpyConnection? { scrcpy.withLock { $0 } }
}

// MARK: - Lifecycle

extension AndroidSession: LifecycleControl {
    public func start() async throws {
        guard isVirtual else { throw DeviceManagerError.unsupported("Starting a physical device") }
        try await platform.startAVD(key)
    }

    public func shutdown(force: Bool) async throws {
        guard isVirtual else { throw DeviceManagerError.unsupported("Shutting down a physical device") }
        try await platform.stopAVD(key, force: force)
    }

    public func restart() async throws {
        try await adb.cli(["-s", try serial, "reboot"])
    }

    public func resetContentAndSettings() async throws {
        guard isVirtual else { throw DeviceManagerError.unsupported("Resetting a physical device") }
        try await platform.wipeAVD(key)
    }

    public func rename(to name: String) async throws {
        if isVirtual {
            try platform.renameAVD(key, to: name)
        } else {
            try await sh("settings put global device_name \(AndroidParsing.shellQuote(name))")
        }
    }

    public func remove() async throws {
        if isVirtual { try await platform.deleteAVD(key) } else { try await platform.forgetNetworkDevice(key) }
    }
}

// MARK: - Display & input

extension AndroidSession: DisplayStreaming {
    public func displayFrames() -> AsyncThrowingStream<DisplayFrame, Error> {
        if usesScrcpy { return scrcpyFrames() }
        if isVirtual {
            do {
                let connection = try emulator
                let width = UInt32(displaySize.map { max($0.width, $0.height) } ?? 1600)
                // Track the frame rotation so touches can be mapped back to the natural orientation.
                return AsyncThrowingStream { continuation in
                    let task = Task {
                        do {
                            for try await frame in connection.frames(maxWidth: width, onRotation: { [weak self] in
                                self?.frameQuarterTurns.store($0, ordering: .relaxed)
                            }) {
                                continuation.yield(frame)
                            }
                            continuation.finish()
                        } catch {
                            continuation.finish(throwing: error)
                        }
                    }
                    continuation.onTermination = { _ in task.cancel() }
                }
            } catch {
                return AsyncThrowingStream { $0.finish(throwing: error) }
            }
        }
        return screencapFrames()
    }

    /// Streams through scrcpy. If it can't start (no bundled server, or a device it doesn't support), physical devices
    /// fall back to polling `screencap`.
    private func scrcpyFrames() -> AsyncThrowingStream<DisplayFrame, Error> {
        AsyncThrowingStream(bufferingPolicy: .bufferingNewest(1)) { continuation in
            let task = Task { [weak self] in
                guard let self else { return continuation.finish() }
                let connection: ScrcpyConnection
                do {
                    guard let server = ScrcpyServer.locate() else {
                        throw DeviceManagerError("scrcpy's server isn't bundled with this build.")
                    }
                    connection = try await ScrcpyConnection.start(adb: try adb, serial: try serial, server: server)
                } catch {
                    scrcpyLog.error("scrcpy didn't start: \(String(describing: error), privacy: .public)")
                    if isVirtual { return continuation.finish(throwing: error) }
                    do {
                        for try await frame in screencapFrames() { continuation.yield(frame) }
                        continuation.finish()
                    } catch {
                        continuation.finish(throwing: error)
                    }
                    return
                }
                scrcpy.withLock { $0 = connection }
                defer { scrcpy.withLock { if $0 === connection { $0 = nil } } }
                do {
                    for try await frame in connection.frames() { continuation.yield(frame) }
                    continuation.finish()
                } catch {
                    continuation.finish(throwing: error)
                }
                connection.close()
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }

    /// Polls `screencap` a few times a second: the fallback when scrcpy can't run.
    private func screencapFrames() -> AsyncThrowingStream<DisplayFrame, Error> {
        AsyncThrowingStream(bufferingPolicy: .bufferingNewest(1)) { continuation in
            let task = Task {
                var sequence: UInt64 = 0
                do {
                    while !Task.isCancelled {
                        let png = try await adb.exec(try serial, "screencap -p")
                        if let source = CGImageSourceCreateWithData(png as CFData, nil),
                           let image = CGImageSourceCreateImageAtIndex(source, 0, nil) {
                            sequence += 1
                            continuation.yield(DisplayFrame(image: image, sequence: sequence))
                        }
                    }
                    continuation.finish()
                } catch {
                    continuation.finish(throwing: error)
                }
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }
}

extension AndroidSession: TouchInput {
    public func sendTouches(_ contacts: [TouchContact], phase: TouchPhase) async throws {
        if let connection = activeScrcpy {
            let action: ScrcpyProtocol.Action = switch phase {
            case .began: .down
            case .moved: .move
            case .ended: .up
            }
            try await connection.sendTouches(contacts, action: action)
            return
        }
        guard let size = displaySize else { return }
        let turns = frameQuarterTurns.load(ordering: .relaxed)
        if isVirtual {
            let points = contacts.map { contact in
                let p = AndroidParsing.naturalPoint(x: contact.x, y: contact.y, quarterTurns: turns)
                return (id: Int32(contact.id), x: Int32(p.x * size.width), y: Int32(p.y * size.height),
                        down: phase != .ended)
            }
            try await emulator.sendTouches(points)
        } else {
            // `input` works in the current orientation's coordinates.
            guard let contact = contacts.first else { return }
            let landscape = turns % 2 == 1
            let w = landscape ? size.height : size.width
            let h = landscape ? size.width : size.height
            let x = Int(contact.x * w), y = Int(contact.y * h)
            switch phase {
            case .began: try await sh("input motionevent DOWN \(x) \(y)")
            case .moved: try await sh("input motionevent MOVE \(x) \(y)")
            case .ended: try await sh("input motionevent UP \(x) \(y)")
            }
        }
    }
}

extension AndroidSession: ScrollInput {
    public func sendScroll(dx: Double, dy: Double, x: Double, y: Double) async throws {
        if let connection = activeScrcpy {
            try await connection.sendScroll(dx: dx, dy: dy, x: x, y: y)
        } else if isVirtual, let size = displaySize {
            let turns = frameQuarterTurns.load(ordering: .relaxed)
            let p = AndroidParsing.naturalPoint(x: x, y: y, quarterTurns: turns)
            try await emulator.sendMouseMove(x: Int32(p.x * size.width), y: Int32(p.y * size.height))
            try await emulator.sendMouseWheel(dx: Int32((dx * 120).rounded()), dy: Int32((dy * 120).rounded()))
        } else {
            try await sh("input scroll --axis VSCROLL,\(dy) --axis HSCROLL,\(-dx)")
        }
    }
}

extension AndroidSession: KeyInput {
    public func sendKey(_ key: KeyPress) async throws {
        if usesEmulatorKeyboard {
            try await emulator.sendMacKey(code: Int32(key.macKeyCode), down: key.isDown)
            return
        }
        if let connection = activeScrcpy, let code = AndroidParsing.androidKeyCode(forMacKeyCode: key.macKeyCode) {
            try await connection.send(ScrcpyProtocol.key(key.isDown ? .down : .up, keyCode: code))
            return
        }
        guard key.isDown else { return }
        if let code = AndroidParsing.androidKeyCode(forMacKeyCode: key.macKeyCode) {
            try await sh("input keyevent \(code)")
        } else if !key.characters.isEmpty, !key.modifiers.contains(.command) {
            try await sendText(key.characters)
        }
    }

    public func sendText(_ text: String) async throws {
        if usesEmulatorKeyboard {
            try await emulator.sendText(text)
        } else if let connection = activeScrcpy {
            try await connection.sendText(text)
        } else {
            let escaped = text.replacingOccurrences(of: " ", with: "%s")
            try await sh("input text \(AndroidParsing.shellQuote(escaped))")
        }
    }
}

extension AndroidSession: HardwareButtons {
    public var supportedButtons: Set<HardwareButton> {
        let form = isVirtual ? platform.avd(named: key)?.formFactor ?? .phone : .phone
        var buttons: Set<HardwareButton> = [.home, .back, .appSwitch, .power, .volumeUp, .volumeDown, .assistant]
        if form == .tv { buttons.formUnion([.dpadUp, .dpadDown, .dpadLeft, .dpadRight, .dpadCenter, .playPause]) }
        if form == .watch { buttons.remove(.appSwitch) }
        return buttons
    }

    public func press(_ button: HardwareButton) async throws {
        let (w3c, keycode): (String, Int) = switch button {
        case .home: ("GoHome", 3)
        case .back: ("GoBack", 4)
        case .appSwitch: ("AppSwitch", 187)
        case .power: ("Power", 26)
        case .volumeUp: ("AudioVolumeUp", 24)
        case .volumeDown: ("AudioVolumeDown", 25)
        case .assistant: ("LaunchAssistant", 219)
        case .dpadUp: ("ArrowUp", 19)
        case .dpadDown: ("ArrowDown", 20)
        case .dpadLeft: ("ArrowLeft", 21)
        case .dpadRight: ("ArrowRight", 22)
        case .dpadCenter: ("Enter", 23)
        case .playPause: ("MediaPlayPause", 85)
        case .menu: ("ContextMenu", 82)
        }
        // The emulator's keyboard has no key for Assistant or Menu, so those go as key events.
        if usesEmulatorKeyboard, button != .assistant, button != .menu {
            try await emulator.pressKey(w3c)
        } else if let connection = activeScrcpy {
            try await connection.pressKey(keycode)
        } else {
            try await sh("input keyevent \(keycode)")
        }
    }
}

extension AndroidSession: OrientationControl {
    static func degrees(_ orientation: DeviceOrientation) -> Float {
        switch orientation {
        case .portrait: 0
        case .landscapeLeft: 90
        case .portraitUpsideDown: 180
        case .landscapeRight: -90
        }
    }

    public func orientation() async throws -> DeviceOrientation {
        if isVirtual {
            let z = try await emulator.rotationZ()
            switch ((Int(z.rounded()) % 360) + 360) % 360 {
            case 45..<135: return .landscapeLeft
            case 135..<225: return .portraitUpsideDown
            case 225..<315: return .landscapeRight
            default: return .portrait
            }
        }
        let value = try await sh("settings get system user_rotation").trimmingCharacters(in: .whitespacesAndNewlines)
        return [.portrait, .landscapeLeft, .portraitUpsideDown, .landscapeRight][Int(value).map { $0 % 4 } ?? 0]
    }

    public func setOrientation(_ orientation: DeviceOrientation) async throws {
        if isVirtual {
            try await emulator.setRotation(z: Self.degrees(orientation))
        } else {
            let index = [DeviceOrientation.portrait, .landscapeLeft, .portraitUpsideDown, .landscapeRight]
                .firstIndex(of: orientation) ?? 0
            try await sh("settings put system accelerometer_rotation 0 && settings put system user_rotation \(index)")
        }
    }
}

// MARK: - Settings

extension AndroidSession: AppearanceControl {
    public func appearance() async throws -> Appearance {
        let output = try await sh("cmd uimode night").lowercased()
        if output.contains("auto") || output.contains("custom") { return .automatic }
        return output.contains("yes") ? .dark : .light
    }

    public func setAppearance(_ appearance: Appearance) async throws {
        let value = switch appearance {
        case .light: "no"
        case .dark: "yes"
        case .automatic: "auto"
        }
        try await sh("cmd uimode night \(value)")
    }
}

extension AndroidSession: AccessibilityControl {
    public var supportedAccessibilityFeatures: Set<AccessibilityFeature> {
        [.reduceMotion, .reduceTransparency, .increaseContrast, .showBorders, .textSize, .colorFilter, .screenReader]
    }

    static let talkBackService = "com.google.android.marvin.talkback/com.google.android.marvin.talkback.TalkBackService"

    /// Enabled accessibility services, as stored in secure settings (colon-separated).
    private func enabledServices() async throws -> [String] {
        let value = try await sh("settings get secure enabled_accessibility_services")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return value == "null" ? [] : value.split(separator: ":").map(String.init).filter { !$0.isEmpty }
    }

    private static func isTalkBack(_ component: String) -> Bool {
        component.hasPrefix("com.google.android.marvin.talkback/")
    }

    private func setTalkBack(_ on: Bool) async throws {
        if on {
            let installed = try await sh("pm path com.google.android.marvin.talkback || true")
            guard installed.contains("package:") else {
                throw DeviceManagerError("TalkBack isn't installed on this device.",
                                  recovery: "Use a system image with Google APIs or Google Play, or install TalkBack.")
            }
        }
        var services = try await enabledServices().filter { !Self.isTalkBack($0) }
        if on { services.append(Self.talkBackService) }
        let list = services.isEmpty ? "''" : AndroidParsing.shellQuote(services.joined(separator: ":"))
        try await sh("settings put secure enabled_accessibility_services \(list)"
            + " && settings put secure accessibility_enabled \(services.isEmpty ? 0 : 1)")
    }

    public var screenReaderName: String { "TalkBack" }

    public func accessibilityState() async throws -> AccessibilityState {
        let script = [
            "settings get global animator_duration_scale", "settings get global disable_window_blurs",
            "settings get secure high_text_contrast_enabled", "getprop debug.layout",
            "settings get system font_scale", "settings get secure accessibility_display_daltonizer_enabled",
            "settings get secure accessibility_display_daltonizer",
        ].joined(separator: "; echo '|'; ")
        let parts = try await sh(script).components(separatedBy: "|")
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
        func value(_ index: Int) -> String { index < parts.count ? parts[index] : "" }
        var state = AccessibilityState()
        state.reduceMotion = Double(value(0)) == 0
        state.reduceTransparency = value(1) == "1"
        state.increaseContrast = value(2) == "1"
        state.showBorders = value(3) == "true"
        state.textSize = AndroidParsing.textSize(forFontScale: Double(value(4)) ?? 1)
        state.colorFilter = AndroidParsing.colorFilter(enabled: value(5) == "1", value: Int(value(6)))
        state.screenReader = (try? await enabledServices())?.contains(where: Self.isTalkBack) ?? false
        return state
    }

    public func applyAccessibility(_ change: AccessibilityChange) async throws {
        switch change {
        case .reduceMotion(let on):
            let scale = on ? "0" : "1"
            try await sh(["window_animation_scale", "transition_animation_scale", "animator_duration_scale"]
                .map { "settings put global \($0) \(scale)" }.joined(separator: " && "))
        case .reduceTransparency(let on):
            try await sh("settings put global disable_window_blurs \(on ? 1 : 0)")
        case .increaseContrast(let on):
            try await sh("settings put secure high_text_contrast_enabled \(on ? 1 : 0)")
        case .showBorders(let on):
            // Refresh running apps so the property takes effect (SYSPROPS_TRANSACTION).
            try await sh("setprop debug.layout \(on) && (service call activity 1599295570 > /dev/null 2>&1; true)")
        case .textSize(let size):
            try await sh("settings put system font_scale \(AndroidParsing.fontScales[size] ?? 1)")
        case .colorFilter(let filter):
            if filter == .none {
                try await sh("settings put secure accessibility_display_daltonizer_enabled 0")
            } else {
                try await sh("settings put secure accessibility_display_daltonizer \(AndroidParsing.daltonizerValue(filter))"
                    + " && settings put secure accessibility_display_daltonizer_enabled 1")
            }
        case .screenReader(let on):
            try await setTalkBack(on)
        }
    }
}

extension AndroidSession: BatterySimulation {
    public func battery() async throws -> BatteryStatus {
        if isVirtual {
            let state = try await emulator.battery()
            return BatteryStatus(level: Int(state.chargeLevel), isCharging: state.charger != .none)
        }
        guard let status = AndroidParsing.battery(try await sh("dumpsys battery")) else {
            throw DeviceManagerError("Couldn't read the battery state.")
        }
        return status
    }

    public func setBattery(_ status: BatteryStatus) async throws {
        if isVirtual {
            try await emulator.setBattery(level: status.level, charging: status.isCharging)
        } else {
            try await sh("dumpsys battery set level \(status.level) && dumpsys battery set ac \(status.isCharging ? 1 : 0)")
        }
    }
}

extension AndroidSession: LocationSimulation {
    public func setLocation(_ coordinate: Coordinate?) async throws {
        guard let coordinate else { return }  // The emulator always reports a position; "None" keeps the last one.
        try await emulator.setGps(coordinate)
    }
}

extension AndroidSession: BiometricSimulation {
    public var biometricKind: BiometricKind { .fingerprint }

    public func simulateBiometric(matching: Bool) async throws {
        // Finger 1 is the one enrolled through Settings › Security; an unenrolled id doesn't match.
        try await emulator.fingerprint(touchId: matching ? 1 : 42)
    }
}

extension AndroidSession: ClipboardSync {
    public func clipboard() async throws -> String { try await emulator.clipboard() }
    public func setClipboard(_ text: String) async throws { try await emulator.setClipboard(text) }
}

extension AndroidSession: AnimationSpeedControl {
    public func slowAnimations() async throws -> Bool {
        (Double(try await sh("settings get global animator_duration_scale")
            .trimmingCharacters(in: .whitespacesAndNewlines)) ?? 1) > 1
    }

    public func setSlowAnimations(_ enabled: Bool) async throws {
        let scale = enabled ? "5" : "1"
        try await sh(["window_animation_scale", "transition_animation_scale", "animator_duration_scale"]
            .map { "settings put global \($0) \(scale)" }.joined(separator: " && "))
    }
}

extension AndroidSession: MemoryWarningSimulation {
    public func simulateMemoryWarning() async throws {
        guard let package = try await foregroundPackage() else {
            throw DeviceManagerError("No app is in the foreground.")
        }
        do {
            try await sh("am send-trim-memory \(package) RUNNING_CRITICAL")
        } catch let error as DeviceManagerError where (error.recovery ?? "").contains("higher trim level") {
            throw DeviceManagerError("\(package) has already received a memory warning.",
                              recovery: "Android sends each memory warning to a running app only once. "
                                  + "Force stop and relaunch the app to send another.")
        }
    }

    func foregroundPackage() async throws -> String? {
        let output = try await sh("dumpsys activity activities | grep -E 'topResumedActivity|mResumedActivity' | head -1")
        guard let match = output.firstMatch(of: /\s([a-zA-Z0-9_.]+)\/[a-zA-Z0-9_.$]+/) else { return nil }
        return String(match.1)
    }
}

extension AndroidSession: SoftwareKeyboardControl {
    public func toggleSoftwareKeyboard() async throws {
        let current = try await sh("settings get secure show_ime_with_hard_keyboard")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        try await sh("settings put secure show_ime_with_hard_keyboard \(current == "1" ? 0 : 1)")
    }
}

extension AndroidSession: ShakeSimulation {
    public func shake() async throws { try await emulator.shake() }
}

// MARK: - Apps

extension AndroidSession: AppManagement {
    public var installableFileExtensions: [String] { ["apk"] }

    public func listApps() async throws -> [AppInfo] {
        async let all = sh("pm list packages -f")
        async let system = sh("pm list packages -s")
        async let launchable = sh("cmd package query-activities --brief -a android.intent.action.MAIN "
            + "-c android.intent.category.LAUNCHER")
        async let versions = sh("dumpsys package packages | grep -E '^  Package \\[|versionName='")
        let systemIDs = Set(AndroidParsing.packages(try await system).map(\.id))
        let launcherIDs = Set((try await launchable).split(whereSeparator: \.isNewline).compactMap {
            $0.split(separator: "/").first.map { $0.trimmingCharacters(in: .whitespaces) }
        })
        let versionMap = AndroidParsing.packageVersions((try? await versions) ?? "")
        var apps = AndroidParsing.packages(try await all).map { package in
            AppInfo(id: package.id, name: AndroidParsing.displayName(forPackage: package.id),
                    version: versionMap[package.id], isSystem: systemIDs.contains(package.id),
                    isHidden: !launcherIDs.contains(package.id), path: package.path)
        }
        // Third-party apps are few: check which are debuggable (their data can be downloaded).
        let serial = try serial
        let adb = try adb
        await withTaskGroup(of: (String, Bool).self) { group in
            for app in apps where !app.isSystem {
                group.addTask {
                    let result = try? await adb.shell(serial, "run-as \(app.id) true")
                    return (app.id, result?.exitCode == 0)
                }
            }
            for await (id, debuggable) in group where debuggable {
                if let index = apps.firstIndex(where: { $0.id == id }) { apps[index].isDebuggable = true }
            }
        }
        return apps.sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
    }

    public func install(_ files: [URL]) async throws {
        let serial = try serial
        for file in files {
            try await adb.cli(["-s", serial, "install", "-r", "-t", file.path])
        }
    }

    public func uninstall(_ appID: String) async throws { try await sh("pm uninstall \(appID)") }

    public func launch(_ appID: String) async throws {
        // Resolve the launcher activity and start it, like Android Studio does (monkey is unreliable).
        let resolved = try await sh("cmd package resolve-activity --brief -a android.intent.action.MAIN "
            + "-c android.intent.category.LAUNCHER \(appID)")
        guard let component = resolved.split(whereSeparator: \.isNewline).last
            .map({ $0.trimmingCharacters(in: .whitespaces) }), component.contains("/") else {
            throw DeviceManagerError("\(appID) has no launcher activity.", recovery: resolved)
        }
        try await sh("am start -a android.intent.action.MAIN -c android.intent.category.LAUNCHER "
            + "-f 0x10200000 -n \(component)")
    }

    public func terminate(_ appID: String) async throws { try await sh("am force-stop \(appID)") }

    public func clearData(_ appID: String) async throws { try await sh("pm clear \(appID)") }

    public func downloadDataContainer(_ appID: String, to directory: URL) async throws -> URL {
        let data = try await adb.exec(try serial, "run-as \(appID) tar -cf - .")
        if data.count < 512, let text = String(data: data, encoding: .utf8), text.contains("run-as:") {
            throw DeviceManagerError("Only debuggable apps' data can be downloaded.", recovery: text)
        }
        let stamp = Date.now.formatted(.iso8601.year().month().day().time(includingFractionalSeconds: false))
            .replacingOccurrences(of: ":", with: ".")
        let url = directory.appendingPathComponent("\(appID) \(stamp).tar")
        try data.write(to: url)
        return url
    }
}

// MARK: - Reports, diagnostics, shell, info, logs

extension AndroidSession: ReportsProvider {
    public func reports(in category: ReportCategory) async throws -> [ReportItem] {
        let entries = AndroidParsing.dropbox(try await sh("dumpsys dropbox"))
        return entries.filter { AndroidParsing.reportCategory(forDropboxTag: $0.tag) == category }
            .map { entry in
                ReportItem(id: "\(entry.tag)|\(entry.timestamp)", category: category,
                           title: entry.tag.replacingOccurrences(of: "_", with: " "),
                           process: AndroidParsing.process(fromPreview: entry.preview), date: entry.date,
                           byteCount: entry.byteCount)
            }
            .sorted { ($0.date ?? .distantPast) > ($1.date ?? .distantPast) }
    }

    public func fetchReport(_ report: ReportItem, to directory: URL) async throws -> URL {
        let parts = report.id.split(separator: "|", maxSplits: 1).map(String.init)
        guard parts.count == 2 else { throw DeviceManagerError("Invalid report.") }
        let output = try await sh("dumpsys dropbox --print \(parts[0])")
        // Entries are separated by a line of "=" characters followed by "<timestamp> <tag> (...)".
        let blocks = output.components(separatedBy: "========================================")
        let body = blocks.first { $0.contains("\(parts[1]) \(parts[0])") } ?? output
        let name = "\(parts[0]) \(parts[1].replacingOccurrences(of: ":", with: ".")).txt"
        let url = directory.appendingPathComponent(name)
        try body.trimmingCharacters(in: .whitespacesAndNewlines).write(to: url, atomically: true, encoding: .utf8)
        return url
    }
}

extension AndroidSession: DiagnosticsCollection {
    public var diagnosticsName: String { "bug report" }

    public func collectDiagnostics(into directory: URL, progress: @escaping @Sendable (String) -> Void) async throws -> URL {
        let adb = try adb
        let serial = try serial
        let stamp = Date.now.formatted(.iso8601.year().month().day().time(includingFractionalSeconds: false))
            .replacingOccurrences(of: ":", with: ".")
        let url = directory.appendingPathComponent("bugreport-\(key)-\(stamp).zip")
        progress("Collecting a bug report. This can take a few minutes…")
        for try await line in Subprocess.lines(adb.adbPath, ["-s", serial, "bugreport", url.path]) {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if !trimmed.isEmpty { progress(trimmed) }
        }
        guard FileManager.default.fileExists(atPath: url.path) else {
            throw DeviceManagerError("The bug report wasn't created.")
        }
        return url
    }
}

extension AndroidSession: ShellAccess {
    public func shellCommandLine() async throws -> [String] {
        [try adb.adbPath.path, "-s", try serial, "shell"]
    }
}

extension AndroidSession: DeviceInfoProvider {
    public func deviceInfo() async throws -> [InfoSection] {
        var sections: [InfoSection] = []
        if isVirtual, let avd = platform.avd(named: key) {
            sections.append(InfoSection("Virtual Device", [
                InfoRow("AVD Name", avd.name),
                InfoRow("Hardware Profile", avd.deviceName),
                InfoRow("System Image", "API \(avd.apiLevel) · \(avd.tagID) · \(avd.abi)"),
                InfoRow("RAM", avd.config["hw.ramSize"].map { Int($0) != nil ? "\($0) MB" : $0 } ?? "—"),
                InfoRow("Internal Storage", avd.config["disk.dataPartition.size"] ?? "—"),
                InfoRow("Location", avd.directory.path),
            ].filter { !$0.value.isEmpty }))
        }
        guard let serial = try? serial, let props = platform.props(serial: serial) else { return sections }
        let all = props.all
        func row(_ label: String, _ key: String) -> InfoRow? { all[key].flatMap { $0.isEmpty ? nil : InfoRow(label, $0) } }
        sections.append(InfoSection("Software", [
            row("Android Version", "ro.build.version.release"), row("API Level", "ro.build.version.sdk"),
            row("Security Patch", "ro.build.version.security_patch"), row("Build", "ro.build.display.id"),
            row("Fingerprint", "ro.build.fingerprint"), row("Kernel", "ro.kernel.version"),
        ].compactMap { $0 }))
        var hardware = [
            row("Manufacturer", "ro.product.manufacturer"), row("Model", "ro.product.model"),
            row("Device", "ro.product.device"), row("Hardware", "ro.hardware"), row("CPU ABI", "ro.product.cpu.abi"),
            row("Serial Number", "ro.serialno"),
        ].compactMap { $0 }
        if let size = props.displaySize {
            hardware.append(InfoRow("Display", "\(Int(size.width)) × \(Int(size.height))"
                + (props.density.map { " @ \(Int($0)) dpi" } ?? "")))
        }
        sections.append(InfoSection("Hardware", hardware))
        sections.append(InfoSection("Connection", [InfoRow("adb Serial", serial)]))
        return sections
    }
}

extension AndroidSession: LogStreaming {
    public func logStream() -> AsyncThrowingStream<LogEntry, Error> {
        guard let adb = try? adb, let serial = try? serial else {
            return AsyncThrowingStream { $0.finish(throwing: DeviceManagerError("The device isn't running.")) }
        }
        let lines = adb.lines(serial, "logcat -v threadtime -T 300")
        return AsyncThrowingStream { continuation in
            let task = Task {
                do {
                    for try await line in lines {
                        let id = self.logCounter.add(1, ordering: .relaxed).newValue
                        if let entry = AndroidParsing.logcat(line, id: id) { continuation.yield(entry) }
                    }
                    continuation.finish()
                } catch {
                    continuation.finish(throwing: error)
                }
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }
}

extension AndroidSession: SnapshotManagement {
    public func snapshots() async throws -> [SnapshotInfo] {
        try await emulator.listSnapshots().map { details in
            let name = details.details.logicalName.isEmpty ? details.snapshotID : details.details.logicalName
            let created = details.details.creationTime
            return SnapshotInfo(id: details.snapshotID, name: name,
                                date: created > 0 ? Date(timeIntervalSince1970: TimeInterval(created)) : nil,
                                byteCount: details.size > 0 ? Int(details.size) : nil)
        }
        .sorted { ($0.date ?? .distantPast) > ($1.date ?? .distantPast) }
    }

    public func saveSnapshot(named name: String) async throws {
        let id = name.replacingOccurrences(of: "[^A-Za-z0-9_.-]", with: "_", options: .regularExpression)
        try await emulator.saveSnapshot(id.isEmpty ? "snapshot" : id)
    }

    public func loadSnapshot(_ id: String) async throws { try await emulator.loadSnapshot(id) }
    public func deleteSnapshot(_ id: String) async throws { try await emulator.deleteSnapshot(id) }
}
