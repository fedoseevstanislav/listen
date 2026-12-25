import Foundation

/// Bounded audio window planned for a single incremental live diarization pass.
public struct LiveDiarizationWindow: Equatable, Sendable {
    public let windowStartSec: Double
    public let commitFromSec: Double
    public let windowEndSec: Double

    public init(windowStartSec: Double, commitFromSec: Double, windowEndSec: Double) {
        self.windowStartSec = windowStartSec
        self.commitFromSec = commitFromSec
        self.windowEndSec = windowEndSec
    }
}

/// Output of an incremental live diarization pass for one track.
public struct LiveDiarizationUpdate: Sendable {
    public let result: DiarizationResult?
    public let hasPendingAudio: Bool

    public init(result: DiarizationResult?, hasPendingAudio: Bool) {
        self.result = result
        self.hasPendingAudio = hasPendingAudio
    }
}

/// Pure, O(N) incremental speaker-diarization session for a single recording track.
///
/// Each pass diarizes only newly arrived audio (with a short overlap prefix for boundary
/// context) and stitches local chunk clusters into stable global speaker clusters using
/// L2-normalized speaker embeddings (CAM++). Long single-speaker monologues collapse onto
/// the same global cluster instead of spawning duplicate speakers.
public struct LiveDiarizationSession: Sendable {
    public struct Config: Sendable {
        public var overlapSec: Double
        public var minInitialChunkSec: Double
        public var minIncrementalChunkSec: Double
        public var maxWindowSec: Double
        public var tailPaddingSec: Double
        public var stitchThreshold: Float
        public var mergeThreshold: Float
        public var overlapStitchThreshold: Float
        public var centroidUpdateThreshold: Float
        public var minCentroidUpdateDurationSec: Double
        public var minOverlapContinuitySec: Double
        public var maxCentroidWeightSec: Double
        public var segmentMergeGapSec: Double

        public init(
            overlapSec: Double = 10.0,
            minInitialChunkSec: Double = 6.0,
            minIncrementalChunkSec: Double = 45.0,
            maxWindowSec: Double = 90.0,
            tailPaddingSec: Double = 2.0,
            stitchThreshold: Float = 0.48,
            mergeThreshold: Float = 0.72,
            overlapStitchThreshold: Float = 0.38,
            centroidUpdateThreshold: Float = 0.52,
            minCentroidUpdateDurationSec: Double = 4.0,
            minOverlapContinuitySec: Double = 2.0,
            maxCentroidWeightSec: Double = 60.0,
            segmentMergeGapSec: Double = 0.35
        ) {
            self.overlapSec = overlapSec
            self.minInitialChunkSec = minInitialChunkSec
            self.minIncrementalChunkSec = minIncrementalChunkSec
            self.maxWindowSec = maxWindowSec
            self.tailPaddingSec = tailPaddingSec
            self.stitchThreshold = stitchThreshold
            self.mergeThreshold = mergeThreshold
            self.overlapStitchThreshold = overlapStitchThreshold
            self.centroidUpdateThreshold = centroidUpdateThreshold
            self.minCentroidUpdateDurationSec = minCentroidUpdateDurationSec
            self.minOverlapContinuitySec = minOverlapContinuitySec
            self.maxCentroidWeightSec = maxCentroidWeightSec
            self.segmentMergeGapSec = segmentMergeGapSec
        }
    }

    private struct GlobalCluster: Sendable {
        let label: String
        var centroid: [Float]?
        var centroidWeightSec: Double
        var voiceprintCentroid: [Float]?
        var voiceprintWeightSec: Double
        var totalDurationSec: Double
    }

    public let config: Config
    public private(set) var baseStartSec: Double
    public private(set) var processedSec: Double
    public private(set) var hasProcessedChunk = false
    private var segments: [DiarizedSegment] = []
    private var clusters: [GlobalCluster] = []
    private var nextClusterNumber = 1

    public init(startingAt: Double = 0, config: Config = .init()) {
        let start = max(0, startingAt)
        self.config = config
        baseStartSec = start
        processedSec = start
    }

