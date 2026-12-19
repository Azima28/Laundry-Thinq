//! Tuya / Bardi Smartplug LAN + Cloud manager (1:1 clone of `tuya_manager.py`
//! using Pure Rust v3.1, v3.3 ECB+CRC32, v3.4 3-way+HMAC, v3.5 AES-GCM 0x6699,
//! UDP 6666/6667/7000 discovery, /24 probe, and Tuya OpenAPI v2.0 Cloud fallback).

use super::{config, database, debug_manager, lg_manager, machine_manager, sse_manager};
use aes::cipher::{generic_array::GenericArray, BlockDecrypt, BlockEncrypt, KeyInit};
use aes::Aes128;
use aes_gcm::aead::{Aead, Payload};
use aes_gcm::{Aes128Gcm, Nonce};
use base64::{engine::general_purpose::STANDARD as BASE64_STANDARD, Engine as _};
use chrono::Local;
use hmac::{Hmac, Mac};
use rand::RngCore;
use serde::{Deserialize, Serialize};
use serde_json::{json, Value};
use sha2::{Digest, Sha256};
use std::collections::{HashMap, HashSet};
use std::net::{IpAddr, UdpSocket};
use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::{LazyLock, Mutex, OnceLock};
use std::time::{Duration, Instant};
use tokio::io::{AsyncReadExt, AsyncWriteExt};
use tokio::net::TcpStream;

type HmacSha256 = Hmac<Sha256>;

pub const TUYA_PORT: u16 = 6668;
pub const TUYA_DEFAULT_ENDPOINT: &str = "https://openapi.tuyaus.com";

const CMD_SESS_KEY_NEG_START: u32 = 0x03;
const CMD_SESS_KEY_NEG_RESP: u32 = 0x04;
const CMD_SESS_KEY_NEG_FINISH: u32 = 0x05;
const CMD_CONTROL_V33: u32 = 0x07;
const CMD_DP_QUERY_V33: u32 = 0x0A;
const CMD_CONTROL_NEW: u32 = 0x0D;
const CMD_DP_QUERY_NEW: u32 = 0x10;

/// Precomputed MD5("yGAdlopoPVldABfn") key used by Tuya UDP port 6667 encrypted broadcasts.
const TUYA_UDP_KEY: [u8; 16] = [
    0x6c, 0x1e, 0xc8, 0xe2, 0xbb, 0x9b, 0xb5, 0x9a, 0xb5, 0x0b, 0x0d, 0xaf, 0x64, 0x9b, 0x41, 0x0a,
];

#[derive(Debug, Clone, Serialize, Deserialize, Default, PartialEq, Eq)]
pub struct TuyaCredentials {
    pub access_id: String,
    pub access_secret: String,
    pub app_uid: String,
    pub endpoint: String,
}

#[derive(Debug, Clone, Serialize, Deserialize, Default, PartialEq, Eq)]
pub struct TuyaDeviceRecord {
    pub id: String,
    pub name: String,
    #[serde(default)]
    pub local_key: String,
    #[serde(default)]
    pub category: String,
    #[serde(default)]
    pub ip: String,
    #[serde(default)]
    pub local_ip: String,
    #[serde(default)]
    pub version: String,
    #[serde(default)]
    pub switch_code: String,
    #[serde(default)]
    pub online: bool,
}

impl TuyaDeviceRecord {
    /// Selects a valid private RFC1918 LAN IPv4 address (`local_ip` preferred over `ip`).
    pub fn effective_lan_ip(&self) -> Option<String> {
        let pick = |cand: &str| -> Option<String> {
            let trimmed = cand.trim();
            if is_private_ip(trimmed) {
                Some(trimmed.to_string())
            } else {
                None
            }
        };
        pick(&self.local_ip).or_else(|| pick(&self.ip))
    }

    pub fn effective_switch_code(&self) -> &str {
        if self.switch_code.trim().is_empty() {
            "switch_1"
        } else {
            self.switch_code.trim()
        }
    }
}

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq)]
pub struct TuyaDryerStatus {
    pub success: bool,
    pub online: bool,
    pub switch: bool,
    pub countdown: i64,
    pub power: f64,
    #[serde(default)]
    pub voltage: f64,
    pub mode: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub error: Option<String>,
}

impl Default for TuyaDryerStatus {
    fn default() -> Self {
        Self {
            success: false,
            online: false,
            switch: false,
            countdown: 0,
            power: 0.0,
            voltage: 0.0,
            mode: "offline".to_string(),
            error: None,
        }
    }
}

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
pub struct TuyaActionResult {
    pub success: bool,
    #[serde(default)]
    pub mode: Option<String>,
    #[serde(default)]
    pub error: Option<String>,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct TuyaSyncResult {
    pub success: bool,
    #[serde(default)]
    pub devices: Vec<TuyaDeviceRecord>,
    #[serde(default)]
    pub error: Option<String>,
}

#[derive(Debug, Clone)]
struct ScannedLanInfo {
    ip: String,
    version: String,
}

const TUYA_LAN_CONNECT_TIMEOUT_MS: u64 = 1100;
const TUYA_LAN_IO_TIMEOUT_MS: u64 = 1200;
const TUYA_LAN_READ_BUDGET_MS: u64 = 1400;
const TUYA_LAN_SCAN_CONNECT_MS: u64 = 450;
const TUYA_LAN_CONTROL_BUDGET_MS: u64 = 2600;
const TUYA_LAN_CONTROL_LOCK_WAIT_MS: u64 = 450;
const TUYA_LAN_AMBIGUOUS_PROBE_MS: u64 = 800;
const TUYA_COMMAND_HARD_DEADLINE_MS: u64 = 12_000;
const TUYA_LAN_HEALTH_COOLDOWN_SECS: u64 = 45;
const TUYA_CLOUD_QUOTA_BACKOFF_SECS: u64 = 900;
const TUYA_CLOUD_POLL_IDLE_SECS: u64 = 90;
const TUYA_CLOUD_POLL_ACTIVE_SECS: u64 = 30;
const TUYA_CLOUD_POLL_RECOVERY_SECS: u64 = 15;
const TUYA_CLOUD_OFFLINE_GRACE_MAX_AGE_SECS: u64 = 240;
const TUYA_CLOUD_START_GRACE_SECS: u64 = 18;
const TUYA_LAN_START_GRACE_SECS: u64 = 6;
const TUYA_OFFLINE_GRACE_FAILURES: u32 = 3;
const TUYA_OFFLINE_GRACE_MAX_AGE_SECS: u64 = 45;
const MACHINE_BINDING_CACHE_TTL_SECS: u64 = 2;

/// Returns `true` ONLY when a machine row is explicitly configured as Manual (`url == "-"` or empty)
/// without a cloud provider (`tuya` / `lg_thinq`) or `external_id`.
/// Upgraded legacy DB rows (`ALTER TABLE machines ADD COLUMN provider TEXT DEFAULT 'manual'`)
/// keep their non-dash alias URL (e.g. `Pengering_1`) and remain eligible for Tuya control & auto-bind!
pub fn is_explicit_manual_machine(
    provider: &str,
    url: &str,
    external_id: Option<&str>,
) -> bool {
    let ext_empty = external_id.map(str::trim).unwrap_or("").is_empty();
    if !ext_empty
        || provider.eq_ignore_ascii_case("tuya")
        || provider.eq_ignore_ascii_case("lg_thinq")
    {
        return false;
    }
    let u = url.trim();
    u.is_empty() || u == "-"
}

static MACHINE_BINDINGS_CACHE: LazyLock<
    Mutex<Option<(Vec<database::MachineRecord>, Instant)>>,
> = LazyLock::new(|| Mutex::new(None));

/// Clears cached `machines` table bindings so renames/re-mappings take effect immediately.
pub fn invalidate_machine_binding_cache() {
    let mut guard = MACHINE_BINDINGS_CACHE
        .lock()
        .unwrap_or_else(|e| e.into_inner());
    *guard = None;
}

fn load_machine_bindings_cached() -> Vec<database::MachineRecord> {
    {
        let guard = MACHINE_BINDINGS_CACHE
            .lock()
            .unwrap_or_else(|e| e.into_inner());
        if let Some((ref rows, ts)) = *guard {
            if ts.elapsed() < Duration::from_secs(MACHINE_BINDING_CACHE_TTL_SECS) {
                return rows.clone();
            }
        }
    }
    let rows = database::get_all_machines();
    let mut guard = MACHINE_BINDINGS_CACHE
        .lock()
        .unwrap_or_else(|e| e.into_inner());
    *guard = Some((rows.clone(), Instant::now()));
    rows
}

/// Returns `true` if `entity_id` maps to a non-LG dryer row in the cached `machines` table
/// (`machine_type == 'pengering'`, `key == 'pengering'`, or `provider == 'tuya'`), even when renamed
/// to a custom display name without `"pengering"` / `"dryer"` keywords.
/// Uses strict 2-pass matching (`name` across all rows FIRST, then `external_id`, then `url` fallback)
/// and explicitly excludes `provider == 'lg_thinq'` so LG ThinQ dryers stay on ThinQ monitoring.
pub fn is_dryer_machine_binding(entity_id: &str) -> bool {
    let trimmed = entity_id.trim();
    let norm = normalize_entity_key(trimmed);
    if norm.is_empty() {
        return false;
    }
    let bindings = load_machine_bindings_cached();
    let matched = bindings
        .iter()
        .find(|m| normalize_entity_key(&m.name) == norm)
        .or_else(|| {
            bindings.iter().find(|m| {
                m.external_id
                    .as_deref()
                    .map(|e| !e.trim().is_empty() && e.trim().eq_ignore_ascii_case(trimmed))
                    .unwrap_or(false)
            })
        })
        .or_else(|| {
            bindings
                .iter()
                .find(|m| m.url != "-" && normalize_entity_key(&m.url) == norm)
        });

    let Some(m) = matched else {
        return false;
    };
    if m.provider.eq_ignore_ascii_case("lg_thinq") {
        return false;
    }
    m.machine_type.eq_ignore_ascii_case("pengering")
        || m.key.eq_ignore_ascii_case("pengering")
        || m.provider.eq_ignore_ascii_case("tuya")
}

fn cache_key_for_entity(entity_id: &str) -> String {
    if let Some(dev) = resolve_tuya_device(entity_id) {
        if !dev.id.trim().is_empty() {
            return dev.id;
        }
    }
    normalize_entity_key(entity_id)
}

#[derive(Debug, Clone)]
struct CachedDryerEntry {
    status: TuyaDryerStatus,
    updated_at: Instant,
    seq: u64,
}

#[derive(Debug, Clone, Default)]
struct TuyaRuntimeState {
    lan_failures: u32,
    lan_unhealthy_until: Option<Instant>,
    offline_failures: u32,
    cmd_epoch: u64,
    last_cmd_at: Option<Instant>,
    last_cmd_mode: String,
    last_cmd_switch: Option<bool>,
}

static TUYA_STATE_CACHE: LazyLock<Mutex<HashMap<String, CachedDryerEntry>>> =
    LazyLock::new(|| Mutex::new(HashMap::new()));
static TUYA_CACHE_SEQ: std::sync::atomic::AtomicU64 = std::sync::atomic::AtomicU64::new(1);
static TUYA_RUNTIME_STATE: LazyLock<Mutex<HashMap<String, TuyaRuntimeState>>> =
    LazyLock::new(|| Mutex::new(HashMap::new()));
static DEVICE_LAN_LOCKS: LazyLock<Mutex<HashMap<String, std::sync::Arc<tokio::sync::Mutex<()>>>>> =
    LazyLock::new(|| Mutex::new(HashMap::new()));
static SCANNED_LAN_IPS: LazyLock<Mutex<HashMap<String, ScannedLanInfo>>> =
    LazyLock::new(|| Mutex::new(HashMap::new()));
static LAST_TUYA_LOG_STATE: LazyLock<Mutex<HashMap<String, String>>> =
    LazyLock::new(|| Mutex::new(HashMap::new()));
static TOKEN_CACHE: LazyLock<tokio::sync::Mutex<HashMap<String, (String, Instant)>>> =
    LazyLock::new(|| tokio::sync::Mutex::new(HashMap::new()));
static SWITCH_CODE_CACHE: LazyLock<Mutex<HashMap<String, String>>> =
    LazyLock::new(|| Mutex::new(HashMap::new()));
static IOT03_CMD_SUPPORTED: AtomicBool = AtomicBool::new(true);
static LEGACY_STATUS_SUPPORTED: AtomicBool = AtomicBool::new(true);
static CLOUD_QUOTA_BACKOFF_UNTIL: LazyLock<Mutex<Option<(Instant, String)>>> =
    LazyLock::new(|| Mutex::new(None));
static CLOUD_LAST_POLL_AT: LazyLock<Mutex<HashMap<String, Instant>>> =
    LazyLock::new(|| Mutex::new(HashMap::new()));
static RUNTIME_HANDLE: OnceLock<tokio::runtime::Handle> = OnceLock::new();
static TUYA_THREAD_RUNNING: AtomicBool = AtomicBool::new(false);
static LAN_SCAN_IN_FLIGHT: AtomicBool = AtomicBool::new(false);
static REFRESH_IN_FLIGHT: LazyLock<Mutex<HashSet<String>>> =
    LazyLock::new(|| Mutex::new(HashSet::new()));
static COMMAND_PRIORITY_COUNTS: LazyLock<Mutex<HashMap<String, usize>>> =
    LazyLock::new(|| Mutex::new(HashMap::new()));

struct CommandPriorityGuard(String);

impl CommandPriorityGuard {
    fn enter(dev_id: &str) -> Self {
        let key = dev_id.trim().to_lowercase();
        if !key.is_empty() {
            let mut guard = COMMAND_PRIORITY_COUNTS
                .lock()
                .unwrap_or_else(|e| e.into_inner());
            *guard.entry(key.clone()).or_insert(0) += 1;
        }
        Self(key)
    }
}

impl Drop for CommandPriorityGuard {
    fn drop(&mut self) {
        if !self.0.is_empty() {
            let mut guard = COMMAND_PRIORITY_COUNTS
                .lock()
                .unwrap_or_else(|e| e.into_inner());
            if let Some(c) = guard.get_mut(&self.0) {
                if *c <= 1 {
                    guard.remove(&self.0);
                } else {
                    *c -= 1;
                }
            }
        }
    }
}

fn is_command_priority_active(dev_id: &str) -> bool {
    let key = dev_id.trim().to_lowercase();
    if key.is_empty() {
        return false;
    }
    COMMAND_PRIORITY_COUNTS
        .lock()
        .unwrap_or_else(|e| e.into_inner())
        .get(&key)
        .copied()
        .unwrap_or(0)
        > 0
}

fn device_lan_mutex(dev_id: &str) -> std::sync::Arc<tokio::sync::Mutex<()>> {
    let key = dev_id.trim().to_lowercase();
    let mut guard = DEVICE_LAN_LOCKS.lock().unwrap_or_else(|e| e.into_inner());
    guard
        .entry(key)
        .or_insert_with(|| std::sync::Arc::new(tokio::sync::Mutex::new(())))
        .clone()
}

fn record_lan_health(entity_id: &str, ok: bool) {
    let key = cache_key_for_entity(entity_id);
    let mut guard = TUYA_RUNTIME_STATE.lock().unwrap_or_else(|e| e.into_inner());
    let st = guard.entry(key).or_default();
    if ok {
        st.lan_failures = 0;
        st.lan_unhealthy_until = None;
    } else {
        st.lan_failures = st.lan_failures.saturating_add(1);
        if st.lan_failures >= 2 {
            st.lan_unhealthy_until =
                Some(Instant::now() + Duration::from_secs(TUYA_LAN_HEALTH_COOLDOWN_SECS));
        }
    }
}

fn is_cloud_quota_or_expired_msg(msg: &str) -> bool {
    let low = msg.to_lowercase();
    if low.contains("28841004") || low.contains("28841003") {
        return true;
    }
    // Exclude normal transient auth/clock expiry (e.g. code 1010 "token is expired", 1013 "request time is expired")
    if (low.contains("token")
        || low.contains("timestamp")
        || low.contains("request time")
        || low.contains("session"))
        && !low.contains("quota")
        && !low.contains("trial")
        && !low.contains("subscription")
        && !low.contains("plan")
    {
        return false;
    }
    low.contains("quota")
        || low.contains("trial")
        || low.contains("subscription")
        || (low.contains("expired")
            && (low.contains("plan") || low.contains("service") || low.contains("cloud")))
}

fn is_cloud_quota_or_expired_error(res: &Value) -> bool {
    if res.get("success").and_then(Value::as_bool) == Some(true) {
        return false;
    }
    let code = res.get("code").and_then(Value::as_i64).unwrap_or(0);
    if code == 1010 || code == 1011 || code == 1013 {
        return false;
    }
    let msg = res.get("msg").and_then(Value::as_str).unwrap_or("");
    code == 28841004 || code == 28841003 || is_cloud_quota_or_expired_msg(msg)
}

fn record_cloud_quota_exhausted(reason: &str) {
    let clean = if reason.trim().is_empty() {
        "IoT Core trial quota is exhausted."
    } else {
        reason.trim()
    };
    let mut guard = CLOUD_QUOTA_BACKOFF_UNTIL
        .lock()
        .unwrap_or_else(|e| e.into_inner());
    let should_log = match *guard {
        Some((until, _)) => Instant::now() >= until,
        None => true,
    };
    *guard = Some((
        Instant::now() + Duration::from_secs(TUYA_CLOUD_QUOTA_BACKOFF_SECS),
        clean.to_string(),
    ));
    drop(guard);
    if should_log {
        debug_manager::log_stdout(&format!(
            "[Tuya Cloud] Quota/Trial exhausted ({clean}) -> switching to Local LAN-Only mode for {}m!",
            TUYA_CLOUD_QUOTA_BACKOFF_SECS / 60
        ));
    }
}

fn cloud_quota_backoff_reason() -> Option<String> {
    let mut guard = CLOUD_QUOTA_BACKOFF_UNTIL
        .lock()
        .unwrap_or_else(|e| e.into_inner());
    if let Some((until, ref reason)) = *guard {
        if Instant::now() < until {
            return Some(reason.clone());
        }
        *guard = None;
    }
    None
}

fn clear_cloud_quota_backoff() {
    let mut guard = CLOUD_QUOTA_BACKOFF_UNTIL
        .lock()
        .unwrap_or_else(|e| e.into_inner());
    *guard = None;
}

fn should_allow_cloud_poll(dev_key: &str, min_interval: Duration) -> bool {
    let key = cache_key_for_entity(dev_key);
    let guard = CLOUD_LAST_POLL_AT.lock().unwrap_or_else(|e| e.into_inner());
    match guard.get(&key) {
        Some(ts) => ts.elapsed() >= min_interval,
        None => true,
    }
}

fn mark_cloud_poll_now(dev_key: &str) {
    let key = cache_key_for_entity(dev_key);
    let mut guard = CLOUD_LAST_POLL_AT.lock().unwrap_or_else(|e| e.into_inner());
    guard.insert(key, Instant::now());
}

fn should_skip_lan_fast_path(entity_id: &str) -> bool {
    // NEVER skip Local LAN when Tuya Cloud trial/quota is exhausted!
    if cloud_quota_backoff_reason().is_some() {
        return false;
    }
    let key = cache_key_for_entity(entity_id);
    let mut guard = TUYA_RUNTIME_STATE.lock().unwrap_or_else(|e| e.into_inner());
    let Some(st) = guard.get_mut(&key) else {
        return false;
    };
    if let Some(until) = st.lan_unhealthy_until {
        if Instant::now() < until {
            return true;
        }
        // Cooldown expired -> allow one LAN probe again.
        st.lan_unhealthy_until = None;
    }
    false
}

fn should_skip_lan_fast_path_with_creds(entity_id: &str, creds: &TuyaCredentials) -> bool {
    if creds.access_id.trim().is_empty() || creds.access_secret.trim().is_empty() {
        // LAN-only configuration (no Cloud credentials): NEVER skip Local LAN!
        return false;
    }
    should_skip_lan_fast_path(entity_id)
}

fn current_command_epoch(entity_id: &str) -> u64 {
    let key = cache_key_for_entity(entity_id);
    TUYA_RUNTIME_STATE
        .lock()
        .unwrap_or_else(|e| e.into_inner())
        .get(&key)
        .map(|s| s.cmd_epoch)
        .unwrap_or(0)
}

fn begin_tuya_command(entity_id: &str) -> u64 {
    let key = cache_key_for_entity(entity_id);
    let mut guard = TUYA_RUNTIME_STATE.lock().unwrap_or_else(|e| e.into_inner());
    let st = guard.entry(key).or_default();
    st.cmd_epoch = st.cmd_epoch.saturating_add(1);
    st.cmd_epoch
}

fn finish_tuya_command(entity_id: &str, mode: &str, switch_on: bool) {
    let key = cache_key_for_entity(entity_id);
    let mut guard = TUYA_RUNTIME_STATE.lock().unwrap_or_else(|e| e.into_inner());
    let st = guard.entry(key).or_default();
    st.cmd_epoch = st.cmd_epoch.saturating_add(1);
    st.last_cmd_at = Some(Instant::now());
    st.last_cmd_mode = mode.to_string();
    st.last_cmd_switch = Some(switch_on);
}

fn confirm_live_switch_state(entity_id: &str, switch_on: bool) {
    let key = cache_key_for_entity(entity_id);
    let mut guard = TUYA_RUNTIME_STATE.lock().unwrap_or_else(|e| e.into_inner());
    if let Some(st) = guard.get_mut(&key) {
        if st.last_cmd_switch == Some(switch_on) {
            st.last_cmd_switch = None;
        }
    }
}

/// Returns `true` when `entity_id` is still inside the post-start propagation grace window.
pub fn is_within_start_grace_period(entity_id: &str) -> bool {
    let key = cache_key_for_entity(entity_id);
    let guard = TUYA_RUNTIME_STATE.lock().unwrap_or_else(|e| e.into_inner());
    let Some(st) = guard.get(&key) else {
        return false;
    };
    if st.last_cmd_switch != Some(true) {
        return false;
    }
    let Some(cmd_at) = st.last_cmd_at else {
        return false;
    };
    let grace_secs = if st.last_cmd_mode == "cloud" {
        TUYA_CLOUD_START_GRACE_SECS
    } else {
        TUYA_LAN_START_GRACE_SECS
    };
    cmd_at.elapsed() < Duration::from_secs(grace_secs)
}

fn record_poll_online(entity_id: &str) {
    let key = cache_key_for_entity(entity_id);
    {
        let mut guard = TUYA_RUNTIME_STATE.lock().unwrap_or_else(|e| e.into_inner());
        let st = guard.entry(key.clone()).or_default();
        st.offline_failures = 0;
    }
    {
        let mut log_guard = LAST_TUYA_LOG_STATE.lock().unwrap_or_else(|e| e.into_inner());
        let was_offline = log_guard.get(entity_id).map(String::as_str) == Some("offline")
            || log_guard.get(&key).map(String::as_str) == Some("offline");
        if log_guard.get(entity_id).map(String::as_str) == Some("offline") {
            log_guard.remove(entity_id);
        }
        if log_guard.get(&key).map(String::as_str) == Some("offline") {
            log_guard.remove(&key);
        }
        if was_offline {
            debug_manager::log_stdout(&format!(
                "[Tuya Online] {entity_id} recovered -> ONLINE"
            ));
        }
    }
}

/// Triggers a deduplicated non-blocking background status refresh for `entity_id`
/// (used to recover stale cached OFFLINE entries without blocking HTTP handlers).
pub fn trigger_background_refresh(entity_id: &str) {
    let key = cache_key_for_entity(entity_id);
    if key.is_empty() {
        return;
    }
    let handle = tokio::runtime::Handle::try_current()
        .ok()
        .or_else(|| RUNTIME_HANDLE.get().cloned());
    let Some(rt) = handle else {
        return;
    };
    {
        let mut guard = REFRESH_IN_FLIGHT.lock().unwrap_or_else(|e| e.into_inner());
        if !guard.insert(key.clone()) {
            return;
        }
    }
    let eid = entity_id.to_string();
    rt.spawn(async move {
        struct RefreshGuard(String);
        impl Drop for RefreshGuard {
            fn drop(&mut self) {
                REFRESH_IN_FLIGHT
                    .lock()
                    .unwrap_or_else(|e| e.into_inner())
                    .remove(&self.0);
            }
        }
        let _guard = RefreshGuard(key);
        let _ = get_dryer_status(&eid).await;
    });
}

/// Triggers deduplicated background refreshes for cold-cache dryers in parallel and waits
/// at most `max_wait` total (shared across all keys) so `GET /` stays well under Flutter's 5s timeout
/// without issuing duplicate concurrent polls against the same `device_lan_mutex`.
pub async fn warm_uncached_dryers_parallel(lookup_keys: &[String], max_wait: Duration) {
    if lookup_keys.is_empty() {
        return;
    }
    let mut pending: Vec<String> = Vec::new();
    for k in lookup_keys {
        let trimmed = k.trim();
        if trimmed.is_empty() || get_cached_dryer_snapshot(trimmed).is_some() {
            continue;
        }
        if !pending.iter().any(|p| p == trimmed) {
            trigger_background_refresh(trimmed);
            pending.push(trimmed.to_string());
        }
    }
    if pending.is_empty() || max_wait.is_zero() {
        return;
    }
    let deadline = tokio::time::Instant::now() + max_wait;
    while tokio::time::Instant::now() < deadline {
        if pending
            .iter()
            .all(|k| get_cached_dryer_snapshot(k).is_some())
        {
            break;
        }
        let rem = deadline.saturating_duration_since(tokio::time::Instant::now());
        tokio::time::sleep(rem.min(Duration::from_millis(35))).await;
    }
}

/// Spawns `scan_and_update_local_ips()` asynchronously with an overlap guard and 12s ceiling
/// so periodic LAN discovery NEVER blocks the 5-second dryer status polling loop.
fn spawn_lan_scan_nonblocking() {
    let handle = tokio::runtime::Handle::try_current()
        .ok()
        .or_else(|| RUNTIME_HANDLE.get().cloned());
    let Some(rt) = handle else {
        return;
    };
    if LAN_SCAN_IN_FLIGHT
        .compare_exchange(false, true, Ordering::SeqCst, Ordering::SeqCst)
        .is_err()
    {
        return;
    }
    rt.spawn(async {
        struct ScanGuard;
        impl Drop for ScanGuard {
            fn drop(&mut self) {
                LAN_SCAN_IN_FLIGHT.store(false, Ordering::SeqCst);
            }
        }
        let _guard = ScanGuard;
        if tokio::time::timeout(Duration::from_secs(25), scan_and_update_local_ips())
            .await
            .is_err()
        {
            debug_manager::log_stdout(
                "[Tuya LAN] Background LAN IP scan reached 25s time budget; continuing with Cloud/existing IPs.",
            );
        }
    });
}

fn shared_http_client() -> Result<&'static reqwest::Client, String> {
    static CLIENT: OnceLock<reqwest::Client> = OnceLock::new();
    if let Some(c) = CLIENT.get() {
        return Ok(c);
    }
    let built = reqwest::Client::builder()
        .timeout(Duration::from_secs(5))
        .pool_idle_timeout(Duration::from_secs(15))
        .tcp_keepalive(Duration::from_secs(15))
        .build()
        .map_err(|e| format!("HTTP client error: {e}"))?;
    let _ = CLIENT.set(built);
    Ok(CLIENT.get().expect("Tuya HTTP client initialized"))
}

fn normalize_entity_key(name: &str) -> String {
    name.to_lowercase().replace('_', " ").trim().to_string()
}

/// Checks if `ip` is a valid local private/loopback IPv4 address matching `_is_private_ip`.
pub fn is_private_ip(ip: &str) -> bool {
    let trimmed = ip.trim();
    if trimmed.is_empty() {
        return false;
    }
    if let Ok(IpAddr::V4(v4)) = trimmed.parse::<IpAddr>() {
        return v4.is_private() || v4.is_loopback();
    }
    false
}

fn infer_switch_code_from_value(item: &Value) -> String {
    if let Some(arr) = item.get("status").and_then(Value::as_array) {
        let codes: Vec<&str> = arr
            .iter()
            .filter_map(|e| e.get("code").and_then(Value::as_str))
            .collect();
        for c in ["switch_1", "switch", "gas_sensor_state"] {
            if codes.contains(&c) {
                return c.to_string();
            }
        }
    }
    String::new()
}

fn parse_version_string(val: Option<&Value>) -> String {
    match val {
        Some(Value::String(s)) if !s.trim().is_empty() => s.trim().to_string(),
        Some(Value::Number(n)) => n.to_string(),
        _ => "3.4".to_string(),
    }
}

/// Loads Tuya credentials from `config.json`, falling back to `devices.json`.
pub fn load_tuya_credentials() -> TuyaCredentials {
    let cfg = lg_manager::load_lg_config();
    let mut access_id = cfg
        .get("tuya_access_id")
        .and_then(Value::as_str)
        .unwrap_or("")
        .trim()
        .to_string();
    let mut access_secret = cfg
        .get("tuya_access_secret")
        .and_then(Value::as_str)
        .unwrap_or("")
        .trim()
        .to_string();
    let mut app_uid = cfg
        .get("tuya_app_uid")
        .and_then(Value::as_str)
        .unwrap_or("")
        .trim()
        .to_string();
    let mut endpoint = cfg
        .get("tuya_endpoint")
        .and_then(Value::as_str)
        .map(str::trim)
        .filter(|s| !s.is_empty())
        .unwrap_or("")
        .to_string();

    if access_id.is_empty()
        || access_secret.is_empty()
        || app_uid.is_empty()
        || endpoint.is_empty()
    {
        let path = config::devices_json_path();
        if path.exists() {
            if let Ok(raw) = std::fs::read_to_string(&path) {
                if let Ok(val) = serde_json::from_str::<Value>(&raw) {
                    if let Some(creds) = val.get("api_credentials") {
                        if access_id.is_empty() {
                            access_id = creds
                                .get("access_id")
                                .and_then(Value::as_str)
                                .unwrap_or("")
                                .trim()
                                .to_string();
                        }
                        if access_secret.is_empty() {
                            access_secret = creds
                                .get("access_secret")
                                .and_then(Value::as_str)
                                .unwrap_or("")
                                .trim()
                                .to_string();
                        }
                        if app_uid.is_empty() {
                            app_uid = creds
                                .get("app_uid")
                                .and_then(Value::as_str)
                                .unwrap_or("")
                                .trim()
                                .to_string();
                        }
                        if endpoint.is_empty() {
                            endpoint = creds
                                .get("endpoint")
                                .and_then(Value::as_str)
                                .unwrap_or("")
                                .trim()
                                .to_string();
                        }
                    }
                }
            }
        }
    }

    if endpoint.is_empty() {
        endpoint = TUYA_DEFAULT_ENDPOINT.to_string();
    }

    TuyaCredentials {
        access_id,
        access_secret,
        app_uid,
        endpoint,
    }
}

