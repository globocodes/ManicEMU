import XCTest
@testable import ACSTLinkCore

final class PipeTests: XCTestCase {
    private func stream(_ id: Int, role: UInt32, proof: ACSTEchoProof? = nil) -> ACSTLinkStream {
        ACSTLinkStream(id: id, role: role, peerName: "peer", peerBuildStamp: 0x4B1A8A2D, proof: proof)
    }

    // MARK: Finding the link

    func testNothingIsWrittenBeforeTheFrameWordMoves() {
        let d = Device()
        d.game.insertDisc()
        d.game.start(epoch: 7)
        for _ in 0..<50 { d.frame(pump: false) }   // the words a hot reset put back: a block that stands still
        XCTAssertTrue(d.game.writes.isEmpty)
        XCTAssertFalse(d.pipe.isAttached)
        d.frame()
        d.frame()
        XCTAssertTrue(d.pipe.isAttached)
        XCTAssertEqual(d.game.blockWord(0x20), 1)   // ST_APP_ATTACHED
        XCTAssertEqual(d.game.blockWord(0x24), 0)
        XCTAssertTrue(d.log.contains { $0.contains("memory source for main memory: system RAM") })
        XCTAssertTrue(d.log.contains { $0.hasPrefix("attached: link block at 0x813AEA68") && $0.contains("build stamp 0x4B1A8A2D") })
    }

    func testTheMagicMustBeThereAndTheBlockMustBeABlock() {
        let d = Device()
        d.game.insertDisc()
        for _ in 0..<10 { d.frame(pump: false) }
        XCTAssertFalse(d.pipe.isAttached)
        d.game.start(epoch: 7)
        d.game.setWord(d.game.block + 0x34, 0x2000)   // a ring of another size
        for _ in 0..<10 { d.frame() }
        XCTAssertFalse(d.pipe.isAttached)
        XCTAssertTrue(d.game.writes.isEmpty)
        d.game.setWord(d.game.block + 0x34, 0x4000)
        d.game.setWord(0x80206F64, d.game.block + 2)  // not aligned
        for _ in 0..<10 { d.frame() }
        XCTAssertFalse(d.pipe.isAttached)
        XCTAssertTrue(d.game.writes.isEmpty)
    }

    func testAnotherDiscEndsThePipeWithoutAWrite() {
        let d = Device()
        d.game.insertDisc("GZLE01")
        d.game.start(epoch: 7)
        for _ in 0..<(ACSTLinkPipeCore.otherDiscFrames + 5) { d.frame() }
        XCTAssertTrue(d.pipe.isFinished)
        XCTAssertTrue(d.game.writes.isEmpty)
        guard case .otherDisc("GZLE01")? = d.events.last else { return XCTFail("\(d.events)") }
    }

    func testMemoryThatNeverShowsADiscEndsThePipe() {
        let d = Device()
        d.game.readable = false
        for _ in 0..<(ACSTLinkPipeCore.discWaitFrames + 1) { d.frame(pump: false) }
        XCTAssertTrue(d.pipe.isFinished)
    }

    // MARK: Sessions

    func testASessionStoresStateAndRoleThenTheSessionAndLeavesTheRingsAlone() {
        let d = Device()
        d.bootIntoPlay()
        XCTAssertTrue(d.pipe.isAttached)
        let s = stream(1, role: ACSTLink.roleJoiner)
        s.offerInbound(Data([0x03, 0, 0, 0, 0, 0, 0, 0]))   // an echo that arrived before the game took the session
        d.game.writes = []
        d.pipe.setStream(s)
        d.pipe.frame()                 // a frame without a pump: nothing is written
        XCTAssertTrue(d.game.writes.isEmpty)
        d.game.pump()
        d.pipe.frame()
        let b = d.game.block
        XCTAssertEqual(d.game.writes.map { $0.address }, [b + 0x20, b + 0x24, b + 0x28])
        XCTAssertEqual(d.game.blockWord(0x20), 2)
        XCTAssertEqual(d.game.blockWord(0x24), 2)
        XCTAssertEqual(d.game.blockWord(0x28), 1)
        XCTAssertEqual(s.inboundCount, 8)
        d.game.writes = []
        d.frame()                      // the game takes it; the pipe sees that and opens
        XCTAssertTrue(d.game.writes.isEmpty)
        XCTAssertEqual(d.game.blockWord(0x1C), 1)
        d.frame()                      // now the bytes go in
        XCTAssertEqual(s.inboundCount, 0)
        XCTAssertEqual(d.game.blockWord(0x48), 8)
        d.frame()
        d.frame()
        XCTAssertEqual(d.game.echoes, 1)
        XCTAssertEqual(s.takeOutbound(), Data([0x04, 0, 0, 0, 0, 0, 0, 0]))

        // The link closes: state back to attached, role none, a new session.
        s.close("the peer went away")
        d.pipe.setStream(nil)
        d.frame()
        XCTAssertEqual(d.game.blockWord(0x20), 1)
        XCTAssertEqual(d.game.blockWord(0x24), 0)
        XCTAssertEqual(d.game.blockWord(0x28), 2)
        d.frame()
        XCTAssertEqual(d.game.blockWord(0x1C), 2)
        XCTAssertTrue(d.log.contains { $0.hasPrefix("peer link 1 ended (the peer went away): 8 bytes game to peer, 8 bytes peer to game") })
    }

