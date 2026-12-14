import SwiftUI

// MARK: - Content Views

extension WatchtowerNotificationBanner {

    @ViewBuilder
    var notificationContent: some View {
        switch notification {
        case .supervisorInput(let stepID, let question, _, let toolCallID, let isInquiry):
            supervisorInputContent(
                stepID: stepID, question: question, askCallID: toolCallID, isInquiry: isInquiry)

        case .acceptance(_, let roleID, _):
            acceptanceContent(roleID: roleID)

        case .failed(_, _, let errorMessage):
            failedContent(errorMessage: errorMessage)

        case .taskDone:
            taskDoneContent

        case .timedOut:
            timedOutContent

        case .bashApprovalNeeded(_, _, let command, _, _):
            bashApprovalContent(command: command)

        case .mcpApprovalNeeded(_, _, let toolName, let serverName, _, _):
            mcpApprovalContent(toolName: toolName, serverName: serverName)

        case .macOSApprovalNeeded(_, _, let integrationName, let action, _, _):
            mcpApprovalContent(toolName: action, serverName: integrationName)

        case .computerUseApprovalNeeded(_, _, let actionSummary, let targetApp, _, _):
            computerUseApprovalContent(actionSummary: actionSummary, targetApp: targetApp)
        }
    }

    private var canSubmitAnswer: Bool {
        !answerText.isEmpty || !answerAttachments.isEmpty || !answerClippedTexts.isEmpty
    }

    /// The headline plus a way to answer it.
    ///
    /// A questionnaire gets a POINTER instead of the composer, and this is the sanctioned
    /// shape rather than a shortcut — `bashApprovalContent` two functions down does the same
    /// thing for the same reason. The answering surface for a form is the card in the task's
    /// feed (and the Quick Capture panel), which owns the draft the half-filled form lives in;
    /// a fourth renderer here would be a fourth place for "marked is not chosen" to be got
    /// wrong, and a prose field beside it would let the Supervisor answer a form in words the
    /// options were written to replace.
    @ViewBuilder
    func supervisorInputContent(
        stepID: String, question: String, askCallID: UUID?, isInquiry: Bool
    ) -> some View {
        VStack(alignment: .leading, spacing: Spacing.xsPlus) {
            HStack(alignment: .top, spacing: Spacing.xs) {
                PromptMarker()
                Text(question)
                    .font(Typography.termBase)
                    .foregroundStyle(Colors.textPrimary)
                    .fixedSize(horizontal: false, vertical: true)
            }

            if isInquiry {
                Button {
                    onViewDetails()
                } label: {
                    Text("Open Task to Answer")
                        .lineLimit(1)
                        .fixedSize(horizontal: true, vertical: false)
                }
                .buttonStyle(TerminalButtonStyle(variant: .secondary, size: .compact))
                .fixedSize(horizontal: true, vertical: false)
            } else {
                let showComposer = isComposerExpanded || canSubmitAnswer

                // The plain question's counterpart to the form's "Open Task to Answer": the
                // form is answered where its card lives, a plain question can be sent back to
                // be asked as one from here — unless the park is not the role's own ask, in
                // which case there is nothing to re-ask (`isAvailable`).
                HStack(spacing: Spacing.xs) {
                    if !canSubmitAnswer {
                        Button {
                            withAnimation(reduceMotion ? nil : Animations.quick) {
                                isComposerExpanded.toggle()
                            }
                        } label: {
                            Text(isComposerExpanded ? "Hide reply" : "Reply")
                                .lineLimit(1)
                                .fixedSize(horizontal: true, vertical: false)
                        }
                        .buttonStyle(
                            TerminalButtonStyle(
                                variant: isComposerExpanded ? .secondary : .primary,
                                size: .compact
                            )
                        )
                        .fixedSize(horizontal: true, vertical: false)
                    }

                    if SupervisorQuestionnaireRequest.isAvailable(
                        inquiry: nil, askCallID: askCallID)
                    {
                        QuestionnaireRequestButton {
                            requestQuestionnaire(stepID: stepID)
                        }
                        .fixedSize(horizontal: true, vertical: false)
                    }

                    Button {
                        onViewDetails()
                    } label: {
                        Text(isChatMode ? "Open chat" : "Open")
                            .lineLimit(1)
                            .fixedSize(horizontal: true, vertical: false)
                    }
                    .buttonStyle(TerminalButtonStyle(variant: .secondary, size: .compact))
                    .fixedSize(horizontal: true, vertical: false)
                }

                if showComposer {
                    MessageComposer(
                        text: $answerText,
                        attachments: $answerAttachments,
                        clips: $answerClippedTexts,
                        placeholder: "Type your answer...",
                        canSubmit: canSubmitAnswer,
                        isSubmitting: isSubmitting,
                        onSubmit: { submitAnswer(stepID: stepID) },
                        onStageAttachment: { url in onStageAttachment(stepID, url) },
                        onRemoveAttachment: { attachment in onRemoveAttachment(attachment) },
                        minLineCount: 1,
                        skillsProjectRoot: skillsProjectRoot
                    )
                }
            }
        }
    }

