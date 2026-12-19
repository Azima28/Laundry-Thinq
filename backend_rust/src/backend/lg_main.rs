//! Standalone LG ThinQ API aggregator & JSON HTTP server (1:1 clone of `lg_main.py`).

use super::{config, debug_manager, lg_manager};
use chrono::Local;
use serde::{Deserialize, Serialize};
use serde_json::{json, Value};
use std::collections::HashMap;
use std::path::{Path, PathBuf};
use std::sync::{LazyLock, RwLock};
use std::time::Duration;
use tokio::io::{AsyncReadExt, AsyncWriteExt};
use tokio::net::TcpListener;

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
pub struct LgMainSettings {
    #[serde(default = "default_monitoring_interval")]
    pub monitoring_interval: u64,
    #[serde(default = "default_web_server_port")]
    pub web_server_port: u16,
    #[serde(default = "default_show_unmapped")]
    pub show_unmapped_data: bool,
}

fn default_monitoring_interval() -> u64 {
    30
}

fn default_web_server_port() -> u16 {
    4000
}

fn default_show_unmapped() -> bool {
    true
}

impl Default for LgMainSettings {
    fn default() -> Self {
        Self {
            monitoring_interval: default_monitoring_interval(),
            web_server_port: default_web_server_port(),
            show_unmapped_data: default_show_unmapped(),
        }
    }
}

static GLOBAL_STATE: LazyLock<RwLock<HashMap<String, Value>>> =
    LazyLock::new(|| RwLock::new(HashMap::new()));

fn settings_file_path() -> PathBuf {
    config::get_base_path().join("settings.json")
}

/// Loads `LgMainSettings` from an explicit `settings.json` path, preserving defaults for missing keys.
pub fn load_settings_from(path: &Path) -> LgMainSettings {
    let mut settings = LgMainSettings::default();
    if path.exists() {
        match std::fs::read_to_string(path) {
            Ok(raw) => match serde_json::from_str::<Value>(&raw) {
                Ok(val) => {
                    if let Some(iv) = val.get("monitoring_interval").and_then(Value::as_u64) {
                        settings.monitoring_interval = iv.max(1);
                    }
                    if let Some(port) = val.get("web_server_port").and_then(Value::as_u64) {
                        if let Ok(p) = u16::try_from(port) {
                            settings.web_server_port = p;
                        }
                    }
                    if let Some(show) = val.get("show_unmapped_data").and_then(Value::as_bool) {
                        settings.show_unmapped_data = show;
                    }
                }
                Err(err) => {
                    debug_manager::log_error(&format!("[!] Gagal membaca settings.json: {err}"))
                }
            },
            Err(err) => {
                debug_manager::log_error(&format!("[!] Gagal membaca settings.json: {err}"))
            }
        }
    }
    settings
}

/// Loads user settings from `settings.json` next to the executable.
pub fn load_settings() -> LgMainSettings {
    load_settings_from(&settings_file_path())
}

/// Returns a cloned snapshot of `GLOBAL_STATE` across all polled LG devices.
pub fn get_global_state() -> HashMap<String, Value> {
    GLOBAL_STATE
        .read()
        .unwrap_or_else(|e| e.into_inner())
        .clone()
}

/// Updates a single machine entry in `GLOBAL_STATE`.
pub fn set_global_device_state(name: &str, data: Value) {
    let mut guard = GLOBAL_STATE.write().unwrap_or_else(|e| e.into_inner());
    guard.insert(name.to_string(), data);
}

/// Serializes `GLOBAL_STATE` as a JSON object for `GET /` (`handle_status_request`).
pub fn handle_status_request() -> Value {
    let snapshot = get_global_state();
    serde_json::to_value(snapshot).unwrap_or_else(|_| json!({}))
}

/// Polls all discovered LG ThinQ devices once and populates `GLOBAL_STATE`.
pub async fn poll_all_devices_once() -> Result<usize, String> {
    let devices_info = lg_manager::discover_thinq_devices(false).await;
    let mut handles = Vec::with_capacity(devices_info.len());

    for dev in devices_info {
        handles.push(tokio::spawn(async move {
            let target_name = dev.name.replace(' ', "_");
            let attrs = lg_manager::get_machine_attributes(&target_name).await;
            if attrs.get("error").is_some() {
                (dev.name, attrs)
            } else {
                let entry = json!({
                    "device_id": dev.id,
                    "type": dev.device_type,
                    "is_online": attrs.get("is_online").cloned().unwrap_or(json!(true)),
                    "is_run_completed": attrs.get("is_run_completed").cloned().unwrap_or(json!(false)),
                    "features": attrs.get("features").cloned().unwrap_or_else(|| json!({})),
                    "raw_data": attrs.get("raw_data").cloned().unwrap_or_else(|| json!({})),
                    "last_update": Local::now().format("%H:%M:%S").to_string(),
                });
                (dev.name, entry)
            }
        }));
    }

    let mut count = 0usize;
    for h in handles {
        if let Ok((name, data)) = h.await {
            set_global_device_state(&name, data);
            count += 1;
        }
    }

    debug_manager::log_stdout(&format!(
        "[{}] Updated {} devices.",
        Local::now().format("%H:%M:%S"),
        count
    ));
    Ok(count)
}

