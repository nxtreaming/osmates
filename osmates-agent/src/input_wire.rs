// The input connection's events (ADR-0175): the host is untrusted, so one its devices don't have ends the connection.

use std::ops::RangeInclusive;

pub const EVENT: usize = 8;

pub const EV_SYN: u16 = 0x00;
pub const EV_KEY: u16 = 0x01;
pub const EV_REL: u16 = 0x02;
pub const EV_ABS: u16 = 0x03;
pub const EV_LED: u16 = 0x11;
pub const EV_REP: u16 = 0x14;
pub const SYN_REPORT: u16 = 0;

// Every key code below the buttons, as the host's table of the HID keyboard page gives them.
pub const KEYS: RangeInclusive<u16> = 1..=248;
// BTN_LEFT, BTN_RIGHT, BTN_MIDDLE, BTN_SIDE and BTN_EXTRA.
pub const BUTTONS: RangeInclusive<u16> = 0x110..=0x114;
pub const REL_HWHEEL: u16 = 0x06;
pub const REL_WHEEL: u16 = 0x08;
pub const REL_WHEEL_HI_RES: u16 = 0x0b;
pub const REL_HWHEEL_HI_RES: u16 = 0x0c;
pub const ABS_X: u16 = 0x00;
pub const ABS_Y: u16 = 0x01;
pub const TABLET_MAX: i32 = 32767;
// A wheel event's most notches, a scroll's as the host takes them, at 120 units each in high resolution.
pub const MOST_NOTCHES: i32 = 1000;
pub const UNITS_PER_NOTCH: i32 = 120;
// The lights the keyboard has: Num Lock, Caps Lock, Scroll Lock, Compose and Kana.
pub const LIGHTS: RangeInclusive<u16> = 0..=4;
pub const LED_MAX: u16 = 0x0f;

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct Event {
    pub kind: u16,
    pub code: u16,
    pub value: i32,
}

impl Event {
    pub fn new(kind: u16, code: u16, value: i32) -> Event {
        Event { kind, code, value }
    }

    pub fn report() -> Event {
        Event::new(EV_SYN, SYN_REPORT, 0)
    }

    pub fn from_bytes(bytes: [u8; EVENT]) -> Event {
        Event {
            kind: u16::from_le_bytes([bytes[0], bytes[1]]),
            code: u16::from_le_bytes([bytes[2], bytes[3]]),
            value: i32::from_le_bytes([bytes[4], bytes[5], bytes[6], bytes[7]]),
        }
    }

    pub fn to_bytes(self) -> [u8; EVENT] {
        let mut bytes = [0; EVENT];
        bytes[0..2].copy_from_slice(&self.kind.to_le_bytes());
        bytes[2..4].copy_from_slice(&self.code.to_le_bytes());
        bytes[4..8].copy_from_slice(&self.value.to_le_bytes());
        bytes
    }
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Device {
    Keyboard,
    Tablet,
}

// Where one of the host's events goes; SYN_REPORT goes to every device written since the last one.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Route {
    To(Device),
    Report,
}

pub fn route(event: Event) -> Result<Route, String> {
    let fits = match event.kind {
        EV_SYN => event.code == SYN_REPORT && event.value == 0,
        EV_KEY => {
            (event.value == 0 || event.value == 1)
                && (KEYS.contains(&event.code) || BUTTONS.contains(&event.code))
        }
        EV_REL => {
            let most = match event.code {
                REL_WHEEL | REL_HWHEEL => MOST_NOTCHES,
                REL_WHEEL_HI_RES | REL_HWHEEL_HI_RES => MOST_NOTCHES * UNITS_PER_NOTCH,
                _ => 0,
            };
            event.value != 0 && event.value.unsigned_abs() <= most.unsigned_abs()
        }
        EV_ABS => {
            (event.code == ABS_X || event.code == ABS_Y) && (0..=TABLET_MAX).contains(&event.value)
        }
        _ => false,
    };
    if !fits {
        return Err(format!(
            "an input event the devices don't have: type {}, code {}, value {}",
            event.kind, event.code, event.value
        ));
    }
    Ok(match event.kind {
        EV_SYN => Route::Report,
        EV_KEY if KEYS.contains(&event.code) => Route::To(Device::Keyboard),
        _ => Route::To(Device::Tablet),
    })
}

