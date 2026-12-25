import Foundation

/// One controller bridged to one virtual DualSense: Switch 2 Pro Controller
/// BLE input (buttons, calibrated sticks, IMU, battery) is re-encoded as
/// DualSense USB input reports, and DualSense rumble is translated back into
/// Switch 2 HD rumble frames.
///
/// The controller has two input report formats over BLE: its own report 0x09
/// and the common report 0x05. It streams only one, preferring 0x09 once that
/// characteristic is subscribed. Report 0x05 is the one with a documented IMU
/// layout (the packed 40-byte motion block in 0x09 is not decoded), so the
/// link subscribes to 0x05 alone and the session falls back to 0x09, without
/// motion, if 0x05 does not stream. The battery byte comes from occasional
/// reads of 0x09.
///
/// Runs on the main run loop.
final class ControllerSession {
    struct Status: Equatable {
        var inputSource = ""
        var stickCalibration = ""
        var batteryPercent: Int?
        var charging = false
        var motionStreaming = false
        /// Buttons physically held right now (before remapping).
        var pressed = SW2Buttons()
    }

    /// Player LED patterns for slots 0...3, as the console shows players 1...4.
    static let playerLEDs: [UInt8] = [0x01, 0x03, 0x07, 0x0F]

    // Live-adjustable settings
    var remap: ButtonRemap
    var motionEnabled: Bool
    var debug: Bool

    let slot: Int
    var identifier: String { link.identifier }

    var onStatus: ((Status) -> Void)?
    private(set) var status = Status() {
        didSet { if status != oldValue { onStatus?(status) } }
    }

    private let pad: VirtualPadClient
    private let link: ControllerLink
    private let ledBits: UInt8
    private var encoder = DualSense.Encoder()
    private var calibration = FlashCalibration()
    private var timers: [Timer] = []
    private var generation = 0 // bumps on stop() so delayed work is dropped

    // Latest controller state, from whichever report arrived last.
    private var buttons = SW2Buttons()
    private var left = (x: 2048, y: 2048)
    private var right = (x: 2048, y: 2048)
    private var batteryLevel: UInt8 = 10
    private var charging = false
    private var motion: DualSense.Motion?
    private var motionTime = Date.distantPast
    private var lastCommonTime = Date.distantPast
    private var usingProStream = false

    // Rumble: the DualSense holds motor levels until told otherwise, while
    // the Switch 2 actuators need a steady stream of frames.
    private var low: UInt8 = 0
    private var high: UInt8 = 0
    private var rumbleSequence: UInt8 = 0
    private var stopFrames = 0

    // Diagnostics
    private var commonCount = 0, proCount = 0
    private var lastCommon: [UInt8] = [], lastPro: [UInt8] = []

    init(pad: VirtualPadClient, link: ControllerLink, slot: Int, ledBits: UInt8? = nil,
         imu: Bool = true, remap: ButtonRemap = ButtonRemap(), debug: Bool = false) {
        self.pad = pad
        self.link = link
        self.slot = slot
        self.ledBits = ledBits ?? Self.playerLEDs[min(slot, Self.playerLEDs.count - 1)]
        self.motionEnabled = imu
        self.remap = remap
        self.debug = debug
    }

    private func say(_ message: String) {
        log("P\(slot + 1): \(message)")
    }

    private func hex(_ bytes: [UInt8]) -> String {
        bytes.map { String(format: "%02x", $0) }.joined(separator: " ")
    }

    private func addTimer(_ interval: TimeInterval, _ block: @escaping () -> Void) {
        let timer = Timer(timeInterval: interval, repeats: true) { _ in block() }
        RunLoop.main.add(timer, forMode: .common)
        timers.append(timer)
    }

