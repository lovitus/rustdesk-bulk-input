#!/usr/bin/env python3
"""Anchored, idempotent Rust low-latency / CPU / memory performance overlay patcher.

Design principles:
- All substantive logic lives in isolated overlay modules:
    overlay/rust/hbb_common/perf_ext_net.rs  -> up/libs/hbb_common/src/perf_ext_net.rs
    overlay/rust/perf_ext/*.rs               -> up/src/perf_ext/*.rs
- Upstream files receive ONLY minimal, anchored, idempotent hooks.
- Never modifies: *.proto, src/flutter_ffi.rs, flutter/**, Cargo.toml, Cargo.lock.
- Safe to run repeatedly (idempotent) and fails fast on upstream anchor drift.
"""

from pathlib import Path
import shutil
import sys


OVERLAY_RUST = Path(__file__).resolve().parent.parent / 'overlay' / 'rust'


def read_utf8(p: Path) -> str:
    return p.read_text(encoding='utf-8')


def write_utf8(p: Path, content: str) -> None:
    p.write_text(content, encoding='utf-8')


def patch_once(text: str, old: str, new: str, label: str, marker: str = None) -> str:
    check = marker if marker is not None else new
    if check in text:
        return text
    n = text.count(old)
    if n != 1:
        sys.exit(f'[perf] anchor {label!r} matched {n} times (expected 1)')
    return text.replace(old, new, 1)


def copy_rust_overlays(up: Path) -> None:
    # 1. hbb_common TCP tuning module
    hbb_src = up / 'libs/hbb_common/src'
    if not hbb_src.is_dir():
        sys.exit(f'[perf] missing submodule directory: {hbb_src} (checkout with submodules: recursive)')
    shutil.copy2(OVERLAY_RUST / 'hbb_common/perf_ext_net.rs', hbb_src / 'perf_ext_net.rs')

    # 2. src/perf_ext/* isolated modules
    dst_dir = up / 'src/perf_ext'
    dst_dir.mkdir(parents=True, exist_ok=True)
    for src_file in sorted((OVERLAY_RUST / 'perf_ext').glob('*.rs')):
        shutil.copy2(src_file, dst_dir / src_file.name)


def patch_hbb_common(up: Path) -> None:
    # libs/hbb_common/src/lib.rs: declare pub mod perf_ext_net;
    p = up / 'libs/hbb_common/src/lib.rs'
    s = read_utf8(p)
    s = patch_once(
        s,
        'pub mod tcp;\n',
        'pub mod tcp;\npub mod perf_ext_net;\n',
        'hbb_common lib.rs pub mod perf_ext_net',
        marker='pub mod perf_ext_net;',
    )
    write_utf8(p, s)

    # libs/hbb_common/src/tcp.rs: apply TCP_NOTSENT_LOWAT on outbound TCP connect
    p = up / 'libs/hbb_common/src/tcp.rs'
    s = read_utf8(p)
    s = patch_once(
        s,
        '                Ok(stream) => {\n                    stream.set_nodelay(true).ok();\n',
        '                Ok(stream) => {\n'
        '                    stream.set_nodelay(true).ok();\n'
        '                    crate::perf_ext_net::tune_tcp_stream(&stream);\n',
        'hbb_common tcp.rs tune_tcp_stream',
        marker='crate::perf_ext_net::tune_tcp_stream(&stream);',
    )
    write_utf8(p, s)

    # libs/hbb_common/src/proxy.rs: apply TCP_NOTSENT_LOWAT on proxied TCP connect
    p = up / 'libs/hbb_common/src/proxy.rs'
    s = read_utf8(p)
    s = patch_once(
        s,
        '        stream.set_nodelay(true).ok();\n        Ok(stream)\n',
        '        stream.set_nodelay(true).ok();\n'
        '        crate::perf_ext_net::tune_tcp_stream(&stream);\n'
        '        Ok(stream)\n',
        'hbb_common proxy.rs tune_tcp_stream',
        marker='crate::perf_ext_net::tune_tcp_stream(&stream);',
    )
    write_utf8(p, s)


