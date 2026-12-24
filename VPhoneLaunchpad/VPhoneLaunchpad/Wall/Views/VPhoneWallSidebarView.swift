import AppKit
import VPhoneInterfaceKit

/// RicoRunner-aligned collapsible left sidebar:
/// - Top draggable titlebar strip with traffic light clearance + `[sidebar.left]` toggle
/// - Pill tabs (`全部` | `最近使用`) + inline `+` button
/// - Grouped instance list (`运行中` / `已暂停` / `已停止`) with clean badges & inline play/pause/stop actions
/// - Pinned bottom-left system resource panel (Version, CPU, 内存, 磁盘 + 3-color legend)
final class VPhoneWallSidebarView: NSView {
    typealias Path = VPhoneLaunchpadMachinePath

    enum Tab {
        case all
        case recent
    }

    struct Actions {
        var onToggleSidebar: () -> Void
        var onNewMachine: () -> Void
        var onStartMachine: (Path) -> Void
        var onPauseOrResume: (Path) -> Void
        var onStopMachine: (Path) -> Void
        var onCancelQueue: (Path) -> Void
        var onSelectMachine: (Path) -> Void
        var onToggleSyncSelect: (Path, Bool) -> Void
        var onFocusMachine: (Path) -> Void
        var contextMenuProvider: (VPhoneLaunchpadMachine) -> [NSMenuItem]
    }

    private let actions: Actions
    private var activeTab: Tab = .all
    private var lastMachines: [VPhoneLaunchpadMachine] = []
    private var lastPhases: [Path: VPhoneWallMachinePhase] = [:]
    private var lastSelected: Set<Path> = []
    private var lastSyncEnabled = false
    private var lastStartedAt: [Path: Date] = [:]

    private let collapseButton = VPhoneButton("", symbol: "sidebar.left", look: .borderless, help: "隐藏侧边栏")
    private let allTabButton = SidebarPillTab(title: "全部")
    private let recentTabButton = SidebarPillTab(title: "最近使用")
    private let addButton = VPhoneButton("", symbol: "plus", look: .borderless, help: "新建虚拟机")

    private let listStack = VPhoneStackView.vertical(spacing: 2, insets: NSEdgeInsets(horizontal: 8, vertical: 4), [])
    private lazy var listScroll = NSScrollView.vertical(listStack, overlaysScroller: true)

    // Pinned bottom-left telemetry views
    private let versionDot = StatusDotView()
    private let versionLabel = NSTextField(labelWithString: "")
    private let statusMetaLabel = NSTextField(labelWithString: "")

    private let cpuVMValue = NSTextField(labelWithString: "0%")
    private let cpuMacValue = NSTextField(labelWithString: "Mac 0%")
    private let cpuBar = VPhoneWallMeterBar()

    private let ramVMValue = NSTextField(labelWithString: "0.0 GB")
    private let ramMacValue = NSTextField(labelWithString: "0.0 / 0 GB")
    private let ramBar = VPhoneWallMeterBar()

    private let diskVMValue = NSTextField(labelWithString: "0.0 GB")
    private let diskFreeValue = NSTextField(labelWithString: "剩余 0 GB")
    private let diskBar = VPhoneWallMeterBar()

    init(actions: Actions) {
        self.actions = actions
        super.init(frame: .zero)
        clipsToBounds = true
        buildLayout()
    }

    @available(*, unavailable)
    required init?(coder _: NSCoder) {
        nil
    }

    override var isOpaque: Bool { true }

    override func draw(_: NSRect) {
        VPhoneWallPalette.sidebarBackground.setFill()
        bounds.fill()
    }

