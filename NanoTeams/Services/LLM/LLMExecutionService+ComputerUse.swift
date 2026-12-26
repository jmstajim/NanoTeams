import AppKit
import CoreGraphics
import Foundation

// MARK: - Environment

/// Everything the computer-use finalizer touches outside its own decisions: the four OS surfaces,
/// this process's identity, and the settle delay.
///
/// Bundled rather than threaded as five parameters because the call graph passes them through six
/// functions, and because `.system` is then the single place the live adapters are named — the same
/// discipline `ClipboardCaptureEnvironment` applies one layer down.
///
/// **The default is `.inert`, not `.system`.** Seam defaults resolve INWARD, and nowhere in this
/// codebase does that matter more: the live adapter clicks, scrolls and types at whatever is under
/// the developer's cursor, so a test that constructed the service without naming an environment and
/// then drove a click would operate the developer's machine. Production names `.system` exactly
/// once, at `NTMSOrchestrator.init`.
nonisolated struct ComputerUseEnvironment: Sendable {
    let input: any InputControlling
    let screen: any ScreenCapturing
    let ax: any AXElementCollecting
    let frontmost: any FrontmostApplicationProviding
    /// This process's bundle id, so "don't capture / enumerate ourselves" is a decision rather than
    /// a hidden `Bundle.main` read.
    let ownBundleIdentifier: String?
    /// How long to wait for window ordering to settle after raising the target app. Zero in tests:
    /// the wait is real wall-clock time, and what the tests assert is the cancellation check on
    /// either side of it, not its duration.
    let activationSettleMilliseconds: Int

    static let system = ComputerUseEnvironment(
        input: SystemInputControl(),
        screen: SystemScreenCapture(),
        ax: SystemAXElementCollector(),
        frontmost: SystemFrontmostApplicationProvider(),
        ownBundleIdentifier: Bundle.main.bundleIdentifier,
        activationSettleMilliseconds: ComputerUseConstants.activationSettleMilliseconds)

    static let inert = ComputerUseEnvironment(
        input: InertInputControl(),
        screen: InertScreenCapture(),
        ax: InertAXElementCollector(),
        frontmost: NoFrontmostApplicationProvider(),
        ownBundleIdentifier: nil,
        activationSettleMilliseconds: 0)
}

// MARK: - Computer-use finalizer

/// Deferred finalizer for `.computerUse` signals. The handler only validated args + emitted
/// the signal; the real OS work runs here because a detached `ToolHandler` has no reference
/// back to `LLMExecutionService` and thus can't reach the per-step last-capture metadata it
/// needs to convert image-pixels → global points. Mirrors the `.visionAnalysis` pattern.
extension LLMExecutionService {

    /// The one place the Accessibility denial is worded (wave 32 — the former
    /// `InputControlError.accessibilityDenied` copy was a dead duplicate that no code path
    /// could throw).
    ///
    /// Its ONE consumer is `makeErrorEnvelope(code: .computerUseDenied)` below, so this is
    /// MODEL-read text: it names the missing capability and a recourse the model can act on,
    /// never a Settings pane it cannot open. The human is served separately and better — the
    /// call site invokes `requestAccessibilityIfNeeded()`, which raises the OS's own prompt.
    /// Accessibility is a DIFFERENT grant from Screen Recording, and conflating them would
    /// send the model down the wrong path — pinned by
    /// `ScreenInputHotkeyTests.testAccessibilityDenied_namesTheAccessibilityPane`.
    nonisolated static let accessibilityDeniedMessage =
        "NanoTeams does not have macOS Accessibility permission, so mouse and keyboard actions "
            + "are silently dropped by the OS. Only the supervisor can grant it, and they have been "
            + "prompted. Do not retry input actions in this step; screen_capture uses a different "
            + "permission and is unaffected."

