import Foundation

struct OperationTimeoutError: Error, LocalizedError {
    let seconds: TimeInterval
    var errorDescription: String? { "timed out after \(seconds)s" }
}

/// Runs `operation` against a wall-clock timer and resumes as soon as either finishes, so an
/// operation that ignores cancellation cannot hold the caller up. Whichever side loses is
/// cancelled (the timer when the operation wins, the operation when the timer wins).
/// Cancelling the caller also cancels the operation and throws `CancellationError`, so a
/// discarded dictation segment does not keep the speech model busy.
public func raceWithTimeout<T: Sendable>(
    seconds: TimeInterval,
    operation: @escaping @Sendable () async throws -> T
) async throws -> T {
    let box = RaceGateBox<T>()
    return try await withTaskCancellationHandler {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<T, Error>) in
            let gate = RaceGate<T>(continuation)
            box.set(gate)
            gate.track(Task {
                do { gate.finish(.success(try await operation())) }
                catch { gate.finish(.failure(error)) }
            })
            gate.track(Task {
                do { try await Task.sleep(nanoseconds: UInt64(max(0, seconds) * 1_000_000_000)) }
                catch { return }  // cancelled: the operation already won
                gate.finish(.failure(OperationTimeoutError(seconds: seconds)))
            })
            // The caller may have been cancelled before the gate was published to `onCancel`.
            if Task.isCancelled { gate.finish(.failure(CancellationError())) }
        }
    } onCancel: {
        box.get()?.finish(.failure(CancellationError()))
    }
}

/// Hands the gate to the cancellation handler, which may run on another thread.
private final class RaceGateBox<T: Sendable>: @unchecked Sendable {
    private let lock = NSLock()
    private var gate: RaceGate<T>?
    func set(_ gate: RaceGate<T>) { lock.lock(); self.gate = gate; lock.unlock() }
    func get() -> RaceGate<T>? { lock.lock(); defer { lock.unlock() }; return gate }
}

/// Resumes a continuation at most once and cancels every tracked task when that happens.
private final class RaceGate<T: Sendable>: @unchecked Sendable {
    private let lock = NSLock()
    private var continuation: CheckedContinuation<T, Error>?
    private var tasks: [Task<Void, Never>] = []
    private var finished = false

    init(_ continuation: CheckedContinuation<T, Error>) {
        self.continuation = continuation
    }

    func track(_ task: Task<Void, Never>) {
        lock.lock()
        let alreadyFinished = finished
        if !alreadyFinished { tasks.append(task) }
        lock.unlock()
        if alreadyFinished { task.cancel() }
    }

    func finish(_ result: Result<T, Error>) {
        lock.lock()
        let c = continuation
        continuation = nil
        finished = true
        let toCancel = tasks
        tasks = []
        lock.unlock()
        guard let c else { return }
        toCancel.forEach { $0.cancel() }
        c.resume(with: result)
    }
}
