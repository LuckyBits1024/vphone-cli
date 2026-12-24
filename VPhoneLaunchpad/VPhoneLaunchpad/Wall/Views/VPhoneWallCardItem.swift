import AppKit
import VPhoneInterfaceKit

/// One tile in the Device Wall `NSCollectionView`.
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
        var onTouchBegin: (VPhoneWallNormalizedPoint) -> Void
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

    private let cardBox = NSView()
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

    private let homeButton = VPhoneButton("", symbol: "house", look: .borderless, help: String(localized: "Home"))
    private let pauseButton = VPhoneButton("", symbol: "pause.fill", look: .borderless, help: String(localized: "Pause"))
    private let powerButton = VPhoneButton("", symbol: "play.fill", look: .borderless, help: String(localized: "Start"))
    private let focusButton = VPhoneButton("", symbol: "arrow.up.left.and.arrow.down.right", look: .borderless, help: String(localized: "Focus Window"))
    private let fpsLabel = NSTextField(labelWithString: "")

    override func loadView() {
        let root = NSView(frame: NSRect(x: 0, y: 0, width: 240, height: 420))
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
        cardBox.wantsLayer = true
        cardBox.layer?.cornerRadius = 10
        cardBox.layer?.borderWidth = 1
        cardBox.layer?.borderColor = NSColor.separatorColor.cgColor
        cardBox.layer?.backgroundColor = NSColor.controlBackgroundColor.cgColor
        cardBox.layer?.masksToBounds = true
        view.embed(cardBox)

        // Header
        statusDot.wantsLayer = true
        statusDot.layer?.cornerRadius = 4
        statusDot.width(8).height(8)

        nameLabel.font = .systemFont(ofSize: 12, weight: .semibold)
        nameLabel.lineBreakMode = .byTruncatingTail
        nameLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

        metaLabel.font = .monospacedDigitSystemFont(ofSize: 10, weight: .regular)
        metaLabel.textColor = .secondaryLabelColor

        badgeLabel.font = .systemFont(ofSize: 9, weight: .semibold)
        badgeLabel.textColor = .white
        badgeLabel.wantsLayer = true
        badgeLabel.layer?.cornerRadius = 4
        badgeLabel.layer?.masksToBounds = true
        badgeLabel.alignment = .center
        badgeLabel.isHidden = true

        let header = VPhoneStackView.horizontal(spacing: 6, insets: NSEdgeInsets(horizontal: 8, vertical: 6), [
            selectCheck, statusDot, nameLabel, badgeLabel, metaLabel,
        ])
        header.height(30)

        // Screen container
        let screenContainer = NSView()
        screenContainer.wantsLayer = true
        screenContainer.layer?.backgroundColor = NSColor.black.cgColor
        screenContainer.embed(displayView)

        overlayView.wantsLayer = true
        overlayView.layer?.backgroundColor = NSColor.black.withAlphaComponent(0.62).cgColor
        screenContainer.embed(overlayView)

        overlayIcon.symbolConfiguration = .init(pointSize: 28, weight: .regular)
        overlayIcon.contentTintColor = .secondaryLabelColor
        overlayTitle.font = .systemFont(ofSize: 12, weight: .medium)
        overlayTitle.textColor = .white
        overlayTitle.alignment = .center
        overlaySubtitle.font = .systemFont(ofSize: 11)
        overlaySubtitle.textColor = NSColor.white.withAlphaComponent(0.75)
        overlaySubtitle.alignment = .center
        overlaySubtitle.maximumNumberOfLines = 2
        overlaySubtitle.lineBreakMode = .byTruncatingTail
        overlayPrimaryButton.small()
        overlaySecondaryButton.small()
        overlaySecondaryButton.isHidden = true

        let overlayButtons = VPhoneStackView.horizontal(spacing: 6, [overlayPrimaryButton, overlaySecondaryButton])
        let overlayStack = VPhoneStackView.vertical(spacing: 8, alignment: .centerX, [
            overlayIcon, overlaySpinner, overlayTitle, overlaySubtitle, overlayButtons,
        ])
        overlayView.embedCentered(overlayStack, margin: 12)

        // Footer quick actions
        fpsLabel.font = .monospacedDigitSystemFont(ofSize: 10, weight: .regular)
        fpsLabel.textColor = .secondaryLabelColor
        fpsLabel.flexibleWidth()
        let footer = VPhoneStackView.horizontal(spacing: 6, insets: NSEdgeInsets(horizontal: 8, vertical: 4), [
            homeButton, pauseButton, powerButton, fpsLabel, focusButton,
        ])
        footer.height(28)

        let dividerTop = VPhoneDivider()
        let dividerBottom = VPhoneDivider()
        let stack = VPhoneStackView.vertical(spacing: 0, [])
        stack.addFullWidth(header)
        stack.addFullWidth(dividerTop)
        stack.addFullWidth(screenContainer)
        stack.addFullWidth(dividerBottom)
        stack.addFullWidth(footer)
        screenContainer.setContentHuggingPriority(.init(1), for: .vertical)
        cardBox.embed(stack)

        // Wire static actions
        selectCheck.onChange = { [weak self] on in self?.callbacks?.onToggleSelect(on) }
        homeButton.onPress = { [weak self] in self?.callbacks?.onHome() }
        pauseButton.onPress = { [weak self] in self?.callbacks?.onPauseOrResume() }
        focusButton.onPress = { [weak self] in self?.callbacks?.onFocus() }

        displayView.onDoubleClick = { [weak self] in self?.callbacks?.onFocus() }
        displayView.onHoverChanged = { [weak self] hovering in self?.callbacks?.onHover(hovering) }
        displayView.onTouchBegin = { [weak self] pt in self?.callbacks?.onTouchBegin(pt) }
        displayView.onTouchMove = { [weak self] pt in self?.callbacks?.onTouchMove(pt) }
        displayView.onTouchEnd = { [weak self] pt in self?.callbacks?.onTouchEnd(pt) }
        displayView.onScroll = { [weak self] ph, dx, dy, pt in self?.callbacks?.onScroll(ph, dx, dy, pt) }
        displayView.onDropIPA = { [weak self] url in self?.callbacks?.onDropIPA(url) }
        displayView.onMetrics = { [weak self] fps, w, h, tr in self?.callbacks?.onMetrics(fps, w, h, tr) }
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

        selectCheck.isOn = isSelected
        nameLabel.stringValue = machine.name

        if let memMB = telemetry?.currentMemoryMB, memMB > 0 {
            metaLabel.stringValue = String(format: "%.1fG", Double(memMB) / 1024.0)
        } else {
            metaLabel.stringValue = "\(machine.memoryMB / 1024)G"
        }

        // Border & sync badge
        if case .panicked = phase {
            cardBox.layer?.borderWidth = 2
            cardBox.layer?.borderColor = NSColor.systemRed.cgColor
            badgeLabel.isHidden = true
        } else if isSyncEnabled, isSelected {
            cardBox.layer?.borderWidth = 2
            let color: NSColor = isLeader ? .controlAccentColor : .systemTeal
            cardBox.layer?.borderColor = color.cgColor
            badgeLabel.stringValue = isLeader ? " " + String(localized: "Lead") + " " : " " + String(localized: "Sync") + " "
            badgeLabel.layer?.backgroundColor = color.cgColor
            badgeLabel.isHidden = false
        } else {
            cardBox.layer?.borderWidth = 1
            cardBox.layer?.borderColor = NSColor.separatorColor.cgColor
            badgeLabel.isHidden = true
        }

        // Phase presentation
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
            overlayTitle.stringValue = bootError == nil ? String(localized: "Stopped") : String(localized: "Boot Failed")
            overlaySubtitle.stringValue = bootError ?? (machine.restoreInfo.map { "iOS \($0.ios.version)" } ?? "")
            overlayPrimaryButton.isHidden = false
            overlayPrimaryButton.title = String(localized: "Start")
            overlayPrimaryButton.onPress = { [weak self] in self?.callbacks?.onStart() }

            homeButton.isEnabled = false
            pauseButton.isEnabled = false
            focusButton.isEnabled = false
            powerButton.setSymbol("play.fill", label: String(localized: "Start"))
            powerButton.toolTip = String(localized: "Start in Device Wall")
            powerButton.onPress = { [weak self] in self?.callbacks?.onStart() }
            fpsLabel.stringValue = ""

        case let .queued(position):
            statusDot.layer?.backgroundColor = NSColor.systemOrange.cgColor
            displayView.disconnect()
            overlayView.isHidden = false
            overlayIcon.isHidden = true
            overlaySpinner.isHidden = false
            overlayTitle.stringValue = String(localized: "Queued #\(position)")
            overlaySubtitle.stringValue = String(localized: "Waiting for boot slot…")
            overlayPrimaryButton.isHidden = false
            overlayPrimaryButton.title = String(localized: "Cancel")
            overlayPrimaryButton.onPress = { [weak self] in self?.callbacks?.onCancelQueue() }

            homeButton.isEnabled = false
            pauseButton.isEnabled = false
            focusButton.isEnabled = false
            powerButton.setSymbol("xmark.circle", label: String(localized: "Cancel"))
            powerButton.onPress = { [weak self] in self?.callbacks?.onCancelQueue() }
            fpsLabel.stringValue = String(localized: "Queued")

        case let .booting(stage):
            statusDot.layer?.backgroundColor = NSColor.systemYellow.cgColor
            overlayView.isHidden = false
            overlayIcon.isHidden = true
            overlaySpinner.isHidden = false
            overlayTitle.stringValue = String(localized: "Booting")
            overlaySubtitle.stringValue = stage
            overlayPrimaryButton.isHidden = false
            overlayPrimaryButton.title = String(localized: "Stop")
            overlayPrimaryButton.onPress = { [weak self] in self?.callbacks?.onStop() }

            homeButton.isEnabled = false
            pauseButton.isEnabled = false
            focusButton.isEnabled = false
            powerButton.setSymbol("stop.fill", label: String(localized: "Stop"))
            powerButton.onPress = { [weak self] in self?.callbacks?.onStop() }
            fpsLabel.stringValue = String(localized: "Booting…")

        case let .running(mode):
            statusDot.layer?.backgroundColor = NSColor.systemGreen.cgColor
            switch mode {
            case let .wall(endpoint):
                overlayView.isHidden = true
                displayView.isInteractionEnabled = true
                displayView.connect(to: endpoint, profile: streamProfile)
                homeButton.isEnabled = true
                pauseButton.isEnabled = true
                pauseButton.setSymbol("pause.fill", label: String(localized: "Pause"))
                pauseButton.toolTip = String(localized: "Pause (reclaim RAM)")
                focusButton.isEnabled = true
                let fps = Int((telemetry?.currentFPS ?? 0).rounded())
                let modeTag = telemetry?.transport == .sharedMemoryUMA ? "ZC" : "HEVC"
                fpsLabel.stringValue = fps > 0 ? "\(fps) fps · \(modeTag)" : modeTag
            case .externalWindow:
                displayView.disconnect()
                overlayView.isHidden = false
                overlayIcon.isHidden = false
                overlayIcon.image = .symbol("macwindow", label: String(localized: "External Window"))
                overlayTitle.stringValue = String(localized: "Running Externally")
                overlaySubtitle.stringValue = String(localized: "Restart in Device Wall to view screen")
                overlayPrimaryButton.isHidden = false
                overlayPrimaryButton.title = String(localized: "Switch to Wall")
                overlayPrimaryButton.onPress = { [weak self] in self?.callbacks?.onSwitchToWall() }
                homeButton.isEnabled = false
                pauseButton.isEnabled = true
                pauseButton.setSymbol("pause.fill", label: String(localized: "Pause"))
                focusButton.isEnabled = false
                fpsLabel.stringValue = String(localized: "External")
            }
            powerButton.setSymbol("stop.fill", label: String(localized: "Stop"))
            powerButton.toolTip = String(localized: "Stop")
            powerButton.onPress = { [weak self] in self?.callbacks?.onStop() }

        case .paused:
            statusDot.layer?.backgroundColor = NSColor.systemOrange.cgColor
            displayView.updateProfile(.suspended)
            overlayView.isHidden = false
            overlayIcon.isHidden = false
            overlayIcon.image = .symbol("pause.circle.fill", label: String(localized: "Paused"))
            overlayTitle.stringValue = String(localized: "Paused")
            overlaySubtitle.stringValue = String(localized: "0% CPU · RAM reclaimed")
            overlayPrimaryButton.isHidden = false
            overlayPrimaryButton.title = String(localized: "Resume")
            overlayPrimaryButton.onPress = { [weak self] in self?.callbacks?.onPauseOrResume() }
            homeButton.isEnabled = false
            pauseButton.isEnabled = true
            pauseButton.setSymbol("play.fill", label: String(localized: "Resume"))
            pauseButton.toolTip = String(localized: "Resume")
            focusButton.isEnabled = true
            powerButton.setSymbol("stop.fill", label: String(localized: "Stop"))
            powerButton.onPress = { [weak self] in self?.callbacks?.onStop() }
            fpsLabel.stringValue = String(localized: "Paused")

        case .panicked:
            statusDot.layer?.backgroundColor = NSColor.systemRed.cgColor
            displayView.disconnect()
            overlayView.isHidden = false
            overlayIcon.isHidden = false
            overlayIcon.image = .symbol("exclamationmark.octagon.fill", color: .systemRed, label: String(localized: "Kernel Panic"))
            overlayTitle.stringValue = String(localized: "Kernel Panic")
            overlaySubtitle.stringValue = String(localized: "Inspect console log or stop VM")
            overlayPrimaryButton.isHidden = false
            overlayPrimaryButton.title = String(localized: "Console")
            overlayPrimaryButton.onPress = { [weak self] in self?.callbacks?.onOpenConsole() }
            overlaySecondaryButton.isHidden = false
            overlaySecondaryButton.title = String(localized: "Stop")
            overlaySecondaryButton.onPress = { [weak self] in self?.callbacks?.onStop() }
            homeButton.isEnabled = false
            pauseButton.isEnabled = false
            focusButton.isEnabled = false
            powerButton.setSymbol("stop.fill", label: String(localized: "Stop"))
            powerButton.onPress = { [weak self] in self?.callbacks?.onStop() }
            fpsLabel.stringValue = String(localized: "Panic")
        }

        if let ripple, ripple.id != lastRippleID {
            lastRippleID = ripple.id
            displayView.showSyncRipple(at: ripple.point)
        }

        // Attach dynamic context menu
        let menu = VPhoneDynamicMenu { [weak self] in
            self?.callbacks?.contextMenuProvider() ?? []
        }
        view.menu = menu
    }
}