def patch_lib_rs(up: Path) -> None:
    p = up / 'src/lib.rs'
    s = read_utf8(p)
    s = patch_once(
        s,
        'mod kcp_stream;\n',
        'mod kcp_stream;\n/// cbindgen:ignore\npub(crate) mod perf_ext;\n',
        'src/lib.rs pub(crate) mod perf_ext',
        marker='pub(crate) mod perf_ext;',
    )
    write_utf8(p, s)


def patch_server_rs(up: Path) -> None:
    p = up / 'src/server.rs'
    s = read_utf8(p)

    # 1. TCP_NOTSENT_LOWAT on accepted TCP streams
    s = patch_once(
        s,
        '        drop(slot);\n        stream.set_nodelay(true).ok();\n',
        '        drop(slot);\n'
        '        stream.set_nodelay(true).ok();\n'
        '        hbb_common::perf_ext_net::tune_tcp_stream(&stream);\n',
        'src/server.rs accept_connection_ tune_tcp_stream',
        marker='hbb_common::perf_ext_net::tune_tcp_stream(&stream);',
    )

    # 2. Reduce check_zombie idle polling from 10Hz to 1Hz when CHILD_PROCESS is empty
    s = patch_once(
        s,
        '        drop(lock);\n        std::thread::sleep(Duration::from_millis(100));\n',
        '        let empty = lock.is_empty();\n'
        '        drop(lock);\n'
        '        std::thread::sleep(Duration::from_millis(if empty { 1000 } else { 100 }));\n',
        'src/server.rs check_zombie adaptive sleep',
        marker='if empty { 1000 } else { 100 }',
    )

    # 3. Start supervisor-verified idle RSS reaper in --server mode
    s = patch_once(
        s,
        '        crate::common::set_server_running(true);\n',
        '        crate::common::set_server_running(true);\n'
        '        crate::perf_ext::idle_reaper::start_if_eligible();\n',
        'src/server.rs start_server idle_reaper',
        marker='crate::perf_ext::idle_reaper::start_if_eligible();',
    )

    write_utf8(p, s)


def patch_rendezvous_mediator_rs(up: Path) -> None:
    p = up / 'src/rendezvous_mediator.rs'
    s = read_utf8(p)

    # 1. direct_server accepted TCP stream
    s = patch_once(
        s,
        '            if let Ok(Ok((stream, addr))) = hbb_common::timeout(1000, l.accept()).await {\n'
        '                stream.set_nodelay(true).ok();\n',
        '            if let Ok(Ok((stream, addr))) = hbb_common::timeout(1000, l.accept()).await {\n'
        '                stream.set_nodelay(true).ok();\n'
        '                hbb_common::perf_ext_net::tune_tcp_stream(&stream);\n',
        'src/rendezvous_mediator.rs direct_server tune_tcp_stream',
        marker='                stream.set_nodelay(true).ok();\n'
        '                hbb_common::perf_ext_net::tune_tcp_stream(&stream);\n',
    )

    # 2. accept_punched_connection accepted TCP stream
    s = patch_once(
        s,
        '    use crate::server::create_tcp_connection;\n\n'
        '    stream.set_nodelay(true).ok();\n',
        '    use crate::server::create_tcp_connection;\n\n'
        '    stream.set_nodelay(true).ok();\n'
        '    hbb_common::perf_ext_net::tune_tcp_stream(&stream);\n',
        'src/rendezvous_mediator.rs accept_punched_connection tune_tcp_stream',
        marker='    stream.set_nodelay(true).ok();\n    hbb_common::perf_ext_net::tune_tcp_stream(&stream);\n',
    )

    write_utf8(p, s)


