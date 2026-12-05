import Foundation
import HealthPaneSecurity

/// The devices an iPhone sends its dataset to, kept in `devices.json`. See docs/devices.md.
public struct PairedDevices: Codable, Sendable, Equatable {
    public struct Device: Codable, Sendable, Equatable, Identifiable {
        public var invitation: PairingInvitation
        public var added: Date
        /// Paired beside other devices: it copies the history from them (docs/devices.md, seeding).
        public var copiesHistory = false
        /// Its report said it has copied the history, so it counts as Synced once it has the rest.
        public var copiedHistory = false
        /// Paired again with another relay, or none, and what the earlier relay took for it hasn't been dealt with
        /// yet: it may never have collected it, and nothing on the new relay would say so. Kept here, on disk, until
        /// those batches are queued for it again or it vouches for them (`settledRelayChange`), so an app stopped
        /// right after pairing still does it at a later sync.
        public var relayChanged = false
        /// The device's ML-KEM public key, when it has one and this iPhone could use it at pairing: every key sent to
        /// the device is sealed with it too (docs/security.md). Public, so it is kept here and not in the Keychain.
        public var kemKey: Data?
        /// The dataset key the device has shown it holds: the one it was given at pairing, then the one its latest
        /// report was sealed with. `nil` for a device paired before this was kept, until its first report.
        public var keyVersion: UInt32?
        /// When `keyVersion` was learnt: the pairing, or the report's time. An earlier report doesn't change it.
        public var keySeen: Date?
        public var id: UUID { invitation.macID }

        /// How the keys this iPhone sends the device are protected on the way, weakest first.
        public enum KeyProtection: Int, Sendable, Comparable {
            /// The device's P-256 agreement key only: a code from before version 3.
            case agreementKey
            /// The P-256 key and the secret from the device's pairing code.
            case pairingSecret
            /// Those two and the device's ML-KEM key.
            case pairingSecretAndKEM

            public static func < (a: Self, b: Self) -> Bool { a.rawValue < b.rawValue }
        }

        public var keyProtection: KeyProtection {
            // With ML-KEM only when the code named the key that is kept: the list of devices is sealed on the same terms.
            invitation.version < 3 ? .agreementKey : kemKey != nil && invitation.kemKeyHash != nil ? .pairingSecretAndKEM : .pairingSecret
        }

        public init(invitation: PairingInvitation, added: Date) {
            self.invitation = invitation
            self.added = added
        }

        private enum CodingKeys: String, CodingKey {
            case invitation, added, copiesHistory, copiedHistory, relayChanged, kemKey, keyVersion, keySeen
        }

        public init(from decoder: any Decoder) throws {
            let container = try decoder.container(keyedBy: CodingKeys.self)
            invitation = try PairingInvitation(encoded: container.decode(Data.self, forKey: .invitation))
            added = try container.decode(Date.self, forKey: .added)
            copiesHistory = try container.decodeIfPresent(Bool.self, forKey: .copiesHistory) ?? false
            copiedHistory = try container.decodeIfPresent(Bool.self, forKey: .copiedHistory) ?? false
            relayChanged = try container.decodeIfPresent(Bool.self, forKey: .relayChanged) ?? false
            kemKey = try container.decodeIfPresent(Data.self, forKey: .kemKey)
            keyVersion = try container.decodeIfPresent(UInt32.self, forKey: .keyVersion)
            keySeen = try container.decodeIfPresent(Date.self, forKey: .keySeen)
        }

        public func encode(to encoder: any Encoder) throws {
            var container = encoder.container(keyedBy: CodingKeys.self)
            // Without the code's secret, which goes on sealing keys to the device: the iPhone keeps what it made from
            // it in the Keychain, never in this file (docs/security.md).
            try container.encode(invitation.withoutSecret.encoded, forKey: .invitation)
            try container.encode(added, forKey: .added)
            if copiesHistory { try container.encode(true, forKey: .copiesHistory) }
            if copiedHistory { try container.encode(true, forKey: .copiedHistory) }
            if relayChanged { try container.encode(true, forKey: .relayChanged) }
            try container.encodeIfPresent(kemKey, forKey: .kemKey)
            try container.encodeIfPresent(keyVersion, forKey: .keyVersion)
            try container.encodeIfPresent(keySeen, forKey: .keySeen)
        }
    }

