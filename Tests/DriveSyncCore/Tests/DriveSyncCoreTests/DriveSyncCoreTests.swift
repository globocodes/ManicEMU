//
//  DriveSyncCoreTests.swift
//
//  The memory-card sync against an in-memory Drive: two "devices" (two local
//  folders, two ledgers) sharing one remote.
//
// SPDX-License-Identifier: AGPL-3.0-or-later

import XCTest
@testable import DriveSyncCore

/// Drive in a dictionary. Counts calls so a test can say "nothing was sent".
final class FakeDrive: DriveRemote, @unchecked Sendable {
    private let lock = NSLock()
    private var entries: [String: DriveEntry] = [:]
    private var contents: [String: Data] = [:]
    private var nextID = 1
    private var clock = Date(timeIntervalSince1970: 1_800_000_000)
    private(set) var uploads = 0
    private(set) var downloads = 0
    private(set) var lists = 0
    /// Bytes handed out instead of the real content, to play a damaged download.
    var corruptDownloads = false

    private func locked<T>(_ body: () throws -> T) rethrows -> T {
        lock.lock()
        defer { lock.unlock() }
        return try body()
    }

    private func tick() -> Date {
        clock = clock.addingTimeInterval(1)
        return clock
    }

    private func newID() -> String {
        defer { nextID += 1 }
        return "id\(nextID)"
    }

    private var listingHook: (at: Int, work: @Sendable () async -> Void)?

    /// Runs `work` just before the listing `count` listings from now, to
    /// play another device writing in between.
    func beforeListing(_ count: Int, _ work: @escaping @Sendable () async -> Void) {
        locked { listingHook = (lists + count, work) }
    }

    func listAll() async throws -> [DriveEntry] {
        let due: (@Sendable () async -> Void)? = locked {
            guard let hook = listingHook, lists + 1 == hook.at else { return nil }
            listingHook = nil
            return hook.work
        }
        await due?()
        return locked {
            lists += 1
            return Array(entries.values)
        }
    }

    func createFolder(name: String, parentID: String?) async throws -> DriveEntry {
        locked {
            let now = tick()
            let entry = DriveEntry(id: newID(), name: name, parentID: parentID ?? "my-drive", isFolder: true, md5: nil, modified: now, created: now, size: nil)
            entries[entry.id] = entry
            return entry
        }
    }

    func createFile(name: String, parentID: String, data: Data, modified: Date?, properties: [String: String]) async throws -> DriveEntry {
        locked {
            uploads += 1
            let now = tick()
            let entry = DriveEntry(id: newID(), name: name, parentID: parentID, isFolder: false, md5: DriveSyncHash.md5(data), modified: modified ?? now, created: now, size: Int64(data.count), properties: properties)
            entries[entry.id] = entry
            contents[entry.id] = data
            return entry
        }
    }

    func updateFile(id: String, data: Data, modified: Date?, properties: [String: String]) async throws -> DriveEntry {
        try locked {
            guard var entry = entries[id] else { throw DriveSyncError.http(404, "no such file") }
            uploads += 1
            entry.md5 = DriveSyncHash.md5(data)
            entry.modified = modified ?? tick()
            entry.size = Int64(data.count)
            entry.properties.merge(properties) { _, new in new }
            entries[id] = entry
            contents[id] = data
            return entry
        }
    }

    func download(id: String) async throws -> Data {
        try locked {
            guard let data = contents[id] else { throw DriveSyncError.http(404, "no such file") }
            downloads += 1
            return corruptDownloads ? Data(data.dropLast(7)) : data
        }
    }

    func copy(id: String, name: String, parentID: String) async throws -> DriveEntry {
        try locked {
            guard var entry = entries[id], let data = contents[id] else { throw DriveSyncError.http(404, "no such file") }
            entry.id = newID()
            entry.name = name
            entry.parentID = parentID
            entry.created = tick()
            entries[entry.id] = entry
            contents[entry.id] = data
            return entry
        }
    }

    func delete(id: String) async throws {
        locked {
            entries[id] = nil
            contents[id] = nil
        }
    }

    // Inspection

    func path(of entry: DriveEntry) -> String {
        var parts = [entry.name]
        var current = entry.parentID
        while let id = current, let parent = entries[id] {
            parts.insert(parent.name, at: 0)
            current = parent.parentID
        }
        return parts.joined(separator: "/")
    }

    var filePaths: [String] {
        locked { entries.values.filter { !$0.isFolder }.map(path(of:)).sorted() }
    }

    func entry(at path: String) -> DriveEntry? {
        locked { entries.values.first { self.path(of: $0) == path } }
    }

    func content(at path: String) -> Data? {
        locked { entries.values.first { self.path(of: $0) == path }.flatMap { contents[$0.id] } }
    }
}

final class DriveSyncCoreTests: XCTestCase {
    static let town = "USA/Card A/01-GAFE-DobutsunomoriP_MURA.gci"
    static let remoteTown = "Manic MP/gc/USA/Card A/01-GAFE-DobutsunomoriP_MURA.gci"

    var scratch: URL!
    var drive: FakeDrive!

    override func setUp() {
        scratch = FileManager.default.temporaryDirectory.appendingPathComponent("drivesync-\(UUID().uuidString)")
        try? FileManager.default.createDirectory(at: scratch, withIntermediateDirectories: true)
        drive = FakeDrive()
    }

    override func tearDown() {
        try? FileManager.default.removeItem(at: scratch)
    }

    /// A device: its own GCI folder and ledger, on the shared fake Drive.
    struct Device {
        let name: String
        let gcUser: URL
        let ledgerURL: URL
        let sync: GameCubeCardSync

        func write(_ data: Data, _ path: String = DriveSyncCoreTests.town) throws {
            let url = gcUser.appendingPathComponent(path)
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try data.write(to: url)
        }

        func read(_ path: String = DriveSyncCoreTests.town) -> Data? {
            try? Data(contentsOf: gcUser.appendingPathComponent(path))
        }

        var history: [String] {
            let folder = gcUser.appendingPathComponent(".history/USA/Card A")
            return ((try? FileManager.default.contentsOfDirectory(atPath: folder.path)) ?? []).sorted()
        }
    }

    func device(_ name: String) -> Device {
        let home = scratch.appendingPathComponent(name)
        let gcUser = home.appendingPathComponent("dolphin-emu/User/GC")
        let ledgerURL = home.appendingPathComponent("ledger.json")
        try? FileManager.default.createDirectory(at: gcUser, withIntermediateDirectories: true)
        let sync = GameCubeCardSync(store: DriveSyncStore(remote: drive), gcUser: gcUser, ledgerURL: ledgerURL, deviceID: "id-\(name)", deviceName: name)
        return Device(name: name, gcUser: gcUser, ledgerURL: ledgerURL, sync: sync)
    }

    /// A well-formed GCI: the header and `blocks` blocks of one byte value.
    func card(_ fill: UInt8, blocks: Int = 2) -> Data {
        Data(repeating: fill, count: GCIFile.headerSize + blocks * GCIFile.blockSize)
    }

