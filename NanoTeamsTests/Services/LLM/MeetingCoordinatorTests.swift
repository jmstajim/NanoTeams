import XCTest
@testable import NanoTeams

@MainActor
final class MeetingCoordinatorTests: XCTestCase {

    private typealias TN = ToolNames

    // MARK: - meetingExcludedTools

    func testMeetingExcludedTools_containsAllCollaborativeTools() {
        let excluded = MeetingCoordinator.meetingExcludedTools
        XCTAssertTrue(excluded.contains(TN.askTeammate))
        XCTAssertTrue(excluded.contains(TN.requestTeamMeeting))
        // `conclude_meeting` is the coordinator's MEETING tool — the one collaboration
        // tool a meeting turn keeps (see `speakerTools`).
        XCTAssertFalse(excluded.contains(TN.concludeMeeting))
        XCTAssertTrue(excluded.contains(TN.askSupervisor))
        XCTAssertTrue(excluded.contains(TN.askSupervisorForm))
        XCTAssertTrue(excluded.contains(TN.requestChanges))
        XCTAssertTrue(excluded.contains(TN.createArtifact))
        XCTAssertTrue(excluded.contains(TN.analyzeImage))
        XCTAssertTrue(excluded.contains(TN.createTeam))
        XCTAssertTrue(excluded.contains(TN.delegateToTeam))
        XCTAssertTrue(excluded.contains(TN.cancelDelegation))
        XCTAssertTrue(excluded.contains(TN.resumeDelegation))
        XCTAssertTrue(excluded.contains(TN.forwardToTeam))
        // Autovisor management tools (all excludedInMeetings).
        XCTAssertTrue(excluded.contains(TN.listTasks))
        XCTAssertTrue(excluded.contains(TN.taskStatus))
        XCTAssertTrue(excluded.contains(TN.createManagedTask))
        XCTAssertTrue(excluded.contains(TN.controlTask))
        XCTAssertTrue(excluded.contains(TN.manageRole))
        XCTAssertTrue(excluded.contains(TN.answerTaskQuestion))
        XCTAssertTrue(excluded.contains(TN.messageTask))
        XCTAssertTrue(excluded.contains(TN.scheduleTask))
        XCTAssertTrue(excluded.contains(TN.setWorkFolderContext))
        XCTAssertTrue(excluded.contains(TN.waitForEvents))
        // Shell tools run a login shell — never available in a meeting turn.
        XCTAssertTrue(excluded.contains(TN.bash))
        XCTAssertTrue(excluded.contains(TN.bashOutput))
        // Computer-use tools drive the real desktop — never in a meeting turn.
        XCTAssertTrue(excluded.contains(TN.screenCapture))
        XCTAssertTrue(excluded.contains(TN.uiClick))
        XCTAssertTrue(excluded.contains(TN.uiType))
        XCTAssertTrue(excluded.contains(TN.uiKey))
        XCTAssertTrue(excluded.contains(TN.uiScroll))
        // Native macOS integration tools (Autovisor only) — never available in a meeting turn.
        XCTAssertTrue(excluded.contains(TN.macOSCalendar))
        XCTAssertTrue(excluded.contains(TN.macOSReminders))
        XCTAssertTrue(excluded.contains(TN.macOSContacts))
        // 29 + 3 native macOS tools = 32.
        XCTAssertEqual(excluded.count, 32)
    }

    // MARK: - filterMeetingTools

    func testFilterMeetingTools_removesExcludedTools() {
        let tools = [
            makeSchema(TN.readFile),
            makeSchema(TN.askTeammate),
            makeSchema(TN.gitStatus),
            makeSchema(TN.requestTeamMeeting),
        ]
        let filtered = MeetingCoordinator.filterMeetingTools(tools)
        XCTAssertEqual(filtered.count, 2)
        XCTAssertEqual(filtered.map(\.name), [TN.readFile, TN.gitStatus])
    }

    func testFilterMeetingTools_keepsNonExcludedTools() {
        let tools = [makeSchema(TN.readFile), makeSchema(TN.editFile), makeSchema(TN.listFiles)]
        let filtered = MeetingCoordinator.filterMeetingTools(tools)
        XCTAssertEqual(filtered.count, 3)
    }

