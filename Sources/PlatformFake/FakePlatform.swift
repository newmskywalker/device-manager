import CoreGraphics
import CoreText
import Foundation
import DeviceManagerCore
import Synchronization

/// An in-memory platform. Devices boot instantly, render a synthetic screen that reflects their simulated
/// state, and accept every capability. Used for UI development, previews and the conformance tests.
public final class FakePlatform: PlatformPlugin {
    public let id: PlatformID = "fake"
    public let displayName = "Demo Devices"

    struct DeviceRecord {
        var snapshot: DeviceSnapshot
        var session: FakeSession
    }

    private let records: Mutex<[DeviceID: DeviceRecord]>
    private let broadcaster = Broadcaster<[DeviceSnapshot]>()
    private let bootDelay: Duration

    public init(deviceCount: Int = 2, bootDelay: Duration = .milliseconds(600)) {
        self.bootDelay = bootDelay
        var records: [DeviceID: DeviceRecord] = [:]
        let templates: [(String, FormFactor, CGSizeValue)] = [
            ("Demo Phone", .phone, CGSizeValue(width: 1080, height: 2400)),
            ("Demo Tablet", .tablet, CGSizeValue(width: 1600, height: 2560)),
            ("Demo Foldable", .foldable, CGSizeValue(width: 1840, height: 2208)),
        ]
        for index in 0..<min(deviceCount, templates.count) {
            let (name, form, size) = templates[index]
            let id = DeviceID(platform: "fake", local: "demo-\(index)")
            records[id] = DeviceRecord(
                snapshot: FakePlatform.makeSnapshot(id: id, name: name, form: form, size: size, state: .shutdown),
                session: FakeSession(id: id, name: name, size: size))
        }
        self.records = Mutex(records)
        for record in records.values { record.session.platform = self }
    }

    static func makeSnapshot(id: DeviceID, name: String, form: FormFactor, size: CGSizeValue,
                             state: DeviceState) -> DeviceSnapshot {
        var capabilities: Set<CapabilityID> = [.start, .rename, .remove, .resetContent, .info]
        if state == .booted {
            capabilities.formUnion(CapabilityID.allCases)
            capabilities.remove(.start)
        }
        return DeviceSnapshot(
            id: id, name: name, model: "Demo \(form.rawValue.capitalized)", osName: "DemoOS", osVersion: "1.0",
            kind: .virtual, formFactor: form, state: state, connection: ConnectionInfo(transport: .local),
            capabilities: capabilities, displaySize: size, displayDPI: 420, screenCornerFraction: 0.09)
    }

    public func activate(context: PluginContext) async throws { publish() }

    public func deviceUpdates() -> AsyncStream<[DeviceSnapshot]> { broadcaster.stream() }

    public func session(for id: DeviceID) async throws -> any DeviceSession {
        guard let session = records.withLock({ $0[id]?.session }) else { throw DeviceManagerError("Unknown device.") }
        return session
    }

    public var creators: [any DeviceCreator] { [FakeCreator(platform: self)] }

    public func deactivate(shutdownDevices: Bool) async {}

    // MARK: Internal mutation

    func publish() {
        let snapshots = records.withLock { $0.values.map(\.snapshot) }.sorted { $0.name < $1.name }
        broadcaster.send(snapshots)
    }

    func setState(_ state: DeviceState, for id: DeviceID) {
        records.withLock { records in
            guard var record = records[id] else { return }
            let snap = record.snapshot
            record.snapshot = FakePlatform.makeSnapshot(
                id: id, name: snap.name, form: snap.formFactor, size: snap.displaySize!, state: state)
            records[id] = record
        }
        publish()
    }

    func rename(_ id: DeviceID, to name: String) {
        records.withLock { $0[id]?.snapshot.name = name }
        publish()
    }

    func remove(_ id: DeviceID) {
        _ = records.withLock { $0.removeValue(forKey: id) }
        publish()
    }

    func add(name: String, form: FormFactor) {
        let id = DeviceID(platform: "fake", local: UUID().uuidString.prefix(8).lowercased())
        let size = form == .tablet ? CGSizeValue(width: 1600, height: 2560) : CGSizeValue(width: 1080, height: 2400)
        let session = FakeSession(id: id, name: name, size: size)
        session.platform = self
        records.withLock {
            $0[id] = DeviceRecord(
                snapshot: FakePlatform.makeSnapshot(id: id, name: name, form: form, size: size, state: .shutdown),
                session: session)
        }
        publish()
    }

    var bootDuration: Duration { bootDelay }
}

struct FakeCreator: DeviceCreator {
    let platform: FakePlatform
    var title: String { "New Demo Device" }
    var systemImage: String { "plus.rectangle.on.rectangle" }

    func formFields() async throws -> [FormField] {
        [
            FormField(id: "name", label: "Name", kind: .text(placeholder: "My Device"), defaultValue: "Demo Device"),
            FormField(id: "form", label: "Form Factor", kind: .choice([
                FormChoice(id: "phone", title: "Phone"), FormChoice(id: "tablet", title: "Tablet"),
            ]), defaultValue: "phone"),
        ]
    }

    func create(values: [String: String], progress: @escaping @Sendable (String) -> Void) async throws {
        progress("Creating device…")
        try await Task.sleep(for: .milliseconds(300))
        platform.add(name: values["name"] ?? "Demo Device", form: FormFactor(rawValue: values["form"] ?? "") ?? .phone)
    }
}
