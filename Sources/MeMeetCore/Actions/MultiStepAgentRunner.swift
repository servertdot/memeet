import Foundation
import CoreGraphics

/// Lifecycle and progress events emitted by `MultiStepAgentRunner` during an Observe → Act → Verify run.
public enum AgentStepEvent: Equatable, Sendable {
    case started(goal: String, maxSteps: Int)
    case observing(step: Int, maxSteps: Int, appName: String)
    case executing(step: Int, maxSteps: Int, plan: VoiceActionPlan)
    case stepCompleted(AgentStepRecord)
    case checkpointRequired(step: Int, maxSteps: Int, plan: VoiceActionPlan)
    case finished(message: String, steps: [AgentStepRecord], cardOutput: String?)
    case failed(error: String, steps: [AgentStepRecord])
    case cancelled(steps: [AgentStepRecord])
}

/// Cancellable, checkpoint-aware Observe → Act → Verify orchestrator for multi-step macOS Voice Agent tasks.
/// Uses dependency-injected closures so both live macOS execution and deterministic unit tests share the exact same loop.
public final class MultiStepAgentRunner: @unchecked Sendable {
    public typealias ObserveUIHandler = @Sendable () async -> UIInspectionSnapshot
    public typealias ObserveVisionHandler = @Sendable () async -> VisionWindowSnapshot?
    public typealias PlanTurnHandler = @Sendable (
        _ goal: String,
        _ stepIndex: Int,
        _ maxSteps: Int,
        _ history: [AgentStepRecord],
        _ uiSnapshot: UIInspectionSnapshot,
        _ meetings: [RetrievedMeetingContext]
    ) async throws -> AgentTurnDirective
    public typealias PlanTurnWithVisionHandler = @Sendable (
        _ goal: String,
        _ stepIndex: Int,
        _ maxSteps: Int,
        _ history: [AgentStepRecord],
        _ uiSnapshot: UIInspectionSnapshot,
        _ meetings: [RetrievedMeetingContext],
        _ visionSnapshot: VisionWindowSnapshot?
    ) async throws -> AgentTurnDirective
    public typealias ExecuteActionHandler = @Sendable (
        _ plan: VoiceActionPlan,
        _ uiSnapshot: UIInspectionSnapshot
    ) async throws -> VoiceActionExecutionOutcome
    public typealias ExecuteActionWithVisionHandler = @Sendable (
        _ plan: VoiceActionPlan,
        _ uiSnapshot: UIInspectionSnapshot,
        _ visionWindowFrame: CGRect?
    ) async throws -> VoiceActionExecutionOutcome
    public typealias FetchMeetingHandler = @Sendable (_ id: Int64) -> RetrievedMeetingContext?
    public typealias SleepHandler = @Sendable (_ ms: UInt64) async -> Void

    public static let maxTotalActions = 14

    public static let defaultSleep: SleepHandler = { ms in
        guard ms > 0 else { return }
        try? await Task.sleep(nanoseconds: ms * 1_000_000)
    }

    public static let defaultObserveUI: ObserveUIHandler = {
        await Task.detached(priority: .userInitiated) {
            UIInspectorEngine.captureFrontmostWindow()
        }.value
    }

    public static let defaultObserveVision: ObserveVisionHandler = {
        await Task.detached(priority: .userInitiated) {
            VisionScreenCapture.captureFrontmostWindow()
        }.value
    }

    private let observeUI: ObserveUIHandler
    private let observeVision: ObserveVisionHandler
    private let planTurnWithVision: PlanTurnWithVisionHandler
    private let executeActionWithVision: ExecuteActionWithVisionHandler
    private let fetchMeetingById: FetchMeetingHandler?
    private let sleepMs: SleepHandler

    private struct CheckpointDecision: Sendable {
        let approved: Bool
        let overridePlan: VoiceActionPlan?
    }

    private let stateLock = NSLock()
    private var _isCancelled = false
    private var pendingCheckpointContinuation: CheckedContinuation<CheckpointDecision, Never>?

