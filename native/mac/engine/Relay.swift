// `warp-host relay <port>`: carries one client connection to the engine.
//
// macOS's firewall asks permission per program, so the Warp app is the one
// that accepts connections from the network. It used to copy every byte
// between the client and the engine itself, on a thread of the Electron app:
// an ordinary-priority thread in a large program that macOS may slow down
// when its window is not showing, with traffic the network treats like any
// download. The app now hands each accepted connection (as file descriptor 3)
// to this small program instead, which copies on two threads of the highest
// priority, marks the connection as live picture and sound so it goes out
// ahead of other traffic from this Mac, and holds a few hundred kilobytes of
// memory that are always in use, so they are not paged out when the Mac runs
// short.

import Foundation
import Darwin

private let relayClient: Int32 = 3
private let soNetServiceType: Int32 = 0x1116   // SO_NET_SERVICE_TYPE
private let netServiceTypeRV: Int32 = 5        // responsive multimedia audio/video

private func setOption(_ fd: Int32, _ level: Int32, _ name: Int32, _ value: Int32) {
    var v = value
    _ = setsockopt(fd, level, name, &v, socklen_t(MemoryLayout<Int32>.size))
}

/// Copies until either side closes. Returns false if nothing ever came in.
private func pump(from: Int32, to: Int32, first: (() -> Void)?) -> Bool {
    let size = 256 * 1024
    let buffer = UnsafeMutableRawPointer.allocate(byteCount: size, alignment: 16)
    defer { buffer.deallocate() }
    var any = false
    while true {
        let n = read(from, buffer, size)
        if n == 0 { return any }
        if n < 0 { if errno == EINTR { continue }; return any }
        if !any { any = true; first?() }
        var sent = 0
        while sent < n {
            let w = write(to, buffer + sent, n - sent)
            if w < 0 { if errno == EINTR { continue }; return any }
            sent += w
        }
    }
}

/// What the system itself knows about the connection to the client, for the
/// log of a session: packets it had to send again, what is still waiting to
/// go out, how long a round trip takes. Looked at five times a second,
/// written every five seconds (only for a connection that carried something).
private func watchLink() {
    var lastSent: UInt64 = 0, lastResentPackets: UInt64 = 0, lastResentBytes: UInt64 = 0
    var smallestWindow = UInt32.max, mostWaiting: UInt32 = 0, longestTrip: UInt32 = 0, longestTimer: UInt32 = 0
    var looks = 0
    while true {
        usleep(200_000)
        var info = tcp_connection_info()
        var length = socklen_t(MemoryLayout<tcp_connection_info>.size)
        guard getsockopt(relayClient, IPPROTO_TCP, TCP_CONNECTION_INFO, &info, &length) == 0 else { return }
        smallestWindow = min(smallestWindow, info.tcpi_snd_cwnd)
        mostWaiting = max(mostWaiting, info.tcpi_snd_sbbytes)
        longestTrip = max(longestTrip, info.tcpi_rttcur)
        longestTimer = max(longestTimer, info.tcpi_rto)
        looks += 1
        guard looks >= 25 else { continue }
        let sent = info.tcpi_txbytes &- lastSent
        let resentPackets = info.tcpi_txretransmitpackets &- lastResentPackets
        let resentBytes = info.tcpi_txretransmitbytes &- lastResentBytes
        if sent > 100_000 || resentPackets > 0 {
            let line = String(format: "tcp %.1f Mbit/s: %llu packets sent again (%llu KB), at most %u KB waiting to go out, round trip %u ms (longest %u), resend timer up to %u ms, smallest sending window %u KB\n",
                              Double(sent) * 8 / 5_000_000, resentPackets, resentBytes / 1024, mostWaiting / 1024,
                              info.tcpi_srtt, longestTrip, longestTimer, smallestWindow / 1024)
            _ = line.withCString { write(1, $0, strlen($0)) }
        }
        lastSent = info.tcpi_txbytes; lastResentPackets = info.tcpi_txretransmitpackets; lastResentBytes = info.tcpi_txretransmitbytes
        smallestWindow = .max; mostWaiting = 0; longestTrip = 0; longestTimer = 0; looks = 0
    }
}

/// Runs the relay and never returns, if this process was started as one.
func runRelayIfAsked() {
    let args = CommandLine.arguments
    guard args.count >= 3, args[1] == "relay" else { return }
    guard let port = UInt16(args[2]), port > 0 else { exit(2) }

    signal(SIGPIPE, SIG_IGN)
    // The app's end of this socket was non-blocking; the flag travels with it.
    let flags = fcntl(relayClient, F_GETFL)
    guard flags >= 0 else { exit(2) }
    _ = fcntl(relayClient, F_SETFL, flags & ~O_NONBLOCK)
    setOption(relayClient, IPPROTO_TCP, TCP_NODELAY, 1)
    setOption(relayClient, SOL_SOCKET, SO_KEEPALIVE, 1)
    setOption(relayClient, IPPROTO_TCP, TCP_KEEPALIVE, 10)
    setOption(relayClient, SOL_SOCKET, soNetServiceType, netServiceTypeRV)

    let engine = socket(AF_INET, SOCK_STREAM, 0)
    guard engine >= 0 else { exit(2) }
    setOption(engine, IPPROTO_TCP, TCP_NODELAY, 1)
    var address = sockaddr_in()
    address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
    address.sin_family = sa_family_t(AF_INET)
    address.sin_port = port.bigEndian
    address.sin_addr.s_addr = inet_addr("127.0.0.1")
    let connected = withUnsafePointer(to: &address) {
        $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { connect(engine, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) }
    }
    guard connected == 0 else { exit(2) }

    // No timer coalescing, no App Nap, for as long as this connection lives.
    let activity = ProcessInfo.processInfo.beginActivity(options: [.userInitiated, .latencyCritical], reason: "Warp connection")

    // A client says something at once (it asks for a WebSocket). If nothing
    // arrives at all, the app wants to know, and goes back to copying itself.
    var heard = pollfd(fd: relayClient, events: Int16(POLLIN), revents: 0)
    if poll(&heard, 1, 5000) <= 0 { exit(3) }

    let finish: (Int32) -> Void = { code in
        shutdown(relayClient, SHUT_RDWR); shutdown(engine, SHUT_RDWR)
        ProcessInfo.processInfo.endActivity(activity)
        exit(code)
    }
    let down = Thread {
        _ = pump(from: engine, to: relayClient, first: nil)
        finish(0)
    }
    down.qualityOfService = .userInteractive
    down.name = "warp.relay.down"
    down.start()
    let up = Thread {
        // Tells the app this connection carries data (one byte on stdout).
        let any = pump(from: relayClient, to: engine, first: { _ = "1\n".withCString { write(1, $0, 2) } })
        finish(any ? 0 : 3)
    }
    up.qualityOfService = .userInteractive
    up.name = "warp.relay.up"
    up.start()
    let watcher = Thread { watchLink() }
    watcher.qualityOfService = .utility
    watcher.start()
    while true { sleep(3600) }
}
