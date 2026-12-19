//! Embedded HTTP/1.1 + SSE server and WhatsApp chatbot engine
//! (1:1 clone of `main.py` serving `DASHBOARD_PORT` 5000 and `API_PORT` 5001).

use super::{
    config, database, debug_manager, lg_manager, machine_manager, sse_manager, tuya_manager,
    wa_bridge,
};
#[cfg(feature = "native-wa")]
use super::wa_native;
use chrono::Local;
use rusqlite::{params, Connection, OptionalExtension};
use serde_json::{json, Map, Value};
use std::collections::{HashMap, HashSet};
use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::{LazyLock, Mutex, OnceLock};
use std::time::Duration;
use tokio::io::{AsyncReadExt, AsyncWriteExt};
use tokio::net::{TcpListener, TcpStream};
use tokio::sync::broadcast::error::RecvError;
use tokio::sync::watch;

const MAX_HEADER_BYTES: usize = 64 * 1024;
const MAX_BODY_BYTES: usize = 16 * 1024 * 1024;

static SERVERS_RUNNING: AtomicBool = AtomicBool::new(false);
static SHUTDOWN_TX: LazyLock<Mutex<Option<watch::Sender<bool>>>> =
    LazyLock::new(|| Mutex::new(None));

/// Parsed HTTP/1.1 request representation used by the embedded servers.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct HttpRequest {
    pub method: String,
    pub raw_target: String,
    pub raw_path: String,
    pub path: String,
    pub query: HashMap<String, String>,
    pub headers: HashMap<String, String>,
    pub body: Vec<u8>,
    pub remote_addr: String,
}

impl HttpRequest {
    /// Returns a query parameter value if present.
    pub fn query_param(&self, key: &str) -> Option<&str> {
        self.query.get(key).map(String::as_str)
    }

    /// Returns a query parameter parsed as `i64`, or `default` if absent/invalid.
    pub fn query_i64(&self, key: &str, default: i64) -> i64 {
        self.query
            .get(key)
            .and_then(|v| v.trim().parse::<i64>().ok())
            .unwrap_or(default)
    }

    /// Returns a header value matched case-insensitively.
    pub fn header(&self, name: &str) -> Option<&str> {
        self.headers.get(&name.to_lowercase()).map(String::as_str)
    }

    /// Parses the request body as JSON `Value`, returning `None` if empty or invalid JSON.
    pub fn json_body(&self) -> Option<Value> {
        if self.body.is_empty() {
            return None;
        }
        serde_json::from_slice::<Value>(&self.body).ok()
    }
}

/// Outgoing HTTP/1.1 response payload.
#[derive(Debug, Clone)]
pub struct HttpResponse {
    pub status: u16,
    pub content_type: &'static str,
    pub body: Vec<u8>,
}

impl HttpResponse {
    fn json_value(status: u16, value: &Value) -> Self {
        let body = serde_json::to_vec(value).unwrap_or_else(|_| b"{}".to_vec());
        Self {
            status,
            content_type: "application/json; charset=utf-8",
            body,
        }
    }

    fn json_pretty<T: serde::Serialize>(status: u16, value: &T) -> Self {
        let body = serde_json::to_vec_pretty(value).unwrap_or_else(|_| b"{}".to_vec());
        Self {
            status,
            content_type: "application/json; charset=utf-8",
            body,
        }
    }

    fn raw_json(status: u16, raw_bytes: Vec<u8>) -> Self {
        Self {
            status,
            content_type: "application/json; charset=utf-8",
            body: raw_bytes,
        }
    }

    fn text(status: u16, msg: impl Into<String>) -> Self {
        Self {
            status,
            content_type: "text/plain; charset=utf-8",
            body: msg.into().into_bytes(),
        }
    }

    #[cfg(feature = "native-wa")]
    fn html(status: u16, body: impl Into<String>) -> Self {
        Self {
            status,
            content_type: "text/html; charset=utf-8",
            body: body.into().into_bytes(),
        }
    }

    fn empty(status: u16) -> Self {
        Self {
            status,
            content_type: "text/plain; charset=utf-8",
            body: Vec::new(),
        }
    }
}

fn shared_proxy_client() -> Result<&'static reqwest::Client, String> {
    static CLIENT: OnceLock<reqwest::Client> = OnceLock::new();
    if let Some(c) = CLIENT.get() {
        return Ok(c);
    }
    let built = reqwest::Client::builder()
        .timeout(Duration::from_secs(15))
        .build()
        .map_err(|e| format!("HTTP client error: {e}"))?;
    let _ = CLIENT.set(built);
    Ok(CLIENT.get().expect("proxy HTTP client initialized"))
}

/// Initializes database/configs/workers, resumes persisted timers, and starts HTTP/SSE listeners
/// on `DASHBOARD_PORT` (5000) and `API_PORT` (5001).
pub fn start_backend_servers(rt: &tokio::runtime::Handle) {
    if SERVERS_RUNNING
        .compare_exchange(false, true, Ordering::SeqCst, Ordering::SeqCst)
        .is_err()
    {
        return;
    }

    debug_manager::log_stdout("\n>>> SMART LAUNDRY v2.0 (MONITORING-ONLY + WA) <<<");

    if let Err(err) = database::init_db() {
        debug_manager::log_stderr(&format!("[DB] Failed to initialize database: {err}"));
    }

    wa_bridge::load_wa_config();
    machine_manager::init_runtime(rt);
    lg_manager::reload_devices_from_db();

    #[cfg(feature = "native-wa")]
    wa_native::start_native_wa(rt);
    wa_bridge::start_outbox_worker(rt);

    // Resume persisted active timers BEFORE launching LG ThinQ & Tuya pollers so initial live
    // polls never overwrite customer_name/customer_phone with NULL in active_timers, while still
    // keeping TCP port 5000/5001 startup bind non-blocking!
    let rt_workers = rt.clone();
    rt.spawn(async move {
        let _ = tokio::task::spawn_blocking(|| {
            tuya_manager::rebind_existing_cz_devices_on_startup();
            machine_manager::resume_active_timers();
        })
        .await;
        lg_manager::start_lg_task(&rt_workers);
        tuya_manager::start_tuya_task(&rt_workers);
    });

    let host = config::configured_host();
    let dashboard_port = config::configured_dashboard_port();
    let api_port = config::configured_api_port();

    let (stop_tx, stop_rx) = watch::channel(false);
    {
        let mut guard = SHUTDOWN_TX.lock().unwrap_or_else(|e| e.into_inner());
        *guard = Some(stop_tx);
    }

    debug_manager::log_stdout(&format!(
        "[App] Dashboard: http://127.0.0.1:{dashboard_port} (Bind: {host}:{dashboard_port})"
    ));
    debug_manager::log_stdout(&format!(
        "[App] API:       http://127.0.0.1:{api_port} (Bind: {host}:{api_port})"
    ));
    #[cfg(feature = "native-wa")]
    debug_manager::log_stdout("[App] WA Native: http://127.0.0.1:3000 (Background Pure Rust Multi-Device)");
    #[cfg(not(feature = "native-wa"))]
    debug_manager::log_stdout("[App] WA Bridge: External Node.js wa_service (http://127.0.0.1:3000)");

    let dash_host = host.clone();
    let dash_rx = stop_rx.clone();
    rt.spawn(async move {
        run_http_listener(&dash_host, dashboard_port, false, dash_rx).await;
    });

    #[cfg(feature = "native-wa")]
    {
        let wa_rx = stop_rx.clone();
        rt.spawn(async move {
            run_wa_compat_listener("127.0.0.1", 3000, wa_rx).await;
        });
    }

    let api_rx = stop_rx;
    rt.spawn(async move {
        run_http_listener(&host, api_port, true, api_rx).await;
    });
}

/// Stops embedded HTTP/SSE listeners and background Tuya/WA workers.
pub fn stop_backend_servers() {
    SERVERS_RUNNING.store(false, Ordering::SeqCst);
    if let Some(tx) = SHUTDOWN_TX.lock().unwrap_or_else(|e| e.into_inner()).take() {
        let _ = tx.send(true);
    }
    tuya_manager::stop_tuya_task();
    wa_bridge::stop_outbox();
    #[cfg(feature = "native-wa")]
    wa_native::stop_native_wa();
    debug_manager::log_stdout("[App] Embedded backend servers stopped.");
}

/// Localhost port 3000 compatibility HTTP server backed directly by `wa_native`
/// (enabled only when built with the `native-wa` feature).
#[cfg(feature = "native-wa")]
async fn run_wa_compat_listener(host: &str, port: u16, mut stop_rx: watch::Receiver<bool>) {
    let bind_addr = format!("{host}:{port}");
    let listener = match TcpListener::bind(&bind_addr).await {
        Ok(l) => {
            debug_manager::log_stdout(&format!(
                "[WA HTTP] Compatibility listener active on http://{bind_addr}"
            ));
            l
        }
        Err(err) => {
            debug_manager::log_stderr(&format!(
                "[WA HTTP] Port {bind_addr} unavailable ({err}); in-process /api/wa/* routes remain active."
            ));
            return;
        }
    };

    loop {
        tokio::select! {
            accept_res = listener.accept() => {
                match accept_res {
                    Ok((mut stream, peer_addr)) => {
                        let peer_ip = peer_addr.ip().to_string();
                        tokio::spawn(async move {
                            let req = match read_http_request(&mut stream, peer_ip).await {
                                Ok(Some(r)) => r,
                                _ => return,
                            };
                            if req.method == "OPTIONS" {
                                let _ = write_http_response(&mut stream, &HttpResponse::empty(204)).await;
                                return;
                            }
                            let resp = route_wa_compat_request(&req).await;
                            let _ = write_http_response(&mut stream, &resp).await;
                        });
                    }
                    Err(_) => tokio::time::sleep(Duration::from_millis(50)).await,
                }
            }
            _ = stop_rx.changed() => {
                if *stop_rx.borrow() {
                    break;
                }
            }
        }
    }
}

