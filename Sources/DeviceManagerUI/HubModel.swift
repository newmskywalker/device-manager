import AppKit
import DeviceManagerCore
import Observation
import SwiftUI

/// Keys for the app's Settings window (stored in UserDefaults).
public enum HubSettings {
    public static let stopDevicesOnQuit = "stopDevicesOnQuit"
    public static let captureKeyboardByDefault = "captureKeyboardByDefault"
    public static let screenCaptureFolder = "screenCaptureFolder"
    public static let includeBezelInScreenshots = "includeBezelInScreenshots"
    public static let androidSDKPath = "androidSDKPath"
    /// Whether Device Manager shows Xcode's iOS simulators (on by default).
    public static let iosSimulatorsEnabled = "iosSimulatorsEnabled"

    public static func registerDefaults() {
        UserDefaults.standard.register(defaults: [
            stopDevicesOnQuit: true,
            captureKeyboardByDefault: false,
            includeBezelInScreenshots: false,
            iosSimulatorsEnabled: true,
        ])
    }

    /// Where save panels for screenshots and recordings start: the Desktop unless changed in Settings.
    public static var captureFolder: URL {
        if let path = UserDefaults.standard.string(forKey: screenCaptureFolder), !path.isEmpty {
            return URL(fileURLWithPath: path)
        }
        return FileManager.default.urls(for: .desktopDirectory, in: .userDomainMask)[0]
    }
}

public enum SidebarSort: String, CaseIterable, Identifiable {
    case name, state, osVersion
    public var id: String { rawValue }
    public var title: String {
        switch self {
        case .name: "Name"
        case .state: "State"
        case .osVersion: "OS Version"
        }
    }
}

public enum SidebarFilter: String, CaseIterable, Identifiable {
    case all, running, physical, virtual
    public var id: String { rawValue }
    public var title: String {
        switch self {
        case .all: "All Devices"
        case .running: "Running"
        case .physical: "Physical Devices"
        case .virtual: "Virtual Devices"
        }
    }
}

public enum ZoomMode: Hashable {
    case fit
    case actual
    case physical
    case scale(Double)
}

public enum InspectorTab: String, CaseIterable, Identifiable {
    case settings, apps, reports, info, logs, snapshots
    public var id: String { rawValue }
    public var title: String {
        switch self {
        case .settings: "Settings"
        case .apps: "Apps"
        case .reports: "Reports"
        case .info: "Info"
        case .logs: "Logs"
        case .snapshots: "Snapshots"
        }
    }
    public var systemImage: String {
        switch self {
        case .settings: "slider.horizontal.3"
        case .apps: "square.grid.2x2"
        case .reports: "exclamationmark.triangle"
        case .info: "info.circle"
        case .logs: "text.alignleft"
        case .snapshots: "camera.on.rectangle"
        }
    }
    var capability: CapabilityID? {
        switch self {
        case .settings: nil
        case .apps: .apps
        case .reports: .reports
        case .info: nil
        case .logs: .logs
        case .snapshots: .snapshots
        }
    }
}

/// A screenshot shown as a floating preview until the user copies, saves or dismisses it.
public struct ScreenshotPreview: Identifiable, Equatable {
    public let id = UUID()
    let device: DeviceSnapshot
    let image: CGImage
    /// A temporary PNG to drag into Finder or another app.
    let dragFile: URL?

    public static func == (lhs: Self, rhs: Self) -> Bool { lhs.id == rhs.id }
}

public struct Toast: Identifiable, Equatable {
    public var id = UUID()
    public var title: String
    public var fileURL: URL?
}

public enum ActiveSheet: Identifiable {
    case rename(DeviceID)
    case newDevice(platform: PlatformID, creatorIndex: Int)
    case pair(platform: PlatformID, pairerIndex: Int)
    case customLocation([DeviceID])
    case diagnostics(DeviceID)
    case saveSnapshot(DeviceID)

