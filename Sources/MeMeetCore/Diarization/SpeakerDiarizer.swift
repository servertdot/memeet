import Foundation

public struct SpeakerAssignment: Equatable, Sendable {
    public let clusterId: String
    public let label: String
    public let profileId: Int64?
    public let confidence: Float

    public init(clusterId: String, label: String, profileId: Int64? = nil, confidence: Float = 1.0) {
        self.clusterId = clusterId
        self.label = label
        self.profileId = profileId
        self.confidence = confidence
    }
}

public struct RefinedSegmentAssignment: Equatable, Sendable {
    public let segmentId: Int64
    public let clusterId: String
    public let label: String
    public let profileId: Int64?
}

/// Handles online multi-speaker clustering during a live meeting and post-meeting agglomerative refinement,
/// automatically recognizing colleagues saved in `speaker_profiles`.
public final class SpeakerDiarizer: @unchecked Sendable {
    private struct OnlineCluster {
        let id: String
        var label: String
        var profileId: Int64?
        var centroid: [Float]
        var count: Int
    }

    public let profileMatchThreshold: Float
    public let onlineClusterThreshold: Float
    public let postMergeThreshold: Float
    public let minDurationForNewClusterSec: Double

    private let lock = NSLock()
    private var clusters: [OnlineCluster] = []
    private var nextSpeakerNumber = 1
    private var lastAssignment: SpeakerAssignment?

    public init(
        profileMatchThreshold: Float = 0.52,
        onlineClusterThreshold: Float = 0.45,
        postMergeThreshold: Float = 0.48,
        minDurationForNewClusterSec: Double = 1.20
    ) {
        self.profileMatchThreshold = profileMatchThreshold
        self.onlineClusterThreshold = onlineClusterThreshold
        self.postMergeThreshold = postMergeThreshold
        self.minDurationForNewClusterSec = minDurationForNewClusterSec
    }

    public func reset() {
        lock.lock()
        clusters.removeAll()
        nextSpeakerNumber = 1
        lastAssignment = nil
        lock.unlock()
    }

    /// Assigns a speaker cluster (or saved colleague Voice Profile) to a remote speech segment in real time.
    public func assignOnline(
        embedding: [Float]?,
        durationSec: Double,
        savedProfiles: [SpeakerProfile]
    ) -> SpeakerAssignment {
        lock.lock()
        defer { lock.unlock() }

        // Short interjections ("yeah", "uh-huh") inherit the last active remote speaker instead of spawning noise clusters.
        guard let emb = embedding, !emb.isEmpty else {
            return lastAssignment ?? defaultFirstSpeaker()
        }

        // 1. Check saved colleague Voice Profiles first
        if let bestProfile = bestMatchingProfile(for: emb, in: savedProfiles),
           bestProfile.similarity >= profileMatchThreshold {
            let cid = "profile_\(bestProfile.profile.id)"
            if let idx = clusters.firstIndex(where: { $0.id == cid }) {
                clusters[idx].centroid = blendCentroid(clusters[idx].centroid, count: clusters[idx].count, added: emb)
                clusters[idx].count += 1
            } else {
                clusters.append(OnlineCluster(
                    id: cid,
                    label: bestProfile.profile.name,
                    profileId: bestProfile.profile.id,
                    centroid: emb,
                    count: 1
                ))
            }
            let assigned = SpeakerAssignment(
                clusterId: cid,
                label: bestProfile.profile.name,
                profileId: bestProfile.profile.id,
                confidence: bestProfile.similarity
            )
            lastAssignment = assigned
            return assigned
        }

        // 2. Match against current meeting's online clusters
        var bestIdx: Int?
        var bestSim: Float = -1
        for (i, cluster) in clusters.enumerated() {
            let sim = SpeakerEmbedder.cosineSimilarity(emb, cluster.centroid)
            if sim > bestSim {
                bestSim = sim
                bestIdx = i
            }
        }

        if let idx = bestIdx, bestSim >= onlineClusterThreshold {
            clusters[idx].centroid = blendCentroid(clusters[idx].centroid, count: clusters[idx].count, added: emb)
            clusters[idx].count += 1
            let c = clusters[idx]
            let assigned = SpeakerAssignment(clusterId: c.id, label: c.label, profileId: c.profileId, confidence: bestSim)
            lastAssignment = assigned
            return assigned
        }

        // 3. Don't create a new cluster from very short clips if we already have a speaker
        if durationSec < minDurationForNewClusterSec, let fallback = lastAssignment {
            return fallback
        }

        // 4. Spawn a new remote speaker cluster
        let num = nextSpeakerNumber
        nextSpeakerNumber += 1
        let cid = "spk_\(num)"
        let label = L10n.tr("Speaker \(num)", ru: "Собеседник \(num)")
        clusters.append(OnlineCluster(id: cid, label: label, profileId: nil, centroid: emb, count: 1))
        let assigned = SpeakerAssignment(clusterId: cid, label: label, profileId: nil, confidence: 1.0)
        lastAssignment = assigned
        return assigned
    }

