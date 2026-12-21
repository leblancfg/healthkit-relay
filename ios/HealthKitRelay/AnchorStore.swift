import CryptoKit
import Foundation
import HealthKit
import Security

/// Persists one HKQueryAnchor per data type (and other small sync positions), so each sync
/// only fetches what changed.
///
/// Since build 16 the app's positions live in the Keychain group it shares with the widget
/// extension (PositionKeychain), so the widget can sync a little while it is on screen
/// (WidgetSync). Both processes move a position only by compare-and-set (`apply`): from the
/// position its upload started at, to the one the server confirmed. Readable after the first
/// unlock (background syncs read them while the iPhone is locked), this device only (never in
/// a backup, like the files before). Positions are opaque HealthKit anchors and dates, no
/// Health data. Builds 15 and earlier kept them as files in Application Support; the app
/// moves those into the Keychain once (migrateLegacyFiles). Tests and a build without the
/// shared group keep files (PositionFiles).
struct AnchorStore: Sendable {
    /// Where the files are (or were, before the move to the Keychain).
    let directory: URL
    let backend: PositionBackend
    /// The legacy files still to move into `backend` (nil: nothing to move).
    private let legacy: PositionFiles?

    static let defaultName = "anchors-v2"

    /// Wire format v2 starts from scratch: every type, including those app 0.1 already sent,
    /// is uploaded again with full detail. The server keeps both copies apart.
    init(name: String = AnchorStore.defaultName) {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        directory = base.appendingPathComponent(name, isDirectory: true)
        let files = PositionFiles(directory: directory)
        if name == Self.defaultName, let shared = PositionKeychain.app {
            backend = shared
            legacy = files
            Self.migrateLegacyFiles(files, into: shared)
        } else {
            files.create()
            backend = files
            legacy = nil
        }
        // v1 positions are obsolete.
        try? FileManager.default.removeItem(at: base.appendingPathComponent("anchors", isDirectory: true))
    }

    /// A store on `backend` alone: the widget extension (the shared group), tests (memory).
    init(backend: PositionBackend) {
        directory = FileManager.default.temporaryDirectory.appendingPathComponent("unused-anchors", isDirectory: true)
        self.backend = backend
        legacy = nil
    }

    /// The widget extension's view of the app's positions; nil without the shared group.
    static var shared: AnchorStore? { PositionKeychain.app.map { AnchorStore(backend: $0) } }

    private func migrated() {
        if let legacy { Self.migrateLegacyFiles(legacy, into: backend) }
    }

    private static func name(_ key: String, _ ext: String) -> String { key + "." + ext }

    func anchor(for key: String) -> HKQueryAnchor? {
        raw(key, "anchor").flatMap(Self.unarchive)
    }

    static func unarchive(_ data: Data) -> HKQueryAnchor? {
        try? NSKeyedUnarchiver.unarchivedObject(ofClass: HKQueryAnchor.self, from: data)
    }

    static func archive(_ anchor: HKQueryAnchor) throws -> Data {
        try NSKeyedArchiver.archivedData(withRootObject: anchor, requiringSecureCoding: true)
    }

    func save(_ anchor: HKQueryAnchor, for key: String) throws {
        migrated()
        try backend.write(Self.name(key, "anchor"), Self.archive(anchor))
    }

    /// A position as stored, nil when there is none.
    func raw(_ key: String, _ ext: String) -> Data? {
        migrated()
        return backend.read(Self.name(key, ext))
    }

    /// Moving `key` from the anchor it had when the page was read (`previous`, as stored) to
    /// `anchor`, once the server confirmed the page.
    func commit(_ anchor: HKQueryAnchor, for key: String, from previous: Data?) throws -> UploadCommit {
        UploadCommit(key: key, ext: "anchor", from: previous, to: try Self.archive(anchor))
    }

    /// Moving the position `key` (a value, see setValue) from what it is now to `value`.
    func commit(value: String, for key: String) -> UploadCommit {
        UploadCommit(key: key, ext: "txt", from: raw(key, "txt"), to: Data(value.utf8))
    }

    /// Applies `commit` if the position is still the one it started from, in one step
    /// (compare-and-set); returns whether it did. Every position stored was reached by an
    /// upload the server confirmed from a position stored before it, so whichever process
    /// wins, a position never moves past data the server did not confirm. A loser leaves the
    /// winner's position: at worst a page goes again, and the server keeps one copy (it
    /// de-duplicates by sample UUID). The app's syncs, uploads that finish after their sync
    /// (BackgroundUploads) and the widget (WidgetSync) all move positions this way only.
    @discardableResult
    func apply(_ commit: UploadCommit) throws -> Bool {
        migrated()
        return try backend.swap(Self.name(commit.key, commit.ext), from: commit.from, to: commit.to)
    }

    func hasAnchor(for key: String) -> Bool { raw(key, "anchor") != nil }

    /// The keys that have an anchor: the types synced at least once.
    func anchoredKeys() -> [String] {
        migrated()
        return backend.names().compactMap { $0.hasSuffix(".anchor") ? String($0.dropLast(".anchor".count)) : nil }
    }

