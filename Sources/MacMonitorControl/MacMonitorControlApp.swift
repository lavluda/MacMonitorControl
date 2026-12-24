import ServiceManagement
import SwiftUI

@main
struct MacMonitorControlApp: App {
    @StateObject private var model: DisplayModel
    @StateObject private var monitorControls: MonitorControls
    @StateObject private var displayGroups: DisplayGroups
    @StateObject private var displayPreview = DisplayPreview()
    @StateObject private var colorProfiles = DisplayColorProfiles()
    @StateObject private var imageAdjustments = DisplayImageAdjustments()

    init() {
        LocalDisplayScripting.shared.register()
        let state = MonitorAppState.shared
        _model = StateObject(wrappedValue: state.model)
        _monitorControls = StateObject(wrappedValue: state.controls)
        _displayGroups = StateObject(wrappedValue: state.groups)
    }

    var body: some Scene {
        MenuBarExtra("Mac Monitor Control", systemImage: "display") {
            MonitorMenu(
                model: model, monitorControls: monitorControls, displayPreview: displayPreview,
                displayGroups: displayGroups, colorProfiles: colorProfiles, imageAdjustments: imageAdjustments
            )
                .onAppear {
                    model.refresh()
                    monitorControls.refresh()
                }
        }
        .menuBarExtraStyle(.window)
    }
}

private struct MonitorMenu: View {
    @ObservedObject var model: DisplayModel
    @ObservedObject var monitorControls: MonitorControls
    @ObservedObject var displayPreview: DisplayPreview
    @ObservedObject var displayGroups: DisplayGroups
    @ObservedObject var colorProfiles: DisplayColorProfiles
    @ObservedObject var imageAdjustments: DisplayImageAdjustments
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var savingLayout = false
    @State private var layoutName = ""
    @State private var referenceID: CGDirectDisplayID?
    @State private var launchAtLogin = SMAppService.mainApp.status == .enabled
    @State private var editingName = false
    @State private var name = ""
    @State private var pendingInput: (display: CGDirectDisplayID, input: MonitorInput, state: MonitorControls.InputState)?
    @State private var disconnectAfterInputSwitch = false
    @State private var choosingPreviewWindow = false
    @State private var editingGroup = false
    @State private var groupID: UUID?
    @State private var groupName = ""
    @State private var groupMembers: Set<String> = []
    @FocusState private var nameFocused: Bool

    private var isBusy: Bool {
        model.confirmationDeadline != nil || model.changingConnection || monitorControls.switchingInput
    }

