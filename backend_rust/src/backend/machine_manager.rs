//! Central machine state machine, booking/countdown manager, Ghost Session Hijacking
//! prevention, <= 3-minute completion WA triggers, and recovery after restart
//! (1:1 clone of `machine_manager.py`).

use super::{database, debug_manager, lg_manager, sse_manager, tuya_manager, wa_bridge};
use chrono::{Datelike, Duration as ChronoDuration, Local, NaiveDateTime};
use rusqlite::{params, Connection};
use serde::{Deserialize, Serialize};
use std::collections::{HashMap, HashSet};
use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::{Arc, LazyLock, Mutex, OnceLock};
use std::time::Duration;

const DATETIME_FMT: &str = "%Y-%m-%d %H:%M:%S";

#[derive(Debug, Clone, Default, Serialize, Deserialize, PartialEq, Eq)]
pub struct CustomerSessionInfo {
    pub name: Option<String>,
    pub phone: Option<String>,
    pub order_id: Option<i64>,
}

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
pub struct StateTransitionTracker {
    pub last_state: String,
    pub wa_start_sent: bool,
    pub wa_completion_sent: bool,
    pub cycle_completed: bool,
    pub saw_running: bool,
    #[serde(skip)]
    pub wait_prev_cycle_finish_until: Option<NaiveDateTime>,
    #[serde(skip)]
    pub min_active_run_guard_until: Option<NaiveDateTime>,
}

impl Default for StateTransitionTracker {
    fn default() -> Self {
        Self {
            last_state: "Idle".to_string(),
            wa_start_sent: false,
            wa_completion_sent: false,
            cycle_completed: false,
            saw_running: false,
            wait_prev_cycle_finish_until: None,
            min_active_run_guard_until: None,
        }
    }
}

static MACHINE_STATUS: LazyLock<Mutex<HashMap<String, Option<NaiveDateTime>>>> =
    LazyLock::new(|| Mutex::new(HashMap::new()));
static CUSTOMER_INFO: LazyLock<Mutex<HashMap<String, CustomerSessionInfo>>> =
    LazyLock::new(|| Mutex::new(HashMap::new()));
static LAST_RELEASE_REASON: LazyLock<Mutex<HashMap<String, String>>> =
    LazyLock::new(|| Mutex::new(HashMap::new()));
static IN_FLIGHT_ORDER_WA: LazyLock<Mutex<HashSet<i64>>> =
    LazyLock::new(|| Mutex::new(HashSet::new()));
static ACTIVE_COUNTDOWN_THREADS: LazyLock<Mutex<HashMap<String, bool>>> =
    LazyLock::new(|| Mutex::new(HashMap::new()));
static COUNTDOWN_GENERATION: LazyLock<Mutex<HashMap<String, u64>>> =
    LazyLock::new(|| Mutex::new(HashMap::new()));
static SESSION_MUTATION_VERSION: LazyLock<Mutex<HashMap<String, u64>>> =
    LazyLock::new(|| Mutex::new(HashMap::new()));
static STATE_TRANSITIONS: LazyLock<Mutex<HashMap<String, StateTransitionTracker>>> =
    LazyLock::new(|| Mutex::new(HashMap::new()));

/// Returns the monotonic mutation counter for `entity_id` (bumped on every start/stop/finish/replace/expire).
/// Used by `lg_manager::poll_pat_device` to discard stale in-flight ThinQ HTTP responses that started
/// before a cashier mutation.
pub fn session_mutation_version(entity_id: &str) -> u64 {
    let key = entity_id.trim().to_lowercase();
    SESSION_MUTATION_VERSION
        .lock()
        .unwrap_or_else(|e| e.into_inner())
        .get(&key)
        .copied()
        .unwrap_or(0)
}

/// Bumps session mutation version externally (e.g. on machine rename/delete) so in-flight
/// ThinQ polls for an old sensor key are safely discarded instead of resurrecting ghost cards.
pub fn bump_mutation_for_entity(entity_id: &str) -> u64 {
    bump_session_mutation_version(entity_id)
}

fn bump_session_mutation_version(entity_id: &str) -> u64 {
    let key = entity_id.trim().to_lowercase();
    let mut guard = SESSION_MUTATION_VERSION
        .lock()
        .unwrap_or_else(|e| e.into_inner());
    let next = guard.get(&key).copied().unwrap_or(0).saturating_add(1);
    guard.insert(key, next);
    next
}

fn is_current_countdown_gen(entity_id: &str, gen: u64) -> bool {
    let current_gen = COUNTDOWN_GENERATION
        .lock()
        .unwrap_or_else(|e| e.into_inner())
        .get(entity_id)
        .copied()
        .unwrap_or(0);
    let is_active = ACTIVE_COUNTDOWN_THREADS
        .lock()
        .unwrap_or_else(|e| e.into_inner())
        .get(entity_id)
        .copied()
        .unwrap_or(false);
    current_gen == gen && is_active
}
static MACHINE_OP_LOCKS: LazyLock<Mutex<HashMap<String, Arc<Mutex<()>>>>> =
    LazyLock::new(|| Mutex::new(HashMap::new()));
static STARTED_SESSION_META: LazyLock<Mutex<HashMap<String, (Option<i64>, Option<String>, std::time::Instant)>>> =
    LazyLock::new(|| Mutex::new(HashMap::new()));
static STARTING_SESSIONS: LazyLock<Mutex<HashMap<String, (Option<i64>, Option<String>, std::time::Instant)>>> =
    LazyLock::new(|| Mutex::new(HashMap::new()));
static RUNTIME_HANDLE: OnceLock<tokio::runtime::Handle> = OnceLock::new();

struct StartingSessionGuard {
    entity_id: String,
}

impl StartingSessionGuard {
    fn enter(entity_id: &str, order_id: Option<i64>, customer_name: Option<&str>) -> Self {
        STARTING_SESSIONS
            .lock()
            .unwrap_or_else(|e| e.into_inner())
            .insert(
                entity_id.to_string(),
                (
                    order_id,
                    customer_name.map(str::to_string),
                    std::time::Instant::now(),
                ),
            );
        Self {
            entity_id: entity_id.to_string(),
        }
    }
}

impl Drop for StartingSessionGuard {
    fn drop(&mut self) {
        STARTING_SESSIONS
            .lock()
            .unwrap_or_else(|e| e.into_inner())
            .remove(&self.entity_id);
    }
}

/// Returns `true` when `entity_id` currently has an active customer, active timer/unready lock,
/// or an in-flight start reservation — used to block destructive renames/deletes mid-cycle.
pub fn is_machine_occupied(entity_id: &str) -> bool {
    if get_starting_session(entity_id).is_some() {
        return true;
    }
    if get_machine_status(entity_id) == "unready" {
        return true;
    }
    get_customer_info(entity_id)
        .and_then(|c| c.name)
        .map(|n| {
            let t = n.trim();
            !t.is_empty() && t != "-"
        })
        .unwrap_or(false)
}

/// Returns active in-flight start reservation `(order_id, customer_name)` while a start/replace
/// command is waiting on IoT hardware (valid up to 30s) so timeout recovery avoids split-brain.
pub fn get_starting_session(entity_id: &str) -> Option<(Option<i64>, Option<String>)> {
    let guard = STARTING_SESSIONS.lock().unwrap_or_else(|e| e.into_inner());
    let (oid, name, ts) = guard.get(entity_id)?;
    if ts.elapsed().as_secs() < 30 {
        Some((*oid, name.clone()))
    } else {
        None
    }
}

fn machine_op_mutex(entity_id: &str) -> Arc<Mutex<()>> {
    let key = entity_id.trim().to_lowercase();
    let mut guard = MACHINE_OP_LOCKS.lock().unwrap_or_else(|e| e.into_inner());
    guard
        .entry(key)
        .or_insert_with(|| Arc::new(Mutex::new(())))
        .clone()
}

fn check_active_session_conflict(
    entity_id: &str,
    order_id: Option<i64>,
    customer_name: Option<&str>,
) -> Option<(String, u16)> {
    if let Some((st_oid, st_name)) = get_starting_session(entity_id) {
        if let (Some(req_oid), Some(act_oid)) = (order_id.filter(|&o| o > 0), st_oid.filter(|&o| o > 0)) {
            if req_oid == act_oid {
                return Some(("already_started".to_string(), 200));
            }
        }
        let st_label = st_name
            .as_deref()
            .map(str::trim)
            .filter(|s| !s.is_empty() && *s != "-")
            .unwrap_or("pelanggan lain");
        if order_id.is_none() {
            if let Some(req_name) = customer_name.map(str::trim).filter(|s| !s.is_empty() && *s != "-") {
                if st_label.eq_ignore_ascii_case(req_name) {
                    return Some(("already_started".to_string(), 200));
                }
            }
        }
        return Some((
            format!("Mesin {entity_id} sedang diproses untuk {st_label}. Mohon tunggu sebentar."),
            409,
        ));
    }
    if get_machine_status(entity_id) != "unready" {
        return None;
    }
    let active = get_customer_info(entity_id)?;
    let active_name = active
        .name
        .as_deref()
        .map(str::trim)
        .filter(|s| !s.is_empty() && *s != "-")?;

    if let (Some(req_oid), Some(act_oid)) = (order_id.filter(|&o| o > 0), active.order_id.filter(|&o| o > 0)) {
        if req_oid == act_oid {
            return Some(("already_started".to_string(), 200));
        }
    }

    if order_id.is_none() {
        if let Some(req_name) = customer_name.map(str::trim).filter(|s| !s.is_empty() && *s != "-") {
            let is_recent = STARTED_SESSION_META
                .lock()
                .unwrap_or_else(|e| e.into_inner())
                .get(entity_id)
                .map(|(_, _, ts)| ts.elapsed().as_secs() < 20)
                .unwrap_or(false);
            if is_recent && active_name.eq_ignore_ascii_case(req_name) {
                return Some(("already_started".to_string(), 200));
            }
        }
    }

    Some((
        format!(
            "Mesin {entity_id} sedang aktif dipakai oleh {active_name}. Gunakan menu Ganti Pelanggan jika ingin mengganti."
        ),
        409,
    ))
}

/// Returns true only when `run_state` represents a genuinely active machine cycle.
pub fn is_active_run_state(run_state: &str) -> bool {
    let val = run_state.trim().to_lowercase();
    if val.is_empty()
        || matches!(
            val.as_str(),
            "idle"
                | "-"
                | "ready"
                | "standby"
                | "initial"
                | "completed"
                | "end"
                | "finish"
                | "finished"
                | "unknown"
                | "error"
                | "error_occurred"
                | "fault"
                | "diagnosis"
                | "stop"
                | "offline"
                | "offline (terputus)"
                | "relay on"
        )
    {
        return false;
    }
    if val.contains("error") || val.contains("fault") || val.contains("offline") {
        return false;
    }
    true
}

/// Parses ThinQ `"H:MM"` or `"M"` remaining string into integer minutes, or `None` if unavailable.
pub fn parse_thinq_remain_minutes(remain_time_str: &str) -> Option<i64> {
    let raw = remain_time_str.trim();
    if raw.is_empty() || matches!(raw, "--:--" | "-" | "None" | "null") {
        return None;
    }
    let parts: Vec<&str> = raw.split(':').collect();
    if parts.len() == 1 {
        parts[0].trim().parse::<i64>().ok().map(|v| v.max(0))
    } else if parts.len() >= 2 {
        match (
            parts[0].trim().parse::<i64>(),
            parts[1].trim().parse::<i64>(),
        ) {
            (Ok(p0), Ok(p1)) => Some((p0 * 60 + p1).max(0)),
            _ => None,
        }
    } else {
        None
    }
}

/// Returns the most recent release reason for `entity_id` (`"completed"`, `"booking_expired"`, `"stopped"`, `"replaced"`), or `""`.
pub fn get_last_release_reason(entity_id: &str) -> String {
    LAST_RELEASE_REASON
        .lock()
        .unwrap_or_else(|e| e.into_inner())
        .get(entity_id)
        .cloned()
        .unwrap_or_default()
}

/// Returns whether the active booking/session for `entity_id` has observed a genuine running state.
pub fn has_saw_running(entity_id: &str) -> bool {
    STATE_TRANSITIONS
        .lock()
        .unwrap_or_else(|e| e.into_inner())
        .get(entity_id)
        .map(|t| t.saw_running)
        .unwrap_or(false)
}

fn rollback_early_wa_flag_if_still_active(entity_id: &str, expected_order_id: Option<i64>) {
    let same_session = match expected_order_id {
        Some(oid) => get_customer_info(entity_id).and_then(|c| c.order_id) == Some(oid),
        None => get_customer_info(entity_id).is_some(),
    };
    if !same_session {
        return;
    }
    {
        let mut tr_guard = STATE_TRANSITIONS.lock().unwrap_or_else(|e| e.into_inner());
        if let Some(tr) = tr_guard.get_mut(entity_id) {
            if !tr.cycle_completed {
                tr.wa_completion_sent = false;
            }
        }
    }
    database::update_active_timer_checkpoint(
        entity_id,
        &database::TimerCheckpointUpdate {
            remain_seconds: get_remaining_seconds(entity_id).max(0),
            wa_completion_sent: Some(false),
            ..Default::default()
        },
    );
}

fn dispatch_completion_wa(
    phone: &str,
    customer_name: Option<&str>,
    entity_id: &str,
    order_id: Option<i64>,
    wa_message: Option<&str>,
    force: bool,
) -> bool {
    if phone.trim().is_empty() {
        return false;
    }
    let eff_oid = order_id.filter(|&id| id > 0);
    if let Some(oid) = eff_oid {
        let mut guard = IN_FLIGHT_ORDER_WA.lock().unwrap_or_else(|e| e.into_inner());
        if !force && guard.contains(&oid) {
            debug_manager::log_stdout(&format!(
                "[WA] Completion WA already in-flight for order #{oid} on {entity_id}. Skipping duplicate task."
            ));
            return false;
        }
        guard.insert(oid);
    }

    let p = phone.to_string();
    let n = customer_name
        .filter(|s| !s.trim().is_empty())
        .unwrap_or("Pelanggan")
        .to_string();
    let eid = entity_id.to_string();
    let custom_msg = wa_message
        .filter(|s| !s.trim().is_empty())
        .map(str::to_string);

    spawn_bg_async(async move {
        struct InFlightGuard(Option<i64>);
        impl Drop for InFlightGuard {
            fn drop(&mut self) {
                if let Some(oid) = self.0 {
                    IN_FLIGHT_ORDER_WA
                        .lock()
                        .unwrap_or_else(|e| e.into_inner())
                        .remove(&oid);
                }
            }
        }
        let _guard = InFlightGuard(eff_oid);

        let res = if let Some(msg) = custom_msg {
            let r = wa_bridge::send_wa_message_with_meta(
                &p,
                &msg,
                true,
                Some(&eid),
                Some("complete"),
                eff_oid,
            )
            .await;
            if r.success && !r.skipped {
                database::log_wa_sent(&eid, "complete", &p);
                if let Some(oid) = eff_oid {
                    database::mark_order_wa_completion_sent(oid);
                }
            }
            r
        } else {
            wa_bridge::send_wa_cucian_selesai_for_order(&p, &n, &eid, eff_oid).await
        };

        if !res.success && !res.skipped {
            let queued = eff_oid
                .map(database::has_pending_wa_outbox_for_order)
                .unwrap_or(false);
            if !queued {
                debug_manager::log_stdout(&format!(
                    "[WA] Completion WA failed without outbox queue for {eid} (order={eff_oid:?}); resetting early wa_completion_sent flag for retry on cycle end."
                ));
                rollback_early_wa_flag_if_still_active(&eid, eff_oid);
            }
        }
    });
    true
}

/// Registers the shared Tokio runtime handle for spawning background WA notifications.
pub fn init_runtime(rt: &tokio::runtime::Handle) {
    let _ = RUNTIME_HANDLE.set(rt.clone());
}

fn spawn_bg_async<F>(fut: F)
where
    F: std::future::Future<Output = ()> + Send + 'static,
{
    if let Ok(handle) = tokio::runtime::Handle::try_current() {
        handle.spawn(fut);
    } else if let Some(handle) = RUNTIME_HANDLE.get() {
        handle.spawn(fut);
    } else {
        std::thread::spawn(move || {
            let rt = tokio::runtime::Builder::new_current_thread()
                .enable_all()
                .build()
                .expect("temporary tokio runtime");
            rt.block_on(fut);
        });
    }
}

fn format_dt(dt: NaiveDateTime) -> String {
    dt.format(DATETIME_FMT).to_string()
}

/// Returns `"unready"` when an active timer/booking window is running, otherwise `"ready"`.
pub fn get_machine_status(entity_id: &str) -> String {
    let now = Local::now().naive_local();
    let guard = MACHINE_STATUS.lock().unwrap_or_else(|e| e.into_inner());
    if let Some(Some(end_time)) = guard.get(entity_id) {
        if now < *end_time {
            return "unready".to_string();
        }
    }
    "ready".to_string()
}

/// Returns the stored end `NaiveDateTime` for `entity_id`, if any.
pub fn get_machine_end_time(entity_id: &str) -> Option<NaiveDateTime> {
    MACHINE_STATUS
        .lock()
        .unwrap_or_else(|e| e.into_inner())
        .get(entity_id)
        .copied()
        .flatten()
}

/// Updates the in-memory end `NaiveDateTime` for `entity_id`.
pub fn set_machine_end_time(entity_id: &str, end_time: NaiveDateTime) {
    MACHINE_STATUS
        .lock()
        .unwrap_or_else(|e| e.into_inner())
        .insert(entity_id.to_string(), Some(end_time));
}

/// Removes any in-memory end `NaiveDateTime` tracked for `entity_id`.
pub fn clear_machine_end_time(entity_id: &str) {
    MACHINE_STATUS
        .lock()
        .unwrap_or_else(|e| e.into_inner())
        .remove(entity_id);
}

/// Returns a snapshot of all machine keys currently tracked in `machine_status`.
pub fn get_active_machine_names() -> Vec<String> {
    MACHINE_STATUS
        .lock()
        .unwrap_or_else(|e| e.into_inner())
        .keys()
        .cloned()
        .collect()
}

/// Returns whether `wa_start_sent` is currently marked for `entity_id`.
pub fn is_wa_start_sent(entity_id: &str) -> bool {
    STATE_TRANSITIONS
        .lock()
        .unwrap_or_else(|e| e.into_inner())
        .get(entity_id)
        .map(|t| t.wa_start_sent)
        .unwrap_or(false)
}

fn is_placeholder_name(name: &str) -> bool {
    matches!(
        name.trim().to_lowercase().as_str(),
        "pelanggan" | "guest" | "" | "-" | "unknown"
    )
}

/// Finds the most recent active order ID within the last 48 hours for a customer
/// (prioritizing orders whose completion WA has not yet been sent).
pub fn get_active_order_for_customer_with_conn(
    conn: &Connection,
    phone: Option<&str>,
    name: Option<&str>,
) -> Option<i64> {
    let normalized_phone = phone.and_then(wa_bridge::normalize_phone);
    let cutoff = (Local::now().naive_local() - ChronoDuration::hours(48))
        .format("%Y-%m-%dT%H:%M:%S%.6f")
        .to_string();

    let Ok(mut stmt) = conn.prepare(
        "SELECT id, customer_phone, customer_name FROM orders \
         WHERE LOWER(COALESCE(status, '')) NOT IN ('completed', 'bypass clear', 'cancelled') \
         AND order_date >= ?1 \
         ORDER BY COALESCE(wa_completion_sent, 0) ASC, id DESC",
    ) else {
        return None;
    };

    let Ok(rows) = stmt.query_map(params![cutoff], |row| {
        Ok((
            row.get::<_, i64>(0)?,
            row.get::<_, Option<String>>(1)?,
            row.get::<_, Option<String>>(2)?,
        ))
    }) else {
        return None;
    };

    for (oid, ophone_opt, oname_opt) in rows.flatten() {
        let dec_ophone = database::decrypt_opt(ophone_opt).unwrap_or_default();
        let dec_oname = database::decrypt_opt(oname_opt).unwrap_or_default();
        let norm_ophone = (!dec_ophone.is_empty())
            .then(|| wa_bridge::normalize_phone(&dec_ophone))
            .flatten();

        let mut matched = false;
        if let (Some(ref target_phone), Some(ref row_phone)) = (&normalized_phone, &norm_ophone) {
            if row_phone == target_phone {
                matched = true;
            } else {
                // Both have valid phones and they differ -> distinct customers sharing the same name.
                continue;
            }
        }
        if !matched && !dec_oname.is_empty() {
            if let Some(n) = name {
                let n1 = dec_oname.trim().to_lowercase();
                let n2 = n.trim().to_lowercase();
                if n1 == n2 && !is_placeholder_name(&n2) {
                    matched = true;
                }
            }
        }
        if matched {
            return Some(oid);
        }
    }
    None
}

