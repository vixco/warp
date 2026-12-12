// Virtual displays: one per client monitor, created at that monitor's exact
// pixel size and refresh rate and arranged like the client's own desk, so the
// Mac's desktop lines up 1:1 with the monitors it is shown on.
//
// Uses the private CGVirtualDisplay API (declared in Private.h). Displays live
// for as long as this process holds them.

import Foundation
import CoreGraphics

struct MonitorSpec: Equatable {
    let width: Int
    let height: Int
    let hz: Double
    /// Position in the client's desktop, in pixels (any origin).
    let x: Int
    let y: Int
    let primary: Bool

    init?(_ d: [String: Any]) {
        guard let w = d.int("w"), let h = d.int("h"),
              w >= 640, h >= 480, w <= 8192, h <= 8192 else { return nil }
        width = w
        height = h
        hz = min(max(d.double("hz") ?? 60, 24), 480)
        x = d.int("x") ?? 0
        y = d.int("y") ?? 0
        primary = d.bool("primary")
    }

    /// Two specs are interchangeable for an existing display when the panel
    /// itself matches; a moved monitor only needs re-arranging.
    func sameMode(as other: MonitorSpec) -> Bool {
        return width == other.width && height == other.height && hz == other.hz
    }
}

final class VirtualDisplayManager {
    private struct Group {
        var specs: [MonitorSpec]
        var displays: [CGVirtualDisplay]
        var beside = false
    }

    /// Called (on the main queue, once things have settled) whenever the Mac's
    /// set of displays changes: lid closed or opened, monitor plugged in.
    var onDisplaysChanged: (() -> Void)?
    private var settle: DispatchWorkItem?
    private var restoreStreak = 0

    init() {
        let context = Unmanaged.passUnretained(self).toOpaque()
        CGDisplayRegisterReconfigurationCallback({ _, flags, context in
            guard let context = context, !flags.contains(.beginConfigurationFlag) else { return }
            let manager = Unmanaged<VirtualDisplayManager>.fromOpaque(context).takeUnretainedValue()
            DispatchQueue.main.async { manager.scheduleSettle() }
        }, context)

        // Those callbacks do not always reach a process without windows, so
        // also look once a second. Comparing a handful of numbers costs nothing.
        let t = DispatchSource.makeTimerSource(queue: .main)
        t.schedule(deadline: .now() + 1, repeating: 1.0, leeway: .milliseconds(250))
        t.setEventHandler { [weak self] in
            guard let self = self, !self.groups.isEmpty else { return }
            let now = self.signature()
            if now != self.lastSignature {
                self.lastSignature = now
                self.scheduleSettle()
            }
        }
        t.resume()
        watcher = t
    }

    private var watcher: DispatchSourceTimer?
    private var lastSignature = ""

    private func signature() -> String {
        let main = CGMainDisplayID()
        return onlineDisplays().map { id -> String in
            let b = CGDisplayBounds(id)
            return "\(id):\(Int(b.origin.x)),\(Int(b.origin.y)),\(Int(b.width))x\(Int(b.height)),\(CGDisplayIsInMirrorSet(id)),\(id == main)"
        }.joined(separator: " ")
    }

