import Foundation

/// A single recording's stop rules, driven serially by the recording coordinator.
/// All events use the same monotonic clock. The coordinator owns timers and releases the microphone on stop.
public struct MinutesStopPolicy: Sendable {
    public typealias Instant = ContinuousClock.Instant

    public enum Reason: Sendable, Equatable {
        case inactivity
        case duration
        case manual
    }

    public struct Warning: Sendable, Equatable {
        public let reason: Reason
        public let deadline: Instant

        fileprivate let sessionID: UUID
        fileprivate let generation: UInt64
        fileprivate let inactivityDeadline: Instant?
        fileprivate let durationDeadline: Instant?
    }

    public enum State: Sendable, Equatable {
        case recording
        case warning(Warning)
        case stopped(Reason)
    }

    public enum Response: Sendable, Equatable {
        case continueRecording
        case stopNow
    }

    private struct Limit: Sendable {
        let warningAt: Instant
        let stopAt: Instant

        init(from start: Instant, after delay: Duration, grace: Duration) {
            warningAt = start.advanced(by: delay)
            stopAt = warningAt.advanced(by: grace)
        }
    }

    public let startedAt: Instant
    public private(set) var state: State = .recording
    private let sessionID = UUID()
    private var warningGeneration: UInt64 = 0
    private var inactivity: Limit?
    private var duration: Limit
    private var evaluatedAt: Instant

    public init(startedAt: Instant, monitorInactivityFromStart: Bool = true) {
        self.startedAt = startedAt
        evaluatedAt = startedAt
        inactivity = monitorInactivityFromStart ? Self.inactivityLimit(from: startedAt) : nil
        duration = Self.durationLimit(from: startedAt)
    }

    /// The next clock boundary, including a second warning becoming eligible while one is visible.
    public var nextTransition: Instant? {
        guard !isStopped else { return nil }
        return [inactivity, duration].compactMap { limit in
            limit.map { evaluatedAt < $0.warningAt ? $0.warningAt : $0.stopAt }
        }.min()
    }

    @discardableResult
    public mutating func advance(to now: Instant) -> State {
        guard !isStopped, now >= evaluatedAt else { return state }
        evaluatedAt = now

        let idleDeadline = inactivity.flatMap { now >= $0.warningAt ? $0.stopAt : nil }
        let durationDeadline = now >= duration.warningAt ? duration.stopAt : nil
        guard let deadline = [idleDeadline, durationDeadline].compactMap({ $0 }).min() else {
            state = .recording
            return state
        }

        let reason: Reason = deadline == durationDeadline ? .duration : .inactivity
        if now >= deadline {
            state = .stopped(reason)
        } else if case .warning(let warning) = state,
                  warning.inactivityDeadline == idleDeadline,
                  warning.durationDeadline == durationDeadline {
            return state
        } else {
            warningGeneration += 1
            state = .warning(Warning(reason: reason, deadline: deadline, sessionID: sessionID,
                                     generation: warningGeneration, inactivityDeadline: idleDeadline,
                                     durationDeadline: durationDeadline))
        }
        return state
    }

    /// Drop unverified time without changing the independent duration check.
    /// A subsequent trusted non-speech observation starts a fresh countdown.
    @discardableResult
    public mutating func suspendInactivity(at now: Instant) -> State {
        guard !isStopped, now >= evaluatedAt else { return state }
        inactivity = nil
        return advance(to: now)
    }

    @discardableResult
    public mutating func speechChanged(isSpeaking: Bool, at now: Instant) -> State {
        guard now >= evaluatedAt else { return state }
        advance(to: now)
        guard !isStopped else { return state }

        if isSpeaking {
            inactivity = nil
        } else if inactivity == nil {
            inactivity = Self.inactivityLimit(from: now)
        }
        return advance(to: now)
    }

    @discardableResult
    public mutating func respond(_ response: Response, to warning: Warning, at now: Instant) -> State {
        guard now >= evaluatedAt else { return state }
        advance(to: now)
        guard case .warning(let displayed) = state, displayed == warning else { return state }
        if response == .stopNow {
            state = .stopped(.manual)
            return state
        }

        if warning.inactivityDeadline != nil { inactivity = Self.inactivityLimit(from: now) }
        if warning.durationDeadline != nil { duration = Self.durationLimit(from: now) }
        return advance(to: now)
    }

    @discardableResult
    public mutating func stop(at now: Instant) -> State {
        guard now >= evaluatedAt else { return state }
        advance(to: now)
        if !isStopped { state = .stopped(.manual) }
        return state
    }

    private var isStopped: Bool {
        if case .stopped = state { return true }
        return false
    }

    private static func inactivityLimit(from instant: Instant) -> Limit {
        Limit(from: instant, after: .seconds(300), grace: .seconds(30))
    }

    private static func durationLimit(from instant: Instant) -> Limit {
        Limit(from: instant, after: .seconds(3_600), grace: .seconds(60))
    }
}
