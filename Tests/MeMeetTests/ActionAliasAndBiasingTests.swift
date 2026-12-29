import Foundation
import Testing
@testable import MeMeetCore

@Suite("Action Alias Memory & Live Context Biasing")
struct ActionAliasAndBiasingTests {

    private static func makeTempDatabasePath() -> String {
        NSTemporaryDirectory() + "memeet-alias-test-\(UUID().uuidString).sqlite"
    }

    private static func removeTempDatabaseFiles(at path: String) {
        let fm = FileManager.default
        try? fm.removeItem(atPath: path)
        try? fm.removeItem(atPath: path + "-wal")
        try? fm.removeItem(atPath: path + "-shm")
    }

    // MARK: - 1. Learned Action Aliases SQLite CRUD & NULL Upsert

    @Test("Global alias upsert (nil appBundleId) updates in place without creating duplicate rows")
    func globalAliasUpsertDeduplicatesNullBundleId() throws {
        let path = Self.makeTempDatabasePath()
        defer { Self.removeTempDatabaseFiles(at: path) }
        let db = try MeMeetDatabase(path: path)

        let first = try db.upsertActionAlias(
            query: "Спотифай",
            tool: "open_app",
            targetTitle: "Spotify (old)",
            targetPath: "/Applications/Spotify (old).app",
            appBundleId: nil
        )
        #expect(first.id > 0)
        #expect(first.queryNorm == "спотифай")
        #expect(first.appBundleId == nil)
        #expect(first.confirmCount == 1)

        // Repeated upsert with punctuation/casing differences and whitespace bundleId must update same row
        let second = try db.upsertActionAlias(
            query: "  спотифай! ",
            tool: "open_app",
            targetTitle: "Spotify",
            targetPath: "/Applications/Spotify.app",
            appBundleId: "   "
        )
        #expect(second.id == first.id)
        #expect(second.confirmCount == 2)
        #expect(second.targetTitle == "Spotify")
        #expect(second.targetPath == "/Applications/Spotify.app")
        #expect(second.appBundleId == nil)
        #expect(abs(second.createdAt.timeIntervalSince1970 - first.createdAt.timeIntervalSince1970) < 0.001)

        let all = try db.fetchActionAliases()
        #expect(all.count == 1)
        #expect(all[0].id == first.id)
        #expect(all[0].confirmCount == 2)
    }

    @Test("findActionAlias prefers app-scoped match over global match and isolates other apps")
    func findActionAliasRespectsAppScopeAndNormalization() throws {
        let path = Self.makeTempDatabasePath()
        defer { Self.removeTempDatabaseFiles(at: path) }
        let db = try MeMeetDatabase(path: path)

        // Global alias with confirmCount = 3
        try db.upsertActionAlias(
            query: "Настройки",
            tool: "trigger_menu_item",
            targetTitle: "System Settings",
            appBundleId: nil
        )
        try db.upsertActionAlias(
            query: "Настройки",
            tool: "trigger_menu_item",
            targetTitle: "System Settings",
            appBundleId: nil
        )
        try db.upsertActionAlias(
            query: "Настройки",
            tool: "trigger_menu_item",
            targetTitle: "System Settings",
            appBundleId: nil
        )

        // Spotify-scoped alias with confirmCount = 1
        try db.upsertActionAlias(
            query: "настройки",
            tool: "trigger_menu_item",
            targetTitle: "Spotify (old) → Settings…",
            appBundleId: "com.spotify.client"
        )

        // Slack-scoped alias with confirmCount = 2
        try db.upsertActionAlias(
            query: "любимые",
            tool: "click_ui_element",
            targetTitle: "Saved Items",
            appBundleId: "com.tinyspeck.slackmacgap"
        )

        // For Spotify: app-scoped match must win even though global has higher confirmCount
        let spotifyMatch = try db.findActionAlias(
            query: "  НАСТРОЙКИ?! ",
            appBundleId: "com.spotify.client"
        )
        #expect(spotifyMatch?.targetTitle == "Spotify (old) → Settings…")
        #expect(spotifyMatch?.appBundleId == "com.spotify.client")

        // For Safari (no app-scoped override): falls back to global alias
        let safariMatch = try db.findActionAlias(
            query: "настройки",
            appBundleId: "com.apple.Safari"
        )
        #expect(safariMatch?.targetTitle == "System Settings")
        #expect(safariMatch?.appBundleId == nil)

        // Slack-scoped alias must NOT leak into Spotify or global lookups
        #expect(try db.findActionAlias(query: "любимые", appBundleId: "com.spotify.client") == nil)
        #expect(try db.findActionAlias(query: "любимые", appBundleId: nil) == nil)
        #expect(try db.findActionAlias(query: "любимые", appBundleId: "com.tinyspeck.slackmacgap")?.targetTitle == "Saved Items")

        // Tool filter narrows lookup accurately
        try db.upsertActionAlias(
            query: "настройки",
            tool: "open_app",
            targetTitle: "System Settings App",
            targetPath: "/System/Applications/System Settings.app",
            appBundleId: nil
        )
        let appToolMatch = try db.findActionAlias(
            query: "настройки",
            appBundleId: "com.spotify.client",
            tool: "open_app"
        )
        #expect(appToolMatch?.targetTitle == "System Settings App")
        #expect(appToolMatch?.tool == "open_app")
    }

