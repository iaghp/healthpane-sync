import Foundation

/// Always `<parent>/<name>`, so both Mac apps can share a chosen parent. Settled once at launch, before anything opens.
/// Never falls back to an empty folder while the Keychain trusts an iPhone: an empty database would look like missing
/// history. An unavailable disk, a missing folder or the Trash marks the location unusable instead.
struct DataLocation: Equatable, Sendable {
    let folder: URL
    let isDefault: Bool
    /// Whether the folder can be used. When it can't, nothing is opened or received.
    let isUsable: Bool
    let problem: String?

    enum Key {
        static let parent = "data.parent"
        static let parentPath = "data.parentPath"
        static let moveTo = "data.moveTo"
        /// The parent a move under way started from (empty data for the default), saved before anything is moved and
        /// removed once it is settled. Found at launch, it means the app stopped partway: `recover` finds the data.
        static let movingFrom = "data.movingFrom"
    }

    enum MoveError: LocalizedError, Equatable {
        case occupied

        var errorDescription: String? { "that folder already has data in it" }
    }

    static func settle(name: String, defaultParent: URL, defaults: UserDefaults) -> DataLocation {
        if let problem = recover(name: name, defaultParent: defaultParent, defaults: defaults) {
            return unusable(name: name, defaults: defaults, problem: problem)
        }
        let defaultFolder = defaultParent.appendingPathComponent(name, isDirectory: true)
        guard let bookmark = defaults.data(forKey: Key.parent) else {
            return moveIfAsked(from: defaultFolder, isDefault: true, name: name, defaultParent: defaultParent, defaults: defaults)
        }
        guard let parent = resolve(bookmark, saveAs: Key.parent, in: defaults) else {
            return unusable(name: name, defaults: defaults, reason: "isn't available. Connect the disk it is on, then open the app again.")
        }
        let folder = parent.appendingPathComponent(name, isDirectory: true)
        // A bookmark follows a folder moved in Finder. In the Trash, it would go with the Trash when it is emptied;
        // somewhere that syncs, the Health data would leave this Mac. Missing, it was moved away or deleted:
        // starting again there would be starting with nothing.
        if isInTrash(folder) {
            return unusable(name: name, defaults: defaults, reason: "is in the Trash. Put it back, then open the app again.")
        }
        if let reason = leavesThisMac(parent) {
            return unusable(name: name, defaults: defaults,
                            problem: "Your Health data is in \(folder.path), which has moved somewhere it can leave this Mac. \(reason) Move it out, then open the app again.")
        }
        guard isFolder(folder) else {
            return unusable(name: name, defaults: defaults, reason: "can't be found. Put it back, or choose where it is now in Settings › Storage.")
        }
        return moveIfAsked(from: folder, isDefault: false, name: name, defaultParent: defaultParent, defaults: defaults)
    }

    private static func moveIfAsked(from current: URL, isDefault: Bool, name: String, defaultParent: URL,
                                    defaults: UserDefaults) -> DataLocation {
        let stays = DataLocation(folder: current, isDefault: isDefault, isUsable: true, problem: nil)
        guard let target = defaults.data(forKey: Key.moveTo) else { return stays }
        // Asked for once: whatever happens now, it isn't tried again at every launch.
        defaults.removeObject(forKey: Key.moveTo)
        guard let parent = target.isEmpty ? defaultParent : resolve(target, saveAs: nil, in: defaults) else {
            return stays.with(problem: "The folder you chose for your Health data couldn't be found, so it stays in \(current.path).")
        }
        let destination = parent.appendingPathComponent(name, isDirectory: true)
        guard destination.standardizedFileURL != current.standardizedFileURL else { return stays }
        // Checked again: the folder may have been moved in Finder since it was chosen, and the bookmark follows it.
        if let reason = leavesThisMac(parent) ?? (isInTrash(parent) ? "That folder is in the Trash." : nil) {
            return stays.with(problem: "Your Health data wasn't moved to \(destination.path). \(reason) It stays in \(current.path).")
        }
        // Before anything is recorded: `recover` takes a database at the destination for the one this move put there,
        // which holds only if the destination had none when the move began.
        if isOccupied(destination) {
            return stays.with(problem: "Your Health data wasn't moved to \(destination.path): \(MoveError.occupied.localizedDescription). It stays in \(current.path).")
        }
        // Where it goes is saved before anything is moved, with where it came from: stopped partway, the next launch
        // finds the data in one place or the other (`recover`), rather than looking where it no longer is.
        let previousParent = defaults.data(forKey: Key.parent)
        let previousPath = defaults.string(forKey: Key.parentPath)
        defaults.set(previousParent ?? Data(), forKey: Key.movingFrom)
        save(target.isEmpty ? nil : (target, parent.path), in: defaults)
        let leftBehind: String?
        do {
            leftBehind = try move(current, to: destination, defaultParent: defaultParent)
        } catch {
            save(previousParent.map { ($0, previousPath ?? current.deletingLastPathComponent().path) }, in: defaults)
            defaults.removeObject(forKey: Key.movingFrom)
            return stays.with(problem: "Couldn't move your Health data to \(destination.path), so it stays in \(current.path) (\(error.localizedDescription)).")
        }
        defaults.removeObject(forKey: Key.movingFrom)
        return DataLocation(folder: destination, isDefault: target.isEmpty, isUsable: true, problem: leftBehind)
    }