    @discardableResult
    func appendComputerUseResult(
        result: ToolExecutionResult,
        toolCallID: UUID,
        stepID: String,
        taskID: Int,
        allowedToolNames: Set<String>,
        client: any LLMClient,
        config: LLMConfig,
        networkLogger: NetworkLogger?,
        conversationMessages: inout [ChatMessage],
        tracker: ToolCallTracker?
    ) async -> Bool {
        guard case .computerUse(let action) = result.signal else { return false }
        let started = ContinuousClock.now
        let key = TaskStepKey(taskID: taskID, stepID: stepID)

        // Input synthesis (click / type / key / scroll) needs Accessibility ("control your
        // computer") — the CGEvents are SILENTLY DROPPED by the OS on an untrusted process.
        // Without this guard the finalizer returned a success envelope for a no-op, so the model
        // saw "done", re-captured, saw nothing changed, and looped. `screen_capture` uses Screen
        // Recording (checked in ScreenCaptureService) — not this permission.
        if requiresAccessibility(action), !computerUse.input.hasAccessibility() {
            computerUse.input.requestAccessibilityIfNeeded()   // opens System Settings prompt (once)
            await finalizeToolResult(
                envelope: makeErrorEnvelope(code: .computerUseDenied,
                                            message: Self.accessibilityDeniedMessage),
                isError: true, result: result, toolCallID: toolCallID,
                stepID: stepID, taskID: taskID, conversationMessages: &conversationMessages,
                tracker: tracker, durationMS: (ContinuousClock.now - started).milliseconds)
            return true
        }

        switch action {
        case .capture(let target, let windowTitle):
            return await runCapture(
                target: target, windowTitle: windowTitle, key: key, allowedToolNames: allowedToolNames,
                client: client, config: config, networkLogger: networkLogger,
                result: result, toolCallID: toolCallID, stepID: stepID, taskID: taskID,
                started: started, conversationMessages: &conversationMessages, tracker: tracker)

        case .click(let x, let y, let button, let double, let target):
            // Right-clicks skip the miss warning: opening a context menu on empty background
            // is a legitimate dead-space click.
            return await runPointerAction(
                x: x, y: y, target: target, key: key, warnOnMiss: button != "right",
                perform: { [computerUse] point in
                    computerUse.input.click(globalPoint: point, button: button == "right" ? .right : .left, double: double)
                    return "Clicked at image (\(x), \(y))."
                },
                result: result, toolCallID: toolCallID, stepID: stepID, taskID: taskID,
                started: started, conversationMessages: &conversationMessages, tracker: tracker)

        case .scroll(let x, let y, let dx, let dy, let target):
            // Scroll keeps the element echo but never warns: scrolling legitimately targets
            // areas outside every advertised element (scroll containers aren't actionable).
            return await runPointerAction(
                x: x, y: y, target: target, key: key, warnOnMiss: false,
                perform: { [computerUse] point in
                    computerUse.input.scroll(globalPoint: point, dx: dx, dy: dy)
                    return "Scrolled (\(dx), \(dy)) at image (\(x), \(y))."
                },
                result: result, toolCallID: toolCallID, stepID: stepID, taskID: taskID,
                started: started, conversationMessages: &conversationMessages, tracker: tracker)

        case .typeText(let text, let target):
            return await runTypeTextAction(
                text: text, target: target, key: key,
                result: result, toolCallID: toolCallID, stepID: stepID, taskID: taskID,
                started: started, conversationMessages: &conversationMessages, tracker: tracker)

        case .pressKey(let keys, let target):
            return await runPressKeyAction(
                keys: keys, target: target, key: key,
                result: result, toolCallID: toolCallID, stepID: stepID, taskID: taskID,
                started: started, conversationMessages: &conversationMessages, tracker: tracker)
        }
    }

    private func runTypeTextAction(
        text: String,
        target: String?,
        key: TaskStepKey,
        result: ToolExecutionResult,
        toolCallID: UUID,
        stepID: String,
        taskID: Int,
        started: ContinuousClock.Instant,
        conversationMessages: inout [ChatMessage],
        tracker: ToolCallTracker?
    ) async -> Bool {
        guard await activateTargetAndSettle(target: target) else {
            appendCancelledToolMessage(for: result, to: &conversationMessages)
            return true
        }
        computerUse.input.typeText(text)
        executionStates[key]?.computerUseActionsSinceCapture += 1
        await finalizeToolResult(
            envelope: makeSuccessEnvelope(data: ["status": "ok", "action": "type"]),
            isError: false, result: result, toolCallID: toolCallID,
            stepID: stepID, taskID: taskID, conversationMessages: &conversationMessages,
            tracker: tracker, durationMS: (ContinuousClock.now - started).milliseconds)
        return false
    }

    private func runPressKeyAction(
        keys: String,
        target: String?,
        key: TaskStepKey,
        result: ToolExecutionResult,
        toolCallID: UUID,
        stepID: String,
        taskID: Int,
        started: ContinuousClock.Instant,
        conversationMessages: inout [ChatMessage],
        tracker: ToolCallTracker?
    ) async -> Bool {
        guard await activateTargetAndSettle(target: target) else {
            appendCancelledToolMessage(for: result, to: &conversationMessages)
            return true
        }
        do {
            try computerUse.input.pressKeys(keys)
            executionStates[key]?.computerUseActionsSinceCapture += 1
            await finalizeToolResult(
                envelope: makeSuccessEnvelope(data: ["status": "ok", "action": "key", "keys": keys]),
                isError: false, result: result, toolCallID: toolCallID,
                stepID: stepID, taskID: taskID, conversationMessages: &conversationMessages,
                tracker: tracker, durationMS: (ContinuousClock.now - started).milliseconds)
            return false
        } catch {
            await finalizeToolResult(
                envelope: makeErrorEnvelope(code: .invalidArgs, message: errorText(error)),
                isError: true, result: result, toolCallID: toolCallID,
                stepID: stepID, taskID: taskID, conversationMessages: &conversationMessages,
                tracker: tracker, durationMS: (ContinuousClock.now - started).milliseconds)
            return true
        }
    }

