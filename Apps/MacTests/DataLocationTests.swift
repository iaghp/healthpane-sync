import Foundation
import Testing

// Tests for DataLocation: startup settlement, atomic moves, cloud/Trash refusal, and crash recovery.

private struct Place {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
    let defaults = UserDefaults(suiteName: UUID().uuidString)!
    var support: URL { root.appendingPathComponent("Application Support", isDirectory: true) }
    var defaultFolder: URL { support.appendingPathComponent("HealthPane", isDirectory: true) }

    func settle() -> DataLocation { DataLocation.settle(name: "HealthPane", defaultParent: support, defaults: defaults) }

    /// A data folder as a receiving Mac leaves it.
    func fill(_ folder: URL) throws {
        try FileManager.default.createDirectory(at: folder.appendingPathComponent("envelopes"), withIntermediateDirectories: true)
        try Data("db".utf8).write(to: folder.appendingPathComponent("health.sqlite"))
        try Data("e".utf8).write(to: folder.appendingPathComponent("envelopes/1.envelope"))
    }

    func folder(_ path: String) throws -> URL {
        let url = root.appendingPathComponent(path, isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    func askToMove(to parent: URL?) throws {
        defaults.set(try parent.map(DataLocation.bookmark(for:)) ?? Data(), forKey: DataLocation.Key.moveTo)
    }

    func remove() { try? FileManager.default.removeItem(at: root) }
}

private func exists(_ url: URL) -> Bool { FileManager.default.fileExists(atPath: url.path) }

@Test func withNothingChosenTheDataIsInApplicationSupport() {
    let place = Place()
    defer { place.remove() }
    let location = place.settle()
    #expect(location.folder == place.defaultFolder)
    #expect(location.isDefault && location.isUsable && location.problem == nil)
}

@Test func aMoveIsMadeAtTheNextLaunchAndRemembered() throws {
    let place = Place()
    defer { place.remove() }
    try place.fill(place.defaultFolder)
    let chosen = try place.folder("External")
    try place.askToMove(to: chosen)

    let moved = place.settle()
    let destination = chosen.appendingPathComponent("HealthPane", isDirectory: true)
    #expect(moved.folder.standardizedFileURL == destination.standardizedFileURL)
    #expect(!moved.isDefault && moved.isUsable && moved.problem == nil)
    #expect(exists(destination.appendingPathComponent("health.sqlite")))
    #expect(exists(destination.appendingPathComponent("envelopes/1.envelope")))
    #expect(!exists(place.defaultFolder), "moved, not copied")
    #expect(place.defaults.data(forKey: DataLocation.Key.moveTo) == nil, "asked for once")

    // The launch after finds it there without moving anything.
    #expect(place.settle().folder.standardizedFileURL == destination.standardizedFileURL)

    // And back to the default.
    try place.askToMove(to: nil)
    let back = place.settle()
    #expect(back.folder == place.defaultFolder && back.isDefault)
    #expect(exists(place.defaultFolder.appendingPathComponent("health.sqlite")))
    #expect(!exists(destination))
    #expect(place.defaults.data(forKey: DataLocation.Key.parent) == nil)
}

/// Refuses to overwrite an occupied destination folder and leaves the existing data in place.
@Test func aMoveOntoDataIsRefusedAndTheDataStays() throws {
    let place = Place()
    defer { place.remove() }
    try place.fill(place.defaultFolder)
    let chosen = try place.folder("External")
    try place.fill(chosen.appendingPathComponent("HealthPane"))
    try place.askToMove(to: chosen)

    let location = place.settle()
    #expect(location.folder == place.defaultFolder && location.isUsable)
    #expect(location.problem?.contains("stays in") == true)
    #expect(exists(place.defaultFolder.appendingPathComponent("health.sqlite")))
    #expect(place.defaults.data(forKey: DataLocation.Key.moveTo) == nil, "not tried again at every launch")
    // Refused before anything was recorded, so a later launch has no move to finish.
    #expect(place.defaults.data(forKey: DataLocation.Key.movingFrom) == nil)
    #expect(place.defaults.data(forKey: DataLocation.Key.parent) == nil)
}

@Test func aMissingDiskStopsTheAppFromUsingAnyFolder() throws {
    let place = Place()
    defer { place.remove() }
    let chosen = try place.folder("External")
    try place.askToMove(to: chosen)
    _ = place.settle()
    try FileManager.default.removeItem(at: chosen)
    try place.askToMove(to: nil)

    let location = place.settle()
    #expect(!location.isUsable)
    #expect(location.problem?.contains(chosen.path) == true)
    #expect(location.folder.lastPathComponent == "HealthPane")
    #expect(place.defaults.data(forKey: DataLocation.Key.moveTo) != nil)
    #expect(!exists(place.defaultFolder))
}

/// Rejects cloud-synced directories, Trash, nested paths, and occupied folders.
@Test func foldersThatCantHoldTheDataAreRefused() throws {
    let place = Place()
    defer { place.remove() }
    try place.fill(place.defaultFolder)
    func refusal(_ parent: URL) -> String? {
        DataLocation.refusal(for: parent, name: "HealthPane", current: place.defaultFolder)
    }
    #expect(refusal(try place.folder("Library/Mobile Documents/com~apple~CloudDocs/Health"))?.contains("cloud") == true)
    #expect(refusal(try place.folder("Library/CloudStorage/Dropbox"))?.contains("cloud") == true)
    #expect(refusal(place.defaultFolder.appendingPathComponent("envelopes"))?.contains("inside") == true)
    let occupied = try place.folder("Occupied")
    try place.fill(occupied.appendingPathComponent("HealthPane"))
    #expect(refusal(occupied)?.contains("already") == true)
    // An empty HealthPane folder, or a stray Finder file in one, isn't data.
    let empty = try place.folder("Empty/HealthPane").deletingLastPathComponent()
    try Data().write(to: empty.appendingPathComponent("HealthPane/.DS_Store"))
    #expect(refusal(empty) == nil)
    #expect(refusal(try place.folder("External")) == nil)
    // Where it already is, and Desktop and Documents, which can sync to iCloud.
    #expect(refusal(place.support)?.contains("already there") == true)
    let home = try #require(DataLocation.realHome)
    #expect(refusal(URL(fileURLWithPath: home + "/Documents/Health"))?.contains("Desktop and Documents") == true)
    #expect(refusal(URL(fileURLWithPath: home + "/Desktop"))?.contains("Desktop and Documents") == true)
    // Followed through a link: a link to iCloud Drive is iCloud Drive.
    let cloud = try place.folder("Library/Mobile Documents/com~apple~CloudDocs")
    let link = place.root.appendingPathComponent("Linked")
    try FileManager.default.createSymbolicLink(at: link, withDestinationURL: cloud)
    #expect(refusal(link)?.contains("cloud") == true)
    #expect(refusal(try place.folder(".Trash/Old"))?.contains("Trash") == true)
}

/// Recovers an interrupted move by keeping data at whichever side holds `health.sqlite` and deleting any partial staging copy.
@Test func aMoveCutShortIsFinishedAtTheNextLaunch() throws {
    let place = Place()
    defer { place.remove() }
    let chosen = try place.folder("External")
    let destination = chosen.appendingPathComponent("HealthPane", isDirectory: true)
    let halfCopy = chosen.appendingPathComponent(".HealthPane-moving", isDirectory: true)

    // Stopped before anything moved: the new parent saved, the data still in the default folder.
    try place.fill(place.defaultFolder)
    try place.fill(halfCopy)
    place.defaults.set(Data(), forKey: DataLocation.Key.movingFrom)
    DataLocation.save((try DataLocation.bookmark(for: chosen), chosen.path), in: place.defaults)
    let before = place.settle()
    #expect(before.folder == place.defaultFolder && before.isDefault && before.isUsable)
    #expect(!exists(halfCopy))
    #expect(place.defaults.data(forKey: DataLocation.Key.movingFrom) == nil)

    // Stopped after the rename: the data is at the destination, and stays there.
    try FileManager.default.moveItem(at: place.defaultFolder, to: destination)
    place.defaults.set(Data(), forKey: DataLocation.Key.movingFrom)
    DataLocation.save((try DataLocation.bookmark(for: chosen), chosen.path), in: place.defaults)
    let after = place.settle()
    #expect(after.folder.standardizedFileURL == destination.standardizedFileURL && after.isUsable)
}

@Test func aChosenFolderWithoutItsDataFolderIsUnusable() throws {
    let place = Place()
    defer { place.remove() }
    let chosen = try place.folder("External")
    try place.askToMove(to: chosen)
    _ = place.settle()
    try FileManager.default.moveItem(at: chosen.appendingPathComponent("HealthPane"), to: chosen.appendingPathComponent("Renamed"))
    let missing = place.settle()
    #expect(!missing.isUsable)
    #expect(missing.problem?.contains("can't be found") == true)

    let trash = try place.folder("Volume/.Trashes/501")
    try FileManager.default.createDirectory(at: trash.appendingPathComponent("HealthPane"), withIntermediateDirectories: true)
    DataLocation.save((try DataLocation.bookmark(for: trash), trash.path), in: place.defaults)
    #expect(place.settle().problem?.contains("Trash") == true)
}

/// Leaves data in place and reports an error when the requested move destination no longer exists at launch.
@Test func aMoveToAFolderThatIsGoneLeavesTheDataWhereItIs() throws {
    let place = Place()
    defer { place.remove() }
    try place.fill(place.defaultFolder)
    let chosen = try place.folder("External")
    try place.askToMove(to: chosen)
    try FileManager.default.removeItem(at: chosen)
    let location = place.settle()
    #expect(location.folder == place.defaultFolder && location.isUsable)
    #expect(location.problem?.contains("couldn't be found") == true)
    #expect(exists(place.defaultFolder.appendingPathComponent("health.sqlite")))
}

/// Allows moving onto an empty folder (even with `.DS_Store`), but rejects replacing a regular file.
@Test func aMoveGoesOntoAnEmptyFolderAndNotOntoAFile() throws {
    let place = Place()
    defer { place.remove() }
    try place.fill(place.defaultFolder)
    let chosen = try place.folder("External")
    try FileManager.default.createDirectory(at: chosen.appendingPathComponent("HealthPane"), withIntermediateDirectories: true)
    try Data().write(to: chosen.appendingPathComponent("HealthPane/.DS_Store"))
    try place.askToMove(to: chosen)
    #expect(place.settle().problem == nil)
    #expect(exists(chosen.appendingPathComponent("HealthPane/health.sqlite")))

    let other = try place.folder("Other")
    try Data().write(to: other.appendingPathComponent("HealthPane"))
    try place.askToMove(to: other)
    let failed = place.settle()
    #expect(failed.problem?.contains("stays in") == true)
    #expect(exists(chosen.appendingPathComponent("HealthPane/health.sqlite")))
}

@Test func aCopyOntoAnotherDiskAppearsWholeAndTheOriginalIsClearedAway() throws {
    let place = Place()
    defer { place.remove() }
    try place.fill(place.defaultFolder)
    let destination = try place.folder("External").appendingPathComponent("HealthPane", isDirectory: true)
    try DataLocation.copyIntoPlace(place.defaultFolder, at: destination)
    #expect(exists(destination.appendingPathComponent("envelopes/1.envelope")))
    #expect(!exists(destination.deletingLastPathComponent().appendingPathComponent(".HealthPane-moving")))
    #expect(DataLocation.clearAway(place.defaultFolder, defaultParent: place.support) == nil)
    #expect(!exists(place.defaultFolder))

    // A folder that can't be emptied: its contents can't be removed, the folder itself can be renamed.
    try place.fill(place.defaultFolder)
    let locked = place.defaultFolder.appendingPathComponent("envelopes")
    try FileManager.default.setAttributes([.posixPermissions: 0o555], ofItemAtPath: locked.path)
    defer {
        for folder in DiskUsage.earlierData(beside: place.defaultFolder) {
            try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: folder.appendingPathComponent("envelopes").path)
        }
    }
    let left = DataLocation.clearAway(place.defaultFolder, defaultParent: place.support)
    #expect(left?.contains("Earlier data") == true)
    #expect(!exists(place.defaultFolder))
    #expect(DiskUsage.earlierData(beside: place.defaultFolder).count == 1)

    // Custom parent folders outside Application Support aren't scanned by Settings › Storage, so direct the user to Finder.
    let chosen = try place.folder("Earlier/HealthPane")
    try place.fill(chosen)
    try FileManager.default.setAttributes([.posixPermissions: 0o555], ofItemAtPath: chosen.appendingPathComponent("envelopes").path)
    defer {
        for folder in DiskUsage.earlierData(beside: chosen) {
            try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: folder.appendingPathComponent("envelopes").path)
        }
    }
    #expect(DataLocation.clearAway(chosen, defaultParent: place.support)?.contains("in Finder") == true)
}