    // MARK: The ordinary round trip

    func testFirstDeviceUploadsAndSecondDownloads() async throws {
        let ipad = device("GloboPad")
        let iphone = device("GloboPhone")
        try ipad.write(card(1))

        let pushed = try await ipad.sync.reconcile(resolve: nil)
        XCTAssertEqual(pushed.uploaded, [Self.town])
        XCTAssertEqual(drive.filePaths, [Self.remoteTown])
        XCTAssertEqual(drive.entry(at: Self.remoteTown)?.properties["device"], "GloboPad")

        let pulled = try await iphone.sync.reconcile(resolve: nil)
        XCTAssertEqual(pulled.downloaded, [Self.town])
        XCTAssertEqual(iphone.read(), card(1))
        XCTAssertTrue(iphone.history.isEmpty, "nothing was replaced, so nothing goes to history")
    }

    func testPlayOnOneDeviceContinuesOnTheOtherAndBack() async throws {
        let ipad = device("GloboPad")
        let iphone = device("GloboPhone")
        try ipad.write(card(1))
        _ = try await ipad.sync.reconcile(resolve: nil)
        _ = try await iphone.sync.reconcile(resolve: nil)

        // Played on the iPhone.
        try iphone.write(card(2))
        let pushed = try await iphone.sync.reconcile(resolve: nil)
        XCTAssertEqual(pushed.uploaded, [Self.town])
        XCTAssertEqual(drive.content(at: Self.remoteTown), card(2))

        // The iPad boots: it gets the iPhone's town and keeps its own old copy.
        let pulled = try await ipad.sync.reconcile(resolve: { _ in
            XCTFail("one side changed: nobody is asked")
            return .later
        })
        XCTAssertEqual(pulled.downloaded, [Self.town])
        XCTAssertEqual(ipad.read(), card(2))
        XCTAssertEqual(ipad.history.count, 1)
        XCTAssertEqual(try Data(contentsOf: ipad.gcUser.appendingPathComponent(".history/USA/Card A/\(ipad.history[0])")), card(1))

        // And back.
        try ipad.write(card(3))
        _ = try await ipad.sync.reconcile(resolve: nil)
        _ = try await iphone.sync.reconcile(resolve: nil)
        XCTAssertEqual(iphone.read(), card(3))
    }

    func testInSyncSendsNothing() async throws {
        let ipad = device("GloboPad")
        try ipad.write(card(1))
        _ = try await ipad.sync.reconcile(resolve: nil)
        let uploads = drive.uploads

        let again = try await ipad.sync.reconcile(resolve: nil)
        XCTAssertEqual(again.unchanged, 1)
        XCTAssertFalse(again.changedSomething)
        XCTAssertEqual(drive.uploads, uploads)
        XCTAssertEqual(drive.downloads, 0)
    }

    func testUploadReplacesInPlaceAndArchivesTheOldVersion() async throws {
        let ipad = device("GloboPad")
        try ipad.write(card(1))
        _ = try await ipad.sync.reconcile(resolve: nil)
        let firstID = drive.entry(at: Self.remoteTown)?.id

        try ipad.write(card(2))
        _ = try await ipad.sync.reconcile(resolve: nil)

        XCTAssertEqual(drive.entry(at: Self.remoteTown)?.id, firstID, "the same Drive file, not a second one with the same name")
        let history = drive.filePaths.filter { $0.hasPrefix("Manic MP/history/gc/USA/Card A/") }
        XCTAssertEqual(history.count, 1)
        XCTAssertTrue(history[0].hasSuffix(".globopad"), history[0])
        XCTAssertEqual(drive.content(at: history[0]), card(1))
    }

    func testDownloadedFileCarriesTheSaveTime() async throws {
        let ipad = device("GloboPad")
        let iphone = device("GloboPhone")
        try ipad.write(card(1))
        let saved = Date(timeIntervalSince1970: 1_790_000_000)
        try FileManager.default.setAttributes([.modificationDate: saved], ofItemAtPath: ipad.gcUser.appendingPathComponent(Self.town).path)
        _ = try await ipad.sync.reconcile(resolve: nil)
        _ = try await iphone.sync.reconcile(resolve: nil)

        let attributes = try FileManager.default.attributesOfItem(atPath: iphone.gcUser.appendingPathComponent(Self.town).path)
        XCTAssertEqual((attributes[.modificationDate] as? Date)?.timeIntervalSince1970 ?? 0, saved.timeIntervalSince1970, accuracy: 1)
    }

    // MARK: Conflicts

    /// Both devices played offline since they last agreed.
    func bothChanged() async throws -> (Device, Device) {
        let ipad = device("GloboPad")
        let iphone = device("GloboPhone")
        try ipad.write(card(1))
        _ = try await ipad.sync.reconcile(resolve: nil)
        _ = try await iphone.sync.reconcile(resolve: nil)
        try iphone.write(card(2))
        _ = try await iphone.sync.reconcile(resolve: nil)
        try ipad.write(card(3))
        return (ipad, iphone)
    }

    func testBothChangedAsksAndNeverCopiesUnasked() async throws {
        let (ipad, _) = try await bothChanged()

        let background = try await ipad.sync.reconcile(resolve: nil)
        XCTAssertEqual(background.unresolved, [Self.town])
        XCTAssertEqual(ipad.read(), card(3))
        XCTAssertEqual(drive.content(at: Self.remoteTown), card(2))

        let later = try await ipad.sync.reconcile(resolve: { _ in .later })
        XCTAssertEqual(later.unresolved, [Self.town], "the question comes back until it is answered")
    }

    func testConflictNamesTheOtherDevice() async throws {
        let (ipad, _) = try await bothChanged()
        let seen = Box<DriveSyncConflict?>(nil)
        _ = try await ipad.sync.reconcile(resolve: { conflict in
            seen.value = conflict
            return .later
        })
        XCTAssertEqual(seen.value?.path, Self.town)
        XCTAssertEqual(seen.value?.remoteDevice, "GloboPhone")
        XCTAssertNotNil(seen.value?.localModified)
    }

    func testKeepThisDeviceUploadsAndKeepsTheOtherInHistory() async throws {
        let (ipad, iphone) = try await bothChanged()
        let report = try await ipad.sync.reconcile(resolve: { _ in .keepLocal })
        XCTAssertEqual(report.uploaded, [Self.town])
        XCTAssertEqual(drive.content(at: Self.remoteTown), card(3))
        let history = drive.filePaths.filter { $0.contains("/history/") }
        XCTAssertTrue(history.contains { drive.content(at: $0) == card(2) && $0.hasSuffix(".globophone") }, "\(history)")

        // The other device then follows without a question.
        _ = try await iphone.sync.reconcile(resolve: { _ in
            XCTFail("the iPhone did not change again")
            return .later
        })
        XCTAssertEqual(iphone.read(), card(3))
    }

