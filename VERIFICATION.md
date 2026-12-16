# Device Manager verification (2026-12-12)

Device Manager was checked against Device Hub 27.2 on this Mac. Device Hub's menus were read item by item. Each Device Manager
command was then run from the menu bar while watching a Pixel 7 (API 35) emulator through `adb`, plus an emulator made
just for testing (created, renamed, snapshotted, shut down, reset and removed through Device Manager).

## Automated tests

| Suite | Command | Result |
| --- | --- | --- |
| Unit (core, GPX, plugin conformance, Android parsing) | `swift test` | 26 passed |
| Emulator integration | `DEVICE_MANAGER_EMULATOR_AVD=<avd> swift test --filter EmulatorIntegration` | 11 passed on both AVDs |
| Unit, after iOS support | `swift test` | 48 passed (core 11, Android 27, iOS 10), including the platform on/off toggle |
| Simulator integration | `DEVICE_MANAGER_TEST_SIMULATOR=<udid> swift test --filter SimulatorIntegration` | 1 passed (capabilities, frames, Home, apps, appearance) |

The integration suite skips unless `DEVICE_MANAGER_EMULATOR_AVD` is set. It covers capabilities, location (read back through
gRPC `getGps`), the settings round trip, TalkBack, clipboard, orientation, display frames, buttons,
apps/reports/info/logs, and memory warning (including the refused repeat). Two tests write to the device and are
opt-in: `DEVICE_MANAGER_TEST_APK=<apk>` runs the app lifecycle (install, launch, download data, force stop, clear data,
uninstall), and `DEVICE_MANAGER_TEST_SNAPSHOTS=1` runs snapshot save, load and delete. Point the opt-in tests at a throwaway AVD.

## Bugs found and fixed

