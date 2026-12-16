import AppKit
import CoreVideo
import Foundation
import DeviceManagerCore
import Synchronization

/// A connection to one iOS simulator.
public final class SimulatorSession: DeviceSession, @unchecked Sendable {
    public let deviceID: DeviceID
    let udid: String
    let simctl: Simctl
    let bridge: SimulatorBridge?
    let profile: SimDeviceProfile
    weak var platform: SimulatorPlatform?

    struct ScrollGesture {
        var current: CGPoint
        var lastEvent: Date
        var token: Int
    }

    private struct InputState {
        var hid: SimulatorHIDClient?
        /// CoreDevice's input connection (buttons on recent runtimes, the Duo's hinge), kept for the session.
        var indigo: IndigoConnection?
        /// The device's orientation as last read or set (`nil` until read).
        var orientation: DeviceOrientation?
        /// The hinge angle last set from Device Manager, and when.
        var hinge: (angle: Double, at: Date)?
        var scroll: ScrollGesture?
        var scrollToken = 0
        var battery = BatteryStatus(level: 100, isCharging: false)
        /// The screen being shown: its ID, the clockwise turns that show it upright (its stored rotation plus the
        /// device's orientation) and its upright size in pixels.
        var screenID: UInt32?
        var screenTurns = 0
        var screenPixels: CGSize?
    }

    private let input = Mutex(InputState())

    init(id: DeviceID, simctl: Simctl, bridge: SimulatorBridge?, profile: SimDeviceProfile,
         platform: SimulatorPlatform) {
        self.deviceID = id
        self.udid = id.local
        self.simctl = simctl
        self.bridge = bridge
        self.profile = profile
        self.platform = platform
    }

    func close() {
        input.withLock {
            $0.hid = nil
            $0.indigo = nil
            $0.scroll = nil
            $0.orientation = nil
            $0.hinge = nil
        }
    }

    /// The CoreDevice input connection, opened on first use. `nil` on runtimes without it.
    func indigo() -> IndigoConnection? {
        if let connection = input.withLock({ $0.indigo }), connection.isValid { return connection }
        guard let device = bridge?.device(udid: udid), let connection = IndigoConnection(device: device) else {
            return nil
        }
        input.withLock { $0.indigo = connection }
        return connection
    }

    private func requireBridge() throws -> SimulatorBridge {
        guard let bridge else { throw DeviceManagerError("Simulator input isn't available in this version of Xcode.") }
        return bridge
    }

    private func hidClient() throws -> SimulatorHIDClient {
        if let client = input.withLock({ $0.hid }) { return client }
        let client = try requireBridge().makeHIDClient(udid: udid)
        input.withLock { $0.hid = client }
        return client
    }

    /// Sends an HID message, reconnecting once if the simulator restarted since the last message.
    private func sendHID(_ make: (SimulatorBridge) -> UnsafeMutableRawPointer?) async throws {
        let bridge = try requireBridge()
        do {
            try await hidClient().send(make(bridge))
        } catch {
            input.withLock { $0.hid = nil }
            try await hidClient().send(make(bridge))
        }
    }

    private func notify(_ name: String) async throws {
        try await simctl.spawn(udid, ["notifyutil", "-p", name])
    }
}

// MARK: - Lifecycle

extension SimulatorSession: LifecycleControl {
    public func start() async throws {
        platform?.markTransition(udid, .booting, bootedByDeviceManager: true)
        do {
            try await simctl.run(["boot", udid])
            platform?.waitForBootToFinish(udid)
        } catch {
            platform?.clearTransition(udid)
            if "\(error.localizedDescription)".contains("current state: Booted") { return }
            throw error
        }
    }

    public func shutdown(force: Bool) async throws {
        platform?.markTransition(udid, .shuttingDown, bootedByDeviceManager: false)
        close()
        do {
            try await simctl.run(["shutdown", udid])
        } catch {
            platform?.clearTransition(udid)
            if "\(error.localizedDescription)".contains("current state: Shutdown") { return }
            throw error
        }
    }

    public func restart() async throws {
        try await shutdown(force: false)
        try await start()
    }

    public func resetContentAndSettings() async throws {
        let wasRunning = platform?.record(udid: udid).map { SimulatorParsing.deviceState($0.record.state) } == .booted
        if wasRunning { try await shutdown(force: false) }
        try await simctl.run(["erase", udid])
        if wasRunning { try await start() }
    }

