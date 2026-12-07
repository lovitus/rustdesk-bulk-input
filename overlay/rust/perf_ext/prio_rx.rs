//! Cancel-safe priority & drag/gaming-safe input schedulers for server and client loops.
//!
//! 1. `ServerPriorityRx` (`src/server/connection.rs`):
//!    - Drop-in wrapper around `mpsc::UnboundedReceiver<(Instant, Arc<Message>)>`.
//!    - Whitelist-downgrades ONLY `Clipboard`, `MultiClipboards`, `Cliprdr`, `FileResponse`
//!      into `bulk`; all cursor, audio, auth, `TestDelay`, and `Misc` messages stay in `ctrl`.
//!    - Coalesces adjacent `CursorPosition` messages in `ctrl` to the latest coordinate.
//!    - 8:1 anti-starvation ratio so bulk transfers always make steady progress.
//!
//! 2. `ClientUiScheduler` (`src/client/io_loop.rs`):
//!    - Standalone cancel-safe state machine driven by `ui_sched.recv(&mut self.receiver)`.
//!    - Whitelist-downgrades ONLY clipboard/file uploads (`Clipboard`, `MultiClipboards`,
//!      `Cliprdr`, `FileAction`, `FileResponse`, `InitialClipboard`) to `bulk`; all input,
//!      auth, `Close`, `Login`, and control messages stay in `ctrl`.
//!    - Drag & gaming safe coalescing:
//!      * Backlog coalesces consecutive compatible `MOUSE_TYPE_MOVE` (latest `(x, y)`) and
//!        `MOUSE_TYPE_MOVE_RELATIVE` (lossless saturating sum `(dx, dy)` clamped to `±10000`).
//!      * Hover-only trailing-edge pacing (default 4ms = 250Hz, `RD_HOVER_COALESCE_MS`) ONLY
//!        applies when NO mouse button is held (`buttons_down == 0 && (mask >> 3) == 0`) AND
//!        the event is `MOUSE_TYPE_MOVE` with no barrier queued behind it.
//!      * ZERO timer delay (0ms) while dragging (`buttons_down != 0`) or in gaming relative
//!        mode (`MOUSE_TYPE_MOVE_RELATIVE`).
//!      * Strict instant flush (0ms) of any pending hover move BEFORE every `DOWN`, `UP`,
//!        `WHEEL`, `TRACKPAD`, `KeyEvent`, `PointerDeviceEvent`, `Close`, `Login`, `Misc`,
//!        or modifier change.

use crate::perf_ext::input_coalesce::{
    is_coalescable_mouse, mouse_evt_buttons, mouse_evt_type, try_merge_mouse_event,
    MOUSE_TYPE_DOWN, MOUSE_TYPE_MOVE, MOUSE_TYPE_UP,
};
use base::message_proto::{message, Message};
use hbb_common::tokio::{
    self,
    sync::mpsc::{self, error::TryRecvError},
    time::{Duration, Instant},
};
use std::collections::VecDeque;
#[cfg(not(target_os = "ios"))]
use std::sync::Arc;

const MAX_DRAIN_PER_POLL: usize = 64;
const CTRL_BURST_BEFORE_BULK: u8 = 8;

// ============================================================================
// Server Outgoing Control vs Bulk Scheduler (`src/server/connection.rs`)
// ============================================================================

#[cfg(not(target_os = "ios"))]
fn is_server_bulk(msg: &Message) -> bool {
    matches!(
        msg.union.as_ref(),
        Some(message::Union::Clipboard(_))
            | Some(message::Union::MultiClipboards(_))
            | Some(message::Union::Cliprdr(_))
            | Some(message::Union::FileResponse(_))
    )
}

#[cfg(not(target_os = "ios"))]
fn is_cursor_pos(msg: &Message) -> bool {
    matches!(msg.union.as_ref(), Some(message::Union::CursorPosition(_)))
}

#[cfg(not(target_os = "ios"))]
pub struct ServerPriorityRx {
    inner: mpsc::UnboundedReceiver<(Instant, Arc<Message>)>,
    ctrl: VecDeque<(Instant, Arc<Message>)>,
    bulk: VecDeque<(Instant, Arc<Message>)>,
    ctrl_streak: u8,
}

