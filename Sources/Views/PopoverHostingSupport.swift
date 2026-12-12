import AppKit
import SwiftUI

@MainActor
final class PopoverHostingController<Content: View>: NSHostingController<Content> {
    override func loadView() {
        super.loadView()
        view.wantsLayer = true
    }

    override func viewDidAppear() {
        super.viewDidAppear()
        configurePopoverWindow()
    }

    func configurePopoverWindow() {
        NSApp.activate(ignoringOtherApps: true)

        guard let window = view.window else { return }
        window.acceptsMouseMovedEvents = true
        window.makeKeyAndOrderFront(nil)
    }
}

struct AppKitScrollView<Content: View>: NSViewRepresentable {
    let content: Content
    let maxHeight: CGFloat

    init(maxHeight: CGFloat, @ViewBuilder content: () -> Content) {
        self.maxHeight = maxHeight
        self.content = content()
    }

    func makeNSView(context: Context) -> NSScrollView {
        let scrollView = NSScrollView()
        scrollView.hasVerticalScroller = true
        scrollView.autohidesScrollers = true
        scrollView.drawsBackground = false
        scrollView.borderType = .noBorder
        scrollView.scrollerStyle = .overlay

        let hostingView = NSHostingView(rootView: content)
        hostingView.translatesAutoresizingMaskIntoConstraints = false
        scrollView.documentView = hostingView

        context.coordinator.hostingView = hostingView
        context.coordinator.scrollView = scrollView
        context.coordinator.maxHeight = maxHeight
        updateDocumentSize(context: context)

        return scrollView
    }

    func updateNSView(_ scrollView: NSScrollView, context: Context) {
        context.coordinator.hostingView?.rootView = content
        updateDocumentSize(context: context)
    }

    func makeCoordinator() -> Coordinator {
        Coordinator()
    }

    private func updateDocumentSize(context: Context) {
        guard let hostingView = context.coordinator.hostingView else { return }

        hostingView.layoutSubtreeIfNeeded()
        let fittingSize = hostingView.fittingSize
        hostingView.setFrameSize(
            NSSize(
                width: max(fittingSize.width, 1),
                height: max(fittingSize.height, 1)
            )
        )

        if let scrollView = context.coordinator.scrollView {
            scrollView.setFrameSize(
                NSSize(
                    width: fittingSize.width,
                    height: min(fittingSize.height, context.coordinator.maxHeight)
                )
            )
        }
    }

    final class Coordinator {
        weak var hostingView: NSHostingView<Content>?
        weak var scrollView: NSScrollView?
        var maxHeight: CGFloat = 380
    }
}

struct HoverTrackingContainer<Content: View>: NSViewRepresentable {
    @Binding var isHovered: Bool
    let content: Content

    init(isHovered: Binding<Bool>, @ViewBuilder content: () -> Content) {
        self._isHovered = isHovered
        self.content = content()
    }

    func makeNSView(context: Context) -> HoverTrackingView {
        let view = HoverTrackingView()
        view.onHoverChange = { isHovered in
            DispatchQueue.main.async {
                self.isHovered = isHovered
            }
        }
        return view
    }

    func updateNSView(_ nsView: HoverTrackingView, context: Context) {
        nsView.onHoverChange = { isHovered in
            DispatchQueue.main.async {
                self.isHovered = isHovered
            }
        }

        if nsView.hostingView == nil {
            let hostingView = NSHostingView(rootView: content)
            hostingView.translatesAutoresizingMaskIntoConstraints = false
            nsView.addSubview(hostingView)
            NSLayoutConstraint.activate([
                hostingView.leadingAnchor.constraint(equalTo: nsView.leadingAnchor),
                hostingView.trailingAnchor.constraint(equalTo: nsView.trailingAnchor),
                hostingView.topAnchor.constraint(equalTo: nsView.topAnchor),
                hostingView.bottomAnchor.constraint(equalTo: nsView.bottomAnchor),
            ])
            nsView.hostingView = hostingView
        } else {
            nsView.hostingView?.rootView = content
        }

        nsView.layoutSubtreeIfNeeded()
        let fittingSize = nsView.hostingView?.fittingSize ?? .zero
        nsView.setFrameSize(
            NSSize(
                width: max(fittingSize.width, 1),
                height: max(fittingSize.height, 1)
            )
        )
    }

    final class HoverTrackingView: NSView {
        var onHoverChange: ((Bool) -> Void)?
        var hostingView: NSHostingView<Content>?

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
            onHoverChange?(true)
        }

        override func mouseExited(with event: NSEvent) {
            onHoverChange?(false)
        }
    }
}
