//! Standalone zero-dependency Rust unit test harness for ALL `perf_ext` modules.
//!
//! Compiles and exercises the ACTUAL production files under `overlay/rust/perf_ext/`:
//! - `mod.rs` (env switch parsing)
//! - `idle_park.rs` (IdleGate generation-counted Condvar)
//! - `input_coalesce.rs` (absolute/relative mouse merge + macOS FIFO barrier queue)
//! - `prio_rx.rs` (ServerPriorityRx + ClientUiScheduler drag/gaming/hover/barrier/bulk)
//! - `win_boost.rs` (SessionBoostGuard + sleep_or_wake)
//! - `idle_reaper.rs` (ActiveConnGuard + Linux `/proc/self/statm` RSS reader)

#![allow(dead_code)]

// Stub crate symbols referenced by `perf_ext/prio_rx.rs` and `perf_ext/idle_reaper.rs`.
pub mod client {
    #[derive(Clone, Debug, PartialEq, Eq)]
    pub enum Data {
        Close,
        Message(base::message_proto::Message),
        #[cfg(not(any(target_os = "android", target_os = "ios")))]
        InitialClipboard(usize, Option<base::message_proto::Message>),
    }
}

pub mod input_service {
    pub fn fix_key_down_timeout_at_exit() {}
}

pub fn is_server() -> bool {
    false
}

#[path = "../../overlay/rust/perf_ext/mod.rs"]
mod perf_ext;

use base::message_proto::{
    message, AudioFrame, Clipboard, CursorPosition, KeyEvent, Message, MouseEvent,
};
use client::Data;
use hbb_common::tokio::sync::mpsc::unbounded_channel;
use perf_ext::idle_park::IdleGate;
use perf_ext::idle_reaper::{active_connection_count, current_rss_bytes, ActiveConnGuard};
use perf_ext::input_coalesce::{
    is_coalescable_mouse, is_interactive_mouse_barrier, try_merge_mouse_event, CoalescingFifo,
    FifoEntry, MAX_RELATIVE_MOUSE_DELTA, MOUSE_TYPE_DOWN, MOUSE_TYPE_MOVE,
    MOUSE_TYPE_MOVE_RELATIVE, MOUSE_TYPE_TRACKPAD, MOUSE_TYPE_UP, MOUSE_TYPE_WHEEL,
};
use perf_ext::prio_rx::{ClientUiScheduler, ServerPriorityRx};
use std::future::Future;
use std::pin::Pin;
use std::sync::{
    atomic::{AtomicBool, Ordering},
    Arc,
};
use std::task::{Context, Poll, RawWaker, RawWakerVTable, Waker};
use std::thread;
use std::time::{Duration, Instant};

const BTN_LEFT: i32 = 0x01;
const BTN_RIGHT: i32 = 0x02;

fn block_on<F: Future>(fut: F) -> F::Output {
    fn clone(_: *const ()) -> RawWaker {
        RawWaker::new(std::ptr::null(), &VTABLE)
    }
    fn noop(_: *const ()) {}
    static VTABLE: RawWakerVTable = RawWakerVTable::new(clone, noop, noop, noop);
    let waker = unsafe { Waker::from_raw(RawWaker::new(std::ptr::null(), &VTABLE)) };
    let mut cx = Context::from_waker(&waker);
    let mut fut = Box::pin(fut);
    loop {
        match Pin::as_mut(&mut fut).poll(&mut cx) {
            Poll::Ready(v) => return v,
            Poll::Pending => thread::sleep(Duration::from_millis(1)),
        }
    }
}

fn mk_mouse(evt_type: i32, buttons: i32, x: i32, y: i32, modifiers: Vec<i32>) -> MouseEvent {
    MouseEvent {
        mask: (buttons << 3) | evt_type,
        x,
        y,
        modifiers,
    }
}

fn mk_mouse_data(evt_type: i32, buttons: i32, x: i32, y: i32, modifiers: Vec<i32>) -> Data {
    Data::Message(Message {
        union: Some(message::Union::MouseEvent(mk_mouse(
            evt_type, buttons, x, y, modifiers,
        ))),
    })
}

