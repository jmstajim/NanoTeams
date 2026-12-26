import SwiftUI

/// The `bash` Seatbelt sandbox folder access rules as one Folder × {Read, Write}
/// table. `BashSandboxPermissions` drives the macOS Seatbelt sandbox profile ONLY
/// (when sandbox confinement is enabled) — it does not govern the LLM judge.
///
/// Every read/write cell is a tappable `[x]`/`[ ]` chip except credential WRITE,
/// which is always blocked (a fixed dash). Always editable while the sandbox
/// details section is visible.
struct BashAccessRulesTable: View {
    @Binding var permissions: BashSandboxPermissions

    private enum Cell {
        case blocked
        case editable(Binding<Bool>)
    }

    var body: some View {
        Grid(alignment: .leading, horizontalSpacing: Spacing.large, verticalSpacing: Spacing.small) {
            GridRow {
                Text("Folder")
                    .font(Typography.caption)
                    .foregroundStyle(Colors.textSecondary)
                Text("Read")
                    .font(Typography.caption)
                    .foregroundStyle(Colors.textSecondary)
                    .gridColumnAlignment(.center)
                Text("Write")
                    .font(Typography.caption)
                    .foregroundStyle(Colors.textSecondary)
                    .gridColumnAlignment(.center)
            }

            row(name: "Work folder", subtitle: "Your project files",
                read: .editable($permissions.workFolderRead),
                write: .editable($permissions.workFolderWrite))
            row(name: "Temp directories", subtitle: "TMPDIR, /private/tmp",
                read: .editable($permissions.tempRead),
                write: .editable($permissions.tempWrite))
            row(name: "Credential stores", subtitle: "~/.ssh, ~/.aws, Keychain, .netrc, agent configs",
                read: .editable($permissions.credentialRead),
                write: .blocked)
            row(name: "Home folder", subtitle: "Your user folder (~), outside the project",
                read: .editable($permissions.homeRead),
                write: .editable($permissions.homeWrite))
            row(name: "Everything else", subtitle: "System paths outside home + the project",
                read: .editable($permissions.everythingElseRead),
                write: .editable($permissions.everythingElseWrite))
        }
    }

    private func row(name: String, subtitle: String, read: Cell, write: Cell) -> some View {
        GridRow {
            VStack(alignment: .leading, spacing: 1) {
                Text(name).font(Typography.subheadline)
                Text(subtitle)
                    .font(Typography.caption)
                    .foregroundStyle(Colors.textSecondary)
            }
            cell(read)
            cell(write)
        }
    }

    @ViewBuilder
    private func cell(_ cell: Cell) -> some View {
        switch cell {
        case .blocked:
            // Locked "off" — a muted dash, clearly not a toggle.
            glyphChip("—", foreground: Colors.textTertiary, background: .clear)
                .frame(maxWidth: .infinity)
                .help("Always blocked")
        case .editable(let binding):
            Button {
                binding.wrappedValue.toggle()
            } label: {
                glyphChip(
                    binding.wrappedValue ? "[x]" : "[ ]",
                    foreground: binding.wrappedValue ? Colors.accent : Colors.textTertiary,
                    background: Colors.surfaceElevated)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .frame(maxWidth: .infinity)
        }
    }

    private func glyphChip(_ text: String, foreground: Color, background: Color) -> some View {
        Text(text)
            .font(Typography.choiceMark)
            .foregroundStyle(foreground)
            .padding(.horizontal, Spacing.xs)
            .padding(.vertical, 2)
            .background(background)
            .overlay(
                Rectangle()
                    .strokeBorder(
                        background == .clear ? .clear : Colors.borderSubtle.opacity(0.55),
                        lineWidth: Spacing.hairline
                    )
            )
    }
}
