# Device Manager

**One Mac app for your Android emulators and iOS simulators.** See each device's live screen, use it with your mouse
and keyboard, and change its settings (location, battery, appearance, accessibility, apps, logs) from one window.
It's modelled on Xcode's Device Hub and adds Android support. Each platform is a plugin, so others can be added.

<p align="center">
  <img src="docs/images/iphone.png" alt="Device Manager showing an iPhone 17 Pro simulator, with the device list on the left and the settings inspector on the right" width="900">
</p>

<p align="center">
  <a href="https://github.com/newmskywalker/device-manager/releases/latest/download/Device-Manager.zip"><b>Download Device Manager for macOS</b></a>
  &nbsp;·&nbsp; macOS 26 or later &nbsp;·&nbsp; Apple silicon and Intel
</p>

## Features

**All your devices in one list**
- Android emulators, Android phones over USB or Wi-Fi, and every iOS and iPadOS simulator in Xcode, side by side.
- Start, shut down, restart, rename, reset or delete them. Create new Android virtual devices and iOS simulators.
- Sort by state (running first), filter, and open several windows or tabs, each with its own device.

**A live screen you can use**
- Click and drag to touch, pinch to zoom, and type with your Mac keyboard. Capture Keyboard sends ⌘ shortcuts to the device.
- Home, Back, Lock, volume, assistant and app switcher buttons, plus Rotate Left/Right with animation.
- Zoom in and out, fit the window, or show the device at its physical size, in a drawn device frame.
- **iPhone Duo:** open and close it. Device Manager shows whichever screen is lit, and the frame changes shape to match.

**Simulate the real world**
- Appearance (Light, Dark, Auto), text size, Increase Contrast, Reduce Motion, TalkBack and color filters.
- Location from 14 cities, custom coordinates, or a GPX route played back over time.
- Battery level and charging, fingerprint, Face ID and Touch ID matches, shake, and memory warnings.

**Capture and inspect**
- Screenshots (⌘S) appear in a floating preview with Copy and Save, optionally inside the device frame. Screen recording.
- Apps: install, launch, stop, clear data and download app data. Crash reports, live logs and Android snapshots.

