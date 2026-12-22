import AppKit

private enum IconSpec {
    static let size = NSSize(width: 22, height: 18)
    static let centerY: CGFloat = 9
    static let barWidth: CGFloat = 2
    static let barXs: [CGFloat] = [1, 4.5, 8, 11.5]
    static let barHeights: [CGFloat] = [5, 11, 14, 8]
    static let cursorX: CGFloat = 18
    static let cursorHeight: CGFloat = 12
    static let cursorStem: CGFloat = 1.6
    static let cursorSerifWidth: CGFloat = 5
    static let cursorSerifHeight: CGFloat = 1.6
    static let recDot = NSPoint(x: 17.5, y: 9)
    static let recDotRadius: CGFloat = 2.5
    static let dotXs: [CGFloat] = [2.5, 7, 11.5]
    static let dotRadius: CGFloat = 1.5
}

/// Draws the icon into `rect` (canvas coordinates are 22x18, scaled to fit). No caching.
/// Idle and processing are black (shown as a template image); recording is drawn in red.
@MainActor
func drawStatusIcon(_ icon: StatusIcon, in rect: NSRect) {
    let spec = IconSpec.self
    let transform = NSAffineTransform()
    transform.translateX(by: rect.minX, yBy: rect.minY)
    transform.scaleX(by: rect.width / spec.size.width, yBy: rect.height / spec.size.height)
    NSGraphicsContext.saveGraphicsState()
    transform.concat()
    (icon == .recording ? NSColor.systemRed : NSColor.black).setFill()

    func pill(_ r: NSRect) {
        NSBezierPath(roundedRect: r, xRadius: min(r.width, r.height) / 2, yRadius: min(r.width, r.height) / 2).fill()
    }
    func circle(_ c: NSPoint, _ r: CGFloat) {
        NSBezierPath(ovalIn: NSRect(x: c.x - r, y: c.y - r, width: r * 2, height: r * 2)).fill()
    }

    switch icon {
    case .idle, .recording:
        for (x, h) in zip(spec.barXs, spec.barHeights) {
            pill(NSRect(x: x, y: spec.centerY - h / 2, width: spec.barWidth, height: h))
        }
    case .processing:
        for x in spec.dotXs { circle(NSPoint(x: x, y: spec.centerY), spec.dotRadius) }
    }

    switch icon {
    case .idle, .processing:
        let top = spec.centerY + spec.cursorHeight / 2
        let bottom = spec.centerY - spec.cursorHeight / 2
        pill(NSRect(x: spec.cursorX - spec.cursorStem / 2, y: bottom, width: spec.cursorStem, height: spec.cursorHeight))
        pill(NSRect(x: spec.cursorX - spec.cursorSerifWidth / 2, y: top - spec.cursorSerifHeight, width: spec.cursorSerifWidth, height: spec.cursorSerifHeight))
        pill(NSRect(x: spec.cursorX - spec.cursorSerifWidth / 2, y: bottom, width: spec.cursorSerifWidth, height: spec.cursorSerifHeight))
    case .recording:
        circle(spec.recDot, spec.recDotRadius)
    }
    NSGraphicsContext.restoreGraphicsState()
}

@MainActor private var baseImages: [StatusIcon: NSImage] = [:]

extension StatusIcon: Hashable {}

@MainActor
func statusImage(for icon: StatusIcon, accessibilityDescription: String) -> NSImage {
    let base: NSImage
    if let cached = baseImages[icon] {
        base = cached
    } else {
        let image = NSImage(size: IconSpec.size, flipped: false) { rect in
            drawStatusIcon(icon, in: rect)
            return true
        }
        // `contentTintColor` does not colour a template image in the menu bar (it renders black),
        // so the recording icon is a plain red image instead of a template.
        image.isTemplate = icon != .recording
        baseImages[icon] = image
        base = image
    }
    let copy = base.copy() as! NSImage
    copy.isTemplate = icon != .recording
    copy.accessibilityDescription = accessibilityDescription
    return copy
}
