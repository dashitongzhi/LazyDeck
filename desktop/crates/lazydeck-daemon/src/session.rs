use crate::actions::execute_action;
use crate::config::ConfigSnapshot;
use anyhow::Result;
use lazydeck_input::InputBackend;
use lazydeck_protocol::{
    generate_nonce_hex, read_frame, verify_hmac_hex, write_frame, ActionResultPayload,
    AuthChallengePayload, AuthResultPayload, Frame, MouseButtonAction, MouseButtonKind,
    PROTOCOL_VERSION,
};
use lazydeck_transport::IncomingConnection;
use std::collections::VecDeque;
use std::sync::atomic::{AtomicBool, AtomicUsize, Ordering};
use std::sync::Arc;
use std::time::Duration;
use tokio::sync::watch;
use tracing::{debug, info, warn};

const AUTH_TIMEOUT: Duration = Duration::from_secs(6);
const SESSION_IDLE_TIMEOUT: Duration = Duration::from_secs(20);
const MAX_IN_FLIGHT_SESSIONS: usize = 64;
// Input is read only while there is room for the frames that are waiting
// behind a slow native paste.  Stopping reads applies transport backpressure
// instead of disconnecting the client or growing an unbounded in-memory queue.
const MAX_QUEUED_INPUT: usize = 512;
const MAX_QUEUED_INPUT_BYTES: usize = 8 * 1024 * 1024;
static ACTIVE_SESSIONS: AtomicUsize = AtomicUsize::new(0);
static IN_FLIGHT_SESSIONS: AtomicUsize = AtomicUsize::new(0);

static LEGACY_SESSIONS: AtomicUsize = AtomicUsize::new(0);

struct PasteCancellationGuard(Arc<AtomicBool>);

impl Drop for PasteCancellationGuard {
    fn drop(&mut self) {
        self.0.store(true, Ordering::Release);
    }
}

fn queued_input_bytes(frame: &Frame) -> usize {
    match frame {
        Frame::KeyText(payload) => payload.text.len(),
        Frame::ActionTrigger(payload) => payload.id.len() + std::mem::size_of::<u32>(),
        _ => 16,
    }
}

struct SessionCounterGuard {
    legacy: bool,
}

struct InFlightGuard;

impl Drop for InFlightGuard {
    fn drop(&mut self) {
        IN_FLIGHT_SESSIONS.fetch_sub(1, Ordering::Relaxed);
    }
}
impl Drop for SessionCounterGuard {
    fn drop(&mut self) {
        if self.legacy {
            LEGACY_SESSIONS.fetch_sub(1, Ordering::Relaxed);
        }
        let remaining = ACTIVE_SESSIONS.fetch_sub(1, Ordering::Relaxed) - 1;
        info!(
            active_sessions = remaining,
            legacy_sessions = LEGACY_SESSIONS.load(Ordering::Relaxed),
            "authenticated session closed"
        );
    }
}

// A cable pull or transport change during a drag or voice hold must not leave OS keys down.
struct HeldButtons<'a> {
    input: &'a dyn InputBackend,
    buttons: Vec<MouseButtonKind>,
    voice_held: bool,
}

impl Drop for HeldButtons<'_> {
    fn drop(&mut self) {
        for button in self.buttons.drain(..) {
            let _ = self.input.mouse_button(button, MouseButtonAction::Up);
        }
        if self.voice_held {
            self.voice_held = false;
            let _ = self.input.send_media("voice_hold_up");
        }
    }
}

