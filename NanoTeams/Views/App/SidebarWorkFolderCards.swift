import SwiftUI
import AppKit

// MARK: - Work Folder Cards

extension SidebarView {

    /// No-folder state — compact single-line strip with `open` and `storage` actions.
    var defaultStorageCard: some View {
        HStack(spacing: Spacing.xsPlus) {
            Image(systemName: "folder")
                .font(Typography.termSm)
                .foregroundStyle(Colors.textSecondary)
                .frame(width: 16, alignment: .center)
                .accessibilityHidden(true)
            Text("No folder")
                .font(Typography.termSm)
                .foregroundStyle(Colors.textSecondary)
                .lineLimit(1)
            Spacer(minLength: Spacing.xs)
            Button {
                if !NSWorkspace.shared.selectFile(nil, inFileViewerRootedAtPath: NTMSOrchestrator.defaultStorageURL.path) {
                    store.lastErrorMessage = "Could not open storage folder"
                }
            } label: {
                Text("storage")
                    .font(Typography.termXs)
                    .lineLimit(1)
                    .foregroundStyle(Colors.textSecondary)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help("Show default storage in Finder")
            Button { isPresentingFolderPicker = true } label: {
                Text("open")
            }
            .buttonStyle(.terminalGhostCompact)
            .accessibilityHint("Choose a folder to open as the work folder")
        }
        .padding(.horizontal, SidebarNavRowMetrics.chromeHInset)
        .padding(.vertical, Spacing.xsPlus)
        .frame(maxWidth: .infinity, alignment: .leading)
        .overlay(alignment: .bottom) { TerminalDivider() }
    }

    /// Active work-folder strip — single-line row with folder name (full path
    /// on hover), quiet inline generation spinner, ⋯ actions menu, and in-place
    /// folder-context popover.
    func projectInfoCard(folder: URL) -> some View {
        SidebarWorkFolderCardRow(
            folder: folder,
            recentProjects: Array(recentProjects.prefix(5)),
            onOpenOther: { isPresentingFolderPicker = true },
            onCloseProject: { handleCloseProject() }
        )
    }
}

// MARK: - Active Work Folder Row & Context Popover

/// Extracted so local popover presentation state (`isShowingContext`) never
/// triggers a `SidebarView.body` re-evaluation when opened or dismissed.
private struct SidebarWorkFolderCardRow: View {
    let folder: URL
    let recentProjects: [URL]
    let onOpenOther: @MainActor () -> Void
    let onCloseProject: @MainActor () -> Void

    @Environment(NTMSOrchestrator.self) private var store
    @Environment(\.openWindow) private var openWindow
    @State private var isShowingContext = false

