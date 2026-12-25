import Foundation

/// Factory/user calibration read from the controller's flash over BLE
/// (command 0x02 / subcommand 0x01, 0x40-byte blocks). Addresses and field
/// offsets follow SDL's Switch 2 driver and ndeadly's memory layout notes.
struct FlashCalibration {
    struct Axis {
        var neutral = 2048.0
        var max = 1650.0 // counts from neutral to full positive deflection
        var min = 1650.0 // counts from neutral to full negative deflection

        /// Map a raw 12-bit reading to 0...255 with 128 at rest.
        func byte(_ raw: Int, inverted: Bool) -> UInt8 {
            let offset = Double(raw) - neutral
            var norm = offset >= 0 ? offset / max : offset / min
            norm = Swift.max(-1.0, Swift.min(1.0, norm))
            if inverted { norm = -norm }
            return UInt8(clamping: Int((128.0 + norm * 127.0).rounded()))
        }
    }

    struct Stick {
        var x = Axis()
        var y = Axis()
    }

    enum Block: UInt32, CaseIterable {
        case gyroBias = 0x13040
        case factoryLeft = 0x13080
        case factoryRight = 0x130C0
        case userLeft = 0x1FC040
        case userRight = 0x1FC080
    }

    var left = Stick()
    var right = Stick()
    /// Gyro bias in raw LSB, Switch 2 axes.
    var gyroBias: (x: Int, y: Int, z: Int) = (0, 0, 0)
    private(set) var userLeftLoaded = false
    private(set) var userRightLoaded = false
    private(set) var loaded: Set<UInt32> = []

    /// BLE read-memory-block request for the given address.
    static func readCommand(_ block: Block) -> [UInt8] {
        let a = block.rawValue
        return [0x02, 0x91, 0x01, 0x01, 0x00, 0x08, 0x00, 0x00,
                0x00, 0x00, 0x00, 0x00,
                UInt8(a & 0xFF), UInt8((a >> 8) & 0xFF), UInt8((a >> 16) & 0xFF), UInt8((a >> 24) & 0xFF)]
    }

    /// Feed a frame from the command-response channel. Returns the block it
    /// carried when it was a read-memory reply we understand.
    @discardableResult
    mutating func ingest(response data: [UInt8]) -> Block? {
        // Header: [0]=0x02 cmd, [1]=0x01 response, [3]=0x01 subcommand.
        // Payload: [8]=length, [12..15]=address, [16..] 0x40 data bytes.
        guard data.count >= 16 + 0x40, data[0] == 0x02, data[1] == 0x01, data[3] == 0x01 else { return nil }
        let address = UInt32(data[12]) | UInt32(data[13]) << 8 | UInt32(data[14]) << 16 | UInt32(data[15]) << 24
        guard let block = Block(rawValue: address) else { return nil }
        let d = Array(data[16..<(16 + 0x40)])
        loaded.insert(address)

        switch block {
        case .gyroBias:
            // Three floats in rad/s at 4, 8, 12. Raw scale: 34.8 rad/s full range.
            let scale = 32767.0 / 34.8
            let b = [4, 8, 12].map { Double(Self.float(d, $0)) }
            if b.allSatisfy({ $0.isFinite && abs($0) < 1.0 }) {
                gyroBias = (Int((b[0] * scale).rounded()), Int((b[1] * scale).rounded()), Int((b[2] * scale).rounded()))
            }
        case .factoryLeft:
            if !userLeftLoaded, let s = Self.stick(d, at: 0x28) { left = s }
        case .factoryRight:
            if !userRightLoaded, let s = Self.stick(d, at: 0x28) { right = s }
        case .userLeft:
            if d[0] == 0xB2, d[1] == 0xA1, let s = Self.stick(d, at: 2) { left = s; userLeftLoaded = true }
        case .userRight:
            if d[0] == 0xB2, d[1] == 0xA1, let s = Self.stick(d, at: 2) { right = s; userRightLoaded = true }
        }
        return block
    }

    /// Nine bytes of packed 12-bit pairs: neutral x/y, max x/y, min x/y.
    private static func stick(_ d: [UInt8], at o: Int) -> Stick? {
        func pair(_ i: Int) -> (Int, Int) {
            (Int(d[i]) | (Int(d[i + 1] & 0x0F) << 8), Int(d[i + 1] >> 4) | (Int(d[i + 2]) << 4))
        }
        let (nx, ny) = pair(o), (maxX, maxY) = pair(o + 3), (minX, minY) = pair(o + 6)
        // Erased flash reads as 0xFFF; zero means unset.
        let values = [nx, ny, maxX, maxY, minX, minY]
        guard values.allSatisfy({ $0 > 0 && $0 < 0xFFF }) else { return nil }
        return Stick(x: Axis(neutral: Double(nx), max: Double(maxX), min: Double(minX)),
                     y: Axis(neutral: Double(ny), max: Double(maxY), min: Double(minY)))
    }

    private static func float(_ d: [UInt8], _ o: Int) -> Float {
        let bits = UInt32(d[o]) | UInt32(d[o + 1]) << 8 | UInt32(d[o + 2]) << 16 | UInt32(d[o + 3]) << 24
        return Float(bitPattern: bits)
    }
}
