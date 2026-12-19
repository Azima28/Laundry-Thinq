//! LG ThinQ Official PAT API client, persistent cache, smart 5-stage polling,
//! degraded auto-bypass, and offline timer fallback (1:1 clone of `lg_manager.py`).

use super::{config, database, debug_manager, machine_manager, sse_manager, tuya_manager};
use base64::{engine::general_purpose::URL_SAFE_NO_PAD, Engine as _};
use chrono::{Duration as ChronoDuration, Local};
use reqwest::header::{HeaderMap, HeaderValue, AUTHORIZATION};
use serde::{Deserialize, Serialize};
use serde_json::{json, Map, Value};
use std::collections::{HashMap, HashSet};
use std::path::PathBuf;
use std::sync::atomic::{AtomicBool, AtomicU32, Ordering};
use std::sync::{LazyLock, Mutex, OnceLock};
use std::time::{Duration, Instant, SystemTime, UNIX_EPOCH};
use uuid::Uuid;

pub const LG_API_KEY: &str = "v6GFvkweNo7DK7yD3ylIZ9w52aKBU0eJ7wLXkSR3";
pub const LG_CLIENT_ID: &str = "laundry-app-desktop-client";
pub const LG_SERVICE_PHASE: &str = "OP";
pub const LG_DEFAULT_API_SERVER: &str = "https://api-kic.lgthinq.com";
pub const MAX_FAILURES_BEFORE_DEGRADED: u32 = 10;
pub const COMPLETION_DEDUPE_SECONDS: f64 = 300.0;

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
pub struct PatDeviceInfo {
    #[serde(rename = "deviceId", alias = "id")]
    pub id: String,
    #[serde(rename = "alias", alias = "name")]
    pub name: String,
    #[serde(rename = "deviceType", alias = "device_type", default)]
    pub device_type: String,
}

#[derive(Debug, Clone, Default)]
struct CompletionRecord {
    last_log: f64,
    was_completed: bool,
    has_seen_initial_poll: bool,
}

fn should_emit_completion_log(rec: &mut CompletionRecord, is_run_completed: bool, now: f64) -> bool {
    // Suppress stale END/COMPLETED state already present on the very first poll after startup
    // so restarting the app never logs fake duplicate completion rows into ML_LOG / DB.
    if !rec.has_seen_initial_poll {
        rec.has_seen_initial_poll = true;
        rec.was_completed = is_run_completed;
        return false;
    }
    let trigger = is_run_completed
        && !rec.was_completed
        && (now - rec.last_log) > COMPLETION_DEDUPE_SECONDS;
    if trigger {
        rec.last_log = now;
    }
    rec.was_completed = is_run_completed;
    trigger
}

fn compute_scan_retry_backoff(status_code: u16) -> f64 {
    match status_code {
        // Invalid PAT / unauthorized / rate-limit must NOT re-spam /devices every 15s.
        401 | 403 | 429 => 300.0,
        _ => 15.0,
    }
}

fn cap_poll_interval_for_active_booking(
    base_interval: u64,
    post_status_ready: &str,
    saw_running: bool,
    is_run_completed: bool,
    cust_name: &str,
) -> u64 {
    let has_cust = !cust_name.is_empty() && !matches!(cust_name, "-" | "None" | "null");
    if post_status_ready == "unready" && !saw_running && !is_run_completed && has_cust {
        base_interval.min(30)
    } else {
        base_interval
    }
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct ParsedThinqState {
    pub state: String,
    pub run_state: String,
    pub remain_time: String,
    pub raw_remain_time: String,
    pub fallback_remain_secs: Option<i64>,
    pub is_run_completed: bool,
    pub raw_state_str: String,
}

static DISCOVERED_DEVICES: LazyLock<Mutex<Vec<String>>> = LazyLock::new(|| Mutex::new(Vec::new()));
static PAT_DEVICES_CACHE: LazyLock<Mutex<Option<Vec<PatDeviceInfo>>>> =
    LazyLock::new(|| Mutex::new(None));
static LAST_SCAN_ATTEMPT_TIME: LazyLock<Mutex<f64>> = LazyLock::new(|| Mutex::new(0.0));
static COMPLETION_TRACKER: LazyLock<Mutex<HashMap<String, CompletionRecord>>> =
    LazyLock::new(|| Mutex::new(HashMap::new()));
static PER_MACHINE_NEXT_POLL: LazyLock<Mutex<HashMap<String, f64>>> =
    LazyLock::new(|| Mutex::new(HashMap::new()));
static PER_MACHINE_FAIL_STREAK: LazyLock<Mutex<HashMap<String, u32>>> =
    LazyLock::new(|| Mutex::new(HashMap::new()));
static ROUTE_SERVER_CACHE: LazyLock<Mutex<HashMap<String, (String, Instant)>>> =
    LazyLock::new(|| Mutex::new(HashMap::new()));

const LG_ROUTE_CACHE_TTL_SECS: u64 = 3600;
const LG_OFFLINE_FALLBACK_THRESHOLD: u32 = 2;

static CONSECUTIVE_FAILURES: AtomicU32 = AtomicU32::new(0);
static THINQ_DEGRADED: AtomicBool = AtomicBool::new(false);
static LG_TASK_RUNNING: AtomicBool = AtomicBool::new(false);

fn should_enter_lg_offline_fallback(streak: u32, is_rate_limit: bool) -> bool {
    is_rate_limit || streak >= LG_OFFLINE_FALLBACK_THRESHOLD
}

fn handle_pat_poll_failure(
    target_name: &str,
    status_ready: &str,
    is_rate_limit: bool,
    current_time: f64,
    err_detail: Option<&str>,
) {
    let mut streak_guard = PER_MACHINE_FAIL_STREAK.lock().unwrap_or_else(|e| e.into_inner());
    let streak = streak_guard.get(target_name).copied().unwrap_or(0).saturating_add(1);
    streak_guard.insert(target_name.to_string(), streak);
    drop(streak_guard);

    if !is_rate_limit {
        register_failure();
        if streak >= LG_OFFLINE_FALLBACK_THRESHOLD {
            ROUTE_SERVER_CACHE
                .lock()
                .unwrap_or_else(|e| e.into_inner())
                .clear();
        }
    }

    let use_fallback = should_enter_lg_offline_fallback(streak, is_rate_limit);
    let next_delay: f64 = if is_rate_limit {
        debug_manager::log_stdout(&format!(
            "[LG PAT] Rate limit/quota reached on {target_name}, backing off 300s (5 menit) to recover API quota..."
        ));
        300.0
    } else if use_fallback {
        if let Some(err) = err_detail {
            debug_manager::log_stdout(&format!(
                "[LG PAT] Error polling {target_name} (streak {streak}): {err}"
            ));
        }
        30.0
    } else {
        if let Some(err) = err_detail {
            debug_manager::log_stdout(&format!(
                "[LG PAT] Transient glitch polling {target_name} (1/{LG_OFFLINE_FALLBACK_THRESHOLD}, retry in 10s): {err}"
            ));
        }
        10.0
    };

    if use_fallback {
        let cust_name = get_customer_name(target_name).unwrap_or_else(|| "-".to_string());
        if !update_running_machine_fallback(target_name, status_ready, &cust_name)
            && sse_manager::get_latest_state(target_name).is_none()
        {
            let idle = format!("{target_name}|Ready|Idle|--:--|-|-|0|-");
            sse_manager::update_and_broadcast(target_name, &idle);
        }
    } else if sse_manager::get_latest_state(target_name).is_none() {
        let idle = format!("{target_name}|Ready|Idle|--:--|-|-|0|-");
        sse_manager::update_and_broadcast(target_name, &idle);
    }

    PER_MACHINE_NEXT_POLL
        .lock()
        .unwrap_or_else(|e| e.into_inner())
        .insert(target_name.to_string(), current_time + next_delay);
}

fn reset_machine_fail_streak(target_name: &str) {
    PER_MACHINE_FAIL_STREAK
        .lock()
        .unwrap_or_else(|e| e.into_inner())
        .insert(target_name.to_string(), 0);
}

fn now_unix_secs() -> f64 {
    SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .map(|d| d.as_secs_f64())
        .unwrap_or(0.0)
}

fn shared_http_client() -> Result<&'static reqwest::Client, String> {
    static CLIENT: OnceLock<reqwest::Client> = OnceLock::new();
    if let Some(c) = CLIENT.get() {
        return Ok(c);
    }
    let built = reqwest::Client::builder()
        .timeout(Duration::from_secs(12))
        .pool_idle_timeout(Duration::from_secs(15))
        .tcp_keepalive(Duration::from_secs(15))
        .build()
        .map_err(|e| format!("HTTP client error: {e}"))?;
    let _ = CLIENT.set(built);
    Ok(CLIENT.get().expect("LG HTTP client initialized"))
}

/// Path to `%APPDATA%\SmartLaundry\thinq_devices_cache.json`.
pub fn lg_cache_file_path() -> PathBuf {
    config::resolve_appdata_file("thinq_devices_cache.json", None)
}

/// Generates a URL-safe Base64 UUID4 message ID without `=` padding matching `lg_manager.py`.
pub fn get_message_id() -> String {
    let raw = Uuid::new_v4();
    URL_SAFE_NO_PAD.encode(raw.as_bytes())
}

/// Builds official LG ThinQ PAT headers (`Authorization`, `x-message-id`, `x-country`, `x-client-id`, `x-service-phase`, `x-api-key`).
pub fn get_pat_headers(pat: &str, country: &str) -> HeaderMap {
    let mut headers = HeaderMap::new();
    if let Ok(v) = HeaderValue::from_str(&format!("Bearer {}", pat.trim())) {
        headers.insert(AUTHORIZATION, v);
    }
    if let Ok(v) = HeaderValue::from_str(&get_message_id()) {
        headers.insert("x-message-id", v);
    }
    let cc = if country.trim().is_empty() {
        "ID"
    } else {
        country.trim()
    };
    if let Ok(v) = HeaderValue::from_str(cc) {
        headers.insert("x-country", v);
    }
    headers.insert("x-client-id", HeaderValue::from_static(LG_CLIENT_ID));
    headers.insert("x-service-phase", HeaderValue::from_static(LG_SERVICE_PHASE));
    headers.insert("x-api-key", HeaderValue::from_static(LG_API_KEY));
    headers
}

fn build_route_headers(country: &str) -> HeaderMap {
    let mut headers = HeaderMap::new();
    if let Ok(v) = HeaderValue::from_str(&get_message_id()) {
        headers.insert("x-message-id", v);
    }
    let cc = if country.trim().is_empty() {
        "ID"
    } else {
        country.trim()
    };
    if let Ok(v) = HeaderValue::from_str(cc) {
        headers.insert("x-country", v);
    }
    headers.insert("x-service-phase", HeaderValue::from_static(LG_SERVICE_PHASE));
    headers.insert("x-api-key", HeaderValue::from_static(LG_API_KEY));
    headers
}

async fn resolve_route_server(client: &reqwest::Client, country: &str) -> String {
    let default_server = LG_DEFAULT_API_SERVER.to_string();
    let cc_key = if country.trim().is_empty() {
        "ID".to_string()
    } else {
        country.trim().to_uppercase()
    };
    {
        let guard = ROUTE_SERVER_CACHE.lock().unwrap_or_else(|e| e.into_inner());
        if let Some((srv, fetched_at)) = guard.get(&cc_key) {
            if fetched_at.elapsed() < Duration::from_secs(LG_ROUTE_CACHE_TTL_SECS) {
                return srv.clone();
            }
        }
    }

    let res = client
        .get(format!("{default_server}/route"))
        .headers(build_route_headers(country))
        .timeout(Duration::from_secs(5))
        .send()
        .await;

    match res {
        Ok(resp) if resp.status().is_success() => {
            if let Ok(val) = resp.json::<Value>().await {
                if let Some(resolved) = val
                    .get("response")
                    .and_then(|r| r.get("apiServer"))
                    .and_then(Value::as_str)
                    .map(|s| s.trim_end_matches('/').to_string())
                    .filter(|s| !s.is_empty())
                {
                    ROUTE_SERVER_CACHE
                        .lock()
                        .unwrap_or_else(|e| e.into_inner())
                        .insert(cc_key, (resolved.clone(), Instant::now()));
                    return resolved;
                }
            }
            default_server
        }
        Ok(_) => default_server,
        Err(err) => {
            debug_manager::log_stdout(&format!("[LG PAT] Route API warning: {err}"));
            default_server
        }
    }
}

