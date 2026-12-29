# Live Action Mode — Shared Engineering Plan & Agent Sync Board

> **Single Source of Truth** for all subagents working on Live Action Mode in MeMeet.
> Every subagent MUST read this file before coding and MUST update its own status section (under `## Agent Work Logs`) when starting and when finishing, noting exact files touched, exported APIs, and any coordination notes.

---

## 1. Product Requirements (Confirmed with User)

1. **Dedicated Toggle Hotkey**: Completely separate from Push-to-Talk, Hands-Free Dictation, and one-shot Voice Command.
   - Default shortcut: **`⌃ ⌥ Space`** (`HotkeyBinding.defaultLiveAction`: `keyCode: 49`, `modifierFlagsRaw: (1 << 18) | (1 << 19)`, `isModifierOnly: false`).
   - Customizable in `Settings → Hotkeys` and accessible from the Menu Bar.
   - Quick-stop single-modifier tap (`isHandsFreeQuickStopModifier`) MUST be disabled while Live Action Mode is active so normal keyboard use never kills Live mode.
2. **Pure Action Mode**:
   - Every finalized spoken utterance in Live Mode is treated as a command (never pasted as raw dictation).
   - Text is typed/inserted only when explicitly requested by a command (`type_text` tool, e.g., *"напиши ..."* / *"введи ..."* / *"type ..."*).
   - **No Volume Ducking** while in Live Action Mode.
3. **Hybrid Voice + Mouse Confirmation (RU + EN)** on medium-risk checkpoints:
   - User can click **Run / Cancel** with mouse OR say voice confirmation/rejection while the confirmation card is visible:
     - Approve (RU): `да`, `давай`, `выполняй`, `выполни`, `подтверждаю`, `подтверди`, `ок`, `окей`, `хорошо`, `делай`, `запускай`, `поехали`, `можно`, `ага`, `угу`
     - Approve (EN): `yes`, `yeah`, `yep`, `confirm`, `confirmed`, `run`, `run it`, `do it`, `execute`, `proceed`, `go ahead`, `ok`, `okay`, `approve`, `approved`, `sure`
     - Reject (RU): `нет`, `не надо`, `отмена`, `отмени`, `отменяй`, `стоп`, `хватит`, `стой`, `не выполняй`, `не делай`, `забудь`
     - Reject (EN): `no`, `nope`, `cancel`, `stop`, `abort`, `don't`, `do not`, `never mind`, `nevermind`, `decline`, `reject`
4. **Voice Barge-In & Voice Exit (RU + EN)**:
   - While `.acting` / `.processing`: saying stop/cancel (`стоп`, `отмена`, `отмени`, `отменяй`, `останови`, `остановись`, `стой`, `хватит`, `прекрати`, `прерви`, `stop`, `cancel`, `abort`, `halt`, `never mind`) immediately cancels the running action/agent and returns to `.listening`.
   - From ANY Live state: saying explicit exit (`выключи лайв`, `выключи live`, `выйти из лайв`, `выйти из live`, `закончи лайв`, `заверши лайв`, `стоп лайв`, `закрой лайв`, `stop live`, `exit live`, `turn off live`, `disable live`, `stop listening`) exits Live Action Mode cleanly.
   - While `.listening`: saying `стоп` / `выход` / `stop` / `exit` also exits Live Action Mode cleanly.
5. **Neural End-of-Utterance (`eou`) + Silence Fallback + Noise Filter + Auto-Stop**:
   - Wire `tinyasr` `{"type":"eou","at":...,"p":...}` events in `TinyASREngine.swift`.
   - Trigger utterance dispatch immediately when `eou.probability > 0.5` and speech text is non-empty, with a fallback silence timeout (~1.1s) when no EOU event is emitted.
   - Ignore empty/1-2 char noise and pure fillers (`эм`, `эээ`, `мм`, `ну`, `хм`, `um`, `uh`, `hmm`, `er`, `ah`, `oh`).
   - Configurable inactivity auto-stop timeout (default: 4 minutes = 240s; options in Settings: 2 min, 4 min, 10 min, Off).
6. **Short-Term Live Session Memory (Last 5 Actions)**:
   - Keep rolling buffer of the last 5 executed commands/outcomes during a Live session and pass them to `LLMService.runVoiceCommand` and `LLMService.planNextAgentTurn` for natural multi-turn follow-ups.
7. **Fast Zero-LLM Navigation Commands**:
   - Instant local execution for scroll (`down`/`up`/`left`/`right`), page up/down, back/forward, new/close tab, press enter/escape, copy/paste/undo, plus existing `LocalIntentRouter` (`open_app`, `toggle_mute`, `run_shortcut`, `click_ui_element`, `trigger_menu_item`).
8. **Smart `Esc` Behavior in Live Mode**:
   - If agent is running → cancel agent, stay in Live Mode.
   - If `pendingVoiceAction` card is shown → cancel pending action, stay in Live Mode.
   - If `voiceCommandCard` is shown → dismiss card, stay in Live Mode.
   - If idle listening in Live Mode → exit Live Mode.

