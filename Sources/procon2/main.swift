import Foundation

// Line-buffer stdout even when redirected to a file (launchd log).
setvbuf(stdout, nil, _IOLBF, 0)

/// Optional second destination for log lines (the GUI's log pane).
var logSink: ((String) -> Void)?

func log(_ message: String) {
    print(message)
    logSink?(message)
}

func fail(_ message: String) -> Never {
    FileHandle.standardError.write(Data(("error: " + message + "\n").utf8))
    exit(1)
}

let usage = """
procon2 — Nintendo Switch 2 Pro Controller support for macOS

USAGE: procon2 <command> [options]

COMMANDS:
  enable            Send the init handshake to a USB-connected controller
                    so it starts reporting input (visible to Steam etc.)
  monitor           Live decoded view of controller input
                    --raw   hex view highlighting changed bytes
  learn             Interactive wizard: press each button once to record
                    the true USB report layout (writes procon2-mapping.json)
  daemon            Keep running; auto-enable whenever a controller is
                    plugged in over USB
  rumble [secs]     Play a haptic test pattern on the controller
  ble               Connect wirelessly (Bluetooth LE) and show live input
                    --raw   hex view of BLE notifications
  bridge            Wireless play: BLE controller → virtual gamepad (needs
                    the VirtualProCon2 driver extension activated). The
                    driver's identity (DualSense or Pro Controller 2) is
                    detected automatically.
                    --no-imu     do not enable or forward gyro/accelerometer
                    --map <spec> remap buttons, e.g. GL=LStick,GR=RStick or
                                 A=B,B=A,X=Y,Y=X (none disables a button,
                                 A&B presses two at once)
                    --no-map-file  ignore ~/.config/procon2/remap.json
                    --debug      print raw input reports and command replies
                    --led <hex>  player LED bits (default 01, 00 = leave as is)
  gui               Open the window for status and button remapping
  remap             Show the active button remap and valid button names
  steam             Launch Steam with the ProCon 2 button mapping
  status            Show whether a controller is connected / enabled
  help              Show this help

TYPICAL FLOW:
  1. Plug the controller in via USB-C
  2. procon2 enable
  3. procon2 monitor        (verify input works)
  4. procon2 steam          (play)
"""

let arguments = Array(CommandLine.arguments.dropFirst())
// Launched as an app bundle (double-click), there are no useful arguments:
// open the GUI.
let inAppBundle = Bundle.main.bundlePath.hasSuffix(".app")
let command = inAppBundle && (arguments.first?.hasPrefix("-") ?? true) ? "gui" : (arguments.first ?? "help")