/// Finds the most recent active order ID for a customer.
pub fn get_active_order_for_customer(phone: Option<&str>, name: Option<&str>) -> Option<i64> {
    database::get_db_connection()
        .ok()
        .and_then(|conn| get_active_order_for_customer_with_conn(&conn, phone, name))
}

/// Checks if a customer still has pending/unstarted wash or dry runs in active orders.
pub fn has_pending_items_in_orders_with_conn(
    conn: &Connection,
    phone: Option<&str>,
    name: Option<&str>,
    order_id: Option<i64>,
) -> bool {
    let normalized_phone = phone.and_then(wa_bridge::normalize_phone);
    let mut matching_order_ids: Vec<i64> = Vec::new();

    let explicit_oid = order_id.filter(|&id| id > 0);
    if let Some(oid) = explicit_oid {
        // Explicit order_id: do NOT exclude 'finished' (Flutter may set it while dryers are still pending);
        // rely on exact usage count below and never bleed into other orders for the same customer.
        let found: Option<i64> = conn
            .query_row(
                "SELECT id FROM orders WHERE id = ?1 \
                 AND LOWER(COALESCE(status, '')) NOT IN ('completed', 'bypass clear', 'cancelled')",
                params![oid],
                |r| r.get(0),
            )
            .ok();
        if let Some(id) = found {
            matching_order_ids.push(id);
        }
    }

    if matching_order_ids.is_empty() && explicit_oid.is_none() {
        let cutoff = (Local::now().naive_local() - ChronoDuration::hours(48))
            .format("%Y-%m-%dT%H:%M:%S%.6f")
            .to_string();
        if let Ok(mut stmt) = conn.prepare(
            "SELECT id, customer_phone, customer_name FROM orders \
             WHERE LOWER(COALESCE(status, '')) NOT IN ('completed', 'finished', 'bypass clear', 'cancelled') \
             AND order_date >= ?1 ORDER BY id DESC",
        ) {
            if let Ok(rows) = stmt.query_map(params![cutoff], |row| {
                Ok((
                    row.get::<_, i64>(0)?,
                    row.get::<_, Option<String>>(1)?,
                    row.get::<_, Option<String>>(2)?,
                ))
            }) {
                for (oid, ophone_opt, oname_opt) in rows.flatten() {
                    let dec_ophone = database::decrypt_opt(ophone_opt).unwrap_or_default();
                    let dec_oname = database::decrypt_opt(oname_opt).unwrap_or_default();
                    let norm_ophone = (!dec_ophone.is_empty())
                        .then(|| wa_bridge::normalize_phone(&dec_ophone))
                        .flatten();
                    let mut matched = false;
                    if let (Some(ref target_phone), Some(ref row_phone)) =
                        (&normalized_phone, &norm_ophone)
                    {
                        if row_phone == target_phone {
                            matched = true;
                        } else {
                            // Distinct valid phone numbers -> never collide on customer name.
                            continue;
                        }
                    }
                    if !matched && !dec_oname.is_empty() {
                        if let Some(n) = name {
                            let n1 = dec_oname.trim().to_lowercase();
                            let n2 = n.trim().to_lowercase();
                            if n1 == n2 && !is_placeholder_name(&n2) {
                                matched = true;
                            }
                        }
                    }
                    if matched {
                        matching_order_ids.push(oid);
                    }
                }
            }
        }
    }

    if matching_order_ids.is_empty() {
        return false;
    }

    let mut total_remaining: i64 = 0;
    for oid in matching_order_ids {
        let Ok(mut stmt) = conn.prepare(
            "SELECT oi.item_name, oi.quantity, t.machine_type \
             FROM order_items oi \
             LEFT JOIN transactions t ON oi.item_id = t.id \
             WHERE oi.order_id = ?1",
        ) else {
            continue;
        };
        let Ok(items) = stmt.query_map(params![oid], |row| {
            let qty = database::parse_order_item_quantity_ref(row.get_ref(1)?, 1);
            Ok((
                row.get::<_, Option<String>>(0)?,
                qty,
                row.get::<_, Option<String>>(2)?,
            ))
        }) else {
            continue;
        };

        let mut total_wash: i64 = 0;
        let mut total_dry: i64 = 0;
        for (item_name_opt, qty, mtype_opt) in items.flatten() {
            let m_type = mtype_opt.unwrap_or_default().to_lowercase();
            let n = item_name_opt.unwrap_or_default().to_lowercase();
            let is_paket = m_type == "paket_cuci_kering";
            let is_toko = m_type == "toko" || m_type == "stok";
            let is_iron = !is_toko
                && (m_type == "gosok"
                    || m_type == "iron"
                    || ((n.contains("gosok") || n.contains("setrika") || n.contains("iron"))
                        && m_type != "cuci"
                        && m_type != "pengering"
                        && m_type != "kering"
                        && !is_paket));
            let is_wash = !is_toko
                && !is_iron
                && (is_paket
                    || m_type == "cuci"
                    || ((n.contains("cuci") || n.contains("wash")) && !n.contains("kering saja")));
            let is_dry = !is_toko
                && !is_iron
                && (is_paket
                    || m_type == "pengering"
                    || m_type == "kering"
                    || crate::app::utils::contains_dryer_keyword(&n));
            if is_wash {
                total_wash += qty;
            }
            if is_dry {
                total_dry += qty;
            }
        }

        if total_wash + total_dry == 0 {
            continue;
        }

        let mtype_expr = if database::machines_has_column(conn, "machine_type") {
            "LOWER(COALESCE(NULLIF(TRIM(m.machine_type), ''), COALESCE(TRIM(m.key), '')))"
        } else {
            "LOWER(COALESCE(TRIM(m.key), ''))"
        };

        let wash_sql = format!(
            "SELECT COUNT(*) FROM machine_usage_history muh \
             LEFT JOIN machines m ON muh.machine_id = m.id \
             WHERE muh.order_id = ?1 AND muh.status IN ('Success', 'Bypass Clear') \
             AND ( \
                 {mtype_expr} = 'cuci' \
                 OR ( \
                     (m.id IS NULL OR {mtype_expr} = '') \
                     AND ( \
                         LOWER(muh.machine_name) LIKE '%bypass clear (cuci)%' \
                         OR ((LOWER(muh.machine_name) LIKE '%cuci%' OR LOWER(muh.machine_name) LIKE '%wash%') \
                             AND LOWER(muh.machine_name) NOT LIKE '%pengering%' \
                             AND LOWER(muh.machine_name) NOT LIKE '%dry%') \
                     ) \
                 ) \
             )"
        );
        let used_wash: i64 = conn
            .query_row(&wash_sql, params![oid], |r| r.get(0))
            .unwrap_or(0);

        let dry_sql = format!(
            "SELECT COUNT(*) FROM machine_usage_history muh \
             LEFT JOIN machines m ON muh.machine_id = m.id \
             WHERE muh.order_id = ?1 AND muh.status IN ('Success', 'Bypass Clear') \
             AND ( \
                 {mtype_expr} IN ('pengering', 'kering') \
                 OR ( \
                     (m.id IS NULL OR {mtype_expr} = '') \
                     AND ( \
                         LOWER(muh.machine_name) LIKE '%bypass clear (pengering)%' \
                         OR LOWER(muh.machine_name) LIKE '%pengering%' \
                         OR LOWER(muh.machine_name) LIKE '%kering%' \
                         OR LOWER(muh.machine_name) LIKE '%dry%' \
                     ) \
                 ) \
             )"
        );
        let used_dry: i64 = conn
            .query_row(&dry_sql, params![oid], |r| r.get(0))
            .unwrap_or(0);

        total_remaining += (total_wash - used_wash).max(0) + (total_dry - used_dry).max(0);
    }

    total_remaining > 0
}

/// Checks if the customer has any pending/unstarted laundry or drying runs in active orders.
pub fn has_pending_items_in_orders(
    phone: Option<&str>,
    name: Option<&str>,
    order_id: Option<i64>,
) -> bool {
    database::get_db_connection()
        .ok()
        .map(|conn| has_pending_items_in_orders_with_conn(&conn, phone, name, order_id))
        .unwrap_or(false)
}

/// Returns whether `cycle_completed` has already been marked for `entity_id`.
pub fn is_cycle_completed(entity_id: &str) -> bool {
    STATE_TRANSITIONS
        .lock()
        .unwrap_or_else(|e| e.into_inner())
        .get(entity_id)
        .map(|t| t.cycle_completed)
        .unwrap_or(false)
}

/// Checks if a specific machine is currently in an active running or booked cycle.
pub fn is_machine_actively_running(eid: &str) -> bool {
    let (wa_done, cycle_done, saw_running, wa_start_sent, last_st) = {
        let guard = STATE_TRANSITIONS.lock().unwrap_or_else(|e| e.into_inner());
        let tr = guard.get(eid);
        (
            tr.map(|t| t.wa_completion_sent).unwrap_or(false),
            tr.map(|t| t.cycle_completed).unwrap_or(false),
            tr.map(|t| t.saw_running).unwrap_or(false),
            tr.map(|t| t.wa_start_sent).unwrap_or(false),
            tr.map(|t| t.last_state.clone()).unwrap_or_default(),
        )
    };
    if wa_done || cycle_done {
        return false;
    }

    if let Some(st) = sse_manager::get_latest_state(eid) {
        let parts: Vec<&str> = st.split('|').collect();
        if parts.len() >= 3 {
            let state_val = parts[1].trim().to_uppercase();
            let run_st_val = parts[2].trim().to_lowercase();
            let is_comp = parts.get(6).map(|s| s.trim()).unwrap_or("0");
            if is_comp == "1" || matches!(run_st_val.as_str(), "completed" | "end") {
                return false;
            }
            if !matches!(run_st_val.as_str(), "idle" | "-" | "unknown")
                && (matches!(state_val.as_str(), "RUNNING" | "RUN")
                    || is_active_run_state(&run_st_val))
            {
                return true;
            }
        }
    }

    if tuya_manager::resolve_tuya_device(eid).is_some() {
        if let Some(status) = tuya_manager::get_cached_dryer_status(eid) {
            if status.success && status.switch && get_remaining_seconds(eid) > 10 {
                return true;
            }
        }
    }

    let rem_sec = get_remaining_seconds(eid);
    if rem_sec > 10 {
        if saw_running
            || wa_start_sent
            || is_active_run_state(&last_st)
            || last_st.contains("Running")
            || last_st.contains("Offline")
            || last_st.contains("Menit")
        {
            return true;
        }
        // Treat an active booking countdown thread for the same order as active so premature WA isn't sent.
        let has_countdown = ACTIVE_COUNTDOWN_THREADS
            .lock()
            .unwrap_or_else(|e| e.into_inner())
            .get(eid)
            .copied()
            .unwrap_or(false);
        if has_countdown {
            return true;
        }
    }
    false
}

/// Checks if this is the last active machine for the customer/order ("cukup sekali dalam 1 nota").
/// When `order_id` is present, all companion/cooldown checks are scoped strictly to that `order_id`
/// so a second nota for the same customer never gets blocked by the first nota.
pub fn is_last_machine_for_customer_with_conn(conn: Option<&Connection>, entity_id: &str) -> bool {
    let Some(info) = get_customer_info(entity_id) else {
        return true;
    };
    let name = info.name.as_deref().unwrap_or("").trim().to_lowercase();
    let phone = info.phone.as_deref();
    let order_id = info.order_id.filter(|&id| id > 0);
    let normalized_phone = phone.and_then(wa_bridge::normalize_phone);

    if let Some(oid) = order_id {
        let sent = conn
            .map(|c| database::is_order_wa_completion_sent_with_conn(c, oid))
            .unwrap_or_else(|| database::is_order_wa_completion_sent(oid));
        if sent {
            debug_manager::log_stdout(&format!(
                "[WA] Completion WA already sent for order #{oid} on customer {name}. Skipping."
            ));
            return false;
        }
        let queued = conn
            .map(|c| database::has_pending_wa_outbox_for_order_with_conn(c, oid))
            .unwrap_or_else(|| database::has_pending_wa_outbox_for_order(oid));
        let in_flight = IN_FLIGHT_ORDER_WA
            .lock()
            .unwrap_or_else(|e| e.into_inner())
            .contains(&oid);
        if queued || in_flight {
            debug_manager::log_stdout(&format!(
                "[WA] Completion WA already queued/in-flight for order #{oid} on {entity_id}. Skipping."
            ));
            return false;
        }
    } else if let Some(ref norm_p) = normalized_phone {
        // Phone-wide 15m cooldown applies ONLY when no order_id is attached (walk-in/manual booking).
        let recent = conn
            .map(|c| database::has_phone_received_event_recently_with_conn(c, norm_p, "complete", 900))
            .unwrap_or_else(|| database::has_phone_received_event_recently(norm_p, "complete", 900));
        if recent {
            debug_manager::log_stdout(&format!(
                "[WA] Phone {norm_p} received complete WA in last 15 min (no order_id). Skipping duplicate for {entity_id}."
            ));
            return false;
        }
    }

    let pending = conn
        .map(|c| has_pending_items_in_orders_with_conn(c, phone, Some(&name), order_id))
        .unwrap_or_else(|| has_pending_items_in_orders(phone, Some(&name), order_id));
    if pending {
        debug_manager::log_stdout(&format!(
            "[WA] Machine {entity_id} is not last: order #{order_id:?} / {name} still has pending unstarted items."
        ));
        return false;
    }

    let matching_eids: Vec<String> = {
        let guard = CUSTOMER_INFO.lock().unwrap_or_else(|e| e.into_inner());
        guard
            .iter()
            .filter_map(|(eid, cinfo)| {
                if eid == entity_id {
                    return None;
                }
                let other_oid = cinfo.order_id.filter(|&id| id > 0);
                let matched = if let Some(oid) = order_id {
                    // Strict order scoping: only machines belonging to the exact same nota!
                    other_oid == Some(oid)
                } else if other_oid.is_some() {
                    false
                } else if let (Some(p), Some(ref norm_p)) =
                    (cinfo.phone.as_deref(), &normalized_phone)
                {
                    wa_bridge::normalize_phone(p).as_ref() == Some(norm_p)
                } else {
                    let n = cinfo.name.as_deref().unwrap_or("").trim().to_lowercase();
                    !n.is_empty() && !name.is_empty() && n == name && !is_placeholder_name(&name)
                };
                matched.then(|| eid.clone())
            })
            .collect()
    };

    for eid in matching_eids {
        if is_machine_actively_running(&eid) {
            debug_manager::log_stdout(&format!(
                "[WA] Machine {entity_id} is not last: companion machine {eid} is still actively running."
            ));
            return false;
        }
    }
    true
}

/// Checks if this is the last active machine for the customer/order ("cukup sekali dalam 1 nota").
pub fn is_last_machine_for_customer(entity_id: &str) -> bool {
    let conn = database::get_db_connection().ok();
    is_last_machine_for_customer_with_conn(conn.as_ref(), entity_id)
}

/// Returns display names of other machines currently occupied by the same order (or customer if no order_id).
pub fn get_other_active_machines(entity_id: &str) -> Vec<String> {
    let Some(info) = get_customer_info(entity_id) else {
        return Vec::new();
    };
    let name = info.name.as_deref().unwrap_or("").trim().to_lowercase();
    let order_id = info.order_id.filter(|&id| id > 0);
    let normalized_phone = info.phone.as_deref().and_then(wa_bridge::normalize_phone);

    let guard = CUSTOMER_INFO.lock().unwrap_or_else(|e| e.into_inner());
    let mut others = Vec::new();
    for (eid, cinfo) in guard.iter() {
        if eid == entity_id {
            continue;
        }
        let other_oid = cinfo.order_id.filter(|&id| id > 0);
        let matched = if let Some(oid) = order_id {
            other_oid == Some(oid)
        } else if other_oid.is_some() {
            false
        } else if let (Some(p), Some(ref norm_p)) = (cinfo.phone.as_deref(), &normalized_phone) {
            wa_bridge::normalize_phone(p).as_ref() == Some(norm_p)
        } else {
            let n = cinfo.name.as_deref().unwrap_or("").trim().to_lowercase();
            !n.is_empty()
                && !name.is_empty()
                && n == name
                && !matches!(name.as_str(), "pelanggan" | "guest" | "" | "-")
        };
        if matched {
            others.push(eid.replace('_', " "));
        }
    }
    others
}

/// Returns whether a completion WhatsApp message was already recorded, queued, or in-flight for `entity_id`.
pub fn is_wa_completion_sent(entity_id: &str) -> bool {
    let in_mem = STATE_TRANSITIONS
        .lock()
        .unwrap_or_else(|e| e.into_inner())
        .get(entity_id)
        .map(|t| t.wa_completion_sent)
        .unwrap_or(false);
    if in_mem {
        return true;
    }
    if let Some(oid) = get_customer_info(entity_id).and_then(|c| c.order_id).filter(|&id| id > 0) {
        if IN_FLIGHT_ORDER_WA
            .lock()
            .unwrap_or_else(|e| e.into_inner())
            .contains(&oid)
        {
            return true;
        }
        if database::is_order_wa_completion_sent(oid)
            || database::has_pending_wa_outbox_for_order(oid)
        {
            return true;
        }
    }
    false
}

/// Returns remaining seconds for `entity_id`'s active timer (`0` if expired/absent).
pub fn get_remaining_seconds(entity_id: &str) -> i64 {
    let now = Local::now().naive_local();
    let guard = MACHINE_STATUS.lock().unwrap_or_else(|e| e.into_inner());
    if let Some(Some(end_time)) = guard.get(entity_id) {
        return (*end_time - now).num_seconds().max(0);
    }
    0
}

/// Gets active customer info assigned to `entity_id`.
pub fn get_customer_info(entity_id: &str) -> Option<CustomerSessionInfo> {
    CUSTOMER_INFO
        .lock()
        .unwrap_or_else(|e| e.into_inner())
        .get(entity_id)
        .cloned()
}

/// Assigns customer info to `entity_id`.
pub fn set_customer_info(
    entity_id: &str,
    name: Option<&str>,
    phone: Option<&str>,
    order_id: Option<i64>,
) {
    {
        let mut guard = CUSTOMER_INFO.lock().unwrap_or_else(|e| e.into_inner());
        guard.insert(
            entity_id.to_string(),
            CustomerSessionInfo {
                name: name.map(str::to_string),
                phone: phone.map(str::to_string),
                order_id: order_id.filter(|&id| id > 0),
            },
        );
    }
    LAST_RELEASE_REASON
        .lock()
        .unwrap_or_else(|e| e.into_inner())
        .remove(entity_id);
}

/// Clears assigned customer info when a machine is released, optionally recording why.
pub fn clear_customer_info_with_reason(entity_id: &str, release_reason: Option<&str>) {
    CUSTOMER_INFO
        .lock()
        .unwrap_or_else(|e| e.into_inner())
        .remove(entity_id);
    if let Some(reason) = release_reason {
        LAST_RELEASE_REASON
            .lock()
            .unwrap_or_else(|e| e.into_inner())
            .insert(entity_id.to_string(), reason.to_string());
    }
}

/// Clears assigned customer info when a machine is released.
pub fn clear_customer_info(entity_id: &str) {
    clear_customer_info_with_reason(entity_id, None);
}

/// Places a machine into a booking window (`unready`) with countdown broadcast.
pub fn set_machine_unready(
    entity_id: &str,
    duration_seconds: i64,
    source: &str,
    customer_name: Option<&str>,
    customer_phone: Option<&str>,
    order_id: Option<i64>,
) {
    let end_time = Local::now().naive_local() + ChronoDuration::seconds(duration_seconds);
    let duration_minutes = duration_seconds / 60;

    {
        let mut status_guard = MACHINE_STATUS.lock().unwrap_or_else(|e| e.into_inner());
        status_guard.insert(entity_id.to_string(), Some(end_time));
    }
    {
        let mut gen_guard = COUNTDOWN_GENERATION.lock().unwrap_or_else(|e| e.into_inner());
        let next = gen_guard.get(entity_id).copied().unwrap_or(0) + 1;
        gen_guard.insert(entity_id.to_string(), next);
    }
    {
        let mut active_guard = ACTIVE_COUNTDOWN_THREADS
            .lock()
            .unwrap_or_else(|e| e.into_inner());
        active_guard.insert(entity_id.to_string(), true);
    }

    if customer_name.is_some() || customer_phone.is_some() || order_id.is_some() {
        set_customer_info(entity_id, customer_name, customer_phone, order_id);
    }

    database::save_active_timer(&database::SaveActiveTimerParams {
        entity_id: entity_id.to_string(),
        end_time: format_dt(end_time),
        source: source.to_string(),
        duration_minutes,
        customer_name: customer_name.map(str::to_string),
        customer_phone: customer_phone.map(str::to_string),
        last_remain_seconds: Some(duration_seconds),
        is_running: false,
        run_state: "Idle".to_string(),
        wa_start_sent: false,
        wa_completion_sent: false,
        started_at: None,
        order_id,
    });

    {
        let mut tr_guard = STATE_TRANSITIONS.lock().unwrap_or_else(|e| e.into_inner());
        tr_guard.insert(entity_id.to_string(), StateTransitionTracker::default());
    }

    start_countdown_broadcast(entity_id, end_time, duration_minutes);
}

