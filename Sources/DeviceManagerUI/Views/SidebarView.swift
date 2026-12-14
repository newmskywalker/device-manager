import DeviceManagerCore
import SwiftUI

struct SidebarView: View {
    @Bindable var model: HubModel

    var body: some View {
        let store = model.store
        let devices = model.visibleDevices
        List(selection: Bindable(model).selection) {
            ForEach(store.allSetupIssues, id: \.1.id) { plugin, issue in
                SetupIssueRow(issue: issue) { store.fix(issue, plugin: plugin) }
            }
            if model.showGroups {
                ForEach(DeviceKind.allCases.reversed(), id: \.self) { kind in
                    let group = devices.filter { $0.kind == kind }
                    if !group.isEmpty {
                        Section(kind.groupTitle) {
                            ForEach(group) { DeviceRow(device: $0, model: model) }
                        }
                    }
                }
            } else {
                ForEach(devices) { DeviceRow(device: $0, model: model) }
            }
        }
        .listStyle(.sidebar)
        .searchable(text: $model.searchText, placement: .sidebar, prompt: "Search")
        .overlay {
            if devices.isEmpty {
                if store.devices.isEmpty {
                    ContentUnavailableView("No Devices", systemImage: "iphone.slash",
                                           description: Text("Create a virtual device or connect a device."))
                } else {
                    ContentUnavailableView.search(text: model.searchText)
                }
            }
        }
        .contextMenu(forSelectionType: DeviceID.self) { ids in
            DeviceContextMenu(model: model, ids: Array(ids))
        } primaryAction: { ids in
            model.start(Array(ids))
        }
    }
}

struct SetupIssueRow: View {
    let issue: SetupIssue
    let fix: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            Label(issue.title, systemImage: "exclamationmark.triangle.fill")
                .font(.headline)
                .foregroundStyle(.orange)
            Text(issue.message).font(.caption).foregroundStyle(.secondary)
            if let fixTitle = issue.fixTitle {
                Button(fixTitle, action: fix).controlSize(.small)
            }
        }
        .padding(.vertical, 4)
    }
}

struct DeviceRow: View {
    let device: DeviceSnapshot
    let model: HubModel

    var body: some View {
        HStack(spacing: 10) {
            Image(systemName: device.formFactor.systemImage)
                .font(.title2)
                .foregroundStyle(device.state.isRunning ? Color.accentColor : .secondary)
                .frame(width: 26)
            VStack(alignment: .leading, spacing: 1) {
                Text(device.name).lineLimit(1)
                Text(device.osDescription.isEmpty ? device.model : device.osDescription)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                let tags = model.store.hub.tags(for: device.id)
                if !tags.isEmpty {
                    Text(tags.joined(separator: " · ")).font(.caption2).foregroundStyle(.tertiary).lineLimit(1)
                }
            }
            Spacer(minLength: 4)
            StateBadge(device: device, activity: model.store.activities[device.id])
        }
        .padding(.vertical, 3)
        .tag(device.id)
    }
}

struct StateBadge: View {
    let device: DeviceSnapshot
    let activity: String?

    var body: some View {
        if activity != nil || device.state.isTransitioning {
            ProgressView().controlSize(.small)
        } else {
            switch device.state {
            case .booted:
                Circle().fill(.green).frame(width: 7, height: 7).help("Running")
            case .shutdown:
                EmptyView()
            case .offline, .error:
                Image(systemName: "exclamationmark.circle").foregroundStyle(.orange).help(device.state.title)
            case .unauthorized:
                Image(systemName: "lock.shield").foregroundStyle(.orange).help(device.state.title)
            default:
                Image(systemName: "wrench.and.screwdriver").foregroundStyle(.secondary).help(device.state.title)
            }
        }
    }
}

struct DeviceContextMenu: View {
    let model: HubModel
    let ids: [DeviceID]

    var body: some View {
        let devices = ids.compactMap(model.store.device)
        Button("Start") { model.start(ids) }
            .disabled(!devices.contains { $0.supports(.start) })
        Button("Shut Down") { model.shutdown(ids) }
            .disabled(!devices.contains { $0.supports(.shutdown) })
        Button("Restart") { model.restart(ids) }
            .disabled(!devices.contains { $0.supports(.restart) })
        Divider()
        if ids.count == 1, let id = ids.first {
            OpenWindowButton(id: id)
            Button("Rename…") { model.sheet = .rename(id) }
            if devices.first?.supports(.shell) == true {
                Button("Open Secure Shell") { model.openShell(id) }
            }
        }
        Divider()
        Button("Remove…", role: .destructive) { model.removalCandidates = ids }
            .disabled(!devices.contains { $0.supports(.remove) })
    }
}

struct OpenWindowButton: View {
    let id: DeviceID
    @Environment(\.openWindow) private var openWindow

    var body: some View {
        Button("Open in New Window") { openWindow(id: HubScene.deviceWindow, value: id) }
    }
}
