//
//  MultiDiscBuilderView.swift
//  ManicEmu
//
//  Created by Daiuno on 2026/8/5.
//  Copyright © 2026 Manic EMU. All rights reserved.
//

import UniformTypeIdentifiers

class MultiDiscBuilderView: BaseView {
    protocol M3uItem {
        var url: URL { get set }
        var files: [URL] { get set }
    }
    
    struct CUE: M3uItem {
        var url: URL
        var files: [URL]
    }
    
    struct CHD: M3uItem {
        var url: URL
        var files: [URL]
    }
    
    struct CDI: M3uItem {
        var url: URL
        var files: [URL]
    }
    
    private var datas: [M3uItem] = [] {
        didSet {
            collectionView.reloadData()
        }
    }
    
    private enum FileType {
        case undetermined, cue, chd, cdi
    }
    
    private var fileType: FileType {
        get {
            if self.datas.count == 0 {
                return .undetermined
            } else {
                if self.datas.first!.url.pathExtension.lowercased() == "cue" {
                    return .cue
                } else if self.datas.first!.url.pathExtension.lowercased() == "chd" {
                    return .chd
                } else  {
                    return .cdi
                }
            }
        }
    }
    
    private lazy var navigationView: ASNavigationView = {
        let view = ASNavigationView(.defaultNavigation(title: R.string.localizable.multiDiscBuilder(),
                                                       titleIcon: .symbolImage(R.image.disc_iconSymbols()),
                                                       tools: [.symbolImage(R.image.ellipsis_iconSymbols())]))
        view.didTapClose = { [weak self] in
            guard let self else { return }
            guard self.datas.count > 0, !self.hasAddToLibrary else {
                self.hide()
                return
            }
            UIView.makeAlert(detail: R.string.localizable.multiDiscCloseAlert(),
                             cancelTitle: R.string.localizable.m3uFileImport(),
                             confirmTitle: R.string.localizable.multiDiscContinueClose(),
                             cancelAction: { [weak self] in
                guard let self else { return }
                //导入游戏库
                self.importGame()
                self.hide()
            }, confirmAction: { [weak self] in
                guard let self else { return }
                self.hide()
            })
        }
        
        view.didTapTools = { [weak self] _ in
            guard let self else { return }
            //more
            ChevronSheetView.show(stringOptions: [R.string.localizable.m3uFileShare()], completion: { [weak self] index in
                guard let self else { return }
                if let index {
                    //share m3u file
                    if let url = self.generateM3uFile() {
                        ShareManager.shareFile(fileUrl: url, in: self.hostingWindowScene)
                    } else {
                        UIView.makeToast(message: R.string.localizable.generateM3uFailed())
                    }
                }
            })
            
        }
        return view
    }()
    
    private lazy var collectionView: UICollectionView = {
        let view = UICollectionView(frame: .zero, collectionViewLayout: createLayout())
        view.backgroundColor = .clear
        view.contentInsetAdjustmentBehavior = .never
        view.register(cellWithClass: MultiDiscDescCollectionCell.self)
        view.register(cellWithClass: MultiDiscItemCollectionCell.self)
        view.register(cellWithClass: MultiDiscAddCollectionCell.self)
        view.showsVerticalScrollIndicator = false
        view.dataSource = self
        view.delegate = self
        view.isFocusable = true
        view.dragInteractionEnabled = true
        view.dragDelegate = self
        view.dropDelegate = self
        let bottom = (UIDevice.isPad ? (R.Size.ContentInsetBottom(window: hostingWindow) + R.Size.HomeTabBarSize.height + R.Size.ContentSpaceLarge) : R.Size.ContentInsetBottom(window: hostingWindow)) + R.Size.ItemHeightMedium + R.Size.ContentSpaceMedium
        view.contentInset = .insets(top: R.Size.ContentSpaceSmall,
                                    bottom: bottom)
        return view
    }()
    
