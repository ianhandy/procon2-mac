import SwiftUI
import AppKit

/// State shared by the window and the menu bar item. Owns the bridge.
final class AppModel: ObservableObject {
    @Published var controllers: [BridgeManager.ControllerState] = []
    /// Which connected controller the window is showing.
    @Published var selectedID: String?
    @Published var running = false
    @Published var problem: String?
    @Published var settings = SettingsFile.load()
    @Published var logLines: [String] = []

    private var manager: BridgeManager?
    private var terminationObserver: NSObjectProtocol?

    init() {
        logSink = { [weak self] line in
            DispatchQueue.main.async {
                guard let self else { return }
                self.logLines.append(line)
                if self.logLines.count > 300 { self.logLines.removeFirst(self.logLines.count - 300) }
            }
        }
        terminationObserver = NotificationCenter.default.addObserver(
            forName: NSApplication.willTerminateNotification, object: nil, queue: .main
        ) { [weak self] _ in
            self?.manager?.stop()
        }
        start()
    }

    // MARK: Derived state

    var selected: BridgeManager.ControllerState? {
        controllers.first { $0.id == selectedID }
    }

    /// Status of the controller the window is showing.
    var status: ControllerSession.Status {
        selected?.status ?? ControllerSession.Status()
    }

    /// The profile being viewed and edited: the selected controller's, or
    /// the last used one when nothing is connected.
    var activeProfile: String {
        if let id = selectedID, let name = settings.controllers[id]?.profile, settings.profiles[name] != nil {
            return name
        }
        return settings.profiles[settings.lastProfile] != nil ? settings.lastProfile : settings.sortedProfileNames[0]
    }

    var remap: ButtonRemap {
        ButtonRemap(dictionary: settings.profiles[activeProfile]?.remap ?? [:])
    }

    var motionEnabled: Bool { settings.profiles[activeProfile]?.motion ?? true }

    func name(of id: String) -> String {
        settings.controllers[id]?.name ?? "Pro Controller 2"
    }

    /// Saved controllers that are not connected right now.
    var savedOfflineControllers: [(id: String, name: String)] {
        let online = Set(controllers.map { $0.id })
        return settings.controllers
            .filter { !online.contains($0.key) }
            .map { (id: $0.key, name: $0.value.name) }
            .sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
    }

    // MARK: Bridge

    func start() {
        guard manager == nil else { return }
        problem = nil
        let pad = VirtualPadClient()
        do {
            try pad.connect()
        } catch {
            problem = "Driver not found. Open ProCon2VirtualPad in Applications once and approve it in System Settings, then press Start."
            return
        }
        guard pad.identity == .dualSense else {
            pad.disconnect()
            problem = "The installed driver uses the Pro Controller 2 identity. This window needs the DualSense build."
            return
        }
        let manager = BridgeManager(basePad: pad)
        manager.onFatal = { [weak self] message in self?.problem = message }
        manager.settingsProvider = { [weak self] id in
            self?.settingsForConnecting(id) ?? (remap: ButtonRemap(), motion: true)
        }
        manager.onChange = { [weak self] states in self?.controllersChanged(states) }
        manager.start()
        self.manager = manager
        running = true
    }

    func stop() {
        manager?.stop()
        manager = nil
        running = false
        controllers = []
        selectedID = nil
    }

    /// Called as a controller connects: register it if new, hand back the
    /// mapping of the profile it used last.
    private func settingsForConnecting(_ id: String) -> (remap: ButtonRemap, motion: Bool) {
        if let record = settings.controllers[id] {
            if settings.profiles[record.profile] == nil {
                settings.controllers[id]?.profile = activeProfile
            }
        } else {
            settings.controllers[id] = ControllerRecord(name: settings.newControllerName(),
                                                        profile: activeProfile)
        }
        persist()
        let profile = settings.profiles[settings.controllers[id]?.profile ?? ""] ?? Profile()
        return (remap: ButtonRemap(dictionary: profile.remap), motion: profile.motion)
    }

    private func controllersChanged(_ states: [BridgeManager.ControllerState]) {
        controllers = states
        if selected == nil {
            selectedID = states.first?.id
        }
    }

    /// Push each connected controller's profile into its session.
    private func applyProfiles() {
        for controller in controllers {
            let profile = settings.profiles[settings.controllers[controller.id]?.profile ?? ""] ?? Profile()
            manager?.update(id: controller.id, remap: ButtonRemap(dictionary: profile.remap),
                            motion: profile.motion)
        }
    }

    // MARK: Controllers