    /// True for actions that synthesize input events (need Accessibility). `capture` does not.
    private func requiresAccessibility(_ action: ComputerUseAction) -> Bool {
        if case .capture = action { return false }
        return true
    }

    // MARK: - Main-model vision capability (auto-detected)

    /// Auto-detected replacement for the removed "Main model supports vision"
    /// Settings toggle. Undeterminable probes resolve to `false` — the safe
    /// direction is the vision-model fallback (a described screenshot) rather
    /// than feeding an image to a model that may not parse it.
    ///
    /// A definitive verdict is memoized for the service's lifetime; an undeterminable one
    /// is NOT (a transport blip must not pin "no vision" forever) but is latched per step,
    /// because this is consulted once per `screen_capture` and once per `analyze_image` and
    /// the probe carries a 5s timeout. Against an endpoint that reports no capability
    /// metadata the answer is `nil` by construction, so without the latch every screenshot
    /// of an agent loop pays that timeout. Exactly the split `warnIfContextBudgetExceeded`
    /// arrived at for `modelContextLength`, whose first cut cached the failure for the
    /// lifetime and left the net permanently unarmed.
    ///
    /// `stepKey` has no default: both production call sites have one, and a caller that
    /// omits it silently loses the bound — the shape wave 28 found in `taskElapsedSeconds`.
    /// Tests with no step pass `nil` explicitly, which is the honest answer for them.
    /// Memoized definitive vision verdict for `config`, or `nil` when not yet cached.
    ///
    /// - For a server-chosen provider (Splash), reads the server's noted `ServedModel.vision` when
    ///   `config.allowsServedModelFallback` is `true` (matching `SplashClient.modelSupportsVision`
    ///   and auto-selection of blank/stale names) or when `modelName` is blank or a known alias.
    /// - For named-model providers (LM Studio / Ollama), falls back to `ChatModelEnsurer.sameModel`
    ///   (trimmed, case-insensitive) on entries for the same normalized server URL, matching
    ///   `StoreConfiguration.modelSupportsVision(for:)` and `isSameVisionEndpoint(_:as:)`.
    func cachedMainModelSeesImages(config: LLMConfig) -> Bool? {
        let normalizedBase = config.baseURLString.normalizedBaseURL
        let prefix = "\(normalizedBase)|"
        if let cached = mainModelVisionCache[prefix + config.modelName] {
            return cached
        }
        let trimmedModel = config.modelName.trimmingCharacters(in: .whitespacesAndNewlines)
        if config.provider.modelChosenByServer {
            if let served = notedServedModels[normalizedBase],
               let vision = served.vision,
               config.allowsServedModelFallback
               || trimmedModel.isEmpty
               || served.answers(to: config.modelName)
            {
                return vision
            }
            return nil
        }
        guard !trimmedModel.isEmpty else { return nil }
        let prefixLength = prefix.count
        for (entryKey, verdict) in mainModelVisionCache where entryKey.hasPrefix(prefix) {
            if ChatModelEnsurer.sameModel(String(entryKey.dropFirst(prefixLength)), trimmedModel) {
                return verdict
            }
        }
        return nil
    }

    func mainModelSeesImages(
        config: LLMConfig, client: any LLMClient, stepKey: TaskStepKey?
    ) async -> Bool {
        // `.normalizedBaseURL` rather than the raw string: it is the house SSOT for this
        // exact question (Keychain account, model-list cache, ensurer census all delegate
        // to it), and a trailing slash or a capitalized host would otherwise mint a second
        // cache entry and a second probe for one server.
        let key = "\(config.baseURLString.normalizedBaseURL)|\(config.modelName)"
        if let cached = cachedMainModelSeesImages(config: config) { return cached }
        if let stepKey, executionStates[stepKey]?.probedVisionKeys.contains(key) == true {
            return false
        }
        if let stepKey { executionStates[stepKey]?.probedVisionKeys.insert(key) }
        guard let verdict = await client.modelSupportsVision(config: config) else { return false }
        mainModelVisionCache[key] = verdict
        onModelVisionObserved?(config, verdict)
        return verdict
    }

