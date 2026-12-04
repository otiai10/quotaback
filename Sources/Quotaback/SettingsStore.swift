import Foundation

/// config.json: reading it, noticing edits, and writing observed accounts back (#52).
/// Editors save via a temp file + rename, which breaks watching the file itself, so it watches the directory;
/// some ways of rewriting produce no directory event, so the mtime is also checked on a timer
@MainActor
final class SettingsStore {
    enum Change: Equatable {
        /// Not modified (or briefly missing in the middle of a save)
        case none
        /// Modified, but nothing in it changed
        case same
        /// Modified and different from the settings in use
        case changed(old: AppConfig, new: AppConfig)
        /// Can't be read: the settings in use stay as they are
        case unreadable(String)
    }

    let url: URL
    private(set) var config: AppConfig
    /// Message while config.json can't be read
    private(set) var error: String?
    private var stamp: Date?
    private var watcher: DispatchSourceFileSystemObject?
    private var timer: Timer?

    init(url: URL) {
        self.url = url
        config = AppConfig.load(from: url)
        stamp = AppConfig.modificationDate(of: url)
    }

    /// Reads config.json again if its mtime changed
    func check() -> Change {
        let stamp = AppConfig.modificationDate(of: url)
        guard stamp != self.stamp else { return .none }
        self.stamp = stamp
        guard stamp != nil else { return .none }   // Briefly missing in the middle of a save
        switch AppConfig.read(from: url) {
        case .success(let new):
            error = nil
            guard new != config else { return .same }
            let old = config
            config = new
            return .changed(old: old, new: new)
        case .failure(let e):
            error = L10n.configUnreadable(e.localizedDescription)
            return .unreadable(error!)
        }
    }

    /// Adds observed accounts missing from config.json (not while it can't be read). Its own write doesn't
    /// count as an edit. Returns whether anything was added
    @discardableResult
    func register(_ accounts: [AccountKey]) -> Bool {
        guard error == nil, let new = AppConfig.registerAccounts(accounts, at: url) else { return false }
        stamp = AppConfig.modificationDate(of: url)
        config = new
        return true
    }

    /// Calls `onEdit` when the directory changes, and `onTick` every `interval` (the caller checks there too)
    func watch(every interval: TimeInterval, onEdit: @escaping @MainActor () -> Void,
               onTick: @escaping @MainActor () -> Void) {
        watcher?.cancel()
        let directory = url.deletingLastPathComponent()
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let fd = open(directory.path, O_EVTONLY)
        if fd >= 0 {
            let source = DispatchSource.makeFileSystemObjectSource(fileDescriptor: fd, eventMask: .write, queue: .main)
            source.setEventHandler { Task { @MainActor in onEdit() } }
            source.setCancelHandler { close(fd) }
            source.resume()
            watcher = source
        }
        timer?.invalidate()
        timer = Timer.scheduledTimer(withTimeInterval: interval, repeats: true) { _ in
            Task { @MainActor in onTick() }
        }
    }
}
