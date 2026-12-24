import AppKit
import Observation
import UniformTypeIdentifiers
import VPhoneInterfaceKit

/// Standalone 60 fps full-control window opened by double-clicking a Device Wall
/// card. Closing this window returns the VM's stream to wall thumbnail pacing
/// without stopping the guest.
final class VPhoneWallFocusWindowController: NSWindowController, NSWindowDelegate {
    typealias Path = VPhoneLaunchpadMachinePath

    private let model: VPhoneLaunchpadModel
    let machine: Path
    private let onClose: (Path) -> Void
    private let displayView = VPhoneWallDisplayView()

    private let statusLabel = NSTextField(labelWithString: "")
    private let ramLabel = NSTextField(labelWithString: "")
    private let pauseButton = VPhoneButton(String(localized: "Pause"), symbol: "pause.fill")
    private let networkToggle = VPhoneSwitch()
    private var stopObservingProfile: (() -> Void)?
    private var networkUp = true

    init(model: VPhoneLaunchpadModel, machine: Path, onClose: @escaping (Path) -> Void) {
        self.model = model
        self.machine = machine
        self.onClose = onClose

        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 760, height: 760),
            styleMask: [.titled, .closable, .miniaturizable, .resizable],
            backing: .buffered,
            defer: false,
        )
        window.title = machine.name
        window.isReleasedWhenClosed = false
        window.contentMinSize = NSSize(width: 560, height: 500)
        super.init(window: window)
        window.delegate = self
        window.center()

        buildContent(in: window)
        attachStream()
    }

    @available(*, unavailable)
    required init?(coder _: NSCoder) {
        nil
    }

    private var wall: VPhoneWallSessionStore {
        model.wall
    }

    private func buildContent(in window: NSWindow) {
        let root = NSView()
        let sidebar = buildSidebar()
        sidebar.width(230)
        let divider = VPhoneDivider(vertical: true)

        displayView.acceptsKeyboardInput = true
        displayView.isInteractionEnabled = true
        wireDisplayInput()

        for part in [displayView, divider, sidebar] {
            part.translatesAutoresizingMaskIntoConstraints = false
            root.addSubview(part)
            part.topAnchor.constraint(equalTo: root.topAnchor).isActive = true
            part.bottomAnchor.constraint(equalTo: root.bottomAnchor).isActive = true
        }
        NSLayoutConstraint.activate([
            displayView.leadingAnchor.constraint(equalTo: root.leadingAnchor),
            divider.leadingAnchor.constraint(equalTo: displayView.trailingAnchor),
            sidebar.leadingAnchor.constraint(equalTo: divider.trailingAnchor),
            sidebar.trailingAnchor.constraint(equalTo: root.trailingAnchor),
        ])
        window.contentView = root
    }

    private func buildSidebar() -> NSView {
        statusLabel.font = .systemFont(ofSize: 12, weight: .semibold)
        ramLabel.font = .monospacedDigitSystemFont(ofSize: 11, weight: .regular)
        ramLabel.textColor = .secondaryLabelColor
        ramLabel.maximumNumberOfLines = 2

        let hwHeading = sectionHeader(String(localized: "Hardware"))
        let homeBtn = VPhoneButton(String(localized: "Home"), symbol: "house") { [weak self] in
            self?.sendButton("home")
        }
        let powerBtn = VPhoneButton(String(localized: "Power / Lock"), symbol: "power") { [weak self] in
            self?.sendButton("power")
        }
        let volUpBtn = VPhoneButton(String(localized: "Vol +"), symbol: "speaker.plus") { [weak self] in
            self?.sendButton("volup")
        }
        let volDownBtn = VPhoneButton(String(localized: "Vol −"), symbol: "speaker.minus") { [weak self] in
            self?.sendButton("voldown")
        }
        let screenshotBtn = VPhoneButton(String(localized: "Screenshot"), symbol: "camera") { [weak self] in
            self?.takeScreenshot()
        }
        let pasteBtn = VPhoneButton(String(localized: "Paste Clipboard"), symbol: "doc.on.clipboard") { [weak self] in
            if let text = NSPasteboard.general.string(forType: .string), !text.isEmpty {
                self?.sendPaste(text)
            }
        }

        let toolsHeading = sectionHeader(String(localized: "Tools"))
        let installBtn = VPhoneButton(String(localized: "Install IPA…"), symbol: "square.and.arrow.down") { [weak self] in
            self?.pickAndInstallIPA()
        }
        let consoleBtn = VPhoneButton(String(localized: "Console Log"), symbol: "terminal") { [weak self] in
            guard let self else { return }
            self.model.machineSheetRequest = .console(self.machine)
        }
        let snapshotsBtn = VPhoneButton(String(localized: "Snapshots…"), symbol: "clock.arrow.circlepath") { [weak self] in
            guard let self else { return }
            self.model.machineSheetRequest = .snapshots(self.machine)
        }
        let usbBtn = VPhoneButton(String(localized: "USB Connection…"), symbol: "cable.connector") { [weak self] in
            guard let self else { return }
            self.model.machineSheetRequest = .usbClient(self.machine)
        }

        let sysHeading = sectionHeader(String(localized: "Runtime"))
        pauseButton.onPress = { [weak self] in
            guard let self else { return }
            Task {
                if self.wall.pausedMachines.contains(self.machine) {
                    _ = await self.wall.resumeMachine(self.machine)
                } else {
                    _ = await self.wall.pauseMachine(self.machine)
                }
                self.refreshSidebarState()
            }
        }
        let reclaimBtn = VPhoneButton(String(localized: "Reclaim RAM"), symbol: "memorychip") { [weak self] in
            guard let self else { return }
            Task {
                await self.wall.reclaimMemoryNow(self.machine)
                self.refreshSidebarState()
            }
        }
        let stopBtn = VPhoneButton(String(localized: "Stop VM"), symbol: "stop.fill") { [weak self] in
            guard let self else { return }
            Task {
                await self.wall.stopMachines([self.machine])
                self.close()
            }
        }

        networkToggle.isOn = true
        networkToggle.onChange = { [weak self] on in
            guard let self else { return }
            self.networkUp = on
            Task.detached { [url = self.machine.url] in
                _ = try? await VPhoneLaunchpadGuestSocket.send(
                    ["t": "network", "link": on ? "up" : "down"],
                    in: url,
                    timeout: 10,
                )
            }
        }
        let netRow = VPhoneStackView.horizontal(spacing: 8, [
            NSTextField(labelWithString: String(localized: "Network Link")),
            NSView().flexibleWidth(),
            networkToggle,
        ])

        let volRow = VPhoneStackView.horizontal(spacing: 6, [volUpBtn, volDownBtn])
        let allButtons = [
            homeBtn, powerBtn, volUpBtn, volDownBtn, screenshotBtn, pasteBtn,
            installBtn, consoleBtn, snapshotsBtn, usbBtn, pauseButton, reclaimBtn, stopBtn,
        ]
        for b in allButtons { b.small() }

        let stack = VPhoneStackView.vertical(spacing: 8, insets: NSEdgeInsets(all: 12), [
            statusLabel, ramLabel, VPhoneDivider(),
            hwHeading, homeBtn, powerBtn, volRow, screenshotBtn, pasteBtn, VPhoneDivider(),
            toolsHeading, installBtn, consoleBtn, snapshotsBtn, usbBtn, VPhoneDivider(),
            sysHeading, pauseButton, reclaimBtn, netRow, stopBtn,
        ])
        for v in [homeBtn, powerBtn, screenshotBtn, pasteBtn, installBtn, consoleBtn, snapshotsBtn, usbBtn, pauseButton, reclaimBtn, stopBtn, netRow] {
            v.widthAnchor.constraint(equalTo: stack.widthAnchor, constant: -24).isActive = true
        }

        let scroll = NSScrollView()
        scroll.hasVerticalScroller = true
        scroll.drawsBackground = false
        scroll.documentView = stack
        return scroll
    }

    private func sectionHeader(_ text: String) -> NSTextField {
        let label = NSTextField(labelWithString: text)
        label.font = .systemFont(ofSize: 11, weight: .semibold)
        label.textColor = .secondaryLabelColor
        return label
    }

    private func attachStream() {
        wall.pacer.setFocusWindowOpen(true, for: machine)
        stopObservingProfile = wall.pacer.observeProfile(for: machine) { [weak self] profile in
            guard let self else { return }
            if let endpoint = self.wall.endpoints[self.machine] {
                self.displayView.connect(to: endpoint, profile: profile)
            } else {
                self.displayView.disconnect()
            }
        }
        refreshSidebarState()
        Task { @MainActor [weak self] in
            while let self, self.window?.isVisible == true {
                self.refreshSidebarState()
                try? await Task.sleep(for: .seconds(1))
            }
        }
    }

    private func refreshSidebarState() {
        let isPaused = wall.pausedMachines.contains(machine)
        let tel = wall.telemetry[machine]
        let fps = Int((tel?.currentFPS ?? 0).rounded())
        let transport = tel?.transport == .sharedMemoryUMA ? "Zero-Copy" : "HEVC"
        statusLabel.stringValue = isPaused
            ? String(localized: "Paused")
            : String(localized: "Running · \(fps) fps (\(transport))")
        if let cur = tel?.currentMemoryMB {
            let minText = tel?.minMemoryMB.map { " / min \($0) MB" } ?? ""
            ramLabel.stringValue = String(localized: "Guest RAM: \(cur) MB\(minText)")
        } else {
            ramLabel.stringValue = String(localized: "Guest RAM: —")
        }
        pauseButton.title = isPaused ? String(localized: "Resume") : String(localized: "Pause")
        pauseButton.setSymbol(isPaused ? "play.fill" : "pause.fill")
        displayView.isInteractionEnabled = !isPaused
    }

    private func wireDisplayInput() {
        displayView.onTouchBegin = { [weak self] point in
            guard let self else { return }
            let targets = self.resolvedInputTargets()
            self.wall.sync.activeLeader = self.machine
            self.wall.sync.flashRipples(on: targets, excluding: self.machine, at: point)
            self.wall.inputRouter.beginTouch(at: point, targets: targets)
        }
        displayView.onTouchMove = { [weak self] point in
            self?.wall.inputRouter.moveTouch(to: point)
        }
        displayView.onTouchEnd = { [weak self] point in
            self?.wall.inputRouter.endTouch(at: point)
            if self?.wall.sync.activeLeader == self?.machine {
                self?.wall.sync.activeLeader = nil
            }
        }
        displayView.onScroll = { [weak self] phase, dx, dy, point in
            guard let self else { return }
            self.wall.inputRouter.sendScroll(phase: phase, dx: dx, dy: dy, at: point, targets: self.resolvedInputTargets())
        }
        displayView.onPasteText = { [weak self] text in
            self?.sendPaste(text)
        }
        displayView.onKeyEvent = { [weak self] event in
            self?.handleKeyEvent(event)
        }
        displayView.onDropIPA = { [weak self] url in
            guard let self else { return }
            Task {
                _ = await self.wall.batch.installIPA(at: url, targets: [self.machine], launchAfterInstall: true)
            }
        }
        displayView.onMetrics = { [weak self] fps, w, h, tr in
            guard let self else { return }
            self.wall.updateStreamTelemetry(for: self.machine, fps: fps, sourceWidth: w, sourceHeight: h, transport: tr)
        }
    }

    private func resolvedInputTargets() -> [Path] {
        wall.sync.resolvedTargets(origin: machine, eligibleRunning: wall.eligibleSyncRunningPaths)
    }

    private func sendButton(_ name: String) {
        wall.inputRouter.sendButton(name, targets: resolvedInputTargets())
    }

    private func sendPaste(_ text: String) {
        wall.inputRouter.sendPaste(text, targets: resolvedInputTargets())
    }

    private func handleKeyEvent(_ event: NSEvent) {
        let targets = resolvedInputTargets()
        switch event.keyCode {
        case 36: wall.inputRouter.sendKey("return", targets: targets)
        case 51: wall.inputRouter.sendKey("backspace", targets: targets)
        case 53: wall.inputRouter.sendKey("escape", targets: targets)
        case 48: wall.inputRouter.sendKey("tab", targets: targets)
        case 123: wall.inputRouter.sendKey("left", targets: targets)
        case 124: wall.inputRouter.sendKey("right", targets: targets)
        case 125: wall.inputRouter.sendKey("down", targets: targets)
        case 126: wall.inputRouter.sendKey("up", targets: targets)
        default:
            if let chars = event.characters, !chars.isEmpty {
                wall.inputRouter.sendText(chars, targets: targets)
            }
        }
    }

    private func takeScreenshot() {
        let desktop = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Desktop")
        let stamp = Int(Date().timeIntervalSince1970)
        let out = desktop.appendingPathComponent("\(machine.name)-\(stamp).png").path
        let url = machine.url
        Task.detached {
            _ = try? await VPhoneLaunchpadGuestSocket.send(
                ["t": "screenshot", "path": out, "format": "png"],
                in: url,
                timeout: 20,
            )
        }
    }

    private func pickAndInstallIPA() {
        let panel = NSOpenPanel()
        panel.canChooseFiles = true
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = false
        panel.allowedContentTypes = [UTType(filenameExtension: "ipa") ?? .data]
        guard let win = window else { return }
        panel.beginSheetModal(for: win) { [weak self] response in
            guard response == .OK, let url = panel.url, let self else { return }
            Task {
                _ = await self.wall.batch.installIPA(at: url, targets: [self.machine], launchAfterInstall: false)
            }
        }
    }

    // MARK: - NSWindowDelegate

    func windowDidResignKey(_: Notification) {
        wall.inputRouter.endActiveTouchIfNeeded()
    }

    func windowWillClose(_: Notification) {
        wall.inputRouter.endActiveTouchIfNeeded()
        stopObservingProfile?()
        stopObservingProfile = nil
        displayView.disconnect()
        wall.pacer.setFocusWindowOpen(false, for: machine)
        onClose(machine)
    }
}