    func testFilterMeetingTools_emptyInput_returnsEmpty() {
        let filtered = MeetingCoordinator.filterMeetingTools([])
        XCTAssertTrue(filtered.isEmpty)
    }

    func testFilterMeetingTools_allExcluded_returnsEmpty() {
        let tools = [makeSchema(TN.askTeammate), makeSchema(TN.createArtifact)]
        let filtered = MeetingCoordinator.filterMeetingTools(tools)
        XCTAssertTrue(filtered.isEmpty)
    }

    // MARK: - MCP in meetings

    /// A meeting turn runs no MCP approval gate — there is no step to park and no card to
    /// show, so a held call would have nobody to hold it. The schema is the structural half
    /// of that rule: the tool never reaches the model, so no call of it is possible.
    func testFilterMeetingTools_removesEveryMCPTool() {
        let tools = [
            makeSchema(TN.readFile),
            makeSchema("mcp__folio__get_screenshot"),
            makeSchema("mcp__trade_room__post_order"),
        ]
        let filtered = MeetingCoordinator.filterMeetingTools(tools)
        XCTAssertEqual(filtered.map(\.name), [TN.readFile])
    }

    /// The predicate, not the excluded-name set: an MCP tool is not a `ToolHandler`, so
    /// `meetingExcluded` cannot name one and a set-only filter would pass every one through.
    func testMeetingExcludedToolsCannotNameAnMCPTool() {
        XCTAssertFalse(
            MeetingCoordinator.meetingExcludedTools.contains { MCPToolNaming.isMCPName($0) })
    }

    /// The coordinator's extra gavel does not buy it an exemption.
    func testSpeakerTools_coordinatorGetsNoMCPEither() {
        let base = [makeSchema(TN.readFile), makeSchema("mcp__folio__get_metadata")]
        let coordinator = MeetingCoordinator.speakerTools(base: base, isCoordinator: true)
        XCTAssertFalse(coordinator.contains { MCPToolNaming.isMCPName($0.name) })
        XCTAssertTrue(coordinator.contains { $0.name == TN.concludeMeeting })
    }


    /// The whole-turn prompt, composed from the three parts the production wire now sends as
    /// separate messages. The assertions below are about CONTENT — every line still reaches the
    /// model, just not folded into one message — so composing it here keeps them meaningful while
    /// the wire stays append-only. `MeetingWireAppendOnlyTests` pins the split itself.
    private static func composedTurnMessage(
        speaker: Role,
        meeting: TeamMeeting,
        context: TeamMeetingService.MeetingContext
    ) -> String {
        var parts = [MeetingCoordinator.buildMeetingHeader(meeting: meeting, context: context)]
        if !meeting.messages.isEmpty {
            parts.append("## Discussion so far")
            parts.append(contentsOf: meeting.messages.map {
                MeetingCoordinator.buildTranscriptLine($0, context: context)
            })
        }
        parts.append(MeetingCoordinator.buildTurnDirective(
            speaker: speaker, meeting: meeting, context: context))
        return parts.joined(separator: "\n")
    }

    // MARK: - buildTurnMessage

    func testBuildTurnMessage_includesTopicAndParticipants() {
        let (meeting, context) = makeMeetingAndContext(topic: "Design review")
        let message = Self.composedTurnMessage(
            speaker: .techLead,
            meeting: meeting,
            context: context
        )
        XCTAssertTrue(message.contains("Design review"))
        XCTAssertTrue(message.contains("## Team meeting"))
    }

    func testBuildTurnMessage_includesAdditionalContext() {
        var (meeting, context) = makeMeetingAndContext(topic: "API design")
        meeting.context = "We need to decide on REST vs GraphQL"
        let message = Self.composedTurnMessage(
            speaker: .techLead,
            meeting: meeting,
            context: context
        )
        XCTAssertTrue(message.contains("REST vs GraphQL"))
        XCTAssertTrue(message.contains("### Context\nWe need to decide on REST vs GraphQL"),
                      "the context is a nested heading under `## Team meeting`, not a `Context:` label: \(message)")
        XCTAssertFalse(message.contains("Context: "), message)
    }