/// Loads saved Tuya devices from `%APPDATA%\SmartLaundry\smartplug_controller\devices.json`.
pub fn load_devices_list() -> Vec<TuyaDeviceRecord> {
    let path = config::devices_json_path();
    let Ok(raw) = std::fs::read_to_string(&path) else {
        return Vec::new();
    };
    let Ok(val) = serde_json::from_str::<Value>(&raw) else {
        return Vec::new();
    };
    let arr = if let Some(a) = val.as_array() {
        a
    } else if let Some(a) = val.get("devices").and_then(Value::as_array) {
        a
    } else {
        return Vec::new();
    };

    arr.iter()
        .filter_map(|item| {
            let id = item.get("id").and_then(Value::as_str)?.to_string();
            if id.is_empty() {
                return None;
            }
            let name = item
                .get("name")
                .and_then(Value::as_str)
                .unwrap_or("Pengering")
                .to_string();
            let local_key = item
                .get("local_key")
                .or_else(|| item.get("key"))
                .and_then(Value::as_str)
                .unwrap_or("")
                .to_string();
            let category = item
                .get("category")
                .and_then(Value::as_str)
                .unwrap_or("cz")
                .to_string();
            let ip = item
                .get("ip")
                .and_then(Value::as_str)
                .unwrap_or("")
                .to_string();
            let local_ip = item
                .get("local_ip")
                .and_then(Value::as_str)
                .unwrap_or("")
                .to_string();
            let version = parse_version_string(item.get("version"));
            let switch_code = item
                .get("switch_code")
                .and_then(Value::as_str)
                .filter(|s| !s.trim().is_empty())
                .map(str::to_string)
                .unwrap_or_else(|| infer_switch_code_from_value(item));
            let online = item
                .get("online")
                .and_then(Value::as_bool)
                .unwrap_or(false);
            Some(TuyaDeviceRecord {
                id,
                name,
                local_key,
                category,
                ip,
                local_ip,
                version,
                switch_code,
                online,
            })
        })
        .collect()
}

/// Returns `true` for Tuya smartplug category `"cz"` (case-insensitive) or legacy uncategorized entries.
pub fn is_cz_category(cat: &str) -> bool {
    let trimmed = cat.trim();
    trimmed.is_empty() || trimmed.eq_ignore_ascii_case("cz")
}

/// Returns all Tuya smartplugs with category `"cz"` (case-insensitive) or legacy uncategorized entries.
pub fn get_cz_devices() -> Vec<TuyaDeviceRecord> {
    load_devices_list()
        .into_iter()
        .filter(|d| is_cz_category(&d.category))
        .collect()
}

/// Saves API credentials and raw device JSON array to `devices.json` with 4-space indent.
pub fn save_tuya_devices_list(creds: &TuyaCredentials, devices: &[Value]) -> bool {
    let path = config::devices_json_path();
    if let Some(parent) = path.parent() {
        let _ = std::fs::create_dir_all(parent);
    }

    let endpoint = if creds.endpoint.trim().is_empty() {
        TUYA_DEFAULT_ENDPOINT
    } else {
        creds.endpoint.trim()
    };
    let config_data = json!({
        "api_credentials": {
            "access_id": creds.access_id,
            "access_secret": creds.access_secret,
            "app_uid": creds.app_uid,
            "endpoint": endpoint,
        },
        "devices": devices,
    });

    let mut buf = Vec::new();
    let formatter = serde_json::ser::PrettyFormatter::with_indent(b"    ");
    let mut ser = serde_json::Serializer::with_formatter(&mut buf, formatter);
    if let Err(err) = config_data.serialize(&mut ser) {
        debug_manager::log_stderr(&format!("[Tuya] Error serializing devices list: {err}"));
        return false;
    }

    if let Err(err) = std::fs::write(&path, buf) {
        debug_manager::log_stderr(&format!("[Tuya] Error saving devices list: {err}"));
        return false;
    }
    debug_manager::log_stdout(&format!(
        "[Tuya] Devices and credentials saved to {}",
        path.display()
    ));
    true
}

fn update_devices_json_lan_fields(updated_records: &[TuyaDeviceRecord]) {
    let path = config::devices_json_path();
    let creds = load_tuya_credentials();
    let by_id: HashMap<&str, &TuyaDeviceRecord> = updated_records
        .iter()
        .map(|d| (d.id.as_str(), d))
        .collect();

    if let Ok(raw) = std::fs::read_to_string(&path) {
        if let Ok(mut root) = serde_json::from_str::<Value>(&raw) {
            if let Some(arr) = root.get_mut("devices").and_then(Value::as_array_mut) {
                for item in arr.iter_mut() {
                    if let Some(id) = item.get("id").and_then(Value::as_str).map(str::to_string) {
                        if let Some(rec) = by_id.get(id.as_str()) {
                            if let Some(obj) = item.as_object_mut() {
                                if !rec.local_ip.is_empty() {
                                    obj.insert(
                                        "local_ip".to_string(),
                                        Value::String(rec.local_ip.clone()),
                                    );
                                }
                                if !rec.version.is_empty() {
                                    obj.insert(
                                        "version".to_string(),
                                        Value::String(rec.version.clone()),
                                    );
                                }
                            }
                        }
                    }
                }
                let _ = save_tuya_devices_list(&creds, arr);
                return;
            }
        }
    }

    let raw_vals: Vec<Value> = updated_records
        .iter()
        .filter_map(|r| serde_json::to_value(r).ok())
        .collect();
    save_tuya_devices_list(&creds, &raw_vals);
}

/// Resolves a Tuya device record matching `entity_id` using immutable `external_id` bindings first,
/// falling back to normalized device name only for legacy unbound rows or unregistered devices.
pub fn resolve_tuya_device_with_bindings(
    entity_id: &str,
    devices: &[TuyaDeviceRecord],
    bindings: &[database::MachineRecord],
) -> Option<TuyaDeviceRecord> {
    let trimmed = entity_id.trim();
    if trimmed.is_empty() {
        return None;
    }
    // 1. Direct match by immutable Tuya device ID.
    if let Some(dev) = devices.iter().find(|d| !d.id.is_empty() && d.id == trimmed) {
        return Some(dev.clone());
    }
    let normalized_ent = normalize_entity_key(trimmed);
    if normalized_ent.is_empty() {
        return None;
    }

    // 2. Match via active DB `machines` binding using strict 2-pass priority:
    //    Pass A: canonical `m.name` across ALL active rows (prevents swapped/renamed `url` hijacking!)
    //    Pass B: `m.url` fallback ONLY if no row matched by `m.name`.
    let matched_binding = bindings
        .iter()
        .find(|m| normalize_entity_key(&m.name) == normalized_ent)
        .or_else(|| {
            bindings.iter().find(|m| {
                m.url != "-"
                    && !m.url.trim().is_empty()
                    && normalize_entity_key(&m.url) == normalized_ent
            })
        });

    if let Some(m) = matched_binding {
        let ext_id = m.external_id.as_deref().map(str::trim).unwrap_or("");
        if m.provider.eq_ignore_ascii_case("lg_thinq") {
            return None;
        }
        if m.provider.eq_ignore_ascii_case("tuya") && !ext_id.is_empty() {
            return devices.iter().find(|d| d.id == ext_id).cloned();
        }
        if is_explicit_manual_machine(&m.provider, &m.url, m.external_id.as_deref()) {
            return None;
        }
        let norm_url = normalize_entity_key(&m.url);
        if m.url != "-" && !norm_url.is_empty() {
            if let Some(dev) = devices.iter().find(|d| normalize_entity_key(&d.name) == norm_url) {
                return Some(dev.clone());
            }
        }
        let norm_name = normalize_entity_key(&m.name);
        if !norm_name.is_empty() {
            if let Some(dev) = devices.iter().find(|d| normalize_entity_key(&d.name) == norm_name) {
                return Some(dev.clone());
            }
        }
        return None;
    }

    // 3. Fallback (only for unregistered entities not in DB `machines`): match by normalized device name.
    devices
        .iter()
        .find(|dev| normalize_entity_key(&dev.name) == normalized_ent)
        .cloned()
}

/// Resolves a Tuya smartplug (`category == "cz"` or legacy uncategorized) matching `entity_id`
/// (immutable `external_id` first, then strict 2-pass DB binding, then unregistered fallback).
pub fn resolve_tuya_device(entity_id: &str) -> Option<TuyaDeviceRecord> {
    let devices: Vec<TuyaDeviceRecord> = load_devices_list()
        .into_iter()
        .filter(|d| is_cz_category(&d.category))
        .collect();
    if devices.is_empty() {
        return None;
    }
    let bindings = load_machine_bindings_cached();
    resolve_tuya_device_with_bindings(entity_id, &devices, &bindings)
}

/// Computes Tuya OpenAPI v2.0 HMAC-SHA256 signature.
pub fn compute_tuya_sign(
    client_id: &str,
    secret: &str,
    access_token: &str,
    timestamp_ms: &str,
    method: &str,
    body: &str,
    path_and_query: &str,
) -> String {
    let mut sha = Sha256::new();
    sha.update(body.as_bytes());
    let content_hash = hex::encode(sha.finalize());

    let string_to_sign = format!("{}\n{}\n\n{}", method.to_uppercase(), content_hash, path_and_query);
    let payload = format!("{client_id}{access_token}{timestamp_ms}{string_to_sign}");

    let mut mac = <HmacSha256 as Mac>::new_from_slice(secret.as_bytes())
        .expect("HMAC accepts arbitrary key length");
    mac.update(payload.as_bytes());
    hex::encode(mac.finalize().into_bytes()).to_uppercase()
}

async fn fetch_tuya_access_token(
    client: &reqwest::Client,
    endpoint: &str,
    access_id: &str,
    access_secret: &str,
) -> Result<String, String> {
    let cache_key = format!("{}|{}", endpoint.trim_end_matches('/'), access_id);
    {
        let guard = TOKEN_CACHE.lock().await;
        if let Some((tok, fetched_at)) = guard.get(&cache_key) {
            if fetched_at.elapsed() < Duration::from_secs(6300) {
                return Ok(tok.clone());
            }
        }
    }

    let path = "/v1.0/token?grant_type=1";
    let url = format!("{}{}", endpoint.trim_end_matches('/'), path);
    let mut last_err = String::new();
    let mut resp_opt = None;
    for attempt in 0..2 {
        let t = Local::now().timestamp_millis().to_string();
        let sign = compute_tuya_sign(access_id, access_secret, "", &t, "GET", "", path);
        match client
            .get(&url)
            .header("client_id", access_id)
            .header("sign", sign)
            .header("t", &t)
            .header("sign_method", "HMAC-SHA256")
            .send()
            .await
        {
            Ok(r) => {
                resp_opt = Some(r);
                break;
            }
            Err(e) => {
                last_err = format!("Gagal menghubungi Tuya Cloud: {e}");
                if attempt == 0 {
                    tokio::time::sleep(Duration::from_millis(250)).await;
                }
            }
        }
    }
    let resp = resp_opt.ok_or(last_err)?;

    let body: Value = resp
        .json()
        .await
        .map_err(|e| format!("Respon token Tuya tidak valid: {e}"))?;

    if body.get("success").and_then(Value::as_bool) != Some(true) {
        let code = body.get("code").and_then(Value::as_i64).unwrap_or(0);
        let msg = body
            .get("msg")
            .and_then(Value::as_str)
            .unwrap_or("Kredensial Tuya ditolak");
        return Err(if code != 0 {
            format!("Tuya Auth Error (code {code}): {msg}")
        } else {
            format!("Tuya Auth Error: {msg}")
        });
    }

    let tok = body
        .get("result")
        .and_then(|r| r.get("access_token"))
        .and_then(Value::as_str)
        .map(str::to_string)
        .ok_or_else(|| "Access token tidak ditemukan di respon Tuya.".to_string())?;

    let mut guard = TOKEN_CACHE.lock().await;
    guard.insert(cache_key, (tok.clone(), Instant::now()));
    Ok(tok)
}

async fn invalidate_tuya_token_cache(endpoint: &str, access_id: &str) {
    let cache_key = format!("{}|{}", endpoint.trim_end_matches('/'), access_id);
    let mut guard = TOKEN_CACHE.lock().await;
    guard.remove(&cache_key);
}

/// Clears all cached Tuya Cloud access tokens and resets Cloud quota/endpoint state
/// (called after credential/endpoint updates so a new/extended account works immediately).
pub async fn invalidate_all_token_cache() {
    let mut guard = TOKEN_CACHE.lock().await;
    guard.clear();
    drop(guard);
    clear_cloud_quota_backoff();
    CLOUD_LAST_POLL_AT
        .lock()
        .unwrap_or_else(|e| e.into_inner())
        .clear();
    IOT03_CMD_SUPPORTED.store(true, Ordering::Relaxed);
    LEGACY_STATUS_SUPPORTED.store(true, Ordering::Relaxed);
}

async fn tuya_cloud_request(
    client: &reqwest::Client,
    creds: &TuyaCredentials,
    token: &str,
    method: &str,
    path_and_query: &str,
    body_json: Option<&Value>,
) -> Result<Value, String> {
    let body_str = body_json
        .map(|v| serde_json::to_string(v).unwrap_or_default())
        .unwrap_or_default();
    let endpoint = if creds.endpoint.trim().is_empty() {
        TUYA_DEFAULT_ENDPOINT
    } else {
        creds.endpoint.trim().trim_end_matches('/')
    };
    let access_id = creds.access_id.trim();
    let access_secret = creds.access_secret.trim();

    for attempt in 0..2 {
        let active_tok = if attempt == 0 {
            token.to_string()
        } else {
            invalidate_tuya_token_cache(endpoint, access_id).await;
            fetch_tuya_access_token(client, endpoint, access_id, access_secret).await?
        };
        let t = Local::now().timestamp_millis().to_string();
        let sign = compute_tuya_sign(
            access_id,
            access_secret,
            &active_tok,
            &t,
            method,
            &body_str,
            path_and_query,
        );
        let url = format!("{endpoint}{path_and_query}");
        let mut req = match method.to_uppercase().as_str() {
            "POST" => client.post(&url),
            _ => client.get(&url),
        };
        req = req
            .header("client_id", access_id)
            .header("access_token", &active_tok)
            .header("sign", sign.clone())
            .header("t", &t)
            .header("sign_method", "HMAC-SHA256");

        if !body_str.is_empty() {
            req = req
                .header("Content-Type", "application/json")
                .body(body_str.clone());
        }

        let resp = match req.send().await {
            Ok(r) => r,
            Err(first_err) => {
                // Only retry idempotent GET requests on transport glitches; NEVER blindly retry
                // POST /commands or we risk sending duplicate physical ON/OFF commands!
                if !method.eq_ignore_ascii_case("GET") {
                    return Err(format!(
                        "Request Tuya Cloud {method} gagal (tidak diulang otomatis): {first_err}"
                    ));
                }
                tokio::time::sleep(Duration::from_millis(250)).await;
                let retry_req = client
                    .get(&url)
                    .header("client_id", access_id)
                    .header("access_token", &active_tok)
                    .header("sign", sign)
                    .header("t", &t)
                    .header("sign_method", "HMAC-SHA256");
                retry_req
                    .send()
                    .await
                    .map_err(|_| format!("Request Tuya Cloud gagal: {first_err}"))?
            }
        };
        let val: Value = resp
            .json()
            .await
            .map_err(|e| format!("Respon Tuya Cloud tidak valid: {e}"))?;

        let code = val.get("code").and_then(Value::as_i64).unwrap_or(0);
        if attempt == 0 && (code == 1010 || code == 1011) {
            continue;
        }
        return Ok(val);
    }

    Err("Tuya Cloud request gagal setelah refresh token".to_string())
}

/// Syncs Tuya devices via `/v1.0/iot-03/users/{uid}/devices` (with `/v1.0/users/{uid}/devices` fallback)
/// and persists to both `devices.json` and `config.json`.
pub async fn sync_tuya_keys(
    access_id: &str,
    access_secret: &str,
    app_uid: &str,
    endpoint: Option<&str>,
) -> TuyaSyncResult {
    let ep = endpoint
        .map(str::trim)
        .filter(|s| !s.is_empty())
        .unwrap_or(TUYA_DEFAULT_ENDPOINT);

    let creds = TuyaCredentials {
        access_id: access_id.trim().to_string(),
        access_secret: access_secret.trim().to_string(),
        app_uid: app_uid.trim().to_string(),
        endpoint: ep.to_string(),
    };

    debug_manager::log_stdout(&format!("[Tuya] Connecting to Tuya Cloud API ({ep})..."));
    let client = match shared_http_client() {
        Ok(c) => c,
        Err(e) => {
            return TuyaSyncResult {
                success: false,
                devices: Vec::new(),
                error: Some(e),
            }
        }
    };

    let token = match fetch_tuya_access_token(
        client,
        &creds.endpoint,
        &creds.access_id,
        &creds.access_secret,
    )
    .await
    {
        Ok(t) => t,
        Err(e) => {
            return TuyaSyncResult {
                success: false,
                devices: Vec::new(),
                error: Some(e),
            }
        }
    };

    let primary_path = format!("/v1.0/iot-03/users/{}/devices", creds.app_uid);
    let fallback_path = format!("/v1.0/users/{}/devices", creds.app_uid);

    let mut res = tuya_cloud_request(client, &creds, &token, "GET", &primary_path, None).await;
    let primary_ok = res
        .as_ref()
        .ok()
        .and_then(|v| v.get("success").and_then(Value::as_bool))
        == Some(true);
    if !primary_ok {
        if let Ok(fb) = tuya_cloud_request(client, &creds, &token, "GET", &fallback_path, None).await
        {
            if fb.get("success").and_then(Value::as_bool) == Some(true) || res.is_err() {
                res = Ok(fb);
            }
        }
    }

    let body = match res {
        Ok(v) => v,
        Err(e) => {
            return TuyaSyncResult {
                success: false,
                devices: Vec::new(),
                error: Some(e),
            }
        }
    };

    if body.get("success").and_then(Value::as_bool) != Some(true) {
        let msg = body
            .get("msg")
            .and_then(Value::as_str)
            .unwrap_or("Unknown error")
            .to_string();
        return TuyaSyncResult {
            success: false,
            devices: Vec::new(),
            error: Some(msg),
        };
    }

    let existing_map: HashMap<String, TuyaDeviceRecord> = load_devices_list()
        .into_iter()
        .map(|d| (d.id.clone(), d))
        .collect();

    let mut raw_records = Vec::new();
    let mut devices = Vec::new();
    let mut seeded_online_statuses: Vec<(String, TuyaDryerStatus)> = Vec::new();
    if let Some(arr) = body.get("result").and_then(Value::as_array) {
        for item in arr {
            let Some(id) = item.get("id").and_then(Value::as_str).map(str::to_string) else {
                continue;
            };
            if id.is_empty() {
                continue;
            }
            let prev = existing_map.get(&id);
            let cloud_ip = item
                .get("ip")
                .and_then(Value::as_str)
                .unwrap_or("")
                .to_string();
            let local_ip = item
                .get("local_ip")
                .and_then(Value::as_str)
                .filter(|s| is_private_ip(s))
                .map(str::to_string)
                .or_else(|| is_private_ip(&cloud_ip).then(|| cloud_ip.clone()))
                .or_else(|| prev.and_then(|p| (!p.local_ip.is_empty()).then(|| p.local_ip.clone())))
                .unwrap_or_default();
            let version = item
                .get("version")
                .map(|v| parse_version_string(Some(v)))
                .or_else(|| prev.map(|p| p.version.clone()).filter(|s| !s.is_empty()))
                .unwrap_or_else(|| "3.4".to_string());
            let switch_code = infer_switch_code_from_value(item);
            let online = item
                .get("online")
                .and_then(Value::as_bool)
                .unwrap_or(false);
            let category = item
                .get("category")
                .and_then(Value::as_str)
                .unwrap_or("cz")
                .to_string();

            if online && is_cz_category(&category) {
                let (sw, cd, pwr, volt) = item
                    .get("status")
                    .and_then(Value::as_array)
                    .map(|st_arr| parse_cloud_status_array(st_arr))
                    .unwrap_or((false, 0, 0.0, 0.0));
                seeded_online_statuses.push((
                    id.clone(),
                    TuyaDryerStatus {
                        success: true,
                        online: true,
                        switch: sw,
                        countdown: cd,
                        power: pwr,
                        voltage: volt,
                        mode: "cloud".to_string(),
                        error: None,
                    },
                ));
            }

            let mut enriched = item.clone();
            if let Some(obj) = enriched.as_object_mut() {
                if !local_ip.is_empty() {
                    obj.insert("local_ip".into(), Value::String(local_ip.clone()));
                }
                obj.insert("version".into(), Value::String(version.clone()));
                if !switch_code.is_empty() {
                    obj.insert("switch_code".into(), Value::String(switch_code.clone()));
                }
            }
            raw_records.push(enriched);

            devices.push(TuyaDeviceRecord {
                id,
                name: item
                    .get("name")
                    .and_then(Value::as_str)
                    .unwrap_or("Smartplug")
                    .to_string(),
                local_key: item
                    .get("local_key")
                    .and_then(Value::as_str)
                    .unwrap_or("")
                    .to_string(),
                category,
                ip: cloud_ip,
                local_ip,
                version,
                switch_code,
                online,
            });
        }
    }

    save_tuya_devices_list(&creds, &raw_records);

    let mut cfg = lg_manager::load_lg_config();
    if let Some(obj) = cfg.as_object_mut() {
        obj.insert("tuya_access_id".into(), Value::String(creds.access_id));
        obj.insert(
            "tuya_access_secret".into(),
            Value::String(creds.access_secret),
        );
        obj.insert("tuya_app_uid".into(), Value::String(creds.app_uid));
        obj.insert("tuya_endpoint".into(), Value::String(creds.endpoint));
    }
    lg_manager::save_lg_config(&cfg);

    auto_register_cz_devices();
    invalidate_machine_binding_cache();
    clear_cloud_quota_backoff();
    CLOUD_LAST_POLL_AT
        .lock()
        .unwrap_or_else(|e| e.into_inner())
        .clear();
    IOT03_CMD_SUPPORTED.store(true, Ordering::Relaxed);
    LEGACY_STATUS_SUPPORTED.store(true, Ordering::Relaxed);

    // Seed TUYA_STATE_CACHE immediately for devices reported online by Tuya Cloud so
    // `/api/connectivity` turns green right after Sync Keys without waiting for the next poll tick.
    for (dev_id, stat) in seeded_online_statuses {
        record_poll_online(&dev_id);
        cache_dryer_status(&dev_id, stat);
    }

    spawn_lan_scan_nonblocking();

    let cz_devs: Vec<TuyaDeviceRecord> = devices
        .into_iter()
        .filter(|d| is_cz_category(&d.category))
        .collect();
    TuyaSyncResult {
        success: true,
        devices: cz_devs,
        error: None,
    }
}

async fn get_switch_code_cloud(
    client: &reqwest::Client,
    creds: &TuyaCredentials,
    token: &str,
    dev: &TuyaDeviceRecord,
) -> String {
    if !dev.switch_code.trim().is_empty() {
        return dev.switch_code.trim().to_string();
    }
    if let Some(cached) = SWITCH_CODE_CACHE
        .lock()
        .unwrap_or_else(|e| e.into_inner())
        .get(&dev.id)
        .cloned()
    {
        return cached;
    }

    for path in [
        format!("/v1.0/devices/{}", dev.id),
        format!("/v1.0/iot-03/devices/{}/status", dev.id),
    ] {
        if let Ok(Ok(res)) = tokio::time::timeout(
            Duration::from_millis(2500),
            tuya_cloud_request(client, creds, token, "GET", &path, None),
        )
        .await
        {
            if res.get("success").and_then(Value::as_bool) == Some(true) {
                let status_list = res
                    .get("result")
                    .and_then(|r| r.get("status").and_then(Value::as_array).or_else(|| r.as_array()));
                if let Some(status_list) = status_list {
                    let codes: Vec<&str> = status_list
                        .iter()
                        .filter_map(|s| s.get("code").and_then(Value::as_str))
                        .collect();
                    for c in ["switch_1", "switch", "gas_sensor_state"] {
                        if codes.contains(&c) {
                            let code = c.to_string();
                            SWITCH_CODE_CACHE
                                .lock()
                                .unwrap_or_else(|e| e.into_inner())
                                .insert(dev.id.clone(), code.clone());
                            return code;
                        }
                    }
                }
            }
        }
    }
    SWITCH_CODE_CACHE
        .lock()
        .unwrap_or_else(|e| e.into_inner())
        .insert(dev.id.clone(), "switch_1".to_string());
    "switch_1".to_string()
}

/// Returns the expected Tuya Cloud DP switch code in 0ms without any blocking Cloud GET RTT:
/// checks `dev.switch_code` -> `SWITCH_CODE_CACHE` -> `"switch_1"`.
fn fast_switch_code_for_device(dev: &TuyaDeviceRecord) -> String {
    if !dev.switch_code.trim().is_empty() {
        return dev.switch_code.trim().to_string();
    }
    if let Some(cached) = SWITCH_CODE_CACHE
        .lock()
        .unwrap_or_else(|e| e.into_inner())
        .get(&dev.id)
        .cloned()
    {
        return cached;
    }
    "switch_1".to_string()
}

fn is_cloud_dp_code_error(res: &Value) -> bool {
    if res.get("success").and_then(Value::as_bool) == Some(true) {
        return false;
    }
    let code = res.get("code").and_then(Value::as_i64).unwrap_or(0);
    let msg_low = res
        .get("msg")
        .and_then(Value::as_str)
        .unwrap_or("")
        .to_lowercase();
    code == 2008
        || code == 2009
        || msg_low.contains("command or value not support")
        || msg_low.contains("invalid command")
        || msg_low.contains("not support this command")
        || msg_low.contains("function not exist")
        || msg_low.contains("dp not exist")
}

// =========================================================================
// Shared AES / HMAC Crypto Helpers (v3.3 + v3.4 + v3.5)
// =========================================================================

fn pkcs7_pad(data: &[u8]) -> Vec<u8> {
    let pad = 16 - (data.len() % 16);
    let mut out = data.to_vec();
    out.extend(std::iter::repeat_n(pad as u8, pad));
    out
}

fn pkcs7_unpad(data: &[u8]) -> &[u8] {
    if let Some(&last) = data.last() {
        let pad = last as usize;
        if pad > 0 && pad <= 16 && pad <= data.len() {
            if data[data.len() - pad..].iter().all(|&b| b as usize == pad) {
                return &data[..data.len() - pad];
            }
        }
    }
    data
}

fn aes_ecb_encrypt(key: &[u8], plaintext: &[u8]) -> Result<Vec<u8>, String> {
    if key.len() != 16 {
        return Err("Local key Tuya harus 16 byte".to_string());
    }
    let cipher = Aes128::new(GenericArray::from_slice(key));
    let padded = pkcs7_pad(plaintext);
    let mut out = Vec::with_capacity(padded.len());
    for chunk in padded.chunks_exact(16) {
        let mut block = GenericArray::clone_from_slice(chunk);
        cipher.encrypt_block(&mut block);
        out.extend_from_slice(&block);
    }
    Ok(out)
}

fn aes_ecb_encrypt_raw_block(key: &[u8; 16], block_bytes: &[u8; 16]) -> [u8; 16] {
    let cipher = Aes128::new(GenericArray::from_slice(key));
    let mut block = GenericArray::clone_from_slice(block_bytes);
    cipher.encrypt_block(&mut block);
    let mut out = [0u8; 16];
    out.copy_from_slice(&block);
    out
}

fn aes_ecb_decrypt(key: &[u8], ciphertext: &[u8]) -> Result<Vec<u8>, String> {
    if key.len() != 16 || ciphertext.len() % 16 != 0 {
        return Err("Ciphertext Tuya tidak valid".to_string());
    }
    let cipher = Aes128::new(GenericArray::from_slice(key));
    let mut out = Vec::with_capacity(ciphertext.len());
    for chunk in ciphertext.chunks_exact(16) {
        let mut block = GenericArray::clone_from_slice(chunk);
        cipher.decrypt_block(&mut block);
        out.extend_from_slice(&block);
    }
    Ok(pkcs7_unpad(&out).to_vec())
}

fn compute_packet_hmac(key: &[u8], data: &[u8]) -> [u8; 32] {
    let mut mac =
        <HmacSha256 as Mac>::new_from_slice(key).expect("HMAC key accepts arbitrary length");
    mac.update(data);
    let bytes = mac.finalize().into_bytes();
    let mut out = [0u8; 32];
    out.copy_from_slice(&bytes);
    out
}

/// Computes lowercase RFC 1321 MD5 hex digest for Tuya v3.1 control signatures.
pub fn md5_hex(input: &[u8]) -> String {
    const S: [u32; 64] = [
        7, 12, 17, 22, 7, 12, 17, 22, 7, 12, 17, 22, 7, 12, 17, 22,
        5, 9, 14, 20, 5, 9, 14, 20, 5, 9, 14, 20, 5, 9, 14, 20,
        4, 11, 16, 23, 4, 11, 16, 23, 4, 11, 16, 23, 4, 11, 16, 23,
        6, 10, 15, 21, 6, 10, 15, 21, 6, 10, 15, 21, 6, 10, 15, 21,
    ];
    const K: [u32; 64] = [
        0xd76aa478, 0xe8c7b756, 0x242070db, 0xc1bdceee, 0xf57c0faf, 0x4787c62a, 0xa8304613,
        0xfd469501, 0x698098d8, 0x8b44f7af, 0xffff5bb1, 0x895cd7be, 0x6b901122, 0xfd987193,
        0xa679438e, 0x49b40821, 0xf61e2562, 0xc040b340, 0x265e5a51, 0xe9b6c7aa, 0xd62f105d,
        0x02441453, 0xd8a1e681, 0xe7d3fbc8, 0x21e1cde6, 0xc33707d6, 0xf4d50d87, 0x455a14ed,
        0xa9e3e905, 0xfcefa3f8, 0x676f02d9, 0x8d2a4c8a, 0xfffa3942, 0x8771f681, 0x6d9d6122,
        0xfde5380c, 0xa4beea44, 0x4bdecfa9, 0xf6bb4b60, 0xbebfbc70, 0x289b7ec6, 0xeaa127fa,
        0xd4ef3085, 0x04881d05, 0xd9d4d039, 0xe6db99e5, 0x1fa27cf8, 0xc4ac5665, 0xf4292244,
        0x432aff97, 0xab9423a7, 0xfc93a039, 0x655b59c3, 0x8f0ccc92, 0xffeff47d, 0x85845dd1,
        0x6fa87e4f, 0xfe2ce6e0, 0xa3014314, 0x4e0811a1, 0xf7537e82, 0xbd3af235, 0x2ad7d2bb,
        0xeb86d391,
    ];

    let mut msg = input.to_vec();
    let bit_len = (input.len() as u64).wrapping_mul(8);
    msg.push(0x80);
    while (msg.len() % 64) != 56 {
        msg.push(0);
    }
    msg.extend_from_slice(&bit_len.to_le_bytes());

    let mut a0: u32 = 0x67452301;
    let mut b0: u32 = 0xefcdab89;
    let mut c0: u32 = 0x98badcfe;
    let mut d0: u32 = 0x10325476;

    for chunk in msg.chunks_exact(64) {
        let mut m = [0u32; 16];
        for (idx, word) in chunk.chunks_exact(4).enumerate() {
            m[idx] = u32::from_le_bytes(word.try_into().unwrap());
        }
        let (mut a, mut b, mut c, mut d) = (a0, b0, c0, d0);
        for i in 0..64 {
            let (f, g) = match i {
                0..=15 => ((b & c) | ((!b) & d), i),
                16..=31 => ((d & b) | ((!d) & c), (5 * i + 1) % 16),
                32..=47 => (b ^ c ^ d, (3 * i + 5) % 16),
                _ => (c ^ (b | (!d)), (7 * i) % 16),
            };
            let temp = f.wrapping_add(a).wrapping_add(K[i]).wrapping_add(m[g]);
            a = d;
            d = c;
            c = b;
            b = b.wrapping_add(temp.rotate_left(S[i]));
        }
        a0 = a0.wrapping_add(a);
        b0 = b0.wrapping_add(b);
        c0 = c0.wrapping_add(c);
        d0 = d0.wrapping_add(d);
    }

    let mut out = String::with_capacity(32);
    for w in [a0, b0, c0, d0] {
        for byte in w.to_le_bytes() {
            out.push_str(&format!("{byte:02x}"));
        }
    }
    out
}