def patch_service_rs(up: Path) -> None:
    p = up / 'src/server/service.rs'
    s = read_utf8(p)

    # 1. Add IdleGate field to ServiceInner (derives Default)
    s = patch_once(
        s,
        '    options: HashMap<String, String>,\n}\n',
        '    options: HashMap<String, String>,\n'
        '    idle_gate: crate::perf_ext::idle_park::IdleGate,\n}\n',
        'src/server/service.rs ServiceInner idle_gate field',
        marker='idle_gate: crate::perf_ext::idle_park::IdleGate,',
    )

    # 2. Notify IdleGate on on_subscribe (after releasing RwLock write guard)
    s = patch_once(
        s,
        '    fn on_subscribe(&self, sub: ConnInner) {\n'
        '        let mut lock = self.0.write().unwrap();\n'
        '        if lock.subscribes.get(&sub.id()).is_some() {\n'
        '            return;\n'
        '        }\n'
        '        if lock.need_snapshot {\n'
        '            lock.new_subscribes.insert(sub.id(), sub.into());\n'
        '        } else {\n'
        '            lock.subscribes.insert(sub.id(), sub.into());\n'
        '        }\n'
        '    }\n',
        '    fn on_subscribe(&self, sub: ConnInner) {\n'
        '        let gate = {\n'
        '            let mut lock = self.0.write().unwrap();\n'
        '            if lock.subscribes.get(&sub.id()).is_some() {\n'
        '                return;\n'
        '            }\n'
        '            if lock.need_snapshot {\n'
        '                lock.new_subscribes.insert(sub.id(), sub.into());\n'
        '            } else {\n'
        '                lock.subscribes.insert(sub.id(), sub.into());\n'
        '            }\n'
        '            lock.idle_gate.clone()\n'
        '        };\n'
        '        gate.notify();\n'
        '    }\n',
        'src/server/service.rs on_subscribe notify',
        marker='lock.idle_gate.clone()\n        };\n        gate.notify();',
    )

    # 3. Notify IdleGate in join() before handle.join() so parked threads exit immediately
    s = patch_once(
        s,
        '    fn join(&self) {\n'
        '        self.0.write().unwrap().active = false;\n'
        '        let handle = self.0.write().unwrap().handle.take();\n',
        '    fn join(&self) {\n'
        '        let (handle, gate) = {\n'
        '            let mut lock = self.0.write().unwrap();\n'
        '            lock.active = false;\n'
        '            (lock.handle.take(), lock.idle_gate.clone())\n'
        '        };\n'
        '        gate.notify();\n',
        'src/server/service.rs join notify',
        marker='(lock.handle.take(), lock.idle_gate.clone())',
    )

    # 4. Helper method idle_gate() on ServiceTmpl
    s = patch_once(
        s,
        '    #[inline]\n'
        '    pub fn has_subscribes(&self) -> bool {\n'
        '        self.0.read().unwrap().has_subscribes()\n'
        '    }\n',
        '    #[inline]\n'
        '    pub fn has_subscribes(&self) -> bool {\n'
        '        self.0.read().unwrap().has_subscribes()\n'
        '    }\n\n'
        '    #[inline]\n'
        '    fn idle_gate(&self) -> crate::perf_ext::idle_park::IdleGate {\n'
        '        self.0.read().unwrap().idle_gate.clone()\n'
        '    }\n',
        'src/server/service.rs idle_gate getter',
        marker='fn idle_gate(&self) -> crate::perf_ext::idle_park::IdleGate',
    )

    # 5. Condvar park in ServiceTmpl::repeat when idle (strictly AFTER state.reset())
    s = patch_once(
        s,
        '                } else if may_reset {\n'
        '                    state.reset();\n'
        '                    may_reset = false;\n'
        '                }\n'
        '                let elapsed = now.elapsed();\n'
        '                if elapsed < interval {\n'
        '                    thread::sleep(interval - elapsed);\n'
        '                }\n',
        '                } else {\n'
        '                    if may_reset {\n'
        '                        state.reset();\n'
        '                        may_reset = false;\n'
        '                    }\n'
        '                    if crate::perf_ext::idle_park_enabled() {\n'
        '                        let gate = sp.idle_gate();\n'
        '                        let seen = gate.generation();\n'
        '                        if sp.active() && !sp.has_subscribes() {\n'
        '                            gate.wait_if_unchanged(seen);\n'
        '                        }\n'
        '                        continue;\n'
        '                    }\n'
        '                }\n'
        '                let elapsed = now.elapsed();\n'
        '                if elapsed < interval {\n'
        '                    thread::sleep(interval - elapsed);\n'
        '                }\n',
        'src/server/service.rs repeat idle park',
        marker='if crate::perf_ext::idle_park_enabled() {\n                        let gate = sp.idle_gate();',
    )

    # 6. Condvar park in ServiceTmpl::run when idle
    s = patch_once(
        s,
        '                    } else {\n'
        '                        log::debug!("Exit {} service inner loop", sp.name());\n'
        '                    }\n'
        '                }\n'
        '                thread::sleep(time::Duration::from_millis(HIBERNATE_TIMEOUT));\n',
        '                    } else {\n'
        '                        log::debug!("Exit {} service inner loop", sp.name());\n'
        '                    }\n'
        '                    thread::sleep(time::Duration::from_millis(HIBERNATE_TIMEOUT));\n'
        '                } else if crate::perf_ext::idle_park_enabled() {\n'
        '                    let gate = sp.idle_gate();\n'
        '                    let seen = gate.generation();\n'
        '                    if sp.active() && !sp.has_subscribes() {\n'
        '                        gate.wait_if_unchanged(seen);\n'
        '                    }\n'
        '                } else {\n'
        '                    thread::sleep(time::Duration::from_millis(HIBERNATE_TIMEOUT));\n'
        '                }\n',
        'src/server/service.rs run idle park',
        marker='} else if crate::perf_ext::idle_park_enabled() {\n                    let gate = sp.idle_gate();',
    )

    write_utf8(p, s)


