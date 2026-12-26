import SwiftUI

// MARK: - Quick Capture Panel Content Factory

/// View-layer builder injected into `QuickCaptureController.panelContentBuilder`
/// from `AppDependencyWiring.wire(...)`, keeping `Services/Platform/` decoupled
/// from `QuickCaptureFormView` and `QuickCapturePanelThemeHost`.
@MainActor
enum QuickCapturePanelContentFactory {

    static func makeContentView(_ request: QuickCapturePanelContentRequest) -> AnyView {
        AnyView(
            QuickCapturePanelThemeHost {
                QuickCaptureFormView(
                    mode: request.mode,
                    formState: request.formState,
                    selectedTarget: request.selectedTarget,
                    targetTaskID: request.targetTaskID,
                    onSelectTarget: request.onSelectTarget,
                    onSubmit: request.onSubmit,
                    onCancel: request.onCancel,
                    onSelectQuestion: request.onSelectQuestion,
                    onRequestQuestionnaire: request.onRequestQuestionnaire
                )
            }
            .environment(request.store)
            .environment(request.store.configuration)
            .environment(request.store.streamingPreviewManager)
            .environment(request.store.contextFill)
            .environment(request.dictation)
        )
    }
}