    public func rename(to name: String) async throws {
        try await simctl.run(["rename", udid, name])
        await platform?.refresh()
    }

    public func remove() async throws {
        try await simctl.run(["delete", udid])
        platform?.forgetSession(udid)
        await platform?.refresh()
    }
}

// MARK: - Display

extension SimulatorSession: DisplayStreaming {
    /// Streams the lit screen. Most simulators have one; the iPhone Duo has an outer and an inner screen and
    /// lights one of them depending on the hinge, so the stream follows whichever is lit.
    public func displayFrames() -> AsyncThrowingStream<DisplayFrame, Error> {
        let (stream, continuation) = AsyncThrowingStream<DisplayFrame, Error>.makeStream(
            bufferingPolicy: .bufferingNewest(1))
        guard let bridge else {
            continuation.finish(throwing: DeviceManagerError("Simulator screens aren't available in this version of Xcode."))
            return stream
        }
        let udid = udid, profile = profile
        let registrations = Mutex<[(screen: SimulatorScreen, id: UUID)]>([])
        let note: @Sendable (UInt32, Int, CGSize) -> Void = { [weak self] id, turns, pixels in
            self?.noteScreen(id: id, turns: turns, pixels: pixels)
        }
        let orientation: @Sendable () -> DeviceOrientation = { [weak self] in
            self?.input.withLock { $0.orientation } ?? .portrait
        }
        // Rereads the orientation, which may also change outside Device Manager (Simulator, Device Hub); true if it changed.
        let refresh: @Sendable () async -> Bool = { [weak self] in
            await self?.refreshOrientation() ?? false
        }
        let openInput: @Sendable () -> Void = { [weak self] in _ = self?.indigo() }
        let task = Task.detached {
            // The screens appear a moment after the simulator reports that it's booting.
            var screens: [SimulatorScreen] = []
            for _ in 0..<120 where !Task.isCancelled {
                screens = bridge.screens(udid: udid)
                if !screens.isEmpty { break }
                try? await Task.sleep(for: .milliseconds(500))
            }
            guard !screens.isEmpty, !Task.isCancelled else {
                continuation.finish(throwing: DeviceManagerError("The simulator's screen isn't available."))
                return
            }
            final class Output: Sendable {
                let screen: SimulatorScreen
                let wrapper = SurfaceWrapper()
                let rotators = Mutex<[Int: ScreenRotator]>([:])

                init(screen: SimulatorScreen) { self.screen = screen }

                func frame(turns: Int) -> CVPixelBuffer? {
                    guard let surface = screen.surface else { return nil }
                    if turns == 0 { return wrapper.pixelBuffer(for: surface) }
                    let rotator = rotators.withLock { cache in
                        if let rotator = cache[turns] { return rotator }
                        let rotator = ScreenRotator(clockwiseTurns: turns)
                        cache[turns] = rotator
                        return rotator
                    }
                    return rotator.rotate(surface)
                }
            }
            let outputs = screens.map { Output(screen: $0) }
            let initial = outputs.firstIndex { $0.screen.isLit } ?? 0
            // The shown screen, and when it was switched to. While a foldable opens or closes both panels fade and
            // each is sampled at a different moment, so right after a switch the old screen can still look lit;
            // holding the new one briefly keeps the picture from flicking back.
            let active = Mutex((index: initial, since: ContinuousClock.now - .seconds(10)))
            // The orientation the last frame was drawn for, to notice turns that iOS doesn't redraw for (a screen
            // that stays upright, like the home screen, while the device turns).
            let drawnFacing = Mutex<DeviceOrientation?>(nil)
            let hold = Duration.milliseconds(600)
            let sequence = Atomic<UInt64>(0)

            let emit: @Sendable (Int) -> Void = { index in
                let output = outputs[index], facing = orientation()
                let turns = SimulatorParsing.uprightTurns(screen: profile.screenTurns[output.screen.screenID] ?? 0,
                                                          orientation: facing)
                guard let buffer = output.frame(turns: turns),
                      // A switch may have happened while this frame was being turned.
                      active.withLock({ $0.index }) == index else { return }
                note(output.screen.screenID, turns,
                     CGSize(width: CVPixelBufferGetWidth(buffer), height: CVPixelBufferGetHeight(buffer)))
                let number = sequence.add(1, ordering: .relaxed).newValue
                var frame = DisplayFrame(pixelBuffer: buffer, sequence: number)
                frame.quarterTurns = SimulatorParsing.counterClockwiseTurns(facing)
                drawnFacing.withLock { $0 = facing }
                frame.shape = profile.screenShapes[output.screen.screenID]?.turned(clockwise: turns)
                continuation.yield(frame)
            }
            let changed = Recursive<Int>()
            changed.body = { [weak changed] index in
                enum Decision { case show(Int), skip, retry(after: Duration) }
                // Decided under the lock: screens call in from different threads, and one deciding from a stale
                // view of which screen is shown would flick the picture back.
                let decision: Decision = active.withLock { state in
                    if index == state.index { return .show(index) }
                    // Another screen drew something: switch to it once it's lit and the shown one has gone dark.
                    let held = ContinuousClock.now - state.since
                    // Too soon after the last switch: look again once the hold is over, in case this screen stops
                    // drawing before then.
                    if held < hold { return .retry(after: hold - held) }
                    guard outputs[index].screen.isLit, !outputs[state.index].screen.isLit else { return .skip }
                    state = (index, ContinuousClock.now)
                    return .show(index)
                }
                switch decision {
                case .show(let shown): emit(shown)
                case .skip: break
                case .retry(let wait):
                    let seconds = Double(wait.components.seconds) + Double(wait.components.attoseconds) / 1e18
                    DispatchQueue.global().asyncAfter(deadline: .now() + seconds) { changed?.body?(index) }
                }
            }
            for (index, output) in outputs.enumerated() {
                let id = UUID()
                output.screen.register(id) { changed.body?(index) }
                registrations.withLock { $0.append((output.screen, id)) }
            }
            // Open the input connection now so the first button press isn't held up by its warm-up.
            openInput()
            _ = await refresh()
            emit(initial)
            // Every quarter second, redraw if the known orientation moved on from the one last drawn (a turn from
            // Device Manager); every 2 seconds, read it again first, to follow turns made elsewhere.
            var tick = 0
            while !Task.isCancelled {
                try? await Task.sleep(for: .milliseconds(250))
                tick += 1
                if tick % 8 == 0 { _ = await refresh() }
                if !Task.isCancelled, drawnFacing.withLock({ $0 }) != orientation() {
                    emit(active.withLock { $0.index })
                }
            }
        }
        continuation.onTermination = { _ in
            task.cancel()
            for (screen, id) in registrations.withLock({ $0 }) { screen.unregister(id) }
        }
        return stream
    }

