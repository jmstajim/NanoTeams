import SwiftUI

// MARK: - Command Palette View

/// Global command palette for quick navigation and actions
/// Command palette with typeahead search and keyboard navigation
struct CommandPaletteView: View {
    @Binding var selectedItem: MainLayoutView.NavigationItem?
    @Binding var isPresented: Bool
    var initialSearchText: String = ""
    @Environment(NTMSOrchestrator.self) var store
    @Environment(\.openWindow) private var openWindow

    @State private var searchText = ""
    @State private var hoveredCommandID: String?
    @FocusState private var isSearchFocused: Bool

    enum CommandCategory: String, CaseIterable {
        case navigate, create, workspace, recent
    }

    struct Command: Identifiable {
        let id: String
        let title: String
        let icon: String
        let shortcutHint: String?
        let category: CommandCategory
        let action: () -> Void
    }

    /// One terminal section in the palette — uppercase-mono header over its rows.
    struct CommandGroup: Identifiable {
        let category: CommandCategory
        let commands: [Command]
        var id: CommandCategory { category }
    }

    /// All commands in canonical order, before search filtering.
    private var allCommands: [Command] {
        var commands: [Command] = []

        commands.append(Command(id: "watchtower", title: "Go to Watchtower", icon: "binoculars", shortcutHint: "⌘1", category: .navigate) {
            selectedItem = .watchtower
        })
        commands.append(Command(id: "new-task", title: "Create New Task", icon: "plus.circle", shortcutHint: "⌘N", category: .create) {
            Task {
                if let taskID = await store.createTask(title: "New Task", supervisorTask: "TBD") {
                    await store.switchTask(to: taskID)
                    selectedItem = .task(taskID)
                }
            }
        })
        commands.append(Command(id: "settings", title: "Go to Settings", icon: "gear", shortcutHint: "⌘,", category: .workspace) {
            SettingsNavigation.open(using: openWindow)
        })
        commands.append(Command(id: "open-folder", title: "Open Work Folder...", icon: "folder.badge.plus", shortcutHint: "⌘O", category: .workspace) {
            NotificationCenter.default.post(name: .openProject, object: nil)
        })
        commands.append(Command(id: "close-folder", title: "Close Work Folder", icon: "xmark.circle", shortcutHint: "⇧⌘W", category: .workspace) {
            NotificationCenter.default.post(name: .closeProject, object: nil)
        })

        if let activeTask = store.activeTask {
            commands.insert(Command(id: "active-task", title: "Go to Active Task: \(activeTask.title)", icon: "hammer.circle", shortcutHint: "⌘3", category: .navigate) {
                selectedItem = .task(activeTask.id)
            }, at: 0)
        }

        // Inject recent projects for quick switching
        let recentURLs = NSDocumentController.shared.recentDocumentURLs.prefix(5)
        for url in recentURLs where url != store.workFolderURL {
            commands.append(Command(id: "recent-\(url.lastPathComponent)", title: "Open Recent: \(url.lastPathComponent)", icon: "folder", shortcutHint: nil, category: .recent) {
                Task { await store.openWorkFolder(url) }
            })
        }

        return commands
    }

    /// Search-filtered commands grouped into terminal sections (canonical category order).
    /// Computed ONCE per render in `body` (see the `let groups` binding there) — it
    /// rebuilds `allCommands`, which touches `NSDocumentController.recentDocumentURLs`
    /// and `store.activeTask`, so reading it more than once per keystroke would
    /// repeat that work.
    private var groupedCommands: [CommandGroup] {
        let filtered = searchText.isEmpty
            ? allCommands
            : allCommands.filter { $0.title.localizedCaseInsensitiveContains(searchText) }
        return CommandCategory.allCases.compactMap { category in
            let matches = filtered.filter { $0.category == category }
            return matches.isEmpty ? nil : CommandGroup(category: category, commands: matches)
        }
    }

