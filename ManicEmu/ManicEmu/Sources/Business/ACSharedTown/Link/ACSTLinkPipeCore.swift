//
//  ACSTLinkPipeCore.swift
//  ManicEmu
//
//  Manic MP: Animal Crossing shared town, the app's side of the link (BP-ST-I3).
//
//  The app is a pipe. Once per emulated frame it finds the game's link block
//  through osAppNMIBuffer, keeps the block's app words, and copies bytes
//  between the two rings in game memory and one peer link. It never reads a
//  message. The rules are those of better-games
//  docs/ac-shared-town-contract.md ("Finding the link", "The ring",
//  "Sessions").
//
//  Foundation only, no UIKit and no Network: Tests/ACSTLinkCore compiles this
//  file on Linux and plays it against a model of the game.
//

import Foundation

/// The running game's memory, by GameCube address. Every call comes from the
/// emulator thread inside the frame callback, the only moment the game is not
/// mid-write (Dolphin with dual core off).
protocol ACSTGameMemory: AnyObject {
    /// `length` bytes as they sit in the game, or nil; never a short read.
    func read(_ address: UInt32, length: Int) -> Data?
    /// false when nothing was written.
    func write(_ address: UInt32, data: Data) -> Bool
    /// Where a read would be served from, for the log.
    func source(_ address: UInt32, length: Int) -> String?
}

// MARK: - One peer link's bytes

/// The two byte queues of one peer link, between the emulator thread (the
/// rings) and the network queue (the socket). A new peer link is a new stream:
/// bytes of an old link can never reach a new session.
final class ACSTLinkStream {
    /// The network stops reading the socket while this many bytes wait for the `in` ring.
    static let inboundHighWater = 0x10000
    /// The pipe leaves bytes in the `out` ring while this many wait for the socket.
    static let outboundCapacity = 0x40000

    let id: Int
    /// ST_ROLE_* for the block's `app_role`.
    let role: UInt32
    let peerName: String
    let peerBuildStamp: UInt32
    /// Set only on the side that drives an echo proof over this link.
    let proof: ACSTEchoProof?

    /// Set by the owner of the socket before the stream reaches the pipe; called
    /// from the emulator thread, outside the stream's lock.
    var outboundReady: (() -> Void)?
    var inboundTaken: (() -> Void)?
    var closed: ((String) -> Void)?

    private let lock = NSLock()
    private var inbound = Data()
    private var outbound = Data()
    private var reason: String?

    init(id: Int, role: UInt32, peerName: String, peerBuildStamp: UInt32, proof: ACSTEchoProof?) {
        self.id = id
        self.role = role
        self.peerName = peerName
        self.peerBuildStamp = peerBuildStamp
        self.proof = proof
    }

    var isClosed: Bool {
        lock.lock(); defer { lock.unlock() }
        return reason != nil
    }

    var closeReason: String? {
        lock.lock(); defer { lock.unlock() }
        return reason
    }

    /// Either side ends the link. The first reason is kept.
    func close(_ why: String) {
        lock.lock()
        let first = reason == nil
        if first {
            reason = why
            inbound = Data()
            outbound = Data()
        }
        lock.unlock()
        if first { closed?(why) }
    }

    // Network side.

    /// Bytes from the peer. Returns how many now wait for the ring.
    @discardableResult
    func offerInbound(_ data: Data) -> Int {
        lock.lock(); defer { lock.unlock() }
        guard reason == nil else { return 0 }
        inbound.append(data)
        return inbound.count
    }

    var inboundCount: Int {
        lock.lock(); defer { lock.unlock() }
        return inbound.count
    }

    /// Everything waiting for the socket.
    func takeOutbound() -> Data {
        lock.lock(); defer { lock.unlock() }
        let data = outbound
        outbound = Data()
        return data
    }

    // Pipe side.

