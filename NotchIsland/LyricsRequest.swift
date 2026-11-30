import AppKit
import ApplicationServices

/// Has Music show its lyrics. Showing them makes Music fetch the playing song's lyrics into its cache, the one place the
/// island reads them from. Music usually does this by itself when a song starts; this is for when it has not.
/// Done through Accessibility (the permission the media keys already use), without bringing Music forward.
enum MusicLyricsRequest {
    enum Outcome: Equatable { case requested, noPermission, unavailable }

    /// The lyrics button in Music's player bar (the identifier is the same in every language).
    static let buttonIdentifier = "Music.miniPlayer.lyricsButton"
    private static let queue = DispatchQueue(label: "ni.lyrics-request", qos: .userInitiated)

    static func perform(completion: @escaping (Outcome) -> Void) {
        queue.async {
            let outcome = run()
            DispatchQueue.main.async { completion(outcome) }
        }
    }

    private static func run() -> Outcome {
        guard AXIsProcessTrusted() else { return .noPermission }
        guard let music = NSRunningApplication.runningApplications(withBundleIdentifier: "com.apple.Music").first else { return .unavailable }
        let app = AXUIElementCreateApplication(music.processIdentifier)
        AXUIElementSetMessagingTimeout(app, 2)
        var opened = false
        for attempt in 0..<20 {                              // about 4 seconds: a window takes a moment to fill up
            let windows = value(app, kAXWindowsAttribute) as? [AXUIElement] ?? []
            if windows.isEmpty {
                // The button lives in the window: bring it back, behind everything else.
                if !opened { opened = true; _ = runTool("/usr/bin/open", ["-g", "-b", "com.apple.Music"]) }
            } else if let found = lyricsButton(in: windows) {
                if found.showing { return .requested }      // already on show: pressing would put them away
                return AXUIElementPerformAction(found.button, kAXPressAction as CFString) == .success ? .requested : .unavailable
            }
            Thread.sleep(forTimeInterval: attempt < 5 ? 0.1 : 0.25)
        }
        return .unavailable
    }

    /// The button, and whether the lyrics are on show: they sit in a group that carries the button's own (localised) name.
    private static func lyricsButton(in windows: [AXUIElement]) -> (button: AXUIElement, showing: Bool)? {
        var button: AXUIElement?, name = "", groups = Set<String>(), visited = 0
        func walk(_ element: AXUIElement, _ depth: Int) {
            visited += 1
            guard depth < 10, visited < 3000 else { return }
            if value(element, kAXIdentifierAttribute) as? String == buttonIdentifier {
                button = element; name = value(element, kAXDescriptionAttribute) as? String ?? ""
            }
            if value(element, kAXRoleAttribute) as? String == kAXGroupRole,
               let group = value(element, kAXDescriptionAttribute) as? String { groups.insert(group) }
            for child in value(element, kAXChildrenAttribute) as? [AXUIElement] ?? [] { walk(child, depth + 1) }
        }
        windows.forEach { walk($0, 0) }
        return button.map { ($0, !name.isEmpty && groups.contains(name)) }
    }

    private static func value(_ element: AXUIElement, _ attribute: String) -> AnyObject? {
        var result: AnyObject?
        return AXUIElementCopyAttributeValue(element, attribute as CFString, &result) == .success ? result : nil
    }
}