fn get_customer_name(target_name: &str) -> Option<String> {
    machine_manager::get_customer_info(target_name)
        .and_then(|info| info.name)
        .filter(|s| !s.is_empty())
}

/// Returns whether LG ThinQ connectivity is currently marked degraded (>= 10 failures).
pub fn is_thinq_degraded() -> bool {
    THINQ_DEGRADED.load(Ordering::SeqCst)
}

/// Returns the current consecutive LG API failure count.
pub fn consecutive_failure_count() -> u32 {
    CONSECUTIVE_FAILURES.load(Ordering::SeqCst)
}

/// Resets failure counter and degraded status after a successful LG ThinQ API response.
/// When recovering from an outage/degraded state, clears `PER_MACHINE_NEXT_POLL` so ALL
/// washers immediately refresh live ThinQ telemetry instead of staying on `Running (Offline)`.
pub fn register_success() {
    let prev_failures = CONSECUTIVE_FAILURES.swap(0, Ordering::SeqCst);
    let was_degraded = THINQ_DEGRADED.swap(false, Ordering::SeqCst);
    if was_degraded || prev_failures >= LG_OFFLINE_FALLBACK_THRESHOLD {
        PER_MACHINE_NEXT_POLL
            .lock()
            .unwrap_or_else(|e| e.into_inner())
            .clear();
        PER_MACHINE_FAIL_STREAK
            .lock()
            .unwrap_or_else(|e| e.into_inner())
            .clear();
        debug_manager::log_stdout(
            "[LG] ThinQ connection recovered! Cleared poll backoff so all washers refresh immediately.",
        );
    }
}

/// Increments failure counter and activates degraded auto-bypass once `MAX_FAILURES_BEFORE_DEGRADED` is reached.
pub fn register_failure() {
    let failures = CONSECUTIVE_FAILURES.fetch_add(1, Ordering::SeqCst) + 1;
    if failures >= MAX_FAILURES_BEFORE_DEGRADED {
        if !THINQ_DEGRADED.swap(true, Ordering::SeqCst) {
            debug_manager::log_stdout(&format!(
                "[LG] ThinQ connection degraded! Reached {failures} failures."
            ));
        }
    }
}

/// Clears per-machine smart-poll backoff and failure streak for a renamed/deleted sensor key
/// so swapped/renamed washers never inherit another machine's stale poll backoff.
pub fn clear_machine_poll_state(entity_id: &str) {
    let norm = entity_id.trim().replace(' ', "_").to_lowercase();
    if norm.is_empty() {
        return;
    }
    {
        let mut guard = PER_MACHINE_NEXT_POLL
            .lock()
            .unwrap_or_else(|e| e.into_inner());
        guard.retain(|k, _| k.trim().replace(' ', "_").to_lowercase() != norm);
    }
    {
        let mut guard = PER_MACHINE_FAIL_STREAK
            .lock()
            .unwrap_or_else(|e| e.into_inner());
        guard.retain(|k, _| k.trim().replace(' ', "_").to_lowercase() != norm);
    }
}

/// Forces the next smart poll for `entity_id` to run after `delay_seconds`.
pub fn set_next_poll_time(entity_id: &str, delay_seconds: u64) {
    let next_ts = now_unix_secs() + (delay_seconds as f64);
    let mut guard = PER_MACHINE_NEXT_POLL
        .lock()
        .unwrap_or_else(|e| e.into_inner());
    guard.insert(entity_id.to_string(), next_ts);
    debug_manager::log_stdout(&format!(
        "[SmartPoll] Force next poll for {entity_id} in {delay_seconds}s"
    ));
}

fn load_cached_pat_devices_inner() -> Vec<PatDeviceInfo> {
    if let Ok(guard) = PAT_DEVICES_CACHE.lock() {
        if let Some(ref cached) = *guard {
            if !cached.is_empty() {
                return cached.clone();
            }
        }
    }

    let cache_path = lg_cache_file_path();
    if cache_path.exists() {
        if let Ok(raw) = std::fs::read_to_string(&cache_path) {
            match serde_json::from_str::<Value>(&raw) {
                Ok(Value::Array(arr)) if !arr.is_empty() => {
                    let loaded = parse_cached_device_array(&arr);
                    if !loaded.is_empty() {
                        set_cached_devices(&loaded);
                        let names = get_discovered_devices();
                        debug_manager::log_stdout(&format!(
                            "[LG PAT] Loaded {} devices from persistent cache: {:?}",
                            loaded.len(),
                            names
                        ));
                        return loaded;
                    }
                }
                Ok(Value::Object(obj)) => {
                    if let Some(arr) = obj.get("devices").and_then(Value::as_array) {
                        let loaded = parse_cached_device_array(arr);
                        if !loaded.is_empty() {
                            set_cached_devices(&loaded);
                            return loaded;
                        }
                    }
                }
                Ok(_) => {}
                Err(err) => {
                    debug_manager::log_stdout(&format!("[LG PAT] Error loading device cache: {err}"))
                }
            }
        }
    }

    // Fallback to database registered LG ThinQ machines with real external_id if cache file not yet present
    let db_machines = database::get_all_machines();
    let loaded: Vec<PatDeviceInfo> = db_machines
        .into_iter()
        .filter(|m| is_lg_db_machine(m))
        .filter_map(|m| {
            let ext = m.external_id.as_deref().map(str::trim).unwrap_or("");
            if ext.is_empty() {
                return None;
            }
            let display_name = if !m.name.trim().is_empty() {
                m.name.trim().to_string()
            } else {
                m.url.clone()
            };
            Some(PatDeviceInfo {
                id: ext.to_string(),
                name: display_name,
                device_type: if m.machine_type.eq_ignore_ascii_case("pengering") {
                    "DEVICE_DRYER".to_string()
                } else {
                    "DEVICE_WASHER".to_string()
                },
            })
        })
        .collect();

    if !loaded.is_empty() {
        set_cached_devices(&loaded);
        let names = get_discovered_devices();
        debug_manager::log_stdout(&format!(
            "[LG PAT] Initialized {} devices from database: {:?}",
            loaded.len(),
            names
        ));
    }
    loaded
}

fn parse_cached_device_array(arr: &[Value]) -> Vec<PatDeviceInfo> {
    arr.iter()
        .filter_map(|d| {
            let info = d.get("deviceInfo");
            let id = d
                .get("deviceId")
                .or_else(|| d.get("id"))
                .and_then(Value::as_str)?
                .to_string();
            let name = info
                .and_then(|i| i.get("alias"))
                .or_else(|| d.get("alias"))
                .or_else(|| d.get("name"))
                .and_then(Value::as_str)
                .unwrap_or("LG_Device")
                .to_string();
            let device_type = info
                .and_then(|i| i.get("deviceType"))
                .or_else(|| d.get("deviceType"))
                .or_else(|| d.get("device_type"))
                .and_then(Value::as_str)
                .unwrap_or("WASHER")
                .to_string();
            Some(PatDeviceInfo {
                id,
                name,
                device_type,
            })
        })
        .collect()
}

fn set_cached_devices(devices: &[PatDeviceInfo]) {
    {
        let mut guard = PAT_DEVICES_CACHE.lock().unwrap_or_else(|e| e.into_inner());
        *guard = Some(devices.to_vec());
    }
    // Keep DISCOVERED_DEVICES aligned with canonical DB display names (including POS renames)
    // whenever active LG machines exist in SQLite; fall back to cloud aliases only if DB has none.
    let db_machines = database::get_all_machines();
    let db_lg_names: Vec<String> = db_machines
        .iter()
        .filter(|m| m.is_active && is_lg_db_machine(m))
        .map(resolve_lg_target_from_db)
        .filter(|t| !t.is_empty())
        .fold(Vec::new(), |mut acc, name| {
            if !acc.iter().any(|existing| existing.eq_ignore_ascii_case(&name)) {
                acc.push(name);
            }
            acc
        });
    let names: Vec<String> = if !db_lg_names.is_empty() {
        db_lg_names
    } else {
        devices.iter().map(|d| d.name.replace(' ', "_")).collect()
    };
    {
        let mut guard = DISCOVERED_DEVICES.lock().unwrap_or_else(|e| e.into_inner());
        *guard = names;
    }
}

fn save_cached_pat_devices(devices: &[PatDeviceInfo]) {
    if devices.is_empty() {
        return;
    }
    let path = lg_cache_file_path();
    let payload: Vec<Value> = devices
        .iter()
        .map(|d| {
            json!({
                "deviceId": d.id,
                "alias": d.name,
                "deviceType": d.device_type,
            })
        })
        .collect();
    match serde_json::to_string_pretty(&payload) {
        Ok(serialized) => {
            if let Err(err) = std::fs::write(&path, serialized) {
                debug_manager::log_stdout(&format!("[LG PAT] Error saving device cache: {err}"));
            } else {
                debug_manager::log_stdout(&format!(
                    "[LG PAT] Saved {} devices to persistent cache.",
                    devices.len()
                ));
            }
        }
        Err(err) => {
            debug_manager::log_stdout(&format!("[LG PAT] Error serializing device cache: {err}"))
        }
    }
}

/// Automatically synchronizes discovered LG ThinQ devices into the SQLite `machines` table
/// using immutable `(provider='lg_thinq', external_id)` and official `deviceType`.
pub fn auto_register_machines(devices_info: &[PatDeviceInfo]) {
    let Ok(conn) = database::get_db_connection() else {
        debug_manager::log_stdout("[LG] Error auto-registering machines: DB connection failed");
        return;
    };
    let entries: Vec<(&str, &str, &str)> = devices_info
        .iter()
        .map(|d| (d.id.as_str(), d.name.as_str(), d.device_type.as_str()))
        .collect();
    let _changed = database::sync_thinq_machines_with_conn(&conn, &entries);
    reload_devices_from_db();
}

/// Returns the list of discovered LG ThinQ machine entity IDs (`Name_With_Underscores`).
pub fn get_discovered_devices() -> Vec<String> {
    DISCOVERED_DEVICES
        .lock()
        .unwrap_or_else(|e| e.into_inner())
        .clone()
}

/// Returns the list of manual dryer names configured under `dryer_triggers`.
pub fn get_manual_dryers() -> Vec<String> {
    load_dryer_triggers().into_keys().collect()
}

/// Loads `machine_triggers` map from `config.json`.
pub fn load_triggers() -> HashMap<String, String> {
    let cfg = load_lg_config();
    cfg.get("machine_triggers")
        .and_then(Value::as_object)
        .map(|obj| {
            obj.iter()
                .filter_map(|(k, v)| v.as_str().map(|s| (k.clone(), s.to_string())))
                .collect()
        })
        .unwrap_or_default()
}

/// Loads `dryer_triggers` map from `config.json`.
pub fn load_dryer_triggers() -> HashMap<String, String> {
    let cfg = load_lg_config();
    cfg.get("dryer_triggers")
        .and_then(Value::as_object)
        .map(|obj| {
            obj.iter()
                .filter_map(|(k, v)| v.as_str().map(|s| (k.clone(), s.to_string())))
                .collect()
        })
        .unwrap_or_default()
}

/// Looks up the trigger URL for a machine across `dryer_triggers` then `machine_triggers`.
pub fn get_trigger_url(device_name: &str) -> Option<String> {
    let dryers = load_dryer_triggers();
    if let Some(url) = dryers.get(device_name) {
        return (!url.is_empty()).then(|| url.clone());
    }
    let triggers = load_triggers();
    triggers
        .get(device_name)
        .filter(|u| !u.is_empty())
        .cloned()
}

