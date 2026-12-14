import AppKit
import DeviceManagerCore
import SwiftUI

/// The app's menus, laid out like Device Hub's. Commands act on the focused window's selection and enable
/// themselves from the selected devices' capabilities.
public struct HubCommands: Commands {
    @FocusedValue(\.hubModel) private var focused
    /// Used when no hub window is focused (everything device-specific is then disabled).
    private let fallback: HubModel
    @Environment(\.openWindow) private var openWindow

    public init(fallback: HubModel) {
        self.fallback = fallback
    }

    private var model: HubModel { focused ?? fallback }
    private func ids(_ capability: CapabilityID) -> [DeviceID] { model.selectedSupporting(capability) }
    private func can(_ capability: CapabilityID) -> Bool { !ids(capability).isEmpty }
    private var running: [DeviceID] { model.selected.filter { $0.state.isRunning }.map(\.id) }
    private var biometricTitle: String {
        model.selected.compactMap(\.biometricKind).first?.title ?? "Biometrics"
    }

    public var body: some Commands {
        CommandGroup(replacing: .appTermination) {
            Button("Quit Device Manager") { QuitBehavior.quit(keepDevicesRunning: false) }
                .keyboardShortcut("q")
            Button("Quit and Keep Devices Running") { QuitBehavior.quit(keepDevicesRunning: true) }
                .keyboardShortcut("q", modifiers: [.command, .option])
        }

        CommandGroup(replacing: .newItem) {
            ForEach(model.store.plugins, id: \.id) { plugin in
                ForEach(Array(plugin.creators.enumerated()), id: \.offset) { index, creator in
                    Button(creator.title + "…") { model.sheet = .newDevice(platform: plugin.id, creatorIndex: index) }
                        .keyboardShortcut("n", modifiers: index == 0 ? [.command, .shift] : [.command, .shift, .option])
                }
                ForEach(Array(plugin.pairers.enumerated()), id: \.offset) { index, pairer in
                    Button(pairer.title + "…") { model.sheet = .pair(platform: plugin.id, pairerIndex: index) }
                }
            }
            Divider()
            Button("New Tab") {
                HubScene.pendingTabHost = focused?.window ?? NSApp.keyWindow
                openWindow(id: HubScene.mainWindow)
            }
            .keyboardShortcut("t")
            Button("New Window") { openWindow(id: HubScene.mainWindow) }
                .keyboardShortcut("n")
            Divider()
            Button("Rename…") { if let id = model.primary?.id { model.sheet = .rename(id) } }
                .disabled(model.primary == nil)
        }

        CommandMenu("Device") {
            Button("Start") { model.start() }.disabled(!can(.start))
                .keyboardShortcut("r", modifiers: [.command, .shift])
            Button("Shut Down") { model.shutdown() }.disabled(!can(.shutdown))
            Button("Force Shut Down") { model.shutdown(force: true) }.disabled(!can(.forceShutdown))
            Button("Restart") { model.restart() }.disabled(!can(.restart))
            Divider()
            accessibilityMenu
            appearanceMenu
            batteryMenu
            biometricsMenu
            locationMenu
            Menu("Sound") {
                Button("Increase Volume") { model.press(.volumeUp) }
                Button("Decrease Volume") { model.press(.volumeDown) }
            }
            .disabled(!can(.sound))
            Toggle("Slow Animations", isOn: Binding(
                get: { model.primary.flatMap { model.slowAnimations[$0.id] } ?? false },
                set: { enabled in
                    for id in ids(.slowAnimations) { model.slowAnimations[id] = enabled }
                    model.perform("Slow Animations", (any AnimationSpeedControl).self, requires: .slowAnimations) {
                        try await $0.setSlowAnimations(enabled)
                    }
                }))
                .keyboardShortcut("t", modifiers: [.command, .shift])
                .disabled(!can(.slowAnimations))
            Menu("Keyboard") {
                Button("Toggle Software Keyboard") {
                    model.perform("Software Keyboard", (any SoftwareKeyboardControl).self, requires: .softwareKeyboard) {
                        try await $0.toggleSoftwareKeyboard()
                    }
                }
                .keyboardShortcut("k", modifiers: .command)
                .disabled(!can(.softwareKeyboard))
                Toggle("Send Keyboard Shortcuts to Device", isOn: Bindable(model).keyboardCapture)
            }
            Button("Simulate Memory Warning") {
                model.perform("Memory Warning", (any MemoryWarningSimulation).self, requires: .memoryWarning) {
                    try await $0.simulateMemoryWarning()
                }
            }
            .keyboardShortcut("m", modifiers: [.command, .shift])
            .disabled(!can(.memoryWarning))
            pluginActions(.deviceMenu)
            Divider()
            Button("Reset Content and Settings…") { model.resetCandidates = ids(.resetContent) }
                .disabled(!can(.resetContent))
            Button("Remove…") { model.removalCandidates = ids(.remove) }.disabled(!can(.remove))
        }

        CommandMenu("Controls") {
            Button("Home") { model.press(.home) }.keyboardShortcut("h", modifiers: [.command, .shift])
                .disabled(!can(.hardwareButtons))
            Button("Lock") { model.press(.power) }.keyboardShortcut("l", modifiers: .command)
                .disabled(!can(.hardwareButtons))
            Button("Assistant") { model.press(.assistant) }.keyboardShortcut("s", modifiers: [.command, .shift, .option])
                .disabled(!can(.hardwareButtons))
            Button("App Switcher") { model.press(.appSwitch) }.keyboardShortcut("a", modifiers: [.command, .shift, .control])
                .disabled(!can(.hardwareButtons))
            Button("Back") { model.press(.back) }.keyboardShortcut("b", modifiers: [.command, .shift])
                .disabled(!can(.hardwareButtons))
            Button("Shake") {
                model.perform("Shake", (any ShakeSimulation).self, requires: .shake) { try await $0.shake() }
            }
            .keyboardShortcut("z", modifiers: [.command, .control])
            .disabled(!can(.shake))
            Divider()
            Button("Rotate Left") { model.rotate(left: true) }.keyboardShortcut(.leftArrow, modifiers: .command)
                .disabled(!can(.rotation))
            Button("Rotate Right") { model.rotate(left: false) }.keyboardShortcut(.rightArrow, modifiers: .command)
                .disabled(!can(.rotation))
            Menu("Orientation") {
                ForEach(DeviceOrientation.allCases, id: \.self) { orientation in
                    Button(orientation.title) {
                        model.perform("Rotate", (any OrientationControl).self, requires: .rotation) {
                            try await $0.setOrientation(orientation)
                        }
                    }
                }
            }
            .disabled(!can(.rotation))
            Button("Open Device") { model.fold(open: true) }
                .keyboardShortcut("]", modifiers: [.command, .option])
                .disabled(!can(.fold))
            Button("Close Device") { model.fold(open: false) }
                .keyboardShortcut("[", modifiers: [.command, .option])
                .disabled(!can(.fold))
            Divider()
            Button("Screenshot") { model.takeScreenshot(of: running) }
                .keyboardShortcut("s", modifiers: .command)
                .disabled(running.isEmpty)
            Button(running.contains(where: model.recordingDevices.contains) ? "Stop Recording" : "Record Screen") {
                model.toggleRecording(of: running)
            }
            .keyboardShortcut("r", modifiers: .command)
            .disabled(running.isEmpty)
            Divider()
            Button("Send Clipboard to Device") { model.sendClipboardToDevice() }
                .keyboardShortcut("v", modifiers: [.command, .shift])
                .disabled(!can(.clipboard))
            Button("Get Clipboard from Device") { if let id = ids(.clipboard).first { model.getClipboardFromDevice(id) } }
                .keyboardShortcut("c", modifiers: [.command, .shift])
                .disabled(!can(.clipboard))
            pluginActions(.controlsMenu)
        }

        CommandGroup(replacing: .sidebar) {
            Menu("Filter") {
                Picker("Show", selection: Bindable(model).filter) {
                    ForEach(SidebarFilter.allCases) { Text($0.title).tag($0) }
                }
                .pickerStyle(.inline)
                Picker("Sort By", selection: Bindable(model).sort) {
                    ForEach(SidebarSort.allCases) { Text($0.title).tag($0) }
                }
                .pickerStyle(.inline)
                Toggle("Show Groups", isOn: Bindable(model).showGroups)
            }
            Button(model.sidebarVisible ? "Hide Sidebar" : "Show Sidebar") {
                withAnimation { model.columnVisibility = model.sidebarVisible ? .detailOnly : .all }
            }
            .keyboardShortcut("s", modifiers: [.command, .control])
            .disabled(focused == nil)
        }

        CommandGroup(after: .sidebar) {
            Menu("Inspectors") {
                ForEach(InspectorTab.allCases) { tab in
                    Button(tab.title) {
                        withAnimation(HubAnimation.panel) { model.showInspector = true }
                        model.inspectorTab = tab
                    }
                }
                Divider()
                Button(model.showInspector ? "Hide Inspector" : "Show Inspector") {
                    withAnimation(HubAnimation.panel) { model.showInspector.toggle() }
                }
                    .keyboardShortcut("i", modifiers: [.command, .option])
            }
            Divider()
            if let id = model.primary?.id {
                Button("Zoom In") { model.adjustZoom(id, by: 1.25, currentScale: currentScale(id)) }
                    .keyboardShortcut("+", modifiers: .command)
                Button("Zoom Out") { model.adjustZoom(id, by: 0.8, currentScale: currentScale(id)) }
                    .keyboardShortcut("-", modifiers: .command)
                Button("Zoom to Fit") { model.setZoom(.fit, for: id) }.keyboardShortcut("0", modifiers: .command)
                Button("Actual Size") { model.setZoom(.actual, for: id) }.keyboardShortcut("1", modifiers: .command)
                Button("Physical Size") { model.setZoom(.physical, for: id) }.keyboardShortcut("2", modifiers: .command)
            }
            Button(model.showBezels ? "Hide Product Bezels" : "Show Product Bezels") { model.toggleBezels() }
                .keyboardShortcut("b", modifiers: [.command, .option])
            Divider()
        }

        CommandGroup(before: .windowArrangement) {
            Toggle("Stay On Top", isOn: Bindable(model).stayOnTop)
                .disabled(focused == nil)
        }
    }