    func acceptanceContent(roleID: String) -> some View {
        HStack(spacing: Spacing.s) {
            Text("Completed — awaiting review")
                .font(Typography.termSm)
                .foregroundStyle(Colors.textSecondary)
                .lineLimit(1)
                .truncationMode(.tail)

            Spacer(minLength: Spacing.xs)

            Button {
                onViewDetails()
            } label: {
                Text("View")
                    .lineLimit(1)
                    .fixedSize(horizontal: true, vertical: false)
            }
            .buttonStyle(TerminalButtonStyle(variant: .secondary, size: .compact))
            .fixedSize(horizontal: true, vertical: false)

            Button {
                Task {
                    let success = await onAcceptRole(roleID)
                    if success {
                        onDismiss()
                    }
                }
            } label: {
                Text("Accept")
                    .lineLimit(1)
                    .fixedSize(horizontal: true, vertical: false)
            }
            .buttonStyle(TerminalButtonStyle(variant: .primary, size: .compact))
            .fixedSize(horizontal: true, vertical: false)
        }
    }

    func failedContent(errorMessage: String?) -> some View {
        HStack(spacing: Spacing.s) {
            Text(errorMessage ?? "Step failed — open task for details")
                .font(Typography.termSm)
                .foregroundStyle(Colors.textSecondary)
                .lineLimit(2)
                .truncationMode(.tail)

            Spacer(minLength: Spacing.xs)

            Button {
                onViewDetails()
            } label: {
                Text("Open")
                    .lineLimit(1)
                    .fixedSize(horizontal: true, vertical: false)
            }
            .buttonStyle(TerminalButtonStyle(variant: .secondary, size: .compact))
            .fixedSize(horizontal: true, vertical: false)
        }
    }

    var taskDoneContent: some View {
        HStack(spacing: Spacing.s) {
            Text("All roles completed — ready for final review")
                .font(Typography.termSm)
                .foregroundStyle(Colors.textSecondary)
                .lineLimit(2)
                .truncationMode(.tail)

            Spacer(minLength: Spacing.xs)

            if case .taskDone(let taskID, _) = notification {
                Button {
                    onViewDetails()
                } label: {
                    Text("Review")
                        .lineLimit(1)
                        .fixedSize(horizontal: true, vertical: false)
                }
                .buttonStyle(TerminalButtonStyle(variant: .primary, size: .compact))
                .fixedSize(horizontal: true, vertical: false)

                Button {
                    Task {
                        let success = await onAcceptTask(taskID)
                        if success {
                            onDismiss()
                        }
                    }
                } label: {
                    Text("Accept")
                        .lineLimit(1)
                        .fixedSize(horizontal: true, vertical: false)
                }
                .buttonStyle(TerminalButtonStyle(variant: .secondary, size: .compact))
                .fixedSize(horizontal: true, vertical: false)
            }
        }
    }

    /// Informational pointer: shows the held command and navigates to the task,
    /// where the Allow/Deny/Always + "Ask AI" card (the single source of truth) lives.
    func bashApprovalContent(command: String) -> some View {
        HStack(spacing: Spacing.s) {
            Text("$ \(command)")
                .font(Typography.termSm)
                .foregroundStyle(Colors.textPrimary)
                .textSelection(.enabled)
                .lineLimit(1)
                .truncationMode(.middle)
                .padding(.horizontal, Spacing.s)
                .padding(.vertical, Spacing.xs)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(Colors.surfaceElevatedSubtle)
                .overlay(
                    Rectangle()
                        .strokeBorder(Colors.borderSubtle.opacity(0.55), lineWidth: Spacing.hairline)
                )

            Button {
                onViewDetails()
            } label: {
                Text("Approve")
                    .lineLimit(1)
                    .fixedSize(horizontal: true, vertical: false)
            }
            .buttonStyle(TerminalButtonStyle(variant: .secondary, size: .compact))
            .fixedSize(horizontal: true, vertical: false)
        }
    }

