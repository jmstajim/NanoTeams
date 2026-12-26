import XCTest
@testable import NanoTeams

final class PrefixCachePolicyTests: XCTestCase {

    // MARK: - compare

    func testCompare_noPrevious_isFirstRequestForOwner() {
        XCTAssertEqual(
            PrefixCachePolicy.compare(previous: nil, current: [1, 2], discardedTokens: 9999),
            .firstRequestForOwner)
        XCTAssertEqual(
            PrefixCachePolicy.compare(previous: [], current: [1, 2], discardedTokens: 9999),
            .firstRequestForOwner,
            "an empty chain is no chain — never manufacture a miss out of it")
    }

    func testCompare_appendOnly_isReuse() {
        let verdict = PrefixCachePolicy.compare(
            previous: [1, 2], current: [1, 2, 3], discardedTokens: 0)
        XCTAssertEqual(verdict, .reused(segments: 2))
        XCTAssertNil(verdict.diagnosis)
    }

    func testCompare_identical_isReuse() {
        XCTAssertEqual(
            PrefixCachePolicy.compare(previous: [1, 2], current: [1, 2], discardedTokens: 0),
            .reused(segments: 2))
    }

    func testCompare_midArrayRewrite_reportsTheIndex() {
        let verdict = PrefixCachePolicy.compare(
            previous: [1, 2, 3, 4], current: [1, 2, 99, 4], discardedTokens: 5000)
        guard let diagnosis = verdict.diagnosis else { return XCTFail("expected a miss") }
        XCTAssertEqual(diagnosis.cause, .conversationRewritten(atSegment: 2))
        XCTAssertEqual(diagnosis.commonSegments, 2)
        XCTAssertEqual(diagnosis.previousSegments, 4)
        XCTAssertEqual(diagnosis.discardedTokens, 5000)
    }

    func testCompare_segmentZeroDiffers_isSystemPromptChanged() {
        let verdict = PrefixCachePolicy.compare(
            previous: [1, 2], current: [99, 2], discardedTokens: 13000)
        XCTAssertEqual(verdict.diagnosis?.cause, .systemPromptChanged)
        XCTAssertEqual(verdict.diagnosis?.commonSegments, 0)
    }

    func testCompare_truncationWithIntactHead_isReuseNotAMiss() {
        // The planning-phase boundary slices the tail off but keeps the head byte-identical.
        // The surviving head IS reused; whether to report the dropped tail is the caller's
        // exemption decision, not this function's.
        XCTAssertEqual(
            PrefixCachePolicy.compare(previous: [1, 2, 3, 4], current: [1, 2], discardedTokens: 8000),
            .reused(segments: 2))
    }

    // MARK: - resolve: structural vs server

    /// Every literal below is traceable to `bench_baseline/results.jsonl`, so the truth table is
    /// pinned against measurement rather than against invention.
    ///
    /// Ollama, one genuine cold load: `load_ms 2236.645542`, `6481.31675 ms / 12927 tok`.
    /// Ollama, every other row: `load_ms` 20.565666…25.062167 — never 0.
    /// Warm floor on that baseline: `74.861541 ms / 12960 tok` = 5776 ns/token.
    private enum Bench {
        static let coldLoadMs = 2236.645542
        static let warmLoadMs = 22.247709
        static let warmLoadCeilingMs = 25.062167
        /// Highest warm figure observed in a live run, above the bench ceiling.
        static let liveWarmLoadMs = 30.5
        static let warmFloorNsPerToken = 5776.0
        static let warmFloorPromptTokens = 12960
        static let coldPrefillNsPerToken = 501_378.0
        static let deepWarmPrefillNsPerToken = 9337.0
        /// `cont` K=1000 sample 6: 185.155083 ms / 902 tok. Warm, but 35.5× the deep floor —
        /// `prompt_eval_duration / prompt_eval_count` is ≈ `overhead / depth` on a hit.
        static let shallowWarmPrefillNsPerToken = 205_271.0
        static let shallowPromptTokens = 902
    }

    private func resolve(
        _ structural: PrefixCachePolicy.Verdict,
        server: PrefixCachePolicy.ServerSignals = .init(),
        previous: Int? = nil,
        floor: Double? = nil,
        floorPromptTokens: Int? = Bench.warmFloorPromptTokens,
        samples: Int = 0,
        suspect: String? = nil,
        tokens: Int = 12_927,
        appended: Int = 30
    ) -> PrefixCachePolicy.Verdict {
        PrefixCachePolicy.resolve(
            structural: structural, server: server, previousServerPromptTokens: previous,
            warmFloorNsPerToken: floor,
            warmFloorPromptTokens: floorPromptTokens, floorSampleCount: samples,
            suspect: suspect, totalPromptTokens: tokens, appendedTokens: appended)
    }

    /// If we rewrote the prefix ourselves that is both the true cause and the actionable one.
    /// Blaming the server would send the reader looking in the wrong place — and would also
    /// overwrite the honest per-segment cost with the whole-request one.
    func testResolve_structuralMissDominatesEveryServerSignal() {
        let structural = PrefixCachePolicy.Verdict.missed(.init(
            cause: .conversationRewritten(atSegment: 2),
            commonSegments: 2, previousSegments: 9, discardedTokens: 8000))

        let verdict = resolve(
            structural,
            server: .init(
                modelLoadMs: Bench.coldLoadMs,
                prefillNsPerToken: Bench.coldPrefillNsPerToken),
            floor: Bench.warmFloorNsPerToken, samples: 10)

        XCTAssertEqual(verdict, structural, "the structural verdict must survive intact")
    }

    func testResolve_firstRequestForOwner_neverConsultsTheServer() {
        XCTAssertEqual(
            resolve(
                .firstRequestForOwner,
                server: .init(
                    modelLoadMs: Bench.coldLoadMs,
                    prefillNsPerToken: Bench.coldPrefillNsPerToken),
                floor: Bench.warmFloorNsPerToken, samples: 10),
            .firstRequestForOwner,
            "a brand new conversation has nothing to lose, so a load there is inherent")
    }

    /// Ollama reports `load_duration` on EVERY request, resident model included. `> 0` therefore
    /// fired on every warm turn — and because this branch returns first, it also made the
    /// calibrated branch below it unreachable.
    func testResolve_warmOllamaModelLoad_isNotAReload() {
        for load in [Bench.warmLoadMs, Bench.warmLoadCeilingMs, Bench.liveWarmLoadMs] {
            let verdict = resolve(.reused(segments: 12), server: .init(modelLoadMs: load))
            XCTAssertEqual(
                verdict, .reused(segments: 12),
                "\(load) ms is Ollama's per-request bookkeeping, not a model load")
            XCTAssertNil(verdict.diagnosis)
        }
    }

    func testResolve_coldModelLoad_isStillAReload() {
        let verdict = resolve(
            .reused(segments: 12), server: .init(modelLoadMs: Bench.coldLoadMs), tokens: 12_927)

        guard let diagnosis = verdict.diagnosis else { return XCTFail("expected a miss") }
        XCTAssertEqual(diagnosis.cause, .modelReloaded)
        XCTAssertEqual(diagnosis.commonSegments, 0, "a cold cache reuses nothing")
        XCTAssertEqual(diagnosis.previousSegments, 12)
        XCTAssertEqual(diagnosis.discardedTokens, 12_927, "the whole prompt re-prefills")
    }