    fileprivate func noteScreen(id: UInt32, turns: Int, pixels: CGSize) {
        input.withLock {
            $0.screenID = id
            $0.screenTurns = turns
            $0.screenPixels = pixels
        }
    }
}

// MARK: - Input

extension SimulatorSession: TouchInput {
    public func sendTouches(_ contacts: [TouchContact], phase: TouchPhase) async throws {
        guard let first = contacts.first else { return }
        let type: NSEvent.EventType = switch phase {
        case .began: .leftMouseDown
        case .moved: .leftMouseDragged
        case .ended: .leftMouseUp
        }
        let second = contacts.dropFirst().first
        // Input goes to the lit screen in its framebuffer's own layout, which may be on its side.
        let (turns, screenID) = input.withLock { ($0.screenTurns, $0.screenID ?? 1) }
        // Runtimes with CoreDevice input take touches there, as Device Hub sends them; SimulatorKit's touches stop
        // reaching iOS once a CoreDevice input session exists.
        if let connection = indigo() {
            let p0 = ScreenRotator.framebufferPoint(CGPoint(x: first.x, y: first.y), clockwiseTurns: turns)
            let p1 = second.map { ScreenRotator.framebufferPoint(CGPoint(x: $0.x, y: $0.y), clockwiseTurns: turns) }
            let indigoPhase: IndigoConnection.TouchPhase = switch phase {
            case .began: .start
            case .moved: .move
            case .ended: .end
            }
            try await connection.touch(p0, p1, phase: indigoPhase, screenID: screenID)
            return
        }
        try await sendHID { bridge in
            var p0 = ScreenRotator.framebufferPoint(CGPoint(x: first.x, y: first.y), clockwiseTurns: turns)
            if let second {
                var p1 = ScreenRotator.framebufferPoint(CGPoint(x: second.x, y: second.y), clockwiseTurns: turns)
                return bridge.mouseMessage(&p0, &p1, SimulatorBridge.displayTarget, type.rawValue,
                                           CGSize(width: 1, height: 1), 0)
            }
            return bridge.mouseMessage(&p0, nil, SimulatorBridge.displayTarget, type.rawValue,
                                       CGSize(width: 1, height: 1), 0)
        }
    }
}

