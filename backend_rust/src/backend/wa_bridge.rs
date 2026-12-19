//! WhatsApp Node.js bridge, outbox retry worker, and message templates
//! (1:1 clone of `wa_bridge.py`).

use super::{config, database, debug_manager};
#[cfg(feature = "native-wa")]
use super::wa_native;
use chrono::{Duration as ChronoDuration, Local, NaiveDateTime};
use serde::{Deserialize, Serialize};
use serde_json::{json, Value};
use std::collections::HashMap;
use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::{LazyLock, Mutex, OnceLock, RwLock};
use std::time::{Duration, Instant};

/// Default local URL of the Node.js WhatsApp Web bridge service (IPv4 loopback avoids Windows IPv6 ::1 fallback delays).
pub const WA_SERVICE_URL: &str = "http://127.0.0.1:3000";

/// Maximum age in seconds before queued outbox messages are expired as failed (30 minutes).
pub const OUTBOX_EXPIRE_SECONDS: i64 = 1800;

/// Interval in seconds between outbox processing cycles.
pub const OUTBOX_POLL_INTERVAL_SECS: u64 = 30;

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
pub struct WaStatus {
    pub connected: bool,
    #[serde(default)]
    pub error: Option<String>,
    #[serde(flatten)]
    pub extra: HashMap<String, Value>,
}

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
pub struct WaSendResult {
    pub success: bool,
    #[serde(default)]
    pub skipped: bool,
    #[serde(default)]
    pub queued: bool,
    #[serde(default)]
    pub error: Option<String>,
}

#[derive(Debug, Clone)]
pub struct WaConfig {
    pub service_url: String,
    pub master_enabled: bool,
    pub machine_notifications_enabled: bool,
    pub store_name: String,
    pub templates: HashMap<String, String>,
}

impl Default for WaConfig {
    fn default() -> Self {
        Self {
            service_url: WA_SERVICE_URL.to_string(),
            master_enabled: true,
            machine_notifications_enabled: true,
            store_name: "Smart Laundry".to_string(),
            templates: default_wa_templates(),
        }
    }
}

/// Returns the default Indonesian WhatsApp templates matching `wa_bridge.py`.
pub fn default_wa_templates() -> HashMap<String, String> {
    HashMap::from([
        (
            "cucian_masuk".to_string(),
            "Halo Kak {name}, cucian Anda sudah masuk ke antrian/mesin cuci di {toko}."
                .to_string(),
        ),
        (
            "cucian_mulai".to_string(),
            "Halo Kak {name}, cucianmu di {mesin} sudah mulai diproses ya. Estimasi selesai sekitar {estimasi} (± jam {jam_selesai}). Kami akan kirim pesan lagi kalau sudah selesai!"
                .to_string(),
        ),
        (
            "cucian_selesai".to_string(),
            "Halo Kak {name}, cucianmu di {mesin} sudah selesai! Silakan diambil di {toko} ya. Terima kasih!"
                .to_string(),
        ),
        (
            "pelanggan_diambil".to_string(),
            "Halo Kak {name},\n\nLaundry Anda{nota} sudah rapi, bersih, dan wangi! Silakan diambil di outlet {toko} pada jam operasional kami ya Kak.\n\nTerima kasih!"
                .to_string(),
        ),
        (
            "pelanggan_selesai".to_string(),
            "Halo Kak {name},\n\nPemberitahuan dari {toko}:\nCucian Anda{nota} telah *SELESAI* dan siap untuk diambil / diantarkan.\n\nTerima kasih telah mencuci di {toko}!"
                .to_string(),
        ),
        (
            "pelanggan_proses".to_string(),
            "Halo Kak {name},\n\nPesanan Laundry Anda{nota} saat ini sedang kami proses dengan cermat dan higienis. Kami akan mengabari kembali saat cucian selesai.\n\nSalam hangat, {toko}."
                .to_string(),
        ),
        (
            "nota_digital_header".to_string(),
            "Halo Kak *{name}*, berikut adalah rincian pesanan cuci Kakak di {toko}:"
                .to_string(),
        ),
        (
            "nota_digital_footer".to_string(),
            "*INFORMASI:* Kakak akan menerima pesan WhatsApp otomatis ketika proses pencucian dimulai dan setelah selesai/siap diambil.\n=========================\nTerima kasih telah mempercayakan pakaian Kakak kepada kami."
                .to_string(),
        ),
    ])
}

struct CachedWaStatus {
    status: WaStatus,
    updated_at: Option<Instant>,
}

static WA_CONFIG: LazyLock<RwLock<WaConfig>> = LazyLock::new(|| RwLock::new(WaConfig::default()));