    public var id: String {
        switch self {
        case .rename(let id): "rename-\(id)"
        case .newDevice(let p, let i): "new-\(p)-\(i)"
        case .pair(let p, let i): "pair-\(p)-\(i)"
        case .customLocation: "location"
        case .diagnostics(let id): "diagnostics-\(id)"
        case .saveSnapshot(let id): "snapshot-\(id)"
        }
    }
}

/// Shared timing for canvas layout changes (zoom, bezels, inspector), so they move together.
enum HubAnimation {
    static let zoom = Animation.smooth(duration: 0.3)
    static let panel = Animation.smooth(duration: 0.25)
    static let rotation = Animation.smooth(duration: 0.45)
    /// A foldable switching between its screens.
    static let fold = Animation.spring(duration: 0.5, bounce: 0.12)
}

/// Live screens and recordings, shared by every window so any window, menu or the menu bar extra can capture.
@Observable
final class DisplayRegistry {
    static let shared = DisplayRegistry()
    @ObservationIgnored var controllers: [DeviceID: [WeakController]] = [:]
    var recordingDevices: Set<DeviceID> = []
}

/// UI state for one hub window (selection, inspector, zoom, sheets). The device store is shared by all windows.
@Observable
public final class HubModel {
    public let store: DeviceStore
    public var selection: Set<DeviceID> = []
    /// The window showing this model, for window-level commands (Stay On Top, tabs).
    @ObservationIgnored public weak var window: NSWindow?
    public var stayOnTop = false {
        didSet { window?.level = stayOnTop ? .floating : .normal }
    }
    /// Last known Slow Animations state per device (for the menu checkmark).
    public var slowAnimations: [DeviceID: Bool] = [:]

    public var searchText = ""
    /// Running devices first, so the ones you can use are at the top.
    public var sort: SidebarSort = .state
    public var filter: SidebarFilter = .all
    public var tagFilter: String?
    public var showGroups = true

    public var showInspector = true
    public var columnVisibility = NavigationSplitViewVisibility.all
    public var sidebarVisible: Bool { columnVisibility != .detailOnly }
    public var inspectorTab: InspectorTab = .settings
    public var showBezels = true
    public var zoom: [DeviceID: ZoomMode] = [:]
    public var keyboardCapture = UserDefaults.standard.bool(forKey: HubSettings.captureKeyboardByDefault)
    public var sheet: ActiveSheet?
    public var toasts: [Toast] = []
    /// Screenshots waiting for the user to copy, save, drag or dismiss them (newest last).
    public var screenshotPreviews: [ScreenshotPreview] = []
    /// Previews whose image is still flying from the device screen into its card.
    public var flyingPreviews: Set<UUID> = []
    /// Counts captures per device, so its screen can flash like a camera shutter.
    public private(set) var captureFlashes: [DeviceID: Int] = [:]
    public var removalCandidates: [DeviceID] = []
    public var resetCandidates: [DeviceID] = []

    private var registry: DisplayRegistry { .shared }
    public var recordingDevices: Set<DeviceID> { registry.recordingDevices }

    public init(store: DeviceStore, selection: Set<DeviceID> = []) {
        self.store = store
        self.selection = selection
    }

    /// Runs a capability call on the given devices, or on this window's selection.
    public func perform<C: Sendable>(
        _ title: String, _ capability: C.Type, requires capabilityID: CapabilityID? = nil, on ids: [DeviceID]? = nil,
        trackActivity: Bool = false, _ body: @escaping @Sendable (C) async throws -> Void
    ) {
        store.perform(title, capability, requires: capabilityID, on: ids ?? Array(selection),
                      trackActivity: trackActivity, body)
    }

    // MARK: Sidebar