    // MARK: - Capture

    /// Prompt for the vision-model fallback. The agent aims clicks with the
    /// `ax_elements` list (precise coordinates); the description supplies the
    /// visual context the text-only main model can't see.
    private static let captureDescriptionPrompt = """
    Describe this screenshot for an agent that operates the app without seeing it: \
    overall layout, key controls and their visible states, and any readable text. \
    The agent aims clicks with a separate element list, so describe content — do not \
    estimate coordinates. Be concise.
    """

    private func runCapture(
        target: String, windowTitle: String?, key: TaskStepKey, allowedToolNames: Set<String>,
        client: any LLMClient, config: LLMConfig, networkLogger: NetworkLogger?,
        result: ToolExecutionResult, toolCallID: UUID, stepID: String, taskID: Int,
        started: ContinuousClock.Instant = .now,
        conversationMessages: inout [ChatMessage], tracker: ToolCallTracker?
    ) async -> Bool {
        let ownBundle = computerUse.ownBundleIdentifier ?? ""
        let captured: CapturedScreen
        do {
            captured = try await computerUse.screen.capture(
                targetSpec: target, windowTitle: windowTitle, ownBundleID: ownBundle)
        } catch is CancellationError {
            appendCancelledToolMessage(for: result, to: &conversationMessages)
            return true
        } catch {
            await finalizeToolResult(
                envelope: makeErrorEnvelope(code: .commandFailed, message: errorText(error)),
                isError: true, result: result, toolCallID: toolCallID,
                stepID: stepID, taskID: taskID, conversationMessages: &conversationMessages,
                tracker: tracker, durationMS: (ContinuousClock.now - started).milliseconds)
            return true
        }

        // Per-RUN count (survives step/pause boundaries) so the first-capture privacy prompt
        // fires once per run, not once per role. Counts a capture that was actually taken —
        // independent of whether it's ultimately delivered to the model below.
        computerUseCaptureCountByTask[key.taskID, default: 0] += 1

        let collection = await axElements(for: captured, ownBundle: ownBundle)
        return await deliverCapture(
            captured: captured, collection: collection, target: target, key: key,
            allowedToolNames: allowedToolNames,
            client: client, config: config, networkLogger: networkLogger,
            result: result, toolCallID: toolCallID, stepID: stepID, taskID: taskID,
            started: started, conversationMessages: &conversationMessages, tracker: tracker)
    }

