import SwiftUI
import ChauffeurCore
import ChauffeurRemoteProtocol
import ChauffeurTerminalInterface

struct SettingsView: View {
    @EnvironmentObject private var model: AppModel
    @State private var selectedSet: UUID?
    @State private var newSet = false
    @State private var editedSet: PresetSet?
    @State private var deletingSet: Stored<PresetSet>?
    @State private var confirmingSetDeletion = false
    @State private var deleting = false
    @State private var retention = RetentionSettings()
    var body: some View {
        TabView {
            // App preferences; the Runtime tab is only about the background service.
            Form {
                NotificationSettingsSection()
                GlobalHotkeySettingsSection()
                TerminalLauncherSettings()
                KeepAwakeControls(
                    status: model.snapshot.keepAwake,
                    availability: model.online
                        ? (model.snapshot.keepAwake == nil ? .unsupported : .available)
                        : .disconnected,
                    pending: model.keepAwakeMutationPending,
                    mutationError: model.keepAwakeMutationError,
                    setSettings: { await model.setKeepAwakeSettings($0) },
                    setTimer: { await model.setKeepAwakeTimer(until: $0) }
                )
            }.formStyle(.grouped).tabItem { Label("General", systemImage: "gearshape") }
            BaseAgentPresetsView().tabItem { Label("Agent Presets", systemImage: "terminal") }
            HSplitView {
                VStack(alignment: .leading, spacing: 0) {
                    Text("Teams").font(.headline).padding(.horizontal, 12).padding(.vertical, 10)
                    List(selection: $selectedSet) {
                        ForEach(model.presetSets) { set in
                            HStack { Text(set.name); if set.isDefault { Text("Default").font(.caption).foregroundStyle(.secondary) }; if set.archived { Text("Archived").font(.caption).foregroundStyle(.secondary) } }.tag(set.id)
                                .contextMenu {
                                    Button("Edit Team…") { editedSet = set }
                                    Button("Make Default Team") { makeDefault(set) }.disabled(set.isDefault || set.archived || !model.online)
                                    Button("Delete Team…", role: .destructive) { confirmDelete(set) }.disabled(deleting || !model.online)
                                }
                        }
                    }.listStyle(.sidebar).frame(maxHeight: .infinity)
                    Divider()
                    HStack { Button("Add Team…") { newSet = true }.disabled(!model.online).accessibilityIdentifier("preset-set.add"); if let selectedSet, let set = model.presetSets.first(where: { $0.id == selectedSet }) { Button("Edit…") { editedSet = set }.accessibilityIdentifier("preset-set.edit")
                        if !set.isDefault, !set.archived { Button("Make Default") { makeDefault(set) }.disabled(!model.online).accessibilityIdentifier("preset-set.make-default") }
                        Button(role: .destructive) { confirmDelete(set) } label: { Image(systemName: "trash") }
                            .help("Delete Team…").accessibilityLabel("Delete Team…").accessibilityIdentifier("preset-set.delete").disabled(deleting || !model.online) } }.padding(12)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }.frame(minWidth: 200, idealWidth: 220, maxWidth: 280, maxHeight: .infinity, alignment: .topLeading)
                VStack(alignment: .leading, spacing: 14) {
                    if let selectedSet, let set = model.presetSets.first(where: { $0.id == selectedSet }) {
                        TeamDetailView(set: set)
                    } else {
                        ContentUnavailableView("Choose a team", systemImage: "person.crop.rectangle.stack", description: Text("Create teams such as Personal or Client 1, then choose their configuration directories."))
                            .frame(maxWidth: .infinity, maxHeight: .infinity)
                    }
                }.padding(20).frame(minWidth: 450, maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            }.frame(maxWidth: .infinity, maxHeight: .infinity)
                .tabItem { Label("Teams", systemImage: "person.crop.rectangle.stack") }
            AppearanceSettingsView()
                .tabItem { Label("Appearance", systemImage: "circle.lefthalf.filled") }
            Form {
                Section("Background Service") {
                    ServiceHealthView()
                    LabeledContent("Build", value: AppBuild.current.rawValue)
                    if model.online, let identity = model.runtimeIdentity {
                        LabeledContent(model.runtimeConnectionVerified ? "Verified runtime" : "Custom runtime") {
                            Text(identity.executablePath).font(.caption).textSelection(.enabled)
                        }
                    }
                    HStack {
                        Button("Restart Service") { model.restartService() }.disabled(model.isRestartingService || model.isStoppingService)
                        Button(model.isStoppingService ? "Stopping…" : "Quit Service") { model.stopService() }
                            .disabled(!model.canStopService).accessibilityIdentifier("service.stop")
                        Button("Login Items Settings…") { model.openServiceSettings() }
                    }
                    Text("Quitting the service keeps agents running but pauses updates and coordination. Start it again here or reopen Chauffeur to reconnect.").font(.caption).foregroundStyle(.secondary)
                }
                Section("Retention and Delegation") {
                    Toggle("Keep finished sessions", isOn: $retention.keepFinishedSessions)
                        .accessibilityIdentifier("settings.keep-finished-sessions")
                    Text("When off, successfully exited sessions and closed tabs are removed with their saved history. Failed sessions remain available for diagnosis. When on, finished sessions remain until you delete them.").font(.caption).foregroundStyle(.secondary)
                    Toggle("Close tabs when agents quit", isOn: $retention.closeTabsWhenAgentsQuit)
                        .accessibilityIdentifier("settings.close-tabs-when-agents-quit")
                    Text("When on, an agent that exits successfully closes its tab; a failed one stays for diagnosis. When off, an agent you launched that quits leaves a shell open in its tab, in the same checkout and with its configuration, so you can read its last output and resume the conversation. Delegated workers always end normally.").font(.caption).foregroundStyle(.secondary)
                    Toggle("Ask before an agent removes its own worktree", isOn: $retention.confirmOwnWorktreeRemoval)
                        .accessibilityIdentifier("settings.confirm-own-worktree-removal")
                    Text("An agent that removes the worktree it works in also ends its own session. When on, Chauffeur asks you first, here or on an iPhone showing the session, and the agent keeps running if you decline. When off, or while neither Chauffeur nor an iPhone showing the session is open, the session ends and the worktree is removed a few seconds after the agent asks.").font(.caption).foregroundStyle(.secondary)
                    TextField("Scrollback lines", value: $retention.scrollbackLines, format: .number)
                    TextField("Snapshot budget (bytes)", value: $retention.snapshotBudgetBytes, format: .number)
                    TextField("Completed message history (days)", value: $retention.completedMessageDays, format: .number)
                    Stepper("Live delegated children per parent: \(retention.maxLiveChildren)", value: $retention.maxLiveChildren, in: 1...32)
                    Toggle("Wake idle Codex, Kimi and Antigravity sessions when workers report or awaited messages arrive", isOn: $retention.wakeIdleCoordinators)
                        .accessibilityIdentifier("settings.wake-idle-coordinators")
                    Text("Codex can’t wake itself when a background command finishes. When on, Chauffeur types a one-line reminder into an idle Codex session’s empty prompt when one of its workers reports a result or stops, or when a message it asked to wait for arrives. The session can then end its turn instead of keeping it open to wait. Claude sessions wait with a background command instead.").font(.caption).foregroundStyle(.secondary)
                    Button("Save Settings") { model.perform { _ = try await model.call("saveSettings", try .from(retention)) } }
                    Text("Saved terminal history: \(model.snapshot.snapshotStorage.files) files, \(ByteCountFormatter.string(fromByteCount: Int64(model.snapshot.snapshotStorage.bytes), countStyle: .file)).").font(.caption)
                    Text("History is captured every five seconds while the service is running. Older snapshots are removed to fit the disk budget, starting with ended sessions. Scrollback changes trim saved history immediately and apply to new live terminals. Queued and received messages and native CLI conversations are preserved.").font(.caption).foregroundStyle(.secondary)
                }
                Section("Diagnostics") {
                    Button("Export Diagnostics…") { model.exportDiagnostics() }.disabled(model.isExportingDiagnostics)
                    Text("Exports paths, versions, session state, and error codes. Offline exports use the last received state and include its timestamp.").font(.caption).foregroundStyle(.secondary)
                }
            }.formStyle(.grouped).tabItem { Label("Runtime", systemImage: "gearshape.2") }
            Form { RemoteAccessSettingsSection() }
                .formStyle(.grouped).tabItem { Label("Remote Access", systemImage: "iphone") }
        }.frame(minWidth: 740, idealWidth: 830, maxWidth: .infinity, minHeight: 480, idealHeight: 550, maxHeight: .infinity)
            .onAppear { selectedSet = selectedSet ?? model.presetSets.first?.id; retention = model.snapshot.settings }
            .confirmationDialog("Delete \(deletingSet?.value.name ?? "team")?", isPresented: $confirmingSetDeletion, titleVisibility: .visible) {
                Button("Delete Team", role: .destructive) { deleteSet() }
                Button("Cancel", role: .cancel) { deletingSet = nil }
            } message: {
                Text("Deletes this team and its agent preset definitions. Existing CLI configuration folders and session history are preserved.")
            }
            .sheet(isPresented: $newSet) { PresetSetEditor { id in selectedSet = id; newSet = false } }
            .sheet(item: $editedSet) { set in PresetSetEditor(presetSet: set) { id in selectedSet = id; editedSet = nil } }
    }
    /// Flags the team as default; the runtime clears the flag on the previous default.
    private func makeDefault(_ set: PresetSet) {
        var value = set; value.isDefault = true
        let version = model.snapshot.store.presetSets.first { $0.value.id == set.id }?.version
        model.perform { try await model.save("savePresetSet", value, version: version) }
    }

    private func confirmDelete(_ set: PresetSet) {
        let projects = model.projects.filter { $0.presetSetID == set.id }
        guard projects.isEmpty else {
            model.error = "Switch these projects to another team before deleting: " + projects.map(\.name).sorted().joined(separator: ", ")
            return
        }
        deletingSet = model.snapshot.store.presetSets.first { $0.value.id == set.id }
        confirmingSetDeletion = deletingSet != nil
    }
    private func deleteSet() {
        guard let target = deletingSet, !deleting else { return }
        deleting = true
        Task {
            defer { deleting = false; deletingSet = nil }
            do {
                _ = try await model.call("deletePresetSet", .object(["setID": .string(target.value.id.uuidString), "version": .string(target.version)]))
                try await model.refresh()
                if selectedSet == target.value.id { selectedSet = model.presetSets.first?.id }
            } catch { model.error = error.localizedDescription }
        }
    }

}

/// Agent presets of one team. A plain scroll view instead of `List`: the
/// table-backed list mis-measured freshly inserted multi-line rows and clipped
/// them to a single control, and it offered no way to reveal a saved preset.
struct AgentPresetList: View {
    @EnvironmentObject private var model: AppModel
    let set: PresetSet
    @Binding var revealedPresetID: UUID?
    let edit: (AgentPreset) -> Void
    let showSkill: (AgentPreset) -> Void
    private var presets: [AgentPreset] { model.snapshot.store.agents(in: set, includeArchived: true) }
    var body: some View {
        ScrollViewReader { proxy in
            ScrollView {
                VStack(alignment: .leading, spacing: 0) {
                    if presets.isEmpty {
                        Text("No agents available. Create an agent preset in Agent Presets, or choose Add Agent… in Custom mode.").foregroundStyle(.secondary).padding(12)
                    }
                    ForEach(presets) { preset in
                        row(preset).id(preset.id)
                        if preset.id != presets.last?.id { Divider() }
                    }
                }.frame(maxWidth: .infinity, alignment: .leading)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .clipShape(RoundedRectangle(cornerRadius: 6))
            .overlay(RoundedRectangle(cornerRadius: 6).stroke(.separator, lineWidth: 1))
            .accessibilityIdentifier("preset.list")
            .onChange(of: revealedPresetID) { _, id in reveal(id, with: proxy) }
            .onChange(of: presets.map(\.id)) { _, ids in if let id = revealedPresetID, ids.contains(id) { reveal(id, with: proxy) } }
        }
    }
    private func row(_ preset: AgentPreset) -> some View {
        VStack(alignment: .leading, spacing: 5) {
            HStack {
                Text(preset.name).fontWeight(.semibold)
                AgentKindBadge(kind: preset.kind)
                if preset.archived { Text("Archived").font(.caption) }
                Spacer()
                Button("Chauffeur Skill…") { showSkill(preset) }.accessibilityIdentifier("preset-skill-\(preset.id.uuidString)")
                Button(set.agentSelection == .allBase ? "Edit Agent Preset…" : "Edit…") { edit(preset) }.accessibilityIdentifier("preset.edit-\(preset.id.uuidString)")
            }
            Text(preset.configurationDirectory).font(.caption).foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle).textSelection(.enabled)
        }
        .padding(.horizontal, 12).padding(.vertical, 8).frame(maxWidth: .infinity, alignment: .leading)
        .accessibilityElement(children: .contain).accessibilityIdentifier("preset.row-\(preset.id.uuidString)")
    }
    /// The saved preset is in the snapshot before the editor closes; wait for
    /// the sheet to dismiss so the row is laid out before scrolling to it.
    private func reveal(_ id: UUID?, with proxy: ScrollViewProxy) {
        guard let id, presets.contains(where: { $0.id == id }) else { return }
        Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(120))
            withAnimation { proxy.scrollTo(id, anchor: .bottom) }
            revealedPresetID = nil
        }
    }
}

