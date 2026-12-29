import Foundation
import Testing
@testable import MeMeetCore

@Suite("Deep AX Search, Ranking & Biasing Label Extraction")
struct DeepAXSearchTests {

    // MARK: - 1. rankElementsForQuery: Tier Ordering & Tie-Breaking

    @Test("Ranks exact > prefixWord > wordBoundary > substring > fuzzy and respects maxMatches")
    func tierOrderingAndMaxMatches() {
        let elements: [InspectableUIElement] = [
            InspectableUIElement(id: 1, kind: .button, label: "Settimgs"),                      // fuzzy
            InspectableUIElement(id: 2, kind: .button, label: "AppSettingsPanel"),              // substring
            InspectableUIElement(id: 3, kind: .button, label: "Open Settings Panel"),           // wordBoundary
            InspectableUIElement(id: 4, kind: .button, label: "Settings Advanced Options"),     // prefixWord (longer)
            InspectableUIElement(id: 5, kind: .button, label: "Settings Panel"),                // prefixWord (shorter)
            InspectableUIElement(id: 6, kind: .button, label: "Settings"),                      // exact
            InspectableUIElement(id: 7, kind: .button, label: "Unrelated Button")               // no match
        ]

        let ranked = UIInspectorEngine.rankElementsForQuery(elements, query: "settings", maxMatches: 5)
        #expect(ranked.count == 5)
        #expect(ranked.map(\.id) == [6, 5, 4, 3, 2])

        let capped = UIInspectorEngine.rankElementsForQuery(elements, query: "settings", maxMatches: 2)
        #expect(capped.map(\.id) == [6, 5])
    }

    @Test("preferTab boosts tabs over equal-tier buttons without overriding higher match tiers")
    func preferTabBehavior() {
        let equalTierElements: [InspectableUIElement] = [
            InspectableUIElement(id: 1, kind: .button, label: "GitHub"),
            InspectableUIElement(id: 2, kind: .tab, label: "GitHub"),
            InspectableUIElement(id: 3, kind: .link, label: "GitHub Issues")
        ]

        let tabPreferred = UIInspectorEngine.rankElementsForQuery(
            equalTierElements,
            query: "GitHub",
            preferTab: true,
            maxMatches: 3
        )
        #expect(tabPreferred.first?.id == 2)
        #expect(tabPreferred.first?.kind == .tab)

        // Exact button still beats prefixWord tab even when preferTab is true
        let mixedTiers: [InspectableUIElement] = [
            InspectableUIElement(id: 10, kind: .tab, label: "GitHub Pull Requests"),
            InspectableUIElement(id: 11, kind: .button, label: "GitHub")
        ]
        let rankedMixed = UIInspectorEngine.rankElementsForQuery(
            mixedTiers,
            query: "GitHub",
            preferTab: true,
            maxMatches: 2
        )
        #expect(rankedMixed.first?.id == 11)
    }

    @Test("preferMenu boosts menu items over equal-tier controls and matches 1-level submenus")
    func preferMenuAndSubmenuLeafMatching() {
        let elements: [InspectableUIElement] = [
            InspectableUIElement(id: 1, kind: .button, label: "Settings"),
            InspectableUIElement(
                id: 2,
                kind: .menuItem,
                label: "Spotify (old) → Settings…",
                menuPath: ["Spotify (old)", "Settings…"]
            ),
            InspectableUIElement(
                id: 3,
                kind: .menuItem,
                label: "Playback → Repeat → Track",
                menuPath: ["Playback", "Repeat", "Track"]
            ),
            InspectableUIElement(
                id: 4,
                kind: .menuItem,
                label: "File → Export PDF"
            )
        ]

        // Default: shorter button wins exact tie over longer menu label
        let defaultRanked = UIInspectorEngine.rankElementsForQuery(elements, query: "Settings")
        #expect(defaultRanked.first?.id == 1)

        // preferMenu: menu item beats button on exact match
        let menuRanked = UIInspectorEngine.rankElementsForQuery(elements, query: "Settings", preferMenu: true)
        #expect(menuRanked.first?.id == 2)
        #expect(menuRanked.first?.kind == .menuItem)

        // 1-level submenu leaf match ("Track")
        let submenuRanked = UIInspectorEngine.rankElementsForQuery(elements, query: "Track", preferMenu: true)
        #expect(submenuRanked.first?.id == 3)

        // Menu item without explicit menuPath still extracts leaf after "→"
        let arrowFallback = UIInspectorEngine.rankElementsForQuery(elements, query: "Export PDF", preferMenu: true)
        #expect(arrowFallback.first?.id == 4)
    }

