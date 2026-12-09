//! Optional observer for the existing translator and disk-read scopes.
//! Used for targeted pipeline diagnostics without modifying the sources
//! that identify the translated-shader cache.
use std::cell::Cell;
use std::time::Instant;

type Observer = fn(&'static str, Instant, Instant);
thread_local! { static OBSERVER: Cell<Option<Observer>> = const { Cell::new(None) }; }

#[doc(hidden)]
pub fn observe_shader_zones<R>(observer: Observer, f: impl FnOnce() -> R) -> R {
    struct Reset(Option<Observer>);
    impl Drop for Reset {
        fn drop(&mut self) {
            OBSERVER.set(self.0);
        }
    }
    let _guard = Reset(OBSERVER.replace(Some(observer)));
    f()
}

#[doc(hidden)]
pub struct ShaderZone(Option<(Observer, &'static str, Instant)>);
impl ShaderZone {
    pub fn new(name: &'static str) -> Self {
        Self(
            OBSERVER
                .get()
                .map(|callback| (callback, name, Instant::now())),
        )
    }
}
impl Drop for ShaderZone {
    fn drop(&mut self) {
        if let Some((callback, name, start)) = self.0 {
            callback(name, start, Instant::now());
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::sync::atomic::{AtomicUsize, Ordering};

    #[test]
    fn only_the_selected_zones_call_the_scoped_observer() {
        static COUNT: AtomicUsize = AtomicUsize::new(0);
        fn hit(name: &'static str, a: Instant, b: Instant) {
            assert!(b >= a);
            assert!(matches!(name, "shader_translate" | "shader_disk_read"));
            COUNT.fetch_add(1, Ordering::Relaxed);
        }
        observe_shader_zones(hit, || {
            let _other = crate::zone!("another zone");
            let _a = crate::zone!("shader: translate");
            let _b = crate::zone!("shader cache: read");
        });
        drop(crate::zone!("shader: translate"));
        assert_eq!(COUNT.load(Ordering::Relaxed), 2);
    }
}