switch command {
case "enable":
    let verbose = arguments.contains("--verbose") || arguments.contains("-v")
    do {
        let pid = try USBEnabler().enable(verbose: verbose)
        log("Verifying that input reports are flowing...")
        if HIDMonitor.receivesReports(timeout: 3.0) {
            log("✓ \(pid.name) is enabled and reporting input.")
            log("  Run `procon2 monitor` to see live input, or `procon2 steam` to play.")
        } else {
            log("Init sequence sent, but no input reports arrived within 3s.")
            log("Try unplugging/replugging the controller, then run `procon2 enable` again.")
            exit(2)
        }
    } catch {
        fail("\(error)")
    }

case "monitor":
    let raw = arguments.contains("--raw")
    if !HIDMonitor.devicePresent() {
        log("No enabled controller found — running `enable` first...")
        do { _ = try USBEnabler().enable() } catch { fail("\(error)") }
        Thread.sleep(forTimeInterval: 1.0)
    }
    HIDMonitor(rawMode: raw).run()

case "bridge":
    var ledBits: UInt8 = 0x01 // player 1
    if let flagIndex = arguments.firstIndex(of: "--led"), flagIndex + 1 < arguments.count,
       let value = UInt8(arguments[flagIndex + 1], radix: 16) {
        ledBits = value
    }
    do {
        let remap = try ButtonRemap.load(arguments: arguments)
        Bridge.run(ledBits: ledBits, imu: !arguments.contains("--no-imu"), remap: remap,
                   debug: arguments.contains("--debug"))
    } catch {
        fail("\(error)")
    }

case "remap":
    // Show the active remap (config file plus any --map given here).
    do {
        let remap = try ButtonRemap.load(arguments: arguments)
        print("Config file: \(ButtonRemap.configPath)" +
              (FileManager.default.fileExists(atPath: ButtonRemap.configPath) ? "" : " (not present)"))
        print("Active remap: \(remap.isEmpty ? "none" : remap.summary)")
        print("Button names: \(ButtonRemap.validNames) none")
    } catch {
        fail("\(error)")
    }

case "ble":
    let rawMode = arguments.contains("--raw")
    let ble = BLEController()
    var calibration: StickCalibration?
    var samples: [InputReport] = []
    var lastRaw: [UInt8] = []
    ble.start { data in
        if rawMode {
            if data != lastRaw {
                let shown = data.prefix(20).map { String(format: "%02X", $0) }.joined(separator: " ")
                print("[\(data.count)B] \(shown)")
                lastRaw = data
            }
            return
        }
        guard let report = BLEController.translate(bleData: data) else { return }
        if calibration == nil {
            samples.append(report)
            if samples.count == 1 { print("Calibrating stick centers — hands off the sticks...") }
            if samples.count >= 60 {
                calibration = StickCalibration(idleSamples: samples)
                print("Calibrated. Live wireless input:")
            }
            return
        }
        print("\r\u{1B}[K\(calibration!.summaryLine(for: report))", terminator: "")
        fflush(stdout)
    }
    CFRunLoopRun()

case "ledtest":
    // Guided experiment: try candidate LED-command framings over the BLE
    // command channel while listening on the response characteristic.
    // Candidates derive from the console's real USB traffic (HHL capture):
    // LED = cmd 0x09 sub 0x07, marker 0x91; finish-pairing = 0x03 sub 0x0C.
    // BLE SET_LED per BlueRetro sw2.h: [cmd=0x09, type=0x91(REQ), int=0x01(BLE),
    // sub=0x07, 00, len=0x08, 00, 00, value, 00×7] to the 649D4AC9 channel.
    func setLED(_ value: UInt8) -> [UInt8] {
        var cmd = [UInt8](repeating: 0, count: 16)
        cmd[0] = 0x09; cmd[1] = 0x91; cmd[2] = 0x01; cmd[3] = 0x07; cmd[5] = 0x08; cmd[8] = value
        return cmd
    }
    let candidates: [(String, [UInt8])] = [
        ("SET_LED value 0x01 — expect leftmost only", setLED(0x01)),
        ("SET_LED value 0x02 — expect 2nd only", setLED(0x02)),
        ("SET_LED value 0x04 — expect 3rd only", setLED(0x04)),
        ("SET_LED value 0x08 — expect 4th only", setLED(0x08)),
        ("SET_LED value 0x0F — expect ALL FOUR", setLED(0x0F)),
        ("SET_LED value 0x01 — back to leftmost", setLED(0x01)),
    ]
    let ble = BLEController()
    var reportCount = 0
    ble.onCommandResponse = { channel, data in
        let hex = data.prefix(16).map { String(format: "%02X", $0) }.joined(separator: " ")
        log("  ↩ [\(channel)] \(hex)")
    }
    ble.start(onReady: {
        log("Starting LED cycle — values loop every 2s until stopped.")
        var index = 0
        let timer = Timer(timeInterval: 2.0, repeats: true) { _ in
            let candidate = candidates[index % candidates.count]
            log("→ \(candidate.0)  (inputs so far: \(reportCount))")
            ble.send(candidate.1)
            index += 1
        }
        RunLoop.current.add(timer, forMode: .default)
    }, onReport: { _ in reportCount += 1 })
    CFRunLoopRun()

case "learn":
    if !HIDMonitor.devicePresent() {
        log("No enabled controller found — running `enable` first...")
        do { _ = try USBEnabler().enable() } catch { fail("\(error)") }
        Thread.sleep(forTimeInterval: 1.0)
    }
    LearnWizard(wide: arguments.contains("--wide")).run()

case "daemon":
    DeviceWatcher().run()

case "rumble":
    let seconds = arguments.compactMap { Double($0) }.first ?? 1.5
    Rumble.test(seconds: seconds)

case "steam":
    SteamLauncher.launch()

case "status":
    if let found = USBEnabler().findDevice() {
        log("USB: \(found.productID.name) connected (vendor interface visible).")
    } else {
        log("USB: no Switch 2 controller found.")
    }
    if !HIDMonitor.devicePresent() {
        log("HID: no controller HID device present.")
    } else if HIDMonitor.receivesReports(timeout: 1.5) {
        log("HID: controller is enabled and streaming input ✓")
    } else {
        log("HID: device present but silent — run `procon2 enable`.")
    }

case "padtest":
    // Inject synthetic input into the virtual pad (no controller needed) and
    // confirm the system delivers it back as HID input reports.
    let pad = VirtualPadClient()
    do { try pad.connect() } catch { fail("\(error)") }
    print("Virtual pad: \(pad.identity.name)")
    pad.startCountingInputReports()
    var encoder = DualSense.Encoder()
    var statuses: [IOReturn: Int] = [:]
    var sent = 0
    let timer = Timer(timeInterval: 0.02, repeats: true) { _ in
        let pressed = (sent / 25) % 2 == 0
        let report = encoder.report(buttons: pressed ? [.b] : [], left: (pressed ? 255 : 128, 128),
                                    right: (128, 128), motion: nil, batteryLevel: 8)
        statuses[pad.postInputReportStatus(report), default: 0] += 1
        sent += 1
    }
    RunLoop.current.add(timer, forMode: .default)
    RunLoop.current.run(until: Date().addingTimeInterval(3.0))
    timer.invalidate()
    print("sent \(sent) reports; SetReport results:",
          statuses.map { "0x\(String(UInt32(bitPattern: $0.key), radix: 16)) x\($0.value)" }.joined(separator: ", "))
    print("input reports received back: \(pad.inputReportsSeen)")
    print("last:", pad.lastInputReport.map { String(format: "%02x", $0) }.joined(separator: " "))

case "padcount":
    // Ask the driver for N virtual pads (1...4) and report which exist.
    let pad = VirtualPadClient()
    do { try pad.connect() } catch { fail("\(error)") }
    if let count = arguments.dropFirst().compactMap({ Int($0) }).first {
        print("request \(count) pads:", pad.requestPadCount(count) ? "accepted" : "REFUSED (driver older than build 6?)")
        Thread.sleep(forTimeInterval: 1.5)
    }
    for slot in 0..<4 {
        let probe = VirtualPadClient()
        let present = (try? probe.connect(slot: slot)) != nil
        print("slot \(slot) (\(VirtualPadClient.serial(slot: slot))):", present ? "present" : "absent")
        probe.disconnect()
    }

case "padwatch":
    // Watch what the virtual pad is reporting to the system right now
    // (for example while `procon2 bridge` runs in another terminal).
    let pad = VirtualPadClient()
    do { try pad.connect() } catch { fail("\(error)") }
    pad.startCountingInputReports()
    let seconds = arguments.compactMap { Double($0) }.first ?? 3.0
    var distinct: [String] = []
    let sampler = Timer(timeInterval: 0.05, repeats: true) { _ in
        // Bytes 1...10: sticks, triggers, counter, buttons. Skip the counter.
        guard pad.lastInputReport.count >= 11 else { return }
        var key = Array(pad.lastInputReport[1...10]); key[6] = 0
        let text = key.map { String(format: "%02x", $0) }.joined(separator: " ")
        if distinct.last != text && distinct.count < 12 { distinct.append(text) }
    }
    RunLoop.current.add(sampler, forMode: .default)
    RunLoop.current.run(until: Date().addingTimeInterval(seconds))
    print("\(pad.inputReportsSeen) input reports in \(seconds)s")
    print("states seen (LX LY RX RY L2 R2 -- b0 b1 b2):")
    distinct.forEach { print("  " + $0) }
    if pad.lastInputReport.count >= 54 {
        let r = pad.lastInputReport
        func s16(_ o: Int) -> Int { Int(Int16(bitPattern: UInt16(r[o]) | UInt16(r[o + 1]) << 8)) }
        print("gyro  x/y/z: \(s16(16)) \(s16(18)) \(s16(20))")
        print("accel x/y/z: \(s16(22)) \(s16(24)) \(s16(26))   (8192 = 1 g)")
        print("battery byte: 0x\(String(r[53], radix: 16))")
    }

case "gui":
    ProCon2App.main()

case "selftest":
    // Deterministic dump of the DualSense translation, for checking the
    // encoders without hardware.
    func hex(_ bytes: [UInt8]) -> String { bytes.map { String(format: "%02x", $0) }.joined() }
    print("rumble", hex(DualSense.switch2RumbleFrame(low: 255, high: 128, sequence: 3)))
    print("rumble0", hex(DualSense.switch2RumbleFrame(low: 0, high: 0, sequence: 0)))
    print("outrep", DualSense.rumble(fromOutputReport: [0x02, 0x03, 0x00, 0x40, 0xC0]).map { "\($0.low),\($0.high)" } ?? "nil",
          DualSense.rumble(fromOutputReport: [0x02, 0x00, 0x04, 0x40, 0xC0]).map { "\($0.low),\($0.high)" } ?? "nil")
    var cal = FlashCalibration()
    var reply = [UInt8](repeating: 0, count: 80)
    reply[0] = 0x02; reply[1] = 0x01; reply[2] = 0x01; reply[3] = 0x01; reply[8] = 0x40
    reply[12] = 0x80; reply[13] = 0x30; reply[14] = 0x01
    // neutral (2000, 2100), max (1500, 1600), min (1400, 1700)
    let packed: [UInt8] = [0xD0, 0x47, 0x83, 0xDC, 0x05, 0x64, 0x78, 0x45, 0x6A]
    for (i, b) in packed.enumerated() { reply[16 + 0x28 + i] = b }
    print("cal", cal.ingest(response: reply).map { String($0.rawValue, radix: 16) } ?? "nil",
          cal.left.x.neutral, cal.left.x.max, cal.left.x.min, cal.left.y.neutral, cal.left.y.max, cal.left.y.min)
    print("stick", cal.left.x.byte(2000, inverted: false), cal.left.x.byte(3500, inverted: false),
          cal.left.x.byte(600, inverted: false), cal.left.x.byte(2750, inverted: false),
          cal.left.y.byte(3700, inverted: true), cal.left.y.byte(400, inverted: true),
          cal.right.x.byte(2048, inverted: false), cal.right.x.byte(4095, inverted: false))
    var ble = [UInt8](repeating: 0, count: 63)
    ble[0x1F] = 0x04; ble[0x20] = 0x0F // 3844 mV
    ble[0x2A] = 1
    let imu: [Int16] = [100, -200, 4096, 10, -20, 30]
    for (i, v) in imu.enumerated() {
        let u = UInt16(bitPattern: v)
        ble[0x30 + i * 2] = UInt8(u & 0xFF); ble[0x31 + i * 2] = UInt8(u >> 8)
    }
    let motion = BLEController.motion(bleData: ble)
    print("battery", BLEController.batteryMillivolts(bleData: ble) ?? -1)
    var testMap = ButtonRemap()
    try? testMap.add(spec: "GL=LStick,GR=none,A=B,B=A,C=L&R")
    print("remap", testMap.apply([.gl, .gr, .a, .x]).pressedNames.joined(separator: " "), "|",
          testMap.apply([.a, .b, .c]).pressedNames.joined(separator: " "), "|", testMap.summary)
    var encoder = DualSense.Encoder()
    var report = encoder.report(buttons: [.a, .dpadUp, .dpadRight, .zl, .home, .gl, .minus],
                                left: (10, 20), right: (30, 40), motion: motion, batteryLevel: 6)
    for i in 28..<32 { report[i] = 0 } // timestamp varies
    print("report", hex(report))

case "help", "--help", "-h":
    print(usage)

default:
    print(usage)
    fail("unknown command: \(command)")
}
