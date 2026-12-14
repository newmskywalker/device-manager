import Foundation
import DeviceManagerCore

/// Locates the Android SDK and its tools.
public struct AndroidSDK: Sendable, Hashable {
    public var root: URL

    public var adb: URL { root.appendingPathComponent("platform-tools/adb") }
    public var emulator: URL { root.appendingPathComponent("emulator/emulator") }
    public var systemImagesDirectory: URL { root.appendingPathComponent("system-images") }

    /// `avdmanager`/`sdkmanager` live in cmdline-tools (several possible layouts) or on PATH via Homebrew.
    public func tool(_ name: String) -> URL? {
        let fm = FileManager.default
        var candidates = [
            root.appendingPathComponent("cmdline-tools/latest/bin/\(name)"),
            root.appendingPathComponent("cmdline-tools/bin/\(name)"),
            root.appendingPathComponent("tools/bin/\(name)"),
        ]
        if let versions = try? fm.contentsOfDirectory(atPath: root.appendingPathComponent("cmdline-tools").path) {
            candidates += versions.sorted().reversed().map {
                root.appendingPathComponent("cmdline-tools/\($0)/bin/\(name)")
            }
        }
        candidates += ["/opt/homebrew/bin/\(name)", "/usr/local/bin/\(name)"].map { URL(fileURLWithPath: $0) }
        return candidates.first { fm.isExecutableFile(atPath: $0.path) }
    }

    public var hasPlatformTools: Bool { FileManager.default.isExecutableFile(atPath: adb.path) }
    public var hasEmulator: Bool { FileManager.default.isExecutableFile(atPath: emulator.path) }

    /// Finds the SDK from an explicit path, environment variables or common install locations.
    public static func locate(preferred: String? = nil) -> AndroidSDK? {
        let env = ProcessInfo.processInfo.environment
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        let candidates = [
            preferred, env["ANDROID_HOME"], env["ANDROID_SDK_ROOT"],
            "\(home)/Library/Android/sdk",
            "/opt/homebrew/share/android-commandlinetools",
            "/usr/local/share/android-commandlinetools",
            "/opt/homebrew/share/android-sdk",
            "/usr/local/share/android-sdk",
        ].compactMap { $0 }.filter { !$0.isEmpty }
        let fm = FileManager.default
        for path in candidates {
            let url = URL(fileURLWithPath: path)
            if fm.fileExists(atPath: url.appendingPathComponent("platform-tools").path)
                || fm.fileExists(atPath: url.appendingPathComponent("emulator").path) {
                return AndroidSDK(root: url)
            }
        }
        return nil
    }

    public var environment: [String: String] {
        var environment = ["ANDROID_HOME": root.path, "ANDROID_SDK_ROOT": root.path]
        if let javaHome = Self.javaHome { environment["JAVA_HOME"] = javaHome.path }
        return environment
    }

    /// The SDK's Java tools (avdmanager, sdkmanager) need a JDK 17+. Apps launched from Finder don't inherit a
    /// shell's JAVA_HOME and /usr/bin/java is only a stub, so look where JDKs are usually installed.
    static let javaHome: URL? = {
        let fm = FileManager.default
        func valid(_ path: String) -> URL? {
            fm.isExecutableFile(atPath: path + "/bin/java") ? URL(fileURLWithPath: path) : nil
        }
        if let env = ProcessInfo.processInfo.environment["JAVA_HOME"], let url = valid(env) { return url }
        let home = fm.homeDirectoryForCurrentUser.path
        var candidates = [
            "/Applications/Android Studio.app/Contents/jbr/Contents/Home",
            home + "/Applications/Android Studio.app/Contents/jbr/Contents/Home",
        ]
        for root in ["/Library/Java/JavaVirtualMachines", home + "/Library/Java/JavaVirtualMachines"] {
            let jdks = (try? fm.contentsOfDirectory(atPath: root)) ?? []
            candidates += jdks.sorted(by: >).map { "\(root)/\($0)/Contents/Home" }
        }
        for prefix in ["/opt/homebrew/opt", "/usr/local/opt"] {
            candidates += ["openjdk", "openjdk@21", "openjdk@17"].map { "\(prefix)/\($0)/libexec/openjdk.jdk/Contents/Home" }
        }
        return candidates.lazy.compactMap(valid).first
    }()
}

/// Reads `key=value` files used by the SDK (AVD .ini, config.ini, source.properties, discovery files).
enum IniFile {
    static func parse(_ text: String) -> [String: String] {
        var result: [String: String] = [:]
        for line in text.split(whereSeparator: \.isNewline) {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            guard !trimmed.hasPrefix("#"), let equals = trimmed.firstIndex(of: "=") else { continue }
            let key = trimmed[..<equals].trimmingCharacters(in: .whitespaces)
            let value = trimmed[trimmed.index(after: equals)...].trimmingCharacters(in: .whitespaces)
            result[key] = value
        }
        return result
    }