def patch_input_service_rs(up: Path) -> None:
    p = up / 'src/server/input_service.rs'
    s = read_utf8(p)

    # 1. Raise active cursor shape & position polling from 30Hz (33ms) to 60Hz (16ms)
    #    (0 wakeups when idle thanks to ServiceTmpl IdleGate parking)
    s = patch_once(
        s,
        '    ServiceTmpl::<MouseCursorSub>::repeat::<StateCursor, _, _>(&svc.clone(), 33, run_cursor);\n',
        '    ServiceTmpl::<MouseCursorSub>::repeat::<StateCursor, _, _>(&svc.clone(), 16, run_cursor);\n',
        'src/server/input_service.rs new_cursor 60Hz',
        marker='repeat::<StateCursor, _, _>(&svc.clone(), 16, run_cursor)',
    )
    s = patch_once(
        s,
        '    GenericService::repeat::<StatePos, _, _>(&svc.clone(), 33, run_pos);\n',
        '    GenericService::repeat::<StatePos, _, _>(&svc.clone(), 16, run_pos);\n',
        'src/server/input_service.rs new_pos 60Hz',
        marker='repeat::<StatePos, _, _>(&svc.clone(), 16, run_pos)',
    )

    # 2. macOS single-in-flight FIFO coalescing for handle_mouse, handle_pointer, handle_key, reset_input_ondisconn
    s = patch_once(
        s,
        '    #[cfg(target_os = "macos")]\n'
        '    {\n'
        '        // having GUI (--server has tray, it is GUI too), run main GUI thread, otherwise crash\n'
        '        let evt = evt.clone();\n'
        '        QUEUE.exec_async(move || handle_mouse_(&evt, conn, username, argb, simulate, show_cursor));\n'
        '        return;\n'
        '    }\n',
        '    #[cfg(target_os = "macos")]\n'
        '    {\n'
        '        // having GUI (--server has tray, it is GUI too), run main GUI thread, otherwise crash\n'
        '        let evt = evt.clone();\n'
        '        crate::perf_ext::input_coalesce::macos::enqueue_mouse(\n'
        '            evt,\n'
        '            conn,\n'
        '            username,\n'
        '            argb,\n'
        '            simulate,\n'
        '            show_cursor,\n'
        '        );\n'
        '        return;\n'
        '    }\n',
        'src/server/input_service.rs macOS handle_mouse FIFO',
        marker='crate::perf_ext::input_coalesce::macos::enqueue_mouse(',
    )

    s = patch_once(
        s,
        '    #[cfg(target_os = "macos")]\n'
        '    {\n'
        '        // having GUI, run main GUI thread, otherwise crash\n'
        '        let evt = evt.clone();\n'
        '        QUEUE.exec_async(move || handle_pointer_(&evt, conn));\n'
        '        return;\n'
        '    }\n',
        '    #[cfg(target_os = "macos")]\n'
        '    {\n'
        '        // having GUI, run main GUI thread, otherwise crash\n'
        '        let evt = evt.clone();\n'
        '        crate::perf_ext::input_coalesce::macos::enqueue_barrier(move || handle_pointer_(&evt, conn));\n'
        '        return;\n'
        '    }\n',
        'src/server/input_service.rs macOS handle_pointer barrier',
        marker='enqueue_barrier(move || handle_pointer_(&evt, conn))',
    )

    s = patch_once(
        s,
        '#[cfg(target_os = "macos")]\n'
        'pub fn handle_key(evt: &KeyEvent) {\n'
        '    // having GUI, run main GUI thread, otherwise crash\n'
        '    let evt = evt.clone();\n'
        '    QUEUE.exec_async(move || handle_key_(&evt));\n',
        '#[cfg(target_os = "macos")]\n'
        'pub fn handle_key(evt: &KeyEvent) {\n'
        '    // having GUI, run main GUI thread, otherwise crash\n'
        '    let evt = evt.clone();\n'
        '    crate::perf_ext::input_coalesce::macos::enqueue_barrier(move || handle_key_(&evt));\n',
        'src/server/input_service.rs macOS handle_key barrier',
        marker='enqueue_barrier(move || handle_key_(&evt))',
    )

    s = patch_once(
        s,
        '#[cfg(target_os = "macos")]\n'
        'pub fn reset_input_ondisconn() {\n'
        '    QUEUE.exec_async(reset_input);\n'
        '}\n',
        '#[cfg(target_os = "macos")]\n'
        'pub fn reset_input_ondisconn() {\n'
        '    crate::perf_ext::input_coalesce::macos::enqueue_barrier(reset_input);\n'
        '}\n',
        'src/server/input_service.rs macOS reset_input_ondisconn barrier',
        marker='enqueue_barrier(reset_input)',
    )

    write_utf8(p, s)