/// Keeps recovery state and blocks startup when a volume involved in an interrupted move is disconnected.
@Test func aMoveCutShortWaitsForAMissingDisk() throws {
    let place = Place()
    defer { place.remove() }
    let external = try place.folder("External")
    try place.fill(external.appendingPathComponent("HealthPane"))
    // Moving back to the default: the default saved, the start recorded, then the disk unplugged mid-copy.
    place.defaults.set(try DataLocation.bookmark(for: external), forKey: DataLocation.Key.movingFrom)
    DataLocation.save(nil, in: place.defaults)
    // Unplugged: a bookmark follows a folder moved on the same disk, so it is copied aside and deleted instead.
    let hidden = place.root.appendingPathComponent("Unplugged")
    try FileManager.default.copyItem(at: external, to: hidden)
    try FileManager.default.removeItem(at: external)

    let waiting = place.settle()
    #expect(!waiting.isUsable)
    #expect(waiting.problem?.contains("cut short") == true)
    #expect(place.defaults.data(forKey: DataLocation.Key.movingFrom) != nil)
    #expect(!exists(place.defaultFolder.appendingPathComponent("health.sqlite")))

    // Plugged in again: the data is found where it was, and that is the location again.
    try FileManager.default.copyItem(at: hidden, to: external)
    let back = place.settle()
    #expect(back.isUsable && !back.isDefault)
    #expect(back.folder.standardizedFileURL == external.appendingPathComponent("HealthPane").standardizedFileURL)
    #expect(place.defaults.data(forKey: DataLocation.Key.movingFrom) == nil)
}

