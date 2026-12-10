import Foundation
import Testing
import ChauffeurRemoteProtocol
@testable import ChauffeurRemoteClient

struct CredentialStoreTests {
    @Test func inMemoryKeepsSeveralMacsAndReplacesByHostID() throws {
        let store = InMemoryCredentialStore()
        #expect(try store.loadAll().isEmpty)

        let first = Fixtures.savedHost()
        var second = Fixtures.savedHost()
        second.hostID = UUID(); second.name = "studio"
        try store.save(first)
        try store.save(second)
        #expect(try store.loadAll().map(\.hostID) == [first.hostID, second.hostID])

        // Re-pairing a Mac keeps its place in the list.
        var repaired = first
        repaired.port = 60000
        try store.save(repaired)
        #expect(try store.loadAll().map(\.port) == [60000, second.port])

        try store.remove(hostID: first.hostID)
        #expect(try store.loadAll() == [second])
        try store.remove(hostID: UUID())
        #expect(try store.loadAll() == [second])
    }

    @Test func savedHostSurvivesJSONEncoding() throws {
        let host = Fixtures.savedHost()
        let data = try JSONEncoder().encode(host)
        #expect(try JSONDecoder().decode(SavedHost.self, from: data) == host)
    }

    /// The shape builds before learned addresses wrote to the keychain and the file store.
    static let preAddressJSON = """
    {"hostID":"11111111-1111-1111-1111-111111111111","name":"Mac","host":"10.0.1.7","port":51847,\
    "remoteAccessKey":"q6ur","deviceID":"22222222-2222-2222-2222-222222222222","deviceToken":"token","pairedAt":0}
    """

    @Test func hostsSavedBeforeAddressesWereLearnedStillLoad() throws {
        let list = try JSONDecoder().decode([SavedHost].self, from: Data("[\(Self.preAddressJSON)]".utf8))
        #expect(list.map(\.host) == ["10.0.1.7"])
        #expect(list.first?.learnedAddresses == [])
        #expect(list.first?.deviceToken == "token")

        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("chauffeur-cred-\(UUID())")
        defer { try? FileManager.default.removeItem(at: dir) }
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let legacy = dir.appendingPathComponent("saved-host.json")
        try Data(Self.preAddressJSON.utf8).write(to: legacy)
        let store = FileCredentialStore(url: dir.appendingPathComponent("saved-hosts.json"), legacyURL: legacy)
        let loaded = try store.loadAll()
        #expect(loaded.count == 1)
        #expect(loaded.first?.learnedAddresses == [])

        // Learning and saving round-trips the new field.
        try store.saveAll(loaded.map { $0.learning(["10.0.1.80"]) })
        #expect(try store.loadAll().first?.candidateAddresses == ["10.0.1.7", "10.0.1.80"])
    }

    @Test func learningAddressesKeepsTheTypedHostFirstAndAccumulates() {
        var host = Fixtures.savedHost()
        host.host = "10.0.1.7"
        let docked = host.learning(["10.0.1.7", "10.0.1.80"])
        #expect(docked.host == "10.0.1.7")
        #expect(docked.learnedAddresses == ["10.0.1.80"])

        // A report without an address keeps it, behind the reported ones.
        let travelling = docked.learning(["192.168.0.20", " ", "10.0.1.80"])
        #expect(travelling.learnedAddresses == ["192.168.0.20", "10.0.1.80"])
        #expect(travelling.learning([]).learnedAddresses == travelling.learnedAddresses)

        let many = host.learning((1...10).map { "10.0.2.\($0)" })
        #expect(many.learnedAddresses.count == SavedHost.learnedAddressLimit)
        #expect(many.learnedAddresses.first == "10.0.2.1")
    }

    @Test func hostInfoFromAnOlderHostHasNoAddresses() throws {
        let json = #"{"hostID":"11111111-1111-1111-1111-111111111111","hostName":"Mac","runtimeVersion":"1","build":"release","protocolVersion":1,"capabilities":[]}"#
        let info = try JSONDecoder().decode(HostInfo.self, from: Data(json.utf8))
        #expect(info.addresses == nil)
    }

