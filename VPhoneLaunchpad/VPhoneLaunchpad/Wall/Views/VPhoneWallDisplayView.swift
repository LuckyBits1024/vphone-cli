import AppKit
import AVFoundation
import CoreMedia
import Metal
import QuartzCore

/// Renders a running VM's live screen (zero-copy `CAMetalLayer` when UMA
/// shared memory attaches, or `AVSampleBufferDisplayLayer` over `/v1/host/screen`)
/// and converts mouse/trackpad/keyboard/drop events into normalized guest input.
final class VPhoneWallDisplayView: NSView {
    private enum RenderBackend {
        case sampleBuffer
        case metalZeroCopy
    }

    var onTouchBegin: ((VPhoneWallNormalizedPoint) -> Void)?
    var onTouchMove: ((VPhoneWallNormalizedPoint) -> Void)?
    var onTouchEnd: ((VPhoneWallNormalizedPoint) -> Void)?
    var onScroll: ((String, Double, Double, VPhoneWallNormalizedPoint) -> Void)?
    var onKeyEvent: ((NSEvent) -> Void)?
    var onPasteText: ((String) -> Void)?
    var onDoubleClick: (() -> Void)?
    var onHoverChanged: ((Bool) -> Void)?
    var onDropIPA: ((URL) -> Void)?
    var onMetrics: ((Double, Int, Int, VPhoneWallTelemetry.FrameTransport) -> Void)?

    var acceptsKeyboardInput = false
    var isInteractionEnabled = true

    private let sampleLayer = AVSampleBufferDisplayLayer()
    private let metalLayer = CAMetalLayer()
    private let rippleLayer = CAShapeLayer()
    private let metalDevice: (any MTLDevice)? = MTLCreateSystemDefaultDevice()
    private lazy var metalQueue: (any MTLCommandQueue)? = metalDevice?.makeCommandQueue()

    private var backend: RenderBackend = .sampleBuffer
    private var endpoint: VPhoneWallEndpoint?
    private var screenClient: VPhoneWallScreenClient?
    private var sharedClient: VPhoneWallSharedFrameClient?
    private var currentProfile: VPhoneWallStreamProfile = .suspended
    private var sourceSize = CGSize(width: 1179, height: 2556)
    private var isDraggingTouch = false
    private var tracking: NSTrackingArea?
    private var negotiateTask: Task<Void, Never>?

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        layer?.backgroundColor = NSColor.black.cgColor
        layer?.masksToBounds = true

        sampleLayer.videoGravity = .resizeAspect
        sampleLayer.backgroundColor = NSColor.black.cgColor
        layer?.addSublayer(sampleLayer)

        metalLayer.device = metalDevice
        metalLayer.pixelFormat = .bgra8Unorm
        metalLayer.framebufferOnly = false
        metalLayer.isHidden = true
        layer?.addSublayer(metalLayer)

        rippleLayer.fillColor = NSColor.clear.cgColor
        rippleLayer.strokeColor = NSColor.controlAccentColor.cgColor
        rippleLayer.lineWidth = 2.5
        rippleLayer.opacity = 0
        layer?.addSublayer(rippleLayer)

