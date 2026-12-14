import AppKit
import DeviceManagerCore
import SwiftUI

struct SheetHost: View {
    let model: HubModel
    let sheet: ActiveSheet

    var body: some View {
        switch sheet {
        case .rename(let id): RenameSheet(model: model, deviceID: id)
        case .newDevice(let platform, let index):
            if let creator = model.store.plugins.first(where: { $0.id == platform })?.creators[safe: index] {
                NewDeviceSheet(model: model, creator: creator)
            }
        case .pair(let platform, let index):
            if let pairer = model.store.plugins.first(where: { $0.id == platform })?.pairers[safe: index] {
                PairSheet(model: model, pairer: pairer)
            }
        case .customLocation(let ids): CustomLocationSheet(model: model, ids: ids)
        case .diagnostics(let id): DiagnosticsSheet(model: model, deviceID: id)
        case .saveSnapshot(let id): SaveSnapshotSheet(model: model, deviceID: id)
        }
    }
}

extension Array {
    subscript(safe index: Int) -> Element? { indices.contains(index) ? self[index] : nil }
}

struct SheetScaffold<Content: View>: View {
    let title: String
    let confirmTitle: String
    let canConfirm: Bool
    let confirm: () -> Void
    @ViewBuilder var content: Content
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text(title).font(.title3.bold())
            content
            HStack {
                Spacer()
                Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction).buttonStyle(.glass)
                Button(confirmTitle) { confirm() }
                    .buttonStyle(.glassProminent)
                    .keyboardShortcut(.defaultAction)
                    .disabled(!canConfirm)
            }
        }
        .padding(20)
        .frame(minWidth: 420)
    }
}

struct RenameSheet: View {
    let model: HubModel
    let deviceID: DeviceID
    @State private var name = ""
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        SheetScaffold(title: "Rename Device", confirmTitle: "Rename", canConfirm: !name.isEmpty, confirm: rename) {
            TextField("Device Name", text: $name)
        }
        .onAppear { name = model.store.device(deviceID)?.name ?? "" }
    }

    private func rename() {
        let newName = name
        if model.store.device(deviceID)?.supports(.rename) == true {
            model.perform("Rename", (any LifecycleControl).self, on: [deviceID]) { try await $0.rename(to: newName) }
        } else {
            model.store.hub.setAlias(newName, for: deviceID)
        }
        dismiss()
    }
}

/// Renders any plugin's `DeviceCreator` form.
struct NewDeviceSheet: View {
    let model: HubModel
    let creator: any DeviceCreator
    @State private var fields: [FormField] = []
    @State private var values: [String: String] = [:]
    @State private var loadError: String?
    @State private var progress: [String] = []
    @State private var running = false
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        SheetScaffold(title: creator.title, confirmTitle: "Create", canConfirm: !running && !fields.isEmpty, confirm: create) {
            if let loadError {
                Label(loadError, systemImage: "exclamationmark.triangle").foregroundStyle(.orange)
            } else if fields.isEmpty {
                ProgressView("Loading options…").frame(maxWidth: .infinity)
            } else {
                Form {
                    ForEach(fields) { field in
                        fieldView(field)
                        if let help = field.help { Text(help).font(.caption).foregroundStyle(.secondary) }
                    }
                }
                .formStyle(.grouped)
                .disabled(running)
                .frame(minHeight: 220)
            }
            if running || !progress.isEmpty {
                VStack(alignment: .leading, spacing: 4) {
                    if running { ProgressView().controlSize(.small) }
                    ScrollView {
                        Text(progress.suffix(8).joined(separator: "\n"))
                            .font(.system(.caption, design: .monospaced))
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                    .frame(height: 90)
                }
            }
        }
        .frame(minWidth: 520)
        .task {
            do {
                fields = try await creator.formFields()
                for field in fields where values[field.id] == nil { values[field.id] = field.defaultValue }
            } catch {
                loadError = error.localizedDescription
            }
        }
    }

    @ViewBuilder
    private func fieldView(_ field: FormField) -> some View {
        let binding = Binding(get: { values[field.id] ?? "" }, set: { values[field.id] = $0 })
        switch field.kind {
        case .text(let placeholder):
            TextField(field.label, text: binding, prompt: Text(placeholder))
        case .toggle:
            Toggle(field.label, isOn: Binding(get: { binding.wrappedValue == "true" },
                                              set: { binding.wrappedValue = $0 ? "true" : "false" }))
        case .choice(let choices):
            Picker(field.label, selection: binding) {
                let groups = Dictionary(grouping: choices) { $0.group ?? "" }
                ForEach(groups.keys.sorted(), id: \.self) { group in
                    Section(group) {
                        ForEach(groups[group] ?? []) { choice in
                            Text(choice.subtitle.map { "\(choice.title) — \($0)" } ?? choice.title).tag(choice.id)
                        }
                    }
                }
            }
        }
    }

    private func create() {
        running = true
        progress = []
        let values = values
        Task {
            do {
                try await creator.create(values: values) { line in
                    Task { @MainActor in progress.append(line) }
                }
                dismiss()
            } catch {
                progress.append("Error: \(error.localizedDescription)")
            }
            running = false
        }
    }
}

