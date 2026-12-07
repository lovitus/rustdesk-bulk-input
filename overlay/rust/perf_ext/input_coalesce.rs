//! Drag-safe and gaming-safe mouse coalescing primitives for client, host, and macOS GCD.
//!
//! Core invariants:
//! 1. Absolute `MOUSE_TYPE_MOVE`: consecutive queued events with identical `(mask, modifiers)`
//!    collapse to the latest `(x, y)`.
//! 2. Relative `MOUSE_TYPE_MOVE_RELATIVE` (3D/FPS games): consecutive queued events with
//!    identical `(mask, modifiers)` SUM `(dx, dy)` using saturating addition clamped to
//!    `[-10000, 10000]` — zero lost aim delta, and `(0, 0)` activation markers are preserved.
//! 3. Strict causal barriers: `MOUSE_TYPE_DOWN`, `MOUSE_TYPE_UP`, `MOUSE_TYPE_WHEEL`,
//!    `MOUSE_TYPE_TRACKPAD`, modifier changes, `KeyEvent`, `PointerDeviceEvent`, `BlockOn`,
//!    `BlockOff`, and connection/flag mismatches ALWAYS flush pending moves first and NEVER
//!    invert order across a barrier.

use base::message_proto::MouseEvent;
use std::collections::VecDeque;

pub const MOUSE_TYPE_MOVE: i32 = 0;
pub const MOUSE_TYPE_DOWN: i32 = 1;
pub const MOUSE_TYPE_UP: i32 = 2;
pub const MOUSE_TYPE_WHEEL: i32 = 3;
pub const MOUSE_TYPE_TRACKPAD: i32 = 4;
pub const MOUSE_TYPE_MOVE_RELATIVE: i32 = 5;
pub const MOUSE_TYPE_MASK: i32 = 0x7;
pub const MAX_RELATIVE_MOUSE_DELTA: i32 = 10_000;

#[inline]
pub fn mouse_evt_type(evt: &MouseEvent) -> i32 {
    evt.mask & MOUSE_TYPE_MASK
}

#[inline]
pub fn mouse_evt_buttons(evt: &MouseEvent) -> i32 {
    evt.mask >> 3
}

/// Returns true iff `evt` is a pure movement sample eligible for backlog coalescing.
#[inline]
pub fn is_coalescable_mouse(evt: &MouseEvent) -> bool {
    matches!(mouse_evt_type(evt), MOUSE_TYPE_MOVE | MOUSE_TYPE_MOVE_RELATIVE)
}

/// Returns true iff `evt` is an interactive click/scroll barrier that wakes DXGI capture.
#[inline]
pub fn is_interactive_mouse_barrier(evt: &MouseEvent) -> bool {
    matches!(
        mouse_evt_type(evt),
        MOUSE_TYPE_DOWN | MOUSE_TYPE_UP | MOUSE_TYPE_WHEEL | MOUSE_TYPE_TRACKPAD
    )
}

/// Attempts to merge `next` into `prev` in-place.
///
/// Returns `true` if merged (caller should drop `next`), or `false` if `next` must be
/// kept as a separate ordered event (barrier or different mask/modifiers).
#[inline]
pub fn try_merge_mouse_event(prev: &mut MouseEvent, next: &MouseEvent) -> bool {
    let prev_ty = mouse_evt_type(prev);
    let next_ty = mouse_evt_type(next);
    if prev_ty != next_ty {
        return false;
    }
    if !matches!(prev_ty, MOUSE_TYPE_MOVE | MOUSE_TYPE_MOVE_RELATIVE) {
        return false;
    }
    if prev.mask != next.mask || prev.modifiers != next.modifiers {
        return false;
    }
    if prev_ty == MOUSE_TYPE_MOVE {
        prev.x = next.x;
        prev.y = next.y;
        true
    } else {
        // Relative gaming movement: accumulate deltas losslessly, clamped identically
        // to upstream `MAX_RELATIVE_MOUSE_DELTA`.
        let dx = prev.x.saturating_add(next.x);
        let dy = prev.y.saturating_add(next.y);
        prev.x = dx.clamp(-MAX_RELATIVE_MOUSE_DELTA, MAX_RELATIVE_MOUSE_DELTA);
        prev.y = dy.clamp(-MAX_RELATIVE_MOUSE_DELTA, MAX_RELATIVE_MOUSE_DELTA);
        true
    }
}

/// Generic strict-FIFO coalescing queue used for macOS GCD main-queue dispatch
/// (and unit-tested directly across platforms).
pub struct CoalescingFifo<M, B> {
    queue: VecDeque<FifoEntry<M, B>>,
    in_flight: bool,
}

pub enum FifoEntry<M, B> {
    Move(M),
    Barrier(B),
}

impl<M, B> Default for CoalescingFifo<M, B> {
    fn default() -> Self {
        Self::new()
    }
}

impl<M, B> CoalescingFifo<M, B> {
    pub const fn new() -> Self {
        Self {
            queue: VecDeque::new(),
            in_flight: false,
        }
    }

    /// Push a coalescable move. Returns `true` if the caller must schedule a drain closure.
    pub fn push_move<F>(&mut self, item: M, merge: F) -> bool
    where
        F: FnOnce(&mut M, &M) -> bool,
    {
        let merged = match self.queue.back_mut() {
            Some(FifoEntry::Move(prev)) => merge(prev, &item),
            _ => false,
        };
        if !merged {
            self.queue.push_back(FifoEntry::Move(item));
        }
        self.claim_dispatch()
    }

