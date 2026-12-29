import Testing
import Foundation
@testable import MeMeetCore

// MARK: - Helpers

private func makeTempSQLitePath(prefix: String = "memeet-db-test") -> String {
    NSTemporaryDirectory() + "\(prefix)-\(UUID().uuidString).sqlite"
}

private func removeSQLiteFiles(at path: String) {
    let fm = FileManager.default
    for suffix in ["", "-wal", "-shm"] {
        try? fm.removeItem(atPath: path + suffix)
    }
}

// MARK: - 1. SQLite Migrations, AudioPath & FTS5 Instant Search

@Suite("SQLite Migrations, AudioPath & FTS5 Instant Search", .serialized)
struct DatabaseFTS5AndAudioPathTests {

    @Test func testMeetingAudioPathPersistenceAndIdempotentMigration() throws {
        let dbPath = makeTempSQLitePath(prefix: "memeet-audiopath")
        defer { removeSQLiteFiles(at: dbPath) }

        let expectedPath = "/Users/tester/Library/Application Support/MeMeet/audio/meeting_1.m4a"
        let meetingId: Int64

        do {
            let db = try MeMeetDatabase(path: dbPath)
            let created = try db.insertMeeting(MeetingRecord(
                title: "Architecture Sync",
                language: "en",
                contextHint: "Audio playback",
                summaryMarkdown: "Discussed AAC recording.",
                status: .completed,
                durationMs: 120_000
            ))
            meetingId = created.id

            let initial = try #require(db.fetchMeeting(id: meetingId))
            #expect(initial.audioPath == nil)

            db.updateMeetingAudioPath(id: meetingId, audioPath: expectedPath)

            let updated = try #require(db.fetchMeeting(id: meetingId))
            #expect(updated.audioPath == expectedPath)

            let listed = try db.fetchMeetings()
            let listedMatch = try #require(listed.first(where: { $0.id == meetingId }))
            #expect(listedMatch.audioPath == expectedPath)

            // Also verify inserting directly with audioPath hydrates properly
            let direct = try db.insertMeeting(MeetingRecord(
                title: "Direct Audio Meeting",
                language: "ru",
                status: .completed,
                audioPath: "/tmp/direct_audio.m4a"
            ))
            let fetchedDirect = try #require(db.fetchMeeting(id: direct.id))
            #expect(fetchedDirect.audioPath == "/tmp/direct_audio.m4a")
        }

        // Re-open the same database file to verify idempotent migrations and disk persistence
        do {
            let reopened = try MeMeetDatabase(path: dbPath)
            let persisted = try #require(reopened.fetchMeeting(id: meetingId))
            #expect(persisted.audioPath == expectedPath)

            // Whitespace-only path should normalize to nil
            reopened.updateMeetingAudioPath(id: meetingId, audioPath: "   ")
            let cleared = try #require(reopened.fetchMeeting(id: meetingId))
            #expect(cleared.audioPath == nil)
        }
    }

    @Test func testFTS5SearchMatchesMeetingsSegmentsAndDictations() throws {
        let dbPath = makeTempSQLitePath(prefix: "memeet-fts-search")
        defer { removeSQLiteFiles(at: dbPath) }

        let db = try MeMeetDatabase(path: dbPath)

        let m1 = try db.insertMeeting(MeetingRecord(
            title: "Kubernetes Release Planning",
            language: "en",
            contextHint: "Q4 deployment roadmap",
            summaryMarkdown: "Agreed to migrate microservices cluster to Helm v4.",
            status: .completed
        ))
        let m2 = try db.insertMeeting(MeetingRecord(
            title: "Синк по диаризации и аудио",
            language: "ru",
            contextHint: "WeSpeaker CoreML",
            summaryMarkdown: "Обсудили автоопределение языка и качество микрофона.",
            status: .completed
        ))

        let segEN = try db.insertMeetingSegment(MeetingSegment(
            meetingId: m1.id,
            channel: .remote,
            speakerClusterId: "spk_1",
            speakerLabel: "Alice",
            startSec: 12.0,
            endSec: 18.5,
            rawText: "We should benchmark observability pipelines before Friday."
        ))
        let segRU = try db.insertMeetingSegment(MeetingSegment(
            meetingId: m2.id,
            channel: .me,
            speakerClusterId: "me",
            speakerLabel: "Андрей",
            startSec: 4.0,
            endSec: 9.2,
            rawText: "Новая диаризация уверенно разделяет голоса собеседников."
        ))

        let dict = try db.insertDictation(DictationRecord(
            title: "Quick PR Note",
            rawText: "Ship telemetry dashboard",
            finalText: "Ship observability telemetry dashboard to staging",
            appName: "Cursor",
            appBundleId: "com.todesktop.230313mzl4w4u92",
            language: "en"
        ))

        // 1. Meeting title & summary match
        let k8sHits = db.searchFTS(query: "Kubernetes")
        #expect(k8sHits.contains(where: { $0.kind == .meeting && $0.recordId == m1.id && $0.parentMeetingId == m1.id }))

        let helmHits = db.searchFTS(query: "Helm")
        #expect(helmHits.contains(where: { $0.kind == .meeting && $0.recordId == m1.id }))

        // 2. Prefix search across meetings, segments, and dictations
        let microPrefixHits = db.searchFTS(query: "microserv")
        #expect(microPrefixHits.contains(where: { $0.kind == .meeting && $0.recordId == m1.id }))

        let obsHits = db.searchFTS(query: "observab")
        let hasObsSegment = obsHits.contains { $0.kind == .segment && $0.recordId == segEN.id && $0.parentMeetingId == m1.id }
        let hasObsDict = obsHits.contains { $0.kind == .dictation && $0.recordId == dict.id && $0.parentMeetingId == nil }
        #expect(hasObsSegment)
        #expect(hasObsDict)

        // 3. Cyrillic / Russian exact & prefix search on segments and meetings
        let ruPrefixHits = db.searchFTS(query: "диариз")
        #expect(ruPrefixHits.contains(where: { $0.kind == .meeting && $0.recordId == m2.id }))
        #expect(ruPrefixHits.contains(where: { $0.kind == .segment && $0.recordId == segRU.id && $0.parentMeetingId == m2.id }))

        // 4. Limit enforcement
        let limited = db.searchFTS(query: "observab", limit: 1)
        #expect(limited.count == 1)
    }