    /// Finishes a move interrupted mid-flight. The active dataset is wherever `health.sqlite` resides:
    /// if it reached the destination, any remaining copy at the source is renamed aside as earlier data
    /// (never deleted); otherwise the previous location is restored. Removes any temporary staging copy.
    /// Returns an error if either volume is disconnected so the app waits instead of opening an empty database.
    static func recover(name: String, defaultParent: URL, defaults: UserDefaults) -> String? {
        guard let from = defaults.data(forKey: Key.movingFrom) else { return nil }
        let toParent: URL? = defaults.data(forKey: Key.parent).map { resolve($0, saveAs: nil, in: defaults) } ?? defaultParent
        let fromParent: URL? = from.isEmpty ? defaultParent : resolve(from, saveAs: nil, in: defaults)
        let destination = toParent?.appendingPathComponent(name, isDirectory: true)
        let source = fromParent?.appendingPathComponent(name, isDirectory: true)
        if let destination { try? FileManager.default.removeItem(at: copyFolder(for: destination)) }
        if let destination, hasDatabase(destination) {
            if let source, source.standardizedFileURL != destination.standardizedFileURL, hasDatabase(source) {
                try? FileManager.default.moveItem(at: source, to: DiskUsage.previousFolder(for: source))
            }
        } else if let source, let fromParent, hasDatabase(source) {
            save(from.isEmpty ? nil : (from, fromParent.path), in: defaults)
        } else if destination == nil || source == nil {
            return "A move of your Health data was cut short, and the disk it was on isn't connected. Connect it, then open the app again."
        }
        // Both places checked, and neither has a database: nothing had been received, so there is nothing to find.
        defaults.removeObject(forKey: Key.movingFrom)
        return nil
    }

    /// Moves the data folder `source` to `destination`, whole or not at all. On the same disk it is renamed. Onto
    /// another it is copied beside the destination and renamed into place (`copyIntoPlace`); only then is the
    /// original cleared away. Returns what couldn't be cleared away, in words, once the data is safely moved.
    static func move(_ source: URL, to destination: URL, defaultParent: URL) throws -> String? {
        let files = FileManager.default
        if isOccupied(destination) { throw MoveError.occupied }
        if files.fileExists(atPath: destination.path) { try files.removeItem(at: destination) }
        try files.createDirectory(at: destination.deletingLastPathComponent(), withIntermediateDirectories: true)
        guard files.fileExists(atPath: source.path) else {
            // Nothing received yet: an empty folder, so the next launch finds one where it looks.
            try files.createDirectory(at: destination, withIntermediateDirectories: true)
            return nil
        }
        if let volume = volume(of: source), volume.isEqual(Self.volume(of: destination.deletingLastPathComponent())) {
            try files.moveItem(at: source, to: destination)
            return nil
        }
        try copyIntoPlace(source, at: destination)
        return clearAway(source, defaultParent: defaultParent)
    }

    /// Copies `source` beside `destination` under a hidden name and renames it into place, so `destination` only ever
    /// appears whole. A copy that fails is removed.
    static func copyIntoPlace(_ source: URL, at destination: URL) throws {
        let files = FileManager.default
        let copy = copyFolder(for: destination)
        try? files.removeItem(at: copy)
        do {
            try files.copyItem(at: source, to: copy)
            try files.moveItem(at: copy, to: destination)
        } catch {
            try? files.removeItem(at: copy)
            throw error
        }
    }

