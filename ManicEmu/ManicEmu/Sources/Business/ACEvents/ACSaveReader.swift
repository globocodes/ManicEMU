//
//  ACSaveReader.swift
//  ManicEmu
//
//  Reads the Animal Crossing (GAFE01) town save off the memory card the
//  libretro Dolphin core keeps under Documents/dolphin-emu/User/GC, for the
//  dates only the save knows: Town Day, the player's birthday, and the
//  visitors the game rolled on its last day load (Redd, Gracie, Saharah,
//  Katrina, Wendell, Nook's sale, Gulliver's weekday).
//
//  Layout, from the game's own sources (ac-decomp 09ca8e8b):
//    m_card.c      the town file "DobutsunomoriP_MURA", 57 blocks (0x72000):
//                  three 0x26000 regions, MISC / MAIN / MAIN_BAK; MAIN and
//                  MAIN_BAK each hold one Save (Save_t padded to a sector);
//                  a copy is good when the flat u16 sum over the whole
//                  region is 0 (mFRm_ReturnCheckSum) and its code is "GAFE".
//    m_common_data.h  Save_t: save_check +0, private_data[4] +0x20 (each
//                  0x2440, birthday at +0x10A4), land_info +0x9120,
//                  event_save_common +0x20554, event_year +0x21398,
//                  town_day +0x2418A.
//    m_event.h/.c  event_save_common: special_event {type, flags},
//                  weekly_event {type, flags}, dates[8] (u16 month << 8 |
//                  day): TODAY, LAST_PLAY, BIRTHDAY, SPECIAL0 (the day the
//                  visitor was rolled), SPECIAL1 (first day), SPECIAL2 (last
//                  day), WEEKLY (Joan's Sunday, K.K.'s Saturday or
//                  Gulliver's weekday), SPECIAL3 (the start hour, 6 unless
//                  the roll chose otherwise). init_special_event rolls one
//                  of SHOP_SALE / DESIGNER / BROKER_SALE / ARTIST /
//                  CARPET_PEDDLER / GYPSY; m_event_schedule.c_inc gives
//                  each its hours.
//
//  Towns down the line (better-games towns_travel / towns_home, m_towns.h):
//    a card can hold up to three towns, each a town file of the same
//    layout: "DobutsunomoriP_MURA" (the home town, retail's name),
//    "…MURA2" and "…MURA3", plus a one-block index "DobutsunomoriP_TOWNS"
//    (mTw_index_c, 0x9C bytes, magic 'TWN1', flat sum 0) whose
//    `last_saved` is the town the title screen opens. The reader follows
//    it by the game's own rule (mTw_last_saved): that town when its record
//    exists and somebody owns a house there, else the home town. A card
//    without an index is a retail card: one town.
//
//  The Big World line (better-games bw_field, m_bigworld.h, tag bwtrain1):
//    one region of five towns in ONE file of its own, "DobutsunomoriP_BIGW",
//    157 blocks (0x13A000): the same first part of 0x26000, then two copies
//    of a Save of 0x8A000 at 0x26000 and 0xB0000, each good by the same
//    flat sum and code. Save_t keeps retail's members in retail's order with
//    more houses, acres and villagers between them, so save_check,
//    private_data (+0x20) and land_info (+0x9120) stay put and the rest
//    moves: event_save_common +0x7163C, event_year +0x73CE0, town_day
//    +0x76ACA; the region block (mBW_region_c, 0xA000, magic "BWR1") is at
//    +0x76BE0 with the region's name at +0x10 of it (8 bytes, all zero =
//    "Region") and bw_events' section at +0x9700 (0x300). Each offset is
//    counted from a member the game's own compile-time checks hold
//    (m_side_rooms.c) and was read back from a card of 2026-12-06. The
//    main town's name is land_info's; the other four are fixed in the game
//    (m_bigworld_towns.c). The Plus town is another file on the same card
//    and the game leaves it alone: when a card holds both, the reader takes
//    the one saved later (the game played last), the region on a tie.
//
//  Confirmed on the operator's iPad 2026-10-17: the core writes a GCI folder,
//  `USA/Card A/01-GAFE-DobutsunomoriP_MURA.gci` (0x40 header + 0x72000),
//  both copies valid, and the file on disk carried the roll made during the
//  session that had just ended.
//
//  Pure Foundation on purpose, like ACEventCalendar: it runs off the device.
//
// SPDX-License-Identifier: AGPL-3.0-or-later

import Foundation

// MARK: - A month and day as the save stores them

/// `mEv_MonthDay`: month << 8 | day.
struct ACMonthDay: Equatable, Hashable, Comparable {
    let month: Int
    let day: Int

    init(month: Int, day: Int) {
        self.month = month
        self.day = day
    }

    /// Nil for the empty slots (0 or 0xFFFF) and anything not a date.
    init?(raw: UInt16) {
        let month = Int(raw >> 8)
        let day = Int(raw & 0xFF)
        guard (1...12).contains(month), (1...31).contains(day) else { return nil }
        self.init(month: month, day: day)
    }

    var raw: UInt16 { UInt16(month << 8 | day) }

    static func < (a: ACMonthDay, b: ACMonthDay) -> Bool { a.raw < b.raw }
}

