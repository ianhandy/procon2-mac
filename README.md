# procon2-mac

Native macOS support for the **Nintendo Switch 2 Pro Controller** (and other
Switch 2 controllers) — no Python, no libusb, no kexts. A single Swift binary
that talks to the controller with Apple's `IOUSBHost` and `IOHIDManager`
frameworks.

## Why this exists

macOS (as of 26.x) does not support the Switch 2 Pro Controller: it uses
Bluetooth LE with a custom Nintendo protocol, and over USB-C it stays silent
until it receives a proprietary handshake. This tool sends that handshake so
the controller becomes a normal HID device that Steam and other apps can read.

## Quick start

**Wired play** (no Apple Developer account needed):

```sh
swift build -c release
sudo cp .build/release/procon2 /usr/local/bin/   # or /opt/homebrew/bin
procon2 enable      # with the controller plugged in via USB-C
procon2 monitor     # verify input, then play in Steam/Chrome/emulators
```

**Wireless play** additionally needs the DriverKit virtual gamepad — see
[CONTRIBUTING.md](CONTRIBUTING.md) for build/signing steps (requires a paid
Apple Developer membership). Once the driver is approved:

```sh
procon2 bridge      # controller in pairing mode: hold sync until LEDs sweep
```

## Usage

```sh
procon2 <command>
```

| Command | What it does |
|---|---|
| `procon2 enable` | Send the init handshake to a USB-connected controller (`-v` for protocol replies) |
| `procon2 monitor` | Live decoded view of buttons + sticks (`--raw` for a hex diff view) |
| `procon2 daemon` | Stay running and auto-enable any Switch 2 controller that gets plugged in |
| `procon2 rumble [secs]` | Play an HD-haptic test pattern |
| `procon2 learn` | Interactive wizard that maps the report layout from button presses |
| `procon2 steam` | Launch Steam with an SDL mapping for the controller |
| `procon2 status` | Report USB + HID state |

Typical flow: plug the controller in via USB-C → `procon2 enable` →
`procon2 monitor` to verify → play.

## Protocol notes

