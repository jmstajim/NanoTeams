import XCTest

@testable import NanoTeams

/// `LLMServerRefusal` / `ModelNotServed` and the three readers of their verdicts:
/// `LLMRetryPolicy` (resend or not, and after how long), `ContextOverflowClassifier` (is this
/// the prompt not fitting), `ToolErrorHandler` (what a MODEL is told). The verdicts themselves
/// are assigned by a server's own mapper — `SplashErrorMapperTests` holds that table.
final class LLMServerRefusalTests: XCTestCase {

    private func refusal(
        status: Int? = 400, message: String = "nope", type: String? = "invalid_request_error",
        code: String? = "invalid_request_error", disposition: LLMServerRefusal.Disposition = .permanent,
        overflow: LLMServerRefusal.Overflow? = nil
    ) -> LLMServerRefusal {
        LLMServerRefusal(
            status: status, message: message, type: type, code: code,
            disposition: disposition, overflow: overflow)
    }

    // MARK: - Retry verdict

    func testPermanentRefusal_isNotRetried_whateverItsStatus() {
        for status: Int? in [400, 403, 404, 413, 500, 504, nil] {
            XCTAssertFalse(
                LLMRetryPolicy.isRetryable(LLMClientError.serverRefused(refusal(status: status))),
                "status \(String(describing: status))")
        }
    }

    func testRetryableRefusal_isRetried_withOrWithoutAStatus() {
        for status: Int? in [503, 529, 408, 500, nil] {
            XCTAssertTrue(
                LLMRetryPolicy.isRetryable(LLMClientError.serverRefused(
                    refusal(status: status, disposition: .retry(afterSeconds: nil)))),
                "status \(String(describing: status))")
        }
    }

    /// The overflow rule runs first: a refusal marked both "retry" and "overflow" — a mapper's
    /// mistake — still is not resent, because the same bytes cannot fit the second time.
    func testOverflow_winsOverARetryDisposition() {
        let error = LLMClientError.serverRefused(
            refusal(disposition: .retry(afterSeconds: 1), overflow: .contextWindow))
        XCTAssertFalse(LLMRetryPolicy.isRetryable(error))
    }

    func testModelNotServed_isNotRetried() {
        let error = LLMClientError.modelNotServed(ModelNotServed(
            provider: .ollama, baseURLString: "http://127.0.0.1:8000", requested: "x", served: ["y"]))
        XCTAssertFalse(LLMRetryPolicy.isRetryable(error))
    }

    // MARK: - Retry delay

    func testDelay_isTheServersFigure_roundedUp_andClamped() {
        func delay(_ seconds: Double?) -> UInt64 {
            LLMRetryPolicy.delaySeconds(
                after: LLMClientError.serverRefused(refusal(status: 503, disposition: .retry(afterSeconds: seconds))),
                default: 10)
        }
        XCTAssertEqual(delay(7), 7)
        XCTAssertEqual(delay(1), 1)
        XCTAssertEqual(delay(59), 59)
        XCTAssertEqual(delay(2.2), 3, "rounded up: retrying early wastes the attempt")
        XCTAssertEqual(delay(0), 1, "zero must not turn the loop into a spin")
        XCTAssertEqual(delay(-3), 1)
        XCTAssertEqual(delay(600), 60, "an absurd wait must not park a step")
        XCTAssertEqual(delay(nil), 10, "no figure → ours")
        XCTAssertEqual(delay(.infinity), 10)
        XCTAssertEqual(delay(.nan), 10)
    }

    func testDelay_honoursRateLimitedRetryAfter_whichNothingReadBefore() {
        XCTAssertEqual(LLMRetryPolicy.delaySeconds(after: LLMClientError.rateLimited(retryAfter: 4), default: 10), 4)
        XCTAssertEqual(LLMRetryPolicy.delaySeconds(after: LLMClientError.rateLimited(retryAfter: 9000), default: 10), 60)
        XCTAssertEqual(LLMRetryPolicy.delaySeconds(after: LLMClientError.rateLimited(retryAfter: nil), default: 10), 10)
    }

