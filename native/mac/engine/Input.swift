// Mouse and keyboard injection via CGEvent. Requires Accessibility permission
// for the app that launched the engine.
//
// Events (JSON from the viewer):
//   {"t":"mm","d":<displayId>,"x":0..1,"y":0..1}   absolute move within a display
//   {"t":"md","b":0|1|2|3|4,"d":..,"x":..,"y":..}   button down (position optional)
//   {"t":"mu","b":...}                              button up
//   {"t":"sc","dx":<px>,"dy":<px>}                  scroll, pixel deltas
//   {"t":"kd","k":<macKeycode>,"r":0|1}             key down (r = autorepeat)
//   {"t":"ku","k":<macKeycode>}                     key up
//   {"t":"reset"}                                   release everything
//
// Positions are absolute, so the Mac never applies its own pointer acceleration
// on top of the client's: the pointer lands exactly where the client drew it.

import Foundation
import CoreGraphics
import ApplicationServices

final class InputInjector {
    private let queue = DispatchQueue(label: "warp.input", qos: .userInteractive)
    private var position = CGPoint(x: 100, y: 100)
    private var buttonDown = [Bool](repeating: false, count: 5)
    private var flags = CGEventFlags()
    private var clickCount = 1
    private var lastClickTime: TimeInterval = 0
    private var lastClickPosition = CGPoint.zero
    private var lastClickButton = -1
    private let source = CGEventSource(stateID: .hidSystemState)

    /// Display that most recently received pointer input (the one in use).
    let focusedDisplay = Atomic<CGDirectDisplayID>(0)

    var trusted: Bool { return AXIsProcessTrusted() }

    func handle(_ m: [String: Any]) {
        queue.async { [weak self] in self?.apply(m) }
    }

    private func apply(_ m: [String: Any]) {
        guard let t = m.string("t") else { return }
        switch t {
        case "mm": move(m)
        case "md": button(m, down: true)
        case "mu": button(m, down: false)
        case "sc": scroll(m)
        case "kd": key(m, down: true)
        case "ku": key(m, down: false)
        case "reset": reset()
        default: break
        }
    }

    private func setPosition(_ m: [String: Any]) -> CGPoint? {
        guard let nx = m.double("x"), let ny = m.double("y") else { return nil }
        let display = CGDirectDisplayID(m.int("d") ?? 0)
        var bounds = CGDisplayBounds(display)
        if bounds.isEmpty { bounds = CGDisplayBounds(CGMainDisplayID()) }
        if display != 0 { focusedDisplay.set(display) }
        let previous = position
        position = CGPoint(x: bounds.origin.x + nx * bounds.size.width,
                           y: bounds.origin.y + ny * bounds.size.height)
        return previous
    }

    private func mouseButton(_ b: Int) -> CGMouseButton {
        switch b {
        case 0: return .left
        case 2: return .right
        default: return CGMouseButton(rawValue: UInt32(b == 1 ? 2 : b)) ?? .center
        }
    }

    private func post(_ type: CGEventType, button: CGMouseButton, delta: CGPoint? = nil, number: Int? = nil) {
        guard let ev = CGEvent(mouseEventSource: source, mouseType: type,
                               mouseCursorPosition: position, mouseButton: button) else { return }
        ev.flags = flags
        if type != .mouseMoved {
            ev.setIntegerValueField(.mouseEventClickState, value: Int64(clickCount))
        }
        if let n = number {
            ev.setIntegerValueField(.mouseEventButtonNumber, value: Int64(n))
        }
        // Some apps (3D viewports, games) read deltas rather than positions.
        if let d = delta {
            ev.setIntegerValueField(.mouseEventDeltaX, value: Int64(d.x.rounded()))
            ev.setIntegerValueField(.mouseEventDeltaY, value: Int64(d.y.rounded()))
        }
        ev.post(tap: .cghidEventTap)
    }

