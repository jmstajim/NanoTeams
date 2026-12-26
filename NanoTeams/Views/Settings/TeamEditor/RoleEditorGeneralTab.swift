import SwiftUI

// MARK: - General Tab

struct RoleEditorGeneralTab: View {
    @Binding var editorState: RoleEditorState
    let isEditingSupervisor: Bool

    private var resolvedIconForeground: Color {
        Color(hex: editorState.roleIconColor) ?? Colors.textOnAccent
    }

    private var resolvedIconBackground: Color {
        Color(hex: editorState.roleIconBackground) ?? Colors.accent
    }

    var body: some View {
        ScrollView {
            VStack(spacing: Spacing.small) {
                SettingsCard(header: "Identity") {
                    VStack(alignment: .leading, spacing: Spacing.small) {
                        HStack(spacing: Spacing.medium) {
                            IconPickerButton(
                                selectedIcon: $editorState.roleIcon,
                                iconForeground: resolvedIconForeground,
                                iconBackground: resolvedIconBackground
                            )

                            TextField("Role Name", text: $editorState.roleName)
                                .textFieldStyle(.plain)
                                .terminalField()
                        }

                        ColorPaletteRow(selectedHex: $editorState.roleIconBackground, label: "Icon Color")
                    }
                }

                if !isEditingSupervisor {
                    SettingsCard(
                        header: "Execution",
                        // Says what the stretch CANNOT do, not which tools it holds. "read-only
                        // tools" understated it the moment `bash` joined the phase: a user
                        // reading that would not expect a shell to run at all, and the honest
                        // reassurance is the mechanism (the sandbox blocks its writes), not a
                        // tool list that goes stale on the next admission.
                        info: "When enabled, the role first explores the work folder and records "
                            + "what it found with update_scratchpad; implementation then starts "
                            + "from those notes. Nothing in that stretch can change your files — "
                            + "bash included, which runs there with sandbox writes blocked. Costs "
                            + "extra turns — worth it for roles that write code."
                    ) {
                        Toggle("Planning phase", isOn: $editorState.usePlanningPhase)
                            .toggleStyle(.terminal)
                    }
                }
            }
            .padding(Spacing.medium)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        .background(Colors.surfacePrimary)
    }
}

// MARK: - Color Palette Row

/// Compact row of curated color circles for selecting a hex color.
private struct ColorPaletteRow: View {
    @Binding var selectedHex: String
    let label: String
    var body: some View {
        HStack(spacing: Spacing.small) {
            Text(label)
                .font(Typography.subheadline)
                .foregroundStyle(Colors.textSecondary)
                .lineLimit(1)
                .fixedSize(horizontal: true, vertical: false)
                .frame(minWidth: 88, alignment: .leading)

            ScrollView(.horizontal) {
                HStack(spacing: Spacing.xs) {
                    ForEach(Colors.pickerPalette, id: \.hex) { item in
                        colorCircle(item: item)
                    }
                }
                .padding(.vertical, Spacing.xxs)
            }
            .scrollIndicators(.never)
        }
    }

    private func colorCircle(item: (name: String, hex: String)) -> some View {
        let isWhite = item.hex == "#FFFFFF"
        let isLight = Colors.lightPaletteHexColors.contains(item.hex)
        let isSelected = selectedHex == item.hex
        let fillColor = Color(hex: item.hex) ?? Colors.textSecondary

        return Button {
            selectedHex = item.hex
        } label: {
            Rectangle()
                .fill(fillColor)
                .frame(width: 20, height: 20)
                .overlay {
                    if isWhite {
                        Rectangle().strokeBorder(Colors.borderSubtle, lineWidth: 1)
                    }
                }
                .overlay {
                    if isSelected {
                        Image(systemName: "checkmark")
                            .font(Typography.term2xs.weight(.bold))
                            .foregroundStyle(isLight ? Colors.textPrimary : Colors.textOnAccent)
                    }
                }
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help(item.name)
    }
}
// MARK: - Preview

#Preview {
    @Previewable @State var state = RoleEditorState(
        roleName: "Software Engineer",
        roleIcon: "laptopcomputer",
        roleIconColor: "#4FB985",
        roleIconBackground: "#F6F1EB"
    )
    RoleEditorGeneralTab(editorState: $state, isEditingSupervisor: false)
        .fontDesign(.monospaced)
        .background(Colors.surfacePrimary)
        .frame(width: 500, height: 400)
}
