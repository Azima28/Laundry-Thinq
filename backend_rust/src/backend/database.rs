use super::config::{db_path, decrypt_str, encrypt_str, SECRET_KEY};
use super::debug_manager;
use base64::{
    engine::general_purpose::{URL_SAFE, URL_SAFE_NO_PAD},
    Engine as _,
};
use chrono::{Duration as ChronoDuration, Local, NaiveDateTime};
use hmac::{Hmac, Mac};
use pbkdf2::pbkdf2_hmac;
use rand::RngCore;
use rusqlite::{
    params, params_from_iter,
    types::{Value as SqlValue, ValueRef},
    Connection, OptionalExtension, Row,
};
use serde::{Deserialize, Serialize};
use sha2::Sha256;
use std::collections::HashMap;
use std::time::Duration;

type HmacSha256 = Hmac<Sha256>;

const PBKDF2_ITERATIONS: u32 = 100_000;
const DATETIME_FMT: &str = "%Y-%m-%d %H:%M:%S";

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
pub struct UsageLog {
    pub id: i64,
    pub entity_id: String,
    pub short_name: String,
    pub action: String,
    pub source: String,
    pub timestamp: String,
}

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
pub struct MachineLog {
    pub id: i64,
    pub machine: String,
    pub completed_at: String,
    pub created_at: String,
}

#[derive(Debug, Clone, Default, Serialize, Deserialize, PartialEq, Eq)]
pub struct MachineLogStats {
    pub today: i64,
    pub week: i64,
    pub month: i64,
    pub by_machine: HashMap<String, i64>,
}

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
pub struct ActiveTimer {
    pub entity_id: String,
    pub end_time: String,
    pub started_at: String,
    pub last_saved_time: Option<String>,
    pub last_remain_seconds: Option<i64>,
    pub source: String,
    pub duration_minutes: i64,
    pub customer_name: Option<String>,
    pub customer_phone: Option<String>,
    pub is_running: i64,
    pub run_state: String,
    pub wa_start_sent: i64,
    pub wa_completion_sent: i64,
    pub order_id: Option<i64>,
}

#[derive(Debug, Clone)]
pub struct SaveActiveTimerParams {
    pub entity_id: String,
    pub end_time: String,
    pub source: String,
    pub duration_minutes: i64,
    pub customer_name: Option<String>,
    pub customer_phone: Option<String>,
    pub last_remain_seconds: Option<i64>,
    pub is_running: bool,
    pub run_state: String,
    pub wa_start_sent: bool,
    pub wa_completion_sent: bool,
    pub started_at: Option<String>,
    pub order_id: Option<i64>,
}

impl Default for SaveActiveTimerParams {
    fn default() -> Self {
        Self {
            entity_id: String::new(),
            end_time: String::new(),
            source: "customer".to_string(),
            duration_minutes: 5,
            customer_name: None,
            customer_phone: None,
            last_remain_seconds: None,
            is_running: false,
            run_state: "Idle".to_string(),
            wa_start_sent: false,
            wa_completion_sent: false,
            started_at: None,
            order_id: None,
        }
    }
}

#[derive(Debug, Clone, Default)]
pub struct TimerCheckpointUpdate {
    pub remain_seconds: i64,
    pub run_state: Option<String>,
    pub is_running: Option<bool>,
    pub wa_start_sent: Option<bool>,
    pub wa_completion_sent: Option<bool>,
    pub end_time: Option<String>,
}

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
pub struct WaOutboxItem {
    pub id: i64,
    pub phone: String,
    pub message: String,
    pub status: String,
    pub retry_count: i64,
    pub created_at: String,
    pub sent_at: Option<String>,
    #[serde(default)]
    pub machine: Option<String>,
    #[serde(default)]
    pub event_type: Option<String>,
    #[serde(default)]
    pub order_id: Option<i64>,
}

fn default_machine_active() -> bool {
    true
}

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
pub struct MachineRecord {
    pub id: i64,
    pub name: String,
    pub url: String,
    pub key: String,
    pub machine_type: String,
    pub sort_order: i64,
    pub created_at: Option<String>,
    #[serde(default)]
    pub external_id: Option<String>,
    #[serde(default)]
    pub provider: String,
    #[serde(default = "default_machine_active")]
    pub is_active: bool,
}

/// Resolves canonical laundry machine type (`"cuci"` or `"pengering"`),
/// prioritizing the official cloud `deviceType` over display-name keywords.
pub fn classify_lg_device_type(device_type: &str, name: &str) -> &'static str {
    let dt = device_type.trim().to_lowercase();
    if dt.contains("dryer") || dt.contains("pengering") {
        return "pengering";
    }
    if dt.contains("washer") || dt.contains("cuci") {
        return "cuci";
    }
    if crate::app::utils::contains_dryer_keyword(name) {
        "pengering"
    } else {
        "cuci"
    }
}

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
pub struct AuthTokenClaims {
    pub user_id: i64,
    pub username: String,
    pub role: String,
}

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
pub struct LoginUser {
    pub id: i64,
    pub username: String,
    pub role: String,
    pub is_active: bool,
    pub token: String,
}

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
pub struct UserAccount {
    pub id: i64,
    pub username: String,
    pub role: String,
    pub is_active: bool,
}

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
pub struct ActiveUser {
    pub id: i64,
    pub username: String,
    pub role: String,
    pub is_active: i64,
    pub created_at: String,
}

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
pub struct AdminUser {
    pub id: i64,
    pub username: String,
    pub role: String,
}

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
pub struct CouponTransferResult {
    pub from_id: i64,
    pub to_id: i64,
    pub from_name: String,
    pub to_name: String,
    pub amount: i64,
    pub from_remaining: i64,
    pub to_new_balance: i64,
    pub authorized_by: String,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct OrderItemInput {
    pub item_id: i64,
    pub quantity: f64,
    pub note: Option<String>,
}

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq)]
pub struct ValidatedOrderItem {
    pub item_id: i64,
    pub item_name: String,
    pub quantity: i64,
    pub weight: Option<f64>,
    pub price: i64,
    pub unit_price: i64,
    pub note: String,
    pub duration_days: i64,
    pub machine_type: Option<String>,
}

#[derive(Debug, Clone, Default, Serialize, Deserialize, PartialEq)]
pub struct OrderCalculation {
    pub total_amount: i64,
    pub items: Vec<ValidatedOrderItem>,
}

#[derive(Debug, Clone)]
pub struct CreateOrderInput {
    pub customer_name: String,
    pub customer_phone: Option<String>,
    pub items: Vec<OrderItemInput>,
    pub user_id: i64,
    pub payment_method: String,
    pub paid_amount: Option<i64>,
    pub is_paid: Option<bool>,
    pub assigned_machine_id: Option<i64>,
    pub order_date: Option<String>,
    pub cash_received: i64,
    pub change_amount: i64,
    pub customer_id: Option<i64>,
    pub client_order_id: Option<String>,
    pub qris_id: Option<String>,
}

impl Default for CreateOrderInput {
    fn default() -> Self {
        Self {
            customer_name: String::new(),
            customer_phone: None,
            items: Vec::new(),
            user_id: 1,
            payment_method: "Tunai / Cash".to_string(),
            paid_amount: None,
            is_paid: None,
            assigned_machine_id: None,
            order_date: None,
            cash_received: 0,
            change_amount: 0,
            customer_id: None,
            client_order_id: None,
            qris_id: None,
        }
    }
}

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq)]
pub struct CreatedOrder {
    pub id: i64,
    pub customer_id: Option<i64>,
    pub customer_name: String,
    pub customer_phone: String,
    pub order_date: String,
    pub total_amount: i64,
    pub status: String,
    pub user_id: i64,
    pub is_paid: bool,
    pub paid_amount: i64,
    pub payment_method: String,
    pub payment_timestamp: Option<String>,
    pub assigned_machine_id: Option<i64>,
    pub cash_received: i64,
    pub change_amount: i64,
    pub items: Vec<ValidatedOrderItem>,
}

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
pub struct OrderPaymentUpdate {
    pub id: i64,
    pub paid_amount: i64,
    pub is_paid: bool,
    pub payment_method: String,
    pub payment_timestamp: String,
    pub cash_received: i64,
    pub change_amount: i64,
}

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
pub struct ExpenseRecord {
    pub id: i64,
    pub name: String,
    pub amount: i64,
    pub date: String,
    pub created_at: String,
}

#[derive(Debug, Clone, Default, Serialize, Deserialize, PartialEq, Eq)]
pub struct LedgerSummary {
    pub total_orders_count: i64,
    pub total_order_amount: i64,
    pub total_paid_amount: i64,
    pub total_income_cash: i64,
    pub total_income_qris: i64,
    pub total_piutang: i64,
    pub total_expenses: i64,
    pub net_profit: i64,
}

/// Encrypts a string using XOR (`AzimaSecretKey2026`) + Base64, leaving empty/whitespace strings as-is.
pub fn encrypt_val(val: &str) -> String {
    if val.trim().is_empty() {
        return val.to_string();
    }
    encrypt_str(val)
}

/// Decrypts a Base64+XOR string, gracefully returning the input unchanged if plaintext or invalid.
pub fn decrypt_val(val: &str) -> String {
    if val.trim().is_empty() {
        return val.to_string();
    }
    decrypt_str(val)
}

/// Encrypts an optional database field, preserving `None` as SQL `NULL`.
pub fn encrypt_opt(val: Option<&str>) -> Option<String> {
    val.map(encrypt_val)
}

/// Decrypts an optional database field, preserving `None`.
pub fn decrypt_opt(val: Option<String>) -> Option<String> {
    val.map(|s| decrypt_val(&s))
}

fn now_datetime_str() -> String {
    Local::now().format(DATETIME_FMT).to_string()
}

fn now_iso_str() -> String {
    Local::now()
        .naive_local()
        .format("%Y-%m-%dT%H:%M:%S%.6f")
        .to_string()
}

/// Applies `foreign_keys = OFF`, WAL mode, NORMAL synchronous durability, and a 30s busy timeout.
pub fn configure_connection(conn: &Connection) -> Result<(), rusqlite::Error> {
    conn.busy_timeout(Duration::from_secs(30))?;
    let _ = conn.execute_batch(
        "PRAGMA foreign_keys = OFF;
         PRAGMA busy_timeout = 30000;
         PRAGMA journal_mode = WAL;
         PRAGMA synchronous = NORMAL;",
    );
    Ok(())
}

/// Returns `true` if the SQLite `machines` table defines `column_name`.
pub fn machines_has_column(conn: &Connection, column_name: &str) -> bool {
    let Ok(mut stmt) = conn.prepare("PRAGMA table_info(machines)") else {
        return false;
    };
    let Ok(rows) = stmt.query_map([], |r| r.get::<_, String>(1)) else {
        return false;
    };
    let found = rows.flatten().any(|col| col == column_name);
    found
}

/// Safely parses a SQLite `order_items.quantity` cell across `Integer`, `Real` (`ceil >= 1`), and `Text`.
pub fn parse_order_item_quantity_ref(val: ValueRef<'_>, default_if_null: i64) -> i64 {
    match val {
        ValueRef::Null => default_if_null,
        ValueRef::Integer(i) => i,
        ValueRef::Real(f) => {
            if f > 0.0 && f.is_finite() {
                (f.ceil() as i64).max(1)
            } else {
                0
            }
        }
        ValueRef::Text(bytes) => {
            let s = std::str::from_utf8(bytes).unwrap_or("").trim();
            if s.is_empty() {
                default_if_null
            } else if let Ok(i) = s.parse::<i64>() {
                i
            } else if let Ok(f) = s.parse::<f64>() {
                if f > 0.0 && f.is_finite() {
                    (f.ceil() as i64).max(1)
                } else {
                    0
                }
            } else {
                default_if_null
            }
        }
        ValueRef::Blob(_) => default_if_null,
    }
}

/// Opens a new SQLite connection to `config::db_path()` with WAL mode and 30s busy timeout.
pub fn get_connection() -> Result<Connection, rusqlite::Error> {
    let conn = Connection::open(db_path())?;
    configure_connection(&conn)?;
    Ok(conn)
}

/// Alias for `get_connection()` matching legacy Python naming.
pub fn get_db_connection() -> Result<Connection, rusqlite::Error> {
    get_connection()
}

/// Initializes all 16 SQLite tables and runs idempotent `ALTER TABLE` column migrations on `conn`.
pub fn init_db_on(conn: &Connection) -> Result<(), rusqlite::Error> {
    conn.execute_batch(
        "
        CREATE TABLE IF NOT EXISTS usage_logs (
            id INTEGER PRIMARY KEY AUTOINCREMENT,
            entity_id TEXT NOT NULL,
            short_name TEXT NOT NULL,
            action TEXT NOT NULL,
            source TEXT DEFAULT 'customer',
            timestamp DATETIME NOT NULL
        );

        CREATE TABLE IF NOT EXISTS machine_logs (
            id INTEGER PRIMARY KEY AUTOINCREMENT,
            machine TEXT NOT NULL,
            completed_at DATETIME DEFAULT CURRENT_TIMESTAMP,
            created_at DATETIME DEFAULT CURRENT_TIMESTAMP
        );

        CREATE TABLE IF NOT EXISTS active_timers (
            entity_id TEXT PRIMARY KEY,
            end_time DATETIME NOT NULL,
            started_at DATETIME NOT NULL,
            last_saved_time DATETIME,
            last_remain_seconds INTEGER,
            source TEXT DEFAULT 'customer',
            duration_minutes INTEGER DEFAULT 5,
            customer_name TEXT,
            customer_phone TEXT,
            is_running INTEGER DEFAULT 0,
            run_state TEXT DEFAULT 'Idle',
            wa_start_sent INTEGER DEFAULT 0,
            wa_completion_sent INTEGER DEFAULT 0,
            order_id INTEGER
        );

        CREATE TABLE IF NOT EXISTS wa_outbox (
            id INTEGER PRIMARY KEY AUTOINCREMENT,
            phone TEXT NOT NULL,
            message TEXT NOT NULL,
            status TEXT DEFAULT 'pending',
            retry_count INTEGER DEFAULT 0,
            created_at DATETIME DEFAULT CURRENT_TIMESTAMP,
            sent_at DATETIME,
            machine TEXT,
            event_type TEXT,
            order_id INTEGER
        );

        CREATE TABLE IF NOT EXISTS wa_sent_log (
            id INTEGER PRIMARY KEY AUTOINCREMENT,
            machine TEXT NOT NULL,
            event_type TEXT NOT NULL,
            phone TEXT NOT NULL,
            sent_at DATETIME DEFAULT CURRENT_TIMESTAMP
        );

        CREATE TABLE IF NOT EXISTS users (
            id INTEGER PRIMARY KEY AUTOINCREMENT,
            username TEXT NOT NULL UNIQUE,
            password TEXT NOT NULL,
            role TEXT NOT NULL,
            is_active INTEGER NOT NULL DEFAULT 1,
            created_at TEXT NOT NULL DEFAULT CURRENT_TIMESTAMP
        );

        CREATE TABLE IF NOT EXISTS orders (
            id INTEGER PRIMARY KEY AUTOINCREMENT,
            customer_id INTEGER,
            customer_name TEXT NOT NULL,
            customer_phone TEXT,
            order_date TEXT NOT NULL,
            total_amount INTEGER NOT NULL,
            status TEXT NOT NULL,
            user_id INTEGER NOT NULL,
            is_paid INTEGER NOT NULL DEFAULT 0,
            paid_amount INTEGER NOT NULL DEFAULT 0,
            payment_method TEXT NOT NULL DEFAULT 'cash',
            qris_url TEXT,
            qris_id TEXT,
            payment_timestamp TEXT,
            assigned_machine_id INTEGER,
            machine_started_at TEXT,
            qris_amount INTEGER NOT NULL DEFAULT 0
        );

        CREATE TABLE IF NOT EXISTS order_items (
            id INTEGER PRIMARY KEY AUTOINCREMENT,
            order_id INTEGER NOT NULL,
            item_id INTEGER NOT NULL,
            item_name TEXT NOT NULL,
            quantity INTEGER NOT NULL,
            price INTEGER NOT NULL,
            note TEXT,
            FOREIGN KEY (order_id) REFERENCES orders (id),
            FOREIGN KEY (item_id) REFERENCES transactions (id)
        );

        CREATE TABLE IF NOT EXISTS transactions (
            id INTEGER PRIMARY KEY AUTOINCREMENT,
            nama TEXT NOT NULL,
            harga INTEGER NOT NULL,
            stock INTEGER,
            is_unlimited_stock INTEGER NOT NULL DEFAULT 0,
            is_staff_restockable INTEGER NOT NULL DEFAULT 0,
            type INTEGER NOT NULL DEFAULT 0,
            machine_type TEXT,
            machine_id INTEGER,
            parent_id INTEGER,
            is_used INTEGER NOT NULL DEFAULT 0,
            duration_days INTEGER DEFAULT 0,
            created_at TEXT NOT NULL
        );

        CREATE TABLE IF NOT EXISTS expenses (
            id INTEGER PRIMARY KEY AUTOINCREMENT,
            name TEXT NOT NULL,
            amount INTEGER NOT NULL,
            date TEXT NOT NULL,
            created_at TEXT NOT NULL
        );

        CREATE TABLE IF NOT EXISTS customers (
            id INTEGER PRIMARY KEY AUTOINCREMENT,
            name TEXT NOT NULL,
            phone TEXT,
            address TEXT,
            created_at TEXT NOT NULL
        );

        CREATE TABLE IF NOT EXISTS machine_usage_history (
            id INTEGER PRIMARY KEY AUTOINCREMENT,
            order_id INTEGER NOT NULL,
            machine_id INTEGER NOT NULL,
            machine_name TEXT NOT NULL,
            customer_name TEXT,
            status TEXT NOT NULL,
            error_message TEXT,
            started_at TEXT NOT NULL,
            created_at TEXT NOT NULL DEFAULT CURRENT_TIMESTAMP,
            FOREIGN KEY (order_id) REFERENCES orders (id)
        );

        CREATE TABLE IF NOT EXISTS stock_logs (
            id INTEGER PRIMARY KEY AUTOINCREMENT,
            item_id INTEGER NOT NULL,
            item_name TEXT NOT NULL,
            previous_stock INTEGER NOT NULL DEFAULT 0,
            added_amount INTEGER NOT NULL DEFAULT 0,
            new_stock INTEGER NOT NULL DEFAULT 0,
            user_id INTEGER,
            user_name TEXT,
            type TEXT NOT NULL DEFAULT 'restock',
            notes TEXT,
            created_at TEXT NOT NULL DEFAULT CURRENT_TIMESTAMP,
            FOREIGN KEY (item_id) REFERENCES transactions (id)
        );

        CREATE TABLE IF NOT EXISTS order_drafts (
            id INTEGER PRIMARY KEY AUTOINCREMENT,
            customer_name TEXT NOT NULL,
            customer_phone TEXT,
            total_amount INTEGER NOT NULL DEFAULT 0,
            items_count INTEGER NOT NULL DEFAULT 0,
            quantities_json TEXT NOT NULL,
            cart_order_json TEXT NOT NULL,
            notes_json TEXT NOT NULL,
            tub_notes_json TEXT NOT NULL,
            user_id INTEGER,
            user_name TEXT,
            created_at TEXT NOT NULL DEFAULT CURRENT_TIMESTAMP
        );

        CREATE TABLE IF NOT EXISTS machines (
            id INTEGER PRIMARY KEY AUTOINCREMENT,
            name TEXT UNIQUE NOT NULL,
            url TEXT NOT NULL,
            key TEXT NOT NULL,
            sort_order INTEGER DEFAULT 0,
            external_id TEXT,
            provider TEXT DEFAULT 'manual',
            is_active INTEGER DEFAULT 1,
            created_at DATETIME DEFAULT CURRENT_TIMESTAMP
        );

        CREATE TABLE IF NOT EXISTS coupon_transfer_logs (
            id INTEGER PRIMARY KEY AUTOINCREMENT,
            from_customer_id INTEGER NOT NULL,
            from_customer_name TEXT NOT NULL,
            to_customer_id INTEGER NOT NULL,
            to_customer_name TEXT NOT NULL,
            amount INTEGER NOT NULL,
            admin_username TEXT,
            ip_address TEXT,
            created_at DATETIME DEFAULT CURRENT_TIMESTAMP
        );
        ",
    )?;

    let alter_statements = [
        "ALTER TABLE usage_logs ADD COLUMN source TEXT DEFAULT 'customer'",
        "ALTER TABLE customers ADD COLUMN wash_count_lifetime INTEGER DEFAULT 0",
        "ALTER TABLE customers ADD COLUMN wash_count_active INTEGER DEFAULT 0",
        "ALTER TABLE customers ADD COLUMN rewards_claimed_count INTEGER DEFAULT 0",
        "ALTER TABLE customers ADD COLUMN dry_count_lifetime INTEGER DEFAULT 0",
        "ALTER TABLE customers ADD COLUMN store_item_count_lifetime INTEGER DEFAULT 0",
        "ALTER TABLE customers ADD COLUMN iron_count_lifetime INTEGER DEFAULT 0",
        "ALTER TABLE customers ADD COLUMN total_spent_lifetime INTEGER DEFAULT 0",
        "ALTER TABLE orders ADD COLUMN loyalty_claimed INTEGER DEFAULT 0",
        "ALTER TABLE orders ADD COLUMN wash_sequence INTEGER DEFAULT 0",
        "ALTER TABLE orders ADD COLUMN stamps_used INTEGER DEFAULT 0",
        "ALTER TABLE orders ADD COLUMN qris_created_at TEXT",
        "ALTER TABLE orders ADD COLUMN qris_status TEXT DEFAULT 'pending'",
        "ALTER TABLE orders ADD COLUMN wa_completion_sent INTEGER DEFAULT 0",
        "ALTER TABLE orders ADD COLUMN cash_received INTEGER DEFAULT 0",
        "ALTER TABLE orders ADD COLUMN change_amount INTEGER DEFAULT 0",
        "ALTER TABLE orders ADD COLUMN customer_id INTEGER",
        "ALTER TABLE orders ADD COLUMN qris_amount INTEGER DEFAULT 0",
        "ALTER TABLE orders ADD COLUMN client_order_id TEXT",
        "ALTER TABLE expenses ADD COLUMN client_expense_id TEXT",
        "ALTER TABLE active_timers ADD COLUMN customer_name TEXT",
        "ALTER TABLE active_timers ADD COLUMN customer_phone TEXT",
        "ALTER TABLE active_timers ADD COLUMN last_saved_time DATETIME",
        "ALTER TABLE active_timers ADD COLUMN last_remain_seconds INTEGER",
        "ALTER TABLE active_timers ADD COLUMN is_running INTEGER DEFAULT 0",
        "ALTER TABLE active_timers ADD COLUMN run_state TEXT DEFAULT 'Idle'",
        "ALTER TABLE active_timers ADD COLUMN wa_start_sent INTEGER DEFAULT 0",
        "ALTER TABLE active_timers ADD COLUMN wa_completion_sent INTEGER DEFAULT 0",
        "ALTER TABLE active_timers ADD COLUMN order_id INTEGER",
        "ALTER TABLE machines ADD COLUMN sort_order INTEGER DEFAULT 0",
        "ALTER TABLE machines ADD COLUMN machine_type TEXT DEFAULT 'cuci'",
        "ALTER TABLE machines ADD COLUMN external_id TEXT",
        "ALTER TABLE machines ADD COLUMN provider TEXT DEFAULT 'manual'",
        "ALTER TABLE machines ADD COLUMN is_active INTEGER DEFAULT 1",
        "ALTER TABLE wa_outbox ADD COLUMN machine TEXT",
        "ALTER TABLE wa_outbox ADD COLUMN event_type TEXT",
        "ALTER TABLE wa_outbox ADD COLUMN order_id INTEGER",
    ];

    // SQLite lacks `ADD COLUMN IF NOT EXISTS`; ignore duplicate-column errors.
    for stmt in alter_statements {
        let _ = conn.execute(stmt, []);
    }
    let _ = conn.execute(
        "CREATE UNIQUE INDEX IF NOT EXISTS idx_machines_provider_ext_id \
         ON machines(provider, external_id) \
         WHERE external_id IS NOT NULL AND TRIM(external_id) <> ''",
        [],
    );
    let _ = conn.execute(
        "CREATE UNIQUE INDEX IF NOT EXISTS idx_orders_client_order_id \
         ON orders(client_order_id) \
         WHERE client_order_id IS NOT NULL AND TRIM(client_order_id) <> ''",
        [],
    );
    let _ = conn.execute(
        "CREATE UNIQUE INDEX IF NOT EXISTS idx_expenses_client_expense_id \
         ON expenses(client_expense_id) \
         WHERE client_expense_id IS NOT NULL AND TRIM(client_expense_id) <> ''",
        [],
    );
    let _ = conn.execute(
        "UPDATE machines SET machine_type = 'pengering' \
         WHERE LOWER(COALESCE(key, '')) IN ('pengering', 'kering', 'dry') \
           AND LOWER(COALESCE(machine_type, '')) <> 'pengering'",
        [],
    );

    Ok(())
}