    public var visibleDevices: [DeviceSnapshot] {
        var devices = store.devices
        switch filter {
        case .all: break
        case .running: devices = devices.filter { $0.state.isRunning }
        case .physical: devices = devices.filter { $0.kind == .physical }
        case .virtual: devices = devices.filter { $0.kind == .virtual }
        }
        if let tagFilter { devices = devices.filter { store.hub.tags(for: $0.id).contains(tagFilter) } }
        let query = searchText.trimmingCharacters(in: .whitespaces)
        if !query.isEmpty {
            devices = devices.filter {
                $0.name.localizedCaseInsensitiveContains(query) || $0.model.localizedCaseInsensitiveContains(query)
                    || $0.osDescription.localizedCaseInsensitiveContains(query)
                    || store.hub.tags(for: $0.id).contains { $0.localizedCaseInsensitiveContains(query) }
            }
        }
        switch sort {
        case .name: devices.sort { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
        case .state:
            devices.sort {
                if $0.state.isRunning != $1.state.isRunning { return $0.state.isRunning }
                return $0.name.localizedStandardCompare($1.name) == .orderedAscending
            }
        case .osVersion:
            devices.sort { $0.osVersion.localizedStandardCompare($1.osVersion) == .orderedDescending }
        }
        return devices
    }

    public var selected: [DeviceSnapshot] { store.devices.filter { selection.contains($0.id) } }
    public var primary: DeviceSnapshot? { selected.count == 1 ? selected.first : nil }

    public func selectedSupporting(_ capability: CapabilityID) -> [DeviceID] {
        selected.filter { $0.supports(capability) }.map(\.id)
    }

    public func anySelectedSupports(_ capability: CapabilityID) -> Bool { !selectedSupporting(capability).isEmpty }

    // MARK: Display controllers

    func register(_ controller: DisplayController) {
        registry.controllers[controller.deviceID, default: []].removeAll { $0.value == nil || $0.value === controller }
        registry.controllers[controller.deviceID, default: []].append(WeakController(controller))
    }

    func unregister(_ controller: DisplayController) {
        registry.controllers[controller.deviceID]?.removeAll { $0.value == nil || $0.value === controller }
    }

    func controller(for id: DeviceID) -> DisplayController? {
        registry.controllers[id]?.compactMap(\.value).last
    }

    // MARK: Capture

    public enum ScreenshotAction {
        /// Show a floating preview with Copy and Save… (the default).
        case preview
        /// Ask where to save (the panel starts in the capture folder, the Desktop by default).
        case save
        case copy
        /// Save to the capture folder without asking (devicemanager:// links and other automation).
        case saveToDefaultFolder
    }

    public func takeScreenshot(of ids: [DeviceID]? = nil, action: ScreenshotAction = .preview) {
        let withBezel = showBezels && UserDefaults.standard.bool(forKey: HubSettings.includeBezelInScreenshots)
        var shots: [(device: DeviceSnapshot, image: CGImage)] = []
        for id in ids ?? selected.map(\.id) {
            guard let controller = controller(for: id), let frame = controller.latestFrame, let device = store.device(id),
                  let image = ScreenCapture.image(of: frame, device: device, withBezel: withBezel) else {
                store.alerts.append(HubAlert(title: "Unable to Take Screenshot",
                                             message: "The device's screen isn't being displayed."))
                continue
            }
            shots.append((device, image))
        }
        guard !shots.isEmpty else { return }
        for shot in shots { captureFlashes[shot.device.id, default: 0] += 1 }
        switch action {
        case .preview where window != nil:
            withAnimation(.spring(duration: 0.35)) {
                for shot in shots {
                    let name = ScreenCapture.fileName(for: shot.device, extension: "png", prefix: "Screenshot")
                    let preview = ScreenshotPreview(
                        device: shot.device, image: shot.image, dragFile: ScreenCapture.temporaryPNG(shot.image, name: name))
                    flyingPreviews.insert(preview.id)
                    screenshotPreviews.append(preview)
                }
                while screenshotPreviews.count > 3 { discard(screenshotPreviews.removeFirst()) }
            }
        case .preview, .save:
            // Without a window to show a preview in (menu bar extra), ask where to save.
            Task { await saveScreenshots(shots) }
        case .copy:
            ScreenCapture.copy(shots.map(\.image))
            showToast(Toast(title: shots.count == 1 ? "Screenshot Copied" : "\(shots.count) Screenshots Copied"))
        case .saveToDefaultFolder:
            do {
                let folder = HubSettings.captureFolder
                try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
                var last: URL?
                for shot in shots {
                    let url = folder.appendingPathComponent(
                        ScreenCapture.fileName(for: shot.device, extension: "png", prefix: "Screenshot"))
                    try ScreenCapture.writePNG(shot.image, to: url)
                    last = url
                }
                showToast(Toast(title: "Screenshot Saved", fileURL: last))
            } catch {
                store.report(error, title: "Unable to Save Screenshot")
            }
        }
    }

    // MARK: Screenshot previews

    public func copy(_ preview: ScreenshotPreview) {
        ScreenCapture.copy([preview.image])
        dismiss(preview)
        showToast(Toast(title: "Screenshot Copied"))
    }

    public func save(_ preview: ScreenshotPreview) {
        Task {
            do {
                if try await saveScreenshot(preview.image, device: preview.device) { dismiss(preview) }
            } catch {
                store.report(error, title: "Unable to Save Screenshot", device: preview.device)
            }
        }
    }

    public func dismiss(_ preview: ScreenshotPreview) {
        flyingPreviews.remove(preview.id)
        withAnimation(.spring(duration: 0.35)) { screenshotPreviews.removeAll { $0.id == preview.id } }
        discard(preview)
    }

    /// The flying image has reached its card; show the card's own thumbnail.
    public func finishFlight(_ id: UUID) {
        flyingPreviews.remove(id)
    }

    private func discard(_ preview: ScreenshotPreview) {
        if let file = preview.dragFile { try? FileManager.default.removeItem(at: file.deletingLastPathComponent()) }
    }

    /// Asks where to save one screenshot; returns false if the user cancelled.
    private func saveScreenshot(_ image: CGImage, device: DeviceSnapshot) async throws -> Bool {
        let panel = NSSavePanel()
        panel.title = "Save Screenshot"
        panel.allowedContentTypes = [.png]
        panel.canCreateDirectories = true
        panel.directoryURL = HubSettings.captureFolder
        panel.nameFieldStringValue = ScreenCapture.fileName(for: device, extension: "png", prefix: "Screenshot")
        guard await present(panel), let url = panel.url else { return false }
        try ScreenCapture.writePNG(image, to: url)
        showToast(Toast(title: "Screenshot Saved", fileURL: url))
        return true
    }

    private func saveScreenshots(_ shots: [(device: DeviceSnapshot, image: CGImage)]) async {
        do {
            if shots.count == 1, let shot = shots.first {
                _ = try await saveScreenshot(shot.image, device: shot.device)
            } else {
                let panel = NSOpenPanel()
                panel.title = "Save Screenshots"
                panel.prompt = "Save"
                panel.message = "Choose a folder for the \(shots.count) screenshots."
                panel.canChooseDirectories = true
                panel.canChooseFiles = false
                panel.canCreateDirectories = true
                panel.directoryURL = HubSettings.captureFolder
                guard await present(panel), let folder = panel.url else { return }
                var last: URL?
                for shot in shots {
                    let url = folder.appendingPathComponent(
                        ScreenCapture.fileName(for: shot.device, extension: "png", prefix: "Screenshot"))
                    try ScreenCapture.writePNG(shot.image, to: url)
                    last = url
                }
                showToast(Toast(title: "\(shots.count) Screenshots Saved", fileURL: last))
            }
        } catch {
            store.report(error, title: "Unable to Save Screenshot")
        }
    }

    public func toggleRecording(of ids: [DeviceID]? = nil) {
        for id in ids ?? selected.map(\.id) {
            guard let controller = controller(for: id), let device = store.device(id) else { continue }
            if let recorder = controller.recorder {
                controller.recorder = nil
                registry.recordingDevices.remove(id)
                Task {
                    do {
                        let file = try await recorder.finish()
                        await keepRecording(file, device: device)
                    } catch {
                        store.report(error, title: "Unable to Save Screen Recording", device: device)
                    }
                }
            } else {
                do {
                    let recorder = try ScreenRecorder(device: device, folder: ScreenCapture.temporaryRecordingFolder)
                    // The emulator only sends frames when the screen changes; start from what's showing now so a
                    // still screen still records.
                    if let frame = controller.latestFrame { recorder.append(frame) }
                    controller.recorder = recorder
                    registry.recordingDevices.insert(id)
                } catch {
                    store.report(error, title: "Unable to Record Screen", device: device)
                }
            }
        }
    }

    /// Asks where to save a finished recording (starting in the capture folder, the Desktop by default).
    /// Cancelling asks before the recording is deleted.
    private func keepRecording(_ file: URL, device: DeviceSnapshot) async {
        while true {
            let panel = NSSavePanel()
            panel.title = "Save Screen Recording"
            panel.allowedContentTypes = [.quickTimeMovie]
            panel.canCreateDirectories = true
            panel.directoryURL = HubSettings.captureFolder
            panel.nameFieldStringValue = file.lastPathComponent
            if await present(panel), let url = panel.url {
                do {
                    try ScreenCapture.move(file, to: url)
                    showToast(Toast(title: "Screen Recording Saved", fileURL: url))
                    return
                } catch {
                    let alert = NSAlert(error: error)
                    alert.messageText = "The screen recording couldn't be saved there."
                    _ = await present(alert)
                    continue
                }
            }
            let alert = NSAlert()
            alert.messageText = "Delete the screen recording?"
            alert.informativeText = "The recording of “\(device.name)” hasn't been saved."
            alert.addButton(withTitle: "Save…")
            alert.addButton(withTitle: "Delete")
            alert.buttons[1].hasDestructiveAction = true
            if await present(alert) == .alertSecondButtonReturn {
                try? FileManager.default.removeItem(at: file)
                return
            }
        }
    }

    /// Shows a panel as a sheet on this model's window, or as a dialog when there isn't one (menu bar extra).
    private func present(_ panel: NSSavePanel) async -> Bool {
        if let window, window.isVisible, window.attachedSheet == nil {
            return await panel.beginSheetModal(for: window) == .OK
        }
        NSApp.activate()
        return panel.runModal() == .OK
    }

    private func present(_ alert: NSAlert) async -> NSApplication.ModalResponse {
        if let window, window.isVisible, window.attachedSheet == nil {
            return await alert.beginSheetModal(for: window)
        }
        NSApp.activate()
        return alert.runModal()
    }

    public func showToast(_ toast: Toast) {
        toasts.append(toast)
        Task {
            try? await Task.sleep(for: .seconds(4))
            toasts.removeAll { $0.id == toast.id }
        }
    }

    // MARK: Common device commands

    public func start(_ ids: [DeviceID]? = nil) {
        perform("Starting", (any LifecycleControl).self, requires: .start, on: ids, trackActivity: true) {
            try await $0.start()
        }
    }

    public func shutdown(_ ids: [DeviceID]? = nil, force: Bool = false) {
        perform(force ? "Force Shutting Down" : "Shutting Down", (any LifecycleControl).self,
                      requires: force ? .forceShutdown : .shutdown, on: ids, trackActivity: true) {
            try await $0.shutdown(force: force)
        }
    }

    public func restart(_ ids: [DeviceID]? = nil) {
        perform("Restarting", (any LifecycleControl).self, requires: .restart, on: ids, trackActivity: true) {
            try await $0.restart()
        }
    }

    public func press(_ button: HardwareButton, on ids: [DeviceID]? = nil) {
        perform(button.title, (any HardwareButtons).self, requires: .hardwareButtons, on: ids) {
            guard $0.supportedButtons.contains(button) else { return }
            try await $0.press(button)
        }
    }

    public func rotate(left: Bool, on ids: [DeviceID]? = nil) {
        perform("Rotate", (any OrientationControl).self, requires: .rotation, on: ids) { control in
            let current = try await control.orientation()
            try await control.setOrientation(left ? current.rotatedLeft : current.rotatedRight)
        }
    }

    /// Opens a closed foldable and closes an open one; `open` sets it either way.
    public func fold(open: Bool? = nil, on ids: [DeviceID]? = nil) {
        let title = open == nil ? "Open or Close" : open! ? "Open" : "Close"
        perform(title, (any FoldControl).self, requires: .fold, on: ids) { control in
            if let open {
                try await control.setHingeAngle(open ? 180 : 0)
            } else {
                try await control.toggleFold()
            }
        }
    }

    public func openShell(_ id: DeviceID) {
        Task {
            do {
                let command = try await store.value((any ShellAccess).self, of: id) { try await $0.shellCommandLine() }
                try Terminal.open(command, title: store.device(id)?.name ?? "Device")
            } catch {
                store.report(error, title: "Unable to Open Secure Shell", device: store.device(id))
            }
        }
    }

    public func sendClipboardToDevice(_ ids: [DeviceID]? = nil) {
        guard let text = NSPasteboard.general.string(forType: .string) else {
            store.alerts.append(HubAlert(title: "Failed to send clipboard", message: "Host pasteboard is empty."))
            return
        }
        perform("Send Clipboard", (any ClipboardSync).self, requires: .clipboard, on: ids) {
            try await $0.setClipboard(text)
        }
    }

    public func getClipboardFromDevice(_ id: DeviceID) {
        Task {
            do {
                let text = try await store.value((any ClipboardSync).self, of: id) { try await $0.clipboard() }
                guard !text.isEmpty else { throw DeviceManagerError("Device pasteboard is empty.") }
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(text, forType: .string)
                showToast(Toast(title: "Copied Device Clipboard"))
            } catch {
                store.report(error, title: "Failed to get clipboard", device: store.device(id))
            }
        }
    }

    public func setLocation(_ coordinate: Coordinate?, on ids: [DeviceID]? = nil) {
        let targets = ids ?? selectedSupporting(.location)
        store.stopRoute(on: targets)
        perform("Set Location", (any LocationSimulation).self, requires: .location, on: targets) {
            try await $0.setLocation(coordinate)
        }
    }

    public func importGPX(on ids: [DeviceID]? = nil) {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.init(filenameExtension: "gpx") ?? .xml]
        panel.message = "Choose a GPX file to replay on the device."
        guard panel.runModal() == .OK, let url = panel.url else { return }
        do {
            let points = try GPXParser.parse(Data(contentsOf: url))
            store.playRoute(points, loop: true, on: ids ?? selectedSupporting(.location))
        } catch {
            store.report(error, title: "Failed to Set Location")
        }
    }