/// Persists `machine_triggers` to `config.json`.
pub fn save_triggers(triggers: &HashMap<String, String>) -> bool {
    let mut cfg = load_lg_config();
    let mut map = Map::new();
    for (k, v) in triggers {
        map.insert(k.clone(), Value::String(v.clone()));
    }
    if let Some(obj) = cfg.as_object_mut() {
        obj.insert("machine_triggers".to_string(), Value::Object(map));
    }
    save_lg_config(&cfg)
}

/// Ensures every discovered machine has an entry in `machine_triggers`.
pub fn sync_triggers(devices: &[String]) -> HashMap<String, String> {
    let mut triggers = load_triggers();
    let mut updated = false;
    for device in devices {
        if !triggers.contains_key(device) {
            triggers.insert(device.clone(), String::new());
            updated = true;
        }
    }
    if updated {
        save_triggers(&triggers);
        debug_manager::log_stdout("[LG] config.json triggers updated with new devices");
    }
    triggers
}

/// Loads LG/global config from `config.json`, returning defaults when empty.
pub fn load_lg_config() -> Value {
    let cfg = config::get_config();
    let is_empty = cfg.as_object().map(|m| m.is_empty()).unwrap_or(true);
    if is_empty {
        json!({
            "country": "ID",
            "language": "id-ID",
            "refresh_token": null
        })
    } else {
        cfg
    }
}

/// Saves LG/global config to `config.json`.
pub fn save_lg_config(cfg: &Value) -> bool {
    config::save_config(cfg)
}

fn is_lg_db_machine(m: &database::MachineRecord) -> bool {
    let m_prov = m.provider.trim().to_lowercase();
    let m_type = m.machine_type.trim().to_lowercase();
    let m_key = m.key.trim().to_lowercase();
    let m_url = m.url.trim();
    if m_prov == "lg_thinq" {
        return true;
    }
    if m_prov == "tuya" {
        return false;
    }
    if m_prov == "manual" && (m_url == "-" || m_url.is_empty()) && m.external_id.is_none() {
        return false;
    }
    if m_type == "pengering"
        || matches!(m_key.as_str(), "pengering" | "kering" | "dry" | "manual")
    {
        return false;
    }
    if m_url == "-" || m_url.is_empty() {
        return false;
    }
    true
}

fn resolve_lg_target_from_db(m: &database::MachineRecord) -> String {
    let m_name = m.name.trim();
    if !m_name.is_empty() {
        return m_name.replace(' ', "_");
    }
    let m_url = m.url.trim();
    if !m_url.is_empty()
        && !matches!(m_url, "-" | "api/washer/state")
        && !m_url.starts_with("http")
    {
        return m_url.replace(' ', "_");
    }
    let m_key = m.key.trim();
    if !m_key.is_empty()
        && !matches!(
            m_key.to_lowercase().as_str(),
            "cuci" | "manual" | "pengering" | "kering" | "dry"
        )
    {
        return m_key.replace(' ', "_");
    }
    String::new()
}

/// Pure helper checking whether `entity_id` matches an active LG ThinQ machine record.
/// Uses strict 3-pass priority (`name` across all active rows -> `external_id` -> `url` fallback)
/// so swapped/renamed machines never collide with another machine's stale `url`!
pub fn is_lg_entity_in_records(entity_id: &str, records: &[database::MachineRecord]) -> Option<bool> {
    let trimmed = entity_id.trim();
    let norm = trimmed.replace(' ', "_");
    if norm.is_empty() || records.is_empty() {
        return None;
    }

    // Pass 1: exact canonical display name across ALL active rows
    for m in records {
        if !m.is_active {
            continue;
        }
        let name_norm = m.name.trim().replace(' ', "_");
        if !name_norm.is_empty() && name_norm.eq_ignore_ascii_case(&norm) {
            return Some(is_lg_db_machine(m));
        }
    }

    // Pass 2: exact immutable external_id across ALL active rows
    for m in records {
        if !m.is_active {
            continue;
        }
        if let Some(ref ext) = m.external_id {
            if !ext.trim().is_empty() && ext.trim().eq_ignore_ascii_case(trimmed) {
                return Some(is_lg_db_machine(m));
            }
        }
    }

    // Pass 3: legacy url fallback ONLY when no active row matched by name/external_id
    for m in records {
        if !m.is_active {
            continue;
        }
        let target = resolve_lg_target_from_db(m);
        let url_norm = m.url.trim().replace(' ', "_");
        let matched = (!target.is_empty() && target.eq_ignore_ascii_case(&norm))
            || (!url_norm.is_empty() && url_norm != "-" && url_norm.eq_ignore_ascii_case(&norm));
        if matched {
            return Some(is_lg_db_machine(m));
        }
    }

    if records.iter().any(|m| m.is_active && is_lg_db_machine(m)) {
        Some(false)
    } else {
        None
    }
}

/// Checks whether `entity_id` is a real LG ThinQ washer (using canonical SQLite records first
/// so POS-renamed washers stay recognized as ThinQ and manual washers never falsely match).
pub fn is_lg_machine_in_db(entity_id: &str) -> bool {
    let norm = entity_id.trim().replace(' ', "_");
    if norm.is_empty() {
        return false;
    }
    let records = database::get_all_machines();
    if let Some(found) = is_lg_entity_in_records(&norm, &records) {
        return found;
    }
    get_discovered_devices()
        .iter()
        .any(|d| d.eq_ignore_ascii_case(&norm))
}

/// Reloads ThinQ machine target names from the SQLite `machines` table (excluding manual & dryer plugs).
pub fn reload_devices_from_db() {
    let machines_data = database::get_all_machines();
    let mut lg_devs: Vec<String> = Vec::new();
    for m in &machines_data {
        if !m.is_active || !is_lg_db_machine(m) {
            continue;
        }
        let target = resolve_lg_target_from_db(m);
        if !target.is_empty() && !lg_devs.contains(&target) {
            lg_devs.push(target);
        }
    }
    let count = lg_devs.len();
    {
        let mut guard = DISCOVERED_DEVICES.lock().unwrap_or_else(|e| e.into_inner());
        *guard = lg_devs.clone();
    }
    debug_manager::log_stdout(&format!(
        "[LG] Reloaded {count} ThinQ devices from database: {lg_devs:?}"
    ));
}

/// Discovers ThinQ devices from official PAT API (`/route` + `/devices`), honoring cache & cooldown guards.
pub async fn discover_thinq_devices(force: bool) -> Vec<PatDeviceInfo> {
    let cached = load_cached_pat_devices_inner();
    let now = now_unix_secs();
    let cooldown = if cached.is_empty() { 120.0 } else { 3600.0 };

    {
        let last_attempt = *LAST_SCAN_ATTEMPT_TIME
            .lock()
            .unwrap_or_else(|e| e.into_inner());
        if !force && (now - last_attempt) < cooldown {
            return cached;
        }
    }

    let cfg = load_lg_config();
    let pat_token = cfg
        .get("pat_token")
        .and_then(Value::as_str)
        .unwrap_or("")
        .trim()
        .to_string();
    let country = cfg
        .get("country")
        .and_then(Value::as_str)
        .unwrap_or("ID")
        .to_string();

    if pat_token.is_empty() {
        debug_manager::log_stdout("[LG PAT] discover_thinq_devices: No PAT token in config");
        return Vec::new();
    }

    {
        let mut guard = LAST_SCAN_ATTEMPT_TIME
            .lock()
            .unwrap_or_else(|e| e.into_inner());
        *guard = now;
    }

    let Ok(client) = shared_http_client() else {
        return cached;
    };

    debug_manager::log_stdout("[LG PAT] Scanning devices from ThinQ API...");
    let api_server = resolve_route_server(client, &country).await;
    let headers = get_pat_headers(&pat_token, &country);

    match client
        .get(format!("{api_server}/devices"))
        .headers(headers)
        .timeout(Duration::from_secs(10))
        .send()
        .await
    {
        Ok(resp) if resp.status().is_success() => {
            if let Ok(body) = resp.json::<Value>().await {
                if let Some(arr) = body.get("response").and_then(Value::as_array) {
                    let devices: Vec<PatDeviceInfo> = arr
                        .iter()
                        .filter_map(|d| {
                            let dev_id = d.get("deviceId").and_then(Value::as_str)?.to_string();
                            let info = d.get("deviceInfo");
                            let name = info
                                .and_then(|i| i.get("alias"))
                                .and_then(Value::as_str)
                                .or_else(|| info.and_then(|i| i.get("modelName")).and_then(Value::as_str))
                                .unwrap_or("LG_Device")
                                .to_string();
                            let device_type = info
                                .and_then(|i| i.get("deviceType"))
                                .and_then(Value::as_str)
                                .unwrap_or("DEVICE_WASHER")
                                .to_string();
                            Some(PatDeviceInfo {
                                id: dev_id,
                                name,
                                device_type,
                            })
                        })
                        .collect();

                    set_cached_devices(&devices);
                    save_cached_pat_devices(&devices);
                    auto_register_machines(&devices);
                    register_success();

                    let disc = get_discovered_devices();
                    sync_triggers(&disc);
                    return devices;
                }
            }
        }
        Ok(resp) => {
            let status = resp.status().as_u16();
            let text = resp.text().await.unwrap_or_default();
            let retry_delay = compute_scan_retry_backoff(status);
            debug_manager::log_stdout(&format!(
                "[LG PAT] Scan failed with code {status} (next retry in {retry_delay:.0}s): {text}"
            ));
            if status >= 500 {
                register_failure();
            }
            let mut guard = LAST_SCAN_ATTEMPT_TIME
                .lock()
                .unwrap_or_else(|e| e.into_inner());
            *guard = (now - cooldown + retry_delay).max(0.0);
        }
        Err(err) => {
            debug_manager::log_stdout(&format!("[LG PAT] Exception during scan: {err}"));
            register_failure();
            let mut guard = LAST_SCAN_ATTEMPT_TIME
                .lock()
                .unwrap_or_else(|e| e.into_inner());
            *guard = (now - cooldown + 15.0).max(0.0);
        }
    }

    load_cached_pat_devices_inner()
}

/// Computes remaining fallback countdown time `(MM:SS, remaining_seconds)` from memory or `active_timers` DB.
pub fn get_fallback_remaining_time(target_name: &str) -> Option<(String, i64)> {
    let now = Local::now().naive_local();
    if let Some(end_time) = machine_manager::get_machine_end_time(target_name) {
        let rem = (end_time - now).num_seconds();
        if rem > 0 {
            let m = rem / 60;
            let s = rem % 60;
            return Some((format!("{m}:{s:02}"), rem));
        }
        return Some(("0:00".to_string(), rem));
    }

    if let Some(db_timer) = database::get_active_timer(target_name) {
        if let Some(last_remain) = db_timer.last_remain_seconds {
            if last_remain > 0 {
                let new_end = now + ChronoDuration::seconds(last_remain);
                machine_manager::set_machine_end_time(target_name, new_end);
                let m = last_remain / 60;
                let s = last_remain % 60;
                return Some((format!("{m}:{s:02}"), last_remain));
            }
        }
    }
    None
}