/// Initializes the configured SQLite database file (`config::db_path()`).
pub fn init_db() -> Result<(), rusqlite::Error> {
    let conn = get_connection()?;
    init_db_on(&conn)?;
    debug_manager::log_stdout(&format!("[DB] Database initialized at {}", db_path().display()));
    Ok(())
}

// Usage logs

pub fn log_usage_with_conn(conn: &Connection, entity_id: &str, action: &str, source: &str) {
    let short_name = entity_id
        .split_once('.')
        .map(|(_, s)| s)
        .unwrap_or(entity_id);
    let src = if source.is_empty() { "customer" } else { source };
    let action_upper = action.to_uppercase();
    let timestamp = now_datetime_str();

    match conn.execute(
        "INSERT INTO usage_logs (entity_id, short_name, action, source, timestamp) VALUES (?1, ?2, ?3, ?4, ?5)",
        params![entity_id, short_name, action_upper, src, timestamp],
    ) {
        Ok(_) => debug_manager::log_stdout(&format!(
            "[DB] Log saved: {short_name} -> {action_upper} (source: {src})"
        )),
        Err(err) => debug_manager::log_stderr(&format!("[DB] Error saving log: {err}")),
    }
}

pub fn log_usage(entity_id: &str, action: &str, source: &str) {
    match get_connection() {
        Ok(conn) => log_usage_with_conn(&conn, entity_id, action, source),
        Err(err) => {
            debug_manager::log_stderr(&format!("[DB] Error opening connection for log_usage: {err}"))
        }
    }
}

pub fn get_recent_logs_with_conn(
    conn: &Connection,
    limit: i64,
    machine: Option<&str>,
    action: Option<&str>,
    date: Option<&str>,
    source: Option<&str>,
) -> Vec<UsageLog> {
    let mut query = String::from(
        "SELECT id, entity_id, short_name, action, COALESCE(source, 'customer') AS source, timestamp \
         FROM usage_logs WHERE 1=1",
    );
    let mut bind_params: Vec<SqlValue> = Vec::new();

    if let Some(m) = machine.filter(|s| !s.is_empty() && *s != "all") {
        query.push_str(" AND (short_name = ? OR entity_id = ?)");
        bind_params.push(SqlValue::Text(m.to_string()));
        bind_params.push(SqlValue::Text(m.to_string()));
    }
    if let Some(a) = action.filter(|s| !s.is_empty() && *s != "all") {
        query.push_str(" AND action = ?");
        bind_params.push(SqlValue::Text(a.to_uppercase()));
    }
    if let Some(s) = source.filter(|s| !s.is_empty() && *s != "all") {
        query.push_str(" AND source = ?");
        bind_params.push(SqlValue::Text(s.to_lowercase()));
    }
    if let Some(d) = date.filter(|s| !s.is_empty()) {
        query.push_str(" AND date(timestamp) = ?");
        bind_params.push(SqlValue::Text(d.to_string()));
    }

    query.push_str(" ORDER BY timestamp DESC LIMIT ?");
    bind_params.push(SqlValue::Integer(limit));

    let Ok(mut stmt) = conn.prepare(&query) else {
        return Vec::new();
    };
    let Ok(rows) = stmt.query_map(params_from_iter(bind_params.iter()), |row| {
        Ok(UsageLog {
            id: row.get("id")?,
            entity_id: row.get("entity_id")?,
            short_name: row.get("short_name")?,
            action: row.get("action")?,
            source: row.get("source")?,
            timestamp: row.get("timestamp")?,
        })
    }) else {
        return Vec::new();
    };

    rows.filter_map(Result::ok).collect()
}

pub fn get_recent_logs(
    limit: i64,
    machine: Option<&str>,
    action: Option<&str>,
    date: Option<&str>,
    source: Option<&str>,
) -> Vec<UsageLog> {
    match get_connection() {
        Ok(conn) => get_recent_logs_with_conn(&conn, limit, machine, action, date, source),
        Err(err) => {
            debug_manager::log_stderr(&format!("[DB] Error fetching logs: {err}"));
            Vec::new()
        }
    }
}

pub fn get_daily_stats_with_conn(conn: &Connection) -> Vec<(String, i64)> {
    let query = "
        SELECT date(timestamp) AS day, COUNT(*) AS count
        FROM usage_logs
        WHERE action = 'ON' AND date(timestamp) >= date('now', 'localtime', '-29 days')
        GROUP BY day
        ORDER BY day ASC
    ";
    let Ok(mut stmt) = conn.prepare(query) else {
        return Vec::new();
    };
    let Ok(rows) = stmt.query_map([], |row| Ok((row.get::<_, String>(0)?, row.get::<_, i64>(1)?))) else {
        return Vec::new();
    };
    rows.filter_map(Result::ok).collect()
}

pub fn get_daily_stats() -> Vec<(String, i64)> {
    match get_connection() {
        Ok(conn) => get_daily_stats_with_conn(&conn),
        Err(err) => {
            debug_manager::log_stderr(&format!("[DB] Error fetching daily stats: {err}"));
            Vec::new()
        }
    }
}

pub fn get_machine_usage_stats_with_conn(conn: &Connection) -> Vec<(String, i64)> {
    let query = "
        SELECT short_name, COUNT(*) AS count
        FROM usage_logs
        WHERE action = 'ON'
        GROUP BY short_name
        ORDER BY count DESC
    ";
    let Ok(mut stmt) = conn.prepare(query) else {
        return Vec::new();
    };
    let Ok(rows) = stmt.query_map([], |row| Ok((row.get::<_, String>(0)?, row.get::<_, i64>(1)?))) else {
        return Vec::new();
    };
    rows.filter_map(Result::ok).collect()
}

pub fn get_machine_usage_stats() -> Vec<(String, i64)> {
    match get_connection() {
        Ok(conn) => get_machine_usage_stats_with_conn(&conn),
        Err(err) => {
            debug_manager::log_stderr(&format!("[DB] Error fetching machine usage stats: {err}"));
            Vec::new()
        }
    }
}

// Machine completion logs

pub fn log_machine_completion_with_conn(conn: &Connection, machine: &str) {
    let timestamp = now_datetime_str();
    match conn.execute(
        "INSERT INTO machine_logs (machine, completed_at, created_at) VALUES (?1, ?2, ?3)",
        params![machine, timestamp, timestamp],
    ) {
        Ok(_) => debug_manager::log_stdout(&format!(
            "[DB] Machine log saved: {machine} completed at {timestamp}"
        )),
        Err(err) => debug_manager::log_stderr(&format!("[DB] Error saving machine log: {err}")),
    }
}

pub fn log_machine_completion(machine: &str) {
    match get_connection() {
        Ok(conn) => log_machine_completion_with_conn(&conn, machine),
        Err(err) => debug_manager::log_stderr(&format!(
            "[DB] Error opening connection for log_machine_completion: {err}"
        )),
    }
}

pub fn get_machine_logs_with_conn(
    conn: &Connection,
    limit: i64,
    machine: Option<&str>,
    date: Option<&str>,
    month: Option<&str>,
) -> Vec<MachineLog> {
    let mut query = String::from(
        "SELECT id, machine, completed_at, created_at FROM machine_logs WHERE 1=1",
    );
    let mut bind_params: Vec<SqlValue> = Vec::new();

    if let Some(m) = machine.filter(|s| !s.is_empty() && *s != "all") {
        query.push_str(" AND machine = ?");
        bind_params.push(SqlValue::Text(m.to_string()));
    }
    if let Some(d) = date.filter(|s| !s.is_empty()) {
        query.push_str(" AND date(completed_at) = ?");
        bind_params.push(SqlValue::Text(d.to_string()));
    }
    if let Some(m) = month.filter(|s| !s.is_empty()) {
        query.push_str(" AND strftime('%Y-%m', completed_at) = ?");
        bind_params.push(SqlValue::Text(m.to_string()));
    }

    query.push_str(" ORDER BY completed_at DESC LIMIT ?");
    bind_params.push(SqlValue::Integer(limit));

    let Ok(mut stmt) = conn.prepare(&query) else {
        return Vec::new();
    };
    let Ok(rows) = stmt.query_map(params_from_iter(bind_params.iter()), |row| {
        Ok(MachineLog {
            id: row.get("id")?,
            machine: row.get("machine")?,
            completed_at: row.get("completed_at")?,
            created_at: row.get("created_at")?,
        })
    }) else {
        return Vec::new();
    };
    rows.filter_map(Result::ok).collect()
}

pub fn get_machine_logs(
    limit: i64,
    machine: Option<&str>,
    date: Option<&str>,
    month: Option<&str>,
) -> Vec<MachineLog> {
    match get_connection() {
        Ok(conn) => get_machine_logs_with_conn(&conn, limit, machine, date, month),
        Err(err) => {
            debug_manager::log_stderr(&format!("[DB] Error fetching machine logs: {err}"));
            Vec::new()
        }
    }
}

pub fn get_machine_log_stats_with_conn(
    conn: &Connection,
    machine: Option<&str>,
    date: Option<&str>,
) -> MachineLogStats {
    let filtered_machine = machine.filter(|s| !s.is_empty() && *s != "all");
    let filtered_date = date.filter(|s| !s.is_empty());

    let (date_expr, month_expr, date_params): (&str, &str, Vec<SqlValue>) = match filtered_date {
        Some(d) => (
            "date(?)",
            "strftime('%Y-%m', ?)",
            vec![SqlValue::Text(d.to_string())],
        ),
        None => (
            "date('now', 'localtime')",
            "strftime('%Y-%m', 'now', 'localtime')",
            Vec::new(),
        ),
    };

    let (machine_filter, machine_params): (&str, Vec<SqlValue>) = match filtered_machine {
        Some(m) => (" AND machine = ?", vec![SqlValue::Text(m.to_string())]),
        None => ("", Vec::new()),
    };

    let mut today_params = date_params.clone();
    today_params.extend(machine_params.clone());
    let today_sql = format!(
        "SELECT COUNT(*) FROM machine_logs WHERE date(completed_at) = {date_expr}{machine_filter}"
    );
    let today: i64 = conn
        .query_row(&today_sql, params_from_iter(today_params.iter()), |r| r.get(0))
        .unwrap_or(0);

    let mut week_params = date_params.clone();
    week_params.extend(date_params.clone());
    week_params.extend(machine_params.clone());
    let week_sql = format!(
        "SELECT COUNT(*) FROM machine_logs \
         WHERE date(completed_at) >= date({date_expr}, 'weekday 0', '-7 days') \
         AND date(completed_at) <= date({date_expr}, 'weekday 0', '-1 day'){machine_filter}"
    );
    let week: i64 = conn
        .query_row(&week_sql, params_from_iter(week_params.iter()), |r| r.get(0))
        .unwrap_or(0);

    let mut month_params = date_params.clone();
    month_params.extend(machine_params);
    let month_sql = format!(
        "SELECT COUNT(*) FROM machine_logs WHERE strftime('%Y-%m', completed_at) = {month_expr}{machine_filter}"
    );
    let month: i64 = conn
        .query_row(&month_sql, params_from_iter(month_params.iter()), |r| r.get(0))
        .unwrap_or(0);

    let mut by_machine = HashMap::new();
    if filtered_machine.is_none() {
        let by_sql = format!(
            "SELECT machine, COUNT(*) AS count FROM machine_logs \
             WHERE date(completed_at) = {date_expr} GROUP BY machine ORDER BY count DESC"
        );
        if let Ok(mut stmt) = conn.prepare(&by_sql) {
            if let Ok(rows) = stmt.query_map(params_from_iter(date_params.iter()), |r| {
                Ok((r.get::<_, String>(0)?, r.get::<_, i64>(1)?))
            }) {
                for pair in rows.flatten() {
                    by_machine.insert(pair.0, pair.1);
                }
            }
        }
    }

    MachineLogStats {
        today,
        week,
        month,
        by_machine,
    }
}

pub fn get_machine_log_stats(machine: Option<&str>, date: Option<&str>) -> MachineLogStats {
    match get_connection() {
        Ok(conn) => get_machine_log_stats_with_conn(&conn, machine, date),
        Err(err) => {
            debug_manager::log_stderr(&format!("[DB] Error fetching machine log stats: {err}"));
            MachineLogStats::default()
        }
    }
}

// Active timers & checkpoints

fn row_to_active_timer(row: &Row<'_>) -> Result<ActiveTimer, rusqlite::Error> {
    let raw_name: Option<String> = row.get("customer_name")?;
    let raw_phone: Option<String> = row.get("customer_phone")?;
    Ok(ActiveTimer {
        entity_id: row.get("entity_id")?,
        end_time: row.get("end_time")?,
        started_at: row.get("started_at")?,
        last_saved_time: row.get("last_saved_time")?,
        last_remain_seconds: row.get("last_remain_seconds")?,
        source: row
            .get::<_, Option<String>>("source")?
            .unwrap_or_else(|| "customer".to_string()),
        duration_minutes: row.get::<_, Option<i64>>("duration_minutes")?.unwrap_or(5),
        customer_name: decrypt_opt(raw_name),
        customer_phone: decrypt_opt(raw_phone),
        is_running: row.get::<_, Option<i64>>("is_running")?.unwrap_or(0),
        run_state: row
            .get::<_, Option<String>>("run_state")?
            .unwrap_or_else(|| "Idle".to_string()),
        wa_start_sent: row.get::<_, Option<i64>>("wa_start_sent")?.unwrap_or(0),
        wa_completion_sent: row.get::<_, Option<i64>>("wa_completion_sent")?.unwrap_or(0),
        order_id: row.get("order_id")?,
    })
}

pub fn save_active_timer_with_conn(conn: &Connection, p: &SaveActiveTimerParams) {
    let now_dt = Local::now().naive_local();
    let started_at_str = p
        .started_at
        .clone()
        .filter(|s| !s.is_empty())
        .unwrap_or_else(|| now_dt.format(DATETIME_FMT).to_string());
    let last_saved_time_str = now_dt.format(DATETIME_FMT).to_string();

    let remain_seconds = p.last_remain_seconds.unwrap_or_else(|| {
        NaiveDateTime::parse_from_str(&p.end_time, DATETIME_FMT)
            .map(|end_dt| (end_dt - now_dt).num_seconds().max(0))
            .unwrap_or(p.duration_minutes * 60)
    });

    let source = if p.source.is_empty() {
        "customer"
    } else {
        p.source.as_str()
    };
    let run_state = if p.run_state.is_empty() {
        "Idle"
    } else {
        p.run_state.as_str()
    };

    let enc_name = encrypt_opt(p.customer_name.as_deref());
    let enc_phone = encrypt_opt(p.customer_phone.as_deref());

    match conn.execute(
        "INSERT OR REPLACE INTO active_timers (
            entity_id, end_time, started_at, last_saved_time, last_remain_seconds,
            source, duration_minutes, customer_name, customer_phone,
            is_running, run_state, wa_start_sent, wa_completion_sent, order_id
        ) VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7, ?8, ?9, ?10, ?11, ?12, ?13, ?14)",
        params![
            p.entity_id,
            p.end_time,
            started_at_str,
            last_saved_time_str,
            remain_seconds.max(0),
            source,
            p.duration_minutes,
            enc_name,
            enc_phone,
            i64::from(p.is_running),
            run_state,
            i64::from(p.wa_start_sent),
            i64::from(p.wa_completion_sent),
            p.order_id,
        ],
    ) {
        Ok(_) => debug_manager::log_stdout(&format!(
            "[DB] Active timer saved: {} -> {} (ends: {}, remain: {}s, state: {}, running: {})",
            p.entity_id, last_saved_time_str, p.end_time, remain_seconds, run_state, p.is_running
        )),
        Err(err) => debug_manager::log_stderr(&format!("[DB] Error saving active timer: {err}")),
    }
}

pub fn save_active_timer(params_input: &SaveActiveTimerParams) {
    match get_connection() {
        Ok(conn) => save_active_timer_with_conn(&conn, params_input),
        Err(err) => debug_manager::log_stderr(&format!(
            "[DB] Error opening connection for save_active_timer: {err}"
        )),
    }
}

pub fn update_active_timer_checkpoint_with_conn(
    conn: &Connection,
    entity_id: &str,
    update: &TimerCheckpointUpdate,
) {
    let now_str = now_datetime_str();
    let mut clauses = vec![
        "last_saved_time = ?".to_string(),
        "last_remain_seconds = ?".to_string(),
    ];
    let mut bind_params: Vec<SqlValue> = vec![
        SqlValue::Text(now_str),
        SqlValue::Integer(update.remain_seconds.max(0)),
    ];

    if let Some(ref rs) = update.run_state {
        clauses.push("run_state = ?".to_string());
        bind_params.push(SqlValue::Text(rs.clone()));
    }
    if let Some(ir) = update.is_running {
        clauses.push("is_running = ?".to_string());
        bind_params.push(SqlValue::Integer(i64::from(ir)));
    }
    if let Some(ws) = update.wa_start_sent {
        clauses.push("wa_start_sent = ?".to_string());
        bind_params.push(SqlValue::Integer(i64::from(ws)));
    }
    if let Some(wc) = update.wa_completion_sent {
        clauses.push("wa_completion_sent = ?".to_string());
        bind_params.push(SqlValue::Integer(i64::from(wc)));
    }
    if let Some(ref et) = update.end_time {
        clauses.push("end_time = ?".to_string());
        bind_params.push(SqlValue::Text(et.clone()));
    }

    bind_params.push(SqlValue::Text(entity_id.to_string()));
    let sql = format!(
        "UPDATE active_timers SET {} WHERE entity_id = ?",
        clauses.join(", ")
    );
    if let Err(err) = conn.execute(&sql, params_from_iter(bind_params.iter())) {
        debug_manager::log_stderr(&format!(
            "[DB] Error updating active timer checkpoint for {entity_id}: {err}"
        ));
    }
}

pub fn update_active_timer_checkpoint(entity_id: &str, update: &TimerCheckpointUpdate) {
    match get_connection() {
        Ok(conn) => update_active_timer_checkpoint_with_conn(&conn, entity_id, update),
        Err(err) => {
            debug_manager::log_stderr(&format!("[DB] Error opening connection for checkpoint: {err}"))
        }
    }
}

pub fn get_active_timer_with_conn(conn: &Connection, entity_id: &str) -> Option<ActiveTimer> {
    conn.query_row(
        "SELECT * FROM active_timers WHERE entity_id = ?1",
        params![entity_id],
        row_to_active_timer,
    )
    .optional()
    .unwrap_or_else(|err| {
        debug_manager::log_stderr(&format!("[DB] Error getting active timer: {err}"));
        None
    })
}

pub fn get_active_timer(entity_id: &str) -> Option<ActiveTimer> {
    get_connection()
        .ok()
        .and_then(|conn| get_active_timer_with_conn(&conn, entity_id))
}

pub fn get_all_active_timers_with_conn(conn: &Connection) -> Vec<ActiveTimer> {
    let Ok(mut stmt) = conn.prepare("SELECT * FROM active_timers") else {
        return Vec::new();
    };
    let Ok(rows) = stmt.query_map([], row_to_active_timer) else {
        return Vec::new();
    };
    rows.filter_map(Result::ok).collect()
}

pub fn get_all_active_timers() -> Vec<ActiveTimer> {
    match get_connection() {
        Ok(conn) => get_all_active_timers_with_conn(&conn),
        Err(err) => {
            debug_manager::log_stderr(&format!("[DB] Error getting all active timers: {err}"));
            Vec::new()
        }
    }
}

pub fn remove_active_timer_with_conn(conn: &Connection, entity_id: &str) {
    match conn.execute("DELETE FROM active_timers WHERE entity_id = ?1", params![entity_id]) {
        Ok(_) => debug_manager::log_stdout(&format!("[DB] Active timer removed: {entity_id}")),
        Err(err) => debug_manager::log_stderr(&format!("[DB] Error removing active timer: {err}")),
    }
}

pub fn remove_active_timer(entity_id: &str) {
    if let Ok(conn) = get_connection() {
        remove_active_timer_with_conn(&conn, entity_id);
    }
}

pub fn get_customer_for_machine_with_conn(
    conn: &Connection,
    entity_id: &str,
) -> (Option<String>, Option<String>) {
    conn.query_row(
        "SELECT customer_name, customer_phone FROM active_timers WHERE entity_id = ?1",
        params![entity_id],
        |row| {
            let name: Option<String> = row.get(0)?;
            let phone: Option<String> = row.get(1)?;
            Ok((decrypt_opt(name), decrypt_opt(phone)))
        },
    )
    .optional()
    .unwrap_or(None)
    .unwrap_or((None, None))
}

pub fn get_customer_for_machine(entity_id: &str) -> (Option<String>, Option<String>) {
    get_connection()
        .ok()
        .map(|conn| get_customer_for_machine_with_conn(&conn, entity_id))
        .unwrap_or((None, None))
}

// WhatsApp outbox & deduplication

/// Normalizes an Indonesian phone number to `62xxx` format matching `wa_bridge._normalize_phone`.
/// Strips all non-digits, fixes `+620...` / `620...` typos, and rejects numbers shorter than 10 digits.
pub fn normalize_phone(phone: &str) -> Option<String> {
    let digits: String = phone.chars().filter(|c| c.is_ascii_digit()).collect();
    if digits.is_empty() {
        return None;
    }
    let normalized = if let Some(rest) = digits.strip_prefix("620") {
        format!("62{rest}")
    } else if let Some(rest) = digits.strip_prefix('0') {
        format!("62{rest}")
    } else if !digits.starts_with("62") {
        format!("62{digits}")
    } else {
        digits
    };
    if normalized.len() < 10 {
        return None;
    }
    Some(normalized)
}

