//
//  DriveSyncSettingView.swift
//  ManicEmu
//
//  Manic MP: Settings → Google Drive sync (BP-I44). The account, the switch,
//  "Sync now", and the Google client id for a build compiled without one.
//  "Shared town" is the by-hand panel for the Animal Crossing shared town's
//  store and lock (BP-ST-I19): the device test, until the gates before the
//  game (BP-ST-I9) take these steps over.
//
// SPDX-License-Identifier: AGPL-3.0-or-later

import UIKit
import ProHUD

class DriveSyncSettingView: BaseView {

    private enum Row: Int, CaseIterable {
        case account
        case enabled
        case syncNow
        case sharedTown
        case clientID
    }

    private lazy var navigationView: ASNavigationView = {
        var navigation = ASListPage.Navigation.defaultNavigation(title: "Google Drive sync",
                                                                 titleIcon: .symbolImage(R.image.icloudsync_iconSymbols()))
        navigation.enableClose = showClose
        let view = ASNavigationView(navigation)
        view.didTapClose = { [weak self] in
            guard let self = self else { return }
            self.hide()
        }
        return view
    }()

    private lazy var collectionView: UICollectionView = {
        let view = UICollectionView(frame: .zero, collectionViewLayout: createLayout())
        view.backgroundColor = .clear
        view.contentInsetAdjustmentBehavior = .never
        view.register(cellWithClass: ACEventSettingCell.self)
        view.register(supplementaryViewOfKind: UICollectionView.elementKindSectionFooter, withClass: BackgroundColorDetailFooterReusableView.self)
        view.showsVerticalScrollIndicator = false
        view.dataSource = self
        view.delegate = self
        view.isFocusable = true
        view.contentInset = .insets(bottom: UIDevice.isPad ? (R.Size.ContentInsetBottom(window: hostingWindow) + R.Size.HomeTabBarSize.height + R.Size.ContentSpaceLarge) : R.Size.ContentInsetBottom(window: hostingWindow))
        return view
    }()

    private let showClose: Bool
    private var observers: [NSObjectProtocol] = []