// =========================================================================
// Tuya Local LAN Protocol v3.1 & v3.3 (AES-128-ECB + CRC32)
// =========================================================================

fn extract_55aa_frame_payload(frame: &[u8]) -> Result<(u32, &[u8]), String> {
    if frame.len() < 24 || frame[0..4] != [0x00, 0x00, 0x55, 0xAA] {
        return Err("Frame LAN Tuya tidak valid".to_string());
    }
    let length = u32::from_be_bytes(frame[12..16].try_into().unwrap()) as usize;
    let total_len = 16 + length;
    if length < 8 || total_len > frame.len() {
        return Err("Panjang frame LAN Tuya tidak lengkap".to_string());
    }
    if frame[total_len - 4..total_len] != [0x00, 0x00, 0xAA, 0x55] {
        return Err("Trailer frame LAN Tuya tidak valid".to_string());
    }
    let expected_crc = crc32fast::hash(&frame[..total_len - 8]);
    let actual_crc = u32::from_be_bytes(frame[total_len - 8..total_len - 4].try_into().unwrap());
    if expected_crc != actual_crc {
        return Err("CRC32 LAN Tuya tidak cocok".to_string());
    }
    let cmd = u32::from_be_bytes(frame[8..12].try_into().unwrap());
    let payload_slice = if total_len >= 28 {
        &frame[20..total_len - 8]
    } else {
        &frame[16..total_len - 8]
    };
    Ok((cmd, payload_slice))
}

/// Builds a Tuya v3.1 control body (`"3.1" + md5[8..24] + base64(aes_ecb(json))`).
pub fn tuya_v31_control_body(json_payload: &str, local_key: &str) -> Result<Vec<u8>, String> {
    let encrypted = aes_ecb_encrypt(local_key.as_bytes(), json_payload.as_bytes())?;
    let b64 = BASE64_STANDARD.encode(&encrypted);
    let sign_input = format!("data={b64}||lpv=3.1||{local_key}");
    let md5_digest = md5_hex(sign_input.as_bytes());
    Ok(format!("3.1{}{}", &md5_digest[8..24], b64).into_bytes())
}

/// Unpacks a Tuya v3.1 `0x000055AA` response frame (plaintext DP_QUERY JSON or `3.1...` base64+AES).
pub fn tuya_v31_unpack(frame: &[u8], key: &[u8]) -> Result<(u32, Vec<u8>), String> {
    let (cmd, mut payload_slice) = extract_55aa_frame_payload(frame)?;
    if payload_slice.is_empty() {
        return Ok((cmd, Vec::new()));
    }
    if payload_slice.starts_with(b"{") {
        return Ok((cmd, payload_slice.to_vec()));
    }
    if payload_slice.starts_with(b"3.1") && payload_slice.len() >= 19 {
        let ct = BASE64_STANDARD
            .decode(&payload_slice[19..])
            .map_err(|e| format!("Base64 LAN v3.1 gagal: {e}"))?;
        let plain = aes_ecb_decrypt(key, &ct)?;
        return Ok((cmd, plain));
    }
    if payload_slice.starts_with(b"3.3") && payload_slice.len() >= 15 {
        payload_slice = &payload_slice[15..];
    }
    let plain = aes_ecb_decrypt(key, payload_slice)?;
    Ok((cmd, plain))
}

/// Packs a Tuya v3.3 `0x000055AA` frame with CRC32 and `0x0000AA55` trailer.
pub fn tuya_v33_pack(cmd: u32, payload_bytes: &[u8], include_v33_header: bool) -> Vec<u8> {
    let mut body = Vec::new();
    if include_v33_header {
        body.extend_from_slice(b"3.3");
        body.extend_from_slice(&[0u8; 12]);
    }
    body.extend_from_slice(payload_bytes);

    let length = (body.len() + 8) as u32;
    let mut packet = Vec::with_capacity(16 + body.len() + 8);
    packet.extend_from_slice(&0x000055AAu32.to_be_bytes());
    packet.extend_from_slice(&1u32.to_be_bytes());
    packet.extend_from_slice(&cmd.to_be_bytes());
    packet.extend_from_slice(&length.to_be_bytes());
    packet.extend_from_slice(&body);

    let crc = crc32fast::hash(&packet);
    packet.extend_from_slice(&crc.to_be_bytes());
    packet.extend_from_slice(&0x0000AA55u32.to_be_bytes());
    packet
}

/// Unpacks a Tuya v3.3 `0x000055AA` response frame and verifies CRC32.
pub fn tuya_v33_unpack(frame: &[u8], key: &[u8]) -> Result<(u32, Vec<u8>), String> {
    let (cmd, mut payload_slice) = extract_55aa_frame_payload(frame)?;
    if payload_slice.starts_with(b"3.3") && payload_slice.len() >= 15 {
        payload_slice = &payload_slice[15..];
    }
    if payload_slice.is_empty() {
        return Ok((cmd, Vec::new()));
    }
    let plain = aes_ecb_decrypt(key, payload_slice)?;
    Ok((cmd, plain))
}

async fn send_tuya_lan_v31(
    ip: &str,
    local_key: &str,
    cmd: u32,
    json_payload: &str,
    is_control: bool,
) -> Result<Value, String> {
    if ip.trim().is_empty() || local_key.len() != 16 {
        return Err("IP lokal atau local_key tidak tersedia".to_string());
    }
    let body = if is_control {
        tuya_v31_control_body(json_payload, local_key)?
    } else {
        json_payload.as_bytes().to_vec()
    };
    let packet = tuya_v33_pack(cmd, &body, false);

    let addr = format!("{}:{TUYA_PORT}", ip.trim());
    let mut stream = tokio::time::timeout(
        Duration::from_millis(TUYA_LAN_CONNECT_TIMEOUT_MS),
        TcpStream::connect(&addr),
    )
    .await
    .map_err(|_| "Timeout koneksi LAN 6668".to_string())?
    .map_err(|e| format!("Koneksi LAN gagal: {e}"))?;

    tokio::time::timeout(
        Duration::from_millis(TUYA_LAN_IO_TIMEOUT_MS),
        stream.write_all(&packet),
    )
    .await
    .map_err(|_| "Timeout kirim paket LAN v3.1".to_string())?
    .map_err(|e| format!("Tulis LAN v3.1 gagal: {e}"))?;

    let mut buf = vec![0u8; 2048];
    let n = tokio::time::timeout(
        Duration::from_millis(TUYA_LAN_READ_BUDGET_MS),
        stream.read(&mut buf),
    )
    .await
    .map_err(|_| "Timeout baca respon LAN v3.1".to_string())?
    .map_err(|e| format!("Baca LAN v3.1 gagal: {e}"))?;

    if n < 24 {
        return Err("Respon LAN v3.1 terlalu pendek".to_string());
    }
    let (_, plain) = tuya_v31_unpack(&buf[..n], local_key.as_bytes())?;
    if plain.is_empty() {
        return Ok(json!({"ok": true}));
    }
    let txt = String::from_utf8_lossy(&plain);
    serde_json::from_str::<Value>(&txt).map_err(|e| format!("Parse JSON LAN v3.1 gagal: {e}"))
}

async fn send_tuya_lan_v33(
    ip: &str,
    local_key: &str,
    cmd: u32,
    json_payload: &str,
    include_header: bool,
) -> Result<Value, String> {
    if ip.trim().is_empty() || local_key.len() != 16 {
        return Err("IP lokal atau local_key tidak tersedia".to_string());
    }
    let encrypted = aes_ecb_encrypt(local_key.as_bytes(), json_payload.as_bytes())?;
    let packet = tuya_v33_pack(cmd, &encrypted, include_header);

    let addr = format!("{}:{TUYA_PORT}", ip.trim());
    let mut stream = tokio::time::timeout(
        Duration::from_millis(TUYA_LAN_CONNECT_TIMEOUT_MS),
        TcpStream::connect(&addr),
    )
    .await
    .map_err(|_| "Timeout koneksi LAN 6668".to_string())?
    .map_err(|e| format!("Koneksi LAN gagal: {e}"))?;

    tokio::time::timeout(
        Duration::from_millis(TUYA_LAN_IO_TIMEOUT_MS),
        stream.write_all(&packet),
    )
    .await
    .map_err(|_| "Timeout kirim paket LAN".to_string())?
    .map_err(|e| format!("Tulis LAN gagal: {e}"))?;

    let mut buf = vec![0u8; 2048];
    let n = tokio::time::timeout(
        Duration::from_millis(TUYA_LAN_READ_BUDGET_MS),
        stream.read(&mut buf),
    )
    .await
    .map_err(|_| "Timeout baca respon LAN".to_string())?
    .map_err(|e| format!("Baca LAN gagal: {e}"))?;

    if n < 24 {
        return Err("Respon LAN v3.3 terlalu pendek".to_string());
    }
    if let Ok((_, plain)) = tuya_v33_unpack(&buf[..n], local_key.as_bytes()) {
        if plain.is_empty() {
            return Ok(json!({"ok": true}));
        }
        let txt = String::from_utf8_lossy(&plain);
        return serde_json::from_str::<Value>(&txt)
            .map_err(|e| format!("Parse JSON LAN v3.3 gagal: {e}"));
    }

    if n < 28 {
        return Err("Respon LAN v3.3 terlalu pendek".to_string());
    }
    let mut payload_slice = &buf[20..n - 8];
    if payload_slice.starts_with(b"3.3") && payload_slice.len() > 15 {
        payload_slice = &payload_slice[15..];
    }
    if payload_slice.is_empty() {
        return Ok(json!({"ok": true}));
    }
    let plain = aes_ecb_decrypt(local_key.as_bytes(), payload_slice)?;
    let txt = String::from_utf8_lossy(&plain);
    serde_json::from_str::<Value>(&txt).map_err(|e| format!("Parse JSON LAN v3.3 gagal: {e}"))
}

// =========================================================================
// Tuya Local LAN Protocol v3.4 (3-Way Session Key Handshake + AES-ECB + HMAC-SHA256)
// =========================================================================

pub fn tuya_v34_pack(
    seqno: u32,
    cmd: u32,
    raw_payload: &[u8],
    key: &[u8; 16],
    include_v34_header: bool,
) -> Result<Vec<u8>, String> {
    let mut plain_buf = Vec::new();
    if include_v34_header {
        plain_buf.extend_from_slice(b"3.4");
        plain_buf.extend_from_slice(&[0u8; 12]);
    }
    plain_buf.extend_from_slice(raw_payload);
    let encrypted = aes_ecb_encrypt(key, &plain_buf)?;

    let length = (encrypted.len() + 36) as u32;
    let mut packet = Vec::with_capacity(16 + encrypted.len() + 36);
    packet.extend_from_slice(&0x000055AAu32.to_be_bytes());
    packet.extend_from_slice(&seqno.to_be_bytes());
    packet.extend_from_slice(&cmd.to_be_bytes());
    packet.extend_from_slice(&length.to_be_bytes());
    packet.extend_from_slice(&encrypted);

    let hmac = compute_packet_hmac(key, &packet);
    packet.extend_from_slice(&hmac);
    packet.extend_from_slice(&0x0000AA55u32.to_be_bytes());
    Ok(packet)
}

pub fn tuya_v34_unpack_frames(
    buf: &[u8],
    key: &[u8; 16],
) -> Result<Vec<(u32, u32, Vec<u8>)>, String> {
    let mut frames = Vec::new();
    let mut offset = 0usize;
    while offset + 20 <= buf.len() {
        let Some(rel_pos) = buf[offset..]
            .windows(4)
            .position(|w| w == [0x00, 0x00, 0x55, 0xAA])
        else {
            break;
        };
        let start = offset + rel_pos;
        if start + 16 > buf.len() {
            break;
        }
        let seqno = u32::from_be_bytes(buf[start + 4..start + 8].try_into().unwrap());
        let cmd = u32::from_be_bytes(buf[start + 8..start + 12].try_into().unwrap());
        let length = u32::from_be_bytes(buf[start + 12..start + 16].try_into().unwrap()) as usize;
        let total_len = 16 + length;
        if length < 40 || start + total_len > buf.len() {
            break;
        }
        let frame = &buf[start..start + total_len];
        if frame[total_len - 4..total_len] != [0x00, 0x00, 0xAA, 0x55] {
            offset = start + 4;
            continue;
        }
        let hmac_start = total_len - 36;
        let expected_hmac = compute_packet_hmac(key, &frame[..hmac_start]);
        if frame[hmac_start..total_len - 4] != expected_hmac {
            return Err("HMAC-SHA256 Tuya v3.4 tidak cocok".to_string());
        }

        let cipher_slice = &frame[20..hmac_start];
        let mut plain = if cipher_slice.is_empty() {
            Vec::new()
        } else {
            aes_ecb_decrypt(key, cipher_slice)?
        };
        if plain.starts_with(b"3.4") && plain.len() >= 15 {
            plain = plain[15..].to_vec();
        }
        frames.push((seqno, cmd, plain));
        offset = start + total_len;
    }
    Ok(frames)
}

async fn read_v34_response(
    stream: &mut TcpStream,
    key: &[u8; 16],
    target_cmds: &[u32],
) -> Result<Vec<u8>, String> {
    let mut acc = Vec::with_capacity(2048);
    let mut tmp = [0u8; 2048];
    let deadline = tokio::time::Instant::now() + Duration::from_millis(TUYA_LAN_READ_BUDGET_MS);
    loop {
        let now = tokio::time::Instant::now();
        if now >= deadline {
            return Err("Timeout baca respon LAN v3.4".to_string());
        }
        let rem = deadline - now;
        let n = tokio::time::timeout(rem, stream.read(&mut tmp))
            .await
            .map_err(|_| "Timeout baca respon LAN v3.4".to_string())?
            .map_err(|e| format!("Baca LAN v3.4 gagal: {e}"))?;
        if n == 0 {
            break;
        }
        acc.extend_from_slice(&tmp[..n]);
        let parsed = tuya_v34_unpack_frames(&acc, key)?;
        for (_seq, cmd, payload) in parsed {
            if target_cmds.contains(&cmd)
                || (!payload.is_empty() && cmd != CMD_SESS_KEY_NEG_FINISH)
            {
                return Ok(payload);
            }
        }
    }
    Err("Respon target Tuya v3.4 tidak diterima".to_string())
}

async fn send_tuya_lan_v34(
    ip: &str,
    local_key: &str,
    cmd: u32,
    json_payload: &str,
    include_v34_header: bool,
) -> Result<Value, String> {
    send_tuya_lan_v34_on_port(ip, TUYA_PORT, local_key, cmd, json_payload, include_v34_header).await
}

async fn send_tuya_lan_v34_on_port(
    ip: &str,
    port: u16,
    local_key: &str,
    cmd: u32,
    json_payload: &str,
    include_v34_header: bool,
) -> Result<Value, String> {
    let key_bytes: [u8; 16] = local_key
        .as_bytes()
        .try_into()
        .map_err(|_| "Local key Tuya harus 16 byte".to_string())?;
    if ip.trim().is_empty() {
        return Err("IP lokal tidak tersedia".to_string());
    }

    let addr = format!("{}:{port}", ip.trim());
    let mut stream = tokio::time::timeout(
        Duration::from_millis(TUYA_LAN_CONNECT_TIMEOUT_MS),
        TcpStream::connect(&addr),
    )
    .await
    .map_err(|_| "Timeout koneksi LAN v3.4".to_string())?
    .map_err(|e| format!("Koneksi LAN v3.4 gagal: {e}"))?;

    let mut n_c = [0u8; 16];
    rand::thread_rng().fill_bytes(&mut n_c);
    let pkt_start = tuya_v34_pack(1, CMD_SESS_KEY_NEG_START, &n_c, &key_bytes, false)?;
    tokio::time::timeout(
        Duration::from_millis(TUYA_LAN_IO_TIMEOUT_MS),
        stream.write_all(&pkt_start),
    )
    .await
    .map_err(|_| "Timeout kirim SESS_KEY_NEG_START".to_string())?
    .map_err(|e| format!("Gagal kirim SESS_KEY_NEG_START: {e}"))?;

    let resp_payload = read_v34_response(&mut stream, &key_bytes, &[CMD_SESS_KEY_NEG_RESP])
        .await
        .map_err(|e| format!("Handshake SESS_KEY_NEG_RESP v3.4 gagal: {e}"))?;
    if resp_payload.len() < 48 {
        return Err("Payload SESS_KEY_NEG_RESP v3.4 terlalu pendek".to_string());
    }
    let mut n_d = [0u8; 16];
    n_d.copy_from_slice(&resp_payload[0..16]);
    let expected_nc_hmac = compute_packet_hmac(&key_bytes, &n_c);
    if resp_payload[16..48] != expected_nc_hmac {
        return Err("Autentikasi SESS_KEY_NEG_RESP perangkat gagal".to_string());
    }

    let hmac_nd = compute_packet_hmac(&key_bytes, &n_d);
    let pkt_finish = tuya_v34_pack(2, CMD_SESS_KEY_NEG_FINISH, &hmac_nd, &key_bytes, false)?;
    tokio::time::timeout(
        Duration::from_millis(TUYA_LAN_IO_TIMEOUT_MS),
        stream.write_all(&pkt_finish),
    )
    .await
    .map_err(|_| "Timeout kirim SESS_KEY_NEG_FINISH".to_string())?
    .map_err(|e| format!("Gagal kirim SESS_KEY_NEG_FINISH: {e}"))?;

    let mut xored = [0u8; 16];
    for i in 0..16 {
        xored[i] = n_c[i] ^ n_d[i];
    }
    let session_key = aes_ecb_encrypt_raw_block(&key_bytes, &xored);

    let cmd_pkt = tuya_v34_pack(
        3,
        cmd,
        json_payload.as_bytes(),
        &session_key,
        include_v34_header,
    )?;
    tokio::time::timeout(
        Duration::from_millis(TUYA_LAN_IO_TIMEOUT_MS),
        stream.write_all(&cmd_pkt),
    )
    .await
    .map_err(|_| "Timeout kirim perintah LAN v3.4".to_string())?
    .map_err(|e| format!("Gagal kirim perintah LAN v3.4: {e}"))?;

    let reply = read_v34_response(
        &mut stream,
        &session_key,
        &[cmd, CMD_DP_QUERY_NEW, CMD_DP_QUERY_V33, CMD_CONTROL_NEW, 0x08],
    )
    .await?;

    if reply.is_empty() {
        return Ok(json!({"ok": true}));
    }
    let txt = String::from_utf8_lossy(&reply);
    serde_json::from_str::<Value>(&txt).map_err(|e| format!("Parse JSON v3.4 gagal: {e}"))
}

// =========================================================================
// Tuya Local LAN Protocol v3.5 (0x00006699 Framing + AES-128-GCM)
// =========================================================================

pub fn tuya_v35_pack(
    seqno: u32,
    cmd: u32,
    raw_payload: &[u8],
    key: &[u8; 16],
    include_v35_header: bool,
) -> Result<Vec<u8>, String> {
    let mut plain = Vec::new();
    if include_v35_header {
        plain.extend_from_slice(b"3.5");
        plain.extend_from_slice(&[0u8; 12]);
    }
    plain.extend_from_slice(raw_payload);

    let mut iv = [0u8; 12];
    rand::thread_rng().fill_bytes(&mut iv);

    let total_body_len = (12 + plain.len() + 16) as u32;
    let mut aad = Vec::with_capacity(14);
    aad.extend_from_slice(&0u16.to_be_bytes());
    aad.extend_from_slice(&seqno.to_be_bytes());
    aad.extend_from_slice(&cmd.to_be_bytes());
    aad.extend_from_slice(&total_body_len.to_be_bytes());

    let cipher = Aes128Gcm::new(key.into());
    let nonce = Nonce::from_slice(&iv);
    let cipher_and_tag = cipher
        .encrypt(
            nonce,
            Payload {
                msg: &plain,
                aad: &aad,
            },
        )
        .map_err(|e| format!("Enkripsi AES-GCM v3.5 gagal: {e}"))?;

    let mut packet = Vec::with_capacity(18 + cipher_and_tag.len() + 16);
    packet.extend_from_slice(&0x00006699u32.to_be_bytes());
    packet.extend_from_slice(&aad);
    packet.extend_from_slice(&iv);
    packet.extend_from_slice(&cipher_and_tag);
    packet.extend_from_slice(&0x00009966u32.to_be_bytes());
    Ok(packet)
}

pub fn tuya_v35_unpack_frames(
    buf: &[u8],
    key: &[u8; 16],
) -> Result<Vec<(u32, u32, Vec<u8>)>, String> {
    let mut out = Vec::new();
    let mut offset = 0usize;
    let cipher = Aes128Gcm::new(key.into());

    while offset + 22 <= buf.len() {
        let Some(rel_pos) = buf[offset..]
            .windows(4)
            .position(|w| w == [0x00, 0x00, 0x66, 0x99])
        else {
            break;
        };
        let start = offset + rel_pos;
        if start + 18 > buf.len() {
            break;
        }
        let aad = &buf[start + 4..start + 18];
        let seqno = u32::from_be_bytes(buf[start + 6..start + 10].try_into().unwrap());
        let cmd = u32::from_be_bytes(buf[start + 10..start + 14].try_into().unwrap());
        let len = u32::from_be_bytes(buf[start + 14..start + 18].try_into().unwrap()) as usize;
        let total_len = 18 + len + 4;
        if len < 28 || start + total_len > buf.len() {
            break;
        }
        if buf[start + total_len - 4..start + total_len] != [0x00, 0x00, 0x99, 0x66] {
            offset = start + 4;
            continue;
        }
        let iv = &buf[start + 18..start + 30];
        let ct_and_tag = &buf[start + 30..start + 18 + len];
        let mut decrypted = cipher
            .decrypt(
                Nonce::from_slice(iv),
                Payload {
                    msg: ct_and_tag,
                    aad,
                },
            )
            .map_err(|_| "Dekripsi AES-GCM v3.5 gagal".to_string())?;
        if decrypted.len() >= 4 && decrypted[0..4] == [0, 0, 0, 0] {
            decrypted = decrypted[4..].to_vec();
        }
        if decrypted.starts_with(b"3.5") && decrypted.len() >= 15 {
            decrypted = decrypted[15..].to_vec();
        }
        out.push((seqno, cmd, decrypted));
        offset = start + total_len;
    }
    Ok(out)
}

async fn send_tuya_lan_v35(
    ip: &str,
    local_key: &str,
    cmd: u32,
    json_payload: &str,
    include_header: bool,
) -> Result<Value, String> {
    let key_bytes: [u8; 16] = local_key
        .as_bytes()
        .try_into()
        .map_err(|_| "Local key Tuya harus 16 byte".to_string())?;
    let addr = format!("{}:{TUYA_PORT}", ip.trim());
    let mut stream = tokio::time::timeout(
        Duration::from_millis(TUYA_LAN_CONNECT_TIMEOUT_MS),
        TcpStream::connect(&addr),
    )
    .await
    .map_err(|_| "Timeout koneksi LAN v3.5".to_string())?
    .map_err(|e| format!("Koneksi LAN v3.5 gagal: {e}"))?;

    let mut n_c = [0u8; 16];
    rand::thread_rng().fill_bytes(&mut n_c);
    let pkt1 = tuya_v35_pack(1, CMD_SESS_KEY_NEG_START, &n_c, &key_bytes, false)?;
    tokio::time::timeout(
        Duration::from_millis(TUYA_LAN_IO_TIMEOUT_MS),
        stream.write_all(&pkt1),
    )
    .await
    .map_err(|_| "Timeout tulis handshake v3.5".to_string())?
    .map_err(|e| format!("Tulis handshake v3.5 gagal: {e}"))?;

    let mut buf = [0u8; 2048];
    let n = tokio::time::timeout(
        Duration::from_millis(TUYA_LAN_READ_BUDGET_MS),
        stream.read(&mut buf),
    )
    .await
    .map_err(|_| "Timeout respon handshake v3.5".to_string())?
    .map_err(|e| format!("Baca handshake v3.5 gagal: {e}"))?;
    let frames = tuya_v35_unpack_frames(&buf[..n], &key_bytes)
        .map_err(|e| format!("Handshake v3.5 gagal: {e}"))?;
    let (_, _, resp) = frames
        .into_iter()
        .find(|(_, c, _)| *c == CMD_SESS_KEY_NEG_RESP)
        .ok_or_else(|| "Respon SESS_KEY_NEG_RESP v3.5 tidak ada".to_string())?;
    if resp.len() < 48 {
        return Err("Payload handshake v3.5 pendek".to_string());
    }
    let mut n_d = [0u8; 16];
    n_d.copy_from_slice(&resp[0..16]);
    let expected_nc_hmac = compute_packet_hmac(&key_bytes, &n_c);
    if resp[16..48] != expected_nc_hmac {
        return Err("Autentikasi SESS_KEY_NEG_RESP v3.5 gagal".to_string());
    }

    let hmac_nd = compute_packet_hmac(&key_bytes, &n_d);
    let pkt3 = tuya_v35_pack(2, CMD_SESS_KEY_NEG_FINISH, &hmac_nd, &key_bytes, false)?;
    tokio::time::timeout(
        Duration::from_millis(TUYA_LAN_IO_TIMEOUT_MS),
        stream.write_all(&pkt3),
    )
    .await
    .map_err(|_| "Timeout tulis finish v3.5".to_string())?
    .map_err(|e| format!("Tulis finish v3.5 gagal: {e}"))?;

    let mut xored = [0u8; 16];
    for i in 0..16 {
        xored[i] = n_c[i] ^ n_d[i];
    }
    let session_key = aes_ecb_encrypt_raw_block(&key_bytes, &xored);

    let cmd_pkt = tuya_v35_pack(3, cmd, json_payload.as_bytes(), &session_key, include_header)?;
    tokio::time::timeout(
        Duration::from_millis(TUYA_LAN_IO_TIMEOUT_MS),
        stream.write_all(&cmd_pkt),
    )
    .await
    .map_err(|_| "Timeout tulis perintah v3.5".to_string())?
    .map_err(|e| format!("Tulis perintah v3.5 gagal: {e}"))?;

    let n2 = tokio::time::timeout(
        Duration::from_millis(TUYA_LAN_READ_BUDGET_MS),
        stream.read(&mut buf),
    )
    .await
    .map_err(|_| "Timeout respon v3.5".to_string())?
    .map_err(|e| format!("Baca respon v3.5 gagal: {e}"))?;
    let reply_frames = tuya_v35_unpack_frames(&buf[..n2], &session_key)?;
    if let Some((_, _, p)) = reply_frames.into_iter().last() {
        if p.is_empty() {
            return Ok(json!({"ok": true}));
        }
        let txt = String::from_utf8_lossy(&p);
        serde_json::from_str::<Value>(&txt).map_err(|e| format!("Parse JSON v3.5 gagal: {e}"))
    } else {
        Err("Tidak ada respon valid dari Tuya v3.5".to_string())
    }
}

async fn send_tuya_lan_auto(
    ip: &str,
    dev: &TuyaDeviceRecord,
    dps_control: Option<Value>,
) -> Result<Value, String> {
    let ts = Local::now().timestamp();
    let v = dev.version.trim();

    if v.starts_with("3.4") {
        if let Some(dps) = dps_control {
            let payload = json!({
                "protocol": 5,
                "t": ts,
                "data": { "dps": dps }
            })
            .to_string();
            send_tuya_lan_v34(ip, &dev.local_key, CMD_CONTROL_NEW, &payload, true).await
        } else {
            let payload = json!({
                "gwId": dev.id,
                "devId": dev.id,
                "uid": dev.id,
                "t": ts.to_string()
            })
            .to_string();
            send_tuya_lan_v34(ip, &dev.local_key, CMD_DP_QUERY_NEW, &payload, false).await
        }
    } else if v.starts_with("3.5") {
        if let Some(dps) = dps_control {
            let payload = json!({
                "protocol": 5,
                "t": ts,
                "data": { "dps": dps }
            })
            .to_string();
            send_tuya_lan_v35(ip, &dev.local_key, CMD_CONTROL_NEW, &payload, true).await
        } else {
            let payload = json!({
                "gwId": dev.id,
                "devId": dev.id,
                "uid": dev.id,
                "t": ts.to_string()
            })
            .to_string();
            send_tuya_lan_v35(ip, &dev.local_key, CMD_DP_QUERY_NEW, &payload, false).await
        }
    } else if v.starts_with("3.1") {
        if let Some(dps) = dps_control {
            let payload = json!({
                "gwId": dev.id,
                "devId": dev.id,
                "uid": dev.id,
                "t": ts.to_string(),
                "dps": dps
            })
            .to_string();
            send_tuya_lan_v31(ip, &dev.local_key, CMD_CONTROL_V33, &payload, true).await
        } else {
            let payload = json!({
                "gwId": dev.id,
                "devId": dev.id,
                "uid": dev.id,
                "t": ts.to_string()
            })
            .to_string();
            send_tuya_lan_v31(ip, &dev.local_key, CMD_DP_QUERY_V33, &payload, false).await
        }
    } else if let Some(dps) = dps_control {
        let payload = json!({
            "gwId": dev.id,
            "devId": dev.id,
            "uid": dev.id,
            "t": ts.to_string(),
            "dps": dps
        })
        .to_string();
        send_tuya_lan_v33(ip, &dev.local_key, CMD_CONTROL_V33, &payload, true).await
    } else {
        let payload = json!({
            "gwId": dev.id,
            "devId": dev.id,
            "uid": dev.id,
            "t": ts.to_string()
        })
        .to_string();
        send_tuya_lan_v33(ip, &dev.local_key, CMD_DP_QUERY_V33, &payload, false).await
    }
}