    func testKeepDriveDownloadsAndKeepsThisDeviceInLocalHistory() async throws {
        let (ipad, _) = try await bothChanged()
        let report = try await ipad.sync.reconcile(resolve: { _ in .keepRemote })
        XCTAssertEqual(report.downloaded, [Self.town])
        XCTAssertEqual(ipad.read(), card(2))
        XCTAssertTrue(ipad.history.contains { (try? Data(contentsOf: ipad.gcUser.appendingPathComponent(".history/USA/Card A/\($0)"))) == card(3) })
    }

    func testTwoTownsThatNeverMetAreAConflictNotACopy() async throws {
        let ipad = device("GloboPad")
        let iphone = device("GloboPhone")
        try ipad.write(card(1))
        _ = try await ipad.sync.reconcile(resolve: nil)
        try iphone.write(card(9))

        let report = try await iphone.sync.reconcile(resolve: nil)
        XCTAssertEqual(report.unresolved, [Self.town])
        XCTAssertEqual(iphone.read(), card(9))
        XCTAssertEqual(drive.content(at: Self.remoteTown), card(1))
    }

    // MARK: Guards

    func testHistoryKeepsTheNewestTen() async throws {
        let ipad = device("GloboPad")
        for version in 1...14 {
            try ipad.write(card(UInt8(version)))
            // Distinct save times, so every archived version has its own name.
            let saved = Date(timeIntervalSince1970: 1_790_000_000 + Double(version) * 60)
            try FileManager.default.setAttributes([.modificationDate: saved], ofItemAtPath: ipad.gcUser.appendingPathComponent(Self.town).path)
            _ = try await ipad.sync.reconcile(resolve: nil)
        }
        let history = drive.filePaths.filter { $0.contains("/history/") }
        XCTAssertEqual(history.count, GameCubeCardSync.historyKeep)
        XCTAssertFalse(history.contains { drive.content(at: $0) == card(1) }, "the oldest versions are the ones trimmed")
        XCTAssertTrue(history.contains { drive.content(at: $0) == card(13) })
    }

    func testHalfWrittenLocalCardIsNotUploaded() async throws {
        let ipad = device("GloboPad")
        try ipad.write(Data(repeating: 1, count: 1000))
        let report = try await ipad.sync.reconcile(resolve: nil)
        XCTAssertEqual(report.skipped, [Self.town])
        XCTAssertTrue(drive.filePaths.isEmpty)
    }

    func testDamagedDownloadKeepsTheLocalCard() async throws {
        let ipad = device("GloboPad")
        let iphone = device("GloboPhone")
        try ipad.write(card(1))
        _ = try await ipad.sync.reconcile(resolve: nil)
        _ = try await iphone.sync.reconcile(resolve: nil)
        try ipad.write(card(2))
        _ = try await ipad.sync.reconcile(resolve: nil)

        drive.corruptDownloads = true
        do {
            _ = try await iphone.sync.reconcile(resolve: nil)
            XCTFail("a damaged download is an error")
        } catch let error as DriveSyncError {
            guard case .corruptDownload = error else { return XCTFail("\(error)") }
        }
        XCTAssertEqual(iphone.read(), card(1))

        // Nothing was recorded as synced, so the next good pull still happens.
        drive.corruptDownloads = false
        _ = try await iphone.sync.reconcile(resolve: nil)
        XCTAssertEqual(iphone.read(), card(2))
    }

    func testHasLocalChangesIsTheOfflineCheck() async throws {
        let ipad = device("GloboPad")
        try ipad.write(card(1))
        let before = await ipad.sync.hasLocalChanges()
        XCTAssertTrue(before)
        _ = try await ipad.sync.reconcile(resolve: nil)
        let lists = drive.lists
        let after = await ipad.sync.hasLocalChanges()
        XCTAssertFalse(after)
        XCTAssertEqual(drive.lists, lists, "no request is made to answer it")
        try ipad.write(card(2))
        let changed = await ipad.sync.hasLocalChanges()
        XCTAssertTrue(changed)
    }

    func testEveryRegionAndOnlyCardA() async throws {
        let ipad = device("GloboPad")
        try ipad.write(card(1), "USA/Card A/a.gci")
        try ipad.write(card(2), "EUR/Card A/b.gci")
        try ipad.write(card(3), "USA/Card B/c.gci")
        try ipad.write(card(4), "USA/Card A/notes.txt")
        _ = try await ipad.sync.reconcile(resolve: nil)
        XCTAssertEqual(drive.filePaths, ["Manic MP/gc/EUR/Card A/b.gci", "Manic MP/gc/USA/Card A/a.gci"])
    }

    func testTwoAppFoldersSettleOnTheOldest() async throws {
        let first = try await drive.createFolder(name: "Manic MP", parentID: nil)
        _ = try await drive.createFolder(name: "Manic MP", parentID: nil)
        let ipad = device("GloboPad")
        try ipad.write(card(1))
        _ = try await ipad.sync.reconcile(resolve: nil)
        var parent = drive.entry(at: Self.remoteTown)?.parentID
        var top: String?
        while let id = parent {
            top = id
            parent = (try await drive.listAll()).first { $0.id == id }?.parentID
            if parent == "my-drive" { break }
        }
        XCTAssertEqual(top, first.id)
    }

    // MARK: Leases

    func testLeaseIsSeenByTheOtherDeviceOnly() async throws {
        let ipad = device("GloboPad")
        let iphone = device("GloboPhone")
        try ipad.write(card(1))
        _ = try await ipad.sync.reconcile(resolve: nil)
        try await ipad.sync.writeLease(playing: true, game: "Animal Crossing")
        let held = await ipad.sync.ledger.leaseHeld
        XCTAssertTrue(held)

        _ = try await ipad.sync.reconcile(resolve: nil)
        let own = try await ipad.sync.otherDevicesPlaying()
        XCTAssertTrue(own.isEmpty, "a device does not warn about itself")

        _ = try await iphone.sync.reconcile(resolve: nil)
        let seen = try await iphone.sync.otherDevicesPlaying()
        XCTAssertEqual(seen.map(\.deviceName), ["GloboPad"])
        XCTAssertEqual(seen.first?.game, "Animal Crossing")

        try await ipad.sync.writeLease(playing: false, game: nil)
        _ = try await iphone.sync.reconcile(resolve: nil)
        let cleared = try await iphone.sync.otherDevicesPlaying()
        XCTAssertTrue(cleared.isEmpty)
    }

    func testAStaleLeaseDoesNotWarnForever() async throws {
        let ipad = device("GloboPad")
        let iphone = device("GloboPhone")
        let longAgo = Date().addingTimeInterval(-13 * 60 * 60)
        try await ipad.sync.ensureRemoteFolder()
        try await ipad.sync.writeLease(playing: true, game: "Animal Crossing", now: longAgo)
        _ = try await iphone.sync.reconcile(resolve: nil)
        let seen = try await iphone.sync.otherDevicesPlaying()
        XCTAssertTrue(seen.isEmpty)
    }