    var body: some View {
        let context = store.workFolder?.settings.context ?? ""
        let hasContext = !context.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        let isGenerating = store.isGeneratingWorkFolderContext

        HStack(alignment: .center, spacing: Spacing.xs) {
            Button {
                NSWorkspace.shared.selectFile(nil, inFileViewerRootedAtPath: folder.path)
            } label: {
                HStack(spacing: Spacing.xsPlus) {
                    Image(systemName: "folder")
                        .font(Typography.termSm)
                        .foregroundStyle(Colors.textSecondary)
                        .frame(width: 16, alignment: .center)
                        .accessibilityHidden(true)
                    Text(folder.lastPathComponent)
                        .font(Typography.termBase.weight(.semibold))
                        .foregroundStyle(Colors.textPrimary)
                        .lineLimit(1)
                        .truncationMode(.tail)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help(folder.path)

            Spacer(minLength: Spacing.xs)

            if isGenerating {
                NTMSLoader(font: Typography.termXs, color: Colors.accent, allowGlitch: false)
                    .help("Generating folder context… — open menu to cancel")
            }

            Menu {
                Button {
                    NSWorkspace.shared.selectFile(nil, inFileViewerRootedAtPath: folder.path)
                } label: {
                    Label("Reveal in Finder", systemImage: "arrow.right.circle")
                }
                if let coordinator = store.searchIndexCoordinator {
                    Button {
                        Task { await coordinator.rebuild() }
                    } label: {
                        Label(
                            coordinator.isBuilding ? "Rebuilding Index…" : "Rebuild Search Index",
                            systemImage: "arrow.clockwise"
                        )
                    }
                    .disabled(coordinator.isBuilding)
                }
                Divider()
                if isGenerating {
                    if hasContext {
                        Button { isShowingContext = true } label: {
                            Label("View Folder Context…", systemImage: "doc.text")
                        }
                    }
                    Button {
                        store.cancelWorkFolderContextGeneration()
                    } label: {
                        Label("Cancel Context Generation", systemImage: "stop")
                    }
                } else if hasContext {
                    Button { isShowingContext = true } label: {
                        Label("View Folder Context…", systemImage: "doc.text")
                    }
                    Button {
                        store.startGeneratingWorkFolderContext()
                    } label: {
                        Label("Regenerate Folder Context", systemImage: "cpu")
                    }
                } else {
                    Button {
                        store.startGeneratingWorkFolderContext()
                    } label: {
                        Label("Generate Folder Context", systemImage: "cpu")
                    }
                }
                Divider()
                if !recentProjects.isEmpty {
                    ForEach(recentProjects, id: \.self) { url in
                        Button {
                            Task { await store.openWorkFolder(url) }
                        } label: {
                            Label(url.lastPathComponent, systemImage: "folder")
                        }
                        .disabled(url == store.workFolderURL)
                    }
                    Divider()
                }
                Button(action: onOpenOther) {
                    Label("Open Other...", systemImage: "folder.badge.plus")
                }
                Divider()
                Button(role: .destructive, action: onCloseProject) {
                    Label("Close Work Folder", systemImage: "xmark.circle")
                }
                Divider()
                Button {
                    SettingsNavigation.open(tab: .workFolder, using: openWindow)
                } label: {
                    Label("Work Folder Settings", systemImage: "gearshape")
                }
            } label: {
                SidebarIconButton(icon: "ellipsis")
            }
            .menuStyle(.borderlessButton)
            .buttonStyle(.plain)
            .menuIndicator(.hidden)
        }
        .padding(.leading, SidebarNavRowMetrics.chromeHInset)
        // Shared single source of truth for the trailing ⋯ alignment: the card
        // pads to `menuTrailingInset` directly; the Autovisor nav row reaches the
        // same x as chrome inset + a derived nudge. See `SidebarNavRowMetrics`.
        .padding(.trailing, SidebarNavRowMetrics.menuTrailingInset)
        .padding(.vertical, Spacing.xsPlus)
        .frame(maxWidth: .infinity, alignment: .leading)
        .overlay(alignment: .bottom) { TerminalDivider() }
        .onChange(of: folder) { _, _ in
            isShowingContext = false
        }
        .terminalPopover(isPresented: $isShowingContext, arrowEdge: .trailing) {
            FolderContextPopover(
                context: context,
                hasContext: hasContext,
                isGenerating: isGenerating,
                onGenerate: { store.startGeneratingWorkFolderContext() },
                onCancel: { store.cancelWorkFolderContextGeneration() },
                onEditInSettings: {
                    isShowingContext = false
                    SettingsNavigation.open(tab: .workFolder, using: openWindow)
                }
            )
        }
    }
}

/// Compact read-only viewer for the active work folder's generated context.
/// Uses plain selectable `Text` inside a `ScrollView` (no `TextEditor`/`NSScrollView`
/// and no `.focusable()`/`.keyboardShortcut()`, keeping `CLAUDE.md #50` intact).
private struct FolderContextPopover: View {
    let context: String
    let hasContext: Bool
    let isGenerating: Bool
    let onGenerate: @MainActor () -> Void
    let onCancel: @MainActor () -> Void
    let onEditInSettings: @MainActor () -> Void

    private static let maxBodyHeight: CGFloat = 240
    @State private var measuredBodyHeight: CGFloat = 240

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: Spacing.xs) {
                MonoLabel(text: "Folder Context")
                Spacer(minLength: 0)
                if isGenerating && hasContext {
                    NTMSLoader(font: Typography.termXs, color: Colors.accent, allowGlitch: false)
                        .help("Regenerating folder context…")
                }
            }
            .padding(.horizontal, Spacing.medium)
            .padding(.vertical, Spacing.small)

            TerminalDivider()

            if hasContext {
                ScrollView {
                    Text(context)
                        .font(Typography.termSm)
                        .foregroundStyle(Colors.textPrimary)
                        .lineSpacing(2)
                        .textSelection(.enabled)
                        .fixedSize(horizontal: false, vertical: true)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(Spacing.medium)
                        .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { height in
                            if height > 0 { measuredBodyHeight = height }
                        }
                }
                .frame(height: min(max(measuredBodyHeight, 56), Self.maxBodyHeight))
            } else if isGenerating {
                HStack(spacing: Spacing.xs) {
                    NTMSLoader(font: Typography.termXs, color: Colors.accent, allowGlitch: false)
                    Text("Generating folder context…")
                        .font(Typography.termSm)
                        .foregroundStyle(Colors.textSecondary)
                }
                .padding(Spacing.medium)
                .frame(maxWidth: .infinity, alignment: .leading)
            } else {
                Text("No folder context yet.")
                    .font(Typography.termSm)
                    .foregroundStyle(Colors.textSecondary)
                    .padding(Spacing.medium)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }

            TerminalDivider()

            HStack(spacing: Spacing.small) {
                if isGenerating {
                    Button("Cancel", action: onCancel)
                        .buttonStyle(.terminalGhostCompact)
                } else {
                    Button(hasContext ? "Regenerate" : "Generate", action: onGenerate)
                        .buttonStyle(.terminalGhostCompact)
                }
                Spacer(minLength: Spacing.small)
                Button("Edit in Settings…", action: onEditInSettings)
                    .buttonStyle(.terminalGhostCompact)
            }
            .padding(.horizontal, Spacing.medium)
            .padding(.vertical, Spacing.small)
        }
        .frame(width: 380)
        .fixedSize(horizontal: false, vertical: true)
        .background(Colors.surfaceElevated)
        .fontDesign(.monospaced)
    }
}

