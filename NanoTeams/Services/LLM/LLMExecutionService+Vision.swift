import AppKit
import Foundation

/// Extension for handling vision analysis tool signals.
extension LLMExecutionService {

    /// Whether `visionConfig` resolves to the same `(provider, normalizedBaseURL, model)` triple
    /// as the running step's `stepConfig` — including Splash aliases of the same served model and
    /// an unresolved blank name on a single-model (`modelChosenByServer`) server.
    func isSameVisionEndpoint(_ visionConfig: LLMConfig, as stepConfig: LLMConfig) -> Bool {
        guard visionConfig.provider == stepConfig.provider else { return false }
        let normalizedBase = stepConfig.baseURLString.normalizedBaseURL
        guard visionConfig.baseURLString.normalizedBaseURL == normalizedBase else { return false }
        if stepConfig.provider.modelChosenByServer {
            if let served = notedServedModels[normalizedBase],
               served.answers(to: stepConfig.modelName),
               served.answers(to: visionConfig.modelName)
            {
                return true
            }
            if visionConfig.modelName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                || stepConfig.modelName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            {
                return true
            }
            return visionConfig.modelName == stepConfig.modelName
        }
        return ChatModelEnsurer.sameModel(visionConfig.modelName, stepConfig.modelName)
    }

    /// Processes a `.visionAnalysis` signal: when the step's own model supports vision and
    /// `Settings → Vision` is either off or points at the same resolved `(provider, baseURL, model)`
    /// triple as the step, attaches the image natively to the main chat (independent of Computer
    /// Use); otherwise delegates image analysis to the separate `VisionAnalysisService` sub-chat.
    /// Updates the tool call record with the final result (replacing the interim
    /// `{status: "analyzing"}` placeholder). Returns `true` when the call failed or was cancelled
    /// so `processToolResults` mirrors the real outcome into `effectiveResults`.
    @discardableResult
    func appendVisionResult(
        result: ToolExecutionResult,
        toolCallID: UUID,
        stepID: String,
        taskID: Int,
        allowedToolNames: Set<String>,
        client: any LLMClient,
        config: LLMConfig,
        networkLogger: NetworkLogger?,
        conversationMessages: inout [ChatMessage],
        tracker: ToolCallTracker? = nil
    ) async -> Bool {
        guard case .visionAnalysis(let imagePath, let prompt) = result.signal else { return false }

        let started = ContinuousClock.now
        let stepKey = TaskStepKey(taskID: taskID, stepID: stepID)
        let visionConfig = delegate?.visionLLMConfig
        var analysisText: String
        var isError = false
        do {
            var preResolvedVisionConfig: LLMConfig?
            var useInChat = false

            if let visionConfig {
                let normalizedBase = config.baseURLString.normalizedBaseURL
                if visionConfig.provider == config.provider,
                   visionConfig.baseURLString.normalizedBaseURL == normalizedBase
                {
                    var effectiveVision = visionConfig
                    var effectiveStep = config
                    if visionConfig.provider.modelChosenByServer {
                        let visionBlank = visionConfig.modelName
                            .trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                        let alreadyMatchedByNoted: Bool
                        if let noted = notedServedModels[normalizedBase] {
                            alreadyMatchedByNoted = noted.answers(to: config.modelName)
                                && (visionBlank || noted.answers(to: visionConfig.modelName))
                        } else {
                            alreadyMatchedByNoted = !visionBlank
                                && visionConfig.modelName == config.modelName
                        }
                        if !alreadyMatchedByNoted {
                            effectiveVision = try await resolvingServedModel(visionConfig, client: client)
                            preResolvedVisionConfig = effectiveVision
                        }
                        if let served = notedServedModels[normalizedBase] {
                            if config.allowsServedModelFallback {
                                effectiveStep.modelName = served.resolvedModelName(for: config.modelName)
                            }
                            if visionConfig.allowsServedModelFallback {
                                effectiveVision.modelName = served.resolvedModelName(for: effectiveVision.modelName)
                            }
                        }
                    }
                    if isSameVisionEndpoint(effectiveVision, as: effectiveStep) {
                        useInChat = await mainModelSeesImages(
                            config: effectiveStep, client: client, stepKey: stepKey)
                    }
                }
            } else {
                useInChat = await mainModelSeesImages(
                    config: config, client: client, stepKey: stepKey)
            }

            if useInChat {
                // Native in-chat vision: feed the image straight into the main chat so the step's
                // vision-capable model inspects it in context without evicting the prefix cache.
                // File-read failures throw here instead of falling through to `.notConfigured`
                // when `Settings → Vision` is off.
                let loaded = try loadVisionImage(imagePath: imagePath)
                let rep = NSBitmapImageRep(data: loaded.data)
                let envelope = makeSuccessEnvelope(data: [
                    "path": imagePath,
                    "status": "Image attached below — inspect it and answer.",
                ])
                await appendImageToMainChat(
                    envelope: envelope,
                    imageBase64: loaded.data.base64EncodedString(), imageMime: loaded.mimeType,
                    pixelWidth: rep?.pixelsWide ?? 0, pixelHeight: rep?.pixelsHigh ?? 0,
                    userCaption: "[Image for tool_call \(result.providerID ?? "")] \(prompt)",
                    result: result, toolCallID: toolCallID, stepID: stepID, taskID: taskID,
                    conversationMessages: &conversationMessages, tracker: tracker,
                    durationMS: (ContinuousClock.now - started).milliseconds)
                return false
            }

            guard let visionConfig else {
                throw VisionError.notConfigured
            }
            let loaded = try loadVisionImage(imagePath: imagePath)
            let resolvedVisionConfig: LLMConfig
            if let preResolvedVisionConfig {
                resolvedVisionConfig = preResolvedVisionConfig
            } else {
                resolvedVisionConfig = try await resolvingServedModel(visionConfig, client: client)
            }
            // Register interleaving after served-model resolution so it names the actual Splash
            // model and never logs a rejected foreign server.
            await noteInterleavingCall(label: "vision", config: resolvedVisionConfig)
            analysisText = try await VisionAnalysisService.analyze(
                prompt: prompt,
                imageBase64: loaded.data.base64EncodedString(),
                mimeType: loaded.mimeType,
                config: resolvedVisionConfig,
                client: client,
                logger: networkLogger
            )
            // An empty analysis is a FAILURE, not an empty success. As `ok:true` it told the
            // model the image had been analysed and handed it nothing, and — because a
            // non-error result is what `ToolTurnProductivity.classify` reads through
            // `effectiveResults` — it re-armed the shape-independent no-tool ceiling, so a
            // vision model answering with silence could be asked forever. Same rule as every
            // other tool since wave 19: the envelope reports the outcome, not the attempt.
            if analysisText.isEmpty {
                analysisText = "Vision analysis failed: the vision model returned an empty response. "
                    + "Try a more specific question; if it keeps coming back empty, continue "
                    + "without image analysis\(Self.visionEscalationClause(allowedToolNames: allowedToolNames))."
                isError = true
            }
        } catch is CancellationError {
            // Task was paused/cancelled — keep wireTranscript paired on Pause without persisting
            // a red error banner/card or logging to tool_calls.jsonl (P0.4 / R4.2.3).
            appendCancelledToolMessage(for: result, to: &conversationMessages)
            return true
        } catch let visionError as VisionError {
            // These results bypass `ToolErrorNotePolicy` (no direction turn follows), so the
            // one state with a human remedy carries its escalation channel here — the tool
            // the role holds, or nothing (R3.8.6).
            analysisText = "Vision analysis failed: \(ToolErrorHandler.classify(visionError).message)"
            if case .notConfigured = visionError {
                analysisText += Self.visionEscalationClause(allowedToolNames: allowedToolNames) + "."
            }
            isError = true
        } catch {
            print("[Vision] Analysis failed for \(imagePath): \(error)")
            // `classify`, never `localizedDescription`: a transport error arrives in the
            // system language and would ride the prefix of every later request (R1.8.2).
            analysisText = "Vision analysis failed: \(ToolErrorHandler.classify(error).message)"
            isError = true
        }

        let envelope = isError
            ? makeErrorEnvelope(code: .commandFailed, message: analysisText)
            : makeSuccessEnvelope(data: ["path": imagePath, "analysis": analysisText])

        // Shared tool-result commit (append tool message, persist [CALL]/[RESULT], update the
        // tool card, record the tracker). The tracker record matters because upstream
        // `processToolResults` skips `.visionAnalysis` in its pre-record loop (it only has the
        // interim `{"status":"analyzing"}` placeholder then), so without it the loop detector's
        // next `recentCalls` snapshot would see the placeholder instead of the real envelope.
        await finalizeToolResult(
            envelope: envelope, isError: isError, result: result, toolCallID: toolCallID,
            stepID: stepID, taskID: taskID, conversationMessages: &conversationMessages,
            tracker: tracker, durationMS: (ContinuousClock.now - started).milliseconds)
        return isError
    }

