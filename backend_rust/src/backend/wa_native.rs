//! Pure Rust Multi-Device WhatsApp client (background-only, zero browser / zero Node.js)
//! powered by `whatsapp-rust` 0.8 + `rustls`/`ring` + `SqliteStore` for Windows 7 SP1 x64.
//!
//! Features:
//! - Background QR pairing rendered to base64 PNG data URI (`GET /qr` & `GET /api/wa/qr`).
//! - Persistent SQLite session in `%APPDATA%\SmartLaundry\wa_auth\whatsapp.db`.
//! - `is_on_whatsapp` contact registration verification (PN + `@lid`) before sending.
//! - Direct E2E text messaging (`POST /send`, `POST /api/wa/send`, `POST /api/wa/send-custom`).
//! - Native E2E WhatsApp Poll creation & encrypted vote decryption (`client.polls()`).
//! - Interactive Laundry Chatbot (Welcome Poll, Status Cucian/Setrika, Cek via Nota,
//!   Harga, Jam Operasional, Hubungi Staff, 30-min staff manual chat cooldown).
//! - Clean logout & session database purge (`POST /logout`, `POST /api/wa/logout`).

use super::{config, database, debug_manager, lg_manager};
use async_trait::async_trait;
use base64::Engine as _;
use chrono::Utc;
use image::{GrayImage, Luma};
use qrcode::QrCode;
use serde_json::{json, Value};
use sha2::{Digest, Sha256};
use std::collections::{HashMap, HashSet};
use std::io::Cursor;
use std::path::PathBuf;
use std::sync::atomic::{AtomicBool, AtomicI64, Ordering};
use std::sync::{Arc, LazyLock, Mutex, OnceLock};
use std::time::{Duration, Instant};
use whatsapp_rust::http::{HttpClient, HttpError, HttpRequest, HttpResponse};
use whatsapp_rust::prelude::*;
use whatsapp_rust::PollVoteCiphertext;

// ============================================================================
// Pure-Rust Reqwest (`ring` + `rustls`) HTTP adapter for `whatsapp-rust`
// (Eliminates `ureq` + `aws-lc-rs` + `cmake` completely for Win7 SP1 safety!)
// ============================================================================

struct ReqwestWaHttpClient {
    inner: reqwest::Client,
}

impl ReqwestWaHttpClient {
    fn new() -> Self {
        let inner = reqwest::Client::builder()
            .redirect(reqwest::redirect::Policy::none())
            .timeout(Duration::from_secs(30))
            .build()
            .expect("failed to build reqwest client for whatsapp-rust");
        Self { inner }
    }
}

#[async_trait]
impl HttpClient for ReqwestWaHttpClient {
    async fn execute(&self, request: HttpRequest) -> Result<HttpResponse, HttpError> {
        let method = reqwest::Method::from_bytes(request.method.as_bytes())
            .map_err(|e| HttpError::adapter(std::io::Error::new(std::io::ErrorKind::InvalidInput, e)))?;
        let mut builder = self.inner.request(method, &request.url);
        for (k, v) in request.headers {
            builder = builder.header(k, v);
        }
        if let Some(body) = request.body {
            builder = builder.body(body.to_vec());
        }
        let resp = builder.send().await.map_err(|e| {
            if e.is_timeout() {
                HttpError::timeout(e)
            } else {
                HttpError::adapter(e)
            }
        })?;
        let status_code = resp.status().as_u16();
        let bytes = resp.bytes().await.map_err(HttpError::adapter)?;
        Ok(HttpResponse::new(status_code, bytes.to_vec()))
    }
}

// ============================================================================
// Shared Native WA State & Chatbot Tracking
// ============================================================================

#[derive(Debug, Clone)]
struct TrackedPoll {
    creator: Jid,
    secret: Vec<u8>,
    options: Vec<String>,
    menu_items: Vec<Value>,
    created_at: Instant,
}

#[derive(Debug, Clone)]
struct UserMenuState {
    current_options: Vec<Value>,
    updated_at: Instant,
}

#[derive(Debug, Clone, Default)]
struct LatestPollVote {
    sender: Option<String>,
    selected: Option<Vec<String>>,
    timestamp: Option<String>,
}

#[derive(Default)]
struct NativeWaState {
    connected: bool,
    initializing: bool,
    phone: Option<String>,
    pushname: Option<String>,
    current_qr: Option<String>,
    last_error: Option<String>,
    client: Option<Arc<Client>>,
    bot_handle: Option<BotHandle>,
}

static WA_STATE: LazyLock<Mutex<NativeWaState>> = LazyLock::new(|| Mutex::new(NativeWaState::default()));
static WA_START_LOCK: LazyLock<tokio::sync::Mutex<()>> =
    LazyLock::new(|| tokio::sync::Mutex::new(()));
static WA_RUNTIME: OnceLock<tokio::runtime::Handle> = OnceLock::new();
static WA_STOPPED: AtomicBool = AtomicBool::new(false);
static SERVICE_START_UNIX: AtomicI64 = AtomicI64::new(0);

static BOT_SENT_IDS: LazyLock<Mutex<HashSet<String>>> = LazyLock::new(|| Mutex::new(HashSet::new()));
static TRACKED_POLLS: LazyLock<Mutex<HashMap<String, TrackedPoll>>> =
    LazyLock::new(|| Mutex::new(HashMap::new()));
static PROCESSED_POLLS: LazyLock<Mutex<HashSet<String>>> =
    LazyLock::new(|| Mutex::new(HashSet::new()));
static WELCOME_COOLDOWN: LazyLock<Mutex<HashMap<String, Instant>>> =
    LazyLock::new(|| Mutex::new(HashMap::new()));
static STAFF_COOLDOWN: LazyLock<Mutex<HashMap<String, Instant>>> =
    LazyLock::new(|| Mutex::new(HashMap::new()));
static AWAITING_NOTA: LazyLock<Mutex<HashMap<String, Instant>>> =
    LazyLock::new(|| Mutex::new(HashMap::new()));
static USER_MENU_STATE: LazyLock<Mutex<HashMap<String, UserMenuState>>> =
    LazyLock::new(|| Mutex::new(HashMap::new()));
static LATEST_POLL_VOTE: LazyLock<Mutex<LatestPollVote>> =
    LazyLock::new(|| Mutex::new(LatestPollVote::default()));

/// Returns `%APPDATA%\SmartLaundry\wa_auth` (auto-created).
pub fn wa_auth_dir() -> PathBuf {
    let dir = config::app_data_dir().join("wa_auth");
    let _ = std::fs::create_dir_all(&dir);
    dir
}

fn wa_db_path() -> PathBuf {
    wa_auth_dir().join("whatsapp.db")
}

fn wa_auth_flag_path() -> PathBuf {
    wa_auth_dir().join("authenticated.flag")
}

fn has_saved_session() -> bool {
    wa_auth_flag_path().exists() && wa_db_path().exists()
}

fn mark_authenticated(auth: bool) {
    let flag = wa_auth_flag_path();
    if auth {
        let _ = std::fs::write(&flag, "true");
    } else {
        let _ = std::fs::remove_file(&flag);
    }
}