    func renameController(_ id: String, to name: String) {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, settings.controllers[id] != nil, settings.controllers[id]?.name != trimmed else { return }
        settings.controllers[id]?.name = trimmed
        persist()
    }

    /// Drop a saved controller's name and profile choice. A connected
    /// controller is re-registered with defaults instead.
    func forgetController(_ id: String) {
        if controllers.contains(where: { $0.id == id }) {
            settings.controllers[id] = ControllerRecord(name: settings.newControllerName(),
                                                        profile: settings.sortedProfileNames[0])
            applyProfiles()
        } else {
            settings.controllers[id] = nil
        }
        persist()
    }

    // MARK: Profiles

    /// Point the selected controller (or the idle default) at a profile.
    private func use(profile name: String) {
        guard settings.profiles[name] != nil else { return }
        if let id = selectedID, settings.controllers[id] != nil {
            settings.controllers[id]?.profile = name
        }
        settings.lastProfile = name
        applyProfiles()
        persist()
    }

    func selectProfile(_ name: String) {
        guard name != activeProfile else { return }
        use(profile: name)
    }

    /// Create a profile (a copy of the current one when asked) and switch to it.
    func addProfile(named name: String, copyingCurrent: Bool) {
        let unique = settings.uniqueProfileName(name)
        settings.profiles[unique] = copyingCurrent ? (settings.profiles[activeProfile] ?? Profile()) : Profile()
        use(profile: unique)
    }

    func renameActiveProfile(to name: String) {
        let old = activeProfile
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed != old, let profile = settings.profiles[old] else { return }
        let unique = settings.uniqueProfileName(trimmed)
        settings.profiles[old] = nil
        settings.profiles[unique] = profile
        for id in settings.controllers.keys where settings.controllers[id]?.profile == old {
            settings.controllers[id]?.profile = unique
        }
        if settings.lastProfile == old { settings.lastProfile = unique }
        applyProfiles()
        persist()
    }

    var canDeleteProfile: Bool { settings.profiles.count > 1 }

    func deleteActiveProfile() {
        guard canDeleteProfile else { return }
        let old = activeProfile
        settings.profiles[old] = nil
        let fallback = settings.sortedProfileNames[0]
        for id in settings.controllers.keys where settings.controllers[id]?.profile == old {
            settings.controllers[id]?.profile = fallback
        }
        if settings.lastProfile == old { settings.lastProfile = fallback }
        applyProfiles()
        persist()
    }

    // MARK: Editing the active profile

    func setMotion(_ enabled: Bool) {
        settings.profiles[activeProfile]?.motion = enabled
        applyProfiles()
        persist()
    }

    /// Apply a rule now and save it into the active profile.
    func setRule(_ source: SW2Buttons, target: SW2Buttons?) {
        var edited = remap
        edited.setRule(source, target: target)
        settings.profiles[activeProfile]?.remap = edited.dictionary
        applyProfiles()
        persist()
    }

    func resetRemap() {
        settings.profiles[activeProfile]?.remap = [:]
        applyProfiles()
        persist()
    }

    /// Save settings, and mirror the last used mapping for the command line.
    private func persist() {
        do {
            try settings.save()
            let mirrored = settings.profiles[settings.lastProfile] ?? settings.profiles[activeProfile] ?? Profile()
            try ButtonRemap(dictionary: mirrored.remap).save()
        } catch {
            problem = "Could not save settings: \(error.localizedDescription)"
        }
    }

    var headline: String {
        if let problem { return problem }
        if !running { return "Bridge stopped" }
        switch controllers.count {
        case 0: return "Searching. Hold the sync button on top of a controller until the LEDs sweep."
        case 1: return "\(name(of: controllers[0].id)) connected"
        default: return "\(controllers.count) controllers connected"
        }
    }
}

/// One physical button and its place in the remap table.
private struct ButtonRow: Identifiable {
    let button: SW2Buttons
    let label: String
    /// What it does on the virtual DualSense when left alone.
    let defaultRole: String
    var id: UInt32 { button.rawValue }
}

