import SwiftUI
import ChauffeurRemoteProtocol
import ChauffeurRemoteClient

/// 01 / Connect to Mac. Paired Macs are listed to choose from; a new one pairs with a code.
struct ConnectView: View {
    @Bindable var model: MobileAppModel
    @State private var host = ""
    @State private var portText = String(MobileAppModel.defaultPort)
    @State private var showPairing = false
    @State private var pairingAnother = false

    private var port: Int {
        Int(portText.trimmingCharacters(in: .whitespaces)) ?? MobileAppModel.defaultPort
    }

    private var canPair: Bool {
        !host.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && !model.isPairing
    }

    private var showsPairingFields: Bool { model.savedHosts.isEmpty || pairingAnother }

    var body: some View {
        Form {
            Section {
                VStack(alignment: .leading, spacing: 4) {
                    Text("Connect to your Mac")
                        .font(.title2.weight(.semibold))
                    Text("Use the same local network.")
                        .foregroundStyle(.secondary)
                }
                .padding(.vertical, 4)
            }

            if !model.savedHosts.isEmpty {
                Section {
                    ForEach(model.savedHosts) { saved in
                        SavedHostRow(model: model, saved: saved)
                    }
                } header: {
                    Text("Paired Macs")
                } footer: {
                    Text("Tap a Mac to connect. Swipe to forget it.")
                }
            }

            if showsPairingFields {
                Section {
                    TextField("Mac address (e.g. leos-mac.local)", text: $host)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .keyboardType(.URL)
                        .accessibilityIdentifier("connect-host")
                    TextField("Port", text: $portText)
                        .keyboardType(.numberPad)
                        .accessibilityIdentifier("connect-port")
                } header: {
                    Text(model.savedHosts.isEmpty ? "Mac address" : "Pair another Mac")
                } footer: {
                    Text("Enable Remote Access in the Mac's Settings, then pair with the code it shows. Pairing uses port \(String(port + 1)).")
                }
            }

            Section {
                ConnectionStateLabel(state: model.connectionState)
                if let error = model.connectError {
                    Label(error, systemImage: "exclamationmark.triangle.fill")
                        .foregroundStyle(.orange)
                }
                if isProtocolMismatch {
                    Text("Protocol mismatch: the Mac and this iPhone run different Chauffeur builds. Install the same version on both (a Debug phone build pairs with a Debug Mac build on port \(String(MobileAppModel.defaultPort))).")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            } footer: {
                Text("Reachability and pairing errors appear here.")
            }

            Section {
                if showsPairingFields {
                    Button {
                        showPairing = true
                    } label: {
                        HStack {
                            if model.isPairing {
                                ProgressView()
                            }
                            Text(model.isPairing ? "Pairing…" : "Pair with a code")
                        }
                        .frame(maxWidth: .infinity)
                    }
                    .buttonStyle(.borderedProminent)
                    .disabled(!canPair)
                    .accessibilityIdentifier("connect-pair")
                    if pairingAnother {
                        Button("Cancel") { pairingAnother = false }
                            .frame(maxWidth: .infinity)
                    }
                } else {
                    if let saved = model.savedHost {
                        Button {
                            Task { await model.connect() }
                        } label: {
                            HStack {
                                if model.isConnecting {
                                    ProgressView()
                                }
                                Text(model.isConnecting ? "Connecting…" : "Connect to \(saved.name)")
                            }
                            .frame(maxWidth: .infinity)
                        }
                        .buttonStyle(.borderedProminent)
                        .disabled(model.isConnecting)
                        .accessibilityIdentifier("connect-button")
                    }
                    Button("Pair Another Mac…") { pairingAnother = true }
                        .frame(maxWidth: .infinity)
                        .accessibilityIdentifier("connect-pair-another")
                }
            }
            .listRowBackground(Color.clear)
        }
        .navigationTitle("Chauffeur")
        .sheet(isPresented: $showPairing) {
            PairingSheet { code in
                Task {
                    await model.pair(host: host, port: port, code: code)
                    if model.connectError == nil { pairingAnother = false; host = "" }
                }
            }
        }
    }

    private var isProtocolMismatch: Bool {
        let mismatch = RemoteClientError.protocolMismatch(hostVersion: 0, clientVersion: 0).userMessage
        if model.connectError == mismatch { return true }
        if case .unavailable(let message) = model.connectionState, message == mismatch { return true }
        return false
    }
}

/// One paired Mac. The selected Mac shows its connection; tapping any Mac connects to it.
private struct SavedHostRow: View {
    @Bindable var model: MobileAppModel
    let saved: SavedHost