// MARK: - What the town save says

/// The parts of one town save the notifications need.
struct ACTownSave: Equatable {
    /// One rolled visitor, as `event_save_common` holds it.
    struct SpecialVisit: Equatable {
        let kind: ACEventKind
        /// The game's event type (`mEv_EVENT_*`), kept for the log.
        let eventType: Int
        /// The day the game rolled it (`SPECIAL0`); the year is `eventYear`.
        let rolledOn: ACMonthDay
        /// First day (`SPECIAL1`) and last day (`SPECIAL2`).
        let start: ACMonthDay
        let end: ACMonthDay
        /// Hour the visitor arrives on the first day (`SPECIAL3`).
        let startHour: Int
        /// Last hour on the last day, inclusive (the game's end time).
        let endHour: Int
    }

    /// The weekly slot: Joan's Sunday, K.K.'s Saturday or Gulliver's weekday.
    struct WeeklyVisit: Equatable {
        let eventType: Int
        let date: ACMonthDay
        var isGulliver: Bool { eventType == ACSaveReader.EventType.dozaemon }
    }

    let townName: String
    let townID: UInt16
    /// The game clock when this copy was written (`save_check.time`).
    let savedAt: DateComponents
    /// The year the special visitor was rolled in (`event_year`).
    let eventYear: Int
    /// The day the game calls today in `dates[TODAY]`.
    let today: ACMonthDay?
    /// Town Day's day of July, or nil when unset.
    let townDay: Int?
    /// The first player's birthday.
    var birthday: ACMonthDay?
    let special: SpecialVisit?
    let weekly: WeeklyVisit?

    /// Which copy of the town file this came from (0 main, 1 backup).
    let copyIndex: Int

    /// Which town of the card this is: 0 the home town, 1 and 2 the towns
    /// down the line (`…MURA2`, `…MURA3`).
    var townNumber: Int = 0

    /// The region this town is the main town of, in the Big World line;
    /// nil for a town of the Plus line.
    var region: ACRegionInfo? = nil

    /// The card file this was read from.
    var fileName: String {
        region != nil ? ACSaveReader.regionFileName : ACSaveReader.townFileNames[townNumber]
    }

    /// The save-driven dates in the form the calendar takes.
    func calendarInfo(calendar: Calendar) -> ACSaveCalendarInfo {
        ACSaveCalendarInfo(townDay: townDay,
                           birthdayMonth: birthday?.month,
                           birthdayDay: birthday?.day,
                           visits: visits(calendar: calendar))
    }

    /// The visitors as dated visits. A visit whose days cannot be placed
    /// on the calendar (a February 30 from a corrupt slot) is dropped.
    func visits(calendar: Calendar) -> [ACVisit] {
        var result: [ACVisit] = []
        if let special {
            // The roll day is in eventYear; the first day is after it, so a
            // wrap past New Year moves the year on, and so does an end day
            // before the start day.
            let startYear = eventYear + (special.start < special.rolledOn ? 1 : 0)
            let endYear = startYear + (special.end < special.start ? 1 : 0)
            if let startDay = Self.date(year: startYear, special.start, calendar: calendar),
               let endDay = Self.date(year: endYear, special.end, calendar: calendar),
               let span = calendar.dateComponents([.day], from: startDay, to: endDay).day, span >= 0 {
                result.append(ACVisit(kind: special.kind,
                                      day: startDay,
                                      startHour: special.startHour,
                                      endHour: special.endHour + 24 * span,
                                      town: region?.visitorTownName))
            }
        }
        if let weekly, weekly.isGulliver, let year = Self.weeklyYear(weekly.date, savedAt: savedAt, today: today),
           let day = Self.date(year: year, weekly.date, calendar: calendar) {
            result.append(ACVisit(kind: .gulliver, day: day,
                                  startHour: ACSaveReader.Hours.gulliver.start,
                                  endHour: ACSaveReader.Hours.gulliver.end))
        }
        return result
    }

    /// Gulliver's date is within the week of the save; a January date on
    /// a December save is next year's.
    static func weeklyYear(_ date: ACMonthDay, savedAt: DateComponents, today: ACMonthDay?) -> Int? {
        guard let year = savedAt.year else { return nil }
        let reference = today ?? ACMonthDay(month: savedAt.month ?? 1, day: savedAt.day ?? 1)
        if reference.month == 12, date.month == 1 { return year + 1 }
        if reference.month == 1, date.month == 12 { return year - 1 }
        return year
    }

    static func date(year: Int, _ monthDay: ACMonthDay, calendar: Calendar) -> Date? {
        var components = DateComponents()
        components.year = year
        components.month = monthDay.month
        components.day = monthDay.day
        guard let date = calendar.date(from: components) else { return nil }
        // Reject a roll-over (Feb 30 -> Mar 2).
        let check = calendar.dateComponents([.month, .day], from: date)
        guard check.month == monthDay.month, check.day == monthDay.day else { return nil }
        return calendar.startOfDay(for: date)
    }
}