    required init?(parameters: Any...) {
        // `show(parameters:)` hands its own variadic list on as one element.
        let flat = parameters.flatMap { ($0 as? [Any]) ?? [$0] }
        self.showClose = flat.compactMap({ $0 as? Bool }).first ?? true
        super.init(frame: .zero)

        addSubview(navigationView)
        navigationView.snp.makeConstraints { make in
            if showClose {
                make.top.equalToSuperview().offset(R.Size.SheetGrabberTopInset)
            } else {
                make.top.equalToSuperview().offset(R.Size.ContentInsetTop(window: hostingWindow))
            }
            make.leading.trailing.equalTo(safeAreaLayoutGuide)
            make.height.equalTo(R.Size.NavigationHeight)
        }

        addSubview(collectionView)
        collectionView.snp.makeConstraints { make in
            make.top.equalTo(navigationView.snp.bottom)
            make.leading.trailing.equalTo(safeAreaLayoutGuide)
            make.bottom.equalToSuperview()
        }

        for name in [DriveSyncAccount.didChange, DriveSync.statusDidChange] {
            observers.append(NotificationCenter.default.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                self?.collectionView.reloadData()
            })
        }
    }

    convenience init(showClose: Bool = true) {
        self.init(parameters: showClose)!
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    deinit {
        observers.forEach { NotificationCenter.default.removeObserver($0) }
    }

    private func createLayout() -> UICollectionViewLayout {
        UICollectionViewCompositionalLayout { _, _ in
            let item = NSCollectionLayoutItem(layoutSize: NSCollectionLayoutSize(widthDimension: .fractionalWidth(1),
                                                                                 heightDimension: .fractionalHeight(1)))
            let group = NSCollectionLayoutGroup.horizontal(layoutSize: NSCollectionLayoutSize(widthDimension: .fractionalWidth(1),
                                                                                              heightDimension: .absolute(R.Size.ItemHeightLarge)),
                                                           subitems: [item])
            group.contentInsets = NSDirectionalEdgeInsets(top: 0,
                                                          leading: R.Size.ContentSpaceMedium,
                                                          bottom: 0,
                                                          trailing: R.Size.ContentSpaceMedium)
            let section = NSCollectionLayoutSection(group: group)
            section.interGroupSpacing = R.Size.ContentSpaceTiny
            section.contentInsets = NSDirectionalEdgeInsets(top: R.Size.ContentSpaceSmall, leading: 0, bottom: R.Size.ContentSpaceSmall, trailing: 0)
            let footer = NSCollectionLayoutBoundarySupplementaryItem(layoutSize: NSCollectionLayoutSize(widthDimension: .fractionalWidth(1),
                                                                                                        heightDimension: .estimated(120)),
                                                                     elementKind: UICollectionView.elementKindSectionFooter,
                                                                     alignment: .bottom)
            section.boundarySupplementaryItems = [footer]
            return section
        }
    }

    // MARK: What the rows say

    private var clientIDText: String {
        if GoogleClientID(DriveSyncAccount.clientIDOverride) != nil { return "Set here" }
        if DriveSyncAccount.builtInClientID != nil { return "In this build" }
        return "Not set"
    }

    private var lastSyncText: String? {
        guard let date = DriveSync.shared.lastSync else { return nil }
        let formatter = RelativeDateTimeFormatter()
        formatter.unitsStyle = .short
        return formatter.localizedString(for: date, relativeTo: Date())
    }

    private var footerText: String {
        var text = "GameCube memory cards are kept in a \"\(DriveSyncStore.rootName)\" folder in your Google Drive. Before a GameCube game starts, Manic loads the newest save from Drive; when you close the game, it sends yours. Play on one device, close the game, and continue on the other. Manic sees only the folder it created, and the last ten versions of every save stay in its history folder."
        if DriveSyncAccount.clientID == nil {
            text += "\n\nThis build has no Google client id. Paste the Client ID of the iOS OAuth client (Google Cloud console, project Manic MP) under Google client id, then sign in."
        }
        if let result = DriveSync.shared.lastResult {
            text += "\n\nLast: \(result)"
        }
        if let result = DriveSync.shared.sharedTownLastResult {
            text += "\n\nShared town: \(result)"
        }
        return text
    }

    // MARK: Actions

    private func tapAccount() {
        if DriveSyncAccount.isSignedIn {
            UIView.makeAlert(title: "Sign out of Google Drive?",
                             detail: "Saves stay on this device and in Drive. Syncing stops until you sign in again.",
                             cancelTitle: R.string.localizable.cancelTitle(),
                             confirmTitle: "Sign out",
                             confirmAction: {
                DriveSync.shared.signOut()
            })
            return
        }
        guard DriveSyncAccount.clientID != nil else {
            UIView.makeToast(message: "Set the Google client id first.", duration: 4)
            return
        }
        DriveSync.shared.signIn { error in
            if let error {
                // Closing the sign-in sheet is not worth a message.
                if (error as NSError).domain == "com.apple.AuthenticationServices.WebAuthenticationSession", (error as NSError).code == 1 { return }
                let message = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
                UIView.makeAlert(title: "Sign-in did not finish", detail: message, cancelTitle: R.string.localizable.confirmTitle())
            } else {
                UIView.makeToast(message: "Signed in. The \"\(DriveSyncStore.rootName)\" folder is in your Google Drive.", duration: 4)
            }
        }
    }

    private func tapSyncNow() {
        guard DriveSync.shared.isActive else {
            UIView.makeToast(message: DriveSyncAccount.isSignedIn ? "Turn sync on first." : "Sign in first.", duration: 3)
            return
        }
        DriveSync.shared.syncNow()
    }

    // MARK: Shared town, by hand

    private func tapSharedTown() {
        guard DriveSync.shared.isActive else {
            UIView.makeToast(message: DriveSyncAccount.isSignedIn ? "Turn sync on first." : "Sign in first.", duration: 3)
            return
        }
        let inSlot = DriveSync.shared.townCardInSlot == .shared
        let alert = UIAlertController(title: "Shared town",
                                      message: "The Animal Crossing town both devices live in. It has its own folder in Google Drive (\(DriveSyncStore.rootName)/shared-town). Its card is \(inSlot ? "in the game's slot" : "beside the game's slot; My town is in the slot").",
                                      preferredStyle: .alert)
        alert.addAction(UIAlertAction(title: "Who is playing?", style: .default) { [weak self] _ in
            self?.runSharedTown { try await DriveSyncSettingView.statusText() }
        })
        alert.addAction(UIAlertAction(title: "Take the lock", style: .default) { [weak self] _ in
            self?.takeSharedTown()
        })
        alert.addAction(UIAlertAction(title: "Load or send the town now", style: .default) { [weak self] _ in
            self?.syncSharedTown()
        })
        alert.addAction(UIAlertAction(title: "Start the shared town as a copy of My town", style: .default) { [weak self] _ in
            self?.runSharedTown {
                try await DriveSync.shared.seedSharedTownFromMine()
                    ? "The shared town starts as a copy of My town."
                    : "Nothing was copied: this device already has a shared town, or has no town to copy."
            }
        })
        alert.addAction(UIAlertAction(title: "Give the lock back", style: .default) { [weak self] _ in
            self?.runSharedTown {
                try await DriveSync.shared.releaseSharedTown()
                return "The lock was given back."
            }
        })
        alert.addAction(UIAlertAction(title: inSlot ? "Put My town back in the slot" : "Put the shared town in the slot", style: .default) { [weak self] _ in
            self?.runSharedTown {
                try await DriveSync.shared.swapTownCard(to: inSlot ? .mine : .shared)
                return inSlot ? "My town is in the game's slot." : "The shared town is in the game's slot. Take the lock before you start the game: only then is the town sent to Drive while you play."
            }
        })
        alert.addAction(UIAlertAction(title: R.string.localizable.cancelTitle(), style: .cancel))
        topViewController(in: hostingWindowScene)?.present(alert, animated: true)
    }

    /// Runs one step and shows what it said, or why it failed.
    private func runSharedTown(_ step: @escaping @MainActor () async throws -> String) {
        UIView.makeLoading(timeout: 60)
        Task { @MainActor [weak self] in
            let text: String
            do {
                text = try await step()
            } catch {
                text = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
            }
            UIView.hideLoading {
                UIView.makeAlert(title: "Shared town", detail: text, cancelTitle: R.string.localizable.confirmTitle())
                self?.collectionView.reloadData()
            }
        }
    }

    private static func time(_ date: Date?) -> String {
        guard let date else { return "an unknown time" }
        let formatter = RelativeDateTimeFormatter()
        formatter.unitsStyle = .full
        return formatter.localizedString(for: date, relativeTo: Date())
    }

    private static func sentence(_ text: String) -> String {
        text.prefix(1).uppercased() + String(text.dropFirst()) + "."
    }

    private static func statusText() async throws -> String {
        let status = try await DriveSync.shared.sharedTownStatus()
        var lines: [String] = []
        if let holder = status.holder {
            lines.append("\(holder.deviceName) is playing (last heartbeat \(time(holder.beat))\(holder.address.map { ", at \($0)" } ?? "")).")
        } else if status.holdsLock {
            lines.append("This \(UIDevice.current.model) holds the lock.")
        } else {
            lines.append("Nobody is playing.")
        }
        if let head = status.head {
            let build = head.buildStamp.map { String(format: "disc build %08X", $0) } ?? "disc build not recorded"
            lines.append("Newest town in Drive: saved \(time(head.savedAt)) by \(head.deviceName ?? "a device"), \(build).")
        } else {
            lines.append("No shared town in Drive yet.")
        }
        return lines.joined(separator: "\n\n")
    }

    private func takeSharedTown() {
        UIView.makeLoading(timeout: 60)
        Task { @MainActor [weak self] in
            do {
                let result = try await DriveSync.shared.takeSharedTown()
                UIView.hideLoading {
                    switch result {
                    case .taken:
                        UIView.makeAlert(title: "Shared town", detail: "This \(UIDevice.current.model) holds the lock. It counts for ten minutes, and for as long as the game runs after that.", cancelTitle: R.string.localizable.confirmTitle())
                    case .heldBy(let other):
                        UIView.makeAlert(title: "\(other.deviceName) is playing",
                                         detail: "Its last heartbeat was \(DriveSyncSettingView.time(other.beat)). If you take over and it is still being played there, whatever it has not sent yet splits from this town, and you will be asked which save to keep.",
                                         cancelTitle: R.string.localizable.cancelTitle(),
                                         confirmTitle: "Take over anyway",
                                         confirmAction: {
                            self?.runSharedTown {
                                if case .heldBy(let holder) = try await DriveSync.shared.takeSharedTown(takeOver: true) {
                                    return "\(holder.deviceName) took the lock first."
                                }
                                return "This \(UIDevice.current.model) took the lock over from \(other.deviceName)."
                            }
                        })
                    }
                    self?.collectionView.reloadData()
                }
            } catch {
                let text = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
                UIView.hideLoading {
                    UIView.makeAlert(title: "Shared town", detail: text, cancelTitle: R.string.localizable.confirmTitle())
                }
            }
        }
    }

    private func syncSharedTown() {
        UIView.makeLoading(timeout: 120)
        Task { @MainActor [weak self] in
            do {
                let result = try await DriveSync.shared.syncSharedTown()
                UIView.hideLoading {
                    guard case .fork(let fork) = result else {
                        UIView.makeAlert(title: "Shared town", detail: DriveSyncSettingView.sentence(DriveSync.describe(result)), cancelTitle: R.string.localizable.confirmTitle())
                        self?.collectionView.reloadData()
                        return
                    }
                    UIView.makeAlert(title: "Two different towns",
                                     detail: "This \(UIDevice.current.model) saved the town \(DriveSyncSettingView.time(fork.local.savedAt)), and \(fork.remote.deviceName) saved it \(DriveSyncSettingView.time(fork.remote.savedAt)), since the two last agreed. Keep which one? The other stays in Google Drive and can be put back.",
                                     cancelTitle: "Keep the one from \(fork.remote.deviceName)",
                                     confirmTitle: "Keep this \(UIDevice.current.model)'s",
                                     enableForceHide: false,
                                     hideAction: { type in
                        guard type != .other else { return }
                        self?.runSharedTown {
                            let kept = try await DriveSync.shared.resolveSharedTownFork(keep: type == .confirm ? .local : .remote)
                            return DriveSyncSettingView.sentence(DriveSync.describe(kept))
                        }
                    })
                }
            } catch {
                let text = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
                UIView.hideLoading {
                    UIView.makeAlert(title: "Shared town", detail: text, cancelTitle: R.string.localizable.confirmTitle())
                }
            }
        }
    }

    private func tapClientID() {
        let alert = UIAlertController(title: "Google client id",
                                      message: "The Client ID of the iOS OAuth client for com.globocodes.manicemu. It ends in .apps.googleusercontent.com. Leave empty to use the one in this build.",
                                      preferredStyle: .alert)
        alert.addTextField { field in
            field.text = DriveSyncAccount.clientIDOverride
            field.placeholder = "123456789-abc….apps.googleusercontent.com"
            field.autocapitalizationType = .none
            field.autocorrectionType = .no
            field.clearButtonMode = .whileEditing
        }
        alert.addAction(UIAlertAction(title: R.string.localizable.cancelTitle(), style: .cancel))
        alert.addAction(UIAlertAction(title: R.string.localizable.confirmTitle(), style: .default) { [weak self, weak alert] _ in
            let text = alert?.textFields?.first?.text?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            if text.isEmpty {
                DriveSyncAccount.clientIDOverride = nil
            } else if GoogleClientID(text) != nil {
                DriveSyncAccount.clientIDOverride = text
            } else {
                UIView.makeToast(message: "That does not look like a Google client id.", duration: 4)
            }
            self?.collectionView.reloadData()
        })
        topViewController(in: hostingWindowScene)?.present(alert, animated: true)
    }
}

