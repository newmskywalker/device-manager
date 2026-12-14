import Foundation
import DeviceManagerCore

/// "New iOS Simulator…": a name, a device type and an iOS runtime, created with `simctl create`.
struct SimulatorCreator: DeviceCreator {
    weak var platform: SimulatorPlatform?

    var title: String { "iOS Simulator" }
    var systemImage: String { "iphone" }

    func formFields() async throws -> [FormField] {
        guard let platform else { return [] }
        if platform.catalog.runtimes.isEmpty { await platform.refresh() }
        let (types, runtimes) = platform.catalog
        let iosRuntimes = runtimes.filter { SimulatorParsing.isSupported($0) && $0.isAvailable != false }
            .sorted { $0.name.localizedStandardCompare($1.name) == .orderedDescending }
        guard let newest = iosRuntimes.first else {
            throw DeviceManagerError("No iOS simulator runtime is installed.",
                              recovery: "Download the iOS platform from Device Manager's setup banner or Xcode's settings.")
        }
        let supported = Set(iosRuntimes.flatMap { $0.supportedDeviceTypes ?? [] }.map(\.identifier))
        let deviceTypes = types.filter { supported.contains($0.identifier) }
            .sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
        let defaultType = (newest.supportedDeviceTypes ?? []).last { $0.productFamily == "iPhone" }?.identifier
            ?? deviceTypes.first?.identifier ?? ""
        return [
            FormField(id: "name", label: "Name", kind: .text(placeholder: "Defaults to the device type")),
            FormField(id: "type", label: "Device Type", kind: .choice(deviceTypes.map {
                FormChoice(id: $0.identifier, title: $0.name, group: $0.productFamily)
            }), defaultValue: defaultType),
            FormField(id: "runtime", label: "OS Version", kind: .choice(iosRuntimes.map {
                FormChoice(id: $0.identifier, title: $0.name, subtitle: $0.buildversion)
            }), defaultValue: newest.identifier),
        ]
    }

    func create(values: [String: String], progress: @escaping @Sendable (String) -> Void) async throws {
        guard let platform else { return }
        let simctl = try platform.requireSimctl()
        let (types, runtimes) = platform.catalog
        guard let typeID = values["type"], let type = types.first(where: { $0.identifier == typeID }) else {
            throw DeviceManagerError("Choose a device type.")
        }
        guard let runtimeID = values["runtime"], let runtime = runtimes.first(where: { $0.identifier == runtimeID })
        else { throw DeviceManagerError("Choose an OS version.") }
        if let supported = runtime.supportedDeviceTypes, !supported.contains(where: { $0.identifier == typeID }) {
            throw DeviceManagerError("\(runtime.name) doesn't support \(type.name).",
                              recovery: "Choose another OS version or device type.")
        }
        let trimmed = values["name"]?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let name = trimmed.isEmpty ? type.name : trimmed
        progress("Creating \(name)…")
        try await simctl.run(["create", name, typeID, runtimeID])
        await platform.refresh()
    }
}