| Area | Problem | Fix |
| --- | --- | --- |
| Settings inspector | Showed stale values (100% battery while the device was at 25%; slow animations off while on) | Reloads after every device action and every 4 s; doesn't overwrite the battery slider mid-drag |
| Screen Reader | "This device doesn't support TalkBack" although TalkBack was installed | Turns TalkBack on and off through `enabled_accessibility_services`, keeping other services |
| Renamed AVDs | A renamed AVD stayed on "Starting…" forever, because the emulator writes the display name to `avd.name` | Matches on `avd.id`, falling back to `avd.name` |
| New Virtual Device | Failed with only "Couldn't create the virtual device." A Finder-launched app has no `JAVA_HOME`, and `/usr/bin/java` is a stub. The profile list silently used a built-in fallback for the same reason | Finds a JDK (Android Studio's runtime, installed JDKs, Homebrew openjdk) for avdmanager and sdkmanager; shows the tool's last lines when no line says "error" |
| Launch app | `monkey` exited with status 251 and the app didn't open | Resolves the launcher activity and runs `am start`, as Android Studio does |
| Memory warning | The second warning to the same process failed with a Java stack trace | Explains that Android sends each warning once per process, and to relaunch the app to send another |
| Snapshots inspector | A newly saved snapshot didn't appear until you clicked refresh | Reloads after every device action |
| Menus | Selection was app-wide, so there was no way to have several windows | Each window has its own selection, inspector and zoom; menus act on the focused window |

## Parity with Device Hub

✅ matches · ≈ Android equivalent · — not applicable to Android · ✗ missing

**Device Manager (app) menu**

| Device Hub | Device Manager | |
| --- | --- | --- |
| Quit | Quit Device Manager | ✅ |
| Quit and Keep Simulators Running | Quit and Keep Devices Running (⌥⌘Q) | ✅ |

**File**

| Device Hub | Device Manager | |
| --- | --- | --- |
| New Simulator | New Android Virtual Device… | ≈ tested |
| Pair Nearby Device… | Pair Android Device over Wi-Fi… | ≈ (no device to pair) |
| New Tab, New Window | New Tab (⌘T), New Window (⌘N) | ✅ tested |
| Rename…, Close, Close All | same | ✅ Rename tested |

**Device**

| Device Hub | Device Manager | |
| --- | --- | --- |
| Start, Shut Down, Force Shut Down | same, plus Restart | ✅ Start and Shut Down tested |
| Accessibility: Reduce Motion, Reduce Transparency, Increase Contrast, Show Borders, Increase/Decrease Text Size, VoiceOver | same order; Screen Reader = TalkBack; plus Color Filter | ✅ all tested |
| Appearance: Toggle, Light, Dark, Auto | same | ✅ tested |
| Battery: 100/75/50/25% | same, plus Toggle Charging | ✅ tested |
| Touch ID / Face ID / Optic ID: Authorized, Unauthorized | Fingerprint: Authorized/Unauthorized with Fingerprint | ≈ tested (Face ID and Optic ID —) |
| Location: None, 14 cities, Custom Coordinates… | same, plus Import GPX… | ✅ |
| Sound: volume, input/output routing | volume only | ✗ audio routing |
| Slow Animations (checkmark) | same, reflects the device | ✅ tested |
| Keyboard › Toggle Software Keyboard | same, plus Send Keyboard Shortcuts to Device | ✅ tested |
| Simulate Memory Warning | same | ✅ tested |
| Reset Content and Settings… | same, plus Remove… | ✅ both tested on the throwaway AVD (reset erased data and snapshots, and it cold-booted after) |
| Show Standby, Simulate Fall, CarPlay Simulator | — | — |
| Enter Resize Mode | — | ✗ (resizable AVD profiles could map to it) |

**Controls**

| Device Hub | Device Manager | |
| --- | --- | --- |
| Home, Lock, Siri, App Switcher | Home, Lock, Assistant, App Switcher, plus Back | ✅ all tested |
| Shake | same | ✅ |
| Action Button | — | — |
| Screenshot, Record Screen | Screenshot (⌘S) flashes the screen, then flies the image into a floating preview with Copy, Save… and a discard button; the thumbnail can be dragged out. Stopping a recording opens a save panel on the Desktop | ✅ capture, motion, discard, save and record tested; Copy not clickable under computer use |
| (Edit menu clipboard) | Send/Get Clipboard | ✅ integration test |
| — | Rotate Left/Right, Orientation | ✅ tested; the device turns with an animation, in the right direction |

**View**

| Device Hub | Device Manager | |
| --- | --- | --- |
| Show Tab Bar, Show All Tabs | same (system) | ✅ |
| Filter | Filter (Show, Sort By, Show Groups) | ✅ |
| Hide/Show Sidebar | same, title follows state | ✅ tested |
| Inspectors: Settings, Reports, Info, Hide Inspector | Settings, Apps, Reports, Info, Logs, Snapshots, Hide/Show Inspector | ✅ tested |
| Zoom In/Out, Zoom to Fit, Physical Size | same, plus Actual Size; all animate, as do pinch, bezels and the inspector | ✅ |
| Hide/Show Product Bezels | same, title follows state | ✅ tested |
| Enter Full Screen | same (system) | ✅ |

**Window:** Stay On Top ✅ tested (the window moves to the floating level).

**Toolbar:** Add Device, Filter, Hide Sidebar, Capture Keyboard, zoom group (Out, Fit, Actual Size, In), Switch to Compact
Window, More Actions ✅. Device Hub's Resize mode button ✗.

## iOS simulators

Checked on two throwaway simulators made for the test (iPhone 17 on iOS 27.2, iPhone 16 on iOS 18.6), deleted
afterwards. Other simulators were listed but never touched.

| Feature | How it was checked | Result |
| --- | --- | --- |
| Discovery | `dmctl list` | All 27 iOS/iPadOS simulators listed with state and OS, next to the Android emulator |
| Screen | `dmctl screenshot`, compared with `simctl io screenshot` | 1206×2622 (iOS 27.2) and 1179×2556 (iOS 18.6) frames |
| Touch | Tapped Settings on the home screen, then a dialog's Cancel button | Opened, dismissed |
| Scroll | Scrolled the Settings list | Moved down to Screen Time / Privacy |
| Keyboard | Typed `Wi-Fi & "Café"!` into search | Everything but `é` arrived (by design, see README) |
| Home, Lock | Pressed both | Home returned to the springboard; Lock dimmed the screen |
| Appearance, text size | Dark, Extra Extra Large | Both visible on screen |
| Battery | 42 %, charging | Charging icon in the status bar |
| Location, shake, memory warning, Face ID match | `dmctl` | Commands succeeded |
| Info, apps, logs, crash reports | `dmctl` | Model, runtime, display, data path; system apps; live log lines; the simulator's crash reports |
| Lifecycle | Shut down and started the iOS 18.6 simulator | State went Shut Down → Running, screen streamed again |

**iPhone Duo** (a throwaway Duo, opened and closed with another tool between checks):

| Check | Result |
| --- | --- |
| Before the fix | The Duo showed a black screen: Device Manager streamed the inner screen, which is dark while the Duo is closed |
| Closed | Outer screen, 1398×2034 |
| Open | Inner screen turned upright, 2853×2007 landscape |
| Folding while streaming (`dmctl watch`) | 2853×2007 → 1398×2034 on closing, back to 2853×2007 on opening |
| Your own Duo (read-only screenshot) | Its lit outer screen instead of black |
| Tap on the open Duo | Landed where clicked (opened the Screen Capture row in Settings) |
| Home on the Duo | Not delivered: this runtime ignores the older HID path for buttons (Home works on the iPhone 17 simulator, iOS 27.2) |

**CoreDevice input, open/close and rotation** (the same throwaway Duo and iPhone 17, iOS 27.2):

| Check | How | Result |
| --- | --- | --- |
| Hinge message | Unit test against the report Device Hub's hinge slider sends | Byte for byte (152 bytes) |
| Open, close | `dmctl fold … open/close`, checked with the simulator's posture | 0° ↔ 180°; the stream switched 2853×2007 ↔ 1398×2034 about 4 s later (iOS's fold animation) |
| Open or Close button | Clicked in Device Manager's action bar, both ways | Duo closed onto the outer screen with Settings still open, then reopened |
| Home on the Duo | Action bar Home with Safari open (open and closed) | Returned to the home screen (was not delivered before) |
| Touch on the Duo | Clicked About on the closed Duo in Device Manager | Opened About |
| Rotation | Rotate Right in Device Manager, `dmctl rotate` both ways with Safari open | Frames turned to 2622×1206, upright, Dynamic Island on the matching side; Rotate Left came back to portrait |
| Touch and keys in landscape | Clicked the q key on Safari's landscape keyboard; `dmctl text` | Key landed; text typed |
| Turns made outside the session | Rotated from a second `dmctl` while `watch` streamed | Stream turned within 2 s |
| Duo frame | Compared with Device Hub's closed Duo, then opened and closed in Device Manager | Closed: square with a spine on the hinge (left) side, rounded on the right, like Device Hub; open: evenly rounded. Device Hub's open Duo wasn't compared (that would have meant opening your Duo) |
| Fold transition, before | `dmctl watch … --frames` logging every frame while opening and closing | The frame snapped between shapes; on closing, Device Manager showed the outer screen, flicked back to the dark inner one for about 200 ms, then returned |
| Fold transition, after | Same log, 4 open/close rounds over one connection; then a burst of window captures in Device Manager | One switch each way, no flick back. In the app the frame morphs between shapes (captured halfway), the picture fills it without stretching, and the spine fades in and out |
| Bezel in saved screenshots | Unit tests on the bezel drawing | Hinge corners filled, rounded corners clear |
| Duo rotation, before | `devicectl device orientation set` in each orientation, closed and open | Reported success; iOS never turned |
| Duo orientation message | Unit test against the report the simulator's orientation picker sends (read from the simulator's motion log) | Byte for byte (152 bytes, upside down); the others have the captured lengths |
| Duo rotation, after | Rotate Right ×4, Left ×2 in Device Manager, open with Safari; then closed on the home screen | Safari re-laid out in each orientation and the picture stayed upright; closed, the frame turned and came back. Before a fix, turning on a screen iOS doesn't redraw (the home screen) left the picture unturned: Device Manager now redraws when its orientation changes |
| Touch on a turned Duo | Clicked Not Now (landscape) and the address bar (portrait) in Safari | Card dismissed; search opened |
| Auto appearance | Switched Automatic on in the simulator's Settings and compared its preferences; then `dmctl appearance` dark → automatic → light → automatic | Automatic is `UserInterfaceStyleMode` = 100; each set read back the same, and Settings showed Automatic on after the last one |
| Sort by state | Relaunched Device Manager | The three running devices at the top, then the rest by name |
| scrcpy wire format | Unit tests against the byte layouts in scrcpy 5.1's `Streamer.java` and `ControlMessageReader.java` | Headers, touch, key, scroll, text (split at 300 bytes) and the server command match |
| H.264 decoding | Unit test: encode a red/blue picture with VideoToolbox, feed it to the decoder as scrcpy sends it (Annex B config packet, then the frame) | Same size, colors intact, IOSurface-backed |
| Phone stream, live | `ScrcpyIntegration` tests on a throwaway emulator (scrcpy runs the same there as on a phone) | 55 fps at 1080×2400 while swiping; touches at the expected pixels in Android's input log, two fingers as one gesture, Home, text; a turn to 2400×1080 and back |
| Phone stream through the session | `DEVICE_MANAGER_SCRCPY=1 dmctl screenshot/watch/tap` on the throwaway AVD | Frames decoded; the tap arrived from scrcpy (deviceId −1) rather than the emulator's gRPC input (deviceId 12) |
| `dmctl start` from an agent's shell | On a throwaway AVD: `dmctl start --wait` inside its own process group, then the group and the shell's children killed, as an agent's shell tool does when a command ends | `--wait` returned once Android reported the boot complete; the emulator kept running afterwards (it now belongs to launchd, in a session of its own) |
| `start --wait` on iOS | Throwaway iPhone 17 simulator | Returned after 20 s, once `simctl bootstatus` finished, with the home screen up |
| App and link commands | Throwaway simulator with a small test app that shows the links it receives; throwaway AVD with Settings and Chrome | `install`, `launch`, `stop`, `uninstall` and `apps` agreed. `openurl dmtest://hello` reached the app after iOS's "Open in" prompt; on Android, a web link opened Chrome and an unknown scheme failed with Android's error |
| `ui` and `press menu` | Throwaway AVD in Settings | Elements listed with labels, IDs and centers; Menu arrived as keyCode 82 in Android's input log; iOS says it doesn't support either |
| `devicemanager://` links | With Device Manager quit, a `start` link for a throwaway AVD; then, with it running, `shutdown` and `start` links half a second apart, `select`, and a link for a device that doesn't exist | The previous build, opened by the link, never started the emulator (it looked before the devices were listed); this one started it within a second. Before the fix, a link sent to the running app opened an extra window and did nothing; now the open window takes it: the emulator stopped and started again, `select` switched the window, and the unknown ID showed "Device not found". Still one window at the end |
| `dmctl` on the PATH | `Scripts/install-dmctl.sh` into a scratch prefix, run by name from another folder | Ran through the symlink and found its scrcpy server for a phone-style stream |
| Unit tests | `swift test` | 76 passed (18 + 43 + 2 + 13); the live suites skip without a device |

