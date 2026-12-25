import Foundation
import CoreBluetooth

/// One connected controller's GATT link: characteristics, writes, and the
/// notification streams. Created and owned by BLEHub.
final class ControllerLink: NSObject, CBPeripheralDelegate {
    let peripheral: CBPeripheral
    /// Stable identifier of this controller on this Mac.
    var identifier: String { peripheral.identifier.uuidString }

    /// Common input report 0x05.
    var onReport: (([UInt8]) -> Void)?
    /// Controller-specific report 0x09 (battery reads, fallback stream).
    var onProReport: (([UInt8]) -> Void)?
    /// Frames from the command-response channels, tagged with a UUID prefix.
    var onCommandResponse: ((String, [UInt8]) -> Void)?

    fileprivate var onReady: (() -> Void)?
    fileprivate var onFailed: (() -> Void)?

    private var inputChar: CBCharacteristic?
    private var commandChar: CBCharacteristic?
    private var rumbleChar: CBCharacteristic?
    private var proChar: CBCharacteristic?

    fileprivate init(peripheral: CBPeripheral) {
        self.peripheral = peripheral
        super.init()
        peripheral.delegate = self
    }

    fileprivate func discover() {
        peripheral.discoverServices([BLEController.nintendoService])
    }

    /// Send a command to the controller's command channel.
    func send(_ bytes: [UInt8]) {
        guard let commandChar else { return }
        let type: CBCharacteristicWriteType =
            commandChar.properties.contains(.writeWithoutResponse) ? .withoutResponse : .withResponse
        peripheral.writeValue(Data(bytes), for: commandChar, type: type)
    }

    /// Send a rumble output frame to the rumble channel.
    func sendRumble(_ bytes: [UInt8]) {
        guard let rumbleChar else { return }
        peripheral.writeValue(Data(bytes), for: rumbleChar, type: .withoutResponse)
    }

    /// One-shot read of the controller-specific report; arrives via onProReport.
    func readProReport() {
        guard let proChar else { return }
        peripheral.readValue(for: proChar)
    }

    /// Opt in to the controller-specific report stream. The controller then
    /// stops streaming the common report.
    func enableProReportNotifications() {
        guard let proChar else { return }
        peripheral.setNotifyValue(true, for: proChar)
    }

    func peripheral(_ peripheral: CBPeripheral, didDiscoverServices error: Error?) {
        guard let service = peripheral.services?.first(where: { $0.uuid == BLEController.nintendoService }) else {
            log("Nintendo service not found on the device; dropping it.")
            onFailed?()
            return
        }
        peripheral.discoverCharacteristics(nil, for: service)
    }

    func peripheral(_ peripheral: CBPeripheral, didDiscoverCharacteristicsFor service: CBService,
                    error: Error?) {
        let chars = service.characteristics ?? []
        inputChar = chars.first { $0.uuid == BLEController.inputCharUUID }
        commandChar = chars.first { $0.uuid == BLEController.commandChar }
        rumbleChar = chars.first { $0.uuid == BLEController.rumbleCharUUID }
        proChar = chars.first { $0.uuid == BLEController.proInputCharUUID }

        guard inputChar != nil, commandChar != nil else {
            log("The device is missing the input or command characteristic; dropping it.")
            onFailed?()
            return
        }
        // Subscribe to everything that can notify (ACKs included) except the
        // controller-specific report: once that one is subscribed the
        // controller stops streaming the common report, which is the format
        // with decodable motion data.
        for char in chars where char.properties.contains(.notify) && char.uuid != BLEController.proInputCharUUID {
            peripheral.setNotifyValue(true, for: char)
        }
        onReady?()
    }

    func peripheral(_ peripheral: CBPeripheral, didUpdateValueFor characteristic: CBCharacteristic,
                    error: Error?) {
        guard let data = characteristic.value else { return }
        if characteristic.uuid == BLEController.inputCharUUID {
            onReport?([UInt8](data))
        } else if characteristic.uuid == BLEController.proInputCharUUID {
            onProReport?([UInt8](data))
        } else {
            onCommandResponse?(String(characteristic.uuid.uuidString.prefix(8)), [UInt8](data))
        }
    }
}

/// Scans for Switch 2 Pro Controllers in pairing mode and keeps up to
/// `maxLinks` of them connected at once.
final class BLEHub: NSObject, CBCentralManagerDelegate {
    var onLinkReady: ((ControllerLink) -> Void)?
    var onLinkLost: ((ControllerLink) -> Void)?
    /// Called instead of exiting when Bluetooth cannot be used.
    var onFatal: ((String) -> Void)?
    var maxLinks = 4