extension DriveSyncSettingView: UICollectionViewDataSource {
    func collectionView(_ collectionView: UICollectionView, numberOfItemsInSection section: Int) -> Int {
        Row.allCases.count
    }

    func collectionView(_ collectionView: UICollectionView, cellForItemAt indexPath: IndexPath) -> UICollectionViewCell {
        let cell = collectionView.dequeueReusableCell(withClass: ACEventSettingCell.self, for: indexPath)
        cell.didSwitchValueChange = nil
        switch Row(rawValue: indexPath.row) {
        case .account:
            if DriveSyncAccount.isSignedIn {
                cell.setChevron(icon: .symbol(.personCropCircle), title: DriveSyncAccount.accountName ?? "Google account", value: "Sign out")
            } else {
                cell.setChevron(icon: .symbol(.personCropCircle), title: "Sign in with Google", value: nil)
            }
        case .enabled:
            cell.setSwitch(icon: .symbol(.arrowTriangle2Circlepath), title: "Sync GameCube saves", isOn: DriveSync.shared.isEnabled)
            cell.didSwitchValueChange = { on in
                DriveSync.shared.isEnabled = on
            }
        case .syncNow:
            cell.setChevron(icon: .symbol(.arrowUpArrowDown), title: "Sync now", value: lastSyncText)
        case .sharedTown:
            cell.setChevron(icon: .symbol(.lockRectangleStack), title: "Shared town", value: DriveSync.shared.townCardInSlot == .shared ? "In the slot" : "Beside the slot")
        case .clientID:
            cell.setChevron(icon: .symbol(.key), title: "Google client id", value: clientIDText)
        case .none:
            break
        }
        return cell
    }

    func collectionView(_ collectionView: UICollectionView, viewForSupplementaryElementOfKind kind: String, at indexPath: IndexPath) -> UICollectionReusableView {
        let footer = collectionView.dequeueReusableSupplementaryView(ofKind: kind, withClass: BackgroundColorDetailFooterReusableView.self, for: indexPath)
        footer.titleLabel.text = footerText
        return footer
    }
}

extension DriveSyncSettingView: UICollectionViewDelegate {
    func collectionView(_ collectionView: UICollectionView, didSelectItemAt indexPath: IndexPath) {
        switch Row(rawValue: indexPath.row) {
        case .account: tapAccount()
        case .syncNow: tapSyncNow()
        case .sharedTown: tapSharedTown()
        case .clientID: tapClientID()
        default: break
        }
    }
}

extension DriveSyncSettingView: ShowableView {

}