    func testDelay_isTheDefault_forEveryOtherFailure() {
        let others: [Error] = [
            LLMClientError.providerError("x"), LLMClientError.badHTTPStatus(500, nil),
            LLMClientError.missingResponse, URLError(.timedOut),
            LLMClientError.serverRefused(refusal(disposition: .permanent)),
        ]
        for error in others {
            XCTAssertEqual(LLMRetryPolicy.delaySeconds(after: error, default: 10), 10, "\(error)")
        }
        XCTAssertEqual(LLMRetryPolicy.delaySeconds(after: LLMClientError.providerError("x"), default: 0), 0)
    }

    // MARK: - Overflow

    func testOverflow_isReadFromTheTypedField_notFromTheWording() {
        // Splash's two sentences. Neither holds a phrase the wording rule knows.
        let window = "prompt exceeds the context window: 140000 tokens > 131071 maximum input tokens"
        let memory = "prompt does not fit in this server's memory: 90000 tokens > 60000 tokens it holds for this request now"
        XCTAssertFalse(ContextOverflowClassifier.matches(window))
        XCTAssertFalse(ContextOverflowClassifier.matches(memory))
        XCTAssertTrue(ContextOverflowClassifier.isContextOverflow(
            LLMClientError.serverRefused(refusal(message: window, overflow: .contextWindow))))
        XCTAssertTrue(ContextOverflowClassifier.isContextOverflow(
            LLMClientError.serverRefused(refusal(status: nil, message: memory, overflow: .serverMemory))))
    }

    func testRefusalWithoutTheField_isNotAnOverflow_unlessItsWordingSaysSo() {
        XCTAssertFalse(ContextOverflowClassifier.isContextOverflow(
            LLMClientError.serverRefused(refusal(message: "invalid tool schema for read_file"))))
        XCTAssertTrue(ContextOverflowClassifier.isContextOverflow(
            LLMClientError.serverRefused(refusal(message: "Context overflow: prompt too long"))))
    }

    func testModelNotServed_isNotAnOverflow() {
        XCTAssertFalse(ContextOverflowClassifier.isContextOverflow(LLMClientError.modelNotServed(
            ModelNotServed(provider: .ollama, baseURLString: "u", requested: "context length exceeded", served: nil))))
    }

    // MARK: - What a person reads

    func testUserDescription_namesStatusAndCode_andKeepsTheServersSentence() {
        XCTAssertEqual(
            LLMClientError.serverRefused(refusal(status: 400, message: "duplicate tool name", code: "invalid_request_error"))
                .errorDescription,
            "The LLM server refused the request (HTTP 400, invalid_request_error): duplicate tool name")
        XCTAssertEqual(
            LLMClientError.serverRefused(refusal(status: 500, message: "boom", code: nil)).errorDescription,
            "The LLM server refused the request (HTTP 500): boom")
    }

    func testUserDescription_ofAMidStreamRefusal_saysTheResponseEnded() {
        XCTAssertEqual(
            LLMClientError.serverRefused(refusal(status: nil, message: "engine is restarting", code: "engine_recovering"))
                .errorDescription,
            "The LLM server ended the response with an error (engine_recovering): engine is restarting")
        XCTAssertEqual(
            LLMClientError.serverRefused(refusal(status: nil, message: "boom", code: nil)).errorDescription,
            "The LLM server ended the response with an error: boom")
    }

    private func mismatch(requested: String, served: [String]?) -> ModelNotServed {
        ModelNotServed(provider: .ollama, baseURLString: "http://127.0.0.1:8000", requested: requested, served: served)
    }

    func testModelNotServed_saysWhatIsServedInstead() {
        XCTAssertEqual(
            LLMClientError.modelNotServed(mismatch(requested: "old", served: ["new"])).errorDescription,
            "Ollama at http://127.0.0.1:8000 does not serve 'old'. It serves 'new' now.")
        XCTAssertEqual(
            mismatch(requested: "old", served: ["new", "alias"]).userDescription,
            "Ollama at http://127.0.0.1:8000 does not serve 'old'. It serves 'new', 'alias' now.")
    }