fn cancel_countdown_generation_only(entity_id: &str) {
    {
        let mut active = ACTIVE_COUNTDOWN_THREADS
            .lock()
            .unwrap_or_else(|e| e.into_inner());
        active.insert(entity_id.to_string(), false);
    }
    {
        let mut gen = COUNTDOWN_GENERATION.lock().unwrap_or_else(|e| e.into_inner());
        let next = gen.get(entity_id).copied().unwrap_or(0) + 1;
        gen.insert(entity_id.to_string(), next);
    }
}

fn cancel_countdown_generation(entity_id: &str) {
    cancel_countdown_generation_only(entity_id);
    {
        let mut status = MACHINE_STATUS.lock().unwrap_or_else(|e| e.into_inner());
        status.remove(entity_id);
    }
}

pub(crate) fn expire_booking(entity_id: &str) {
    // Safety guard: never expire/revert a session that already observed physical running state.
    if has_saw_running(entity_id) {
        debug_manager::log_stdout(&format!(
            "[Timer] Skip expire_booking for {entity_id}: physical run already occurred. Finalizing as completed."
        ));
        finalize_completed_session(None, entity_id, "Completed", true);
        return;
    }

    bump_session_mutation_version(entity_id);
    debug_manager::log_stdout(&format!(
        "[Timer] Booking window expired for {entity_id}. Auto-releasing machine cleanly and reverting booking quota."
    ));
    let expired_info = get_customer_info(entity_id);
    cancel_countdown_generation(entity_id);

    // Keep SQLite machine_usage_history consistent with booking_expired so Flutter never desyncs
    // or double-cancels a previous run on the same order.
    if let Some(ref cinfo) = expired_info {
        database::cancel_latest_booking_usage(
            entity_id,
            cinfo.name.as_deref(),
            cinfo.order_id,
        );
    }

    database::log_usage(entity_id, "BOOKING_EXPIRED", "system");
    let now_str = format_dt(Local::now().naive_local());
    sse_manager::broadcast(&format!(
        "LOG|{now_str}|{entity_id}|BOOKING_EXPIRED|{entity_id}|system"
    ));

    database::remove_active_timer(entity_id);
    clear_customer_info_with_reason(entity_id, Some("booking_expired"));
    STARTED_SESSION_META
        .lock()
        .unwrap_or_else(|e| e.into_inner())
        .remove(entity_id);
    STATE_TRANSITIONS
        .lock()
        .unwrap_or_else(|e| e.into_inner())
        .remove(entity_id);

    let off_state = format!("{entity_id}|Ready|Idle|--:--|-|-|0|-");
    sse_manager::update_and_broadcast(entity_id, &off_state);
}

fn release_machine_with_reason(entity_id: &str, reason: &str) {
    bump_session_mutation_version(entity_id);
    cancel_countdown_generation(entity_id);

    database::log_usage(entity_id, "RELEASE", "system");
    let now_str = format_dt(Local::now().naive_local());
    sse_manager::broadcast(&format!(
        "LOG|{now_str}|{entity_id}|RELEASE|{entity_id}|system"
    ));

    let off_state = format!("{entity_id}|Ready|Idle|--:--|-|-|0|-");
    sse_manager::update_and_broadcast(entity_id, &off_state);

    database::remove_active_timer(entity_id);
    clear_customer_info_with_reason(entity_id, Some(reason));
    STARTED_SESSION_META
        .lock()
        .unwrap_or_else(|e| e.into_inner())
        .remove(entity_id);
    STATE_TRANSITIONS
        .lock()
        .unwrap_or_else(|e| e.into_inner())
        .remove(entity_id);
}

fn release_machine(entity_id: &str) {
    release_machine_with_reason(entity_id, "stopped");
}

fn finalize_completed_session(
    conn: Option<&Connection>,
    entity_id: &str,
    final_run_state: &str,
    is_completed: bool,
) {
    bump_session_mutation_version(entity_id);
    cancel_countdown_generation(entity_id);
    if let Some(c) = conn {
        database::remove_active_timer_with_conn(c, entity_id);
    } else {
        database::remove_active_timer(entity_id);
    }
    clear_customer_info_with_reason(entity_id, Some("completed"));
    STARTED_SESSION_META
        .lock()
        .unwrap_or_else(|e| e.into_inner())
        .remove(entity_id);

    let clean_run_state = if is_completed {
        "Completed".to_string()
    } else if final_run_state.trim().is_empty() {
        "Idle".to_string()
    } else {
        final_run_state.to_string()
    };

    {
        let mut tr_guard = STATE_TRANSITIONS.lock().unwrap_or_else(|e| e.into_inner());
        tr_guard.insert(
            entity_id.to_string(),
            StateTransitionTracker {
                last_state: clean_run_state.clone(),
                wa_start_sent: true,
                wa_completion_sent: true,
                cycle_completed: true,
                saw_running: false,
                wait_prev_cycle_finish_until: None,
                min_active_run_guard_until: None,
            },
        );
    }

    let comp_flag = if is_completed { "1" } else { "0" };
    let rem_str = if is_completed { "0:00" } else { "--:--" };
    let output = format!("{entity_id}|Ready|{clean_run_state}|{rem_str}|-|-|{comp_flag}|-");
    sse_manager::update_and_broadcast(entity_id, &output);
}

/// Parses `"H:MM"` or `"M"` remaining string into total minutes (`999` if unparseable).
pub fn parse_remain_minutes(remain_time_str: &str) -> i64 {
    let parts: Vec<&str> = remain_time_str.split(':').collect();
    if parts.len() == 1 {
        parts[0].trim().parse::<i64>().unwrap_or(999)
    } else if parts.len() >= 2 {
        match (
            parts[0].trim().parse::<i64>(),
            parts[1].trim().parse::<i64>(),
        ) {
            (Ok(p0), Ok(p1)) => p0 * 60 + p1,
            _ => 999,
        }
    } else {
        999
    }
}

/// Handles LG ThinQ state transitions:
/// - Ghost Session Hijacking Prevention (auto-releases finished previous customer when physical run starts without active booking)
/// - `Idle -> Running` backup 40m timer
/// - `remain <= 3 min` OR `is_completed` early WA completion alert (`cucian_selesai`)
pub fn on_thinq_state_change(
    entity_id: &str,
    new_run_state: &str,
    remain_time_str: &str,
    is_completed: bool,
) {
    let conn = database::get_db_connection().ok();
    on_thinq_state_change_with_conn(
        conn.as_ref(),
        entity_id,
        new_run_state,
        remain_time_str,
        is_completed,
        true,
    );
}