struct AppearanceSettingsView: View {
    @EnvironmentObject private var model: AppModel
    var body: some View {
        Form {
            Section("Appearance") {
                Picker("Theme", selection: $model.appearance) {
                    ForEach(AppAppearance.allCases) { appearance in Text(appearance.label).tag(appearance) }
                }.pickerStyle(.segmented).accessibilityIdentifier("appearance-choice")
                Text("System follows your Mac’s appearance. Changes apply to all Chauffeur windows and terminal default colors.")
                    .font(.caption).foregroundStyle(.secondary)
            }
            Section("Terminal") {
                Picker("Font", selection: $model.terminalStyle.fontFamily) {
                    Text("Default (JetBrains Mono)").tag(String?.none)
                    Divider()
                    ForEach(families, id: \.self) { family in Text(family).tag(String?.some(family)) }
                }.accessibilityIdentifier("terminal-font.family")
                Stepper(value: $model.terminalStyle.fontSize, in: TerminalStyle.fontSizes, step: 1) {
                    LabeledContent("Size", value: "\(Int(model.terminalStyle.fontSize)) pt")
                }.accessibilityIdentifier("terminal-font.size")
                themePicker("Light Mode Colors", dark: false).accessibilityIdentifier("terminal-theme.light")
                themePicker("Dark Mode Colors", dark: true).accessibilityIdentifier("terminal-theme.dark")
                LabeledContent("Background Opacity") {
                    HStack {
                        Slider(value: $model.terminalStyle.backgroundOpacity, in: TerminalStyle.backgroundOpacities, step: 0.05)
                        Text(model.terminalStyle.backgroundOpacity.formatted(.percent.precision(.fractionLength(0))))
                            .monospacedDigit().frame(width: 44, alignment: .trailing)
                    }
                }.accessibilityIdentifier("terminal-background.opacity")
                HStack(spacing: 8) {
                    TerminalStylePreview(colors: model.terminalStyle.colors(dark: false), style: model.terminalStyle, label: "Light")
                    TerminalStylePreview(colors: model.terminalStyle.colors(dark: true), style: model.terminalStyle, label: "Dark")
                }
                Text("Below 100%, the desktop shows through terminal backgrounds, as in Terminal.app. Applies to all terminals immediately and resets any zoom. Use View ▸ Bigger or Smaller (⌘+ and ⌘−) to zoom one terminal until you close it. Colors an agent draws itself stay under that CLI’s control.")
                    .font(.caption).foregroundStyle(.secondary)
            }
            Section("Terminal Colors") {
                Picker("Editing", selection: $editsDark) {
                    Text("Light Mode").tag(false)
                    Text("Dark Mode").tag(true)
                }.pickerStyle(.segmented).accessibilityIdentifier("terminal-colors.mode")
                TerminalColorEditor(style: $model.terminalStyle, dark: editsDark)
                Text("Changing a color switches this mode to Custom. Custom colors replace the previous custom set; they are not saved as a named theme.")
                    .font(.caption).foregroundStyle(.secondary)
            }
        }.formStyle(.grouped)
            .onAppear {
                if families.isEmpty { families = TerminalStyle.monospacedFamilies() }
                editsDark = colorScheme == .dark
            }
    }
    @Environment(\.colorScheme) private var colorScheme
    @State private var families: [String] = []
    @State private var editsDark = false
    /// System, Custom, then the themes whose background suits the mode, then the rest.
    private func themePicker(_ title: String, dark: Bool) -> some View {
        let themes = TerminalThemeCatalog.all
        let selection = Binding<String?>(get: { model.terminalStyle.choice(dark: dark).tag },
                                         set: { model.terminalStyle.select(tag: $0, dark: dark) })
        return Picker(title, selection: selection) {
            Text("System").tag(String?.none)
            Text("Custom").tag(String?.some(TerminalColorChoice.customTag))
            Divider()
            ForEach(themes.filter { $0.isDark == dark }) { theme in Text(theme.name).tag(String?.some(theme.name)) }
            Divider()
            ForEach(themes.filter { $0.isDark != dark }) { theme in Text(theme.name).tag(String?.some(theme.name)) }
        }
    }
}

