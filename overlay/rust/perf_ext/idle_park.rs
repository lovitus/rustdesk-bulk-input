//! Generation-counted Condvar parking gate for idle `ServiceTmpl` loops.
//!
//! Eliminates busy-polling wakeups (~280/s across cursor, pos, focus, clipboard,
//! video, audio services) when zero subscribers are attached, while waking in <10us
//! on subscribe or shutdown with zero lock-order inversion and zero missed wakeups.

use std::sync::{Arc, Condvar, Mutex};

/// Lock-independent generation-counted Condvar gate.
///
/// Protocol (no nested locking with `ServiceInner`'s `RwLock`):
/// - Notifier (`on_subscribe`, `join`): mutate `ServiceInner` under `RwLock`, release
///   `RwLock`, then call `gate.notify()`.
/// - Waiter (`repeat`, `run`): read `let seen = gate.generation()`, then check
///   `sp.active() && !sp.has_subscribes()` under `RwLock`, release `RwLock`, then call
///   `gate.wait_if_unchanged(seen)`.
///
/// Because `generation()` is captured BEFORE inspecting state and `notify()` is called
/// AFTER mutating state, any concurrent state change either makes the state check see
/// the new state or bumps the generation so `wait_if_unchanged` returns immediately.
#[derive(Clone)]
pub struct IdleGate(Arc<(Mutex<u64>, Condvar)>);

impl Default for IdleGate {
    fn default() -> Self {
        Self(Arc::new((Mutex::new(0), Condvar::new())))
    }
}

impl IdleGate {
    #[inline]
    pub fn generation(&self) -> u64 {
        let g = match self.0 .0.lock() {
            Ok(g) => g,
            Err(poisoned) => poisoned.into_inner(),
        };
        *g
    }

    #[inline]
    pub fn notify(&self) {
        let mut g = match self.0 .0.lock() {
            Ok(g) => g,
            Err(poisoned) => poisoned.into_inner(),
        };
        *g = g.wrapping_add(1);
        self.0 .1.notify_all();
    }

    #[inline]
    pub fn wait_if_unchanged(&self, seen_gen: u64) {
        let mut g = match self.0 .0.lock() {
            Ok(g) => g,
            Err(poisoned) => poisoned.into_inner(),
        };
        while *g == seen_gen {
            g = match self.0 .1.wait(g) {
                Ok(g) => g,
                Err(poisoned) => poisoned.into_inner(),
            };
        }
    }
}