    private func buildLayout() {
        // 1. Top draggable strip matching RicoRunner's traffic-light row (`🔴🟡🟢  [sidebar.left]`)
        collapseButton.contentTintColor = .secondaryLabelColor
        collapseButton.symbolConfiguration = .init(pointSize: 13.5, weight: .regular)
        collapseButton.onPress = { [weak self] in self?.actions.onToggleSidebar() }

        let titleRow = VPhoneWallDraggableView()
        titleRow.height(42)
        collapseButton.translatesAutoresizingMaskIntoConstraints = false
        titleRow.addSubview(collapseButton)
        NSLayoutConstraint.activate([
            collapseButton.leadingAnchor.constraint(equalTo: titleRow.leadingAnchor, constant: 78),
            collapseButton.centerYAnchor.constraint(equalTo: titleRow.centerYAnchor, constant: 1),
        ])

        // 2. Pill filter tabs + inline `+` button (`[全部]  最近使用  +`)
        allTabButton.isSelectedTab = true
        allTabButton.onPress = { [weak self] in
            self?.activeTab = .all
            self?.allTabButton.isSelectedTab = true
            self?.recentTabButton.isSelectedTab = false
            self?.rebuildList()
        }
        recentTabButton.onPress = { [weak self] in
            self?.activeTab = .recent
            self?.allTabButton.isSelectedTab = false
            self?.recentTabButton.isSelectedTab = true
            self?.rebuildList()
        }
        addButton.contentTintColor = .secondaryLabelColor
        addButton.symbolConfiguration = .init(pointSize: 12.5, weight: .medium)
        addButton.onPress = { [weak self] in self?.actions.onNewMachine() }

        let tabsBar = VPhoneStackView.horizontal(spacing: 6, insets: NSEdgeInsets(top: 2, left: 12, bottom: 8, right: 12), [
            allTabButton, recentTabButton, addButton, NSView().flexibleWidth(),
        ])

        // 3. Scrollable grouped machine list
        listScroll.drawsBackground = false

        // 4. Pinned bottom-left resource usage footer
        let footer = buildFooter()

        let root = VPhoneStackView.vertical(spacing: 0, [])
        root.addFullWidth(titleRow)
        root.addFullWidth(tabsBar)
        root.addFullWidth(listScroll)
        root.addFullWidth(VPhoneWallDivider())
        root.addFullWidth(footer)
        listScroll.setContentHuggingPriority(.init(1), for: .vertical)
        embed(root)
    }

    private func buildFooter() -> NSView {
        let shortVer = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "3.3.4"
        versionLabel.stringValue = "VPhone \(shortVer)"
        versionLabel.font = .systemFont(ofSize: 11.5, weight: .semibold)
        versionLabel.textColor = .labelColor

        statusMetaLabel.font = .monospacedDigitSystemFont(ofSize: 10.5, weight: .regular)
        statusMetaLabel.textColor = .tertiaryLabelColor
        statusMetaLabel.alignment = .right

        let verRow = VPhoneStackView.horizontal(spacing: 7, insets: NSEdgeInsets(horizontal: 14, vertical: 9), [
            versionDot, versionLabel, NSView().flexibleWidth(), statusMetaLabel,
        ])

        let cpuRow = makeMetricBlock(symbol: "cpu", title: "CPU", primary: cpuVMValue, secondary: cpuMacValue, bar: cpuBar)
        let ramRow = makeMetricBlock(symbol: "memorychip", title: "内存", primary: ramVMValue, secondary: ramMacValue, bar: ramBar)
        let diskRow = makeMetricBlock(symbol: "internaldrive", title: "磁盘", primary: diskVMValue, secondary: diskFreeValue, bar: diskBar)

        let legend = VPhoneStackView.horizontal(spacing: 12, [
            makeLegendDot(color: VPhoneWallPalette.vmBarAccent, label: "设备墙"),
            makeLegendDot(color: VPhoneWallPalette.secondaryBarAccent, label: "暂停/独立"),
            makeLegendDot(color: VPhoneWallPalette.hostBarMuted, label: "整台 Mac"),
            NSView().flexibleWidth(),
        ])

        let metricsStack = VPhoneStackView.vertical(spacing: 10, insets: NSEdgeInsets(top: 10, left: 14, bottom: 12, right: 14), [])
        metricsStack.addFullWidth(cpuRow)
        metricsStack.addFullWidth(ramRow)
        metricsStack.addFullWidth(diskRow)
        metricsStack.addFullWidth(legend)

        let wrapper = VPhoneStackView.vertical(spacing: 0, [])
        wrapper.addFullWidth(verRow)
        wrapper.addFullWidth(VPhoneWallDivider())
        wrapper.addFullWidth(metricsStack)
        return wrapper
    }