/// One dated visit, ready for the calendar: `endHour` counts on from
/// `startHour` past midnight (17 on the next day is 41).
struct ACVisit: Equatable {
    let kind: ACEventKind
    /// Start of the first day, in the calendar the save was resolved with.
    let day: Date
    let startHour: Int
    let endHour: Int
    /// The town of the region the visitor is in, when the save says
    /// (Big World); nil in a one-town save.
    var town: String? = nil
}

// MARK: - The region of the Big World line

/// What the region block (`mBW_region_c`, better-games m_bigworld.h) adds
/// to a town save: the region's name, its five towns and, once the game
/// keeps it, the town the rolled visitor is in.
struct ACRegionInfo: Equatable {
    static let townCount = 5
    /// Towns 1 to 4 (`l_bw_town_name`, m_bigworld_towns.c); town 0 is the
    /// main town, named by the player.
    static let fixedTownNames = ["Saint Ivy", "Maplebay", "Fernhill", "Pinecove"]
    /// What the game calls a region nobody named (`l_bw_region_default`).
    static let defaultName = "Region"

    /// The region's name, `defaultName` when none was typed.
    let name: String
    /// False when `name` is the default.
    let isNamed: Bool
    /// `BW_REGION_VERSION` as the block carries it.
    let version: Int
    /// The five towns by number: the main town, then the fixed four.
    let townNames: [String]
    /// The town (0...4) the rolled visitor is in; nil while the save does
    /// not keep it (`ACSaveReader.RegionOffset.visitorTown`).
    let visitorTown: Int?

    var visitorTownName: String? {
        guard let visitorTown, townNames.indices.contains(visitorTown) else { return nil }
        return townNames[visitorTown]
    }

    /// The block at `block` of one Save. Nil when it is not a region block.
    /// `visitorTownOffset` is the visitor's town within bw_events' section.
    init?(save: Data, block: Int, mainTownName: String, visitorTownOffset: Int? = ACSaveReader.RegionOffset.visitorTown) {
        typealias At = ACSaveReader.RegionOffset
        guard save.count >= block + At.blockSize else { return nil }
        let start = save.startIndex + block
        guard Array(save[start ..< start + 4]) == Array(ACSaveReader.regionMagic.utf8) else { return nil }
        version = Int(save[start + 4])

        // mBW_region_name_get: a zero byte anywhere or nothing but spaces
        // is a region nobody named.
        let nameBytes = save[start + At.regionName ..< start + At.regionName + At.regionNameSize]
        let typed = nameBytes.contains(0) ? "" : ACSaveReader.decodeName(nameBytes)
        isNamed = !typed.isEmpty
        name = typed.isEmpty ? Self.defaultName : typed
        townNames = [mainTownName] + Self.fixedTownNames

        if let visitorTownOffset, (0 ..< At.eventsSize).contains(visitorTownOffset) {
            let town = Int(save[start + At.events + visitorTownOffset])
            visitorTown = (0 ..< Self.townCount).contains(town) ? town : nil
        } else {
            visitorTown = nil
        }
    }
}

// MARK: - The card's list of towns

/// `mTw_index_c` (better-games m_towns.h): which towns a card holds and the
/// one last saved in. Nil when the sector is not a list that checks.
struct ACTownIndex: Equatable {
    struct Town: Equatable {
        /// A record was written for this town.
        let exists: Bool
        /// Bit n: the home town's resident n owns a house here.
        let owners: UInt8
        let name: String
        let landID: UInt16
    }

    static let size = 0x9C
    static let townSize = 0x30
    static let maxTowns = 3

    let townCount: Int
    /// The town a resident last saved in (`last_saved`).
    let lastSaved: Int
    let towns: [Town]

    init?(sector: Data) {
        guard sector.count >= Self.size else { return nil }
        let record = Data(sector.prefix(Self.size))
        guard Array(record.prefix(4)) == Array("TWN1".utf8), record[4] == 1,
              (1...Self.maxTowns).contains(Int(record[5])),
              ACSaveReader.flatSum(record) == 0 else { return nil }
        townCount = Int(record[5])
        lastSaved = Int(record[6])
        var towns: [Town] = []
        for t in 0 ..< Self.maxTowns {
            let base = 8 + t * Self.townSize
            towns.append(Town(exists: record[base] != 0,
                              owners: record[base + 2],
                              name: ACSaveReader.decodeName(record[base + 4 ..< base + 12]),
                              landID: ACSaveReader.be16(record, base + 0x0C)))
        }
        self.towns = towns
    }

    /// `mTw_last_saved`: the town the title opens. The one last saved in
    /// while its record stands and somebody owns a house there, else the
    /// home town.
    var openingTown: Int {
        guard lastSaved > 0, lastSaved < Self.maxTowns, towns[lastSaved].exists, towns[lastSaved].owners != 0 else { return 0 }
        return lastSaved
    }
}

// MARK: - Reader

enum ACSaveReader {
    enum ReadError: Error, Equatable, CustomStringConvertible {
        case noCard
        case notTheTownFile
        case wrongSize(Int)
        case wrongRegionSize(Int)
        case noValidCopy
        case brokenCardImage(String)

