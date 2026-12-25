import Foundation
import IOKit.hid

struct ProcError: Error, CustomStringConvertible {
    let description: String
    init(_ message: String) { description = message }
}

/// Talks to the VirtualProCon2 driver's gamepad through plain HID reports —
/// no user client, no entitlements, no root:
///   - SetReport(feature 0x7F, [0x7F, <input report>]) injects gamepad input
///   - GetReport(feature 0x7F) drains the latest rumble report from games
final class VirtualPadClient {
    static let controlReportID: CFIndex = 0x7F

    private var device: IOHIDDevice?
    private var manager: IOHIDManager?
    private var lastRumbleSeq: UInt64 = 0
    var onRumble: (([UInt8]) -> Void)?

    /// Which controller the installed driver extension impersonates.
    enum Identity {
        case dualSense
        case proController2

        var name: String {
            switch self {
            case .dualSense: return "DualSense Wireless Controller"
            case .proController2: return "Switch 2 Pro Controller"
            }
        }

        var ids: (vendor: Int, product: Int) {
            switch self {
            case .dualSense: return (DualSense.vendorID, DualSense.productID)
            case .proController2: return (ProCon2.vendorID, ProCon2.ProductID.proController2.rawValue)
            }
        }
    }

    private(set) var identity: Identity = .dualSense

    /// Serial number of the virtual pad in a slot (0...3).
    static func serial(slot: Int) -> String {
        slot == 0 ? "procon2-virtual" : "procon2-virtual-\(slot + 1)"
    }

    /// Ask the driver to keep `count` virtual pads alive (1...4). Send it to
    /// any open pad. Fails on drivers older than build 6.
    @discardableResult
    func requestPadCount(_ count: Int) -> Bool {
        guard let device else { return false }
        var buf = [UInt8](repeating: 0, count: 9)
        buf[0] = 0x7E
        buf[1] = UInt8(max(1, min(4, count)))
        return IOHIDDeviceSetReport(device, kIOHIDReportTypeFeature, 0x7E, buf, buf.count) == kIOReturnSuccess
    }

    func connect(slot: Int = 0) throws {
        // The virtual pad is distinguished from real hardware by its serial
        // number. The identity is baked into the driver at build time, so
        // probe for each one.
        for candidate in [Identity.dualSense, .proController2] {
            let manager = IOHIDManagerCreate(kCFAllocatorDefault, IOOptionBits(kIOHIDOptionsTypeNone))
            IOHIDManagerSetDeviceMatching(manager, [
                kIOHIDVendorIDKey: candidate.ids.vendor,
                kIOHIDProductIDKey: candidate.ids.product,
                kIOHIDSerialNumberKey: Self.serial(slot: slot),
            ] as CFDictionary)
            IOHIDManagerOpen(manager, IOOptionBits(kIOHIDOptionsTypeNone))
            guard let device = (IOHIDManagerCopyDevices(manager) as? Set<IOHIDDevice>)?.first else {
                IOHIDManagerClose(manager, IOOptionBits(kIOHIDOptionsTypeNone))
                continue
            }
            guard IOHIDDeviceOpen(device, IOOptionBits(kIOHIDOptionsTypeNone)) == kIOReturnSuccess else {
                IOHIDManagerClose(manager, IOOptionBits(kIOHIDOptionsTypeNone))
                throw ProcError("Could not open the virtual gamepad device.")
            }
            self.manager = manager
            self.device = device
            self.identity = candidate
            return
        }
        throw ProcError("Virtual gamepad not found. Is the driver extension activated? " +
                        "(Run /Applications/ProCon2VirtualPad.app once and approve it.)")
    }

    /// Inject one full input report (starting with its report-ID byte).
    @discardableResult
    func postInputReport(_ report: [UInt8]) -> Bool {
        guard let device else { return false }
        var buf = [UInt8](repeating: 0, count: 65)
        buf[0] = UInt8(Self.controlReportID)
        for (i, b) in report.prefix(64).enumerated() { buf[1 + i] = b }
        return IOHIDDeviceSetReport(device, kIOHIDReportTypeFeature, Self.controlReportID,
                                    buf, buf.count) == kIOReturnSuccess
    }

    /// Like postInputReport, but returns the raw IOReturn for diagnostics.
    func postInputReportStatus(_ report: [UInt8]) -> IOReturn {
        guard let device else { return kIOReturnNotOpen }
        var buf = [UInt8](repeating: 0, count: 65)
        buf[0] = UInt8(Self.controlReportID)
        for (i, b) in report.prefix(64).enumerated() { buf[1 + i] = b }
        return IOHIDDeviceSetReport(device, kIOHIDReportTypeFeature, Self.controlReportID, buf, buf.count)
    }

    /// Count input reports the system delivers from the virtual pad.
    private var inputBuffer = [UInt8](repeating: 0, count: 128)
    var inputReportsSeen = 0
    var lastInputReport: [UInt8] = []

    func startCountingInputReports() {
        guard let device else { return }
        let context = Unmanaged.passUnretained(self).toOpaque()
        IOHIDDeviceRegisterInputReportCallback(device, &inputBuffer, inputBuffer.count, { context, _, _, _, _, report, length in
            guard let context else { return }
            let me = Unmanaged<VirtualPadClient>.fromOpaque(context).takeUnretainedValue()
            me.inputReportsSeen += 1
            me.lastInputReport = Array(UnsafeBufferPointer(start: report, count: min(length, 56)))
        }, context)
        IOHIDDeviceScheduleWithRunLoop(device, CFRunLoopGetCurrent(), CFRunLoopMode.defaultMode.rawValue)
    }

    /// Poll for new rumble data; calls onRumble when a fresh report arrived.
    func pollRumble() {
        guard let device else { return }
        var buf = [UInt8](repeating: 0, count: 80)
        var length = buf.count
        let kr = IOHIDDeviceGetReport(device, kIOHIDReportTypeFeature, Self.controlReportID,
                                      &buf, &length)
        guard kr == kIOReturnSuccess, length >= 10 else { return }
        let rumbleLength = Int(buf[1])
        var seq: UInt64 = 0
        for i in 0..<8 { seq |= UInt64(buf[2 + i]) << (8 * i) }
        guard seq != lastRumbleSeq, rumbleLength > 0, 10 + rumbleLength <= length else { return }
        lastRumbleSeq = seq
        onRumble?(Array(buf[10..<(10 + rumbleLength)]))
    }

    func disconnect() {
        if let device { IOHIDDeviceClose(device, IOOptionBits(kIOHIDOptionsTypeNone)) }
        if let manager { IOHIDManagerClose(manager, IOOptionBits(kIOHIDOptionsTypeNone)) }
        device = nil
        manager = nil
    }
}