    /// Runs post-meeting average-linkage agglomerative clustering over all remote segments with embeddings
    /// to clean up early online cluster splits and match finalized centroids against saved Voice Profiles.
    public func refinePostMeeting(
        segments: [MeetingSegment],
        savedProfiles: [SpeakerProfile]
    ) -> [RefinedSegmentAssignment] {
        let remoteSegments = segments.filter { $0.channel == .remote }
        let embedded = remoteSegments.filter { ($0.embedding?.isEmpty == false) }
        guard !embedded.isEmpty else { return [] }

        // Short clips (< minDurationForNewClusterSec) have noisy embeddings and should not seed new speaker clusters
        // when longer utterances exist.
        let longSeeds = embedded.filter { segmentDuration($0) >= minDurationForNewClusterSec }
        let seeds = longSeeds.isEmpty ? embedded : longSeeds
        let shortEmbedded = longSeeds.isEmpty ? [] : embedded.filter { segmentDuration($0) < minDurationForNewClusterSec }

        var groups = agglomerativeCluster(seeds: seeds)

        // Absorb noisy singletons into established clusters so brief/noisy clips don't spawn ghost speakers.
        let isEstablished: ([MeetingSegment]) -> Bool = { [self] group in
            group.count >= 2 || group.reduce(0.0) { $0 + segmentDuration($1) } >= 3.0
        }
        var established = groups.filter(isEstablished)
        let tinyGroups = groups.filter { !isEstablished($0) }
        var fallbackSegments: [MeetingSegment] = []

        if !established.isEmpty && !tinyGroups.isEmpty {
            var estCentroids = established.map { groupCentroid($0) }
            for tiny in tinyGroups {
                let c = groupCentroid(tiny)
                var bestIdx = -1
                var bestSim: Float = -1
                for (i, ec) in estCentroids.enumerated() {
                    let sim = SpeakerEmbedder.cosineSimilarity(c, ec)
                    if sim > bestSim {
                        bestSim = sim
                        bestIdx = i
                    }
                }
                if bestIdx >= 0 && bestSim >= 0.34 {
                    established[bestIdx].append(contentsOf: tiny)
                } else if tiny.count == 1 && segmentDuration(tiny[0]) < 1.6 {
                    fallbackSegments.append(contentsOf: tiny)
                } else {
                    established.append(tiny)
                    estCentroids.append(c)
                }
            }
            groups = established
        }

        // Assign short embedded clips (< minDurationForNewClusterSec) to the closest finalized cluster,
        // or fall back to nearest-in-time neighbor if their short embedding is too noisy.
        if !shortEmbedded.isEmpty && !groups.isEmpty {
            let groupCentroids = groups.map { groupCentroid($0) }
            for seg in shortEmbedded {
                guard let emb = seg.embedding else { continue }
                var bestIdx = -1
                var bestSim: Float = -1
                for (i, c) in groupCentroids.enumerated() {
                    let sim = SpeakerEmbedder.cosineSimilarity(emb, c)
                    if sim > bestSim {
                        bestSim = sim
                        bestIdx = i
                    }
                }
                if bestIdx >= 0 && bestSim >= 0.30 {
                    groups[bestIdx].append(seg)
                } else {
                    fallbackSegments.append(seg)
                }
            }
        }

        // Order finalized clusters by their earliest appearance in the meeting
        groups.sort { ($0.map(\.startSec).min() ?? 0) < ($1.map(\.startSec).min() ?? 0) }

        var assignmentsBySegId: [Int64: RefinedSegmentAssignment] = [:]
        var anonymousIndex = 1

        for group in groups {
            let centroid = groupCentroid(group)

            let clusterId: String
            let label: String
            let profileId: Int64?

            // Match against ALL saved profiles (do not exclude already-matched profiles so split sub-clusters
            // of the same colleague merge back into one profile_<id>).
            if let match = bestMatchingProfile(for: centroid, in: savedProfiles),
               match.similarity >= profileMatchThreshold {
                clusterId = "profile_\(match.profile.id)"
                label = match.profile.name
                profileId = match.profile.id
            } else {
                let idx = anonymousIndex
                anonymousIndex += 1
                clusterId = "spk_\(idx)"
                label = groups.count == 1
                    ? L10n.tr("Speaker", ru: "Собеседник")
                    : L10n.tr("Speaker \(idx)", ru: "Собеседник \(idx)")
                profileId = nil
            }

            for seg in group {
                assignmentsBySegId[seg.id] = RefinedSegmentAssignment(
                    segmentId: seg.id,
                    clusterId: clusterId,
                    label: label,
                    profileId: profileId
                )
            }
        }

        // Propagate speaker assignments to un-embedded and noisy-fallback remote segments by nearest assigned neighbor
        let assignedSegments = remoteSegments.filter { assignmentsBySegId[$0.id] != nil }
        for seg in remoteSegments where assignmentsBySegId[seg.id] == nil {
            if let nearest = assignedSegments.min(by: { abs($0.startSec - seg.startSec) < abs($1.startSec - seg.startSec) }),
               let inherited = assignmentsBySegId[nearest.id] {
                assignmentsBySegId[seg.id] = RefinedSegmentAssignment(
                    segmentId: seg.id,
                    clusterId: inherited.clusterId,
                    label: inherited.label,
                    profileId: inherited.profileId
                )
            }
        }

        return remoteSegments.compactMap { assignmentsBySegId[$0.id] }
    }