    func takeInbound(max: Int) -> Data {
        lock.lock()
        let n = Swift.min(max, inbound.count)
        guard n > 0 else { lock.unlock(); return Data() }
        let data = Data(inbound.prefix(n))
        inbound = Data(inbound.dropFirst(n))
        lock.unlock()
        inboundTaken?()
        return data
    }

    var outboundRoom: Int {
        lock.lock(); defer { lock.unlock() }
        return reason == nil ? Swift.max(0, Self.outboundCapacity - outbound.count) : 0
    }

    func appendOutbound(_ data: Data) {
        lock.lock()
        let open = reason == nil
        if open { outbound.append(data) }
        lock.unlock()
        if open { outboundReady?() }
    }
}

// MARK: - The pipe

final class ACSTLinkPipeCore {
    enum Event {
        /// The block was found and its frame word moves.
        case attached(buildStamp: UInt32, epoch: UInt32)
        /// The game restarted or its memory went away; the peer link was closed.
        case detached(reason: String)
        /// The disc is not the one the contract's addresses belong to. Final.
        case otherDisc(String)
        /// No disc id appeared in main memory. Final.
        case noDisc
    }

    private enum Phase {
        case idle                 // no session wanted, none pending
        case awaiting(UInt32)     // app_session stored; neither ring is touched
        case open                 // the game took the session; bytes are copied
    }

    private struct Attachment {
        let block: UInt32
        let epoch: UInt32
        let outData: UInt32
        let inData: UInt32
        var lastFrame: UInt32
    }

    /// Frames without a disc id before the pipe gives up on this game.
    static let discWaitFrames = 3600
    /// Frames another disc's id must stand before the pipe gives up on this game.
    static let otherDiscFrames = 120

    /// Called on the emulator thread.
    var onEvent: ((Event) -> Void)?

    private let memory: ACSTGameMemory
    private let log: (String) -> Void

    private let desiredLock = NSLock()
    private var desired: ACSTLinkStream?

    private let frameLock = NSLock()
    private var finished = false
    private var frames = 0
    private var discChecked = false
    private var discWait = 0
    private var otherDisc: (id: String, frames: Int)?
    private var candidate: (block: UInt32, epoch: UInt32, frame: UInt32)?
    private var attachment: Attachment?
    private var bound: ACSTLinkStream?
    private var phase = Phase.idle
    private var awaitingFrames = 0
    private var sessionOut = 0
    private var sessionIn = 0
    private var sessionFrames = 0

    init(memory: ACSTGameMemory, log: @escaping (String) -> Void) {
        self.memory = memory
        self.log = log
    }

    /// The peer link to carry, or nil. Any thread. The pipe starts or ends the
    /// game's session at its next frame.
    func setStream(_ stream: ACSTLinkStream?) {
        desiredLock.lock()
        desired = stream
        desiredLock.unlock()
    }

    /// True once the pipe has nothing more to do for this game (another disc).
    var isFinished: Bool {
        frameLock.lock(); defer { frameLock.unlock() }
        return finished
    }

    var isAttached: Bool {
        frameLock.lock(); defer { frameLock.unlock() }
        return attachment != nil
    }

    /// The game ended. Nothing is written: its memory is going away.
    func stop() {
        frameLock.lock(); defer { frameLock.unlock() }
        finished = true
        endSession()
        bound?.close("the game ended")
        bound = nil
        attachment = nil
    }

    /// Once per emulated frame, on the emulator thread.
    func frame() {
        frameLock.lock(); defer { frameLock.unlock() }
        guard !finished else { return }
        frames += 1
        if !discChecked {
            guard checkDisc() else { return }
        }
        guard let nmi = memory.read(ACSTLink.nmiBufferAddress, length: 8) else {
            if attachment != nil { lose("main memory is no longer readable") }
            return
        }
        let magic = nmi.acstWord(0)
        let block = nmi.acstWord(4)
        if let a = attachment {
            step(a, magic: magic, block: block)
        } else {
            search(magic: magic, block: block)
        }
    }

    // MARK: Finding the link