        var description: String {
            switch self {
            case .noCard: return "No GameCube memory card with an Animal Crossing town was found."
            case .notTheTownFile: return "The file is not an Animal Crossing town."
            case .wrongSize(let size): return "The town file is \(size) bytes, not \(ACSaveReader.townFileSize)."
            case .wrongRegionSize(let size): return "The region file is \(size) bytes, not \(ACSaveReader.regionFileSize)."
            case .noValidCopy: return "Neither copy of the town passed its checksum."
            case .brokenCardImage(let why): return "The memory card image could not be read: \(why)"
            }
        }
    }

    /// Where the town file was found.
    enum CardLocation: Equatable {
        /// Dolphin's GCI folder: one file per save, a 0x40 directory entry
        /// in front of the blocks. What the device uses.
        case gci(URL)
        /// A raw card image (MemoryCardA.USA.raw): header, directory, block
        /// map, blocks.
        case raw(URL)

        var url: URL {
            switch self {
            case .gci(let url), .raw(let url): return url
            }
        }
    }

    static let gameCode = "GAFE"
    static let townFileName = "DobutsunomoriP_MURA"
    /// The town files of one card, by town number (`l_tw_file`).
    static let townFileNames = ["DobutsunomoriP_MURA", "DobutsunomoriP_MURA2", "DobutsunomoriP_MURA3"]
    /// The list of the card's towns (`l_tw_index_file`), one block.
    static let indexFileName = "DobutsunomoriP_TOWNS"
    static let indexFileSize = 0x2000
    static let townFileSize = 0x72000
    static let gciHeaderSize = 0x40
    static let saveSize = 0x26000
    static let copyOffsets = [0x26000, 0x4C000]
    static let blockSize = 0x2000

    /// The Big World line's one file (`BW_LAND_FILE`): 157 blocks, the
    /// first part as in a town file, then two copies of its larger Save.
    static let regionFileName = "DobutsunomoriP_BIGW"
    static let regionFileSize = 0x13A000
    static let regionSaveSize = 0x8A000
    static let regionCopyOffsets = [0x26000, 0xB0000]
    static let regionMagic = "BWR1"

    enum Offset {
        static let saveCheckCode = 0x04
        static let saveCheckTime = 0x0A
        static let privateData = 0x20
        static let privateSize = 0x2440
        static let privateBirthday = 0x10A4
        static let landInfo = 0x9120
        static let eventSaveCommon = 0x20554
        static let eventYear = 0x21398
        static let townDay = 0x2418A
    }

    /// The Big World Save_t (tag bwtrain1) where it differs from `Offset`:
    /// save_check, private_data and land_info are where retail has them.
    enum RegionOffset {
        static let eventSaveCommon = 0x7163C
        static let eventYear = 0x73CE0
        static let townDay = 0x76ACA
        /// `Save_t.region` (`BW_SAVE_OFS_REGION`), 0xA000 bytes.
        static let block = 0x76BE0
        static let blockSize = 0xA000
        // Within the block:
        /// `mBW_REGION_NAME_OFS`, in the header section's spare bytes.
        static let regionName = 0x10
        static let regionNameSize = 8
        /// bw_events' section (seam.REGION_SECTIONS).
        static let events = 0x9700
        static let eventsSize = 0x300
        /// Within bw_events' section: the byte holding the town (0...4) of
        /// the rolled visitor. The game does not keep it yet (BP-BW-I16
        /// writes the section); nil reads no town. THE one number to fill
        /// in when it lands.
        static let visitorTown: Int? = nil
    }

    /// Where one line's Save keeps what the reader takes.
    struct SaveLayout: Equatable {
        let saveSize: Int
        let eventSaveCommon: Int
        let eventYear: Int
        let townDay: Int
        /// `Save_t.region`; nil in the Plus line, which has none.
        let regionBlock: Int?

        static let plus = SaveLayout(saveSize: ACSaveReader.saveSize,
                                     eventSaveCommon: Offset.eventSaveCommon,
                                     eventYear: Offset.eventYear,
                                     townDay: Offset.townDay,
                                     regionBlock: nil)
        static let bigWorld = SaveLayout(saveSize: regionSaveSize,
                                         eventSaveCommon: RegionOffset.eventSaveCommon,
                                         eventYear: RegionOffset.eventYear,
                                         townDay: RegionOffset.townDay,
                                         regionBlock: RegionOffset.block)
    }

    /// `mEv_EVENT_*` (enum event_table, 0-based).
    enum EventType {
        static let dozaemon = 68
        static let kabuPeddler = 69
        static let kkSlider = 71
        static let artist = 74
        static let brokerSale = 75
        static let designer = 76
        static let gypsy = 77
        static let shopSale = 78
        static let carpetPeddler = 79

        /// The special-event types the game rolls, by its names: the
        /// "broker" with the tent of goods is Redd (he is also the one
        /// ruled out on the Fireworks Festival), the "artist" with the
        /// wallpapers is Wendell.
        static func visitorKind(_ type: Int) -> ACEventKind? {
            switch type {
            case brokerSale: return .redd
            case artist: return .wendell
            case designer: return .gracie
            case carpetPeddler: return .saharah
            case gypsy: return .katrina
            case shopSale: return .nookSale
            default: return nil
            }
        }
    }