    @Test func testFTS5StaysSyncedOnUpdatesAndDeletes() throws {
        let dbPath = makeTempSQLitePath(prefix: "memeet-fts-sync")
        defer { removeSQLiteFiles(at: dbPath) }

        let db = try MeMeetDatabase(path: dbPath)

        let meeting = try db.insertMeeting(MeetingRecord(
            title: "AlphaZephyr Kickoff",
            summaryMarkdown: "Original summary mentioning OldRocketToken",
            status: .completed
        ))
        let seg = try db.insertMeetingSegment(MeetingSegment(
            meetingId: meeting.id,
            channel: .remote,
            speakerClusterId: "spk_1",
            speakerLabel: "Speaker 1",
            startSec: 1.0,
            endSec: 5.0,
            rawText: "Initial transcript with LegacyPhraseX"
        ))
        let dict = try db.insertDictation(DictationRecord(
            title: "Draft Note",
            rawText: "Raw dictation DraftAlphaToken",
            finalText: "Raw dictation DraftAlphaToken",
            appName: "Slack"
        ))

        // Verify initial indexing
        #expect(db.searchFTS(query: "AlphaZephyr").contains(where: { $0.kind == .meeting && $0.recordId == meeting.id }))
        #expect(db.searchFTS(query: "LegacyPhraseX").contains(where: { $0.kind == .segment && $0.recordId == seg.id }))
        #expect(db.searchFTS(query: "DraftAlphaToken").contains(where: { $0.kind == .dictation && $0.recordId == dict.id }))

        // Update meeting metadata -> old terms removed, new terms indexed
        try db.updateMeetingMeta(
            id: meeting.id,
            title: "OmegaNova Review",
            summaryMarkdown: "Updated summary with FreshOrbitToken"
        )
        #expect(!db.searchFTS(query: "AlphaZephyr").contains(where: { $0.recordId == meeting.id }))
        #expect(!db.searchFTS(query: "OldRocketToken").contains(where: { $0.recordId == meeting.id }))
        #expect(db.searchFTS(query: "OmegaNova").contains(where: { $0.kind == .meeting && $0.recordId == meeting.id }))
        #expect(db.searchFTS(query: "FreshOrbitToken").contains(where: { $0.kind == .meeting && $0.recordId == meeting.id }))

        // Update segment text & speaker label
        try db.updateMeetingSegmentEdit(id: seg.id, editedText: "Corrected transcript with ModernPhraseY")
        try db.renameSpeakerCluster(meetingId: meeting.id, clusterId: "spk_1", newLabel: "Elena Petrova")
        #expect(!db.searchFTS(query: "LegacyPhraseX").contains(where: { $0.recordId == seg.id }))
        #expect(db.searchFTS(query: "ModernPhraseY").contains(where: { $0.kind == .segment && $0.recordId == seg.id }))
        #expect(db.searchFTS(query: "Elena").contains(where: { $0.kind == .segment && $0.recordId == seg.id }))

        // Update dictation edit
        try db.updateDictationEdit(id: dict.id, editedText: "Polished dictation FinalBetaToken")
        #expect(!db.searchFTS(query: "DraftAlphaToken").contains(where: { $0.recordId == dict.id }))
        #expect(db.searchFTS(query: "FinalBetaToken").contains(where: { $0.kind == .dictation && $0.recordId == dict.id }))

        // Delete dictation -> removed from FTS
        try db.deleteDictation(id: dict.id)
        #expect(db.searchFTS(query: "FinalBetaToken").isEmpty)

        // Delete meeting -> both meeting & cascaded segments removed from FTS
        try db.deleteMeeting(id: meeting.id)
        #expect(db.searchFTS(query: "OmegaNova").isEmpty)
        #expect(db.searchFTS(query: "ModernPhraseY").isEmpty)
    }

