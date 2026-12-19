use super::debug_manager;
use base64::{engine::general_purpose::STANDARD, Engine as _};
use serde::Serialize;
use serde_json::{json, Value};
use std::path::{Path, PathBuf};
use std::sync::{LazyLock, RwLock};

/// Shared XOR and HMAC-SHA256 secret key matching legacy Python `config.py` / `database.py`.
pub const SECRET_KEY: &[u8] = b"AzimaSecretKey2026";
pub const HOST: &str = "0.0.0.0";
pub const DASHBOARD_PORT: u16 = 5000;
pub const API_PORT: u16 = 5001;
pub const PERINTAH_HIDUP: &str = "on";
pub const PERINTAH_MATI: &str = "off";
pub const MONITORING_INTERVAL: u64 = 30;
pub const WORKER_THREADS: usize = 32;
pub const SSE_KEEP_ALIVE_TIMEOUT: u64 = 15;
pub const REQUEST_TIMEOUT: u64 = 5;
pub const DEBUG: bool = true;

static CONFIG_CACHE: LazyLock<RwLock<Option<Value>>> = LazyLock::new(|| RwLock::new(None));

/// Returns the executable's directory, falling back to the current working directory.
pub fn get_base_path() -> PathBuf {
    if let Ok(exe_path) = std::env::current_exe() {
        if let Some(parent) = exe_path.parent() {
            return parent.to_path_buf();
        }
    }
    std::env::current_dir().unwrap_or_else(|_| PathBuf::from("."))
}

/// Returns `%APPDATA%\SmartLaundry` on Windows (without pulling Win8+ `combase.dll`) and ensures it exists.
pub fn app_data_dir() -> PathBuf {
    #[cfg(windows)]
    let base = std::env::var_os("APPDATA")
        .filter(|v| !v.is_empty())
        .map(PathBuf::from)
        .or_else(|| {
            std::env::var_os("USERPROFILE")
                .filter(|v| !v.is_empty())
                .map(|p| PathBuf::from(p).join("AppData").join("Roaming"))
        });
    #[cfg(not(windows))]
    let base = std::env::var_os("XDG_CONFIG_HOME")
        .filter(|v| !v.is_empty())
        .map(PathBuf::from)
        .or_else(|| {
            std::env::var_os("HOME")
                .filter(|v| !v.is_empty())
                .map(|p| PathBuf::from(p).join(".config"))
        });

    let dir = match base {
        Some(p) => p.join("SmartLaundry"),
        None => get_base_path().join("SmartLaundry"),
    };
    let _ = std::fs::create_dir_all(&dir);
    dir
}

/// Collects candidate base directories for seeding initial `config.json` / `devices.json`,
/// checking executable directory (+ ancestors up to workspace root) and current working directory.
fn candidate_seed_dirs() -> Vec<PathBuf> {
    let mut dirs = Vec::new();
    let base = get_base_path();
    dirs.push(base.clone());
    dirs.push(base.join("resources"));
    for anc in base.ancestors().skip(1).take(4) {
        dirs.push(anc.to_path_buf());
    }
    if let Ok(cwd) = std::env::current_dir() {
        dirs.push(cwd.clone());
        for anc in cwd.ancestors().skip(1).take(3) {
            dirs.push(anc.to_path_buf());
        }
    }
    dirs
}