    /// Push a strict causal barrier (click, wheel, key, pointer, reset).
    /// Returns `true` if the caller must schedule a drain closure.
    pub fn push_barrier(&mut self, item: B) -> bool {
        self.queue.push_back(FifoEntry::Barrier(item));
        self.claim_dispatch()
    }

    #[inline]
    fn claim_dispatch(&mut self) -> bool {
        if self.in_flight {
            false
        } else {
            self.in_flight = true;
            true
        }
    }

    /// Pop the next queued entry; clears `in_flight` iff queue is now empty.
    #[inline]
    pub fn pop_next(&mut self) -> Option<FifoEntry<M, B>> {
        match self.queue.pop_front() {
            Some(item) => Some(item),
            None => {
                self.in_flight = false;
                None
            }
        }
    }

    /// Called after a bounded drain batch. Returns `true` if more items remain and the
    /// caller should re-schedule the drain closure; otherwise marks `in_flight = false`.
    #[inline]
    pub fn finish_batch(&mut self) -> bool {
        if self.queue.is_empty() {
            self.in_flight = false;
            false
        } else {
            true
        }
    }
}

// ============================================================================
// macOS GCD Main-Queue Single-In-Flight Dispatcher
// ============================================================================

#[cfg(target_os = "macos")]
pub mod macos {
    use super::*;
    use std::sync::{Mutex, OnceLock};

    pub struct PendingMacMouse {
        pub evt: MouseEvent,
        pub conn: i32,
        pub username: String,
        pub argb: u32,
        pub simulate: bool,
        pub show_cursor: bool,
    }

    type MacBarrierFn = Box<dyn FnOnce() + Send + 'static>;

    fn queue_state() -> &'static Mutex<CoalescingFifo<PendingMacMouse, MacBarrierFn>> {
        static STATE: OnceLock<Mutex<CoalescingFifo<PendingMacMouse, MacBarrierFn>>> =
            OnceLock::new();
        STATE.get_or_init(|| Mutex::new(CoalescingFifo::new()))
    }

    fn merge_mac_mouse(prev: &mut PendingMacMouse, next: &PendingMacMouse) -> bool {
        if prev.conn != next.conn
            || prev.simulate != next.simulate
            || prev.show_cursor != next.show_cursor
            || prev.argb != next.argb
            || prev.username != next.username
        {
            return false;
        }
        try_merge_mouse_event(&mut prev.evt, &next.evt)
    }

    fn schedule_drain() {
        dispatch::Queue::main().exec_async(drain_batch);
    }

    fn drain_batch() {
        // Cap per-runloop batch so bursts never starve AppKit UI painting.
        const MAX_BATCH: usize = 16;
        for _ in 0..MAX_BATCH {
            let next = {
                let mut st = match queue_state().lock() {
                    Ok(g) => g,
                    Err(p) => p.into_inner(),
                };
                st.pop_next()
            };
            match next {
                Some(FifoEntry::Move(m)) => {
                    crate::input_service::handle_mouse_(
                        &m.evt,
                        m.conn,
                        m.username,
                        m.argb,
                        m.simulate,
                        m.show_cursor,
                    );
                }
                Some(FifoEntry::Barrier(f)) => {
                    f();
                }
                None => return,
            }
        }
        let need_more = {
            let mut st = match queue_state().lock() {
                Ok(g) => g,
                Err(p) => p.into_inner(),
            };
            st.finish_batch()
        };
        if need_more {
            schedule_drain();
        }
    }

    /// Enqueue a macOS mouse event on the serial main-thread FIFO with move coalescing.
    pub fn enqueue_mouse(
        evt: MouseEvent,
        conn: i32,
        username: String,
        argb: u32,
        simulate: bool,
        show_cursor: bool,
    ) {
        if !crate::perf_ext::coalesce_enabled() {
            dispatch::Queue::main().exec_async(move || {
                crate::input_service::handle_mouse_(
                    &evt,
                    conn,
                    username,
                    argb,
                    simulate,
                    show_cursor,
                )
            });
            return;
        }
        let should_schedule = {
            let mut st = match queue_state().lock() {
                Ok(g) => g,
                Err(p) => p.into_inner(),
            };
            if is_coalescable_mouse(&evt) {
                st.push_move(
                    PendingMacMouse {
                        evt,
                        conn,
                        username,
                        argb,
                        simulate,
                        show_cursor,
                    },
                    merge_mac_mouse,
                )
            } else {
                st.push_barrier(Box::new(move || {
                    crate::input_service::handle_mouse_(
                        &evt,
                        conn,
                        username,
                        argb,
                        simulate,
                        show_cursor,
                    );
                }))
            }
        };
        if should_schedule {
            schedule_drain();
        }
    }

    /// Enqueue any non-move barrier closure (key, pointer, reset) on the SAME serial FIFO
    /// so cross-device ordering (e.g., Cmd+Click, Shift+Drag, Move+Key) is strictly preserved.
    pub fn enqueue_barrier<F>(f: F)
    where
        F: FnOnce() + Send + 'static,
    {
        if !crate::perf_ext::coalesce_enabled() {
            dispatch::Queue::main().exec_async(f);
            return;
        }
        let should_schedule = {
            let mut st = match queue_state().lock() {
                Ok(g) => g,
                Err(p) => p.into_inner(),
            };
            st.push_barrier(Box::new(f))
        };
        if should_schedule {
            schedule_drain();
        }
    }
}
