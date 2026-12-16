import Foundation
import os

nonisolated enum InteractionTrace {
    static let log = OSLog(subsystem: "com.easy.EasyMacTool", category: .pointsOfInterest)

    static func begin(_ name: StaticString) -> OSSignpostID {
        guard log.signpostsEnabled else { return .invalid }
        let id = OSSignpostID(log: log)
        os_signpost(.begin, log: log, name: name, signpostID: id)
        return id
    }

    static func end(_ name: StaticString, _ id: OSSignpostID) {
        guard id != .invalid else { return }
        os_signpost(.end, log: log, name: name, signpostID: id)
    }
}

/// Preserves the screenshot trigger API used across asynchronous capture paths.
nonisolated struct CaptureTriggerContext: Sendable {
    enum Source: String, Sendable {
        case keyboardShortcut = "keyboard-shortcut"
        case doubleCommand = "double-command"
        case menu
        case countdown
        case programmatic
    }

    let trace: CaptureLatencyTrace

    init(
        source: Source,
        eventUptime: TimeInterval = ProcessInfo.processInfo.systemUptime
    ) {
        self.trace = CaptureLatencyTrace(
            sessionID: UUID(),
            source: source,
            eventUptime: eventUptime
        )
    }

    func mark(_ stage: CaptureLatencyTrace.Stage) {
        trace.mark(stage)
    }

    func finish(_ outcome: CaptureLatencyTrace.Outcome) {
        trace.finish(outcome)
    }
}

/// One correlated interval per trigger, including time spent waiting for the UI.
nonisolated final class CaptureLatencyTrace: @unchecked Sendable {
    enum Stage: String, Sendable {
        case carbonEventReceived = "carbon-event-received"
        case doubleCommandDetected = "double-command-detected"
        case mainRunLoopCallback = "main-run-loop-callback"
        case handleTrigger = "handle-trigger"
        case startCapture = "start-capture"
        case overlayInitialized = "overlay-initialized"
        case activateRequested = "activate-requested"
        case backgroundPreparationStarted = "background-preparation-started"
        case windowEnumerationReady = "window-enumeration-ready"
        case windowEnumerationApplied = "window-enumeration-applied"
        case snapshotCaptureStarted = "snapshot-capture-started"
        case snapshotResultReady = "snapshot-result-ready"
        case snapshotResultApplied = "snapshot-result-applied"
        case overlayOrderedFront = "overlay-ordered-front"
        case firstDrawCompleted = "first-draw-completed"
        case firstFrame = "first-frame"
    }

    enum Outcome: String, Sendable {
        case presented
        case cancelled
        case superseded
        case failed
        case ignored
        case rerouted
    }

    private let id: OSSignpostID
    private let start: TimeInterval
    private let lock = NSLock()
    private var finished = false

    init(sessionID _: UUID, source: CaptureTriggerContext.Source, eventUptime: TimeInterval) {
        id = InteractionTrace.begin("Capture")
        start = eventUptime
        if id != .invalid {
            os_signpost(.event, log: InteractionTrace.log, name: "Trigger", signpostID: id,
                        "%{public}s", source.rawValue)
        }
    }

    func mark(_ stage: Stage) {
        guard id != .invalid else { return }
        os_signpost(.event, log: InteractionTrace.log, name: "CaptureStage", signpostID: id,
                    "%{public}s %.2f ms", stage.rawValue, (ProcessInfo.processInfo.systemUptime - start) * 1000)
    }

    func finish(_ outcome: Outcome) {
        guard id != .invalid else { return }
        lock.withLock {
            guard !finished else { return }
            finished = true
            os_signpost(.end, log: InteractionTrace.log, name: "Capture", signpostID: id,
                        "%{public}s", outcome.rawValue)
        }
    }
}
