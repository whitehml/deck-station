//! The wired Xbox 360 ("XInput") USB gamepad protocol, platform-independent.
//!
//! The Logitech F310/F510/F710 in their **X** switch position, and wired Xbox
//! 360 pads, are vendor-class USB devices rather than HID gamepads. Windows and
//! Linux ship drivers for them; macOS does not, and Godot's macOS joypad stack
//! (IOKit HID, HIDAPI over IOKit, GameController) cannot see them. `usb_pads`
//! reads them straight off USB on macOS and decodes their reports here.

// Only the macOS reader calls most of this; elsewhere it is exercised by tests.
#![cfg_attr(not(target_os = "macos"), allow(dead_code))]

/// Interface class/subclass/protocol every wired XInput pad uses for input.
pub const XINPUT_CLASS: (u8, u8, u8) = (0xFF, 0x5D, 0x01);

/// Pads known to speak the wired XInput protocol, matched by VID/PID because an
/// unconfigured device lists no interfaces to match on yet.
pub const KNOWN_PADS: &[(u16, u16, &str)] = &[
    (0x045E, 0x028E, "Xbox 360 Controller"),
    (0x046D, 0xC21D, "Logitech Gamepad F310"),
    (0x046D, 0xC21E, "Logitech Gamepad F510"),
    (0x046D, 0xC21F, "Logitech Gamepad F710"),
];

/// `wButtons` bits, as laid out in bytes 2..4 of an input report.
pub mod button {
    pub const DPAD_UP: u16 = 0x0001;
    pub const DPAD_DOWN: u16 = 0x0002;
    pub const DPAD_LEFT: u16 = 0x0004;
    pub const DPAD_RIGHT: u16 = 0x0008;
    pub const START: u16 = 0x0010;
    pub const BACK: u16 = 0x0020;
    pub const LEFT_STICK: u16 = 0x0040;
    pub const RIGHT_STICK: u16 = 0x0080;
    pub const LEFT_BUMPER: u16 = 0x0100;
    pub const RIGHT_BUMPER: u16 = 0x0200;
    pub const GUIDE: u16 = 0x0400;
    pub const A: u16 = 0x1000;
    pub const B: u16 = 0x2000;
    pub const X: u16 = 0x4000;
    pub const Y: u16 = 0x8000;
}

/// One decoded input report, in Godot's conventions: sticks -1..1 with **up
/// negative** (XInput reports up positive), triggers 0..1.
#[derive(Debug, Clone, Copy, PartialEq)]
pub struct PadReport {
    pub buttons: u16,
    pub left_x: f32,
    pub left_y: f32,
    pub right_x: f32,
    pub right_y: f32,
    pub left_trigger: f32,
    pub right_trigger: f32,
}

impl PadReport {
    /// Axes in the order Godot's `JoyAxis` numbers them: LX, LY, RX, RY, LT, RT.
    pub fn axes(&self) -> [f32; 6] {
        [
            self.left_x,
            self.left_y,
            self.right_x,
            self.right_y,
            self.left_trigger,
            self.right_trigger,
        ]
    }
}

/// XInput `wButtons` bit -> Godot `JoyButton` index (A=0 .. DPAD_RIGHT=14).
const TO_GODOT: [(u16, u32); 15] = [
    (button::A, 0),
    (button::B, 1),
    (button::X, 2),
    (button::Y, 3),
    (button::BACK, 4),
    (button::GUIDE, 5),
    (button::START, 6),
    (button::LEFT_STICK, 7),
    (button::RIGHT_STICK, 8),
    (button::LEFT_BUMPER, 9),
    (button::RIGHT_BUMPER, 10),
    (button::DPAD_UP, 11),
    (button::DPAD_DOWN, 12),
    (button::DPAD_LEFT, 13),
    (button::DPAD_RIGHT, 14),
];

/// Re-packs `wButtons` so that bit `n` is Godot's `JoyButton` `n`, letting the
/// GDScript side replay it without its own copy of the XInput layout.
pub fn godot_buttons(buttons: u16) -> u32 {
    TO_GODOT
        .iter()
        .filter(|(bit, _)| buttons & bit != 0)
        .fold(0, |mask, (_, index)| mask | (1 << index))
}

