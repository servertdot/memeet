import Foundation
import MeMeetCore

extension AppState {
    // MARK: - Learning & Opt-in Clips Archive

    func saveManualTranscriptEdit(record: DictationRecord, editedText: String) {
        let cleaned = editedText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleaned.isEmpty else { return }
        handleCapturedEdit(
            dictationId: record.id,
            original: record.displayText,
            edited: cleaned,
            appBundleId: record.appBundleId,
            source: .transcriptEdit
        )
    }

    func handleCapturedEdit(
        dictationId: Int64?,
        original: String,
        edited: String,
        appBundleId: String?,
        source: TermSource
    ) {
        guard let database else { return }
        if let id = dictationId {
            try? database.updateDictationEdit(id: id, editedText: edited)
        }
        if let learned = try? DiffLearningEngine.learnAndPersist(
            database: database,
            original: original,
            edited: edited,
            appBundleId: appBundleId,
            source: source
        ), !learned.isEmpty {
            let summary = formatLearningSummary(learned)
            lastLearningBanner = summary
            showHUDLearned(learned)
        }

        // Opt-in Learning Clips Archive: save the recent dictation audio clip paired with its corrected text
        if learningBackupStore.saveLearningClipsEnabled,
           let id = dictationId,
           let clip = lastDictationAudioClip,
           clip.dictationId == id,
           !clip.samples.isEmpty,
           edited.trimmingCharacters(in: .whitespacesAndNewlines) != original.trimmingCharacters(in: .whitespacesAndNewlines) {
            let samplesToSave = clip.samples
            let rawText = clip.rawText
            let language = clip.language
            let bundleId = appBundleId ?? clip.appBundleId
            lastDictationAudioClip = nil
            DispatchQueue.global(qos: .utility).async { [weak self] in
                _ = LearningClipsArchive.saveClip(
                    samples: samplesToSave,
                    rawText: rawText,
                    correctedText: edited,
                    language: language,
                    appBundleId: bundleId
                )
                Task { @MainActor [weak self] in
                    self?.learningBackupStore.refresh()
                }
            }
        }

        reloadData()
    }

    func formatLearningSummary(_ result: LearningResult) -> String {
        if !result.learnedPairs.isEmpty {
            return result.learnedPairs.prefix(3).map { "\($0.wrong) → \($0.right)" }.joined(separator: ", ")
        }
        return result.learnedTerms.prefix(3).joined(separator: ", ")
    }

    // MARK: - Dictionary & Corrections CRUD

    func addDictionaryTerm(_ phrase: String, appBundleId: String? = nil) {
        let trimmed = phrase.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, let database else { return }
        _ = try? database.upsertTerm(phrase: trimmed, appBundleId: appBundleId, source: .manual)
        reloadData()
    }

    func deleteDictionaryTerm(_ term: DictionaryTerm) {
        try? database?.deleteTerm(id: term.id)
        reloadData()
    }

    func addCorrectionPair(wrong: String, right: String) {
        let w = wrong.trimmingCharacters(in: .whitespacesAndNewlines)
        let r = right.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !w.isEmpty, !r.isEmpty, let database else { return }
        _ = try? database.upsertCorrection(wrongText: w, rightText: r, autoApply: true)
        _ = try? database.upsertTerm(phrase: r, source: .manual)
        reloadData()
    }

    func toggleCorrectionAutoApply(_ pair: CorrectionPair) {
        try? database?.setCorrectionAutoApply(id: pair.id, enabled: !pair.autoApply)
        reloadData()
    }

    func deleteCorrectionPair(_ pair: CorrectionPair) {
        try? database?.deleteCorrection(id: pair.id)
        reloadData()
    }

    struct UnifiedDictionaryEntry: Identifiable, Equatable {
        let id: String
        let phrase: String
        let term: DictionaryTerm?
        let corrections: [CorrectionPair]
        let usageCount: Int
        let updatedAt: Date

        var hasCorrections: Bool { !corrections.isEmpty }
        var isAutoApplyEnabled: Bool { !corrections.isEmpty && corrections.allSatisfy(\.autoApply) }
    }

    var unifiedDictionaryEntries: [UnifiedDictionaryEntry] {
        var termsByKey: [String: DictionaryTerm] = [:]
        var correctionsByKey: [String: [CorrectionPair]] = [:]
        var allKeys: Set<String> = []

        for t in dictionaryTerms {
            let key = t.phrase.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            guard !key.isEmpty else { continue }
            allKeys.insert(key)
            if let existing = termsByKey[key] {
                if t.usageCount > existing.usageCount { termsByKey[key] = t }
            } else {
                termsByKey[key] = t
            }
        }

        for p in correctionPairs {
            let key = p.rightText.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            guard !key.isEmpty else { continue }
            allKeys.insert(key)
            correctionsByKey[key, default: []].append(p)
        }

        return allKeys.map { key in
            let term = termsByKey[key]
            let pairs = (correctionsByKey[key] ?? []).sorted { $0.confirmCount > $1.confirmCount }
            let canonical = term?.phrase ?? pairs.first?.rightText ?? key
            let usage = max(term?.usageCount ?? 0, pairs.map(\.confirmCount).max() ?? 0)
            let updated = max(term?.updatedAt ?? .distantPast, pairs.map(\.updatedAt).max() ?? .distantPast)
            return UnifiedDictionaryEntry(
                id: key,
                phrase: canonical,
                term: term,
                corrections: pairs,
                usageCount: max(1, usage),
                updatedAt: updated
            )
        }
        .sorted {
            if $0.hasCorrections != $1.hasCorrections { return $0.hasCorrections && !$1.hasCorrections }
            if $0.usageCount != $1.usageCount { return $0.usageCount > $1.usageCount }
            if $0.updatedAt != $1.updatedAt { return $0.updatedAt > $1.updatedAt }
            return $0.phrase.localizedCaseInsensitiveCompare($1.phrase) == .orderedAscending
        }
    }

    func deleteUnifiedDictionaryEntry(_ entry: UnifiedDictionaryEntry) {
        if let term = entry.term {
            try? database?.deleteTerm(id: term.id)
        }
        for pair in entry.corrections {
            try? database?.deleteCorrection(id: pair.id)
        }
        reloadData()
    }

    func setUnifiedDictionaryAutoApply(_ entry: UnifiedDictionaryEntry, enabled: Bool) {
        for pair in entry.corrections {
            try? database?.setCorrectionAutoApply(id: pair.id, enabled: enabled)
        }
        reloadData()
    }

    func undoLearnedHUDToast(pairs: [LearnedPairDisplay], terms: [String]) {
        let wrongNorms = Set(pairs.map { $0.wrong.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() })
        let rightNorms = Set(pairs.map { $0.right.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() })
        let termNorms = Set(terms.map { $0.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() })

        for p in correctionPairs {
            let w = p.wrongText.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            let r = p.rightText.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            if wrongNorms.contains(w) && rightNorms.contains(r) {
                try? database?.deleteCorrection(id: p.id)
            }
        }
        for t in dictionaryTerms {
            let norm = t.phrase.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            if (termNorms.contains(norm) || rightNorms.contains(norm)) && t.source != .manual {
                try? database?.deleteTerm(id: t.id)
            }
        }

        lastLearningBanner = nil
        dismissHUDToast()
        reloadData()
    }

    func deleteDictation(_ record: DictationRecord) {
        try? database?.deleteDictation(id: record.id)
        if selectedDictationId == record.id {
            selectedDictationId = nil
        }
        if lastDictationAudioClip?.dictationId == record.id {
            lastDictationAudioClip = nil
        }
        reloadData()
    }
}