    func value(for key: String) -> String? {
        raw(key, "txt").map { String(decoding: $0, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines) }
    }

    func setValue(_ value: String, for key: String) throws {
        migrated()
        try backend.write(Self.name(key, "txt"), Data(value.utf8))
    }

    func removeValue(for key: String) {
        migrated()
        backend.remove(Self.name(key, "txt"))
    }

    /// Names this set of positions; a reset starts a new one. Made here when missing: only the
    /// app calls this (the widget uses existingEpoch).
    var epoch: String {
        migrated()
        if let id = existingEpoch { return id }
        let id = UUID().uuidString
        // Added only if still missing: a concurrent maker wins, and both read its epoch.
        _ = try? backend.swap(PositionNames.epoch, from: nil, to: Data(id.utf8))
        return existingEpoch ?? id
    }

    /// The epoch, without making one: nil before the app's first sync or after a reset.
    var existingEpoch: String? {
        backend.read(PositionNames.epoch).map { String(decoding: $0, as: UTF8.self) }.flatMap { $0.isEmpty ? nil : $0 }
    }

    /// No position saved yet.
    var isEmpty: Bool {
        migrated()
        return backend.names().isEmpty && (legacy?.names().isEmpty ?? true)
    }

    /// Forget everything: the next sync re-uploads all history (the server de-duplicates).
    /// The epoch goes too, so uploads and widget syncs still under way move nothing.
    func reset() {
        legacy?.removeAll()
        backend.removeAll()
        if let files = backend as? PositionFiles { files.create() }
    }

    // MARK: Move from files (builds up to 15)

    private static let migration = NSLock()

    /// Moves positions kept as files into the Keychain, each unless the Keychain already has
    /// one, then deletes the files. Before the first unlock after a restart neither can be
    /// read: the files stay, and the next call tries again. Positions move as they are, epoch
    /// included, so uploads under way when the app was updated still apply.
    static func migrateLegacyFiles(_ files: PositionFiles, into backend: PositionBackend) {
        guard files.exists else { return }
        migration.lock()
        defer { migration.unlock() }
        guard files.exists else { return }
        var moved = 0
        // The epoch last: until it is there, the widget does not sync (WidgetSync.notReady).
        let names = files.names() + [PositionNames.epoch]
        for name in names {
            guard let data = files.read(name) else {
                if name == PositionNames.epoch { continue }
                return
            }
            do {
                if try backend.swap(name, from: nil, to: data) { moved += 1 }
            } catch {
                Log.info("sync: positions not moved to the Keychain yet (\((error as NSError).code)); trying again later")
                return
            }
        }
        files.removeAll()
        Log.info("sync: moved \(moved) sync positions to the Keychain group shared with the widget")
    }
}

/// A sync position to move once an upload is confirmed: `key`'s file goes from `from` (nil:
/// none yet) to `to`. Saved with an upload that may finish in a later process.
struct UploadCommit: Codable, Equatable, Sendable {
    var key: String
    /// "anchor" (an HKQueryAnchor) or "txt" (a value).
    var ext: String
    var from: Data?
    var to: Data
    /// The connection and set of positions it belongs to (SyncEngine.owner): it moves a
    /// position only while both are still current. Nil (app 0.7): moves nothing; the page is
    /// sent again and the server keeps one copy.
    var connection: String?
}

enum PositionNames {
    /// The name of the set of positions (AnchorStore.epoch). Not a position: isEmpty and
    /// names() leave it out.
    static let epoch = "_epoch"
}

/// Where positions are kept, by name ("<type>.anchor", "<key>.txt", "_epoch").
protocol PositionBackend: Sendable {
    func read(_ name: String) -> Data?
    /// Sets the value whatever it was.
    func write(_ name: String, _ data: Data) throws
    /// Sets `to` only if the stored value is `from` (nil: nothing stored), in one step;
    /// returns whether it did.
    func swap(_ name: String, from: Data?, to: Data) throws -> Bool
    func remove(_ name: String)
    /// Everything, epoch included.
    func removeAll()
    /// The positions stored, without the epoch.
    func names() -> [String]
}

/// Files in Application Support (builds up to 15; tests). One process only: the compare and
/// the write are two steps, which the app's sync serializes.
struct PositionFiles: PositionBackend {
    let directory: URL

    var epochFile: URL { directory.appendingPathExtension("epoch") }
    var exists: Bool {
        FileManager.default.fileExists(atPath: directory.path) || FileManager.default.fileExists(atPath: epochFile.path)
    }

    /// The directory, readable after the first unlock and out of backups (as AppDirectory).
    func create() {
        try? FileManager.default.createDirectory(
            at: directory, withIntermediateDirectories: true,
            attributes: [.protectionKey: FileProtectionType.completeUntilFirstUserAuthentication])
        var url = directory
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        try? url.setResourceValues(values)
    }

    private func url(_ name: String) -> URL {
        name == PositionNames.epoch ? epochFile : directory.appendingPathComponent(name.replacingOccurrences(of: "/", with: "_"))
    }

