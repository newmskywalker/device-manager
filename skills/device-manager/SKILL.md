---
name: device-manager
description: Drive Android emulators, Android phones and iOS/iPadOS simulators on a Mac through Device Manager's `dmctl` command-line tool and `devicemanager://` links. Use this whenever a task needs a phone or tablet on this Mac, even if Device Manager isn't named: listing, starting or stopping devices; taking screenshots to check an app's UI; tapping, swiping, typing or pressing buttons; rotating, or opening and closing an iPhone Duo; setting dark mode, text size, location, battery or the clipboard; reading logs, crash reports or installed apps. Also use it when the user mentions dmctl, Device Manager, an AVD or emulator, a simulator UDID, or wants to check something "on the phone" or "on the simulator".
---

# Device Manager

Device Manager is a Mac app that shows and controls Android emulators, Android phones (over adb) and Xcode's iOS
and iPadOS simulators. `dmctl` is its command-line tool. It drives the same platform plugins as the app, so it
works whether or not the app is open. Use `dmctl` for anything you need to check or repeat. Use
`devicemanager://` links when the user should see the result in the app window.

## Find dmctl

Try these in order and stop at the first that works:

1. `command -v dmctl`.
2. In a clone of the Device Manager repository, `Scripts/install-dmctl.sh` builds it and puts it on the PATH
   (in `~/.local/bin`). Installing is the user's choice, so ask first. Otherwise run
   `swift build -c release --product dmctl` once and use `.build/release/dmctl`. `swift run dmctl …` also works,
   but it checks the build on every call and is slower.
3. Ask the user to download `dmctl.zip` from https://github.com/newmskywalker/device-manager/releases/latest.
   Keep `scrcpy-server` next to `dmctl`, because Android phones need it to stream. Don't download it yourself
   without asking.

The examples below just say `dmctl`.

## The loop: list, act, look

```bash
dmctl list
```

`list` prints one tab-separated line per device: ID, name, state and OS. It takes a few seconds, because it waits
for adb and the simulators to settle.

```
android/avd:Pixel_7_API_35	Pixel 7 API 35	Running	Android 15
android/R5CT1234ABC	Galaxy S23	Running	Android 14
ios/5B1E0C7A-2D4F-4E8B-9A61-3C7D2E9F0B14	iPhone Duo	Running	iOS 27.2
ios/A0C3D9E2-7F18-4B6A-8C25-91E4F6B3D702	iPad (A16)	Shut Down	iPadOS 27.2
```

- **Name devices by their full ID** (the first column). dmctl also accepts the part after the slash (a UDID, an
  adb serial, or `avd:Name`), a bare AVD name, or the display name. Display names often repeat, though: two
  "iPhone 18 Pro" simulators for two iOS versions is common, and a name always picks the first match. When the
  user names a device that matches more than one line, and the OS version doesn't settle it, ask which one they
  mean. Don't guess.
- **The states** are Running, Shut Down, Starting, Shutting Down, Offline and Waiting for Authorization. The last
  means an Android phone is waiting for the user to accept "Allow USB debugging" on the phone. Ask them to accept
  it, since you can't.
- **Most commands need a Running device.** Screenshots, input, rotation and settings all go to the live device.

Then act, and look at the result. **A screenshot is how you know an action worked.** `tap`, `swipe`, `scroll`,
`text`, `press` and `location` print nothing on success, and a setting may not show until the app redraws.

```bash
dmctl screenshot <id> "$TMPDIR/dm-login-1.png"     # prints "1080x2400 → …/dm-login-1.png"
```

Open the PNG with your image-reading tool and look at it before you report what's on screen or choose where to
tap next. Taps can miss, apps can be slow, and a dialog may be in the way. Give each screenshot its own file name,
so you can compare before and after, and so you don't collide with another agent.

## Coordinates are fractions

`tap`, `swipe` and `scroll` take **fractions of the screen from 0 to 1**, with 0,0 at the top left of the screen
as it looks right now, rotation included. They don't take pixels. To tap something you found in a screenshot,
divide its pixel position by the size **dmctl printed** for that screenshot. Your image viewer may have scaled
the picture, so don't use the displayed size:

```bash
# The Sign In button is at pixel (540, 2100) in a screenshot dmctl reported as 1080x2400.
dmctl tap <id> 0.5 0.875
```

Take a new screenshot after any rotation or fold, because the screen's shape changes. An iPhone Duo's outer and
inner screens have different sizes.

## Commands

On failure, a command prints `dmctl: <reason>` to stderr and exits with 1. A reason containing "doesn't support"
means the device's platform lacks the feature (see "What each platform supports" below). It doesn't mean you
used the command wrong, so don't retry. Tell the user what isn't available on that device.

**Values are checked loosely.** A value that `appearance`, `rotate` or `textsize` doesn't recognise (`Dark`,
`landscape`) is ignored: the command prints the current value and exits with 0. Those commands print the value
after setting it, so check that the printed value is the one you asked for.