    /// The threshold is a measurement, not a taste. Lowering it toward the warm band re-arms the
    /// permanent false positive; raising it past the measured cold load disables the signal.
    func testMinimumLoadMsForReload_isBracketedByTheMeasurement() {
        XCTAssertGreaterThan(
            PrefixCachePolicy.minimumLoadMsForReload, Bench.liveWarmLoadMs,
            "must clear every warm figure ever observed")
        XCTAssertLessThan(
            PrefixCachePolicy.minimumLoadMsForReload, Bench.coldLoadMs,
            "must still catch the measured cold load")

        // Pins the operator: exactly-at does NOT fire, one ULP above does.
        XCTAssertNil(
            resolve(
                .reused(segments: 3),
                server: .init(modelLoadMs: PrefixCachePolicy.minimumLoadMsForReload)
            ).diagnosis)
        XCTAssertEqual(
            resolve(
                .reused(segments: 3),
                server: .init(modelLoadMs: PrefixCachePolicy.minimumLoadMsForReload.nextUp)
            ).diagnosis?.cause,
            .modelReloaded)
    }

    /// The branch that had never run in production: on Ollama the load branch always won, and on
    /// LM Studio `prefillNs` is never populated. Carries the production-shaped warm
    /// `modelLoadMs` — `nil` is not a shape Ollama ever produces.
    func testResolve_warmLoadWithAColdPrefill_isServerDroppedCache() {
        let verdict = resolve(
            .reused(segments: 12),
            server: .init(
                modelLoadMs: Bench.warmLoadMs,
                prefillNsPerToken: Bench.coldPrefillNsPerToken,
                promptTokens: 12_927),
            floor: Bench.warmFloorNsPerToken, samples: 3, suspect: "bash judge")

        XCTAssertEqual(
            verdict.diagnosis?.cause, .serverDroppedCache(suspect: "bash judge"),
            "prefix intact, model resident, yet the server re-prefilled — the one measured claim")
    }

    func testResolve_warmPrefillAtAComparableDepth_isNotAMiss() {
        XCTAssertNil(
            resolve(
                .reused(segments: 12),
                server: .init(
                    prefillNsPerToken: Bench.deepWarmPrefillNsPerToken,
                    promptTokens: Bench.warmFloorPromptTokens),
                floor: Bench.warmFloorNsPerToken, samples: 3
            ).diagnosis)
    }

    /// `prompt_eval_count` is the WHOLE prompt while `prompt_eval_duration` on a hit is only the
    /// new tokens plus fixed overhead, so the rate is ≈ `overhead / depth`: on the baseline it
    /// falls 11× from K=1000 to K=16000 on warm turns alone. Comparing a shallow request against
    /// a floor sampled deep compares two different amortizations — 9 of 20 warm rows clear a 4×
    /// gate that way.
    func testResolve_warmPrefillAtAShallowerDepth_isNotAMiss() {
        XCTAssertNil(
            resolve(
                .reused(segments: 12),
                server: .init(
                    prefillNsPerToken: Bench.shallowWarmPrefillNsPerToken,
                    promptTokens: Bench.shallowPromptTokens),
                floor: Bench.warmFloorNsPerToken,
                floorPromptTokens: Bench.warmFloorPromptTokens,
                samples: 3
            ).diagnosis,
            "35.5× the floor, and still a cache HIT — depth, not eviction")
    }

    /// The failure this branch produced the first time it ever ran in production: a Software
    /// Engineer appended a `read_file` result, and the server honestly re-prefilled those new
    /// tokens. `prompt_eval_duration / prompt_eval_count` cannot tell that apart from an
    /// eviction — on a hit it is `overhead/total + (appended/total) × coldRate`, and the second
    /// term alone clears a 4× gate past ~450 appended tokens.
    ///
    /// Rates here are the measured COLD ones because that is exactly what a big append looks
    /// like: 2000 new tokens into a 3555-token prompt is 56% of the work of a full re-prefill.
    func testResolve_largeAppendedTail_isNotAnEviction() {
        XCTAssertNil(
            resolve(
                .reused(segments: 6),
                server: .init(
                    prefillNsPerToken: Bench.coldPrefillNsPerToken * 0.56,
                    promptTokens: 3555),
                floor: Bench.warmFloorNsPerToken,
                floorPromptTokens: 3300,
                samples: 3,
                tokens: 3555,
                appended: 2000
            ).diagnosis,
            "a `read_file` result is work the server owes on a perfect hit — not eviction")
    }

    /// The complement, and the reason the guard NARROWS rather than disables: an eviction's
    /// signature is a large re-prefill for a SMALL append. Same rate, same depth, tiny tail.
    func testResolve_smallAppendedTail_stillReportsAnEviction() {
        XCTAssertEqual(
            resolve(
                .reused(segments: 6),
                server: .init(
                    prefillNsPerToken: Bench.coldPrefillNsPerToken * 0.56,
                    promptTokens: 3555),
                floor: Bench.warmFloorNsPerToken,
                floorPromptTokens: 3300,
                samples: 3,
                tokens: 3555,
                appended: 40
            ).diagnosis?.cause.causeClass,
            .serverDroppedCache)
    }

    /// The cap must stay under the tightest measured break-even, or a legitimate hit reaches the
    /// gate on its own cost. `bench_baseline` puts that point at 453 appended tokens (K=1000,
    /// `4 × 57.5 ms ÷ 0.5086 ms/token`).
    func testMaxAppendedTokens_staysUnderTheMeasuredBreakEven() {
        XCTAssertLessThan(
            PrefixCachePolicy.maxAppendedTokensForRateComparison, 453,
            "past this many appended tokens a cache HIT alone clears the 4x gate")
        XCTAssertGreaterThan(
            PrefixCachePolicy.maxAppendedTokensForRateComparison, 0,
            "zero would retire the branch rather than narrow it")
    }

    func testResolve_insufficientFloorSamples_neverFires() {
        XCTAssertNil(
            resolve(
                .reused(segments: 12),
                server: .init(
                    prefillNsPerToken: Bench.coldPrefillNsPerToken,
                    promptTokens: Bench.warmFloorPromptTokens),
                floor: Bench.warmFloorNsPerToken, samples: 2
            ).diagnosis,
            "two samples is not a floor, it is two measurements — the first is usually cold")
    }

    func testResolve_absentOrZeroFloor_neverFires() {
        for floor in [nil, 0.0] as [Double?] {
            XCTAssertNil(
                resolve(
                    .reused(segments: 12),
                    server: .init(
                        prefillNsPerToken: Bench.coldPrefillNsPerToken,
                        promptTokens: Bench.warmFloorPromptTokens),
                    floor: floor, samples: 10
                ).diagnosis)
        }
    }

    /// LM Studio's steady state: `model_load_time_seconds` is 0 on every one of its baseline
    /// rows and `prefillNs` is deliberately never populated there.
    func testResolve_noServerSignalsAtAll_returnsStructural() {
        XCTAssertEqual(
            resolve(.reused(segments: 12), server: .init(modelLoadMs: 0)),
            .reused(segments: 12))
        XCTAssertEqual(resolve(.reused(segments: 12)), .reused(segments: 12))
    }

    // MARK: - resolve: boundaries and degenerate inputs