    /// Everything that happens to a screenshot AFTER the OS has produced it: compose the
    /// envelope, decide which channel carries the pixels, and commit the click-coordinate state.
    ///
    /// Split from `runCapture` because those are two different jobs with two different
    /// dependencies — the half above needs Screen Recording and a live accessibility tree, this
    /// half needs only the values they returned. It is also where every decision that can be
    /// *wrong* lives: which warnings the model is told about, whether it gets an image or a
    /// description, and whether clicks start resolving against this capture or keep resolving
    /// against the last one the model actually saw.
    ///
    /// `internal`, not `private`: driven directly by `ComputerUseCaptureDeliveryTests`, since
    /// producing a real `CapturedScreen` means taking a real screenshot.
    @discardableResult
    func deliverCapture(
        captured: CapturedScreen, collection: AXCollectionResult, target: String, key: TaskStepKey,
        allowedToolNames: Set<String>,
        client: any LLMClient, config: LLMConfig, networkLogger: NetworkLogger?,
        result: ToolExecutionResult, toolCallID: UUID, stepID: String, taskID: Int,
        started: ContinuousClock.Instant = .now,
        conversationMessages: inout [ChatMessage], tracker: ToolCallTracker?
    ) async -> Bool {
        let elements = collection.elements
        // Commit the click-coordinate state (capture geometry + its element list + reset
        // staleness) ATOMICALLY, guarded by liveness, and ONLY on the paths that actually
        // DELIVER this capture to the model. Two reasons: (1) the async `axElements` await
        // opens a teardown window — an orphaned resume after Pause/supersede must NOT poison a
        // fresh execution's state under the same TaskStepKey (the `isExecutionLive` write
        // barrier); (2) if delivery fails (no Vision model, Vision error), the model never sees
        // this capture, so clicks must keep resolving against the PREVIOUS one the model DID see
        // — committing here would re-point geometry at a screenshot it never received.
        let commitCaptureState: () -> Void = { [weak self] in
            guard let self, self.isExecutionLive(stepID: stepID, taskID: taskID) else { return }
            self.executionStates[key]?.lastComputerUseCapture = captured
            self.executionStates[key]?.lastComputerUseElements = elements
            self.executionStates[key]?.computerUseActionsSinceCapture = 0
        }
        // Surface "no elements because Accessibility isn't granted" as a warning so the model
        // isn't left with a silently blank element list (→ blind typing / loops).
        var warnings = collection.warnings
        if let note = AccessibilityInspector.emptyElementsNote(
            hasAccessibility: computerUse.input.hasAccessibility(), elementCount: elements.count) {
            warnings.append(note)
        }
        // Window resolution now falls back to a window-TITLE match (so `target:"LinkedIn"` finds
        // the Safari tab showing it). The hazard: `target:"Notes"` when Notes isn't running can
        // title-match an unrelated window (a Safari tab "Release Notes"). Signal it so the model
        // doesn't silently operate the wrong app — mirrors windowRank's app-vs-title tiering.
        if let note = ScreenCaptureService.titleOnlyMatchNote(requestedTarget: target, captured: captured) {
            warnings.append(note)
        }
        let meta = ToolResultMeta(
            truncated: elements.count < collection.totalAfterDedup, warnings: warnings)
        let envelope = makeSuccessEnvelope(
            data: CaptureEnvelope(captured: captured, elements: elements),
            meta: meta)

        // Route the pixels by the MAIN model's (auto-detected) vision capability:
        // vision-capable → the image itself goes into the chat; text-only → the
        // configured Vision model describes it (same engine as `analyze_image`)
        // and the description rides inside `screen_capture`'s own `.tool` envelope.
        // Clicks aim with `ax_elements` either way, so the description path stays fully operable.
        if await mainModelSeesImages(config: config, client: client, stepKey: key) {
            commitCaptureState()
            await appendImageToMainChat(
                envelope: envelope,
                imageBase64: captured.pngBase64, imageMime: "image/png",
                pixelWidth: captured.pixelWidth, pixelHeight: captured.pixelHeight,
                userCaption: "[Screenshot for tool_call \(result.providerID ?? "")] Coordinates are in image pixels; act on what you see here. This capture replaces earlier ones — coordinates from previous screenshots are no longer valid.",
                result: result, toolCallID: toolCallID, stepID: stepID, taskID: taskID,
                conversationMessages: &conversationMessages, tracker: tracker,
                durationMS: (ContinuousClock.now - started).milliseconds)
            return false
        }

        guard let visionConfig = delegate?.visionLLMConfig else {
            await finalizeToolResult(
                envelope: makeErrorEnvelope(code: .computerUseDenied,
                                            message: "The main model cannot see images and no Vision model is configured, "
                                                + "so this screenshot cannot be delivered. Do not re-capture — the result "
                                                + "will be identical. Work from the ax_elements list"
                                                + "\(Self.visionEscalationClause(allowedToolNames: allowedToolNames))."),
                isError: true, result: result, toolCallID: toolCallID,
                stepID: stepID, taskID: taskID, conversationMessages: &conversationMessages,
                tracker: tracker, durationMS: (ContinuousClock.now - started).milliseconds)
            return true
        }

        let description: String
        do {
            let resolvedVisionConfig = try await resolvingServedModel(visionConfig, client: client)
            // Same interleaver as the `analyze_image` path — see the note there.
            await noteInterleavingCall(label: "vision", config: resolvedVisionConfig)
            description = try await VisionAnalysisService.analyze(
                prompt: Self.captureDescriptionPrompt,
                imageBase64: captured.pngBase64,
                mimeType: "image/png",
                config: resolvedVisionConfig,
                client: client,
                logger: networkLogger)
        } catch is CancellationError {
            appendCancelledToolMessage(for: result, to: &conversationMessages)
            return true
        } catch {
            await finalizeToolResult(
                envelope: makeErrorEnvelope(code: .commandFailed,
                                            message: "Screenshot captured, but the Vision model failed to describe it: \(errorText(error))"),
                isError: true, result: result, toolCallID: toolCallID,
                stepID: stepID, taskID: taskID, conversationMessages: &conversationMessages,
                tracker: tracker, durationMS: (ContinuousClock.now - started).milliseconds)
            return true
        }

        // Embed the text-only vision description inside `screen_capture`'s own `.tool` envelope
        // BEFORE `finalizeToolResult` (Playbook R3.8.3 / P1.1) instead of appending a standalone
        // `.user` turn that breaks prefix-cache continuity on native wires.
        let descriptionTurn = "[Screenshot description via vision model — coordinates come from ax_elements, "
            + "not this text] \(description)"
        let describedEnvelope = makeSuccessEnvelope(
            data: CaptureEnvelope(captured: captured, elements: elements, description: descriptionTurn),
            meta: meta)
        commitCaptureState()
        await finalizeToolResult(
            envelope: describedEnvelope, isError: false, result: result, toolCallID: toolCallID,
            stepID: stepID, taskID: taskID, conversationMessages: &conversationMessages,
            tracker: tracker, durationMS: (ContinuousClock.now - started).milliseconds)
        // `.screenDescription` rather than a system-notice context: this is the only record of
        // what the model was actually shown, so it renders as a full bubble in the human feed.
        await appendLLMMessage(stepID: stepID, taskID: taskID, role: .user, content: descriptionTurn,
                               sourceContext: .screenDescription)
        return false
    }

