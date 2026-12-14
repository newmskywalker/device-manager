import AppKit
import DeviceManagerCore
import SwiftUI

/// The app's Settings window.
public struct HubSettingsView: View {
    let store: DeviceStore?

    public init(store: DeviceStore? = nil) {
        self.store = store
    }

    public var body: some View {
        TabView {
            GeneralSettings().tabItem { Label("General", systemImage: "gearshape") }
            CaptureSettings().tabItem { Label("Screen Capture", systemImage: "camera") }
            PlatformSettings(store: store).tabItem { Label("Platforms", systemImage: "square.stack.3d.up") }
        }
        .frame(width: 520, height: 380)
    }
}

struct GeneralSettings: View {
    @AppStorage(HubSettings.stopDevicesOnQuit) private var stopOnQuit = true
    @AppStorage(HubSettings.captureKeyboardByDefault) private var captureByDefault = false

    var body: some View {
        Form {
            Section("Behavior") {
                Toggle("Stop virtual devices on quit", isOn: $stopOnQuit)
                Text("Hold Option in the app menu to quit the other way.").font(.caption).foregroundStyle(.secondary)
            }
            Section("Keyboard") {
                Toggle("Send keyboard shortcuts to device", isOn: $captureByDefault)
                Text("Most keyboard shortcuts will be disabled within the app while a device's screen has focus. "
                     + "Hold Escape to stop.").font(.caption).foregroundStyle(.secondary)
            }
        }
        .formStyle(.grouped)
    }
}

struct CaptureSettings: View {
    @AppStorage(HubSettings.screenCaptureFolder) private var folder = ""
    @AppStorage(HubSettings.includeBezelInScreenshots) private var includeBezel = false

    var body: some View {
        Form {
            Section {
                LabeledContent("Start in") {
                    HStack {
                        Text(HubSettings.captureFolder.path(percentEncoded: false)).lineLimit(1).truncationMode(.middle)
                        if !folder.isEmpty {
                            Button("Use Desktop") { folder = "" }
                        }
                        Button("Choose…") {
                            let panel = NSOpenPanel()
                            panel.canChooseDirectories = true
                            panel.canChooseFiles = false
                            panel.canCreateDirectories = true
                            if panel.runModal() == .OK, let url = panel.url { folder = url.path }
                        }
                    }
                }
            } header: {
                Text("Save Location")
            } footer: {
                Text("Saving a screenshot or a screen recording asks where to save it, starting in this folder.")
            }
            Section("Screenshots") {
                Toggle("Include device bezel", isOn: $includeBezel)
            }
        }
        .formStyle(.grouped)
    }
}

struct PlatformSettings: View {
    let store: DeviceStore?
    @AppStorage(HubSettings.androidSDKPath) private var sdkPath = ""
    @AppStorage(HubSettings.iosSimulatorsEnabled) private var iosEnabled = true

    var body: some View {
        Form {
            Section("iOS") {
                Toggle("Show iOS simulators", isOn: $iosEnabled)
                    .onChange(of: iosEnabled) { _, enabled in
                        guard let store else { return }
                        Task { await store.setPlatform("ios", enabled: enabled) }
                    }
                Text("Lists the iOS and iPadOS simulators installed with Xcode. Turning this off hides them; "
                     + "simulators that are running keep running.")
                    .font(.caption).foregroundStyle(.secondary)
            }
            Section("Android") {
                LabeledContent("SDK Location") {
                    HStack {
                        Text(sdkPath.isEmpty ? "Automatic" : sdkPath).lineLimit(1).truncationMode(.middle)
                        Button("Choose…") {
                            let panel = NSOpenPanel()
                            panel.canChooseDirectories = true
                            panel.canChooseFiles = false
                            if panel.runModal() == .OK, let url = panel.url { sdkPath = url.path }
                        }
                        if !sdkPath.isEmpty { Button("Reset") { sdkPath = "" } }
                    }
                }
                Text("Changes take effect the next time Device Manager starts.").font(.caption).foregroundStyle(.secondary)
            }
        }
        .formStyle(.grouped)
    }
}

/// Contents of the menu bar extra: devices with quick start/stop.
public struct MenuBarContent: View {
    let model: HubModel
    @Environment(\.openWindow) private var openWindow

    public init(model: HubModel) {
        self.model = model
    }

    public var body: some View {
        let devices = model.store.devices
        if devices.isEmpty {
            Text("No Devices")
        }
        ForEach(DeviceKind.allCases.reversed(), id: \.self) { kind in
            let group = devices.filter { $0.kind == kind }
            if !group.isEmpty {
                Section(kind.groupTitle) {
                    ForEach(group) { device in
                        Menu {
                            if device.state.isRunning {
                                Button("Show") {
                                    NSApp.activate()
                                    openWindow(id: HubScene.mainWindow, value: device.id)
                                }
                                Button("Open in New Window") {
                                    NSApp.activate()
                                    openWindow(id: HubScene.deviceWindow, value: device.id)
                                }
                                Button("Save Screenshot…") { model.takeScreenshot(of: [device.id], action: .save) }
                                Button("Copy Screenshot") { model.takeScreenshot(of: [device.id], action: .copy) }
                                if device.supports(.shutdown) { Button("Shut Down") { model.shutdown([device.id]) } }
                            } else if device.supports(.start) {
                                Button("Start") { model.start([device.id]) }
                            }
                        } label: {
                            Text((device.state.isRunning ? "● " : "") + device.name)
                        }
                    }
                }
            }
        }
        Divider()
        Button("Open Device Manager") {
            NSApp.activate()
            if let window = NSApp.windows.first(where: { $0.identifier?.rawValue.hasPrefix(HubScene.mainWindow) == true }) {
                window.makeKeyAndOrderFront(nil)
            } else {
                openWindow(id: HubScene.mainWindow)
            }
        }
        Button("Quit Device Manager") { NSApp.terminate(nil) }.keyboardShortcut("q")
    }
}
