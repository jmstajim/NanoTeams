import Foundation

// MARK: - Supervisor Answer Payload

/// One waiting Supervisor question, as Quick Capture renders it.
///
/// Lives beside `QuickCaptureModeCoordinator` — the type that PRODUCES it — rather than in the
/// view file that consumes it. The panel only prints these fields; deciding which question they
/// describe is a Platform decision, and it is the one with rules worth testing.
nonisolated struct SupervisorAnswerPayload {
    let stepID: String
    let taskID: Int
    let role: Role
    let roleDefinition: TeamRoleDefinition?
    let question: String
    /// The questionnaire behind `question`, when the role asked one — `question` is then its
    /// headline. Nil for a plain `ask_supervisor`, which is the whole of what this panel used
    /// to show and still shows unchanged.
    var inquiry: SupervisorInquiry? = nil
    /// The role's own `ask_supervisor` call, when this park came from one
    /// (`SupervisorQuestionInbox.PendingQuestion.askCallID`). Nil on a park the app raised —
    /// a loop or drift cap, the Autovisor's idle park — where `[ Ask as form ]` has nothing
    /// to send the role back to re-ask.
    ///
    /// Defaulted for the panel tests that exercise none of it, exactly as `inquiry` above is;
    /// the production mapping passes every field at once
    /// (`QuickCaptureModeCoordinator.resolve`, pinned by its own tests), which is what keeps
    /// the default out of a silent-failure path.
    var askCallID: UUID? = nil
    let messageContent: String?
    let thinking: String?
    let isChatMode: Bool
}

// MARK: - Supervisor Answer Session

/// Every question waiting on this task, and which of them the panel is showing.
///
/// The panel used to carry ONE question, resolved as `SupervisorQuestionInbox.pending(in:).first`
/// — and with parallel roles (CLAUDE.md #45) "first" is not a summary of the state, it is a
/// choice made on the user's behalf about which of several questions they are allowed to reach.
/// The others were not merely unshown: from the panel there was no route to them at all, so a
/// Supervisor who wanted to answer the second one had to answer the first to uncover it.
///
/// Non-empty by construction. A session of zero questions is not a state the panel has — it is
/// the panel not being in answer mode — so the failable init says so instead of leaving every
/// reader to guard an index.
///
/// Deliberately NOT `Equatable`. `SupervisorAnswerPayload` carries a `TeamRoleDefinition`, and
/// widening a Domain conformance to serve a panel-rebuild decision is exactly what
/// `QuickCapturePresentationPolicy.renderIdentity` exists to avoid; that string is the
/// comparison, and it folds this session's ordered ids and its selection.
nonisolated struct SupervisorAnswerSession {
    /// Oldest ask first — `SupervisorQuestionInbox`'s order, which is also the chip row's
    /// left-to-right order on BOTH surfaces.
    let questions: [SupervisorAnswerPayload]
    /// Always a valid index into `questions`.
    let selectedIndex: Int

    /// One question is a session of one.
    ///
    /// The shape every surface saw before a second question could be reached, and the shape a
    /// caller that genuinely has a single payload should still be able to say in one word.
    init(single payload: SupervisorAnswerPayload) {
        self.questions = [payload]
        self.selectedIndex = 0
    }

    /// - Parameter selectedStepID: what the user last picked, or nil for "whichever leads".
    ///   Honoured only while that question is still waiting (`SupervisorAnswerFocus.resolve`),
    ///   so a selection left over from an answered round decays instead of pinning the panel
    ///   to a question nobody is being asked.
    init?(questions: [SupervisorAnswerPayload], selectedStepID: String?) {
        guard !questions.isEmpty else { return nil }
        let resolved = SupervisorAnswerFocus.resolve(
            preferred: selectedStepID, among: questions.map(\.stepID))
        self.questions = questions
        // `?? 0` is unreachable — `resolve` returns an id from the list it was handed — and is
        // spelled anyway because the alternative to an unreachable default is a crash on an
        // index this type promises is valid.
        self.selectedIndex = questions.firstIndex { $0.stepID == resolved } ?? 0
    }

    /// The question on screen. Every surface that used to read the mode's single payload reads
    /// this instead, so nothing that renders one question had to learn about the rest.
    var selected: SupervisorAnswerPayload { questions[selectedIndex] }

    /// The row, in order. What the chips are keyed on and what `SupervisorAnswerFocus` measures
    /// "next" against.
    var stepIDs: [String] { questions.map(\.stepID) }
}

// MARK: - Quick Capture Mode

