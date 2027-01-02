//
//  DriveSyncCore.swift
//  ManicEmu
//
//  Manic MP: GameCube memory cards kept in the operator's Google Drive, so a
//  town played on the iPad continues on the iPhone (BP-D21, BP-D22, BP-I45,
//  BP-I46; docs/google-drive-save-sync-scoping-2026-09-28.md).
//
//  This file is the whole protocol and none of the app: a remote behind a
//  small interface (`DriveRemote`), a path-addressed store over it
//  (`DriveSyncStore`) and the three-way reconcile of the GCI folder
//  (`GameCubeCardSync`). Pure Foundation + CryptoKit on purpose, like
//  ACSaveReader: Tests/DriveSyncCore runs it on the Mac against a fake
//  remote.
//
//  Drive layout, all inside the one folder the app creates (the `drive.file`
//  scope shows the app nothing else):
//
//    Manic MP/
//      gc/<region>/Card A/<file>.gci     mirrors dolphin-emu/User/GC/<region>/Card A/
//      history/gc/<region>/Card A/<file>.gci.<stamp>.<device>   last 10 per file
//      devices/<device id>.json          one lease + last-sync record per device
//      shared-town/                      the Animal Crossing shared town (BP-ST-D7,
//                                        BP-ST-I19): see `SharedTownSync` below
//
//  The rule for one file, from three md5s (local L, Drive R, and B = the
//  version this device last had in common with Drive, kept in the ledger):
//
//    L == R                  nothing to do
//    only one side exists    copy it to the other
//    B == L (R moved on)     download; the local copy goes to .history first
//    B == R (L moved on)     upload; the Drive copy goes to history/ first
//    neither                 both sides wrote since they last agreed: ask
//
//  No decision reads a clock. Timestamps are carried for display only.
//
// SPDX-License-Identifier: AGPL-3.0-or-later

import Foundation
import CryptoKit

// MARK: - The remote

/// One file or folder as Drive lists it.
struct DriveEntry: Equatable, Sendable {
    var id: String
    var name: String
    var parentID: String?
    var isFolder: Bool
    var md5: String?
    var modified: Date?
    var created: Date?
    var size: Int64?
    /// Drive's per-app key/value store on a file. The sync writes the device
    /// that uploaded a card here, and the lease on a device record, so one
    /// listing answers "who wrote this" and "who is playing" with no download.
    var properties: [String: String] = [:]
}

/// What the sync needs from Google Drive. `GoogleDriveClient` is the real
/// one; the tests use an in-memory fake.
protocol DriveRemote: Sendable {
    /// Every file and folder the app can see that is not in the trash.
    func listAll() async throws -> [DriveEntry]
    /// `parentID` nil creates the folder at the top of My Drive.
    func createFolder(name: String, parentID: String?) async throws -> DriveEntry
    func createFile(name: String, parentID: String, data: Data, modified: Date?, properties: [String: String]) async throws -> DriveEntry
    func updateFile(id: String, data: Data, modified: Date?, properties: [String: String]) async throws -> DriveEntry
    func download(id: String) async throws -> Data
    /// A server-side copy; nothing travels through the device.
    func copy(id: String, name: String, parentID: String) async throws -> DriveEntry
    func delete(id: String) async throws
}

enum DriveSyncError: Error, LocalizedError, Equatable {
    case notSignedIn
    case notConfigured
    case timedOut
    case http(Int, String)
    case badResponse(String)
    case corruptDownload(String)

    var errorDescription: String? {
        switch self {
        case .notSignedIn: return "Not signed in to Google Drive."
        case .notConfigured: return "No Google client id is set for this build."
        case .timedOut: return "Google Drive did not answer in time."
        case .http(let code, let message): return "Google Drive answered \(code): \(message)"
        case .badResponse(let what): return "Unexpected answer from Google Drive (\(what))."
        case .corruptDownload(let name): return "\(name) arrived damaged from Google Drive; the local copy was kept."
        }
    }
}

// MARK: - Small helpers

enum DriveSyncHash {
    static func md5(_ data: Data) -> String {
        Insecure.MD5.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }
}

enum DriveSyncStamp {
    /// Sortable and legal in a file name on every side: 2026-11-13T19-04-11Z.
    static func fileStamp(_ date: Date) -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(identifier: "UTC")
        formatter.dateFormat = "yyyy-MM-dd'T'HH-mm-ss'Z'"
        return formatter.string(from: date)
    }

    /// A device name reduced to what is safe as a file-name suffix.
    static func tag(_ deviceName: String) -> String {
        let allowed = CharacterSet.alphanumerics
        let scalars = deviceName.unicodeScalars.filter { allowed.contains($0) }
        let tag = String(String.UnicodeScalarView(scalars)).lowercased()
        return tag.isEmpty ? "device" : String(tag.prefix(24))
    }
}

/// A GCI file is a 0x40 directory entry followed by whole 0x2000 blocks.
/// Anything else is a file caught mid-write or damaged in transit, and is
/// never copied over a good one.
enum GCIFile {
    static let headerSize = 0x40
    static let blockSize = 0x2000

    static func looksValid(_ data: Data) -> Bool {
        data.count >= headerSize + blockSize && (data.count - headerSize) % blockSize == 0
    }
}

// MARK: - The store: paths over the remote