extension SimulatorSession: ScrollInput {
    /// iOS has no scroll wheel, so a trackpad scroll becomes a one-finger drag that lifts shortly after the
    /// scroll stops (letting iOS add its own momentum).
    public func sendScroll(dx: Double, dy: Double, x: Double, y: Double) async throws {
        let scale = profile.scale ?? 3
        let fallback = profile.pixelSize ?? CGSizeValue(width: 1179, height: 2556)
        let pixels = input.withLock { $0.screenPixels } ?? CGSize(width: fallback.width, height: fallback.height)
        let points = CGSize(width: pixels.width / scale, height: pixels.height / scale)
        let now = Date()
        let (began, point, token) = input.withLock { state -> (Bool, CGPoint, Int) in
            state.scrollToken += 1
            var gesture = state.scroll ?? ScrollGesture(current: CGPoint(x: x, y: y), lastEvent: now, token: 0)
            let began = state.scroll == nil
            if !began {
                gesture.current.x = min(0.98, max(0.02, gesture.current.x + dx / points.width))
                gesture.current.y = min(0.98, max(0.02, gesture.current.y + dy / points.height))
            }
            gesture.lastEvent = now
            gesture.token = state.scrollToken
            state.scroll = gesture
            return (began, gesture.current, state.scrollToken)
        }
        try await sendTouches([TouchContact(id: 0, x: point.x, y: point.y)], phase: began ? .began : .moved)
        Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(120))
            guard let self else { return }
            let end = self.input.withLock { state -> CGPoint? in
                guard let gesture = state.scroll, gesture.token == token else { return nil }
                state.scroll = nil
                return gesture.current
            }
            if let end { try? await self.sendTouches([TouchContact(id: 0, x: end.x, y: end.y)], phase: .ended) }
        }
    }
}

extension SimulatorSession: KeyInput {
    private static let keyboardPage: UInt32 = 7
    private static let leftShift: UInt32 = 0xE1

    private func sendUsage(_ usage: UInt32, down: Bool) async throws {
        // Keys are buttons on the keyboard usage page to CoreDevice's input server.
        if let connection = indigo() {
            try await connection.button(page: UInt64(Self.keyboardPage), code: UInt64(usage), down: down)
            return
        }
        try await sendHID { bridge in
            bridge.hidMessage(SimulatorBridge.displayTarget, Self.keyboardPage, usage, down ? 1 : 2)
        }
    }

    public func sendKey(_ key: KeyPress) async throws {
        if let usage = SimulatorParsing.hidUsage(forMacKeyCode: key.macKeyCode) {
            try await sendUsage(usage, down: key.isDown)
        } else if key.isDown, !key.characters.isEmpty, !key.modifiers.contains(.command) {
            try await sendText(key.characters)
        }
    }

    /// Types text as US-keyboard key presses. Characters with no key (emoji, most accents) are skipped: pasting
    /// them would go through the simulator's pasteboard, which mirrors the Mac's clipboard.
    public func sendText(_ text: String) async throws {
        for character in text {
            guard let key = SimulatorParsing.hidKey(for: character) else { continue }
            if key.shift { try await sendUsage(Self.leftShift, down: true) }
            try await sendUsage(key.usage, down: true)
            try await sendUsage(key.usage, down: false)
            if key.shift { try await sendUsage(Self.leftShift, down: false) }
        }
    }
}

extension SimulatorSession: HardwareButtons {
    private enum ButtonSource {
        case home, lock, siri, volumeUp, volumeDown

        /// SimulatorKit's button source, for runtimes without CoreDevice input.
        var legacy: UInt32? {
            switch self {
            case .home: 0
            case .lock: 1
            case .siri: 0x400002
            case .volumeUp, .volumeDown: nil
            }
        }

