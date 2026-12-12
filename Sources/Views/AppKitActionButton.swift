import AppKit
import SwiftUI

struct AppKitActionButton: NSViewRepresentable {
    let title: String
    let isEnabled: Bool
    let isDestructive: Bool
    var accessibilityLabel: String?
    let action: () -> Void

    func makeNSView(context: Context) -> NSButton {
        let button = NSButton(
            title: title,
            target: context.coordinator,
            action: #selector(Coordinator.tapped)
        )
        button.bezelStyle = .rounded
        button.setButtonType(.momentaryPushIn)
        button.isBordered = true
        button.font = NSFont.systemFont(ofSize: 11)
        button.controlSize = .small
        button.isEnabled = isEnabled
        if let accessibilityLabel {
            button.setAccessibilityLabel(accessibilityLabel)
        }
        return button
    }

    func updateNSView(_ button: NSButton, context: Context) {
        button.title = title
        button.isEnabled = isEnabled
        button.contentTintColor = isDestructive ? .systemRed : nil
        if let accessibilityLabel {
            button.setAccessibilityLabel(accessibilityLabel)
        }
        context.coordinator.action = action
    }

    func makeCoordinator() -> Coordinator {
        Coordinator(action: action)
    }

    final class Coordinator: NSObject {
        var action: () -> Void

        init(action: @escaping () -> Void) {
            self.action = action
        }

        @objc func tapped() {
            action()
        }
    }
}
