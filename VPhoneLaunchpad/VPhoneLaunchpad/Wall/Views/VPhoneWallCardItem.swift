import AppKit
import VPhoneInterfaceKit

/// Floating phone card displayed on the Device Wall dot-grid canvas for active
/// (running, booting, queued, paused, or panicked) instances.
final class VPhoneWallCardItem: NSCollectionViewItem {
    static let reuseIdentifier = NSUserInterfaceItemIdentifier("VPhoneWallCardItem")

    struct Callbacks {
        var onToggleSelect: (Bool) -> Void
        var onStart: () -> Void
        var onCancelQueue: () -> Void
        var onPauseOrResume: () -> Void
        var onStop: () -> Void
        var onHome: () -> Void
        var onFocus: () -> Void
        var onSwitchToWall: () -> Void
        var onOpenConsole: () -> Void
        var onHover: (Bool) -> Void
        var onTouchBegin: (VPhoneWallNormalizedPoint, Int) -> Void
        var onTouchMove: (VPhoneWallNormalizedPoint) -> Void
        var onTouchEnd: (VPhoneWallNormalizedPoint) -> Void
        var onScroll: (String, Double, Double, VPhoneWallNormalizedPoint) -> Void
        var onDropIPA: (URL) -> Void
        var onMetrics: (Double, Int, Int, VPhoneWallTelemetry.FrameTransport) -> Void
        var contextMenuProvider: () -> [NSMenuItem]
    }

    private var machinePath: VPhoneLaunchpadMachinePath?
    private var callbacks: Callbacks?
    private var lastRippleID: UUID?

    private let shadowHost = NSView()
    private let cardBox = WallCardBoxView()
    private let selectCheck = VPhoneCheckbox("")
    private let statusDot = NSView()
    private let nameLabel = NSTextField(labelWithString: "")
    private let metaLabel = NSTextField(labelWithString: "")
    private let badgeLabel = NSTextField(labelWithString: "")

    let displayView = VPhoneWallDisplayView()
    private let overlayView = NSView()
    private let overlayIcon = NSImageView()
    private let overlayTitle = NSTextField(labelWithString: "")
    private let overlaySubtitle = NSTextField(labelWithString: "")
    private let overlayPrimaryButton = VPhoneButton("")
    private let overlaySecondaryButton = VPhoneButton("")
    private let overlaySpinner = VPhoneSpinnerView()

    private let homeButton = VPhoneButton("", symbol: "house", look: .borderless, help: "主屏幕")
    private let pauseButton = VPhoneButton("", symbol: "pause.fill", look: .borderless, help: "暂停并回收内存")
    private let powerButton = VPhoneButton("", symbol: "stop.fill", look: .borderless, help: "停止")
    private let focusButton = VPhoneButton("", symbol: "arrow.up.left.and.arrow.down.right", look: .borderless, help: "单机专注窗口")
    private let fpsLabel = NSTextField(labelWithString: "")

    override func loadView() {
        let root = NSView(frame: NSRect(x: 0, y: 0, width: 260, height: 520))
        root.wantsLayer = true
        self.view = root
        buildLayout()
    }

    override func prepareForReuse() {
        super.prepareForReuse()
        displayView.disconnect()
        machinePath = nil
        callbacks = nil
        lastRippleID = nil
    }