---

## 2. Shared Type Contracts (MUST MATCH EXACTLY ACROSS ALL AGENTS)

### A. `Sources/MeMeetCore/ASR/TinyASREngine.swift` (Owner: `asr-eou-engineer`)
```swift
public struct ASREOUEvent: Equatable, Sendable {
    public let at: Double
    public let probability: Double

    public init(at: Double, probability: Double) {
        self.at = at
        self.probability = probability
    }

    public var isEndOfUtterance: Bool {
        probability > 0.5
    }
}

public struct TranscriptUpdate: Sendable {
    public let committedText: String
    public let partialText: String
    public let fullText: String
    public let committedWords: [ASRWord]
    public let eouEvent: ASREOUEvent?

    public init(
        committedText: String,
        partialText: String,
        fullText: String,
        committedWords: [ASRWord],
        eouEvent: ASREOUEvent? = nil
    )
}
```
Also add on `TinyASRSession`:
- `public static func decodeEvents(from json: String) -> [ASREvent]`
- `public static func extractLatestEOU(from events: [ASREvent]) -> ASREOUEvent?`
- In `push(samples:)` and `finish()`, reset `lastPushEOU = nil` before `applyEventsJSON`, populate `lastPushEOU` when `event.type == "eou"`, and pass it into `TranscriptUpdate(..., eouEvent: lastPushEOU)`.

### B. `Sources/MeMeetCore/Storage/Models.swift` (Owner: `hotkey-models-engineer`)
```swift
// On HotkeyBinding:
public static let defaultLiveAction = HotkeyBinding(
    keyCode: 49,
    modifierFlagsRaw: (1 << 18) | (1 << 19),
    isModifierOnly: false
) // ⌃ ⌥ Space

// Live Action Mode Models:
public enum LiveActionPhase: Equatable, Sendable {
    case inactive
    case listening
    case processing(command: String)
    case acting(summary: String, step: Int?, maxSteps: Int?)
    case awaitingConfirmation(plan: VoiceActionPlan)

    public var isActive: Bool {
        if case .inactive = self { return false }
        return true
    }
}

public struct LiveActionHistoryEntry: Identifiable, Equatable, Sendable {
    public let id: UUID
    public let command: String
    public let tool: String
    public let summary: String
    public let outcome: String
    public let succeeded: Bool
    public let timestamp: Date

    public init(
        id: UUID = UUID(),
        command: String,
        tool: String,
        summary: String,
        outcome: String,
        succeeded: Bool,
        timestamp: Date = Date()
    )
}

public enum LiveActionStopReason: Equatable, Sendable {
    case userHotkey
    case userButton
    case voiceCommand
    case inactivityTimeout
    case error(String)
}
```

### C. `Sources/MeMeetCore/Dictation/GlobalHotkeyManager.swift` (Owner: `hotkey-models-engineer`)
- Property: `public var liveActionBinding: HotkeyBinding? { didSet { reconfigure() } }`
- Property: `public var isLiveActionActive: Bool = false`
- Callback: `public var onLiveActionToggle: (() -> Void)?`
- Update `configure(...)`:
  ```swift
  public func configure(
      pushToTalk: HotkeyBinding?,
      toggle: HotkeyBinding?,
      voiceCommand: HotkeyBinding? = nil,
      liveAction: HotkeyBinding? = nil,
      cancel: HotkeyBinding?
  )
  ```
- Carbon fallback `liveActionHotKeyID: UInt32 = 5`.
- `CGEventTap` handles `liveActionBinding` combo (swallowing keyDown/keyUp) AND standalone modifier clean-release toggle (if user binds a standalone modifier).
- In `handleModifierKeyEvent`, guard quick-stop: `if isHandsFreeActive && !isLiveActionActive && isHandsFreeQuickStopModifier(keyCode: code)`.

### D. `Sources/MeMeetCore/Semantic/LocalIntentRouter.swift` (Owner: `local-router-engineer`)
- Static zero-LLM deterministic matcher (works even without CoreML embedder):
  ```swift
  public static func matchFastNavigationAction(command: String) -> VoiceActionPlan?
  ```
  Supports RU + EN concise navigation commands (<= 6 words):
  - `scroll` (`down`, `up`, `left`, `right`, amount 6)
  - `press_hotkey`: `pagedown`, `pageup`, `cmd+[` (back), `cmd+]` (forward), `cmd+t` (new tab), `cmd+w` (close tab), `return` (medium risk!), `escape`, `cmd+c`, `cmd+v`, `cmd+z`
  - `toggle_mute` (exact/clear RU+EN mute/unmute phrases)
  Must reject complex/multi-step commands or text-generation phrases (e.g. "открой хром и прокрути вниз", "напиши вниз").

