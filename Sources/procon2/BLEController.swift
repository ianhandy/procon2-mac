import Foundation
import CoreBluetooth

/// Bluetooth LE client for Switch 2 controllers. The controller advertises a
/// custom Nintendo GATT service; input arrives as notifications, commands go
/// to the writable characteristic. (Protocol: Nohzockt/Switch2-Controllers.)
final class BLEController: NSObject {
    static let nintendoService = CBUUID(string: "AB7DE9BE-89FE-49AD-828F-118F09DF7FD0")
    // Channel mapping from BlueRetro's ATT handles (sw2.h), aligned with the
    // controller's characteristic declaration order:
    //   0x000A input reports   → AB7DE9BE-…-7FD2   (notify)
    //   0x0012 rumble OUT      → CC483F51-…-B05    (write-no-rsp)
    //   0x0014 command channel → 649D4AC9-…-F005   (write-no-rsp)
    //   0x0016 rumble+command  → 3DACBC7E-…-B379   (write-no-rsp)
    //   0x001A command ACKs    → C765A961-…-836A   (notify)
    static let inputCharUUID = CBUUID(string: "AB7DE9BE-89FE-49AD-828F-118F09DF7FD2")
    static let rumbleCharUUID = CBUUID(string: "CC483F51-9258-427D-A939-630C31F72B05")
    static let commandChar = CBUUID(string: "649D4AC9-8EB7-4E6C-AF44-1EA54FE5F005")
    static let rumbleCmdCharUUID = CBUUID(string: "3DACBC7E-6955-40B5-8EAF-6F9809E8B379")
    static let ackCharUUID = CBUUID(string: "C765A961-D9D8-4D36-A20A-5315B111836A")
    //   0x000E Pro Controller 2 input report 0x09 → 7492866C-…-C0F8 (notify)
    static let proInputCharUUID = CBUUID(string: "7492866C-EC3E-4619-8258-32755FFCC0F8")

    private var central: CBCentralManager!
    private var peripheral: CBPeripheral?
    private var inputChar: CBCharacteristic?
    private var outputChar: CBCharacteristic?
    private var rumbleChar: CBCharacteristic?
    private var onReport: (([UInt8]) -> Void)?
    private var onReady: (() -> Void)?
    /// Called with frames from any non-input notify characteristic (ACKs etc.),
    /// tagged with a short UUID prefix so channels can be told apart.
    var onCommandResponse: ((String, [UInt8]) -> Void)?
    /// Called with the controller-specific input report (0x09 on the Pro
    /// Controller 2). When unset, those frames go to onCommandResponse.
    var onProReport: (([UInt8]) -> Void)?
    /// The controller streams input on only one report characteristic at a
    /// time, and prefers its own report (0x09) once that one is subscribed.
    /// Set this to false before start() to subscribe to the common report
    /// (0x05) alone, which is the format that carries decodable IMU data.
    var subscribeToProReport = true
    private var proChar: CBCharacteristic?

    /// Stable identifier of the connected controller on this Mac.
    var connectedIdentifier: String? { peripheral?.identifier.uuidString }

    /// Called instead of exiting when Bluetooth cannot be used (GUI use).
    var onFatal: ((String) -> Void)?
    private var stopped = false

    /// Stop scanning, drop the link and do not reconnect.
    func stop() {
        stopped = true
        guard let central else { return }
        if central.state == .poweredOn { central.stopScan() }
        if let peripheral { central.cancelPeripheralConnection(peripheral) }
    }

    /// Late opt-in to the controller-specific report stream.
    func enableProReportNotifications() {
        guard let peripheral, let proChar else { return }
        peripheral.setNotifyValue(true, for: proChar)
    }

    /// One-shot read of the controller-specific report (for the battery
    /// byte); the value arrives through onProReport.
    func readProReport() {
        guard let peripheral, let proChar else { return }
        peripheral.readValue(for: proChar)
    }

    /// Called when the controller drops the link (before rescanning starts).
    var onDisconnect: (() -> Void)?