    private var isSelected: Bool { saved.hostID == model.selectedHostID }

    var body: some View {
        Button {
            if isSelected, model.isConnected {
                model.path = [.sessions]
            } else {
                Task { await model.connect(to: saved.hostID) }
            }
        } label: {
            HStack {
                Image(systemName: "desktopcomputer")
                    .font(.title2)
                    .foregroundStyle(.tint)
                VStack(alignment: .leading) {
                    Text(saved.name).font(.headline)
                    Text("\(saved.host):\(String(saved.port))")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    if !saved.learnedAddresses.isEmpty {
                        Text("Also \(saved.learnedAddresses.joined(separator: ", "))")
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                            .truncationMode(.tail)
                    }
                }
                Spacer()
                if isSelected {
                    switch model.connectionState {
                    case .connecting: ProgressView()
                    case .connected: Image(systemName: "circle.fill").font(.caption).foregroundStyle(.green).accessibilityLabel("Connected")
                    default: Image(systemName: "checkmark").foregroundStyle(.tint).accessibilityLabel("Selected")
                    }
                }
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(model.isConnecting)
        .swipeActions {
            Button("Forget", role: .destructive) { model.forget(saved.hostID) }
                .accessibilityIdentifier("connect-forget")
        }
        .contextMenu {
            Button("Forget This Mac", systemImage: "trash", role: .destructive) { model.forget(saved.hostID) }
        }
        .accessibilityIdentifier("saved-host.\(saved.name)")
    }
}

struct ConnectionStateLabel: View {
    let state: HostConnectionState

    var body: some View {
        switch state {
        case .disconnected:
            Label("Not connected", systemImage: "circle")
                .foregroundStyle(.secondary)
        case .connecting:
            HStack {
                ProgressView()
                Text("Connecting…")
            }
        case .connected(let info):
            Label("Connected to \(info.hostName)", systemImage: "circle.fill")
                .foregroundStyle(.green)
        case .unavailable(let message):
            Label(message, systemImage: "exclamationmark.triangle.fill")
                .foregroundStyle(.orange)
        }
    }
}

/// Pairing code entry. Ten Crockford base32 characters shown as XXXX-XXXX-XX.
struct PairingSheet: View {
    var onPair: (String) -> Void

    @Environment(\.dismiss) private var dismiss
    @State private var display = ""

    private var normalizedCode: String? {
        PairingKeyDerivation.normalize(display)
    }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    TextField("XXXX-XXXX-XX", text: $display)
                        .font(.system(.title2, design: .monospaced))
                        .textInputAutocapitalization(.characters)
                        .autocorrectionDisabled()
                        .multilineTextAlignment(.center)
                        .accessibilityIdentifier("pairing-code")
                        .onChange(of: display) { _, newValue in
                            let formatted = Self.format(newValue)
                            if formatted != newValue {
                                display = formatted
                            }
                        }
                } header: {
                    Text("Pairing code")
                } footer: {
                    Text("Open Remote Access in the Mac's Settings and enter the code it shows. The code expires after a few minutes.")
                }

                Section {
                    Button {
                        if let code = normalizedCode {
                            onPair(code)
                            dismiss()
                        }
                    } label: {
                        Text("Pair & connect")
                            .frame(maxWidth: .infinity)
                    }
                    .buttonStyle(.borderedProminent)
                    .disabled(normalizedCode == nil)
                    .accessibilityIdentifier("pairing-submit")
                }
                .listRowBackground(Color.clear)
            }
            .navigationTitle("Pair this device")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }
                }
            }
        }
        .presentationDetents([.medium])
    }

    static func format(_ text: String) -> String {
        let raw = text.uppercased().filter { $0.isLetter || $0.isNumber }.prefix(PairingKeyDerivation.codeLength)
        var result = ""
        for (index, character) in raw.enumerated() {
            if index == 4 || index == 8 {
                result.append("-")
            }
            result.append(character)
        }
        return result
    }
}

#Preview("Saved host") {
    NavigationStack {
        ConnectView(model: .preview(connected: false))
    }
}

#Preview("Manual entry") {
    NavigationStack {
        ConnectView(model: MobileAppModel(
            credentials: InMemoryCredentialStore(),
            makeJournal: { _ in InMemoryOperationJournal() },
            defaults: nil,
            makeTerminalAdapter: MobileAppModel.defaultTerminalAdapterFactory(arguments: ["--fake-terminal"])
        ))
    }
}

#Preview("Pairing sheet") {
    PairingSheet { _ in }
}