/// Broadcasts offline fallback countdown state for an active running machine and triggers completion when expired.
pub fn update_running_machine_fallback(
    target_name: &str,
    status_ready: &str,
    cust_name: &str,
) -> bool {
    let has_cust = !cust_name.is_empty() && !matches!(cust_name, "-" | "None" | "null");
    if status_ready == "ready" && !has_cust {
        return false;
    }
    if machine_manager::is_cycle_completed(target_name) {
        return false;
    }

    let mut is_running_state = machine_manager::is_wa_start_sent(target_name);
    if !is_running_state {
        if let Some(db_t) = database::get_active_timer(target_name) {
            // Only treat as running if the machine physically started (is_running == 1).
            // Never flip an unstarted 5-minute booking window into "Running (Offline)".
            if db_t.is_running != 0 {
                is_running_state = true;
            }
        }
    }

    let Some((fb_time, fb_sec)) = get_fallback_remaining_time(target_name) else {
        return false;
    };

    let display_cust = if cust_name.is_empty() { "-" } else { cust_name };
    if !is_running_state {
        // Unstarted 5-min booking window during LG API outage: display remaining booking countdown
        // and cleanly expire booking when it reaches 0 without firing false completion WA.
        let output = format!("{target_name}|Ready|Idle|{fb_time}|-|-|0|{display_cust}");
        sse_manager::update_and_broadcast(target_name, &output);
        if fb_sec <= 0 {
            debug_manager::log_stdout(&format!(
                "[Fallback] Booking window expired for {target_name} while offline, releasing cleanly."
            ));
            machine_manager::expire_booking(target_name);
        }
        return true;
    }

    let output = format!("{target_name}|Running|Running (Offline)|{fb_time}|-|-|0|{display_cust}");
    sse_manager::update_and_broadcast(target_name, &output);

    database::update_active_timer_checkpoint(
        target_name,
        &database::TimerCheckpointUpdate {
            remain_seconds: fb_sec.max(0),
            run_state: Some("Running (Offline)".to_string()),
            is_running: Some(true),
            ..Default::default()
        },
    );

    if fb_sec <= 0 {
        debug_manager::log_stdout(&format!(
            "[Fallback] Backup timer expired for {target_name} while offline, triggering completion."
        ));
        machine_manager::on_thinq_state_change(target_name, "Completed", "0:00", true);
    }
    true
}

/// Checks all active machines and updates offline fallback timers when live ThinQ telemetry is absent.
pub fn check_all_running_machines_fallback() {
    let active_machines = machine_manager::get_active_machine_names();
    for target_name in active_machines {
        if tuya_manager::resolve_tuya_device(&target_name).is_some()
            || tuya_manager::is_dryer_machine_binding(&target_name)
        {
            continue;
        }
        let existing = sse_manager::get_latest_state(&target_name).unwrap_or_default();
        let parts: Vec<&str> = existing.split('|').collect();
        let run_st = parts.get(2).copied().unwrap_or("");

        if parts.len() >= 6
            && (machine_manager::is_active_run_state(run_st)
                || matches!(run_st, "Completed" | "Idle" | "Standby" | "Initial" | "Error"))
            && !run_st.contains("Offline")
        {
            continue;
        }

        if machine_manager::is_wa_start_sent(&target_name) {
            let cust_name = get_customer_name(&target_name).unwrap_or_else(|| "-".to_string());
            update_running_machine_fallback(&target_name, "unready", &cust_name);
        }
    }
}

fn capitalize_state(raw: &str) -> String {
    let lower = raw.to_lowercase();
    let mut chars = lower.chars();
    match chars.next() {
        Some(first) => format!("{}{}", first.to_uppercase(), chars.as_str()),
        None => "Unknown".to_string(),
    }
}

fn parse_nonzero_i64(val: &Value) -> Option<i64> {
    let parsed = match val {
        Value::Number(n) => n.as_i64().or_else(|| n.as_f64().map(|f| f as i64)),
        Value::String(s) => {
            let trimmed = s.trim();
            if trimmed.is_empty() {
                None
            } else {
                trimmed
                    .parse::<i64>()
                    .ok()
                    .or_else(|| trimmed.parse::<f64>().ok().map(|f| f as i64))
            }
        }
        _ => None,
    };
    parsed.filter(|&n| n > 0)
}

fn extract_hm_fields(obj: &Value) -> (i64, i64) {
    let h = obj
        .get("remainHour")
        .and_then(parse_nonzero_i64)
        .or_else(|| obj.get("remainTimeHour").and_then(parse_nonzero_i64))
        .unwrap_or(0);
    let m = obj
        .get("remainMinute")
        .and_then(parse_nonzero_i64)
        .or_else(|| obj.get("remainTimeMinute").and_then(parse_nonzero_i64))
        .unwrap_or(0);
    (h, m)
}

/// Parses LG ThinQ `/devices/{id}/state` JSON into normalized state fields (`ParsedThinqState`).
pub fn parse_thinq_state_payload(target_name: &str, body: &Value) -> ParsedThinqState {
    let state_data = match body.get("response") {
        Some(Value::Array(arr)) => arr.first().cloned().unwrap_or(Value::Null),
        Some(obj @ Value::Object(_)) => obj.clone(),
        _ => Value::Null,
    };

    let current_state_val = state_data
        .get("runState")
        .and_then(|r| {
            r.get("currentState")
                .and_then(Value::as_str)
                .or_else(|| r.as_str())
        })
        .filter(|s| !s.trim().is_empty())
        .unwrap_or("unknown");

    let raw_state_str = current_state_val.to_uppercase();
    let (state, run_state) = match raw_state_str.as_str() {
        "POWER_OFF" | "POWEROFF" | "OFF" => ("Ready".to_string(), "Idle".to_string()),
        "INITIAL" | "INIT" | "STANDBY" | "STAND_BY" | "POWER_ON" | "POWERON" | "RESERVED"
        | "RESERVE" | "DELAY_START" | "SMART_DIAGNOSIS" => {
            ("Ready".to_string(), "Standby".to_string())
        }
        s if s.contains("PAUSE") => ("Running".to_string(), "Pause".to_string()),
        s if s.contains("ERROR")
            || s.contains("FAULT")
            || s == "DIAGNOSIS"
            || s == "DOOR_OPEN"
            || s == "DOOR_LOCK_ERROR" =>
        {
            ("ERROR".to_string(), "Error".to_string())
        }
        s if s.contains("DETECT") || s.contains("WEIGH") => {
            ("Running".to_string(), "Detecting".to_string())
        }
        "RUNNING" | "RUN" | "WASH" | "WASHING" | "PREWASH" | "PRE_WASH" | "RINSE" | "RINSING"
        | "SPIN" | "SPINNING" | "DRY" | "DRYING" | "DRAIN" | "DRAINING" | "COOLING"
        | "WRINKLE_CARE" | "SOAK" | "SOAKING" | "STEAM" | "STEAM_SOFTENING" | "REFRESH"
        | "SANITIZE" | "RINSE_HOLD" | "TUB_CLEAN" | "ADD_DRAIN" | "DEHYDRATION" => {
            ("Running".to_string(), capitalize_state(current_state_val))
        }
        "END" | "COMPLETE" | "COMPLETED" => ("Ready".to_string(), "Completed".to_string()),
        _ => ("Ready".to_string(), capitalize_state(current_state_val)),
    };

    let (mut rem_h, mut rem_m) = state_data
        .get("timer")
        .filter(|v| v.is_object())
        .map(extract_hm_fields)
        .unwrap_or((0, 0));

    if rem_h == 0 && rem_m == 0 {
        if let Some(washer) = state_data.get("washer").filter(|v| v.is_object()) {
            (rem_h, rem_m) = extract_hm_fields(washer);
        } else if let Some(dryer) = state_data.get("dryer").filter(|v| v.is_object()) {
            (rem_h, rem_m) = extract_hm_fields(dryer);
        }
    }

    if rem_h == 0 && rem_m == 0 {
        rem_h = state_data
            .get("remainHour")
            .and_then(parse_nonzero_i64)
            .or_else(|| state_data.get("remainTimeHour").and_then(parse_nonzero_i64))
            .unwrap_or(0);
        rem_m = state_data
            .get("remainMinute")
            .and_then(parse_nonzero_i64)
            .or_else(|| state_data.get("remainTimeMinute").and_then(parse_nonzero_i64))
            .or_else(|| state_data.get("remainTime").and_then(parse_nonzero_i64))
            .unwrap_or(0);
    }

    let raw_remain_time = if rem_h > 0 || rem_m > 0 {
        format!("{rem_h}:{rem_m:02}")
    } else {
        "--:--".to_string()
    };
    let mut remain_time = raw_remain_time.clone();
    let mut fallback_remain_secs: Option<i64> = None;

    if raw_remain_time == "--:--" && state == "Running" && run_state != "Detecting" {
        if let Some((fb_time, fb_sec)) = get_fallback_remaining_time(target_name) {
            remain_time = fb_time;
            fallback_remain_secs = Some(fb_sec);
        }
    }

    let is_run_completed = matches!(raw_state_str.as_str(), "END" | "COMPLETE" | "COMPLETED");

    ParsedThinqState {
        state,
        run_state,
        remain_time,
        raw_remain_time,
        fallback_remain_secs,
        is_run_completed,
        raw_state_str,
    }
}

fn resolve_pat_display_fields(
    parsed: &ParsedThinqState,
    status_ready: &str,
    cust_name: &str,
    saw_running: bool,
    booking_fallback_time: Option<&str>,
) -> (String, String, String, &'static str) {
    if parsed.is_run_completed
        && status_ready == "unready"
        && cust_name != "-"
        && !saw_running
    {
        let rem = booking_fallback_time.unwrap_or("--:--").to_string();
        return ("Ready".to_string(), "Idle".to_string(), rem, "0");
    }
    let completed_str = if parsed.is_run_completed { "1" } else { "0" };
    (
        parsed.state.clone(),
        parsed.run_state.clone(),
        parsed.remain_time.clone(),
        completed_str,
    )
}

/// Computes the 5-stage adaptive ThinQ polling interval in seconds matching `lg_manager.py`,
/// keeping raw ThinQ `H:MM` separate from `MM:SS` software fallback seconds.
pub fn compute_smart_poll_interval_with_fallback(
    run_state: &str,
    raw_state_str: &str,
    state: &str,
    raw_remain_time: &str,
    fallback_remain_secs: Option<i64>,
    status_ready: &str,
    cfg: &Value,
) -> u64 {
    let mut remain_minutes: i64 = 999;
    if let Some((h_str, m_str)) = raw_remain_time.split_once(':') {
        if let (Ok(h), Ok(m)) = (h_str.trim().parse::<i64>(), m_str.trim().parse::<i64>()) {
            remain_minutes = h * 60 + m;
        }
    } else if let Ok(mins) = raw_remain_time.trim().parse::<i64>() {
        remain_minutes = mins;
    }
    if remain_minutes == 999 {
        if let Some(fb_sec) = fallback_remain_secs {
            remain_minutes = (fb_sec / 60).max(0);
        }
    }

    let cfg_idle = cfg
        .get("interval_idle")
        .and_then(Value::as_u64)
        .unwrap_or(180)
        .max(180);
    let cfg_booking = cfg
        .get("interval_booking")
        .and_then(Value::as_u64)
        .unwrap_or(120)
        .max(60);
    let cfg_run_high = cfg
        .get("interval_running_high")
        .and_then(Value::as_u64)
        .unwrap_or(120)
        .max(60);

    let is_running = !matches!(
        run_state,
        "Idle" | "-" | "" | "Ready" | "Standby" | "Initial" | "Completed" | "Error" | "Unknown"
    ) && !state.contains("OFFLINE");

    if raw_state_str.contains("PAUSE") || run_state.eq_ignore_ascii_case("pause") {
        30
    } else if run_state == "Detecting" || raw_state_str == "DETECTING" {
        120
    } else if is_running {
        if run_state.contains("Offline") {
            30
        } else if remain_minutes <= 3 {
            30
        } else if remain_minutes <= 8 {
            30
        } else {
            cfg_run_high
        }
    } else if matches!(run_state, "Standby" | "Initial")
        || matches!(raw_state_str, "INITIAL" | "INIT")
    {
        cfg_booking
    } else if status_ready == "unready" {
        cfg_booking
    } else {
        cfg_idle
    }
}

/// Computes the 5-stage adaptive ThinQ polling interval in seconds matching `lg_manager.py`.
pub fn compute_smart_poll_interval(
    run_state: &str,
    raw_state_str: &str,
    state: &str,
    remain_time: &str,
    status_ready: &str,
    cfg: &Value,
) -> u64 {
    compute_smart_poll_interval_with_fallback(
        run_state,
        raw_state_str,
        state,
        remain_time,
        None,
        status_ready,
        cfg,
    )
}