    private func after(_ delay: TimeInterval, _ block: @escaping () -> Void) {
        let token = generation
        DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self] in
            guard let self, self.generation == token else { return }
            block()
        }
    }

    private func post() {
        let fresh = motionEnabled && motion != nil && Date().timeIntervalSince(motionTime) < 0.25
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
        status.pressed = buttons
    }

    /// Start bridging. The link must already be ready.
    func start() {
        pad.onRumble = { [weak self] data in
            guard let self, let levels = DualSense.rumble(fromOutputReport: data) else { return }
            if self.debug { self.say("[debug] rumble from host: low \(levels.low) high \(levels.high)") }
            if levels.low == 0 && levels.high == 0 && (self.low != 0 || self.high != 0) {
                self.stopFrames = 3
            }
            self.low = levels.low
            self.high = levels.high
        }
        addTimer(0.008) { [weak self] in self?.pad.pollRumble() }
        addTimer(0.012) { [weak self] in
            guard let self else { return }
            let active = self.low != 0 || self.high != 0
            guard active || self.stopFrames > 0 else { return }
            self.link.sendRumble(DualSense.switch2RumbleFrame(low: self.low, high: self.high,
                                                              sequence: self.rumbleSequence))
            self.rumbleSequence &+= 1
            if !active { self.stopFrames -= 1 }
        }
        // Battery: read the Pro report now and then for its power byte.
        addTimer(30.0) { [weak self] in
            guard let self, !self.usingProStream else { return }
            self.link.readProReport()
        }
        addTimer(1.0) { [weak self] in
            guard let self else { return }
            if self.debug {
                self.say("[debug] pro 0x09: \(self.proCount)/s \(self.hex(Array(self.lastPro.prefix(16))))")
                self.say("[debug] common 0x05: \(self.commonCount)/s \(self.hex(Array(self.lastCommon.prefix(16)))) | motion \(self.hex(Array(self.lastCommon.dropFirst(0x2A).prefix(18))))")
            }
            self.proCount = 0
            self.commonCount = 0
        }

        link.onCommandResponse = { [weak self] channel, data in
            guard let self else { return }
            if self.debug {
                self.say("[debug] response \(channel): \(self.hex(Array(data.prefix(24))))")
            }
            self.calibration.ingest(response: data)
        }

        // Controller-specific report 0x09: counter, power, 3 button bytes,
        // sticks. Same button/stick layout as the wired report payload.
        link.onProReport = { [weak self] data in
            guard let self else { return }
            self.proCount += 1
            self.lastPro = data
            if let power = BLEController.power(proData: data) {
                self.batteryLevel = UInt8((power.level * 10 + 4) / 9)
                self.charging = power.charging
                self.status.batteryPercent = Int(self.batteryLevel) * 10
                self.status.charging = power.charging
            }
            // While the common report streams, this frame is only a battery
            // read; its input fields may be stale.
            guard Date().timeIntervalSince(self.lastCommonTime) > 0.5,
                  let report = InputReport.parse(payload: data) else { return }
            self.buttons = report.buttons
            self.left = report.leftStick
            self.right = report.rightStick
            self.post()
        }

        link.onReport = { [weak self] data in
            self?.handleCommonReport(data)
        }

        configureController()
    }

    private func configureController() {
        if ledBits != 0 {
            for attempt in 0..<5 {
                after(1.0 + Double(attempt)) { [weak self] in
                    guard let self else { return }
                    // SET_LED, BlueRetro format: cmd 0x09, req 0x91, int BLE 0x01, sub 0x07
                    self.link.send([0x09, 0x91, 0x01, 0x07, 0x00, 0x08, 0x00, 0x00,
                                    self.ledBits, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00])
                }
            }
        }

        // Turn the IMU on first, then read calibration blocks one at a time,
        // with a second pass for any reply that got lost.
        for (i, command) in BLEController.enableIMUCommands.enumerated() {
            after(0.2 + Double(i) * 0.25) { [weak self] in self?.link.send(command) }
        }
        let blocks = FlashCalibration.Block.allCases
        for pass in 0..<2 {
            for (i, block) in blocks.enumerated() {
                after(0.9 + Double(pass) * 1.5 + Double(i) * 0.2) { [weak self] in
                    guard let self, !self.calibration.loaded.contains(block.rawValue) else { return }
                    self.link.send(FlashCalibration.readCommand(block))
                }
            }
        }
        // If the common report is not streaming, fall back to the
        // controller's own report (buttons and sticks, no motion).
        after(2.5) { [weak self] in
            guard let self else { return }
            if Date().timeIntervalSince(self.lastCommonTime) > 0.5 {
                self.usingProStream = true
                self.say("Common report is not streaming; falling back to the Pro report (no motion).")
                self.link.enableProReportNotifications()
            }
        }
        after(1.5) { [weak self] in self?.link.readProReport() }

        after(6.0) { [weak self] in
            guard let self else { return }
            let factory = self.calibration.loaded.contains(FlashCalibration.Block.factoryLeft.rawValue)
                && self.calibration.loaded.contains(FlashCalibration.Block.factoryRight.rawValue)
            let user = self.calibration.userLeftLoaded || self.calibration.userRightLoaded
            let source = user ? "user calibration" : (factory ? "factory calibration" : "nominal values (flash read got no reply)")
            self.status.stickCalibration = source
            self.status.inputSource = self.usingProStream ? "Pro report 0x09" : "common report 0x05"
            self.say("Sticks: \(source).")
            if self.motionEnabled {
                self.say(self.status.motionStreaming ? "Motion: gyro and accelerometer are streaming."
                                                     : "Motion: not available in the report format the controller is sending.")
            } else {
                self.say("Motion: off.")
            }
            self.say("Input source: \(self.status.inputSource).")
            if let percent = self.status.batteryPercent {
                self.say("Battery: about \(percent)%\(self.status.charging ? ", charging" : "").")
            } else {
                self.say("Battery: unknown.")
            }
        }
        say("Bridge is live: wireless controller -> virtual DualSense.")
    }

    /// Common report 0x05.
    private func handleCommonReport(_ data: [UInt8]) {
        commonCount += 1
        lastCommonTime = Date()
        lastCommon = data
        guard let report = BLEController.translate(bleData: data) else { return }
        buttons = report.buttons
        left = report.leftStick
        right = report.rightStick

        if var m = BLEController.motion(bleData: data) {
            m.gyro.x -= calibration.gyroBias.x
            m.gyro.y -= calibration.gyroBias.y
            m.gyro.z -= calibration.gyroBias.z
            motion = m
            motionTime = Date()
            if !status.motionStreaming {
                status.motionStreaming = true
                say("Motion: IMU data started streaming.")
            }
        }
        post()
    }

    /// Park the actuators, release every button on the virtual pad and stop
    /// all timers. The link itself is owned by the hub.
    func stop() {
        generation += 1
        for i in 0..<3 {
            link.sendRumble(DualSense.switch2RumbleFrame(low: 0, high: 0, sequence: rumbleSequence &+ UInt8(i)))
        }
        timers.forEach { $0.invalidate() }
        timers.removeAll()
        link.onReport = nil
        link.onProReport = nil
        link.onCommandResponse = nil
        pad.onRumble = nil
        // Leave the pad neutral so nothing stays held after the controller goes.
        pad.postInputReport(encoder.report(buttons: [], left: (128, 128), right: (128, 128),
                                           motion: nil, batteryLevel: batteryLevel))
        status = Status()
    }
}