    /// Plans contiguous, non-overlapping commit windows (each prefixed with `overlapSec` lookback)
    /// covering `[0, durationSec]` for bounded-RAM chunked final diarization of long archives.
    public static func planChunkedArchiveWindows(
        durationSec: Double,
        windowSec: Double = 180.0,
        overlapSec: Double = 10.0
    ) -> [LiveDiarizationWindow] {
        guard durationSec > 0, windowSec > overlapSec, overlapSec >= 0 else { return [] }
        var windows: [LiveDiarizationWindow] = []
        var commitFrom = 0.0
        while commitFrom < durationSec {
            let windowStart = max(0.0, commitFrom - overlapSec)
            let windowEnd = min(durationSec, windowStart + windowSec)
            guard windowEnd > commitFrom else { break }
            windows.append(LiveDiarizationWindow(
                windowStartSec: windowStart,
                commitFromSec: commitFrom,
                windowEndSec: windowEnd
            ))
            commitFrom = windowEnd
        }
        return windows
    }

    /// Returns the next bounded audio window to diarize, or `nil` if no new chunk is due yet.
    /// `hasPendingAudio` is true when unresolved turns exist beyond `processedSec` even if
    /// we are waiting for enough new audio to batch a chunk.
    public func planNextWindow(
        availableDurationSec: Double,
        turnRanges: [(startSec: Double, endSec: Double)]
    ) -> (window: LiveDiarizationWindow?, hasPendingAudio: Bool) {
        var earliestStart: Double?
        var latestEnd = -Double.infinity
        for range in turnRanges where range.endSec > processedSec + 0.05 && range.startSec < availableDurationSec {
            earliestStart = min(earliestStart ?? range.startSec, range.startSec)
            latestEnd = max(latestEnd, range.endSec)
        }
        guard let earliestStart else { return (nil, false) }

        // Jump over long silent gaps so we never run Core ML on minutes of silence.
        let commitFromSec: Double
        let windowStartSec: Double
        if earliestStart > processedSec + config.overlapSec + 5.0 {
            commitFromSec = earliestStart
            windowStartSec = max(processedSec, earliestStart - config.overlapSec)
        } else {
            commitFromSec = processedSec
            windowStartSec = max(baseStartSec, processedSec - config.overlapSec)
        }

        let minChunk = hasProcessedChunk ? config.minIncrementalChunkSec : config.minInitialChunkSec
        guard availableDurationSec - commitFromSec >= minChunk else {
            return (nil, true)
        }

        let desiredEnd = min(availableDurationSec, max(commitFromSec + minChunk, latestEnd + config.tailPaddingSec))
        let cappedEnd = min(desiredEnd, windowStartSec + config.maxWindowSec)
        guard cappedEnd > commitFromSec + 0.5 else { return (nil, true) }
        return (LiveDiarizationWindow(windowStartSec: windowStartSec, commitFromSec: commitFromSec,
                                      windowEndSec: cappedEnd), true)
    }

