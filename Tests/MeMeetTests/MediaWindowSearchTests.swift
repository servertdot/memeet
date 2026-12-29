import Foundation
import Testing
@testable import MeMeetCore

@Suite("Media, Window, Browser Tab & In-App Search Engine")
struct MediaWindowSearchTests {

    private static let sampleCandidates: [OpenWindowCandidate] = [
        OpenWindowCandidate(
            id: "win::101::0",
            kind: "window",
            appName: "Xcode",
            appBundleId: "com.apple.dt.Xcode",
            pid: 101,
            title: "MeMeet.xcodeproj",
            subtitle: "Xcode",
            windowIndex: 0
        ),
        OpenWindowCandidate(
            id: "win::102::0",
            kind: "window",
            appName: "Ghostty",
            appBundleId: "com.mitchellh.ghostty",
            pid: 102,
            title: "zsh — memeet",
            subtitle: "Ghostty",
            windowIndex: 0
        ),
        OpenWindowCandidate(
            id: "win::103::0",
            kind: "window",
            appName: "Google Chrome",
            appBundleId: "com.google.Chrome",
            pid: 103,
            title: "Pull Requests — GitHub",
            subtitle: "Google Chrome",
            windowIndex: 0
        ),
        OpenWindowCandidate(
            id: "tab::com.google.Chrome::1::1",
            kind: "browser_tab",
            appName: "Google Chrome",
            appBundleId: "com.google.Chrome",
            pid: 103,
            title: "Pull Requests — GitHub",
            subtitle: "github.com",
            windowIndex: 1,
            tabIndex: 1
        ),
        OpenWindowCandidate(
            id: "tab::com.google.Chrome::1::2",
            kind: "browser_tab",
            appName: "Google Chrome",
            appBundleId: "com.google.Chrome",
            pid: 103,
            title: "YouTube",
            subtitle: "youtube.com",
            windowIndex: 1,
            tabIndex: 2
        ),
        OpenWindowCandidate(
            id: "tab::com.apple.Safari::1::1",
            kind: "browser_tab",
            appName: "Safari",
            appBundleId: "com.apple.Safari",
            pid: 104,
            title: "GitHub Issues — swift-testing",
            subtitle: "github.com",
            windowIndex: 1,
            tabIndex: 1
        ),
        OpenWindowCandidate(
            id: "tab::company.thebrowser.Browser::1::3",
            kind: "browser_tab",
            appName: "Arc",
            appBundleId: "company.thebrowser.Browser",
            pid: 105,
            title: "Linear — Sprint 42",
            subtitle: "linear.app",
            windowIndex: 1,
            tabIndex: 3
        )
    ]