private let buttonGroups: [(title: String, rows: [ButtonRow])] = [
    ("Back paddles and C", [
        ButtonRow(button: .gl, label: "GL", defaultRole: "Edge paddle (ignored by most games)"),
        ButtonRow(button: .gr, label: "GR", defaultRole: "Edge paddle (ignored by most games)"),
        ButtonRow(button: .c, label: "C", defaultRole: "Mute"),
    ]),
    ("Face buttons", [
        ButtonRow(button: .a, label: "A", defaultRole: "Circle"),
        ButtonRow(button: .b, label: "B", defaultRole: "Cross"),
        ButtonRow(button: .x, label: "X", defaultRole: "Triangle"),
        ButtonRow(button: .y, label: "Y", defaultRole: "Square"),
    ]),
    ("Shoulders and triggers", [
        ButtonRow(button: .l, label: "L", defaultRole: "L1"),
        ButtonRow(button: .r, label: "R", defaultRole: "R1"),
        ButtonRow(button: .zl, label: "ZL", defaultRole: "L2"),
        ButtonRow(button: .zr, label: "ZR", defaultRole: "R2"),
    ]),
    ("Sticks", [
        ButtonRow(button: .lStick, label: "Left stick click", defaultRole: "L3"),
        ButtonRow(button: .rStick, label: "Right stick click", defaultRole: "R3"),
    ]),
    ("System", [
        ButtonRow(button: .minus, label: "Minus", defaultRole: "Create"),
        ButtonRow(button: .plus, label: "Plus", defaultRole: "Options"),
        ButtonRow(button: .home, label: "Home", defaultRole: "PS"),
        ButtonRow(button: .capture, label: "Capture", defaultRole: "Touchpad click"),
    ]),
    ("D-pad", [
        ButtonRow(button: .dpadUp, label: "Up", defaultRole: "D-pad up"),
        ButtonRow(button: .dpadDown, label: "Down", defaultRole: "D-pad down"),
        ButtonRow(button: .dpadLeft, label: "Left", defaultRole: "D-pad left"),
        ButtonRow(button: .dpadRight, label: "Right", defaultRole: "D-pad right"),
    ]),
]

private let allRows: [ButtonRow] = buttonGroups.flatMap { $0.rows }

/// Picker tags: -1 keeps the default role, 0 disables the button, any other
/// value is the raw bit pattern of the target button(s).
private let defaultTag: Int64 = -1

private struct RemapRowView: View {
    @EnvironmentObject var model: AppModel
    let row: ButtonRow

    private var selection: Binding<Int64> {
        Binding(
            get: {
                guard let target = model.remap.target(for: row.button) else { return defaultTag }
                return Int64(target.rawValue)
            },
            set: { tag in
                model.setRule(row.button, target: tag == defaultTag ? nil : SW2Buttons(rawValue: UInt32(tag)))
            }
        )
    }

    /// A rule from the config file that presses several buttons at once.
    private var customTarget: SW2Buttons? {
        guard let target = model.remap.target(for: row.button), !target.isEmpty,
              !allRows.contains(where: { $0.button == target }) else { return nil }
        return target
    }

    var body: some View {
        let pressed = model.status.pressed.contains(row.button)
        HStack(spacing: 10) {
            Circle()
                .fill(pressed ? Color.accentColor : Color.secondary.opacity(0.25))
                .frame(width: 9, height: 9)
            Text(row.label)
                .fontWeight(pressed ? .semibold : .regular)
                .frame(width: 130, alignment: .leading)
            Picker("", selection: selection) {
                Text("Default: \(row.defaultRole)").tag(defaultTag)
                Text("Disabled").tag(Int64(0))
                Divider()
                ForEach(allRows.filter { $0.button != row.button }) { other in
                    Text("Acts as \(other.label)").tag(Int64(other.button.rawValue))
                }
                if let customTarget {
                    Divider()
                    Text("Presses \(customTarget.pressedNames.joined(separator: " + "))")
                        .tag(Int64(customTarget.rawValue))
                }
            }
            .labelsHidden()
            .frame(maxWidth: .infinity)
        }
        .padding(.vertical, 1)
    }
}

private struct ForgetTarget {
    let id: String
    let name: String
}

private enum ProfilePrompt {
    case new, duplicate, rename

    var title: String {
        switch self {
        case .new: return "New profile"
        case .duplicate: return "Duplicate profile"
        case .rename: return "Rename profile"
        }
    }

    var action: String {
        switch self {
        case .new, .duplicate: return "Create"
        case .rename: return "Rename"
        }
    }
}

struct ContentView: View {
    @EnvironmentObject var model: AppModel
    @State private var showLog = false
    @State private var nameDraft = ""
    @FocusState private var nameFocused: Bool
    @State private var prompt: ProfilePrompt?
    @State private var promptText = ""
    @State private var confirmDelete = false
    @State private var forgetTarget: ForgetTarget?

