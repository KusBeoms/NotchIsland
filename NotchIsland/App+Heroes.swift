import AppKit

// MARK: - Pictures that travel: an activity's cover, file icon or time moves between its card and its slot beside the notch.

extension App {
    struct Hero { var view: NSView; var rect: NSRect }
    /// What decides where the pictures are.
    struct HeroPlaces: Equatable { var expanded: Bool, body: Body, kind: ActKind?, acts: [ActKind] }

    /// Only the real window moves things (tests lay the views out by hand, and a hidden island shows nothing).
    var motionVisible: Bool { view.superview is CanvasView && panel.isVisible }

    private func heroViews(_ k: ActKind) -> (card: NSView?, slot: NSView?) {
        switch k {
        case .media, .otherMedia:
            // the card has one cover: it is that of the player the card shows. Beside the notch it may sit in the pair.
            let item = slotItems[k]
            let paired = item?.pair.map { pair in usedViews.contains { $0 === pair } } ?? false
            return (others.isEmpty || k == shownKind ? c.art : nil, paired ? item?.pair?.art : item?.icon)
        case .timer: return (c.tTime, slotItems[k]?.detail)
        case .file(let u): return (c.fileShown == u ? c.fIcon : nil, slotItems[k]?.icon)
        default: return (nil, nil)
        }
    }

    /// Where each of those pictures is drawn right now.
    func heroPlacements() -> [ActKind: Hero] {
        guard motionVisible else { return [:] }
        var result: [ActKind: Hero] = [:]
        for k in acts {
            let (card, slot) = heroViews(k)
            for v in [card, slot].compactMap({ $0 }) where v.window === panel && v.alphaValue > 0.5 && !v.isHiddenOrHasHiddenAncestor {
                guard v === card || usedViews.contains(where: { $0 === v || $0 === v.superview }) else { continue }
                result[k] = Hero(view: v, rect: heroRect(v))
                break
            }
        }
        return result
    }

    /// The picture itself in window coordinates: the whole view, or for a label just its text.
    private func heroRect(_ v: NSView) -> NSRect {
        if let label = v as? NSTextField { return label.convert(textRect(label), to: nil) }
        return v.presentedRect
    }
    private func textRect(_ f: NSTextField) -> NSRect {
        let size = f.attributedStringValue.size(), inset: CGFloat = 2
        let x: CGFloat
        switch f.alignment {
        case .right: x = f.bounds.width - size.width - inset
        case .center: x = (f.bounds.width - size.width) / 2
        default: x = inset
        }
        return NSRect(x: x, y: 0, width: size.width, height: min(size.height, f.bounds.height))
    }

    /// A picture that now appears somewhere else starts where it was and springs into its new place.
    func animateHeroes(_ before: [ActKind: Hero]) {
        guard !before.isEmpty, motionVisible, !Motion.reduce else { return }
        updateCardScale(height: max(mainP.h.cur, 1))
        view.layoutSubtreeIfNeeded()
        let after = heroPlacements()
        for (kind, old) in before {
            guard let new = after[kind], new.view !== old.view else { continue }
            old.view.layer?.removeAnimation(forKey: "fade")          // gone at once: the picture carries on in its new view
            for key in ["fade", "slide", "swap"] { new.view.layer?.removeAnimation(forKey: key) }
            let label = new.view as? NSTextField
            new.view.travel(from: old.rect, content: label.map { textRect($0) }, uniform: label != nil,
                            parent: (new.view.superview as? CardView)?.scaleTransform ?? .identity)
        }
    }
}