**Automation**
- `dmctl`, a command-line tool that drives the same plugins (see [below](#command-line-dmctl)), and an
  [agent skill](#for-ai-agents) that teaches coding agents to use it.
- `devicemanager://` links: `devicemanager://device/<id>/start`, `…/screenshot`, `…/location?lat=…&lon=…`.
- A menu bar item with your devices and quick actions.

## Screenshots

<table>
  <tr>
    <td><img src="docs/images/android.png" alt="A Pixel 7 Android emulator with the Android settings inspector"></td>
    <td><img src="docs/images/duo-open.png" alt="An iPhone Duo simulator opened, showing its inner screen in landscape"></td>
  </tr>
  <tr>
    <td align="center">Android emulator with its own settings: TalkBack, color filters, fingerprint</td>
    <td align="center">iPhone Duo, open</td>
  </tr>
</table>

<p align="center">
  <img src="docs/images/duo-fold.gif" alt="The iPhone Duo closing onto its outer screen and opening again, with the device frame changing shape" width="352"><br>
  Closing and opening the iPhone Duo
</p>

## Install

1. [Download Device-Manager.zip](https://github.com/newmskywalker/device-manager/releases/latest/download/Device-Manager.zip),
   unzip it, and move **Device Manager** to Applications.
2. **First launch:** the build isn't notarized by Apple, so macOS blocks it the first time. Open it once, then go to
   **System Settings › Privacy & Security** and click **Open Anyway**. Or run:
   ```bash
   xattr -dr com.apple.quarantine "/Applications/Device Manager.app"
   ```

**What you need:**
- macOS 26 or later.
- **iOS simulators:** Xcode with an iOS simulator runtime. Without a runtime, the sidebar offers to download one.
- **Android:** the Android SDK with platform-tools and the emulator. Device Manager finds it through `ANDROID_HOME`,
  `~/Library/Android/sdk` or Homebrew's `android-commandlinetools`, or you can choose it in Settings › Platforms.
  Creating Android virtual devices also needs Java 17 or later.

iOS simulators can be turned off in Settings › Platforms if you only use Android.

## Command line: `dmctl`

`dmctl` is in the [latest release](https://github.com/newmskywalker/device-manager/releases/latest) as `dmctl.zip`.
From a clone, `Scripts/install-dmctl.sh` builds it and puts it on your PATH (in `~/.local/bin`, or pass another
prefix), or run it with `swift run dmctl`.

```bash
dmctl list                                   # every device, with its ID and state
dmctl start android/avd:Pixel_7_API_35 --wait   # start a device; --wait returns once it has booted
dmctl install <id> MyApp.app                 # .app or .ipa on iOS, .apk on Android
dmctl launch <id> com.example.app            # also stop and uninstall
dmctl openurl <id> myapp://settings          # a web page or a deep link
dmctl ui <id>                                # Android: what's on screen, with tap coordinates
dmctl screenshot <id> shot.png               # save the screen
dmctl tap <id> 0.5 0.875                     # tap, swipe and type (fractions of the screen, 0–1)
dmctl text <id> "hello"
dmctl rotate <id> landscapeLeft              # portrait, landscapeLeft, landscapeRight, portraitUpsideDown
dmctl appearance <id> dark                   # light, dark or automatic
dmctl location <id> 37.33 -122.03
dmctl fold <id> open                         # iPhone Duo: open, close or an angle
dmctl press <id> menu                        # Android's Menu key, e.g. React Native's developer menu
```

Other commands include `shutdown`, `restart`, `press`, `swipe`, `scroll`, `watch`, `battery`, `shake`, `apps`,
`info`, `reports` and `logs`.

### For AI agents

[`skills/device-manager`](skills/device-manager/SKILL.md) is an [Agent Skill](https://docs.claude.com/en/docs/agents-and-tools/agent-skills/overview)
that teaches coding agents such as Claude Code to drive your devices with `dmctl`. It covers:
- finding the right device
- checking each step with a screenshot
- turning screenshot pixels into tap coordinates
- waiting for boots
- installing and launching apps with `simctl` or `adb`
- putting back whatever settings the agent changes

To install it for Claude Code, copy the folder into your skills folder:

```bash
cp -R skills/device-manager ~/.claude/skills/              # for you, in every project
cp -R skills/device-manager <your-app>/.claude/skills/     # or for one project, shared with its repo
```

Then ask for things like "check the login screen in dark mode on the iPhone 17" or "tap Sign In on the Pixel and
tell me what happens".

## Build from source

Needs Xcode 26 or later (Swift 6.2).

```bash
git clone https://github.com/newmskywalker/device-manager.git
cd device-manager
Scripts/build-app.sh                       # builds .build/Device Manager.app
open ".build/Device Manager.app"
open ".build/Device Manager.app" --args --demo   # adds in-memory demo devices, no SDK needed
Scripts/package-release.sh 0.2.0           # universal release zips in .build/release-artifacts
```

### Tests

```bash
swift test                                                                       # unit tests
DEVICE_MANAGER_EMULATOR_AVD=<avd> swift test --filter EmulatorIntegration        # against a running emulator
DEVICE_MANAGER_TEST_SIMULATOR=<udid> swift test --filter SimulatorIntegration    # against a booted simulator
DEVICE_MANAGER_SCRCPY_SERIAL=<serial> swift test --filter ScrcpyIntegration     # phone streaming, on any adb device
```

The integration tests change settings on the device they're given, so point them at a throwaway device.
[VERIFICATION.md](VERIFICATION.md) records what was checked against Device Hub, and how.

## How it works

- **Android:** emulators run headless, and Device Manager draws their screen itself. The screen, touch, location,
  battery and snapshots go over the emulator's gRPC API; settings and apps go through `adb`. Phones run
  [scrcpy](https://github.com/Genymobile/scrcpy)'s server, which streams the screen as hardware-encoded H.264
  (decoded on the Mac with VideoToolbox) and takes multi-touch, keys and text over a socket.
- **iOS simulators:** the screen comes straight from the simulator's framebuffer through Xcode's own frameworks,
  loaded at runtime. Input is sent the way Device Hub sends it, as CoreDevice "Indigo" events to the simulator's
  input server. That covers touch, keyboard, buttons, rotating the iPhone Duo and its hinge. Lifecycle, apps and
  settings go through `simctl`.

[docs/how-it-works.md](docs/how-it-works.md) has the details for each platform.

### Project layout

| Target | Role |
| --- | --- |
| `DeviceManagerCore` | Platform-neutral model (`DeviceSnapshot`, `DeviceID`), capability protocols, `PlatformPlugin`, `DeviceStore`, GPX playback |
| `DeviceManagerUI` | SwiftUI: main window (sidebar, canvas, inspectors), menus, sheets, Settings, menu bar item |
| `PlatformAndroid` | adb client, SDK and AVD discovery, emulator gRPC control, AVD creation, Wi-Fi pairing |
| `PlatformIOS` | iOS and iPadOS simulators: `simctl`, plus CoreSimulator and CoreDevice input for the screen and input |
| `PlatformFake` | Demo devices implementing every capability, used by the tests and `--demo` |
| `EmulatorProtos` | Code generated from the emulator's `.proto` files (`Scripts/generate-protos.sh`) |
| `dmctl` | The command-line tool |

### Adding a platform

Implement `PlatformPlugin` (publish `[DeviceSnapshot]`, vend a `DeviceSession`). Make the session conform to the
capability protocols it supports (`DisplayStreaming`, `TouchInput`, `AppearanceControl`, `AppManagement`, …), and
list those capabilities in each snapshot. Menus, the toolbar, the action bar and the inspectors turn themselves on
from that list. `DeviceCreator` and `DevicePairer` describe the forms for "New Device" and "Pair".

## Limitations

- iOS support is for simulators only, not physical iPhones and iPads.
- Typing on iOS uses US key layout; characters with no key (emoji, most accents) are skipped.
- No audio routing. Rotating the iPhone Duo from elsewhere (Simulator, Device Hub) isn't followed.

## License

[MIT](LICENSE). Device Manager bundles the server from [scrcpy](https://github.com/Genymobile/scrcpy) 5.1
(`Resources/scrcpy-server`, unmodified), © Genymobile and Romain Vimont, under the
[Apache License 2.0](Resources/scrcpy-LICENSE).

## Disclaimer

Device Manager is an independent project, not affiliated with or endorsed by Apple or Google. Xcode, Device Hub,
iPhone, iPad and iOS are trademarks of Apple Inc.; Android and Pixel are trademarks of Google LLC.
