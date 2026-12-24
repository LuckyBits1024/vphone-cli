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
        "共同快照",
        "各机最新快照",
    ], trackingMode: .selectOne, target: nil, action: nil)
    private let snapshotPopup = NSPopUpButton(frame: .zero, pullsDown: false)
    private let restartCheck = VPhoneCheckbox("复位完成后自动在设备墙重启")
    private let statusStack = VPhoneStackView.vertical(spacing: 6, [])
    private let revertButton = VPhoneButton("开始复位", look: .prominent)
    private let retryButton = VPhoneButton("重试失败项")
    private let closeButton = VPhoneButton("完成")

    private var rowLabels: [Path: NSTextField] = [:]
    private var inventory: VPhoneWallBatchCoordinator.SnapshotInventory?
    private var isScanning = true
    private var isExecuting = false

    init(wall: VPhoneWallSessionStore, targets: [Path]) {
        self.wall = wall
        self.targets = targets
        super.init(title: "批量快照复位（\(targets.count) 台）", width: 540)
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
            let state = NSTextField(labelWithString: "正在扫描快照…")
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
                self.snapshotPopup.addItem(withTitle: "无共同快照")
                self.modeControl.selectedSegment = 1
            } else {
                for name in inv.commonNames {
                    self.snapshotPopup.addItem(withTitle: name)
                }
            }
            for target in self.targets {
                let count = inv.snapshotsByMachine[target]?.count ?? 0
                if let err = inv.errors[target] {
                    self.rowLabels[target]?.stringValue = "扫描失败：\(err)"
                    self.rowLabels[target]?.textColor = .systemRed
                } else if count == 0 {
                    self.rowLabels[target]?.stringValue = "无可用快照（将跳过）"
                    self.rowLabels[target]?.textColor = .systemOrange
                } else {
                    self.rowLabels[target]?.stringValue = "共有 \(count) 个可用快照"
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
            label.stringValue = "等待中"
            label.textColor = .secondaryLabelColor
        case let .running(step, _):
            label.stringValue = step
            label.textColor = .controlAccentColor
        case let .skipped(reason):
            label.stringValue = "已跳过：\(reason)"
            label.textColor = .systemOrange
        case let .succeeded(detail):
            label.stringValue = detail.map { "已复位至 \($0)" } ?? "已完成复位"
            label.textColor = .systemGreen
        case let .failed(message):
            label.stringValue = "失败：\(message)"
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