    public func zoom(for id: DeviceID) -> ZoomMode { zoom[id] ?? .fit }

    /// Zoom changes animate the whole canvas (device frame, scroll content and centering) in one transaction.
    public func setZoom(_ mode: ZoomMode, for id: DeviceID) {
        withAnimation(HubAnimation.zoom) { zoom[id] = mode }
    }

    public func adjustZoom(_ id: DeviceID, by factor: Double, currentScale: Double) {
        setZoom(.scale(min(4, max(0.1, currentScale * factor))), for: id)
    }

    public func toggleBezels() {
        withAnimation(HubAnimation.zoom) { showBezels.toggle() }
    }
}

final class WeakController {
    weak var value: DisplayController?
    init(_ value: DisplayController) { self.value = value }
}

enum Terminal {
    /// Opens Terminal running the given command (via a temporary .command file; needs no automation permission).
    static func open(_ command: [String], title: String) throws {
        let quoted = command.map { arg in
            arg.allSatisfy { $0.isLetter || $0.isNumber || "-_./:=@".contains($0) } ? arg
                : "'" + arg.replacingOccurrences(of: "'", with: "'\\''") + "'"
        }.joined(separator: " ")
        let script = "#!/bin/zsh\nprintf '\\e]0;%s\\a' \(quotedTitle(title))\nclear\nexec \(quoted)\n"
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("devicemanager-shell-\(UUID().uuidString.prefix(8)).command")
        try script.write(to: url, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: url.path)
        NSWorkspace.shared.open(url)
    }

    private static func quotedTitle(_ title: String) -> String {
        "'" + title.replacingOccurrences(of: "'", with: "") + "'"
    }
}
