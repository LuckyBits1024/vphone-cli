import AppKit
import VPhoneInterfaceKit

/// RicoRunner-aligned single-row top header bar for the right Device Wall canvas.
/// Blank space is draggable as the window titlebar; batch controls live cleanly
/// inside `⊞ 批量工具`, flanked by the phone-scale slider and appearance switch.
final class VPhoneWallToolbarView: VPhoneWallDraggableView {
    struct Actions {
        var onToggleSidebar: () -> Void
        var onSwitchToList: () -> Void
        var onOpenPanel: (VPhoneLaunchpadModel.Panel) -> Void
        var onToggleSync: (Bool) -> Void
        var onSelectRunning: () -> Void
        var onClearSelection: () -> Void
        var onBatchStart: () -> Void
        var onPauseAll: () -> Void
        var onResumeAll: () -> Void
        var onBatchStop: () -> Void
        var onBatchInstallIPA: () -> Void
        var onBatchSnapshotRevert: () -> Void
        var onOpenPolicyPopover: (NSView) -> Void
        var onCardWidthChanged: (CGFloat) -> Void
        var onOpenFirstFocus: () -> Void
        var onToggleAppearance: () -> Void
    }

    private let actions: Actions

    private let trafficLightSpacer = NSView()
    private let showSidebarButton = VPhoneButton("", symbol: "sidebar.left", look: .borderless, help: "显示侧边栏")
    private let titleLabel = NSTextField(labelWithString: "运行器")
    private let subtitleLabel = NSTextField(labelWithString: "0 台运行中")

    private let syncBadgeButton = VPhoneButton("", look: .borderless, help: "点击关闭同步操控")
    private let toolsButton = VPhoneButton("批量工具", symbol: "square.grid.2x2", look: .borderless, help: "群控同步、批量运维与组件设置")
    private let attentionDot = AttentionDotView()
    private let smallPhoneIcon = NSImageView()
    private let sizeSlider = NSSlider(value: 260, minValue: 180, maxValue: 380, target: nil, action: nil)
    private let largePhoneIcon = NSImageView()
    private let listModeButton = VPhoneButton("", symbol: "list.bullet", look: .borderless, help: "切换到列表视图 (⌘1)")
    private let focusButton = VPhoneButton("", symbol: "macwindow.on.rectangle", look: .borderless, help: "打开单机专注窗口")
    private let appearanceButton = VPhoneButton("", symbol: "circle.lefthalf.filled", look: .borderless, help: "切换浅色 / 深色外观")