    func testModelNotServed_blankSelection() {
        XCTAssertEqual(
            mismatch(requested: "  ", served: ["new"]).userDescription,
            "No model is selected for Ollama at http://127.0.0.1:8000. It serves 'new' now.")
        XCTAssertEqual(
            mismatch(requested: "", served: nil).userDescription,
            "No model is selected for Ollama at http://127.0.0.1:8000.")
        XCTAssertTrue(mismatch(requested: "", served: nil).requestedIsBlank)
        XCTAssertFalse(mismatch(requested: "x", served: nil).requestedIsBlank)
    }

    /// "Could not be read" and "answered with nothing" are two facts.
    func testModelNotServed_unreadableListing_isNotAnEmptyListing() {
        XCTAssertEqual(
            mismatch(requested: "old", served: nil).userDescription,
            "Ollama at http://127.0.0.1:8000 does not serve 'old', and its model list could not be read.")
        XCTAssertEqual(
            mismatch(requested: "old", served: []).userDescription,
            "Ollama at http://127.0.0.1:8000 does not serve 'old', and lists no model.")
    }

    func testRemedy_namesThePlaceThisSlotIsEdited() {
        XCTAssertEqual(
            mismatch(requested: "old", served: ["new"]).remedy(slot: .global),
            "Select 'new' in Settings → LLM, or restart Ollama with 'old'.")
        XCTAssertEqual(
            mismatch(requested: "old", served: ["new"]).remedy(slot: .roleOverride),
            "Select 'new' in the role's LLM tab, or restart Ollama with 'old'.")
        XCTAssertEqual(mismatch(requested: "", served: ["new"]).remedy(slot: .global), "Select 'new' in Settings → LLM.")
        XCTAssertEqual(
            mismatch(requested: "old", served: nil).remedy(slot: .global),
            "Check the server, then select a model in Settings → LLM.")
        XCTAssertEqual(
            mismatch(requested: "old", served: []).remedy(slot: .roleOverride),
            "Check the server, then select a model in the role's LLM tab.")
    }

    // MARK: - What a model reads

    func testModelFacingText_namesNoSettingsPane_andSaysWhetherRetryingHelps() {
        let permanent = LLMClientError.serverRefused(refusal(message: "duplicate tool name.", code: "invalid_request_error"))
        XCTAssertEqual(
            permanent.modelFacingDescription,
            "The LLM server refused this request (invalid_request_error). This will not succeed on retry.")
        let transient = LLMClientError.serverRefused(
            refusal(status: 503, message: "engine is restarting", code: "engine_recovering", disposition: .retry(afterSeconds: 3)))
        XCTAssertEqual(
            transient.modelFacingDescription,
            "The LLM server could not answer this request right now (engine_recovering). A later attempt may succeed.")
        let noCode = LLMClientError.serverRefused(refusal(message: "boom.", code: nil))
        XCTAssertEqual(noCode.modelFacingDescription, "The LLM server refused this request. This will not succeed on retry.")

        let notServed = LLMClientError.modelNotServed(mismatch(requested: "old", served: ["new"]))
        XCTAssertEqual(
            notServed.modelFacingDescription,
            "The LLM server does not serve the model this request was configured for. "
                + "Only the supervisor can change that; this will not succeed on retry.")
        for rendered in [permanent, transient, notServed].map(\.modelFacingDescription) {
            XCTAssertFalse(rendered.contains("Settings"), rendered)
        }
    }

    /// The server's sentence is written for whoever started the server, not for a model: measured
    /// on Splash 1.7.4, a refused Host answers `Host example.invalid is not allowed; restart the
    /// server with --allowed-host example.invalid to accept it` — the request's address and an
    /// operator instruction a role holding `bash` could try to carry out. So no sentence of the
    /// server's reaches a model, only the class this app read off it.
    /// RED: forward `message` again → the host and "restart" appear in the model's text.
    func testModelFacingText_neverForwardsTheServersSentence() {
        let forbidden = LLMClientError.serverRefused(refusal(
            status: 403,
            message: "Host example.invalid is not allowed; restart the server with --allowed-host example.invalid to accept it",
            code: "forbidden"))
        let rendered = forbidden.modelFacingDescription
        XCTAssertEqual(rendered, "The LLM server refused this request (forbidden). This will not succeed on retry.")
        for leaked in ["example.invalid", "restart", "--allowed-host"] {
            XCTAssertFalse(rendered.contains(leaked), "\(leaked): \(rendered)")
        }
        let viaHandler = ToolErrorHandler.classify(forbidden).message
        XCTAssertFalse(viaHandler.contains("example.invalid"), viaHandler)
        XCTAssertFalse(viaHandler.contains("restart"), viaHandler)
    }

