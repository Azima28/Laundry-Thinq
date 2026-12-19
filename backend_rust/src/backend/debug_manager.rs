use chrono::Local;
use serde::{Deserialize, Serialize};
use std::collections::VecDeque;
use std::sync::{LazyLock, Mutex};
use tokio::sync::broadcast;

/// Maximum number of log entries retained in the in-memory ring buffer.
pub const LOG_BUFFER_MAX: usize = 1000;
/// Default SSE keep-alive heartbeat interval in seconds (`debug_manager.py:103`).
pub const DEBUG_SSE_KEEP_ALIVE_TIMEOUT: u64 = 5;
const DEBUG_CHANNEL_CAPACITY: usize = 2048;

/// Single captured debug log entry serialized with `"type"` key for live SSE viewers.
#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
pub struct LogEntry {
    pub time: String,
    pub msg: String,
    #[serde(rename = "type")]
    pub log_type: String,
}

static LOG_BUFFER: LazyLock<Mutex<VecDeque<LogEntry>>> =
    LazyLock::new(|| Mutex::new(VecDeque::with_capacity(LOG_BUFFER_MAX)));

static DEBUG_TX: LazyLock<broadcast::Sender<String>> =
    LazyLock::new(|| broadcast::channel(DEBUG_CHANNEL_CAPACITY).0);

fn push_ring_entry(buf: &mut VecDeque<LogEntry>, entry: LogEntry) {
    while buf.len() >= LOG_BUFFER_MAX {
        buf.pop_front();
    }
    buf.push_back(entry);
}

/// Appends one or more newline-delimited log lines to the 1000-entry ring buffer
/// and broadcasts each entry as JSON to live debug stream subscribers.
pub fn log(msg: &str, log_type: &str) {
    if msg.is_empty() {
        return;
    }
    let now_str = Local::now().format("%H:%M:%S").to_string();
    let stream_kind = if log_type.is_empty() {
        "stdout"
    } else {
        log_type
    };

    for raw_line in msg.split('\n') {
        let line_str = raw_line.trim_end_matches('\r');
        if line_str.is_empty() {
            continue;
        }
        let entry = LogEntry {
            time: now_str.clone(),
            msg: line_str.to_string(),
            log_type: stream_kind.to_string(),
        };

        {
            let mut guard = LOG_BUFFER.lock().unwrap_or_else(|e| e.into_inner());
            push_ring_entry(&mut guard, entry.clone());
        }

        if let Ok(json_data) = serde_json::to_string(&entry) {
            let _ = DEBUG_TX.send(json_data);
        }
    }
}

/// Logs a standard informational message (`log_type = "stdout"`).
pub fn log_stdout(msg: &str) {
    println!("{msg}");
    log(msg, "stdout");
}

/// Logs an error message (`log_type = "stderr"`).
pub fn log_stderr(msg: &str) {
    eprintln!("{msg}");
    log(msg, "stderr");
}

/// Alias for [`log_stderr`] logging an error message to stderr and the live debug stream.
pub fn log_error(msg: &str) {
    log_stderr(msg);
}

/// Prints and pushes an informational log line into the live debug buffer.
pub fn emit_log(msg: &str) {
    log_stdout(msg);
}

/// Prints and pushes an error log line into the live debug buffer.
pub fn emit_err(msg: &str) {
    log_stderr(msg);
}

/// Returns a snapshot copy of all buffered log entries in chronological order.
pub fn get_all_buffered_logs() -> Vec<LogEntry> {
    let guard = LOG_BUFFER.lock().unwrap_or_else(|e| e.into_inner());
    guard.iter().cloned().collect()
}

/// Returns up to the most recent `limit` buffered log entries.
pub fn get_recent_buffered_logs(limit: usize) -> Vec<LogEntry> {
    let guard = LOG_BUFFER.lock().unwrap_or_else(|e| e.into_inner());
    let skip = guard.len().saturating_sub(limit);
    guard.iter().skip(skip).cloned().collect()
}

/// Clears the in-memory debug log ring buffer.
pub fn clear_buffered_logs() {
    {
        let mut guard = LOG_BUFFER.lock().unwrap_or_else(|e| e.into_inner());
        guard.clear();
    }
    println!("[System] In-memory debug log buffer cleared by administrator.");
}

/// Subscribes to live JSON-serialized debug log events.
pub fn subscribe() -> broadcast::Receiver<String> {
    DEBUG_TX.subscribe()
}

/// Returns the shared debug broadcast sender.
pub fn broadcast_sender() -> &'static broadcast::Sender<String> {
    &DEBUG_TX
}

/// Builds the initial SSE handshake JSON payload matching legacy `debug_manager.py`.
pub fn handshake_entry() -> LogEntry {
    LogEntry {
        time: Local::now().format("%H:%M:%S").to_string(),
        msg: "[System] Connected to live debug stream.".to_string(),
        log_type: "stdout".to_string(),
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::sync::Mutex as TestMutex;

    static TEST_LOCK: LazyLock<TestMutex<()>> = LazyLock::new(|| TestMutex::new(()));

    #[test]
    fn ring_buffer_caps_at_1000_and_clears() {
        let _guard = TEST_LOCK.lock().unwrap_or_else(|e| e.into_inner());
        let mut ring = VecDeque::with_capacity(LOG_BUFFER_MAX);

        for i in 0..1050 {
            push_ring_entry(
                &mut ring,
                LogEntry {
                    time: "00:00:00".to_string(),
                    msg: format!("line-{i}"),
                    log_type: "stdout".to_string(),
                },
            );
        }
        assert_eq!(ring.len(), LOG_BUFFER_MAX);
        assert_eq!(ring.front().unwrap().msg, "line-50");
        assert_eq!(ring.back().unwrap().msg, "line-1049");

        ring.clear();
        assert!(ring.is_empty());

        let marker = format!(
            "[System] ring_buffer_test_{}",
            Local::now().timestamp_nanos_opt().unwrap_or_default()
        );
        log(&marker, "stdout");
        assert!(get_all_buffered_logs().iter().any(|e| e.msg == marker));
    }

    #[test]
    fn broadcast_serializes_type_field_and_delivers() {
        let _guard = TEST_LOCK.lock().unwrap_or_else(|e| e.into_inner());
        let mut rx = subscribe();
        let marker = format!(
            "[DB] Query error broadcast_{}",
            Local::now().timestamp_nanos_opt().unwrap_or_default()
        );

        log(&marker, "stderr");
        let mut found: Option<serde_json::Value> = None;
        while let Ok(raw_json) = rx.try_recv() {
            if let Ok(parsed) = serde_json::from_str::<serde_json::Value>(&raw_json) {
                if parsed["msg"] == marker {
                    found = Some(parsed);
                    break;
                }
            }
        }
        let parsed = found.expect("expected matching broadcast message");
        assert_eq!(parsed["type"], "stderr");
        assert!(parsed["time"].as_str().unwrap().len() == 8);
    }
}
