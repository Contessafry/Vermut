import Foundation

/// Snapshot the runner feeds into the success heuristic (no Wine / AppKit).
public struct FindConfigurationObservation: Sendable, Equatable {
    public var processAlive: Bool
    /// True once the game process has been observed in this attempt.
    /// Absence before that is "not started yet", not an exit.
    public var processSeen: Bool
    public var aliveSeconds: TimeInterval
    public var hasRealWindow: Bool
    public var logText: String

    public init(
        processAlive: Bool,
        aliveSeconds: TimeInterval,
        hasRealWindow: Bool,
        logText: String,
        processSeen: Bool? = nil
    ) {
        self.processAlive = processAlive
        self.processSeen = processSeen ?? processAlive
        self.aliveSeconds = aliveSeconds
        self.hasRealWindow = hasRealWindow
        self.logText = logText
    }
}

public enum FindConfigurationVerdict: Sendable, Equatable {
    case keepWaiting
    case failed(String)
    case candidate

    public var isFailed: Bool {
        if case .failed = self { return true }
        return false
    }
}

/// Pure success / failure rules for one find-configuration attempt.
public enum FindConfigurationSuccess {
    /// Markers that mean the title died in graphics / player init (black screen still possible without these).
    public static let fatalMarkers: [String] = [
        "InitializeEngineGraphics failed",
        "Failed to initialize player",
        "Failed to initialize the player",
        "Failed to create D3D11 device",
        "DXGI_ERROR_UNSUPPORTED",
        "err:d3d:wined3d_adapter",
        "wine: Unhandled page fault",
        "err:seh:start_debugger"
    ]

    public static func evaluate(
        _ observation: FindConfigurationObservation,
        threshold: TimeInterval = FindConfigurationSettings.default.aliveThreshold
    ) -> FindConfigurationVerdict {
        let clamped = FindConfigurationSettings.clampThreshold(threshold)
        if let marker = firstFatalMarker(in: observation.logText) {
            return .failed("Fatal log marker: \(marker)")
        }
        if !observation.processAlive {
            // Steam can take tens of seconds to spawn the game after -applaunch.
            // Only call that an exit after the process was seen alive.
            if observation.processSeen {
                return .failed("Game process exited after \(Int(observation.aliveSeconds))s")
            }
            return .keepWaiting
        }
        if observation.aliveSeconds >= clamped, observation.hasRealWindow {
            return .candidate
        }
        return .keepWaiting
    }

    public static func firstFatalMarker(in text: String) -> String? {
        guard !text.isEmpty else { return nil }
        for marker in fatalMarkers {
            if text.range(of: marker, options: .caseInsensitive) != nil {
                return marker
            }
        }
        return nil
    }

    public static func containsFatalMarker(_ text: String) -> Bool {
        firstFatalMarker(in: text) != nil
    }
}


/// Tracks when the game process first appeared in an attempt.
public struct FindConfigurationObserveState: Equatable, Sendable {
    public var firstSeenAt: Date?

    public init(firstSeenAt: Date? = nil) {
        self.firstSeenAt = firstSeenAt
    }

    public var processSeen: Bool { firstSeenAt != nil }

    /// Seconds since the process was first seen, or 0 if it has not appeared yet.
    public mutating func record(processAlive: Bool, now: Date) -> TimeInterval {
        if processAlive, firstSeenAt == nil {
            firstSeenAt = now
        }
        guard let firstSeenAt else { return 0 }
        return now.timeIntervalSince(firstSeenAt)
    }
}

public enum FindConfigurationObserveDecision: Equatable, Sendable {
    case stop
    case finished(FindConfigurationVerdict)
    case pollAgain
}

/// Pure observe-loop policy so the runner can be tested without AppKit.
public enum FindConfigurationObserve {
    /// Evaluate first, then decide whether to wait. Exiting the loop before the
    /// candidate check reported "Timed out" while the game was already alive.
    public static func decide(
        elapsed: TimeInterval,
        threshold: TimeInterval,
        stopRequested: Bool,
        observation: FindConfigurationObservation
    ) -> FindConfigurationObserveDecision {
        if stopRequested {
            return .stop
        }
        let clamped = FindConfigurationSettings.clampThreshold(threshold)
        let verdict = FindConfigurationSuccess.evaluate(observation, threshold: clamped)
        if verdict.isFailed || verdict == .candidate {
            return .finished(verdict)
        }
        // Appearance grace: time since launch. After the process is seen, the
        // success clock is `aliveSeconds` (time since first seen).
        let clock = observation.processSeen ? observation.aliveSeconds : elapsed
        if clock >= clamped {
            return .finished(verdict)
        }
        return .pollAgain
    }
}