struct PairSheet: View {
    let model: HubModel
    let pairer: any DevicePairer
    @State private var found: [PairableDevice] = []
    @State private var address = ""
    @State private var code = ""
    @State private var status: String?
    @State private var busy = false
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        SheetScaffold(title: pairer.title, confirmTitle: "Pair", canConfirm: !address.isEmpty && !code.isEmpty && !busy,
                      confirm: pair) {
            Text(pairer.instructions).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            GroupBox("Nearby Devices") {
                if found.isEmpty {
                    HStack {
                        ProgressView().controlSize(.small)
                        Text("Searching for nearby devices…").foregroundStyle(.secondary)
                    }
                    .frame(maxWidth: .infinity, minHeight: 40)
                } else {
                    ForEach(found) { device in
                        HStack {
                            Image(systemName: "wifi")
                            VStack(alignment: .leading) {
                                Text(device.name)
                                Text(device.address).font(.caption).foregroundStyle(.secondary)
                            }
                            Spacer()
                            Button("Select") { address = device.address }
                        }
                    }
                }
            }
            Form {
                TextField("IP Address and Port", text: $address, prompt: Text("192.168.1.20:37099"))
                TextField("Pairing Code", text: $code, prompt: Text("6-digit code"))
            }
            .formStyle(.grouped)
            HStack {
                if busy { ProgressView().controlSize(.small) }
                if let status { Text(status).font(.callout).foregroundStyle(.secondary) }
                Spacer()
                Button("Connect Without Pairing") { connect() }.disabled(address.isEmpty || busy)
            }
        }
        .frame(minWidth: 480)
        .task {
            for await devices in pairer.discover() { found = devices }
        }
    }

    private func pair() {
        busy = true
        status = "Pairing…"
        let address = address, code = code
        Task {
            do {
                try await pairer.pair(address: address, code: code)
                status = "Paired."
                dismiss()
            } catch {
                status = error.localizedDescription
            }
            busy = false
        }
    }

    private func connect() {
        busy = true
        status = "Connecting…"
        let address = address
        Task {
            do {
                try await pairer.connect(address: address)
                dismiss()
            } catch {
                status = error.localizedDescription
            }
            busy = false
        }
    }
}

struct CustomLocationSheet: View {
    let model: HubModel
    let ids: [DeviceID]
    @State private var latitude = "37.3349"
    @State private var longitude = "-122.0090"
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        let lat = Double(latitude), lon = Double(longitude)
        let valid = lat.map { abs($0) <= 90 } == true && lon.map { abs($0) <= 180 } == true
        SheetScaffold(title: "Custom Coordinates", confirmTitle: "Set Location", canConfirm: valid) {
            model.setLocation(Coordinate(latitude: lat!, longitude: lon!), on: ids)
            dismiss()
        } content: {
            Form {
                TextField("Latitude", text: $latitude)
                TextField("Longitude", text: $longitude)
            }
            .formStyle(.grouped)
        }
    }
}

struct DiagnosticsSheet: View {
    let model: HubModel
    let deviceID: DeviceID
    @State private var lines: [String] = []
    @State private var running = false
    @State private var name = "diagnostics"
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        SheetScaffold(title: "Collect \(name.capitalized)", confirmTitle: "Collect", canConfirm: !running, confirm: collect) {
            VStack(alignment: .leading, spacing: 8) {
                Text("Sysdiagnose & Privacy").font(.headline)
                Text("The collected \(name) contains personal information from the device, such as logs, "
                     + "file paths and file names, account names and network details. Review it before sharing it.")
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                if running || !lines.isEmpty {
                    HStack {
                        if running { ProgressView().controlSize(.small) }
                        Text(lines.last ?? "").font(.caption).lineLimit(2)
                    }
                }
            }
        }
        .task {
            name = (try? await model.store.value((any DiagnosticsCollection).self, of: deviceID) { $0.diagnosticsName })
                ?? "diagnostics"
        }
    }

    private func collect() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.canCreateDirectories = true
        panel.prompt = "Choose"
        panel.message = "Choose a location to save the \(name)."
        guard panel.runModal() == .OK, let folder = panel.url else { return }
        running = true
        Task {
            do {
                let url = try await model.store.value((any DiagnosticsCollection).self, of: deviceID) {
                    try await $0.collectDiagnostics(into: folder) { line in
                        Task { @MainActor in lines.append(line) }
                    }
                }
                model.showToast(Toast(title: "Collected \(name)", fileURL: url))
                dismiss()
            } catch {
                lines.append(error.localizedDescription)
            }
            running = false
        }
    }
}

struct SaveSnapshotSheet: View {
    let model: HubModel
    let deviceID: DeviceID
    @State private var name = "snap_\(Date.now.formatted(.iso8601.year().month().day().time(includingFractionalSeconds: false)))"
        .replacingOccurrences(of: ":", with: "-")
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        SheetScaffold(title: "Save Snapshot", confirmTitle: "Save", canConfirm: !name.isEmpty) {
            let name = name
            model.perform("Saving Snapshot", (any SnapshotManagement).self, on: [deviceID], trackActivity: true) {
                try await $0.saveSnapshot(named: name)
            }
            dismiss()
        } content: {
            TextField("Snapshot Name", text: $name)
        }
    }
}