pub fn save_wa_outbox_with_meta_conn(
    conn: &Connection,
    phone: &str,
    message: &str,
    machine: Option<&str>,
    event_type: Option<&str>,
    order_id: Option<i64>,
) {
    let now_str = now_datetime_str();
    let eff_oid = order_id.filter(|&id| id > 0);
    match conn.execute(
        "INSERT INTO wa_outbox (phone, message, status, created_at, machine, event_type, order_id) \
         VALUES (?1, ?2, 'pending', ?3, ?4, ?5, ?6)",
        params![
            encrypt_val(phone),
            encrypt_val(message),
            now_str,
            machine,
            event_type,
            eff_oid
        ],
    ) {
        Ok(_) => debug_manager::log_stdout(&format!(
            "[DB] WA outbox saved: {phone} (machine={machine:?}, event={event_type:?}, order_id={eff_oid:?})"
        )),
        Err(err) => debug_manager::log_stderr(&format!("[DB] Error saving WA outbox: {err}")),
    }
}

pub fn save_wa_outbox_with_meta(
    phone: &str,
    message: &str,
    machine: Option<&str>,
    event_type: Option<&str>,
    order_id: Option<i64>,
) {
    if let Ok(conn) = get_connection() {
        save_wa_outbox_with_meta_conn(&conn, phone, message, machine, event_type, order_id);
    }
}

pub fn save_wa_outbox_with_conn(conn: &Connection, phone: &str, message: &str) {
    save_wa_outbox_with_meta_conn(conn, phone, message, None, None, None);
}

pub fn save_wa_outbox(phone: &str, message: &str) {
    save_wa_outbox_with_meta(phone, message, None, None, None);
}

pub fn has_pending_wa_outbox_for_order_with_conn(conn: &Connection, order_id: i64) -> bool {
    if order_id <= 0 {
        return false;
    }
    conn.query_row(
        "SELECT COUNT(*) FROM wa_outbox WHERE order_id = ?1 AND event_type = 'complete' AND status = 'pending' AND retry_count < 5",
        params![order_id],
        |r| r.get::<_, i64>(0),
    )
    .map(|count| count > 0)
    .unwrap_or(false)
}

pub fn has_pending_wa_outbox_for_order(order_id: i64) -> bool {
    if order_id <= 0 {
        return false;
    }
    get_connection()
        .ok()
        .map(|conn| has_pending_wa_outbox_for_order_with_conn(&conn, order_id))
        .unwrap_or(false)
}

pub fn get_pending_wa_outbox_with_conn(conn: &Connection, limit: i64) -> Vec<WaOutboxItem> {
    let Ok(mut stmt) = conn.prepare(
        "SELECT id, phone, message, status, retry_count, created_at, sent_at, machine, event_type, order_id \
         FROM wa_outbox WHERE status = 'pending' AND retry_count < 5 \
         ORDER BY created_at ASC LIMIT ?1",
    ) else {
        return Vec::new();
    };
    let Ok(rows) = stmt.query_map(params![limit], |row| {
        let enc_phone: String = row.get("phone")?;
        let enc_msg: String = row.get("message")?;
        Ok(WaOutboxItem {
            id: row.get("id")?,
            phone: decrypt_val(&enc_phone),
            message: decrypt_val(&enc_msg),
            status: row.get("status")?,
            retry_count: row.get("retry_count")?,
            created_at: row.get("created_at")?,
            sent_at: row.get("sent_at")?,
            machine: row.get("machine").ok().flatten(),
            event_type: row.get("event_type").ok().flatten(),
            order_id: row.get("order_id").ok().flatten(),
        })
    }) else {
        return Vec::new();
    };
    rows.filter_map(Result::ok).collect()
}

pub fn get_pending_wa_outbox(limit: i64) -> Vec<WaOutboxItem> {
    match get_connection() {
        Ok(conn) => get_pending_wa_outbox_with_conn(&conn, limit),
        Err(err) => {
            debug_manager::log_stderr(&format!("[DB] Error getting pending WA outbox: {err}"));
            Vec::new()
        }
    }
}

pub fn mark_wa_outbox_sent_with_conn(conn: &Connection, outbox_id: i64) {
    if let Err(err) = conn.execute(
        "UPDATE wa_outbox SET status = 'sent', sent_at = ?1 WHERE id = ?2",
        params![now_datetime_str(), outbox_id],
    ) {
        debug_manager::log_stderr(&format!("[DB] Error marking WA outbox sent: {err}"));
    }
}

pub fn mark_wa_outbox_sent(outbox_id: i64) {
    if let Ok(conn) = get_connection() {
        mark_wa_outbox_sent_with_conn(&conn, outbox_id);
    }
}

pub fn mark_wa_outbox_failed_with_conn(conn: &Connection, outbox_id: i64) {
    if let Err(err) = conn.execute(
        "UPDATE wa_outbox SET status = 'failed' WHERE id = ?1",
        params![outbox_id],
    ) {
        debug_manager::log_stderr(&format!("[DB] Error marking WA outbox failed: {err}"));
    }
}

pub fn mark_wa_outbox_failed(outbox_id: i64) {
    if let Ok(conn) = get_connection() {
        mark_wa_outbox_failed_with_conn(&conn, outbox_id);
    }
}

pub fn increment_wa_outbox_retry_with_conn(conn: &Connection, outbox_id: i64) {
    if let Err(err) = conn.execute(
        "UPDATE wa_outbox SET retry_count = retry_count + 1 WHERE id = ?1",
        params![outbox_id],
    ) {
        debug_manager::log_stderr(&format!("[DB] Error incrementing WA outbox retry: {err}"));
    }
}

pub fn increment_wa_outbox_retry(outbox_id: i64) {
    if let Ok(conn) = get_connection() {
        increment_wa_outbox_retry_with_conn(&conn, outbox_id);
    }
}

pub fn log_wa_sent_with_conn(conn: &Connection, machine: &str, event_type: &str, phone: &str) {
    let norm_phone = normalize_phone(phone).unwrap_or_else(|| phone.to_string());
    if let Err(err) = conn.execute(
        "INSERT INTO wa_sent_log (machine, event_type, phone, sent_at) VALUES (?1, ?2, ?3, ?4)",
        params![machine, event_type, encrypt_val(&norm_phone), now_datetime_str()],
    ) {
        debug_manager::log_stderr(&format!("[DB] Error logging WA sent: {err}"));
    }
}

pub fn log_wa_sent(machine: &str, event_type: &str, phone: &str) {
    if let Ok(conn) = get_connection() {
        log_wa_sent_with_conn(&conn, machine, event_type, phone);
    }
}

pub fn has_wa_been_sent_with_conn(
    conn: &Connection,
    machine: &str,
    event_type: &str,
    phone: &str,
    cooldown_seconds: i64,
) -> bool {
    let norm_phone = normalize_phone(phone).unwrap_or_else(|| phone.to_string());
    let cutoff = (Local::now().naive_local() - ChronoDuration::seconds(cooldown_seconds))
        .format(DATETIME_FMT)
        .to_string();
    conn.query_row(
        "SELECT COUNT(*) FROM wa_sent_log WHERE machine = ?1 AND event_type = ?2 AND phone = ?3 AND sent_at > ?4",
        params![machine, event_type, encrypt_val(&norm_phone), cutoff],
        |r| r.get::<_, i64>(0),
    )
    .map(|count| count > 0)
    .unwrap_or(false)
}

pub fn has_wa_been_sent(machine: &str, event_type: &str, phone: &str, cooldown_seconds: i64) -> bool {
    get_connection()
        .ok()
        .map(|conn| has_wa_been_sent_with_conn(&conn, machine, event_type, phone, cooldown_seconds))
        .unwrap_or(false)
}

pub fn has_phone_received_event_recently_with_conn(
    conn: &Connection,
    phone: &str,
    event_type: &str,
    cooldown_seconds: i64,
) -> bool {
    let Some(norm_phone) = normalize_phone(phone) else {
        return false;
    };
    let cutoff = (Local::now().naive_local() - ChronoDuration::seconds(cooldown_seconds))
        .format(DATETIME_FMT)
        .to_string();
    conn.query_row(
        "SELECT COUNT(*) FROM wa_sent_log WHERE event_type = ?1 AND phone = ?2 AND sent_at > ?3",
        params![event_type, encrypt_val(&norm_phone), cutoff],
        |r| r.get::<_, i64>(0),
    )
    .map(|count| count > 0)
    .unwrap_or(false)
}

pub fn has_phone_received_event_recently(
    phone: &str,
    event_type: &str,
    cooldown_seconds: i64,
) -> bool {
    get_connection()
        .ok()
        .map(|conn| {
            has_phone_received_event_recently_with_conn(&conn, phone, event_type, cooldown_seconds)
        })
        .unwrap_or(false)
}

pub fn mark_order_wa_completion_sent_with_conn(conn: &Connection, order_id: i64) {
    if order_id <= 0 {
        return;
    }
    match conn.execute(
        "UPDATE orders SET wa_completion_sent = 1 WHERE id = ?1",
        params![order_id],
    ) {
        Ok(_) => debug_manager::log_stdout(&format!(
            "[DB] Marked order {order_id} as wa_completion_sent = 1"
        )),
        Err(err) => {
            debug_manager::log_stderr(&format!("[DB] Error marking order wa_completion_sent: {err}"))
        }
    }
}

pub fn mark_order_wa_completion_sent(order_id: i64) {
    if order_id <= 0 {
        return;
    }
    if let Ok(conn) = get_connection() {
        mark_order_wa_completion_sent_with_conn(&conn, order_id);
    }
}

pub fn is_order_wa_completion_sent_with_conn(conn: &Connection, order_id: i64) -> bool {
    if order_id <= 0 {
        return false;
    }
    conn.query_row(
        "SELECT wa_completion_sent FROM orders WHERE id = ?1",
        params![order_id],
        |r| r.get::<_, Option<i64>>(0),
    )
    .optional()
    .ok()
    .flatten()
    .flatten()
        == Some(1)
}

pub fn is_order_wa_completion_sent(order_id: i64) -> bool {
    if order_id <= 0 {
        return false;
    }
    get_connection()
        .ok()
        .map(|conn| is_order_wa_completion_sent_with_conn(&conn, order_id))
        .unwrap_or(false)
}

// Machines CRUD & wash sequence

/// Extracts the last positive integer embedded in a machine name for natural numeric tie-breaking
/// (matching Python `nums[-1]` and Flutter `matches.last`, e.g. `"LG 10kg #2"` -> `2`, `"Mesin Cuci 10"` -> `10`).
/// Returns `i64::MAX` if no number is found.
fn extract_machine_number(name: &str) -> i64 {
    let mut last_num: Option<i64> = None;
    let mut digits = String::new();
    for ch in name.chars() {
        if ch.is_ascii_digit() {
            digits.push(ch);
        } else if !digits.is_empty() {
            if let Ok(n) = digits.parse::<i64>() {
                last_num = Some(n);
            }
            digits.clear();
        }
    }
    if !digits.is_empty() {
        if let Ok(n) = digits.parse::<i64>() {
            last_num = Some(n);
        }
    }
    last_num.unwrap_or(i64::MAX)
}

pub fn machine_sort_key(m: &MachineRecord) -> (i64, i64, String, i64) {
    (
        m.sort_order,
        extract_machine_number(&m.name),
        m.name.trim().to_lowercase(),
        m.id,
    )
}

pub fn get_all_machines_with_conn(conn: &Connection) -> Vec<MachineRecord> {
    let has_mtype = machines_has_column(conn, "machine_type");
    let has_ext = machines_has_column(conn, "external_id");
    let has_provider = machines_has_column(conn, "provider");
    let has_active = machines_has_column(conn, "is_active");

    let mtype_expr = if has_mtype {
        "COALESCE(NULLIF(TRIM(machine_type), ''), key)"
    } else {
        "key"
    };
    let ext_expr = if has_ext { "external_id" } else { "NULL" };
    let prov_expr = if has_provider {
        "COALESCE(NULLIF(TRIM(provider), ''), 'manual')"
    } else {
        "'manual'"
    };
    let active_expr = if has_active {
        "COALESCE(is_active, 1)"
    } else {
        "1"
    };
    let where_clause = if has_active {
        " WHERE COALESCE(is_active, 1) != 0"
    } else {
        ""
    };

    let sql = format!(
        "SELECT id, name, url, key, {mtype_expr} AS machine_type, \
         COALESCE(sort_order, 0) AS sort_order, created_at, \
         {ext_expr} AS external_id, {prov_expr} AS provider, {active_expr} AS is_active \
         FROM machines{where_clause}"
    );
    let Ok(mut stmt) = conn.prepare(&sql) else {
        return Vec::new();
    };
    let Ok(rows) = stmt.query_map([], |row| {
        let name: String = row.get("name")?;
        let key: String = row.get("key")?;
        let raw_mtype: String = row.get("machine_type").unwrap_or_default();
        let external_id: Option<String> = row
            .get::<_, Option<String>>("external_id")
            .unwrap_or(None)
            .filter(|s| !s.trim().is_empty());
        let provider: String = row
            .get::<_, String>("provider")
            .unwrap_or_else(|_| "manual".to_string());
        let is_active: i64 = row.get("is_active").unwrap_or(1);

        // Trust explicit machine_type/key (especially cloud deviceType from lg_thinq)
        // before falling back to display-name keywords.
        let machine_type = if raw_mtype.eq_ignore_ascii_case("pengering")
            || key.eq_ignore_ascii_case("pengering")
        {
            "pengering".to_string()
        } else if raw_mtype.eq_ignore_ascii_case("cuci")
            || key.eq_ignore_ascii_case("cuci")
        {
            "cuci".to_string()
        } else if crate::app::utils::contains_dryer_keyword(&name) {
            "pengering".to_string()
        } else {
            "cuci".to_string()
        };
        Ok(MachineRecord {
            id: row.get("id")?,
            name,
            url: row.get("url")?,
            key,
            machine_type,
            sort_order: row.get("sort_order")?,
            created_at: row.get("created_at")?,
            external_id,
            provider,
            is_active: is_active != 0,
        })
    }) else {
        return Vec::new();
    };
    let mut list: Vec<MachineRecord> = rows.filter_map(Result::ok).collect();
    list.sort_by_key(machine_sort_key);
    list
}

