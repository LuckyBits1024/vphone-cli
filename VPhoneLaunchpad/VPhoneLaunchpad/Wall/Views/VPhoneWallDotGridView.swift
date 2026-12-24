import AppKit

/// Warm adaptive palette and dot-grid canvas aligned with RicoRunner's RunnerPanel.
enum VPhoneWallPalette {
    static var canvasBackground: NSColor {
        NSColor(name: nil) { appearance in
            appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
                ? NSColor(srgbRed: 0.105, green: 0.105, blue: 0.115, alpha: 1)
                : NSColor(srgbRed: 0.980, green: 0.965, blue: 0.933, alpha: 1)
        }
    }

    static var sidebarBackground: NSColor {
        NSColor(name: nil) { appearance in
            appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
                ? NSColor(srgbRed: 0.135, green: 0.135, blue: 0.145, alpha: 1)
                : NSColor(srgbRed: 0.937, green: 0.922, blue: 0.890, alpha: 1)
        }
    }

    static var headerBackground: NSColor {
        NSColor(name: nil) { appearance in
            appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
                ? NSColor(srgbRed: 0.122, green: 0.122, blue: 0.132, alpha: 1)
                : NSColor(srgbRed: 0.965, green: 0.949, blue: 0.918, alpha: 1)
        }
    }

    static var dotColor: NSColor {
        NSColor(name: nil) { appearance in
            appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
                ? NSColor.white.withAlphaComponent(0.075)
                : NSColor.black.withAlphaComponent(0.085)
        }
    }

    static var iconCardBackground: NSColor {
        NSColor(name: nil) { appearance in
            appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
                ? NSColor(srgbRed: 0.18, green: 0.18, blue: 0.195, alpha: 1)
                : NSColor(srgbRed: 0.984, green: 0.976, blue: 0.960, alpha: 1)
        }
    }

    static var pillBackground: NSColor {
        NSColor(name: nil) { appearance in
            appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
                ? NSColor.white.withAlphaComponent(0.09)
                : NSColor.black.withAlphaComponent(0.06)
        }
    }

    static var activePillBackground: NSColor {
        NSColor(name: nil) { appearance in
            appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
                ? NSColor.white.withAlphaComponent(0.22)
                : NSColor(srgbRed: 0.494, green: 0.475, blue: 0.443, alpha: 1)
        }
    }

    static var rowHoverBackground: NSColor {
        NSColor(name: nil) { appearance in
            appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
                ? NSColor.white.withAlphaComponent(0.06)
                : NSColor.black.withAlphaComponent(0.045)
        }
    }

    static var cardChromeBackground: NSColor {
        NSColor(name: nil) { appearance in
            appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
                ? NSColor(srgbRed: 0.16, green: 0.16, blue: 0.175, alpha: 1)
                : NSColor(srgbRed: 0.995, green: 0.99, blue: 0.98, alpha: 1)
        }
    }

    static var warmDivider: NSColor {
        NSColor(name: nil) { appearance in
            appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
                ? NSColor.white.withAlphaComponent(0.095)
                : NSColor.black.withAlphaComponent(0.075)
        }
    }

    static let vmBarAccent = NSColor(srgbRed: 0.93, green: 0.48, blue: 0.20, alpha: 1)
    static let secondaryBarAccent = NSColor(srgbRed: 0.16, green: 0.64, blue: 0.54, alpha: 1)
    static var hostBarMuted: NSColor {
        NSColor(name: nil) { appearance in
            appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
                ? NSColor.white.withAlphaComponent(0.24)
                : NSColor.black.withAlphaComponent(0.22)
        }
    }
}

/// Dynamic 1px warm divider that automatically redraws on light/dark changes.
final class VPhoneWallDivider: NSView {
    init(vertical: Bool = false) {
        super.init(frame: .zero)
        clipsToBounds = true
        if vertical {
            width(1)
        } else {
            height(1)
        }
    }