fn mk_key_data(id: i32) -> Data {
    Data::Message(Message {
        union: Some(message::Union::KeyEvent(KeyEvent { id })),
    })
}

fn mk_clip_msg(id: i32) -> Message {
    Message {
        union: Some(message::Union::Clipboard(Clipboard { id })),
    }
}

fn mk_cursor_msg(x: i32, y: i32) -> Message {
    Message {
        union: Some(message::Union::CursorPosition(CursorPosition { x, y })),
    }
}

fn mk_audio_msg(seq: i32) -> Message {
    Message {
        union: Some(message::Union::AudioFrame(AudioFrame { seq })),
    }
}

#[test]
fn absolute_move_keeps_latest_coordinate() {
    let mut a = mk_mouse(MOUSE_TYPE_MOVE, 0, 100, 200, vec![]);
    let b = mk_mouse(MOUSE_TYPE_MOVE, 0, 150, 260, vec![]);
    let c = mk_mouse(MOUSE_TYPE_MOVE, 0, 320, 480, vec![]);
    assert!(try_merge_mouse_event(&mut a, &b));
    assert!(try_merge_mouse_event(&mut a, &c));
    assert_eq!((a.x, a.y), (320, 480));
}

#[test]
fn relative_gaming_move_accumulates_deltas_losslessly() {
    let mut acc = mk_mouse(MOUSE_TYPE_MOVE_RELATIVE, 0, 0, 0, vec![]); // activation marker
    assert!(try_merge_mouse_event(
        &mut acc,
        &mk_mouse(MOUSE_TYPE_MOVE_RELATIVE, 0, 12, -5, vec![])
    ));
    assert!(try_merge_mouse_event(
        &mut acc,
        &mk_mouse(MOUSE_TYPE_MOVE_RELATIVE, 0, -3, 18, vec![])
    ));
    assert!(try_merge_mouse_event(
        &mut acc,
        &mk_mouse(MOUSE_TYPE_MOVE_RELATIVE, 0, 1, -2, vec![])
    ));
    assert_eq!((acc.x, acc.y), (10, 11));
}

#[test]
fn relative_gaming_move_clamps_without_overflow() {
    let mut acc = mk_mouse(
        MOUSE_TYPE_MOVE_RELATIVE,
        0,
        i32::MAX - 5,
        i32::MIN + 5,
        vec![],
    );
    assert!(try_merge_mouse_event(
        &mut acc,
        &mk_mouse(MOUSE_TYPE_MOVE_RELATIVE, 0, 500, -500, vec![])
    ));
    assert_eq!(acc.x, MAX_RELATIVE_MOUSE_DELTA);
    assert_eq!(acc.y, -MAX_RELATIVE_MOUSE_DELTA);
}