impl HeldButtons<'_> {
    async fn trigger(&mut self, id: &str, snapshot: &ConfigSnapshot) -> Result<()> {
        let hotkey = |keys: &[&str]| {
            self.input
                .send_hotkey(&keys.iter().map(|key| (*key).to_owned()).collect::<Vec<_>>())
        };
        match id {
            "__gesture_mission_control" => self.input.send_media("mission_control"),
            "__gesture_app_expose" => self.input.send_media("app_expose"),
            "__gesture_show_desktop" => self.input.send_media("show_desktop"),
            "__gesture_space_left" | "__gesture_space_right" => {
                let arrow = id.trim_start_matches("__gesture_space_");
                if cfg!(windows) {
                    hotkey(&["win", "ctrl", arrow])
                } else {
                    hotkey(&["ctrl", arrow])
                }
            }
            "__gesture_zoom_in" => hotkey(&["mod", "="]),
            "__gesture_zoom_out" => hotkey(&["mod", "-"]),
            "__gesture_lookup" | "__gesture_spotlight" if cfg!(windows) => hotkey(&["win", "s"]),
            "__gesture_lookup" => hotkey(&["ctrl", "cmd", "d"]),
            "__gesture_spotlight" => hotkey(&["cmd", "space"]),
            "__key_esc" | "__key_return" | "__key_backspace" | "__key_space" | "__key_tab"
            | "__key_capslock" | "__key_up" | "__key_down" | "__key_left" | "__key_right" => {
                hotkey(&[id.trim_start_matches("__key_")])
            }
            "__voice_hold_down" | "__voice_hold_up" => {
                let down = id == "__voice_hold_down";
                if down != self.voice_held {
                    self.input.send_media(if down {
                        "voice_hold_down"
                    } else {
                        "voice_hold_up"
                    })?;
                    self.voice_held = down;
                }
                Ok(())
            }
            _ if id.starts_with("__hk:") => {
                let keys = id["__hk:".len()..]
                    .split('+')
                    .map(str::trim)
                    .filter(|s| !s.is_empty())
                    .map(str::to_owned)
                    .collect::<Vec<_>>();
                self.input.send_hotkey(&keys)
            }
            _ => {
                let spec = snapshot
                    .action_index
                    .get(id)
                    .ok_or_else(|| anyhow::anyhow!("unknown action id: {id}"))?;
                execute_action(id, spec, self.input).await
            }
        }
    }
}

fn config_frame(snapshot: &ConfigSnapshot, input: &dyn InputBackend) -> Frame {
    Frame::ConfigSync(
        snapshot.to_sync_payload(
            input.list_audio_inputs(),
            input
                .list_audio_input_devices()
                .into_iter()
                .map(|d| d.to_protocol())
                .collect(),
        ),
    )
}

pub(crate) const WRITE_TIMEOUT: Duration = Duration::from_secs(10);

async fn write_frame_timed<W: tokio::io::AsyncWrite + Unpin>(
    writer: &mut W,
    frame: &Frame,
) -> Result<()> {
    tokio::time::timeout(WRITE_TIMEOUT, write_frame(writer, frame)).await??;
    Ok(())
}

pub async fn handle_session(
    mut conn: IncomingConnection,
    input: Arc<Box<dyn InputBackend>>,
    mut config_rx: watch::Receiver<Arc<ConfigSnapshot>>,
    host_name: String,
) {
    let channel = conn.channel.as_str();
    let peer = conn.peer_label.clone();
    let in_flight = IN_FLIGHT_SESSIONS.fetch_add(1, Ordering::Relaxed) + 1;
    if in_flight > MAX_IN_FLIGHT_SESSIONS {
        IN_FLIGHT_SESSIONS.fetch_sub(1, Ordering::Relaxed);
        warn!(channel, peer = %peer, limit = MAX_IN_FLIGHT_SESSIONS, "session rejected at connection limit");
        if let Some(tx) = conn.on_close.take() {
            let _ = tx.send(());
        }
        return;
    }
    let _in_flight_guard = InFlightGuard;
    info!(channel, peer = %peer, "session connected, starting auth handshake");

    if let Err(err) = run_session(&mut conn, input, &mut config_rx, &host_name).await {
        info!(channel, peer = %peer, reason = %err, "session ended");
    } else {
        info!(channel, peer = %peer, "session closed cleanly");
    }

    if let Some(tx) = conn.on_close.take() {
        let _ = tx.send(());
    }
}