/// A few lines in the chosen font and one mode's colors.
private struct TerminalStylePreview: View {
    let colors: TerminalColorTheme
    let style: TerminalStyle
    let label: String
    var body: some View {
        let foreground = Color(hex: colors.foreground)
        VStack(alignment: .leading, spacing: 2) {
            Text(label).font(.caption2).foregroundStyle(foreground.opacity(0.6))
            HStack(spacing: 0) {
                Text("~/repo $ ").foregroundStyle(Color(hex: colors.palette[2]))
                Text("git status").foregroundStyle(foreground)
                Text(" ").background(Color(hex: colors.cursor ?? colors.foreground))
            }
            HStack(spacing: 0) {
                ForEach(1..<7, id: \.self) { index in Text("█").foregroundStyle(Color(hex: colors.palette[index])) }
                Text(" 日本語 ").foregroundStyle(foreground)
                Text("café").foregroundStyle(Color(hex: colors.selectionForeground ?? colors.foreground))
                    .background(Color(hex: colors.selectionBackground ?? colors.foreground).opacity(0.9))
            }
        }
        .font(style.previewFont).lineLimit(1).padding(8).frame(maxWidth: .infinity, alignment: .leading)
        .background(Color(hex: colors.background).opacity(style.backgroundOpacity), in: RoundedRectangle(cornerRadius: 6))
        .accessibilityHidden(true)
    }
}

