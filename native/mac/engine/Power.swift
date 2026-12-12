import CoreWLAN
import Foundation
import CoreGraphics
import IOKit
import IOKit.pwr_mgt

/// Lets the MacBook be used with its lid closed, without any other app.
///
/// While the guard is on, closing the lid does not put the Mac to sleep. The
/// built-in panel is switched off for as long as the lid is closed, so its
/// windows move to the client's screens, and it comes back when the lid opens.
final class LidGuard {
    /// Called on the main queue when the lid closes or opens.
    var onLidChange: ((Bool) -> Void)?
    /// Says whether the client's screens exist right now (asked on the main queue).
    var hasClientDisplays: (() -> Bool)?

    private(set) var closed = false
    private var keepAwake = false
    private var simulated: Bool?
    private var root: io_service_t = 0
    private var connection: io_connect_t = 0
    private var assertion: IOPMAssertionID = 0
    private var timer: DispatchSourceTimer?
    private var closedTicks = 0
    private var disabledPanel: CGDirectDisplayID = 0

    private static let setClamshellSleepState: UInt32 = 12 // kPMSetClamshellSleepState
    private static var marker: URL {
        URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("warp-panel-off")
    }

    init() {
        root = IOServiceGetMatchingService(kIOMainPortDefault, IOServiceMatching("IOPMrootDomain"))
        // A previous run that ended badly may have left the panel off.
        if let text = try? String(contentsOf: LidGuard.marker, encoding: .utf8),
           let id = UInt32(text.trimmingCharacters(in: .whitespacesAndNewlines)) {
            if !readLid() { setPanel(id, enabled: true, wait: true) }
            try? FileManager.default.removeItem(at: LidGuard.marker)
        }
        closed = readLid()
    }

    /// Main queue.
    func setKeepAwake(_ on: Bool) {
        guard on != keepAwake else { return }
        keepAwake = on
        if on {
            var id: IOPMAssertionID = 0
            if IOPMAssertionCreateWithName(kIOPMAssertionTypePreventSystemSleep as CFString,
                                           IOPMAssertionLevel(kIOPMAssertionLevelOn),
                                           "Warp is sharing this Mac" as CFString, &id) == kIOReturnSuccess {
                assertion = id
            }
            applyLidSleep(disabled: true)
            startTimer()
        } else {
            timer?.cancel()
            timer = nil
            if assertion != 0 { IOPMAssertionRelease(assertion); assertion = 0 }
            applyLidSleep(disabled: false)
            restorePanel()
        }
    }

    /// Diagnostic: behave as if the lid was closed or opened (nil = the real lid).
    func simulate(_ state: Bool?) {
        simulated = state
        tick()
    }

    /// Puts everything back; safe to call at exit.
    func restore() {
        if keepAwake { applyLidSleep(disabled: false) }
        if disabledPanel != 0 {
            setPanel(disabledPanel, enabled: true, wait: true)
            disabledPanel = 0
            try? FileManager.default.removeItem(at: LidGuard.marker)
        }
    }

    private func startTimer() {
        let t = DispatchSource.makeTimerSource(queue: .main)
        t.schedule(deadline: .now() + 1, repeating: 1.0, leeway: .milliseconds(200))
        t.setEventHandler { [weak self] in self?.tick() }
        t.resume()
        timer = t
    }

    private func tick() {
        guard keepAwake else { return }
        // The system's power daemon owns this switch too and resets it when the
        // power source or another app's sleep claim changes, so keep setting it.
        applyLidSleep(disabled: true)

        let now = simulated ?? readLid()
        if now != closed {
            closed = now
            closedTicks = 0
            logLine(now ? "lid closed" : "lid opened")
            emit(["ev": "lid", "closed": now])
            if !now { restorePanel() }
            onLidChange?(now)
        }
        guard closed else { return }
        closedTicks += 1
        // macOS normally drops the built-in panel by itself once the lid is shut
        // and another screen exists. If it is still there after a moment, switch
        // it off ourselves: nobody can see it, and its windows belong on the
        // client's screens.
        if closedTicks >= 2, disabledPanel == 0, hasClientDisplays?() == true,
           let panel = builtinPanel() {
            logLine("switching the built-in display off while the lid is closed")
            disabledPanel = panel
            try? String(panel).write(to: LidGuard.marker, atomically: true, encoding: .utf8)
            setPanel(panel, enabled: false, wait: false)
        }
    }

    private func restorePanel() {
        guard disabledPanel != 0 else { return }
        logLine("switching the built-in display back on")
        setPanel(disabledPanel, enabled: true, wait: false)
        disabledPanel = 0
        try? FileManager.default.removeItem(at: LidGuard.marker)
    }

    private func builtinPanel() -> CGDirectDisplayID? {
        var ids = [CGDirectDisplayID](repeating: 0, count: 16)
        var count: UInt32 = 0
        guard CGGetOnlineDisplayList(16, &ids, &count) == .success else { return nil }
        return ids[0..<Int(count)].first { CGDisplayIsBuiltin($0) != 0 }
    }

    private func readLid() -> Bool {
        guard root != 0,
              let value = IORegistryEntryCreateCFProperty(root, "AppleClamshellState" as CFString,
                                                          kCFAllocatorDefault, 0)?.takeRetainedValue()
        else { return false }
        return (value as? Bool) ?? false
    }

    private func applyLidSleep(disabled: Bool) {
        guard root != 0 else { return }
        if connection == 0 {
            var c: io_connect_t = 0
            guard IOServiceOpen(root, mach_task_self_, 0, &c) == KERN_SUCCESS else { return }
            connection = c
        }
        var input: UInt64 = disabled ? 1 : 0
        IOConnectCallScalarMethod(connection, LidGuard.setClamshellSleepState, &input, 1, nil, nil)
    }

    /// Runs in a helper process, like every other display change (see
    /// VirtualDisplayManager.configure).
    private func setPanel(_ id: CGDirectDisplayID, enabled: Bool, wait: Bool) {
        guard let executable = Bundle.main.executablePath else { return }
        let helper = Process()
        helper.executableURL = URL(fileURLWithPath: executable)
        helper.arguments = ["--configure", "{\"\(enabled ? "enable" : "disable")\":[\(id)]}"]
        helper.standardInput = FileHandle.nullDevice
        helper.standardOutput = FileHandle.nullDevice
        guard (try? helper.run()) != nil else { return }
        if wait { helper.waitUntilExit() }
    }
}

// MARK: - Wi-Fi figures for the log


/// One line on the Wi-Fi link, or nil when this Mac is not on Wi-Fi.
func wifiReport() -> String? {
    guard let wifi = CWWiFiClient.shared().interface(), wifi.powerOn(), wifi.transmitRate() > 0 else { return nil }
    let channel = wifi.wlanChannel()
    let width: String
    switch channel?.channelWidth {
    case .width20MHz?: width = "20"
    case .width40MHz?: width = "40"
    case .width80MHz?: width = "80"
    case .width160MHz?: width = "160"
    default: width = "?"
    }
    return "wifi: signal \(wifi.rssiValue()) dBm, noise \(wifi.noiseMeasurement()) dBm, sending at \(Int(wifi.transmitRate())) Mbit/s, channel \(channel?.channelNumber ?? 0) (\(width) MHz)"
}
