import Foundation

/// Stateless builder that produces a fresh `VocabVectorIndex` from a
/// `SearchIndex`. Does network I/O (via `EmbeddingClient`) and nothing else —
/// no disk writes, no actor state. `VocabVectorIndexService` wraps this with
/// persistence + observable state.
///
/// Smart-diff is the default: only tokens not already in `current.tokenMap`
/// are sent to the embedding server. Tokens present in `current` but missing
/// from the fresh `searchIndex` vocab are dropped.
///
/// Partial failure contract: if a batch permanently fails (after retries), its
/// tokens are collected into `failedTokens` on the returned `Meta` and the
/// build continues. The next invocation's diff will automatically re-attempt
/// them (they're not in the new `tokenMap`). This ensures one 500 in the
/// middle of a long build doesn't burn 25 minutes of successful batches.
///
/// Cancellation: `Task.checkCancellation` is polled at each batch boundary.
/// On cancellation the whole build throws — the caller is expected to NOT
/// persist partial state, so the next invocation resumes from disk.
nonisolated struct VocabVectorIndexBuilder {

    // MARK: - Types

    nonisolated struct BuildProgress: Sendable, Equatable {
        /// Tokens successfully embedded so far.
        let processed: Int
        /// Tokens queued for embedding this run (== count of addedTokens).
        let total: Int
        /// Tokens that permanently failed their batch so far.
        let failed: Int
    }

    struct BuildResult: Sendable {
        let index: VocabVectorIndex
        /// `true` when the returned `index` differs from `current` on disk
        /// so the caller must run an atomic persist. **Not** a general
        /// "something changed" flag — a diff that only removes gone tokens
        /// sets this true; a no-op run where reused == current and no adds
        /// sets it false.
        let needsPersist: Bool
        let addedCount: Int
        let removedCount: Int
        let failedCount: Int
    }

    // MARK: - Dependencies

    let client: any EmbeddingClient
    let batchRetries: Int
    let retryBackoffSeconds: [Double]

    init(
        client: any EmbeddingClient,
        batchRetries: Int = 2,
        retryBackoffSeconds: [Double] = [0.5, 2.0]
    ) {
        self.client = client
        self.batchRetries = batchRetries
        self.retryBackoffSeconds = retryBackoffSeconds
    }

    // MARK: - Build

    func build(
        searchIndex: SearchIndex,
        current: VocabVectorIndex?,
        config: EmbeddingConfig,
        force: Bool,
        progressHandler: @Sendable (BuildProgress) -> Void = { _ in }
    ) async throws -> BuildResult {
        let targetVocab = searchIndex.vocabulary
        let diff = computeVocabDiff(
            targetVocab: targetVocab, current: current, modelName: config.modelName, force: force)
        if diff.added.isEmpty, diff.goneCount == 0, diff.staleFailedCount == 0, let current {
            return BuildResult(
                index: current, needsPersist: false, addedCount: 0,
                removedCount: 0, failedCount: current.meta.failedTokens.count)
        }
        let embedded = try await embedAddedTokens(
            diff.added, config: config, progressHandler: progressHandler)
        guard let dims = resolveEmbeddingDimensions(embeddings: embedded.vectors, current: current) else {
            return try emptyBuildResult(
                searchIndex: searchIndex, modelName: config.modelName,
                goneCount: diff.goneCount, failedTokens: embedded.failedTokens)
        }
        return try assembleBuiltIndex(
            searchIndex: searchIndex, current: current, modelName: config.modelName,
            reused: diff.reused, embeddings: embedded.vectors, dims: dims,
            goneCount: diff.goneCount, failedTokens: embedded.failedTokens)
    }

    private struct VocabDiff {
        let reused: Set<String>
        let added: [String]
        let goneCount: Int
        let staleFailedCount: Int
    }

    private func computeVocabDiff(
        targetVocab: Set<String>, current: VocabVectorIndex?, modelName: String, force: Bool
    ) -> VocabDiff {
        let staleFailedCount = current.map {
            Set($0.meta.failedTokens).subtracting(targetVocab).count
        } ?? 0
        if let current, !force, current.meta.modelName == modelName {
            let existing = Set(current.meta.tokenMap.keys)
            return VocabDiff(
                reused: targetVocab.intersection(existing),
                added: targetVocab.subtracting(existing).sorted(),
                goneCount: existing.subtracting(targetVocab).count,
                staleFailedCount: staleFailedCount)
        }
        return VocabDiff(
            reused: [],
            added: targetVocab.sorted(),
            goneCount: current?.meta.tokenMap.count ?? 0,
            staleFailedCount: staleFailedCount)
    }

    private func embedAddedTokens(
        _ added: [String], config: EmbeddingConfig, progressHandler: @Sendable (BuildProgress) -> Void
    ) async throws -> (vectors: [String: [Float]], failedTokens: [String]) {
        progressHandler(BuildProgress(processed: 0, total: added.count, failed: 0))
        var embeddings: [String: [Float]] = [:]
        var failedTokens: [String] = []
        var processed = 0
        for batch in chunked(added, size: config.batchSize) {
            try Task.checkCancellation()
            if let vectors = try await embedBatchWithRetry(batch, config: config) {
                for (token, vector) in zip(batch, vectors) {
                    embeddings[token] = VectorMath.normalize(vector)
                }
                processed += batch.count
            } else {
                failedTokens.append(contentsOf: batch)
            }
            progressHandler(BuildProgress(
                processed: processed, total: added.count, failed: failedTokens.count))
        }
        return (embeddings, failedTokens)
    }

    private func resolveEmbeddingDimensions(
        embeddings: [String: [Float]], current: VocabVectorIndex?
    ) -> Int? {
        embeddings.values.first?.count ?? current?.meta.dims
    }

    private func emptyBuildResult(
        searchIndex: SearchIndex, modelName: String, goneCount: Int, failedTokens: [String]
    ) throws -> BuildResult {
        let emptyMeta = try VocabVectorIndex.Meta(
            generatedAt: Date(), modelName: modelName, dims: 0,
            indexSignature: searchIndex.signature, tokenMap: [:], failedTokens: failedTokens)
        return BuildResult(
            index: try VocabVectorIndex(meta: emptyMeta, vectors: []),
            needsPersist: false, addedCount: 0, removedCount: goneCount,
            failedCount: failedTokens.count)
    }

    private func assembleBuiltIndex(
        searchIndex: SearchIndex,
        current: VocabVectorIndex?,
        modelName: String,
        reused: Set<String>,
        embeddings: [String: [Float]],
        dims: Int,
        goneCount: Int,
        failedTokens: [String]
    ) throws -> BuildResult {
        let allTokens = reused.sorted() + embeddings.keys.sorted()
        var newVectors: [Float] = []
        newVectors.reserveCapacity(allTokens.count * dims)
        var newTokenMap: [String: Int] = [:]
        var allFailed = failedTokens
        var placedNewCount = 0
        for token in allTokens {
            guard let vectorSlice = resolveTokenVector(
                token: token, reused: reused, current: current, embeddings: embeddings, dims: dims,
                placedNewCount: &placedNewCount
            ) else {
                allFailed.append(token)
                continue
            }
            newTokenMap[token] = newTokenMap.count
            newVectors.append(contentsOf: vectorSlice)
        }
        let meta = try VocabVectorIndex.Meta(
            generatedAt: Date(), modelName: modelName, dims: dims,
            indexSignature: searchIndex.signature, tokenMap: newTokenMap, failedTokens: allFailed)
        return BuildResult(
            index: try VocabVectorIndex(meta: meta, vectors: newVectors),
            needsPersist: true, addedCount: placedNewCount, removedCount: goneCount,
            failedCount: allFailed.count)
    }

    private func resolveTokenVector(
        token: String,
        reused: Set<String>,
        current: VocabVectorIndex?,
        embeddings: [String: [Float]],
        dims: Int,
        placedNewCount: inout Int
    ) -> ArraySlice<Float>? {
        if reused.contains(token), let current,
           let oldRow = current.meta.tokenMap[token], current.meta.dims == dims {
            let start = oldRow * current.meta.dims
            return current.vectors[start..<(start + current.meta.dims)]
        }
        if let vector = embeddings[token], vector.count == dims {
            placedNewCount += 1
            return vector[...]
        }
        return nil
    }

    // MARK: - Embedding with retry

    /// Returns `nil` on permanent batch failure (after `batchRetries`).
    /// Throws on cancellation, on terminal classifications that retrying
    /// can't help (`.modelNotLoaded`, `.dimensionMismatch`,
    /// `.requestEncodingFailed`). Transient classifications (HTTP 5xx,
    /// timeout, transport, invalidResponse) are retried; callers treat `nil`
    /// as "skip this batch, add tokens to failedTokens, continue".
    private func embedBatchWithRetry(
        _ batch: [String],
        config: EmbeddingConfig
    ) async throws -> [[Float]]? {
        // Document prefix is per-model — see `EmbeddingConfig.documentPrefix`.
        // Mismatched prefix silently degrades retrieval (the model lands the
        // token in the wrong region of the embedding space).
        let prefix = config.documentPrefix
        let inputs = batch.map { prefix + $0 }
        var attempt = 0
        while true {
            try Task.checkCancellation()
            do {
                return try await client.embed(texts: inputs, config: config)
            } catch is CancellationError {
                throw CancellationError()
            } catch let error as EmbeddingClientError where error.isTerminal {
                // Terminal: re-attempting won't help. Propagate to the
                // service, which routes to `.modelUnavailable` / `.error`
                // state instead of burning minutes on pointless retries.
                throw error
            } catch {
                attempt += 1
                if attempt > batchRetries {
                    return nil
                }
                let delay = retryBackoffSeconds[min(attempt - 1, retryBackoffSeconds.count - 1)]
                try? await Task.sleep(for: .seconds(delay))
            }
        }
    }

    // MARK: - Helpers

    private func chunked<T>(_ array: [T], size: Int) -> [[T]] {
        guard size > 0, !array.isEmpty else { return [] }
        var result: [[T]] = []
        result.reserveCapacity((array.count + size - 1) / size)
        var i = 0
        while i < array.count {
            let end = min(i + size, array.count)
            result.append(Array(array[i..<end]))
            i = end
        }
        return result
    }
}