    /// BLE input notification layout (differs from USB!):
    ///   [4..7]  button field, little-endian u32, BLE bit order
    ///   [10..15] sticks, packed 12-bit
    /// BLE button bits: 0=Y 1=X 2=B 3=A 6=R 7=ZR 8=− 9=+ 10=RStick 11=LStick
    ///   12=Home 13=Capture 14=C 16=Down 17=Up 18=Right 19=Left 22=L 23=ZL 24=GR 25=GL
    static func translate(bleData data: [UInt8]) -> InputReport? {
        guard data.count >= 16 else { return nil }
        let bits = UInt32(data[4]) | UInt32(data[5]) << 8 | UInt32(data[6]) << 16 | UInt32(data[7]) << 24

        // Map BLE bit positions onto the USB SW2Buttons flags so the rest of
        // the pipeline (display, virtual device) speaks one language.
        let pairs: [(Int, SW2Buttons)] = [
            (0, .y), (1, .x), (2, .b), (3, .a), (6, .r), (7, .zr),
            (8, .minus), (9, .plus), (10, .rStick), (11, .lStick),
            (12, .home), (13, .capture), (14, .c),
            (16, .dpadDown), (17, .dpadUp), (18, .dpadRight), (19, .dpadLeft),
            (22, .l), (23, .zl), (24, .gr), (25, .gl),
        ]
        var buttons = SW2Buttons()
        for (bit, flag) in pairs where bits & (1 << UInt32(bit)) != 0 {
            buttons.insert(flag)
        }

        let lx = Int(data[10]) | (Int(data[11] & 0x0F) << 8)
        let ly = Int(data[11] >> 4) | (Int(data[12]) << 4)
        let rx = Int(data[13]) | (Int(data[14] & 0x0F) << 8)
        let ry = Int(data[14] >> 4) | (Int(data[15]) << 4)

        return InputReport(buttons: buttons, leftStick: (lx, ly), rightStick: (rx, ry), raw: data)
    }

    /// IMU sample from the common input report (motion block at 0x2A:
    /// timestamp u32, temperature i16, accel xyz i16, gyro xyz i16). Present
    /// only after the IMU feature bit is enabled; nil until then.
    static func motion(bleData data: [UInt8]) -> DualSense.Motion? {
        guard data.count >= 0x3C else { return nil }
        let timestamp = UInt32(data[0x2A]) | UInt32(data[0x2B]) << 8
            | UInt32(data[0x2C]) << 16 | UInt32(data[0x2D]) << 24
        func s16(_ o: Int) -> Int { Int(Int16(bitPattern: UInt16(data[o]) | UInt16(data[o + 1]) << 8)) }
        let motion = DualSense.Motion(accel: (s16(0x30), s16(0x32), s16(0x34)),
                                      gyro: (s16(0x36), s16(0x38), s16(0x3A)))
        // Some units leave the timestamp at zero, so also accept any nonzero
        // accelerometer reading (gravity makes a live sensor nonzero).
        let live = timestamp != 0 || motion.accel.x != 0 || motion.accel.y != 0 || motion.accel.z != 0
        return live ? motion : nil
    }

    /// Battery voltage in millivolts from the common input report, or nil
    /// when the field is absent.
    static func batteryMillivolts(bleData data: [UInt8]) -> Int? {
        guard data.count >= 0x21 else { return nil }
        let mv = Int(data[0x1F]) | Int(data[0x20]) << 8
        return mv > 0 ? mv : nil
    }

    /// Select-input-report command (0x03/0x0A) asking for the common report
    /// 0x05, the one whose IMU block has a documented layout. The controller
    /// defaults to its own report (0x09) on power-up.
    static let selectCommonReportCommand: [UInt8] =
        [0x03, 0x91, 0x01, 0x0A, 0x00, 0x04, 0x00, 0x00, 0x05, 0x00, 0x00, 0x00]

    /// Battery from the Pro report's power byte: bit 0 external power,
    /// bit 1 charging, bits 2...5 level 0...9.
    static func power(proData data: [UInt8]) -> (level: Int, charging: Bool)? {
        guard data.count >= 2 else { return nil }
        return (Int((data[1] >> 2) & 0x0F), data[1] & 0x02 != 0)
    }

    /// Feature-select commands (0x0C) that turn on IMU data in the input
    /// report: set the feature mask, then enable buttons, sticks, IMU and
    /// rumble (0x27), the same mask the console and SDL use.
    static let enableIMUCommands: [[UInt8]] = [
        [0x0C, 0x91, 0x01, 0x02, 0x00, 0x04, 0x00, 0x00, 0x27, 0x00, 0x00, 0x00],
        [0x0C, 0x91, 0x01, 0x04, 0x00, 0x04, 0x00, 0x00, 0x27, 0x00, 0x00, 0x00],
    ]

    func start(onReady: (() -> Void)? = nil, onReport: @escaping ([UInt8]) -> Void) {
        self.onReport = onReport
        self.onReady = onReady
        central = CBCentralManager(delegate: self, queue: nil)
    }

    /// Send a command to the controller's command channel.
    func send(_ bytes: [UInt8]) {
        guard let peripheral, let outputChar else { return }
        let type: CBCharacteristicWriteType =
            outputChar.properties.contains(.writeWithoutResponse) ? .withoutResponse : .withResponse
        peripheral.writeValue(Data(bytes), for: outputChar, type: type)
    }

    /// Send a rumble output frame (LRA ops) to the rumble channel.
    func sendRumble(_ bytes: [UInt8]) {
        guard let peripheral, let rumbleChar else { return }
        peripheral.writeValue(Data(bytes), for: rumbleChar, type: .withoutResponse)
    }
}

