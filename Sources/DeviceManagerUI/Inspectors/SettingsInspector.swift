import DeviceManagerCore
import SwiftUI

/// Values read back from one device so the inspector can show current (or mixed) settings.
struct DeviceSettingsValues: Sendable {
    var appearance: Appearance?
    var appearanceOptions: [Appearance] = Appearance.allCases
    var accessibility: AccessibilityState?
    var supportedAccessibility: Set<AccessibilityFeature> = []
    var screenReaderName = "Screen Reader"
    var battery: BatteryStatus?
    var slowAnimations: Bool?
    var biometric: BiometricKind?
}

/// Settings for every selected device at once. Mixed values show as "Multiple Values".
struct SettingsInspector: View {
    let model: HubModel
    let devices: [DeviceSnapshot]
    @State private var values: [DeviceID: DeviceSettingsValues] = [:]
    @State private var batteryLevel: Double = 100
    @State private var loading = false
    @State private var editingBattery = false

    private var running: [DeviceSnapshot] { devices.filter { $0.state.isRunning } }
    private func ids(_ capability: CapabilityID) -> [DeviceID] {
        running.filter { $0.supports(capability) }.map(\.id)
    }

    var body: some View {
        if running.isEmpty {
            if let device = devices.first {
                NotRunningView(model: model, device: device, what: "settings")
            }
        } else {
            Form {
                appearanceSection
                accessibilitySection
                locationSection
                batterySection
                biometricsSection
                otherSection
            }
            .formStyle(.grouped)
            // Reload after any action and every few seconds, so changes made elsewhere (menus, the device itself) show.
            .task(id: ReloadKey(ids: running.map(\.id), changes: model.store.changeCount)) {
                await load(showProgress: values.isEmpty)
                while !Task.isCancelled {
                    try? await Task.sleep(for: .seconds(4))
                    if Task.isCancelled { break }
                    await load(showProgress: false)
                }
            }
            .overlay(alignment: .top) { if loading { ProgressView().controlSize(.small).padding(4) } }
        }
    }

    // MARK: Loading

    private struct ReloadKey: Hashable {
        var ids: [DeviceID]
        var changes: Int
    }

    private func load(showProgress: Bool = true) async {
        if showProgress { loading = true }
        defer { loading = false }
        var sessions: [(DeviceSnapshot, any DeviceSession)] = []
        for device in running {
            if let session = try? await model.store.session(for: device.id) { sessions.append((device, session)) }
        }
        var result: [DeviceID: DeviceSettingsValues] = [:]
        await withTaskGroup(of: (DeviceID, DeviceSettingsValues).self) { group in
            for (device, session) in sessions {
                group.addTask { (device.id, await Self.fetch(device: device, session: session)) }
            }
            for await (id, v) in group { result[id] = v }
        }
        values = result
        for (id, value) in result { if let slow = value.slowAnimations { model.slowAnimations[id] = slow } }
        if !editingBattery, let level = result.values.compactMap(\.battery?.level).first { batteryLevel = Double(level) }
    }

    nonisolated private static func fetch(device: DeviceSnapshot, session: any DeviceSession) async -> DeviceSettingsValues {
        var v = DeviceSettingsValues()
        if device.supports(.appearance), let control = session.capability((any AppearanceControl).self) {
            v.appearance = try? await control.appearance()
            v.appearanceOptions = control.supportedAppearances
        }
        if device.supports(.accessibility), let control = session.capability((any AccessibilityControl).self) {
            v.accessibility = try? await control.accessibilityState()
            v.supportedAccessibility = control.supportedAccessibilityFeatures
            v.screenReaderName = control.screenReaderName
        }
        if device.supports(.battery), let control = session.capability((any BatterySimulation).self) {
            v.battery = try? await control.battery()
        }
        if device.supports(.slowAnimations), let control = session.capability((any AnimationSpeedControl).self) {
            v.slowAnimations = try? await control.slowAnimations()
        }
        if device.supports(.biometrics), let control = session.capability((any BiometricSimulation).self) {
            v.biometric = control.biometricKind
        }
        return v
    }

    /// One value if every device agrees, otherwise nil (shown as mixed).
    private func common<T: Equatable>(_ ids: [DeviceID], _ get: (DeviceSettingsValues) -> T?) -> T? {
        let all = ids.compactMap { values[$0].flatMap(get) }
        guard let first = all.first, all.allSatisfy({ $0 == first }), all.count == ids.count else { return nil }
        return first
    }

    // MARK: Appearance

