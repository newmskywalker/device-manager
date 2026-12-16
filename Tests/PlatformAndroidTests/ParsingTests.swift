import EmulatorProtos
import Foundation
import DeviceManagerCore
@testable import PlatformAndroid
import Testing

@Suite struct AndroidParsingTests {
    @Test func devicesList() {
        let list = """
        emulator-5554          device product:sdk_gphone64_arm64 model:sdk_gphone64_arm64 device:emu64a transport_id:1
        R5CT1234ABC            unauthorized usb:1-1 transport_id:2
        192.168.1.20:41235     device product:panther model:Pixel_7 device:panther transport_id:3
        """
        let devices = ADBDevice.parse(list: list)
        #expect(devices.count == 3)
        #expect(devices[0].isEmulator)
        #expect(devices[1].state == "unauthorized")
        #expect(devices[2].isNetwork)
        #expect(devices[2].model == "Pixel 7")
    }

    @Test func getprop() {
        let props = AndroidParsing.getprop("[ro.product.model]: [Pixel 7]\n[ro.build.version.sdk]: [35]\n[empty]: []")
        #expect(props["ro.product.model"] == "Pixel 7")
        #expect(props["ro.build.version.sdk"] == "35")
        #expect(props["empty"] == "")
    }

    @Test func wmSizeAndDensityPreferOverride() {
        #expect(AndroidParsing.wmSize("Physical size: 1080x2400") == CGSizeValue(width: 1080, height: 2400))
        #expect(AndroidParsing.wmSize("Physical size: 1080x2400\nOverride size: 720x1600")
            == CGSizeValue(width: 720, height: 1600))
        #expect(AndroidParsing.wmDensity("Physical density: 420\nOverride density: 320") == 320)
    }

    @Test func packages() {
        let parsed = AndroidParsing.packages("""
        package:/data/app/~~abc==/com.example.app-1/base.apk=com.example.app
        package:/system/app/Foo/Foo.apk=com.android.foo
        """)
        #expect(parsed.map(\.id) == ["com.example.app", "com.android.foo"])
        #expect(parsed[0].path.hasSuffix("base.apk"))
        #expect(AndroidParsing.displayName(forPackage: "com.google.android.apps.maps") == "Maps")
    }

    @Test func packageVersions() {
        let text = "  Package [com.a] (123):\n    versionName=1.2.3\n  Package [com.b] (456):\n    versionName=9\n"
        #expect(AndroidParsing.packageVersions(text) == ["com.a": "1.2.3", "com.b": "9"])
    }

    @Test func logcatThreadtime() throws {
        let entry = try #require(AndroidParsing.logcat(
            "12-12 20:44:05.318  1234  5678 W System.err: Seeding context", id: 7))
        #expect(entry.level == .warning)
        #expect(entry.tag == "System.err")
        #expect(entry.pid == 1234)
        #expect(entry.message == "Seeding context")
        #expect(AndroidParsing.logcat("--------- beginning of main", id: 1) == nil)
    }

    @Test func dropbox() {
        let text = """
        Drop box contents: 3 entries
        2026-12-12 10:00:00 data_app_crash (text, 1234 bytes)
            Process: com.example.app PID: 99
        2026-12-12 10:05:00 data_app_anr (compressed text, 88 bytes)
            Process: com.example.slow
        2026-12-12 10:06:00 SYSTEM_BOOT (text, 10 bytes)
        """
        let entries = AndroidParsing.dropbox(text)
        #expect(entries.count == 3)
        #expect(entries[0].byteCount == 1234)
        #expect(AndroidParsing.process(fromPreview: entries[0].preview) == "com.example.app")
        #expect(AndroidParsing.reportCategory(forDropboxTag: "data_app_crash") == .crash)
        #expect(AndroidParsing.reportCategory(forDropboxTag: "data_app_anr") == .spin)
        #expect(AndroidParsing.reportCategory(forDropboxTag: "SYSTEM_BOOT") == .log)
        #expect(AndroidParsing.reportCategory(forDropboxTag: "system_server_strictmode") == .diagnostic)
    }

    @Test func mdns() {
        let services = AndroidParsing.mdnsServices("""
        List of discovered mdns services
        adb-ABC-xyz\t_adb-tls-pairing._tcp.\t192.168.1.5:37000
        adb-ABC-xyz\t_adb-tls-connect._tcp.\t192.168.1.5:41235
        """)
        #expect(services.count == 2)
        #expect(services[0].type == "_adb-tls-pairing._tcp")
        #expect(services[1].address == "192.168.1.5:41235")
    }

    @Test func battery() {
        let status = AndroidParsing.battery("Current Battery Service state:\n  AC powered: false\n  USB powered: true\n  level: 64\n")
        #expect(status == BatteryStatus(level: 64, isCharging: true))
    }

    @Test func textSizeAndFilters() {
        for size in TextSize.allCases {
            #expect(AndroidParsing.textSize(forFontScale: AndroidParsing.fontScales[size]!) == size)
        }
        for filter in ColorFilter.allCases where filter != .none {
            #expect(AndroidParsing.colorFilter(enabled: true, value: AndroidParsing.daltonizerValue(filter)) == filter)
        }
    }

    @Test func rotationMapping() {
        #expect(AndroidParsing.naturalPoint(x: 0.25, y: 0.75, quarterTurns: 0) == (0.25, 0.75))
        let p = AndroidParsing.naturalPoint(x: 0.1, y: 0.2, quarterTurns: 2)
        #expect(abs(p.x - 0.9) < 1e-9 && abs(p.y - 0.8) < 1e-9)
        // Four quarter turns map back to the start.
        var q = (x: 0.3, y: 0.6)
        for _ in 0..<4 { q = AndroidParsing.naturalPoint(x: q.x, y: q.y, quarterTurns: 1) }
        #expect(abs(q.x - 0.3) < 1e-9 && abs(q.y - 0.6) < 1e-9)
    }

    @Test func shellQuote() {
        #expect(AndroidParsing.shellQuote("it's") == "'it'\\''s'")
    }

    @Test func iniRoundTrip() {
        let values = IniFile.parse("# comment\nhw.keyboard = yes\navd.ini.displayname=Pixel 7\n")
        #expect(values["hw.keyboard"] == "yes")
        #expect(values["avd.ini.displayname"] == "Pixel 7")
    }

    @Test func avdFormFactors() {
        func avd(_ config: [String: String]) -> AVD {
            AVD(name: "x", directory: URL(fileURLWithPath: "/tmp/x.avd"), config: config)
        }
        #expect(avd(["tag.id": "android-wear"]).formFactor == .watch)
        #expect(avd(["tag.id": "google-tv"]).formFactor == .tv)
        #expect(avd(["hw.device.name": "pixel_fold"]).formFactor == .foldable)
        #expect(avd(["hw.lcd.width": "2560", "hw.lcd.height": "1600", "hw.lcd.density": "320"]).formFactor == .tablet)
        #expect(avd(["hw.lcd.width": "1080", "hw.lcd.height": "2400", "hw.lcd.density": "420"]).formFactor == .phone)
        #expect(avd(["image.sysdir.1": "system-images/android-35/google_apis/arm64-v8a/"]).apiLevel == "35")
    }

    @Test func discoveryMatchesRenamedAVDByID() {
        let renamed = RunningEmulator.parse(
            ["avd.id": "Pixel_7_API_35__2_", "avd.name": "Pixel 7 API 35 (2)", "port.serial": "5556",
             "grpc.port": "8556", "grpc.token": "t"], pid: 42)
        #expect(renamed?.avdName == "Pixel_7_API_35__2_")
        #expect(renamed?.consolePort == 5556 && renamed?.grpcPort == 8556)
        let legacy = RunningEmulator.parse(["avd.name": "Old_AVD", "port.serial": "5554", "grpc.port": "8554"], pid: 1)
        #expect(legacy?.avdName == "Old_AVD")
        #expect(RunningEmulator.parse(["avd.id": "X"], pid: 1) == nil)
    }

    @Test func emulatorFramesCarryRotation() throws {
        var image = Android_Emulation_Control_Image()
        image.format.width = 2
        image.format.height = 1
        image.format.rotation.rotation = .landscape
        image.image = Data(repeating: 0xFF, count: 2 * 1 * 4)
        let frame = try #require(EmulatorConnection.makeFrame(image))
        #expect(frame.quarterTurns == 1)
        #expect(frame.size == CGSize(width: 2, height: 1))
    }
}

