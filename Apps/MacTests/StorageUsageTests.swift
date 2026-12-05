import Foundation
import HealthPaneSync
import Testing

@Test func diskUsageSplitsTheDatabaseEnvelopesAndTheRest() throws {
    let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: folder) }
    func write(_ path: String, bytes: Int) throws {
        let file = folder.appendingPathComponent(path)
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(count: bytes).write(to: file)
    }
    try write("health.sqlite", bytes: 40_000)
    try write("health.sqlite-wal", bytes: 20_000)
    try write("envelopes/0001.envelope", bytes: 30_000)
    try write("envelopes/sub/0002.envelope", bytes: 30_000)
    try write("inbox/held/health.sqlite", bytes: 5_000)  // only the top-level files are the database
    try write("relay-cursor.json", bytes: 100)

    let usage = DiskUsage.measure(folder)
    // Allocated sizes round up to whole blocks, so at least the bytes written, and not wildly more.
    #expect(usage.database >= 60_000 && usage.database < 80_000)
    #expect(usage.envelopes >= 60_000 && usage.envelopes < 80_000)
    #expect(usage.other >= 5_100 && usage.other < 20_000)
    #expect(usage.total == usage.database + usage.envelopes + usage.other + usage.archived)
}

@Test func diskUsageCountsEarlierDatasetsBesideTheFolder() throws {
    let parent = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: parent) }
    let folder = parent.appendingPathComponent("HealthPane")
    for (path, bytes) in [("HealthPane/health.sqlite", 10_000), ("HealthPane-previous-20261119T1200/health.sqlite", 50_000),
                          ("Unrelated/file", 90_000)] {
        let file = parent.appendingPathComponent(path)
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(count: bytes).write(to: file)
    }
    let usage = DiskUsage.measure(folder)
    #expect(usage.archived >= 50_000 && usage.archived < 70_000)
    #expect(usage.total == usage.database + usage.envelopes + usage.other + usage.archived)
    // A move takes the data folder, not the earlier data beside it.
    #expect(usage.inFolder == usage.total - usage.archived)
}

private func containerWithLookalikes() throws -> URL {
    let parent = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    for path in ["HealthPane/health.sqlite", "HealthPane-previous-20261119T1200/health.sqlite", "HealthPane-backup-1/x",
                 "HealthPane-notes/x", "HealthPaneX/x", "Other/x"] {
        let file = parent.appendingPathComponent(path)
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(count: 10).write(to: file)
    }
    try Data(count: 10).write(to: parent.appendingPathComponent("HealthPane-export.jsonl"))
    try Data(count: 10).write(to: parent.appendingPathComponent("HealthPane-previous-file"))
    // A link named like earlier data, to a folder elsewhere: deleting it must not reach what it points at.
    try FileManager.default.createSymbolicLink(at: parent.appendingPathComponent("HealthPane-previous-link"),
                                               withDestinationURL: parent.appendingPathComponent("Other"))
    return parent
}

@Test func earlierDataIsOnlyTheFoldersHealthPaneMakes() throws {
    let parent = try containerWithLookalikes()
    defer { try? FileManager.default.removeItem(at: parent) }
    let picked = DiskUsage.earlierData(beside: parent.appendingPathComponent("HealthPane")).map(\.lastPathComponent)
    #expect(picked == ["HealthPane-backup-1", "HealthPane-previous-20261119T1200"])
    // A folder given with a trailing slash or a `..` in its path picks the same.
    let messy = parent.appendingPathComponent("Other/../HealthPane/")
    #expect(DiskUsage.earlierData(beside: messy).map(\.lastPathComponent) == picked)
}

/// Each Mac app archives datasets using its own folder prefix, so HealthPane and Receiver never offer each other's archives for deletion.
@Test func aDatasetMovedAsideBelongsToTheAppThatMovedIt() throws {
    let parent = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: parent) }
    let dashboard = parent.appendingPathComponent("HealthPane"), receiver = parent.appendingPathComponent("HealthPane Receiver")
    let moved = [DiskUsage.previousFolder(for: dashboard), DiskUsage.previousFolder(for: receiver)]
    for folder in [dashboard, receiver] + moved {
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    }
    #expect(DiskUsage.earlierData(beside: dashboard).map(\.lastPathComponent) == [moved[0].lastPathComponent])
    #expect(DiskUsage.earlierData(beside: receiver).map(\.lastPathComponent) == [moved[1].lastPathComponent])
    #expect(moved[0].deletingLastPathComponent().standardizedFileURL == parent.standardizedFileURL)
}

