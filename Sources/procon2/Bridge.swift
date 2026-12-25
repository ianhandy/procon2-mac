import Foundation

/// The wireless bridge: BLE input from the controller → virtual gamepad
/// provided by the VirtualProCon2 driver extension → games. Rumble flows the
/// other way. Runs as a normal user process.
enum Bridge {
    static func run(ledBits: UInt8 = 0x01, imu: Bool = true, remap: ButtonRemap = ButtonRemap(),
                    debug: Bool = false) {
        let pad = VirtualPadClient()
        do {
            try pad.connect()
        } catch {
            fail("\(error)")
        }
        log("Connected to the virtual gamepad. Apps now see a '\(pad.identity.name)'.")
        if !remap.isEmpty {
            log("Button remap: \(remap.summary)")
        }

        // The driver's identity decides the report format the bridge speaks.
        switch pad.identity {
        case .dualSense:
            runDualSense(pad: pad, ledBits: ledBits, imu: imu, remap: remap, debug: debug)
        case .proController2:
            runProCon2(pad: pad, ledBits: ledBits, remap: remap)
        }
    }

    /// Original mode: re-encode BLE input as the wired Pro Controller 2 report.
    private static func runProCon2(pad: VirtualPadClient, ledBits: UInt8, remap: ButtonRemap) {
        let ble = BLEController()
        var frameCounter: UInt8 = 0
        var lastRumbleActivity: Date?
        var idleTid: UInt8 = 0

        // HD rumble passthrough: the game's USB haptic frames (5-byte LRA ops
        // per actuator) are re-wrapped into the BLE output frame verbatim.
        pad.onRumble = { data in
            guard data.count >= 7, data[0] == 0x02, (data[1] & 0xF0) == 0x50 else { return }
            ble.sendRumble(bleRumbleFrame(fromUSB: data))
            let leftActive = data[2..<min(7, data.count)].contains { $0 != 0 }
            let rightActive = data.count >= 23 && data[18..<23].contains { $0 != 0 }
            lastRumbleActivity = (leftActive || rightActive) ? Date() : nil
        }
        let rumbleTimer = Timer(timeInterval: 0.008, repeats: true) { _ in pad.pollRumble() }
        RunLoop.current.add(rumbleTimer, forMode: .default)

        // Safety: if a game stops sending frames mid-buzz (crash, focus loss),
        // park the actuators with an idle frame.
        let idleTimer = Timer(timeInterval: 0.15, repeats: true) { _ in
            guard let last = lastRumbleActivity, Date().timeIntervalSince(last) > 0.15 else { return }
            lastRumbleActivity = nil
            var idle = [UInt8](repeating: 0, count: 42)
            idle[1] = 0x50 | (idleTid & 0x0F)
            idle[17] = 0x50 | (idleTid & 0x0F)
            idleTid &+= 1
            // LRA idle op 0x1e100000 (little-endian) + hf_amp 0
            for base in [2, 18] { idle[base + 2] = 0x10; idle[base + 3] = 0x1e }
            ble.sendRumble(idle)
        }
        RunLoop.current.add(idleTimer, forMode: .default)

        ble.start(onReady: {
            // The 0x30 command's semantics on the 7FDF channel are not yet
            // understood (it changes LEDs *and* sleep behavior in unexpected
            // ways) — only send it when the user explicitly opts in.
            if ledBits != 0 {
                var attempts = 0
                let ledTimer = Timer(timeInterval: 1.0, repeats: true) { timer in
                    // SET_LED, BlueRetro format: cmd 0x09, req 0x91, int BLE 0x01, sub 0x07
                    ble.send([0x09, 0x91, 0x01, 0x07, 0x00, 0x08, 0x00, 0x00,
                              ledBits, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00])
                    attempts += 1
                    if attempts >= 5 { timer.invalidate() }
                }
                RunLoop.current.add(ledTimer, forMode: .default)
            }
            log("Bridge is live: wireless controller → virtual gamepad. Ctrl-C to stop.")
        }, onReport: { data in
            guard let report = BLEController.translate(bleData: data) else { return }

            // Re-encode as the wired controller's USB input report (ID 0x09).
            var buf = [UInt8](repeating: 0, count: 64)
            buf[0] = 0x09
            buf[1] = frameCounter
            frameCounter &+= 1
            buf[2] = 0x1F // constant observed on the wired controller

            let bits = remap.apply(report.buttons).rawValue
            buf[3] = UInt8(bits & 0xFF)
            buf[4] = UInt8((bits >> 8) & 0xFF)
            buf[5] = UInt8((bits >> 16) & 0xFF)

            pack12(report.leftStick.x, report.leftStick.y, into: &buf, at: 6)
            pack12(report.rightStick.x, report.rightStick.y, into: &buf, at: 9)

            pad.postInputReport(buf)
        })

        CFRunLoopRun()
    }

    /// Re-wrap a USB haptic output report (ID 0x02: state at [1], 5-byte LRA
    /// op at [2..6], right channel mirrored at [17]/[18..22]) into the BLE
    /// output frame (bt_hidp_sw2_out: zero + two 16-byte LRA channels + pad).
    private static func bleRumbleFrame(fromUSB usb: [UInt8]) -> [UInt8] {
        var out = [UInt8](repeating: 0, count: 42)
        if usb.count > 1 { out[1] = usb[1] }
        for i in 0..<5 where 2 + i < usb.count { out[2 + i] = usb[2 + i] }
        if usb.count > 17 { out[17] = usb[17] }
        for i in 0..<5 where 18 + i < usb.count { out[18 + i] = usb[18 + i] }
        return out
    }

    private static func pack12(_ x: Int, _ y: Int, into buf: inout [UInt8], at i: Int) {
        let cx = UInt16(clamping: x) & 0x0FFF
        let cy = UInt16(clamping: y) & 0x0FFF
        buf[i] = UInt8(cx & 0xFF)
        buf[i + 1] = UInt8((cx >> 8) | ((cy & 0x0F) << 4))
        buf[i + 2] = UInt8(cy >> 4)
    }
}
