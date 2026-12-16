import Foundation
import DeviceManagerCore
import ImageIO
import PlatformAndroid
import PlatformIOS
import UniformTypeIdentifiers

// dmctl: command-line access to the same platform plugins Device Manager uses.
//   dmctl list
//   dmctl start <device> [--wait] [--timeout seconds]   --wait returns once the device has finished booting
//   dmctl <shutdown|restart> <device>
//   dmctl press <device> <home|back|appSwitch|power|volumeUp|volumeDown|assistant|menu|…>
//   dmctl tap <device> <x 0-1> <y 0-1>
//   dmctl text <device> <text>
//   dmctl install <device> <file>...                 an .app or .ipa on iOS, an .apk on Android
//   dmctl <launch|stop|uninstall> <device> <app-id>  bundle ID or package name
//   dmctl openurl <device> <url>
//   dmctl ui <device> [--all]                         the elements on screen, with their centers (Android)
//   dmctl screenshot <device> <file.png>
//   dmctl appearance <device> [light|dark|automatic]
//   dmctl battery <device> [level] [charging]
//   dmctl location <device> <lat> <lon>
//   dmctl rotate <device> [portrait|landscapeLeft|portraitUpsideDown|landscapeRight]
//   dmctl fold <device> [open|close|degrees]
//   dmctl apps <device>
//   dmctl info <device>
//   dmctl logs <device> [count]
//   dmctl snapshots <device>
//   dmctl swipe <device> <x0> <y0> <x1> <y1>
//   dmctl scroll <device> <dy> [x y]
//   dmctl shake|memory <device>
//   dmctl watch <device> [seconds]     print the screen size whenever it changes (e.g. an iPhone Duo folding)
//
// Devices from every platform are listed: Android emulators and devices, and Xcode's iOS simulators.

let arguments = Array(CommandLine.arguments.dropFirst())
let platforms: [any PlatformPlugin] = [AndroidPlatform(), SimulatorPlatform()]

func fail(_ message: String) -> Never {
    FileHandle.standardError.write(Data("dmctl: \(message)\n".utf8))
    exit(1)
}

func resolve(_ name: String, in devices: [DeviceSnapshot]) -> DeviceSnapshot {
    if let match = devices.first(where: { $0.id.rawValue == name || $0.id.local == name || $0.id.local == "avd:\(name)" })
        ?? devices.first(where: { $0.name.localizedCaseInsensitiveCompare(name) == .orderedSame }) {
        return match
    }
    fail("no device named “\(name)”. Run `dmctl list`.")
}

func capability<C>(_ session: any DeviceSession, _ type: C.Type) -> C {
    guard let value = session.capability(type) else { fail("this device doesn't support that") }
    return value
}

let support = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
    .appendingPathComponent("Device Manager", isDirectory: true)

/// Activates a plugin and collects its devices once the list settles (adb probes and boots take a moment).
func devices(of platform: any PlatformPlugin) async -> [DeviceSnapshot] {
    try? await platform.activate(context: PluginContext(
        supportDirectory: support.appendingPathComponent(platform.id.rawValue, isDirectory: true)))
    var devices: [DeviceSnapshot] = []
    var updates = platform.deviceUpdates().makeAsyncIterator()
    let deadline = Date.now.addingTimeInterval(4)
    while Date.now < deadline, let next = await updates.next() {
        devices = next
        if !next.contains(where: { $0.state == .booting }) && Date.now > deadline.addingTimeInterval(-2.5) { break }
    }
    return devices
}

