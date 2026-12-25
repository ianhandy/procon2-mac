import Foundation

/// Encoding for the virtual DualSense identity: the bridge translates the
/// Switch 2 controller's BLE input into DualSense USB input reports (ID 0x01)
/// and DualSense effects reports (ID 0x02) back into Switch 2 HD rumble.
/// Layout references: SDL's SDL_hidapi_ps5.c and the Linux hid-playstation
/// driver.
enum DualSense {
    static let vendorID = 0x054C
    static let productID = 0x0CE6

    /// Raw IMU sample in the Switch 2 controller's own axes and units
    /// (accel 4096 LSB per g, gyro about 16.43 LSB per deg/s).
    struct Motion {
        var accel: (x: Int, y: Int, z: Int)
        var gyro: (x: Int, y: Int, z: Int)
    }

    struct Encoder {
        private var counter: UInt8 = 0
        private var sequence: UInt32 = 0

        /// Build one 64-byte input report (report ID included).
        /// Sticks are already calibrated to 0...255 with 128 at rest and
        /// Y growing downward, as the DualSense reports them.
        mutating func report(buttons: SW2Buttons,
                             left: (x: UInt8, y: UInt8),
                             right: (x: UInt8, y: UInt8),
                             motion: Motion?,
                             batteryLevel: UInt8,
                             charging: Bool = false) -> [UInt8] {
            var buf = [UInt8](repeating: 0, count: 64)
            buf[0] = 0x01
            buf[1] = left.x
            buf[2] = left.y
            buf[3] = right.x
            buf[4] = right.y
            buf[5] = buttons.contains(.zl) ? 0xFF : 0x00 // L2 (digital on the Pro 2)
            buf[6] = buttons.contains(.zr) ? 0xFF : 0x00 // R2
            buf[7] = counter
            counter &+= 1

            // Positional face-button mapping: Nintendo B (bottom) is Cross,
            // A (right) is Circle, Y (left) is Square, X (top) is Triangle.
            var b0 = hat(buttons)
            if buttons.contains(.y) { b0 |= 0x10 }
            if buttons.contains(.b) { b0 |= 0x20 }
            if buttons.contains(.a) { b0 |= 0x40 }
            if buttons.contains(.x) { b0 |= 0x80 }
            buf[8] = b0

            var b1: UInt8 = 0
            if buttons.contains(.l) { b1 |= 0x01 }
            if buttons.contains(.r) { b1 |= 0x02 }
            if buttons.contains(.zl) { b1 |= 0x04 }
            if buttons.contains(.zr) { b1 |= 0x08 }
            if buttons.contains(.minus) { b1 |= 0x10 }  // Create
            if buttons.contains(.plus) { b1 |= 0x20 }   // Options
            if buttons.contains(.lStick) { b1 |= 0x40 }
            if buttons.contains(.rStick) { b1 |= 0x80 }
            buf[9] = b1

            var b2: UInt8 = 0
            if buttons.contains(.home) { b2 |= 0x01 }    // PS
            if buttons.contains(.capture) { b2 |= 0x02 } // touchpad click
            if buttons.contains(.c) { b2 |= 0x04 }       // mute
            // GL/GR land on the DualSense Edge paddle bits. Hosts that only
            // know the standard DualSense ignore them.
            if buttons.contains(.gl) { b2 |= 0x40 }
            if buttons.contains(.gr) { b2 |= 0x80 }
            buf[10] = b2

            withUnsafeBytes(of: sequence.littleEndian) { raw in
                for i in 0..<4 { buf[12 + i] = raw[i] }
            }
            sequence &+= 1

            if let m = motion {
                // Switch 2 axes to DualSense axes (X right, Y up, Z toward
                // the player), per SDL's Switch 2 driver: (x, z, -y).
                put16(&buf, 16, m.gyro.x)
                put16(&buf, 18, m.gyro.z)
                put16(&buf, 20, -m.gyro.y)
                // 4096 LSB/g on the Switch 2, 8192 LSB/g on the DualSense.
                put16(&buf, 22, m.accel.x * 2)
                put16(&buf, 24, m.accel.z * 2)
                put16(&buf, 26, -m.accel.y * 2)
            } else {
                put16(&buf, 24, 8192) // resting flat: 1 g on the up axis
            }

            // Sensor timestamp in units of 1/3 microsecond.
            let ticks = UInt32(truncatingIfNeeded: DispatchTime.now().uptimeNanoseconds / 1000 * 3)
            withUnsafeBytes(of: ticks.littleEndian) { raw in
                for i in 0..<4 { buf[28 + i] = raw[i] }
            }

            buf[33] = 0x80 // touch point 1: not touching
            buf[37] = 0x80 // touch point 2: not touching
            // Low nibble level 0...10; high nibble 0 = discharging, 1 = charging.
            buf[53] = min(batteryLevel, 10) | (charging ? 0x10 : 0x00)
            buf[54] = 0x08                   // connected over USB
            return buf
        }

