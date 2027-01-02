//
//  ACSTLinkTransport.swift
//  ManicEmu
//
//  Manic MP: Animal Crossing shared town, the device-to-device link (BP-ST-I3).
//
//  One TCP connection on the home Wi-Fi between two devices that both run the
//  shared-town disc. Each device listens and advertises the Bonjour type
//  `_acsharedtown._tcp` under a random name, and browses for the other; the
//  device with the smaller name calls, the other answers. Whoever answers is
//  the keeper for the game's `app_role`, whoever calls is the joiner: enough
//  for the pipe proof. BP-ST-I11 takes the role from the Drive lock and the
//  keeper's address from its Drive record instead.
//
//  Each side sends a 16-byte preamble of the app's own, the caller first:
//      0  u32  0x4143534C 'ACSL'
//      4  u16  1, the preamble's version
//      6  u16  flags (below)
//      8  u32  the game's build stamp, for the log
//     12  u32  0
//  After it the connection carries the rings' bytes and nothing else: the app
//  never frames or reads a game message on this link.
//
//  Everything here runs on one serial queue.
//

import Foundation
import Network

final class ACSTLinkTransport {
    private static let preambleMagic: UInt32 = 0x4143534C
    private static let preambleVersion: UInt32 = 1
    private static let preambleSize = 16

    /// This side takes part in the echo proof.
    private static let flagProof: UInt32 = 1 << 0
    /// From the caller: its own proof turn is over.
    private static let flagDrove: UInt32 = 1 << 1
    /// From the answerer: who drives the echo proof on this connection.
    private static let flagAnswererDrives: UInt32 = 1 << 2
    private static let flagCallerDrives: UInt32 = 1 << 3

    /// Failed proof turns before a device stops asking for its turn.
    private static let proofAttempts = 3

    private final class Link {
        let id: Int
        let connection: NWConnection
        let caller: Bool
        let peerName: String
        var stream: ACSTLinkStream?
        var sending = false
        var receivePaused = false
        var closed = false

        init(id: Int, connection: NWConnection, caller: Bool, peerName: String) {
            self.id = id
            self.connection = connection
            self.caller = caller
            self.peerName = peerName
        }
    }

    /// A peer link came up (a stream) or went down (nil). Called on the transport's queue.
    var onStream: ((ACSTLinkStream?) -> Void)?
    /// An echo proof turn this device drove ended. Called on the transport's queue.
    var onProof: ((Bool, String) -> Void)?

    private let queue = DispatchQueue(label: "com.globocodes.manicemu.acst-link")
    private let log: (String) -> Void
    private let name = "ACST-" + String(format: "%08X", UInt32.random(in: 0...UInt32.max))

    private var running = false
    private var buildStamp: UInt32 = 0
    private var proofEnabled = false
    private var listener: NWListener?
    private var browser: NWBrowser?
    private var peers: [String: NWEndpoint] = [:]
    private var link: Link?
    private var nextID = 1
    private var retryPending = false
    private var proofTurnOver = false
    private var proofFailures = 0

    init(log: @escaping (String) -> Void) {
        self.log = log
    }

    /// Listen, advertise and look for the other device. Any thread.
    func start(buildStamp: UInt32, proof: Bool) {
        queue.async {
            guard !self.running else { return }
            self.running = true
            self.buildStamp = buildStamp
            self.proofEnabled = proof
            self.log("link: this device is \(self.name), Bonjour type \(ACSTLink.bonjourType), echo proof \(proof ? "on" : "off")")
            self.startListener()
            self.startBrowser()
        }
    }

    /// Close the peer link and leave the network. Any thread.
    func stop() {
        queue.async {
            guard self.running else { return }
            self.running = false
            self.listener?.stateUpdateHandler = nil
            self.listener?.newConnectionHandler = nil
            self.listener?.cancel()
            self.listener = nil
            self.browser?.stateUpdateHandler = nil
            self.browser?.browseResultsChangedHandler = nil
            self.browser?.cancel()
            self.browser = nil
            self.peers = [:]
            if let link = self.link { self.drop(link, "the pipe stopped") }
        }
    }

    // MARK: Listening and browsing

    private static func parameters() -> NWParameters {
        let tcp = NWProtocolTCP.Options()
        tcp.noDelay = true
        tcp.enableKeepalive = true
        tcp.keepaliveIdle = 5
        tcp.keepaliveInterval = 2
        tcp.keepaliveCount = 3
        let parameters = NWParameters(tls: nil, tcp: tcp)
        parameters.includePeerToPeer = false
        parameters.prohibitedInterfaceTypes = [.cellular]
        return parameters
    }