    /// Designated Vision-aware initializer that forwards captured `VisionWindowSnapshot?`
    /// to planning and `windowFrame: CGRect?` to action execution.
    public init(
        observeUI: @escaping ObserveUIHandler = MultiStepAgentRunner.defaultObserveUI,
        observeVision: @escaping ObserveVisionHandler = MultiStepAgentRunner.defaultObserveVision,
        planTurnWithVision: @escaping PlanTurnWithVisionHandler,
        executeActionWithVision: @escaping ExecuteActionWithVisionHandler,
        fetchMeetingById: FetchMeetingHandler? = nil,
        sleepMs: @escaping SleepHandler = MultiStepAgentRunner.defaultSleep
    ) {
        self.observeUI = observeUI
        self.observeVision = observeVision
        self.planTurnWithVision = planTurnWithVision
        self.executeActionWithVision = executeActionWithVision
        self.fetchMeetingById = fetchMeetingById
        self.sleepMs = sleepMs
    }

    /// Source-compatible initializer for Accessibility-only callers and existing tests.
    public convenience init(
        observeUI: @escaping ObserveUIHandler = MultiStepAgentRunner.defaultObserveUI,
        planTurn: @escaping PlanTurnHandler,
        executeAction: @escaping ExecuteActionHandler,
        fetchMeetingById: FetchMeetingHandler? = nil,
        sleepMs: @escaping SleepHandler = MultiStepAgentRunner.defaultSleep
    ) {
        self.init(
            observeUI: observeUI,
            observeVision: Self.defaultObserveVision,
            planTurnWithVision: { goal, stepIndex, maxSteps, history, uiSnapshot, meetings, _ in
                try await planTurn(goal, stepIndex, maxSteps, history, uiSnapshot, meetings)
            },
            executeActionWithVision: { plan, uiSnapshot, _ in
                try await executeAction(plan, uiSnapshot)
            },
            fetchMeetingById: fetchMeetingById,
            sleepMs: sleepMs
        )
    }

    private var isCancelled: Bool {
        if Task.isCancelled { return true }
        stateLock.lock()
        defer { stateLock.unlock() }
        return _isCancelled
    }

    /// Resumes a suspended safety checkpoint continuation (thread-safe and idempotent).
    public func resumeCheckpoint(approved: Bool, overridePlan: VoiceActionPlan? = nil) {
        let continuation: CheckedContinuation<CheckpointDecision, Never>? = {
            stateLock.lock()
            defer { stateLock.unlock() }
            let pending = pendingCheckpointContinuation
            pendingCheckpointContinuation = nil
            return pending
        }()
        continuation?.resume(returning: CheckpointDecision(approved: approved, overridePlan: overridePlan))
    }

    /// Cancels the running loop and immediately unblocks any pending checkpoint continuation.
    public func cancel() {
        let continuation: CheckedContinuation<CheckpointDecision, Never>? = {
            stateLock.lock()
            defer { stateLock.unlock() }
            _isCancelled = true
            let pending = pendingCheckpointContinuation
            pendingCheckpointContinuation = nil
            return pending
        }()
        continuation?.resume(returning: CheckpointDecision(approved: false, overridePlan: nil))
    }

