# Contributing

Contributions are very welcome — this project exists because a handful of
community projects each solved a piece of the puzzle, and it tries to give
back by documenting everything it learned. Protocol findings are as valuable
as code here.

## Building

**The CLI** (works on any Mac, no special signing):

```sh
swift build -c release
cp .build/release/procon2 /opt/homebrew/bin/   # or anywhere on PATH
```

**The driver** (needed only for wireless play; requires a paid Apple
Developer membership for DriverKit signing — the HID family capabilities
auto-provision, no Apple approval needed):

```sh
brew install xcodegen
cd VirtualPad
xcodegen generate
# open VirtualPad.xcodeproj once to pick your signing team for both targets
xcodebuild -project VirtualPad.xcodeproj -target ProCon2VirtualPad \
  -configuration Release -allowProvisioningUpdates build
cp -R build/Release/ProCon2VirtualPad.app /Applications/
open /Applications/ProCon2VirtualPad.app   # then approve in System Settings
```

Change the bundle identifiers in `VirtualPad/project.yml` and
`VirtualPad/HostApp/main.swift` to your own prefix before signing
(`Dext/Info.plist` picks its identifiers up from the build settings). If
`xcodebuild` reports that your team has no devices, build once with
`-scheme ProCon2VirtualPad -destination 'platform=macOS'
-allowProvisioningDeviceRegistration` so this Mac is registered and included
in the DriverKit provisioning profile; a driver whose profile lacks the Mac is
rejected at launch with "Security policy issue".

To build the DualSense identity instead of the Pro Controller 2 one, set
`VPAD_IDENTITY_DUALSENSE: 1` in `VirtualPad/project.yml` (see the README).

## Testing

You need real hardware — a Nintendo Switch 2 Pro Controller (other Switch 2
controllers likely work for the USB path; reports welcome). Useful tools that
ship in the CLI:

- `procon2 monitor --raw` — hex view of USB input reports, changed bytes
  highlighted. This is how the button table in the README was measured.
- `procon2 learn` — interactive wizard that maps buttons to report bits and
  writes `procon2-mapping.json`.
- `procon2 ble --raw` — the same for Bluetooth LE notifications.
- `procon2 ledtest` — sends command candidates over BLE while logging every
  notify characteristic; the pattern for safe protocol experiments.

## Protocol research ground rules

- **Never send bytes whose semantics you don't understand** to a write
  characteristic — we learned this the hard way (an undocumented command
  changed controller power behavior). Derive commands from a trustworthy
  source first: [BlueRetro](https://github.com/darthcloud/BlueRetro)'s
  `sw2.c`/`sw2.h` is the authoritative BLE reference;
  [HandheldLegend's captures](https://docs.handheldlegend.com/s/link-zone/doc/pro-controller-2-docs-dhmeoEZ0iF)
  are ground truth for USB.
- When you discover something new (a command, a report field, a quirk),
  document it in the README's protocol notes section in the same style —
  byte offsets, exact frames, and how you verified it.
- The BLE and USB command sets share IDs and the `0x91` request marker but
  differ in the interface byte (`0x00` USB / `0x01` BLE) and transport
  channels. See the README channel map before adding commands.

## Open work

See the README roadmap. Currently: gyro/IMU forwarding and battery reporting
for the Pro Controller 2 identity (the DualSense identity has both), decoding
the packed motion block of report `0x09`, and Joy-Con 2 / NSO GameCube
controller support (the USB enabler already matches their PIDs; the rest is untested).

## Code style

Follow the existing code: small single-purpose files, comments only where
the code can't speak for itself (protocol byte offsets, macOS API gotchas).
The dext is intentionally minimal — prefer putting logic in the CLI where it
can be iterated without driver re-approval.