    @Test("findActionAlias normalizes ё/е and punctuation consistently")
    func findActionAliasNormalizesCyrillicYo() throws {
        let path = Self.makeTempDatabasePath()
        defer { Self.removeTempDatabaseFiles(at: path) }
        let db = try MeMeetDatabase(path: path)

        try db.upsertActionAlias(
            query: "Тёмная тема",
            tool: "run_shortcut",
            targetTitle: "Toggle Dark Mode"
        )

        let found = try db.findActionAlias(query: "темная тема!")
        #expect(found?.targetTitle == "Toggle Dark Mode")
        #expect(found?.queryNorm == "темная тема")
    }

    @Test("fetchActionAliases ordering, app filtering, delete, and clear")
    func fetchDeleteAndClearActionAliases() throws {
        let path = Self.makeTempDatabasePath()
        defer { Self.removeTempDatabaseFiles(at: path) }
        let db = try MeMeetDatabase(path: path)

        let a1 = try db.upsertActionAlias(query: "споти", tool: "open_app", targetTitle: "Spotify (old)")
        let a2 = try db.upsertActionAlias(query: "впн", tool: "open_app", targetTitle: "Lazylead VPN")
        _ = try db.upsertActionAlias(query: "впн", tool: "open_app", targetTitle: "Lazylead VPN")
        let a3 = try db.upsertActionAlias(
            query: "шафл",
            tool: "trigger_menu_item",
            targetTitle: "Playback → Shuffle",
            appBundleId: "com.spotify.client"
        )
        _ = try db.upsertActionAlias(
            query: "треды",
            tool: "click_ui_element",
            targetTitle: "Threads",
            appBundleId: "com.tinyspeck.slackmacgap"
        )

        // Global fetch (nil) returns all 4 ordered by confirm_count DESC, updated_at DESC
        let all = try db.fetchActionAliases()
        #expect(all.count == 4)
        #expect(all[0].id == a2.id)
        #expect(all[0].confirmCount == 2)

        // App-filtered fetch returns Spotify + global aliases only, prioritizing Spotify first
        let spotifyList = try db.fetchActionAliases(appBundleId: "com.spotify.client")
        #expect(spotifyList.count == 3)
        #expect(spotifyList[0].id == a3.id)
        #expect(!spotifyList.contains(where: { $0.appBundleId == "com.tinyspeck.slackmacgap" }))

        // Limit is respected
        let limited = try db.fetchActionAliases(limit: 2)
        #expect(limited.count == 2)

        // Single delete
        try db.deleteActionAlias(id: a1.id)
        let afterDelete = try db.fetchActionAliases()
        #expect(afterDelete.count == 3)
        #expect(!afterDelete.contains(where: { $0.id == a1.id }))

        // Clear all
        try db.clearActionAliases()
        #expect(try db.fetchActionAliases().isEmpty)
    }

    // MARK: - 2. LiveContextBiasingBuilder