/// Parses a Tuya UDP broadcast packet from ports 6666/6667 returning `(gwId, ip, version)`.
pub fn parse_tuya_udp_broadcast(datagram: &[u8], sender_ip: &str) -> Option<(String, String, String)> {
    if datagram.len() >= 28 && datagram[0..4] == [0x00, 0x00, 0x55, 0xAA] {
        let length = u32::from_be_bytes(datagram[12..16].try_into().unwrap()) as usize;
        let total = 16 + length;
        if length >= 12 && total <= datagram.len() {
            let payload = &datagram[20..total - 8];
            let json_bytes = if payload.starts_with(b"{") {
                Some(payload.to_vec())
            } else {
                aes_ecb_decrypt(&TUYA_UDP_KEY, payload).ok()
            };
            if let Some(raw) = json_bytes {
                if let Ok(val) = serde_json::from_slice::<Value>(&raw) {
                    let gw_id = val
                        .get("gwId")
                        .or_else(|| val.get("id"))
                        .and_then(Value::as_str)?
                        .to_string();
                    let ip = val
                        .get("ip")
                        .and_then(Value::as_str)
                        .filter(|s| is_private_ip(s))
                        .unwrap_or(sender_ip)
                        .to_string();
                    let ver = parse_version_string(val.get("version"));
                    return Some((gw_id, ip, ver));
                }
            }
        }
    } else if datagram.len() >= 22 && datagram[0..4] == [0x00, 0x00, 0x66, 0x99] {
        if let Ok(frames) = tuya_v35_unpack_frames(datagram, &TUYA_UDP_KEY) {
            for (_, _, raw) in frames {
                if let Ok(val) = serde_json::from_slice::<Value>(&raw) {
                    if let Some(gw_id) = val
                        .get("gwId")
                        .or_else(|| val.get("id"))
                        .and_then(Value::as_str)
                    {
                        let ip = val
                            .get("ip")
                            .and_then(Value::as_str)
                            .filter(|s| is_private_ip(s))
                            .unwrap_or(sender_ip)
                            .to_string();
                        let ver = parse_version_string(val.get("version"));
                        return Some((gw_id.to_string(), ip, ver));
                    }
                }
            }
        }
    }
    None
}

async fn listen_udp_broadcasts(duration: Duration) -> HashMap<String, ScannedLanInfo> {
    listen_udp_broadcasts_with_target(duration, None).await
}

async fn listen_udp_broadcasts_with_target(
    duration: Duration,
    target_id: Option<&str>,
) -> HashMap<String, ScannedLanInfo> {
    let mut found = HashMap::new();
    let mut sockets = Vec::new();
    for port in [6666u16, 6667u16, 7000u16] {
        if let Ok(sock) = tokio::net::UdpSocket::bind(("0.0.0.0", port)).await {
            let _ = sock.set_broadcast(true);
            sockets.push(sock);
        }
    }
    if sockets.is_empty() {
        return found;
    }

    let deadline = tokio::time::Instant::now() + duration;
    let mut buf = [0u8; 2048];
    while tokio::time::Instant::now() < deadline {
        for sock in &sockets {
            if let Ok(Ok((n, addr))) =
                tokio::time::timeout(Duration::from_millis(80), sock.recv_from(&mut buf)).await
            {
                let sender_ip = addr.ip().to_string();
                if let Some((gw_id, ip, ver)) = parse_tuya_udp_broadcast(&buf[..n], &sender_ip) {
                    let hit_target = target_id.map(|t| t == gw_id).unwrap_or(false);
                    found.insert(gw_id, ScannedLanInfo { ip, version: ver });
                    if hit_target {
                        return found;
                    }
                }
            }
        }
    }
    found
}

/// Discovers Tuya smartplug LAN IPs & protocol versions via UDP 6666/6667 and `/24` TCP :6668 scan.
pub async fn scan_and_update_local_ips() -> Result<Vec<TuyaDeviceRecord>, String> {
    let mut devices = load_devices_list();
    if devices.is_empty() {
        return Ok(Vec::new());
    }

    // 1. Passive UDP 6666/6667 capture
    let udp_found = listen_udp_broadcasts(Duration::from_millis(900)).await;
    if !udp_found.is_empty() {
        let mut guard = SCANNED_LAN_IPS.lock().unwrap_or_else(|e| e.into_inner());
        for (gw_id, info) in udp_found {
            guard.insert(gw_id, info);
        }
    }

    // 2. Validate existing / scanned LAN IPs IN PARALLEL so 4 stale DHCP IPs finish in ~2.9s
    //    (not 4 × 2.92s = 11.7s which previously starved Step 3 subnet scan!).
    let cz_devs: Vec<TuyaDeviceRecord> = devices
        .iter()
        .filter(|d| is_cz_category(&d.category))
        .cloned()
        .collect();
    let mut missing_devs: Vec<TuyaDeviceRecord> = Vec::new();
    let mut val_handles = Vec::with_capacity(cz_devs.len());

    for d in cz_devs {
        let cached_info = {
            let guard = SCANNED_LAN_IPS.lock().unwrap_or_else(|e| e.into_inner());
            guard.get(&d.id).cloned()
        }
        .or_else(|| {
            d.effective_lan_ip().map(|ip| ScannedLanInfo {
                ip,
                version: if d.version.is_empty() {
                    "3.4".to_string()
                } else {
                    d.version.clone()
                },
            })
        });
        val_handles.push(tokio::spawn(async move {
            let mut is_alive = false;
            if let Some(ref info) = cached_info {
                if d.local_key.len() == 16 {
                    let mut probe = d.clone();
                    probe.version = info.version.clone();
                    let _lock = device_lan_mutex(&d.id);
                    for attempt in 0..2 {
                        if is_command_priority_active(&d.id) {
                            // Yield immediately to active cashier command without invalidating cached IP.
                            is_alive = true;
                            break;
                        }
                        let poll_epoch = current_command_epoch(&d.id);
                        let Ok(_guard) = _lock.try_lock() else {
                            // Device mutex is currently busy (active command/poll); keep cached IP intact.
                            is_alive = true;
                            break;
                        };
                        let probe_res = send_tuya_lan_auto(&info.ip, &probe, None).await;
                        drop(_guard);
                        if let Ok(val) = probe_res {
                            if let Some(local_stat) = parse_lan_dps_status(&val, &probe) {
                                is_alive = true;
                                {
                                    let mut guard =
                                        SCANNED_LAN_IPS.lock().unwrap_or_else(|e| e.into_inner());
                                    guard.insert(d.id.clone(), info.clone());
                                }
                                record_lan_health(&d.id, true);
                                let _ = reconcile_polled_status(&d.id, poll_epoch, local_stat);
                                break;
                            }
                        }
                        if attempt == 0 {
                            tokio::time::sleep(Duration::from_millis(120)).await;
                        }
                    }
                }
            }
            let alive_ip = if is_alive {
                cached_info.map(|info| info.ip)
            } else {
                None
            };
            (d, is_alive, alive_ip)
        }));
    }

    let mut validated_alive_ips: HashSet<String> = HashSet::new();
    for h in val_handles {
        if let Ok((d, is_alive, alive_ip)) = h.await {
            if is_alive {
                if let Some(ip) = alive_ip {
                    validated_alive_ips.insert(ip);
                }
            } else {
                let mut guard = SCANNED_LAN_IPS.lock().unwrap_or_else(|e| e.into_inner());
                guard.remove(&d.id);
                missing_devs.push(d);
            }
        }
    }

    // 3. Probe /24 subnets on TCP :6668 if any cz devices are still missing
    if !missing_devs.is_empty() {
        let mut subnets: Vec<String> = Vec::new();
        // Prioritize the local PC's own active LAN subnet FIRST so DHCP IP shifts on the store
        // network are discovered immediately, then sibling subnets from devices.json.
        if let Ok(s) = UdpSocket::bind("0.0.0.0:0") {
            if s.connect("8.8.8.8:80").is_ok() {
                if let Ok(local) = s.local_addr() {
                    if let IpAddr::V4(v4) = local.ip() {
                        let o = v4.octets();
                        let sub = format!("{}.{}.{}.", o[0], o[1], o[2]);
                        if !subnets.contains(&sub) {
                            subnets.push(sub);
                        }
                    }
                }
            }
        }
        for d in &devices {
            if let Some(ip) = d.effective_lan_ip() {
                let parts: Vec<&str> = ip.split('.').collect();
                if parts.len() == 4 {
                    let sub = format!("{}.{}.{}.", parts[0], parts[1], parts[2]);
                    if !subnets.contains(&sub) {
                        subnets.push(sub);
                    }
                }
            }
        }
        for fallback_sub in [
            "192.168.18.",
            "192.168.89.",
            "192.168.88.",
            "192.168.1.",
            "192.168.0.",
        ] {
            let s = fallback_sub.to_string();
            if !subnets.contains(&s) {
                subnets.push(s);
            }
        }

        let mut candidate_ips: Vec<String> = Vec::new();
        // Pre-seed with healthy IPs validated in Step 2 so missing-plug probes NEVER send wrong-key
        // traffic to already-healthy smartplugs!
        let mut matched_ips: HashSet<String> = validated_alive_ips;
        for sub in subnets.iter().take(4) {
            if missing_devs.is_empty() {
                break;
            }
            let mut handles = Vec::with_capacity(254);
            for host in 1..=254 {
                let ip = format!("{sub}{host}");
                handles.push(tokio::spawn(async move {
                    let addr = format!("{ip}:{TUYA_PORT}");
                    match tokio::time::timeout(
                        Duration::from_millis(TUYA_LAN_SCAN_CONNECT_MS),
                        TcpStream::connect(&addr),
                    )
                    .await
                    {
                        Ok(Ok(_)) => Some(ip),
                        _ => None,
                    }
                }));
            }
            for h in handles {
                if let Ok(Some(ip)) = h.await {
                    if !candidate_ips.contains(&ip) {
                        candidate_ips.push(ip);
                    }
                }
            }

            for probe_ip in &candidate_ips {
                if missing_devs.is_empty() {
                    break;
                }
                if matched_ips.contains(probe_ip) {
                    continue;
                }
                let mut matched_idx = None;
                for (idx, dev) in missing_devs.iter().enumerate() {
                    if dev.local_key.len() != 16 || is_command_priority_active(&dev.id) {
                        continue;
                    }
                    let _lock = device_lan_mutex(&dev.id);
                    for ver in ["3.4", "3.3", "3.5", "3.1"] {
                        if is_command_priority_active(&dev.id) {
                            break;
                        }
                        let poll_epoch = current_command_epoch(&dev.id);
                        let Ok(_guard) = _lock.try_lock() else {
                            break;
                        };
                        let mut probe_dev = dev.clone();
                        probe_dev.version = ver.to_string();
                        let stat_res = send_tuya_lan_auto(probe_ip, &probe_dev, None).await;
                        drop(_guard);
                        if let Ok(stat_check) = stat_res {
                            if let Some(local_stat) = parse_lan_dps_status(&stat_check, &probe_dev)
                            {
                                {
                                    let mut guard = SCANNED_LAN_IPS
                                        .lock()
                                        .unwrap_or_else(|e| e.into_inner());
                                    guard.insert(
                                        dev.id.clone(),
                                        ScannedLanInfo {
                                            ip: probe_ip.clone(),
                                            version: ver.to_string(),
                                        },
                                    );
                                }
                                record_lan_health(&dev.id, true);
                                let _ = reconcile_polled_status(&dev.id, poll_epoch, local_stat);
                                debug_manager::log_stdout(&format!(
                                    "[Tuya LAN Probe] Found {} at {probe_ip} (v{ver})!",
                                    dev.name
                                ));
                                matched_idx = Some(idx);
                                break;
                            }
                        }
                    }
                    if matched_idx.is_some() {
                        break;
                    }
                }
                if let Some(idx) = matched_idx {
                    matched_ips.insert(probe_ip.clone());
                    missing_devs.remove(idx);
                }
            }
        }
    }

    // 4. Persist updated local_ip and version to devices.json
    let mut updated = false;
    let scanned_snapshot = SCANNED_LAN_IPS
        .lock()
        .unwrap_or_else(|e| e.into_inner())
        .clone();
    for dev in &mut devices {
        if let Some(lan_info) = scanned_snapshot.get(&dev.id) {
            if dev.local_ip != lan_info.ip || dev.version != lan_info.version {
                dev.local_ip = lan_info.ip.clone();
                dev.version = lan_info.version.clone();
                updated = true;
                debug_manager::log_stdout(&format!(
                    "[Tuya LAN] Auto-mapped {} to local LAN IP: {} (v{})",
                    dev.name, dev.local_ip, dev.version
                ));
            }
        }
    }
    if updated {
        update_devices_json_lan_fields(&devices);
    }

    Ok(devices)
}

fn effective_device_with_scan(mut dev: TuyaDeviceRecord) -> TuyaDeviceRecord {
    let guard = SCANNED_LAN_IPS.lock().unwrap_or_else(|e| e.into_inner());
    if let Some(info) = guard.get(&dev.id) {
        dev.local_ip = info.ip.clone();
        dev.version = info.version.clone();
    }
    dev
}

/// Fast on-demand UDP 6666/6667/7000 capture (early-exit on target match, max 1.2s) used when a
/// plug's LAN IP is missing or shifted via DHCP while Tuya Cloud is offline or trial-expired.
/// Also kicks off the non-blocking `/24` TCP :6668 scanner whenever IP is still missing (e.g. if
/// Windows Firewall blocks inbound UDP broadcasts).
async fn quick_lan_discover_for_device(dev: &TuyaDeviceRecord) -> Option<TuyaDeviceRecord> {
    if dev.local_key.len() != 16 || dev.id.trim().is_empty() {
        return None;
    }
    let udp_found =
        listen_udp_broadcasts_with_target(Duration::from_millis(1200), Some(dev.id.trim())).await;
    if !udp_found.is_empty() {
        let mut guard = SCANNED_LAN_IPS.lock().unwrap_or_else(|e| e.into_inner());
        for (gw_id, info) in udp_found {
            guard.insert(gw_id, info);
        }
    }
    // Always trigger deduplicated background TCP :6668 /24 scan (heals both missing IPs and
    // DHCP-shifted stale local_ip entries when Windows Firewall blocks inbound UDP broadcasts).
    spawn_lan_scan_nonblocking();
    let updated = effective_device_with_scan(dev.clone());
    if updated.effective_lan_ip().is_some() {
        Some(updated)
    } else {
        None
    }
}

fn is_transport_error(err: &str) -> bool {
    let low = err.to_lowercase();
    low.contains("timeout")
        || low.contains("koneksi")
        || low.contains("tidak diterima")
        || low.contains("tidak ada respon")
        || low.contains("hmac")
        || low.contains("dekripsi")
        || low.contains("crc32")
        || low.contains("frame lan")
        || low.contains("panjang frame")
        || low.contains("trailer frame")
        || low.contains("ciphertext")
        || low.contains("parse json")
        || low.contains("terlalu pendek")
        || low.contains("gagal kirim")
        || low.contains("baca lan")
        || low.contains("baca respon")
        || low.contains("tulis")
        || low.contains("handshake")
        || low.contains("sess_key_neg")
        || low.contains("lan lock sibuk")
}

fn is_ambiguous_lan_error(err: &str) -> bool {
    let low = err.to_lowercase();
    // Pre-send failures (0 control DP bytes ever transmitted) are NEVER ambiguous:
    // skip extra LAN read probe and immediately fall back to Tuya Cloud!
    if low.contains("pre-send")
        || low.contains("lan lock sibuk")
        || low.contains("timeout koneksi")
        || low.contains("koneksi lan")
        || low.contains("sess_key_neg")
        || low.contains("handshake")
        || low.contains("tulis finish")
        || low.contains("no local key")
        || low.contains("ip lokal")
        || low.contains("local key tuya")
    {
        return false;
    }
    low.contains("budget exceeded")
        || low.contains("timeout")
        || low.contains("tidak diterima")
        || low.contains("tidak ada respon")
        || low.contains("terlalu pendek")
        || low.contains("gagal kirim perintah")
        || low.contains("tulis perintah")
        || low.contains("tulis lan")
        || low.contains("dekripsi")
        || low.contains("crc32")
        || low.contains("frame lan")
        || low.contains("parse json")
        || low.contains("ciphertext")
        || low.contains("hmac")
        || low.contains("baca lan")
        || low.contains("baca respon")
        || low.contains("eof")
}

async fn start_dryer_local(dev: &TuyaDeviceRecord, duration_minutes: i64) -> Result<(), String> {
    let resolved = effective_device_with_scan(dev.clone());
    let Some(lan_ip) = resolved.effective_lan_ip() else {
        return Err("No local key/device configuration".to_string());
    };
    if resolved.local_key.len() != 16 {
        return Err("No local key/device configuration".to_string());
    }

    let duration_seconds = if duration_minutes > 0 {
        duration_minutes * 60
    } else {
        0
    };

    let work = async {
        let lock = device_lan_mutex(&resolved.id);
        let _guard = match tokio::time::timeout(
            Duration::from_millis(TUYA_LAN_CONTROL_LOCK_WAIT_MS),
            lock.lock(),
        )
        .await
        {
            Ok(g) => g,
            Err(_) => {
                return Err("LAN lock sibuk (pre-send, fast-fallback to Cloud)".to_string());
            }
        };

        let combined = send_tuya_lan_auto(
            &lan_ip,
            &resolved,
            Some(json!({ "1": true, "9": duration_seconds })),
        )
        .await;
        match combined {
            Ok(_) => {
                debug_manager::log_stdout(&format!(
                    "[Tuya Local] Successfully turned ON {} (Countdown: {duration_seconds}s) via LAN",
                    resolved.name
                ));
                Ok(())
            }
            Err(err) if is_transport_error(&err) => Err(err),
            Err(_) => {
                // Split-DP fallback: turn relay ON first. Once relay ON succeeds, NEVER return Err
                // if DP 9 (countdown) fails, otherwise caller would double-trigger Cloud ON while
                // the relay is already physically ON — software timer in machine_manager handles OFF.
                send_tuya_lan_auto(&lan_ip, &resolved, Some(json!({ "1": true }))).await?;
                let cd_res =
                    send_tuya_lan_auto(&lan_ip, &resolved, Some(json!({ "9": duration_seconds })))
                        .await;
                if let Err(cd_err) = cd_res {
                    debug_manager::log_stdout(&format!(
                        "[Tuya Local] Warning: Relay ON succeeded for {} ({}), but countdown DP 9 failed ({cd_err}); software timer will turn OFF plug.",
                        resolved.name, resolved.id
                    ));
                } else {
                    debug_manager::log_stdout(&format!(
                        "[Tuya Local] Successfully turned ON {} (Countdown: {duration_seconds}s) via LAN split DPs",
                        resolved.name
                    ));
                }
                Ok(())
            }
        }
    };

    match tokio::time::timeout(Duration::from_millis(TUYA_LAN_CONTROL_BUDGET_MS), work).await {
        Ok(res) => res,
        Err(_) => Err("LAN control budget exceeded (fast-fallback to Cloud)".to_string()),
    }
}

async fn stop_dryer_local(dev: &TuyaDeviceRecord) -> Result<(), String> {
    let resolved = effective_device_with_scan(dev.clone());
    let Some(lan_ip) = resolved.effective_lan_ip() else {
        return Err("No local key/device configuration".to_string());
    };
    if resolved.local_key.len() != 16 {
        return Err("No local key/device configuration".to_string());
    }

    let work = async {
        let lock = device_lan_mutex(&resolved.id);
        let _guard = match tokio::time::timeout(
            Duration::from_millis(TUYA_LAN_CONTROL_LOCK_WAIT_MS),
            lock.lock(),
        )
        .await
        {
            Ok(g) => g,
            Err(_) => {
                return Err("LAN lock sibuk (pre-send, fast-fallback to Cloud)".to_string());
            }
        };

        let combined =
            send_tuya_lan_auto(&lan_ip, &resolved, Some(json!({ "1": false, "9": 0 }))).await;
        match combined {
            Ok(_) => {
                debug_manager::log_stdout(&format!(
                    "[Tuya Local] Successfully turned OFF {} via Local LAN (0ms offline)",
                    resolved.name
                ));
                Ok(())
            }
            Err(err) if is_transport_error(&err) => Err(err),
            Err(_) => {
                send_tuya_lan_auto(&lan_ip, &resolved, Some(json!({ "1": false }))).await?;
                let _ = send_tuya_lan_auto(&lan_ip, &resolved, Some(json!({ "9": 0 }))).await;
                Ok(())
            }
        }
    };

    match tokio::time::timeout(Duration::from_millis(TUYA_LAN_CONTROL_BUDGET_MS), work).await {
        Ok(res) => res,
        Err(_) => Err("LAN control budget exceeded (fast-fallback to Cloud)".to_string()),
    }
}

fn extract_dps_object(v: &Value) -> Option<&Value> {
    v.get("dps")
        .or_else(|| v.get("data").and_then(|d| d.get("dps")))
}

fn parse_lan_dps_status(v: &Value, resolved: &TuyaDeviceRecord) -> Option<TuyaDryerStatus> {
    let dps = extract_dps_object(v)?;
    let switch_val = dps
        .get("1")
        .or_else(|| dps.get("switch_1"))
        .and_then(Value::as_bool)
        .unwrap_or(false);
    let countdown_val = dps
        .get("9")
        .or_else(|| dps.get("countdown_1"))
        .or_else(|| dps.get("countdown"))
        .and_then(Value::as_i64)
        .unwrap_or(0);
    let power_val = dps
        .get("19")
        .and_then(Value::as_f64)
        .map(|v| v / 10.0)
        .unwrap_or(0.0);
    let voltage_val = dps
        .get("20")
        .and_then(Value::as_f64)
        .map(|v| v / 10.0)
        .unwrap_or(0.0);

    let log_key = format!(
        "{}_{}_{:.1}",
        switch_val,
        countdown_val > 0,
        power_val
    );
    {
        let mut guard = LAST_TUYA_LOG_STATE.lock().unwrap_or_else(|e| e.into_inner());
        let state_id = if resolved.id.is_empty() {
            resolved.name.clone()
        } else {
            resolved.id.clone()
        };
        if guard.get(&state_id) != Some(&log_key) {
            guard.insert(state_id, log_key);
            debug_manager::log_stdout(&format!(
                "[Tuya LAN] {} ({}) connected: Relay={}, Countdown={}s, Power={}W, Volts={}V",
                resolved.name,
                resolved.id,
                if switch_val { "ON" } else { "OFF" },
                countdown_val,
                power_val,
                voltage_val
            ));
        }
    }

    Some(TuyaDryerStatus {
        success: true,
        online: true,
        switch: switch_val,
        countdown: countdown_val,
        power: power_val,
        voltage: voltage_val,
        mode: "local_lan".to_string(),
        error: None,
    })
}

#[derive(Debug)]
enum LocalStatusPoll {
    Ok(TuyaDryerStatus),
    BusyOrYielded,
    Failed,
}

async fn get_dryer_status_local(dev: &TuyaDeviceRecord) -> LocalStatusPoll {
    let resolved = effective_device_with_scan(dev.clone());
    let Some(lan_ip) = resolved.effective_lan_ip() else {
        return LocalStatusPoll::Failed;
    };
    if resolved.local_key.len() != 16 {
        return LocalStatusPoll::Failed;
    }
    if is_command_priority_active(&resolved.id) {
        return LocalStatusPoll::BusyOrYielded;
    }

    let lock = device_lan_mutex(&resolved.id);
    let mut data_opt = None;
    for attempt in 0..2 {
        if is_command_priority_active(&resolved.id) {
            return LocalStatusPoll::BusyOrYielded;
        }
        let Ok(_guard) = lock.try_lock() else {
            return LocalStatusPoll::BusyOrYielded;
        };
        let poll_res = send_tuya_lan_auto(&lan_ip, &resolved, None).await;
        drop(_guard);
        if let Ok(v) = poll_res {
            if extract_dps_object(&v).is_some() {
                data_opt = Some(v);
                break;
            }
        }
        if attempt == 0 {
            tokio::time::sleep(Duration::from_millis(150)).await;
        }
    }
    let Some(data) = data_opt else {
        return LocalStatusPoll::Failed;
    };
    match parse_lan_dps_status(&data, &resolved) {
        Some(st) => LocalStatusPoll::Ok(st),
        None => LocalStatusPoll::Failed,
    }
}

async fn probe_dryer_switch_local_once(dev: &TuyaDeviceRecord) -> Option<bool> {
    let resolved = effective_device_with_scan(dev.clone());
    let lan_ip = resolved.effective_lan_ip()?;
    if resolved.local_key.len() != 16 {
        return None;
    }
    let lock = device_lan_mutex(&resolved.id);
    let _guard = tokio::time::timeout(
        Duration::from_millis(TUYA_LAN_CONTROL_LOCK_WAIT_MS),
        lock.lock(),
    )
    .await
    .ok()?;
    let res = tokio::time::timeout(
        Duration::from_millis(TUYA_LAN_AMBIGUOUS_PROBE_MS),
        send_tuya_lan_auto(&lan_ip, &resolved, None),
    )
    .await
    .ok()?
    .ok()?;
    extract_dps_object(&res)
        .and_then(|dps| dps.get("1").or_else(|| dps.get("switch_1")))
        .and_then(Value::as_bool)
}

/// Retrieves cached dryer status in 0ms without blocking network I/O.
pub fn get_cached_dryer_status(entity_id: &str) -> Option<TuyaDryerStatus> {
    let norm = cache_key_for_entity(entity_id);
    TUYA_STATE_CACHE
        .lock()
        .unwrap_or_else(|e| e.into_inner())
        .get(&norm)
        .map(|e| e.status.clone())
}

/// Retrieves cached dryer status along with cache age and monotonic update sequence number.
pub fn get_cached_dryer_snapshot(entity_id: &str) -> Option<(TuyaDryerStatus, Duration, u64)> {
    let norm = cache_key_for_entity(entity_id);
    TUYA_STATE_CACHE
        .lock()
        .unwrap_or_else(|e| e.into_inner())
        .get(&norm)
        .map(|e| (e.status.clone(), e.updated_at.elapsed(), e.seq))
}

fn cache_dryer_status(entity_id: &str, status: TuyaDryerStatus) {
    let norm = cache_key_for_entity(entity_id);
    let seq = TUYA_CACHE_SEQ.fetch_add(1, Ordering::SeqCst);
    TUYA_STATE_CACHE
        .lock()
        .unwrap_or_else(|e| e.into_inner())
        .insert(
            norm,
            CachedDryerEntry {
                status,
                updated_at: Instant::now(),
                seq,
            },
        );
}

async fn send_cloud_commands(
    client: &reqwest::Client,
    creds: &TuyaCredentials,
    token: &str,
    device_id: &str,
    payload: &Value,
) -> Result<Value, String> {
    if IOT03_CMD_SUPPORTED.load(Ordering::Relaxed) {
        let primary_path = format!("/v1.0/iot-03/devices/{device_id}/commands");
        match tuya_cloud_request(client, creds, token, "POST", &primary_path, Some(payload)).await {
            Ok(v) => {
                if v.get("success").and_then(Value::as_bool) == Some(true) {
                    return Ok(v);
                }
                let code = v.get("code").and_then(Value::as_i64).unwrap_or(0);
                let msg_low = v
                    .get("msg")
                    .and_then(Value::as_str)
                    .unwrap_or("")
                    .to_lowercase();
                let is_unsupported = code != 2008
                    && code != 2009
                    && (code == 1108
                        || msg_low.contains("uri path invalid")
                        || msg_low.contains("api not support"));
                if !is_unsupported {
                    return Ok(v);
                }
                IOT03_CMD_SUPPORTED.store(false, Ordering::Relaxed);
            }
            Err(err) => {
                // Ambiguous transport/timeout error on POST: DO NOT blindly fire a second POST
                // to /v1.0/devices/{id}/commands or we risk turning the plug ON twice!
                return Err(err);
            }
        }
    }
    let fallback_path = format!("/v1.0/devices/{device_id}/commands");
    tuya_cloud_request(client, creds, token, "POST", &fallback_path, Some(payload)).await
}

