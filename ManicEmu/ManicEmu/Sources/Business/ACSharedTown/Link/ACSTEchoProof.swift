//
//  ACSTEchoProof.swift
//  ManicEmu
//
//  Manic MP: Animal Crossing shared town, the pipe proof (BP-ST-I3).
//
//  The game of the link core recipe (BP-ST-I2) answers an ECHO and sends
//  nothing by itself, so two pipes alone carry no bytes. For the proof one
//  device at a time drives: it puts ECHO messages holding a counter on the
//  peer link in place of its own game's output, the peer's game answers each
//  one, and the answers come back through this device's pipe into this game's
//  `in` ring, where the game reads them as messages it skips. The driver
//  checks every answer byte for byte and in sequence, and that this game
//  consumed them all. Then the other device drives.
//
//  This is the one place in the app that frames a message. It is test
//  scaffolding: the pipe itself never does, and a link that carries no proof
//  has no ACSTEchoProof. BP-ST-I11 switches it off (ACSTLinkPipe.echoProofKey).
//
//  Foundation only; called from the emulator thread.
//

import Foundation

final class ACSTEchoProof {
    /// Frames without an answer or a send before the proof fails.
    static let stallFrames = 600

    let count: Int
    let payloadSize: Int
    let window: Int
    private let nonce: UInt32

    /// Called once, on the emulator thread: passed, and one line for the log.
    var onFinish: ((Bool, String) -> Void)?

    private var opened = false
    private var finished = false
    private var startFrame = 0
    private var sent = 0
    private var verified = 0
    private var sentFrames: [Int] = []
    private var pending = Data()
    private var lastProgress = 0
    private var roundTripSum = 0
    private var roundTripMax = 0
    private var gameBytes = 0

    init(count: Int = 600, payloadSize: Int = 8, window: Int = 8, nonce: UInt32 = UInt32.random(in: 1...UInt32.max)) {
        precondition(count > 0 && window > 0 && payloadSize >= 8 && payloadSize <= ACSTLink.msgMaxPayload)
        self.count = count
        self.payloadSize = payloadSize
        self.window = window
        self.nonce = nonce
    }

    private var messageSize: Int { ACSTLink.msgHeaderSize + payloadSize }

    /// Message `n` of the session: the 8-byte header, then this run's nonce,
    /// the counter, and filler.
    func message(_ n: Int, type: UInt8) -> Data {
        var data = Data(capacity: messageSize)
        data.append(type)
        data.append(0)                                   // flags
        data.append(UInt8(truncatingIfNeeded: payloadSize >> 8))
        data.append(UInt8(truncatingIfNeeded: payloadSize))
        data.append(Data.acstWord(UInt32(n)))            // seq, from 0 in each session
        data.append(Data.acstWord(nonce))
        data.append(Data.acstWord(UInt32(n)))            // the counter
        for i in 8..<payloadSize {
            data.append(UInt8(truncatingIfNeeded: n &* 31 &+ i &* 7))
        }
        return data
    }

    func sessionOpened(frame: Int) {
        opened = true
        startFrame = frame
        lastProgress = frame
    }

    /// The game's own output while this side drives. None is expected from the
    /// link core alone; it is counted, and kept off the link.
    func gameProduced(_ bytes: Int) {
        gameBytes += bytes
    }

    /// Once per frame of an open session, before the rings are copied.
    func frame(stream: ACSTLinkStream, inWrite: UInt32, inRead: UInt32, frame: Int) {
        guard opened, !finished else { return }
        while sent < count, sent - verified < window, stream.outboundRoom >= messageSize {
            stream.appendOutbound(message(sent, type: ACSTLink.msgEcho))
            sentFrames.append(frame)
            sent += 1
            lastProgress = frame
        }
        if verified == count {
            // Every answer was put in this game's `in` ring; the game has read
            // them all when its count meets ours.
            let total = UInt32(count * messageSize)
            if inWrite == total, inRead == total {
                let average = Double(roundTripSum) / Double(count)
                finish(true, "PASS: \(count) echoes of \(payloadSize) bytes answered by the peer's game, in sequence and byte for byte; this game read all \(total) bytes of the answers; round trip \(String(format: "%.1f", average)) frames on average, \(roundTripMax) at most; \(frame - startFrame) frames"
                       + (gameBytes > 0 ? "; this game produced \(gameBytes) bytes of its own, kept off the link" : ""))
                return
            }
        }
        if frame - lastProgress > Self.stallFrames {
            finish(false, "FAIL: no progress in \(Self.stallFrames) frames: \(sent) echoes sent, \(verified) answered, this game's in ring at write \(acstHex(inWrite)) read \(acstHex(inRead)). Is dual core off on both devices, and is the other game at the title or in the town?")
        }
    }

    /// Bytes from the peer, on their way into the `in` ring.
    func observe(_ bytes: Data, frame: Int) {
        guard opened, !finished else { return }
        pending.append(bytes)
        while pending.count >= messageSize {
            let got = Data(pending.prefix(messageSize))
            pending = Data(pending.dropFirst(messageSize))
            guard verified < sent else {
                finish(false, "FAIL: an answer nobody asked for after \(verified): \(Self.hex(got.prefix(16)))")
                return
            }
            let expected = message(verified, type: ACSTLink.msgEchoReply)
            guard got == expected else {
                finish(false, "FAIL: answer \(verified) differs: got \(Self.hex(got.prefix(16))), expected \(Self.hex(expected.prefix(16)))")
                return
            }
            let trip = frame - sentFrames[verified]
            roundTripSum += trip
            roundTripMax = max(roundTripMax, trip)
            verified += 1
            lastProgress = frame
        }
    }

    private func finish(_ passed: Bool, _ line: String) {
        finished = true
        onFinish?(passed, line)
    }

    private static func hex(_ data: Data) -> String {
        data.map { String(format: "%02X", $0) }.joined()
    }
}
