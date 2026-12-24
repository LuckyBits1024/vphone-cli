import AppKit
import Observation
import VPhoneInterfaceKit

/// RicoRunner-aligned Device Wall controller:
/// - Full-bleed left collapsible sidebar (`VPhoneWallSidebarView`) rising behind
///   macOS traffic lights, with grouped instance list and pinned bottom-left
///   CPU / RAM / Disk resource usage panel
/// - Full-height 1px warm vertical divider
/// - Right dot-grid canvas (`VPhoneWallDotGridView`) with single-row header,
///   floating policy strip directly on the canvas, RicoRunner-style empty state
///   for 0 active instances, and floating phone cards for running/paused instances.
final class VPhoneWallController: VPhoneViewController, NSCollectionViewDataSource, NSCollectionViewDelegateFlowLayout {
    typealias Path = VPhoneLaunchpadMachinePath

    private let model: VPhoneLaunchpadModel
    private var activeCanvasMachines: [VPhoneLaunchpadMachine] = []
    private var focusWindows: [Path: VPhoneWallFocusWindowController] = [:]
    private var isSidebarVisible = true
    private var sidebarWidthConstraint: NSLayoutConstraint?
    private var policyPopover: NSPopover?

    private lazy var sidebarView = VPhoneWallSidebarView(actions: .init(
        onToggleSidebar: { [weak self] in self?.toggleSidebar() },
        onNewMachine: { [weak self] in self?.model.machineSheetRequest = .newMachine },
        onStartMachine: { [weak self] path in self?.startWithGuard([path]) },
        onPauseOrResume: { [weak self] path in self?.togglePause(path) },
        onStopMachine: { [weak self] path in Task { await self?.wall.stopMachines([path]) } },
        onCancelQueue: { [weak self] path in self?.wall.bootQueue.cancel(path) },
        onSelectMachine: { [weak self] path in self?.library.selection = [path] },
        onToggleSyncSelect: { [weak self] path, on in self?.wall.sync.setSelected(on, for: path) },
        onFocusMachine: { [weak self] path in self?.openFocusWindow(for: path) },
        contextMenuProvider: { [weak self] machine in self?.contextMenu(for: machine) ?? [] },
    ))

    private lazy var headerBar = VPhoneWallToolbarView(actions: .init(
        onToggleSidebar: { [weak self] in self?.toggleSidebar() },
        onSwitchToList: { [weak self] in self?.model.wall.viewMode = .list },
        onOpenPanel: { [weak self] panel in self?.model.present(panel) },
        onToggleSync: { [weak self] on in self?.wall.sync.isSyncEnabled = on },
        onSelectRunning: { [weak self] in self?.selectAllRunning() },
        onClearSelection: { [weak self] in self?.wall.sync.clearSelection() },
        onBatchStart: { [weak self] in self?.batchStart() },
        onPauseAll: { [weak self] in Task { await self?.wall.pauseAllRunning() } },
        onResumeAll: { [weak self] in Task { await self?.wall.resumeAllPaused() } },
        onBatchStop: { [weak self] in self?.batchStop() },
        onBatchInstallIPA: { [weak self] in self?.presentBatchIPASheet(preselectedIPA: nil) },
        onBatchSnapshotRevert: { [weak self] in self?.presentBatchSnapshotSheet() },
        onOpenPolicyPopover: { [weak self] anchor in self?.openPolicyPopover(relativeTo: anchor) },
        onCardWidthChanged: { [weak self] width in self?.wall.cardWidth = width },
        onOpenFirstFocus: { [weak self] in self?.openFirstRunningFocus() },
        onToggleAppearance: { [weak self] in self?.toggleWindowAppearance() },
    ))

    private let dotCanvas = VPhoneWallDotGridView()
    private let policyButton = NSButton(frame: .zero)
    private let queueLabel = NSTextField(labelWithString: "")
    private let cancelQueueButton = VPhoneButton("取消排队", look: .borderless)
    private let scrollView = NSScrollView()
    private let collectionView = NSCollectionView()
    private let flowLayout = NSCollectionViewFlowLayout()
    private let emptyCanvasView = NSView()
    private let switcher = VPhoneSwitcherView()
    private let sidebarDivider = VPhoneWallDivider(vertical: true)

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
        // Collection view for active running/paused/booting cards
        flowLayout.minimumInteritemSpacing = 18
        flowLayout.minimumLineSpacing = 18
        flowLayout.sectionInset = NSEdgeInsets(top: 12, left: 18, bottom: 18, right: 18)

