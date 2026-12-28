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

        // Start with one singleton cluster per embedded remote segment
        var groups: [[MeetingSegment]] = embedded.map { [$0] }

        func groupCentroid(_ group: [MeetingSegment]) -> [Float] {
            let vecs = group.compactMap(\.embedding)
            guard let first = vecs.first else { return [] }
            var sum = [Float](repeating: 0, count: first.count)
            for v in vecs where v.count == first.count {
                for i in 0..<first.count { sum[i] += v[i] }
            }
            return SpeakerEmbedder.l2Normalize(sum)
        }

        // Agglomerative average-linkage merge loop
        while groups.count > 1 {
            let centroids = groups.map { groupCentroid($0) }
            var bestI = -1
            var bestJ = -1
            var bestSim: Float = -1

            for i in 0..<centroids.count {
                for j in (i + 1)..<centroids.count {
                    let sim = SpeakerEmbedder.cosineSimilarity(centroids[i], centroids[j])
                    if sim > bestSim {
                        bestSim = sim
                        bestI = i
                        bestJ = j
                    }
                }
            }

            guard bestSim >= postMergeThreshold, bestI >= 0, bestJ >= 0 else { break }
            groups[bestI].append(contentsOf: groups[bestJ])
            groups.remove(at: bestJ)
        }

        // Order finalized clusters by their earliest appearance in the meeting
        groups.sort { ($0.map(\.startSec).min() ?? 0) < ($1.map(\.startSec).min() ?? 0) }

        var assignmentsBySegId: [Int64: RefinedSegmentAssignment] = [:]
        var usedProfileIds = Set<Int64>()
        var anonymousIndex = 1

        for group in groups {
            let centroid = groupCentroid(group)
            let availableProfiles = savedProfiles.filter { !usedProfileIds.contains($0.id) }

            let clusterId: String
            let label: String
            let profileId: Int64?

            if let match = bestMatchingProfile(for: centroid, in: availableProfiles),
               match.similarity >= profileMatchThreshold {
                usedProfileIds.insert(match.profile.id)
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

        // Propagate speaker assignments to short un-embedded remote segments by nearest embedded neighbor
        for seg in remoteSegments where assignmentsBySegId[seg.id] == nil {
            if let nearest = embedded.min(by: { abs($0.startSec - seg.startSec) < abs($1.startSec - seg.startSec) }),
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

    // MARK: - Helpers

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