/// When an interrupted move leaves databases at both source and destination, keeps the destination and archives the source as earlier data.
@Test func aMoveCutShortAfterTheCopySetsTheOriginalAside() throws {
    let place = Place()
    defer { place.remove() }
    let chosen = try place.folder("External")
    try place.fill(place.defaultFolder)
    try place.fill(chosen.appendingPathComponent("HealthPane"))
    place.defaults.set(Data(), forKey: DataLocation.Key.movingFrom)
    DataLocation.save((try DataLocation.bookmark(for: chosen), chosen.path), in: place.defaults)

    let location = place.settle()
    #expect(location.folder.standardizedFileURL == chosen.appendingPathComponent("HealthPane").standardizedFileURL)
    #expect(!exists(place.defaultFolder))
    let aside = try #require(DiskUsage.earlierData(beside: place.defaultFolder).first)
    #expect(exists(aside.appendingPathComponent("health.sqlite")))
}

/// Rejects a bookmarked folder that was moved into a cloud-synced directory in Finder.
@Test func aFolderMovedSomewhereThatSyncsIsntUsedOrMovedTo() throws {
    let place = Place()
    defer { place.remove() }
    try place.fill(place.defaultFolder)
    let chosen = try place.folder("External")
    try place.askToMove(to: chosen)
    try FileManager.default.createDirectory(at: place.root.appendingPathComponent("Library/Mobile Documents"), withIntermediateDirectories: true)
    try FileManager.default.moveItem(at: chosen, to: place.root.appendingPathComponent("Library/Mobile Documents/External"))
    let refused = place.settle()
    #expect(refused.folder == place.defaultFolder && refused.isUsable)
    #expect(refused.problem?.contains("wasn't moved") == true)
    #expect(exists(place.defaultFolder.appendingPathComponent("health.sqlite")))

    // Chosen and moved there already: the data there isn't used.
    let synced = place.root.appendingPathComponent("Library/Mobile Documents/External")
    try FileManager.default.moveItem(at: place.defaultFolder, to: synced.appendingPathComponent("HealthPane"))
    DataLocation.save((try DataLocation.bookmark(for: synced), synced.path), in: place.defaults)
    let stopped = place.settle()
    #expect(!stopped.isUsable)
    #expect(stopped.problem?.contains("can leave this Mac") == true)
}