fn short_ext_suffix(id: &str) -> String {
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

/// Synchronizes LG ThinQ cloud devices `(external_id, alias, device_type)` into `machines`.
/// Matches by immutable `(provider='lg_thinq', external_id)` first so renames preserve `id` & `sort_order`,
/// preserves user-customized POS display names (`name != url`), disambiguates duplicate cloud aliases,
/// binds legacy rows without `external_id` once when URL/name matches, inserts new devices,
/// and soft-disables removed `lg_thinq` rows (`is_active = 0`) instead of deleting history.
pub fn sync_thinq_machines_with_conn(
    conn: &Connection,
    devices: &[(&str, &str, &str)],
) -> usize {
    if devices.is_empty() {
        return 0;
    }
    let has_table = conn
        .query_row(
            "SELECT name FROM sqlite_master WHERE type='table' AND name='machines'",
            [],
            |r| r.get::<_, String>(0),
        )
        .is_ok();
    if !has_table {
        return 0;
    }

    let has_mtype = machines_has_column(conn, "machine_type");
    let has_sort = machines_has_column(conn, "sort_order");
    let has_ext = machines_has_column(conn, "external_id");
    let has_provider = machines_has_column(conn, "provider");
    let has_active = machines_has_column(conn, "is_active");

    let created_at = now_datetime_str();
    let incoming_ids: std::collections::HashSet<String> = devices
        .iter()
        .map(|(raw_id, _, _)| raw_id.trim().to_string())
        .filter(|s| !s.is_empty())
        .collect();

    let all_existing: Vec<(i64, String, String)> = conn
        .prepare("SELECT id, name, url FROM machines")
        .ok()
        .and_then(|mut st| {
            st.query_map([], |r| Ok((r.get(0)?, r.get(1)?, r.get(2)?)))
                .ok()
                .map(|it| it.filter_map(Result::ok).collect())
        })
        .unwrap_or_default();
    let has_active_timers = conn
        .query_row(
            "SELECT name FROM sqlite_master WHERE type='table' AND name='active_timers'",
            [],
            |r| r.get::<_, String>(0),
        )
        .is_ok();
    let is_row_occupied = |row_name: &str| -> bool {
        if !has_active_timers || row_name.trim().is_empty() {
            return false;
        }
        let entity_key = row_name.trim().replace(' ', "_");
        conn.query_row(
            "SELECT COUNT(*) FROM active_timers WHERE LOWER(entity_id) = LOWER(?1) OR LOWER(entity_id) = LOWER(?2)",
            params![entity_key, row_name.trim()],
            |r| r.get::<_, i64>(0),
        )
        .unwrap_or(0)
            > 0
    };
    let canonical_key = |s: &str| -> String { s.trim().replace(' ', "_").to_lowercase() };

    // Pre-pass: if two idle lg_thinq rows swapped cloud aliases (e.g. Mesin Cuci 1 <-> Mesin Cuci 2),
    // temporarily park their names so the main loop assigns clean swapped names without permanent `(suffix)` scars.
    if has_ext && has_provider && devices.len() >= 2 {
        let mut incoming_by_ext: std::collections::HashMap<String, String> =
            std::collections::HashMap::new();
        for (raw_id, raw_name, _) in devices {
            let eid = raw_id.trim();
            let cname = raw_name.trim();
            if !eid.is_empty() && !cname.is_empty() {
                incoming_by_ext.insert(eid.to_string(), cname.to_string());
            }
        }
        let existing_lg: Vec<(i64, String, String, String)> = conn
            .prepare(
                "SELECT id, name, url, external_id FROM machines \
                 WHERE provider = 'lg_thinq' AND external_id IS NOT NULL AND TRIM(external_id) <> ''",
            )
            .ok()
            .and_then(|mut st| {
                st.query_map([], |r| Ok((r.get(0)?, r.get(1)?, r.get(2)?, r.get(3)?)))
                    .ok()
                    .map(|it| it.filter_map(Result::ok).collect())
            })
            .unwrap_or_default();
        let mut to_park: Vec<(i64, String, String)> = Vec::new();
        for (mid, mname, murl, mext) in &existing_lg {
            let Some(new_cloud) = incoming_by_ext.get(mext.trim()) else {
                continue;
            };
            if canonical_key(mname) == canonical_key(new_cloud) {
                continue;
            }
            // Only auto-sync rename if user did NOT give a custom POS name AND row is idle.
            let suffix = short_ext_suffix(mext);
            let stripped_name = mname
                .trim()
                .strip_suffix(&format!(" ({suffix})"))
                .unwrap_or(mname.trim());
            let stripped_url = murl
                .trim()
                .strip_suffix(&format!("_{suffix}"))
                .unwrap_or(murl.trim());
            let is_custom = !murl.trim().is_empty()
                && murl.trim() != "-"
                && canonical_key(stripped_name) != canonical_key(stripped_url);
            if is_custom || is_row_occupied(mname) {
                continue;
            }
            // Park any idle non-custom row that is changing name AND either:
            //   (a) its target name is held by a peer that is also changing name (cyclic swap A<->B), OR
            //   (b) its current name is wanted by another peer in this batch (chain rename A->C, B->A).
            let is_swapping_or_blocking_peer = existing_lg.iter().any(|(oid, oname, ourl, oext)| {
                if *oid == *mid || is_row_occupied(oname) {
                    return false;
                }
                let Some(p_new) = incoming_by_ext.get(oext.trim()) else {
                    return false;
                };
                let o_suffix = short_ext_suffix(oext);
                let o_strip_name = oname.trim().strip_suffix(&format!(" ({o_suffix})")).unwrap_or(oname.trim());
                let o_strip_url = ourl.trim().strip_suffix(&format!("_{o_suffix}")).unwrap_or(ourl.trim());
                let o_custom = !ourl.trim().is_empty()
                    && ourl.trim() != "-"
                    && canonical_key(o_strip_name) != canonical_key(o_strip_url);
                if o_custom {
                    return false;
                }
                (canonical_key(oname) == canonical_key(new_cloud) && canonical_key(p_new) != canonical_key(oname))
                    || canonical_key(p_new) == canonical_key(mname)
            });
            if is_swapping_or_blocking_peer {
                to_park.push((*mid, mname.clone(), murl.clone()));
            }
        }
        for (mid, _, _) in to_park {
            let tmp = format!("__lg_swap_tmp_{mid}__");
            let tmp_url = format!("__lg_swap_url_{mid}__");
            let _ = conn.execute(
                "UPDATE machines SET name = ?1, url = ?2 WHERE id = ?3",
                params![tmp, tmp_url, mid],
            );
        }
    }

    let all_existing_now: Vec<(i64, String, String)> = conn
        .prepare("SELECT id, name, url FROM machines")
        .ok()
        .and_then(|mut st| {
            st.query_map([], |r| Ok((r.get(0)?, r.get(1)?, r.get(2)?)))
                .ok()
                .map(|it| it.filter_map(Result::ok).collect())
        })
        .unwrap_or(all_existing);
    let mut used_names_lc: std::collections::HashMap<String, i64> = all_existing_now
        .iter()
        .map(|(id, name, _)| (canonical_key(name), *id))
        .collect();
    let mut used_urls_lc: std::collections::HashMap<String, i64> = all_existing_now
        .iter()
        .map(|(id, _, url)| (canonical_key(url), *id))
        .collect();
    let mut consumed_row_ids: std::collections::HashSet<i64> = std::collections::HashSet::new();
    let mut seen_ids = std::collections::HashSet::new();
    let mut changed = 0usize;

    for (raw_id, raw_name, raw_type) in devices {
        let ext_id = raw_id.trim();
        let cloud_name = raw_name.trim();
        if cloud_name.is_empty() {
            continue;
        }
        let target_url = cloud_name.replace(' ', "_");
        let eff_type = classify_lg_device_type(raw_type, cloud_name);
        let has_valid_ext = has_ext && has_provider && !ext_id.is_empty();
        if has_valid_ext {
            seen_ids.insert(ext_id.to_string());
        }

        // 1. Primary match: immutable (provider = 'lg_thinq', external_id)
        let matched_by_ext: Option<(i64, String, String)> = if has_valid_ext {
            conn.query_row(
                "SELECT id, name, url FROM machines WHERE provider = 'lg_thinq' AND external_id = ?1 LIMIT 1",
                params![ext_id],
                |r| Ok((r.get(0)?, r.get(1)?, r.get(2)?)),
            )
            .optional()
            .ok()
            .flatten()
        } else {
            None
        };

        // 2. Fallback match ONCE for legacy unbound rows or stale LG account rows by name FIRST, then url.
        //    NEVER hijack explicit manual rows (`provider='manual' && url='-'`) or opposite machine_type!
        let matched_row: Option<(i64, String, String)> = matched_by_ext.or_else(|| {
            let candidates: Vec<(i64, String, String, Option<String>, String, String)> = if has_ext && has_provider && has_mtype {
                conn.prepare(
                    "SELECT id, name, url, external_id, COALESCE(provider, 'manual'), COALESCE(NULLIF(machine_type, ''), COALESCE(key, 'cuci')) \
                     FROM machines WHERE LOWER(url) = LOWER(?1) OR LOWER(name) = LOWER(?2) OR LOWER(REPLACE(TRIM(name), ' ', '_')) = LOWER(?1)",
                )
                .ok()
                .and_then(|mut st| {
                    st.query_map(params![target_url, cloud_name], |r| {
                        Ok((r.get(0)?, r.get(1)?, r.get(2)?, r.get(3)?, r.get(4)?, r.get(5)?))
                    })
                    .ok()
                    .map(|it| it.filter_map(Result::ok).collect())
                })
                .unwrap_or_default()
            } else if has_ext && has_provider {
                conn.prepare(
                    "SELECT id, name, url, external_id, COALESCE(provider, 'manual'), COALESCE(key, 'cuci') FROM machines \
                     WHERE LOWER(url) = LOWER(?1) OR LOWER(name) = LOWER(?2)",
                )
                .ok()
                .and_then(|mut st| {
                    st.query_map(params![target_url, cloud_name], |r| {
                        Ok((r.get(0)?, r.get(1)?, r.get(2)?, r.get(3)?, r.get(4)?, r.get(5)?))
                    })
                    .ok()
                    .map(|it| it.filter_map(Result::ok).collect())
                })
                .unwrap_or_default()
            } else {
                conn.prepare("SELECT id, name, url, COALESCE(key, 'cuci') FROM machines WHERE LOWER(url) = LOWER(?1) OR LOWER(name) = LOWER(?2)")
                    .ok()
                    .and_then(|mut st| {
                        st.query_map(params![target_url, cloud_name], |r| {
                            Ok((r.get(0)?, r.get(1)?, r.get(2)?, None, "manual".to_string(), r.get(3)?))
                        })
                        .ok()
                        .map(|it| it.filter_map(Result::ok).collect())
                    })
                    .unwrap_or_default()
            };
            let is_eligible = |(cid, _, curl, cext, cprov, cmtype): &(i64, String, String, Option<String>, String, String)| -> bool {
                if consumed_row_ids.contains(cid) {
                    return false;
                }
                let ce = cext.as_deref().map(str::trim).unwrap_or("");
                let explicit_manual = cprov.eq_ignore_ascii_case("manual")
                    && (curl.trim() == "-" || curl.trim().is_empty())
                    && ce.is_empty();
                if explicit_manual || cprov.eq_ignore_ascii_case("tuya") {
                    return false;
                }
                let cm_is_dryer = cmtype.eq_ignore_ascii_case("pengering") || cmtype.eq_ignore_ascii_case("kering");
                let eff_is_dryer = eff_type == "pengering";
                if cm_is_dryer != eff_is_dryer {
                    return false;
                }
                let is_unbound = ce.is_empty();
                let is_stale_lg =
                    cprov.eq_ignore_ascii_case("lg_thinq") && !ce.is_empty() && !incoming_ids.contains(ce);
                is_unbound || is_stale_lg
            };
            let target_canon = canonical_key(cloud_name);
            candidates
                .iter()
                .find(|row| is_eligible(row) && canonical_key(&row.1) == target_canon)
                .or_else(|| {
                    candidates
                        .iter()
                        .find(|row| is_eligible(row) && canonical_key(&row.2) == target_canon)
                })
                .map(|(cid, cname, curl, _, _, _)| (*cid, cname.clone(), curl.clone()))
        });

        if let Some((mid, existing_name, existing_url)) = matched_row {
            consumed_row_ids.insert(mid);
            let occupied = is_row_occupied(&existing_name);
            let is_parked_swap = existing_name.starts_with("__lg_swap_tmp_");

            // Preserve custom POS display name if user explicitly renamed it in Edit Mesin,
            // while recognizing auto-disambiguated duplicate suffixes ` (xxxx)` / `_xxxx` as synced names.
            let suffix = short_ext_suffix(ext_id);
            let stripped_existing_name = existing_name
                .trim()
                .strip_suffix(&format!(" ({suffix})"))
                .unwrap_or(existing_name.trim());
            let stripped_existing_url = existing_url
                .trim()
                .strip_suffix(&format!("_{suffix}"))
                .unwrap_or(existing_url.trim());
            let has_custom_pos_name = !is_parked_swap
                && !existing_url.trim().is_empty()
                && existing_url.trim() != "-"
                && canonical_key(stripped_existing_name) != canonical_key(stripped_existing_url);

            let (next_name, next_url) = if occupied || has_custom_pos_name {
                // Keep active/custom display name untouched; preserve disambiguated url if another row owns base target_url
                let url_taken = used_urls_lc
                    .get(&canonical_key(&target_url))
                    .map(|&owner| owner != mid)
                    .unwrap_or(false);
                let safe_url = if url_taken {
                    format!("{target_url}_{suffix}")
                } else {
                    target_url.clone()
                };
                (existing_name.clone(), safe_url)
            } else {
                let mut cand = cloud_name.to_string();
                let mut cand_url = target_url.clone();
                let name_taken = used_names_lc
                    .get(&canonical_key(&cand))
                    .map(|&owner| owner != mid)
                    .unwrap_or(false);
                let url_taken = used_urls_lc
                    .get(&canonical_key(&cand_url))
                    .map(|&owner| owner != mid)
                    .unwrap_or(false);
                if name_taken || url_taken {
                    cand = format!("{cloud_name} ({suffix})");
                    cand_url = format!("{target_url}_{suffix}");
                    let mut counter = 2u32;
                    while used_names_lc
                        .get(&canonical_key(&cand))
                        .map(|&owner| owner != mid)
                        .unwrap_or(false)
                        || used_urls_lc
                            .get(&canonical_key(&cand_url))
                            .map(|&owner| owner != mid)
                            .unwrap_or(false)
                    {
                        cand = format!("{cloud_name} ({suffix}-{counter})");
                        cand_url = format!("{target_url}_{suffix}_{counter}");
                        counter += 1;
                    }
                }
                (cand, cand_url)
            };

            // Skip no-op UPDATE & dirty write when every synced column already matches SQLite.
            let is_unchanged = {
                let row_key: String = conn
                    .query_row("SELECT COALESCE(key, '') FROM machines WHERE id = ?1", params![mid], |r| r.get(0))
                    .unwrap_or_default();
                let row_mtype: String = if has_mtype {
                    conn.query_row("SELECT COALESCE(machine_type, '') FROM machines WHERE id = ?1", params![mid], |r| r.get(0))
                        .unwrap_or_default()
                } else {
                    eff_type.to_string()
                };
                let (row_ext, row_prov): (String, String) = if has_ext && has_provider {
                    conn.query_row(
                        "SELECT COALESCE(external_id, ''), COALESCE(provider, '') FROM machines WHERE id = ?1",
                        params![mid],
                        |r| Ok((r.get(0)?, r.get(1)?)),
                    )
                    .unwrap_or_default()
                } else {
                    (ext_id.to_string(), "lg_thinq".to_string())
                };
                let row_active: i64 = if has_active {
                    conn.query_row(
                        "SELECT COALESCE(is_active, 1) FROM machines WHERE id = ?1",
                        params![mid],
                        |r| r.get(0),
                    )
                    .unwrap_or(1)
                } else {
                    1
                };
                existing_name == next_name
                    && existing_url == next_url
                    && row_key == eff_type
                    && (!has_mtype || row_mtype == eff_type)
                    && (!(has_ext && has_provider) || (row_ext == ext_id && row_prov == "lg_thinq"))
                    && (!has_active || row_active == 1)
            };

            if is_unchanged {
                used_names_lc.insert(canonical_key(&next_name), mid);
                used_urls_lc.insert(canonical_key(&next_url), mid);
                continue;
            }

            let res = match (has_mtype, has_ext && has_provider, has_active) {
                (true, true, true) => conn.execute(
                    "UPDATE machines SET name = ?1, url = ?2, key = ?3, machine_type = ?4, \
                     external_id = NULLIF(?5, ''), provider = 'lg_thinq', is_active = 1 WHERE id = ?6",
                    params![next_name, next_url, eff_type, eff_type, ext_id, mid],
                ),
                (true, true, false) => conn.execute(
                    "UPDATE machines SET name = ?1, url = ?2, key = ?3, machine_type = ?4, \
                     external_id = NULLIF(?5, ''), provider = 'lg_thinq' WHERE id = ?6",
                    params![next_name, next_url, eff_type, eff_type, ext_id, mid],
                ),
                (true, false, _) => conn.execute(
                    "UPDATE machines SET name = ?1, url = ?2, key = ?3, machine_type = ?4 WHERE id = ?5",
                    params![next_name, next_url, eff_type, eff_type, mid],
                ),
                (false, _, _) => conn.execute(
                    "UPDATE machines SET name = ?1, url = ?2, key = ?3 WHERE id = ?4",
                    params![next_name, next_url, eff_type, mid],
                ),
            };
            match res {
                Ok(_) => {
                    used_names_lc.remove(&canonical_key(&existing_name));
                    used_names_lc.insert(canonical_key(&next_name), mid);
                    used_urls_lc.remove(&canonical_key(&existing_url));
                    used_urls_lc.insert(canonical_key(&next_url), mid);
                    changed += 1;
                }
                Err(err) => debug_manager::log_stderr(&format!(
                    "[LG] Error updating synced machine {cloud_name} (id={mid}): {err}"
                )),
            }
        } else {
            let mut final_name = cloud_name.to_string();
            let mut final_url = target_url.clone();
            if used_names_lc.contains_key(&canonical_key(&final_name))
                || used_urls_lc.contains_key(&canonical_key(&final_url))
            {
                let suffix = short_ext_suffix(ext_id);
                final_name = format!("{cloud_name} ({suffix})");
                final_url = format!("{target_url}_{suffix}");
                let mut counter = 2u32;
                while used_names_lc.contains_key(&canonical_key(&final_name))
                    || used_urls_lc.contains_key(&canonical_key(&final_url))
                {
                    final_name = format!("{cloud_name} ({suffix}-{counter})");
                    final_url = format!("{target_url}_{suffix}_{counter}");
                    counter += 1;
                }
            }

            let next_sort: i64 = if has_sort {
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
            let res = match (has_mtype, has_sort, has_ext && has_provider, has_active) {
                (true, true, true, true) => conn.execute(
                    "INSERT INTO machines (machine_type, name, url, key, sort_order, external_id, provider, is_active, created_at) \
                     VALUES (?1, ?2, ?3, ?4, ?5, NULLIF(?6, ''), 'lg_thinq', 1, ?7)",
                    params![eff_type, final_name, final_url, eff_type, next_sort, ext_id, created_at],
                ),
                (true, false, true, true) => conn.execute(
                    "INSERT INTO machines (machine_type, name, url, key, external_id, provider, is_active, created_at) \
                     VALUES (?1, ?2, ?3, ?4, NULLIF(?5, ''), 'lg_thinq', 1, ?6)",
                    params![eff_type, final_name, final_url, eff_type, ext_id, created_at],
                ),
                (true, true, _, _) => conn.execute(
                    "INSERT INTO machines (machine_type, name, url, key, sort_order, created_at) \
                     VALUES (?1, ?2, ?3, ?4, ?5, ?6)",
                    params![eff_type, final_name, final_url, eff_type, next_sort, created_at],
                ),
                (true, false, _, _) => conn.execute(
                    "INSERT INTO machines (machine_type, name, url, key, created_at) \
                     VALUES (?1, ?2, ?3, ?4, ?5)",
                    params![eff_type, final_name, final_url, eff_type, created_at],
                ),
                (false, _, _, _) => conn.execute(
                    "INSERT INTO machines (name, url, key, created_at) VALUES (?1, ?2, ?3, ?4)",
                    params![final_name, final_url, eff_type, created_at],
                ),
            };
            match res {
                Ok(_) => {
                    let new_id = conn.last_insert_rowid();
                    consumed_row_ids.insert(new_id);
                    used_names_lc.insert(canonical_key(&final_name), new_id);
                    used_urls_lc.insert(canonical_key(&final_url), new_id);
                    changed += 1;
                    debug_manager::log_stdout(&format!(
                        "[LG] Auto-registered new machine in DB: {final_name} ({final_url}, type: {eff_type}, id: {ext_id})"
                    ));
                }
                Err(err) => debug_manager::log_stderr(&format!(
                    "[LG] Error auto-registering machine {final_name}: {err}"
                )),
            }
        }
    }

    // 3. Soft-disable previously bound lg_thinq machines absent from the live API response
    //    (keeps historical rows & foreign keys intact instead of deleting them, and NEVER
    //    soft-disables a washer that currently has an active customer session in `active_timers`).
    if has_ext && has_provider && has_active && !seen_ids.is_empty() {
        let has_active_timers = conn
            .query_row(
                "SELECT name FROM sqlite_master WHERE type='table' AND name='active_timers'",
                [],
                |r| r.get::<_, String>(0),
            )
            .is_ok();
        let bound_rows: Vec<(i64, String, String)> = conn
            .prepare(
                "SELECT id, name, external_id FROM machines \
                 WHERE provider = 'lg_thinq' AND external_id IS NOT NULL AND TRIM(external_id) <> '' \
                 AND COALESCE(is_active, 1) != 0",
            )
            .ok()
            .and_then(|mut st| {
                st.query_map([], |r| Ok((r.get(0)?, r.get(1)?, r.get(2)?)))
                    .ok()
                    .map(|it| it.filter_map(Result::ok).collect())
            })
            .unwrap_or_default();
        for (bid, bname, bext) in bound_rows {
            if !seen_ids.contains(&bext) {
                if has_active_timers {
                    let entity_key = bname.trim().replace(' ', "_");
                    let occupied: i64 = conn
                        .query_row(
                            "SELECT COUNT(*) FROM active_timers WHERE LOWER(entity_id) = LOWER(?1) OR LOWER(entity_id) = LOWER(?2)",
                            params![entity_key, bname.trim()],
                            |r| r.get(0),
                        )
                        .unwrap_or(0);
                    if occupied > 0 {
                        debug_manager::log_stdout(&format!(
                            "[LG] Skipping soft-disable for occupied ThinQ machine '{bname}' (id={bid}, external_id={bext})"
                        ));
                        continue;
                    }
                }
                let _ = conn.execute("UPDATE machines SET is_active = 0 WHERE id = ?1", params![bid]);
                changed += 1;
                debug_manager::log_stdout(&format!(
                    "[LG] Soft-disabled missing ThinQ machine id={bid} (external_id={bext})"
                ));
            }
        }
    }

    changed
}

pub fn get_all_machines() -> Vec<MachineRecord> {
    match get_connection() {
        Ok(conn) => get_all_machines_with_conn(&conn),
        Err(err) => {
            debug_manager::log_stderr(&format!("[DB] Error fetching machines: {err}"));
            Vec::new()
        }
    }
}

pub fn save_machine_with_meta_with_conn(
    conn: &Connection,
    name: &str,
    url: &str,
    key: &str,
    machine_id: Option<i64>,
    provider: Option<&str>,
    external_id: Option<&str>,
) -> bool {
    let created_at = now_datetime_str();
    let has_mtype = machines_has_column(conn, "machine_type");
    let has_ext = machines_has_column(conn, "external_id");
    let has_provider = machines_has_column(conn, "provider");
    let has_active = machines_has_column(conn, "is_active");
    let infer_new_mtype = || {
        if key.eq_ignore_ascii_case("pengering") || crate::app::utils::contains_dryer_keyword(name)
        {
            "pengering".to_string()
        } else {
            "cuci".to_string()
        }
    };
    let resolve_existing_mtype = |existing_type: Option<String>| -> String {
        if key.eq_ignore_ascii_case("pengering") {
            "pengering".to_string()
        } else if key.eq_ignore_ascii_case("cuci") {
            "cuci".to_string()
        } else if let Some(prev) = existing_type.filter(|s| !s.trim().is_empty()) {
            prev
        } else {
            infer_new_mtype()
        }
    };

    let clean_provider = provider.map(str::trim).filter(|s| !s.is_empty());
    let clean_ext_id = external_id.map(str::trim);

    let res = if let Some(mid) = machine_id {
        let existing_mtype: Option<String> = if has_mtype {
            conn.query_row(
                "SELECT machine_type FROM machines WHERE id = ?1",
                params![mid],
                |r| r.get(0),
            )
            .optional()
            .ok()
            .flatten()
        } else {
            None
        };
        let eff_mtype = resolve_existing_mtype(existing_mtype);

        // Preserve existing provider/external_id when caller omits them (rename-only edits).
        let (existing_provider, existing_ext): (Option<String>, Option<String>) =
            if has_provider && has_ext {
                conn.query_row(
                    "SELECT provider, external_id FROM machines WHERE id = ?1",
                    params![mid],
                    |r| Ok((r.get(0)?, r.get(1)?)),
                )
                .optional()
                .ok()
                .flatten()
                .unwrap_or((None, None))
            } else {
                (None, None)
            };

        let prev_was_iot = existing_provider
            .as_deref()
            .map(|p| p.eq_ignore_ascii_case("tuya") || p.eq_ignore_ascii_case("lg_thinq"))
            .unwrap_or(false);
        let eff_provider = match clean_provider {
            Some(p) => p.to_string(),
            None => existing_provider
                .filter(|s| !s.trim().is_empty())
                .unwrap_or_else(|| "manual".to_string()),
        };
        let eff_ext: Option<String> = match clean_ext_id {
            Some("") => None,
            Some(id) => Some(id.to_string()),
            None if eff_provider.eq_ignore_ascii_case("manual") => None,
            None => existing_ext.filter(|s| !s.trim().is_empty()),
        };
        let switched_to_manual = clean_provider
            .map(|p| p.eq_ignore_ascii_case("manual"))
            .unwrap_or(false)
            && eff_ext.is_none()
            && (clean_ext_id == Some("") || prev_was_iot);
        let eff_url = if switched_to_manual { "-" } else { url };

        // If an inactive (soft-deleted) row already holds the target name or (provider, external_id),
        // archive/free it so UNIQUE(name) / idx_machines_provider_ext_id never fail with HTTP 500.
        if has_active {
            let name_canon = name.trim().replace(' ', "_");
            if let Ok(Some(inactive_id)) = conn
                .query_row(
                    "SELECT id FROM machines WHERE (LOWER(TRIM(name)) = LOWER(TRIM(?1)) OR LOWER(REPLACE(TRIM(name), ' ', '_')) = LOWER(?2)) AND id <> ?3 AND COALESCE(is_active, 1) = 0 LIMIT 1",
                    params![name, name_canon, mid],
                    |r| r.get::<_, i64>(0),
                )
                .optional()
            {
                let archived_name = format!("{name} (archived #{inactive_id})");
                let _ = conn.execute(
                    "UPDATE machines SET name = ?1 WHERE id = ?2",
                    params![archived_name, inactive_id],
                );
            }
            if has_provider && has_ext {
                if let Some(ref target_ext) = eff_ext {
                    let _ = conn.execute(
                        "UPDATE machines SET external_id = NULL WHERE LOWER(COALESCE(provider, '')) = LOWER(?1) AND external_id = ?2 AND id <> ?3 AND COALESCE(is_active, 1) = 0",
                        params![eff_provider, target_ext, mid],
                    );
                }
            }
        }

        match (has_mtype, has_provider && has_ext) {
            (true, true) => conn.execute(
                "UPDATE machines SET name = ?1, url = ?2, key = ?3, machine_type = ?4, provider = ?5, external_id = ?6 WHERE id = ?7",
                params![name, eff_url, key, eff_mtype, eff_provider, eff_ext, mid],
            ),
            (true, false) => conn.execute(
                "UPDATE machines SET name = ?1, url = ?2, key = ?3, machine_type = ?4 WHERE id = ?5",
                params![name, eff_url, key, eff_mtype, mid],
            ),
            (false, true) => conn.execute(
                "UPDATE machines SET name = ?1, url = ?2, key = ?3, provider = ?4, external_id = ?5 WHERE id = ?6",
                params![name, eff_url, key, eff_provider, eff_ext, mid],
            ),
            (false, false) => conn.execute(
                "UPDATE machines SET name = ?1, url = ?2, key = ?3 WHERE id = ?4",
                params![name, eff_url, key, mid],
            ),
        }
    } else {
        // Only match ACTIVE rows for legacy upsert-by-name; NEVER silently hijack an archived/soft-disabled row
        // (and free any archived row holding the same name or external_id so INSERT succeeds cleanly).
        let active_clause = if has_active {
            " AND COALESCE(is_active, 1) != 0"
        } else {
            ""
        };
        let existing: Option<(i64, Option<String>)> = if has_mtype {
            let sql = format!(
                "SELECT id, machine_type FROM machines WHERE LOWER(TRIM(name)) = LOWER(TRIM(?1)){active_clause}"
            );
            conn.query_row(&sql, params![name], |r| Ok((r.get(0)?, r.get(1)?)))
                .optional()
                .unwrap_or(None)
        } else {
            let sql = format!(
                "SELECT id FROM machines WHERE LOWER(TRIM(name)) = LOWER(TRIM(?1)){active_clause}"
            );
            conn.query_row(&sql, params![name], |r| Ok((r.get(0)?, None)))
                .optional()
                .unwrap_or(None)
        };

        if let Some((eid_row, existing_mtype)) = existing {
            let eff_mtype = resolve_existing_mtype(existing_mtype);
            let (existing_provider, existing_ext): (Option<String>, Option<String>) =
                if has_provider && has_ext {
                    conn.query_row(
                        "SELECT provider, external_id FROM machines WHERE id = ?1",
                        params![eid_row],
                        |r| Ok((r.get(0)?, r.get(1)?)),
                    )
                    .optional()
                    .ok()
                    .flatten()
                    .unwrap_or((None, None))
                } else {
                    (None, None)
                };
            let prev_was_iot = existing_provider
                .as_deref()
                .map(|p| p.eq_ignore_ascii_case("tuya") || p.eq_ignore_ascii_case("lg_thinq"))
                .unwrap_or(false);
            let eff_provider = match clean_provider {
                Some(p) => p.to_string(),
                None => existing_provider
                    .filter(|s| !s.trim().is_empty())
                    .unwrap_or_else(|| "manual".to_string()),
            };
            let eff_ext: Option<String> = match clean_ext_id {
                Some("") => None,
                Some(id) => Some(id.to_string()),
                None if eff_provider.eq_ignore_ascii_case("manual") => None,
                None => existing_ext.filter(|s| !s.trim().is_empty()),
            };
            let switched_to_manual = clean_provider
                .map(|p| p.eq_ignore_ascii_case("manual"))
                .unwrap_or(false)
                && eff_ext.is_none()
                && (clean_ext_id == Some("") || prev_was_iot);
            let eff_url = if switched_to_manual { "-" } else { url };
            if has_active && has_provider && has_ext {
                if let Some(ref target_ext) = eff_ext {
                    let _ = conn.execute(
                        "UPDATE machines SET external_id = NULL WHERE LOWER(COALESCE(provider, '')) = LOWER(?1) AND external_id = ?2 AND id <> ?3 AND COALESCE(is_active, 1) = 0",
                        params![eff_provider, target_ext, eid_row],
                    );
                }
            }
            match (has_mtype, has_provider && has_ext, has_active) {
                (true, true, true) => conn.execute(
                    "UPDATE machines SET url = ?1, key = ?2, machine_type = ?3, provider = ?4, external_id = ?5, is_active = 1 WHERE id = ?6",
                    params![eff_url, key, eff_mtype, eff_provider, eff_ext, eid_row],
                ),
                (true, true, false) => conn.execute(
                    "UPDATE machines SET url = ?1, key = ?2, machine_type = ?3, provider = ?4, external_id = ?5 WHERE id = ?6",
                    params![eff_url, key, eff_mtype, eff_provider, eff_ext, eid_row],
                ),
                (true, false, _) => conn.execute(
                    "UPDATE machines SET url = ?1, key = ?2, machine_type = ?3 WHERE id = ?4",
                    params![eff_url, key, eff_mtype, eid_row],
                ),
                (false, _, _) => conn.execute(
                    "UPDATE machines SET url = ?1, key = ?2 WHERE id = ?3",
                    params![eff_url, key, eid_row],
                ),
            }
        } else {
            let has_sort = machines_has_column(conn, "sort_order");
            let eff_mtype = infer_new_mtype();
            let eff_provider = clean_provider.unwrap_or_else(|| {
                if clean_ext_id.map(|s| !s.is_empty()).unwrap_or(false) {
                    "tuya"
                } else {
                    "manual"
                }
            });
            let eff_ext: Option<String> = clean_ext_id
                .filter(|s| !s.is_empty())
                .map(str::to_string);

            // Free any soft-disabled row holding the same name or (provider, external_id) before INSERT.
            if has_active {
                let name_canon = name.trim().replace(' ', "_");
                if let Ok(Some(inactive_id)) = conn
                    .query_row(
                        "SELECT id FROM machines WHERE (LOWER(TRIM(name)) = LOWER(TRIM(?1)) OR LOWER(REPLACE(TRIM(name), ' ', '_')) = LOWER(?2)) AND COALESCE(is_active, 1) = 0 LIMIT 1",
                        params![name, name_canon],
                        |r| r.get::<_, i64>(0),
                    )
                    .optional()
                {
                    let archived_name = format!("{name} (archived #{inactive_id})");
                    let _ = conn.execute(
                        "UPDATE machines SET name = ?1 WHERE id = ?2",
                        params![archived_name, inactive_id],
                    );
                }
                if has_provider && has_ext {
                    if let Some(ref target_ext) = eff_ext {
                        let _ = conn.execute(
                            "UPDATE machines SET external_id = NULL WHERE LOWER(COALESCE(provider, '')) = LOWER(?1) AND external_id = ?2 AND COALESCE(is_active, 1) = 0",
                            params![eff_provider, target_ext],
                        );
                    }
                }
            }

            let next_sort: i64 = if has_sort {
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
            match (has_mtype, has_sort, has_provider && has_ext, has_active) {
                (true, true, true, true) => conn.execute(
                    "INSERT INTO machines (machine_type, name, url, key, sort_order, provider, external_id, is_active, created_at) VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7, 1, ?8)",
                    params![eff_mtype, name, url, key, next_sort, eff_provider, eff_ext, created_at],
                ),
                (true, true, true, false) => conn.execute(
                    "INSERT INTO machines (machine_type, name, url, key, sort_order, provider, external_id, created_at) VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7, ?8)",
                    params![eff_mtype, name, url, key, next_sort, eff_provider, eff_ext, created_at],
                ),
                (true, false, true, true) => conn.execute(
                    "INSERT INTO machines (machine_type, name, url, key, provider, external_id, is_active, created_at) VALUES (?1, ?2, ?3, ?4, ?5, ?6, 1, ?7)",
                    params![eff_mtype, name, url, key, eff_provider, eff_ext, created_at],
                ),
                (true, false, true, false) => conn.execute(
                    "INSERT INTO machines (machine_type, name, url, key, provider, external_id, created_at) VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7)",
                    params![eff_mtype, name, url, key, eff_provider, eff_ext, created_at],
                ),
                (true, true, false, _) => conn.execute(
                    "INSERT INTO machines (machine_type, name, url, key, sort_order, created_at) VALUES (?1, ?2, ?3, ?4, ?5, ?6)",
                    params![eff_mtype, name, url, key, next_sort, created_at],
                ),
                (true, false, _, _) => conn.execute(
                    "INSERT INTO machines (machine_type, name, url, key, created_at) VALUES (?1, ?2, ?3, ?4, ?5)",
                    params![eff_mtype, name, url, key, created_at],
                ),
                (false, true, _, _) => conn.execute(
                    "INSERT INTO machines (name, url, key, sort_order, created_at) VALUES (?1, ?2, ?3, ?4, ?5)",
                    params![name, url, key, next_sort, created_at],
                ),
                (false, false, _, _) => conn.execute(
                    "INSERT INTO machines (name, url, key, created_at) VALUES (?1, ?2, ?3, ?4)",
                    params![name, url, key, created_at],
                ),
            }
        }
    };

    if let Err(err) = res {
        debug_manager::log_stderr(&format!("[DB] Error saving machine: {err}"));
        return false;
    }
    true
}

pub fn save_machine_with_meta(
    name: &str,
    url: &str,
    key: &str,
    machine_id: Option<i64>,
    provider: Option<&str>,
    external_id: Option<&str>,
) -> bool {
    match get_connection() {
        Ok(conn) => save_machine_with_meta_with_conn(
            &conn,
            name,
            url,
            key,
            machine_id,
            provider,
            external_id,
        ),
        Err(err) => {
            debug_manager::log_stderr(&format!(
                "[DB] Error opening connection for save_machine_with_meta: {err}"
            ));
            false
        }
    }
}

pub fn save_machine_with_conn(
    conn: &Connection,
    name: &str,
    url: &str,
    key: &str,
    machine_id: Option<i64>,
) -> bool {
    save_machine_with_meta_with_conn(conn, name, url, key, machine_id, None, None)
}

pub fn save_machine(name: &str, url: &str, key: &str, machine_id: Option<i64>) -> bool {
    save_machine_with_meta(name, url, key, machine_id, None, None)
}

/// Cancels at most one unstarted/latest active booking row (`Success`/`Sended`)
/// in `machine_usage_history` for `entity_id` when a booking expires cleanly.
/// Never touches rows if none match; returns number of updated rows (0 or 1).
pub fn cancel_latest_booking_usage_with_conn(
    conn: &Connection,
    entity_id: &str,
    customer_name: Option<&str>,
    order_id: Option<i64>,
) -> usize {
    let has_hist = conn
        .query_row(
            "SELECT name FROM sqlite_master WHERE type='table' AND name='machine_usage_history'",
            [],
            |r| r.get::<_, String>(0),
        )
        .is_ok();
    if !has_hist {
        return 0;
    }

    let ent_norm = entity_id.trim().replace(' ', "_");
    let ent_space = entity_id.trim().replace('_', " ");
    let has_active_col = machines_has_column(conn, "is_active");
    let active_filter = if has_active_col {
        " AND COALESCE(is_active, 1) != 0"
    } else {
        ""
    };

    // Strict 2-pass lookup: match active `machines.name` FIRST across all rows so swapped/renamed
    // rows never resolve to the wrong machine via stale `url`!
    let name_sql = format!(
        "SELECT id FROM machines WHERE (LOWER(REPLACE(TRIM(name), ' ', '_')) = LOWER(?1) OR LOWER(TRIM(name)) = LOWER(?2)){active_filter} LIMIT 1"
    );
    let url_sql = format!(
        "SELECT id FROM machines WHERE url <> '-' AND LOWER(REPLACE(TRIM(url), ' ', '_')) = LOWER(?1){active_filter} LIMIT 1"
    );
    let machine_id: Option<i64> = conn
        .query_row(&name_sql, params![ent_norm, ent_space], |r| r.get(0))
        .optional()
        .ok()
        .flatten()
        .or_else(|| {
            conn.query_row(&url_sql, params![ent_norm], |r| r.get(0))
                .optional()
                .ok()
                .flatten()
        });

    let clean_name = customer_name
        .map(str::trim)
        .filter(|s| !s.is_empty() && *s != "-");
    let valid_oid = order_id.filter(|&o| o > 0);

    let target_row_id: Option<i64> = if let Some(oid) = valid_oid {
        if let Some(mid) = machine_id {
            conn.query_row(
                "SELECT id FROM machine_usage_history \
                 WHERE order_id = ?1 \
                   AND (machine_id = ?2 OR LOWER(REPLACE(machine_name, ' ', '_')) = LOWER(?3)) \
                   AND status IN ('Success', 'Sended') \
                 ORDER BY id DESC LIMIT 1",
                params![oid, mid, ent_norm],
                |r| r.get(0),
            )
            .optional()
            .ok()
            .flatten()
        } else {
            conn.query_row(
                "SELECT id FROM machine_usage_history \
                 WHERE order_id = ?1 \
                   AND LOWER(REPLACE(machine_name, ' ', '_')) = LOWER(?2) \
                   AND status IN ('Success', 'Sended') \
                 ORDER BY id DESC LIMIT 1",
                params![oid, ent_norm],
                |r| r.get(0),
            )
            .optional()
            .ok()
            .flatten()
        }
    } else if let Some(cname) = clean_name {
        if let Some(mid) = machine_id {
            conn.query_row(
                "SELECT id FROM machine_usage_history \
                 WHERE LOWER(customer_name) = LOWER(?1) \
                   AND (machine_id = ?2 OR LOWER(REPLACE(machine_name, ' ', '_')) = LOWER(?3)) \
                   AND status IN ('Success', 'Sended') \
                 ORDER BY id DESC LIMIT 1",
                params![cname, mid, ent_norm],
                |r| r.get(0),
            )
            .optional()
            .ok()
            .flatten()
        } else {
            conn.query_row(
                "SELECT id FROM machine_usage_history \
                 WHERE LOWER(customer_name) = LOWER(?1) \
                   AND LOWER(REPLACE(machine_name, ' ', '_')) = LOWER(?2) \
                   AND status IN ('Success', 'Sended') \
                 ORDER BY id DESC LIMIT 1",
                params![cname, ent_norm],
                |r| r.get(0),
            )
            .optional()
            .ok()
            .flatten()
        }
    } else {
        None
    };

    let Some(hid) = target_row_id else {
        return 0;
    };

    match conn.execute(
        "UPDATE machine_usage_history \
         SET status = 'Cancelled', error_message = 'Booking expired (mesin tidak dinyalakan tepat waktu)' \
         WHERE id = ?1 AND status IN ('Success', 'Sended')",
        params![hid],
    ) {
        Ok(n) => {
            if n > 0 {
                debug_manager::log_stdout(&format!(
                    "[DB] Reverted expired booking usage row id={hid} for {entity_id} (order_id={valid_oid:?})"
                ));
            }
            n
        }
        Err(err) => {
            debug_manager::log_stderr(&format!(
                "[DB] Error reverting expired booking usage row id={hid}: {err}"
            ));
            0
        }
    }
}

pub fn cancel_latest_booking_usage(
    entity_id: &str,
    customer_name: Option<&str>,
    order_id: Option<i64>,
) -> usize {
    match get_connection() {
        Ok(conn) => cancel_latest_booking_usage_with_conn(&conn, entity_id, customer_name, order_id),
        Err(err) => {
            debug_manager::log_stderr(&format!(
                "[DB] Error opening DB for cancel_latest_booking_usage({entity_id}): {err}"
            ));
            0
        }
    }
}

pub fn delete_machine_with_conn(conn: &Connection, machine_id: i64) -> bool {
    match conn.execute("DELETE FROM machines WHERE id = ?1", params![machine_id]) {
        Ok(_) => true,
        Err(err) => {
            debug_manager::log_stderr(&format!("[DB] Error deleting machine: {err}"));
            false
        }
    }
}

pub fn delete_machine(machine_id: i64) -> bool {
    match get_connection() {
        Ok(conn) => delete_machine_with_conn(&conn, machine_id),
        Err(err) => {
            debug_manager::log_stderr(&format!(
                "[DB] Error opening connection for delete_machine: {err}"
            ));
            false
        }
    }
}

pub fn reorder_machines_with_conn(conn: &Connection, ids_list: &[i64]) -> bool {
    for (index, machine_id) in ids_list.iter().enumerate() {
        // 1-based sort_order matching Flutter & Python so new unsorted machines (0) vs ordered (>=1) are unambiguous.
        if let Err(err) = conn.execute(
            "UPDATE machines SET sort_order = ?1 WHERE id = ?2",
            params![(index + 1) as i64, machine_id],
        ) {
            debug_manager::log_stderr(&format!("[DB] Error reordering machines: {err}"));
            return false;
        }
    }
    true
}

pub fn reorder_machines(ids_list: &[i64]) -> bool {
    match get_connection() {
        Ok(conn) => reorder_machines_with_conn(&conn, ids_list),
        Err(err) => {
            debug_manager::log_stderr(&format!(
                "[DB] Error opening connection for reorder_machines: {err}"
            ));
            false
        }
    }
}

pub fn get_current_wash_sequence_with_conn(
    conn: &Connection,
    phone: Option<&str>,
    name: Option<&str>,
) -> i64 {
    let normalized_phone = phone.and_then(normalize_phone);
    let Ok(mut stmt) = conn.prepare(
        "SELECT id, customer_phone, customer_name FROM orders \
         WHERE LOWER(COALESCE(status, '')) NOT IN ('completed', 'finished', 'bypass clear', 'cancelled') \
         ORDER BY id DESC",
    ) else {
        return 1;
    };
    let Ok(rows) = stmt.query_map([], |row| {
        Ok((
            row.get::<_, i64>(0)?,
            row.get::<_, Option<String>>(1)?,
            row.get::<_, Option<String>>(2)?,
        ))
    }) else {
        return 1;
    };

    let mut active_order_id: Option<i64> = None;
    for item in rows.flatten() {
        let (oid, ophone_raw, oname_raw) = item;
        let dec_ophone = decrypt_opt(ophone_raw);
        let dec_oname = decrypt_opt(oname_raw);
        let row_norm_phone = dec_ophone.as_deref().and_then(normalize_phone);

        if let (Some(ref target_phone), Some(ref row_phone)) = (&normalized_phone, &row_norm_phone) {
            if row_phone == target_phone {
                active_order_id = Some(oid);
                break;
            } else {
                // Both sides have valid distinct phones -> different people sharing the same name.
                continue;
            }
        }
        if let (Some(n), Some(oname)) = (name, dec_oname.as_deref()) {
            let n_lower = n.trim().to_lowercase();
            let on_lower = oname.trim().to_lowercase();
            if on_lower == n_lower
                && !matches!(n_lower.as_str(), "pelanggan" | "guest" | "" | "-" | "unknown")
            {
                active_order_id = Some(oid);
                break;
            }
        }
    }

    let Some(order_id) = active_order_id else {
        return 1;
    };

    let current_runs: i64 = conn
        .query_row(
            "SELECT COUNT(*) FROM machine_usage_history \
             WHERE order_id = ?1 AND status IN ('Success', 'Bypass Clear')",
            params![order_id],
            |r| r.get(0),
        )
        .unwrap_or(0);
    current_runs.max(1)
}

pub fn get_current_wash_sequence(phone: Option<&str>, name: Option<&str>) -> i64 {
    match get_connection() {
        Ok(conn) => get_current_wash_sequence_with_conn(&conn, phone, name),
        Err(err) => {
            debug_manager::log_stderr(&format!("[DB] Error getting current wash sequence: {err}"));
            1
        }
    }
}

// Authentication & user management

fn constant_time_eq(a: &[u8], b: &[u8]) -> bool {
    if a.len() != b.len() {
        return false;
    }
    let mut diff = 0u8;
    for (x, y) in a.iter().zip(b.iter()) {
        diff |= x ^ y;
    }
    diff == 0
}

/// Hashes `password` using PBKDF2-HMAC-SHA256 matching Python's `"pbkdf2:sha256:100000$salt$hex"` format.
pub fn hash_password(password: &str) -> String {
    if password.is_empty() {
        return String::new();
    }
    let mut salt_bytes = [0u8; 16];
    rand::thread_rng().fill_bytes(&mut salt_bytes);
    let salt = hex::encode(salt_bytes);

    let mut derived = [0u8; 32];
    pbkdf2_hmac::<Sha256>(
        password.as_bytes(),
        salt.as_bytes(),
        PBKDF2_ITERATIONS,
        &mut derived,
    );
    let hash_hex = hex::encode(derived);
    format!("pbkdf2:sha256:{PBKDF2_ITERATIONS}${salt}${hash_hex}")
}

/// Verifies a password against a PBKDF2 hash or legacy plaintext password.
/// Returns `(is_valid, needs_upgrade)`.
pub fn verify_password(stored_password: &str, provided_password: &str) -> (bool, bool) {
    if stored_password.is_empty() || provided_password.is_empty() {
        return (false, false);
    }

    if stored_password.starts_with("pbkdf2:sha256:") {
        let parts: Vec<&str> = stored_password.split('$').collect();
        if parts.len() != 3 {
            return (false, false);
        }
        let Ok(iterations) = parts[0]
            .split(':')
            .nth(2)
            .unwrap_or_default()
            .parse::<u32>()
        else {
            return (false, false);
        };
        if iterations == 0 {
            return (false, false);
        }
        let salt = parts[1];
        let expected_hash = parts[2];

        let mut derived = [0u8; 32];
        pbkdf2_hmac::<Sha256>(
            provided_password.as_bytes(),
            salt.as_bytes(),
            iterations,
            &mut derived,
        );
        let computed_hex = hex::encode(derived);
        return (
            constant_time_eq(computed_hex.as_bytes(), expected_hash.as_bytes()),
            false,
        );
    }

    // Legacy plaintext triggers automatic PBKDF2 upgrade on successful login.
    if constant_time_eq(stored_password.as_bytes(), provided_password.as_bytes()) {
        (true, true)
    } else {
        (false, false)
    }
}

fn sign_token_payload(payload: &str) -> String {
    let mut mac = HmacSha256::new_from_slice(SECRET_KEY).expect("HMAC accepts any key length");
    mac.update(payload.as_bytes());
    hex::encode(mac.finalize().into_bytes())
}

/// Generates an HMAC-SHA256 signed URL-safe Base64 token valid for `expires_in_days` (default 30).
pub fn generate_auth_token(
    user_id: i64,
    username: &str,
    role: &str,
    expires_in_days: i64,
) -> String {
    let now_ts = Local::now().timestamp();
    let exp_ts = now_ts + (expires_in_days * 86_400);
    let payload_str = format!("{user_id}:{username}:{role}:{exp_ts}");
    let sig = sign_token_payload(&payload_str);
    let raw_token = format!("{payload_str}:{sig}");
    URL_SAFE.encode(raw_token.as_bytes())
}

/// Verifies a signed auth token (with optional `"Bearer "` prefix) and checks expiration.
pub fn verify_auth_token(token_str: &str) -> Option<AuthTokenClaims> {
    let trimmed = token_str.trim();
    if trimmed.is_empty() {
        return None;
    }
    let clean = trimmed
        .strip_prefix("Bearer ")
        .map(str::trim)
        .unwrap_or(trimmed);

    let decoded_bytes = URL_SAFE
        .decode(clean.as_bytes())
        .or_else(|_| URL_SAFE_NO_PAD.decode(clean.as_bytes()))
        .ok()?;
    let decoded = String::from_utf8(decoded_bytes).ok()?;
    let parts: Vec<&str> = decoded.split(':').collect();
    if parts.len() != 5 {
        return None;
    }

    let (user_id_str, username, role, exp_ts_str, sig) =
        (parts[0], parts[1], parts[2], parts[3], parts[4]);
    let payload_str = format!("{user_id_str}:{username}:{role}:{exp_ts_str}");
    let expected_sig = sign_token_payload(&payload_str);
    if !constant_time_eq(sig.as_bytes(), expected_sig.as_bytes()) {
        return None;
    }

    let exp_ts = exp_ts_str.parse::<i64>().ok()?;
    if exp_ts < Local::now().timestamp() {
        return None;
    }
    let user_id = user_id_str.parse::<i64>().ok()?;

    Some(AuthTokenClaims {
        user_id,
        username: username.to_string(),
        role: role.to_string(),
    })
}

pub fn verify_user_login_with_conn(
    conn: &Connection,
    username: &str,
    password: &str,
) -> Result<LoginUser, String> {
    if username.is_empty() || password.is_empty() {
        return Err("Username dan password tidak boleh kosong".to_string());
    }

    let row = conn
        .query_row(
            "SELECT id, username, password, role, is_active FROM users WHERE LOWER(username) = ?1 AND is_active = 1",
            params![username.trim().to_lowercase()],
            |r| {
                Ok((
                    r.get::<_, i64>(0)?,
                    r.get::<_, String>(1)?,
                    r.get::<_, String>(2)?,
                    r.get::<_, String>(3)?,
                    r.get::<_, i64>(4)?,
                ))
            },
        )
        .optional()
        .map_err(|e| e.to_string())?;

    let Some((id, db_username, stored_password, role, is_active)) = row else {
        return Err("Username atau password salah".to_string());
    };

    let (is_valid, needs_upgrade) = verify_password(&stored_password, password);
    if !is_valid {
        return Err("Username atau password salah".to_string());
    }

    if needs_upgrade {
        let new_hash = hash_password(password);
        if let Err(err) = conn.execute(
            "UPDATE users SET password = ?1 WHERE id = ?2",
            params![new_hash, id],
        ) {
            debug_manager::log_stderr(&format!("[Auth] Failed to upgrade password: {err}"));
        } else {
            debug_manager::log_stdout(&format!(
                "[Auth] Automatically upgraded legacy password to hash for user: {username}"
            ));
        }
    }

    let token = generate_auth_token(id, &db_username, &role, 30);
    Ok(LoginUser {
        id,
        username: db_username,
        role,
        is_active: is_active == 1,
        token,
    })
}

pub fn verify_user_login(username: &str, password: &str) -> Result<LoginUser, String> {
    let conn = get_connection().map_err(|e| e.to_string())?;
    verify_user_login_with_conn(&conn, username, password)
}

pub fn check_admin_exists_with_conn(conn: &Connection) -> bool {
    conn.query_row(
        "SELECT COUNT(*) FROM users WHERE role = 'admin' AND is_active = 1",
        [],
        |r| r.get::<_, i64>(0),
    )
    .map(|count| count > 0)
    .unwrap_or(false)
}

pub fn check_admin_exists() -> bool {
    get_connection()
        .ok()
        .map(|conn| check_admin_exists_with_conn(&conn))
        .unwrap_or(false)
}

pub fn create_initial_admin_with_conn(
    conn: &Connection,
    username: &str,
    password: &str,
) -> Result<LoginUser, String> {
    if username.is_empty() || password.is_empty() {
        return Err("Username dan password tidak boleh kosong".to_string());
    }
    if check_admin_exists_with_conn(conn) {
        return Err("Admin sudah terdaftar".to_string());
    }

    let clean_user = username.trim();
    let hashed = hash_password(password);
    let created_at = now_datetime_str();
    conn.execute(
        "INSERT INTO users (username, password, role, is_active, created_at) VALUES (?1, ?2, 'admin', 1, ?3)",
        params![clean_user, hashed, created_at],
    )
    .map_err(|e| e.to_string())?;

    let admin_id = conn.last_insert_rowid();
    let token = generate_auth_token(admin_id, clean_user, "admin", 30);
    Ok(LoginUser {
        id: admin_id,
        username: clean_user.to_string(),
        role: "admin".to_string(),
        is_active: true,
        token,
    })
}

pub fn create_initial_admin(username: &str, password: &str) -> Result<LoginUser, String> {
    let conn = get_connection().map_err(|e| e.to_string())?;
    create_initial_admin_with_conn(&conn, username, password)
}

pub fn create_user_account_with_conn(
    conn: &Connection,
    username: &str,
    password: &str,
    role: &str,
) -> Result<UserAccount, String> {
    if username.is_empty() || password.is_empty() {
        return Err("Username dan password tidak boleh kosong".to_string());
    }
    let clean_user = username.trim();
    let exists: Option<i64> = conn
        .query_row(
            "SELECT id FROM users WHERE LOWER(username) = ?1",
            params![clean_user.to_lowercase()],
            |r| r.get(0),
        )
        .optional()
        .map_err(|e| e.to_string())?;

    if exists.is_some() {
        return Err(format!("Username '{username}' sudah digunakan"));
    }

    let hashed = hash_password(password);
    let created_at = now_datetime_str();
    let final_role = if role.is_empty() { "user" } else { role };
    conn.execute(
        "INSERT INTO users (username, password, role, is_active, created_at) VALUES (?1, ?2, ?3, 1, ?4)",
        params![clean_user, hashed, final_role, created_at],
    )
    .map_err(|e| e.to_string())?;

    Ok(UserAccount {
        id: conn.last_insert_rowid(),
        username: clean_user.to_string(),
        role: final_role.to_string(),
        is_active: true,
    })
}

pub fn create_user_account(
    username: &str,
    password: &str,
    role: &str,
) -> Result<UserAccount, String> {
    let conn = get_connection().map_err(|e| e.to_string())?;
    create_user_account_with_conn(&conn, username, password, role)
}

pub fn verify_and_get_admin_with_conn(conn: &Connection, password: &str) -> Option<AdminUser> {
    if password.is_empty() {
        return None;
    }
    let Ok(mut stmt) = conn
        .prepare("SELECT id, username, password, role FROM users WHERE role = 'admin' AND is_active = 1")
    else {
        return None;
    };
    let Ok(rows) = stmt.query_map([], |r| {
        Ok((
            r.get::<_, i64>(0)?,
            r.get::<_, String>(1)?,
            r.get::<_, String>(2)?,
            r.get::<_, String>(3)?,
        ))
    }) else {
        return None;
    };

    for row in rows.flatten() {
        let (id, username, stored_pwd, role) = row;
        let (is_valid, needs_upgrade) = verify_password(&stored_pwd, password);
        if is_valid {
            if needs_upgrade {
                let new_hash = hash_password(password);
                let _ = conn.execute(
                    "UPDATE users SET password = ?1 WHERE id = ?2",
                    params![new_hash, id],
                );
            }
            return Some(AdminUser { id, username, role });
        }
    }
    None
}

pub fn verify_and_get_admin(password: &str) -> Option<AdminUser> {
    get_connection()
        .ok()
        .and_then(|conn| verify_and_get_admin_with_conn(&conn, password))
}

pub fn verify_admin_password_with_conn(conn: &Connection, password: &str) -> bool {
    verify_and_get_admin_with_conn(conn, password).is_some()
}

pub fn verify_admin_password(password: &str) -> bool {
    verify_and_get_admin(password).is_some()
}

pub fn change_user_password_with_conn(
    conn: &Connection,
    user_id: i64,
    old_password: &str,
    new_password: &str,
    is_admin_override: bool,
) -> Result<(), String> {
    if new_password.trim().len() < 4 {
        return Err("Password baru minimal 4 karakter".to_string());
    }

    let stored_pwd: Option<String> = conn
        .query_row(
            "SELECT password FROM users WHERE id = ?1",
            params![user_id],
            |r| r.get(0),
        )
        .optional()
        .map_err(|e| e.to_string())?;

    let Some(stored) = stored_pwd else {
        return Err("User tidak ditemukan".to_string());
    };

    if !is_admin_override {
        let (is_valid, _) = verify_password(&stored, old_password);
        if !is_valid {
            return Err("Password lama salah".to_string());
        }
    }

    let new_hash = hash_password(new_password);
    conn.execute(
        "UPDATE users SET password = ?1 WHERE id = ?2",
        params![new_hash, user_id],
    )
    .map_err(|e| e.to_string())?;
    Ok(())
}

pub fn change_user_password(
    user_id: i64,
    old_password: &str,
    new_password: &str,
    is_admin_override: bool,
) -> Result<(), String> {
    let conn = get_connection().map_err(|e| e.to_string())?;
    change_user_password_with_conn(&conn, user_id, old_password, new_password, is_admin_override)
}

pub fn get_all_active_users_with_conn(conn: &Connection) -> Vec<ActiveUser> {
    let Ok(mut stmt) = conn.prepare(
        "SELECT id, username, role, is_active, created_at FROM users WHERE is_active = 1 ORDER BY id ASC",
    ) else {
        return Vec::new();
    };
    let Ok(rows) = stmt.query_map([], |row| {
        Ok(ActiveUser {
            id: row.get("id")?,
            username: row.get("username")?,
            role: row.get("role")?,
            is_active: row.get("is_active")?,
            created_at: row.get("created_at")?,
        })
    }) else {
        return Vec::new();
    };
    rows.filter_map(Result::ok).collect()
}

pub fn get_all_active_users() -> Vec<ActiveUser> {
    match get_connection() {
        Ok(conn) => get_all_active_users_with_conn(&conn),
        Err(err) => {
            debug_manager::log_stderr(&format!("[Auth] Error getting users: {err}"));
            Vec::new()
        }
    }
}

// Coupon transfer

pub fn transfer_customer_coupons_backend_with_conn(
    conn: &Connection,
    from_customer_id: i64,
    to_customer_id: i64,
    amount: i64,
    password: &str,
    ip_address: Option<&str>,
) -> Result<CouponTransferResult, String> {
    let clean_pwd = password.trim();
    if clean_pwd.is_empty() {
        return Err("Password otorisasi admin wajib dimasukkan.".to_string());
    }
    let Some(admin_user) = verify_and_get_admin_with_conn(conn, clean_pwd) else {
        return Err("Password admin salah atau otorisasi ditolak.".to_string());
    };
    if from_customer_id == to_customer_id {
        return Err("Pelanggan sumber dan tujuan tidak boleh sama.".to_string());
    }
    if amount <= 0 {
        return Err("Jumlah kupon yang ditransfer harus minimal 1.".to_string());
    }

    conn.execute_batch("BEGIN IMMEDIATE")
        .map_err(|e| format!("Gagal mengeksekusi transfer di database: {e}"))?;

    let tx_result = (|| -> Result<CouponTransferResult, String> {
        let from_row = conn
            .query_row(
                "SELECT id, name, wash_count_active FROM customers WHERE id = ?1",
                params![from_customer_id],
                |r| {
                    Ok((
                        r.get::<_, String>(1)?,
                        r.get::<_, Option<i64>>(2)?.unwrap_or(0),
                    ))
                },
            )
            .optional()
            .map_err(|e| format!("Gagal mengeksekusi transfer di database: {e}"))?;

        let Some((raw_from_name, from_active)) = from_row else {
            return Err("Data pelanggan sumber tidak ditemukan.".to_string());
        };

        let to_row = conn
            .query_row(
                "SELECT id, name, wash_count_active FROM customers WHERE id = ?1",
                params![to_customer_id],
                |r| {
                    Ok((
                        r.get::<_, String>(1)?,
                        r.get::<_, Option<i64>>(2)?.unwrap_or(0),
                    ))
                },
            )
            .optional()
            .map_err(|e| format!("Gagal mengeksekusi transfer di database: {e}"))?;

        let Some((raw_to_name, to_active)) = to_row else {
            return Err("Data pelanggan tujuan tidak ditemukan.".to_string());
        };

        let from_name = decrypt_val(&raw_from_name);
        let to_name = decrypt_val(&raw_to_name);

        if from_active < amount {
            return Err(format!(
                "Kupon {from_name} tidak mencukupi (Tersedia: {from_active}, Ingin transfer: {amount})."
            ));
        }

        let new_from_active = from_active - amount;
        let new_to_active = to_active + amount;

        conn.execute(
            "UPDATE customers SET wash_count_active = ?1 WHERE id = ?2",
            params![new_from_active, from_customer_id],
        )
        .map_err(|e| format!("Gagal mengeksekusi transfer di database: {e}"))?;

        conn.execute(
            "UPDATE customers SET wash_count_active = ?1 WHERE id = ?2",
            params![new_to_active, to_customer_id],
        )
        .map_err(|e| format!("Gagal mengeksekusi transfer di database: {e}"))?;

        let now_str = now_datetime_str();
        let ip = ip_address.unwrap_or("127.0.0.1");
        conn.execute(
            "INSERT INTO coupon_transfer_logs
             (from_customer_id, from_customer_name, to_customer_id, to_customer_name, amount, admin_username, ip_address, created_at)
             VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7, ?8)",
            params![
                from_customer_id,
                from_name,
                to_customer_id,
                to_name,
                amount,
                admin_user.username,
                ip,
                now_str
            ],
        )
        .map_err(|e| format!("Gagal mengeksekusi transfer di database: {e}"))?;

        let _ = conn.execute(
            "INSERT INTO usage_logs (entity_id, short_name, action, source, timestamp) VALUES (?1, ?2, ?3, ?4, ?5)",
            params![
                format!("coupon.transfer.{from_customer_id}_{to_customer_id}"),
                format!("Transfer Kupon #{amount}"),
                format!("{from_name} -> {to_name} (Oleh: {})", admin_user.username),
                "admin",
                now_str
            ],
        );

        Ok(CouponTransferResult {
            from_id: from_customer_id,
            to_id: to_customer_id,
            from_name,
            to_name,
            amount,
            from_remaining: new_from_active,
            to_new_balance: new_to_active,
            authorized_by: admin_user.username,
        })
    })();

    match tx_result {
        Ok(res) => {
            if let Err(err) = conn.execute_batch("COMMIT") {
                let _ = conn.execute_batch("ROLLBACK");
                return Err(format!("Gagal mengeksekusi transfer di database: {err}"));
            }
            debug_manager::log_stdout(&format!(
                "[Coupon] Transferred {} coupons from {} (#{}) to {} (#{}) authorized by {}",
                res.amount, res.from_name, res.from_id, res.to_name, res.to_id, res.authorized_by
            ));
            Ok(res)
        }
        Err(msg) => {
            let _ = conn.execute_batch("ROLLBACK");
            Err(msg)
        }
    }
}

pub fn transfer_customer_coupons_backend(
    from_customer_id: i64,
    to_customer_id: i64,
    amount: i64,
    password: &str,
    ip_address: Option<&str>,
) -> Result<CouponTransferResult, String> {
    let conn = get_connection().map_err(|e| format!("Gagal mengeksekusi transfer di database: {e}"))?;
    transfer_customer_coupons_backend_with_conn(
        &conn,
        from_customer_id,
        to_customer_id,
        amount,
        password,
        ip_address,
    )
}

// Orders & pricing engine

pub fn calculate_order_totals_with_conn(
    conn: &Connection,
    items: &[OrderItemInput],
) -> OrderCalculation {
    if items.is_empty() {
        return OrderCalculation::default();
    }

    let mut validated_items = Vec::new();
    let mut total_amount = 0i64;

    for it in items {
        let trx_row = conn
            .query_row(
                "SELECT nama, harga, type, duration_days, machine_type FROM transactions WHERE id = ?1",
                params![it.item_id],
                |r| {
                    Ok((
                        r.get::<_, String>(0)?,
                        r.get::<_, i64>(1)?,
                        r.get::<_, Option<i64>>(2)?.unwrap_or(0),
                        r.get::<_, Option<i64>>(3)?.unwrap_or(0),
                        r.get::<_, Option<String>>(4)?,
                    ))
                },
            )
            .optional()
            .unwrap_or(None);

        let Some((item_name, unit_price, trx_type, duration_days, machine_type)) = trx_row else {
            continue;
        };

        // Type 2 (iron/gosok) bills by fractional weight and rounds line quantity up.
        let (line_qty, subtotal, weight) = if trx_type == 2 {
            let sub = ((unit_price as f64) * it.quantity).round() as i64;
            let qty_int = if it.quantity > 0.0 {
                it.quantity.ceil() as i64
            } else {
                1
            };
            (qty_int, sub, Some(it.quantity))
        } else {
            let qty_int = it.quantity as i64;
            (qty_int, unit_price * qty_int, None)
        };

        total_amount += subtotal;
        validated_items.push(ValidatedOrderItem {
            item_id: it.item_id,
            item_name,
            quantity: line_qty,
            weight,
            price: subtotal,
            unit_price,
            note: it.note.clone().unwrap_or_default(),
            duration_days,
            machine_type,
        });
    }

    OrderCalculation {
        total_amount,
        items: validated_items,
    }
}

pub fn calculate_order_totals(items: &[OrderItemInput]) -> OrderCalculation {
    match get_connection() {
        Ok(conn) => calculate_order_totals_with_conn(&conn, items),
        Err(err) => {
            debug_manager::log_stderr(&format!("[DB] Error calculating order totals: {err}"));
            OrderCalculation::default()
        }
    }
}

pub fn create_order_with_conn(
    conn: &Connection,
    input: &CreateOrderInput,
) -> Result<CreatedOrder, String> {
    let clean_name = input.customer_name.trim();
    if clean_name.is_empty() {
        return Err("Nama pelanggan tidak boleh kosong".to_string());
    }

    let calc = calculate_order_totals_with_conn(conn, &input.items);
    let total_amount = calc.total_amount;
    let validated_items = calc.items;
    if validated_items.is_empty() {
        return Err("Order harus memiliki minimal satu item yang valid".to_string());
    }

    let now_iso = input
        .order_date
        .clone()
        .filter(|s| !s.is_empty())
        .unwrap_or_else(now_iso_str);

    let (paid_amount, is_paid_val) = match input.paid_amount {
        None => {
            if matches!(input.payment_method.as_str(), "Tunai / Cash" | "QRIS Dinamis") {
                (total_amount, 1)
            } else if input.payment_method.contains("DP") {
                (0, i64::from(0 >= total_amount))
            } else {
                (0, 0)
            }
        }
        Some(pa) => {
            let paid_flag = i64::from(input.is_paid == Some(true) || pa >= total_amount);
            (pa, paid_flag)
        }
    };

    let payment_timestamp = if paid_amount > 0 || is_paid_val == 1 {
        Some(now_iso.clone())
    } else {
        None
    };

    let clean_phone = input
        .customer_phone
        .as_deref()
        .map(str::trim)
        .unwrap_or("");

    let clean_client_order_id = input
        .client_order_id
        .as_deref()
        .map(str::trim)
        .filter(|s| !s.is_empty())
        .map(str::to_string);
    let clean_qris_id = input
        .qris_id
        .as_deref()
        .map(str::trim)
        .filter(|s| !s.is_empty())
        .map(str::to_string);

    conn.execute_batch("BEGIN IMMEDIATE")
        .map_err(|e| e.to_string())?;

    let insert_res = (|| -> Result<(i64, bool), rusqlite::Error> {
        // Idempotency guard: return existing order if the exact client_order_id or qris_id already exists.
        let mut existing_order_id: Option<i64> = None;
        if let Some(ref coid) = clean_client_order_id {
            existing_order_id = conn
                .query_row(
                    "SELECT id FROM orders WHERE client_order_id = ?1 LIMIT 1",
                    params![coid],
                    |r| r.get(0),
                )
                .optional()?;
        }
        if existing_order_id.is_none() {
            if let Some(ref qid) = clean_qris_id {
                existing_order_id = conn
                    .query_row(
                        "SELECT id FROM orders WHERE qris_id = ?1 LIMIT 1",
                        params![qid],
                        |r| r.get(0),
                    )
                    .optional()?;
            }
        }
        if let Some(dup_id) = existing_order_id {
            return Ok((dup_id, true));
        }

        conn.execute(
            "INSERT INTO orders (
                customer_id, customer_name, customer_phone, order_date, total_amount,
                status, user_id, is_paid, paid_amount, payment_method,
                payment_timestamp, assigned_machine_id, cash_received, change_amount,
                client_order_id, qris_id
            ) VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7, ?8, ?9, ?10, ?11, ?12, ?13, ?14, ?15, ?16)",
            params![
                input.customer_id,
                encrypt_val(clean_name),
                encrypt_val(clean_phone),
                now_iso,
                total_amount,
                "Pending",
                input.user_id,
                is_paid_val,
                paid_amount,
                input.payment_method,
                payment_timestamp,
                input.assigned_machine_id,
                input.cash_received,
                input.change_amount,
                clean_client_order_id,
                clean_qris_id,
            ],
        )?;
        let order_id = conn.last_insert_rowid();

        for it in &validated_items {
            let enc_note = if it.note.is_empty() {
                String::new()
            } else {
                encrypt_val(&it.note)
            };
            conn.execute(
                "INSERT INTO order_items (order_id, item_id, item_name, quantity, price, note)
                 VALUES (?1, ?2, ?3, ?4, ?5, ?6)",
                params![order_id, it.item_id, it.item_name, it.quantity, it.price, enc_note],
            )?;
            conn.execute(
                "UPDATE transactions
                 SET stock = MAX(0, stock - ?1)
                 WHERE id = ?2 AND is_unlimited_stock = 0 AND stock IS NOT NULL",
                params![it.quantity, it.item_id],
            )?;
        }

        Ok((order_id, false))
    })();

    let (order_id, was_duplicate) = match insert_res {
        Ok(pair) => {
            if let Err(err) = conn.execute_batch("COMMIT") {
                let _ = conn.execute_batch("ROLLBACK");
                return Err(err.to_string());
            }
            pair
        }
        Err(err) => {
            let _ = conn.execute_batch("ROLLBACK");
            debug_manager::log_stderr(&format!("[DB] Error creating order: {err}"));
            return Err(err.to_string());
        }
    };

    if was_duplicate {
        debug_manager::log_stdout(&format!(
            "[DB] Deduplicated order request -> returning existing Order #{order_id}"
        ));
    } else {
        debug_manager::log_stdout(&format!(
            "[DB] Order #{order_id} created successfully for {clean_name} (Total: Rp {total_amount})"
        ));
    }

    Ok(CreatedOrder {
        id: order_id,
        customer_id: input.customer_id,
        customer_name: clean_name.to_string(),
        customer_phone: clean_phone.to_string(),
        order_date: now_iso,
        total_amount,
        status: "Pending".to_string(),
        user_id: input.user_id,
        is_paid: is_paid_val == 1,
        paid_amount,
        payment_method: input.payment_method.clone(),
        payment_timestamp,
        assigned_machine_id: input.assigned_machine_id,
        cash_received: input.cash_received,
        change_amount: input.change_amount,
        items: validated_items,
    })
}