#[cfg(not(target_os = "ios"))]
impl ServerPriorityRx {
    pub fn new(inner: mpsc::UnboundedReceiver<(Instant, Arc<Message>)>) -> Self {
        Self {
            inner,
            ctrl: VecDeque::new(),
            bulk: VecDeque::new(),
            ctrl_streak: 0,
        }
    }

    fn push_classified(&mut self, item: (Instant, Arc<Message>)) {
        if is_server_bulk(&item.1) {
            self.bulk.push_back(item);
        } else {
            // If consecutive remote CursorPosition updates piled up while TCP was busy,
            // overwrite the queued back entry so the controller sees the freshest cursor pos.
            if is_cursor_pos(&item.1) {
                if let Some(back) = self.ctrl.back_mut() {
                    if is_cursor_pos(&back.1) {
                        *back = item;
                        return;
                    }
                }
            }
            self.ctrl.push_back(item);
        }
    }

    fn drain_ready(&mut self) {
        for _ in 0..MAX_DRAIN_PER_POLL {
            match self.inner.try_recv() {
                Ok(item) => self.push_classified(item),
                Err(TryRecvError::Empty) | Err(TryRecvError::Disconnected) => break,
            }
        }
    }

    fn pop_scheduled(&mut self) -> Option<(Instant, Arc<Message>)> {
        let prefer_bulk =
            !self.bulk.is_empty() && (self.ctrl.is_empty() || self.ctrl_streak >= CTRL_BURST_BEFORE_BULK);
        if prefer_bulk {
            self.ctrl_streak = 0;
            self.bulk.pop_front()
        } else if let Some(item) = self.ctrl.pop_front() {
            if !self.bulk.is_empty() {
                self.ctrl_streak = self.ctrl_streak.saturating_add(1);
            } else {
                self.ctrl_streak = 0;
            }
            Some(item)
        } else {
            self.ctrl_streak = 0;
            self.bulk.pop_front()
        }
    }

    /// Cancel-safe receive matching `mpsc::UnboundedReceiver::recv`.
    pub async fn recv(&mut self) -> Option<(Instant, Arc<Message>)> {
        if !crate::perf_ext::prio_enabled() {
            return self.inner.recv().await;
        }
        loop {
            self.drain_ready();
            if let Some(item) = self.pop_scheduled() {
                return Some(item);
            }
            match self.inner.recv().await {
                Some(item) => self.push_classified(item),
                None => return None,
            }
        }
    }
}

// ============================================================================
// Client Outgoing UI Scheduler (`src/client/io_loop.rs`)
// ============================================================================

fn is_client_bulk(data: &crate::client::Data) -> bool {
    match data {
        crate::client::Data::Message(msg) => matches!(
            msg.union.as_ref(),
            Some(message::Union::Clipboard(_))
                | Some(message::Union::MultiClipboards(_))
                | Some(message::Union::Cliprdr(_))
                | Some(message::Union::FileAction(_))
                | Some(message::Union::FileResponse(_))
        ),
        #[cfg(not(any(target_os = "android", target_os = "ios")))]
        crate::client::Data::InitialClipboard(_, _) => true,
        _ => false,
    }
}

fn as_mouse_mut(data: &mut crate::client::Data) -> Option<&mut base::message_proto::MouseEvent> {
    match data {
        crate::client::Data::Message(msg) => match msg.union.as_mut() {
            Some(message::Union::MouseEvent(me)) => Some(me),
            _ => None,
        },
        _ => None,
    }
}

fn as_mouse(data: &crate::client::Data) -> Option<&base::message_proto::MouseEvent> {
    match data {
        crate::client::Data::Message(msg) => match msg.union.as_ref() {
            Some(message::Union::MouseEvent(me)) => Some(me),
            _ => None,
        },
        _ => None,
    }
}

fn is_pure_hover_move(data: &crate::client::Data) -> bool {
    match as_mouse(data) {
        Some(me) => mouse_evt_type(me) == MOUSE_TYPE_MOVE && mouse_evt_buttons(me) == 0,
        None => false,
    }
}