#[test]
fn barriers_and_modifier_or_mode_changes_never_merge() {
    let mut abs_move = mk_mouse(MOUSE_TYPE_MOVE, 0, 10, 10, vec![]);
    assert!(!try_merge_mouse_event(
        &mut abs_move,
        &mk_mouse(MOUSE_TYPE_DOWN, BTN_LEFT, 10, 10, vec![])
    ));
    assert!(!try_merge_mouse_event(
        &mut abs_move,
        &mk_mouse(MOUSE_TYPE_UP, BTN_LEFT, 10, 10, vec![])
    ));
    assert!(!try_merge_mouse_event(
        &mut abs_move,
        &mk_mouse(MOUSE_TYPE_WHEEL, 0, 0, 120, vec![])
    ));
    assert!(!try_merge_mouse_event(
        &mut abs_move,
        &mk_mouse(MOUSE_TYPE_TRACKPAD, 0, 0, 10, vec![])
    ));
    assert!(!try_merge_mouse_event(
        &mut abs_move,
        &mk_mouse(MOUSE_TYPE_MOVE_RELATIVE, 0, 5, 5, vec![])
    ));
    assert!(!try_merge_mouse_event(
        &mut abs_move,
        &mk_mouse(MOUSE_TYPE_MOVE, 0, 20, 20, vec![1])
    ));
    assert!(!try_merge_mouse_event(
        &mut abs_move,
        &mk_mouse(MOUSE_TYPE_MOVE, BTN_LEFT, 20, 20, vec![])
    ));

    assert!(is_interactive_mouse_barrier(&mk_mouse(
        MOUSE_TYPE_DOWN,
        BTN_LEFT,
        0,
        0,
        vec![]
    )));
    assert!(is_interactive_mouse_barrier(&mk_mouse(
        MOUSE_TYPE_UP,
        BTN_LEFT,
        0,
        0,
        vec![]
    )));
    assert!(is_interactive_mouse_barrier(&mk_mouse(
        MOUSE_TYPE_WHEEL,
        0,
        0,
        1,
        vec![]
    )));
    assert!(!is_interactive_mouse_barrier(&mk_mouse(
        MOUSE_TYPE_MOVE,
        0,
        1,
        1,
        vec![]
    )));
    assert!(is_coalescable_mouse(&mk_mouse(
        MOUSE_TYPE_MOVE,
        0,
        1,
        1,
        vec![]
    )));
    assert!(is_coalescable_mouse(&mk_mouse(
        MOUSE_TYPE_MOVE_RELATIVE,
        0,
        1,
        1,
        vec![]
    )));
    assert!(!is_coalescable_mouse(&mk_mouse(
        MOUSE_TYPE_DOWN,
        BTN_LEFT,
        1,
        1,
        vec![]
    )));
}

#[test]
fn macos_fifo_preserves_exact_drag_and_marquee_causal_order() {
    let mut fifo: CoalescingFifo<MouseEvent, &'static str> = CoalescingFifo::new();

    assert!(fifo.push_move(
        mk_mouse(MOUSE_TYPE_MOVE, 0, 10, 10, vec![]),
        try_merge_mouse_event
    ));
    assert!(!fifo.push_move(
        mk_mouse(MOUSE_TYPE_MOVE, 0, 50, 50, vec![]),
        try_merge_mouse_event
    ));
    assert!(!fifo.push_barrier("DOWN_LEFT"));
    assert!(!fifo.push_move(
        mk_mouse(MOUSE_TYPE_MOVE, 0, 60, 60, vec![]),
        try_merge_mouse_event
    ));
    assert!(!fifo.push_move(
        mk_mouse(MOUSE_TYPE_MOVE, 0, 200, 180, vec![]),
        try_merge_mouse_event
    ));
    assert!(!fifo.push_barrier("UP_LEFT"));
    assert!(!fifo.push_move(
        mk_mouse(MOUSE_TYPE_MOVE, 0, 210, 190, vec![]),
        try_merge_mouse_event
    ));
    assert!(!fifo.push_barrier("KEY_CTRL_C"));

    let mut log = Vec::new();
    while let Some(entry) = fifo.pop_next() {
        match entry {
            FifoEntry::Move(m) => log.push(format!("MOVE({},{})", m.x, m.y)),
            FifoEntry::Barrier(b) => log.push(b.to_string()),
        }
    }

    assert_eq!(
        log,
        vec![
            "MOVE(50,50)",
            "DOWN_LEFT",
            "MOVE(200,180)",
            "UP_LEFT",
            "MOVE(210,190)",
            "KEY_CTRL_C",
        ]
    );

    assert!(fifo.push_barrier("NEXT_CLICK"));
    assert!(fifo.pop_next().is_some());
    assert!(!fifo.finish_batch());
    assert!(fifo.push_barrier("AFTER_BATCH"));
}