/// Connects up to four controllers, each to its own virtual DualSense. The
/// first virtual pad always exists; the driver creates the others on request
/// so the system only sees pads that are in use.
final class BridgeManager {
    struct ControllerState: Equatable, Identifiable {
        let id: String
        let slot: Int
        var status: ControllerSession.Status
    }

    static let maxControllers = 4

    /// Mapping and motion setting for a controller that just connected.
    var settingsProvider: ((String) -> (remap: ButtonRemap, motion: Bool))?
    var onChange: (([ControllerState]) -> Void)?
    var onFatal: ((String) -> Void)? {
        didSet { hub.onFatal = onFatal }
    }
    var debug = false
    /// LED override for the first controller (nil = player pattern).
    var firstLEDBits: UInt8?

    private(set) var states: [ControllerState] = [] {
        didSet { if states != oldValue { onChange?(states) } }
    }

    private struct Entry {
        let slot: Int
        let session: ControllerSession
        let pad: VirtualPadClient
    }

    private let hub = BLEHub()
    private let basePad: VirtualPadClient
    private var entries: [String: Entry] = [:]
    private var pending: [String: Int] = [:] // links waiting for their pad

    /// `basePad` must already be connected to virtual pad slot 0.
    init(basePad: VirtualPadClient) {
        self.basePad = basePad
    }

    func start() {
        hub.maxLinks = Self.maxControllers
        hub.onLinkReady = { [weak self] link in self?.linkReady(link) }
        hub.onLinkLost = { [weak self] link in self?.linkLost(link) }
        hub.start()
    }