pub fn create_order(input: &CreateOrderInput) -> Result<CreatedOrder, String> {
    let conn = get_connection().map_err(|e| e.to_string())?;
    create_order_with_conn(&conn, input)
}

fn sql_ref_to_i64(val: rusqlite::types::ValueRef<'_>, default: i64) -> i64 {
    match val {
        rusqlite::types::ValueRef::Integer(i) => i,
        rusqlite::types::ValueRef::Real(f) if f.is_finite() => f.round() as i64,
        rusqlite::types::ValueRef::Text(bytes) => std::str::from_utf8(bytes)
            .ok()
            .and_then(|s| {
                let t = s.trim();
                t.parse::<i64>()
                    .ok()
                    .or_else(|| t.parse::<f64>().ok().filter(|f| f.is_finite()).map(|f| f.round() as i64))
            })
            .unwrap_or(default),
        _ => default,
    }
}

pub fn update_order_payment_with_conn(
    conn: &Connection,
    order_id: i64,
    paid_amount: i64,
    payment_method: &str,
    is_paid: Option<bool>,
    cash_received: Option<i64>,
    change_amount: Option<i64>,
) -> Result<OrderPaymentUpdate, String> {
    let existing = conn
        .query_row(
            "SELECT total_amount, cash_received, change_amount FROM orders WHERE id = ?1",
            params![order_id],
            |r| {
                Ok((
                    sql_ref_to_i64(r.get_ref(0)?, 0),
                    sql_ref_to_i64(r.get_ref(1)?, 0),
                    sql_ref_to_i64(r.get_ref(2)?, 0),
                ))
            },
        )
        .optional()
        .map_err(|e| e.to_string())?;

    let Some((total_amount, prev_cash, prev_change)) = existing else {
        return Err("Order tidak ditemukan".to_string());
    };

    let is_paid_val = i64::from(is_paid == Some(true) || paid_amount >= total_amount);
    let now_iso = now_iso_str();
    let cash_rec_val = cash_received.unwrap_or(prev_cash);
    let change_amt_val = change_amount.unwrap_or(prev_change);

    conn.execute(
        "UPDATE orders
         SET paid_amount = ?1, is_paid = ?2, payment_method = ?3, payment_timestamp = ?4,
             cash_received = ?5, change_amount = ?6
         WHERE id = ?7",
        params![
            paid_amount,
            is_paid_val,
            payment_method,
            now_iso,
            cash_rec_val,
            change_amt_val,
            order_id
        ],
    )
    .map_err(|e| e.to_string())?;

    Ok(OrderPaymentUpdate {
        id: order_id,
        paid_amount,
        is_paid: is_paid_val == 1,
        payment_method: payment_method.to_string(),
        payment_timestamp: now_iso,
        cash_received: cash_rec_val,
        change_amount: change_amt_val,
    })
}