static LAST_WA_STATUS: LazyLock<Mutex<CachedWaStatus>> = LazyLock::new(|| {
    Mutex::new(CachedWaStatus {
        status: WaStatus {
            connected: false,
            error: Some("WA service initializing".to_string()),
            extra: HashMap::new(),
        },
        updated_at: None,
    })
});

static OUTBOX_RUNNING: AtomicBool = AtomicBool::new(false);

fn shared_http_client() -> Result<&'static reqwest::Client, String> {
    static CLIENT: OnceLock<reqwest::Client> = OnceLock::new();
    if let Some(c) = CLIENT.get() {
        return Ok(c);
    }
    let built = reqwest::Client::builder()
        .timeout(Duration::from_secs(15))
        .build()
        .map_err(|e| format!("HTTP client error: {e}"))?;
    let _ = CLIENT.set(built);
    Ok(CLIENT.get().expect("WA HTTP client initialized"))
}

/// Normalizes `http://localhost[:port]` to `http://127.0.0.1[:port]` to avoid Windows IPv6 `::1`
/// connection-refused latency against the IPv4-bound Node.js WA service.
pub fn normalize_local_service_url(url: &str) -> String {
    let trimmed = url.trim().trim_end_matches('/');
    let lower = trimmed.to_ascii_lowercase();
    if let Some(rest) = lower.strip_prefix("http://localhost") {
        if rest.is_empty() || rest.starts_with(':') || rest.starts_with('/') {
            let suffix = &trimmed["http://localhost".len()..];
            return format!("http://127.0.0.1{suffix}");
        }
    }
    trimmed.to_string()
}

/// Loads WhatsApp configuration and custom templates from `config.json`.
pub fn load_wa_config() -> WaConfig {
    let raw = config::get_config();
    let mut cfg = WaConfig::default();

    if let Some(url) = raw
        .get("wa_service_url")
        .and_then(Value::as_str)
        .map(str::trim)
        .filter(|s| !s.is_empty())
    {
        cfg.service_url = normalize_local_service_url(url);
    }
    if let Some(master) = raw.get("wa_master_enabled").and_then(Value::as_bool) {
        cfg.master_enabled = master;
    }
    if let Some(machine_notif) = raw
        .get("wa_machine_notifications_enabled")
        .and_then(Value::as_bool)
    {
        cfg.machine_notifications_enabled = machine_notif;
    }
    let store = raw
        .get("biz_name")
        .and_then(Value::as_str)
        .filter(|s| !s.trim().is_empty())
        .or_else(|| {
            raw.get("store_name")
                .and_then(Value::as_str)
                .filter(|s| !s.trim().is_empty())
        });
    if let Some(name) = store {
        cfg.store_name = name.trim().to_string();
    }
    if let Some(obj) = raw.get("wa_templates").and_then(Value::as_object) {
        for (k, v) in obj {
            if let Some(s) = v.as_str() {
                cfg.templates.insert(k.clone(), s.to_string());
            }
        }
    }

    if let Ok(mut guard) = WA_CONFIG.write() {
        *guard = cfg.clone();
    }
    invalidate_wa_status_cache();
    cfg
}

/// Clears cached external WA service status so config URL changes take effect immediately.
pub fn invalidate_wa_status_cache() {
    if let Ok(mut guard) = LAST_WA_STATUS.lock() {
        guard.updated_at = None;
    }
}

/// Returns a snapshot of the active WA configuration.
pub fn current_wa_config() -> WaConfig {
    WA_CONFIG
        .read()
        .map(|g| g.clone())
        .unwrap_or_default()
}

/// Normalizes Indonesian phone numbers into `62xxx` format matching `wa_bridge._normalize_phone`.
pub fn normalize_phone(phone: &str) -> Option<String> {
    database::normalize_phone(phone)
}

/// Replaces `{var}` placeholders plus store-name aliases (`{toko}`, `{laundry}`, `{store_name}`, `{nama_laundry}`).
pub fn format_template_with_store(
    template: &str,
    store_name: &str,
    vars: &[(&str, &str)],
) -> String {
    let mut msg = template.to_string();
    for (k, v) in vars {
        msg = msg.replace(&format!("{{{k}}}"), v);
    }
    for alias in ["{toko}", "{laundry}", "{store_name}", "{nama_laundry}"] {
        msg = msg.replace(alias, store_name);
    }
    msg
}

/// Formats a message template using the currently loaded store name.
pub fn format_template(template: &str, vars: &[(&str, &str)]) -> String {
    let store_name = current_wa_config().store_name;
    format_template_with_store(template, &store_name, vars)
}

