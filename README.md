# Device Manager

A macOS device hub for Android and iOS simulators, modelled on the features of Xcode's Device Hub. It shows the live
screen of emulators, simulators and devices, takes mouse/keyboard input, and exposes simulation controls, apps,
reports, logs and snapshots. Platforms are plugins, so other platforms can be added without touching the UI.

Requires macOS 26 (Liquid Glass UI) and Xcode 26+ / Swift 6.2+. Android needs the Android SDK (platform-tools +
emulator); iOS simulators need Xcode with an iOS simulator runtime.

## Build and run

```bash
Scripts/build-app.sh            # release build → .build/Device Manager.app
open ".build/Device Manager.app"
open ".build/Device Manager.app" --args --demo   # also show the in-memory demo devices
swift test                      # unit tests: core, GPX, plugin conformance, Android and iOS parsing
DEVICE_MANAGER_EMULATOR_AVD=Pixel_7_API_35 swift test --filter EmulatorIntegration   # against a real emulator
DEVICE_MANAGER_TEST_SIMULATOR=<udid> swift test --filter SimulatorIntegration       # against a booted simulator
swift run dmctl list        # command-line access to the same plugins
```

The SDK is found via `ANDROID_HOME`/`ANDROID_SDK_ROOT`, `~/Library/Android/sdk`, or Homebrew's
`android-commandlinetools`; it can also be chosen in Settings › Platforms. Creating AVDs needs a JDK 17+ for avdmanager;
Device Manager looks in `JAVA_HOME`, Android Studio's bundled runtime, `/Library/Java/JavaVirtualMachines` and Homebrew `openjdk`.

See [VERIFICATION.md](VERIFICATION.md) for the Device Hub parity table and the test results.

## Layout

| Target | Role |
| --- | --- |
| `DeviceManagerCore` | Platform-neutral model (`DeviceSnapshot`, `DeviceID`), capability protocols, `PlatformPlugin`, `DeviceStore`, GPX/route playback, subprocess helpers |
| `DeviceManagerUI` | SwiftUI: main window (sidebar, canvas, inspectors), menus, sheets, Settings, menu bar extra, compact device window |
| `PlatformAndroid` | adb host-protocol client, SDK/AVD discovery, emulator gRPC control, `AndroidSession` (all capabilities), AVD creation, wireless pairing |
| `PlatformIOS` | iOS/iPadOS simulators: `simctl` for discovery, lifecycle, apps, settings and logs; CoreSimulator/SimulatorKit (loaded at runtime) for the screen and input |
| `PlatformFake` | Demo devices implementing every capability, used by tests and `--demo` |
| `EmulatorProtos` | Code generated from the emulator's `.proto` files (`Scripts/generate-protos.sh`) |
| `dmctl` | CLI over the same plugins, Android and iOS (`list`, `start`, `press`, `tap`, `swipe`, `text`, `screenshot`, `watch`, `rotate`, `fold`, `battery`, `location`, `apps`, `logs`…) |

## Adding a platform

Implement `PlatformPlugin` (publish `[DeviceSnapshot]`, vend a `DeviceSession`), make the session conform to the
capability protocols it supports (`DisplayStreaming`, `TouchInput`, `AppearanceControl`, `AppManagement`, …), and list
those capabilities in each snapshot. Menus, toolbar, action bar and inspectors enable themselves from the capability
set. `DeviceCreator` and `DevicePairer` describe forms the UI renders for "New Device" and "Pair" flows.

## Android notes

- Emulators are started headless (`-qt-hide-window -grpc-use-token`) and found through the emulator's discovery files.
  The screen streams over gRPC; touch, GPS, battery, fingerprint, rotation, clipboard, shake and snapshots go over gRPC.
- Settings (appearance, font scale, contrast, color filters, layout bounds, animation scale) use `adb shell`.
- Emulator keyboard events need `hw.keyboard=yes`. Without it Device Manager falls back to `adb input`; the Device menu offers
  "Enable Hardware Keyboard" (takes effect on next start). AVDs created by Device Manager have it on.