    /// Every gate in this branch is an inequality, and each one decides whether an always-on
    /// banner fires. Exactly-at vs one-past is pinned for all four so a `>`/`>=` flip cannot pass
    /// review as a no-op.
    func testResolve_everyGateIsPinnedAtItsBoundary() {
        func fires(appended: Int, requestTokens: Int, ratio: Double, samples: Int) -> Bool {
            resolve(
                .reused(segments: 6),
                server: .init(prefillNsPerToken: ratio, promptTokens: requestTokens),
                floor: Bench.warmFloorNsPerToken,
                floorPromptTokens: Bench.warmFloorPromptTokens,
                samples: samples,
                appended: appended
            ).diagnosis != nil
        }
        let gate = Bench.warmFloorNsPerToken * PrefixCachePolicy.serverRePrefillFactor
        let cap = PrefixCachePolicy.maxAppendedTokensForRateComparison
        let halfDepth = Bench.warmFloorPromptTokens / 2

        // Appended tail: `<=` the cap is still comparable.
        XCTAssertTrue(fires(appended: cap, requestTokens: 12_960, ratio: gate * 2, samples: 3))
        XCTAssertFalse(fires(appended: cap + 1, requestTokens: 12_960, ratio: gate * 2, samples: 3))

        // Depth: `>=` half the floor's depth is still comparable.
        XCTAssertTrue(fires(appended: 10, requestTokens: halfDepth, ratio: gate * 2, samples: 3))
        XCTAssertFalse(fires(appended: 10, requestTokens: halfDepth - 1, ratio: gate * 2, samples: 3))

        // Rate: strictly ABOVE the gate. Landing exactly on it is not evidence.
        XCTAssertFalse(fires(appended: 10, requestTokens: 12_960, ratio: gate, samples: 3))
        XCTAssertTrue(fires(appended: 10, requestTokens: 12_960, ratio: gate.nextUp, samples: 3))

        // Samples: the minimum itself is enough.
        let minimum = PrefixCachePolicy.minimumPrefillSamplesForFloor
        XCTAssertTrue(fires(appended: 10, requestTokens: 12_960, ratio: gate * 2, samples: minimum))
        XCTAssertFalse(
            fires(appended: 10, requestTokens: 12_960, ratio: gate * 2, samples: minimum - 1))
    }

    /// `isComparableDepth` is the one gate that can be asked about a request the server said
    /// nothing about. Unknown on either side means the comparison cannot be made honestly, so it
    /// is skipped — never assumed comparable.
    func testIsComparableDepth_treatsAnyUnknownAsNotComparable() {
        XCTAssertFalse(PrefixCachePolicy.isComparableDepth(requestTokens: nil, floorTokens: 1000))
        XCTAssertFalse(PrefixCachePolicy.isComparableDepth(requestTokens: 1000, floorTokens: nil))
        XCTAssertFalse(PrefixCachePolicy.isComparableDepth(requestTokens: nil, floorTokens: nil))
        XCTAssertFalse(
            PrefixCachePolicy.isComparableDepth(requestTokens: 1000, floorTokens: 0),
            "a zero-depth floor is not a floor — treating it as comparable would make every "
                + "request pass the gate")
        XCTAssertFalse(
            PrefixCachePolicy.isComparableDepth(requestTokens: 1000, floorTokens: -5))
        XCTAssertFalse(
            PrefixCachePolicy.isComparableDepth(requestTokens: 0, floorTokens: 0),
            "both degenerate is still not comparable")
    }

    func testIsComparableDepth_aDeeperRequestIsAlwaysComparable() {
        XCTAssertTrue(
            PrefixCachePolicy.isComparableDepth(requestTokens: 40_000, floorTokens: 1000),
            "the rate falls with depth, so a deeper request can only look FASTER than the floor "
                + "— it can never trip the gate by amortization alone")
    }

    /// A missing signal must never be read as a benign one. Each of these leaves the structural
    /// verdict untouched rather than clearing or firing anything.
    func testResolve_eachAbsentServerSignal_leavesTheVerdictAlone() {
        let loud = PrefixCachePolicy.ServerSignals(
            prefillNsPerToken: Bench.coldPrefillNsPerToken, promptTokens: 12_960)

        XCTAssertEqual(
            resolve(.reused(segments: 6), server: .init(modelLoadMs: nil), samples: 3),
            .reused(segments: 6), "no signal at all")
        XCTAssertEqual(
            resolve(.reused(segments: 6), server: .init(prefillNsPerToken: nil, promptTokens: 12_960),
                    floor: Bench.warmFloorNsPerToken, samples: 3),
            .reused(segments: 6), "no rate — LM Studio's steady state")
        XCTAssertEqual(
            resolve(.reused(segments: 6), server: loud, floor: nil, samples: 3),
            .reused(segments: 6), "no floor yet")
        XCTAssertEqual(
            resolve(.reused(segments: 6), server: loud,
                    floor: Bench.warmFloorNsPerToken, floorPromptTokens: nil, samples: 3),
            .reused(segments: 6), "floor with no depth recorded")
    }

    /// `load_duration` is a duration, so a server reporting 0 — LM Studio on every warm row — or
    /// a negative number from a broken build must both stay quiet.
    func testResolve_nonPositiveModelLoad_isNeverAReload() {
        for load in [0.0, -1.0, -2236.6] {
            XCTAssertNil(
                resolve(.reused(segments: 6), server: .init(modelLoadMs: load)).diagnosis,
                "\(load) ms cannot mean the model was loaded")
        }
    }

    /// A `Double` decoded from a wire number can be infinite. It must land on the definite side
    /// of the threshold rather than tripping some comparison quirk.
    func testResolve_infiniteModelLoad_isAReload() {
        XCTAssertEqual(
            resolve(.reused(segments: 6), server: .init(modelLoadMs: .infinity)).diagnosis?.cause,
            .modelReloaded)
    }

    /// NaN fails every comparison, so it can neither fire a branch nor suppress the one below it.
    func testResolve_naNSignals_fallThroughToTheStructuralVerdict() {
        XCTAssertEqual(
            resolve(.reused(segments: 6), server: .init(modelLoadMs: .nan)),
            .reused(segments: 6))
        XCTAssertEqual(
            resolve(
                .reused(segments: 6),
                server: .init(prefillNsPerToken: .nan, promptTokens: 12_960),
                floor: Bench.warmFloorNsPerToken, samples: 3),
            .reused(segments: 6))
    }

    /// `compare` cannot produce this (segment 0 always exists), but the type can — and it must
    /// not divide, index or otherwise misbehave on the way to a diagnosis.
    func testResolve_reusedWithZeroSegments_isStillAWellFormedMiss() {
        let diagnosis = resolve(
            .reused(segments: 0), server: .init(modelLoadMs: Bench.coldLoadMs), tokens: 5000
        ).diagnosis
        XCTAssertEqual(diagnosis?.cause, .modelReloaded)
        XCTAssertEqual(diagnosis?.previousSegments, 0)
        XCTAssertEqual(diagnosis?.discardedTokens, 5000)
    }

    /// The materiality gate lives in the caller, so `resolve` itself must still produce an
    /// honest zero-cost diagnosis rather than dividing by the total or asserting.
    func testResolve_zeroTokenRequest_producesAZeroCostDiagnosis() {
        let diagnosis = resolve(
            .reused(segments: 2), server: .init(modelLoadMs: Bench.coldLoadMs), tokens: 0
        ).diagnosis
        XCTAssertEqual(diagnosis?.discardedTokens, 0)
        XCTAssertEqual(diagnosis?.estimatedSeconds, 0)
    }

    /// A structural miss keeps its own per-segment cost. Overwriting it with the whole-request
    /// figure would inflate the banner AND lose the segment index that makes it actionable.
    func testResolve_structuralMiss_keepsItsOwnCostNotTheWholeRequest() {
        let structural = PrefixCachePolicy.Verdict.missed(.init(
            cause: .conversationRewritten(atSegment: 4),
            commonSegments: 4, previousSegments: 30, discardedTokens: 900))

        let verdict = resolve(
            structural,
            server: .init(
                modelLoadMs: Bench.coldLoadMs,
                prefillNsPerToken: Bench.coldPrefillNsPerToken, promptTokens: 12_960),
            floor: Bench.warmFloorNsPerToken, samples: 10, tokens: 99_999)

        XCTAssertEqual(verdict.diagnosis?.discardedTokens, 900)
        XCTAssertEqual(verdict.diagnosis?.commonSegments, 4)
    }