    @Test("buildPhrases respects priority order and expands parenthetical app base names")
    func buildPhrasesPriorityOrderAndParentheticalAppNames() {
        let terms = [
            DictionaryTerm(phrase: "TinyASR", usageCount: 5),
            DictionaryTerm(phrase: "MeMeet", usageCount: 3)
        ]
        let smartContext = SmartContextSnapshot(
            appName: "Xcode",
            appBundleId: "com.apple.dt.Xcode",
            windowTitle: "LiveActionController.swift",
            nearbyText: "PartialMatchResolver"
        )
        let speakers = ["Саша", "Дмитрий"]
        let shortcuts = ["Утренний режим", "Focus Work"]
        let apps = [
            InstalledAppInfo(name: "Spotify (old)"),
            InstalledAppInfo(name: "T3 Code (Nightly)"),
            InstalledAppInfo(name: "Obsidian")
        ]
        let uiLabels = ["Liked Songs", "Discover Weekly"]

        let phrases = LiveContextBiasingBuilder.buildPhrases(
            dictionaryTerms: terms,
            smartContext: smartContext,
            speakerNames: speakers,
            shortcuts: shortcuts,
            installedApps: apps,
            uiLabels: uiLabels,
            maxPhrases: 100
        )

        // Verify all expected items are present
        #expect(phrases.contains("TinyASR"))
        #expect(phrases.contains("MeMeet"))
        #expect(phrases.contains("Саша"))
        #expect(phrases.contains("Утренний режим"))
        #expect(phrases.contains("Spotify"))
        #expect(phrases.contains("Spotify (old)"))
        #expect(phrases.contains("T3 Code"))
        #expect(phrases.contains("T3 Code (Nightly)"))
        #expect(phrases.contains("Obsidian"))
        #expect(phrases.contains("Liked Songs"))
        #expect(phrases.contains("Discover Weekly"))

        // Verify strict tier priority order
        let idxDict = phrases.firstIndex(of: "TinyASR")!
        let idxSpeaker = phrases.firstIndex(of: "Саша")!
        let idxShortcut = phrases.firstIndex(of: "Утренний режим")!
        let idxApp = phrases.firstIndex(of: "Spotify")!
        let idxUI = phrases.firstIndex(of: "Liked Songs")!

        #expect(idxDict < idxSpeaker)
        #expect(idxSpeaker < idxShortcut)
        #expect(idxShortcut < idxApp)
        #expect(idxApp < idxUI)
    }

    @Test("buildPhrases deduplicates case-insensitively across tiers and cleans noisy UI labels")
    func buildPhrasesDeduplicationAndUILabelCleaning() {
        let terms = [DictionaryTerm(phrase: "spotify")]
        let apps = [
            InstalledAppInfo(name: "Spotify (old)"),
            InstalledAppInfo(name: "Spotify")
        ]
        let uiLabels = [
            "  Settings…  ",
            "• Liked Songs •",
            "[Home]",
            "Playback → Shuffle",
            "A", // too short
            "...", // punctuation only
            "12345", // digits only
            "This label is way too long to be included in concise UI biasing", // > 28 chars
            "settings" // duplicate of "Settings…"
        ]

        let phrases = LiveContextBiasingBuilder.buildPhrases(
            dictionaryTerms: terms,
            smartContext: nil,
            speakerNames: ["SPOTIFY", "Аня"],
            shortcuts: ["аня", "Daily Sync"],
            installedApps: apps,
            uiLabels: uiLabels
        )

        // "spotify" kept from highest priority tier, not duplicated by speaker/app base/app name
        let spotifyMatches = phrases.filter { $0.lowercased() == "spotify" }
        #expect(spotifyMatches.count == 1)
        #expect(spotifyMatches[0] == "spotify")
        #expect(phrases.contains("Spotify (old)"))

        // Speaker "Аня" wins over shortcut "аня"
        let anyaMatches = phrases.filter { $0.lowercased() == "аня" }
        #expect(anyaMatches.count == 1)
        #expect(anyaMatches[0] == "Аня")

        // Cleaned UI labels included, noisy/invalid ones excluded
        #expect(phrases.contains("Settings"))
        #expect(phrases.contains("Liked Songs"))
        #expect(phrases.contains("Home"))
        #expect(phrases.contains("Playback Shuffle"))
        #expect(!phrases.contains("A"))
        #expect(!phrases.contains("..."))
        #expect(!phrases.contains("12345"))
        #expect(!phrases.contains(where: { $0.count > 28 && $0.contains("concise UI biasing") }))
    }

    @Test("buildPhrases honors maxPhrases cap including zero")
    func buildPhrasesMaxCap() {
        let terms = [
            DictionaryTerm(phrase: "Alpha"),
            DictionaryTerm(phrase: "Beta")
        ]
        let speakers = ["Gamma", "Delta"]
        let shortcuts = ["Epsilon"]
        let apps = [InstalledAppInfo(name: "Spotify (old)")]
        let uiLabels = ["Settings", "Library"]

        let capped = LiveContextBiasingBuilder.buildPhrases(
            dictionaryTerms: terms,
            smartContext: nil,
            speakerNames: speakers,
            shortcuts: shortcuts,
            installedApps: apps,
            uiLabels: uiLabels,
            maxPhrases: 4
        )
        #expect(capped == ["Alpha", "Beta", "Gamma", "Delta"])

        let empty = LiveContextBiasingBuilder.buildPhrases(
            dictionaryTerms: terms,
            smartContext: nil,
            speakerNames: speakers,
            shortcuts: shortcuts,
            installedApps: apps,
            uiLabels: uiLabels,
            maxPhrases: 0
        )
        #expect(empty.isEmpty)
    }
}