/// Resolves a file inside `data_root` (optionally under `subfolder`), seeding it from the first
/// matching directory in `seed_dirs` if missing.
pub fn resolve_appdata_file_in(
    data_root: &Path,
    seed_dirs: &[PathBuf],
    filename: &str,
    subfolder: Option<&str>,
) -> PathBuf {
    let mut data_dir = data_root.to_path_buf();
    if let Some(sub) = subfolder.filter(|s| !s.is_empty()) {
        data_dir = data_dir.join(sub);
    }
    let _ = std::fs::create_dir_all(&data_dir);
    let target = data_dir.join(filename);

    if !target.exists() {
        for base in seed_dirs {
            let mut candidate = base.clone();
            if let Some(sub) = subfolder.filter(|s| !s.is_empty()) {
                candidate = candidate.join(sub);
            }
            candidate = candidate.join(filename);
            if candidate.is_file() {
                if let Err(err) = std::fs::copy(&candidate, &target) {
                    debug_manager::log_error(&format!("[Config] Error copying {filename}: {err}"));
                } else {
                    debug_manager::log_stdout(&format!(
                        "[Config] Initialized {filename} at {} (seeded from {})",
                        target.display(),
                        candidate.display()
                    ));
                }
                break;
            }
        }
    }

    target
}

/// Resolves a file path inside `%APPDATA%\SmartLaundry` (optionally under `subfolder`),
/// seeding it from the executable directory, current working directory, or parent directories if missing.
pub fn resolve_appdata_file(filename: &str, subfolder: Option<&str>) -> PathBuf {
    resolve_appdata_file_in(&app_data_dir(), &candidate_seed_dirs(), filename, subfolder)
}

/// Path to `%APPDATA%\SmartLaundry\config.json`.
pub fn config_json_path() -> PathBuf {
    resolve_appdata_file("config.json", None)
}

/// Path to `%APPDATA%\SmartLaundry\smartplug_controller\devices.json`.
pub fn devices_json_path() -> PathBuf {
    resolve_appdata_file("devices.json", Some("smartplug_controller"))
}

/// Resolves `laundry.db` path, honoring an absolute `db_path` override in `config.json`.
pub fn db_path() -> PathBuf {
    let cfg = cached_config();
    if let Some(raw_path) = cfg.get("db_path").and_then(Value::as_str) {
        let trimmed = raw_path.trim();
        if !trimmed.is_empty() {
            let candidate = PathBuf::from(trimmed);
            if candidate.is_absolute() {
                return candidate;
            }
        }
    }
    app_data_dir().join("laundry.db")
}

/// XORs each byte against the repeating key.
pub fn xor_bytes_with_key(data: &[u8], key: &[u8]) -> Vec<u8> {
    if key.is_empty() {
        return data.to_vec();
    }
    data.iter()
        .enumerate()
        .map(|(i, b)| b ^ key[i % key.len()])
        .collect()
}

/// XOR-obfuscates a UTF-8 string with `SECRET_KEY` and encodes as standard Base64.
pub fn encrypt_str(data: &str) -> String {
    encrypt_str_with_key(data, SECRET_KEY)
}

/// XOR-obfuscates a UTF-8 string with a custom key and encodes as standard Base64.
pub fn encrypt_str_with_key(data: &str, key: &[u8]) -> String {
    let xor_bytes = xor_bytes_with_key(data.as_bytes(), key);
    STANDARD.encode(xor_bytes)
}

/// Decodes Base64 and XOR-decrypts using `SECRET_KEY`, falling back to plaintext on invalid input.
pub fn decrypt_str(encoded: &str) -> String {
    decrypt_str_with_key(encoded, SECRET_KEY)
}

/// Decodes Base64 and XOR-decrypts using a custom key, falling back to plaintext on invalid input.
pub fn decrypt_str_with_key(encoded: &str, key: &[u8]) -> String {
    let Ok(xor_bytes) = STANDARD.decode(encoded.as_bytes()) else {
        return encoded.to_string();
    };
    let decrypted = xor_bytes_with_key(&xor_bytes, key);
    String::from_utf8(decrypted).unwrap_or_else(|_| encoded.to_string())
}

/// Loads JSON configuration from a specific path, transparently supporting encrypted or plaintext JSON.
pub fn load_config_from(path: &Path) -> Value {
    if !path.exists() {
        return json!({});
    }
    let Ok(raw) = std::fs::read_to_string(path) else {
        return json!({});
    };
    let content = raw.trim();
    if content.is_empty() {
        return json!({});
    }
    // Unencrypted legacy files start directly with a JSON object brace.
    let json_text = if content.starts_with('{') {
        content.to_string()
    } else {
        decrypt_str(content)
    };

    match serde_json::from_str::<Value>(&json_text) {
        Ok(val) if val.is_object() => val,
        Ok(val) => val,
        Err(err) => {
            debug_manager::log_error(&format!("[Config] Error parsing {}: {err}", path.display()));
            json!({})
        }
    }
}