    // MARK: - Cause classes

    func testCauseClass_erasesPayloadSoRewritesDedup() {
        XCTAssertEqual(
            PrefixCachePolicy.Cause.conversationRewritten(atSegment: 3).causeClass,
            PrefixCachePolicy.Cause.conversationRewritten(atSegment: 17).causeClass)
        XCTAssertEqual(
            PrefixCachePolicy.Cause.serverDroppedCache(suspect: "bash judge").causeClass,
            PrefixCachePolicy.Cause.serverDroppedCache(suspect: nil).causeClass)
    }

    func testCauseClass_distinctAcrossKinds() {
        let classes: [PrefixCachePolicy.CauseClass] = [
            PrefixCachePolicy.Cause.systemPromptChanged.causeClass,
            PrefixCachePolicy.Cause.conversationRewritten(atSegment: 1).causeClass,
            PrefixCachePolicy.Cause.degradedReplay.causeClass,
            PrefixCachePolicy.Cause.modelReloaded.causeClass,
            PrefixCachePolicy.Cause.serverDroppedCache(suspect: nil).causeClass,
        ]
        XCTAssertEqual(Set(classes).count, classes.count)
        XCTAssertEqual(Set(classes), Set(PrefixCachePolicy.CauseClass.allCases))
    }

    // MARK: - Materiality

    func testMaterialThreshold_isBelowASecondOfRePrefill() {
        let seconds = Double(PrefixCachePolicy.materialTokenThreshold)
            * PrefixCachePolicy.estimatedColdPrefillMsPerToken / 1000
        XCTAssertLessThan(seconds, 1.0)
        XCTAssertGreaterThan(seconds, 0.5, "a threshold this low would fire on trivia")
    }

    func testEstimatedSeconds_tracksTheMeasuredColdRate() {
        let diagnosis = PrefixCachePolicy.Diagnosis(
            cause: .modelReloaded, commonSegments: 0, previousSegments: 5, discardedTokens: 12927)
        // bench_baseline recorded 6064 ms for 12927 tokens.
        XCTAssertEqual(diagnosis.estimatedSeconds, 5.81, accuracy: 0.3)
    }

    // MARK: - Presentation

    func testWarningMessage_opensWithTheShouldNotHaveHappenedFraming() {
        let message = PrefixCachePolicy.warningMessage(
            modelName: "qwen3.5-35b",
            diagnosis: .init(
                cause: .conversationRewritten(atSegment: 12),
                commonSegments: 12, previousSegments: 30, discardedTokens: 12927))

        XCTAssertTrue(message.hasPrefix("Prompt cache miss — this shouldn't have happened."))
        XCTAssertTrue(message.contains("qwen3.5-35b"), "must name the model")
        XCTAssertTrue(message.contains("12.9k"), "must name the tokens")
        XCTAssertTrue(message.contains("s)"), "must carry the seconds estimate")
        XCTAssertTrue(message.contains("message 12"), "must name the cause")
    }

    func testWarningMessage_staysWithinTwoBannerLines() {
        for cause in [
            PrefixCachePolicy.Cause.systemPromptChanged,
            .conversationRewritten(atSegment: 100),
            .degradedReplay,
            .modelReloaded,
            .serverDroppedCache(suspect: "supervisor auto-answer"),
        ] {
            let message = PrefixCachePolicy.warningMessage(
                modelName: "a-fairly-long-model-name-v2.5",
                diagnosis: .init(
                    cause: cause, commonSegments: 0, previousSegments: 40, discardedTokens: 131072))
            XCTAssertLessThan(message.count, 200, "banner is .lineLimit(2): \(message)")
        }
    }

    func testExplanation_namesTheSuspectOnlyWhenThereIsOne() {
        XCTAssertTrue(
            PrefixCachePolicy.explanation(for: .serverDroppedCache(suspect: "bash judge"))
                .contains("bash judge"))
        let anonymous = PrefixCachePolicy.explanation(for: .serverDroppedCache(suspect: nil))
        XCTAssertFalse(anonymous.contains("last other caller"))
        XCTAssertFalse(anonymous.isEmpty)
    }

    func testExplanation_isNeverEmptyForAnyCause() {
        for cause in [
            PrefixCachePolicy.Cause.systemPromptChanged,
            .conversationRewritten(atSegment: 1),
            .degradedReplay,
            .modelReloaded,
            .serverDroppedCache(suspect: ""),
        ] {
            XCTAssertFalse(PrefixCachePolicy.explanation(for: cause).isEmpty)
        }
    }

    /// The popover row label. Lives on the enum rather than on the view so a reader adding a
    /// case meets it beside `explanation(for:)`; the `switch` keeps the compiler enforcing
    /// coverage, which a metadata dictionary would have traded away.
    func testCauseClassLabel_isPresentAndDistinctForEveryCase() {
        var seen: Set<String> = []
        for cause in PrefixCachePolicy.CauseClass.allCases {
            XCTAssertFalse(cause.label.isEmpty, "\(cause) has no popover label")
            XCTAssertNotEqual(
                cause.label, cause.rawValue,
                "\(cause) shows its raw case name in the popover")
            XCTAssertTrue(seen.insert(cause.label).inserted, "\(cause) duplicates another label")
        }
    }

    /// One spelling of the ms→s conversion, so re-deriving the rate from a real run cannot land
    /// on the banner and miss the status pill (or vice versa).
    func testEstimatedSeconds_hasASingleOwner() {
        let tokens = 12_927
        XCTAssertEqual(
            PrefixCachePolicy.Diagnosis(
                cause: .degradedReplay, commonSegments: 0, previousSegments: 1,
                discardedTokens: tokens
            ).estimatedSeconds,
            PrefixCachePolicy.estimatedSeconds(forTokens: tokens),
            accuracy: 0.0001,
            "Diagnosis must route through the type that owns the rate, not re-spell the formula")
    }

    func testFormatTokens_switchesToKAtAThousand() {
        XCTAssertEqual(PrefixCachePolicy.formatTokens(840), "~840")
        XCTAssertEqual(PrefixCachePolicy.formatTokens(999), "~999")
        XCTAssertEqual(PrefixCachePolicy.formatTokens(1000), "~1.0k")
        XCTAssertEqual(PrefixCachePolicy.formatTokens(12927), "~12.9k")
    }

    func testFormatSeconds_dropsTheDecimalWhenItStopsMattering() {
        XCTAssertEqual(PrefixCachePolicy.formatSeconds(4.24), "4.2s")
        XCTAssertEqual(PrefixCachePolicy.formatSeconds(0.9), "0.9s")
        XCTAssertEqual(PrefixCachePolicy.formatSeconds(58.9), "59s")
    }

    // MARK: - discardedTokens

    /// The `commonSegments == 0` / `> 0` asymmetry is the whole reason `systemPromptChanged` is
    /// the most expensive cause there is, and it had no direct test — only indirect coverage
    /// through the ledger.

    private func discarded(_ messages: [ChatMessage], tools: String = "", common: Int) -> Int {
        PrefixCachePolicy.discardedTokens(
            messages: messages, toolSchemaText: tools, commonSegments: common)
    }

    private func sys(_ t: String) -> ChatMessage { ChatMessage(role: .system, content: t) }
    private func user(_ text: String) -> ChatMessage { ChatMessage(role: .user, content: text) }