@Suite struct AndroidUIHierarchyTests {
    let dump = """
    <?xml version='1.0' encoding='UTF-8' standalone='yes' ?><hierarchy rotation="0"><node index="0" text="" \
    resource-id="" class="android.widget.FrameLayout" package="com.example" content-desc="" clickable="false" \
    enabled="true" focused="false" bounds="[0,0][1080,2400]"><node index="0" text="Sign In" \
    resource-id="com.example:id/sign_in" class="android.widget.Button" package="com.example" content-desc="" \
    clickable="true" enabled="true" focused="false" bounds="[340,2050][740,2150]" /><node index="1" text="" \
    resource-id="" class="android.widget.ImageView" content-desc="Settings" clickable="true" enabled="false" \
    focused="true" bounds="[960,63][1080,183]" /></node></hierarchy>
    """

    @Test func elementsAreInScreenFractions() throws {
        let elements = AndroidUIHierarchy.parse(dump, naturalSize: CGSize(width: 1080, height: 2400))
        #expect(elements.count == 3)
        let button = try #require(elements.first { $0.label == "Sign In" })
        #expect(button.role == "Button")
        #expect(button.identifier == "sign_in")
        #expect(button.isClickable && button.isEnabled && !button.isFocused)
        #expect(button.depth == 1)
        #expect(abs(button.center.x - 0.5) < 0.001)
        #expect(abs(button.center.y - 0.875) < 0.001)
        let settings = try #require(elements.first { $0.label == "Settings" })  // content-desc stands in for text
        #expect(!settings.isEnabled && settings.isFocused)
    }

    @Test func rotationSwapsTheScreen() throws {
        let turned = dump.replacingOccurrences(of: "rotation=\"0\"", with: "rotation=\"1\"")
            .replacingOccurrences(of: "[0,0][1080,2400]", with: "[0,0][2400,1080]")
            .replacingOccurrences(of: "[340,2050][740,2150]", with: "[1000,490][1400,590]")
        let elements = AndroidUIHierarchy.parse(turned, naturalSize: CGSize(width: 1080, height: 2400))
        let button = try #require(elements.first { $0.label == "Sign In" })
        #expect(abs(button.center.x - 0.5) < 0.001)
        #expect(abs(button.center.y - 0.5) < 0.001)
    }

    @Test func withoutASizeTheFirstNodeIsTheScreen() {
        let elements = AndroidUIHierarchy.parse(dump, naturalSize: nil)
        #expect(elements.first?.frame == CGRect(x: 0, y: 0, width: 1, height: 1))
    }
}
