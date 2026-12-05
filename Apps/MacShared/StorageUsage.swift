import Foundation
import Observation

struct DiskUsage: Equatable, Sendable {
    var database: Int64 = 0
    /// The `envelopes` folder: received batches waiting to be applied (deleted once applied).
    var envelopes: Int64 = 0
    /// Everything else: the inbox's held and rejected batches, cursors, the pairing link.
    var other: Int64 = 0
    /// Folders beside the data folder that `earlierData` picks: earlier datasets moved aside when a new one paired
    /// (`previousFolder`) and backups. Still HealthPane's disk space, so counted.
    var archived: Int64 = 0
    /// Those folders, as measured: what Delete… offers and removes, so it never takes one that appeared since.
    var earlierFolders: [URL] = []

    var total: Int64 { database + envelopes + other + archived }
    /// What is in the data folder itself, which is what a move takes: earlier data stays where it is.
    var inFolder: Int64 { database + envelopes + other }

    /// Sums allocated disk space for files in `folder`. Performs filesystem traversal, so call off
    /// the main actor (the envelopes folder can hold many pending batch files during a full-history sync).
    /// Earlier data is looked for beside `folder` and beside each of `alsoBeside`: a dataset moved aside stays where it
    /// was made, which is beside the default folder for data that was there then.
    static func measure(_ folder: URL?, alsoBeside: [URL] = []) -> DiskUsage {
        var usage = DiskUsage()
        let keys: Set<URLResourceKey> = [.isRegularFileKey, .totalFileAllocatedSizeKey]
        if let folder, let files = FileManager.default.enumerator(at: folder, includingPropertiesForKeys: Array(keys)) {
            let base = folder.standardizedFileURL.pathComponents.count
            for case let file as URL in files {
                guard let values = try? file.resourceValues(forKeys: keys), values.isRegularFile == true else { continue }
                // Allocated rather than logical size: what the file really takes on disk, as Finder counts it.
                let size = Int64(values.totalFileAllocatedSize ?? 0)
                let path = file.standardizedFileURL.pathComponents.dropFirst(base)
                if path.first == "envelopes" {
                    usage.envelopes += size
                } else if path.count == 1, path.first?.hasPrefix("health.sqlite") == true {
                    usage.database += size
                } else {
                    usage.other += size
                }
            }
        }
        var earlier: [URL] = []
        for place in [folder].compactMap({ $0 }) + alsoBeside {
            for found in earlierData(beside: place) where !earlier.contains(found) { earlier.append(found) }
        }
        usage.earlierFolders = earlier
        for earlier in usage.earlierFolders {
            usage.archived += allocatedBytes(in: earlier)
        }
        return usage
    }

    /// Named for the folder and the time, so each Mac app finds its own again and never the other's.
    static func previousFolder(for folder: URL) -> URL {
        let time = Date.now.formatted(.iso8601.year().month().day().time(includingFractionalSeconds: false).timeSeparator(.omitted))
        return folder.deletingLastPathComponent().appendingPathComponent("\(folder.lastPathComponent)-previous-\(time)")
    }

    /// The earlier data beside `folder`: folders, not files or links, named after it, `<folder>-previous-<date>`
    /// (`previousFolder`) and `<folder>-backup-…` (a copy made by hand before an upgrade). Nothing else that
    /// happens to start with the folder's name, since Delete… removes these.
    static func earlierData(beside folder: URL) -> [URL] {
        let folder = folder.standardizedFileURL
        let keys: [URLResourceKey] = [.isDirectoryKey, .isSymbolicLinkKey]
        let siblings = (try? FileManager.default.contentsOfDirectory(at: folder.deletingLastPathComponent(),
                                                                     includingPropertiesForKeys: keys)) ?? []
        return siblings.filter { sibling in
            let name = sibling.lastPathComponent
            guard ["previous", "backup"].contains(where: { name.hasPrefix("\(folder.lastPathComponent)-\($0)-") }),
                  // Of the entry itself: a link to a folder is a link, and isn't followed.
                  let values = try? sibling.resourceValues(forKeys: Set(keys)) else { return false }
            return values.isDirectory == true && values.isSymbolicLink != true
        }
        .map(\.standardizedFileURL)
        .sorted { $0.lastPathComponent < $1.lastPathComponent }
    }

    /// Only removes the exact URLs passed in and skips any already removed. Call off the main actor.
    static func removeEarlierData(_ folders: [URL], permanently: Bool) throws {
        for earlier in folders where (try? earlier.checkResourceIsReachable()) == true {
            if permanently {
                try FileManager.default.removeItem(at: earlier)
            } else {
                try FileManager.default.trashItem(at: earlier, resultingItemURL: nil)
            }
        }
    }

    private static func allocatedBytes(in folder: URL) -> Int64 {
        let keys: Set<URLResourceKey> = [.isRegularFileKey, .totalFileAllocatedSizeKey]
        guard let files = FileManager.default.enumerator(at: folder, includingPropertiesForKeys: Array(keys)) else { return 0 }
        var total: Int64 = 0
        for case let file as URL in files {
            guard let values = try? file.resourceValues(forKeys: keys), values.isRegularFile == true else { continue }
            total += Int64(values.totalFileAllocatedSize ?? 0)
        }
        return total
    }
}

@MainActor @Observable
final class BatchLog {
    enum Route: Sendable { case wifi, relay }

    struct Entry: Identifiable, Equatable {
        let id = UUID()
        let date: Date
        let route: Route
        let batches: Int
        /// `nil` for the relay, whose collection doesn't report sizes.
        let bytes: Int?
        var applied = false
    }

    /// Enough to watch a sync arrive without the list growing with every batch of a whole history.
    static let limit = 50

    private(set) var entries: [Entry] = []
    private(set) var wifiBatches = 0
    private(set) var wifiBytes = 0
    private(set) var relayBatches = 0

    init(entries: [Entry] = []) {
        for entry in entries.sorted(by: { $0.date < $1.date }) { add(entry) }
    }

    func received(_ batches: Int = 1, bytes: Int?, via route: Route, at date: Date = .now) {
        add(Entry(date: date, route: route, batches: batches, bytes: bytes))
    }

    /// Marks what arrived before an inbox pass started as applied. Ones that arrived during the pass may not have
    /// been in it, so they wait for the next.
    func applied(receivedBefore date: Date) {
        for index in entries.indices where entries[index].date < date {
            entries[index].applied = true
        }
    }

    private func add(_ entry: Entry) {
        switch entry.route {
        case .wifi:
            wifiBatches += entry.batches
            wifiBytes += entry.bytes ?? 0
        case .relay:
            relayBatches += entry.batches
        }
        entries.insert(entry, at: 0)
        if entries.count > Self.limit { entries.removeLast() }
    }
}
