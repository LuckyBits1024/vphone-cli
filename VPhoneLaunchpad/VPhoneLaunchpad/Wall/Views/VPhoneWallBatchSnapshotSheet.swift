import AppKit
import VPhoneInterfaceKit

/// Sheet for batch snapshot reversion across multiple machines:
/// scans snapshots, offers common named snapshot or per-machine latest,
/// and orchestrates `stop → revert → optional Device Wall restart`.
final class VPhoneWallBatchSnapshotSheet: VPhoneSheetController {
    typealias Path = VPhoneLaunchpadMachinePath

    private let wall: VPhoneWallSessionStore
    private let targets: [Path]

    private let modeControl = NSSegmentedControl(labels: [
        String(localized: "Common Snapshot"),
        String(localized: "Latest Per Machine"),
    ], trackingMode: .selectOne, target: nil, action: nil)
    private let snapshotPopup = NSPopUpButton(frame: .zero, pullsDown: false)
    private let restartCheck = VPhoneCheckbox(String(localized: "Restart in Device Wall after revert"))
    private let statusStack = VPhoneStackView.vertical(spacing: 6, [])
    private let revertButton = VPhoneButton(String(localized: "Revert"), look: .prominent)
    private let retryButton = VPhoneButton(String(localized: "Retry Failed"))
    private let closeButton = VPhoneButton(String(localized: "Done"))

    private var rowLabels: [Path: NSTextField] = [:]
    private var inventory: VPhoneWallBatchCoordinator.SnapshotInventory?
    private var isScanning = true
    private var isExecuting = false

    init(wall: VPhoneWallSessionStore, targets: [Path]) {
        self.wall = wall
        self.targets = targets
        super.init(title: String(localized: "Batch Revert Snapshots (\(targets.count))"), width: 540)
    }

    override func viewDidLoad() {
        super.viewDidLoad()

        modeControl.selectedSegment = 0
        modeControl.target = self
        modeControl.action = #selector(modeChanged)

        snapshotPopup.isEnabled = false
        restartCheck.isOn = true

        for target in targets {
            let name = NSTextField(labelWithString: target.name)
            name.font = .systemFont(ofSize: 12, weight: .medium)
            name.width(140)
            let state = NSTextField(labelWithString: String(localized: "Scanning snapshots…"))
            state.font = .systemFont(ofSize: 11)
            state.textColor = .secondaryLabelColor
            state.lineBreakMode = .byTruncatingTail
            state.flexibleWidth()
            rowLabels[target] = state
            statusStack.addFullWidth(VPhoneStackView.horizontal(spacing: 8, [name, state]))
        }

        let scroll = NSScrollView()
        scroll.hasVerticalScroller = true
        scroll.borderType = .bezelBorder
        scroll.documentView = statusStack
        scroll.height(210)

        let modeRow = VPhoneStackView.horizontal(spacing: 10, [modeControl, snapshotPopup])
        let body = VPhoneStackView.vertical(spacing: 10, insets: NSEdgeInsets(all: 16), [
            modeRow, restartCheck, scroll,
        ])
        for v in [modeRow, scroll] {
            v.widthAnchor.constraint(equalTo: body.widthAnchor, constant: -32).isActive = true
        }

        revertButton.asDefault()
        revertButton.onPress = { [weak self] in self?.runRevert(onlyFailed: false) }
        retryButton.isHidden = true
        retryButton.onPress = { [weak self] in self?.runRevert(onlyFailed: true) }
        closeButton.asCancel()
        closeButton.onPress = { [weak self] in self?.dismissSheet() }

        install(content: body, accessory: [retryButton], actions: [closeButton, revertButton])
        refreshControls()
        scan()
    }