        var usage: UInt64 {
            switch self {
            case .home: HIDUsage.home
            case .lock: HIDUsage.power
            case .siri: HIDUsage.siri
            case .volumeUp: HIDUsage.volumeUp
            case .volumeDown: HIDUsage.volumeDown
            }
        }
    }

    public var supportedButtons: Set<HardwareButton> {
        var buttons: Set<HardwareButton> = [.home, .appSwitch, .power, .assistant]
        if indigo() != nil { buttons.formUnion([.volumeUp, .volumeDown]) }
        return buttons
    }

    /// Presses a button the way Device Hub does when the runtime allows (the only way that works on the iPhone
    /// Duo), else through SimulatorKit.
    private func click(_ source: ButtonSource, hold: Duration = .milliseconds(80)) async throws {
        if let connection = indigo() {
            try await connection.button(page: HIDUsage.consumerPage, code: source.usage, down: true)
            try await Task.sleep(for: hold)
            try await connection.button(page: HIDUsage.consumerPage, code: source.usage, down: false)
            return
        }
        guard let legacy = source.legacy else { throw DeviceManagerError.unsupported("this button") }
        try await sendHID { $0.buttonMessage(legacy, 1, SimulatorBridge.displayTarget) }
        try await Task.sleep(for: hold)
        try await sendHID { $0.buttonMessage(legacy, 2, SimulatorBridge.displayTarget) }
    }

    public func press(_ button: HardwareButton) async throws {
        switch button {
        case .home: try await click(.home)
        case .appSwitch:
            try await click(.home, hold: .milliseconds(40))
            try await Task.sleep(for: .milliseconds(60))
            try await click(.home, hold: .milliseconds(40))
        case .power: try await click(.lock)
        case .assistant: try await click(.siri, hold: .milliseconds(900))
        case .volumeUp: try await click(.volumeUp)
        case .volumeDown: try await click(.volumeDown)
        default: throw DeviceManagerError.unsupported(button.title)
        }
    }
}

// MARK: - Orientation and folding

extension SimulatorSession: OrientationControl {
    public func orientation() async throws -> DeviceOrientation {
        if let known = input.withLock({ $0.orientation }) { return known }
        // A foldable's orientation can't be read back (see `setOrientation`); it starts upright.
        let read = profile.isFoldable ? .portrait : try await simctl.orientation(udid)
        input.withLock { $0.orientation = read }
        return read
    }

    /// Turns the simulator. Its framebuffer stays in portrait while iOS draws turned content into it, so the
    /// display stream turns frames (and touches) upright for the new orientation.
    ///
    /// Phones and iPads turn with `devicectl`. The iPhone Duo takes its orientation from its motion sensors instead
    /// and ignores `devicectl`, so it gets the orientation report Device Hub sends; `devicectl` can't read that
    /// back, so Device Manager goes by the last orientation it set.
    public func setOrientation(_ orientation: DeviceOrientation) async throws {
        if profile.isFoldable {
            guard let connection = indigo() else { throw DeviceManagerError("This simulator runtime can't be turned from Device Manager.") }
            try await connection.setOrientation(orientation)
        } else {
            try await simctl.setOrientation(udid, orientation)
        }
        input.withLock { $0.orientation = orientation }
    }

    /// Reads the orientation again; returns whether it changed. A foldable's can't be read, so it never changes here.
    func refreshOrientation() async -> Bool {
        guard !profile.isFoldable else {
            input.withLock { if $0.orientation == nil { $0.orientation = .portrait } }
            return false
        }
        var read = try? await simctl.orientation(udid)
        if read == nil {    // devicectl occasionally fails while CoreDevice is busy; try once more
            try? await Task.sleep(for: .milliseconds(300))
            read = try? await simctl.orientation(udid)
        }
        guard let read else { return false }
        return input.withLock { state in
            defer { state.orientation = read }
            return state.orientation != read
        }
    }
}

extension SimulatorSession: FoldControl {
    /// The angle last set from Device Manager while the screens settle; otherwise whether the inner screen is lit.
    public func hingeAngle() async throws -> Double {
        if let hinge = input.withLock({ $0.hinge }), Date().timeIntervalSince(hinge.at) < 3 { return hinge.angle }
        guard let inner = profile.innerScreenID else { return Self.closedAngle }
        let lit = bridge?.screens(udid: udid).first { $0.screenID == inner }?.isLit ?? false
        return lit ? Self.openAngle : Self.closedAngle
    }