    /// Stitches one window's local diarization output into the cumulative global session.
    @discardableResult
    public mutating func ingest(window: LiveDiarizationWindow, chunkResult: DiarizationResult) -> DiarizationResult {
        let shifted = chunkResult.segments.compactMap { seg -> DiarizedSegment? in
            let start = max(window.windowStartSec, seg.startSec + window.windowStartSec)
            let end = min(window.windowEndSec, seg.endSec + window.windowStartSec)
            guard end > start else { return nil }
            return DiarizedSegment(startSec: start, endSec: end, clusterLabel: seg.clusterLabel)
        }.sorted { $0.startSec < $1.startSec }

        // Group local clusters and compute their speech durations in the newly committed region.
        let segmentsByLocal = Dictionary(grouping: shifted, by: \.clusterLabel)
        var committedDurationByLocal: [String: Double] = [:]
        for (local, segs) in segmentsByLocal {
            committedDurationByLocal[local] = segs.reduce(0) { sum, seg in
                let start = max(seg.startSec, window.commitFromSec)
                return sum + max(0, seg.endSec - start)
            }
        }

        // Combine stitch embeddings (e.g. WeSpeaker 256-d) and voiceprint embeddings (CAM++ 192-d)
        // without ever mixing dimensions across clusters.
        let stitchMap = chunkResult.stitchEmbeddings
        var allEmbeddedKeys = Set(chunkResult.clusterEmbeddings.keys)
        if let stitchMap { allEmbeddedKeys.formUnion(stitchMap.keys) }
        let embeddedLocals = allEmbeddedKeys.sorted { lhs, rhs in
            let lDur = stitchMap?[lhs]?.durationSec ?? chunkResult.clusterEmbeddings[lhs]?.durationSec ?? 0
            let rDur = stitchMap?[rhs]?.durationSec ?? chunkResult.clusterEmbeddings[rhs]?.durationSec ?? 0
            if lDur != rDur { return lDur > rDur }
            let lStart = segmentsByLocal[lhs]?.first?.startSec ?? .greatestFiniteMagnitude
            let rStart = segmentsByLocal[rhs]?.first?.startSec ?? .greatestFiniteMagnitude
            if lStart != rStart { return lStart < rStart }
            return lhs < rhs
        }

        let stitchUnits = stitchMap?.compactMapValues { Self.normalize($0.vector) }
        let voiceprintUnits = chunkResult.clusterEmbeddings.compactMapValues { Self.normalize($0.vector) }

        func pairSimilarity(local: String, global: GlobalCluster) -> Float {
            if let sUnit = stitchUnits?[local],
               let gCent = global.centroid, gCent.count == sUnit.count {
                return Self.cosine(sUnit, gCent)
            }
            if let vpUnit = voiceprintUnits[local] {
                if let gVP = global.voiceprintCentroid, gVP.count == vpUnit.count {
                    return Self.cosine(vpUnit, gVP)
                }
                if stitchMap == nil, let gCent = global.centroid, gCent.count == vpUnit.count {
                    return Self.cosine(vpUnit, gCent)
                }
            }
            return -1
        }

        var localToGlobal: [String: Int] = [:]
        let priorGlobalCount = clusters.count

        if !embeddedLocals.isEmpty && priorGlobalCount > 0 {
            let similarity = embeddedLocals.map { local in
                clusters.map { pairSimilarity(local: local, global: $0) }
            }

            // 1. Optimal 1-to-1 matching between local chunk clusters and existing global clusters.
            let matched = Self.bestOneToOneAssignment(similarity: similarity, threshold: config.stitchThreshold)
            for (localIdx, globalIdx) in matched {
                localToGlobal[embeddedLocals[localIdx]] = globalIdx
            }

            // 2. Collapse VBx over-splits of a single long monologue onto an existing global cluster.
            for (localIdx, local) in embeddedLocals.enumerated() where localToGlobal[local] == nil {
                guard let best = similarity[localIdx].enumerated().max(by: { $0.element < $1.element }) else { continue }
                if best.element >= config.mergeThreshold {
                    localToGlobal[local] = best.offset
                } else if best.element >= config.overlapStitchThreshold,
                          let overlapGlobal = overlapGlobalIndex(for: segmentsByLocal[local] ?? [],
                                                                 commitFromSec: window.commitFromSec),
                          overlapGlobal == best.offset {
                    localToGlobal[local] = overlapGlobal
                }
            }
        }

        // 3. Create new global clusters for unmatched embedded locals (merging near-duplicate locals first).
        for local in embeddedLocals where localToGlobal[local] == nil {
            let stitchEmb = stitchMap?[local]
            let vpEmb = chunkResult.clusterEmbeddings[local]
            let stitchUnit = stitchUnits?[local]
            let vpUnit = voiceprintUnits[local]
            let primaryUnit = stitchMap != nil ? stitchUnit : vpUnit
            guard primaryUnit != nil || vpUnit != nil else { continue }

            // Check against newly created clusters from this same chunk to prevent intra-chunk over-split.
            var bestClusterIndex: Int?
            var bestClusterSim: Float = -Float.infinity
            for (idx, cluster) in clusters.enumerated() {
                let sim = pairSimilarity(local: local, global: cluster)
                if sim > bestClusterSim {
                    bestClusterSim = sim
                    bestClusterIndex = idx
                }
            }
            if let existingOffset = bestClusterIndex, bestClusterSim >= config.mergeThreshold {
                localToGlobal[local] = existingOffset
                if existingOffset >= priorGlobalCount {
                    clusters[existingOffset].totalDurationSec += max(0, committedDurationByLocal[local] ?? 0)
                    if clusters[existingOffset].voiceprintCentroid == nil, let vpUnit {
                        clusters[existingOffset].voiceprintCentroid = vpUnit
                        clusters[existingOffset].voiceprintWeightSec = min(
                            config.maxCentroidWeightSec, max(1.0, vpEmb?.durationSec ?? 1.0)
                        )
                    }
                }
                continue
            }
            let index = clusters.count
            let label = "S\(nextClusterNumber)"
            nextClusterNumber += 1
            let initialDuration = max(0, committedDurationByLocal[local] ?? 0)
            let stitchWeight = primaryUnit == nil ? 0
                : min(config.maxCentroidWeightSec, max(1.0, (stitchEmb ?? vpEmb)?.durationSec ?? 1.0))
            let vpWeight = vpUnit == nil ? 0
                : min(config.maxCentroidWeightSec, max(1.0, vpEmb?.durationSec ?? 1.0))
            clusters.append(GlobalCluster(label: label, centroid: primaryUnit,
                                          centroidWeightSec: stitchWeight,
                                          voiceprintCentroid: vpUnit,
                                          voiceprintWeightSec: vpWeight,
                                          totalDurationSec: initialDuration))
            localToGlobal[local] = index
        }

        // 4. Update centroids (high-confidence clean clips only) and committed speech durations.
        for local in embeddedLocals {
            guard let globalIdx = localToGlobal[local], globalIdx < priorGlobalCount else { continue }
            let stitchEmb = stitchMap?[local]
            let vpEmb = chunkResult.clusterEmbeddings[local]
            let durationSec = stitchEmb?.durationSec ?? vpEmb?.durationSec ?? 0
            let addedSpeech = max(0, committedDurationByLocal[local] ?? 0)
            clusters[globalIdx].totalDurationSec += addedSpeech
            let matchSim = pairSimilarity(local: local, global: clusters[globalIdx])
            guard matchSim >= config.centroidUpdateThreshold,
                  durationSec >= config.minCentroidUpdateDurationSec else { continue }
            let sampleWeight = max(0, min(addedSpeech > 0 ? addedSpeech : durationSec, 15.0))
            guard sampleWeight > 0 else { continue }

            let primaryEmb = stitchMap != nil ? stitchEmb : vpEmb
            if let primaryEmb, let unit = Self.normalize(primaryEmb.vector) {
                if let existing = clusters[globalIdx].centroid, existing.count == unit.count {
                    let currentWeight = clusters[globalIdx].centroidWeightSec
                    let newWeight = min(config.maxCentroidWeightSec, currentWeight + sampleWeight)
                    let alpha = Float(sampleWeight / max(currentWeight + sampleWeight, 1e-6))
                    let blended = zip(existing, unit).map { $0 * (1 - alpha) + $1 * alpha }
                    if let normalized = Self.normalize(blended) {
                        clusters[globalIdx].centroid = normalized
                    }
                    clusters[globalIdx].centroidWeightSec = newWeight
                } else if clusters[globalIdx].centroid == nil {
                    clusters[globalIdx].centroid = unit
                    clusters[globalIdx].centroidWeightSec = min(config.maxCentroidWeightSec, max(1.0, primaryEmb.durationSec))
                }
            }

            if let vpEmb, let vpUnit = Self.normalize(vpEmb.vector) {
                if let existingVP = clusters[globalIdx].voiceprintCentroid, existingVP.count == vpUnit.count {
                    let vpCurr = clusters[globalIdx].voiceprintWeightSec
                    let vpNew = min(config.maxCentroidWeightSec, vpCurr + sampleWeight)
                    let vpAlpha = Float(sampleWeight / max(vpCurr + sampleWeight, 1e-6))
                    let vpBlended = zip(existingVP, vpUnit).map { $0 * (1 - vpAlpha) + $1 * vpAlpha }
                    if let normVP = Self.normalize(vpBlended) {
                        clusters[globalIdx].voiceprintCentroid = normVP
                    }
                    clusters[globalIdx].voiceprintWeightSec = vpNew
                } else if clusters[globalIdx].voiceprintCentroid == nil {
                    clusters[globalIdx].voiceprintCentroid = vpUnit
                    clusters[globalIdx].voiceprintWeightSec = min(config.maxCentroidWeightSec, max(1.0, vpEmb.durationSec))
                }
            }
        }

        // 5. Assign short unembedded local clusters via overlap continuity or nearest labeled segment.
        let unembeddedLocals = segmentsByLocal.keys.sorted().filter { localToGlobal[$0] == nil }
        var unembeddedLabels: [String: String] = [:]
        for local in unembeddedLocals {
            let localSegs = segmentsByLocal[local] ?? []
            if let overlapIdx = overlapGlobalIndex(for: localSegs, commitFromSec: window.commitFromSec) {
                localToGlobal[local] = overlapIdx
                clusters[overlapIdx].totalDurationSec += max(0, committedDurationByLocal[local] ?? 0)
            } else if let nearestLabel = nearestAssignedLabel(for: localSegs, in: shifted,
                                                              localToGlobal: localToGlobal) {
                unembeddedLabels[local] = nearestLabel
            } else {
                let label = "S\(nextClusterNumber)"
                nextClusterNumber += 1
                unembeddedLabels[local] = label
            }
        }

        // 6. Commit only the portion at or after commitFromSec, merging smoothly across the seam.
        for seg in shifted {
            let start = max(seg.startSec, window.commitFromSec)
            guard seg.endSec > start else { continue }
            let globalLabel: String
            if let idx = localToGlobal[seg.clusterLabel] {
                globalLabel = clusters[idx].label
            } else if let fallback = unembeddedLabels[seg.clusterLabel] {
                globalLabel = fallback
            } else {
                continue
            }
            if let last = segments.last, last.clusterLabel == globalLabel,
               start - last.endSec <= config.segmentMergeGapSec {
                segments[segments.count - 1] = DiarizedSegment(
                    startSec: last.startSec,
                    endSec: max(last.endSec, seg.endSec),
                    clusterLabel: globalLabel
                )
            } else {
                segments.append(DiarizedSegment(startSec: start, endSec: seg.endSec, clusterLabel: globalLabel))
            }
        }

        hasProcessedChunk = true
        processedSec = max(processedSec, window.windowEndSec)
        return currentResult()
    }

