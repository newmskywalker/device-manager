# Device Manager: a Device Hub–class Mac app for Android (and, later, everything else)

*Long-term implementation plan · 2026-12-12 · working name "Device Manager" (placeholder; we can't use "Device Hub", which is Apple's product name)*

---

## Build status (2026-12-12)

The first build is in `Device Manager/`. It covers M0–M6 and most of M7–M8, and was verified against the `Pixel_7_API_35` emulator.

- **Done and checked on the emulator:** live screen (gRPC), touch from the mouse (portrait and landscape), Home and other buttons, appearance, accessibility settings, battery, rotation, clipboard, apps list, device info, reports (dropbox), logcat, snapshots list, screenshot and screen recording from the UI, Liquid Glass chrome.
- **Verified against Device Hub (same day):** every menu was compared item by item and every Device Manager command was run on the emulator. See `Device Manager/VERIFICATION.md` for the parity table. Seven bugs were found and fixed: stale Settings inspector, TalkBack toggle, renamed AVDs never showing as running, AVD creation without `JAVA_HOME`, app launch, repeated memory warning, and the snapshot list not refreshing. The menus now follow Device Hub's structure (tabs, New Window, Stay On Top, Quit and Keep Devices Running, Filter, Hide/Show Sidebar and Bezels, Fingerprint naming). An opt-in emulator integration suite (11 tests) runs against a real AVD.
- **Built but not yet exercised end to end:** physical devices (no device was attached), wireless pairing, image download during New Virtual Device, bug-report collection, GPX route playback on Android. GPS updates are sent, but Android didn't show the new fix because no app was requesting location.
- **Still to do:**
  - scrcpy-based mirroring for physical devices (they currently poll `screencap`)
  - multi-display and foldable posture
  - Developer ID signing and notarization
  - an iOS Simulator plugin
  - Device Hub items with no Android counterpart yet: Sound input/output routing and Resize mode

## 1. Context

Xcode 27 ships **Device Hub** (`/Applications/Xcode.app/Contents/Applications/DeviceHub.app`, bundle id `com.apple.dt.Devices`, v27.2). It's a single native Mac app for finding, starting, viewing, controlling and inspecting Apple simulators and physical devices. Android developers on the Mac have nothing like it: the emulator's own window, Android Studio's Running Devices pane, `adb`, and scrcpy are all separate tools.

**Goal:** a native macOS app that matches Device Hub's features for **Android emulators and physical Android devices**. It's built on a platform-plugin core, so adding **iOS Simulators** (or Wear OS, Android Auto, TV and others) later means writing a new plugin, with no changes to the core or UI.

**What I verified on this Mac**

| Item | Finding |
|---|---|
| Device Hub app | Thin shell: `DeviceHub` executable (SwiftUI) plus `DevicesTrampoline`. It links `DeviceKit.framework`, `CoreDevice`, `AVConference` (for streaming) and `UniversalHID` (for input). |
| Core framework | `Xcode.app/Contents/SharedFrameworks/DeviceKit.framework` (13 MB). It holds all UI and logic and loads `.devicekitplugin` bundles from `/Library/Developer/DeviceKit/PlugIns`. |
| Platform plug-ins | `SimulatorDeviceKitPlugin`, `CoreDevicePopDeviceKitExtension` (physical devices), `CarPlaySimulator`, `VisionDeviceKitExtension`. **This is the architecture to copy.** |
| Plug-in extension points (from Swift symbols) | `DeviceKitPlugin`, `NewDeviceProvider`, `NewDeviceMenuProvider`, `CompanionDeviceCreationProvider`, `DeviceInfoProvider`, `DeviceViewContentProvider`, `DisplayViewFramebufferProvider` (AVC and VNC variants), `InspectorProvider`, `InspectorSectionProvider`, `InspectorRowProvider`, `InspectorBannerProvider`, `MenuItemProvider`, `MenuSectionProvider`, `MenuBarExtraSectionProvider`, `ActionBarControlProvider`, `ActionBarGroupProvider`, `BannerProvider`, `SettingsCategoryProvider`, `SettingsSectionProvider`, `SimpleActionProvider`, `URLActionProvider` |
| Android SDK | Homebrew `android-commandlinetools` at `/opt/homebrew/share/android-commandlinetools`: emulator 37.3.10, adb 37.0.3, platforms 35 and 36, AVD `Pixel_7_API_35` (arm64-v8a, google_apis). `adb` and `emulator` are **not on PATH**, so SDK discovery has to handle that. |
| Emulator control API | `emulator/lib/*.proto` gRPC: `EmulatorController` (screen stream with MMAP transport, touch/mouse/key/wheel input, GPS, battery, fingerprint, sensors, rotation via physical model, clipboard, audio in/out, logcat, phone/SMS, posture, display configurations, VM state, brightness) plus `SnapshotService`, `UiController` and `AdbService`. |
| Toolchain | Xcode 27.2, Swift 6.4.2, macOS 27.2.1, Apple silicon |

---

## 2. Device Hub feature inventory (what we're matching)

Taken from Device Hub's live menu bar and accessibility tree, and from DeviceKit's localized strings and source-file names.

