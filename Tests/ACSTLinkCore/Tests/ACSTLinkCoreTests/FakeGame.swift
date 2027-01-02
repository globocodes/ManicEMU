import Foundation
@testable import ACSTLinkCore

/// The game's side of the link contract, over 24 MB of big-endian memory: what
/// the link core recipe (better-games shared_link, BP-ST-I2) does at a start
/// and at each pump. Written from docs/ac-shared-town-contract.md.
final class FakeGame: ACSTGameMemory {
    static let size = 0x1800000

    var ram = [UInt8](repeating: 0, count: FakeGame.size)
    let block: UInt32
    var outData: UInt32 { block + 0x60 }
    var inData: UInt32 { block + 0x60 + 0x4000 }

    /// Every write the app made: address and length.
    var writes: [(address: UInt32, length: Int)] = []
    var readable = true

    private(set) var rx: UInt32 = 0
    private(set) var tx: UInt32 = 0
    private(set) var fault = false
    private(set) var echoes = 0
    private(set) var skipped: [UInt8] = []

    init(block: UInt32 = 0x813AEA68) {
        self.block = block
    }

    // MARK: ACSTGameMemory

    func read(_ address: UInt32, length: Int) -> Data? {
        guard readable, length > 0, address >= 0x80000000 else { return nil }
        let at = Int(address - 0x80000000)
        guard at + length <= FakeGame.size else { return nil }
        return Data(ram[at..<at + length])
    }

    func write(_ address: UInt32, data: Data) -> Bool {
        guard readable, !data.isEmpty, address >= 0x80000000 else { return false }
        let at = Int(address - 0x80000000)
        guard at + data.count <= FakeGame.size else { return false }
        ram.replaceSubrange(at..<at + data.count, with: data)
        writes.append((address, data.count))
        return true
    }

    func source(_ address: UInt32, length: Int) -> String? {
        read(address, length: length) == nil ? nil : "system RAM"
    }

    // MARK: Words

    func word(_ address: UInt32) -> UInt32 {
        let at = Int(address - 0x80000000)
        return UInt32(ram[at]) << 24 | UInt32(ram[at + 1]) << 16 | UInt32(ram[at + 2]) << 8 | UInt32(ram[at + 3])
    }

    func setWord(_ address: UInt32, _ value: UInt32) {
        let at = Int(address - 0x80000000)
        ram[at] = UInt8(truncatingIfNeeded: value >> 24)
        ram[at + 1] = UInt8(truncatingIfNeeded: value >> 16)
        ram[at + 2] = UInt8(truncatingIfNeeded: value >> 8)
        ram[at + 3] = UInt8(truncatingIfNeeded: value)
    }

    func blockWord(_ offset: UInt32) -> UInt32 { word(block + offset) }

    // MARK: The game

    func insertDisc(_ id: String = "GAFE01") {
        ram.replaceSubrange(0..<6, with: Array(id.utf8))
    }

    /// `foresta.rel` start: magic word cleared, block filled, address, magic last.
    func start(epoch: UInt32, stamp: UInt32 = 0x4B1A8A2D) {
        setWord(0x80206F60, 0)
        for i in 0..<UInt32(0x60 / 4) { setWord(block + i * 4, 0) }
        setWord(block + 0x00, 0x53544C4B)
        setWord(block + 0x04, 1)
        setWord(block + 0x08, 0x60)
        setWord(block + 0x0C, stamp)
        setWord(block + 0x10, epoch)
        setWord(block + 0x18, 1)
        setWord(block + 0x30, outData)
        setWord(block + 0x34, 0x4000)
        setWord(block + 0x40, inData)
        setWord(block + 0x44, 0x4000)
        setWord(0x80206F64, block)
        setWord(0x80206F60, 0x41435354)
        rx = 0
        tx = 0
        fault = false
    }

    private func ringByte(_ data: UInt32, _ count: UInt32) -> UInt8 {
        ram[Int(data - 0x80000000) + Int(count & 0x3FFF)]
    }

    private func setRingByte(_ data: UInt32, _ count: UInt32, _ value: UInt8) {
        ram[Int(data - 0x80000000) + Int(count & 0x3FFF)] = value
    }

