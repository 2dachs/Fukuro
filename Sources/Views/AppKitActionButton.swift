import AppKit
import SwiftUI

struct AppKitActionButton: NSViewRepresentable {
    let title: String
    let isEnabled: Bool
    let isDestructive: Bool
    var accessibilityLabel: String?
    var onHoverChange: ((Bool) -> Void)?
    let action: () -> Void

    func makeNSView(context: Context) -> HoverActionButton {
        let button = HoverActionButton(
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
        button.isDestructiveStyle = isDestructive
        button.onHoverChange = onHoverChange
        if let accessibilityLabel {
            button.setAccessibilityLabel(accessibilityLabel)
        }
        return button
    }

    func updateNSView(_ button: HoverActionButton, context: Context) {
        button.title = title
        button.isEnabled = isEnabled
        button.isDestructiveStyle = isDestructive
        button.onHoverChange = onHoverChange
        button.applyVisualState()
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

final class HoverActionButton: NSButton {
    var isDestructiveStyle = false
    var onHoverChange: ((Bool) -> Void)?
    private var isHovered = false

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        layer?.cornerRadius = 5
    }

    required init?(coder: NSCoder) {
        super.init(coder: coder)
        wantsLayer = true
        layer?.cornerRadius = 5
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        for area in trackingAreas {
            removeTrackingArea(area)
        }
        let area = NSTrackingArea(
            rect: bounds,
            options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect],
            owner: self,
            userInfo: nil
        )
        addTrackingArea(area)
    }

    override func mouseEntered(with event: NSEvent) {
        isHovered = true
        applyVisualState()
        onHoverChange?(true)
    }

    override func mouseExited(with event: NSEvent) {
        isHovered = false
        applyVisualState()
        onHoverChange?(false)
    }

    func applyVisualState() {
        guard isEnabled else {
            contentTintColor = nil
            layer?.backgroundColor = NSColor.clear.cgColor
            return
        }

        if isDestructiveStyle {
            contentTintColor = .systemRed
            layer?.backgroundColor = isHovered
                ? NSColor.systemRed.withAlphaComponent(0.16).cgColor
                : NSColor.clear.cgColor
        } else if isHovered {
            contentTintColor = .controlAccentColor
            layer?.backgroundColor = NSColor.controlAccentColor.withAlphaComponent(0.14).cgColor
        } else {
            contentTintColor = nil
            layer?.backgroundColor = NSColor.clear.cgColor
        }
    }
}
