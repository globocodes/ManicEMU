//
//  ACTownsTests.swift
//
//  The save reader follows the town last saved in (BP-AH-I7): cards built
//  here byte by byte from the layouts in ACSaveReader.swift and
//  better-games' m_towns.h, as a GCI folder and as a raw card image.
//
// SPDX-License-Identifier: AGPL-3.0-or-later

import XCTest
@testable import ACEventsCore

final class ACTownsTests: XCTestCase {
    // MARK: Building a card

    static func put16(_ data: inout Data, _ offset: Int, _ value: UInt16) {
        data[offset] = UInt8(value >> 8)
        data[offset + 1] = UInt8(value & 0xFF)
    }

    /// Sets the u16 at `slot` so the flat sum over `data` is 0.
    static func settle(_ data: inout Data, slot: Int) {
        put16(&data, slot, 0)
        put16(&data, slot, 0 &- ACSaveReader.flatSum(data))
    }

    /// One 0x26000 copy of a town: its name, the minute it was saved, the
    /// first player's birthday and Redd rolled on Dec 1 for Dec 3..4.
    static func saveCopy(name: String, minute: UInt8, birthday: (Int, Int)?) -> Data {
        var save = Data(count: ACSaveReader.saveSize)
        save.replaceSubrange(4 ..< 8, with: Array("GAFE".utf8))
        let t = ACSaveReader.Offset.saveCheckTime
        save[t + 1] = minute
        save[t + 2] = 20
        save[t + 3] = 4
        save[t + 5] = 12
        put16(&save, t + 6, 2026)
        var nameBytes = Array(name.utf8)
        nameBytes += [UInt8](repeating: 0x20, count: 8 - nameBytes.count)
        save.replaceSubrange(ACSaveReader.Offset.landInfo ..< ACSaveReader.Offset.landInfo + 8, with: nameBytes)
        if let birthday {
            let at = ACSaveReader.Offset.privateData + ACSaveReader.Offset.privateBirthday
            save[at + 2] = UInt8(birthday.0)
            save[at + 3] = UInt8(birthday.1)
        }
        let ev = ACSaveReader.Offset.eventSaveCommon
        save[ev] = UInt8(ACSaveReader.EventType.brokerSale)
        put16(&save, ev + 4 + 3 * 2, 12 << 8 | 1)
        put16(&save, ev + 4 + 4 * 2, 12 << 8 | 3)
        put16(&save, ev + 4 + 5 * 2, 12 << 8 | 4)
        put16(&save, ev + 4 + 7 * 2, 18)
        put16(&save, ACSaveReader.Offset.eventYear, 2026)
        settle(&save, slot: 2)
        return save
    }

    static func townFile(name: String, minute: UInt8 = 30, birthday: (Int, Int)? = nil) -> Data {
        let copy = saveCopy(name: name, minute: minute, birthday: birthday)
        return Data(count: ACSaveReader.saveSize) + copy + copy
    }

    /// The index sector: `towns` are (exists, owners, name) by town number.
    static func indexFile(lastSaved: UInt8, towns: [(Bool, UInt8, String)]) -> Data {
        var sector = Data(count: ACSaveReader.indexFileSize)
        sector.replaceSubrange(0 ..< 4, with: Array("TWN1".utf8))
        sector[4] = 1
        sector[5] = UInt8(towns.filter { $0.0 }.count)
        sector[6] = lastSaved
        for (t, town) in towns.enumerated() {
            let base = 8 + t * 0x30
            sector[base] = town.0 ? 1 : 0
            sector[base + 2] = town.1
            var nameBytes = Array(town.2.utf8)
            nameBytes += [UInt8](repeating: 0x20, count: 8 - nameBytes.count)
            sector.replaceSubrange(base + 4 ..< base + 12, with: nameBytes)
        }
        var record = Data(sector.prefix(ACTownIndex.size))
        settle(&record, slot: 0x98)
        sector.replaceSubrange(0 ..< ACTownIndex.size, with: record)
        return sector
    }

    static func entry(_ fileName: String, firstBlock: Int = 0, blocks: Int = 0) -> Data {
        var entry = Data(count: 0x40)
        entry.replaceSubrange(0 ..< 6, with: Array("GAFE01".utf8))
        entry.replaceSubrange(8 ..< 8 + fileName.utf8.count, with: Array(fileName.utf8))
        put16(&entry, 0x36, UInt16(firstBlock))
        put16(&entry, 0x38, UInt16(blocks))
        return entry
    }

    var root: URL!
    var cardA: URL { root.appendingPathComponent("USA/Card A") }

    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent("actowns-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: cardA, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: root)
    }

    /// Writes a .gci into Card A; `diskName` defaults to Dolphin's.
    func writeGCI(_ fileName: String, _ body: Data, diskName: String? = nil) throws {
        let url = cardA.appendingPathComponent(diskName ?? "01-GAFE-\(fileName).gci")
        try (Self.entry(fileName) + body).write(to: url)
    }

    static let twoTowns: [(Bool, UInt8, String)] = [(true, 0, "Senada"), (true, 1, "Maplebay"), (false, 0, "")]

