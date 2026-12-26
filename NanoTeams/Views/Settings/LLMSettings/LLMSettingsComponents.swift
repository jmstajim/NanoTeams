import SwiftUI

// MARK: - Connection Status

/// Shared state enum for LLM server connection checks — rendered by `LLMConnectionStatusPill`.
enum LLMConnectionStatus {
    case idle
    case checking
    case success
    case failure

    /// Tokens, not resolved colours — a `static let` holding `Colors.x` freezes the theme active
    /// at first access (CLAUDE.md #249).
    private static let badgeMap: [LLMConnectionStatus: (label: String, glyph: String,
                                                        color: KeyPath<ThemePalette, UInt64>,
                                                        tint: KeyPath<ThemePalette, UInt64>)] = [
        .success: ("Connected", TerminalGlyph.done, \.success, \.successTint),
        .failure: ("Failed", TerminalGlyph.failed, \.error, \.errorTint),
    ]

    var badgeMetadata: (label: String, glyph: String, color: Color, tint: Color)? {
        guard let b = Self.badgeMap[self] else { return nil }
        return (b.label, b.glyph, Colors.themed(b.color), Colors.themed(b.tint))
    }
}

struct LLMConnectionStatusPill: View {
    let status: LLMConnectionStatus

    var body: some View {
        if status == .checking {
            HStack(spacing: Spacing.xs) {
                NTMSLoader(font: Typography.captionSemibold, color: Colors.accent)
                Text("Testing")
            }
            .font(Typography.captionSemibold)
            .foregroundStyle(Colors.accent)
            .padding(.horizontal, Spacing.medium)
            .padding(.vertical, Spacing.xs)
            .background(Colors.accentTint)
            .overlay(
                Rectangle()
                    .strokeBorder(Colors.accentBorder, lineWidth: Spacing.hairline)
            )
        } else if let meta = status.badgeMetadata {
            HStack(spacing: Spacing.xs) {
                StatusGlyph(glyph: meta.glyph, color: meta.color, font: Typography.captionSemibold)
                Text(meta.label)
            }
            .font(Typography.captionSemibold)
            .foregroundStyle(meta.color)
            .padding(.horizontal, Spacing.medium)
            .padding(.vertical, Spacing.xs)
            .background(meta.tint)
            .overlay(
                Rectangle()
                    .strokeBorder(meta.color.opacity(0.45), lineWidth: Spacing.hairline)
            )
        }
    }
}

// MARK: - Stepper Row

/// LLM-card stepper row: label + `SettingsStepperControl` + optional caption.
/// No leading icon and no hover shell — that's the General-card style covered
/// by `SettingsStepperRow`. The only LLM-specific bit here is the inline
/// caption support; the value cell + Stepper come from the shared atom.
struct LLMStepperSettingsRow: View {
    let title: String
    @Binding var value: Int
    let range: ClosedRange<Int>
    var step: Int = 1
    var caption: String? = nil
    var info: String? = nil

    var body: some View {
        VStack(alignment: .leading, spacing: Spacing.xs) {
            HStack(spacing: Spacing.xs) {
                Text(title)
                    .font(Typography.subheadline)

                if let info, !info.isEmpty {
                    InfoTip(info, accessibilityLabel: "About \(title)")
                }

                Spacer()

                SettingsStepperControl(value: $value, range: range, step: step)
            }
            .infoTipHoverScope()

            if let caption {
                Text(caption)
                    .font(Typography.caption)
                    .foregroundStyle(Colors.textSecondary)
            }
        }
    }
}

// MARK: - Model Picker

/// Reusable model picker with a Refresh button.
///
/// Pure presentation — does NOT auto-fetch on appear. The parent card is
/// responsible for triggering `loadIfNeeded` via `.task(id:)` (so the
/// shared `ModelCatalog` can dedupe across surfaces). The Refresh button
/// always force-refreshes. When the user has picked a non-default model,
/// an inline X reset button appears next to the picker to restore the
/// default — mirrors the inline-clear pattern on URL / token fields.
struct LLMModelPickerSection: View {
    @Binding var modelName: String
    let availableModels: [String]
    let isFetching: Bool
    var emptyLabel: String = "Select a model"
    /// Whether the user can clear the selection back to `""` (both via the leading `emptyLabel`
    /// dropdown item — e.g. `"Use global: …"` — and via the inline clear `×` button). Disabled on
    /// root endpoints whose server chooses its own model (`LLMProvider.modelChosenByServer`), and
    /// kept enabled on override cards so the user can return to inheritance directly in the menu.
    var allowsClear: Bool = true
    /// Optional decoration for the SELECTED model, drawn between the picker and its reset button.
    ///
    /// Injected rather than owned, and optional so every existing call site renders exactly as
    /// before: what is worth saying about a model differs by surface — the benchmark shows the
    /// format and quantization it is about to measure, and no other picker has asked for anything.
    /// Same idiom as `BenchmarkRunCard.modePicker`.
    var accessory: AnyView?
    let onRefresh: () -> Void