def patch_connection_rs(up: Path) -> None:
    p = up / 'src/server/connection.rs'
    s = read_utf8(p)

    # 1. RAII active connection counter for desktop idle RSS reaper
    s = patch_once(
        s,
        '        let _raii_id = raii::ConnectionID::new(id);\n',
        '        let _raii_id = raii::ConnectionID::new(id);\n'
        '        #[cfg(not(any(target_os = "android", target_os = "ios")))]\n'
        '        let _perf_conn_guard = crate::perf_ext::idle_reaper::ActiveConnGuard::acquire();\n',
        'src/server/connection.rs ActiveConnGuard',
        marker='crate::perf_ext::idle_reaper::ActiveConnGuard::acquire()',
    )

    # 2. Wrap server outgoing `rx` in ServerPriorityRx (control/cursor/audio > clipboard/file)
    s = patch_once(
        s,
        '        let (tx, mut rx) = mpsc::unbounded_channel::<(Instant, Arc<Message>)>();\n',
        '        let (tx, rx_raw) = mpsc::unbounded_channel::<(Instant, Arc<Message>)>();\n'
        '        let mut rx = crate::perf_ext::prio_rx::ServerPriorityRx::new(rx_raw);\n',
        'src/server/connection.rs ServerPriorityRx',
        marker='crate::perf_ext::prio_rx::ServerPriorityRx::new(rx_raw)',
    )

    # 3. Move notify_video_frame_fetched AFTER conn.stream.send(&value).await for true post-write backpressure
    s = patch_once(
        s,
        '                Some((instant, value)) = rx_video.recv() => {\n'
        '                    if !conn.video_ack_required {\n'
        '                        if let Some(message::Union::VideoFrame(vf)) = &value.union {\n'
        '                            video_service::notify_video_frame_fetched(vf.display as usize, id, Some(instant.into()));\n'
        '                        }\n'
        '                    }\n'
        '                    if let Err(err) = conn.stream.send(&value as &Message).await {\n'
        '                        conn.on_close(&err.to_string(), false).await;\n'
        '                        break;\n'
        '                    }\n'
        '                },\n',
        '                Some((instant, value)) = rx_video.recv() => {\n'
        '                    let post_notify = crate::perf_ext::post_send_notify_enabled();\n'
        '                    if !post_notify && !conn.video_ack_required {\n'
        '                        if let Some(message::Union::VideoFrame(vf)) = &value.union {\n'
        '                            video_service::notify_video_frame_fetched(vf.display as usize, id, Some(instant.into()));\n'
        '                        }\n'
        '                    }\n'
        '                    if let Err(err) = conn.stream.send(&value as &Message).await {\n'
        '                        conn.on_close(&err.to_string(), false).await;\n'
        '                        break;\n'
        '                    }\n'
        '                    if post_notify && !conn.video_ack_required {\n'
        '                        if let Some(message::Union::VideoFrame(vf)) = &value.union {\n'
        '                            video_service::notify_video_frame_fetched(vf.display as usize, id, Some(instant.into()));\n'
        '                        }\n'
        '                    }\n'
        '                },\n',
        'src/server/connection.rs post-send notify_video_frame_fetched',
        marker='let post_notify = crate::perf_ext::post_send_notify_enabled();',
    )

    # 4. Host-side handle_input backlog coalescing (drag & gaming relative-delta safe) + Windows DXGI wake
    s = patch_once(
        s,
        '        #[cfg(target_os = "macos")]\n'
        '        reset_input_ondisconn();\n'
        '        loop {\n'
        '            match receiver.recv_timeout(std::time::Duration::from_millis(500)) {\n'
        '                Ok(v) => match v {\n'
        '                    MessageInput::Mouse(mouse_input) => {\n'
        '                        handle_mouse(\n'
        '                            &mouse_input.msg,\n'
        '                            mouse_input.conn_id,\n'
        '                            mouse_input.username,\n'
        '                            mouse_input.argb,\n'
        '                            mouse_input.simulate,\n'
        '                            mouse_input.show_cursor,\n'
        '                        );\n'
        '                    }\n'
        '                    MessageInput::Key((mut msg, press)) => {\n'
        '                        // Set the press state to false, use `down` only in `handle_key()`.\n'
        '                        msg.press = false;\n'
        '                        if press {\n'
        '                            msg.down = true;\n'
        '                        }\n'
        '                        CLICK_TIME.store(get_time(), Ordering::SeqCst);\n'
        '                        handle_key(&msg);\n'
        '                        if press {\n'
        '                            msg.down = false;\n'
        '                            handle_key(&msg);\n'
        '                        }\n'
        '                    }\n',
        '        #[cfg(target_os = "macos")]\n'
        '        reset_input_ondisconn();\n'
        '        let mut pending_input: Option<MessageInput> = None;\n'
        '        loop {\n'
        '            let next_msg = if let Some(v) = pending_input.take() {\n'
        '                Ok(v)\n'
        '            } else {\n'
        '                receiver.recv_timeout(std::time::Duration::from_millis(500))\n'
        '            };\n'
        '            match next_msg {\n'
        '                Ok(v) => match v {\n'
        '                    MessageInput::Mouse(mut mouse_input) => {\n'
        '                        if crate::perf_ext::coalesce_enabled()\n'
        '                            && crate::perf_ext::input_coalesce::is_coalescable_mouse(&mouse_input.msg)\n'
        '                        {\n'
        '                            for _ in 0..256 {\n'
        '                                match receiver.try_recv() {\n'
        '                                    Ok(MessageInput::Mouse(next_m)) => {\n'
        '                                        let merged = next_m.conn_id == mouse_input.conn_id\n'
        '                                            && next_m.simulate == mouse_input.simulate\n'
        '                                            && next_m.show_cursor == mouse_input.show_cursor\n'
        '                                            && next_m.argb == mouse_input.argb\n'
        '                                            && next_m.username == mouse_input.username\n'
        '                                            && crate::perf_ext::input_coalesce::try_merge_mouse_event(\n'
        '                                                &mut mouse_input.msg,\n'
        '                                                &next_m.msg,\n'
        '                                            );\n'
        '                                        if !merged {\n'
        '                                            pending_input = Some(MessageInput::Mouse(next_m));\n'
        '                                            break;\n'
        '                                        }\n'
        '                                    }\n'
        '                                    Ok(other) => {\n'
        '                                        pending_input = Some(other);\n'
        '                                        break;\n'
        '                                    }\n'
        '                                    Err(_) => break,\n'
        '                                }\n'
        '                            }\n'
        '                        }\n'
        '                        let wake_dxgi = crate::perf_ext::input_coalesce::is_interactive_mouse_barrier(&mouse_input.msg);\n'
        '                        handle_mouse(\n'
        '                            &mouse_input.msg,\n'
        '                            mouse_input.conn_id,\n'
        '                            mouse_input.username,\n'
        '                            mouse_input.argb,\n'
        '                            mouse_input.simulate,\n'
        '                            mouse_input.show_cursor,\n'
        '                        );\n'
        '                        if wake_dxgi {\n'
        '                            crate::perf_ext::win_boost::notify_input_activity();\n'
        '                        }\n'
        '                    }\n'
        '                    MessageInput::Key((mut msg, press)) => {\n'
        '                        // Set the press state to false, use `down` only in `handle_key()`.\n'
        '                        msg.press = false;\n'
        '                        if press {\n'
        '                            msg.down = true;\n'
        '                        }\n'
        '                        CLICK_TIME.store(get_time(), Ordering::SeqCst);\n'
        '                        handle_key(&msg);\n'
        '                        if press {\n'
        '                            msg.down = false;\n'
        '                            handle_key(&msg);\n'
        '                        }\n'
        '                        crate::perf_ext::win_boost::notify_input_activity();\n'
        '                    }\n',
        'src/server/connection.rs handle_input coalescing & DXGI wake',
        marker='let mut pending_input: Option<MessageInput> = None;',
    )

    write_utf8(p, s)