    private func makeMetricBlock(
        symbol: String,
        title: String,
        primary: NSTextField,
        secondary: NSTextField,
        bar: VPhoneWallMeterBar,
    ) -> NSView {
        let icon = NSImageView(image: .symbol(symbol, label: title))
        icon.contentTintColor = .secondaryLabelColor
        icon.symbolConfiguration = .init(pointSize: 11, weight: .regular)
        icon.width(14).height(14)

        let titleLabel = NSTextField(labelWithString: title)
        titleLabel.font = .systemFont(ofSize: 11, weight: .regular)
        titleLabel.textColor = .secondaryLabelColor

        primary.font = .monospacedDigitSystemFont(ofSize: 11, weight: .semibold)
        primary.textColor = .labelColor

        secondary.font = .monospacedDigitSystemFont(ofSize: 10.5, weight: .regular)
        secondary.textColor = .tertiaryLabelColor
        secondary.alignment = .right

        let row = VPhoneStackView.horizontal(spacing: 5, [
            icon, titleLabel, primary, NSView().flexibleWidth(), secondary,
        ])
        let block = VPhoneStackView.vertical(spacing: 5, [])
        block.addFullWidth(row)
        block.addFullWidth(bar)
        return block
    }

    private func makeLegendDot(color: NSColor, label: String) -> NSView {
        let dot = LegendSwatch(color: color)
        let text = NSTextField(labelWithString: label)
        text.font = .systemFont(ofSize: 9.5)
        text.textColor = .tertiaryLabelColor
        return VPhoneStackView.horizontal(spacing: 4, [dot, text])
    }

    // MARK: - Update

    func update(
        machines: [VPhoneLaunchpadMachine],
        phases: [Path: VPhoneWallMachinePhase],
        selectedTargets: Set<Path>,
        isSyncEnabled: Bool,
        startedAt: [Path: Date],
        wallMemoryMB: Int,
        otherMemoryMB: Int,
        activeBoots: Int,
        queuedBoots: Int,
        metrics: VPhoneWallSystemMetrics.Snapshot,
    ) {
        let needsListRebuild = machines != lastMachines
            || phases != lastPhases
            || selectedTargets != lastSelected
            || isSyncEnabled != lastSyncEnabled

        lastMachines = machines
        lastPhases = phases
        lastSelected = selectedTargets
        lastSyncEnabled = isSyncEnabled
        lastStartedAt = startedAt

        if needsListRebuild {
            rebuildList()
        }

        let runningCount = phases.values.count {
            if case .running = $0 { return true }
            return false
        }
        versionDot.isActive = runningCount > 0 || activeBoots > 0

        if activeBoots > 0 || queuedBoots > 0 {
            statusMetaLabel.stringValue = "冷启 \(activeBoots) · 排队 \(queuedBoots)"
        } else if runningCount > 0 {
            statusMetaLabel.stringValue = "运行中 \(runningCount)"
        } else {
            statusMetaLabel.stringValue = "空闲 0%"
        }

        // CPU
        cpuVMValue.stringValue = String(format: "%.0f%%", metrics.vmCPUPercent)
        cpuMacValue.stringValue = String(format: "Mac %.0f%%", metrics.hostCPUPercent)
        cpuBar.primaryFraction = metrics.wallCPUPercent / 100.0
        cpuBar.secondaryAccentFraction = metrics.otherVMCPUPercent / 100.0
        cpuBar.hostFraction = metrics.hostCPUPercent / 100.0

        // RAM
        let wallGB = Double(wallMemoryMB) / 1024.0
        let otherGB = Double(otherMemoryMB) / 1024.0
        let totalVMGB = wallGB + otherGB
        ramVMValue.stringValue = String(format: "%.1f GB", totalVMGB)
        ramMacValue.stringValue = String(format: "%.1f / %.0f GB", metrics.hostUsedMemoryGB, metrics.hostTotalMemoryGB)
        if metrics.hostTotalMemoryGB > 0 {
            ramBar.primaryFraction = wallGB / metrics.hostTotalMemoryGB
            ramBar.secondaryAccentFraction = otherGB / metrics.hostTotalMemoryGB
            ramBar.hostFraction = metrics.hostUsedMemoryGB / metrics.hostTotalMemoryGB
        }

        // Disk
        diskVMValue.stringValue = String(format: "%.1f GB", metrics.vmDiskGB)
        diskFreeValue.stringValue = String(format: "剩余 %.0f GB", metrics.hostFreeDiskGB)
        if metrics.hostTotalDiskGB > 0 {
            let hostUsedDisk = max(0, metrics.hostTotalDiskGB - metrics.hostFreeDiskGB)
            diskBar.primaryFraction = metrics.vmDiskGB / metrics.hostTotalDiskGB
            diskBar.secondaryAccentFraction = 0
            diskBar.hostFraction = hostUsedDisk / metrics.hostTotalDiskGB
        }
    }