#[test]
fn macos_fifo_preserves_gaming_relative_aim_before_shoot() {
    let mut fifo: CoalescingFifo<MouseEvent, &'static str> = CoalescingFifo::new();
    assert!(fifo.push_move(
        mk_mouse(MOUSE_TYPE_MOVE_RELATIVE, 0, 15, -4, vec![]),
        try_merge_mouse_event
    ));
    assert!(!fifo.push_move(
        mk_mouse(MOUSE_TYPE_MOVE_RELATIVE, 0, 25, -6, vec![]),
        try_merge_mouse_event
    ));
    assert!(!fifo.push_barrier("SHOOT_DOWN"));
    assert!(!fifo.push_move(
        mk_mouse(MOUSE_TYPE_MOVE_RELATIVE, 0, -10, 3, vec![]),
        try_merge_mouse_event
    ));
    assert!(!fifo.push_barrier("SHOOT_UP"));

    let mut log = Vec::new();
    while let Some(entry) = fifo.pop_next() {
        match entry {
            FifoEntry::Move(m) => log.push(format!("REL({},{})", m.x, m.y)),
            FifoEntry::Barrier(b) => log.push(b.to_string()),
        }
    }

    assert_eq!(
        log,
        vec!["REL(40,-10)", "SHOOT_DOWN", "REL(-10,3)", "SHOOT_UP"]
    );
}

#[test]
fn client_scheduler_drag_has_zero_timer_delay_and_exact_click_flush() {
    let (tx, mut rx) = unbounded_channel::<Data>();
    let mut sched = ClientUiScheduler::new();

    // 1. Initial hover emits immediately.
    tx.send(mk_mouse_data(MOUSE_TYPE_MOVE, 0, 100, 100, vec![])).unwrap();
    let e1 = block_on(sched.recv(&mut rx)).unwrap();
    assert_eq!(e1, mk_mouse_data(MOUSE_TYPE_MOVE, 0, 100, 100, vec![]));

    // 2. Rapid hover + immediate left DOWN (simulating fast click-to-drag within <1ms):
    //    MUST flush exact latest hover (112, 104) BEFORE DOWN with 0ms hover-timer stall!
    tx.send(mk_mouse_data(MOUSE_TYPE_MOVE, 0, 105, 101, vec![])).unwrap();
    tx.send(mk_mouse_data(MOUSE_TYPE_MOVE, 0, 112, 104, vec![])).unwrap();
    tx.send(mk_mouse_data(MOUSE_TYPE_DOWN, BTN_LEFT, 112, 104, vec![])).unwrap();

    let t0 = Instant::now();
    let e2 = block_on(sched.recv(&mut rx)).unwrap();
    let e3 = block_on(sched.recv(&mut rx)).unwrap();
    assert!(t0.elapsed() < Duration::from_millis(2), "click barrier must flush immediately");
    assert_eq!(e2, mk_mouse_data(MOUSE_TYPE_MOVE, 0, 112, 104, vec![]));
    assert_eq!(e3, mk_mouse_data(MOUSE_TYPE_DOWN, BTN_LEFT, 112, 104, vec![]));

    // 3. Individual drag moves sent back-to-back while LEFT button held:
    //    MUST NOT incur the 4ms hover window! Each sample emits immediately.
    let t_drag = Instant::now();
    for step in 1..=5 {
        let pt = mk_mouse_data(MOUSE_TYPE_MOVE, 0, 112 + step * 10, 104 + step * 5, vec![]);
        tx.send(pt.clone()).unwrap();
        let got = block_on(sched.recv(&mut rx)).unwrap();
        assert_eq!(got, pt);
    }
    assert!(
        t_drag.elapsed() < Duration::from_millis(3),
        "5 sequential drag points must not hit 4ms hover pacing (took {:?})",
        t_drag.elapsed()
    );

    // 4. Simultaneous L+R button drag (games/CAD): releasing R must keep L drag unthrottled!
    tx.send(mk_mouse_data(MOUSE_TYPE_DOWN, BTN_RIGHT, 162, 129, vec![])).unwrap();
    let _ = block_on(sched.recv(&mut rx)).unwrap();
    tx.send(mk_mouse_data(MOUSE_TYPE_UP, BTN_RIGHT, 162, 129, vec![])).unwrap();
    let _ = block_on(sched.recv(&mut rx)).unwrap();
    let t_still_dragging = Instant::now();
    let drag_after_r_up = mk_mouse_data(MOUSE_TYPE_MOVE, 0, 220, 170, vec![]);
    tx.send(drag_after_r_up.clone()).unwrap();
    assert_eq!(block_on(sched.recv(&mut rx)).unwrap(), drag_after_r_up);
    assert!(t_still_dragging.elapsed() < Duration::from_millis(2));

    // 5. Congested drag backlog followed by UP: collapses backlog to exact endpoint before UP!
    tx.send(mk_mouse_data(MOUSE_TYPE_MOVE, 0, 230, 180, vec![])).unwrap();
    tx.send(mk_mouse_data(MOUSE_TYPE_MOVE, 0, 260, 200, vec![])).unwrap();
    tx.send(mk_mouse_data(MOUSE_TYPE_MOVE, 0, 300, 250, vec![])).unwrap();
    tx.send(mk_mouse_data(MOUSE_TYPE_UP, BTN_LEFT, 300, 250, vec![])).unwrap();
    assert_eq!(
        block_on(sched.recv(&mut rx)).unwrap(),
        mk_mouse_data(MOUSE_TYPE_MOVE, 0, 300, 250, vec![])
    );
    assert_eq!(
        block_on(sched.recv(&mut rx)).unwrap(),
        mk_mouse_data(MOUSE_TYPE_UP, BTN_LEFT, 300, 250, vec![])
    );
}

