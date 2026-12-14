import AppKit
import DeviceManagerCore
import SwiftUI
import UniformTypeIdentifiers

struct AppsInspector: View {
    let model: HubModel
    let device: DeviceSnapshot
    @State private var apps: [AppInfo] = []
    @State private var filter: AppFilter = .removable
    @State private var search = ""
    @State private var loading = false
    @State private var error: String?
    @State private var installing = false
    @State private var dropTargeted = false
    @State private var showImporter = false
    @State private var extensions: [String] = []

    var body: some View {
        if !device.state.isRunning {
            NotRunningView(model: model, device: device, what: "apps")
        } else {
            VStack(spacing: 0) {
                HStack {
                    Picker("Filter", selection: $filter) {
                        ForEach(AppFilter.allCases, id: \.self) { Text($0.title).tag($0) }
                    }
                    .labelsHidden()
                    .fixedSize()
                    TextField("Filter Apps", text: $search).textFieldStyle(.roundedBorder)
                    Button { showImporter = true } label: { Image(systemName: "plus") }
                        .help("Install App…")
                    Button { Task { await load() } } label: { Image(systemName: "arrow.clockwise") }
                        .help("Reload")
                }
                .padding(8)
                let shown = apps.filter {
                    $0.matches(filter) && (search.isEmpty || $0.name.localizedCaseInsensitiveContains(search)
                        || $0.id.localizedCaseInsensitiveContains(search))
                }
                List(shown) { app in
                    AppRow(app: app)
                        .contextMenu { appMenu(app) }
                }
                .overlay {
                    if loading && apps.isEmpty {
                        ProgressView("Loading Apps…")
                    } else if let error {
                        ContentUnavailableView("Failed to Load Apps.", systemImage: "exclamationmark.triangle",
                                               description: Text(error))
                    } else if shown.isEmpty {
                        ContentUnavailableView("No \(filter.title == "All Apps" ? "" : filter.title + " ")Apps",
                                               systemImage: "square.grid.2x2",
                                               description: Text("Drop an app here to install it."))
                    }
                }
                if installing {
                    ProgressView("Installing app…").padding(8)
                }
            }
            .overlay {
                if dropTargeted {
                    RoundedRectangle(cornerRadius: 10).strokeBorder(.tint, lineWidth: 3).padding(4)
                }
            }
            .onDrop(of: [.fileURL], isTargeted: $dropTargeted) { providers in
                Task { await install(providers) }
                return true
            }
            .fileImporter(isPresented: $showImporter,
                          allowedContentTypes: extensions.compactMap { UTType(filenameExtension: $0) },
                          allowsMultipleSelection: true) { result in
                if case .success(let urls) = result { Task { await install(urls) } }
            }
            .task { await load() }
        }
    }

    @ViewBuilder
    private func appMenu(_ app: AppInfo) -> some View {
        Button("Launch") { act("Unable to Launch App") { try await $0.launch(app.id) } }
        Button("Force Stop") { act("Unable to Stop App") { try await $0.terminate(app.id) } }
        Divider()
        Menu("Data Container") {
            Button("Download…") { downloadContainer(app) }
            Button("Clear Data") { act("Unable to Clear Data") { try await $0.clearData(app.id) } }
        }
        Button("Copy Identifier") {
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(app.id, forType: .string)
        }
        Divider()
        Button("Uninstall", role: .destructive) {
            act("Unable to Uninstall App") { try await $0.uninstall(app.id) }
            apps.removeAll { $0.id == app.id }
        }
        .disabled(app.isSystem)
    }

    private func act(_ title: String, _ body: @escaping @Sendable (any AppManagement) async throws -> Void) {
        Task {
            do {
                try await model.store.value((any AppManagement).self, of: device.id, body)
            } catch {
                model.store.report(error, title: title, device: device)
            }
        }
    }

    private func load() async {
        loading = true
        defer { loading = false }
        do {
            extensions = try await model.store.value((any AppManagement).self, of: device.id) { $0.installableFileExtensions }
            apps = try await model.store.value((any AppManagement).self, of: device.id) { try await $0.listApps() }
                .sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
            error = nil
        } catch {
            self.error = error.localizedDescription
        }
    }

    private func install(_ providers: [NSItemProvider]) async {
        var urls: [URL] = []
        for provider in providers {
            if let url = try? await provider.loadItem(forTypeIdentifier: UTType.fileURL.identifier) as? Data,
               let fileURL = URL(dataRepresentation: url, relativeTo: nil) {
                urls.append(fileURL)
            }
        }
        await install(urls)
    }

    private func install(_ urls: [URL]) async {
        guard !urls.isEmpty else { return }
        installing = true
        defer { installing = false }
        do {
            let access = urls.map { $0.startAccessingSecurityScopedResource() }
            defer { for (url, granted) in zip(urls, access) where granted { url.stopAccessingSecurityScopedResource() } }
            try await model.store.value((any AppManagement).self, of: device.id) { try await $0.install(urls) }
            model.showToast(Toast(title: "Installed \(urls.map(\.lastPathComponent).joined(separator: ", "))"))
            await load()
        } catch {
            model.store.report(error, title: "Failed to Install App", device: device)
        }
    }

    private func downloadContainer(_ app: AppInfo) {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.canCreateDirectories = true
        panel.prompt = "Download"
        panel.message = "Choose where to save \(app.name)'s data container."
        guard panel.runModal() == .OK, let folder = panel.url else { return }
        Task {
            do {
                let url = try await model.store.value((any AppManagement).self, of: device.id) {
                    try await $0.downloadDataContainer(app.id, to: folder)
                }
                model.showToast(Toast(title: "Downloaded Data Container", fileURL: url))
            } catch {
                model.store.report(error, title: "Unable to Download App Data Container", device: device)
            }
        }
    }
}

struct AppRow: View {
    let app: AppInfo
    var body: some View {
        HStack {
            Image(systemName: app.isSystem ? "gearshape.2" : "app.dashed")
                .font(.title3)
                .foregroundStyle(app.isSystem ? .secondary : Color.accentColor)
                .frame(width: 24)
            VStack(alignment: .leading) {
                Text(app.name).lineLimit(1)
                Text(app.id).font(.caption).foregroundStyle(.secondary).lineLimit(1)
            }
            Spacer()
            if app.isDebuggable { Text("DEV").font(.caption2.bold()).foregroundStyle(.orange) }
            if let version = app.version { Text(version).font(.caption).foregroundStyle(.tertiary) }
        }
    }
}
