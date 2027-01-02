//
//  DriveSync.swift
//  ManicEmu
//
//  Manic MP: where the memory-card sync meets the app (BP-D22, BP-I46).
//
//    before a GameCube title boots   pull, blocking, with the conflict and
//                                    "open on another device" questions
//    when the play view goes away    push (the card is read again at +15 s
//                                    and +45 s: the core can flush late)
//    entering the background         push without questions, mid-play too
//    launch / back to the foreground push whatever an earlier attempt left
//
//  The Animal Crossing shared town (BP-ST-D7, BP-ST-I19) has its own Drive
//  folder and rules, further down: a lock with a heartbeat, and an upload
//  at every card write while the game runs.
//
//  One sync runs at a time, never while a game is on screen except for the
//  background push, which only reads the card. Every pull and push leaves a
//  line in Documents/Netplay Logs/Manic MP sessions.log.
//
// SPDX-License-Identifier: AGPL-3.0-or-later

import UIKit

@MainActor
final class DriveSync {
    static let shared = DriveSync()
    /// Posted when a sync finishes or the switch changes.
    static let statusDidChange = Notification.Name("ManicDriveSyncStatusDidChange")

    private static let enabledKey = "DriveSyncEnabled"
    private static let deviceIDKey = "DriveSyncDeviceID"
    private static let lastResultKey = "DriveSyncLastResult"
    /// The core flushes the GCI folder as it stops, sometimes after the play
    /// view is gone (the same reason ACNotificationScheduler reads it thrice).
    private static let sessionEndDelays: [TimeInterval] = [2, 15, 45]

    private var engine: GameCubeCardSync?
    private var queue: Task<Void, Never>?
    private var isSyncing = false

    private init() {
        NotificationCenter.default.addObserver(forName: UIApplication.didEnterBackgroundNotification, object: nil, queue: .main) { _ in
            Task { @MainActor in DriveSync.shared.didEnterBackground() }
        }
        NotificationCenter.default.addObserver(forName: UIApplication.willEnterForegroundNotification, object: nil, queue: .main) { _ in
            Task { @MainActor in DriveSync.shared.pushLeftovers(reason: "foreground") }
        }
    }

    // MARK: State

    /// The switch in Settings. On by default once signed in.
    var isEnabled: Bool {
        get { UserDefaults.standard.object(forKey: Self.enabledKey) as? Bool ?? true }
        set {
            UserDefaults.standard.set(newValue, forKey: Self.enabledKey)
            NotificationCenter.default.post(name: Self.statusDidChange, object: nil)
        }
    }

    /// Signed in, configured and switched on.
    var isActive: Bool {
        isEnabled && DriveSyncAccount.isSignedIn && DriveSyncAccount.clientID != nil
    }

    private(set) var lastResult: String? {
        get { UserDefaults.standard.string(forKey: Self.lastResultKey) }
        set {
            UserDefaults.standard.set(newValue, forKey: Self.lastResultKey)
            NotificationCenter.default.post(name: Self.statusDidChange, object: nil)
        }
    }

    var lastSync: Date? {
        DriveSyncLedger.load(from: Self.ledgerURL).lastSync
    }

    private static var ledgerURL: URL {
        URL(fileURLWithPath: R.Path.Library).appendingPathComponent("Application Support/DriveSync/ledger.json")
    }

    private static var deviceID: String {
        if let id = UserDefaults.standard.string(forKey: deviceIDKey) { return id }
        let id = UUID().uuidString.lowercased()
        UserDefaults.standard.set(id, forKey: deviceIDKey)
        return id
    }

    private func currentEngine() -> GameCubeCardSync {
        if let engine { return engine }
        let remote = GoogleDriveClient { forceRefresh in
            try await DriveSyncAccount.shared.accessToken(forceRefresh: forceRefresh)
        }
        let created = GameCubeCardSync(store: DriveSyncStore(remote: remote),
                                       gcUser: URL(fileURLWithPath: R.Path.Dolphin).appendingPathComponent("User/GC"),
                                       ledgerURL: Self.ledgerURL,
                                       deviceID: Self.deviceID,
                                       deviceName: UIDevice.current.name)
        engine = created
        return created
    }