    /// Informational pointer, and deliberately WITHOUT the arguments: the whole document is
    /// the thing that has to be read before allowing an outbound call, and a two-line banner
    /// is not where anything is read. It names the tool and the server, and opens the task.
    func mcpApprovalContent(toolName: String, serverName: String) -> some View {
        HStack(spacing: Spacing.s) {
            Text("\(toolName) — \(serverName)")
                .font(Typography.termSm)
                .foregroundStyle(Colors.textPrimary)
                .textSelection(.enabled)
                .lineLimit(1)
                .truncationMode(.middle)
                .padding(.horizontal, Spacing.s)
                .padding(.vertical, Spacing.xs)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(Colors.surfaceElevatedSubtle)
                .overlay(
                    Rectangle()
                        .strokeBorder(Colors.borderSubtle.opacity(0.55), lineWidth: Spacing.hairline)
                )

            Button {
                onViewDetails()
            } label: {
                Text("Review")
                    .lineLimit(1)
                    .fixedSize(horizontal: true, vertical: false)
            }
            .buttonStyle(TerminalButtonStyle(variant: .secondary, size: .compact))
            .fixedSize(horizontal: true, vertical: false)
        }
    }

    /// Informational pointer to the task feed's computer-use card, which carries
    /// the screenshot preview and Allow/Deny controls.
    func computerUseApprovalContent(actionSummary: String, targetApp: String?) -> some View {
        let label = if let targetApp, !targetApp.isEmpty {
            "\(actionSummary) — \(targetApp)"
        } else {
            actionSummary
        }
        return HStack(spacing: Spacing.s) {
            Text(label)
                .font(Typography.termSm)
                .foregroundStyle(Colors.textPrimary)
                .textSelection(.enabled)
                .lineLimit(1)
                .truncationMode(.middle)
                .padding(.horizontal, Spacing.s)
                .padding(.vertical, Spacing.xs)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(Colors.surfaceElevatedSubtle)
                .overlay(
                    Rectangle()
                        .strokeBorder(Colors.borderSubtle.opacity(0.55), lineWidth: Spacing.hairline)
                )

            Button {
                onViewDetails()
            } label: {
                Text("Review")
                    .lineLimit(1)
                    .fixedSize(horizontal: true, vertical: false)
            }
            .buttonStyle(TerminalButtonStyle(variant: .secondary, size: .compact))
            .fixedSize(horizontal: true, vertical: false)
        }
    }

    var timedOutContent: some View {
        HStack(spacing: Spacing.s) {
            Text("Run exceeded time limit and was paused")
                .font(Typography.termSm)
                .foregroundStyle(Colors.textSecondary)
                .lineLimit(1)
                .truncationMode(.tail)

            Spacer(minLength: Spacing.xs)

            Button {
                onViewDetails()
            } label: {
                Text("View")
                    .lineLimit(1)
                    .fixedSize(horizontal: true, vertical: false)
            }
            .buttonStyle(TerminalButtonStyle(variant: .secondary, size: .compact))
            .fixedSize(horizontal: true, vertical: false)
        }
    }

    // MARK: - Helpers

    /// On success the draft is cleared and NOTHING is dismissed: the orchestrator's
    /// `answerSupervisorQuestion` already retired this banner's dismissal and un-marked
    /// the task "seen", and `WatchtowerView`'s `onSubmitAnswer` refreshed the inbox
    /// synchronously after it — so the answered banner is gone before this closure runs.
    /// Calling `onDismiss()` here re-inserted the key the orchestrator had just retired
    /// (`WatchtowerView.dismissNotification`) and re-marked the task read, which left a
    /// text-keyed escalation dismissal standing for the NEXT same-text question.
    /// Asks the role to re-ask as a form. Anything already typed rides along as the note, so
    /// the field is cleared on success exactly as a submitted answer clears it.
    func requestQuestionnaire(stepID: String) {
        isSubmitting = true
        Task {
            let success = await onRequestQuestionnaire(stepID, answerText)
            await MainActor.run {
                isSubmitting = false
                if success { answerText = "" }
            }
        }
    }

    func submitAnswer(stepID: String) {
        guard canSubmitAnswer else { return }

        isSubmitting = true
        Task {
            let success = await onSubmitAnswer(stepID, answerText, answerAttachments, answerClippedTexts.texts)
            await MainActor.run {
                isSubmitting = false
                if success {
                    answerText = ""
                    answerAttachments = []
                    answerClippedTexts = []
                }
            }
        }
    }
}
