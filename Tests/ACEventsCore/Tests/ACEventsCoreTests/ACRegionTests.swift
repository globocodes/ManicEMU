//
//  ACRegionTests.swift
//
//  The save reader reads the Big World region file (BP-BW-I17): cards built
//  here byte by byte from the layout in ACSaveReader.swift (better-games
//  m_bigworld.h and Save_t at tag bwtrain1), with the values the first real
//  region card held (2026-12-06: town Testton, Nook's sale rolled Dec 6 for
//  Dec 8 at 19:00, Joan's Sunday, Town Day July 13, a region nobody named).
//
//  AC_BIGW_GCI=<path to a real …BIGW.gci> also reads that file.
//
// SPDX-License-Identifier: AGPL-3.0-or-later

import XCTest
@testable import ACEventsCore

final class ACRegionTests: XCTestCase {
    typealias Towns = ACTownsTests

    // MARK: Building a region

    /// One 0x8A000 copy of the region's Save. `saved` is day of December
    /// 2026, hour, minute, second.
    static func saveCopy(town: String = "Testton",
                         region: String? = nil,
                         saved: (Int, Int, Int, Int) = (6, 23, 56, 56),
                         magic: String = "BWR1") -> Data {
        var save = Data(count: ACSaveReader.regionSaveSize)
        save.replaceSubrange(4 ..< 8, with: Array("GAFE".utf8))
        let t = ACSaveReader.Offset.saveCheckTime
        save[t] = UInt8(saved.3)
        save[t + 1] = UInt8(saved.2)
        save[t + 2] = UInt8(saved.1)
        save[t + 3] = UInt8(saved.0)
        save[t + 5] = 12
        Towns.put16(&save, t + 6, 2026)
        var nameBytes = Array(town.utf8)
        nameBytes += [UInt8](repeating: 0x20, count: 8 - nameBytes.count)
        save.replaceSubrange(ACSaveReader.Offset.landInfo ..< ACSaveReader.Offset.landInfo + 8, with: nameBytes)
        Towns.put16(&save, ACSaveReader.Offset.landInfo + 0x0A, 0x30FB)
        let ev = ACSaveReader.RegionOffset.eventSaveCommon
        save[ev] = UInt8(ACSaveReader.EventType.shopSale)
        save[ev + 2] = UInt8(ACSaveReader.EventType.kabuPeddler)
        let dates: [UInt16] = [12 << 8 | 6, 0, 0xFFFF, 12 << 8 | 6, 12 << 8 | 8, 12 << 8 | 8, 12 << 8 | 6, 19]
        for (i, date) in dates.enumerated() { Towns.put16(&save, ev + 4 + i * 2, date) }
        Towns.put16(&save, ACSaveReader.RegionOffset.eventYear, 2026)
        save[ACSaveReader.RegionOffset.townDay] = 13
        let block = ACSaveReader.RegionOffset.block
        save.replaceSubrange(block ..< block + 4, with: Array(magic.utf8))
        save.replaceSubrange(block + 4 ..< block + 8, with: [1, 3, 3, 5])
        Towns.put16(&save, block + 8, 0x155)
        if let region {
            var regionBytes = Array(region.utf8)
            regionBytes += [UInt8](repeating: 0x20, count: 8 - regionBytes.count)
            let at = block + ACSaveReader.RegionOffset.regionName
            save.replaceSubrange(at ..< at + 8, with: regionBytes)
        }
        Towns.settle(&save, slot: 0x12)
        return save
    }

    static func regionFile(main: Data = saveCopy(), backup: Data? = nil) -> Data {
        Data(count: ACSaveReader.regionCopyOffsets[0]) + main + (backup ?? main)
    }

    var root: URL!
    var cardA: URL { root.appendingPathComponent("USA/Card A") }

    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent("acregion-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: cardA, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: root)
    }

    func writeGCI(_ fileName: String, _ body: Data, diskName: String? = nil) throws {
        let url = cardA.appendingPathComponent(diskName ?? "01-GAFE-\(fileName).gci")
        try (Towns.entry(fileName) + body).write(to: url)
    }

