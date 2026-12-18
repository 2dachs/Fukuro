import AppKit

enum StatusBarIcon {
    /// Renders a crisp 21x21 pt minimalist, friendly owl icon sized to match standard macOS menu bar items.
    /// Normal state uses `isTemplate = true` so macOS adapts it automatically to Light/Dark menu bars.
    /// Alert state draws an orange owl with a small top-right alert dot so warnings remain visible even with notifications off.
    static func make(hasAlert: Bool) -> NSImage {
        let size = NSSize(width: 21, height: 21)
        let image = NSImage(size: size, flipped: false) { rect in
            guard let ctx = NSGraphicsContext.current?.cgContext else { return false }
            let s = min(rect.width, rect.height)
            let fillColor: CGColor = hasAlert
                ? NSColor.systemOrange.cgColor
                : NSColor.black.cgColor

            let cx = s * 0.50
            let cy = s * 0.45
            let rx = s * 0.46
            let ry = s * 0.41

            // Simple plump owl silhouette with soft rounded ear tufts
            let bodyPath = CGMutablePath()
            bodyPath.move(to: CGPoint(x: cx - rx * 0.42, y: cy + ry * 0.88))
            bodyPath.addQuadCurve(
                to: CGPoint(x: cx + rx * 0.42, y: cy + ry * 0.88),
                control: CGPoint(x: cx, y: cy + ry * 1.05)
            )
            bodyPath.addCurve(
                to: CGPoint(x: cx + rx * 0.88, y: cy + ry * 0.92),
                control1: CGPoint(x: cx + rx * 0.64, y: cy + ry * 1.12),
                control2: CGPoint(x: cx + rx * 0.88, y: cy + ry * 1.12)
            )
            bodyPath.addCurve(
                to: CGPoint(x: cx + rx, y: cy + ry * 0.02),
                control1: CGPoint(x: cx + rx * 0.95, y: cy + ry * 0.66),
                control2: CGPoint(x: cx + rx * 1.04, y: cy + ry * 0.36)
            )
            bodyPath.addCurve(
                to: CGPoint(x: cx, y: cy - ry * 1.02),
                control1: CGPoint(x: cx + rx * 0.96, y: cy - ry * 0.72),
                control2: CGPoint(x: cx + rx * 0.56, y: cy - ry * 1.02)
            )
            bodyPath.addCurve(
                to: CGPoint(x: cx - rx, y: cy + ry * 0.02),
                control1: CGPoint(x: cx - rx * 0.56, y: cy - ry * 1.02),
                control2: CGPoint(x: cx - rx * 0.96, y: cy - ry * 0.72)
            )
            bodyPath.addCurve(
                to: CGPoint(x: cx - rx * 0.88, y: cy + ry * 0.92),
                control1: CGPoint(x: cx - rx * 1.04, y: cy + ry * 0.36),
                control2: CGPoint(x: cx - rx * 0.95, y: cy + ry * 0.66)
            )
            bodyPath.addCurve(
                to: CGPoint(x: cx - rx * 0.42, y: cy + ry * 0.88),
                control1: CGPoint(x: cx - rx * 0.88, y: cy + ry * 1.12),
                control2: CGPoint(x: cx - rx * 0.64, y: cy + ry * 1.12)
            )
            bodyPath.closeSubpath()

            ctx.setFillColor(fillColor)
            ctx.addPath(bodyPath)
            ctx.fillPath()

            // Minimal cutouts: two simple round eyes and a small beak
            ctx.saveGState()
            ctx.setBlendMode(.clear)
            let eyeDX = s * 0.175
            let eyeY = cy + s * 0.03
            let eyeR = s * 0.088
            for sign in [-1.0, 1.0] as [CGFloat] {
                let ex = cx + sign * eyeDX
                ctx.fillEllipse(in: CGRect(x: ex - eyeR, y: eyeY - eyeR, width: eyeR * 2, height: eyeR * 2))
            }

            let beak = CGMutablePath()
            let by = eyeY - s * 0.055
            beak.move(to: CGPoint(x: cx, y: by + s * 0.036))
            beak.addQuadCurve(
                to: CGPoint(x: cx + s * 0.062, y: by - s * 0.008),
                control: CGPoint(x: cx + s * 0.04, y: by + s * 0.034)
            )
            beak.addQuadCurve(
                to: CGPoint(x: cx, y: by - s * 0.068),
                control: CGPoint(x: cx + s * 0.036, y: by - s * 0.048)
            )
            beak.addQuadCurve(
                to: CGPoint(x: cx - s * 0.062, y: by - s * 0.008),
                control: CGPoint(x: cx - s * 0.036, y: by - s * 0.048)
            )
            beak.addQuadCurve(
                to: CGPoint(x: cx, y: by + s * 0.036),
                control: CGPoint(x: cx - s * 0.04, y: by + s * 0.034)
            )
            beak.closeSubpath()
            ctx.addPath(beak)
            ctx.fillPath()
            ctx.restoreGState()

            if hasAlert {
                let dotR = s * 0.115
                let haloR = dotR + s * 0.035
                let dotCenter = CGPoint(x: s * 0.86, y: s * 0.86)

                ctx.saveGState()
                ctx.setBlendMode(.clear)
                ctx.fillEllipse(in: CGRect(x: dotCenter.x - haloR, y: dotCenter.y - haloR, width: haloR * 2, height: haloR * 2))
                ctx.restoreGState()

                ctx.setFillColor(NSColor.systemRed.cgColor)
                ctx.fillEllipse(in: CGRect(x: dotCenter.x - dotR, y: dotCenter.y - dotR, width: dotR * 2, height: dotR * 2))
            }

            return true
        }
        image.isTemplate = !hasAlert
        image.accessibilityDescription = hasAlert ? "Fukuro（警告あり）" : "Fukuro"
        return image
    }
}