    private lazy var addToLibraryButton: ASButtonView = {
        let view = ASButtonView(.large(title: R.string.localizable.m3uFileImport(),
                                       titleColor: R.Color.LabelPrimary.forceStyle(.dark),
                                       titleAlignment: .center,
                                       background: R.Color.Main))
        view.didTapButton = { [weak self] in
            guard let self else { return }
            self.importGame()
        }
        view.enableFocusEffects = false
        return view
    }()
    
    private var addItemText = R.string.localizable.multiDiscAddFile("ROM")
    
    private var hasAddToLibrary = false;
    
    required init?(parameters: Any...) {
        super.init(frame: .zero)
        
        addSubview(navigationView)
        navigationView.snp.makeConstraints { make in
            make.leading.trailing.equalTo(safeAreaLayoutGuide)
            make.top.equalToSuperview().offset(R.Size.SheetGrabberTopInset)
            make.height.equalTo(R.Size.NavigationHeight)
        }
        
        addSubview(collectionView)
        collectionView.snp.makeConstraints { make in
            make.top.equalTo(navigationView.snp.bottom)
            make.leading.bottom.trailing.equalToSuperview()
        }
        
        addSubview(addToLibraryButton)
        addToLibraryButton.snp.makeConstraints { make in
            make.leading.trailing.equalToSuperview().inset(R.Size.ContentSpaceHuge)
            make.height.equalTo(R.Size.ItemHeightMedium)
            make.bottom.equalToSuperview().offset(-R.Size.ContentInsetBottom(window: hostingWindow)-R.Size.ContentSpaceMedium)
        }
    }
    
    @MainActor required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }
    
    
    private func generateM3uFile() -> URL? {
        guard self.datas.count > 0 else {
            return nil
        }
        
        let m3uContent = self.datas.reduce("") { partialResult, item in
            if partialResult.isEmpty {
                return partialResult + item.url.lastPathComponent
            } else {
                return partialResult + "\n" + item.url.lastPathComponent
            }
        }
        let name = self.datas.first!.url.lastPathComponent.deletingPathExtension + ".m3u"
        let m3uUrl = URL(fileURLWithPath: R.Path.Temp.appendingPathComponent(name))
        try? FileManager.safeRemoveItem(at: m3uUrl)
        try? m3uContent.writeWithCompletePath(to: m3uUrl)
        return m3uUrl
    }
    
    private func importGame() {
        guard datas.count > 0 else {
            UIView.makeToast(message: R.string.localizable.generateM3uFailed())
            return
        }
        //导入游戏库
        if let m3uUrl = generateM3uFile() {
            var urls: [URL] = [m3uUrl]
            for item in datas {
                urls.append(item.url)
                for subItem in item.files {
                    urls.append(subItem)
                }
            }
            FilesImporter.importFiles(urls: urls, in: hostingWindowScene)
            hasAddToLibrary = true
        } else {
            UIView.makeToast(message: R.string.localizable.generateM3uFailed())
        }
    }
    
    private func createLayout() -> UICollectionViewLayout {
        let layout = UICollectionViewCompositionalLayout { [weak self] sectionIndex, env in
            guard let self else { return nil }
            //item布局
            let item = NSCollectionLayoutItem(layoutSize: NSCollectionLayoutSize(widthDimension: .fractionalWidth(1),
                                                                                 heightDimension: .fractionalHeight(1)))
            //group布局
            let height: NSCollectionLayoutDimension
            if sectionIndex == 0 {
                height = .estimated(100)
            } else if sectionIndex == self.datas.count + 1 {
                height = .estimated(R.Size.ItemHeightLarge)
            } else {
                height = .absolute(MultiDiscItemCollectionCell.CellHeight(itemCount: self.datas[sectionIndex-1].files.count))
            }
            
            let group = NSCollectionLayoutGroup.horizontal(layoutSize: NSCollectionLayoutSize(widthDimension: .fractionalWidth(1), heightDimension: height), subitems: [item])
            group.contentInsets = NSDirectionalEdgeInsets(top: 0,
                                                            leading: R.Size.ContentSpaceMedium,
                                                            bottom: 0,
                                                            trailing: R.Size.ContentSpaceMedium)
            
            //section布局
            let section = NSCollectionLayoutSection(group: group)
            section.contentInsets = NSDirectionalEdgeInsets(top: 0, leading: 0, bottom: R.Size.ContentSpaceSmall, trailing: 0)
            return section
        }
        return layout
    }
}