- Screenshots: the camera button (Controls › Screenshot, ⌘S) takes the shot right away. The screen flashes and the image
  flies into a floating preview with Copy and Save… (drag the thumbnail out, or ✕ to discard). Save panels for
  screenshots and recordings start on the Desktop, or the folder set in Settings › Capture. `devicemanager://…/screenshot`
  saves to that folder without asking. Recordings go to a temporary file until you choose where to save them.
- Each hub window has its own selection; menus act on the focused window. File › New Tab and New Window open more.
- Simulate Memory Warning sends `RUNNING_CRITICAL` to the foreground app. Android delivers it once per process.
- Physical devices are mirrored by polling `screencap` (a few fps). A scrcpy-based stream is the planned upgrade.

## iOS simulator notes

- On by default. Settings › Platforms › "Show iOS simulators" turns it off; running simulators keep running and
  reappear when it's turned back on. Device Manager finds Xcode through `DEVELOPER_DIR`, `xcode-select -p`, then
  `/Applications/Xcode*.app`. With no iOS runtime installed, the sidebar offers "Download iOS" (`xcodebuild -downloadPlatform iOS`).
- Lists every available iOS and iPadOS simulator. Start, Shut Down, Restart, Erase All Content, Rename, Delete and New
  Simulator (name, device type, runtime) go through `simctl`. On quit Device Manager only shuts down the simulators it booted.
- The screen comes straight from the simulator's framebuffer (CoreSimulator, loaded at runtime from Xcode, so nothing
  ships with Device Manager). Input goes the way Device Hub sends it: CoreDevice "Indigo" events over XPC to the simulator's
  HID server (`dtuhidd`), covering touch, pinch, scroll (as a drag), the keyboard, Home, App Switcher, Lock, Siri, volume
  and the Duo's hinge (see [IndigoConnection.swift](Sources/PlatformIOS/IndigoConnection.swift) for the protocol).
  Older runtimes without that server fall back to SimulatorKit's HID client (no volume buttons there). Typing sends
  US-layout key presses; characters with no key (emoji, most accents) are skipped.
- Rotate Left/Right turn iPhones and iPads with `devicectl device orientation set`. The framebuffer stays in portrait
  while iOS draws turned content into it, so Device Manager turns frames and touches to match, and rereads the orientation
  every 2 seconds to follow turns made elsewhere (Simulator, Device Hub). The iPhone Duo ignores `devicectl`, so it
  turns the way the simulator's orientation picker does it: an Indigo vendor event carrying the orientation, open or
  closed. iOS can't be asked for the Duo's orientation, so Device Manager keeps the one it set, and turns made elsewhere aren't
  followed on the Duo.
- Appearance: Light and Dark use `simctl ui`; Auto writes iOS's own setting (`UserInterfaceStyleMode` 100, as
  Settings › Appearance › Automatic does), which iOS applies at once. Text size and Increase Contrast use `simctl ui`;
  Reduce Motion writes the accessibility default.
  Battery uses a status-bar override. Location, clipboard, app management (install `.app`/`.ipa`, launch,
  terminate, clear data, download container), Face ID / Touch ID match and non-match, shake and memory warnings work.
- Crash reports come from `~/Library/Logs/DiagnosticReports` (matched by simulator UDID); logs stream from `log stream`.
- iPhone Duo: Open or Close (action bar), or Controls › Open Device / Close Device (⌥⌘] / ⌥⌘[), move the hinge
  to 180° or 0°; `dmctl fold <device> open|close|<degrees>` sets any angle. Device Manager shows whichever screen is lit
  and switches when the hinge moves (the outer screen when closed, the inner one, upright in landscape, when open);
  touches go to the screen shown. The frame follows the lit screen's outline from the simulator's own data: closed,
  it is square with a spine on the hinge side and rounded on the other; open, it is evenly rounded. Opening and closing
  morphs the frame from one shape to the other.
  The hinge moved from Device Hub or Simulator is followed the same way.
- Not available: snapshots (simulators have none).