    private func scan() {
        isScanning = true
        refreshControls()
        Task { @MainActor [weak self] in
            guard let self else { return }
            let inv = await self.wall.batch.scanSnapshots(for: self.targets)
            self.inventory = inv
            self.snapshotPopup.removeAllItems()
            if inv.commonNames.isEmpty {
                self.snapshotPopup.addItem(withTitle: String(localized: "No common snapshot"))
                self.modeControl.selectedSegment = 1
            } else {
                for name in inv.commonNames {
                    self.snapshotPopup.addItem(withTitle: name)
                }
            }
            for target in self.targets {
                let count = inv.snapshotsByMachine[target]?.count ?? 0
                if let err = inv.errors[target] {
                    self.rowLabels[target]?.stringValue = String(localized: "Error: \(err)")
                    self.rowLabels[target]?.textColor = .systemRed
                } else if count == 0 {
                    self.rowLabels[target]?.stringValue = String(localized: "No snapshots (will skip)")
                    self.rowLabels[target]?.textColor = .systemOrange
                } else {
                    self.rowLabels[target]?.stringValue = String(localized: "\(count) snapshots available")
                    self.rowLabels[target]?.textColor = .secondaryLabelColor
                }
            }
            self.isScanning = false
            self.refreshControls()
        }
    }

    @objc private func modeChanged() {
        refreshControls()
    }

    private func runRevert(onlyFailed: Bool) {
        guard !isExecuting, !isScanning else { return }
        let mode: VPhoneWallBatchCoordinator.SnapshotTarget
        if modeControl.selectedSegment == 0, let name = snapshotPopup.titleOfSelectedItem,
           inventory?.commonNames.contains(name) == true
        {
            mode = .named(name)
        } else {
            mode = .latest
        }

        let runTargets: [Path]
        if onlyFailed {
            runTargets = wall.batch.results.compactMap { item in
                if case .failed = item.state { return item.id }
                return nil
            }
        } else {
            runTargets = targets
        }
        guard !runTargets.isEmpty else { return }

        isExecuting = true
        refreshControls()
        let restart = restartCheck.isOn

        Task { @MainActor [weak self] in
            guard let self else { return }
            let finalResults = await self.wall.batch.revertSnapshots(
                targets: runTargets,
                mode: mode,
                restartAfter: restart,
            ) { [weak self] item in
                self?.render(item)
            }
            for item in finalResults {
                self.render(item)
            }
            self.isExecuting = false
            self.retryButton.isHidden = !finalResults.contains {
                if case .failed = $0.state { return true }
                return false
            }
            self.refreshControls()
        }
    }

    private func render(_ item: VPhoneWallBatchItemResult) {
        guard let label = rowLabels[item.id] else { return }
        switch item.state {
        case .pending:
            label.stringValue = String(localized: "Waiting")
            label.textColor = .secondaryLabelColor
        case let .running(step, _):
            label.stringValue = step
            label.textColor = .controlAccentColor
        case let .skipped(reason):
            label.stringValue = String(localized: "Skipped: \(reason)")
            label.textColor = .systemOrange
        case let .succeeded(detail):
            label.stringValue = detail.map { String(localized: "Reverted to \($0)") } ?? String(localized: "Reverted")
            label.textColor = .systemGreen
        case let .failed(message):
            label.stringValue = String(localized: "Failed: \(message)")
            label.textColor = .systemRed
        }
    }

    private func refreshControls() {
        let hasCommon = !(inventory?.commonNames.isEmpty ?? true)
        snapshotPopup.isEnabled = !isScanning && !isExecuting && modeControl.selectedSegment == 0 && hasCommon
        modeControl.isEnabled = !isScanning && !isExecuting
        restartCheck.isEnabled = !isExecuting
        let canRevertCommon = modeControl.selectedSegment == 0 && hasCommon
        let canRevertLatest = modeControl.selectedSegment == 1 && (inventory?.snapshotsByMachine.values.contains { !$0.isEmpty } ?? false)
        revertButton.isEnabled = !isScanning && !isExecuting && (canRevertCommon || canRevertLatest)
        retryButton.isEnabled = !isExecuting
        closeButton.isEnabled = !isExecuting
    }
}