    // MARK: The Google side

    func testClientIDAcceptsEitherForm() {
        let full = GoogleClientID("123456789-abcdef0123.apps.googleusercontent.com")
        let short = GoogleClientID("  123456789-abcdef0123\n")
        XCTAssertEqual(full, short)
        XCTAssertEqual(full?.clientID, "123456789-abcdef0123.apps.googleusercontent.com")
        XCTAssertEqual(full?.redirectURI, "com.googleusercontent.apps.123456789-abcdef0123:/oauth2redirect")
        XCTAssertNil(GoogleClientID(""))
        XCTAssertNil(GoogleClientID(nil))
        XCTAssertNil(GoogleClientID("$(MANIC_GOOGLE_CLIENT_ID)"))
        XCTAssertNil(GoogleClientID("not a client id"))
    }

    func testAuthorizationURLAndCallback() throws {
        let client = try XCTUnwrap(GoogleClientID("123456789-abcdef0123"))
        let pkce = GoogleOAuth.PKCE()
        let url = GoogleOAuth.authorizationURL(client: client, pkce: pkce, state: "s1")
        let items = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems ?? []
        XCTAssertEqual(items.first { $0.name == "client_id" }?.value, client.clientID)
        XCTAssertEqual(items.first { $0.name == "code_challenge_method" }?.value, "S256")
        XCTAssertTrue(items.first { $0.name == "scope" }?.value?.contains("drive.file") ?? false)
        XCTAssertFalse(items.first { $0.name == "scope" }?.value?.contains("drive.readonly") ?? true)
        XCTAssertFalse(pkce.challenge.contains("="))

        let good = URL(string: "\(client.redirectURI)?state=s1&code=4/abc")!
        XCTAssertEqual(try GoogleOAuth.code(fromCallback: good, state: "s1"), "4/abc")
        XCTAssertThrowsError(try GoogleOAuth.code(fromCallback: good, state: "other"))
        XCTAssertThrowsError(try GoogleOAuth.code(fromCallback: URL(string: "\(client.redirectURI)?error=access_denied")!, state: "s1"))
    }

    func testDriveEntryDecoding() {
        let entry = GoogleDriveClient.entry(from: [
            "id": "f1", "name": "a.gci", "parents": ["p1"], "mimeType": "application/octet-stream",
            "md5Checksum": "abc", "modifiedTime": "2026-11-13T19:04:11.250Z", "createdTime": "2026-11-13T19:04:11Z",
            "size": "16448", "appProperties": ["device": "GloboPad"],
        ])
        XCTAssertEqual(entry?.parentID, "p1")
        XCTAssertEqual(entry?.size, 16448)
        XCTAssertEqual(entry?.isFolder, false)
        XCTAssertEqual(entry?.properties["device"], "GloboPad")
        XCTAssertNotNil(entry?.modified)
        XCTAssertNotNil(entry?.created)
        let folder = GoogleDriveClient.entry(from: ["id": "d1", "name": "gc", "mimeType": GoogleDriveClient.folderMIME])
        XCTAssertEqual(folder?.isFolder, true)
    }

    func testMultipartBodyCarriesMetadataThenBytes() throws {
        var request = URLRequest(url: URL(string: "https://example.invalid")!)
        try GoogleDriveClient.setMultipart(&request, metadata: ["name": "a.gci"], data: Data([0xDE, 0xAD]))
        let body = try XCTUnwrap(request.httpBody)
        let type = try XCTUnwrap(request.value(forHTTPHeaderField: "Content-Type"))
        let boundary = try XCTUnwrap(type.components(separatedBy: "boundary=").last)
        let text = String(decoding: body, as: UTF8.self)
        XCTAssertTrue(text.hasPrefix("--\(boundary)\r\nContent-Type: application/json"))
        XCTAssertTrue(text.contains("{\"name\":\"a.gci\"}"))
        XCTAssertTrue(body.suffix(Data("\r\n--\(boundary)--\r\n".utf8).count + 2).starts(with: [0xDE, 0xAD]))
    }

    func testGCIShape() {
        XCTAssertTrue(GCIFile.looksValid(card(0, blocks: 57)))
        XCTAssertFalse(GCIFile.looksValid(Data(count: GCIFile.headerSize)))
        XCTAssertFalse(GCIFile.looksValid(Data(count: GCIFile.headerSize + GCIFile.blockSize + 1)))
    }
}

/// A mutable value a @Sendable closure may write in a test.
final class Box<T>: @unchecked Sendable {
    var value: T
    init(_ value: T) { self.value = value }
}

// MARK: - The shared town (BP-ST-I19)

/// The shared town's store and lock against the same in-memory Drive: two
/// devices, each with its own GCI folder and ledger.
final class SharedTownTests: XCTestCase {
    static let town = "01-GAFE-DobutsunomoriP_MURA.gci"
    static let nes = "01-GAFE-DobutsunomoriP_F_SAVE.gci"
    static let other = "01-GM4E-MarioKart Double Dash!!.gci"
    static let t0 = Date(timeIntervalSince1970: 1_800_000_000)

    var scratch: URL!
    var drive: FakeDrive!

    override func setUp() {
        scratch = FileManager.default.temporaryDirectory.appendingPathComponent("sharedtown-\(UUID().uuidString)")
        try? FileManager.default.createDirectory(at: scratch, withIntermediateDirectories: true)
        drive = FakeDrive()
    }

    override func tearDown() {
        try? FileManager.default.removeItem(at: scratch)
    }

    struct Device {
        let name: String
        let gcUser: URL
        let shelf: TownCardShelf
        let town: SharedTownSync
        let cards: GameCubeCardSync

        /// Writes a card file of the shared town, wherever that card is now.
        func write(_ data: Data, _ name: String = SharedTownTests.town) throws {
            let folder = shelf.folder(of: .shared)
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            try data.write(to: folder.appendingPathComponent(name))
        }

        func read(_ name: String = SharedTownTests.town) -> Data? {
            try? Data(contentsOf: shelf.folder(of: .shared).appendingPathComponent(name))
        }

        func writeSlot(_ data: Data, _ name: String) throws {
            try FileManager.default.createDirectory(at: shelf.slot, withIntermediateDirectories: true)
            try data.write(to: shelf.slot.appendingPathComponent(name))
        }

        func readSlot(_ name: String) -> Data? {
            try? Data(contentsOf: shelf.slot.appendingPathComponent(name))
        }

        var history: [String] {
            let folder = gcUser.appendingPathComponent(".history/shared-town")
            return ((try? FileManager.default.contentsOfDirectory(atPath: folder.path)) ?? []).sorted()
        }
    }