    private var selectedName: String {
        model.selected.map { model.name(of: $0.id) } ?? ""
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            header
            Divider()
            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    ForEach(buttonGroups, id: \.title) { group in
                        VStack(alignment: .leading, spacing: 4) {
                            Text(group.title).font(.headline)
                            ForEach(group.rows) { row in
                                RemapRowView(row: row)
                            }
                        }
                    }
                }
                .padding(.trailing, 8)
            }
            Divider()
            footer
            if showLog { logPane }
        }
        .padding(16)
        .frame(minWidth: 520, idealWidth: 540, minHeight: 620, idealHeight: 780)
    }

    private var header: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .top, spacing: 10) {
                Circle()
                    .fill(statusColor)
                    .frame(width: 12, height: 12)
                    .padding(.top, 4)
                Text(model.headline)
                    .font(.title3)
                    .fixedSize(horizontal: false, vertical: true)
                Spacer()
                Button(model.running ? "Stop" : "Start") {
                    model.running ? model.stop() : model.start()
                }
            }
            if model.selected != nil {
                HStack(spacing: 16) {
                    if let percent = model.status.batteryPercent {
                        Label("\(percent)%\(model.status.charging ? ", charging" : "")",
                              systemImage: model.status.charging ? "battery.100.bolt" : "battery.75")
                    }
                    Label(model.status.motionStreaming && model.motionEnabled ? "Motion on" : "Motion off",
                          systemImage: "gyroscope")
                    if !model.status.stickCalibration.isEmpty {
                        Label("Sticks: \(model.status.stickCalibration)", systemImage: "scope")
                    }
                }
                .font(.callout)
                .foregroundStyle(.secondary)
            }
            profileBar
            Text("Press a button on the controller to light up its row. Changes apply right away and are saved to the profile.")
                .font(.callout)
                .foregroundStyle(.secondary)
        }
    }

    private var profileBar: some View {
        Grid(alignment: .leading, horizontalSpacing: 10, verticalSpacing: 8) {
            if model.controllers.count > 1 {
                GridRow {
                    Text("Editing").foregroundStyle(.secondary)
                    Picker("", selection: Binding(
                        get: { model.selectedID ?? "" },
                        set: { model.selectedID = $0 }
                    )) {
                        ForEach(model.controllers) { controller in
                            Text("\(controller.slot + 1): \(model.name(of: controller.id))").tag(controller.id)
                        }
                    }
                    .labelsHidden()
                    .pickerStyle(.segmented)
                }
            }
            if let selected = model.selected {
                GridRow {
                    Text("Controller").foregroundStyle(.secondary)
                    HStack {
                        TextField("Name", text: $nameDraft)
                            .textFieldStyle(.roundedBorder)
                            .focused($nameFocused)
                            .onSubmit { model.renameController(selected.id, to: nameDraft); nameFocused = false }
                            .onChange(of: nameFocused) { _, focused in
                                if !focused { model.renameController(selected.id, to: nameDraft) }
                            }
                        Text("Player \(selected.slot + 1)").foregroundStyle(.secondary)
                    }
                }
            }
            GridRow {
                Text("Profile").foregroundStyle(.secondary)
                HStack {
                    Picker("", selection: Binding(
                        get: { model.activeProfile },
                        set: { model.selectProfile($0) }
                    )) {
                        ForEach(model.settings.sortedProfileNames, id: \.self) { name in
                            Text(name).tag(name)
                        }
                    }
                    .labelsHidden()
                    Menu("Manage") {
                        Button("New Profile...") { prompt = .new; promptText = "" }
                        Button("Duplicate...") { prompt = .duplicate; promptText = model.activeProfile + " copy" }
                        Button("Rename...") { prompt = .rename; promptText = model.activeProfile }
                        Divider()
                        Button("Delete \"\(model.activeProfile)\"", role: .destructive) { confirmDelete = true }
                            .disabled(!model.canDeleteProfile)
                        Divider()
                        Menu("Forget Controller") {
                            if let selected = model.selected {
                                Button("\(model.name(of: selected.id)) (connected, resets name and profile)") {
                                    forgetTarget = ForgetTarget(id: selected.id, name: model.name(of: selected.id))
                                }
                            }
                            ForEach(model.savedOfflineControllers, id: \.id) { saved in
                                Button(saved.name) { forgetTarget = ForgetTarget(id: saved.id, name: saved.name) }
                            }
                            if model.selected == nil && model.savedOfflineControllers.isEmpty {
                                Text("No saved controllers")
                            }
                        }
                    }
                    .fixedSize()
                }
            }
        }
        .onAppear { nameDraft = selectedName }
        .onChange(of: selectedName) { _, name in
            if !nameFocused { nameDraft = name }
        }
        .onChange(of: model.selectedID) { _, _ in
            nameFocused = false
            nameDraft = selectedName
        }
        .confirmationDialog("Forget \"\(forgetTarget?.name ?? "")\"?", isPresented: Binding(
            get: { forgetTarget != nil },
            set: { if !$0 { forgetTarget = nil } }
        )) {
            Button("Forget", role: .destructive) {
                if let target = forgetTarget { model.forgetController(target.id) }
                forgetTarget = nil
            }
            Button("Cancel", role: .cancel) { forgetTarget = nil }
        } message: {
            Text("Its saved name and profile choice are removed. Profiles themselves are kept.")
        }
        .alert(prompt?.title ?? "", isPresented: Binding(
            get: { prompt != nil },
            set: { if !$0 { prompt = nil } }
        )) {
            TextField("Profile name", text: $promptText)
            Button("Cancel", role: .cancel) { prompt = nil }
            Button(prompt?.action ?? "OK") {
                switch prompt {
                case .new: model.addProfile(named: promptText, copyingCurrent: false)
                case .duplicate: model.addProfile(named: promptText, copyingCurrent: true)
                case .rename: model.renameActiveProfile(to: promptText)
                case nil: break
                }
                prompt = nil
            }
        }
        .confirmationDialog("Delete the profile \"\(model.activeProfile)\"?",
                            isPresented: $confirmDelete) {
            Button("Delete", role: .destructive) { model.deleteActiveProfile() }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("Controllers using it switch to another profile. This cannot be undone.")
        }
    }

    private var footer: some View {
        HStack {
            Toggle("Forward gyro and accelerometer", isOn: Binding(
                get: { model.motionEnabled },
                set: { model.setMotion($0) }
            ))
            Spacer()
            Button("Reset all to default") { model.resetRemap() }
                .disabled(model.remap.isEmpty)
            Button(showLog ? "Hide log" : "Show log") { showLog.toggle() }
        }
    }

    private var logPane: some View {
        ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 1) {
                    ForEach(Array(model.logLines.enumerated()), id: \.offset) { index, line in
                        Text(line)
                            .font(.system(size: 11, design: .monospaced))
                            .textSelection(.enabled)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .id(index)
                    }
                }
            }
            .frame(height: 130)
            .onChange(of: model.logLines.count) { _, count in
                if count > 0 { proxy.scrollTo(count - 1, anchor: .bottom) }
            }
        }
    }

    private var statusColor: Color {
        if model.problem != nil { return .red }
        if !model.running { return .gray }
        return model.controllers.isEmpty ? .orange : .green
    }
}