### E. `Sources/MeMeetCore/Actions/LiveActionController.swift` (Owner: `live-controller-engineer`)
Contains:
1. `public enum LiveVoiceConfirmationDecision: Equatable, Sendable { case approve, reject, none }`
2. `public enum LiveVoiceClassifier`:
   - `public static func normalize(_ text: String) -> String`
   - `public static func isNoiseOrFiller(_ text: String) -> Bool`
   - `public static func classifyConfirmation(_ text: String) -> LiveVoiceConfirmationDecision`
   - `public static func isBargeInStop(_ text: String) -> Bool`
   - `public static func isExplicitLiveExit(_ text: String) -> Bool`
   - `public static func isListeningExit(_ text: String) -> Bool`
3. `public enum LiveActionControllerEvent: Equatable, Sendable`:
   - `case phaseChanged(LiveActionPhase)`
   - `case dispatchCommand(String)`
   - `case confirmationResolved(approved: Bool, viaVoice: Bool)`
   - `case bargeInCancelled`
   - `case resetASRSession`
   - `case historyUpdated([LiveActionHistoryEntry])`
   - `case stopped(reason: LiveActionStopReason)`
4. `public final class LiveActionController: @unchecked Sendable`:
   - Config struct `Configuration`:
     - `silenceFallbackSeconds: TimeInterval = 1.1`
     - `inactivityTimeoutSeconds: TimeInterval = 240.0` (0 = disabled)
     - `postTransitionCooldownSeconds: TimeInterval = 0.45`
     - `maxHistoryEntries: Int = 5`
     - `eouProbabilityThreshold: Double = 0.5`
   - Injectable clock (`now: @Sendable () -> TimeInterval`) and event sink (`onEvent: @Sendable (LiveActionControllerEvent) -> Void`) for 100% deterministic unit & scenario testing!
   - Key methods:
     - `start()`
     - `stop(reason: LiveActionStopReason)`
     - `handleTranscriptUpdate(_ update: TranscriptUpdate)` — handles streaming updates across all active phases:
       - During `.awaitingConfirmation`: checks `classifyConfirmation` immediately on `update.fullText` (or `partialText`/`committedText`), resolves checkpoint and emits `.resetASRSession` + cooldown!
       - During `.acting` or `.processing`: checks `isExplicitLiveExit` first, then `isBargeInStop`; cancels immediately and emits `.bargeInCancelled` + `.resetASRSession` + cooldown!
       - During `.listening`: checks `isExplicitLiveExit` on EOU/finalization; if `update.eouEvent?.probability ?? 0 > config.eouProbabilityThreshold` and text is non-empty → dispatches immediately (or ignores noise/filler and resets session). Tracks last speech timestamp for fallback silence check!
     - `tick()` — checks fallback silence finalization (if speech arrived and stayed unchanged for `silenceFallbackSeconds`) AND inactivity auto-stop (`inactivityTimeoutSeconds > 0`). Can be called by a periodic timer in `AppState` or manually in tests!
     - `beginProcessing(command: String)`
     - `beginActing(summary: String, step: Int? = nil, maxSteps: Int? = nil)`
     - `enterConfirmation(plan: VoiceActionPlan)`
     - `resolveConfirmationFromUI(approved: Bool)`
     - `completeCommand(command: String, tool: String, summary: String, outcome: String, succeeded: Bool)` — records into rolling history (max 5), returns to `.listening`, emits `.resetASRSession` + cooldown.
     - `returnToListening()` — returns to `.listening` after cancel/error, emits `.resetASRSession` + cooldown.
     - `handleEscapeKey() -> Bool` — handles smart Esc: if `.acting`/`.processing` → barge-in cancel; if `.awaitingConfirmation` → reject confirmation; if `.listening` → stop(.userHotkey). Returns `true` if handled.
     - Thread-safe state getters: `phase`, `isActive`, `history`, `pendingPlan`.

### F. `Sources/MeMeetCore/LLM/LLMService.swift` (Owner: `llm-context-engineer`)
- Add `public static func formatLiveSessionHistory(_ history: [LiveActionHistoryEntry]) -> String`
- Extend `runVoiceCommand(...)` with trailing default parameters:
  - `liveSessionHistory: [LiveActionHistoryEntry] = []`
  - `isLiveActionMode: Bool = false`
- Extend `planNextAgentTurn(...)` with trailing default parameters:
  - `liveSessionHistory: [LiveActionHistoryEntry] = []`
  - `isLiveActionMode: Bool = false`
- When `isLiveActionMode == true`:
  - System prompt explicitly instructs Pure Action Mode: treat every utterance as an executable macOS action or follow-up; only type/insert text via `type_text` when the user explicitly asks to write/type/enter text.
  - Injects `LIVE SESSION HISTORY (most recent actions)` block when `!liveSessionHistory.isEmpty`.

---

## 3. Execution Waves & File Ownership Matrix