    @Test("Supports Russian UI synonyms and Cyrillic transliteration during deep ranking")
    func bilingualSynonymsAndTransliteration() {
        let elements: [InspectableUIElement] = [
            InspectableUIElement(id: 1, kind: .link, label: "Liked Songs · 432 songs"),
            InspectableUIElement(id: 2, kind: .menuItem, label: "Playback → Shuffle", menuPath: ["Playback", "Shuffle"]),
            InspectableUIElement(id: 3, kind: .tab, label: "Pull Requests — GitHub"),
            InspectableUIElement(id: 4, kind: .row, label: "Discover Weekly — Made for you"),
            InspectableUIElement(id: 5, kind: .button, label: "Preferences")
        ]

        let liked = UIInspectorEngine.rankElementsForQuery(elements, query: "любимые треки")
        #expect(liked.first?.id == 1)

        let shuffle = UIInspectorEngine.rankElementsForQuery(elements, query: "шафл", preferMenu: true)
        #expect(shuffle.first?.id == 2)

        let github = UIInspectorEngine.rankElementsForQuery(elements, query: "гитхаб", preferTab: true)
        #expect(github.first?.id == 3)

        let discover = UIInspectorEngine.rankElementsForQuery(elements, query: "дисковер")
        #expect(discover.first?.id == 4)

        let settings = UIInspectorEngine.rankElementsForQuery(elements, query: "настройки")
        #expect(settings.first?.id == 5)
    }

    @Test("Finds target buried past 75 elements and preserves original element IDs")
    func deepListBeyond75Cap() {
        var elements: [InspectableUIElement] = (1...120).map { i in
            InspectableUIElement(id: i, kind: .button, label: "Generic Action \(i)")
        }
        elements.append(InspectableUIElement(id: 121, kind: .link, label: "Release Radar"))
        elements.append(InspectableUIElement(id: 122, kind: .row, label: "Daily Mix 1 — Indie Rock"))

        let ranked = UIInspectorEngine.rankElementsForQuery(elements, query: "Release Radar", maxMatches: 4)
        #expect(ranked.first?.id == 121)
        #expect(ranked.first?.label == "Release Radar")
    }

    @Test("rankElementsForQuery handles empty and invalid inputs safely")
    func rankEdgeCases() {
        let sample = [InspectableUIElement(id: 1, kind: .button, label: "Play")]
        #expect(UIInspectorEngine.rankElementsForQuery(sample, query: "").isEmpty)
        #expect(UIInspectorEngine.rankElementsForQuery(sample, query: "   \n\t ").isEmpty)
        #expect(UIInspectorEngine.rankElementsForQuery(sample, query: "...!!!").isEmpty)
        #expect(UIInspectorEngine.rankElementsForQuery([], query: "Play").isEmpty)
        #expect(UIInspectorEngine.rankElementsForQuery(sample, query: "Play", maxMatches: 0).isEmpty)
        #expect(UIInspectorEngine.rankElementsForQuery(sample, query: "NonExistentControlXYZ").isEmpty)
    }

    // MARK: - 2. extractTopBiasingLabels

    @Test("Extracts clean labels in priority order (tab -> button -> link -> menu leaf) and excludes inputs/rows")
    func extractBiasingLabelsPriorityAndFiltering() {
        let snapshot = UIInspectionSnapshot(
            appName: "Spotify",
            appBundleId: "com.spotify.client",
            windowTitle: "Spotify",
            elements: [
                InspectableUIElement(id: 1, kind: .textField, label: "Search (typing: secret)"),
                InspectableUIElement(id: 2, kind: .row, label: "Alice — Hey are you free at 3pm?"),
                InspectableUIElement(id: 3, kind: .checkbox, label: "Autoplay"),
                InspectableUIElement(id: 4, kind: .popup, label: "Audio Quality"),
                InspectableUIElement(id: 5, kind: .menuItem, label: "Playback → Repeat → Track", menuPath: ["Playback", "Repeat", "Track"]),
                InspectableUIElement(id: 6, kind: .menuItem, label: "File → Save As…"),
                InspectableUIElement(id: 7, kind: .link, label: "Liked Songs"),
                InspectableUIElement(id: 8, kind: .button, label: "Play"),
                InspectableUIElement(id: 9, kind: .tab, label: "Home")
            ]
        )

        let labels = UIInspectorEngine.extractTopBiasingLabels(from: snapshot, limit: 25)
        #expect(labels == ["Home", "Play", "Liked Songs", "Track", "Save As"])
    }

