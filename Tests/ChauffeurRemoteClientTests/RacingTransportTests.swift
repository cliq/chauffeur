import Foundation
import Testing
import ChauffeurRemoteProtocol
@testable import ChauffeurRemoteClient

/// A transport the test drives by hand: it only becomes ready, fails or closes when told to.
private final class ManualTransport: RemoteTransport, @unchecked Sendable {
    let events: AsyncStream<RemoteTransportEvent>
    private let continuation: AsyncStream<RemoteTransportEvent>.Continuation
    private let lock = NSLock()
    private var _started = false
    private var _cancelled = false
    private var _sent: [Data] = []

    init() { (events, continuation) = AsyncStream.makeStream(of: RemoteTransportEvent.self, bufferingPolicy: .unbounded) }

    var started: Bool { lock.withLock { _started } }
    var cancelled: Bool { lock.withLock { _cancelled } }
    var sent: [Data] { lock.withLock { _sent } }

    func start() { lock.withLock { _started = true } }
    func send(_ data: Data) async throws { lock.withLock { _sent.append(data) } }
    func cancel() {
        let first: Bool = lock.withLock { defer { _cancelled = true }; return !_cancelled }
        if first { emit(.closed); continuation.finish() }
    }
    func emit(_ event: RemoteTransportEvent) { continuation.yield(event) }
    func fail(_ error: RemoteClientError) { emit(.failed(error)); continuation.finish() }
}

/// Collects a race's events as they arrive.
private final class EventLog: @unchecked Sendable {
    private let lock = NSLock()
    private var _events: [String] = []
    var events: [String] { lock.withLock { _events } }

    init(_ transport: RacingTransport) {
        Task { [self] in
            for await event in transport.events {
                let text: String
                switch event {
                case .ready: text = "ready"
                case .bytes(let data): text = "bytes:\(String(decoding: data, as: UTF8.self))"
                case .failed(let error): text = "failed:\(error)"
                case .closed: text = "closed"
                }
                lock.withLock { _events.append(text) }
            }
        }
    }
}

@MainActor
struct RacingTransportTests {
    @Test func theFirstAddressWinsWhenItAnswersBeforeTheStagger() async throws {
        let (primary, alternate) = (ManualTransport(), ManualTransport())
        let race = RacingTransport(candidates: [primary, alternate], stagger: .seconds(5))
        let log = EventLog(race)
        race.start()
        #expect(primary.started)
        #expect(!alternate.started)

        primary.emit(.ready)
        #expect(await eventually { log.events == ["ready"] })
        primary.emit(.bytes(Data("hi".utf8)))
        try await race.send(Data("out".utf8))
        #expect(await eventually { log.events == ["ready", "bytes:hi"] })
        #expect(primary.sent == [Data("out".utf8)])
        #expect(!alternate.started)
        race.cancel()
        #expect(primary.cancelled)
    }

    @Test func anAlternateStartsAfterTheStaggerAndWinsWhileTheFirstHangs() async throws {
        let (primary, alternate) = (ManualTransport(), ManualTransport())
        let race = RacingTransport(candidates: [primary, alternate], stagger: .milliseconds(20))
        let log = EventLog(race)
        race.start()
        #expect(await eventually { alternate.started })

        alternate.emit(.ready)
        #expect(await eventually { log.events == ["ready"] })
        #expect(primary.cancelled)
        try await race.send(Data("out".utf8))
        #expect(alternate.sent == [Data("out".utf8)])
        #expect(primary.sent.isEmpty)

        // The winner's end is the race's end.
        alternate.fail(.timeout)
        #expect(await eventually { log.events == ["ready", "failed:\(RemoteClientError.timeout)"] })
    }

    @Test func aFastFailureStartsTheAlternatesWithoutWaiting() async {
        let (primary, alternate) = (ManualTransport(), ManualTransport())
        let race = RacingTransport(candidates: [primary, alternate], stagger: .seconds(30))
        _ = EventLog(race)
        race.start()
        primary.fail(.network("refused"))
        #expect(await eventually { alternate.started })
        race.cancel()
    }

    @Test func whenEveryAddressFailsTheFirstAddressErrorIsReported() async {
        let (primary, alternate) = (ManualTransport(), ManualTransport())
        let race = RacingTransport(candidates: [primary, alternate], stagger: .milliseconds(5))
        let log = EventLog(race)
        race.start()
        #expect(await eventually { alternate.started })
        alternate.fail(.authenticationFailed)
        primary.fail(.timeout)
        #expect(await eventually { log.events == ["failed:\(RemoteClientError.timeout)"] })
    }

    @Test func aLateSecondReadyIsCancelled() async {
        let (primary, alternate) = (ManualTransport(), ManualTransport())
        let race = RacingTransport(candidates: [primary, alternate], stagger: .milliseconds(5))
        let log = EventLog(race)
        race.start()
        #expect(await eventually { alternate.started })
        primary.emit(.ready)
        alternate.emit(.ready)
        #expect(await eventually { alternate.cancelled })
        #expect(await eventually { log.events == ["ready"] })
        #expect(!primary.cancelled)
        race.cancel()
    }

    @Test func aSavedHostWithLearnedAddressesConnectsThroughARace() {
        var host = Fixtures.savedHost()
        #expect(RemoteHostSession.makeTransport(for: host) is NetworkTransport)
        host.learnedAddresses = ["10.0.1.80"]
        #expect(RemoteHostSession.makeTransport(for: host) is RacingTransport)
    }
}