    func testBuildTurnDirective_changeRequestVote_carriesTheVoteContractEveryTurn() {
        var (meeting, context) = makeMeetingAndContext(topic: "Vote")
        meeting.kind = .changeRequestVote
        let directive = MeetingCoordinator.buildTurnDirective(
            speaker: .softwareEngineer, meeting: meeting, context: context)
        XCTAssertTrue(directive.hasSuffix(ChangeRequestService.voteInstruction), directive)
        meeting.kind = .discussion
        let plain = MeetingCoordinator.buildTurnDirective(
            speaker: .softwareEngineer, meeting: meeting, context: context)
        XCTAssertFalse(plain.contains("VOTE:"), plain)
    }

    func testBuildTurnMessage_noMessages_noDiscussionSection() {
        let (meeting, context) = makeMeetingAndContext(topic: "First topic")
        let message = Self.composedTurnMessage(
            speaker: .techLead,
            meeting: meeting,
            context: context
        )
        XCTAssertFalse(message.contains("Discussion so far"))
    }

    func testBuildTurnMessage_withMessages_includesDiscussion() {
        var (meeting, context) = makeMeetingAndContext(topic: "Topic")
        meeting.addMessage(TeamMessage(
            id: UUID(), createdAt: MonotonicClock.shared.now(),
            role: .productManager, content: "I think we should...",
            messageType: .proposal
        ))
        let message = Self.composedTurnMessage(
            speaker: .techLead,
            meeting: meeting,
            context: context
        )
        XCTAssertTrue(message.contains("Discussion so far"))
        XCTAssertTrue(message.contains("I think we should..."))
    }

    func testBuildTurnMessage_coordinatorNearEnd_wrapUpMessage() {
        let limits = TeamLimits(maxMeetingTurns: 6)
        var (meeting, context) = makeMeetingAndContext(topic: "Topic", limits: limits)
        // Add 4 messages so turnCount=4, next turn=5, maxTurns-2=4 → wrap up
        for _ in 0..<4 {
            meeting.addMessage(TeamMessage(
                id: UUID(), createdAt: MonotonicClock.shared.now(),
                role: .productManager, content: "msg",
                messageType: .discussion
            ))
        }
        let message = Self.composedTurnMessage(
            speaker: context.coordinatorRole,
            meeting: meeting,
            context: context
        )
        XCTAssertTrue(message.contains("Final turns: summarize"))
    }

    func testBuildTurnMessage_nonCoordinator_genericMessage() {
        let (meeting, context) = makeMeetingAndContext(topic: "Topic")
        let message = Self.composedTurnMessage(
            speaker: .softwareEngineer,
            meeting: meeting,
            context: context
        )
        XCTAssertTrue(message.contains("Be concise and focused"))
    }

    func testBuildTurnMessage_discussionClub_concisenessVaries() {
        let limits = TeamLimits(maxMeetingTurns: 10)
        var (meeting, context) = makeMeetingAndContext(
            topic: "Discussion", limits: limits, templateID: "discussionClub"
        )
        // Early turn (0 messages, turnNumber=1): "3-5 sentences"
        let earlyMessage = Self.composedTurnMessage(
            speaker: .theAgreeable, meeting: meeting, context: context
        )
        XCTAssertTrue(earlyMessage.contains("3-5 sentences"))

        // Late turn: add enough messages for final remarks
        for _ in 0..<8 {
            meeting.addMessage(TeamMessage(
                id: UUID(), createdAt: MonotonicClock.shared.now(),
                role: .theAgreeable, content: "m",
                messageType: .discussion
            ))
        }
        let lateMessage = Self.composedTurnMessage(
            speaker: .theAgreeable, meeting: meeting, context: context
        )
        XCTAssertTrue(lateMessage.contains("Final remarks only"))
    }

    // MARK: - buildTurnMessage: Auto mode (initiator IS the coordinator)