    /// The format of `devices.json`. A newer one is refused rather than read wrong.
    public static let currentVersion = 1

    public var version = Self.currentVersion
    public var rosterRevision: UInt64 = 0
    public private(set) var devices: [Device] = []
    /// Every device ever forgotten, so the roster can name them.
    public private(set) var removed: [UUID] = []
    /// A device was forgotten, or paired again with stronger protection for its keys, and the dataset key hasn't
    /// changed since. Nothing is sealed until it has: the forgotten device could read it, or it would be sealed with a
    /// key that reached the device the weaker way. Kept here, on disk, so a change that failed or was cut short is made
    /// at the next sync.
    /// Left out of the file when not owed, like `owesRoster`.
    public private(set) var owesNewKey: Bool?
    /// The devices, the key or the stream changed and no roster has been queued since.
    public private(set) var owesRoster: Bool?

    public init() {}

    public enum Problem: Error, Equatable {
        case newerVersion(Int)
        case differentRelay(URL)
    }

    /// The dataset's relay: the one the devices that use a relay name. One per dataset.
    public var relayURL: URL? {
        devices.lazy.compactMap(\.invitation.relayURL).first
    }

    /// Whether `invitation` names a device already listed, but with another signing key. A device keeps its ID and its
    /// keys together, so this is never the device paired earlier: the iPhone doesn't answer such a code. Whatever
    /// carried a link could otherwise put its own keys under a known device's ID and take that device's place.
    public func holdsAnotherKey(for invitation: PairingInvitation) -> Bool {
        devices.first { $0.id == invitation.macID }
            .map { $0.invitation.macSigningKey.rawRepresentation != invitation.macSigningKey.rawRepresentation } ?? false
    }

    /// A device added beside others is flagged to copy the history from them; pairing again keeps its flags, so a new
    /// address doesn't copy it all again. A device paired again without an ML-KEM key loses the earlier one: the
    /// pairing just made is what its keys are sealed for from now on.
    @discardableResult
    public mutating func add(_ invitation: PairingInvitation, kemKey: Data? = nil, keyVersion: UInt32? = nil,
                             at date: Date = Date()) throws(Problem) -> Bool {
        // A device paired again may move the dataset to a new relay only when no other device uses the old one.
        let others = devices.lazy.filter { $0.id != invitation.macID }.compactMap(\.invitation.relayURL)
        if let relay = invitation.relayURL, let current = others.first, relay != current {
            throw .differentRelay(current)
        }
        let besideOthers = devices.contains { $0.id != invitation.macID }
        owesRoster = true
        if let index = devices.firstIndex(where: { $0.id == invitation.macID }) {
            if let earlier = devices[index].invitation.relayURL, earlier != invitation.relayURL { devices[index].relayChanged = true }
            let earlier = devices[index].keyProtection
            devices[index].invitation = invitation
            devices[index].kemKey = kemKey
            if let keyVersion { (devices[index].keyVersion, devices[index].keySeen) = (keyVersion, date) }
            // The key in use reached this device the weaker way, where someone may have recorded it. A new one, sent
            // the stronger way, is what makes pairing again worth it.
            if devices[index].keyProtection > earlier { owesNewKey = true }
            return false
        }
        var device = Device(invitation: invitation, added: date)
        device.kemKey = kemKey
        device.copiesHistory = besideOthers
        if let keyVersion { (device.keyVersion, device.keySeen) = (keyVersion, date) }
        devices.append(device)
        removed.removeAll { $0 == invitation.macID }
        return true
    }