    /// If the original can't be removed it is renamed as earlier data, so a partial folder never keeps the data folder's name.
    static func clearAway(_ source: URL, defaultParent: URL) -> String? {
        do {
            try FileManager.default.removeItem(at: source)
            return nil
        } catch {
            let earlier = DiskUsage.previousFolder(for: source)
            if (try? FileManager.default.moveItem(at: source, to: earlier)) != nil {
                let listed = source.deletingLastPathComponent().standardizedFileURL == defaultParent.standardizedFileURL
                return "Your Health data moved. The copy left in \(earlier.path) couldn't all be removed (\(error.localizedDescription)); "
                    + (listed ? "delete it from Earlier data." : "delete it in Finder.")
            }
            return "Your Health data moved. The copy left in \(source.path) couldn't be removed (\(error.localizedDescription)); delete it in Finder."
        }
    }

    /// Because the SQLite database is stored unencrypted on disk, cloud-synced folders (iCloud Drive,
    /// system CloudStorage providers, Desktop/Documents) and network volumes are rejected.
    static func refusal(for parent: URL, name: String, current: URL, size: Int64 = 0) -> String? {
        if let reason = leavesThisMac(parent) { return reason }
        if isInTrash(parent) { return "That folder is in the Trash. Choose one outside it." }
        let parent = parent.resolvingSymlinksInPath().standardizedFileURL
        let current = current.resolvingSymlinksInPath().standardizedFileURL
        let path = parent.path + "/"
        let values = try? parent.resourceValues(forKeys: [.isWritableKey, .volumeAvailableCapacityForImportantUsageKey, .volumeIdentifierKey])
        let destination = parent.appendingPathComponent(name, isDirectory: true).standardizedFileURL
        if destination == current {
            return "Your Health data is already there."
        }
        if path.hasPrefix(current.path + "/") {
            return "That folder is inside the one your Health data is in. Choose one outside it."
        }
        if values?.isWritable == false {
            return "This app can't write to that folder. Choose another."
        }
        if isOccupied(destination) {
            return "That folder already has a \(name) folder with data in it. Choose another, or move that one away first."
        }
        // Onto another disk the data is copied, so it needs the room.
        if let free = values?.volumeAvailableCapacityForImportantUsage, free < size,
           let volume = values?.volumeIdentifier as? NSObject, !volume.isEqual(Self.volume(of: current.deletingLastPathComponent())) {
            return "That disk doesn't have room for your Health data (\(size.formatted(.byteCount(style: .file))))."
        }
        return nil
    }

    static func leavesThisMac(_ parent: URL) -> String? {
        let parent = parent.resolvingSymlinksInPath().standardizedFileURL
        let path = parent.path + "/"
        var enclosing = parent
        var ubiquitous = false
        while !ubiquitous, enclosing.pathComponents.count > 1 {
            ubiquitous = (try? enclosing.resourceValues(forKeys: [.isUbiquitousItemKey]).isUbiquitousItem) == true
            enclosing = enclosing.deletingLastPathComponent()
        }
        if ubiquitous || ["/Library/Mobile Documents/", "/Library/CloudStorage/"].contains(where: path.contains) {
            return "That folder syncs to iCloud Drive or another cloud service. Your Health data is kept unencrypted on disk, so it stays out of folders that leave this Mac."
        }
        if let home = realHome, ["Desktop", "Documents"].contains(where: { path.hasPrefix(home + "/\($0)/") }) {
            return "Desktop and Documents can sync to iCloud. Your Health data is kept unencrypted on disk, so choose a folder outside them."
        }
        if (try? parent.resourceValues(forKeys: [.volumeIsLocalKey]).volumeIsLocal) == false {
            return "That folder is on a network disk. Your Health data is kept unencrypted on disk, so it stays on disks connected to this Mac."
        }
        return nil
    }

    static func notTheData(in parent: URL, name: String) -> String? {
        if let reason = leavesThisMac(parent) { return reason }
        if isInTrash(parent) { return "That folder is in the Trash. Put it back first." }
        return hasDatabase(parent.appendingPathComponent(name, isDirectory: true)) ? nil
            : "That folder has no \(name) folder with your Health data in it. Choose the folder that holds it."
    }

    static func found(_ parent: (bookmark: Data, path: String), in defaults: UserDefaults) {
        save(parent, in: defaults)
        defaults.removeObject(forKey: Key.moveTo)
        defaults.removeObject(forKey: Key.movingFrom)
    }

    static func startAgain(in defaults: UserDefaults) {
        save(nil, in: defaults)
        defaults.removeObject(forKey: Key.moveTo)
        defaults.removeObject(forKey: Key.movingFrom)
    }

    static func bookmark(for url: URL) throws -> Data {
        try url.bookmarkData(options: isSandboxed ? .withSecurityScope : [], includingResourceValuesForKeys: nil, relativeTo: nil)
    }