    private func checkDisc() -> Bool {
        let id = memory.read(ACSTLink.memBase, length: 6)
        guard let id, id.contains(where: { $0 != 0 }) else {
            discWait += 1
            if discWait >= Self.discWaitFrames {
                finished = true
                onEvent?(.noDisc)
            }
            return false
        }
        let text = String(decoding: id.map { (0x20...0x7E).contains($0) ? $0 : UInt8(ascii: "?") }, as: UTF8.self)
        guard text == ACSTLink.discID else {
            if otherDisc?.id == text {
                otherDisc?.frames += 1
            } else {
                otherDisc = (text, 1)
            }
            if let other = otherDisc, other.frames >= Self.otherDiscFrames {
                finished = true
                onEvent?(.otherDisc(text))
            }
            return false
        }
        discChecked = true
        let source = memory.source(ACSTLink.nmiBufferAddress, length: 64) ?? "nothing"
        log("disc \(text) after \(frames) frames; memory source for main memory: \(source) (asked for osAppNMIBuffer at \(acstHex(ACSTLink.nmiBufferAddress)))")
        return true
    }

    private func blockAddressValid(_ address: UInt32) -> Bool {
        address & 3 == 0 && address >= ACSTLink.memBase && address <= ACSTLink.memEnd - ACSTLink.blockSize
    }

    private func blockShapeValid(_ b: Data) -> Bool {
        guard b.acstWord(0x00) == ACSTLink.blockMagic,
              b.acstWord(0x04) == ACSTLink.linkVersion,
              b.acstWord(0x08) == ACSTLink.blockSize else { return false }
        for ring in [ACSTLink.blockOutOffset, ACSTLink.blockInOffset] {
            let data = b.acstWord(Int(ring + ACSTLink.ringOffData))
            guard b.acstWord(Int(ring + ACSTLink.ringOffSize)) == ACSTLink.ringSize,
                  data >= ACSTLink.memBase, data <= ACSTLink.memEnd - ACSTLink.ringSize else { return false }
        }
        return true
    }

    private func search(magic: UInt32, block: UInt32) {
        guard magic == ACSTLink.nmiMagic, blockAddressValid(block),
              let b = memory.read(block, length: Int(ACSTLink.blockSize)), blockShapeValid(b) else {
            candidate = nil
            return
        }
        let epoch = b.acstWord(Int(ACSTLink.offEpoch))
        let frame = b.acstWord(Int(ACSTLink.offFrame))
        // A block whose frame word stands still is stale (the words a hot
        // reset put back, or a scene that does not pump): never written to.
        guard let c = candidate, c.block == block, c.epoch == epoch else {
            candidate = (block, epoch, frame)
            return
        }
        guard c.frame != frame else { return }
        attach(block: block, b)
    }

    private func attach(block: UInt32, _ b: Data) {
        guard put(block + ACSTLink.offAppState, ACSTLink.appAttached),
              put(block + ACSTLink.offAppRole, ACSTLink.roleNone) else {
            log("the link block at \(acstHex(block)) refused a write; not attached")
            candidate = nil
            return
        }
        let epoch = b.acstWord(Int(ACSTLink.offEpoch))
        let stamp = b.acstWord(Int(ACSTLink.offBuildStamp))
        let outData = b.acstWord(Int(ACSTLink.blockOutOffset + ACSTLink.ringOffData))
        let inData = b.acstWord(Int(ACSTLink.blockInOffset + ACSTLink.ringOffData))
        attachment = Attachment(block: block, epoch: epoch, outData: outData, inData: inData,
                                lastFrame: b.acstWord(Int(ACSTLink.offFrame)))
        candidate = nil
        bound = nil
        let gameSession = b.acstWord(Int(ACSTLink.offGameSession))
        let appSession = b.acstWord(Int(ACSTLink.offAppSession))
        phase = gameSession == appSession ? .idle : .awaiting(appSession)
        awaitingFrames = 0
        let source = memory.source(block, length: Int(ACSTLink.blockSize)) ?? "nothing"
        log("attached: link block at \(acstHex(block)) (memory source: \(source)), build stamp \(acstHex(stamp)), epoch \(acstHex(epoch)), game state \(acstHex(b.acstWord(Int(ACSTLink.offGameState)))), rings out \(acstHex(outData)) in \(acstHex(inData))")
        onEvent?(.attached(buildStamp: stamp, epoch: epoch))
    }

