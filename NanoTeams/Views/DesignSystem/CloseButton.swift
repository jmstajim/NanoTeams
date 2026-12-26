import SwiftUI

/// Squared `xmark` close button used by overlay surfaces (Quick Capture panel,
/// modal sheets). Defaults to an 18×18 hairline tile in `Colors.surfaceElevated`;
/// pass `bordered: false` for a borderless 20×20 icon cell that stays transparent
/// at rest and highlights with `Colors.surfaceHover` on hover.
struct CloseButton: View {
    var bordered: Bool = true
    let action: () -> Void

    @State private var isHovered: Bool

    init(bordered: Bool = true, action: @escaping () -> Void) {
        self.bordered = bordered
        self.action = action
        self._isHovered = State(initialValue: false)
    }

    #if DEBUG
    /// Test seam so `CloseButtonSafeAreaTests` can inspect the rendered hovered
    /// `CALayer` geometry of `bordered: false` inside `QuickCapturePanel` without
    /// moving the real desktop pointer.
    init(bordered: Bool = true, _testInitialHovered: Bool, action: @escaping () -> Void) {
        self.bordered = bordered
        self.action = action
        self._isHovered = State(initialValue: _testInitialHovered)
    }
    #endif

    private var cellSize: CGFloat { bordered ? 18 : 20 }

    private var backgroundFill: Color {
        if isHovered { return Colors.surfaceHover }
        return bordered ? Colors.surfaceElevated : Color.clear
    }

    var body: some View {
        Button {
            isHovered = false
            action()
        } label: {
            Image(systemName: "xmark")
                .font(Typography.term2xs.weight(.semibold))
                .foregroundStyle(isHovered ? Colors.textPrimary : Colors.textSecondary)
                .frame(width: cellSize, height: cellSize)
                .background(backgroundFill, ignoresSafeAreaEdges: [])
                .overlay {
                    if bordered {
                        Rectangle()
                            .strokeBorder(Colors.borderSubtle, lineWidth: Spacing.hairline)
                    }
                }
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .trackHover($isHovered)
        .onDisappear { isHovered = false }
        .fixedSize()
    }
}

#Preview {
    HStack(spacing: Spacing.medium) {
        CloseButton(action: {})
        CloseButton(bordered: false, action: {})
    }
    .padding()
    .background(Colors.surfacePrimary)
    .fontDesign(.monospaced)
}