**Window and navigation**
- Sidebar of devices, grouped (Available / Physical Devices / Virtual Devices / Paired), with search, filter, **sort**, **tags**, and a show/hide-groups toggle
- Device canvas: live screen inside the product bezel, with a **Start** button when the device is off
- Toolbar: Add Device (New Simulator, Pair Nearby Device…), Filter, Hide Sidebar, **Capture Keyboard**, **Resize mode**, Zoom Out / Fit / Actual (Physical) Size / Zoom In, **Switch to compact window**, More Actions (Rename, Open Secure Shell…)
- Tabs, multiple windows, Open in New Window/Tab, Merge Windows, **Stay On Top**, full screen, Hide Product Bezels, Command-Option-drag to pan when zoomed
- Inspector with three categories: **Settings**, **Reports**, **Info** (plus Apps and Profiles panels). Sections can be edited and reordered.
- **Multi-selection**: the inspector applies settings to every selected device and shows mixed values ("multiple different values")
- Banners: starting, stopping, preparing for development, interaction errors, keyboard capture active, "zoomed device exceeds canvas"
- Device-state overlays: offline (single or multiple), passcode-locked, waiting for trust dialog, recovery OS, DFU, kernel panic, mic/camera in use (screen hidden), unsupported kind, no network, live-view timeout and retry

**Device menu:** Start, Shut Down, Force Shut Down, Restart; Accessibility (Reduce Motion, Reduce Transparency, Increase Contrast, Show Borders, Increase/Decrease Text Size, VoiceOver, Color Filters: grayscale/protanopia/deuteranopia/tritanopia); Appearance (Toggle, Light, Dark, Auto); Battery (100/75/50/25%); Face ID / Touch ID / Optic ID (Enrolled, Matching, Non-matching); Location (None, 14 city presets, Custom Coordinates…, Import GPX); Sound (volume ±, input and output device routing); Slow Animations; Show/Hide StandBy; Simulate Fall; Enter Resize Mode; Keyboard (toggle software keyboard, simulate hardware keyboard, simulate trackpad/mouse); CarPlay Simulator; Simulate Memory Warning; Reset Content and Settings…; Rename…; Remove

**Controls menu and action bar:** Home, Lock, Siri, App Switcher, Shake, Action Button, Side Button, Back, TV-remote D-pad (Up/Down/Left/Right/Select/Play-Pause), Rotate Left/Right, orientation (portrait, upside down, landscape L/R, face up/down), Screenshot, Record Screen, get/send clipboard (Use Shared Clipboard)

**Inspectors**
- **Info:** Essential, Hardware, Connection (wired/local network/remote, tunnel IP, last connection), Device Configuration, Displays, Tags, Paired devices, Capabilities list (filterable)
- **Settings:** appearance, accessibility, text size, location, battery, sound (applies to multiple selected devices)
- **Apps:** filters All, Default, Developer, Hidden, Internal, Removable, App Clips; install, uninstall, launch; download, replace, or show the app data container
- **Reports:** Crash, Diagnostic, Log and Spin reports; open, or show in Finder; **Collect sysdiagnose** (with a privacy warning)
- **Profiles** (iOS only): configuration and provisioning profiles; install, remove, view details

**Device creation and OS:** New Simulator sheet with an OS selector (trains and builds, search, download), Pair Nearby Device (wireless pairing with a challenge code), Pair/Unpair Apple Watch, Enable Developer Mode, Reset Content and Settings

**App-level:** Settings window (General: stop simulators on quit; Keyboard: send shortcuts to the device, simulate a hardware keyboard by default, secure keyboard entry; Screen Capture: save location, copy to clipboard after capture); **Quit and Keep Simulators Running**; menu bar extra with a login item (`DevicesMenu`); `devices://` URL scheme; user notifications; suspend on sleep or screen lock

---

## 3. Product decisions (defaults I chose; change them if you like)

| Decision | Choice | Why |
|---|---|---|
| Platform | **Native Swift 6 + SwiftUI** (AppKit where needed: Metal display view, event taps) | Same stack as Device Hub. Gives the best frame-rendering and input latency, plus Liquid Glass design. |
| Minimum OS | macOS 26 | Device Hub requires 26.6. Lets us use current SwiftUI APIs. |
| Visual design | **Liquid Glass required** on supported macOS: standard toolbar/sidebar/inspector, plus `glassEffect` / `GlassEffectContainer` for floating chrome (action bar, banners, toasts) and `.glass` / `.glassProminent` buttons | Your requirement. It also matches Device Hub. If the minimum OS ever drops below 26, gate with `#available` and fall back to materials. |
| Android scope | Emulators **and** physical devices (USB and Wi-Fi) | Device Hub covers both. Emulators come first because they're easier and give the richest controls. |
| Distribution | Developer ID, notarized, **not sandboxed** | We must run `adb`/`emulator`, use event taps and pair over the local network. The Mac App Store isn't viable. |
| SDK | Use the user's existing Android SDK; onboarding installs missing parts through `sdkmanager` | Avoids redistributing Google binaries; the user accepts SDK licenses inside the app. |
| Physical-device mirroring | Bundle **scrcpy-server** (Apache-2.0) and write our own Swift client | It's the proven approach for screen, input, clipboard and audio over adb. |

---

## 4. Architecture

### 4.1 Layers (mirrors DeviceKit)