    func device(_ name: String) -> Device {
        let home = scratch.appendingPathComponent(name)
        let gcUser = home.appendingPathComponent("dolphin-emu/User/GC")
        try? FileManager.default.createDirectory(at: gcUser, withIntermediateDirectories: true)
        let town = SharedTownSync(store: DriveSyncStore(remote: drive),
                                  gcUser: gcUser,
                                  ledgerURL: home.appendingPathComponent("ledger-shared-town.json"),
                                  deviceID: "id-\(name)",
                                  deviceName: name,
                                  pause: { _ in })
        let cards = GameCubeCardSync(store: DriveSyncStore(remote: drive),
                                     gcUser: gcUser,
                                     ledgerURL: home.appendingPathComponent("ledger.json"),
                                     deviceID: "id-\(name)",
                                     deviceName: name)
        return Device(name: name, gcUser: gcUser, shelf: TownCardShelf(gcUser: gcUser), town: town, cards: cards)
    }

    func card(_ fill: UInt8, blocks: Int = 2) -> Data {
        Data(repeating: fill, count: GCIFile.headerSize + blocks * GCIFile.blockSize)
    }

    func uploaded(_ result: SharedTownSyncResult, file: StaticString = #filePath, line: UInt = #line) throws -> SharedTownVersion {
        guard case .uploaded(let version) = result else {
            XCTFail("expected an upload, got \(result)", file: file, line: line)
            throw DriveSyncError.badResponse("test")
        }
        return version
    }

    func head() throws -> SharedTownVersion {
        let data = try XCTUnwrap(drive.content(at: "Manic MP/shared-town/town.json"))
        return try JSONDecoder.driveSync.decode(SharedTownVersion.self, from: data)
    }

    // MARK: Store

    func testWhichFilesAreAnimalCrossings() {
        XCTAssertTrue(TownCardFiles.belongs(Self.town))
        XCTAssertTrue(TownCardFiles.belongs(Self.nes))
        XCTAssertFalse(TownCardFiles.belongs(Self.other))
        XCTAssertFalse(TownCardFiles.belongs("01-GAFE-DobutsunomoriP_MURA.gci.2026-11-13T19-04-11Z"))
        XCTAssertFalse(TownCardFiles.belongs("GAFE.gci"))
    }

    func testTheWholeFileSetGoesToItsOwnFolderAndComesDownOnTheOtherDevice() async throws {
        let ipad = device("GloboPad")
        let iphone = device("GloboPhone")
        try ipad.write(card(1))
        try ipad.write(card(2), Self.nes)

        let version = try uploaded(try await ipad.town.sync(download: true, buildStamp: 0x4B1A8A2D, now: Self.t0))
        XCTAssertEqual(Set(version.files.keys), [Self.town, Self.nes])
        XCTAssertNil(version.parent)
        XCTAssertEqual(try head(), version)
        XCTAssertTrue(drive.filePaths.allSatisfy { $0.hasPrefix("Manic MP/shared-town/") }, "nothing of the shared town lands in gc/")
        XCTAssertNotNil(drive.entry(at: "Manic MP/shared-town/versions/\(version.id).json"))
        XCTAssertEqual(drive.content(at: "Manic MP/shared-town/files/\(DriveSyncHash.md5(card(1))).\(Self.town)"), card(1))

        let down = try await iphone.town.sync(download: true, now: Self.t0)
        XCTAssertEqual(down, .downloaded(version))
        XCTAssertEqual(iphone.read(), card(1))
        XCTAssertEqual(iphone.read(Self.nes), card(2))
        XCTAssertTrue(iphone.history.isEmpty)
    }

    func testACardWriteUploadsOnlyTheFileThatChanged() async throws {
        let ipad = device("GloboPad")
        try ipad.write(card(1))
        try ipad.write(card(2), Self.nes)
        let first = try uploaded(try await ipad.town.sync(download: false, now: Self.t0))

        try ipad.write(card(3))
        let before = drive.uploads
        let second = try uploaded(try await ipad.town.sync(download: false, buildStamp: 7, now: Self.t0.addingTimeInterval(300)))
        XCTAssertEqual(drive.uploads - before, 3, "the town file, the version and the head")
        XCTAssertEqual(second.parent, first.id)
        XCTAssertEqual(second.buildStamp, 7)
        XCTAssertEqual(second.files[Self.nes], first.files[Self.nes])
        XCTAssertGreaterThan(second.id, first.id, "version names sort by time")

        // The first version is still whole in Drive.
        XCTAssertEqual(drive.content(at: "Manic MP/shared-town/files/\(DriveSyncHash.md5(card(1))).\(Self.town)"), card(1))
        let ids = try await ipad.town.versionIDs()
        XCTAssertEqual(ids, [second.id, first.id])
    }

    func testInSyncSendsAndFetchesNothing() async throws {
        let ipad = device("GloboPad")
        try ipad.write(card(1))
        _ = try await ipad.town.sync(download: true, now: Self.t0)
        let uploads = drive.uploads
        let downloads = drive.downloads
        let again = try await ipad.town.sync(download: true, now: Self.t0)
        XCTAssertEqual(again, .unchanged)
        XCTAssertEqual(drive.uploads, uploads)
        XCTAssertEqual(drive.downloads, downloads, "an unchanged head is recognised from the listing")
        let changed = await ipad.town.hasLocalChanges()
        XCTAssertFalse(changed)
    }

    func testNothingAnywhereIsEmpty() async throws {
        let ipad = device("GloboPad")
        let result = try await ipad.town.sync(download: true, now: Self.t0)
        XCTAssertEqual(result, .empty)
        XCTAssertEqual(drive.uploads, 0)
    }

    func testAnOlderTownNeverReplacesANewerOne() async throws {
        let ipad = device("GloboPad")
        let iphone = device("GloboPhone")
        try ipad.write(card(1))
        _ = try await ipad.town.sync(download: true, now: Self.t0)
        _ = try await iphone.town.sync(download: true, now: Self.t0)

        try ipad.write(card(2))
        let newer = try uploaded(try await ipad.town.sync(download: false, now: Self.t0.addingTimeInterval(60)))

        // The iPhone still holds the old town and has not played.
        let uploads = drive.uploads
        let midPlay = try await iphone.town.sync(download: false, now: Self.t0.addingTimeInterval(120))
        XCTAssertEqual(midPlay, .behind(newer))
        XCTAssertEqual(drive.uploads, uploads)
        XCTAssertEqual(iphone.read(), card(1), "the card in use is not replaced under the game")

        let pulled = try await iphone.town.sync(download: true, now: Self.t0.addingTimeInterval(180))
        XCTAssertEqual(pulled, .downloaded(newer))
        XCTAssertEqual(iphone.read(), card(2))
        XCTAssertEqual(iphone.history.count, 1, "the replaced card is kept on the device")
        XCTAssertEqual(try head(), newer)
    }