    /// Resolves + reads an image file inside the work folder for vision, enforcing the size cap
    /// and resolving the MIME type. Shared by the in-chat and sub-model paths. Throws the typed
    /// `VisionError` cases (`.noProject` / `.fileNotFound` / `.fileTooLarge`) so both paths
    /// surface an accurate reason instead of blaming an unconfigured Vision override.
    private func loadVisionImage(imagePath: String) throws -> (data: Data, mimeType: String) {
        guard let workFolderRoot = delegate?.workFolderURL else { throw VisionError.noProject }
        let internalDir = NTMSPaths(workFolderRoot: workFolderRoot).internalDir
        let resolver = SandboxPathResolver(workFolderRoot: workFolderRoot, internalDir: internalDir)
        let fileURL = try resolver.resolveFileURL(relativePath: imagePath)
        // Read through a verified descriptor, like every other file tool (#376).
        guard let imageData = try? VerifiedFile.readData(fileURL, resolver: resolver) else {
            throw VisionError.fileNotFound(imagePath)
        }
        guard imageData.count <= VisionConstants.maxImageBytes else {
            throw VisionError.fileTooLarge(imageData.count)
        }
        let ext = fileURL.pathExtension.lowercased()
        return (imageData, VisionConstants.mimeTypes[ext] ?? "image/jpeg")
    }
}

