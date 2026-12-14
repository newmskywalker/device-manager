import CoreVideo
import Foundation
import IOSurface
import DeviceManagerCore
@testable import PlatformIOS
import Testing

@Suite struct SimulatorParsingTests {
    let listJSON = """
    {
      "devicetypes": [
        {"identifier": "com.apple.CoreSimulator.SimDeviceType.iPhone-17", "name": "iPhone 17",
         "productFamily": "iPhone", "modelIdentifier": "iPhone18,3"},
        {"identifier": "com.apple.CoreSimulator.SimDeviceType.iPad-Air", "name": "iPad Air", "productFamily": "iPad"},
        {"identifier": "com.apple.CoreSimulator.SimDeviceType.Watch", "name": "Apple Watch", "productFamily": "Apple Watch"}
      ],
      "runtimes": [
        {"identifier": "com.apple.CoreSimulator.SimRuntime.iOS-27-2", "name": "iOS 27.2", "version": "27.2",
         "buildversion": "24B8117", "platform": "iOS", "isAvailable": true},
        {"identifier": "com.apple.CoreSimulator.SimRuntime.watchOS-27-0", "name": "watchOS 27.0", "version": "27.0",
         "platform": "watchOS", "isAvailable": true}
      ],
      "devices": {
        "com.apple.CoreSimulator.SimRuntime.iOS-27-2": [
          {"udid": "AAAA", "name": "iPhone 17", "state": "Booted", "isAvailable": true,
           "deviceTypeIdentifier": "com.apple.CoreSimulator.SimDeviceType.iPhone-17"},
          {"udid": "BBBB", "name": "iPad Air", "state": "Shutdown", "isAvailable": true,
           "deviceTypeIdentifier": "com.apple.CoreSimulator.SimDeviceType.iPad-Air"},
          {"udid": "CCCC", "name": "Broken", "state": "Shutdown", "isAvailable": false}
        ],
        "com.apple.CoreSimulator.SimRuntime.watchOS-27-0": [
          {"udid": "DDDD", "name": "Watch", "state": "Shutdown", "isAvailable": true,
           "deviceTypeIdentifier": "com.apple.CoreSimulator.SimDeviceType.Watch"}
        ]
      }
    }
    """

    func state(bridge: Bool) throws -> SimulatorPlatform.State {
        let list = try JSONDecoder().decode(SimctlList.self, from: Data(listJSON.utf8))
        var state = SimulatorPlatform.State()
        state.deviceTypes = Dictionary(uniqueKeysWithValues: (list.devicetypes ?? []).map { ($0.identifier, $0) })
        state.runtimes = Dictionary(uniqueKeysWithValues: (list.runtimes ?? []).map { ($0.identifier, $0) })
        state.devices = list.devices ?? [:]
        state.profiles["com.apple.CoreSimulator.SimDeviceType.iPhone-17"] = SimDeviceProfile(
            pixelSize: CGSizeValue(width: 1206, height: 2622), scale: 3, pitch: 460, cornerRadius: 62,
            biometric: .faceID)
        return state
    }

    @Test func listsOnlyAvailableIOSSimulators() throws {
        var state = try state(bridge: false)
        let devices = SimulatorPlatform.snapshots(from: &state)
        // Sorted by name.
        #expect(devices.map(\.id.local) == ["BBBB", "AAAA"])
        let iphone = try #require(devices.first { $0.id.local == "AAAA" })
        #expect(iphone.id.platform == "ios")
        #expect(iphone.state == .booted)
        #expect(iphone.osDescription == "iOS 27.2")
        #expect(iphone.model == "iPhone 17")
        #expect(iphone.displaySize == CGSizeValue(width: 1206, height: 2622))
        #expect(iphone.biometricKind == .faceID)
        #expect(abs(iphone.screenCornerFraction - 186.0 / 1206.0) < 0.001)
        let ipad = try #require(devices.first { $0.id.local == "BBBB" })
        #expect(ipad.osName == "iPadOS")
        #expect(ipad.formFactor == .tablet)
        #expect(ipad.state == .shutdown)
    }

    @Test func capabilitiesFollowStateAndBridge() throws {
        var state = try state(bridge: false)
        let withoutBridge = SimulatorPlatform.snapshots(from: &state)
        let booted = try #require(withoutBridge.first { $0.id.local == "AAAA" })
        #expect(booted.supports(.shutdown) && booted.supports(.apps) && booted.supports(.biometrics))
        #expect(!booted.supports(.display) && !booted.supports(.touch), "screen needs the simulator frameworks")
        #expect(!booted.supports(.rotation) && !booted.supports(.snapshots))
        let stopped = try #require(withoutBridge.first { $0.id.local == "BBBB" })
        #expect(stopped.supports(.start) && stopped.supports(.remove) && !stopped.supports(.shutdown))
    }