    func testDiscardedTokens_commonSegmentsZero_pricesTheWholeRequestIncludingSchemaText() {
        let messages = [sys("system prompt here"), user("one"), user("two")]
        let schema = String(repeating: "tool catalog ", count: 200)

        let withSchema = discarded(messages, tools: schema, common: 0)
        let withoutSchema = discarded(messages, tools: "", common: 0)

        XCTAssertGreaterThan(
            withSchema, withoutSchema,
            "losing segment 0 loses the tool catalog too — it renders into the system prompt")
        XCTAssertEqual(
            withSchema,
            ContextBudgetPolicy.estimateTokens(messages: messages, toolSchemaText: schema))
    }

    func testDiscardedTokens_commonSegmentsPositive_pricesTheTailAndExcludesSchemaText() {
        let messages = [sys("system prompt here"), user("one"), user("two"), user("three")]
        let schema = String(repeating: "tool catalog ", count: 200)

        // common == 2 ⇒ segment 0 (system+tools) and segment 1 (the FIRST non-system message)
        // survive; everything from the second non-system message on is discarded.
        XCTAssertEqual(
            discarded(messages, tools: schema, common: 2),
            ContextBudgetPolicy.estimateTokens(messages: [user("two"), user("three")]),
            "a surviving segment 0 means the catalog is still cached — never price it again")
    }

    func testDiscardedTokens_commonSegmentsOne_dropsEveryNonSystemMessage() {
        let messages = [sys("s"), user("one"), user("two")]
        XCTAssertEqual(
            discarded(messages, tools: "ignored", common: 1),
            ContextBudgetPolicy.estimateTokens(messages: [user("one"), user("two")]),
            "segment 1 is the FIRST non-system message, so common==1 keeps only the system half")
    }

    func testDiscardedTokens_commonSegmentsBeyondTheConversation_isZero() {
        let messages = [sys("s"), user("one")]
        XCTAssertEqual(discarded(messages, common: 5), 0)
        XCTAssertEqual(
            discarded(messages, common: 2), 0,
            "exactly one non-system message, all of it reused ⇒ nothing was discarded")
    }

    func testDiscardedTokens_degenerateInputs_neverTrap() {
        XCTAssertEqual(discarded([], common: 0), 0)
        XCTAssertEqual(discarded([], common: 3), 0)
        XCTAssertEqual(
            discarded([sys("s")], common: 3), 0,
            "a system-only conversation has no tail to discard")

        // A negative count is not producible by `compare`, but the guard must be total rather
        // than trap on a `nonSystem[(-2)...]` slice.
        XCTAssertEqual(
            discarded([sys("s"), user("a")], tools: "t", common: -2),
            ContextBudgetPolicy.estimateTokens(
                messages: [sys("s"), user("a")], toolSchemaText: "t"),
            "anything non-positive is treated as 'nothing survived'")
    }

    func testDiscardedTokens_systemMessagesAreNeverPartOfTheTail() {
        // Two system messages collapse into segment 0, so neither may reappear in a tail price.
        let messages = [sys("a"), sys("b"), user("one"), user("two")]
        XCTAssertEqual(
            discarded(messages, common: 2),
            ContextBudgetPolicy.estimateTokens(messages: [user("two")]))
    }
    // MARK: - measuredExtraSeconds

    /// The honest price of a miss: what the server actually spent, minus what the same request
    /// would have cost had the prefix held. No estimate on either side — unlike
    /// `estimatedSeconds(forTokens:)`, which multiplies a hardware-independent constant by
    /// `discardedTokens`, itself a `ContextBudgetPolicy` estimate measured 0.78–2.26× off.
    /// RED: return the full prefill instead of the difference → the popover charges the user for
    /// the warm cost they would have paid anyway.
    func testMeasuredExtraSeconds_isTheDifferenceFromTheWarmFloor() {
        // 2.78 ms/token measured cold, 0.055 ms/token warm floor, 7500-token prompt.
        let seconds = PrefixCachePolicy.measuredExtraSeconds(
            prefillNsPerToken: 2_780_000, warmFloorNsPerToken: 55_000, promptTokens: 7_500)
        XCTAssertEqual(seconds ?? 0, 20.4, accuracy: 0.1)
    }

    /// RED: drop the `extraNs > 0` guard → a request at or below the warm floor reports a
    /// negative cost, which renders as a negative number of seconds "lost".
    func testMeasuredExtraSeconds_refusesWhenTheRequestWasNotSlowerThanWarm() {
        XCTAssertNil(PrefixCachePolicy.measuredExtraSeconds(
            prefillNsPerToken: 50_000, warmFloorNsPerToken: 55_000, promptTokens: 7_500))
        XCTAssertNil(PrefixCachePolicy.measuredExtraSeconds(
            prefillNsPerToken: 55_000, warmFloorNsPerToken: 55_000, promptTokens: 7_500))
    }

    /// Missing terms mean the miss cannot be priced, not that it was free.
    /// RED: default a missing floor to zero → the whole prefill is charged as "extra", which is
    /// the estimate's error in the other direction and just as wrong.
    func testMeasuredExtraSeconds_refusesOnAnyMissingTerm() {
        XCTAssertNil(PrefixCachePolicy.measuredExtraSeconds(
            prefillNsPerToken: nil, warmFloorNsPerToken: 55_000, promptTokens: 7_500))
        XCTAssertNil(PrefixCachePolicy.measuredExtraSeconds(
            prefillNsPerToken: 2_780_000, warmFloorNsPerToken: nil, promptTokens: 7_500))
        XCTAssertNil(PrefixCachePolicy.measuredExtraSeconds(
            prefillNsPerToken: 2_780_000, warmFloorNsPerToken: 55_000, promptTokens: nil))
        XCTAssertNil(PrefixCachePolicy.measuredExtraSeconds(
            prefillNsPerToken: 2_780_000, warmFloorNsPerToken: 55_000, promptTokens: 0))
    }

    /// Measured when we have it, estimated when we do not — never a blend, which would be
    /// neither and unreadable by the caller.
    /// RED: sum the two instead of preferring the measurement → a priced miss is double-charged.
    func testDiagnosisEstimatedSeconds_prefersTheMeasurementAndFallsBackWithoutIt() {
        let measured = PrefixCachePolicy.Diagnosis(
            cause: .modelReloaded, commonSegments: 0, previousSegments: 5,
            discardedTokens: 12_927, measuredExtraSeconds: 20.8)
        XCTAssertEqual(measured.estimatedSeconds, 20.8, accuracy: 0.001)

        let unmeasured = PrefixCachePolicy.Diagnosis(
            cause: .modelReloaded, commonSegments: 0, previousSegments: 5,
            discardedTokens: 12_927)
        XCTAssertEqual(unmeasured.estimatedSeconds, 5.81, accuracy: 0.3)
    }


    // MARK: - The server's own reuse count (Ollama `prompt_eval_cached_count`, 2026-09-13)

    /// The direct statement outranks the inference: a request the server says was mostly
    /// reused is not a miss even when the prefill RATE alone would have called it one.
    func testResolve_serverReportedReuse_outranksAColdPrefillRate() {
        let verdict = resolve(
            .reused(segments: 12),
            server: .init(
                modelLoadMs: Bench.warmLoadMs,
                prefillNsPerToken: Bench.coldPrefillNsPerToken,
                promptTokens: 12_927,
                cachedFraction: 413.0 / 475.0),
            floor: Bench.warmFloorNsPerToken, samples: 3, suspect: "bash judge")
        XCTAssertNil(verdict.diagnosis, "413 of 475 cached is a reuse, whatever the rate said")
        XCTAssertEqual(verdict, .reused(segments: 12))
    }

