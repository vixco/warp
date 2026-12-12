// warp-host: the native streaming engine of the Warp host.
//
// The Electron app starts this process while hosting and talks to it over
// stdin/stdout (one JSON object per line). Viewer windows on the client connect
// to its WebSocket port directly, so video, audio and input never pass through
// Electron on the Mac.
//
// Commands (stdin):
//   {"cmd":"start","id":1,"port":9752}
//   {"cmd":"token","token":"..."}            allow a media token
//   {"cmd":"revoke","token":"..."}
//   {"cmd":"layout","id":2,"client":"key","monitors":[{"w":..,"h":..,"hz":..,"x":..,"y":..,"primary":true}]}
//   {"cmd":"release","client":"key"}         remove that client's displays
//   {"cmd":"displays","id":3}                list online displays
//   {"cmd":"status","id":4}                  permission state
//   {"cmd":"config","quality":1.0,"responsive":false}
// Events (stdout): {"ev":"ready"}, {"ev":"sessions","video":n,"audio":n},
//                  {"ev":"log","msg":"..."}, {"ev":"fatal","msg":"..."}

import Cocoa
import CoreGraphics
import ApplicationServices

final class Engine {
    let server = MediaServer()
    let displays = VirtualDisplayManager()
    let input = InputInjector()
    let cursor = CursorTracker()
    let audio = AudioHub()
    let lid = LidGuard()
    /// Frames in the hardware encoder right now, over all displays.
    let encoderBusy = Atomic<Int>(0)

    private let tokens = Atomic<Set<String>>([])
    private var sessions: [Int: VideoSession] = [:]   // main queue
    private var audioCount = 0                        // main queue
    private let quality = Atomic<Double>(1.0)
    private let lowLatency = Atomic<Bool>(false)

    // MARK: - Connections (network queue)

    func accept(_ conn: ClientConnection) {
        // A connection that never identifies itself is dropped.
        DispatchQueue.global().asyncAfter(deadline: .now() + 5) { [weak conn] in
            if let c = conn, c.onText != nil, !self.isBound(c) { c.close() }
        }
        conn.onText = { [weak self, weak conn] m in
            guard let self = self, let conn = conn else { return }
            guard let token = m.string("token"), self.tokens.get().contains(token),
                  let type = m.string("t") else {
                conn.sendJSON(["t": "error", "error": "unauthorized"])
                conn.close()
                return
            }
            self.byToken.mutate { $0[conn.id] = (token, conn) }
            switch type {
            case "start": self.bindVideo(conn, m)
            case "audio": self.bindAudio(conn)
            default: conn.close()
            }
        }
    }

    private let bound = Atomic<Set<Int>>([])
    /// Which session token each open connection came in with, so ending a
    /// session ends its connections too, also ones whose other end vanished.
    private let byToken = Atomic<[Int: (String, ClientConnection)]>([:])
    private func isBound(_ conn: ClientConnection) -> Bool { return bound.get().contains(conn.id) }

    private func bindVideo(_ conn: ClientConnection, _ m: [String: Any]) {
        bound.mutate { $0.insert(conn.id) }
        let options = VideoSession.Options(
            displayID: CGDirectDisplayID(m.int("display") ?? 0),
            hevc: (m.string("codec") ?? "hevc") != "h264",
            quality: m.double("quality") ?? quality.get(),
            lowLatency: m["responsive"] != nil ? m.bool("responsive") : lowLatency.get(),
            cursorInVideo: !cursor.available)
        let session = VideoSession(conn: conn, options: options, engine: self)
        conn.onText = { [weak session] msg in session?.handle(msg) }
        conn.onClose = { [weak self] in
            DispatchQueue.main.async { self?.videoEnded(conn) }
        }
        DispatchQueue.main.async {
            self.sessions[conn.id] = session
            self.cursor.start()
            if let current = self.cursor.current { conn.sendJSON(current) }
            session.start()
            self.announce()
        }
    }

    private func bindAudio(_ conn: ClientConnection) {
        bound.mutate { $0.insert(conn.id) }
        conn.onText = { _ in }
        conn.onBinary = { [weak self] data in
            if data.first == 3 { self?.audio.handleMic(data) }
        }
        conn.onClose = { [weak self] in
            guard let self = self else { return }
            self.audio.remove(conn)
            self.bound.mutate { $0.remove(conn.id) }
            self.byToken.mutate { $0[conn.id] = nil }
            DispatchQueue.main.async { self.audioCount -= 1; self.announce() }
        }
        audio.add(conn)
        DispatchQueue.main.async { self.audioCount += 1; self.announce() }
    }