/// Turns a Bardi/Tuya smartplug ON (Local LAN 0ms first -> ambiguous probe -> Tuya Cloud fallback)
/// strictly bounded by `TUYA_COMMAND_HARD_DEADLINE_MS` (12s) so backend finishes well under Flutter timeout.
pub async fn start_dryer(entity_id: &str, duration_minutes: Option<i64>) -> TuyaActionResult {
    let cfg = lg_manager::load_lg_config();
    let is_always_on = cfg
        .get("dryer_always_on")
        .and_then(Value::as_bool)
        .unwrap_or(false);

    let mut mins = match duration_minutes {
        Some(m) if m >= 0 => m,
        _ => cfg
            .get("dryer_duration_minutes")
            .and_then(Value::as_i64)
            .unwrap_or(45),
    };
    if is_always_on {
        mins = 0;
    }

    let Some(dev) = resolve_tuya_device(entity_id) else {
        debug_manager::log_stdout(&format!(
            "[Tuya] Device matching {entity_id} not found in devices.json"
        ));
        return TuyaActionResult {
            success: false,
            mode: None,
            error: Some("Device not found".to_string()),
        };
    };

    let dev_key = dev.id.clone();
    let _prio_guard = CommandPriorityGuard::enter(&dev_key);
    let duration_seconds = if mins > 0 { mins * 60 } else { 0 };
    let _cmd_epoch = begin_tuya_command(&dev_key);
    let initial_resolved = effective_device_with_scan(dev.clone());

    let mark_dryer_started = |mode: &str| {
        record_poll_online(&dev_key);
        finish_tuya_command(&dev_key, mode, true);
        cache_dryer_status(
            &dev_key,
            TuyaDryerStatus {
                success: true,
                online: true,
                switch: true,
                countdown: duration_seconds,
                power: 0.0,
                voltage: 0.0,
                mode: mode.to_string(),
                error: None,
            },
        );
        let sensor = entity_id.replace(' ', "_");
        if let Some(curr) = sse_manager::get_latest_state(&sensor) {
            if curr.to_lowercase().contains("offline") {
                let rem_str = if duration_seconds > 0 {
                    format!("{}:{:02}", duration_seconds / 60, duration_seconds % 60)
                } else {
                    "--:--".to_string()
                };
                let st = format!("{sensor}|Ready|Relay ON|{rem_str}|-|-|0|-");
                sse_manager::update_and_broadcast(&sensor, &st);
            }
        }
    };

    let work = async {
        let mut resolved_for_route = initial_resolved;
        let cloud_backoff_initial = cloud_quota_backoff_reason();
        // If Cloud is already in trial/quota backoff and LAN IP is missing, try fast UDP capture first!
        if cloud_backoff_initial.is_some()
            && resolved_for_route.effective_lan_ip().is_none()
            && resolved_for_route.local_key.len() == 16
        {
            if let Some(discovered) = quick_lan_discover_for_device(&resolved_for_route).await {
                resolved_for_route = discovered;
            }
        }

        let creds = load_tuya_credentials();
        let old_lan_ip = resolved_for_route.effective_lan_ip();
        let has_lan_candidate =
            old_lan_ip.is_some() && resolved_for_route.local_key.len() == 16;
        let lan_skipped_by_cooldown =
            has_lan_candidate && should_skip_lan_fast_path_with_creds(&dev_key, &creds);

        let err_local = if !has_lan_candidate {
            "IP lokal perangkat belum ditemukan di LAN (cek Wi-Fi / Firewall port 6666-6668)".to_string()
        } else if lan_skipped_by_cooldown {
            debug_manager::log_stdout(&format!(
                "[Tuya SmartRoute] Skipping degraded LAN for {entity_id} ({}), fast-pathing to Tuya Cloud...",
                dev.id
            ));
            "LAN cooldown aktif (fast-path Cloud)".to_string()
        } else {
            match start_dryer_local(&resolved_for_route, mins).await {
                Ok(()) => {
                    record_lan_health(&dev_key, true);
                    mark_dryer_started("local_lan");
                    return TuyaActionResult {
                        success: true,
                        mode: Some("local_lan".to_string()),
                        error: None,
                    };
                }
                Err(e) => {
                    if is_ambiguous_lan_error(&e) {
                        if probe_dryer_switch_local_once(&resolved_for_route).await == Some(true) {
                            debug_manager::log_stdout(&format!(
                                "[Tuya Local] Ambiguous LAN error ({e}), but read-only probe confirms {} ({}) is already ON -> skipping Cloud fallback.",
                                entity_id, dev.id
                            ));
                            record_lan_health(&dev_key, true);
                            mark_dryer_started("local_lan");
                            return TuyaActionResult {
                                success: true,
                                mode: Some("local_lan".to_string()),
                                error: None,
                            };
                        }
                    }
                    record_lan_health(&dev_key, false);
                    e
                }
            }
        };

        // Safe LAN rescue helper (used when Cloud is quota-exhausted / unconfigured / rejects command).
        // Zero double-ON risk: ONLY runs if LAN was skipped by cooldown or lock-busy (0 bytes sent),
        // OR if prior LAN error was pre-send and fast UDP discovery found a new/missing LAN IP;
        // if an ambiguous error occurs during rescue, probes read-only and aborts without a 2nd send!
        let allow_same_ip_rescue =
            lan_skipped_by_cooldown || err_local.contains("LAN lock sibuk");
        let try_lan_rescue = |target: TuyaDeviceRecord, allow_same_ip: bool, prev_ip: Option<String>| async move {
            if allow_same_ip
                && target.effective_lan_ip().is_some()
                && target.local_key.len() == 16
            {
                match start_dryer_local(&target, mins).await {
                    Ok(()) => return true,
                    Err(re) if is_ambiguous_lan_error(&re) => {
                        return probe_dryer_switch_local_once(&target).await == Some(true);
                    }
                    Err(_) => {}
                }
            }
            if target.local_key.len() == 16 {
                if let Some(fresh) = quick_lan_discover_for_device(&target).await {
                    let fresh_ip = fresh.effective_lan_ip();
                    if fresh_ip.is_some() && (prev_ip.is_none() || fresh_ip != prev_ip) {
                        match start_dryer_local(&fresh, mins).await {
                            Ok(()) => return true,
                            Err(re) if is_ambiguous_lan_error(&re) => {
                                return probe_dryer_switch_local_once(&fresh).await == Some(true);
                            }
                            Err(_) => {}
                        }
                    }
                }
            }
            false
        };

        // If Cloud is already in trial/quota backoff, skip wasted Cloud roundtrip and attempt DHCP-shift LAN rescue!
        if let Some(cloud_reason) = cloud_backoff_initial {
            if !is_ambiguous_lan_error(&err_local)
                && try_lan_rescue(resolved_for_route.clone(), allow_same_ip_rescue, old_lan_ip.clone()).await
            {
                record_lan_health(&dev_key, true);
                mark_dryer_started("local_lan");
                return TuyaActionResult {
                    success: true,
                    mode: Some("local_lan".to_string()),
                    error: None,
                };
            }
            return TuyaActionResult {
                success: false,
                mode: None,
                error: Some(format!(
                    "Local LAN gagal ({err_local}) | Tuya Cloud tidak aktif ({cloud_reason})"
                )),
            };
        }

        debug_manager::log_stdout(&format!(
            "[Tuya] Local LAN unavailable ({err_local}), falling back to Tuya Cloud API..."
        ));
        if creds.access_id.is_empty() || creds.access_secret.is_empty() {
            if !is_ambiguous_lan_error(&err_local)
                && try_lan_rescue(resolved_for_route.clone(), allow_same_ip_rescue, old_lan_ip.clone()).await
            {
                record_lan_health(&dev_key, true);
                mark_dryer_started("local_lan");
                return TuyaActionResult {
                    success: true,
                    mode: Some("local_lan".to_string()),
                    error: None,
                };
            }
            return TuyaActionResult {
                success: false,
                mode: None,
                error: Some(format!(
                    "Local LAN gagal ({err_local}) | Kredensial Tuya Cloud belum dikonfigurasi"
                )),
            };
        }

        let client = match shared_http_client() {
            Ok(c) => c,
            Err(e) => {
                return TuyaActionResult {
                    success: false,
                    mode: None,
                    error: Some(format!("Local LAN gagal ({err_local}) | {e}")),
                }
            }
        };

        let token = match fetch_tuya_access_token(
            client,
            &creds.endpoint,
            &creds.access_id,
            &creds.access_secret,
        )
        .await
        {
            Ok(t) => t,
            Err(e) => {
                if is_cloud_quota_or_expired_msg(&e) {
                    record_cloud_quota_exhausted(&e);
                }
                if !is_ambiguous_lan_error(&err_local)
                    && try_lan_rescue(resolved_for_route.clone(), allow_same_ip_rescue, old_lan_ip.clone()).await
                {
                    record_lan_health(&dev_key, true);
                    mark_dryer_started("local_lan");
                    return TuyaActionResult {
                        success: true,
                        mode: Some("local_lan".to_string()),
                        error: None,
                    };
                }
                return TuyaActionResult {
                    success: false,
                    mode: None,
                    error: Some(format!("Local LAN gagal ({err_local}) | Tuya Cloud gagal ({e})")),
                };
            }
        };

        let switch_code = fast_switch_code_for_device(&dev);
        let build_payload = |sw_code: &str| {
            json!({
                "commands": [
                    { "code": sw_code, "value": true },
                    { "code": "countdown_1", "value": duration_seconds }
                ]
            })
        };
        let payload = build_payload(&switch_code);

        debug_manager::log_stdout(&format!(
            "[Tuya Cloud] Starting dryer {entity_id} ({}) for {mins} min (code={switch_code})...",
            dev.id
        ));
        let mut cmd_res = match tokio::time::timeout(
            Duration::from_secs(6),
            send_cloud_commands(client, &creds, &token, &dev.id, &payload),
        )
        .await
        {
            Ok(r) => r,
            Err(_) => Err("Timeout menunggu respon Tuya Cloud (6s) — periksa kondisi colokan sebelum mengulang.".to_string()),
        };

        let mut used_code = switch_code.clone();
        if let Ok(ref res) = cmd_res {
            if is_cloud_dp_code_error(res) {
                let discovered = get_switch_code_cloud(client, &creds, &token, &dev).await;
                if discovered != switch_code {
                    used_code = discovered.clone();
                    let retry_payload = build_payload(&discovered);
                    cmd_res = match tokio::time::timeout(
                        Duration::from_secs(4),
                        send_cloud_commands(client, &creds, &token, &dev.id, &retry_payload),
                    )
                    .await
                    {
                        Ok(r) => r,
                        Err(_) => Err(
                            "Timeout menunggu respon Tuya Cloud (retry DP code)".to_string(),
                        ),
                    };
                }
            }
        }

        match cmd_res {
            Ok(res) if res.get("success").and_then(Value::as_bool) == Some(true) => {
                clear_cloud_quota_backoff();
                SWITCH_CODE_CACHE
                    .lock()
                    .unwrap_or_else(|e| e.into_inner())
                    .insert(dev.id.clone(), used_code);
                mark_dryer_started("cloud");
                TuyaActionResult {
                    success: true,
                    mode: Some("cloud".to_string()),
                    error: None,
                }
            }
            Ok(res) => {
                let cloud_msg = res
                    .get("msg")
                    .and_then(Value::as_str)
                    .unwrap_or("Cloud command rejected");
                if is_cloud_quota_or_expired_error(&res) {
                    record_cloud_quota_exhausted(cloud_msg);
                }
                // Cloud explicitly rejected command (0 relay actuation) -> safe LAN rescue if LAN
                // was skipped by cooldown/lock-busy or if pre-send failure can be healed via fresh UDP IP!
                if !is_ambiguous_lan_error(&err_local)
                    && try_lan_rescue(resolved_for_route.clone(), allow_same_ip_rescue, old_lan_ip.clone()).await
                {
                    record_lan_health(&dev_key, true);
                    mark_dryer_started("local_lan");
                    return TuyaActionResult {
                        success: true,
                        mode: Some("local_lan".to_string()),
                        error: None,
                    };
                }
                TuyaActionResult {
                    success: false,
                    mode: None,
                    error: Some(format!(
                        "Local LAN gagal ({err_local}) | Tuya Cloud gagal ({cloud_msg})"
                    )),
                }
            }
            Err(err) => TuyaActionResult {
                success: false,
                mode: None,
                error: Some(format!("Local LAN gagal ({err_local}) | Tuya Cloud gagal ({err})")),
            },
        }
    };

    match tokio::time::timeout(Duration::from_millis(TUYA_COMMAND_HARD_DEADLINE_MS), work).await {
        Ok(res) => res,
        Err(_) => TuyaActionResult {
            success: false,
            mode: None,
            error: Some(
                "Batas waktu perintah Tuya tercapai (12s) — periksa kondisi colokan sebelum mengulang."
                    .to_string(),
            ),
        },
    }
}

/// Turns a Bardi/Tuya smartplug OFF (Local LAN 0ms first -> Tuya Cloud OpenAPI fallback)
/// strictly bounded by `TUYA_COMMAND_HARD_DEADLINE_MS` (12s).
pub async fn stop_dryer(entity_id: &str) -> TuyaActionResult {
    let Some(dev) = resolve_tuya_device(entity_id) else {
        debug_manager::log_stdout(&format!(
            "[Tuya] Device matching {entity_id} not found in devices.json"
        ));
        return TuyaActionResult {
            success: false,
            mode: None,
            error: Some("Device not found".to_string()),
        };
    };

    let dev_key = dev.id.clone();
    let _prio_guard = CommandPriorityGuard::enter(&dev_key);
    let _cmd_epoch = begin_tuya_command(&dev_key);
    let mark_dryer_stopped = |mode: &str| {
        record_poll_online(&dev_key);
        finish_tuya_command(&dev_key, mode, false);
        cache_dryer_status(
            &dev_key,
            TuyaDryerStatus {
                success: true,
                online: true,
                switch: false,
                countdown: 0,
                power: 0.0,
                voltage: 0.0,
                mode: mode.to_string(),
                error: None,
            },
        );
        let sensor = entity_id.replace(' ', "_");
        let st = format!("{sensor}|Ready|Idle|--:--|-|-|0|-");
        sse_manager::update_and_broadcast(&sensor, &st);
    };

    let initial_resolved = effective_device_with_scan(dev.clone());

    let work = async {
        let mut resolved_for_route = initial_resolved;
        let cloud_backoff_initial = cloud_quota_backoff_reason();
        if cloud_backoff_initial.is_some()
            && resolved_for_route.effective_lan_ip().is_none()
            && resolved_for_route.local_key.len() == 16
        {
            if let Some(discovered) = quick_lan_discover_for_device(&resolved_for_route).await {
                resolved_for_route = discovered;
            }
        }

        let creds = load_tuya_credentials();
        let old_lan_ip = resolved_for_route.effective_lan_ip();
        let has_lan_candidate =
            old_lan_ip.is_some() && resolved_for_route.local_key.len() == 16;
        let lan_skipped_by_cooldown =
            has_lan_candidate && should_skip_lan_fast_path_with_creds(&dev_key, &creds);

        let err_local = if !has_lan_candidate {
            "IP lokal perangkat belum ditemukan di LAN (cek Wi-Fi / Firewall port 6666-6668)".to_string()
        } else if lan_skipped_by_cooldown {
            "LAN cooldown aktif (fast-path Cloud)".to_string()
        } else {
            match stop_dryer_local(&resolved_for_route).await {
                Ok(()) => {
                    record_lan_health(&dev_key, true);
                    mark_dryer_stopped("local_lan");
                    return TuyaActionResult {
                        success: true,
                        mode: Some("local_lan".to_string()),
                        error: None,
                    };
                }
                Err(e) => {
                    record_lan_health(&dev_key, false);
                    e
                }
            }
        };

        // OFF is idempotent: safe to rescue via LAN whenever Cloud is unavailable/rejected!
        let allow_same_ip_stop_rescue =
            lan_skipped_by_cooldown || err_local.contains("LAN lock sibuk");
        let try_lan_stop_rescue = |target: TuyaDeviceRecord, allow_same_ip: bool, prev_ip: Option<String>| async move {
            if allow_same_ip
                && target.effective_lan_ip().is_some()
                && target.local_key.len() == 16
            {
                if stop_dryer_local(&target).await.is_ok() {
                    return true;
                }
            }
            if target.local_key.len() == 16 {
                if let Some(fresh) = quick_lan_discover_for_device(&target).await {
                    let fresh_ip = fresh.effective_lan_ip();
                    if fresh_ip.is_some() && (prev_ip.is_none() || fresh_ip != prev_ip) {
                        if stop_dryer_local(&fresh).await.is_ok() {
                            return true;
                        }
                    }
                }
            }
            false
        };

        if let Some(cloud_reason) = cloud_backoff_initial {
            if try_lan_stop_rescue(resolved_for_route.clone(), allow_same_ip_stop_rescue, old_lan_ip.clone()).await {
                record_lan_health(&dev_key, true);
                mark_dryer_stopped("local_lan");
                return TuyaActionResult {
                    success: true,
                    mode: Some("local_lan".to_string()),
                    error: None,
                };
            }
            return TuyaActionResult {
                success: false,
                mode: None,
                error: Some(format!(
                    "Local LAN gagal ({err_local}) | Tuya Cloud tidak aktif ({cloud_reason})"
                )),
            };
        }

        debug_manager::log_stdout(&format!(
            "[Tuya] Local LAN unavailable ({err_local}), falling back to Tuya Cloud API..."
        ));
        if creds.access_id.is_empty() || creds.access_secret.is_empty() {
            if try_lan_stop_rescue(resolved_for_route.clone(), allow_same_ip_stop_rescue, old_lan_ip.clone()).await {
                record_lan_health(&dev_key, true);
                mark_dryer_stopped("local_lan");
                return TuyaActionResult {
                    success: true,
                    mode: Some("local_lan".to_string()),
                    error: None,
                };
            }
            return TuyaActionResult {
                success: false,
                mode: None,
                error: Some(format!(
                    "Local LAN gagal ({err_local}) | Kredensial Tuya Cloud belum dikonfigurasi"
                )),
            };
        }

        let client = match shared_http_client() {
            Ok(c) => c,
            Err(e) => {
                return TuyaActionResult {
                    success: false,
                    mode: None,
                    error: Some(format!("Local LAN gagal ({err_local}) | {e}")),
                }
            }
        };

        let token = match fetch_tuya_access_token(
            client,
            &creds.endpoint,
            &creds.access_id,
            &creds.access_secret,
        )
        .await
        {
            Ok(t) => t,
            Err(e) => {
                if is_cloud_quota_or_expired_msg(&e) {
                    record_cloud_quota_exhausted(&e);
                }
                if try_lan_stop_rescue(resolved_for_route.clone(), allow_same_ip_stop_rescue, old_lan_ip.clone()).await {
                    record_lan_health(&dev_key, true);
                    mark_dryer_stopped("local_lan");
                    return TuyaActionResult {
                        success: true,
                        mode: Some("local_lan".to_string()),
                        error: None,
                    };
                }
                return TuyaActionResult {
                    success: false,
                    mode: None,
                    error: Some(format!("Local LAN gagal ({err_local}) | Tuya Cloud gagal ({e})")),
                };
            }
        };

        let switch_code = fast_switch_code_for_device(&dev);
        let build_payload = |sw_code: &str| {
            json!({
                "commands": [
                    { "code": sw_code, "value": false },
                    { "code": "countdown_1", "value": 0 }
                ]
            })
        };
        let payload = build_payload(&switch_code);

        debug_manager::log_stdout(&format!(
            "[Tuya Cloud] Stopping dryer {entity_id} ({}) (code={switch_code})...",
            dev.id
        ));
        let mut cmd_res = match tokio::time::timeout(
            Duration::from_secs(6),
            send_cloud_commands(client, &creds, &token, &dev.id, &payload),
        )
        .await
        {
            Ok(r) => r,
            Err(_) => Err("Timeout koneksi ke Tuya Cloud (6s)".to_string()),
        };

        let mut used_code = switch_code.clone();
        if let Ok(ref res) = cmd_res {
            if is_cloud_dp_code_error(res) {
                let discovered = get_switch_code_cloud(client, &creds, &token, &dev).await;
                if discovered != switch_code {
                    used_code = discovered.clone();
                    let retry_payload = build_payload(&discovered);
                    cmd_res = match tokio::time::timeout(
                        Duration::from_secs(4),
                        send_cloud_commands(client, &creds, &token, &dev.id, &retry_payload),
                    )
                    .await
                    {
                        Ok(r) => r,
                        Err(_) => Err("Timeout koneksi ke Tuya Cloud (retry DP code)".to_string()),
                    };
                }
            }
        }

        match cmd_res {
            Ok(res) if res.get("success").and_then(Value::as_bool) == Some(true) => {
                clear_cloud_quota_backoff();
                SWITCH_CODE_CACHE
                    .lock()
                    .unwrap_or_else(|e| e.into_inner())
                    .insert(dev.id.clone(), used_code);
                mark_dryer_stopped("cloud");
                TuyaActionResult {
                    success: true,
                    mode: Some("cloud".to_string()),
                    error: None,
                }
            }
            Ok(res) => {
                let cloud_msg = res
                    .get("msg")
                    .and_then(Value::as_str)
                    .unwrap_or("Cloud command rejected");
                if is_cloud_quota_or_expired_error(&res) {
                    record_cloud_quota_exhausted(cloud_msg);
                }
                if try_lan_stop_rescue(resolved_for_route.clone(), allow_same_ip_stop_rescue, old_lan_ip.clone()).await {
                    record_lan_health(&dev_key, true);
                    mark_dryer_stopped("local_lan");
                    return TuyaActionResult {
                        success: true,
                        mode: Some("local_lan".to_string()),
                        error: None,
                    };
                }
                TuyaActionResult {
                    success: false,
                    mode: None,
                    error: Some(format!(
                        "Local LAN gagal ({err_local}) | Tuya Cloud gagal ({cloud_msg})"
                    )),
                }
            }
            Err(err) => {
                if try_lan_stop_rescue(resolved_for_route.clone(), allow_same_ip_stop_rescue, old_lan_ip.clone()).await {
                    record_lan_health(&dev_key, true);
                    mark_dryer_stopped("local_lan");
                    return TuyaActionResult {
                        success: true,
                        mode: Some("local_lan".to_string()),
                        error: None,
                    };
                }
                TuyaActionResult {
                    success: false,
                    mode: None,
                    error: Some(format!("Local LAN gagal ({err_local}) | Tuya Cloud gagal ({err})")),
                }
            }
        }
    };

    match tokio::time::timeout(Duration::from_millis(TUYA_COMMAND_HARD_DEADLINE_MS), work).await {
        Ok(res) => res,
        Err(_) => TuyaActionResult {
            success: false,
            mode: None,
            error: Some("Batas waktu perintah OFF Tuya tercapai (12s)".to_string()),
        },
    }
}

/// Reconciles an incoming poll result against in-flight command epochs and post-start grace window
/// so stale pre-command polls or Tuya Cloud propagation lag never overwrite cache with `switch=false`.
fn reconcile_polled_status(entity_id: &str, poll_epoch: u64, mut stat: TuyaDryerStatus) -> TuyaDryerStatus {
    if current_command_epoch(entity_id) != poll_epoch {
        if let Some(newer) = get_cached_dryer_status(entity_id) {
            return newer;
        }
    }
    if stat.success {
        if stat.online {
            record_poll_online(entity_id);
        }
        if stat.switch {
            confirm_live_switch_state(entity_id, true);
        } else if is_within_start_grace_period(entity_id) {
            stat.switch = true;
            if stat.countdown <= 0 {
                if let Some(prev) = get_cached_dryer_status(entity_id) {
                    if prev.countdown > 0 {
                        stat.countdown = prev.countdown;
                    }
                }
            }
        }
    }
    cache_dryer_status(entity_id, stat.clone());
    stat
}

fn parse_cloud_status_array(arr: &[Value]) -> (bool, i64, f64, f64) {
    let mut switch_val = false;
    let mut countdown_val = 0i64;
    let mut power_val = 0.0f64;
    let mut voltage_val = 0.0f64;

    for st in arr {
        let code = st.get("code").and_then(Value::as_str).unwrap_or("");
        match code {
            "switch_1" | "switch" => {
                switch_val = st.get("value").and_then(Value::as_bool).unwrap_or(false);
            }
            "countdown_1" | "countdown" => {
                countdown_val = st.get("value").and_then(Value::as_i64).unwrap_or(0);
            }
            "cur_power" => {
                power_val = st
                    .get("value")
                    .and_then(Value::as_f64)
                    .map(|v| v / 10.0)
                    .unwrap_or(0.0);
            }
            "cur_voltage" => {
                voltage_val = st
                    .get("value")
                    .and_then(Value::as_f64)
                    .map(|v| v / 10.0)
                    .unwrap_or(0.0);
            }
            _ => {}
        }
    }
    (switch_val, countdown_val, power_val, voltage_val)
}

async fn fetch_cloud_device_status(
    client: &reqwest::Client,
    creds: &TuyaCredentials,
    token: &str,
    device_id: &str,
) -> Option<Value> {
    let mut primary: Option<Value> = None;
    if LEGACY_STATUS_SUPPORTED.load(Ordering::Relaxed) {
        let primary_path = format!("/v1.0/devices/{device_id}/status");
        primary = tuya_cloud_request(client, creds, token, "GET", &primary_path, None)
            .await
            .ok();
        if let Some(ref v) = primary {
            if v.get("success").and_then(Value::as_bool) == Some(true) {
                clear_cloud_quota_backoff();
                return primary;
            }
            if is_cloud_quota_or_expired_error(v) {
                let msg = v.get("msg").and_then(Value::as_str).unwrap_or("");
                record_cloud_quota_exhausted(msg);
                return primary;
            }
        }
    }

    let fallback_path = format!("/v1.0/iot-03/devices/{device_id}/status");
    let fallback = tuya_cloud_request(client, creds, token, "GET", &fallback_path, None)
        .await
        .ok();
    if let Some(ref v) = fallback {
        if v.get("success").and_then(Value::as_bool) == Some(true) {
            clear_cloud_quota_backoff();
            if let Some(ref p) = primary {
                let p_code = p.get("code").and_then(Value::as_i64).unwrap_or(0);
                if p_code == 1108 || p_code == 28841002 {
                    LEGACY_STATUS_SUPPORTED.store(false, Ordering::Relaxed);
                }
            }
            return fallback;
        }
        if is_cloud_quota_or_expired_error(v) {
            let msg = v.get("msg").and_then(Value::as_str).unwrap_or("");
            record_cloud_quota_exhausted(msg);
            return fallback;
        }
    }
    primary.or(fallback)
}

/// Reads current status for a specific resolved Tuya device (keyed strictly by `dev.id`).
pub async fn get_dryer_status_for_device(dev: &TuyaDeviceRecord) -> TuyaDryerStatus {
    let dev_key = if dev.id.trim().is_empty() {
        dev.name.as_str()
    } else {
        dev.id.as_str()
    };
    let cached_on = get_cached_dryer_status(dev_key)
        .map(|s| s.success && s.online && s.switch)
        .unwrap_or(false);
    let cloud_sensor = dev.name.trim().replace(' ', "_");
    let db_sensor = load_machine_bindings_cached()
        .into_iter()
        .find(|m| m.external_id.as_deref().map(str::trim) == Some(dev_key))
        .map(|m| m.name.trim().replace(' ', "_"));
    let active_sess = cached_on
        || (!cloud_sensor.is_empty() && machine_manager::is_machine_occupied(&cloud_sensor))
        || db_sensor
            .as_deref()
            .map(|s| !s.is_empty() && machine_manager::is_machine_occupied(s))
            .unwrap_or(false);
    get_dryer_status_for_device_inner(dev, true, active_sess).await
}

async fn get_dryer_status_for_device_inner(
    dev: &TuyaDeviceRecord,
    allow_cloud: bool,
    is_active_session: bool,
) -> TuyaDryerStatus {
    let dev_key = if dev.id.trim().is_empty() {
        dev.name.as_str()
    } else {
        dev.id.as_str()
    };
    // While a cashier Start/Stop command is actively running on this plug, yield immediately
    // without touching Cloud API or incrementing offline failure counts!
    if is_command_priority_active(dev_key) {
        return get_cached_dryer_status(dev_key).unwrap_or_default();
    }

    let poll_epoch = current_command_epoch(dev_key);
    let creds = load_tuya_credentials();
    let resolved_for_route = effective_device_with_scan(dev.clone());
    let has_lan =
        resolved_for_route.effective_lan_ip().is_some() && resolved_for_route.local_key.len() == 16;
    let lan_skipped_by_cooldown =
        has_lan && should_skip_lan_fast_path_with_creds(dev_key, &creds);

    if has_lan && !lan_skipped_by_cooldown {
        match get_dryer_status_local(&resolved_for_route).await {
            LocalStatusPoll::Ok(local_stat) => {
                record_lan_health(dev_key, true);
                return reconcile_polled_status(dev_key, poll_epoch, local_stat);
            }
            LocalStatusPoll::BusyOrYielded => {
                // Benign mutex contention or cashier command priority — NEVER penalize LAN health!
                if let Some(cached) = get_cached_dryer_status(dev_key) {
                    if cached.success && cached.online {
                        return cached;
                    }
                }
            }
            LocalStatusPoll::Failed => {
                if !is_command_priority_active(dev_key)
                    && current_command_epoch(dev_key) == poll_epoch
                {
                    record_lan_health(dev_key, false);
                }
            }
        }
    }

    if current_command_epoch(dev_key) != poll_epoch || is_command_priority_active(dev_key) {
        if let Some(newer) = get_cached_dryer_status(dev_key) {
            return newer;
        }
    }

    let cloud_backoff = cloud_quota_backoff_reason().is_some();
    if allow_cloud && !cloud_backoff {
        let cached_opt = get_cached_dryer_status(dev_key);
        let is_unhealthy_cache = cached_opt
            .as_ref()
            .map(|c| !c.online || !c.success)
            .unwrap_or(true);
        // Fast 15s recovery interval when offline/cold, 30s when active, 90s when idle (18x quota saver).
        let min_cloud_interval = Duration::from_secs(if is_unhealthy_cache {
            TUYA_CLOUD_POLL_RECOVERY_SECS
        } else if is_active_session {
            TUYA_CLOUD_POLL_ACTIVE_SECS
        } else {
            TUYA_CLOUD_POLL_IDLE_SECS
        });
        if !should_allow_cloud_poll(dev_key, min_cloud_interval) {
            if let Some(cached) = cached_opt {
                return cached;
            }
        } else if !creds.access_id.is_empty() && !creds.access_secret.is_empty() {
            if let Ok(client) = shared_http_client() {
                mark_cloud_poll_now(dev_key);
                let cloud_res = tokio::time::timeout(Duration::from_secs(7), async {
                    let token = match fetch_tuya_access_token(
                        client,
                        &creds.endpoint,
                        &creds.access_id,
                        &creds.access_secret,
                    )
                    .await
                    {
                        Ok(t) => t,
                        Err(e) => {
                            if is_cloud_quota_or_expired_msg(&e) {
                                record_cloud_quota_exhausted(&e);
                            }
                            return None;
                        }
                    };
                    fetch_cloud_device_status(client, &creds, &token, &dev.id).await
                })
                .await
                .ok()
                .flatten();

                if let Some(res) = cloud_res {
                    if res.get("success").and_then(Value::as_bool) == Some(true) {
                        let (switch_val, countdown_val, power_val, voltage_val) = res
                            .get("result")
                            .and_then(Value::as_array)
                            .map(|arr| parse_cloud_status_array(arr))
                            .unwrap_or((false, 0, 0.0, 0.0));

                        let cloud_stat = TuyaDryerStatus {
                            success: true,
                            online: true,
                            switch: switch_val,
                            countdown: countdown_val,
                            power: power_val,
                            voltage: voltage_val,
                            mode: "cloud".to_string(),
                            error: None,
                        };
                        return reconcile_polled_status(dev_key, poll_epoch, cloud_stat);
                    }
                }
            }
        }
    }

    // Last-resort offline LAN recovery: if Cloud failed / quota-exhausted and LAN was
    // skipped due to an earlier cooldown, probe LAN once right now!
    if lan_skipped_by_cooldown {
        if let LocalStatusPoll::Ok(local_stat) = get_dryer_status_local(&resolved_for_route).await {
            record_lan_health(dev_key, true);
            return reconcile_polled_status(dev_key, poll_epoch, local_stat);
        }
    }

    if current_command_epoch(dev_key) != poll_epoch {
        if let Some(newer) = get_cached_dryer_status(dev_key) {
            return newer;
        }
    }

    reconcile_failed_tuya_poll(
        dev_key,
        TUYA_OFFLINE_GRACE_FAILURES,
        Duration::from_secs(TUYA_OFFLINE_GRACE_MAX_AGE_SECS),
    )
}

/// Reads current smartplug status: LAN TCP -> Tuya Cloud fallback -> cached/offline fallback.
pub async fn get_dryer_status(entity_id: &str) -> TuyaDryerStatus {
    let Some(dev) = resolve_tuya_device(entity_id) else {
        return TuyaDryerStatus {
            success: false,
            online: false,
            error: Some("Device not found".to_string()),
            ..Default::default()
        };
    };
    get_dryer_status_for_device(&dev).await
}

