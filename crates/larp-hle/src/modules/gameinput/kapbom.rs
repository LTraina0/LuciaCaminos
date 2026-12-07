//! Physical WinMM fallback for the calibrated Kapbom USB `0810:0001` gamepad.
//!
//! Wraps any [`Source`] as a clean decorator: XInput and PlayStation HID keep
//! priority on their slots, while a connected `0810:0001` pad takes a free
//! host slot (preserving its previous slot when still free) and suppresses
//! host rumble calls on that slot.

use std::sync::Arc;
use std::sync::atomic::{AtomicUsize, Ordering};
#[cfg(windows)]
use std::time::{Duration, Instant};

#[cfg(windows)]
use windows_sys::Win32::Media::Multimedia::{
    JOY_RETURNBUTTONS, JOY_RETURNPOV, JOY_RETURNR, JOY_RETURNX, JOY_RETURNY, JOY_RETURNZ, JOYCAPSW,
    JOYINFOEX, joyGetDevCapsW, joyGetNumDevs, joyGetPosEx,
};

use super::{
    A, ACTIVITY, B, DOWN, HOST_PAD_USED, KeyState, LEFT, LEFT_SHOULDER, LEFT_STICK, MENU, PADS,
    PadState, RIGHT, RIGHT_SHOULDER, RIGHT_STICK, Rumbler, Source, UP, VIEW, X, Y, now,
};

#[cfg(windows)]
pub(super) const DEVICE_ID: (u16, u16) = (0x0810, 0x0001);

const NO_SLOT: usize = usize::MAX;

/// Whether a calibrated `0810:0001` pad is currently visible to WinMM.
#[cfg(windows)]
pub(super) fn present() -> bool {
    scan_slot().is_some()
}

#[cfg(not(windows))]
pub(super) fn present() -> bool {
    false
}

/// Decorates `inner` so a connected Kapbom `0810:0001` occupies a free pad slot.
pub(super) fn wrap(inner: Box<dyn Source>) -> Box<dyn Source> {
    Box::new(Wrapped::new(inner, Box::new(WinMmReader::default())))
}

trait PollPad: Send {
    fn read(&mut self) -> Option<PadState>;
}

#[derive(Default)]
struct WinMmReader {
    #[cfg(windows)]
    slot: Option<u32>,
    #[cfg(windows)]
    rescan: Option<Instant>,
}

impl PollPad for WinMmReader {
    #[cfg(windows)]
    fn read(&mut self) -> Option<PadState> {
        let now = Instant::now();
        if self.rescan.is_none_or(|t| now >= t) {
            self.rescan = Some(now + Duration::from_secs(1));
            let found = scan_slot();
            if found.is_some() && self.slot != found {
                tracing::info!(?found, "Kapbom USB 0810:0001 detected via WinMM");
            }
            self.slot = found;
        }
        let mut joy = JOYINFOEX {
            dwSize: size_of::<JOYINFOEX>() as u32,
            dwFlags: (JOY_RETURNX
                | JOY_RETURNY
                | JOY_RETURNZ
                | JOY_RETURNR
                | JOY_RETURNBUTTONS
                | JOY_RETURNPOV) as u32,
            ..Default::default()
        };
        // SAFETY: WinMM reads `dwSize` and `dwFlags`, then fills the remaining fields.
        if unsafe { joyGetPosEx(self.slot?, &mut joy) } != 0 {
            self.slot = None;
            return None;
        }
        Some(translate(&joy))
    }

    #[cfg(not(windows))]
    fn read(&mut self) -> Option<PadState> {
        None
    }
}

#[cfg(windows)]
fn scan_slot() -> Option<u32> {
    // SAFETY: `joyGetNumDevs` takes no arguments and returns the WinMM slot count.
    (0..unsafe { joyGetNumDevs() }).find(|&slot| {
        let mut caps = JOYCAPSW::default();
        // SAFETY: WinMM writes to a properly sized `JOYCAPSW`.
        let rc = unsafe { joyGetDevCapsW(slot as usize, &mut caps, size_of::<JOYCAPSW>() as u32) };
        rc == 0 && (caps.wMid, caps.wPid) == DEVICE_ID
    })
}

