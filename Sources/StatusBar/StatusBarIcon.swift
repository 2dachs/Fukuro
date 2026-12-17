import AppKit

enum StatusBarIcon {
    /// Renders a crisp 18x18 pt vector owl icon matching Fukuro's app icon.
    /// Normal state uses `isTemplate = true` so macOS adapts it automatically to Light/Dark menu bars.
    /// Alert state draws an orange owl with a small top-right alert dot so warnings remain visible even with notifications off.
    static func make(hasAlert: Bool) -> NSImage {
        let size = NSSize(width: 18, height: 18)
        let image = NSImage(size: size, flipped: false) { rect in
            guard let ctx = NSGraphicsContext.current?.cgContext else { return false }
            let s = min(rect.width, rect.height)
            let fillColor: CGColor = hasAlert
                ? NSColor.systemOrange.cgColor
                : NSColor.black.cgColor

            let cx = s * 0.50
            let cy = s * 0.44
            let rx = s * 0.43
            let ry = s * 0.38

            // Owl head silhouette with ear tufts
            let bodyPath = CGMutablePath()
            bodyPath.move(to: CGPoint(x: cx, y: cy + ry * 0.82))
            bodyPath.addQuadCurve(
                to: CGPoint(x: cx + rx * 0.92, y: cy + ry * 1.18),
                control: CGPoint(x: cx + rx * 0.55, y: cy + ry * 1.15)
            )
            bodyPath.addQuadCurve(
                to: CGPoint(x: cx + rx, y: cy + ry * 0.15),
                control: CGPoint(x: cx + rx * 1.05, y: cy + ry * 0.65)
            )
            bodyPath.addCurve(
                to: CGPoint(x: cx, y: cy - ry * 1.02),
                control1: CGPoint(x: cx + rx * 1.02, y: cy - ry * 0.65),
                control2: CGPoint(x: cx + rx * 0.55, y: cy - ry * 1.02)
            )
            bodyPath.addCurve(
                to: CGPoint(x: cx - rx, y: cy + ry * 0.15),
                control1: CGPoint(x: cx - rx * 0.55, y: cy - ry * 1.02),
                control2: CGPoint(x: cx - rx * 1.02, y: cy - ry * 0.65)
            )
            bodyPath.addQuadCurve(
                to: CGPoint(x: cx - rx * 0.92, y: cy + ry * 1.18),
                control: CGPoint(x: cx - rx * 1.05, y: cy + ry * 0.65)
            )
            bodyPath.addQuadCurve(
                to: CGPoint(x: cx, y: cy + ry * 0.82),
                control: CGPoint(x: cx - rx * 0.55, y: cy + ry * 1.15)
            )
            bodyPath.closeSubpath()

            ctx.setFillColor(fillColor)
            ctx.addPath(bodyPath)
            ctx.fillPath()

            // Cut out expressive round eye rings and tiny diamond beak
            ctx.saveGState()
            ctx.setBlendMode(.clear)
            let eyeDX = s * 0.165
            let eyeY = cy + s * 0.04
            let eyeR = s * 0.135
            for sign in [-1.0, 1.0] as [CGFloat] {
                let ex = cx + sign * eyeDX
                ctx.fillEllipse(in: CGRect(x: ex - eyeR, y: eyeY - eyeR, width: eyeR * 2, height: eyeR * 2))
            }

            let beak = CGMutablePath()
            let by = eyeY - s * 0.095
            beak.move(to: CGPoint(x: cx, y: by + s * 0.055))
            beak.addLine(to: CGPoint(x: cx + s * 0.065, y: by))
            beak.addLine(to: CGPoint(x: cx, y: by - s * 0.075))
            beak.addLine(to: CGPoint(x: cx - s * 0.065, y: by))
            beak.closeSubpath()
            ctx.addPath(beak)
            ctx.fillPath()
            ctx.restoreGState()

            // Watchful pupils inside the eye rings
            ctx.setFillColor(fillColor)
            let pupilR = s * 0.062
            for sign in [-1.0, 1.0] as [CGFloat] {
                let ex = cx + sign * eyeDX
                ctx.fillEllipse(in: CGRect(x: ex - pupilR, y: eyeY - pupilR, width: pupilR * 2, height: pupilR * 2))
            }

            if hasAlert {
                let dotR = s * 0.13
                let dotCenter = CGPoint(x: s * 0.85, y: s * 0.85)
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