def patch_video_service_rs(up: Path) -> None:
    p = up / 'src/server/video_service.rs'
    s = read_utf8(p)

    # 1. Windows DXGI-only input-triggered sleep wakeup (zero effect on GDI / macOS / Android / Linux)
    s = patch_once(
        s,
        '        if elapsed < spf {\n'
        '            std::thread::sleep(spf - elapsed);\n'
        '        }\n',
        '        if elapsed < spf {\n'
        '            #[cfg(windows)]\n'
        '            crate::perf_ext::win_boost::sleep_or_wake(spf - elapsed, !c.is_gdi());\n'
        '            #[cfg(not(windows))]\n'
        '            std::thread::sleep(spf - elapsed);\n'
        '        }\n',
        'src/server/video_service.rs DXGI sleep_or_wake',
        marker='crate::perf_ext::win_boost::sleep_or_wake(spf - elapsed, !c.is_gdi());',
    )

    # 2. Hold SessionBoostGuard inside video_service::Raii (active 0 <-> 1 Windows boost)
    s = patch_once(
        s,
        'struct Raii {\n'
        '    display_idx: usize,\n'
        '    name: String,\n'
        '    try_vram: bool,\n'
        '}\n\n'
        'impl Raii {\n'
        '    fn new(display_idx: usize, name: String) -> Self {\n'
        '        log::info!("new video service: {}", name);\n'
        '        VIDEO_QOS.lock().unwrap().new_display(name.clone());\n'
        '        Raii {\n'
        '            display_idx,\n'
        '            name,\n'
        '            try_vram: true,\n'
        '        }\n'
        '    }\n'
        '}\n',
        'struct Raii {\n'
        '    display_idx: usize,\n'
        '    name: String,\n'
        '    try_vram: bool,\n'
        '    _perf_win_boost: crate::perf_ext::win_boost::SessionBoostGuard,\n'
        '}\n\n'
        'impl Raii {\n'
        '    fn new(display_idx: usize, name: String) -> Self {\n'
        '        log::info!("new video service: {}", name);\n'
        '        VIDEO_QOS.lock().unwrap().new_display(name.clone());\n'
        '        Raii {\n'
        '            display_idx,\n'
        '            name,\n'
        '            try_vram: true,\n'
        '            _perf_win_boost: crate::perf_ext::win_boost::SessionBoostGuard::acquire(),\n'
        '        }\n'
        '    }\n'
        '}\n',
        'src/server/video_service.rs Raii SessionBoostGuard',
        marker='_perf_win_boost: crate::perf_ext::win_boost::SessionBoostGuard,',
    )

    write_utf8(p, s)