/// Path-addressed access to the app's Drive folder. One `listAll` builds the
/// tree; every write keeps it current, so a sync is one listing plus the
/// transfers it actually needs.
actor DriveSyncStore {
    static let rootName = "Manic MP"

    private let remote: DriveRemote
    private var entries: [String: DriveEntry] = [:]
    private var loaded = false
    private var rootID: String?

    init(remote: DriveRemote) {
        self.remote = remote
    }

    /// Re-reads the tree from Drive.
    func refresh() async throws {
        let all = try await remote.listAll()
        entries = Dictionary(all.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        loaded = true
        rootID = pickRoot()
    }

    private func ensureLoaded() async throws {
        if !loaded { try await refresh() }
    }

    /// The app folder: a folder named "Manic MP" whose parent is not one of
    /// the app's own folders. Two devices signing in at the same moment can
    /// each create one; every device then settles on the oldest.
    private func pickRoot() -> String? {
        entries.values
            .filter { $0.isFolder && $0.name == Self.rootName && ($0.parentID.map { entries[$0] == nil } ?? true) }
            .sorted(by: Self.older)
            .first?.id
    }

    private static func older(_ a: DriveEntry, _ b: DriveEntry) -> Bool {
        let left = a.created ?? .distantFuture
        let right = b.created ?? .distantFuture
        return left == right ? a.id < b.id : left < right
    }

    private func children(of parentID: String) -> [DriveEntry] {
        entries.values.filter { $0.parentID == parentID }
    }

    /// Same-name siblings can exist on Drive; the oldest is the one every
    /// device agrees on.
    private func child(named name: String, of parentID: String, folder: Bool) -> DriveEntry? {
        children(of: parentID).filter { $0.name == name && $0.isFolder == folder }.sorted(by: Self.older).first
    }

    private func root(create: Bool) async throws -> String? {
        try await ensureLoaded()
        if let rootID { return rootID }
        guard create else { return nil }
        let folder = try await remote.createFolder(name: Self.rootName, parentID: nil)
        entries[folder.id] = folder
        rootID = folder.id
        return folder.id
    }

    /// The folder at `path` under the app folder; created on the way down
    /// when `create` is set.
    func folderID(_ path: [String], create: Bool) async throws -> String? {
        guard var current = try await root(create: create) else { return nil }
        for name in path {
            if let existing = child(named: name, of: current, folder: true) {
                current = existing.id
            } else if create {
                let folder = try await remote.createFolder(name: name, parentID: current)
                entries[folder.id] = folder
                current = folder.id
            } else {
                return nil
            }
        }
        return current
    }

    /// Makes sure the app folder exists (the sign-in check: it shows up in
    /// the operator's Drive straight away).
    func ensureRoot() async throws {
        _ = try await root(create: true)
    }

    func folders(in path: [String]) async throws -> [DriveEntry] {
        guard let id = try await folderID(path, create: false) else { return [] }
        return children(of: id).filter { $0.isFolder }
    }

    func files(in path: [String]) async throws -> [DriveEntry] {
        guard let id = try await folderID(path, create: false) else { return [] }
        var seen = Set<String>()
        // Oldest first, so a duplicated name resolves the same way everywhere.
        return children(of: id).filter { !$0.isFolder }.sorted(by: Self.older).filter { seen.insert($0.name).inserted }
    }

    func file(_ path: [String]) async throws -> DriveEntry? {
        guard let name = path.last else { return nil }
        guard let id = try await folderID(Array(path.dropLast()), create: false) else { return nil }
        return child(named: name, of: id, folder: false)
    }

    /// Creates the file or replaces its content in place (same Drive id, so
    /// Drive's own version history keeps working too).
    @discardableResult
    func put(_ data: Data, at path: [String], modified: Date?, properties: [String: String] = [:]) async throws -> DriveEntry {
        guard let name = path.last, let parent = try await folderID(Array(path.dropLast()), create: true) else {
            throw DriveSyncError.badResponse("empty path")
        }
        let written: DriveEntry
        if let existing = child(named: name, of: parent, folder: false) {
            var updated = try await remote.updateFile(id: existing.id, data: data, modified: modified, properties: properties)
            if updated.parentID == nil { updated.parentID = parent }
            written = updated
        } else {
            var created = try await remote.createFile(name: name, parentID: parent, data: data, modified: modified, properties: properties)
            if created.parentID == nil { created.parentID = parent }
            written = created
        }
        entries[written.id] = written
        return written
    }

    func get(_ entry: DriveEntry) async throws -> Data {
        try await remote.download(id: entry.id)
    }

    /// Copies `entry` into `folder` under `name` unless that name is already
    /// there, then trims the files starting with `prefix` to the newest
    /// `keep` (names end in a sortable stamp).
    func archive(_ entry: DriveEntry, into folder: [String], as name: String, prefix: String, keep: Int) async throws {
        guard let parent = try await folderID(folder, create: true) else { return }
        if child(named: name, of: parent, folder: false) == nil {
            var copy = try await remote.copy(id: entry.id, name: name, parentID: parent)
            if copy.parentID == nil { copy.parentID = parent }
            entries[copy.id] = copy
        }
        let versions = children(of: parent).filter { !$0.isFolder && $0.name.hasPrefix(prefix) }.sorted { $0.name > $1.name }
        for stale in versions.dropFirst(keep) {
            try? await remote.delete(id: stale.id)
            entries[stale.id] = nil
        }
    }
}

// MARK: - The ledger: what this device last had in common with Drive

/// md5 per card file (relative path) as of the last time this device and
/// Drive held the same bytes. Lives outside Documents so it is never synced
/// or shown in Files; losing it only turns the next difference into a
/// question instead of a silent copy.
struct DriveSyncLedger: Codable, Equatable {
    var base: [String: String] = [:]
    var lastSync: Date?
    /// Set while this device holds the play lease, so a crash mid-play is
    /// noticed at the next launch.
    var leaseHeld: Bool = false

    static func load(from url: URL) -> DriveSyncLedger {
        guard let data = try? Data(contentsOf: url),
              let ledger = try? JSONDecoder.driveSync.decode(DriveSyncLedger.self, from: data) else {
            return DriveSyncLedger()
        }
        return ledger
    }

    func save(to url: URL) {
        try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        if let data = try? JSONEncoder.driveSync.encode(self) {
            try? data.write(to: url, options: .atomic)
        }
    }
}

extension JSONEncoder {
    static var driveSync: JSONEncoder {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        return encoder
    }
}

extension JSONDecoder {
    static var driveSync: JSONDecoder {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return decoder
    }
}

// MARK: - Leases

/// `devices/<id>.json`. The same fields ride on the file's Drive properties,
/// which is what other devices read.
struct DriveSyncDeviceRecord: Codable, Equatable, Sendable {
    var deviceID: String
    var deviceName: String
    var playing: Bool
    var since: Date?
    var game: String?
    var lastSync: Date?

    var properties: [String: String] {
        var values = ["deviceName": String(deviceName.prefix(60)), "playing": playing ? "1" : "0"]
        if let since { values["since"] = ISO8601DateFormatter().string(from: since) }
        if let game { values["game"] = String(game.prefix(60)) }
        return values
    }

    init(deviceID: String, deviceName: String, playing: Bool, since: Date?, game: String?, lastSync: Date?) {
        self.deviceID = deviceID
        self.deviceName = deviceName
        self.playing = playing
        self.since = since
        self.game = game
        self.lastSync = lastSync
    }

    init?(entry: DriveEntry) {
        guard entry.name.hasSuffix(".json") else { return nil }
        deviceID = String(entry.name.dropLast(5))
        deviceName = entry.properties["deviceName"] ?? "another device"
        playing = entry.properties["playing"] == "1"
        since = entry.properties["since"].flatMap { ISO8601DateFormatter().date(from: $0) }
        game = entry.properties["game"]
        lastSync = entry.modified
    }
}

// MARK: - The memory-card sync

struct DriveSyncConflict: Sendable {
    /// `USA/Card A/01-GAFE-DobutsunomoriP_MURA.gci`
    var path: String
    var localModified: Date?
    var remoteModified: Date?
    /// The device that uploaded the Drive version, when it said so.
    var remoteDevice: String?
}

enum DriveSyncResolution: Sendable {
    case keepLocal
    case keepRemote
    /// Leave both as they are; the question comes back at the next sync.
    case later
}

struct DriveSyncReport: Sendable, Equatable {
    var uploaded: [String] = []
    var downloaded: [String] = []
    /// Both sides changed and nobody was asked (or the answer was "later").
    var unresolved: [String] = []
    /// Files left alone because they did not look like a whole GCI.
    var skipped: [String] = []
    var unchanged = 0
    var bytesUp = 0
    var bytesDown = 0
    var seconds: Double = 0

    var changedSomething: Bool { !uploaded.isEmpty || !downloaded.isEmpty }

    /// One line for the session log.
    var logLine: String {
        var parts = ["up \(uploaded.count) (\(bytesUp) B)", "down \(downloaded.count) (\(bytesDown) B)", "same \(unchanged)"]
        if !unresolved.isEmpty { parts.append("conflict \(unresolved.joined(separator: ", "))") }
        if !skipped.isEmpty { parts.append("skipped \(skipped.joined(separator: ", "))") }
        parts.append(String(format: "%.1f s", seconds))
        return parts.joined(separator: ", ")
    }
}

actor GameCubeCardSync {
    /// Dolphin's GCI folder holds one of these per region; only Card A is
    /// used (BP-D21).
    static let slot = "Card A"
    static let historyKeep = 10
    /// A lease older than this is a device that crashed or went offline
    /// mid-play, not one that is still playing.
    static let leaseLifetime: TimeInterval = 12 * 60 * 60

    private let store: DriveSyncStore
    /// `Documents/dolphin-emu/User/GC`
    private let gcUser: URL
    private let ledgerURL: URL
    private let deviceID: String
    private let deviceName: String
    private let fileManager = FileManager.default

    init(store: DriveSyncStore, gcUser: URL, ledgerURL: URL, deviceID: String, deviceName: String) {
        self.store = store
        self.gcUser = gcUser
        self.ledgerURL = ledgerURL
        self.deviceID = deviceID
        self.deviceName = deviceName
    }

    var ledger: DriveSyncLedger { DriveSyncLedger.load(from: ledgerURL) }

    // MARK: Local files

    private var localHistory: URL { gcUser.appendingPathComponent(".history") }

    private func localURL(_ path: String) -> URL { gcUser.appendingPathComponent(path) }

    /// `<region>/Card A/<name>.gci` for every card file on this device.
    private func localCardPaths() -> [String] {
        guard let regions = try? fileManager.contentsOfDirectory(atPath: gcUser.path) else { return [] }
        var paths: [String] = []
        for region in regions where !region.hasPrefix(".") {
            let folder = gcUser.appendingPathComponent(region).appendingPathComponent(Self.slot)
            guard let names = try? fileManager.contentsOfDirectory(atPath: folder.path) else { continue }
            for name in names where name.lowercased().hasSuffix(".gci") {
                let path = "\(region)/\(Self.slot)/\(name)"
                if !isSharedTownFile(path) { paths.append(path) }
            }
        }
        return paths
    }

    /// While the shared town's card is in the game's slot, its files belong
    /// to `SharedTownSync` and its Drive folder. This sync then neither sends
    /// them to `gc/` (that is "My town") nor loads My town over them.
    private func isSharedTownFile(_ path: String) -> Bool {
        let parts = path.split(separator: "/").map(String.init)
        guard parts.count == 3, parts[0] == TownCardShelf.region, TownCardFiles.belongs(parts[2]) else { return false }
        return TownCardShelf(gcUser: gcUser).inSlot == .shared
    }

    private func modificationDate(_ url: URL) -> Date? {
        (try? fileManager.attributesOfItem(atPath: url.path))?[.modificationDate] as? Date
    }

    /// True when a card file on this device differs from what was last in
    /// common with Drive. No network: this is the cheap check before a push.
    func hasLocalChanges() -> Bool {
        let base = ledger.base
        for path in localCardPaths() {
            guard let data = try? Data(contentsOf: localURL(path)) else { continue }
            if base[path] != DriveSyncHash.md5(data) { return true }
        }
        return false
    }

    // MARK: Remote files

    private func remotePath(_ path: String) -> [String] { ["gc"] + path.split(separator: "/").map(String.init) }

    private func remoteCards() async throws -> [String: DriveEntry] {
        var cards: [String: DriveEntry] = [:]
        for region in try await store.folders(in: ["gc"]) {
            for file in try await store.files(in: ["gc", region.name, Self.slot]) where file.name.lowercased().hasSuffix(".gci") {
                let path = "\(region.name)/\(Self.slot)/\(file.name)"
                if !isSharedTownFile(path) { cards[path] = file }
            }
        }
        return cards
    }

    // MARK: Reconcile

    /// Brings this device and Drive to the same memory cards. `resolve` is
    /// asked only when both sides changed since they last agreed; pass nil
    /// where nobody can be asked (in the background) and the file is left
    /// for the next sync.
    func reconcile(resolve: (@Sendable (DriveSyncConflict) async -> DriveSyncResolution)?) async throws -> DriveSyncReport {
        let started = Date()
        try await store.refresh()
        var ledger = self.ledger
        var report = DriveSyncReport()
        let remote = try await remoteCards()
        let paths = Set(localCardPaths()).union(remote.keys).sorted()

        for path in paths {
            let url = localURL(path)
            let localData = try? Data(contentsOf: url)
            let localMD5 = localData.map(DriveSyncHash.md5)
            let entry = remote[path]
            let remoteMD5 = entry?.md5
            let base = ledger.base[path]

            switch (localData, entry) {
            case (nil, nil):
                continue
            case (let data?, nil):
                if try await upload(data, path: path, replacing: nil, report: &report) {
                    ledger.base[path] = localMD5
                }
            case (nil, let entry?):
                if try await download(entry, path: path, replacing: nil, report: &report) {
                    ledger.base[path] = remoteMD5
                }
            case (let data?, let entry?):
                if localMD5 == remoteMD5 {
                    ledger.base[path] = localMD5
                    report.unchanged += 1
                } else if base == localMD5 {
                    if try await download(entry, path: path, replacing: url, report: &report) {
                        ledger.base[path] = remoteMD5
                    }
                } else if base == remoteMD5 {
                    if try await upload(data, path: path, replacing: entry, report: &report) {
                        ledger.base[path] = localMD5
                    }
                } else {
                    let conflict = DriveSyncConflict(path: path,
                                                     localModified: modificationDate(url),
                                                     remoteModified: entry.modified,
                                                     remoteDevice: entry.properties["device"])
                    switch await resolve?(conflict) ?? .later {
                    case .keepLocal:
                        if try await upload(data, path: path, replacing: entry, report: &report) {
                            ledger.base[path] = localMD5
                        }
                    case .keepRemote:
                        if try await download(entry, path: path, replacing: url, report: &report) {
                            ledger.base[path] = remoteMD5
                        }
                    case .later:
                        report.unresolved.append(path)
                    }
                }
            }
            // Saved per file: a sync cut short keeps what it finished.
            ledger.save(to: ledgerURL)
        }

        ledger.lastSync = Date()
        ledger.save(to: ledgerURL)
        report.seconds = Date().timeIntervalSince(started)
        return report
    }

    private func upload(_ data: Data, path: String, replacing entry: DriveEntry?, report: inout DriveSyncReport) async throws -> Bool {
        guard GCIFile.looksValid(data) else {
            report.skipped.append(path)
            return false
        }
        if let entry {
            // The version about to be replaced stays reachable in history/.
            let name = (path as NSString).lastPathComponent
            let stamp = DriveSyncStamp.fileStamp(entry.modified ?? Date())
            let writer = DriveSyncStamp.tag(entry.properties["device"] ?? "unknown")
            let folder = ["history"] + remotePath(path).dropLast()
            try await store.archive(entry, into: Array(folder), as: "\(name).\(stamp).\(writer)", prefix: "\(name).", keep: Self.historyKeep)
        }
        try await store.put(data, at: remotePath(path), modified: modificationDate(localURL(path)), properties: ["device": String(deviceName.prefix(60))])
        report.uploaded.append(path)
        report.bytesUp += data.count
        return true
    }

    private func download(_ entry: DriveEntry, path: String, replacing existing: URL?, report: inout DriveSyncReport) async throws -> Bool {
        let data = try await store.get(entry)
        guard GCIFile.looksValid(data), entry.md5 == nil || entry.md5 == DriveSyncHash.md5(data) else {
            throw DriveSyncError.corruptDownload((path as NSString).lastPathComponent)
        }
        let url = localURL(path)
        if let existing {
            keepLocalHistory(of: existing, path: path)
        }
        try fileManager.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try data.write(to: url, options: .atomic)
        if let modified = entry.modified {
            // The file reads as old as the save it holds, not as the moment
            // it was downloaded.
            try? fileManager.setAttributes([.modificationDate: modified], ofItemAtPath: url.path)
        }
        report.downloaded.append(path)
        report.bytesDown += data.count
        return true
    }

    /// `.history/<region>/Card A/<name>.gci.<stamp>`, newest ten per file.
    private func keepLocalHistory(of url: URL, path: String) {
        let folder = localHistory.appendingPathComponent((path as NSString).deletingLastPathComponent)
        let name = url.lastPathComponent
        let stamp = DriveSyncStamp.fileStamp(modificationDate(url) ?? Date())
        try? fileManager.createDirectory(at: folder, withIntermediateDirectories: true)
        let copy = folder.appendingPathComponent("\(name).\(stamp)")
        if !fileManager.fileExists(atPath: copy.path) {
            try? fileManager.copyItem(at: url, to: copy)
        }
        let versions = ((try? fileManager.contentsOfDirectory(atPath: folder.path)) ?? [])
            .filter { $0.hasPrefix("\(name).") }
            .sorted(by: >)
        for stale in versions.dropFirst(Self.historyKeep) {
            try? fileManager.removeItem(at: folder.appendingPathComponent(stale))
        }
    }

    // MARK: Leases

    /// Other devices that say they are playing right now. Reads the tree as
    /// of the last `reconcile`.
    func otherDevicesPlaying(now: Date = Date()) async throws -> [DriveSyncDeviceRecord] {
        try await store.files(in: ["devices"])
            .compactMap(DriveSyncDeviceRecord.init(entry:))
            .filter { $0.deviceID != deviceID && $0.playing }
            .filter { record in
                guard let since = record.since else { return false }
                return now.timeIntervalSince(since) < Self.leaseLifetime
            }
    }

    /// Writes this device's record: `playing` with the game while a session
    /// runs, cleared after the push that follows it.
    func writeLease(playing: Bool, game: String?, now: Date = Date()) async throws {
        var ledger = self.ledger
        let record = DriveSyncDeviceRecord(deviceID: deviceID,
                                           deviceName: deviceName,
                                           playing: playing,
                                           since: playing ? now : nil,
                                           game: playing ? game : nil,
                                           lastSync: ledger.lastSync)
        let data = try JSONEncoder.driveSync.encode(record)
        try await store.put(data, at: ["devices", "\(deviceID).json"], modified: now, properties: record.properties)
        ledger.leaseHeld = playing
        ledger.save(to: ledgerURL)
    }

    /// Creates the app folder if this is the first device to sign in.
    func ensureRemoteFolder() async throws {
        try await store.refresh()
        try await store.ensureRoot()
    }
}

// MARK: - The shared town (BP-ST-D7, BP-ST-I19)
//
//  The Animal Crossing town two devices live in has a Drive folder of its own,
//  apart from `gc/` (which stays "My town"):
//
//    shared-town/
//      town.json                   the head: the version every device should hold
//      versions/<version id>.json  one per upload; never deleted
//      files/<md5>.<card file>     the bytes, stored once per content
//      players/<device id>.json    each device's playing record: the lock
//
//  The whole card file set (the town, the NES saves, the travel records) is
//  one version. An upload sends the files Drive does not have yet, then the
//  version, then the head, so a reader never finds half a set and every
//  version stays restorable. The rule is the one above, applied to the set:
//  from this device's files L, the head R and the version B they last had in
//  common, a device uploads only when R is still B, downloads only when L is
//  still B, and otherwise reports a fork with both versions kept.
//
//  The lock is the playing record. It counts for ten minutes after its last
//  heartbeat, which is Drive's own modification time of the record, so two
//  devices do not have to agree on the time. Drive has no strict lock: a
//  device writes its record, waits a few seconds and reads again, and of two
//  devices that both got in the later one gives way.

/// Which files in Dolphin's GCI folder are Animal Crossing's (`GAFE`).
/// Dolphin names a GCI `<maker>-<game>-<file>.gci`.
enum TownCardFiles {
    static let gameCode = "GAFE"

    static func belongs(_ name: String) -> Bool {
        guard name.lowercased().hasSuffix(".gci") else { return false }
        let parts = name.split(separator: "-", maxSplits: 2, omittingEmptySubsequences: false)
        return parts.count == 3 && parts[1] == gameCode
    }
}

enum TownCard: String, Sendable {
    /// The operator's own town, synced through `gc/` like every other card.
    case mine
    case shared
}

/// The two Animal Crossing cards on a device: one is in the game's slot
/// (`USA/Card A`), the other waits beside it in `.towns/<card>/`. A marker
/// file says which is which; without one the slot holds "My town".
struct TownCardShelf {
    static let region = "USA"

    /// `Documents/dolphin-emu/User/GC`
    let gcUser: URL

    private var fileManager: FileManager { FileManager.default }
    var slot: URL { gcUser.appendingPathComponent(Self.region).appendingPathComponent(GameCubeCardSync.slot) }
    private var shelf: URL { gcUser.appendingPathComponent(".towns") }
    private var marker: URL { shelf.appendingPathComponent("in-slot") }

    var inSlot: TownCard {
        guard let text = try? String(contentsOf: marker, encoding: .utf8) else { return .mine }
        return TownCard(rawValue: text.trimmingCharacters(in: .whitespacesAndNewlines)) ?? .mine
    }

    /// Where `card`'s files are right now.
    func folder(of card: TownCard) -> URL {
        card == inSlot ? slot : shelf.appendingPathComponent(card.rawValue)
    }

    func names(in folder: URL) -> [String] {
        ((try? fileManager.contentsOfDirectory(atPath: folder.path)) ?? []).filter(TownCardFiles.belongs).sorted()
    }

    /// Puts `card` in the game's slot and the other one beside it. Only the
    /// Animal Crossing files move. Never call it while the game runs. Calling
    /// it again for the card already in the slot finishes a swap cut short.
    func swap(to card: TownCard) throws {
        let previous = inSlot
        if previous != card {
            try move(from: slot, to: shelf.appendingPathComponent(previous.rawValue))
            try fileManager.createDirectory(at: shelf, withIntermediateDirectories: true)
            try Data(card.rawValue.utf8).write(to: marker, options: .atomic)
        }
        if names(in: slot).isEmpty {
            try move(from: shelf.appendingPathComponent(card.rawValue), to: slot)
        }
    }

    /// Starts the shared town as a copy of "My town" when this device has
    /// no shared town yet. False when it already has one or there is no
    /// town to copy.
    func seedSharedFromMine() throws -> Bool {
        let source = folder(of: .mine)
        let destination = folder(of: .shared)
        let copying = names(in: source)
        guard source != destination, !copying.isEmpty, names(in: destination).isEmpty else { return false }
        try fileManager.createDirectory(at: destination, withIntermediateDirectories: true)
        for name in copying {
            try fileManager.copyItem(at: source.appendingPathComponent(name), to: destination.appendingPathComponent(name))
        }
        return true
    }

    private func move(from source: URL, to destination: URL) throws {
        let moving = names(in: source)
        guard !moving.isEmpty else { return }
        try fileManager.createDirectory(at: destination, withIntermediateDirectories: true)
        for name in moving {
            let target = destination.appendingPathComponent(name)
            if fileManager.fileExists(atPath: target.path) {
                // A leftover of an earlier, interrupted swap: kept, not overwritten.
                let aside = gcUser.appendingPathComponent(".history/towns")
                try fileManager.createDirectory(at: aside, withIntermediateDirectories: true)
                let kept = aside.appendingPathComponent("\(name).\(DriveSyncStamp.fileStamp(Date())).\(UUID().uuidString.prefix(8))")
                try fileManager.moveItem(at: target, to: kept)
            }
            try fileManager.moveItem(at: source.appendingPathComponent(name), to: target)
        }
    }
}

/// One uploaded state of the shared town's card file set.
struct SharedTownVersion: Codable, Equatable, Sendable {
    struct File: Codable, Equatable, Sendable {
        var md5: String
        var size: Int
    }

    /// `<stamp>.<device>.<digest>`, so names sort by time.
    var id: String
    /// The head this version was uploaded over; nil for the first.
    var parent: String?
    var savedAt: Date
    var deviceID: String
    var deviceName: String
    /// `ST_BUILD_STAMP` of the disc build that wrote this save (contract
    /// page, "Handshake and build stamp"); nil when the app did not know it.
    var buildStamp: UInt32?
    var files: [String: File]

    var digests: [String: String] { files.mapValues(\.md5) }

    /// What a listing shows of the head without downloading it.
    var properties: [String: String] {
        ["version": id,
         "device": SharedTownText.clipped(deviceName),
         "stamp": SharedTownText.stamp(buildStamp),
         "savedAt": ISO8601DateFormatter().string(from: savedAt)]
    }
}

/// Drive merges a file's properties on update and keeps a key that is left
/// out, so an absent value is written as "-".
enum SharedTownText {
    static let none = "-"

    static func stamp(_ value: UInt32?) -> String {
        value.map { String(format: "%08X", $0) } ?? none
    }

    static func stamp(_ text: String?) -> UInt32? {
        text.flatMap { UInt32($0, radix: 16) }
    }

    /// Drive allows 124 bytes of UTF-8 for a property's key and value
    /// together; a value is cut to 80 bytes on a character boundary.
    static func clipped(_ text: String, bytes: Int = 80) -> String {
        var result = ""
        var used = 0
        for character in text {
            used += String(character).utf8.count
            if used > bytes { break }
            result.append(character)
        }
        return result
    }

    static func optional(_ text: String?) -> String? {
        guard let text, !text.isEmpty, text != none else { return nil }
        return text
    }
}

/// The head as one listing shows it.
struct SharedTownHead: Equatable, Sendable {
    var version: String
    var deviceName: String?
    var savedAt: Date?
    var buildStamp: UInt32?

    init?(entry: DriveEntry) {
        guard let version = SharedTownText.optional(entry.properties["version"]) else { return nil }
        self.version = version
        deviceName = SharedTownText.optional(entry.properties["device"])
        savedAt = entry.properties["savedAt"].flatMap { ISO8601DateFormatter().date(from: $0) }
        buildStamp = SharedTownText.stamp(entry.properties["stamp"])
    }
}

/// `shared-town/players/<device id>.json`, read from the file's properties.
struct SharedTownPlayer: Equatable, Sendable {
    var deviceID: String
    var deviceName: String
    var playing: Bool
    /// When this device took the lock, by its own clock. Every device reads
    /// the same value, so it orders two claims the same way everywhere.
    var since: Date?
    /// The last heartbeat: Drive's modification time of the record.
    var beat: Date?
    /// `host:port` the keeper listens on, for joining (BP-ST-D10).
    var address: String?
    var buildStamp: UInt32?
    /// The device this one took the lock over from.
    var over: String?

    init?(entry: DriveEntry) {
        guard entry.name.hasSuffix(".json") else { return nil }
        deviceID = String(entry.name.dropLast(5))
        deviceName = entry.properties["deviceName"] ?? "another device"
        playing = entry.properties["playing"] == "1"
        since = entry.properties["since"].flatMap { ISO8601DateFormatter().date(from: $0) }
        beat = entry.modified
        address = SharedTownText.optional(entry.properties["address"])
        buildStamp = SharedTownText.stamp(entry.properties["stamp"])
        over = SharedTownText.optional(entry.properties["over"])
    }

    func isLive(at now: Date) -> Bool {
        guard playing, let beat else { return false }
        return now.timeIntervalSince(beat) < SharedTownSync.lockGrace
    }

    /// True when this claim was made before `other`'s.
    func claimedBefore(_ other: SharedTownPlayer) -> Bool {
        let mine = since ?? .distantFuture
        let theirs = other.since ?? .distantFuture
        return mine == theirs ? deviceID < other.deviceID : mine < theirs
    }
}

/// What this device last had in common with the shared town in Drive.
struct SharedTownLedger: Codable, Equatable {
    /// md5 per card file of the version below.
    var base: [String: String] = [:]
    var baseVersion: String?
    /// md5 of `town.json` when it held that version: an unchanged head is
    /// recognised from the listing, with no download.
    var headMD5: String?
    var lastSync: Date?
    var lockHeld: Bool = false
    var lockSince: Date?
    var lockOver: String?

    static func load(from url: URL) -> SharedTownLedger {
        guard let data = try? Data(contentsOf: url),
              let ledger = try? JSONDecoder.driveSync.decode(SharedTownLedger.self, from: data) else {
            return SharedTownLedger()
        }
        return ledger
    }

    func save(to url: URL) {
        try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        if let data = try? JSONEncoder.driveSync.encode(self) {
            try? data.write(to: url, options: .atomic)
        }
    }
}

/// Both sides moved on since they last agreed. Both are in `versions/`.
struct SharedTownFork: Equatable, Sendable {
    var local: SharedTownVersion
    var remote: SharedTownVersion
}

enum SharedTownSyncResult: Equatable, Sendable {
    /// No shared town on this device or in Drive.
    case empty
    case unchanged
    case uploaded(SharedTownVersion)
    case downloaded(SharedTownVersion)
    /// Drive holds a newer town and downloading was not allowed (mid-play).
    case behind(SharedTownVersion)
    case fork(SharedTownFork)
    /// These card files are mid-write; nothing was sent.
    case notReady([String])
}

enum SharedTownKeep: Sendable {
    case local
    case remote
}

enum SharedTownTake: Equatable, Sendable {
    case taken
    /// Someone is playing: joining them is the only way in.
    case heldBy(SharedTownPlayer)
}

enum SharedTownBeat: Equatable, Sendable {
    case held
    /// A second device got in too and has not given way yet.
    case contested(SharedTownPlayer)
    /// Another device holds the town now; this one must stop uploading.
    case lost(SharedTownPlayer)
    case notHeld
}

struct SharedTownStatus: Equatable, Sendable {
    /// Another device that is playing the town right now.
    var holder: SharedTownPlayer?
    var holdsLock: Bool
    var head: SharedTownHead?
}

actor SharedTownSync {
    static let folder = ["shared-town"]
    static let headPath = folder + ["town.json"]
    /// The lock counts this long after its last heartbeat.
    static let lockGrace: TimeInterval = 10 * 60
    static let heartbeatEvery: TimeInterval = 2 * 60
    /// The wait between writing the record and reading the others again.
    static let recheckDelay: TimeInterval = 4
    static let localHistoryKeep = 10

    private let store: DriveSyncStore
    private let shelf: TownCardShelf
    private let ledgerURL: URL
    private let deviceID: String
    private let deviceName: String
    private let pause: @Sendable (TimeInterval) async -> Void
    private let fileManager = FileManager.default
    /// Drive's clock minus this device's, learned from each record written.
    private var clockOffset: TimeInterval = 0
    private var beats = 0

    init(store: DriveSyncStore,
         gcUser: URL,
         ledgerURL: URL,
         deviceID: String,
         deviceName: String,
         pause: @escaping @Sendable (TimeInterval) async -> Void = { try? await Task.sleep(nanoseconds: UInt64($0 * 1_000_000_000)) }) {
        self.store = store
        self.shelf = TownCardShelf(gcUser: gcUser)
        self.ledgerURL = ledgerURL
        self.deviceID = deviceID
        self.deviceName = deviceName
        self.pause = pause
    }

    var ledger: SharedTownLedger { SharedTownLedger.load(from: ledgerURL) }

    // MARK: Local files

    private var localFolder: URL { shelf.folder(of: .shared) }

    private func modificationDate(_ url: URL) -> Date? {
        (try? fileManager.attributesOfItem(atPath: url.path))?[.modificationDate] as? Date
    }

    /// The card files of the shared town on this device, and the names of
    /// those that do not look like a whole GCI right now.
    private func readLocal() -> (files: [String: Data], unready: [String]) {
        var files: [String: Data] = [:]
        var unready: [String] = []
        for name in shelf.names(in: localFolder) {
            guard let data = try? Data(contentsOf: localFolder.appendingPathComponent(name)), GCIFile.looksValid(data) else {
                unready.append(name)
                continue
            }
            files[name] = data
        }
        return (files, unready)
    }

    /// Size and time of every card file: changes when the game writes the
    /// card. No network and no hashing, so it can be asked every few seconds.
    func localSignature() -> String {
        shelf.names(in: localFolder).map { name -> String in
            let attributes = try? fileManager.attributesOfItem(atPath: localFolder.appendingPathComponent(name).path)
            let size = (attributes?[.size] as? NSNumber)?.int64Value ?? -1
            let time = (attributes?[.modificationDate] as? Date)?.timeIntervalSince1970 ?? 0
            return "\(name):\(size):\(time)"
        }.joined(separator: "|")
    }

    /// True when the card differs from the version last in common with Drive.
    func hasLocalChanges() -> Bool {
        let local = readLocal()
        return local.unready.isEmpty && !local.files.isEmpty && local.files.mapValues(DriveSyncHash.md5) != ledger.base
    }

    // MARK: Store

    /// Brings this device and Drive to the same town when only one of them
    /// moved on. `download` false is for play: the card in use is never
    /// replaced under the game.
    func sync(download: Bool, buildStamp: UInt32? = nil, now: Date = Date()) async throws -> SharedTownSyncResult {
        let local = readLocal()
        guard local.unready.isEmpty else { return .notReady(local.unready) }
        try await store.refresh()
        var ledger = self.ledger
        let mine = local.files.mapValues(DriveSyncHash.md5)

        guard let headEntry = try await store.file(Self.headPath) else {
            if mine.isEmpty { return .empty }
            return .uploaded(try await upload(local.files, parent: nil, asHead: true, over: nil, buildStamp: buildStamp, now: now))
        }
        // The head this device last agreed with needs no download to compare.
        let unmoved = headEntry.md5 != nil && headEntry.md5 == ledger.headMD5
        var head: SharedTownVersion?
        if !unmoved {
            head = try await version(from: headEntry)
        }
        let theirs = head?.digests ?? ledger.base

        if mine == theirs {
            if let head {
                ledger.base = theirs
                ledger.baseVersion = head.id
                ledger.headMD5 = headEntry.md5
                ledger.lastSync = now
                ledger.save(to: ledgerURL)
            }
            return .unchanged
        }
        if mine.isEmpty || (mine == ledger.base && !unmoved) {
            let version: SharedTownVersion
            if let head {
                version = head
            } else {
                version = try await self.version(from: headEntry)
            }
            guard download else { return .behind(version) }
            try await fetch(version, adoptingHead: headEntry.md5, now: now)
            return .downloaded(version)
        }
        if theirs == ledger.base {
            let parent = head?.id ?? ledger.baseVersion
            return .uploaded(try await upload(local.files, parent: parent, asHead: true, over: headEntry.md5, buildStamp: buildStamp, now: now))
        }
        guard let remote = head else { throw DriveSyncError.badResponse("shared town ledger") }
        let side = try await upload(local.files, parent: ledger.baseVersion, asHead: false, over: nil, buildStamp: buildStamp, now: now)
        return .fork(SharedTownFork(local: side, remote: remote))
    }

    /// The operator's answer to a fork. The side not kept stays in
    /// `versions/` (and a replaced local card in `.history/shared-town`).
    func resolve(keep: SharedTownKeep, buildStamp: UInt32? = nil, now: Date = Date()) async throws -> SharedTownSyncResult {
        let local = readLocal()
        guard local.unready.isEmpty else { return .notReady(local.unready) }
        try await store.refresh()
        guard let headEntry = try await store.file(Self.headPath) else {
            return try await sync(download: false, buildStamp: buildStamp, now: now)
        }
        let remote = try await version(from: headEntry)
        switch keep {
        case .remote:
            try await fetch(remote, adoptingHead: headEntry.md5, now: now)
            return .downloaded(remote)
        case .local:
            guard !local.files.isEmpty else { return .empty }
            return .uploaded(try await upload(local.files, parent: remote.id, asHead: true, over: headEntry.md5, buildStamp: buildStamp, now: now))
        }
    }

    /// Every uploaded version, newest first. Reads the tree as of the last sync.
    func versionIDs() async throws -> [String] {
        try await store.files(in: Self.folder + ["versions"])
            .filter { $0.name.hasSuffix(".json") }
            .map { String($0.name.dropLast(5)) }
            .sorted(by: >)
    }

    /// Puts an older version back on this device. The next `sync` uploads it
    /// as the newest version; what was on the device goes to local history.
    func restore(versionID: String) async throws -> SharedTownVersion {
        try await store.refresh()
        guard let entry = try await store.file(Self.folder + ["versions", "\(versionID).json"]) else {
            throw DriveSyncError.badResponse("no version \(versionID)")
        }
        let version = try await version(from: entry)
        try await fetch(version, adoptingHead: nil, now: Date())
        return version
    }

    private func version(from entry: DriveEntry) async throws -> SharedTownVersion {
        let data = try await store.get(entry)
        guard let version = try? JSONDecoder.driveSync.decode(SharedTownVersion.self, from: data) else {
            throw DriveSyncError.badResponse(entry.name)
        }
        return version
    }

    /// `over` is the md5 of the head this upload replaces (nil: no head
    /// yet). Drive has no conditional write, so the head is read once more
    /// just before it is written; a head that moved meanwhile is left alone
    /// and the next sync reports the fork.
    private func upload(_ files: [String: Data], parent: String?, asHead: Bool, over: String?, buildStamp: UInt32?, now: Date) async throws -> SharedTownVersion {
        var refs: [String: SharedTownVersion.File] = [:]
        for name in files.keys.sorted() {
            guard let data = files[name] else { continue }
            let md5 = DriveSyncHash.md5(data)
            let path = Self.folder + ["files", "\(md5).\(name)"]
            if try await store.file(path) == nil {
                try await store.put(data, at: path, modified: modificationDate(localFolder.appendingPathComponent(name)), properties: ["device": String(deviceName.prefix(60))])
            }
            refs[name] = SharedTownVersion.File(md5: md5, size: data.count)
        }
        let listing = refs.keys.sorted().map { "\($0):\(refs[$0]?.md5 ?? "")" }.joined(separator: "\n")
        let digest = String(DriveSyncHash.md5(Data(listing.utf8)).prefix(8))
        let tag = DriveSyncStamp.tag(deviceName)
        let versions = Self.folder + ["versions"]

        if !asHead {
            // A fork asked about twice is still one side version.
            let suffix = ".\(tag).\(digest).json"
            if let existing = try await store.files(in: versions).first(where: { $0.name.hasSuffix(suffix) }) {
                return try await version(from: existing)
            }
        }
        // A side version was played offline: it is as old as its card, not
        // as the moment the fork was found.
        let written = files.keys.compactMap { modificationDate(localFolder.appendingPathComponent($0)) }.max()
        let saved = asHead ? now : (written ?? now)
        let version = SharedTownVersion(id: "\(DriveSyncStamp.fileStamp(now)).\(tag).\(digest)",
                                        parent: parent,
                                        savedAt: Date(timeIntervalSince1970: saved.timeIntervalSince1970.rounded(.down)),
                                        deviceID: deviceID,
                                        deviceName: deviceName,
                                        buildStamp: buildStamp,
                                        files: refs)
        let bytes = try JSONEncoder.driveSync.encode(version)
        try await store.put(bytes, at: versions + ["\(version.id).json"], modified: nil, properties: version.properties)
        if asHead {
            try await store.refresh()
            guard try await store.file(Self.headPath)?.md5 == over else {
                throw DriveSyncError.badResponse("the shared town changed in Drive during the upload")
            }
            // Last, so the head never names a file that is not in Drive yet.
            let head = try await store.put(bytes, at: Self.headPath, modified: nil, properties: version.properties)
            var ledger = self.ledger
            ledger.base = version.digests
            ledger.baseVersion = version.id
            ledger.headMD5 = head.md5 ?? DriveSyncHash.md5(bytes)
            ledger.lastSync = now
            ledger.save(to: ledgerURL)
        }
        return version
    }

    /// Makes the local card `version`. Everything is downloaded and checked
    /// before the first local file is touched. `adoptingHead` is the md5 of
    /// `town.json` when `version` is the head; nil leaves the ledger alone.
    private func fetch(_ version: SharedTownVersion, adoptingHead headMD5: String?, now: Date) async throws {
        let folder = localFolder
        let present = shelf.names(in: folder)
        var incoming: [String: Data] = [:]
        for name in version.files.keys.sorted() {
            guard let ref = version.files[name] else { continue }
            if let data = try? Data(contentsOf: folder.appendingPathComponent(name)), DriveSyncHash.md5(data) == ref.md5 { continue }
            guard let entry = try await store.file(Self.folder + ["files", "\(ref.md5).\(name)"]) else {
                throw DriveSyncError.badResponse("\(name) of \(version.id) is not in Drive")
            }
            let data = try await store.get(entry)
            guard GCIFile.looksValid(data), DriveSyncHash.md5(data) == ref.md5 else {
                throw DriveSyncError.corruptDownload(name)
            }
            incoming[name] = data
        }
        try fileManager.createDirectory(at: folder, withIntermediateDirectories: true)
        for name in present where incoming[name] != nil || version.files[name] == nil {
            keepLocalHistory(of: folder.appendingPathComponent(name))
            if version.files[name] == nil {
                try fileManager.removeItem(at: folder.appendingPathComponent(name))
            }
        }
        for (name, data) in incoming {
            let url = folder.appendingPathComponent(name)
            try data.write(to: url, options: .atomic)
            try? fileManager.setAttributes([.modificationDate: version.savedAt], ofItemAtPath: url.path)
        }
        guard let headMD5 else { return }
        var ledger = self.ledger
        ledger.base = version.digests
        ledger.baseVersion = version.id
        ledger.headMD5 = headMD5
        ledger.lastSync = now
        ledger.save(to: ledgerURL)
    }

    /// `.history/shared-town/<name>.gci.<stamp>`, newest ten per file.
    private func keepLocalHistory(of url: URL) {
        let folder = shelf.gcUser.appendingPathComponent(".history/shared-town")
        let name = url.lastPathComponent
        try? fileManager.createDirectory(at: folder, withIntermediateDirectories: true)
        let copy = folder.appendingPathComponent("\(name).\(DriveSyncStamp.fileStamp(modificationDate(url) ?? Date()))")
        if !fileManager.fileExists(atPath: copy.path) {
            try? fileManager.copyItem(at: url, to: copy)
        }
        let kept = ((try? fileManager.contentsOfDirectory(atPath: folder.path)) ?? []).filter { $0.hasPrefix("\(name).") }.sorted(by: >)
        for stale in kept.dropFirst(Self.localHistoryKeep) {
            try? fileManager.removeItem(at: folder.appendingPathComponent(stale))
        }
    }

    // MARK: Lock

    private static let players = folder + ["players"]

    /// `now` is passed by tests; the app leaves it nil and gets this
    /// device's clock corrected to Drive's.
    private func clock(_ now: Date?) -> Date {
        now ?? Date().addingTimeInterval(clockOffset)
    }

    /// Other devices whose playing record still counts, earliest claim first.
    private func liveOthers(at now: Date) async throws -> [SharedTownPlayer] {
        try await store.files(in: Self.players)
            .compactMap(SharedTownPlayer.init(entry:))
            .filter { $0.deviceID != deviceID && $0.isLive(at: now) }
            .sorted { $0.claimedBefore($1) }
    }

    private func writeRecord(playing: Bool, since: Date?, over: String?, address: String?, buildStamp: UInt32?, now: Date?) async throws {
        beats += 1
        let properties = ["deviceName": SharedTownText.clipped(deviceName),
                          "playing": playing ? "1" : "0",
                          "since": since.map { ISO8601DateFormatter().string(from: $0) } ?? SharedTownText.none,
                          "address": SharedTownText.clipped(address ?? SharedTownText.none),
                          "stamp": SharedTownText.stamp(buildStamp),
                          "over": over ?? SharedTownText.none]
        // The beat count makes every heartbeat new content, so Drive moves
        // the modification time even when nothing else changed.
        var content = properties
        content["beat"] = "\(beats) \(UUID().uuidString)"
        let data = try JSONEncoder.driveSync.encode(content)
        let before = Date()
        let entry = try await store.put(data, at: Self.players + ["\(deviceID).json"], modified: now, properties: properties)
        if now == nil, let stamped = entry.modified {
            clockOffset = stamped.timeIntervalSince(before)
        }
    }

    /// Who is playing and what Drive holds. One listing, no download.
    func status(now: Date? = nil) async throws -> SharedTownStatus {
        try await store.refresh()
        let head = try await store.file(Self.headPath).flatMap(SharedTownHead.init(entry:))
        return SharedTownStatus(holder: try await liveOthers(at: clock(now)).first, holdsLock: ledger.lockHeld, head: head)
    }

    /// Takes the lock when nobody is playing, or over whoever is when
    /// `takeOver` is set (the operator was warned). Returns after the
    /// re-check, a few seconds later.
    func take(address: String?, buildStamp: UInt32? = nil, takeOver: Bool = false, now: Date? = nil) async throws -> SharedTownTake {
        try await store.refresh()
        let holder = try await liveOthers(at: clock(now)).first
        if let holder, !takeOver { return .heldBy(holder) }
        try await claim(over: holder?.deviceID, address: address, buildStamp: buildStamp, now: now)
        await pause(Self.recheckDelay)
        return try await recheck(now: now?.addingTimeInterval(Self.recheckDelay))
    }

    /// The write half of `take`.
    func claim(over: String?, address: String?, buildStamp: UInt32?, now: Date?) async throws {
        let since = clock(now)
        try await writeRecord(playing: true, since: since, over: over, address: address, buildStamp: buildStamp, now: now)
        var ledger = self.ledger
        ledger.lockHeld = true
        ledger.lockSince = since
        ledger.lockOver = over
        ledger.save(to: ledgerURL)
    }

    /// The read half of `take`: gives way to a device that claimed first.
    func recheck(now: Date?) async throws -> SharedTownTake {
        try await store.refresh()
        if let winner = try await rival(at: clock(now)).winner {
            // The answer stands even when the record could not be cleared:
            // it runs out by itself.
            try? await release(now: now)
            return .heldBy(winner)
        }
        return .taken
    }

    /// Of the other live records: the one this device must give way to, or
    /// failing that one that should give way to this device.
    private func rival(at now: Date) async throws -> (winner: SharedTownPlayer?, loser: SharedTownPlayer?) {
        let ledger = self.ledger
        var loser: SharedTownPlayer?
        for other in try await liveOthers(at: now) {
            let mine = ledger.lockSince ?? .distantFuture
            let theirs = other.since ?? .distantFuture
            let otherFirst = theirs == mine ? other.deviceID < deviceID : theirs < mine
            if other.over == deviceID && !otherFirst { return (other, nil) }   // took over from this device
            if ledger.lockOver == other.deviceID { continue }                  // this device took over from it
            if otherFirst { return (other, nil) }
            loser = loser ?? other
        }
        return (nil, loser)
    }

    /// Renews the lock. Call every `heartbeatEvery` while playing.
    func heartbeat(address: String?, buildStamp: UInt32? = nil, now: Date? = nil) async throws -> SharedTownBeat {
        guard ledger.lockHeld else { return .notHeld }
        try await store.refresh()
        let time = clock(now)
        // This device went quiet for longer than the grace (suspended, no
        // network) and someone took the town meanwhile, as they may: it is
        // theirs, whoever claimed first.
        let own = try await store.files(in: Self.players).compactMap(SharedTownPlayer.init(entry:)).first { $0.deviceID == deviceID }
        if own?.isLive(at: time) != true, let holder = try await liveOthers(at: time).first {
            try? await release(now: now)
            return .lost(holder)
        }
        let rivals = try await rival(at: time)
        if let winner = rivals.winner {
            try? await release(now: now)
            return .lost(winner)
        }
        let ledger = self.ledger
        try await writeRecord(playing: true, since: ledger.lockSince, over: ledger.lockOver, address: address, buildStamp: buildStamp, now: now)
        return rivals.loser.map(SharedTownBeat.contested) ?? .held
    }

    /// Gives the lock back (the session ended, or another device has it).
    func release(now: Date? = nil) async throws {
        var ledger = self.ledger
        ledger.lockHeld = false
        ledger.lockSince = nil
        ledger.lockOver = nil
        ledger.save(to: ledgerURL)
        try await writeRecord(playing: false, since: nil, over: nil, address: nil, buildStamp: nil, now: now)
    }
}
