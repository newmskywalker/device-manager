import Foundation
import DeviceManagerCore

/// `simctl list --json` output.
struct SimctlList: Decodable, Sendable {
    var devicetypes: [SimDeviceType]?
    var runtimes: [SimRuntime]?
    var devices: [String: [SimDeviceRecord]]?
}

struct SimDeviceType: Decodable, Hashable, Sendable {
    var identifier: String
    var name: String
    var productFamily: String?
    var bundlePath: String?
    var modelIdentifier: String?
}

struct SimRuntime: Decodable, Hashable, Sendable {
    var identifier: String
    var name: String
    var version: String?
    var buildversion: String?
    var platform: String?
    var isAvailable: Bool?
    var supportedDeviceTypes: [SimDeviceType]?
}

struct SimDeviceRecord: Decodable, Hashable, Sendable {
    var udid: String
    var name: String
    var state: String
    var isAvailable: Bool?
    var deviceTypeIdentifier: String?
    var dataPath: String?
    var logPath: String?
    var lastBootedAt: String?
}

/// Screen and sensor details read from a device type's bundle (`capabilities.plist` and `profile.plist`).
struct SimDeviceProfile: Hashable, Sendable {
    var pixelSize: CGSizeValue?
    var scale: Double?
    /// Pixels per inch.
    var pitch: Double?
    /// Screen corner radius in points.
    var cornerRadius: Double?
    var biometric: BiometricKind?
    var hasHomeButton = false
    /// How many 90° clockwise turns each screen's framebuffer needs to be upright, by screen ID. Most screens
    /// are stored upright; the iPhone Duo's inner screen is stored on its side.
    var screenTurns: [UInt32: Int] = [:]
    /// The foldable's inner screen (lit while it's open). `nil` for devices with one built-in screen.
    var innerScreenID: UInt32?
    /// Each built-in screen's outline as stored in its framebuffer, by screen ID.
    var screenShapes: [UInt32: ScreenShape] = [:]

    var isFoldable: Bool { innerScreenID != nil }

    var cornerFraction: Double {
        guard let size = pixelSize, let radius = cornerRadius, let scale, radius > 0 else { return 0.02 }
        return min(0.5, radius * scale / min(size.width, size.height))
    }

    static func load(bundlePath: String) -> SimDeviceProfile {
        let resources = URL(fileURLWithPath: bundlePath).appendingPathComponent("Contents/Resources")
        let capabilities = plist(resources.appendingPathComponent("capabilities.plist"))
        let profile = plist(resources.appendingPathComponent("profile.plist"))
        return parse(capabilities: capabilities, profile: profile)
    }

    static func parse(capabilities: [String: Any], profile: [String: Any]) -> SimDeviceProfile {
        var result = SimDeviceProfile()
        let caps = capabilities["capabilities"] as? [String: Any] ?? [:]
        if let screen = caps["ScreenDimensionsCapability"] as? [String: Any],
           let width = number(screen["main-screen-width"]), let height = number(screen["main-screen-height"]) {
            result.pixelSize = CGSizeValue(width: width, height: height)
            result.scale = number(screen["main-screen-scale"])
            result.pitch = number(screen["main-screen-pitch"])
        }
        if let displays = caps["displays"] as? [[String: Any]], let main = displays.first {
            // Foldables round only the outer corners, so take the largest.
            result.cornerRadius = ["cornerRadiusUL", "cornerRadiusUR", "cornerRadiusLL", "cornerRadiusLR"]
                .compactMap { number(main[$0]) }.max()
            // Other entries are external outputs (TV out, CarPlay); a foldable has two built-in screens.
            let builtIn = displays.filter { $0["displayType"] as? String == "integrated" }
            if builtIn.count > 1, let inner = builtIn.max(by: { area($0) < area($1) }), let id = number(inner["screenID"]) {
                result.innerScreenID = UInt32(id)
            }
            for display in builtIn {
                guard let id = number(display["screenID"]), let width = number(display["width"]),
                      let height = number(display["height"]) else { continue }
                let corners = ["cornerRadiusUL", "cornerRadiusUR", "cornerRadiusLR", "cornerRadiusLL"]
                    .compactMap { number(display[$0]) }
                let scale = number(display["scale"]) ?? 1
                if let shape = ScreenShape.from(corners: corners.map { $0 * scale }, shortSide: min(width, height)) {
                    result.screenShapes[UInt32(id)] = shape
                }
            }
            for display in displays {
                guard let id = number(display["screenID"]), let rotation = number(display["nativeRotation"]),
                      rotation != 0 else { continue }
                result.screenTurns[UInt32(id)] = ((360 - Int(rotation)) / 90) % 4
            }
            if result.pixelSize == nil, let width = number(main["width"]), let height = number(main["height"]) {
                result.pixelSize = CGSizeValue(width: width, height: height)
                result.scale = number(main["scale"])
                result.pitch = number(main["hdpi"])
            }
        }
        if result.cornerRadius == nil { result.cornerRadius = number(caps["DeviceCornerRadius"]) }
        // HomeButtonType 0 is a physical home button; later values are gesture-based.
        if let type = number(caps["HomeButtonType"]) { result.hasHomeButton = type == 0 }
        let features = profile["supportedFeatures"] as? [String: Any] ?? [:]
        if features["com.apple.pearl-id"] as? Bool == true {
            result.biometric = .faceID
        } else if features["com.apple.touch-id"] as? Bool == true {
            result.biometric = .touchID
        }
        return result
    }

