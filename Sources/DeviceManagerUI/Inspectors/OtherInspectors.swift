import AppKit
import DeviceManagerCore
import SwiftUI

// MARK: - Reports

struct ReportsInspector: View {
    let model: HubModel
    let device: DeviceSnapshot
    @State private var category: ReportCategory = .crash
    @State private var reports: [ReportItem] = []
    @State private var loading = false
    @State private var error: String?
    @State private var search = ""

    var body: some View {
        if !device.state.isRunning {
            NotRunningView(model: model, device: device, what: "reports")
        } else {
            VStack(spacing: 0) {
                HStack {
                    Picker("Reports", selection: $category) {
                        ForEach(ReportCategory.allCases, id: \.self) { Text($0.title).tag($0) }
                    }
                    .labelsHidden()
                    TextField("Filter", text: $search).textFieldStyle(.roundedBorder)
                    Button { Task { await load() } } label: { Image(systemName: "arrow.clockwise") }
                }
                .padding(8)
                let shown = reports.filter { search.isEmpty || $0.title.localizedCaseInsensitiveContains(search) }
                List(shown) { report in
                    VStack(alignment: .leading, spacing: 2) {
                        Text(report.title).lineLimit(2)
                        HStack {
                            if let process = report.process { Text(process) }
                            if let date = report.date { Text(date, format: .dateTime) }
                        }
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    }
                    .contentShape(Rectangle())
                    .onTapGesture(count: 2) { open(report, reveal: false) }
                    .contextMenu {
                        Button("Open") { open(report, reveal: false) }
                        Button("Show in Finder") { open(report, reveal: true) }
                    }
                }
                .overlay {
                    if loading && reports.isEmpty {
                        ProgressView()
                    } else if let error {
                        ContentUnavailableView("Failed to Load Reports.", systemImage: "exclamationmark.triangle",
                                               description: Text(error))
                    } else if shown.isEmpty {
                        ContentUnavailableView("No \(category.title)", systemImage: "doc.text.magnifyingglass")
                    }
                }
                if device.supports(.diagnostics) {
                    Divider()
                    Button("Collect Diagnostics…") { model.sheet = .diagnostics(device.id) }
                        .padding(8)
                }
            }
            .task(id: category) { await load() }
        }
    }

    private func load() async {
        loading = true
        defer { loading = false }
        do {
            let category = category
            reports = try await model.store.value((any ReportsProvider).self, of: device.id) {
                try await $0.reports(in: category)
            }
            error = nil
        } catch {
            reports = []
            self.error = error.localizedDescription
        }
    }

    private func open(_ report: ReportItem, reveal: Bool) {
        Task {
            do {
                let folder = FileManager.default.temporaryDirectory.appendingPathComponent("DeviceManagerReports", isDirectory: true)
                try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
                let url = try await model.store.value((any ReportsProvider).self, of: device.id) {
                    try await $0.fetchReport(report, to: folder)
                }
                if reveal { NSWorkspace.shared.activateFileViewerSelecting([url]) } else { NSWorkspace.shared.open(url) }
            } catch {
                model.store.report(error, title: "Failed to Retrieve File", device: device)
            }
        }
    }
}

// MARK: - Info

struct InfoInspector: View {
    let model: HubModel
    let device: DeviceSnapshot
    @State private var sections: [InfoSection] = []
    @State private var newTag = ""
    @State private var capabilityFilter = ""

    var body: some View {
        Form {
            Section("Essential Properties") {
                LabeledContent("Name", value: device.name)
                if !device.model.isEmpty { LabeledContent("Model", value: device.model) }
                if !device.osDescription.isEmpty { LabeledContent("Operating System", value: device.osDescription) }
                LabeledContent("State", value: device.state.title)
                LabeledContent("Identifier") { Text(device.id.local).textSelection(.enabled) }
            }
            if let connection = device.connection {
                Section("Connection Properties") {
                    LabeledContent("Connection", value: connection.transport.title)
                    if let address = connection.address {
                        LabeledContent("Address") { Text(address).textSelection(.enabled) }
                    }
                }
            }
            ForEach(sections) { section in
                Section(section.title) {
                    ForEach(section.rows) { row in
                        LabeledContent(row.label) { Text(row.value).textSelection(.enabled).multilineTextAlignment(.trailing) }
                    }
                }
            }
            Section("Tags") {
                let tags = model.store.hub.tags(for: device.id)
                ForEach(tags, id: \.self) { tag in
                    HStack {
                        Label(tag, systemImage: "tag")
                        Spacer()
                        Button { model.store.hub.removeTag(tag, from: device.id) } label: {
                            Image(systemName: "minus.circle")
                        }
                        .buttonStyle(.borderless)
                    }
                }
                TextField("Add Tag", text: $newTag)
                    .onSubmit {
                        model.store.hub.addTag(newTag, to: device.id)
                        newTag = ""
                    }
            }
            Section("Capabilities") {
                TextField("Filter Capabilities", text: $capabilityFilter)
                let capabilities = device.capabilities.map(\.title).sorted()
                    .filter { capabilityFilter.isEmpty || $0.localizedCaseInsensitiveContains(capabilityFilter) }
                ForEach(capabilities, id: \.self) { Label($0, systemImage: "checkmark").foregroundStyle(.secondary) }
            }
        }
        .formStyle(.grouped)
        .task(id: device.state) {
            guard device.supports(.info) else { return }
            sections = (try? await model.store.value((any DeviceInfoProvider).self, of: device.id) {
                try await $0.deviceInfo()
            }) ?? []
        }
    }
}