All knowledge comes from community reverse engineering:
[ikz87/NSW2-controller-enabler](https://github.com/ikz87/NSW2-controller-enabler),
[Nohzockt/Switch2-Controllers](https://github.com/Nohzockt/Switch2-Controllers),
[dannydarvish/Switch2ProMac](https://github.com/dannydarvish/Switch2ProMac).

- USB IDs: VID `057E`, PID `2069` (Pro 2), `2073` (NSO GameCube), `2066`/`2067` (Joy-Con 2)
- Interface 0 = HID (silent until enabled), interface 1 = vendor bulk
  (EP `0x02` OUT / `0x82` IN), interfaces 2-4 = USB audio (headphone jack)
- Init = 17 commands on the bulk OUT pipe; replies echo the command ID
  with status `0x01`
- Input report (ID `0x09`, ~60 Hz), payload offsets after the ID byte:
  - `[0]` frame counter, `[2..4]` button bits (measured on hardware — see below)
  - `[5..7]` left stick, `[8..10]` right stick — packed 12-bit X/Y, center ≈ 2048
  - `[16..17]` timer, `[22..]` IMU (gyro/accel)
- Output report ID `0x02` (63 bytes) on the HID interface carries HD-haptic
  frames: `data[0] = 0x50|counter` (4-bit rolling counter), `data[1..5]` =
  5-byte encoded frame for the left actuator, mirrored at `data[16..21]` for
  the right; streamed every ~4ms, all-zero frame stops. (Format from
  HandHeldLegend's procon2tool.)
- macOS gotcha: `IOHIDDeviceSetReport` needs the buffer to INCLUDE the
  report-ID byte for numbered reports — without it the firmware silently
  drops the report while the call still returns success.
- The HID report descriptor declares a standard Game Pad collection:
  21 buttons in bit order + X/Y/Rx/Rz 12-bit axes. The D-pad is **buttons,
  not a hat switch**.

Button field, measured with `procon2 learn` (differs from the BLE layout!):

| Byte | bit0 | bit1 | bit2 | bit3 | bit4 | bit5 | bit6 | bit7 |
|---|---|---|---|---|---|---|---|---|
| `[2]` | B | A | Y | X | R | ZR | + | RStick |
| `[3]` | D-Down | D-Right | D-Left | D-Up | L | ZL | − | LStick |
| `[4]` | Home | Capture | GR | GL | C | | | |

## Auto-enable at login

A LaunchAgent (`~/Library/LaunchAgents/com.procon2.daemon.plist`) runs
`procon2 daemon` at login so the controller is enabled the moment it is
plugged in. Logs: `~/Library/Logs/procon2.log`. Disable with
`launchctl bootout gui/$UID/com.procon2.daemon`.

## Wireless (Phases 2+3) — how it works

```
ProCon 2 ──BLE──▶ procon2 bridge ──feature report 0x7F──▶ VirtualPadDriver.dext
(controller)      (user process)                           (virtual "Switch 2 Pro
                       ▲                                    Controller", VID 057E
                       └──rumble via GetReport(0x7F)◀──     PID 2069) ──▶ games
```

- **BLE**: the controller's custom Nintendo GATT service
  (`AB7DE9BE-…-7FD0`); subscribe to the notify characteristic and input
  streams immediately. BLE report: buttons u32-LE at `[4..7]` (different bit
  order than USB!), sticks packed 12-bit at `[10..15]`.
- **Virtual gamepad**: a DriverKit extension (`VirtualPad/`) publishes an
  `IOUserHIDDevice` with the real controller's descriptor + one extra vendor
  **feature report `0x7F`** used as control channel. `SetReport(feature 0x7F)`
  wraps an input report to publish; `GetReport(feature 0x7F)` drains rumble
  output from games. This avoids DriverKit user clients entirely — both
  user-client entitlements (`allow-any-userclient-access`,
  `userclient-access`) require Apple approval, but plain HID report I/O
  needs none.
- Setup: build `VirtualPad/VirtualPad.xcodeproj` (paid Apple Developer team
  needed for DriverKit signing; the HID family capabilities auto-provision),
  copy `ProCon2VirtualPad.app` to `/Applications`, run once, approve in
  System Settings. Then `procon2 bridge` — no sudo.
- Gotchas discovered: the embedded dext's folder name must equal its bundle
  identifier; sysextd's upgrade-replace flow can wedge (fresh bundle ID
  sidesteps it); dexts log invisibly to `log show` — debug via `ioreg`.

## Roadmap

- [x] **Phase 1 — USB**: enable handshake, input decoding, Steam (wired)
- [x] **Rumble over USB**: HD-haptic streaming via output report 0x02
- [x] **Phase 2 — Bluetooth LE**: CoreBluetooth client, wireless input
- [x] **Phase 3 — Virtual gamepad**: DriverKit device; wireless play in
  Steam, browsers (cloud streaming), emulators via `procon2 bridge`
- [x] Wireless HD rumble: games' 5-byte LRA haptic frames pass through the
  virtual pad to the BLE rumble characteristic verbatim (8ms poll cadence,
  idle-frame safety stop). Feels identical to wired.
- [ ] Gyro/IMU forwarding over the bridge
- [ ] Battery level reporting

## Credits & disclaimer

Protocol knowledge builds on
[ikz87/NSW2-controller-enabler](https://github.com/ikz87/NSW2-controller-enabler),
[Nohzockt/Switch2-Controllers](https://github.com/Nohzockt/Switch2-Controllers),
[HandheldLegend/procon2tool](https://handheldlegend.github.io/procon2tool/), and
especially [darthcloud/BlueRetro](https://github.com/darthcloud/BlueRetro) —
plus measurements from real hardware documented here and in
`procon2-mapping.json`.

This project is not affiliated with or endorsed by Nintendo. "Nintendo
Switch" is a trademark of Nintendo. Use at your own risk; poking undocumented
firmware commands can change controller state (see CONTRIBUTING.md).

Licensed under the [MIT License](LICENSE).
- [x] Player LED over BLE — solved via [BlueRetro](https://github.com/darthcloud/BlueRetro)'s
  sw2 implementation (the authoritative SW2 BLE reference). Key facts:
  - BLE commands use the **same IDs as USB** and the same `0x91` request
    marker; only the interface byte differs (`0x00`=USB, `0x01`=BLE).
    SET_LED = `09 91 01 07 00 08 00 00 <bitmask>`.
  - The Nintendo service channel map (by ATT handle order):
    `…7FD2` input (notify) · `7492866C…` secondary status (notify) ·
    `CC483F51…B05` rumble out · `649D4AC9…` **command channel** ·
    `3DACBC7E…B379` rumble+command combo · `C765A961…` command ACKs.
  - Rumble uses LRA op frames (`sw2_lra_ops_t`: freq/amp packed ops, ~4ms
    cadence) on the rumble characteristic — see BlueRetro `sw2.h`.
  - Beware: other community scripts send `30 01 00 30 …` as "SET_LED" to the
    wrong characteristic — that's misread protocol (0x01 is the *response*
    marker) and produces undefined behavior.

## DualSense identity (Game Controller framework support)

By default the virtual pad impersonates the wired Pro Controller 2
(`057E:2069`), which Steam and SDL understand but Apple's Game Controller
framework does not. Building the driver with `VPAD_IDENTITY_DUALSENSE: 1` in
`VirtualPad/project.yml` presents the pad as a Sony DualSense over USB
(`054C:0CE6`) instead, a controller macOS supports natively, so it also shows
up in System Settings > Game Controllers, native Mac games and browsers.
Bump `CFBundleVersion` in `Dext/Info.plist` when switching, rebuild, and
re-run the host app. `procon2 bridge` detects the installed identity on its
own.

What the bridge does in DualSense mode:

- Buttons, D-pad (as a hat), and sticks. Sticks use the controller's own
  factory or user calibration, read from flash over BLE, with nominal values
  as a fallback.
- Gyro and accelerometer forwarding (IMU feature bit enabled over BLE, axes
  and scale converted to the DualSense layout). `--no-imu` turns it off.
- Battery level and charging state from the Pro report's power byte.
- Rumble: DualSense motor levels are translated into Switch 2 HD rumble frames.

Button mapping is positional: B is Cross, A is Circle, Y is Square, X is
Triangle, Minus is Create, Plus is Options, Home is PS, Capture is the
touchpad click, C is mute. GL/GR are sent on the DualSense Edge paddle bits,
which standard DualSense hosts ignore; remap them to use them.

### Button remapping

Remap buttons with `--map` on `procon2 bridge` (either identity), or
persistently in `~/.config/procon2/remap.json` (`--map` overrides the file per
button):

```
procon2 bridge --map GL=LStick,GR=RStick      # paddles as stick clicks
procon2 bridge --map A=B,B=A,X=Y,Y=X          # label-based face buttons
procon2 remap                                 # show active remap and names
```

```json
{ "GL": "LStick", "GR": "RStick", "C": "none" }
```

Names are the Pro Controller 2 labels (`a b x y l r zl zr minus plus home
capture c lstick rstick up down left right gl gr`), `none` disables a button,
and `A&B` presses two targets at once.

### BLE input reports: one stream at a time

The controller exposes two input reports over BLE, the common report `0x05`
(`AB7DE9BE-...-7FD2`) and its own report `0x09` (`7492866C-...-C0F8`), but it
streams only one. Once the `0x09` characteristic is subscribed, `0x05` sends a
frame or two and goes silent (observed on a retail Pro Controller 2, December
2026 firmware), and the select-input-report command (`0x03`/`0x0A`) is
acknowledged but has no effect over BLE. Since the bridge reads `0x05`, it now
subscribes to every notify characteristic except `0x09`. `0x05` is also the
report whose motion block has a documented layout; the 40-byte packed motion
block in `0x09` is not decoded. In DualSense mode the bridge falls back to
`0x09` (buttons and sticks, no motion) if `0x05` does not stream, and reads
`0x09` occasionally for its power byte: `[1]` bit 0 external power, bit 1
charging, bits 2-5 level 0-9. The voltage field at `0x1F` of report `0x05`
did not track charge on the test unit.

### Diagnostics

- `procon2 bridge --debug` prints per-second report rates, raw frames and
  command replies.
- `procon2 padtest` injects synthetic input into the virtual pad and counts
  what the system delivers back; no controller needed.
- `procon2 padwatch` shows what the virtual pad is reporting right now.
- `procon2 selftest` prints deterministic encoder output for checking the
  translation without hardware.

Protocol sources for this work: ndeadly/switch2_controller_research (report
layout, feature flags, flash commands), SDL's `SDL_hidapi_switch2.c` and
`SDL_hidapi_ps5.c` (calibration, axis conventions, HD rumble packing),
trevlars/switch2-controllers-linux (subscribing to report `0x05` alone), and
JoyCon2Mac (DualSense emulation approach).