    /// Reconciles ONLY remaining unnamed remote clusters (`Speaker *` / `Собеседник *` without a saved profile)
    /// against saved voice profiles and already-named speakers in the same meeting, without modifying any
    /// manually named or profile-linked segments.
    public func reconcileUnnamedSegments(
        segments: [MeetingSegment],
        savedProfiles: [SpeakerProfile]
    ) -> [RefinedSegmentAssignment] {
        let remoteSegments = segments.filter { $0.channel == .remote }
        guard !remoteSegments.isEmpty else { return [] }

        func isUnnamed(_ seg: MeetingSegment) -> Bool {
            seg.speakerProfileId == nil &&
            (seg.speakerLabel.hasPrefix("Speaker") || seg.speakerLabel.hasPrefix("Собеседник"))
        }

        let namedSegments = remoteSegments.filter { !isUnnamed($0) }
        let unnamedSegments = remoteSegments.filter { isUnnamed($0) }
        guard !unnamedSegments.isEmpty else { return [] }

        // Build reference speaker targets from already-named clusters in this meeting
        struct NamedTarget {
            let clusterId: String
            let label: String
            let profileId: Int64?
            let centroid: [Float]
        }

        var namedByCluster: [String: [MeetingSegment]] = [:]
        for seg in namedSegments {
            namedByCluster[seg.speakerClusterId, default: []].append(seg)
        }

        let profileById = Dictionary(uniqueKeysWithValues: savedProfiles.map { ($0.id, $0) })
        var namedTargets: [NamedTarget] = []
        for (cid, list) in namedByCluster {
            guard let first = list.first else { continue }
            let segCentroid = groupCentroid(list)
            let centroid: [Float]
            if !segCentroid.isEmpty {
                centroid = segCentroid
            } else if let pid = first.speakerProfileId, let prof = profileById[pid] {
                centroid = prof.centroid
            } else {
                continue
            }
            namedTargets.append(NamedTarget(
                clusterId: cid,
                label: first.speakerLabel,
                profileId: first.speakerProfileId,
                centroid: centroid
            ))
        }

        // Group unnamed segments by their current cluster ID in chronological order
        var unnamedOrder: [String] = []
        var unnamedByCluster: [String: [MeetingSegment]] = [:]
        for seg in unnamedSegments {
            if unnamedByCluster[seg.speakerClusterId] == nil {
                unnamedOrder.append(seg.speakerClusterId)
            }
            unnamedByCluster[seg.speakerClusterId, default: []].append(seg)
        }

        var updatesBySegId: [Int64: RefinedSegmentAssignment] = [:]
        var remainingClusters: [(oldId: String, segments: [MeetingSegment])] = []

        for cid in unnamedOrder {
            guard let list = unnamedByCluster[cid] else { continue }
            let embeddedInCluster = list.filter { $0.embedding?.isEmpty == false }
            let embeddedDuration = embeddedInCluster.reduce(0.0) { $0 + segmentDuration($1) }
            let maxEmbeddedDuration = embeddedInCluster.map { segmentDuration($0) }.max() ?? 0
            let clusterCentroid = groupCentroid(list)

            // 1. Direct match against any saved Voice Profile (>= profileMatchThreshold)
            if !clusterCentroid.isEmpty,
               let match = bestMatchingProfile(for: clusterCentroid, in: savedProfiles),
               match.similarity >= profileMatchThreshold {
                for seg in list {
                    updatesBySegId[seg.id] = RefinedSegmentAssignment(
                        segmentId: seg.id,
                        clusterId: "profile_\(match.profile.id)",
                        label: match.profile.name,
                        profileId: match.profile.id
                    )
                }
                continue
            }

            // 2. Fragment/noisy cluster absorption when named speakers exist in this meeting
            let isFragment =
                embeddedInCluster.isEmpty ||
                (embeddedInCluster.count == 1 && embeddedDuration < 3.0) ||
                (embeddedInCluster.count <= 2 && embeddedDuration < 2.5 && maxEmbeddedDuration < 1.6)

            if isFragment && !namedTargets.isEmpty {
                if !clusterCentroid.isEmpty {
                    let bestNamed = namedTargets.max {
                        SpeakerEmbedder.cosineSimilarity(clusterCentroid, $0.centroid) <
                        SpeakerEmbedder.cosineSimilarity(clusterCentroid, $1.centroid)
                    }
                    let bestSim = bestNamed.map { SpeakerEmbedder.cosineSimilarity(clusterCentroid, $0.centroid) } ?? -1
                    let threshold: Float = maxEmbeddedDuration < minDurationForNewClusterSec ? 0.30 : 0.34

                    if let target = bestNamed, bestSim >= threshold {
                        for seg in list {
                            updatesBySegId[seg.id] = RefinedSegmentAssignment(
                                segmentId: seg.id,
                                clusterId: target.clusterId,
                                label: target.label,
                                profileId: target.profileId
                            )
                        }
                        continue
                    }
                }

                // Ultra-short noisy/crosstalk fragment (< 1.6s): assign to nearest-in-time named segment
                if maxEmbeddedDuration < 1.6 {
                    for seg in list {
                        if let nearest = namedSegments.min(by: { abs($0.startSec - seg.startSec) < abs($1.startSec - seg.startSec) }) {
                            updatesBySegId[seg.id] = RefinedSegmentAssignment(
                                segmentId: seg.id,
                                clusterId: nearest.speakerClusterId,
                                label: nearest.speakerLabel,
                                profileId: nearest.speakerProfileId
                            )
                        }
                    }
                    continue
                }
            }

            remainingClusters.append((oldId: cid, segments: list))
        }

        // 3. Cleanly renumber remaining unnamed clusters (spk_1, spk_2, ...) if any changed
        let usedNamedClusterIds = Set(namedSegments.map(\.speakerClusterId))
        var nextIndex = 1
        for (_, list) in remainingClusters {
            while usedNamedClusterIds.contains("spk_\(nextIndex)") {
                nextIndex += 1
            }
            let newCid = "spk_\(nextIndex)"
            let newLabel = L10n.tr("Speaker \(nextIndex)", ru: "Собеседник \(nextIndex)")
            nextIndex += 1
            for seg in list {
                if seg.speakerClusterId != newCid || seg.speakerLabel != newLabel {
                    updatesBySegId[seg.id] = RefinedSegmentAssignment(
                        segmentId: seg.id,
                        clusterId: newCid,
                        label: newLabel,
                        profileId: nil
                    )
                }
            }
        }

        return remoteSegments.compactMap { updatesBySegId[$0.id] }
    }

