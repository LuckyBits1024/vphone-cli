import AppKit
import VPhoneInterfaceKit

/// Two-row Device Wall control strip:
/// - Row 1: host memory gauge + guard settings, boot queue status, search, filter, card size slider
/// - Row 2: group sync toggle, selection shortcuts, batch start/pause/resume/stop, batch IPA & snapshot revert
final class VPhoneWallToolbarView: NSView {
    struct Actions {
        var onToggleSync: (Bool) -> Void
        var onSelectRunning: () -> Void
        var onClearSelection: () -> Void
        var onBatchStart: () -> Void
        var onPauseAll: () -> Void
        var onResumeAll: () -> Void
        var onBatchStop: () -> Void
        var onBatchInstallIPA: () -> Void
        var onBatchSnapshotRevert: () -> Void
        var onCancelQueue: () -> Void
        var onSearchChanged: (String) -> Void
        var onFilterChanged: (VPhoneWallFilter) -> Void
        var onCardWidthChanged: (CGFloat) -> Void
        var onReservedMBChanged: (Int) -> Void
        var onBootConcurrencyChanged: (Int) -> Void
    }

    private let actions: Actions

    private let memoryBar = NSProgressIndicator()
    private let memoryLabel = NSTextField(labelWithString: "")
    private let settingsButton = VPhoneButton("", symbol: "slider.horizontal.3", look: .borderless, help: String(localized: "Wall Resource Settings"))
    private let queueLabel = NSTextField(labelWithString: "")
    private let cancelQueueButton = VPhoneButton(String(localized: "Cancel Queue"), look: .borderless)
    private lazy var searchField = VPhoneSearchField(placeholder: String(localized: "Filter machines")) { [weak self] text in
        self?.actions.onSearchChanged(text)
    }
    private let filterPopup = NSPopUpButton(frame: .zero, pullsDown: false)
    private let sizeSlider = NSSlider(value: 240, minValue: 180, maxValue: 360, target: nil, action: nil)

    private let syncToggle = VPhoneButton(String(localized: "Sync Control"), symbol: "dot.radiowaves.left.and.right")
    private let selectRunningButton = VPhoneButton(String(localized: "Select Running"))
    private let clearSelectionButton = VPhoneButton(String(localized: "Clear"))
    private let startButton = VPhoneButton(String(localized: "Start"), symbol: "play.fill")
    private let pauseAllButton = VPhoneButton(String(localized: "Pause All"), symbol: "pause.fill")
    private let resumeAllButton = VPhoneButton(String(localized: "Resume All"), symbol: "play.circle")
    private let stopButton = VPhoneButton(String(localized: "Stop"), symbol: "stop.fill")
    private let installIPAButton = VPhoneButton(String(localized: "Install IPA…"), symbol: "square.and.arrow.down")
    private let snapshotRevertButton = VPhoneButton(String(localized: "Revert Snapshots…"), symbol: "clock.arrow.circlepath")

    private var isSyncOn = false
    private var currentReservedMB = 6144
    private var currentMaxConcurrent = 2
    private var currentHostTotalMB = 16384
    private var settingsPopover: NSPopover?

    init(actions: Actions) {
        self.actions = actions
        super.init(frame: .zero)
        buildLayout()
    }

    @available(*, unavailable)
    required init?(coder _: NSCoder) {
        nil
    }