    private static func area(_ display: [String: Any]) -> Double {
        (number(display["width"]) ?? 0) * (number(display["height"]) ?? 0)
    }

    private static func plist(_ url: URL) -> [String: Any] {
        guard let data = try? Data(contentsOf: url),
              let value = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any]
        else { return [:] }
        return value
    }

    private static func number(_ value: Any?) -> Double? {
        switch value {
        case let number as NSNumber: number.doubleValue
        case let string as String: Double(string)
        default: nil
        }
    }
}

enum SimulatorParsing {
    static func deviceState(_ state: String) -> DeviceState {
        switch state.lowercased() {
        case "booted": .booted
        case "booting", "creating": .booting
        case "shutting down": .shuttingDown
        case "shutdown": .shutdown
        default: .offline
        }
    }

    /// How far the device is turned from portrait, in 90° counter-clockwise steps (`DisplayFrame.quarterTurns`).
    /// The framebuffer stays in portrait and iOS draws turned content into it, so showing it upright takes the
    /// opposite number of turns.
    static func counterClockwiseTurns(_ orientation: DeviceOrientation) -> Int {
        switch orientation {
        case .portrait: 0
        case .landscapeLeft: 1
        case .portraitUpsideDown: 2
        case .landscapeRight: 3
        }
    }

    /// Clockwise turns that show a screen upright: its stored rotation plus the device's orientation.
    static func uprightTurns(screen: Int, orientation: DeviceOrientation) -> Int {
        (screen + 4 - counterClockwiseTurns(orientation)) % 4
    }

    /// Reads `devicectl device orientation get --json-output -`. Face up and face down count as portrait.
    static func orientation(fromDevicectlJSON data: Data) -> DeviceOrientation? {
        guard let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let result = root["result"] as? [String: Any],
              let name = (result["deviceOrientationNonFlat"] ?? result["deviceOrientation"]) as? String
        else { return nil }
        return DeviceOrientation(rawValue: name) ?? .portrait
    }

    static func formFactor(family: String?) -> FormFactor {
        switch family?.lowercased() ?? "" {
        case "iphone": .phone
        case "ipad": .tablet
        case "apple watch": .watch
        case "apple tv": .tv
        case let other where other.contains("vision"): .xr
        default: .phone
        }
    }

    /// Runtimes that Device Manager shows: iOS (which includes iPadOS devices).
    static func isSupported(_ runtime: SimRuntime) -> Bool {
        let platform = runtime.platform ?? runtime.name.components(separatedBy: " ").first ?? ""
        return platform == "iOS"
    }

    /// The runtime's version from its name ("iOS 27.2" → "27.2").
    static func version(of runtime: SimRuntime) -> String {
        runtime.version ?? runtime.name.components(separatedBy: " ").dropFirst().joined(separator: " ")
    }