// MARK: - Sidebar Icon Button

/// Compact flat square icon button with hover highlight. Shared by the work-folder
/// row and the Autovisor nav entry (both expose an ⋯ actions menu).
struct SidebarIconButton: View {
    let icon: String
    @State private var isHovered = false

    var body: some View {
        Image(systemName: icon)
            .font(Typography.caption)
            .foregroundStyle(isHovered ? Colors.textPrimary : Colors.textSecondary)
            .frame(width: 20, height: 20)
            .background(isHovered ? Colors.surfaceHover : Color.clear, ignoresSafeAreaEdges: [])
            .overlay(
                Rectangle()
                    .strokeBorder(isHovered ? Colors.borderStrong : .clear, lineWidth: Spacing.hairline)
            )
            .contentShape(Rectangle())
            .onHover { isHovered = $0 }
    }
}

// MARK: - Preview Helpers

// periphery:ignore - used in #Preview below
private func makeCardPreviewStore(folder: URL?) -> NTMSOrchestrator {
    let s = PreviewStore.make()
    s.workFolderURL = folder
    return s
}

// MARK: - Previews

#Preview("Sidebar — Default Storage Card") {
    @Previewable @State var store = makeCardPreviewStore(folder: NTMSOrchestrator.defaultStorageURL)
    @Previewable @State var taskState = TaskManagementState()
    @Previewable @State var selected: MainLayoutView.NavigationItem? = .watchtower
    SidebarView(taskState: taskState, selectedItem: $selected)
        .environment(store)
        .environment(store.engineState)
        .environment(store.configuration)
        .environment(store.streamingPreviewManager)
        .environment(LLMStatusMonitor())
        .frame(width: WindowLayout.sidebarIdealWidth, height: 500)
        .fontDesign(.monospaced)
}

#Preview("Sidebar — Work Folder Card Short Name") {
    @Previewable @State var store = makeCardPreviewStore(folder: URL(fileURLWithPath: "/Users/dev/MyApp"))
    @Previewable @State var taskState = TaskManagementState()
    @Previewable @State var selected: MainLayoutView.NavigationItem? = .watchtower
    SidebarView(taskState: taskState, selectedItem: $selected)
        .environment(store)
        .environment(store.engineState)
        .environment(store.configuration)
        .environment(store.streamingPreviewManager)
        .environment(LLMStatusMonitor())
        .frame(width: WindowLayout.sidebarIdealWidth, height: 500)
        .fontDesign(.monospaced)
}

#Preview("Sidebar — Work Folder Card Long Name") {
    @Previewable @State var store = makeCardPreviewStore(folder: URL(fileURLWithPath: "/Users/developer/Documents/VeryLongProjectNameThatWillTruncate"))
    @Previewable @State var taskState = TaskManagementState()
    @Previewable @State var selected: MainLayoutView.NavigationItem? = .watchtower
    SidebarView(taskState: taskState, selectedItem: $selected)
        .environment(store)
        .environment(store.engineState)
        .environment(store.configuration)
        .environment(store.streamingPreviewManager)
        .environment(LLMStatusMonitor())
        .frame(width: WindowLayout.sidebarIdealWidth, height: 500)
        .fontDesign(.monospaced)
}

#Preview("Folder Context Popover — Populated") {
    FolderContextPopover(
        context: """
        NanoTeams macOS SwiftUI workspace implementing multi-agent task orchestration with local OpenAI-compatible models.
        
        Key conventions:
        - Terminal design tokens live under NanoTeams/Views/DesignSystem/Tokens/.
        - State mutations go through NTMSOrchestrator; persistence lives under .nanoteams/.
        - Run focused XCTest suites before pushing changes.
        """,
        hasContext: true,
        isGenerating: false,
        onGenerate: {},
        onCancel: {},
        onEditInSettings: {}
    )
    .padding(Spacing.medium)
    .background(Colors.surfacePrimary)
}

#Preview("Folder Context Popover — Generating") {
    FolderContextPopover(
        context: "",
        hasContext: false,
        isGenerating: true,
        onGenerate: {},
        onCancel: {},
        onEditInSettings: {}
    )
    .padding(Spacing.medium)
    .background(Colors.surfacePrimary)
}