    public func setHingeAngle(_ degrees: Double) async throws {
        guard profile.isFoldable else { throw DeviceManagerError.unsupported("opening and closing") }
        guard let connection = indigo() else {
            throw DeviceManagerError("This simulator runtime can't be opened or closed from Device Manager.")
        }
        try await connection.setHingeAngle(degrees)
        input.withLock { $0.hinge = (degrees, Date()) }
    }
}

// MARK: - Simulation

extension SimulatorSession: AppearanceControl {
    public var supportedAppearances: [Appearance] { Appearance.allCases }

    /// Where iOS keeps the appearance setting: 1 for Light, 2 for Dark, and 100 for Automatic, which switches at
    /// sunrise and sunset. `simctl ui appearance` only knows Light and Dark (it reads Automatic as "unknown").
    static let styleDomain = "com.apple.uikitservices.userInterfaceStyleMode"
    static let automaticStyle = 100

    public func appearance() async throws -> Appearance {
        let mode = try? await simctl.spawn(udid, ["defaults", "read", Self.styleDomain, "UserInterfaceStyleMode"])
        if mode.flatMap({ Int($0.trimmingCharacters(in: .whitespacesAndNewlines)) }) == Self.automaticStyle {
            return .automatic
        }
        let value = try await simctl.run(["ui", udid, "appearance"]).output
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return value == "dark" ? .dark : .light
    }

    public func setAppearance(_ appearance: Appearance) async throws {
        switch appearance {
        case .automatic:
            // iOS picks the value up straight away, as when Automatic is switched on in Settings.
            _ = try await simctl.spawn(udid, ["defaults", "write", Self.styleDomain, "UserInterfaceStyleMode",
                                              "-int", String(Self.automaticStyle)])
        case .light, .dark:
            try await simctl.run(["ui", udid, "appearance", appearance == .dark ? "dark" : "light"])
        }
    }
}

extension SimulatorSession: AccessibilityControl {
    public var supportedAccessibilityFeatures: Set<AccessibilityFeature> {
        [.textSize, .increaseContrast, .reduceMotion]
    }
    public var screenReaderName: String { "VoiceOver" }

    public func accessibilityState() async throws -> AccessibilityState {
        var state = AccessibilityState()
        async let size = simctl.run(["ui", udid, "content_size"]).output
        async let contrast = simctl.run(["ui", udid, "increase_contrast"]).output
        async let motion = try? simctl.spawn(udid, ["defaults", "read", "com.apple.Accessibility", "ReduceMotionEnabled"])
        state.textSize = SimulatorParsing.textSize(fromContentSize: try await size)
        state.increaseContrast = try await contrast.trimmingCharacters(in: .whitespacesAndNewlines) == "enabled"
        state.reduceMotion = (await motion)?.trimmingCharacters(in: .whitespacesAndNewlines) == "1"
        return state
    }

    public func applyAccessibility(_ change: AccessibilityChange) async throws {
        switch change {
        case .textSize(let size):
            try await simctl.run(["ui", udid, "content_size", SimulatorParsing.contentSize(for: size)])
        case .increaseContrast(let on):
            try await simctl.run(["ui", udid, "increase_contrast", on ? "enabled" : "disabled"])
        case .reduceMotion(let on):
            try await simctl.spawn(udid, ["defaults", "write", "com.apple.Accessibility", "ReduceMotionEnabled",
                                          "-bool", on ? "YES" : "NO"])
            try await notify("com.apple.accessibility.reduce.motion.status")
        default:
            throw DeviceManagerError.unsupported("this accessibility setting")
        }
    }
}

extension SimulatorSession: BatterySimulation {
    /// The simulator has no battery; Device Manager overrides what the status bar shows.
    /// Reads the current override back, so values set elsewhere (dmctl, `simctl status_bar`) show up.
    public func battery() async throws -> BatteryStatus {
        let output = try await simctl.run(["status_bar", udid, "list"]).output
        if let status = SimulatorParsing.batteryOverride(fromStatusBarList: output) {
            input.withLock { $0.battery = status }
            return status
        }
        return input.withLock { $0.battery }
    }

    public func setBattery(_ status: BatteryStatus) async throws {
        let state = status.isCharging ? (status.level >= 100 ? "charged" : "charging") : "discharging"
        try await simctl.run(["status_bar", udid, "override", "--batteryState", state,
                              "--batteryLevel", String(max(0, min(100, status.level)))])
        input.withLock { $0.battery = status }
    }
}