/// Parses `"H:MM"` or `"M"` remaining duration and computes estimated `"HH:MM"` finish time.
pub fn compute_estimated_finish_time(estimasi_waktu: &str, now: NaiveDateTime) -> String {
    let trimmed = estimasi_waktu.trim();
    if trimmed.is_empty() {
        return "—".to_string();
    }
    let parts: Vec<&str> = trimmed.split(':').collect();
    let total_minutes = if parts.len() >= 2 {
        match (
            parts[0].trim().parse::<i64>(),
            parts[1].trim().parse::<i64>(),
        ) {
            (Ok(h), Ok(m)) => h * 60 + m,
            _ => return "—".to_string(),
        }
    } else if let Ok(mins) = parts[0].trim().parse::<i64>() {
        mins
    } else {
        return "—".to_string();
    };
    (now + ChronoDuration::minutes(total_minutes))
        .format("%H:%M")
        .to_string()
}

/// Returns true only when compiled with `native-wa` AND `service_url` targets the embedded engine.
pub fn is_native_wa_url(url: &str) -> bool {
    #[cfg(feature = "native-wa")]
    {
        let trimmed = url.trim().trim_end_matches('/').to_lowercase();
        trimmed.is_empty()
            || trimmed == "http://localhost:3000"
            || trimmed == "http://127.0.0.1:3000"
            || trimmed == "native"
    }
    #[cfg(not(feature = "native-wa"))]
    {
        let _ = url;
        false
    }
}

/// Checks WhatsApp connection status (in-process native Rust WA or Node.js/remote bridge).
pub async fn get_wa_status() -> WaStatus {
    let base_url = current_wa_config().service_url;
    #[cfg(feature = "native-wa")]
    if is_native_wa_url(&base_url) {
        let raw = wa_native::get_status_json();
        return serde_json::from_value::<WaStatus>(raw).unwrap_or(WaStatus {
            connected: false,
            error: Some("WA status parse error".to_string()),
            extra: HashMap::new(),
        });
    }

    let now = Instant::now();
    {
        let guard = LAST_WA_STATUS.lock().unwrap_or_else(|e| e.into_inner());
        if let Some(updated) = guard.updated_at {
            if now.duration_since(updated) < Duration::from_secs(3) {
                return guard.status.clone();
            }
        }
    }

    if let Ok(client) = shared_http_client() {
        if let Ok(resp) = client
            .get(format!("{base_url}/status"))
            .timeout(Duration::from_secs(3))
            .send()
            .await
        {
            if resp.status().is_success() {
                if let Ok(parsed) = resp.json::<WaStatus>().await {
                    let mut guard = LAST_WA_STATUS.lock().unwrap_or_else(|e| e.into_inner());
                    guard.status = parsed.clone();
                    guard.updated_at = Some(now);
                    return parsed;
                }
            }
        }
    }

    let mut guard = LAST_WA_STATUS.lock().unwrap_or_else(|e| e.into_inner());
    let expired = guard
        .updated_at
        .map(|t| now.duration_since(t) > Duration::from_secs(10))
        .unwrap_or(true);
    if expired {
        guard.status = WaStatus {
            connected: false,
            error: Some("WA service not reachable".to_string()),
            extra: HashMap::new(),
        };
        guard.updated_at = Some(now);
    }
    guard.status.clone()
}

/// Logs out the WhatsApp session and purges saved auth state.
pub async fn logout_wa() -> Value {
    let base_url = current_wa_config().service_url;
    #[cfg(feature = "native-wa")]
    if is_native_wa_url(&base_url) {
        return wa_native::logout().await;
    }
    let client = match shared_http_client() {
        Ok(c) => c,
        Err(e) => return json!({"success": false, "error": e}),
    };

    let res = client
        .post(format!("{base_url}/logout"))
        .timeout(Duration::from_secs(12))
        .send()
        .await;

    {
        let mut guard = LAST_WA_STATUS.lock().unwrap_or_else(|e| e.into_inner());
        guard.status = WaStatus {
            connected: false,
            error: Some("WhatsApp telah dikeluarkan".to_string()),
            extra: HashMap::new(),
        };
        guard.updated_at = Some(Instant::now());
    }

    match res {
        Ok(resp) => {
            let code = resp.status();
            if code.is_success() {
                resp.json::<Value>()
                    .await
                    .unwrap_or_else(|_| json!({"success": true}))
            } else {
                json!({"success": false, "error": format!("Status code {}", code.as_u16())})
            }
        }
        Err(err) => {
            let err_str = err.to_string();
            if let Ok(mut guard) = LAST_WA_STATUS.lock() {
                guard.status.error = Some(err_str.clone());
            }
            json!({"success": false, "error": err_str})
        }
    }
}

