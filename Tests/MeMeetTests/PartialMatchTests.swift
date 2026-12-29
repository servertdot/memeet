import Foundation
import Testing
@testable import MeMeetCore

@Suite("Partial Match Resolution & Proposals")
struct PartialMatchTests {

    private static let sampleApps: [InstalledAppInfo] = [
        InstalledAppInfo(name: "Spotify (old)", bundlePath: "/Applications/Spotify (old).app"),
        InstalledAppInfo(name: "T3 Code (Nightly)", bundlePath: "/Applications/T3 Code (Nightly).app"),
        InstalledAppInfo(name: "Obsidian", bundlePath: "/Applications/Obsidian.app"),
        InstalledAppInfo(name: "Google Chrome", bundlePath: "/Applications/Google Chrome.app"),
        InstalledAppInfo(name: "Lazylead VPN", bundlePath: "/Applications/Lazylead VPN.app"),
        InstalledAppInfo(name: "Lazylead VPN.previous", bundlePath: "/Applications/Lazylead VPN.previous.app"),
        InstalledAppInfo(name: "OpenVPN Connect", bundlePath: "/Applications/OpenVPN Connect.app"),
        InstalledAppInfo(name: "Telegram", bundlePath: "/Applications/Telegram.app"),
        InstalledAppInfo(name: "Claude", bundlePath: "/Applications/Claude.app"),
        InstalledAppInfo(name: "ClaudeProfiles", bundlePath: "/Applications/ClaudeProfiles.app")
    ]

    private static func makeSpotifySnapshot() -> UIInspectionSnapshot {
        UIInspectionSnapshot(
            appName: "Spotify (old)",
            appBundleId: "com.spotify.client",
            windowTitle: "Spotify",
            elements: [
                InspectableUIElement(id: 1, kind: .button, label: "Play"),
                InspectableUIElement(id: 2, kind: .button, label: "Play Next"),
                InspectableUIElement(id: 3, kind: .link, label: "Liked Songs · 432 songs"),
                InspectableUIElement(id: 4, kind: .row, label: "Discover Weekly — Made for you"),
                InspectableUIElement(id: 5, kind: .menuItem, label: "Playback → Shuffle", menuPath: ["Playback", "Shuffle"]),
                InspectableUIElement(id: 6, kind: .menuItem, label: "Spotify (old) → Settings…", menuPath: ["Spotify (old)", "Settings…"]),
                InspectableUIElement(id: 7, kind: .tab, label: "Pull Requests — GitHub")
            ]
        )
    }

    // MARK: - 1. Installed App Resolution (Exact vs Partial Substring)

    @Test("Spotify query resolves partially to 'Spotify (old)' and proposes confirmation")
    func spotifyPartialMatch() {
        let ruPlan = PartialMatchResolver.matchExplicitAppCommand(
            command: "открой спотифай",
            installedApps: Self.sampleApps
        )
        #expect(ruPlan != nil)
        #expect(ruPlan?.tool == "open_app")
        #expect(ruPlan?.risk == .medium)
        #expect(ruPlan?.partialMatch?.matchedTarget == "Spotify (old)")
        #expect(ruPlan?.partialMatch?.alternatives.first?.title == "Spotify (old)")

        let enPlan = PartialMatchResolver.matchExplicitAppCommand(
            command: "open Spotify",
            installedApps: Self.sampleApps
        )
        #expect(enPlan?.partialMatch?.matchedTarget == "Spotify (old)")
        #expect(enPlan?.risk == .medium)

        // Confirmed plan clears partialMatch and carries the exact bundle path
        let confirmed = enPlan!.confirmedPlan()
        #expect(confirmed.partialMatch == nil)
        #expect(confirmed.risk == .low)
        let args = (try? JSONSerialization.jsonObject(with: confirmed.rawArgumentsData) as? [String: Any]) ?? [:]
        #expect(args["name"] as? String == "Spotify (old)")
        #expect(args["path"] as? String == "/Applications/Spotify (old).app")
    }