    private func buildLayout() {
        shadowHost.wantsLayer = true
        shadowHost.shadow = NSShadow()
        shadowHost.layer?.shadowColor = NSColor.black.cgColor
        shadowHost.layer?.shadowOpacity = 0.14
        shadowHost.layer?.shadowRadius = 10
        shadowHost.layer?.shadowOffset = CGSize(width: 0, height: -4)
        view.embed(shadowHost, insets: NSEdgeInsets(all: 4))

        cardBox.wantsLayer = true
        cardBox.layer?.cornerRadius = 14
        cardBox.layer?.masksToBounds = true
        shadowHost.embed(cardBox)

        // Slim top chrome
        statusDot.wantsLayer = true
        statusDot.layer?.cornerRadius = 3.5
        statusDot.width(7).height(7)

        nameLabel.font = .systemFont(ofSize: 12, weight: .semibold)
        nameLabel.lineBreakMode = .byTruncatingTail
        nameLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

        metaLabel.font = .monospacedDigitSystemFont(ofSize: 10.5, weight: .regular)
        metaLabel.textColor = .secondaryLabelColor

        badgeLabel.font = .systemFont(ofSize: 9.5, weight: .semibold)
        badgeLabel.textColor = .white
        badgeLabel.wantsLayer = true
        badgeLabel.layer?.cornerRadius = 4
        badgeLabel.layer?.masksToBounds = true
        badgeLabel.alignment = .center
        badgeLabel.isHidden = true

        let header = VPhoneStackView.horizontal(spacing: 6, insets: NSEdgeInsets(horizontal: 10, vertical: 6), [
            selectCheck, statusDot, nameLabel, badgeLabel, NSView().flexibleWidth(), metaLabel,
        ])
        header.height(30)

        // Screen viewport
        let screenContainer = NSView()
        screenContainer.wantsLayer = true
        screenContainer.layer?.backgroundColor = NSColor.black.cgColor
        screenContainer.embed(displayView)

        overlayView.wantsLayer = true
        overlayView.appearance = NSAppearance(named: .darkAqua)
        overlayView.layer?.backgroundColor = NSColor.black.withAlphaComponent(0.72).cgColor
        screenContainer.embed(overlayView)

        overlayIcon.symbolConfiguration = .init(pointSize: 28, weight: .light)
        overlayIcon.contentTintColor = NSColor.white.withAlphaComponent(0.7)
        overlayTitle.font = .systemFont(ofSize: 13, weight: .semibold)
        overlayTitle.textColor = .white
        overlayTitle.alignment = .center
        overlaySubtitle.font = .systemFont(ofSize: 11)
        overlaySubtitle.textColor = NSColor.white.withAlphaComponent(0.75)
        overlaySubtitle.alignment = .center
        overlaySubtitle.maximumNumberOfLines = 2
        overlaySubtitle.lineBreakMode = .byTruncatingTail

        overlayPrimaryButton.small()
        overlayPrimaryButton.bezelColor = .controlAccentColor
        overlaySecondaryButton.small()
        overlaySecondaryButton.isHidden = true

        let overlayButtons = VPhoneStackView.horizontal(spacing: 6, [overlayPrimaryButton, overlaySecondaryButton])
        let overlayStack = VPhoneStackView.vertical(spacing: 8, alignment: .centerX, [
            overlayIcon, overlaySpinner, overlayTitle, overlaySubtitle, overlayButtons,
        ])
        overlayView.embedCentered(overlayStack, margin: 14)

        // Slim bottom chrome
        fpsLabel.font = .monospacedDigitSystemFont(ofSize: 10, weight: .regular)
        fpsLabel.textColor = .tertiaryLabelColor
        fpsLabel.flexibleWidth()
        for btn in [homeButton, pauseButton, powerButton, focusButton] {
            btn.contentTintColor = .secondaryLabelColor
        }
        let footer = VPhoneStackView.horizontal(spacing: 6, insets: NSEdgeInsets(horizontal: 10, vertical: 4), [
            homeButton, pauseButton, powerButton, fpsLabel, focusButton,
        ])
        footer.height(28)

        let stack = VPhoneStackView.vertical(spacing: 0, [])
        stack.addFullWidth(header)
        stack.addFullWidth(VPhoneWallDivider())
        stack.addFullWidth(screenContainer)
        stack.addFullWidth(VPhoneWallDivider())
        stack.addFullWidth(footer)
        screenContainer.setContentHuggingPriority(.init(1), for: .vertical)
        cardBox.embed(stack)

        selectCheck.onChange = { [weak self] on in self?.callbacks?.onToggleSelect(on) }
        homeButton.onPress = { [weak self] in self?.callbacks?.onHome() }
        pauseButton.onPress = { [weak self] in self?.callbacks?.onPauseOrResume() }
        focusButton.onPress = { [weak self] in self?.callbacks?.onFocus() }

        displayView.onDoubleClick = { [weak self] in self?.callbacks?.onFocus() }
        displayView.onHoverChanged = { [weak self] hovering in self?.callbacks?.onHover(hovering) }
        displayView.onTouchBegin = { [weak self] pt, edge in self?.callbacks?.onTouchBegin(pt, edge) }
        displayView.onTouchMove = { [weak self] pt in self?.callbacks?.onTouchMove(pt) }
        displayView.onTouchEnd = { [weak self] pt in self?.callbacks?.onTouchEnd(pt) }
        displayView.onScroll = { [weak self] ph, dx, dy, pt in self?.callbacks?.onScroll(ph, dx, dy, pt) }
        displayView.onDropIPA = { [weak self] url in self?.callbacks?.onDropIPA(url) }
        displayView.onMetrics = { [weak self] fps, w, h, tr in self?.callbacks?.onMetrics(fps, w, h, tr) }
    }

    func refreshAppearance() {
        cardBox.needsDisplay = true
        view.needsDisplay = true
    }