    // MARK: - Helpers

    private func segmentDuration(_ segment: MeetingSegment) -> Double {
        max(0, segment.endSec - segment.startSec)
    }

    private func groupCentroid(_ group: [MeetingSegment]) -> [Float] {
        let vecs = group.compactMap(\.embedding).filter { !$0.isEmpty }
        guard let first = vecs.first else { return [] }
        var sum = [Float](repeating: 0, count: first.count)
        for v in vecs where v.count == first.count {
            for i in 0..<first.count { sum[i] += v[i] }
        }
        return SpeakerEmbedder.l2Normalize(sum)
    }

    /// O(N^2) agglomerative clustering with cached pairwise cosine similarities and running vector sums.
    private func agglomerativeCluster(seeds: [MeetingSegment]) -> [[MeetingSegment]] {
        let n = seeds.count
        guard n > 1 else { return n == 1 ? [[seeds[0]]] : [] }

        var groups: [[MeetingSegment]] = seeds.map { [$0] }
        var sums: [[Float]] = seeds.map { $0.embedding ?? [] }
        var centroids: [[Float]] = sums.map { SpeakerEmbedder.l2Normalize($0) }

        var sim = Array(repeating: Array(repeating: Float(-1), count: n), count: n)
        for i in 0..<n {
            for j in (i + 1)..<n {
                let s = SpeakerEmbedder.cosineSimilarity(centroids[i], centroids[j])
                sim[i][j] = s
                sim[j][i] = s
            }
        }

        var alive = Array(0..<n)
        while alive.count > 1 {
            var bestA = -1
            var bestB = -1
            var bestSim: Float = -1
            let m = alive.count
            for ia in 0..<m {
                let a = alive[ia]
                for ib in (ia + 1)..<m {
                    let b = alive[ib]
                    let s = sim[a][b]
                    if s > bestSim {
                        bestSim = s
                        bestA = a
                        bestB = b
                    }
                }
            }

            guard bestSim >= postMergeThreshold, bestA >= 0, bestB >= 0 else { break }

            groups[bestA].append(contentsOf: groups[bestB])
            if sums[bestA].count == sums[bestB].count {
                for d in 0..<sums[bestA].count {
                    sums[bestA][d] += sums[bestB][d]
                }
            }
            centroids[bestA] = SpeakerEmbedder.l2Normalize(sums[bestA])
            if let removePos = alive.firstIndex(of: bestB) {
                alive.remove(at: removePos)
            }

            let updated = centroids[bestA]
            for k in alive where k != bestA {
                let s = SpeakerEmbedder.cosineSimilarity(updated, centroids[k])
                sim[bestA][k] = s
                sim[k][bestA] = s
            }
        }

        return alive.map { groups[$0] }
    }

    private func defaultFirstSpeaker() -> SpeakerAssignment {
        if let first = clusters.first {
            return SpeakerAssignment(clusterId: first.id, label: first.label, profileId: first.profileId)
        }
        return SpeakerAssignment(clusterId: "spk_1", label: L10n.tr("Speaker 1", ru: "Собеседник 1"), profileId: nil)
    }

    private func bestMatchingProfile(for embedding: [Float], in profiles: [SpeakerProfile]) -> (profile: SpeakerProfile, similarity: Float)? {
        var best: (SpeakerProfile, Float)?
        for p in profiles where p.centroid.count == embedding.count {
            let sim = SpeakerEmbedder.cosineSimilarity(embedding, p.centroid)
            if best == nil || sim > best!.1 {
                best = (p, sim)
            }
        }
        return best
    }

    private func blendCentroid(_ existing: [Float], count: Int, added: [Float]) -> [Float] {
        guard existing.count == added.count else { return added }
        let weight = Float(max(1, count))
        var sum = [Float](repeating: 0, count: existing.count)
        for i in 0..<existing.count {
            sum[i] = existing[i] * weight + added[i]
        }
        return SpeakerEmbedder.l2Normalize(sum)
    }
}