    private func buildLayout() {
        wantsLayer = true
        layer?.backgroundColor = NSColor.windowBackgroundColor.cgColor

        memoryBar.isIndeterminate = false
        memoryBar.style = .bar
        memoryBar.minValue = 0
        memoryBar.maxValue = 100
        memoryBar.controlSize = .small
        memoryBar.width(120)

        memoryLabel.font = .monospacedDigitSystemFont(ofSize: 11, weight: .medium)
        memoryLabel.textColor = .secondaryLabelColor
        memoryLabel.fixedWidth()

        queueLabel.font = .monospacedDigitSystemFont(ofSize: 11, weight: .regular)
        queueLabel.textColor = .systemOrange
        queueLabel.isHidden = true
        cancelQueueButton.small()
        cancelQueueButton.isHidden = true
        cancelQueueButton.onPress = { [weak self] in self?.actions.onCancelQueue() }

        settingsButton.onPress = { [weak self] in self?.showSettingsPopover() }

        searchField.width(150)

        filterPopup.controlSize = .small
        filterPopup.font = .systemFont(ofSize: NSFont.systemFontSize(for: .small))
        for item in VPhoneWallFilter.allCases {
            filterPopup.addItem(withTitle: item.title)
        }
        filterPopup.target = self
        filterPopup.action = #selector(filterPicked)

        sizeSlider.controlSize = .small
        sizeSlider.width(84)
        sizeSlider.toolTip = String(localized: "Card Size")
        sizeSlider.target = self
        sizeSlider.action = #selector(sizeSlid)

        let row1Spacer = NSView()
        row1Spacer.flexibleWidth()
        let row1 = VPhoneStackView.horizontal(spacing: 8, insets: NSEdgeInsets(horizontal: 12, vertical: 6), [
            memoryBar, memoryLabel, settingsButton, queueLabel, cancelQueueButton,
            row1Spacer, searchField, filterPopup, sizeSlider,
        ])

        for btn in [
            syncToggle, selectRunningButton, clearSelectionButton,
            startButton, pauseAllButton, resumeAllButton, stopButton,
            installIPAButton, snapshotRevertButton,
        ] {
            btn.small()
        }

        syncToggle.onPress = { [weak self] in
            guard let self else { return }
            self.isSyncOn.toggle()
            self.actions.onToggleSync(self.isSyncOn)
        }
        selectRunningButton.onPress = { [weak self] in self?.actions.onSelectRunning() }
        clearSelectionButton.onPress = { [weak self] in self?.actions.onClearSelection() }
        startButton.onPress = { [weak self] in self?.actions.onBatchStart() }
        pauseAllButton.onPress = { [weak self] in self?.actions.onPauseAll() }
        resumeAllButton.onPress = { [weak self] in self?.actions.onResumeAll() }
        stopButton.onPress = { [weak self] in self?.actions.onBatchStop() }
        installIPAButton.onPress = { [weak self] in self?.actions.onBatchInstallIPA() }
        snapshotRevertButton.onPress = { [weak self] in self?.actions.onBatchSnapshotRevert() }

        let row2Spacer = NSView()
        row2Spacer.flexibleWidth()
        let row2 = VPhoneStackView.horizontal(spacing: 6, insets: NSEdgeInsets(horizontal: 12, vertical: 6), [
            syncToggle, selectRunningButton, clearSelectionButton,
            VPhoneDivider(vertical: true).height(16),
            startButton, pauseAllButton, resumeAllButton, stopButton,
            VPhoneDivider(vertical: true).height(16),
            installIPAButton, snapshotRevertButton,
            row2Spacer,
        ])

        let stack = VPhoneStackView.vertical(spacing: 0, [])
        stack.addFullWidth(row1)
        stack.addFullWidth(VPhoneDivider())
        stack.addFullWidth(row2)
        stack.addFullWidth(VPhoneDivider())
        embed(stack)
    }

    func update(
        committedMB: Int,
        budgetMB: Int,
        hostTotalMB: Int,
        reservedMB: Int,
        activeBoots: Int,
        queuedBoots: Int,
        maxConcurrentBoots: Int,
        isSyncEnabled: Bool,
        selectedCount: Int,
        runningCount: Int,
        pausedCount: Int,
        stoppedCount: Int,
        cardWidth: CGFloat,
        filter: VPhoneWallFilter,
    ) {
        currentHostTotalMB = hostTotalMB
        currentReservedMB = reservedMB
        currentMaxConcurrent = maxConcurrentBoots
        isSyncOn = isSyncEnabled

        let pct = hostTotalMB > 0 ? min(100, Double(committedMB) * 100.0 / Double(hostTotalMB)) : 0
        memoryBar.doubleValue = pct
        let usedGB = Double(committedMB) / 1024.0
        let totalGB = Double(hostTotalMB) / 1024.0
        let budgetGB = Double(budgetMB) / 1024.0
        memoryLabel.stringValue = String(format: "RAM %.1f / %.0f GB (Limit %.0f GB)", usedGB, totalGB, budgetGB)
        if committedMB > budgetMB {
            memoryLabel.textColor = .systemRed
        } else if budgetMB > 0, Double(committedMB) > Double(budgetMB) * 0.8 {
            memoryLabel.textColor = .systemOrange
        } else {
            memoryLabel.textColor = .secondaryLabelColor
        }

        let hasQueue = activeBoots > 0 || queuedBoots > 0
        queueLabel.isHidden = !hasQueue
        cancelQueueButton.isHidden = !hasQueue
        if hasQueue {
            queueLabel.stringValue = String(localized: "Booting \(activeBoots)/\(maxConcurrentBoots) · Queued \(queuedBoots)")
        }

        syncToggle.title = isSyncEnabled
            ? String(localized: "Sync On (\(selectedCount))")
            : String(localized: "Sync Off (\(selectedCount))")
        syncToggle.bezelColor = isSyncEnabled ? .controlAccentColor : nil

        clearSelectionButton.isEnabled = selectedCount > 0
        selectRunningButton.isEnabled = runningCount > 0
        startButton.isEnabled = stoppedCount > 0
        pauseAllButton.isEnabled = runningCount > 0
        resumeAllButton.isEnabled = pausedCount > 0
        stopButton.isEnabled = (runningCount + pausedCount + activeBoots + queuedBoots) > 0
        installIPAButton.isEnabled = runningCount > 0
        snapshotRevertButton.isEnabled = (runningCount + pausedCount + stoppedCount) > 0

        if abs(sizeSlider.doubleValue - Double(cardWidth)) > 0.5 {
            sizeSlider.doubleValue = Double(cardWidth)
        }
        if let idx = VPhoneWallFilter.allCases.firstIndex(of: filter), filterPopup.indexOfSelectedItem != idx {
            filterPopup.selectItem(at: idx)
        }
    }