async fn run_session(
    conn: &mut IncomingConnection,
    input: Arc<Box<dyn InputBackend>>,
    config_rx: &mut watch::Receiver<Arc<ConfigSnapshot>>,
    host_name: &str,
) -> Result<()> {
    let nonce = generate_nonce_hex();
    let os_name = std::env::consts::OS.to_string();

    write_frame_timed(
        &mut conn.stream,
        &Frame::AuthChallenge(AuthChallengePayload {
            nonce: nonce.clone(),
            proto: PROTOCOL_VERSION,
            host: host_name.to_owned(),
            os: os_name.clone(),
        }),
    )
    .await?;

    // Wait for AUTH_RESPONSE within timeout
    let auth_frame = tokio::time::timeout(AUTH_TIMEOUT, read_frame(&mut conn.stream)).await??;
    let Some(Frame::AuthResponse(resp)) = auth_frame else {
        let _ = write_frame_timed(
            &mut conn.stream,
            &Frame::AuthResult(AuthResultPayload {
                host: String::new(),
                os: String::new(),
                ok: false,
                error: Some("expected auth_response".into()),
            }),
        )
        .await;
        anyhow::bail!("unexpected frame before auth");
    };

    let current_token = config_rx.borrow().config.auth.token.clone();
    // v1 clients predate client_nonce. A failed v2 exchange never retries as v1.
    let context = match resp.client_nonce.as_deref() {
        Some(random) => {
            anyhow::ensure!(random.len() == 64 && random.bytes().all(|b| b.is_ascii_hexdigit()));
            Some(format!("{nonce}:{random}"))
        }
        None => None,
    };
    let challenge = context
        .as_ref()
        .map(|c| format!("LD2:auth:{c}"))
        .unwrap_or(nonce);
    if !verify_hmac_hex(&current_token, &challenge, &resp.hmac) {
        warn!(peer = %conn.peer_label, client = %resp.client, "auth rejected: invalid token");
        let _ = write_frame_timed(
            &mut conn.stream,
            &Frame::AuthResult(AuthResultPayload {
                host: String::new(),
                os: String::new(),
                ok: false,
                error: Some("invalid_token".into()),
            }),
        )
        .await;
        anyhow::bail!("invalid token");
    }

    let active = ACTIVE_SESSIONS.fetch_add(1, Ordering::Relaxed) + 1;
    let legacy = context.is_none();
    if legacy {
        LEGACY_SESSIONS.fetch_add(1, Ordering::Relaxed);
    }
    let _session_guard = SessionCounterGuard { legacy };
    info!(
        channel = conn.channel.as_str(),
        peer = %conn.peer_label,
        client = %resp.client,
        active_sessions = active,
        legacy_sessions = LEGACY_SESSIONS.load(Ordering::Relaxed),
        encrypted = context.is_some(),
        "client authenticated"
    );

    let mut outbound = crate::records::Channel::new(&current_token, "server", context.as_deref());
    let mut inbound = crate::records::Channel::new(&current_token, "client", context.as_deref());
    outbound
        .send(
            &mut conn.stream,
            &Frame::AuthResult(AuthResultPayload {
                host: host_name.to_string(),
                os: os_name,
                ok: true,
                error: None,
            }),
        )
        .await?;

    // Send initial config snapshot (with current audio input devices)
    let initial_snap = config_rx.borrow_and_update().clone();
    if initial_snap.config.auth.token != current_token {
        anyhow::bail!("auth token rotated during handshake");
    }
    let initial_sync = config_frame(&initial_snap, input.as_ref().as_ref());
    outbound.send(&mut conn.stream, &initial_sync).await?;
    drop(initial_snap);

    let mut held = HeldButtons {
        input: input.as_ref().as_ref(),
        buttons: Vec::new(),
        voice_held: false,
    };
    let (mut reader, mut writer) = tokio::io::split(&mut conn.stream);
    // Preserve partial frames while hot reloads interleave with fragmented input.
    let mut next_frame = Box::pin(inbound.receive(&mut reader));
    let idle_sleep = tokio::time::sleep(SESSION_IDLE_TIMEOUT);
    tokio::pin!(idle_sleep);
    // A paste can take several seconds at the native keyboard's pacing.
    // Keep servicing heartbeats and reloads while preserving input order.
    // Only one native paste may run at a time.  Starting one blocking task per
    // frame would let later text overtake earlier text and would make the
    // queue limit ineffective.  A cancellation flag also prevents chunks
    // after a disconnected session from reaching the OS.
    let mut paste = tokio::task::JoinSet::new();
    let paste_cancelled = Arc::new(AtomicBool::new(false));
    let _paste_cancellation = PasteCancellationGuard(Arc::clone(&paste_cancelled));
    let mut queued = VecDeque::new();
    let mut queued_bytes = 0usize;
    loop {
        let frame = tokio::select! {
            Some(result) = paste.join_next(), if !paste.is_empty() => {
                if let Err(err) = result? {
                    debug!(?err, "send_text failed");
                }
                continue;
            }
            _ = std::future::ready(()), if paste.is_empty() && !queued.is_empty() => {
                idle_sleep.as_mut().reset(tokio::time::Instant::now() + SESSION_IDLE_TIMEOUT);
                let frame = queued.pop_front().unwrap();
                queued_bytes = queued_bytes.saturating_sub(queued_input_bytes(&frame));
                frame
            }
            _ = &mut idle_sleep => {
                anyhow::bail!("session idle timeout ({}s)", SESSION_IDLE_TIMEOUT.as_secs());
            }
            // When the queue is full, stop polling the stream.  The transport
            // then provides bounded backpressure while the existing frames are
            // drained.  Control frames already read are still handled below,
            // so heartbeats do not wait behind a paste unless they arrive after
            // the transport itself has filled.
            read_res = &mut next_frame,
                if queued.is_empty()
                    || !paste.is_empty()
                        && queued.len() < MAX_QUEUED_INPUT
                        && queued_bytes < MAX_QUEUED_INPUT_BYTES => {
                drop(next_frame);
                next_frame = Box::pin(inbound.receive(&mut reader));
                let Some(frame) = read_res? else {
                    return Ok(());
                };
                idle_sleep.as_mut().reset(tokio::time::Instant::now() + SESSION_IDLE_TIMEOUT);
                match frame {
                    Frame::Ping(ts) => {
                        outbound.send(&mut writer, &Frame::Pong(ts)).await?;
                        continue;
                    }
                    Frame::Pong(_) => continue,
                    _ if !paste.is_empty() || !queued.is_empty() => {
                        // The select guard above prevents this branch from
                        // exceeding the frame bound.  The byte bound may be
                        // exceeded by one already-decoded frame, which keeps
                        // the accounting bounded without rejecting input.
                        anyhow::ensure!(queued.len() < MAX_QUEUED_INPUT, "input queue full");
                        queued_bytes = queued_bytes.saturating_add(queued_input_bytes(&frame));
                        queued.push_back(frame);
                        continue;
                    }
                    _ => frame,
                }
            }
            cfg_changed = config_rx.changed() => {
                let snapshot = config_rx.borrow_and_update().clone();
                if cfg_changed.is_err() || snapshot.config.auth.token != current_token {
                    return Ok(());
                }
                let sync = config_frame(&snapshot, held.input);
                outbound.send(&mut writer, &sync).await?;
                continue;
            }
        };
        if config_rx.borrow().config.auth.token != current_token {
            return Ok(());
        }
        match frame {
            Frame::MouseMove { dx, dy } => {
                if let Err(err) = input.mouse_move(dx, dy) {
                    debug!(?err, "mouse_move failed");
                }
            }
            Frame::MouseButton { button, action } => {
                if let Err(err) = input.mouse_button(button, action) {
                    debug!(?err, "mouse_button failed");
                } else {
                    held.buttons.retain(|b| *b != button);
                    if action == MouseButtonAction::Down {
                        held.buttons.push(button);
                    }
                }
            }
            Frame::MouseScroll { dx, dy } => {
                if let Err(err) = input.mouse_scroll(dx, dy) {
                    debug!(?err, "mouse_scroll failed");
                }
            }
            Frame::ActionTrigger(req) => {
                let snapshot = config_rx.borrow().clone();
                if snapshot.config.auth.token != current_token {
                    return Ok(());
                }
                let outcome = if let Some(device) = req.id.strip_prefix("__set_audio_input:") {
                    let result = input.set_audio_input_detailed(device);
                    if result
                        .as_ref()
                        .map_or(true, |value| value.should_refresh_devices())
                    {
                        let sync = config_frame(&snapshot, held.input);
                        outbound.send(&mut writer, &sync).await?;
                    }
                    result.map(|value| value.message())
                } else {
                    held.trigger(&req.id, &snapshot)
                        .await
                        .map(|_| String::new())
                };
                let result = ActionResultPayload {
                    req_id: req.req_id,
                    ok: outcome.is_ok(),
                    message: outcome.unwrap_or_else(|err| err.to_string()),
                };
                outbound
                    .send(&mut writer, &Frame::ActionResult(result))
                    .await?;
            }
            Frame::KeyText(p) => {
                let input = Arc::clone(&input);
                let cancelled = Arc::clone(&paste_cancelled);
                paste.spawn_blocking(move || {
                    send_text(input.as_ref().as_ref(), &p.text, &cancelled)
                });
            }
            _ => debug!("ignoring unexpected client frame"),
        }
    }
}