    private func commandRow(_ command: Command, isDefaultSubmit: Bool) -> some View {
        let isHovered = hoveredCommandID == command.id
        let isHighlighted = isHovered || (hoveredCommandID == nil && isDefaultSubmit)
        return Button {
            command.action()
            isPresented = false
        } label: {
            HStack(spacing: Spacing.small) {
                Image(systemName: command.icon)
                    .font(Typography.termSm)
                    .frame(width: 18)
                    .foregroundStyle(isHighlighted ? Colors.accent : Colors.textSecondary)
                Text(command.title)
                    .font(Typography.termSm)
                    .foregroundStyle(Colors.textPrimary)
                    .lineLimit(1)
                    .truncationMode(.tail)
                Spacer(minLength: Spacing.small)
                if isDefaultSubmit {
                    Text("↩")
                        .font(Typography.term2xs)
                        .lineLimit(1)
                        .monospacedDigit()
                        .foregroundStyle(Colors.accent)
                }
                if let hint = command.shortcutHint {
                    Text(hint)
                        .font(Typography.term2xs)
                        .lineLimit(1)
                        .monospacedDigit()
                        .foregroundStyle(isHighlighted ? Colors.textPrimary : Colors.textSecondary)
                }
            }
            .padding(.horizontal, Spacing.medium)
            .padding(.vertical, Spacing.xsPlus)
            .background(
                isHighlighted ? Colors.accentTint : Colors.surfacePrimary,
                ignoresSafeAreaEdges: []
            )
            .overlay(alignment: .leading) {
                Rectangle()
                    .fill(isHighlighted ? Colors.accent : Color.clear)
                    .frame(width: 2)
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { hovering in
            if hovering {
                hoveredCommandID = command.id
            } else if hoveredCommandID == command.id {
                hoveredCommandID = nil
            }
        }
    }

    var body: some View {
        // Compute the search pipeline ONCE per render. `groupedCommands` rebuilds
        // `allCommands` (recent-documents lookup + active-task read) every access,
        // so deriving both the empty-state check and the flat Enter-target list
        // from one binding avoids running it 2–3× per keystroke.
        let groups = groupedCommands
        let flat = groups.flatMap(\.commands)
        let firstCommandID = flat.first?.id
        return VStack(spacing: 0) {
            HStack(spacing: Spacing.small) {
                PromptMarker(cursor: false)
                // A full-width surfaceCard header over a divider, not a boxed field; the prompt
                // marker and the divider are its chrome.
                // ds:allow-custom-input palette prompt line, deliberately unboxed
                TextField("type a command…", text: $searchText)
                    .textFieldStyle(.plain)
                    .font(Typography.termMd)
                    .foregroundStyle(Colors.textPrimary)
                    .focused($isSearchFocused)
                    .onSubmit {
                        if let firstCommand = flat.first {
                            firstCommand.action()
                            isPresented = false
                        }
                    }

                Text("↩ run")
                    .font(Typography.term2xs)
                    .lineLimit(1)
                    .monospacedDigit()
                    .foregroundStyle(Colors.textSecondary)

                Text("ESC")
                    .font(Typography.term2xs)
                    .lineLimit(1)
                    .tracking(Typography.labelTracking)
                    .foregroundStyle(Colors.textSecondary)

                CloseButton { isPresented = false }
                    .keyboardShortcut(.cancelAction)
                    .accessibilityLabel("Close command palette")
            }
            .padding(.horizontal, Spacing.medium)
            .padding(.vertical, Spacing.small)
            .background(Colors.surfaceCard)

            TerminalDivider()

            if flat.isEmpty {
                VStack(spacing: Spacing.small) {
                    Image(systemName: "magnifyingglass")
                        .font(Typography.termXl)
                        .foregroundStyle(Colors.textSecondary)
                        .accessibilityHidden(true)
                    Text("No commands found")
                        .font(Typography.termMd)
                        .foregroundStyle(Colors.textPrimary)
                    Text("Try a different search term")
                        .font(Typography.termXs)
                        .foregroundStyle(Colors.textSecondary)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 1) {
                        ForEach(groups) { group in
                            let isFirstGroup = group.category == groups.first?.category
                            HStack {
                                Text(group.category.rawValue.uppercased())
                                    .font(Typography.term2xs.weight(.semibold))
                                    .tracking(Typography.labelTracking)
                                    .foregroundStyle(Colors.textSecondary)
                                    .lineLimit(1)
                                    .fixedSize()
                                    .accessibilityAddTraits(.isHeader)
                                Spacer(minLength: 0)
                            }
                            .padding(.horizontal, Spacing.medium)
                            .padding(.top, isFirstGroup ? Spacing.xs : Spacing.medium)
                            .padding(.bottom, Spacing.xxs)

                            ForEach(group.commands) { command in
                                commandRow(
                                    command,
                                    isDefaultSubmit: command.id == firstCommandID
                                )
                            }
                        }
                    }
                    .padding(.bottom, Spacing.xs)
                }
            }
        }
        .frame(minWidth: 460, idealWidth: 520, maxWidth: 620)
        .frame(minHeight: 300, idealHeight: 340, maxHeight: 500)
        .background(Colors.surfacePrimary)
        .overlay(
            Rectangle()
                .strokeBorder(Colors.borderStrong, lineWidth: Spacing.hairline)
        )
        .onAppear {
            if searchText.isEmpty, !initialSearchText.isEmpty {
                searchText = initialSearchText
            }
            isSearchFocused = true
        }
        .onExitCommand {
            isPresented = false
        }
    }
}

// MARK: - Previews

#Preview("Default") {
    @Previewable @State var store = PreviewStore.make()
    @Previewable @State var selected: MainLayoutView.NavigationItem? = .watchtower
    @Previewable @State var isPresented = true
    CommandPaletteView(selectedItem: $selected, isPresented: $isPresented)
        .environment(store)
        .fontDesign(.monospaced)
        .frame(width: 560, height: 400)
}

#Preview("With Search") {
    @Previewable @State var store = PreviewStore.make()
    @Previewable @State var selected: MainLayoutView.NavigationItem? = nil
    @Previewable @State var isPresented = true
    CommandPaletteView(selectedItem: $selected, isPresented: $isPresented, initialSearchText: "task")
        .environment(store)
        .fontDesign(.monospaced)
        .frame(width: 560, height: 400)
}