```
┌──────────────────────────── Device Manager.app (SwiftUI shell) ─────────────────────────────┐
│ App scene · Settings scene · MenuBarExtra · URL handler · AppDelegate (sleep/lock)  │
├─────────────────────────────────── DeviceManagerUI ────────────────────────────────────────┤
│ Sidebar · DeviceCanvas · ActionBar · Inspectors · Menus · Banners · Sheets          │
│ Renders (a) built-in UI driven by capabilities and (b) plugin-contributed descriptors│
├──────────────── DeviceManagerDisplay ───────────────┬──────────── DeviceManagerInput ─────────────┤
│ Metal renderer, bezel compositor, zoom/fit,  │ pointer→touch mapping, multitouch    │
│ screenshot, AVAssetWriter recording          │ gestures, keyboard capture (CGEventTap)│
├──────────────────────────────────── DeviceManagerCore ─────────────────────────────────────┤
│ Device model · Capability protocols · PlatformPlugin protocol · PluginRegistry      │
│ DeviceStore (aggregates plugin streams) · OperationCenter (progress/errors)         │
│ HubStore (tags, aliases, window state, known Wi-Fi devices) · Preferences           │
├───────────────┬──────────────────────┬──────────────────────┬───────────────────────┤
│ PlatformFake  │ PlatformAndroid      │ PlatformAppleSim     │ (future: WearOS,      │
│ (tests,       │  ADBClient           │  (Phase 10)          │  AndroidAuto DHU, TV, │
│  previews)    │  EmulatorControl     │                      │  remote device farms) │
│               │  AndroidSDK          │                      │                       │
│               │  Mirroring (scrcpy)  │                      │                       │
└───────────────┴──────────────────────┴──────────────────────┴───────────────────────┘
```

### 4.2 Core abstractions (DeviceManagerCore)

```swift
public struct PlatformID: Hashable, Sendable { public let rawValue: String }  // "android", "apple-simulator"

public protocol PlatformPlugin: Sendable {
    static var id: PlatformID { get }
    var displayName: String { get }
    func activate(_ ctx: PluginContext) async throws          // SDK discovery, start trackers
    var deviceEvents: AsyncStream<DeviceEvent> { get }        // .added/.updated/.removed(DeviceSnapshot)
    func session(for id: DeviceID) async throws -> any DeviceSession
    var creators: [any DeviceCreator] { get }                 // "New Virtual Device…" flows
    var pairers:  [any DevicePairer]  { get }                 // "Pair Nearby Device…" flows
    func contributions(for devices: [DeviceSnapshot]) -> UIContributions   // extra menus/inspectors/action-bar items
    func deactivate() async
}

public struct DeviceSnapshot: Identifiable, Hashable, Sendable {
    let id: DeviceID; let platform: PlatformID
    var name: String; var model: String; var osName: String; var osVersion: String
    var kind: DeviceKind            // .virtual / .physical
    var formFactor: FormFactor      // phone, tablet, foldable, watch, tv, auto, xr, desktop
    var state: DeviceState          // .shutdown, .booting, .booted, .shuttingDown, .offline,
                                    // .unauthorized(trust), .locked, .recovery, .bootloader, .sideload, .error(String)
    var connection: ConnectionInfo? // usb / wifi / emulator / remote, address, lastSeen
    var capabilities: Set<CapabilityID>   // what the UI may enable
    var tags: [String]
}

public protocol DeviceSession: Actor {
    nonisolated var id: DeviceID { get }
    func capability<C: Capability>(_ type: C.Type) -> C?
}
```

**Capabilities** are small protocols. A plugin implements the ones it supports; the UI asks for them and, when one is missing, shows Device Hub's "Select a device that supports X" disabled state:

| Capability | Main methods |
|---|---|
| `Lifecycle` | start(options), shutdown, forceShutdown, restart, resetContentAndSettings, rename, remove |
| `DisplayStreaming` | displays, `frames(display:) -> AsyncStream<Frame>` (IOSurface/CVPixelBuffer backed), `resize(to:)` |
| `TouchInput` / `PointerInput` / `KeyInput` | multitouch, mouse and wheel, hardware key events with modifiers |
| `HardwareButtons` | `supported: Set<HardwareButton>` (home, back, appSwitch, power/lock, volumeUp/Down, assistant/siri, side, action, dpad*, playPause), `press(_:duration:)` |
| `Orientation` | set(orientation), lock, fold posture |
| `AppearanceControl` | light / dark / auto |
| `AccessibilityControl` | `supported: Set<A11ySetting>`; reduceMotion, reduceTransparency, increaseContrast, showBorders, textSize, colorFilter, screenReader |
| `BatterySimulation` | level, charging state |
| `LocationSimulation` | set(coordinate), play(route: GPX), stop |
| `BiometricSimulation` | kinds (faceID, touchID, opticID, fingerprint), enrolled, match(success:) |
| `AudioRouting` / `VolumeControl` | input/output device, volume step |
| `ClipboardSync` | get, set, observe |
| `ScreenCapture` | native screenshot (fallback: the core grabs from the frame stream) |
| `AppManagement` | list(filter), install(urls), uninstall, launch, terminate, clearData, dataContainer download/replace |
| `ReportsProvider` | categories (crash, diagnostic, log, spin), list, fetch |
| `DiagnosticsCollection` | collect (sysdiagnose / bugreport) with progress |
| `ShellAccess` | command line to open in Terminal |
| `DeviceInfo` | sectioned key/value properties for the Info inspector |
| `SoftwareKeyboard`, `AnimationSpeed`, `MemoryPressure`, `StandBy`, `FallSimulation` | simple toggles or actions |
| Android extras (also usable by future platforms) | `SnapshotManagement`, `SensorSimulation`, `TelephonySimulation`, `NetworkConditioning`, `LogStreaming` |
| iOS extras (future plugin) | `ProfilesManagement`, `PushNotificationSimulation`, `StatusBarOverride`, `PrivacyPermissions` |