private struct MenuContent: View {
    @EnvironmentObject var model: AppModel
    @Environment(\.openWindow) private var openWindow

    var body: some View {
        if model.controllers.isEmpty {
            Text(model.running ? "Searching for controllers" : "Bridge stopped")
        } else {
            ForEach(model.controllers) { controller in
                let battery = controller.status.batteryPercent.map { ", \($0)%" } ?? ""
                Text("\(controller.slot + 1): \(model.name(of: controller.id))\(battery)")
            }
        }
        Divider()
        if model.settings.profiles.count > 1 {
            Picker("Profile", selection: Binding(
                get: { model.activeProfile },
                set: { model.selectProfile($0) }
            )) {
                ForEach(model.settings.sortedProfileNames, id: \.self) { name in
                    Text(name).tag(name)
                }
            }
        }
        Button("Open ProCon2") {
            openWindow(id: "main")
            NSApplication.shared.activate(ignoringOtherApps: true)
        }
        Button(model.running ? "Stop Bridge" : "Start Bridge") {
            model.running ? model.stop() : model.start()
        }
        Divider()
        Button("Quit") { NSApplication.shared.terminate(nil) }
    }
}

struct ProCon2App: App {
    @StateObject private var model = AppModel()

    init() {
        // Also correct when started as a bare binary via `procon2 gui`.
        NSApplication.shared.setActivationPolicy(.regular)
        DispatchQueue.main.async {
            NSApplication.shared.activate(ignoringOtherApps: true)
        }
    }

    var body: some Scene {
        Window("ProCon2", id: "main") {
            ContentView().environmentObject(model)
        }
        MenuBarExtra {
            MenuContent().environmentObject(model)
        } label: {
            Image(systemName: model.controllers.isEmpty ? "gamecontroller" : "gamecontroller.fill")
        }
    }
}