/// Fetches the current WhatsApp pairing QR payload (PNG base64 data URI).
pub async fn get_wa_qr() -> Result<Value, (u16, Value)> {
    let base_url = current_wa_config().service_url;
    #[cfg(feature = "native-wa")]
    if is_native_wa_url(&base_url) {
        return wa_native::get_qr_response().await;
    }
    let client = shared_http_client()
        .map_err(|e| (503, json!({"error": format!("Failed to reach WhatsApp service: {e}")})))?;

    let resp = client
        .get(format!("{base_url}/qr"))
        .timeout(Duration::from_secs(5))
        .send()
        .await
        .map_err(|e| {
            (
                503,
                json!({"error": format!("Failed to reach WhatsApp service: {e}")}),
            )
        })?;

    let code = resp.status();
    if code.is_success() {
        let body = resp
            .json::<Value>()
            .await
            .unwrap_or_else(|_| json!({}));
        Ok(body)
    } else {
        Err((
            code.as_u16(),
            json!({"error": format!("Node service status {}", code.as_u16())}),
        ))
    }
}

/// Returns true if a WhatsApp send error is permanent (unregistered / invalid number)
/// and should NOT be queued or retried in `wa_outbox`.
pub fn is_permanent_wa_error(status_code: Option<u16>, err_msg: &str) -> bool {
    if matches!(status_code, Some(400 | 404 | 422)) {
        return true;
    }
    let low = err_msg.to_lowercase();
    low.contains("tidak terdaftar")
        || low.contains("not registered")
        || low.contains("invalid phone")
        || low.contains("nomor tidak valid")
        || low.contains("tidak valid")
        || low.contains("phone and message")
        || low.contains("no phone number")
}

/// Sends a WhatsApp message with optional outbox metadata (`machine`, `event_type`, `order_id`).
/// Skips `wa_outbox` automatically when the failure is permanent (e.g. number not registered on WA).
pub async fn send_wa_message_with_meta(
    phone: &str,
    message: &str,
    save_to_outbox: bool,
    machine: Option<&str>,
    event_type: Option<&str>,
    order_id: Option<i64>,
) -> WaSendResult {
    let cfg = current_wa_config();
    if !cfg.master_enabled {
        debug_manager::log_stdout(&format!(
            "[WA] WhatsApp master is disabled in settings. Skipping message to {phone}"
        ));
        return WaSendResult {
            success: true,
            skipped: true,
            queued: false,
            error: None,
        };
    }

    let Some(norm_phone) = normalize_phone(phone) else {
        return WaSendResult {
            success: false,
            skipped: true,
            queued: false,
            error: Some("Nomor WhatsApp tidak valid".to_string()),
        };
    };

    if message.trim().is_empty() {
        debug_manager::log_stdout(&format!("[WA] Skipping empty message to {norm_phone}"));
        return WaSendResult {
            success: true,
            skipped: true,
            queued: false,
            error: None,
        };
    }

    #[cfg(feature = "native-wa")]
    if is_native_wa_url(&cfg.service_url) {
        return match wa_native::send_text_message(&norm_phone, message).await {
            Ok(data) => WaSendResult {
                success: data.get("success").and_then(Value::as_bool).unwrap_or(true),
                skipped: data.get("skipped").and_then(Value::as_bool).unwrap_or(false),
                queued: false,
                error: None,
            },
            Err((code, err_msg)) => {
                let permanent = is_permanent_wa_error(Some(code), &err_msg);
                debug_manager::log_error(&format!(
                    "[WA Rust] Send error ({code}, permanent={permanent}): {err_msg}"
                ));
                let mut queued = false;
                if save_to_outbox && !permanent {
                    database::save_wa_outbox_with_meta(
                        &norm_phone,
                        message,
                        machine,
                        event_type,
                        order_id,
                    );
                    queued = true;
                }
                WaSendResult {
                    success: false,
                    skipped: permanent,
                    queued,
                    error: Some(err_msg),
                }
            }
        };
    }

    let client = match shared_http_client() {
        Ok(c) => c,
        Err(e) => {
            let mut queued = false;
            if save_to_outbox {
                database::save_wa_outbox_with_meta(&norm_phone, message, machine, event_type, order_id);
                queued = true;
            }
            return WaSendResult {
                success: false,
                skipped: false,
                queued,
                error: Some(e),
            };
        }
    };

    let resp = client
        .post(format!("{}/send", cfg.service_url))
        .json(&json!({"phone": norm_phone, "message": message}))
        .timeout(Duration::from_secs(15))
        .send()
        .await;

    match resp {
        Ok(r) if r.status().is_success() => {
            let data = r.json::<Value>().await.unwrap_or_else(|_| json!({}));
            if data.get("success").and_then(Value::as_bool) == Some(true) {
                let skipped = data.get("skipped").and_then(Value::as_bool).unwrap_or(false);
                if !skipped {
                    debug_manager::log_stdout(&format!("[WA] Message sent to {norm_phone}"));
                }
                WaSendResult {
                    success: true,
                    skipped,
                    queued: false,
                    error: None,
                }
            } else {
                let err_msg = data
                    .get("error")
                    .and_then(Value::as_str)
                    .unwrap_or("Unknown error from WA service")
                    .to_string();
                let permanent = is_permanent_wa_error(None, &err_msg);
                debug_manager::log_error(&format!(
                    "[WA] WA service returned error (permanent={permanent}): {err_msg}"
                ));
                let mut queued = false;
                if save_to_outbox && !permanent {
                    database::save_wa_outbox_with_meta(
                        &norm_phone,
                        message,
                        machine,
                        event_type,
                        order_id,
                    );
                    queued = true;
                }
                WaSendResult {
                    success: false,
                    skipped: permanent,
                    queued,
                    error: Some(err_msg),
                }
            }
        }
        Ok(r) => {
            let code = r.status().as_u16();
            let err_body = r
                .json::<Value>()
                .await
                .ok()
                .and_then(|v| v.get("error").and_then(Value::as_str).map(str::to_string))
                .unwrap_or_else(|| format!("HTTP {code}"));
            let permanent = is_permanent_wa_error(Some(code), &err_body);
            debug_manager::log_error(&format!(
                "[WA] WA service HTTP error {code} (permanent={permanent}): {err_body}"
            ));
            let mut queued = false;
            if save_to_outbox && !permanent {
                database::save_wa_outbox_with_meta(
                    &norm_phone,
                    message,
                    machine,
                    event_type,
                    order_id,
                );
                queued = true;
            }
            WaSendResult {
                success: false,
                skipped: permanent,
                queued,
                error: Some(err_body),
            }
        }
        Err(err) => {
            let mut queued = false;
            if err.is_connect() {
                debug_manager::log_error("[WA] WA service not reachable, saving to outbox");
                if save_to_outbox {
                    database::save_wa_outbox_with_meta(
                        &norm_phone,
                        message,
                        machine,
                        event_type,
                        order_id,
                    );
                    queued = true;
                }
                WaSendResult {
                    success: false,
                    skipped: false,
                    queued,
                    error: Some("WA service not reachable".to_string()),
                }
            } else {
                debug_manager::log_error(&format!("[WA] Error sending message: {err}"));
                if save_to_outbox {
                    database::save_wa_outbox_with_meta(
                        &norm_phone,
                        message,
                        machine,
                        event_type,
                        order_id,
                    );
                    queued = true;
                }
                WaSendResult {
                    success: false,
                    skipped: false,
                    queued,
                    error: Some(err.to_string()),
                }
            }
        }
    }
}