**UI contributions** (copying `MenuItemProvider`, `InspectorSectionProvider` and `ActionBarControlProvider`) are *declarative descriptors*, so a plugin never ships SwiftUI views into the core:

```swift
public struct UIContributions { var menuSections: [MenuSectionDescriptor]
                                var inspectorSections: [InspectorSectionDescriptor]   // rows: toggle/picker/slider/stepper/text/action/list
                                var actionBarControls: [ActionBarControlDescriptor]
                                var banners: [BannerDescriptor] }
```

The core renders descriptors generically, including multi-selection "Mixed" values, and routes actions back to the plugin. That's how iOS-only features (Profiles) or Android-only features (SMS, sensors) appear without touching DeviceManagerUI.

**Process model.** v1 registers plugins statically, one Swift package per platform. Every capability method is `async`, and every payload is `Sendable` + `Codable`, so a later phase can move a plugin out of process (an XPC service per platform) for crash isolation. That would only add a transport, not change the API.

**Concurrency.** Swift 6 strict concurrency throughout. Each device session is an actor. `DeviceStore` is `@MainActor @Observable` and merges plugin `AsyncStream`s. All long-running work goes through an `OperationCenter`, which provides progress, cancellation and error banners.

### 4.3 Android plugin internals (PlatformAndroid)