    func read(_ name: String) -> Data? { try? Data(contentsOf: url(name)) }

    func write(_ name: String, _ data: Data) throws {
        try data.write(to: url(name), options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
    }

    func swap(_ name: String, from: Data?, to: Data) throws -> Bool {
        guard read(name) == from else { return false }
        try write(name, to)
        return true
    }

    func remove(_ name: String) { try? FileManager.default.removeItem(at: url(name)) }

    func removeAll() {
        try? FileManager.default.removeItem(at: directory)
        try? FileManager.default.removeItem(at: epochFile)
    }

    func names() -> [String] {
        ((try? FileManager.default.contentsOfDirectory(atPath: directory.path)) ?? []).filter { !$0.hasPrefix(".") }
    }
}

/// Generic password items in the Keychain group the app shares with the widget, one per
/// position. The compare-and-set is one Keychain call: the item's label holds a digest of its
/// value, and an update matching the digest of `from` changes nothing if another process
/// moved the position meanwhile (or adds nothing if one was added).
struct PositionKeychain: PositionBackend {
    let group: String
    var service = "health-relay-positions"

    /// The app's group (Info.plist HKRKeychainGroup), if this build is entitled to it. A test
    /// host signed without it (missing entitlement) keeps files instead.
    static let app: PositionKeychain? = {
        guard let group = WidgetStore.group else { return nil }
        let kc = PositionKeychain(group: group)
        let status = kc.status(PositionNames.epoch)
        return status == errSecMissingEntitlement || status == errSecNoSuchKeychain ? nil : kc
    }()

    static func digest(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    private func query(_ name: String? = nil) -> [String: Any] {
        var q: [String: Any] = [kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: service,
                                kSecAttrAccessGroup as String: group]
        if let name { q[kSecAttrAccount as String] = name }
        return q
    }

    private func attributes(_ data: Data) -> [String: Any] {
        [kSecValueData as String: data, kSecAttrLabel as String: Self.digest(data),
         // Background syncs run while the iPhone is locked; never in a backup or on another device.
         kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly]
    }

    func status(_ name: String) -> OSStatus {
        var q = query(name)
        q[kSecMatchLimit as String] = kSecMatchLimitOne
        return SecItemCopyMatching(q as CFDictionary, nil)
    }

    func read(_ name: String) -> Data? {
        var q = query(name)
        q[kSecReturnData as String] = true
        q[kSecMatchLimit as String] = kSecMatchLimitOne
        var item: CFTypeRef?
        guard SecItemCopyMatching(q as CFDictionary, &item) == errSecSuccess else { return nil }
        return item as? Data
    }

    private static func check(_ status: OSStatus) throws {
        guard status == errSecSuccess else { throw NSError(domain: NSOSStatusErrorDomain, code: Int(status)) }
    }

    func write(_ name: String, _ data: Data) throws {
        var status = SecItemUpdate(query(name) as CFDictionary, attributes(data) as CFDictionary)
        if status == errSecItemNotFound {
            status = SecItemAdd(query(name).merging(attributes(data)) { $1 } as CFDictionary, nil)
        }
        try Self.check(status)
    }

    func swap(_ name: String, from: Data?, to: Data) throws -> Bool {
        guard let from else {
            let status = SecItemAdd(query(name).merging(attributes(to)) { $1 } as CFDictionary, nil)
            if status == errSecDuplicateItem { return false }
            try Self.check(status)
            return true
        }
        var q = query(name)
        q[kSecAttrLabel as String] = Self.digest(from)
        let status = SecItemUpdate(q as CFDictionary, attributes(to) as CFDictionary)
        if status == errSecItemNotFound { return false }
        try Self.check(status)
        return true
    }

    func remove(_ name: String) { SecItemDelete(query(name) as CFDictionary) }

    func removeAll() { SecItemDelete(query() as CFDictionary) }

    func names() -> [String] {
        var q = query()
        q[kSecReturnAttributes as String] = true
        q[kSecMatchLimit as String] = kSecMatchLimitAll
        var items: CFTypeRef?
        guard SecItemCopyMatching(q as CFDictionary, &items) == errSecSuccess, let list = items as? [[String: Any]] else { return [] }
        return list.compactMap { $0[kSecAttrAccount as String] as? String }.filter { $0 != PositionNames.epoch }
    }
}

/// Tests: positions in memory, with the same compare-and-set.
final class PositionMemory: PositionBackend, @unchecked Sendable {
    private let lock = NSLock()
    private var values: [String: Data] = [:]

    func read(_ name: String) -> Data? { lock.withLock { values[name] } }
    func write(_ name: String, _ data: Data) throws { lock.withLock { values[name] = data } }

    func swap(_ name: String, from: Data?, to: Data) throws -> Bool {
        lock.withLock {
            guard values[name] == from else { return false }
            values[name] = to
            return true
        }
    }

    func remove(_ name: String) { lock.withLock { values[name] = nil } }
    func removeAll() { lock.withLock { values = [:] } }
    func names() -> [String] { lock.withLock { values.keys.filter { $0 != PositionNames.epoch }.sorted() } }
}