    private func scheduleSettle() {
        settle?.cancel()
        let work = DispatchWorkItem { [weak self] in
            guard let self = self else { return }
            // Putting the arrangement back causes another round of callbacks;
            // the streams are restarted on the round where nothing was left
            // to fix.
            if self.restoreArrangement() { return }
            self.lastSignature = self.signature()
            self.onDisplaysChanged?()
        }
        settle = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.7, execute: work)
    }

    /// macOS rearranges (and sometimes mirrors) displays when the built-in
    /// panel disappears or returns. Put the client's layout back, with its
    /// primary monitor as the Mac's main display. Returns true if anything
    /// had to change.
    private func restoreArrangement() -> Bool {
        var changed = false
        for group in groups.values {
            let ids = group.displays.map { $0.displayID }
            guard ids.allSatisfy({ CGDisplayIsOnline($0) == 1 }) else { continue }
            if ids.contains(where: { CGDisplayIsInMirrorSet($0) == 1 }) {
                unmirrorAll()
                changed = true
            }
            if group.beside { continue }
            let primaryIndex = group.specs.firstIndex(where: { $0.primary }) ?? 0
            // Only step in when the main display is wrong (macOS made the
            // built-in panel main again, moving the menu bar and Dock away).
            if CGMainDisplayID() != ids[primaryIndex] && restoreStreak < 2 {
                arrange(ids: ids, monitors: group.specs, beside: false)
                changed = true
            }
        }
        restoreStreak = changed ? restoreStreak + 1 : 0
        return changed
    }

    /// Called on the main queue.
    private var groups: [String: Group] = [:] {
        didSet {
            var map: [CGDirectDisplayID: MonitorSpec] = [:]
            for g in groups.values {
                for (d, spec) in zip(g.displays, g.specs) { map[d.displayID] = spec }
            }
            specs.set(map)
        }
    }
    private let specs = Atomic<[CGDirectDisplayID: MonitorSpec]>([:])

    /// The monitor a virtual display was made for. Any queue.
    func spec(for id: CGDirectDisplayID) -> MonitorSpec? { specs.get()[id] }

    /// True while a client's screens are part of the Mac's arrangement.
    var hasArrangedGroup: Bool { groups.values.contains { !$0.beside } }

    var ownedDisplayIDs: Set<CGDirectDisplayID> {
        var ids = Set<CGDirectDisplayID>()
        for g in groups.values { for d in g.displays { ids.insert(d.displayID) } }
        return ids
    }

    /// Creates (or reuses) one display per monitor for `clientKey`, arranges
    /// them, and reports their display ids in monitor order.
    func layout(clientKey: String, monitors: [MonitorSpec], beside: Bool = false,
                completion: @escaping (Result<[CGDirectDisplayID], EngineError>) -> Void) {
        guard !monitors.isEmpty, monitors.count <= 5 else {
            completion(.failure(.message("between 1 and 5 monitors are supported")))
            return
        }

        if let existing = groups[clientKey],
           existing.specs.count == monitors.count,
           zip(existing.specs, monitors).allSatisfy({ $0.sameMode(as: $1) }),
           existing.displays.allSatisfy({ CGDisplayIsOnline($0.displayID) == 1 }) {
            groups[clientKey]?.specs = monitors
            groups[clientKey]?.beside = beside
            let ids = existing.displays.map { $0.displayID }
            arrange(ids: ids, monitors: monitors, beside: beside) { completion(.success(ids)) }
            return
        }

        // Anything else: rebuild the whole group together. ScreenCaptureKit can
        // hand a new stream the wrong virtual display after a partial
        // disconnect/reconnect, and creating the set fresh avoids that.
        groups[clientKey] = nil

        var created: [CGVirtualDisplay] = []
        for (i, m) in monitors.enumerated() {
            guard let d = makeDisplay(spec: m, slot: i, clientKey: clientKey) else {
                completion(.failure(.message("could not create virtual display \(i + 1)")))
                return
            }
            created.append(d)
        }
        groups[clientKey] = Group(specs: monitors, displays: created, beside: beside)
        let ids = created.map { $0.displayID }

        // A new virtual display usually comes up mirroring an existing one and
        // has no mode of its own until the mirror is broken, so: wait for it to
        // appear, un-mirror, then wait for it to become a real display.
        // (These calls answer -1, not 0, for an id the window server does not
        // know, so only an explicit 1 counts.)
        wait(attempts: 50, until: { ids.allSatisfy { CGDisplayIsOnline($0) == 1 } }) { [weak self] online in
            guard let self = self else { return }
            guard online else {
                self.groups[clientKey] = nil
                completion(.failure(.message("virtual displays did not come online")))
                return
            }
            // The mirror can be applied a moment after the display appears, so
            // keep breaking it until every display stands on its own.
            // The mirror can be applied a moment after the display appears, so
            // break it again if needed, but leave each attempt time to land.
            var lastUnmirror = Date.distantPast
            let usable: () -> Bool = { [weak self] in
                guard let self = self, self.groups[clientKey] != nil else { return true }
                let mirrored = ids.contains { CGDisplayIsInMirrorSet($0) == 1 }
                if mirrored, Date().timeIntervalSince(lastUnmirror) > 0.6 {
                    lastUnmirror = Date()
                    self.unmirrorAll()
                }
                return !mirrored && ids.allSatisfy { CGDisplayIsActive($0) == 1 && CGDisplayPixelsWide($0) > 0 }
            }
            self.wait(attempts: 40, until: usable) { _ in
                guard self.groups[clientKey] != nil else {
                    completion(.failure(.message("the displays were released")))
                    return
                }
                self.arrange(ids: ids, monitors: monitors, beside: beside) {
                    // Give the window server a beat to settle the new
                    // arrangement before capture starts on it.
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.25) {
                        self.lastSignature = self.signature()
                        completion(.success(ids))
                    }
                }
            }
        }
    }

    func release(clientKey: String) {
        autoreleasepool { groups[clientKey] = nil } // releasing the objects tears the displays down
    }

    func releaseAll() {
        groups.removeAll()
    }

    // MARK: - Creation

    private func makeDisplay(spec: MonitorSpec, slot: Int, clientKey: String) -> CGVirtualDisplay? {
        let desc = CGVirtualDisplayDescriptor()
        desc.name = "Warp Display \(slot + 1)"
        desc.maxPixelsWide = UInt32(spec.width)
        desc.maxPixelsHigh = UInt32(spec.height)
        // ~109 PPI, a typical desktop monitor, so macOS picks 1x scaling.
        let ppi = 109.0
        desc.sizeInMillimeters = CGSize(width: 25.4 * Double(spec.width) / ppi,
                                        height: 25.4 * Double(spec.height) / ppi)
        // macOS remembers arrangement and mode per vendor/product/serial, so the
        // serial is stable for a given slot + mode and unique across them.
        desc.serialNum = stableSerial(spec: spec, slot: slot, clientKey: clientKey)
        desc.productID = 0x5741
        desc.vendorID = 0x5250
        // sRGB primaries + D65, so colours are not reinterpreted on the way out.
        desc.redPrimary = CGPoint(x: 0.6400, y: 0.3300)
        desc.greenPrimary = CGPoint(x: 0.3000, y: 0.6000)
        desc.bluePrimary = CGPoint(x: 0.1500, y: 0.0600)
        desc.whitePoint = CGPoint(x: 0.3127, y: 0.3290)
        desc.queue = DispatchQueue.main
        desc.terminationHandler = { _, _ in }

        guard let display = CGVirtualDisplay(descriptor: desc) else { return nil }
        let settings = CGVirtualDisplaySettings()
        settings.hiDPI = 0
        guard let mode = CGVirtualDisplayMode(width: UInt32(spec.width),
                                              height: UInt32(spec.height),
                                              refreshRate: spec.hz) else { return nil }
        // Exactly one mode: changing a virtual display's mode later makes it
        // impossible to remove until the process exits.
        settings.modes = [mode]
        guard display.apply(settings) else { return nil }
        return display
    }

    private func stableSerial(spec: MonitorSpec, slot: Int, clientKey: String) -> UInt32 {
        var hash: UInt32 = 2166136261
        func mix(_ v: UInt32) { hash = (hash ^ v) &* 16777619 }
        for b in clientKey.utf8 { mix(UInt32(b)) }
        mix(UInt32(slot)); mix(UInt32(spec.width)); mix(UInt32(spec.height))
        mix(UInt32(spec.hz.rounded()))
        return hash | 1
    }

    private func wait(attempts: Int, until condition: @escaping () -> Bool,
                      done: @escaping (Bool) -> Void) {
        if condition() { done(true); return }
        if attempts <= 0 { done(false); return }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) { [weak self] in
            guard let self = self else { return }
            self.wait(attempts: attempts - 1, until: condition, done: done)
        }
    }

    // MARK: - Arrangement

    private func onlineDisplays() -> [CGDirectDisplayID] {
        var ids = [CGDirectDisplayID](repeating: 0, count: 16)
        var count: UInt32 = 0
        guard CGGetOnlineDisplayList(16, &ids, &count) == .success else { return [] }
        return Array(ids[0..<Int(count)])
    }

    /// macOS often brings a new virtual display up mirroring an existing one.
    private func unmirrorAll() {
        guard onlineDisplays().contains(where: { CGDisplayIsInMirrorSet($0) == 1 }) else { return }
        configure(unmirror: true, origins: [])
    }

    /// Applies a display configuration in a short-lived helper process.
    ///
    /// A process that completes a display configuration itself is left with a
    /// frozen picture of the Mac's displays: displays created afterwards never
    /// appear to it and removed ones never leave. Every other process keeps
    /// seeing the truth, so the change is made by a child and this process
    /// stays an observer.
    private func configure(unmirror: Bool, origins: [(CGDirectDisplayID, Int, Int)],
                           done: (() -> Void)? = nil) {
        let payload: [String: Any] = [
            "unmirror": unmirror,
            "origins": origins.map { [Int($0.0), $0.1, $0.2] },
        ]
        guard let executable = Bundle.main.executablePath,
              let data = try? JSONSerialization.data(withJSONObject: payload),
              let json = String(data: data, encoding: .utf8) else { done?(); return }
        let helper = Process()
        helper.executableURL = URL(fileURLWithPath: executable)
        helper.arguments = ["--configure", json]
        helper.standardInput = FileHandle.nullDevice
        helper.standardOutput = FileHandle.nullDevice // our stdout is a protocol
        helper.terminationHandler = { _ in DispatchQueue.main.async { done?() } }
        do { try helper.run() } catch {
            logLine("display configuration helper: \(error.localizedDescription)")
            done?()
        }
    }

    /// Places the virtual displays like the client's monitors, with the
    /// client's primary monitor as the Mac's main display (menu bar + Dock).
    /// Any other display (e.g. the built-in panel with the lid open) is moved
    /// out of the way to the right.
    ///
    /// With `beside` the Mac's own arrangement is left alone and the virtual
    /// displays are added to its right (used when testing on the Mac itself).
    private func arrange(ids: [CGDirectDisplayID], monitors: [MonitorSpec], beside: Bool,
                         done: (() -> Void)? = nil) {
        guard ids.count == monitors.count else { done?(); return }
        let primaryIndex = monitors.firstIndex(where: { $0.primary }) ?? 0
        let origin = monitors[primaryIndex]
        let ours = Set(ids)
        let others = onlineDisplays().filter { !ours.contains($0) }
        var origins: [(CGDirectDisplayID, Int, Int)] = []

        if beside {
            let left = monitors.map { $0.x }.min() ?? 0
            let top = monitors.map { $0.y }.min() ?? 0
            let edge = others.map { Int(CGDisplayBounds($0).maxX) }.max() ?? 0
            for (i, m) in monitors.enumerated() {
                origins.append((ids[i], edge + m.x - left, m.y - top))
            }
        } else {
            var rightEdge = 0
            for (i, m) in monitors.enumerated() {
                let x = m.x - origin.x
                let y = m.y - origin.y
                origins.append((ids[i], x, y))
                rightEdge = max(rightEdge, x + m.width)
            }
            for other in others {
                origins.append((other, rightEdge, 0))
                rightEdge += Int(CGDisplayBounds(other).width)
            }
        }
        configure(unmirror: false, origins: origins, done: done)
    }
}

