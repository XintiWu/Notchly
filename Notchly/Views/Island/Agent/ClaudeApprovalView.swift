//
//  ClaudeApprovalView.swift
//  Notchly
//
//  Answers a Claude Code permission request from the island.
//

import SwiftUI

struct ClaudeApprovalView<Icon: View>: View {
    let request: ClaudeApprovalRequest
    /// Requests waiting, this one included.
    let queuedCount: Int
    let size: CGSize
    let onDecision: (ClaudeApprovalDecision) -> Void
    @ViewBuilder let icon: () -> Icon

    /// Matches the hook's wait before it falls back to the terminal prompt.
    private let timeout = TimeInterval(ClaudeHookIntegrationManager.permissionWaitSeconds)
    private static var accent: Color { Color(red: 0.85, green: 0.48, blue: 0.32) }

    var body: some View {
        VStack(spacing: 0) {
            // Beside the camera housing: the icon on the left, the countdown on the right.
            HStack(spacing: 0) {
                icon()
                Spacer(minLength: 0)
                countdown
            }
            .frame(height: 24)
            .padding(.bottom, 8)

            header
                .padding(.bottom, 6)

            subjectBox
                .padding(.bottom, 10)

            buttons
        }
        .padding(.horizontal, 14)
        .frame(width: size.width, height: size.height, alignment: .top)
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Claude Code asks to use \(request.toolName): \(request.subject)")
    }

    private var header: some View {
        HStack(spacing: 6) {
            Text(request.toolName)
                .font(.system(size: 13, weight: .bold))
                .foregroundStyle(.white)
                .lineLimit(1)
                .layoutPriority(1)

            if !request.projectName.isEmpty {
                Text(request.projectName)
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(.white.opacity(0.5))
                    .lineLimit(1)
                    .truncationMode(.middle)
            }

            Spacer(minLength: 4)

            if queuedCount > 1 {
                Text("1 of \(queuedCount)")
                    .font(.system(size: 10, weight: .semibold))
                    .monospacedDigit()
                    .foregroundStyle(.white.opacity(0.7))
                    .padding(.horizontal, 6)
                    .frame(height: 16)
                    .background(.white.opacity(0.1), in: Capsule())
                    .accessibilityLabel("\(queuedCount - 1) more waiting")
            }

            Button { onDecision(.askInTerminal) } label: {
                Image(systemName: "terminal")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(.white.opacity(0.55))
                    .frame(width: 22, height: 18)
            }
            .buttonStyle(IslandControlButtonStyle(hoverScale: 1.04, hoverBackgroundOpacity: 0.1))
            .help("Answer in the terminal instead")
            .accessibilityLabel("Answer in the terminal")
        }
    }

    private var subjectBox: some View {
        Text(request.subject)
            .font(.system(size: 11.5, weight: .regular, design: .monospaced))
            .foregroundStyle(.white.opacity(0.88))
            .lineLimit(2)
            .truncationMode(.middle)
            .multilineTextAlignment(.leading)
            .frame(maxWidth: .infinity, minHeight: 30, alignment: .leading)
            .padding(.horizontal, 9)
            .padding(.vertical, 6)
            .background(
                RoundedRectangle(cornerRadius: 9, style: .continuous)
                    .fill(.white.opacity(0.07))
            )
            .overlay(
                RoundedRectangle(cornerRadius: 9, style: .continuous)
                    .strokeBorder(.white.opacity(0.06), lineWidth: 1)
            )
            .help(request.subject)
    }

    private var buttons: some View {
        HStack(spacing: 6) {
            ApprovalButton(title: "Deny", style: .secondary) { onDecision(.deny) }
                .accessibilityHint("Tells Claude Code not to run this")
            if request.canAllowForSession {
                ApprovalButton(title: "Always", style: .secondary) { onDecision(.allowForSession) }
                    .help("Allow this and similar requests until this Claude Code session ends")
                    .accessibilityHint("Allows this and similar requests for the rest of the session")
            }
            ApprovalButton(title: "Allow", style: .primary(Self.accent)) { onDecision(.allow) }
        }
    }

    /// A ring that empties as the hook's wait runs out.
    private var countdown: some View {
        TimelineView(.periodic(from: request.receivedAt, by: 1)) { context in
            let remaining = max(0, timeout - context.date.timeIntervalSince(request.receivedAt))
            let fraction = timeout > 0 ? remaining / timeout : 0
            ZStack {
                Circle()
                    .stroke(.white.opacity(0.14), lineWidth: 2)
                Circle()
                    .trim(from: 0, to: fraction)
                    .stroke(
                        remaining < 15 ? Color(red: 1.0, green: 0.62, blue: 0.4) : .white.opacity(0.7),
                        style: StrokeStyle(lineWidth: 2, lineCap: .round)
                    )
                    .rotationEffect(.degrees(-90))
                    .animation(.linear(duration: 1), value: fraction)
            }
            .frame(width: 14, height: 14)
            .frame(width: 22, height: 22)
            .help("Falls back to the terminal in \(Int(remaining.rounded())) s")
            .accessibilityLabel("\(Int(remaining.rounded())) seconds left")
        }
    }
}

private struct ApprovalButton: View {
    enum Style {
        case primary(Color)
        case secondary
    }

    let title: String
    let style: Style
    let action: () -> Void

    init(title: String, style: Style, action: @escaping () -> Void) {
        self.title = title
        self.style = style
        self.action = action
    }

    var body: some View {
        Button(action: action) {
            Text(title)
                .font(.system(size: 12, weight: .semibold))
                .lineLimit(1)
                .foregroundStyle(foreground)
                .frame(maxWidth: .infinity)
                .frame(height: 28)
                .background(
                    RoundedRectangle(cornerRadius: 9, style: .continuous)
                        .fill(background)
                )
                .contentShape(RoundedRectangle(cornerRadius: 9, style: .continuous))
        }
        .buttonStyle(SubtleHoverButtonStyle(
            pressedScale: 0.95,
            hoverScale: 1.03,
            hoverBackgroundOpacity: 0.08,
            cornerRadius: 9
        ))
    }

    private var foreground: Color {
        switch style {
        case .primary:
            return .white
        case .secondary:
            return .white.opacity(0.85)
        }
    }

    private var background: Color {
        switch style {
        case .primary(let color):
            return color
        case .secondary:
            return .white.opacity(0.1)
        }
    }
}
