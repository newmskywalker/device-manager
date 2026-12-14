import Foundation
import DeviceManagerCore

/// Pure parsers for adb/shell output. Kept free of I/O so they can be unit-tested.
public enum AndroidParsing {
    /// `getprop` output: `[key]: [value]` per line.
    public static func getprop(_ text: String) -> [String: String] {
        var result: [String: String] = [:]
        for line in text.split(whereSeparator: \.isNewline) {
            guard line.hasPrefix("["), let sep = line.range(of: "]: [") else { continue }
            let key = line[line.index(after: line.startIndex)..<sep.lowerBound]
            var value = line[sep.upperBound...]
            if value.hasSuffix("]") { value = value.dropLast() }
            result[String(key)] = String(value)
        }
        return result
    }

    /// `wm size` → "Physical size: 1080x2400" (an "Override size" line wins).
    public static func wmSize(_ text: String) -> CGSizeValue? {
        var size: CGSizeValue?
        for line in text.split(whereSeparator: \.isNewline) {
            guard let colon = line.lastIndex(of: ":") else { continue }
            let parts = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces).split(separator: "x")
            guard parts.count == 2, let w = Double(parts[0]), let h = Double(parts[1]) else { continue }
            if line.contains("Override") || size == nil { size = CGSizeValue(width: w, height: h) }
        }
        return size
    }

    /// `wm density` → "Physical density: 420".
    public static func wmDensity(_ text: String) -> Double? {
        var density: Double?
        for line in text.split(whereSeparator: \.isNewline) {
            guard let colon = line.lastIndex(of: ":"),
                  let value = Double(line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)) else { continue }
            if line.contains("Override") || density == nil { density = value }
        }
        return density
    }

    /// `pm list packages -f` lines: `package:/data/app/~~x/com.foo-1/base.apk=com.foo`.
    public static func packages(_ text: String) -> [(id: String, path: String)] {
        text.split(whereSeparator: \.isNewline).compactMap { line in
            guard line.hasPrefix("package:") else { return nil }
            let body = line.dropFirst("package:".count)
            guard let eq = body.lastIndex(of: "=") else { return (String(body), "") }
            return (String(body[body.index(after: eq)...]), String(body[..<eq]))
        }
    }

    /// `dumpsys package packages` → versionName per package.
    public static func packageVersions(_ text: String) -> [String: String] {
        var result: [String: String] = [:]
        var current: String?
        for raw in text.split(whereSeparator: \.isNewline) {
            let line = raw.trimmingCharacters(in: .whitespaces)
            if line.hasPrefix("Package ["), let end = line.firstIndex(of: "]") {
                current = String(line[line.index(line.startIndex, offsetBy: 9)..<end])
            } else if line.hasPrefix("versionName="), let package = current, result[package] == nil {
                result[package] = String(line.dropFirst("versionName=".count))
            }
        }
        return result
    }

    /// A readable name from a package id: com.google.android.apps.maps → Maps.
    public static func displayName(forPackage id: String) -> String {
        let ignored: Set<String> = ["com", "android", "google", "apps", "app", "org", "net", "io", "providers", "internal"]
        let parts = id.split(separator: ".").map(String.init)
        let word = parts.reversed().first { !ignored.contains($0.lowercased()) } ?? parts.last ?? id
        return word.prefix(1).uppercased() + word.dropFirst()
    }

    /// One logcat line in `threadtime` format.
    public static func logcat(_ line: String, id: UInt64) -> LogEntry? {
        // 12-12 10:00:00.123  1234  5678 I Tag     : message
        let fields = line.split(separator: " ", maxSplits: 5, omittingEmptySubsequences: true)
        guard fields.count >= 6, fields[0].count == 5, fields[1].contains(":") else { return nil }
        let pid = Int(fields[2])
        let level: LogLevel = switch fields[4] {
        case "V": .verbose
        case "D": .debug
        case "I": .info
        case "W": .warning
        case "E": .error
        case "F", "A": .fatal
        default: .info
        }
        let rest = fields[5]
        let tag: String
        let message: String
        if let colon = rest.range(of: ": ") {
            tag = rest[..<colon.lowerBound].trimmingCharacters(in: .whitespaces)
            message = String(rest[colon.upperBound...])
        } else {
            tag = ""
            message = String(rest)
        }
        return LogEntry(id: id, date: "\(fields[0]) \(fields[1])", level: level, tag: tag, pid: pid, message: message)
    }

    /// `dumpsys dropbox` listing lines: `2026-12-12 10:00:00 data_app_crash (text, 1234 bytes)`
    /// followed by an indented preview line.
    public struct DropboxEntry: Hashable, Sendable {
        public var date: Date
        public var timestamp: String
        public var tag: String
        public var byteCount: Int?
        public var preview: String?
    }

    public static func dropbox(_ text: String) -> [DropboxEntry] {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyy-MM-dd HH:mm:ss"
        var entries: [DropboxEntry] = []
        let pattern = /^(\d{4}-\d\d-\d\d \d\d:\d\d:\d\d) (\S+) \(([^)]*)\)/
        for raw in text.split(whereSeparator: \.isNewline) {
            let line = String(raw)
            if let match = line.firstMatch(of: pattern), let date = formatter.date(from: String(match.1)) {
                let details = String(match.3)
                let bytes = details.firstMatch(of: /(\d+) bytes/).flatMap { Int($0.1) }
                entries.append(DropboxEntry(date: date, timestamp: String(match.1), tag: String(match.2),
                                            byteCount: bytes, preview: nil))
            } else if !entries.isEmpty, entries[entries.count - 1].preview == nil,
                      line.hasPrefix(" ") || line.hasPrefix("\t") {
                let preview = line.trimmingCharacters(in: .whitespaces)
                if !preview.isEmpty { entries[entries.count - 1].preview = preview }
            }
        }
        return entries
    }

    public static func reportCategory(forDropboxTag tag: String) -> ReportCategory? {
        let t = tag.lowercased()
        if t.contains("anr") || t.contains("watchdog") { return .spin }
        if t.contains("crash") || t.contains("tombstone") || t.contains("native") { return .crash }
        if t.hasPrefix("system_server") || t.contains("wtf") || t.contains("strictmode") || t.contains("lowmem") {
            return .diagnostic
        }
        if t.hasPrefix("system_") || t.contains("boot") || t.contains("restart") || t.contains("event_log") { return .log }
        return nil
    }

    /// The process named in a dropbox preview ("Process: com.foo").
    public static func process(fromPreview preview: String?) -> String? {
        guard let preview, let range = preview.range(of: "Process: ") else { return nil }
        return preview[range.upperBound...].split(separator: " ").first.map(String.init)
    }

    /// `adb mdns services` lines: `adb-XXXX-abc\t_adb-tls-pairing._tcp\t192.168.1.5:37000`.
    public static func mdnsServices(_ text: String) -> [(name: String, type: String, address: String)] {
        text.split(whereSeparator: \.isNewline).compactMap { line in
            let fields = line.split(whereSeparator: { $0 == "\t" || $0 == " " }).map(String.init)
            guard fields.count >= 3, fields[1].hasPrefix("_adb") else { return nil }
            return (fields[0], fields[1].trimmingCharacters(in: CharacterSet(charactersIn: ".")), fields[2])
        }
    }

    /// `dumpsys battery` → level and whether any charger is connected.
    public static func battery(_ text: String) -> BatteryStatus? {
        var values: [String: String] = [:]
        for raw in text.split(whereSeparator: \.isNewline) {
            let line = raw.trimmingCharacters(in: .whitespaces)
            guard let colon = line.firstIndex(of: ":") else { continue }
            values[String(line[..<colon])] = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
        }
        guard let level = values["level"].flatMap(Int.init) else { return nil }
        let charging = ["AC powered", "USB powered", "Wireless powered", "Dock powered"].contains { values[$0] == "true" }
        return BatteryStatus(level: level, isCharging: charging)
    }

    /// Font scales matching each text size step.
    public static let fontScales: [TextSize: Double] = [
        .extraSmall: 0.8, .small: 0.85, .medium: 0.9, .large: 1.0, .extraLarge: 1.15, .extraExtraLarge: 1.3,
        .extraExtraExtraLarge: 1.5, .accessibilityMedium: 1.65, .accessibilityLarge: 1.8,
        .accessibilityExtraLarge: 1.9, .accessibilityExtraExtraLarge: 2.0, .accessibilityExtraExtraExtraLarge: 2.2,
    ]

    public static func textSize(forFontScale scale: Double) -> TextSize {
        fontScales.min { abs($0.value - scale) < abs($1.value - scale) }?.key ?? .large
    }

    public static func daltonizerValue(_ filter: ColorFilter) -> Int {
        switch filter {
        case .none: -1
        case .grayscale: 0
        case .protanopia: 11
        case .deuteranopia: 12
        case .tritanopia: 13
        }
    }

    public static func colorFilter(enabled: Bool, value: Int?) -> ColorFilter {
        guard enabled, let value else { return .none }
        return switch value {
        case 0: .grayscale
        case 11: .protanopia
        case 12: .deuteranopia
        case 13: .tritanopia
        default: .none
        }
    }

    /// Maps a normalized point in the displayed (rotated) frame to the device's natural orientation.
    /// `quarterTurns` is the display rotation in 90° counter-clockwise steps (the emulator's SkinRotation).
    public static func naturalPoint(x: Double, y: Double, quarterTurns: Int) -> (x: Double, y: Double) {
        switch ((quarterTurns % 4) + 4) % 4 {
        case 1: (1 - y, x)
        case 2: (1 - x, 1 - y)
        case 3: (y, 1 - x)
        default: (x, y)
        }
    }

    /// Android key codes for keys without a printable character (used for physical devices).
    public static func androidKeyCode(forMacKeyCode code: UInt16) -> Int? {
        switch code {
        case 36, 76: 66      // return → ENTER
        case 51: 67          // delete → DEL
        case 117: 112        // forward delete → FORWARD_DEL
        case 48: 61          // tab
        case 53: 111         // escape
        case 123: 21         // left
        case 124: 22         // right
        case 125: 20         // down
        case 126: 19         // up
        case 115: 122        // home
        case 119: 123        // end
        case 116: 92         // page up
        case 121: 93         // page down
        case 49: 62          // space
        default: nil
        }
    }

    /// Quotes a string for the device shell (`sh`).
    public static func shellQuote(_ text: String) -> String {
        "'" + text.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }
}
