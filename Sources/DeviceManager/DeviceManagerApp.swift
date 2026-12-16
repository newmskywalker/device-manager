import AppKit
import DeviceManagerCore
import DeviceManagerUI
import PlatformAndroid
import PlatformFake
import PlatformIOS
import SwiftUI

@main
struct DeviceManagerApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate
    @State private var store: DeviceStore
    /// Backs the menu bar extra and the menus when no hub window is focused.
    @State private var appModel: HubModel

    init() {
        HubSettings.registerDefaults()
        let support = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Device Manager", isDirectory: true)
        var plugins: [any PlatformPlugin] = [AndroidPlatform(), SimulatorPlatform()]
        if ProcessInfo.processInfo.arguments.contains("--demo") || ProcessInfo.processInfo.environment["DEVICE_MANAGER_DEMO"] == "1" {
            plugins.append(FakePlatform())
        }
        let disabled: Set<PlatformID> = UserDefaults.standard.bool(forKey: HubSettings.iosSimulatorsEnabled)
            ? [] : [SimulatorPlatform.platformID]
        let store = DeviceStore(plugins: plugins, hub: HubStore(fileURL: support.appendingPathComponent("hub.json")),
                                disabledPlatforms: disabled)
        _store = State(initialValue: store)
        _appModel = State(initialValue: HubModel(store: store))
        AppDelegate.store = store

        Task { @MainActor in
            await store.activate { plugin in
                var settings: [String: String] = [:]
                if let sdk = UserDefaults.standard.string(forKey: HubSettings.androidSDKPath), !sdk.isEmpty {
                    settings["android.sdkPath"] = sdk
                }
                return PluginContext(
                    supportDirectory: support.appendingPathComponent(plugin.id.rawValue, isDirectory: true),
                    settings: settings)
            }
        }
    }

    var body: some Scene {
        WindowGroup("Device Manager", id: HubScene.mainWindow, for: DeviceID.self) { $initial in
            HubWindowRoot(store: store, initial: initial)
        }
        .defaultSize(width: 1200, height: 820)
        .commands { HubCommands(fallback: appModel) }
        // Links go to a hub window (a new one only when none is open), never to the compact device windows.
        .handlesExternalEvents(matching: ["*"])

        WindowGroup("Device", id: HubScene.deviceWindow, for: DeviceID.self) { $id in
            if let id {
                CompactWindowRoot(store: store, deviceID: id)
            }
        }
        .defaultSize(width: 380, height: 760)
        .windowResizability(.contentMinSize)
        .handlesExternalEvents(matching: [])

        Settings {
            HubSettingsView(store: store)
        }

        MenuBarExtra("Device Manager", systemImage: "iphone.gen3.radiowaves.left.and.right") {
            MenuBarContent(model: appModel)
        }
    }
}

final class AppDelegate: NSObject, NSApplicationDelegate {
    static var store: DeviceStore?
    private var terminating = false

    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.setActivationPolicy(.regular)
        NSWindow.allowsAutomaticWindowTabbing = true
        NSApp.activate()
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { false }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        guard let store = AppDelegate.store, !terminating else { return .terminateNow }
        terminating = true
        let stop = QuitBehavior.shouldStopDevices()
        Task { @MainActor in
            await store.deactivate(shutdownDevices: stop)
            sender.reply(toApplicationShouldTerminate: true)
        }
        return .terminateLater
    }
}