    private static func decodeArgs(_ plan: VoiceActionPlan?) -> [String: Any] {
        guard let data = plan?.rawArgumentsData,
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return [:]
        }
        return obj
    }

    // MARK: - 1. Media & Relative Volume Matching

    @Test("Matches RU and EN play/pause, next, previous media commands as low-risk media_control")
    func matchesMediaCommands() {
        let playPauseCases = [
            "пауза", "поставь на паузу", "плей", "играй", "воспроизведи",
            "продолжи музыку", "останови музыку", "pause", "play",
            "play pause", "resume music", "pause music", "Пауза, пожалуйста!"
        ]
        for cmd in playPauseCases {
            let plan = MediaAndWindowEngine.matchMediaOrVolumeCommand(cmd)
            #expect(plan?.tool == "media_control", "Expected media_control for '\(cmd)'")
            #expect(plan?.risk == .low)
            #expect(Self.decodeArgs(plan)["action"] as? String == "play_pause")
        }

        let nextCases = [
            "следующий трек", "следующая песня", "дальше", "пропусти трек", "скип",
            "next track", "next song", "skip track", "skip song"
        ]
        for cmd in nextCases {
            let plan = MediaAndWindowEngine.matchMediaOrVolumeCommand(cmd)
            #expect(plan?.tool == "media_control", "Expected next for '\(cmd)'")
            #expect(plan?.risk == .low)
            #expect(Self.decodeArgs(plan)["action"] as? String == "next")
        }

        let prevCases = [
            "предыдущий трек", "предыдущая песня", "прошлый трек",
            "previous track", "previous song", "prev track"
        ]
        for cmd in prevCases {
            let plan = MediaAndWindowEngine.matchMediaOrVolumeCommand(cmd)
            #expect(plan?.tool == "media_control", "Expected previous for '\(cmd)'")
            #expect(plan?.risk == .low)
            #expect(Self.decodeArgs(plan)["action"] as? String == "previous")
        }
    }

    @Test("Matches RU and EN relative volume commands with +/-15 delta")
    func matchesRelativeVolumeCommands() {
        let upCases = [
            "громче", "погромче", "сделай громче", "прибавь звук",
            "louder", "volume up", "turn up volume", "Сделай громче, пожалуйста"
        ]
        for cmd in upCases {
            let plan = MediaAndWindowEngine.matchMediaOrVolumeCommand(cmd)
            #expect(plan?.tool == "adjust_volume", "Expected adjust_volume +15 for '\(cmd)'")
            #expect(plan?.risk == .low)
            #expect(Self.decodeArgs(plan)["delta"] as? Int == 15)
        }

        let downCases = [
            "тише", "потише", "сделай тише", "убавь звук",
            "quieter", "volume down", "turn down volume"
        ]
        for cmd in downCases {
            let plan = MediaAndWindowEngine.matchMediaOrVolumeCommand(cmd)
            #expect(plan?.tool == "adjust_volume", "Expected adjust_volume -15 for '\(cmd)'")
            #expect(plan?.risk == .low)
            #expect(Self.decodeArgs(plan)["delta"] as? Int == -15)
        }
    }

    @Test("Media matcher rejects multi-step, long, and text-composition utterances")
    func mediaMatcherRejectsMultiStepAndComposition() {
        let rejected = [
            "пауза и открой сафари",
            "pause and open Safari",
            "напиши пауза в чат",
            "write play in notes",
            "громче потом выключи музыку",
            "сделай погромче и включи следующий трек",
            "please make the music much louder right now today",
            "переведи слово pause на русский"
        ]
        for cmd in rejected {
            #expect(MediaAndWindowEngine.matchMediaOrVolumeCommand(cmd) == nil, "Should reject '\(cmd)'")
        }
    }

    @Test("Volume clamping bounds values cleanly to 0...100")
    func volumeClamping() {
        #expect(MediaAndWindowEngine.clampVolume(current: 50, deltaPercent: 15) == 65)
        #expect(MediaAndWindowEngine.clampVolume(current: 95, deltaPercent: 15) == 100)
        #expect(MediaAndWindowEngine.clampVolume(current: 10, deltaPercent: -15) == 0)
        #expect(MediaAndWindowEngine.clampVolume(current: 0, deltaPercent: -15) == 0)
    }

    @Test("sendMediaKey rejects unsupported action strings")
    func sendMediaKeyRejectsInvalidAction() {
        #expect(throws: Error.self) {
            _ = try MediaAndWindowEngine.sendMediaKey("rewind_fast")
        }
    }

    // MARK: - 2. Browser Tab Parser & Window/Tab Matching

    @Test("parseBrowserTabLines parses control-delimited AppleScript output with URL hosts")
    func parsesBrowserTabLines() {
        let sep = "\u{1F}"
        let rec = "\u{1E}"
        let raw = [
            "1\(sep)1\(sep)Pull Requests · GitHub\(sep)https://www.github.com/org/repo/pulls",
            "1\(sep)2\(sep)YouTube\(sep)https://youtube.com/watch?v=123",
            "2\(sep)1\(sep)\(sep)https://docs.swift.org/swift-book/"
        ].joined(separator: rec) + rec

        let parsed = MediaAndWindowEngine.parseBrowserTabLines(
            raw,
            appName: "Google Chrome",
            appBundleId: "com.google.Chrome",
            pid: 555
        )

        #expect(parsed.count == 3)
        #expect(parsed[0].kind == "browser_tab")
        #expect(parsed[0].windowIndex == 1)
        #expect(parsed[0].tabIndex == 1)
        #expect(parsed[0].title == "Pull Requests · GitHub")
        #expect(parsed[0].subtitle == "github.com")

        #expect(parsed[1].title == "YouTube")
        #expect(parsed[1].subtitle == "youtube.com")

        // Empty title falls back to URL host
        #expect(parsed[2].title == "docs.swift.org")
        #expect(parsed[2].windowIndex == 2)
    }

    @Test("Exact browser tab match returns low-risk switch_browser_tab plan")
    func exactBrowserTabMatch() {
        let plan = MediaAndWindowEngine.matchWindowOrBrowserTabCommand(
            "переключись на вкладку YouTube",
            candidates: Self.sampleCandidates
        )
        #expect(plan != nil)
        #expect(plan?.tool == "switch_browser_tab")
        #expect(plan?.risk == .low)
        #expect(plan?.partialMatch == nil)

        let args = Self.decodeArgs(plan)
        #expect(args["app_name"] as? String == "Google Chrome")
        #expect(args["window_index"] as? Int == 1)
        #expect(args["tab_index"] as? Int == 2)
        #expect(args["title"] as? String == "YouTube")
    }

    @Test("Exact window match returns low-risk focus_window plan")
    func exactWindowMatch() {
        let plan = MediaAndWindowEngine.matchWindowOrBrowserTabCommand(
            "focus window Xcode",
            candidates: Self.sampleCandidates
        )
        #expect(plan != nil)
        #expect(plan?.tool == "focus_window")
        #expect(plan?.risk == .low)
        #expect(plan?.partialMatch == nil)

        let args = Self.decodeArgs(plan)
        #expect(args["pid"] as? Int == 101)
        #expect(args["window_index"] as? Int == 0)
        #expect(args["app_name"] as? String == "Xcode")
    }

    @Test("Partial / multiple browser tab matches return medium-risk proposal with ranked alternatives")
    func multipleBrowserTabMatchesReturnProposal() {
        let plan = MediaAndWindowEngine.matchWindowOrBrowserTabCommand(
            "переключись на вкладку гитхаб",
            candidates: Self.sampleCandidates
        )
        #expect(plan != nil)
        #expect(plan?.tool == "switch_browser_tab")
        #expect(plan?.risk == .medium)
        #expect(plan?.partialMatch != nil)

        let altTitles = plan?.partialMatch?.alternatives.map(\.title) ?? []
        #expect(altTitles.count == 2)
        #expect(altTitles.contains("Pull Requests — GitHub"))
        #expect(altTitles.contains("GitHub Issues — swift-testing"))

        // Confirming option 1 produces an executable low-risk switch_browser_tab plan
        let confirmed = plan!.confirmedPlan(selectingOptionIndex: 1)
        #expect(confirmed.risk == .low)
        #expect(confirmed.partialMatch == nil)
        #expect(confirmed.tool == "switch_browser_tab")
    }

    @Test("Single partial match on window title proposes medium-risk confirmation")
    func singlePartialWindowMatchProposesConfirmation() {
        let plan = MediaAndWindowEngine.matchWindowOrBrowserTabCommand(
            "открой окно memeet",
            candidates: Self.sampleCandidates
        )
        #expect(plan != nil)
        #expect(plan?.tool == "focus_window")
        #expect(plan?.risk == .medium)
        #expect(plan?.partialMatch != nil)
        let titles = plan?.partialMatch?.alternatives.map(\.title) ?? []
        #expect(titles.contains("MeMeet.xcodeproj"))
        #expect(titles.contains("zsh — memeet"))
    }

    @Test("Window/tab matcher ignores generic 'new tab' and multi-step commands")
    func windowTabMatcherGuards() {
        #expect(MediaAndWindowEngine.matchWindowOrBrowserTabCommand(
            "открой вкладку новую",
            candidates: Self.sampleCandidates
        ) == nil)
        #expect(MediaAndWindowEngine.matchWindowOrBrowserTabCommand(
            "open tab new",
            candidates: Self.sampleCandidates
        ) == nil)
        #expect(MediaAndWindowEngine.matchWindowOrBrowserTabCommand(
            "переключись на вкладку YouTube и поставь паузу",
            candidates: Self.sampleCandidates
        ) == nil)
    }

    // MARK: - 3. Fast Local In-App Search

    @Test("App-aware shortcut selection maps browsers/Spotify to cmd+l, chat/dev tools to cmd+k, others to cmd+f")
    func appAwareSearchShortcuts() {
        #expect(MediaAndWindowEngine.preferredSearchShortcut(for: "com.spotify.client") == "cmd+l")
        #expect(MediaAndWindowEngine.preferredSearchShortcut(for: "com.google.Chrome") == "cmd+l")
        #expect(MediaAndWindowEngine.preferredSearchShortcut(for: "com.brave.Browser") == "cmd+l")
        #expect(MediaAndWindowEngine.preferredSearchShortcut(for: "company.thebrowser.Browser") == "cmd+l")
        #expect(MediaAndWindowEngine.preferredSearchShortcut(for: "com.apple.Safari") == "cmd+l")
        #expect(MediaAndWindowEngine.preferredSearchShortcut(for: "org.mozilla.firefox") == "cmd+l")

        #expect(MediaAndWindowEngine.preferredSearchShortcut(for: "com.tinyspeck.slackmacgap") == "cmd+k")
        #expect(MediaAndWindowEngine.preferredSearchShortcut(for: "ru.keepcoder.Telegram") == "cmd+k")
        #expect(MediaAndWindowEngine.preferredSearchShortcut(for: "notion.id") == "cmd+k")
        #expect(MediaAndWindowEngine.preferredSearchShortcut(for: "com.hnc.Discord") == "cmd+k")
        #expect(MediaAndWindowEngine.preferredSearchShortcut(for: "com.linear") == "cmd+k")
        #expect(MediaAndWindowEngine.preferredSearchShortcut(for: "md.obsidian") == "cmd+k")
        #expect(MediaAndWindowEngine.preferredSearchShortcut(for: "com.microsoft.VSCode") == "cmd+k")

        #expect(MediaAndWindowEngine.preferredSearchShortcut(for: "com.apple.Notes") == "cmd+f")
        #expect(MediaAndWindowEngine.preferredSearchShortcut(for: "") == "cmd+f")
    }

    @Test("Fast in-app search matches RU/EN commands, preserves query casing, and includes AX search element_id when present")
    func fastInAppSearchWithAndWithoutAXField() {
        let snapshotWithSearch = UIInspectionSnapshot(
            appName: "Slack",
            appBundleId: "com.tinyspeck.slackmacgap",
            windowTitle: "Slack — Workspace",
            elements: [
                InspectableUIElement(id: 1, kind: .textField, label: "Message #general"),
                InspectableUIElement(id: 2, kind: .textField, label: "Search Workspace"),
                InspectableUIElement(id: 3, kind: .button, label: "Threads")
            ]
        )

        let slackPlan = MediaAndWindowEngine.matchFastInAppSearchCommand(
            "найди Swift Concurrency",
            appBundleId: "com.tinyspeck.slackmacgap",
            uiSnapshot: snapshotWithSearch
        )
        #expect(slackPlan?.tool == "in_app_search")
        #expect(slackPlan?.risk == .low)
        let slackArgs = Self.decodeArgs(slackPlan)
        #expect(slackArgs["query"] as? String == "Swift Concurrency")
        #expect(slackArgs["shortcut"] as? String == "cmd+k")
        #expect(slackArgs["element_id"] as? Int == 2)

        // Without matching search field in snapshot, element_id is omitted and app-aware shortcut is used
        let spotifyPlan = MediaAndWindowEngine.matchFastInAppSearchCommand(
            "search for Radiohead, please.",
            appBundleId: "com.spotify.client",
            uiSnapshot: nil
        )
        #expect(spotifyPlan?.tool == "in_app_search")
        #expect(spotifyPlan?.risk == .low)
        let spotifyArgs = Self.decodeArgs(spotifyPlan)
        #expect(spotifyArgs["query"] as? String == "Radiohead")
        #expect(spotifyArgs["shortcut"] as? String == "cmd+l")
        #expect(spotifyArgs["element_id"] == nil)

        // Russian search input label ("Поиск") also binds element_id
        let ruSnap = UIInspectionSnapshot(
            appName: "Telegram",
            appBundleId: "ru.keepcoder.Telegram",
            elements: [
                InspectableUIElement(id: 9, kind: .textField, label: "Поиск по чатам")
            ]
        )
        let tgPlan = MediaAndWindowEngine.matchFastInAppSearchCommand(
            "поищи Андрей",
            appBundleId: "ru.keepcoder.Telegram",
            uiSnapshot: ruSnap
        )
        let tgArgs = Self.decodeArgs(tgPlan)
        #expect(tgArgs["query"] as? String == "Андрей")
        #expect(tgArgs["shortcut"] as? String == "cmd+k")
        #expect(tgArgs["element_id"] as? Int == 9)
    }

    @Test("Fast in-app search rejects web search, meeting QA, and multi-step commands")
    func fastInAppSearchRejectsWebMeetingsAndMultiStep() {
        let rejected = [
            "найди в интернете погоду",
            "поищи в гугле swift 6",
            "найди на созвоне про бюджет",
            "найди на встрече решение",
            "поищи встречу с дизайнерами",
            "find meeting notes from yesterday",
            "search on the web for weather",
            "найди Radiohead и включи",
            "find settings and open"
        ]
        for cmd in rejected {
            #expect(
                MediaAndWindowEngine.matchFastInAppSearchCommand(
                    cmd,
                    appBundleId: "com.tinyspeck.slackmacgap",
                    uiSnapshot: nil
                ) == nil,
                "Should reject '\(cmd)'"
            )
        }
    }

    // MARK: - 4. Live Sound Cue Player

    @Test("LiveSoundCuePlayer maps every cue to a subtle system sound and safely handles disabled/enabled playback")
    func soundCuePlayerMappingsAndSafety() {
        #expect(LiveSoundCuePlayer.defaultVolume > 0 && LiveSoundCuePlayer.defaultVolume <= 0.3)
        #expect(LiveSoundCuePlayer.soundName(for: .commandAccepted) == "Tink")
        #expect(LiveSoundCuePlayer.soundName(for: .confirmationPrompt) == "Pop")
        #expect(LiveSoundCuePlayer.soundName(for: .actionSuccess) == "Hero")
        #expect(LiveSoundCuePlayer.soundName(for: .actionErrorOrCancel) == "Funk")

        // Calling with enabled: false is an immediate no-op and never crashes
        LiveSoundCuePlayer.play(.commandAccepted, enabled: false)
        LiveSoundCuePlayer.play(.actionErrorOrCancel, enabled: false)
    }
}