/// The helper side of `configure`: runs in its own process and exits.
func applyDisplayConfiguration(_ json: String) {
    guard let request = jsonObject(Data(json.utf8)) else { return }
    var config: CGDisplayConfigRef?
    guard CGBeginDisplayConfiguration(&config) == .success else { return }
    if request.bool("unmirror") {
        var ids = [CGDirectDisplayID](repeating: 0, count: 16)
        var count: UInt32 = 0
        if CGGetOnlineDisplayList(16, &ids, &count) == .success {
            for id in ids[0..<Int(count)] {
                CGConfigureDisplayMirrorOfDisplay(config, id, kCGNullDirectDisplay)
            }
        }
    }
    for id in (request["disable"] as? [Int]) ?? [] {
        CGSConfigureDisplayEnabled(config, CGDirectDisplayID(id), false)
    }
    for id in (request["enable"] as? [Int]) ?? [] {
        CGSConfigureDisplayEnabled(config, CGDirectDisplayID(id), true)
    }
    for entry in (request["origins"] as? [[Int]]) ?? [] where entry.count == 3 {
        CGConfigureDisplayOrigin(config, CGDirectDisplayID(entry[0]), Int32(entry[1]), Int32(entry[2]))
    }
    CGCompleteDisplayConfiguration(config, .forSession)
}

enum EngineError: Error {
    case message(String)

    var text: String {
        switch self { case .message(let s): return s }
    }
}