    // MARK: The index

    func testIndexParsesAndOpensTheTownLastSavedIn() throws {
        let index = try XCTUnwrap(ACTownIndex(sector: Self.indexFile(lastSaved: 1, towns: Self.twoTowns)))
        XCTAssertEqual(index.townCount, 2)
        XCTAssertEqual(index.lastSaved, 1)
        XCTAssertEqual(index.towns[1].name, "Maplebay")
        XCTAssertEqual(index.openingTown, 1)
    }

    func testIndexOpensHomeWhenNobodyOwnsAHouseThereOrTheTownIsGone() throws {
        let visitor: [(Bool, UInt8, String)] = [(true, 0, "Senada"), (true, 0, "Maplebay"), (false, 0, "")]
        XCTAssertEqual(ACTownIndex(sector: Self.indexFile(lastSaved: 1, towns: visitor))?.openingTown, 0)
        XCTAssertEqual(ACTownIndex(sector: Self.indexFile(lastSaved: 2, towns: Self.twoTowns))?.openingTown, 0)
        XCTAssertEqual(ACTownIndex(sector: Self.indexFile(lastSaved: 0, towns: Self.twoTowns))?.openingTown, 0)
        XCTAssertEqual(ACTownIndex(sector: Self.indexFile(lastSaved: 7, towns: Self.twoTowns))?.openingTown, 0)
    }

    func testIndexThatDoesNotCheckIsNoIndex() {
        var sector = Self.indexFile(lastSaved: 1, towns: Self.twoTowns)
        sector[6] = 2
        XCTAssertNil(ACTownIndex(sector: sector))
        var magic = Self.indexFile(lastSaved: 1, towns: Self.twoTowns)
        magic[3] = UInt8(ascii: "2")
        XCTAssertNil(ACTownIndex(sector: magic))
        XCTAssertNil(ACTownIndex(sector: Data(count: 0x2000)))
        XCTAssertNil(ACTownIndex(sector: Data(count: 4)))
    }

    // MARK: A GCI folder

    func testRetailCardReadsTheOneTown() throws {
        try writeGCI("DobutsunomoriP_MURA", Self.townFile(name: "Senada", birthday: (1, 11)))
        let save = try ACSaveReader.readTownSave(gcUser: root)
        XCTAssertEqual(save.townName, "Senada")
        XCTAssertEqual(save.townNumber, 0)
        XCTAssertEqual(save.special?.kind, .redd)
    }

    func testFollowsTheTownLastSavedIn() throws {
        try writeGCI("DobutsunomoriP_MURA", Self.townFile(name: "Senada", birthday: (1, 11)))
        try writeGCI("DobutsunomoriP_MURA2", Self.townFile(name: "Maplebay", minute: 45, birthday: (1, 11)))
        try writeGCI("DobutsunomoriP_TOWNS", Self.indexFile(lastSaved: 1, towns: Self.twoTowns))
        let save = try ACSaveReader.readTownSave(gcUser: root)
        XCTAssertEqual(save.townName, "Maplebay")
        XCTAssertEqual(save.townNumber, 1)
        XCTAssertEqual(save.savedAt.minute, 45)
        XCTAssertEqual(save.birthday, ACMonthDay(month: 1, day: 11))
    }

    func testBackHomeWhenTheIndexSaysHome() throws {
        try writeGCI("DobutsunomoriP_MURA", Self.townFile(name: "Senada"))
        try writeGCI("DobutsunomoriP_MURA2", Self.townFile(name: "Maplebay", minute: 45))
        try writeGCI("DobutsunomoriP_TOWNS", Self.indexFile(lastSaved: 0, towns: Self.twoTowns))
        XCTAssertEqual(try ACSaveReader.readTownSave(gcUser: root).townName, "Senada")
    }

    func testThirdTown() throws {
        let three: [(Bool, UInt8, String)] = [(true, 0, "Senada"), (true, 1, "Maplebay"), (true, 2, "Fernhill")]
        try writeGCI("DobutsunomoriP_MURA", Self.townFile(name: "Senada"))
        try writeGCI("DobutsunomoriP_MURA2", Self.townFile(name: "Maplebay"))
        try writeGCI("DobutsunomoriP_MURA3", Self.townFile(name: "Fernhill"))
        try writeGCI("DobutsunomoriP_TOWNS", Self.indexFile(lastSaved: 2, towns: three))
        let save = try ACSaveReader.readTownSave(gcUser: root)
        XCTAssertEqual(save.townName, "Fernhill")
        XCTAssertEqual(save.townNumber, 2)
    }

    func testBirthdayComesFromHomeWhenTheSlotThereIsEmpty() throws {
        try writeGCI("DobutsunomoriP_MURA", Self.townFile(name: "Senada", birthday: (1, 11)))
        try writeGCI("DobutsunomoriP_MURA2", Self.townFile(name: "Maplebay"))
        try writeGCI("DobutsunomoriP_TOWNS", Self.indexFile(lastSaved: 1, towns: Self.twoTowns))
        let save = try ACSaveReader.readTownSave(gcUser: root)
        XCTAssertEqual(save.townName, "Maplebay")
        XCTAssertEqual(save.birthday, ACMonthDay(month: 1, day: 11))
    }