    /// Leading empty/inheritance entry (always first when `allowsClear == true`, or while
    /// `modelName` is currently empty so the picker has a matching row), then a current-but-unlisted
    /// model, then the fetched model list.
    nonisolated static func buildModelOptions(
        modelName: String,
        availableModels: [String],
        emptyLabel: String,
        allowsClear: Bool
    ) -> [(value: String, label: String)] {
        var options: [(value: String, label: String)] = []
        let includeEmpty = allowsClear || modelName.isEmpty
        if includeEmpty {
            options.append(("", emptyLabel))
        }
        if !modelName.isEmpty && !availableModels.contains(modelName) {
            options.append((modelName, modelName))
        }
        for model in availableModels where !(includeEmpty && model.isEmpty) {
            options.append((model, model))
        }
        return options
    }

    private var modelOptions: [(value: String, label: String)] {
        Self.buildModelOptions(
            modelName: modelName,
            availableModels: availableModels,
            emptyLabel: emptyLabel,
            allowsClear: allowsClear)
    }

    var body: some View {
        HStack(spacing: Spacing.small) {
            Text("Model")
                .font(Typography.subheadline)
                .foregroundStyle(Colors.textSecondary)
            TerminalPicker(selection: $modelName, options: modelOptions, fillsWidth: true)

            if let accessory { accessory }

            if allowsClear, !modelName.isEmpty {
                Button {
                    modelName = ""
                } label: {
                    Image(systemName: "xmark")
                        .font(Typography.termXs)
                        .foregroundStyle(Colors.textSecondary)
                        .frame(width: 20, height: 20)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .help("Use default model")
                .accessibilityLabel("Reset to default model")
            }

            SettingsPillButton(
                title: "Refresh",
                icon: "arrow.clockwise",
                isLoading: isFetching,
                action: onRefresh
            )
            .disabled(isFetching)
        }
    }
}

// MARK: - Elevated Text Field

/// TextField with surfaceElevated background and an inline reset button
/// shown when the field's value differs from `defaultValue`.
/// Used inside settings cards for the Server URL field.
///
/// Two modes via `defaultValue`:
/// - `""` (default): the field's "default" is empty (= inherit from a
///   broader scope, e.g. override cards inheriting from global). The X
///   clears the field.
/// - non-empty: the field has a meaningful canonical default (e.g. the
///   global LLM URL has `http://127.0.0.1:1234`). The X restores that
///   value — the field is never genuinely empty in practice.
struct LLMElevatedTextField: View {
    let label: String
    @Binding var text: String
    var prompt: String?
    var defaultValue: String
    /// Fired on focus loss or Return — used by the global LLM card to
    /// auto-test connection so the user doesn't need to click Test
    /// Connection after editing the URL. The closure runs even when text
    /// hasn't changed (cheap; status pill confirms current reachability).
    var onCommit: (() -> Void)?

    @FocusState private var isFocused: Bool

    init(
        _ label: String,
        text: Binding<String>,
        prompt: String? = nil,
        defaultValue: String = "",
        onCommit: (() -> Void)? = nil
    ) {
        self.label = label
        self._text = text
        self.prompt = prompt
        self.defaultValue = defaultValue
        self.onCommit = onCommit
    }

    /// The binding the field writes through: only a value that DIFFERS from the one held.
    ///
    /// SwiftUI's `TextField` pushes its unchanged text back through its binding when it appears —
    /// a probe rendered 2026-11-30 recorded one write of `""` on first render, while the model
    /// picker and the provider picker beside it wrote nothing. A write is not free for every
    /// slot this field edits: one that keeps a setting a newer build wrote with a provider this
    /// build does not know reads ANY write as the person's change and replaces it (the global and
    /// Vision slots commit in their `didSet`, an override drops its kept value, the benchmark
    /// persists its in-memory seed), so the echo alone replaced the setting the line above the
    /// field says is kept, on merely opening the screen (DEBTS D-B41).
    static func changesOnly(of text: Binding<String>) -> Binding<String> {
        Binding(
            get: { text.wrappedValue },
            set: { newValue in
                guard newValue != text.wrappedValue else { return }
                text.wrappedValue = newValue
            })
    }

    var body: some View {
        TextField(label, text: Self.changesOnly(of: $text), prompt: prompt.map { Text($0) })
            .textFieldStyle(.plain)
            .textContentType(.URL)
            .autocorrectionDisabled()
            .font(Typography.mono)
            .focused($isFocused)
            .onSubmit { onCommit?() }
            .onChange(of: isFocused) { _, focused in
                // Focus left the field — treat as a commit. Skip when
                // gaining focus.
                if !focused { onCommit?() }
            }
            .inputSurface(.field) {
                EmptyView()
            } trailing: {
                if text != defaultValue {
                    Button {
                        text = defaultValue
                        // A reset IS an endpoint change, and it is the one that never
                        // passes through `onSubmit` / focus-loss — the X can be clicked
                        // without the field ever being focused. Endpoint-keyed views
                        // (`.task(id: llmEndpointGeneration)`) would otherwise keep
                        // serving the previous server's rows under the new address.
                        onCommit?()
                    } label: {
                        Image(systemName: "xmark")
                            .font(Typography.termXs)
                            .foregroundStyle(Colors.textSecondary)
                            .frame(width: 20, height: 20)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .help(defaultValue.isEmpty ? "Use default" : "Reset to \(defaultValue)")
                    .accessibilityLabel("Reset to default")
                }
            }
    }
}