| Task | Command |
| --- | --- |
| Start or stop a virtual device | `dmctl start <id> --wait`, `dmctl shutdown <id> [--force]`, `dmctl restart <id>` |
| Install, launch, stop, remove an app | `dmctl install <id> <file>` (`.app`/`.ipa` on iOS, `.apk` on Android), `dmctl launch <id> <app-id>`, `dmctl stop <id> <app-id>`, `dmctl uninstall <id> <app-id>` (bundle ID or package name) |
| Open a link or deep link | `dmctl openurl <id> <url>` |
| Elements on screen (Android) | `dmctl ui <id> [--all]` (see below) |
| Screenshot | `dmctl screenshot <id> <file.png>` |
| Tap | `dmctl tap <id> <x> <y>` |
| Swipe (about 0.2 s) | `dmctl swipe <id> <x0> <y0> <x1> <y1>` (also the way to scroll content: drag up to scroll down) |
| Wheel scroll | `dmctl scroll <id> <dy> [x y]` (distance and direction differ between Android and iOS, so prefer `swipe`) |
| Type text | `dmctl text <id> "qa-user"` (into the focused field: tap the field first; to submit, tap the button) |
| Hardware button | `dmctl press <id> <button>`: `home`, `back`, `appSwitch`, `power`, `volumeUp`, `volumeDown`, `assistant`; Android also has `menu` (opens React Native's developer menu), `dpadUp`, `dpadDown`, `dpadLeft`, `dpadRight`, `dpadCenter` and `playPause` |
| Rotate | `dmctl rotate <id> [portrait\|landscapeLeft\|landscapeRight\|portraitUpsideDown]` |
| iPhone Duo hinge | `dmctl fold <id> [open\|close\|<degrees>]` (0 is closed, 180 is open) |
| Appearance | `dmctl appearance <id> [light\|dark\|automatic]` |
| Text size | `dmctl textsize <id> [0-11]` (see below) |
| Location | `dmctl location <id> <latitude> <longitude>` (can't be read back) |
| Battery | `dmctl battery <id> [level] [charging]` |
| Clipboard | `dmctl clipboard <id> [text]` |
| Face ID / Touch ID / fingerprint | `dmctl biometric <id> [nomatch]` |
| Shake, memory warning | `dmctl shake <id>`, `dmctl memory <id>` |
| Installed apps | `dmctl apps <id>` (bundle ID or package, name, version, system or user) |
| Device details | `dmctl info <id>`, `dmctl accessibility <id>` |
| Logs | `dmctl logs <id> [count]` (prints the next `count` entries, 20 by default, then exits) |
| Crash reports | `dmctl reports <id>` |
| Android snapshots | `dmctl snapshots <id>` |
| Watch the screen size | `dmctl watch <id> [seconds]` (prints a line whenever the size changes) |

Called without a value, `rotate`, `fold`, `appearance`, `textsize`, `battery` and `clipboard` print the current
value and change nothing. Use this to note a value before you change it.

`textsize` sets a number but prints a name. The numbers are: 0 Extra Small, 1 Small, 2 Medium, 3 Large (Default),
4 Extra Large, 5 Extra Extra Large, 6 Extra Extra Extra Large, 7 Accessibility Medium, 8 Accessibility Large,
9 Accessibility Extra Large, 10 Accessibility Extra Extra Large, 11 Accessibility Extra Extra Extra Large.

### Timing

- **Starting a device.** `dmctl start <id> --wait` returns once the device has finished booting (Android's
  `sys.boot_completed`; on iOS, `simctl bootstatus`) and prints Running. It fails if the device stops while
  starting, or after `--timeout <seconds>` (300 by default). Without `--wait`, `start` returns as soon as the boot
  has begun. On iOS, other `dmctl list` calls may show Running while the Apple logo is still up, so wait with
  `--wait` rather than by polling `list`. Simulators take 20–60 s on a first boot, and emulators take 20–60 s on a
  cold boot. Take a screenshot afterwards: icons can take a few more seconds to draw.

  dmctl releases up to 0.1.0 had a bug: an emulator started by `dmctl start` could quit when the shell that ran
  `dmctl` exited, as some agent shells kill everything a command started. If an emulator disappears right after
  `start`, update dmctl, or start it as a long-running background task until you can.
- **Connections and animations.** Each command opens its own connection. `tap` and `screenshot` wait for one
  frame first, so they take a second or two. That's normal, so don't add sleeps around them. `fold` and `rotate`
  wait 1.5 s before exiting. After an action that starts an animation or a page load, wait a second or two before
  taking the screenshot that checks it. If the screen still looks mid-animation, take another.

### Elements on screen

On Android, `dmctl ui <id>` lists the elements on screen that have a label or ID, or that can be tapped. Each one
starts with its center, as fractions ready for `tap`:

```
0.883 0.144  ImageView "Profile picture, double tap to open Google Account" #account_avatar  [clickable]
0.218 0.197  TextView "Settings" #homepage_title
0.500 0.875  Button "Sign In" #sign_in  [clickable]
```

To tap Sign In, run `dmctl tap <id> 0.500 0.875`. That's more reliable than measuring a screenshot, so on Android
reach for `ui` first and keep screenshots for checking how things look. `--all` adds the layout containers,
indented by depth. Android can't read the tree while the screen animates, so retry after a moment if it fails.
iOS simulators don't support `ui` yet; use screenshots there.

### Apps and links

- **Apps.** `install`, `launch`, `stop` and `uninstall` cover the usual steps. To find an app's ID, run
  `dmctl apps <id>`. On Android, `launch` starts the app's launcher activity.
- **Links.** `dmctl openurl <id> <url>` opens a web page or an app's deep link. On iOS, a custom-scheme link
  shows an "Open in “App”?" prompt a second or two later. Take a screenshot, then tap Open.
- **Anything else.** For anything dmctl lacks, use the platform tools: `xcrun simctl … <udid>` or
  `adb -s <serial> …`. A simulator's UDID is the ID after `ios/`. A phone's adb serial is the ID after `android/`.
  An emulator's ID holds its AVD name, not its serial: `adb devices` lists serials such as `emulator-5554`, and
  `adb -s emulator-5554 emu avd name` says which AVD each one is. If `adb` isn't on the PATH, look in
  `$ANDROID_HOME/platform-tools`, `~/Library/Android/sdk/platform-tools` or
  `/opt/homebrew/share/android-commandlinetools/platform-tools`. On Android the keyboard can cover the bottom of
  the screen; `dmctl press <id> back` hides it.

## Links: show it in the app

`devicemanager://` links act in the running app (and launch it if needed), so the user sees what happened:

```bash
open "devicemanager://device/<id>/select"      # show this device in the window
open "devicemanager://device/<id>/start"
open "devicemanager://device/<id>/shutdown"
open "devicemanager://device/<id>/screenshot"  # saves to the app's capture folder without asking
open "devicemanager://device/<id>/location?lat=37.33&lon=-122.03"
```

Links wait up to 15 s for the device to be listed and ready for the action, so you can send one right after starting the app or another link. Put the full ID in the path as it is, for example `devicemanager://device/android/avd:Pixel_7_API_35/select`. A
link gives you no result back. If you need to check it worked, take a screenshot with dmctl.

"Open the iPhone Duo" usually means the hinge (`dmctl fold <id> open`). "Show me the Pixel" or "open it in Device
Manager" means the `select` link.

## What each platform supports

| | Android emulator | Android phone | iOS simulator |
| --- | --- | --- | --- |
| start, shutdown | yes | no (`restart` only) | yes |
| Screen, touch, keys, rotate, appearance | yes | yes | yes |
| Battery | yes | yes (undo with `adb shell dumpsys battery reset`) | yes |
| Location, biometric, clipboard, shake | yes | no | yes |
| Snapshots | yes | no | no |
| fold | no | no | iPhone Duo only |
| Typing | yes | yes | US keyboard layout; emoji and most accents are skipped |

## Be a good guest on the user's devices

These devices belong to the user, and they may be using them in the app while you work. Keep what you change to
what the task needs:

- **Put back what you change to test something.** If you switch to dark mode, turn the device, set the battery or
  text size, or move the hinge only to look at something, note the value first and restore it when you're done.
  A change the user asked for ("set the location to Paris", "open the Duo") is the result, so leave it. Location
  can't be read back, so if you move it only for a test, tell the user it has moved.
- **Stop only what you started.** Shut down at the end a device you started for the task. Leave one that was
  already Running unless the user asks, and stop any app you launched on it.
- **For destructive tests, use a throwaway device.** Ask before you erase, delete or reset the user's own devices.
  For a throwaway, create a new simulator with `xcrun simctl create`, and delete it afterwards.
- **Don't quit Device Manager.** By default, quitting it stops the virtual devices it started, which may include
  ones the user is using.
- **Passwords and codes on a device are the user's to enter.** Don't type them yourself.

## Example: check a screen in dark mode

```bash
dmctl list                         # the iPhone 17 is ios/3F9A2B61-C4D7-4E05-B8A3-6D1E7C0F5A29, Shut Down
ID=ios/3F9A2B61-C4D7-4E05-B8A3-6D1E7C0F5A29
dmctl start $ID --wait             # prints "Running" once iOS is ready
dmctl install $ID build/MyApp.app
dmctl launch $ID com.example.app
dmctl appearance $ID               # prints "light": remember it
dmctl appearance $ID dark          # prints "dark"
sleep 2
dmctl screenshot $ID "$TMPDIR/dm-dark.png"   # then look at the image
dmctl appearance $ID light         # put it back
dmctl stop $ID com.example.app
dmctl shutdown $ID                 # it was shut down before
```