    public func currentResult() -> DiarizationResult {
        var embeddings: [String: DiarizationResult.Embedding] = [:]
        for cluster in clusters {
            if let vp = cluster.voiceprintCentroid {
                embeddings[cluster.label] = (vp, cluster.totalDurationSec)
            }
        }
        return DiarizationResult(segments: segments, clusterEmbeddings: embeddings,
                                 coveredUntilSec: hasProcessedChunk ? processedSec : nil)
    }

    private func overlapGlobalIndex(for localSegments: [DiarizedSegment], commitFromSec: Double) -> Int? {
        guard Self.hasContinuousGap(localSegments, maxGap: 5.0) else { return nil }
        var overlapByLabel: [String: Double] = [:]
        for local in localSegments where local.startSec < commitFromSec {
            let localEnd = min(local.endSec, commitFromSec)
            for existing in segments.reversed() {
                if existing.endSec <= local.startSec { break }
                guard existing.startSec < localEnd else { continue }
                let overlap = min(existing.endSec, localEnd) - max(existing.startSec, local.startSec)
                if overlap > 0 {
                    overlapByLabel[existing.clusterLabel, default: 0] += overlap
                }
            }
        }
        guard let best = overlapByLabel.max(by: { $0.value < $1.value }),
              best.value >= config.minOverlapContinuitySec else { return nil }
        return clusters.firstIndex { $0.label == best.key }
    }