    private var isSyncOn = false
    private var selectedCount = 0
    private var runningCount = 0
    private var pausedCount = 0
    private var stoppedCount = 0
    private var hostNeedsAttention = false
    private var bundleNeedsAttention = false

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
        VPhoneWallPalette.headerBackground.setFill()
        bounds.fill()
    }

    func setSidebarCollapsed(_ collapsed: Bool) {
        trafficLightSpacer.isHidden = !collapsed
        showSidebarButton.isHidden = !collapsed
    }

    private func buildLayout() {
        trafficLightSpacer.width(66)
        trafficLightSpacer.isHidden = true

        showSidebarButton.contentTintColor = .secondaryLabelColor
        showSidebarButton.symbolConfiguration = .init(pointSize: 13.5, weight: .regular)
        showSidebarButton.isHidden = true
        showSidebarButton.onPress = { [weak self] in self?.actions.onToggleSidebar() }

        titleLabel.font = .systemFont(ofSize: 13.5, weight: .semibold)
        titleLabel.textColor = .labelColor
        subtitleLabel.font = .systemFont(ofSize: 11)
        subtitleLabel.textColor = .secondaryLabelColor

        let titleCol = VPhoneStackView.vertical(spacing: 1, [titleLabel, subtitleLabel])

        syncBadgeButton.small()
        syncBadgeButton.wantsLayer = true
        syncBadgeButton.layer?.cornerRadius = 6
        syncBadgeButton.layer?.backgroundColor = NSColor.controlAccentColor.withAlphaComponent(0.16).cgColor
        syncBadgeButton.contentTintColor = .controlAccentColor
        syncBadgeButton.isHidden = true
        syncBadgeButton.onPress = { [weak self] in self?.actions.onToggleSync(false) }

        toolsButton.font = .systemFont(ofSize: 12, weight: .medium)
        toolsButton.symbolConfiguration = .init(pointSize: 12.5, weight: .regular)
        toolsButton.contentTintColor = .labelColor
        toolsButton.onPress = { [weak self] in self?.showToolsMenu() }
        attentionDot.isHidden = true

        let toolsGroup = VPhoneStackView.horizontal(spacing: 3, [toolsButton, attentionDot])

        smallPhoneIcon.image = .symbol("iphone.gen2", label: "较小")
        smallPhoneIcon.symbolConfiguration = .init(pointSize: 10, weight: .regular)
        smallPhoneIcon.contentTintColor = .tertiaryLabelColor

        sizeSlider.controlSize = .mini
        sizeSlider.width(88)
        sizeSlider.toolTip = "调整设备墙卡片尺寸"
        sizeSlider.target = self
        sizeSlider.action = #selector(sizeSlid)

        largePhoneIcon.image = .symbol("iphone.gen2", label: "较大")
        largePhoneIcon.symbolConfiguration = .init(pointSize: 14, weight: .regular)
        largePhoneIcon.contentTintColor = .tertiaryLabelColor

        for btn in [listModeButton, focusButton, appearanceButton] {
            btn.contentTintColor = .secondaryLabelColor
            btn.symbolConfiguration = .init(pointSize: 13, weight: .regular)
        }
        listModeButton.onPress = { [weak self] in self?.actions.onSwitchToList() }
        focusButton.onPress = { [weak self] in self?.actions.onOpenFirstFocus() }
        appearanceButton.onPress = { [weak self] in self?.actions.onToggleAppearance() }

        let row = VPhoneStackView.horizontal(spacing: 12, insets: NSEdgeInsets(horizontal: 16, vertical: 8), [
            trafficLightSpacer,
            showSidebarButton,
            titleCol,
            NSView().flexibleWidth(),
            syncBadgeButton,
            toolsGroup,
            VPhoneStackView.horizontal(spacing: 5, [smallPhoneIcon, sizeSlider, largePhoneIcon]),
            focusButton,
            listModeButton,
            appearanceButton,
        ])
        row.height(50)

        let stack = VPhoneStackView.vertical(spacing: 0, [])
        stack.addFullWidth(row)
        stack.addFullWidth(VPhoneWallDivider())
        embed(stack)
    }

    func update(
        isSyncEnabled: Bool,
        selectedCount: Int,
        runningCount: Int,
        pausedCount: Int,
        stoppedCount: Int,
        cardWidth: CGFloat,
        hostNeedsAttention: Bool,
        bundleNeedsAttention: Bool,
    ) {
        isSyncOn = isSyncEnabled
        self.selectedCount = selectedCount
        self.runningCount = runningCount
        self.pausedCount = pausedCount
        self.stoppedCount = stoppedCount
        self.hostNeedsAttention = hostNeedsAttention
        self.bundleNeedsAttention = bundleNeedsAttention

        if pausedCount > 0 {
            subtitleLabel.stringValue = "\(runningCount) 台运行中 · \(pausedCount) 台已暂停"
        } else {
            subtitleLabel.stringValue = "\(runningCount) 台运行中"
        }

        syncBadgeButton.isHidden = !isSyncEnabled
        if isSyncEnabled {
            syncBadgeButton.title = "  ● 同步操控 (\(selectedCount))  "
        }

        attentionDot.isHidden = !(hostNeedsAttention || bundleNeedsAttention)
        focusButton.isEnabled = runningCount > 0

        if abs(sizeSlider.doubleValue - Double(cardWidth)) > 0.5 {
            sizeSlider.doubleValue = Double(cardWidth)
        }
    }

    private func showToolsMenu() {
        let menu = NSMenu()
        menu.autoenablesItems = false

        let syncTitle = isSyncOn ? "关闭群控同步操控（已选 \(selectedCount) 台）" : "开启群控同步操控…"
        menu.addItem(VPhoneMenuItem(syncTitle) { [weak self] in
            guard let self else { return }
            self.actions.onToggleSync(!self.isSyncOn)
        })
        menu.addItem(VPhoneMenuItem("全选运行中设备", isEnabled: runningCount > 0) { [weak self] in
            self?.actions.onSelectRunning()
        })
        menu.addItem(VPhoneMenuItem("清空同步勾选", isEnabled: selectedCount > 0) { [weak self] in
            self?.actions.onClearSelection()
        })
        menu.addItem(.separator())

        menu.addItem(VPhoneMenuItem("批量启动（设备墙）", isEnabled: stoppedCount > 0) { [weak self] in
            self?.actions.onBatchStart()
        })
        menu.addItem(VPhoneMenuItem("一键全暂停（并回收内存）", isEnabled: runningCount > 0) { [weak self] in
            self?.actions.onPauseAll()
        })
        menu.addItem(VPhoneMenuItem("全部恢复运行", isEnabled: pausedCount > 0) { [weak self] in
            self?.actions.onResumeAll()
        })
        menu.addItem(VPhoneMenuItem("批量停止", isEnabled: (runningCount + pausedCount) > 0) { [weak self] in
            self?.actions.onBatchStop()
        })
        menu.addItem(.separator())

        menu.addItem(VPhoneMenuItem("批量安装 IPA…", isEnabled: runningCount > 0) { [weak self] in
            self?.actions.onBatchInstallIPA()
        })
        menu.addItem(VPhoneMenuItem("批量快照复位…", isEnabled: (runningCount + pausedCount + stoppedCount) > 0) { [weak self] in
            self?.actions.onBatchSnapshotRevert()
        })
        menu.addItem(VPhoneMenuItem("内存上限与冷启并发设置…") { [weak self] in
            guard let self else { return }
            self.actions.onOpenPolicyPopover(self.toolsButton)
        })
        menu.addItem(.separator())

        let bundleTitle = bundleNeedsAttention ? "核心组件 (Core Bundle)… ⚠" : "核心组件 (Core Bundle)…"
        menu.addItem(VPhoneMenuItem(bundleTitle) { [weak self] in
            self?.actions.onOpenPanel(.coreBundle)
        })
        menu.addItem(VPhoneMenuItem("固件缓存 (IPSW)…") { [weak self] in
            self?.actions.onOpenPanel(.ipswCache)
        })
        if hostNeedsAttention {
            menu.addItem(VPhoneMenuItem("宿主机环境检查… ⚠") { [weak self] in
                self?.actions.onOpenPanel(.hostSetup)
            })
        }
        menu.addItem(VPhoneMenuItem("切换到列表视图") { [weak self] in
            self?.actions.onSwitchToList()
        })

        let origin = NSPoint(x: 0, y: toolsButton.bounds.height + 6)
        menu.popUp(positioning: nil, at: origin, in: toolsButton)
    }

    @objc private func sizeSlid() {
        actions.onCardWidthChanged(CGFloat(sizeSlider.doubleValue))
    }
}

private final class AttentionDotView: NSView {
    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        width(6).height(6)
    }

    @available(*, unavailable)
    required init?(coder _: NSCoder) {
        nil
    }

    override func draw(_: NSRect) {
        NSColor.systemOrange.setFill()
        NSBezierPath(ovalIn: bounds).fill()
    }
}