    @Test func testFTS5HandlesSpecialCharactersAndPunctuationSafely() throws {
        let dbPath = makeTempSQLitePath(prefix: "memeet-fts-special")
        defer { removeSQLiteFiles(at: dbPath) }

        let db = try MeMeetDatabase(path: dbPath)
        let meeting = try db.insertMeeting(MeetingRecord(
            title: "C++ & SwiftUI: \"Zero-Copy\" Pipeline",
            summaryMarkdown: "Checked AST/FTS5 sanitization for v0.4.0.",
            status: .completed
        ))

        // Empty / whitespace / zero limit
        #expect(db.searchFTS(query: "").isEmpty)
        #expect(db.searchFTS(query: "   \n\t  ").isEmpty)
        #expect(db.searchFTS(query: "SwiftUI", limit: 0).isEmpty)

        // Tricky FTS5 syntax characters, unbalanced quotes, operators, pure punctuation
        let trickyQueries = [
            "\"unclosed quote",
            "\"SwiftUI\" (AND OR NOT) *^~",
            "NEAR/3 \"Zero-Copy\" + [v0.4.0]?",
            "title:SwiftUI -NOT (())",
            "!@#$%^&*()_+-=[]{};':\",./<>?\\|`~",
            "--- ... ;;; \"\"\" '''",
            "SELECT * FROM meetings; DROP TABLE meetings;--"
        ]

        for q in trickyQueries {
            _ = db.searchFTS(query: q)
        }

        // Valid alphanumeric tokens embedded in punctuation still match cleanly
        let quotedHits = db.searchFTS(query: "\"SwiftUI\" (Pipeline)!")
        #expect(quotedHits.contains(where: { $0.kind == .meeting && $0.recordId == meeting.id }))
    }
}

// MARK: - 2. Global Meetings Chat Persistence

@Suite("Global Meetings Chat Persistence", .serialized)
struct GlobalMeetingsChatPersistenceTests {

    @Test func testGlobalChatThreadCRUD() throws {
        let dbPath = makeTempSQLitePath(prefix: "memeet-global-threads")
        defer { removeSQLiteFiles(at: dbPath) }

        let db = try MeMeetDatabase(path: dbPath)

        // Empty title defaults cleanly
        let t1 = db.createGlobalChatThread(title: "   ")
        #expect(t1.id > 0)
        #expect(t1.title == "New Question")

        let t2 = db.createGlobalChatThread(title: "Q4 Roadmap Decisions")
        #expect(t2.id > t1.id)
        #expect(t2.title == "Q4 Roadmap Decisions")

        let threads = db.fetchGlobalChatThreads(limit: 50)
        #expect(threads.count == 2)
        #expect(Set(threads.map(\.id)) == Set([t1.id, t2.id]))

        // Limit enforcement
        #expect(db.fetchGlobalChatThreads(limit: 1).count == 1)

        // Rename
        db.updateGlobalChatThreadTitle(id: t1.id, title: "Audio & Diarization Recap")
        let afterRename = db.fetchGlobalChatThreads()
        let renamed = try #require(afterRename.first(where: { $0.id == t1.id }))
        #expect(renamed.title == "Audio & Diarization Recap")

        // Delete removes thread and cascades messages
        _ = db.insertGlobalChatMessage(
            threadId: t2.id,
            role: .user,
            text: "Temporary message"
        )
        #expect(db.fetchGlobalChatMessages(threadId: t2.id).count == 1)

        db.deleteGlobalChatThread(id: t2.id)
        let remaining = db.fetchGlobalChatThreads()
        #expect(remaining.count == 1)
        #expect(remaining.first?.id == t1.id)
        #expect(db.fetchGlobalChatMessages(threadId: t2.id).isEmpty)
    }

    @Test func testGlobalChatMessagesAndCitationsLosslessRoundTrip() throws {
        let dbPath = makeTempSQLitePath(prefix: "memeet-global-messages")
        defer { removeSQLiteFiles(at: dbPath) }

        let threadId: Int64
        let expectedCitations = [
            GlobalChatCitation(meetingId: 101, title: "Product Sync — Audio & Diarization", dateLabel: "Dec 28, 2026"),
            GlobalChatCitation(meetingId: 205, title: "Архитектурный ревью \"v0.4.0\"", dateLabel: "29 дек 2026")
        ]

        do {
            let db = try MeMeetDatabase(path: dbPath)
            let thread = db.createGlobalChatThread(title: "Cross-Meeting Action Items")
            threadId = thread.id

            let userMsg = db.insertGlobalChatMessage(
                threadId: threadId,
                role: .user,
                text: "What did we decide about .m4a recording and FTS5?",
                citations: []
            )
            #expect(userMsg.id > 0)
            #expect(userMsg.role == .user)
            #expect(userMsg.citations.isEmpty)

            let assistantMsg = db.insertGlobalChatMessage(
                threadId: threadId,
                role: .assistant,
                text: "You agreed to store dual-channel `.m4a` AAC files and index transcripts in SQLite FTS5.",
                citations: expectedCitations
            )
            #expect(assistantMsg.id > userMsg.id)
            #expect(assistantMsg.citations == expectedCitations)
        }

        // Verify persistence and lossless citation decoding after reopening DB
        do {
            let reopened = try MeMeetDatabase(path: dbPath)
            let messages = reopened.fetchGlobalChatMessages(threadId: threadId)
            #expect(messages.count == 2)

            #expect(messages[0].role == .user)
            #expect(messages[0].text == "What did we decide about .m4a recording and FTS5?")
            #expect(messages[0].citations.isEmpty)

            #expect(messages[1].role == .assistant)
            #expect(messages[1].citations.count == 2)
            #expect(messages[1].citations == expectedCitations)
            #expect(messages[1].citations[0].meetingId == 101)
            #expect(messages[1].citations[0].title == "Product Sync — Audio & Diarization")
            #expect(messages[1].citations[0].dateLabel == "Dec 28, 2026")
            #expect(messages[1].citations[1].meetingId == 205)
            #expect(messages[1].citations[1].title == "Архитектурный ревью \"v0.4.0\"")
            #expect(messages[1].citations[1].dateLabel == "29 дек 2026")
        }
    }
}