    @Test func transitionsShowUntilSimctlAgrees() throws {
        var state = try state(bridge: false)
        state.transitions["BBBB"] = (.booting, Date())
        func ipadState() -> DeviceState? { SimulatorPlatform.snapshots(from: &state).first { $0.id.local == "BBBB" }?.state }
        #expect(ipadState() == .booting)
        state.devices["com.apple.CoreSimulator.SimRuntime.iOS-27-2"]?[1].state = "Booted"
        #expect(ipadState() == .booted)
        #expect(state.transitions["BBBB"] == nil)
    }

    @Test func parsesDeviceProfiles() {
        let capabilities: [String: Any] = ["capabilities": [
            "ScreenDimensionsCapability": ["main-screen-width": 1206, "main-screen-height": 2622,
                                           "main-screen-scale": 3, "main-screen-pitch": 460],
            "displays": [["cornerRadiusUL": 62, "width": 1206, "height": 2622]],
            "HomeButtonType": 2,
        ]]
        let profile = SimDeviceProfile.parse(capabilities: capabilities,
                                             profile: ["supportedFeatures": ["com.apple.touch-id": true]])
        #expect(profile.pixelSize == CGSizeValue(width: 1206, height: 2622))
        #expect(profile.pitch == 460)
        #expect(profile.biometric == .touchID)
        #expect(!profile.hasHomeButton)
    }

    @Test func parsesFoldableScreens() {
        // The iPhone Duo: an outer screen rounded only on its outer edge, and an inner screen stored on its side.
        let capabilities: [String: Any] = ["capabilities": [
            "ScreenDimensionsCapability": ["main-screen-width": 1398, "main-screen-height": 2034, "main-screen-scale": 3],
            "displays": [
                ["screenID": 1, "nativeRotation": 0, "cornerRadiusUL": 8, "cornerRadiusUR": 59,
                 "cornerRadiusLL": 8, "cornerRadiusLR": 59, "displayType": "integrated", "width": 1398, "height": 2034,
                 "scale": 3],
                ["screenID": 3, "nativeRotation": 270, "cornerRadiusUL": 55, "displayType": "integrated",
                 "width": 2007, "height": 2853],
                ["screenID": 2, "displayType": "tvOut"],
            ],
        ]]
        let profile = SimDeviceProfile.parse(capabilities: capabilities, profile: [:])
        #expect(profile.cornerRadius == 59)
        #expect(profile.screenTurns == [3: 1])
        #expect(profile.innerScreenID == 3)
        #expect(profile.isFoldable)
        // The outer screen is square on the hinge (leading) side; corners are in pixels over the short side.
        let outer = profile.screenShapes[1]
        #expect(outer?.hinge == .leading)
        #expect(outer?.topLeading == 24.0 / 1398)
        #expect(outer?.topTrailing == 177.0 / 1398)
        #expect(outer?.isHingeCorner(3) == true && outer?.isHingeCorner(0) == true && outer?.isHingeCorner(1) == false)
        // Turned a quarter clockwise, the hinge is on top and the tight corners move with it.
        let turned = outer?.turned(clockwise: 1)
        #expect(turned?.hinge == .top)
        #expect(turned?.topLeading == 24.0 / 1398 && turned?.topTrailing == 24.0 / 1398)
        #expect(turned?.bottomTrailing == 177.0 / 1398)
        #expect(outer?.turned(clockwise: 4) == outer)
        // Screens with even corners have no hinge.
        #expect(ScreenShape.from(corners: [165, 165, 165, 165], shortSide: 2007)?.hinge == nil)
        // One built-in screen plus external outputs isn't a foldable.
        let phone = SimDeviceProfile.parse(capabilities: ["capabilities": ["displays": [
            ["screenID": 1, "displayType": "integrated", "width": 1206, "height": 2622],
            ["screenID": 2, "displayType": "tvOut", "width": 720, "height": 480],
        ]]], profile: [:])
        #expect(!phone.isFoldable)
    }