    private var central: CBCentralManager!
    private var links: [UUID: ControllerLink] = [:] // connecting or connected
    private var ready: Set<UUID> = []
    private var skippedNotice: Set<UUID> = []
    private var stopped = false

    func start() {
        stopped = false
        central = CBCentralManager(delegate: self, queue: nil)
    }

    /// Stop scanning and drop every link without reconnecting.
    func stop() {
        stopped = true
        guard let central else { return }
        if central.state == .poweredOn { central.stopScan() }
        for link in links.values {
            central.cancelPeripheralConnection(link.peripheral)
        }
    }

    func disconnect(_ link: ControllerLink) {
        central?.cancelPeripheralConnection(link.peripheral)
    }

    private func scan() {
        guard !stopped, let central, central.state == .poweredOn else { return }
        central.stopScan()
        guard links.count < maxLinks else { return }
        central.scanForPeripherals(withServices: nil, options: nil)
    }

    func centralManagerDidUpdateState(_ central: CBCentralManager) {
        switch central.state {
        case .poweredOn:
            guard !stopped else { return }
            log("Bluetooth is on. Scanning for controllers.")
            log("(Put a controller in pairing mode: hold the small sync button on top until the LEDs sweep.)")
            scan()
        case .unauthorized:
            let message = "Bluetooth permission denied. Allow it in System Settings, Privacy & Security, Bluetooth."
            if let onFatal { onFatal(message) } else { fail(message) }
        case .poweredOff:
            log("Bluetooth is off. Turn it on in Control Center; scanning starts automatically.")
        default:
            break
        }
    }

    /// Advertisement check. Manufacturer data (after the 2-byte company ID):
    /// [4]=0x03, [5...6] vendor 0x057E, [7...8] product, [12...17] the host
    /// address the controller is trying to reach (all zero in pairing mode).
    private enum Candidate { case no, pairing, seekingConsole }

    private func classify(_ advertisementData: [String: Any]) -> Candidate {
        guard let mfg = advertisementData[CBAdvertisementDataManufacturerDataKey] as? Data,
              mfg.count >= 9, mfg[4] == 0x03, mfg[5] == 0x7E, mfg[6] == 0x05 else { return .no }
        let product = Int(mfg[7]) | Int(mfg[8]) << 8
        guard product == ProCon2.ProductID.proController2.rawValue else { return .no }
        if mfg.count >= 18, mfg[12..<18].contains(where: { $0 != 0 }) {
            return .seekingConsole
        }
        return .pairing
    }

    func centralManager(_ central: CBCentralManager, didDiscover peripheral: CBPeripheral,
                        advertisementData: [String: Any], rssi RSSI: NSNumber) {
        guard links[peripheral.identifier] == nil, links.count < maxLinks else { return }
        switch classify(advertisementData) {
        case .no:
            return
        case .seekingConsole:
            // Leave controllers alone while they are reconnecting to a console.
            if skippedNotice.insert(peripheral.identifier).inserted {
                log("Saw a Pro Controller 2 that is reconnecting to its console; hold its sync button to connect it here instead.")
            }
            return
        case .pairing:
            break
        }
        log("Found a Pro Controller 2 (RSSI \(RSSI)). Connecting.")
        let link = ControllerLink(peripheral: peripheral)
        links[peripheral.identifier] = link
        central.connect(peripheral, options: nil)
    }

    func centralManager(_ central: CBCentralManager, didConnect peripheral: CBPeripheral) {
        guard let link = links[peripheral.identifier] else { return }
        link.onReady = { [weak self, weak link] in
            guard let self, let link else { return }
            self.ready.insert(link.peripheral.identifier)
            self.onLinkReady?(link)
        }
        link.onFailed = { [weak self, weak link] in
            guard let self, let link else { return }
            self.central.cancelPeripheralConnection(link.peripheral)
        }
        link.discover()
        scan() // keep looking for more controllers, or stop when full
    }

    func centralManager(_ central: CBCentralManager, didDisconnectPeripheral peripheral: CBPeripheral,
                        error: Error?) {
        skippedNotice.remove(peripheral.identifier)
        if let link = links.removeValue(forKey: peripheral.identifier) {
            log("Controller disconnected" + (error.map { " (\($0.localizedDescription))" } ?? "") + ".")
            if ready.remove(peripheral.identifier) != nil {
                onLinkLost?(link)
            }
        }
        scan()
    }

    func centralManager(_ central: CBCentralManager, didFailToConnect peripheral: CBPeripheral, error: Error?) {
        links.removeValue(forKey: peripheral.identifier)
        log("Connect failed (\(error?.localizedDescription ?? "unknown")).")
        scan()
    }
}