    static func read(_ url: URL) -> [String: String] {
        (try? String(contentsOf: url, encoding: .utf8)).map(parse) ?? [:]
    }

    static func write(_ values: [String: String], to url: URL) throws {
        let text = values.keys.sorted().map { "\($0)=\(values[$0]!)" }.joined(separator: "\n") + "\n"
        try text.write(to: url, atomically: true, encoding: .utf8)
    }
}

/// An Android Virtual Device defined in ~/.android/avd.
public struct AVD: Hashable, Sendable {
    public var name: String
    public var directory: URL
    public var config: [String: String]

    public var displayName: String { config["avd.ini.displayname"].flatMap { $0.isEmpty ? nil : $0 } ?? name.replacingOccurrences(of: "_", with: " ") }
    public var apiLevel: String {
        if let sysdir = config["image.sysdir.1"], let range = sysdir.range(of: #"android-([^/]+)"#, options: .regularExpression) {
            return String(sysdir[range].dropFirst("android-".count))
        }
        return config["target"]?.replacingOccurrences(of: "android-", with: "") ?? ""
    }
    public var tagID: String { config["tag.id"] ?? "" }
    public var abi: String { config["abi.type"] ?? "" }
    public var deviceName: String { config["hw.device.name"] ?? "" }
    public var displaySize: CGSizeValue? {
        guard let w = config["hw.lcd.width"].flatMap(Double.init), let h = config["hw.lcd.height"].flatMap(Double.init)
        else { return nil }
        return CGSizeValue(width: w, height: h)
    }
    public var density: Double? { config["hw.lcd.density"].flatMap(Double.init) }

    public var formFactor: FormFactor {
        let tag = tagID.lowercased()
        let device = deviceName.lowercased()
        if tag.contains("wear") || device.contains("wear") { return .watch }
        if tag.contains("tv") || device.contains("tv") { return .tv }
        if tag.contains("automotive") || device.contains("automotive") { return .automotive }
        if tag.contains("xr") { return .xr }
        if device.contains("fold") { return .foldable }
        if device.contains("tablet") || device.contains("desktop") { return .tablet }
        if let size = displaySize, let density, min(size.width, size.height) / density * 160 >= 600 { return .tablet }
        return .phone
    }

    public var avdDirectory: URL { directory.deletingLastPathComponent() }

    public static var avdHome: URL {
        if let env = ProcessInfo.processInfo.environment["ANDROID_AVD_HOME"] { return URL(fileURLWithPath: env) }
        return FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".android/avd")
    }

    /// Lists AVDs by reading `<name>.ini` files and each AVD's `config.ini`.
    public static func all(in home: URL = avdHome) -> [AVD] {
        let fm = FileManager.default
        guard let entries = try? fm.contentsOfDirectory(at: home, includingPropertiesForKeys: nil) else { return [] }
        return entries.filter { $0.pathExtension == "ini" }.compactMap { ini in
            let name = ini.deletingPathExtension().lastPathComponent
            let pointer = IniFile.read(ini)
            var directory = pointer["path"].map { URL(fileURLWithPath: $0) }
                ?? home.appendingPathComponent("\(name).avd")
            if !fm.fileExists(atPath: directory.path), let rel = pointer["path.rel"] {
                directory = home.deletingLastPathComponent().appendingPathComponent(rel)
            }
            guard fm.fileExists(atPath: directory.path) else { return nil }
            let config = IniFile.read(directory.appendingPathComponent("config.ini"))
            return AVD(name: name, directory: directory, config: config)
        }
        .sorted { $0.name < $1.name }
    }

    public var snapshotsDirectory: URL { directory.appendingPathComponent("snapshots") }
}

/// A running emulator found via its discovery file.
public struct RunningEmulator: Hashable, Sendable {
    public var pid: Int32
    public var avdName: String
    public var consolePort: Int
    public var grpcPort: Int
    public var grpcToken: String?

    public var serial: String { "emulator-\(consolePort)" }

    public static var discoveryDirectory: URL {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Caches/TemporaryItems/avd/running")
    }

    /// Emulators that are alive and expose gRPC, keyed by AVD name.
    public static func discover() -> [String: RunningEmulator] {
        let fm = FileManager.default
        guard let files = try? fm.contentsOfDirectory(at: discoveryDirectory, includingPropertiesForKeys: nil) else {
            return [:]
        }
        var result: [String: RunningEmulator] = [:]
        for file in files where file.lastPathComponent.hasPrefix("pid_") && file.pathExtension == "ini" {
            let pidText = file.deletingPathExtension().lastPathComponent.dropFirst(4)
            guard let pid = Int32(pidText), kill(pid, 0) == 0 else { continue }
            if let emulator = parse(IniFile.read(file), pid: pid) { result[emulator.avdName] = emulator }
        }
        return result
    }