/// Sends a WhatsApp message via the WA service, saving to `wa_outbox` on transient failure if requested.
pub async fn send_wa_message(phone: &str, message: &str, save_to_outbox: bool) -> WaSendResult {
    send_wa_message_with_meta(phone, message, save_to_outbox, None, None, None).await
}

/// Sends a formatted notification using a template key from `wa_templates`.
pub async fn send_wa_notification(
    phone: &str,
    template_key: &str,
    vars: &[(&str, &str)],
    save_to_outbox: bool,
) -> WaSendResult {
    let cfg = current_wa_config();
    let template = cfg
        .templates
        .get(template_key)
        .cloned()
        .unwrap_or_default();
    if template.trim().is_empty() {
        return WaSendResult {
            success: false,
            skipped: true,
            queued: false,
            error: Some(format!("Template '{template_key}' is empty")),
        };
    }
    let msg = format_template_with_store(&template, &cfg.store_name, vars);
    send_wa_message(phone, &msg, save_to_outbox).await
}

/// Sends WA notification when laundry enters queue/machine (`cucian_masuk`, 3600s phone cooldown, skip if `sequence > 1`).
pub async fn notify_cucian_masuk(phone: &str, nama: &str, mesin: &str) -> WaSendResult {
    let cfg = current_wa_config();
    if phone.trim().is_empty() || !cfg.master_enabled || !cfg.machine_notifications_enabled {
        return WaSendResult {
            success: true,
            skipped: true,
            queued: false,
            error: None,
        };
    }

    if database::has_phone_received_event_recently(phone, "cucian_masuk", 3600) {
        debug_manager::log_stdout(&format!(
            "[WA] Skipping duplicate 'cucian_masuk' WA for {mesin} -> {phone} (already sent recently)"
        ));
        return WaSendResult {
            success: true,
            skipped: true,
            queued: false,
            error: None,
        };
    }

    let sequence = database::get_current_wash_sequence(Some(phone), Some(nama));
    if sequence > 1 {
        debug_manager::log_stdout(&format!(
            "[WA] Skipping 'cucian_masuk' WA for {mesin} because sequence is {sequence} (> 1)"
        ));
        return WaSendResult {
            success: true,
            skipped: true,
            queued: false,
            error: None,
        };
    }

    let mut template = cfg
        .templates
        .get("cucian_masuk")
        .cloned()
        .unwrap_or_default();
    if template.trim().is_empty() {
        template = "Halo Kak {name}, cucian anda sudah masuk ke mesin cuci.".to_string();
    }

    let mesin_clean = mesin.replace('_', " ");
    let seq_str = sequence.to_string();
    let message = format_template_with_store(
        &template,
        &cfg.store_name,
        &[
            ("name", nama),
            ("mesin", &mesin_clean),
            ("sequence", &seq_str),
        ],
    );

    let res = send_wa_message_with_meta(
        phone,
        &message,
        true,
        Some(mesin),
        Some("cucian_masuk"),
        None,
    )
    .await;
    if res.success && !res.skipped {
        database::log_wa_sent(mesin, "cucian_masuk", phone);
    }
    res
}