    /// Hours from m_event_schedule.c_inc: the start hour on the first day
    /// comes from the save (SPECIAL3); the last hour on the last day is
    /// fixed per visitor (get_special_event_end_time). A visitor whose
    /// range is one day (the sale) ends the same day.
    enum Hours {
        static func endHour(for kind: ACEventKind) -> Int {
            switch kind {
            case .redd: return 17        // 18:00 until 18:00 the next day
            case .wendell, .gracie, .saharah: return 5   // 6:00 until 6:00 the next day
            case .katrina: return 20     // 21:00 until 21:00 the next day
            case .nookSale: return 23    // from the rolled hour until the shop closes
            default: return 23
            }
        }
        static let gulliver = (start: 6, end: 22)
    }

    // MARK: Finding the card

    /// Looks under Dolphin's `User/GC` for the town: the GCI folder of the
    /// region first (`<region>/Card A/`, then `Card B`), then the raw
    /// images `MemoryCardA.<region>.raw` / `MemoryCardB.<region>.raw`.
    static func locateTownFile(gcUser: URL, region: String = "USA", fileManager: FileManager = .default) -> CardLocation? {
        for slot in ["Card A", "Card B"] {
            let folder = gcUser.appendingPathComponent(region).appendingPathComponent(slot)
            if let names = try? fileManager.contentsOfDirectory(atPath: folder.path) {
                let candidates = names.filter { $0.hasSuffix(".gci") && $0.contains(townFileName) }.sorted()
                for name in candidates {
                    let url = folder.appendingPathComponent(name)
                    if let header = readPrefix(url, count: gciHeaderSize), isTownEntry(header) {
                        return .gci(url)
                    }
                }
            }
        }
        for slot in ["A", "B"] {
            let url = gcUser.appendingPathComponent("MemoryCard\(slot).\(region).raw")
            if fileManager.fileExists(atPath: url.path) {
                return .raw(url)
            }
        }
        return nil
    }

    /// Looks under Dolphin's `User/GC` for the Big World region file, in
    /// the order of `locateTownFile`. A .gci is asked by its header (the
    /// game writes the file under a dummy name and renames it, and the
    /// name on disk stays the dummy's); a raw image counts only when its
    /// directory lists the file.
    static func locateRegionFile(gcUser: URL, region: String = "USA", fileManager: FileManager = .default) -> CardLocation? {
        for slot in ["Card A", "Card B"] {
            let folder = gcUser.appendingPathComponent(region).appendingPathComponent(slot)
            if let names = try? fileManager.contentsOfDirectory(atPath: folder.path) {
                for name in names.filter({ $0.hasSuffix(".gci") }).sorted() {
                    let url = folder.appendingPathComponent(name)
                    if let header = readPrefix(url, count: gciHeaderSize), isEntry(header, named: regionFileName) {
                        return .gci(url)
                    }
                }
            }
        }
        for slot in ["A", "B"] {
            let url = gcUser.appendingPathComponent("MemoryCard\(slot).\(region).raw")
            if let card = try? Data(contentsOf: url, options: .mappedIfSafe),
               (try? fileData(rawCard: card, named: regionFileName)) != nil {
                return .raw(url)
            }
        }
        return nil
    }

    private static func readPrefix(_ url: URL, count: Int) -> Data? {
        guard let handle = try? FileHandle(forReadingFrom: url) else { return nil }
        defer { try? handle.close() }
        return try? handle.read(upToCount: count)
    }

    /// A directory entry (the GCI header) for the home town's file.
    static func isTownEntry(_ entry: Data) -> Bool {
        isEntry(entry, named: townFileName)
    }

    /// A directory entry (the GCI header) for this game's file of that name.
    static func isEntry(_ entry: Data, named fileName: String) -> Bool {
        guard entry.count >= gciHeaderSize else { return false }
        let code = String(decoding: entry[entry.startIndex ..< entry.startIndex + 4], as: UTF8.self)
        let nameBytes = entry[entry.startIndex + 8 ..< entry.startIndex + 0x28]
        let name = String(decoding: nameBytes.prefix { $0 != 0 }, as: UTF8.self)
        return code == gameCode && name == fileName
    }

    /// Another of the game's files on the card the home town was found on:
    /// its blocks, or nil when the card has no file of that name. In a GCI
    /// folder every .gci is asked by its header, not by its file name on
    /// disk (the game creates a town under a dummy name and renames it).
    static func fileData(named fileName: String, besideTownAt location: CardLocation, fileManager: FileManager = .default) -> Data? {
        switch location {
        case .gci(let townURL):
            let folder = townURL.deletingLastPathComponent()
            guard let names = try? fileManager.contentsOfDirectory(atPath: folder.path) else { return nil }
            for name in names.filter({ $0.hasSuffix(".gci") }).sorted() {
                let url = folder.appendingPathComponent(name)
                guard let header = readPrefix(url, count: gciHeaderSize), isEntry(header, named: fileName),
                      let data = try? Data(contentsOf: url, options: .mappedIfSafe) else { continue }
                return Data(data.dropFirst(gciHeaderSize))
            }
            return nil
        case .raw(let url):
            guard let card = try? Data(contentsOf: url, options: .mappedIfSafe) else { return nil }
            return try? fileData(rawCard: card, named: fileName)
        }
    }