#[test]
fn client_scheduler_gaming_relative_is_zero_delay_and_lossless() {
    let (tx, mut rx) = unbounded_channel::<Data>();
    let mut sched = ClientUiScheduler::new();

    // 1. Activation marker (0, 0) preserved verbatim.
    tx.send(mk_mouse_data(MOUSE_TYPE_MOVE_RELATIVE, 0, 0, 0, vec![])).unwrap();
    assert_eq!(
        block_on(sched.recv(&mut rx)).unwrap(),
        mk_mouse_data(MOUSE_TYPE_MOVE_RELATIVE, 0, 0, 0, vec![])
    );

    // 2. Rapid sequential relative moves have 0ms hover-timer delay!
    let t0 = Instant::now();
    for i in 1..=5 {
        let ev = mk_mouse_data(MOUSE_TYPE_MOVE_RELATIVE, 0, i, -i, vec![]);
        tx.send(ev.clone()).unwrap();
        assert_eq!(block_on(sched.recv(&mut rx)).unwrap(), ev);
    }
    assert!(t0.elapsed() < Duration::from_millis(3));

    // 3. Backlogged relative burst + click barrier sums deltas losslessly before click!
    tx.send(mk_mouse_data(MOUSE_TYPE_MOVE_RELATIVE, 0, 10, -2, vec![])).unwrap();
    tx.send(mk_mouse_data(MOUSE_TYPE_MOVE_RELATIVE, 0, 15, -5, vec![])).unwrap();
    tx.send(mk_mouse_data(MOUSE_TYPE_MOVE_RELATIVE, 0, -5, 1, vec![])).unwrap();
    tx.send(mk_mouse_data(MOUSE_TYPE_DOWN, BTN_LEFT, 0, 0, vec![])).unwrap();
    assert_eq!(
        block_on(sched.recv(&mut rx)).unwrap(),
        mk_mouse_data(MOUSE_TYPE_MOVE_RELATIVE, 0, 20, -6, vec![])
    );
    assert_eq!(
        block_on(sched.recv(&mut rx)).unwrap(),
        mk_mouse_data(MOUSE_TYPE_DOWN, BTN_LEFT, 0, 0, vec![])
    );
}