/// Alias matching legacy `wa_bridge.send_wa_cucian_masuk`.
pub async fn send_wa_cucian_masuk(phone: &str, nama: &str, mesin: &str) -> WaSendResult {
    notify_cucian_masuk(phone, nama, mesin).await
}

/// Sends WA notification when washing physically starts (`cucian_mulai`, 300s machine+phone cooldown, skip if `sequence > 1`).
pub async fn notify_cucian_mulai(
    phone: &str,
    nama: &str,
    mesin: &str,
    estimasi_waktu: &str,
) -> WaSendResult {
    let cfg = current_wa_config();
    if phone.trim().is_empty() || !cfg.master_enabled || !cfg.machine_notifications_enabled {
        return WaSendResult {
            success: true,
            skipped: true,
            queued: false,
            error: None,
        };
    }

    let sequence = database::get_current_wash_sequence(Some(phone), Some(nama));
    if sequence > 1 {
        debug_manager::log_stdout(&format!(
            "[WA] Skipping 'cucian_mulai' WA for {mesin} because sequence is {sequence} (> 1)"
        ));
        return WaSendResult {
            success: true,
            skipped: true,
            queued: false,
            error: None,
        };
    }

    if database::has_wa_been_sent(mesin, "start", phone, 300) {
        debug_manager::log_stdout(&format!("[WA] Skipping duplicate 'start' WA for {mesin} -> {phone}"));
        return WaSendResult {
            success: true,
            skipped: true,
            queued: false,
            error: None,
        };
    }

    let jam_selesai = compute_estimated_finish_time(estimasi_waktu, Local::now().naive_local());
    let template = cfg
        .templates
        .get("cucian_mulai")
        .cloned()
        .unwrap_or_default();
    let mesin_clean = mesin.replace('_', " ");
    let message = format_template_with_store(
        &template,
        &cfg.store_name,
        &[
            ("name", nama),
            ("mesin", &mesin_clean),
            ("estimasi", estimasi_waktu),
            ("jam_selesai", &jam_selesai),
        ],
    );

    let res = send_wa_message_with_meta(
        phone,
        &message,
        true,
        Some(mesin),
        Some("start"),
        None,
    )
    .await;
    if res.success && !res.skipped {
        database::log_wa_sent(mesin, "start", phone);
    }
    res
}

/// Alias matching legacy `wa_bridge.send_wa_cucian_mulai`.
pub async fn send_wa_cucian_mulai(
    phone: &str,
    nama: &str,
    mesin: &str,
    estimasi_waktu: &str,
) -> WaSendResult {
    notify_cucian_mulai(phone, nama, mesin, estimasi_waktu).await
}

/// Sends WA notification when washing completes (`cucian_selesai`), scoped to `order_id` when available.
pub async fn notify_cucian_selesai_for_order(
    phone: &str,
    nama: &str,
    mesin: &str,
    order_id: Option<i64>,
) -> WaSendResult {
    let cfg = current_wa_config();
    if phone.trim().is_empty() || !cfg.master_enabled || !cfg.machine_notifications_enabled {
        return WaSendResult {
            success: true,
            skipped: true,
            queued: false,
            error: None,
        };
    }

    if let Some(oid) = order_id.filter(|&id| id > 0) {
        if database::is_order_wa_completion_sent(oid)
            || database::has_pending_wa_outbox_for_order(oid)
        {
            debug_manager::log_stdout(&format!(
                "[WA] Skipping duplicate 'complete' WA for order #{oid} ({mesin} -> {phone})"
            ));
            return WaSendResult {
                success: true,
                skipped: true,
                queued: false,
                error: None,
            };
        }
    } else if database::has_wa_been_sent(mesin, "complete", phone, 600) {
        debug_manager::log_stdout(&format!(
            "[WA] Skipping duplicate 'complete' WA for {mesin} -> {phone}"
        ));
        return WaSendResult {
            success: true,
            skipped: true,
            queued: false,
            error: None,
        };
    }

    let template = cfg
        .templates
        .get("cucian_selesai")
        .cloned()
        .unwrap_or_default();
    let mesin_clean = mesin.replace('_', " ");
    let message = format_template_with_store(
        &template,
        &cfg.store_name,
        &[("name", nama), ("mesin", &mesin_clean)],
    );

    let res = send_wa_message_with_meta(
        phone,
        &message,
        true,
        Some(mesin),
        Some("complete"),
        order_id,
    )
    .await;
    if res.success && !res.skipped {
        database::log_wa_sent(mesin, "complete", phone);
        if let Some(oid) = order_id.filter(|&id| id > 0) {
            database::mark_order_wa_completion_sent(oid);
        }
    }
    res
}