/// Core ThinQ state-transition handler accepting an explicit DB connection for isolated unit testing.
pub fn on_thinq_state_change_with_conn(
    conn: Option<&Connection>,
    entity_id: &str,
    new_run_state: &str,
    remain_time_str: &str,
    is_completed: bool,
    allow_bg_wa: bool,
) {
    let tracker = STATE_TRANSITIONS
        .lock()
        .unwrap_or_else(|e| e.into_inner())
        .get(entity_id)
        .cloned()
        .unwrap_or_default();

    let last_state = tracker.last_state;
    let mut wa_start_sent = tracker.wa_start_sent;
    let mut wa_completion_sent = tracker.wa_completion_sent;
    let cycle_completed = tracker.cycle_completed;
    let mut saw_running = tracker.saw_running;
    let wait_prev_until = tracker.wait_prev_cycle_finish_until;
    let min_active_run_guard_until = tracker.min_active_run_guard_until;

    let info = get_customer_info(entity_id).unwrap_or_default();
    let customer_name = info.name.clone();
    let customer_phone = info.phone.clone();
    let order_id = info.order_id;

    let is_running = is_active_run_state(new_run_state);
    let is_paused = new_run_state.to_lowercase().contains("pause");
    let parsed_live_minutes = parse_thinq_remain_minutes(remain_time_str);

    // Tail-end guard: if replace_customer or fresh assign occurred while previous wash was in its
    // final <=5m spin, ignore lingering 0:01..0:05 tail of previous cycle so newly booked customer
    // is NOT prematurely WA'd or auto-released before loading their clothes. Keep suppressing even
    // past the 5m safety deadline while the machine is STILL reporting an active <=5m spin tail.
    if let Some(until_dt) = wait_prev_until {
        if !saw_running {
            let now_dt = Local::now().naive_local();
            let new_cycle_started = new_run_state.trim().eq_ignore_ascii_case("detecting")
                || (is_running && parsed_live_minutes.map(|m| m > 5).unwrap_or(false));
            let is_still_old_tail =
                is_running && parsed_live_minutes.map(|m| m <= 5).unwrap_or(false);
            let prev_cycle_ended =
                !is_running || is_completed || (now_dt >= until_dt && !is_still_old_tail);
            if new_cycle_started || prev_cycle_ended {
                let mut tr_guard = STATE_TRANSITIONS.lock().unwrap_or_else(|e| e.into_inner());
                if let Some(tr) = tr_guard.get_mut(entity_id) {
                    tr.wait_prev_cycle_finish_until = None;
                    if !new_cycle_started {
                        tr.last_state = new_run_state.to_string();
                        return;
                    }
                }
            } else if is_running {
                return;
            }
        }
    }

    let has_active_countdown = ACTIVE_COUNTDOWN_THREADS
        .lock()
        .unwrap_or_else(|e| e.into_inner())
        .get(entity_id)
        .copied()
        .unwrap_or(false);

    // CASE 1 FIX: Ghost Session Hijacking Prevention
    if is_running && !is_completed && cycle_completed && !has_active_countdown {
        let prev_name = customer_name.as_deref().unwrap_or("Pelanggan");
        debug_manager::log_stdout(&format!(
            "[LG] Physical cycle started on {entity_id} after previous cycle for {prev_name} completed."
        ));
        debug_manager::log_stdout(&format!(
            "[LG] Auto-releasing {prev_name} to prevent ghost session hijacking."
        ));

        clear_customer_info_with_reason(entity_id, Some("completed"));
    STARTED_SESSION_META
        .lock()
        .unwrap_or_else(|e| e.into_inner())
        .remove(entity_id);
        {
            let mut tr_guard = STATE_TRANSITIONS.lock().unwrap_or_else(|e| e.into_inner());
            tr_guard.insert(
                entity_id.to_string(),
                StateTransitionTracker {
                    last_state: new_run_state.to_string(),
                    wa_start_sent: true,
                    wa_completion_sent: false,
                    cycle_completed: false,
                    saw_running: true,
                    wait_prev_cycle_finish_until: None,
                    min_active_run_guard_until: None,
                },
            );
        }

        let cfg = lg_manager::load_lg_config();
        let washer_dur = cfg
            .get("washer_duration_minutes")
            .and_then(|v| v.as_i64())
            .unwrap_or(40)
            .max(15);
        let end_time = Local::now().naive_local() + ChronoDuration::minutes(washer_dur);
        set_machine_end_time(entity_id, end_time);
        let timer_params = database::SaveActiveTimerParams {
            entity_id: entity_id.to_string(),
            end_time: format_dt(end_time),
            source: "hardware".to_string(),
            duration_minutes: washer_dur,
            customer_name: None,
            customer_phone: None,
            last_remain_seconds: Some(washer_dur * 60),
            is_running: true,
            run_state: new_run_state.to_string(),
            wa_start_sent: true,
            wa_completion_sent: false,
            started_at: None,
            order_id: None,
        };
        if let Some(c) = conn {
            database::save_active_timer_with_conn(c, &timer_params);
        } else {
            database::save_active_timer(&timer_params);
        }

        let state = format!("{entity_id}|Running|{new_run_state}|{remain_time_str}|-|-|0|-");
        sse_manager::update_and_broadcast(entity_id, &state);
        return;
    }

    if is_running {
        let cancel_needed = ACTIVE_COUNTDOWN_THREADS
            .lock()
            .unwrap_or_else(|e| e.into_inner())
            .get(entity_id)
            .copied()
            .unwrap_or(false);
        if cancel_needed {
            ACTIVE_COUNTDOWN_THREADS
                .lock()
                .unwrap_or_else(|e| e.into_inner())
                .insert(entity_id.to_string(), false);
            let mut gen = COUNTDOWN_GENERATION.lock().unwrap_or_else(|e| e.into_inner());
            let next = gen.get(entity_id).copied().unwrap_or(0) + 1;
            gen.insert(entity_id.to_string(), next);
            debug_manager::log_stdout(&format!(
                "[Countdown] Cancelled booking countdown for {entity_id} as physical cycle started ({new_run_state})."
            ));
        }
        {
            let mut tr_guard = STATE_TRANSITIONS.lock().unwrap_or_else(|e| e.into_inner());
            let tr = tr_guard.entry(entity_id.to_string()).or_default();
            tr.saw_running = true;
            tr.cycle_completed = false;
        }
        saw_running = true;
    }

    if is_running && !wa_start_sent {
        {
            let mut tr_guard = STATE_TRANSITIONS.lock().unwrap_or_else(|e| e.into_inner());
            let tr = tr_guard.entry(entity_id.to_string()).or_default();
            tr.wa_start_sent = true;
            tr.last_state = new_run_state.to_string();
            tr.cycle_completed = false;
            tr.saw_running = true;
        }
        wa_start_sent = true;

        let cfg = lg_manager::load_lg_config();
        let base_dur = cfg
            .get("washer_duration_minutes")
            .and_then(|v| v.as_i64())
            .unwrap_or(40)
            .max(15);
        let backup_minutes = match parsed_live_minutes {
            Some(m) if m > 0 && m <= 360 => (m + 10).max(base_dur).min(240),
            _ => base_dur,
        };
        let end_time = Local::now().naive_local() + ChronoDuration::minutes(backup_minutes);
        set_machine_end_time(entity_id, end_time);

        let db_timer = conn
            .and_then(|c| database::get_active_timer_with_conn(c, entity_id))
            .or_else(|| {
                if conn.is_none() {
                    database::get_active_timer(entity_id)
                } else {
                    None
                }
            });
        let source = db_timer
            .as_ref()
            .map(|t| t.source.clone())
            .filter(|s| !s.is_empty())
            .unwrap_or_else(|| "customer".to_string());
        let timer_order_id = order_id.or_else(|| db_timer.and_then(|t| t.order_id));

        let timer_params = database::SaveActiveTimerParams {
            entity_id: entity_id.to_string(),
            end_time: format_dt(end_time),
            source,
            duration_minutes: backup_minutes,
            customer_name: customer_name.clone(),
            customer_phone: customer_phone.clone(),
            last_remain_seconds: Some(backup_minutes * 60),
            is_running: true,
            run_state: new_run_state.to_string(),
            wa_start_sent: true,
            wa_completion_sent,
            started_at: None,
            order_id: timer_order_id,
        };
        if let Some(c) = conn {
            database::save_active_timer_with_conn(c, &timer_params);
        } else {
            database::save_active_timer(&timer_params);
        }
    } else if is_running {
        if let Some(live_m) = parsed_live_minutes.filter(|&m| m > 0 && m <= 360) {
            let desired_end =
                Local::now().naive_local() + ChronoDuration::minutes((live_m + 10).min(240));
            let mut status_guard = MACHINE_STATUS.lock().unwrap_or_else(|e| e.into_inner());
            let should_extend = match status_guard.get(entity_id).copied().flatten() {
                None => true,
                Some(curr_end) => (desired_end - curr_end).num_seconds() > 120,
            };
            if should_extend {
                status_guard.insert(entity_id.to_string(), Some(desired_end));
            }
        }
    }

    // Prioritize live ThinQ remaining minutes over software backup timer
    let remain_minutes = if let Some(live_m) = parsed_live_minutes {
        live_m
    } else {
        let rem_sec = get_remaining_seconds(entity_id);
        if rem_sec > 0 && rem_sec <= 180 {
            (rem_sec + 59) / 60
        } else {
            999
        }
    };

    let was_running = saw_running || wa_start_sent || is_active_run_state(&last_state);
    let new_run_lower = new_run_state.trim().to_lowercase();
    let is_stopped_now = !is_running
        && matches!(
            new_run_lower.as_str(),
            "idle" | "ready" | "standby" | "initial" | "completed" | "end" | "finish" | "finished" | "-"
        );

    // 1. Early completion alert (<= 3 minutes left while actively running, non-paused)
    let early_trigger =
        is_running && !is_paused && !is_completed && remain_minutes <= 3 && !wa_completion_sent;
    if early_trigger {
        if let Some(ref phone) = customer_phone {
            if !phone.trim().is_empty() {
                if is_last_machine_for_customer_with_conn(conn, entity_id) {
                    debug_manager::log_stdout(&format!(
                        "[WA] Machine {entity_id} early completion trigger (rem={remain_minutes}m, state={new_run_state}), sending completion WA (LAST machine)"
                    ));
                    let dispatched = if allow_bg_wa {
                        dispatch_completion_wa(
                            phone,
                            customer_name.as_deref(),
                            entity_id,
                            order_id,
                            None,
                            false,
                        )
                    } else {
                        true
                    };
                    if dispatched {
                        wa_completion_sent = true;
                        {
                            let mut tr_guard =
                                STATE_TRANSITIONS.lock().unwrap_or_else(|e| e.into_inner());
                            let tr = tr_guard.entry(entity_id.to_string()).or_default();
                            tr.wa_completion_sent = true;
                        }
                        let ckpt = database::TimerCheckpointUpdate {
                            remain_seconds: (remain_minutes * 60).max(0),
                            run_state: Some(new_run_state.to_string()),
                            is_running: Some(true),
                            wa_completion_sent: Some(true),
                            ..Default::default()
                        };
                        if let Some(c) = conn {
                            database::update_active_timer_checkpoint_with_conn(c, entity_id, &ckpt);
                        } else {
                            database::update_active_timer_checkpoint(entity_id, &ckpt);
                        }
                    }
                } else {
                    debug_manager::log_stdout(&format!(
                        "[WA] Machine {entity_id} early trigger (rem={remain_minutes}m), but NOT last machine for order #{order_id:?} / {customer_name:?}. Suppressing WA."
                    ));
                }
            }
        }
    }

    // 2. Physical cycle actually finished -> send WA if not yet sent, then auto-release machine cleanly
    // Guard: if this washer was started while offline ("Running (Offline)" with >3m remaining) and
    // internet reconnects while the physical drum is still Idle/Standby/Initial (not explicit END/Completed),
    // do NOT prematurely mark completed or fire "Cucian Selesai" WA!
    let offline_reconnected_idle_guard = last_state.eq_ignore_ascii_case("Running (Offline)")
        && !is_completed
        && is_stopped_now
        && get_remaining_seconds(entity_id) > 3 * 60;
    if offline_reconnected_idle_guard {
        debug_manager::log_stdout(&format!(
            "[LG Reconnect Guard] Ignoring early '{new_run_state}' on offline-started {entity_id} (remaining > 3m); keeping session active."
        ));
        return;
    }

    if was_running && (is_completed || is_stopped_now) {
        // Stale-cloud-lag shield: when a new customer was assigned/replaced onto a washer that
        // already reported Running (>5m) in SSE, and within 45s ThinQ drops to Idle/Standby/Completed
        // (because that Running state was actually the previous customer's lagged cloud cache turning off),
        // gracefully transition the new customer back into a fresh 5-minute BOOKING instead of
        // auto-releasing ("mental") or firing a false "Cucian Selesai" WA!
        if let Some(guard_until) = min_active_run_guard_until {
            let now_dt = Local::now().naive_local();
            if now_dt < guard_until && customer_name.as_deref().map(|s| !s.trim().is_empty() && s.trim() != "-").unwrap_or(false) {
                debug_manager::log_stdout(&format!(
                    "[LG Cloud-Lag Shield] Ignoring early '{new_run_state}' (is_comp={is_completed}) on {entity_id} within 45s of assign/replace; switching {customer_name:?} cleanly to 5m BOOKING."
                ));
                let fresh_end = now_dt + ChronoDuration::minutes(5);
                set_machine_end_time(entity_id, fresh_end);
                {
                    let mut tr_guard = STATE_TRANSITIONS.lock().unwrap_or_else(|e| e.into_inner());
                    tr_guard.insert(
                        entity_id.to_string(),
                        StateTransitionTracker {
                            last_state: "Idle".to_string(),
                            wa_start_sent: false,
                            wa_completion_sent: false,
                            cycle_completed: false,
                            saw_running: false,
                            wait_prev_cycle_finish_until: None,
                            min_active_run_guard_until: None,
                        },
                    );
                }
                let ckpt = database::TimerCheckpointUpdate {
                    remain_seconds: 300,
                    run_state: Some("Idle".to_string()),
                    is_running: Some(false),
                    wa_start_sent: Some(false),
                    wa_completion_sent: Some(false),
                    end_time: Some(format_dt(fresh_end)),
                };
                if let Some(c) = conn {
                    database::update_active_timer_checkpoint_with_conn(c, entity_id, &ckpt);
                } else {
                    database::update_active_timer_checkpoint(entity_id, &ckpt);
                }
                let disp_cust = customer_name.as_deref().unwrap_or("-");
                let booking_sse = format!("{entity_id}|Ready|Idle|5:00|-|-|0|{disp_cust}");
                sse_manager::update_and_broadcast(entity_id, &booking_sse);
                start_countdown_broadcast(entity_id, fresh_end, 5);
                return;
            }
        }
        if !wa_completion_sent {
            if let Some(ref phone) = customer_phone {
                if !phone.trim().is_empty() {
                    if is_last_machine_for_customer_with_conn(conn, entity_id) {
                        debug_manager::log_stdout(&format!(
                            "[WA] Machine {entity_id} cycle ended (is_comp={is_completed}, state={new_run_state}), sending completion WA (LAST machine)"
                        ));
                        if allow_bg_wa {
                            dispatch_completion_wa(
                                phone,
                                customer_name.as_deref(),
                                entity_id,
                                order_id,
                                None,
                                false,
                            );
                        }
                    } else {
                        debug_manager::log_stdout(&format!(
                            "[WA] Machine {entity_id} cycle ended, but NOT last machine for order #{order_id:?} / {customer_name:?}. Suppressing WA."
                        ));
                    }
                }
            }
        }
        finalize_completed_session(conn, entity_id, new_run_state, is_completed);
        return;
    }

    let mut tr_guard = STATE_TRANSITIONS.lock().unwrap_or_else(|e| e.into_inner());
    if let Some(tr) = tr_guard.get_mut(entity_id) {
        tr.last_state = new_run_state.to_string();
        if let Some(guard_until) = tr.min_active_run_guard_until {
            if Local::now().naive_local() >= guard_until {
                tr.min_active_run_guard_until = None;
            }
        }
    }
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
enum TuyaOffDecision {
    GraceIgnored,
    Reset,
    Confirming(u8),
    ConfirmedOff,
}

/// Requires `3` distinct `cache_seq` polls reporting `switch=false` after startup grace before stopping a dryer.
fn evaluate_tuya_switch_off_sample(
    within_grace: bool,
    status_ok_online: bool,
    switch_on: bool,
    is_running_or_long: bool,
    cache_seq: u64,
    last_off_seq: &mut u64,
    off_streak: &mut u8,
) -> TuyaOffDecision {
    if within_grace {
        *off_streak = 0;
        *last_off_seq = 0;
        return TuyaOffDecision::GraceIgnored;
    }
    if !status_ok_online {
        return TuyaOffDecision::Confirming(*off_streak);
    }
    if switch_on {
        *off_streak = 0;
        *last_off_seq = 0;
        return TuyaOffDecision::Reset;
    }
    if !is_running_or_long {
        return TuyaOffDecision::Reset;
    }
    if cache_seq != *last_off_seq {
        *last_off_seq = cache_seq;
        *off_streak = off_streak.saturating_add(1);
    }
    if *off_streak >= 3 {
        TuyaOffDecision::ConfirmedOff
    } else {
        TuyaOffDecision::Confirming(*off_streak)
    }
}

fn start_countdown_broadcast(entity_id: &str, end_time: NaiveDateTime, duration_minutes: i64) {
    let gen = {
        let mut gen_guard = COUNTDOWN_GENERATION.lock().unwrap_or_else(|e| e.into_inner());
        let next = gen_guard.get(entity_id).copied().unwrap_or(0) + 1;
        gen_guard.insert(entity_id.to_string(), next);
        next
    };
    ACTIVE_COUNTDOWN_THREADS
        .lock()
        .unwrap_or_else(|e| e.into_inner())
        .insert(entity_id.to_string(), true);

    let is_lg_machine = lg_manager::is_lg_machine_in_db(entity_id);
    let ent = entity_id.to_string();

    std::thread::spawn(move || {
        let is_tuya = tuya_manager::resolve_tuya_device(&ent).is_some();
        let mut cancelled = false;
        let mut loop_tick: u64 = 0;
        let mut consecutive_switch_off: u8 = 0;
        let mut last_off_cache_seq: u64 = 0;
        let tuya_probe_in_flight = Arc::new(AtomicBool::new(false));

        loop {
            let current_gen = COUNTDOWN_GENERATION
                .lock()
                .unwrap_or_else(|e| e.into_inner())
                .get(&ent)
                .copied()
                .unwrap_or(0);
            let is_thread_active = ACTIVE_COUNTDOWN_THREADS
                .lock()
                .unwrap_or_else(|e| e.into_inner())
                .get(&ent)
                .copied()
                .unwrap_or(false);

            if current_gen != gen || !is_thread_active {
                cancelled = true;
                break;
            }

            let in_status = MACHINE_STATUS
                .lock()
                .unwrap_or_else(|e| e.into_inner())
                .contains_key(&ent);
            if !in_status {
                cancelled = true;
                break;
            }

            let is_running_flag = {
                let tr_guard = STATE_TRANSITIONS.lock().unwrap_or_else(|e| e.into_inner());
                tr_guard
                    .get(&ent)
                    .map(|t| t.wa_start_sent || t.last_state == "Running (Offline)")
                    .unwrap_or(false)
            };

            let now = Local::now().naive_local();
            let remaining = (end_time - now).num_seconds().max(0);

            if is_tuya && (loop_tick % 5 == 0) {
                let snap = tuya_manager::get_cached_dryer_snapshot(&ent);
                let mut should_refresh = match &snap {
                    None => true,
                    Some((st, age, _)) if !st.success => *age >= Duration::from_secs(12),
                    Some((_, age, _)) => *age >= Duration::from_secs(8),
                };

                let within_grace = tuya_manager::is_within_start_grace_period(&ent);
                if within_grace {
                    let _ = evaluate_tuya_switch_off_sample(
                        true,
                        true,
                        false,
                        is_running_flag || duration_minutes > 5,
                        0,
                        &mut last_off_cache_seq,
                        &mut consecutive_switch_off,
                    );
                } else if let Some((st, _age, seq)) = snap {
                    match evaluate_tuya_switch_off_sample(
                        false,
                        st.success && st.online,
                        st.switch,
                        is_running_flag || duration_minutes > 5,
                        seq,
                        &mut last_off_cache_seq,
                        &mut consecutive_switch_off,
                    ) {
                        TuyaOffDecision::ConfirmedOff => {
                            debug_manager::log_stdout(&format!(
                                "[Tuya] Active dryer {ent} switch confirmed OFF ({consecutive_switch_off}/3). Stopping countdown."
                            ));
                            break;
                        }
                        TuyaOffDecision::Confirming(count) if count > 0 && st.success && st.online => {
                            debug_manager::log_stdout(&format!(
                                "[Tuya] Suspected switch OFF for {ent} (sample {count}/3), confirming..."
                            ));
                            should_refresh = true;
                        }
                        _ => {}
                    }
                }

                if should_refresh
                    && tuya_probe_in_flight
                        .compare_exchange(false, true, Ordering::SeqCst, Ordering::SeqCst)
                        .is_ok()
                {
                    struct ProbeResetGuard(Arc<AtomicBool>);
                    impl Drop for ProbeResetGuard {
                        fn drop(&mut self) {
                            self.0.store(false, Ordering::SeqCst);
                        }
                    }
                    let ent_bg = ent.clone();
                    let flag_bg = Arc::clone(&tuya_probe_in_flight);
                    spawn_bg_async(async move {
                        let _reset = ProbeResetGuard(flag_bg);
                        let _ = tuya_manager::get_dryer_status(&ent_bg).await;
                    });
                }
            }

            if remaining <= 0 {
                break;
            }

            let m = remaining / 60;
            let s = remaining % 60;
            let control_time = format!("{m}:{s:02}");

            if remaining % 5 == 0 || remaining <= 5 {
                if !is_current_countdown_gen(&ent, gen) {
                    cancelled = true;
                    break;
                }
                let curr_st = sse_manager::get_latest_state(&ent).unwrap_or_default();
                let parts: Vec<&str> = curr_st.split('|').collect();
                let curr_run_st = parts.get(2).copied().unwrap_or("Idle");
                let is_run = !matches!(curr_run_st, "Idle" | "-" | "" | "Ready")
                    || curr_run_st.contains("Offline");
                database::update_active_timer_checkpoint(
                    &ent,
                    &database::TimerCheckpointUpdate {
                        remain_seconds: remaining,
                        run_state: Some(curr_run_st.to_string()),
                        is_running: Some(is_run),
                        ..Default::default()
                    },
                );
            }

            let cfg = lg_manager::load_lg_config();
            let is_degraded_or_bypass = lg_manager::is_thinq_degraded()
                || cfg.get("monitoring_mode").and_then(|v| v.as_str()) == Some("bypass");
            let is_always_on = cfg
                .get("dryer_always_on")
                .and_then(|v| v.as_bool())
                .unwrap_or(false);

            if !is_current_countdown_gen(&ent, gen) {
                cancelled = true;
                break;
            }

            let cust_info = get_customer_info(&ent);
            let cust_name_str = cust_info
                .as_ref()
                .and_then(|c| c.name.as_deref())
                .unwrap_or("-");

            if is_lg_machine && !is_degraded_or_bypass {
                let existing_state = sse_manager::get_latest_state(&ent).unwrap_or_default();
                let existing_parts: Vec<String> = if existing_state.is_empty() {
                    Vec::new()
                } else {
                    existing_state.split('|').map(str::to_string).collect()
                };
                let run_st_val = existing_parts.get(2).map(String::as_str).unwrap_or("");
                let is_live_cloud_sensor = existing_parts.len() >= 6
                    && (is_active_run_state(run_st_val)
                        || matches!(run_st_val, "Completed" | "Pause" | "Detecting" | "Error"))
                    && !run_st_val.contains("Offline")
                    && !run_st_val.contains("Menit");

                if !is_current_countdown_gen(&ent, gen) {
                    cancelled = true;
                    break;
                }
                if is_live_cloud_sensor {
                    let state =
                        update_live_cloud_sensor_state(&existing_state, &control_time, cust_name_str);
                    sse_manager::set_latest_state(&ent, &state);
                } else if is_running_flag {
                    let state = format!(
                        "{ent}|Running|Running (Offline)|{control_time}|-|-|0|{cust_name_str}"
                    );
                    sse_manager::update_and_broadcast(&ent, &state);
                } else {
                    let state = format!("{ent}|Ready|Idle|{control_time}|-|-|0|{cust_name_str}");
                    sse_manager::update_and_broadcast(&ent, &state);
                }
            } else {
                let ent_lower = ent.to_lowercase();
                let is_dryer_ent = !is_lg_machine
                    && (is_tuya
                        || tuya_manager::is_dryer_machine_binding(&ent)
                        || crate::app::utils::contains_dryer_keyword(&ent_lower));
                let state = if is_always_on && is_dryer_ent {
                    format!("{ent}|Ready|Relay ON|--:--|-|-|0|{cust_name_str}")
                } else if is_running_flag || duration_minutes > 5 {
                    if is_dryer_ent {
                        format!("{ent}|Running|{duration_minutes} Menit|{control_time}|-|-|0|{cust_name_str}")
                    } else {
                        format!("{ent}|Running|Running (Offline)|{control_time}|-|-|0|{cust_name_str}")
                    }
                } else {
                    format!("{ent}|Ready|Idle|{control_time}|-|-|0|{cust_name_str}")
                };
                if !is_current_countdown_gen(&ent, gen) {
                    cancelled = true;
                    break;
                }
                sse_manager::update_and_broadcast(&ent, &state);
            }

            std::thread::sleep(Duration::from_secs(1));
            loop_tick += 1;
        }

        let latest_gen = COUNTDOWN_GENERATION
            .lock()
            .unwrap_or_else(|e| e.into_inner())
            .get(&ent)
            .copied()
            .unwrap_or(0);
        if cancelled || latest_gen != gen {
            debug_manager::log_stdout(&format!(
                "[Countdown] Thread for {ent} (gen={gen}) exiting silently (cancelled/superseded)."
            ));
            // Only clean up ACTIVE_COUNTDOWN_THREADS if we are still the active generation;
            // NEVER remove a newer generation's flag when superseded!
            if latest_gen == gen {
                ACTIVE_COUNTDOWN_THREADS
                    .lock()
                    .unwrap_or_else(|e| e.into_inner())
                    .remove(&ent);
            }
            return;
        }

        let op_lock = machine_op_mutex(&ent);
        let _op_guard = op_lock.lock().unwrap_or_else(|e| e.into_inner());

        let locked_gen = COUNTDOWN_GENERATION
            .lock()
            .unwrap_or_else(|e| e.into_inner())
            .get(&ent)
            .copied()
            .unwrap_or(0);
        if locked_gen != gen {
            debug_manager::log_stdout(&format!(
                "[Countdown] Thread for {ent} (gen={gen}) superseded before completion (latest={locked_gen})."
            ));
            return;
        }

        let is_running_flag = {
            let tr_guard = STATE_TRANSITIONS.lock().unwrap_or_else(|e| e.into_inner());
            tr_guard
                .get(&ent)
                .map(|t| t.wa_start_sent || t.last_state == "Running (Offline)")
                .unwrap_or(false)
        };
        let cust_info = get_customer_info(&ent);
        let cust_name = cust_info.as_ref().and_then(|c| c.name.clone());
        let cust_name_str = cust_name.as_deref().unwrap_or("-");

        let ent_lower = ent.to_lowercase();
        if !is_lg_machine
            && (is_tuya
                || tuya_manager::is_dryer_machine_binding(&ent)
                || crate::app::utils::contains_dryer_keyword(&ent_lower))
        {
            if is_running_flag || duration_minutes > 5 {
                debug_manager::log_stdout(&format!(
                    "[Tuya] Completed drying cycle for {ent}. Triggering notifications."
                ));
                finish_and_notify_unlocked(&ent, true, None, None, false);
            } else {
                debug_manager::log_stdout(&format!(
                    "[Tuya] Booking window expired for {ent}. Setting Ready without WA selesai."
                ));
                expire_booking(&ent);
            }
        } else if is_lg_machine {
            if is_running_flag || duration_minutes > 5 {
                debug_manager::log_stdout(&format!(
                    "[LG Offline] Offline wash cycle countdown ended for {ent}. Sending WA if last machine and auto-releasing cleanly."
                ));
                if let Some(ref cinfo) = cust_info {
                    if let Some(ref cust_phone) = cinfo.phone {
                        if !cust_phone.trim().is_empty() {
                            if !is_wa_completion_sent(&ent) && is_last_machine_for_customer(&ent) {
                                dispatch_completion_wa(
                                    cust_phone,
                                    cust_name.as_deref(),
                                    &ent,
                                    cinfo.order_id,
                                    None,
                                    false,
                                );
                            } else {
                                debug_manager::log_stdout(&format!(
                                    "[LG Offline] Machine {ent} completed, WA already sent or NOT last machine for {cust_name_str}. Suppressing WA."
                                ));
                            }
                        }
                    }
                }
                finalize_completed_session(None, &ent, "Completed", true);
            } else {
                debug_manager::log_stdout(&format!(
                    "[LG] Booking window expired for {ent}. Setting Ready without WA selesai."
                ));
                expire_booking(&ent);
            }
        } else if is_running_flag || duration_minutes > 5 {
            debug_manager::log_stdout(&format!(
                "[Manual Washer] Wash cycle countdown ended for {ent}. Sending WA if last machine and auto-releasing cleanly."
            ));
            if let Some(ref cinfo) = cust_info {
                if let Some(ref cust_phone) = cinfo.phone {
                    if !cust_phone.trim().is_empty() {
                        if !is_wa_completion_sent(&ent) && is_last_machine_for_customer(&ent) {
                            dispatch_completion_wa(
                                cust_phone,
                                cust_name.as_deref(),
                                &ent,
                                cinfo.order_id,
                                None,
                                false,
                            );
                        } else {
                            debug_manager::log_stdout(&format!(
                                "[Manual Washer] Machine {ent} completed, WA already sent or NOT last machine for {cust_name_str}. Suppressing WA."
                            ));
                        }
                    }
                }
            }
            finalize_completed_session(None, &ent, "Completed", true);
        } else {
            expire_booking(&ent);
        }

        let current_gen_end = COUNTDOWN_GENERATION
            .lock()
            .unwrap_or_else(|e| e.into_inner())
            .get(&ent)
            .copied()
            .unwrap_or(0);
        if current_gen_end == gen {
            ACTIVE_COUNTDOWN_THREADS
                .lock()
                .unwrap_or_else(|e| e.into_inner())
                .remove(&ent);
        }
    });
}

const RESUME_WA_COOLDOWN_SECONDS: i64 = 300;

fn resolve_resumed_wa_flags_with_conn(
    conn: Option<&Connection>,
    entity_id: &str,
    phone: Option<&str>,
    wa_start_sent: bool,
    wa_completion_sent: bool,
) -> (bool, bool) {
    let Some(phone) = phone else {
        return (wa_start_sent, wa_completion_sent);
    };
    let check_sent = |event_type: &str| match conn {
        Some(c) => {
            database::has_wa_been_sent_with_conn(c, entity_id, event_type, phone, RESUME_WA_COOLDOWN_SECONDS)
        }
        None => database::has_wa_been_sent(entity_id, event_type, phone, RESUME_WA_COOLDOWN_SECONDS),
    };
    let comp = if wa_completion_sent {
        true
    } else {
        check_sent("complete")
    };
    let start = if wa_start_sent {
        true
    } else {
        check_sent("start")
    };
    (start, comp)
}

/// Resumes persisted active timers and restores customer allocations from SQLite on startup.
pub fn resume_active_timers() {
    let timers = database::get_all_active_timers();
    let now = Local::now().naive_local();
    let mut resumed_count = 0usize;

    // Pass 1: pre-hydrate ALL persisted customers into CUSTOMER_INFO and MACHINE_STATUS BEFORE
    // checking expired timers so `is_last_machine_for_customer` sees sibling active machines!
    let mut resolved_entries: Vec<(database::ActiveTimer, String)> = Vec::with_capacity(timers.len());
    for timer in timers {
        let entity_id = resolve_entity(&timer.entity_id).unwrap_or_else(|| timer.entity_id.clone());
        if entity_id != timer.entity_id {
            // Migrate renamed active_timer key cleanly so old key never orphans in SQLite
            database::remove_active_timer(&timer.entity_id);
        }
        if timer.customer_name.is_some()
            || timer.customer_phone.is_some()
            || timer.order_id.is_some()
        {
            set_customer_info(
                &entity_id,
                timer.customer_name.as_deref(),
                timer.customer_phone.as_deref(),
                timer.order_id,
            );
        }
        resolved_entries.push((timer, entity_id));
    }

    for (timer, entity_id) in resolved_entries {
        let is_dryer_db = tuya_manager::is_dryer_machine_binding(&entity_id);
        let default_dur = if is_dryer_db {
            45
        } else if lg_manager::is_lg_machine_in_db(&entity_id)
            || entity_id.to_lowercase().contains("cuci")
            || entity_id.to_lowercase().contains("wash")
        {
            40
        } else {
            45
        };
        let duration_minutes = if timer.duration_minutes > 0 {
            timer.duration_minutes
        } else {
            default_dur
        };
        let is_running = timer.is_running == 1;
        let saved_run_state = if timer.run_state.trim().is_empty() {
            if is_running {
                "Running (Offline)".to_string()
            } else {
                "Idle".to_string()
            }
        } else {
            timer.run_state.clone()
        };
        let (wa_start_sent, mut wa_completion_sent) = resolve_resumed_wa_flags_with_conn(
            None,
            &entity_id,
            timer.customer_phone.as_deref(),
            timer.wa_start_sent == 1,
            timer.wa_completion_sent == 1,
        );
        let is_lg_machine = lg_manager::is_lg_machine_in_db(&entity_id);

        let mut saved_order_id: Option<i64> = None;
        if timer.customer_name.is_some()
            || timer.customer_phone.is_some()
            || timer.order_id.is_some()
        {
            saved_order_id = timer.order_id.or_else(|| {
                get_active_order_for_customer(
                    timer.customer_phone.as_deref(),
                    timer.customer_name.as_deref(),
                )
            });
            set_customer_info(
                &entity_id,
                timer.customer_name.as_deref(),
                timer.customer_phone.as_deref(),
                saved_order_id,
            );
        }
        if !wa_completion_sent {
            if let Some(oid) = saved_order_id.filter(|&id| id > 0) {
                if database::is_order_wa_completion_sent(oid) {
                    wa_completion_sent = true;
                }
            }
        }

        {
            let mut tr_guard = STATE_TRANSITIONS.lock().unwrap_or_else(|e| e.into_inner());
            tr_guard.insert(
                entity_id.clone(),
                StateTransitionTracker {
                    last_state: saved_run_state.clone(),
                    wa_start_sent: wa_start_sent || is_running,
                    wa_completion_sent,
                    cycle_completed: false,
                    saw_running: is_running || is_active_run_state(&saved_run_state),
                    wait_prev_cycle_finish_until: None,
                    min_active_run_guard_until: None,
                },
            );
        }

        let last_saved_str = timer
            .last_saved_time
            .as_deref()
            .unwrap_or(&timer.started_at);
        let last_saved_dt = NaiveDateTime::parse_from_str(last_saved_str, DATETIME_FMT).ok();
        let end_time_dt = NaiveDateTime::parse_from_str(&timer.end_time, DATETIME_FMT).ok();

        let last_remain_seconds = match timer.last_remain_seconds {
            Some(s) if s >= 0 => s,
            _ => match (end_time_dt, last_saved_dt) {
                (Some(end_dt), Some(saved_dt)) => (end_dt - saved_dt).num_seconds().max(0),
                _ => duration_minutes * 60,
            },
        };

        let is_tuya_device = tuya_manager::resolve_tuya_device(&entity_id).is_some();
        let mut tuya_hardware_read = false;
        let mut effective_remaining: i64 = 0;

        if is_tuya_device {
            let tuya_stat = tuya_manager::get_dryer_status_sync(&entity_id);
            if tuya_stat.success {
                if tuya_stat.switch && tuya_stat.countdown > 0 {
                    effective_remaining = tuya_stat.countdown;
                    tuya_hardware_read = true;
                    debug_manager::log_stdout(&format!(
                        "[Timer Recovery - Tuya Hardware Direct] {entity_id}: read exact hardware countdown directly from Tuya chip: {effective_remaining}s ({}m {}s)",
                        effective_remaining / 60,
                        effective_remaining % 60
                    ));
                } else if !tuya_stat.switch {
                    effective_remaining = 0;
                    tuya_hardware_read = true;
                    debug_manager::log_stdout(&format!(
                        "[Timer Recovery - Tuya Hardware Direct] {entity_id}: Tuya hardware reported switch OFF. Marking expired."
                    ));
                }
            }
        }

        if !tuya_hardware_read {
            if let Some(end_dt) = end_time_dt.filter(|_| now.year() >= 2024) {
                let rem_from_end = (end_dt - now).num_seconds();
                if rem_from_end > 0 {
                    effective_remaining = rem_from_end;
                    debug_manager::log_stdout(&format!(
                        "[Timer Recovery - Real Clock Priority] {entity_id}: target end_time={} (now={}). Exact remaining: {effective_remaining}s ({}m {}s)",
                        timer.end_time,
                        format_dt(now),
                        effective_remaining / 60,
                        effective_remaining % 60
                    ));
                } else {
                    effective_remaining = 0;
                    debug_manager::log_stdout(&format!(
                        "[Timer Recovery - Expired] {entity_id}: target end_time={} has passed (now={}).",
                        timer.end_time,
                        format_dt(now)
                    ));
                }
            } else if let Some(saved_dt) = last_saved_dt.filter(|_| now.year() >= 2024) {
                let elapsed = (now - saved_dt).num_seconds().max(0);
                effective_remaining = (last_remain_seconds - elapsed).max(0);
                debug_manager::log_stdout(&format!(
                    "[Timer Recovery - Checkpoint] {entity_id}: elapsed {elapsed}s since {last_saved_str}. Remaining: {effective_remaining}s"
                ));
            } else {
                effective_remaining = last_remain_seconds.max(0);
                debug_manager::log_stdout(&format!(
                    "[Timer Recovery - State Fallback] {entity_id}: clock invalid, using last recorded seconds: {effective_remaining}s"
                ));
            }
        }

        let cust_name_str = timer.customer_name.as_deref().unwrap_or("-");
        if effective_remaining > 0 {
            let new_end_time = match end_time_dt {
                Some(edt) if edt > now => edt,
                _ => now + ChronoDuration::seconds(effective_remaining),
            };
            set_machine_end_time(&entity_id, new_end_time);

            if entity_id != timer.entity_id {
                database::save_active_timer(&database::SaveActiveTimerParams {
                    entity_id: entity_id.clone(),
                    end_time: format_dt(new_end_time),
                    source: timer.source.clone(),
                    duration_minutes,
                    customer_name: timer.customer_name.clone(),
                    customer_phone: timer.customer_phone.clone(),
                    last_remain_seconds: Some(effective_remaining),
                    is_running,
                    run_state: saved_run_state.clone(),
                    wa_start_sent: wa_start_sent || is_running,
                    wa_completion_sent,
                    started_at: Some(timer.started_at.clone()),
                    order_id: get_customer_info(&entity_id).and_then(|c| c.order_id),
                });
            } else {
                database::update_active_timer_checkpoint(
                    &entity_id,
                    &database::TimerCheckpointUpdate {
                        remain_seconds: effective_remaining,
                        run_state: Some(saved_run_state.clone()),
                        is_running: Some(is_running),
                        wa_start_sent: Some(wa_start_sent || is_running),
                        wa_completion_sent: Some(wa_completion_sent),
                        end_time: Some(format_dt(new_end_time)),
                    },
                );
            }

            let m = effective_remaining / 60;
            let s = effective_remaining % 60;
            let control_time = format!("{m}:{s:02}");

            let state = if is_running {
                let run_state_to_show = if saved_run_state.to_lowercase().contains("offline") {
                    "Running (Offline)".to_string()
                } else {
                    saved_run_state
                };
                format!("{entity_id}|Running|{run_state_to_show}|{control_time}|-|-|0|{cust_name_str}")
            } else if is_lg_machine {
                format!("{entity_id}|Ready|Idle|{control_time}|-|-|0|{cust_name_str}")
            } else {
                format!(
                    "{entity_id}|Ready|{duration_minutes} Menit|{control_time}|-|-|0|{cust_name_str}"
                )
            };

            sse_manager::update_and_broadcast(&entity_id, &state);
            start_countdown_broadcast(&entity_id, new_end_time, duration_minutes);
            resumed_count += 1;
        } else {
            debug_manager::log_stdout(&format!(
                "[Timer Recovery] Timer expired for {entity_id} while offline. Customer: {:?}",
                timer.customer_name
            ));
            if is_running || duration_minutes > 5 {
                if let Some(ref phone) = timer.customer_phone {
                    if !phone.trim().is_empty()
                        && !wa_completion_sent
                        && is_last_machine_for_customer(&entity_id)
                    {
                        let saved_oid = get_customer_info(&entity_id).and_then(|c| c.order_id);
                        dispatch_completion_wa(
                            phone,
                            timer.customer_name.as_deref(),
                            &entity_id,
                            saved_oid,
                            None,
                            false,
                        );
                    }
                }
                let final_run = if is_lg_machine { "Completed" } else { "Idle" };
                finalize_completed_session(None, &entity_id, final_run, is_lg_machine);
            } else {
                expire_booking(&entity_id);
            }
        }
    }

    debug_manager::log_stdout(&format!(
        "[Timer] Resumed {resumed_count} active timer(s) and restored customer allocations from database"
    ));
}

/// Starts customer/admin machine monitoring (serialized per machine with idempotency & active-session lock).
pub fn start_machine_monitoring(
    entity_id: &str,
    customer_name: Option<&str>,
    customer_phone: Option<&str>,
    source: &str,
    duration_seconds: i64,
    order_id: Option<i64>,
) -> (String, u16) {
    let op_lock = machine_op_mutex(entity_id);
    let _guard = op_lock.lock().unwrap_or_else(|e| e.into_inner());
    let resolved_oid_preview = order_id.or_else(|| {
        if customer_name.is_some() || customer_phone.is_some() {
            get_active_order_for_customer(customer_phone, customer_name)
        } else {
            None
        }
    });
    if let Some(conflict) = check_active_session_conflict(entity_id, resolved_oid_preview, customer_name) {
        return conflict;
    }
    start_machine_monitoring_unlocked(
        entity_id,
        customer_name,
        customer_phone,
        source,
        duration_seconds,
        order_id,
    )
}

fn start_machine_monitoring_unlocked(
    entity_id: &str,
    customer_name: Option<&str>,
    customer_phone: Option<&str>,
    source: &str,
    duration_seconds: i64,
    order_id: Option<i64>,
) -> (String, u16) {
    start_machine_monitoring_inner(
        entity_id,
        customer_name,
        customer_phone,
        source,
        duration_seconds,
        order_id,
        false,
    )
}

fn start_machine_monitoring_inner(
    entity_id: &str,
    customer_name: Option<&str>,
    customer_phone: Option<&str>,
    source: &str,
    duration_seconds: i64,
    order_id: Option<i64>,
    skip_tuya_start: bool,
) -> (String, u16) {
    let resolved_order_id = order_id.or_else(|| {
        if customer_name.is_some() || customer_phone.is_some() {
            get_active_order_for_customer(customer_phone, customer_name)
        } else {
            None
        }
    });
    let _starting_guard = StartingSessionGuard::enter(entity_id, resolved_order_id, customer_name);

    debug_manager::log_stdout(&format!(
        "[Monitor] Starting monitoring for {entity_id} (customer={customer_name:?}, phone={customer_phone:?}, order_id={resolved_order_id:?}, duration={duration_seconds}s)"
    ));

    let cfg = lg_manager::load_lg_config();
    let is_always_on = cfg
        .get("dryer_always_on")
        .and_then(|v| v.as_bool())
        .unwrap_or(false);
    let configured_dryer_dur = cfg
        .get("dryer_duration_minutes")
        .and_then(|v| v.as_i64())
        .unwrap_or(45);

    let is_lg_machine = lg_manager::is_lg_machine_in_db(entity_id);
    let is_tuya = !is_lg_machine && tuya_manager::resolve_tuya_device(entity_id).is_some();
    let eid_lower = entity_id.to_lowercase();
    let is_dryer = !is_lg_machine
        && (is_tuya
            || tuya_manager::is_dryer_machine_binding(entity_id)
            || crate::app::utils::contains_dryer_keyword(&eid_lower));
    let monitoring_mode = cfg
        .get("monitoring_mode")
        .and_then(|v| v.as_str())
        .unwrap_or("hybrid");

    let mut eff_dur_secs = duration_seconds;
    if is_dryer {
        let tuya_dur_mins = if eff_dur_secs <= 300 {
            if is_always_on {
                eff_dur_secs = 86400;
                0
            } else {
                eff_dur_secs = configured_dryer_dur * 60;
                configured_dryer_dur
            }
        } else {
            eff_dur_secs / 60
        };

        if is_tuya && !skip_tuya_start {
            let tuya_res = tuya_manager::start_dryer_sync(entity_id, Some(tuya_dur_mins));
            if !tuya_res.success {
                let err_detail = tuya_res
                    .error
                    .unwrap_or_else(|| "Perangkat tidak merespon (LAN & Cloud gagal)".to_string());
                if is_tuya && monitoring_mode != "bypass" {
                    debug_manager::log_stdout(&format!(
                        "[Tuya] Abort monitoring for {entity_id}: failed to start physical smartplug ({err_detail})."
                    ));
                    return (
                        format!("Gagal menyalakan smartplug Tuya {entity_id}: {err_detail}"),
                        502,
                    );
                }
                debug_manager::log_stdout(&format!(
                    "[Tuya] Warning: Failed to start physical smartplug {entity_id}: {err_detail}. Continuing software monitoring."
                ));
            }
        }
    }

    database::log_usage(entity_id, "MONITOR_START", source);
    let now_str = format_dt(Local::now().naive_local());
    sse_manager::broadcast(&format!(
        "LOG|{now_str}|{entity_id}|MONITOR_START|{entity_id}|{source}"
    ));

    let configured_washer_dur = cfg
        .get("washer_duration_minutes")
        .and_then(|v| v.as_i64())
        .unwrap_or(40)
        .max(15);

    let is_bypass_mode = cfg
        .get("monitoring_mode")
        .and_then(|v| v.as_str())
        .map(|s| s.eq_ignore_ascii_case("bypass"))
        .unwrap_or(false);
    let existing_state = sse_manager::get_latest_state(entity_id).unwrap_or_default();
    let is_currently_offline = !is_lg_machine
        || is_bypass_mode
        || existing_state.contains("OFFLINE")
        || existing_state.contains("Offline")
        || lg_manager::is_thinq_degraded();

    // Offline/manual/bypass washers cannot rely on a ThinQ sensor to cancel a 5-min booking window;
    // run them for the configured washer duration. Online LG washers default to a 5-min booking window
    // (300s) when duration <= 0 so an unstarted booking expires cleanly instead of sending false WA!
    if !is_dryer {
        if is_currently_offline && (eff_dur_secs <= 0 || eff_dur_secs <= 300) {
            eff_dur_secs = configured_washer_dur * 60;
        } else if !is_currently_offline && eff_dur_secs <= 0 {
            eff_dur_secs = 300;
        }
    }

    // Detect physical LG washer live state before assigning:
    //  1) Tail spin (<=5m remaining): keep booking 5m + tail-spin guard so lingering old spin never fires premature WA.
    //  2) Already physically started ahead of booking (Detecting or >5m remaining): immediately track as active run
    //     with full washer backup duration AND a 45s cloud-lag shield (if it turns out to be a lagged old cycle turning
    //     off within 45s, the shield cleanly transitions the new customer back into a fresh 5m booking without bouncing!).
    let mut prev_was_running_tail = false;
    let mut already_running_live_state: Option<(String, String, Option<i64>)> = None;
    if !is_dryer && !is_currently_offline && !existing_state.is_empty() {
        let prev_parts: Vec<&str> = existing_state.split('|').collect();
        if prev_parts.len() >= 4 {
            let prev_st_val = prev_parts[1].trim().to_uppercase();
            let prev_run_val = prev_parts[2].trim();
            let prev_rem_raw = prev_parts[3].trim();
            let prev_rem_min = parse_thinq_remain_minutes(prev_rem_raw);
            let is_live_active = (matches!(prev_st_val.as_str(), "RUNNING" | "RUN")
                || is_active_run_state(prev_run_val))
                && !prev_run_val.to_lowercase().contains("offline")
                && !prev_run_val.to_lowercase().contains("menit")
                && !prev_run_val.to_lowercase().contains("pause");
            if is_live_active {
                if prev_run_val.eq_ignore_ascii_case("detecting") {
                    already_running_live_state =
                        Some((prev_run_val.to_string(), prev_rem_raw.to_string(), prev_rem_min));
                } else if prev_rem_min.map(|m| m <= 5).unwrap_or(false) {
                    prev_was_running_tail = true;
                } else {
                    already_running_live_state =
                        Some((prev_run_val.to_string(), prev_rem_raw.to_string(), prev_rem_min));
                }
            }
        }
    }

    if let Some((_, _, ref live_rem)) = already_running_live_state {
        let backup_mins = match live_rem {
            Some(m) if *m > 0 && *m <= 360 => (*m + 10).max(configured_washer_dur).min(240),
            _ => configured_washer_dur,
        };
        eff_dur_secs = backup_mins * 60;
    }

    let mut duration_minutes = if eff_dur_secs > 0 { eff_dur_secs / 60 } else { 5 };
    if duration_minutes <= 0 {
        duration_minutes = 5;
        eff_dur_secs = 300;
    }

    let now_local = Local::now().naive_local();
    let end_time = now_local + ChronoDuration::seconds(eff_dur_secs);
    let is_adopted_live_run = already_running_live_state.is_some();
    let is_running_now = ((is_currently_offline || is_dryer) && (is_always_on || duration_minutes > 5))
        || is_adopted_live_run;
    let run_state_init = if is_dryer {
        if is_always_on {
            "Relay ON".to_string()
        } else {
            format!("{duration_minutes} Menit")
        }
    } else if let Some((ref live_rs, _, _)) = already_running_live_state {
        live_rs.clone()
    } else if is_running_now {
        "Running (Offline)".to_string()
    } else {
        "Idle".to_string()
    };

    bump_session_mutation_version(entity_id);
    LAST_RELEASE_REASON
        .lock()
        .unwrap_or_else(|e| e.into_inner())
        .remove(entity_id);

    {
        let mut tr_guard = STATE_TRANSITIONS.lock().unwrap_or_else(|e| e.into_inner());
        tr_guard.insert(
            entity_id.to_string(),
            StateTransitionTracker {
                last_state: run_state_init.clone(),
                wa_start_sent: is_running_now,
                wa_completion_sent: false,
                cycle_completed: false,
                saw_running: is_running_now,
                wait_prev_cycle_finish_until: if prev_was_running_tail {
                    Some(now_local + ChronoDuration::minutes(5))
                } else {
                    None
                },
                min_active_run_guard_until: if is_adopted_live_run {
                    Some(now_local + ChronoDuration::seconds(45))
                } else {
                    None
                },
            },
        );
    }

    set_machine_end_time(entity_id, end_time);
    if customer_name.is_some() || customer_phone.is_some() || resolved_order_id.is_some() {
        set_customer_info(entity_id, customer_name, customer_phone, resolved_order_id);
    }

    database::save_active_timer(&database::SaveActiveTimerParams {
        entity_id: entity_id.to_string(),
        end_time: format_dt(end_time),
        source: source.to_string(),
        duration_minutes,
        customer_name: customer_name.map(str::to_string),
        customer_phone: customer_phone.map(str::to_string),
        last_remain_seconds: Some(eff_dur_secs),
        is_running: is_running_now,
        run_state: run_state_init.clone(),
        wa_start_sent: is_running_now,
        wa_completion_sent: false,
        started_at: None,
        order_id: resolved_order_id,
    });

    let m = eff_dur_secs / 60;
    let s = eff_dur_secs % 60;
    let control_time = format!("{m}:{s:02}");
    let cust_name_str = customer_name.unwrap_or("-");

    let state = if is_dryer {
        if is_always_on {
            format!("{entity_id}|Ready|Relay ON|--:--|-|-|0|{cust_name_str}")
        } else {
            format!("{entity_id}|Running|{duration_minutes} Menit|{control_time}|-|-|0|{cust_name_str}")
        }
    } else if let Some((ref live_rs, ref live_rem, _)) = already_running_live_state {
        format!("{entity_id}|Running|{live_rs}|{live_rem}|-|-|0|{cust_name_str}")
    } else if is_running_now {
        format!("{entity_id}|Running|Running (Offline)|{control_time}|-|-|0|{cust_name_str}")
    } else if is_lg_machine {
        format!("{entity_id}|Ready|Idle|{control_time}|-|-|0|{cust_name_str}")
    } else {
        format!("{entity_id}|Ready|{duration_minutes} Menit|{control_time}|-|-|0|{cust_name_str}")
    };

    sse_manager::update_and_broadcast(entity_id, &state);
    start_countdown_broadcast(entity_id, end_time, duration_minutes);

    let poll_interval = if is_lg_machine && !is_currently_offline {
        if is_adopted_live_run || prev_was_running_tail {
            5
        } else {
            20
        }
    } else if is_currently_offline {
        30
    } else {
        180
    };
    lg_manager::set_next_poll_time(entity_id, poll_interval);

    STARTED_SESSION_META
        .lock()
        .unwrap_or_else(|e| e.into_inner())
        .insert(
            entity_id.to_string(),
            (
                resolved_order_id,
                customer_name.map(str::to_string),
                std::time::Instant::now(),
            ),
        );

    ("monitoring_started".to_string(), 200)
}

/// Manually stops monitoring a machine, releases customer/DB state FIRST, then turns off Tuya plug.
pub fn stop_machine_monitoring(entity_id: &str, source: &str) -> (String, u16) {
    let op_lock = machine_op_mutex(entity_id);
    let _guard = op_lock.lock().unwrap_or_else(|e| e.into_inner());
    debug_manager::log_stdout(&format!(
        "[Monitor] Stopping monitoring for {entity_id} (source={source})"
    ));

    database::log_usage(entity_id, "MONITOR_STOP", source);
    let now_str = format_dt(Local::now().naive_local());
    sse_manager::broadcast(&format!(
        "LOG|{now_str}|{entity_id}|MONITOR_STOP|{entity_id}|{source}"
    ));

    // Release memory + SQLite active_timers FIRST so concurrent GET / polls never resurrect old customer
    // while Tuya stop_dryer talks to LAN/Cloud.
    release_machine(entity_id);

    if tuya_manager::resolve_tuya_device(entity_id).is_some() {
        let _ = tuya_manager::stop_dryer_sync(entity_id);
    }

    ("monitoring_stopped".to_string(), 200)
}

fn finish_and_notify_unlocked(
    entity_id: &str,
    send_wa: bool,
    wa_message: Option<&str>,
    customer_phone: Option<&str>,
    force_send_wa: bool,
) -> (String, u16) {
    let info = get_customer_info(entity_id).unwrap_or_default();
    let customer_name = info
        .name
        .clone()
        .unwrap_or_else(|| "Pelanggan".to_string());
    let target_phone = customer_phone
        .map(str::to_string)
        .filter(|s| !s.is_empty())
        .or_else(|| info.phone.clone());
    let order_id = info.order_id;

    debug_manager::log_stdout(&format!(
        "[Monitor] Finishing machine {entity_id} for {customer_name} (send_wa={send_wa}, phone={target_phone:?}, custom_msg={}, force={force_send_wa})",
        wa_message.is_some()
    ));

    if send_wa {
        if let Some(phone) = target_phone {
            if !phone.trim().is_empty() {
                let already_sent = is_wa_completion_sent(entity_id);
                if already_sent && !force_send_wa {
                    debug_manager::log_stdout(&format!(
                        "[Monitor] Skipping duplicate WA on finish for {entity_id} (order #{order_id:?} already WA'd/queued)."
                    ));
                } else if force_send_wa {
                    dispatch_completion_wa(
                        &phone,
                        Some(&customer_name),
                        entity_id,
                        order_id,
                        wa_message,
                        true,
                    );
                } else if is_last_machine_for_customer(entity_id) {
                    dispatch_completion_wa(
                        &phone,
                        Some(&customer_name),
                        entity_id,
                        order_id,
                        wa_message,
                        false,
                    );
                } else {
                    debug_manager::log_stdout(&format!(
                        "[Monitor] Skipping automated WA selesai for {entity_id} because order #{order_id:?} / {customer_name} still has other active/pending machines."
                    ));
                }
            }
        }
    }

    database::log_usage(entity_id, "MONITOR_STOP", "kasir");
    let now_str = format_dt(Local::now().naive_local());
    sse_manager::broadcast(&format!(
        "LOG|{now_str}|{entity_id}|MONITOR_STOP|{entity_id}|kasir"
    ));

    // Release customer + active_timers IMMEDIATELY BEFORE hardware stop_dryer so no poll or
    // subsequent customer start ever sees stale customer_info during LAN/Cloud I/O.
    release_machine_with_reason(entity_id, "completed");

    if tuya_manager::resolve_tuya_device(entity_id).is_some() {
        let cfg = lg_manager::load_lg_config();
        let always_on = cfg
            .get("dryer_always_on")
            .and_then(|v| v.as_bool())
            .unwrap_or(false);
        if !always_on {
            let _ = tuya_manager::stop_dryer_sync(entity_id);
        }
    }

    ("monitoring_stopped".to_string(), 200)
}

/// Manually finishes a machine session, sends completion WA if eligible (or forced),
/// releases state immediately under per-machine lock, and turns off Tuya plug unless `dryer_always_on`.
pub fn finish_and_notify_with_options(
    entity_id: &str,
    send_wa: bool,
    wa_message: Option<&str>,
    customer_phone: Option<&str>,
    force_send_wa: bool,
) -> (String, u16) {
    let op_lock = machine_op_mutex(entity_id);
    let _guard = op_lock.lock().unwrap_or_else(|e| e.into_inner());
    finish_and_notify_unlocked(entity_id, send_wa, wa_message, customer_phone, force_send_wa)
}

/// Manually finishes a machine session, sends completion WA if eligible, and releases it.
pub fn finish_and_notify(
    entity_id: &str,
    send_wa: bool,
    wa_message: Option<&str>,
    customer_phone: Option<&str>,
) -> (String, u16) {
    finish_and_notify_with_options(entity_id, send_wa, wa_message, customer_phone, false)
}

/// Replaces the current customer on an occupied machine and starts fresh monitoring for the new one.
pub fn replace_customer(
    entity_id: &str,
    new_customer_name: &str,
    new_customer_phone: Option<&str>,
    send_wa_to_previous: bool,
    wa_message: Option<&str>,
    previous_customer_phone: Option<&str>,
) -> (String, u16) {
    replace_customer_with_options(
        entity_id,
        new_customer_name,
        new_customer_phone,
        send_wa_to_previous,
        wa_message,
        previous_customer_phone,
        None,
        None,
        false,
    )
}

/// Replaces the current customer on an occupied machine with optional `new_order_id`, explicit duration override, and `force_send_wa`.
/// Starts the physical Tuya smartplug (when applicable) BEFORE sending WA to or releasing the
/// previous customer so a Tuya timeout/failure never wipes the existing customer or cuts power.
#[allow(clippy::too_many_arguments)]
pub fn replace_customer_with_options(
    entity_id: &str,
    new_customer_name: &str,
    new_customer_phone: Option<&str>,
    send_wa_to_previous: bool,
    wa_message: Option<&str>,
    previous_customer_phone: Option<&str>,
    new_order_id: Option<i64>,
    duration_seconds: Option<i64>,
    force_send_wa: bool,
) -> (String, u16) {
    let is_tuya = tuya_manager::resolve_tuya_device(entity_id).is_some();
    replace_customer_core(
        entity_id,
        new_customer_name,
        new_customer_phone,
        send_wa_to_previous,
        wa_message,
        previous_customer_phone,
        new_order_id,
        duration_seconds,
        force_send_wa,
        is_tuya,
        tuya_manager::start_dryer_sync,
    )
}

#[allow(clippy::too_many_arguments)]
fn replace_customer_core<F>(
    entity_id: &str,
    new_customer_name: &str,
    new_customer_phone: Option<&str>,
    send_wa_to_previous: bool,
    wa_message: Option<&str>,
    previous_customer_phone: Option<&str>,
    new_order_id: Option<i64>,
    duration_seconds: Option<i64>,
    force_send_wa: bool,
    is_tuya: bool,
    tuya_starter: F,
) -> (String, u16)
where
    F: FnOnce(&str, Option<i64>) -> tuya_manager::TuyaActionResult,
{
    let op_lock = machine_op_mutex(entity_id);
    let _guard = op_lock.lock().unwrap_or_else(|e| e.into_inner());

    let prev_info = get_customer_info(entity_id).unwrap_or_default();
    let prev_name = prev_info.name.clone().unwrap_or_default();
    let prev_phone = previous_customer_phone
        .map(str::to_string)
        .filter(|s| !s.is_empty())
        .or_else(|| prev_info.phone.clone())
        .unwrap_or_default();
    let prev_order_id = prev_info.order_id;

    // Anti-spam rapid duplicate replace guard (< 5s for identical order + customer on same machine).
    // Legitimate multi-cycle (2x Cuci) replaces minutes later remain unaffected.
    {
        let same_order = match (new_order_id.filter(|&o| o > 0), prev_order_id.filter(|&o| o > 0)) {
            (Some(a), Some(b)) => a == b,
            _ => false,
        };
        let same_name = !prev_name.trim().is_empty()
            && prev_name.trim().eq_ignore_ascii_case(new_customer_name.trim());
        let is_rapid_dup = STARTED_SESSION_META
            .lock()
            .unwrap_or_else(|e| e.into_inner())
            .get(entity_id)
            .map(|(meta_oid, meta_name, ts)| {
                ts.elapsed().as_secs() < 5
                    && (same_order
                        || (meta_oid.is_none()
                            && meta_name
                                .as_deref()
                                .map(|n| n.trim().eq_ignore_ascii_case(new_customer_name.trim()))
                                .unwrap_or(false)))
            })
            .unwrap_or(false);
        if is_rapid_dup && (same_order || same_name) {
            debug_manager::log_stdout(&format!(
                "[Monitor] Rejecting rapid duplicate replace (<5s) on {entity_id} for {new_customer_name} (order={new_order_id:?})."
            ));
            return (
                format!(
                    "Penggantian untuk {new_customer_name} pada {entity_id} baru saja diproses, mohon tunggu sebentar."
                ),
                409,
            );
        }
    }

    debug_manager::log_stdout(&format!(
        "[Monitor] Replacing customer on {entity_id}: {prev_name} -> {new_customer_name} (new_order_id={new_order_id:?}, send_wa_prev={send_wa_to_previous}, prev_phone={prev_phone}, custom_msg={}, force={force_send_wa})",
        wa_message.is_some()
    ));

    let cfg = lg_manager::load_lg_config();
    let monitoring_mode = cfg
        .get("monitoring_mode")
        .and_then(|v| v.as_str())
        .unwrap_or("hybrid");
    let is_always_on = cfg
        .get("dryer_always_on")
        .and_then(|v| v.as_bool())
        .unwrap_or(false);
    let configured_dryer_dur = cfg
        .get("dryer_duration_minutes")
        .and_then(|v| v.as_i64())
        .unwrap_or(45);

    let eff_dur_in = duration_seconds.unwrap_or(300);
    let mut skip_tuya_start = false;
    if is_tuya {
        let _starting_guard =
            StartingSessionGuard::enter(entity_id, new_order_id, Some(new_customer_name));
        let tuya_dur_mins = if eff_dur_in <= 300 {
            if is_always_on {
                0
            } else {
                configured_dryer_dur
            }
        } else {
            eff_dur_in / 60
        };
        let tuya_res = tuya_starter(entity_id, Some(tuya_dur_mins));
        if !tuya_res.success && monitoring_mode != "bypass" {
            let err_detail = tuya_res
                .error
                .unwrap_or_else(|| "Perangkat tidak merespon (LAN & Cloud gagal)".to_string());
            debug_manager::log_stdout(&format!(
                "[Tuya] Abort replace on {entity_id}: smartplug failed ({err_detail}); keeping previous customer '{prev_name}' untouched."
            ));
            return (
                format!("Gagal menyalakan smartplug Tuya {entity_id}: {err_detail}"),
                502,
            );
        }
        skip_tuya_start = true;
    }

    if send_wa_to_previous && !prev_phone.trim().is_empty() {
        let already_sent = is_wa_completion_sent(entity_id);
        if already_sent && !force_send_wa {
            debug_manager::log_stdout(&format!(
                "[Monitor] Skipping duplicate WA to previous customer {prev_name} on {entity_id} (order #{prev_order_id:?} already WA'd/queued)."
            ));
        } else if force_send_wa {
            dispatch_completion_wa(
                &prev_phone,
                Some(&prev_name),
                entity_id,
                prev_order_id,
                wa_message,
                true,
            );
        } else if is_last_machine_for_customer(entity_id) {
            dispatch_completion_wa(
                &prev_phone,
                Some(&prev_name),
                entity_id,
                prev_order_id,
                wa_message,
                false,
            );
        } else {
            debug_manager::log_stdout(&format!(
                "[Monitor] Skipping automated WA selesai for previous customer {prev_name} on {entity_id} because they still have other active/pending machines."
            ));
        }
    }

    database::log_usage(entity_id, "CUSTOMER_REPLACE", "kasir");
    let now_str = format_dt(Local::now().naive_local());
    sse_manager::broadcast(&format!(
        "LOG|{now_str}|{entity_id}|CUSTOMER_REPLACE|{prev_name}->{new_customer_name}|kasir"
    ));

    // Atomic in-place replace: cancel ONLY the old countdown generation without wiping
    // CUSTOMER_INFO / MACHINE_STATUS / SSE to Ready|Idle|-, so concurrent GET / polls never
    // observe an empty gap ("mental") while start_machine_monitoring_inner installs the new session
    // (including tail-spin <=5m guard or 45s cloud-lag shield based on live SSE state!).
    bump_session_mutation_version(entity_id);
    cancel_countdown_generation_only(entity_id);
    start_machine_monitoring_inner(
        entity_id,
        Some(new_customer_name),
        new_customer_phone,
        "kasir",
        eff_dur_in,
        new_order_id,
        skip_tuya_start,
    )
}

/// Pure strict 3-pass resolver from an explicit list of active `MachineRecord` rows:
/// 1. Canonical `m.name` across ALL active rows (prevents swapped/renamed `url` hijacking!)
/// 2. Immutable `m.external_id` across ALL active rows
/// 3. Legacy `m.url` fallback ONLY when no row's `name` or `external_id` matched.
pub fn resolve_entity_from_records(
    machine_name: &str,
    records: &[database::MachineRecord],
) -> Option<String> {
    let trimmed = machine_name.trim();
    if trimmed.is_empty() {
        return None;
    }
    let clean_input = trimmed.replace(' ', "_").to_lowercase();

    // Pass 1: exact canonical display name across ALL active rows
    for m in records {
        if !m.is_active || m.name.trim().is_empty() {
            continue;
        }
        let canon_sensor = m.name.trim().replace(' ', "_");
        if canon_sensor.to_lowercase() == clean_input {
            return Some(canon_sensor);
        }
    }

    // Pass 2: exact immutable external_id across ALL active rows
    for m in records {
        if !m.is_active || m.name.trim().is_empty() {
            continue;
        }
        if let Some(ref ext) = m.external_id {
            if !ext.trim().is_empty() && ext.trim().eq_ignore_ascii_case(trimmed) {
                return Some(m.name.trim().replace(' ', "_"));
            }
        }
    }

    // Pass 3: legacy url fallback ONLY if no active row's name or external_id matched
    for m in records {
        if !m.is_active || m.name.trim().is_empty() {
            continue;
        }
        if !m.url.trim().is_empty()
            && m.url.trim() != "-"
            && m.url.trim().replace(' ', "_").to_lowercase() == clean_input
        {
            return Some(m.name.trim().replace(' ', "_"));
        }
    }

    None
}

/// Resolves a machine display/name/url/external_id string into its canonical underscore-delimited
/// display sensor key (`m.name.replace(' ', "_")`) matching `handle_machines_json`.
pub fn resolve_entity(machine_name: &str) -> Option<String> {
    let trimmed = machine_name.trim();
    if trimmed.is_empty() {
        return None;
    }

    let clean_input = trimmed.replace(' ', "_").to_lowercase();
    let db_rows = database::get_all_machines();
    if let Some(resolved) = resolve_entity_from_records(trimmed, &db_rows) {
        return Some(resolved);
    }

    let mut candidates: Vec<String> = Vec::new();
    for d in tuya_manager::get_cz_devices() {
        if !d.name.is_empty() {
            candidates.push(d.name);
        }
    }

    candidates.extend(lg_manager::get_discovered_devices());
    candidates.extend(lg_manager::get_manual_dryers());

    for m in candidates {
        if m.replace(' ', "_").to_lowercase().trim() == clean_input {
            return Some(m.replace(' ', "_"));
        }
    }

    Some(trimmed.replace(' ', "_"))
}

fn is_mm_ss_time(raw: &str) -> bool {
    let s = raw.trim();
    if let Some((mins, secs)) = s.split_once(':') {
        !mins.is_empty()
            && secs.len() == 2
            && mins.chars().all(|c| c.is_ascii_digit())
            && secs.chars().all(|c| c.is_ascii_digit())
    } else {
        false
    }
}

/// Keeps `parts[7]` clean as `customer_name` while preserving live cloud sensor fields
/// and filling `remain_time` (`parts[3]`) only when empty or `--:--`.
pub fn update_live_cloud_sensor_state(
    existing_state: &str,
    control_time: &str,
    cust_name_str: &str,
) -> String {
    let mut existing_parts: Vec<String> = if existing_state.is_empty() {
        Vec::new()
    } else {
        existing_state.split('|').map(str::to_string).collect()
    };
    while existing_parts.len() < 8 {
        existing_parts.push("-".to_string());
    }
    if existing_parts[3].trim().is_empty() || existing_parts[3].trim() == "--:--" {
        existing_parts[3] = control_time.to_string();
    }
    let existing_cust = existing_parts[7].trim().to_string();
    if existing_cust.is_empty() || existing_cust == "-" || is_mm_ss_time(&existing_cust) {
        existing_parts[7] = if cust_name_str.trim().is_empty() {
            "-".to_string()
        } else {
            cust_name_str.trim().to_string()
        };
    }
    existing_parts.join("|")
}

#[cfg(test)]
mod tests {
    use super::*;

    static STATE_TEST_LOCK: LazyLock<Mutex<()>> = LazyLock::new(|| Mutex::new(()));

    #[test]
    fn ghost_session_hijacking_prevention_clears_completed_customer_on_new_physical_run() {
        let _guard = STATE_TEST_LOCK.lock().unwrap_or_else(|e| e.into_inner());
        let conn = Connection::open_in_memory().unwrap();
        database::init_db_on(&conn).unwrap();
        let eid = "Test_Ghost_Washer_1";

        // Setup completed previous customer session with NO active countdown thread
        clear_customer_info(eid);
        set_customer_info(eid, Some("Ani"), Some("081200001111"), Some(77));
        {
            let mut tr = STATE_TRANSITIONS.lock().unwrap_or_else(|e| e.into_inner());
            tr.insert(
                eid.to_string(),
                StateTransitionTracker {
                    last_state: "Completed".to_string(),
                    wa_start_sent: true,
                    wa_completion_sent: true,
                    cycle_completed: true,
                    saw_running: false,
                    wait_prev_cycle_finish_until: None,
                    min_active_run_guard_until: None,
                },
            );
        }
        {
            let mut act = ACTIVE_COUNTDOWN_THREADS
                .lock()
                .unwrap_or_else(|e| e.into_inner());
            act.insert(eid.to_string(), false);
        }

        // Physical cycle starts on hardware without POS booking
        on_thinq_state_change_with_conn(Some(&conn), eid, "Washing", "0:40", false, false);

        // Previous customer must be auto-released and unassigned state broadcast
        assert!(get_customer_info(eid).is_none());
        let tr_after = STATE_TRANSITIONS
            .lock()
            .unwrap_or_else(|e| e.into_inner())
            .get(eid)
            .cloned()
            .unwrap();
        assert_eq!(tr_after.last_state, "Washing");
        assert!(tr_after.wa_start_sent);
        assert!(!tr_after.wa_completion_sent);
        assert!(!tr_after.cycle_completed);
        assert_eq!(
            sse_manager::get_latest_state(eid).as_deref(),
            Some("Test_Ghost_Washer_1|Running|Washing|0:40|-|-|0|-")
        );

        // Cleanup
        MACHINE_STATUS
            .lock()
            .unwrap_or_else(|e| e.into_inner())
            .remove(eid);
        STATE_TRANSITIONS
            .lock()
            .unwrap_or_else(|e| e.into_inner())
            .remove(eid);
    }

    #[test]
    fn early_completion_alert_triggers_at_3_minutes_or_less() {
        let _guard = STATE_TEST_LOCK.lock().unwrap_or_else(|e| e.into_inner());
        let conn = Connection::open_in_memory().unwrap();
        database::init_db_on(&conn).unwrap();
        let eid = "Test_Early_Washer_2";

        clear_customer_info(eid);
        set_customer_info(eid, Some("Budi"), Some("081299998888"), None);
        {
            let mut tr = STATE_TRANSITIONS.lock().unwrap_or_else(|e| e.into_inner());
            tr.insert(
                eid.to_string(),
                StateTransitionTracker {
                    last_state: "Spinning".to_string(),
                    wa_start_sent: true,
                    wa_completion_sent: false,
                    cycle_completed: false,
                    saw_running: true,
                    wait_prev_cycle_finish_until: None,
                    min_active_run_guard_until: None,
                },
            );
        }
        {
            let mut act = ACTIVE_COUNTDOWN_THREADS
                .lock()
                .unwrap_or_else(|e| e.into_inner());
            act.insert(eid.to_string(), false);
        }

        // Remaining 10 minutes -> should NOT trigger completion WA
        on_thinq_state_change_with_conn(Some(&conn), eid, "Spinning", "0:10", false, false);
        assert!(!is_wa_completion_sent(eid));

        // Remaining 3 minutes -> MUST trigger early completion WA & mark cycle_completed
        on_thinq_state_change_with_conn(Some(&conn), eid, "Spinning", "0:03", false, false);
        assert!(is_wa_completion_sent(eid));

        clear_customer_info(eid);
        STATE_TRANSITIONS
            .lock()
            .unwrap_or_else(|e| e.into_inner())
            .remove(eid);
    }

    #[test]
    fn remain_minutes_parsing_matches_legacy() {
        assert_eq!(parse_remain_minutes("1:15"), 75);
        assert_eq!(parse_remain_minutes("0:03"), 3);
        assert_eq!(parse_remain_minutes("12"), 12);
        assert_eq!(parse_remain_minutes("--:--"), 999);
    }

    #[test]
    fn has_pending_items_uses_real_machines_key_schema() {
        let conn = Connection::open_in_memory().unwrap();
        database::init_db_on(&conn).unwrap();

        conn.execute(
            "INSERT INTO transactions (nama, harga, is_unlimited_stock, type, machine_type, created_at) \
             VALUES ('Paket Cuci Kering', 20000, 1, 0, 'paket_cuci_kering', '2026-04-01 08:00:00')",
            [],
        )
        .unwrap();
        let item_id = conn.last_insert_rowid();

        let order = database::create_order_with_conn(
            &conn,
            &database::CreateOrderInput {
                customer_name: "Siti".into(),
                customer_phone: Some("08123456789".into()),
                items: vec![database::OrderItemInput {
                    item_id,
                    quantity: 1.0,
                    note: None,
                }],
                ..Default::default()
            },
        )
        .unwrap();

        assert!(has_pending_items_in_orders_with_conn(
            &conn,
            Some("08123456789"),
            Some("Siti"),
            Some(order.id),
        ));
    }

    #[test]
    fn has_pending_items_handles_real_quantity_and_machine_type_column() {
        let conn = Connection::open_in_memory().unwrap();
        database::configure_connection(&conn).unwrap();
        database::init_db_on(&conn).unwrap();
        let _ = conn.execute_batch("ALTER TABLE machines ADD COLUMN machine_type TEXT NOT NULL DEFAULT 'cuci';");

        conn.execute(
            "INSERT INTO machines (machine_type, name, url, key) VALUES ('cuci', 'Unit_A', 'Unit_A', '')",
            [],
        )
        .unwrap();
        let washer_id = conn.last_insert_rowid();
        conn.execute(
            "INSERT INTO machines (machine_type, name, url, key) VALUES ('pengering', 'Unit_B', 'Unit_B', '')",
            [],
        )
        .unwrap();
        let dryer_id = conn.last_insert_rowid();

        conn.execute(
            "INSERT INTO transactions (nama, harga, is_unlimited_stock, type, machine_type, created_at) \
             VALUES ('Cuci Reguler', 10000, 1, 0, 'cuci', '2026-04-01 08:00:00')",
            [],
        )
        .unwrap();
        let wash_item_id = conn.last_insert_rowid();
        conn.execute(
            "INSERT INTO transactions (nama, harga, is_unlimited_stock, type, machine_type, created_at) \
             VALUES ('Dry Reguler', 10000, 1, 0, 'pengering', '2026-04-01 08:00:00')",
            [],
        )
        .unwrap();
        let dry_item_id = conn.last_insert_rowid();

        let order_date = (Local::now().naive_local() - ChronoDuration::hours(1))
            .format("%Y-%m-%dT%H:%M:%S%.6f")
            .to_string();
        conn.execute(
            "INSERT INTO orders (customer_name, customer_phone, order_date, total_amount, status, user_id) \
             VALUES ('Dewi', '081277776666', ?1, 30000, 'Pending', 1)",
            params![order_date],
        )
        .unwrap();
        let oid = conn.last_insert_rowid();

        // Store REAL quantity 1.5 (ceils to 2) and TEXT quantity "2"
        conn.execute(
            "INSERT INTO order_items (order_id, item_id, item_name, quantity, price) VALUES (?1, ?2, 'Cuci Reguler', 1.5, 10000)",
            params![oid, wash_item_id],
        )
        .unwrap();
        conn.execute(
            "INSERT INTO order_items (order_id, item_id, item_name, quantity, price) VALUES (?1, ?2, 'Dry Reguler', '2', 10000)",
            params![oid, dry_item_id],
        )
        .unwrap();

        assert!(has_pending_items_in_orders_with_conn(
            &conn,
            Some("081277776666"),
            Some("Dewi"),
            Some(oid),
        ));

        // 1 wash + 1 dry still leaves 1 wash + 1 dry pending
        for (mid, mname) in [(washer_id, "Unit_A"), (dryer_id, "Unit_B")] {
            conn.execute(
                "INSERT INTO machine_usage_history (order_id, machine_id, machine_name, customer_name, status, started_at) \
                 VALUES (?1, ?2, ?3, 'Dewi', 'Success', '2026-04-01T08:10:00')",
                params![oid, mid, mname],
            )
            .unwrap();
        }
        assert!(has_pending_items_in_orders_with_conn(
            &conn,
            Some("081277776666"),
            Some("Dewi"),
            Some(oid),
        ));

        // 2nd wash + 2nd dry completes all ordered runs
        for (mid, mname) in [(washer_id, "Unit_A"), (dryer_id, "Unit_B")] {
            conn.execute(
                "INSERT INTO machine_usage_history (order_id, machine_id, machine_name, customer_name, status, started_at) \
                 VALUES (?1, ?2, ?3, 'Dewi', 'Success', '2026-04-01T09:10:00')",
                params![oid, mid, mname],
            )
            .unwrap();
        }
        assert!(!has_pending_items_in_orders_with_conn(
            &conn,
            Some("081277776666"),
            Some("Dewi"),
            Some(oid),
        ));
    }

    #[test]
    fn resume_active_timers_wa_cooldown_is_300_seconds() {
        let conn = Connection::open_in_memory().unwrap();
        database::configure_connection(&conn).unwrap();
        database::init_db_on(&conn).unwrap();

        let old_ts = (Local::now().naive_local() - ChronoDuration::seconds(600))
            .format("%Y-%m-%d %H:%M:%S")
            .to_string();
        let recent_ts = (Local::now().naive_local() - ChronoDuration::seconds(60))
            .format("%Y-%m-%d %H:%M:%S")
            .to_string();
        database::log_wa_sent_with_conn(&conn, "Mesin_1", "complete", "08123456789");
        conn.execute(
            "UPDATE wa_sent_log SET sent_at = ?1 WHERE event_type = 'complete'",
            params![old_ts],
        )
        .unwrap();
        database::log_wa_sent_with_conn(&conn, "Mesin_1", "start", "08123456789");
        conn.execute(
            "UPDATE wa_sent_log SET sent_at = ?1 WHERE event_type = 'start'",
            params![recent_ts],
        )
        .unwrap();

        let (start_sent, comp_sent) = resolve_resumed_wa_flags_with_conn(
            Some(&conn),
            "Mesin_1",
            Some("08123456789"),
            false,
            false,
        );
        assert!(start_sent, "start sent 60s ago must be suppressed within 300s");
        assert!(!comp_sent, "complete sent 600s ago must NOT be suppressed under 300s cooldown");
    }

    #[test]
    fn live_cloud_sensor_state_never_overwrites_customer_name_with_control_time() {
        let existing = "Mesin_Cuci_1|Running|Washing|0:05|-|-|0|Budi";
        let updated = update_live_cloud_sensor_state(existing, "4:59", "Budi");
        let parts: Vec<&str> = updated.split('|').collect();
        assert_eq!(parts[3], "0:05");
        assert_eq!(parts[7], "Budi");

        let legacy_corrupt = "Mesin_Cuci_1|Running|Washing|--:--|-|-|0|4:59";
        let healed = update_live_cloud_sensor_state(legacy_corrupt, "4:58", "Budi");
        let healed_parts: Vec<&str> = healed.split('|').collect();
        assert_eq!(healed_parts[3], "4:58");
        assert_eq!(healed_parts[7], "Budi");
    }

    #[test]
    fn thinq_running_transition_initializes_tracker_if_missing() {
        let entity = "Test_Tracker_Init_Cuci";
        STATE_TRANSITIONS
            .lock()
            .unwrap_or_else(|e| e.into_inner())
            .remove(entity);
        clear_customer_info(entity);

        let conn = Connection::open_in_memory().unwrap();
        database::configure_connection(&conn).unwrap();
        database::init_db_on(&conn).unwrap();

        on_thinq_state_change_with_conn(Some(&conn), entity, "Washing", "25:00", false, false);

        let tr = STATE_TRANSITIONS
            .lock()
            .unwrap_or_else(|e| e.into_inner())
            .get(entity)
            .cloned()
            .expect("STATE_TRANSITIONS entry must be created");
        assert!(tr.wa_start_sent);
        assert_eq!(tr.last_state, "Washing");
        assert!(!tr.cycle_completed);

        STATE_TRANSITIONS
            .lock()
            .unwrap_or_else(|e| e.into_inner())
            .remove(entity);
    }

    #[test]
    fn two_notas_same_customer_do_not_block_each_other_for_wa() {
        let _guard = STATE_TEST_LOCK.lock().unwrap_or_else(|e| e.into_inner());
        let conn = Connection::open_in_memory().unwrap();
        database::configure_connection(&conn).unwrap();
        database::init_db_on(&conn).unwrap();

        let now_iso = Local::now().naive_local().format("%Y-%m-%dT%H:%M:%S%.6f").to_string();
        conn.execute(
            "INSERT INTO orders (customer_name, customer_phone, order_date, total_amount, status, user_id, wa_completion_sent) \
             VALUES ('Vavo', '081234567890', ?1, 10000, 'Pending', 1, 1)",
            params![now_iso],
        ).unwrap();
        let nota1 = conn.last_insert_rowid();

        conn.execute(
            "INSERT INTO orders (customer_name, customer_phone, order_date, total_amount, status, user_id, wa_completion_sent) \
             VALUES ('Vavo', '081234567890', ?1, 10000, 'Pending', 1, 0)",
            params![now_iso],
        ).unwrap();
        let nota2 = conn.last_insert_rowid();

        // Even if Nota #1 already received WA recently and is still running on Mesin_Cuci_1...
        database::log_wa_sent_with_conn(&conn, "Test_Dual_1", "complete", "081234567890");
        set_customer_info("Test_Dual_1", Some("Vavo"), Some("081234567890"), Some(nota1));
        set_machine_end_time("Test_Dual_1", Local::now().naive_local() + ChronoDuration::minutes(20));

        // ...Nota #2 on Mesin_Cuci_2 MUST still be recognized as last machine for Nota #2!
        set_customer_info("Test_Dual_2", Some("Vavo"), Some("081234567890"), Some(nota2));
        assert!(
            is_last_machine_for_customer_with_conn(Some(&conn), "Test_Dual_2"),
            "Nota #2 must NOT be blocked by Nota #1 of the same customer"
        );
        assert!(
            get_other_active_machines("Test_Dual_2").is_empty(),
            "other_machines for Nota #2 must be scoped strictly to Nota #2"
        );

        clear_customer_info("Test_Dual_1");
        clear_customer_info("Test_Dual_2");
        MACHINE_STATUS.lock().unwrap_or_else(|e| e.into_inner()).remove("Test_Dual_1");
    }

    #[test]
    fn thinq_completion_auto_releases_customer_and_sets_completed_reason() {
        let _guard = STATE_TEST_LOCK.lock().unwrap_or_else(|e| e.into_inner());
        let conn = Connection::open_in_memory().unwrap();
        database::configure_connection(&conn).unwrap();
        database::init_db_on(&conn).unwrap();
        let eid = "Test_AutoRelease_Washer";

        clear_customer_info(eid);
        set_customer_info(eid, Some("Rina"), Some("081255554444"), None);
        STATE_TRANSITIONS.lock().unwrap_or_else(|e| e.into_inner()).insert(
            eid.to_string(),
            StateTransitionTracker {
                last_state: "Spinning".to_string(),
                wa_start_sent: true,
                wa_completion_sent: true,
                cycle_completed: false,
                saw_running: true,
                wait_prev_cycle_finish_until: None,
                min_active_run_guard_until: None,
            },
        );

        on_thinq_state_change_with_conn(Some(&conn), eid, "Completed", "0:00", true, false);

        assert!(get_customer_info(eid).is_none(), "customer must be auto-released on completion");
        assert_eq!(get_last_release_reason(eid), "completed");
        STATE_TRANSITIONS.lock().unwrap_or_else(|e| e.into_inner()).remove(eid);
    }

    #[test]
    fn tail_spin_guard_ignores_lingering_previous_cycle_for_new_customer() {
        let _guard = STATE_TEST_LOCK.lock().unwrap_or_else(|e| e.into_inner());
        let conn = Connection::open_in_memory().unwrap();
        database::configure_connection(&conn).unwrap();
        database::init_db_on(&conn).unwrap();
        let eid = "Test_TailSpin_Washer";

        clear_customer_info(eid);
        set_customer_info(eid, Some("PelangganBaru"), Some("081266667777"), None);
        STATE_TRANSITIONS.lock().unwrap_or_else(|e| e.into_inner()).insert(
            eid.to_string(),
            StateTransitionTracker {
                last_state: "Idle".to_string(),
                wa_start_sent: false,
                wa_completion_sent: false,
                cycle_completed: false,
                saw_running: false,
                wait_prev_cycle_finish_until: Some(Local::now().naive_local() + ChronoDuration::minutes(5)),
                min_active_run_guard_until: None,
            },
        );

        // Lingering 0:02 tail from previous customer must be ignored!
        on_thinq_state_change_with_conn(Some(&conn), eid, "Spinning", "0:02", false, false);
        assert!(get_customer_info(eid).is_some(), "new customer must stay attached during tail spin");
        assert!(!is_wa_completion_sent(eid), "must NOT send WA to new customer during previous tail spin");

        // When previous cycle finishes (Completed), clear guard without wiping new customer
        on_thinq_state_change_with_conn(Some(&conn), eid, "Completed", "0:00", true, false);
        assert!(get_customer_info(eid).is_some(), "new customer must stay attached when previous tail finishes");
        assert!(!is_wa_completion_sent(eid));

        clear_customer_info(eid);
        STATE_TRANSITIONS.lock().unwrap_or_else(|e| e.into_inner()).remove(eid);
    }

    #[test]
    fn natural_machine_order_and_one_based_reorder_match_v275() {
        let conn = Connection::open_in_memory().unwrap();
        database::configure_connection(&conn).unwrap();
        database::init_db_on(&conn).unwrap();

        for name in ["Mesin Cuci 6", "Mesin Cuci 2", "Mesin Cuci 10", "Mesin Cuci 1"] {
            assert!(database::save_machine_with_conn(&conn, name, "-", "cuci", None));
        }
        let sorted = database::get_all_machines_with_conn(&conn);
        let names: Vec<&str> = sorted.iter().map(|m| m.name.as_str()).collect();
        assert_eq!(names, vec!["Mesin Cuci 1", "Mesin Cuci 2", "Mesin Cuci 6", "Mesin Cuci 10"]);

        // Reorder explicitly: [id_of_10, id_of_6, id_of_2, id_of_1]
        let rev_ids: Vec<i64> = sorted.iter().rev().map(|m| m.id).collect();
        assert!(database::reorder_machines_with_conn(&conn, &rev_ids));
        let reordered = database::get_all_machines_with_conn(&conn);
        assert_eq!(reordered[0].sort_order, 1);
        assert_eq!(reordered[0].name, "Mesin Cuci 10");
        assert_eq!(reordered[3].sort_order, 4);
        assert_eq!(reordered[3].name, "Mesin Cuci 1");

        // Newly added machine after reorder must get max_sort + 1 = 5 (never 0 at top!)
        assert!(database::save_machine_with_conn(&conn, "Mesin Cuci 3", "-", "cuci", None));
        let with_new = database::get_all_machines_with_conn(&conn);
        assert_eq!(with_new.last().unwrap().name, "Mesin Cuci 3");
        assert_eq!(with_new.last().unwrap().sort_order, 5);
    }

    #[test]
    fn tuya_switch_off_requires_three_distinct_samples_and_respects_grace_and_reset() {
        let mut last_seq = 0u64;
        let mut streak = 0u8;

        // During Cloud/LAN startup grace period -> must ignore false readings
        assert_eq!(
            evaluate_tuya_switch_off_sample(true, true, false, true, 10, &mut last_seq, &mut streak),
            TuyaOffDecision::GraceIgnored
        );
        assert_eq!(streak, 0);

        // First stale/glitched OFF poll outside grace (seq 11) -> confirming (1/3), NOT confirmed OFF!
        assert_eq!(
            evaluate_tuya_switch_off_sample(false, true, false, true, 11, &mut last_seq, &mut streak),
            TuyaOffDecision::Confirming(1)
        );
        // Re-reading the SAME cached sequence 11 again MUST NOT double-count!
        assert_eq!(
            evaluate_tuya_switch_off_sample(false, true, false, true, 11, &mut last_seq, &mut streak),
            TuyaOffDecision::Confirming(1)
        );

        // If device recovers to ON (seq 12), streak MUST reset cleanly
        assert_eq!(
            evaluate_tuya_switch_off_sample(false, true, true, true, 12, &mut last_seq, &mut streak),
            TuyaOffDecision::Reset
        );
        assert_eq!(streak, 0);

        // Brief offline poll (!status_ok_online) preserves streak without prematurely stopping dryer
        assert_eq!(
            evaluate_tuya_switch_off_sample(false, true, false, true, 13, &mut last_seq, &mut streak),
            TuyaOffDecision::Confirming(1)
        );
        assert_eq!(
            evaluate_tuya_switch_off_sample(false, false, false, true, 14, &mut last_seq, &mut streak),
            TuyaOffDecision::Confirming(1)
        );

        // Genuine physical OFF across 2 more distinct polls -> ConfirmedOff at sample 3!
        assert_eq!(
            evaluate_tuya_switch_off_sample(false, true, false, true, 15, &mut last_seq, &mut streak),
            TuyaOffDecision::Confirming(2)
        );
        assert_eq!(
            evaluate_tuya_switch_off_sample(false, true, false, true, 16, &mut last_seq, &mut streak),
            TuyaOffDecision::ConfirmedOff
        );
    }

    #[test]
    fn active_session_conflict_idempotent_retry_vs_409() {
        let eid = "UnitTest_Conflict_Lock_Washer_1";
        clear_customer_info(eid);
        MACHINE_STATUS
            .lock()
            .unwrap_or_else(|e| e.into_inner())
            .remove(eid);
        STARTED_SESSION_META
            .lock()
            .unwrap_or_else(|e| e.into_inner())
            .remove(eid);

        // 1. Ready machine -> no conflict
        assert!(check_active_session_conflict(eid, Some(701), Some("Andi")).is_none());

        // 2. Occupied by Andi (order_id=701)
        set_machine_end_time(eid, Local::now().naive_local() + ChronoDuration::minutes(5));
        set_customer_info(eid, Some("Andi"), Some("+628111"), Some(701));
        STARTED_SESSION_META
            .lock()
            .unwrap_or_else(|e| e.into_inner())
            .insert(eid.to_string(), (Some(701), Some("Andi".to_string()), std::time::Instant::now()));

        // Same order_id retry -> idempotent 200 (also via start_machine_monitoring entrypoint)
        assert_eq!(
            check_active_session_conflict(eid, Some(701), Some("Andi")),
            Some(("already_started".to_string(), 200))
        );
        let (retry_msg, retry_code) = start_machine_monitoring(
            eid,
            Some("Andi"),
            Some("+628111"),
            "customer",
            300,
            Some(701),
        );
        assert_eq!((retry_msg.as_str(), retry_code), ("already_started", 200));

        // Same name without order_id within 20s -> idempotent 200
        assert_eq!(
            check_active_session_conflict(eid, None, Some("andi")),
            Some(("already_started".to_string(), 200))
        );

        // Different customer / order_id -> 409 Conflict!
        let conflict = start_machine_monitoring(
            eid,
            Some("Budi"),
            Some("+628222"),
            "customer",
            300,
            Some(702),
        );
        assert_eq!(conflict.1, 409);
        assert!(conflict.0.contains("Andi"));
        assert_eq!(get_customer_info(eid).and_then(|c| c.order_id), Some(701));

        // Cleanup
        clear_customer_info(eid);
        MACHINE_STATUS
            .lock()
            .unwrap_or_else(|e| e.into_inner())
            .remove(eid);
        STARTED_SESSION_META
            .lock()
            .unwrap_or_else(|e| e.into_inner())
            .remove(eid);
    }

    #[test]
    fn finished_dryer_never_resurrects_old_customer_when_next_customer_starts() {
        let _guard = STATE_TEST_LOCK.lock().unwrap_or_else(|e| e.into_inner());
        let eid2 = "UnitTest_Dryer_BudiYanto_2";
        let eid1 = "UnitTest_Dryer_BudiYanto_1";

        release_machine_with_reason(eid2, "stopped");
        release_machine_with_reason(eid1, "stopped");

        // 1. Budi occupies Pengering 2
        set_machine_end_time(eid2, Local::now().naive_local() + ChronoDuration::minutes(45));
        set_customer_info(eid2, Some("Budi"), Some("+6281110001"), Some(801));

        // 2. Budi finishes -> customer & status must be immediately cleared
        let (_msg, code) = finish_and_notify(eid2, false, None, None);
        assert_eq!(code, 200);
        assert!(get_customer_info(eid2).is_none());
        assert_eq!(get_machine_status(eid2), "ready");
        assert_eq!(get_last_release_reason(eid2), "completed");

        // 3. Yanto starts Pengering 1 -> Pengering 2 remains empty, Pengering 1 has Yanto
        let (_m1, c1) = start_machine_monitoring(
            eid1,
            Some("Yanto"),
            Some("+6282220002"),
            "customer",
            2700,
            Some(802),
        );
        assert_eq!(c1, 200);
        assert_eq!(
            get_customer_info(eid1).and_then(|c| c.name),
            Some("Yanto".to_string())
        );
        assert!(get_customer_info(eid2).is_none());

        // 4. Yanto starts Pengering 2 -> Pengering 2 gets Yanto cleanly (no 409, no Budi)
        let (_m2, c2) = start_machine_monitoring(
            eid2,
            Some("Yanto"),
            Some("+6282220002"),
            "customer",
            2700,
            Some(803),
        );
        assert_eq!(c2, 200);
        assert_eq!(
            get_customer_info(eid2).and_then(|c| c.name),
            Some("Yanto".to_string())
        );

        // Cleanup
        release_machine_with_reason(eid1, "stopped");
        release_machine_with_reason(eid2, "stopped");
    }

    #[test]
    fn offline_washer_uses_configured_duration_instead_of_5m_booking() {
        let _guard = STATE_TEST_LOCK.lock().unwrap_or_else(|e| e.into_inner());
        let eid = "UnitTest_Offline_Washer_Dur0";
        release_machine_with_reason(eid, "stopped");

        // Passing 0s (or <=300s) on an offline/manual/undiscovered washer must NOT collapse into 5m booking
        let (_msg, code) = start_machine_monitoring(
            eid,
            Some("Ani"),
            Some("+6281110009"),
            "customer",
            0,
            Some(901),
        );
        assert_eq!(code, 200);
        let rem = get_remaining_seconds(eid);
        assert!(rem >= 14 * 60, "expected full washer duration (>=14m), got {rem}s");
        assert!(has_saw_running(eid), "offline/manual washer must start as running");

        // Calling expire_booking while saw_running=true must NOT set booking_expired
        expire_booking(eid);
        assert_ne!(get_last_release_reason(eid), "booking_expired");

        release_machine_with_reason(eid, "stopped");
    }

    #[test]
    fn replace_customer_preserves_previous_customer_when_tuya_start_fails() {
        let _guard = STATE_TEST_LOCK.lock().unwrap_or_else(|e| e.into_inner());
        let eid = "UnitTest_Replace_Tuya_Rollback_Dryer";
        release_machine_with_reason(eid, "stopped");

        set_customer_info(eid, Some("Budi"), Some("+6281110001"), Some(701));
        set_machine_end_time(eid, Local::now().naive_local() + ChronoDuration::minutes(30));

        let (msg, code) = replace_customer_core(
            eid,
            "Siti",
            Some("+6282220002"),
            true,
            None,
            Some("+6281110001"),
            Some(702),
            Some(2700),
            false,
            true,
            |_, _| tuya_manager::TuyaActionResult {
                success: false,
                mode: None,
                error: Some("Timeout menunggu respon Tuya Cloud".to_string()),
            },
        );
        assert_eq!(code, 502, "expected 502 when Tuya start fails: {msg}");
        let after = get_customer_info(eid).unwrap();
        assert_eq!(after.name.as_deref(), Some("Budi"), "previous customer must remain untouched");
        assert_eq!(after.order_id, Some(701));
        assert_eq!(get_starting_session(eid), None, "starting guard must release on error");

        // When Tuya succeeds, starter is called exactly once and new customer takes over.
        let calls = std::sync::atomic::AtomicUsize::new(0);
        let (_ok_msg, ok_code) = replace_customer_core(
            eid,
            "Siti",
            Some("+6282220002"),
            false,
            None,
            Some("+6281110001"),
            Some(702),
            Some(2700),
            false,
            true,
            |_, _| {
                calls.fetch_add(1, std::sync::atomic::Ordering::SeqCst);
                tuya_manager::TuyaActionResult {
                    success: true,
                    mode: Some("local_lan".to_string()),
                    error: None,
                }
            },
        );
        assert_eq!(ok_code, 200);
        assert_eq!(calls.load(std::sync::atomic::Ordering::SeqCst), 1);
        let replaced = get_customer_info(eid).unwrap();
        assert_eq!(replaced.name.as_deref(), Some("Siti"));
        assert_eq!(replaced.order_id, Some(702));
        assert!(is_machine_occupied(eid), "active dryer must report occupied");

        release_machine_with_reason(eid, "stopped");
        assert!(!is_machine_occupied(eid), "released dryer must report unoccupied");

        {
            let _in_flight = StartingSessionGuard::enter(eid, Some(703), Some("Dina"));
            assert!(is_machine_occupied(eid), "in-flight starting dryer must report occupied");
            assert_eq!(
                get_starting_session(eid),
                Some((Some(703), Some("Dina".to_string())))
            );
        }
        assert!(!is_machine_occupied(eid), "dropping guard must release occupied state");
    }

    #[test]
    fn offline_started_washer_does_not_prematurely_complete_when_thinq_reconnects_idle() {
        let _guard = STATE_TEST_LOCK.lock().unwrap_or_else(|e| e.into_inner());
        let conn = rusqlite::Connection::open_in_memory().unwrap();
        database::init_db_on(&conn).unwrap();

        let eid = "UnitTest_Offline_Washer_Reconnect_Guard";
        release_machine_with_reason(eid, "stopped");

        // Simulate washer started while offline: 40m backup timer, Running (Offline), saw_running=true
        set_customer_info(eid, Some("Siti"), Some("+628123456789"), Some(911));
        set_machine_end_time(eid, Local::now().naive_local() + ChronoDuration::minutes(38));
        {
            let mut tr_guard = STATE_TRANSITIONS.lock().unwrap_or_else(|e| e.into_inner());
            tr_guard.insert(
                eid.to_string(),
                StateTransitionTracker {
                    last_state: "Running (Offline)".to_string(),
                    wa_start_sent: true,
                    wa_completion_sent: false,
                    cycle_completed: false,
                    saw_running: true,
                    wait_prev_cycle_finish_until: None,
                    min_active_run_guard_until: None,
                },
            );
        }

        // 1. Internet reconnects 2 minutes later while physical washer is still Idle/Standby -> MUST NOT complete!
        on_thinq_state_change_with_conn(Some(&conn), eid, "Idle", "--:--", false, false);
        assert!(
            get_customer_info(eid).is_some(),
            "offline-started washer must stay active when ThinQ reconnects with Idle (>15m left)"
        );
        assert!(!is_wa_completion_sent(eid));

        // 2. Physical washer starts running ("Washing") -> transitions seamlessly to live ThinQ tracking
        on_thinq_state_change_with_conn(Some(&conn), eid, "Washing", "0:32", false, false);
        {
            let tr_guard = STATE_TRANSITIONS.lock().unwrap_or_else(|e| e.into_inner());
            assert_eq!(tr_guard.get(eid).unwrap().last_state, "Washing");
        }

        // 3. Explicit cycle completion ("Completed", is_completed=true) -> finalizes cleanly
        on_thinq_state_change_with_conn(Some(&conn), eid, "Completed", "--:--", true, false);
        assert!(get_customer_info(eid).is_none());
        assert_eq!(get_machine_status(eid), "ready");

        release_machine_with_reason(eid, "stopped");
    }

    #[test]
    fn offline_reconnect_guard_protects_at_10m_and_tail_spin_guard_persists_past_deadline() {
        let _guard = STATE_TEST_LOCK.lock().unwrap_or_else(|e| e.into_inner());
        let conn = rusqlite::Connection::open_in_memory().unwrap();
        database::init_db_on(&conn).unwrap();

        // A. Offline reconnect guard now protects down to >3m (e.g. 10m remaining)
        let eid = "UnitTest_Offline_Guard_10m";
        release_machine_with_reason(eid, "stopped");
        set_customer_info(eid, Some("Rina"), Some("+628111000222"), Some(920));
        set_machine_end_time(eid, Local::now().naive_local() + ChronoDuration::minutes(10));
        {
            let mut tr_guard = STATE_TRANSITIONS.lock().unwrap_or_else(|e| e.into_inner());
            tr_guard.insert(
                eid.to_string(),
                StateTransitionTracker {
                    last_state: "Running (Offline)".to_string(),
                    wa_start_sent: true,
                    wa_completion_sent: false,
                    cycle_completed: false,
                    saw_running: true,
                    wait_prev_cycle_finish_until: None,
                    min_active_run_guard_until: None,
                },
            );
        }
        on_thinq_state_change_with_conn(Some(&conn), eid, "Idle", "--:--", false, false);
        assert!(
            get_customer_info(eid).is_some(),
            "offline-started washer with 10m left must NOT complete prematurely on Idle reconnect"
        );
        assert!(!is_wa_completion_sent(eid));
        release_machine_with_reason(eid, "stopped");

        // B. Tail-spin guard past its 5m deadline while lingering <=5m spin is STILL reported
        let eid2 = "UnitTest_TailSpin_PastDeadline";
        release_machine_with_reason(eid2, "stopped");
        set_customer_info(eid2, Some("Tono"), Some("+628111000333"), Some(921));
        set_machine_end_time(eid2, Local::now().naive_local() + ChronoDuration::minutes(5));
        {
            let mut tr_guard = STATE_TRANSITIONS.lock().unwrap_or_else(|e| e.into_inner());
            tr_guard.insert(
                eid2.to_string(),
                StateTransitionTracker {
                    last_state: "Idle".to_string(),
                    wa_start_sent: false,
                    wa_completion_sent: false,
                    cycle_completed: false,
                    saw_running: false,
                    // Deadline already expired 30s ago!
                    wait_prev_cycle_finish_until: Some(
                        Local::now().naive_local() - ChronoDuration::seconds(30),
                    ),
                    min_active_run_guard_until: None,
                },
            );
        }
        // Still spinning at 0:02 from old customer -> MUST continue ignoring, NOT trigger WA or saw_running!
        on_thinq_state_change_with_conn(Some(&conn), eid2, "Spinning", "0:02", false, false);
        assert!(!has_saw_running(eid2));
        assert!(!is_wa_completion_sent(eid2));
        assert!(get_customer_info(eid2).is_some());

        // Old spin finally hits Completed -> clears guard cleanly without releasing Tono!
        on_thinq_state_change_with_conn(Some(&conn), eid2, "Completed", "0:00", true, false);
        assert!(get_customer_info(eid2).is_some());
        assert!(!is_wa_completion_sent(eid2));

        // Tono starts real wash (Detecting / Washing 0:38) -> now saw_running flips true!
        on_thinq_state_change_with_conn(Some(&conn), eid2, "Washing", "0:38", false, false);
        assert!(has_saw_running(eid2));
        assert!(is_machine_actively_running(eid2));

        // C. Rollback early WA flag restores retry ability while session is still active
        {
            let mut tr_guard = STATE_TRANSITIONS.lock().unwrap_or_else(|e| e.into_inner());
            tr_guard.get_mut(eid2).unwrap().wa_completion_sent = true;
        }
        assert!(is_wa_completion_sent(eid2));
        rollback_early_wa_flag_if_still_active(eid2, Some(921));
        assert!(!is_wa_completion_sent(eid2));

        release_machine_with_reason(eid2, "stopped");
    }

    #[test]
    fn spam_replace_customer_is_atomic_blocks_rapid_duplicate_and_shields_already_running_cloud_lag() {
        let _guard = STATE_TEST_LOCK.lock().unwrap_or_else(|e| e.into_inner());
        let root = std::env::temp_dir().join(format!(
            "smartlaundry_spam_replace_{}",
            uuid::Uuid::new_v4()
        ));
        std::fs::create_dir_all(root.join("SmartLaundry")).unwrap();
        let prev_appdata = std::env::var_os("APPDATA");
        std::env::set_var("APPDATA", &root);
        crate::backend::config::load_config();
        let _ = database::init_db();

        let eid = "UnitTest_Spam_Washer_1";
        if let Ok(conn) = database::get_db_connection() {
            database::sync_thinq_machines_with_conn(
                &conn,
                &[("lg-ut-spam-1", "UnitTest Spam Washer 1", "DEVICE_WASHER")],
            );
        }
        lg_manager::reload_devices_from_db();
        release_machine_with_reason(eid, "stopped");

        // 1. Machine is ALREADY physically running (0:38) before kasir books Budi!
        sse_manager::set_latest_state(eid, "UnitTest_Spam_Washer_1|Running|Washing|0:38|-|-|0|-");
        let (_, start_code) = start_machine_monitoring(
            eid,
            Some("Budi"),
            Some("+628111000101"),
            "kasir",
            300,
            Some(801),
        );
        assert_eq!(start_code, 200);
        assert!(has_saw_running(eid), "already-running washer must immediately adopt saw_running");
        assert!(
            get_remaining_seconds(eid) > 30 * 60,
            "already-running washer must get full backup duration, not 5m booking"
        );
        assert!(
            sse_manager::get_latest_state(eid)
                .unwrap_or_default()
                .contains("|Running|Washing|0:38|-|-|0|Budi"),
            "SSE must preserve live Washing 0:38 with Budi"
        );

        // 2. Spam rapid replacements (Budi -> Yanto -> Siti -> Eko) while a concurrent reader
        //    hammers GET state -> MUST NEVER observe an empty customer=None or status=ready gap!
        let stop_reader = Arc::new(AtomicBool::new(false));
        let saw_empty_gap = Arc::new(AtomicBool::new(false));
        let reader_stop = Arc::clone(&stop_reader);
        let reader_gap = Arc::clone(&saw_empty_gap);
        let reader_eid = eid.to_string();
        let reader_handle = std::thread::spawn(move || {
            while !reader_stop.load(Ordering::SeqCst) {
                let st = get_machine_status(&reader_eid);
                let cust = get_customer_info(&reader_eid)
                    .and_then(|c| c.name)
                    .unwrap_or_default();
                let sse = sse_manager::get_latest_state(&reader_eid).unwrap_or_default();
                if st == "ready" || cust.trim().is_empty() || sse.ends_with("|-") {
                    reader_gap.store(true, Ordering::SeqCst);
                }
                std::thread::yield_now();
            }
        });

        let dummy_tuya = |_: &str, _: Option<i64>| tuya_manager::TuyaActionResult {
            success: true,
            mode: None,
            error: None,
        };
        for (name, phone, oid) in [
            ("Yanto", "+628111000102", 802i64),
            ("Siti", "+628111000103", 803i64),
            ("Eko", "+628111000104", 804i64),
        ] {
            let (msg, code) = replace_customer_core(
                eid,
                name,
                Some(phone),
                false,
                None,
                None,
                Some(oid),
                Some(300),
                false,
                false,
                dummy_tuya,
            );
            assert_eq!(code, 200, "replace to {name} must succeed: {msg}");
        }
        stop_reader.store(true, Ordering::SeqCst);
        let _ = reader_handle.join();
        assert!(
            !saw_empty_gap.load(Ordering::SeqCst),
            "atomic in-place replace MUST NEVER expose an empty Ready/Idle/customer=None gap!"
        );
        assert_eq!(get_customer_info(eid).unwrap().name.as_deref(), Some("Eko"));
        assert_eq!(get_customer_info(eid).unwrap().order_id, Some(804));

        // 3. Rapid duplicate spam replace (<5s) for identical Eko (804) -> MUST return 409!
        let (_dup_msg, dup_code) = replace_customer_core(
            eid,
            "Eko",
            Some("+628111000104"),
            false,
            None,
            None,
            Some(804),
            Some(300),
            false,
            false,
            dummy_tuya,
        );
        assert_eq!(dup_code, 409, "rapid duplicate replace (<5s) must be rejected with 409");

        // 4. Stale cloud-lag shield: ThinQ drops to Idle within 45s of replacing an already-running
        //    washer -> MUST gracefully demote Eko to 5m BOOKING (NOT auto-release / NOT WA)!
        on_thinq_state_change(eid, "Idle", "--:--", false);
        assert_eq!(
            get_customer_info(eid).and_then(|c| c.name).as_deref(),
            Some("Eko"),
            "Eko must NOT bounce (mental) on early Idle within 45s cloud-lag shield"
        );
        assert!(!has_saw_running(eid), "shield must demote Eko cleanly to unstarted 5m booking");
        assert!(!is_wa_completion_sent(eid), "shield must NOT send false completion WA");
        let sse_booking = sse_manager::get_latest_state(eid).unwrap_or_default();
        assert!(
            sse_booking.contains("|Ready|Idle|") && sse_booking.ends_with("|Eko"),
            "shield must broadcast Ready|Idle booking SSE for Eko, got: {sse_booking}"
        );

        release_machine_with_reason(eid, "stopped");
        if let Some(v) = prev_appdata {
            std::env::set_var("APPDATA", v);
        } else {
            std::env::remove_var("APPDATA");
        }
        crate::backend::config::load_config();
        let _ = std::fs::remove_dir_all(&root);
    }

    #[test]
    fn test_order_matching_phone_anti_collision_and_explicit_order_isolation() {
        let conn = Connection::open_in_memory().unwrap();
        database::init_db_on(&conn).unwrap();

        conn.execute(
            "INSERT INTO transactions (nama, harga, type, machine_type, created_at) VALUES ('Paket Cuci Kering', 15000, 0, 'paket_cuci_kering', '2026-12-16 09:00:00')",
            [],
        )
        .unwrap();
        let paket_id = conn.last_insert_rowid();

        let now_iso = Local::now().naive_local().format("%Y-%m-%dT%H:%M:%S%.6f").to_string();
        // Two different people both named "Budi" with distinct phones
        let budi1 = database::create_order_with_conn(
            &conn,
            &database::CreateOrderInput {
                customer_name: "Budi".into(),
                customer_phone: Some("081200000001".into()),
                items: vec![database::OrderItemInput { item_id: paket_id, quantity: 1.0, note: None }],
                order_date: Some(now_iso.clone()),
                ..Default::default()
            },
        )
        .unwrap();
        let budi2 = database::create_order_with_conn(
            &conn,
            &database::CreateOrderInput {
                customer_name: "Budi".into(),
                customer_phone: Some("081200000002".into()),
                items: vec![database::OrderItemInput { item_id: paket_id, quantity: 1.0, note: None }],
                order_date: Some(now_iso),
                ..Default::default()
            },
        )
        .unwrap();

        // Phone anti-collision: querying Budi #3's distinct phone must NOT match Budi #1 or #2 by name!
        assert_eq!(
            get_active_order_for_customer_with_conn(&conn, Some("081299999999"), Some("Budi")),
            None
        );
        assert_eq!(
            get_active_order_for_customer_with_conn(&conn, Some("081200000001"), Some("Budi")),
            Some(budi1.id)
        );

        // Explicit order_id with status='finished' still detects pending dryer slot!
        conn.execute("UPDATE orders SET status = 'finished' WHERE id = ?1", params![budi1.id]).unwrap();
        conn.execute(
            "INSERT INTO machine_usage_history (machine_id, machine_name, order_id, customer_name, status, started_at, created_at) VALUES (0, 'Mesin Cuci 1', ?1, 'Budi', 'Success', '2026-12-16 10:00:00', '2026-12-16 10:00:00')",
            params![budi1.id],
        )
        .unwrap();
        assert!(
            has_pending_items_in_orders_with_conn(&conn, Some("081200000001"), Some("Budi"), Some(budi1.id)),
            "finished order with pending dryer must still report pending items"
        );

        // Explicit completed order_id must NOT bleed into budi2's pending order!
        conn.execute("UPDATE orders SET status = 'completed' WHERE id = ?1", params![budi1.id]).unwrap();
        assert!(
            !has_pending_items_in_orders_with_conn(&conn, Some("081200000001"), Some("Budi"), Some(budi1.id)),
            "completed explicit order_id must never fall through to scan other orders"
        );
        assert!(has_pending_items_in_orders_with_conn(&conn, Some("081200000002"), Some("Budi"), Some(budi2.id)));
    }

    #[test]
    fn swapped_machine_names_never_hijack_via_stale_url() {
        // Real-world swap scenario:
        // Row 1 (sort_order=1): renamed to "Mesin Cuci 2", still carries stale url="Mesin_Cuci_1"
        // Row 2 (sort_order=2): renamed to "Mesin Cuci 1", still carries stale url="Mesin_Cuci_2"
        let rows = vec![
            database::MachineRecord {
                id: 1,
                name: "Mesin Cuci 2".into(),
                url: "Mesin_Cuci_1".into(),
                key: "cuci".into(),
                machine_type: "cuci".into(),
                sort_order: 1,
                provider: "lg_thinq".into(),
                external_id: Some("lg-dev-A".into()),
                is_active: true,
                created_at: None,
            },
            database::MachineRecord {
                id: 2,
                name: "Mesin Cuci 1".into(),
                url: "Mesin_Cuci_2".into(),
                key: "cuci".into(),
                machine_type: "cuci".into(),
                sort_order: 2,
                provider: "lg_thinq".into(),
                external_id: Some("lg-dev-B".into()),
                is_active: true,
                created_at: None,
            },
        ];

        // Selecting "Mesin Cuci 1" MUST resolve to "Mesin_Cuci_1" (Row 2), NEVER hijacked by Row 1's stale url!
        assert_eq!(
            resolve_entity_from_records("Mesin Cuci 1", &rows),
            Some("Mesin_Cuci_1".into())
        );
        assert_eq!(
            resolve_entity_from_records("Mesin_Cuci_1", &rows),
            Some("Mesin_Cuci_1".into())
        );
        assert_eq!(
            resolve_entity_from_records("Mesin Cuci 2", &rows),
            Some("Mesin_Cuci_2".into())
        );
        // External IDs resolve strictly to their own display sensor key
        assert_eq!(
            resolve_entity_from_records("lg-dev-A", &rows),
            Some("Mesin_Cuci_2".into())
        );
        assert_eq!(
            resolve_entity_from_records("lg-dev-B", &rows),
            Some("Mesin_Cuci_1".into())
        );
    }
}
