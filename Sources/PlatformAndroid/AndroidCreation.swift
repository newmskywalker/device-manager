import Foundation
import DeviceManagerCore

/// "New Virtual Device…": picks a hardware profile and system image, downloading the image if needed.
struct AndroidDeviceCreator: DeviceCreator {
    unowned let platform: AndroidPlatform

    var title: String { "New Android Virtual Device" }
    var systemImage: String { "smartphone" }

    func formFields() async throws -> [FormField] {
        guard let sdk = platform.sdk else { throw DeviceManagerError("The Android SDK wasn't found.") }
        async let profiles = DeviceProfiles.list(avdmanager: sdk.tool("avdmanager"), sdk: sdk)
        let installed = SystemImage.installed(in: sdk)
        var available: [SystemImage] = []
        if let sdkmanager = sdk.tool("sdkmanager") {
            let installedIDs = Set(installed.map(\.id))
            available = await SystemImage.available(sdkmanager: sdkmanager, sdk: sdk)
                .filter { !installedIDs.contains($0.id) && Int($0.api) ?? 0 >= 30 }
                .sorted(by: SystemImage.newestFirst)
        }
        let images = installed.map { FormChoice(id: $0.id, title: $0.title, group: "Installed") }
            + available.map { FormChoice(id: $0.id, title: $0.title, subtitle: "Download", group: "Available to Download") }
        guard !images.isEmpty else {
            throw DeviceManagerError("No system images are available.", recovery: "Install one with sdkmanager.")
        }
        let profileChoices = await profiles.map { FormChoice(id: $0, title: DeviceProfiles.title($0)) }
        let defaultProfile = profileChoices.first { $0.id == "pixel_9" || $0.id == "pixel_8" || $0.id == "pixel_7" }?.id
            ?? profileChoices.first?.id ?? ""
        let existing = Set(AVD.all().map(\.name))
        var name = "\(DeviceProfiles.title(defaultProfile)) API \(installed.first?.api ?? "")"
            .trimmingCharacters(in: .whitespaces)
        var suffix = 2
        while existing.contains(Self.avdName(name)) {
            name = "\(DeviceProfiles.title(defaultProfile)) API \(installed.first?.api ?? "") (\(suffix))"
            suffix += 1
        }
        return [
            FormField(id: "name", label: "Name", kind: .text(placeholder: "Device name"), defaultValue: name),
            FormField(id: "profile", label: "Hardware", kind: .choice(profileChoices), defaultValue: defaultProfile),
            FormField(id: "image", label: "System Image", kind: .choice(images), defaultValue: images.first?.id ?? "",
                      help: "Images that aren't installed are downloaded first (usually 1–2 GB)."),
            FormField(id: "start", label: "Start after creating", kind: .toggle, defaultValue: "true"),
        ]
    }

    static func avdName(_ name: String) -> String {
        name.replacingOccurrences(of: "[^A-Za-z0-9._-]", with: "_", options: .regularExpression)
    }

    func create(values: [String: String], progress: @escaping @Sendable (String) -> Void) async throws {
        let displayName = (values["name"] ?? "").trimmingCharacters(in: .whitespaces)
        guard !displayName.isEmpty else { throw DeviceManagerError("Enter a name for the device.") }
        let name = Self.avdName(displayName)
        if AVD.all().contains(where: { $0.name == name }) {
            throw DeviceManagerError("A virtual device named “\(displayName)” already exists.")
        }
        guard let imageID = values["image"], let profile = values["profile"], let sdk = platform.sdk else {
            throw DeviceManagerError("Choose a hardware profile and system image.")
        }
        let parts = imageID.split(separator: ";").map(String.init)
        guard parts.count == 4 else { throw DeviceManagerError("Invalid system image.") }
        let installed = SystemImage.installed(in: sdk).contains { $0.id == imageID }
        let image = SystemImage(api: String(parts[1].dropFirst("android-".count)), tag: parts[2], abi: parts[3],
                                installed: installed, description: "")
        try await platform.createAVD(name: name, profile: profile, image: image, progress: progress)
        if displayName != name { try? platform.renameAVD(name, to: displayName) }
        if values["start"] == "true" {
            progress("Starting…")
            try await platform.startAVD(name)
        }
    }
}

/// Wireless debugging: pair with a code, or connect to an already-paired device.
struct WirelessPairer: DevicePairer {
    unowned let platform: AndroidPlatform

    var title: String { "Pair Android Device over Wi-Fi" }
    var instructions: String {
        "On the device, open Settings › Developer options › Wireless debugging and choose “Pair device with pairing code”. "
            + "Select it below (or enter its IP address and port), then enter the six-digit code. "
            + "The Mac and the device must be on the same network."
    }

    func discover() -> AsyncStream<[PairableDevice]> {
        AsyncStream { continuation in
            let task = Task {
                while !Task.isCancelled {
                    if let adb = try? platform.adb(), let output = try? await adb.cli(["mdns", "services"]) {
                        let devices = AndroidParsing.mdnsServices(output).map { service in
                            let pairing = service.type.contains("pairing")
                            return PairableDevice(
                                id: "\(service.type)/\(service.address)",
                                name: service.name + (pairing ? " (ready to pair)" : " (paired)"),
                                address: service.address)
                        }
                        continuation.yield(devices)
                    }
                    try? await Task.sleep(for: .seconds(2))
                }
                continuation.finish()
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }

    func pair(address: String, code: String) async throws {
        let output = try await platform.adb().cli(["pair", address, code])
        guard output.lowercased().contains("successfully paired") else {
            throw DeviceManagerError("Pairing failed.", recovery: output.trimmingCharacters(in: .whitespacesAndNewlines))
        }
        // The connect service advertises separately; adb usually connects on its own after pairing.
        try? await Task.sleep(for: .seconds(2))
    }

    func connect(address: String) async throws {
        let output = try await platform.adb().cli(["connect", address])
        guard output.contains("connected to") else {
            throw DeviceManagerError("Couldn't connect to \(address).",
                              recovery: output.trimmingCharacters(in: .whitespacesAndNewlines))
        }
    }
}