#[test]
fn client_scheduler_prioritizes_input_over_clipboard_with_anti_starvation() {
    let (tx, mut rx) = unbounded_channel::<Data>();
    let mut sched = ClientUiScheduler::new();

    // Queue 3 bulk clipboards BEFORE 10 keyboard inputs
    for i in 0..3 {
        tx.send(Data::Message(mk_clip_msg(i))).unwrap();
    }
    for k in 0..10 {
        tx.send(mk_key_data(k)).unwrap();
    }
    tx.close();

    let mut results = Vec::new();
    while let Some(item) = block_on(sched.recv(&mut rx)) {
        results.push(item);
    }
    assert_eq!(results.len(), 13);
    // First 8 items must be keys 0..8, 9th must be clipboard 0 (8:1 anti-starvation),
    // then keys 8..10, then remaining clipboards 1..3.
    for k in 0..8 {
        assert_eq!(results[k], mk_key_data(k as i32));
    }
    assert_eq!(results[8], Data::Message(mk_clip_msg(0)));
    assert_eq!(results[9], mk_key_data(8));
    assert_eq!(results[10], mk_key_data(9));
    assert_eq!(results[11], Data::Message(mk_clip_msg(1)));
    assert_eq!(results[12], Data::Message(mk_clip_msg(2)));
}

#[test]
fn server_priority_rx_coalesces_cursor_and_prioritizes_control() {
    let (tx, rx_raw) = unbounded_channel::<(Instant, Arc<Message>)>();
    let mut rx = ServerPriorityRx::new(rx_raw);
    let now = Instant::now();

    // Bulk clipboard arrived first, followed by stale + fresh cursor positions and audio
    tx.send((now, Arc::new(mk_clip_msg(1)))).unwrap();
    tx.send((now, Arc::new(mk_clip_msg(2)))).unwrap();
    tx.send((now, Arc::new(mk_cursor_msg(10, 10)))).unwrap();
    tx.send((now, Arc::new(mk_cursor_msg(20, 20)))).unwrap();
    tx.send((now, Arc::new(mk_cursor_msg(99, 88)))).unwrap();
    tx.send((now, Arc::new(mk_audio_msg(42)))).unwrap();
    tx.close();

    let mut out = Vec::new();
    while let Some((_, msg)) = block_on(rx.recv()) {
        out.push((*msg).clone());
    }
    assert_eq!(
        out,
        vec![
            mk_cursor_msg(99, 88), // coalesced to latest & prioritized ahead of clipboard!
            mk_audio_msg(42),      // audio prioritized ahead of clipboard!
            mk_clip_msg(1),
            mk_clip_msg(2),
        ]
    );
}

#[test]
fn idle_gate_wakes_immediately_and_never_misses_concurrent_notify() {
    let gate = IdleGate::default();

    let seen = gate.generation();
    gate.notify();
    let t0 = Instant::now();
    gate.wait_if_unchanged(seen);
    assert!(t0.elapsed() < Duration::from_millis(50));

    let gate2 = gate.clone();
    let active = Arc::new(AtomicBool::new(false));
    let active2 = active.clone();
    let waiter = thread::spawn(move || {
        let seen = gate2.generation();
        if !active2.load(Ordering::Acquire) {
            gate2.wait_if_unchanged(seen);
        }
        active2.load(Ordering::Acquire)
    });
    thread::sleep(Duration::from_millis(20));
    active.store(true, Ordering::Release);
    gate.notify();
    assert!(waiter.join().unwrap());
}

#[test]
fn idle_reaper_active_conn_guard_and_linux_rss() {
    assert_eq!(active_connection_count(), 0);
    {
        let _g1 = ActiveConnGuard::acquire();
        assert_eq!(active_connection_count(), 1);
        {
            let _g2 = ActiveConnGuard::acquire();
            assert_eq!(active_connection_count(), 2);
        }
        assert_eq!(active_connection_count(), 1);
    }
    assert_eq!(active_connection_count(), 0);

    #[cfg(target_os = "linux")]
    {
        let rss = current_rss_bytes().expect("Linux /proc/self/statm RSS should succeed");
        assert!(rss > 0);
    }
}