    func testBothMovedOnIsAForkWithBothVersionsKept() async throws {
        let ipad = device("GloboPad")
        let iphone = device("GloboPhone")
        try ipad.write(card(1))
        let base = try uploaded(try await ipad.town.sync(download: true, now: Self.t0))
        _ = try await iphone.town.sync(download: true, now: Self.t0)

        try ipad.write(card(2))
        let remote = try uploaded(try await ipad.town.sync(download: false, now: Self.t0.addingTimeInterval(60)))
        try iphone.write(card(3))   // played offline meanwhile

        let result = try await iphone.town.sync(download: true, now: Self.t0.addingTimeInterval(120))
        guard case .fork(let fork) = result else { return XCTFail("expected a fork, got \(result)") }
        XCTAssertEqual(fork.remote, remote)
        XCTAssertEqual(fork.local.parent, base.id)
        XCTAssertEqual(fork.local.files[Self.town]?.md5, DriveSyncHash.md5(card(3)))
        XCTAssertEqual(try head(), remote, "the head does not move until someone picks")
        XCTAssertEqual(iphone.read(), card(3))
        XCTAssertNotNil(drive.entry(at: "Manic MP/shared-town/versions/\(fork.local.id).json"), "the other side is in Drive too")

        // Asked again later: the same fork, and not another copy of it.
        let count = drive.filePaths.count
        let again = try await iphone.town.sync(download: true, now: Self.t0.addingTimeInterval(500))
        XCTAssertEqual(again, .fork(fork))
        XCTAssertEqual(drive.filePaths.count, count)
    }

    func testKeepingThisDevicesSideOfAForkMakesItTheHead() async throws {
        let ipad = device("GloboPad")
        let iphone = device("GloboPhone")
        try ipad.write(card(1))
        _ = try await ipad.town.sync(download: true, now: Self.t0)
        _ = try await iphone.town.sync(download: true, now: Self.t0)
        try ipad.write(card(2))
        let remote = try uploaded(try await ipad.town.sync(download: false, now: Self.t0.addingTimeInterval(60)))
        try iphone.write(card(3))
        _ = try await iphone.town.sync(download: true, now: Self.t0.addingTimeInterval(120))

        let kept = try uploaded(try await iphone.town.resolve(keep: .local, now: Self.t0.addingTimeInterval(180)))
        XCTAssertEqual(kept.parent, remote.id)
        XCTAssertEqual(try head(), kept)
        XCTAssertNotNil(drive.entry(at: "Manic MP/shared-town/versions/\(remote.id).json"), "the side not kept stays restorable")

        // The iPad never played on: it simply follows.
        let follows = try await ipad.town.sync(download: true, now: Self.t0.addingTimeInterval(240))
        XCTAssertEqual(follows, .downloaded(kept))
        XCTAssertEqual(ipad.read(), card(3))
    }

    func testKeepingDrivesSideOfAForkKeepsThisDevicesCardInHistory() async throws {
        let ipad = device("GloboPad")
        let iphone = device("GloboPhone")
        try ipad.write(card(1))
        _ = try await ipad.town.sync(download: true, now: Self.t0)
        _ = try await iphone.town.sync(download: true, now: Self.t0)
        try ipad.write(card(2))
        let remote = try uploaded(try await ipad.town.sync(download: false, now: Self.t0.addingTimeInterval(60)))
        try iphone.write(card(3))

        let result = try await iphone.town.resolve(keep: .remote, now: Self.t0.addingTimeInterval(180))
        XCTAssertEqual(result, .downloaded(remote))
        XCTAssertEqual(iphone.read(), card(2))
        XCTAssertEqual(iphone.history.count, 1)
        let settled = try await iphone.town.sync(download: true, now: Self.t0.addingTimeInterval(240))
        XCTAssertEqual(settled, .unchanged)
    }

    func testTwoTownsThatNeverMetAreAFork() async throws {
        let ipad = device("GloboPad")
        let iphone = device("GloboPhone")
        try ipad.write(card(1))
        try iphone.write(card(9))
        _ = try await ipad.town.sync(download: true, now: Self.t0)
        let result = try await iphone.town.sync(download: true, now: Self.t0.addingTimeInterval(60))
        guard case .fork = result else { return XCTFail("expected a fork, got \(result)") }
        XCTAssertEqual(iphone.read(), card(9))
    }

    func testACardCaughtMidWriteIsNotUploaded() async throws {
        let ipad = device("GloboPad")
        try ipad.write(card(1))
        _ = try await ipad.town.sync(download: false, now: Self.t0)
        try ipad.write(Data(card(2).dropLast(100)))
        let uploads = drive.uploads
        let result = try await ipad.town.sync(download: false, now: Self.t0.addingTimeInterval(60))
        XCTAssertEqual(result, .notReady([Self.town]))
        XCTAssertEqual(drive.uploads, uploads)
    }

    func testADamagedDownloadLeavesTheLocalCardAlone() async throws {
        let ipad = device("GloboPad")
        let iphone = device("GloboPhone")
        try ipad.write(card(1))
        try ipad.write(card(2), Self.nes)
        _ = try await ipad.town.sync(download: true, now: Self.t0)
        _ = try await iphone.town.sync(download: true, now: Self.t0)
        try ipad.write(card(3))
        try ipad.write(card(4), Self.nes)
        _ = try await ipad.town.sync(download: false, now: Self.t0.addingTimeInterval(60))

        drive.corruptDownloads = true
        do {
            _ = try await iphone.town.sync(download: true, now: Self.t0.addingTimeInterval(120))
            XCTFail("a damaged download must not pass")
        } catch {}
        XCTAssertEqual(iphone.read(), card(1))
        XCTAssertEqual(iphone.read(Self.nes), card(2), "no file of the set is replaced unless all arrived whole")

        drive.corruptDownloads = false
        _ = try await iphone.town.sync(download: true, now: Self.t0.addingTimeInterval(180))
        XCTAssertEqual(iphone.read(), card(3))
        XCTAssertEqual(iphone.read(Self.nes), card(4))
    }

    func testAnOlderVersionCanBePutBack() async throws {
        let ipad = device("GloboPad")
        try ipad.write(card(1))
        let first = try uploaded(try await ipad.town.sync(download: false, now: Self.t0))
        try ipad.write(card(2))
        let second = try uploaded(try await ipad.town.sync(download: false, now: Self.t0.addingTimeInterval(60)))

        let restored = try await ipad.town.restore(versionID: first.id)
        XCTAssertEqual(restored, first)
        XCTAssertEqual(ipad.read(), card(1))
        let third = try uploaded(try await ipad.town.sync(download: true, now: Self.t0.addingTimeInterval(120)))
        XCTAssertEqual(third.parent, second.id, "a restore is a new version, not a rewind")
        XCTAssertEqual(third.digests, first.digests)
    }

    func testDriveRecordsTheDiscBuildOfTheLastSave() async throws {
        let ipad = device("GloboPad")
        let iphone = device("GloboPhone")
        try ipad.write(card(1))
        _ = try await ipad.town.sync(download: false, buildStamp: 0x4B1A8A2D, now: Self.t0)

        let status = try await iphone.town.status(now: Self.t0)
        XCTAssertEqual(status.head?.buildStamp, 0x4B1A8A2D)
        XCTAssertEqual(status.head?.deviceName, "GloboPad")
        XCTAssertEqual(status.head?.savedAt, Self.t0)
        XCTAssertNil(status.holder)

        try ipad.write(card(2))
        _ = try await ipad.town.sync(download: false, buildStamp: nil, now: Self.t0.addingTimeInterval(60))
        let unknown = try await iphone.town.status(now: Self.t0)
        XCTAssertNotNil(unknown.head)
        XCTAssertNil(unknown.head?.buildStamp, "a save from a build that did not say is not the old stamp")
    }

