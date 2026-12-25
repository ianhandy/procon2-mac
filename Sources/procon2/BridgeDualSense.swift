import Foundation

/// Wireless bridge for the DualSense identity: Switch 2 Pro Controller BLE
/// input (buttons, calibrated sticks, IMU, battery) is re-encoded as DualSense
/// USB input reports, and DualSense rumble is translated back into Switch 2
/// HD rumble frames.
///
/// The controller has two input report formats over BLE: its own report 0x09
/// and the common report 0x05. It streams only one, preferring 0x09 once that
/// characteristic is subscribed. Report 0x05 is the one with a documented IMU
/// layout (the packed 40-byte motion block in 0x09 is not decoded), so the
/// bridge subscribes to 0x05 alone and falls back to 0x09, without motion, if
/// 0x05 does not stream. The battery byte comes from occasional reads of 0x09.
extension Bridge {
    static func runDualSense(pad: VirtualPadClient, ledBits: UInt8, imu: Bool, remap: ButtonRemap,
                             debug: Bool = false) {
        func hex(_ bytes: [UInt8]) -> String { bytes.map { String(format: "%02x", $0) }.joined(separator: " ") }

        let ble = BLEController()
        ble.subscribeToProReport = false
        var commonTotal = 0
        var lastCommonTime = Date.distantPast
        var usingProStream = false
        var encoder = DualSense.Encoder()
        var calibration = FlashCalibration()

        // Latest controller state, from whichever report arrived last.
        var buttons = SW2Buttons()
        var left = (x: 2048, y: 2048)
        var right = (x: 2048, y: 2048)
        var batteryLevel: UInt8 = 10
        var charging = false
        var batteryKnown = false
        var motion: DualSense.Motion?
        var motionTime = Date.distantPast
        var sawMotion = false

        // Diagnostics
        var commonCount = 0, proCount = 0
        var lastCommon: [UInt8] = [], lastPro: [UInt8] = []

        func post() {
            let fresh = motion != nil && Date().timeIntervalSince(motionTime) < 0.25
            let buf = encoder.report(
                buttons: remap.apply(buttons),
                left: (calibration.left.x.byte(left.x, inverted: false),
                       calibration.left.y.byte(left.y, inverted: true)),
                right: (calibration.right.x.byte(right.x, inverted: false),
                        calibration.right.y.byte(right.y, inverted: true)),
                motion: fresh ? motion : nil,
                batteryLevel: batteryLevel,
                charging: charging
            )
            pad.postInputReport(buf)
        }

        // Rumble: the DualSense holds motor levels until told otherwise,
        // while the Switch 2 actuators need a steady stream of frames. Keep
        // the latest levels and stream while they are nonzero.
        var low: UInt8 = 0
        var high: UInt8 = 0
        var rumbleSequence: UInt8 = 0
        var stopFrames = 0

        pad.onRumble = { data in
            guard let levels = DualSense.rumble(fromOutputReport: data) else { return }
            if debug { log("[debug] rumble from host: low \(levels.low) high \(levels.high)") }
            if levels.low == 0 && levels.high == 0 && (low != 0 || high != 0) {
                stopFrames = 3
            }
            low = levels.low
            high = levels.high
        }
        let pollTimer = Timer(timeInterval: 0.008, repeats: true) { _ in pad.pollRumble() }
        RunLoop.current.add(pollTimer, forMode: .default)

        let streamTimer = Timer(timeInterval: 0.012, repeats: true) { _ in
            let active = low != 0 || high != 0
            guard active || stopFrames > 0 else { return }
            ble.sendRumble(DualSense.switch2RumbleFrame(low: low, high: high, sequence: rumbleSequence))
            rumbleSequence &+= 1
            if !active { stopFrames -= 1 }
        }
        RunLoop.current.add(streamTimer, forMode: .default)

        // Park the actuators on Ctrl-C so a held rumble never outlives the bridge.
        signal(SIGINT, SIG_IGN)
        let interrupt = DispatchSource.makeSignalSource(signal: SIGINT, queue: .main)
        interrupt.setEventHandler {
            for i in 0..<3 {
                ble.sendRumble(DualSense.switch2RumbleFrame(low: 0, high: 0, sequence: rumbleSequence &+ UInt8(i)))
            }
            log("\nBridge stopped.")
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) { exit(0) }
        }
        interrupt.resume()

        ble.onDisconnect = {
            low = 0
            high = 0
            stopFrames = 0
        }

        ble.onCommandResponse = { channel, data in
            if debug {
                log("[debug] response \(channel): \(hex(Array(data.prefix(24))))")
            }
            calibration.ingest(response: data)
        }