    /// Below the threshold the count decides nothing on its own — the tail of a long append is
    /// honestly uncached — and the rate branch rules as before.
    func testResolve_lowCachedCount_leavesTheRateBranchToDecide() {
        let cold = resolve(
            .reused(segments: 12),
            server: .init(
                modelLoadMs: Bench.warmLoadMs,
                prefillNsPerToken: Bench.coldPrefillNsPerToken,
                promptTokens: 12_927,
                cachedFraction: 4.0 / 163.0),
            floor: Bench.warmFloorNsPerToken, samples: 3, suspect: "bash judge")
        XCTAssertEqual(cold.diagnosis?.cause, .serverDroppedCache(suspect: "bash judge"))

        let quiet = resolve(.reused(segments: 12), server: .init(cachedFraction: 0))
        XCTAssertNil(quiet.diagnosis, "a low count with no rate evidence is not a miss")
    }

    /// A model load still wins: the count describes the prompt, the load describes the model.
    func testResolve_coldLoad_outranksAHighCachedCount() {
        let verdict = resolve(
            .reused(segments: 12),
            server: .init(modelLoadMs: Bench.coldLoadMs, cachedFraction: 0.96))
        XCTAssertEqual(verdict.diagnosis?.cause, .modelReloaded)
    }

    /// Measured bands on 2026-09-13: cold first requests reported 0 or 4/163 (0.025); warm
    /// native tool-loop turns reported 0.68-0.96. The threshold sits between them with room on
    /// either side, and errs toward silence like `minimumLoadMsForReload`.
    func testCachedFractionForReuse_sitsBetweenTheMeasuredBands() {
        XCTAssertGreaterThan(PrefixCachePolicy.cachedFractionForReuse, 4.0 / 163.0 * 4,
                             "a cold first request must not read as a reuse")
        XCTAssertLessThan(PrefixCachePolicy.cachedFractionForReuse, 0.68 * 0.9,
                          "the lowest measured warm turn must read as a reuse")
        XCTAssertEqual(PrefixCachePolicy.cachedFractionForReuse, 0.5)
    }

    func testResolve_exactlyTheThreshold_isAReuse() {
        let verdict = resolve(
            .reused(segments: 3),
            server: .init(
                prefillNsPerToken: Bench.coldPrefillNsPerToken, promptTokens: 12_927,
                cachedFraction: PrefixCachePolicy.cachedFractionForReuse),
            floor: Bench.warmFloorNsPerToken, samples: 3)
        XCTAssertNil(verdict.diagnosis)
    }

    func testResolve_naNCachedFraction_fallsThroughToTheRateBranch() {
        let verdict = resolve(
            .reused(segments: 3),
            server: .init(
                prefillNsPerToken: Bench.coldPrefillNsPerToken, promptTokens: 12_927,
                cachedFraction: .nan),
            floor: Bench.warmFloorNsPerToken, samples: 3)
        XCTAssertEqual(verdict.diagnosis?.cause, .serverDroppedCache(suspect: nil))
    }

    /// The report derives the fraction; the policy never divides.
    func testServerPrefillReport_cachedFraction_requiresBothCountsAndAPositivePrompt() {
        XCTAssertEqual(ServerPrefillReport(promptTokens: 475, cachedPromptTokens: 413).cachedFraction ?? 0,
                       413.0 / 475.0, accuracy: 1e-12)
        XCTAssertNil(ServerPrefillReport(promptTokens: 475).cachedFraction)
        XCTAssertNil(ServerPrefillReport(cachedPromptTokens: 10).cachedFraction)
        XCTAssertNil(ServerPrefillReport(promptTokens: 0, cachedPromptTokens: 0).cachedFraction)
        XCTAssertFalse(ServerPrefillReport(cachedPromptTokens: 0).isEmpty,
                       "a reported zero is a report — the server said it re-prefilled everything")
    }

    // MARK: - A COMPLETE cache account (Splash, 2026-11-30)

    /// What Splash's client hands the policy: the count, the prompt and the flag, all from one
    /// report — the only way production builds the signals.
    private func complete(prompt: Int, cached: Int) -> PrefixCachePolicy.ServerSignals {
        .init(report: ServerPrefillReport(
            promptTokens: prompt, cachedPromptTokens: cached, cacheAccountingIsComplete: true))
    }

    /// The same numbers from a server whose count is one signal among several (Ollama).
    private func incomplete(
        prompt: Int, cached: Int, prefillNs: Double? = nil, loadMs: Double? = nil
    ) -> PrefixCachePolicy.ServerSignals {
        .init(report: ServerPrefillReport(
            modelLoadMs: loadMs, prefillNs: prefillNs, promptTokens: prompt, cachedPromptTokens: cached))
    }

    private func stated(
        cached: Int?, prompt: Int?, previous: Int?, lostState: Bool? = nil
    ) -> PrefixCachePolicy.StatedReuse? {
        PrefixCachePolicy.statedReuse(
            cachedTokens: cached, promptTokens: prompt, previousPromptTokens: previous,
            lostState: lostState)
    }

    /// Splash's client with the server's own cache statement beside the count.
    private func complete(prompt: Int, cached: Int, lostState: Bool?) -> PrefixCachePolicy.ServerSignals {
        .init(report: ServerPrefillReport(
            promptTokens: prompt, cachedPromptTokens: cached, cacheAccountingIsComplete: true,
            cacheStatement: ServerCacheStatement(lostState: lostState, reuseEnd: "prefix_end")))
    }

    /// Measured on Splash 1.7.4, 2026-11-30, synthetic conversations (`cached / previous prompt`):
    /// warm continuations 320/343, 352/360, 5312/5323, 5312/5340; a recorded tool-loop
    /// continuation 640/344; a conversation the server did not hold 0, or only the leading
    /// blocks it shared with one still held — 320 of a 5323-token prompt. Cache block: 32 tokens.
    private enum SplashBench {
        static let lowestWarmShare = 320.0 / 343.0
        static let sharedHeadShare = 320.0 / 5323.0
        static let blockTokens = 32
    }

    /// The rule. A server that vouches for its count says how much of what the PREVIOUS request
    /// left it resumed from; under half is the drop, and its cost is the server's own count of
    /// what it read again. RED: judge the share of THIS prompt instead → a perfect hit after a
    /// long tool result reads as a drop.
    func testStatedReuse_cachedBelowHalfOfThePreviousPrompt_isADrop_costingWhatWasReRead() {
        XCTAssertEqual(stated(cached: 0, prompt: 12_040, previous: 12_000), .dropped(rereadTokens: 12_000))
        XCTAssertEqual(stated(cached: 3_000, prompt: 12_040, previous: 12_000), .dropped(rereadTokens: 9_000))
        XCTAssertEqual(stated(cached: 11_968, prompt: 12_040, previous: 12_000), .held)
    }

    /// `cached < 0.5 × previous` is a drop; `cached == 0.5 × previous` is not.
    func testStatedReuse_cachedExactlyHalfOfThePreviousPrompt_isAHold_theInequalityIsStrict() {
        XCTAssertEqual(stated(cached: 6_000, prompt: 12_040, previous: 12_000), .held)
        XCTAssertEqual(stated(cached: 5_999, prompt: 12_040, previous: 12_000), .dropped(rereadTokens: 6_001))
        XCTAssertEqual(stated(cached: 6_001, prompt: 12_040, previous: 12_000), .held)
    }

    /// The first request of a conversation has nothing to have resumed from.
    func testStatedReuse_noPreviousCount_isNoStatement() {
        XCTAssertNil(stated(cached: 0, prompt: 12_040, previous: nil))
    }

    /// A previous count of zero is no reference: half of nothing cannot be undershot, and a
    /// server that said "0 tokens" said nothing about a conversation.
    func testStatedReuse_previousCountZeroOrNegative_isNoStatement() {
        XCTAssertNil(stated(cached: 0, prompt: 12_040, previous: 0))
        XCTAssertNil(stated(cached: 0, prompt: 12_040, previous: -1))
    }