pub struct ClientUiScheduler {
    ctrl: VecDeque<crate::client::Data>,
    bulk: VecDeque<crate::client::Data>,
    pending_hover: Option<crate::client::Data>,
    last_hover_sent: Option<Instant>,
    buttons_down: u32,
    ctrl_streak: u8,
}

impl Default for ClientUiScheduler {
    fn default() -> Self {
        Self::new()
    }
}

impl ClientUiScheduler {
    pub fn new() -> Self {
        Self {
            ctrl: VecDeque::new(),
            bulk: VecDeque::new(),
            pending_hover: None,
            last_hover_sent: None,
            buttons_down: 0,
            ctrl_streak: 0,
        }
    }

    fn flush_pending_hover_into_ctrl(&mut self) {
        if let Some(hover) = self.pending_hover.take() {
            self.ctrl.push_back(hover);
        }
    }

    fn push_item(&mut self, data: crate::client::Data) {
        if crate::perf_ext::prio_enabled() && is_client_bulk(&data) {
            self.bulk.push_back(data);
            return;
        }

        if crate::perf_ext::coalesce_enabled() {
            if let Some(next_me) = as_mouse(&data) {
                if is_coalescable_mouse(next_me) {
                    // Case 1: If a hover is already deferred and `ctrl` is empty, try merging
                    // directly into `pending_hover` (e.g., rapid 1000Hz hover). If modifiers or
                    // event type changed (e.g., switched to relative or drag), flush pending
                    // hover into `ctrl` first so order is strictly preserved.
                    if self.ctrl.is_empty() {
                        if let Some(ref mut pending) = self.pending_hover {
                            if let Some(prev_me) = as_mouse_mut(pending) {
                                if try_merge_mouse_event(prev_me, next_me) {
                                    return;
                                }
                            }
                            self.flush_pending_hover_into_ctrl();
                        }
                    }
                    // Case 2: Backlog coalescing into `ctrl.back_mut()`.
                    // Works for BOTH absolute hover/drag moves (latest x,y) AND relative gaming
                    // moves (lossless summed dx,dy), stopping at any barrier or mask/modifier change.
                    if let Some(back) = self.ctrl.back_mut() {
                        if let Some(prev_me) = as_mouse_mut(back) {
                            if try_merge_mouse_event(prev_me, next_me) {
                                return;
                            }
                        }
                    }
                    self.ctrl.push_back(data);
                    return;
                }
            }
        }

        // Strict barrier (click DOWN/UP, WHEEL, TRACKPAD, Key, Pointer, Close, Login, Misc, ...):
        // Flush any deferred hover move BEFORE the barrier so clicks/keys always observe the
        // exact latest cursor position!
        self.flush_pending_hover_into_ctrl();
        self.ctrl.push_back(data);
    }

    fn drain_ready(&mut self, rx: &mut mpsc::UnboundedReceiver<crate::client::Data>) {
        for _ in 0..MAX_DRAIN_PER_POLL {
            match rx.try_recv() {
                Ok(item) => self.push_item(item),
                Err(TryRecvError::Empty) | Err(TryRecvError::Disconnected) => break,
            }
        }
    }

    fn note_emitted(&mut self, data: &crate::client::Data) {
        if let Some(me) = as_mouse(data) {
            let ty = mouse_evt_type(me);
            let btns = mouse_evt_buttons(me) as u32;
            match ty {
                MOUSE_TYPE_DOWN => {
                    self.buttons_down |= if btns != 0 { btns } else { 1 };
                }
                MOUSE_TYPE_UP => {
                    if btns != 0 {
                        self.buttons_down &= !btns;
                    } else {
                        self.buttons_down = 0;
                    }
                }
                MOUSE_TYPE_MOVE => {
                    if self.buttons_down == 0 && btns == 0 {
                        self.last_hover_sent = Some(Instant::now());
                    }
                }
                _ => {}
            }
        }
    }

    fn hover_window(&self) -> Duration {
        Duration::from_millis(crate::perf_ext::hover_coalesce_ms())
    }