// Limit the work that can still reach the OS after a disconnect cancels a
// paste. Dropping a running spawn_blocking task alone cannot interrupt it.
fn send_text(input: &dyn InputBackend, mut rest: &str, cancelled: &AtomicBool) -> Result<()> {
    while !rest.is_empty() && !cancelled.load(Ordering::Acquire) {
        let end = rest.floor_char_boundary(256);
        input.send_text(&rest[..end])?;
        rest = &rest[end..];
    }
    Ok(())
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::config::AppConfig;
    use lazydeck_input::PermissionStatus;
    use lazydeck_protocol::{
        compute_hmac_hex, generate_token_hex, ActionTriggerPayload, AuthResponsePayload,
        KeyTextPayload,
    };
    use lazydeck_transport::ChannelKind;
    use std::sync::{mpsc, Mutex};

    struct TestKeyboard {
        events: Arc<Mutex<Vec<String>>>,
        first_started: Arc<tokio::sync::Notify>,
        release: Mutex<Option<mpsc::Receiver<()>>>,
    }

    impl TestKeyboard {
        fn gated() -> (Self, mpsc::Sender<()>) {
            let (tx, rx) = mpsc::channel();
            let keyboard = Self {
                events: Arc::default(),
                first_started: Arc::default(),
                release: Mutex::new(Some(rx)),
            };
            (keyboard, tx)
        }
    }

    impl InputBackend for TestKeyboard {
        fn check_permissions(&self) -> PermissionStatus {
            unreachable!()
        }
        fn mouse_move(&self, dx: i16, dy: i16) -> Result<()> {
            self.events.lock().unwrap().push(format!("move:{dx}:{dy}"));
            Ok(())
        }
        fn mouse_button(&self, _: MouseButtonKind, _: MouseButtonAction) -> Result<()> {
            unreachable!()
        }
        fn mouse_scroll(&self, _: i16, _: i16) -> Result<()> {
            unreachable!()
        }
        fn send_media(&self, _: &str) -> Result<()> {
            unreachable!()
        }
        fn send_hotkey(&self, keys: &[String]) -> Result<()> {
            self.events.lock().unwrap().push(keys.join("+"));
            Ok(())
        }
        fn send_text(&self, text: &str) -> Result<()> {
            if let Some(release) = self.release.lock().unwrap().take() {
                self.first_started.notify_one();
                // A failing test drops the sender, unblocking runtime shutdown.
                release.recv_timeout(Duration::from_secs(5))?;
            }
            self.events.lock().unwrap().push(format!("text:{text}"));
            Ok(())
        }
    }

    async fn start_session(
        input: Arc<Box<dyn InputBackend>>,
    ) -> (tokio::io::DuplexStream, tokio::task::JoinHandle<()>) {
        let (mut phone, server) = tokio::io::duplex(4096);
        let conn = IncomingConnection {
            channel: ChannelKind::Lan,
            peer_label: "test".into(),
            stream: Box::new(server),
            on_close: None,
        };
        let mut cfg = AppConfig::default();
        let token = generate_token_hex();
        cfg.auth.token = token.clone();
        let (tx, rx) = watch::channel(Arc::new(ConfigSnapshot::from_config(1, cfg)));
        let task = tokio::spawn(async move {
            let _config_sender = tx;
            handle_session(conn, input, rx, "test".into()).await;
        });
        let Some(Frame::AuthChallenge(challenge)) = read_frame(&mut phone).await.unwrap() else {
            panic!("missing challenge");
        };
        write_frame(
            &mut phone,
            &Frame::AuthResponse(AuthResponsePayload {
                hmac: compute_hmac_hex(&token, &challenge.nonce),
                client_nonce: None,
                client: "test".into(),
            }),
        )
        .await
        .unwrap();
        assert!(
            matches!(read_frame(&mut phone).await.unwrap(), Some(Frame::AuthResult(a)) if a.ok)
        );
        assert!(matches!(
            read_frame(&mut phone).await.unwrap(),
            Some(Frame::ConfigSync(_))
        ));
        (phone, task)
    }

    #[tokio::test(flavor = "multi_thread", worker_threads = 2)]
    async fn slow_paste_cancels_at_a_utf8_boundary_on_disconnect() {
        tokio::time::timeout(Duration::from_secs(4), async {
            let (keyboard, release) = TestKeyboard::gated();
            let events = keyboard.events.clone();
            let first_started = keyboard.first_started.clone();
            let input = Arc::new(Box::new(keyboard) as Box<dyn InputBackend>);
            let remaining = Arc::downgrade(&input);
            let (mut phone, task) = start_session(input).await;
            let first = "中".repeat(85);
            write_frame(
                &mut phone,
                &Frame::KeyText(KeyTextPayload {
                    text: format!("{first}🚀tail"),
                }),
            )
            .await
            .unwrap();
            first_started.notified().await;
            write_frame(
                &mut phone,
                &Frame::KeyText(KeyTextPayload {
                    text: "queued".into(),
                }),
            )
            .await
            .unwrap();
            drop(phone);
            task.await.unwrap();
            release.send(()).unwrap();
            // The native call already in progress can finish, but neither
            // the remaining chunk nor a queued paste should reach the OS.
            while remaining.strong_count() != 0 {
                tokio::task::yield_now().await;
            }
            assert_eq!(*events.lock().unwrap(), [format!("text:{first}")]);
        })
        .await
        .expect("disconnect did not cancel paste");
    }

    #[tokio::test(flavor = "multi_thread", worker_threads = 2)]
    async fn slow_paste_keeps_heartbeat_alive_and_return_in_order() {
        let (keyboard, release) = TestKeyboard::gated();
        let events = keyboard.events.clone();
        let first_started = keyboard.first_started.clone();
        let input = Arc::new(Box::new(keyboard) as Box<dyn InputBackend>);
        let (mut phone, task) = start_session(input).await;
        let started = first_started.notified();
        write_frame(
            &mut phone,
            &Frame::KeyText(KeyTextPayload {
                text: "first".into(),
            }),
        )
        .await
        .unwrap();
        tokio::time::timeout(Duration::from_secs(2), started)
            .await
            .expect("first paste did not reach the gate");
        for frame in [
            Frame::ActionTrigger(ActionTriggerPayload {
                id: "__key_return".into(),
                req_id: 1,
            }),
            Frame::Ping(42),
        ] {
            write_frame(&mut phone, &frame).await.unwrap();
        }
        let pong = tokio::time::timeout(Duration::from_millis(700), read_frame(&mut phone)).await;
        assert!(matches!(pong, Ok(Ok(Some(Frame::Pong(42))))));
        release.send(()).unwrap();
        assert!(matches!(
            tokio::time::timeout(Duration::from_secs(2), read_frame(&mut phone)).await.unwrap().unwrap(),
            Some(Frame::ActionResult(a)) if a.ok
        ));
        assert_eq!(*events.lock().unwrap(), ["text:first", "return"]);
        drop(phone);
        task.await.unwrap();
    }

    #[tokio::test(flavor = "multi_thread", worker_threads = 4)]
    async fn slow_paste_backpressures_more_than_512_frames_in_order() {
        tokio::time::timeout(Duration::from_secs(10), async {
            let (keyboard, release) = TestKeyboard::gated();
            let events = keyboard.events.clone();
            let first_started = keyboard.first_started.clone();
            let input = Arc::new(Box::new(keyboard) as Box<dyn InputBackend>);
            let (phone, task) = start_session(input).await;
            let (mut reader, mut writer) = tokio::io::split(phone);
            let started = first_started.notified();
            write_frame(
                &mut writer,
                &Frame::KeyText(KeyTextPayload {
                    text: "text-000".into(),
                }),
            )
            .await
            .unwrap();
            tokio::time::timeout(Duration::from_secs(2), started)
                .await
                .expect("first paste did not reach the gate");

            let writer_task = tokio::spawn(async move {
                write_frame(&mut writer, &Frame::Ping(7)).await?;
                for index in 1..=600 {
                    write_frame(
                        &mut writer,
                        &Frame::KeyText(KeyTextPayload {
                            text: format!("text-{index:03}"),
                        }),
                    )
                    .await?;
                }
                for index in 0..600 {
                    write_frame(
                        &mut writer,
                        &Frame::MouseMove {
                            dx: index as i16,
                            dy: -(index as i16),
                        },
                    )
                    .await?;
                }
                write_frame(
                    &mut writer,
                    &Frame::ActionTrigger(ActionTriggerPayload {
                        id: "__key_return".into(),
                        req_id: 77,
                    }),
                )
                .await
            });

            let pong = tokio::time::timeout(Duration::from_secs(2), read_frame(&mut reader))
                .await
                .expect("heartbeat timed out while paste was gated")
                .unwrap();
            assert!(matches!(pong, Some(Frame::Pong(7))));
            tokio::time::sleep(Duration::from_millis(100)).await;
            assert!(!writer_task.is_finished(), "writer was not backpressured");
            release.send(()).unwrap();
            tokio::time::timeout(Duration::from_secs(8), writer_task)
                .await
                .expect("input writer timed out")
                .expect("input writer panicked")
                .expect("input writer failed");

            let frame = tokio::time::timeout(Duration::from_secs(2), read_frame(&mut reader))
                .await
                .expect("action result timed out")
                .unwrap();
            assert!(matches!(
                frame,
                Some(Frame::ActionResult(ActionResultPayload {
                    req_id: 77,
                    ok: true,
                    ..
                }))
            ));
            {
                let events = events.lock().unwrap();
                assert_eq!(events.len(), 601 + 600 + 1);
                for index in 0..=600 {
                    assert_eq!(events[index], format!("text:text-{index:03}"));
                }
                for index in 0..600 {
                    assert_eq!(
                        events[601 + index],
                        format!("move:{index}:{}", -(index as i16))
                    );
                }
                assert_eq!(events.last().map(String::as_str), Some("return"));
            }
            drop(reader);
            task.await.unwrap();
        })
        .await
        .expect("slow paste regression timed out");
    }
}