    @ViewBuilder private var appearanceSection: some View {
        let targets = ids(.appearance)
        if !targets.isEmpty {
            Section("Appearance") {
                Picker("Appearance", selection: Binding<Appearance?>(
                    get: { common(targets) { $0.appearance } },
                    set: { newValue in
                        guard let newValue else { return }
                        for id in targets { values[id]?.appearance = newValue }
                        model.perform("Set Appearance", (any AppearanceControl).self, on: targets) {
                            try await $0.setAppearance(newValue)
                        }
                    })) {
                    if common(targets, { $0.appearance }) == nil { Text("Multiple Values").tag(Appearance?.none) }
                    // Only the appearances every selected device can use.
                    ForEach(Appearance.allCases.filter { option in
                        targets.allSatisfy { values[$0]?.appearanceOptions.contains(option) ?? true }
                    }, id: \.self) { Text($0.title).tag(Appearance?.some($0)) }
                }
                .pickerStyle(.segmented)
            }
        }
    }

    // MARK: Accessibility

    private func toggleBindings(_ targets: [DeviceID], _ feature: AccessibilityFeature,
                                _ keyPath: WritableKeyPath<AccessibilityState, Bool?>,
                                _ change: @escaping @Sendable (Bool) -> AccessibilityChange) -> [Binding<Bool>] {
        targets.filter { values[$0]?.supportedAccessibility.contains(feature) == true }.map { id in
            Binding(
                get: { values[id]?.accessibility?[keyPath: keyPath] ?? false },
                set: { newValue in
                    values[id]?.accessibility?[keyPath: keyPath] = newValue
                    model.perform("Accessibility", (any AccessibilityControl).self, on: [id]) {
                        try await $0.applyAccessibility(change(newValue))
                    }
                })
        }
    }

    @ViewBuilder private var accessibilitySection: some View {
        let targets = ids(.accessibility)
        if !targets.isEmpty {
            let readerName = common(targets) { $0.screenReaderName } ?? "Screen Reader"
            Section("Accessibility") {
                accessibilityToggle("Reduce Motion", toggleBindings(targets, .reduceMotion, \.reduceMotion) { .reduceMotion($0) })
                accessibilityToggle("Reduce Transparency",
                                    toggleBindings(targets, .reduceTransparency, \.reduceTransparency) { .reduceTransparency($0) })
                accessibilityToggle("Increase Contrast",
                                    toggleBindings(targets, .increaseContrast, \.increaseContrast) { .increaseContrast($0) })
                accessibilityToggle("Show Borders", toggleBindings(targets, .showBorders, \.showBorders) { .showBorders($0) })
                accessibilityToggle(readerName, toggleBindings(targets, .screenReader, \.screenReader) { .screenReader($0) })
                if targets.contains(where: { values[$0]?.supportedAccessibility.contains(.textSize) == true }) {
                    Picker("Text Size", selection: Binding<TextSize?>(
                        get: { common(targets) { $0.accessibility?.textSize } },
                        set: { newValue in
                            guard let newValue else { return }
                            for id in targets { values[id]?.accessibility?.textSize = newValue }
                            model.perform("Set Text Size", (any AccessibilityControl).self, on: targets) {
                                try await $0.applyAccessibility(.textSize(newValue))
                            }
                        })) {
                        if common(targets, { $0.accessibility?.textSize }) == nil {
                            Text("Multiple Values").tag(TextSize?.none)
                        }
                        ForEach(TextSize.allCases, id: \.self) { Text($0.title).tag(TextSize?.some($0)) }
                    }
                }
                if targets.contains(where: { values[$0]?.supportedAccessibility.contains(.colorFilter) == true }) {
                    Picker("Color Filter", selection: Binding<ColorFilter?>(
                        get: { common(targets) { $0.accessibility?.colorFilter } },
                        set: { newValue in
                            guard let newValue else { return }
                            for id in targets { values[id]?.accessibility?.colorFilter = newValue }
                            model.perform("Set Color Filter", (any AccessibilityControl).self, on: targets) {
                                try await $0.applyAccessibility(.colorFilter(newValue))
                            }
                        })) {
                        if common(targets, { $0.accessibility?.colorFilter }) == nil {
                            Text("Multiple Values").tag(ColorFilter?.none)
                        }
                        ForEach(ColorFilter.allCases, id: \.self) { Text($0.title).tag(ColorFilter?.some($0)) }
                    }
                }
            }
        }
    }

    @ViewBuilder
    private func accessibilityToggle(_ title: String, _ bindings: [Binding<Bool>]) -> some View {
        if !bindings.isEmpty {
            Toggle(title, sources: bindings, isOn: \.self)
        }
    }