    public mutating func copiedHistory(_ id: UUID) {
        guard let index = devices.firstIndex(where: { $0.id == id }) else { return }
        devices[index].copiedHistory = true
    }

    /// Takes a device's report of copying the history, and returns the progress to show, or `nil` when the report says
    /// nothing about this pairing. Only a report made after the device was added counts: a Mac forgotten and paired
    /// again may still hand out, or have left on the relay, the report of its earlier pairing, which says that copy
    /// finished, before it has copied what it missed while it was away.
    public mutating func noteCopying(_ report: VerifyReport) -> VerifyReport.Seeding? {
        guard let index = devices.firstIndex(where: { $0.id == report.macID }), devices[index].copiesHistory,
              report.createdAt > devices[index].added, let seeding = report.seeding else { return nil }
        if seeding.finished { devices[index].copiedHistory = true }
        return seeding
    }

    /// Notes the key a device's report was sealed with, and returns whether that changed what is kept. Only a report
    /// made after the key was last learnt counts, so an old report sent again changes nothing.
    public mutating func noteKey(_ version: UInt32, heldBy id: UUID, at date: Date) -> Bool {
        guard let index = devices.firstIndex(where: { $0.id == id }), devices[index].keyVersion != version,
              date > devices[index].keySeen ?? .distantPast else { return false }
        (devices[index].keyVersion, devices[index].keySeen) = (version, date)
        return true
    }

    /// The keys a list of devices is sealed with, out of every version in `keys`: from the oldest one a device here
    /// may still be on. A device that missed a key change opens the copy sealed with the key it has; a copy sealed
    /// with a key every device here has moved on from would only be readable by a device that was forgotten.
    public func rosterKeys(of keys: [DatasetKey]) -> [DatasetKey] {
        let oldest = devices.map { $0.keyVersion ?? 0 }.min() ?? 0
        let needed = keys.filter { $0.version >= oldest }
        return needed.isEmpty ? keys : needed
    }

    /// Forgets a device. It joins `removed`, so the next roster tells the others.
    public mutating func remove(_ id: UUID) {
        guard devices.contains(where: { $0.id == id }) else { return }
        devices.removeAll { $0.id == id }
        removed.append(id)
        owesNewKey = true
        owesRoster = true
    }

    /// The dataset key changed after a device was forgotten. The roster that carries the new key is owed.
    public mutating func changedKey() {
        owesNewKey = nil
        owesRoster = true
    }

    /// The sync started over, which emptied the outbox and with it any roster still waiting for a device: without one a
    /// device that hadn't got the latest keys could open nothing sent from now on.
    public mutating func startedOver() {
        owesRoster = true
        // Everything goes to every device again, which covers whatever an earlier relay held for any of them.
        for index in devices.indices { devices[index].relayChanged = false }
    }

    public mutating func settledRelayChange(_ id: UUID) {
        guard let index = devices.firstIndex(where: { $0.id == id }) else { return }
        devices[index].relayChanged = false
    }

    public mutating func queuedRoster() {
        owesRoster = nil
    }

    /// Reads the earlier single-Mac `pairedMac` setting when `file` doesn't exist yet. Write the file before clearing
    /// that setting.
    public static func load(from file: URL, legacyPairedMac: Data?, now: Date = Date()) throws -> PairedDevices {
        if FileManager.default.fileExists(atPath: file.path) {
            let data = try Data(contentsOf: file)
            struct VersionOnly: Decodable { var version: Int }
            let version = try JSONDecoder().decode(VersionOnly.self, from: data).version
            guard version <= currentVersion else { throw Problem.newerVersion(version) }
            return try JSONDecoder().decode(PairedDevices.self, from: data)
        }
        var devices = PairedDevices()
        if let legacyPairedMac, let invitation = try? PairingInvitation(encoded: legacyPairedMac) {
            try devices.add(invitation, at: now)
        }
        return devices
    }

    public func write(to file: URL) throws {
        try JSONEncoder().encode(self).write(to: file, options: .atomic)
    }
}