extension MultiDiscBuilderView: UICollectionViewDataSource {
    func numberOfSections(in collectionView: UICollectionView) -> Int {
        return 1 + datas.count + 1
    }
    
    func collectionView(_ collectionView: UICollectionView, numberOfItemsInSection section: Int) -> Int {
        return 1
    }
    
    func collectionView(_ collectionView: UICollectionView, cellForItemAt indexPath: IndexPath) -> UICollectionViewCell {
        if indexPath.section == 0 {
            let cell = collectionView.dequeueReusableCell(withClass: MultiDiscDescCollectionCell.self, for: indexPath)
            return cell
        } else if indexPath.section == datas.count + 1 {
            //添加文件按钮
            let cell = collectionView.dequeueReusableCell(withClass: MultiDiscAddCollectionCell.self, for: indexPath)
            cell.titleLabel.text = addItemText
            return cell
        } else {
            let cell = collectionView.dequeueReusableCell(withClass: MultiDiscItemCollectionCell.self, for: indexPath)
            cell.setData(index: indexPath.section, item: datas[indexPath.section-1])
            cell.deleteIcon.addTapGesture { [weak self] gesture in
                guard let self else { return }
                self.datas.remove(at: indexPath.section-1)
                self.collectionView.reloadData()
                if self.datas.count == 0 {
                    self.addItemText = R.string.localizable.multiDiscAddFile("ROM")
                }
            }
            return cell
        }
    }
    
}

extension MultiDiscBuilderView: UICollectionViewDelegate {
    func collectionView(_ collectionView: UICollectionView, shouldSelectItemAt indexPath: IndexPath) -> Bool {
        return indexPath.section == datas.count + 1
    }
    
    func collectionView(_ collectionView: UICollectionView, didSelectItemAt indexPath: IndexPath) {
        if indexPath.section == datas.count + 1 {
            let supportedType: [UTType]
            if let cue = UTType(filenameExtension: "cue"), let bin = UTType(filenameExtension: "bin"), let chd = UTType(filenameExtension: "chd"), let cdi = UTType(filenameExtension: "cdi") {
                switch self.fileType {
                case .undetermined:
                    supportedType = [cue, bin, chd, cdi]
                case .cue:
                    supportedType = [cue, bin]
                case .chd:
                    supportedType = [chd]
                case .cdi:
                    supportedType = [cdi]
                }
                FilesImporter.shared.presentImportController(supportedTypes: supportedType, manualHandle: { [weak self] urls in
                    guard let self else { return }
                    let isCue = urls.contains(where: { $0.url?.pathExtension.lowercased() == "cue" })
                    let isChd = urls.contains(where: { $0.url?.pathExtension.lowercased() == "chd" })
                    let isCdi = urls.contains(where: { $0.url?.pathExtension.lowercased() == "cdi" })
                    if (isCue || urls.contains(where: { $0.url?.pathExtension.lowercased() == "bin" })) && (isChd || isCdi) {
                        UIView.makeToast(message: R.string.localizable.multiDiscImportErrorConflict())
                        return
                    }
                    let urls = urls.sorted(by: { $0.path < $1.path })
                    if isCue {
                        let (_, errors, cueItems) = FilesImporter.handleMultiFiles(urls: urls)
                        if errors.count > 0 {
                            UIView.makeAlert(detail: errors.reduce("", { $0 + $1.localizedDescription + "\n"}))
                        }
                        var cues = [CUE]()
                        if cueItems.count > 0 {
                            for item in cueItems {
                                let tempCueUrl = URL(fileURLWithPath: R.Path.Temp.appendingPathComponent(item.url.lastPathComponent))
                                try? FileManager.safeCopyItem(at: item.url, to: tempCueUrl)
                                var bins = [URL]()
                                for binUrl in item.files {
                                    let tempBinUrl = URL(fileURLWithPath: R.Path.Temp.appendingPathComponent(binUrl.lastPathComponent))
                                    try? FileManager.safeCopyItem(at: binUrl, to: tempBinUrl, shouldReplace: true)
                                    bins.append(tempBinUrl)
                                }
                                cues.append(CUE(url: tempCueUrl, files: bins))
                            }
                            self.addItemText = R.string.localizable.multiDiscAddFile(".cue .bin")
                            self.datas.append(contentsOf: cues)
                            self.collectionView.reloadData()
                        }
                    } else if isChd {
                        var chds = [CHD]()
                        for url in urls {
                            let tempChdUrl = URL(fileURLWithPath: R.Path.Temp.appendingPathComponent(url.lastPathComponent))
                            try? FileManager.safeCopyItem(at: url, to: tempChdUrl, shouldReplace: true)
                            chds.append(CHD(url: tempChdUrl, files: []))
                        }
                        self.datas.append(contentsOf: chds)
                        self.addItemText = R.string.localizable.multiDiscAddFile(".chd")
                        self.collectionView.reloadData()
                    } else if isCdi {
                        var cdis = [CDI]()
                        for url in urls {
                            let tempChdUrl = URL(fileURLWithPath: R.Path.Temp.appendingPathComponent(url.lastPathComponent))
                            try? FileManager.safeCopyItem(at: url, to: tempChdUrl, shouldReplace: true)
                            cdis.append(CDI(url: tempChdUrl, files: []))
                        }
                        self.datas.append(contentsOf: cdis)
                        self.addItemText = R.string.localizable.multiDiscAddFile(".cdi")
                        self.collectionView.reloadData()
                    } else {
                        UIView.makeToast(message: R.string.localizable.multiDiscImportErrorMissing())
                    }
                }
            }, in: hostingWindowScene)
        }
    }
}

