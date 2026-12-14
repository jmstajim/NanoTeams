import AppKit
import SwiftUI

// MARK: - Computer-use approval card list

/// The held computer-use action approval cards for `taskID`. Rendered at the activity-feed
/// level (like the bash approval cards) so the gate's in-loop await always has reachable
/// Allow/Deny buttons. Self-hides when nothing is held.
struct ComputerUseApprovalCardList: View {
    let taskID: Int
    let roleDefinitions: [TeamRoleDefinition]

    @Environment(NTMSOrchestrator.self) private var store

    nonisolated static func sortedRequests(
        for taskID: Int, from all: [TaskStepKey: ComputerUseApprovalRequest]
    ) -> [ComputerUseApprovalRequest] {
        all.filter { $0.key.taskID == taskID }
            .map(\.value)
            .sorted { $0.createdAt < $1.createdAt }
    }

    var body: some View {
        ForEach(Self.sortedRequests(for: taskID, from: store.computerUseApprovalRequests)) { request in
            ComputerUseApprovalCard(
                taskID: taskID,
                request: request,
                roleName: roleDefinitions.first(where: { $0.id == request.stepID })?.name ?? request.stepID)
        }
    }
}

// MARK: - Computer-use approval card

/// A computer-use action HELD by the gate awaiting the human's decision. Shows a preview of the
/// last screenshot so the Supervisor can see what the model is about to touch. Allow / Deny
/// resolve the gate's await directly (bypassing the model); "Always allow in <app>" also records
/// a per-run grant.
private struct ComputerUseApprovalCard: View {
    let taskID: Int
    let request: ComputerUseApprovalRequest
    let roleName: String

    @Environment(NTMSOrchestrator.self) private var store

    var body: some View {
        VStack(alignment: .leading, spacing: Spacing.xs) {
            HStack(alignment: .firstTextBaseline, spacing: Spacing.xxs) {
                Image(systemName: "cursorarrow.rays")
                    .foregroundStyle(Colors.warning)
                    .accessibilityHidden(true)
                Text("\(roleName) wants to control the screen")
                    .fixedSize(horizontal: false, vertical: true)
            }
            .font(Typography.termSm.weight(.semibold))
            .foregroundStyle(Colors.textPrimary)

            Text(request.actionSummary)
                .font(Typography.monoCaption)
                .foregroundStyle(Colors.textPrimary)
                .textSelection(.enabled)
                .lineLimit(3)
                .padding(Spacing.xs)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(Colors.surfaceOverlay)
                .overlay(
                    Rectangle()
                        .strokeBorder(Colors.borderSubtle.opacity(0.55), lineWidth: Spacing.hairline)
                )

            if let preview = previewImage {
                preview
                    .resizable()
                    .scaledToFit()
                    .frame(maxWidth: .infinity)
                    .frame(maxHeight: 200)
                    .overlay(
                        Rectangle().strokeBorder(Colors.borderSubtle.opacity(0.55), lineWidth: Spacing.hairline))
            }

            ApprovalActionRow(
                grant: request.offerAlways ? request.targetApp.map { ApprovalGrant(label: "Always allow in \($0)") } : nil,
                onAllow: { resolve(.allow) },
                onDeny: { resolve(.deny) },
                onAlways: { resolve(.alwaysAllowApp) })
        }
        .padding(Spacing.s)
        .padding(.leading, 2)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Colors.surfaceElevated)
        .overlay(alignment: .leading) {
            Rectangle()
                .fill(Colors.warning)
                .frame(width: 2)
        }
    }

    private var previewImage: Image? {
        guard let b64 = request.screenshotBase64,
              let data = Data(base64Encoded: b64),
              let ns = NSImage(data: data) else { return nil }
        return Image(nsImage: ns)
    }

    private func resolve(_ choice: ComputerUseApprovalChoice) {
        store.resolveComputerUseApproval(
            taskID: taskID, stepID: request.stepID, actionKey: request.actionKey, choice: choice)
    }
}