    // MARK: Reading

    /// What the notifications follow. A card of the Plus line alone reads
    /// as it always did (`readPlusTownSave`). A Big World region is one
    /// file beside it, and the game never touches the other line's file,
    /// so a card can hold both, each playable on its own disc: the reader
    /// takes the one saved later, the game played last, and the region
    /// when the two were saved in the same second. A region file that does
    /// not check leaves the Plus town, and the other way round.
    static func readTownSave(gcUser: URL, region: String = "USA") throws -> ACTownSave {
        guard let regionLocation = locateRegionFile(gcUser: gcUser, region: region) else {
            return try readPlusTownSave(gcUser: gcUser, region: region)
        }
        let plus = try? readPlusTownSave(gcUser: gcUser, region: region)
        do {
            let big = try readRegionSave(at: regionLocation)
            if let plus, savedSecond(plus.savedAt) > savedSecond(big.savedAt) { return plus }
            return big
        } catch {
            if let plus { return plus }
            throw error
        }
    }

    /// The Big World region file at `location`.
    static func readRegionSave(at location: CardLocation) throws -> ACTownSave {
        let data = try Data(contentsOf: location.url, options: .mappedIfSafe)
        switch location {
        case .gci:
            guard data.count >= gciHeaderSize, isEntry(data.prefix(gciHeaderSize), named: regionFileName) else { throw ReadError.notTheTownFile }
            return try parse(regionFile: Data(data.dropFirst(gciHeaderSize)))
        case .raw:
            return try parse(regionFile: try fileData(rawCard: data, named: regionFileName))
        }
    }

    /// The town of the Plus line the title screen would open: the one last
    /// saved in when the card keeps a list of towns, else the home town. A
    /// town down the line that cannot be read (file gone, both copies bad)
    /// falls back to the home town rather than to nothing.
    static func readPlusTownSave(gcUser: URL, region: String = "USA") throws -> ACTownSave {
        guard let location = locateTownFile(gcUser: gcUser, region: region) else { throw ReadError.noCard }
        let number = townIndex(besideTownAt: location)?.openingTown ?? 0
        if number > 0, var save = try? readTownSave(number: number, besideTownAt: location) {
            // The player's record sits in one town at a time; a town whose
            // slot is empty leaves the birthday to the home town.
            if save.birthday == nil, let home = try? readTownSave(at: location) {
                save.birthday = home.birthday
            }
            return save
        }
        return try readTownSave(at: location)
    }

    /// The card's list of towns, or nil when it has none or the list does
    /// not check (a retail card, or one town only).
    static func townIndex(besideTownAt location: CardLocation) -> ACTownIndex? {
        guard let data = fileData(named: indexFileName, besideTownAt: location) else { return nil }
        return ACTownIndex(sector: data)
    }

    /// Town `number` (1 or 2) of the card the home town was found on.
    static func readTownSave(number: Int, besideTownAt location: CardLocation) throws -> ACTownSave {
        guard townFileNames.indices.contains(number) else { throw ReadError.noCard }
        if number == 0 { return try readTownSave(at: location) }
        guard let data = fileData(named: townFileNames[number], besideTownAt: location) else { throw ReadError.noCard }
        var save = try parse(townFile: data)
        save.townNumber = number
        return save
    }

    static func readTownSave(at location: CardLocation) throws -> ACTownSave {
        let data = try Data(contentsOf: location.url, options: .mappedIfSafe)
        let townFile: Data
        switch location {
        case .gci: townFile = try townFileData(gci: data)
        case .raw: townFile = try townFileData(rawCard: data)
        }
        return try parse(townFile: townFile)
    }

    /// The town file's blocks from a GCI file.
    static func townFileData(gci: Data) throws -> Data {
        guard gci.count >= gciHeaderSize, isTownEntry(gci.prefix(gciHeaderSize)) else { throw ReadError.notTheTownFile }
        let body = gci.dropFirst(gciHeaderSize)
        guard body.count == townFileSize else { throw ReadError.wrongSize(body.count) }
        return Data(body)
    }

    /// The town file's blocks from a raw card image.
    static func townFileData(rawCard card: Data) throws -> Data {
        let data = try fileData(rawCard: card, named: townFileName)
        guard data.count == townFileSize else { throw ReadError.wrongSize(data.count) }
        return data
    }