    @Test func turnsFramesForOrientation() {
        #expect(SimulatorParsing.counterClockwiseTurns(.landscapeLeft) == 1)
        #expect(SimulatorParsing.counterClockwiseTurns(.landscapeRight) == 3)
        // An iPhone turned to landscape right draws its UI turned in a portrait framebuffer: one clockwise turn.
        #expect(SimulatorParsing.uprightTurns(screen: 0, orientation: .landscapeRight) == 1)
        #expect(SimulatorParsing.uprightTurns(screen: 0, orientation: .landscapeLeft) == 3)
        #expect(SimulatorParsing.uprightTurns(screen: 0, orientation: .portraitUpsideDown) == 2)
        // The Duo's inner screen is already stored on its side.
        #expect(SimulatorParsing.uprightTurns(screen: 1, orientation: .portrait) == 1)
        #expect(SimulatorParsing.uprightTurns(screen: 1, orientation: .landscapeRight) == 2)
    }

    @Test func readsDevicectlOrientation() {
        let json = Data(#"{"info":{"outcome":"success"},"result":{"deviceOrientation":"faceUp","deviceOrientationNonFlat":"landscapeRight"}}"#.utf8)
        #expect(SimulatorParsing.orientation(fromDevicectlJSON: json) == .landscapeRight)
        let flat = Data(#"{"result":{"deviceOrientation":"faceDown"}}"#.utf8)
        #expect(SimulatorParsing.orientation(fromDevicectlJSON: flat) == .portrait)
        #expect(SimulatorParsing.orientation(fromDevicectlJSON: Data("{}".utf8)) == nil)
    }

    @Test func encodesHingeReport() {
        // Byte for byte what Device Hub's hinge slider sends for 180°.
        let report = IndigoConnection.hingeReport(angle: 180)
        #expect(report.count == 152)
        #expect(Array(report.prefix(8)) == [0xD3, 0, 0, 0, 4, 0, 0, 0x81])
        #expect(report.range(of: Data("com.apple.Virtualization.VirtualMachines".utf8)) != nil)
        #expect(report.range(of: Data("hinge-slider-control".utf8)) != nil)
        let marker = report.range(of: Data([0x3F, 0, 0, 0x04]))!
        let angle = report.subdata(in: marker.upperBound..<marker.upperBound + 8)
            .withUnsafeBytes { Double(bitPattern: UInt64(littleEndian: $0.loadUnaligned(as: UInt64.self))) }
        #expect(angle == 180)
        // Out-of-range angles are clamped to the hinge's travel.
        #expect(IndigoConnection.hingeReport(angle: 400) == report)
    }

    @Test func encodesOrientationReport() {
        // Byte for byte the orientation picker's report for upside down, captured from the simulator's motion log.
        let captured = """
            d3 00 00 00 04 00 00 81 09 00 00 08 70 72 6f 76 69 64 65 72 00 00 00 00 28 00 00 09 63 6f 6d 2e 61 70 70 \
            6c 65 2e 56 69 72 74 75 61 6c 69 7a 61 74 69 6f 6e 2e 56 69 72 74 75 61 6c 4d 61 63 68 69 6e 65 73 05 00 \
            00 08 74 79 70 65 00 00 00 00 04 00 00 09 65 6e 75 6d 07 00 00 08 73 6f 75 72 63 65 00 00 1a 00 00 09 6f \
            72 69 65 6e 74 61 74 69 6f 6e 2d 70 69 63 6b 65 72 2d 63 6f 6e 74 72 6f 6c 00 00 06 00 00 08 76 61 6c 75 \
            65 00 00 00 03 00 00 89 70 75 64 00
            """
        let bytes = captured.split(separator: " ").map { UInt8($0, radix: 16)! }
        #expect(Array(IndigoConnection.orientationReport(.portraitUpsideDown)) == bytes)
        // The other values, with their captured lengths.
        #expect(IndigoConnection.orientationReport(.portrait).count == 156)
        #expect(IndigoConnection.orientationReport(.landscapeLeft).count == 164)
        #expect(IndigoConnection.orientationReport(.landscapeRight).range(of: Data("landscape-right".utf8)) != nil)
    }

    @Test func mapsUprightPointsToFramebuffer() {
        let point = CGPoint(x: 0.8, y: 0.62)
        #expect(ScreenRotator.framebufferPoint(point, clockwiseTurns: 0) == point)
        // The Duo's inner screen: Settings at (0.80, 0.62) upright is at (0.62, 0.20) in the framebuffer.
        let inner = ScreenRotator.framebufferPoint(point, clockwiseTurns: 1)
        #expect(abs(inner.x - 0.62) < 1e-9 && abs(inner.y - 0.2) < 1e-9)
        for turns in 0..<4 {
            let p = ScreenRotator.framebufferPoint(CGPoint(x: 0.5, y: 0.5), clockwiseTurns: turns)
            #expect(p == CGPoint(x: 0.5, y: 0.5))
        }
    }

    @Test func rotatesFramesUpright() throws {
        // A 2×1 surface: left pixel red, right pixel blue. Turned 90° clockwise it becomes 1×2, red on top.
        let surface = try #require(IOSurface(properties: [.width: 2, .height: 1, .bytesPerElement: 4,
                                                          .pixelFormat: kCVPixelFormatType_32BGRA]))
        surface.lock(options: [], seed: nil)
        let pixels = surface.baseAddress.assumingMemoryBound(to: UInt8.self)
        (pixels[0], pixels[1], pixels[2], pixels[3]) = (0, 0, 255, 255)   // red (BGRA)
        (pixels[4], pixels[5], pixels[6], pixels[7]) = (255, 0, 0, 255)   // blue
        surface.unlock(options: [], seed: nil)
        let buffer = try #require(ScreenRotator(clockwiseTurns: 1).rotate(surface))
        #expect(CVPixelBufferGetWidth(buffer) == 1 && CVPixelBufferGetHeight(buffer) == 2)
        CVPixelBufferLockBaseAddress(buffer, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(buffer, .readOnly) }
        let out = CVPixelBufferGetBaseAddress(buffer)!.assumingMemoryBound(to: UInt8.self)
        let row = CVPixelBufferGetBytesPerRow(buffer)
        #expect(out[2] == 255 && out[0] == 0, "top pixel is red")
        #expect(out[row] == 255 && out[row + 2] == 0, "bottom pixel is blue")
    }

    @Test func parsesListApps() {
        let output = """
        {
            "com.apple.mobilesafari" = {
                ApplicationType = System; CFBundleDisplayName = Safari; CFBundleShortVersionString = "27.0";
                IsHidden = 0; Bundle = "file:///Applications/MobileSafari.app/";
            };
            "com.example.app" = { ApplicationType = User; CFBundleName = Example; IsDeveloperApp = 1; };
        }
        """
        let apps = SimulatorParsing.apps(from: Data(output.utf8))
        #expect(apps.map(\.id) == ["com.example.app", "com.apple.mobilesafari"])
        #expect(apps[0].isDebuggable && !apps[0].isSystem)
        #expect(apps[1].isSystem && apps[1].version == "27.0" && apps[1].path == "/Applications/MobileSafari.app")
    }

    @Test func parsesLogLines() throws {
        let line = #"{"timestamp":"2026-12-12 22:06:57.052135-0800","messageType":"Error","processImagePath":"/usr/libexec/parsecd","subsystem":"com.apple.network","eventMessage":"failed","processID":42}"#
        let entry = try #require(SimulatorParsing.logEntry(fromJSONLine: line, id: 1))
        #expect(entry.level == .error)
        #expect(entry.tag == "parsecd · com.apple.network")
        #expect(entry.date == "22:06:57.052")
        #expect(entry.pid == 42)
        #expect(SimulatorParsing.logEntry(fromJSONLine: "Filtering the log data…", id: 2) == nil)
    }

    @Test func mapsKeysAndText() {
        #expect(SimulatorParsing.hidUsage(forMacKeyCode: 0x00) == 0x04)   // A
        #expect(SimulatorParsing.hidUsage(forMacKeyCode: 0x24) == 0x28)   // Return
        #expect(SimulatorParsing.hidUsage(forMacKeyCode: 0x7E) == 0x52)   // Up arrow
        #expect(SimulatorParsing.hidUsage(forMacKeyCode: 0x38) == 0xE1)   // Shift
        #expect(SimulatorParsing.hidKey(for: "Q")! == (0x14, true))
        #expect(SimulatorParsing.hidKey(for: "?")! == (0x38, true))
        #expect(SimulatorParsing.hidKey(for: " ")! == (0x2C, false))
        #expect(SimulatorParsing.hidKey(for: "é") == nil)
    }

    @Test func mapsTextSizesBothWays() {
        for size in TextSize.allCases {
            #expect(SimulatorParsing.textSize(fromContentSize: SimulatorParsing.contentSize(for: size)) == size)
        }
        #expect(SimulatorParsing.textSize(fromContentSize: "accessibility-large\n") == .accessibilityLarge)
    }

    @Test func parsesBatteryOverride() {
        let output = """
        Current Status Bar Overrides:
        =============================
        Battery State: 1, Battery Level: 42, Not Charging: 0
        """
        #expect(SimulatorParsing.batteryOverride(fromStatusBarList: output) == BatteryStatus(level: 42, isCharging: true))
        #expect(SimulatorParsing.batteryOverride(fromStatusBarList: "Battery State: 0, Battery Level: 7")
                == BatteryStatus(level: 7, isCharging: false))
        #expect(SimulatorParsing.batteryOverride(fromStatusBarList: "Current Status Bar Overrides:\n") == nil)
    }

    @Test func simctlErrorsAreReadable() {
        let output = """
        An error was encountered processing the command (domain=com.apple.CoreSimulator.SimError, code=405):
        Unable to boot device in current state: Booted
        """
        #expect(Simctl.errorMessage(output) == "Unable to boot device in current state: Booted")
    }
}

