//
//  ACSTLinkPipe.swift
//  ManicEmu
//
//  Manic MP: Animal Crossing shared town, the pipe in the app (BP-ST-I3).
//
//  Joins the three parts: the RetroArch fork's memory bridge (a frame
//  callback and checked reads and writes of core memory, BP-ST-I1), the pipe
//  itself (ACSTLinkPipeCore) and the device-to-device link
//  (ACSTLinkTransport).
//
//  It runs by itself, with no screen: every game start installs the frame
//  callback; the pipe reads the disc id and stops for good unless it is
//  GAFE01, then looks for the link block a shared-town disc publishes. Only
//  when that block is found does the app listen, advertise and browse on the
//  local network. A retail disc never gets that far, and no other game is
//  ever written to. BP-ST-I11 puts the session screen in front of this.
//
//  What happens is written to three places: the debug console, the game's
//  Diagnostics Log when that option is on (lines tagged [SharedTown] in
//  Documents/Netplay Logs/retroarch__<date>.log), and always to
//  Documents/Netplay Logs/ACSharedTown link.log.
//

import UIKit

final class ACSTLinkPipe {
    static let shared = ACSTLinkPipe()

    /// UserDefaults key. While it is unset or true, two connected devices run
    /// the echo proof (ACSTEchoProof) once each way before the link becomes
    /// the plain pipe. The proof frames messages of its own, which only works
    /// while the game sends none by itself: BP-ST-I11 sets this false.
    static let echoProofKey = "ACSTLinkEchoProof"

    static var echoProofEnabled: Bool {
        UserDefaults.standard.object(forKey: echoProofKey) as? Bool ?? true
    }

    private final class Memory: ACSTGameMemory {
        func read(_ address: UInt32, length: Int) -> Data? {
            LibretroCore.sharedInstance().readCoreMemory(address, length: numericCast(length))
        }

        func write(_ address: UInt32, data: Data) -> Bool {
            LibretroCore.sharedInstance().writeCoreMemory(address, data: data)
        }

        func source(_ address: UInt32, length: Int) -> String? {
            LibretroCore.sharedInstance().coreMemorySource(address, length: numericCast(length))
        }
    }

    /// One game, from its start to its end.
    private final class Session {
        let core: ACSTLinkPipeCore
        let transport: ACSTLinkTransport
        var timer: Timer?

        private let lock = NSLock()
        private var lastFrame = Date.distantPast

        init(log: @escaping (String) -> Void) {
            core = ACSTLinkPipeCore(memory: Memory(), log: log)
            transport = ACSTLinkTransport(log: log)
        }

        /// The frame callback: emulator thread, between two frames of the game.
        func frame() {
            lock.lock()
            lastFrame = Date()
            lock.unlock()
            core.frame()
        }

        var sinceLastFrame: TimeInterval {
            lock.lock(); defer { lock.unlock() }
            return Date().timeIntervalSince(lastFrame)
        }
    }

    private var observers: [NSObjectProtocol] = []
    private var session: Session?
    private let logQueue = DispatchQueue(label: "com.globocodes.manicemu.acst-link-log", qos: .utility)

    private init() {}

    /// Called once at launch. From then on every game start and end is followed.
    func activate() {
        guard observers.isEmpty else { return }
        let center = NotificationCenter.default
        observers.append(center.addObserver(forName: R.NotificationName.StartPlayGame, object: nil, queue: .main) { [weak self] _ in
            self?.begin()
        })
        observers.append(center.addObserver(forName: R.NotificationName.StopPlayGame, object: nil, queue: .main) { [weak self] _ in
            self?.end()
        })
    }

    // MARK: One game

    private func begin() {
        end()
        let session = Session(log: { [weak self] line in self?.log(line) })
        session.core.onEvent = { [weak self, weak session] event in
            // Emulator thread.
            switch event {
            case .attached(let buildStamp, _):
                // D9: the pipe is only safe with Dolphin's dual core off. Say
                // what this launch was given; BP-ST-I11 forces it off.
                DispatchQueue.main.async {
                    let dualCore = LibretroCore.sharedInstance().coreConfigValue(EmulationCore.Dolphin.name, key: "dolphin_main_cpu_thread")
                    if dualCore == "disabled" {
                        self?.log("Dolphin dual core is off (dolphin_main_cpu_thread = disabled)")
                    } else {
                        self?.log("WARNING: Dolphin dual core is not off (dolphin_main_cpu_thread = \(dualCore ?? "not set, the core's default applies")). The game can be mid-write when the pipe touches its memory: a pass in this state proves nothing, and a fault is expected sooner or later.")
                    }
                }
                session?.transport.start(buildStamp: buildStamp, proof: ACSTLinkPipe.echoProofEnabled)
            case .detached:
                session?.transport.stop()
            case .otherDisc(let id):
                Log.debug("[SharedTown] disc \(id): not a shared-town disc, the pipe stays off")
            case .noDisc:
                Log.debug("[SharedTown] no GameCube disc id in core memory, the pipe stays off")
            }
        }
        session.transport.onStream = { [weak session] stream in
            session?.core.setStream(stream)
        }
        session.transport.onProof = { passed, line in
            DispatchQueue.main.async {
                UIView.makeToast(message: "Shared town pipe proof: " + line, duration: passed ? 6 : 10)
            }
        }
        self.session = session
        install(session)
        // -[LibretroCore stop] clears the callback, and a core that is
        // restarted inside one play session would lose it: put it back when
        // no frame has come for a while. Also stop asking once the pipe has
        // decided this game is not its disc.
        session.timer = Timer.scheduledTimer(withTimeInterval: 2, repeats: true) { [weak self, weak session] timer in
            guard let self, let session, self.session === session else {
                timer.invalidate()
                return
            }
            if session.core.isFinished {
                LibretroCore.sharedInstance().setFrameCallback(nil)
                timer.invalidate()
            } else if session.sinceLastFrame > 2 {
                self.install(session)
            }
        }
    }

    private func install(_ session: Session) {
        LibretroCore.sharedInstance().setFrameCallback { [weak session] in
            session?.frame()
        }
    }

    private func end() {
        guard let session else { return }
        self.session = nil
        session.timer?.invalidate()
        LibretroCore.sharedInstance().setFrameCallback(nil)
        session.transport.stop()
        session.core.stop()
    }

    // MARK: The log

    private static let logURL: URL = {
        URL(fileURLWithPath: R.Path.Document).appendingPathComponent("Netplay Logs").appendingPathComponent("ACSharedTown link.log")
    }()

    private static let stampFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyy-MM-dd HH:mm:ss.SSS"
        return formatter
    }()

    /// Any thread.
    private func log(_ line: String) {
        Log.debug("[SharedTown] \(line)")
        PlayDiagnosticsLogger.shared.log("SharedTown", line)
        let now = Date()
        logQueue.async {
            let url = Self.logURL
            let text = "\(Self.stampFormatter.string(from: now)) \(line)\n"
            let manager = FileManager.default
            try? manager.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            if let size = (try? manager.attributesOfItem(atPath: url.path))?[.size] as? NSNumber, size.intValue > 1_000_000 {
                try? manager.removeItem(at: url)
            }
            if let handle = try? FileHandle(forWritingTo: url) {
                handle.seekToEndOfFile()
                handle.write(Data(text.utf8))
                try? handle.close()
            } else {
                try? Data(text.utf8).write(to: url)
            }
        }
    }
}
