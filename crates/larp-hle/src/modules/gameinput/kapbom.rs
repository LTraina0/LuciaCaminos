//! Physical WinMM fallback for the calibrated Kapbom USB `0810:0001` gamepad.
//!
//! Wraps any [`Source`] as a clean decorator: XInput and PlayStation HID keep
//! priority on their slots, while a connected `0810:0001` pad takes a free
//! host slot (preserving its previous slot when still free) and suppresses
//! host rumble calls on that slot.
//!
//! Analog conditioning is tailored for generic 8-bit USB sticks:
//! - Safe resting-center auto-calibration on connect (ignores deflected sticks).
//! - Symmetric circular (radial) deadzone instead of square axial clipping.
//! - Progressive response curve (`expo`) on the right stick for smooth aiming.
//! - Lightweight EMA smoothing on the right stick with instant snap-to-zero.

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
#[cfg(any(windows, test))]
const NOMINAL_CENTER: f32 = 32767.5;
#[cfg(any(windows, test))]
const MAX_CENTER_OFFSET: f32 = 6000.0;
#[cfg(any(windows, test))]
const LEFT_DEADZONE: f32 = 0.08;
#[cfg(any(windows, test))]
const RIGHT_DEADZONE: f32 = 0.08;
#[cfg(any(windows, test))]
const OUTER_SATURATION: f32 = 0.96;
#[cfg(any(windows, test))]
const LEFT_EXPO: f32 = 1.15;
#[cfg(any(windows, test))]
const RIGHT_EXPO: f32 = 1.65;
#[cfg(any(windows, test))]
const RIGHT_SMOOTH_ALPHA: f32 = 0.55;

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

#[cfg(any(windows, test))]
#[derive(Clone, Copy, Debug)]
struct Calibration {
    left_center: (f32, f32),
    right_center: (f32, f32),
}

#[cfg(any(windows, test))]
impl Default for Calibration {
    fn default() -> Self {
        Self {
            left_center: (NOMINAL_CENTER, NOMINAL_CENTER),
            right_center: (NOMINAL_CENTER, NOMINAL_CENTER),
        }
    }
}

#[cfg(any(windows, test))]
impl Calibration {
    /// Captures the physical resting center when within a plausible drift range;
    /// falls back to nominal center if a stick is being held during connection.
    fn from_rest(joy: &RawJoy) -> Self {
        Self {
            left_center: (safe_center(joy.x), safe_center(joy.y)),
            right_center: (safe_center(joy.r), safe_center(joy.z)),
        }
    }
}

#[cfg(any(windows, test))]
fn safe_center(raw: u32) -> f32 {
    let sample = raw.min(65535) as f32;
    if (sample - NOMINAL_CENTER).abs() <= MAX_CENTER_OFFSET {
        sample
    } else {
        NOMINAL_CENTER
    }
}

#[cfg(any(windows, test))]
#[derive(Default)]
struct StickFilter {
    x: f32,
    y: f32,
}

#[cfg(any(windows, test))]
impl StickFilter {
    /// Smooths coarse 8-bit ADC steps while snapping immediately to zero at rest.
    fn apply(&mut self, target_x: f32, target_y: f32, alpha: f32) -> (f32, f32) {
        if target_x == 0.0 && target_y == 0.0 {
            self.x = 0.0;
            self.y = 0.0;
            return (0.0, 0.0);
        }
        self.x += (target_x - self.x) * alpha;
        self.y += (target_y - self.y) * alpha;
        (self.x, self.y)
    }

    fn reset(&mut self) {
        self.x = 0.0;
        self.y = 0.0;
    }
}

#[derive(Default)]
struct WinMmReader {
    #[cfg(windows)]
    slot: Option<u32>,
    #[cfg(windows)]
    rescan: Option<Instant>,
    #[cfg(windows)]
    calibration: Option<Calibration>,
    #[cfg(windows)]
    right_filter: StickFilter,
}