    /// A server that claims to have resumed from more than it was sent is not giving an account
    /// — no statement, rather than a hold the numbers do not support.
    func testStatedReuse_cachedAboveThePrompt_isMalformed_andNoStatement() {
        XCTAssertNil(stated(cached: 12_041, prompt: 12_040, previous: 12_000))
        XCTAssertNil(stated(cached: 99_999, prompt: 4_000, previous: 12_000))
        XCTAssertEqual(stated(cached: 12_040, prompt: 12_040, previous: 12_000), .held,
                       "the whole prompt cached is the boundary of well-formed, not past it")
    }

    func testStatedReuse_anyMissingOrDegenerateCount_isNoStatement() {
        XCTAssertNil(stated(cached: nil, prompt: 12_040, previous: 12_000))
        XCTAssertNil(stated(cached: 0, prompt: nil, previous: 12_000))
        XCTAssertNil(stated(cached: 0, prompt: 0, previous: 12_000))
        XCTAssertNil(stated(cached: -1, prompt: 12_040, previous: 12_000))
    }

    /// A strict PREFIX of the previous request is a full hit (`compare`), and then only its own
    /// prompt was there to resume. RED: measure against the previous prompt alone → every
    /// shorter request on an intact cache is a drop.
    func testStatedReuse_aShorterRequestThanThePrevious_isJudgedAgainstWhatItCouldResume() {
        XCTAssertEqual(stated(cached: 3_968, prompt: 4_000, previous: 12_000), .held)
        XCTAssertEqual(stated(cached: 1_000, prompt: 4_000, previous: 12_000), .dropped(rereadTokens: 3_000))
    }

    /// The recorded continuation: 640 cached against a 344-token previous prompt — the cache
    /// holds the generated reply too, so a hold can exceed its reference.
    func testStatedReuse_theRecordedContinuation_isAHold() {
        XCTAssertEqual(stated(cached: 640, prompt: 719, previous: 344), .held)
    }

    func testCachedShareOfPreviousPromptForReuse_sitsBetweenTheMeasuredSplashBands() {
        XCTAssertLessThan(PrefixCachePolicy.cachedShareOfPreviousPromptForReuse, SplashBench.lowestWarmShare * 0.9,
                          "the lowest measured warm continuation must read as a hold")
        XCTAssertGreaterThan(PrefixCachePolicy.cachedShareOfPreviousPromptForReuse, SplashBench.sharedHeadShare * 4,
                             "a conversation that kept only a shared head must read as a drop")
        XCTAssertEqual(PrefixCachePolicy.cachedShareOfPreviousPromptForReuse, 0.5)
        XCTAssertGreaterThan(PrefixCachePolicy.materialTokenThreshold, SplashBench.blockTokens - 1,
                             "a block's rounding alone must never reach a banner")
    }

    /// A hold is the intact prefix's own reuse; a drop is the server's, with the suspect as a lead.
    func testStatedReuseVerdict_holdIsAReuse_dropIsTheServersWithItsOwnCost() {
        XCTAssertEqual(
            PrefixCachePolicy.StatedReuse.held.verdict(reusing: 7, suspect: "bash judge"),
            .reused(segments: 7))
        XCTAssertEqual(
            PrefixCachePolicy.StatedReuse.dropped(rereadTokens: 9_000).verdict(reusing: 7, suspect: "bash judge"),
            .missed(.init(
                cause: .serverDroppedCache(suspect: "bash judge"),
                commonSegments: 0, previousSegments: 7, discardedTokens: 9_000)))
    }

    // MARK: resolve, complete account

    /// Splash reports no prefill window, so the rate branch never has a rate there: the count
    /// is the only evidence, and the server's client vouches for it. RED: leave
    /// `previousServerPromptTokens` unread → no Splash eviction is ever reported.
    func testResolve_completeAccount_cachedBelowHalfThePrevious_isTheServerDroppingTheCache() {
        let verdict = resolve(
            .reused(segments: 12), server: complete(prompt: 12_040, cached: 0), previous: 12_000,
            suspect: "bash judge", appended: 40)
        XCTAssertEqual(verdict.diagnosis?.cause, .serverDroppedCache(suspect: "bash judge"))
        XCTAssertEqual(verdict.diagnosis?.discardedTokens, 12_000,
                       "the server's count of what it re-read — not the 12927-token estimate of the whole request")
        XCTAssertEqual(verdict.diagnosis?.previousSegments, 12)
        XCTAssertEqual(verdict.diagnosis?.commonSegments, 0)
    }

    /// The case a share of THIS prompt gets wrong: a long tool result appended to an intact
    /// cache. 992 of 13000 is 8 % of the prompt and 99 % of what was there to resume.
    func testResolve_completeAccount_longAppendOnAnIntactCache_isNotAMiss() {
        let verdict = resolve(
            .reused(segments: 4), server: complete(prompt: 13_000, cached: 992), previous: 1_000,
            appended: 12_000)
        XCTAssertNil(verdict.diagnosis)
        XCTAssertEqual(verdict, .reused(segments: 4))
    }

    /// …and when the cache WAS lost under a long append, the miss is reported at what was lost
    /// — the previous prompt — not at the appended tail, which no cache could have held.
    func testResolve_completeAccount_longAppendWithTheCacheGone_costsOnlyWhatWasThere() {
        let verdict = resolve(
            .reused(segments: 4), server: complete(prompt: 18_000, cached: 0), previous: 6_000,
            appended: 12_000)
        XCTAssertEqual(verdict.diagnosis?.cause, .serverDroppedCache(suspect: nil))
        XCTAssertEqual(verdict.diagnosis?.discardedTokens, 6_000)
    }

    /// The first request of a step — and the first after any deliberate reset, where the ledger
    /// hands no previous count — is never a miss, whatever the count says.
    func testResolve_completeAccount_noPreviousRequest_isNeverAMiss() {
        XCTAssertNil(resolve(.reused(segments: 3), server: complete(prompt: 12_040, cached: 0), previous: nil).diagnosis)
        XCTAssertEqual(
            resolve(.firstRequestForOwner, server: complete(prompt: 12_040, cached: 0), previous: 12_000),
            .firstRequestForOwner, "a fresh conversation is never judged")
    }

    func testResolve_completeAccount_previousCountZero_isNeverAMiss() {
        XCTAssertNil(resolve(.reused(segments: 3), server: complete(prompt: 12_040, cached: 0), previous: 0).diagnosis)
    }

    /// `cached == 0.5 × previous` is NOT a miss; one token under is.
    func testResolve_completeAccount_cachedExactlyHalfThePrevious_isNotAMiss_oneUnderIs() {
        XCTAssertNil(resolve(.reused(segments: 3), server: complete(prompt: 10_040, cached: 5_000), previous: 10_000).diagnosis)
        XCTAssertEqual(
            resolve(.reused(segments: 3), server: complete(prompt: 10_040, cached: 4_999), previous: 10_000)
                .diagnosis?.cause,
            .serverDroppedCache(suspect: nil))
    }

    /// A malformed report — more cached than prompt — is never a miss.
    func testResolve_completeAccount_cachedAboveThePrompt_isNeverAMiss() {
        XCTAssertNil(resolve(.reused(segments: 3), server: complete(prompt: 4_000, cached: 4_100), previous: 12_000).diagnosis)
    }