fn purge_session_files() {
    mark_authenticated(false);
    let db = wa_db_path();
    for suffix in ["", "-wal", "-shm", "-journal"] {
        let p = if suffix.is_empty() {
            db.clone()
        } else {
            PathBuf::from(format!("{}{}", db.display(), suffix))
        };
        let _ = std::fs::remove_file(p);
    }
}

fn record_bot_sent_id(id: &str) {
    if id.is_empty() {
        return;
    }
    let mut guard = BOT_SENT_IDS.lock().unwrap_or_else(|e| e.into_inner());
    if guard.len() > 1000 {
        guard.clear();
    }
    guard.insert(id.to_string());
}

fn render_qr_png_data_uri(qr_data: &str) -> Result<String, String> {
    let code = QrCode::new(qr_data.as_bytes()).map_err(|e| format!("QR encode error: {e}"))?;
    let modules = code.width();
    let quiet = 4usize;
    let total_modules = modules + quiet * 2;
    let scale = (300usize / total_modules).max(4);
    let img_size = (total_modules * scale) as u32;

    let mut img = GrayImage::from_pixel(img_size, img_size, Luma([255u8]));
    for y in 0..modules {
        for x in 0..modules {
            if matches!(code[(x, y)], qrcode::Color::Dark) {
                let px0 = ((x + quiet) * scale) as u32;
                let py0 = ((y + quiet) * scale) as u32;
                for dy in 0..(scale as u32) {
                    for dx in 0..(scale as u32) {
                        img.put_pixel(px0 + dx, py0 + dy, Luma([0u8]));
                    }
                }
            }
        }
    }

    let mut png_bytes = Vec::new();
    let mut cursor = Cursor::new(&mut png_bytes);
    img.write_to(&mut cursor, image::ImageFormat::Png)
        .map_err(|e| format!("PNG encode error: {e}"))?;
    let b64 = base64::engine::general_purpose::STANDARD.encode(&png_bytes);
    Ok(format!("data:image/png;base64,{b64}"))
}

fn compute_sha256(text: &str) -> [u8; 32] {
    let mut h = Sha256::new();
    h.update(text.as_bytes());
    h.finalize().into()
}

// ============================================================================
// Lifecycle: Startup, Ensure Running, Shutdown, Logout
// ============================================================================

/// Initializes the Pure Rust WhatsApp engine.
/// Automatically reconnects in the background when a saved session exists.
pub fn start_native_wa(rt: &tokio::runtime::Handle) {
    let _ = WA_RUNTIME.set(rt.clone());
    WA_STOPPED.store(false, Ordering::SeqCst);
    SERVICE_START_UNIX.store(Utc::now().timestamp(), Ordering::SeqCst);

    if has_saved_session() {
        debug_manager::log_stdout(
            "[WA Rust] Sesi tersimpan ditemukan, menghubungkan WhatsApp di background...",
        );
        rt.spawn(async {
            if let Err(err) = ensure_client_started().await {
                debug_manager::log_stderr(&format!("[WA Rust] Auto-connect gagal: {err}"));
            }
        });
    } else {
        debug_manager::log_stdout(
            "[WA Rust] Mesin WhatsApp Native Rust siap (background-only, menunggu scan QR di Pengaturan).",
        );
    }
}

/// Shuts down the active WhatsApp bot cleanly when the backend exits.
pub fn stop_native_wa() {
    WA_STOPPED.store(true, Ordering::SeqCst);
    let handle = {
        let mut st = WA_STATE.lock().unwrap_or_else(|e| e.into_inner());
        st.connected = false;
        st.initializing = false;
        st.current_qr = None;
        st.client = None;
        st.bot_handle.take()
    };
    if let Some(h) = handle {
        h.abort();
    }
    debug_manager::log_stdout("[WA Rust] Native WhatsApp service dihentikan.");
}

fn is_bot_handle_alive(handle: &mut BotHandle) -> bool {
    let waker = std::task::Waker::noop();
    let mut cx = std::task::Context::from_waker(waker);
    matches!(
        std::future::Future::poll(std::pin::Pin::new(handle), &mut cx),
        std::task::Poll::Pending
    )
}

fn should_skip_restart_on_ensure(connected: bool, has_live_handle: bool) -> bool {
    connected || has_live_handle
}

/// Ensures the background `whatsapp-rust` bot is running (either reconnecting saved session or generating QR).
pub async fn ensure_client_started() -> Result<(), String> {
    if WA_STOPPED.load(Ordering::SeqCst) {
        return Err("WhatsApp service sedang berhenti".to_string());
    }

    let _start_guard = WA_START_LOCK.lock().await;
    let (skip_restart, reconnect_client) = {
        let mut st = WA_STATE.lock().unwrap_or_else(|e| e.into_inner());
        let has_live_handle = match st.bot_handle.as_mut() {
            Some(handle) => {
                if is_bot_handle_alive(handle) {
                    true
                } else {
                    st.bot_handle = None;
                    st.connected = false;
                    st.initializing = false;
                    st.client = None;
                    false
                }
            }
            None => false,
        };

        if should_skip_restart_on_ensure(st.connected, has_live_handle) {
            let wake_client = if !st.connected
                && !st.initializing
                && st.current_qr.is_none()
                && has_saved_session()
            {
                st.client.clone()
            } else {
                None
            };
            (true, wake_client)
        } else {
            (false, None)
        }
    };
    if skip_restart {
        if let Some(client) = reconnect_client {
            debug_manager::log_stdout(
                "[WA Rust] Bot masih aktif (auto-reconnect); memicu reconnect_immediately tanpa abort sesi.",
            );
            let _ =
                tokio::time::timeout(Duration::from_secs(3), client.reconnect_immediately()).await;
        }
        return Ok(());
    }

    // Abort any stale dead handle before recreating
    let old_handle = {
        let mut st = WA_STATE.lock().unwrap_or_else(|e| e.into_inner());
        st.initializing = true;
        st.connected = false;
        st.current_qr = None;
        st.last_error = None;
        st.client = None;
        st.bot_handle.take()
    };
    if let Some(h) = old_handle {
        h.abort();
        tokio::time::sleep(Duration::from_millis(150)).await;
    }

    let db_path = wa_db_path();
    let db_str = db_path.to_string_lossy().into_owned();
    debug_manager::log_stdout(&format!(
        "[WA Rust] Membuka SQLite session store di {db_str}"
    ));

    let store = match SqliteStore::open(&db_str).await {
        Ok(s) => s,
        Err(err) => {
            let mut st = WA_STATE.lock().unwrap_or_else(|e| e.into_inner());
            st.initializing = false;
            st.last_error = Some(format!("SQLite WA store error: {err}"));
            return Err(format!("SQLite WA store error: {err}"));
        }
    };

    let bot = match Bot::builder()
        .with_backend(store)
        .with_http_client(ReqwestWaHttpClient::new())
        .on_qr_code(|code, timeout| async move {
            debug_manager::log_stdout(&format!(
                "[WA Rust] QR baru diterima (berlaku {} detik). Siap dipindai di Pengaturan.",
                timeout.as_secs()
            ));
            let mut st = WA_STATE.lock().unwrap_or_else(|e| e.into_inner());
            st.current_qr = Some(code);
            st.initializing = false;
            st.connected = false;
            st.last_error = None;
        })
        .on_connected(|client| async move {
            let phone = client.pn().map(|j| j.user.to_string());
            let push = {
                let p = client.push_name();
                if p.trim().is_empty() {
                    None
                } else {
                    Some(p)
                }
            };
            SERVICE_START_UNIX.store(Utc::now().timestamp(), Ordering::SeqCst);
            mark_authenticated(true);
            debug_manager::log_stdout(&format!(
                "[WA Rust] WHATSAPP TERHUBUNG (Background Native Rust)! Nomor: {:?}",
                phone.as_deref().unwrap_or("unknown")
            ));
            let mut st = WA_STATE.lock().unwrap_or_else(|e| e.into_inner());
            st.connected = true;
            st.initializing = false;
            st.current_qr = None;
            st.phone = phone;
            st.pushname = push;
            st.last_error = None;
            st.client = Some(client);
        })
        .on_logged_out(|info| async move {
            debug_manager::log_stdout(&format!(
                "[WA Rust] Sesi WhatsApp keluar dari perangkat: {info:?}"
            ));
            {
                let mut st = WA_STATE.lock().unwrap_or_else(|e| e.into_inner());
                st.connected = false;
                st.initializing = false;
                st.current_qr = None;
                st.phone = None;
                st.pushname = None;
                st.client = None;
                st.last_error = Some("WhatsApp logout dari HP".to_string());
                if let Some(h) = st.bot_handle.take() {
                    h.abort();
                }
            }
            purge_session_files();
        })
        .on_event(|event, _client| async move {
            match &*event {
                Event::Disconnected(reason) => {
                    debug_manager::log_stdout(&format!("[WA Rust] Terputus: {reason:?}"));
                    let mut st = WA_STATE.lock().unwrap_or_else(|e| e.into_inner());
                    st.connected = false;
                }
                Event::PairingQrCodesExhausted(_) => {
                    debug_manager::log_stdout(
                        "[WA Rust] QR pairing kedaluwarsa (akan dibuat ulang saat Pengaturan WA dibuka).",
                    );
                    let mut st = WA_STATE.lock().unwrap_or_else(|e| e.into_inner());
                    st.connected = false;
                    st.initializing = false;
                    st.current_qr = None;
                    st.bot_handle = None;
                }
                _ => {}
            }
        })
        .on_message(|ctx| async move {
            handle_incoming_message(ctx).await;
        })
        .build()
        .await
    {
        Ok(b) => b,
        Err(err) => {
            let mut st = WA_STATE.lock().unwrap_or_else(|e| e.into_inner());
            st.initializing = false;
            st.last_error = Some(format!("Gagal inisialisasi WhatsApp client: {err}"));
            return Err(format!("Gagal inisialisasi WhatsApp client: {err}"));
        }
    };

    let client_arc = bot.client();
    let bot_handle = bot.spawn();
    {
        let mut st = WA_STATE.lock().unwrap_or_else(|e| e.into_inner());
        st.client = Some(client_arc);
        st.bot_handle = Some(bot_handle);
    }
    Ok(())
}