/// Holds the last healthy cached status across brief Wi-Fi/Cloud glitches (<3 polls & <45s)
/// without bumping cache timestamp/seq, only transitioning to OFFLINE after sustained loss.
fn reconcile_failed_tuya_poll(
    entity_id: &str,
    max_grace_failures: u32,
    max_grace_age: Duration,
) -> TuyaDryerStatus {
    let key = cache_key_for_entity(entity_id);
    let failures = {
        let mut guard = TUYA_RUNTIME_STATE.lock().unwrap_or_else(|e| e.into_inner());
        let st = guard.entry(key.clone()).or_default();
        st.offline_failures = st.offline_failures.saturating_add(1);
        st.offline_failures
    };

    {
        let cache = TUYA_STATE_CACHE.lock().unwrap_or_else(|e| e.into_inner());
        if let Some(entry) = cache.get(&key) {
            if entry.status.success && entry.status.online && failures < max_grace_failures {
                let effective_grace_age = if entry.status.mode == "cloud" {
                    max_grace_age.max(Duration::from_secs(TUYA_CLOUD_OFFLINE_GRACE_MAX_AGE_SECS))
                } else {
                    max_grace_age
                };
                let age = entry.updated_at.elapsed();
                if age < effective_grace_age {
                    return entry.status.clone();
                }
            }
        }
    }

    {
        let mut guard = LAST_TUYA_LOG_STATE.lock().unwrap_or_else(|e| e.into_inner());
        if guard.get(entity_id).map(String::as_str) != Some("offline") {
            guard.insert(entity_id.to_string(), "offline".to_string());
            debug_manager::log_stdout(&format!(
                "[Tuya Offline] {entity_id} unreachable via LAN & Cloud ({failures}x) -> OFFLINE"
            ));
        }
    }

    let default_stat = TuyaDryerStatus::default();
    cache_dryer_status(entity_id, default_stat.clone());
    default_stat
}

fn run_async_blocking<F>(fut: F) -> F::Output
where
    F: std::future::Future + Send + 'static,
    F::Output: Send + 'static,
{
    if tokio::runtime::Handle::try_current().is_ok() {
        std::thread::spawn(move || {
            let rt = tokio::runtime::Builder::new_current_thread()
                .enable_all()
                .build()
                .expect("temporary tokio runtime");
            rt.block_on(fut)
        })
        .join()
        .expect("async helper thread panicked")
    } else if let Some(handle) = RUNTIME_HANDLE.get() {
        handle.block_on(fut)
    } else {
        let rt = tokio::runtime::Builder::new_current_thread()
            .enable_all()
            .build()
            .expect("temporary tokio runtime");
        rt.block_on(fut)
    }
}

/// Synchronous wrapper for `start_dryer` safe from any thread or Tokio context.
pub fn start_dryer_sync(entity_id: &str, duration_minutes: Option<i64>) -> TuyaActionResult {
    let eid = entity_id.to_string();
    run_async_blocking(async move { start_dryer(&eid, duration_minutes).await })
}

/// Synchronous wrapper for `stop_dryer` safe from any thread or Tokio context.
pub fn stop_dryer_sync(entity_id: &str) -> TuyaActionResult {
    let eid = entity_id.to_string();
    run_async_blocking(async move { stop_dryer(&eid).await })
}

/// Synchronous wrapper for `get_dryer_status` safe from any thread or Tokio context.
pub fn get_dryer_status_sync(entity_id: &str) -> TuyaDryerStatus {
    let eid = entity_id.to_string();
    run_async_blocking(async move { get_dryer_status(&eid).await })
}

fn short_id_suffix(id: &str) -> String {
    let clean: String = id.chars().filter(|c| c.is_ascii_alphanumeric()).collect();
    if clean.len() <= 4 {
        if clean.is_empty() {
            "id".to_string()
        } else {
            clean
        }
    } else {
        clean[clean.len() - 4..].to_string()
    }
}

/// Registers a slice of Bardi/Tuya smartplugs into the SQLite `machines` table using `conn`.
/// Binds by immutable `(provider = 'tuya', external_id = dev.id)` when columns exist, preserves
/// user-edited display names across re-syncs, and disambiguates duplicate cloud device names.
pub fn register_cz_devices_with_conn(
    conn: &rusqlite::Connection,
    cz_devices: &[TuyaDeviceRecord],
) -> usize {
    if cz_devices.is_empty() {
        return 0;
    }

    let existing_rows = database::get_all_machines_with_conn(conn);
    // Track ALL rows (including soft-disabled `is_active = 0`) for UNIQUE(name) / URL collision checks
    // so inserting a new Tuya plug never fails with `UNIQUE constraint failed: machines.name`!
    let all_db_names_urls: Vec<(String, String)> = conn
        .prepare("SELECT name, url FROM machines")
        .ok()
        .and_then(|mut st| {
            st.query_map([], |r| Ok((r.get::<_, String>(0)?, r.get::<_, String>(1)?)))
                .ok()
                .map(|it| it.filter_map(Result::ok).collect())
        })
        .unwrap_or_default();
    let mut existing_names_lc: HashSet<String> = all_db_names_urls
        .iter()
        .map(|(name, _)| normalize_entity_key(name))
        .collect();
    let mut existing_urls_lc: HashSet<String> = all_db_names_urls
        .iter()
        .map(|(_, url)| normalize_entity_key(url))
        .collect();
    let mut consumed_legacy_ids: HashSet<i64> = HashSet::new();
    let incoming_ids: HashSet<String> = cz_devices
        .iter()
        .map(|d| d.id.trim().to_string())
        .filter(|s| !s.is_empty())
        .collect();

    let has_mtype = database::machines_has_column(conn, "machine_type");
    let has_sort_order = database::machines_has_column(conn, "sort_order");
    let has_ext = database::machines_has_column(conn, "external_id");
    let has_provider = database::machines_has_column(conn, "provider");
    let has_active = database::machines_has_column(conn, "is_active");
    let has_binding_cols = has_ext && has_provider;

    let mut next_sort: i64 = if has_sort_order {
        let max_sort: i64 = if has_active {
            conn.query_row(
                "SELECT COALESCE(MAX(sort_order), 0) FROM machines WHERE COALESCE(is_active, 1) != 0",
                [],
                |r| r.get(0),
            )
            .unwrap_or(0)
        } else {
            conn.query_row("SELECT COALESCE(MAX(sort_order), 0) FROM machines", [], |r| r.get(0))
                .unwrap_or(0)
        };
        if max_sort > 0 { max_sort + 1 } else { 0 }
    } else {
        0
    };
    let mut added_count = 0usize;
    let now_str = Local::now().format("%Y-%m-%d %H:%M:%S").to_string();

    for dev in cz_devices {
        let ext_id = dev.id.trim();
        let raw_name = if dev.name.trim().is_empty() {
            "Pengering Bardi".to_string()
        } else {
            dev.name.trim().to_string()
        };
        let base_url = raw_name.replace(' ', "_");

        // 1. Already bound by immutable (provider = 'tuya', external_id): reactivate if needed,
        //    NEVER overwrite custom display name!
        if has_binding_cols && !ext_id.is_empty() {
            let existing_bound: Option<i64> = conn
                .query_row(
                    "SELECT id FROM machines WHERE provider = 'tuya' AND external_id = ?1 LIMIT 1",
                    rusqlite::params![ext_id],
                    |r| r.get(0),
                )
                .ok();
            if let Some(mid) = existing_bound {
                if has_active {
                    let _ = conn.execute(
                        "UPDATE machines SET is_active = 1 WHERE id = ?1",
                        rusqlite::params![mid],
                    );
                }
                continue;
            }
        }

        // 2. Bind legacy unbound row OR stale Tuya row from a previous cloud account ONCE
        //    (match original Tuya alias `m.url` FIRST, then `m.name` fallback so renamed/swapped
        //    legacy dryers never invert; NEVER hijack explicit manual dryers `url == "-"`!).
        if has_binding_cols && !ext_id.is_empty() {
            let is_eligible_legacy = |m: &&database::MachineRecord| -> bool {
                if consumed_legacy_ids.contains(&m.id) {
                    return false;
                }
                let existing_ext = m.external_id.as_deref().map(str::trim).unwrap_or("");
                let explicit_manual =
                    is_explicit_manual_machine(&m.provider, &m.url, m.external_id.as_deref());
                if explicit_manual || m.provider.eq_ignore_ascii_case("lg_thinq") {
                    return false;
                }
                let is_unbound = existing_ext.is_empty();
                let is_stale_tuya_account = m.provider.eq_ignore_ascii_case("tuya")
                    && !existing_ext.is_empty()
                    && !incoming_ids.contains(existing_ext);
                (is_unbound || is_stale_tuya_account)
                    && (m.key.eq_ignore_ascii_case("pengering")
                        || m.machine_type.eq_ignore_ascii_case("pengering"))
            };
            let raw_norm = normalize_entity_key(&raw_name);
            let legacy_match = existing_rows
                .iter()
                .find(|m| {
                    is_eligible_legacy(m)
                        && m.url.trim() != "-"
                        && normalize_entity_key(&m.url) == raw_norm
                })
                .or_else(|| {
                    existing_rows
                        .iter()
                        .find(|m| is_eligible_legacy(m) && normalize_entity_key(&m.name) == raw_norm)
                });
            if let Some(legacy_row) = legacy_match {
                let sql = if has_active {
                    "UPDATE machines SET provider = 'tuya', external_id = ?1, is_active = 1 WHERE id = ?2"
                } else {
                    "UPDATE machines SET provider = 'tuya', external_id = ?1 WHERE id = ?2"
                };
                if conn.execute(sql, rusqlite::params![ext_id, legacy_row.id]).is_ok() {
                    consumed_legacy_ids.insert(legacy_row.id);
                    debug_manager::log_stdout(&format!(
                        "[Tuya] Bound legacy dryer row '{}' (id={}) -> external_id={ext_id}",
                        legacy_row.name, legacy_row.id
                    ));
                }
                continue;
            }
        }

        // 3. Insert new row with collision-safe unique name/url when duplicate cloud names exist.
        let mut final_name = raw_name.clone();
        let mut final_url = base_url.clone();
        if existing_names_lc.contains(&normalize_entity_key(&final_name))
            || existing_urls_lc.contains(&normalize_entity_key(&final_url))
        {
            let suffix = short_id_suffix(ext_id);
            final_name = format!("{raw_name} ({suffix})");
            final_url = format!("{base_url}_{suffix}");
            let mut counter = 2u32;
            while existing_names_lc.contains(&normalize_entity_key(&final_name))
                || existing_urls_lc.contains(&normalize_entity_key(&final_url))
            {
                final_name = format!("{raw_name} ({suffix}-{counter})");
                final_url = format!("{base_url}_{suffix}_{counter}");
                counter += 1;
            }
        }

        // Legacy schema without binding columns still skips exact duplicate base URLs safely.
        if !has_binding_cols && existing_urls_lc.contains(&normalize_entity_key(&base_url)) {
            continue;
        }

        let assigned_sort = next_sort;
        let res = match (has_mtype, has_sort_order, has_binding_cols, has_active) {
            (true, true, true, true) => conn.execute(
                "INSERT INTO machines (machine_type, name, url, key, created_at, sort_order, provider, external_id, is_active) VALUES ('pengering', ?1, ?2, ?3, ?4, ?5, 'tuya', ?6, 1)",
                rusqlite::params![final_name, final_url, "pengering", now_str, assigned_sort, ext_id],
            ),
            (true, true, true, false) => conn.execute(
                "INSERT INTO machines (machine_type, name, url, key, created_at, sort_order, provider, external_id) VALUES ('pengering', ?1, ?2, ?3, ?4, ?5, 'tuya', ?6)",
                rusqlite::params![final_name, final_url, "pengering", now_str, assigned_sort, ext_id],
            ),
            (true, false, true, true) => conn.execute(
                "INSERT INTO machines (machine_type, name, url, key, created_at, provider, external_id, is_active) VALUES ('pengering', ?1, ?2, ?3, ?4, 'tuya', ?5, 1)",
                rusqlite::params![final_name, final_url, "pengering", now_str, ext_id],
            ),
            (true, false, true, false) => conn.execute(
                "INSERT INTO machines (machine_type, name, url, key, created_at, provider, external_id) VALUES ('pengering', ?1, ?2, ?3, ?4, 'tuya', ?5)",
                rusqlite::params![final_name, final_url, "pengering", now_str, ext_id],
            ),
            (true, true, false, _) => conn.execute(
                "INSERT INTO machines (machine_type, name, url, key, created_at, sort_order) VALUES ('pengering', ?1, ?2, ?3, ?4, ?5)",
                rusqlite::params![final_name, final_url, "pengering", now_str, assigned_sort],
            ),
            (true, false, false, _) => conn.execute(
                "INSERT INTO machines (machine_type, name, url, key, created_at) VALUES ('pengering', ?1, ?2, ?3, ?4)",
                rusqlite::params![final_name, final_url, "pengering", now_str],
            ),
            (false, true, _, _) => conn.execute(
                "INSERT INTO machines (name, url, key, created_at, sort_order) VALUES (?1, ?2, ?3, ?4, ?5)",
                rusqlite::params![final_name, final_url, "pengering", now_str, assigned_sort],
            ),
            (false, false, _, _) => conn.execute(
                "INSERT INTO machines (name, url, key, created_at) VALUES (?1, ?2, ?3, ?4)",
                rusqlite::params![final_name, final_url, "pengering", now_str],
            ),
        };
        if let Err(err) = res {
            debug_manager::log_stderr(&format!("[Tuya] Error inserting {final_name}: {err}"));
        } else {
            existing_names_lc.insert(normalize_entity_key(&final_name));
            existing_urls_lc.insert(normalize_entity_key(&final_url));
            added_count += 1;
            if next_sort > 0 {
                next_sort += 1;
            }
            debug_manager::log_stdout(&format!(
                "[Tuya] Auto-registered new dryer machine: {final_name} -> {final_url} (external_id={ext_id})"
            ));
        }
    }
    invalidate_machine_binding_cache();
    added_count
}

/// Automatically registers Bardi/Tuya smartplugs (`category == "cz"`) into the SQLite `machines` table.
pub fn auto_register_cz_devices() -> usize {
    let cz_devices = get_cz_devices();
    if cz_devices.is_empty() {
        return 0;
    }

    let Ok(conn) = database::get_db_connection() else {
        debug_manager::log_stderr("[Tuya] Error auto-registering Bardi devices: DB connection failed");
        return 0;
    };

    register_cz_devices_with_conn(&conn, &cz_devices)
}

/// Startup-safe rebind: ONLY updates existing active non-LG, non-explicit-manual dryer rows
/// (legacy migrated rows with `provider='manual'` + non-dash alias URL, or stale `provider='tuya'`
/// rows from a previous Tuya account) to their live `devices.json` plug IDs.
/// NEVER inserts deleted plugs back and NEVER touches explicit manual (`url == "-"`) rows!
pub fn rebind_existing_cz_devices_with_conn(
    conn: &rusqlite::Connection,
    cz_devices: &[TuyaDeviceRecord],
) -> usize {
    if cz_devices.is_empty() {
        return 0;
    }
    let has_ext = database::machines_has_column(conn, "external_id");
    let has_provider = database::machines_has_column(conn, "provider");
    if !has_ext || !has_provider {
        return 0;
    }

    let existing_rows = database::get_all_machines_with_conn(conn);
    if existing_rows.is_empty() {
        return 0;
    }

    let incoming_ids: HashSet<String> = cz_devices
        .iter()
        .map(|d| d.id.trim().to_string())
        .filter(|s| !s.is_empty())
        .collect();
    let mut already_bound_ext_ids: HashSet<String> = existing_rows
        .iter()
        .filter(|m| m.provider.eq_ignore_ascii_case("tuya"))
        .filter_map(|m| m.external_id.as_deref().map(str::trim))
        .filter(|s| !s.is_empty() && incoming_ids.contains(*s))
        .map(str::to_string)
        .collect();
    let mut consumed_row_ids: HashSet<i64> = HashSet::new();
    let mut rebound_count = 0usize;

    for dev in cz_devices {
        let ext_id = dev.id.trim();
        if ext_id.is_empty() || already_bound_ext_ids.contains(ext_id) {
            continue;
        }
        let raw_name = dev.name.trim();
        if raw_name.is_empty() {
            continue;
        }
        let raw_norm = normalize_entity_key(raw_name);
        if raw_norm.is_empty() {
            continue;
        }

        let is_eligible_existing = |m: &&database::MachineRecord| -> bool {
            if consumed_row_ids.contains(&m.id) || m.provider.eq_ignore_ascii_case("lg_thinq") {
                return false;
            }
            if is_explicit_manual_machine(&m.provider, &m.url, m.external_id.as_deref()) {
                return false;
            }
            let is_dryer = m.key.eq_ignore_ascii_case("pengering")
                || m.machine_type.eq_ignore_ascii_case("pengering")
                || m.provider.eq_ignore_ascii_case("tuya");
            if !is_dryer {
                return false;
            }
            let existing_ext = m.external_id.as_deref().map(str::trim).unwrap_or("");
            let is_unbound = existing_ext.is_empty();
            let is_stale_tuya = m.provider.eq_ignore_ascii_case("tuya")
                && !existing_ext.is_empty()
                && !incoming_ids.contains(existing_ext);
            is_unbound || is_stale_tuya
        };

        // Match original Tuya plug alias (`m.url`) FIRST, then display `m.name` fallback,
        // consistent with `resolve_tuya_device_with_bindings` so swapped/renamed legacy rows never invert.
        let target_row = existing_rows
            .iter()
            .find(|m| {
                is_eligible_existing(m)
                    && m.url.trim() != "-"
                    && normalize_entity_key(&m.url) == raw_norm
            })
            .or_else(|| {
                existing_rows
                    .iter()
                    .find(|m| is_eligible_existing(m) && normalize_entity_key(&m.name) == raw_norm)
            });

        if let Some(row) = target_row {
            if conn
                .execute(
                    "UPDATE machines SET provider = 'tuya', external_id = ?1 WHERE id = ?2",
                    rusqlite::params![ext_id, row.id],
                )
                .is_ok()
            {
                consumed_row_ids.insert(row.id);
                already_bound_ext_ids.insert(ext_id.to_string());
                rebound_count += 1;
                debug_manager::log_stdout(&format!(
                    "[Tuya Startup Rebind] Bound existing dryer '{}' (id={}) -> external_id={ext_id}",
                    row.name, row.id
                ));
            }
        }
    }

    if rebound_count > 0 {
        invalidate_machine_binding_cache();
    }
    rebound_count
}

/// Runs startup-safe rebind of legacy/stale dryer rows against `devices.json` without inserting deleted rows.
pub fn rebind_existing_cz_devices_on_startup() -> usize {
    let cz_devices = get_cz_devices();
    if cz_devices.is_empty() {
        return 0;
    }
    let Ok(conn) = database::get_db_connection() else {
        return 0;
    };
    rebind_existing_cz_devices_with_conn(&conn, &cz_devices)
}

/// Starts the Tuya smartplug background polling task (parallel per-device polling, 5s telemetry + 30s LAN rescan).
pub fn start_tuya_task(rt: &tokio::runtime::Handle) {
    let _ = RUNTIME_HANDLE.set(rt.clone());
    if TUYA_THREAD_RUNNING
        .compare_exchange(false, true, Ordering::SeqCst, Ordering::SeqCst)
        .is_err()
    {
        return;
    }

    rt.spawn(async {
        debug_manager::log_stdout(
            "[Tuya] Starting Tuya smartplug background polling worker (LAN first, Cloud fallback)...",
        );
        let mut loop_count: u64 = 0;
        spawn_lan_scan_nonblocking();

        while TUYA_THREAD_RUNNING.load(Ordering::SeqCst) {
            loop_count += 1;
            if loop_count % 12 == 0 {
                spawn_lan_scan_nonblocking();
            }

            let cz_devs = get_cz_devices();
            let bindings = load_machine_bindings_cached();
            let mut targets: Vec<(String, TuyaDeviceRecord)> = Vec::new();
            let mut covered_ids: HashSet<String> = HashSet::new();
            let mut db_sensor_keys_lc: HashSet<String> = HashSet::new();
            for m in &bindings {
                let s = m.name.trim().replace(' ', "_").to_lowercase();
                if !s.is_empty() {
                    db_sensor_keys_lc.insert(s);
                }
            }

            // Prefer active DB machine rows so renamed dryers & duplicate cloud names update their exact SSE card!
            for m in &bindings {
                let ext_id = m.external_id.as_deref().map(str::trim).unwrap_or("");
                if m.provider.eq_ignore_ascii_case("lg_thinq") {
                    continue;
                }
                if is_explicit_manual_machine(&m.provider, &m.url, m.external_id.as_deref()) {
                    continue;
                }
                if !m.key.eq_ignore_ascii_case("pengering")
                    && !m.machine_type.eq_ignore_ascii_case("pengering")
                    && !m.provider.eq_ignore_ascii_case("tuya")
                {
                    continue;
                }
                let resolved = if !ext_id.is_empty() {
                    cz_devs.iter().find(|d| d.id == ext_id).cloned()
                } else {
                    resolve_tuya_device_with_bindings(&m.name, &cz_devs, &bindings)
                };
                if let Some(dev) = resolved {
                    covered_ids.insert(dev.id.clone());
                    targets.push((m.name.trim().replace(' ', "_"), dev));
                }
            }

            // Include unregistered cz devices for SSE broadcast ONLY when DB has no registered machines at all
            // (so deleted Tuya plugs still sitting in devices.json never broadcast ghost SSE cards!).
            // For any uncovered cz devices when DB already has machines (e.g., LG washers only or legacy rows),
            // poll them cache-only (NO SSE broadcast) so `/api/connectivity` accurately tracks live Tuya reachability!
            let mut health_only_devs: Vec<TuyaDeviceRecord> = Vec::new();
            if bindings.is_empty() {
                let mut seen_unreg_sensors: HashSet<String> = HashSet::new();
                for dev in cz_devs {
                    if !covered_ids.contains(&dev.id) && !dev.name.trim().is_empty() {
                        let sensor = dev.name.trim().replace(' ', "_");
                        let sensor_lc = sensor.to_lowercase();
                        if !db_sensor_keys_lc.contains(&sensor_lc)
                            && seen_unreg_sensors.insert(sensor_lc)
                        {
                            targets.push((sensor, dev));
                        }
                    }
                }
            } else if targets.is_empty() || loop_count == 1 || loop_count % 3 == 0 {
                for dev in cz_devs {
                    if !covered_ids.contains(&dev.id) {
                        health_only_devs.push(dev);
                    }
                }
            }

            let targets_empty = targets.is_empty();
            let mut poll_handles = Vec::with_capacity(targets.len());
            for (sensor, dev) in targets {
                let ver_before = machine_manager::session_mutation_version(&sensor);
                let is_active_sess = machine_manager::is_machine_occupied(&sensor)
                    || get_cached_dryer_status(&dev.id)
                        .map(|s| s.success && s.online && s.switch)
                        .unwrap_or(false);
                poll_handles.push(tokio::spawn(async move {
                    let stat = get_dryer_status_for_device_inner(&dev, true, is_active_sess).await;
                    (sensor, ver_before, stat)
                }));
            }

            // Extra unregistered plugs in devices.json are polled LAN-only when registered targets
            // exist (zero wasted Cloud quota); if no targets exist yet, allow throttled 90s Cloud check.
            let mut health_handles = Vec::with_capacity(health_only_devs.len());
            for dev in health_only_devs {
                health_handles.push(tokio::spawn(async move {
                    let _ = get_dryer_status_for_device_inner(&dev, targets_empty, false).await;
                }));
            }

            for h in poll_handles {
                let Ok((sensor, ver_before, stat)) = h.await else {
                    continue;
                };
                if machine_manager::session_mutation_version(&sensor) != ver_before {
                    // Machine was renamed/deleted/mutated during in-flight poll -> never resurrect ghost SSE state!
                    continue;
                }
                let cust_info = machine_manager::get_customer_info(&sensor);
                let has_customer = cust_info
                    .as_ref()
                    .and_then(|c| c.name.as_deref())
                    .map(|s| !s.is_empty())
                    .unwrap_or(false);
                let status_ready = machine_manager::get_machine_status(&sensor);

                let is_online = stat.online && stat.success;
                let is_on = stat.switch;
                let cd = stat.countdown;

                if !has_customer && status_ready == "ready" {
                    let st = if !is_online {
                        format!("{sensor}|OFFLINE|Offline (Terputus)|--:--|-|-|0|-")
                    } else if is_on {
                        let rem_str = if cd > 0 {
                            format!("{}:{:02}", cd / 60, cd % 60)
                        } else {
                            "--:--".to_string()
                        };
                        format!("{sensor}|Ready|Relay ON|{rem_str}|-|-|0|-")
                    } else {
                        format!("{sensor}|Ready|Idle|--:--|-|-|0|-")
                    };
                    sse_manager::update_and_broadcast(&sensor, &st);
                } else if is_online {
                    let curr_st = sse_manager::get_latest_state(&sensor).unwrap_or_default();
                    if curr_st.to_lowercase().contains("offline") {
                        let rem_sec = machine_manager::get_remaining_seconds(&sensor);
                        let rem_str = if rem_sec > 0 {
                            format!("{}:{:02}", rem_sec / 60, rem_sec % 60)
                        } else {
                            "--:--".to_string()
                        };
                        let c_name = cust_info
                            .and_then(|c| c.name)
                            .unwrap_or_else(|| "-".to_string());
                        let is_running = rem_sec > 0 && status_ready != "ready";
                        let st_name = if is_running { "Running" } else { "Ready" };
                        let st_run = if is_running {
                            format!("{} Menit", rem_sec / 60)
                        } else {
                            "Idle".to_string()
                        };
                        let st = format!("{sensor}|{st_name}|{st_run}|{rem_str}|-|-|0|{c_name}");
                        sse_manager::update_and_broadcast(&sensor, &st);
                    }
                }
            }

            for hh in health_handles {
                let _ = hh.await;
            }

            tokio::time::sleep(Duration::from_secs(5)).await;
        }
    });
}

/// Stops the Tuya background polling worker.
pub fn stop_tuya_task() {
    TUYA_THREAD_RUNNING.store(false, Ordering::SeqCst);
}

#[cfg(test)]
mod tests {
    use super::*;

    static CLOUD_GLOBAL_TEST_LOCK: LazyLock<Mutex<()>> = LazyLock::new(|| Mutex::new(()));

    #[test]
    fn test_tuya_hmac_signature_deterministic() {
        let sign = compute_tuya_sign(
            "client_abc",
            "secret_xyz",
            "tok_123",
            "1710000000000",
            "GET",
            "",
            "/v1.0/users/uid1/devices",
        );
        assert_eq!(sign.len(), 64);
        assert!(sign.chars().all(|c| c.is_ascii_hexdigit() && !c.is_lowercase()));
        assert_eq!(
            sign,
            compute_tuya_sign(
                "client_abc",
                "secret_xyz",
                "tok_123",
                "1710000000000",
                "GET",
                "",
                "/v1.0/users/uid1/devices",
            )
        );
    }

    #[test]
    fn test_v33_pack_unpack_crc32_roundtrip() {
        let key = b"0123456789abcdef";
        let payload = br#"{"dps":{"1":true}}"#;
        let enc = aes_ecb_encrypt(key, payload).unwrap();
        let pkt = tuya_v33_pack(CMD_CONTROL_V33, &enc, true);
        assert_eq!(&pkt[0..4], &[0x00, 0x00, 0x55, 0xAA]);
        assert_eq!(&pkt[pkt.len() - 4..], &[0x00, 0x00, 0xAA, 0x55]);

        // Re-frame as a simulated device response (with 4-byte 0x00000000 retcode at 16..20)
        let body = [&b"3.3"[..], &[0u8; 12], &enc].concat();
        let length = (4 + body.len() + 8) as u32;
        let mut resp_pkt = Vec::new();
        resp_pkt.extend_from_slice(&0x000055AAu32.to_be_bytes());
        resp_pkt.extend_from_slice(&1u32.to_be_bytes());
        resp_pkt.extend_from_slice(&CMD_CONTROL_V33.to_be_bytes());
        resp_pkt.extend_from_slice(&length.to_be_bytes());
        resp_pkt.extend_from_slice(&[0u8; 4]);
        resp_pkt.extend_from_slice(&body);
        let crc = crc32fast::hash(&resp_pkt);
        resp_pkt.extend_from_slice(&crc.to_be_bytes());
        resp_pkt.extend_from_slice(&0x0000AA55u32.to_be_bytes());

        let (cmd, plain) = tuya_v33_unpack(&resp_pkt, key).unwrap();
        assert_eq!(cmd, CMD_CONTROL_V33);
        assert_eq!(plain, payload);
    }

    #[test]
    fn test_v34_pack_unpack_with_retcode_and_header() {
        let key: [u8; 16] = *b"0123456789abcdef";
        let payload = br#"{"dps":{"1":true,"9":2700}}"#;
        let pkt = tuya_v34_pack(7, CMD_CONTROL_NEW, payload, &key, true).unwrap();
        assert_eq!(&pkt[0..4], &[0x00, 0x00, 0x55, 0xAA]);
        assert_eq!(&pkt[pkt.len() - 4..], &[0x00, 0x00, 0xAA, 0x55]);

        let cipher_slice = &pkt[16..pkt.len() - 36];
        let mut rx_frame = Vec::new();
        rx_frame.extend_from_slice(&0x000055AAu32.to_be_bytes());
        rx_frame.extend_from_slice(&7u32.to_be_bytes());
        rx_frame.extend_from_slice(&CMD_CONTROL_NEW.to_be_bytes());
        rx_frame.extend_from_slice(&((4 + cipher_slice.len() + 36) as u32).to_be_bytes());
        rx_frame.extend_from_slice(&0u32.to_be_bytes());
        rx_frame.extend_from_slice(cipher_slice);
        let hmac = compute_packet_hmac(&key, &rx_frame);
        rx_frame.extend_from_slice(&hmac);
        rx_frame.extend_from_slice(&0x0000AA55u32.to_be_bytes());

        let frames = tuya_v34_unpack_frames(&rx_frame, &key).unwrap();
        assert_eq!(frames.len(), 1);
        assert_eq!(frames[0].0, 7);
        assert_eq!(frames[0].1, CMD_CONTROL_NEW);
        assert_eq!(frames[0].2, payload);
    }

    #[test]
    fn test_v35_pack_unpack_gcm_roundtrip() {
        let key: [u8; 16] = *b"fedcba9876543210";
        let payload = br#"{"dps":{"1":false}}"#;
        let pkt = tuya_v35_pack(4, CMD_DP_QUERY_NEW, payload, &key, true).unwrap();
        assert_eq!(&pkt[0..4], &[0x00, 0x00, 0x66, 0x99]);
        assert_eq!(&pkt[pkt.len() - 4..], &[0x00, 0x00, 0x99, 0x66]);

        let frames = tuya_v35_unpack_frames(&pkt, &key).unwrap();
        assert_eq!(frames.len(), 1);
        assert_eq!(frames[0].0, 4);
        assert_eq!(frames[0].1, CMD_DP_QUERY_NEW);
        assert_eq!(frames[0].2, payload);
    }