    /// Runs `work` after whatever sync is already under way.
    private func enqueue(_ work: @escaping @MainActor () async -> Void) {
        let previous = queue
        queue = Task { @MainActor in
            await previous?.value
            self.isSyncing = true
            await work()
            self.isSyncing = false
        }
    }

    private static func log(_ line: String) {
        Log.debug("[Drive Sync] \(line)")
        let folder = R.Path.Document.appendingPathComponent("Netplay Logs")
        try? FileManager.default.createDirectory(atPath: folder, withIntermediateDirectories: true)
        let path = folder.appendingPathComponent("Manic MP sessions.log")
        let entry = "\(ISO8601DateFormatter().string(from: Date())) ------ Drive sync | \(line)\n"
        guard let data = entry.data(using: .utf8) else { return }
        if let handle = FileHandle(forWritingAtPath: path) {
            handle.seekToEndOfFile()
            handle.write(data)
            handle.closeFile()
        } else {
            FileManager.default.createFile(atPath: path, contents: data)
        }
    }

    private static func describe(_ error: Error) -> String {
        (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
    }

    private static func time(_ date: Date?) -> String {
        guard let date else { return "an unknown time" }
        let formatter = DateFormatter()
        formatter.dateStyle = Calendar.current.isDateInToday(date) ? .none : .medium
        formatter.timeStyle = .short
        return formatter.string(from: date)
    }

    // MARK: Account

    /// Sign in, create the Drive folder and run a first sync.
    func signIn(completion: @escaping (Error?) -> Void) {
        Task { @MainActor in
            do {
                try await DriveSyncAccount.shared.signIn()
                engine = nil
                town = nil
                try await currentEngine().ensureRemoteFolder()
                isEnabled = true
                Self.log("signed in as \(DriveSyncAccount.accountName ?? "?"), folder \"\(DriveSyncStore.rootName)\" ready")
                completion(nil)
                syncNow()
            } catch {
                Self.log("sign-in failed: \(Self.describe(error))")
                completion(error)
            }
        }
    }

    /// Forgets the account and what this device had in common with it; the
    /// cards on the device and in Drive stay where they are.
    func signOut() {
        Task { @MainActor in
            await DriveSyncAccount.shared.signOut()
            engine = nil
            town = nil
            townLoop?.cancel()
            townLoop = nil
            try? FileManager.default.removeItem(at: Self.ledgerURL)
            try? FileManager.default.removeItem(at: Self.townLedgerURL)
            lastResult = nil
            Self.log("signed out")
        }
    }

    // MARK: Questions

    /// "Both sides changed": two buttons and no way around them.
    private func ask(_ conflict: DriveSyncConflict) async -> DriveSyncResolution {
        let other = conflict.remoteDevice ?? "another device"
        let file = (conflict.path as NSString).lastPathComponent
        return await withCheckedContinuation { continuation in
            UIView.makeAlert(title: "Two different saves",
                             detail: "\(file)\n\nThis \(UIDevice.current.model) saved it at \(Self.time(conflict.localModified)), and \(other) saved it at \(Self.time(conflict.remoteModified)), since the two last synced. Keep which one? The other stays in the history folder.",
                             cancelTitle: "Keep the one from \(other)",
                             confirmTitle: "Keep this \(UIDevice.current.model)'s",
                             enableForceHide: false,
                             hideAction: { type in
                switch type {
                case .cancel: continuation.resume(returning: .keepRemote)
                case .confirm: continuation.resume(returning: .keepLocal)
                case .other: continuation.resume(returning: .later)
                }
            })
        }
    }

    /// A yes/no sheet; true for the confirm button.
    private func confirm(title: String, detail: String, cancel: String, confirm: String) async -> Bool {
        await withCheckedContinuation { continuation in
            UIView.makeAlert(title: title, detail: detail, cancelTitle: cancel, confirmTitle: confirm, enableForceHide: false, hideAction: { type in
                continuation.resume(returning: type == .confirm)
            })
        }
    }

    /// Takes the spinner down and returns once it is gone (at once when none
    /// is up), so a sheet shown next is not stacked under it.
    private func hideSpinner() async {
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            UIView.hideLoading { continuation.resume() }
        }
    }

