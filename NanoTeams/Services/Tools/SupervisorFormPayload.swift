import Foundation

// MARK: - Supervisor form payload

/// What the model ASKED, read out of `ask_supervisor_form`'s arguments — the whole decision,
/// and nothing about how a tool result is shaped.
///
/// It lived inside `AskSupervisorFormTool.handle` until 2026-09-13, welded to
/// `ToolExecutionResult` construction, and that made it unreachable from the second seam that
/// needs it: the delegated Supervisor exchange (`DelegatedSupervisorAnswerService`), which has
/// no tool runtime at all — it reads a parking call off the wire and must route the whole
/// questionnaire up to the grandparent. Until the split that seam knew only `ask_supervisor`,
/// and a form call fell through its answer branch with empty content, delivering the literal
/// `"(no answer provided)"` to a child team as the Supervisor's decision (DEBTS D-B14).
///
/// Two jobs, so two types: this one decides what was asked, the handler shapes the envelope.
/// The ladder must not be duplicated — a second `JSONDecoder().decode(SupervisorInquiry.self,)`
/// on the delegated path would refuse the `«»`-quoted and one-closer-short payloads the tool
/// seam READS, and the two seams would disagree about what the model asked.
nonisolated enum SupervisorFormPayload {

    /// The states `INVALID_ARGS` covers for this tool. One code, five recoveries — so each
    /// state names itself in `error.details.diagnosis` rather than sharing one message
    /// (playbook R1.8.5; the slot is R3.5.3's, and `edit_file`'s four-value diagnosis is the
    /// precedent this follows).
    enum Diagnosis: String, Sendable {
        /// A parsed object carrying a value JSON cannot express.
        case unrepresentableValue = "unrepresentable_value"
        /// Text that never parsed, and no repair applied to it.
        case notJSON = "not_json"
        /// Text that still does not parse after its spelling was repaired.
        case notJSONAfterRepair = "not_json_after_repair"
        /// It parsed; the decoder refused the shape, naming the coding path.
        case questionRejected = "question_rejected"
        /// It parsed and decoded; a choice offers fewer answers than a choice can have.
        case tooFewOptions = "too_few_options"
    }

    /// A questionnaire the ladder could read, with everything the model cannot see for itself.
    struct Read: Sendable {
        let inquiry: SupervisorInquiry
        /// Questions the model wrote that per-element tolerance dropped. It believes it asked
        /// them and will never get an answer to them.
        let droppedQuestions: Int
        /// Every ADOPTED rewrite, for `meta.warnings` (playbook REC.5).
        let repairs: [String]
    }

    /// A questionnaire the ladder could not read, already diagnosed.
    struct Refusal: Sendable {
        let diagnosis: Diagnosis
        let message: String
        let repairs: [String]
    }

    enum Outcome: Sendable {
        case read(Read)
        case refused(Refusal)
    }

    /// The tool seam's entry point.
    ///
    /// Throws `ToolArgumentError` for the argument-SHAPE faults — `form` absent, or present as
    /// neither object nor string. Those are not diagnoses: `ToolErrorHandler.execute`
    /// classifies them, and reporting "Missing" for an argument the model just sent would send
    /// it hunting for a phantom omission.
    /// runtime-prompt
    ///
    /// A top-level `questions` sent beside `form`: the form's questions were asked, these were
    /// not. Worded through `ToolArgumentVocabulary.ignoredNote`, so the form trainer counts it
    /// as no decoder repair (`ToolArgumentVocabulary.isNote`).
    static let strayQuestionsNote = ToolArgumentVocabulary.ignoredNote(
        key: "questions", reason: "the questions inside `form` were asked, and these beside it were not")

    static func read(args: [String: Any]) throws -> Outcome {
        let jsonData: Data
        let formText: String?
        switch try extractJSONData(from: args) {
        case .prepared(let data, let text):
            jsonData = data
            formText = text
        case .refused(let refusal):
            return .refused(refusal)
        }

        var decoded: SupervisorInquiryEnvelope
        var repairs: [String] = []
        switch decodeWithRepair(jsonData: jsonData, formText: formText) {
        case .decoded(let envelope, let notes):
            decoded = envelope
            repairs = notes
        case .refused(let refusal):
            return .refused(refusal)
        }

        let headline = try resolveHeadline(args: args, decoded: decoded, repairs: &repairs)
        decoded.applyHeadline(headline)
        let droppedQuestions = decoded.authoredCount - decoded.inquiry.questions.count
        let labels = SupervisorInquiryLabelRepair.apply(to: decoded.inquiry)
        repairs += labels.notes
        if hasStrayQuestions(in: args) {
            repairs.append(strayQuestionsNote)
        }
        if let fault = SupervisorInquiryCompleteness.fault(in: labels.inquiry) {
            return .refused(Refusal(
                diagnosis: .tooFewOptions, message: fault, repairs: repairs))
        }
        return .read(Read(
            inquiry: labels.inquiry, droppedQuestions: droppedQuestions, repairs: repairs))
    }

    /// For a caller holding a PERSISTED `argumentsJSON` and no tool runtime — the delegated
    /// Supervisor exchange, which reads the parking call off the wire rather than executing it.
    ///
    /// `nil` when even the envelope is not a JSON object, which is the one state the tool seam
    /// cannot reach (a handler is only ever called with parsed arguments) and the wire reader
    /// can: there is nothing to diagnose to a model that is not being answered.
    static func read(argumentsJSON: String) -> Outcome? {
        guard let data = argumentsJSON.data(using: .utf8),
              let parsed = try? JSONSerialization.jsonObject(with: data),
              let args = parsed as? [String: Any]
        else { return nil }
        // A shape fault throws here rather than returning, exactly as it does at the tool
        // seam; this caller has no error channel, so it reads as "nothing could be read".
        return try? read(args: args)
    }

    private static let unrepresentableValue = Refusal(
        diagnosis: .unrepresentableValue,
        message: "form contains a value JSON cannot represent (NaN/infinity, "
            + "a non-string key, or a non-JSON type). Send plain JSON strings, "
            + "numbers, booleans, arrays and objects only.",
        repairs: [])

    private static func decode(_ data: Data) throws -> SupervisorInquiryEnvelope {
        try JSONCoderFactory.makeWireDecoder().decode(SupervisorInquiryEnvelope.self, from: data)
    }

    private enum RawFormSource {
        case prepared(data: Data, text: String?)
        case refused(Refusal)
    }

    private enum DecodeOutcome {
        case decoded(SupervisorInquiryEnvelope, repairs: [String])
        case refused(Refusal)
    }

    private static func extractJSONData(from args: [String: Any]) throws -> RawFormSource {
        if let formDict = args["form"] as? [String: Any] {
            return try serializeDictionary(formDict, text: nil)
        }
        if let formString = args["form"] as? String, let data = formString.data(using: .utf8) {
            return .prepared(data: data, text: formString)
        }
        if !args.keys.contains("form"), args["questions"] is [Any] {
            return try serializeDictionary(args, text: nil)
        }
        if let present = args["form"] {
            throw ToolArgumentError.invalidValue(
                key: "form",
                detail: "must be the questionnaire object; received "
                    + "\(ToolArgumentError.jsonTypeName(of: present)).")
        }
        throw ToolArgumentError.missingRequired("form")
    }

    private static func serializeDictionary(_ dictionary: [String: Any], text: String?) throws -> RawFormSource {
        guard JSONSerialization.isValidJSONObject(dictionary) else {
            return .refused(unrepresentableValue)
        }
        let data = try JSONSerialization.data(withJSONObject: dictionary)
        return .prepared(data: data, text: text)
    }

    private static func decodeWithRepair(jsonData: Data, formText: String?) -> DecodeOutcome {
        do {
            return .decoded(try decode(jsonData), repairs: [])
        } catch let rawError {
            guard let formText, SupervisorFormDecoding.isSyntaxFailure(rawError) else {
                return .refused(Refusal(
                    diagnosis: .questionRejected,
                    message: SupervisorFormDecoding.message(
                        rawError, in: String(data: jsonData, encoding: .utf8)),
                    repairs: []))
            }
            return climbRepairLadder(formText: formText, rawError: rawError)
        }
    }

    private static func climbRepairLadder(formText: String, rawError: Error) -> DecodeOutcome {
        let spelling = SupervisorFormTextRepair.repair(formText)
        var spelledError = rawError

        if spelling.changed {
            do {
                return .decoded(try decode(Data(spelling.text.utf8)), repairs: spelling.notes)
            } catch {
                spelledError = error
            }
        }
        if let envelope = tryCloserRepair(
            in: spelling.text,
            repair: JSONStructuralCloserRepair.insertingDroppedCloser(in:)
        ) {
            return .decoded(envelope, repairs: spelling.notes + [SupervisorFormTextRepair.insertedCloserNote])
        }
        if let envelope = tryCloserRepair(
            in: spelling.text,
            repair: JSONStructuralCloserRepair.closingTheTopLevelContainer(in:)
        ) {
            return .decoded(envelope, repairs: spelling.notes + [SupervisorFormTextRepair.closedTheFormNote])
        }
        return .refused(makeLadderRefusal(spelledError: spelledError, spelling: spelling))
    }

    private static func tryCloserRepair(
        in text: String,
        repair: (String) -> String?
    ) -> SupervisorInquiryEnvelope? {
        guard let candidate = repair(text) else { return nil }
        return try? decode(Data(candidate.utf8))
    }

    private static func makeLadderRefusal(
        spelledError: Error,
        spelling: SupervisorFormTextRepair.Outcome
    ) -> Refusal {
        let diagnosis: Diagnosis
        if SupervisorFormDecoding.isSyntaxFailure(spelledError) {
            diagnosis = spelling.changed ? .notJSONAfterRepair : .notJSON
        } else {
            diagnosis = .questionRejected
        }
        return Refusal(
            diagnosis: diagnosis,
            message: SupervisorFormDecoding.message(spelledError, in: spelling.text),
            repairs: spelling.notes)
    }

    private static func resolveHeadline(
        args: [String: Any],
        decoded: SupervisorInquiryEnvelope,
        repairs: inout [String]
    ) throws -> String {
        if let authored = try? requiredNonEmptyString(args, "headline") {
            return authored
        }
        if let nested = decoded.authoredHeadline {
            repairs.append(SupervisorInquiryHeadlineFallback.nestedNote)
            return nested
        }
        if let derived = SupervisorInquiryHeadlineFallback.headline(for: decoded.inquiry.questions) {
            repairs.append(SupervisorInquiryHeadlineFallback.note)
            return derived
        }
        throw ToolArgumentError.missingRequired("headline")
    }

    private static func hasStrayQuestions(in args: [String: Any]) -> Bool {
        guard let form = args["form"], !(form is NSNull) else { return false }
        guard let stray = args["questions"], !(stray is NSNull) else { return false }
        return true
    }
}
// MARK: - Form payload envelope