    var body: some View {
        VStack(spacing: 0) {
            header
            Divider()

            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    if model.confirmationDeadline != nil { confirmation }
                    if let progress = model.connectionProgress {
                        ProgressView(progress)
                            .controlSize(.small)
                    }
                    if monitorControls.switchingInput {
                        ProgressView("Switching monitor input…").controlSize(.small)
                    }
                    if let notice = model.connectionNotice {
                        errorNotice(notice, icon: "info.circle") { model.connectionNotice = nil }
                    }
                    if let error = model.error { errorNotice(error) { model.error = nil } }
                    if let error = displayPreview.error { errorNotice(error) { displayPreview.error = nil } }
                    if let error = displayGroups.error { errorNotice(error) { displayGroups.error = nil } }
                    if let error = colorProfiles.error { errorNotice(error) { colorProfiles.error = nil } }
                    if let error = imageAdjustments.error { errorNotice(error) { imageAdjustments.error = nil } }
                    if let notice = monitorControls.notice { errorNotice(notice) { monitorControls.notice = nil } }
                    if let notice = monitorControls.volumeKeysNotice { errorNotice(notice) }
                    if savingLayout {
                        HStack {
                            TextField("Layout name", text: $layoutName).onSubmit(saveLayout)
                            Button("Cancel") { savingLayout = false }
                            Button("Save", action: saveLayout)
                                .buttonStyle(.borderedProminent)
                                .disabled(layoutName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                        }
                        .disabled(isBusy)
                    }

                    if !model.extendedDisplays.isEmpty {
                        DisplayMap(displays: model.displays, selectedID: model.selectedID) { id in
                            model.selectedID = id
                        } move: { display, offset in
                            model.move(display, by: offset)
                        }
                        .disabled(isBusy)
                    }

                    if model.displays.count > 1 {
                        HStack {
                            Text("Screen mode")
                            Spacer()
                            screenModeMenu
                        }
                        .disabled(isBusy)
                    }

                    if model.displays.isEmpty {
                        HStack {
                            Label("No active displays", systemImage: "display")
                                .foregroundStyle(.secondary)
                            Spacer()
                            Button("Refresh", action: model.refresh)
                        }
                    } else {
                        connectedDisplays.disabled(isBusy)
                    }

                    if !model.disconnectedDisplays.isEmpty {
                        disconnectedDisplays.disabled(isBusy)
                    }

                    if editingGroup || displayGroups.selected != nil {
                        Divider()
                        groupControls.disabled(isBusy)
                    }

                    if let display = model.selectedDisplay {
                        Divider()
                        displayDetails(display).disabled(isBusy)
                    }
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 12)
                .animation(reduceMotion ? nil : .easeOut(duration: 0.15), value: editingName)
            }
            .frame(maxHeight: 560)
            .fixedSize(horizontal: false, vertical: true)

            Divider()
            footer
        }
        .frame(width: 360)
        .onAppear { launchAtLogin = SMAppService.mainApp.status == .enabled }
        .onChange(of: model.selectedID) {
            editingName = false
            referenceID = nil
        }
    }

    private var header: some View {
        HStack {
            Text("Displays")
                .font(.headline)
            Spacer()
            Button("Identify", action: model.identify)
                .controlSize(.small)
                .disabled(model.extendedDisplays.isEmpty || isBusy)
                .help("Show each display’s number on its screen")
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
    }

    private var screenModeMenu: some View {
        let current = ScreenMode.current(for: model.displays)
        return Menu(current?.rawValue ?? "Custom") {
            ForEach(ScreenMode.allCases, id: \.self) { mode in
                Button {
                    model.applyScreenMode(mode)
                } label: {
                    if current == mode {
                        Label(mode.rawValue, systemImage: "checkmark")
                    } else {
                        Text(mode.rawValue)
                    }
                }
            }
        }
        .fixedSize()
        .accessibilityLabel("Screen mode")
        .accessibilityValue(current?.rawValue ?? "Custom")
    }

    private var connectedDisplays: some View {
        VStack(alignment: .leading, spacing: 2) {
            sectionTitle("Connected")
                .padding(.horizontal, 6)
            ForEach(Array(model.displays.enumerated()), id: \.element.id) { index, display in
                let selected = display.id == model.selectedID
                Button {
                    model.selectedID = display.id
                } label: {
                    HStack(spacing: 8) {
                        displayIcon(display.isBuiltIn ? "laptopcomputer" : "display", filled: selected)
                        VStack(alignment: .leading, spacing: 1) {
                            Text(model.name(for: display))
                                .lineLimit(1)
                            Text("\(index + 1) · \(displayDescription(display))")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                        }
                        Spacer(minLength: 0)
                    }
                    .padding(.horizontal, 6)
                    .padding(.vertical, 4)
                    .contentShape(Rectangle())
                }
                .buttonStyle(HoverRowStyle())
                .accessibilityLabel("Display \(index + 1), \(model.name(for: display))")
                .accessibilityAddTraits(selected ? .isSelected : [])
            }
        }
        .padding(.horizontal, -6)
    }

    private var disconnectedDisplays: some View {
        VStack(alignment: .leading, spacing: 2) {
            sectionTitle("Disconnected from Mac")
                .padding(.horizontal, 6)
            ForEach(model.disconnectedDisplays) { display in
                HStack(spacing: 8) {
                    displayIcon("display", filled: false)
                        .opacity(0.6)
                    VStack(alignment: .leading, spacing: 1) {
                        Text(display.name)
                            .foregroundStyle(.secondary)
                            .lineLimit(2)
                        if !display.canReconnect {
                            Text("macOS can’t match this display. Check its cable and input, then refresh.")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                    }
                    Spacer()
                    if display.canReconnect {
                        Button("Reconnect") { model.reconnect(display) }
                            .controlSize(.small)
                            .accessibilityLabel("Reconnect \(display.name)")
                    } else {
                        Button("Forget") { model.forgetUnavailableDisplay(display) }
                            .controlSize(.small)
                            .accessibilityLabel("Forget \(display.name)")
                            .help("Remove this unavailable display from the list")
                    }
                }
                .padding(.horizontal, 6)
                .padding(.vertical, 4)
            }
        }
        .padding(.horizontal, -6)
    }

    private func displayDetails(_ display: Display) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text(model.name(for: display))
                    .font(.headline)
                    .lineLimit(1)
                    .accessibilityAddTraits(.isHeader)
                Spacer()
                if model.canRename(display) {
                    Button(editingName ? "Cancel" : "Rename") {
                        name = model.alias(for: display)
                        editingName.toggle()
                        nameFocused = editingName
                    }
                    .buttonStyle(.link)
                    .font(.callout)
                }
            }

            if editingName {
                HStack {
                    TextField("Display name", text: $name)
                        .textFieldStyle(.roundedBorder)
                        .focused($nameFocused)
                        .onSubmit { saveName(display) }
                    Button("Save") { saveName(display) }
                        .buttonStyle(.borderedProminent)
                }
                .transition(.opacity)
            }

            if !display.isBuiltIn {
                hardwareVideoControl(.brightness, title: "Hardware brightness", display: display)
                if monitorControls.videoLevels[.contrast]?[display.id] != nil {
                    hardwareVideoControl(.contrast, title: "Hardware contrast", display: display)
                }
            }
            if display.isMirrored {
                Text("Adjust dimming and display mode on the mirror source.")
                    .font(.callout)
                    .foregroundStyle(.secondary)
            } else {
                dimmingControl(display)
                if !model.modes.isEmpty {
                    modeControl(display)
                    let choices = ModeSignature.scalingChoices(from: model.modes.map(\.signature), current: display.currentMode?.signature)
                    if !choices.isEmpty {
                        HiDPIScalingControl(choices: choices, current: display.currentMode?.signature) { signature in
                            if let mode = model.modes.first(where: { $0.signature == signature }) {
                                model.selectMode(mode, for: display)
                            }
                        }
                        .id(display.id)
                    }
                }
                if model.canRename(display) {
                    colorProfileControl(display)
                    imageAdjustmentControls(display)
                }
            }
            if !display.isBuiltIn {
                speakerControl(display)
                inputControl(display)
            }

            previewControls(display)

            let canArrange = model.displays.count > 1 && (!display.isMain || display.isMirrored)
            if !display.isBuiltIn || canArrange {
                HStack {
                    if canArrange { layoutControls(display) }
                    Spacer(minLength: 0)
                    if !display.isBuiltIn { disconnectControl(display) }
                }
            }
        }
    }

    private func colorProfileControl(_ display: Display) -> some View {
        HStack {
            Text("Color profile")
            Spacer()
            if colorProfiles.isLoading {
                ProgressView().controlSize(.small).accessibilityLabel("Loading color profiles")
            } else if colorProfiles.displayID == display.id {
                let active = colorProfiles.profiles.first { $0.url == colorProfiles.current }
                let favorites = colorProfiles.profiles.filter { colorProfiles.isFavorite($0, for: display) }
                Menu(active?.name ?? "Factory Default") {
                    Button("Factory Default") { applyColorProfile(nil, to: display) }
                    if !favorites.isEmpty {
                        Section("Favorites") {
                            ForEach(favorites) { profile in
                                Button(profile.name) { applyColorProfile(profile, to: display) }
                            }
                        }
                    }
                    Menu("All Profiles") {
                        ForEach(colorProfiles.profiles) { profile in
                            Button {
                                applyColorProfile(profile, to: display)
                            } label: {
                                if profile.id == active?.id { Label(profile.name, systemImage: "checkmark") }
                                else { Text(profile.name) }
                            }
                        }
                    }
                    if let active {
                        Button(colorProfiles.isFavorite(active, for: display) ? "Remove Current Favorite" : "Favorite Current Profile") {
                            colorProfiles.toggleFavorite(active, for: display)
                        }
                    }
                    Button("Refresh Profiles") { Task { await colorProfiles.load(for: display) } }
                }
                .accessibilityLabel("Color profile")
                .accessibilityValue(active?.name ?? "Factory Default")
            } else {
                Button("Load Profiles") { Task { await colorProfiles.load(for: display) } }
            }
        }
    }

    private func applyColorProfile(_ profile: DisplayColorProfile?, to display: Display) {
        guard imageAdjustments.reset(display) else { return }
        Task { await colorProfiles.apply(profile, to: display) }
    }

    private func imageAdjustmentControls(_ display: Display) -> some View {
        DisclosureGroup("Image Adjustments") {
            VStack(alignment: .leading, spacing: 8) {
                imageSlider("Software contrast", display: display, setting: \.contrast)
                imageSlider("Warmth", display: display, setting: \.warmth)
                Button("Reset Image Adjustments") { imageAdjustments.reset(display) }
                    .disabled(!imageAdjustments.hasAdjustments(for: display))
            }
            .padding(.top, 6)
        }
        .disabled(colorProfiles.isLoading)
    }

    private func imageSlider(
        _ title: String, display: Display, setting: WritableKeyPath<DisplayImageSettings, Double>
    ) -> some View {
        let percent = imageAdjustments.value(for: display)[keyPath: setting]
            .formatted(.percent.precision(.fractionLength(0)))
        return VStack(alignment: .leading, spacing: 4) {
            controlTitle(title, value: percent)
            Slider(value: Binding(
                get: { imageAdjustments.value(for: display)[keyPath: setting] },
                set: {
                    var value = imageAdjustments.value(for: display)
                    value[keyPath: setting] = $0
                    imageAdjustments.apply(value, to: display)
                }
            ), in: -1...1, step: 0.05) { Text(title) }
            .labelsHidden()
            .accessibilityValue(percent)
        }
    }

    @ViewBuilder
    private func previewControls(_ display: Display) -> some View {
        if displayPreview.isOpen {
            Button("Close Picture in Picture", action: displayPreview.stop)
        } else {
            HStack {
                if !display.isMirrored {
                    Button("Preview Display") {
                        choosingPreviewWindow = false
                        Task { await displayPreview.start(display: display.id, name: model.name(for: display)) }
                    }
                }
                Button(choosingPreviewWindow ? "Cancel" : "Choose Window…") {
                    choosingPreviewWindow.toggle()
                    if choosingPreviewWindow { Task { await displayPreview.loadWindows() } }
                }
            }
            .disabled(displayPreview.isStarting)
            if displayPreview.isStarting {
                ProgressView("Opening Picture in Picture…").controlSize(.small)
            } else if choosingPreviewWindow {
                if displayPreview.isLoadingWindows {
                    ProgressView("Finding windows…").controlSize(.small)
                } else if displayPreview.windows.isEmpty {
                    Text("No windows available to preview.").font(.caption).foregroundStyle(.secondary)
                } else {
                    Menu("Select Window") {
                        ForEach(displayPreview.windows) { window in
                            Button(window.name) {
                                choosingPreviewWindow = false
                                Task { await displayPreview.start(window: window) }
                            }
                        }
                        Divider()
                        Button("Refresh Windows") { Task { await displayPreview.loadWindows() } }
                    }
                }
            }
        }
    }

    private var groupControls: some View {
        VStack(alignment: .leading, spacing: 6) {
            if editingGroup {
                sectionTitle(groupID == nil ? "New Display Group" : "Edit Display Group")
                TextField("Group name", text: $groupName)
                ForEach(displayGroups.eligibleDisplays) { display in
                    if let id = display.persistentID {
                        Toggle(model.name(for: display), isOn: Binding(
                            get: { groupMembers.contains(id) },
                            set: { enabled in
                                if enabled { groupMembers.insert(id) } else { groupMembers.remove(id) }
                            }
                        ))
                    }
                }
                let available = Set(displayGroups.eligibleDisplays.compactMap(\.persistentID))
                let unavailable = groupMembers.subtracting(available)
                if !unavailable.isEmpty {
                    Button("Remove \(unavailable.count) unavailable members") { groupMembers.subtract(unavailable) }
                }
                HStack {
                    Button("Cancel") { editingGroup = false }
                    Button("Save Group") {
                        if displayGroups.save(name: groupName, members: groupMembers, editing: groupID) {
                            editingGroup = false
                        }
                    }
                    .buttonStyle(.borderedProminent)
                    .disabled(groupName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || groupMembers.isEmpty)
                }
            } else if let group = displayGroups.selected {
                sectionTitle(group.name)
                Text("\(displayGroups.onlineMembers.count) of \(group.members.count) displays connected")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                if !displayGroups.brightnessMembers.isEmpty {
                    groupSlider("Group hardware brightness", range: 0...1, value: Binding(
                        get: { displayGroups.brightness }, set: displayGroups.setBrightness
                    ))
                }
                if !displayGroups.dimmingMembers.isEmpty {
                    groupSlider("Group software dimming", range: 0...0.75, value: Binding(
                        get: { displayGroups.dimming }, set: displayGroups.setDimming
                    ))
                }
            }
        }
    }

    private func groupSlider(_ title: String, range: ClosedRange<Double>, value: Binding<Double>) -> some View {
        let percent = value.wrappedValue.formatted(.percent.precision(.fractionLength(0)))
        return VStack(alignment: .leading, spacing: 4) {
            controlTitle(title, value: percent)
            Slider(value: value, in: range) { Text(title) }
                .labelsHidden()
                .accessibilityValue(percent)
        }
    }

    private func editGroup(_ group: DisplayGroup?) {
        groupID = group?.id
        groupName = group?.name ?? ""
        groupMembers = group?.members ?? []
        editingGroup = true
    }

    private func sectionTitle(_ title: String) -> some View {
        Text(title)
            .font(.system(size: 11, weight: .semibold))
            .foregroundStyle(.secondary)
            .accessibilityAddTraits(.isHeader)
    }

    // Wi-Fi menu style: a round glyph, filled with the accent colour when selected.
    private func displayIcon(_ symbol: String, filled: Bool) -> some View {
        Image(systemName: symbol)
            .font(.system(size: 12))
            .foregroundStyle(filled ? Color.white : Color.primary)
            .frame(width: 26, height: 26)
            .background(filled ? Color.accentColor : Color.primary.opacity(0.1), in: Circle())
            .accessibilityHidden(true)
    }

    private func controlTitle(_ title: String, value: String? = nil) -> some View {
        HStack {
            Text(title)
            Spacer()
            if let value {
                Text(value)
                    .monospacedDigit()
                    .foregroundStyle(.secondary)
                    .accessibilityHidden(true)
            }
        }
    }

    private func dimmingControl(_ display: Display) -> some View {
        let amount = model.dimming[display.id, default: 0]
        let percentage = amount.formatted(.percent.precision(.fractionLength(0)))

        return VStack(alignment: .leading, spacing: 4) {
            controlTitle("Software dimming", value: percentage)
            Slider(value: Binding(
                get: { model.dimming[display.id, default: 0] },
                set: { model.setDimming($0, display: display.id) }
            ), in: 0...0.75) {
                Text("Software dimming")
            } minimumValueLabel: {
                Image(systemName: "sun.max").foregroundStyle(.secondary)
            } maximumValueLabel: {
                Image(systemName: "moon").foregroundStyle(.secondary)
            }
            .labelsHidden()
            .accessibilityValue(percentage)
            .help(model.shortcutsEnabled
                  ? "Dims the image. Use ⌃⌥[ and ⌃⌥] to adjust all screens."
                  : "Dims the image using a screen overlay.")
        }
    }

    private func hardwareVideoControl(_ code: VCPCode, title: String, display: Display) -> some View {
        let reading = monitorControls.videoLevels[code]?[display.id]
        let percentage = reading.map {
            (Double(monitorControls.videoValue(code, display: display.id)) / Double($0.maximum))
                .formatted(.percent.precision(.fractionLength(0)))
        }
        return VStack(alignment: .leading, spacing: 4) {
            controlTitle(title, value: percentage)
            if let reading {
                Slider(value: Binding(
                    get: { Double(monitorControls.videoValue(code, display: display.id)) },
                    set: { monitorControls.setVideoValue(code, to: Int($0.rounded()), display: display.id) }
                ), in: 0...Double(reading.maximum)) {
                    Text(title)
                } minimumValueLabel: {
                    Image(systemName: code == .brightness ? "sun.min" : "circle").foregroundStyle(.secondary)
                } maximumValueLabel: {
                    Image(systemName: code == .brightness ? "sun.max" : "circle.lefthalf.filled").foregroundStyle(.secondary)
                }
                .labelsHidden()
                .accessibilityValue(percentage ?? "")
                .help("Adjusts this monitor setting over the display cable using DDC/CI.")
            } else {
                switch monitorControls.support[display.id] {
                case .probing, nil:
                    ProgressView().controlSize(.mini)
                        .accessibilityLabel("Checking hardware brightness")
                case .supported, .unsupported:
                    Text("Brightness is unavailable over DDC/CI. Check the monitor’s DDC/CI setting and connection.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
        }
    }

    private func speakerControl(_ display: Display) -> some View {
        let value: String? = if case .supported(let state) = monitorControls.support[display.id] {
            state.muted == true ? "Muted" : "\(state.volume * 100 / state.maximum)%"
        } else { nil }

        return VStack(alignment: .leading, spacing: 4) {
            controlTitle("Speaker volume", value: value)
            switch monitorControls.support[display.id] {
            case .supported(let state):
                HStack(spacing: 6) {
                    if let muted = state.muted {
                        Button {
                            monitorControls.setMuted(!muted, display: display.id)
                        } label: {
                            Image(systemName: muted ? "speaker.slash.fill" : "speaker.fill")
                                .frame(width: 16)
                        }
                        .buttonStyle(.borderless)
                        .foregroundStyle(muted ? Color.accentColor : Color.secondary)
                        .help(muted ? "Unmute the monitor’s speakers" : "Mute the monitor’s speakers")
                        .accessibilityLabel("Mute monitor speakers")
                        .accessibilityValue(muted ? "On" : "Off")
                    } else {
                        Image(systemName: "speaker.fill")
                            .foregroundStyle(.secondary)
                            .frame(width: 16)
                            .accessibilityHidden(true)
                    }
                    Slider(value: Binding(
                        get: { Double(state.volume) },
                        set: { monitorControls.setVolume(Int($0.rounded()), display: display.id) }
                    ), in: 0...Double(state.maximum)) {
                        Text("Speaker volume")
                    }
                    .labelsHidden()
                    .accessibilityValue("\(state.volume * 100 / state.maximum) percent")
                    Image(systemName: "speaker.wave.3.fill")
                        .foregroundStyle(.secondary)
                        .accessibilityHidden(true)
                }
                .help("Sets the volume of the monitor’s own speakers over the display cable (DDC/CI).")
            case .unsupported:
                Text(monitorControls.unsupportedReason)
                    .font(.caption)
                    .foregroundStyle(.secondary)
            case .probing, nil:
                ProgressView().controlSize(.mini)
                    .accessibilityLabel("Checking the monitor’s speaker controls")
            }
        }
    }

    private func modeControl(_ display: Display) -> some View {
        HStack(spacing: 8) {
            VStack(alignment: .leading, spacing: 1) {
                Text("Resolution")
                if let mode = display.currentMode, mode.isHiDPI {
                    Text("\(mode.pixelDimensions) px")
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(.secondary)
                }
            }
            Spacer(minLength: 10)
            Picker("Display mode", selection: Binding(
                get: { display.currentMode?.id },
                set: { id in
                    if let mode = model.modes.first(where: { $0.id == id }), id != display.currentMode?.id {
                        model.selectMode(mode, for: display)
                    }
                }
            )) {
                ForEach(model.modes) { mode in
                    Text(mode.title).tag(Optional(mode.id))
                }
            }
            .labelsHidden()
            .fixedSize()
            .help(display.currentMode.map { "\($0.dimensions) logical · \($0.pixelDimensions) pixels" }
                  ?? "Resolution, scaling and refresh rates reported by macOS")
        }
    }

    private func inputControl(_ display: Display) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            switch monitorControls.inputSupport[display.id] {
            case .supported(let state):
                let canSwitch = monitorControls.canSwitchInput(display: display.id)
                HStack {
                    Text("Monitor input")
                    Spacer()
                    Menu(state.current.title) {
                        ForEach(state.choices, id: \.self) { input in
                            Button {
                                pendingInput = (display.id, input, state)
                                disconnectAfterInputSwitch = false
                                Task { await monitorControls.refreshCurrentInput(display: display.id, expected: state) }
                            } label: {
                                if input == state.current {
                                    Label(input.title, systemImage: "checkmark")
                                } else {
                                    Text(input.title)
                                }
                            }
                        }
                    }
                    .fixedSize()
                    .accessibilityLabel("Monitor input")
                    .accessibilityValue(state.current.title)
                    .disabled(!canSwitch)
                }
                if !canSwitch {
                    Text("Keep another Mac display active to switch this input.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                if let request = pendingInput, request.display == display.id, request.state.generation == state.generation, canSwitch {
                    let canDisconnect = DisplayConnection.isAvailable
                        && display.persistentID != nil && request.input != state.current
                    let shouldDisconnect = canDisconnect && disconnectAfterInputSwitch
                    Text("Switch to \(request.input.title)? Make sure that input has an active signal. You can switch back using the monitor’s input menu.")
                        .font(.callout)
                        .fixedSize(horizontal: false, vertical: true)
                    if canDisconnect {
                        Toggle("Move Mac windows off this display", isOn: $disconnectAfterInputSwitch)
                            .help("Disconnects this display from the Mac desktop after the input switch is confirmed.")
                        if shouldDisconnect {
                            Text("To return, select the Mac’s input on the monitor, then click Reconnect.")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                    }
                    HStack {
                        Button("Cancel") { pendingInput = nil }
                        Button(shouldDisconnect ? "Switch & Disconnect" : "Switch Input") {
                            pendingInput = nil
                            Task {
                                let verified = await monitorControls.switchInput(
                                    to: request.input, display: request.display, expected: state
                                )
                                DisplayModel.connectionLog.notice("Display \(request.display): input changed and verified: \(verified); disconnect selected: \(shouldDisconnect)")
                                if verified, shouldDisconnect { model.disconnect(display) }
                            }
                        }
                        .buttonStyle(.borderedProminent)
                    }
                }
            case .probing, nil:
                HStack {
                    Text("Monitor input")
                    Spacer()
                    ProgressView().controlSize(.mini).accessibilityLabel("Checking monitor inputs")
                }
            case .unsupported:
                Text("This connection doesn’t report switchable monitor inputs over DDC/CI.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            if let result = monitorControls.inputNotice[display.id] {
                Text(result)
                    .font(.callout)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    private func layoutControls(_ display: Display) -> some View {
        let references = model.extendedDisplays.filter { $0.id != display.id }
        let reference = references.first(where: { $0.id == referenceID }) ?? references.first

        return Menu("Layout", systemImage: "rectangle.2.swap") {
            if display.isMirrored {
                Button("Stop Mirroring") { model.mirror(display, source: nil) }
            } else if let reference {
                Button("Make Main Display") { model.makeMain(display) }
                Menu("Place Beside \(model.name(for: reference))") {
                    ForEach(DisplayPosition.allCases) { position in
                        Button(position.rawValue) { model.arrange(display, beside: reference, position: position) }
                    }
                }
                if references.count > 1 {
                    Menu("Reference Display") {
                        ForEach(references) { candidate in
                            Button(model.name(for: candidate)) { referenceID = candidate.id }
                        }
                    }
                }
                Menu("Mirror Display") {
                    ForEach(references) { candidate in
                        Button(model.name(for: candidate)) { model.mirror(display, source: candidate) }
                    }
                }
            }
        }
        .fixedSize()
        .controlSize(.small)
    }

    private func disconnectControl(_ display: Display) -> some View {
        let desktopIDs = Set(model.extendedDisplays.map(\.id))
        let canDisconnect = DisplayConnection.canDisconnect(display.id, desktopIDs: desktopIDs)
        let isAvailable = DisplayConnection.isAvailable
        let explanation = isAvailable
            ? "Keep another display active to disconnect this one."
            : "Display disconnect is unavailable on this version of macOS."

        return VStack(alignment: .trailing, spacing: 4) {
            Button("Disconnect from Mac") { model.disconnect(display) }
                .controlSize(.small)
                .disabled(!isAvailable || !canDisconnect)
                .help("Remove this screen from the Mac desktop")
            if !isAvailable || !canDisconnect {
                Text(explanation).font(.caption).foregroundStyle(.secondary)
            }
        }
    }

    private func errorNotice(
        _ message: String, icon: String = "exclamationmark.triangle.fill", dismiss: (() -> Void)? = nil
    ) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 6) {
            Image(systemName: icon)
                .foregroundStyle(icon == "info.circle" ? Color.secondary : .yellow)
                .accessibilityHidden(true)
            Text(message)
                .font(.callout)
                .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 0)
            if let dismiss {
                Button("Dismiss", systemImage: "xmark", action: dismiss)
                    .labelStyle(.iconOnly)
                    .buttonStyle(.borderless)
                    .foregroundStyle(.secondary)
            }
        }
        .padding(8)
        .background(.quaternary.opacity(0.5), in: RoundedRectangle(cornerRadius: 8))
    }

    private var footer: some View {
        HStack {
            Menu("Settings", systemImage: "gearshape") {
                Toggle("Launch at Login", isOn: Binding(get: { launchAtLogin }, set: setLaunchAtLogin))
                Menu("Display Groups") {
                    Button("New Group…") { editGroup(nil) }
                        .disabled(displayGroups.eligibleDisplays.isEmpty)
                    if !displayGroups.groups.isEmpty {
                        Divider()
                        Button("No Active Group") {
                            editingGroup = false
                            displayGroups.select(nil)
                        }
                        ForEach(displayGroups.groups) { group in
                            Button {
                                editingGroup = false
                                displayGroups.select(group)
                            } label: {
                                if group.id == displayGroups.selectedID { Label(group.name, systemImage: "checkmark") }
                                else { Text(group.name) }
                            }
                        }
                    }
                    if let group = displayGroups.selected {
                        Divider()
                        Button("Edit Selected Group…") { editGroup(group) }
                        Button("Delete Selected Group", role: .destructive) {
                            editingGroup = false
                            displayGroups.delete(group)
                        }
                    }
                    Divider()
                    Toggle("Group Shortcuts (⌃⌥⌘ + arrows)", isOn: Binding(
                        get: { displayGroups.shortcutsEnabled }, set: displayGroups.setShortcutsEnabled
                    ))
                }
                .disabled(isBusy)
                Menu(model.isKeepingMacAwake ? "Keep Mac Awake (On)" : "Keep Mac Awake") {
                    Button {
                        model.keepAwakeWhileConnected(to: nil)
                    } label: {
                        if model.keepAwakeDisplayID == nil { Label("Off", systemImage: "checkmark") }
                        else { Text("Off") }
                    }
                    ForEach(model.keepAwakeDisplays) { display in
                        Button {
                            model.keepAwakeWhileConnected(to: display)
                        } label: {
                            let title = "While \(model.name(for: display)) is connected"
                            if display.persistentID == model.keepAwakeDisplayID { Label(title, systemImage: "checkmark") }
                            else { Text(title) }
                        }
                    }
                }
                Toggle("Global Dimming Shortcuts", isOn: Binding(
                    get: { model.shortcutsEnabled }, set: model.setShortcutsEnabled
                ))
                Toggle("Reconnect Shortcut (⌃⌥⌘R)", isOn: Binding(
                    get: { model.reconnectShortcutEnabled }, set: model.setReconnectShortcutEnabled
                ))
                Toggle("Volume Keys Adjust Monitor Speakers", isOn: Binding(
                    get: { monitorControls.volumeKeysEnabled }, set: monitorControls.setVolumeKeysEnabled
                ))
                Button("Reconnect All Displays", action: model.reconnectAll)
                    .disabled(isBusy)
                Button("Reset Software Dimming", action: model.resetDimming)
                Divider()
                Button("Refresh Displays") {
                    model.refresh()
                    monitorControls.refresh(reprobeAll: true)
                }
                Button("Copy Display Diagnostics") {
                    let report = model.displayDiagnostics()
                    let pasteboard = NSPasteboard.general
                    pasteboard.clearContents()
                    if pasteboard.setString(report, forType: .string) {
                        model.connectionNotice = "Display diagnostics copied. Serial numbers and UUIDs are omitted."
                    } else {
                        model.error = "Couldn’t copy display diagnostics."
                    }
                }
                .disabled(isBusy)
                Button("Open macOS Display Settings") {
                    if let url = URL(string: "x-apple.systempreferences:com.apple.Displays-Settings.extension") {
                        NSWorkspace.shared.open(url)
                    }
                }
            }
            .menuStyle(.borderlessButton)
            .fixedSize()
            Menu("Saved Layouts", systemImage: "rectangle.3.group") {
                Button("Save Current Layout…") {
                    layoutName = ""
                    savingLayout = true
                }
                .disabled(model.displays.isEmpty)
                if !model.layoutPresets.isEmpty {
                    Divider()
                    ForEach(model.layoutPresets) { preset in
                        Button(preset.name) { model.applyLayout(preset) }
                    }
                    Menu("Layout Shortcut (⌃⌥⌘L)") {
                        ForEach(model.layoutPresets) { preset in
                            Button {
                                model.setLayoutShortcut(preset)
                            } label: {
                                if model.layoutShortcutPresetID == preset.id {
                                    Label(preset.name, systemImage: "checkmark")
                                } else {
                                    Text(preset.name)
                                }
                            }
                        }
                        if model.layoutShortcutPresetID != nil {
                            Divider()
                            Button("Turn Off Layout Shortcut") { model.setLayoutShortcut(nil) }
                        }
                    }
                    Menu("Delete Layout") {
                        ForEach(model.layoutPresets) { preset in
                            Button(preset.name, role: .destructive) { model.deleteLayout(preset) }
                        }
                    }
                }
            }
            .menuStyle(.borderlessButton)
            .fixedSize()
            .disabled(isBusy)
            Spacer()
            Button("Quit") { NSApplication.shared.terminate(nil) }
                .buttonStyle(.borderless)
                .keyboardShortcut("q")
        }
        .controlSize(.small)
        .padding(.horizontal, 14)
        .padding(.vertical, 8)
    }

    private var confirmation: some View {
        HStack(spacing: 8) {
            VStack(alignment: .leading, spacing: 3) {
                Text("Keep display changes?").font(.callout.bold())
                if let deadline = model.confirmationDeadline {
                    TimelineView(.periodic(from: .now, by: 1)) { context in
                        let remaining = max(0, Int(ceil(deadline.timeIntervalSince(context.date))))
                        Text("Reverting in \(remaining)s")
                            .font(.caption.monospacedDigit())
                            .foregroundStyle(.secondary)
                    }
                }
            }
            Spacer(minLength: 4)
            Button("Revert", action: model.revert)
                .keyboardShortcut(.cancelAction)
            Button("Keep", action: model.keep)
                .buttonStyle(.borderedProminent)
        }
        .padding(8)
        .background(.quaternary.opacity(0.5), in: RoundedRectangle(cornerRadius: 8))
    }

    private func displayDescription(_ display: Display) -> String {
        if display.isMirrored {
            let source = model.displays.first { $0.id == display.mirrorSource }
            return source.map { "Mirroring \(model.name(for: $0))" } ?? "Mirrored display"
        }
        let kind = display.isBuiltIn ? "Built-in" : "External"
        return display.isMain ? "\(kind), main" : kind
    }

    private func saveName(_ display: Display) {
        model.rename(display, to: name)
        editingName = false
    }

    private func saveLayout() {
        model.saveLayout(named: layoutName)
        if model.error == nil { savingLayout = false }
    }

    private func setLaunchAtLogin(_ enabled: Bool) {
        do {
            if enabled {
                try SMAppService.mainApp.register()
                if SMAppService.mainApp.status == .requiresApproval {
                    SMAppService.openSystemSettingsLoginItems()
                }
            } else {
                try SMAppService.mainApp.unregister()
            }
        } catch {
            model.error = error.localizedDescription
        }
        launchAtLogin = SMAppService.mainApp.status == .enabled
    }
}

private struct HiDPIScalingControl: View {
    let choices: [ModeSignature]
    let current: ModeSignature?
    let preview: (ModeSignature) -> Void
    @State private var selection: ModeSignature?

    private var selectedIndex: Int {
        if let selection, let index = choices.firstIndex(of: selection) { return index }
        if let current, let index = choices.firstIndex(of: current) { return index }
        guard let current else { return 0 }
        return choices.indices.min {
            abs(choices[$0].width - current.width) < abs(choices[$1].width - current.width)
        } ?? 0
    }

    var body: some View {
        DisclosureGroup("HiDPI Scaling") {
            let index = selectedIndex
            let mode = choices[index]
            let looksLike = "\(mode.width) × \(mode.height)"
            VStack(alignment: .leading, spacing: 6) {
                if choices.count > 1 {
                    Slider(value: Binding(
                        get: { Double(selectedIndex) },
                        set: { selection = choices[Int($0.rounded())] }
                    ), in: 0...Double(choices.count - 1), step: 1) {
                        Text("HiDPI scaling")
                    }
                    .labelsHidden()
                    .accessibilityValue("Looks like \(looksLike)")
                    HStack {
                        Text("Larger Text")
                        Spacer()
                        Text("More Space")
                    }
                    .font(.caption)
                    .foregroundStyle(.secondary)
                }
                HStack {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("Looks like \(looksLike)")
                        let rate = mode.refreshRate > 0
                            ? "\(mode.refreshRate.formatted(.number.precision(.fractionLength(0...2)))) Hz"
                            : "System refresh"
                        Text("\(mode.pixelWidth) × \(mode.pixelHeight) px · \(rate)")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    Spacer()
                    Button("Preview") { preview(mode) }
                        .disabled(mode == current)
                }
            }
            .padding(.top, 6)
        }
        .onChange(of: current) { selection = nil }
    }
}

private struct HoverRowStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        Row(configuration: configuration)
    }

    private struct Row: View {
        let configuration: Configuration
        @Environment(\.isEnabled) private var enabled
        @State private var hovering = false

        var body: some View {
            configuration.label
                .opacity(enabled ? 1 : 0.5)
                .background(Color.primary.opacity(configuration.isPressed ? 0.12 : enabled && hovering ? 0.07 : 0),
                            in: RoundedRectangle(cornerRadius: 6))
                .onHover { hovering = $0 }
        }
    }
}

// Arrangement preview in the style of System Settings › Displays.
private struct DisplayMap: View {
    let displays: [Display]
    let selectedID: CGDirectDisplayID?
    let select: (CGDirectDisplayID) -> Void
    let move: (Display, CGSize) -> Void
    @State private var drag: (id: CGDirectDisplayID, offset: CGSize)?

    var body: some View {
        GeometryReader { proxy in
            let frames = Dictionary(uniqueKeysWithValues: displays.filter { !$0.isMirrored }.map { ($0.id, $0.bounds) })
            let tiles = DisplayLayout.diagram(frames, in: proxy.size)
            let scale = DisplayLayout.diagramScale(frames, in: proxy.size)
            ForEach(Array(displays.enumerated()), id: \.element.id) { index, display in
                if let tile = tiles[display.id] {
                    screenTile(display, number: index + 1, tile: tile)
                        .offset(drag?.id == display.id ? drag?.offset ?? .zero : .zero)
                        .zIndex(drag?.id == display.id ? 1 : 0)
                        .highPriorityGesture(frames.count > 1 && scale > 0 ? DragGesture(minimumDistance: 4)
                            .onChanged { drag = (display.id, $0.translation) }
                            .onEnded { value in
                                drag = nil
                                move(display, CGSize(
                                    width: value.translation.width / scale, height: value.translation.height / scale
                                ))
                            } : nil)
                }
            }
        }
        .frame(height: 84)
        .padding(10)
        .background(.quaternary.opacity(0.5), in: RoundedRectangle(cornerRadius: 8))
        .accessibilityHidden(true)
    }

    private func screenTile(_ display: Display, number: Int, tile: CGRect) -> some View {
        let selected = display.id == selectedID
        let shape = RoundedRectangle(cornerRadius: 4)
        return Button {
            select(display.id)
        } label: {
            Text(number, format: .number)
                .font(.system(size: 11, weight: .medium))
                .foregroundStyle(selected ? Color.white : Color.secondary)
                .frame(width: tile.width, height: tile.height)
                .background(selected ? Color.accentColor : Color(nsColor: .controlBackgroundColor), in: shape)
                .overlay { shape.strokeBorder(selected ? .clear : Color.primary.opacity(0.15)) }
                .contentShape(shape)
        }
        .buttonStyle(.plain)
        .help("Select display \(number). Drag to rearrange.")
        .position(x: tile.midX, y: tile.midY)
    }
}
