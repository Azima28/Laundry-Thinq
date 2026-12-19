#![cfg_attr(not(debug_assertions), windows_subsystem = "windows")]

use smart_laundry_backend::backend::{debug_manager, main as backend_main};
use std::time::Duration;

fn parse_parent_pid() -> Option<u32> {
    let args: Vec<String> = std::env::args().collect();
    let mut i = 1;
    while i < args.len() {
        let a = args[i].as_str();
        if let Some(rest) = a.strip_prefix("--parent-pid=") {
            if let Ok(pid) = rest.trim().parse::<u32>() {
                return Some(pid);
            }
        } else if a == "--parent-pid" && i + 1 < args.len() {
            if let Ok(pid) = args[i + 1].trim().parse::<u32>() {
                return Some(pid);
            }
        }
        i += 1;
    }
    None
}

#[cfg(windows)]
fn wait_for_parent_exit(parent_pid: u32) {
    type Handle = *mut std::ffi::c_void;
    const SYNCHRONIZE: u32 = 0x0010_0000;
    const INFINITE: u32 = 0xFFFF_FFFF;

    extern "system" {
        fn OpenProcess(dw_desired_access: u32, b_inherit_handle: i32, dw_process_id: u32) -> Handle;
        fn WaitForSingleObject(h_handle: Handle, dw_milliseconds: u32) -> u32;
        fn CloseHandle(h_object: Handle) -> i32;
    }

    std::thread::spawn(move || unsafe {
        let h = OpenProcess(SYNCHRONIZE, 0, parent_pid);
        if !h.is_null() {
            let _ = WaitForSingleObject(h, INFINITE);
            let _ = CloseHandle(h);
            debug_manager::log_stdout(&format!(
                "[Lifecycle] Parent PID {parent_pid} exited; shutting down Rust backend."
            ));
            backend_main::stop_backend_servers();
            std::thread::sleep(Duration::from_millis(200));
            std::process::exit(0);
        }
    });
}

#[cfg(not(windows))]
fn wait_for_parent_exit(_parent_pid: u32) {}

fn main() {
    let parent_pid = parse_parent_pid();
    let rt = tokio::runtime::Builder::new_multi_thread()
        .enable_all()
        .build()
        .expect("failed to build Tokio runtime");

    backend_main::start_backend_servers(rt.handle());

    if let Some(pid) = parent_pid {
        debug_manager::log_stdout(&format!("[Lifecycle] Watching parent PID {pid}"));
        wait_for_parent_exit(pid);
    }

    rt.block_on(async {
        let _ = tokio::signal::ctrl_c().await;
    });
    backend_main::stop_backend_servers();
}
