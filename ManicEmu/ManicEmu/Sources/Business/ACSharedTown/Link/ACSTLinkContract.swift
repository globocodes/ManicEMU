//
//  ACSTLinkContract.swift
//  ManicEmu
//
//  Manic MP: Animal Crossing shared town, the link contract (BP-ST-I0/I3).
//
//  The numbers are copied from the `## Constants` table of
//  better-games docs/ac-shared-town-contract.md, which a test there holds
//  equal to games/GAFE01/shared_town/st_link.h. Change a number there first.
//
//  Foundation only: this file is also compiled on Linux by Tests/ACSTLinkCore.
//

import Foundation

enum ACSTLink {
    static let linkVersion: UInt32 = 1              // ST_LINK_VERSION

    // Where the app finds the link: osAppNMIBuffer, words 0 and 1.
    static let nmiBufferAddress: UInt32 = 0x80206F60 // ST_NMI_BUFFER_ADDR (GAFE01 rev 0)
    static let nmiMagic: UInt32 = 0x41435354         // ST_NMI_MAGIC 'ACST'

    static let memBase: UInt32 = 0x80000000          // ST_MEM_BASE
    static let memEnd: UInt32 = 0x81800000           // ST_MEM_END

    static let ringSize: UInt32 = 0x4000             // ST_RING_SIZE
    static let ringMask: UInt32 = 0x3FFF             // ST_RING_MASK

    static let blockMagic: UInt32 = 0x53544C4B       // ST_BLOCK_MAGIC 'STLK'
    static let blockSize: UInt32 = 0x60              // ST_BLOCK_SIZE
    static let blockOutOffset: UInt32 = 0x30         // ST_BLOCK_OUT_OFFSET
    static let blockInOffset: UInt32 = 0x40          // ST_BLOCK_IN_OFFSET

    // st_link_block_t word offsets (the page's "The link block" table).
    static let offBuildStamp: UInt32 = 0x0C
    static let offEpoch: UInt32 = 0x10
    static let offFrame: UInt32 = 0x14
    static let offGameState: UInt32 = 0x18
    static let offGameSession: UInt32 = 0x1C
    static let offAppState: UInt32 = 0x20
    static let offAppRole: UInt32 = 0x24
    static let offAppSession: UInt32 = 0x28

    // st_ring_t word offsets.
    static let ringOffData: UInt32 = 0x0
    static let ringOffSize: UInt32 = 0x4
    static let ringOffWrite: UInt32 = 0x8
    static let ringOffRead: UInt32 = 0xC

    static let gameReady: UInt32 = 0x00000001        // ST_GAME_READY

    static let appAbsent: UInt32 = 0                 // ST_APP_ABSENT
    static let appAttached: UInt32 = 1               // ST_APP_ATTACHED
    static let appConnected: UInt32 = 2              // ST_APP_CONNECTED

    static let roleNone: UInt32 = 0                  // ST_ROLE_NONE
    static let roleKeeper: UInt32 = 1                // ST_ROLE_KEEPER
    static let roleJoiner: UInt32 = 2                // ST_ROLE_JOINER

    // Messages. The pipe never reads one; only the echo proof (ACSTEchoProof)
    // frames and checks them.
    static let msgHeaderSize = 8                     // ST_MSG_HEADER_SIZE
    static let msgMaxPayload = 0x400                 // ST_MSG_MAX_PAYLOAD
    static let msgEcho: UInt8 = 0x03                 // ST_MSG_ECHO
    static let msgEchoReply: UInt8 = 0x04            // ST_MSG_ECHO_REPLY

    /// The disc the contract's addresses belong to, as it sits at 0x80000000.
    static let discID = "GAFE01"

    /// The Bonjour type of the device-to-device link (Info.plist NSBonjourServices).
    static let bonjourType = "_acsharedtown._tcp"
}

// MARK: - Big-endian words

extension Data {
    /// The big-endian 32-bit word at a byte offset of this value.
    func acstWord(_ offset: Int) -> UInt32 {
        let i = startIndex + offset
        return UInt32(self[i]) << 24 | UInt32(self[i + 1]) << 16 | UInt32(self[i + 2]) << 8 | UInt32(self[i + 3])
    }

    static func acstWord(_ value: UInt32) -> Data {
        Data([UInt8(truncatingIfNeeded: value >> 24), UInt8(truncatingIfNeeded: value >> 16),
              UInt8(truncatingIfNeeded: value >> 8), UInt8(truncatingIfNeeded: value)])
    }
}

func acstHex(_ value: UInt32) -> String {
    "0x" + String(value, radix: 16, uppercase: true)
}
