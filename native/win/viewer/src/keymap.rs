// A physical key on a PC keyboard (scan code, as Windows reports it) to the
// macOS virtual keycode the host injects. Same result as the web viewer's
// KeyboardEvent.code -> CODE_TO_MAC table in src/keymap.ts.

pub const TAB: u16 = 48;
pub const ESCAPE: u16 = 53;
pub const KEY_Q: u16 = 12;
pub const META_RIGHT: u16 = 54;
pub const META_LEFT: u16 = 55;
pub const SHIFT_LEFT: u16 = 56;
pub const ALT_LEFT: u16 = 58;
pub const CONTROL_LEFT: u16 = 59;
pub const SHIFT_RIGHT: u16 = 60;
pub const ALT_RIGHT: u16 = 61;
pub const CONTROL_RIGHT: u16 = 62;

const VK_PAUSE: u32 = 0x13;
const VK_NUMLOCK: u32 = 0x90;

/// `scan` is the set-1 scan code without prefix, `extended` whether it came
/// with the E0 prefix, `vk` the Windows virtual key (only used to tell Pause
/// and Num Lock apart, which share a scan code).
pub fn mac_keycode(scan: u32, extended: bool, vk: u32) -> Option<u16> {
    if vk == VK_PAUSE { return None; }
    if vk == VK_NUMLOCK { return Some(71); }
    let code = if extended {
        match scan {
            0x1c => 76,  // NumpadEnter
            0x1d => CONTROL_RIGHT,
            0x20 => 74,  // AudioVolumeMute
            0x2e => 73,  // AudioVolumeDown
            0x30 => 72,  // AudioVolumeUp
            0x35 => 75,  // NumpadDivide
            0x38 => ALT_RIGHT,
            0x47 => 115, // Home
            0x48 => 126, // ArrowUp
            0x49 => 116, // PageUp
            0x4b => 123, // ArrowLeft
            0x4d => 124, // ArrowRight
            0x4f => 119, // End
            0x50 => 125, // ArrowDown
            0x51 => 121, // PageDown
            0x52 => 114, // Insert
            0x53 => 117, // Delete
            0x5b => META_LEFT,
            0x5c => META_RIGHT,
            0x5d => 110, // ContextMenu
            _ => return None,
        }
    } else {
        match scan {
            0x01 => ESCAPE,
            0x02 => 18, 0x03 => 19, 0x04 => 20, 0x05 => 21, 0x06 => 23, // Digit1..5
            0x07 => 22, 0x08 => 26, 0x09 => 28, 0x0a => 25, 0x0b => 29, // Digit6..0
            0x0c => 27,  // Minus
            0x0d => 24,  // Equal
            0x0e => 51,  // Backspace
            0x0f => TAB,
            0x10 => KEY_Q, 0x11 => 13, 0x12 => 14, 0x13 => 15, 0x14 => 17, // Q W E R T
            0x15 => 16, 0x16 => 32, 0x17 => 34, 0x18 => 31, 0x19 => 35,    // Y U I O P
            0x1a => 33,  // BracketLeft
            0x1b => 30,  // BracketRight
            0x1c => 36,  // Enter
            0x1d => CONTROL_LEFT,
            0x1e => 0, 0x1f => 1, 0x20 => 2, 0x21 => 3, 0x22 => 5,   // A S D F G
            0x23 => 4, 0x24 => 38, 0x25 => 40, 0x26 => 37,           // H J K L
            0x27 => 41,  // Semicolon
            0x28 => 39,  // Quote
            0x29 => 50,  // Backquote
            0x2a => SHIFT_LEFT,
            0x2b => 42,  // Backslash
            0x2c => 6, 0x2d => 7, 0x2e => 8, 0x2f => 9, 0x30 => 11,  // Z X C V B
            0x31 => 45, 0x32 => 46,                                  // N M
            0x33 => 43,  // Comma
            0x34 => 47,  // Period
            0x35 => 44,  // Slash
            0x36 => SHIFT_RIGHT,
            0x37 => 67,  // NumpadMultiply
            0x38 => ALT_LEFT,
            0x39 => 49,  // Space
            0x3a => 57,  // CapsLock
            0x3b => 122, 0x3c => 120, 0x3d => 99, 0x3e => 118, 0x3f => 96, // F1..F5
            0x40 => 97, 0x41 => 98, 0x42 => 100, 0x43 => 101, 0x44 => 109, // F6..F10
            0x47 => 89, 0x48 => 91, 0x49 => 92,  // Numpad7 8 9
            0x4a => 78,  // NumpadSubtract
            0x4b => 86, 0x4c => 87, 0x4d => 88,  // Numpad4 5 6
            0x4e => 69,  // NumpadAdd
            0x4f => 83, 0x50 => 84, 0x51 => 85,  // Numpad1 2 3
            0x52 => 82,  // Numpad0
            0x53 => 65,  // NumpadDecimal
            0x56 => 10,  // IntlBackslash
            0x57 => 103, // F11
            0x58 => 111, // F12
            0x59 => 81,  // NumpadEqual
            0x64 => 105, 0x65 => 107, 0x66 => 113, 0x67 => 106, // F13..F16
            0x68 => 64, 0x69 => 79, 0x6a => 80, 0x6b => 90,     // F17..F20
            0x73 => 94,  // IntlRo
            0x7d => 93,  // IntlYen
            _ => return None,
        }
    };
    Some(code)
}

/// "Ctrl as Command": Ctrl acts as Command and the Windows key as Control.
pub fn swap_ctrl_cmd(code: u16) -> u16 {
    match code {
        CONTROL_LEFT => META_LEFT,
        CONTROL_RIGHT => META_RIGHT,
        META_LEFT => CONTROL_LEFT,
        META_RIGHT => CONTROL_RIGHT,
        other => other,
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn matches_the_web_viewer_table() {
        // A sample of src/keymap.ts: KeyA, KeyC, Digit5, Enter, ArrowLeft, MetaLeft, NumpadEnter, F1.
        assert_eq!(mac_keycode(0x1e, false, 0x41), Some(0));
        assert_eq!(mac_keycode(0x2e, false, 0x43), Some(8));
        assert_eq!(mac_keycode(0x06, false, 0x35), Some(23));
        assert_eq!(mac_keycode(0x1c, false, 0x0d), Some(36));
        assert_eq!(mac_keycode(0x4b, true, 0x25), Some(123));
        assert_eq!(mac_keycode(0x5b, true, 0x5b), Some(55));
        assert_eq!(mac_keycode(0x1c, true, 0x0d), Some(76));
        assert_eq!(mac_keycode(0x3b, false, 0x70), Some(122));
        // Num Lock and Pause share scan code 0x45.
        assert_eq!(mac_keycode(0x45, true, VK_NUMLOCK), Some(71));
        assert_eq!(mac_keycode(0x45, false, VK_PAUSE), None);
    }

    #[test]
    fn swaps_both_ways() {
        assert_eq!(swap_ctrl_cmd(CONTROL_LEFT), META_LEFT);
        assert_eq!(swap_ctrl_cmd(META_RIGHT), CONTROL_RIGHT);
        assert_eq!(swap_ctrl_cmd(KEY_Q), KEY_Q);
    }
}