    func stop() {
        for entry in entries.values {
            entry.session.stop()
            if entry.slot > 0 { entry.pad.disconnect() }
        }
        entries.removeAll()
        pending.removeAll()
        hub.stop()
        basePad.requestPadCount(1)
        states = []
    }

    /// Change a connected controller's mapping and motion setting.
    func update(id: String, remap: ButtonRemap, motion: Bool) {
        guard let entry = entries[id] else { return }
        entry.session.remap = remap
        entry.session.motionEnabled = motion
    }

    private var usedSlots: Set<Int> {
        Set(entries.values.map { $0.slot }).union(pending.values)
    }

    /// Keep exactly as many virtual pads as the highest slot in use needs.
    private func syncPadCount() {
        basePad.requestPadCount((usedSlots.max() ?? 0) + 1)
    }

    private func linkReady(_ link: ControllerLink) {
        let id = link.identifier
        guard let slot = (0..<Self.maxControllers).first(where: { !usedSlots.contains($0) }) else {
            log("Already bridging \(Self.maxControllers) controllers; ignoring another one.")
            hub.disconnect(link)
            return
        }
        pending[id] = slot
        if slot == 0 {
            attach(link, slot: 0, pad: basePad)
            return
        }
        syncPadCount()
        openPad(slot: slot, attemptsLeft: 25) { [weak self] pad in
            guard let self, self.pending[id] == slot else {
                pad?.disconnect() // the controller left while we waited
                return
            }
            if let pad {
                self.attach(link, slot: slot, pad: pad)
            } else {
                log("No virtual pad for controller \(slot + 1). The installed driver may predate multi-controller support (build 6).")
                self.pending[id] = nil
                self.hub.disconnect(link)
                self.syncPadCount()
            }
        }
    }

    /// The driver creates the pad asynchronously; poll until it shows up.
    private func openPad(slot: Int, attemptsLeft: Int, completion: @escaping (VirtualPadClient?) -> Void) {
        let pad = VirtualPadClient()
        if (try? pad.connect(slot: slot)) != nil {
            completion(pad)
            return
        }
        guard attemptsLeft > 0 else {
            completion(nil)
            return
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.2) { [weak self] in
            guard let self else { return }
            self.openPad(slot: slot, attemptsLeft: attemptsLeft - 1, completion: completion)
        }
    }

    private func attach(_ link: ControllerLink, slot: Int, pad: VirtualPadClient) {
        let id = link.identifier
        pending[id] = nil
        let settings = settingsProvider?(id) ?? (remap: ButtonRemap(), motion: true)
        let session = ControllerSession(pad: pad, link: link, slot: slot,
                                        ledBits: slot == 0 ? firstLEDBits : nil,
                                        imu: settings.motion, remap: settings.remap, debug: debug)
        session.onStatus = { [weak self] status in
            guard let self, let index = self.states.firstIndex(where: { $0.id == id }) else { return }
            self.states[index].status = status
        }
        entries[id] = Entry(slot: slot, session: session, pad: pad)
        var next = states
        next.append(ControllerState(id: id, slot: slot, status: session.status))
        states = next.sorted { $0.slot < $1.slot }
        log("Controller \(slot + 1) connected.")
        session.start()
    }

    private func linkLost(_ link: ControllerLink) {
        let id = link.identifier
        pending[id] = nil
        if let entry = entries.removeValue(forKey: id) {
            entry.session.stop()
            if entry.slot > 0 { entry.pad.disconnect() }
        }
        states.removeAll { $0.id == id }
        syncPadCount()
    }
}

extension Bridge {
    static func runDualSense(pad: VirtualPadClient, ledBits: UInt8, imu: Bool, remap: ButtonRemap,
                             debug: Bool = false) {
        let manager = BridgeManager(basePad: pad)
        manager.debug = debug
        manager.firstLEDBits = ledBits
        manager.settingsProvider = { _ in (remap: remap, motion: imu) }
        manager.start()

        // Park the actuators on Ctrl-C so a held rumble never outlives the bridge.
        signal(SIGINT, SIG_IGN)
        let interrupt = DispatchSource.makeSignalSource(signal: SIGINT, queue: .main)
        interrupt.setEventHandler {
            manager.stop()
            log("\nBridge stopped.")
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) { exit(0) }
        }
        interrupt.resume()

        CFRunLoopRun()
    }
}