/// Color wells for every color of one mode. Any change makes that mode Custom.
private struct TerminalColorEditor: View {
    @Binding var style: TerminalStyle
    let dark: Bool
    private static let ansiNames = ["Black", "Red", "Green", "Yellow", "Blue", "Magenta", "Cyan", "White"]
    var body: some View {
        let colors = style.colors(dark: dark)
        Grid(alignment: .leading, horizontalSpacing: 16, verticalSpacing: 8) {
            GridRow {
                well("Background", colors.background) { $0.background = $1 }
                well("Foreground", colors.foreground) { $0.foreground = $1 }
            }
            GridRow {
                well("Cursor", colors.cursor ?? colors.foreground) { $0.cursor = $1 }
                well("Cursor Text", colors.cursorText ?? colors.background) { $0.cursorText = $1 }
            }
            GridRow {
                well("Selection", colors.selectionBackground ?? colors.foreground) { $0.selectionBackground = $1 }
                well("Selected Text", colors.selectionForeground ?? colors.foreground) { $0.selectionForeground = $1 }
            }
        }
        LabeledContent("Normal") { ansiRow(colors, offset: 0) }
        LabeledContent("Bright") { ansiRow(colors, offset: 8) }
    }
    private func well(_ title: String, _ hex: String, _ apply: @escaping (inout TerminalColorTheme, String) -> Void) -> some View {
        ColorPicker(title, selection: binding(hex) { hex in style.editColors(dark: dark) { apply(&$0, hex) } }, supportsOpacity: false)
            .accessibilityIdentifier("terminal-colors.\(title.lowercased().replacingOccurrences(of: " ", with: "-"))")
    }
    private func ansiRow(_ colors: TerminalColorTheme, offset: Int) -> some View {
        HStack(spacing: 6) {
            ForEach(0..<8, id: \.self) { index in
                ColorPicker(Self.ansiNames[index], selection: binding(colors.palette[offset + index]) { hex in
                    style.editColors(dark: dark) { $0.palette[offset + index] = hex }
                }, supportsOpacity: false)
                .labelsHidden().help("\(offset == 0 ? "" : "Bright ")\(Self.ansiNames[index])")
                .accessibilityIdentifier("terminal-colors.ansi-\(offset + index)")
            }
        }
    }
    /// Only a real change reaches `set`, so opening a well does not turn the mode Custom.
    private func binding(_ hex: String, set: @escaping (String) -> Void) -> Binding<Color> {
        Binding(get: { Color(hex: hex) }, set: { color in
            let next = NSColor(color).terminalHex
            if next != hex.lowercased() { set(next) }
        })
    }
}