pub fn update_order_payment(
    order_id: i64,
    paid_amount: i64,
    payment_method: &str,
    is_paid: Option<bool>,
    cash_received: Option<i64>,
    change_amount: Option<i64>,
) -> Result<OrderPaymentUpdate, String> {
    let conn = get_connection().map_err(|e| e.to_string())?;
    update_order_payment_with_conn(
        &conn,
        order_id,
        paid_amount,
        payment_method,
        is_paid,
        cash_received,
        change_amount,
    )
}

// Expenses & ledger engine

pub fn create_expense_with_idempotency_conn(
    conn: &Connection,
    name: &str,
    amount: i64,
    date_str: Option<&str>,
    client_expense_id: Option<&str>,
) -> Result<ExpenseRecord, String> {
    let clean_name = name.trim();
    if clean_name.is_empty() {
        return Err("Nama pengeluaran tidak boleh kosong".to_string());
    }
    if amount <= 0 {
        return Err("Nominal pengeluaran harus lebih besar dari 0".to_string());
    }

    let clean_ceid = client_expense_id
        .map(str::trim)
        .filter(|s| !s.is_empty());
    if let Some(ceid) = clean_ceid {
        if let Ok(Some(existing)) = conn
            .query_row(
                "SELECT id, name, amount, date, created_at FROM expenses WHERE client_expense_id = ?1 LIMIT 1",
                params![ceid],
                |r| {
                    Ok(ExpenseRecord {
                        id: r.get(0)?,
                        name: r.get(1)?,
                        amount: sql_ref_to_i64(r.get_ref(2)?, 0),
                        date: r.get(3)?,
                        created_at: r.get(4)?,
                    })
                },
            )
            .optional()
        {
            return Ok(existing);
        }
    }

    let now = Local::now();
    let date_val = date_str
        .filter(|s| !s.is_empty())
        .map(str::to_string)
        .unwrap_or_else(|| now.format("%Y-%m-%d").to_string());
    let created_at_val = now.naive_local().format("%Y-%m-%dT%H:%M:%S%.6f").to_string();

    conn.execute(
        "INSERT INTO expenses (name, amount, date, created_at, client_expense_id) VALUES (?1, ?2, ?3, ?4, ?5)",
        params![clean_name, amount, date_val, created_at_val, clean_ceid],
    )
    .map_err(|e| e.to_string())?;

    Ok(ExpenseRecord {
        id: conn.last_insert_rowid(),
        name: clean_name.to_string(),
        amount,
        date: date_val,
        created_at: created_at_val,
    })
}

pub fn create_expense_with_conn(
    conn: &Connection,
    name: &str,
    amount: i64,
    date_str: Option<&str>,
) -> Result<ExpenseRecord, String> {
    create_expense_with_idempotency_conn(conn, name, amount, date_str, None)
}

pub fn create_expense_with_idempotency(
    name: &str,
    amount: i64,
    date_str: Option<&str>,
    client_expense_id: Option<&str>,
) -> Result<ExpenseRecord, String> {
    let conn = get_connection().map_err(|e| e.to_string())?;
    create_expense_with_idempotency_conn(&conn, name, amount, date_str, client_expense_id)
}

pub fn create_expense(
    name: &str,
    amount: i64,
    date_str: Option<&str>,
) -> Result<ExpenseRecord, String> {
    create_expense_with_idempotency(name, amount, date_str, None)
}