    /// One of the game's files from a raw card image: finds its directory
    /// entry (the directory block updated last first, then the other) and
    /// follows the block map chain.
    static func fileData(rawCard card: Data, named fileName: String) throws -> Data {
        guard card.count >= 5 * blockSize else { throw ReadError.brokenCardImage("shorter than its system blocks") }
        var entry: Data?
        // Two directory blocks; the update counter sits at 0x1FFA.
        let directoryBlocks = [1, 2].sorted { be16(card, $0 * blockSize + 0x1FFA) > be16(card, $1 * blockSize + 0x1FFA) }
        for directoryBlock in directoryBlocks {
            let base = directoryBlock * blockSize
            for slot in 0 ..< 127 {
                let start = base + slot * 0x40
                let candidate = card[start ..< start + 0x40]
                if isEntry(candidate, named: fileName) {
                    entry = Data(candidate)
                    break
                }
            }
            if entry != nil { break }
        }
        guard let entry else { throw ReadError.noCard }
        let firstBlock = Int(be16(entry, 0x36))
        let blockCount = Int(be16(entry, 0x38))
        guard blockCount >= 1, blockCount * blockSize <= card.count else { throw ReadError.wrongSize(blockCount * blockSize) }

        // Two block-allocation tables; the one with the higher update
        // counter is current. Take whichever gives a whole chain.
        let batBlocks = [3, 4].sorted { be16(card, $0 * blockSize + 4) > be16(card, $1 * blockSize + 4) }
        var lastFailure = "no block map"
        for bat in batBlocks {
            var chain: [Int] = []
            var block = firstBlock
            var ok = true
            while chain.count < blockCount {
                guard block >= 5, (block + 1) * blockSize <= card.count else { ok = false; lastFailure = "block \(block) is outside the card"; break }
                chain.append(block)
                if chain.count == blockCount { break }
                let next = Int(be16(card, bat * blockSize + 0x0A + (block - 5) * 2))
                guard next != 0xFFFF, next != 0 else { ok = false; lastFailure = "the chain ends after \(chain.count) blocks"; break }
                block = next
            }
            if ok {
                var out = Data(capacity: blockCount * blockSize)
                for b in chain { out.append(card[b * blockSize ..< (b + 1) * blockSize]) }
                return out
            }
        }
        throw ReadError.brokenCardImage(lastFailure)
    }

    /// Picks the good copy: main first, then the backup; when both pass,
    /// the one saved later.
    static func parse(townFile: Data) throws -> ACTownSave {
        guard townFile.count == townFileSize else { throw ReadError.wrongSize(townFile.count) }
        var copies: [ACTownSave] = []
        for (index, offset) in copyOffsets.enumerated() {
            let copy = townFile[townFile.startIndex + offset ..< townFile.startIndex + offset + saveSize]
            if let save = parse(save: Data(copy), copyIndex: index) {
                copies.append(save)
            }
        }
        guard let best = copies.max(by: { savedOrder($0.savedAt) < savedOrder($1.savedAt) }) else { throw ReadError.noValidCopy }
        return best
    }

    /// The region file's good copy, by the rule of `parse(townFile:)`.
    static func parse(regionFile: Data) throws -> ACTownSave {
        guard regionFile.count == regionFileSize else { throw ReadError.wrongRegionSize(regionFile.count) }
        var copies: [ACTownSave] = []
        for (index, offset) in regionCopyOffsets.enumerated() {
            let copy = regionFile[regionFile.startIndex + offset ..< regionFile.startIndex + offset + regionSaveSize]
            if let save = parse(save: Data(copy), copyIndex: index, layout: .bigWorld) {
                copies.append(save)
            }
        }
        guard let best = copies.max(by: { savedOrder($0.savedAt) < savedOrder($1.savedAt) }) else { throw ReadError.noValidCopy }
        return best
    }

    /// `savedOrder` to the second, for two saves of different files.
    private static func savedSecond(_ c: DateComponents) -> Int {
        savedOrder(c) * 60 + (c.second ?? 0)
    }

    private static func savedOrder(_ c: DateComponents) -> Int {
        ((((c.year ?? 0) * 13 + (c.month ?? 0)) * 32 + (c.day ?? 0)) * 24 + (c.hour ?? 0)) * 60 + (c.minute ?? 0)
    }

    /// One 0x26000 copy. Nil when its checksum or code is wrong.
    static func parse(save: Data, copyIndex: Int = 0) -> ACTownSave? {
        parse(save: save, copyIndex: copyIndex, layout: .plus)
    }