// Whole events from the bytes as they arrive; a part of one waits for its rest.
#[derive(Debug, Default)]
pub struct Inbox {
    partial: Vec<u8>,
}

impl Inbox {
    pub fn push(&mut self, bytes: &[u8]) -> Vec<Event> {
        self.partial.extend_from_slice(bytes);
        let whole = self.partial.len() / EVENT * EVENT;
        let events = self.partial[..whole]
            .as_chunks::<EVENT>()
            .0
            .iter()
            .map(|chunk| Event::from_bytes(*chunk))
            .collect();
        self.partial.drain(..whole);
        events
    }

    pub fn waiting(&self) -> usize {
        self.partial.len()
    }
}

// What a connection pressed and has yet to let go, which its end lets go.
#[derive(Debug, Default)]
pub struct Held {
    keys: Vec<u16>,
    buttons: Vec<u16>,
}

impl Held {
    // A routed event's key or button.
    pub fn note(&mut self, event: Event) {
        if event.kind != EV_KEY {
            return;
        }
        let pressed = if KEYS.contains(&event.code) {
            &mut self.keys
        } else {
            &mut self.buttons
        };
        pressed.retain(|&code| code != event.code);
        if event.value == 1 {
            pressed.push(event.code);
        }
    }

    pub fn is_empty(&self) -> bool {
        self.keys.is_empty() && self.buttons.is_empty()
    }

    // Each device's releases, ended by SYN_REPORT, newest press first.
    pub fn releases(&mut self) -> Vec<(Device, Vec<Event>)> {
        let mut releases = Vec::new();
        for (device, pressed) in [
            (Device::Keyboard, std::mem::take(&mut self.keys)),
            (Device::Tablet, std::mem::take(&mut self.buttons)),
        ] {
            if pressed.is_empty() {
                continue;
            }
            let mut events: Vec<Event> = pressed
                .iter()
                .rev()
                .map(|&code| Event::new(EV_KEY, code, 0))
                .collect();
            events.push(Event::report());
            releases.push((device, events));
        }
        releases
    }
}

