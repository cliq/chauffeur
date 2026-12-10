import Foundation

/// Reaches one Mac through whichever of its addresses answers first, such as Ethernet and Wi-Fi.
///
/// The first candidate starts at once, the others after `stagger` or as soon as every started
/// candidate has failed. An unreachable address only fails at the connect deadline, so trying
/// them one after another would stall every connection that skips the first. The first `.ready`
/// wins: the others are cancelled and the winner's events pass through unchanged. The race fails
/// only when every candidate failed, with the first candidate's error, since it is the address the
/// user chose.
///
/// Each candidate's `events` is consumed here and nowhere else.
public final class RacingTransport: RemoteTransport, @unchecked Sendable {
    public static let defaultStagger: Duration = .milliseconds(750)

    public let events: AsyncStream<RemoteTransportEvent>

    private let continuation: AsyncStream<RemoteTransportEvent>.Continuation
    private let candidates: [any RemoteTransport]
    private let stagger: Duration
    private let lock = NSLock()
    private var startedCount = 0
    private var failures: [Int: RemoteClientError] = [:]
    private var winner: Int?
    private var isFinished = false
    private var staggerTask: Task<Void, Never>?
    private var readers: [Task<Void, Never>] = []

    public init(candidates: [any RemoteTransport], stagger: Duration = RacingTransport.defaultStagger) {
        precondition(!candidates.isEmpty, "RacingTransport needs at least one candidate")
        (events, continuation) = AsyncStream.makeStream(of: RemoteTransportEvent.self, bufferingPolicy: .unbounded)
        self.candidates = candidates
        self.stagger = stagger
    }

    public func start() {
        let shouldStart: Bool = lock.withLock {
            guard startedCount == 0, !isFinished else { return false }
            return true
        }
        guard shouldStart else { return }
        startCandidates(upTo: 1)
        guard candidates.count > 1 else { return }
        let stagger = self.stagger
        let task = Task { [weak self] in
            try? await Task.sleep(for: stagger)
            guard !Task.isCancelled, let self else { return }
            self.startCandidates(upTo: self.candidates.count)
        }
        lock.withLock { staggerTask = task }
    }

    public func send(_ data: Data) async throws {
        let index: Int? = lock.withLock { isFinished ? nil : winner }
        guard let index else { throw RemoteClientError.disconnected }
        try await candidates[index].send(data)
    }

    public func cancel() {
        guard finish(with: .closed) else { return }
        for candidate in candidates { candidate.cancel() }
    }

    // MARK: Race

    /// Starts every candidate below `limit` that has not started yet.
    private func startCandidates(upTo limit: Int) {
        let range: Range<Int>? = lock.withLock {
            guard !isFinished, winner == nil, startedCount < limit else { return nil }
            let range = startedCount..<min(limit, candidates.count)
            startedCount = range.upperBound
            return range
        }
        guard let range else { return }
        for index in range {
            let candidate = candidates[index]
            let reader = Task { [weak self] in
                for await event in candidate.events {
                    guard let self else { return }
                    self.handle(event, from: index)
                }
            }
            lock.withLock { readers.append(reader) }
            candidate.start()
        }
    }

    private func handle(_ event: RemoteTransportEvent, from index: Int) {
        switch event {
        case .ready:
            let won: Bool = lock.withLock {
                guard !isFinished, winner == nil else { return false }
                winner = index
                return true
            }
            guard won else {
                candidates[index].cancel()
                return
            }
            lock.withLock { staggerTask }?.cancel()
            for (other, candidate) in candidates.enumerated() where other != index { candidate.cancel() }
            continuation.yield(.ready)
        case .bytes(let data):
            if isWinner(index) { continuation.yield(.bytes(data)) }
        case .failed(let error):
            if isWinner(index) { finish(with: .failed(error)) } else { lose(index, error) }
        case .closed:
            if isWinner(index) { finish(with: .closed) } else { lose(index, .disconnected) }
        }
    }

    private func isWinner(_ index: Int) -> Bool {
        lock.withLock { winner == index && !isFinished }
    }

    /// Records a candidate that failed before any won. Once every started one has failed the
    /// rest start without waiting; once all have failed the race fails.
    private func lose(_ index: Int, _ error: RemoteClientError) {
        enum Next { case nothing, startRest, fail(RemoteClientError) }
        let next: Next = lock.withLock {
            guard !isFinished, winner == nil else { return .nothing }
            failures[index] = error
            if failures.count == candidates.count { return .fail(failures[0] ?? error) }
            if failures.count == startedCount { return .startRest }
            return .nothing
        }
        switch next {
        case .nothing:
            break
        case .startRest:
            startCandidates(upTo: candidates.count)
        case .fail(let error):
            finish(with: .failed(error))
        }
    }

    /// Emits the terminal event once and finishes the stream.
    @discardableResult
    private func finish(with event: RemoteTransportEvent) -> Bool {
        let task: Task<Void, Never>?? = lock.withLock {
            guard !isFinished else { return .none }
            isFinished = true
            return .some(staggerTask)
        }
        guard case .some(let staggerTask) = task else { return false }
        staggerTask?.cancel()
        continuation.yield(event)
        continuation.finish()
        return true
    }
}