    /// AX element list for the captured target. Window captures use the window's app;
    /// whole-screen captures fall back to the frontmost non-NanoTeams app. The collection
    /// (synchronous AX IPC + web-content settle/retry) runs off the main actor — see
    /// `AccessibilityInspector.collectElements`.
    func axElements(for captured: CapturedScreen, ownBundle: String) async -> AXCollectionResult {
        var pid = captured.pid
        if pid == nil {
            if let front = computerUse.frontmost.frontmostApplication(), front.bundleIdentifier != ownBundle {
                pid = front.processIdentifier
            }
        }
        guard let pid else { return .empty }
        return await computerUse.ax.collectElements(AXCollectionRequest(
            pid: pid,
            regionOriginX: captured.originX, regionOriginY: captured.originY,
            regionWidthPt: captured.regionWidthPt, regionHeightPt: captured.regionHeightPt,
            pixelWidth: captured.pixelWidth, pixelHeight: captured.pixelHeight,
            matchWindowToRegion: captured.targetKind == "window"))
    }

    // MARK: - Pointer actions (click / scroll)

    // `internal`, not `private`: the `#if DEBUG` seam that drives this with an injected
    // `perform` lives in `+TestHelpers.swift`, and Swift's `private` is file-scoped.
    @discardableResult
    func runPointerAction(
        x: Int, y: Int, target: String?, key: TaskStepKey, warnOnMiss: Bool,
        perform: (CGPoint) -> String,
        result: ToolExecutionResult, toolCallID: UUID, stepID: String, taskID: Int,
        started: ContinuousClock.Instant = .now,
        conversationMessages: inout [ChatMessage], tracker: ToolCallTracker?
    ) async -> Bool {
        guard let captured = executionStates[key]?.lastComputerUseCapture else {
            await finalizeToolResult(
                envelope: makeErrorEnvelope(code: .computerUseDenied,
                                            message: "No screenshot yet — call screen_capture before clicking or scrolling."),
                isError: true, result: result, toolCallID: toolCallID,
                stepID: stepID, taskID: taskID, conversationMessages: &conversationMessages,
                tracker: tracker, durationMS: (ContinuousClock.now - started).milliseconds)
            return true
        }
        guard let point = InputControlService.imagePixelToGlobalPoint(
            imageX: Double(x), imageY: Double(y),
            originX: captured.originX, originY: captured.originY,
            regionWidthPt: captured.regionWidthPt, regionHeightPt: captured.regionHeightPt,
            pixelWidth: captured.pixelWidth, pixelHeight: captured.pixelHeight)
        else {
            await finalizeToolResult(
                envelope: makeErrorEnvelope(code: .invalidArgs,
                                            message: "Coordinates (\(x), \(y)) are outside the \(captured.pixelWidth)×\(captured.pixelHeight) screenshot. Use x in 0…\(captured.pixelWidth - 1) and y in 0…\(captured.pixelHeight - 1), read off the latest screenshot."),
                isError: true, result: result, toolCallID: toolCallID,
                stepID: stepID, taskID: taskID, conversationMessages: &conversationMessages,
                tracker: tracker, durationMS: (ContinuousClock.now - started).milliseconds)
            return true
        }
        guard await activateTargetAndSettle(target: target ?? captured.bundleID ?? captured.appName)
        else {
            appendCancelledToolMessage(for: result, to: &conversationMessages)
            return true
        }
        // Echo which ADVERTISED element the point falls in — pure containment against the
        // exact ax_elements list shipped with this capture (no live AX IPC on the click path:
        // a hit-test can block the main actor for seconds and contradicts the advertised list
        // in AX-sparse apps). Closes the blind spot where a click into dead space returned a
        // bare ok and the model looped; the warning fires only on positive evidence of a miss.
        let advertised = executionStates[key]?.lastComputerUseElements ?? []
        let hit = AccessibilityInspector.elementContaining(imageX: x, imageY: y, in: advertised)
        // Staleness is measured BEFORE this action runs: the coordinates (and the echo below)
        // were aimed against a capture that N prior actions may have invalidated.
        let actionsSinceCapture = executionStates[key]?.computerUseActionsSinceCapture ?? 0
        let message = perform(point)
        executionStates[key]?.computerUseActionsSinceCapture += 1
        var data = ["status": "ok", "detail": message]
        var warnings: [String] = []
        if let hit {
            // Qualify the echo IN the authoritative slot when the capture is stale — a weak model
            // weights `data` over `meta.warnings`, so an unqualified "element_at_point: Post" reads
            // as confirmation the click landed on Post even when N prior actions changed the UI.
            let suffix = actionsSinceCapture > 0 ? " (from an earlier capture — may be stale)" : ""
            data["element_at_point"] = "\(hit.role) \"\(hit.label)\"\(suffix)"
        }
        if let stale = AccessibilityInspector.staleCaptureWarning(actionsSinceCapture: actionsSinceCapture) {
            warnings.append(stale)
        }
        if warnOnMiss,
           let warning = AccessibilityInspector.clickHitWarning(hit: hit, x: x, y: y, hasElements: !advertised.isEmpty) {
            warnings.append(warning)
        }
        await finalizeToolResult(
            envelope: makeSuccessEnvelope(data: data, meta: ToolResultMeta(warnings: warnings)),
            isError: false, result: result, toolCallID: toolCallID,
            stepID: stepID, taskID: taskID, conversationMessages: &conversationMessages,
            tracker: tracker, durationMS: (ContinuousClock.now - started).milliseconds)
        return false
    }

