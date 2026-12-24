import Darwin
import Foundation
import Metal
import VPhoneCoreKit

// MARK: - Zero-Copy UMA Shared Frame Client (Milestone 3)

/// Connects to `<machine>/vphone.sock` via `{"t":"display.shm","action":"attach"}`,
/// receives a triple-buffered Apple Silicon UMA shared-memory file descriptor
/// over `SCM_RIGHTS`, wraps it in `MTLBuffer(bytesNoCopy)` + linear `MTLTexture`s,
/// and polls `frame_seq` at the pacer's target FPS for zero-copy Metal blitting.
///
/// When connected to an older `VPhone.bundle` that does not support `display.shm`,
/// `attach()` returns `false` so callers transparently fall back to `/v1/host/screen`.
final nonisolated class VPhoneWallSharedFrameClient: @unchecked Sendable {
    struct SharedFrame: @unchecked Sendable {
        let texture: any MTLTexture
        let width: Int
        let height: Int
        let orientationDegrees: Int
    }

    private let socketPath: String
    private let device: any MTLDevice
    private let lock = NSLock()
    private var profile: VPhoneWallStreamProfile = .suspended
    private var stopped = false
    private var pollTask: Task<Void, Never>?

    private var mappedFD: Int32 = -1
    private var mappedBase: UnsafeMutableRawPointer?
    private var mappedSize: Int = 0
    private var sharedBuffer: (any MTLBuffer)?
    private var slotTextures: [any MTLTexture] = []
    private var activeGeneration: UInt32 = 0
    private var lastFrameSeq: UInt64 = 0

    private let onFrame: @MainActor @Sendable (SharedFrame) -> Void
    private let onMetrics: @MainActor @Sendable (VPhoneWallScreenClient.Metrics) -> Void
    private let onFallbackNeeded: @MainActor @Sendable () -> Void

    init?(
        socketPath: String,
        onFrame: @escaping @MainActor @Sendable (SharedFrame) -> Void,
        onMetrics: @escaping @MainActor @Sendable (VPhoneWallScreenClient.Metrics) -> Void,
        onFallbackNeeded: @escaping @MainActor @Sendable () -> Void,
    ) {
        guard let device = MTLCreateSystemDefaultDevice() else { return nil }
        self.socketPath = socketPath
        self.device = device
        self.onFrame = onFrame
        self.onMetrics = onMetrics
        self.onFallbackNeeded = onFallbackNeeded
    }

    deinit {
        stop()
    }

    /// Attempts to negotiate and map the shared framebuffer.
    /// Returns `true` when zero-copy transport is active, `false` to fall back.
    func tryStart(initialProfile: VPhoneWallStreamProfile) async -> Bool {
        let attached = await Task.detached(priority: .userInitiated) { [weak self] () -> Bool in
            self?.attachMapping() ?? false
        }.value
        guard attached else { return false }
        lock.withLock {
            stopped = false
            profile = initialProfile
        }
        let task = Task.detached(priority: .userInitiated) { [weak self] in
            await self?.pollLoop()
            return ()
        }
        lock.withLock { pollTask = task }
        return true
    }

    func updateProfile(_ next: VPhoneWallStreamProfile) {
        lock.withLock { profile = next }
    }

    func stop() {
        let task = lock.withLock { () -> Task<Void, Never>? in
            stopped = true
            let t = pollTask
            pollTask = nil
            return t
        }
        task?.cancel()
        unmap()
        sendDetachBestEffort()
    }

    // MARK: - Poll Loop

    private func pollLoop() async {
        var frameTimes: [UInt64] = []
        var lastMetricsAt = DispatchTime.now().uptimeNanoseconds

        while !Task.isCancelled && !lock.withLock({ stopped }) {
            let prof = lock.withLock { profile }
            if prof.isSuspended {
                try? await Task.sleep(for: .milliseconds(100))
                continue
            }

            let step = readNextFrame()
            switch step {
            case let .frame(frame):
                await MainActor.run { [onFrame] in onFrame(frame) }
                let now = DispatchTime.now().uptimeNanoseconds
                frameTimes.append(now)
                frameTimes.removeAll { now - $0 > 1_000_000_000 }
                if now - lastMetricsAt >= 500_000_000 {
                    lastMetricsAt = now
                    let fps = Double(frameTimes.count)
                    await MainActor.run { [onMetrics] in
                        onMetrics(.init(fps: fps, sourceWidth: frame.width, sourceHeight: frame.height))
                    }
                }
            case .unchanged:
                let now = DispatchTime.now().uptimeNanoseconds
                frameTimes.removeAll { now - $0 > 1_000_000_000 }
                if now - lastMetricsAt >= 500_000_000 {
                    lastMetricsAt = now
                    let fps = Double(frameTimes.count)
                    let (w, h) = currentMappedSize()
                    await MainActor.run { [onMetrics] in
                        onMetrics(.init(fps: fps, sourceWidth: w, sourceHeight: h))
                    }
                }
            case .reattach:
                unmap()
                if !attachMapping() {
                    await MainActor.run { [onFallbackNeeded] in onFallbackNeeded() }
                    return
                }
            case .closed:
                await MainActor.run { [onFallbackNeeded] in onFallbackNeeded() }
                return
            }

            let intervalNs = UInt64(1_000_000_000 / max(1, prof.fps))
            try? await Task.sleep(nanoseconds: intervalNs)
        }
    }

    private enum ReadStep {
        case frame(SharedFrame)
        case unchanged
        case reattach
        case closed
    }

    private func currentMappedSize() -> (Int, Int) {
        lock.withLock {
            guard let base = mappedBase, let header = VPhoneSharedFrameHeader.read(from: base) else {
                return (0, 0)
            }
            return (Int(header.width), Int(header.height))
        }
    }

    private func readNextFrame() -> ReadStep {
        lock.withLock {
            guard let base = mappedBase, let header = VPhoneSharedFrameHeader.read(from: base) else {
                return .reattach
            }
            if header.isClosed {
                return .closed
            }
            if header.isResizeRequired || header.generation != activeGeneration {
                return .reattach
            }
            guard header.frameSeq != 0, header.frameSeq != lastFrameSeq else {
                return .unchanged
            }
            let idx = Int(header.frontIndex)
            guard idx >= 0, idx < slotTextures.count else {
                return .reattach
            }
            lastFrameSeq = header.frameSeq
            return .frame(SharedFrame(
                texture: slotTextures[idx],
                width: Int(header.width),
                height: Int(header.height),
                orientationDegrees: Int(header.orientationDegrees),
            ))
        }
    }

    // MARK: - SCM_RIGHTS Handshake & Metal Mapping

    private func attachMapping() -> Bool {
        guard let (fd, size) = requestSharedMemoryFD() else { return false }
        guard size >= VPhoneSharedFrameABI.headerSize else {
            close(fd)
            return false
        }
        let ptr = mmap(nil, size, PROT_READ, MAP_SHARED, fd, 0)
        guard ptr != MAP_FAILED, let base = ptr else {
            close(fd)
            return false
        }
        guard let header = VPhoneSharedFrameHeader.read(from: base),
              header.width > 0, header.height > 0,
              header.bytesPerRow >= header.width * 4
        else {
            munmap(base, size)
            close(fd)
            return false
        }
        guard let buffer = device.makeBuffer(
            bytesNoCopy: base,
            length: size,
            options: .storageModeShared,
            deallocator: nil,
        ) else {
            munmap(base, size)
            close(fd)
            return false
        }
        let desc = MTLTextureDescriptor.texture2DDescriptor(
            pixelFormat: .bgra8Unorm,
            width: Int(header.width),
            height: Int(header.height),
            mipmapped: false,
        )
        desc.storageMode = .shared
        desc.usage = [.shaderRead]

        var textures: [any MTLTexture] = []
        for offset in header.slotOffsets {
            guard Int(offset) + Int(header.bytesPerRow) * Int(header.height) <= size,
                  let tex = buffer.makeTexture(
                      descriptor: desc,
                      offset: Int(offset),
                      bytesPerRow: Int(header.bytesPerRow),
                  )
            else {
                munmap(base, size)
                close(fd)
                return false
            }
            textures.append(tex)
        }

        lock.withLock {
            mappedFD = fd
            mappedBase = base
            mappedSize = size
            sharedBuffer = buffer
            slotTextures = textures
            activeGeneration = header.generation
            lastFrameSeq = 0
        }
        return true
    }

    private func unmap() {
        lock.withLock {
            slotTextures = []
            sharedBuffer = nil
            if let base = mappedBase, mappedSize > 0 {
                munmap(base, mappedSize)
            }
            mappedBase = nil
            mappedSize = 0
            if mappedFD >= 0 {
                close(mappedFD)
                mappedFD = -1
            }
        }
    }

    private func requestSharedMemoryFD() -> (Int32, Int)? {
        guard FileManager.default.fileExists(atPath: socketPath) else { return nil }
        var addr = sockaddr_un()
        guard VPhoneLaunchpadControl.address(socketPath, into: &addr) else { return nil }
        let sock = socket(AF_UNIX, SOCK_STREAM, 0)
        guard sock >= 0 else { return nil }
        defer { close(sock) }
        var timeout = timeval(tv_sec: 3, tv_usec: 0)
        setsockopt(sock, SOL_SOCKET, SO_RCVTIMEO, &timeout, socklen_t(MemoryLayout<timeval>.size))
        _ = fcntl(sock, F_SETNOSIGPIPE, 1)

        let rc = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                connect(sock, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        guard rc == 0 else { return nil }

        let req = Data(#"{"t":"display.shm","action":"attach"}"#.utf8) + Data([0x0A])
        guard VPhoneLaunchpadControl.write(req, to: sock) else { return nil }

        var payloadBuf = [UInt8](repeating: 0, count: 4096)
        let hdrSize = MemoryLayout<cmsghdr>.stride
        let controlSpace = ((hdrSize + MemoryLayout<Int32>.size) + 7) & ~7
        var controlBuf = [UInt8](repeating: 0, count: max(64, controlSpace))
        var receivedFD: Int32 = -1
        var responseData = Data()

        let bytesRead: Int = payloadBuf.withUnsafeMutableBytes { dataPtr in
            controlBuf.withUnsafeMutableBytes { ctrlPtr in
                var iov = iovec(iov_base: dataPtr.baseAddress, iov_len: dataPtr.count)
                var msg = msghdr()
                msg.msg_iov = withUnsafeMutablePointer(to: &iov) { $0 }
                msg.msg_iovlen = 1
                msg.msg_control = ctrlPtr.baseAddress
                msg.msg_controllen = socklen_t(ctrlPtr.count)

                let n = recvmsg(sock, &msg, 0)
                if n > 0, let cmsgBase = msg.msg_control, msg.msg_controllen >= MemoryLayout<cmsghdr>.size {
                    let hdr = cmsgBase.load(as: cmsghdr.self)
                    if hdr.cmsg_level == SOL_SOCKET, hdr.cmsg_type == SCM_RIGHTS {
                        let fdOffset = MemoryLayout<cmsghdr>.stride
                        if Int(hdr.cmsg_len) >= fdOffset + MemoryLayout<Int32>.size {
                            receivedFD = cmsgBase.loadUnaligned(fromByteOffset: fdOffset, as: Int32.self)
                        }
                    }
                }
                return n
            }
        }
        guard bytesRead > 0 else {
            if receivedFD >= 0 { close(receivedFD) }
            return nil
        }
        responseData.append(contentsOf: payloadBuf[0 ..< bytesRead])
        guard let json = try? JSONSerialization.jsonObject(with: responseData) as? [String: Any],
              json["ok"] as? Bool == true,
              let result = json["result"] as? [String: Any],
              let size = (result["size"] as? NSNumber)?.intValue,
              receivedFD >= 0
        else {
            if receivedFD >= 0 { close(receivedFD) }
            return nil
        }
        return (receivedFD, size)
    }

    private func sendDetachBestEffort() {
        let path = socketPath
        Task.detached {
            guard FileManager.default.fileExists(atPath: path) else { return }
            var addr = sockaddr_un()
            guard VPhoneLaunchpadControl.address(path, into: &addr) else { return }
            let sock = socket(AF_UNIX, SOCK_STREAM, 0)
            guard sock >= 0 else { return }
            defer { close(sock) }
            _ = fcntl(sock, F_SETNOSIGPIPE, 1)
            let rc = withUnsafePointer(to: &addr) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    connect(sock, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
                }
            }
            guard rc == 0 else { return }
            let req = Data(#"{"t":"display.shm","action":"detach"}"#.utf8) + Data([0x0A])
            _ = VPhoneLaunchpadControl.write(req, to: sock)
        }
    }
}
