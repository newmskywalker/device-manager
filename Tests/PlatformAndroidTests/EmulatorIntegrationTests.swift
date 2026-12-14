import Foundation
import DeviceManagerCore
@testable import PlatformAndroid
import Testing

/// Runs against a live emulator: `DEVICE_MANAGER_EMULATOR_AVD=Pixel_7_API_35 swift test --filter EmulatorIntegration`.
/// Every test restores what it changes.
@Suite(.serialized, .enabled(if: ProcessInfo.processInfo.environment["DEVICE_MANAGER_EMULATOR_AVD"] != nil))
struct EmulatorIntegrationTests {
    static let avd = ProcessInfo.processInfo.environment["DEVICE_MANAGER_EMULATOR_AVD"] ?? ""

    func makeSession() async throws -> (AndroidPlatform, AndroidSession) {
        let platform = AndroidPlatform()
        try await platform.activate(context: PluginContext(supportDirectory: FileManager.default.temporaryDirectory
            .appendingPathComponent("devicemanager-tests")))
        var updates = platform.deviceUpdates().makeAsyncIterator()
        for _ in 0..<40 {
            if let list = await updates.next(),
               list.contains(where: { $0.id == AndroidPlatform.deviceID(avd: Self.avd) && $0.state == .booted }) { break }
        }
        let session = try await platform.session(for: AndroidPlatform.deviceID(avd: Self.avd))
        return (platform, try #require(session as? AndroidSession))
    }

    @Test func snapshotAdvertisesRunningCapabilities() async throws {
        let (platform, _) = try await makeSession()
        let device = try #require(platform.snapshots().first { $0.id == AndroidPlatform.deviceID(avd: Self.avd) })
        #expect(device.state == .booted)
        #expect(device.displaySize != nil)
        for capability in AndroidPlatform.runningEmulatorCapabilities {
            #expect(device.supports(capability))
        }
        await platform.deactivate(shutdownDevices: false)
    }

    @Test func locationReachesEmulator() async throws {
        let (platform, session) = try await makeSession()
        try await session.setLocation(Coordinate(latitude: 48.8584, longitude: 2.2945))
        let gps = try await session.emulator.gps()
        #expect(abs(gps.latitude - 48.8584) < 1e-4)
        #expect(abs(gps.longitude - 2.2945) < 1e-4)
        await platform.deactivate(shutdownDevices: false)
    }

    @Test func settingsRoundTrip() async throws {
        let (platform, session) = try await makeSession()
        let appearance = try await session.appearance()
        try await session.setAppearance(appearance == .dark ? .light : .dark)
        #expect(try await session.appearance() != appearance)
        try await session.setAppearance(appearance)

        let before = try await session.accessibilityState()
        try await session.applyAccessibility(.increaseContrast(true))
        try await session.applyAccessibility(.textSize(.extraLarge))
        try await session.applyAccessibility(.colorFilter(.tritanopia))
        let after = try await session.accessibilityState()
        #expect(after.increaseContrast == true)
        #expect(after.textSize == .extraLarge)
        #expect(after.colorFilter == .tritanopia)
        try await session.applyAccessibility(.increaseContrast(before.increaseContrast ?? false))
        try await session.applyAccessibility(.textSize(before.textSize ?? .large))
        try await session.applyAccessibility(.colorFilter(before.colorFilter ?? ColorFilter.none))

        let slow = try await session.slowAnimations()
        try await session.setSlowAnimations(!slow)
        #expect(try await session.slowAnimations() == !slow)
        try await session.setSlowAnimations(slow)

        let battery = try await session.battery()
        try await session.setBattery(BatteryStatus(level: 33, isCharging: true))
        #expect(try await session.battery() == BatteryStatus(level: 33, isCharging: true))
        try await session.setBattery(battery)
        await platform.deactivate(shutdownDevices: false)
    }

    @Test func screenReaderToggles() async throws {
        let (platform, session) = try await makeSession()
        try await session.applyAccessibility(.screenReader(true))
        #expect(try await session.accessibilityState().screenReader == true)
        try await session.applyAccessibility(.screenReader(false))
        #expect(try await session.accessibilityState().screenReader == false)
        await platform.deactivate(shutdownDevices: false)
    }

    @Test func clipboardAndOrientation() async throws {
        let (platform, session) = try await makeSession()
        try await session.setClipboard("devicemanager-test")
        #expect(try await session.clipboard() == "devicemanager-test")
        try await session.setOrientation(.landscapeRight)
        #expect(try await session.orientation() == .landscapeRight)
        try await session.setOrientation(.portrait)
        #expect(try await session.orientation() == .portrait)
        await platform.deactivate(shutdownDevices: false)
    }

    @Test func displayStreamsFrames() async throws {
        let (platform, session) = try await makeSession()
        var frames = session.displayFrames().makeAsyncIterator()
        let first = try #require(try await frames.next())
        let second = try #require(try await frames.next())
        #expect(first.size.width > 0)
        #expect(second.sequence >= first.sequence)
        await platform.deactivate(shutdownDevices: false)
    }

    @Test func buttonsReachTheDevice() async throws {
        let (platform, session) = try await makeSession()
        try await session.sh("am start -a android.settings.SETTINGS")
        try await Task.sleep(for: .seconds(1.5))
        try await session.press(.home)
        try await Task.sleep(for: .seconds(1.5))
        let top = try await session.sh("dumpsys activity activities | grep -m1 topResumedActivity")
        #expect(top.contains("launcher"))
        await platform.deactivate(shutdownDevices: false)
    }

    @Test func appsReportsInfoLogsSnapshots() async throws {
        let (platform, session) = try await makeSession()
        let apps = try await session.listApps()
        #expect(apps.contains { $0.id == "com.android.settings" && $0.isSystem })
        _ = try await session.reports(in: .diagnostic)
        let info = try await session.deviceInfo()
        #expect(info.contains { $0.title == "Software" })
        var logs = session.logStream().makeAsyncIterator()
        #expect(try await logs.next() != nil)
        _ = try await session.snapshots()
        await platform.deactivate(shutdownDevices: false)
    }

    @Test func memoryWarningNeedsForegroundApp() async throws {
        let (platform, session) = try await makeSession()
        // A fresh process (each trim level is delivered once per process); NEW_TASK | CLEAR_TASK so Settings
        // opens on its main screen, not a resumed sub-screen.
        try await session.terminate("com.android.settings")
        try await session.sh("am start -f 0x10008000 -n com.android.settings/.Settings")
        try await Task.sleep(for: .seconds(1.5))
        #expect(try await session.foregroundPackage() == "com.android.settings")
        try await session.simulateMemoryWarning()
        // A second warning to the same process is refused by Android; Device Manager explains why.
        await #expect(throws: DeviceManagerError.self) { try await session.simulateMemoryWarning() }
        try await session.press(.home)
        await platform.deactivate(shutdownDevices: false)
    }

    /// Needs DEVICE_MANAGER_TEST_APK: a debuggable APK whose package is app.devicemanager.probe and whose launcher
    /// activity writes shared preferences on start.
    @Test(.enabled(if: ProcessInfo.processInfo.environment["DEVICE_MANAGER_TEST_APK"] != nil))
    func appLifecycle() async throws {
        let (platform, session) = try await makeSession()
        let apk = URL(fileURLWithPath: ProcessInfo.processInfo.environment["DEVICE_MANAGER_TEST_APK"]!)
        let id = "app.devicemanager.probe"
        #expect(session.installableFileExtensions.contains("apk"))
        try await session.install([apk])
        let installed = try await session.listApps().first { $0.id == id }
        #expect(installed?.isSystem == false)
        #expect(installed?.isDebuggable == true)

        try await session.launch(id)
        try await Task.sleep(for: .seconds(2))
        #expect(try await session.foregroundPackage() == id)
        #expect(!(try await session.sh("pidof \(id)")).trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)

        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("devicemanager-it-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let container = try await session.downloadDataContainer(id, to: folder)
        #expect(FileManager.default.fileExists(atPath: container.path))

        try await session.terminate(id)
        try await Task.sleep(for: .seconds(1))
        #expect((try await session.sh("pidof \(id) || true")).trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)

        try await session.clearData(id)
        let prefs = try await session.sh("run-as \(id) ls shared_prefs 2>&1 || true")
        #expect(!prefs.contains("probe.xml"))

        try await session.uninstall(id)
        #expect(try await session.listApps().contains { $0.id == id } == false)
        try await session.press(.home)
        await platform.deactivate(shutdownDevices: false)
    }

    /// Writes to the AVD, so it only runs when DEVICE_MANAGER_TEST_SNAPSHOTS=1 (point it at a throwaway AVD).
    @Test(.enabled(if: ProcessInfo.processInfo.environment["DEVICE_MANAGER_TEST_SNAPSHOTS"] == "1"))
    func snapshotSaveLoadDelete() async throws {
        let (platform, session) = try await makeSession()
        let name = "devicemanager_it_\(UInt32.random(in: 0...UInt32.max))"
        try await session.saveSnapshot(named: name)
        #expect(try await session.snapshots().contains { $0.id == name })
        try await session.sh("am start -n com.android.settings/.Settings")
        try await Task.sleep(for: .seconds(1.5))
        try await session.loadSnapshot(name)
        try await Task.sleep(for: .seconds(2))
        #expect(try await session.foregroundPackage() != "com.android.settings")
        try await session.deleteSnapshot(name)
        #expect(try await session.snapshots().contains { $0.id == name } == false)
        await platform.deactivate(shutdownDevices: false)
    }
}