/// The `form` argument's own shape: `{"questions": [...]}`, with the headline supplied
/// separately as a sibling argument.
///
/// A wrapper rather than decoding `SupervisorInquiry` directly, because the headline lives
/// OUTSIDE the JSON blob — it is a first-class argument so a provider that truncates the long
/// one still delivers the line every surface renders, and so the streaming card can show it
/// before the body finishes arriving.
///
/// It is read INSIDE the document too, and kept rather than dropped
/// (`authoredHeadline`): the model nests it there — 2 of 68 field calls, and in one of them
/// that was the only copy, so deriving one from the questions would have discarded a headline
/// the model had written (MeditationApp task 75 run 9, 2026-09-12). The decoder still cannot
/// USE it, because `SupervisorInquiry` refuses a blank one and the document may legitimately
/// carry none; the placeholder stands until the tool seam chooses between the sibling
/// argument, this, and the fallback.
nonisolated private struct SupervisorInquiryEnvelope: Decodable {
    private(set) var inquiry: SupervisorInquiry
    /// How many entries the model wrote, before per-element tolerance dropped any.
    ///
    /// The difference between this and `inquiry.questions.count` is the one thing the model
    /// cannot see for itself: a dropped question is a question it believes it asked and will
    /// never get an answer to. Reporting the count is cheap; making it notice a silent
    /// shortening is not.
    private(set) var authoredCount: Int
    /// A headline the model wrote INSIDE the document, trimmed; nil when it wrote none there.
    private(set) var authoredHeadline: String?

    init(from decoder: Decoder) throws {
        // Decoded through `SupervisorInquiry` itself so there is exactly one set of validation
        // rules; the placeholder headline is replaced before anything reads it.
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let questions = try c.decodeIfPresent([Failable<SupervisorInquiryQuestion>].self, forKey: .questions) ?? []
        authoredCount = questions.count
        let nested = ((try? c.decodeIfPresent(String.self, forKey: .headline)) ?? nil)?
            .trimmingCharacters(in: .whitespacesAndNewlines)
        authoredHeadline = (nested?.isEmpty == false) ? nested : nil
        inquiry = try SupervisorInquiry(
            headline: SupervisorInquiryEnvelope.headlinePlaceholder,
            validating: questions.compactMap(\.value),
            emptyWasAuthored: !questions.isEmpty,
            codingPath: [CodingKeys.questions])
    }

    mutating func applyHeadline(_ headline: String) {
        inquiry = SupervisorInquiry(headline: headline, questions: inquiry.questions)
    }

    private enum CodingKeys: String, CodingKey { case questions, headline }
    fileprivate static let headlinePlaceholder = "-"
}