pub fn get_expenses_by_date_with_conn(
    conn: &Connection,
    date_str: Option<&str>,
    start_date: Option<&str>,
    end_date: Option<&str>,
) -> Vec<ExpenseRecord> {
    let (sql, bind_params): (&str, Vec<SqlValue>) = match (
        start_date.filter(|s| !s.is_empty()),
        end_date.filter(|s| !s.is_empty()),
    ) {
        (Some(s), Some(e)) => (
            "SELECT id, name, amount, date, created_at FROM expenses WHERE date BETWEEN ? AND ? ORDER BY date DESC, id DESC",
            vec![SqlValue::Text(s.to_string()), SqlValue::Text(e.to_string())],
        ),
        _ => match date_str.filter(|s| !s.is_empty()) {
            Some(d) => (
                "SELECT id, name, amount, date, created_at FROM expenses WHERE date = ? ORDER BY id DESC",
                vec![SqlValue::Text(d.to_string())],
            ),
            None => (
                "SELECT id, name, amount, date, created_at FROM expenses ORDER BY date DESC, id DESC LIMIT 200",
                Vec::new(),
            ),
        },
    };

    let Ok(mut stmt) = conn.prepare(sql) else {
        return Vec::new();
    };
    let Ok(rows) = stmt.query_map(params_from_iter(bind_params.iter()), |row| {
        Ok(ExpenseRecord {
            id: row.get("id")?,
            name: row.get("name")?,
            amount: row.get("amount")?,
            date: row.get("date")?,
            created_at: row.get("created_at")?,
        })
    }) else {
        return Vec::new();
    };
    rows.filter_map(Result::ok).collect()
}

pub fn get_expenses_by_date(
    date_str: Option<&str>,
    start_date: Option<&str>,
    end_date: Option<&str>,
) -> Vec<ExpenseRecord> {
    match get_connection() {
        Ok(conn) => get_expenses_by_date_with_conn(&conn, date_str, start_date, end_date),
        Err(err) => {
            debug_manager::log_stderr(&format!("[DB] Error fetching expenses: {err}"));
            Vec::new()
        }
    }
}

pub fn get_ledger_summary_with_conn(
    conn: &Connection,
    start_date: Option<&str>,
    end_date: Option<&str>,
) -> LedgerSummary {
    let (order_sql, order_params, exp_sql, exp_params): (&str, Vec<SqlValue>, &str, Vec<SqlValue>) =
        match (
            start_date.filter(|s| !s.is_empty()),
            end_date.filter(|s| !s.is_empty()),
        ) {
            (Some(s), Some(e)) => (
                "SELECT total_amount, paid_amount, payment_method FROM orders WHERE date(order_date) BETWEEN ? AND ?",
                vec![SqlValue::Text(s.to_string()), SqlValue::Text(e.to_string())],
                "SELECT amount FROM expenses WHERE date(date) BETWEEN ? AND ?",
                vec![SqlValue::Text(s.to_string()), SqlValue::Text(e.to_string())],
            ),
            (Some(s), None) => (
                "SELECT total_amount, paid_amount, payment_method FROM orders WHERE date(order_date) = ?",
                vec![SqlValue::Text(s.to_string())],
                "SELECT amount FROM expenses WHERE date(date) = ?",
                vec![SqlValue::Text(s.to_string())],
            ),
            _ => (
                "SELECT total_amount, paid_amount, payment_method FROM orders",
                Vec::new(),
                "SELECT amount FROM expenses",
                Vec::new(),
            ),
        };

    let mut summary = LedgerSummary::default();

    if let Ok(mut stmt) = conn.prepare(order_sql) {
        if let Ok(rows) = stmt.query_map(params_from_iter(order_params.iter()), |r| {
            Ok((
                sql_ref_to_i64(r.get_ref(0)?, 0),
                sql_ref_to_i64(r.get_ref(1)?, 0),
                r.get::<_, Option<String>>(2)?,
            ))
        }) {
            for row in rows.flatten() {
                let (tot, paid, method_opt) = row;
                let method = method_opt.unwrap_or_default().to_lowercase();

                summary.total_orders_count += 1;
                summary.total_order_amount += tot;
                summary.total_paid_amount += paid;
                if tot > paid {
                    summary.total_piutang += tot - paid;
                }
                if method.contains("qris") || method.contains("transfer") {
                    summary.total_income_qris += paid;
                } else {
                    summary.total_income_cash += paid;
                }
            }
        }
    }

    if let Ok(mut stmt) = conn.prepare(exp_sql) {
        if let Ok(rows) = stmt.query_map(params_from_iter(exp_params.iter()), |r| {
            Ok(sql_ref_to_i64(r.get_ref(0)?, 0))
        }) {
            summary.total_expenses = rows.flatten().sum();
        }
    }

    summary.net_profit = summary.total_paid_amount - summary.total_expenses;
    summary
}