| Wave | Agent Role | Owned Files (Exclusive Write) | Dependencies | Status |
| :--- | :--- | :--- | :--- | :--- |
| **Wave 1** | `asr-eou-engineer` | `Sources/MeMeetCore/ASR/TinyASREngine.swift` | None | DONE |
| **Wave 1** | `hotkey-models-engineer` | `Sources/MeMeetCore/Storage/Models.swift`, `Sources/MeMeetCore/Dictation/GlobalHotkeyManager.swift` | None | DONE |
| **Wave 1** | `local-router-engineer` | `Sources/MeMeetCore/Semantic/LocalIntentRouter.swift` | None | DONE |
| **Wave 1** | `live-controller-engineer` | `Sources/MeMeetCore/Actions/LiveActionController.swift` | Contract A & B | DONE |
| **Wave 1** | `llm-context-engineer` | `Sources/MeMeetCore/LLM/LLMService.swift` | Contract B | DONE |
| **Wave 2** | `appstate-integrator` | `Sources/MeMeet/App/AppState.swift` | Wave 1 | DONE |
| **Wave 2** | `hud-ui-engineer` | `Sources/MeMeet/UI/FloatingHUD.swift` | Wave 1 + AppState API | DONE |
| **Wave 2** | `settings-menubar-engineer` | `Sources/MeMeet/UI/SecondaryViews.swift`, `Sources/MeMeet/App/MeMeetApp.swift` | Wave 1 + AppState API | DONE |
| **Wave 3** | `scenario-test-engineer` | `Tests/MeMeetTests/LiveActionModeTests.swift` | Wave 1 + 2 | DONE |
| **Wave 3** | `qa-reviewer-engineer` | Review all changed files + run `swift build && swift test` | Wave 1 + 2 + 3 | DONE |

### AppState Public Interface Contract (for Wave 2 parallel UI agents)
`AppState` (`Sources/MeMeet/App/AppState.swift`) will expose:
- `@Published var liveActionHotkey: HotkeyBinding?` (persisted at `"memeet.hotkey.liveAction"`, default `.defaultLiveAction`)
- `@Published var liveActionInactivityMinutes: Int` (persisted at `"memeet.liveAction.inactivityMinutes"`, default `4`; `0` = off)
- `@Published var liveActionPhase: LiveActionPhase = .inactive`
- `@Published var liveActionHistory: [LiveActionHistoryEntry] = []`
- `var isLiveActionActive: Bool { liveActionPhase.isActive }`
- `var liveActionHotkeySummary: String`
- `func toggleLiveActionMode()`
- `func startLiveActionMode()`
- `func stopLiveActionMode(reason: LiveActionStopReason = .userButton)`
- `func cancelCurrentLiveAction()` (barge-in/stop current running action/agent without leaving Live Mode)

---

## 4. Agent Work Logs

<!-- Each agent updates ONLY its own subsection below using edit_file -->

### Log: `asr-eou-engineer`
- **Status**: DONE
- **Files**: `Sources/MeMeetCore/ASR/TinyASREngine.swift`
- **Notes**: Implemented Section 2A contract verbatim:
  - Added `public struct ASREOUEvent: Equatable, Sendable` (`at: Double`, `probability: Double`, `init(at:probability:)`, `isEndOfUtterance` when `probability > 0.5`).
  - Added `public let eouEvent: ASREOUEvent?` and source-compatible `public init(..., eouEvent: ASREOUEvent? = nil)` on `TranscriptUpdate`.
  - Added `TinyASRSession.decodeEvents(from:)` and `TinyASRSession.extractLatestEOU(from:)` (maps `at ?? 0`, `p ?? 0`, returns last `"eou"` event in batch).
  - Tracked `lastPushEOU` on `TinyASRSession` (reset at start of `push(samples:)` and `finish()`, updated on `case "eou":` in `applyEventsJSON(_:)`, forwarded into `currentUpdate()`).
  - Verified syntax via `swiftc -parse`.

### Log: `hotkey-models-engineer`
- **Status**: DONE
- **Files**: `Sources/MeMeetCore/Storage/Models.swift`, `Sources/MeMeetCore/Dictation/GlobalHotkeyManager.swift`
- **Notes**: Implemented Sections 2B and 2C verbatim:
  - Added `HotkeyBinding.defaultLiveAction` (`⌃ ⌥ Space`, `keyCode: 49`, `modifierFlagsRaw: (1 << 18) | (1 << 19)`, `isModifierOnly: false`).
  - Added `LiveActionPhase`, `LiveActionHistoryEntry`, and `LiveActionStopReason` (`public`, `Equatable`, `Sendable`, explicit `public init`s).
  - Extended `GlobalHotkeyManager` with `liveActionBinding`, `isLiveActionActive` (clears `pendingHandsFreeQuickStopKeyCode` and updates Carbon cancel hotkey), `onLiveActionToggle`, and backward-compatible `configure(..., liveAction: HotkeyBinding? = nil, cancel:)`.
  - Added Carbon fallback (`liveActionHotKeyRef`, `liveActionHotKeyID = 5`), `CGEventTap` combo handling (swallows keyDown/keyUp), standalone modifier clean-release toggle (`isLiveActionModifierHeld` + interruption tracking), cancel hotkey activation while `isDictationActive || isLiveActionActive`, and guarded Hands-Free quick-stop with `!isLiveActionActive` (without including `liveActionBinding` in `isHandsFreeQuickStopModifier`).
  - Verified with `swift build --target MeMeetCore` (clean build, 0 warnings/errors).