    // Auto mode is normalized at the call site — the meeting context's
    // `coordinatorRole` is set to the initiating role when no coordinator is
    // designated. The initiator therefore receives mid-meeting steering and
    // wrap-up prompts on the same turn-threshold rules as a designated
    // coordinator would.
    func testBuildTurnMessage_autoMode_initiatorAsCoordinator_getsSteering() {
        // maxTurns=6 → steering at turn ≥ maxTurns/2 = 3, wrap-up at turn ≥ maxTurns-2 = 4.
        let limits = TeamLimits(maxMeetingTurns: 6)
        let initiator: Role = .productManager
        var (meeting, context) = makeMeetingAndContext(
            topic: "Auto-mode topic", limits: limits, coordinator: initiator
        )

        // Turn 1 (empty meeting) — generic input branch (coordinator gets
        // steering only past half-way, not at turn 1).
        let turn1 = Self.composedTurnMessage(
            speaker: initiator, meeting: meeting, context: context
        )
        XCTAssertFalse(turn1.contains("Final turns"))
        XCTAssertFalse(turn1.contains("As coordinator"))

        // Mid-meeting (turnNumber = 2+1 = 3, ≥ maxTurns/2 and < maxTurns-2)
        // — initiator-as-coordinator gets the steering hint, no wrap-up yet.
        for _ in 0..<2 {
            meeting.addMessage(TeamMessage(
                id: UUID(), createdAt: MonotonicClock.shared.now(),
                role: initiator, content: "msg",
                messageType: .discussion
            ))
        }
        let turnMid = Self.composedTurnMessage(
            speaker: initiator, meeting: meeting, context: context
        )
        XCTAssertTrue(turnMid.contains("As coordinator"),
                      "Auto-mode initiator must receive coordinator steering past half-way")
        XCTAssertFalse(turnMid.contains("Final turns"),
                       "Wrap-up must NOT fire until last-2 turns")

        // Last-2 turns (turnNumber = 3+1 = 4, ≥ maxTurns-2) — wrap-up kicks in.
        meeting.addMessage(TeamMessage(
            id: UUID(), createdAt: MonotonicClock.shared.now(),
            role: initiator, content: "msg",
            messageType: .discussion
        ))
        let turnLate = Self.composedTurnMessage(
            speaker: initiator, meeting: meeting, context: context
        )
        XCTAssertTrue(turnLate.contains("Final turns"),
                      "Auto-mode initiator must receive the wrap-up directive at last-2 turns")
    }

    // A non-initiator participant must NOT receive coordinator-specific
    // prompts in Auto mode (only the initiator-as-coordinator does).
    func testBuildTurnMessage_autoMode_nonInitiator_getsGenericPrompt() {
        let limits = TeamLimits(maxMeetingTurns: 6)
        let initiator: Role = .productManager
        var (meeting, context) = makeMeetingAndContext(
            topic: "Auto-mode topic", limits: limits, coordinator: initiator
        )
        // Push past half-way to ensure the test would catch a leaking steering hint
        for _ in 0..<3 {
            meeting.addMessage(TeamMessage(
                id: UUID(), createdAt: MonotonicClock.shared.now(),
                role: initiator, content: "msg",
                messageType: .discussion
            ))
        }
        let message = Self.composedTurnMessage(
            speaker: .softwareEngineer, meeting: meeting, context: context
        )
        XCTAssertTrue(message.contains("Provide your input"))
        XCTAssertFalse(message.contains("Final turns"))
        XCTAssertFalse(message.contains("As coordinator"))
    }

    // MARK: - Helpers

    private func makeSchema(_ name: String) -> ToolSchema {
        ToolSchema(name: name, description: "test", parameters: .object(properties: [:]))
    }

    private func makeMeetingAndContext(
        topic: String,
        limits: TeamLimits = .default,
        templateID: String? = nil,
        coordinator: Role = .productManager
    ) -> (TeamMeeting, TeamMeetingService.MeetingContext) {
        let meeting = TeamMeeting(
            topic: topic,
            initiatedBy: .productManager,
            participants: [.productManager, .techLead, .softwareEngineer]
        )
        var team = Team.defaultTeams.first { $0.templateID == "faang" }!
        if let tid = templateID {
            team.templateID = tid
        }
        let context = TeamMeetingService.MeetingContext(
            initiatedBy: .productManager,
            participants: [.productManager, .techLead, .softwareEngineer],
            availableArtifacts: [],
            artifactReader: { _ in nil },
            team: team,
            coordinatorRole: coordinator,
            limits: limits
        )
        return (meeting, context)
    }
}