    static func save(_ parent: (bookmark: Data, path: String)?, in defaults: UserDefaults) {
        if let parent {
            defaults.set(parent.bookmark, forKey: Key.parent)
            defaults.set(parent.path, forKey: Key.parentPath)
        } else {
            defaults.removeObject(forKey: Key.parent)
            defaults.removeObject(forKey: Key.parentPath)
        }
    }

    static var isSandboxed: Bool { ProcessInfo.processInfo.environment["APP_SANDBOX_CONTAINER_ID"] != nil }

    /// The user's real home directory (`NSHomeDirectory()` returns the sandbox container when sandboxed).
    static var realHome: String? {
        getpwuid(getuid()).flatMap { String(validatingCString: $0.pointee.pw_dir) }
    }

    private func with(problem: String) -> DataLocation {
        DataLocation(folder: folder, isDefault: isDefault, isUsable: isUsable, problem: problem)
    }

    private static func unusable(name: String, defaults: UserDefaults, reason: String) -> DataLocation {
        let folder = chosenFolder(name: name, defaults: defaults)
        return unusable(name: name, defaults: defaults, problem: folder.map { "Your Health data is in \($0.path), which \(reason)" }
                            ?? "Your Health data is in a folder that \(reason)")
    }

    private static func unusable(name: String, defaults: UserDefaults, problem: String) -> DataLocation {
        DataLocation(folder: chosenFolder(name: name, defaults: defaults) ?? URL(fileURLWithPath: "/"), isDefault: false,
                     isUsable: false, problem: problem)
    }

    private static func chosenFolder(name: String, defaults: UserDefaults) -> URL? {
        defaults.string(forKey: Key.parentPath).map { URL(fileURLWithPath: $0).appendingPathComponent(name, isDirectory: true) }
    }

    static func isInTrash(_ url: URL) -> Bool {
        url.resolvingSymlinksInPath().pathComponents.contains { $0 == ".Trash" || $0 == ".Trashes" }
    }

    /// Whether `url` is on the disk this Mac started up from, which FileVault covers. Taken as yes when it can't be told:
    /// it is used only to add a caution.
    static func isOnStartupDisk(_ url: URL) -> Bool {
        guard let here = volume(of: url), let startup = volume(of: URL(fileURLWithPath: "/")) else { return true }
        return here.isEqual(startup)
    }

    private static func resolve(_ bookmark: Data, saveAs key: String?, in defaults: UserDefaults) -> URL? {
        var stale = false
        // Never prompt or mount volumes at launch; treat disconnected disks as unusable instead.
        var options: URL.BookmarkResolutionOptions = [.withoutUI, .withoutMounting]
        if isSandboxed { options.insert(.withSecurityScope) }
        guard let url = try? URL(resolvingBookmarkData: bookmark, options: options, relativeTo: nil, bookmarkDataIsStale: &stale)
        else { return nil }
        // Before looking: under the sandbox a folder outside the container can't be checked until access starts.
        // Held until the app quits, since the data folder is in use for as long as it runs.
        let accessing = url.startAccessingSecurityScopedResource()
        guard isFolder(url) else {
            if accessing { url.stopAccessingSecurityScopedResource() }
            return nil
        }
        if stale, let key, let fresh = try? Self.bookmark(for: url) { defaults.set(fresh, forKey: key) }
        return url
    }

    private static func isFolder(_ url: URL) -> Bool {
        var directory: ObjCBool = false
        return FileManager.default.fileExists(atPath: url.path, isDirectory: &directory) && directory.boolValue
    }

    /// Whether something is where the data folder would go: a folder with anything in it but Finder's own file, where
    /// two datasets would mix, or a file, which must not be replaced. Nothing there, or an empty folder, is free.
    private static func isOccupied(_ folder: URL) -> Bool {
        guard FileManager.default.fileExists(atPath: folder.path) else { return false }
        guard isFolder(folder), let inside = try? FileManager.default.contentsOfDirectory(atPath: folder.path) else { return true }
        return !inside.allSatisfy { $0 == ".DS_Store" }
    }

    private static func hasDatabase(_ folder: URL) -> Bool {
        FileManager.default.fileExists(atPath: folder.appendingPathComponent("health.sqlite").path)
    }

    private static func copyFolder(for destination: URL) -> URL {
        destination.deletingLastPathComponent().appendingPathComponent(".\(destination.lastPathComponent)-moving", isDirectory: true)
    }

    private static func volume(of url: URL) -> NSObject? {
        (try? url.resourceValues(forKeys: [.volumeIdentifierKey]))?.volumeIdentifier as? NSObject
    }
}