    /// Parses `simctl listapps` output (an OpenStep-style property list keyed by bundle identifier).
    static func apps(from output: Data) -> [AppInfo] {
        guard let plist = try? PropertyListSerialization.propertyList(from: output, format: nil) as? [String: Any]
        else { return [] }
        return plist.compactMap { id, value -> AppInfo? in
            guard let info = value as? [String: Any] else { return nil }
            let name = (info["CFBundleDisplayName"] as? String) ?? (info["CFBundleName"] as? String) ?? id
            let type = info["ApplicationType"] as? String ?? ""
            let isSystem = type == "System"
            let isDeveloper = flag(info["IsDeveloperApp"]) || type == "User"
            return AppInfo(
                id: id, name: name, version: info["CFBundleShortVersionString"] as? String,
                isSystem: isSystem, isDebuggable: isDeveloper, isHidden: flag(info["IsHidden"]),
                path: (info["Bundle"] as? String).flatMap { URL(string: $0)?.path })
        }
        .sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
    }

    private static func flag(_ value: Any?) -> Bool {
        switch value {
        case let number as NSNumber: number.boolValue
        case let string as String: string == "1" || string.lowercased() == "true" || string.lowercased() == "yes"
        default: false
        }
    }

    // MARK: Text size

    static let contentSizes: [(TextSize, String)] = [
        (.extraSmall, "extra-small"), (.small, "small"), (.medium, "medium"), (.large, "large"),
        (.extraLarge, "extra-large"), (.extraExtraLarge, "extra-extra-large"),
        (.extraExtraExtraLarge, "extra-extra-extra-large"), (.accessibilityMedium, "accessibility-medium"),
        (.accessibilityLarge, "accessibility-large"), (.accessibilityExtraLarge, "accessibility-extra-large"),
        (.accessibilityExtraExtraLarge, "accessibility-extra-extra-large"),
        (.accessibilityExtraExtraExtraLarge, "accessibility-extra-extra-extra-large"),
    ]

    static func textSize(fromContentSize value: String) -> TextSize? {
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        return contentSizes.first { $0.1 == trimmed }?.0
    }

    static func contentSize(for size: TextSize) -> String {
        contentSizes.first { $0.0 == size }?.1 ?? "large"
    }

    // MARK: Logs

    /// Parses one line of `log stream --style ndjson`.
    static func logEntry(fromJSONLine line: String, id: UInt64) -> LogEntry? {
        guard line.hasPrefix("{"), let data = line.data(using: .utf8),
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let message = json["eventMessage"] as? String
        else { return nil }
        let level: LogLevel = switch (json["messageType"] as? String ?? "").lowercased() {
        case "debug": .debug
        case "info": .info
        case "error": .error
        case "fault": .fatal
        default: .info
        }
        let process = (json["processImagePath"] as? String).map { ($0 as NSString).lastPathComponent }
        let subsystem = json["subsystem"] as? String
        let tag = [process, subsystem.flatMap { $0.isEmpty ? nil : $0 }].compactMap { $0 }.joined(separator: " · ")
        var date = json["timestamp"] as? String ?? ""
        // "2026-12-12 21:55:01.123456-0800" → "21:55:01.123"
        if let space = date.firstIndex(of: " ") {
            date = String(date[date.index(after: space)...].prefix(12))
        }
        return LogEntry(id: id, date: date, level: level, tag: tag, pid: json["processID"] as? Int, message: message)
    }

    // MARK: Keyboard

    /// USB HID usage (keyboard page) for a macOS virtual key code.
    static func hidUsage(forMacKeyCode code: UInt16) -> UInt32? { macKeyToHID[code] }

