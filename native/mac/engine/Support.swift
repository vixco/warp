// Shared plumbing for the Warp host engine: the stdout event channel to the
// Electron main process, a monotonic clock, and small JSON helpers.

import Foundation

let engineVersion = 2

private let stdoutLock = NSLock()

/// Writes one JSON object as a line on stdout (the channel back to Electron).
func emit(_ obj: [String: Any]) {
    guard let data = try? JSONSerialization.data(withJSONObject: obj) else { return }
    stdoutLock.lock()
    FileHandle.standardOutput.write(data)
    FileHandle.standardOutput.write(Data([0x0a]))
    stdoutLock.unlock()
}

func logLine(_ msg: String) {
    emit(["ev": "log", "msg": msg])
}

/// Microseconds on the same clock ScreenCaptureKit stamps frames with.
func nowMicros() -> UInt64 {
    return clock_gettime_nsec_np(CLOCK_UPTIME_RAW) / 1000
}

func jsonObject(_ data: Data) -> [String: Any]? {
    return (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
}

extension Dictionary where Key == String, Value == Any {
    func int(_ key: String) -> Int? {
        if let n = self[key] as? NSNumber { return n.intValue }
        if let s = self[key] as? String { return Int(s) }
        return nil
    }
    func double(_ key: String) -> Double? {
        if let n = self[key] as? NSNumber { return n.doubleValue }
        if let s = self[key] as? String { return Double(s) }
        return nil
    }
    func string(_ key: String) -> String? {
        return self[key] as? String
    }
    func bool(_ key: String) -> Bool {
        if let n = self[key] as? NSNumber { return n.boolValue }
        return false
    }
}

/// A tiny lock-protected box for values shared between dispatch queues.
final class Atomic<T> {
    private var value: T
    private let lock = NSLock()
    init(_ value: T) { self.value = value }
    func get() -> T { lock.lock(); defer { lock.unlock() }; return value }
    func set(_ v: T) { lock.lock(); value = v; lock.unlock() }
    @discardableResult
    func mutate<R>(_ fn: (inout T) -> R) -> R { lock.lock(); defer { lock.unlock() }; return fn(&value) }
}