        registerForDraggedTypes([.fileURL])
    }

    @available(*, unavailable)
    required init?(coder _: NSCoder) {
        nil
    }

    deinit {
        negotiateTask?.cancel()
        screenClient?.stop()
        sharedClient?.stop()
    }

    override var acceptsFirstResponder: Bool {
        acceptsKeyboardInput
    }

    override func layout() {
        super.layout()
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        let rect = videoRect
        sampleLayer.frame = bounds
        metalLayer.frame = rect
        let scale = window?.backingScaleFactor ?? 2.0
        metalLayer.contentsScale = scale
        if rect.width > 0, rect.height > 0 {
            metalLayer.drawableSize = CGSize(width: rect.width * scale, height: rect.height * scale)
        }
        rippleLayer.frame = bounds
        CATransaction.commit()
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let tracking {
            removeTrackingArea(tracking)
        }
        let area = NSTrackingArea(
            rect: bounds,
            options: [.mouseEnteredAndExited, .activeInKeyWindow, .inVisibleRect],
            owner: self,
            userInfo: nil,
        )
        addTrackingArea(area)
        tracking = area
    }

    // MARK: - Stream Connection

    func connect(to endpoint: VPhoneWallEndpoint?, profile: VPhoneWallStreamProfile) {
        currentProfile = profile
        guard self.endpoint != endpoint else {
            updateProfile(profile)
            return
        }
        disconnect()
        self.endpoint = endpoint
        guard let endpoint else { return }

        // Negotiate Milestone 3 zero-copy UMA shared memory first; seamlessly
        // fall back to /v1/host/screen on older 3.3.x bundles.
        negotiateTask = Task { @MainActor [weak self] in
            guard let self else { return }
            if let shm = VPhoneWallSharedFrameClient(
                socketPath: endpoint.controlSocketPath,
                onFrame: { [weak self] frame in self?.renderSharedFrame(frame) },
                onMetrics: { [weak self] metrics in
                    self?.onMetrics?(metrics.fps, metrics.sourceWidth, metrics.sourceHeight, .sharedMemoryUMA)
                },
                onFallbackNeeded: { [weak self] in
                    guard let self, self.endpoint == endpoint else { return }
                    self.startHostScreenFallback(endpoint: endpoint)
                },
            ) {
                let attached = await shm.tryStart(initialProfile: self.currentProfile)
                guard !Task.isCancelled, self.endpoint == endpoint else {
                    shm.stop()
                    return
                }
                if attached {
                    self.sharedClient = shm
                    self.setBackend(.metalZeroCopy)
                    return
                }
                shm.stop()
            }
            guard !Task.isCancelled, self.endpoint == endpoint else { return }
            self.startHostScreenFallback(endpoint: endpoint)
        }
    }

    func updateProfile(_ profile: VPhoneWallStreamProfile) {
        currentProfile = profile
        screenClient?.updateProfile(profile)
        sharedClient?.updateProfile(profile)
    }

    func disconnect() {
        negotiateTask?.cancel()
        negotiateTask = nil
        screenClient?.stop()
        screenClient = nil
        sharedClient?.stop()
        sharedClient = nil
        endpoint = nil
        sampleLayer.sampleBufferRenderer.flush()
    }

    private func startHostScreenFallback(endpoint: VPhoneWallEndpoint) {
        sharedClient?.stop()
        sharedClient = nil
        setBackend(.sampleBuffer)
        let client = VPhoneWallScreenClient(
            endpoint: endpoint,
            onFrame: { [weak self] update in self?.renderSampleBuffer(update) },
            onMetrics: { [weak self] metrics in
                self?.onMetrics?(metrics.fps, metrics.sourceWidth, metrics.sourceHeight, .hostScreenHEVC)
            },
        )
        screenClient = client
        client.start(initialProfile: currentProfile)
    }

    private func setBackend(_ next: RenderBackend) {
        backend = next
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        sampleLayer.isHidden = (next != .sampleBuffer)
        metalLayer.isHidden = (next != .metalZeroCopy)
        CATransaction.commit()
        needsLayout = true
    }

    // MARK: - Rendering

    private func renderSampleBuffer(_ update: VPhoneWallScreenClient.FrameUpdate) {
        if update.sourceWidth > 0, update.sourceHeight > 0 {
            let next = CGSize(width: update.sourceWidth, height: update.sourceHeight)
            if next != sourceSize {
                sourceSize = next
                needsLayout = true
            }
        }
        let renderer = sampleLayer.sampleBufferRenderer
        if renderer.status == .failed {
            renderer.flush()
            screenClient?.requestKeyFrame()
        }
        renderer.enqueue(update.sampleBuffer)
    }

    private func renderSharedFrame(_ frame: VPhoneWallSharedFrameClient.SharedFrame) {
        let next = CGSize(width: frame.width, height: frame.height)
        if next != sourceSize {
            sourceSize = next
            needsLayout = true
        }
        guard let queue = metalQueue,
              let drawable = metalLayer.nextDrawable(),
              let cb = queue.makeCommandBuffer(),
              let blit = cb.makeBlitCommandEncoder()
        else { return }

        let dst = drawable.texture
        let copyW = min(frame.texture.width, dst.width)
        let copyH = min(frame.texture.height, dst.height)
        if copyW > 0, copyH > 0 {
            blit.copy(
                from: frame.texture,
                sourceSlice: 0,
                sourceLevel: 0,
                sourceOrigin: MTLOrigin(x: 0, y: 0, z: 0),
                sourceSize: MTLSize(width: copyW, height: copyH, depth: 1),
                to: dst,
                destinationSlice: 0,
                destinationLevel: 0,
                destinationOrigin: MTLOrigin(x: 0, y: 0, z: 0),
            )
        }
        blit.endEncoding()
        cb.present(drawable)
        cb.commit()
    }

    // MARK: - Sync Ripple Feedback

    func showSyncRipple(at normalized: VPhoneWallNormalizedPoint) {
        let rect = videoRect
        guard rect.width > 0, rect.height > 0 else { return }
        let cx = rect.minX + CGFloat(normalized.x) * rect.width
        let cy = rect.minY + CGFloat(1.0 - normalized.y) * rect.height
        let radius: CGFloat = max(10, min(20, rect.width * 0.06))
        let circle = CGPath(
            ellipseIn: CGRect(x: cx - radius, y: cy - radius, width: radius * 2, height: radius * 2),
            transform: nil,
        )
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        rippleLayer.path = circle
        rippleLayer.opacity = 0.95
        CATransaction.commit()

        let fade = CABasicAnimation(keyPath: "opacity")
        fade.fromValue = 0.95
        fade.toValue = 0.0
        fade.duration = 0.25
        fade.fillMode = .forwards
        fade.isRemovedOnCompletion = false
        rippleLayer.add(fade, forKey: "rippleFade")
    }

    // MARK: - Geometry

    /// Aspect-fitted display rect inside `bounds` (AppKit bottom-left coordinates).
    var videoRect: NSRect {
        Self.aspectFitRect(sourceSize: sourceSize, in: bounds)
    }

    nonisolated static func aspectFitRect(sourceSize: CGSize, in container: NSRect) -> NSRect {
        guard container.width > 0, container.height > 0, sourceSize.width > 0, sourceSize.height > 0 else {
            return container
        }
        let scale = min(container.width / sourceSize.width, container.height / sourceSize.height)
        let w = sourceSize.width * scale
        let h = sourceSize.height * scale
        return NSRect(
            x: container.midX - w / 2,
            y: container.midY - h / 2,
            width: w,
            height: h,
        )
    }

    nonisolated static func normalizePoint(_ localPoint: NSPoint, in videoRect: NSRect) -> VPhoneWallNormalizedPoint? {
        guard videoRect.width > 0, videoRect.height > 0, videoRect.contains(localPoint) else {
            return nil
        }
        let nx = Double((localPoint.x - videoRect.minX) / videoRect.width)
        let ny = Double(1.0 - (localPoint.y - videoRect.minY) / videoRect.height)
        return VPhoneWallNormalizedPoint(x: nx, y: ny)
    }

    // MARK: - Mouse & Keyboard Events

    override func mouseEntered(with _: NSEvent) {
        onHoverChanged?(true)
    }

    override func mouseExited(with _: NSEvent) {
        onHoverChanged?(false)
    }

    override func mouseDown(with event: NSEvent) {
        if acceptsKeyboardInput {
            window?.makeFirstResponder(self)
        }
        if event.clickCount == 2, let onDoubleClick {
            onDoubleClick()
            return
        }
        guard isInteractionEnabled else { return }
        let local = convert(event.locationInWindow, from: nil)
        guard let normalized = Self.normalizePoint(local, in: videoRect) else { return }
        isDraggingTouch = true
        onTouchBegin?(normalized)
    }

    override func mouseDragged(with event: NSEvent) {
        guard isInteractionEnabled, isDraggingTouch else { return }
        let local = convert(event.locationInWindow, from: nil)
        let rect = videoRect
        guard rect.width > 0, rect.height > 0 else { return }
        let nx = Double((local.x - rect.minX) / rect.width)
        let ny = Double(1.0 - (local.y - rect.minY) / rect.height)
        onTouchMove?(VPhoneWallNormalizedPoint(x: nx, y: ny))
    }

    override func mouseUp(with event: NSEvent) {
        guard isDraggingTouch else { return }
        isDraggingTouch = false
        let local = convert(event.locationInWindow, from: nil)
        let rect = videoRect
        let nx = rect.width > 0 ? Double((local.x - rect.minX) / rect.width) : 0.5
        let ny = rect.height > 0 ? Double(1.0 - (local.y - rect.minY) / rect.height) : 0.5
        onTouchEnd?(VPhoneWallNormalizedPoint(x: nx, y: ny))
    }

    override func scrollWheel(with event: NSEvent) {
        guard isInteractionEnabled else {
            super.scrollWheel(with: event)
            return
        }
        let local = convert(event.locationInWindow, from: nil)
        guard let normalized = Self.normalizePoint(local, in: videoRect) else {
            super.scrollWheel(with: event)
            return
        }
        let phase: String = switch event.phase {
        case .began: "began"
        case .ended, .cancelled: "ended"
        default: "changed"
        }
        onScroll?(phase, Double(event.scrollingDeltaX), Double(event.scrollingDeltaY), normalized)
    }

    override func keyDown(with event: NSEvent) {
        guard acceptsKeyboardInput, isInteractionEnabled else {
            super.keyDown(with: event)
            return
        }
        let flags = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
        if flags == .command, event.charactersIgnoringModifiers?.lowercased() == "v" {
            if let text = NSPasteboard.general.string(forType: .string), !text.isEmpty {
                onPasteText?(text)
            }
            return
        }
        onKeyEvent?(event)
    }

    // MARK: - IPA Drag & Drop

    override func draggingEntered(_ sender: any NSDraggingInfo) -> NSDragOperation {
        ipaURL(from: sender) != nil ? .copy : []
    }

    override func performDragOperation(_ sender: any NSDraggingInfo) -> Bool {
        guard let url = ipaURL(from: sender) else { return false }
        onDropIPA?(url)
        return true
    }

    private func ipaURL(from info: any NSDraggingInfo) -> URL? {
        let urls = info.draggingPasteboard.readObjects(
            forClasses: [NSURL.self],
            options: [.urlReadingFileURLsOnly: true],
        ) as? [URL] ?? []
        return urls.first { $0.pathExtension.lowercased() == "ipa" }
    }
}