enum QuickCaptureMode {
    /// Floating overlay panel (compact)
    case overlay
    /// Supervisor answer input — the overlay shows the questions waiting on this task, the
    /// selected one's content, and the answer field.
    ///
    /// A SESSION and not a payload since 2026-09-10: with parallel roles (CLAUDE.md #45) a task
    /// routinely parks two questions at once, and a panel carrying one of them had no route to
    /// the others — answering the first was the only way to uncover the second.
    case supervisorAnswer(session: SupervisorAnswerSession)
    /// Task is running (LLM working) — overlay shows a loader
    case taskWorking(roleName: String, isChatMode: Bool)
    /// The task's run start is claimed but has not reached `engine.start()` yet — the
    /// agent-instruction and role-skill rescans that feed the first prompt, then the
    /// engine coming up.
    ///
    /// A CASE and not a flag on `.taskWorking` (CLAUDE.md #95): the two are mutually
    /// exclusive, because "the engine is running" is exactly what this one is waiting
    /// for, and this phase has no role to name — the engine has not picked one. A
    /// `taskWorking(roleName:isChatMode:isInitializing:)` would have spelled the
    /// impossible combination "initializing, by the Software Engineer".
    ///
    /// Everything a live-task mode does with the composer it does here identically —
    /// ask through `liveTaskChatMode`, never by destructuring one of the two.
    case taskInitializing(isChatMode: Bool)
    /// Autovisor target is enabled and ready to receive a message (idle, parked on
    /// `wait_for_events`, paused, or finished — no blocking `ask_supervisor_form` pending).
    case autovisorReady(taskID: Int, lastMessage: String?)
    /// Autovisor target is selected but unavailable (no real work folder, disabled, or external agent).
    case autovisorUnavailable(reason: QuickCaptureAutovisorUnavailableReason)

    /// A single waiting question, as a session of one.
    ///
    /// Kept as a named spelling rather than making every caller say
    /// `.supervisorAnswer(session: SupervisorAnswerSession(single:))`: a surface that genuinely
    /// has one payload — a preview, a test describing one question, a caller that already
    /// picked — is describing a real session, not working around the case's shape. Pattern
    /// matches bind the SESSION, so nothing that needs to know about the row can reach for this
    /// by accident.
    static func supervisorAnswer(payload: SupervisorAnswerPayload) -> QuickCaptureMode {
        .supervisorAnswer(session: SupervisorAnswerSession(single: payload))
    }

    /// The questions this mode is answering, or nil for the modes that answer none.
    nonisolated var answerSession: SupervisorAnswerSession? {
        if case .supervisorAnswer(let session) = self { return session }
        return nil
    }

    /// The chat-mode flag of the two modes that watch a LIVE task, or `nil` for the
    /// modes that watch none.
    ///
    /// Six call sites used to ask this by destructuring `.taskWorking` alone — the
    /// composer's bucket binding, the draft restore, the handoff, submit enablement.
    /// Each would have been a place to forget `.taskInitializing`, and a guard placed at
    /// some of N sites is a coincidence rather than a defence (CLAUDE.md #51). Asked
    /// once, it cannot be forgotten once.
    ///
    /// `nonisolated` because `QuickCapturePresentationPolicy` is: the policy is pure and
    /// callable from tests without hopping to the main actor, and this accessor only
    /// reads `self`. Pattern-matching the enum inline was nonisolated for free; a
    /// computed property inherits the type's implicit `@MainActor` unless it says so.
    nonisolated var liveTaskChatMode: Bool? {
        switch self {
        case .overlay, .supervisorAnswer, .autovisorReady, .autovisorUnavailable:
            return nil
        case .taskWorking(_, let isChatMode), .taskInitializing(let isChatMode):
            return isChatMode
        }
    }

    /// Will the rendered form for this mode include a focusable text field?
    /// Drives `QuickCapturePanel.show(expectsFocusableField:)` so the focus-
    /// retry banner only surfaces when the absence-of-field IS a regression.
    /// Loader-only working mode (non-chat) is the single legitimate "no field"
    /// case — every other mode renders a `MessageComposer` and must focus it.
    var expectsFocusableField: Bool {
        switch self {
        case .overlay, .supervisorAnswer, .autovisorReady:
            return true
        case .autovisorUnavailable:
            return false
        case .taskWorking(_, let isChatMode), .taskInitializing(let isChatMode):
            return isChatMode
        }
    }

    var composerBindsAnswerBuckets: Bool {
        switch self {
        case .overlay, .autovisorUnavailable:
            return false
        case .supervisorAnswer, .autovisorReady:
            return true
        case .taskWorking(_, let isChatMode), .taskInitializing(let isChatMode):
            return isChatMode
        }
    }
}
