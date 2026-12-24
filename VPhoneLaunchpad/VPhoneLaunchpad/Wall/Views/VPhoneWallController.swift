import AppKit
import Observation
import VPhoneInterfaceKit

/// RicoRunner-style multi-device grid wall view controller.
final class VPhoneWallController: VPhoneViewController, NSCollectionViewDataSource, NSCollectionViewDelegateFlowLayout {
    typealias Path = VPhoneLaunchpadMachinePath

    private let model: VPhoneLaunchpadModel
    private var displayedMachines: [VPhoneLaunchpadMachine] = []
    private var focusWindows: [Path: VPhoneWallFocusWindowController] = [:]

    private lazy var toolbarBar = VPhoneWallToolbarView(actions: .init(
        onToggleSync: { [weak self] on in self?.wall.sync.isSyncEnabled = on },
        onSelectRunning: { [weak self] in self?.selectAllRunning() },
        onClearSelection: { [weak self] in self?.wall.sync.clearSelection() },
        onBatchStart: { [weak self] in self?.batchStart() },
        onPauseAll: { [weak self] in Task { await self?.wall.pauseAllRunning() } },
        onResumeAll: { [weak self] in Task { await self?.wall.resumeAllPaused() } },
        onBatchStop: { [weak self] in self?.batchStop() },
        onBatchInstallIPA: { [weak self] in self?.presentBatchIPASheet(preselectedIPA: nil) },
        onBatchSnapshotRevert: { [weak self] in self?.presentBatchSnapshotSheet() },
        onCancelQueue: { [weak self] in self?.wall.bootQueue.cancelAll() },
        onSearchChanged: { [weak self] text in self?.wall.searchText = text },
        onFilterChanged: { [weak self] filter in self?.wall.filter = filter },
        onCardWidthChanged: { [weak self] width in self?.wall.cardWidth = width },
        onReservedMBChanged: { [weak self] mb in self?.wall.resourceGuard.reservedHostMB = mb },
        onBootConcurrencyChanged: { [weak self] count in self?.wall.bootQueue.maxConcurrent = count },
    ))

    private let scrollView = NSScrollView()
    private let collectionView = NSCollectionView()
    private let flowLayout = NSCollectionViewFlowLayout()
    private let emptyView = VPhoneEmptyStateView(
        String(localized: "No Machines"),
        symbol: "rectangle.grid.2x2",
        message: String(localized: "Create a machine or adjust your filter to populate the Device Wall."),
    )
    private let switcher = VPhoneSwitcherView()

    init(model: VPhoneLaunchpadModel) {
        self.model = model
        super.init()
    }

    private var wall: VPhoneWallSessionStore {
        model.wall
    }

    private var library: VPhoneLaunchpadMachineLibrary {
        model.machines
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        buildLayout()
        observe { $0.refreshUI() }
    }

    override func viewDidLayout() {
        super.viewDidLayout()
        updateVisibleCardsForPacer()
    }

    private func buildLayout() {
        flowLayout.minimumInteritemSpacing = 12
        flowLayout.minimumLineSpacing = 12
        flowLayout.sectionInset = NSEdgeInsets(top: 12, left: 12, bottom: 12, right: 12)

        collectionView.collectionViewLayout = flowLayout
        collectionView.dataSource = self
        collectionView.delegate = self
        collectionView.isSelectable = false
        collectionView.backgroundColors = [.clear]
        collectionView.register(VPhoneWallCardItem.self, forItemWithIdentifier: VPhoneWallCardItem.reuseIdentifier)

        scrollView.documentView = collectionView
        scrollView.hasVerticalScroller = true
        scrollView.drawsBackground = false
        scrollView.contentView.postsBoundsChangedNotifications = true
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(scrollBoundsChanged),
            name: NSView.boundsDidChangeNotification,
            object: scrollView.contentView,
        )

        let stack = VPhoneStackView.vertical(spacing: 0, [])
        stack.addFullWidth(toolbarBar)
        stack.addFullWidth(switcher)
        switcher.setContentHuggingPriority(.init(1), for: .vertical)