    private func startListener() {
        guard running, listener == nil else { return }
        let listener: NWListener
        do {
            listener = try NWListener(using: Self.parameters())
        } catch {
            log("link: cannot listen: \(error)")
            return
        }
        listener.service = NWListener.Service(name: name, type: ACSTLink.bonjourType)
        listener.stateUpdateHandler = { [weak self, weak listener] state in
            guard let self, let listener, self.listener === listener else { return }
            switch state {
            case .ready:
                self.log("link: listening on port \(listener.port.map { "\($0.rawValue)" } ?? "?")")
            case .waiting(let error):
                self.log("link: the listener waits: \(error)")
            case .failed(let error):
                self.log("link: the listener failed: \(error)")
                listener.cancel()
                self.listener = nil
                self.queue.asyncAfter(deadline: .now() + 2) { self.startListener() }
            default:
                break
            }
        }
        listener.newConnectionHandler = { [weak self] connection in
            self?.answer(connection)
        }
        self.listener = listener
        listener.start(queue: queue)
    }

    private func startBrowser() {
        guard running, browser == nil else { return }
        let parameters = NWParameters()
        parameters.includePeerToPeer = false
        let browser = NWBrowser(for: .bonjour(type: ACSTLink.bonjourType, domain: nil), using: parameters)
        browser.stateUpdateHandler = { [weak self, weak browser] state in
            guard let self, let browser, self.browser === browser else { return }
            switch state {
            case .waiting(let error):
                self.log("link: the browser waits: \(error). Is Local Network allowed for Manic MP in Settings?")
            case .failed(let error):
                self.log("link: the browser failed: \(error)")
                browser.cancel()
                self.browser = nil
                self.queue.asyncAfter(deadline: .now() + 2) { self.startBrowser() }
            default:
                break
            }
        }
        browser.browseResultsChangedHandler = { [weak self, weak browser] results, _ in
            guard let self, let browser, self.browser === browser else { return }
            var found: [String: NWEndpoint] = [:]
            for result in results {
                if case let .service(name: peer, type: _, domain: _, interface: _) = result.endpoint, peer != self.name {
                    found[peer] = result.endpoint
                }
            }
            if Set(found.keys) != Set(self.peers.keys) {
                self.log("link: devices found: \(found.keys.sorted().isEmpty ? "none" : found.keys.sorted().joined(separator: ", "))")
            }
            self.peers = found
            self.callIfIdle()
        }
        self.browser = browser
        browser.start(queue: queue)
    }

    /// The smaller name calls, so two devices never call each other at once.
    private func callIfIdle() {
        guard running, link == nil, !retryPending else { return }
        guard let peer = peers.keys.filter({ name < $0 }).min(), let endpoint = peers[peer] else { return }
        adopt(NWConnection(to: endpoint, using: Self.parameters()), caller: true, peerName: peer)
    }

    private func answer(_ connection: NWConnection) {
        guard running, link == nil else {
            log("link: a second caller was turned away (\(connection.endpoint))")
            connection.cancel()
            return
        }
        adopt(connection, caller: false, peerName: "\(connection.endpoint)")
    }

    // MARK: One connection

    private func adopt(_ connection: NWConnection, caller: Bool, peerName: String) {
        let link = Link(id: nextID, connection: connection, caller: caller, peerName: peerName)
        nextID += 1
        self.link = link
        connection.stateUpdateHandler = { [weak self, weak link] state in
            guard let self, let link else { return }
            switch state {
            case .ready:
                self.handshake(link)
            case .waiting(let error):
                self.drop(link, "no route to the other device: \(error)")
            case .failed(let error):
                self.drop(link, "the connection failed: \(error)")
            case .cancelled:
                self.drop(link, "the connection was cancelled")
            default:
                break
            }
        }
        connection.start(queue: queue)
        queue.asyncAfter(deadline: .now() + 10) { [weak self, weak link] in
            guard let self, let link, link.stream == nil else { return }
            self.drop(link, "no preamble in 10 s")
        }
    }

    private func preamble(flags: UInt32) -> Data {
        var data = Data.acstWord(Self.preambleMagic)
        data.append(Data.acstWord(Self.preambleVersion << 16 | flags))
        data.append(Data.acstWord(buildStamp))
        data.append(Data.acstWord(0))
        return data
    }

    private func sendPreamble(_ link: Link, flags: UInt32) {
        link.connection.send(content: preamble(flags: flags), completion: .contentProcessed { [weak self, weak link] error in
            guard let self, let link, let error else { return }
            self.drop(link, "the preamble was not sent: \(error)")
        })
    }

    private func handshake(_ link: Link) {
        guard !link.closed, link.stream == nil else { return }
        if link.caller {
            var flags: UInt32 = 0
            if proofEnabled {
                flags |= Self.flagProof
                if proofTurnOver { flags |= Self.flagDrove }
            }
            sendPreamble(link, flags: flags)
        }
        link.connection.receive(minimumIncompleteLength: Self.preambleSize, maximumLength: Self.preambleSize) { [weak self, weak link] data, _, _, error in
            guard let self, let link, !link.closed else { return }
            guard let data, data.count == Self.preambleSize,
                  data.acstWord(0) == Self.preambleMagic,
                  data.acstWord(4) >> 16 == Self.preambleVersion else {
                self.drop(link, "the other side did not send this app's preamble\(error.map { ": \($0)" } ?? "")")
                return
            }
            let theirFlags = data.acstWord(4) & 0xFFFF
            let theirStamp = data.acstWord(8)
            var drives = false
            var peerDrives = false
            if link.caller {
                drives = self.proofEnabled && theirFlags & Self.flagCallerDrives != 0
                peerDrives = theirFlags & Self.flagAnswererDrives != 0
            } else {
                var flags: UInt32 = 0
                if self.proofEnabled, theirFlags & Self.flagProof != 0 {
                    flags |= Self.flagProof
                    if !self.proofTurnOver {
                        flags |= Self.flagAnswererDrives
                        drives = true
                    } else if theirFlags & Self.flagDrove == 0 {
                        flags |= Self.flagCallerDrives
                        peerDrives = true
                    }
                }
                self.sendPreamble(link, flags: flags)
            }
            self.up(link, drives: drives, peerDrives: peerDrives, peerStamp: theirStamp)
        }
    }