// periphery:ignore - used in #Preview macro below
private func computerUsePreviewScreenshotBase64(targetX: Int, targetY: Int) -> String? {
    let width = 320
    let height = 180
    guard let rep = NSBitmapImageRep(
        bitmapDataPlanes: nil,
        pixelsWide: width,
        pixelsHigh: height,
        bitsPerSample: 8,
        samplesPerPixel: 4,
        hasAlpha: true,
        isPlanar: false,
        colorSpaceName: .calibratedRGB,
        bytesPerRow: 0,
        bitsPerPixel: 0
    ), let ctx = NSGraphicsContext(bitmapImageRep: rep) else {
        return nil
    }
    NSGraphicsContext.saveGraphicsState()
    NSGraphicsContext.current = ctx

    NSColor(calibratedWhite: 0.12, alpha: 1).setFill()
    NSRect(x: 0, y: 0, width: width, height: height).fill()

    // Titlebar and mock window surface
    NSColor(calibratedWhite: 0.18, alpha: 1).setFill()
    NSRect(x: 0, y: height - 24, width: width, height: 24).fill()
    NSColor(calibratedWhite: 0.26, alpha: 1).setStroke()
    let panel = NSBezierPath(rect: NSRect(x: 24, y: 28, width: width - 48, height: height - 68))
    panel.lineWidth = 1
    panel.stroke()

    // Mock target button centered on (targetX, targetY) in top-left image coordinates
    let cx = CGFloat(targetX)
    let cy = CGFloat(height - targetY)
    NSColor(calibratedWhite: 0.22, alpha: 1).setFill()
    NSRect(x: cx - 38, y: cy - 12, width: 76, height: 24).fill()
    NSColor(calibratedWhite: 0.36, alpha: 1).setStroke()
    NSBezierPath(rect: NSRect(x: cx - 38, y: cy - 12, width: 76, height: 24)).stroke()

    // Target crosshair overlay
    let crosshairColor = NSColor(calibratedRed: 0.90, green: 0.28, blue: 0.26, alpha: 1)
    crosshairColor.setStroke()
    let ring = NSBezierPath(ovalIn: NSRect(x: cx - 10, y: cy - 10, width: 20, height: 20))
    ring.lineWidth = 1.5
    ring.stroke()
    let lines = NSBezierPath()
    lines.lineWidth = 1.5
    lines.move(to: NSPoint(x: cx - 16, y: cy))
    lines.line(to: NSPoint(x: cx - 4, y: cy))
    lines.move(to: NSPoint(x: cx + 4, y: cy))
    lines.line(to: NSPoint(x: cx + 16, y: cy))
    lines.move(to: NSPoint(x: cx, y: cy - 16))
    lines.line(to: NSPoint(x: cx, y: cy - 4))
    lines.move(to: NSPoint(x: cx, y: cy + 4))
    lines.line(to: NSPoint(x: cx, y: cy + 16))
    lines.stroke()

    NSGraphicsContext.restoreGraphicsState()
    return rep.representation(using: .png, properties: [:])?.base64EncodedString()
}

#Preview("Computer Use Approval — Crosshair") {
    @Previewable @State var store = PreviewStore.make()
    let previewDate = Calendar.current.date(
        from: DateComponents(year: 2026, month: 12, day: 7, hour: 22, minute: 30)
    ) ?? Date()
    let req = ComputerUseApprovalRequest(
        taskID: 1,
        stepID: "software_engineer",
        actionKey: "preview-cu-1",
        actionSummary: "left_click(x: 210, y: 95) — Click \"Submit\" in Safari",
        targetApp: "Safari",
        offerAlways: true,
        screenshotBase64: computerUsePreviewScreenshotBase64(targetX: 210, targetY: 95),
        targetX: 210,
        targetY: 95,
        createdAt: previewDate
    )
    ComputerUseApprovalCard(taskID: 1, request: req, roleName: "Software Engineer")
        .environment(store)
        .padding(Spacing.m)
        .frame(width: 480)
        .background(Colors.surfacePrimary)
        .fontDesign(.monospaced)
}