// MARK: - 3. Knowledge Backup, Learning Analytics & Learning Clips Archive

@Suite("Knowledge Backup, Learning Analytics & Clips Archive", .serialized)
struct KnowledgeBackupAnalyticsAndClipsTests {

    private func makeDeterministic256Centroid(seed: Float = 1.0) -> [Float] {
        var raw = (0..<256).map { i -> Float in
            let x = Float(i) * 0.137 + seed
            return sin(x) * 0.75 + cos(x * 2.3) * 0.25
        }
        let norm = sqrt(raw.reduce(0) { $0 + $1 * $1 })
        if norm > 1e-6 {
            raw = raw.map { $0 / norm }
        }
        return raw
    }

    @Test func testKnowledgeBackupExportMergeAndReplaceRoundTripBitForBit() throws {
        let srcPath = makeTempSQLitePath(prefix: "memeet-backup-src")
        let dstPath = makeTempSQLitePath(prefix: "memeet-backup-dst")
        defer {
            removeSQLiteFiles(at: srcPath)
            removeSQLiteFiles(at: dstPath)
        }

        let srcDB = try MeMeetDatabase(path: srcPath)

        // Populate terms (global + app-scoped, manual + auto-learned)
        try srcDB.upsertTerm(phrase: "TinyASR", appBundleId: nil, boostScore: 1.6, source: .manual)
        try srcDB.upsertTerm(phrase: "TinyASR", appBundleId: nil, boostScore: 1.6, source: .manual) // usageCount == 2
        try srcDB.upsertTerm(phrase: "WeSpeaker", appBundleId: "com.todesktop.230313mzl4w4u92", boostScore: 1.5, source: .autoEdit)

        // Populate correction pairs
        try srcDB.upsertCorrection(wrongText: "Гранула", rightText: "Granola", appBundleId: nil, autoApply: true)
        try srcDB.upsertCorrection(wrongText: "Гранула", rightText: "Granola", appBundleId: nil, autoApply: true) // confirmCount == 2
        try srcDB.upsertCorrection(wrongText: "мимит", rightText: "MeMeet", appBundleId: "com.tinyspeck.slackmacgap", autoApply: false)

        // Populate learned action aliases
        try srcDB.upsertActionAlias(
            query: "открой проект",
            tool: "open_app_or_window",
            targetTitle: "memeet — Cursor",
            targetPath: "/Users/andrey/personal/memeet",
            appBundleId: "com.todesktop.230313mzl4w4u92"
        )
        try srcDB.upsertActionAlias(
            query: "музыка пауза",
            tool: "media_control",
            targetTitle: "Play/Pause",
            targetPath: nil,
            appBundleId: nil
        )

        // Populate speaker profile with a 256-dim Float32 voice embedding centroid
        let centroid256 = makeDeterministic256Centroid(seed: 0.42)
        #expect(centroid256.count == 256)
        let savedProfile = try srcDB.upsertSpeakerProfile(
            name: "Andrey",
            newEmbeddings: [centroid256],
            notes: "Primary host voice"
        )
        #expect(savedProfile.centroid.count == 256)

        // Export JSON
        let jsonData = try KnowledgeBackupManager.exportJSON(from: srcDB, appVersion: "0.4.0")
        let jsonText = try #require(String(data: jsonData, encoding: .utf8))
        #expect(jsonText.contains("\"appVersion\" : \"0.4.0\""))
        #expect(jsonText.contains("\"schemaVersion\" : 1"))

        // Import into fresh target DB in .merge mode
        let dstDB = try MeMeetDatabase(path: dstPath)
        let mergeSummary = try KnowledgeBackupManager.importJSON(jsonData, into: dstDB, mode: .merge)
        #expect(mergeSummary == KnowledgeImportSummary(
            termsImported: 2,
            correctionsImported: 2,
            aliasesImported: 2,
            profilesImported: 1
        ))

        let dstTerms = try dstDB.fetchTerms()
        #expect(dstTerms.count == 2)
        let tinyTerm = try #require(dstTerms.first(where: { $0.phrase == "TinyASR" }))
        #expect(tinyTerm.usageCount == 2)
        #expect(tinyTerm.boostScore == 1.6)
        #expect(tinyTerm.source == .manual)
        let weSpeakerTerm = try #require(dstTerms.first(where: { $0.phrase == "WeSpeaker" }))
        #expect(weSpeakerTerm.appBundleId == "com.todesktop.230313mzl4w4u92")
        #expect(weSpeakerTerm.source == .autoEdit)

        let dstCorrections = try dstDB.fetchCorrections()
        #expect(dstCorrections.count == 2)
        let granolaRule = try #require(dstCorrections.first(where: { $0.wrongText == "Гранула" }))
        #expect(granolaRule.rightText == "Granola")
        #expect(granolaRule.confirmCount == 2)
        #expect(granolaRule.autoApply == true)
        let memeetRule = try #require(dstCorrections.first(where: { $0.wrongText == "мимит" }))
        #expect(memeetRule.rightText == "MeMeet")
        #expect(memeetRule.appBundleId == "com.tinyspeck.slackmacgap")
        #expect(memeetRule.autoApply == false)

        let dstAliases = try dstDB.fetchActionAliases()
        #expect(dstAliases.count == 2)
        let projectAlias = try #require(dstAliases.first(where: { $0.targetTitle == "memeet — Cursor" }))
        #expect(projectAlias.tool == "open_app_or_window")
        #expect(projectAlias.targetPath == "/Users/andrey/personal/memeet")
        #expect(projectAlias.appBundleId == "com.todesktop.230313mzl4w4u92")

        // Verify 256-dim Float32 centroid round-trips BIT-FOR-BIT!
        let dstProfiles = try dstDB.fetchSpeakerProfiles()
        #expect(dstProfiles.count == 1)
        let importedProfile = try #require(dstProfiles.first)
        #expect(importedProfile.name == "Andrey")
        #expect(importedProfile.notes == "Primary host voice")
        #expect(importedProfile.centroid.count == 256)
        for i in 0..<256 {
            #expect(importedProfile.centroid[i].bitPattern == savedProfile.centroid[i].bitPattern)
        }

        // Now add extra data to target DB and import in .replace mode -> old extra data must be cleanly replaced
        try dstDB.upsertTerm(phrase: "StaleExtraTerm", appBundleId: nil, source: .manual)
        try dstDB.upsertCorrection(wrongText: "старое", rightText: "новое", appBundleId: nil, autoApply: true)
        try dstDB.upsertActionAlias(query: "stale alias", tool: "hotkey", targetTitle: "Cmd+Z")
        try dstDB.upsertSpeakerProfile(name: "Temporary Guest", newEmbeddings: [makeDeterministic256Centroid(seed: 9.9)])

        #expect((try dstDB.fetchTerms()).count == 3)
        #expect((try dstDB.fetchCorrections()).count == 3)
        #expect((try dstDB.fetchActionAliases()).count == 3)
        #expect((try dstDB.fetchSpeakerProfiles()).count == 2)

        let replaceSummary = try KnowledgeBackupManager.importJSON(jsonData, into: dstDB, mode: .replace)
        #expect(replaceSummary == KnowledgeImportSummary(
            termsImported: 2,
            correctionsImported: 2,
            aliasesImported: 2,
            profilesImported: 1
        ))

        let replacedTerms = try dstDB.fetchTerms()
        #expect(replacedTerms.count == 2)
        #expect(!replacedTerms.contains(where: { $0.phrase == "StaleExtraTerm" }))

        let replacedCorrections = try dstDB.fetchCorrections()
        #expect(replacedCorrections.count == 2)
        #expect(!replacedCorrections.contains(where: { $0.wrongText == "старое" }))

        let replacedAliases = try dstDB.fetchActionAliases()
        #expect(replacedAliases.count == 2)
        #expect(!replacedAliases.contains(where: { $0.targetTitle == "Cmd+Z" }))

        let replacedProfiles = try dstDB.fetchSpeakerProfiles()
        #expect(replacedProfiles.count == 1)
        #expect(replacedProfiles[0].name == "Andrey")
        for i in 0..<256 {
            #expect(replacedProfiles[0].centroid[i].bitPattern == savedProfile.centroid[i].bitPattern)
        }
    }

    @Test func testKnowledgeBackupRejectsCorruptedOrUnsupportedPayloads() throws {
        let dbPath = makeTempSQLitePath(prefix: "memeet-backup-err")
        defer { removeSQLiteFiles(at: dbPath) }
        let db = try MeMeetDatabase(path: dbPath)

        // Invalid JSON
        #expect(throws: KnowledgeBackupError.self) {
            _ = try KnowledgeBackupManager.importJSON(Data("not json".utf8), into: db, mode: .merge)
        }

        // Unsupported future schema version
        let futureSchema = Data("""
        { "schemaVersion": 99, "appVersion": "9.0.0" }
        """.utf8)
        do {
            _ = try KnowledgeBackupManager.importJSON(futureSchema, into: db, mode: .merge)
            Issue.record("Expected unsupportedSchemaVersion error")
        } catch let err as KnowledgeBackupError {
            #expect(err == .unsupportedSchemaVersion(99))
        }

        // Corrupted embedding dimension mismatch
        let badEmbedding = Data("""
        {
          "schemaVersion": 1,
          "appVersion": "0.4.0",
          "speakerProfiles": [
            {
              "name": "Broken",
              "centroidBase64": "AAAA",
              "centroidDimension": 256,
              "sampleCount": 1,
              "notes": "",
              "createdAt": "2026-12-29T10:00:00Z",
              "updatedAt": "2026-12-29T10:00:00Z"
            }
          ]
        }
        """.utf8)
        do {
            _ = try KnowledgeBackupManager.importJSON(badEmbedding, into: db, mode: .merge)
            Issue.record("Expected corruptedProfileEmbedding error")
        } catch let err as KnowledgeBackupError {
            #expect(err == .corruptedProfileEmbedding("Broken"))
        }
    }

    @Test func testLearningAnalyticsSnapshotComputesAccurateMetricsAndBreakdown() throws {
        let dbPath = makeTempSQLitePath(prefix: "memeet-analytics")
        defer { removeSQLiteFiles(at: dbPath) }

        let db = try MeMeetDatabase(path: dbPath)

        // Dictations across Cursor (3) and Slack (2)
        _ = try db.insertDictation(DictationRecord(
            title: "Cursor 1",
            rawText: "fix swift ui",
            finalText: "fix SwiftUI",
            editedText: "fix SwiftUI layout", // manually edited (#1)
            appName: "Cursor",
            appBundleId: "com.todesktop.230313mzl4w4u92",
            appliedCorrectionsCount: 2
        ))
        _ = try db.insertDictation(DictationRecord(
            title: "Cursor 2",
            rawText: "run tests",
            finalText: "run tests",
            editedText: "run tests", // identical to finalText -> NOT manually edited
            appName: "Cursor",
            appBundleId: "com.todesktop.230313mzl4w4u92",
            appliedCorrectionsCount: 1
        ))
        _ = try db.insertDictation(DictationRecord(
            title: "Cursor 3",
            rawText: "commit changes",
            finalText: "commit changes",
            editedText: nil,
            appName: "Cursor",
            appBundleId: "com.todesktop.230313mzl4w4u92",
            appliedCorrectionsCount: 0
        ))
        _ = try db.insertDictation(DictationRecord(
            title: "Slack 1",
            rawText: "hello team",
            finalText: "Hello team",
            editedText: "Hello team, shipping v0.4.0!", // manually edited (#2)
            appName: "Slack",
            appBundleId: "com.tinyspeck.slackmacgap",
            appliedCorrectionsCount: 3
        ))
        _ = try db.insertDictation(DictationRecord(
            title: "Slack 2",
            rawText: "looks good",
            finalText: "Looks good",
            editedText: nil,
            appName: "Slack",
            appBundleId: "com.tinyspeck.slackmacgap",
            appliedCorrectionsCount: 1
        ))

        // Terms (1 manual + 2 auto-learned)
        try db.upsertTerm(phrase: "MeMeet", source: .manual)
        try db.upsertTerm(phrase: "TinyASR", source: .autoEdit)
        try db.upsertTerm(phrase: "WeSpeaker", source: .transcriptEdit)

        // Correction rules with differing confirmation counts
        try db.upsertCorrection(wrongText: "гранула", rightText: "Granola")
        try db.upsertCorrection(wrongText: "гранула", rightText: "Granola")
        try db.upsertCorrection(wrongText: "гранула", rightText: "Granola") // confirmCount = 3
        try db.upsertCorrection(wrongText: "свифт", rightText: "SwiftUI")  // confirmCount = 1

        // Action alias & speaker profile
        try db.upsertActionAlias(query: "open slack", tool: "open_app_or_window", targetTitle: "Slack")
        try db.upsertSpeakerProfile(name: "Alex", newEmbeddings: [makeDeterministic256Centroid(seed: 2.0)])

        let snapshot = db.fetchLearningAnalytics()
        #expect(snapshot.totalDictations == 5)
        #expect(snapshot.manuallyEditedDictations == 2)
        #expect(snapshot.totalAutoCorrectionsApplied == 7)
        #expect(snapshot.dictionaryTermsCount == 3)
        #expect(snapshot.autoLearnedTermsCount == 2)
        #expect(snapshot.correctionRulesCount == 2)
        #expect(snapshot.totalRuleConfirmations == 4)
        #expect(snapshot.learnedAliasesCount == 1)
        #expect(snapshot.speakerProfilesCount == 1)

        // Top replacements ordered by confirmCount DESC
        #expect(snapshot.topReplacements.count == 2)
        #expect(snapshot.topReplacements.first?.wrongText == "гранула")
        #expect(snapshot.topReplacements.first?.rightText == "Granola")
        #expect(snapshot.topReplacements.first?.confirmCount == 3)

        // App breakdown ordered by dictationsCount DESC
        #expect(snapshot.appBreakdown.count == 2)
        #expect(snapshot.appBreakdown[0] == LearningAppBreakdown(appName: "Cursor", dictationsCount: 3, correctionsApplied: 3))
        #expect(snapshot.appBreakdown[1] == LearningAppBreakdown(appName: "Slack", dictationsCount: 2, correctionsApplied: 4))
    }

    @Test func testLearningClipsArchiveSaveStatsAndClearOnIsolatedDirectory() throws {
        let previousDir = LearningClipsArchive.directoryURL
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("memeet-clips-test-\(UUID().uuidString)", isDirectory: true)
        LearningClipsArchive.directoryURL = tempDir
        defer {
            LearningClipsArchive.clearAll()
            try? FileManager.default.removeItem(at: tempDir)
            LearningClipsArchive.directoryURL = previousDir
        }

        // Initially empty
        let emptyStats = LearningClipsArchive.stats()
        #expect(emptyStats.clipCount == 0)
        #expect(emptyStats.totalBytes == 0)

        // Empty samples should be ignored
        let ignored = LearningClipsArchive.saveClip(
            samples: [],
            rawText: "raw",
            correctedText: "corrected",
            language: "en",
            appBundleId: nil
        )
        #expect(ignored == nil)

        // Save two clips
        let samples1 = (0..<1600).map { sin(Float($0) * 0.05) * 0.5 }
        let samples2 = (0..<800).map { cos(Float($0) * 0.08) * 0.4 }

        let url1 = try #require(LearningClipsArchive.saveClip(
            samples: samples1,
            rawText: "Гранула работает",
            correctedText: "Granola работает",
            language: "ru",
            appBundleId: "com.tinyspeck.slackmacgap"
        ))
        let url2 = try #require(LearningClipsArchive.saveClip(
            samples: samples2,
            rawText: "tiny asr",
            correctedText: "TinyASR",
            language: "en",
            appBundleId: "com.todesktop.230313mzl4w4u92"
        ))

        #expect(FileManager.default.fileExists(atPath: url1.path))
        #expect(FileManager.default.fileExists(atPath: url2.path))
        #expect(url1.path != url2.path)

        // Verify valid 16-bit mono WAV header + payload size (44 header bytes + samples * 2)
        let wavData = try Data(contentsOf: url1)
        #expect(wavData.count == 44 + samples1.count * 2)
        #expect(String(data: wavData.prefix(4), encoding: .ascii) == "RIFF")
        #expect(String(data: wavData[8..<12], encoding: .ascii) == "WAVE")

        // Verify companion JSON metadata exists and contains expected fields
        let metaURL = url1.deletingPathExtension().appendingPathExtension("json")
        #expect(FileManager.default.fileExists(atPath: metaURL.path))
        let metaText = try String(contentsOf: metaURL, encoding: .utf8)
        #expect(metaText.contains("Granola работает"))
        #expect(metaText.contains("com.tinyspeck.slackmacgap"))

        let afterSave = LearningClipsArchive.stats()
        #expect(afterSave.clipCount == 2)
        #expect(afterSave.totalBytes > Int64(wavData.count))

        // Clear all clips
        LearningClipsArchive.clearAll()
        let afterClear = LearningClipsArchive.stats()
        #expect(afterClear.clipCount == 0)
        #expect(afterClear.totalBytes == 0)
    }
}