    @Test("Enforces 2...28 char length bounds, strips edge punctuation, drops pure numbers/symbols, and deduplicates case-insensitively")
    func extractBiasingLabelsCleaningAndBounds() {
        let exactly28 = "Abcdefghij klmnopqrst uvwxyz" // 28 chars
        let exactly29 = "Abcdefghij klmnopqrst uvwxyz1" // 29 chars
        #expect(exactly28.count == 28)
        #expect(exactly29.count == 29)

        let snapshot = UIInspectionSnapshot(
            appName: "Browser",
            appBundleId: "com.google.Chrome",
            windowTitle: "Browser",
            elements: [
                InspectableUIElement(id: 1, kind: .tab, label: "X"),                          // too short (1)
                InspectableUIElement(id: 2, kind: .tab, label: "OK"),                         // min valid (2)
                InspectableUIElement(id: 3, kind: .tab, label: "12345"),                      // pure numbers
                InspectableUIElement(id: 4, kind: .tab, label: "12:45"),                      // timestamp
                InspectableUIElement(id: 5, kind: .tab, label: "99%"),                        // numeric + symbol
                InspectableUIElement(id: 6, kind: .tab, label: "••• --- ..."),                // pure punctuation/symbols
                InspectableUIElement(id: 7, kind: .button, label: "  • Settings…  "),         // cleaned -> "Settings"
                InspectableUIElement(id: 8, kind: .link, label: "settings"),                  // duplicate of "Settings"
                InspectableUIElement(id: 9, kind: .menuItem, label: "App → Settings…", menuPath: ["App", "Settings…"]), // duplicate
                InspectableUIElement(id: 10, kind: .button, label: "T3 Code"),                // alphanumeric with letters
                InspectableUIElement(id: 11, kind: .button, label: "«Настройки»"),            // Cyrillic with quotes
                InspectableUIElement(id: 12, kind: .link, label: exactly28),                  // max valid (28)
                InspectableUIElement(id: 13, kind: .link, label: exactly29)                   // too long (29)
            ]
        )

        let labels = UIInspectorEngine.extractTopBiasingLabels(from: snapshot, limit: 25)
        #expect(labels == ["OK", "Settings", "T3 Code", "Настройки", exactly28])

        let limited = UIInspectorEngine.extractTopBiasingLabels(from: snapshot, limit: 2)
        #expect(limited == ["OK", "Settings"])

        #expect(UIInspectorEngine.extractTopBiasingLabels(from: snapshot, limit: 0).isEmpty)
        #expect(UIInspectorEngine.extractTopBiasingLabels(from: UIInspectionSnapshot(), limit: 10).isEmpty)
    }

    // MARK: - 3. Row-Heading Context Enrichment (Settings Rows: "Thread details: 11 of 16 on")

    @Test("Enriches right-side dropdowns and buttons with left-side row heading while ignoring subtitles and far-left sidebar")
    func rowHeadingContextEnrichment() {
        let elements = [
            InspectableUIElement(id: 1, kind: .popup, label: "Match chat", frame: CGRect(x: 920, y: 120, width: 170, height: 34)),
            InspectableUIElement(id: 2, kind: .popup, label: "11 of 16 on", frame: CGRect(x: 920, y: 204, width: 170, height: 34)),
            InspectableUIElement(id: 3, kind: .button, label: "Customize", frame: CGRect(x: 920, y: 288, width: 170, height: 34))
        ]
        let staticLabels = [
            // Far-left sidebar labels on similar Y coordinates (must NOT override settings column headings!)
            UIInspectorEngine.StaticTextAnchor(text: "Appearance", frame: CGRect(x: 32, y: 124, width: 100, height: 18)),
            UIInspectorEngine.StaticTextAnchor(text: "General", frame: CGRect(x: 32, y: 208, width: 90, height: 18)),
            // Settings rows (heading + longer subtitle below)
            UIInspectorEngine.StaticTextAnchor(text: "HTML preview width", frame: CGRect(x: 300, y: 116, width: 180, height: 20)),
            UIInspectorEngine.StaticTextAnchor(text: "Let HTML previews in a chat grow wider than its messages.", frame: CGRect(x: 300, y: 140, width: 420, height: 16)),
            UIInspectorEngine.StaticTextAnchor(text: "Thread details", frame: CGRect(x: 300, y: 200, width: 140, height: 20)),
            UIInspectorEngine.StaticTextAnchor(text: "Choose what the thread details card shows. On the card, right-click.", frame: CGRect(x: 300, y: 224, width: 460, height: 16)),
            UIInspectorEngine.StaticTextAnchor(text: "Sidebar thread rows", frame: CGRect(x: 300, y: 284, width: 170, height: 20)),
            UIInspectorEngine.StaticTextAnchor(text: "Choose what sidebar thread cards show, and where.", frame: CGRect(x: 300, y: 308, width: 380, height: 16))
        ]

        let enriched = UIInspectorEngine.enrichControlLabelsWithRowHeadings(
            elements: elements,
            staticLabels: staticLabels
        )

        #expect(enriched.map(\.label) == [
            "HTML preview width: Match chat",
            "Thread details: 11 of 16 on",
            "Sidebar thread rows: Customize"
        ])

        // Verify query-guided ranking immediately finds #2 when searching for "Thread details"
        let ranked = UIInspectorEngine.rankElementsForQuery(enriched, query: "thread details")
        #expect(ranked.first?.id == 2)
        #expect(ranked.first?.label == "Thread details: 11 of 16 on")
    }

    // MARK: - 4. searchFrontmostWindow Guardrails

    @Test("searchFrontmostWindow returns empty snapshot for empty query or non-positive budgets")
    func searchFrontmostWindowGuardrails() {
        #expect(UIInspectorEngine.searchFrontmostWindow(query: "").isEmpty)
        #expect(UIInspectorEngine.searchFrontmostWindow(query: "   ").isEmpty)
        #expect(UIInspectorEngine.searchFrontmostWindow(query: "...").isEmpty)
        #expect(UIInspectorEngine.searchFrontmostWindow(query: "Settings", maxVisitedNodes: 0).isEmpty)
        #expect(UIInspectorEngine.searchFrontmostWindow(query: "Settings", maxMatches: 0).isEmpty)
    }
}
