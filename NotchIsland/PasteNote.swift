import AppKit
import Carbon

// MARK: - Pasted note: hold the empty notch, press Command-V, and the text stays under the notch until it is clicked.

/// Command-V taken from the system only while `enabled` (the empty notch is being held), so ordinary pasting is untouched.
/// Needs no Accessibility permission.
final class PasteKey {
    var onPaste: (() -> Void)?                // nil (tests): nothing is ever registered
    private var hotKey: EventHotKeyRef?
    private var handler: EventHandlerRef?

    var enabled = false {
        didSet {
            guard enabled != oldValue else { return }
            if enabled { register() } else if let hotKey { UnregisterEventHotKey(hotKey); self.hotKey = nil }
        }
    }

    private func register() {
        guard onPaste != nil else { return }
        if handler == nil {
            var event = EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyPressed))
            let callback: EventHandlerUPP = { _, event, context in
                guard let context, let event else { return OSStatus(eventNotHandledErr) }
                var identifier = EventHotKeyID()
                guard GetEventParameter(event, EventParamName(kEventParamDirectObject), EventParamType(typeEventHotKeyID),
                                        nil, MemoryLayout<EventHotKeyID>.size, nil, &identifier) == noErr,
                      identifier.signature == 0x4E49484B, identifier.id == 2 else { return OSStatus(eventNotHandledErr) }
                let key = Unmanaged<PasteKey>.fromOpaque(context).takeUnretainedValue()
                DispatchQueue.main.async { key.onPaste?() }
                return noErr
            }
            guard InstallEventHandler(GetApplicationEventTarget(), callback, 1, &event,
                                      Unmanaged.passUnretained(self).toOpaque(), &handler) == noErr else { return }
        }
        RegisterEventHotKey(UInt32(kVK_ANSI_V), UInt32(cmdKey), EventHotKeyID(signature: 0x4E49484B, id: 2),
                            GetApplicationEventTarget(), 0, &hotKey)
    }
}

/// The text of the note, wrapped to the island's width. Text taller than the island is scrolled.
final class NoteView: NSView {
    static let font = NSFont.systemFont(ofSize: 15, weight: .medium)
    static let maxWidth: CGFloat = 560, pad: CGFloat = 16
    static let limit = 5000                     // longer pastes are cut: this is for copying by hand

    private let label = NSTextField(wrappingLabelWithString: "")
    private var offset: CGFloat = 0

    var text = "" {
        didSet {
            guard text != oldValue else { return }
            label.stringValue = text; offset = 0; needsLayout = true
        }
    }

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        layer?.masksToBounds = true
        label.font = Self.font
        label.textColor = .white
        label.isSelectable = false
        addSubview(label)
    }
    required init?(coder: NSCoder) { fatalError() }
    override var isFlipped: Bool { true }

    /// Height of `text` wrapped at `width`, as the label draws it.
    static func height(_ text: String, width: CGFloat) -> CGFloat {
        let cell = NSTextFieldCell(textCell: text)
        cell.font = font; cell.wraps = true
        return ceil(cell.cellSize(forBounds: NSRect(x: 0, y: 0, width: width, height: 100_000)).height)
    }

    /// Width the longest line would like (the island clamps it).
    static func naturalWidth(_ text: String) -> CGFloat {
        ceil((text as NSString).size(withAttributes: [.font: font]).width) + 8
    }

    func scroll(by dy: CGFloat) { offset += dy; needsLayout = true }

    override func layout() {
        super.layout()
        let h = Self.height(text, width: bounds.width)
        offset = max(0, min(offset, h - bounds.height))
        label.frame = NSRect(x: 0, y: -offset, width: bounds.width, height: h)
    }
}