    /// A code is quoted only when it is an identifier: a server's `code` is its text too, and
    /// one that is a sentence (or carries an address) is not this app's to forward.
    func testModelFacingText_quotesTheCode_onlyWhenItIsAnIdentifier() {
        for code in ["engine_failed", "context_length_exceeded", "rate-limit.v2", "503"] {
            XCTAssertTrue(
                LLMClientError.serverRefused(refusal(code: code)).modelFacingDescription.contains("(\(code))"),
                code)
        }
        for code in ["", "Host a.b is not allowed", "x\ny", String(repeating: "a", count: 65)] {
            XCTAssertEqual(
                LLMClientError.serverRefused(refusal(code: code)).modelFacingDescription,
                "The LLM server refused this request. This will not succeed on retry.", code)
        }
    }

    /// Splash's sentences carry no closing period (measured: `model no-such-model not found`,
    /// the `forbidden` one above, both `context_length_exceeded` forms), so a text that glued the
    /// verdict onto one read "…not found This will not succeed on retry.". Every rendering below
    /// is the app's own sentences, each closed.
    func testModelFacingText_isClosedSentences_whateverTheServersPunctuation() {
        let measured = [
            "model no-such-model not found",
            "prompt exceeds the context window: 140000 tokens > 131072 maximum input tokens",
            "prompt does not fit in this server's memory: 90000 tokens > 60000 tokens it holds for this request now",
        ]
        for message in measured {
            for overflow in [nil, LLMServerRefusal.Overflow.contextWindow, .serverMemory] {
                for disposition in [LLMServerRefusal.Disposition.permanent, .retry(afterSeconds: nil)] {
                    let text = LLMClientError.serverRefused(refusal(
                        message: message, code: "context_length_exceeded", disposition: disposition,
                        overflow: overflow)).modelFacingDescription
                    XCTAssertTrue(text.hasSuffix("."), text)
                    XCTAssertFalse(text.contains(message), text)
                    XCTAssertNil(
                        text.range(of: #"[a-z0-9)] (This will|A later)"#, options: .regularExpression),
                        "run-on: \(text)")
                }
            }
        }
    }

    /// The two overflow forms say which limit the request ran into, because they are different
    /// facts — and neither names a remedy only the server's operator can apply.
    func testModelFacingText_ofAnOverflow_namesTheLimit() {
        XCTAssertEqual(
            LLMClientError.serverRefused(refusal(code: "context_length_exceeded", overflow: .contextWindow)).modelFacingDescription,
            "The request is longer than the context window the LLM server serves. This will not succeed on retry.")
        XCTAssertEqual(
            LLMClientError.serverRefused(refusal(code: "context_length_exceeded", overflow: .serverMemory)).modelFacingDescription,
            "The request does not fit in the memory the LLM server holds for one request. This will not succeed on retry.")
    }

    /// The person-facing text of these cases names `Settings → LLM` or an LM Studio pane, and
    /// until 2026-11-30 a failed consultation handed it to the asking MODEL as its teammate's
    /// answer («add your API token in Settings → LLM»). Each now has a reading of its own.
    /// RED: return nil for `.badHTTPStatus` / `.invalidBaseURL` → the pane reaches the model.
    func testPaneNamingCases_haveAModelFacingText_thatNamesNoPane() {
        let loadBody = #"{"error":{"message":"Failed to load model \"big\". Error: insufficient system resources"}}"#
        XCTAssertTrue(
            ModelLoadFailureClassifier.matches(loadBody),
            "anti-vacuum: the fixture must be the body the person-facing text rewrites")
        let cases: [(LLMClientError, String)] = [
            (.badHTTPStatus(401, nil),
             "The LLM server rejected this request for lack of valid credentials (HTTP 401). "
                 + "Only the supervisor can supply them; this will not succeed on retry."),
            (.badHTTPStatus(403, #"{"error":"forbidden"}"#),
             "The LLM server rejected this request for lack of valid credentials (HTTP 403). "
                 + "Only the supervisor can supply them; this will not succeed on retry."),
            (.badHTTPStatus(500, loadBody),
             "The LLM server could not load the model: it does not have enough free memory. "
                 + "Only the supervisor can free it; this will not succeed on retry."),
            (.badHTTPStatus(404, #"{"error":"model 'x' not found, try pulling it first"}"#),
             "The LLM server rejected this request (HTTP 404)."),
            (.badHTTPStatus(500, nil), "The LLM server rejected this request (HTTP 500)."),
            (.invalidBaseURL(""),
             "The LLM server address is not configured. Only the supervisor can set it; this will not succeed on retry."),
            (.invalidBaseURL("  \n"),
             "The LLM server address is not configured. Only the supervisor can set it; this will not succeed on retry."),
            (.invalidBaseURL("ht tp://bad"),
             "The LLM server address is not a valid URL. Only the supervisor can correct it; this will not succeed on retry."),
        ]
        for (error, expected) in cases {
            let rendered = error.modelFacingDescription
            XCTAssertEqual(rendered, expected, "\(error)")
            for pane in ["Settings", "LM Studio", "My Models", "try pulling", "ht tp://bad"] {
                XCTAssertFalse(rendered.contains(pane), "\(error): \(rendered)")
            }
            XCTAssertEqual(ToolErrorHandler.classify(error).message, expected, "the handler hands the model this text")
        }
        // The person-facing texts are unchanged: the pane is right for THAT reader.
        XCTAssertTrue(LLMClientError.badHTTPStatus(401, nil).errorDescription?.contains("Settings → LLM") ?? false)
        XCTAssertTrue(LLMClientError.invalidBaseURL("").errorDescription?.contains("Settings → LLM") ?? false)
    }

    /// The arms that handed a model their person-facing sentence until 2026-11-30 — "Rate
    /// limited. Please retry later" was the one "Please" a model read — each have a sentence of
    /// their own now: the fact, and whether trying again is worth a turn.
    ///
    /// RED: answer `.rateLimited` with its `errorDescription` → "Please" and the bare figure
    /// reach the model, and the equality below fails.
    func testMissingResponseAndRateLimit_haveTheirOwnSentence_withNoFigureAndNoPlease() {
        XCTAssertEqual(
            LLMClientError.missingResponse.modelFacingDescription,
            "The LLM server sent no response. This may succeed on retry.")
        let limited = "The LLM server is limiting how many requests it accepts. A later attempt may succeed."
        for retryAfter in [nil, 0, 2, 3600] as [Double?] {
            let rendered = LLMClientError.rateLimited(retryAfter: retryAfter).modelFacingDescription
            XCTAssertEqual(rendered, limited, "\(String(describing: retryAfter))")
            XCTAssertNil(rendered.range(of: #"\d"#, options: .regularExpression), "a figure the model cannot act on")
            XCTAssertNil(rendered.range(of: #"\b[Pp]lease\b"#, options: .regularExpression))
        }
    }

    /// `.nativeToolCallRejected` is the one arm that quotes the server, on purpose: its parse
    /// complaint is what the model repairs its own call from. The frame around it is the app's.
    /// RED: drop the complaint from the frame → the model cannot see what failed to parse.
    func testNativeToolCallRejected_quotesTheServersParseComplaint_inTheAppsFrame() {
        let complaint = "expected ',' or '}' after object member at line 1"
        XCTAssertEqual(
            LLMClientError.nativeToolCallRejected(complaint).modelFacingDescription,
            "The LLM server could not parse the model's tool call: \(complaint)")
    }

    /// Every arm a model can read goes through the same handler, and the handler reads the
    /// model-facing renderer for all of them — never the person-facing one, whatever the arm.
    /// RED: let `ToolErrorHandler.classify` fall back to `errorDescription` for any arm → that
    /// arm's equality below fails.
    @MainActor
    func testEveryArm_reachesTheModelThroughItsModelFacingText() async {
        for (name, error) in RuntimePromptRegistry.sampleClientErrors {
            XCTAssertEqual(ToolErrorHandler.classify(error).message, error.modelFacingDescription, name)
            XCTAssertNotEqual(error.modelFacingDescription, error.errorDescription, "\(name): the person's sentence")
        }
        XCTAssertGreaterThanOrEqual(RuntimePromptRegistry.sampleClientErrors.count, 13, "anti-vacuum")
    }

    /// A stream that ended on an `error` frame carries the SERVER's sentence in `.providerError`
    /// (LM Studio, Ollama), and a model must not read it: this app's sentence instead, with the
    /// one fact it can act on — whether trying again is worth a turn.
    ///
    /// RED: answer `.providerError` with `nil` (the shape before 2026-11-30) → a consultation's
    /// model reads "LLM provider error: <the server's words>".
    func testProviderError_isThisAppsSentence_neverTheServers() {
        let said = "llama runner process has terminated: signal: killed — try pulling it first"
        let rendered = ToolErrorHandler.classify(LLMClientError.providerError(said)).message
        XCTAssertEqual(rendered, "The LLM server reported an error while answering. This may succeed on retry.")
        XCTAssertFalse(rendered.contains("try pulling"))

        let noMemory = LLMClientError.providerError(
            #"{"error":{"type":"model_load_failed","message":"insufficient system resources"}}"#)
        XCTAssertEqual(
            noMemory.modelFacingDescription,
            LLMClientError.badHTTPStatus(
                500, #"{"error":{"type":"model_load_failed","message":"insufficient system resources"}}"#)
                .modelFacingDescription,
            "a model that could not load reads the same sentence whichever shape carried it")
    }

    func testToolErrorHandler_handsTheModelTheModelFacingText() {
        let notServed = LLMClientError.modelNotServed(mismatch(requested: "old", served: ["new"]))
        let classified = ToolErrorHandler.classify(notServed)
        XCTAssertEqual(classified.code, .commandFailed)
        XCTAssertEqual(classified.message, notServed.modelFacingDescription)
        XCTAssertFalse(classified.message.contains("127.0.0.1"))

        // Every arm has a model-facing text now, the no-response one included.
        XCTAssertEqual(
            ToolErrorHandler.classify(LLMClientError.missingResponse).message,
            LLMClientError.missingResponse.modelFacingDescription)
    }

    // MARK: - The benchmark's void ladder

    func testBenchmarkVoid_namesStatusAndCode_whenThereIsAStatus() {
        let withStatus = BenchmarkVoidClassifier.classify(
            LLMClientError.serverRefused(refusal(status: 503, code: "engine_recovering", disposition: .retry(afterSeconds: 1))))
        XCTAssertEqual(withStatus.reason, .httpError)
        XCTAssertEqual(withStatus.detail, "HTTP 503 engine_recovering")

        let noCode = BenchmarkVoidClassifier.classify(LLMClientError.serverRefused(refusal(status: 500, code: nil)))
        XCTAssertEqual(noCode.detail, "HTTP 500")
    }

    func testBenchmarkVoid_ofAMidStreamRefusal_isWhatTheStreamDiedOf() {
        let error = LLMClientError.serverRefused(refusal(status: nil, message: "stopping", code: "server_shutdown"))
        let void = BenchmarkVoidClassifier.classify(error)
        XCTAssertEqual(void.reason, .transportError)
        XCTAssertEqual(void.detail, error.errorDescription)
    }

    func testBenchmarkVoid_ofAModelNotServed_isARefusal_unlessNothingWasSent() {
        let named = LLMClientError.modelNotServed(mismatch(requested: "old", served: ["new"]))
        XCTAssertEqual(BenchmarkVoidClassifier.classify(named).reason, .httpError)
        XCTAssertEqual(BenchmarkVoidClassifier.classify(named).detail, named.errorDescription)
        let blank = LLMClientError.modelNotServed(mismatch(requested: "", served: ["new"]))
        XCTAssertEqual(BenchmarkVoidClassifier.classify(blank).reason, .transportError)
    }
}