async fn poll_pat_device(
    client: &reqwest::Client,
    api_server: &str,
    pat_token: &str,
    country: &str,
    cfg: &Value,
    dev: &PatDeviceInfo,
) {
    let target_name = dev.name.replace(' ', "_");
    let current_time = now_unix_secs();

    let status_ready = machine_manager::get_machine_status(&target_name);
    {
        let guard = PER_MACHINE_NEXT_POLL
            .lock()
            .unwrap_or_else(|e| e.into_inner());
        let next_poll = guard.get(&target_name).copied().unwrap_or(0.0);
        if current_time < next_poll {
            return;
        }
    }

    let session_ver_before = machine_manager::session_mutation_version(&target_name);
    let state_url = format!("{api_server}/devices/{}/state", dev.id);
    let mut resp_res = client
        .get(&state_url)
        .headers(get_pat_headers(pat_token, country))
        .timeout(Duration::from_secs(10))
        .send()
        .await;
    if resp_res.is_err() {
        tokio::time::sleep(Duration::from_millis(300)).await;
        resp_res = client
            .get(&state_url)
            .headers(get_pat_headers(pat_token, country))
            .timeout(Duration::from_secs(10))
            .send()
            .await;
    }

    match resp_res {
        Ok(r_state) => {
            let status_code = r_state.status().as_u16();
            let body_text = r_state.text().await.unwrap_or_default();

            if status_code == 200 {
                register_success();
                reset_machine_fail_streak(&target_name);
                if machine_manager::session_mutation_version(&target_name) != session_ver_before {
                    debug_manager::log_stdout(&format!(
                        "[LG PAT] Discarding stale in-flight poll for {target_name} (session mutated during HTTP); retrying in 3s."
                    ));
                    set_next_poll_time(&target_name, 3);
                    return;
                }
                let body_val = serde_json::from_str::<Value>(&body_text).unwrap_or_else(|_| json!({}));
                let parsed = parse_thinq_state_payload(&target_name, &body_val);

                let completion_key = if !dev.id.trim().is_empty() {
                    dev.id.trim().to_string()
                } else {
                    target_name.clone()
                };
                let should_log_completion = {
                    let mut guard = COMPLETION_TRACKER
                        .lock()
                        .unwrap_or_else(|e| e.into_inner());
                    let tracker = guard.entry(completion_key).or_default();
                    let now = now_unix_secs();
                    should_emit_completion_log(tracker, parsed.is_run_completed, now)
                };

                if should_log_completion {
                    database::log_machine_completion(&target_name);
                    let ts = Local::now().format("%Y-%m-%d %H:%M:%S").to_string();
                    sse_manager::broadcast(&format!("ML_LOG|{ts}|{target_name}"));
                }

                machine_manager::on_thinq_state_change(
                    &target_name,
                    &parsed.run_state,
                    &parsed.raw_remain_time,
                    parsed.is_run_completed,
                );

                let post_status_ready = machine_manager::get_machine_status(&target_name);
                let cust_name = get_customer_name(&target_name).unwrap_or_else(|| "-".to_string());
                let saw_running = machine_manager::has_saw_running(&target_name);
                let booking_fb = if parsed.is_run_completed
                    && post_status_ready == "unready"
                    && cust_name != "-"
                    && !saw_running
                {
                    get_fallback_remaining_time(&target_name).map(|(t, _)| t)
                } else {
                    None
                };
                let (disp_state, disp_run_state, disp_remain, completed_str) =
                    resolve_pat_display_fields(
                        &parsed,
                        &post_status_ready,
                        &cust_name,
                        saw_running,
                        booking_fb.as_deref(),
                    );
                let output = format!(
                    "{target_name}|{disp_state}|{disp_run_state}|{disp_remain}|-|-|{completed_str}|{cust_name}"
                );
                sse_manager::update_and_broadcast(&target_name, &output);

                let base_interval = compute_smart_poll_interval_with_fallback(
                    &parsed.run_state,
                    &parsed.raw_state_str,
                    &parsed.state,
                    &parsed.raw_remain_time,
                    parsed.fallback_remain_secs,
                    &post_status_ready,
                    cfg,
                );
                let interval = cap_poll_interval_for_active_booking(
                    base_interval,
                    &post_status_ready,
                    saw_running,
                    parsed.is_run_completed,
                    &cust_name,
                );
                {
                    let mut guard = PER_MACHINE_NEXT_POLL
                        .lock()
                        .unwrap_or_else(|e| e.into_inner());
                    guard.insert(target_name.clone(), current_time + interval as f64);
                }
                debug_manager::log_stdout(&format!(
                    "[SmartPoll PAT] Next poll for {target_name} in {interval}s (state={}, remain={})",
                    parsed.run_state, parsed.remain_time
                ));
                return;
            }

            if machine_manager::session_mutation_version(&target_name) != session_ver_before {
                return;
            }
            let is_rate_limit = status_code == 401
                || status_code == 429
                || body_text.contains("1314")
                || body_text.contains("Exceeded");
            let err_msg = if is_rate_limit {
                None
            } else {
                Some(format!("HTTP {status_code}"))
            };
            handle_pat_poll_failure(
                &target_name,
                &status_ready,
                is_rate_limit,
                current_time,
                err_msg.as_deref(),
            );
        }
        Err(err) => {
            if machine_manager::session_mutation_version(&target_name) != session_ver_before {
                return;
            }
            handle_pat_poll_failure(
                &target_name,
                &status_ready,
                false,
                current_time,
                Some(&err.to_string()),
            );
        }
    }
}

/// Fetches raw telemetry attributes from an explicit ThinQ `api_server` URL via official PAT API.
pub async fn get_machine_attributes_from_server(
    client: &reqwest::Client,
    api_server: &str,
    pat_token: &str,
    country: &str,
    target_name: &str,
) -> Value {
    let headers = get_pat_headers(pat_token, country);

    let r_devs = match client
        .get(format!("{api_server}/devices"))
        .headers(headers.clone())
        .timeout(Duration::from_secs(10))
        .send()
        .await
    {
        Ok(r) => r,
        Err(e) => return json!({"error": e.to_string()}),
    };

    let devs_code = r_devs.status().as_u16();
    if devs_code != 200 {
        return json!({"error": format!("Failed to fetch devices list ({devs_code})")});
    }

    let devs_json = r_devs.json::<Value>().await.unwrap_or_else(|_| json!({}));
    let Some(devs) = devs_json.get("response").and_then(Value::as_array) else {
        return json!({"error": format!("Device '{target_name}' not found in your LG account")});
    };

    let target_norm = target_name.trim().replace(' ', "_").to_lowercase();
    let db_rows = database::get_all_machines();
    // Strict 3-pass binding lookup (`name` -> `external_id` -> `url`) so swapped machines never collide!
    let db_binding: Option<(Option<String>, String, String, bool)> = db_rows
        .iter()
        .find(|m| m.name.trim().replace(' ', "_").to_lowercase() == target_norm)
        .or_else(|| {
            db_rows.iter().find(|m| {
                m.external_id
                    .as_deref()
                    .map(|e| !e.trim().is_empty() && e.trim().eq_ignore_ascii_case(target_name.trim()))
                    .unwrap_or(false)
            })
        })
        .or_else(|| {
            db_rows.iter().find(|m| {
                m.url != "-" && m.url.trim().replace(' ', "_").to_lowercase() == target_norm
            })
        })
        .map(|m| (m.external_id.clone(), m.url.clone(), m.name.clone(), is_lg_db_machine(m)));

    if let Some((_, _, _, false)) = db_binding {
        return json!({"error": format!("Device '{target_name}' is not an LG ThinQ machine")});
    }

    let alias_norm_of = |d: &Value| -> String {
        let dev_info = d.get("deviceInfo").cloned().unwrap_or_else(|| json!({}));
        dev_info
            .get("alias")
            .and_then(Value::as_str)
            .or_else(|| dev_info.get("modelName").and_then(Value::as_str))
            .unwrap_or("")
            .trim()
            .replace(' ', "_")
            .to_lowercase()
    };

    let matched_dev = if let Some((Some(ref ext), _, _, true)) = db_binding {
        if !ext.trim().is_empty() {
            devs.iter().find(|d| {
                d.get("deviceId")
                    .and_then(Value::as_str)
                    .map(|id| id.eq_ignore_ascii_case(ext.trim()))
                    .unwrap_or(false)
            })
        } else {
            None
        }
    } else if let Some((_, ref url, _, true)) = db_binding {
        let url_norm = url.trim().replace(' ', "_").to_lowercase();
        if !url_norm.is_empty() && url_norm != "-" {
            devs.iter()
                .find(|d| alias_norm_of(d) == url_norm)
                .or_else(|| devs.iter().find(|d| alias_norm_of(d) == target_norm))
        } else {
            devs.iter().find(|d| alias_norm_of(d) == target_norm)
        }
    } else {
        devs.iter().find(|d| alias_norm_of(d) == target_norm)
    };

    if let Some(d) = matched_dev {
        let dev_info = d.get("deviceInfo").cloned().unwrap_or_else(|| json!({}));
        let alias = dev_info
            .get("alias")
            .and_then(Value::as_str)
            .or_else(|| dev_info.get("modelName").and_then(Value::as_str))
            .unwrap_or("");
        let display_name = db_binding
            .as_ref()
            .map(|(_, _, n, _)| n.trim())
            .filter(|n| !n.is_empty())
            .unwrap_or(alias);
        let dev_id = d.get("deviceId").and_then(Value::as_str).unwrap_or("");
        let r_state = match client
            .get(format!("{api_server}/devices/{dev_id}/state"))
            .headers(get_pat_headers(pat_token, country))
            .timeout(Duration::from_secs(10))
            .send()
            .await
        {
            Ok(r) => r,
            Err(e) => return json!({"error": e.to_string()}),
        };

        let state_code = r_state.status().as_u16();
        if state_code != 200 {
            return json!({"error": format!("Failed to fetch state ({state_code})")});
        }

        let state_body = r_state.json::<Value>().await.unwrap_or_else(|_| json!({}));
        let state_data = match state_body.get("response") {
            Some(Value::Array(arr)) => arr.first().cloned().unwrap_or_else(|| json!({})),
            Some(obj @ Value::Object(_)) => obj.clone(),
            _ => json!({}),
        };

        let raw_state_str = state_data
            .get("runState")
            .and_then(|r| {
                r.get("currentState")
                    .and_then(Value::as_str)
                    .or_else(|| r.as_str())
            })
            .unwrap_or("unknown")
            .to_uppercase();
        let is_run_completed =
            matches!(raw_state_str.as_str(), "END" | "COMPLETE" | "COMPLETED");

        return json!({
            "device_id": dev_id,
            "name": display_name,
            "cloud_alias": alias,
            "type": dev_info.get("deviceType").cloned().unwrap_or(Value::Null),
            "is_online": true,
            "is_run_completed": is_run_completed,
            "features": state_data,
            "raw_data": state_data,
            "last_update": Local::now().format("%H:%M:%S").to_string(),
        });
    }

    json!({"error": format!("Device '{target_name}' not found in your LG account")})
}

/// Fetches raw telemetry attributes for a specific LG ThinQ machine name via official PAT API.
pub async fn get_machine_attributes(target_name: &str) -> Value {
    let cfg = load_lg_config();
    let pat_token = cfg
        .get("pat_token")
        .and_then(Value::as_str)
        .unwrap_or("")
        .trim()
        .to_string();
    if pat_token.is_empty() {
        return json!({"error": "No credentials found in config.json"});
    }
    let country = cfg
        .get("country")
        .and_then(Value::as_str)
        .unwrap_or("ID")
        .to_string();

    let client = match shared_http_client() {
        Ok(c) => c,
        Err(e) => return json!({"error": e}),
    };

    let api_server = resolve_route_server(client, &country).await;
    get_machine_attributes_from_server(client, &api_server, &pat_token, &country, target_name).await
}