    // MARK: Location

    @ViewBuilder private var locationSection: some View {
        let targets = ids(.location)
        if !targets.isEmpty {
            Section("Location") {
                Menu("Set Location") {
                    ForEach(LocationPreset.all) { preset in
                        Button(preset.name) { model.setLocation(preset.coordinate, on: targets) }
                    }
                    Divider()
                    Button("Custom Coordinates…") { model.sheet = .customLocation(targets) }
                    Button("Import GPX File…") { model.importGPX(on: targets) }
                }
                if targets.contains(where: model.store.routesPlaying.contains) {
                    Button("Stop Route Playback") { model.store.stopRoute(on: targets) }
                }
            }
        }
    }

    // MARK: Battery

    @ViewBuilder private var batterySection: some View {
        let targets = ids(.battery)
        if !targets.isEmpty {
            Section("Battery") {
                LabeledContent("Level") {
                    HStack {
                        Slider(value: $batteryLevel, in: 0...100, step: 5) { editing in
                            editingBattery = editing
                            if !editing { applyBattery(targets) }
                        }
                        Text("\(Int(batteryLevel))%").monospacedDigit().frame(width: 40, alignment: .trailing)
                    }
                }
                let chargingBindings = targets.map { id in
                    Binding<Bool>(
                        get: { values[id]?.battery?.isCharging ?? false },
                        set: { charging in
                            values[id]?.battery?.isCharging = charging
                            let level = values[id]?.battery?.level ?? Int(batteryLevel)
                            model.perform("Set Battery", (any BatterySimulation).self, on: [id]) {
                                try await $0.setBattery(BatteryStatus(level: level, isCharging: charging))
                            }
                        })
                }
                Toggle("Charging", sources: chargingBindings, isOn: \.self)
                HStack {
                    ForEach([100, 75, 50, 25], id: \.self) { level in
                        Button("\(level)%") {
                            batteryLevel = Double(level)
                            applyBattery(targets)
                        }
                    }
                }
                .controlSize(.small)
            }
        }
    }

    private func applyBattery(_ targets: [DeviceID]) {
        let level = Int(batteryLevel)
        for id in targets {
            let charging = values[id]?.battery?.isCharging ?? false
            values[id]?.battery = BatteryStatus(level: level, isCharging: charging)
            model.perform("Set Battery", (any BatterySimulation).self, on: [id]) {
                try await $0.setBattery(BatteryStatus(level: level, isCharging: charging))
            }
        }
    }

    // MARK: Biometrics

    @ViewBuilder private var biometricsSection: some View {
        let targets = ids(.biometrics)
        if !targets.isEmpty {
            let kind = common(targets) { $0.biometric } ?? .fingerprint
            Section(kind.title) {
                HStack {
                    Button("Matching \(kind.title)") {
                        model.perform("Simulate Match", (any BiometricSimulation).self, on: targets) {
                            try await $0.simulateBiometric(matching: true)
                        }
                    }
                    Button("Non-matching") {
                        model.perform("Simulate Match", (any BiometricSimulation).self, on: targets) {
                            try await $0.simulateBiometric(matching: false)
                        }
                    }
                }
            }
        }
    }

    // MARK: Other

    @ViewBuilder private var otherSection: some View {
        let slowTargets = ids(.slowAnimations)
        Section("Developer") {
            if !slowTargets.isEmpty {
                Toggle("Slow Animations", sources: slowTargets.map { id in
                    Binding<Bool>(
                        get: { values[id]?.slowAnimations ?? false },
                        set: { enabled in
                            values[id]?.slowAnimations = enabled
                            model.perform("Slow Animations", (any AnimationSpeedControl).self, on: [id]) {
                                try await $0.setSlowAnimations(enabled)
                            }
                        })
                }, isOn: \.self)
            }
            if !ids(.memoryWarning).isEmpty {
                Button("Simulate Memory Warning") {
                    model.perform("Memory Warning", (any MemoryWarningSimulation).self, on: ids(.memoryWarning)) {
                        try await $0.simulateMemoryWarning()
                    }
                }
            }
            if !ids(.softwareKeyboard).isEmpty {
                Button("Toggle Software Keyboard") {
                    model.perform("Software Keyboard", (any SoftwareKeyboardControl).self,
                                        on: ids(.softwareKeyboard)) { try await $0.toggleSoftwareKeyboard() }
                }
            }
            if !ids(.shake).isEmpty {
                Button("Shake") {
                    model.perform("Shake", (any ShakeSimulation).self, on: ids(.shake)) { try await $0.shake() }
                }
            }
        }
    }
}