    private func nearestAssignedLabel(for localSegments: [DiarizedSegment], in chunkSegments: [DiarizedSegment],
                                      localToGlobal: [String: Int]) -> String? {
        guard !localSegments.isEmpty, Self.hasContinuousGap(localSegments, maxGap: 5.0) else { return nil }
        var votes: [String: Int] = [:]
        for target in localSegments {
            var bestLabel: String?
            var bestGap = Double.greatestFiniteMagnitude
            for seg in chunkSegments {
                guard let idx = localToGlobal[seg.clusterLabel] else { continue }
                let gap = seg.endSec <= target.startSec ? target.startSec - seg.endSec
                    : seg.startSec >= target.endSec ? seg.startSec - target.endSec : 0
                if gap < bestGap {
                    bestGap = gap
                    bestLabel = clusters[idx].label
                }
            }
            if let last = segments.last {
                let gap = last.endSec <= target.startSec ? target.startSec - last.endSec
                    : last.startSec >= target.endSec ? last.startSec - target.endSec : 0
                if gap < bestGap {
                    bestGap = gap
                    bestLabel = last.clusterLabel
                }
            }
            guard let label = bestLabel, bestGap <= 5.0 else { return nil }
            votes[label, default: 0] += 1
        }
        return votes.max { lhs, rhs in
            lhs.value == rhs.value ? lhs.key > rhs.key : lhs.value < rhs.value
        }?.key
    }