// ============================================================================
// Public Operations (Status, QR, Send, Logout, Test Poll)
// ============================================================================

pub fn get_status_json() -> Value {
    let st = WA_STATE.lock().unwrap_or_else(|e| e.into_inner());
    let phone_display = st.phone.as_ref().map(|p| {
        if p.starts_with('+') {
            p.clone()
        } else {
            format!("+{p}")
        }
    });
    json!({
        "connected": st.connected,
        "phone": phone_display,
        "platform": if st.connected { Some("rust-md") } else { None },
        "pushname": st.pushname,
        "initializing": st.initializing,
        "has_qr": st.current_qr.is_some(),
        "background_only": true,
        "error": if st.connected { None } else { st.last_error.clone() },
    })
}

pub async fn get_qr_response() -> Result<Value, (u16, Value)> {
    let already_connected = WA_STATE
        .lock()
        .unwrap_or_else(|e| e.into_inner())
        .connected;
    if already_connected {
        return Ok(json!({
            "connected": true,
            "message": "WhatsApp sudah terhubung, tidak perlu scan QR"
        }));
    }

    if let Err(err) = ensure_client_started().await {
        return Err((503, json!({ "connected": false, "error": err })));
    }

    // Wait briefly (up to 3s) on first request if QR is being negotiated right now
    for _ in 0..12 {
        let (conn, qr_opt) = {
            let st = WA_STATE.lock().unwrap_or_else(|e| e.into_inner());
            (st.connected, st.current_qr.clone())
        };
        if conn {
            return Ok(json!({
                "connected": true,
                "message": "WhatsApp sudah terhubung, tidak perlu scan QR"
            }));
        }
        if let Some(qr_raw) = qr_opt {
            return match render_qr_png_data_uri(&qr_raw) {
                Ok(data_uri) => Ok(json!({
                    "connected": false,
                    "qr": data_uri,
                    "message": "Scan QR code ini menggunakan WhatsApp di HP Anda"
                })),
                Err(err) => Err((500, json!({ "error": "Failed to generate QR image", "message": err }))),
            };
        }
        tokio::time::sleep(Duration::from_millis(250)).await;
    }

    Ok(json!({
        "connected": false,
        "qr": null,
        "message": "QR code belum tersedia, tunggu beberapa detik..."
    }))
}

pub async fn send_text_message(phone: &str, message: &str) -> Result<Value, (u16, String)> {
    if phone.trim().is_empty() || message.trim().is_empty() {
        return Err((400, "Missing phone or message".to_string()));
    }

    let cfg = config::get_config();
    if cfg.get("wa_master_enabled").and_then(Value::as_bool) == Some(false) {
        return Ok(json!({
            "success": true,
            "skipped": true,
            "message": "WhatsApp sending skipped (wa_master_enabled is false)"
        }));
    }

    let Some(clean_phone) = database::normalize_phone(phone) else {
        return Err((400, format!("Nomor {phone} tidak valid")));
    };

    // Wait briefly if saved session is connecting
    if !WA_STATE.lock().unwrap_or_else(|e| e.into_inner()).connected && has_saved_session() {
        let _ = ensure_client_started().await;
        for _ in 0..20 {
            if WA_STATE.lock().unwrap_or_else(|e| e.into_inner()).connected {
                break;
            }
            tokio::time::sleep(Duration::from_millis(500)).await;
        }
    }

    let client = {
        let st = WA_STATE.lock().unwrap_or_else(|e| e.into_inner());
        if !st.connected {
            return Err((
                503,
                "WhatsApp belum siap atau sedang menghubungkan ulang. Pesan akan dicoba ulang otomatis."
                    .to_string(),
            ));
        }
        st.client.clone()
    };
    let Some(client) = client else {
        return Err((
            503,
            "WhatsApp belum siap atau sedang menghubungkan ulang.".to_string(),
        ));
    };

    // Verify registration on WhatsApp (PN -> resolves PN/LID cleanly)
    let mut target_jid = Jid::pn(&clean_phone);
    match tokio::time::timeout(
        Duration::from_secs(10),
        client.contacts().is_on_whatsapp(&[target_jid.clone()]),
    )
    .await
    {
        Ok(Ok(results)) => {
            if let Some(first) = results.first() {
                if !first.is_registered {
                    return Err((400, format!("Nomor {phone} tidak terdaftar di WhatsApp")));
                }
                target_jid = first.jid.clone();
            }
        }
        Ok(Err(err)) => {
            debug_manager::log_stdout(&format!(
                "[WA Rust] is_on_whatsapp warning for {clean_phone}: {err} (lanjut kirim langsung)"
            ));
        }
        Err(_) => {
            debug_manager::log_stdout(&format!(
                "[WA Rust] is_on_whatsapp timeout for {clean_phone} (lanjut kirim langsung)"
            ));
        }
    }

    let sent = client
        .send_message(target_jid, wa::Message::text(message))
        .await
        .map_err(|e| (500, format!("Gagal mengirim pesan WhatsApp: {e}")))?;

    record_bot_sent_id(sent.message_id.as_str());
    let preview: String = message.chars().take(50).collect();
    debug_manager::log_stdout(&format!("[WA Rust] Message sent to {clean_phone}: \"{preview}...\""));

    Ok(json!({
        "success": true,
        "messageId": sent.message_id.as_str(),
        "timestamp": Utc::now().to_rfc3339(),
    }))
}