    /// The flag, not the shape: the same low count against the same previous prompt from a
    /// server that does NOT vouch for it changes nothing on any branch — the previous count is
    /// read for a complete account alone. RED: drop the `cacheAccountingIsComplete` condition →
    /// every Ollama turn whose count dips below half reports a miss.
    func testResolve_incompleteAccount_thePreviousCountChangesNothing() {
        let signals: [PrefixCachePolicy.ServerSignals] = [
            incomplete(prompt: 12_040, cached: 0),
            incomplete(prompt: 12_960, cached: 0, prefillNs: Bench.warmFloorNsPerToken * 12_960),
            incomplete(prompt: 12_927, cached: 4, prefillNs: Bench.coldPrefillNsPerToken * 12_927),
            incomplete(prompt: 12_927, cached: 0, loadMs: Bench.coldLoadMs),
        ]
        for server in signals {
            XCTAssertEqual(
                resolve(.reused(segments: 12), server: server, previous: 12_000,
                        floor: Bench.warmFloorNsPerToken, samples: 3, suspect: "judge"),
                resolve(.reused(segments: 12), server: server, previous: nil,
                        floor: Bench.warmFloorNsPerToken, samples: 3, suspect: "judge"),
                "\(server)")
        }
        XCTAssertNil(
            resolve(.reused(segments: 12), server: incomplete(prompt: 12_040, cached: 0), previous: 12_000).diagnosis,
            "a low count alone from an incomplete account is still not a miss")
    }

    /// What we did ourselves dominates, and a reload is the more specific cause of the same empty
    /// cache — on either evidence channel.
    func testResolve_completeAccount_aStructuralMissOrAReloadStillOutranksTheStatedDrop() {
        let structural = PrefixCachePolicy.Verdict.missed(.init(
            cause: .conversationRewritten(atSegment: 2),
            commonSegments: 2, previousSegments: 9, discardedTokens: 8000))
        XCTAssertEqual(
            resolve(structural, server: complete(prompt: 12_040, cached: 0), previous: 12_000), structural)

        let loaded = PrefixCachePolicy.ServerSignals(report: ServerPrefillReport(
            modelLoadMs: Bench.coldLoadMs, promptTokens: 12_040, cachedPromptTokens: 0,
            cacheAccountingIsComplete: true))
        XCTAssertEqual(
            resolve(.reused(segments: 3), server: loaded, previous: 12_000).diagnosis?.cause, .modelReloaded)
        XCTAssertEqual(
            PrefixCachePolicy.resolve(
                structural: .reused(segments: 3), server: complete(prompt: 12_040, cached: 0),
                previousServerPromptTokens: 12_000, locallyReloaded: true,
                warmFloorNsPerToken: nil, warmFloorPromptTokens: nil, floorSampleCount: 0,
                suspect: nil, totalPromptTokens: 12_927, appendedTokens: 40).diagnosis?.cause,
            .modelReloaded)
    }

    // MARK: The server's own statement of a loss (`lost_state`)

    /// The server SAYS it lost reuse it had: a drop, even where the share threshold would call
    /// the count a hold — the statement outranks the inference.
    ///
    /// RED: drop the `lostState == true` branch from `statedReuse` → 7000 of 12000 is above half,
    /// `.held`, and this fails.
    func testStatedReuse_aStatedLoss_isADrop_whateverTheShare() {
        XCTAssertEqual(
            stated(cached: 7_000, prompt: 12_040, previous: 12_000, lostState: true),
            .dropped(rereadTokens: 5_000))
        XCTAssertEqual(
            stated(cached: 0, prompt: 12_040, previous: 12_000, lostState: true),
            .dropped(rereadTokens: 12_000))
    }

    /// `false` is not a statement that the prefix was reused (evicted KV ends the match as
    /// `prefix_end` with `lost_state` false), so the threshold still decides — both ways.
    func testStatedReuse_noStatedLoss_leavesTheThresholdToDecide() {
        XCTAssertEqual(stated(cached: 0, prompt: 12_040, previous: 12_000, lostState: false),
                       .dropped(rereadTokens: 12_000))
        XCTAssertEqual(stated(cached: 11_968, prompt: 12_040, previous: 12_000, lostState: false), .held)
        XCTAssertEqual(stated(cached: 11_968, prompt: 12_040, previous: 12_000, lostState: nil), .held)
    }

    /// A stated loss that re-read nothing of what could be resumed is no drop.
    func testStatedReuse_aStatedLossThatCostNothing_isAHold() {
        XCTAssertEqual(stated(cached: 12_000, prompt: 12_040, previous: 12_000, lostState: true), .held)
    }

    /// The statement does not lift the guards: no previous count, or a malformed one, is still
    /// no statement at all.
    func testStatedReuse_aStatedLoss_withoutAPreviousCount_isNoStatement() {
        XCTAssertNil(stated(cached: 0, prompt: 12_040, previous: nil, lostState: true))
        XCTAssertNil(stated(cached: 13_000, prompt: 12_040, previous: 12_000, lostState: true))
    }

    /// Through `resolve`: the report's statement reaches the verdict, costed at what was re-read.
    ///
    /// RED: build `ServerSignals` without `cacheLostState` → the 0.58 share reads as a hold and
    /// no miss is reported.
    func testResolve_completeAccount_aStatedLoss_isTheServerDroppingTheCache() {
        let verdict = resolve(
            .reused(segments: 12), server: complete(prompt: 12_040, cached: 7_000, lostState: true),
            previous: 12_000, suspect: "bash judge", appended: 40)
        XCTAssertEqual(verdict.diagnosis?.cause, .serverDroppedCache(suspect: "bash judge"))
        XCTAssertEqual(verdict.diagnosis?.discardedTokens, 5_000)
        XCTAssertNil(
            resolve(.reused(segments: 12), server: complete(prompt: 12_040, cached: 7_000, lostState: false),
                    previous: 12_000).diagnosis,
            "without the statement the same count is above the threshold — a hold")
    }

    /// An INCOMPLETE account's statement is not read: the branch belongs to a server whose client
    /// vouches for its count.
    func testResolve_incompleteAccount_aStatedLossChangesNothing() {
        let server = PrefixCachePolicy.ServerSignals(report: ServerPrefillReport(
            promptTokens: 12_040, cachedPromptTokens: 7_000,
            cacheStatement: ServerCacheStatement(lostState: true, reuseEnd: nil)))
        XCTAssertNil(resolve(.reused(segments: 12), server: server, previous: 12_000).diagnosis)
    }

    /// The wire to the policy: the step loop hands the report's count and flag through. RED:
    /// build the signals without either → the fields are set by Splash's client and read by nobody.
    func testServerSignals_carryTheReportsCountAndAccountingFlag() {
        let report = ServerPrefillReport(promptTokens: 344, cachedPromptTokens: 0, cacheAccountingIsComplete: true)
        let signals = PrefixCachePolicy.ServerSignals(report: report)
        XCTAssertTrue(signals.cacheAccountingIsComplete)
        XCTAssertEqual(signals.cachedPromptTokens, 0)
        XCTAssertEqual(signals.promptTokens, 344)
        XCTAssertEqual(signals.cachedFraction, 0)
        XCTAssertFalse(PrefixCachePolicy.ServerSignals(report: ServerPrefillReport(
            promptTokens: 344, cachedPromptTokens: 0)).cacheAccountingIsComplete)
        XCTAssertEqual(
            PrefixCachePolicy.ServerSignals(report: ServerPrefillReport(
                promptTokens: 344, cachedPromptTokens: 0, cacheAccountingIsComplete: true,
                cacheStatement: ServerCacheStatement(lostState: true, reuseEnd: "prefix_end"))).cacheLostState,
            true)
        let none = PrefixCachePolicy.ServerSignals(report: nil)
        XCTAssertNil(none.cacheLostState)
        XCTAssertFalse(none.cacheAccountingIsComplete)
        XCTAssertNil(none.cachedFraction)
        XCTAssertNil(none.cachedPromptTokens)
    }
}
