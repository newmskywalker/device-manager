import DeviceManagerCore
import SwiftUI

/// The main window: sidebar, device canvas and inspector.
public struct HubWindow: View {
    @Bindable var model: HubModel

    public init(model: HubModel) {
        self.model = model
    }

    public var body: some View {
        NavigationSplitView(columnVisibility: Bindable(model).columnVisibility) {
            SidebarView(model: model)
                .navigationSplitViewColumnWidth(min: 220, ideal: 260, max: 360)
                .toolbar { sidebarToolbar }
        } detail: {
            CanvasView(model: model)
                .inspector(isPresented: $model.showInspector) { InspectorView(model: model) }
                .toolbar { canvasToolbar }
        }
        .navigationTitle(model.primary?.name ?? "Device Manager")
        .navigationSubtitle(model.primary?.osDescription ?? "")
        .sheet(item: $model.sheet) { SheetHost(model: model, sheet: $0) }
        .alert(model.store.alerts.first?.title ?? "", isPresented: Binding(
            get: { !model.store.alerts.isEmpty },
            set: { if !$0, !model.store.alerts.isEmpty { model.store.alerts.removeFirst() } }
        )) {
            Button("OK") {}
        } message: {
            Text(model.store.alerts.first?.message ?? "")
        }
        .confirmationDialog(removalTitle, isPresented: Binding(
            get: { !model.removalCandidates.isEmpty }, set: { if !$0 { model.removalCandidates = [] } }
        )) {
            Button("Remove", role: .destructive) {
                let ids = model.removalCandidates
                model.perform("Removing", (any LifecycleControl).self, requires: .remove, on: ids,
                                    trackActivity: true) { try await $0.remove() }
            }
        } message: {
            Text("Virtual devices are deleted along with their data. Physical devices are forgotten until they reconnect.")
        }
        .confirmationDialog("Reset Content and Settings?", isPresented: Binding(
            get: { !model.resetCandidates.isEmpty }, set: { if !$0 { model.resetCandidates = [] } }
        )) {
            Button("Reset", role: .destructive) {
                let ids = model.resetCandidates
                model.perform("Resetting", (any LifecycleControl).self, requires: .resetContent, on: ids,
                                    trackActivity: true) { try await $0.resetContentAndSettings() }
            }
        } message: {
            Text("All apps, data and settings on the selected virtual devices will be erased.")
        }
    }

    private var removalTitle: String {
        model.removalCandidates.count > 1 ? "Remove \(model.removalCandidates.count) Devices?"
            : "Remove “\(model.removalCandidates.first.flatMap(model.store.device)?.name ?? "Device")”?"
    }

    @ToolbarContentBuilder
    private var sidebarToolbar: some ToolbarContent {
        ToolbarItemGroup {
            AddDeviceMenu(model: model)
            Menu {
                Picker("Show", selection: $model.filter) {
                    ForEach(SidebarFilter.allCases) { Text($0.title).tag($0) }
                }
                Picker("Sort By", selection: $model.sort) {
                    ForEach(SidebarSort.allCases) { Text($0.title).tag($0) }
                }
                if !model.store.hub.allTags.isEmpty {
                    Picker("Tag", selection: $model.tagFilter) {
                        Text("Any Tag").tag(String?.none)
                        ForEach(model.store.hub.allTags, id: \.self) { Text($0).tag(String?.some($0)) }
                    }
                }
                Toggle("Show Groups", isOn: $model.showGroups)
                Divider()
                Button("Clear Filters") {
                    model.filter = .all
                    model.tagFilter = nil
                    model.searchText = ""
                }
            } label: {
                Label("Filter", systemImage: model.filter == .all && model.tagFilter == nil
                      ? "line.3.horizontal.decrease.circle" : "line.3.horizontal.decrease.circle.fill")
            }
            .help("Sort and Filter")
            .accessibilityLabel("Sort and Filter")
        }
    }

    @ToolbarContentBuilder
    private var canvasToolbar: some ToolbarContent {
        ToolbarItemGroup(placement: .primaryAction) {
            if let device = model.primary, device.state.isRunning {
                Toggle(isOn: $model.keyboardCapture) {
                    Label("Capture Keyboard", systemImage: "keyboard")
                }
                .help("Send keyboard shortcuts to the device")
                ZoomControls(model: model, id: device.id)
                OpenInWindowToolbarButton(id: device.id)
            } else if let device = model.primary, device.supports(.start) {
                Button { model.start([device.id]) } label: { Label("Start", systemImage: "play.fill") }
            }
            MoreActionsMenu(model: model)
        }
    }
}