pub async fn logout() -> Value {
    debug_manager::log_stdout("[WA Rust] Permintaan logout & bersihkan sesi diterima.");
    let (client_opt, handle_opt, was_connected) = {
        let mut st = WA_STATE.lock().unwrap_or_else(|e| e.into_inner());
        let was_conn = st.connected;
        st.connected = false;
        st.initializing = false;
        st.current_qr = None;
        st.phone = None;
        st.pushname = None;
        st.last_error = Some("WhatsApp telah dikeluarkan".to_string());
        (st.client.take(), st.bot_handle.take(), was_conn)
    };

    if was_connected {
        if let Some(client) = client_opt {
            let _ = tokio::time::timeout(Duration::from_secs(6), client.logout()).await;
        }
    }
    if let Some(handle) = handle_opt {
        let _ = tokio::time::timeout(Duration::from_secs(4), handle.shutdown()).await;
    }

    tokio::time::sleep(Duration::from_millis(200)).await;
    purge_session_files();
    clear_chatbot_runtime_states();
    debug_manager::log_stdout("[WA Rust] Sesi WhatsApp berhasil dikeluarkan dan dibersihkan.");

    json!({
        "success": true,
        "message": "Akun WhatsApp berhasil dikeluarkan dan seluruh data sesi lama telah dibersihkan."
    })
}

pub async fn send_test_poll(raw_phone: &str) -> Result<Value, (u16, String)> {
    let phone_input = if raw_phone.trim().is_empty() {
        "6289522584477"
    } else {
        raw_phone.trim()
    };
    let Some(clean_phone) = database::normalize_phone(phone_input) else {
        return Err((400, "Nomor HP tujuan tidak valid!".to_string()));
    };

    let client = {
        let st = WA_STATE.lock().unwrap_or_else(|e| e.into_inner());
        if !st.connected {
            return Err((
                503,
                "WhatsApp not connected. Please scan QR code first.".to_string(),
            ));
        }
        st.client.clone()
    }
    .ok_or_else(|| (503, "WhatsApp not connected.".to_string()))?;

    let cfg = lg_manager::load_lg_config();
    let (title, options, menu_items) = resolve_welcome_poll_spec(&cfg);
    let jid = Jid::pn(&clean_phone);
    send_tracked_poll(&client, jid, &title, options, menu_items)
        .await
        .map_err(|e| (500, e))?;

    Ok(json!({
        "success": true,
        "message": format!("Poll successfully sent to {clean_phone}")
    }))
}

pub fn get_latest_poll_vote_json() -> Value {
    let guard = LATEST_POLL_VOTE.lock().unwrap_or_else(|e| e.into_inner());
    json!({
        "sender": guard.sender,
        "selected": guard.selected,
        "timestamp": guard.timestamp,
    })
}

pub fn clear_staff_cooldowns() {
    STAFF_COOLDOWN.lock().unwrap_or_else(|e| e.into_inner()).clear();
}

fn clear_chatbot_runtime_states() {
    BOT_SENT_IDS.lock().unwrap_or_else(|e| e.into_inner()).clear();
    TRACKED_POLLS.lock().unwrap_or_else(|e| e.into_inner()).clear();
    PROCESSED_POLLS.lock().unwrap_or_else(|e| e.into_inner()).clear();
    WELCOME_COOLDOWN.lock().unwrap_or_else(|e| e.into_inner()).clear();
    STAFF_COOLDOWN.lock().unwrap_or_else(|e| e.into_inner()).clear();
    AWAITING_NOTA.lock().unwrap_or_else(|e| e.into_inner()).clear();
    USER_MENU_STATE.lock().unwrap_or_else(|e| e.into_inner()).clear();
}

// ============================================================================
// Pure Chatbot Helpers (Parity with legacy wa_service/index.js)
// ============================================================================

/// Returns true only when `chatbot_enabled` is explicitly `true` in config (default OFF).
pub fn is_chatbot_enabled(cfg: &Value) -> bool {
    cfg.get("chatbot_enabled")
        .and_then(Value::as_bool)
        .unwrap_or(false)
}

/// Resolves Welcome Poll cooldown in seconds (default 30 minutes when unset or <= 0).
pub fn resolve_welcome_cooldown_secs(cfg: &Value) -> u64 {
    let mins = cfg
        .get("chatbot_welcome_cooldown")
        .and_then(Value::as_i64)
        .unwrap_or(0);
    if mins > 0 {
        (mins as u64) * 60
    } else {
        30 * 60
    }
}

/// Checks whether incoming text is an explicit greeting that bypasses Welcome Poll cooldown.
pub fn is_explicit_greeting(text: &str) -> bool {
    let low = text.trim().to_lowercase();
    if low.is_empty() {
        return false;
    }
    const GREETINGS: [&str; 14] = [
        "halo",
        "hi",
        "hai",
        "menu",
        "p",
        "bantuan",
        "start",
        "mulai",
        "info",
        "selamat pagi",
        "selamat siang",
        "selamat sore",
        "selamat malam",
        "assalamualaikum",
    ];
    GREETINGS.iter().any(|g| {
        low == *g || low.starts_with(&format!("{g} ")) || low.ends_with(&format!(" {g}"))
    })
}

/// Parses `"status 123"` / `"status123"` shortcut into order ID digits.
pub fn parse_status_shortcut(text: &str) -> Option<String> {
    let low = text.trim().to_lowercase();
    let rest = low.strip_prefix("status")?.trim();
    if !rest.is_empty() && rest.chars().all(|c| c.is_ascii_digit()) {
        Some(rest.to_string())
    } else {
        None
    }
}