    private func rebuildList() {
        for sub in listStack.arrangedSubviews {
            listStack.removeArrangedSubview(sub)
            sub.removeFromSuperview()
        }

        let ordered: [VPhoneLaunchpadMachine]
        switch activeTab {
        case .all:
            ordered = lastMachines
        case .recent:
            ordered = lastMachines.sorted { a, b in
                let da = lastStartedAt[a.path] ?? .distantPast
                let db = lastStartedAt[b.path] ?? .distantPast
                if da != db { return da > db }
                return a.name.localizedCaseInsensitiveCompare(b.name) == .orderedAscending
            }
        }

        var activeGroup: [VPhoneLaunchpadMachine] = []
        var pausedGroup: [VPhoneLaunchpadMachine] = []
        var stoppedGroup: [VPhoneLaunchpadMachine] = []

        for m in ordered {
            switch lastPhases[m.path] ?? .stopped {
            case .running, .booting, .queued, .panicked:
                activeGroup.append(m)
            case .paused:
                pausedGroup.append(m)
            case .stopped:
                stoppedGroup.append(m)
            }
        }

        if !activeGroup.isEmpty {
            addSection(title: "运行中 · \(activeGroup.count)", machines: activeGroup)
        }
        if !pausedGroup.isEmpty {
            addSection(title: "已暂停 · \(pausedGroup.count)", machines: pausedGroup)
        }
        if !stoppedGroup.isEmpty {
            addSection(title: "已停止 · \(stoppedGroup.count)", machines: stoppedGroup)
        }
        if ordered.isEmpty {
            let empty = NSTextField(labelWithString: "暂无虚拟机，点击 + 新建")
            empty.font = .systemFont(ofSize: 11.5)
            empty.textColor = .tertiaryLabelColor
            empty.alignment = .center
            let wrap = VPhoneStackView.vertical(spacing: 0, insets: NSEdgeInsets(horizontal: 8, vertical: 24), [empty])
            listStack.addFullWidth(wrap)
        }
    }