    private func up(_ link: Link, drives: Bool, peerDrives: Bool, peerStamp: UInt32) {
        let proof = drives ? ACSTEchoProof() : nil
        let stream = ACSTLinkStream(id: link.id, role: link.caller ? ACSTLink.roleJoiner : ACSTLink.roleKeeper,
                                    peerName: link.peerName, peerBuildStamp: peerStamp, proof: proof)
        stream.outboundReady = { [weak self, weak link] in
            self?.queue.async {
                guard let self, let link else { return }
                self.pumpSend(link)
            }
        }
        stream.inboundTaken = { [weak self, weak link] in
            self?.queue.async {
                guard let self, let link else { return }
                self.resumeReceive(link)
            }
        }
        stream.closed = { [weak self, weak link] why in
            self?.queue.async {
                guard let self, let link else { return }
                self.drop(link, why)
            }
        }
        proof?.onFinish = { [weak self, weak stream] passed, line in
            guard let self else { return }
            self.log("echo proof, this device driving: \(line)")
            self.queue.async {
                if passed {
                    self.proofTurnOver = true
                } else {
                    self.proofFailures += 1
                    if self.proofFailures >= Self.proofAttempts {
                        self.proofTurnOver = true
                        self.log("echo proof: \(Self.proofAttempts) failed turns; this device stops asking for its turn")
                    }
                }
                self.onProof?(passed, line)
            }
            // The turn is over: end this peer link, so the next one gives the
            // other device its turn (or carries the plain pipe).
            self.queue.asyncAfter(deadline: .now() + 0.5) {
                stream?.close("the echo proof turn is over")
            }
        }
        link.stream = stream
        let stamps = peerStamp == buildStamp ? "both games have build stamp \(acstHex(buildStamp))"
                                             : "BUILD STAMPS DIFFER: this game \(acstHex(buildStamp)), the other \(acstHex(peerStamp))"
        let turn = drives ? "this device drives the echo proof" : (peerDrives ? "the other device drives the echo proof" : "plain pipe")
        log("link: peer link \(link.id) is up with \(link.peerName), this device \(link.caller ? "called (joiner)" : "answered (keeper)"); \(stamps); \(turn)")
        onStream?(stream)
        receive(link)
    }

    private func receive(_ link: Link) {
        guard !link.closed, let stream = link.stream else { return }
        link.connection.receive(minimumIncompleteLength: 1, maximumLength: 0x4000) { [weak self, weak link] data, _, complete, error in
            guard let self, let link, !link.closed else { return }
            if let data, !data.isEmpty {
                stream.offerInbound(data)
            }
            if let error {
                self.drop(link, "receive failed: \(error)")
                return
            }
            if complete {
                self.drop(link, "the other device closed the link")
                return
            }
            // The app stops reading the socket while the `in` ring and the
            // stream are full; TCP then holds the other device's pipe back.
            if stream.inboundCount >= ACSTLinkStream.inboundHighWater {
                link.receivePaused = true
            } else {
                self.receive(link)
            }
        }
    }

    private func resumeReceive(_ link: Link) {
        guard !link.closed, link.receivePaused, let stream = link.stream,
              stream.inboundCount < ACSTLinkStream.inboundHighWater / 2 else { return }
        link.receivePaused = false
        receive(link)
    }

    private func pumpSend(_ link: Link) {
        guard !link.closed, !link.sending, let stream = link.stream else { return }
        let data = stream.takeOutbound()
        guard !data.isEmpty else { return }
        link.sending = true
        link.connection.send(content: data, completion: .contentProcessed { [weak self, weak link] error in
            guard let self, let link else { return }
            link.sending = false
            if let error {
                self.drop(link, "send failed: \(error)")
                return
            }
            self.pumpSend(link)
        })
    }

    private func drop(_ link: Link, _ why: String) {
        guard !link.closed else { return }
        link.closed = true
        link.connection.stateUpdateHandler = nil
        link.connection.cancel()
        let wasUp = link.stream != nil
        link.stream?.close(why)
        guard self.link === link else { return }
        self.link = nil
        if wasUp {
            log("link: peer link \(link.id) is down: \(link.stream?.closeReason ?? why)")
            onStream?(nil)
        } else {
            log("link: no link with \(link.peerName): \(why)")
        }
        guard running else { return }
        retryPending = true
        queue.asyncAfter(deadline: .now() + 1.5) {
            self.retryPending = false
            self.callIfIdle()
        }
    }
}