    func testAClosedStreamIsDroppedEvenIfNobodyClearedIt() {
        let d = Device()
        d.bootIntoPlay()
        let s = stream(1, role: ACSTLink.roleKeeper)
        d.pipe.setStream(s)
        for _ in 0..<4 { d.frame() }
        XCTAssertEqual(d.game.blockWord(0x20), 2)
        s.close("socket error")
        d.frame()
        XCTAssertEqual(d.game.blockWord(0x20), 1)
    }

    func testARestartClosesThePeerLinkAndThePipeAttachesAgain() {
        let d = Device()
        d.bootIntoPlay(epoch: 0x1111)
        let s = stream(1, role: ACSTLink.roleKeeper)
        d.pipe.setStream(s)
        for _ in 0..<4 { d.frame() }
        d.game.start(epoch: 0x2222)
        d.game.writes = []
        d.frame()
        XCTAssertTrue(s.isClosed)
        XCTAssertFalse(d.pipe.isAttached)
        XCTAssertTrue(d.game.writes.isEmpty)
        guard case .detached? = d.events.last else { return XCTFail("\(d.events)") }
        d.pipe.setStream(nil)
        d.frame()
        d.frame()
        XCTAssertTrue(d.pipe.isAttached)
        guard case .attached(_, epoch: 0x2222)? = d.events.last else { return XCTFail("\(d.events)") }
    }

    func testCountsThatAreNoRingsCloseTheLink() {
        let d = Device()
        d.bootIntoPlay()
        let s = stream(1, role: ACSTLink.roleKeeper)
        d.pipe.setStream(s)
        for _ in 0..<4 { d.frame() }
        d.game.setWord(d.game.block + 0x38, 0x5000)   // out.write, with out.read 0
        d.game.writes = []
        d.pipe.frame()                                 // no pump: nothing happens
        XCTAssertFalse(s.isClosed)
        d.game.setWord(d.game.block + 0x14, d.game.blockWord(0x14) + 1)
        d.pipe.frame()
        XCTAssertTrue(s.isClosed)
        XCTAssertTrue(d.game.writes.isEmpty)
    }

    // MARK: The pipe proof, two devices

    /// Runs two devices joined by a wire until `done`, at most `frames` frames.
    private func run(_ x: Device, _ y: Device, _ wire: Wire, frames: Int, until done: () -> Bool) {
        var n = 0
        while !done(), n < frames {
            x.frame(pump: n % 7 != 3)    // now and then a frame without a pump
            wire.tick()
            y.frame(pump: n % 5 != 1)
            wire.tick()
            n += 1
        }
    }

