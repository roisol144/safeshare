import AppKit

/// One transparent, click-through, always-on-top window covering the screen.
/// It draws opaque patches over sensitive regions. Because it is a normal
/// on-screen window, Zoom/Meet/Teams screen capture records the patches too.
final class OverlayController {
    struct Patch {
        var rect: CGRect   // Cocoa global coords
        var kind: String
        var misses: Int    // consecutive OCR passes that did not see it
    }

    /// A patch is removed only after this many OCR passes in a row miss it.
    /// Absorbs OCR flakiness without needing a timer (an idle screen produces
    /// no new passes, so patches over unchanged content stay put).
    var holdPasses = 2
    var enabled = true { didSet { if !enabled { patches = []; redraw() } } }

    /// Called right after patches were committed to the window server.
    var onPatchesShown: ((_ rects: [CGRect], _ time: UInt64) -> Void)?
    /// Detections that created a new patch (not just kept an existing one).
    var onNewPatches: ((_ detections: [Detection]) -> Void)?

    let window: NSWindow
    private let view: OverlayView
    private let screenFrame: CGRect
    private(set) var patches: [Patch] = []

    init(screen: NSScreen) {
        screenFrame = screen.frame
        window = NSWindow(contentRect: screen.frame, styleMask: .borderless, backing: .buffered, defer: false)
        window.isOpaque = false
        window.backgroundColor = .clear
        window.hasShadow = false
        window.ignoresMouseEvents = true
        window.level = .screenSaver
        window.collectionBehavior = [.canJoinAllSpaces, .stationary, .fullScreenAuxiliary, .ignoresCycle]
        window.isReleasedWhenClosed = false
        // NOTE: sharingType stays at the default (.readOnly) so screen sharing captures it.
        view = OverlayView(frame: CGRect(origin: .zero, size: screen.frame.size))
        window.contentView = view
        window.setFrame(screen.frame, display: false)
        window.orderFrontRegardless()
    }

    func apply(_ detections: [Detection]) {
        guard enabled else { return }
        var next: [Patch] = []
        var matched = Set<Int>()
        var fresh: [Detection] = []
        for d in detections {
            let r = d.rect.insetBy(dx: -6, dy: -4)
            if let i = patches.indices.first(where: { !matched.contains($0) && patches[$0].rect.intersects(r) }) {
                matched.insert(i)
            } else {
                fresh.append(d)
            }
            next.append(Patch(rect: r, kind: d.kind, misses: 0))
        }
        for (i, p) in patches.enumerated() where !matched.contains(i) && p.misses + 1 < holdPasses {
            var q = p
            q.misses += 1
            next.append(q)
        }
        patches = next
        redraw()
        if !fresh.isEmpty { onNewPatches?(fresh) }
    }

    private func redraw() {
        view.patches = patches.map { ($0.rect.offsetBy(dx: -screenFrame.minX, dy: -screenFrame.minY), $0.kind) }
        view.needsDisplay = true
        view.displayIfNeeded()
        CATransaction.flush()
        onPatchesShown?(patches.map(\.rect), Clock.now())
    }
}

final class OverlayView: NSView {
    var patches: [(CGRect, String)] = []

    override func draw(_ dirtyRect: NSRect) {
        NSColor.clear.setFill()
        dirtyRect.fill()
        let attrs: [NSAttributedString.Key: Any] = [
            .font: NSFont.systemFont(ofSize: 10, weight: .semibold),
            .foregroundColor: NSColor(white: 1, alpha: 0.85),
        ]
        for (rect, kind) in patches {
            let path = NSBezierPath(roundedRect: rect, xRadius: 4, yRadius: 4)
            NSColor(calibratedRed: 0.13, green: 0.14, blue: 0.17, alpha: 0.98).setFill()
            path.fill()
            NSColor(calibratedRed: 0.95, green: 0.35, blue: 0.35, alpha: 0.9).setStroke()
            path.lineWidth = 1.5
            path.stroke()
            if rect.height >= 14 {
                let label = "🔒 \(kind)" as NSString
                let size = label.size(withAttributes: attrs)
                if size.width + 8 <= rect.width {
                    label.draw(at: CGPoint(x: rect.minX + 6, y: rect.midY - size.height / 2), withAttributes: attrs)
                }
            }
        }
    }
}