        private func hat(_ buttons: SW2Buttons) -> UInt8 {
            let up = buttons.contains(.dpadUp), down = buttons.contains(.dpadDown)
            let left = buttons.contains(.dpadLeft), right = buttons.contains(.dpadRight)
            if (up && down) || (left && right) { return 8 }
            if up && right { return 1 }
            if right && down { return 3 }
            if down && left { return 5 }
            if left && up { return 7 }
            if up { return 0 }
            if right { return 2 }
            if down { return 4 }
            if left { return 6 }
            return 8
        }

        private func put16(_ buf: inout [UInt8], _ offset: Int, _ value: Int) {
            let v = UInt16(bitPattern: Int16(clamping: value))
            buf[offset] = UInt8(v & 0xFF)
            buf[offset + 1] = UInt8(v >> 8)
        }
    }

    /// Motor levels from a DualSense effects report (ID 0x02), or nil when
    /// the report does not touch rumble (LED-only updates and the like).
    static func rumble(fromOutputReport data: [UInt8]) -> (low: UInt8, high: UInt8)? {
        guard data.count >= 5, data[0] == 0x02 else { return nil }
        // Flag bits 0/1 of byte 1 mark the motor fields as valid.
        guard data[1] & 0x03 != 0 else { return nil }
        return (low: data[4], high: data[3]) // [3] right/high-frequency, [4] left/low-frequency
    }

    /// Switch 2 BLE rumble frame for the given DualSense motor levels.
    /// Packing follows SDL's EncodeHDRumble: fixed high/low carrier
    /// frequencies with 10-bit amplitudes, amplitude capped like SDL does to
    /// protect the actuators.
    static func switch2RumbleFrame(low: UInt8, high: UInt8, sequence: UInt8) -> [UInt8] {
        let maxAmp = 29000
        let highFreq = 0x187, lowFreq = 0x112
        let highAmp = Int(high) * maxAmp / 255
        let lowAmp = Int(low) * maxAmp / 255

        var op = [UInt8](repeating: 0, count: 5)
        op[0] = UInt8(highFreq & 0xFF)
        op[1] = UInt8(((highAmp >> 4) & 0xFC) | ((highFreq >> 8) & 0x03))
        op[2] = UInt8(((highAmp >> 12) | (lowFreq << 4)) & 0xFF)
        op[3] = UInt8((lowAmp & 0xC0) | ((lowFreq >> 4) & 0x3F))
        op[4] = UInt8((lowAmp >> 8) & 0xFF)

        // BLE output report 0x02: [0]=0, left LRA at [1..16], right at [17..32].
        var frame = [UInt8](repeating: 0, count: 42)
        let state = 0x50 | (sequence & 0x0F)
        for base in [1, 17] {
            frame[base] = state
            for i in 0..<5 { frame[base + 1 + i] = op[i] }
        }
        return frame
    }
}