/// Matches a numeric choice (`1`, `2`, ...) or text/keyphrase against active menu options.
pub fn match_fallback_menu_option(text: &str, options: &[Value]) -> Option<Value> {
    if options.is_empty() {
        return None;
    }
    let trimmed = text.trim();
    if !trimmed.is_empty() && trimmed.chars().all(|c| c.is_ascii_digit()) {
        if let Ok(num) = trimmed.parse::<usize>() {
            if num >= 1 && num <= options.len() {
                return Some(options[num - 1].clone());
            }
        }
        return None;
    }

    let clean_msg: String = trimmed
        .to_lowercase()
        .chars()
        .filter(|c| c.is_ascii_alphanumeric())
        .collect();
    if clean_msg.is_empty() {
        return None;
    }

    for opt in options {
        let label = opt.get("label").and_then(Value::as_str).unwrap_or("");
        let clean_opt: String = label
            .to_lowercase()
            .chars()
            .filter(|c| c.is_ascii_alphanumeric())
            .collect();
        if clean_opt.is_empty() {
            continue;
        }
        if clean_msg.len() < 3 {
            if clean_msg == clean_opt {
                return Some(opt.clone());
            }
        } else if clean_msg.contains(&clean_opt) || clean_opt.contains(&clean_msg) {
            return Some(opt.clone());
        }
    }

    if clean_msg.len() >= 3 {
        if clean_msg.contains("kembali") || clean_msg == "menu" {
            return options
                .iter()
                .find(|opt| {
                    opt.get("type").and_then(Value::as_str) == Some("back")
                        || opt
                            .get("label")
                            .and_then(Value::as_str)
                            .map(|l| l.to_lowercase().contains("kembali"))
                            .unwrap_or(false)
                })
                .cloned();
        }
        if clean_msg.contains("staff") || clean_msg.contains("kasir") || clean_msg.contains("hubungi") {
            return options
                .iter()
                .find(|opt| {
                    opt.get("type").and_then(Value::as_str) == Some("staff")
                        || opt
                            .get("label")
                            .and_then(Value::as_str)
                            .map(|l| {
                                let ll = l.to_lowercase();
                                ll.contains("staff") || ll.contains("kasir")
                            })
                            .unwrap_or(false)
                })
                .cloned();
        }
        if clean_msg.contains("tidakmenemukan") || clean_msg.contains("nota") || clean_msg.contains("lacak") {
            return options
                .iter()
                .find(|opt| {
                    opt.get("action").and_then(Value::as_str) == Some("status_by_nota")
                        || opt
                            .get("label")
                            .and_then(Value::as_str)
                            .map(|l| {
                                let ll = l.to_lowercase();
                                ll.contains("tidak menemukan") || ll.contains("nota")
                            })
                            .unwrap_or(false)
                })
                .cloned();
        }
    }

    None
}

fn save_user_menu_state(chat_user: &str, sender_phone: &str, items: &[Value]) {
    let entry = UserMenuState {
        current_options: items.to_vec(),
        updated_at: Instant::now(),
    };
    let mut guard = USER_MENU_STATE.lock().unwrap_or_else(|e| e.into_inner());
    guard.retain(|_, v| v.updated_at.elapsed() < Duration::from_secs(7200));
    if !chat_user.is_empty() {
        guard.insert(chat_user.to_string(), entry.clone());
    }
    if !sender_phone.is_empty() && sender_phone != chat_user {
        guard.insert(sender_phone.to_string(), entry);
    }
}

fn get_user_menu_options(chat_user: &str, sender_phone: &str) -> Option<Vec<Value>> {
    let mut guard = USER_MENU_STATE.lock().unwrap_or_else(|e| e.into_inner());
    guard.retain(|_, v| v.updated_at.elapsed() < Duration::from_secs(7200));
    guard
        .get(chat_user)
        .or_else(|| guard.get(sender_phone))
        .map(|s| s.current_options.clone())
}

fn is_staff_paused(chat_user: &str, sender_phone: &str, staff_cd_mins: u64) -> bool {
    if staff_cd_mins == 0 {
        return false;
    }
    let window = Duration::from_secs(staff_cd_mins * 60);
    let guard = STAFF_COOLDOWN.lock().unwrap_or_else(|e| e.into_inner());
    guard
        .get(chat_user)
        .map(|t| t.elapsed() < window)
        .unwrap_or(false)
        || (!sender_phone.is_empty()
            && guard
                .get(sender_phone)
                .map(|t| t.elapsed() < window)
                .unwrap_or(false))
}

// ============================================================================
// Interactive Laundry Chatbot & Encrypted Poll Vote Decryption
// ============================================================================

fn resolve_welcome_poll_spec(cfg: &Value) -> (String, Vec<String>, Vec<Value>) {
    let store_name = cfg
        .get("biz_name")
        .and_then(Value::as_str)
        .filter(|s| !s.trim().is_empty())
        .or_else(|| {
            cfg.get("store_name")
                .and_then(Value::as_str)
                .filter(|s| !s.trim().is_empty())
        })
        .unwrap_or("Smart Laundry");

    let welcome_title = cfg
        .get("chatbot_welcome_message")
        .and_then(Value::as_str)
        .filter(|s| !s.trim().is_empty())
        .map(str::to_string)
        .unwrap_or_else(|| {
            format!("Halo! Selamat datang di {store_name}. 😊 Ada yang bisa kami bantu?")
        });

    let menu_items: Vec<Value> = cfg
        .get("chatbot_menu")
        .and_then(Value::as_array)
        .cloned()
        .unwrap_or_else(|| {
            let hours = cfg
                .get("chatbot_hours")
                .and_then(Value::as_str)
                .unwrap_or("Setiap Hari: 07:00 - 21:00 WIB")
                .to_string();
            vec![
                json!({ "id": "status_cucian", "label": "👕 Cek Status Cucian Saya", "type": "api", "action": "status_cucian" }),
                json!({ "id": "harga", "label": "💰 Daftar Harga & Layanan", "type": "text", "response": cfg.get("chatbot_price_list").and_then(Value::as_str).unwrap_or("Silakan tanyakan daftar harga ke kasir.") }),
                json!({ "id": "jam_operasional", "label": "📅 Jam Operasional & Lokasi", "type": "text", "response": hours }),
                json!({ "id": "hubungi_staff", "label": "📞 Hubungi Staff (Kasir)", "type": "staff", "response": "Baik Kak, pesan Anda telah kami teruskan ke staf kasir kami. Staf kami akan segera membalas chat Anda secara manual. Terima kasih! 😊" }),
            ]
        });

    let options: Vec<String> = menu_items
        .iter()
        .filter_map(|it| it.get("label").and_then(Value::as_str).map(str::to_string))
        .collect();

    if options.is_empty() {
        let fallback_items = vec![
            json!({ "id": "status_cucian", "label": "👕 Cek Status Cucian Saya", "type": "api", "action": "status_cucian" }),
            json!({ "id": "hubungi_staff", "label": "📞 Hubungi Staff (Kasir)", "type": "staff", "response": "Baik Kak, staf kasir kami akan segera membalas chat Anda." }),
        ];
        let fallback_opts = fallback_items
            .iter()
            .filter_map(|it| it.get("label").and_then(Value::as_str).map(str::to_string))
            .collect();
        (welcome_title, fallback_opts, fallback_items)
    } else {
        (welcome_title, options, menu_items)
    }
}