// MARK: - 4. UpdateChecker, SemanticVersion & LaunchAtLogin

@Suite("UpdateChecker, SemanticVersion & LaunchAtLogin")
struct UpdateCheckerAndSystemTests {

    @Test func testSemanticVersionParsingAndOrdering() throws {
        let v030 = try #require(SemanticVersion("0.3.0"))
        let v040 = try #require(SemanticVersion("0.4.0"))
        let v040Prefixed = try #require(SemanticVersion("v0.4.0"))
        let v040Upper = try #require(SemanticVersion("  V0.4.0  "))
        let v0100 = try #require(SemanticVersion("0.10.0"))
        let v100 = try #require(SemanticVersion("1.0.0"))
        let vBeta = try #require(SemanticVersion("1.2.3-beta.1"))
        let vBuild = try #require(SemanticVersion("1.2.3+build.42"))
        let vTwoPart = try #require(SemanticVersion("2.5"))

        #expect(v040 == v040Prefixed)
        #expect(v040 == v040Upper)
        #expect(v040.description == "0.4.0")
        #expect(v0100.major == 0 && v0100.minor == 10 && v0100.patch == 0)
        #expect(vBeta == SemanticVersion(major: 1, minor: 2, patch: 3))
        #expect(vBuild == vBeta)
        #expect(vTwoPart == SemanticVersion(major: 2, minor: 5, patch: 0))

        // Strict numeric SemVer ordering (0.10.0 > 0.4.0, not lexicographical)
        #expect(v030 < v040)
        #expect(v040 < v0100)
        #expect(v0100 < v100)
        #expect(v100 < vBeta)
        #expect(!(v040 < v030))
        #expect(!(v040 < v040Prefixed))

        // Invalid inputs return nil
        #expect(SemanticVersion("") == nil)
        #expect(SemanticVersion("   ") == nil)
        #expect(SemanticVersion("v") == nil)
        #expect(SemanticVersion("1") == nil)
        #expect(SemanticVersion("1.2.3.4") == nil)
        #expect(SemanticVersion("0.x.1") == nil)
        #expect(SemanticVersion("0.-1.0") == nil)
    }