    #[test]
    fn test_effective_lan_ip_rejects_wan_ip() {
        let dev = TuyaDeviceRecord {
            id: "d1".into(),
            name: "Pengering 1".into(),
            local_key: "0123456789abcdef".into(),
            category: "cz".into(),
            ip: "180.244.10.2".into(),
            local_ip: String::new(),
            version: "3.4".into(),
            switch_code: "switch_1".into(),
            ..Default::default()
        };
        assert_eq!(dev.effective_lan_ip(), None);

        let dev_lan = TuyaDeviceRecord {
            local_ip: "192.168.18.42".into(),
            ..dev
        };
        assert_eq!(dev_lan.effective_lan_ip(), Some("192.168.18.42".into()));
    }

    #[test]
    fn test_md5_rfc1321_and_v31_framing() {
        assert_eq!(md5_hex(b""), "d41d8cd98f00b204e9800998ecf8427e");
        assert_eq!(md5_hex(b"abc"), "900150983cd24fb0d6963f7d28e17f72");
        assert_eq!(
            md5_hex(b"yGAdlopoPVldABfn"),
            "6c1ec8e2bb9bb59ab50b0daf649b410a"
        );

        let key = "0123456789abcdef";
        let payload = r#"{"dps":{"1":true}}"#;
        let body = tuya_v31_control_body(payload, key).unwrap();
        assert!(body.starts_with(b"3.1"));

        // Plaintext DP_QUERY response (v3.1)
        let plain_json = br#"{"dps":{"1":false,"9":0}}"#;
        let mut resp = Vec::new();
        resp.extend_from_slice(&0x000055AAu32.to_be_bytes());
        resp.extend_from_slice(&1u32.to_be_bytes());
        resp.extend_from_slice(&CMD_DP_QUERY_V33.to_be_bytes());
        let len = (4 + plain_json.len() + 8) as u32;
        resp.extend_from_slice(&len.to_be_bytes());
        resp.extend_from_slice(&[0u8; 4]);
        resp.extend_from_slice(plain_json);
        let crc = crc32fast::hash(&resp);
        resp.extend_from_slice(&crc.to_be_bytes());
        resp.extend_from_slice(&0x0000AA55u32.to_be_bytes());

        let (cmd, unpacked) = tuya_v31_unpack(&resp, key.as_bytes()).unwrap();
        assert_eq!(cmd, CMD_DP_QUERY_V33);
        assert_eq!(unpacked, plain_json);
    }

    #[test]
    fn test_auto_register_cz_devices_sets_explicit_pengering_machine_type() {
        let conn = rusqlite::Connection::open_in_memory().unwrap();
        database::configure_connection(&conn).unwrap();
        conn.execute_batch(
            "CREATE TABLE machines (
                id INTEGER PRIMARY KEY AUTOINCREMENT,
                machine_type TEXT NOT NULL DEFAULT 'cuci',
                name TEXT NOT NULL,
                url TEXT NOT NULL,
                key TEXT NOT NULL,
                sort_order INTEGER DEFAULT 0,
                created_at TEXT NOT NULL
            );",
        )
        .unwrap();

        let devs = vec![TuyaDeviceRecord {
            id: "cz1".into(),
            name: "Pengering Bardi 1".into(),
            local_key: "0123456789abcdef".into(),
            category: "cz".into(),
            ip: String::new(),
            local_ip: "192.168.18.55".into(),
            version: "3.4".into(),
            switch_code: "switch_1".into(),
            ..Default::default()
        }];

        let added = register_cz_devices_with_conn(&conn, &devs);
        assert_eq!(added, 1);