def patch_client_io_loop_rs(up: Path) -> None:
    p = up / 'src/client/io_loop.rs'
    s = read_utf8(p)

    # 1. Acquire Windows boost guard & initialize ClientUiScheduler for this connection round
    s = patch_once(
        s,
        '                let mut last_rx_progress = peer.rx_progress();\n'
        '                let mut peer_gone = false;\n\n'
        '                loop {\n',
        '                let mut last_rx_progress = peer.rx_progress();\n'
        '                let mut peer_gone = false;\n'
        '                let _perf_win_boost = crate::perf_ext::win_boost::SessionBoostGuard::acquire();\n'
        '                let mut ui_sched = crate::perf_ext::prio_rx::ClientUiScheduler::new();\n\n'
        '                loop {\n',
        'src/client/io_loop.rs ClientUiScheduler & SessionBoostGuard',
        marker='let mut ui_sched = crate::perf_ext::prio_rx::ClientUiScheduler::new();',
    )

    # 2. Route outgoing UI receiver through cancel-safe ClientUiScheduler
    s = patch_once(
        s,
        '                        d = self.receiver.recv() => {\n',
        '                        d = ui_sched.recv(&mut self.receiver) => {\n',
        'src/client/io_loop.rs ui_sched.recv',
        marker='d = ui_sched.recv(&mut self.receiver) => {',
    )

    write_utf8(p, s)