// A change of the lights as the host reads it: each light the keyboard has, on or off, then SYN_REPORT.
pub fn lights_message(lit: &[bool; 5]) -> Vec<u8> {
    let mut bytes = Vec::with_capacity(EVENT * 6);
    for (code, on) in LIGHTS.zip(lit.iter()) {
        bytes.extend_from_slice(&Event::new(EV_LED, code, i32::from(*on)).to_bytes());
    }
    bytes.extend_from_slice(&Event::report().to_bytes());
    bytes
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn an_event_is_virtio_inputs_eight_bytes() {
        let event = Event::new(EV_KEY, 30, 1);
        assert_eq!(event.to_bytes(), [1, 0, 30, 0, 1, 0, 0, 0]);
        assert_eq!(Event::from_bytes(event.to_bytes()), event);
        let wheel = Event::new(EV_REL, REL_WHEEL_HI_RES, -360);
        assert_eq!(wheel.to_bytes(), [2, 0, 0x0b, 0, 0x98, 0xfe, 0xff, 0xff]);
        assert_eq!(Event::from_bytes(wheel.to_bytes()), wheel);
    }

    #[test]
    fn keys_go_to_the_keyboard_and_the_rest_to_the_tablet() {
        assert_eq!(
            route(Event::new(EV_KEY, 30, 1)),
            Ok(Route::To(Device::Keyboard))
        );
        assert_eq!(
            route(Event::new(EV_KEY, 248, 0)),
            Ok(Route::To(Device::Keyboard))
        );
        assert_eq!(
            route(Event::new(EV_KEY, 0x110, 1)),
            Ok(Route::To(Device::Tablet))
        );
        assert_eq!(
            route(Event::new(EV_ABS, ABS_Y, TABLET_MAX)),
            Ok(Route::To(Device::Tablet))
        );
        assert_eq!(
            route(Event::new(EV_REL, REL_WHEEL, -3)),
            Ok(Route::To(Device::Tablet))
        );
        assert_eq!(
            route(Event::new(EV_REL, REL_HWHEEL_HI_RES, 120_000)),
            Ok(Route::To(Device::Tablet))
        );
        assert_eq!(route(Event::report()), Ok(Route::Report));
    }

    #[test]
    fn refuses_what_the_devices_dont_have() {
        for event in [
            Event::new(EV_KEY, 0, 1),
            Event::new(EV_KEY, 249, 1),
            Event::new(EV_KEY, 0x115, 1),
            Event::new(EV_KEY, 30, 2),
            Event::new(EV_KEY, 30, -1),
            Event::new(EV_ABS, ABS_X, -1),
            Event::new(EV_ABS, ABS_X, TABLET_MAX + 1),
            Event::new(EV_ABS, 0x2f, 0),
            Event::new(EV_REL, REL_WHEEL, 0),
            Event::new(EV_REL, REL_WHEEL, MOST_NOTCHES + 1),
            Event::new(EV_REL, REL_WHEEL_HI_RES, i32::MIN),
            Event::new(EV_REL, 0x00, 5),
            Event::new(EV_SYN, 3, 0),
            Event::new(EV_SYN, SYN_REPORT, 1),
            Event::new(EV_LED, 1, 1),
            Event::new(EV_REP, 0, 250),
            Event::new(0x15, 0, 0),
        ] {
            assert!(route(event).is_err(), "{event:?}");
        }
    }

    #[test]
    fn an_event_in_parts_waits_for_its_rest() {
        let mut inbox = Inbox::default();
        let bytes = [
            Event::new(EV_KEY, 30, 1).to_bytes(),
            Event::report().to_bytes(),
        ]
        .concat();
        assert!(inbox.push(&bytes[..5]).is_empty());
        assert_eq!(inbox.waiting(), 5);
        assert_eq!(inbox.push(&bytes[5..12]), vec![Event::new(EV_KEY, 30, 1)]);
        assert_eq!(inbox.push(&bytes[12..]), vec![Event::report()]);
        assert_eq!(inbox.waiting(), 0);
    }

    #[test]
    fn the_end_lets_go_of_what_is_still_down() {
        let mut held = Held::default();
        for event in [
            Event::new(EV_KEY, 42, 1),
            Event::new(EV_KEY, 30, 1),
            Event::new(EV_KEY, 30, 0),
            Event::new(EV_KEY, 0x110, 1),
            Event::new(EV_ABS, ABS_X, 5),
            Event::new(EV_KEY, 29, 1),
        ] {
            held.note(event);
        }
        assert_eq!(
            held.releases(),
            vec![
                (
                    Device::Keyboard,
                    vec![
                        Event::new(EV_KEY, 29, 0),
                        Event::new(EV_KEY, 42, 0),
                        Event::report()
                    ]
                ),
                (
                    Device::Tablet,
                    vec![Event::new(EV_KEY, 0x110, 0), Event::report()]
                ),
            ]
        );
        assert!(held.is_empty());
        assert!(held.releases().is_empty());
    }

    #[test]
    fn the_lights_go_as_one_change() {
        let bytes = lights_message(&[false, true, false, false, false]);
        let events: Vec<Event> = Inbox::default().push(&bytes);
        assert_eq!(
            events,
            vec![
                Event::new(EV_LED, 0, 0),
                Event::new(EV_LED, 1, 1),
                Event::new(EV_LED, 2, 0),
                Event::new(EV_LED, 3, 0),
                Event::new(EV_LED, 4, 0),
                Event::report(),
            ]
        );
    }
}