    @Test func testParseGitHubReleaseJSONPrefersDMGOverZip() throws {
        let jsonWithDMG = Data("""
        {
          "tag_name": "v0.5.0",
          "name": "MeMeet 0.5.0 — Mega Release",
          "body": "## Highlights\\n- Audio playback\\n- FTS5 Search",
          "html_url": "https://github.com/servertdot/memeet/releases/tag/v0.5.0",
          "published_at": "2026-12-29T12:30:00Z",
          "assets": [
            {
              "name": "MeMeet-0.5.0-arm64.zip",
              "browser_download_url": "https://github.com/servertdot/memeet/releases/download/v0.5.0/MeMeet-0.5.0-arm64.zip"
            },
            {
              "name": "MeMeet-0.5.0-arm64.dmg",
              "browser_download_url": "https://github.com/servertdot/memeet/releases/download/v0.5.0/MeMeet-0.5.0-arm64.dmg"
            }
          ]
        }
        """.utf8)

        let release = try UpdateChecker.parseGitHubReleaseJSON(jsonWithDMG)
        #expect(release.tagName == "v0.5.0")
        #expect(release.version == SemanticVersion(major: 0, minor: 5, patch: 0))
        #expect(release.title == "MeMeet 0.5.0 — Mega Release")
        #expect(release.notes.contains("Audio playback"))
        #expect(release.htmlURL.absoluteString == "https://github.com/servertdot/memeet/releases/tag/v0.5.0")
        #expect(release.dmgDownloadURL?.absoluteString == "https://github.com/servertdot/memeet/releases/download/v0.5.0/MeMeet-0.5.0-arm64.dmg")
        #expect(release.publishedAt != nil)

        // Fallback to .zip when .dmg is absent, and title fallback to tagName when name is blank
        let jsonZipOnly = Data("""
        {
          "tag_name": "v0.4.1",
          "name": "   ",
          "body": "Bug fixes",
          "html_url": "https://github.com/servertdot/memeet/releases/tag/v0.4.1",
          "assets": [
            {
              "name": "MeMeet-0.4.1.zip",
              "browser_download_url": "https://github.com/servertdot/memeet/releases/download/v0.4.1/MeMeet-0.4.1.zip"
            }
          ]
        }
        """.utf8)

        let zipRelease = try UpdateChecker.parseGitHubReleaseJSON(jsonZipOnly)
        #expect(zipRelease.title == "v0.4.1")
        #expect(zipRelease.dmgDownloadURL?.absoluteString == "https://github.com/servertdot/memeet/releases/download/v0.4.1/MeMeet-0.4.1.zip")

        // Invalid tag_name throws invalidVersion
        let badTag = Data("""
        {
          "tag_name": "nightly-build",
          "html_url": "https://github.com/servertdot/memeet/releases/tag/nightly-build"
        }
        """.utf8)
        do {
            _ = try UpdateChecker.parseGitHubReleaseJSON(badTag)
            Issue.record("Expected invalidVersion error")
        } catch let err as UpdateCheckerError {
            #expect(err == .invalidVersion("nightly-build"))
        }
    }