    private func videoEnded(_ conn: ClientConnection) {
        bound.mutate { $0.remove(conn.id) }
        byToken.mutate { $0[conn.id] = nil }
        guard let session = sessions.removeValue(forKey: conn.id) else { return }
        session.stop()
        if sessions.isEmpty {
            cursor.stop()
            input.handle(["t": "reset"])
        }
        rebalance()
        announce()
    }

    // MARK: - Session bookkeeping

    func sessionStarted(_ session: VideoSession) {
        DispatchQueue.main.async { self.rebalance() }
    }

    func sessionChanged() {
        DispatchQueue.main.async { self.rebalance() }
    }

    func encoderFree(after session: VideoSession) {
        DispatchQueue.main.async {
            for s in self.sessions.values where s !== session { s.kick() }
        }
    }

    private func rebalance() {
        // With more than one display, the ones the pointer is not on are held
        // to 60 fps so the one in use has the encoder to itself.
        let cap = sessions.count > 1 ? 60.0 : 0.0
        for s in sessions.values { s.unfocusedCap = cap }
    }

    private func announce() {
        emit(["ev": "sessions", "video": sessions.count, "audio": audioCount])
    }

    // MARK: - Commands (main queue)

    func handleCommand(_ m: [String: Any]) {
        let id: Any = m["id"] ?? NSNull()
        switch m.string("cmd") ?? "" {
        case "start":
            let port = UInt16(clamping: m.int("port") ?? 9752)
            do {
                server.onConnection = { [weak self] conn in self?.accept(conn) }
                try server.start(port: port, local: m.bool("local"))
                lid.hasClientDisplays = { [weak self] in self?.displays.hasArrangedGroup ?? false }
                displays.onDisplaysChanged = { [weak self] in
                    guard let self = self else { return }
                    logLine("displays changed; checking \(self.sessions.count) stream(s)")
                    for s in self.sessions.values { s.displayChanged() }
                    self.audio.displaysChanged()
                }
                cursor.onChange = { [weak self] message in
                    guard let self = self else { return }
                    for s in self.sessions.values { s.conn.sendJSON(message) }
                }
                cursor.onAvailabilityChange = { [weak self] available in
                    guard let self = self else { return }
                    for s in self.sessions.values { s.setCursorInVideo(!available) }
                }
                emit(["id": id, "ok": true, "port": Int(port)])
            } catch {
                emit(["id": id, "ok": false, "error": "\(error)"])
            }

        case "token":
            if let t = m.string("token"), !t.isEmpty { tokens.mutate { $0.insert(t) } }

        case "revoke":
            if let t = m.string("token") {
                tokens.mutate { $0.remove(t) }
                let stale = byToken.get().values.filter { $0.0 == t }.map { $0.1 }
                for conn in stale { conn.close() }
            }

        case "layout":
            let client = m.string("client") ?? "default"
            let specs = ((m["monitors"] as? [[String: Any]]) ?? []).compactMap { MonitorSpec($0) }
            let beside = m.string("placement") == "beside"
            displays.layout(clientKey: client, monitors: specs, beside: beside) { result in
                switch result {
                case .success(let ids):
                    emit(["id": id, "ok": true, "displays": ids.map { Int($0) }])
                case .failure(let error):
                    emit(["id": id, "ok": false, "error": error.text])
                }
            }

        case "release":
            displays.release(clientKey: m.string("client") ?? "default")

        case "displays":
            emit(["id": id, "ok": true, "displays": describeDisplays()])

        case "status":
            emit(["id": id, "ok": true,
                  "screen": CGPreflightScreenCaptureAccess(),
                  "accessibility": AXIsProcessTrusted(),
                  "mic": audio.mic.targetName ?? NSNull(),
                  "version": engineVersion])

        case "request-screen":
            CGRequestScreenCaptureAccess()

        case "request-accessibility":
            let key = kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String
            AXIsProcessTrustedWithOptions([key: true] as CFDictionary)

        case "config":
            if let q = m.double("quality") { quality.set(min(max(q, 0.3), 3)) }
            if m["responsive"] != nil { lowLatency.set(m.bool("responsive")) }
            if m["muteHost"] != nil {
                audio.muteHostOutput.set(m.bool("muteHost"))
                if !m.bool("muteHost") { audio.setHostMuted(false) }
            }

        case "power":
            // lid: keep working when the lid is closed. simulateLid is a
            // diagnostic that acts as if the lid was closed/opened.
            if m["lid"] != nil { lid.setKeepAwake(m.bool("lid")) }
            if let fake = m["simulateLid"] { lid.simulate(fake is NSNull ? nil : m.bool("simulateLid")) }
            emit(["id": id, "ok": true, "lidClosed": lid.closed])
        case "quit":
            shutdown()

        default:
            break
        }
    }