def patch_scrap_codec_rs(up: Path) -> None:
    p = up / 'libs/scrap/src/common/codec.rs'
    s = read_utf8(p)

    # Disable high-latency CPU software AV1 (libaom) by default; prefers HW H.265/H.264 or VP9/VP8.
    # Reversible at runtime via RD_ALLOW_SW_AV1=1 or RD_PERF_DISABLE=1.
    s = patch_once(
        s,
        'fn disable_av1() -> bool {\n'
        '    // aom is very slow for x86 sciter version on windows x64\n'
        '    // disable it for all 32 bit platforms\n'
        '    std::mem::size_of::<usize>() == 4\n'
        '}\n',
        'fn disable_av1() -> bool {\n'
        '    // aom is very slow for x86 sciter version on windows x64\n'
        '    // disable it for all 32 bit platforms\n'
        '    if std::mem::size_of::<usize>() == 4 {\n'
        '        return true;\n'
        '    }\n'
        '    static DISABLED: std::sync::OnceLock<bool> = std::sync::OnceLock::new();\n'
        '    *DISABLED.get_or_init(|| {\n'
        '        let is_truthy = |name: &str| {\n'
        '            std::env::var(name)\n'
        '                .map(|v| matches!(v.trim().to_ascii_lowercase().as_str(), "1" | "true" | "yes" | "on"))\n'
        '                .unwrap_or(false)\n'
        '        };\n'
        '        !(is_truthy("RD_PERF_DISABLE") || is_truthy("RD_ALLOW_SW_AV1"))\n'
        '    })\n'
        '}\n',
        'libs/scrap/src/common/codec.rs disable_av1 software AV1 guard',
        marker='RD_ALLOW_SW_AV1',
    )

    write_utf8(p, s)


def apply_perf_patches(up: Path) -> None:
    copy_rust_overlays(up)
    patch_hbb_common(up)
    patch_lib_rs(up)
    patch_server_rs(up)
    patch_rendezvous_mediator_rs(up)
    patch_service_rs(up)
    patch_input_service_rs(up)
    patch_connection_rs(up)
    patch_video_service_rs(up)
    patch_client_io_loop_rs(up)
    patch_scrap_codec_rs(up)


if __name__ == '__main__':
    if len(sys.argv) != 2:
        sys.exit('usage: apply_perf.py <upstream-rustdesk-dir>')
    apply_perf_patches(Path(sys.argv[1]))
    print('perf patched')