    func testFallsBackHomeWhenTheTownFileIsMissingOrBad() throws {
        try writeGCI("DobutsunomoriP_MURA", Self.townFile(name: "Senada"))
        try writeGCI("DobutsunomoriP_TOWNS", Self.indexFile(lastSaved: 1, towns: Self.twoTowns))
        XCTAssertEqual(try ACSaveReader.readTownSave(gcUser: root).townName, "Senada")

        var bad = Self.townFile(name: "Maplebay")
        bad[ACSaveReader.copyOffsets[0] + 0x100] ^= 0xFF
        bad[ACSaveReader.copyOffsets[1] + 0x100] ^= 0xFF
        try writeGCI("DobutsunomoriP_MURA2", bad)
        XCTAssertEqual(try ACSaveReader.readTownSave(gcUser: root).townName, "Senada")
    }

    func testIndexThatDoesNotCheckReadsHome() throws {
        var sector = Self.indexFile(lastSaved: 1, towns: Self.twoTowns)
        sector[0x20] ^= 0xFF
        try writeGCI("DobutsunomoriP_MURA", Self.townFile(name: "Senada"))
        try writeGCI("DobutsunomoriP_MURA2", Self.townFile(name: "Maplebay"))
        try writeGCI("DobutsunomoriP_TOWNS", sector)
        XCTAssertEqual(try ACSaveReader.readTownSave(gcUser: root).townName, "Senada")
    }

    func testTownFileIsFoundByItsHeaderNotItsNameOnDisk() throws {
        try writeGCI("DobutsunomoriP_MURA", Self.townFile(name: "Senada"))
        try writeGCI("DobutsunomoriP_MURA2", Self.townFile(name: "Maplebay"), diskName: "01-GAFE-DobutsunomoriP_dummy.gci")
        try writeGCI("DobutsunomoriP_TOWNS", Self.indexFile(lastSaved: 1, towns: Self.twoTowns))
        XCTAssertEqual(try ACSaveReader.readTownSave(gcUser: root).townName, "Maplebay")
    }

    func testAnExtraTownAloneIsNotTheHomeTown() throws {
        try writeGCI("DobutsunomoriP_MURA2", Self.townFile(name: "Maplebay"))
        XCTAssertNil(ACSaveReader.locateTownFile(gcUser: root))
        XCTAssertThrowsError(try ACSaveReader.readTownSave(gcUser: root))
    }

    // MARK: A raw card image

    /// A card image: the files in order from block 5; the live directory
    /// and block map are the second of each pair, the first are stale.
    static func rawCard(_ files: [(String, Data)]) -> Data {
        let bs = ACSaveReader.blockSize
        let blockTotal = 5 + files.reduce(0) { $0 + $1.1.count / bs }
        var card = Data(count: blockTotal * bs)
        var next = 5
        for (slot, file) in files.enumerated() {
            let blocks = file.1.count / bs
            card.replaceSubrange(2 * bs + slot * 0x40 ..< 2 * bs + (slot + 1) * 0x40, with: entry(file.0, firstBlock: next, blocks: blocks))
            for b in next ..< next + blocks {
                put16(&card, 4 * bs + 0x0A + (b - 5) * 2, b == next + blocks - 1 ? 0xFFFF : UInt16(b + 1))
            }
            card.replaceSubrange(next * bs ..< (next + blocks) * bs, with: file.1)
            next += blocks
        }
        // the stale directory knows the home town only, at a wrong block
        card.replaceSubrange(bs ..< bs + 0x40, with: entry(files[0].0, firstBlock: 5, blocks: files[0].1.count / bs))
        put16(&card, bs + 0x1FFA, 1)
        put16(&card, 2 * bs + 0x1FFA, 2)
        put16(&card, 3 * bs + 4, 1)
        put16(&card, 4 * bs + 4, 2)
        return card
    }

    func testRawCardFollowsTheTownLastSavedIn() throws {
        let card = Self.rawCard([("DobutsunomoriP_TOWNS", Self.indexFile(lastSaved: 1, towns: Self.twoTowns)),
                                 ("DobutsunomoriP_MURA", Self.townFile(name: "Senada")),
                                 ("DobutsunomoriP_MURA2", Self.townFile(name: "Maplebay"))])
        try card.write(to: root.appendingPathComponent("MemoryCardA.USA.raw"))
        let save = try ACSaveReader.readTownSave(gcUser: root)
        XCTAssertEqual(save.townName, "Maplebay")
        XCTAssertEqual(save.townNumber, 1)
    }

    func testRawRetailCardReadsTheOneTown() throws {
        let card = Self.rawCard([("DobutsunomoriP_MURA", Self.townFile(name: "Senada"))])
        try card.write(to: root.appendingPathComponent("MemoryCardA.USA.raw"))
        XCTAssertEqual(try ACSaveReader.readTownSave(gcUser: root).townName, "Senada")
    }
}