    /// The last call of `Game_play_move`.
    func pump() {
        setWord(block + 0x14, blockWord(0x14) &+ 1)
        let appSession = blockWord(0x28)
        if appSession != blockWord(0x1C) {
            for offset in [UInt32(0x38), 0x3C, 0x48, 0x4C] { setWord(block + offset, 0) }
            rx = 0
            tx = 0
            fault = false
            setWord(block + 0x1C, appSession)
        }
        guard blockWord(0x20) == 2, !fault else { return }
        while true {
            let inWrite = blockWord(0x48), inRead = blockWord(0x4C)
            let used = inWrite &- inRead
            let outUsed = blockWord(0x38) &- blockWord(0x3C)
            guard used <= 0x4000, outUsed <= 0x4000 else { fault = true; return }
            guard used >= 8 else { return }
            let type = ringByte(inData, inRead)
            let flags = ringByte(inData, inRead &+ 1)
            let length = UInt32(ringByte(inData, inRead &+ 2)) << 8 | UInt32(ringByte(inData, inRead &+ 3))
            var seq: UInt32 = 0
            for i in 4..<8 { seq = seq << 8 | UInt32(ringByte(inData, inRead &+ UInt32(i))) }
            guard flags == 0, length <= 0x400 else { fault = true; return }
            guard used >= 8 + length else { return }
            guard seq == rx else { fault = true; return }
            if type == 0x03 {
                guard 0x4000 - outUsed >= 8 + length else { return }   // the echo stays in `in`
                let outWrite = blockWord(0x38)
                var reply: [UInt8] = [0x04, 0, UInt8(length >> 8), UInt8(length & 0xFF),
                                      UInt8(truncatingIfNeeded: tx >> 24), UInt8(truncatingIfNeeded: tx >> 16),
                                      UInt8(truncatingIfNeeded: tx >> 8), UInt8(truncatingIfNeeded: tx)]
                for i in 0..<length { reply.append(ringByte(inData, inRead &+ 8 &+ i)) }
                for (i, byte) in reply.enumerated() { setRingByte(outData, outWrite &+ UInt32(i), byte) }
                setWord(block + 0x38, outWrite &+ UInt32(reply.count))   // the commit, last
                tx &+= 1
                echoes += 1
            } else {
                skipped.append(type)
            }
            setWord(block + 0x4C, inRead &+ 8 &+ length)
            rx &+= 1
        }
    }
}

/// One device: a game, the pipe over it, and what the pipe logged.
final class Device {
    let game = FakeGame()
    let pipe: ACSTLinkPipeCore
    var log: [String] = []
    var events: [ACSTLinkPipeCore.Event] = []

    init() {
        var sink: ((String) -> Void)?
        pipe = ACSTLinkPipeCore(memory: game, log: { sink?($0) })
        sink = { [unowned self] in self.log.append($0) }
        pipe.onEvent = { [unowned self] in self.events.append($0) }
    }

    /// One emulated frame: the game runs, then the frame callback.
    func frame(pump: Bool = true) {
        if pump { game.pump() }
        pipe.frame()
    }

    func bootIntoPlay(epoch: UInt32 = 0x1234) {
        game.insertDisc()
        game.start(epoch: epoch)
        for _ in 0..<4 { frame() }
    }
}

/// A TCP connection between two streams: bytes arrive in order, in pieces of
/// any size, and the reader stops while the other side's queue is full.
final class Wire {
    let a: ACSTLinkStream
    let b: ACSTLinkStream
    private var toB = Data()
    private var toA = Data()
    private var seed: UInt64
    var carried = 0

    init(_ a: ACSTLinkStream, _ b: ACSTLinkStream, seed: UInt64 = 1) {
        self.a = a
        self.b = b
        self.seed = seed
    }

    private func next(_ bound: Int) -> Int {
        seed = seed &* 6364136223846793005 &+ 1442695040888963407
        return Int((seed >> 33) % UInt64(bound))
    }

    private func deliver(_ queue: inout Data, to stream: ACSTLinkStream) {
        while !queue.isEmpty, stream.inboundCount < ACSTLinkStream.inboundHighWater {
            let n = min(queue.count, 1 + next(1500))
            stream.offerInbound(Data(queue.prefix(n)))
            queue = Data(queue.dropFirst(n))
            carried += n
            if next(4) == 0 { break }   // the rest comes in a later frame
        }
    }

    func tick() {
        toB.append(a.takeOutbound())
        toA.append(b.takeOutbound())
        deliver(&toB, to: b)
        deliver(&toA, to: a)
    }
}