extension SimulatorSession: LocationSimulation {
    public func setLocation(_ coordinate: Coordinate?) async throws {
        if let coordinate {
            try await simctl.run(["location", udid, "set", "\(coordinate.latitude),\(coordinate.longitude)"])
        } else {
            try await simctl.run(["location", udid, "clear"])
        }
    }
}

extension SimulatorSession: BiometricSimulation {
    public var biometricKind: BiometricKind { profile.biometric ?? .faceID }

    public func simulateBiometric(matching: Bool) async throws {
        // Make sure a face or finger is enrolled, then present a matching or non-matching one.
        try await simctl.spawn(udid, ["notifyutil", "-s", "com.apple.BiometricKit.enrollmentChanged", "1"])
        try await notify("com.apple.BiometricKit.enrollmentChanged")
        let sensor = biometricKind == .touchID ? "fingerTouch" : "pearl"
        try await notify("com.apple.BiometricKit_Sim.\(sensor).\(matching ? "match" : "nomatch")")
    }
}

extension SimulatorSession: ClipboardSync {
    public func clipboard() async throws -> String {
        try await simctl.run(["pbpaste", udid]).output
    }

    public func setClipboard(_ text: String) async throws {
        try await simctl.run(["pbcopy", udid], input: Data(text.utf8))
    }
}

extension SimulatorSession: MemoryWarningSimulation {
    public func simulateMemoryWarning() async throws {
        try requireBridge().simulateMemoryWarning(udid: udid)
    }
}

extension SimulatorSession: ShakeSimulation {
    public func shake() async throws {
        try await notify("com.apple.UIKit.SimulatorShake")
    }
}

// MARK: - Apps

extension SimulatorSession: URLOpening {
    public func openURL(_ url: String) async throws {
        try await simctl.run(["openurl", udid, url])
    }
}

extension SimulatorSession: AppManagement {
    public var installableFileExtensions: [String] { ["app", "ipa"] }

    public func listApps() async throws -> [AppInfo] {
        SimulatorParsing.apps(from: try await simctl.run(["listapps", udid]).stdout)
    }

    public func install(_ files: [URL]) async throws {
        for file in files { try await simctl.run(["install", udid, file.path]) }
    }

    public func uninstall(_ appID: String) async throws {
        try await simctl.run(["uninstall", udid, appID])
    }

    public func launch(_ appID: String) async throws {
        try await simctl.run(["launch", udid, appID])
    }

    public func terminate(_ appID: String) async throws {
        do {
            try await simctl.run(["terminate", udid, appID])
        } catch {
            // Not running is fine.
            if !error.localizedDescription.localizedCaseInsensitiveContains("found nothing to terminate") {
                throw error
            }
        }
    }

    public func clearData(_ appID: String) async throws {
        try await terminate(appID)
        let path = try await simctl.run(["get_app_container", udid, appID, "data"]).output
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let container = URL(fileURLWithPath: path)
        let manager = FileManager.default
        for item in (try? manager.contentsOfDirectory(at: container, includingPropertiesForKeys: nil)) ?? [] {
            // Keep the container's skeleton (Documents, Library, tmp) but empty it.
            if ["Documents", "Library", "tmp", "SystemData"].contains(item.lastPathComponent) {
                for child in (try? manager.contentsOfDirectory(at: item, includingPropertiesForKeys: nil)) ?? [] {
                    if item.lastPathComponent == "Library", child.lastPathComponent == "Preferences" {
                        for pref in (try? manager.contentsOfDirectory(at: child, includingPropertiesForKeys: nil)) ?? [] {
                            try? manager.removeItem(at: pref)
                        }
                        continue
                    }
                    try? manager.removeItem(at: child)
                }
            } else {
                try? manager.removeItem(at: item)
            }
        }
    }

    public func downloadDataContainer(_ appID: String, to directory: URL) async throws -> URL {
        let path = try await simctl.run(["get_app_container", udid, appID, "data"]).output
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let destination = directory.appendingPathComponent("\(appID).zip")
        try? FileManager.default.removeItem(at: destination)
        let result = try await Subprocess.run(URL(fileURLWithPath: "/usr/bin/ditto"),
                                              ["-c", "-k", "--keepParent", path, destination.path])
        guard result.succeeded else { throw DeviceManagerError("Couldn't copy the app's data: \(result.errorOutput)") }
        return destination
    }
}