extension MultiDiscBuilderView: UICollectionViewDragDelegate, UICollectionViewDropDelegate {
    func enableDragAndDrop(indexPath: IndexPath) -> Bool {
        return indexPath.section > 0 && indexPath.section < datas.count + 1
    }
    
    func collectionView(_ collectionView: UICollectionView, itemsForBeginning session: any UIDragSession, at indexPath: IndexPath) -> [UIDragItem] {
        guard enableDragAndDrop(indexPath: indexPath) else { return [] }
        let item = datas[indexPath.section-1]
        let itemProvider = NSItemProvider(object: item.url.path as NSString)
        let dragItem = UIDragItem(itemProvider: itemProvider)
        dragItem.localObject = item
        return [dragItem]
    }
    
    func collectionView(_ collectionView: UICollectionView,
                        performDropWith coordinator: UICollectionViewDropCoordinator) {
        guard let destinationIndexPath = coordinator.destinationIndexPath,
              enableDragAndDrop(indexPath: destinationIndexPath) else { return }
        
        coordinator.items.forEach { dropItem in
            guard let sourceIndexPath = dropItem.sourceIndexPath,
                  enableDragAndDrop(indexPath: sourceIndexPath) else { return }
            
            datas.swapAt(sourceIndexPath.section-1, destinationIndexPath.section-1)
            collectionView.reloadSections([sourceIndexPath.section, destinationIndexPath.section])
            coordinator.drop(dropItem.dragItem, toItemAt: destinationIndexPath)
        }
    }
    
    func collectionView(_ collectionView: UICollectionView,
                        canHandle session: UIDropSession) -> Bool {
        return session.localDragSession != nil
    }
    
    func collectionView(_ collectionView: UICollectionView,
                        dropSessionDidUpdate session: UIDropSession,
                        withDestinationIndexPath destinationIndexPath: IndexPath?) -> UICollectionViewDropProposal {
        guard let indexPath = destinationIndexPath, indexPath.section > 0 else {
            return UICollectionViewDropProposal(operation: .forbidden)
        }
        return UICollectionViewDropProposal(operation: .move, intent: .insertAtDestinationIndexPath)
    }
    
}

extension MultiDiscBuilderView: ShowableView {
    
}
