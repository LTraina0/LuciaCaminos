//! Timings for the three PSOs from the 20261208-151931 hitch investigation.
//! Temporary bench probe, removed after the three waits are attributed.
//! All timestamps share one process-local monotonic origin. Nested intervals
//! (and different waiting threads) overlap; only disjoint spans can be added.
use std::cell::Cell;
use std::fmt::Display;
use std::sync::OnceLock;
use std::sync::atomic::{AtomicU64, Ordering};
use std::time::Instant;

pub(super) const TARGETS: [&str; 3] = [
    "8c8e4be949f602e662aa75367bfafad7",
    "bc7b1368f8b5c89223c140a68bf86d64",
    "2fc9fe033521b46a4a3558e4ee3b7fdd",
];
static ORIGIN: OnceLock<Instant> = OnceLock::new();

// Low two bits hold the selected key (1..=3); upper bits identify its
// Pending instance. Unselected instances cost no allocation or counter.
#[derive(Clone, Copy, PartialEq, Eq, Debug)]
pub(super) struct Target(u64);

impl Target {
    pub(super) fn new(key: &str) -> Self {
        static ON: OnceLock<bool> = OnceLock::new();
        Self::select(
            key,
            *ON.get_or_init(|| std::env::var_os("LARP_PSO_TRACE").is_some_and(|v| v == "1")),
        )
    }

    pub(super) fn select(key: &str, enabled: bool) -> Self {
        if enabled && let Some(i) = TARGETS.iter().position(|&name| key == name) {
            ORIGIN.get_or_init(Instant::now);
            static NEXT_INSTANCE: AtomicU64 = AtomicU64::new(1);
            return Self((NEXT_INSTANCE.fetch_add(1, Ordering::Relaxed) << 2) | (i as u64 + 1));
        }
        Self(0)
    }

    pub(super) fn timer(self) -> Option<Timer> {
        (self.0 != 0).then(|| Timer {
            target: self,
            attempt: 0,
            start: Instant::now(),
        })
    }

    pub(super) fn making<R>(self, role: &'static str, f: impl FnOnce() -> R) -> R {
        let Some(mut timer) = self.timer() else {
            // A nested make for another PSO must not inherit this attempt.
            let _reset = ACTIVE.get().map(|_| Reset(ACTIVE.replace(None)));
            return f();
        };
        static NEXT: AtomicU64 = AtomicU64::new(1);
        timer.attempt = NEXT.fetch_add(1, Ordering::Relaxed);
        let _reset = Reset(ACTIVE.replace(Some((self, timer.attempt))));
        let value = larp_tracy::observe_shader_zones(shader_zone, f);
        timer.end(role, "done");
        value
    }
}

thread_local! { static ACTIVE: Cell<Option<(Target, u64)>> = const { Cell::new(None) }; }
struct Reset(Option<(Target, u64)>);
impl Drop for Reset {
    fn drop(&mut self) {
        ACTIVE.set(self.0);
    }
}

#[derive(Clone, Copy)]
pub(super) struct Timer {
    target: Target,
    attempt: u64,
    pub(super) start: Instant,
}

impl Timer {
    pub(super) fn point(mut self, at: Instant, phase: &'static str, detail: impl Display) {
        self.start = at;
        self.until(at, phase, detail);
    }

    pub(super) fn end(self, phase: &'static str, detail: impl Display) {
        self.until(Instant::now(), phase, detail);
    }

    pub(super) fn until(self, end: Instant, phase: &'static str, detail: impl Display) {
        let origin = *ORIGIN.get().expect("target initialized");
        let us = |t: Instant| t.duration_since(origin).as_micros() as u64;
        tracing::info!(
            pso = TARGETS[((self.target.0 & 3) - 1) as usize], instance = self.target.0 >> 2,
            phase, start_us = us(self.start), end_us = us(end), attempt = self.attempt,
            thread = ?std::thread::current().id(), detail = %detail, "pso_phase"
        );
    }
}

pub(super) fn active() -> Option<Timer> {
    ACTIVE.get().map(|(target, attempt)| Timer {
        target,
        attempt,
        start: Instant::now(),
    })
}

fn shader_zone(phase: &'static str, start: Instant, end: Instant) {
    if let Some((target, attempt)) = ACTIVE.get() {
        Timer {
            target,
            attempt,
            start,
        }
        .until(end, phase, "stage");
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn selected_attempts_are_thread_local_and_restored() {
        for key in TARGETS {
            assert_ne!(Target::select(key, true).0, 0);
        }
        assert_eq!(Target::select(TARGETS[0], false).0, 0);
        assert_eq!(Target::select("another", true).0, 0);
        let target = Target::select(TARGETS[0], true);
        target.making("make_worker", || {
            let outer = active().unwrap();
            Target::select("another", true).making("make_inline", || assert!(active().is_none()));
            std::thread::spawn(|| assert!(active().is_none()))
                .join()
                .unwrap();
            target.making("make_title", || {
                assert_ne!(active().unwrap().attempt, outer.attempt)
            });
            assert_eq!(active().unwrap().attempt, outer.attempt);
        });
        assert!(active().is_none());
    }
}