### Log: `local-router-engineer`
- **Status**: DONE
- **Files**: `Sources/MeMeetCore/Semantic/LocalIntentRouter.swift`
- **Notes**: Implemented Section 2D contract verbatim:
  - Added `public static func matchFastNavigationAction(command: String) -> VoiceActionPlan?` on `LocalIntentRouter` (pure, deterministic, zero-LLM, works without CoreML embedder).
  - Normalizes lowercase + strips punctuation + collapses whitespace + folds `ё`→`е`, enforces `1...6` words, rejects multi-step conjunctions (`и`, `затем`, `потом`, `после`, `and`, `then`) and text-composition verbs (`напиши`, `введи`, `создай`, `добавь`, `запиши`, `напомни`, `переведи`, `перепиши`, `type`, `write`, `create`, `remind`, `translate`, `rewrite`, `summarize`, etc.), optionally strips leading/trailing polite filler (`пожалуйста`/`please`).
  - Matches all specified RU + EN navigation/edit/mute phrases: `scroll` (`down`/`up`/`left`/`right`, `amount: 6`, `.low`), `press_hotkey` (`pagedown`, `pageup`, `cmd+[`, `cmd+]`, `cmd+t`, `cmd+w`, `escape`, `cmd+c`, `cmd+v`, `cmd+z` at `.low`; `return` at `.medium`), and `toggle_mute` (`{}`, `.low`).
  - Does NOT match Live control phrases (`отмена`, `cancel`, `стоп`, `stop`, etc.).
  - Populates deterministic sorted-key `rawArgumentsData`, `argumentPreviews`, and dynamic bilingual `L10n.tr(..., ru: ...)` summaries.
  - Verified with `swiftc -parse` and `swift build --target MeMeetCore` (0 warnings/errors).

### Log: `live-controller-engineer`
- **Status**: DONE
- **Files**: `Sources/MeMeetCore/Actions/LiveActionController.swift`
- **Notes**: Implemented Section 2E contract verbatim:
  - Added `public enum LiveVoiceConfirmationDecision: Equatable, Sendable { case approve, reject, none }`.
  - Added `public enum LiveVoiceClassifier` with `normalize(_:)`, `isNoiseOrFiller(_:)`, `classifyConfirmation(_:)`, `isBargeInStop(_:)`, `isExplicitLiveExit(_:)`, and `isListeningExit(_:)` covering all RU + EN phrases, apostrophe contraction normalization (`don't` → `dont`), reject-before-approve precedence (e.g. `"не выполняй"`, `"do not run"`), short trailing match support (`<= 4` words, ignoring ambient chatter), and single-word listening exit guard (`"quit Safari"` is NOT treated as exit).
  - Added `public enum LiveActionControllerEvent: Equatable, Sendable` matching Section 2E exactly.
  - Added `public final class LiveActionController: @unchecked Sendable` with `Configuration` (`silenceFallbackSeconds = 1.1`, `inactivityTimeoutSeconds = 240.0`, `postTransitionCooldownSeconds = 0.45`, `maxHistoryEntries = 5`, `eouProbabilityThreshold = 0.5`), injectable monotonic clock (`now`) and `onEvent` sink, `NSLock` state protection with event snapshotting outside the lock (no reentrancy deadlocks), thread-safe getters (`phase`, `isActive`, `history`, `pendingPlan`, `configuration`), and full lifecycle/streaming/timer/confirmation/barge-in/smart-Esc methods (`start`, `stop`, `updateConfiguration`, `handleTranscriptUpdate`, `tick`, `finalizeUtterance`, `beginProcessing`, `beginActing`, `enterConfirmation`, `resolveConfirmationFromUI`, `completeCommand`, `returnToListening`, `handleEscapeKey`).
  - Verified with `swift build --target MeMeetCore` (clean build, 0 warnings/errors).

