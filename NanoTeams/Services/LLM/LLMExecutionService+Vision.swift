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
            let routing = try await resolveVisionRouting(
                visionConfig: visionConfig, stepConfig: config, client: client, stepKey: stepKey)
            if routing.useInChat {
                try await deliverInChatVision(
                    imagePath: imagePath, prompt: prompt, result: result, toolCallID: toolCallID,
                    stepID: stepID, taskID: taskID, conversationMessages: &conversationMessages,
                    tracker: tracker, started: started)
                return false
            }
            guard let visionConfig else { throw VisionError.notConfigured }
            let outcome = try await runSubModelVision(
                imagePath: imagePath, prompt: prompt, visionConfig: visionConfig,
                preResolvedConfig: routing.preResolvedVisionConfig,
                allowedToolNames: allowedToolNames, client: client, networkLogger: networkLogger)
            analysisText = outcome.text
            isError = outcome.isError
        } catch is CancellationError {
            appendCancelledToolMessage(for: result, to: &conversationMessages)
            return true
        } catch let visionError as VisionError {
            analysisText = "Vision analysis failed: \(ToolErrorHandler.classify(visionError).message)"
            if case .notConfigured = visionError {
                analysisText += Self.visionEscalationClause(allowedToolNames: allowedToolNames) + "."
            }
            isError = true
        } catch {
            print("[Vision] Analysis failed for \(imagePath): \(error)")
            analysisText = "Vision analysis failed: \(ToolErrorHandler.classify(error).message)"
            isError = true
        }

        let envelope = isError
            ? makeErrorEnvelope(code: .commandFailed, message: analysisText)
            : makeSuccessEnvelope(data: ["path": imagePath, "analysis": analysisText])
        await finalizeToolResult(
            envelope: envelope, isError: isError, result: result, toolCallID: toolCallID,
            stepID: stepID, taskID: taskID, conversationMessages: &conversationMessages,
            tracker: tracker, durationMS: (ContinuousClock.now - started).milliseconds)
        return isError
    }

    private func resolveVisionRouting(
        visionConfig: LLMConfig?,
        stepConfig: LLMConfig,
        client: any LLMClient,
        stepKey: TaskStepKey
    ) async throws -> (useInChat: Bool, preResolvedVisionConfig: LLMConfig?) {
        guard let visionConfig else {
            return (await mainModelSeesImages(config: stepConfig, client: client, stepKey: stepKey), nil)
        }
        let normalizedBase = stepConfig.baseURLString.normalizedBaseURL
        guard visionConfig.provider == stepConfig.provider,
              visionConfig.baseURLString.normalizedBaseURL == normalizedBase
        else { return (false, nil) }

        let resolved = try await resolveSharedEndpointVisionConfigs(
            visionConfig: visionConfig, stepConfig: stepConfig,
            normalizedBase: normalizedBase, client: client)
        let useInChat = isSameVisionEndpoint(resolved.vision, as: resolved.step)
            ? await mainModelSeesImages(config: resolved.step, client: client, stepKey: stepKey)
            : false
        return (useInChat, resolved.preResolvedVision)
    }

    private func resolveSharedEndpointVisionConfigs(
        visionConfig: LLMConfig,
        stepConfig: LLMConfig,
        normalizedBase: String,
        client: any LLMClient
    ) async throws -> (vision: LLMConfig, step: LLMConfig, preResolvedVision: LLMConfig?) {
        guard visionConfig.provider.modelChosenByServer else {
            return (visionConfig, stepConfig, nil)
        }
        var effectiveVision = visionConfig
        var effectiveStep = stepConfig
        var preResolvedVision: LLMConfig?
        if !matchesNotedVisionModel(visionConfig: visionConfig, stepConfig: stepConfig, normalizedBase: normalizedBase) {
            effectiveVision = try await resolvingServedModel(visionConfig, client: client)
            preResolvedVision = effectiveVision
        }
        if let served = notedServedModels[normalizedBase] {
            if stepConfig.allowsServedModelFallback {
                effectiveStep.modelName = served.resolvedModelName(for: stepConfig.modelName)
            }
            if visionConfig.allowsServedModelFallback {
                effectiveVision.modelName = served.resolvedModelName(for: effectiveVision.modelName)
            }
        }
        return (effectiveVision, effectiveStep, preResolvedVision)
    }

    private func matchesNotedVisionModel(
        visionConfig: LLMConfig, stepConfig: LLMConfig, normalizedBase: String
    ) -> Bool {
        let visionBlank = visionConfig.modelName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        guard let noted = notedServedModels[normalizedBase] else {
            return !visionBlank && visionConfig.modelName == stepConfig.modelName
        }
        return noted.answers(to: stepConfig.modelName)
            && (visionBlank || noted.answers(to: visionConfig.modelName))
    }

    private func deliverInChatVision(
        imagePath: String,
        prompt: String,
        result: ToolExecutionResult,
        toolCallID: UUID,
        stepID: String,
        taskID: Int,
        conversationMessages: inout [ChatMessage],
        tracker: ToolCallTracker?,
        started: ContinuousClock.Instant
    ) async throws {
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
    }

    private func runSubModelVision(
        imagePath: String,
        prompt: String,
        visionConfig: LLMConfig,
        preResolvedConfig: LLMConfig?,
        allowedToolNames: Set<String>,
        client: any LLMClient,
        networkLogger: NetworkLogger?
    ) async throws -> (text: String, isError: Bool) {
        let loaded = try loadVisionImage(imagePath: imagePath)
        let resolvedVisionConfig: LLMConfig
        if let preResolvedConfig {
            resolvedVisionConfig = preResolvedConfig
        } else {
            resolvedVisionConfig = try await resolvingServedModel(visionConfig, client: client)
        }
        await noteInterleavingCall(label: "vision", config: resolvedVisionConfig)
        let analysisText = try await VisionAnalysisService.analyze(
            prompt: prompt,
            imageBase64: loaded.data.base64EncodedString(),
            mimeType: loaded.mimeType,
            config: resolvedVisionConfig,
            client: client,
            logger: networkLogger)
        guard analysisText.isEmpty else { return (analysisText, false) }
        return (
            "Vision analysis failed: the vision model returned an empty response. "
                + "Try a more specific question; if it keeps coming back empty, continue "
                + "without image analysis\(Self.visionEscalationClause(allowedToolNames: allowedToolNames)).",
            true)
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