    private func move(_ m: [String: Any]) {
        guard let previous = setPosition(m) else { return }
        let delta = CGPoint(x: position.x - previous.x, y: position.y - previous.y)
        if buttonDown[0] { post(.leftMouseDragged, button: .left, delta: delta) }
        else if buttonDown[2] { post(.rightMouseDragged, button: .right, delta: delta) }
        else if let other = [1, 3, 4].first(where: { buttonDown[$0] }) {
            post(.otherMouseDragged, button: mouseButton(other), delta: delta, number: other == 1 ? 2 : other)
        } else { post(.mouseMoved, button: .left, delta: delta) }
    }

    private func button(_ m: [String: Any], down: Bool) {
        let b = m.int("b") ?? 0
        guard b >= 0 && b < buttonDown.count else { return }
        // The viewer carries the pointer position on the button event so the
        // press lands exactly where it happened, with no race against a move.
        _ = setPosition(m)
        if buttonDown[b] == down { return }
        buttonDown[b] = down

        if down {
            let now = Date.timeIntervalSinceReferenceDate
            let dx = position.x - lastClickPosition.x, dy = position.y - lastClickPosition.y
            if b == lastClickButton && now - lastClickTime < 0.4 && dx * dx + dy * dy < 25 {
                clickCount += 1
            } else {
                clickCount = 1
            }
            lastClickTime = now
            lastClickPosition = position
            lastClickButton = b
        }

        switch b {
        case 0: post(down ? .leftMouseDown : .leftMouseUp, button: .left)
        case 2: post(down ? .rightMouseDown : .rightMouseUp, button: .right)
        default:
            post(down ? .otherMouseDown : .otherMouseUp, button: mouseButton(b), number: b == 1 ? 2 : b)
        }
    }

    private func scroll(_ m: [String: Any]) {
        let dx = Int32(max(-10_000, min(10_000, m.int("dx") ?? 0)))
        let dy = Int32(max(-10_000, min(10_000, m.int("dy") ?? 0)))
        guard dx != 0 || dy != 0,
              let ev = CGEvent(scrollWheelEvent2Source: source, units: .pixel,
                               wheelCount: 2, wheel1: -dy, wheel2: -dx, wheel3: 0) else { return }
        ev.flags = flags
        ev.location = position
        ev.post(tap: .cghidEventTap)
    }

    private func updateFlags(_ keycode: Int, down: Bool) {
        var bit = CGEventFlags()
        switch keycode {
        case 56, 60: bit = .maskShift
        case 59, 62: bit = .maskControl
        case 58, 61: bit = .maskAlternate
        case 55, 54: bit = .maskCommand
        case 63: bit = .maskSecondaryFn
        default: return
        }
        if down { flags.insert(bit) } else { flags.remove(bit) }
    }

    private var keysDown = Set<Int>()

    private func key(_ m: [String: Any], down: Bool) {
        guard let k = m.int("k"), k >= 0, k <= 0xFFFF else { return }
        updateFlags(k, down: down)
        if down { keysDown.insert(k) } else { keysDown.remove(k) }
        guard let ev = CGEvent(keyboardEventSource: source, virtualKey: CGKeyCode(k), keyDown: down) else { return }
        ev.flags = flags
        if down && m.bool("r") {
            ev.setIntegerValueField(.keyboardEventAutorepeat, value: 1)
        }
        ev.post(tap: .cghidEventTap)
    }

    /// Releases every held key and button (client disconnected or lost focus
    /// mid-press), so nothing stays stuck down on the Mac.
    private func reset() {
        for b in 0..<buttonDown.count where buttonDown[b] {
            button(["b": b], down: false)
        }
        for k in keysDown {
            updateFlags(k, down: false)
            if let ev = CGEvent(keyboardEventSource: source, virtualKey: CGKeyCode(k), keyDown: false) {
                ev.flags = flags
                ev.post(tap: .cghidEventTap)
            }
        }
        keysDown.removeAll()
        flags = CGEventFlags()
    }
}