    // MARK: Before boot

    /// Called from `PlayViewController.startGame` for every game. GameCube
    /// titles wait here for the pull; `proceed` runs when the game may boot
    /// and is dropped when the operator cancels.
    func prepareToPlay(game: Game, proceed: @escaping () -> Void) {
        guard isActive, game.gameType == .ngc else {
            proceed()
            return
        }
        let title = game.displayName
        UIView.makeLoading(timeout: 120)
        enqueue {
            let engine = self.currentEngine()
            let result: Result<(DriveSyncReport, [DriveSyncDeviceRecord]), Error>
            do {
                let report = try await engine.reconcile(resolve: { conflict in
                    await DriveSync.shared.hideSpinner()
                    return await DriveSync.shared.ask(conflict)
                })
                result = .success((report, try await engine.otherDevicesPlaying()))
            } catch {
                result = .failure(error)
            }
            await self.hideSpinner()

            switch result {
            case .failure(let error):
                Self.log("pull before \(title) failed: \(Self.describe(error))")
                self.lastResult = "Pull failed: \(Self.describe(error))"
                let signedOut = (error as? DriveSyncError) == .notSignedIn
                let detail = signedOut
                    ? "Google asks you to sign in again (Settings, Google Drive sync). The save on this device may be older than the one in Drive."
                    : "\(Self.describe(error))\n\nThe save on this device may be older than the one in Drive. If you play now and the other device has played since, you will be asked which save to keep."
                if await self.confirm(title: "Google Drive was not reached", detail: detail, cancel: R.string.localizable.cancelTitle(), confirm: "Play with the local copy") {
                    Self.log("\(title) started with the local copy")
                    self.sharedTownSessionWillStart(title: title)
                    proceed()
                }

            case .success((let report, let others)):
                Self.log("pull before \(title): \(report.logLine)")
                self.lastResult = "Pulled: \(report.logLine)"
                if !report.unresolved.isEmpty {
                    UIView.makeToast(message: "The save was not chosen, so \(title) was not started.", duration: 5)
                    return
                }
                if let other = others.first {
                    let detail = "\(other.game ?? "A GameCube game") is open on \(other.deviceName) since \(Self.time(other.since)). If it is still being played there, the two saves will split and you will be asked to pick one."
                    guard await self.confirm(title: "Open on another device", detail: detail, cancel: R.string.localizable.cancelTitle(), confirm: "Play here anyway") else {
                        return
                    }
                    Self.log("\(title) started over the lease of \(other.deviceName)")
                }
                // Best effort: the lease is a warning for the other device,
                // not a reason to keep this one from playing.
                try? await engine.writeLease(playing: true, game: title)
                if !report.downloaded.isEmpty {
                    UIView.makeToast(message: "Loaded the newer save from Google Drive.", duration: 4)
                }
                self.sharedTownSessionWillStart(title: title)
                proceed()
            }
        }
    }

    // MARK: After play

    /// From the play view as it goes away, for every game.
    func playSessionEnded(game: Game) {
        guard isActive, game.gameType == .ngc else { return }
        let title = game.displayName
        sharedTownSessionEnded(title: title)
        for delay in Self.sessionEndDelays {
            DispatchQueue.main.asyncAfter(deadline: .now() + delay) {
                self.push(reason: "after \(title) +\(Int(delay))s", askOnConflict: true, announce: true)
            }
        }
    }

    /// From launch and each return to the foreground: a push that failed or
    /// never ran (no network, a crash mid-play) is sent now.
    func pushLeftovers(reason: String) {
        sharedTownLeftovers(reason: reason)
        push(reason: reason, askOnConflict: false, announce: false)
    }