async fn send_tracked_poll(
    client: &Client,
    to: Jid,
    title: &str,
    options: Vec<String>,
    menu_items: Vec<Value>,
) -> Result<String, String> {
    if options.len() < 2 {
        return Err("Poll membutuhkan minimal 2 opsi".to_string());
    }
    let chat_key = to.user.to_string();
    let created = client
        .polls()
        .create(to, title, &options, 1)
        .await
        .map_err(|e| format!("Gagal mengirim poll: {e}"))?;
    let msg_id = created.send_result().message_id.as_str().to_string();
    record_bot_sent_id(&msg_id);
    save_user_menu_state(&chat_key, "", &menu_items);

    let tracked = TrackedPoll {
        creator: created.creator().clone(),
        secret: created.secret().as_bytes().to_vec(),
        options,
        menu_items,
        created_at: Instant::now(),
    };
    {
        let mut polls = TRACKED_POLLS.lock().unwrap_or_else(|e| e.into_inner());
        polls.retain(|_, v| v.created_at.elapsed() < Duration::from_secs(7200));
        polls.insert(msg_id.clone(), tracked);
    }
    Ok(msg_id)
}

async fn send_bot_text(client: &Client, to: Jid, text: &str) {
    match client.send_message(to, wa::Message::text(text)).await {
        Ok(sent) => record_bot_sent_id(sent.message_id.as_str()),
        Err(err) => debug_manager::log_stderr(&format!("[WA Chatbot] Gagal kirim balasan: {err}")),
    }
}

async fn send_response_with_nav_poll(
    client: &Client,
    chat: Jid,
    sender_phone: &str,
    text: &str,
    custom_items: Option<Vec<Value>>,
) {
    let nav_items = custom_items.unwrap_or_else(|| {
        vec![
            json!({ "label": "🔙 Kembali ke Menu Utama", "type": "back" }),
            json!({ "label": "📞 Hubungi Staff (Kasir)", "type": "staff", "response": "Baik Kak, pesan Anda telah kami teruskan ke staf kasir kami. Staf kami akan segera membalas chat Anda secara manual. Terima kasih! 😊" }),
        ]
    });
    let options: Vec<String> = nav_items
        .iter()
        .filter_map(|it| it.get("label").and_then(Value::as_str).map(str::to_string))
        .collect();
    let chat_user = chat.user.to_string();
    save_user_menu_state(&chat_user, sender_phone, &nav_items);

    if text.chars().count() <= 250 {
        if send_tracked_poll(client, chat.clone(), text, options.clone(), nav_items.clone())
            .await
            .is_ok()
        {
            return;
        }
    }
    send_bot_text(client, chat.clone(), text).await;
    let _ = send_tracked_poll(
        client,
        chat,
        "Pilih opsi di bawah untuk navigasi:",
        options,
        nav_items.clone(),
    )
    .await;
    save_user_menu_state(&chat_user, sender_phone, &nav_items);
}

async fn send_welcome_poll_to(
    client: &Client,
    chat: Jid,
    sender_phone: &str,
    cfg: &Value,
) -> Result<(), String> {
    let chat_user = chat.user.to_string();
    let (title, opts, items) = resolve_welcome_poll_spec(cfg);
    save_user_menu_state(&chat_user, sender_phone, &items);
    send_tracked_poll(client, chat, &title, opts, items).await.map(|_| ())
}

fn resolve_sender_phone_digits(ctx: &MessageContext) -> String {
    if ctx.info.source.sender.is_pn() {
        return ctx.info.source.sender.user.to_string();
    }
    if let Some(ref alt) = ctx.info.source.sender_alt {
        if alt.is_pn() {
            return alt.user.to_string();
        }
    }
    ctx.info.source.chat.user.to_string()
}

fn build_status_reply_blocking(
    order_id: Option<String>,
    phone: Option<String>,
    service_type: String,
) -> String {
    let Ok(conn) = database::get_db_connection() else {
        return "Maaf, terjadi kesalahan saat mengakses database status cucian.".to_string();
    };
    super::main::build_chatbot_status_reply_with_conn(
        &conn,
        order_id.as_deref(),
        phone.as_deref(),
        &service_type,
    )
    .unwrap_or_else(|_| "Maaf, status cucian tidak ditemukan untuk nomor Anda saat ini.".to_string())
}

async fn execute_menu_item(
    client: &Client,
    chat: Jid,
    sender_phone: &str,
    item: &Value,
    cfg: &Value,
) {
    let item_type = item.get("type").and_then(Value::as_str).unwrap_or("text");
    match item_type {
        "back" => {
            let _ = send_welcome_poll_to(client, chat, sender_phone, cfg).await;
        }
        "staff" => {
            {
                let chat_user = chat.user.to_string();
                let mut sc = STAFF_COOLDOWN.lock().unwrap_or_else(|e| e.into_inner());
                sc.insert(chat_user.clone(), Instant::now());
                if !sender_phone.is_empty() && sender_phone != chat_user {
                    sc.insert(sender_phone.to_string(), Instant::now());
                }
            }
            let resp = item
                .get("response")
                .and_then(Value::as_str)
                .unwrap_or("Baik Kak, pesan Anda telah kami teruskan ke staf kasir kami. Staf kami akan segera membalas chat Anda secara manual. Terima kasih! 😊");
            send_bot_text(client, chat.clone(), resp).await;
            if let Err(err) = client.chat_actions().mark_chat_as_read(&chat, false, None).await {
                debug_manager::log_stdout(&format!(
                    "[WA Chatbot] mark_chat_as_unread note for {sender_phone}: {err}"
                ));
            }
        }
        "poll" => {
            let sub_title = item
                .get("poll_title")
                .and_then(Value::as_str)
                .or_else(|| item.get("label").and_then(Value::as_str))
                .unwrap_or("Pilih menu berikut:");
            let mut sub_items = item
                .get("children")
                .and_then(Value::as_array)
                .cloned()
                .unwrap_or_default();
            sub_items.push(json!({ "label": "🔙 Kembali ke Menu Utama", "type": "back" }));
            let sub_opts: Vec<String> = sub_items
                .iter()
                .filter_map(|it| it.get("label").and_then(Value::as_str).map(str::to_string))
                .collect();
            let chat_user = chat.user.to_string();
            save_user_menu_state(&chat_user, sender_phone, &sub_items);
            let _ = send_tracked_poll(client, chat, sub_title, sub_opts, sub_items).await;
        }
        "api" => {
            let action = item.get("action").and_then(Value::as_str).unwrap_or("");
            match action {
                "status_cucian" | "status_setrika" => {
                    let stype = if action == "status_setrika" {
                        "gosok".to_string()
                    } else {
                        "laundry".to_string()
                    };
                    let phone_owned = sender_phone.to_string();
                    let reply = tokio::task::spawn_blocking(move || {
                        build_status_reply_blocking(None, Some(phone_owned), stype)
                    })
                    .await
                    .unwrap_or_else(|_| "Maaf, gagal memeriksa status cucian.".to_string());
                    let nav = vec![
                        json!({ "label": "🔍 Saya tidak menemukan cucian saya", "type": "api", "action": "status_by_nota" }),
                        json!({ "label": "🔙 Kembali ke Menu Utama", "type": "back" }),
                        json!({ "label": "📞 Hubungi Staff (Kasir)", "type": "staff" }),
                    ];
                    send_response_with_nav_poll(client, chat, sender_phone, &reply, Some(nav)).await;
                }
                "status_by_nota" => {
                    let chat_user = chat.user.to_string();
                    {
                        let mut guard = AWAITING_NOTA.lock().unwrap_or_else(|e| e.into_inner());
                        guard.insert(chat_user.clone(), Instant::now());
                        if !sender_phone.is_empty() && sender_phone != chat_user {
                            guard.insert(sender_phone.to_string(), Instant::now());
                        }
                    }
                    send_bot_text(
                        client,
                        chat,
                        "Silakan ketik nomor nota Kakak secara langsung (contoh: *123*) untuk melacak status pesanan tersebut.\n\n*(Catatan: Nomor nota dapat dilihat di bagian paling atas kertas nota fisik Kakak, di sebelah tulisan *Order: #* atau *Nota #*)*",
                    )
                    .await;
                }
                _ => {
                    send_response_with_nav_poll(
                        client,
                        chat,
                        sender_phone,
                        "Fitur otomatis ini belum tersedia.",
                        None,
                    )
                    .await;
                }
            }
        }
        _ => {
            let resp = item
                .get("response")
                .and_then(Value::as_str)
                .unwrap_or("Informasi tidak tersedia.");
            send_response_with_nav_poll(client, chat, sender_phone, resp, None).await;
        }
    }
}