struct AddDeviceMenu: View {
    let model: HubModel

    var body: some View {
        Menu {
            ForEach(model.store.plugins, id: \.id) { plugin in
                ForEach(Array(plugin.creators.enumerated()), id: \.offset) { index, creator in
                    Button { model.sheet = .newDevice(platform: plugin.id, creatorIndex: index) } label: {
                        Label(creator.title + "…", systemImage: creator.systemImage)
                    }
                }
                ForEach(Array(plugin.pairers.enumerated()), id: \.offset) { index, pairer in
                    Button { model.sheet = .pair(platform: plugin.id, pairerIndex: index) } label: {
                        Label(pairer.title + "…", systemImage: "wifi")
                    }
                }
            }
        } label: {
            Label("Add Device", systemImage: "plus")
        }
        .help("Add a device")
        .accessibilityLabel("Add Device")
    }
}

struct ZoomControls: View {
    let model: HubModel
    let id: DeviceID

    var body: some View {
        ControlGroup {
            Button { zoom(by: 0.8) } label: { Label("Zoom Out", systemImage: "minus.magnifyingglass") }
                .help("Zoom Out")
            Button { model.setZoom(.fit, for: id) } label: { Label("Zoom to Fit", systemImage: "arrow.up.left.and.arrow.down.right") }
                .help("Zoom to Fit")
            Button { model.setZoom(.actual, for: id) } label: { Label("Zoom to Actual Size", systemImage: "1.magnifyingglass") }
                .help("Zoom to Actual Size")
            Button { zoom(by: 1.25) } label: { Label("Zoom In", systemImage: "plus.magnifyingglass") }
                .help("Zoom In")
        }
    }

    private func zoom(by factor: Double) {
        let current: Double
        if case .scale(let scale) = model.zoom(for: id) {
            current = scale
        } else if let controller = model.controller(for: id), controller.frameSize.width > 0 {
            // Estimate the current scale from the window: fall back to 0.4 when unknown.
            current = 0.4 * (controller.frameSize.width > 1200 ? 0.6 : 1)
        } else {
            current = 0.4
        }
        model.adjustZoom(id, by: factor, currentScale: current)
    }
}

struct OpenInWindowToolbarButton: View {
    let id: DeviceID
    @Environment(\.openWindow) private var openWindow
    var body: some View {
        Button { openWindow(id: HubScene.deviceWindow, value: id) } label: {
            Label("Switch to Compact Window", systemImage: "rectangle.on.rectangle")
        }
        .help("Open in a compact window")
    }
}

struct MoreActionsMenu: View {
    let model: HubModel

    var body: some View {
        Menu {
            if let device = model.primary {
                Button("Rename…") { model.sheet = .rename(device.id) }
                if device.supports(.shell) {
                    Button("Open Secure Shell") { model.openShell(device.id) }
                }
                if device.supports(.clipboard) {
                    Divider()
                    Button("Send Clipboard to Device") { model.sendClipboardToDevice([device.id]) }
                    Button("Get Clipboard from Device") { model.getClipboardFromDevice(device.id) }
                }
                Divider()
                Button("Restart") { model.restart([device.id]) }.disabled(!device.supports(.restart))
                Button("Shut Down") { model.shutdown([device.id]) }.disabled(!device.supports(.shutdown))
                Button("Reset Content and Settings…") { model.resetCandidates = [device.id] }
                    .disabled(!device.supports(.resetContent))
                Button("Remove…", role: .destructive) { model.removalCandidates = [device.id] }
                    .disabled(!device.supports(.remove))
            }
            Divider()
            Toggle("Show Inspector", isOn: Bindable(model).showInspector.animation(HubAnimation.panel))
        } label: {
            Label("More Actions", systemImage: "ellipsis")
        }
        .help("More Actions")
        .accessibilityLabel("More Actions")
    }
}

/// A window showing one device without sidebar or inspector ("compact window").
public struct CompactDeviceWindow: View {
    let model: HubModel
    let deviceID: DeviceID

    public init(model: HubModel, deviceID: DeviceID) {
        self.model = model
        self.deviceID = deviceID
    }

    public var body: some View {
        DeviceCanvas(model: model, deviceID: deviceID, compact: true)
            .overlay(alignment: .bottomTrailing) { ScreenshotPreviewStack(model: model, compact: true) }
            .modifier(ScreenshotFlights(model: model))
            .navigationTitle(model.store.device(deviceID)?.name ?? "Device")
            .frame(minWidth: 220, minHeight: 300)
            .background(.black)
    }
}
