import AppKit

// MARK: - Same proportions to the notch at every display resolution.

/// The notch is hardware, but "More Space" / "Larger Text" change how many points it covers, while the island's sizes are
/// fixed numbers. So the island is laid out as if the display were at its default resolution ("design" coordinates) and
/// shown scaled. Both coordinate systems share the top centre of the screen (the notch), so `screen.frame.midX` and
/// `screen.frame.maxY` mean the same in either.
enum UIScale {
    /// Points across now / points across at the default resolution. Only a notched screen is scaled; 1 if it cannot tell.
    static func of(_ screen: NSScreen) -> CGFloat {
        guard screen.safeAreaInsets.top > 0,
              let id = screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? CGDirectDisplayID,
              let modes = CGDisplayCopyAllDisplayModes(id, [kCGDisplayShowDuplicateLowResolutionModes: true] as CFDictionary) as? [CGDisplayMode],
              let usual = modes.first(where: { $0.ioFlags & UInt32(kDisplayModeDefaultFlag) != 0 }), usual.width > 0
        else { return 1 }
        return screen.frame.width / CGFloat(usual.width)
    }

    /// `r` scaled by `k` about `anchor`.
    static func scaled(_ r: NSRect, by k: CGFloat, about anchor: NSPoint) -> NSRect {
        NSRect(x: anchor.x + (r.minX - anchor.x) * k, y: anchor.y + (r.minY - anchor.y) * k, width: r.width * k, height: r.height * k)
    }
}

extension App {
    var uiScale: CGFloat {
        if let known = measuredScale { return known }
        let k = scaleProbe(screen)
        measuredScale = k
        return k
    }
    private var notchAnchor: NSPoint { NSPoint(x: screen.frame.midX, y: screen.frame.maxY) }
    func toDesign(_ r: NSRect) -> NSRect { UIScale.scaled(r, by: 1 / uiScale, about: notchAnchor) }
    func toScreen(_ r: NSRect) -> NSRect { UIScale.scaled(r, by: uiScale, about: notchAnchor) }
    func toDesign(_ p: NSPoint) -> NSPoint { toDesign(NSRect(origin: p, size: .zero)).origin }
    /// The whole screen, in design coordinates.
    var designScreen: NSRect { toDesign(screen.frame) }
    var designPointer: NSPoint { toDesign(pointer()) }

    /// Puts the window over `canvasFrame()` and gives the canvas in it design-sized bounds, which scales all it holds.
    func layoutCanvas() {
        panel.setFrame(toScreen(canvasFrame()), display: false)
        guard let canvas = view.superview as? CanvasView else { return }
        canvas.frame = NSRect(origin: .zero, size: panel.frame.size)
        canvas.setBoundsSize(toDesign(panel.frame).size)
    }
}
