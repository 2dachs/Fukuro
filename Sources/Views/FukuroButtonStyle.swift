import SwiftUI

/// Lightweight pure-SwiftUI button style replacing the AppKit NSButton bridge.
struct FukuroButtonStyle: ButtonStyle {
    enum Role {
        case normal
        case primary
        case destructive
    }

    var role: Role = .normal

    func makeBody(configuration: Configuration) -> some View {
        StyledButtonBody(configuration: configuration, role: role)
    }

    private struct StyledButtonBody: View {
        let configuration: Configuration
        let role: Role

        @State private var isHovered = false
        @Environment(\.isEnabled) private var isEnabled

        var body: some View {
            configuration.label
                .font(.system(size: 11, weight: role == .primary ? .semibold : .medium))
                .foregroundStyle(foregroundColor)
                .padding(.horizontal, 9)
                .padding(.vertical, 4)
                .background(backgroundShape)
                .overlay(borderOverlay)
                .contentShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
                .opacity(isEnabled ? 1 : 0.45)
                .onHover { hovering in
                    isHovered = hovering
                }
        }

        private var foregroundColor: Color {
            guard isEnabled else { return .secondary }
            switch role {
            case .primary:
                return .white
            case .destructive:
                return isHovered ? .red : .secondary
            case .normal:
                return .primary
            }
        }

        @ViewBuilder
        private var backgroundShape: some View {
            let corner = RoundedRectangle(cornerRadius: 6, style: .continuous)
            switch role {
            case .primary:
                corner.fill(Color.accentColor.opacity(configuration.isPressed ? 0.8 : (isHovered ? 0.92 : 1)))
            case .destructive:
                corner.fill(isHovered ? Color.red.opacity(configuration.isPressed ? 0.22 : 0.14) : Color.secondary.opacity(0.12))
            case .normal:
                corner.fill(Color.secondary.opacity(configuration.isPressed ? 0.24 : (isHovered ? 0.18 : 0.12)))
            }
        }

        @ViewBuilder
        private var borderOverlay: some View {
            if role != .primary {
                RoundedRectangle(cornerRadius: 6, style: .continuous)
                    .stroke(
                        role == .destructive && isHovered
                            ? Color.red.opacity(0.35)
                            : Color.secondary.opacity(0.18),
                        lineWidth: 0.75
                    )
            }
        }
    }
}