    @objc private func filterPicked() {
        let idx = filterPopup.indexOfSelectedItem
        if VPhoneWallFilter.allCases.indices.contains(idx) {
            actions.onFilterChanged(VPhoneWallFilter.allCases[idx])
        }
    }

    @objc private func sizeSlid() {
        actions.onCardWidthChanged(CGFloat(sizeSlider.doubleValue))
    }

    private func showSettingsPopover() {
        if let popover = settingsPopover, popover.isShown {
            popover.close()
            return
        }
        let vc = NSViewController()
        let reservedStepper = NSStepper()
        reservedStepper.minValue = 4
        reservedStepper.maxValue = Double(max(4, (currentHostTotalMB / 1024) - 2))
        reservedStepper.increment = 2
        reservedStepper.integerValue = max(4, currentReservedMB / 1024)

        let reservedValueLabel = NSTextField(labelWithString: "\(reservedStepper.integerValue) GB")
        reservedValueLabel.font = .monospacedDigitSystemFont(ofSize: 12, weight: .medium)

        let concStepper = NSStepper()
        concStepper.minValue = 1
        concStepper.maxValue = 4
        concStepper.increment = 1
        concStepper.integerValue = currentMaxConcurrent

        let concValueLabel = NSTextField(labelWithString: "\(concStepper.integerValue)")
        concValueLabel.font = .monospacedDigitSystemFont(ofSize: 12, weight: .medium)

        let handler = SettingsPopoverHandler(
            onReserved: { [weak self, reservedStepper, reservedValueLabel] in
                let gb = reservedStepper.integerValue
                reservedValueLabel.stringValue = "\(gb) GB"
                self?.actions.onReservedMBChanged(gb * 1024)
            },
            onConcurrency: { [weak self, concStepper, concValueLabel] in
                let c = concStepper.integerValue
                concValueLabel.stringValue = "\(c)"
                self?.actions.onBootConcurrencyChanged(c)
            },
        )
        reservedStepper.target = handler
        reservedStepper.action = #selector(SettingsPopoverHandler.reservedChanged)
        concStepper.target = handler
        concStepper.action = #selector(SettingsPopoverHandler.concurrencyChanged)
        objc_setAssociatedObject(vc, "handler", handler, .OBJC_ASSOCIATION_RETAIN_NONATOMIC)

        let rowA = VPhoneStackView.horizontal(spacing: 8, [
            NSTextField(labelWithString: String(localized: "Host Reserved RAM:")),
            reservedValueLabel,
            reservedStepper,
        ])
        let rowB = VPhoneStackView.horizontal(spacing: 8, [
            NSTextField(labelWithString: String(localized: "Max Concurrent Boots:")),
            concValueLabel,
            concStepper,
        ])
        let root = VPhoneStackView.vertical(spacing: 10, insets: NSEdgeInsets(all: 12), [rowA, rowB])
        vc.view = root

        let popover = NSPopover()
        popover.behavior = .transient
        popover.contentViewController = vc
        popover.show(relativeTo: settingsButton.bounds, of: settingsButton, preferredEdge: .maxY)
        settingsPopover = popover
    }
}

private final class SettingsPopoverHandler: NSObject {
    let onReserved: () -> Void
    let onConcurrency: () -> Void

    init(onReserved: @escaping () -> Void, onConcurrency: @escaping () -> Void) {
        self.onReserved = onReserved
        self.onConcurrency = onConcurrency
    }

    @objc func reservedChanged() { onReserved() }
    @objc func concurrencyChanged() { onConcurrency() }
}