    // MARK: Lock

    func testWhileOneDevicePlaysTheOtherIsOfferedJoiningOnly() async throws {
        let ipad = device("GloboPad")
        let iphone = device("GloboPhone")
        let taken = try await ipad.town.take(address: "192.168.1.20:47111", buildStamp: 0x4B1A8A2D, now: Self.t0)
        XCTAssertEqual(taken, .taken)
        let held = await ipad.town.ledger.lockHeld
        XCTAssertTrue(held)

        let refused = try await iphone.town.take(address: nil, now: Self.t0.addingTimeInterval(30))
        guard case .heldBy(let keeper) = refused else { return XCTFail("expected the lock to be held, got \(refused)") }
        XCTAssertEqual(keeper.deviceName, "GloboPad")
        XCTAssertEqual(keeper.address, "192.168.1.20:47111")
        XCTAssertEqual(keeper.buildStamp, 0x4B1A8A2D)
        let phoneHolds = await iphone.town.ledger.lockHeld
        XCTAssertFalse(phoneHolds)

        let status = try await iphone.town.status(now: Self.t0.addingTimeInterval(30))
        XCTAssertEqual(status.holder?.deviceID, "id-GloboPad")
        let own = try await ipad.town.status(now: Self.t0.addingTimeInterval(30))
        XCTAssertNil(own.holder, "a device is not locked out by itself")
        XCTAssertTrue(own.holdsLock)
    }

    func testTheLockCountsForTenMinutesAfterTheLastHeartbeat() async throws {
        let ipad = device("GloboPad")
        let iphone = device("GloboPhone")
        _ = try await ipad.town.take(address: nil, now: Self.t0)

        let nine = try await iphone.town.status(now: Self.t0.addingTimeInterval(9 * 60))
        XCTAssertNotNil(nine.holder)

        let beat = try await ipad.town.heartbeat(address: "10.0.0.2:1", now: Self.t0.addingTimeInterval(9 * 60))
        XCTAssertEqual(beat, .held)
        let eighteen = try await iphone.town.status(now: Self.t0.addingTimeInterval(18 * 60))
        XCTAssertEqual(eighteen.holder?.address, "10.0.0.2:1", "the heartbeat renewed it and carries the address")

        // The iPad goes quiet (crash, no network).
        let twenty = try await iphone.town.status(now: Self.t0.addingTimeInterval(20 * 60))
        XCTAssertNil(twenty.holder)
        let taken = try await iphone.town.take(address: nil, now: Self.t0.addingTimeInterval(20 * 60))
        XCTAssertEqual(taken, .taken)
    }

    func testReleasingFreesTheTownAtOnce() async throws {
        let ipad = device("GloboPad")
        let iphone = device("GloboPhone")
        _ = try await ipad.town.take(address: "10.0.0.2:1", now: Self.t0)
        try await ipad.town.release(now: Self.t0.addingTimeInterval(60))
        let held = await ipad.town.ledger.lockHeld
        XCTAssertFalse(held)
        let taken = try await iphone.town.take(address: nil, now: Self.t0.addingTimeInterval(61))
        XCTAssertEqual(taken, .taken)
        let beat = try await ipad.town.heartbeat(address: nil, now: Self.t0.addingTimeInterval(120))
        XCTAssertEqual(beat, .notHeld)
    }

    func testTakeOverClaimsTheLockAndTheOldHolderFindsOut() async throws {
        let ipad = device("GloboPad")
        let iphone = device("GloboPhone")
        _ = try await ipad.town.take(address: nil, now: Self.t0)

        let taken = try await iphone.town.take(address: "10.0.0.3:1", takeOver: true, now: Self.t0.addingTimeInterval(60))
        XCTAssertEqual(taken, .taken, "the re-check does not give way to the device it took over from")

        // The iPad was alive after all: its next heartbeat says so.
        let beat = try await ipad.town.heartbeat(address: nil, now: Self.t0.addingTimeInterval(120))
        guard case .lost(let to) = beat else { return XCTFail("expected the lock to be lost, got \(beat)") }
        XCTAssertEqual(to.deviceName, "GloboPhone")
        let held = await ipad.town.ledger.lockHeld
        XCTAssertFalse(held)

        let after = try await iphone.town.heartbeat(address: "10.0.0.3:1", now: Self.t0.addingTimeInterval(180))
        XCTAssertEqual(after, .held)
        let status = try await ipad.town.status(now: Self.t0.addingTimeInterval(181))
        XCTAssertEqual(status.holder?.deviceID, "id-GloboPhone")
    }

    func testOfTwoDevicesStartingTogetherTheLaterGivesWayAtTheRecheck() async throws {
        let ipad = device("GloboPad")
        let iphone = device("GloboPhone")
        // Both looked before either wrote: each found the town free.
        try await ipad.town.claim(over: nil, address: nil, buildStamp: nil, now: Self.t0)
        try await iphone.town.claim(over: nil, address: nil, buildStamp: nil, now: Self.t0.addingTimeInterval(1))

        let first = try await ipad.town.recheck(now: Self.t0.addingTimeInterval(4))
        XCTAssertEqual(first, .taken)
        let second = try await iphone.town.recheck(now: Self.t0.addingTimeInterval(5))
        guard case .heldBy(let keeper) = second else { return XCTFail("expected the later device to give way, got \(second)") }
        XCTAssertEqual(keeper.deviceID, "id-GloboPad")
        let phoneHolds = await iphone.town.ledger.lockHeld
        XCTAssertFalse(phoneHolds)
        let beat = try await ipad.town.heartbeat(address: nil, now: Self.t0.addingTimeInterval(120))
        XCTAssertEqual(beat, .held)
    }

    func testTwoDevicesThatBothGotInAreToldAtTheHeartbeat() async throws {
        let ipad = device("GloboPad")
        let iphone = device("GloboPhone")
        // Neither saw the other even at the re-check (Drive listed late).
        try await ipad.town.claim(over: nil, address: nil, buildStamp: nil, now: Self.t0)
        try await iphone.town.claim(over: nil, address: nil, buildStamp: nil, now: Self.t0.addingTimeInterval(1))

        let first = try await ipad.town.heartbeat(address: nil, now: Self.t0.addingTimeInterval(120))
        guard case .contested(let other) = first else { return XCTFail("expected a contested lock, got \(first)") }
        XCTAssertEqual(other.deviceID, "id-GloboPhone")
        let second = try await iphone.town.heartbeat(address: nil, now: Self.t0.addingTimeInterval(121))
        guard case .lost = second else { return XCTFail("expected the later device to lose, got \(second)") }
        let settled = try await ipad.town.heartbeat(address: nil, now: Self.t0.addingTimeInterval(240))
        XCTAssertEqual(settled, .held)
    }