/// Starts the standalone `GLOBAL_STATE` JSON HTTP server on `0.0.0.0:{port}`.
pub async fn start_web_server(
    rt: &tokio::runtime::Handle,
    port: u16,
) -> Result<tokio::task::JoinHandle<()>, String> {
    let listener = TcpListener::bind(("0.0.0.0", port))
        .await
        .map_err(|e| format!("Gagal bind standalone LG API server di port {port}: {e}"))?;

    let handle = rt.spawn(async move {
        loop {
            let Ok((mut socket, _addr)) = listener.accept().await else {
                break;
            };
            tokio::spawn(async move {
                let mut buf = [0u8; 1024];
                let _ = socket.read(&mut buf).await;
                let body = serde_json::to_string(&handle_status_request())
                    .unwrap_or_else(|_| "{}".to_string());
                let response = format!(
                    "HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nContent-Length: {}\r\nConnection: close\r\n\r\n{}",
                    body.len(),
                    body
                );
                let _ = socket.write_all(response.as_bytes()).await;
            });
        }
    });
    Ok(handle)
}

/// Runs the standalone LG ThinQ API aggregator loop + JSON web server.
pub async fn run_api_mode(rt: &tokio::runtime::Handle, settings: LgMainSettings) {
    let port = settings.web_server_port;
    let interval = settings.monitoring_interval.max(1);

    debug_manager::log_stdout("[*] API SERVER AKTIF");
    debug_manager::log_stdout(&format!("[*] Port: {port} | Refresh: {interval}s"));
    debug_manager::log_stdout(&format!("[*] URL: http://localhost:{port}/"));

    let server_handle = match start_web_server(rt, port).await {
        Ok(h) => Some(h),
        Err(err) => {
            debug_manager::log_error(&format!("[!] Error starting standalone web server: {err}"));
            None
        }
    };

    loop {
        if let Err(err) = poll_all_devices_once().await {
            debug_manager::log_error(&format!("[!] Error: {err}"));
            if let Some(h) = server_handle {
                h.abort();
            }
            break;
        }
        tokio::time::sleep(Duration::from_secs(interval)).await;
    }
}

/// Entrypoint parity for `lg_main.py` standalone server mode.
pub fn run_standalone(rt: &tokio::runtime::Handle) {
    debug_manager::log_stdout("      LG ThinQ Standalone API Server");
    debug_manager::log_stdout(&"=".repeat(40));

    let cfg = lg_manager::load_lg_config();
    let has_token = cfg
        .get("pat_token")
        .and_then(Value::as_str)
        .map(|s| !s.trim().is_empty())
        .unwrap_or(false)
        || cfg
            .get("refresh_token")
            .and_then(Value::as_str)
            .map(|s| !s.trim().is_empty())
            .unwrap_or(false);

    if !has_token {
        debug_manager::log_stdout("[LG Main] Belum ada token ThinQ di config.json.");
        return;
    }

    let settings = load_settings();
    rt.spawn(async move {
        run_api_mode(
            &tokio::runtime::Handle::current(),
            settings,
        )
        .await;
    });
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn loads_settings_with_overrides_and_defaults() {
        let dir = std::env::temp_dir().join(format!("smart_laundry_lg_main_{}", uuid::Uuid::new_v4()));
        std::fs::create_dir_all(&dir).unwrap();
        let file = dir.join("settings.json");
        std::fs::write(&file, r#"{"web_server_port": 4050}"#).unwrap();

        let loaded = load_settings_from(&file);
        assert_eq!(loaded.web_server_port, 4050);
        assert_eq!(loaded.monitoring_interval, 30);
        assert!(loaded.show_unmapped_data);

        let _ = std::fs::remove_dir_all(&dir);
    }

    #[test]
    fn global_state_json_serialization() {
        set_global_device_state("Mesin_Cuci_Test", json!({"is_online": true}));
        let body = handle_status_request();
        assert_eq!(body["Mesin_Cuci_Test"]["is_online"], json!(true));
    }
}