struct Wrapped {
    inner: Box<dyn Source>,
    reader: Box<dyn PollPad>,
    snapshot: [Option<PadState>; PADS],
    slot: Option<usize>,
    owned_slot: Arc<AtomicUsize>,
}

impl Wrapped {
    fn new(inner: Box<dyn Source>, reader: Box<dyn PollPad>) -> Self {
        Self {
            inner,
            reader,
            snapshot: [None; PADS],
            slot: None,
            owned_slot: Arc::new(AtomicUsize::new(NO_SLOT)),
        }
    }
}

impl Source for Wrapped {
    fn pad(&mut self, slot: usize) -> Option<PadState> {
        if slot == 0 {
            self.snapshot = std::array::from_fn(|s| self.inner.pad(s));
            let sample = self.reader.read();
            let next_slot = place(&mut self.snapshot, self.slot, sample);
            if self.slot != next_slot
                && let Some(previous) = self.slot
            {
                ACTIVITY.gone(previous);
            }
            self.slot = next_slot;
            self.owned_slot
                .store(next_slot.unwrap_or(NO_SLOT), Ordering::Relaxed);
            if let (Some(assigned), Some(pad)) = (next_slot, sample) {
                ACTIVITY.observe(assigned, &pad, now());
                if !HOST_PAD_USED.load(Ordering::Relaxed) && pad.pressed() {
                    HOST_PAD_USED.store(true, Ordering::Relaxed);
                    tracing::debug!(slot = assigned, "input: first activity on Kapbom pad");
                }
            }
        }
        self.snapshot.get(slot).copied().flatten()
    }

    fn keys(&mut self) -> Vec<KeyState> {
        self.inner.keys()
    }

    fn rumbler(&self) -> Rumbler {
        let mut inner = self.inner.rumbler();
        let owned = Arc::clone(&self.owned_slot);
        Box::new(move |slot, low, high| {
            if owned.load(Ordering::Relaxed) == slot {
                return;
            }
            inner(slot, low, high);
        })
    }
}

/// Preserves `previous` when still free after higher-priority host sources report.
fn place(
    pads: &mut [Option<PadState>; PADS],
    previous: Option<usize>,
    sample: Option<PadState>,
) -> Option<usize> {
    let pad = sample?;
    let slot = previous
        .filter(|&slot| slot < PADS && pads[slot].is_none())
        .or_else(|| pads.iter().position(Option::is_none))?;
    pads[slot] = Some(pad);
    Some(slot)
}

#[cfg(any(windows, test))]
fn axis(raw: u32, deadzone: i32) -> f32 {
    let centered = raw.min(65535) as i32 - 32767;
    let magnitude = (centered.abs() - deadzone).max(0);
    (centered.signum() * magnitude) as f32 / (32768 - deadzone) as f32
}

#[cfg(any(windows, test))]
#[derive(Default)]
struct RawJoy {
    x: u32,
    y: u32,
    z: u32,
    r: u32,
    buttons: u32,
    pov: u32,
}

#[cfg(windows)]
fn translate(joy: &JOYINFOEX) -> PadState {
    translate_raw(&RawJoy {
        x: joy.dwXpos,
        y: joy.dwYpos,
        z: joy.dwZpos,
        r: joy.dwRpos,
        buttons: joy.dwButtons,
        pov: joy.dwPOV,
    })
}