    fn hover_due_at(&self) -> Option<Instant> {
        let win = self.hover_window();
        if win.is_zero() {
            return None;
        }
        self.last_hover_sent.map(|t| t + win)
    }

    fn pop_ready(&mut self) -> Option<crate::client::Data> {
        let now = Instant::now();

        // 1. If a deferred hover's window has elapsed, flush it ahead of bulk!
        if self.pending_hover.is_some() {
            let ready = match self.hover_due_at() {
                Some(due) => now >= due,
                None => true,
            };
            if ready {
                if let Some(hover) = self.pending_hover.take() {
                    self.note_emitted(&hover);
                    return Some(hover);
                }
            }
        }

        // 2. Hover-only trailing-edge pacing:
        //    ONLY when:
        //    - coalescing & hover window > 0
        //    - NO mouse button is held (`self.buttons_down == 0`)  --> NEVER delays dragging!
        //    - `ctrl` has ONLY this single pure hover move (no barrier behind it!)
        //    - less than `hover_window` has elapsed since the previous hover emit
        let win = self.hover_window();
        if !win.is_zero()
            && self.buttons_down == 0
            && self.ctrl.len() == 1
            && self.pending_hover.is_none()
            && self.ctrl.front().map_or(false, is_pure_hover_move)
        {
            if let Some(last) = self.last_hover_sent {
                if now.saturating_duration_since(last) < win {
                    self.pending_hover = self.ctrl.pop_front();
                }
            }
        }

        // 3. Priority dequeue between `ctrl` and `bulk` with 8:1 anti-starvation.
        let prefer_bulk =
            !self.bulk.is_empty() && (self.ctrl.is_empty() || self.ctrl_streak >= CTRL_BURST_BEFORE_BULK);
        if prefer_bulk {
            self.ctrl_streak = 0;
            return self.bulk.pop_front();
        }
        if let Some(item) = self.ctrl.pop_front() {
            if !self.bulk.is_empty() {
                self.ctrl_streak = self.ctrl_streak.saturating_add(1);
            } else {
                self.ctrl_streak = 0;
            }
            self.note_emitted(&item);
            return Some(item);
        }
        self.ctrl_streak = 0;
        self.bulk.pop_front()
    }

    /// Cancel-safe receive from `self.receiver` for use inside `io_loop`'s `tokio::select!`.
    pub async fn recv(
        &mut self,
        rx: &mut mpsc::UnboundedReceiver<crate::client::Data>,
    ) -> Option<crate::client::Data> {
        if !crate::perf_ext::prio_enabled() && !crate::perf_ext::coalesce_enabled() {
            return rx.recv().await;
        }
        loop {
            self.drain_ready(rx);
            if let Some(item) = self.pop_ready() {
                return Some(item);
            }
            // Nothing immediately ready in `ctrl` or `bulk`.
            // If we have a deferred hover move, race its short deadline against any incoming event
            // (so a click arriving 0.2ms later flushes hover + click in 0ms!).
            if self.pending_hover.is_some() {
                let remaining = self
                    .hover_due_at()
                    .map(|due| due.saturating_duration_since(Instant::now()))
                    .unwrap_or_default();
                if remaining.is_zero() {
                    if let Some(hover) = self.pending_hover.take() {
                        self.note_emitted(&hover);
                        return Some(hover);
                    }
                }
                match tokio::time::timeout(remaining, rx.recv()).await {
                    Ok(Some(d)) => self.push_item(d),
                    Ok(None) => {
                        // Channel closed: flush any remaining pending hover before returning None.
                        if let Some(hover) = self.pending_hover.take() {
                            self.note_emitted(&hover);
                            return Some(hover);
                        }
                        return None;
                    }
                    Err(_) => {
                        // Hover window elapsed: loop back so `drain_ready` picks up any
                        // newer sample at the deadline and `pop_ready` emits `pending_hover`.
                    }
                }
            } else {
                match rx.recv().await {
                    Some(d) => self.push_item(d),
                    None => return None,
                }
            }
        }
    }
}
