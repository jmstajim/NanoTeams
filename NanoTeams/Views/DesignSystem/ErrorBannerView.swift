import SwiftUI

// MARK: - Error Banner View

/// Floating banner — appears at the top center like an iPhone notification.
/// Auto-dismisses after a timeout. Tap to dismiss immediately.
struct ErrorBannerView: View {
    let message: String
    var style: Style = .error
    var onDismiss: () -> Void = {}
    @State private var isHovered = false

    enum Style {
        case error, info

        var icon: String {
            switch self {
            case .error: "exclamationmark.triangle"
            case .info: "info.circle"
            }
        }

        var iconColor: Color {
            switch self {
            case .error: Colors.error
            case .info: Colors.neutral
            }
        }

        var fill: Color {
            switch self {
            case .error: Colors.errorTint
            case .info: Colors.neutralTint
            }
        }

        var border: Color {
            switch self {
            case .error: Colors.errorBorder
            case .info: Colors.neutralBorder
            }
        }
        var barColor: Color {
            switch self {
            case .error: Colors.error
            case .info: Colors.accent
            }
        }
    }

    var body: some View {
        HStack(spacing: Spacing.s) {
            Image(systemName: style.icon)
                .font(Typography.termBase.weight(.semibold))
                .foregroundStyle(style.iconColor)
                .accessibilityHidden(true)

            Text(message)
                .font(Typography.subheadlineMedium)
                .foregroundStyle(Colors.textPrimary)
                .lineLimit(2)
                .fixedSize(horizontal: false, vertical: true)

            Image(systemName: "xmark")
                .font(Typography.termXs.weight(.semibold))
                .foregroundStyle(isHovered ? Colors.textPrimary : Colors.textSecondary)
                .padding(.leading, Spacing.xs)
                .accessibilityHidden(true)
        }
        .padding(.horizontal, Spacing.m)
        .padding(.vertical, Spacing.s)
        .frame(maxWidth: 560)
        .background(style.fill, ignoresSafeAreaEdges: [])
        .background(Colors.surfaceCard, ignoresSafeAreaEdges: [])
        .overlay(alignment: .leading) {
            Rectangle()
                .fill(style.barColor)
                .frame(width: 2)
        }
        .overlay {
            Rectangle()
                .strokeBorder(isHovered ? style.barColor : style.border, lineWidth: Spacing.hairline)
        }
        .contentShape(Rectangle())
        .onHover { isHovered = $0 }
        .onTapGesture { onDismiss() }
        .accessibilityElement(children: .combine)
        .accessibilityLabel("\(style == .error ? "Error: " : "")\(message)")
        .accessibilityAddTraits(.isButton)
        .accessibilityHint("Tap to dismiss")
    }
}

// MARK: - Error Banner Modifier

/// ViewModifier that observes `NTMSOrchestrator.lastErrorMessage` and shows a floating
/// error banner at the top of the window with auto-dismiss.
struct ErrorBannerModifier: ViewModifier {
    @Environment(NTMSOrchestrator.self) private var store
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    @State private var displayedMessage: String?
    @State private var displayedStyle: ErrorBannerView.Style = .error
    @State private var dismissTask: Task<Void, Never>?

    private let autoDismissSeconds: Double = 4

    func body(content: Content) -> some View {
        content
            .overlay(alignment: .top) {
                if let message = displayedMessage {
                    ErrorBannerView(message: message, style: displayedStyle) {
                        dismiss()
                    }
                    .transition(.move(edge: .top).combined(with: .opacity))
                    .padding(.top, Spacing.s)
                    .padding(.horizontal, Spacing.m)
                }
            }
            .animation(reduceMotion ? nil : Animations.quick, value: displayedMessage)
            .onChange(of: store.lastErrorMessage) { _, newValue in
                guard let newValue, !newValue.isEmpty else { return }
                store.lastErrorMessage = nil
                show(newValue, style: .error)
            }
            .onChange(of: store.lastInfoMessage) { _, newValue in
                guard let newValue, !newValue.isEmpty else { return }
                store.lastInfoMessage = nil
                show(newValue, style: .info)
            }
    }

    private func show(_ message: String, style: ErrorBannerView.Style) {
        dismissTask?.cancel()
        displayedStyle = style
        displayedMessage = message
        dismissTask = Task { @MainActor in
            try? await Task.sleep(for: .seconds(autoDismissSeconds))
            guard !Task.isCancelled else { return }
            dismiss()
        }
    }

    private func dismiss() {
        dismissTask?.cancel()
        displayedMessage = nil
    }
}

// MARK: - View Extension

extension View {
    /// Adds a floating error banner that appears when `store.lastErrorMessage` is set.
    func errorBanner() -> some View {
        modifier(ErrorBannerModifier())
    }
}

#Preview("Error & Info Banners") {
    VStack(spacing: Spacing.m) {
        ErrorBannerView(message: "Could not open storage folder", style: .error)
        ErrorBannerView(message: "Search index rebuilt in 0.4s", style: .info)
    }
    .padding(Spacing.l)
    .frame(width: 480)
    .background(Colors.surfacePrimary)
    .fontDesign(.monospaced)
}