extension BLEController: CBCentralManagerDelegate, CBPeripheralDelegate {
    func centralManagerDidUpdateState(_ central: CBCentralManager) {
        switch central.state {
        case .poweredOn:
            guard !stopped else { return }
            log("Bluetooth is on — scanning for the controller...")
            log("(Put it in pairing mode: hold the small sync button on top until the LEDs sweep.)")
            central.scanForPeripherals(withServices: nil, options: nil)
        case .unauthorized:
            let message = "Bluetooth permission denied. Allow it in System Settings → Privacy & Security → Bluetooth."
            if let onFatal { onFatal(message) } else { fail(message) }
        case .poweredOff:
            log("Bluetooth is OFF — turn it on in Control Center; scan will start automatically.")
        default:
            break
        }
    }

    func centralManager(_ central: CBCentralManager, didDiscover peripheral: CBPeripheral,
                        advertisementData: [String: Any], rssi RSSI: NSNumber) {
        let name = (advertisementData[CBAdvertisementDataLocalNameKey] as? String)
            ?? peripheral.name ?? ""
        var isController = ["pro controller", "joy-con", "nintendo"].contains { name.lowercased().contains($0) }

        if !isController,
           let mfg = advertisementData[CBAdvertisementDataManufacturerDataKey] as? Data,
           mfg.count >= 6, mfg[4] == 0x03, mfg[5] == 0x7E {
            isController = true // Nintendo vendor signature in manufacturer data
        }
        guard isController else { return }

        log("Found: \(name.isEmpty ? "Nintendo controller" : name) (RSSI \(RSSI))")
        central.stopScan()
        self.peripheral = peripheral
        peripheral.delegate = self
        central.connect(peripheral, options: nil)
    }

    func centralManager(_ central: CBCentralManager, didConnect peripheral: CBPeripheral) {
        log("Connected — discovering services...")
        peripheral.discoverServices([Self.nintendoService])
    }

    func centralManager(_ central: CBCentralManager, didDisconnectPeripheral peripheral: CBPeripheral,
                        error: Error?) {
        log("Controller disconnected" + (error.map { " (\($0.localizedDescription))" } ?? "") + " — rescanning...")
        inputChar = nil
        outputChar = nil
        rumbleChar = nil
        proChar = nil
        onDisconnect?()
        guard !stopped else { return }
        central.scanForPeripherals(withServices: nil, options: nil)
    }

    func centralManager(_ central: CBCentralManager, didFailToConnect peripheral: CBPeripheral, error: Error?) {
        log("Connect failed (\(error?.localizedDescription ?? "unknown")) — rescanning...")
        guard !stopped else { return }
        central.scanForPeripherals(withServices: nil, options: nil)
    }

    func peripheral(_ peripheral: CBPeripheral, didDiscoverServices error: Error?) {
        guard let service = peripheral.services?.first(where: { $0.uuid == Self.nintendoService }) else {
            log("Nintendo service not found; got: \(peripheral.services?.map(\.uuid.uuidString) ?? [])")
            return
        }
        peripheral.discoverCharacteristics(nil, for: service)
    }

    func peripheral(_ peripheral: CBPeripheral, didDiscoverCharacteristicsFor service: CBService,
                    error: Error?) {
        let chars = service.characteristics ?? []
        for char in chars {
            let props = [
                char.properties.contains(.notify) ? "notify" : nil,
                char.properties.contains(.write) ? "write" : nil,
                char.properties.contains(.writeWithoutResponse) ? "write-no-rsp" : nil,
                char.properties.contains(.read) ? "read" : nil,
            ].compactMap { $0 }.joined(separator: ",")
            log("  characteristic \(char.uuid.uuidString) [\(props)]")
        }

        inputChar = chars.first { $0.uuid == Self.inputCharUUID }
            ?? chars.first { $0.properties.contains(.notify) }
        outputChar = chars.first { $0.uuid == Self.commandChar }
        rumbleChar = chars.first { $0.uuid == Self.rumbleCharUUID }

        guard let inputChar else {
            log("No notify characteristic found in the Nintendo service.")
            return
        }
        proChar = chars.first { $0.uuid == Self.proInputCharUUID }
        // Subscribe to everything that can notify (ACKs included), except
        // the controller-specific report when the caller opted out.
        for char in chars where char.properties.contains(.notify) {
            if char.uuid == Self.proInputCharUUID && !subscribeToProReport { continue }
            peripheral.setNotifyValue(true, for: char)
        }
        if let outputChar {
            log("Command channel: \(outputChar.uuid.uuidString)")
        }
        log("Subscribed to input — wireless link is up.")
        onReady?()
    }

    func peripheral(_ peripheral: CBPeripheral, didUpdateValueFor characteristic: CBCharacteristic,
                    error: Error?) {
        guard let data = characteristic.value else { return }
        if characteristic == inputChar {
            onReport?([UInt8](data))
        } else if characteristic.uuid == Self.proInputCharUUID, let onProReport {
            onProReport([UInt8](data))
        } else {
            onCommandResponse?(String(characteristic.uuid.uuidString.prefix(8)), [UInt8](data))
        }
    }
}