    private func didEnterBackground() {
        guard isActive else { return }
        var background = UIBackgroundTaskIdentifier.invalid
        background = UIApplication.shared.beginBackgroundTask(withName: "Manic Drive sync") {
            UIApplication.shared.endBackgroundTask(background)
            background = .invalid
        }
        let sharedTownInPlay = townLoop != nil
        Task { @MainActor in
            if sharedTownInPlay {
                // Reads the card only, like the push that follows it.
                _ = await self.uploadSharedTown(reason: "background")
            }
            self.push(reason: "background", askOnConflict: false, announce: false, evenWhilePlaying: true) {
                if background != .invalid {
                    UIApplication.shared.endBackgroundTask(background)
                    background = .invalid
                }
            }
        }
    }

    private func push(reason: String, askOnConflict: Bool, announce: Bool, evenWhilePlaying: Bool = false, finished: (() -> Void)? = nil) {
        guard isActive else {
            finished?()
            return
        }
        enqueue {
            defer { finished?() }
            let playing = PlayViewController.isGaming
            if playing && !evenWhilePlaying { return }
            let engine = self.currentEngine()
            let leaseHeld = await engine.ledger.leaseHeld
            let changed = await engine.hasLocalChanges()
            // Nothing new on this device and no lease to give back: no request.
            guard changed || (leaseHeld && !playing) else { return }
            do {
                var report = DriveSyncReport()
                if changed {
                    let interactive = askOnConflict && UIApplication.shared.applicationState == .active
                    let asker: @Sendable (DriveSyncConflict) async -> DriveSyncResolution = { await DriveSync.shared.ask($0) }
                    report = try await engine.reconcile(resolve: interactive ? asker : nil)
                }
                if leaseHeld && !playing {
                    try await engine.writeLease(playing: false, game: nil)
                }
                Self.log("push (\(reason)): \(report.logLine)")
                self.lastResult = "Pushed: \(report.logLine)"
                if announce {
                    if !report.uploaded.isEmpty {
                        UIView.makeToast(message: "Saved to Google Drive.", duration: 3)
                    } else if !report.unresolved.isEmpty {
                        UIView.makeToast(message: "Not sent to Google Drive: another device saved too. You will be asked which save to keep the next time you play.", duration: 6)
                    }
                }
            } catch {
                Self.log("push (\(reason)) failed: \(Self.describe(error))")
                self.lastResult = "Push failed: \(Self.describe(error))"
                if announce {
                    UIView.makeToast(message: "Not saved to Google Drive yet: \(Self.describe(error)) It is sent the next time Manic opens with a connection.", duration: 6)
                }
            }
        }
    }

    // MARK: On demand

    /// "Sync now" in Settings.
    func syncNow() {
        guard isActive else { return }
        enqueue {
            guard !PlayViewController.isGaming else { return }
            do {
                let report = try await self.currentEngine().reconcile(resolve: { await DriveSync.shared.ask($0) })
                Self.log("sync now: \(report.logLine)")
                self.lastResult = "Synced: \(report.logLine)"
                UIView.makeToast(message: report.changedSomething ? "Synced with Google Drive: \(report.uploaded.count) sent, \(report.downloaded.count) received." : "Already in sync with Google Drive.", duration: 4)
            } catch {
                Self.log("sync now failed: \(Self.describe(error))")
                self.lastResult = "Sync failed: \(Self.describe(error))"
                UIView.makeToast(message: "Sync failed: \(Self.describe(error))", duration: 6)
            }
        }
    }

    // MARK: Shared town (BP-ST-I19)
    //
    //  What the gates and the session screen (BP-ST-I9, BP-ST-I11) call:
    //
    //    sharedTownStatus()            who is playing, and what Drive holds
    //    takeSharedTown(takeOver:)     the lock, with the re-check
    //    syncSharedTown()              load the newer town or send this one
    //    resolveSharedTownFork(keep:)  the operator's pick after offline play
    //    swapTownCard(to:)             which card is in the game's slot
    //    releaseSharedTown()
    //
    //  and what happens with no call at all: a GameCube game that boots with
    //  the shared town in the slot and the lock held gets a heartbeat every
    //  two minutes and an upload a few seconds after each card write; when
    //  the play view goes away the card is sent at +2 s, +15 s and +45 s and
    //  the lock is given back.

    /// Posted when another device took the shared town from this one.
    static let sharedTownLockLost = Notification.Name("ManicSharedTownLockLost")
    private static let townResultKey = "DriveSyncSharedTownLastResult"
    private static let townPollSeconds: UInt64 = 5