    func testADeviceThatWentQuietPastTheGraceGivesWayToWhoeverTookTheTown() async throws {
        let ipad = device("GloboPad")
        let iphone = device("GloboPhone")
        _ = try await ipad.town.take(address: nil, now: Self.t0)
        // The iPad is suspended; eleven minutes on the iPhone takes the free town.
        let taken = try await iphone.town.take(address: nil, now: Self.t0.addingTimeInterval(11 * 60))
        XCTAssertEqual(taken, .taken)

        let back = try await ipad.town.heartbeat(address: nil, now: Self.t0.addingTimeInterval(12 * 60))
        guard case .lost(let to) = back else { return XCTFail("expected the returning device to give way, got \(back)") }
        XCTAssertEqual(to.deviceID, "id-GloboPhone")
        let beat = try await iphone.town.heartbeat(address: nil, now: Self.t0.addingTimeInterval(13 * 60))
        XCTAssertEqual(beat, .held)
    }

    func testAHeadThatMovedDuringAnUploadIsNotOverwritten() async throws {
        let ipad = device("GloboPad")
        let iphone = device("GloboPhone")
        try ipad.write(card(1))
        _ = try await ipad.town.sync(download: true, now: Self.t0)
        _ = try await iphone.town.sync(download: true, now: Self.t0)
        try ipad.write(card(2))
        try iphone.write(card(3))

        // The iPhone's upload lands between the iPad's listing and its head write.
        drive.beforeListing(2) {
            _ = try? await iphone.town.sync(download: false, now: Self.t0.addingTimeInterval(60))
        }
        do {
            _ = try await ipad.town.sync(download: false, now: Self.t0.addingTimeInterval(61))
            XCTFail("the head moved: the upload must stop")
        } catch {}
        XCTAssertEqual(try head().files[Self.town]?.md5, DriveSyncHash.md5(card(3)))
        let next = try await ipad.town.sync(download: false, now: Self.t0.addingTimeInterval(120))
        guard case .fork = next else { return XCTFail("expected a fork, got \(next)") }
    }

    func testTheSharedTownCanStartAsACopyOfMyTown() throws {
        let ipad = device("GloboPad")
        try ipad.writeSlot(card(1), Self.town)
        try ipad.writeSlot(card(5), Self.other)
        XCTAssertTrue(try ipad.shelf.seedSharedFromMine())
        XCTAssertEqual(ipad.read(), card(1))
        XCTAssertEqual(ipad.shelf.names(in: ipad.shelf.folder(of: .shared)), [Self.town])
        XCTAssertEqual(ipad.readSlot(Self.town), card(1))
        XCTAssertFalse(try ipad.shelf.seedSharedFromMine(), "never over a shared town that exists")
    }

    func testLongDeviceNamesFitADriveProperty() {
        let clipped = SharedTownText.clipped(String(repeating: "島", count: 60))
        XCTAssertEqual(clipped.utf8.count, 78)
        XCTAssertEqual(SharedTownText.clipped("GloboPad"), "GloboPad")
    }

    // MARK: The two cards on a device

    func testSwappingMovesOnlyAnimalCrossingsFilesAndBack() throws {
        let ipad = device("GloboPad")
        try ipad.writeSlot(card(1), Self.town)      // My town
        try ipad.writeSlot(card(5), Self.other)
        try ipad.write(card(7))                     // the shared town, beside the slot
        XCTAssertEqual(ipad.shelf.inSlot, .mine)

        try ipad.shelf.swap(to: .shared)
        XCTAssertEqual(ipad.shelf.inSlot, .shared)
        XCTAssertEqual(ipad.readSlot(Self.town), card(7))
        XCTAssertEqual(ipad.readSlot(Self.other), card(5), "other games' saves stay in the slot")
        XCTAssertEqual(ipad.read(), card(7), "the sync follows the card into the slot")
        XCTAssertEqual(ipad.shelf.names(in: ipad.shelf.folder(of: .mine)), [Self.town])

        try ipad.shelf.swap(to: .shared)            // again: nothing moves
        XCTAssertEqual(ipad.readSlot(Self.town), card(7))

        try ipad.shelf.swap(to: .mine)
        XCTAssertEqual(ipad.shelf.inSlot, .mine)
        XCTAssertEqual(ipad.readSlot(Self.town), card(1))
        XCTAssertEqual(ipad.read(), card(7))
    }

    func testTheOrdinarySyncLeavesTheSharedTownInTheSlotAlone() async throws {
        let ipad = device("GloboPad")
        let iphone = device("GloboPhone")
        // My town and another game are in Drive's gc/ from the iPhone.
        try iphone.writeSlot(card(1), Self.town)
        try iphone.writeSlot(card(5), Self.other)
        _ = try await iphone.cards.reconcile(resolve: nil)

        // On the iPad the shared town sits in the slot.
        try ipad.write(card(7))
        try ipad.shelf.swap(to: .shared)
        let report = try await ipad.cards.reconcile(resolve: nil)
        XCTAssertEqual(report.downloaded, ["USA/Card A/\(Self.other)"])
        XCTAssertTrue(report.uploaded.isEmpty)
        XCTAssertTrue(report.unresolved.isEmpty)
        XCTAssertEqual(ipad.readSlot(Self.town), card(7), "My town is not loaded over the shared town")
        XCTAssertEqual(drive.content(at: "Manic MP/gc/USA/Card A/\(Self.town)"), card(1), "the shared town is not sent as My town")
        let changed = await ipad.cards.hasLocalChanges()
        XCTAssertFalse(changed)

        // Back to My town: the ordinary sync sees it again.
        try ipad.shelf.swap(to: .mine)
        let back = try await ipad.cards.reconcile(resolve: nil)
        XCTAssertEqual(back.downloaded, ["USA/Card A/\(Self.town)"])
        XCTAssertEqual(ipad.readSlot(Self.town), card(1))
    }

    func testTheSharedTownSyncsFromTheSlotWhileItIsThere() async throws {
        let ipad = device("GloboPad")
        try ipad.write(card(7))
        _ = try await ipad.town.sync(download: false, now: Self.t0)
        try ipad.shelf.swap(to: .shared)
        let same = try await ipad.town.sync(download: false, now: Self.t0.addingTimeInterval(10))
        XCTAssertEqual(same, .unchanged)

        let before = await ipad.town.localSignature()
        try ipad.writeSlot(card(8), Self.town)      // the game writes the card
        let after = await ipad.town.localSignature()
        XCTAssertNotEqual(before, after)
        let sent = try uploaded(try await ipad.town.sync(download: false, now: Self.t0.addingTimeInterval(20)))
        XCTAssertEqual(sent.files[Self.town]?.md5, DriveSyncHash.md5(card(8)))
    }
}