private extension TerminalStyle {
    var previewFont: Font {
        let size = CGFloat(fontSize)
        if let fontFamily, let font = NSFont(name: fontFamily, size: size) { return Font(font) }
        return Font(NSFont(name: "JetBrains Mono", size: size) ?? .monospacedSystemFont(ofSize: size, weight: .regular))
    }
}

private extension Color {
    /// `#rrggbb`; black when malformed.
    init(hex: String) {
        let value = UInt32(hex.drop { $0 == "#" }, radix: 16) ?? 0
        self.init(.sRGB, red: Double(value >> 16 & 0xff) / 255, green: Double(value >> 8 & 0xff) / 255, blue: Double(value & 0xff) / 255)
    }
}

struct PresetSetEditor: View {
    @EnvironmentObject private var model: AppModel
    @Environment(\.dismiss) private var dismiss
    var presetSet: PresetSet?
    let completion: (UUID) -> Void
    @State private var name = ""
    @State private var selection: AgentSelection = .allBase
    @State private var directories: [CLIKind: String] = [:]
    @State private var archived = false
    @State private var isDefault = false
    /// The link browser's bundle ID and Chromium profile directory; empty for the default browser or profile.
    @State private var browserID = ""
    @State private var profileDirectory = ""
    @State private var browsers: [InstalledBrowser] = []
    @State private var profiles: [ChromiumProfiles.Profile] = []
    @State private var version: String?
    @State private var failure: String?
    @State private var saving = false
    @State private var previewing = false
    @State private var newTeamID = UUID()
    @State private var copies: [CLIKind: SetupAgentPair] = Dictionary(uniqueKeysWithValues: Self.kinds.map {
        ($0, SetupAgentPair(kind: $0, executable: $0.rawValue, choice: .existing, destinationPath: ""))
    })
    private static let kinds = CLIKind.allCases.filter(\.isAgent)
    private var busy: Bool { saving || previewing }
    var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            Text(presetSet == nil ? "Add Team" : "Edit Team").font(.title2)
            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    HStack {
                        Text("Name")
                        TextField("Name", text: $name).labelsHidden().accessibilityIdentifier("preset-set.name")
                    }
                    Picker("Agents", selection: $selection) {
                        Text("Use all agent presets").tag(AgentSelection.allBase)
                        Text("Custom").tag(AgentSelection.custom)
                    }.accessibilityIdentifier("team.agent-selection")
                    Text(selection == .allBase ? "Agent preset changes apply automatically to future launches." : "Add independent copies of agent presets and customize them.").font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                    ForEach(Self.kinds, id: \.self) { kind in
                        if kind.supportsConfigurationFolders {
                            directoryField(kind, value: Binding(get: { directories[kind] ?? "" }, set: { directories[kind] = $0 }))
                            if presetSet == nil {
                                NewTeamConfigurationView(pair: Binding(get: { copies[kind]! }, set: { copies[kind] = $0 }),
                                    directory: Binding(get: { directories[kind] ?? "" }, set: { directories[kind] = $0 }),
                                    busy: $previewing, failure: $failure, teamName: name)
                            }
                        } else if let note = kind.configurationFolderNote {
                            VStack(alignment: .leading, spacing: 2) {
                                Text(kind.configurationFolderLabel).fontWeight(.medium)
                                Text(note).font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                            }
                        }
                    }
                    Text("Leave a directory blank to use the agent’s normal default. These values also apply to new shell terminals.").font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                    linkBrowserFields
                    if presetSet != nil {
                        Toggle("Archived", isOn: $archived).disabled(isDefault)
                    }
                    Toggle("Default team", isOn: $isDefault).disabled(presetSet?.isDefault == true).accessibilityIdentifier("preset-set.default-team")
                    if presetSet?.isDefault == true { Text("Make another team the default to change this.").font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true) }
                }
                // Native focus rings extend beyond the controls' layout bounds.
                .padding(4)
            }.disabled(busy)
            if let failure { Text(failure).foregroundStyle(.red).fixedSize(horizontal: false, vertical: true) }
            HStack {
                Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction).disabled(busy); Spacer()
                Button(saving ? "Saving…" : (presetSet == nil ? "Add Team" : "Save")) { save() }
                    .keyboardShortcut(.defaultAction)
                    .disabled(busy || !model.online || name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                    .accessibilityIdentifier("preset-set.save")
            }
        }.frame(width: 552, height: presetSet == nil ? 610 : 520, alignment: .leading).padding(24)
            .interactiveDismissDisabled(busy)
            .onAppear { selection = presetSet?.agentSelection ?? .allBase; directories = Dictionary(uniqueKeysWithValues: Self.kinds.map { ($0, presetSet?.configurationDirectories?[$0.rawValue] ?? "") }); name = presetSet?.name ?? ""; archived = presetSet?.archived ?? false; isDefault = presetSet?.isDefault ?? model.presetSets.allSatisfy(\.archived); browsers = InstalledBrowser.all(); browserID = presetSet?.linkBrowser?.bundleID ?? ""; profileDirectory = presetSet?.linkBrowser?.profileDirectory ?? ""; profiles = InstalledBrowser.profiles(browserID); version = model.snapshot.store.presetSets.first { $0.value.id == presetSet?.id }?.version }
    }
    private func save() {
        guard !busy else { return }
        saving = true; failure = nil
        var value = presetSet ?? PresetSet(name: name, agentSelection: selection)
        if presetSet == nil { value.id = newTeamID }
        value.agentSelection = selection
        // Other agents' directories are kept until this editor shows them.
        var configured = value.configurationDirectories ?? [:]
        for (kind, directory) in directories { configured[kind.rawValue] = (directory as NSString).expandingTildeInPath }
        value.configurationDirectories = configured
        value.name = name; value.archived = archived; value.isDefault = isDefault
        value.linkBrowser = browserID.isEmpty ? nil : LinkBrowser(bundleID: browserID, profileDirectory: profileDirectory.isEmpty ? nil : profileDirectory)
        Task {
            defer { saving = false }
            do {
                if presetSet == nil {
                    let created = Self.kinds.compactMap { copies[$0] }.filter { $0.choice == .create }
                    _ = try await model.call("addTeam", .object([
                        "record": try .from(value), "configurations": try .from(created)
                    ]))
                    try await model.refresh()
                } else {
                    try await model.save("savePresetSet", value, version: version)
                }
                completion(value.id); dismiss()
            } catch {
                let copyNote = presetSet == nil && copies.values.contains(where: { $0.choice == .create })
                    ? " Any configuration folders already created are preserved. Retry with the same settings, or use those folders as existing configurations." : ""
                failure = error.localizedDescription + copyNote
            }
        }
    }

    private var linkBrowserFields: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("Links").fontWeight(.medium)
            Picker("Open links in", selection: $browserID) {
                Text("Default Browser").tag("")
                ForEach(browsers) { Text($0.name).tag($0.bundleID) }
                if !browserID.isEmpty, !browsers.contains(where: { $0.bundleID == browserID }) {
                    Text("\(browserID) (not installed)").tag(browserID)
                }
            }.accessibilityIdentifier("team.link-browser")
            if !profiles.isEmpty {
                Picker("Profile", selection: $profileDirectory) {
                    Text("Last Used").tag("")
                    ForEach(profiles) { Text($0.label).tag($0.directory) }
                }.accessibilityIdentifier("team.link-browser-profile")
            }
            Text("Web links opened from this team’s terminals go to this browser. Other links open in their usual app.").font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
        }
        .onChange(of: browserID) { _, id in
            profiles = InstalledBrowser.profiles(id)
            if !profiles.contains(where: { $0.directory == profileDirectory }) { profileDirectory = "" }
        }
    }

    private func directoryField(_ kind: CLIKind, value: Binding<String>) -> some View {
        let title = kind.configurationFolderLabel
        let variable = ShellAgentEnvironment.variableName(for: kind) ?? ""
        return VStack(alignment: .leading, spacing: 6) {
            VStack(alignment: .leading, spacing: 2) {
                Text(title).fontWeight(.medium)
                Text(variable).font(.caption.monospaced()).foregroundStyle(.secondary)
                if let note = kind.configurationFolderNote { Text(note).font(.caption).foregroundStyle(.secondary) }
            }
            HStack {
                TextField(title, text: value).labelsHidden()
                    .accessibilityIdentifier("team.\(variable)")
                    .frame(minWidth: 0, maxWidth: .infinity)
                Button("Choose…") {
                    if let path = FilePanels.directory(title: "Choose \(title)", startingAt: FileManager.default.homeDirectoryForCurrentUser, showsHiddenFiles: true) { value.wrappedValue = path }
                }
            }
        }.frame(maxWidth: .infinity, alignment: .leading)
    }
}

