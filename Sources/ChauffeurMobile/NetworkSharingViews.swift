import SwiftUI
import ChauffeurRemoteProtocol
import ChauffeurRemoteClient

/// Settings → Share Network with Agents: lets agents on the connected Mac make HTTP requests through this
/// phone, from sessions whose terminal the phone controls.
struct NetworkSharingSection: View {
    var model: MobileAppModel
    @AppStorage("chauffeur.networkSharing.duration") private var duration: NetworkSharingDuration = .oneHour

    var body: some View {
        let settings = model.networkSharing
        Section {
            Toggle("Share Network with Agents", isOn: Binding(
                get: { settings.isActive() },
                set: { on in
                    var updated = settings
                    updated.enabled = on
                    updated.expiresAt = on ? duration.expiry() : nil
                    model.setNetworkSharing(updated)
                }
            ))
            .accessibilityIdentifier("settings.networkSharing")
            Picker("Addresses", selection: Binding(
                get: { settings.scope },
                set: { scope in
                    var updated = settings
                    updated.scope = scope
                    model.setNetworkSharing(updated)
                }
            )) {
                Text("Private Only").tag(NetworkSharingScope.privateAddresses)
                Text("Any Address").tag(NetworkSharingScope.anyAddress)
            }
            .accessibilityIdentifier("settings.networkSharing.scope")
            Picker("Turn Off After", selection: Binding(
                get: { duration },
                set: { newValue in
                    duration = newValue
                    // Restart the clock when sharing is already on.
                    guard settings.isActive() else { return }
                    var updated = settings
                    updated.expiresAt = newValue.expiry()
                    model.setNetworkSharing(updated)
                }
            )) {
                ForEach(NetworkSharingDuration.allCases) { Text($0.label).tag($0) }
            }
            NavigationLink {
                NetworkLogView(model: model)
            } label: {
                LabeledContent("Recent Requests", value: "\(model.networkLog.count)")
            }
        } header: {
            Text("Network Sharing")
        } footer: {
            Text(footer(settings))
        }
    }

    private func footer(_ settings: NetworkSharingSettings) -> String {
        let scope = settings.scope == .privateAddresses
            ? "Requests can reach private and link-local addresses only."
            : "Requests can reach any address, including the internet."
        guard settings.isActive() else {
            return "Lets agents on this Mac make HTTP requests through this iPhone, from sessions whose terminal is open here with the app in the foreground. " + scope
        }
        let until = settings.expiresAt.map { "On until \($0.formatted(date: .omitted, time: .shortened))." } ?? "On until the app quits."
        return until + " Agents in sessions whose terminal is open here can make HTTP requests through this iPhone. " + scope
    }
}

/// The agent requests this phone made, newest first.
struct NetworkLogView: View {
    var model: MobileAppModel

    var body: some View {
        List {
            if model.networkLog.isEmpty {
                ContentUnavailableView("No requests yet", systemImage: "antenna.radiowaves.left.and.right",
                                       description: Text("Requests agents make through this iPhone appear here."))
            }
            ForEach(model.networkLog) { entry in
                VStack(alignment: .leading, spacing: 4) {
                    HStack {
                        Text(entry.method).font(.caption.monospaced().bold())
                        Text(entry.url).font(.caption.monospaced()).lineLimit(2).truncationMode(.middle)
                    }
                    HStack {
                        if let status = entry.status {
                            Text("\(status)").foregroundStyle((200..<400).contains(status) ? Color.green : Color.orange)
                        } else if let error = entry.error {
                            Text(error).foregroundStyle(.red).lineLimit(3)
                        }
                        Spacer()
                        Text(entry.date.formatted(date: .omitted, time: .standard))
                    }
                    .font(.caption)
                    if let title = entry.sessionTitle {
                        Text(title).font(.caption2).foregroundStyle(.secondary)
                    }
                }
                .accessibilityElement(children: .combine)
            }
        }
        .navigationTitle("Recent Requests")
        .navigationBarTitleDisplayMode(.inline)
    }
}