How it was found: Device Hub's open/close comes from a DeviceKit extension that calls CoreDevice's
`HIDVendorDefined.send(usagePage:usage:version:data:)`, which Mercury encodes into an XPC message for `dtuhidd`.
Running Mercury's encoder in-process gave the event's fields; `dtuhidd`'s disassembly gave the envelope
(`messageType`, `isBarrier`, `payload`); and the server drops every message unless the client connection is
marked with `xpc_connection_enable_sim2host_4sim`. Touches and keys moved to the same path because SimulatorKit's
touches stop reaching iOS once a CoreDevice input session exists on the simulator.

## Not exercised in the UI

These couldn't be clicked under background computer control, so they're covered by the integration tests instead:

- Context menus (app rows, snapshot rows) and the file picker (Install App, Import GPX).
- Menu items that touch the Mac pasteboard.

The snapshot-list refresh fix is covered by the build and unit tests but wasn't re-clicked: the throwaway AVD had
already been removed, and saving a snapshot on your own AVD would write to it.

Needs hardware or another device: a real phone over USB or Wi-Fi (the scrcpy stream was tested on an emulator, which
runs the same server code but a software encoder), the `screencap` fallback when the server can't start, Wi-Fi
pairing, and bug-report collection on a device. The scrcpy stream wasn't watched in the app window: the running
Device Manager had started your Pixel emulator, and relaunching it would have shut that down.
