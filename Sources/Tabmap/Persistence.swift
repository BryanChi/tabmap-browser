import AppKit
import CryptoKit
import TabMapCore

/// Everything Tabmap keeps on disk lives in the profile's folder, ~/Library/Application Support/Tabmap
/// for the first profile and Tabmap/Profiles/<id> for the others.
///   state.json     the tab map itself
///   snapshots/     one JPEG thumbnail per tab
///   sessions/      one WebKit session blob per tab (back/forward history, scroll position, form state)
///   backups/       rolling copies of state.json (StateBackups)
///   session.json   whether Tabmap is running and when it was last alive (SessionKeeper)
final class Persistence {
    let root: URL
    private let stateURL: URL
    private let snapshotsDir: URL
    private let sessionsDir: URL
    private let backupsDir: URL
    /// A digest of each session blob last written, so unchanged ones are not written again.
    /// (Not `Data.hashValue`, which only looks at the first 80 bytes.)
    private var writtenSessions: [TabID: SHA256.Digest] = [:]
    /// When the newest backup of the map was taken.
    private var lastBackup: Date?
    /// The map file could not be read, and this backup was loaded in its place.
    private(set) var recoveredFromBackup: Date?
    private let imageCache: NSCache<NSString, NSImage> = {
        let cache = NSCache<NSString, NSImage>()
        cache.countLimit = 150
        return cache
    }()

    init() {
        let fm = FileManager.default
        // This profile's folder (the original Tabmap folder for the first profile).
        root = ProfileContext.current.dataDirectory
        stateURL = root.appendingPathComponent("state.json")
        snapshotsDir = root.appendingPathComponent("snapshots", isDirectory: true)
        sessionsDir = root.appendingPathComponent("sessions", isDirectory: true)
        backupsDir = root.appendingPathComponent("backups", isDirectory: true)
        for dir in [root, snapshotsDir, sessionsDir, backupsDir] {
            try? fm.createDirectory(at: dir, withIntermediateDirectories: true)
        }
        lastBackup = backupDates().max()
    }

    // MARK: Map

    func loadMap() -> TabMap {
        // No map file at all is a first launch (or a new profile), not damage.
        guard let data = try? Data(contentsOf: stateURL) else { return TabMap() }
        if !data.isEmpty, let map = try? JSONDecoder().decode(TabMap.self, from: data) { return map }
        // Keep the unreadable file around instead of silently overwriting it.
        let unreadable = root.appendingPathComponent("state-unreadable-\(Int(Date().timeIntervalSince1970)).json")
        try? FileManager.default.moveItem(at: stateURL, to: unreadable)
        // The newest backup that still reads.
        for date in backupDates().sorted(by: >) {
            let url = backupsDir.appendingPathComponent(StateBackups.fileName(for: date))
            if let data = try? Data(contentsOf: url), let map = try? JSONDecoder().decode(TabMap.self, from: data) {
                recoveredFromBackup = date
                return map
            }
        }
        return TabMap()
    }

    func saveMap(_ map: TabMap) {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        guard let data = try? encoder.encode(map) else { return }
        try? data.write(to: stateURL, options: .atomic)
        backUp(data, now: Date())
    }

    // MARK: Backups

    private func backupDates() -> [Date] {
        let names = (try? FileManager.default.contentsOfDirectory(atPath: backupsDir.path)) ?? []
        return names.compactMap(StateBackups.date(fromFileName:))
    }

    /// Copies the map file into backups/ every ten minutes, then prunes old copies.
    private func backUp(_ data: Data, now: Date) {
        guard StateBackups.isDue(last: lastBackup, now: now) else { return }
        let url = backupsDir.appendingPathComponent(StateBackups.fileName(for: now))
        guard (try? data.write(to: url, options: .atomic)) != nil else { return }
        lastBackup = now
        for date in StateBackups.toDelete(backupDates(), now: now) {
            try? FileManager.default.removeItem(at: backupsDir.appendingPathComponent(StateBackups.fileName(for: date)))
        }
    }

    // MARK: Snapshots

    private func snapshotURL(_ id: TabID) -> URL {
        snapshotsDir.appendingPathComponent(id.uuidString + ".jpg")
    }

    func snapshot(for id: TabID) -> NSImage? {
        let key = id.uuidString as NSString
        if let cached = imageCache.object(forKey: key) { return cached }
        guard let image = NSImage(contentsOf: snapshotURL(id)) else { return nil }
        imageCache.setObject(image, forKey: key)
        return image
    }

    func saveSnapshot(_ image: NSImage, for id: TabID) {
        imageCache.setObject(image, forKey: id.uuidString as NSString)
        guard let tiff = image.tiffRepresentation,
              let rep = NSBitmapImageRep(data: tiff),
              let jpeg = rep.representation(using: .jpeg, properties: [.compressionFactor: 0.6])
        else { return }
        try? jpeg.write(to: snapshotURL(id), options: .atomic)
    }

    // MARK: Sessions

    private func sessionURL(_ id: TabID) -> URL {
        sessionsDir.appendingPathComponent(id.uuidString + ".session")
    }

    func session(for id: TabID) -> Data? {
        try? Data(contentsOf: sessionURL(id))
    }

    func saveSession(_ data: Data, for id: TabID) {
        let hash = SHA256.hash(data: data)
        guard writtenSessions[id] != hash else { return }
        guard (try? data.write(to: sessionURL(id), options: .atomic)) != nil else { return }
        writtenSessions[id] = hash
    }

    // MARK: Cleanup

    func forget(_ id: TabID) {
        imageCache.removeObject(forKey: id.uuidString as NSString)
        writtenSessions[id] = nil
        try? FileManager.default.removeItem(at: snapshotURL(id))
        try? FileManager.default.removeItem(at: sessionURL(id))
    }
}