#[cfg(any(windows, test))]
fn translate_raw(joy: &RawJoy) -> PadState {
    let mapping = [
        Y,
        B,
        A,
        X,
        LEFT_SHOULDER,
        RIGHT_SHOULDER,
        0,
        0,
        VIEW,
        MENU,
        LEFT_STICK,
        RIGHT_STICK,
    ];
    let hat = [
        UP,
        UP | RIGHT,
        RIGHT,
        RIGHT | DOWN,
        DOWN,
        DOWN | LEFT,
        LEFT,
        LEFT | UP,
    ];
    let mut buttons = 0;
    for (i, button) in mapping.into_iter().enumerate() {
        if joy.buttons & (1 << i) != 0 {
            buttons |= button;
        }
    }
    if joy.pov < 36000 {
        buttons |= hat[((joy.pov + 2250) / 4500 % 8) as usize];
    }
    PadState {
        buttons,
        left_trigger: ((joy.buttons >> 6) & 1) as f32,
        right_trigger: ((joy.buttons >> 7) & 1) as f32,
        left_x: axis(joy.x, 3000),
        left_y: -axis(joy.y, 3000),
        right_x: axis(joy.r, 12000),
        right_y: -axis(joy.z, 3000),
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::sync::Mutex;

    struct FakeSource {
        pads: [Option<PadState>; PADS],
        rumbles: Arc<Mutex<Vec<(usize, u16, u16)>>>,
    }

    impl Source for FakeSource {
        fn pad(&mut self, slot: usize) -> Option<PadState> {
            self.pads[slot]
        }

        fn keys(&mut self) -> Vec<KeyState> {
            Vec::new()
        }

        fn rumbler(&self) -> Rumbler {
            let rumbles = Arc::clone(&self.rumbles);
            Box::new(move |slot, low, high| {
                rumbles.lock().unwrap().push((slot, low, high));
            })
        }
    }

    struct FakeReader(Option<PadState>);

    impl PollPad for FakeReader {
        fn read(&mut self) -> Option<PadState> {
            self.0
        }
    }

    #[test]
    fn takes_only_free_slots_and_keeps_its_previous_slot_if_available() {
        let other = Some(PadState {
            buttons: B,
            ..Default::default()
        });
        let kapbom = Some(PadState {
            buttons: A,
            ..Default::default()
        });

        let mut pads = [other, None, None, None];
        assert_eq!(place(&mut pads, None, kapbom), Some(1));
        assert_eq!(pads, [other, kapbom, None, None]);

        let mut pads = [None, None, None, None];
        assert_eq!(place(&mut pads, Some(1), kapbom), Some(1));
        assert_eq!(pads, [None, kapbom, None, None]);

        let mut pads = [other, other, None, None];
        assert_eq!(place(&mut pads, Some(1), kapbom), Some(2));
        assert_eq!(pads, [other, other, kapbom, None]);

        let mut pads = [other; PADS];
        assert_eq!(place(&mut pads, Some(1), kapbom), None);
        assert_eq!(pads, [other; PADS]);

        let mut pads = [None; PADS];
        assert_eq!(place(&mut pads, Some(0), None), None);
        assert_eq!(pads, [None; PADS]);
    }

    #[test]
    fn calibrated_axes_buttons_and_neutral_hat() {
        let mut joy = RawJoy {
            pov: 65535,
            buttons: 4 | 64,
            r: 65535,
            z: 0,
            x: 0,
            y: 65535,
        };
        let pad = translate_raw(&joy);
        assert_eq!(
            (pad.buttons, pad.left_trigger, pad.right_trigger),
            (A, 1.0, 0.0)
        );
        assert!(
            pad.right_x > 0.99 && pad.right_y > 0.99 && pad.left_x < -0.99 && pad.left_y < -0.99
        );
        joy.r = 0;
        joy.z = 65535;
        joy.pov = 31500;
        let pad = translate_raw(&joy);
        assert!(pad.right_x < -0.99 && pad.right_y < -0.99);
        assert_eq!(pad.buttons, A | UP | LEFT);
        assert_eq!(axis(42767, 12000), 0.0);
    }

    #[test]
    fn decorator_suppresses_rumble_only_on_kapbom_owned_slot() {
        let rumbles = Arc::new(Mutex::new(Vec::new()));
        let xbox = Some(PadState {
            buttons: X,
            ..Default::default()
        });
        let kapbom = Some(PadState {
            buttons: A,
            ..Default::default()
        });
        let inner = Box::new(FakeSource {
            pads: [xbox, None, None, None],
            rumbles: Arc::clone(&rumbles),
        });
        let mut wrapped = Wrapped::new(inner, Box::new(FakeReader(kapbom)));
        let mut rumbler = wrapped.rumbler();

        let polled: [_; PADS] = std::array::from_fn(|s| wrapped.pad(s));
        assert_eq!(polled, [xbox, kapbom, None, None]);

        rumbler(0, 1000, 2000);
        rumbler(1, 3000, 4000);
        assert_eq!(*rumbles.lock().unwrap(), vec![(0, 1000, 2000)]);
    }
}