        // Controller-specific report 0x09: counter, power, 3 button bytes,
        // sticks. Same button/stick layout as the wired report payload.
        ble.onProReport = { data in
            proCount += 1
            lastPro = data
            if let power = BLEController.power(proData: data) {
                batteryLevel = UInt8((power.level * 10 + 4) / 9)
                charging = power.charging
                batteryKnown = true
            }
            // While the common report streams, this frame is only a battery
            // read; its input fields may be stale.
            guard Date().timeIntervalSince(lastCommonTime) > 0.5,
                  let report = InputReport.parse(payload: data) else { return }
            buttons = report.buttons
            left = report.leftStick
            right = report.rightStick
            post()
        }

        ble.start(onReady: {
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

            // Turn the IMU on first, then read calibration blocks one at a
            // time, with a second pass for any reply that got lost.
            if imu {
                for (i, command) in BLEController.enableIMUCommands.enumerated() {
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.2 + Double(i) * 0.25) {
                        ble.send(command)
                    }
                }
            }
            let blocks = FlashCalibration.Block.allCases
            for pass in 0..<2 {
                for (i, block) in blocks.enumerated() {
                    let delay = 0.9 + Double(pass) * 1.5 + Double(i) * 0.2
                    DispatchQueue.main.asyncAfter(deadline: .now() + delay) {
                        guard !calibration.loaded.contains(block.rawValue) else { return }
                        ble.send(FlashCalibration.readCommand(block))
                    }
                }
            }
            // If the common report is not streaming, fall back to the
            // controller's own report (buttons and sticks, no motion).
            DispatchQueue.main.asyncAfter(deadline: .now() + 2.5) {
                if Date().timeIntervalSince(lastCommonTime) > 0.5 {
                    usingProStream = true
                    log("Common report is not streaming; falling back to the Pro report (no motion).")
                    ble.enableProReportNotifications()
                }
            }
            // Battery: read the Pro report now and then for its power byte.
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { ble.readProReport() }
            let batteryTimer = Timer(timeInterval: 30.0, repeats: true) { _ in
                if !usingProStream { ble.readProReport() }
            }
            RunLoop.current.add(batteryTimer, forMode: .default)
            DispatchQueue.main.asyncAfter(deadline: .now() + 6.0) {
                let factory = calibration.loaded.contains(FlashCalibration.Block.factoryLeft.rawValue)
                    && calibration.loaded.contains(FlashCalibration.Block.factoryRight.rawValue)
                let user = calibration.userLeftLoaded || calibration.userRightLoaded
                let source = user ? "user calibration" : (factory ? "factory calibration" : "nominal values (flash read got no reply)")
                log("Sticks: \(source).")
                if imu {
                    log(sawMotion ? "Motion: gyro and accelerometer are streaming."
                                  : "Motion: not available in the report format the controller is sending.")
                    log("Input source: \(usingProStream ? "Pro report 0x09" : "common report 0x05").")
                } else {
                    log("Motion: off (--no-imu).")
                }
                log(batteryKnown ? "Battery: about \(Int(batteryLevel) * 10)%\(charging ? ", charging" : "")."
                                 : "Battery: unknown.")
            }
            let rateTimer = Timer(timeInterval: 1.0, repeats: true) { _ in
                if debug {
                    log("[debug] pro 0x09: \(proCount)/s \(hex(Array(lastPro.prefix(16))))")
                    log("[debug] common 0x05: \(commonCount)/s \(hex(Array(lastCommon.prefix(16)))) | motion \(hex(Array(lastCommon.dropFirst(0x2A).prefix(18))))")
                }
                proCount = 0
                commonCount = 0
            }
            RunLoop.current.add(rateTimer, forMode: .default)
            log("Bridge is live: wireless controller -> virtual DualSense. Ctrl-C to stop.")
        }, onReport: { data in
            // Common report 0x05.
            commonCount += 1
            commonTotal += 1
            lastCommonTime = Date()
            lastCommon = data
            guard let report = BLEController.translate(bleData: data) else { return }
            buttons = report.buttons
            left = report.leftStick
            right = report.rightStick

            if imu, var m = BLEController.motion(bleData: data) {
                m.gyro.x -= calibration.gyroBias.x
                m.gyro.y -= calibration.gyroBias.y
                m.gyro.z -= calibration.gyroBias.z
                motion = m
                motionTime = Date()
                if !sawMotion {
                    sawMotion = true
                    log("Motion: IMU data started streaming.")
                }
            }
            post()
        })

        CFRunLoopRun()
    }
}