        let (mtype, key, url): (String, String, String) = conn
            .query_row(
                "SELECT machine_type, key, url FROM machines WHERE name = 'Pengering Bardi 1'",
                [],
                |r| Ok((r.get(0)?, r.get(1)?, r.get(2)?)),
            )
            .unwrap();
        assert_eq!(mtype, "pengering");
        assert_eq!(key, "pengering");
        assert_eq!(url, "Pengering_Bardi_1");
    }

    #[test]
    fn test_get_dryer_status_device_not_found_includes_error_field() {
        let rt = tokio::runtime::Builder::new_current_thread()
            .enable_all()
            .build()
            .unwrap();
        let status = rt.block_on(get_dryer_status("Definitely_Missing_Tuya_Device_9999"));
        assert!(!status.success);
        assert!(!status.online);
        assert_eq!(status.error.as_deref(), Some("Device not found"));
        let json_val = serde_json::to_value(&status).unwrap();
        assert_eq!(json_val["error"], "Device not found");
        assert_eq!(json_val["online"], false);
        assert_eq!(json_val["success"], false);
    }

    #[test]
    fn test_v34_control_rejects_closed_or_missing_ack_instead_of_silent_ok() {
        let rt = tokio::runtime::Builder::new_current_thread()
            .enable_all()
            .build()
            .unwrap();
        rt.block_on(async {
            let listener = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
            let port = listener.local_addr().unwrap().port();
            let key: [u8; 16] = *b"0123456789abcdef";

            let server = tokio::spawn(async move {
                let (mut sock, _) = listener.accept().await.unwrap();
                let mut buf = [0u8; 512];
                let n = sock.read(&mut buf).await.unwrap();
                // Client TX frame has no 4-byte retcode: ciphertext is at buf[16..n-36].
                let nc = aes_ecb_decrypt(&key, &buf[16..n - 36]).unwrap();
                let nd = [0x42u8; 16];
                let nc_hmac = compute_packet_hmac(&key, &nc);
                let mut resp = Vec::new();
                resp.extend_from_slice(&nd);
                resp.extend_from_slice(&nc_hmac);
                let enc_resp = aes_ecb_encrypt(&key, &resp).unwrap();
                let mut rx_frame = Vec::new();
                rx_frame.extend_from_slice(&0x000055AAu32.to_be_bytes());
                rx_frame.extend_from_slice(&1u32.to_be_bytes());
                rx_frame.extend_from_slice(&CMD_SESS_KEY_NEG_RESP.to_be_bytes());
                rx_frame.extend_from_slice(&((4 + enc_resp.len() + 36) as u32).to_be_bytes());
                rx_frame.extend_from_slice(&[0u8; 4]);
                rx_frame.extend_from_slice(&enc_resp);
                let hmac = compute_packet_hmac(&key, &rx_frame);
                rx_frame.extend_from_slice(&hmac);
                rx_frame.extend_from_slice(&0x0000AA55u32.to_be_bytes());
                sock.write_all(&rx_frame).await.unwrap();

                // Read SESS_KEY_NEG_FINISH + CMD_CONTROL_NEW, then drop socket WITHOUT ACK!
                let _ = sock.read(&mut buf).await;
                let _ = sock.read(&mut buf).await;
            });

            let res = send_tuya_lan_v34_on_port(
                "127.0.0.1",
                port,
                "0123456789abcdef",
                CMD_CONTROL_NEW,
                r#"{"protocol":5,"t":1,"data":{"dps":{"1":true}}}"#,
                true,
            )
            .await;
            server.await.unwrap();
            assert!(
                res.is_err(),
                "CMD_CONTROL_NEW must NEVER return silent Ok when device fails to reply"
            );
        });
    }

    #[test]
    fn test_smart_route_health_cooldown_and_epoch_grace_protection() {
        let _global_guard = CLOUD_GLOBAL_TEST_LOCK
            .lock()
            .unwrap_or_else(|e| e.into_inner());
        clear_cloud_quota_backoff();
        let ent = "UnitTest_SmartRoute_Dryer_1";
        TUYA_RUNTIME_STATE
            .lock()
            .unwrap_or_else(|e| e.into_inner())
            .remove(&normalize_entity_key(ent));
        TUYA_STATE_CACHE
            .lock()
            .unwrap_or_else(|e| e.into_inner())
            .remove(&normalize_entity_key(ent));

        assert!(!should_skip_lan_fast_path(ent));
        record_lan_health(ent, false);
        assert!(!should_skip_lan_fast_path(ent));
        record_lan_health(ent, false);
        assert!(
            should_skip_lan_fast_path(ent),
            "2 consecutive LAN failures must activate fast-path Cloud skip"
        );
        record_lan_health(ent, true);
        assert!(!should_skip_lan_fast_path(ent));

        // Epoch & grace protection against Cloud propagation lag after start
        let stale_poll_epoch = begin_tuya_command(ent);
        finish_tuya_command(ent, "cloud", true);
        cache_dryer_status(
            ent,
            TuyaDryerStatus {
                success: true,
                online: true,
                switch: true,
                countdown: 3000,
                mode: "cloud".to_string(),
                ..Default::default()
            },
        );
        assert!(is_within_start_grace_period(ent));

        // 1) In-flight stale poll from before command finished MUST NOT overwrite switch=true
        let stale_off = TuyaDryerStatus {
            success: true,
            online: true,
            switch: false,
            countdown: 0,
            mode: "cloud".to_string(),
            ..Default::default()
        };
        let out1 = reconcile_polled_status(ent, stale_poll_epoch, stale_off.clone());
        assert!(out1.switch, "stale pre-command poll must be ignored");

        // 2) Current-epoch Cloud poll returning stale switch=false during 18s grace MUST preserve switch=true
        let cur_epoch = current_command_epoch(ent);
        let out2 = reconcile_polled_status(ent, cur_epoch, stale_off.clone());
        assert!(out2.switch, "Cloud propagation grace must keep switch=true");

        // 3) Once Cloud actually reflects switch=true, grace confirms cleanly
        let live_on = TuyaDryerStatus {
            success: true,
            online: true,
            switch: true,
            countdown: 2995,
            mode: "cloud".to_string(),
            ..Default::default()
        };
        let out3 = reconcile_polled_status(ent, cur_epoch, live_on);
        assert!(out3.switch);
        assert!(!is_within_start_grace_period(ent));

        // 4) Subsequent genuine switch=false is no longer masked by grace
        let genuine_off = reconcile_polled_status(ent, cur_epoch, stale_off);
        assert!(!genuine_off.switch);

        TUYA_RUNTIME_STATE
            .lock()
            .unwrap_or_else(|e| e.into_inner())
            .remove(&normalize_entity_key(ent));
        TUYA_STATE_CACHE
            .lock()
            .unwrap_or_else(|e| e.into_inner())
            .remove(&normalize_entity_key(ent));
    }

    #[test]
    fn test_switch_code_cache_and_iot03_support_toggle() {
        let rt = tokio::runtime::Runtime::new().unwrap();
        let client = reqwest::Client::new();
        let creds = TuyaCredentials {
            access_id: "test".to_string(),
            access_secret: "test".to_string(),
            app_uid: String::new(),
            endpoint: "http://127.0.0.1:9".to_string(),
        };

        // 1. Explicit dev.switch_code bypasses network immediately
        let explicit_dev = TuyaDeviceRecord {
            id: "dev_explicit_code".to_string(),
            name: "Dryer Explicit".to_string(),
            local_key: String::new(),
            category: String::new(),
            ip: String::new(),
            local_ip: String::new(),
            version: "3.3".to_string(),
            switch_code: "switch".to_string(),
            ..Default::default()
        };
        let code1 = rt.block_on(get_switch_code_cloud(&client, &creds, "tok", &explicit_dev));
        assert_eq!(code1, "switch");

        // 2. SWITCH_CODE_CACHE hit avoids GET /v1.0/devices/{id}
        let cached_id = "dev_cached_code_ut".to_string();
        SWITCH_CODE_CACHE
            .lock()
            .unwrap_or_else(|e| e.into_inner())
            .insert(cached_id.clone(), "gas_sensor_state".to_string());
        let cached_dev = TuyaDeviceRecord {
            id: cached_id.clone(),
            name: "Dryer Cached".to_string(),
            local_key: String::new(),
            category: String::new(),
            ip: String::new(),
            local_ip: String::new(),
            version: "3.3".to_string(),
            switch_code: String::new(),
            ..Default::default()
        };
        let code2 = rt.block_on(get_switch_code_cloud(&client, &creds, "tok", &cached_dev));
        assert_eq!(code2, "gas_sensor_state");
        SWITCH_CODE_CACHE
            .lock()
            .unwrap_or_else(|e| e.into_inner())
            .remove(&cached_id);

        // 3. IOT03_CMD_SUPPORTED atomic toggle (restored cleanly)
        let _global_guard = CLOUD_GLOBAL_TEST_LOCK
            .lock()
            .unwrap_or_else(|e| e.into_inner());
        let prev = IOT03_CMD_SUPPORTED.swap(false, Ordering::Relaxed);
        assert!(!IOT03_CMD_SUPPORTED.load(Ordering::Relaxed));
        IOT03_CMD_SUPPORTED.store(prev, Ordering::Relaxed);
    }

    #[test]
    fn test_tuya_offline_debounce_preserves_cache_and_seq_until_threshold() {
        let ent = "UnitTest_Tuya_Glitch_Dryer";
        let norm = normalize_entity_key(ent);
        TUYA_RUNTIME_STATE
            .lock()
            .unwrap_or_else(|e| e.into_inner())
            .remove(&norm);
        TUYA_STATE_CACHE
            .lock()
            .unwrap_or_else(|e| e.into_inner())
            .remove(&norm);

        let epoch = current_command_epoch(ent);
        let healthy = TuyaDryerStatus {
            success: true,
            online: true,
            switch: true,
            countdown: 1800,
            power: 195.0,
            voltage: 215.0,
            mode: "local_lan".to_string(),
            error: None,
        };
        let _ = reconcile_polled_status(ent, epoch, healthy);
        let (_, _, seq_before) = get_cached_dryer_snapshot(ent).unwrap();

        // Fail 1 & Fail 2 -> hold healthy status WITHOUT bumping cache seq!
        let g1 = reconcile_failed_tuya_poll(ent, 3, Duration::from_secs(45));
        assert!(g1.online && g1.success && g1.switch);
        let g2 = reconcile_failed_tuya_poll(ent, 3, Duration::from_secs(45));
        assert!(g2.online && g2.success && g2.switch);
        let (_, _, seq_during_grace) = get_cached_dryer_snapshot(ent).unwrap();
        assert_eq!(seq_during_grace, seq_before);

        // Online recovery resets streak cleanly
        let _ = reconcile_polled_status(
            ent,
            epoch,
            TuyaDryerStatus {
                success: true,
                online: true,
                switch: true,
                countdown: 1790,
                power: 195.0,
                voltage: 215.0,
                mode: "local_lan".to_string(),
                error: None,
            },
        );
        let g_after_recover = reconcile_failed_tuya_poll(ent, 3, Duration::from_secs(45));
        assert!(g_after_recover.online, "counter must have reset on recovery");

        // Sustained failures (2, 3) -> transitions honestly to OFFLINE
        let _ = reconcile_failed_tuya_poll(ent, 3, Duration::from_secs(45));
        let off = reconcile_failed_tuya_poll(ent, 3, Duration::from_secs(45));
        assert!(!off.online && !off.success);

        TUYA_RUNTIME_STATE
            .lock()
            .unwrap_or_else(|e| e.into_inner())
            .remove(&norm);
        TUYA_STATE_CACHE
            .lock()
            .unwrap_or_else(|e| e.into_inner())
            .remove(&norm);
    }

    #[test]
    fn test_tuya_cloud_token_cache_reuse_and_keepalive_commands() {
        let rt = tokio::runtime::Builder::new_current_thread()
            .enable_all()
            .build()
            .unwrap();

        rt.block_on(async {
            let listener = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
            let addr = listener.local_addr().unwrap();
            let token_hits = std::sync::Arc::new(std::sync::atomic::AtomicUsize::new(0));
            let cmd_hits = std::sync::Arc::new(std::sync::atomic::AtomicUsize::new(0));
            let token_hits_srv = token_hits.clone();
            let cmd_hits_srv = cmd_hits.clone();

            let srv = tokio::spawn(async move {
                // Keep-Alive client may reuse TCP connections across requests,
                // so handle multiple HTTP requests per accepted TcpStream!
                let mut served = 0usize;
                while served < 3 {
                    let (mut sock, _) = listener.accept().await.unwrap();
                    loop {
                        let mut buf = [0u8; 4096];
                        let n = sock.read(&mut buf).await.unwrap_or(0);
                        if n == 0 {
                            break;
                        }
                        served += 1;
                        let req = String::from_utf8_lossy(&buf[..n]);
                        let first = req.lines().next().unwrap_or("");
                        let lower = req.to_lowercase();
                        assert!(lower.contains("client_id: id_ut_cloud"));
                        assert!(lower.contains("sign_method: hmac-sha256"));

                        let body = if first.starts_with("GET /v1.0/token") {
                            token_hits_srv.fetch_add(1, Ordering::SeqCst);
                            json!({
                                "success": true,
                                "result": { "access_token": "tok_cloud_ut_99" }
                            })
                        } else if first.contains("/commands ") {
                            cmd_hits_srv.fetch_add(1, Ordering::SeqCst);
                            assert!(lower.contains("access_token: tok_cloud_ut_99"));
                            json!({ "success": true, "result": true })
                        } else if first.starts_with("GET /v1.0/devices/dev_cloud_1/status ") {
                            assert!(lower.contains("access_token: tok_cloud_ut_99"));
                            json!({
                                "success": true,
                                "result": [
                                    { "code": "switch_1", "value": true },
                                    { "code": "countdown_1", "value": 1500 },
                                    { "code": "cur_power", "value": 1825 },
                                    { "code": "cur_voltage", "value": 2210 }
                                ]
                            })
                        } else {
                            json!({ "success": false, "msg": format!("unexpected {first}") })
                        };

                        let s = serde_json::to_string(&body).unwrap();
                        let resp = format!(
                            "HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nContent-Length: {}\r\nConnection: keep-alive\r\n\r\n{}",
                            s.len(),
                            s
                        );
                        sock.write_all(resp.as_bytes()).await.unwrap();
                        if served >= 3 {
                            break;
                        }
                    }
                }
            });

            let client = shared_http_client().unwrap();
            let endpoint = format!("http://{addr}");
            invalidate_tuya_token_cache(&endpoint, "id_ut_cloud").await;
            let creds = TuyaCredentials {
                access_id: "id_ut_cloud".to_string(),
                access_secret: "secret_ut_cloud".to_string(),
                app_uid: "uid_ut".to_string(),
                endpoint: endpoint.clone(),
            };

            let _global_guard = CLOUD_GLOBAL_TEST_LOCK
                .lock()
                .unwrap_or_else(|e| e.into_inner());
            let prev_iot03 = IOT03_CMD_SUPPORTED.swap(true, Ordering::SeqCst);
            let tok1 = fetch_tuya_access_token(client, &endpoint, &creds.access_id, &creds.access_secret)
                .await
                .unwrap();
            assert_eq!(tok1, "tok_cloud_ut_99");

            // Second fetch MUST hit TOKEN_CACHE (0 extra HTTP /v1.0/token requests)
            let tok2 = fetch_tuya_access_token(client, &endpoint, &creds.access_id, &creds.access_secret)
                .await
                .unwrap();
            assert_eq!(tok2, "tok_cloud_ut_99");
            assert_eq!(token_hits.load(Ordering::SeqCst), 1);

            let cmd_payload = json!({
                "commands": [
                    { "code": "switch_1", "value": true },
                    { "code": "countdown_1", "value": 1500 }
                ]
            });
            let cmd_res = send_cloud_commands(client, &creds, &tok2, "dev_cloud_1", &cmd_payload)
                .await
                .unwrap();
            assert_eq!(cmd_res["success"], true);
            assert_eq!(cmd_hits.load(Ordering::SeqCst), 1);

            let stat_res = tuya_cloud_request(
                client,
                &creds,
                &tok2,
                "GET",
                "/v1.0/devices/dev_cloud_1/status",
                None,
            )
            .await
            .unwrap();
            assert_eq!(stat_res["success"], true);
            assert_eq!(stat_res["result"][1]["value"], 1500);

            invalidate_tuya_token_cache(&endpoint, "id_ut_cloud").await;
            IOT03_CMD_SUPPORTED.store(prev_iot03, Ordering::SeqCst);
            let _ = srv.await;
        });
    }

    #[test]
    fn test_post_not_retried_on_transport_error_while_get_retries_once() {
        let rt = tokio::runtime::Builder::new_current_thread()
            .enable_all()
            .build()
            .unwrap();

        rt.block_on(async {
            // 1. Server drops socket without replying for POST -> MUST only receive 1 hit!
            let post_listener = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
            let post_addr = post_listener.local_addr().unwrap();
            let post_hits = std::sync::Arc::new(std::sync::atomic::AtomicUsize::new(0));
            let post_hits_srv = post_hits.clone();
            let post_srv = tokio::spawn(async move {
                loop {
                    let accept = tokio::time::timeout(
                        Duration::from_millis(800),
                        post_listener.accept(),
                    )
                    .await;
                    let Ok(Ok((sock, _))) = accept else {
                        break;
                    };
                    post_hits_srv.fetch_add(1, Ordering::SeqCst);
                    drop(sock);
                }
            });

            let client = reqwest::Client::builder()
                .timeout(Duration::from_millis(400))
                .build()
                .unwrap();
            let creds = TuyaCredentials {
                access_id: "id_ut_nr".to_string(),
                access_secret: "sec_ut_nr".to_string(),
                app_uid: "uid".to_string(),
                endpoint: format!("http://{post_addr}"),
            };
            let _global_guard = CLOUD_GLOBAL_TEST_LOCK
                .lock()
                .unwrap_or_else(|e| e.into_inner());
            let prev_iot03 = IOT03_CMD_SUPPORTED.swap(true, Ordering::SeqCst);
            let payload = json!({ "commands": [{ "code": "switch_1", "value": true }] });
            let post_res = send_cloud_commands(&client, &creds, "tok", "dev_nr", &payload).await;
            assert!(post_res.is_err());
            let _ = post_srv.await;
            assert_eq!(
                post_hits.load(Ordering::SeqCst),
                1,
                "POST /commands must NEVER auto-retry or fall back after ambiguous transport error"
            );
            IOT03_CMD_SUPPORTED.store(prev_iot03, Ordering::SeqCst);

            // 2. GET drops socket once, then succeeds on retry -> 2 hits, Ok!
            let get_listener = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
            let get_addr = get_listener.local_addr().unwrap();
            let get_hits = std::sync::Arc::new(std::sync::atomic::AtomicUsize::new(0));
            let get_hits_srv = get_hits.clone();
            let get_srv = tokio::spawn(async move {
                for i in 0..2 {
                    let (mut sock, _) = get_listener.accept().await.unwrap();
                    get_hits_srv.fetch_add(1, Ordering::SeqCst);
                    if i == 0 {
                        drop(sock);
                        continue;
                    }
                    let mut buf = [0u8; 2048];
                    let _ = sock.read(&mut buf).await;
                    let body = r#"{"success":true,"result":[]}"#;
                    let resp = format!(
                        "HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nContent-Length: {}\r\nConnection: close\r\n\r\n{}",
                        body.len(),
                        body
                    );
                    sock.write_all(resp.as_bytes()).await.unwrap();
                }
            });
            let get_creds = TuyaCredentials {
                endpoint: format!("http://{get_addr}"),
                ..creds
            };
            let get_res = tuya_cloud_request(
                &client,
                &get_creds,
                "tok",
                "GET",
                "/v1.0/devices/dev_nr/status",
                None,
            )
            .await
            .unwrap();
            assert_eq!(get_res["success"], true);
            get_srv.await.unwrap();
            assert_eq!(get_hits.load(Ordering::SeqCst), 2, "GET should retry once on transport glitch");
        });
    }

    #[test]
    fn test_register_cz_devices_duplicate_names_and_resolve_by_external_id() {
        let conn = rusqlite::Connection::open_in_memory().unwrap();
        database::init_db_on(&conn).unwrap();

        let dup_devs = vec![
            TuyaDeviceRecord {
                id: "dev_sg_0001_aaaa".into(),
                name: "Pengering 4".into(),
                local_key: "0123456789abcdef".into(),
                category: "cz".into(),
                ip: String::new(),
                local_ip: String::new(),
                version: "3.4".into(),
                switch_code: "switch_1".into(),
                ..Default::default()
            },
            TuyaDeviceRecord {
                id: "dev_sg_0002_bbbb".into(),
                name: "Pengering 4".into(),
                local_key: "abcdef0123456789".into(),
                category: "cz".into(),
                ip: String::new(),
                local_ip: String::new(),
                version: "3.4".into(),
                switch_code: "switch_1".into(),
                ..Default::default()
            },
        ];

        // First sync registers BOTH duplicate-named plugs with distinct names/urls & external_ids.
        let added = register_cz_devices_with_conn(&conn, &dup_devs);
        assert_eq!(added, 2);
        let machines = database::get_all_machines_with_conn(&conn);
        assert_eq!(machines.len(), 2);
        let m1 = machines
            .iter()
            .find(|m| m.external_id.as_deref() == Some("dev_sg_0001_aaaa"))
            .unwrap();
        let m2 = machines
            .iter()
            .find(|m| m.external_id.as_deref() == Some("dev_sg_0002_bbbb"))
            .unwrap();
        assert_ne!(m1.name, m2.name);
        assert_ne!(m1.url, m2.url);
        assert_eq!(m1.provider, "tuya");
        assert_eq!(m2.provider, "tuya");

        // User renames 2nd duplicate to "Pengering 1" -> preserved on re-sync!
        assert!(database::save_machine_with_meta_with_conn(
            &conn,
            "Pengering 1",
            &m2.url,
            "pengering",
            Some(m2.id),
            None,
            None,
        ));
        let added_again = register_cz_devices_with_conn(&conn, &dup_devs);
        assert_eq!(added_again, 0);
        let updated = database::get_all_machines_with_conn(&conn);
        assert_eq!(updated.len(), 2);
        assert!(
            updated
                .iter()
                .any(|m| m.name == "Pengering 1" && m.external_id.as_deref() == Some("dev_sg_0002_bbbb"))
        );

        // Resolving renamed "Pengering_1" hits dev_sg_0002_bbbb, while "Pengering_4" hits dev_sg_0001_aaaa!
        let r1 = resolve_tuya_device_with_bindings("Pengering_4", &dup_devs, &updated).unwrap();
        let r2 = resolve_tuya_device_with_bindings("Pengering_1", &dup_devs, &updated).unwrap();
        assert_eq!(r1.id, "dev_sg_0001_aaaa");
        assert_eq!(r2.id, "dev_sg_0002_bbbb");
        assert!(is_ambiguous_lan_error("LAN control budget exceeded (fast-fallback to Cloud)"));
        assert!(!is_ambiguous_lan_error("No local key/device configuration"));
    }

    #[test]
    fn test_register_cz_devices_migrates_stale_account_without_doubling_rows() {
        let conn = rusqlite::Connection::open_in_memory().unwrap();
        database::init_db_on(&conn).unwrap();

        // Simulate old US account devices previously bound in DB
        let old_us = vec![
            TuyaDeviceRecord {
                id: "us_old_0002".into(),
                name: "Pengering 2".into(),
                local_key: "0123456789abcdef".into(),
                category: "cz".into(),
                ip: String::new(),
                local_ip: String::new(),
                version: "3.4".into(),
                switch_code: "switch_1".into(),
                ..Default::default()
            },
            TuyaDeviceRecord {
                id: "us_old_0004".into(),
                name: "Pengering 4".into(),
                local_key: "0123456789abcdef".into(),
                category: "cz".into(),
                ip: String::new(),
                local_ip: String::new(),
                version: "3.4".into(),
                switch_code: "switch_1".into(),
                ..Default::default()
            },
        ];
        assert_eq!(register_cz_devices_with_conn(&conn, &old_us), 2);
        let old_rows = database::get_all_machines_with_conn(&conn);
        let id_p2 = old_rows.iter().find(|m| m.name == "Pengering 2").unwrap().id;
        let id_p4 = old_rows.iter().find(|m| m.name == "Pengering 4").unwrap().id;

        // Now user switches to new Singapore account with Pengering 2 + TWO Pengering 4s!
        let new_sg = vec![
            TuyaDeviceRecord {
                id: "sg_new_0002".into(),
                name: "Pengering 2".into(),
                local_key: "1111222233334444".into(),
                category: "cz".into(),
                ip: String::new(),
                local_ip: String::new(),
                version: "3.4".into(),
                switch_code: "switch_1".into(),
                ..Default::default()
            },
            TuyaDeviceRecord {
                id: "sg_new_004a".into(),
                name: "Pengering 4".into(),
                local_key: "1111222233334444".into(),
                category: "cz".into(),
                ip: String::new(),
                local_ip: String::new(),
                version: "3.4".into(),
                switch_code: "switch_1".into(),
                ..Default::default()
            },
            TuyaDeviceRecord {
                id: "sg_new_004b".into(),
                name: "Pengering 4".into(),
                local_key: "1111222233334444".into(),
                category: "cz".into(),
                ip: String::new(),
                local_ip: String::new(),
                version: "3.4".into(),
                switch_code: "switch_1".into(),
                ..Default::default()
            },
        ];
        let added = register_cz_devices_with_conn(&conn, &new_sg);
        assert_eq!(added, 1, "should re-bind Pengering 2 & 1st Pengering 4 in place and add only 2nd Pengering 4");

        let rows = database::get_all_machines_with_conn(&conn);
        assert_eq!(rows.len(), 3);
        let p2 = rows.iter().find(|m| m.id == id_p2).unwrap();
        let p4a = rows.iter().find(|m| m.id == id_p4).unwrap();
        let p4b = rows.iter().find(|m| m.external_id.as_deref() == Some("sg_new_004b")).unwrap();
        assert_eq!(p2.external_id.as_deref(), Some("sg_new_0002"));
        assert_eq!(p4a.external_id.as_deref(), Some("sg_new_004a"));
        assert_ne!(p4a.name, p4b.name);
        assert_ne!(p4a.url, p4b.url);
    }

    #[test]
    fn test_tuya_offline_recovery_resets_failure_streak_and_retries_token_glitch() {
        let dev_id = "unit_test_tuya_recover_01";
        // Simulate sustained outage (>= 3 failures) putting cache & log state into OFFLINE
        for _ in 0..4 {
            let st = reconcile_failed_tuya_poll(
                dev_id,
                TUYA_OFFLINE_GRACE_FAILURES,
                Duration::from_secs(TUYA_OFFLINE_GRACE_MAX_AGE_SECS),
            );
            assert!(!st.online);
        }
        assert_eq!(
            LAST_TUYA_LOG_STATE
                .lock()
                .unwrap_or_else(|e| e.into_inner())
                .get(dev_id)
                .map(String::as_str),
            Some("offline")
        );

        // Recovery via command or poll must reset offline_failures to 0 and clear "offline" log state
        record_poll_online(dev_id);
        cache_dryer_status(
            dev_id,
            TuyaDryerStatus {
                success: true,
                online: true,
                switch: true,
                countdown: 1800,
                power: 0.0,
                voltage: 220.0,
                mode: "cloud".to_string(),
                error: None,
            },
        );
        assert!(
            LAST_TUYA_LOG_STATE
                .lock()
                .unwrap_or_else(|e| e.into_inner())
                .get(dev_id)
                .is_none(),
            "offline log marker should clear upon recovery"
        );
        // Single transient poll failure right after recovery must stay ONLINE (3-poll grace restored!)
        let after_single_glitch = reconcile_failed_tuya_poll(
            dev_id,
            TUYA_OFFLINE_GRACE_FAILURES,
            Duration::from_secs(TUYA_OFFLINE_GRACE_MAX_AGE_SECS),
        );
        assert!(
            after_single_glitch.online && after_single_glitch.success,
            "single transient glitch after recovery must NOT snap back to OFFLINE immediately"
        );

        // Verify fetch_tuya_access_token retries once when 1st connection drops (stale socket on reconnect)
        let rt = tokio::runtime::Builder::new_current_thread()
            .enable_all()
            .build()
            .unwrap();
        rt.block_on(async {
            let listener = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
            let addr = listener.local_addr().unwrap();
            let hits = std::sync::Arc::new(std::sync::atomic::AtomicUsize::new(0));
            let hits_srv = std::sync::Arc::clone(&hits);
            let srv = tokio::spawn(async move {
                // 1st hit: drop socket abruptly (simulates stale socket after Wi-Fi/internet reconnect)
                if let Ok((sock, _)) = listener.accept().await {
                    hits_srv.fetch_add(1, Ordering::SeqCst);
                    drop(sock);
                }
                // 2nd hit: respond with valid token
                if let Ok((mut sock, _)) = listener.accept().await {
                    hits_srv.fetch_add(1, Ordering::SeqCst);
                    let mut buf = [0u8; 2048];
                    let _ = sock.read(&mut buf).await;
                    let body = r#"{"success":true,"result":{"access_token":"tok_recovered_123"}}"#;
                    let resp = format!(
                        "HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nContent-Length: {}\r\nConnection: close\r\n\r\n{}",
                        body.len(),
                        body
                    );
                    let _ = sock.write_all(resp.as_bytes()).await;
                }
            });

            let ep = format!("http://{addr}");
            let client = shared_http_client().unwrap();
            invalidate_tuya_token_cache(&ep, "ut_recover_id").await;
            let tok = fetch_tuya_access_token(client, &ep, "ut_recover_id", "ut_recover_secret")
                .await
                .expect("token fetch should recover on 2nd attempt");
            assert_eq!(tok, "tok_recovered_123");
            srv.await.unwrap();
            assert_eq!(hits.load(Ordering::SeqCst), 2);
            invalidate_tuya_token_cache(&ep, "ut_recover_id").await;
        });

        // Cleanup runtime/cache maps
        TUYA_STATE_CACHE
            .lock()
            .unwrap_or_else(|e| e.into_inner())
            .remove(dev_id);
        TUYA_RUNTIME_STATE
            .lock()
            .unwrap_or_else(|e| e.into_inner())
            .remove(dev_id);
    }

    #[test]
    fn swapped_dryers_lg_exclusion_and_manual_protection() {
        let plugs = vec![
            TuyaDeviceRecord {
                id: "tuya-A".into(),
                name: "Pengering 1".into(),
                category: "cz".into(),
                ..Default::default()
            },
            TuyaDeviceRecord {
                id: "tuya-B".into(),
                name: "Pengering 2".into(),
                category: "cz".into(),
                ..Default::default()
            },
        ];
        // Swapped dryers: Row 1 has name="Pengering 2", stale url="Pengering_1", ext="tuya-A";
        // Row 2 has name="Pengering 1", stale url="Pengering_2", ext="tuya-B".
        let bindings = vec![
            database::MachineRecord {
                id: 1,
                name: "Pengering 2".into(),
                url: "Pengering_1".into(),
                key: "pengering".into(),
                machine_type: "pengering".into(),
                sort_order: 1,
                provider: "tuya".into(),
                external_id: Some("tuya-A".into()),
                is_active: true,
                created_at: None,
            },
            database::MachineRecord {
                id: 2,
                name: "Pengering 1".into(),
                url: "Pengering_2".into(),
                key: "pengering".into(),
                machine_type: "pengering".into(),
                sort_order: 2,
                provider: "tuya".into(),
                external_id: Some("tuya-B".into()),
                is_active: true,
                created_at: None,
            },
            database::MachineRecord {
                id: 3,
                name: "Pengering LG".into(),
                url: "Pengering_1".into(),
                key: "pengering".into(),
                machine_type: "pengering".into(),
                sort_order: 3,
                provider: "lg_thinq".into(),
                external_id: Some("lg-dryer-1".into()),
                is_active: true,
                created_at: None,
            },
            database::MachineRecord {
                id: 4,
                name: "Pengering Manual".into(),
                url: "-".into(),
                key: "pengering".into(),
                machine_type: "pengering".into(),
                sort_order: 4,
                provider: "manual".into(),
                external_id: None,
                is_active: true,
                created_at: None,
            },
            database::MachineRecord {
                id: 5,
                name: "Pengering Legacy".into(),
                url: "Pengering_1".into(),
                key: "pengering".into(),
                machine_type: "pengering".into(),
                sort_order: 5,
                provider: "manual".into(),
                external_id: None,
                is_active: true,
                created_at: None,
            },
        ];

        assert_eq!(
            resolve_tuya_device_with_bindings("Pengering 1", &plugs, &bindings)
                .map(|d| d.id),
            Some("tuya-B".into()),
            "Pengering 1 must resolve to tuya-B, NEVER hijacked by Row 1's stale url!"
        );
        assert_eq!(
            resolve_tuya_device_with_bindings("Pengering 2", &plugs, &bindings)
                .map(|d| d.id),
            Some("tuya-A".into())
        );
        assert_eq!(
            resolve_tuya_device_with_bindings("Pengering LG", &plugs, &bindings),
            None,
            "LG ThinQ dryer must NEVER resolve to a Tuya smartplug"
        );
        assert_eq!(
            resolve_tuya_device_with_bindings("Pengering Manual", &plugs, &bindings),
            None,
            "Explicit manual dryer (url='-') must NEVER resolve to a Tuya smartplug"
        );
        assert_eq!(
            resolve_tuya_device_with_bindings("Pengering Legacy", &plugs, &bindings)
                .map(|d| d.id),
            Some("tuya-A".into()),
            "Legacy upgraded dryer (provider='manual', url='Pengering_1', external_id=None) must still resolve to Tuya"
        );

        // Soft-disabled row & explicit manual dryer protection during register_cz_devices_with_conn
        let conn = rusqlite::Connection::open_in_memory().unwrap();
        database::init_db_on(&conn).unwrap();
        conn.execute(
            "INSERT INTO machines (name, url, key, machine_type, provider, is_active, sort_order) \
             VALUES ('Pengering 1', 'Pengering_1', 'pengering', 'pengering', 'manual', 0, 1)",
            [],
        )
        .unwrap();
        conn.execute(
            "INSERT INTO machines (name, url, key, machine_type, provider, is_active, sort_order) \
             VALUES ('Pengering 2', '-', 'pengering', 'pengering', 'manual', 1, 2)",
            [],
        )
        .unwrap();
        let added = register_cz_devices_with_conn(&conn, &plugs);
        assert_eq!(added, 2, "must insert both plugs with collision-safe suffixes without crashing or hijacking manual dryer");
        let active = database::get_all_machines_with_conn(&conn);
        let manual_row = active.iter().find(|m| m.name == "Pengering 2").unwrap();
        assert_eq!(manual_row.provider, "manual");
        assert_eq!(manual_row.external_id, None);
    }

    #[test]
    fn test_cz_category_lan_nested_dps_and_cloud_iot03_status_fallback() {
        // 1. Case-insensitive and empty category acceptance
        assert!(is_cz_category("cz"));
        assert!(is_cz_category("CZ"));
        assert!(is_cz_category(" Cz "));
        assert!(is_cz_category(""));
        assert!(!is_cz_category("rqbj"));

        // 2. Both root {"dps": ...} and nested {"data": {"dps": ...}} parse cleanly on LAN
        let dummy_dev = TuyaDeviceRecord {
            id: "dev_dps_nested".into(),
            name: "Pengering 1".into(),
            category: "cz".into(),
            ..Default::default()
        };
        let root_json = json!({ "dps": { "1": true, "9": 1800, "19": 450, "20": 2235 } });
        let st_root = parse_lan_dps_status(&root_json, &dummy_dev).expect("root dps must parse");
        assert!(st_root.online && st_root.success && st_root.switch);
        assert_eq!(st_root.countdown, 1800);
        assert!((st_root.power - 45.0).abs() < 0.01);
        assert!((st_root.voltage - 223.5).abs() < 0.01);

        let nested_json = json!({ "data": { "dps": { "1": false, "9": 0, "19": 0, "20": 2210 } } });
        let st_nested =
            parse_lan_dps_status(&nested_json, &dummy_dev).expect("nested data.dps must parse");
        assert!(st_nested.online && st_nested.success && !st_nested.switch);
        assert!((st_nested.voltage - 221.0).abs() < 0.01);

        // 3. Cloud status polling falls back to /v1.0/iot-03/devices/{id}/status when legacy path fails
        let _global_guard = CLOUD_GLOBAL_TEST_LOCK
            .lock()
            .unwrap_or_else(|e| e.into_inner());
        let prev_legacy = LEGACY_STATUS_SUPPORTED.swap(true, Ordering::Relaxed);
        clear_cloud_quota_backoff();
        let rt = tokio::runtime::Builder::new_current_thread()
            .enable_all()
            .build()
            .unwrap();
        rt.block_on(async {
            let listener = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
            let port = listener.local_addr().unwrap().port();
            let srv = tokio::spawn(async move {
                for _ in 0..2 {
                    let (mut sock, _) = listener.accept().await.unwrap();
                    let mut buf = vec![0u8; 2048];
                    let n = sock.read(&mut buf).await.unwrap();
                    let req = String::from_utf8_lossy(&buf[..n]);
                    let first = req.lines().next().unwrap_or("");
                    let body = if first.starts_with("GET /v1.0/devices/dev_iot03_stat/status ") {
                        json!({ "success": false, "code": 28841002, "msg": "No permissions" })
                    } else if first.starts_with("GET /v1.0/iot-03/devices/dev_iot03_stat/status ")
                    {
                        json!({
                            "success": true,
                            "result": [
                                { "code": "switch_1", "value": true },
                                { "code": "countdown_1", "value": 900 },
                                { "code": "cur_power", "value": 1200 },
                                { "code": "cur_voltage", "value": 2240 }
                            ]
                        })
                    } else {
                        json!({ "success": false, "msg": "unexpected" })
                    };
                    let b = body.to_string();
                    let resp = format!(
                        "HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nContent-Length: {}\r\nConnection: close\r\n\r\n{}",
                        b.len(),
                        b
                    );
                    let _ = sock.write_all(resp.as_bytes()).await;
                }
            });

            let client = shared_http_client().unwrap();
            let creds = TuyaCredentials {
                access_id: "ut_id".into(),
                access_secret: "ut_sec".into(),
                app_uid: "ut_uid".into(),
                endpoint: format!("http://127.0.0.1:{port}"),
            };
            let res = fetch_cloud_device_status(client, &creds, "tok_ut", "dev_iot03_stat")
                .await
                .expect("iot-03 fallback must succeed");
            assert_eq!(res["success"], true);
            let arr = res["result"].as_array().unwrap();
            let (sw, cd, pwr, volt) = parse_cloud_status_array(arr);
            assert!(sw);
            assert_eq!(cd, 900);
            assert!((pwr - 120.0).abs() < 0.01);
            assert!((volt - 224.0).abs() < 0.01);
            srv.await.unwrap();
        });
        LEGACY_STATUS_SUPPORTED.store(prev_legacy, Ordering::Relaxed);
    }

    #[test]
    fn test_startup_rebind_migrates_legacy_without_resurrecting_deleted_or_manual() {
        let conn = rusqlite::Connection::open_in_memory().unwrap();
        database::init_db_on(&conn).unwrap();

        // 1. Legacy migrated dryer (ALTER TABLE default provider='manual', external_id=NULL, url='Pengering_1')
        conn.execute(
            "INSERT INTO machines (name, url, key, machine_type, provider, external_id, is_active, sort_order) \
             VALUES ('Pengering 1', 'Pengering_1', 'pengering', 'pengering', 'manual', NULL, 1, 1)",
            [],
        )
        .unwrap();
        // 2. Stale Tuya dryer from an old account
        conn.execute(
            "INSERT INTO machines (name, url, key, machine_type, provider, external_id, is_active, sort_order) \
             VALUES ('Pengering 2', 'Pengering_2', 'pengering', 'pengering', 'tuya', 'old-acct-id', 1, 2)",
            [],
        )
        .unwrap();
        // 3. Explicit manual dryer (url='-') with colliding name 'Pengering 3' -> MUST NOT BE HIJACKED
        conn.execute(
            "INSERT INTO machines (name, url, key, machine_type, provider, external_id, is_active, sort_order) \
             VALUES ('Pengering 3', '-', 'pengering', 'pengering', 'manual', NULL, 1, 3)",
            [],
        )
        .unwrap();
        // 4. Note: 'Pengering 4' was intentionally deleted by the user -> MUST NOT BE RE-INSERTED!

        let plugs = vec![
            TuyaDeviceRecord {
                id: "sg-plug-1".into(),
                name: "Pengering 1".into(),
                category: "cz".into(),
                ..Default::default()
            },
            TuyaDeviceRecord {
                id: "sg-plug-2".into(),
                name: "Pengering 2".into(),
                category: "cz".into(),
                ..Default::default()
            },
            TuyaDeviceRecord {
                id: "sg-plug-3".into(),
                name: "Pengering 3".into(),
                category: "cz".into(),
                ..Default::default()
            },
            TuyaDeviceRecord {
                id: "sg-plug-4".into(),
                name: "Pengering 4".into(),
                category: "cz".into(),
                ..Default::default()
            },
        ];

        let rebound = rebind_existing_cz_devices_with_conn(&conn, &plugs);
        assert_eq!(rebound, 2, "must rebind exactly legacy Pengering 1 and stale Pengering 2");

        let rows = database::get_all_machines_with_conn(&conn);
        assert_eq!(rows.len(), 3, "deleted Pengering 4 must NEVER be resurrected on startup!");
        let p1 = rows.iter().find(|m| m.name == "Pengering 1").unwrap();
        assert_eq!(p1.provider, "tuya");
        assert_eq!(p1.external_id.as_deref(), Some("sg-plug-1"));
        let p2 = rows.iter().find(|m| m.name == "Pengering 2").unwrap();
        assert_eq!(p2.provider, "tuya");
        assert_eq!(p2.external_id.as_deref(), Some("sg-plug-2"));
        let p3 = rows.iter().find(|m| m.name == "Pengering 3").unwrap();
        assert_eq!(p3.provider, "manual");
        assert_eq!(p3.external_id, None);
        assert_eq!(p3.url, "-");
    }

    #[test]
    fn test_ambiguous_lan_error_excludes_pre_send_and_fast_switch_code_zero_rtt() {
        // Pre-send errors must NEVER be considered ambiguous (skip extra 600ms LAN read probe)
        assert!(!is_ambiguous_lan_error("Timeout koneksi LAN v3.4"));
        assert!(!is_ambiguous_lan_error("Timeout koneksi LAN 6668"));
        assert!(!is_ambiguous_lan_error("Timeout koneksi LAN v3.5"));
        assert!(!is_ambiguous_lan_error("Koneksi LAN v3.4 gagal: Connection refused"));
        assert!(!is_ambiguous_lan_error("LAN lock sibuk (pre-send, fast-fallback to Cloud)"));
        assert!(!is_ambiguous_lan_error("Timeout kirim SESS_KEY_NEG_START"));
        assert!(!is_ambiguous_lan_error("Handshake SESS_KEY_NEG_RESP v3.4 gagal: Timeout baca respon LAN v3.4"));
        assert!(!is_ambiguous_lan_error("Timeout respon handshake v3.5"));

        // Post-send errors MUST remain ambiguous so read-only probe prevents double-ON
        assert!(is_ambiguous_lan_error("Timeout baca respon LAN v3.4"));
        assert!(is_ambiguous_lan_error("Respon target Tuya v3.4 tidak diterima"));
        assert!(is_ambiguous_lan_error("LAN control budget exceeded (fast-fallback to Cloud)"));
        assert!(is_ambiguous_lan_error("Timeout kirim perintah LAN v3.4"));
        assert!(is_ambiguous_lan_error("Tidak ada respon valid dari Tuya v3.5"));

        // 0-RTT fast switch_code defaults cleanly to switch_1 without Cloud GET
        let uncached_dev = TuyaDeviceRecord {
            id: "dev_fast_code_ut".into(),
            name: "Pengering Fast".into(),
            ..Default::default()
        };
        assert_eq!(fast_switch_code_for_device(&uncached_dev), "switch_1");
        let explicit_dev = TuyaDeviceRecord {
            switch_code: "switch".into(),
            ..uncached_dev
        };
        assert_eq!(fast_switch_code_for_device(&explicit_dev), "switch");
    }

    #[test]
    fn test_start_dryer_local_does_not_deadlock_behind_held_mutex() {
        let rt = tokio::runtime::Builder::new_current_thread()
            .enable_all()
            .build()
            .unwrap();
        rt.block_on(async {
            let dev = TuyaDeviceRecord {
                id: "dev_mutex_bound_ut".into(),
                name: "Pengering Mutex".into(),
                local_key: "0123456789abcdef".into(),
                local_ip: "192.168.18.250".into(),
                version: "3.4".into(),
                category: "cz".into(),
                ..Default::default()
            };
            let lock = device_lan_mutex(&dev.id);
            let _held = lock.lock().await;
            let started = Instant::now();
            let err = start_dryer_local(&dev, 45)
                .await
                .expect_err("must fast-fail when mutex is held by slow background task");
            let elapsed = started.elapsed();
            assert!(
                elapsed < Duration::from_millis(900),
                "start_dryer_local blocked too long ({elapsed:?}) waiting for held LAN mutex!"
            );
            assert!(
                !is_ambiguous_lan_error(&err),
                "lock-wait failure must be pre-send (non-ambiguous), got: {err}"
            );
        });
    }

    #[test]
    fn test_audit_fixes_dp_error_iot03_preservation_swapped_rebind_and_busy_poll() {
        // 1. MEDIUM-4: is_cloud_dp_code_error rejects broad substrings like "endpoint", "status code 429",
        //    "command execution timeout" while accepting real DP mismatch code 2008/2009.
        assert!(is_cloud_dp_code_error(&json!({
            "success": false,
            "code": 2008,
            "msg": "command or value not support"
        })));
        assert!(!is_cloud_dp_code_error(&json!({
            "success": false,
            "code": 1004,
            "msg": "invalid endpoint"
        })));
        assert!(!is_cloud_dp_code_error(&json!({
            "success": false,
            "code": 429,
            "msg": "status code 429 rate limited"
        })));
        assert!(!is_cloud_dp_code_error(&json!({
            "success": false,
            "code": 500,
            "msg": "command execution timeout"
        })));

        // 2. MEDIUM-8: truncated v3.1/v3.3 reply is ambiguous; decryption/CRC errors are transport errors.
        assert!(is_ambiguous_lan_error("Respon LAN v3.3 terlalu pendek"));
        assert!(is_ambiguous_lan_error("Respon LAN v3.1 terlalu pendek"));
        assert!(!is_ambiguous_lan_error("Payload SESS_KEY_NEG_RESP v3.4 terlalu pendek"));
        assert!(is_transport_error("Dekripsi AES-GCM v3.5 gagal"));
        assert!(is_transport_error("CRC32 LAN Tuya tidak cocok"));

        // 3. HIGH-3: Swapped legacy rows (name swapped, url keeps physical plug alias) MUST rebind
        //    to their original physical plug via `m.url` first without inverting!
        let conn = rusqlite::Connection::open_in_memory().unwrap();
        database::init_db_on(&conn).unwrap();
        conn.execute(
            "INSERT INTO machines (name, url, key, machine_type, provider, external_id, is_active, sort_order) \
             VALUES ('Pengering 2', 'Pengering_1', 'pengering', 'pengering', 'manual', NULL, 1, 1)",
            [],
        )
        .unwrap();
        conn.execute(
            "INSERT INTO machines (name, url, key, machine_type, provider, external_id, is_active, sort_order) \
             VALUES ('Pengering 1', 'Pengering_2', 'pengering', 'pengering', 'manual', NULL, 1, 2)",
            [],
        )
        .unwrap();
        let plugs = vec![
            TuyaDeviceRecord {
                id: "phys-plug-1".into(),
                name: "Pengering 1".into(),
                category: "cz".into(),
                ..Default::default()
            },
            TuyaDeviceRecord {
                id: "phys-plug-2".into(),
                name: "Pengering 2".into(),
                category: "cz".into(),
                ..Default::default()
            },
        ];
        assert_eq!(rebind_existing_cz_devices_with_conn(&conn, &plugs), 2);
        let rows = database::get_all_machines_with_conn(&conn);
        let row_p2 = rows.iter().find(|m| m.name == "Pengering 2").unwrap();
        let row_p1 = rows.iter().find(|m| m.name == "Pengering 1").unwrap();
        assert_eq!(row_p2.external_id.as_deref(), Some("phys-plug-1"));
        assert_eq!(row_p1.external_id.as_deref(), Some("phys-plug-2"));

        // 4. HIGH-1 & HIGH-2: code 2008 on /v1.0/iot-03/ MUST NOT flip IOT03_CMD_SUPPORTED=false;
        //    and BusyOrYielded on held LAN mutex MUST NOT increment lan_failures!
        let rt = tokio::runtime::Builder::new_current_thread()
            .enable_all()
            .build()
            .unwrap();
        rt.block_on(async {
            // HIGH-2 busy poll test
            let busy_dev = TuyaDeviceRecord {
                id: "dev_busy_lan_ut".into(),
                name: "Pengering Busy".into(),
                local_key: "0123456789abcdef".into(),
                local_ip: "192.168.18.251".into(),
                version: "3.4".into(),
                category: "cz".into(),
                ..Default::default()
            };
            let lock = device_lan_mutex(&busy_dev.id);
            let _held = lock.lock().await;
            let poll = get_dryer_status_local(&busy_dev).await;
            assert!(matches!(poll, LocalStatusPoll::BusyOrYielded));

            // HIGH-1 send_cloud_commands preserves IOT03_CMD_SUPPORTED on code 2008
            let listener = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
            let port = listener.local_addr().unwrap().port();
            let srv = tokio::spawn(async move {
                let (mut sock, _) = listener.accept().await.unwrap();
                let mut buf = [0u8; 2048];
                let _ = sock.read(&mut buf).await;
                let body = r#"{"success":false,"code":2008,"msg":"command or value not support"}"#;
                let resp = format!(
                    "HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nContent-Length: {}\r\nConnection: close\r\n\r\n{}",
                    body.len(),
                    body
                );
                let _ = sock.write_all(resp.as_bytes()).await;
            });
            let _global_guard = CLOUD_GLOBAL_TEST_LOCK
                .lock()
                .unwrap_or_else(|e| e.into_inner());
            let prev_iot03 = IOT03_CMD_SUPPORTED.swap(true, Ordering::Relaxed);
            let client = shared_http_client().unwrap();
            let creds = TuyaCredentials {
                access_id: "ut_id".into(),
                access_secret: "ut_sec".into(),
                app_uid: "ut_uid".into(),
                endpoint: format!("http://127.0.0.1:{port}"),
            };
            let res = send_cloud_commands(
                client,
                &creds,
                "tok_ut",
                "dev_2008_ut",
                &json!({"commands": [{"code": "switch_1", "value": true}]}),
            )
            .await
            .unwrap();
            assert_eq!(res["code"], 2008);
            assert!(
                IOT03_CMD_SUPPORTED.load(Ordering::Relaxed),
                "code 2008 DP mismatch MUST NOT permanently disable IOT03_CMD_SUPPORTED!"
            );
            IOT03_CMD_SUPPORTED.store(prev_iot03, Ordering::Relaxed);
            srv.await.unwrap();
        });
    }

    #[test]
    fn test_cloud_quota_backoff_never_skips_lan_and_throttles_cloud_polls() {
        let _global_guard = CLOUD_GLOBAL_TEST_LOCK
            .lock()
            .unwrap_or_else(|e| e.into_inner());
        // 1. Quota/trial detection matches 28841004 & plan-expired msgs while NEVER false-positiving
        //    on normal transient token/clock expiry (1010/1011/1013) or plain 28841002 iot-03 fallback!
        assert!(is_cloud_quota_or_expired_error(&json!({
            "success": false,
            "code": 28841004,
            "msg": "IoT Core trial quota is exhausted."
        })));
        assert!(is_cloud_quota_or_expired_error(&json!({
            "success": false,
            "code": 28841002,
            "msg": "No permissions. Your subscription to cloud development plan has expired."
        })));
        assert!(!is_cloud_quota_or_expired_error(&json!({
            "success": false,
            "code": 28841002,
            "msg": "No permissions"
        })));
        assert!(!is_cloud_quota_or_expired_error(&json!({
            "success": false,
            "code": 1010,
            "msg": "token is expired"
        })));
        assert!(!is_cloud_quota_or_expired_error(&json!({
            "success": false,
            "code": 1013,
            "msg": "request time is expired"
        })));
        assert!(!is_cloud_quota_or_expired_msg("Tuya Auth Error (code 1010): token is expired"));
        assert!(is_cloud_quota_or_expired_msg("Tuya Auth Error (code 28841004): IoT Core trial quota is exhausted."));

        // 1b. Post-send LAN write/decrypt/parse errors MUST be ambiguous (prevent double-ON), while
        //     v3.5 handshake decrypt stays pre-send (non-ambiguous).
        assert!(is_ambiguous_lan_error("Gagal kirim perintah LAN v3.4: broken pipe"));
        assert!(is_ambiguous_lan_error("Tulis perintah v3.5 gagal: reset"));
        assert!(is_ambiguous_lan_error("Dekripsi AES-GCM v3.5 gagal"));
        assert!(is_ambiguous_lan_error("Parse JSON v3.4 gagal: eof"));
        assert!(!is_ambiguous_lan_error("Handshake v3.5 gagal: Dekripsi AES-GCM v3.5 gagal"));

        // 2. When Cloud quota backoff is active OR Cloud creds are unconfigured, LAN is NEVER skipped!
        let dev_id = "dev_quota_lan_override_ut";
        clear_cloud_quota_backoff();
        record_lan_health(dev_id, true);
        record_lan_health(dev_id, false);
        record_lan_health(dev_id, false);
        assert!(
            should_skip_lan_fast_path(dev_id),
            "normal LAN cooldown should engage after 2 failures when Cloud is healthy"
        );
        assert!(
            !should_skip_lan_fast_path_with_creds(dev_id, &TuyaCredentials::default()),
            "LAN-only setup without Cloud credentials MUST NEVER skip LAN!"
        );
        record_cloud_quota_exhausted("IoT Core trial quota is exhausted.");
        assert!(
            !should_skip_lan_fast_path(dev_id),
            "LAN MUST NEVER be skipped when Tuya Cloud trial/quota is exhausted!"
        );

        // 3. Smart Cloud poll rate limiter enforces 90s idle / 30s active intervals
        let poll_id = "dev_cloud_throttle_ut";
        CLOUD_LAST_POLL_AT
            .lock()
            .unwrap_or_else(|e| e.into_inner())
            .remove(poll_id);
        assert!(should_allow_cloud_poll(
            poll_id,
            Duration::from_secs(TUYA_CLOUD_POLL_IDLE_SECS)
        ));
        mark_cloud_poll_now(poll_id);
        assert!(!should_allow_cloud_poll(
            poll_id,
            Duration::from_secs(TUYA_CLOUD_POLL_IDLE_SECS)
        ));
        assert!(!should_allow_cloud_poll(
            poll_id,
            Duration::from_secs(TUYA_CLOUD_POLL_ACTIVE_SECS)
        ));

        // 4. fetch_cloud_device_status aborts after 1 hit on code 28841004 (no wasted 2nd iot-03 hit!)
        let rt = tokio::runtime::Builder::new_current_thread()
            .enable_all()
            .build()
            .unwrap();
        rt.block_on(async {
            clear_cloud_quota_backoff();
            LEGACY_STATUS_SUPPORTED.store(true, Ordering::Relaxed);
            let listener = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
            let port = listener.local_addr().unwrap().port();
            let hits = std::sync::Arc::new(std::sync::atomic::AtomicUsize::new(0));
            let hits_srv = std::sync::Arc::clone(&hits);
            let srv = tokio::spawn(async move {
                if let Ok((mut sock, _)) = listener.accept().await {
                    hits_srv.fetch_add(1, Ordering::SeqCst);
                    let mut buf = [0u8; 2048];
                    let _ = sock.read(&mut buf).await;
                    let body = r#"{"success":false,"code":28841004,"msg":"IoT Core trial quota is exhausted."}"#;
                    let resp = format!(
                        "HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nContent-Length: {}\r\nConnection: close\r\n\r\n{}",
                        body.len(),
                        body
                    );
                    let _ = sock.write_all(resp.as_bytes()).await;
                }
            });
            let client = shared_http_client().unwrap();
            let creds = TuyaCredentials {
                access_id: "ut_id".into(),
                access_secret: "ut_sec".into(),
                app_uid: "ut_uid".into(),
                endpoint: format!("http://127.0.0.1:{port}"),
            };
            let res = fetch_cloud_device_status(client, &creds, "tok_ut", "dev_quota_stop_ut")
                .await
                .unwrap();
            assert_eq!(res["code"], 28841004);
            assert!(cloud_quota_backoff_reason().is_some());
            assert_eq!(hits.load(Ordering::SeqCst), 1, "must NOT fire a 2nd Cloud GET after 28841004!");
            srv.await.unwrap();

            // 5. invalidate_all_token_cache clears quota backoff + poll throttle cleanly for new account
            invalidate_all_token_cache().await;
            assert!(cloud_quota_backoff_reason().is_none());
            assert!(should_allow_cloud_poll(
                poll_id,
                Duration::from_secs(TUYA_CLOUD_POLL_IDLE_SECS)
            ));
        });

        // Cleanup runtime maps
        TUYA_RUNTIME_STATE
            .lock()
            .unwrap_or_else(|e| e.into_inner())
            .remove(dev_id);
        CLOUD_LAST_POLL_AT
            .lock()
            .unwrap_or_else(|e| e.into_inner())
            .remove(poll_id);
        clear_cloud_quota_backoff();
    }
}
