import Foundation
import DeviceManagerCore
import PlatformFake
import Testing

@Suite struct ModelTests {
    @Test func deviceIDRoundTrip() {
        let id = DeviceID(platform: "android", local: "avd:Pixel_7")
        #expect(id.platform == "android")
        #expect(id.local == "avd:Pixel_7")
        #expect(id.rawValue == "android/avd:Pixel_7")
    }

    @Test func orientationRotationsCycle() {
        for orientation in DeviceOrientation.allCases {
            #expect(orientation.rotatedLeft.rotatedRight == orientation)
            #expect(orientation.rotatedLeft.rotatedLeft.rotatedLeft.rotatedLeft == orientation)
        }
    }

    @Test func textSizeSteps() {
        #expect(TextSize.extraSmall.smaller == nil)
        #expect(TextSize.accessibilityExtraExtraExtraLarge.larger == nil)
        #expect(TextSize.large.larger == .extraLarge)
    }

    @Test func appFilters() {
        let app = AppInfo(id: "com.example", name: "Example", isSystem: false, isDebuggable: true)
        #expect(app.matches(.removable))
        #expect(app.matches(.developer))
        #expect(!app.matches(.defaultApps))
    }
}

@Suite struct LocationTests {
    let gpx = """
    <?xml version="1.0"?>
    <gpx version="1.1"><trk><trkseg>
      <trkpt lat="37.3349" lon="-122.0090"><ele>10</ele><time>2026-01-01T10:00:00Z</time></trkpt>
      <trkpt lat="37.3360" lon="-122.0100"><time>2026-01-01T10:00:30Z</time></trkpt>
      <trkpt lat="37.3370" lon="-122.0110"><time>2026-01-01T10:01:00Z</time></trkpt>
    </trkseg></trk></gpx>
    """

    @Test func parsesTrackPoints() throws {
        let points = try GPXParser.parse(Data(gpx.utf8))
        #expect(points.count == 3)
        #expect(points[0].coordinate.latitude == 37.3349)
        #expect(points[0].coordinate.altitude == 10)
        #expect(points[1].time != nil)
    }

    @Test func scheduleUsesTimestamps() throws {
        let schedule = RoutePlayer.schedule(try GPXParser.parse(Data(gpx.utf8)))
        #expect(schedule.count == 3)
        #expect(abs(schedule[1].1 - 30) < 0.5)
    }

    @Test func distanceIsPlausible() {
        // About 111 km per degree of latitude.
        let d = RoutePlayer.distance(Coordinate(latitude: 0, longitude: 0), Coordinate(latitude: 1, longitude: 0))
        #expect(abs(d - 111_195) < 500)
    }

    @Test func presetsMatchDeviceHub() {
        #expect(LocationPreset.all.count == 14)
    }
}

/// Exercises the plugin contract through the demo platform, the same way the UI does.
@Suite struct PlatformConformanceTests {
    @Test func publishesDevicesAndBoots() async throws {
        let platform = FakePlatform(deviceCount: 2, bootDelay: .milliseconds(50))
        try await platform.activate(context: PluginContext(supportDirectory: FileManager.default.temporaryDirectory))
        var updates = platform.deviceUpdates().makeAsyncIterator()
        let devices = try #require(await updates.next())
        #expect(devices.count == 2)
        let device = try #require(devices.first)

        let session = try await platform.session(for: device.id)
        let lifecycle = try #require(session.capability((any LifecycleControl).self))
        if !device.state.isRunning { try await lifecycle.start() }

        var running: DeviceSnapshot?
        for _ in 0..<50 {
            if let list = await updates.next(), let current = list.first(where: { $0.id == device.id }),
               current.state == .booted {
                running = current
                break
            }
        }
        let booted = try #require(running)

        // Every advertised capability must be backed by the session.
        let checks: [CapabilityID: Bool] = [
            .display: session.capability((any DisplayStreaming).self) != nil,
            .touch: session.capability((any TouchInput).self) != nil,
            .appearance: session.capability((any AppearanceControl).self) != nil,
            .battery: session.capability((any BatterySimulation).self) != nil,
            .apps: session.capability((any AppManagement).self) != nil,
            .logs: session.capability((any LogStreaming).self) != nil,
        ]
        for (capability, supported) in checks where booted.supports(capability) {
            #expect(supported, "\(capability) advertised but not implemented")
        }

        let appearance = try #require(session.capability((any AppearanceControl).self))
        try await appearance.setAppearance(.dark)
        #expect(try await appearance.appearance() == .dark)

        var frames = try #require(session.capability((any DisplayStreaming).self)).displayFrames().makeAsyncIterator()
        let frame = try #require(try await frames.next())
        #expect(frame.size.width > 0)
        await platform.deactivate(shutdownDevices: true)
    }
}