    /// Activates + raises the target app before acting so input lands there (when the policy
    /// asks), then WAITS for window ordering to settle before returning. Without the settle
    /// wait, the click/type event can race ahead of the async raise and land on whatever window
    /// was previously frontmost. No-op (no wait) when there's no resolvable target to raise.
    ///
    /// Returns `false` when the step was cancelled — Pause, supersede, a work-folder switch —
    /// at any point up to and including the settle wait. **The caller must then synthesize no
    /// input.** `Task.sleep`'s `CancellationError` is swallowed by `try?`, so without this the
    /// 150 ms settle was a window in which Pause was observed and ignored: the cancelled sleep
    /// returned immediately and the click / keystroke still landed on the user's machine — on
    /// the app we had just raised to the front. The capture path already honours cancellation
    /// (`catch is CancellationError { return }` on both of its throwing awaits); the input paths
    /// could not, because nothing on them throws — which is exactly why the gap was silent.
    ///
    /// Checked on BOTH sides of the wait: cancellation that arrived before this action began
    /// (the tool-result loop processes a batch and checks nothing between results) must not
    /// raise a window either.
    func activateTargetAndSettle(target: String?) async -> Bool {
        if Task.isCancelled { return false }
        guard delegate?.computerUsePolicy.raiseTargetWindowBeforeClick ?? true else { return true }
        guard let spec = target?.trimmingCharacters(in: .whitespacesAndNewlines), !spec.isEmpty,
              spec.caseInsensitiveCompare("screen") != .orderedSame,
              computerUse.input.activateApp(matching: spec) else { return true }
        try? await Task.sleep(for: .milliseconds(computerUse.activationSettleMilliseconds))
        return !Task.isCancelled
    }

    // MARK: - Shared finalize helpers

    /// Appends a paired `CANCELLED` `.tool` message on Pause/cancellation without persisting a
    /// red error banner/card or logging to `tool_calls.jsonl`, keeping `wireTranscript` paired
    /// across Pause → Resume (P0.4 / R4.2.3).
    func appendCancelledToolMessage(
        for result: ToolExecutionResult, to conversationMessages: inout [ChatMessage]
    ) {
        conversationMessages.append(ChatMessage(
            role: .tool,
            content: makeCancelledResult(
                toolName: result.toolName,
                argumentsJSON: result.argumentsJSON,
                providerID: result.providerID
            ).outputJSON,
            toolCallID: result.providerID))
    }