    /// `avd.id` is the AVD's file name; `avd.name` is its display name when one is set (a renamed AVD),
    /// so match on the id and fall back to the name for older emulators that don't write one.
    static func parse(_ values: [String: String], pid: Int32) -> RunningEmulator? {
        guard let name = values["avd.id"] ?? values["avd.name"], let port = values["grpc.port"].flatMap(Int.init),
              let console = values["port.serial"].flatMap(Int.init) else { return nil }
        return RunningEmulator(pid: pid, avdName: name, consolePort: console, grpcPort: port,
                               grpcToken: values["grpc.token"])
    }
}

/// An installed system image (`system-images/android-<api>/<tag>/<abi>`).
public struct SystemImage: Hashable, Sendable, Identifiable {
    public var api: String
    public var tag: String
    public var abi: String
    public var installed: Bool
    public var description: String

    public var id: String { "system-images;android-\(api);\(tag);\(abi)" }

    public var title: String {
        let tagTitle: String = switch tag {
        case "google_apis": "Google APIs"
        case "google_apis_playstore": "Google Play"
        case "default": "AOSP"
        case "android-tv", "google-tv": "Android TV"
        case "android-wear", "wear": "Wear OS"
        case "android-automotive", "android-automotive-playstore": "Automotive"
        default: tag.replacingOccurrences(of: "_", with: " ").capitalized
        }
        return "API \(api) · \(tagTitle) · \(abi)"
    }

    public static func installed(in sdk: AndroidSDK) -> [SystemImage] {
        let fm = FileManager.default
        var images: [SystemImage] = []
        let root = sdk.systemImagesDirectory
        for platform in (try? fm.contentsOfDirectory(atPath: root.path)) ?? [] where platform.hasPrefix("android-") {
            let api = String(platform.dropFirst("android-".count))
            for tag in (try? fm.contentsOfDirectory(atPath: root.appendingPathComponent(platform).path)) ?? [] {
                let tagDir = root.appendingPathComponent(platform).appendingPathComponent(tag)
                for abi in (try? fm.contentsOfDirectory(atPath: tagDir.path)) ?? [] {
                    let props = IniFile.read(tagDir.appendingPathComponent(abi).appendingPathComponent("source.properties"))
                    guard !props.isEmpty || fm.fileExists(atPath: tagDir.appendingPathComponent(abi).appendingPathComponent("system.img").path)
                    else { continue }
                    images.append(SystemImage(api: api, tag: tag, abi: abi, installed: true,
                                              description: props["SystemImage.TagDisplay"] ?? ""))
                }
            }
        }
        return images.sorted(by: SystemImage.newestFirst)
    }

    /// Parses `sdkmanager --list` for downloadable system images matching the host ABI.
    public static func available(sdkmanager: URL, sdk: AndroidSDK) async -> [SystemImage] {
        guard let result = try? await Subprocess.run(sdkmanager, ["--list", "--sdk_root=\(sdk.root.path)"],
                                                    environment: sdk.environment) else { return [] }
        var images: Set<SystemImage> = []
        for line in result.output.split(whereSeparator: \.isNewline) {
            let columns = line.split(separator: "|").map { $0.trimmingCharacters(in: .whitespaces) }
            guard let id = columns.first, id.hasPrefix("system-images;") else { continue }
            let parts = id.split(separator: ";").map(String.init)
            guard parts.count == 4, parts[3] == hostABI else { continue }
            images.insert(SystemImage(api: String(parts[1].dropFirst("android-".count)), tag: parts[2], abi: parts[3],
                                      installed: false, description: columns.count > 2 ? columns[2] : ""))
        }
        return Array(images)
    }

    /// Newest API level first, then by tag.
    public static func newestFirst(_ a: SystemImage, _ b: SystemImage) -> Bool {
        let order = a.api.compare(b.api, options: .numeric)
        if order != .orderedSame { return order == .orderedDescending }
        return a.tag < b.tag
    }

    public static var hostABI: String {
        #if arch(arm64)
        "arm64-v8a"
        #else
        "x86_64"
        #endif
    }
}

/// Hardware profiles from `avdmanager list device -c`.
enum DeviceProfiles {
    static let fallback = ["pixel_9", "pixel_9_pro", "pixel_8", "pixel_7", "pixel_7_pro", "pixel_fold", "pixel_tablet",
                           "medium_phone", "small_phone", "medium_tablet", "tv_1080p", "wearos_large_round",
                           "automotive_1024p_landscape", "resizable"]

    static func list(avdmanager: URL?, sdk: AndroidSDK) async -> [String] {
        guard let avdmanager,
              let result = try? await Subprocess.run(avdmanager, ["list", "device", "-c"], environment: sdk.environment),
              result.succeeded else { return fallback }
        let ids = result.output.split(whereSeparator: \.isNewline).map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty && !$0.contains(" ") && !$0.hasPrefix("Error") }
        return ids.isEmpty ? fallback : ids
    }

    static func title(_ id: String) -> String {
        id.split(separator: "_").map { word in
            let w = String(word)
            return ["tv", "xl", "xr"].contains(w) ? w.uppercased() : w.prefix(1).uppercased() + w.dropFirst()
        }.joined(separator: " ")
    }
}