### Log: `llm-context-engineer`
- **Status**: DONE
- **Files**: `Sources/MeMeetCore/LLM/LLMService.swift`
- **Notes**: Implemented Section 2F contract:
  - Added `public static func formatLiveSessionHistory(_ history: [LiveActionHistoryEntry]) -> String`: returns `""` when empty, formats up to the 5 most recent entries under `=== LIVE ACTION SESSION HISTORY (recent commands in this continuous voice session) ===` with `[ok]`/`[error]`, sanitized `command`, `tool`, `summary`, and `outcome`.
  - Extended `runVoiceCommand(...)` with backwards-compatible trailing defaulted parameters `liveSessionHistory: [LiveActionHistoryEntry] = []` and `isLiveActionMode: Bool = false`. When `isLiveActionMode == true`, forces `outcomeMode = .action`, keeps actions enabled (`config.voiceCommandEnableActions || isLiveActionMode`), injects the `LIVE ACTION MODE (PURE COMMAND MODE)` instruction block and formatted session history in both pass 1 and pass 2 (`[[FETCH_MEETING]]`), and returns `.answerCard` (never inline paste) if no `[[ACTION]]` directive is produced.
  - Extended `planNextAgentTurn(...)` with trailing defaulted parameters `liveSessionHistory: [LiveActionHistoryEntry] = []` and `isLiveActionMode: Bool = false`, injecting a `LIVE ACTION SESSION NOTE` (when `isLiveActionMode == true`) and `Self.formatLiveSessionHistory(liveSessionHistory)` (when non-empty) into `buildMultiStepAgentSystemPrompt(...)`.
  - Verified with `swift build --target MeMeetCore` (0 warnings/errors).

### Log: `appstate-integrator`
- **Status**: DONE
- **Files**: `Sources/MeMeet/App/AppState.swift`
- **Notes**: Implemented full Live Action Mode integration in `AppState.swift`:
  - Added `ASRSessionWorker.resetLiveSession(generation:languageMode:phrases:snapshot:)` for zero-leak ASR session resets between utterances (creating a fresh `TinyASRSession` or deferring to `autoLangBuffer` in `.auto` mode).
  - Exposed Wave 2 public API contract on `AppState`: `@Published var liveActionHotkey` (`"memeet.hotkey.liveAction"`, default `.defaultLiveAction`), `@Published var liveActionInactivityMinutes` (`"memeet.liveAction.inactivityMinutes"`, default `4`, dynamically updates `liveActionController.updateConfiguration`), `@Published var liveActionPhase` (`didSet` calls `syncHUDAndCancelHotkeyState()`), `@Published var liveActionHistory`, `isLiveActionActive`, `liveActionHotkeySummary`, `toggleLiveActionMode()`, `startLiveActionMode()`, `stopLiveActionMode(reason:)`, and `cancelCurrentLiveAction()`.
  - Wired `hotkeyManager.onLiveActionToggle`, `hotkeyManager.configure(..., liveAction: liveActionHotkey, ...)`, and `micCapture.onAudioChunk` Live Action streaming path (`liveCommittedText`/`livePartialText` in `.listening`/`.awaitingConfirmation` + `liveActionController?.handleTranscriptUpdate(update)`), with zero volume ducking in Live Mode.
  - Added mutual exclusion (`startDictation` and `startMeeting` cleanly stop Live Mode first; `startLiveActionMode` cancels active dictation and guards against active meeting recording) and `liveControllerToken` / `isTearingDownLiveMode` guards to prevent stale async controller events or reentrant teardown.
  - Implemented 5-stage Pure Action Mode pipeline in `executeLiveActionCommand(_:)` (fast zero-LLM navigation → multi-step agent with `isLiveActionMode: true` & `liveSessionHistory` → fast CoreML local action → frontmost UI inspection + CoreML UI element → LLM fallback with `liveSessionHistory` & `isLiveActionMode: true`, never pasting raw dictation) plus `runLiveSingleAction(_:command:)`.
  - Wired hybrid mouse + voice confirmation parity in `confirmPendingVoiceAction()` / `cancelPendingVoiceAction()`, multi-step agent Live Mode integration in `runMultiStepAgent` & `handleAgentEvent` (with `activeAgentRunner === runner` identity guard), Smart `Esc` in `handleCancelShortcut()`, and HUD persistence across toasts (`syncHUDAndCancelHotkeyState()`, `presentHUDToast`, `dismissHUDToast`).
  - Verified full `MeMeet` module compilation (including Wave 2 UI files) via `swift build` with 0 Swift errors and 0 warnings (only pre-existing linker error for missing native `libtinyasr` binary).

