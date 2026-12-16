# How it works

Platform details behind Device Manager. For an overview, see the [README](../README.md).

## Android

- Emulators are started headless (`-qt-hide-window -grpc-use-token`) and found through the emulator's discovery files.
  They're launched fully detached (through `/bin/sh` in a new session, so launchd adopts them), because some callers
  kill everything their command started when it ends; agents' shell tools do. `start` returns once the emulator has
  written its discovery file, and a device shows as Running only once Android reports `sys.boot_completed`.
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
- Physical devices stream through [scrcpy](https://github.com/Genymobile/scrcpy)'s server, bundled as
  `Resources/scrcpy-server` (version 5.1; client and server must match exactly, see `ScrcpyProtocol.version`). Device
  Manager pushes it to `/data/local/tmp`, starts it with `app_process`, and opens its video and control sockets as adb
  streams to `localabstract:scrcpy_<id>`, so no port forwarding is set up. Video is H.264 from the phone's hardware
  encoder, decoded with VideoToolbox into IOSurface-backed frames (about 55 fps at 1080×2400 on an emulator). Touch
  (multi-finger), scroll, keys, buttons and text go over the control socket in the video's pixel coordinates; a turn
  starts a new video session at the new size. If the server can't start, Device Manager falls back to polling
  `screencap` and shell `input` commands. `DEVICE_MANAGER_SCRCPY=1` sends emulators through scrcpy too, for testing.
  The wire format is in [ScrcpyProtocol.swift](../Sources/PlatformAndroid/ScrcpyProtocol.swift).

## iOS simulators

- On by default. Settings › Platforms › "Show iOS simulators" turns it off; running simulators keep running and
  reappear when it's turned back on. Device Manager finds Xcode through `DEVELOPER_DIR`, `xcode-select -p`, then
  `/Applications/Xcode*.app`. With no iOS runtime installed, the sidebar offers "Download iOS" (`xcodebuild -downloadPlatform iOS`).
- Lists every available iOS and iPadOS simulator. Start, Shut Down, Restart, Erase All Content, Rename, Delete and New
  Simulator (name, device type, runtime) go through `simctl`. On quit Device Manager only shuts down the simulators it booted.
- The screen comes straight from the simulator's framebuffer (CoreSimulator, loaded at runtime from Xcode, so nothing
  ships with Device Manager). Input goes the way Device Hub sends it: CoreDevice "Indigo" events over XPC to the simulator's
  HID server (`dtuhidd`), covering touch, pinch, scroll (as a drag), the keyboard, Home, App Switcher, Lock, Siri, volume
  and the Duo's hinge (see [IndigoConnection.swift](../Sources/PlatformIOS/IndigoConnection.swift) for the protocol).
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
- A simulator Device Manager boots stays Starting until `simctl bootstatus` says iOS has finished booting; simctl
  itself reports Booted while the Apple logo is still up.
- Crash reports come from `~/Library/Logs/DiagnosticReports` (matched by simulator UDID); logs stream from `log stream`.
- iPhone Duo: Open or Close (action bar), or Controls › Open Device / Close Device (⌥⌘] / ⌥⌘[), move the hinge
  to 180° or 0°; `dmctl fold <device> open|close|<degrees>` sets any angle. Device Manager shows whichever screen is lit
  and switches when the hinge moves (the outer screen when closed, the inner one, upright in landscape, when open);
  touches go to the screen shown. The frame follows the lit screen's outline from the simulator's own data: closed,
  it is square with a spine on the hinge side and rounded on the other; open, it is evenly rounded. Opening and closing
  morphs the frame from one shape to the other.
  The hinge moved from Device Hub or Simulator is followed the same way.
- Not available: snapshots (simulators have none).

## Android SDK and Java

The SDK is found via `ANDROID_HOME`/`ANDROID_SDK_ROOT`, `~/Library/Android/sdk`, or Homebrew's
`android-commandlinetools`; it can also be chosen in Settings › Platforms. Creating AVDs needs a JDK 17+ for avdmanager;
Device Manager looks in `JAVA_HOME`, Android Studio's bundled runtime, `/Library/Java/JavaVirtualMachines` and Homebrew `openjdk`.