    private func lose(_ reason: String) {
        log("detached: \(reason)")
        endSession()
        bound?.close(reason)
        bound = nil
        attachment = nil
        candidate = nil
        phase = .idle
        onEvent?(.detached(reason: reason))
    }

    // MARK: Each frame while attached

    private func step(_ a: Attachment, magic: UInt32, block: UInt32) {
        guard magic == ACSTLink.nmiMagic, block == a.block else {
            lose("the game restarted (osAppNMIBuffer words are now \(acstHex(magic)) \(acstHex(block)))")
            return
        }
        guard let b = memory.read(a.block, length: Int(ACSTLink.blockSize)), blockShapeValid(b) else {
            lose("the link block is no longer a link block")
            return
        }
        guard b.acstWord(Int(ACSTLink.offEpoch)) == a.epoch,
              b.acstWord(Int(ACSTLink.blockOutOffset + ACSTLink.ringOffData)) == a.outData,
              b.acstWord(Int(ACSTLink.blockInOffset + ACSTLink.ringOffData)) == a.inData else {
            lose("the game restarted (epoch is now \(acstHex(b.acstWord(Int(ACSTLink.offEpoch)))))")
            return
        }
        // No pump since the last frame: the game is in a scene that does not
        // pump, or between two of its own frames. Nothing is written.
        let frame = b.acstWord(Int(ACSTLink.offFrame))
        guard frame != a.lastFrame else { return }
        attachment?.lastFrame = frame

        desiredLock.lock()
        var want = desired
        desiredLock.unlock()
        if want?.isClosed == true { want = nil }

        if want !== bound {
            // A session starts or ends the same way: state and role, then a
            // new app_session, stored last. Neither ring is touched until the
            // game has copied it to game_session.
            endSession()
            bound = want
            var session = b.acstWord(Int(ACSTLink.offAppSession)) &+ 1
            if session == 0 { session = 1 }
            guard put(a.block + ACSTLink.offAppState, want != nil ? ACSTLink.appConnected : ACSTLink.appAttached),
                  put(a.block + ACSTLink.offAppRole, want?.role ?? ACSTLink.roleNone),
                  put(a.block + ACSTLink.offAppSession, session) else {
                lose("the link block refused a write")
                return
            }
            phase = .awaiting(session)
            awaitingFrames = 0
            if let want {
                log("session \(session): peer link \(want.id) to \(want.peerName) is up, role \(want.role), peer build stamp \(acstHex(want.peerBuildStamp)); waiting for the game")
            } else {
                log("session \(session): no peer link; waiting for the game")
            }
            return
        }

        switch phase {
        case .idle:
            break
        case .awaiting(let session):
            guard b.acstWord(Int(ACSTLink.offGameSession)) == session else {
                awaitingFrames += 1
                if awaitingFrames == 600 {
                    log("the game has not taken session \(session) in 600 frames")
                }
                return
            }
            let counts = [ACSTLink.blockOutOffset, ACSTLink.blockInOffset].flatMap { ring in
                [b.acstWord(Int(ring + ACSTLink.ringOffWrite)), b.acstWord(Int(ring + ACSTLink.ringOffRead))]
            }
            log("session \(session): taken by the game after \(awaitingFrames + 1) frames, ring counts \(counts)")
            if let stream = bound {
                phase = .open
                sessionOut = 0
                sessionIn = 0
                sessionFrames = 0
                stream.proof?.sessionOpened(frame: frames)
            } else {
                phase = .idle
            }
        case .open:
            if let stream = bound { copy(a, b, stream) }
        }
    }

