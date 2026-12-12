// The media server: a WebSocket listener (Network.framework) the client's
// viewer windows connect to directly. One connection per screen carries video
// out and input in; a separate connection carries audio, so a large video
// frame can never delay sound.

import Foundation
import Network

final class ClientConnection {
    let nw: NWConnection
    let id: Int
    private let pending = Atomic<Int>(0)
    private var closed = Atomic<Bool>(false)

    var onText: (([String: Any]) -> Void)?
    var onBinary: ((Data) -> Void)?
    var onClose: (() -> Void)?
    /// Set by the server, which owns the connection until it ends.
    fileprivate var onFinish: (() -> Void)?

    private static let nextID = Atomic<Int>(1)

    init(_ nw: NWConnection) {
        self.nw = nw
        self.id = ClientConnection.nextID.mutate { v -> Int in let r = v; v += 1; return r }
    }

    /// Bytes handed to the socket that it has not accepted yet.
    var pendingBytes: Int { return pending.get() }

    var remoteDescription: String {
        if case let .hostPort(host, _) = nw.endpoint { return "\(host)" }
        return "\(nw.endpoint)"
    }

    func start(queue: DispatchQueue) {
        nw.stateUpdateHandler = { [weak self] state in
            switch state {
            case .failed, .cancelled: self?.finish()
            default: break
            }
        }
        nw.start(queue: queue)
        receive()
    }

    private func receive() {
        nw.receiveMessage { [weak self] data, context, _, error in
            guard let self = self else { return }
            if error != nil { self.finish(); return }
            let meta = context?.protocolMetadata(definition: NWProtocolWebSocket.definition)
                as? NWProtocolWebSocket.Metadata
            if let meta = meta, let data = data {
                switch meta.opcode {
                case .text:
                    if let obj = jsonObject(data) { self.onText?(obj) }
                case .binary:
                    self.onBinary?(data)
                case .close:
                    self.finish()
                    return
                default:
                    break
                }
            } else if meta == nil {
                // Not a WebSocket message: the other end closed the socket
                // without saying goodbye.
                self.finish()
                return
            }
            self.receive()
        }
    }

    func sendBinary(_ data: Data) {
        send(data, opcode: .binary)
    }

    func sendJSON(_ obj: [String: Any]) {
        guard let data = try? JSONSerialization.data(withJSONObject: obj) else { return }
        send(data, opcode: .text)
    }

    private func send(_ data: Data, opcode: NWProtocolWebSocket.Opcode) {
        if closed.get() { return }
        let meta = NWProtocolWebSocket.Metadata(opcode: opcode)
        let context = NWConnection.ContentContext(identifier: "msg", metadata: [meta])
        let size = data.count
        pending.mutate { $0 += size }
        nw.send(content: data, contentContext: context, isComplete: true,
                completion: .contentProcessed { [weak self] _ in
            self?.pending.mutate { $0 -= size }
        })
    }

    func close() {
        if closed.get() { return }
        nw.cancel()
        finish()
    }

    private func finish() {
        let wasClosed = closed.mutate { v -> Bool in let r = v; v = true; return r }
        if wasClosed { return }
        nw.cancel()
        onClose?()
        onClose = nil
        onText = nil
        onBinary = nil
        onFinish?()
        onFinish = nil
    }
}

final class MediaServer {
    private var listener: NWListener?
    private let queue = DispatchQueue(label: "warp.net", qos: .userInteractive)
    private let connections = Atomic<[Int: ClientConnection]>([:])
    var onConnection: ((ClientConnection) -> Void)?
    /// How many clients are connected right now.
    var connectionCount: Int { return connections.get().count }

    /// `local`: only reachable from this Mac. The Warp app then relays the
    /// network side, so macOS never asks whether this helper may accept
    /// incoming connections.
    func start(port: UInt16, local: Bool = false) throws {
        let tcp = NWProtocolTCP.Options()
        tcp.noDelay = true
        tcp.enableKeepalive = true
        tcp.keepaliveIdle = 10
        let params = NWParameters(tls: nil, tcp: tcp)
        params.allowLocalEndpointReuse = true
        let ws = NWProtocolWebSocket.Options()
        ws.autoReplyPing = true
        ws.maximumMessageSize = 64 * 1024 * 1024
        params.defaultProtocolStack.applicationProtocols.insert(ws, at: 0)

        guard let nwPort = NWEndpoint.Port(rawValue: port) else {
            throw EngineError.message("invalid port")
        }
        let l: NWListener
        if local {
            params.requiredLocalEndpoint = NWEndpoint.hostPort(host: "127.0.0.1", port: nwPort)
            l = try NWListener(using: params)
        } else {
            l = try NWListener(using: params, on: nwPort)
        }
        l.newConnectionHandler = { [weak self] nw in
            guard let self = self else { return }
            let conn = ClientConnection(nw)
            self.connections.mutate { $0[conn.id] = conn }
            conn.onFinish = { [weak self] in
                self?.connections.mutate { $0[conn.id] = nil }
            }
            self.onConnection?(conn)
            conn.start(queue: self.queue)
        }
        l.stateUpdateHandler = { state in
            if case let .failed(err) = state {
                emit(["ev": "fatal", "msg": "media server failed: \(err)"])
            }
        }
        l.start(queue: queue)
        listener = l
    }

    func stop() {
        listener?.cancel()
        listener = nil
    }
}