    @Test("Exact installed app names (including RU aliases and full 'Spotify old') launch directly with low risk")
    func exactAppMatchLaunchesDirectly() {
        let obsidian = PartialMatchResolver.matchExplicitAppCommand(
            command: "открой обсидиан",
            installedApps: Self.sampleApps
        )
        #expect(obsidian?.tool == "open_app")
        #expect(obsidian?.risk == .low)
        #expect(obsidian?.partialMatch == nil)

        let fullSpotifyOld = PartialMatchResolver.matchExplicitAppCommand(
            command: "открой спотифай олд",
            installedApps: Self.sampleApps
        )
        #expect(fullSpotifyOld?.tool == "open_app")
        #expect(fullSpotifyOld?.risk == .low)
        #expect(fullSpotifyOld?.partialMatch == nil)

        let claudeExact = PartialMatchResolver.matchExplicitAppCommand(
            command: "open Claude",
            installedApps: Self.sampleApps
        )
        #expect(claudeExact?.risk == .low)
        #expect(claudeExact?.partialMatch == nil)
    }

    @Test("Multiple partial app matches return ranked alternatives (e.g. VPN)")
    func multiplePartialAppsReturnRankedAlternatives() {
        let vpnPlan = PartialMatchResolver.matchExplicitAppCommand(
            command: "открой впн",
            installedApps: Self.sampleApps
        )
        #expect(vpnPlan != nil)
        #expect(vpnPlan?.risk == .medium)
        let titles = vpnPlan?.partialMatch?.alternatives.map(\.title) ?? []
        #expect(titles.count >= 2)
        #expect(titles.contains("Lazylead VPN"))
        #expect(titles.contains("OpenVPN Connect"))

        // Selecting option 1 creates an executable plan for that specific app
        let chosen = vpnPlan!.confirmedPlan(selectingOptionIndex: 1)
        let args = (try? JSONSerialization.jsonObject(with: chosen.rawArgumentsData) as? [String: Any]) ?? [:]
        #expect(args["name"] as? String == titles[1])
        #expect(chosen.partialMatch == nil)
    }