pub fn get_ledger_summary(start_date: Option<&str>, end_date: Option<&str>) -> LedgerSummary {
    match get_connection() {
        Ok(conn) => get_ledger_summary_with_conn(&conn, start_date, end_date),
        Err(err) => {
            debug_manager::log_stderr(&format!("[DB] Error computing ledger summary: {err}"));
            LedgerSummary::default()
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn open_mem_db() -> Connection {
        let conn = Connection::open_in_memory().unwrap();
        configure_connection(&conn).unwrap();
        init_db_on(&conn).unwrap();
        conn
    }

    #[test]
    fn xor_encrypt_decrypt_matches_python_behavior() {
        let cipher = encrypt_val("Budi Santoso");
        assert_ne!(cipher, "Budi Santoso");
        assert_eq!(decrypt_val(&cipher), "Budi Santoso");

        // Whitespace and empty values remain unencrypted, matching database.py
        assert_eq!(encrypt_val(""), "");
        assert_eq!(encrypt_val("   "), "   ");
        assert_eq!(decrypt_val("Plaintext Customer"), "Plaintext Customer");
    }

    #[test]
    fn pbkdf2_hash_verify_and_python_compat() {
        let hashed = hash_password("rahasia123");
        assert!(hashed.starts_with("pbkdf2:sha256:100000$"));
        let parts: Vec<&str> = hashed.split('$').collect();
        assert_eq!(parts.len(), 3);
        assert_eq!(parts[1].len(), 32);
        assert_eq!(parts[2].len(), 64);

        assert_eq!(verify_password(&hashed, "rahasia123"), (true, false));
        assert_eq!(verify_password(&hashed, "salah"), (false, false));

        // Legacy plaintext triggers upgrade
        assert_eq!(verify_password("admin123", "admin123"), (true, true));
        assert_eq!(verify_password("admin123", "wrong"), (false, false));

        // Exact Python 3 hashlib.pbkdf2_hmac compatibility vector
        let py_hash = "pbkdf2:sha256:100000$0123456789abcdef0123456789abcdef$e01a55c843e6020eae248b229107cfc5a2d98d1a1e9a099f5f2480203b9f4166";
        assert_eq!(verify_password(py_hash, "rahasia123"), (true, false));
        assert_eq!(verify_password(py_hash, "wrong"), (false, false));
    }

    #[test]
    fn auth_token_sign_verify_and_expiry() {
        // Exact Python HMAC-SHA256 + urlsafe_b64encode compatibility vector
        let py_token = "NzprYXNpcjE6c3RhZmY6MjA5OTk5OTk5OTpiOWQxMTRhMzJjZjkyOWU0ZThlMjhiZjcxZmYxYmE0NTU0MjUxMmZiODE4ODc3Y2I1MDhmNzQ5Y2Y3YWUzMGZm";
        let py_claims = verify_auth_token(py_token).expect("python token must verify");
        assert_eq!(
            py_claims,
            AuthTokenClaims {
                user_id: 7,
                username: "kasir1".to_string(),
                role: "staff".to_string(),
            }
        );

        let token = generate_auth_token(7, "kasir1", "staff", 30);
        let claims = verify_auth_token(&token).expect("valid token");
        assert_eq!(
            claims,
            AuthTokenClaims {
                user_id: 7,
                username: "kasir1".to_string(),
                role: "staff".to_string(),
            }
        );

        let bearer = format!("Bearer {token}");
        assert!(verify_auth_token(&bearer).is_some());

        // Tampered token fails
        let mut tampered = token.clone();
        tampered.pop();
        tampered.push(if token.ends_with('A') { 'B' } else { 'A' });
        assert!(verify_auth_token(&tampered).is_none());

        // Expired token fails
        let expired = generate_auth_token(1, "admin", "admin", -1);
        assert!(verify_auth_token(&expired).is_none());
    }

    #[test]
    fn schema_init_and_core_flows_in_memory() {
        let conn = open_mem_db();

        let expected_tables = [
            "usage_logs",
            "machine_logs",
            "active_timers",
            "wa_outbox",
            "wa_sent_log",
            "users",
            "orders",
            "order_items",
            "transactions",
            "expenses",
            "customers",
            "machine_usage_history",
            "stock_logs",
            "order_drafts",
            "machines",
            "coupon_transfer_logs",
        ];
        for tbl in expected_tables {
            let exists: i64 = conn
                .query_row(
                    "SELECT COUNT(*) FROM sqlite_master WHERE type='table' AND name=?1",
                    params![tbl],
                    |r| r.get(0),
                )
                .unwrap();
            assert_eq!(exists, 1, "missing table {tbl}");
        }

        // Idempotent second init_db_on call
        init_db_on(&conn).unwrap();

        // Admin creation + legacy plaintext auto-upgrade on login
        conn.execute(
            "INSERT INTO users (username, password, role, is_active, created_at) VALUES ('legacy_admin', 'oldpass', 'admin', 1, '2026-01-01 00:00:00')",
            [],
        )
        .unwrap();
        let login = verify_user_login_with_conn(&conn, "legacy_admin", "oldpass").unwrap();
        assert_eq!(login.role, "admin");
        assert!(verify_auth_token(&login.token).is_some());
        let upgraded_pwd: String = conn
            .query_row(
                "SELECT password FROM users WHERE id = ?1",
                params![login.id],
                |r| r.get(0),
            )
            .unwrap();
        assert!(upgraded_pwd.starts_with("pbkdf2:sha256:100000$"));

        // Catalog + order creation + payment update + expense + ledger
        conn.execute(
            "INSERT INTO transactions (nama, harga, stock, is_unlimited_stock, type, created_at) VALUES ('Cuci Express', 15000, 10, 0, 0, '2026-01-01')",
            [],
        )
        .unwrap();
        let item_id = conn.last_insert_rowid();

        let created = create_order_with_conn(
            &conn,
            &CreateOrderInput {
                customer_name: "Siti".to_string(),
                customer_phone: Some("08123456789".to_string()),
                items: vec![OrderItemInput {
                    item_id,
                    quantity: 2.0,
                    note: Some("Pisahkan putih".to_string()),
                }],
                payment_method: "QRIS Dinamis".to_string(),
                order_date: Some("2026-01-15T10:00:00".to_string()),
                ..Default::default()
            },
        )
        .unwrap();
        assert_eq!(created.total_amount, 30_000);
        assert!(created.is_paid);

        let stock_left: i64 = conn
            .query_row(
                "SELECT stock FROM transactions WHERE id = ?1",
                params![item_id],
                |r| r.get(0),
            )
            .unwrap();
        assert_eq!(stock_left, 8);

        create_expense_with_conn(&conn, "Detergen", 5_000, Some("2026-01-15")).unwrap();
        let ledger = get_ledger_summary_with_conn(&conn, Some("2026-01-15"), None);
        assert_eq!(ledger.total_orders_count, 1);
        assert_eq!(ledger.total_income_qris, 30_000);
        assert_eq!(ledger.total_expenses, 5_000);
        assert_eq!(ledger.net_profit, 25_000);

        // Coupon transfer
        conn.execute(
            "INSERT INTO customers (name, phone, created_at, wash_count_active) VALUES (?1, ?2, '2026-01-01', 5)",
            params![encrypt_val("Andi"), encrypt_val("08111")],
        )
        .unwrap();
        let c1 = conn.last_insert_rowid();
        conn.execute(
            "INSERT INTO customers (name, phone, created_at, wash_count_active) VALUES (?1, ?2, '2026-01-01', 1)",
            params![encrypt_val("Budi"), encrypt_val("08222")],
        )
        .unwrap();
        let c2 = conn.last_insert_rowid();

        let transfer = transfer_customer_coupons_backend_with_conn(&conn, c1, c2, 2, "oldpass", None)
            .expect("coupon transfer succeeds");
        assert_eq!(transfer.from_remaining, 3);
        assert_eq!(transfer.to_new_balance, 3);
    }

    #[test]
    fn timers_wa_machines_logs_and_pricing_in_memory() {
        let conn = open_mem_db();

        // Active timers + checkpoint + customer lookup
        save_active_timer_with_conn(
            &conn,
            &SaveActiveTimerParams {
                entity_id: "switch.washer_1".to_string(),
                end_time: "2099-01-01 00:40:00".to_string(),
                source: "customer".to_string(),
                duration_minutes: 40,
                customer_name: Some("Dewi".to_string()),
                customer_phone: Some("0812345000".to_string()),
                last_remain_seconds: Some(2400),
                is_running: true,
                run_state: "Washing".to_string(),
                ..Default::default()
            },
        );
        let timer = get_active_timer_with_conn(&conn, "switch.washer_1").unwrap();
        assert_eq!(timer.customer_name.as_deref(), Some("Dewi"));
        assert_eq!(timer.last_remain_seconds, Some(2400));

        update_active_timer_checkpoint_with_conn(
            &conn,
            "switch.washer_1",
            &TimerCheckpointUpdate {
                remain_seconds: 1200,
                run_state: Some("Rinsing".to_string()),
                wa_start_sent: Some(true),
                ..Default::default()
            },
        );
        let updated = get_active_timer_with_conn(&conn, "switch.washer_1").unwrap();
        assert_eq!(updated.last_remain_seconds, Some(1200));
        assert_eq!(updated.run_state, "Rinsing");
        assert_eq!(updated.wa_start_sent, 1);

        assert_eq!(
            get_customer_for_machine_with_conn(&conn, "switch.washer_1"),
            (Some("Dewi".to_string()), Some("0812345000".to_string()))
        );
        assert_eq!(get_all_active_timers_with_conn(&conn).len(), 1);
        remove_active_timer_with_conn(&conn, "switch.washer_1");
        assert!(get_active_timer_with_conn(&conn, "switch.washer_1").is_none());

        // WA outbox + deduplication
        save_wa_outbox_with_conn(&conn, "0812345000", "Cucian selesai!");
        let outbox = get_pending_wa_outbox_with_conn(&conn, 10);
        assert_eq!(outbox.len(), 1);
        assert_eq!(outbox[0].message, "Cucian selesai!");
        increment_wa_outbox_retry_with_conn(&conn, outbox[0].id);
        mark_wa_outbox_sent_with_conn(&conn, outbox[0].id);
        assert!(get_pending_wa_outbox_with_conn(&conn, 10).is_empty());

        log_wa_sent_with_conn(&conn, "washer_1", "start", "0812345000");
        assert!(has_wa_been_sent_with_conn(
            &conn,
            "washer_1",
            "start",
            "+62 812-345-000",
            300
        ));
        assert!(has_phone_received_event_recently_with_conn(
            &conn,
            "62812345000",
            "start",
            3600
        ));

        // Machines CRUD & reorder
        assert!(save_machine_with_conn(&conn, "Washer 1", "http://192.168.1.10", "k1", None));
        assert!(save_machine_with_conn(&conn, "Dryer 1", "-", "k2", None));
        let machines = get_all_machines_with_conn(&conn);
        assert_eq!(machines.len(), 2);
        let dryer_id = machines.iter().find(|m| m.name == "Dryer 1").unwrap().id;
        let washer_id = machines.iter().find(|m| m.name == "Washer 1").unwrap().id;
        assert!(reorder_machines_with_conn(&conn, &[dryer_id, washer_id]));
        let reordered = get_all_machines_with_conn(&conn);
        assert_eq!(reordered[0].name, "Dryer 1");
        assert_eq!(reordered[0].sort_order, 1);
        assert_eq!(reordered[1].name, "Washer 1");
        assert_eq!(reordered[1].sort_order, 2);
        assert!(delete_machine_with_conn(&conn, reordered[0].id));
        assert_eq!(get_all_machines_with_conn(&conn).len(), 1);

        // Usage logs + machine logs + stats
        log_usage_with_conn(&conn, "switch.washer_1", "on", "admin");
        assert_eq!(
            get_recent_logs_with_conn(&conn, 10, Some("washer_1"), Some("ON"), None, Some("admin"))
                .len(),
            1
        );
        assert_eq!(get_machine_usage_stats_with_conn(&conn)[0].1, 1);
        log_machine_completion_with_conn(&conn, "washer_1");
        assert_eq!(get_machine_logs_with_conn(&conn, 10, Some("washer_1"), None, None).len(), 1);
        assert_eq!(get_machine_log_stats_with_conn(&conn, None, None).today, 1);

        // Type 2 fractional iron/gosok pricing + payment update + wash sequence
        conn.execute(
            "INSERT INTO transactions (nama, harga, stock, is_unlimited_stock, type, created_at) VALUES ('Setrika Kiloan', 7000, NULL, 1, 2, '2026-01-01')",
            [],
        )
        .unwrap();
        let iron_id = conn.last_insert_rowid();
        let calc = calculate_order_totals_with_conn(
            &conn,
            &[OrderItemInput {
                item_id: iron_id,
                quantity: 2.5,
                note: None,
            }],
        );
        assert_eq!(calc.total_amount, 17_500);
        assert_eq!(calc.items[0].quantity, 3);
        assert_eq!(calc.items[0].weight, Some(2.5));

        let order = create_order_with_conn(
            &conn,
            &CreateOrderInput {
                customer_name: "Rina".to_string(),
                customer_phone: Some("081999888".to_string()),
                items: vec![OrderItemInput {
                    item_id: iron_id,
                    quantity: 2.5,
                    note: None,
                }],
                payment_method: "DP / Kasbon".to_string(),
                ..Default::default()
            },
        )
        .unwrap();
        assert!(!order.is_paid);
        assert!(!is_order_wa_completion_sent_with_conn(&conn, order.id));
        mark_order_wa_completion_sent_with_conn(&conn, order.id);
        assert!(is_order_wa_completion_sent_with_conn(&conn, order.id));

        let paid = update_order_payment_with_conn(
            &conn,
            order.id,
            17_500,
            "Tunai / Cash",
            None,
            Some(20_000),
            Some(2_500),
        )
        .unwrap();
        assert!(paid.is_paid);
        assert_eq!(paid.change_amount, 2_500);

        assert_eq!(get_current_wash_sequence_with_conn(&conn, Some("081999888"), None), 1);

        // User account management
        let admin = create_initial_admin_with_conn(&conn, "boss", "boss1234").unwrap();
        assert_eq!(admin.role, "admin");
        assert!(check_admin_exists_with_conn(&conn));
        let staff = create_user_account_with_conn(&conn, "kasir2", "pass1234", "staff").unwrap();
        change_user_password_with_conn(&conn, staff.id, "pass1234", "newpass1234", false).unwrap();
        let staff_login = verify_user_login_with_conn(&conn, "kasir2", "newpass1234").unwrap();
        assert_eq!(staff_login.username, "kasir2");
        assert_eq!(get_all_active_users_with_conn(&conn).len(), 2);
    }

    #[test]
    fn configure_connection_disables_foreign_keys_and_parses_mixed_quantities() {
        let conn = Connection::open_in_memory().unwrap();
        configure_connection(&conn).unwrap();
        let fk_enabled: i64 = conn
            .query_row("PRAGMA foreign_keys;", [], |r| r.get(0))
            .unwrap();
        assert_eq!(fk_enabled, 0);

        // Verify machine_id = 0 insert succeeds when machine_usage_history declares FK on machines(id)
        conn.execute_batch(
            "CREATE TABLE orders (id INTEGER PRIMARY KEY AUTOINCREMENT, total_amount INTEGER);
             CREATE TABLE machines (id INTEGER PRIMARY KEY AUTOINCREMENT, name TEXT);
             CREATE TABLE machine_usage_history (
                 id INTEGER PRIMARY KEY AUTOINCREMENT,
                 order_id INTEGER NOT NULL,
                 machine_id INTEGER NOT NULL,
                 FOREIGN KEY (order_id) REFERENCES orders(id),
                 FOREIGN KEY (machine_id) REFERENCES machines(id)
             );",
        )
        .unwrap();
        conn.execute("INSERT INTO orders (total_amount) VALUES (10000)", [])
            .unwrap();
        let oid = conn.last_insert_rowid();
        conn.execute(
            "INSERT INTO machine_usage_history (order_id, machine_id) VALUES (?1, 0)",
            params![oid],
        )
        .unwrap();

        assert_eq!(parse_order_item_quantity_ref(ValueRef::Integer(3), 1), 3);
        assert_eq!(parse_order_item_quantity_ref(ValueRef::Real(2.5), 1), 3);
        assert_eq!(parse_order_item_quantity_ref(ValueRef::Real(0.2), 1), 1);
        assert_eq!(parse_order_item_quantity_ref(ValueRef::Text(b"4"), 1), 4);
        assert_eq!(parse_order_item_quantity_ref(ValueRef::Text(b"1.2"), 1), 2);
        assert_eq!(parse_order_item_quantity_ref(ValueRef::Null, 1), 1);
        assert_eq!(parse_order_item_quantity_ref(ValueRef::Null, 0), 0);
    }

    #[test]
    fn thinq_dynamic_sync_uses_device_type_and_external_id() {
        assert_eq!(classify_lg_device_type("DEVICE_WASHER", "Unit A"), "cuci");
        assert_eq!(
            classify_lg_device_type("DEVICE_WASHER", "Quick Dry Wash"),
            "cuci"
        );
        assert_eq!(classify_lg_device_type("DEVICE_DRYER", "Unit B"), "pengering");
        assert_eq!(classify_lg_device_type("", "Pengering 1"), "pengering");
        assert_eq!(classify_lg_device_type("", "Mesin 9"), "cuci");

        let conn = Connection::open_in_memory().unwrap();
        conn.execute_batch(
            "CREATE TABLE machines (
                id INTEGER PRIMARY KEY AUTOINCREMENT,
                machine_type TEXT DEFAULT 'cuci',
                name TEXT UNIQUE NOT NULL,
                url TEXT NOT NULL,
                key TEXT NOT NULL,
                sort_order INTEGER DEFAULT 0,
                external_id TEXT,
                provider TEXT DEFAULT 'manual',
                is_active INTEGER DEFAULT 1,
                created_at TEXT
            );",
        )
        .unwrap();
        conn.execute(
            "INSERT INTO machines (machine_type, name, url, key, sort_order, created_at) \
             VALUES ('cuci', 'Mesin Cuci 2', 'Mesin_Cuci_2', 'cuci', 5, '2026-01-01')",
            [],
        )
        .unwrap();
        let legacy_id = conn.last_insert_rowid();

        // 1. Bind legacy row by name + add misleadingly named washer
        sync_thinq_machines_with_conn(
            &conn,
            &[
                ("lg-id-2", "Mesin Cuci 2", "DEVICE_WASHER"),
                ("lg-id-8", "Front Load Quick Dry", "DEVICE_WASHER"),
            ],
        );
        let list = get_all_machines_with_conn(&conn);
        assert_eq!(list.len(), 2);
        let m2 = list.iter().find(|m| m.external_id.as_deref() == Some("lg-id-2")).unwrap();
        assert_eq!(m2.id, legacy_id);
        assert_eq!(m2.sort_order, 5);
        assert_eq!(m2.provider, "lg_thinq");
        let m8 = list.iter().find(|m| m.external_id.as_deref() == Some("lg-id-8")).unwrap();
        assert_eq!(m8.machine_type, "cuci");
        assert_eq!(m8.key, "cuci");

        // 2. Rename lg-id-2 in ThinQ -> updates same row (no duplicate), preserves id & sort_order
        //    and drop lg-id-8 -> soft-disabled (not deleted)
        sync_thinq_machines_with_conn(
            &conn,
            &[("lg-id-2", "LG Turbo Bukaan Depan", "DEVICE_WASHER")],
        );
        let active_after = get_all_machines_with_conn(&conn);
        assert_eq!(active_after.len(), 1);
        assert_eq!(active_after[0].id, legacy_id);
        assert_eq!(active_after[0].name, "LG Turbo Bukaan Depan");
        assert_eq!(active_after[0].sort_order, 5);
        assert_eq!(active_after[0].machine_type, "cuci");

        let total_rows: i64 = conn
            .query_row("SELECT COUNT(*) FROM machines", [], |r| r.get(0))
            .unwrap();
        assert_eq!(total_rows, 2, "removed device must be soft-disabled, not deleted");

        // 3. Reappear lg-id-8 -> reactivated cleanly
        sync_thinq_machines_with_conn(
            &conn,
            &[
                ("lg-id-2", "LG Turbo Bukaan Depan", "DEVICE_WASHER"),
                ("lg-id-8", "Unit 08", "DEVICE_WASHER"),
            ],
        );
        let reactivated = get_all_machines_with_conn(&conn);
        assert_eq!(reactivated.len(), 2);
        assert!(reactivated.iter().any(|m| m.external_id.as_deref() == Some("lg-id-8") && m.name == "Unit 08"));
    }

    #[test]
    fn cancel_latest_booking_usage_reverts_only_latest_unstarted_row() {
        let conn = Connection::open_in_memory().unwrap();
        conn.execute_batch(
            "CREATE TABLE machines (id INTEGER PRIMARY KEY AUTOINCREMENT, name TEXT, url TEXT, key TEXT, machine_type TEXT);
             CREATE TABLE machine_usage_history (
                 id INTEGER PRIMARY KEY AUTOINCREMENT,
                 order_id INTEGER NOT NULL,
                 machine_id INTEGER NOT NULL,
                 machine_name TEXT NOT NULL,
                 customer_name TEXT NOT NULL,
                 status TEXT NOT NULL,
                 error_message TEXT
             );",
        )
        .unwrap();
        conn.execute(
            "INSERT INTO machines (id, name, url, key, machine_type) VALUES (5, 'Mesin Cuci 5', 'Mesin_Cuci_5', 'cuci', 'cuci')",
            [],
        )
        .unwrap();
        // 1st wash succeeded earlier, 2nd wash booking expired on same order & machine
        conn.execute(
            "INSERT INTO machine_usage_history (order_id, machine_id, machine_name, customer_name, status) \
             VALUES (100, 5, 'Mesin Cuci 5', 'Budi', 'Success')",
            [],
        )
        .unwrap();
        let first_id = conn.last_insert_rowid();
        conn.execute(
            "INSERT INTO machine_usage_history (order_id, machine_id, machine_name, customer_name, status) \
             VALUES (100, 5, 'Mesin Cuci 5', 'Budi', 'Success')",
            [],
        )
        .unwrap();
        let second_id = conn.last_insert_rowid();

        let n = cancel_latest_booking_usage_with_conn(&conn, "Mesin_Cuci_5", Some("Budi"), Some(100));
        assert_eq!(n, 1);

        let s1: String = conn
            .query_row("SELECT status FROM machine_usage_history WHERE id = ?1", params![first_id], |r| r.get(0))
            .unwrap();
        let s2: String = conn
            .query_row("SELECT status FROM machine_usage_history WHERE id = ?1", params![second_id], |r| r.get(0))
            .unwrap();
        assert_eq!(s1, "Success");
        assert_eq!(s2, "Cancelled");
    }

    #[test]
    fn save_machine_rename_preserves_tuya_provider_and_external_id() {
        let conn = Connection::open_in_memory().unwrap();
        init_db_on(&conn).unwrap();

        assert!(save_machine_with_meta_with_conn(
            &conn,
            "Pengering 4",
            "Pengering_4",
            "pengering",
            None,
            Some("tuya"),
            Some("bf_tuya_dev_0001"),
        ));
        let mid: i64 = conn
            .query_row(
                "SELECT id FROM machines WHERE name = 'Pengering 4'",
                [],
                |r| r.get(0),
            )
            .unwrap();

        // Rename-only edit (provider/external_id omitted) MUST preserve Tuya binding!
        assert!(save_machine_with_conn(
            &conn,
            "Pengering 1",
            "Pengering_4",
            "pengering",
            Some(mid),
        ));
        let machines = get_all_machines_with_conn(&conn);
        assert_eq!(machines.len(), 1);
        assert_eq!(machines[0].id, mid);
        assert_eq!(machines[0].name, "Pengering 1");
        assert_eq!(machines[0].url, "Pengering_4");
        assert_eq!(machines[0].provider, "tuya");
        assert_eq!(machines[0].external_id.as_deref(), Some("bf_tuya_dev_0001"));
        assert_eq!(machines[0].machine_type, "pengering");

        // Explicit switch to manual clears external_id cleanly.
        assert!(save_machine_with_meta_with_conn(
            &conn,
            "Pengering 1",
            "-",
            "pengering",
            Some(mid),
            Some("manual"),
            Some(""),
        ));
        let after_manual = get_all_machines_with_conn(&conn);
        assert_eq!(after_manual[0].provider, "manual");
        assert_eq!(after_manual[0].external_id, None);
        assert_eq!(after_manual[0].url, "-");
    }

    #[test]
    fn thinq_sync_preserves_custom_pos_rename_and_disambiguates_duplicate_aliases() {
        let conn = Connection::open_in_memory().unwrap();
        init_db_on(&conn).unwrap();

        // Two LG washers share identical cloud alias "Mesin Cuci Bukaan Depan"
        sync_thinq_machines_with_conn(
            &conn,
            &[
                ("lg-dup-0001-aaaa", "Mesin Cuci Bukaan Depan", "DEVICE_WASHER"),
                ("lg-dup-0002-bbbb", "Mesin Cuci Bukaan Depan", "DEVICE_WASHER"),
            ],
        );
        let list = get_all_machines_with_conn(&conn);
        assert_eq!(list.len(), 2);
        let m1 = list.iter().find(|m| m.external_id.as_deref() == Some("lg-dup-0001-aaaa")).unwrap();
        let m2 = list.iter().find(|m| m.external_id.as_deref() == Some("lg-dup-0002-bbbb")).unwrap();
        assert_ne!(m1.name, m2.name);
        assert_eq!(m1.provider, "lg_thinq");
        assert_eq!(m2.provider, "lg_thinq");

        // User renames m1 in POS Edit Mesin to "Mesin Cuci 1" while preserving lg_thinq binding
        assert!(save_machine_with_meta_with_conn(
            &conn,
            "Mesin Cuci 1",
            &m1.url,
            "cuci",
            Some(m1.id),
            Some("lg_thinq"),
            Some("lg-dup-0001-aaaa"),
        ));

        // Subsequent ThinQ cloud re-sync MUST preserve custom POS name "Mesin Cuci 1"!
        sync_thinq_machines_with_conn(
            &conn,
            &[
                ("lg-dup-0001-aaaa", "Mesin Cuci Bukaan Depan", "DEVICE_WASHER"),
                ("lg-dup-0002-bbbb", "Mesin Cuci Bukaan Depan", "DEVICE_WASHER"),
            ],
        );
        let after = get_all_machines_with_conn(&conn);
        assert_eq!(after.len(), 2);
        let m1_after = after.iter().find(|m| m.external_id.as_deref() == Some("lg-dup-0001-aaaa")).unwrap();
        assert_eq!(m1_after.id, m1.id);
        assert_eq!(m1_after.name, "Mesin Cuci 1");
        assert_eq!(m1_after.provider, "lg_thinq");
    }

    #[test]
    fn thinq_sync_skips_noop_updates_and_never_soft_disables_occupied_machine() {
        let conn = Connection::open_in_memory().unwrap();
        init_db_on(&conn).unwrap();

        let initial_changed = sync_thinq_machines_with_conn(
            &conn,
            &[
                ("lg-sync-1", "Mesin Cuci 1", "DEVICE_WASHER"),
                ("lg-sync-2", "Mesin Cuci 2", "DEVICE_WASHER"),
            ],
        );
        assert_eq!(initial_changed, 2);

        // Identical second sync MUST be a true 0-change no-op!
        let noop_changed = sync_thinq_machines_with_conn(
            &conn,
            &[
                ("lg-sync-1", "Mesin Cuci 1", "DEVICE_WASHER"),
                ("lg-sync-2", "Mesin Cuci 2", "DEVICE_WASHER"),
            ],
        );
        assert_eq!(noop_changed, 0, "identical ThinQ sync should skip no-op UPDATEs");

        // Occupy Mesin Cuci 2 with an active_timers session
        save_active_timer_with_conn(
            &conn,
            &SaveActiveTimerParams {
                entity_id: "Mesin_Cuci_2".into(),
                end_time: "2099-01-01 12:00:00".into(),
                source: "customer".into(),
                duration_minutes: 40,
                customer_name: Some("Budi".into()),
                customer_phone: Some("08123456789".into()),
                last_remain_seconds: Some(1800),
                is_running: true,
                run_state: "Washing".into(),
                wa_start_sent: true,
                wa_completion_sent: false,
                started_at: None,
                order_id: Some(901),
            },
        );

        // Sync arrives missing lg-sync-2 (transient LG Cloud omission) -> MUST NOT soft-disable occupied machine!
        let _ = sync_thinq_machines_with_conn(
            &conn,
            &[("lg-sync-1", "Mesin Cuci 1", "DEVICE_WASHER")],
        );
        let active_after_occupied = get_all_machines_with_conn(&conn);
        let m2 = active_after_occupied
            .iter()
            .find(|m| m.external_id.as_deref() == Some("lg-sync-2"))
            .expect("occupied ThinQ washer must remain active");
        assert!(m2.is_active);

        // Once active timer finishes & is removed, subsequent sync can soft-disable it cleanly.
        remove_active_timer_with_conn(&conn, "Mesin_Cuci_2");
        let disabled_changed = sync_thinq_machines_with_conn(
            &conn,
            &[("lg-sync-1", "Mesin Cuci 1", "DEVICE_WASHER")],
        );
        assert_eq!(disabled_changed, 1);
        let is_active_flag: i64 = conn
            .query_row(
                "SELECT is_active FROM machines WHERE external_id = 'lg-sync-2'",
                [],
                |r| r.get(0),
            )
            .unwrap();
        assert_eq!(is_active_flag, 0);
    }

    #[test]
    fn test_rust_parity_outbox_sequence_machine_sort_and_idempotency() {
        let conn = open_mem_db();
        init_db_on(&conn).unwrap();

        // 1. has_pending_wa_outbox_for_order_with_conn must ONLY match event_type='complete'
        save_wa_outbox_with_meta_conn(&conn, "081234567890", "masuk", Some("Mesin_Cuci_1"), Some("cucian_masuk"), Some(77));
        assert!(
            !has_pending_wa_outbox_for_order_with_conn(&conn, 77),
            "pending cucian_masuk outbox must NOT suppress completion WA"
        );
        save_wa_outbox_with_meta_conn(&conn, "081234567890", "selesai", Some("Mesin_Cuci_1"), Some("complete"), Some(77));
        assert!(has_pending_wa_outbox_for_order_with_conn(&conn, 77));

        // 2. extract_machine_number uses LAST digit group matching Python/Flutter
        assert_eq!(extract_machine_number("LG 10kg #2"), 2);
        assert_eq!(extract_machine_number("Mesin Cuci 10"), 10);
        assert_eq!(extract_machine_number("Dryer Tanpa Angka"), i64::MAX);

        // 3. machine_type backfill from key on init_db_on
        conn.execute(
            "INSERT INTO machines (name, url, key, machine_type, provider, is_active) VALUES ('Bardi X', 'Bardi_X', 'pengering', 'cuci', 'tuya', 1)",
            [],
        ).unwrap();
        init_db_on(&conn).unwrap();
        let mtype: String = conn
            .query_row("SELECT machine_type FROM machines WHERE name = 'Bardi X'", [], |r| r.get(0))
            .unwrap();
        assert_eq!(mtype, "pengering");

        // 4. get_current_wash_sequence picks latest non-completed order & ignores Cancelled/Failed usages
        conn.execute(
            "INSERT INTO transactions (nama, harga, type, stock, is_unlimited_stock, machine_type, created_at) VALUES ('Cuci', 10000, 0, 10, 0, 'cuci', '2026-12-16 09:00:00')",
            [],
        ).unwrap();
        let item_id = conn.last_insert_rowid();
        let o1 = create_order_with_conn(
            &conn,
            &CreateOrderInput {
                customer_name: "Budi".into(),
                customer_phone: Some("081111111111".into()),
                items: vec![OrderItemInput { item_id, quantity: 1.0, note: None }],
                client_order_id: Some("cid-order-1".into()),
                qris_id: Some("QRIS-1".into()),
                ..Default::default()
            },
        ).unwrap();
        // Idempotency: re-submitting same client_order_id or qris_id returns exact same ID & does NOT double-deduct stock!
        let o1_dup_cid = create_order_with_conn(
            &conn,
            &CreateOrderInput {
                customer_name: "Budi".into(),
                customer_phone: Some("081111111111".into()),
                items: vec![OrderItemInput { item_id, quantity: 1.0, note: None }],
                client_order_id: Some("cid-order-1".into()),
                ..Default::default()
            },
        ).unwrap();
        let o1_dup_qris = create_order_with_conn(
            &conn,
            &CreateOrderInput {
                customer_name: "Budi".into(),
                customer_phone: Some("081111111111".into()),
                items: vec![OrderItemInput { item_id, quantity: 1.0, note: None }],
                qris_id: Some("QRIS-1".into()),
                ..Default::default()
            },
        ).unwrap();
        assert_eq!(o1_dup_cid.id, o1.id);
        assert_eq!(o1_dup_qris.id, o1.id);
        let remaining_stock: i64 = conn
            .query_row("SELECT stock FROM transactions WHERE id = ?1", params![item_id], |r| r.get(0))
            .unwrap();
        assert_eq!(remaining_stock, 9, "deduplicated order must deduct stock only once");

        // Expense idempotency
        let e1 = create_expense_with_idempotency_conn(&conn, "Sabun", 25000, Some("2026-12-16"), Some("exp-uuid-1")).unwrap();
        let e2 = create_expense_with_idempotency_conn(&conn, "Sabun", 25000, Some("2026-12-16"), Some("exp-uuid-1")).unwrap();
        assert_eq!(e1.id, e2.id);

        // Cancelled usage rows must NOT inflate wash sequence
        conn.execute(
            "INSERT INTO machine_usage_history (machine_id, machine_name, order_id, customer_name, status, started_at, created_at) VALUES (1, 'Mesin Cuci 1', ?1, 'Budi', 'Cancelled', '2026-12-16 10:00:00', '2026-12-16 10:00:00')",
            params![o1.id],
        ).unwrap();
        conn.execute(
            "INSERT INTO machine_usage_history (machine_id, machine_name, order_id, customer_name, status, started_at, created_at) VALUES (1, 'Mesin Cuci 1', ?1, 'Budi', 'Failed', '2026-12-16 10:05:00', '2026-12-16 10:05:00')",
            params![o1.id],
        ).unwrap();
        assert_eq!(get_current_wash_sequence_with_conn(&conn, Some("081111111111"), Some("Budi")), 1);

        // Renaming active machine onto soft-deleted machine name must NOT fail with UNIQUE constraint
        conn.execute(
            "INSERT INTO machines (name, url, key, machine_type, provider, is_active) VALUES ('Archived Washer', 'Archived_Washer', 'cuci', 'cuci', 'manual', 0)",
            [],
        ).unwrap();
        conn.execute(
            "INSERT INTO machines (name, url, key, machine_type, provider, is_active) VALUES ('Active Washer', 'Active_Washer', 'cuci', 'cuci', 'manual', 1)",
            [],
        ).unwrap();
        let active_id = conn.last_insert_rowid();
        assert!(save_machine_with_meta_with_conn(&conn, "Archived Washer", "Active_Washer", "cuci", Some(active_id), Some("manual"), None));
    }

    #[test]
    fn thinq_cloud_swap_occupied_guard_and_two_pass_cancel_usage() {
        let conn = Connection::open_in_memory().unwrap();
        init_db_on(&conn).unwrap();

        // 1. Initial sync with 2 washers
        sync_thinq_machines_with_conn(
            &conn,
            &[
                ("lg-swap-1111", "Mesin Cuci 1", "DEVICE_WASHER"),
                ("lg-swap-2222", "Mesin Cuci 2", "DEVICE_WASHER"),
            ],
        );

        // 2. Cloud-side alias swap (Mesin Cuci 1 <-> Mesin Cuci 2) when both are idle -> clean swap, ZERO (suffix) scars!
        sync_thinq_machines_with_conn(
            &conn,
            &[
                ("lg-swap-1111", "Mesin Cuci 2", "DEVICE_WASHER"),
                ("lg-swap-2222", "Mesin Cuci 1", "DEVICE_WASHER"),
            ],
        );
        let swapped = get_all_machines_with_conn(&conn);
        let d1 = swapped.iter().find(|m| m.external_id.as_deref() == Some("lg-swap-1111")).unwrap();
        let d2 = swapped.iter().find(|m| m.external_id.as_deref() == Some("lg-swap-2222")).unwrap();
        assert_eq!(d1.name, "Mesin Cuci 2");
        assert_eq!(d2.name, "Mesin Cuci 1");

        // 3. Occupy Mesin Cuci 2 in active_timers -> cloud rename MUST NOT orphan active customer!
        save_active_timer_with_conn(
            &conn,
            &SaveActiveTimerParams {
                entity_id: "Mesin_Cuci_2".into(),
                end_time: "2099-01-01 12:00:00".into(),
                source: "customer".into(),
                duration_minutes: 40,
                customer_name: Some("Siti".into()),
                customer_phone: Some("081234567890".into()),
                last_remain_seconds: Some(1200),
                is_running: true,
                run_state: "Washing".into(),
                wa_start_sent: true,
                wa_completion_sent: false,
                started_at: None,
                order_id: Some(77),
            },
        );
        sync_thinq_machines_with_conn(
            &conn,
            &[
                ("lg-swap-1111", "Washer Renamed In Cloud", "DEVICE_WASHER"),
                ("lg-swap-2222", "Mesin Cuci 1", "DEVICE_WASHER"),
            ],
        );
        let during_active = get_all_machines_with_conn(&conn);
        let d1_active = during_active.iter().find(|m| m.external_id.as_deref() == Some("lg-swap-1111")).unwrap();
        assert_eq!(
            d1_active.name, "Mesin Cuci 2",
            "occupied washer name must NOT be changed by hourly ThinQ cloud sync"
        );

        // 4. Duplicate cloud aliases keep distinct URLs across repeated syncs (2nd sync is 0-change no-op)
        let conn2 = Connection::open_in_memory().unwrap();
        init_db_on(&conn2).unwrap();
        sync_thinq_machines_with_conn(
            &conn2,
            &[
                ("lg-dup-aaaa", "Mesin Cuci", "DEVICE_WASHER"),
                ("lg-dup-bbbb", "Mesin Cuci", "DEVICE_WASHER"),
            ],
        );
        let second_changed = sync_thinq_machines_with_conn(
            &conn2,
            &[
                ("lg-dup-aaaa", "Mesin Cuci", "DEVICE_WASHER"),
                ("lg-dup-bbbb", "Mesin Cuci", "DEVICE_WASHER"),
            ],
        );
        assert_eq!(second_changed, 0, "duplicate cloud aliases must remain stable with 0 updates on 2nd sync");
        let dup_rows = get_all_machines_with_conn(&conn2);
        assert_ne!(dup_rows[0].url, dup_rows[1].url, "duplicate cloud aliases must keep distinct urls");

        // 5. Strict 2-pass cancel_latest_booking_usage_with_conn with swapped url/name
        let _ = configure_connection(&conn2);
        conn2.execute("DELETE FROM machines", []).unwrap();
        conn2.execute(
            "INSERT INTO machines (id, name, url, key, machine_type, provider, is_active) VALUES (10, 'Mesin Cuci 2', 'Mesin_Cuci_1', 'cuci', 'cuci', 'lg_thinq', 1)",
            [],
        ).unwrap();
        conn2.execute(
            "INSERT INTO machines (id, name, url, key, machine_type, provider, is_active) VALUES (20, 'Mesin Cuci 1', 'Mesin_Cuci_2', 'cuci', 'cuci', 'lg_thinq', 1)",
            [],
        ).unwrap();
        conn2.execute(
            "INSERT INTO machine_usage_history (order_id, machine_id, machine_name, customer_name, status, started_at, created_at) VALUES (500, 10, 'Mesin Cuci 2', 'Ani', 'Success', '2026-12-16 10:00:00', '2026-12-16 10:00:00')",
            [],
        ).unwrap();
        let row_m2 = conn2.last_insert_rowid();
        conn2.execute(
            "INSERT INTO machine_usage_history (order_id, machine_id, machine_name, customer_name, status, started_at, created_at) VALUES (500, 20, 'Mesin Cuci 1', 'Ani', 'Success', '2026-12-16 10:01:00', '2026-12-16 10:01:00')",
            [],
        ).unwrap();
        let row_m1 = conn2.last_insert_rowid();

        let reverted = cancel_latest_booking_usage_with_conn(&conn2, "Mesin_Cuci_1", Some("Ani"), Some(500));
        assert_eq!(reverted, 1);
        let st_m1: String = conn2.query_row("SELECT status FROM machine_usage_history WHERE id = ?1", params![row_m1], |r| r.get(0)).unwrap();
        let st_m2: String = conn2.query_row("SELECT status FROM machine_usage_history WHERE id = ?1", params![row_m2], |r| r.get(0)).unwrap();
        assert_eq!(st_m1, "Cancelled", "must cancel Mesin Cuci 1 (id=20), NOT Mesin Cuci 2");
        assert_eq!(st_m2, "Success", "Mesin Cuci 2 (id=10) with stale url='Mesin_Cuci_1' must stay untouched");
    }

    #[test]
    fn switching_tuya_machine_to_manual_normalizes_url_to_dash() {
        let conn = Connection::open_in_memory().unwrap();
        init_db_on(&conn).unwrap();
        assert!(save_machine_with_meta_with_conn(
            &conn,
            "Pengering 1",
            "Pengering_1",
            "pengering",
            None,
            Some("tuya"),
            Some("plug-abc-123"),
        ));
        let row = get_all_machines_with_conn(&conn).into_iter().next().unwrap();
        assert_eq!(row.provider, "tuya");
        assert_eq!(row.url, "Pengering_1");

        // Even if caller forgets to rewrite url to "-", switching from tuya -> manual MUST set url = "-".
        assert!(save_machine_with_meta_with_conn(
            &conn,
            "Pengering 1",
            "Pengering_1",
            "pengering",
            Some(row.id),
            Some("manual"),
            None,
        ));
        let updated = get_all_machines_with_conn(&conn).into_iter().next().unwrap();
        assert_eq!(updated.provider, "manual");
        assert_eq!(updated.external_id, None);
        assert_eq!(updated.url, "-");
    }
}