impl PollPad for WinMmReader {
    #[cfg(windows)]
    fn read(&mut self) -> Option<PadState> {
        let now = Instant::now();
        if self.rescan.is_none_or(|t| now >= t) {
            self.rescan = Some(now + Duration::from_secs(1));
            let found = scan_slot();
            if found != self.slot {
                self.calibration = None;
                self.right_filter.reset();
                if found.is_some() {
                    tracing::info!(?found, "Kapbom USB 0810:0001 detected via WinMM");
                }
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
            self.calibration = None;
            self.right_filter.reset();
            return None;
        }
        let raw = RawJoy::from(&joy);
        let cal = *self.calibration.get_or_insert_with(|| {
            let cal = Calibration::from_rest(&raw);
            tracing::info!(
                left_center = ?cal.left_center,
                right_center = ?cal.right_center,
                "Kapbom USB 0810:0001 auto-calibrated"
            );
            cal
        });
        let mut pad = translate_raw(&raw, cal);
        let (rx, ry) = self
            .right_filter
            .apply(pad.right_x, pad.right_y, RIGHT_SMOOTH_ALPHA);
        pad.right_x = rx;
        pad.right_y = ry;
        Some(pad)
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
fn normalize_axis(raw: u32, center: f32) -> f32 {
    let sample = raw.min(65535) as f32;
    let span = if sample >= center {
        (65535.0 - center).max(1.0)
    } else {
        center.max(1.0)
    };
    ((sample - center) / span).clamp(-1.0, 1.0)
}

/// Applies circular (radial) deadzone, outer saturation, and exponential response curve.
#[cfg(any(windows, test))]
fn shape_stick(raw_x: u32, raw_y: u32, center: (f32, f32), deadzone: f32, expo: f32) -> (f32, f32) {
    let nx = normalize_axis(raw_x, center.0);
    let ny = -normalize_axis(raw_y, center.1);
    let mag = nx.hypot(ny);
    if mag <= deadzone {
        return (0.0, 0.0);
    }
    let effective_span = (OUTER_SATURATION - deadzone).max(0.05);
    let linear = ((mag - deadzone) / effective_span).clamp(0.0, 1.0);
    let curved = linear.powf(expo);
    let scale = curved / mag;
    ((nx * scale).clamp(-1.0, 1.0), (ny * scale).clamp(-1.0, 1.0))
}

#[cfg(any(windows, test))]
fn stick_tuning() -> (f32, f32) {
    let deadzone = std::env::var("LARP_KAPBOM_DEADZONE")
        .ok()
        .and_then(|v| v.trim().parse::<f32>().ok())
        .filter(|v| (0.02..=0.45).contains(v))
        .unwrap_or(RIGHT_DEADZONE);
    let expo = std::env::var("LARP_KAPBOM_EXPO")
        .ok()
        .and_then(|v| v.trim().parse::<f32>().ok())
        .filter(|v| (1.0..=3.0).contains(v))
        .unwrap_or(RIGHT_EXPO);
    (deadzone, expo)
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
impl From<&JOYINFOEX> for RawJoy {
    fn from(joy: &JOYINFOEX) -> Self {
        Self {
            x: joy.dwXpos,
            y: joy.dwYpos,
            z: joy.dwZpos,
            r: joy.dwRpos,
            buttons: joy.dwButtons,
            pov: joy.dwPOV,
        }
    }
}

#[cfg(any(windows, test))]
fn translate_raw(joy: &RawJoy, cal: Calibration) -> PadState {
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
    let (right_deadzone, right_expo) = stick_tuning();
    let (left_x, left_y) = shape_stick(joy.x, joy.y, cal.left_center, LEFT_DEADZONE, LEFT_EXPO);
    let (right_x, right_y) =
        shape_stick(joy.r, joy.z, cal.right_center, right_deadzone, right_expo);
    PadState {
        buttons,
        left_trigger: ((joy.buttons >> 6) & 1) as f32,
        right_trigger: ((joy.buttons >> 7) & 1) as f32,
        left_x,
        left_y,
        right_x,
        right_y,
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
        let cal = Calibration::default();
        let pad = translate_raw(&joy, cal);
        assert_eq!(
            (pad.buttons, pad.left_trigger, pad.right_trigger),
            (A, 1.0, 0.0)
        );
        // Diagonal full corners are normalized cleanly onto the unit circle (~0.707 each)
        assert!(pad.right_x > 0.70 && pad.right_y > 0.70);
        assert!(pad.left_x < -0.70 && pad.left_y < -0.70);
        assert!(pad.right_x.hypot(pad.right_y) <= 1.001);

        // Pure cardinal axes reach exact +/-1.0
        joy.r = 65535;
        joy.z = 32767;
        joy.x = 32767;
        joy.y = 0;
        joy.pov = 31500;
        let pad = translate_raw(&joy, cal);
        assert!(pad.right_x > 0.99 && pad.right_y.abs() < 0.01);
        assert!(pad.left_y > 0.99 && pad.left_x.abs() < 0.01);
        assert_eq!(pad.buttons, A | UP | LEFT);
    }

    #[test]
    fn auto_center_compensates_drift_and_ignores_held_stick() {
        let drifted = RawJoy {
            x: 35000,
            y: 31000,
            r: 36000,
            z: 65535, // held at full tilt on connect -> falls back to nominal
            ..Default::default()
        };
        let cal = Calibration::from_rest(&drifted);
        assert!((cal.left_center.0 - 35000.0).abs() < 0.1);
        assert!((cal.right_center.0 - 36000.0).abs() < 0.1);
        assert!((cal.right_center.1 - NOMINAL_CENTER).abs() < 0.1);

        let (rx, ry) = shape_stick(36000, 32767, cal.right_center, RIGHT_DEADZONE, RIGHT_EXPO);
        assert_eq!((rx, ry), (0.0, 0.0));
    }

    #[test]
    fn right_stick_expo_gives_fine_aim_and_filter_snaps_to_zero() {
        let cal = Calibration::default();
        // ~50% right deflection: responsive (no 37% dead cliff!) yet softer than linear for fine aiming
        let (rx, ry) = shape_stick(49151, 32767, cal.right_center, RIGHT_DEADZONE, RIGHT_EXPO);
        assert!(
            rx > 0.25 && rx < 0.48,
            "expected smooth fine-aim rx, got {rx}"
        );
        assert!(ry.abs() < 0.01);

        let mut filter = StickFilter::default();
        let (sx, _) = filter.apply(0.8, 0.0, RIGHT_SMOOTH_ALPHA);
        assert!(sx > 0.4 && sx < 0.8);
        assert_eq!(filter.apply(0.0, 0.0, RIGHT_SMOOTH_ALPHA), (0.0, 0.0));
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