    private func currentScale(_ id: DeviceID) -> Double {
        if case .scale(let scale) = model.zoom(for: id) { return scale }
        return 0.35
    }

    @ViewBuilder private var accessibilityMenu: some View {
        Menu("Accessibility") {
            accessibilityToggle("Reduce Motion") { .reduceMotion($0) }
            accessibilityToggle("Reduce Transparency") { .reduceTransparency($0) }
            accessibilityToggle("Increase Contrast") { .increaseContrast($0) }
            accessibilityToggle("Show Borders") { .showBorders($0) }
            Button("Increase Text Size") { stepTextSize(larger: true) }.keyboardShortcut("+", modifiers: [.command, .option])
            Button("Decrease Text Size") { stepTextSize(larger: false) }.keyboardShortcut("-", modifiers: [.command, .option])
            accessibilityToggle("Screen Reader") { .screenReader($0) }
            Divider()
            Menu("Color Filter") {
                ForEach(ColorFilter.allCases, id: \.self) { filter in
                    Button(filter.title) {
                        model.perform("Color Filter", (any AccessibilityControl).self, requires: .accessibility) {
                            try await $0.applyAccessibility(.colorFilter(filter))
                        }
                    }
                }
            }
        }
        .disabled(!can(.accessibility))
    }

    /// Menu toggles flip the current value on each device.
    private func accessibilityToggle(_ title: String, _ change: @escaping @Sendable (Bool) -> AccessibilityChange) -> some View {
        Button(title) {
            model.perform(title, (any AccessibilityControl).self, requires: .accessibility) { control in
                let state = try await control.accessibilityState()
                let current: Bool? = switch change(true) {
                case .reduceMotion: state.reduceMotion
                case .reduceTransparency: state.reduceTransparency
                case .increaseContrast: state.increaseContrast
                case .showBorders: state.showBorders
                case .screenReader: state.screenReader
                default: nil
                }
                try await control.applyAccessibility(change(!(current ?? false)))
            }
        }
    }