| Module | Responsibility |
|---|---|
| **AndroidSDK** | Find the SDK (`ANDROID_HOME`, `ANDROID_SDK_ROOT`, `~/Library/Android/sdk`, `/opt/homebrew/share/android-commandlinetools`, user-picked folder). Parse `~/.android/avd/*.ini` and `config.ini`. Wrap `avdmanager` (create/delete/list device profiles) and `sdkmanager` (list/install system images and components, with progress parsing and license acceptance). Wrap emulator launch. |
| **ADBClient** | Pure-Swift implementation of the **adb host protocol** over `localhost:5037` (start the server if it's missing): `host:track-devices-l` (live inventory), `host:transport`, shell v2 (exit codes, separate stdout/stderr), sync (push/pull/stat/list), forward/reverse, `host:pair` / `host:connect`, `install-multiple` (session-based). Streams use AsyncSequence. This avoids spawning a process per command. |
| **EmulatorControl** | grpc-swift 2 + swift-protobuf client generated from the SDK's `emulator_controller.proto`, `snapshot_service.proto` and `ui_controller_service.proto` (pinned copies, plus feature detection at runtime). Discovers running emulators from their discovery `.ini` files (grpc port + token). Launches headless with `-qt-hide-window -grpc-use-token` so **we** render the screen. |
| **Mirroring** | Physical devices: push the bundled `scrcpy-server` to `/data/local/tmp`, run it through `app_process`, tunnel with adb forward. Video goes H.264/H.265 → `VTDecompressionSession` → `CVPixelBuffer`; the control socket carries touch, keys, clipboard and rotation; audio goes Opus/AAC → `AVAudioEngine`. |
| **AndroidPlatformPlugin** | Maps capabilities to the modules above (table in §5), merges AVD and adb device identity (`emulator-5554` ↔ AVD name), and provides Android contributions (Back/Recents action-bar buttons, logcat, snapshots, telephony). |

### 4.4 Display and input pipeline (DeviceManagerDisplay / DeviceManagerInput)
- **Emulator frames:** gRPC `streamScreenshot` (RGBA8888, emitted only when the screen changes). Phase 8 switches to `transport: MMAP` shared memory to remove copy overhead. Frames are uploaded to an `MTLTexture` and drawn in a `CAMetalLayer` view.
- **Bezels:** a parametric renderer (corner radius, cutout or punch-hole from the display cutout info, button positions), with optional SDK emulator skins (`skin.path`) when they exist. We **don't reuse Apple's bezel assets**.
- **Zoom:** fit, actual pixels, **physical size** (using the device's DPI from `wm density` / `ro.sf.lcd_density` and the Mac display's PPI), zoom in/out, Command-Option-drag pan.
- **Pointer → touch:** a click becomes a single touch. Option-drag does pinch, Shift-Option does two-finger pan (same muscle memory as Simulator). The trackpad wheel scrolls. Coordinates are normalized to device pixels taking rotation into account.
- **Keyboard:** normal focus-based key forwarding, plus **Capture Keyboard** (a `CGEventTap` that forwards ⌘-shortcuts too; needs Accessibility permission) and optional `EnableSecureEventInput` for "secure keyboard entry". A Mac-keycode → Android-keycode table lives in DeviceManagerInput; the platform plugin translates further.
- **Recording and screenshots** are host-side, taken from the frame stream (AVAssetWriter HEVC/H.264, with audio when the platform supplies it). This works the same for every platform, and native capture is used only as a fallback.

### 4.5 Persistence and settings
- `UserDefaults` (via `@AppStorage`) for app Settings: stop devices on quit, keyboard prefs, capture location, copy after capture, default zoom.
- `HubStore` actor writing JSON to `~/Library/Application Support/Device Manager/` for tags, aliases of physical devices, known Wi-Fi devices, per-device window and zoom state, GPX library, and sidebar sort/filter.

---

## 5. Feature parity map: Device Hub → Android

Columns: what Device Hub offers, then how we do it on an **Emulator (E)** and on a **Physical device (P)**. "—" means not possible; the menu item shows its disabled "Select a device that supports…" state.

| Device Hub feature | Android emulator (E) | Android physical (P) |
|---|---|---|
| Device list and live updates | AVD scan + discovery files + `track-devices-l` | `track-devices-l` (USB + Wi-Fi, mDNS) |
| Start | `emulator -avd … -qt-hide-window -grpc-use-token` (cold/quick boot) | — (shown as already on) |
| Shut Down / Force Shut Down | gRPC `setVmState(SHUTDOWN)` / kill the process | `reboot -p` where allowed |
| Restart | gRPC `setVmState(RESET)` | `adb reboot` |
| Reset Content and Settings | stop, then boot with `-wipe-data` | — (factory reset deliberately not offered) |
| Rename | edit `avd.ini.displayname` | local alias + optional `settings put global device_name` |
| Remove | `avdmanager delete avd` | forget (disconnect + remove from HubStore) |
| New Simulator (OS selector, trains/builds, download) | **New Virtual Device**: hardware profile × system image (API level = "train", image variant = "build"), `sdkmanager` download with progress | — |
| Pair Nearby Device (challenge code) | — | **Wireless debugging**: mDNS `_adb-tls-pairing._tcp` browse (Network.framework) + 6-digit code or QR (`WIFI:T:ADB;S:…;P:…;;`), `host:pair`, then auto-connect via `_adb-tls-connect._tcp` |
| Enable Developer Mode / Trust dialog / Pairing required | — | guided onboarding for USB debugging; `unauthorized` state → "Allow USB debugging on the device" overlay |
| Recovery / DFU / kernel-panic overlays | — | adb `recovery` / `sideload`, fastboot `bootloader` detection |
| Passcode-locked overlay | keyguard detection (`dumpsys window`) | same |
| Live screen | gRPC frame stream | scrcpy video |
| Touch, keyboard, trackpad/mouse | gRPC `streamInputEvent` (touch/mouse/key/wheel) | scrcpy control socket |
| Capture Keyboard / Simulate HW keyboard | event tap → key events; `hw.keyboard=yes` | event tap → scrcpy keys (UHID keyboard mode) |
| Toggle software keyboard | `settings put secure show_ime_with_hard_keyboard` | same |
| Home / Lock / Siri / App Switcher | `KEYCODE_HOME` / `POWER` / `ASSIST` / `APP_SWITCH` | same over scrcpy |
| Action Button / Side Button | → **Back** (`KEYCODE_BACK`) / Power (Android action bar) | same |
| Volume ± | `KEYCODE_VOLUME_UP/DOWN` | same |
| Shake | accelerometer burst via gRPC `setSensor` | — |
| Rotate / orientations / face up & down | `setPhysicalModel(rotation)` + sensors | `settings put system user_rotation` with auto-rotate off |
| Fold posture (foldables, Android extra) | gRPC `setPosture` | — |
| Resize mode | resizable AVD profile / `wm size` + `wm density` | `wm size` / scrcpy virtual display |
| Appearance Light/Dark/Auto/Toggle | `cmd uimode night yes/no/auto` | same |
| Reduce Motion | animator, transition and window scales = 0 | same |
| Slow Animations | scales = 10 | same |
| Reduce Transparency | `settings put global disable_window_blurs 1` | same (API 31+) |
| Increase Contrast | `secure high_text_contrast_enabled 1` | same |
| Show Borders | `debug.layout true` + SystemProperties poke | same |
| Text size ± (12 steps) | `system font_scale` (0.85–2.0) + optional display size `wm density` | same |
| Color filters (grayscale/protan/deutan/tritan) | `secure accessibility_display_daltonizer(_enabled)` (0 / 13 / 11 / 12) | same |
| VoiceOver | TalkBack on/off via `enabled_accessibility_services` (if installed) | same |
| Battery 100/75/50/25 (+ charging) | gRPC `setBattery` | `dumpsys battery set level` / `reset` |
| Face ID / Touch ID: enrolled, match, non-match | **Fingerprint**: enroll helper (set a PIN + scripted enrollment taps), `sendFingerprint(id)` matching vs unknown id | — |
| Location presets / custom / GPX | gRPC `setGps`; our own GPX/KML route player (speed, loop) | bundled helper **mock-location APK** + `appops set … mock_location allow` |
| Sound input/output routing | gRPC `injectAudio` (Mac mic → emulator) / `streamAudio` → chosen CoreAudio output | scrcpy audio forwarding (Android 11+) → chosen output |
| Simulate Memory Warning | `am send-trim-memory <foreground pkg> RUNNING_CRITICAL` | same |
| Show StandBy | start dreaming (`cmd dreams` / screensaver) where supported | same |
| Simulate Fall | — (watch-only; reserved for a future Wear OS sensor script) | — |
| Screenshot (with/without bezel, copy to clipboard) | from frame stream; fallback gRPC `getScreenshot` | from frame stream; fallback `screencap -p` |
| Record Screen | host-side AVAssetWriter + audio | host-side (avoids `screenrecord`'s 3-minute limit) |
| Get/Send clipboard, shared clipboard | gRPC `get/setClipboard`, `streamClipboard` | scrcpy clipboard sync |
| Info: essential / hardware / displays / connection / configuration | `getprop`, `dumpsys display`, `wm size`, AVD `config.ini`, gRPC `getStatus` | `getprop`, `dumpsys`, transport info (USB/Wi-Fi, IP) |
| Tags | HubStore | HubStore |
| Capabilities list | derived from the session's capability set | same |
| Apps: All / Default / Developer / Hidden / Removable / Internal / App Clips | `cmd package list packages -f -U` + flags (system, debuggable, disabled, user-installed); App Clips → Instant Apps | same |
| Install (drag & drop) / uninstall / launch | `install-multiple` (APK/APKS), AAB via bundled `bundletool`; `pm uninstall`; `monkey -p` / resolved launcher activity | same |
| App data container download/replace/show | `run-as` tar for debuggable apps; `adb root` on non-Play images | `run-as` for debuggable apps |
| Reports: crash / diagnostic / log / spin | `dumpsys dropbox` (`data_app_crash`, `system_server_crash`), tombstones, `/data/anr` (= spin), saved logcat | same (tombstones need root or bugreport) |
| Collect sysdiagnose (+ privacy warning) | **`adb bugreport`** zip with progress | same |
| Open Secure Shell | Terminal.app running `adb -s <serial> shell` | same |
| Pair/Unpair Apple Watch (companion) | **Wear OS** pairing (Phase 9) | Phase 9 |
| CarPlay Simulator | **Android Auto Desktop Head Unit** launcher (Phase 9) | DHU over adb forward |
| TV-remote D-pad action bar | `KEYCODE_DPAD_*`, `MEDIA_PLAY_PAUSE` for TV AVDs | same |
| Profiles inspector | — (iOS-only; lives in the future iOS plugin) | — |
| Menu bar extra, login item, `devices://` URLs, notifications, Quit and Keep Running | platform-independent core features | — |

**Android extras beyond Device Hub** (exposed as plugin contributions): live **logcat** viewer with filters, **snapshots** (list/save/load/delete), **sensors** panel, **SMS/phone** simulation, **network speed/latency** throttling, runtime permission grant/revoke, force stop, clear data, deep-link launcher (`am start -d`), demo-mode status bar.

---

## 6. Roadmap

Estimates assume 1–2 engineers. Each milestone ends with a demo against `Pixel_7_API_35` (and later a real phone).

### M0 — Foundations (≈2 wks)
- Xcode project `DeviceManager.xcodeproj` (app + MenuBarExtra helper target) and local SPM packages: `DeviceManagerCore`, `DeviceManagerUI`, `DeviceManagerDisplay`, `DeviceManagerInput`, `PlatformFake`, `PlatformAndroid`.
- Core types (§4.2), `PluginRegistry`, `DeviceStore`, `OperationCenter`, `HubStore`.
- **PlatformFake**: in-memory devices with scripted state changes and synthetic frames. It powers SwiftUI previews, UI tests, and the **platform conformance test suite** that every plugin must pass.
- CI: `xcodebuild test`, SwiftLint/format, protobuf codegen step.
- **Exit:** the app launches and shows fake devices in a grouped sidebar, with search, sort and filter.

### M1 — Android inventory and lifecycle (≈3 wks)
- AndroidSDK discovery and onboarding sheet (finds the Homebrew SDK on this Mac; offers to install missing components).
- ADBClient: server bootstrap, `track-devices-l`, shell v2, getprop.
- Emulator launch/stop/force/restart; AVD ↔ serial matching; state machine with banners (booting, stopping, offline, error).
- Sidebar parity: groups (Physical / Virtual), tags, sort, filter, search, empty states. Info inspector (essential, hardware, connection, configuration).
- **Exit:** start and stop `Pixel_7_API_35` from the app, with its state shown live.

### M2 — Live display and interaction (≈4 wks)
- EmulatorControl gRPC client and frame stream → Metal canvas; parametric bezels; zoom (fit, actual, physical, ±); hide bezels; pan.
- Touch, multitouch, mouse, wheel and key input; Capture Keyboard (event tap + permission flow).
- Action bar and Controls menu: Home, Back, App Switcher, Lock/Power, Assistant, Volume ±, Rotate L/R, Screenshot.
- Windows: tabs, new window, compact window, Stay On Top, full screen; per-device window restoration.
- **Exit:** use the emulator from our window at ~60 fps with input latency under 50 ms; the emulator's own window never appears.

### M3 — Simulation controls (Settings inspector + Device menu) (≈3 wks)
- Appearance; the full accessibility set; text size; color filters; TalkBack.
- Battery; location (14 presets, custom-coordinates sheet, GPX import + route player); fingerprint enrolment and match/non-match; slow animations; memory warning; orientations and fold posture; shake; software keyboard toggle; StandBy.
- Sound: volume, host mic → emulator, emulator audio → chosen output device.
- Clipboard get/send plus shared-clipboard mode.
- **Multi-selection**: apply settings to N devices, with Mixed-value display.
- **Exit:** every Device-menu item in the §5 map works on the emulator, checked by integration tests (§7).

### M4 — Device creation and OS management (≈3 wks)
- **New Virtual Device** sheet: hardware profiles (phone/tablet/foldable/TV/Wear/Auto/desktop), system-image browser (API levels as "trains", variants as "builds", search, arm64 filter, download with progress and license prompt), advanced options (RAM, storage, GPU mode, quick boot).
- Rename, delete, duplicate, Reset Content and Settings (wipe).
- Snapshots inspector (Android extra): list, save, load, delete, with thumbnails.
- **Exit:** create a new AVD from nothing (including image download) and boot it, all in-app.

### M5 — Physical Android devices (≈4 wks)
- USB devices end to end: state overlays (unauthorized/trust, offline, recovery, bootloader, sideload, locked); developer-options onboarding.
- Mirroring module: bundled scrcpy-server, H.264/H.265 → VideoToolbox, control socket (touch, keys, clipboard, rotation), audio.
- **Pair Nearby Device**: mDNS discovery, pairing code + QR, auto-reconnect of known devices, Local Network permission.
- Physical-device versions of the M3 controls where possible; mock-location helper APK.
- **Exit:** pair a phone over Wi-Fi, mirror and control it, and change dark mode and battery from the inspector.

### M6 — Apps and Reports inspectors (≈3 wks)
- Apps inspector: filters, search, icons (extracted from the APK with `aapt2` or a cached pull), install by drag-and-drop (APK/APKS/AAB via bundletool), uninstall, launch, force stop, clear data, permissions, data container download/replace/show in Finder.
- Reports inspector: crash, diagnostic, log and spin (ANR); open, or show in Finder.
- Collect bugreport ("sysdiagnose") with a privacy warning and progress; Open Secure Shell (Terminal).
- **Exit:** install a sample app by dropping it in, crash it, and find its crash report in the inspector.

### M7 — Capture, app shell and integrations (≈2 wks)
- Screenshot with/without bezel, copy to clipboard, "saved" banner with context menu; screen recording with audio.
- Settings window (General, Keyboard, Screen Capture); Quit / Quit and Keep Devices Running; sleep and screen-lock suspend/resume.
- MenuBarExtra (device list + quick actions) with an `SMAppService` login item; `devicemanager://` URL scheme (`devicemanager://device/<id>/start`, `…/screenshot`, `…/location?lat=&lon=`); user notifications; Dock menu.
- **Exit:** a parity checklist against Device Hub's menus is all green, apart from the deliberate "—" rows.

### M8 — Hardening and release (≈3 wks)
- Performance: MMAP frame transport, no frame copies, rendering paused for occluded windows, battery-friendly idle.
- Accessibility of our own UI (VoiceOver labels on canvas controls, keyboard navigation), localization scaffolding.
- Entitlements and permissions UX (Accessibility, Input Monitoring, Local Network, Microphone); hardened runtime; notarization; Sparkle updates; crash reporting; third-party licence attributions (scrcpy, grpc-swift, swift-protobuf, bundletool).
- **Exit:** signed 1.0 build installs cleanly on a fresh Mac with only the Android SDK present.

### M9 — Android form factors and extras (≈4 wks, can split)
- Logcat viewer, sensors panel, SMS/phone, network conditioning, deep-link launcher, demo-mode status bar.
- Wear OS emulator pairing (matches Pair Apple Watch); Android TV D-pad action bar; Android Auto DHU launcher (matches CarPlay Simulator); XR emulator options.

### M10 — Apple Simulator platform plugin (the abstraction payoff) (≈4–6 wks)
- `PlatformAppleSimulator` package built only on DeviceManagerCore. Lifecycle, creation and runtimes come from `xcrun simctl` (`list -j --json`, `create/clone/rename/delete/erase`, `runtime`); controls from `simctl ui appearance|content_size|increase_contrast`, `location set|run`, `io screenshot|recordVideo`, `pbcopy/pbpaste`, `privacy`, `push`, `status_bar`, `install/uninstall/launch/listapps`, `get_app_container`, `keychain`, `spawn log stream`.
- **Spike first:** live framebuffer and input injection have no public API. Options are (a) the private CoreSimulator/SimulatorKit IOSurface + HID path (as Meta's MIT-licensed `idb` does), or (b) hand off to Simulator.app / Device Hub. Pick one based on the spike; isolate it behind `DisplayStreaming` / `TouchInput` so the rest of the plugin is public-API-only.
- **Acceptance criterion for the whole architecture:** adding this plugin requires **no changes** to DeviceManagerCore, DeviceManagerUI or DeviceManagerDisplay beyond one registration line, and it passes the conformance suite.

### M11 (optional) — Out-of-process plugins and automation
- Move each platform into an XPC service (crash isolation, independent updates).
- `dmctl` CLI and App Intents / Shortcuts over the same capability layer, for scripting and CI.

---

## 7. Verification strategy
- **Unit tests** (Swift Testing): ADB protocol framing (golden byte fixtures), AVD ini parsing, `sdkmanager` output parsing, keycode maps, coordinate transforms (rotation × zoom × bezel), GPX parsing and route timing, descriptor rendering, multi-selection Mixed values.
- **Conformance suite** in `DeviceManagerCoreTesting`: one generic test set run against every plugin (PlatformFake in CI; Android when an emulator is available). Each declared capability must round-trip (set → read back), lifecycle transitions must be legal, events must be ordered.
- **Android integration tests** (run locally or on a macOS CI runner with the SDK) against a headless `Pixel_7_API_35`: boot → first frame within N s; tap at a known point and confirm the frame changed; set battery 25 → `dumpsys battery` shows 25; dark mode → `cmd uimode night` = yes; location → `dumpsys location` last fix; font scale → `settings get system font_scale`; clipboard round-trip; install, launch and uninstall a fixture APK; bugreport produces a zip.
- **UI tests** (XCUITest) on PlatformFake: sidebar filtering, inspector disabled states ("Select a device that supports…"), menus enabling and disabling by capability, window/tab flows.
- **Performance benchmarks:** frames per second, end-to-end input latency (tap → changed frame), CPU and GPU use at idle and while streaming; tracked per release with `xctrace`.
- **Manual parity checklist:** the §5 table as a release checklist, run side by side with Device Hub.

---

## 8. Risks and mitigations

| Risk | Mitigation |
|---|---|
| Emulator gRPC/proto drift between emulator versions | Pin protos per tested emulator version, detect features at runtime, fall back to `adb emu` console commands |
| Physical-device clipboard, input and audio restrictions (Android 10+ clipboard, 11+ audio) | Use scrcpy-server, which works around them as the shell user; disable the feature per device with a clear reason |
| Mock location on physical devices needs an app | Ship a tiny signed helper APK, installed on demand with consent |
| Fingerprint enrolment isn't directly scriptable | Scripted enrolment flow on the emulator (set a PIN, drive enrolment with `sendFingerprint`); show "not enrolled" guidance otherwise |
| Keyboard capture needs Accessibility / Input Monitoring | First-use permission sheet; graceful fallback to focus-only key forwarding |
| Apple Simulator live view and input need private APIs | Contained to two capabilities in one plugin, de-risked by an M10 spike |
| Trademark and assets | Our own name, icon and bezels; no Apple or Google artwork; "for Android" wording follows Google's brand guidelines |
| Running headless emulators uses a lot of resources | Pause streaming for hidden windows; "Quit and Keep Running" vs "Stop on Quit" setting; idle gRPC timeout |

---

## 9. Proposed repository layout

```
Device Manager/
├─ DeviceManager.xcodeproj
├─ App/                         DeviceManagerApp.swift, AppDelegate.swift, SettingsScene/, MenuBarExtra/, URLRouter.swift
├─ Packages/
│  ├─ DeviceManagerCore/               Model/ (DeviceSnapshot, DeviceState…), Capabilities/, Plugin/ (PlatformPlugin, PluginRegistry),
│  │                            Store/ (DeviceStore, HubStore), Operations/, Testing/ (conformance suite)
│  ├─ DeviceManagerUI/                 Sidebar/, Canvas/, ActionBar/, Inspectors/{Info,Settings,Apps,Reports}/, Menus/, Banners/, Descriptors/
│  ├─ DeviceManagerDisplay/            MetalDisplayView, BezelRenderer, ZoomModel, Recorder, ScreenshotService
│  ├─ DeviceManagerInput/              PointerToTouchMapper, KeyboardCapture (CGEventTap), KeyCodeTables
│  ├─ PlatformFake/
│  ├─ PlatformAndroid/
│  │  ├─ AndroidSDK/            SDKLocator, AVDCatalog, SDKManager, AVDManager, EmulatorLauncher
│  │  ├─ ADBClient/             ADBConnection, HostServices, ShellV2, SyncProtocol, Pairing
│  │  ├─ EmulatorControl/       Protos/ (pinned .proto), Generated/, EmulatorDiscovery, EmulatorClient
│  │  ├─ Mirroring/             ScrcpyBridge, VideoDecoder, ControlChannel, AudioPlayer, Resources/scrcpy-server
│  │  └─ AndroidPlatform/       AndroidPlugin, AndroidSession, Capabilities/*.swift, Contributions/
│  └─ PlatformAppleSimulator/   (M10)
└─ Tests/                       unit, integration (Android, opt-in), UI tests
```

---

## 10. Open questions for you
1. Product name and whether it will be open source (this affects scrcpy/bundletool bundling and the licence).
2. Is macOS 26 as the minimum OK, or must it run on older macOS?
3. Should physical-device support (M5) come before or after Apps/Reports (M6)? It's ordered by technical risk right now.
4. For the future iOS plugin, are private CoreSimulator APIs acceptable, or should it stay public-API-only (simctl + hand-off to Simulator.app)?
   *Resolved (2026-12-12):* `PlatformIOS` uses `simctl` for everything it can, and loads CoreSimulator/SimulatorKit
   at runtime only for the screen and input. If they fail to load, simulators still list and manage without a screen.