    /// One copy of a Save of `layout`. Nil when its size, checksum or code
    /// is wrong, or when the layout has a region block and the copy has none.
    static func parse(save: Data, copyIndex: Int, layout: SaveLayout) -> ACTownSave? {
        guard save.count == layout.saveSize, flatSum(save) == 0, be32(save, Offset.saveCheckCode) == 0x47414645 else { return nil }
        let t = Offset.saveCheckTime
        var savedAt = DateComponents()
        savedAt.second = Int(save[save.startIndex + t])
        savedAt.minute = Int(save[save.startIndex + t + 1])
        savedAt.hour = Int(save[save.startIndex + t + 2])
        savedAt.day = Int(save[save.startIndex + t + 3])
        savedAt.month = Int(save[save.startIndex + t + 5])
        savedAt.year = Int(be16(save, t + 6))

        let nameBytes = save[save.startIndex + Offset.landInfo ..< save.startIndex + Offset.landInfo + 8]
        let townName = decodeName(nameBytes)
        let townID = be16(save, Offset.landInfo + 0x0A)

        let birthdayOffset = Offset.privateData + Offset.privateBirthday
        let birthday = ACMonthDay(raw: UInt16(save[save.startIndex + birthdayOffset + 2]) << 8 | UInt16(save[save.startIndex + birthdayOffset + 3]))

        let ev = layout.eventSaveCommon
        let specialType = Int(save[save.startIndex + ev])
        let weeklyType = Int(save[save.startIndex + ev + 2])
        var dates: [UInt16] = []
        for i in 0 ..< 8 { dates.append(be16(save, ev + 4 + i * 2)) }
        let eventYear = Int(Int16(bitPattern: be16(save, layout.eventYear)))
        let townDayRaw = Int(save[save.startIndex + layout.townDay])
        let townDay = (1...31).contains(townDayRaw) ? townDayRaw : nil

        var special: ACTownSave.SpecialVisit? = nil
        if let kind = EventType.visitorKind(specialType),
           let rolledOn = ACMonthDay(raw: dates[3]),
           let start = ACMonthDay(raw: dates[4]),
           let end = ACMonthDay(raw: dates[5]) {
            let startHour = Int(dates[7] & 0xFF)
            special = ACTownSave.SpecialVisit(kind: kind,
                                              eventType: specialType,
                                              rolledOn: rolledOn,
                                              start: start,
                                              end: end,
                                              startHour: (0...23).contains(startHour) ? startHour : 6,
                                              endHour: Hours.endHour(for: kind))
        }
        var weekly: ACTownSave.WeeklyVisit? = nil
        if let date = ACMonthDay(raw: dates[6]) {
            weekly = ACTownSave.WeeklyVisit(eventType: weeklyType, date: date)
        }

        var region: ACRegionInfo? = nil
        if let block = layout.regionBlock {
            guard let info = ACRegionInfo(save: save, block: block, mainTownName: townName) else { return nil }
            region = info
        }

        return ACTownSave(townName: townName,
                          townID: townID,
                          savedAt: savedAt,
                          eventYear: eventYear,
                          today: ACMonthDay(raw: dates[0]),
                          townDay: townDay,
                          birthday: birthday,
                          special: special,
                          weekly: weekly,
                          copyIndex: copyIndex,
                          region: region)
    }

    /// The game's font uses ASCII codes for letters, digits and the space;
    /// anything else (its own symbols) shows as "?".
    static func decodeName(_ bytes: Data) -> String {
        var out = ""
        for b in bytes {
            switch b {
            case 0x30...0x39, 0x41...0x5A, 0x61...0x7A, 0x20: out.append(Character(UnicodeScalar(b)))
            default: out.append("?")
            }
        }
        return out.trimmingCharacters(in: .whitespaces)
    }

    /// `mFRm_ReturnCheckSum`: the u16 big-endian sum over the copy, 0 when good.
    static func flatSum(_ data: Data) -> UInt16 {
        var sum: UInt16 = 0
        data.withUnsafeBytes { raw in
            let n = raw.count / 2
            for i in 0 ..< n {
                sum &+= UInt16(raw[2 * i]) << 8 | UInt16(raw[2 * i + 1])
            }
        }
        return sum
    }

    static func be16(_ data: Data, _ offset: Int) -> UInt16 {
        let i = data.startIndex + offset
        return UInt16(data[i]) << 8 | UInt16(data[i + 1])
    }

    static func be32(_ data: Data, _ offset: Int) -> UInt32 {
        let i = data.startIndex + offset
        return UInt32(data[i]) << 24 | UInt32(data[i + 1]) << 16 | UInt32(data[i + 2]) << 8 | UInt32(data[i + 3])
    }

    // MARK: Wording

    /// "Town Senada, saved Oct 17 at 21:29: Crazy Redd on Tue, Oct 20, 18:00 until 18:00 the next day."
    /// A region reads "Town Testton of the region Lakeland, saved …" (or
    /// "of a region of five towns" when nobody named it), and a visitor
    /// whose town the save gives "Crazy Redd in Maplebay on …".
    static func summary(of save: ACTownSave, calendar: Calendar = .current) -> String {
        var text = "Town \(save.townName.isEmpty ? "(unnamed)" : save.townName)"
        if let region = save.region {
            text += region.isNamed ? " of the region \(region.name)" : " of a region of five towns"
        }
        var saved = save.savedAt
        saved.calendar = calendar
        if let date = saved.date {
            let formatter = DateFormatter()
            formatter.calendar = calendar
            formatter.timeZone = calendar.timeZone
            formatter.setLocalizedDateFormatFromTemplate("MMMd HH:mm")
            text += ", saved \(formatter.string(from: date))"
        }
        let visits = save.visits(calendar: calendar)
        if visits.isEmpty {
            text += ": no visitor is rolled yet."
            return text
        }
        let formatter = DateFormatter()
        formatter.calendar = calendar
        formatter.timeZone = calendar.timeZone
        formatter.setLocalizedDateFormatFromTemplate("EEEMMMd")
        let parts = visits.map { visit -> String in
            let occurrence = ACEventOccurrence(kind: visit.kind, day: visit.day, startHour: visit.startHour, endHour: visit.endHour, isSeasonStart: false, seasonEnd: nil)
            let hours = occurrence.hoursText.map { ", \($0)" } ?? ""
            let town = visit.town.map { " in \($0)" } ?? ""
            return "\(visit.kind.displayName)\(town) on \(formatter.string(from: visit.day))\(hours)"
        }
        return text + ": " + parts.joined(separator: "; ") + "."
    }
}
