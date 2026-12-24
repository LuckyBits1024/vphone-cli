import AppKit
import UniformTypeIdentifiers
import VPhoneInterfaceKit

/// Sheet for installing an `.ipa` across multiple selected/running Device Wall
/// machines with per-machine live progress and retry for failed targets.
final class VPhoneWallBatchIPASheet: VPhoneSheetController {
    typealias Path = VPhoneLaunchpadMachinePath

    private let wall: VPhoneWallSessionStore
    private let targets: [Path]
    private var ipaURL: URL?

    private let pathLabel = NSTextField(labelWithString: "")
    private let chooseButton = VPhoneButton(String(localized: "Choose IPA…"))
    private let launchCheck = VPhoneCheckbox(String(localized: "Launch app after installation"))
    private let installdCheck = VPhoneCheckbox(String(localized: "Install via installd (requires ideviceinstaller)"))
    private let statusStack = VPhoneStackView.vertical(spacing: 6, [])
    private let installButton = VPhoneButton(String(localized: "Install"), look: .prominent)
    private let retryButton = VPhoneButton(String(localized: "Retry Failed"))
    private let closeButton = VPhoneButton(String(localized: "Done"))

    private var rowLabels: [Path: NSTextField] = [:]
    private var isExecuting = false

    init(wall: VPhoneWallSessionStore, targets: [Path], preselectedIPA: URL? = nil) {
        self.wall = wall
        self.targets = targets
        ipaURL = preselectedIPA
        super.init(title: String(localized: "Batch Install IPA (\(targets.count))"), width: 520)
    }

    override func viewDidLoad() {
        super.viewDidLoad()

        pathLabel.lineBreakMode = .byTruncatingMiddle
        pathLabel.flexibleWidth()
        chooseButton.small()
        chooseButton.onPress = { [weak self] in self?.chooseIPA() }

        let pickerRow = VPhoneStackView.horizontal(spacing: 8, [pathLabel, chooseButton])
        launchCheck.isOn = false
        installdCheck.isOn = false

        for target in targets {
            let name = NSTextField(labelWithString: target.name)
            name.font = .systemFont(ofSize: 12, weight: .medium)
            name.width(140)
            let state = NSTextField(labelWithString: String(localized: "Ready"))
            state.font = .systemFont(ofSize: 11)
            state.textColor = .secondaryLabelColor
            state.lineBreakMode = .byTruncatingTail
            state.flexibleWidth()
            rowLabels[target] = state
            let row = VPhoneStackView.horizontal(spacing: 8, [name, state])
            statusStack.addFullWidth(row)
        }

        let scroll = NSScrollView()
        scroll.hasVerticalScroller = true
        scroll.borderType = .bezelBorder
        scroll.documentView = statusStack
        scroll.height(210)

        let body = VPhoneStackView.vertical(spacing: 10, insets: NSEdgeInsets(all: 16), [
            pickerRow, launchCheck, installdCheck, scroll,
        ])
        for v in [pickerRow, scroll] {
            v.widthAnchor.constraint(equalTo: body.widthAnchor, constant: -32).isActive = true
        }

        installButton.asDefault()
        installButton.onPress = { [weak self] in self?.runInstall(onlyFailed: false) }
        retryButton.isHidden = true
        retryButton.onPress = { [weak self] in self?.runInstall(onlyFailed: true) }
        closeButton.asCancel()
        closeButton.onPress = { [weak self] in self?.dismissSheet() }

        install(content: body, accessory: [retryButton], actions: [closeButton, installButton])
        refreshControls()
    }

    private func chooseIPA() {
        let panel = NSOpenPanel()
        panel.canChooseFiles = true
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = false
        panel.allowedContentTypes = [UTType(filenameExtension: "ipa") ?? .data]
        guard let win = view.window else { return }
        panel.beginSheetModal(for: win) { [weak self] response in
            if response == .OK, let url = panel.url {
                self?.ipaURL = url
                self?.refreshControls()
            }
        }
    }

    private func runInstall(onlyFailed: Bool) {
        guard let ipaURL, !isExecuting else { return }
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
        let launch = launchCheck.isOn
        let useInstalld = installdCheck.isOn

        Task { @MainActor [weak self] in
            guard let self else { return }
            let finalResults = await self.wall.batch.installIPA(
                at: ipaURL,
                targets: runTargets,
                launchAfterInstall: launch,
                useInstalld: useInstalld,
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
            label.stringValue = String(localized: "Queued")
            label.textColor = .secondaryLabelColor
        case let .running(step, _):
            label.stringValue = step
            label.textColor = .controlAccentColor
        case let .skipped(reason):
            label.stringValue = String(localized: "Skipped: \(reason)")
            label.textColor = .systemOrange
        case let .succeeded(detail):
            label.stringValue = detail.map { String(localized: "Installed (\($0))") } ?? String(localized: "Installed")
            label.textColor = .systemGreen
        case let .failed(message):
            label.stringValue = String(localized: "Failed: \(message)")
            label.textColor = .systemRed
        }
    }

    private func refreshControls() {
        pathLabel.stringValue = ipaURL?.lastPathComponent ?? String(localized: "No IPA selected")
        pathLabel.textColor = ipaURL == nil ? .secondaryLabelColor : .labelColor
        chooseButton.isEnabled = !isExecuting
        launchCheck.isEnabled = !isExecuting
        installdCheck.isEnabled = !isExecuting
        installButton.isEnabled = !isExecuting && ipaURL != nil && !targets.isEmpty
        retryButton.isEnabled = !isExecuting
        closeButton.isEnabled = !isExecuting
    }
}
