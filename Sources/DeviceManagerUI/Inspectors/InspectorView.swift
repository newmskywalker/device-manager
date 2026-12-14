import DeviceManagerCore
import SwiftUI

struct InspectorView: View {
    @Bindable var model: HubModel

    var body: some View {
        let devices = model.selected
        let tabs = InspectorTab.allCases.filter { tab in
            guard let capability = tab.capability else { return true }
            return devices.contains { $0.supports(capability) }
        }
        VStack(spacing: 0) {
            Picker("Inspector", selection: $model.inspectorTab) {
                ForEach(tabs) { tab in
                    Image(systemName: tab.systemImage).help(tab.title).tag(tab)
                }
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .padding(10)
            Divider()
            Group {
                if devices.isEmpty {
                    ContentUnavailableView("No Device Selected", systemImage: "sidebar.right",
                                           description: Text("Select a device to use these controls."))
                } else {
                    switch tabs.contains(model.inspectorTab) ? model.inspectorTab : .settings {
                    case .settings: SettingsInspector(model: model, devices: devices)
                    case .apps: single(devices) { AppsInspector(model: model, device: $0) }
                    case .reports: single(devices) { ReportsInspector(model: model, device: $0) }
                    case .info: single(devices) { InfoInspector(model: model, device: $0) }
                    case .logs: single(devices) { LogsInspector(model: model, device: $0) }
                    case .snapshots: single(devices) { SnapshotsInspector(model: model, device: $0) }
                    }
                }
            }
            .frame(maxHeight: .infinity, alignment: .top)
        }
        .inspectorColumnWidth(min: 280, ideal: 320, max: 480)
    }

    @ViewBuilder
    private func single<Content: View>(_ devices: [DeviceSnapshot],
                                       @ViewBuilder content: (DeviceSnapshot) -> Content) -> some View {
        if devices.count == 1, let device = devices.first {
            content(device).id(device.id)
        } else {
            ContentUnavailableView("Multiple Devices Selected", systemImage: "square.stack",
                                   description: Text("Select a single device to see this panel."))
        }
    }
}

/// Shown when the device must be running for a panel to work.
struct NotRunningView: View {
    let model: HubModel
    let device: DeviceSnapshot
    let what: String

    var body: some View {
        ContentUnavailableView {
            Label("\(device.name) Isn't Running", systemImage: "power")
        } description: {
            Text("Start the device to view its \(what).")
        } actions: {
            if device.supports(.start) { Button("Start") { model.start([device.id]) }.buttonStyle(.glassProminent) }
        }
    }
}