struct PresetEditor: View {
    @EnvironmentObject private var model: AppModel
    @Environment(\.dismiss) private var dismiss
    let setID: UUID
    var preset: AgentPreset?
    var completion: ((UUID) -> Void)? = nil
    @State private var name = ""
    @State private var kind: CLIKind = .codex
    @State private var executable = "codex"
    @State private var arguments = ""
    @State private var archived = false
    @State private var version: String?
    @State private var failure: String?
    @State private var confirmingDeletion = false
    @State private var deleting = false
    private var teamName: String? { model.presetSets.first { $0.id == setID }?.name }
    private var title: String {
        let action = preset == nil ? "Create Agent Preset" : "Edit Agent Preset"
        return teamName.map { "\(action) (\($0))" } ?? action
    }
    /// A blank custom name falls back to the agent's own name.
    private var effectiveName: String {
        let custom = name.trimmingCharacters(in: .whitespacesAndNewlines)
        return custom.isEmpty ? kind.displayName : custom
    }
    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text(title).font(.title2).accessibilityIdentifier("preset.title")
            Form {
                Picker("Agent", selection: $kind) { ForEach(AgentProviders.all, id: \.kind) { Text($0.displayName).tag($0.kind) } }
                    .accessibilityIdentifier("preset.agent")
                    .onChange(of: kind) { _, value in if AgentProviders.all.contains(where: { $0.defaultExecutable == executable }) { executable = value.defaultExecutable } }
                TextField("Name", text: $name, prompt: Text(kind.displayName)).accessibilityIdentifier("preset.name")
                Text("Optional. Leave blank to name the agent preset “\(kind.displayName)”.").font(.caption).foregroundStyle(.secondary)
                if let directory = preset?.configurationDirectoryOverride {
                    LabeledContent("Configuration", value: directory).textSelection(.enabled)
                    Text("Configuration directory comes from the agent preset.").font(.caption).foregroundStyle(.secondary)
                } else {
                    Text("Configuration directory comes from the team.").font(.caption).foregroundStyle(.secondary)
                }
                if preset != nil { Toggle("Archived", isOn: $archived) }
            }
            PresetLaunchOptionsEditor(rawArguments: $arguments, kind: kind)
            Text("Launch arguments").font(.headline)
            ArgumentEditor(text: $arguments).frame(height: 84)
                .clipShape(RoundedRectangle(cornerRadius: 6))
                .overlay(RoundedRectangle(cornerRadius: 6).stroke(.separator, lineWidth: 1))
            Text("Separate options with spaces or newlines. Quote values containing spaces, for example: --model \"model name\". Shell variables and commands are not expanded.").font(.caption).foregroundStyle(.secondary)
            if let failure { Text(failure).foregroundStyle(.red) }
            HStack {
                Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction)
                if preset != nil {
                    Button("Delete…", role: .destructive) { confirmingDeletion = true }
                        .disabled(deleting || version == nil).accessibilityIdentifier("preset.delete")
                }
                Spacer()
                Button("Save Agent Preset") {
                    var value = preset ?? AgentPreset(setID: setID, name: effectiveName, kind: kind, executable: executable, configurationDirectory: "")
                    value.name = effectiveName; value.kind = kind; value.executable = executable; value.configurationDirectory = ""
                    value.archived = archived; value.integration = .unverified
                    Task { do { value.rawArguments = arguments; if let parsed = try? ArgumentText.parse(arguments) { value.arguments = parsed }; try value.validate(); try await model.save("savePreset", value, version: version); completion?(value.id); dismiss() } catch { failure = error.localizedDescription } }
                }.keyboardShortcut(.defaultAction).accessibilityIdentifier("preset.save")
            }
        }.padding(24).frame(width: 650)
            .confirmationDialog("Delete \(preset?.name ?? "agent preset")?", isPresented: $confirmingDeletion, titleVisibility: .visible) {
                Button("Delete Agent Preset", role: .destructive) { delete() }
                Button("Cancel", role: .cancel) {}
            } message: {
                Text("Removes this agent from \(teamName ?? "the team"). Its CLI configuration folder and session history are preserved. To keep it but hide it from launches, archive it instead.")
            }
            .onAppear { name = preset?.name ?? ""; kind = preset?.kind ?? .codex; executable = preset?.executable ?? "codex"; arguments = preset.map { $0.rawArguments ?? ArgumentText.format($0.arguments) } ?? ""; archived = preset?.archived ?? false; version = model.snapshot.store.presets.first { $0.value.id == preset?.id }?.version }
    }
    private func delete() {
        guard let preset, let version else { return }
        deleting = true
        Task {
            defer { deleting = false }
            do {
                _ = try await model.call("deletePreset", .object(["presetID": .string(preset.id.uuidString), "version": .string(version)]))
                try await model.refresh()
                dismiss()
            } catch { failure = error.localizedDescription }
        }
    }
}