#[cfg(feature = "native-wa")]
fn build_wa_qr_html_page(api_prefix: &str) -> String {
    format!(
        r#"<!DOCTYPE html>
<html lang="id">
<head>
<meta charset="utf-8">
<meta name="viewport" content="width=device-width,initial-scale=1">
<title>Smart Laundry POS - WhatsApp QR &amp; Status</title>
<style>
  body {{ font-family: 'Segoe UI', Tahoma, Arial, sans-serif; background:#f1f5f9; color:#0f172a; margin:0; padding:24px; display:flex; justify-content:center; }}
  .card {{ background:#fff; border:1px solid #cbd5e1; border-radius:16px; max-width:440px; width:100%; padding:24px; box-shadow:0 8px 24px rgba(15,23,42,.08); text-align:center; }}
  h2 {{ margin:0 0 6px; font-size:19px; }}
  .sub {{ font-size:13px; color:#64748b; margin:0 0 18px; }}
  .pill {{ display:inline-block; padding:6px 14px; border-radius:999px; font-weight:700; font-size:13px; margin-bottom:10px; }}
  .ok {{ background:#dcfce7; color:#166534; }}
  .off {{ background:#fee2e2; color:#991b1b; }}
  .meta {{ font-size:13px; color:#334155; margin-bottom:16px; }}
  .qrbox {{ background:#f8fafc; border:1px solid #e2e8f0; border-radius:12px; padding:16px; margin:12px 0; min-height:240px; display:flex; flex-direction:column; align-items:center; justify-content:center; }}
  .qrbox img {{ width:240px; height:240px; background:#fff; padding:8px; border-radius:8px; border:1px solid #cbd5e1; }}
  .url {{ font-family:Consolas, monospace; font-size:12px; background:#f8fafc; border:1px solid #e2e8f0; padding:8px 10px; border-radius:8px; color:#1e293b; word-break:break-all; margin-top:12px; }}
  .btns {{ display:flex; gap:8px; justify-content:center; margin-top:16px; }}
  button {{ border:none; border-radius:8px; padding:9px 14px; font-weight:700; cursor:pointer; font-size:13px; }}
  .btn-ref {{ background:#2563eb; color:#fff; }}
  .btn-out {{ background:#ef4444; color:#fff; }}
</style>
</head>
<body>
<div class="card">
  <h2>WhatsApp Background Service</h2>
  <p class="sub">Smart Laundry POS - Native Rust Multi-Device</p>
  <div id="pill" class="pill off">Memeriksa status...</div>
  <div id="meta" class="meta">-</div>
  <div id="qrbox" class="qrbox"><span id="qrmsg">Memuat status QR...</span></div>
  <div class="btns">
    <button class="btn-ref" onclick="refreshAll()">Cek Status / QR</button>
    <button class="btn-out" onclick="doLogout()">Logout / Reset Sesi</button>
  </div>
  <div class="url">URL Lokal QR: <strong id="localUrl"></strong></div>
</div>
<script>
var PREFIX = "{api_prefix}";
document.getElementById("localUrl").innerText = window.location.href;
function reqJson(method, path, cb) {{
  var xhr = new XMLHttpRequest();
  var sep = path.indexOf("?") >= 0 ? "&" : "?";
  xhr.open(method, PREFIX + path + sep + "format=json&_=" + new Date().getTime(), true);
  xhr.setRequestHeader("Accept", "application/json");
  xhr.onreadystatechange = function() {{
    if (xhr.readyState === 4) {{
      try {{ cb(xhr.status, JSON.parse(xhr.responseText)); }} catch (e) {{ cb(xhr.status, null); }}
    }}
  }};
  xhr.send();
}}
function refreshAll() {{
  reqJson("GET", "/status", function(code, st) {{
    var pill = document.getElementById("pill");
    var meta = document.getElementById("meta");
    var qrbox = document.getElementById("qrbox");
    if (!st) {{ pill.className = "pill off"; pill.innerText = "Offline"; return; }}
    if (st.connected) {{
      pill.className = "pill ok";
      pill.innerText = "Terhubung";
      meta.innerText = "Nomor: " + (st.phone || "-") + " (" + (st.pushname || "Kasir") + ")";
      qrbox.innerHTML = "<div style='color:#166534;font-weight:700;'>WhatsApp sudah tersambung &amp; aktif di background.</div>";
    }} else {{
      pill.className = "pill off";
      pill.innerText = "Terputus / Menunggu Scan";
      meta.innerText = st.error || "Silakan scan QR di bawah dengan WhatsApp HP.";
      reqJson("GET", "/qr", function(qcode, qd) {{
        if (qd && qd.qr) {{
          qrbox.innerHTML = "<img src='" + qd.qr + "' alt='QR WhatsApp'><div style='margin-top:8px;font-size:12px;color:#475569;'>" + (qd.message || "") + "</div>";
        }} else {{
          qrbox.innerHTML = "<span>" + ((qd && qd.message) || "Menunggu QR Code dari server WhatsApp...") + "</span>";
        }}
      }});
    }}
  }});
}}
function doLogout() {{
  if (!confirm("Putuskan sesi WhatsApp dan buat QR baru?")) return;
  reqJson("POST", "/logout", function() {{ setTimeout(refreshAll, 500); }});
}}
refreshAll();
setInterval(refreshAll, 2500);
</script>
</body>
</html>"#
    )
}

#[cfg(feature = "native-wa")]
async fn route_wa_compat_request(req: &HttpRequest) -> HttpResponse {
    let format_json = req
        .query
        .get("format")
        .map(|v| v.eq_ignore_ascii_case("json"))
        .unwrap_or(false);
    let wants_html = !format_json
        && req
            .header("accept")
            .map(|v| v.to_lowercase().contains("text/html"))
            .unwrap_or(false);
    match (req.method.as_str(), req.path.as_str()) {
        ("GET", "/health") => HttpResponse::json_value(200, &json!({ "status": "ok", "engine": "whatsapp-rust" })),
        ("GET", "/status") => HttpResponse::json_value(200, &wa_native::get_status_json()),
        ("GET", "/qr-page") => HttpResponse::html(200, build_wa_qr_html_page("")),
        ("GET", "/qr") => {
            if wants_html {
                HttpResponse::html(200, build_wa_qr_html_page(""))
            } else {
                match wa_native::get_qr_response().await {
                    Ok(v) => HttpResponse::json_value(200, &v),
                    Err((c, v)) => HttpResponse::json_value(c, &v),
                }
            }
        }
        ("POST", "/send") => {
            let Some(data) = non_empty_json_body(req) else {
                return HttpResponse::json_value(400, &json!({ "success": false, "error": "Missing phone or message" }));
            };
            let phone = data.get("phone").and_then(Value::as_str).unwrap_or("");
            let message = data.get("message").and_then(Value::as_str).unwrap_or("");
            match wa_native::send_text_message(phone, message).await {
                Ok(v) => HttpResponse::json_value(200, &v),
                Err((c, err)) => HttpResponse::json_value(c, &json!({ "success": false, "error": err })),
            }
        }
        ("GET" | "POST", "/logout") => {
            let res = wa_native::logout().await;
            HttpResponse::json_value(200, &res)
        }
        ("GET", "/open-gui") => {
            let _ = wa_native::ensure_client_started().await;
            HttpResponse::json_value(
                200,
                &json!({
                    "success": true,
                    "background_only": true,
                    "message": "WhatsApp berjalan di background (Native Rust Multi-Device)."
                }),
            )
        }
        ("GET", "/test-poll") => {
            let phone = req.query_param("phone").unwrap_or("");
            match wa_native::send_test_poll(phone).await {
                Ok(v) => HttpResponse::json_value(200, &v),
                Err((c, err)) => HttpResponse::json_value(c, &json!({ "success": false, "error": err })),
            }
        }
        ("GET", "/test-poll-result") => {
            HttpResponse::json_value(200, &wa_native::get_latest_poll_vote_json())
        }
        ("GET", "/debug/unpause") => {
            wa_native::clear_staff_cooldowns();
            HttpResponse::json_value(
                200,
                &json!({ "success": true, "message": "Semua jeda chatbot telah dihapus." }),
            )
        }
        _ => HttpResponse::json_value(404, &json!({ "error": "Not found" })),
    }
}

async fn run_http_listener(
    host: &str,
    port: u16,
    is_api_port: bool,
    mut stop_rx: watch::Receiver<bool>,
) {
    let bind_addr = format!("{host}:{port}");
    let listener = match TcpListener::bind(&bind_addr).await {
        Ok(l) => {
            debug_manager::log_stdout(&format!(
                "[HTTP] Listening on http://{bind_addr} ({})",
                if is_api_port { "API" } else { "Dashboard" }
            ));
            l
        }
        Err(err) => {
            debug_manager::log_stderr(&format!(
                "[HTTP] Failed to bind {bind_addr}: {err}"
            ));
            return;
        }
    };

    loop {
        tokio::select! {
            accept_res = listener.accept() => {
                match accept_res {
                    Ok((stream, peer_addr)) => {
                        let peer_ip = peer_addr.ip().to_string();
                        let client_stop = stop_rx.clone();
                        tokio::spawn(async move {
                            handle_client(stream, peer_ip, is_api_port, client_stop).await;
                        });
                    }
                    Err(err) => {
                        debug_manager::log_stderr(&format!("[HTTP] Accept error on {bind_addr}: {err}"));
                        tokio::time::sleep(Duration::from_millis(50)).await;
                    }
                }
            }
            _ = stop_rx.changed() => {
                if *stop_rx.borrow() {
                    break;
                }
            }
        }
    }
}

async fn handle_client(
    mut stream: TcpStream,
    peer_ip: String,
    is_api_port: bool,
    stop_rx: watch::Receiver<bool>,
) {
    let req = match read_http_request(&mut stream, peer_ip).await {
        Ok(Some(r)) => r,
        Ok(None) => return,
        Err(err) => {
            debug_manager::log_stderr(&format!("[HTTP] Bad request error: {err}"));
            let resp = HttpResponse::json_value(
                400,
                &json!({ "success": false, "error": format!("Bad request: {err}") }),
            );
            let _ = write_http_response(&mut stream, &resp).await;
            return;
        }
    };

    if req.method == "OPTIONS" {
        let _ = write_http_response(&mut stream, &HttpResponse::empty(204)).await;
        return;
    }

    if req.method == "GET" && req.path == "/events" {
        stream_sse_events(&mut stream, stop_rx).await;
        return;
    }

    if req.method == "GET" && req.path == "/api/debug/stream" {
        stream_debug_logs(&mut stream, stop_rx).await;
        return;
    }

    let resp = route_request(&req, is_api_port).await;
    let _ = write_http_response(&mut stream, &resp).await;
}

// ============================================================================
// HTTP/1.1 Parser, Percent-Decoder, Response Writer, & SSE Streams
// ============================================================================

/// Percent-decodes URL path segments or values (`%XX` -> UTF-8 bytes).
pub fn percent_decode(input: &str) -> String {
    let bytes = input.as_bytes();
    let mut out = Vec::with_capacity(bytes.len());
    let mut i = 0usize;
    while i < bytes.len() {
        if bytes[i] == b'%' && i + 2 < bytes.len() {
            let h1 = bytes[i + 1] as char;
            let h2 = bytes[i + 2] as char;
            if let (Some(d1), Some(d2)) = (h1.to_digit(16), h2.to_digit(16)) {
                out.push(((d1 << 4) | d2) as u8);
                i += 3;
                continue;
            }
        }
        out.push(bytes[i]);
        i += 1;
    }
    String::from_utf8_lossy(&out).into_owned()
}

/// Parses URL query parameters (`a=1&b=hello+world%21`) with `+` -> space and percent-decoding.
pub fn parse_query_string(query_str: &str) -> HashMap<String, String> {
    let mut map = HashMap::new();
    for pair in query_str.split('&') {
        if pair.is_empty() {
            continue;
        }
        let (raw_k, raw_v) = pair.split_once('=').unwrap_or((pair, ""));
        let k = percent_decode(&raw_k.replace('+', " "));
        let v = percent_decode(&raw_v.replace('+', " "));
        if !k.is_empty() {
            map.insert(k, v);
        }
    }
    map
}

fn find_header_end(buf: &[u8]) -> Option<(usize, usize)> {
    if let Some(pos) = buf.windows(4).position(|w| w == b"\r\n\r\n") {
        return Some((pos, 4));
    }
    if let Some(pos) = buf.windows(2).position(|w| w == b"\n\n") {
        return Some((pos, 2));
    }
    None
}

fn decode_chunked_body(raw: &[u8]) -> Result<Option<Vec<u8>>, String> {
    let mut pos = 0usize;
    let mut out = Vec::new();
    loop {
        let Some(line_rel) = raw[pos..].windows(2).position(|w| w == b"\r\n") else {
            return Ok(None);
        };
        let size_line = std::str::from_utf8(&raw[pos..pos + line_rel])
            .map_err(|_| "Invalid UTF-8 in chunk size".to_string())?;
        let hex_part = size_line.split(';').next().unwrap_or("").trim();
        let chunk_size = usize::from_str_radix(hex_part, 16)
            .map_err(|_| format!("Invalid chunk size: {hex_part}"))?;
        pos += line_rel + 2;

        if chunk_size == 0 {
            if raw.len() < pos + 2 {
                return Ok(None);
            }
            return Ok(Some(out));
        }
        if out.len().saturating_add(chunk_size) > MAX_BODY_BYTES {
            return Err("Chunked request body too large".to_string());
        }
        if raw.len() < pos + chunk_size + 2 {
            return Ok(None);
        }
        if &raw[pos + chunk_size..pos + chunk_size + 2] != b"\r\n" {
            return Err("Malformed chunk terminator".to_string());
        }
        out.extend_from_slice(&raw[pos..pos + chunk_size]);
        pos += chunk_size + 2;
    }
}

/// Parses a complete raw HTTP/1.1 request byte slice into [`HttpRequest`].
pub fn parse_http_request_bytes(raw: &[u8], remote_addr: &str) -> Result<HttpRequest, String> {
    let Some((header_end, sep_len)) = find_header_end(raw) else {
        return Err("Incomplete HTTP headers".to_string());
    };
    let head_str =
        std::str::from_utf8(&raw[..header_end]).map_err(|_| "Invalid UTF-8 headers".to_string())?;
    let mut lines = head_str.split('\n').map(|l| l.trim_end_matches('\r'));

    let req_line = lines.next().ok_or("Missing request line")?;
    let mut parts = req_line.split_whitespace();
    let method = parts.next().ok_or("Missing HTTP method")?.to_uppercase();
    let raw_target = parts.next().ok_or("Missing HTTP target")?.to_string();

    let mut headers = HashMap::new();
    for line in lines {
        if line.is_empty() {
            continue;
        }
        if let Some((k, v)) = line.split_once(':') {
            headers.insert(k.trim().to_lowercase(), v.trim().to_string());
        }
    }

    let (raw_path_slice, query_slice) = raw_target.split_once('?').unwrap_or((&raw_target, ""));
    let raw_path = raw_path_slice.to_string();
    let path = percent_decode(raw_path_slice);
    let query = parse_query_string(query_slice);

    let body_slice = &raw[header_end + sep_len..];
    let is_chunked = headers
        .get("transfer-encoding")
        .map(|v| v.to_lowercase().contains("chunked"))
        .unwrap_or(false);

    let body = if is_chunked {
        decode_chunked_body(body_slice)?
            .ok_or_else(|| "Incomplete chunked body".to_string())?
    } else if let Some(cl_str) = headers.get("content-length") {
        let cl: usize = cl_str
            .trim()
            .parse()
            .map_err(|_| "Invalid Content-Length header".to_string())?;
        if cl > MAX_BODY_BYTES {
            return Err("Request body exceeds maximum size".to_string());
        }
        if body_slice.len() < cl {
            return Err("Incomplete request body".to_string());
        }
        body_slice[..cl].to_vec()
    } else {
        Vec::new()
    };

    Ok(HttpRequest {
        method,
        raw_target,
        raw_path,
        path,
        query,
        headers,
        body,
        remote_addr: remote_addr.to_string(),
    })
}

async fn read_http_request(
    stream: &mut TcpStream,
    peer_ip: String,
) -> Result<Option<HttpRequest>, String> {
    let mut buf = Vec::with_capacity(4096);
    let mut tmp = [0u8; 4096];

    let (header_end, sep_len) = loop {
        if let Some(found) = find_header_end(&buf) {
            break found;
        }
        if buf.len() >= MAX_HEADER_BYTES {
            return Err("HTTP headers too large".to_string());
        }
        match tokio::time::timeout(Duration::from_secs(10), stream.read(&mut tmp)).await {
            Ok(Ok(0)) => {
                if buf.is_empty() {
                    return Ok(None);
                }
                return Err("Unexpected EOF while reading headers".to_string());
            }
            Ok(Ok(n)) => buf.extend_from_slice(&tmp[..n]),
            Ok(Err(e)) => return Err(format!("Socket read error: {e}")),
            Err(_) => {
                if buf.is_empty() {
                    return Ok(None);
                }
                return Err("Timed out reading HTTP request".to_string());
            }
        }
    };

    let head_str = std::str::from_utf8(&buf[..header_end])
        .map_err(|_| "Invalid UTF-8 in headers".to_string())?;
    let mut is_chunked = false;
    let mut content_length: usize = 0;

    for line in head_str.split('\n').skip(1) {
        let line = line.trim_end_matches('\r');
        if let Some((k, v)) = line.split_once(':') {
            let k_low = k.trim().to_lowercase();
            let v_trim = v.trim();
            if k_low == "transfer-encoding" && v_trim.to_lowercase().contains("chunked") {
                is_chunked = true;
            } else if k_low == "content-length" {
                content_length = v_trim
                    .parse::<usize>()
                    .map_err(|_| "Invalid Content-Length".to_string())?;
                if content_length > MAX_BODY_BYTES {
                    return Err("Content-Length too large".to_string());
                }
            }
        }
    }

    let body_start = header_end + sep_len;
    if is_chunked {
        loop {
            if let Some(_) = decode_chunked_body(&buf[body_start..])? {
                break;
            }
            if buf.len() >= MAX_BODY_BYTES {
                return Err("Chunked body too large".to_string());
            }
            match tokio::time::timeout(Duration::from_secs(10), stream.read(&mut tmp)).await {
                Ok(Ok(0)) => return Err("Unexpected EOF in chunked body".to_string()),
                Ok(Ok(n)) => buf.extend_from_slice(&tmp[..n]),
                Ok(Err(e)) => return Err(format!("Read error: {e}")),
                Err(_) => return Err("Timed out reading chunked body".to_string()),
            }
        }
    } else if content_length > 0 {
        let needed = body_start + content_length;
        while buf.len() < needed {
            match tokio::time::timeout(Duration::from_secs(10), stream.read(&mut tmp)).await {
                Ok(Ok(0)) => return Err("Unexpected EOF reading body".to_string()),
                Ok(Ok(n)) => buf.extend_from_slice(&tmp[..n]),
                Ok(Err(e)) => return Err(format!("Read error: {e}")),
                Err(_) => return Err("Timed out reading body".to_string()),
            }
        }
    }

    parse_http_request_bytes(&buf, &peer_ip).map(Some)
}

fn reason_phrase(status: u16) -> &'static str {
    match status {
        200 => "OK",
        204 => "No Content",
        400 => "Bad Request",
        401 => "Unauthorized",
        403 => "Forbidden",
        404 => "Not Found",
        409 => "Conflict",
        423 => "Locked",
        500 => "Internal Server Error",
        502 => "Bad Gateway",
        503 => "Service Unavailable",
        _ => "OK",
    }
}

/// Formats HTTP/1.1 response header block with mandatory CORS headers.
pub fn format_http_response_head(status: u16, content_type: &str, content_length: usize) -> String {
    format!(
        "HTTP/1.1 {status} {}\r\n\
         Content-Type: {content_type}\r\n\
         Content-Length: {content_length}\r\n\
         Cache-Control: no-store, no-cache, must-revalidate\r\n\
         Pragma: no-cache\r\n\
         Access-Control-Allow-Origin: *\r\n\
         Access-Control-Allow-Methods: GET, POST, PUT, DELETE, OPTIONS\r\n\
         Access-Control-Allow-Headers: *\r\n\
         Connection: close\r\n\r\n",
        reason_phrase(status)
    )
}

async fn write_http_response(stream: &mut TcpStream, resp: &HttpResponse) -> std::io::Result<()> {
    let head = format_http_response_head(resp.status, resp.content_type, resp.body.len());
    stream.write_all(head.as_bytes()).await?;
    if !resp.body.is_empty() {
        stream.write_all(&resp.body).await?;
    }
    stream.flush().await
}

fn sse_headers_bytes() -> &'static [u8] {
    b"HTTP/1.1 200 OK\r\n\
      Content-Type: text/event-stream; charset=utf-8\r\n\
      Cache-Control: no-cache\r\n\
      X-Accel-Buffering: no\r\n\
      Access-Control-Allow-Origin: *\r\n\
      Access-Control-Allow-Methods: GET, POST, PUT, DELETE, OPTIONS\r\n\
      Access-Control-Allow-Headers: *\r\n\
      Connection: close\r\n\r\n"
}

async fn stream_sse_events(stream: &mut TcpStream, mut stop_rx: watch::Receiver<bool>) {
    let mut rx = sse_manager::subscribe();
    if stream.write_all(sse_headers_bytes()).await.is_err() {
        return;
    }

    for initial in sse_manager::get_all_latest_states() {
        let frame = format!("data: {initial}\n\n");
        if stream.write_all(frame.as_bytes()).await.is_err() {
            return;
        }
    }
    if stream.flush().await.is_err() {
        return;
    }

    let keep_alive_secs = config::configured_sse_keep_alive_timeout().max(1);

    loop {
        tokio::select! {
            recv_res = rx.recv() => {
                match recv_res {
                    Ok(payload) => {
                        let frame = format!("data: {payload}\n\n");
                        if stream.write_all(frame.as_bytes()).await.is_err() {
                            break;
                        }
                        if stream.flush().await.is_err() {
                            break;
                        }
                    }
                    Err(RecvError::Lagged(skipped)) => {
                        debug_manager::log_stdout(&format!(
                            "[SSE] Subscriber lagged by {skipped} event(s); resyncing latest states."
                        ));
                        for latest in sse_manager::get_all_latest_states() {
                            let frame = format!("data: {latest}\n\n");
                            if stream.write_all(frame.as_bytes()).await.is_err() {
                                return;
                            }
                        }
                        if stream.flush().await.is_err() {
                            return;
                        }
                        continue;
                    }
                    Err(RecvError::Closed) => break,
                }
            }
            _ = tokio::time::sleep(Duration::from_secs(keep_alive_secs)) => {
                if stream.write_all(b": ping\n\n").await.is_err() {
                    break;
                }
                if stream.flush().await.is_err() {
                    break;
                }
            }
            _ = stop_rx.changed() => {
                if *stop_rx.borrow() {
                    break;
                }
            }
        }
    }
}

async fn stream_debug_logs(stream: &mut TcpStream, mut stop_rx: watch::Receiver<bool>) {
    let mut rx = debug_manager::subscribe();
    if stream.write_all(sse_headers_bytes()).await.is_err() {
        return;
    }

    if let Ok(hs_json) = serde_json::to_string(&debug_manager::handshake_entry()) {
        let frame = format!("data: {hs_json}\n\n");
        if stream.write_all(frame.as_bytes()).await.is_err() {
            return;
        }
    }

    for entry in debug_manager::get_recent_buffered_logs(150) {
        if let Ok(json_str) = serde_json::to_string(&entry) {
            let frame = format!("data: {json_str}\n\n");
            if stream.write_all(frame.as_bytes()).await.is_err() {
                return;
            }
        }
    }
    if stream.flush().await.is_err() {
        return;
    }

    let keep_alive_secs = debug_manager::DEBUG_SSE_KEEP_ALIVE_TIMEOUT.max(1);

    loop {
        tokio::select! {
            recv_res = rx.recv() => {
                match recv_res {
                    Ok(json_data) => {
                        let frame = format!("data: {json_data}\n\n");
                        if stream.write_all(frame.as_bytes()).await.is_err() {
                            break;
                        }
                        if stream.flush().await.is_err() {
                            break;
                        }
                    }
                    Err(RecvError::Lagged(skipped)) => {
                        let warn_entry = debug_manager::LogEntry {
                            time: Local::now().format("%H:%M:%S").to_string(),
                            msg: format!(
                                "[System] Debug stream lagged ({skipped} message(s) skipped); continuing live stream."
                            ),
                            log_type: "stderr".to_string(),
                        };
                        if let Ok(warn_json) = serde_json::to_string(&warn_entry) {
                            let frame = format!("data: {warn_json}\n\n");
                            if stream.write_all(frame.as_bytes()).await.is_err() {
                                break;
                            }
                            let _ = stream.flush().await;
                        }
                        continue;
                    }
                    Err(RecvError::Closed) => break,
                }
            }
            _ = tokio::time::sleep(Duration::from_secs(keep_alive_secs)) => {
                if stream.write_all(b": ping\n\n").await.is_err() {
                    break;
                }
                if stream.flush().await.is_err() {
                    break;
                }
            }
            _ = stop_rx.changed() => {
                if *stop_rx.borrow() {
                    break;
                }
            }
        }
    }
}

// ============================================================================
// Route Dispatcher
// ============================================================================

async fn route_request(req: &HttpRequest, is_api_port: bool) -> HttpResponse {
    let method = req.method.as_str();
    let trimmed_path = req.path.trim_end_matches('/');
    let path = if trimmed_path.is_empty() {
        "/"
    } else {
        trimmed_path
    };
    let raw_trimmed = req.raw_path.trim_end_matches('/');
    let raw_path = if raw_trimmed.is_empty() {
        "/"
    } else {
        raw_trimmed
    };

    if method == "POST" {
        if let Some(rest) = raw_path
            .strip_prefix("/api/orders/")
            .and_then(|s| s.strip_suffix("/payment"))
        {
            if let Ok(order_id) = percent_decode(rest).trim().parse::<i64>() {
                return handle_orders_payment(order_id, req).await;
            }
        }
    }

    match (method, path) {
        ("GET", "/") => {
            if is_api_port {
                handle_machines_json().await
            } else {
                HttpResponse::json_value(
                    403,
                    &json!({
                        "success": false,
                        "error": "Web interface is disabled. Please use the desktop application."
                    }),
                )
            }
        }
        ("GET", "/api/logs") => handle_api_logs(req).await,
        ("GET", "/api/system") => handle_api_system().await,
        ("GET", "/api/config") => handle_api_config_get().await,
        ("POST", "/api/config") => handle_api_config_post(req).await,
        ("GET", "/api/stats") => handle_api_stats().await,
        ("GET", "/api/machine-logs") => handle_api_machine_logs(req).await,
        ("GET", "/api/machine-logs/stats") => handle_api_machine_logs_stats(req).await,

        ("POST", "/api/machine/start") => handle_machine_start(req).await,
        ("POST", "/api/machine/stop") => handle_machine_stop(req).await,
        ("POST", "/api/machine/replace") => handle_machine_replace(req).await,
        ("POST", "/api/machine/finish") => handle_machine_finish(req).await,

        ("POST", "/api/wa/send-custom") => handle_wa_send_custom(req).await,
        ("POST", "/api/wa/send") => handle_wa_send(req).await,
        ("GET", "/api/wa/outbox") => handle_wa_outbox().await,
        ("GET", "/api/wa/status") => handle_wa_status().await,
        ("GET", "/api/wa/open-gui") => handle_wa_open_gui().await,
        ("GET" | "POST", "/api/wa/logout") => handle_wa_logout().await,
        ("GET", "/api/wa/qr") => handle_wa_qr().await,
        #[cfg(feature = "native-wa")]
        ("GET", "/wa-qr") => HttpResponse::html(200, build_wa_qr_html_page("/api/wa")),
        ("GET", "/api/wa/test-poll") => handle_wa_test_poll(req).await,
        ("GET", "/api/wa/test-poll-result") => handle_wa_test_poll_result().await,
        ("GET", "/api/wa/chatbot/status-cucian") => handle_chatbot_status_cucian(req).await,

        ("GET", "/api/lg/status") => handle_lg_status().await,
        ("GET", "/api/lg/devices") => handle_lg_devices().await,
        ("GET", "/api/lg/settings") => handle_lg_settings_get().await,
        ("POST", "/api/lg/settings") => handle_lg_settings_post(req).await,

        ("GET", "/api/machines") => handle_machines_list().await,
        ("GET", "/api/machines/json") => handle_machines_json().await,
        ("POST", "/api/machines") => handle_machines_save(req).await,
        ("POST", "/api/machines/reorder") => handle_machines_reorder(req).await,
        ("GET", "/api/thinq/discover") => handle_thinq_discover().await,
        ("GET", "/api/washer/discover") => handle_washer_discover().await,
        ("GET", "/api/dryer/discover") => handle_dryer_discover().await,
        ("POST", "/api/washer/state") => handle_machine_probe_state(req, false).await,
        ("POST", "/api/dryer/state") => handle_machine_probe_state(req, true).await,

        ("GET", "/api/tuya/settings") => handle_tuya_settings_get().await,
        ("POST", "/api/tuya/settings") => handle_tuya_settings_post(req).await,
        ("POST", "/api/tuya/sync-keys") => handle_tuya_sync_keys(req).await,
        ("GET", "/api/tuya/devices") => handle_tuya_devices().await,

        ("GET", "/api/connectivity") => handle_connectivity().await,

        ("POST", "/api/auth/login") => handle_auth_login(req).await,
        ("GET", "/api/auth/check-admin-exists") => handle_auth_check_admin().await,
        ("POST", "/api/auth/create-initial-admin") => handle_auth_create_initial_admin(req).await,
        ("POST", "/api/auth/create-user") => handle_auth_create_user(req).await,
        ("POST", "/api/auth/verify-admin") => handle_auth_verify_admin(req).await,
        ("POST", "/api/auth/change-password") => handle_auth_change_password(req).await,
        ("GET", "/api/auth/users") => handle_auth_users().await,
        ("GET" | "POST", "/api/auth/verify-token") => handle_auth_verify_token(req).await,

        ("POST", "/api/coupons/transfer") => handle_coupons_transfer(req).await,
        ("POST", "/api/orders/calculate") => handle_orders_calculate(req).await,
        ("POST", "/api/orders/create") => handle_orders_create(req).await,
        ("GET" | "POST", "/api/qris/verify-pending") => handle_qris_verify_pending().await,

        ("POST", "/api/expenses/create") => handle_expenses_create(req).await,
        ("GET", "/api/expenses") => handle_expenses_list(req).await,
        ("GET", "/api/ledger/summary") => handle_ledger_summary(req).await,

        ("GET", "/api/debug/logs") => handle_debug_logs().await,
        ("POST", "/api/debug/clear") => handle_debug_clear().await,
        ("POST", "/api/debug/run-diagnostics") => handle_debug_run_diagnostics().await,
        ("POST", "/api/printer/raw-usb") => handle_printer_raw_usb(req).await,

        _ => dispatch_dynamic_or_legacy_route(method, raw_path).await,
    }
}

async fn dispatch_dynamic_or_legacy_route(method: &str, raw_path: &str) -> HttpResponse {
    if method == "GET" {
        if let Some(rest) = raw_path.strip_prefix("/api/machine/attributes/") {
            if !rest.is_empty() && !rest.contains('/') {
                let machine_name = percent_decode(rest);
                return handle_machine_attributes(&machine_name).await;
            }
        }
    }

    if method == "DELETE" {
        if let Some(rest) = raw_path.strip_prefix("/api/machines/") {
            if let Ok(machine_id) = percent_decode(rest).trim().parse::<i64>() {
                return handle_machines_delete(machine_id).await;
            }
        }
    }

    // Check legacy wildcard `/<machine>/<action>` and `/<machine>/<action>/<nama>`
    if matches!(method, "GET" | "POST") {
        let trimmed = raw_path.trim_start_matches('/').trim_end_matches('/');
        if !trimmed.is_empty() {
            let segs: Vec<String> = trimmed.split('/').map(percent_decode).collect();
            if segs.len() == 2 || segs.len() == 3 {
                let machine = segs[0].clone();
                let action = segs[1].clone();
                let nama = segs.get(2).cloned().unwrap_or_else(|| "customer".to_string());
                return handle_legacy_machine_action(machine, action, nama).await;
            }
        }
    }

    HttpResponse::json_value(
        404,
        &json!({ "success": false, "error": "Endpoint tidak ditemukan (404)" }),
    )
}

async fn run_blocking<F, T>(f: F) -> T
where
    F: FnOnce() -> T + Send + 'static,
    T: Send + 'static,
{
    tokio::task::spawn_blocking(f)
        .await
        .expect("blocking backend task panicked")
}

// ============================================================================
// Dashboard, Machines JSON, System, Stats, Logs, Connectivity
// ============================================================================

async fn handle_machines_json() -> HttpResponse {
    let db_machines = run_blocking(database::get_all_machines).await;

    // Pre-warm cold-cache Tuya dryers ONCE in parallel under a single shared 450ms ceiling
    // so GET / never issues duplicate concurrent polls or exceeds Flutter's 5s timeout.
    let mut cold_tuya_keys: Vec<String> = Vec::new();
    for m in &db_machines {
        let url_eff = if m.url.is_empty() { "-" } else { m.url.as_str() };
        let ext_trimmed = m.external_id.as_deref().map(str::trim).unwrap_or("");
        let is_lg_thinq_provider = m.provider.eq_ignore_ascii_case("lg_thinq");
        let is_tuya_provider = m.provider.eq_ignore_ascii_case("tuya");
        let is_explicit_manual = tuya_manager::is_explicit_manual_machine(
            &m.provider,
            url_eff,
            m.external_id.as_deref(),
        );
        let lookup = if is_tuya_provider && !ext_trimmed.is_empty() {
            ext_trimmed
        } else {
            m.name.trim()
        };
        let is_tuya_or_pengering = !is_explicit_manual
            && !is_lg_thinq_provider
            && (is_tuya_provider || tuya_manager::resolve_tuya_device(lookup).is_some());
        if is_tuya_or_pengering && tuya_manager::get_cached_dryer_snapshot(lookup).is_none() {
            cold_tuya_keys.push(lookup.to_string());
        }
    }
    if !cold_tuya_keys.is_empty() {
        tuya_manager::warm_uncached_dryers_parallel(&cold_tuya_keys, Duration::from_millis(450))
            .await;
    }

    let mut result = Map::new();

    for m in db_machines {
        let sensor = m.name.trim().replace(' ', "_");
        let url = if m.url.is_empty() {
            "-".to_string()
        } else {
            m.url.clone()
        };
        let key = if m.key.is_empty() {
            if m.machine_type.eq_ignore_ascii_case("pengering") {
                "pengering".to_string()
            } else {
                "cuci".to_string()
            }
        } else {
            m.key.clone()
        };

        let raw = sse_manager::get_latest_state(&sensor)
            .unwrap_or_else(|| format!("{sensor}|Ready|Idle|--:--|-|-|0"));
        let mut parts: Vec<String> = raw.split('|').map(str::to_string).collect();
        while parts.len() < 7 {
            parts.push("-".to_string());
        }

        let status_ready = machine_manager::get_machine_status(&sensor);
        let customer = machine_manager::get_customer_info(&sensor);
        let customer_name = customer.as_ref().and_then(|c| c.name.clone());
        let customer_phone = customer.as_ref().and_then(|c| c.phone.clone());
        let customer_order_id = customer.as_ref().and_then(|c| c.order_id);
        let last_release_reason = machine_manager::get_last_release_reason(&sensor);
        let has_customer = customer_name
            .as_deref()
            .map(|n| !n.is_empty())
            .unwrap_or(false);

        let mut is_offline = parts[2].to_lowercase().contains("offline")
            || parts[1].eq_ignore_ascii_case("OFFLINE");
        let mut is_relay_on = false;
        let mut remain_time_display = parts[3].clone();
        let mut run_state_display = parts[2].clone();
        let mut state_display = parts[1].clone();
        let mut tuya_telemetry: Option<tuya_manager::TuyaDryerStatus> = None;

        let ext_trimmed = m.external_id.as_deref().map(str::trim).unwrap_or("");
        let ext_empty = ext_trimmed.is_empty();
        let is_lg_thinq_provider = m.provider.eq_ignore_ascii_case("lg_thinq");
        let is_tuya_provider = m.provider.eq_ignore_ascii_case("tuya");
        let is_explicit_manual =
            tuya_manager::is_explicit_manual_machine(&m.provider, &url, m.external_id.as_deref());
        let is_manual = is_explicit_manual;
        let tuya_lookup_key = if is_tuya_provider && !ext_empty {
            ext_trimmed
        } else {
            m.name.trim()
        };
        let is_tuya_or_pengering = !is_explicit_manual
            && !is_lg_thinq_provider
            && (is_tuya_provider
                || tuya_manager::resolve_tuya_device(tuya_lookup_key).is_some());

        if is_tuya_or_pengering {
            let tuya_stat = match tuya_manager::get_cached_dryer_snapshot(tuya_lookup_key) {
                Some((s, age, _)) => {
                    if (!s.online || !s.success) && age > Duration::from_secs(12) {
                        tuya_manager::trigger_background_refresh(tuya_lookup_key);
                    }
                    s
                }
                None => {
                    // Already triggered via warm_uncached_dryers_parallel (deduplicated via REFRESH_IN_FLIGHT).
                    tuya_manager::trigger_background_refresh(tuya_lookup_key);
                    tuya_manager::TuyaDryerStatus::default()
                }
            };
            let is_online = tuya_stat.online && tuya_stat.success;
            is_relay_on = tuya_stat.switch;
            let cd = tuya_stat.countdown;
            tuya_telemetry = Some(tuya_stat);

            if is_online {
                is_offline = false;
                let is_occupied = has_customer || status_ready != "ready";
                if state_display.eq_ignore_ascii_case("OFFLINE") {
                    state_display = if is_occupied {
                        "Running".to_string()
                    } else {
                        "Ready".to_string()
                    };
                }
                let rs_low = run_state_display.to_lowercase();
                if rs_low.contains("offline") {
                    run_state_display = if is_occupied {
                        if cd > 0 {
                            format!("{} Menit", (cd + 59) / 60)
                        } else if is_relay_on {
                            "Relay ON".to_string()
                        } else {
                            "Running".to_string()
                        }
                    } else {
                        "Idle".to_string()
                    };
                }
                if !is_occupied {
                    if is_relay_on {
                        if cd > 0 {
                            remain_time_display = format!("{}:{:02}", cd / 60, cd % 60);
                        }
                        run_state_display = "Relay ON".to_string();
                        state_display = "RELAY ON".to_string();
                    } else {
                        run_state_display = "Idle".to_string();
                        state_display = "READY".to_string();
                    }
                }
            } else {
                is_offline = true;
                if !has_customer && status_ready == "ready" {
                    state_display = "OFFLINE".to_string();
                    run_state_display = "Offline (Terputus)".to_string();
                }
            }
        }

        let current_course = parts[4].clone();
        let error_message = parts.get(5).cloned().unwrap_or_else(|| "-".to_string());
        let is_completed = parts.get(6).map(|s| s == "1").unwrap_or(false);

        let mut entry = serde_json::Map::new();
        entry.insert("name".to_string(), json!(m.name));
        entry.insert("url".to_string(), json!(url));
        entry.insert("key".to_string(), json!(key));
        entry.insert("is_manual".to_string(), json!(is_manual));
        entry.insert("state".to_string(), json!(state_display));
        entry.insert("run_state".to_string(), json!(run_state_display));
        entry.insert("remain_time".to_string(), json!(remain_time_display));
        entry.insert("current_course".to_string(), json!(current_course));
        entry.insert("error_message".to_string(), json!(error_message));
        entry.insert("is_completed".to_string(), json!(is_completed));
        entry.insert("status".to_string(), json!(status_ready));
        entry.insert("customer_name".to_string(), json!(customer_name));
        entry.insert("customer_phone".to_string(), json!(customer_phone));
        entry.insert("order_id".to_string(), json!(customer_order_id));
        entry.insert("last_release_reason".to_string(), json!(last_release_reason));
        entry.insert(
            "wa_sent".to_string(),
            json!(machine_manager::is_wa_completion_sent(&sensor)),
        );
        entry.insert(
            "other_machines".to_string(),
            json!(machine_manager::get_other_active_machines(&sensor)),
        );
        entry.insert(
            "is_last_machine".to_string(),
            json!(machine_manager::is_last_machine_for_customer(&sensor)),
        );
        let starting = if has_customer {
            None
        } else {
            machine_manager::get_starting_session(&sensor)
        };
        entry.insert("is_starting".to_string(), json!(starting.is_some()));
        if let Some((st_oid, st_name)) = starting {
            entry.insert("starting_order_id".to_string(), json!(st_oid));
            entry.insert("starting_customer_name".to_string(), json!(st_name));
        }
        entry.insert("is_offline".to_string(), json!(is_offline));
        entry.insert("is_relay_on".to_string(), json!(is_relay_on));
        if let Some(ref stat) = tuya_telemetry {
            merge_tuya_telemetry_fields(&mut entry, stat);
        }

        result.insert(sensor.clone(), Value::Object(entry));
    }

    HttpResponse::json_pretty(200, &Value::Object(result))
}

fn merge_tuya_telemetry_fields(
    map: &mut Map<String, Value>,
    stat: &tuya_manager::TuyaDryerStatus,
) {
    let is_online = stat.online && stat.success;
    let is_lan = stat.mode == "local_lan";
    let connection_mode = if !is_online {
        "Offline"
    } else if is_lan {
        "LAN"
    } else {
        "Cloud"
    };
    map.insert("power".to_string(), json!(stat.power));
    map.insert("power_watts".to_string(), json!(stat.power));
    map.insert("cur_voltage".to_string(), json!(stat.voltage));
    map.insert("connection_mode".to_string(), json!(connection_mode));
    map.insert("is_lan".to_string(), json!(is_lan));
    map.insert("relay_on".to_string(), json!(stat.switch));
    map.insert("is_online".to_string(), json!(is_online));
}

async fn handle_machine_attributes(machine_name: &str) -> HttpResponse {
    let target_norm = machine_name.trim().replace(' ', "_");
    let tuya_dev = tuya_manager::resolve_tuya_device(machine_name);
    let db_matched = {
        let name_owned = machine_name.trim().to_string();
        let norm_owned = target_norm.clone();
        run_blocking(move || {
            let rows = database::get_all_machines();
            rows.iter()
                .find(|m| {
                    m.name.trim().eq_ignore_ascii_case(&name_owned)
                        || m.name.trim().replace(' ', "_").eq_ignore_ascii_case(&norm_owned)
                })
                .or_else(|| {
                    rows.iter().find(|m| {
                        m.external_id
                            .as_deref()
                            .map(|e| !e.trim().is_empty() && e.trim().eq_ignore_ascii_case(&name_owned))
                            .unwrap_or(false)
                    })
                })
                .cloned()
        })
        .await
    };
    let is_lg_thinq_db = db_matched
        .as_ref()
        .map(|m| m.provider.eq_ignore_ascii_case("lg_thinq"))
        .unwrap_or(false);
    let is_db_pengering = db_matched
        .as_ref()
        .map(|m| {
            !m.provider.eq_ignore_ascii_case("lg_thinq")
                && !tuya_manager::is_explicit_manual_machine(
                    &m.provider,
                    &m.url,
                    m.external_id.as_deref(),
                )
                && (m.machine_type.eq_ignore_ascii_case("pengering")
                    || m.key.eq_ignore_ascii_case("pengering")
                    || m.provider.eq_ignore_ascii_case("tuya"))
        })
        .unwrap_or(false);
    let looks_like_pengering = !is_lg_thinq_db
        && (tuya_dev.is_some()
            || is_db_pengering
            || (db_matched.is_none() && machine_name.to_lowercase().contains("pengering")));

    if let Some(dev) = tuya_dev {
        let stat = tuya_manager::get_dryer_status(machine_name).await;
        let display_name = db_matched
            .as_ref()
            .map(|m| m.name.trim())
            .filter(|s| !s.is_empty())
            .unwrap_or(&dev.name);
        let mut map = Map::new();
        map.insert("source".to_string(), json!("tuya"));
        map.insert("name".to_string(), json!(display_name));
        map.insert("cloud_name".to_string(), json!(dev.name));
        map.insert("device_id".to_string(), json!(dev.id));
        map.insert(
            "local_ip".to_string(),
            json!(dev.effective_lan_ip().unwrap_or_default()),
        );
        map.insert("switch".to_string(), json!(stat.switch));
        map.insert("countdown".to_string(), json!(stat.countdown));
        map.insert("mode".to_string(), json!(stat.mode));
        if let Some(ref err) = stat.error {
            map.insert("error".to_string(), json!(err));
        }
        merge_tuya_telemetry_fields(&mut map, &stat);
        return HttpResponse::json_value(200, &Value::Object(map));
    }

    let mut attrs = lg_manager::get_machine_attributes(machine_name).await;
    if looks_like_pengering && attrs.get("error").is_some() {
        let stat = tuya_manager::get_cached_dryer_status(machine_name).unwrap_or_default();
        let mut map = Map::new();
        map.insert("source".to_string(), json!("tuya"));
        map.insert("name".to_string(), json!(machine_name.replace('_', " ")));
        map.insert("countdown".to_string(), json!(stat.countdown));
        map.insert("mode".to_string(), json!(stat.mode));
        merge_tuya_telemetry_fields(&mut map, &stat);
        attrs = Value::Object(map);
    }
    HttpResponse::json_value(200, &attrs)
}

async fn handle_api_logs(req: &HttpRequest) -> HttpResponse {
    let limit = req.query_i64("limit", 100);
    let machine = req.query_param("machine").map(str::to_string);
    let action = req.query_param("action").map(str::to_string);
    let date = req.query_param("date").map(str::to_string);
    let source = req.query_param("source").map(str::to_string);

    let logs = run_blocking(move || {
        database::get_recent_logs(
            limit,
            machine.as_deref(),
            action.as_deref(),
            date.as_deref(),
            source.as_deref(),
        )
    })
    .await;
    HttpResponse::json_pretty(200, &logs)
}

fn detect_local_ip() -> String {
    if let Ok(sock) = std::net::UdpSocket::bind("0.0.0.0:0") {
        if sock.connect("8.8.8.8:80").is_ok() {
            if let Ok(addr) = sock.local_addr() {
                return addr.ip().to_string();
            }
        }
    }
    "127.0.0.1".to_string()
}

fn system_hostname() -> String {
    std::env::var("COMPUTERNAME")
        .or_else(|_| std::env::var("HOSTNAME"))
        .ok()
        .map(|s| s.trim().to_string())
        .filter(|s| !s.is_empty())
        .unwrap_or_else(|| "localhost".to_string())
}

async fn handle_api_system() -> HttpResponse {
    let local_ip = detect_local_ip();
    let hostname = system_hostname();
    let local_domain = if hostname.ends_with(".local") {
        hostname.clone()
    } else {
        format!("{hostname}.local")
    };
    let dashboard_port = config::configured_dashboard_port();
    let api_port = config::configured_api_port();
    let host = config::configured_host();
    let db_path = config::db_path().to_string_lossy().into_owned();
    let devices = lg_manager::get_discovered_devices();
    let dryers = lg_manager::get_manual_dryers();

    HttpResponse::json_value(
        200,
        &json!({
            "dashboard_port": dashboard_port,
            "api_port": api_port,
            "local_ip": local_ip,
            "hostname": hostname,
            "local_url": format!("http://{local_domain}:{dashboard_port}"),
            "host": host,
            "db_path": db_path,
            "devices": devices,
            "dryers": dryers,
        }),
    )
}

async fn handle_api_stats() -> HttpResponse {
    let (daily_raw, machine_raw) =
        run_blocking(|| (database::get_daily_stats(), database::get_machine_usage_stats())).await;
    let daily: Map<String, Value> = daily_raw
        .into_iter()
        .map(|(k, v)| (k, json!(v)))
        .collect();
    let machines: Map<String, Value> = machine_raw
        .into_iter()
        .map(|(k, v)| (k, json!(v)))
        .collect();
    HttpResponse::json_value(200, &json!({ "daily": daily, "machines": machines }))
}

async fn handle_api_machine_logs(req: &HttpRequest) -> HttpResponse {
    let limit = req.query_i64("limit", 200);
    let machine = req.query_param("machine").map(str::to_string);
    let date = req.query_param("date").map(str::to_string);
    let month = req.query_param("month").map(str::to_string);

    let logs = run_blocking(move || {
        database::get_machine_logs(limit, machine.as_deref(), date.as_deref(), month.as_deref())
    })
    .await;
    HttpResponse::json_pretty(200, &logs)
}

async fn handle_api_machine_logs_stats(req: &HttpRequest) -> HttpResponse {
    let machine = req.query_param("machine").map(str::to_string);
    let date = req.query_param("date").map(str::to_string);
    let stats = run_blocking(move || {
        database::get_machine_log_stats(machine.as_deref(), date.as_deref())
    })
    .await;
    HttpResponse::json_pretty(200, &stats)
}

async fn probe_internet_connectivity() -> bool {
    // Check HTTPS/443 first (rarely blocked) and fall back to DNS/53 so firewalls blocking TCP/53
    // never produce false "internet: false" while LG ThinQ / Tuya / WA are online.
    for addr in ["1.1.1.1:443", "8.8.8.8:443", "1.1.1.1:53"] {
        if let Ok(Ok(_)) =
            tokio::time::timeout(Duration::from_millis(600), TcpStream::connect(addr)).await
        {
            return true;
        }
    }
    false
}

async fn handle_connectivity() -> HttpResponse {
    let internet_ok = probe_internet_connectivity().await;

    let discovered = lg_manager::get_discovered_devices();
    let thinq_ok = !discovered.is_empty() && !lg_manager::is_thinq_degraded();

    let (bardi_devices, bardi_online_count) = run_blocking(|| {
        let devices = tuya_manager::get_cz_devices();
        let mut online_count = 0usize;
        let mut seen_online_ids: HashSet<String> = HashSet::new();

        for d in &devices {
            let lookup_key = if !d.id.trim().is_empty() {
                d.id.as_str()
            } else {
                d.name.as_str()
            };
            if lookup_key.is_empty() {
                continue;
            }
            match tuya_manager::get_cached_dryer_status(lookup_key) {
                Some(stat) => {
                    if stat.online && stat.success {
                        online_count += 1;
                        seen_online_ids.insert(lookup_key.to_lowercase());
                    }
                }
                None => {
                    // Cold cache (e.g. startup or freshly synced devices.json): warm asynchronously.
                    tuya_manager::trigger_background_refresh(lookup_key);
                }
            }
        }

        // Fallback check against active DB Tuya dryer bindings so live working dryers always
        // surface as healthy even if devices.json is mid-sync or uses legacy keys.
        if online_count == 0 {
            for m in database::get_all_machines() {
                if !m.provider.eq_ignore_ascii_case("tuya") {
                    continue;
                }
                let ext = m.external_id.as_deref().map(str::trim).unwrap_or("");
                let key = if !ext.is_empty() { ext } else { m.name.trim() };
                if key.is_empty() || seen_online_ids.contains(&key.to_lowercase()) {
                    continue;
                }
                match tuya_manager::get_cached_dryer_status(key) {
                    Some(stat) if stat.online && stat.success => {
                        online_count += 1;
                        seen_online_ids.insert(key.to_lowercase());
                    }
                    None => {
                        tuya_manager::trigger_background_refresh(key);
                    }
                    _ => {}
                }
            }
        }

        (devices, online_count)
    })
    .await;
    let bardi_ok = bardi_online_count > 0;

    let wa_status = wa_bridge::get_wa_status().await;
    let wa_ok = wa_status.connected;

    HttpResponse::json_value(
        200,
        &json!({
            "internet": internet_ok,
            "thinq": thinq_ok,
            "thinq_devices": discovered.len(),
            "bardi": bardi_ok,
            "bardi_devices": bardi_devices.len(),
            "bardi_online_devices": bardi_online_count,
            "whatsapp": wa_ok,
            "whatsapp_details": wa_status,
        }),
    )
}

// ============================================================================
// Config, LG ThinQ, Machines CRUD, & Tuya Settings
// ============================================================================

fn json_as_i64(val: &Value) -> Option<i64> {
    val.as_i64()
        .or_else(|| val.as_u64().and_then(|u| i64::try_from(u).ok()))
        .or_else(|| val.as_f64().filter(|f| f.is_finite()).map(|f| f.round() as i64))
        .or_else(|| {
            val.as_str().and_then(|s| {
                let t = s.trim();
                t.parse::<i64>()
                    .ok()
                    .or_else(|| t.parse::<f64>().ok().filter(|f| f.is_finite()).map(|f| f.round() as i64))
            })
        })
}

fn json_as_bool(val: &Value) -> Option<bool> {
    val.as_bool()
        .or_else(|| val.as_i64().map(|n| n != 0))
        .or_else(|| match val.as_str().map(str::trim) {
            Some("true" | "1" | "yes") => Some(true),
            Some("false" | "0" | "no" | "") => Some(false),
            _ => None,
        })
}

fn non_empty_cfg_str<'a>(cfg: &'a Value, key: &str) -> Option<&'a str> {
    cfg.get(key)
        .and_then(Value::as_str)
        .map(str::trim)
        .filter(|s| !s.is_empty())
}

fn apply_config_post_fields(obj: &mut Map<String, Value>, data: &Value) {
    for key in ["biz_name", "biz_address", "biz_phone"] {
        if let Some(raw) = data.get(key) {
            let s = match raw {
                Value::String(st) => st.trim().to_string(),
                Value::Number(n) => n.to_string(),
                Value::Bool(b) => b.to_string(),
                _ => continue,
            };
            obj.insert(key.to_string(), Value::String(s));
        }
    }
    for key in [
        "monitoring_interval",
        "request_timeout",
        "worker_threads",
        "sse_keep_alive_timeout",
        "washer_duration_minutes",
        "dryer_duration_minutes",
        "chatbot_welcome_cooldown",
        "chatbot_staff_cooldown",
    ] {
        if let Some(n) = data.get(key).and_then(json_as_i64) {
            obj.insert(key.to_string(), json!(n));
        }
    }
    for key in [
        "wa_master_enabled",
        "wa_machine_notifications_enabled",
        "dryer_always_on",
        "chatbot_enabled",
    ] {
        if let Some(b) = data.get(key).and_then(json_as_bool) {
            obj.insert(key.to_string(), json!(b));
        }
    }
    for key in [
        "wa_service_url",
        "chatbot_hours",
        "chatbot_welcome_message",
    ] {
        if let Some(v) = data.get(key) {
            if !v.is_null() {
                let s = v.as_str().map(str::to_string).unwrap_or_else(|| v.to_string());
                obj.insert(key.to_string(), Value::String(s));
            }
        }
    }
    if let Some(v) = data
        .get("chatbot_price_list")
        .filter(|v| !v.is_null())
        .or_else(|| data.get("chatbot_prices").filter(|v| !v.is_null()))
    {
        let s = v.as_str().map(str::to_string).unwrap_or_else(|| v.to_string());
        obj.insert("chatbot_price_list".to_string(), Value::String(s));
    }
    if let Some(templates) = data.get("wa_templates") {
        if !templates.is_null() {
            obj.insert("wa_templates".to_string(), templates.clone());
        }
    }
    if let Some(menu) = data.get("chatbot_menu") {
        if !menu.is_null() {
            obj.insert("chatbot_menu".to_string(), menu.clone());
        }
    }
}

fn build_config_get_payload(cfg: &Value) -> Value {
    let current_biz_name = non_empty_cfg_str(cfg, "biz_name")
        .or_else(|| non_empty_cfg_str(cfg, "store_name"))
        .unwrap_or("Smart Laundry")
        .to_string();
    let current_biz_address = non_empty_cfg_str(cfg, "biz_address")
        .unwrap_or("Jl. Raya Laundry No. 123")
        .to_string();
    let current_biz_phone = non_empty_cfg_str(cfg, "biz_phone")
        .unwrap_or("08123456789")
        .to_string();

    let default_prices = "Daftar harga laundry kami:\n\
        - Cuci Kering Setrika: Rp 8.000/kg\n\
        - Cuci Kering saja: Rp 6.000/kg\n\
        - Setrika saja: Rp 5.000/kg\n\
        - Karpet/Bedcover: Mulai Rp 15.000/pcs"
        .to_string();

    let default_hours = format!(
        "Jam buka toko kami:\n\
         Setiap Hari: 07:00 - 21:00 WIB\n\n\
         Alamat: {current_biz_address}\n\
         Telepon/WhatsApp: {current_biz_phone}"
    );
    let default_welcome =
        format!("Halo! Selamat datang di {current_biz_name}. 😊 Ada yang bisa kami bantu?");
    let default_menu = json!([
        {
            "id": "status_cucian",
            "label": "👕 Cek Status Cucian Saya",
            "type": "api",
            "action": "status_cucian",
            "mark_read": true
        },
        {
            "id": "harga",
            "label": "💰 Daftar Harga & Layanan",
            "type": "poll",
            "poll_title": "Pilih jenis layanan yang ingin dilihat harganya:",
            "mark_read": true,
            "children": [
                {
                    "id": "harga_kiloan",
                    "label": "🧺 Cuci Kiloan",
                    "type": "text",
                    "response": "📋 *HARGA CUCI KILOAN*\n\n🧺 Cuci + Kering: Rp 7.000/kg\n🧺 Cuci + Kering + Setrika: Rp 10.000/kg\n\nMinimum 3 kg.",
                    "mark_read": true
                },
                {
                    "id": "harga_satuan",
                    "label": "👔 Cuci Satuan",
                    "type": "text",
                    "response": "📋 *HARGA CUCI SATUAN*\n\n👔 Kemeja: Rp 8.000\n👖 Celana: Rp 8.000\n🧥 Jaket: Rp 15.000",
                    "mark_read": true
                }
            ]
        },
        {
            "id": "jam_operasional",
            "label": "📅 Jam Operasional & Lokasi",
            "type": "text",
            "response": default_hours,
            "mark_read": true
        },
        {
            "id": "hubungi_staff",
            "label": "📞 Hubungi Staff (Kasir)",
            "type": "staff",
            "response": "Baik Kak, pesan Anda telah kami teruskan ke staf kasir kami. Staf kami akan segera membalas chat Anda secara manual. Terima kasih! 😊",
            "mark_read": false
        }
    ]);

    let mut merged_templates = wa_bridge::default_wa_templates();
    if let Some(obj) = cfg.get("wa_templates").and_then(Value::as_object) {
        for (k, v) in obj {
            if let Some(s) = v.as_str() {
                merged_templates.insert(k.clone(), s.to_string());
            }
        }
    }

    let get_i64 = |k: &str, d: i64| cfg.get(k).and_then(json_as_i64).unwrap_or(d);
    let get_bool = |k: &str, d: bool| cfg.get(k).and_then(json_as_bool).unwrap_or(d);
    let get_str = |k: &str, d: String| {
        cfg.get(k)
            .and_then(Value::as_str)
            .map(str::to_string)
            .unwrap_or(d)
    };
    let price_list = non_empty_cfg_str(cfg, "chatbot_price_list")
        .or_else(|| non_empty_cfg_str(cfg, "chatbot_prices"))
        .map(str::to_string)
        .unwrap_or(default_prices);

    json!({
        "biz_name": current_biz_name,
        "biz_address": current_biz_address,
        "biz_phone": current_biz_phone,
        "monitoring_interval": get_i64("monitoring_interval", 30),
        "request_timeout": get_i64("request_timeout", 5),
        "worker_threads": get_i64("worker_threads", 32),
        "sse_keep_alive_timeout": get_i64("sse_keep_alive_timeout", 15),
        "wa_service_url": get_str("wa_service_url", "http://127.0.0.1:3000".to_string()),
        "wa_master_enabled": get_bool("wa_master_enabled", true),
        "wa_machine_notifications_enabled": get_bool("wa_machine_notifications_enabled", true),
        "wa_templates": merged_templates,
        "washer_duration_minutes": get_i64("washer_duration_minutes", 40),
        "dryer_duration_minutes": get_i64("dryer_duration_minutes", 45),
        "dryer_always_on": get_bool("dryer_always_on", false),
        "chatbot_enabled": get_bool("chatbot_enabled", cfg!(not(feature = "native-wa"))),
        "chatbot_price_list": price_list.clone(),
        "chatbot_prices": price_list,
        "chatbot_hours": get_str("chatbot_hours", default_hours),
        "chatbot_welcome_message": get_str("chatbot_welcome_message", default_welcome),
        "chatbot_welcome_cooldown": get_i64("chatbot_welcome_cooldown", 0),
        "chatbot_staff_cooldown": get_i64("chatbot_staff_cooldown", 30),
        "chatbot_menu": cfg.get("chatbot_menu").filter(|v| !v.is_null()).cloned().unwrap_or(default_menu),
    })
}

async fn handle_api_config_post(req: &HttpRequest) -> HttpResponse {
    let data = req.json_body().unwrap_or_else(|| json!({}));
    run_blocking(move || {
        let mut cfg = lg_manager::load_lg_config();
        if !cfg.is_object() {
            cfg = json!({});
        }
        let obj = cfg.as_object_mut().expect("config object");
        apply_config_post_fields(obj, &data);
        lg_manager::save_lg_config(&cfg);
        wa_bridge::load_wa_config();
    })
    .await;

    HttpResponse::json_value(200, &json!({ "message": "Config saved", "success": true }))
}

async fn handle_api_config_get() -> HttpResponse {
    let payload = run_blocking(|| {
        let cfg = lg_manager::load_lg_config();
        build_config_get_payload(&cfg)
    })
    .await;

    HttpResponse::json_value(200, &payload)
}

async fn handle_lg_status() -> HttpResponse {
    let payload = run_blocking(|| {
        let cfg = lg_manager::load_lg_config();
        let pat = cfg
            .get("pat_token")
            .and_then(Value::as_str)
            .unwrap_or("")
            .to_string();
        json!({
            "connected": !pat.is_empty(),
            "country": cfg.get("country").and_then(Value::as_str).unwrap_or("ID"),
            "language": cfg.get("language").and_then(Value::as_str).unwrap_or("id-ID"),
            "pat_token": pat,
            "interval_idle": cfg.get("interval_idle").and_then(json_as_i64).unwrap_or(180),
            "interval_booking": cfg.get("interval_booking").and_then(json_as_i64).unwrap_or(120),
            "interval_running_high": cfg.get("interval_running_high").and_then(json_as_i64).unwrap_or(120),
            "interval_running_low": cfg.get("interval_running_low").and_then(json_as_i64).unwrap_or(30),
            "washer_duration_minutes": cfg.get("washer_duration_minutes").and_then(json_as_i64).unwrap_or(40),
        })
    })
    .await;
    HttpResponse::json_value(200, &payload)
}

async fn handle_lg_devices() -> HttpResponse {
    let devices = lg_manager::get_discovered_devices();
    HttpResponse::json_value(200, &json!({ "devices": devices }))
}

async fn handle_lg_settings_get() -> HttpResponse {
    let payload = run_blocking(|| {
        let mut cfg = lg_manager::load_lg_config();
        if !cfg.is_object() {
            cfg = json!({});
        }
        let obj = cfg.as_object_mut().expect("config object");
        for (k, def) in [
            ("interval_idle", 180i64),
            ("interval_booking", 120),
            ("interval_running_high", 120),
            ("interval_running_low", 30),
            ("washer_duration_minutes", 40),
        ] {
            if obj.get(k).and_then(json_as_i64).is_none() {
                obj.insert(k.to_string(), json!(def));
            }
        }
        cfg
    })
    .await;
    HttpResponse::json_value(200, &payload)
}

async fn handle_lg_settings_post(req: &HttpRequest) -> HttpResponse {
    let data = req.json_body().unwrap_or_else(|| json!({}));
    run_blocking(move || {
        let mut cfg = lg_manager::load_lg_config();
        if !cfg.is_object() {
            cfg = json!({});
        }
        let obj = cfg.as_object_mut().expect("config object");
        if let Some(c) = data.get("country").and_then(Value::as_str) {
            obj.insert("country".to_string(), Value::String(c.to_string()));
        } else if !obj.contains_key("country") {
            obj.insert("country".to_string(), Value::String("ID".to_string()));
        }
        if let Some(l) = data.get("language").and_then(Value::as_str) {
            obj.insert("language".to_string(), Value::String(l.to_string()));
        } else if !obj.contains_key("language") {
            obj.insert("language".to_string(), Value::String("id-ID".to_string()));
        }
        if let Some(pat) = data.get("pat_token") {
            obj.insert("pat_token".to_string(), pat.clone());
        }
        for k in [
            "washer_duration_minutes",
            "interval_idle",
            "interval_booking",
            "interval_running_high",
            "interval_running_low",
        ] {
            if let Some(n) = data.get(k).and_then(json_as_i64) {
                obj.insert(k.to_string(), json!(n));
            }
        }
        lg_manager::save_lg_config(&cfg);
    })
    .await;
    HttpResponse::json_value(200, &json!({ "message": "Saved" }))
}

async fn handle_machines_list() -> HttpResponse {
    let machines = run_blocking(database::get_all_machines).await;
    HttpResponse::json_pretty(200, &machines)
}

async fn handle_machines_save(req: &HttpRequest) -> HttpResponse {
    let Some(data) = req.json_body() else {
        return HttpResponse::json_value(400, &json!({ "error": "Missing name or key parameters" }));
    };
    let name = data
        .get("name")
        .and_then(Value::as_str)
        .unwrap_or("")
        .trim()
        .to_string();
    let key = data
        .get("key")
        .and_then(Value::as_str)
        .unwrap_or("")
        .trim()
        .to_string();
    if name.is_empty() || key.is_empty() {
        return HttpResponse::json_value(400, &json!({ "error": "Nama dan tipe mesin wajib diisi" }));
    }
    let url_opt = data
        .get("url")
        .and_then(Value::as_str)
        .map(|s| s.trim().to_string());
    let machine_id = data.get("id").and_then(json_as_i64);
    let provider = data
        .get("provider")
        .and_then(Value::as_str)
        .map(|s| s.trim().to_string());
    let external_id = data
        .get("external_id")
        .and_then(Value::as_str)
        .map(|s| s.trim().to_string());

    let outcome: Result<(), (u16, String)> = run_blocking(move || {
        let all_machines = database::get_all_machines();
        let canon_name = name.trim().replace(' ', "_").to_lowercase();

        let is_legacy_upsert_by_name =
            machine_id.is_none() && provider.is_none() && external_id.is_none();

        let existing_for_edit = machine_id
            .and_then(|mid| all_machines.iter().find(|m| m.id == mid).cloned())
            .or_else(|| {
                if is_legacy_upsert_by_name {
                    all_machines
                        .iter()
                        .find(|m| m.name.trim().replace(' ', "_").to_lowercase() == canon_name)
                        .cloned()
                } else {
                    None
                }
            });

        // Preserve existing URL when caller omits `"url"` on an edit (never wipe a valid ThinQ/Tuya alias to "-").
        let url = match url_opt {
            Some(u) if !u.is_empty() => u,
            _ => existing_for_edit
                .as_ref()
                .map(|m| m.url.trim().to_string())
                .filter(|u| !u.is_empty())
                .unwrap_or_else(|| "-".to_string()),
        };

        // Block duplicate canonical machine names (space vs underscore & across washer/dryer) across different active rows.
        if !is_legacy_upsert_by_name {
            if let Some(conflict) = all_machines.iter().find(|m| {
                Some(m.id) != machine_id
                    && m.name.trim().replace(' ', "_").to_lowercase() == canon_name
            }) {
                return Err((
                    409,
                    format!(
                        "Nama mesin '{}' sudah digunakan oleh mesin lain (id={}).",
                        conflict.name, conflict.id
                    ),
                ));
            }
        }

        // Block binding the same (provider, external_id) to two different active machines.
        if let Some(ref ext) = external_id {
            if !ext.is_empty() {
                let target_prov = provider
                    .as_deref()
                    .filter(|s| !s.is_empty())
                    .or_else(|| existing_for_edit.as_ref().map(|m| m.provider.as_str()))
                    .unwrap_or("tuya");
                if let Some(conflict) = all_machines.iter().find(|m| {
                    Some(m.id) != machine_id
                        && m.provider.eq_ignore_ascii_case(target_prov)
                        && m.external_id.as_deref().map(str::trim) == Some(ext.as_str())
                }) {
                    return Err((
                        409,
                        format!(
                            "Perangkat tersebut sudah dipetakan ke mesin '{}'.",
                            conflict.name
                        ),
                    ));
                }
            }
        }

        // Block renaming (including case-only rename!) OR changing provider/external_id/type while occupied!
        let mut old_sensor_to_purge: Option<String> = None;
        if let Some(ref existing) = existing_for_edit {
            let old_sensor = existing.name.trim().replace(' ', "_");
            let new_sensor = name.trim().replace(' ', "_");
            let name_changed = existing.name.trim() != name.trim();
            let prov_changed = provider
                .as_deref()
                .filter(|s| !s.is_empty())
                .map(|p| !p.eq_ignore_ascii_case(&existing.provider))
                .unwrap_or(false);
            let ext_changed = external_id
                .as_deref()
                .map(|e| e != existing.external_id.as_deref().map(str::trim).unwrap_or(""))
                .unwrap_or(false);
            let url_changed = existing.url.trim() != url.trim();
            let key_changed = !existing.key.trim().eq_ignore_ascii_case(&key);

            if (name_changed || prov_changed || ext_changed || url_changed || key_changed)
                && machine_manager::is_machine_occupied(&old_sensor)
            {
                return Err((
                    409,
                    format!(
                        "Tidak dapat mengubah pengaturan '{}' karena mesin sedang dipakai pelanggan. Selesaikan sesi terlebih dahulu.",
                        existing.name
                    ),
                ));
            }
            if old_sensor != new_sensor || prov_changed || ext_changed || url_changed {
                old_sensor_to_purge = Some(old_sensor);
            }
        }

        let effective_machine_id = machine_id.or_else(|| {
            if is_legacy_upsert_by_name {
                existing_for_edit.as_ref().map(|m| m.id)
            } else {
                None
            }
        });
        let saved = database::save_machine_with_meta(
            &name,
            &url,
            &key,
            effective_machine_id,
            provider.as_deref(),
            external_id.as_deref(),
        );
        if saved {
            if let Some(old_s) = old_sensor_to_purge {
                sse_manager::remove_latest_state(&old_s);
                machine_manager::bump_mutation_for_entity(&old_s);
                lg_manager::clear_machine_poll_state(&old_s);
            }
            let new_s = name.trim().replace(' ', "_");
            lg_manager::clear_machine_poll_state(&new_s);
            lg_manager::reload_devices_from_db();
            tuya_manager::invalidate_machine_binding_cache();
            Ok(())
        } else {
            Err((500, "Failed to save machine".to_string()))
        }
    })
    .await;

    match outcome {
        Ok(()) => HttpResponse::json_value(
            200,
            &json!({ "success": true, "message": "Machine saved successfully" }),
        ),
        Err((status, err)) => HttpResponse::json_value(status, &json!({ "error": err })),
    }
}

async fn handle_machines_delete(machine_id: i64) -> HttpResponse {
    let outcome: Result<(), (u16, String)> = run_blocking(move || {
        let mut sensor_to_purge: Option<String> = None;
        if let Some(existing) = database::get_all_machines()
            .into_iter()
            .find(|m| m.id == machine_id)
        {
            let sensor = existing.name.trim().replace(' ', "_");
            if machine_manager::is_machine_occupied(&sensor) {
                return Err((
                    409,
                    format!(
                        "Tidak dapat menghapus '{}' karena mesin sedang dipakai pelanggan. Selesaikan sesi terlebih dahulu.",
                        existing.name
                    ),
                ));
            }
            sensor_to_purge = Some(sensor);
        }
        let deleted = database::delete_machine(machine_id);
        if deleted {
            if let Some(old_s) = sensor_to_purge {
                sse_manager::remove_latest_state(&old_s);
                machine_manager::bump_mutation_for_entity(&old_s);
                lg_manager::clear_machine_poll_state(&old_s);
            }
            lg_manager::reload_devices_from_db();
            tuya_manager::invalidate_machine_binding_cache();
            Ok(())
        } else {
            Err((500, "Failed to delete machine".to_string()))
        }
    })
    .await;

    match outcome {
        Ok(()) => HttpResponse::json_value(
            200,
            &json!({ "success": true, "message": "Machine deleted successfully" }),
        ),
        Err((status, err)) => HttpResponse::json_value(status, &json!({ "error": err })),
    }
}

async fn handle_machines_reorder(req: &HttpRequest) -> HttpResponse {
    let Some(data) = req.json_body() else {
        return HttpResponse::json_value(
            400,
            &json!({ "error": "Missing or invalid ids parameter" }),
        );
    };
    let Some(arr) = data.get("ids").and_then(Value::as_array) else {
        return HttpResponse::json_value(
            400,
            &json!({ "error": "Missing or invalid ids parameter" }),
        );
    };
    let ids: Vec<i64> = arr.iter().filter_map(json_as_i64).collect();
    if ids.len() != arr.len() {
        return HttpResponse::json_value(
            400,
            &json!({ "error": "Missing or invalid ids parameter" }),
        );
    }

    let ok = run_blocking(move || {
        let reordered = database::reorder_machines(&ids);
        if reordered {
            lg_manager::reload_devices_from_db();
            tuya_manager::invalidate_machine_binding_cache();
        }
        reordered
    })
    .await;

    if ok {
        HttpResponse::json_value(
            200,
            &json!({ "success": true, "message": "Machines reordered successfully" }),
        )
    } else {
        HttpResponse::json_value(500, &json!({ "error": "Failed to reorder machines" }))
    }
}

async fn handle_thinq_discover() -> HttpResponse {
    let devices = lg_manager::discover_thinq_devices(true).await;
    HttpResponse::json_pretty(200, &devices)
}

fn filter_washer_discover_names(devices: &[lg_manager::PatDeviceInfo]) -> Vec<String> {
    let mut names = Vec::new();
    for d in devices {
        let raw_name = d.name.trim();
        if raw_name.is_empty() {
            continue;
        }
        if database::classify_lg_device_type(&d.device_type, raw_name) == "cuci"
            && !names.iter().any(|n| n == raw_name)
        {
            names.push(raw_name.to_string());
        }
    }
    names
}

fn filter_dryer_discover_names(
    lg_devices: &[lg_manager::PatDeviceInfo],
    tuya_devices: &[tuya_manager::TuyaDeviceRecord],
) -> Vec<String> {
    let mut names = Vec::new();
    for d in lg_devices {
        let raw_name = d.name.trim();
        if raw_name.is_empty() {
            continue;
        }
        if database::classify_lg_device_type(&d.device_type, raw_name) == "pengering"
            && !names.iter().any(|n| n == raw_name)
        {
            names.push(raw_name.to_string());
        }
    }
    for d in tuya_devices {
        let raw_name = d.name.trim();
        if !raw_name.is_empty() && !names.iter().any(|n| n == raw_name) {
            names.push(raw_name.to_string());
        }
    }
    names
}

async fn handle_washer_discover() -> HttpResponse {
    let devices = lg_manager::discover_thinq_devices(true).await;
    let names = filter_washer_discover_names(&devices);
    HttpResponse::json_pretty(200, &names)
}

async fn handle_dryer_discover() -> HttpResponse {
    let lg_devices = lg_manager::discover_thinq_devices(true).await;
    let _ = tokio::time::timeout(
        Duration::from_secs(4),
        tuya_manager::scan_and_update_local_ips(),
    )
    .await;
    let tuya_devices = tuya_manager::get_cz_devices();
    let names = filter_dryer_discover_names(&lg_devices, &tuya_devices);
    HttpResponse::json_pretty(200, &names)
}

async fn handle_machine_probe_state(req: &HttpRequest, is_dryer: bool) -> HttpResponse {
    let Some(data) = non_empty_json_body(req) else {
        return HttpResponse::json_value(400, &json!({ "error": "No JSON body" }));
    };
    let entity_id = data
        .get("entity_id")
        .and_then(Value::as_str)
        .unwrap_or("")
        .trim();
    if entity_id.is_empty() {
        return HttpResponse::json_value(400, &json!({ "error": "Missing entity_id" }));
    }

    let sensor = machine_manager::resolve_entity(entity_id)
        .unwrap_or_else(|| entity_id.replace(' ', "_"));
    let raw = sse_manager::get_latest_state(&sensor)
        .or_else(|| sse_manager::get_latest_state(entity_id))
        .unwrap_or_else(|| format!("{sensor}|Ready|Idle|--:--|-|-|0"));
    let parts: Vec<&str> = raw.split('|').collect();
    let mut state = parts.get(1).copied().unwrap_or("Ready").to_string();
    let mut run_state = parts.get(2).copied().unwrap_or("Idle").to_string();
    let mut remain_time = parts.get(3).copied().unwrap_or("--:--").to_string();
    let current_course = parts.get(4).copied().unwrap_or("-").to_string();

    if is_dryer && tuya_manager::resolve_tuya_device(entity_id).is_some() {
        let stat = tuya_manager::get_dryer_status(entity_id).await;
        if stat.online && stat.success {
            state = if stat.switch { "RELAY ON" } else { "READY" }.to_string();
            run_state = if stat.switch { "Relay ON" } else { "Idle" }.to_string();
            if stat.countdown > 0 {
                remain_time = format!("{}:{:02}", stat.countdown / 60, stat.countdown % 60);
            }
        } else {
            state = "OFFLINE".to_string();
            run_state = "Offline".to_string();
        }
    }

    HttpResponse::json_value(
        200,
        &json!({
            "entity_id": entity_id,
            "state": state,
            "run_state": run_state,
            "remain_time": remain_time,
            "current_course": current_course,
            "title": entity_id,
        }),
    )
}

async fn handle_tuya_settings_get() -> HttpResponse {
    let payload = run_blocking(|| {
        let creds = tuya_manager::load_tuya_credentials();
        let cfg = lg_manager::load_lg_config();
        json!({
            "success": true,
            "access_id": creds.access_id,
            "access_secret": creds.access_secret,
            "app_uid": creds.app_uid,
            "endpoint": if creds.endpoint.is_empty() { "https://openapi.tuyaus.com".to_string() } else { creds.endpoint },
            "dryer_duration_minutes": cfg.get("dryer_duration_minutes").and_then(json_as_i64).unwrap_or(45),
            "dryer_always_on": cfg.get("dryer_always_on").and_then(json_as_bool).unwrap_or(false),
        })
    })
    .await;
    HttpResponse::json_value(200, &payload)
}

fn load_raw_devices_json_array() -> Vec<Value> {
    let path = config::devices_json_path();
    if let Ok(raw) = std::fs::read_to_string(&path) {
        if let Ok(val) = serde_json::from_str::<Value>(&raw) {
            if let Some(arr) = val.get("devices").and_then(Value::as_array) {
                return arr.clone();
            }
            if let Some(arr) = val.as_array() {
                return arr.clone();
            }
        }
    }
    tuya_manager::load_devices_list()
        .into_iter()
        .filter_map(|d| serde_json::to_value(d).ok())
        .collect()
}

fn merge_tuya_settings_credentials(
    existing: &tuya_manager::TuyaCredentials,
    data: &Value,
) -> (tuya_manager::TuyaCredentials, bool) {
    let pick = |key: &str, prev: &str| -> String {
        data.get(key)
            .and_then(Value::as_str)
            .map(str::trim)
            .filter(|s| !s.is_empty())
            .map(str::to_string)
            .unwrap_or_else(|| prev.trim().to_string())
    };
    let access_id = pick("access_id", &existing.access_id);
    let access_secret = pick("access_secret", &existing.access_secret);
    let app_uid = pick("app_uid", &existing.app_uid);
    let mut endpoint = pick("endpoint", &existing.endpoint);
    if endpoint.is_empty() {
        endpoint = tuya_manager::TUYA_DEFAULT_ENDPOINT.to_string();
    }
    let next = tuya_manager::TuyaCredentials {
        access_id,
        access_secret,
        app_uid,
        endpoint,
    };
    let changed = next != *existing;
    (next, changed)
}

async fn handle_tuya_settings_post(req: &HttpRequest) -> HttpResponse {
    let data = req.json_body().unwrap_or_else(|| json!({}));
    let creds_changed = run_blocking(move || {
        let existing = tuya_manager::load_tuya_credentials();
        let (creds, changed) = merge_tuya_settings_credentials(&existing, &data);

        let mut cfg = lg_manager::load_lg_config();
        if !cfg.is_object() {
            cfg = json!({});
        }
        let obj = cfg.as_object_mut().expect("config object");
        obj.insert("tuya_access_id".to_string(), json!(creds.access_id));
        obj.insert("tuya_access_secret".to_string(), json!(creds.access_secret));
        obj.insert("tuya_app_uid".to_string(), json!(creds.app_uid));
        obj.insert("tuya_endpoint".to_string(), json!(creds.endpoint));
        if let Some(d) = data.get("dryer_duration_minutes").and_then(json_as_i64) {
            obj.insert("dryer_duration_minutes".to_string(), json!(d));
        }
        if let Some(a) = data.get("dryer_always_on").and_then(json_as_bool) {
            obj.insert("dryer_always_on".to_string(), json!(a));
        }
        lg_manager::save_lg_config(&cfg);

        let raw_devices = load_raw_devices_json_array();
        tuya_manager::save_tuya_devices_list(&creds, &raw_devices);
        changed
    })
    .await;

    if creds_changed {
        tuya_manager::invalidate_all_token_cache().await;
    }

    HttpResponse::json_value(
        200,
        &json!({ "success": true, "message": "Tuya settings saved successfully" }),
    )
}

async fn handle_tuya_sync_keys(req: &HttpRequest) -> HttpResponse {
    let data = req.json_body().unwrap_or_else(|| json!({}));
    let access_id = data
        .get("access_id")
        .and_then(Value::as_str)
        .unwrap_or("")
        .trim()
        .to_string();
    let access_secret = data
        .get("access_secret")
        .and_then(Value::as_str)
        .unwrap_or("")
        .trim()
        .to_string();
    let app_uid = data
        .get("app_uid")
        .and_then(Value::as_str)
        .unwrap_or("")
        .trim()
        .to_string();
    let endpoint = data
        .get("endpoint")
        .and_then(Value::as_str)
        .map(str::trim)
        .filter(|s| !s.is_empty())
        .unwrap_or("https://openapi.tuyaus.com")
        .to_string();

    if access_id.is_empty() || access_secret.is_empty() || app_uid.is_empty() {
        return HttpResponse::json_value(
            400,
            &json!({ "success": false, "error": "Missing access_id, access_secret, or app_uid" }),
        );
    }

    let res = tuya_manager::sync_tuya_keys(&access_id, &access_secret, &app_uid, Some(&endpoint)).await;
    if res.success {
        HttpResponse::json_value(
            200,
            &json!({
                "success": true,
                "total_devices": res.devices.len(),
                "devices": res.devices,
            }),
        )
    } else {
        HttpResponse::json_value(400, &json!({ "success": false, "error": res.error }))
    }
}

async fn handle_tuya_devices() -> HttpResponse {
    let devices = run_blocking(|| {
        tuya_manager::get_cz_devices()
            .into_iter()
            .map(|mut d| {
                let lookup_key = if !d.id.trim().is_empty() {
                    d.id.clone()
                } else {
                    d.name.clone()
                };
                if let Some(stat) = tuya_manager::get_cached_dryer_status(&lookup_key) {
                    d.online = stat.online && stat.success;
                }
                d
            })
            .collect::<Vec<_>>()
    })
    .await;
    HttpResponse::json_value(200, &json!({ "devices": devices }))
}

// ============================================================================
// Machine Monitoring Controls & Legacy Routes
// ============================================================================

async fn handle_machine_start(req: &HttpRequest) -> HttpResponse {
    let data = req.json_body().unwrap_or_else(|| json!({}));
    let raw_id = data
        .get("entity_id")
        .and_then(Value::as_str)
        .unwrap_or("")
        .to_string();

    run_blocking(move || {
        let Some(entity) = machine_manager::resolve_entity(&raw_id) else {
            return HttpResponse::json_value(400, &json!({ "error": "Invalid machine" }));
        };
        let bypass = data
            .get("bypass_cooldown")
            .and_then(json_as_bool)
            .unwrap_or(true);
        if !bypass && machine_manager::get_machine_status(&entity) == "unready" {
            return HttpResponse::json_value(
                423,
                &json!({ "error": "Machine in cooldown", "bypass_available": true }),
            );
        }

        let raw_duration = data.get("duration").and_then(json_as_i64);
        let cfg = lg_manager::load_lg_config();
        let low = entity.to_lowercase();
        let is_lg_entity = lg_manager::is_lg_machine_in_db(&entity);
        let is_dry_entity = !is_lg_entity
            && (tuya_manager::resolve_tuya_device(&entity).is_some()
                || tuya_manager::is_dryer_machine_binding(&entity)
                || low.contains("pengering")
                || crate::app::utils::contains_dryer_keyword(&low));
        let is_always_on = cfg
            .get("dryer_always_on")
            .and_then(json_as_bool)
            .unwrap_or(false);
        let duration_seconds: i64 = if is_dry_entity {
            let dm = raw_duration.unwrap_or(0);
            if dm <= 0 {
                if is_always_on {
                    0
                } else {
                    cfg.get("dryer_duration_minutes")
                        .and_then(json_as_i64)
                        .unwrap_or(45)
                        * 60
                }
            } else {
                dm * 60
            }
        } else {
            // For washers: pass 0 when omitted or <= 0 so start_machine_monitoring_inner enforces
            // a 5-min (300s) booking window for online LG washers and configured washer duration
            // (40m) only for offline/manual/bypass washers.
            match raw_duration {
                Some(dm) if dm > 0 => dm * 60,
                _ => 0,
            }
        };

        let customer_name = data
            .get("customer_name")
            .and_then(Value::as_str)
            .map(str::to_string);
        let customer_phone = data
            .get("customer_phone")
            .and_then(Value::as_str)
            .map(str::to_string);
        let source = data
            .get("source")
            .and_then(Value::as_str)
            .unwrap_or("customer");
        let order_id = data.get("order_id").and_then(json_as_i64);

        let (msg, code) = machine_manager::start_machine_monitoring(
            &entity,
            customer_name.as_deref(),
            customer_phone.as_deref(),
            source,
            duration_seconds,
            order_id,
        );
        if code >= 400 {
            HttpResponse::json_value(code, &json!({ "error": msg, "message": msg }))
        } else {
            HttpResponse::json_value(code, &json!({ "message": msg }))
        }
    })
    .await
}

async fn handle_machine_stop(req: &HttpRequest) -> HttpResponse {
    let data = req.json_body().unwrap_or_else(|| json!({}));
    let raw_id = data
        .get("entity_id")
        .and_then(Value::as_str)
        .unwrap_or("")
        .to_string();
    let only_if_booking = data
        .get("only_if_booking")
        .and_then(json_as_bool)
        .unwrap_or(false);

    run_blocking(move || {
        let Some(entity) = machine_manager::resolve_entity(&raw_id) else {
            return HttpResponse::json_value(400, &json!({ "error": "Invalid machine" }));
        };
        if only_if_booking
            && (machine_manager::has_saw_running(&entity)
                || machine_manager::is_machine_actively_running(&entity))
        {
            return HttpResponse::json_value(
                409,
                &json!({
                    "error": "Mesin sudah mulai berjalan secara fisik, pembatalan booking ditolak agar siklus aktif tidak terhapus.",
                    "already_running": true
                }),
            );
        }
        let source = data
            .get("source")
            .and_then(Value::as_str)
            .unwrap_or("admin");
        let (msg, code) = machine_manager::stop_machine_monitoring(&entity, source);
        HttpResponse::json_value(code, &json!({ "message": msg }))
    })
    .await
}

async fn handle_machine_replace(req: &HttpRequest) -> HttpResponse {
    let data = req.json_body().unwrap_or_else(|| json!({}));
    let raw_id = data
        .get("entity_id")
        .and_then(Value::as_str)
        .unwrap_or("")
        .to_string();

    run_blocking(move || {
        let Some(entity) = machine_manager::resolve_entity(&raw_id) else {
            return HttpResponse::json_value(400, &json!({ "error": "Invalid machine" }));
        };
        let new_name = data
            .get("new_customer_name")
            .and_then(Value::as_str)
            .unwrap_or("Pelanggan");
        let new_phone = data.get("new_customer_phone").and_then(Value::as_str);
        let prev_phone = data.get("previous_customer_phone").and_then(Value::as_str);
        let send_wa = data
            .get("send_wa_to_previous")
            .and_then(json_as_bool)
            .unwrap_or(false);
        let wa_msg = data.get("wa_message").and_then(Value::as_str);
        let new_order_id = data
            .get("new_order_id")
            .or_else(|| data.get("order_id"))
            .and_then(json_as_i64);
        let duration_seconds = data
            .get("duration_seconds")
            .and_then(json_as_i64)
            .or_else(|| data.get("duration").and_then(json_as_i64).map(|m| m * 60));
        let force_send_wa = data
            .get("force_send_wa")
            .and_then(json_as_bool)
            .unwrap_or(false);

        let (msg, code) = machine_manager::replace_customer_with_options(
            &entity,
            new_name,
            new_phone,
            send_wa,
            wa_msg,
            prev_phone,
            new_order_id,
            duration_seconds,
            force_send_wa,
        );
        if code >= 400 {
            HttpResponse::json_value(code, &json!({ "error": msg, "message": msg }))
        } else {
            HttpResponse::json_value(code, &json!({ "message": msg }))
        }
    })
    .await
}

async fn handle_machine_finish(req: &HttpRequest) -> HttpResponse {
    let data = req.json_body().unwrap_or_else(|| json!({}));
    let raw_id = data
        .get("entity_id")
        .and_then(Value::as_str)
        .unwrap_or("")
        .to_string();

    run_blocking(move || {
        let Some(entity) = machine_manager::resolve_entity(&raw_id) else {
            return HttpResponse::json_value(400, &json!({ "error": "Invalid machine" }));
        };
        let send_wa = data
            .get("send_wa")
            .and_then(json_as_bool)
            .unwrap_or(true);
        let wa_msg = data.get("wa_message").and_then(Value::as_str);
        let cust_phone = data.get("customer_phone").and_then(Value::as_str);
        let force_send_wa = data
            .get("force_send_wa")
            .and_then(json_as_bool)
            .unwrap_or(false);

        let (msg, code) = machine_manager::finish_and_notify_with_options(
            &entity,
            send_wa,
            wa_msg,
            cust_phone,
            force_send_wa,
        );
        HttpResponse::json_value(code, &json!({ "message": msg }))
    })
    .await
}

/// Sends raw ESC/POS bytes directly to a wired Windows USB thermal printer via `winspool.drv`
/// (native Win2000/XP/Win7/Win10+ API — zero extra dependencies).
#[cfg(windows)]
fn send_raw_bytes_to_windows_printer(
    printer_name: &str,
    doc_name: &str,
    bytes: &[u8],
) -> Result<usize, String> {
    use std::ffi::OsStr;
    use std::os::windows::ffi::OsStrExt;
    use std::ptr;

    #[repr(C)]
    struct DocInfo1W {
        p_doc_name: *const u16,
        p_output_file: *const u16,
        p_datatype: *const u16,
    }

    #[link(name = "winspool")]
    extern "system" {
        fn OpenPrinterW(
            p_printer_name: *const u16,
            ph_printer: *mut *mut std::ffi::c_void,
            p_default: *mut std::ffi::c_void,
        ) -> i32;
        fn StartDocPrinterW(
            h_printer: *mut std::ffi::c_void,
            level: u32,
            p_doc_info: *const DocInfo1W,
        ) -> u32;
        fn StartPagePrinter(h_printer: *mut std::ffi::c_void) -> i32;
        fn WritePrinter(
            h_printer: *mut std::ffi::c_void,
            p_buf: *const u8,
            cb_buf: u32,
            pc_written: *mut u32,
        ) -> i32;
        fn EndPagePrinter(h_printer: *mut std::ffi::c_void) -> i32;
        fn EndDocPrinter(h_printer: *mut std::ffi::c_void) -> i32;
        fn ClosePrinter(h_printer: *mut std::ffi::c_void) -> i32;
    }

    fn to_wide(s: &str) -> Vec<u16> {
        OsStr::new(s).encode_wide().chain(std::iter::once(0)).collect()
    }

    let safe_doc = if doc_name.trim().is_empty() {
        "SmartLaundry ESC/POS"
    } else {
        doc_name.trim()
    };
    let name_w = to_wide(printer_name);
    let doc_w = to_wide(safe_doc);
    let raw_w = to_wide("RAW");

    unsafe {
        let mut handle: *mut std::ffi::c_void = ptr::null_mut();
        if OpenPrinterW(name_w.as_ptr(), &mut handle, ptr::null_mut()) == 0 || handle.is_null() {
            let os_err = std::io::Error::last_os_error();
            return Err(format!("Gagal membuka printer '{printer_name}': {os_err}"));
        }
        let doc_info = DocInfo1W {
            p_doc_name: doc_w.as_ptr(),
            p_output_file: ptr::null(),
            p_datatype: raw_w.as_ptr(),
        };
        let job_id = StartDocPrinterW(handle, 1, &doc_info);
        if job_id == 0 {
            let os_err = std::io::Error::last_os_error();
            ClosePrinter(handle);
            return Err(format!("StartDocPrinterW gagal untuk '{printer_name}': {os_err}"));
        }
        if StartPagePrinter(handle) == 0 {
            let os_err = std::io::Error::last_os_error();
            EndDocPrinter(handle);
            ClosePrinter(handle);
            return Err(format!("StartPagePrinter gagal: {os_err}"));
        }
        let mut total_written: usize = 0;
        let mut write_err: Option<String> = None;
        while total_written < bytes.len() {
            let remaining = &bytes[total_written..];
            let chunk_len = remaining.len().min(u32::MAX as usize) as u32;
            let mut written: u32 = 0;
            let ok = WritePrinter(handle, remaining.as_ptr(), chunk_len, &mut written);
            if ok == 0 {
                let os_err = std::io::Error::last_os_error();
                write_err = Some(format!("WritePrinter gagal: {os_err}"));
                break;
            }
            if written == 0 {
                write_err = Some("WritePrinter mengembalikan 0 byte".to_string());
                break;
            }
            total_written += written as usize;
        }
        EndPagePrinter(handle);
        EndDocPrinter(handle);
        ClosePrinter(handle);
        if let Some(err) = write_err {
            return Err(err);
        }
        Ok(total_written)
    }
}

#[cfg(not(windows))]
fn send_raw_bytes_to_windows_printer(
    _printer_name: &str,
    _doc_name: &str,
    _bytes: &[u8],
) -> Result<usize, String> {
    Err("Raw USB printing only supported on Windows".to_string())
}

async fn handle_printer_raw_usb(req: &HttpRequest) -> HttpResponse {
    use base64::Engine as _;
    let Some(data) = non_empty_json_body(req) else {
        return HttpResponse::json_value(400, &json!({ "success": false, "error": "No JSON body" }));
    };
    let printer_name = data
        .get("printer_name")
        .and_then(Value::as_str)
        .unwrap_or("")
        .trim()
        .to_string();
    let doc_name = data
        .get("doc_name")
        .and_then(Value::as_str)
        .unwrap_or("SmartLaundry ESC/POS")
        .trim()
        .to_string();
    let payload_b64 = data
        .get("data_base64")
        .and_then(Value::as_str)
        .unwrap_or("")
        .trim();
    if printer_name.is_empty() || payload_b64.is_empty() {
        return HttpResponse::json_value(
            400,
            &json!({ "success": false, "error": "printer_name dan data_base64 wajib diisi" }),
        );
    }
    let Ok(bytes) = base64::engine::general_purpose::STANDARD.decode(payload_b64) else {
        return HttpResponse::json_value(
            400,
            &json!({ "success": false, "error": "data_base64 tidak valid" }),
        );
    };
    if bytes.is_empty() {
        return HttpResponse::json_value(
            400,
            &json!({ "success": false, "error": "Payload cetak kosong" }),
        );
    }
    let p_log = printer_name.clone();
    let res =
        run_blocking(move || send_raw_bytes_to_windows_printer(&printer_name, &doc_name, &bytes))
            .await;
    match res {
        Ok(written) => {
            debug_manager::log_stdout(&format!(
                "[Printer RAW USB] Sent {written} bytes directly to '{p_log}'"
            ));
            HttpResponse::json_value(
                200,
                &json!({ "success": true, "bytes_written": written }),
            )
        }
        Err(err) => {
            debug_manager::log_stderr(&format!(
                "[Printer RAW USB] Failed on '{p_log}': {err}"
            ));
            HttpResponse::json_value(500, &json!({ "success": false, "error": err }))
        }
    }
}

async fn handle_legacy_machine_action(
    machine: String,
    action: String,
    nama: String,
) -> HttpResponse {
    let m_low = machine.to_lowercase();
    if matches!(m_low.as_str(), "api" | "static" | "events") {
        return HttpResponse::json_value(404, &json!({ "error": "Endpoint not found" }));
    }

    run_blocking(move || {
        let Some(entity) = machine_manager::resolve_entity(&machine) else {
            return HttpResponse::json_value(404, &json!({ "error": "unknown machine" }));
        };
        let cmd_on = config::configured_perintah_hidup();
        let cmd_off = config::configured_perintah_mati();

        if action.eq_ignore_ascii_case(&cmd_on) {
            if machine_manager::get_machine_status(&entity) == "unready" {
                return HttpResponse::text(423, "unready");
            }
            let (res, code) =
                machine_manager::start_machine_monitoring(&entity, None, None, &nama, 300, None);
            HttpResponse::text(code, res)
        } else if action.eq_ignore_ascii_case(&cmd_off) {
            let (res, code) = machine_manager::stop_machine_monitoring(&entity, &nama);
            HttpResponse::text(code, res)
        } else {
            HttpResponse::text(400, "invalid action")
        }
    })
    .await
}

// ============================================================================
// WhatsApp Bridge & Proxy Routes
// ============================================================================

fn non_empty_json_body(req: &HttpRequest) -> Option<Value> {
    let val = req.json_body()?;
    let is_falsy = match &val {
        Value::Null => true,
        Value::Bool(b) => !*b,
        Value::Number(n) => n.as_f64() == Some(0.0),
        Value::String(s) => s.is_empty(),
        Value::Array(a) => a.is_empty(),
        Value::Object(m) => m.is_empty(),
    };
    if is_falsy {
        None
    } else {
        Some(val)
    }
}

async fn handle_wa_send_custom(req: &HttpRequest) -> HttpResponse {
    let Some(data) = non_empty_json_body(req) else {
        return HttpResponse::json_value(400, &json!({ "error": "No JSON body" }));
    };
    let phone = data.get("phone").and_then(Value::as_str).unwrap_or("");
    let message = data.get("message").and_then(Value::as_str).unwrap_or("");
    if phone.is_empty() || message.is_empty() {
        return HttpResponse::json_value(
            400,
            &json!({ "error": "Phone and message are required" }),
        );
    }

    let result = wa_bridge::send_wa_message(phone, message, true).await;
    if !result.success {
        debug_manager::log_stderr(&format!("[WA] Custom send failed for {phone}: {:?}", result.error));
    }
    let code = if result.success { 200 } else { 500 };
    HttpResponse::json_pretty(code, &result)
}

async fn handle_wa_send(req: &HttpRequest) -> HttpResponse {
    let Some(data) = non_empty_json_body(req) else {
        return HttpResponse::json_value(400, &json!({ "error": "No JSON body" }));
    };
    let phone = data.get("phone").and_then(Value::as_str).unwrap_or("");
    let message = data.get("message").and_then(Value::as_str).unwrap_or("");
    let result = wa_bridge::send_wa_message(phone, message, true).await;
    if !result.success {
        debug_manager::log_stderr(&format!("[WA] Send failed for {phone}: {:?}", result.error));
    }
    HttpResponse::json_pretty(200, &result)
}

async fn handle_wa_outbox() -> HttpResponse {
    let pending = run_blocking(|| database::get_pending_wa_outbox(50)).await;
    HttpResponse::json_pretty(200, &pending)
}

async fn handle_wa_status() -> HttpResponse {
    let status = wa_bridge::get_wa_status().await;
    HttpResponse::json_pretty(200, &status)
}

async fn handle_wa_open_gui() -> HttpResponse {
    let base_url = wa_bridge::current_wa_config().service_url;
    #[cfg(feature = "native-wa")]
    if wa_bridge::is_native_wa_url(&base_url) {
        let _ = wa_native::ensure_client_started().await;
        return HttpResponse::json_value(
            200,
            &json!({
                "success": true,
                "background_only": true,
                "message": "WhatsApp berjalan otomatis di background (Native Rust Multi-Device)."
            }),
        );
    }
    let client = match shared_proxy_client() {
        Ok(c) => c,
        Err(e) => {
            return HttpResponse::json_value(
                503,
                &json!({ "error": format!("WhatsApp service belum siap: {e}") }),
            )
        }
    };
    match client
        .get(format!("{base_url}/open-gui"))
        .timeout(Duration::from_secs(10))
        .send()
        .await
    {
        Ok(resp) => {
            wa_bridge::invalidate_wa_status_cache();
            let code = resp.status().as_u16();
            let bytes = resp.bytes().await.unwrap_or_default().to_vec();
            HttpResponse::raw_json(code, bytes)
        }
        Err(e) => HttpResponse::json_value(
            503,
            &json!({ "error": format!("WhatsApp service belum siap: {e}") }),
        ),
    }
}

async fn handle_wa_logout() -> HttpResponse {
    let res = wa_bridge::logout_wa().await;
    let code = if res.get("success").and_then(Value::as_bool) == Some(true) {
        200
    } else {
        500
    };
    HttpResponse::json_value(code, &res)
}

async fn handle_wa_qr() -> HttpResponse {
    match wa_bridge::get_wa_qr().await {
        Ok(body) => HttpResponse::json_value(200, &body),
        Err((code, err_val)) => HttpResponse::json_value(code, &err_val),
    }
}

async fn handle_wa_test_poll(req: &HttpRequest) -> HttpResponse {
    let phone = req.query_param("phone").unwrap_or("").to_string();
    let base_url = wa_bridge::current_wa_config().service_url;
    #[cfg(feature = "native-wa")]
    if wa_bridge::is_native_wa_url(&base_url) {
        return match wa_native::send_test_poll(&phone).await {
            Ok(v) => HttpResponse::json_value(200, &v),
            Err((c, err)) => HttpResponse::json_value(c, &json!({ "success": false, "error": err })),
        };
    }
    let client = match shared_proxy_client() {
        Ok(c) => c,
        Err(e) => return HttpResponse::json_value(500, &json!({ "error": e })),
    };
    match client
        .get(format!("{base_url}/test-poll"))
        .query(&[("phone", &phone)])
        .timeout(Duration::from_secs(10))
        .send()
        .await
    {
        Ok(resp) => {
            let code = resp.status().as_u16();
            let bytes = resp.bytes().await.unwrap_or_default().to_vec();
            HttpResponse::raw_json(code, bytes)
        }
        Err(e) => HttpResponse::json_value(500, &json!({ "error": e.to_string() })),
    }
}

async fn handle_wa_test_poll_result() -> HttpResponse {
    let base_url = wa_bridge::current_wa_config().service_url;
    #[cfg(feature = "native-wa")]
    if wa_bridge::is_native_wa_url(&base_url) {
        return HttpResponse::json_value(200, &wa_native::get_latest_poll_vote_json());
    }
    let client = match shared_proxy_client() {
        Ok(c) => c,
        Err(e) => return HttpResponse::json_value(500, &json!({ "error": e })),
    };
    match client
        .get(format!("{base_url}/test-poll-result"))
        .timeout(Duration::from_secs(5))
        .send()
        .await
    {
        Ok(resp) => {
            let code = resp.status().as_u16();
            let bytes = resp.bytes().await.unwrap_or_default().to_vec();
            HttpResponse::raw_json(code, bytes)
        }
        Err(e) => HttpResponse::json_value(500, &json!({ "error": e.to_string() })),
    }
}

// ============================================================================
// WhatsApp Chatbot Engine: `/api/wa/chatbot/status-cucian`
// ============================================================================

async fn handle_chatbot_status_cucian(req: &HttpRequest) -> HttpResponse {
    let phone = req
        .query_param("phone")
        .map(str::trim)
        .filter(|s| !s.is_empty())
        .map(str::to_string);
    let order_id = req
        .query_param("order_id")
        .map(str::trim)
        .filter(|s| !s.is_empty())
        .map(str::to_string);
    let service_type = req
        .query_param("service_type")
        .unwrap_or("laundry")
        .to_lowercase();

    if phone.is_none() && order_id.is_none() {
        return HttpResponse::json_value(
            400,
            &json!({ "error": "Missing phone or order_id parameter" }),
        );
    }

    let result = run_blocking(move || {
        let conn = database::get_db_connection().map_err(|e| e.to_string())?;
        build_chatbot_status_reply_with_conn(
            &conn,
            order_id.as_deref(),
            phone.as_deref(),
            &service_type,
        )
    })
    .await;

    match result {
        Ok(message) => HttpResponse::json_value(200, &json!({ "message": message })),
        Err(err) => HttpResponse::json_value(500, &json!({ "error": err })),
    }
}

#[derive(Debug, Clone)]
struct OrderRow {
    id: i64,
    customer_name: String,
    customer_phone: String,
    order_date: String,
    status: String,
}

#[derive(Debug, Clone)]
struct OrderItemRow {
    item_name: String,
    quantity: i64,
    trx_type: i64,
    machine_type: String,
}

#[derive(Debug, Clone)]
struct HistoryRow {
    machine_name: String,
    machine_key: String,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
enum MachineKind {
    Cuci,
    Pengering,
    Other,
}

fn classify_machine_kind(m_type: &str, name_or_entity: &str) -> MachineKind {
    let t = m_type.trim().to_lowercase();
    if t == "cuci" {
        return MachineKind::Cuci;
    }
    if t == "pengering" {
        return MachineKind::Pengering;
    }
    let n = name_or_entity.to_lowercase();
    if n.contains("cuci") || n.contains("wash") {
        MachineKind::Cuci
    } else if n.contains("kering") || n.contains("dry") || n.contains("pengering") {
        MachineKind::Pengering
    } else {
        MachineKind::Other
    }
}

fn accumulate_item_counts(item: &OrderItemRow) -> (i64, i64) {
    let m_type = item.machine_type.trim().to_lowercase();
    let name = item.item_name.to_lowercase();
    let qty = item.quantity;
    if matches!(m_type.as_str(), "gosok" | "iron" | "toko" | "stok") {
        return (0, 0);
    }
    if m_type == "paket_cuci_kering" {
        (qty, qty)
    } else if m_type == "cuci" || (m_type.is_empty() && (name.contains("cuci") || name.contains("wash"))) {
        (qty, 0)
    } else if m_type == "pengering"
        || (m_type.is_empty()
            && (name.contains("kering") || name.contains("dry") || name.contains("pengering")))
    {
        (0, qty)
    } else if name.contains("cuci") || name.contains("wash") {
        (qty, 0)
    } else if name.contains("kering") || name.contains("dry") || name.contains("pengering") {
        (0, qty)
    } else {
        (0, 0)
    }
}

fn is_iron_item(item: &OrderItemRow) -> bool {
    let name = item.item_name.to_lowercase();
    let m_type = item.machine_type.trim().to_lowercase();
    item.trx_type == 2
        || m_type == "gosok"
        || name.contains("gosok")
        || name.contains("setrika")
        || name.contains("iron")
}

fn machines_has_machine_type_col(conn: &Connection) -> bool {
    let Ok(mut stmt) = conn.prepare("PRAGMA table_info(machines)") else {
        return false;
    };
    let Ok(rows) = stmt.query_map([], |r| r.get::<_, String>(1)) else {
        return false;
    };
    let found = rows.flatten().any(|col| col == "machine_type");
    found
}

fn map_order_item_row(r: &rusqlite::Row<'_>) -> rusqlite::Result<OrderItemRow> {
    let quantity = database::parse_order_item_quantity_ref(r.get_ref(1)?, 0);
    Ok(OrderItemRow {
        item_name: r.get::<_, Option<String>>(0)?.unwrap_or_default(),
        quantity,
        trx_type: r.get::<_, Option<i64>>(2)?.unwrap_or(0),
        machine_type: r.get::<_, Option<String>>(3)?.unwrap_or_default(),
    })
}

fn query_order_items(conn: &Connection, order_id: i64) -> Result<Vec<OrderItemRow>, String> {
    let mut stmt = conn
        .prepare(
            "SELECT oi.item_name, oi.quantity, COALESCE(t.type, 0), COALESCE(t.machine_type, '')
             FROM order_items oi
             LEFT JOIN transactions t ON oi.item_id = t.id
             WHERE oi.order_id = ?1",
        )
        .map_err(|e| e.to_string())?;
    let rows = stmt
        .query_map(params![order_id], map_order_item_row)
        .map_err(|e| e.to_string())?;
    Ok(rows.filter_map(Result::ok).collect())
}

fn query_order_history(
    conn: &Connection,
    order_id: i64,
    has_mtype_col: bool,
) -> Result<Vec<HistoryRow>, String> {
    let sql = if has_mtype_col {
        "SELECT h.machine_name, COALESCE(NULLIF(m.machine_type, ''), COALESCE(m.key, ''))
         FROM machine_usage_history h
         LEFT JOIN machines m ON h.machine_id = m.id
         WHERE h.order_id = ?1 AND (h.status = 'Success' OR h.status = 'Bypass Clear')"
    } else {
        "SELECT h.machine_name, COALESCE(m.key, '')
         FROM machine_usage_history h
         LEFT JOIN machines m ON h.machine_id = m.id
         WHERE h.order_id = ?1 AND (h.status = 'Success' OR h.status = 'Bypass Clear')"
    };
    let mut stmt = conn.prepare(sql).map_err(|e| e.to_string())?;
    let rows = stmt
        .query_map(params![order_id], |r| {
            Ok(HistoryRow {
                machine_name: r.get::<_, Option<String>>(0)?.unwrap_or_default(),
                machine_key: r.get::<_, Option<String>>(1)?.unwrap_or_default(),
            })
        })
        .map_err(|e| e.to_string())?;
    Ok(rows.filter_map(Result::ok).collect())
}

fn lookup_machine_key(conn: &Connection, entity_id: &str, clean_name: &str, has_mtype_col: bool) -> String {
    let norm = entity_id.trim().replace(' ', "_");
    let sql = if has_mtype_col {
        "SELECT COALESCE(NULLIF(machine_type, ''), COALESCE(key, '')) FROM machines \
         WHERE LOWER(REPLACE(TRIM(name), ' ', '_')) = LOWER(?1) OR LOWER(TRIM(name)) = LOWER(?2) \
         ORDER BY COALESCE(is_active, 1) DESC LIMIT 1"
    } else {
        "SELECT COALESCE(key, '') FROM machines \
         WHERE LOWER(REPLACE(TRIM(name), ' ', '_')) = LOWER(?1) OR LOWER(TRIM(name)) = LOWER(?2) LIMIT 1"
    };
    conn.query_row(sql, params![norm, clean_name.trim()], |r| r.get::<_, String>(0))
        .optional()
        .ok()
        .flatten()
        .unwrap_or_default()
}

fn is_digits_colon_digits(val: &str) -> bool {
    let Some((a, b)) = val.split_once(':') else {
        return false;
    };
    !a.is_empty() && !b.is_empty() && a.chars().all(|c| c.is_ascii_digit()) && b.chars().all(|c| c.is_ascii_digit())
}

fn format_chatbot_remain_time(run_state: &str, remain_time: &str, parts: &[&str]) -> String {
    let mut actual_time = remain_time;
    if (actual_time.is_empty() || actual_time == "--:--") && parts.len() > 7 {
        let val = parts[7];
        if is_digits_colon_digits(val) {
            actual_time = val;
        }
    }

    if actual_time.is_empty() || actual_time == "--:--" {
        if parts.len() > 1 && matches!(parts[1], "OFFLINE" | "ERROR") {
            return "sisa waktu terputus / offline ⚠️".to_string();
        }
        return "sisa waktu tidak diketahui ⏳".to_string();
    }

    let run_state_lower = run_state.to_lowercase();
    if run_state_lower.contains("menit") || (parts.len() > 7 && actual_time == parts[7]) {
        if let Some((mins, _)) = actual_time.split_once(':') {
            return format!("sisa {mins} Menit");
        }
        return format!("sisa {actual_time} Menit");
    }

    if let Some((h_str, m_str)) = actual_time.split_once(':') {
        if let (Ok(h), Ok(m)) = (h_str.parse::<i64>(), m_str.parse::<i64>()) {
            let total_min = h * 60 + m;
            if total_min == 0 {
                return "Selesai".to_string();
            }
            return format!("sisa {total_min} Menit");
        }
    }

    if let Ok(minutes) = actual_time.parse::<i64>() {
        return format!("sisa {minutes} Menit");
    }

    format!("sisa {actual_time} Menit")
}

fn is_timer_for_this_order(
    conn: &Connection,
    timer: &database::ActiveTimer,
    order_id: i64,
    used_machines: &[String],
) -> bool {
    if let Some(t_oid) = timer.order_id {
        if t_oid != order_id {
            return false;
        }
        return true;
    }

    let entity_id = &timer.entity_id;
    let clean_name = entity_id.replace('_', " ");
    let matches_used = used_machines
        .iter()
        .any(|m| m.eq_ignore_ascii_case(entity_id) || m.eq_ignore_ascii_case(&clean_name));
    if !matches_used {
        return false;
    }
    if timer.started_at.trim().is_empty() {
        return false;
    }

    let active_start = timer.started_at.replace(' ', "T");
    let Ok(mut stmt) = conn.prepare(
        "SELECT started_at FROM machine_usage_history
         WHERE order_id = ?1 AND (LOWER(machine_name) = ?2 OR LOWER(machine_name) = ?3)",
    ) else {
        return false;
    };
    let Ok(rows) = stmt.query_map(
        params![
            order_id,
            entity_id.to_lowercase().replace('_', " "),
            clean_name.to_lowercase()
        ],
        |r| r.get::<_, Option<String>>(0),
    ) else {
        return false;
    };
    for started_opt in rows.flatten() {
        if let Some(started) = started_opt {
            if started.starts_with(&active_start) {
                return true;
            }
        }
    }
    false
}

fn check_if_timer_is_completed(timer: &database::ActiveTimer) -> bool {
    let entity_id = &timer.entity_id;
    if machine_manager::get_machine_status(entity_id).eq_ignore_ascii_case("unready") {
        return false;
    }

    if let Some(state_str) = sse_manager::get_latest_state(entity_id) {
        let parts: Vec<&str> = state_str.split('|').collect();
        let state = parts.get(1).copied().unwrap_or("Ready");
        let run_state = parts.get(2).copied().unwrap_or("Idle");
        let completed_flag = parts.get(6).copied().unwrap_or("0");

        if completed_flag == "1" || run_state == "Completed" {
            return true;
        }

        let state_upper = state.to_uppercase();
        let run_state_clean = run_state.trim();
        let is_running = matches!(state_upper.as_str(), "RUNNING" | "RUN")
            || (!run_state_clean.is_empty()
                && !matches!(
                    run_state_clean,
                    "Idle" | "Completed" | "Ready" | "-" | "unknown"
                ));
        return !is_running;
    }

    // Fallback when running isolated in-memory tests without SSE hydration:
    // treat timers with `is_running == 1` or future `end_time` (unless marked Completed) as active.
    if timer.run_state.eq_ignore_ascii_case("Completed") {
        return true;
    }
    if timer.is_running != 0 {
        return false;
    }
    if let Ok(end_dt) = chrono::NaiveDateTime::parse_from_str(&timer.end_time, "%Y-%m-%d %H:%M:%S")
    {
        return Local::now().naive_local() >= end_dt;
    }
    true
}

fn is_order_fully_completed(
    conn: &Connection,
    order: &OrderRow,
    all_timers: &[database::ActiveTimer],
    has_mtype_col: bool,
) -> Result<bool, String> {
    let status_lower = order.status.to_lowercase();
    if matches!(
        status_lower.as_str(),
        "completed" | "selesai" | "done" | "finished"
    ) {
        return Ok(true);
    }

    let items = query_order_items(conn, order.id)?;
    let mut total_cuci = 0i64;
    let mut total_kering = 0i64;
    for item in &items {
        let (c, k) = accumulate_item_counts(item);
        total_cuci += c;
        total_kering += k;
    }

    if total_cuci == 0 && total_kering == 0 {
        return Ok(false);
    }

    let history = query_order_history(conn, order.id, has_mtype_col)?;
    let mut runs_cuci = 0i64;
    let mut runs_kering = 0i64;
    let mut used_machines = Vec::with_capacity(history.len());
    for row in &history {
        used_machines.push(row.machine_name.clone());
        match classify_machine_kind(&row.machine_key, &row.machine_name) {
            MachineKind::Cuci => runs_cuci += 1,
            MachineKind::Pengering => runs_kering += 1,
            MachineKind::Other => {}
        }
    }

    let mut active_cuci = 0i64;
    let mut active_kering = 0i64;
    for timer in all_timers {
        if is_timer_for_this_order(conn, timer, order.id, &used_machines) {
            let clean_name = timer.entity_id.replace('_', " ");
            let m_key = lookup_machine_key(conn, &timer.entity_id, &clean_name, has_mtype_col);
            match classify_machine_kind(&m_key, &timer.entity_id) {
                MachineKind::Cuci => active_cuci += 1,
                MachineKind::Pengering => active_kering += 1,
                MachineKind::Other => {}
            }
        }
    }

    let completed_cuci = (runs_cuci - active_cuci).max(0);
    let completed_kering = (runs_kering - active_kering).max(0);
    let queue_cuci = (total_cuci - completed_cuci - active_cuci).max(0);
    let queue_kering = (total_kering - completed_kering - active_kering).max(0);

    let mut is_done = true;
    if total_cuci > 0 && (completed_cuci < total_cuci || active_cuci > 0 || queue_cuci > 0) {
        is_done = false;
    }
    if total_kering > 0 && (completed_kering < total_kering || active_kering > 0 || queue_kering > 0) {
        is_done = false;
    }
    Ok(is_done)
}

fn get_total_washes_ordered_before(
    conn: &Connection,
    order_id: i64,
    target_type: MachineKind,
) -> Result<i64, String> {
    let mut stmt = conn
        .prepare(
            "SELECT oi.item_name, oi.quantity, COALESCE(t.type, 0), COALESCE(t.machine_type, '')
             FROM order_items oi
             JOIN orders o ON oi.order_id = o.id
             LEFT JOIN transactions t ON oi.item_id = t.id
             WHERE o.id < ?1",
        )
        .map_err(|e| e.to_string())?;
    let rows = stmt
        .query_map(params![order_id], map_order_item_row)
        .map_err(|e| e.to_string())?;

    let mut total = 0i64;
    for item in rows.flatten() {
        let (c, k) = accumulate_item_counts(&item);
        match target_type {
            MachineKind::Cuci => total += c,
            MachineKind::Pengering => total += k,
            MachineKind::Other => {}
        }
    }
    Ok(total)
}

fn get_total_runs_started(
    conn: &Connection,
    target_type: MachineKind,
    has_mtype_col: bool,
) -> Result<i64, String> {
    let sql = if has_mtype_col {
        "SELECT h.machine_name, COALESCE(NULLIF(m.key, ''), COALESCE(m.machine_type, ''))
         FROM machine_usage_history h
         LEFT JOIN machines m ON h.machine_id = m.id
         WHERE (h.status = 'Success' OR h.status = 'Bypass Clear')"
    } else {
        "SELECT h.machine_name, COALESCE(m.key, '')
         FROM machine_usage_history h
         LEFT JOIN machines m ON h.machine_id = m.id
         WHERE (h.status = 'Success' OR h.status = 'Bypass Clear')"
    };
    let mut stmt = conn.prepare(sql).map_err(|e| e.to_string())?;
    let rows = stmt
        .query_map([], |r| {
            Ok((
                r.get::<_, Option<String>>(0)?.unwrap_or_default(),
                r.get::<_, Option<String>>(1)?.unwrap_or_default(),
            ))
        })
        .map_err(|e| e.to_string())?;

    let mut total = 0i64;
    for (m_name, m_key) in rows.flatten() {
        if classify_machine_kind(&m_key, &m_name) == target_type {
            total += 1;
        }
    }
    Ok(total)
}

fn format_order_short_date(raw_date: &str) -> String {
    let date_part = raw_date.get(..10).unwrap_or(raw_date);
    if date_part.len() == 10
        && date_part.as_bytes()[4] == b'-'
        && date_part.as_bytes()[7] == b'-'
    {
        format!("{}/{}", &date_part[8..10], &date_part[5..7])
    } else {
        date_part.to_string()
    }
}

fn status_indo_label(order_status: &str, is_gosok: bool) -> String {
    match order_status.to_lowercase().as_str() {
        "pending" => "Menunggu Antrean ⏳".to_string(),
        "processing" => {
            if is_gosok {
                "Sedang Disetrika 💨".to_string()
            } else {
                "Sedang Diproses 🧺".to_string()
            }
        }
        "completed" | "done" => "Selesai (Siap Diambil) ✅".to_string(),
        "picked_up" => "Sudah Diambil 🛒".to_string(),
        _ => order_status.to_string(),
    }
}

fn build_timer_display_state(timer: &database::ActiveTimer) -> (String, String, bool) {
    if let Some(state_str) = sse_manager::get_latest_state(&timer.entity_id) {
        let parts: Vec<&str> = state_str.split('|').collect();
        let state = parts.get(1).copied().unwrap_or("Ready");
        let run_state = parts.get(2).copied().unwrap_or("Idle");
        let remain_time = parts.get(3).copied().unwrap_or("--:--");
        let rem_text = format_chatbot_remain_time(run_state, remain_time, &parts);

        let state_upper = state.to_uppercase();
        let run_state_clean = run_state.trim();
        let is_timer_running = matches!(state_upper.as_str(), "RUNNING" | "RUN")
            || (!run_state_clean.is_empty()
                && !matches!(
                    run_state_clean,
                    "Idle" | "Completed" | "Ready" | "-" | "unknown"
                ));
        return (rem_text, run_state.to_string(), is_timer_running);
    }

    let is_timer_running = timer.is_running != 0;
    let rem_text = if is_timer_running {
        if let Some(rem_sec) = timer.last_remain_seconds.filter(|&s| s > 0) {
            format!("sisa {} Menit", (rem_sec + 59) / 60)
        } else {
            "sisa waktu tidak diketahui ⏳".to_string()
        }
    } else {
        "sisa waktu tidak diketahui ⏳".to_string()
    };
    (rem_text, timer.run_state.clone(), is_timer_running)
}

/// Builds the 1:1 WhatsApp Markdown status reply for `/api/wa/chatbot/status-cucian`
/// (Scenario A by `order_id` & Scenario B by `phone` + `service_type` `'laundry'` / `'gosok'`).
pub fn build_chatbot_status_reply_with_conn(
    conn: &Connection,
    order_id: Option<&str>,
    phone: Option<&str>,
    service_type: &str,
) -> Result<String, String> {
    let oid_opt = order_id.map(str::trim).filter(|s| !s.is_empty());
    let phone_opt = phone.map(str::trim).filter(|s| !s.is_empty());

    if oid_opt.is_none() && phone_opt.is_none() {
        return Err("Missing phone or order_id parameter".to_string());
    }

    let has_mtype_col = machines_has_machine_type_col(conn);
    let all_timers = database::get_all_active_timers_with_conn(conn);

    // Scenario A: Check by Order ID (Nomor Nota)
    if let Some(raw_oid) = oid_opt {
        let order_id_digits: String = raw_oid.chars().filter(|c| c.is_ascii_digit()).collect();
        if order_id_digits.is_empty() {
            return Ok(
                "Nomor Nota tidak valid. Silakan masukkan angka saja (Contoh: *STATUS 123*)."
                    .to_string(),
            );
        }
        let Ok(oid_num) = order_id_digits.parse::<i64>() else {
            return Ok(format!(
                "Maaf Kak, Nomor Nota *#{order_id_digits}* tidak ditemukan di sistem kami. Silakan hubungi kasir untuk konfirmasi."
            ));
        };

        let order_row = conn
            .query_row(
                "SELECT id, COALESCE(customer_name, ''), COALESCE(customer_phone, ''), order_date, status FROM orders WHERE id = ?1",
                params![oid_num],
                |r| {
                    let raw_name = r.get::<_, Option<String>>(1)?.unwrap_or_default();
                    let raw_phone = r.get::<_, Option<String>>(2)?.unwrap_or_default();
                    Ok(OrderRow {
                        id: r.get(0)?,
                        customer_name: database::decrypt_val(&raw_name),
                        customer_phone: database::decrypt_val(&raw_phone),
                        order_date: r.get::<_, Option<String>>(3)?.unwrap_or_default(),
                        status: r.get::<_, Option<String>>(4)?.unwrap_or_else(|| "pending".to_string()),
                    })
                },
            )
            .optional()
            .map_err(|e| e.to_string())?;

        let Some(order) = order_row else {
            return Ok(format!(
                "Maaf Kak, Nomor Nota *#{order_id_digits}* tidak ditemukan di sistem kami. Silakan hubungi kasir untuk konfirmasi."
            ));
        };

        let customer_name = if order.customer_name.trim().is_empty() {
            "Pelanggan".to_string()
        } else {
            order.customer_name.clone()
        };
        let mut status_indo = status_indo_label(&order.status, false);

        let order_items = query_order_items(conn, oid_num)?;
        let mut total_cuci = 0i64;
        let mut total_kering = 0i64;
        for item in &order_items {
            let (c, k) = accumulate_item_counts(item);
            total_cuci += c;
            total_kering += k;
        }

        let usage_history = query_order_history(conn, oid_num, has_mtype_col)?;
        let mut runs_cuci = 0i64;
        let mut runs_kering = 0i64;
        let mut used_machines = Vec::with_capacity(usage_history.len());
        for row in &usage_history {
            used_machines.push(row.machine_name.clone());
            match classify_machine_kind(&row.machine_key, &row.machine_name) {
                MachineKind::Cuci => runs_cuci += 1,
                MachineKind::Pengering => runs_kering += 1,
                MachineKind::Other => {}
            }
        }

        let mut active_cuci = 0i64;
        let mut active_kering = 0i64;
        let mut running_machines_status = Vec::new();

        for timer in &all_timers {
            if !is_timer_for_this_order(conn, timer, oid_num, &used_machines) {
                continue;
            }
            let machine_clean_name = timer.entity_id.replace('_', " ");
            let state_str = sse_manager::get_latest_state(&timer.entity_id).unwrap_or_default();
            let parts: Vec<&str> = if state_str.is_empty() {
                Vec::new()
            } else {
                state_str.split('|').collect()
            };
            let run_state = parts.get(2).copied().unwrap_or("Idle");
            let remain_time = parts.get(3).copied().unwrap_or("--:--");
            let completed_flag = parts.get(6).copied().unwrap_or("0");
            let is_completed = completed_flag == "1" || run_state == "Completed";

            let (icon, status_label) = if !is_completed {
                let m_key =
                    lookup_machine_key(conn, &timer.entity_id, &machine_clean_name, has_mtype_col);
                match classify_machine_kind(&m_key, &timer.entity_id) {
                    MachineKind::Cuci => active_cuci += 1,
                    MachineKind::Pengering => active_kering += 1,
                    MachineKind::Other => {}
                }
                let rem_text = if !state_str.is_empty() {
                    format_chatbot_remain_time(run_state, remain_time, &parts)
                } else {
                    build_timer_display_state(timer).0
                };
                ("🔵", format!("Sedang berjalan ({rem_text})"))
            } else {
                ("✅", "Selesai (Siap Diambil)".to_string())
            };

            running_machines_status.push(format!("{icon} *{machine_clean_name}* ({status_label})"));
        }

        let completed_cuci = (runs_cuci - active_cuci).max(0);
        let completed_kering = (runs_kering - active_kering).max(0);
        let queue_cuci = (total_cuci - completed_cuci - active_cuci).max(0);
        let queue_kering = (total_kering - completed_kering - active_kering).max(0);

        let mut is_done = total_cuci > 0 || total_kering > 0;
        if total_cuci > 0 && (completed_cuci < total_cuci || active_cuci > 0 || queue_cuci > 0) {
            is_done = false;
        }
        if total_kering > 0
            && (completed_kering < total_kering || active_kering > 0 || queue_kering > 0)
        {
            is_done = false;
        }
        if is_done {
            status_indo = "Selesai (Siap Diambil) ✅".to_string();
        }

        let formatted_date = format_order_short_date(&order.order_date);
        let mut reply_msg = format!(
            "=========================\n\
             🧺 *STATUS CUCIAN* 🧺\n\
             =========================\n\
             Halo Kak *{customer_name}*, berikut status Pesanan *#{order_id_digits}* (Tanggal: *{formatted_date}*) Anda:\n\n\
             📌 *Status Utama:* *{status_indo}*\n"
        );

        let mut detail_lines = Vec::new();
        if total_cuci > 0 {
            detail_lines.push(format!(
                "• *Cuci ({total_cuci}x):* Selesai *{completed_cuci}* | Aktif *{active_cuci}* | Antrean *{queue_cuci}*"
            ));
        }
        if total_kering > 0 {
            detail_lines.push(format!(
                "• *Kering ({total_kering}x):* Selesai *{completed_kering}* | Aktif *{active_kering}* | Antrean *{queue_kering}*"
            ));
        }
        if !detail_lines.is_empty() {
            reply_msg.push_str("\n*📋 Rincian Proses:*\n");
            reply_msg.push_str(&detail_lines.join("\n"));
        }

        if !running_machines_status.is_empty() {
            reply_msg.push_str("\n\n*⚡ Mesin Aktif:*\n");
            reply_msg.push_str(&running_machines_status.join("\n"));
        }

        reply_msg.push_str("\n\n=========================\n🙏 Terima kasih! 😊");
        return Ok(reply_msg);
    }

    // Scenario B: Check by Phone Number + service_type ('laundry' or 'gosok')
    let raw_phone = phone_opt.expect("phone checked above");
    let stype = if service_type.trim().is_empty() {
        "laundry".to_string()
    } else {
        service_type.trim().to_lowercase()
    };
    let is_gosok = stype == "gosok";

    let Some(normalized_phone) = wa_bridge::normalize_phone(raw_phone) else {
        return Ok("Nomor HP tidak valid.".to_string());
    };

    let mut matched_timers: Vec<&database::ActiveTimer> = Vec::new();
    if !is_gosok {
        for timer in &all_timers {
            if let Some(ref tp) = timer.customer_phone {
                if wa_bridge::normalize_phone(tp).as_deref() == Some(normalized_phone.as_str()) {
                    matched_timers.push(timer);
                }
            }
        }
    }

    let mut order_stmt = conn
        .prepare(
            "SELECT id, COALESCE(customer_name, ''), COALESCE(customer_phone, ''), order_date, status
             FROM orders
             WHERE LOWER(COALESCE(status, '')) != 'picked_up'",
        )
        .map_err(|e| e.to_string())?;
    let all_active_orders: Vec<OrderRow> = order_stmt
        .query_map([], |r| {
            let raw_name = r.get::<_, Option<String>>(1)?.unwrap_or_default();
            let raw_phone_db = r.get::<_, Option<String>>(2)?.unwrap_or_default();
            Ok(OrderRow {
                id: r.get(0)?,
                customer_name: database::decrypt_val(&raw_name),
                customer_phone: database::decrypt_val(&raw_phone_db),
                order_date: r.get::<_, Option<String>>(3)?.unwrap_or_default(),
                status: r
                    .get::<_, Option<String>>(4)?
                    .unwrap_or_else(|| "pending".to_string()),
            })
        })
        .map_err(|e| e.to_string())?
        .filter_map(Result::ok)
        .collect();

    let mut matched_orders: Vec<OrderRow> = Vec::new();
    for order in all_active_orders {
        if order.customer_phone.is_empty() {
            continue;
        }
        if wa_bridge::normalize_phone(&order.customer_phone).as_deref()
            != Some(normalized_phone.as_str())
        {
            continue;
        }
        let items = query_order_items(conn, order.id)?;
        let has_matching_item = items.iter().any(|item| {
            let iron = is_iron_item(item);
            if is_gosok {
                iron
            } else {
                !iron
            }
        });
        if has_matching_item {
            matched_orders.push(order);
        }
    }

    if !matched_orders.is_empty() {
        let most_recent_date = matched_orders
            .iter()
            .filter_map(|o| {
                if o.order_date.len() >= 10 {
                    Some(o.order_date[..10].to_string())
                } else {
                    None
                }
            })
            .max();

        let mut filtered_orders = Vec::new();
        for order in matched_orders {
            let is_completed =
                is_order_fully_completed(conn, &order, &all_timers, has_mtype_col)?;
            let order_date_str = if order.order_date.len() >= 10 {
                &order.order_date[..10]
            } else {
                ""
            };
            if !is_completed {
                filtered_orders.push(order);
            } else if most_recent_date.as_deref() == Some(order_date_str) {
                filtered_orders.push(order);
            }
        }
        matched_orders = filtered_orders;
    }

    if matched_timers.is_empty() && matched_orders.is_empty() {
        let reply_msg = if is_gosok {
            "Halo Kak, sistem tidak menemukan pesanan setrika aktif yang terhubung dengan nomor WhatsApp ini.\n\n\
             👉 Jika Kakak memiliki **Nomor Nota**, silakan ketik **STATUS [Nomor Nota]** (contoh: *STATUS 123*) untuk mengecek status pesanan Kakak secara langsung!"
        } else {
            "Halo Kak, sistem tidak menemukan cucian aktif atau pesanan berjalan yang terhubung dengan nomor WhatsApp ini.\n\n\
             👉 Jika Kakak memiliki **Nomor Nota**, silakan ketik **STATUS [Nomor Nota]** (contoh: *STATUS 123*) untuk mengecek status pesanan Kakak secara langsung!"
        };
        return Ok(reply_msg.to_string());
    }

    let mut unique_names: Vec<String> = Vec::new();
    let mut seen_names_lower = HashSet::new();
    for order in &matched_orders {
        let n = order.customer_name.trim();
        if !n.is_empty() && seen_names_lower.insert(n.to_lowercase()) {
            unique_names.push(n.to_string());
        }
    }
    for timer in &matched_timers {
        if let Some(ref name) = timer.customer_name {
            let n = name.trim();
            if !n.is_empty() && seen_names_lower.insert(n.to_lowercase()) {
                unique_names.push(n.to_string());
            }
        }
    }

    let customer_greeting = if unique_names.len() == 1 {
        format!("Kak *{}*", unique_names[0])
    } else {
        "Kak".to_string()
    };

    let mut status_lines: Vec<String> = Vec::new();

    if !matched_orders.is_empty() {
        for order in &matched_orders {
            let oid = order.id;
            let status_indo = status_indo_label(&order.status, is_gosok);
            let formatted_date = format_order_short_date(&order.order_date);
            status_lines.push(format!(
                "🔸 *Nota #{oid}* - _({formatted_date})_ ➔ *{status_indo}*"
            ));

            let items = query_order_items(conn, oid)?;
            if is_gosok {
                let o_total_gosok: i64 = items
                    .iter()
                    .filter(|it| is_iron_item(it))
                    .map(|it| it.quantity)
                    .sum();
                if o_total_gosok > 0 {
                    let st_low = order.status.to_lowercase();
                    if matches!(st_low.as_str(), "completed" | "done" | "picked_up") {
                        status_lines.push(format!(
                            "   • *{o_total_gosok}/{o_total_gosok} Setrika:* Selesai ✅"
                        ));
                    } else if matches!(st_low.as_str(), "processing" | "proses") {
                        status_lines.push("   • *Setrika:* Sedang disetrika 💨".to_string());
                    } else {
                        status_lines.push("   • *Setrika:* Menunggu antrean ⏳".to_string());
                    }
                }
                continue;
            }

            let mut o_total_cuci = 0i64;
            let mut o_total_kering = 0i64;
            for item in &items {
                let (c, k) = accumulate_item_counts(item);
                o_total_cuci += c;
                o_total_kering += k;
            }

            let history = query_order_history(conn, oid, has_mtype_col)?;
            let mut o_runs_cuci = 0i64;
            let mut o_runs_kering = 0i64;
            let mut o_used_machines = Vec::with_capacity(history.len());
            for row in &history {
                o_used_machines.push(row.machine_name.clone());
                match classify_machine_kind(&row.machine_key, &row.machine_name) {
                    MachineKind::Cuci => o_runs_cuci += 1,
                    MachineKind::Pengering => o_runs_kering += 1,
                    MachineKind::Other => {}
                }
            }

            let mut o_active_cuci = 0i64;
            let mut o_active_kering = 0i64;
            let mut active_cuci_details: Vec<(String, String, bool)> = Vec::new();
            let mut active_kering_details: Vec<(String, String, bool)> = Vec::new();

            for timer in &all_timers {
                if !is_timer_for_this_order(conn, timer, oid, &o_used_machines) {
                    continue;
                }
                if check_if_timer_is_completed(timer) {
                    continue;
                }
                let machine_clean_name = timer.entity_id.replace('_', " ");
                let m_key =
                    lookup_machine_key(conn, &timer.entity_id, &machine_clean_name, has_mtype_col);
                let (rem_text, _run_state, is_timer_running) = build_timer_display_state(timer);
                let rem_suffix = if rem_text.contains("tidak diketahui")
                    || rem_text.contains("offline")
                    || rem_text.contains("terputus")
                {
                    String::new()
                } else {
                    let rem_clean = rem_text.replace("sisa ", "");
                    format!(" - sisa {rem_clean}")
                };

                match classify_machine_kind(&m_key, &timer.entity_id) {
                    MachineKind::Cuci => {
                        o_active_cuci += 1;
                        active_cuci_details.push((machine_clean_name, rem_suffix, is_timer_running));
                    }
                    MachineKind::Pengering => {
                        o_active_kering += 1;
                        active_kering_details.push((
                            machine_clean_name,
                            rem_suffix,
                            is_timer_running,
                        ));
                    }
                    MachineKind::Other => {}
                }
            }

            let o_completed_cuci = (o_runs_cuci - o_active_cuci).max(0);
            let o_completed_kering = (o_runs_kering - o_active_kering).max(0);
            let o_queue_cuci = (o_total_cuci - o_completed_cuci - o_active_cuci).max(0);
            let o_queue_kering = (o_total_kering - o_completed_kering - o_active_kering).max(0);

            if o_total_cuci > 0 {
                let mut cuci_parts = Vec::new();
                if o_completed_cuci > 0 {
                    cuci_parts.push(format!(
                        "*{o_completed_cuci}/{o_total_cuci} Cuci:* Selesai ✅"
                    ));
                }
                for (idx, (m_name, rem, is_running)) in active_cuci_details.iter().enumerate() {
                    let item_num = o_completed_cuci + (idx as i64) + 1;
                    if *is_running {
                        cuci_parts.push(format!(
                            "*Cuci {item_num}:* Sedang berjalan ({m_name}){rem} 🔵"
                        ));
                    } else {
                        cuci_parts.push(format!(
                            "*Cuci {item_num}:* Booking ({m_name}){rem} ⏳"
                        ));
                    }
                }
                if o_queue_cuci > 0 {
                    let current_q = get_total_runs_started(conn, MachineKind::Cuci, has_mtype_col)?;
                    let total_before =
                        get_total_washes_ordered_before(conn, oid, MachineKind::Cuci)?;
                    for idx in 0..o_queue_cuci {
                        let item_num =
                            o_completed_cuci + (active_cuci_details.len() as i64) + idx + 1;
                        let your_q = total_before
                            + o_completed_cuci
                            + (active_cuci_details.len() as i64)
                            + idx
                            + 1;
                        let q_pos = (your_q - current_q).max(1);
                        cuci_parts.push(format!(
                            "*Cuci {item_num}:* _Masih dalam antrean ke #{q_pos}_ ⏳"
                        ));
                    }
                }
                for cp in cuci_parts {
                    status_lines.push(format!("   • {cp}"));
                }
            }

            if o_total_kering > 0 {
                let mut kering_parts = Vec::new();
                if o_completed_kering > 0 {
                    kering_parts.push(format!(
                        "*{o_completed_kering}/{o_total_kering} Kering:* Selesai ✅"
                    ));
                }
                for (idx, (m_name, rem, is_running)) in active_kering_details.iter().enumerate() {
                    let item_num = o_completed_kering + (idx as i64) + 1;
                    if *is_running {
                        kering_parts.push(format!(
                            "*Kering {item_num}:* Sedang berjalan ({m_name}){rem} 🌀"
                        ));
                    } else {
                        kering_parts.push(format!(
                            "*Kering {item_num}:* Booking ({m_name}){rem} ⏳"
                        ));
                    }
                }
                if o_queue_kering > 0 {
                    let current_q =
                        get_total_runs_started(conn, MachineKind::Pengering, has_mtype_col)?;
                    let total_before =
                        get_total_washes_ordered_before(conn, oid, MachineKind::Pengering)?;
                    for idx in 0..o_queue_kering {
                        let item_num =
                            o_completed_kering + (active_kering_details.len() as i64) + idx + 1;
                        let your_q = total_before
                            + o_completed_kering
                            + (active_kering_details.len() as i64)
                            + idx
                            + 1;
                        let q_pos = (your_q - current_q).max(1);
                        kering_parts.push(format!(
                            "*Kering {item_num}:* _Masih dalam antrean ke #{q_pos}_ ⏳"
                        ));
                    }
                }
                for kp in kering_parts {
                    status_lines.push(format!("   • {kp}"));
                }
            }
        }

        if is_gosok {
            status_lines.insert(0, "*📋 DAFTAR NOTA AKTIF SETRIKA:*".to_string());
        } else {
            status_lines.insert(0, "*📋 DAFTAR NOTA AKTIF:*".to_string());
        }
    } else {
        // Active timers exist without matching order rows (e.g., walk-in manual machine start).
        for timer in &matched_timers {
            let machine_clean_name = timer.entity_id.replace('_', " ");
            let (rem_text, _run_state, is_timer_running) = build_timer_display_state(timer);
            let rem_suffix = if rem_text.contains("tidak diketahui")
                || rem_text.contains("offline")
                || rem_text.contains("terputus")
            {
                String::new()
            } else {
                let rem_clean = rem_text.replace("sisa ", "");
                format!(" - sisa {rem_clean}")
            };
            if is_timer_running {
                status_lines.push(format!(
                    "🔹 *{machine_clean_name}* - Sedang berjalan{rem_suffix} 🔵"
                ));
            } else {
                status_lines.push(format!(
                    "🔹 *{machine_clean_name}* - Booking{rem_suffix} ⏳"
                ));
            }
        }
    }

    let status_text = status_lines.join("\n").trim().to_string();
    let header_title = if is_gosok {
        "💨 *STATUS SETRIKA* 💨"
    } else {
        "🧺 *STATUS CUCIAN* 🧺"
    };
    let service_noun = if is_gosok { "setrikamu" } else { "cucianmu" };

    Ok(format!(
        "=========================\n    {header_title}\n=========================\n\
         Halo {customer_greeting}, berikut status {service_noun} saat ini:\n\n\
         {status_text}\n\n\
         =========================\n\
         🙏 Terima kasih! 😊"
    ))
}

// ============================================================================
// Auth, Coupons, Orders, QRIS, Expenses, & Ledger Routes
// ============================================================================

async fn handle_auth_login(req: &HttpRequest) -> HttpResponse {
    let data = req.json_body().unwrap_or_else(|| json!({}));
    let username = data
        .get("username")
        .and_then(Value::as_str)
        .unwrap_or("")
        .to_string();
    let password = data
        .get("password")
        .and_then(Value::as_str)
        .unwrap_or("")
        .to_string();

    match run_blocking(move || database::verify_user_login(&username, &password)).await {
        Ok(user) => HttpResponse::json_value(200, &json!({ "success": true, "user": user })),
        Err(err) => HttpResponse::json_value(401, &json!({ "success": false, "error": err })),
    }
}

async fn handle_auth_check_admin() -> HttpResponse {
    let exists = run_blocking(database::check_admin_exists).await;
    HttpResponse::json_value(200, &json!({ "success": true, "admin_exists": exists }))
}

async fn handle_auth_create_initial_admin(req: &HttpRequest) -> HttpResponse {
    let data = req.json_body().unwrap_or_else(|| json!({}));
    let username = data
        .get("username")
        .and_then(Value::as_str)
        .unwrap_or("")
        .to_string();
    let password = data
        .get("password")
        .and_then(Value::as_str)
        .unwrap_or("")
        .to_string();

    match run_blocking(move || database::create_initial_admin(&username, &password)).await {
        Ok(user) => HttpResponse::json_value(200, &json!({ "success": true, "user": user })),
        Err(err) => HttpResponse::json_value(400, &json!({ "success": false, "error": err })),
    }
}

async fn handle_auth_create_user(req: &HttpRequest) -> HttpResponse {
    let auth_header = req.header("Authorization").unwrap_or("").to_string();
    let data = req.json_body().unwrap_or_else(|| json!({}));

    let result = run_blocking(move || {
        let token_data = database::verify_auth_token(&auth_header);
        let is_admin = token_data
            .as_ref()
            .map(|t| t.role == "admin")
            .unwrap_or(false);
        if !is_admin {
            let admin_pwd = data
                .get("admin_password")
                .and_then(Value::as_str)
                .unwrap_or("");
            if !database::verify_admin_password(admin_pwd) {
                return Err((403u16, "Akses ditolak: Hanya untuk admin".to_string()));
            }
        }
        let username = data.get("username").and_then(Value::as_str).unwrap_or("");
        let password = data.get("password").and_then(Value::as_str).unwrap_or("");
        let role = data.get("role").and_then(Value::as_str).unwrap_or("user");
        database::create_user_account(username, password, role).map_err(|e| (400u16, e))
    })
    .await;

    match result {
        Ok(user) => HttpResponse::json_value(200, &json!({ "success": true, "user": user })),
        Err((code, err)) => {
            HttpResponse::json_value(code, &json!({ "success": false, "error": err }))
        }
    }
}

async fn handle_auth_verify_admin(req: &HttpRequest) -> HttpResponse {
    let data = req.json_body().unwrap_or_else(|| json!({}));
    let password = data
        .get("password")
        .and_then(Value::as_str)
        .unwrap_or("")
        .to_string();

    let is_valid = run_blocking(move || database::verify_admin_password(&password)).await;
    if is_valid {
        HttpResponse::json_value(200, &json!({ "success": true, "valid": true }))
    } else {
        HttpResponse::json_value(
            401,
            &json!({ "success": false, "valid": false, "error": "Password admin salah" }),
        )
    }
}

async fn handle_auth_change_password(req: &HttpRequest) -> HttpResponse {
    let auth_header = req.header("Authorization").unwrap_or("").to_string();
    let data = req.json_body().unwrap_or_else(|| json!({}));

    let result = run_blocking(move || {
        let is_admin_requested = data
            .get("is_admin_override")
            .and_then(json_as_bool)
            .unwrap_or(false);
        let mut is_admin_verified = false;

        if is_admin_requested {
            let token_data = database::verify_auth_token(&auth_header);
            if token_data.as_ref().map(|t| t.role.as_str()) == Some("admin") {
                is_admin_verified = true;
            } else {
                let admin_pwd = data
                    .get("admin_password")
                    .and_then(Value::as_str)
                    .unwrap_or("");
                if database::verify_admin_password(admin_pwd) {
                    is_admin_verified = true;
                } else {
                    return Err((
                        403u16,
                        "Akses ditolak: Verifikasi admin diperlukan".to_string(),
                    ));
                }
            }
        }

        let Some(user_id) = data.get("user_id").and_then(json_as_i64) else {
            return Err((400u16, "User tidak ditemukan".to_string()));
        };
        let old_password = data
            .get("old_password")
            .and_then(Value::as_str)
            .unwrap_or("");
        let new_password = data
            .get("new_password")
            .and_then(Value::as_str)
            .unwrap_or("");

        database::change_user_password(user_id, old_password, new_password, is_admin_verified)
            .map_err(|e| (400u16, e))
    })
    .await;

    match result {
        Ok(()) => HttpResponse::json_value(
            200,
            &json!({ "success": true, "message": "Password berhasil diubah" }),
        ),
        Err((code, err)) => {
            HttpResponse::json_value(code, &json!({ "success": false, "error": err }))
        }
    }
}

async fn handle_auth_users() -> HttpResponse {
    let users = run_blocking(database::get_all_active_users).await;
    HttpResponse::json_value(200, &json!({ "success": true, "users": users }))
}

async fn handle_auth_verify_token(req: &HttpRequest) -> HttpResponse {
    let mut token = req.header("Authorization").unwrap_or("").to_string();
    if token.is_empty() {
        if let Some(data) = req.json_body() {
            token = data
                .get("token")
                .and_then(Value::as_str)
                .unwrap_or("")
                .to_string();
        }
    }

    match database::verify_auth_token(&token) {
        Some(user) => HttpResponse::json_value(
            200,
            &json!({ "success": true, "valid": true, "user": user }),
        ),
        None => HttpResponse::json_value(
            401,
            &json!({
                "success": false,
                "valid": false,
                "error": "Token tidak valid atau sudah kedaluwarsa"
            }),
        ),
    }
}

fn execute_coupons_transfer_with_conn(
    conn: &Connection,
    data: &Value,
    client_ip: &str,
) -> (u16, Value) {
    let password = data
        .get("password")
        .and_then(Value::as_str)
        .unwrap_or("")
        .trim();

    if password.is_empty() {
        return (
            401,
            json!({
                "success": false,
                "error": "Password otorisasi admin wajib dimasukkan."
            }),
        );
    }

    // Verify admin password BEFORE validating transfer parameters (matches main.py:1750).
    if !database::verify_admin_password_with_conn(conn, password) {
        return (
            401,
            json!({
                "success": false,
                "error": "Password admin salah atau otorisasi ditolak."
            }),
        );
    }

    let (Some(from_id), Some(to_id), Some(amount)) = (
        data.get("from_customer_id").and_then(json_as_i64),
        data.get("to_customer_id").and_then(json_as_i64),
        data.get("amount").and_then(json_as_i64),
    ) else {
        return (
            400,
            json!({ "success": false, "error": "Parameter transfer kupon tidak valid." }),
        );
    };

    match database::transfer_customer_coupons_backend_with_conn(
        conn,
        from_id,
        to_id,
        amount,
        password,
        Some(client_ip),
    ) {
        Ok(transfer) => (
            200,
            json!({
                "success": true,
                "message": "Transfer kupon berhasil.",
                "data": transfer,
            }),
        ),
        Err(msg) => {
            let status_code = if msg.contains("Password admin salah")
                || msg.contains("otorisasi ditolak")
                || msg.contains("wajib dimasukkan")
            {
                401
            } else {
                400
            };
            (status_code, json!({ "success": false, "error": msg }))
        }
    }
}

async fn handle_coupons_transfer(req: &HttpRequest) -> HttpResponse {
    let data = req.json_body().unwrap_or_else(|| json!({}));
    let client_ip = req
        .header("X-Forwarded-For")
        .map(str::to_string)
        .unwrap_or_else(|| req.remote_addr.clone());

    let (status, body) = run_blocking(move || match database::get_connection() {
        Ok(conn) => execute_coupons_transfer_with_conn(&conn, &data, &client_ip),
        Err(err) => (
            500,
            json!({ "success": false, "error": format!("Database error: {err}") }),
        ),
    })
    .await;

    HttpResponse::json_value(status, &body)
}

fn parse_order_items(val: &Value) -> Vec<database::OrderItemInput> {
    let Some(arr) = val.get("items").and_then(Value::as_array) else {
        return Vec::new();
    };
    arr.iter()
        .filter_map(|item| {
            let item_id = item.get("item_id").and_then(json_as_i64)?;
            let quantity = item
                .get("quantity")
                .and_then(|q| {
                    q.as_f64()
                        .or_else(|| {
                            q.as_str()
                                .and_then(|s| s.trim().parse::<f64>().ok())
                        })
                        .or_else(|| json_as_i64(q).map(|n| n as f64))
                })
                .filter(|q| q.is_finite() && *q > 0.0)
                .unwrap_or(1.0);
            let note = item
                .get("note")
                .and_then(Value::as_str)
                .map(str::to_string);
            Some(database::OrderItemInput {
                item_id,
                quantity,
                note,
            })
        })
        .collect()
}

async fn handle_orders_calculate(req: &HttpRequest) -> HttpResponse {
    let data = req.json_body().unwrap_or_else(|| json!({}));
    let items = parse_order_items(&data);
    let calc = run_blocking(move || database::calculate_order_totals(&items)).await;
    HttpResponse::json_value(200, &json!({ "success": true, "calculation": calc }))
}

async fn handle_orders_create(req: &HttpRequest) -> HttpResponse {
    let data = req.json_body().unwrap_or_else(|| json!({}));
    let input = database::CreateOrderInput {
        customer_id: data.get("customer_id").and_then(json_as_i64),
        customer_name: data
            .get("customer_name")
            .and_then(Value::as_str)
            .unwrap_or("")
            .to_string(),
        customer_phone: data
            .get("customer_phone")
            .and_then(Value::as_str)
            .map(str::to_string),
        items: parse_order_items(&data),
        user_id: data.get("user_id").and_then(json_as_i64).unwrap_or(1),
        payment_method: data
            .get("payment_method")
            .and_then(Value::as_str)
            .unwrap_or("Tunai / Cash")
            .to_string(),
        paid_amount: data.get("paid_amount").and_then(json_as_i64),
        is_paid: data.get("is_paid").and_then(json_as_bool),
        assigned_machine_id: data.get("assigned_machine_id").and_then(json_as_i64),
        order_date: data
            .get("order_date")
            .and_then(Value::as_str)
            .map(str::to_string),
        cash_received: data.get("cash_received").and_then(json_as_i64).unwrap_or(0),
        change_amount: data.get("change_amount").and_then(json_as_i64).unwrap_or(0),
        client_order_id: data
            .get("client_order_id")
            .and_then(Value::as_str)
            .map(str::to_string),
        qris_id: data
            .get("qris_id")
            .and_then(Value::as_str)
            .map(str::to_string),
    };

    match run_blocking(move || database::create_order(&input)).await {
        Ok(order) => HttpResponse::json_value(200, &json!({ "success": true, "order": order })),
        Err(err) => HttpResponse::json_value(400, &json!({ "success": false, "error": err })),
    }
}

async fn handle_orders_payment(order_id: i64, req: &HttpRequest) -> HttpResponse {
    let data = req.json_body().unwrap_or_else(|| json!({}));
    let paid_amount = data.get("paid_amount").and_then(json_as_i64).unwrap_or(0);
    let payment_method = data
        .get("payment_method")
        .and_then(Value::as_str)
        .unwrap_or("Tunai / Cash")
        .to_string();
    let is_paid = data.get("is_paid").and_then(json_as_bool);
    let cash_received = data.get("cash_received").and_then(json_as_i64);
    let change_amount = data.get("change_amount").and_then(json_as_i64);

    let res = run_blocking(move || {
        database::update_order_payment(
            order_id,
            paid_amount,
            &payment_method,
            is_paid,
            cash_received,
            change_amount,
        )
    })
    .await;

    match res {
        Ok(order) => HttpResponse::json_value(200, &json!({ "success": true, "order": order })),
        Err(err) => HttpResponse::json_value(400, &json!({ "success": false, "error": err })),
    }
}

fn parse_qris_datetime(raw: &str) -> Option<chrono::NaiveDateTime> {
    let trimmed = raw.trim();
    if let Ok(dt) = chrono::DateTime::parse_from_rfc3339(trimmed) {
        return Some(dt.with_timezone(&Local).naive_local());
    }
    let clean = trimmed.trim_end_matches('Z');
    for fmt in [
        "%Y-%m-%dT%H:%M:%S%.f",
        "%Y-%m-%dT%H:%M:%S",
        "%Y-%m-%d %H:%M:%S%.f",
        "%Y-%m-%d %H:%M:%S",
    ] {
        if let Ok(dt) = chrono::NaiveDateTime::parse_from_str(clean, fmt) {
            return Some(dt);
        }
    }
    if let Ok(d) = chrono::NaiveDate::parse_from_str(clean, "%Y-%m-%d") {
        return d.and_hms_opt(0, 0, 0);
    }
    None
}

async fn handle_qris_verify_pending() -> HttpResponse {
    let res = run_blocking(|| -> Result<Value, String> {
        let conn = database::get_db_connection().map_err(|e| e.to_string())?;
        let mut stmt = conn
            .prepare(
                "SELECT id, customer_name, total_amount, qris_id, qris_url, qris_created_at, order_date
                 FROM orders
                 WHERE is_paid = 0
                   AND qris_id IS NOT NULL
                   AND qris_id != ''
                   AND (payment_method LIKE '%QRIS%' OR payment_method LIKE '%qris%')",
            )
            .map_err(|e| e.to_string())?;
        let rows = stmt
            .query_map([], |r| {
                Ok((
                    r.get::<_, i64>(0)?,
                    r.get::<_, Option<String>>(1)?.unwrap_or_default(),
                    r.get::<_, Option<i64>>(2)?.unwrap_or(0),
                    r.get::<_, Option<String>>(3)?.unwrap_or_default(),
                    r.get::<_, Option<String>>(4)?.unwrap_or_default(),
                    r.get::<_, Option<String>>(5)?,
                    r.get::<_, Option<String>>(6)?.unwrap_or_default(),
                ))
            })
            .map_err(|e| e.to_string())?;

        let now = Local::now().naive_local();
        let mut pending_list = Vec::new();
        for row in rows.flatten() {
            let (id, raw_name, total_amount, qris_id, qris_url, qris_created_at, order_date) = row;
            let created_str = qris_created_at
                .filter(|s| !s.trim().is_empty())
                .unwrap_or(order_date);
            let created_dt = parse_qris_datetime(&created_str).unwrap_or(now);
            let elapsed_hours = ((now - created_dt).num_seconds() as f64) / 3600.0;
            if elapsed_hours <= 24.0 {
                pending_list.push(json!({
                    "id": id,
                    "customer_name": database::decrypt_val(&raw_name),
                    "total_amount": total_amount,
                    "qris_id": qris_id,
                    "qris_url": qris_url,
                    "qris_created_at": created_str,
                    "remaining_hours": (24.0 - elapsed_hours).max(0.0),
                }));
            }
        }

        Ok(json!({
            "success": true,
            "count": pending_list.len(),
            "pending_orders": pending_list,
        }))
    })
    .await;

    match res {
        Ok(val) => HttpResponse::json_value(200, &val),
        Err(err) => HttpResponse::json_value(500, &json!({ "success": false, "error": err })),
    }
}

async fn handle_expenses_create(req: &HttpRequest) -> HttpResponse {
    let data = req.json_body().unwrap_or_else(|| json!({}));
    let name = data
        .get("name")
        .and_then(Value::as_str)
        .unwrap_or("")
        .to_string();
    let amount = data.get("amount").and_then(json_as_i64).unwrap_or(0);
    let date_str = data
        .get("date")
        .and_then(Value::as_str)
        .map(str::to_string);
    let client_expense_id = data
        .get("client_expense_id")
        .and_then(Value::as_str)
        .map(str::to_string);

    match run_blocking(move || {
        database::create_expense_with_idempotency(
            &name,
            amount,
            date_str.as_deref(),
            client_expense_id.as_deref(),
        )
    })
    .await
    {
        Ok(exp) => HttpResponse::json_value(200, &json!({ "success": true, "expense": exp })),
        Err(err) => HttpResponse::json_value(400, &json!({ "success": false, "error": err })),
    }
}

async fn handle_expenses_list(req: &HttpRequest) -> HttpResponse {
    let date_str = req.query_param("date").map(str::to_string);
    let start_date = req.query_param("start_date").map(str::to_string);
    let end_date = req.query_param("end_date").map(str::to_string);

    let expenses = run_blocking(move || {
        database::get_expenses_by_date(
            date_str.as_deref(),
            start_date.as_deref(),
            end_date.as_deref(),
        )
    })
    .await;
    HttpResponse::json_value(200, &json!({ "success": true, "expenses": expenses }))
}

async fn handle_ledger_summary(req: &HttpRequest) -> HttpResponse {
    let mut start_date = req.query_param("start_date").map(str::to_string);
    let end_date = req.query_param("end_date").map(str::to_string);
    if start_date.is_none() {
        start_date = req.query_param("date").map(str::to_string);
    }

    let summary = run_blocking(move || {
        database::get_ledger_summary(start_date.as_deref(), end_date.as_deref())
    })
    .await;
    HttpResponse::json_value(200, &json!({ "success": true, "summary": summary }))
}

// ============================================================================
// Debug & Diagnostics Endpoints
// ============================================================================

async fn handle_debug_logs() -> HttpResponse {
    let logs = debug_manager::get_all_buffered_logs();
    HttpResponse::json_value(
        200,
        &json!({ "success": true, "count": logs.len(), "logs": logs }),
    )
}

async fn handle_debug_clear() -> HttpResponse {
    debug_manager::clear_buffered_logs();
    HttpResponse::json_value(200, &json!({ "success": true, "message": "Logs cleared" }))
}

async fn handle_debug_run_diagnostics() -> HttpResponse {
    tokio::spawn(async {
        run_full_diagnostics().await;
    });
    HttpResponse::json_value(
        200,
        &json!({
            "success": true,
            "message": "Diagnostics audit initiated in background"
        }),
    )
}

async fn run_full_diagnostics() {
    debug_manager::log_stdout("============================================================");
    debug_manager::log_stdout("[DIAGNOSTICS] Starting Comprehensive Hardware & System Audit");
    debug_manager::log_stdout(&format!(
        "[DIAGNOSTICS] Time: {}",
        Local::now().format("%Y-%m-%d %H:%M:%S")
    ));
    debug_manager::log_stdout("============================================================");

    let local_ip = detect_local_ip();
    debug_manager::log_stdout(&format!("[DIAG-NET] Local Host IPv4: {local_ip}"));

    debug_manager::log_stdout("[DIAG-TUYA] Scanning local LAN subnet for Tuya port 6668...");
    if let Err(err) = tuya_manager::scan_and_update_local_ips().await {
        debug_manager::log_stdout(&format!("[DIAG-TUYA] Scan error: {err}"));
    }
    let cz_devs = tuya_manager::get_cz_devices();
    debug_manager::log_stdout(&format!(
        "[DIAG-TUYA] Configured Bardi Plugs in devices.json: {}",
        cz_devs.len()
    ));
    for d in cz_devs {
        let stat = tuya_manager::get_dryer_status(&d.name).await;
        debug_manager::log_stdout(&format!(
            "[DIAG-TUYA] -> {}: Online={}, Relay={}, Mode={}, Volts={}V",
            d.name,
            stat.online,
            if stat.switch { "ON" } else { "OFF" },
            stat.mode,
            stat.voltage
        ));
    }

    let cfg = lg_manager::load_lg_config();
    let has_pat = cfg
        .get("pat_token")
        .and_then(Value::as_str)
        .map(|s| !s.trim().is_empty())
        .unwrap_or(false);
    debug_manager::log_stdout(&format!("[DIAG-LG] PAT Token configured: {has_pat}"));
    let lg_devs = lg_manager::get_discovered_devices();
    debug_manager::log_stdout(&format!("[DIAG-LG] Discovered LG Machines: {lg_devs:?}"));
    for m in lg_devs {
        let st = sse_manager::get_latest_state(&m).unwrap_or_else(|| "No State".to_string());
        debug_manager::log_stdout(&format!("[DIAG-LG] -> {m}: {st}"));
    }

    let (m_count, t_count) = run_blocking(|| {
        (
            database::get_all_machines().len(),
            database::get_all_active_timers().len(),
        )
    })
    .await;
    debug_manager::log_stdout(&format!("[DIAG-DB] Registered database machines: {m_count}"));
    debug_manager::log_stdout(&format!("[DIAG-DB] Active timer records: {t_count}"));
    debug_manager::log_stdout("============================================================");
    debug_manager::log_stdout("[DIAGNOSTICS] Hardware & System Audit Complete");
    debug_manager::log_stdout("============================================================");
}

#[cfg(test)]
mod tests {
    use super::*;

    #[allow(clippy::needless_borrow)]
    fn acquire_sse_test_lock() -> std::sync::MutexGuard<'static, ()> {
        sse_manager::SSE_TEST_LOCK
            .lock()
            .unwrap_or_else(|e| e.into_inner())
    }

    fn open_mem_db() -> Connection {
        let conn = Connection::open_in_memory().unwrap();
        database::configure_connection(&conn).unwrap();
        database::init_db_on(&conn).unwrap();
        conn
    }

    #[test]
    fn http_request_parser_handles_query_percent_decoding_and_body() {
        let raw_get = b"GET /api/wa/chatbot/status-cucian?phone=0812%2D345%20678&service_type=gosok&q=hello+world HTTP/1.1\r\nHost: 127.0.0.1:5001\r\nAuthorization: Bearer tok123\r\n\r\n";
        let req = parse_http_request_bytes(raw_get, "127.0.0.1").unwrap();
        assert_eq!(req.method, "GET");
        assert_eq!(req.path, "/api/wa/chatbot/status-cucian");
        assert_eq!(req.query_param("phone"), Some("0812-345 678"));
        assert_eq!(req.query_param("service_type"), Some("gosok"));
        assert_eq!(req.query_param("q"), Some("hello world"));
        assert_eq!(req.header("authorization"), Some("Bearer tok123"));
        assert!(req.body.is_empty());

        let json_payload = br#"{"entity_id":"Mesin_Cuci_1","duration":40}"#;
        let raw_post = format!(
            "POST /api/machine/start HTTP/1.1\r\nContent-Type: application/json\r\nContent-Length: {}\r\n\r\n{}",
            json_payload.len(),
            std::str::from_utf8(json_payload).unwrap()
        );
        let post_req = parse_http_request_bytes(raw_post.as_bytes(), "192.168.1.5").unwrap();
        assert_eq!(post_req.method, "POST");
        assert_eq!(post_req.path, "/api/machine/start");
        let parsed = post_req.json_body().unwrap();
        assert_eq!(parsed["entity_id"], "Mesin_Cuci_1");
        assert_eq!(parsed["duration"], 40);

        let chunked = b"POST /api/config HTTP/1.1\r\nTransfer-Encoding: chunked\r\n\r\n12\r\n{\"biz_name\":\"Azima\"}\r\n0\r\n\r\n";
        // "{"biz_name":"Azima"}" is 20 bytes = 0x14
        let chunked_valid = b"POST /api/config HTTP/1.1\r\nTransfer-Encoding: chunked\r\n\r\n14\r\n{\"biz_name\":\"Azima\"}\r\n0\r\n\r\n";
        assert!(parse_http_request_bytes(chunked, "127.0.0.1").is_err());
        let chunk_req = parse_http_request_bytes(chunked_valid, "127.0.0.1").unwrap();
        assert_eq!(chunk_req.json_body().unwrap()["biz_name"], "Azima");

        let resp_head = format_http_response_head(200, "application/json", 12);
        assert!(resp_head.contains("Access-Control-Allow-Origin: *"));
        assert!(resp_head.contains("Content-Length: 12"));
    }

    #[test]
    fn chatbot_status_by_order_id_with_active_timer_and_machines_key() {
        let _guard = acquire_sse_test_lock();
        let conn = open_mem_db();

        conn.execute(
            "INSERT INTO machines (name, url, key) VALUES ('Test Order Washer 1', 'Test_Order_Washer_1', 'cuci')",
            [],
        )
        .unwrap();
        let washer_id = conn.last_insert_rowid();

        conn.execute(
            "INSERT INTO transactions (nama, harga, is_unlimited_stock, type, machine_type, created_at)
             VALUES ('Paket Cuci Kering', 20000, 1, 0, 'paket_cuci_kering', '2026-12-09 08:00:00')",
            [],
        )
        .unwrap();
        let item_id = conn.last_insert_rowid();

        let order = database::create_order_with_conn(
            &conn,
            &database::CreateOrderInput {
                customer_name: "Budi".to_string(),
                customer_phone: Some("081234567890".to_string()),
                items: vec![database::OrderItemInput {
                    item_id,
                    quantity: 2.0,
                    note: None,
                }],
                order_date: Some("2026-12-09T09:00:00".to_string()),
                ..Default::default()
            },
        )
        .unwrap();

        conn.execute(
            "INSERT INTO machine_usage_history (order_id, machine_id, machine_name, customer_name, status, started_at)
             VALUES (?1, ?2, 'Test Order Washer 1', 'Budi', 'Success', '2026-12-09T09:05:00.000')",
            params![order.id, washer_id],
        )
        .unwrap();

        database::save_active_timer_with_conn(
            &conn,
            &database::SaveActiveTimerParams {
                entity_id: "Test_Order_Washer_1".to_string(),
                end_time: "2099-12-09 09:45:00".to_string(),
                started_at: Some("2026-12-09 09:05:00".to_string()),
                duration_minutes: 40,
                customer_name: Some("Budi".to_string()),
                customer_phone: Some("081234567890".to_string()),
                last_remain_seconds: Some(1500),
                is_running: true,
                run_state: "Washing".to_string(),
                order_id: Some(order.id),
                ..Default::default()
            },
        );
        sse_manager::set_latest_state(
            "Test_Order_Washer_1",
            "Test_Order_Washer_1|Running|Washing|0:25|-|-|0|Budi",
        );

        let reply = build_chatbot_status_reply_with_conn(
            &conn,
            Some(&format!("#{}", order.id)),
            None,
            "laundry",
        )
        .unwrap();

        assert!(reply.contains("🧺 *STATUS CUCIAN* 🧺"));
        assert!(reply.contains(&format!("Halo Kak *Budi*, berikut status Pesanan *#{}* (Tanggal: *09/12*) Anda:", order.id)));
        assert!(reply.contains("• *Cuci (2x):* Selesai *0* | Aktif *1* | Antrean *1*"));
        assert!(reply.contains("• *Kering (2x):* Selesai *0* | Aktif *0* | Antrean *2*"));
        assert!(reply.contains("🔵 *Test Order Washer 1* (Sedang berjalan (sisa 25 Menit))"));

        let invalid = build_chatbot_status_reply_with_conn(&conn, Some("abc"), None, "laundry").unwrap();
        assert!(invalid.contains("Nomor Nota tidak valid"));

        let missing = build_chatbot_status_reply_with_conn(&conn, Some("99999"), None, "laundry").unwrap();
        assert!(missing.contains("tidak ditemukan di sistem kami"));

        sse_manager::clear_latest_state();
    }

    #[test]
    fn chatbot_status_by_phone_laundry_and_queue_calculation() {
        let _guard = acquire_sse_test_lock();
        let conn = open_mem_db();

        conn.execute(
            "INSERT INTO machines (name, url, key) VALUES ('Test Phone Washer 2', 'Test_Phone_Washer_2', 'cuci')",
            [],
        )
        .unwrap();
        let washer_id = conn.last_insert_rowid();

        conn.execute(
            "INSERT INTO transactions (nama, harga, is_unlimited_stock, type, machine_type, created_at)
             VALUES ('Cuci Express', 10000, 1, 0, 'cuci', '2026-12-09 08:00:00')",
            [],
        )
        .unwrap();
        let wash_item_id = conn.last_insert_rowid();

        // Earlier order (1x cuci in queue)
        let _order1 = database::create_order_with_conn(
            &conn,
            &database::CreateOrderInput {
                customer_name: "Andi".to_string(),
                customer_phone: Some("08111111111".to_string()),
                items: vec![database::OrderItemInput {
                    item_id: wash_item_id,
                    quantity: 1.0,
                    note: None,
                }],
                order_date: Some("2026-12-09T08:10:00".to_string()),
                ..Default::default()
            },
        )
        .unwrap();

        // Target customer order (2x cuci: 1 active, 1 queued after Andi's queued wash)
        let order2 = database::create_order_with_conn(
            &conn,
            &database::CreateOrderInput {
                customer_name: "Sari".to_string(),
                customer_phone: Some("081298765432".to_string()),
                items: vec![database::OrderItemInput {
                    item_id: wash_item_id,
                    quantity: 2.0,
                    note: None,
                }],
                order_date: Some("2026-12-09T08:20:00".to_string()),
                ..Default::default()
            },
        )
        .unwrap();

        conn.execute(
            "INSERT INTO machine_usage_history (order_id, machine_id, machine_name, customer_name, status, started_at)
             VALUES (?1, ?2, 'Test Phone Washer 2', 'Sari', 'Success', '2026-12-09T08:25:00.000')",
            params![order2.id, washer_id],
        )
        .unwrap();

        database::save_active_timer_with_conn(
            &conn,
            &database::SaveActiveTimerParams {
                entity_id: "Test_Phone_Washer_2".to_string(),
                end_time: "2099-12-09 09:05:00".to_string(),
                started_at: Some("2026-12-09 08:25:00".to_string()),
                duration_minutes: 40,
                customer_name: Some("Sari".to_string()),
                customer_phone: Some("081298765432".to_string()),
                last_remain_seconds: Some(1200),
                is_running: true,
                run_state: "Rinsing".to_string(),
                order_id: Some(order2.id),
                ..Default::default()
            },
        );
        sse_manager::set_latest_state(
            "Test_Phone_Washer_2",
            "Test_Phone_Washer_2|Running|Rinsing|0:15|-|-|0|Sari",
        );

        let reply = build_chatbot_status_reply_with_conn(
            &conn,
            None,
            Some("+62 812-9876-5432"),
            "laundry",
        )
        .unwrap();

        assert!(reply.contains("🧺 *STATUS CUCIAN* 🧺"));
        assert!(reply.contains("Halo Kak *Sari*, berikut status cucianmu saat ini:"));
        assert!(reply.contains("*📋 DAFTAR NOTA AKTIF:*"));
        assert!(reply.contains(&format!("🔸 *Nota #{}* - _(09/12)_", order2.id)));
        assert!(reply.contains("*Cuci 1:* Sedang berjalan (Test Phone Washer 2) - sisa 15 Menit 🔵"));
        assert!(reply.contains("*Cuci 2:* _Masih dalam antrean ke #2_ ⏳"));

        sse_manager::clear_latest_state();
    }

    #[test]
    fn chatbot_status_by_phone_gosok_service_type() {
        let _guard = acquire_sse_test_lock();
        let conn = open_mem_db();

        conn.execute(
            "INSERT INTO transactions (nama, harga, is_unlimited_stock, type, machine_type, created_at)
             VALUES ('Setrika Kiloan', 7000, 1, 2, 'gosok', '2026-12-09 08:00:00')",
            [],
        )
        .unwrap();
        let iron_id = conn.last_insert_rowid();

        let order = database::create_order_with_conn(
            &conn,
            &database::CreateOrderInput {
                customer_name: "Rina".to_string(),
                customer_phone: Some("085611223344".to_string()),
                items: vec![database::OrderItemInput {
                    item_id: iron_id,
                    quantity: 3.0,
                    note: None,
                }],
                order_date: Some("2026-12-09T10:00:00".to_string()),
                ..Default::default()
            },
        )
        .unwrap();

        conn.execute(
            "UPDATE orders SET status = 'processing' WHERE id = ?1",
            params![order.id],
        )
        .unwrap();

        let reply = build_chatbot_status_reply_with_conn(&conn, None, Some("085611223344"), "gosok")
            .unwrap();

        assert!(reply.contains("💨 *STATUS SETRIKA* 💨"));
        assert!(reply.contains("Halo Kak *Rina*, berikut status setrikamu saat ini:"));
        assert!(reply.contains("*📋 DAFTAR NOTA AKTIF SETRIKA:*"));
        assert!(reply.contains("Sedang Disetrika 💨"));
        assert!(reply.contains("• *Setrika:* Sedang disetrika 💨"));

        let empty_reply =
            build_chatbot_status_reply_with_conn(&conn, None, Some("085699999999"), "gosok").unwrap();
        assert!(empty_reply.contains("pesanan setrika aktif"));
    }

    #[test]
    fn chatbot_remain_time_formatting_parity() {
        assert_eq!(
            format_chatbot_remain_time("Washing", "1:05", &["M", "Running", "Washing", "1:05"]),
            "sisa 65 Menit"
        );
        assert_eq!(
            format_chatbot_remain_time("45 Menit", "32:10", &["M", "Ready", "45 Menit", "32:10"]),
            "sisa 32 Menit"
        );
        assert_eq!(
            format_chatbot_remain_time(
                "Washing",
                "--:--",
                &["M", "Running", "Washing", "--:--", "-", "-", "0", "18:45"]
            ),
            "sisa 18 Menit"
        );
        assert_eq!(
            format_chatbot_remain_time("Idle", "--:--", &["M", "OFFLINE", "Idle", "--:--"]),
            "sisa waktu terputus / offline ⚠️"
        );
        assert_eq!(
            format_chatbot_remain_time("Idle", "--:--", &["M", "Ready", "Idle", "--:--"]),
            "sisa waktu tidak diketahui ⏳"
        );
    }

    #[test]
    fn http_cors_and_sse_stream_loopback_roundtrip() {
        let _guard = acquire_sse_test_lock();
        sse_manager::clear_latest_state();
        sse_manager::set_latest_state(
            "Test_SSE_Washer_1",
            "Test_SSE_Washer_1|Running|Washing|0:20|-|-|0|Budi",
        );

        let rt = tokio::runtime::Builder::new_current_thread()
            .enable_all()
            .build()
            .unwrap();

        rt.block_on(async {
            let listener = TcpListener::bind("127.0.0.1:0").await.unwrap();
            let addr = listener.local_addr().unwrap();
            let (stop_tx, stop_rx) = watch::channel(false);

            let srv_task = tokio::spawn(async move {
                for _ in 0..2 {
                    let (stream, peer) = listener.accept().await.unwrap();
                    let rx = stop_rx.clone();
                    tokio::spawn(async move {
                        handle_client(stream, peer.ip().to_string(), false, rx).await;
                    });
                }
            });

            // 1. OPTIONS CORS preflight + GET / (403 on dashboard port)
            let mut client = TcpStream::connect(addr).await.unwrap();
            client
                .write_all(b"GET / HTTP/1.1\r\nHost: 127.0.0.1\r\n\r\n")
                .await
                .unwrap();
            let mut resp_buf = Vec::new();
            client.read_to_end(&mut resp_buf).await.unwrap();
            let resp_text = String::from_utf8_lossy(&resp_buf);
            assert!(resp_text.starts_with("HTTP/1.1 403 Forbidden\r\n"));
            assert!(resp_text.contains("Access-Control-Allow-Origin: *\r\n"));
            assert!(resp_text.contains("Web interface is disabled"));

            // 2. GET /events SSE initial snapshot + live broadcast event
            let mut sse_client = TcpStream::connect(addr).await.unwrap();
            sse_client
                .write_all(b"GET /events HTTP/1.1\r\nHost: 127.0.0.1\r\n\r\n")
                .await
                .unwrap();

            let mut sse_buf = Vec::new();
            let mut tmp = [0u8; 1024];
            let deadline = tokio::time::Instant::now() + Duration::from_secs(2);
            while tokio::time::Instant::now() < deadline {
                if let Ok(Ok(n)) =
                    tokio::time::timeout(Duration::from_millis(200), sse_client.read(&mut tmp)).await
                {
                    if n == 0 {
                        break;
                    }
                    sse_buf.extend_from_slice(&tmp[..n]);
                    let s = String::from_utf8_lossy(&sse_buf);
                    if s.contains("data: Test_SSE_Washer_1|Running|Washing|0:20|-|-|0|Budi\n\n") {
                        break;
                    }
                }
            }
            let initial_text = String::from_utf8_lossy(&sse_buf);
            assert!(initial_text.contains("Content-Type: text/event-stream; charset=utf-8"));
            assert!(initial_text.contains("Cache-Control: no-cache"));
            assert!(initial_text.contains("data: Test_SSE_Washer_1|Running|Washing|0:20|-|-|0|Budi\n\n"));

            sse_manager::broadcast("Test_SSE_Washer_1|Ready|Completed|0:00|-|-|1|Budi");
            let mut live_buf = Vec::new();
            let deadline2 = tokio::time::Instant::now() + Duration::from_secs(2);
            while tokio::time::Instant::now() < deadline2 {
                if let Ok(Ok(n)) =
                    tokio::time::timeout(Duration::from_millis(200), sse_client.read(&mut tmp)).await
                {
                    if n == 0 {
                        break;
                    }
                    live_buf.extend_from_slice(&tmp[..n]);
                    if String::from_utf8_lossy(&live_buf).contains("Completed|0:00") {
                        break;
                    }
                }
            }
            assert!(String::from_utf8_lossy(&live_buf)
                .contains("data: Test_SSE_Washer_1|Ready|Completed|0:00|-|-|1|Budi\n\n"));

            let _ = stop_tx.send(true);
            let _ = srv_task.await;
        });

        sse_manager::clear_latest_state();
    }

    #[test]
    fn query_order_items_and_total_before_handle_real_and_text_quantities() {
        let conn = open_mem_db();
        conn.execute(
            "INSERT INTO transactions (nama, harga, is_unlimited_stock, type, machine_type, created_at)
             VALUES ('Cuci Satuan', 10000, 1, 0, 'cuci', '2026-12-09 08:00:00')",
            [],
        )
        .unwrap();
        let item_id = conn.last_insert_rowid();

        conn.execute(
            "INSERT INTO orders (customer_name, customer_phone, order_date, total_amount, status, user_id)
             VALUES ('Tono', '0811223344', '2026-12-09T08:00:00', 30000, 'Pending', 1)",
            [],
        )
        .unwrap();
        let order1 = conn.last_insert_rowid();
        conn.execute(
            "INSERT INTO order_items (order_id, item_id, item_name, quantity, price)
             VALUES (?1, ?2, 'Cuci Satuan', 1.5, 10000)",
            params![order1, item_id],
        )
        .unwrap();
        conn.execute(
            "INSERT INTO order_items (order_id, item_id, item_name, quantity, price)
             VALUES (?1, ?2, 'Cuci Satuan', '2', 10000)",
            params![order1, item_id],
        )
        .unwrap();

        let items = query_order_items(&conn, order1).unwrap();
        assert_eq!(items.len(), 2);
        assert_eq!(items[0].quantity, 2);
        assert_eq!(items[1].quantity, 2);

        conn.execute(
            "INSERT INTO orders (customer_name, customer_phone, order_date, total_amount, status, user_id)
             VALUES ('Lia', '0811556677', '2026-12-09T09:00:00', 10000, 'Pending', 1)",
            [],
        )
        .unwrap();
        let order2 = conn.last_insert_rowid();
        let washes_before = get_total_washes_ordered_before(&conn, order2, MachineKind::Cuci).unwrap();
        assert_eq!(washes_before, 4);
    }

    #[test]
    fn wa_send_empty_json_object_returns_400_no_json_body() {
        let rt = tokio::runtime::Builder::new_current_thread()
            .enable_all()
            .build()
            .unwrap();
        rt.block_on(async {
            let empty_req = parse_http_request_bytes(
                b"POST /api/wa/send HTTP/1.1\r\nContent-Type: application/json\r\nContent-Length: 2\r\n\r\n{}",
                "127.0.0.1",
            )
            .unwrap();
            let resp = handle_wa_send(&empty_req).await;
            assert_eq!(resp.status, 400);
            let val: Value = serde_json::from_slice(&resp.body).unwrap();
            assert_eq!(val["error"], "No JSON body");

            let empty_custom_req = parse_http_request_bytes(
                b"POST /api/wa/send-custom HTTP/1.1\r\nContent-Type: application/json\r\nContent-Length: 2\r\n\r\n{}",
                "127.0.0.1",
            )
            .unwrap();
            let resp_custom = handle_wa_send_custom(&empty_custom_req).await;
            assert_eq!(resp_custom.status, 400);
            let val_custom: Value = serde_json::from_slice(&resp_custom.body).unwrap();
            assert_eq!(val_custom["error"], "No JSON body");
        });
    }

    #[test]
    fn coupons_transfer_verifies_admin_password_401_before_param_validation_400() {
        let conn = open_mem_db();
        database::create_initial_admin_with_conn(&conn, "admin", "secret123").unwrap();

        // Wrong password + missing from/to/amount -> MUST return 401, not 400
        let (code_wrong_pw, body_wrong_pw) = execute_coupons_transfer_with_conn(
            &conn,
            &json!({ "password": "wrong-password" }),
            "127.0.0.1",
        );
        assert_eq!(code_wrong_pw, 401);
        assert_eq!(body_wrong_pw["success"], false);

        // Correct password + missing from/to/amount -> MUST return 400
        let (code_bad_params, body_bad_params) = execute_coupons_transfer_with_conn(
            &conn,
            &json!({ "password": "secret123" }),
            "127.0.0.1",
        );
        assert_eq!(code_bad_params, 400);
        assert_eq!(body_bad_params["success"], false);
    }

    #[test]
    fn discover_filters_separate_washers_and_dryers() {
        let lg = vec![
            lg_manager::PatDeviceInfo {
                id: "w1".into(),
                name: "Mesin Cuci 1".into(),
                device_type: "DEVICE_WASHER".into(),
            },
            lg_manager::PatDeviceInfo {
                id: "d1".into(),
                name: "Pengering ThinQ 1".into(),
                device_type: "DEVICE_DRYER".into(),
            },
        ];
        let tuya = vec![tuya_manager::TuyaDeviceRecord {
            id: "cz1".into(),
            name: "Bardi Dryer 1".into(),
            local_key: "0123456789abcdef".into(),
            category: "cz".into(),
            ip: String::new(),
            local_ip: String::new(),
            version: "3.4".into(),
            switch_code: "switch_1".into(),
            online: true,
        }];

        assert_eq!(filter_washer_discover_names(&lg), vec!["Mesin Cuci 1"]);
        assert_eq!(
            filter_dryer_discover_names(&lg, &tuya),
            vec!["Pengering ThinQ 1", "Bardi Dryer 1"]
        );
    }

    #[test]
    fn config_post_and_get_align_chatbot_prices_and_price_list() {
        let mut cfg = Map::new();
        apply_config_post_fields(
            &mut cfg,
            &json!({ "chatbot_prices": "Cuci Kering Rp 7.500/kg" }),
        );
        assert_eq!(cfg["chatbot_price_list"], "Cuci Kering Rp 7.500/kg");

        let payload = build_config_get_payload(&Value::Object(cfg));
        assert_eq!(payload["chatbot_price_list"], "Cuci Kering Rp 7.500/kg");
        assert_eq!(payload["chatbot_prices"], "Cuci Kering Rp 7.500/kg");
        assert_eq!(payload["chatbot_enabled"], cfg!(not(feature = "native-wa")));
        assert_eq!(payload["wa_master_enabled"], true);
        assert_eq!(payload["wa_machine_notifications_enabled"], true);
    }

    #[cfg(feature = "native-wa")]
    #[tokio::test]
    async fn wa_compat_qr_serves_html_for_browser_and_qr_page() {
        let html_req = parse_http_request_bytes(
            b"GET /qr HTTP/1.1\r\nHost: 127.0.0.1:3000\r\nAccept: text/html,application/xhtml+xml\r\n\r\n",
            "127.0.0.1",
        )
        .unwrap();
        let html_resp = route_wa_compat_request(&html_req).await;
        assert_eq!(html_resp.status, 200);
        assert!(html_resp.content_type.contains("text/html"));
        let html_body = String::from_utf8(html_resp.body).unwrap();
        assert!(html_body.contains("URL Lokal QR"));
        assert!(html_body.contains("format=json&_="));

        let json_req = parse_http_request_bytes(
            b"GET /qr?format=json&_=12345 HTTP/1.1\r\nHost: 127.0.0.1:3000\r\nAccept: text/html,application/json\r\n\r\n",
            "127.0.0.1",
        )
        .unwrap();
        let json_resp = route_wa_compat_request(&json_req).await;
        assert!(json_resp.content_type.contains("application/json"));

        let page_req = parse_http_request_bytes(
            b"GET /qr-page HTTP/1.1\r\nHost: 127.0.0.1:3000\r\n\r\n",
            "127.0.0.1",
        )
        .unwrap();
        let page_resp = route_wa_compat_request(&page_req).await;
        assert_eq!(page_resp.status, 200);
        assert!(page_resp.content_type.contains("text/html"));
    }

    #[test]
    fn tuya_telemetry_merge_populates_power_voltage_and_lan_mode() {
        let mut map = Map::new();
        let stat = tuya_manager::TuyaDryerStatus {
            success: true,
            online: true,
            switch: true,
            countdown: 1200,
            power: 1850.5,
            voltage: 221.3,
            mode: "local_lan".to_string(),
            error: None,
        };
        merge_tuya_telemetry_fields(&mut map, &stat);
        assert_eq!(map["power"], 1850.5);
        assert_eq!(map["power_watts"], 1850.5);
        assert_eq!(map["cur_voltage"], 221.3);
        assert_eq!(map["connection_mode"], "LAN");
        assert_eq!(map["is_lan"], true);
        assert_eq!(map["relay_on"], true);
        assert_eq!(map["is_online"], true);
    }

    #[cfg(not(feature = "native-wa"))]
    #[tokio::test]
    async fn node_wa_service_http_bridge_proxies_all_wa_endpoints() {
        let listener = TcpListener::bind("127.0.0.1:0").await.unwrap();
        let addr = listener.local_addr().unwrap();

        let mock_task = tokio::spawn(async move {
            // Serve 6 mock Node wa_service requests in sequence
            for _ in 0..6 {
                let (mut sock, _) = listener.accept().await.unwrap();
                tokio::spawn(async move {
                    let req = read_http_request(&mut sock, "127.0.0.1".to_string())
                        .await
                        .unwrap()
                        .unwrap();
                    let resp = match (req.method.as_str(), req.path.as_str()) {
                        ("GET", "/status") => HttpResponse::json_value(
                            200,
                            &json!({ "connected": true, "phone": "+6281234567890", "pushname": "KasirWin10" }),
                        ),
                        ("GET", "/open-gui") => HttpResponse::json_value(
                            200,
                            &json!({ "success": true, "message": "Membuka jendela WhatsApp Web..." }),
                        ),
                        ("GET", "/qr") => HttpResponse::json_value(
                            200,
                            &json!({ "connected": false, "qr": "data:image/png;base64,AAA", "message": "Scan QR" }),
                        ),
                        ("GET", "/test-poll") => HttpResponse::json_value(
                            200,
                            &json!({ "success": true, "message": "Poll sent" }),
                        ),
                        ("GET", "/test-poll-result") => HttpResponse::json_value(
                            200,
                            &json!({ "sender": "628123", "selected": ["Cek Status"], "timestamp": "12:00" }),
                        ),
                        ("POST", "/send") => HttpResponse::json_value(
                            200,
                            &json!({ "success": true, "skipped": true, "message": "wa_master_enabled=false" }),
                        ),
                        _ => HttpResponse::json_value(404, &json!({ "error": "unexpected" })),
                    };
                    let _ = write_http_response(&mut sock, &resp).await;
                });
            }
        });

        let root = std::env::temp_dir().join(format!("sl_node_wa_mock_{}", uuid::Uuid::new_v4()));
        std::fs::create_dir_all(&root).unwrap();
        let prev_appdata = std::env::var_os("APPDATA");
        std::env::set_var("APPDATA", &root);

        let cfg_dir = root.join("SmartLaundry");
        std::fs::create_dir_all(&cfg_dir).unwrap();
        let mock_url = format!("http://127.0.0.1:{}", addr.port());
        config::save_config_to(
            &cfg_dir.join("config.json"),
            &json!({ "wa_service_url": mock_url, "wa_master_enabled": true }),
        );
        wa_bridge::load_wa_config();

        assert!(!wa_bridge::is_native_wa_url(&mock_url));
        assert!(!wa_bridge::is_native_wa_url("http://localhost:3000"));

        let st = handle_wa_status().await;
        assert_eq!(st.status, 200);
        let st_json: Value = serde_json::from_slice(&st.body).unwrap();
        assert_eq!(st_json["connected"], true);
        assert_eq!(st_json["pushname"], "KasirWin10");

        let gui = handle_wa_open_gui().await;
        assert_eq!(gui.status, 200);
        let gui_json: Value = serde_json::from_slice(&gui.body).unwrap();
        assert_eq!(gui_json["success"], true);
        assert!(gui_json["message"].as_str().unwrap().contains("WhatsApp Web"));

        let qr = handle_wa_qr().await;
        assert_eq!(qr.status, 200);
        let qr_json: Value = serde_json::from_slice(&qr.body).unwrap();
        assert_eq!(qr_json["qr"], "data:image/png;base64,AAA");

        let poll_req = parse_http_request_bytes(
            b"GET /api/wa/test-poll?phone=081234567890 HTTP/1.1\r\nHost: 127.0.0.1\r\n\r\n",
            "127.0.0.1",
        )
        .unwrap();
        let poll_resp = handle_wa_test_poll(&poll_req).await;
        assert_eq!(poll_resp.status, 200);

        let vote_resp = handle_wa_test_poll_result().await;
        assert_eq!(vote_resp.status, 200);
        let vote_json: Value = serde_json::from_slice(&vote_resp.body).unwrap();
        assert_eq!(vote_json["sender"], "628123");

        let send_res = wa_bridge::send_wa_message("081234567890", "Halo", false).await;
        assert!(send_res.success);
        assert!(send_res.skipped);

        if let Some(v) = prev_appdata {
            std::env::set_var("APPDATA", v);
        } else {
            std::env::remove_var("APPDATA");
        }
        config::load_config();
        wa_bridge::load_wa_config();
        let _ = std::fs::remove_dir_all(&root);
        let _ = mock_task.await;
    }

    #[tokio::test]
    async fn printer_raw_usb_endpoint_validates_payload_and_reports_missing_printer() {
        let req_empty = parse_http_request_bytes(
            b"POST /api/printer/raw-usb HTTP/1.1\r\nHost: 127.0.0.1\r\nContent-Type: application/json\r\nContent-Length: 2\r\n\r\n{}",
            "127.0.0.1",
        )
        .unwrap();
        let resp_empty = handle_printer_raw_usb(&req_empty).await;
        assert_eq!(resp_empty.status, 400);

        let bad_b64_body = r#"{"printer_name":"EPSON TM-U220","data_base64":"!!!invalid!!!"}"#;
        let raw_bad = format!(
            "POST /api/printer/raw-usb HTTP/1.1\r\nHost: 127.0.0.1\r\nContent-Type: application/json\r\nContent-Length: {}\r\n\r\n{}",
            bad_b64_body.len(),
            bad_b64_body
        );
        let req_bad = parse_http_request_bytes(raw_bad.as_bytes(), "127.0.0.1").unwrap();
        let resp_bad = handle_printer_raw_usb(&req_bad).await;
        assert_eq!(resp_bad.status, 400);

        let missing_body =
            r#"{"printer_name":"__NON_EXISTENT_TEST_PRINTER_999__","doc_name":"UnitTest","data_base64":"G0A="}"#;
        let raw_missing = format!(
            "POST /api/printer/raw-usb HTTP/1.1\r\nHost: 127.0.0.1\r\nContent-Type: application/json\r\nContent-Length: {}\r\n\r\n{}",
            missing_body.len(),
            missing_body
        );
        let req_missing = parse_http_request_bytes(raw_missing.as_bytes(), "127.0.0.1").unwrap();
        let resp_missing = handle_printer_raw_usb(&req_missing).await;
        assert_eq!(resp_missing.status, 500);
        let missing_json: Value = serde_json::from_slice(&resp_missing.body).unwrap();
        assert_eq!(missing_json["success"], false);
        assert!(missing_json["error"]
            .as_str()
            .unwrap_or("")
            .contains("Gagal membuka printer"));
    }

    #[tokio::test]
    async fn stop_machine_only_if_booking_rejects_running_washer_with_409() {
        let root = std::env::temp_dir().join(format!("smartlaundry_stop_guard_{}", uuid::Uuid::new_v4()));
        let app_dir = root.join("SmartLaundry");
        std::fs::create_dir_all(&app_dir).unwrap();
        let prev_appdata = std::env::var_os("APPDATA");
        std::env::set_var("APPDATA", &root);
        config::load_config();
        let _ = database::init_db();

        let eid = "Mesin_Cuci_1";
        machine_manager::stop_machine_monitoring(eid, "test_reset");
        let (_, code) = machine_manager::start_machine_monitoring(
            eid,
            Some("BudiTest"),
            Some("081234567890"),
            "customer",
            300,
            Some(9991),
        );
        assert_eq!(code, 200);

        // Simulate washer physically starting (Washing 0:35) while cancel-booking dialog was open
        machine_manager::on_thinq_state_change(eid, "Washing", "0:35", false);
        assert!(machine_manager::has_saw_running(eid));

        let body = format!(r#"{{"entity_id":"{eid}","source":"admin","only_if_booking":true}}"#);
        let raw = format!(
            "POST /api/machine/stop HTTP/1.1\r\nHost: 127.0.0.1\r\nContent-Type: application/json\r\nContent-Length: {}\r\n\r\n{}",
            body.len(),
            body
        );
        let req = parse_http_request_bytes(raw.as_bytes(), "127.0.0.1").unwrap();
        let resp = handle_machine_stop(&req).await;
        assert_eq!(
            resp.status, 409,
            "only_if_booking=true MUST reject cancel when washer already physically started"
        );
        let resp_json: Value = serde_json::from_slice(&resp.body).unwrap();
        assert_eq!(resp_json["already_running"], true);
        assert!(machine_manager::get_customer_info(eid).is_some());

        // Explicit force stop (only_if_booking omitted/false) still succeeds cleanly
        let force_body = format!(r#"{{"entity_id":"{eid}","source":"admin"}}"#);
        let raw_force = format!(
            "POST /api/machine/stop HTTP/1.1\r\nHost: 127.0.0.1\r\nContent-Type: application/json\r\nContent-Length: {}\r\n\r\n{}",
            force_body.len(),
            force_body
        );
        let req_force = parse_http_request_bytes(raw_force.as_bytes(), "127.0.0.1").unwrap();
        let resp_force = handle_machine_stop(&req_force).await;
        assert_eq!(resp_force.status, 200);

        if let Some(v) = prev_appdata {
            std::env::set_var("APPDATA", v);
        } else {
            std::env::remove_var("APPDATA");
        }
        config::load_config();
        let _ = std::fs::remove_dir_all(&root);
    }

    #[test]
    fn merge_tuya_settings_preserves_existing_credentials_and_sg_endpoint_on_partial_save() {
        let existing = tuya_manager::TuyaCredentials {
            access_id: "id_sg_123".into(),
            access_secret: "sec_sg_456".into(),
            app_uid: "sg_uid_789".into(),
            endpoint: "https://openapi-sg.iotbing.com".into(),
        };

        // Saving ONLY dryer duration/always_on MUST NOT wipe credentials or reset endpoint to US!
        let partial = json!({
            "dryer_duration_minutes": 50,
            "dryer_always_on": false
        });
        let (merged, changed) = merge_tuya_settings_credentials(&existing, &partial);
        assert!(!changed);
        assert_eq!(merged, existing);

        // Sending empty strings must also preserve existing values
        let empty_fields = json!({
            "access_id": "   ",
            "access_secret": "",
            "app_uid": "",
            "endpoint": "",
            "dryer_duration_minutes": 45
        });
        let (merged2, changed2) = merge_tuya_settings_credentials(&existing, &empty_fields);
        assert!(!changed2);
        assert_eq!(merged2, existing);

        // Explicit new endpoint updates cleanly
        let update_ep = json!({
            "endpoint": "https://openapi.tuyaeu.com"
        });
        let (merged3, changed3) = merge_tuya_settings_credentials(&existing, &update_ep);
        assert!(changed3);
        assert_eq!(merged3.access_id, "id_sg_123");
        assert_eq!(merged3.endpoint, "https://openapi.tuyaeu.com");
    }

    #[test]
    fn explicit_manual_classification_distinguishes_legacy_upgraded_dryers() {
        // Legacy upgraded dryer rows (ALTER TABLE DEFAULT 'manual', url='Pengering_1', ext=None)
        // must NOT be classified as explicit manual so live Tuya telemetry & controls work.
        assert!(!tuya_manager::is_explicit_manual_machine(
            "manual",
            "Pengering_1",
            None
        ));
        assert!(!tuya_manager::is_explicit_manual_machine(
            "tuya",
            "-",
            Some("plug-1")
        ));
        assert!(!tuya_manager::is_explicit_manual_machine(
            "lg_thinq",
            "-",
            None
        ));
        // Explicit manual rows (url='-' or empty, no provider='tuya'/'lg_thinq', no external_id)
        assert!(tuya_manager::is_explicit_manual_machine("manual", "-", None));
        assert!(tuya_manager::is_explicit_manual_machine("manual", "", None));
        assert!(tuya_manager::is_explicit_manual_machine("manual", " - ", Some("")));
    }
}