### Log: `hud-ui-engineer`
- **Status**: DONE
- **Files**: `Sources/MeMeet/UI/FloatingHUD.swift`
- **Notes**:
  - Updated `FloatingHUDController` panel geometry (`compactWidth = 420`, `compactHeight = 136`, `cardWidth = 440`, `cardHeight = 360`) so the persistent bottom `LIVE` pill fits cleanly beneath confirmation/answer cards, toasts, and live captions without clipping shadows or controls.
  - Updated `FloatingHUDView` stack rules for Live Action Mode: keeps `actionConfirmationCardView`, `voiceCommandCardView`, and `toastPillView` visible above the `LIVE` pill; shows `liveCaptionView` above the `LIVE` pill when `appState.isLiveActionActive && appState.showLiveCaptionAboveHUD && !appState.liveDisplayText.isEmpty && appState.pendingVoiceAction == nil`; suppresses `agentProgressPillView` when `appState.isLiveActionActive` to eliminate duplicate pills; always renders `liveActionPillView` at the bottom while `appState.isLiveActionActive`.
  - Added `liveActionPillView`, `liveActionStatusView(for:)`, and Reduce-Motion-aware `LivePulseDot`: dark capsule with red (`.listening`/`.awaitingConfirmation`) or blue (`.processing`/`.acting`) accent border, pulsing dot + `LIVE` monospaced badge, compact `36×16` `SmoothWaveformCanvas` (updated spacing math so all 9 bars fit cleanly at `36pt` width while keeping `42pt` dictation waveform unchanged), phase-aware concise status (including last history entry `✓ <summary>` in `.listening`, `voiceCommandStatusText ?? cmd` in `.processing`, step badge `step/maxSteps` + summary in `.acting`, voice prompt in `.awaitingConfirmation`), Stop action button (`appState.cancelCurrentLiveAction()`) when busy, and persistent Exit Live button (`appState.stopLiveActionMode(reason: .userButton)` with hotkey tooltip).
  - Added bilingual voice confirmation hint banner (`mic.fill` + `"Say \"Yes / Run\" or \"No / Cancel\" — or click below"`) inside `actionConfirmationCardView` when `appState.isLiveActionActive && !appState.isExecutingVoiceAction`, keeping clickable Run/Cancel buttons unchanged.
  - Verified syntax in Swift 5 mode via `swiftc -swift-version 5 -parse`.

### Log: `settings-menubar-engineer`
- **Status**: DONE
- **Files**: `Sources/MeMeet/UI/SecondaryViews.swift`, `Sources/MeMeet/App/MeMeetApp.swift`
- **Notes**:
  - `SecondaryViews.swift` (`hotkeysTab`): Added dedicated `Live Action Mode (Continuous Commands)` section (`icon: "dot.radiowaves.left.and.right"`) with:
    1. `Live Action Mode (Toggle)` `HotkeyRecorderButton` bound to `$appState.liveActionHotkey` wiring `appState.isRecordingShortcut`, with bilingual subtitle.
    2. `Auto-stop after inactivity` `Picker` bound to `$appState.liveActionInactivityMinutes` with tags `2`, `4`, `10`, `0` (`Off`), with bilingual subtitle.
  - `MeMeetApp.swift`: Updated `MenuBarExtra` label icon to highlight (`"waveform.circle.fill"`) when `appState.isLiveActionActive` is true, and added Live Action Mode toggle button in `MenuBarContentView` right after Voice Command calling `appState.toggleLiveActionMode()` with `appState.liveActionHotkeySummary`.
  - Verified syntax via `swiftc -parse`.

### Log: `scenario-test-engineer`
- **Status**: DONE
- **Files**: `Tests/MeMeetTests/LiveActionModeTests.swift`, `Tests/MeMeetTests/MeMeetCoreTests.swift` (`#if canImport(XCTest)` guard), `Tests/MeMeetTests/MeetingChatPromptCacheTests.swift` (`#if canImport(XCTest)` guard)
- **Notes**:
  - Wrapped legacy XCTest files (`MeMeetCoreTests.swift`, `MeetingChatPromptCacheTests.swift`) in `#if canImport(XCTest) ... #endif` so Xcode retains 100% of XCTest suites while CommandLineTools runs Swift Testing via `swift test --disable-xctest --enable-swift-testing`.
  - Created `Tests/MeMeetTests/LiveActionModeTests.swift` with 7 Swift Testing `@Suite`s (30 `@Test` functions including parameterized `@Test(arguments:)` tables and two full multi-turn E2E scenarios):
    1. **Neural EOU Parsing (`TinyASRSession`)**: high/mid-thought/boundary `p`, combined `commit`+`eou` & `partial`+`eou`, multi-EOU latest selection, malformed/empty JSON, `TranscriptUpdate` default `nil` vs explicit `eouEvent`.
    2. **Hotkey & Live Models**: `HotkeyBinding.defaultLiveAction` (`⌃ ⌥ Space`, `keyCode == 49`, `isModifierOnly == false`), `Codable` roundtrip, `matchesCombo` isolation against `defaultToggle` & `defaultVoiceCommand`, `LiveActionPhase.isActive` for all 5 cases.
    3. **Fast Zero-LLM Navigation (`LocalIntentRouter.matchFastNavigationAction`)**: parameterized RU+EN scroll (`down`/`up`/`left`/`right`), page up/down, back/forward, new/close tab, medium-risk Enter, escape, copy/paste/undo, mute/unmute, and negative rejection of control words/multi-step/text-composition.
    4. **Voice Classifier (`LiveVoiceClassifier`)**: parameterized RU+EN confirmation approve/reject/ambient chatter, barge-in stop & negated stop, explicit Live exit, listening exit & app-command negative guard, and noise/filler filter.
    5. **LLM Live Session History (`LLMService.formatLiveSessionHistory`)**: empty → `""`, 7 entries → trimmed to last 5 with `[ok]`/`[error]`, command, tool, summary, and outcome.
    6. **E2E Scenario #1 (Continuous RU Workflow)**: `LiveActionController` + `LocalIntentRouter.matchFastNavigationAction` + `MultiStepAgentRunner` + `LLMService.formatLiveSessionHistory` covering start, filler ignore, low-p EOU wait, `open_app`, fast `scroll`, multi-step checkpoint + ambient chatter ignore + streaming `"выполняй"` confirmation, 3-turn memory formatting, and `"выключи лайв"` exit.
    7. **E2E Scenario #2 (Control, Barge-In, Esc & Timers)**: EN `"yes"` approve, EN `"no"` / RU `"отмена"` reject, mouse UI fallback approve/reject (`viaVoice == false`), mid-agent barge-in (`"стоп"` & `"cancel"`), smart `Esc` across all phases, `1.1s` silence fallback without EOU, `0.45s` post-transition cooldown, and `240s` / disabled (`0`) inactivity auto-stop.
  - Verified syntax via `swiftc -swift-version 5 -parse` and full typechecking against built `MeMeetCore.swiftmodule` + CLT `Testing` framework (`swiftc -swift-version 5 -typecheck` exited 0 with 0 warnings/errors).

