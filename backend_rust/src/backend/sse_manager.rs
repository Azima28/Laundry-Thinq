use super::debug_manager;
use std::collections::HashMap;
use std::sync::{LazyLock, Mutex, RwLock};
use tokio::sync::broadcast;

/// Broadcast channel capacity for live SSE machine/timer updates.
pub const SSE_CHANNEL_CAPACITY: usize = 2048;

static LATEST_STATE: LazyLock<RwLock<HashMap<String, String>>> =
    LazyLock::new(|| RwLock::new(HashMap::new()));

static LAST_LOGGED_BROADCAST: LazyLock<Mutex<HashMap<String, String>>> =
    LazyLock::new(|| Mutex::new(HashMap::new()));

static SSE_TX: LazyLock<broadcast::Sender<String>> =
    LazyLock::new(|| broadcast::channel(SSE_CHANNEL_CAPACITY).0);

/// Sends a raw SSE payload string to all active subscribers,
/// suppressing repetitive 1-second countdown tick log spam on stdout.
pub fn broadcast(data: &str) {
    if !data.starts_with("LOG|") && data.contains('|') {
        let parts: Vec<&str> = data.split('|').collect();
        let log_key = format!(
            "{}_{}_{}_{}",
            parts.first().copied().unwrap_or(""),
            parts.get(1).copied().unwrap_or(""),
            parts.get(2).copied().unwrap_or(""),
            parts.get(7).copied().unwrap_or("")
        );
        let mut guard = LAST_LOGGED_BROADCAST
            .lock()
            .unwrap_or_else(|e| e.into_inner());
        if guard.get(parts[0]) != Some(&log_key) {
            guard.insert(parts[0].to_string(), log_key);
            debug_manager::log_stdout(&format!("[SSE] State Change: {data}"));
        }
    }

    let _ = SSE_TX.send(data.to_string());
}

/// Stores or updates the latest serialized state snapshot for an entity ID.
pub fn set_latest_state(entity: &str, data: &str) {
    let mut guard = LATEST_STATE.write().unwrap_or_else(|e| e.into_inner());
    guard.insert(entity.to_string(), data.to_string());
}

/// Convenience helper that updates `latest_state` and broadcasts `data` to subscribers.
pub fn update_and_broadcast(entity: &str, data: &str) {
    set_latest_state(entity, data);
    broadcast(data);
}

/// Fetches the latest cached state string for a specific entity, if present.
pub fn get_latest_state(entity: &str) -> Option<String> {
    let guard = LATEST_STATE.read().unwrap_or_else(|e| e.into_inner());
    guard.get(entity).cloned()
}

/// Returns all latest cached entity state strings for initial SSE client hydration.
pub fn get_all_latest_states() -> Vec<String> {
    let guard = LATEST_STATE.read().unwrap_or_else(|e| e.into_inner());
    guard.values().cloned().collect()
}

/// Returns a cloned snapshot map of all latest entity states.
pub fn get_latest_state_map() -> HashMap<String, String> {
    let guard = LATEST_STATE.read().unwrap_or_else(|e| e.into_inner());
    guard.clone()
}

/// Removes a single entity (and any case-insensitive underscore-equivalent key) from cached SSE state
/// so renaming or deleting a machine leaves zero ghost cards in `/events` snapshots.
pub fn remove_latest_state(entity: &str) {
    let norm = entity.trim().replace(' ', "_").to_lowercase();
    if norm.is_empty() {
        return;
    }
    {
        let mut guard = LATEST_STATE.write().unwrap_or_else(|e| e.into_inner());
        guard.retain(|k, _| k.trim().replace(' ', "_").to_lowercase() != norm);
    }
    {
        let mut log_guard = LAST_LOGGED_BROADCAST
            .lock()
            .unwrap_or_else(|e| e.into_inner());
        log_guard.retain(|k, _| k.trim().replace(' ', "_").to_lowercase() != norm);
    }
}

/// Clears all cached entity states (primarily useful for resets and testing).
pub fn clear_latest_state() {
    let mut guard = LATEST_STATE.write().unwrap_or_else(|e| e.into_inner());
    guard.clear();
}

/// Subscribes to the live SSE broadcast channel.
pub fn subscribe() -> broadcast::Receiver<String> {
    SSE_TX.subscribe()
}

/// Returns a reference to the shared SSE broadcast sender.
pub fn sender() -> &'static broadcast::Sender<String> {
    &SSE_TX
}

#[cfg(test)]
pub(crate) static SSE_TEST_LOCK: LazyLock<Mutex<()>> = LazyLock::new(|| Mutex::new(()));

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn latest_state_crud_and_broadcast() {
        let _guard = SSE_TEST_LOCK.lock().unwrap_or_else(|e| e.into_inner());
        clear_latest_state();

        let mut rx1 = subscribe();
        let mut rx2 = subscribe();

        update_and_broadcast("washer_1", "washer_1|Occupied|Washing|15:00|Budi|0812|1");
        assert_eq!(
            get_latest_state("washer_1").as_deref(),
            Some("washer_1|Occupied|Washing|15:00|Budi|0812|1")
        );
        assert_eq!(get_all_latest_states().len(), 1);
        assert_eq!(
            rx1.try_recv().unwrap(),
            "washer_1|Occupied|Washing|15:00|Budi|0812|1"
        );
        assert_eq!(
            rx2.try_recv().unwrap(),
            "washer_1|Occupied|Washing|15:00|Budi|0812|1"
        );

        clear_latest_state();
        assert!(get_all_latest_states().is_empty());
    }
}