    @available(*, unavailable)
    required init?(coder _: NSCoder) {
        nil
    }

    override func draw(_: NSRect) {
        VPhoneWallPalette.warmDivider.setFill()
        bounds.fill()
    }
}

/// Header strip that lets users drag the frameless-titlebar window from empty
/// space and double-click to zoom or minimize according to macOS settings.
class VPhoneWallDraggableView: NSView {
    override func mouseDown(with event: NSEvent) {
        guard let window else { return }
        if event.clickCount == 2 {
            switch UserDefaults.standard.string(forKey: "AppleActionOnDoubleClick") {
            case "Minimize":
                window.miniaturize(nil)
            case "None":
                break
            default:
                window.zoom(nil)
            }
            return
        }
        window.performDrag(with: event)
    }
}

/// Renders a crisp subtle dot-grid background for the Device Wall canvas.
final class VPhoneWallDotGridView: NSView {
    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        clipsToBounds = true
    }

    @available(*, unavailable)
    required init?(coder _: NSCoder) {
        nil
    }

    override var isOpaque: Bool { true }

    override func draw(_ dirtyRect: NSRect) {
        let clipped = bounds.intersection(dirtyRect)
        guard !clipped.isEmpty else { return }

        VPhoneWallPalette.canvasBackground.setFill()
        clipped.fill()

        let spacing: CGFloat = 20
        let dotSize: CGFloat = 1.4
        let startX = floor(clipped.minX / spacing) * spacing
        let startY = floor(clipped.minY / spacing) * spacing

        VPhoneWallPalette.dotColor.setFill()
        var y = startY
        while y <= clipped.maxY {
            var x = startX
            while x <= clipped.maxX {
                if bounds.contains(NSPoint(x: x, y: y)) {
                    NSRect(x: x, y: y, width: dotSize, height: dotSize).fill()
                }
                x += spacing
            }
            y += spacing
        }
    }
}

/// Compact stacked 3-segment horizontal meter bar matching RicoRunner's sidebar footer:
/// - Background track
/// - Host Mac total (muted warm gray)
/// - Device Wall active VMs (orange) + Paused / external VMs (teal, stacked beside orange)
final class VPhoneWallMeterBar: NSView {
    var primaryFraction: Double = 0 { didSet { needsDisplay = true } }
    var secondaryAccentFraction: Double = 0 { didSet { needsDisplay = true } }
    var hostFraction: Double = 0 { didSet { needsDisplay = true } }

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        clipsToBounds = true
        height(3)
    }

    @available(*, unavailable)
    required init?(coder _: NSCoder) {
        nil
    }

    override func draw(_: NSRect) {
        let radius = bounds.height / 2
        let track = NSBezierPath(roundedRect: bounds, xRadius: radius, yRadius: radius)
        VPhoneWallPalette.pillBackground.setFill()
        track.fill()

        let host = max(0, min(1, hostFraction))
        if host > 0.002 {
            let rect = NSRect(x: 0, y: 0, width: bounds.width * host, height: bounds.height)
            VPhoneWallPalette.hostBarMuted.setFill()
            NSBezierPath(roundedRect: rect, xRadius: radius, yRadius: radius).fill()
        }

        let pri = max(0, min(1, primaryFraction))
        let sec = max(0, min(1 - pri, secondaryAccentFraction))

        if pri > 0.002 {
            let rect = NSRect(x: 0, y: 0, width: bounds.width * pri, height: bounds.height)
            VPhoneWallPalette.vmBarAccent.setFill()
            NSBezierPath(roundedRect: rect, xRadius: radius, yRadius: radius).fill()
        }

        if sec > 0.002 {
            let x = bounds.width * pri
            let rect = NSRect(x: x, y: 0, width: bounds.width * sec, height: bounds.height)
            VPhoneWallPalette.secondaryBarAccent.setFill()
            NSBezierPath(roundedRect: rect, xRadius: radius, yRadius: radius).fill()
        }
    }
}