### Log: `qa-reviewer-engineer`
- **Status**: DONE
- **Files Audited**: `TinyASREngine.swift`, `Models.swift`, `GlobalHotkeyManager.swift`, `LocalIntentRouter.swift`, `LiveActionController.swift`, `LLMService.swift`, `AppState.swift`, `FloatingHUD.swift`, `SecondaryViews.swift`, `MeMeetApp.swift`, `LiveActionModeTests.swift`, `MultiStepAgentRunner.swift`, `InputPrimitivesEngine.swift`.
- **Bugs Found & Fixed**:
  1. **Synthetic `press_hotkey("escape")` self-interception in Live Mode** (`InputPrimitivesEngine.swift`, `GlobalHotkeyManager.swift`): `GlobalHotkeyManager`'s head-of-stream `CGEventTap` intercepted MeMeet's own synthetic `Escape` keystrokes from `press_hotkey("escape")`, swallowing them and firing `onCancel`. Fixed by stamping synthetic key events with `InputPrimitivesEngine.syntheticEventUserDataMarker` (`CGEventField.eventSourceUserData`) and passing marked events straight through `handleTapEvent`.
  2. **Auto language-detection locking to `"ru"` on silence in Live Mode** (`AppState.swift` — `ASRSessionWorker`): In default `.auto` language mode, `resetLiveSession` set `session = nil` and `pushAudio` accumulated 1.1s of pure silence before running `detectLanguage`, which returned `nil` and locked the utterance to `"ru"`. Fixed by gating Live `.auto` LID on speech energy (`RMS >= 0.006`) with a 0.25s rolling pre-roll and a 0.75s speech LID window (`12_000` samples), leaving normal dictation unchanged.
  3. **Async mic-permission race in `startLiveActionInternal()`** (`AppState.swift`): Re-checked `!isMeetingRecording` and cancelled any active dictation after async `MicCapture.requestAccess()` returns.
  4. **Smart `Esc` card-dismissal guard** (`AppState.swift` — `handleCancelShortcut()`): Scoped `voiceCommandCard` dismissal to `if case .listening = liveActionPhase` so `Esc` during `.processing`/`.acting` always triggers barge-in cancel.
- **Checklist Verified**:
  - Volume ducking 100% disabled in Live Mode (never called in Live path; `cancelDictation()` restores volume if switching from dictation).
  - `isHandsFreeQuickStopModifier` 100% disabled while `isLiveActionActive` (guarded in both `GlobalHotkeyManager` and `AppState`).
  - Smart `Esc` works across `.acting`/`.processing`, `.awaitingConfirmation`, `voiceCommandCard`, and `.listening`.
  - Voice + mouse confirmation cannot double-fire or deadlock with `MultiStepAgentRunner` (`LiveActionController` atomic lock transition + `MultiStepAgentRunner` atomic continuation swap).
  - `stopLiveActionMode` cleanly tears down `liveTickTimer`, `activeLiveCommandTask`, `activeAgentRunner`/`activeAgentTask`, `micCapture`, `asrWorker`, and `liveActionController` (with `isTearingDownLiveMode` + `liveControllerToken` guards).
  - HUD stays visible showing the `LIVE` pill across `voiceCommandCard` show/dismiss and toast presentation/auto-dismiss.
- **Verification**: `swift build && swift test --disable-xctest --enable-swift-testing` — **0 Swift compiler warnings**, **0 errors**, **36/36 tests passed** in 0.004s.