do {
    let devices = await withTaskGroup(of: [DeviceSnapshot].self) { group in
        for platform in platforms { group.addTask { await devices(of: platform) } }
        var all: [DeviceSnapshot] = []
        for await list in group { all += list }
        return all
    }
    guard let command = arguments.first else { fail("usage: dmctl <command> [device] [arguments]") }
    if command == "list" {
        for device in devices {
            print([device.id.rawValue, device.name, device.state.title, device.osDescription].joined(separator: "\t"))
        }
        exit(0)
    }
    guard arguments.count >= 2 else { fail("missing device") }
    let device = resolve(arguments[1], in: devices)
    guard let platform = platforms.first(where: { $0.id == device.id.platform }) else { fail("no platform") }
    let session = try await platform.session(for: device.id)
    let rest = Array(arguments.dropFirst(2))
    switch command {
    case "start":
        try await capability(session, (any LifecycleControl).self).start()
        if rest.contains("--wait") {
            let timeout = rest.firstIndex(of: "--timeout").flatMap { rest.indices.contains($0 + 1) ? Double(rest[$0 + 1]) : nil }
            try await waitUntilRunning(device.id, on: platform, timeout: timeout ?? 300)
            print("Running")
        }
    case "shutdown": try await capability(session, (any LifecycleControl).self).shutdown(force: rest.first == "--force")
    case "restart": try await capability(session, (any LifecycleControl).self).restart()
    case "press":
        guard let name = rest.first, let button = HardwareButton(rawValue: name) else { fail("unknown button") }
        try await capability(session, (any HardwareButtons).self).press(button)
    case "tap":
        guard rest.count == 2, let x = Double(rest[0]), let y = Double(rest[1]) else { fail("usage: tap <device> x y") }
        // Read one frame first so the session knows the current screen rotation.
        if let display = session.capability((any DisplayStreaming).self) {
            var frames = display.displayFrames().makeAsyncIterator()
            _ = try await frames.next()
        }
        let touch = capability(session, (any TouchInput).self)
        try await touch.sendTouches([TouchContact(id: 0, x: x, y: y)], phase: .began)
        try await Task.sleep(for: .milliseconds(60))
        try await touch.sendTouches([TouchContact(id: 0, x: x, y: y)], phase: .ended)
    case "text":
        try await capability(session, (any KeyInput).self).sendText(rest.joined(separator: " "))
    case "screenshot":
        guard let path = rest.first else { fail("usage: screenshot <device> <file.png>") }
        var iterator = capability(session, (any DisplayStreaming).self).displayFrames().makeAsyncIterator()
        guard let frame = try await iterator.next(), let image = frame.makeCGImage() else { fail("no frame") }
        let url = URL(fileURLWithPath: path)
        guard let destination = CGImageDestinationCreateWithURL(url as CFURL, UTType.png.identifier as CFString, 1, nil)
        else { fail("can't write \(path)") }
        CGImageDestinationAddImage(destination, image, nil)
        CGImageDestinationFinalize(destination)
        print("\(image.width)x\(image.height) → \(path)")
    case "appearance":
        let control = capability(session, (any AppearanceControl).self)
        if let value = rest.first.flatMap(Appearance.init(rawValue:)) { try await control.setAppearance(value) }
        print(try await control.appearance().rawValue)
    case "battery":
        let control = capability(session, (any BatterySimulation).self)
        if let level = rest.first.flatMap(Int.init) {
            try await control.setBattery(BatteryStatus(level: level, isCharging: rest.dropFirst().first == "charging"))
        }
        let status = try await control.battery()
        print("\(status.level)%\(status.isCharging ? " charging" : "")")
    case "location":
        guard rest.count == 2, let lat = Double(rest[0]), let lon = Double(rest[1]) else { fail("usage: location <device> lat lon") }
        try await capability(session, (any LocationSimulation).self).setLocation(Coordinate(latitude: lat, longitude: lon))
    case "rotate":
        let control = capability(session, (any OrientationControl).self)
        if let value = rest.first.flatMap(DeviceOrientation.init(rawValue:)) {
            try await control.setOrientation(value)
            // As with `fold`: a foldable turns through the input connection, which mustn't close straight away.
            try await Task.sleep(for: .seconds(1.5))
        }
        print(try await control.orientation().rawValue)
    case "fold":
        let control = capability(session, (any FoldControl).self)
        switch rest.first {
        case nil: break
        case "open": try await control.setHingeAngle(180)
        case "close", "closed": try await control.setHingeAngle(0)
        case let value?:
            guard let angle = Double(value) else { fail("usage: fold <device> [open|close|degrees]") }
            try await control.setHingeAngle(angle)
        }
        // The simulator drops input from a connection that closes right after sending it, so stay connected a
        // moment before exiting.
        if rest.first != nil { try await Task.sleep(for: .seconds(1.5)) }
        print(Int(try await control.hingeAngle()))
    case "accessibility":
        let state = try await capability(session, (any AccessibilityControl).self).accessibilityState()
        print(state)
    case "install":
        guard !rest.isEmpty else { fail("usage: install <device> <file>...") }
        let files = rest.map { URL(fileURLWithPath: $0) }
        for file in files where !FileManager.default.fileExists(atPath: file.path) { fail("no file at \(file.path)") }
        try await capability(session, (any AppManagement).self).install(files)
    case "launch", "stop", "terminate", "uninstall":
        guard let app = rest.first else { fail("usage: \(command) <device> <app-id>") }
        let apps = capability(session, (any AppManagement).self)
        switch command {
        case "launch": try await apps.launch(app)
        case "uninstall": try await apps.uninstall(app)
        default: try await apps.terminate(app)
        }
    case "openurl":
        guard let url = rest.first else { fail("usage: openurl <device> <url>") }
        try await capability(session, (any URLOpening).self).openURL(url)
    case "ui":
        let all = rest.contains("--all")
        for element in try await capability(session, (any UIHierarchyInspection).self).uiElements() {
            let interesting = !element.label.isEmpty || !element.identifier.isEmpty || element.isClickable
            guard all || interesting else { continue }
            var line = String(format: "%.3f %.3f  ", element.center.x, element.center.y)
            if all { line += String(repeating: "  ", count: element.depth) }
            line += element.role
            if !element.label.isEmpty { line += " \"\(element.label.replacingOccurrences(of: "\n", with: " "))\"" }
            if !element.identifier.isEmpty { line += " #\(element.identifier)" }
            var flags: [String] = []
            if element.isClickable { flags.append("clickable") }
            if element.isFocused { flags.append("focused") }
            if !element.isEnabled { flags.append("disabled") }
            if !flags.isEmpty { line += "  [\(flags.joined(separator: ", "))]" }
            print(line)
        }
    case "apps":
        for app in try await capability(session, (any AppManagement).self).listApps() {
            print([app.id, app.name, app.version ?? "", app.isSystem ? "system" : "user", app.isHidden ? "hidden" : ""]
                .joined(separator: "\t"))
        }
    case "info":
        for section in try await capability(session, (any DeviceInfoProvider).self).deviceInfo() {
            print("[\(section.title)]")
            section.rows.forEach { print("  \($0.label): \($0.value)") }
        }
    case "reports":
        for category in ReportCategory.allCases {
            let items = try await capability(session, (any ReportsProvider).self).reports(in: category)
            print("\(category.title): \(items.count)")
            items.prefix(3).forEach { print("  \($0.title) \($0.process ?? "") \($0.date.map { "\($0)" } ?? "")") }
        }
    case "logs":
        let count = rest.first.flatMap(Int.init) ?? 20
        var printed = 0
        for try await entry in capability(session, (any LogStreaming).self).logStream() {
            print("\(entry.date) \(entry.level.rawValue.prefix(1).uppercased()) \(entry.tag): \(entry.message)")
            printed += 1
            if printed >= count { break }
        }
    case "snapshots":
        for snapshot in try await capability(session, (any SnapshotManagement).self).snapshots() {
            print("\(snapshot.id)\t\(snapshot.name)\t\(snapshot.date.map { "\($0)" } ?? "")")
        }
    case "swipe":
        guard rest.count == 4, let v = Optional(rest.compactMap(Double.init)), v.count == 4 else {
            fail("usage: swipe <device> x0 y0 x1 y1")
        }
        let touch = capability(session, (any TouchInput).self)
        try await touch.sendTouches([TouchContact(id: 0, x: v[0], y: v[1])], phase: .began)
        for step in 1...12 {
            let t = Double(step) / 12
            try await Task.sleep(for: .milliseconds(16))
            try await touch.sendTouches([TouchContact(id: 0, x: v[0] + (v[2] - v[0]) * t, y: v[1] + (v[3] - v[1]) * t)],
                                        phase: .moved)
        }
        try await touch.sendTouches([TouchContact(id: 0, x: v[2], y: v[3])], phase: .ended)
    case "scroll":
        guard let dy = rest.first.flatMap(Double.init) else { fail("usage: scroll <device> dy [x y]") }
        let x = rest.count > 2 ? Double(rest[1]) ?? 0.5 : 0.5, y = rest.count > 2 ? Double(rest[2]) ?? 0.5 : 0.5
        let scroll = capability(session, (any ScrollInput).self)
        for _ in 0..<10 {
            try await scroll.sendScroll(dx: 0, dy: dy / 10, x: x, y: y)
            try await Task.sleep(for: .milliseconds(16))
        }
        try await Task.sleep(for: .milliseconds(300))
    case "watch":
        // `watch <device> [seconds] [--frames] [--fold]`: prints size changes, or with --frames every frame's time, size and
        // brightness (to see what a transition looks like frame by frame).
        let seconds = rest.first.flatMap(Double.init) ?? 20
        let everyFrame = rest.contains("--frames")
        // --fold opens a foldable 2 s in and closes it 6 s later, over this same connection.
        if rest.contains("--fold") {
            let control = capability(session, (any FoldControl).self)
            Task {
                try await Task.sleep(for: .seconds(2))
                try await control.setHingeAngle(180)
                print("-- open"); fflush(stdout)
                try await Task.sleep(for: .seconds(6))
                try await control.setHingeAngle(0)
                print("-- close"); fflush(stdout)
            }
        }
        let start = Date.now
        let deadline = start.addingTimeInterval(seconds)
        var last = CGSize.zero
        for try await frame in capability(session, (any DisplayStreaming).self).displayFrames() {
            if everyFrame {
                let ms = Int(Date.now.timeIntervalSince(start) * 1000)
                print("\(ms) ms  \(Int(frame.size.width))x\(Int(frame.size.height))  brightness \(brightness(frame))")
                fflush(stdout)
            } else if frame.size != last {
                last = frame.size
                print("\(Date.now.formatted(date: .omitted, time: .standard))  \(Int(last.width))x\(Int(last.height))")
                fflush(stdout)
            }
            if Date.now > deadline { break }
        }
    case "shake": try await capability(session, (any ShakeSimulation).self).shake()
    case "memory": try await capability(session, (any MemoryWarningSimulation).self).simulateMemoryWarning()
    case "biometric":
        try await capability(session, (any BiometricSimulation).self).simulateBiometric(matching: rest.first != "nomatch")
    case "textsize":
        let control = capability(session, (any AccessibilityControl).self)
        if let raw = rest.first.flatMap(Int.init), let size = TextSize(rawValue: raw) {
            try await control.applyAccessibility(.textSize(size))
        }
        print(try await control.accessibilityState().textSize?.title ?? "unknown")
    case "clipboard":
        let control = capability(session, (any ClipboardSync).self)
        if !rest.isEmpty { try await control.setClipboard(rest.joined(separator: " ")) }
        print(try await control.clipboard())
    default:
        fail("unknown command \(command)")
    }
    exit(0)
} catch let error as DeviceManagerError {
    fail([error.message, error.recovery].compactMap { $0 }.joined(separator: "\n"))
} catch {
    fail("\(error)")
}