async fn handle_incoming_message(ctx: MessageContext) {
    if ctx.info.source.is_group || ctx.info.is_status_stanza {
        return;
    }

    let msg_ts = ctx.info.timestamp.as_secs();
    let start_ts = SERVICE_START_UNIX.load(Ordering::SeqCst);
    if msg_ts + 5 < start_ts {
        return; // Ignore historical messages replayed on reconnect
    }

    let chat = ctx.info.source.chat.clone();
    let chat_user = chat.user.to_string();

    // Detect manual staff message sent from phone -> pause chatbot for this customer
    if ctx.info.source.is_from_me {
        let msg_id = ctx.info.id.as_str().to_string();
        let was_bot = {
            let mut sent = BOT_SENT_IDS.lock().unwrap_or_else(|e| e.into_inner());
            sent.remove(&msg_id)
        };
        if !was_bot {
            STAFF_COOLDOWN
                .lock()
                .unwrap_or_else(|e| e.into_inner())
                .insert(chat_user.clone(), Instant::now());
            debug_manager::log_stdout(&format!(
                "[WA Chatbot] Pesan manual staff ke {chat_user} terdeteksi; chatbot dijeda sementara."
            ));
        }
        return;
    }

    let cfg = lg_manager::load_lg_config();
    if cfg.get("wa_master_enabled").and_then(Value::as_bool) == Some(false) {
        return;
    }
    let chatbot_enabled = is_chatbot_enabled(&cfg);

    let sender_phone = resolve_sender_phone_digits(&ctx);
    let base = ctx.message.get_base_message();

    // 1. Handle encrypted Poll Vote update
    if let Some(poll_upd) = base.poll_update_message.as_option() {
        let poll_id = poll_upd
            .poll_creation_message_key
            .as_option()
            .and_then(|k| k.id.as_deref())
            .unwrap_or("")
            .to_string();
        let vote_opt = poll_upd.vote.as_option();
        if let (false, Some(vote)) = (poll_id.is_empty(), vote_opt) {
            let enc_payload = vote.enc_payload.as_deref().unwrap_or(&[]);
            let enc_iv = vote.enc_iv.as_deref().unwrap_or(&[]);
            let tracked_opt = TRACKED_POLLS
                .lock()
                .unwrap_or_else(|e| e.into_inner())
                .get(&poll_id)
                .cloned();
            if let Some(tracked) = tracked_opt {
                match ctx
                    .client
                    .polls()
                    .decrypt_vote_raw(
                        PollVoteCiphertext {
                            enc_payload,
                            enc_iv,
                        },
                        &tracked.secret,
                        &poll_id,
                        &tracked.creator,
                        &ctx.info.source.sender,
                    )
                    .await
                {
                    Ok(hashes) if !hashes.is_empty() => {
                        let mut selected_labels = Vec::new();
                        let mut selected_idx: Option<usize> = None;
                        for (idx, opt_label) in tracked.options.iter().enumerate() {
                            let opt_hash = compute_sha256(opt_label);
                            if hashes.iter().any(|h| h.as_slice() == opt_hash.as_slice()) {
                                selected_labels.push(opt_label.clone());
                                if selected_idx.is_none() {
                                    selected_idx = Some(idx);
                                }
                            }
                        }
                        if !selected_labels.is_empty() {
                            {
                                let mut latest =
                                    LATEST_POLL_VOTE.lock().unwrap_or_else(|e| e.into_inner());
                                latest.sender = Some(sender_phone.clone());
                                latest.selected = Some(selected_labels.clone());
                                latest.timestamp = Some(Utc::now().to_rfc3339());
                            }
                            let already_handled = {
                                let mut proc =
                                    PROCESSED_POLLS.lock().unwrap_or_else(|e| e.into_inner());
                                if proc.len() > 500 {
                                    proc.clear();
                                }
                                !proc.insert(poll_id.clone())
                            };
                            if chatbot_enabled && !already_handled {
                                if let Some(idx) = selected_idx {
                                    if let Some(item) = tracked.menu_items.get(idx) {
                                        debug_manager::log_stdout(&format!(
                                            "[WA Chatbot] Poll vote dari {sender_phone}: {:?}",
                                            selected_labels
                                        ));
                                        execute_menu_item(&ctx.client, chat, &sender_phone, item, &cfg)
                                            .await;
                                    }
                                }
                            }
                        }
                    }
                    Ok(_) => {}
                    Err(err) => {
                        debug_manager::log_stderr(&format!(
                            "[WA Chatbot] Gagal dekripsi poll vote {poll_id}: {err}"
                        ));
                    }
                }
            }
        }
        return;
    }

    // 2. Plain text incoming DM
    if !chatbot_enabled {
        return;
    }
    let Some(text_raw) = ctx.message.text_content() else {
        return;
    };
    let text = text_raw.trim();
    if text.is_empty() {
        return;
    }

    // Check staff cooldown (default 30 min)
    let staff_cd_mins = cfg
        .get("chatbot_staff_cooldown")
        .and_then(Value::as_i64)
        .unwrap_or(30)
        .max(0) as u64;

    // 1. Check if customer was asked to enter Nota number
    let waiting_nota = {
        let mut map = AWAITING_NOTA.lock().unwrap_or_else(|e| e.into_inner());
        let found = map
            .get(&chat_user)
            .or_else(|| map.get(&sender_phone))
            .copied();
        if let Some(ts) = found {
            if ts.elapsed() < Duration::from_secs(300) {
                true
            } else {
                map.remove(&chat_user);
                map.remove(&sender_phone);
                false
            }
        } else {
            false
        }
    };
    if waiting_nota {
        let text_lower = text.to_lowercase();
        if text_lower.contains("batal") || text_lower.contains("kembali") {
            {
                let mut map = AWAITING_NOTA.lock().unwrap_or_else(|e| e.into_inner());
                map.remove(&chat_user);
                map.remove(&sender_phone);
            }
            let _ = send_welcome_poll_to(&ctx.client, chat, &sender_phone, &cfg).await;
            return;
        }
        let digits: String = text.chars().filter(|c| c.is_ascii_digit()).collect();
        if !digits.is_empty() {
            {
                let mut map = AWAITING_NOTA.lock().unwrap_or_else(|e| e.into_inner());
                map.remove(&chat_user);
                map.remove(&sender_phone);
            }
            let reply = tokio::task::spawn_blocking(move || {
                build_status_reply_blocking(Some(digits), None, "laundry".to_string())
            })
            .await
            .unwrap_or_else(|_| "Maaf, nota tidak ditemukan.".to_string());
            send_response_with_nav_poll(&ctx.client, chat, &sender_phone, &reply, None).await;
            return;
        } else {
            send_bot_text(
                &ctx.client,
                chat,
                "Nomor nota tidak valid. Silakan ketik angka saja (contoh: *123*).\n\n*(Catatan: Nomor nota dapat dilihat di bagian paling atas kertas nota fisik Kakak, di sebelah tulisan *Order: #* atau *Nota #*)*\n\nKetik *batal* jika ingin kembali ke menu utama.",
            )
            .await;
            return;
        }
    }

    // 2. Shortcut: "status 123"
    if let Some(order_digits) = parse_status_shortcut(text) {
        let reply = tokio::task::spawn_blocking(move || {
            build_status_reply_blocking(Some(order_digits), None, "laundry".to_string())
        })
        .await
        .unwrap_or_else(|_| "Maaf, nota tidak ditemukan.".to_string());
        send_response_with_nav_poll(&ctx.client, chat, &sender_phone, &reply, None).await;
        return;
    }

    if is_staff_paused(&chat_user, &sender_phone, staff_cd_mins) {
        return;
    }

    // 3. Fallback numeric ("1", "2") or text ("kembali", "staff", "nota") menu option matching
    if let Some(active_opts) = get_user_menu_options(&chat_user, &sender_phone) {
        if let Some(matched_item) = match_fallback_menu_option(text, &active_opts) {
            execute_menu_item(&ctx.client, chat, &sender_phone, &matched_item, &cfg).await;
            return;
        }
    }

    // 4. Welcome Poll cooldown (default 30 min when <= 0; explicit greetings bypass)
    let effective_cd_secs = resolve_welcome_cooldown_secs(&cfg);
    let explicit_greet = is_explicit_greeting(text);
    {
        let mut cd = WELCOME_COOLDOWN.lock().unwrap_or_else(|e| e.into_inner());
        let last = cd.get(&chat_user).or_else(|| cd.get(&sender_phone)).copied();
        if let Some(ts) = last {
            if ts.elapsed() < Duration::from_secs(effective_cd_secs) && !explicit_greet {
                return;
            }
        }
        cd.insert(chat_user.clone(), Instant::now());
        if !sender_phone.is_empty() && sender_phone != chat_user {
            cd.insert(sender_phone.clone(), Instant::now());
        }
    }

    if let Err(err) = send_welcome_poll_to(&ctx.client, chat.clone(), &sender_phone, &cfg).await {
        debug_manager::log_stderr(&format!(
            "[WA Chatbot] Gagal kirim Welcome Poll, fallback teks: {err}"
        ));
        let (title, _, _) = resolve_welcome_poll_spec(&cfg);
        send_bot_text(&ctx.client, chat, &title).await;
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn qr_png_data_uri_renders_valid_base64_png() {
        let uri = render_qr_png_data_uri("2@TEST_WHATSAPP_PAIRING_PAYLOAD,ABC123").unwrap();
        assert!(uri.starts_with("data:image/png;base64,"));
        let b64 = uri.strip_prefix("data:image/png;base64,").unwrap();
        let raw = base64::engine::general_purpose::STANDARD.decode(b64).unwrap();
        // PNG magic signature: 89 50 4E 47 0D 0A 1A 0A
        assert_eq!(&raw[..8], &[0x89, b'P', b'N', b'G', 0x0D, 0x0A, 0x1A, 0x0A]);
    }

    #[test]
    fn default_status_reports_background_only() {
        let st = get_status_json();
        assert_eq!(st.get("background_only").and_then(Value::as_bool), Some(true));
    }

    #[test]
    fn chatbot_defaults_off_and_welcome_cooldown_defaults_30_minutes() {
        assert!(!is_chatbot_enabled(&json!({})));
        assert!(!is_chatbot_enabled(&json!({ "chatbot_enabled": false })));
        assert!(is_chatbot_enabled(&json!({ "chatbot_enabled": true })));

        assert_eq!(resolve_welcome_cooldown_secs(&json!({})), 1800);
        assert_eq!(
            resolve_welcome_cooldown_secs(&json!({ "chatbot_welcome_cooldown": 0 })),
            1800
        );
        assert_eq!(
            resolve_welcome_cooldown_secs(&json!({ "chatbot_welcome_cooldown": 5 })),
            300
        );
    }

    #[test]
    fn chatbot_numeric_and_text_fallback_matches_menu_options() {
        let opts = vec![
            json!({ "id": "status_cucian", "label": "👕 Cek Status Cucian Saya", "type": "api", "action": "status_cucian" }),
            json!({ "id": "harga", "label": "💰 Daftar Harga & Layanan", "type": "text", "response": "Rp 7.000/kg" }),
            json!({ "id": "nota", "label": "🔍 Saya tidak menemukan cucian saya", "type": "api", "action": "status_by_nota" }),
            json!({ "id": "back", "label": "🔙 Kembali ke Menu Utama", "type": "back" }),
            json!({ "id": "staff", "label": "📞 Hubungi Staff (Kasir)", "type": "staff" }),
        ];

        assert_eq!(
            match_fallback_menu_option("1", &opts)
                .and_then(|v| v.get("id").and_then(Value::as_str).map(str::to_string)),
            Some("status_cucian".to_string())
        );
        assert_eq!(
            match_fallback_menu_option("2", &opts)
                .and_then(|v| v.get("id").and_then(Value::as_str).map(str::to_string)),
            Some("harga".to_string())
        );
        assert_eq!(
            match_fallback_menu_option("9", &opts),
            None
        );
        assert_eq!(
            match_fallback_menu_option("lacak nota", &opts)
                .and_then(|v| v.get("action").and_then(Value::as_str).map(str::to_string)),
            Some("status_by_nota".to_string())
        );
        assert_eq!(
            match_fallback_menu_option("menu", &opts)
                .and_then(|v| v.get("type").and_then(Value::as_str).map(str::to_string)),
            Some("back".to_string())
        );
        assert_eq!(
            match_fallback_menu_option("hubungikasir", &opts)
                .and_then(|v| v.get("type").and_then(Value::as_str).map(str::to_string)),
            Some("staff".to_string())
        );
        assert!(is_explicit_greeting("Halo kak"));
        assert!(!is_explicit_greeting("baik terima kasih"));
        assert_eq!(parse_status_shortcut("status 456"), Some("456".to_string()));
        assert_eq!(parse_status_shortcut("status abc"), None);
    }

    #[test]
    fn ensure_client_skips_restart_when_live_handle_is_reconnecting() {
        assert!(should_skip_restart_on_ensure(true, true));
        // Brief Wi-Fi disconnect while whatsapp-rust driver task is still alive must NOT abort & rebuild
        assert!(should_skip_restart_on_ensure(false, true));
        // Dead or absent handle must trigger clean restart
        assert!(!should_skip_restart_on_ensure(false, false));
    }
}