/// Sends WA notification when washing completes (`cucian_selesai`, 600s machine+phone cooldown).
pub async fn notify_cucian_selesai(phone: &str, nama: &str, mesin: &str) -> WaSendResult {
    notify_cucian_selesai_for_order(phone, nama, mesin, None).await
}

/// Alias matching legacy `wa_bridge.send_wa_cucian_selesai`.
pub async fn send_wa_cucian_selesai(phone: &str, nama: &str, mesin: &str) -> WaSendResult {
    notify_cucian_selesai_for_order(phone, nama, mesin, None).await
}

/// Sends completion WA with explicit `order_id` tracking for outbox & accurate DB marking.
pub async fn send_wa_cucian_selesai_for_order(
    phone: &str,
    nama: &str,
    mesin: &str,
    order_id: Option<i64>,
) -> WaSendResult {
    notify_cucian_selesai_for_order(phone, nama, mesin, order_id).await
}

/// Checks whether a queued outbox timestamp has exceeded the 30-minute expiration window.
pub fn is_outbox_message_expired(created_at: &str, now: NaiveDateTime) -> (bool, i64) {
    let trimmed = created_at.trim();
    let mut parsed: Option<NaiveDateTime> = None;
    if let Ok(dt) = chrono::DateTime::parse_from_rfc3339(trimmed) {
        parsed = Some(dt.with_timezone(&Local).naive_local());
    }
    if parsed.is_none() {
        let clean = trimmed.trim_end_matches('Z');
        for fmt in [
            "%Y-%m-%d %H:%M:%S",
            "%Y-%m-%d %H:%M:%S%.f",
            "%Y-%m-%dT%H:%M:%S%.f",
            "%Y-%m-%dT%H:%M:%S",
        ] {
            if let Ok(dt) = NaiveDateTime::parse_from_str(clean, fmt) {
                parsed = Some(dt);
                break;
            }
        }
    }
    match parsed {
        Some(created_dt) => {
            let age = (now - created_dt).num_seconds();
            (age > OUTBOX_EXPIRE_SECONDS, age)
        }
        None => {
            debug_manager::log_error(&format!("[WA] Error parsing outbox created_at: {trimmed}"));
            (false, 0)
        }
    }
}

/// Runs a single outbox processing pass (useful for testing or on-demand flush).
pub async fn process_outbox_once() {
    let pending = database::get_pending_wa_outbox(10);
    if pending.is_empty() {
        return;
    }

    let status = get_wa_status().await;
    if !status.connected {
        return;
    }

    let now = Local::now().naive_local();
    for msg in pending {
        let (expired, age_seconds) = is_outbox_message_expired(&msg.created_at, now);
        if expired {
            debug_manager::log_stdout(&format!(
                "[WA] Discarding expired outbox message {} to {} (Created: {}, Age: {}s)",
                msg.id, msg.phone, msg.created_at, age_seconds
            ));
            database::mark_wa_outbox_failed(msg.id);
            continue;
        }

        // Deduplicate completion outbox rows if completion WA was already delivered via another path.
        if msg.event_type.as_deref() == Some("complete") {
            let already_sent_order = msg
                .order_id
                .filter(|&id| id > 0)
                .map(database::is_order_wa_completion_sent)
                .unwrap_or(false);
            let already_sent_machine = msg
                .machine
                .as_deref()
                .map(|m| database::has_wa_been_sent(m, "complete", &msg.phone, 1800))
                .unwrap_or(false);
            if already_sent_order || already_sent_machine {
                debug_manager::log_stdout(&format!(
                    "[WA] Skipping duplicate outbox completion id={} to {} (already sent)",
                    msg.id, msg.phone
                ));
                database::mark_wa_outbox_sent(msg.id);
                continue;
            }
        }

        let res = send_wa_message(&msg.phone, &msg.message, false).await;
        if res.success {
            database::mark_wa_outbox_sent(msg.id);
            if !res.skipped {
                if let (Some(ref machine), Some(ref event_type)) = (&msg.machine, &msg.event_type) {
                    database::log_wa_sent(machine, event_type, &msg.phone);
                }
                if msg.event_type.as_deref() == Some("complete") {
                    if let Some(oid) = msg.order_id.filter(|&id| id > 0) {
                        database::mark_order_wa_completion_sent(oid);
                    }
                }
            }
        } else if res.skipped
            || res
                .error
                .as_deref()
                .map(|e| is_permanent_wa_error(None, e))
                .unwrap_or(false)
        {
            debug_manager::log_stdout(&format!(
                "[WA] Permanent error on outbox id={} ({:?}); marking failed permanently.",
                msg.id, res.error
            ));
            database::mark_wa_outbox_failed(msg.id);
        } else {
            database::increment_wa_outbox_retry(msg.id);
        }
    }
}