    private func stepTextSize(larger: Bool) {
        model.perform("Text Size", (any AccessibilityControl).self, requires: .accessibility) { control in
            let current = try await control.accessibilityState().textSize ?? .default
            if let next = larger ? current.larger : current.smaller {
                try await control.applyAccessibility(.textSize(next))
            }
        }
    }

    @ViewBuilder private var appearanceMenu: some View {
        Menu("Appearance") {
            Button("Toggle Appearance") {
                model.perform("Appearance", (any AppearanceControl).self, requires: .appearance) { control in
                    try await control.setAppearance(try await control.appearance() == .dark ? .light : .dark)
                }
            }
            .keyboardShortcut("a", modifiers: [.command, .shift])
            Divider()
            ForEach(Appearance.allCases, id: \.self) { appearance in
                Button(appearance.title) {
                    model.perform("Appearance", (any AppearanceControl).self, requires: .appearance) {
                        try await $0.setAppearance(appearance)
                    }
                }
            }
        }
        .disabled(!can(.appearance))
    }

    @ViewBuilder private var batteryMenu: some View {
        Menu("Battery") {
            ForEach([100, 75, 50, 25], id: \.self) { level in
                Button("\(level)%") {
                    model.perform("Battery", (any BatterySimulation).self, requires: .battery) { battery in
                        let charging = (try? await battery.battery().isCharging) ?? false
                        try await battery.setBattery(BatteryStatus(level: level, isCharging: charging))
                    }
                }
            }
            Divider()
            Button("Toggle Charging") {
                model.perform("Battery", (any BatterySimulation).self, requires: .battery) { battery in
                    var status = try await battery.battery()
                    status.isCharging.toggle()
                    try await battery.setBattery(status)
                }
            }
        }
        .disabled(!can(.battery))
    }

