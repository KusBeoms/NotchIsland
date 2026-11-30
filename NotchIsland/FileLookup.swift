import AppKit

// MARK: - Looking at pocket files without ever stalling on them.

/// What the pocket needs to know about a file.
struct FileFacts: Equatable {
    var exists = true                 // (assumed until a look says otherwise)
    var isDirectory = false
    var size: Int64?
    var modified = Date.distantPast
    var fileID: UInt64?               // changes when an editor saves by putting a new file in the old one's place
}

/// A drive that is not part of the Mac (a network share, an external disk) can take seconds to answer, or never answer:
/// its files are looked at off the main thread and answered from the last look. The Mac's own files are asked directly.
final class FileLookup {
    static let shared = FileLookup()
    // tests replace these
    var isSlow: (String) -> Bool = FileLookup.onOtherVolume
    var read: (String) -> FileFacts = FileLookup.look
    /// A look at a slow file brought something new.
    var onChange: ((URL) -> Void)?

    private var known: [String: FileFacts] = [:]          // main thread only, like the two below
    private var asked: [String: Date] = [:]
    private var busy: Set<String> = []                    // one question at a time per file
    private let queue = DispatchQueue(label: "ni.files", qos: .utility, attributes: .concurrent)      // a stalled drive holds up only itself

    func facts(_ url: URL) -> FileFacts {
        let path = url.path
        guard isSlow(path) else { return read(path) }
        if !busy.contains(path), Date().timeIntervalSince(asked[path] ?? .distantPast) >= 3 {
            busy.insert(path); asked[path] = Date()
            let read = self.read
            queue.async { [weak self] in
                let found = read(path)
                DispatchQueue.main.async {
                    guard let self else { return }
                    self.busy.remove(path)
                    let before = self.known.updateValue(found, forKey: path) ?? FileFacts()
                    if before != found { self.onChange?(url) }
                }
            }
        }
        return known[path] ?? FileFacts()
    }

    /// A bookmark finds the file again after it is renamed or moved.
    func bookmark(_ url: URL, _ done: @escaping (Data) -> Void) {
        answer(slow: isSlow(url.path), { try? url.bookmarkData() }) { if let data = $0 { done(data) } }
    }

    /// Where the bookmarked file (last seen at `url`) is now; nil when it cannot be found.
    func locate(_ bookmark: Data, wasAt url: URL, _ done: @escaping (URL?) -> Void) {
        answer(slow: isSlow(url.path), { FileLookup.resolve(bookmark) }, done)
    }

    private func answer<T>(slow: Bool, _ ask: @escaping () -> T, _ done: @escaping (T) -> Void) {
        guard slow else { done(ask()); return }
        queue.async { let result = ask(); DispatchQueue.main.async { done(result) } }
    }

    /// Never mounts a share or asks anything. A file that went to the Trash was thrown away, not moved: it is not followed
    /// there (nor into the folder an app parks the old version in while it saves).
    static func resolve(_ bookmark: Data) -> URL? {
        var stale = false
        guard let url = try? URL(resolvingBookmarkData: bookmark, options: [.withoutUI, .withoutMounting], relativeTo: nil, bookmarkDataIsStale: &stale),
              FileManager.default.fileExists(atPath: url.path),
              !url.pathComponents.contains(where: { [".Trash", ".Trashes", "TemporaryItems"].contains($0) }) else { return nil }
        return url
    }

    static func look(_ path: String) -> FileFacts {
        var s = stat()
        guard stat(path, &s) == 0 else { return FileFacts(exists: false) }
        let directory = (s.st_mode & S_IFMT) == S_IFDIR
        return FileFacts(exists: true, isDirectory: directory, size: directory ? nil : Int64(s.st_size),
                         modified: Date(timeIntervalSince1970: TimeInterval(s.st_mtimespec.tv_sec) + TimeInterval(s.st_mtimespec.tv_nsec) / 1e9),
                         fileID: UInt64(s.st_ino))
    }

    /// True for anything that is not on the Mac's own disk. Asked of the mount table, which never touches the drive.
    static func onOtherVolume(_ path: String) -> Bool {
        if path.hasPrefix("/Volumes/") { return true }
        var list: UnsafeMutablePointer<statfs>?
        let count = getmntinfo(&list, MNT_NOWAIT)
        guard count > 0, let list else { return false }
        var best = 0, local = true
        for i in 0..<Int(count) {
            var mount = list[i]
            let point = withUnsafeBytes(of: &mount.f_mntonname) { String(decoding: $0.prefix { $0 != 0 }, as: UTF8.self) }
            if point.utf8.count > best, path == point || path.hasPrefix(point.hasSuffix("/") ? point : point + "/") {
                best = point.utf8.count
                local = (mount.f_flags & UInt32(MNT_LOCAL)) != 0
            }
        }
        return !local
    }
}