    private func addSection(title: String, machines: [VPhoneLaunchpadMachine]) {
        let header = NSTextField(labelWithString: title)
        header.font = .systemFont(ofSize: 11, weight: .regular)
        header.textColor = .tertiaryLabelColor
        let headerWrap = VPhoneStackView.horizontal(spacing: 0, insets: NSEdgeInsets(top: 6, left: 6, bottom: 4, right: 6), [header])
        listStack.addFullWidth(headerWrap)

        for m in machines {
            let phase = lastPhases[m.path] ?? .stopped
            let row = SidebarMachineRow(
                machine: m,
                phase: phase,
                isSyncEnabled: lastSyncEnabled,
                isSyncSelected: lastSelected.contains(m.path),
                onToggleSync: { [weak self] on in self?.actions.onToggleSyncSelect(m.path, on) },
                onAction: { [weak self] in
                    guard let self else { return }
                    switch phase {
                    case .stopped:
                        self.actions.onStartMachine(m.path)
                    case .queued:
                        self.actions.onCancelQueue(m.path)
                    case .booting, .panicked:
                        self.actions.onStopMachine(m.path)
                    case .paused:
                        self.actions.onPauseOrResume(m.path)
                    case .running:
                        self.actions.onPauseOrResume(m.path)
                    }
                },
                onSecondaryAction: { [weak self] in
                    self?.actions.onStopMachine(m.path)
                },
                onClickRow: { [weak self] clickCount in
                    guard let self else { return }
                    if clickCount >= 2 {
                        switch phase {
                        case .stopped: self.actions.onStartMachine(m.path)
                        case .paused: self.actions.onPauseOrResume(m.path)
                        case .running: self.actions.onFocusMachine(m.path)
                        default: break
                        }
                    } else {
                        self.actions.onSelectMachine(m.path)
                    }
                },
                contextMenuProvider: { [weak self] in
                    self?.actions.contextMenuProvider(m) ?? []
                },
            )
            listStack.addFullWidth(row)
        }
    }
}

// MARK: - Sidebar Helper Views

private final class StatusDotView: NSView {
    var isActive = false { didSet { needsDisplay = true } }

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        width(9).height(9)
    }

    @available(*, unavailable)
    required init?(coder _: NSCoder) {
        nil
    }

    override func draw(_: NSRect) {
        let inset = bounds.insetBy(dx: 1, dy: 1)
        let path = NSBezierPath(ovalIn: inset)
        if isActive {
            NSColor.systemGreen.setFill()
            path.fill()
        } else {
            NSColor.tertiaryLabelColor.setStroke()
            path.lineWidth = 1.2
            path.stroke()
        }
    }
}

private final class LegendSwatch: NSView {
    private let swatchColor: NSColor

    init(color: NSColor) {
        swatchColor = color
        super.init(frame: .zero)
        width(6).height(6)
    }

    @available(*, unavailable)
    required init?(coder _: NSCoder) {
        nil
    }

    override func draw(_: NSRect) {
        swatchColor.setFill()
        NSBezierPath(roundedRect: bounds, xRadius: 1.5, yRadius: 1.5).fill()
    }
}

private final class SidebarPillTab: NSView {
    var onPress: (() -> Void)?
    var isSelectedTab = false { didSet { needsDisplay = true; updateTextColor() } }

    private let label = NSTextField(labelWithString: "")

    init(title: String) {
        super.init(frame: .zero)
        label.stringValue = title
        label.font = .systemFont(ofSize: 12, weight: .medium)
        label.alignment = .center
        embed(label, insets: NSEdgeInsets(horizontal: 10, vertical: 4))
        updateTextColor()
    }

    @available(*, unavailable)
    required init?(coder _: NSCoder) {
        nil
    }

    override func mouseDown(with _: NSEvent) {
        onPress?()
    }

    override func draw(_: NSRect) {
        if isSelectedTab {
            VPhoneWallPalette.activePillBackground.setFill()
            NSBezierPath(roundedRect: bounds, xRadius: 6, yRadius: 6).fill()
        }
    }

    private func updateTextColor() {
        label.textColor = isSelectedTab ? .white : .secondaryLabelColor
    }
}

private final class SidebarIconTile: NSView {
    init(symbol: String, tint: NSColor, label: String) {
        super.init(frame: .zero)
        width(28).height(28)
        let iconView = NSImageView(image: .symbol(symbol, label: label))
        iconView.contentTintColor = tint
        iconView.symbolConfiguration = .init(pointSize: 13.5, weight: .medium)
        embedCentered(iconView)
    }

