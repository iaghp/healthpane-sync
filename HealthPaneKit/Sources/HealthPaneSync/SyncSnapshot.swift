import Foundation

/// A sync as the iPhone's Live Activity shows it: built from `SyncEngine.Progress`, small, and Codable,
/// because iOS hands it to the widget extension, which has no engine.
/// HealthKit can't count a kind of data's samples without reading them all, so how far a sync has got
/// is told in kinds of data finished, never as a percentage or a time left within one.
public struct SyncSnapshot: Codable, Hashable, Sendable {
    public enum Phase: Codable, Hashable, Sendable {
        case reading(HealthMetric)
        /// Only sending: what earlier syncs left waiting, before reading starts, and the last batches after.
        case sending
        case paused(Pause)
        /// Everything read left the iPhone: to the Mac, or to the relay for the Mac to collect.
        case done(viaRelay: Bool)
        case failed(String)
    }

    /// Why a sync stopped before the end. Each carries on from where it stopped next time.
    public enum Pause: String, Codable, Hashable, Sendable {
        /// iOS doesn't let apps read Health data while the iPhone is locked.
        case locked
        case inBackground
        case macUnreachable
    }

    public var phase: Phase
    public var kindsRead: Int
    public var kindsToRead: Int
    /// Samples read, across every sync since the history last started over, as the app's Sync details counts them.
    /// For a resend, the samples it has read.
    public var samplesRead: Int
    public var waiting: Int

    public init(phase: Phase, kindsRead: Int = 0, kindsToRead: Int = 0, samplesRead: Int = 0, waiting: Int = 0) {
        self.phase = phase
        self.kindsRead = kindsRead
        self.kindsToRead = kindsToRead
        self.samplesRead = samplesRead
        self.waiting = waiting
    }

    public init(_ progress: SyncEngine.Progress?, samplesRead: Int) {
        self.init(phase: progress?.reading.map(Phase.reading) ?? .sending,
                  kindsRead: progress?.finished.count ?? 0,
                  kindsToRead: progress?.metrics.count ?? 0,
                  samplesRead: samplesRead,
                  waiting: progress?.waiting ?? 0)
    }

    public func ending(_ phase: Phase) -> SyncSnapshot {
        var ended = self
        ended.phase = phase
        return ended
    }

    /// How it reads once iOS marks the Live Activity stale: a running sync that stopped updating was
    /// suspended or ended without saying so, and shouldn't go on claiming to read.
    public func seen(isStale: Bool) -> SyncSnapshot {
        isStale && isRunning ? ending(.paused(.inBackground)) : self
    }

    public var isRunning: Bool {
        switch phase {
        case .reading, .sending: true
        case .paused, .done, .failed: false
        }
    }

    public var fraction: Double {
        kindsToRead > 0 ? min(Double(kindsRead) / Double(kindsToRead), 1) : 0
    }

    public var kindsLine: String? {
        kindsToRead > 0 ? "\(kindsRead) of \(kindsToRead) kinds read" : nil
    }

    public var title: String {
        switch phase {
        case .reading(let metric): "Reading \(metric.title)"
        case .sending: "Sending to your Mac"
        case .paused(.locked): "Paused while iPhone is locked"
        case .paused(.inBackground): "Paused"
        case .paused(.macUnreachable): "Waiting for your Mac"
        case .done(viaRelay: false): "Synced"
        case .done(viaRelay: true): "Sent to your relay"
        case .failed: "Sync stopped"
        }
    }

    public var explanation: String? {
        switch phase {
        case .reading, .sending, .done(viaRelay: false): nil
        case .paused(.locked): "Health can't be read while your iPhone is locked. Open HealthPane to carry on."
        case .paused(.inBackground): "HealthPane stopped in the background. Open it to carry on from here."
        case .paused(.macUnreachable): "Your Mac is out of reach. What's read is saved and sends next time."
        case .done(viaRelay: true): "Your Mac was out of reach. It collects the rest from your relay."
        case .failed(let reason): reason
        }
    }

    /// Whether to display HealthPane's Live Activity for a user-initiated sync. Disabled while iOS 26
    /// runs a continued background task (which shows its own system progress card) to avoid duplicate cards.
    public static func showsLiveActivity(continuesInBackground: Bool) -> Bool {
        !continuesInBackground
    }

    /// UI progress update interval for an active sync. Throttled to 1 second for user-initiated syncs
    /// running in the background (matching Live Activity limits); keeps 200 ms otherwise so background
    /// wakes finish promptly.
    public static func progressInterval(isLive: Bool, appActive: Bool) -> Duration {
        isLive && !appActive ? .seconds(1) : .milliseconds(200)
    }
}

/// The iPhone only learns where its batches are when it sends, so this tells the last send, never a live link.
public struct MacReach: Equatable, Sendable {
    public var lastSync: Date?
    public var waiting: Int
    public var leftOnRelay: Bool
    /// What to call the device: "your Mac" with one, its name with several.
    public var name: String
    public var copying: Copying?

    public struct Copying: Equatable, Sendable {
        public var from: String?
        public var share: Double?

        public init(from: String? = nil, share: Double? = nil) {
            self.from = from
            self.share = share
        }
    }

    public init(lastSync: Date?, waiting: Int, leftOnRelay: Bool, name: String = "your Mac", copying: Copying? = nil) {
        self.lastSync = lastSync
        self.waiting = waiting
        self.leftOnRelay = leftOnRelay
        self.name = name
        self.copying = copying
    }

    /// Everything sent has reached the Mac, not just the relay, and it has the history from before it was paired.
    public var hasEverything: Bool { lastSync != nil && waiting == 0 && !leftOnRelay && copying == nil }

    public var text: String {
        if let copying {
            guard let from = copying.from else { return "Waiting to copy your history from your other devices" }
            let share = copying.share.map { " · \($0.formatted(.percent.precision(.fractionLength(0))))" } ?? ""
            return "Copying your history from \(from)\(share)"
        }
        if lastSync == nil { return "Nothing sent yet" }
        if leftOnRelay { return "On your relay until \(name) collects it" }
        if waiting > 0 { return waiting == 1 ? "1 batch waiting for \(name)" : "\(waiting.formatted()) batches waiting for \(name)" }
        return "\(name.prefix(1).uppercased() + name.dropFirst()) has everything sent"
    }
}

/// Where the sync stands across every paired device (docs/devices.md). "Synced" only when every device has everything.
public struct DevicesReach: Equatable, Sendable {
    public var devices: [MacReach]

    public init(_ devices: [MacReach]) {
        self.devices = devices
    }

    public var hasEverything: Bool { !devices.isEmpty && devices.allSatisfy(\.hasEverything) }
    public var leftOnRelay: Bool { devices.contains(where: \.leftOnRelay) }

    public var headline: String {
        if devices.count > 1, !hasEverything {
            return "Synced to \(devices.filter(\.hasEverything).count) of \(devices.count) devices"
        }
        return leftOnRelay ? "Sent to your relay" : "Synced"
    }

    public var text: String {
        guard devices.count > 1 else { return devices.first?.text ?? "No device paired" }
        if hasEverything { return "Every device has everything sent" }
        return devices.filter { !$0.hasEverything }.map(\.text).joined(separator: " · ")
    }
}