/// Runs against a real simulator when `DEVICE_MANAGER_TEST_SIMULATOR` names a booted simulator's UDID.
@Suite(.enabled(if: ProcessInfo.processInfo.environment["DEVICE_MANAGER_TEST_SIMULATOR"] != nil))
struct SimulatorIntegrationTests {
    let udid = ProcessInfo.processInfo.environment["DEVICE_MANAGER_TEST_SIMULATOR"] ?? ""

    @Test func streamsTheScreenAndTakesInput() async throws {
        let platform = SimulatorPlatform()
        try await platform.activate(context: PluginContext(supportDirectory: FileManager.default.temporaryDirectory))
        defer { Task { await platform.deactivate(shutdownDevices: false) } }
        var updates = platform.deviceUpdates().makeAsyncIterator()
        let devices = try #require(await updates.next())
        let device = try #require(devices.first { $0.id.local == udid })
        #expect(device.state == .booted)
        let session = try await platform.session(for: device.id)

        // Every advertised capability must be backed by the session.
        let checks: [CapabilityID: Bool] = [
            .display: session.capability((any DisplayStreaming).self) != nil,
            .touch: session.capability((any TouchInput).self) != nil,
            .keyboard: session.capability((any KeyInput).self) != nil,
            .scroll: session.capability((any ScrollInput).self) != nil,
            .hardwareButtons: session.capability((any HardwareButtons).self) != nil,
            .appearance: session.capability((any AppearanceControl).self) != nil,
            .accessibility: session.capability((any AccessibilityControl).self) != nil,
            .battery: session.capability((any BatterySimulation).self) != nil,
            .location: session.capability((any LocationSimulation).self) != nil,
            .biometrics: session.capability((any BiometricSimulation).self) != nil,
            .clipboard: session.capability((any ClipboardSync).self) != nil,
            .memoryWarning: session.capability((any MemoryWarningSimulation).self) != nil,
            .shake: session.capability((any ShakeSimulation).self) != nil,
            .apps: session.capability((any AppManagement).self) != nil,
            .reports: session.capability((any ReportsProvider).self) != nil,
            .info: session.capability((any DeviceInfoProvider).self) != nil,
            .logs: session.capability((any LogStreaming).self) != nil,
            .start: session.capability((any LifecycleControl).self) != nil,
            .shutdown: session.capability((any LifecycleControl).self) != nil,
        ]
        for capability in device.capabilities {
            #expect(checks[capability] ?? true, "\(capability) advertised but not implemented")
        }

        var frames = try #require(session.capability((any DisplayStreaming).self)).displayFrames().makeAsyncIterator()
        let frame = try #require(try await frames.next())
        #expect(frame.size == CGSize(width: device.displaySize?.width ?? 0, height: device.displaySize?.height ?? 0))

        // Home, then a frame arrives because the screen changed.
        try await #require(session.capability((any HardwareButtons).self)).press(.home)
        let next = try #require(try await frames.next())
        #expect(next.sequence > frame.sequence)

        let apps = try await #require(session.capability((any AppManagement).self)).listApps()
        #expect(apps.contains { $0.id == "com.apple.mobilesafari" })

        let appearance = try #require(session.capability((any AppearanceControl).self))
        let original = try await appearance.appearance()
        try await appearance.setAppearance(original == .dark ? .light : .dark)
        #expect(try await appearance.appearance() != original)
        try await appearance.setAppearance(original)
    }
}