    @Test("App open matcher does not hijack browser URLs or tab commands")
    func appMatcherRespectsURLsAndTabs() {
        #expect(PartialMatchResolver.matchExplicitAppCommand(
            command: "open github.com",
            installedApps: Self.sampleApps
        ) == nil)
        #expect(PartialMatchResolver.matchExplicitAppCommand(
            command: "открой вкладку Spotify",
            installedApps: Self.sampleApps
        ) == nil)
    }

    // MARK: - 2. In-App UI Elements & Menu Items (Partial / Bilingual Substring)

    @Test("In-app UI partial matching finds buttons, links, rows, tabs, and menu items by substring or RU synonym")
    func inAppPartialUIMatching() {
        let snap = Self.makeSpotifySnapshot()

        // Substring + bilingual synonym: "открой любимые треки" -> "Liked Songs · 432 songs"
        let likedPlan = PartialMatchResolver.matchOrSuggestAction(
            command: "открой любимые треки",
            installedApps: Self.sampleApps,
            uiSnapshot: snap,
            allowBareUIMatch: true
        )
        #expect(likedPlan?.tool == "click_ui_element")
        #expect(likedPlan?.partialMatch?.matchedTarget == "Liked Songs · 432 songs")

        // Menu item by RU synonym: "включи шафл" -> "Playback → Shuffle"
        let shufflePlan = PartialMatchResolver.matchOrSuggestAction(
            command: "включи шафл",
            installedApps: Self.sampleApps,
            uiSnapshot: snap,
            allowBareUIMatch: true
        )
        #expect(shufflePlan?.tool == "trigger_menu_item")
        let shuffleArgs = (try? JSONSerialization.jsonObject(with: shufflePlan!.rawArgumentsData) as? [String: Any]) ?? [:]
        #expect(shuffleArgs["id"] as? Int == 5)

        // Substring row match: "открой discover" -> "Discover Weekly — Made for you"
        let rowPlan = PartialMatchResolver.matchOrSuggestAction(
            command: "открой discover",
            installedApps: Self.sampleApps,
            uiSnapshot: snap,
            allowBareUIMatch: true
        )
        #expect(rowPlan?.tool == "click_ui_element")
        #expect(rowPlan?.partialMatch?.matchedTarget == "Discover Weekly — Made for you")

        // Bare Live Mode phrase without verb ("настройки") proposes Settings menu with confirmation
        let bareSettings = PartialMatchResolver.matchOrSuggestAction(
            command: "настройки",
            installedApps: Self.sampleApps,
            uiSnapshot: snap,
            allowBareUIMatch: true
        )
        #expect(bareSettings?.tool == "trigger_menu_item")
        #expect(bareSettings?.risk == .medium)
        #expect(bareSettings?.partialMatch != nil)
    }

    @Test("Shortcut partial match proposes full shortcut name")
    func shortcutPartialMatch() {
        let plan = PartialMatchResolver.matchOrSuggestAction(
            command: "запусти утренний",
            installedApps: Self.sampleApps,
            shortcuts: ["Утренний режим (Дом)", "Вечерний свет"],
            uiSnapshot: nil
        )
        #expect(plan?.tool == "run_shortcut")
        #expect(plan?.risk == .medium)
        #expect(plan?.partialMatch?.matchedTarget == "Утренний режим (Дом)")
    }

    // MARK: - 3. VoiceActionEngine Execution Recovery & MultiStepAgentRunner Integration

    @Test("VoiceActionEngine.execute throws partialMatchConfirmationRequired when open_app only matches partially")
    func voiceActionEngineThrowsPartialMatchForOpenApp() async {
        let plan = VoiceActionPlan(
            tool: "open_app",
            rawArgumentsData: Data(#"{"name":"Spotify"}"#.utf8),
            argumentPreviews: [VoiceActionArgPreview(key: "name", value: "Spotify")],
            summary: "Open Spotify",
            commandText: "open Spotify",
            risk: .low
        )

        do {
            _ = try await VoiceActionEngine.execute(
                plan: plan,
                mcpServers: [],
                uiSnapshot: nil,
                installedApps: Self.sampleApps
            )
            Issue.record("Expected partialMatchConfirmationRequired to be thrown")
        } catch VoiceActionError.partialMatchConfirmationRequired(let proposal) {
            #expect(proposal.partialMatch?.matchedTarget == "Spotify (old)")
            #expect(proposal.risk == .medium)
        } catch {
            Issue.record("Unexpected error: \(error)")
        }
    }

    @Test("VoiceActionEngine.execute throws partialMatchConfirmationRequired when click_ui_element ID is stale and label matches partially")
    func voiceActionEngineThrowsPartialMatchForStaleUIId() async {
        let snap = Self.makeSpotifySnapshot()
        let plan = VoiceActionPlan(
            tool: "click_ui_element",
            rawArgumentsData: Data(#"{"id":999,"label":"Discover"}"#.utf8),
            argumentPreviews: [VoiceActionArgPreview(key: "label", value: "Discover")],
            summary: "Click Discover",
            commandText: "click Discover",
            risk: .low
        )

        do {
            _ = try await VoiceActionEngine.execute(
                plan: plan,
                mcpServers: [],
                uiSnapshot: snap,
                installedApps: Self.sampleApps
            )
            Issue.record("Expected partialMatchConfirmationRequired to be thrown")
        } catch VoiceActionError.partialMatchConfirmationRequired(let proposal) {
            #expect(proposal.partialMatch?.matchedTarget == "Discover Weekly — Made for you")
        } catch {
            Issue.record("Unexpected error: \(error)")
        }
    }

    @Test("MultiStepAgentRunner pauses on partialMatchConfirmationRequired and executes chosen option after approval")
    func multiStepAgentRecoversFromPartialMatch() async {
        final class Box: @unchecked Sendable {
            let lock = NSLock()
            var runner: MultiStepAgentRunner?
            var executedNames: [String] = []
            var checkpointTitles: [String] = []
        }
        let box = Box()

        let runner = MultiStepAgentRunner(
            observeUI: {
                UIInspectionSnapshot(appName: "Finder", windowTitle: "Desktop")
            },
            planTurn: { _, step, _, _, _, _ in
                if step == 1 {
                    return .actions([
                        VoiceActionPlan(
                            tool: "open_app",
                            rawArgumentsData: Data(#"{"name":"Spotify"}"#.utf8),
                            argumentPreviews: [],
                            summary: "Open Spotify",
                            commandText: "open Spotify",
                            risk: .low
                        )
                    ])
                }
                return .done(message: "Done")
            },
            executeAction: { plan, _ in
                let args = (try? JSONSerialization.jsonObject(with: plan.rawArgumentsData) as? [String: Any]) ?? [:]
                let name = (args["name"] as? String) ?? ""
                if name == "Spotify" {
                    let proposal = PartialMatchResolver.makePartialAppProposalPlan(
                        query: "Spotify",
                        matches: [InstalledAppInfo(name: "Spotify (old)", bundlePath: "/Applications/Spotify (old).app")],
                        commandText: plan.commandText
                    )!
                    throw VoiceActionError.partialMatchConfirmationRequired(proposal)
                }
                box.lock.withLock {
                    box.executedNames.append(name)
                }
                return VoiceActionExecutionOutcome(toastMessage: "Opened \(name)")
            },
            sleepMs: { _ in }
        )
        box.runner = runner

        await runner.run(goal: "open Spotify", maxSteps: 3, confirmActions: false) { event in
            if case .checkpointRequired(_, _, let suggested) = event {
                let r: MultiStepAgentRunner? = box.lock.withLock {
                    box.checkpointTitles.append(suggested.partialMatch?.matchedTarget ?? "")
                    return box.runner
                }
                r?.resumeCheckpoint(approved: true, overridePlan: suggested.confirmedPlan())
            }
        }

        let (executed, checkpoints): ([String], [String]) = box.lock.withLock {
            (box.executedNames, box.checkpointTitles)
        }

        #expect(checkpoints == ["Spotify (old)"])
        #expect(executed == ["Spotify (old)"])
    }

    // MARK: - 4. Live Voice Option Selection (RU + EN)

    @Test("LiveActionController supports voice selection of partial-match options ('второй' / 'second')")
    func liveVoiceOptionSelection() {
        #expect(LiveVoiceClassifier.classifyConfirmationOption("второй", optionCount: 3) == 1)
        #expect(LiveVoiceClassifier.classifyConfirmationOption("вариант 3", optionCount: 3) == 2)
        #expect(LiveVoiceClassifier.classifyConfirmationOption("second please", optionCount: 3) == 1)
        #expect(LiveVoiceClassifier.classifyConfirmationOption("не второй", optionCount: 3) == nil)
        #expect(LiveVoiceClassifier.classifyConfirmationOption("четвертый", optionCount: 2) == nil)

        final class Clock: @unchecked Sendable {
            var now: TimeInterval = 100.0
        }
        final class Events: @unchecked Sendable {
            var list: [LiveActionControllerEvent] = []
        }

        let clock = Clock()
        let events = Events()
        let controller = LiveActionController(
            now: { clock.now },
            onEvent: { events.list.append($0) }
        )
        controller.start()

        let vpnPlan = PartialMatchResolver.matchExplicitAppCommand(
            command: "открой впн",
            installedApps: Self.sampleApps
        )!
        controller.enterConfirmation(plan: vpnPlan)

        clock.now += 0.5
        controller.handleTranscriptUpdate(
            TranscriptUpdate(
                committedText: "второй",
                partialText: "",
                fullText: "второй",
                committedWords: []
            )
        )

        #expect(events.list.contains(.confirmationOptionSelected(index: 1, viaVoice: true)))
    }
}