    private var town: SharedTownSync?
    private var townLoop: Task<Void, Never>?
    /// Counts takes, so a session that ended does not give back a lock
    /// taken again since.
    private var townLockGeneration = 0
    /// `host:port` this device listens on while it keeps the town. Set by
    /// the link; it rides on the next heartbeat.
    var sharedTownAddress: String?
    /// `ST_BUILD_STAMP` of the running disc build. Set by the link once it
    /// has read the game's block; it is stored with every upload.
    var sharedTownBuildStamp: UInt32?

    private enum TownUpload {
        case done, notReady, retry, stop
    }

    private static var gcUser: URL {
        URL(fileURLWithPath: R.Path.Dolphin).appendingPathComponent("User/GC")
    }

    private static var townLedgerURL: URL {
        URL(fileURLWithPath: R.Path.Library).appendingPathComponent("Application Support/DriveSync/ledger-shared-town.json")
    }

    /// Which Animal Crossing card is in the game's slot on this device.
    var townCardInSlot: TownCard { TownCardShelf(gcUser: Self.gcUser).inSlot }

    var sharedTownLastResult: String? { UserDefaults.standard.string(forKey: Self.townResultKey) }

    private func noteTown(_ line: String) {
        Self.log("shared town: \(line)")
        UserDefaults.standard.set(line, forKey: Self.townResultKey)
        NotificationCenter.default.post(name: Self.statusDidChange, object: nil)
    }

    private func townEngine() -> SharedTownSync {
        if let town { return town }
        let remote = GoogleDriveClient { forceRefresh in
            try await DriveSyncAccount.shared.accessToken(forceRefresh: forceRefresh)
        }
        // Its own store: the tree it reads is not refreshed under it by the
        // memory-card sync.
        let created = SharedTownSync(store: DriveSyncStore(remote: remote),
                                     gcUser: Self.gcUser,
                                     ledgerURL: Self.townLedgerURL,
                                     deviceID: Self.deviceID,
                                     deviceName: UIDevice.current.name)
        town = created
        return created
    }