/// Saves JSON configuration to a specific path with 4-space indentation and XOR+Base64 encryption.
pub fn save_config_to(path: &Path, config: &Value) -> bool {
    if let Some(parent) = path.parent() {
        if let Err(err) = std::fs::create_dir_all(parent) {
            debug_manager::log_error(&format!(
                "[Config] Error creating directory {}: {err}",
                parent.display()
            ));
            return false;
        }
    }
    let mut buf = Vec::new();
    let formatter = serde_json::ser::PrettyFormatter::with_indent(b"    ");
    let mut ser = serde_json::Serializer::with_formatter(&mut buf, formatter);
    if let Err(err) = config.serialize(&mut ser) {
        debug_manager::log_error(&format!("[Config] Error serializing config: {err}"));
        return false;
    }
    let Ok(plain_text) = String::from_utf8(buf) else {
        return false;
    };
    let encrypted_text = encrypt_str(&plain_text);
    if let Err(err) = std::fs::write(path, encrypted_text) {
        debug_manager::log_error(&format!(
            "[Config] Error saving {}: {err}",
            path.display()
        ));
        return false;
    }
    true
}

/// Loads configuration from `config_json_path()` and updates the in-memory cache.
pub fn load_config() -> Value {
    let cfg = load_config_from(&config_json_path());
    if let Ok(mut guard) = CONFIG_CACHE.write() {
        *guard = Some(cfg.clone());
    }
    cfg
}

/// Alias for `load_config()` matching Python `config.get_config()`.
pub fn get_config() -> Value {
    load_config()
}

/// Reloads configuration from disk into the in-memory cache.
pub fn reload_config() -> Value {
    load_config()
}

/// Encrypts and writes `config` to `config_json_path()`, updating the cached copy on success.
pub fn save_config(config: &Value) -> bool {
    let ok = save_config_to(&config_json_path(), config);
    if ok {
        if let Ok(mut guard) = CONFIG_CACHE.write() {
            *guard = Some(config.clone());
        }
    }
    ok
}

fn cached_config() -> Value {
    if let Ok(guard) = CONFIG_CACHE.read() {
        if let Some(cfg) = guard.as_ref() {
            return cfg.clone();
        }
    }
    load_config()
}

fn cfg_str(key: &str, default: &str) -> String {
    cached_config()
        .get(key)
        .and_then(Value::as_str)
        .map(str::to_string)
        .unwrap_or_else(|| default.to_string())
}

fn cfg_u64(key: &str, default: u64) -> u64 {
    cached_config()
        .get(key)
        .and_then(Value::as_u64)
        .unwrap_or(default)
}

/// Configured bind host (`"127.0.0.1"`, `"localhost"`, and `""` normalize to `"0.0.0.0"`).
pub fn configured_host() -> String {
    let host = cfg_str("host", HOST);
    if matches!(host.as_str(), "127.0.0.1" | "localhost" | "") {
        HOST.to_string()
    } else {
        host
    }
}

pub fn configured_local_address() -> String {
    cfg_str("local_address", "")
}

pub fn configured_dashboard_port() -> u16 {
    u16::try_from(cfg_u64("dashboard_port", u64::from(DASHBOARD_PORT))).unwrap_or(DASHBOARD_PORT)
}

pub fn configured_api_port() -> u16 {
    u16::try_from(cfg_u64("api_port", u64::from(API_PORT))).unwrap_or(API_PORT)
}

pub fn configured_perintah_hidup() -> String {
    cfg_str("perintah_hidup", PERINTAH_HIDUP)
}