    private func proofTurn(driver: Device, passive: Device, id: Int, count: Int, payload: Int, window: Int) -> String? {
        var verdict: (Bool, String)?
        let proof = ACSTEchoProof(count: count, payloadSize: payload, window: window, nonce: UInt32(0xA0000000) + UInt32(id))
        proof.onFinish = { verdict = ($0, $1) }
        let mine = stream(id, role: ACSTLink.roleKeeper, proof: proof)
        let theirs = stream(id, role: ACSTLink.roleJoiner)
        let wire = Wire(mine, theirs, seed: UInt64(id))
        let echoesBefore = passive.game.echoes
        let skippedBefore = driver.game.skipped.count
        driver.pipe.setStream(mine)
        passive.pipe.setStream(theirs)
        run(driver, passive, wire, frames: 200_000) { verdict != nil }
        XCTAssertEqual(verdict?.0, true, verdict?.1 ?? "no verdict")
        XCTAssertEqual(passive.game.echoes - echoesBefore, count)
        // The answers went through the driver's own game as messages it skips.
        XCTAssertEqual(driver.game.skipped.count - skippedBefore, count)
        XCTAssertTrue(driver.game.skipped.allSatisfy { $0 == 0x04 })
        XCTAssertFalse(driver.game.fault)
        XCTAssertFalse(passive.game.fault)
        XCTAssertEqual(wire.carried, 2 * count * (8 + payload))
        // The driver ends the link, as the app does after a turn.
        mine.close("proof turn done")
        theirs.close("the peer closed the link")
        driver.pipe.setStream(nil)
        passive.pipe.setStream(nil)
        for _ in 0..<4 { driver.frame(); passive.frame() }
        XCTAssertEqual(driver.game.blockWord(0x20), 1)
        XCTAssertEqual(passive.game.blockWord(0x20), 1)
        return verdict?.1
    }

    func testTwoDevicesEchoACounterThroughEachOthersGames() {
        let a = Device(), b = Device()
        a.bootIntoPlay(epoch: 0xAAAA)
        b.bootIntoPlay(epoch: 0xBBBB)
        let first = proofTurn(driver: a, passive: b, id: 1, count: 600, payload: 8, window: 8)
        let second = proofTurn(driver: b, passive: a, id: 2, count: 600, payload: 8, window: 8)
        XCTAssertTrue(first?.hasPrefix("PASS: 600 echoes of 8 bytes") == true, first ?? "")
        XCTAssertTrue(second?.hasPrefix("PASS: 600 echoes of 8 bytes") == true, second ?? "")
    }

    func testFullRingsWrapAndHoldBytesBack() {
        // 40 messages of 1,032 bytes in flight: more than two rings, so the
        // `in` ring fills, the stream holds the rest, and every count wraps
        // the ring many times (300 * 1,032 bytes is nearly 19 rings).
        let a = Device(), b = Device()
        a.bootIntoPlay()
        b.bootIntoPlay()
        _ = proofTurn(driver: a, passive: b, id: 1, count: 300, payload: 0x400, window: 40)
        _ = proofTurn(driver: b, passive: a, id: 2, count: 300, payload: 0x3FF, window: 40)
    }

    func testTheProofFailsWhenThePeersGameDoesNotAnswer() {
        let a = Device(), b = Device()
        a.bootIntoPlay()
        b.bootIntoPlay()
        var verdict: (Bool, String)?
        let proof = ACSTEchoProof(count: 10)
        proof.onFinish = { verdict = ($0, $1) }
        let mine = stream(1, role: ACSTLink.roleKeeper, proof: proof)
        let theirs = stream(1, role: ACSTLink.roleJoiner)
        let wire = Wire(mine, theirs)
        a.pipe.setStream(mine)
        b.pipe.setStream(theirs)
        for _ in 0..<(ACSTEchoProof.stallFrames + 20) {
            a.frame()
            wire.tick()
            b.frame(pump: false)   // the peer's game is in a scene that does not pump
            wire.tick()
        }
        XCTAssertEqual(verdict?.0, false)
        XCTAssertTrue(verdict?.1.hasPrefix("FAIL: no progress") == true, verdict?.1 ?? "")
    }

    func testTheProofFailsOnAWrongAnswer() {
        let proof = ACSTEchoProof(count: 4, nonce: 0x11223344)
        var verdict: (Bool, String)?
        proof.onFinish = { verdict = ($0, $1) }
        let s = stream(1, role: ACSTLink.roleKeeper, proof: proof)
        proof.sessionOpened(frame: 0)
        proof.frame(stream: s, inWrite: 0, inRead: 0, frame: 1)
        XCTAssertEqual(s.takeOutbound().count, 4 * 16)
        var reply = proof.message(0, type: ACSTLink.msgEchoReply)
        proof.observe(reply, frame: 2)
        XCTAssertNil(verdict)
        reply = proof.message(1, type: ACSTLink.msgEchoReply)
        reply[15] ^= 1
        proof.observe(reply, frame: 3)
        XCTAssertEqual(verdict?.0, false)
        XCTAssertTrue(verdict?.1.hasPrefix("FAIL: answer 1 differs") == true, verdict?.1 ?? "")
    }
}