    @Test func testUpdateCheckerCompareVersions() throws {
        let release040 = AppReleaseInfo(
            tagName: "v0.4.0",
            version: try #require(SemanticVersion("0.4.0")),
            title: "MeMeet 0.4.0",
            notes: "New features",
            htmlURL: try #require(URL(string: "https://github.com/servertdot/memeet/releases/tag/v0.4.0"))
        )
        let release0100 = AppReleaseInfo(
            tagName: "v0.10.0",
            version: try #require(SemanticVersion("0.10.0")),
            title: "MeMeet 0.10.0",
            notes: "Major update",
            htmlURL: try #require(URL(string: "https://github.com/servertdot/memeet/releases/tag/v0.10.0"))
        )

        #expect(UpdateChecker.compare(currentVersion: "0.3.0", release: release040) == .updateAvailable(release040))
        #expect(UpdateChecker.compare(currentVersion: "v0.4.0", release: release0100) == .updateAvailable(release0100))
        #expect(UpdateChecker.compare(currentVersion: "0.4.0", release: release040) == .upToDate(current: "0.4.0", latest: "0.4.0"))
        #expect(UpdateChecker.compare(currentVersion: "0.10.0", release: release040) == .upToDate(current: "0.10.0", latest: "0.4.0"))
        #expect(UpdateChecker.compare(currentVersion: "1.0.0", release: release0100) == .upToDate(current: "1.0.0", latest: "0.10.0"))
    }

    @Test func testLaunchAtLoginSafelyReportsUnsupportedOutsideAppBundle() {
        // When running under `swift test`, Bundle.main is not a `.app` bundle.
        if !LaunchAtLoginManager.isSupportedInCurrentEnvironment {
            #expect(LaunchAtLoginManager.isEnabled == false)
            #expect(!LaunchAtLoginManager.statusText.isEmpty)
            do {
                try LaunchAtLoginManager.setEnabled(true)
                Issue.record("Expected LaunchAtLoginError.unsupportedEnvironment")
            } catch let err as LaunchAtLoginError {
                #expect(err == .unsupportedEnvironment)
            } catch {
                Issue.record("Unexpected error: \(error)")
            }
        }
    }
}