    /// Runs `work` in the same queue as every other sync and hands back
    /// what it returned. Never call it from inside queued work.
    private func queued<T: Sendable>(_ work: @escaping @MainActor () async throws -> T) async throws -> T {
        guard isActive else { throw DriveSyncError.notSignedIn }
        return try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<T, Error>) in
            enqueue {
                do {
                    continuation.resume(returning: try await work())
                } catch {
                    continuation.resume(throwing: error)
                }
            }
        }
    }

    func sharedTownStatus() async throws -> SharedTownStatus {
        let engine = townEngine()
        return try await queued { try await engine.status() }
    }

    /// Takes the lock when nobody is playing; with `takeOver`, from whoever
    /// is (warn the operator first: play on that device since its last
    /// upload is then a fork). Takes a few seconds: it reads again after
    /// writing.
    func takeSharedTown(takeOver: Bool = false) async throws -> SharedTownTake {
        let engine = townEngine()
        let address = sharedTownAddress
        let stamp = sharedTownBuildStamp
        let result = try await queued { try await engine.take(address: address, buildStamp: stamp, takeOver: takeOver) }
        switch result {
        case .taken:
            townLockGeneration += 1
            noteTown(takeOver ? "lock taken over" : "lock taken")
        case .heldBy(let other):
            noteTown("lock is held by \(other.deviceName)\(other.address.map { " at \($0)" } ?? "")")
        }
        return result
    }

    func releaseSharedTown() async throws {
        let engine = townEngine()
        try await queued { try await engine.release() }
        noteTown("lock given back")
    }

    /// Loads the newer town from Drive or sends this device's, whichever
    /// side moved on. Mid-play nothing is loaded. A fork comes back as
    /// `.fork` with both versions; answer it with `resolveSharedTownFork`.
    func syncSharedTown() async throws -> SharedTownSyncResult {
        let engine = townEngine()
        let stamp = sharedTownBuildStamp
        let result = try await queued { try await engine.sync(download: !PlayViewController.isGaming, buildStamp: stamp) }
        noteTown("sync: \(Self.describe(result))")
        return result
    }

    func resolveSharedTownFork(keep: SharedTownKeep) async throws -> SharedTownSyncResult {
        let engine = townEngine()
        let stamp = sharedTownBuildStamp
        let result = try await queued { () -> SharedTownSyncResult in
            guard !PlayViewController.isGaming else { throw DriveSyncError.badResponse("a game is running") }
            return try await engine.resolve(keep: keep, buildStamp: stamp)
        }
        noteTown("fork, kept \(keep == .local ? "this device's" : "Drive's"): \(Self.describe(result))")
        return result
    }

    /// Puts `card` in the game's slot. Queued behind any running sync, and
    /// refused while a game runs.
    func swapTownCard(to card: TownCard) async throws {
        let shelf = TownCardShelf(gcUser: Self.gcUser)
        try await queued {
            guard !PlayViewController.isGaming else { throw DriveSyncError.badResponse("a game is running") }
            try shelf.swap(to: card)
        }
        noteTown("\(card == .shared ? "the shared town" : "My town") is in the game's slot")
    }

    /// Starts the shared town as a copy of My town, on a device that has
    /// no shared town yet. False when it has one already.
    func seedSharedTownFromMine() async throws -> Bool {
        let shelf = TownCardShelf(gcUser: Self.gcUser)
        let seeded = try await queued { () -> Bool in
            guard !PlayViewController.isGaming else { throw DriveSyncError.badResponse("a game is running") }
            return try shelf.seedSharedFromMine()
        }
        if seeded { noteTown("started as a copy of My town") }
        return seeded
    }

    static func describe(_ result: SharedTownSyncResult) -> String {
        switch result {
        case .empty: return "no shared town on this device or in Drive"
        case .unchanged: return "already the same as Drive"
        case .uploaded(let version): return "sent \(version.id) (\(version.files.count) files)"
        case .downloaded(let version): return "loaded \(version.id) from \(version.deviceName)"
        case .behind(let version): return "Drive holds a newer town (\(version.id) from \(version.deviceName)); not loaded mid-play"
        case .fork(let fork): return "two different towns: this device's \(fork.local.id) and \(fork.remote.id) from \(fork.remote.deviceName); both are kept"
        case .notReady(let names): return "card mid-write (\(names.joined(separator: ", "))); nothing sent"
        }
    }

    // MARK: Shared town, during play

    private func sharedTownSessionWillStart(title: String) {
        townLoop?.cancel()
        townLoop = nil
        guard townCardInSlot == .shared else { return }
        // A session that ended seconds ago must not give this one's lock back.
        townLockGeneration += 1
        let engine = townEngine()
        townLoop = Task { @MainActor in
            guard await engine.ledger.lockHeld else {
                self.noteTown("\(title) started with the shared town in the slot but without the lock; nothing is sent during play")
                return
            }
            self.noteTown("session started: heartbeat every \(Int(SharedTownSync.heartbeatEvery)) s, upload at each card write")
            var lastBeat = Date()
            var previous = await engine.localSignature()
            var sent: String?
            var retryAfter = Date.distantPast
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: Self.townPollSeconds * 1_000_000_000)
                if Task.isCancelled { break }
                if Date().timeIntervalSince(lastBeat) >= SharedTownSync.heartbeatEvery {
                    lastBeat = Date()
                    if await self.beatSharedTown() == false { break }
                }
                // A write counts once the card has been still for one poll.
                let signature = await engine.localSignature()
                let settled = signature == previous
                previous = signature
                guard settled, signature != sent, Date() >= retryAfter else { continue }
                switch await self.uploadSharedTown(reason: "card write") {
                case .done, .stop: sent = signature
                case .notReady: break
                case .retry: retryAfter = Date().addingTimeInterval(60)
                }
            }
        }
    }

    /// False when this device no longer holds the town.
    private func beatSharedTown() async -> Bool {
        let engine = townEngine()
        let address = sharedTownAddress
        let stamp = sharedTownBuildStamp
        do {
            switch try await queued({ try await engine.heartbeat(address: address, buildStamp: stamp) }) {
            case .held:
                return true
            case .contested(let other):
                Self.log("shared town: \(other.deviceName) is in the town too and has not given way yet")
                return true
            case .lost(let other):
                noteTown("\(other.deviceName) holds the town now; this device stopped sending")
                UIView.makeToast(message: "\(other.deviceName) took over the shared town. This \(UIDevice.current.model) no longer sends its save to Google Drive.", duration: 8)
                NotificationCenter.default.post(name: Self.sharedTownLockLost, object: nil)
                return false
            case .notHeld:
                noteTown("this device no longer holds the lock; it stopped sending")
                UIView.makeToast(message: "This \(UIDevice.current.model) no longer holds the shared town, so its save is not sent to Google Drive.", duration: 8)
                return false
            }
        } catch {
            // No network for a while is not a lost lock: ten minutes of grace.
            Self.log("shared town: heartbeat failed: \(Self.describe(error))")
            return true
        }
    }

    /// Sends the card when it moved on. Only the device that holds the
    /// lock writes the head; `withoutLock` is for leftovers, after checking
    /// that nobody plays.
    private func uploadSharedTown(reason: String, withoutLock: Bool = false) async -> TownUpload {
        let engine = townEngine()
        let stamp = sharedTownBuildStamp
        guard await engine.ledger.lockHeld || withoutLock else { return .stop }
        do {
            let result = try await queued { try await engine.sync(download: false, buildStamp: stamp) }
            switch result {
            case .uploaded:
                noteTown("upload (\(reason)): \(Self.describe(result))")
                return .done
            case .unchanged, .empty, .downloaded:
                return .done
            case .notReady:
                return .notReady
            case .behind:
                noteTown("upload (\(reason)) held back: \(Self.describe(result))")
                return .stop
            case .fork:
                noteTown("upload (\(reason)) held back: \(Self.describe(result))")
                UIView.makeToast(message: "Not sent to Google Drive: the shared town moved on from another device. Both saves are kept; you will be asked which to keep.", duration: 8)
                return .stop
            }
        } catch {
            Self.log("shared town: upload (\(reason)) failed: \(Self.describe(error))")
            return .retry
        }
    }

    private func sharedTownSessionEnded(title: String) {
        guard townLoop != nil else { return }
        townLoop?.cancel()
        townLoop = nil
        let engine = townEngine()
        let generation = townLockGeneration
        Task { @MainActor in
            var waited: TimeInterval = 0
            for delay in Self.sessionEndDelays {
                try? await Task.sleep(nanoseconds: UInt64((delay - waited) * 1_000_000_000))
                waited = delay
                // A session started since owns the card and the lock.
                if PlayViewController.isGaming { return }
                if case .stop = await self.uploadSharedTown(reason: "after \(title) +\(Int(delay))s") { break }
            }
            guard !PlayViewController.isGaming, generation == self.townLockGeneration, await engine.ledger.lockHeld else { return }
            do {
                try await self.releaseSharedTown()
            } catch {
                Self.log("shared town: the lock was not given back: \(Self.describe(error)); it runs out ten minutes after the last heartbeat")
            }
        }
    }

    /// Launch and return to the foreground: sends what a crash or a lost
    /// connection left on this device, and gives back a lock that a run of
    /// the app which is gone still holds.
    private func sharedTownLeftovers(reason: String) {
        guard isActive, !PlayViewController.isGaming, townLoop == nil else { return }
        let engine = townEngine()
        let generation = townLockGeneration
        Task { @MainActor in
            let held = await engine.ledger.lockHeld
            let changed = await engine.hasLocalChanges()
            guard held || changed else { return }
            if changed {
                // Not over a device that plays the town now.
                guard let status = try? await self.sharedTownStatus(), status.holder == nil else { return }
                _ = await self.uploadSharedTown(reason: reason, withoutLock: true)
            }
            // A lock taken in this run (generation above 0) belongs to a
            // session about to start.
            guard held, generation == 0, self.townLockGeneration == 0, !PlayViewController.isGaming else { return }
            try? await self.releaseSharedTown()
        }
    }
}