    func configure(
        machine: VPhoneLaunchpadMachine,
        phase: VPhoneWallMachinePhase,
        telemetry: VPhoneWallTelemetry?,
        bootError: String?,
        isSelected: Bool,
        isSyncEnabled: Bool,
        isLeader: Bool,
        ripple: VPhoneWallSyncRipple?,
        streamProfile: VPhoneWallStreamProfile,
        callbacks: Callbacks,
    ) {
        self.machinePath = machine.path
        self.callbacks = callbacks

        selectCheck.isHidden = !(isSyncEnabled || isSelected)
        selectCheck.isOn = isSelected
        nameLabel.stringValue = machine.name

        if let memMB = telemetry?.currentMemoryMB, memMB > 0 {
            metaLabel.stringValue = String(format: "%.1fG", Double(memMB) / 1024.0)
        } else {
            metaLabel.stringValue = "\(machine.memoryMB / 1024)G"
        }

        if case .panicked = phase {
            cardBox.highlightBorderColor = .systemRed
            badgeLabel.isHidden = true
        } else if isSyncEnabled, isSelected {
            let color: NSColor = isLeader ? .controlAccentColor : .systemTeal
            cardBox.highlightBorderColor = color
            badgeLabel.stringValue = isLeader ? " 主控 " : " 同步 "
            badgeLabel.layer?.backgroundColor = color.cgColor
            badgeLabel.isHidden = false
        } else {
            cardBox.highlightBorderColor = nil
            badgeLabel.isHidden = true
        }

        overlaySpinner.isHidden = true
        overlaySecondaryButton.isHidden = true
        displayView.isInteractionEnabled = false

        switch phase {
        case .stopped:
            statusDot.layer?.backgroundColor = NSColor.tertiaryLabelColor.cgColor
            displayView.disconnect()
            overlayView.isHidden = false
            overlayIcon.isHidden = false
            overlayIcon.image = .symbol("iphone", label: machine.name)
            overlayTitle.stringValue = bootError == nil ? "已停止" : "启动失败"
            overlaySubtitle.stringValue = bootError ?? (machine.restoreInfo.map { "iOS \($0.ios.version)" } ?? "")
            overlayPrimaryButton.isHidden = false
            overlayPrimaryButton.title = "启动"
            overlayPrimaryButton.onPress = { [weak self] in self?.callbacks?.onStart() }

            homeButton.isEnabled = false
            pauseButton.isEnabled = false
            focusButton.isEnabled = false
            powerButton.setSymbol("play.fill", label: "启动")
            powerButton.onPress = { [weak self] in self?.callbacks?.onStart() }
            fpsLabel.stringValue = ""

        case let .queued(position):
            statusDot.layer?.backgroundColor = NSColor.systemOrange.cgColor
            displayView.disconnect()
            overlayView.isHidden = false
            overlayIcon.isHidden = true
            overlaySpinner.isHidden = false
            overlayTitle.stringValue = "排队中 #\(position)"
            overlaySubtitle.stringValue = "等待并发启动槽位…"
            overlayPrimaryButton.isHidden = false
            overlayPrimaryButton.title = "取消排队"
            overlayPrimaryButton.onPress = { [weak self] in self?.callbacks?.onCancelQueue() }

            homeButton.isEnabled = false
            pauseButton.isEnabled = false
            focusButton.isEnabled = false
            powerButton.setSymbol("xmark.circle", label: "取消")
            powerButton.onPress = { [weak self] in self?.callbacks?.onCancelQueue() }
            fpsLabel.stringValue = "排队中"

        case let .booting(stage):
            statusDot.layer?.backgroundColor = NSColor.systemYellow.cgColor
            overlayView.isHidden = false
            overlayIcon.isHidden = true
            overlaySpinner.isHidden = false
            overlayTitle.stringValue = "正在启动"
            overlaySubtitle.stringValue = stage
            overlayPrimaryButton.isHidden = false
            overlayPrimaryButton.title = "停止"
            overlayPrimaryButton.onPress = { [weak self] in self?.callbacks?.onStop() }

            homeButton.isEnabled = false
            pauseButton.isEnabled = false
            focusButton.isEnabled = false
            powerButton.setSymbol("stop.fill", label: "停止")
            powerButton.onPress = { [weak self] in self?.callbacks?.onStop() }
            fpsLabel.stringValue = "启动中…"

        case let .running(mode):
            statusDot.layer?.backgroundColor = NSColor.systemGreen.cgColor
            switch mode {
            case let .wall(endpoint):
                overlayView.isHidden = true
                displayView.isInteractionEnabled = true
                displayView.connect(to: endpoint, profile: streamProfile)
                homeButton.isEnabled = true
                pauseButton.isEnabled = true
                pauseButton.setSymbol("pause.fill", label: "暂停")
                pauseButton.toolTip = "暂停并回收空闲内存"
                focusButton.isEnabled = true
                let fps = Int((telemetry?.currentFPS ?? 0).rounded())
                let modeTag = telemetry?.transport == .sharedMemoryUMA ? "零拷贝" : "HEVC"
                fpsLabel.stringValue = fps > 0 ? "\(fps) fps · \(modeTag)" : modeTag
            case .externalWindow:
                displayView.disconnect()
                overlayView.isHidden = false
                overlayIcon.isHidden = false
                overlayIcon.image = .symbol("macwindow", label: "外部窗口")
                overlayTitle.stringValue = "外部独立窗口运行中"
                overlaySubtitle.stringValue = "切换为设备墙模式后可在此同屏操控"
                overlayPrimaryButton.isHidden = false
                overlayPrimaryButton.title = "切换到设备墙"
                overlayPrimaryButton.onPress = { [weak self] in self?.callbacks?.onSwitchToWall() }
                homeButton.isEnabled = false
                pauseButton.isEnabled = true
                pauseButton.setSymbol("pause.fill", label: "暂停")
                focusButton.isEnabled = false
                fpsLabel.stringValue = "外部窗口"
            }
            powerButton.setSymbol("stop.fill", label: "停止")
            powerButton.toolTip = "停止虚拟机"
            powerButton.onPress = { [weak self] in self?.callbacks?.onStop() }

        case .paused:
            statusDot.layer?.backgroundColor = NSColor.systemOrange.cgColor
            displayView.updateProfile(.suspended)
            overlayView.isHidden = false
            overlayIcon.isHidden = false
            overlayIcon.image = .symbol("pause.circle.fill", label: "已暂停")
            overlayTitle.stringValue = "已暂停"
            overlaySubtitle.stringValue = "0% CPU · 已回收空闲内存"
            overlayPrimaryButton.isHidden = false
            overlayPrimaryButton.title = "恢复运行"
            overlayPrimaryButton.onPress = { [weak self] in self?.callbacks?.onPauseOrResume() }
            homeButton.isEnabled = false
            pauseButton.isEnabled = true
            pauseButton.setSymbol("play.fill", label: "恢复")
            pauseButton.toolTip = "恢复运行"
            focusButton.isEnabled = true
            powerButton.setSymbol("stop.fill", label: "停止")
            powerButton.onPress = { [weak self] in self?.callbacks?.onStop() }
            fpsLabel.stringValue = "已暂停"

        case .panicked:
            statusDot.layer?.backgroundColor = NSColor.systemRed.cgColor
            displayView.disconnect()
            overlayView.isHidden = false
            overlayIcon.isHidden = false
            overlayIcon.image = .symbol("exclamationmark.octagon.fill", color: .systemRed, label: "内核 Panic")
            overlayTitle.stringValue = "内核异常 (Panic)"
            overlaySubtitle.stringValue = "请查看控制台日志或停止虚拟机"
            overlayPrimaryButton.isHidden = false
            overlayPrimaryButton.title = "查看日志"
            overlayPrimaryButton.onPress = { [weak self] in self?.callbacks?.onOpenConsole() }
            overlaySecondaryButton.isHidden = false
            overlaySecondaryButton.title = "停止"
            overlaySecondaryButton.onPress = { [weak self] in self?.callbacks?.onStop() }
            homeButton.isEnabled = false
            pauseButton.isEnabled = false
            focusButton.isEnabled = false
            powerButton.setSymbol("stop.fill", label: "停止")
            powerButton.onPress = { [weak self] in self?.callbacks?.onStop() }
            fpsLabel.stringValue = "Panic"
        }

        if let ripple, ripple.id != lastRippleID {
            lastRippleID = ripple.id
            displayView.showSyncRipple(at: ripple.point)
        }

        view.menu = VPhoneDynamicMenu { [weak self] in
            self?.callbacks?.contextMenuProvider() ?? []
        }
    }
}

/// Appearance-reactive rounded container for Device Wall cards so card chrome
/// and borders immediately adapt when switching light / dark appearance.
private final class WallCardBoxView: NSView {
    var highlightBorderColor: NSColor? {
        didSet { needsDisplay = true }
    }

    override var wantsUpdateLayer: Bool { true }

    override func updateLayer() {
        effectiveAppearance.performAsCurrentDrawingAppearance {
            layer?.backgroundColor = VPhoneWallPalette.cardChromeBackground.cgColor
            if let highlight = highlightBorderColor {
                layer?.borderWidth = 2
                layer?.borderColor = highlight.cgColor
            } else {
                layer?.borderWidth = 1
                layer?.borderColor = VPhoneWallPalette.warmDivider.cgColor
            }
        }
    }
}