    /// Runs the Observe → Act → Verify loop until completion, cancellation, safety cap, or error.
    public func run(
        goal: String,
        maxSteps: Int = 6,
        confirmActions: Bool = true,
        initialMeetings: [RetrievedMeetingContext] = [],
        visionFallbackEnabled: Bool = false,
        onEvent: @escaping @Sendable (AgentStepEvent) -> Void
    ) async {
        let effectiveMaxSteps = max(1, maxSteps)
        onEvent(.started(goal: goal, maxSteps: effectiveMaxSteps))

        var history: [AgentStepRecord] = []
        var loadedMeetings = initialMeetings
        var lastFingerprint: String? = nil
        var consecutiveStalls = 0
        var totalActionsExecuted = 0
        var lastCardOutput: String? = nil
        var latestVisionSnapshot: VisionWindowSnapshot? = nil
        var forceVisionNextTurn = false

        for step in 1...effectiveMaxSteps {
            if isCancelled {
                onEvent(.cancelled(steps: history))
                return
            }

            let uiSnap = await observeUI()
            if isCancelled {
                onEvent(.cancelled(steps: history))
                return
            }

            if visionFallbackEnabled {
                let shouldCaptureVision = forceVisionNextTurn
                    || VisionScreenCapture.shouldTriggerVisionFallback(snapshot: uiSnap, command: goal)
                forceVisionNextTurn = false
                if shouldCaptureVision {
                    latestVisionSnapshot = await observeVision()
                    if isCancelled {
                        onEvent(.cancelled(steps: history))
                        return
                    }
                } else {
                    latestVisionSnapshot = nil
                }
            } else {
                latestVisionSnapshot = nil
                forceVisionNextTurn = false
            }

            onEvent(.observing(step: step, maxSteps: effectiveMaxSteps, appName: uiSnap.appName))

            var fingerprint = UIInspectorEngine.snapshotFingerprint(uiSnap)
            if let visionSnap = latestVisionSnapshot {
                fingerprint += "|vision:\(visionSnap.imageWidth)x\(visionSnap.imageHeight):\(visionSnap.byteCount)"
            }
            if step > 1 && fingerprint == lastFingerprint {
                consecutiveStalls += 1
                if consecutiveStalls >= 2 {
                    history.append(
                        AgentStepRecord(
                            stepNumber: step,
                            tool: "observe",
                            summary: "UI unchanged",
                            outcome: "Window UI did not change; try a hotkey/alternative or conclude with [[DONE]]",
                            succeeded: false
                        )
                    )
                }
            } else {
                consecutiveStalls = 0
            }
            lastFingerprint = fingerprint

            let directive: AgentTurnDirective
            do {
                directive = try await planTurnWithVision(
                    goal,
                    step,
                    effectiveMaxSteps,
                    history,
                    uiSnap,
                    loadedMeetings,
                    latestVisionSnapshot
                )
            } catch {
                if isCancelled || error is CancellationError {
                    onEvent(.cancelled(steps: history))
                    return
                }
                onEvent(.failed(error: error.localizedDescription, steps: history))
                return
            }

            if isCancelled {
                onEvent(.cancelled(steps: history))
                return
            }

            switch directive {
            case .done(let message):
                onEvent(.finished(message: message, steps: history, cardOutput: lastCardOutput))
                return

            case .needMeeting(let id):
                if loadedMeetings.contains(where: { $0.meetingId == id }) {
                    let record = AgentStepRecord(
                        stepNumber: step,
                        tool: "fetch_meeting",
                        summary: "Loaded meeting #\(id)",
                        outcome: "Meeting #\(id) already in context",
                        succeeded: true
                    )
                    history.append(record)
                    onEvent(.stepCompleted(record))
                } else if let fetched = fetchMeetingById?(id) {
                    loadedMeetings.insert(fetched, at: 0)
                    let record = AgentStepRecord(
                        stepNumber: step,
                        tool: "fetch_meeting",
                        summary: "Loaded meeting #\(id)",
                        outcome: "Loaded \"\(fetched.title)\"",
                        succeeded: true
                    )
                    history.append(record)
                    onEvent(.stepCompleted(record))
                } else {
                    let record = AgentStepRecord(
                        stepNumber: step,
                        tool: "fetch_meeting",
                        summary: "Loaded meeting #\(id)",
                        outcome: "Meeting #\(id) was not found",
                        succeeded: false
                    )
                    history.append(record)
                    onEvent(.stepCompleted(record))
                }
                continue

            case .actions(let batch):
                for plan in batch {
                    if isCancelled {
                        onEvent(.cancelled(steps: history))
                        return
                    }

                    if totalActionsExecuted >= Self.maxTotalActions {
                        onEvent(
                            .finished(
                                message: L10n.tr(
                                    "Reached max actions (\(Self.maxTotalActions))",
                                    ru: "Достигнут лимит действий (\(Self.maxTotalActions))"
                                ),
                                steps: history,
                                cardOutput: lastCardOutput
                            )
                        )
                        return
                    }

                    var effectivePlan = plan
                    if (confirmActions && effectivePlan.risk == .medium) || effectivePlan.partialMatch != nil {
                        let checkpointPlan = effectivePlan
                        let decision = await waitForCheckpoint {
                            onEvent(.checkpointRequired(step: step, maxSteps: effectiveMaxSteps, plan: checkpointPlan))
                        }
                        if !decision.approved || isCancelled {
                            onEvent(.cancelled(steps: history))
                            return
                        }
                        effectivePlan = (decision.overridePlan ?? effectivePlan).confirmedPlan()
                    }

                    onEvent(.executing(step: step, maxSteps: effectiveMaxSteps, plan: effectivePlan))

                    do {
                        let outcome: VoiceActionExecutionOutcome
                        do {
                            outcome = try await executeActionWithVision(
                                effectivePlan,
                                uiSnap,
                                latestVisionSnapshot?.windowFrame
                            )
                        } catch VoiceActionError.partialMatchConfirmationRequired(let suggestedPlan) {
                            let decision = await waitForCheckpoint {
                                onEvent(.checkpointRequired(step: step, maxSteps: effectiveMaxSteps, plan: suggestedPlan))
                            }
                            if !decision.approved || isCancelled {
                                onEvent(.cancelled(steps: history))
                                return
                            }
                            effectivePlan = (decision.overridePlan ?? suggestedPlan).confirmedPlan()
                            onEvent(.executing(step: step, maxSteps: effectiveMaxSteps, plan: effectivePlan))
                            outcome = try await executeActionWithVision(
                                effectivePlan,
                                uiSnap,
                                latestVisionSnapshot?.windowFrame
                            )
                        }

                        totalActionsExecuted += 1
                        if let card = outcome.cardOutput, !card.isEmpty {
                            lastCardOutput = card
                        }
                        let record = AgentStepRecord(
                            stepNumber: step,
                            tool: effectivePlan.tool,
                            summary: effectivePlan.summary,
                            outcome: outcome.toastMessage,
                            succeeded: true
                        )
                        history.append(record)
                        onEvent(.stepCompleted(record))

                        if effectivePlan.tool == "inspect_screen_vision" && visionFallbackEnabled {
                            forceVisionNextTurn = true
                            break
                        }
                    } catch {
                        if isCancelled || error is CancellationError {
                            onEvent(.cancelled(steps: history))
                            return
                        }
                        totalActionsExecuted += 1
                        let record = AgentStepRecord(
                            stepNumber: step,
                            tool: effectivePlan.tool,
                            summary: effectivePlan.summary,
                            outcome: "Error: \(error.localizedDescription)",
                            succeeded: false
                        )
                        history.append(record)
                        onEvent(.stepCompleted(record))
                        // Stop executing further actions in this batch so the next turn re-observes & recovers.
                        break
                    }

                    let delay = VoiceActionEngine.defaultPostActionDelayMs(for: effectivePlan.tool)
                    if delay > 0 && !isCancelled {
                        await sleepMs(delay)
                    }
                }
            }
        }

        onEvent(
            .finished(
                message: L10n.tr(
                    "Reached max steps (\(effectiveMaxSteps))",
                    ru: "Достигнут лимит шагов (\(effectiveMaxSteps))"
                ),
                steps: history,
                cardOutput: lastCardOutput
            )
        )
    }

    private func waitForCheckpoint(onArmed: @escaping @Sendable () -> Void) async -> CheckpointDecision {
        await withTaskCancellationHandler {
            await withCheckedContinuation { (continuation: CheckedContinuation<CheckpointDecision, Never>) in
                let cancelImmediately: Bool = {
                    stateLock.lock()
                    defer { stateLock.unlock() }
                    if _isCancelled || Task.isCancelled {
                        return true
                    }
                    pendingCheckpointContinuation = continuation
                    return false
                }()
                if cancelImmediately {
                    continuation.resume(returning: CheckpointDecision(approved: false, overridePlan: nil))
                } else {
                    onArmed()
                }
            }
        } onCancel: { [weak self] in
            self?.cancel()
        }
    }
}