    private func endSession() {
        guard case .open = phase, let stream = bound else { return }
        log("peer link \(stream.id) ended\(stream.closeReason.map { " (\($0))" } ?? ""): \(sessionOut) bytes game to peer, \(sessionIn) bytes peer to game, \(sessionFrames) frames")
        phase = .idle
    }

    private func copy(_ a: Attachment, _ b: Data, _ stream: ACSTLinkStream) {
        sessionFrames += 1
        let outWrite = b.acstWord(Int(ACSTLink.blockOutOffset + ACSTLink.ringOffWrite))
        let outRead = b.acstWord(Int(ACSTLink.blockOutOffset + ACSTLink.ringOffRead))
        let inWrite = b.acstWord(Int(ACSTLink.blockInOffset + ACSTLink.ringOffWrite))
        let inRead = b.acstWord(Int(ACSTLink.blockInOffset + ACSTLink.ringOffRead))
        let outUsed = outWrite &- outRead
        let inUsed = inWrite &- inRead
        guard outUsed <= ACSTLink.ringSize, inUsed <= ACSTLink.ringSize else {
            stream.close("ring counts are no ring's: out \(acstHex(outWrite))/\(acstHex(outRead)), in \(acstHex(inWrite))/\(acstHex(inRead))")
            return
        }

        stream.proof?.frame(stream: stream, inWrite: inWrite, inRead: inRead, frame: frames)

        // out: game to peer. The app is the consumer: bytes out, then `read`.
        if outUsed > 0 {
            let drives = stream.proof != nil
            let n = drives ? Int(outUsed) : min(Int(outUsed), stream.outboundRoom)
            if n > 0 {
                guard let bytes = readRing(a.outData, at: outRead, count: n),
                      put(a.block + ACSTLink.blockOutOffset + ACSTLink.ringOffRead, outRead &+ UInt32(n)) else {
                    lose("the out ring could not be read")
                    return
                }
                if let proof = stream.proof {
                    // The driver's echoes are this side's stream; the game's
                    // own bytes cannot share its sequence numbers.
                    proof.gameProduced(n)
                } else {
                    stream.appendOutbound(bytes)
                }
                sessionOut += n
            }
        }

        // in: peer to game. The app is the producer: bytes in, then `write`.
        // What does not fit waits in the stream, and the socket stops reading.
        let free = Int(ACSTLink.ringSize - inUsed)
        if free > 0 {
            let bytes = stream.takeInbound(max: free)
            if !bytes.isEmpty {
                stream.proof?.observe(bytes, frame: frames)
                guard writeRing(a.inData, at: inWrite, bytes),
                      put(a.block + ACSTLink.blockInOffset + ACSTLink.ringOffWrite, inWrite &+ UInt32(bytes.count)) else {
                    lose("the in ring could not be written")
                    return
                }
                sessionIn += bytes.count
            }
        }
    }

    // MARK: Memory

    private func put(_ address: UInt32, _ value: UInt32) -> Bool {
        memory.write(address, data: Data.acstWord(value))
    }

    private func readRing(_ data: UInt32, at count: UInt32, count n: Int) -> Data? {
        let i = Int(count & ACSTLink.ringMask)
        let first = min(n, Int(ACSTLink.ringSize) - i)
        guard var bytes = memory.read(data + UInt32(i), length: first) else { return nil }
        if first < n {
            guard let rest = memory.read(data, length: n - first) else { return nil }
            bytes.append(rest)
        }
        return bytes
    }

    private func writeRing(_ data: UInt32, at count: UInt32, _ bytes: Data) -> Bool {
        let i = Int(count & ACSTLink.ringMask)
        let first = min(bytes.count, Int(ACSTLink.ringSize) - i)
        guard memory.write(data + UInt32(i), data: Data(bytes.prefix(first))) else { return false }
        if first < bytes.count {
            return memory.write(data, data: Data(bytes.dropFirst(first)))
        }
        return true
    }
}