// MARK: - Logs

struct LogsInspector: View {
    let model: HubModel
    let device: DeviceSnapshot
    @State private var entries: [LogEntry] = []
    @State private var minimumLevel: LogLevel = .info
    @State private var search = ""
    @State private var paused = false
    @State private var error: String?

    var body: some View {
        if !device.state.isRunning {
            NotRunningView(model: model, device: device, what: "logs")
        } else {
            VStack(spacing: 0) {
                HStack {
                    Picker("Level", selection: $minimumLevel) {
                        ForEach(LogLevel.allCases, id: \.self) { Text($0.rawValue.capitalized).tag($0) }
                    }
                    .labelsHidden()
                    .fixedSize()
                    TextField("Filter", text: $search).textFieldStyle(.roundedBorder)
                    Button { paused.toggle() } label: { Image(systemName: paused ? "play.fill" : "pause.fill") }
                        .help(paused ? "Resume" : "Pause")
                    Button { entries.removeAll() } label: { Image(systemName: "trash") }.help("Clear")
                }
                .padding(8)
                let shown = entries.filter {
                    $0.level >= minimumLevel && (search.isEmpty || $0.message.localizedCaseInsensitiveContains(search)
                        || $0.tag.localizedCaseInsensitiveContains(search))
                }
                ScrollViewReader { proxy in
                    List(shown) { entry in
                        LogRow(entry: entry).id(entry.id)
                    }
                    .font(.system(.caption, design: .monospaced))
                    .onChange(of: shown.last?.id) { _, last in
                        if !paused, let last { proxy.scrollTo(last, anchor: .bottom) }
                    }
                }
                .overlay {
                    if let error { ContentUnavailableView("Logs Unavailable", systemImage: "text.alignleft",
                                                          description: Text(error)) }
                }
            }
            .task { await stream() }
        }
    }

    private func stream() async {
        do {
            let session = try await model.store.session(for: device.id)
            guard let logs = session.capability((any LogStreaming).self) else { return }
            var buffer: [LogEntry] = []
            var lastFlush = Date.now
            for try await entry in logs.logStream() {
                if paused { continue }
                buffer.append(entry)
                if Date.now.timeIntervalSince(lastFlush) > 0.25 || buffer.count > 200 {
                    entries.append(contentsOf: buffer)
                    if entries.count > 5000 { entries.removeFirst(entries.count - 5000) }
                    buffer.removeAll()
                    lastFlush = .now
                }
            }
        } catch is CancellationError {
        } catch {
            self.error = error.localizedDescription
        }
    }
}

struct LogRow: View {
    let entry: LogEntry
    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 6) {
            Text(entry.level.rawValue.prefix(1).uppercased())
                .foregroundStyle(color)
                .frame(width: 10)
            Text(entry.tag).foregroundStyle(.secondary).lineLimit(1).frame(width: 80, alignment: .leading)
            Text(entry.message).lineLimit(3).textSelection(.enabled)
        }
    }

    private var color: Color {
        switch entry.level {
        case .error, .fatal: .red
        case .warning: .orange
        case .info: .blue
        default: .secondary
        }
    }
}

// MARK: - Snapshots

struct SnapshotsInspector: View {
    let model: HubModel
    let device: DeviceSnapshot
    @State private var snapshots: [SnapshotInfo] = []
    @State private var error: String?

    var body: some View {
        VStack(spacing: 0) {
            List(snapshots) { snapshot in
                HStack {
                    VStack(alignment: .leading) {
                        Text(snapshot.name)
                        if let date = snapshot.date {
                            Text(date, format: .dateTime).font(.caption).foregroundStyle(.secondary)
                        }
                    }
                    Spacer()
                    Button("Load") { act("Loading Snapshot") { try await $0.loadSnapshot(snapshot.id) } }
                        .disabled(!device.state.isRunning)
                }
                .contextMenu {
                    Button("Delete", role: .destructive) { act("Deleting Snapshot") { try await $0.deleteSnapshot(snapshot.id) } }
                }
            }
            .overlay {
                if let error {
                    ContentUnavailableView("Snapshots Unavailable", systemImage: "camera.on.rectangle",
                                           description: Text(error))
                } else if snapshots.isEmpty {
                    ContentUnavailableView("No Snapshots", systemImage: "camera.on.rectangle")
                }
            }
            Divider()
            HStack {
                Button("Save Snapshot…") { model.sheet = .saveSnapshot(device.id) }
                    .disabled(!device.state.isRunning)
                Spacer()
                Button { Task { await load() } } label: { Image(systemName: "arrow.clockwise") }
            }
            .padding(8)
        }
        // Saving finishes after its sheet closes, so also reload when any device action completes.
        .task(id: "\(device.id.rawValue)|\(model.sheet == nil)|\(model.store.changeCount)") { await load() }
    }

    private func load() async {
        do {
            snapshots = try await model.store.value((any SnapshotManagement).self, of: device.id) { try await $0.snapshots() }
            error = nil
        } catch {
            self.error = error.localizedDescription
        }
    }

    private func act(_ title: String, _ body: @escaping @Sendable (any SnapshotManagement) async throws -> Void) {
        Task {
            model.store.setActivity(title, for: device.id)
            defer { model.store.setActivity(nil, for: device.id) }
            do {
                try await model.store.value((any SnapshotManagement).self, of: device.id, body)
                await load()
            } catch {
                model.store.report(error, title: "\(title) Failed", device: device)
            }
        }
    }
}
