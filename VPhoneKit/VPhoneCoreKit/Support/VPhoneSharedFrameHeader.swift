import Darwin
import Foundation

// MARK: - Shared Frame Header ABI

/// Shared memory layout for cross-process zero-copy framebuffer transfer
/// between `vphone-hv` (producer) and `VPhoneLaunchpad` (consumer).
///
/// The first 4096 bytes of the shared memory mapping hold this header;
/// followed by 3 page-aligned BGRA8Unorm linear texture slots backed by
/// Apple Silicon unified memory (`MTLStorageModeShared`).
public enum VPhoneSharedFrameABI {
    public static let magic: UInt32 = 0x4246_5056 // 'VPFB'
    public static let version: UInt32 = 1
    public static let slotCount = 3
    public static let headerSize = 4096
    public static let pageAlignment = 16384
    public static let rowAlignment = 256
    public static let pixelFormatBGRA8Unorm: UInt32 = 80

    public static let flagActive: UInt32 = 1 << 0
    public static let flagResizeRequired: UInt32 = 1 << 1
    public static let flagClosed: UInt32 = 1 << 2

    public static func alignedBytesPerRow(width: Int) -> Int {
        let raw = width * 4
        return (raw + rowAlignment - 1) & ~(rowAlignment - 1)
    }

    public static func alignedSlotBytes(width: Int, height: Int) -> Int {
        let bytes = alignedBytesPerRow(width: width) * height
        return (bytes + pageAlignment - 1) & ~(pageAlignment - 1)
    }

    public static func totalMappingBytes(width: Int, height: Int) -> Int {
        let firstSlot = pageAlignment
        return firstSlot + alignedSlotBytes(width: width, height: height) * slotCount
    }
}

/// Fixed-layout mirror of `struct vphone_wall_shm_header` in `vphone_hv_wall_shm.h`.
/// Byte offsets are explicitly validated by unit tests.
public struct VPhoneSharedFrameHeader: Sendable {
    public var magic: UInt32
    public var version: UInt32
    public var generation: UInt32
    public var stateFlags: UInt32
    public var frameSeq: UInt64
    public var frontIndex: UInt32
    public var width: UInt32
    public var height: UInt32
    public var bytesPerRow: UInt32
    public var pixelFormat: UInt32
    public var orientationDegrees: UInt32
    public var reserved: UInt32
    public var slotOffset0: UInt64
    public var slotOffset1: UInt64
    public var slotOffset2: UInt64
    public var slotBytes: UInt64

    public static let offsetMagic = 0
    public static let offsetVersion = 4
    public static let offsetGeneration = 8
    public static let offsetStateFlags = 12
    public static let offsetFrameSeq = 16
    public static let offsetFrontIndex = 24
    public static let offsetWidth = 28
    public static let offsetHeight = 32
    public static let offsetBytesPerRow = 36
    public static let offsetPixelFormat = 40
    public static let offsetOrientationDegrees = 44
    public static let offsetReserved = 48
    public static let offsetSlot0 = 56
    public static let offsetSlot1 = 64
    public static let offsetSlot2 = 72
    public static let offsetSlotBytes = 80

    public var slotOffsets: [UInt64] {
        [slotOffset0, slotOffset1, slotOffset2]
    }

    /// Reads a snapshot of the shared header from `base` with an acquire barrier.
    public static func read(from base: UnsafeRawPointer) -> Self? {
        let magic = base.load(fromByteOffset: offsetMagic, as: UInt32.self)
        let version = base.load(fromByteOffset: offsetVersion, as: UInt32.self)
        guard magic == VPhoneSharedFrameABI.magic, version == VPhoneSharedFrameABI.version else {
            return nil
        }
        OSMemoryBarrier()
        let generation = base.load(fromByteOffset: offsetGeneration, as: UInt32.self)
        let stateFlags = base.load(fromByteOffset: offsetStateFlags, as: UInt32.self)
        let frameSeq = base.load(fromByteOffset: offsetFrameSeq, as: UInt64.self)
        OSMemoryBarrier()
        let frontIndex = base.load(fromByteOffset: offsetFrontIndex, as: UInt32.self)
        let width = base.load(fromByteOffset: offsetWidth, as: UInt32.self)
        let height = base.load(fromByteOffset: offsetHeight, as: UInt32.self)
        let bytesPerRow = base.load(fromByteOffset: offsetBytesPerRow, as: UInt32.self)
        let pixelFormat = base.load(fromByteOffset: offsetPixelFormat, as: UInt32.self)
        let orientationDegrees = base.load(fromByteOffset: offsetOrientationDegrees, as: UInt32.self)
        let reserved = base.load(fromByteOffset: offsetReserved, as: UInt32.self)
        let slot0 = base.load(fromByteOffset: offsetSlot0, as: UInt64.self)
        let slot1 = base.load(fromByteOffset: offsetSlot1, as: UInt64.self)
        let slot2 = base.load(fromByteOffset: offsetSlot2, as: UInt64.self)
        let slotBytes = base.load(fromByteOffset: offsetSlotBytes, as: UInt64.self)
        return Self(
            magic: magic,
            version: version,
            generation: generation,
            stateFlags: stateFlags,
            frameSeq: frameSeq,
            frontIndex: frontIndex,
            width: width,
            height: height,
            bytesPerRow: bytesPerRow,
            pixelFormat: pixelFormat,
            orientationDegrees: orientationDegrees,
            reserved: reserved,
            slotOffset0: slot0,
            slotOffset1: slot1,
            slotOffset2: slot2,
            slotBytes: slotBytes,
        )
    }

    public var isResizeRequired: Bool {
        (stateFlags & VPhoneSharedFrameABI.flagResizeRequired) != 0
    }

    public var isClosed: Bool {
        (stateFlags & VPhoneSharedFrameABI.flagClosed) != 0
    }
}