// MARK: - Reports, info, logs

extension SimulatorSession: ReportsProvider {
    /// Crash reports for simulator apps are written on the Mac; those that mention this simulator are its own.
    public func reports(in category: ReportCategory) async throws -> [ReportItem] {
        guard category == .crash else { return [] }
        let udid = udid
        return await Task.detached {
            let folder = FileManager.default.homeDirectoryForCurrentUser
                .appendingPathComponent("Library/Logs/DiagnosticReports")
            let keys: [URLResourceKey] = [.contentModificationDateKey, .fileSizeKey]
            let files = (try? FileManager.default.contentsOfDirectory(
                at: folder, includingPropertiesForKeys: keys)) ?? []
            return files.filter { $0.pathExtension == "ips" || $0.pathExtension == "crash" }.compactMap { url in
                guard let handle = try? FileHandle(forReadingFrom: url) else { return nil }
                defer { try? handle.close() }
                let head = String(decoding: (try? handle.read(upToCount: 32_768)) ?? Data(), as: UTF8.self)
                guard head.contains(udid) else { return nil }
                let values = try? url.resourceValues(forKeys: Set(keys))
                let process = url.deletingPathExtension().lastPathComponent.components(separatedBy: "-").first
                return ReportItem(id: url.path, category: .crash, title: url.lastPathComponent, process: process,
                                  date: values?.contentModificationDate, byteCount: values?.fileSize)
            }
            .sorted { ($0.date ?? .distantPast) > ($1.date ?? .distantPast) }
        }.value
    }

    public func fetchReport(_ report: ReportItem, to directory: URL) async throws -> URL {
        let source = URL(fileURLWithPath: report.id)
        let destination = directory.appendingPathComponent(source.lastPathComponent)
        try? FileManager.default.removeItem(at: destination)
        try FileManager.default.copyItem(at: source, to: destination)
        return destination
    }
}

extension SimulatorSession: DeviceInfoProvider {
    public func deviceInfo() async throws -> [InfoSection] {
        let info = platform?.record(udid: udid)
        let record = info?.record
        let size = profile.pixelSize
        var sections = [
            InfoSection("Device", [
                InfoRow("Name", record?.name ?? ""),
                InfoRow("Model", info?.type?.name ?? ""),
                InfoRow("Model Identifier", info?.type?.modelIdentifier ?? ""),
                InfoRow("Identifier", udid),
                InfoRow("State", record.map { SimulatorParsing.deviceState($0.state).title } ?? ""),
            ]),
            InfoSection("Software", [
                InfoRow("Runtime", info?.runtime?.name ?? ""),
                InfoRow("Build", info?.runtime?.buildversion ?? ""),
                InfoRow("Xcode", simctl.developerDir.deletingLastPathComponent().deletingLastPathComponent().path),
            ]),
            InfoSection("Display", [
                InfoRow("Resolution", size.map { "\(Int($0.width)) × \(Int($0.height))" } ?? ""),
                InfoRow("Scale", profile.scale.map { "@\(Int($0))x" } ?? ""),
                InfoRow("Pixel Density", profile.pitch.map { "\(Int($0)) ppi" } ?? ""),
                InfoRow("Biometrics", profile.biometric?.title ?? "None"),
            ]),
        ]
        if let data = record?.dataPath {
            sections.append(InfoSection("Storage", [InfoRow("Data", data), InfoRow("Logs", record?.logPath ?? "")]))
        }
        return sections
    }
}

extension SimulatorSession: LogStreaming {
    public func logStream() -> AsyncThrowingStream<LogEntry, Error> {
        let lines = Subprocess.lines(simctl.executable,
                                     ["spawn", udid, "log", "stream", "--style", "ndjson", "--level", "debug"])
        return AsyncThrowingStream { continuation in
            let task = Task {
                var id: UInt64 = 0
                do {
                    for try await line in lines {
                        id += 1
                        if let entry = SimulatorParsing.logEntry(fromJSONLine: line, id: id) {
                            continuation.yield(entry)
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

/// A closure that can schedule itself again.
private final class Recursive<Value>: @unchecked Sendable {
    var body: (@Sendable (Value) -> Void)?
}