@MainActor @Suite struct HubStoreTests {
    @Test func tagsAndAliasesPersist() throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("hub-\(UUID().uuidString).json")
        defer { try? FileManager.default.removeItem(at: url) }
        let id = DeviceID(platform: "fake", local: "1")
        let hub = HubStore(fileURL: url)
        hub.addTag("QA", to: id)
        hub.setAlias("My Phone", for: id)
        let reloaded = HubStore(fileURL: url)
        #expect(reloaded.tags(for: id) == ["QA"])
        #expect(reloaded.alias(for: id) == "My Phone")
    }
}

@MainActor @Suite struct PlatformToggleTests {
    private func waitFor(_ condition: @MainActor () -> Bool) async -> Bool {
        for _ in 0..<100 {
            if condition() { return true }
            try? await Task.sleep(for: .milliseconds(20))
        }
        return condition()
    }

    @Test func disabledPlatformsAreHiddenUntilEnabled() async {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("hub-\(UUID().uuidString).json")
        defer { try? FileManager.default.removeItem(at: url) }
        let store = DeviceStore(plugins: [FakePlatform(deviceCount: 2)], hub: HubStore(fileURL: url),
                                disabledPlatforms: ["fake"])
        await store.activate { _ in PluginContext(supportDirectory: FileManager.default.temporaryDirectory) }
        #expect(store.plugins.isEmpty)
        #expect(store.devices.isEmpty)

        await store.setPlatform("fake", enabled: true)
        #expect(store.plugins.count == 1)
        #expect(await waitFor { store.devices.count == 2 })

        await store.setPlatform("fake", enabled: false)
        #expect(store.devices.isEmpty)
        #expect(store.disabledPlatforms == ["fake"])
        #expect(store.plugin(for: DeviceID(platform: "fake", local: "demo-0")) == nil)

        // Turning it back on activates the plugin again.
        await store.setPlatform("fake", enabled: true)
        #expect(await waitFor { store.devices.count == 2 })
    }
}

@Suite struct SubprocessLaunchTests {
    /// A launched program must survive whatever kills its caller's process group or tree: it runs in a session of
    /// its own and belongs to launchd, and its output goes to the log.
    @Test func launchedProgramIsDetached() async throws {
        let log = FileManager.default.temporaryDirectory.appendingPathComponent("dm-launch-\(UUID().uuidString).log")
        defer { try? FileManager.default.removeItem(at: log) }
        let pid = try Subprocess.launch(URL(fileURLWithPath: "/bin/sh"),
                                        ["-c", "echo started; exec sleep 30"], logFile: log)
        defer { kill(pid, SIGKILL) }
        #expect(kill(pid, 0) == 0)
        #expect(getsid(pid) != getsid(0))
        #expect(getpgid(pid) != getpgrp())
        try await Task.sleep(for: .milliseconds(300))
        #expect(try String(contentsOf: log, encoding: .utf8) == "started\n")
        // Not our child: the shell that started it has exited, so launchd adopted it.
        var info = proc_bsdinfo()
        let size = proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &info, Int32(MemoryLayout<proc_bsdinfo>.size))
        #expect(size > 0 && info.pbi_ppid == 1)
    }

    @Test func missingProgramFailsToLaunchQuietly() throws {
        // The shell starts it in the background, so a bad path shows up as a process that's gone at once.
        let pid = try Subprocess.launch(URL(fileURLWithPath: "/nonexistent/program"), [])
        usleep(200_000)
        #expect(kill(pid, 0) != 0)
    }
}
