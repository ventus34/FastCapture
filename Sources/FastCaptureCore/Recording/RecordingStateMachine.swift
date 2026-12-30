import Foundation

public enum RecordingState: Equatable, Sendable {
    case idle
    case starting
    case recording(url: URL)
    case stopping
    case error(String)

    public var isRecording: Bool {
        if case .recording = self { return true }
        return false
    }

    public var isBusy: Bool {
        switch self {
        case .starting, .recording, .stopping: return true
        case .idle, .error: return false
        }
    }

    public var displayText: String {
        switch self {
        case .idle: return "Idle"
        case .starting: return "Starting…"
        case .recording: return "Recording"
        case .stopping: return "Finalizing…"
        case .error(let msg): return "Error: \(msg)"
        }
    }
}

public enum RecordingStateTransitionError: LocalizedError, Equatable, Sendable {
    case invalidTransition(from: String, event: String)

    public var errorDescription: String? {
        switch self {
        case .invalidTransition(let from, let event):
            return "Invalid recording transition '\(event)' from state '\(from)'."
        }
    }
}

/// Pure, testable recording lifecycle state machine.
public struct RecordingStateMachine: Sendable {
    public private(set) var state: RecordingState = .idle

    public init() {}

    public mutating func beginStarting() throws {
        switch state {
        case .idle, .error:
            state = .starting
        default:
            throw RecordingStateTransitionError.invalidTransition(from: state.displayText, event: "start")
        }
    }

    public mutating func markRecording(outputURL: URL) throws {
        guard state == .starting else {
            throw RecordingStateTransitionError.invalidTransition(from: state.displayText, event: "started")
        }
        state = .recording(url: outputURL)
    }

    public mutating func beginStopping() throws {
        guard case .recording = state else {
            throw RecordingStateTransitionError.invalidTransition(from: state.displayText, event: "stop")
        }
        state = .stopping
    }

    public mutating func finishStopped() throws {
        guard state == .stopping || state == .starting else {
            throw RecordingStateTransitionError.invalidTransition(from: state.displayText, event: "stopped")
        }
        state = .idle
    }

    public mutating func fail(_ message: String) {
        state = .error(message)
    }

    public mutating func resetError() {
        if case .error = state {
            state = .idle
        }
    }
}