/// Filters cached ThinQ devices to active LG machines registered in SQLite (`is_lg_db_machine`).
/// Matches by immutable `external_id` first (falling back to `url`/`name` for legacy rows) and
/// maps each returned `PatDeviceInfo.name` to the canonical DB display `m.name` so custom POS
/// renames and duplicate cloud aliases always poll and broadcast SSE under their exact UI card!
pub fn filter_active_pat_devices(
    cached: Vec<PatDeviceInfo>,
    db_machines: &[database::MachineRecord],
) -> Vec<PatDeviceInfo> {
    let mut slots: Vec<Option<PatDeviceInfo>> = vec![None; db_machines.len()];
    let mut matched_cache_ids: HashSet<String> = HashSet::new();

    // Pass 1: match all rows with explicit immutable `external_id` FIRST so an earlier legacy
    // unbound row can NEVER steal a device explicitly owned by a later row!
    for (idx, m) in db_machines.iter().enumerate() {
        if !m.is_active || !is_lg_db_machine(m) {
            continue;
        }
        let ext = m.external_id.as_deref().map(str::trim).unwrap_or("");
        if ext.is_empty() {
            continue;
        }
        if let Some(dev) = cached.iter().find(|d| d.id.trim().eq_ignore_ascii_case(ext)) {
            let id_low = dev.id.trim().to_lowercase();
            if !id_low.is_empty() {
                matched_cache_ids.insert(id_low);
            }
            let display_name = if m.name.trim().is_empty() {
                dev.name.clone()
            } else {
                m.name.trim().to_string()
            };
            slots[idx] = Some(PatDeviceInfo {
                id: dev.id.clone(),
                name: display_name,
                device_type: dev.device_type.clone(),
            });
        }
    }

    // Pass 2: match remaining legacy unbound rows strictly preferring `url` BEFORE `name`
    for (idx, m) in db_machines.iter().enumerate() {
        if slots[idx].is_some() || !m.is_active || !is_lg_db_machine(m) {
            continue;
        }
        let ext = m.external_id.as_deref().map(str::trim).unwrap_or("");
        if !ext.is_empty() {
            continue;
        }
        let url_norm = m.url.trim().replace(' ', "_").to_lowercase();
        let name_norm = m.name.trim().replace(' ', "_").to_lowercase();
        let is_free = |d: &&PatDeviceInfo| -> bool {
            let d_id_low = d.id.trim().to_lowercase();
            d_id_low.is_empty() || !matched_cache_ids.contains(&d_id_low)
        };
        let matched = if !url_norm.is_empty() && url_norm != "-" {
            cached
                .iter()
                .find(|d| is_free(d) && d.name.trim().replace(' ', "_").to_lowercase() == url_norm)
        } else {
            None
        }
        .or_else(|| {
            if !name_norm.is_empty() {
                cached.iter().find(|d| {
                    is_free(d) && d.name.trim().replace(' ', "_").to_lowercase() == name_norm
                })
            } else {
                None
            }
        });

        if let Some(dev) = matched {
            let id_low = dev.id.trim().to_lowercase();
            if !id_low.is_empty() {
                matched_cache_ids.insert(id_low);
            }
            let display_name = if m.name.trim().is_empty() {
                dev.name.clone()
            } else {
                m.name.trim().to_string()
            };
            slots[idx] = Some(PatDeviceInfo {
                id: dev.id.clone(),
                name: display_name,
                device_type: dev.device_type.clone(),
            });
        }
    }

    slots.into_iter().flatten().collect()
}

/// Main background polling loop for LG ThinQ PAT API + degraded auto-bypass fallback.
pub async fn lg_polling_loop() {
    debug_manager::log_stdout("[LG] Starting Polling Loop...");
    reload_devices_from_db();

    let mut first_run = true;
    let mut degraded_retry_counter: u64 = 0;

    loop {
        let monitoring_interval = config::configured_monitoring_interval().max(1);
        if !first_run {
            tokio::time::sleep(Duration::from_secs(monitoring_interval)).await;
        }
        first_run = false;

        let cfg = load_lg_config();

        if is_thinq_degraded() {
            degraded_retry_counter += 1;
            let cycles_to_wait = (15 / monitoring_interval).max(1);

            if degraded_retry_counter % cycles_to_wait != 0 {
                let db_m = database::get_all_machines();
                let mut devices_to_poll: Vec<String> = db_m
                    .iter()
                    .filter(|m| m.is_active && is_lg_db_machine(m))
                    .map(resolve_lg_target_from_db)
                    .filter(|t| !t.is_empty())
                    .collect();
                if db_m.is_empty() && devices_to_poll.is_empty() {
                    devices_to_poll = vec![
                        "Mesin_Cuci_1".into(),
                        "Mesin_Cuci_2".into(),
                        "Mesin_Cuci_3".into(),
                        "Mesin_Cuci_4".into(),
                        "Mesin_Cuci_5".into(),
                    ];
                }
                sync_triggers(&devices_to_poll);

                for target_name in devices_to_poll {
                    let status_ready = machine_manager::get_machine_status(&target_name);
                    let cust_name =
                        get_customer_name(&target_name).unwrap_or_else(|| "-".to_string());
                    if status_ready == "ready" {
                        let existing_is_completed = sse_manager::get_latest_state(&target_name)
                            .map(|s| {
                                let p: Vec<&str> = s.split('|').collect();
                                p.get(2)
                                    .map(|r| r.eq_ignore_ascii_case("completed"))
                                    .unwrap_or(false)
                                    || p.get(6).copied() == Some("1")
                            })
                            .unwrap_or(false);
                        if !existing_is_completed {
                            let output = format!("{target_name}|Ready|Idle|--:--|-|-|0|{cust_name}");
                            sse_manager::update_and_broadcast(&target_name, &output);
                        }
                    } else {
                        update_running_machine_fallback(&target_name, &status_ready, &cust_name);
                    }
                }
                continue;
            }

            // Probe cycle: clear next-poll backoff so poll_pat_device actually attempts live HTTP
            // reconnection immediately instead of skipping due to stale 30s/180s timestamps.
            PER_MACHINE_NEXT_POLL
                .lock()
                .unwrap_or_else(|e| e.into_inner())
                .clear();
        } else {
            degraded_retry_counter = 0;
        }

        let pat_token = cfg
            .get("pat_token")
            .and_then(Value::as_str)
            .unwrap_or("")
            .trim()
            .to_string();
        if pat_token.is_empty() {
            debug_manager::log_stdout(
                "[LG] No PAT token found in config.json. Please configure PAT Token in Settings.",
            );
            tokio::time::sleep(Duration::from_secs(30)).await;
            continue;
        }

        let country = cfg
            .get("country")
            .and_then(Value::as_str)
            .unwrap_or("ID")
            .to_string();

        match shared_http_client() {
            Ok(client) => {
                let api_server = resolve_route_server(client, &country).await;

                // Refresh device list from ThinQ API once per startup and periodically (cooldown: 1h)
                // so renamed/new machines sync automatically even when cache file is non-empty.
                let mut cached = discover_thinq_devices(false).await;
                if cached.is_empty() {
                    cached = load_cached_pat_devices_inner();
                    if cached.is_empty() {
                        tokio::time::sleep(Duration::from_secs(15)).await;
                        continue;
                    }
                }

                let db_machines = database::get_all_machines();
                let devices_info = filter_active_pat_devices(cached, &db_machines);

                // Stagger initial/reconnect poll scheduling 2s apart (all 8 washers refresh within ~16s)
                let base_now = now_unix_secs();
                {
                    let mut guard = PER_MACHINE_NEXT_POLL
                        .lock()
                        .unwrap_or_else(|e| e.into_inner());
                    for (idx, dev) in devices_info.iter().enumerate() {
                        let t_name = dev.name.replace(' ', "_");
                        guard
                            .entry(t_name)
                            .or_insert_with(|| base_now + (idx as f64) * 2.0);
                    }
                }

                let mut handles = Vec::with_capacity(devices_info.len());
                for dev in devices_info {
                    let srv = api_server.clone();
                    let pat = pat_token.clone();
                    let cc = country.clone();
                    let cfg_clone = cfg.clone();
                    handles.push(tokio::spawn(async move {
                        poll_pat_device(client, &srv, &pat, &cc, &cfg_clone, &dev).await;
                    }));
                }
                for h in handles {
                    let _ = h.await;
                }

                check_all_running_machines_fallback();
            }
            Err(err) => {
                let now_str = Local::now().format("%H:%M:%S");
                debug_manager::log_stdout(&format!("[LG PAT] [{now_str}] Global poll error: {err}"));
                register_failure();
                check_all_running_machines_fallback();
            }
        }
    }
}

