// Tracks the macOS system cursor image so the client can draw the pointer
// itself, as a real hardware cursor on its own machine. The video is captured
// WITHOUT the cursor: the pointer the user sees is local and moves at their
// monitor's full refresh rate with zero network delay, while only its shape
// (a small PNG, sent when it changes) crosses the network.

import Cocoa
import CoreGraphics

final class CursorTracker {
    private var timer: DispatchSourceTimer?
    private var lastSeed: Int32 = -1
    private var lastVisible = true
    private var failures = 0

    /// Latest cursor message, replayed to every newly connected screen.
    private(set) var current: [String: Any]?
    var onChange: (([String: Any]) -> Void)?

    /// False when the system would not give us the cursor image; the video is
    /// then captured with the cursor baked in instead.
    private(set) var available = true
    var onAvailabilityChange: ((Bool) -> Void)?

    /// Must be called on the main queue.
    func start() {
        guard timer == nil else { return }
        let t = DispatchSource.makeTimerSource(queue: .main)
        t.schedule(deadline: .now(), repeating: .milliseconds(8), leeway: .milliseconds(2))
        t.setEventHandler { [weak self] in self?.poll() }
        t.resume()
        timer = t
    }

    func stop() {
        timer?.cancel()
        timer = nil
        lastSeed = -1
    }

    private func poll() {
        let seed = CGSCurrentCursorSeed()
        let visible = WarpCursorIsVisible()
        if seed == lastSeed && visible == lastVisible { return }
        lastSeed = seed
        lastVisible = visible
        let message = snapshot(visible: visible)
        current = message
        onChange?(message)
    }

    /// The shape always travels, also while the Mac says the pointer is
    /// hidden: the client decides how long to honour that (it shows the pointer
    /// again the moment the user's own mouse moves, since the Mac does not
    /// always notice movement that was injected rather than made by hand).
    private func snapshot(visible: Bool) -> [String: Any] {
        var message: [String: Any]
        if let cursor = NSCursor.currentSystem, let png = encode(cursor) {
            failures = 0
            if !available {
                available = true
                onAvailabilityChange?(true)
            }
            message = png
        } else {
            if visible {
                failures += 1
                if failures >= 20 && available {
                    available = false
                    onAvailabilityChange?(false)
                }
            }
            message = current ?? ["t": "cur", "fallback": 1]
            message["hidden"] = nil
        }
        if !visible { message["hidden"] = 1 }
        return message
    }

    private func encode(_ cursor: NSCursor) -> [String: Any]? {
        let image = cursor.image
        let points = image.size
        guard points.width > 0, points.height > 0 else { return nil }

        // A 2x bitmap is crisp on any client; system cursors also carry far
        // larger ones (10x) that would only bloat the message.
        let wanted = Int((points.width * 2).rounded())
        var best: NSBitmapImageRep?
        for rep in image.representations {
            guard let bitmap = rep as? NSBitmapImageRep else { continue }
            guard let current = best else { best = bitmap; continue }
            let better = current.pixelsWide < wanted
                ? bitmap.pixelsWide > current.pixelsWide
                : bitmap.pixelsWide >= wanted && bitmap.pixelsWide < current.pixelsWide
            if better { best = bitmap }
        }
        if best == nil, let cg = image.cgImage(forProposedRect: nil, context: nil, hints: nil) {
            best = NSBitmapImageRep(cgImage: cg)
        }
        guard let rep = best,
              let data = rep.representation(using: .png, properties: [:]) else { return nil }
        let hot = cursor.hotSpot
        return [
            "t": "cur",
            "png": data.base64EncodedString(),
            "pw": rep.pixelsWide, "ph": rep.pixelsHigh,
            "sw": Double(points.width), "sh": Double(points.height),
            "hx": Double(hot.x), "hy": Double(hot.y),
        ]
    }
}