pub fn is_xinput_interface(class: u8, subclass: u8, protocol: u8) -> bool {
    (class, subclass, protocol) == XINPUT_CLASS
}

pub fn known_pad_name(vendor_id: u16, product_id: u16) -> Option<&'static str> {
    KNOWN_PADS
        .iter()
        .find(|(v, p, _)| *v == vendor_id && *p == product_id)
        .map(|(_, _, name)| *name)
}

/// Decodes a 20-byte input report (message type 0x00). Other messages the pad
/// sends (LED status, rumble acks, headset) return `None`.
pub fn parse(report: &[u8]) -> Option<PadReport> {
    if report.len() < 14 || report[0] != 0x00 || report[1] < 0x14 {
        return None;
    }
    let stick = |i: usize| f32::from(i16::from_le_bytes([report[i], report[i + 1]])) / 32767.0;
    let axis = |v: f32| v.clamp(-1.0, 1.0);
    Some(PadReport {
        buttons: u16::from_le_bytes([report[2], report[3]]),
        left_trigger: f32::from(report[4]) / 255.0,
        right_trigger: f32::from(report[5]) / 255.0,
        left_x: axis(stick(6)),
        left_y: axis(-stick(8)),
        right_x: axis(stick(10)),
        right_y: axis(-stick(12)),
    })
}

#[cfg(test)]
mod tests {
    use super::*;

    fn report(buttons: u16, lt: u8, rt: u8, sticks: [i16; 4]) -> Vec<u8> {
        let mut r = vec![0x00, 0x14];
        r.extend_from_slice(&buttons.to_le_bytes());
        r.push(lt);
        r.push(rt);
        for s in sticks {
            r.extend_from_slice(&s.to_le_bytes());
        }
        r.extend_from_slice(&[0; 6]);
        r
    }

    #[test]
    fn decodes_buttons_triggers_and_sticks() {
        let r = parse(&report(
            button::A | button::START | button::DPAD_LEFT | button::RIGHT_BUMPER,
            255,
            0,
            [32767, 32767, -32768, 0],
        ))
        .unwrap();
        assert_eq!(
            r.buttons,
            button::A | button::START | button::DPAD_LEFT | button::RIGHT_BUMPER
        );
        assert!((r.left_trigger - 1.0).abs() < 1e-6);
        assert!(r.right_trigger.abs() < 1e-6);
        assert!((r.left_x - 1.0).abs() < 1e-6);
        // XInput up is positive; Godot up is negative.
        assert!((r.left_y + 1.0).abs() < 1e-6);
        // i16::MIN must not overflow and stays within range.
        assert!((r.right_x + 1.0).abs() < 1e-6);
        assert!(r.right_y.abs() < 1e-6);
        assert_eq!(r.axes()[0], r.left_x);
        assert_eq!(r.axes()[5], r.right_trigger);
    }

    #[test]
    fn repacks_buttons_into_godot_joybutton_order() {
        assert_eq!(godot_buttons(button::A), 1 << 0);
        assert_eq!(godot_buttons(button::Y), 1 << 3);
        assert_eq!(godot_buttons(button::START), 1 << 6);
        assert_eq!(godot_buttons(button::LEFT_BUMPER), 1 << 9);
        assert_eq!(godot_buttons(button::DPAD_RIGHT), 1 << 14);
        assert_eq!(
            godot_buttons(button::START | button::A),
            (1 << 6) | (1 << 0)
        );
        // Bit 0x0800 is unused by the protocol and must not leak through.
        assert_eq!(godot_buttons(0x0800), 0);
    }

    #[test]
    fn ignores_non_input_messages_and_short_reports() {
        assert_eq!(parse(&[0x01, 0x03, 0x06]), None); // LED status
        assert_eq!(parse(&[0x00, 0x14, 0, 0]), None);
        assert_eq!(parse(&[]), None);
    }

    #[test]
    fn matches_logitech_x_mode_and_the_xinput_interface() {
        assert_eq!(
            known_pad_name(0x046D, 0xC21D),
            Some("Logitech Gamepad F310")
        );
        // F310 in D mode is a plain HID pad that Godot already reads.
        assert_eq!(known_pad_name(0x046D, 0xC216), None);
        assert!(is_xinput_interface(0xFF, 0x5D, 0x01));
        assert!(!is_xinput_interface(0x03, 0x00, 0x00));
    }
}
