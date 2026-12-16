import AppKit
import DeviceManagerCore
import SwiftUI

/// Scene identifiers and window plumbing shared by the app target and the UI.
public enum HubScene {
    /// Hub windows (sidebar, canvas, inspector). Opened with an optional device to select.
    public static let mainWindow = "main"
    /// Compact single-device windows.
    public static let deviceWindow = "device"
    static let tabbingIdentifier = "app.devicemanager.hub"

    /// Set by "New Tab": the next hub window that appears joins this window's tab group.
    @MainActor static var pendingTabHost: NSWindow?
}

extension FocusedValues {
    /// The model of the focused window; menu commands act on it.
    @Entry public var hubModel: HubModel?
}

/// A hub window: owns its own selection, inspector and zoom state over the shared device store.
public struct HubWindowRoot: View {
    @State private var model: HubModel
    private let initial: DeviceID?

    public init(store: DeviceStore, initial: DeviceID?) {
        _model = State(initialValue: HubModel(store: store, selection: initial.map { [$0] } ?? []))
        self.initial = initial
    }

    public var body: some View {
        HubWindow(model: model)
            .frame(minWidth: 900, minHeight: 600)
            .focusedSceneValue(\.hubModel, model)
            .background(WindowAccessor { window in
                model.window = window
                window.tabbingIdentifier = HubScene.tabbingIdentifier
                window.tabbingMode = .preferred
                if let host = HubScene.pendingTabHost, host !== window {
                    HubScene.pendingTabHost = nil
                    host.addTabbedWindow(window, ordered: .above)
                    window.makeKeyAndOrderFront(nil)
                }
            })
            .task {
                // Devices arrive asynchronously (adb, boot probes): select one once there is something to show.
                guard initial == nil else { return }
                for _ in 0..<20 where model.selection.isEmpty {
                    if let running = model.store.devices.first(where: { $0.state.isRunning }) {
                        model.selection = [running.id]
                        return
                    }
                    try? await Task.sleep(for: .milliseconds(500))
                }
                if model.selection.isEmpty, let first = model.store.devices.first { model.selection = [first.id] }
            }
            .onOpenURL { URLRouter.handle($0, model: model) }
            // Let an open hub window take devicemanager:// links. Otherwise SwiftUI opens a new window for each one,
            // and that window never sees the link, so it did nothing while the app was running.
            .handlesExternalEvents(preferring: ["*"], allowing: ["*"])
    }
}

/// A compact window showing one device, with the same menu commands as a hub window.
public struct CompactWindowRoot: View {
    @State private var model: HubModel
    private let deviceID: DeviceID

    public init(store: DeviceStore, deviceID: DeviceID) {
        _model = State(initialValue: HubModel(store: store, selection: [deviceID]))
        self.deviceID = deviceID
    }

    public var body: some View {
        CompactDeviceWindow(model: model, deviceID: deviceID)
            .focusedSceneValue(\.hubModel, model)
            .background(WindowAccessor { model.window = $0 })
    }
}

/// Hands the hosting NSWindow to SwiftUI code once the view is in a window.
struct WindowAccessor: NSViewRepresentable {
    let onWindow: (NSWindow) -> Void

    func makeNSView(context: Context) -> NSView {
        let view = AccessorView()
        view.onWindow = onWindow
        return view
    }

    func updateNSView(_ nsView: NSView, context: Context) {}

    private final class AccessorView: NSView {
        var onWindow: ((NSWindow) -> Void)?
        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            if let window { onWindow?(window) }
        }
    }
}

/// `devicemanager://` deep links: devicemanager://device/<id>/{select,start,shutdown,screenshot}
///                         devicemanager://device/<id>/location?lat=..&lon=..
public enum URLRouter {
    public static func handle(_ url: URL, model: HubModel) {
        guard url.scheme == "devicemanager", url.host == "device" else { return }
        let parts = url.pathComponents.filter { $0 != "/" }
        guard parts.count >= 2, let action = parts.last else { return }
        let id = DeviceID(rawValue: parts.dropLast().joined(separator: "/").removingPercentEncoding ?? "")
        // A link that launches the app arrives before the platforms have listed their devices (adb and simctl
        // take a few seconds), and one can arrive while the device is still finishing a start or shutdown. Wait
        // for the device to show up and be ready for the action before giving up on it.
        let required: CapabilityID? = switch action {
        case "start": .start
        case "shutdown": .shutdown
        case "screenshot": .display
        case "location": .location
        default: nil
        }
        Task { @MainActor in
            @MainActor func ready() -> Bool {
                guard let device = model.store.device(id) else { return false }
                return required.map(device.supports) ?? true
            }
            for _ in 0..<60 where !ready() {
                try? await Task.sleep(for: .milliseconds(250))
            }
            guard let device = model.store.device(id) else {
                model.store.alerts.append(HubAlert(title: "Device not found",
                                                   message: "No device has the ID “\(id.rawValue)”."))
                return
            }
            guard ready() else {
                model.store.alerts.append(HubAlert(title: "Can't \(action) \(device.name)",
                                                   message: "It's \(device.state.title.lowercased())."))
                return
            }
            perform(action, on: id, url: url, model: model)
        }
    }

    @MainActor private static func perform(_ action: String, on id: DeviceID, url: URL, model: HubModel) {
        let query = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems ?? []
        switch action {
        case "select": model.selection = [id]
        case "start": model.start([id])
        case "shutdown": model.shutdown([id])
        case "screenshot": model.takeScreenshot(of: [id], action: .saveToDefaultFolder)
        case "location":
            if let lat = query.first(where: { $0.name == "lat" })?.value.flatMap(Double.init),
               let lon = query.first(where: { $0.name == "lon" })?.value.flatMap(Double.init) {
                model.setLocation(Coordinate(latitude: lat, longitude: lon), on: [id])
            }
        default:
            model.store.alerts.append(HubAlert(title: "Invalid URL parameter.", message: url.absoluteString))
        }
    }
}

/// Quitting stops virtual devices Device Manager started, unless the user chose to keep them running
/// (setting, the "Quit and Keep Devices Running" command, or holding Option while quitting).
public enum QuitBehavior {
    @MainActor public static var keepDevicesRunningOnce = false

    @MainActor public static func quit(keepDevicesRunning: Bool) {
        keepDevicesRunningOnce = keepDevicesRunning
        NSApp.terminate(nil)
    }

    @MainActor public static func shouldStopDevices() -> Bool {
        if keepDevicesRunningOnce { return false }
        var stop = UserDefaults.standard.bool(forKey: HubSettings.stopDevicesOnQuit)
        if NSEvent.modifierFlags.contains(.option) { stop.toggle() }
        return stop
    }
}