    /// Leaves the Mac as it was found, then exits (which removes the displays).
    func shutdown() -> Never {
        audio.setHostMuted(false)
        audio.mic.restoreInput()
        lid.restore()
        _exit(0)
    }

    private func describeDisplays() -> [[String: Any]] {
        var ids = [CGDirectDisplayID](repeating: 0, count: 16)
        var count: UInt32 = 0
        guard CGGetOnlineDisplayList(16, &ids, &count) == .success else { return [] }
        let owned = displays.ownedDisplayIDs
        let main = CGMainDisplayID()
        return ids[0..<Int(count)].map { id in
            let mode = CGDisplayCopyDisplayMode(id)
            let spec = displays.spec(for: id)
            let bounds = CGDisplayBounds(id)
            return [
                "id": Int(id),
                "w": spec?.width ?? mode?.pixelWidth ?? Int(bounds.width),
                "h": spec?.height ?? mode?.pixelHeight ?? Int(bounds.height),
                "hz": spec?.hz ?? ((mode?.refreshRate ?? 0) > 1 ? mode!.refreshRate : 60),
                "x": Int(bounds.origin.x), "y": Int(bounds.origin.y),
                "main": id == main,
                "builtin": CGDisplayIsBuiltin(id) != 0,
                "virtual": owned.contains(id),
            ]
        }
    }
}

// MARK: - Entry point

// One-shot helper mode: apply a display configuration and exit (see
// VirtualDisplayManager.configure for why this is a separate process).
if let flag = CommandLine.arguments.firstIndex(of: "--configure"),
   CommandLine.arguments.count > flag + 1 {
    applyDisplayConfiguration(CommandLine.arguments[flag + 1])
    exit(0)
}

// Started as `warp-host relay <port>`: carry one connection, nothing else.
runRelayIfAsked()

setvbuf(stdout, nil, _IOLBF, 0)

// Picture and sound are due within milliseconds: macOS must not stretch this
// program's timers or slow it down when the Mac is busy with other things.
let latencyCritical = ProcessInfo.processInfo.beginActivity(
    options: [.userInitiated, .latencyCritical], reason: "Warp is sharing this Mac")
// Connect to the window server (cursor images, displays) without becoming a
// visible app: no Dock icon, no menu bar.
NSApplication.shared.setActivationPolicy(.prohibited)

let engine = Engine()
var inputBuffer = Data()

FileHandle.standardInput.readabilityHandler = { handle in
    let chunk = handle.availableData
    if chunk.isEmpty {
        // The parent went away: exit, which also removes the virtual displays.
        engine.shutdown()
    }
    DispatchQueue.main.async {
        inputBuffer.append(chunk)
        while let newline = inputBuffer.firstIndex(of: 0x0a) {
            let line = inputBuffer.subdata(in: inputBuffer.startIndex..<newline)
            inputBuffer.removeSubrange(inputBuffer.startIndex...newline)
            if let message = jsonObject(line) { autoreleasepool { engine.handleCommand(message) } }
        }
    }
}

signal(SIGTERM, SIG_IGN)
signal(SIGINT, SIG_IGN)
let terminationSources: [DispatchSourceSignal] = [SIGTERM, SIGINT].map { number in
    let source = DispatchSource.makeSignalSource(signal: number, queue: .main)
    source.setEventHandler { engine.shutdown() }
    source.resume()
    return source
}

// For the log of a session: how the Wi-Fi is doing, every half minute while
// someone is connected (signal and the speed the radio sends at).
let wifiTimer = DispatchSource.makeTimerSource(queue: .global(qos: .utility))
wifiTimer.schedule(deadline: .now() + 5, repeating: 30)
wifiTimer.setEventHandler {
    guard engine.server.connectionCount > 0, let line = wifiReport() else { return }
    logLine(line)
}
wifiTimer.resume()

emit(["ev": "ready", "version": engineVersion])
RunLoop.main.run()