/// Waits until the device has finished booting (Android's `sys.boot_completed`; on iOS, `simctl bootstatus`).
func waitUntilRunning(_ id: DeviceID, on platform: any PlatformPlugin, timeout: Double) async throws {
    try await withThrowingTaskGroup(of: Void.self) { group in
        group.addTask {
            var started = false
            for await devices in platform.deviceUpdates() {
                guard let state = devices.first(where: { $0.id == id })?.state else { continue }
                switch state {
                case .booted: return
                case .booting: started = true
                case .shutdown where started: throw DeviceManagerError("\(id) stopped while it was starting.")
                default: break
                }
            }
        }
        group.addTask {
            try await Task.sleep(for: .seconds(timeout))
            throw DeviceManagerError("\(id) didn't finish booting within \(Int(timeout)) seconds.")
        }
        try await group.next()
        group.cancelAll()
    }
}

/// Average brightness (0–255) of a frame, sampled on a grid.
func brightness(_ frame: DisplayFrame) -> Int {
    guard let image = frame.makeCGImage(), let data = image.dataProvider?.data as Data? else { return -1 }
    var total = 0, count = 0
    for row in stride(from: 0, to: image.height, by: max(1, image.height / 24)) {
        for column in stride(from: 0, to: image.width, by: max(1, image.width / 16)) {
            let offset = row * image.bytesPerRow + column * image.bitsPerPixel / 8
            guard offset + 2 < data.count else { continue }
            total += (Int(data[offset]) + Int(data[offset + 1]) + Int(data[offset + 2])) / 3
            count += 1
        }
    }
    return count == 0 ? -1 : total / count
}