    static var utc: Calendar {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "UTC")!
        return calendar
    }

    // MARK: The region file

    func testLayoutIsTheGamesOwn() {
        XCTAssertEqual(ACSaveReader.regionFileSize, 157 * ACSaveReader.blockSize)
        XCTAssertEqual(ACSaveReader.regionCopyOffsets, [0x26000, 0x26000 + ACSaveReader.regionSaveSize])
        XCTAssertEqual(ACSaveReader.regionCopyOffsets[1] + ACSaveReader.regionSaveSize, ACSaveReader.regionFileSize)
        XCTAssertEqual(ACSaveReader.RegionOffset.block + ACSaveReader.RegionOffset.blockSize, 0x80BE0)
        XCTAssertEqual(ACSaveReader.SaveLayout.plus.eventSaveCommon, 0x20554)
        XCTAssertEqual(ACSaveReader.SaveLayout.plus.saveSize, 0x26000)
        XCTAssertNil(ACSaveReader.SaveLayout.plus.regionBlock)
    }

    func testRegionCardReadsWhatTheGameWrote() throws {
        // on disk the file keeps the dummy's name; its header has the real one
        try writeGCI("DobutsunomoriP_BIGW", Self.regionFile(), diskName: "01-GAFE-DobutsunomoriP_BIGW_d.gci")
        let save = try ACSaveReader.readTownSave(gcUser: root)
        XCTAssertEqual(save.townName, "Testton")
        XCTAssertEqual(save.townID, 0x30FB)
        XCTAssertEqual(save.fileName, "DobutsunomoriP_BIGW")
        XCTAssertEqual(save.townNumber, 0)
        XCTAssertEqual(save.savedAt.day, 6)
        XCTAssertEqual(save.savedAt.hour, 23)
        XCTAssertEqual(save.savedAt.second, 56)
        XCTAssertEqual(save.eventYear, 2026)
        XCTAssertEqual(save.today, ACMonthDay(month: 12, day: 6))
        XCTAssertEqual(save.townDay, 13)
        XCTAssertNil(save.birthday)
        XCTAssertEqual(save.special?.kind, .nookSale)
        XCTAssertEqual(save.special?.rolledOn, ACMonthDay(month: 12, day: 6))
        XCTAssertEqual(save.special?.start, ACMonthDay(month: 12, day: 8))
        XCTAssertEqual(save.special?.startHour, 19)
        XCTAssertEqual(save.weekly?.eventType, ACSaveReader.EventType.kabuPeddler)
        XCTAssertEqual(save.weekly?.date, ACMonthDay(month: 12, day: 6))

        let region = try XCTUnwrap(save.region)
        XCTAssertEqual(region.name, "Region")
        XCTAssertFalse(region.isNamed)
        XCTAssertEqual(region.version, 1)
        XCTAssertEqual(region.townNames, ["Testton", "Saint Ivy", "Maplebay", "Fernhill", "Pinecove"])
        XCTAssertNil(region.visitorTown)

        let visits = save.visits(calendar: Self.utc)
        XCTAssertEqual(visits.count, 1)
        XCTAssertEqual(visits.first?.kind, .nookSale)
        XCTAssertEqual(visits.first?.startHour, 19)
        XCTAssertEqual(visits.first?.endHour, 23)
        XCTAssertNil(visits.first?.town)
    }

    func testAPlusCopyIsNotARegionCopyAndTheOtherWayRound() {
        let big = Self.saveCopy()
        XCTAssertNil(ACSaveReader.parse(save: big))
        XCTAssertNotNil(ACSaveReader.parse(save: big, copyIndex: 0, layout: .bigWorld))
        let plus = Towns.saveCopy(name: "Senada", minute: 30, birthday: nil)
        XCTAssertNil(ACSaveReader.parse(save: plus, copyIndex: 0, layout: .bigWorld))
        XCTAssertEqual(ACSaveReader.parse(save: plus), ACSaveReader.parse(save: plus, copyIndex: 0, layout: .plus))
    }

    func testBackupCopyWhenTheMainOneIsBad() throws {
        var bad = Self.saveCopy()
        bad[0x100] ^= 0xFF
        let save = try ACSaveReader.parse(regionFile: Self.regionFile(main: bad, backup: Self.saveCopy()))
        XCTAssertEqual(save.copyIndex, 1)
        XCTAssertThrowsError(try ACSaveReader.parse(regionFile: Self.regionFile(main: bad))) {
            XCTAssertEqual($0 as? ACSaveReader.ReadError, .noValidCopy)
        }
    }

    func testTheLaterCopyOfTwo() throws {
        let save = try ACSaveReader.parse(regionFile: Self.regionFile(main: Self.saveCopy(saved: (6, 23, 40, 0)),
                                                                      backup: Self.saveCopy(saved: (6, 23, 56, 56))))
        XCTAssertEqual(save.copyIndex, 1)
    }

    func testAFileWithoutTheRegionBlockOrOfAnotherSizeIsRefused() {
        XCTAssertThrowsError(try ACSaveReader.parse(regionFile: Self.regionFile(main: Self.saveCopy(magic: "BWR0")))) {
            XCTAssertEqual($0 as? ACSaveReader.ReadError, .noValidCopy)
        }
        XCTAssertThrowsError(try ACSaveReader.parse(regionFile: Towns.townFile(name: "Senada"))) {
            XCTAssertEqual($0 as? ACSaveReader.ReadError, .wrongRegionSize(ACSaveReader.townFileSize))
        }
    }

    // MARK: The region's name and the visitor's town

    func testRegionName() throws {
        let named = try XCTUnwrap(ACSaveReader.parse(save: Self.saveCopy(region: "Lakeland"), copyIndex: 0, layout: .bigWorld)?.region)
        XCTAssertEqual(named.name, "Lakeland")
        XCTAssertTrue(named.isNamed)
        let spaces = try XCTUnwrap(ACSaveReader.parse(save: Self.saveCopy(region: ""), copyIndex: 0, layout: .bigWorld)?.region)
        XCTAssertEqual(spaces.name, "Region")
        XCTAssertFalse(spaces.isNamed)
        // a zero byte anywhere is no name (mBW_region_name_raw_len)
        var save = Self.saveCopy(region: "Lakeland")
        save[ACSaveReader.RegionOffset.block + ACSaveReader.RegionOffset.regionName + 7] = 0
        XCTAssertEqual(ACRegionInfo(save: save, block: ACSaveReader.RegionOffset.block, mainTownName: "Testton")?.name, "Region")
    }

    func testVisitorTownIsReadOnceItsOffsetIsKnown() throws {
        let block = ACSaveReader.RegionOffset.block
        var save = Self.saveCopy()
        // the game does not keep it yet: no offset, no town
        XCTAssertNil(ACSaveReader.RegionOffset.visitorTown)
        XCTAssertNil(ACRegionInfo(save: save, block: block, mainTownName: "Testton")?.visitorTown)

        // with an offset (any byte of the section stands in for the real one)
        let at = 0x40
        save[block + ACSaveReader.RegionOffset.events + at] = 2
        let region = try XCTUnwrap(ACRegionInfo(save: save, block: block, mainTownName: "Testton", visitorTownOffset: at))
        XCTAssertEqual(region.visitorTown, 2)
        XCTAssertEqual(region.visitorTownName, "Maplebay")
        save[block + ACSaveReader.RegionOffset.events + at] = 0
        XCTAssertEqual(ACRegionInfo(save: save, block: block, mainTownName: "Testton", visitorTownOffset: at)?.visitorTownName, "Testton")
        save[block + ACSaveReader.RegionOffset.events + at] = 5
        XCTAssertNil(ACRegionInfo(save: save, block: block, mainTownName: "Testton", visitorTownOffset: at)?.visitorTown)
        save[block + ACSaveReader.RegionOffset.events + at] = 0xFF
        XCTAssertNil(ACRegionInfo(save: save, block: block, mainTownName: "Testton", visitorTownOffset: at)?.visitorTown)
        XCTAssertNil(ACRegionInfo(save: save, block: block, mainTownName: "Testton", visitorTownOffset: ACSaveReader.RegionOffset.eventsSize)?.visitorTown)

        // and it rides the visit into the calendar's occurrence and the wording
        var town = try XCTUnwrap(ACSaveReader.parse(save: Self.saveCopy(), copyIndex: 0, layout: .bigWorld))
        town.region = region
        let calendar = Self.utc
        XCTAssertEqual(town.visits(calendar: calendar).first?.town, "Maplebay")
        let day = try XCTUnwrap(calendar.date(from: DateComponents(year: 2026, month: 12, day: 8)))
        let occurrences = ACEventCalendar.events(in: DateInterval(start: day, end: day), save: town.calendarInfo(calendar: calendar), calendar: calendar)
        XCTAssertEqual(occurrences.first { $0.kind == .nookSale }?.place, "Maplebay")
        XCTAssertTrue(occurrences.filter { $0.kind != .nookSale }.allSatisfy { $0.place == nil })
        XCTAssertTrue(ACSaveReader.summary(of: town, calendar: calendar).contains(" in Maplebay on "))
    }

    func testSummaryNamesTheRegion() throws {
        let unnamed = try XCTUnwrap(ACSaveReader.parse(save: Self.saveCopy(), copyIndex: 0, layout: .bigWorld))
        XCTAssertTrue(ACSaveReader.summary(of: unnamed, calendar: Self.utc).hasPrefix("Town Testton of a region of five towns, saved "))
        let named = try XCTUnwrap(ACSaveReader.parse(save: Self.saveCopy(region: "Lakeland"), copyIndex: 0, layout: .bigWorld))
        XCTAssertTrue(ACSaveReader.summary(of: named, calendar: Self.utc).hasPrefix("Town Testton of the region Lakeland, saved "))
        let plus = try XCTUnwrap(ACSaveReader.parse(save: Towns.saveCopy(name: "Senada", minute: 30, birthday: nil)))
        XCTAssertTrue(ACSaveReader.summary(of: plus, calendar: Self.utc).hasPrefix("Town Senada, saved "))
        XCTAssertFalse(ACSaveReader.summary(of: plus, calendar: Self.utc).contains(" in "))
    }

    // MARK: A card with both lines

    func testTheOneSavedLaterWins() throws {
        // the Plus town of ACTownsTests is saved Dec 4 at 20:30
        try writeGCI("DobutsunomoriP_MURA", Towns.townFile(name: "Senada"))
        try writeGCI("DobutsunomoriP_BIGW", Self.regionFile())
        var save = try ACSaveReader.readTownSave(gcUser: root)
        XCTAssertEqual(save.townName, "Testton")
        XCTAssertNotNil(save.region)

        try writeGCI("DobutsunomoriP_BIGW", Self.regionFile(main: Self.saveCopy(saved: (3, 9, 0, 0))))
        save = try ACSaveReader.readTownSave(gcUser: root)
        XCTAssertEqual(save.townName, "Senada")
        XCTAssertNil(save.region)
        XCTAssertEqual(save.fileName, "DobutsunomoriP_MURA")
    }

    func testTheRegionWinsATieAndTheSecondDecides() throws {
        try writeGCI("DobutsunomoriP_MURA", Towns.townFile(name: "Senada"))
        try writeGCI("DobutsunomoriP_BIGW", Self.regionFile(main: Self.saveCopy(saved: (4, 20, 30, 0))))
        XCTAssertEqual(try ACSaveReader.readTownSave(gcUser: root).townName, "Testton")
        try writeGCI("DobutsunomoriP_BIGW", Self.regionFile(main: Self.saveCopy(saved: (4, 20, 29, 59))))
        XCTAssertEqual(try ACSaveReader.readTownSave(gcUser: root).townName, "Senada")
        try writeGCI("DobutsunomoriP_BIGW", Self.regionFile(main: Self.saveCopy(saved: (4, 20, 30, 1))))
        XCTAssertEqual(try ACSaveReader.readTownSave(gcUser: root).townName, "Testton")
    }

    func testThePlusTownStillFollowsItsIndexBesideARegion() throws {
        try writeGCI("DobutsunomoriP_MURA", Towns.townFile(name: "Senada"))
        try writeGCI("DobutsunomoriP_MURA2", Towns.townFile(name: "Maplebay", minute: 45))
        try writeGCI("DobutsunomoriP_TOWNS", Towns.indexFile(lastSaved: 1, towns: Towns.twoTowns))
        try writeGCI("DobutsunomoriP_BIGW", Self.regionFile(main: Self.saveCopy(saved: (3, 9, 0, 0))))
        let save = try ACSaveReader.readTownSave(gcUser: root)
        XCTAssertEqual(save.townName, "Maplebay")
        XCTAssertEqual(save.townNumber, 1)
        XCTAssertNil(save.region)
    }

    func testABadFileLeavesTheOtherLine() throws {
        var bad = Self.regionFile()
        bad[ACSaveReader.regionCopyOffsets[0] + 0x100] ^= 0xFF
        bad[ACSaveReader.regionCopyOffsets[1] + 0x100] ^= 0xFF
        try writeGCI("DobutsunomoriP_BIGW", bad)
        XCTAssertThrowsError(try ACSaveReader.readTownSave(gcUser: root)) {
            XCTAssertEqual($0 as? ACSaveReader.ReadError, .noValidCopy)
        }
        try writeGCI("DobutsunomoriP_MURA", Towns.townFile(name: "Senada"))
        XCTAssertEqual(try ACSaveReader.readTownSave(gcUser: root).townName, "Senada")

        var badTown = Towns.townFile(name: "Senada", minute: 59)
        badTown[ACSaveReader.copyOffsets[0] + 0x100] ^= 0xFF
        badTown[ACSaveReader.copyOffsets[1] + 0x100] ^= 0xFF
        try writeGCI("DobutsunomoriP_MURA", badTown)
        try writeGCI("DobutsunomoriP_BIGW", Self.regionFile(main: Self.saveCopy(saved: (3, 9, 0, 0))))
        XCTAssertEqual(try ACSaveReader.readTownSave(gcUser: root).townName, "Testton")
    }

    func testTheDummyBeingWrittenIsNotTheRegion() throws {
        // mid-save the card holds "…BIGW_d" by header too: not read
        try writeGCI("DobutsunomoriP_BIGW_d", Self.regionFile())
        XCTAssertNil(ACSaveReader.locateRegionFile(gcUser: root))
        XCTAssertThrowsError(try ACSaveReader.readTownSave(gcUser: root)) {
            XCTAssertEqual($0 as? ACSaveReader.ReadError, .noCard)
        }
        try writeGCI("DobutsunomoriP_MURA", Towns.townFile(name: "Senada"))
        XCTAssertEqual(try ACSaveReader.readTownSave(gcUser: root).townName, "Senada")
    }

    // MARK: A raw card image

    func testRawCardWithTheRegionAlone() throws {
        let card = Towns.rawCard([("DobutsunomoriP_BIGW", Self.regionFile())])
        try card.write(to: root.appendingPathComponent("MemoryCardA.USA.raw"))
        let save = try ACSaveReader.readTownSave(gcUser: root)
        XCTAssertEqual(save.townName, "Testton")
        XCTAssertEqual(save.region?.townNames.count, ACRegionInfo.townCount)
    }

    func testRawCardWithBothLines() throws {
        let card = Towns.rawCard([("DobutsunomoriP_MURA", Towns.townFile(name: "Senada")),
                                  ("DobutsunomoriP_BIGW", Self.regionFile())])
        try card.write(to: root.appendingPathComponent("MemoryCardA.USA.raw"))
        XCTAssertEqual(try ACSaveReader.readTownSave(gcUser: root).townName, "Testton")

        let older = Towns.rawCard([("DobutsunomoriP_MURA", Towns.townFile(name: "Senada")),
                                   ("DobutsunomoriP_BIGW", Self.regionFile(main: Self.saveCopy(saved: (3, 9, 0, 0))))])
        try older.write(to: root.appendingPathComponent("MemoryCardA.USA.raw"))
        XCTAssertEqual(try ACSaveReader.readTownSave(gcUser: root).townName, "Senada")
    }

    func testRawCardWithoutARegionReadsAsBefore() throws {
        let card = Towns.rawCard([("DobutsunomoriP_MURA", Towns.townFile(name: "Senada"))])
        try card.write(to: root.appendingPathComponent("MemoryCardA.USA.raw"))
        XCTAssertNil(ACSaveReader.locateRegionFile(gcUser: root))
        XCTAssertEqual(try ACSaveReader.readTownSave(gcUser: root), try ACSaveReader.readPlusTownSave(gcUser: root))
    }

    // MARK: A real card, when one is given

    func testRealCardWhenGiven() throws {
        guard let path = ProcessInfo.processInfo.environment["AC_BIGW_GCI"] else {
            throw XCTSkip("AC_BIGW_GCI is not set")
        }
        let save = try ACSaveReader.readRegionSave(at: .gci(URL(fileURLWithPath: path)))
        print("REAL CARD: \(ACSaveReader.summary(of: save, calendar: Self.utc))")
        print("REAL CARD: file \(save.fileName) copy \(save.copyIndex) saved \(save.savedAt) id \(String(save.townID, radix: 16)) eventYear \(save.eventYear) today \(String(describing: save.today)) townDay \(String(describing: save.townDay)) birthday \(String(describing: save.birthday))")
        print("REAL CARD: special \(String(describing: save.special)) weekly \(String(describing: save.weekly))")
        print("REAL CARD: region \(String(describing: save.region))")
        XCTAssertNotNil(save.region)
    }
}