    /// Appends the tool_result envelope AND a `.user` image into the main chat (shared with
    /// `analyze_image`'s in-chat branch). The persisted copy stores only a `[screenshot W×H]`
    /// placeholder — the base64 lives only in the in-memory conversation (single send) + the
    /// approval-card stash.
    func appendImageToMainChat(
        envelope: String,
        imageBase64: String, imageMime: String,
        pixelWidth: Int, pixelHeight: Int,
        userCaption: String,
        result: ToolExecutionResult, toolCallID: UUID, stepID: String, taskID: Int,
        conversationMessages: inout [ChatMessage], tracker: ToolCallTracker?,
        durationMS: Double = 0
    ) async {
        // The tool-result commit (append tool message, persist [CALL]/[RESULT], update the tool
        // card, record the tracker) is identical to every other computer-use / vision result —
        // reuse `finalizeToolResult` for it.
        await finalizeToolResult(
            envelope: envelope, isError: false, result: result, toolCallID: toolCallID,
            stepID: stepID, taskID: taskID, conversationMessages: &conversationMessages,
            tracker: tracker, durationMS: durationMS)
        // The extra image-bearing turn is what makes this path special: a separate `.user` turn
        // carrying the image so the reasoning model SEES it next iteration. Persist only a
        // REDACTED placeholder for it — never the base64.
        conversationMessages.append(ChatMessage(
            role: .user, content: userCaption,
            imageContent: [ImageContent(base64Data: imageBase64, mimeType: imageMime)]))
        // feed-invisible-by-design: a redacted stand-in for the image turn, not content. The
        // capture is already on screen as its own `screen_capture` tool card, so a row reading
        // "[screenshot 1920×1080]" would add a second, less informative entry for one event.
        // Persisted only so the transcript records that an image turn was sent — never the base64.
        await appendLLMMessage(stepID: stepID, taskID: taskID, role: .user,
                               content: "[screenshot \(pixelWidth)×\(pixelHeight)]")
    }

    /// Appends a plain tool-result envelope (no image) for the action tools + persists + records.
    func finalizeToolResult(
        envelope: String, isError: Bool,
        result: ToolExecutionResult, toolCallID: UUID, stepID: String, taskID: Int,
        conversationMessages: inout [ChatMessage], tracker: ToolCallTracker?,
        durationMS: Double = 0
    ) async {
        // The handler's `pending` placeholder is replaced here; its warnings are not
        // (`carryingWarnings`) — a `ui_key` sent as `key` is still told so.
        let envelope = Self.appendingRepairNote(
            result.argumentRepairNote, to: carryingWarnings(from: result.outputJSON, into: envelope))
        let wireEnvelope = WireToolOutputGuard.clampIfNeeded(
            toolName: result.toolName, outputJSON: envelope)
        conversationMessages.append(ChatMessage(role: .tool, content: wireEnvelope, toolCallID: result.providerID))
        await appendLLMMessage(stepID: stepID, taskID: taskID, role: .tool, content: """
        [CALL] \(result.toolName)
        Arguments: \(result.argumentsJSON)
        
        [RESULT]
        \(envelope)
        """)
        let finalResult = ToolExecutionResult(
            providerID: result.providerID, toolName: result.toolName,
            argumentsJSON: result.argumentsJSON, outputJSON: envelope, isError: isError)
        await updateToolCallResult(stepID: stepID, taskID: taskID, toolCallID: toolCallID, result: finalResult)
        tracker?.record(
            toolName: result.toolName, argumentsJSON: result.argumentsJSON,
            resultJSON: envelope, isError: isError)
        logResolvedDeferredToolCall(
            stepID: stepID, taskID: taskID, toolName: result.toolName,
            argumentsJSON: result.argumentsJSON, resultJSON: envelope,
            isError: isError, durationMS: durationMS)
    }

    /// Model-read: the ONE reader of a foreign error is `ToolErrorHandler.classify`, which
    /// passes an app-authored `LocalizedError` verbatim and turns a Cocoa/POSIX/URL error
    /// into a stable English sentence (R1.8.2). The former `localizedDescription` fallback
    /// put the system language and, for file errors, an absolute path on the wire.
    private func errorText(_ error: Error) -> String {
        ToolErrorHandler.classify(error).message
    }
}

// MARK: - Envelope shape

private struct CaptureEnvelope: Encodable {
    let coordinate_space: String
    let pixel_width: Int
    let pixel_height: Int
    let region_w_pt: Double
    let region_h_pt: Double
    let origin_x: Double
    let origin_y: Double
    let target: TargetInfo
    let ax_elements: [AXElementInfo]
    let description: String?

    struct TargetInfo: Encodable {
        let kind: String
        let app: String?
        let window_title: String?
        let display_id: UInt32?
    }

    init(captured: CapturedScreen, elements: [AXElementInfo], description: String? = nil) {
        self.coordinate_space = "image_pixels"
        self.pixel_width = captured.pixelWidth
        self.pixel_height = captured.pixelHeight
        self.region_w_pt = captured.regionWidthPt
        self.region_h_pt = captured.regionHeightPt
        self.origin_x = captured.originX
        self.origin_y = captured.originY
        self.target = TargetInfo(kind: captured.targetKind, app: captured.appName,
                                 window_title: captured.windowTitle, display_id: captured.displayID)
        self.ax_elements = elements
        self.description = description
    }
}