    @available(*, unavailable)
    required init?(coder _: NSCoder) {
        nil
    }

    override func draw(_: NSRect) {
        let rect = bounds.insetBy(dx: 0.5, dy: 0.5)
        let path = NSBezierPath(roundedRect: rect, xRadius: 7, yRadius: 7)
        VPhoneWallPalette.iconCardBackground.setFill()
        path.fill()
        VPhoneWallPalette.warmDivider.setStroke()
        path.lineWidth = 0.75
        path.stroke()
    }
}

private final class SidebarVersionBadge: NSView {
    init(text: String) {
        super.init(frame: .zero)
        let label = NSTextField(labelWithString: text)
        label.font = .monospacedDigitSystemFont(ofSize: 9.5, weight: .medium)
        label.textColor = .secondaryLabelColor
        embed(label, insets: NSEdgeInsets(horizontal: 4, vertical: 1))
    }

    @available(*, unavailable)
    required init?(coder _: NSCoder) {
        nil
    }

    override func draw(_: NSRect) {
        VPhoneWallPalette.pillBackground.setFill()
        NSBezierPath(roundedRect: bounds, xRadius: 3.5, yRadius: 3.5).fill()
    }
}

private final class SidebarMachineRow: NSView {
    private let onClickRow: (Int) -> Void
    private var tracking: NSTrackingArea?
    private var isHovering = false { didSet { needsDisplay = true } }