/// Starts the background outbox worker on the provided Tokio runtime handle (30s retry cycle).
pub fn start_outbox_worker(rt: &tokio::runtime::Handle) {
    if OUTBOX_RUNNING
        .compare_exchange(false, true, Ordering::SeqCst, Ordering::SeqCst)
        .is_err()
    {
        return;
    }

    load_wa_config();
    rt.spawn(async {
        debug_manager::log_stdout("[WA] Outbox processor started");
        while OUTBOX_RUNNING.load(Ordering::SeqCst) {
            process_outbox_once().await;
            tokio::time::sleep(Duration::from_secs(OUTBOX_POLL_INTERVAL_SECS)).await;
        }
    });
}

/// Stops the background WA outbox worker.
pub fn stop_outbox() {
    OUTBOX_RUNNING.store(false, Ordering::SeqCst);
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn phone_normalization_parity() {
        assert_eq!(normalize_phone("0812-3456-7890"), Some("6281234567890".into()));
        assert_eq!(normalize_phone("+62 812 3456 7890"), Some("6281234567890".into()));
        assert_eq!(normalize_phone("+6208123456789"), Some("628123456789".into()));
        assert_eq!(normalize_phone("8123456789"), Some("628123456789".into()));
        assert_eq!(normalize_phone("628111222333"), Some("628111222333".into()));
        assert_eq!(normalize_phone("08123"), None);
        assert_eq!(normalize_phone("   "), None);
    }

    #[test]
    fn template_replacement_and_finish_time_estimation() {
        let now = NaiveDateTime::parse_from_str("2026-04-01 10:00:00", "%Y-%m-%d %H:%M:%S")
            .expect("valid datetime");
        let finish = compute_estimated_finish_time("1:15", now);
        assert_eq!(finish, "11:15");
        assert_eq!(compute_estimated_finish_time("invalid", now), "—");

        let tpl = default_wa_templates()["cucian_mulai"].clone();
        let rendered = format_template_with_store(
            &tpl,
            "Azima Laundry",
            &[
                ("name", "Budi"),
                ("mesin", "Mesin Cuci 2"),
                ("estimasi", "1:15"),
                ("jam_selesai", &finish),
            ],
        );
        assert!(rendered.contains("Budi"));
        assert!(rendered.contains("Mesin Cuci 2"));
        assert!(rendered.contains("1:15"));
        assert!(rendered.contains("11:15"));

        let masuk = format_template_with_store(
            "Halo {name} di {toko} / {laundry} / {store_name} / {nama_laundry}",
            "Klin Laundry",
            &[("name", "Sari")],
        );
        assert_eq!(
            masuk,
            "Halo Sari di Klin Laundry / Klin Laundry / Klin Laundry / Klin Laundry"
        );
    }

    #[test]
    fn outbox_expiration_window_is_1800s() {
        let now = NaiveDateTime::parse_from_str("2026-04-01 12:00:00", "%Y-%m-%d %H:%M:%S")
            .expect("valid");
        let (expired_fresh, age_fresh) = is_outbox_message_expired("2026-04-01 11:45:00", now);
        assert!(!expired_fresh);
        assert_eq!(age_fresh, 900);

        let (expired_old, age_old) = is_outbox_message_expired("2026-04-01 11:29:59", now);
        assert!(expired_old);
        assert_eq!(age_old, 1801);
    }

    #[test]
    fn normalize_local_service_url_rewrites_localhost_only() {
        assert_eq!(
            normalize_local_service_url("http://localhost:3000/"),
            "http://127.0.0.1:3000"
        );
        assert_eq!(
            normalize_local_service_url("HTTP://LOCALHOST:3000"),
            "http://127.0.0.1:3000"
        );
        assert_eq!(
            normalize_local_service_url("http://127.0.0.1:3000/"),
            "http://127.0.0.1:3000"
        );
        assert_eq!(
            normalize_local_service_url("http://192.168.1.50:3000/"),
            "http://192.168.1.50:3000"
        );
        assert_eq!(
            normalize_local_service_url("http://localhost.localdomain:3000"),
            "http://localhost.localdomain:3000"
        );
    }
}