    private static let macKeyToHID: [UInt16: UInt32] = [
        0x00: 0x04, 0x0B: 0x05, 0x08: 0x06, 0x02: 0x07, 0x0E: 0x08, 0x03: 0x09, 0x05: 0x0A, 0x04: 0x0B,
        0x22: 0x0C, 0x26: 0x0D, 0x28: 0x0E, 0x25: 0x0F, 0x2E: 0x10, 0x2D: 0x11, 0x1F: 0x12, 0x23: 0x13,
        0x0C: 0x14, 0x0F: 0x15, 0x01: 0x16, 0x11: 0x17, 0x20: 0x18, 0x09: 0x19, 0x0D: 0x1A, 0x07: 0x1B,
        0x10: 0x1C, 0x06: 0x1D,
        0x12: 0x1E, 0x13: 0x1F, 0x14: 0x20, 0x15: 0x21, 0x17: 0x22, 0x16: 0x23, 0x1A: 0x24, 0x1C: 0x25,
        0x19: 0x26, 0x1D: 0x27,
        0x24: 0x28, 0x35: 0x29, 0x33: 0x2A, 0x30: 0x2B, 0x31: 0x2C, 0x1B: 0x2D, 0x18: 0x2E, 0x21: 0x2F,
        0x1E: 0x30, 0x2A: 0x31, 0x29: 0x33, 0x27: 0x34, 0x32: 0x35, 0x2B: 0x36, 0x2F: 0x37, 0x2C: 0x38,
        0x39: 0x39,
        0x7A: 0x3A, 0x78: 0x3B, 0x63: 0x3C, 0x76: 0x3D, 0x60: 0x3E, 0x61: 0x3F, 0x62: 0x40, 0x64: 0x41,
        0x65: 0x42, 0x6D: 0x43, 0x67: 0x44, 0x6F: 0x45,
        0x73: 0x4A, 0x74: 0x4B, 0x75: 0x4C, 0x77: 0x4D, 0x79: 0x4E,
        0x7C: 0x4F, 0x7B: 0x50, 0x7D: 0x51, 0x7E: 0x52,
        0x4C: 0x58, 0x0A: 0x64,
        0x3B: 0xE0, 0x38: 0xE1, 0x3A: 0xE2, 0x37: 0xE3, 0x3E: 0xE4, 0x3C: 0xE5, 0x3D: 0xE6, 0x36: 0xE7,
    ]

    /// HID usage and whether Shift is needed to type a character on a US keyboard.
    static func hidKey(for character: Character) -> (usage: UInt32, shift: Bool)? {
        if let letter = character.asciiValue, (UInt8(ascii: "a")...UInt8(ascii: "z")).contains(letter) {
            return (0x04 + UInt32(letter - UInt8(ascii: "a")), false)
        }
        if let letter = character.asciiValue, (UInt8(ascii: "A")...UInt8(ascii: "Z")).contains(letter) {
            return (0x04 + UInt32(letter - UInt8(ascii: "A")), true)
        }
        return symbolKeys[character]
    }

    private static let symbolKeys: [Character: (usage: UInt32, shift: Bool)] = [
        "1": (0x1E, false), "2": (0x1F, false), "3": (0x20, false), "4": (0x21, false), "5": (0x22, false),
        "6": (0x23, false), "7": (0x24, false), "8": (0x25, false), "9": (0x26, false), "0": (0x27, false),
        "!": (0x1E, true), "@": (0x1F, true), "#": (0x20, true), "$": (0x21, true), "%": (0x22, true),
        "^": (0x23, true), "&": (0x24, true), "*": (0x25, true), "(": (0x26, true), ")": (0x27, true),
        "\n": (0x28, false), "\r": (0x28, false), "\t": (0x2B, false), " ": (0x2C, false),
        "-": (0x2D, false), "_": (0x2D, true), "=": (0x2E, false), "+": (0x2E, true),
        "[": (0x2F, false), "{": (0x2F, true), "]": (0x30, false), "}": (0x30, true),
        "\\": (0x31, false), "|": (0x31, true), ";": (0x33, false), ":": (0x33, true),
        "'": (0x34, false), "\"": (0x34, true), "`": (0x35, false), "~": (0x35, true),
        ",": (0x36, false), "<": (0x36, true), ".": (0x37, false), ">": (0x37, true),
        "/": (0x38, false), "?": (0x38, true),
    ]

    /// Parses `simctl status_bar <udid> list`: "Battery State: 1, Battery Level: 42, …" (0 discharging, 1 charging,
    /// 2 charged). Nil when the battery isn't overridden.
    static func batteryOverride(fromStatusBarList output: String) -> BatteryStatus? {
        guard let line = output.split(separator: "\n").first(where: { $0.contains("Battery Level:") }) else { return nil }
        func number(after label: String) -> Int? {
            guard let range = line.range(of: label) else { return nil }
            return Int(line[range.upperBound...].prefix { $0 == " " || $0.isNumber }.trimmingCharacters(in: .whitespaces))
        }
        guard let level = number(after: "Battery Level:") else { return nil }
        let state = number(after: "Battery State:") ?? 0
        return BatteryStatus(level: level, isCharging: state == 1 || state == 2)
    }
}