/// Locating a moved folder requires an existing database outside Trash and cloud-synced directories.
@Test func findingTheDataNeedsItsDatabase() throws {
    let place = Place()
    defer { place.remove() }
    let moved = try place.folder("Moved")
    #expect(DataLocation.notTheData(in: moved, name: "HealthPane") != nil)
    try place.fill(moved.appendingPathComponent("HealthPane"))
    #expect(DataLocation.notTheData(in: moved, name: "HealthPane") == nil)
    let trashed = try place.folder(".Trash/Moved")
    try place.fill(trashed.appendingPathComponent("HealthPane"))
    #expect(DataLocation.notTheData(in: trashed, name: "HealthPane")?.contains("Trash") == true)
    let synced = try place.folder("Library/Mobile Documents/Moved")
    try place.fill(synced.appendingPathComponent("HealthPane"))
    #expect(DataLocation.notTheData(in: synced, name: "HealthPane")?.contains("cloud") == true)
}

/// Choosing to start over or locate the folder clears interrupted move recovery state.
@Test func startingAgainOrFindingTheDataEndsTheWait() throws {
    let place = Place()
    defer { place.remove() }
    func waitForAMissingDisk() throws {
        place.defaults.set(try DataLocation.bookmark(for: try place.folder("Gone")), forKey: DataLocation.Key.movingFrom)
        try FileManager.default.removeItem(at: place.root.appendingPathComponent("Gone"))
        DataLocation.save(nil, in: place.defaults)
        try place.askToMove(to: nil)
        #expect(!place.settle().isUsable)
    }

    try waitForAMissingDisk()
    DataLocation.startAgain(in: place.defaults)
    let fresh = place.settle()
    #expect(fresh.isUsable && fresh.isDefault && fresh.problem == nil)

    try waitForAMissingDisk()
    let elsewhere = try place.folder("Elsewhere")
    try place.fill(elsewhere.appendingPathComponent("HealthPane"))
    DataLocation.found((try DataLocation.bookmark(for: elsewhere), elsewhere.path), in: place.defaults)
    let found = place.settle()
    #expect(found.isUsable && !found.isDefault)
    #expect(found.folder.standardizedFileURL == elsewhere.appendingPathComponent("HealthPane").standardizedFileURL)
    #expect(place.defaults.data(forKey: DataLocation.Key.moveTo) == nil)
}