        // Respect the unified transparent titlebar/toolbar area.
        let container = NSView()
        container.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(container)
        let area = view.safeAreaLayoutGuide
        NSLayoutConstraint.activate([
            container.topAnchor.constraint(equalTo: area.topAnchor),
            container.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            container.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            container.bottomAnchor.constraint(equalTo: view.bottomAnchor),
        ])
        container.embed(stack)
    }

    @objc private func scrollBoundsChanged() {
        updateVisibleCardsForPacer()
    }

    // MARK: - Reactive UI Update

    private func refreshUI() {
        let machines = wall.filteredMachines()
        let allMachines = library.machines
        let runningCount = allMachines.count { library.state(of: $0.path) == .running && !wall.pausedMachines.contains($0.path) }
        let pausedCount = wall.pausedMachines.count
        let stoppedCount = allMachines.count { library.state(of: $0.path) == .stopped }

        toolbarBar.update(
            committedMB: wall.committedMemoryMB,
            budgetMB: wall.resourceGuard.budgetMB,
            hostTotalMB: wall.resourceGuard.hostTotalMB,
            reservedMB: wall.resourceGuard.reservedHostMB,
            activeBoots: wall.bootQueue.activeCount,
            queuedBoots: wall.bootQueue.queuedCount,
            maxConcurrentBoots: wall.bootQueue.maxConcurrent,
            isSyncEnabled: wall.sync.isSyncEnabled,
            selectedCount: wall.sync.selectedTargets.count,
            runningCount: runningCount,
            pausedCount: pausedCount,
            stoppedCount: stoppedCount,
            cardWidth: wall.cardWidth,
            filter: wall.filter,
        )

        // Touch observed properties so every card refreshes when phases/telemetry/sync change.
        _ = wall.endpoints
        _ = wall.pausedMachines
        _ = wall.telemetry
        _ = wall.bootErrors
        _ = wall.bootQueue.pending
        _ = wall.bootQueue.bootingStages
        _ = wall.sync.selectedTargets
        _ = wall.sync.activeLeader
        _ = wall.sync.ripples
        _ = wall.pacer.profiles
        _ = library.panicked

        let sizeChanged = abs(flowLayout.itemSize.width - wall.cardWidth) > 0.5
        if sizeChanged {
            flowLayout.itemSize = cardSize(forWidth: wall.cardWidth)
            flowLayout.invalidateLayout()
        }

        if machines.isEmpty {
            displayedMachines = []
            switcher.show(emptyView)
            wall.pacer.setVisibleCards([])
            return
        }

        switcher.show(scrollView)
        let oldIDs = displayedMachines.map(\.path)
        let newIDs = machines.map(\.path)
        displayedMachines = machines
        if oldIDs != newIDs {
            collectionView.reloadData()
        } else {
            for indexPath in collectionView.indexPathsForVisibleItems() {
                if let item = collectionView.item(at: indexPath) as? VPhoneWallCardItem,
                   displayedMachines.indices.contains(indexPath.item)
                {
                    configure(item, for: displayedMachines[indexPath.item])
                }
            }
        }
        updateVisibleCardsForPacer()
    }

    private func cardSize(forWidth width: CGFloat) -> NSSize {
        let screenHeight = (width * 1.85).rounded()
        return NSSize(width: width, height: screenHeight + 60)
    }

    private func updateVisibleCardsForPacer() {
        let visiblePaths: Set<Path> = Set(collectionView.indexPathsForVisibleItems().compactMap { idx in
            displayedMachines.indices.contains(idx.item) ? displayedMachines[idx.item].path : nil
        })
        wall.pacer.setVisibleCards(visiblePaths)
    }

    // MARK: - NSCollectionViewDataSource & FlowLayout

    func collectionView(_: NSCollectionView, numberOfItemsInSection _: Int) -> Int {
        displayedMachines.count
    }

    func collectionView(_ collectionView: NSCollectionView, itemForRepresentedObjectAt indexPath: IndexPath) -> NSCollectionViewItem {
        let raw = collectionView.makeItem(withIdentifier: VPhoneWallCardItem.reuseIdentifier, for: indexPath)
        if let card = raw as? VPhoneWallCardItem, displayedMachines.indices.contains(indexPath.item) {
            configure(card, for: displayedMachines[indexPath.item])
        }
        return raw
    }

    func collectionView(_: NSCollectionView, layout _: NSCollectionViewLayout, sizeForItemAt _: IndexPath) -> NSSize {
        cardSize(forWidth: wall.cardWidth)
    }

    private func configure(_ card: VPhoneWallCardItem, for machine: VPhoneLaunchpadMachine) {
        let path = machine.path
        let phase = wall.phase(of: path)
        let streamProfile = wall.pacer.profile(for: path)

        card.configure(
            machine: machine,
            phase: phase,
            telemetry: wall.telemetry[path],
            bootError: wall.bootErrors[path],
            isSelected: wall.sync.isSelected(path),
            isSyncEnabled: wall.sync.isSyncEnabled,
            isLeader: wall.sync.activeLeader == path,
            ripple: wall.sync.ripples[path],
            streamProfile: streamProfile,
            callbacks: .init(
                onToggleSelect: { [weak self] selected in
                    self?.wall.sync.setSelected(selected, for: path)
                },
                onStart: { [weak self] in
                    self?.startWithGuard([path])
                },
                onCancelQueue: { [weak self] in
                    self?.wall.bootQueue.cancel(path)
                },
                onPauseOrResume: { [weak self] in
                    guard let self else { return }
                    Task {
                        if self.wall.pausedMachines.contains(path) {
                            _ = await self.wall.resumeMachine(path)
                        } else {
                            _ = await self.wall.pauseMachine(path)
                        }
                    }
                },
                onStop: { [weak self] in
                    Task { await self?.wall.stopMachines([path]) }
                },
                onHome: { [weak self] in
                    guard let self else { return }
                    let targets = self.wall.sync.resolvedTargets(origin: path, eligibleRunning: self.wall.eligibleSyncRunningPaths)
                    self.wall.inputRouter.sendButton("home", targets: targets)
                },
                onFocus: { [weak self] in
                    self?.openFocusWindow(for: path)
                },
                onSwitchToWall: { [weak self] in
                    Task { await self?.wall.switchToWallMode(path) }
                },
                onOpenConsole: { [weak self] in
                    self?.model.machineSheetRequest = .console(path)
                },
                onHover: { [weak self] hovering in
                    self?.wall.pacer.setHovered(hovering ? path : nil)
                },
                onTouchBegin: { [weak self] pt in
                    guard let self else { return }
                    let targets = self.wall.sync.resolvedTargets(origin: path, eligibleRunning: self.wall.eligibleSyncRunningPaths)
                    self.wall.sync.activeLeader = path
                    self.wall.pacer.setInteracting(Set(targets))
                    self.wall.sync.flashRipples(on: targets, excluding: path, at: pt)
                    self.wall.inputRouter.beginTouch(at: pt, targets: targets)
                },
                onTouchMove: { [weak self] pt in
                    self?.wall.inputRouter.moveTouch(to: pt)
                },
                onTouchEnd: { [weak self] pt in
                    self?.wall.inputRouter.endTouch(at: pt)
                    self?.wall.pacer.setInteracting([])
                    if self?.wall.sync.activeLeader == path {
                        self?.wall.sync.activeLeader = nil
                    }
                },
                onScroll: { [weak self] ph, dx, dy, pt in
                    guard let self else { return }
                    let targets = self.wall.sync.resolvedTargets(origin: path, eligibleRunning: self.wall.eligibleSyncRunningPaths)
                    self.wall.inputRouter.sendScroll(phase: ph, dx: dx, dy: dy, at: pt, targets: targets)
                },
                onDropIPA: { [weak self] url in
                    self?.presentBatchIPASheet(preselectedIPA: url, explicitTargets: [path])
                },
                onMetrics: { [weak self] fps, w, h, tr in
                    self?.wall.updateStreamTelemetry(for: path, fps: fps, sourceWidth: w, sourceHeight: h, transport: tr)
                },
                contextMenuProvider: { [weak self] in
                    self?.contextMenu(for: machine) ?? []
                },
            ),
        )
    }

    // MARK: - Actions & Sheets

    private func openFocusWindow(for path: Path) {
        if let existing = focusWindows[path] {
            existing.window?.makeKeyAndOrderFront(nil)
            return
        }
        let controller = VPhoneWallFocusWindowController(model: model, machine: path) { [weak self] closed in
            self?.focusWindows.removeValue(forKey: closed)
        }
        focusWindows[path] = controller
        controller.showWindow(nil)
    }

    private func selectAllRunning() {
        let running = library.machines.map(\.path).filter { library.state(of: $0) == .running }
        wall.sync.selectAll(running)
    }

    private func chosenBatchTargets(fallback: [Path]) -> [Path] {
        let selected = library.machines.map(\.path).filter { wall.sync.isSelected($0) }
        return selected.isEmpty ? fallback : selected
    }

    private func batchStart() {
        let stopped = library.machines.map(\.path).filter { library.state(of: $0) == .stopped }
        let targets = chosenBatchTargets(fallback: stopped).filter { library.state(of: $0) == .stopped }
        startWithGuard(targets)
    }

    private func batchStop() {
        let active = library.machines.map(\.path).filter {
            library.state(of: $0) == .running || wall.bootQueue.isTracked($0)
        }
        let targets = chosenBatchTargets(fallback: active)
        Task { await wall.stopMachines(targets) }
    }

    private func startWithGuard(_ targets: [Path]) {
        guard !targets.isEmpty else { return }
        let decision = wall.requestStart(targets, force: false)
        guard case let .block(projectedMB, budgetMB, topConsumers) = decision else { return }

        let projectedGB = String(format: "%.1f GB", Double(projectedMB) / 1024.0)
        let budgetGB = String(format: "%.1f GB", Double(budgetMB) / 1024.0)
        let topList = topConsumers.map { "\($0.machine.name) (\(String(format: "%.1f", Double($0.memoryMB) / 1024.0)) GB)" }.joined(separator: ", ")
        let detail = topList.isEmpty
            ? String(localized: "Projected VM memory (\(projectedGB)) exceeds the safety limit (\(budgetGB)).")
            : String(localized: "Projected VM memory (\(projectedGB)) exceeds the safety limit (\(budgetGB)). Largest active VMs: \(topList).")

        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = String(localized: "Host Memory Limit Reached")
        alert.informativeText = detail
        alert.addButton(withTitle: String(localized: "Cancel"))
        alert.addButton(withTitle: String(localized: "Pause Active VMs & Start"))
        alert.addButton(withTitle: String(localized: "Force Start Anyway"))

        guard let win = view.window else { return }
        alert.beginSheetModal(for: win) { [weak self] response in
            guard let self else { return }
            switch response {
            case .alertSecondButtonReturn:
                Task {
                    await self.wall.pauseAllRunning()
                    _ = self.wall.requestStart(targets, force: true)
                }
            case .alertThirdButtonReturn:
                _ = self.wall.requestStart(targets, force: true)
            default:
                break
            }
        }
    }

    private func presentBatchIPASheet(preselectedIPA: URL?, explicitTargets: [Path]? = nil) {
        let running = library.machines.map(\.path).filter {
            library.state(of: $0) == .running && !wall.pausedMachines.contains($0)
        }
        let targets = explicitTargets ?? chosenBatchTargets(fallback: running).filter {
            library.state(of: $0) == .running && !wall.pausedMachines.contains($0)
        }
        guard !targets.isEmpty, let win = view.window else { return }
        let sheet = VPhoneWallBatchIPASheet(wall: wall, targets: targets, preselectedIPA: preselectedIPA)
        win.present(sheet)
    }

    private func presentBatchSnapshotSheet() {
        let all = library.machines.map(\.path)
        let targets = chosenBatchTargets(fallback: all)
        guard !targets.isEmpty, let win = view.window else { return }
        let sheet = VPhoneWallBatchSnapshotSheet(wall: wall, targets: targets)
        win.present(sheet)
    }

    private func contextMenu(for machine: VPhoneLaunchpadMachine) -> [NSMenuItem] {
        let path = machine.path
        var items: [NSMenuItem] = []
        if wall.endpoints[path] != nil {
            items.append(VPhoneMenuItem(String(localized: "Open Focus Window")) { [weak self] in
                self?.openFocusWindow(for: path)
            })
        }
        if library.state(of: path) == .running {
            let isPaused = wall.pausedMachines.contains(path)
            items.append(VPhoneMenuItem(isPaused ? String(localized: "Resume") : String(localized: "Pause (Reclaim RAM)")) { [weak self] in
                Task {
                    if isPaused {
                        _ = await self?.wall.resumeMachine(path)
                    } else {
                        _ = await self?.wall.pauseMachine(path)
                    }
                }
            })
            items.append(VPhoneMenuItem(String(localized: "Reclaim Memory Now")) { [weak self] in
                Task { await self?.wall.reclaimMemoryNow(path) }
            })
            items.append(.separator())
        }
        items += VPhoneLaunchpadMachineActions.items(model: model, machines: [machine])
        return items
    }
}