    @Test func pendingOperationsAreJournaledPerMac() throws {
        let defaults = try #require(UserDefaults(suiteName: "chauffeur-journal-\(UUID())"))
        let (first, second, shared) = (UUID(), UUID(), UUID())
        UserDefaultsOperationJournal(defaults: defaults).record(shared)
        UserDefaultsOperationJournal.migrateSharedJournal(to: first, defaults: defaults)
        #expect(UserDefaultsOperationJournal.forHost(first, defaults: defaults).pendingKeys() == [shared])
        #expect(UserDefaultsOperationJournal(defaults: defaults).pendingKeys().isEmpty)

        UserDefaultsOperationJournal.forHost(second, defaults: defaults).record(UUID())
        #expect(UserDefaultsOperationJournal.forHost(first, defaults: defaults).pendingKeys() == [shared])
    }
}

struct FileAndFallbackCredentialStoreTests {
    private func sampleHost(name: String = "Mac") -> SavedHost {
        SavedHost(hostID: UUID(), name: name, host: "10.0.0.2", port: 51847, remoteAccessKey: Data(repeating: 7, count: 32),
                  deviceID: UUID(), deviceToken: "token", pairedAt: Date(timeIntervalSince1970: 1_000))
    }

    @Test func fileStoreRoundTripsAndRemovesItsFileWhenEmpty() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("chauffeur-cred-\(UUID())")
        defer { try? FileManager.default.removeItem(at: dir) }
        let url = dir.appendingPathComponent("saved-hosts.json")
        let store = FileCredentialStore(url: url)
        #expect(try store.loadAll().isEmpty)
        let hosts = [sampleHost(), sampleHost(name: "Studio")]
        try store.saveAll(hosts)
        #expect(try store.loadAll() == hosts)
        #expect(try FileManager.default.attributesOfItem(atPath: url.path)[.posixPermissions] as? Int == 0o600)
        try store.saveAll([])
        #expect(try store.loadAll().isEmpty)
        #expect(!FileManager.default.fileExists(atPath: url.path))
    }

    @Test func fileStoreReadsTheSingleMacOfEarlierBuildsUntilTheNextSave() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("chauffeur-cred-\(UUID())")
        defer { try? FileManager.default.removeItem(at: dir) }
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let legacy = sampleHost()
        let legacyURL = dir.appendingPathComponent("saved-host.json")
        try JSONEncoder().encode(legacy).write(to: legacyURL)

        let store = FileCredentialStore(url: dir.appendingPathComponent("saved-hosts.json"))
        #expect(try store.loadAll() == [legacy])
        #expect(FileManager.default.fileExists(atPath: legacyURL.path))
        let added = sampleHost(name: "Studio")
        try store.save(added)
        #expect(try store.loadAll() == [legacy, added])
        #expect(!FileManager.default.fileExists(atPath: legacyURL.path))
    }

    @Test func corruptFileIsReported() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("chauffeur-cred-\(UUID())")
        defer { try? FileManager.default.removeItem(at: dir) }
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let url = dir.appendingPathComponent("saved-hosts.json")
        try Data("not json".utf8).write(to: url)
        #expect(throws: CredentialStoreError.corruptData) { try FileCredentialStore(url: url).loadAll() }
    }

    private final class FailingStore: CredentialStore {
        let status: OSStatus
        init(status: OSStatus) { self.status = status }
        func loadAll() throws -> [SavedHost] { throw CredentialStoreError.keychain(status) }
        func saveAll(_ hosts: [SavedHost]) throws { throw CredentialStoreError.keychain(status) }
    }

    @Test func fallsBackOnlyForMissingEntitlement() throws {
        let host = sampleHost()
        let fallback = InMemoryCredentialStore()
        let store = FallbackCredentialStore(primary: FailingStore(status: FallbackCredentialStore.missingEntitlement), fallback: fallback)
        try store.save(host)
        #expect(try store.loadAll() == [host])

        let strict = FallbackCredentialStore(primary: FailingStore(status: -25300), fallback: InMemoryCredentialStore())
        #expect(throws: CredentialStoreError.keychain(-25300)) { try strict.save(host) }
    }
}
