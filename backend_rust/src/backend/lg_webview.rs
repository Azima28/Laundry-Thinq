//! LG ThinQ OAuth login webview/browser helper (headless Rust backend edition).

use super::debug_manager;
use std::sync::atomic::{AtomicBool, Ordering};

static WEBVIEW_DIALOG_ACTIVE: AtomicBool = AtomicBool::new(false);

struct ActiveDialogGuard;

impl Drop for ActiveDialogGuard {
    fn drop(&mut self) {
        WEBVIEW_DIALOG_ACTIVE.store(false, Ordering::SeqCst);
    }
}

/// Window title matching legacy `lg_webview.py`.
pub const WEBVIEW_TITLE: &str = "Login LG ThinQ";
pub const WEBVIEW_WIDTH: f32 = 500.0;
pub const WEBVIEW_HEIGHT: f32 = 680.0;

/// Checks whether `url` matches LG ThinQ OAuth callback rules from `lg_webview.py`.
pub fn is_lg_oauth_callback_url(url: &str) -> bool {
    let trimmed = url.trim();
    if trimmed.is_empty() || !trimmed.contains("code=") {
        return false;
    }
    trimmed.contains("iabClose")
        || trimmed.contains("lgaccount.lgsmartthinq")
        || trimmed.contains("kr.m.lgaccount.com")
}

/// Extracts the `code` query parameter from an LG OAuth callback URL, if present.
pub fn extract_callback_code(url: &str) -> Option<String> {
    let query_with_frag = url.split_once('?')?.1;
    let query = query_with_frag.split('#').next().unwrap_or(query_with_frag);
    for pair in query.split('&') {
        let Some((k, v)) = pair.split_once('=') else {
            continue;
        };
        if k == "code" && !v.is_empty() {
            let clean = v.split('#').next().unwrap_or(v).trim();
            if !clean.is_empty() {
                return Some(clean.to_string());
            }
        }
    }
    None
}

/// Opens the LG ThinQ OAuth login URL in the system default browser.
pub fn open_login_browser(login_url: &str) -> Result<(), String> {
    let trimmed = login_url.trim();
    if trimmed.is_empty() {
        return Err("Missing login URL parameter".to_string());
    }
    open::that(trimmed).map_err(|e| format!("Gagal membuka browser login LG ThinQ: {e}"))
}

/// Returns `true` when running inside an already-started headless backend or active webview dialog.
pub fn is_embedded_gui_active() -> bool {
    true
}

/// Runs the LG ThinQ OAuth login helper by opening the login URL in the default browser.
pub fn run_webview_dialog(login_url: &str) -> Result<String, i32> {
    let trimmed = login_url.trim();
    if trimmed.is_empty() {
        debug_manager::log_error("ERROR: Missing login URL parameter");
        return Err(1);
    }

    let _ = WEBVIEW_DIALOG_ACTIVE.compare_exchange(false, true, Ordering::SeqCst, Ordering::SeqCst);
    let _active_guard = ActiveDialogGuard;
    debug_manager::log_stdout(
        "[LG Webview] Headless backend aktif; membuka login LG ThinQ di browser eksternal.",
    );
    match open_login_browser(trimmed) {
        Ok(()) => Ok(String::new()),
        Err(err) => {
            debug_manager::log_error(&format!("ERROR: {err}"));
            Err(2)
        }
    }
}

/// CLI entrypoint parity for `lg_webview.py` (`args` matching `std::env::args().collect()`).
pub fn run_from_args(args: &[String]) -> i32 {
    if args.len() < 2 || args[1].trim().is_empty() {
        debug_manager::log_error("ERROR: Missing login URL parameter");
        return 1;
    }
    match run_webview_dialog(&args[1]) {
        Ok(_) => 0,
        Err(code) => code,
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn callback_url_validation_matches_legacy_rules() {
        assert!(is_lg_oauth_callback_url(
            "https://kr.m.lgaccount.com/login/iabClose?code=abc123&state=xyz"
        ));
        assert!(is_lg_oauth_callback_url(
            "https://lgaccount.lgsmartthinq.com/oauth?code=tok_999"
        ));
        assert!(!is_lg_oauth_callback_url(
            "https://kr.m.lgaccount.com/login/iabClose"
        ));
        assert!(!is_lg_oauth_callback_url("https://example.com/?code=123"));
    }

    #[test]
    fn extracts_code_parameter() {
        assert_eq!(
            extract_callback_code("https://kr.m.lgaccount.com/iabClose?foo=1&code=MY_CODE_42#frag"),
            Some("MY_CODE_42".to_string())
        );
        assert_eq!(
            extract_callback_code("https://kr.m.lgaccount.com/iabClose?foo=1"),
            None
        );
    }
}