    @ViewBuilder private var biometricsMenu: some View {
        Menu(biometricTitle) {
            Button("Authorized with \(biometricTitle)") {
                model.perform(biometricTitle, (any BiometricSimulation).self, requires: .biometrics) {
                    try await $0.simulateBiometric(matching: true)
                }
            }
            .keyboardShortcut("m", modifiers: [.command, .option])
            Button("Unauthorized with \(biometricTitle)") {
                model.perform(biometricTitle, (any BiometricSimulation).self, requires: .biometrics) {
                    try await $0.simulateBiometric(matching: false)
                }
            }
            .keyboardShortcut("n", modifiers: [.command, .option])
        }
        .disabled(!can(.biometrics))
    }

    @ViewBuilder private var locationMenu: some View {
        Menu("Location") {
            Button("None") { model.setLocation(nil) }
            Divider()
            ForEach(LocationPreset.all) { preset in
                Button(preset.name) { model.setLocation(preset.coordinate) }
            }
            Divider()
            Button("Custom Coordinates…") { model.sheet = .customLocation(ids(.location)) }
            Button("Import GPX File…") { model.importGPX() }
        }
        .disabled(!can(.location))
    }

    @ViewBuilder
    private func pluginActions(_ placement: PluginAction.Placement) -> some View {
        let actions = model.store.pluginActions(for: model.selected).filter { $0.placement == placement }
        if !actions.isEmpty {
            Divider()
            ForEach(actions) { action in
                Button(action.title) {
                    let ids = model.selected.map(\.id)
                    Task {
                        do { try await action.perform(ids) } catch {
                            model.store.report(error, title: "Unable to Run Action")
                        }
                    }
                }
            }
        }
    }
}