pub fn configured_perintah_mati() -> String {
    cfg_str("perintah_mati", PERINTAH_MATI)
}

pub fn configured_monitoring_interval() -> u64 {
    cfg_u64("monitoring_interval", MONITORING_INTERVAL)
}

pub fn configured_worker_threads() -> usize {
    usize::try_from(cfg_u64("worker_threads", WORKER_THREADS as u64)).unwrap_or(WORKER_THREADS)
}

pub fn configured_sse_keep_alive_timeout() -> u64 {
    cfg_u64("sse_keep_alive_timeout", SSE_KEEP_ALIVE_TIMEOUT)
}

pub fn configured_request_timeout() -> u64 {
    cfg_u64("request_timeout", REQUEST_TIMEOUT)
}

pub fn configured_debug() -> bool {
    cached_config()
        .get("debug")
        .and_then(Value::as_bool)
        .unwrap_or(DEBUG)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn xor_encrypt_decrypt_roundtrip_and_plaintext_fallback() {
        let samples = [
            "Smart Laundry Pro 2026",
            "{\"biz_name\":\"Azima Laundry\",\"port\":5000}",
            "Pelanggan: Siti & Budi (Rp 25.000)",
        ];
        for sample in samples {
            let encrypted = encrypt_str(sample);
            assert_ne!(encrypted, sample);
            assert_eq!(decrypt_str(&encrypted), sample);
        }

        // Exact cross-language vector generated by Python config.py xor_encrypt_decrypt
        let py_plain = r#"{"biz_name":"Azima"}"#;
        let py_cipher = "OlgLBBsMCwIfAFZxRzhIWV9XYwc=";
        assert_eq!(encrypt_str(py_plain), py_cipher);
        assert_eq!(decrypt_str(py_cipher), py_plain);

        assert_eq!(decrypt_str("not-base64!!!"), "not-base64!!!");
        assert_eq!(decrypt_str("Pelanggan Biasa"), "Pelanggan Biasa");
    }

    #[test]
    fn save_and_load_config_in_temp_dir() {
        let mut temp_path = std::env::temp_dir();
        temp_path.push(format!(
            "smart_laundry_cfg_test_{}_{}.json",
            std::process::id(),
            uuid::Uuid::new_v4()
        ));

        let payload = json!({
            "biz_name": "Smart Laundry Test",
            "dashboard_port": 5000,
            "wa_master_enabled": true
        });
        assert!(save_config_to(&temp_path, &payload));

        let raw_disk = std::fs::read_to_string(&temp_path).unwrap();
        assert!(!raw_disk.trim_start().starts_with('{'));

        let loaded = load_config_from(&temp_path);
        assert_eq!(loaded, payload);

        // Legacy unencrypted JSON compatibility
        std::fs::write(&temp_path, r#"{"host":"0.0.0.0","api_port":5001}"#).unwrap();
        let legacy = load_config_from(&temp_path);
        assert_eq!(legacy["api_port"], 5001);

        let _ = std::fs::remove_file(&temp_path);
    }

    #[test]
    fn resolve_appdata_file_seeds_from_fallback_dir() {
        let root = std::env::temp_dir().join(format!("sl_cfg_seed_{}", uuid::Uuid::new_v4()));
        let app_dir = root.join("appdata");
        let seed_parent = root.join("workspace");
        let seed_nested = seed_parent.join("smartplug_controller");
        std::fs::create_dir_all(&seed_nested).unwrap();
        std::fs::write(seed_nested.join("devices.json"), r#"{"devices":[]}"#).unwrap();

        let missing = root.join("target_debug");
        let resolved = resolve_appdata_file_in(
            &app_dir,
            &[missing, seed_parent],
            "devices.json",
            Some("smartplug_controller"),
        );
        assert!(resolved.exists());
        assert_eq!(std::fs::read_to_string(&resolved).unwrap(), r#"{"devices":[]}"#);

        let _ = std::fs::remove_dir_all(&root);
    }
}