@Test func removingEarlierDataTakesOnlyWhatWasConfirmed() throws {
    let parent = try containerWithLookalikes()
    defer { try? FileManager.default.removeItem(at: parent) }
    let folder = parent.appendingPathComponent("HealthPane")
    let confirmed = DiskUsage.measure(folder)
    #expect(confirmed.earlierFolders.count == 2 && confirmed.archived > 0)
    // Created after the confirmation snapshot was taken, so it must remain untouched.
    try FileManager.default.createDirectory(at: parent.appendingPathComponent("HealthPane-previous-20261120T0900"),
                                            withIntermediateDirectories: true)
    try DiskUsage.removeEarlierData(confirmed.earlierFolders, permanently: true)
    #expect(try FileManager.default.contentsOfDirectory(atPath: parent.path).sorted() == [
        "HealthPane", "HealthPane-export.jsonl", "HealthPane-notes", "HealthPane-previous-20261120T0900",
        "HealthPane-previous-file", "HealthPane-previous-link", "HealthPaneX", "Other",
    ])
    #expect(FileManager.default.fileExists(atPath: folder.appendingPathComponent("health.sqlite").path))
    #expect(FileManager.default.fileExists(atPath: parent.appendingPathComponent("Other/x").path))
    // Retrying permanent deletion after a partial Trash move skips already-deleted folders.
    try DiskUsage.removeEarlierData(confirmed.earlierFolders, permanently: true)
}

/// Measures earlier-data archives beside the default folder too after moving to a custom location.
@Test func earlierDataIsFoundBesideTheDefaultFolderToo() throws {
    let parent = try containerWithLookalikes()
    defer { try? FileManager.default.removeItem(at: parent) }
    let defaultFolder = parent.appendingPathComponent("HealthPane")
    let moved = parent.appendingPathComponent("External/HealthPane")
    try FileManager.default.createDirectory(at: moved, withIntermediateDirectories: true)
    #expect(DiskUsage.measure(moved).earlierFolders.isEmpty)
    let usage = DiskUsage.measure(moved, alsoBeside: [defaultFolder, defaultFolder])
    #expect(usage.earlierFolders.map(\.lastPathComponent) == ["HealthPane-backup-1", "HealthPane-previous-20261119T1200"])
    #expect(usage.archived > 0)
    // Still counts earlier data beside the default folder when the active folder is unavailable.
    let unusable = DiskUsage.measure(nil, alsoBeside: [defaultFolder])
    #expect(unusable.earlierFolders == usage.earlierFolders)
    #expect(unusable.total == unusable.archived && unusable.archived > 0)
    // Nonexistent active folders still scan `alsoBeside` for earlier data.
    #expect(DiskUsage.measure(parent.appendingPathComponent("Missing/HealthPane"), alsoBeside: [defaultFolder]).earlierFolders == usage.earlierFolders)
}

@Test func diskUsageOfAMissingFolderIsZero() {
    #expect(DiskUsage.measure(URL(filePath: "/nonexistent-\(UUID())")) == DiskUsage())
}

@MainActor @Test func batchLogKeepsTheNewestAndCountsEverything() {
    let log = BatchLog()
    let start = Date(timeIntervalSince1970: 1_000_000)
    for second in 0..<60 {
        log.received(bytes: 1_000, via: .wifi, at: start.addingTimeInterval(Double(second)))
    }
    log.received(7, bytes: nil, via: .relay, at: start.addingTimeInterval(60))

    #expect(log.entries.count == BatchLog.limit)
    #expect(log.entries.first?.route == .relay)
    #expect(log.entries.last?.date == start.addingTimeInterval(11))
    #expect(log.wifiBatches == 60 && log.wifiBytes == 60_000 && log.relayBatches == 7)
}

@MainActor @Test func batchLogMarksOnlyWhatArrivedBeforeAnInboxPassAsApplied() {
    let log = BatchLog()
    let start = Date(timeIntervalSince1970: 1_000_000)
    log.received(bytes: 10, via: .wifi, at: start)
    log.received(bytes: 10, via: .wifi, at: start.addingTimeInterval(2))
    log.applied(receivedBefore: start.addingTimeInterval(1))
    #expect(log.entries.map(\.applied) == [false, true])
}