// MARK: - VisionError

extension LLMExecutionService {
    /// The escalation clause for a vision-side envelope. These results are finalized by
    /// their own appenders and never receive a `ToolErrorNotePolicy` direction turn, so
    /// the one remedy that is a human's — configuring a vision model — names the channel
    /// the role holds here, or nothing (R3.8.6). Shared by `analyze_image` and the
    /// `screen_capture` no-vision envelope so the two cannot phrase it differently.
    nonisolated static func visionEscalationClause(allowedToolNames: Set<String>) -> String {
        LoopRecoveryPolicy.escalationChannel(in: allowedToolNames)
            .map { ", or call \($0) to have a vision model configured" } ?? ""
    }
}

enum VisionError: LocalizedError {
    case notConfigured
    case noProject
    case fileNotFound(String)
    case fileTooLarge(Int)

    var errorDescription: String? {
        switch self {
        // Model-read: rendered into `"Vision analysis failed: \(…)"` → `commandFailed`
        // envelope. Name a recourse the model can act on, not a Settings pane.
        // No trailing period: `appendVisionResult` closes the sentence after the escalation
        // clause the role's schema earns it.
        case .notConfigured:
            "No vision model is configured for this work folder. Do not retry analyze_image — continue without image analysis"
        case .noProject:
            "No work folder available."
        case .fileNotFound(let path):
            "Image file not found: \(path)"
        case .fileTooLarge(let size):
            "Image too large (\(size / 1_048_576)MB). Maximum: 10MB."
        }
    }
}