        collectionView.collectionViewLayout = flowLayout
        collectionView.dataSource = self
        collectionView.delegate = self
        collectionView.isSelectable = false
        collectionView.backgroundColors = [.clear]
        collectionView.register(VPhoneWallCardItem.self, forItemWithIdentifier: VPhoneWallCardItem.reuseIdentifier)

        scrollView.documentView = collectionView
        scrollView.hasVerticalScroller = true
        scrollView.drawsBackground = false
        scrollView.contentView.drawsBackground = false
        scrollView.contentView.postsBoundsChangedNotifications = true
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(scrollBoundsChanged),
            name: NSView.boundsDidChangeNotification,
            object: scrollView.contentView,
        )

        // Centered RicoRunner-style empty canvas state
        buildEmptyCanvasState()

        // Floating single-line policy strip right on the dot-grid canvas
        policyButton.isBordered = false
        policyButton.alignment = .left
        policyButton.target = self
        policyButton.action = #selector(policyButtonClicked)
        policyButton.toolTip = "点击调整内存安全上限与冷启动并发数"

        queueLabel.font = .monospacedDigitSystemFont(ofSize: 11, weight: .regular)
        queueLabel.textColor = .systemOrange
        queueLabel.isHidden = true

        cancelQueueButton.small()
        cancelQueueButton.contentTintColor = .systemOrange
        cancelQueueButton.isHidden = true
        cancelQueueButton.onPress = { [weak self] in self?.wall.bootQueue.cancelAll() }

        let policyRow = VPhoneStackView.horizontal(spacing: 8, insets: NSEdgeInsets(top: 10, left: 16, bottom: 4, right: 16), [
            policyButton,
            NSView().flexibleWidth(),
            queueLabel,
            cancelQueueButton,
        ])

        let canvasStack = VPhoneStackView.vertical(spacing: 0, [])
        canvasStack.addFullWidth(policyRow)
        canvasStack.addFullWidth(switcher)
        switcher.setContentHuggingPriority(.init(1), for: .vertical)
        dotCanvas.embed(canvasStack)

        // Right pane = top single-row headerBar + dotCanvas
        let rightStack = VPhoneStackView.vertical(spacing: 0, [])
        rightStack.addFullWidth(headerBar)
        rightStack.addFullWidth(dotCanvas)
        dotCanvas.setContentHuggingPriority(.init(1), for: .vertical)

        // Full-bleed split container rising all the way to window top (behind traffic lights)
        for part in [sidebarView, sidebarDivider, rightStack] {
            part.translatesAutoresizingMaskIntoConstraints = false
            view.addSubview(part)
            part.topAnchor.constraint(equalTo: view.topAnchor).isActive = true
            part.bottomAnchor.constraint(equalTo: view.bottomAnchor).isActive = true
        }
        let widthConstraint = sidebarView.widthAnchor.constraint(equalToConstant: 236)
        sidebarWidthConstraint = widthConstraint
        NSLayoutConstraint.activate([
            sidebarView.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            widthConstraint,
            sidebarDivider.leadingAnchor.constraint(equalTo: sidebarView.trailingAnchor),
            rightStack.leadingAnchor.constraint(equalTo: sidebarDivider.trailingAnchor),
            rightStack.trailingAnchor.constraint(equalTo: view.trailingAnchor),
        ])
    }

    private func buildEmptyCanvasState() {
        let icon = NSImageView(image: .symbol("iphone", label: "设备"))
        icon.symbolConfiguration = .init(pointSize: 40, weight: .ultraLight)
        icon.contentTintColor = .tertiaryLabelColor

        let title = NSTextField(labelWithString: "没有运行中的实例")
        title.font = .systemFont(ofSize: 15, weight: .semibold)
        title.textColor = .labelColor
        title.alignment = .center

        let subtitle = NSTextField(wrappingLabelWithString: "在侧栏启动一个实例，它的屏幕会出现在这里。停止的实例只列在侧栏里。")
        subtitle.font = .systemFont(ofSize: 12)
        subtitle.textColor = .secondaryLabelColor
        subtitle.alignment = .center
        subtitle.width(260)

        let stack = VPhoneStackView.vertical(spacing: 10, alignment: .centerX, [icon, title, subtitle])
        emptyCanvasView.embedCentered(stack, margin: 24)
    }

    @objc private func scrollBoundsChanged() {
        updateVisibleCardsForPacer()
    }

    @objc private func policyButtonClicked() {
        openPolicyPopover(relativeTo: policyButton)
    }

    private func toggleSidebar() {
        isSidebarVisible.toggle()
        sidebarView.isHidden = !isSidebarVisible
        sidebarDivider.isHidden = !isSidebarVisible
        sidebarWidthConstraint?.constant = isSidebarVisible ? 236 : 0
        headerBar.setSidebarCollapsed(!isSidebarVisible)
    }

    private func toggleWindowAppearance() {
        guard let win = view.window else { return }
        let isDark = win.effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
        win.appearance = NSAppearance(named: isDark ? .aqua : .darkAqua)
        view.needsDisplay = true
        dotCanvas.needsDisplay = true
        sidebarView.needsDisplay = true
        headerBar.needsDisplay = true
        sidebarDivider.needsDisplay = true
        for item in collectionView.visibleItems() {
            if let card = item as? VPhoneWallCardItem {
                card.refreshAppearance()
            }
        }
    }

    // MARK: - Reactive UI Update

    private func refreshUI() {
        let allMachines = library.machines

        // Touch observed properties so updates propagate cleanly.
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
        _ = wall.systemMetrics.snapshot
        _ = library.panicked
        _ = library.startedAt
        let hostNeedsAttention = model.hostNeedsAttention
        let bundleNeedsAttention = model.bundleNeedsAttention

        var phases: [Path: VPhoneWallMachinePhase] = [:]
        var runningCount = 0
        var pausedCount = 0
        var stoppedCount = 0
        var wallMemMB = 0
        var otherMemMB = 0
        var activeOnCanvas: [VPhoneLaunchpadMachine] = []

        for machine in allMachines {
            let phase = wall.phase(of: machine.path)
            phases[machine.path] = phase
            let effectiveMB = wall.telemetry[machine.path]?.currentMemoryMB ?? machine.memoryMB
            switch phase {
            case .stopped:
                stoppedCount += 1
            case .paused:
                pausedCount += 1
                otherMemMB += effectiveMB
                activeOnCanvas.append(machine)
            case let .running(mode):
                runningCount += 1
                if case .wall = mode {
                    wallMemMB += effectiveMB
                } else {
                    otherMemMB += effectiveMB
                }
                activeOnCanvas.append(machine)
            case .queued, .booting:
                wallMemMB += effectiveMB
                activeOnCanvas.append(machine)
            case .panicked:
                otherMemMB += effectiveMB
                activeOnCanvas.append(machine)
            }
        }

        // Left sidebar + pinned CPU / RAM / Disk telemetry footer
        sidebarView.update(
            machines: allMachines,
            phases: phases,
            selectedTargets: wall.sync.selectedTargets,
            isSyncEnabled: wall.sync.isSyncEnabled,
            startedAt: library.startedAt,
            wallMemoryMB: wallMemMB,
            otherMemoryMB: otherMemMB,
            activeBoots: wall.bootQueue.activeCount,
            queuedBoots: wall.bootQueue.queuedCount,
            metrics: wall.systemMetrics.snapshot,
        )

        // Right single-row header
        headerBar.update(
            isSyncEnabled: wall.sync.isSyncEnabled,
            selectedCount: wall.sync.selectedTargets.count,
            runningCount: runningCount,
            pausedCount: pausedCount,
            stoppedCount: stoppedCount,
            cardWidth: wall.cardWidth,
            hostNeedsAttention: hostNeedsAttention,
            bundleNeedsAttention: bundleNeedsAttention,
        )

        // Floating policy strip on the dot-grid canvas
        updatePolicyStrip()

        let sizeChanged = abs(flowLayout.itemSize.width - wall.cardWidth) > 0.5
        if sizeChanged {
            flowLayout.itemSize = cardSize(forWidth: wall.cardWidth)
            flowLayout.invalidateLayout()
        }

        if activeOnCanvas.isEmpty {
            activeCanvasMachines = []
            switcher.show(emptyCanvasView)
            wall.pacer.setVisibleCards([])
            return
        }

        switcher.show(scrollView)
        let oldIDs = activeCanvasMachines.map(\.path)
        let newIDs = activeOnCanvas.map(\.path)
        activeCanvasMachines = activeOnCanvas
        if oldIDs != newIDs {
            collectionView.reloadData()
        } else {
            for indexPath in collectionView.indexPathsForVisibleItems() {
                if let item = collectionView.item(at: indexPath) as? VPhoneWallCardItem,
                   activeCanvasMachines.indices.contains(indexPath.item)
                {
                    configure(item, for: activeCanvasMachines[indexPath.item])
                }
            }
        }
        updateVisibleCardsForPacer()
    }

    private func updatePolicyStrip() {
        let budgetGB = max(0, wall.resourceGuard.budgetMB / 1024)
        let usedGB = String(format: "%.1f", Double(wall.committedMemoryMB) / 1024.0)
        let maxConc = wall.bootQueue.maxConcurrent

        let policyText = NSMutableAttributedString()
        let muted: [NSAttributedString.Key: Any] = [
            .font: NSFont.systemFont(ofSize: 11),
            .foregroundColor: NSColor.secondaryLabelColor,
        ]
        let underlined: [NSAttributedString.Key: Any] = [
            .font: NSFont.systemFont(ofSize: 11, weight: .medium),
            .foregroundColor: NSColor.secondaryLabelColor,
            .underlineStyle: NSUnderlineStyle.single.rawValue,
        ]
        policyText.append(NSAttributedString(string: "内存上限 ", attributes: muted))
        policyText.append(NSAttributedString(string: "\(budgetGB) GB", attributes: underlined))
        policyText.append(NSAttributedString(string: "（已分配 \(usedGB) GB），同时冷启 ", attributes: muted))
        policyText.append(NSAttributedString(string: "\(maxConc) 台", attributes: underlined))
        policyText.append(NSAttributedString(string: "，暂停自动回收内存 ⓘ", attributes: muted))
        policyButton.attributedTitle = policyText

        let activeBoots = wall.bootQueue.activeCount
        let queuedBoots = wall.bootQueue.queuedCount
        let hasQueue = activeBoots > 0 || queuedBoots > 0
        queueLabel.isHidden = !hasQueue
        cancelQueueButton.isHidden = !hasQueue
        if hasQueue {
            queueLabel.stringValue = "冷启中 \(activeBoots)/\(maxConc) · 排队 \(queuedBoots)"
        }
    }

    private func openPolicyPopover(relativeTo anchor: NSView) {
        if let popover = policyPopover, popover.isShown {
            popover.close()
            return
        }
        let vc = NSViewController()
        let hostTotalMB = wall.resourceGuard.hostTotalMB

        let reservedStepper = NSStepper()
        reservedStepper.minValue = 4
        reservedStepper.maxValue = Double(max(4, (hostTotalMB / 1024) - 2))
        reservedStepper.increment = 2
        reservedStepper.integerValue = max(4, wall.resourceGuard.reservedHostMB / 1024)

        let reservedValueLabel = NSTextField(labelWithString: "\(reservedStepper.integerValue) GB")
        reservedValueLabel.font = .monospacedDigitSystemFont(ofSize: 12, weight: .medium)

        let concStepper = NSStepper()
        concStepper.minValue = 1
        concStepper.maxValue = 4
        concStepper.increment = 1
        concStepper.integerValue = wall.bootQueue.maxConcurrent

        let concValueLabel = NSTextField(labelWithString: "\(concStepper.integerValue) 台")
        concValueLabel.font = .monospacedDigitSystemFont(ofSize: 12, weight: .medium)

        let handler = WallPolicyPopoverHandler(
            onReserved: { [weak self, reservedStepper, reservedValueLabel] in
                let gb = reservedStepper.integerValue
                reservedValueLabel.stringValue = "\(gb) GB"
                self?.wall.resourceGuard.reservedHostMB = gb * 1024
            },
            onConcurrency: { [weak self, concStepper, concValueLabel] in
                let c = concStepper.integerValue
                concValueLabel.stringValue = "\(c) 台"
                self?.wall.bootQueue.maxConcurrent = c
            },
        )
        reservedStepper.target = handler
        reservedStepper.action = #selector(WallPolicyPopoverHandler.reservedChanged)
        concStepper.target = handler
        concStepper.action = #selector(WallPolicyPopoverHandler.concurrencyChanged)
        objc_setAssociatedObject(vc, "handler", handler, .OBJC_ASSOCIATION_RETAIN_NONATOMIC)

        let rowA = VPhoneStackView.horizontal(spacing: 8, [
            NSTextField(labelWithString: "宿主机安全预留内存："),
            NSView().flexibleWidth(),
            reservedValueLabel,
            reservedStepper,
        ])
        let rowB = VPhoneStackView.horizontal(spacing: 8, [
            NSTextField(labelWithString: "最大同时冷启动数量："),
            NSView().flexibleWidth(),
            concValueLabel,
            concStepper,
        ])
        let note = NSTextField(wrappingLabelWithString: "当预计虚拟机总内存超过「宿主机总内存 − 安全预留」时会拦截启动；一键暂停前会自动通知气球回收空闲页。")
        note.font = .systemFont(ofSize: 10.5)
        note.textColor = .secondaryLabelColor
        note.width(268)

        let root = VPhoneStackView.vertical(spacing: 10, insets: NSEdgeInsets(all: 14), [rowA, rowB, note])
        vc.view = root

        let popover = NSPopover()
        popover.behavior = .transient
        popover.contentViewController = vc
        popover.show(relativeTo: anchor.bounds, of: anchor, preferredEdge: .maxY)
        policyPopover = popover
    }

    private func cardSize(forWidth width: CGFloat) -> NSSize {
        let screenHeight = (width * 1.95).rounded()
        return NSSize(width: width, height: screenHeight + 66)
    }

    private func updateVisibleCardsForPacer() {
        let visiblePaths: Set<Path> = Set(collectionView.indexPathsForVisibleItems().compactMap { idx in
            activeCanvasMachines.indices.contains(idx.item) ? activeCanvasMachines[idx.item].path : nil
        })
        wall.pacer.setVisibleCards(visiblePaths)
    }

    // MARK: - NSCollectionViewDataSource & FlowLayout

    func collectionView(_: NSCollectionView, numberOfItemsInSection _: Int) -> Int {
        activeCanvasMachines.count
    }

    func collectionView(_ collectionView: NSCollectionView, itemForRepresentedObjectAt indexPath: IndexPath) -> NSCollectionViewItem {
        let raw = collectionView.makeItem(withIdentifier: VPhoneWallCardItem.reuseIdentifier, for: indexPath)
        if let card = raw as? VPhoneWallCardItem, activeCanvasMachines.indices.contains(indexPath.item) {
            configure(card, for: activeCanvasMachines[indexPath.item])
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
                    self?.togglePause(path)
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
                onTouchBegin: { [weak self] pt, edge in
                    guard let self else { return }
                    let targets = self.wall.sync.resolvedTargets(origin: path, eligibleRunning: self.wall.eligibleSyncRunningPaths)
                    self.wall.sync.activeLeader = path
                    self.wall.pacer.setInteracting(Set(targets))
                    self.wall.sync.flashRipples(on: targets, excluding: path, at: pt)
                    self.wall.inputRouter.beginTouch(at: pt, edge: edge, targets: targets)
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

    private func togglePause(_ path: Path) {
        Task {
            if wall.pausedMachines.contains(path) {
                _ = await wall.resumeMachine(path)
            } else {
                _ = await wall.pauseMachine(path)
            }
        }
    }

    private func openFirstRunningFocus() {
        if let first = activeCanvasMachines.first(where: { wall.endpoints[$0.path] != nil }) {
            openFocusWindow(for: first.path)
        }
    }

    private func openFocusWindow(for path: Path) {
        guard wall.endpoints[path] != nil else { return }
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
        let topList = topConsumers.map { "\($0.machine.name)（\(String(format: "%.1f", Double($0.memoryMB) / 1024.0)) GB）" }.joined(separator: "、")
        let detail = topList.isEmpty
            ? "预计虚拟机总内存（\(projectedGB)）已超过安全上限（\(budgetGB)）。"
            : "预计虚拟机总内存（\(projectedGB)）已超过安全上限（\(budgetGB)）。当前占用最高：\(topList)。"

        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = "已达到宿主机内存安全上限"
        alert.informativeText = detail
        alert.addButton(withTitle: "取消")
        alert.addButton(withTitle: "先暂停运行中虚拟机再启动")
        alert.addButton(withTitle: "仍要强制启动")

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
        if library.state(of: path) == .stopped {
            items.append(VPhoneMenuItem("在设备墙中启动") { [weak self] in
                self?.startWithGuard([path])
            })
            items.append(.separator())
        }
        if wall.endpoints[path] != nil {
            items.append(VPhoneMenuItem("打开单机专注窗口") { [weak self] in
                self?.openFocusWindow(for: path)
            })
        }
        if library.state(of: path) == .running {
            let isPaused = wall.pausedMachines.contains(path)
            items.append(VPhoneMenuItem(isPaused ? "恢复运行" : "暂停（并回收内存）") { [weak self] in
                self?.togglePause(path)
            })
            items.append(VPhoneMenuItem("立即回收空闲内存") { [weak self] in
                Task { await self?.wall.reclaimMemoryNow(path) }
            })
            items.append(.separator())
        }
        items += VPhoneLaunchpadMachineActions.items(model: model, machines: [machine])
        return items
    }
}

private final class WallPolicyPopoverHandler: NSObject {
    let onReserved: () -> Void
    let onConcurrency: () -> Void

    init(onReserved: @escaping () -> Void, onConcurrency: @escaping () -> Void) {
        self.onReserved = onReserved
        self.onConcurrency = onConcurrency
    }

    @objc func reservedChanged() { onReserved() }
    @objc func concurrencyChanged() { onConcurrency() }
}