    init(
        machine: VPhoneLaunchpadMachine,
        phase: VPhoneWallMachinePhase,
        isSyncEnabled: Bool,
        isSyncSelected: Bool,
        onToggleSync: @escaping @MainActor (Bool) -> Void,
        onAction: @escaping @MainActor () -> Void,
        onSecondaryAction: @escaping @MainActor () -> Void,
        onClickRow: @escaping @MainActor (Int) -> Void,
        contextMenuProvider: @escaping @MainActor () -> [NSMenuItem],
    ) {
        self.onClickRow = onClickRow
        super.init(frame: .zero)
        height(48)

        let isIPad = machine.guestProductType?.lowercased().contains("ipad") == true
        let deviceSymbol = isIPad ? "ipad" : "iphone"
        let iconTint: NSColor = switch phase {
        case .running: .systemGreen
        case .paused, .queued, .booting: .systemOrange
        case .panicked: .systemRed
        case .stopped: .labelColor.withAlphaComponent(0.72)
        }
        let iconTile = SidebarIconTile(symbol: deviceSymbol, tint: iconTint, label: machine.name)

        let title = NSTextField(labelWithString: machine.name)
        title.font = .systemFont(ofSize: 12.5, weight: .medium)
        title.textColor = .labelColor
        title.lineBreakMode = .byTruncatingTail
        title.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

        let iosText = machine.restoreInfo.map { "iOS \($0.ios.version)" } ?? "iOS"
        let iosBadge = SidebarVersionBadge(text: iosText)
        iosBadge.fixedWidth()

        let memText = "\(machine.memoryMB / 1024) GB"
        let statusDetail: String = switch phase {
        case .stopped:
            if let model = machine.guestProductType, !model.isEmpty {
                "· \(memText) · \(model)"
            } else {
                "· \(memText)"
            }
        case let .queued(pos): "· 排队 #\(pos)"
        case .booting: "· 启动中…"
        case .running(.wall): "· 运行中 · \(memText)"
        case .running(.externalWindow): "· 独立窗口"
        case .paused: "· 已暂停"
        case .panicked: "· 异常"
        }
        let subLabel = NSTextField(labelWithString: statusDetail)
        subLabel.font = .systemFont(ofSize: 10.5)
        subLabel.textColor = .tertiaryLabelColor
        subLabel.lineBreakMode = .byTruncatingTail
        subLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

        let subRow = VPhoneStackView.horizontal(spacing: 4, [iosBadge, subLabel, VPhoneSpacer()])
        let textCol = VPhoneStackView.vertical(spacing: 3, [title, subRow])
        textCol.flexibleWidth()
        title.widthAnchor.constraint(lessThanOrEqualTo: textCol.widthAnchor).isActive = true
        subRow.widthAnchor.constraint(equalTo: textCol.widthAnchor).isActive = true

        var trailingButtons: [NSView] = []
        switch phase {
        case .stopped:
            let play = VPhoneButton("", symbol: "play", look: .borderless, help: "在设备墙中启动", action: onAction)
            play.symbolConfiguration = .init(pointSize: 11, weight: .regular)
            play.contentTintColor = .secondaryLabelColor
            trailingButtons.append(play)
        case .queued:
            let cancel = VPhoneButton("", symbol: "xmark", look: .borderless, help: "取消排队", action: onAction)
            cancel.symbolConfiguration = .init(pointSize: 11, weight: .medium)
            cancel.contentTintColor = .systemOrange
            trailingButtons.append(cancel)
        case .booting, .panicked:
            let stop = VPhoneButton("", symbol: "stop", look: .borderless, help: "停止", action: onAction)
            stop.symbolConfiguration = .init(pointSize: 11, weight: .regular)
            stop.contentTintColor = .secondaryLabelColor
            trailingButtons.append(stop)
        case .paused:
            let resume = VPhoneButton("", symbol: "play.fill", look: .borderless, help: "恢复运行", action: onAction)
            resume.symbolConfiguration = .init(pointSize: 11, weight: .regular)
            resume.contentTintColor = .systemOrange
            let stop = VPhoneButton("", symbol: "stop", look: .borderless, help: "停止", action: onSecondaryAction)
            stop.symbolConfiguration = .init(pointSize: 10.5, weight: .regular)
            stop.contentTintColor = .tertiaryLabelColor
            trailingButtons += [resume, stop]
        case .running:
            let pause = VPhoneButton("", symbol: "pause", look: .borderless, help: "暂停并回收内存", action: onAction)
            pause.symbolConfiguration = .init(pointSize: 11, weight: .regular)
            pause.contentTintColor = .secondaryLabelColor
            let stop = VPhoneButton("", symbol: "stop", look: .borderless, help: "停止", action: onSecondaryAction)
            stop.symbolConfiguration = .init(pointSize: 10.5, weight: .regular)
            stop.contentTintColor = .tertiaryLabelColor
            trailingButtons += [pause, stop]
        }

        var views: [NSView] = []
        if isSyncEnabled || isSyncSelected {
            let check = VPhoneCheckbox("", isOn: isSyncSelected, onChange: onToggleSync)
            views.append(check)
        }
        views += [iconTile, textCol] + trailingButtons

        let row = VPhoneStackView.horizontal(spacing: 8, insets: NSEdgeInsets(horizontal: 6, vertical: 5), views)
        embed(row)

        menu = VPhoneDynamicMenu(contextMenuProvider)
    }

    @available(*, unavailable)
    required init?(coder _: NSCoder) {
        nil
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let tracking { removeTrackingArea(tracking) }
        let area = NSTrackingArea(rect: bounds, options: [.mouseEnteredAndExited, .activeInKeyWindow], owner: self)
        addTrackingArea(area)
        tracking = area
    }

    override func mouseEntered(with _: NSEvent) {
        isHovering = true
    }

    override func mouseExited(with _: NSEvent) {
        isHovering = false
    }

    override func mouseDown(with event: NSEvent) {
        onClickRow(event.clickCount)
    }

    override func draw(_ dirtyRect: NSRect) {
        if isHovering {
            VPhoneWallPalette.rowHoverBackground.setFill()
            NSBezierPath(roundedRect: bounds, xRadius: 8, yRadius: 8).fill()
        }
    }
}