    private static func hasContinuousGap(_ segments: [DiarizedSegment], maxGap: Double) -> Bool {
        let sorted = segments.sorted { $0.startSec < $1.startSec }
        for i in 1..<sorted.count {
            if sorted[i].startSec - sorted[i - 1].endSec > maxGap { return false }
        }
        return true
    }

    private static func normalize(_ vector: [Float]) -> [Float]? {
        guard !vector.isEmpty, vector.allSatisfy(\.isFinite) else { return nil }
        let normSquared = vector.reduce(0.0) { $0 + Double($1) * Double($1) }
        guard normSquared > 1e-12 else { return nil }
        let scale = Float(1.0 / sqrt(normSquared))
        return vector.map { $0 * scale }
    }

    private static func cosine(_ a: [Float], _ b: [Float]) -> Float {
        guard a.count == b.count, !a.isEmpty else { return -1 }
        var dot: Float = 0
        for i in 0..<a.count { dot += a[i] * b[i] }
        return dot
    }

    /// Exact max-weight 1-to-1 matching for small speaker counts (<= 8), greedy descending fallback otherwise.
    private static func bestOneToOneAssignment(similarity: [[Float]], threshold: Float) -> [(Int, Int)] {
        let rows = similarity.count
        let cols = similarity.first?.count ?? 0
        guard rows > 0, cols > 0 else { return [] }

        if rows <= 8 && cols <= 8 {
            var bestScore: Float = -1
            var bestPairs: [(Int, Int)] = []
            var usedCol = Array(repeating: false, count: cols)
            var current: [(Int, Int)] = []

            func search(_ row: Int, _ score: Float) {
                if row == rows {
                    if score > bestScore {
                        bestScore = score
                        bestPairs = current
                    }
                    return
                }
                // Option 1: leave row unmatched.
                search(row + 1, score)
                // Option 2: match row to an unused column meeting threshold.
                for col in 0..<cols where !usedCol[col] {
                    let s = similarity[row][col]
                    guard s >= threshold else { continue }
                    usedCol[col] = true
                    current.append((row, col))
                    search(row + 1, score + s)
                    current.removeLast()
                    usedCol[col] = false
                }
            }
            search(0, 0)
            return bestPairs
        }

        // Greedy descending fallback for unusually large speaker counts.
        var candidates: [(row: Int, col: Int, score: Float)] = []
        for r in 0..<rows {
            for c in 0..<cols where similarity[r][c] >= threshold {
                candidates.append((r, c, similarity[r][c]))
            }
        }
        candidates.sort { $0.score > $1.score }
        var usedRows = Set<Int>()
        var usedCols = Set<Int>()
        var result: [(Int, Int)] = []
        for item in candidates where !usedRows.contains(item.row) && !usedCols.contains(item.col) {
            usedRows.insert(item.row)
            usedCols.insert(item.col)
            result.append((item.row, item.col))
        }
        return result
    }
}