/// Spawns the LG ThinQ background polling task onto the provided Tokio runtime handle.
pub fn start_lg_task(rt: &tokio::runtime::Handle) {
    if LG_TASK_RUNNING
        .compare_exchange(false, true, Ordering::SeqCst, Ordering::SeqCst)
        .is_err()
    {
        return;
    }
    rt.spawn(async {
        lg_polling_loop().await;
    });
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn smart_polling_five_stages_and_minimums() {
        let cfg = json!({
            "interval_idle": 60,
            "interval_booking": 10,
            "interval_running_high": 20
        });

        // Stage 1: Idle clamped >= 180s
        assert_eq!(
            compute_smart_poll_interval("Idle", "POWER_OFF", "Ready", "--:--", "ready", &cfg),
            180
        );
        // Stage 2: Booking / Standby clamped >= 60s
        assert_eq!(
            compute_smart_poll_interval("Standby", "INITIAL", "Ready", "--:--", "ready", &cfg),
            60
        );
        assert_eq!(
            compute_smart_poll_interval("Idle", "POWER_OFF", "Ready", "--:--", "unready", &cfg),
            60
        );
        // Stage 3: Detecting -> 120s
        assert_eq!(
            compute_smart_poll_interval(
                "Detecting",
                "DETECTING",
                "Running",
                "--:--",
                "unready",
                &cfg
            ),
            120
        );
        // Stage 4A: Running > 8m clamped >= 60s
        assert_eq!(
            compute_smart_poll_interval("Washing", "WASHING", "Running", "0:25", "unready", &cfg),
            60
        );
        // Stage 4B & 4C: <= 8m and <= 3m -> 30s
        assert_eq!(
            compute_smart_poll_interval("Rinsing", "RINSING", "Running", "0:08", "unready", &cfg),
            30
        );
        assert_eq!(
            compute_smart_poll_interval("Spinning", "SPINNING", "Running", "0:03", "unready", &cfg),
            30
        );
        // Pause / Offline -> 30s
        assert_eq!(
            compute_smart_poll_interval("Pause", "PAUSE", "Running", "0:20", "unready", &cfg),
            30
        );
    }

    #[test]
    fn parse_thinq_state_and_headers() {
        let headers = get_pat_headers("my-pat-tok", "ID");
        assert_eq!(
            headers.get("x-api-key").unwrap().to_str().unwrap(),
            LG_API_KEY
        );
        assert_eq!(
            headers.get("x-client-id").unwrap().to_str().unwrap(),
            LG_CLIENT_ID
        );
        assert_eq!(
            headers.get("x-service-phase").unwrap().to_str().unwrap(),
            "OP"
        );

        let payload = json!({
            "response": [{
                "runState": { "currentState": "END" },
                "washer": { "remainHour": 0, "remainMinute": 0 }
            }]
        });
        let parsed = parse_thinq_state_payload("Mesin_Cuci_1", &payload);
        assert_eq!(parsed.state, "Ready");
        assert_eq!(parsed.run_state, "Completed");
        assert_eq!(parsed.remain_time, "--:--");
        assert!(parsed.is_run_completed);
    }

    #[test]
    fn extract_hm_fields_falls_back_when_zero_or_string_zero() {
        let timer_num = json!({
            "remainHour": 0,
            "remainTimeHour": 1,
            "remainMinute": 0,
            "remainTimeMinute": 25
        });
        assert_eq!(extract_hm_fields(&timer_num), (1, 25));

        let timer_str = json!({
            "remainHour": "0",
            "remainTimeHour": "2",
            "remainMinute": "0",
            "remainTimeMinute": "05"
        });
        assert_eq!(extract_hm_fields(&timer_str), (2, 5));

        let payload = json!({
            "response": [{
                "runState": { "currentState": "RUNNING" },
                "timer": {
                    "remainHour": 0,
                    "remainTimeHour": 1,
                    "remainMinute": "0",
                    "remainTimeMinute": 25
                }
            }]
        });
        let parsed = parse_thinq_state_payload("Mesin_Cuci_1", &payload);
        assert_eq!(parsed.state, "Running");
        assert_eq!(parsed.remain_time, "1:25");
    }

    #[test]
    fn filter_active_pat_devices_skips_when_db_empty_or_manual_only() {
        let cached = vec![
            PatDeviceInfo {
                id: "dev1".into(),
                name: "Mesin Cuci 1".into(),
                device_type: "WASHER".into(),
            },
            PatDeviceInfo {
                id: "dev2".into(),
                name: "Mesin Cuci 2".into(),
                device_type: "WASHER".into(),
            },
        ];

        assert!(filter_active_pat_devices(cached.clone(), &[]).is_empty());

        let manual_only = vec![database::MachineRecord {
            id: 1,
            name: "Manual Cuci".into(),
            url: "-".into(),
            key: "cuci".into(),
            machine_type: "cuci".into(),
            sort_order: 0,
            created_at: None,
            external_id: None,
            provider: "manual".into(),
            is_active: true,
        }];
        assert!(filter_active_pat_devices(cached.clone(), &manual_only).is_empty());

        let with_active = vec![
            manual_only[0].clone(),
            database::MachineRecord {
                id: 2,
                name: "Mesin Cuci 1".into(),
                url: "Mesin_Cuci_1".into(),
                key: "cuci".into(),
                machine_type: "cuci".into(),
                sort_order: 1,
                created_at: None,
                external_id: Some("dev1".into()),
                provider: "lg_thinq".into(),
                is_active: true,
            },
        ];
        let filtered = filter_active_pat_devices(cached, &with_active);
        assert_eq!(filtered.len(), 1);
        assert_eq!(filtered[0].id, "dev1");
        assert_eq!(filtered[0].name, "Mesin Cuci 1");

        // Renamed POS display name + duplicate cloud aliases map distinctly via external_id!
        let dup_cloud = vec![
            PatDeviceInfo {
                id: "lg-a1".into(),
                name: "Mesin Cuci Bukaan Depan".into(),
                device_type: "DEVICE_WASHER".into(),
            },
            PatDeviceInfo {
                id: "lg-b2".into(),
                name: "Mesin Cuci Bukaan Depan".into(),
                device_type: "DEVICE_WASHER".into(),
            },
        ];
        let renamed_db = vec![
            database::MachineRecord {
                id: 10,
                name: "Mesin Cuci 1".into(),
                url: "Mesin_Cuci_Bukaan_Depan".into(),
                key: "cuci".into(),
                machine_type: "cuci".into(),
                sort_order: 1,
                created_at: None,
                external_id: Some("lg-a1".into()),
                provider: "lg_thinq".into(),
                is_active: true,
            },
            database::MachineRecord {
                id: 11,
                name: "Mesin Cuci 8".into(),
                url: "Mesin_Cuci_Bukaan_Depan_b2".into(),
                key: "cuci".into(),
                machine_type: "cuci".into(),
                sort_order: 2,
                created_at: None,
                external_id: Some("lg-b2".into()),
                provider: "lg_thinq".into(),
                is_active: true,
            },
        ];
        let mapped = filter_active_pat_devices(dup_cloud, &renamed_db);
        assert_eq!(mapped.len(), 2);
        assert_eq!(mapped[0].id, "lg-a1");
        assert_eq!(mapped[0].name, "Mesin Cuci 1");
        assert_eq!(mapped[1].id, "lg-b2");
        assert_eq!(mapped[1].name, "Mesin Cuci 8");
    }

    #[test]
    fn lg_offline_debounce_holds_first_glitch_and_triggers_on_second() {
        let name = "UnitTest_LG_Glitch_1";
        reset_machine_fail_streak(name);
        assert!(!should_enter_lg_offline_fallback(1, false));
        assert!(should_enter_lg_offline_fallback(2, false));
        assert!(should_enter_lg_offline_fallback(1, true));

        let live = format!("{name}|Running|Washing|0:25|-|-|0|Rina");
        sse_manager::update_and_broadcast(name, &live);

        // 1st transient network failure -> must preserve live Washing state & schedule 10s retry
        handle_pat_poll_failure(name, "unready", false, 1000.0, Some("timeout"));
        assert_eq!(sse_manager::get_latest_state(name).as_deref(), Some(live.as_str()));
        let next_1 = *PER_MACHINE_NEXT_POLL
            .lock()
            .unwrap_or_else(|e| e.into_inner())
            .get(name)
            .unwrap();
        assert_eq!(next_1, 1010.0);

        // 2nd consecutive failure -> enters 30s backoff
        handle_pat_poll_failure(name, "unready", false, 1010.0, Some("timeout"));
        let next_2 = *PER_MACHINE_NEXT_POLL
            .lock()
            .unwrap_or_else(|e| e.into_inner())
            .get(name)
            .unwrap();
        assert_eq!(next_2, 1040.0);

        // Cleanup
        reset_machine_fail_streak(name);
        PER_MACHINE_NEXT_POLL
            .lock()
            .unwrap_or_else(|e| e.into_inner())
            .remove(name);
    }

    #[test]
    fn parse_thinq_state_keeps_raw_remain_separate_from_mm_ss_fallback() {
        let name = "UnitTest_LG_Fallback_MMSS";
        let end_time = Local::now().naive_local() + chrono::Duration::seconds(160);
        machine_manager::set_machine_end_time(name, end_time);

        let payload = json!({
            "response": [{
                "runState": { "currentState": "SPINNING" },
                "washer": { "remainHour": 0, "remainMinute": 0 }
            }]
        });
        let parsed = parse_thinq_state_payload(name, &payload);
        assert_eq!(parsed.state, "Running");
        assert_eq!(parsed.run_state, "Spinning");
        assert_eq!(parsed.raw_remain_time, "--:--");
        assert!(
            parsed.remain_time.starts_with("2:"),
            "expected MM:SS fallback around 2:40, got {}",
            parsed.remain_time
        );
        let fb_secs = parsed
            .fallback_remain_secs
            .expect("expected fallback_remain_secs to be populated");
        assert!((150..=165).contains(&fb_secs), "unexpected fb_secs={fb_secs}");

        // Smart poll interval MUST use fallback seconds (2 min <= 3 min -> 30s), NOT parse "2:40" as 160 min (120s)!
        let cfg = json!({
            "interval_idle": 180,
            "interval_booking": 120,
            "interval_running_high": 120
        });
        assert_eq!(
            compute_smart_poll_interval_with_fallback(
                &parsed.run_state,
                &parsed.raw_state_str,
                &parsed.state,
                &parsed.raw_remain_time,
                parsed.fallback_remain_secs,
                "unready",
                &cfg,
            ),
            30
        );

        machine_manager::clear_machine_end_time(name);
    }

    #[test]
    fn stale_completed_guard_preserves_fresh_unstarted_booking() {
        let parsed = ParsedThinqState {
            state: "Ready".into(),
            run_state: "Completed".into(),
            remain_time: "--:--".into(),
            raw_remain_time: "--:--".into(),
            fallback_remain_secs: None,
            is_run_completed: true,
            raw_state_str: "END".into(),
        };

        // Fresh booking that hasn't started spinning yet -> preserve booking display, do not show Completed
        assert_eq!(
            resolve_pat_display_fields(&parsed, "unready", "Budi", false, Some("2:45")),
            (
                "Ready".to_string(),
                "Idle".to_string(),
                "2:45".to_string(),
                "0"
            )
        );

        // Once the booked cycle has actually run -> allow Completed display
        assert_eq!(
            resolve_pat_display_fields(&parsed, "unready", "Budi", true, Some("2:45")),
            (
                "Ready".to_string(),
                "Completed".to_string(),
                "--:--".to_string(),
                "1"
            )
        );
    }

    #[test]
    fn parse_thinq_state_handles_all_extended_running_and_error_states() {
        for raw in [
            "SOAK",
            "STEAM_SOFTENING",
            "COOLING",
            "WRINKLE_CARE",
            "RINSE_HOLD",
            "TUB_CLEAN",
            "ADD_DRAIN",
            "DEHYDRATION",
        ] {
            let payload = json!({
                "response": [{
                    "runState": { "currentState": raw },
                    "washer": { "remainHour": 0, "remainMinute": 18 }
                }]
            });
            let parsed = parse_thinq_state_payload("Mesin_Cuci_1", &payload);
            assert_eq!(parsed.state, "Running", "failed state for {raw}");
            assert_eq!(parsed.remain_time, "0:18");
            assert!(!parsed.is_run_completed);
        }

        for err_raw in ["ERROR", "DOOR_ERROR", "FAULT", "DIAGNOSIS"] {
            let payload = json!({
                "response": [{
                    "runState": { "currentState": err_raw },
                    "washer": { "remainHour": 0, "remainMinute": 0 }
                }]
            });
            let parsed = parse_thinq_state_payload("Mesin_Cuci_1", &payload);
            assert_eq!(parsed.state, "ERROR", "failed error state for {err_raw}");
            assert_eq!(parsed.run_state, "Error");
            assert!(!parsed.is_run_completed);
        }
    }

    #[test]
    fn thinq_http_loopback_poll_and_attributes_roundtrip() {
        use tokio::io::{AsyncReadExt, AsyncWriteExt};

        let rt = tokio::runtime::Builder::new_current_thread()
            .enable_all()
            .build()
            .unwrap();

        rt.block_on(async {
            let listener = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
            let addr = listener.local_addr().unwrap();

            let srv = tokio::spawn(async move {
                // 1) GET /devices, 2) GET /devices/lg-w1/state (attributes), 3) GET /devices/lg-w1/state (poll)
                for _ in 0..3 {
                    let (mut sock, _) = listener.accept().await.unwrap();
                    let mut buf = [0u8; 4096];
                    let n = sock.read(&mut buf).await.unwrap();
                    let req = String::from_utf8_lossy(&buf[..n]);
                    let first_line = req.lines().next().unwrap_or("");
                    assert!(req.to_lowercase().contains("authorization: bearer pat_ut_123"));
                    assert!(req.to_lowercase().contains("x-api-key: "));

                    let body = if first_line.starts_with("GET /devices ") {
                        json!({
                            "response": [{
                                "deviceId": "lg-w1",
                                "deviceInfo": {
                                    "alias": "UnitTest Washer HTTP",
                                    "deviceType": "DEVICE_WASHER"
                                }
                            }]
                        })
                    } else if first_line.starts_with("GET /devices/lg-w1/state ") {
                        json!({
                            "response": [{
                                "runState": { "currentState": "RINSING" },
                                "washer": { "remainHour": 0, "remainMinute": 14 }
                            }]
                        })
                    } else {
                        json!({ "error": format!("unexpected {first_line}") })
                    };
                    let s = serde_json::to_string(&body).unwrap();
                    let resp = format!(
                        "HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nContent-Length: {}\r\nConnection: close\r\n\r\n{}",
                        s.len(),
                        s
                    );
                    sock.write_all(resp.as_bytes()).await.unwrap();
                }
            });

            let client = shared_http_client().unwrap();
            let base = format!("http://{addr}");
            let attrs = get_machine_attributes_from_server(
                client,
                &base,
                "pat_ut_123",
                "ID",
                "UnitTest_Washer_HTTP",
            )
            .await;
            assert_eq!(attrs["device_id"], "lg-w1");
            assert_eq!(attrs["is_online"], true);
            assert_eq!(attrs["is_run_completed"], false);
            assert_eq!(attrs["raw_data"]["runState"]["currentState"], "RINSING");

            let dev = PatDeviceInfo {
                id: "lg-w1".into(),
                name: "UnitTest Washer HTTP".into(),
                device_type: "DEVICE_WASHER".into(),
            };
            let target_key = dev.name.replace(' ', "_");
            PER_MACHINE_NEXT_POLL
                .lock()
                .unwrap_or_else(|e| e.into_inner())
                .remove(&target_key);
            poll_pat_device(client, &base, "pat_ut_123", "ID", &json!({}), &dev).await;

            let sse_val = sse_manager::get_latest_state(&target_key).unwrap();
            assert!(
                sse_val.contains("UnitTest_Washer_HTTP|Running|Rinsing|0:14|"),
                "unexpected SSE payload: {sse_val}"
            );
            PER_MACHINE_NEXT_POLL
                .lock()
                .unwrap_or_else(|e| e.into_inner())
                .remove(&target_key);
            let _ = srv.await;
        });
    }

    #[test]
    fn lg_outage_triggers_degraded_and_reconnect_clears_next_poll_schedule() {
        register_success();
        assert!(!is_thinq_degraded());

        let m1 = "UnitTest_LG_Outage_1";
        let m2 = "UnitTest_LG_Outage_2";
        reset_machine_fail_streak(m1);
        reset_machine_fail_streak(m2);

        // Simulate repeated network failures across washers until degraded activates
        for i in 0..MAX_FAILURES_BEFORE_DEGRADED {
            let target = if i % 2 == 0 { m1 } else { m2 };
            handle_pat_poll_failure(target, "ready", false, 5000.0 + (i as f64), Some("network down"));
        }
        assert!(
            is_thinq_degraded(),
            "sustained poll network failures must activate THINQ_DEGRADED"
        );
        {
            let guard = PER_MACHINE_NEXT_POLL
                .lock()
                .unwrap_or_else(|e| e.into_inner());
            assert!(guard.contains_key(m1));
            assert!(guard.contains_key(m2));
        }

        // First successful response upon reconnect must exit degraded AND clear all per-machine backoffs
        register_success();
        assert!(!is_thinq_degraded());
        assert_eq!(consecutive_failure_count(), 0);
        {
            let guard = PER_MACHINE_NEXT_POLL
                .lock()
                .unwrap_or_else(|e| e.into_inner());
            assert!(
                !guard.contains_key(m1) && !guard.contains_key(m2),
                "register_success must clear stale poll backoffs for immediate full recovery"
            );
        }
    }

    #[test]
    fn initial_poll_suppresses_stale_end_and_logs_subsequent_real_completion() {
        let mut rec = CompletionRecord::default();
        // Very first poll after restart sees stale END from yesterday -> MUST NOT log!
        assert!(!should_emit_completion_log(&mut rec, true, 1000.0));
        assert!(rec.has_seen_initial_poll);
        assert!(rec.was_completed);
        // Repeated END -> still no log
        assert!(!should_emit_completion_log(&mut rec, true, 1500.0));
        // Real new wash starts (not completed) -> resets was_completed
        assert!(!should_emit_completion_log(&mut rec, false, 1600.0));
        // Real wash completes -> MUST emit completion log once!
        assert!(should_emit_completion_log(&mut rec, true, 2000.0));
        // Duplicate poll within dedupe window -> suppressed
        assert!(!should_emit_completion_log(&mut rec, true, 2050.0));
    }

    #[test]
    fn scan_retry_backoff_uses_300s_on_401_403_429_and_15s_on_5xx() {
        assert_eq!(compute_scan_retry_backoff(401), 300.0);
        assert_eq!(compute_scan_retry_backoff(403), 300.0);
        assert_eq!(compute_scan_retry_backoff(429), 300.0);
        assert_eq!(compute_scan_retry_backoff(500), 15.0);
        assert_eq!(compute_scan_retry_backoff(503), 15.0);
    }

    #[test]
    fn parse_thinq_state_handles_weighing_door_open_wash_and_reserved() {
        let p_weigh = parse_thinq_state_payload(
            "TestW",
            &json!({"response": {"runState": {"currentState": "WEIGHT_DETECTING"}}}),
        );
        assert_eq!(p_weigh.state, "Running");
        assert_eq!(p_weigh.run_state, "Detecting");

        let p_door = parse_thinq_state_payload(
            "TestW",
            &json!({"response": {"runState": {"currentState": "DOOR_OPEN"}}}),
        );
        assert_eq!(p_door.state, "ERROR");
        assert_eq!(p_door.run_state, "Error");

        let p_wash = parse_thinq_state_payload(
            "TestW",
            &json!({"response": {"runState": {"currentState": "WASH"}, "timer": {"remainHour": 0, "remainMinute": 28}}}),
        );
        assert_eq!(p_wash.state, "Running");
        assert_eq!(p_wash.run_state, "Wash");
        assert_eq!(p_wash.remain_time, "0:28");

        let p_res = parse_thinq_state_payload(
            "TestW",
            &json!({"response": {"runState": {"currentState": "DELAY_START"}}}),
        );
        assert_eq!(p_res.state, "Ready");
        assert_eq!(p_res.run_state, "Standby");
    }

    #[test]
    fn active_booking_poll_interval_is_capped_at_30s() {
        // Active booking waiting for customer to press Start -> capped at 30s
        assert_eq!(
            cap_poll_interval_for_active_booking(120, "unready", false, false, "Budi"),
            30
        );
        assert_eq!(
            cap_poll_interval_for_active_booking(20, "unready", false, false, "Budi"),
            20
        );
        // Idle / ready machine with no customer -> keeps 120s
        assert_eq!(
            cap_poll_interval_for_active_booking(120, "ready", false, false, "-"),
            120
        );
        // Already running -> keeps base interval
        assert_eq!(
            cap_poll_interval_for_active_booking(60, "unready", true, false, "Budi"),
            60
        );
    }

    #[test]
    fn is_lg_entity_in_records_matches_renamed_lg_and_rejects_manual_washer() {
        let records = vec![
            database::MachineRecord {
                id: 1,
                name: "Mesin Cuci VIP".into(),
                url: "LG_Washer_Cloud_01".into(),
                key: "cuci".into(),
                machine_type: "cuci".into(),
                sort_order: 1,
                external_id: Some("lg-dev-1".into()),
                provider: "lg_thinq".into(),
                is_active: true,
                created_at: None,
            },
            database::MachineRecord {
                id: 2,
                name: "Mesin Cuci Manual".into(),
                url: "-".into(),
                key: "cuci".into(),
                machine_type: "cuci".into(),
                sort_order: 2,
                external_id: None,
                provider: "manual".into(),
                is_active: true,
                created_at: None,
            },
        ];
        assert_eq!(is_lg_entity_in_records("Mesin_Cuci_VIP", &records), Some(true));
        assert_eq!(is_lg_entity_in_records("LG_Washer_Cloud_01", &records), Some(true));
        assert_eq!(is_lg_entity_in_records("Mesin_Cuci_Manual", &records), Some(false));
    }

    #[test]
    fn in_flight_thinq_poll_is_discarded_when_session_mutates_during_http() {
        let rt = tokio::runtime::Builder::new_current_thread()
            .enable_all()
            .build()
            .unwrap();
        rt.block_on(async {
            let root = std::env::temp_dir().join(format!(
                "smartlaundry_inflight_poll_{}",
                Uuid::new_v4()
            ));
            std::fs::create_dir_all(root.join("SmartLaundry")).unwrap();
            let prev_appdata = std::env::var_os("APPDATA");
            std::env::set_var("APPDATA", &root);
            config::load_config();
            let _ = database::init_db();

            let listener = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
            let addr = listener.local_addr().unwrap();

            let srv = tokio::spawn(async move {
                use tokio::io::{AsyncReadExt, AsyncWriteExt};
                let (mut sock, _) = listener.accept().await.unwrap();
                let mut buf = [0u8; 2048];
                let _ = sock.read(&mut buf).await;
                // Simulate 150ms cloud latency while cashier mutates the machine session mid-flight
                tokio::time::sleep(Duration::from_millis(150)).await;
                let body = json!({
                    "response": [{
                        "runState": { "currentState": "END" },
                        "timer": { "remainHour": 0, "remainMinute": 0 }
                    }]
                });
                let s = serde_json::to_string(&body).unwrap();
                let resp = format!(
                    "HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nContent-Length: {}\r\nConnection: close\r\n\r\n{}",
                    s.len(),
                    s
                );
                sock.write_all(resp.as_bytes()).await.unwrap();
            });

            let dev = PatDeviceInfo {
                id: "lg-inflight-1".into(),
                name: "UnitTest InFlight Washer".into(),
                device_type: "DEVICE_WASHER".into(),
            };
            let target_key = "UnitTest_InFlight_Washer";
            machine_manager::stop_machine_monitoring(target_key, "test_reset");
            PER_MACHINE_NEXT_POLL
                .lock()
                .unwrap_or_else(|e| e.into_inner())
                .remove(target_key);

            let client = shared_http_client().unwrap();
            let base = format!("http://{addr}");
            let cfg_val = json!({});

            let poll_fut = poll_pat_device(client, &base, "pat_ut", "ID", &cfg_val, &dev);
            let mutate_fut = async {
                tokio::time::sleep(Duration::from_millis(40)).await;
                let (_, code) = machine_manager::start_machine_monitoring(
                    target_key,
                    Some("Rina"),
                    Some("+628123450000"),
                    "kasir",
                    300,
                    Some(888),
                );
                assert_eq!(code, 200);
            };
            tokio::join!(poll_fut, mutate_fut);
            let _ = srv.await;

            // Stale END response MUST have been discarded; Rina's booking SSE must remain intact!
            let sse_after = sse_manager::get_latest_state(target_key).unwrap_or_default();
            assert!(
                sse_after.contains("Rina"),
                "stale in-flight poll must NOT overwrite newly assigned customer Rina: {sse_after}"
            );
            assert!(
                !sse_after.contains("|Completed|"),
                "stale END poll must be discarded: {sse_after}"
            );

            machine_manager::stop_machine_monitoring(target_key, "test_cleanup");
            PER_MACHINE_NEXT_POLL
                .lock()
                .unwrap_or_else(|e| e.into_inner())
                .remove(target_key);
            if let Some(v) = prev_appdata {
                std::env::set_var("APPDATA", v);
            } else {
                std::env::remove_var("APPDATA");
            }
            config::load_config();
            let _ = std::fs::remove_dir_all(&root);
        });
    }

    #[test]
    fn swapped_washers_strict_two_pass_prevents_url_hijack() {
        let rows = vec![
            database::MachineRecord {
                id: 1,
                name: "Mesin Cuci 2".into(),
                url: "Mesin_Cuci_1".into(),
                key: "cuci".into(),
                machine_type: "cuci".into(),
                sort_order: 1,
                provider: "lg_thinq".into(),
                external_id: Some("lg-1".into()),
                is_active: true,
                created_at: None,
            },
            database::MachineRecord {
                id: 2,
                name: "Mesin Cuci 1".into(),
                url: "-".into(),
                key: "cuci".into(),
                machine_type: "cuci".into(),
                sort_order: 2,
                provider: "manual".into(),
                external_id: None,
                is_active: true,
                created_at: None,
            },
        ];

        assert_eq!(
            is_lg_entity_in_records("Mesin Cuci 1", &rows),
            Some(false),
            "Manual 'Mesin Cuci 1' must NOT be misidentified as LG via Row 1's stale url"
        );
        assert_eq!(is_lg_entity_in_records("Mesin Cuci 2", &rows), Some(true));
        assert_eq!(is_lg_entity_in_records("lg-1", &rows), Some(true));
    }
}
