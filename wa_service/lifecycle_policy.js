/**
 * Pure lifecycle & fallback policy for Smart Laundry Node.js WA service.
 * Prevents Chrome/Puppeteer restart storms on LOGOUT, NAVIGATION, or expired sessions.
 */

const MAX_TRANSIENT_RECONNECTS = 2;
const INIT_COOLDOWN_MS = 60 * 1000;
const WATCHDOG_COOLDOWN_MS = 45 * 1000;
const INIT_STUCK_TIMEOUT_MS = 45 * 1000;
const OPEN_GUI_PROBE_THRESHOLD_MS = 15 * 1000;

const FATAL_REASON_TOKENS = [
    'logout',
    'navigation',
    'conflict',
    'tos_block',
    'smb_tos_block',
    'proxyblock',
    'auth_failure',
    'session_expired',
    'max qrcode retries reached',
    'unpaired',
];

const NETWORK_ERROR_TOKENS = [
    'err_internet_disconnected',
    'err_name_not_resolved',
    'err_connection_timed_out',
    'err_connection_refused',
    'err_connection_reset',
    'err_network_changed',
    'err_proxy_connection_failed',
    'err_tunnel_connection_failed',
    'net::err_',
];

const BROKEN_SESSION_ERROR_TOKENS = [
    "reading 'socket'",
    'reading "socket"',
    'wawebsocketmodel',
    'cannot read properties of null',
    'cannot read properties of undefined',
    'auth timeout',
    'execution context was destroyed',
    'target closed',
    'session closed',
];

function isFatalSessionReason(reason) {
    const text = String(reason || '').trim().toLowerCase();
    if (!text) return false;
    return FATAL_REASON_TOKENS.some((tok) => text.includes(tok));
}

function isNetworkInitError(err) {
    const text = String(err || '').trim().toLowerCase();
    if (!text) return false;
    return NETWORK_ERROR_TOKENS.some((tok) => text.includes(tok));
}

function isBrokenSessionInitError(err) {
    const text = String(err || '').trim().toLowerCase();
    if (!text) return false;
    if (isNetworkInitError(text)) return false;
    return BROKEN_SESSION_ERROR_TOKENS.some((tok) => text.includes(tok));
}

function shouldCleanSessionBeforeUserOpen({
    needsRelogin,
    hasSavedSession,
    lastInitError,
    lastDisconnectReason,
}) {
    if (isNetworkInitError(lastInitError)) return false;
    if (isBrokenSessionInitError(lastInitError)) return true;
    if (isFatalSessionReason(lastDisconnectReason)) return true;
    if (needsRelogin && !hasSavedSession) return false;
    if (needsRelogin && hasSavedSession) return true;
    return false;
}

function shouldRetryCleanQrOnUserOpen({
    isUserOpen,
    hasRetriedClean,
    errOrReason,
}) {
    if (!isUserOpen || hasRetriedClean) return false;
    if (isNetworkInitError(errOrReason)) return false;
    return isFatalSessionReason(errOrReason) || isBrokenSessionInitError(errOrReason);
}

function shouldAutoCloseOnInitError({ isUserOpen, err, browserConnected }) {
    // When the user explicitly clicked WA / Buka WhatsApp Web, keep the window open
    // on non-network injection errors so they can see the WA page / QR instead of auto-closing.
    if (isUserOpen && browserConnected && !isNetworkInitError(err)) {
        return false;
    }
    return true;
}

function computeReconnectDelayMs(attemptNumber) {
    // 1st retry: 15s, 2nd retry: 45s
    if (attemptNumber <= 1) return 15 * 1000;
    return 45 * 1000;
}

function shouldAutoReconnectTransient({
    isIntentionalDestroy,
    isDestroying,
    needsRelogin,
    hasSavedSession,
    reconnectFailures,
}) {
    if (isIntentionalDestroy || isDestroying || needsRelogin) return false;
    if (!hasSavedSession) return false;
    return reconnectFailures < MAX_TRANSIENT_RECONNECTS;
}

function shouldAutoInitOnQr({
    isReady,
    isInitializing,
    isDestroying,
    hasQr,
    needsRelogin,
    hasSavedSession,
    lastInitAttemptAt,
    nowMs,
}) {
    // Never restart Chrome on /qr polls when session expired, saved session failed, or inside cooldown.
    if (isReady || isInitializing || isDestroying || hasQr) return false;
    if (needsRelogin) return false;
    if (hasSavedSession) return false;
    if (lastInitAttemptAt > 0 && (nowMs - lastInitAttemptAt) < INIT_COOLDOWN_MS) return false;
    return false;
}

function shouldAutoInitOnWatchdog({
    isReady,
    isInitializing,
    isDestroying,
    hasQr,
    needsRelogin,
    hasSavedSession,
    reconnectFailures,
    lastInitAttemptAt,
    nowMs,
}) {
    if (isReady || isInitializing || isDestroying || hasQr) return false;
    if (needsRelogin || !hasSavedSession) return false;
    if (reconnectFailures >= MAX_TRANSIENT_RECONNECTS) return false;
    if (lastInitAttemptAt > 0 && (nowMs - lastInitAttemptAt) < WATCHDOG_COOLDOWN_MS) return false;
    return true;
}

/**
 * Classifies a live Chromium WA Web page readiness probe so Node.js can recover
 * whenever `whatsapp-web.js` misses `change:hasSynced` or stalls in `initializing`.
 */
function classifyReadinessProbe({
    alive,
    socketState,
    hasSynced,
    hasWWebJS,
    hasOnSyncedFn,
    hasPaneSide,
    hasQrCanvas,
    isReady,
    isInitializing,
    initAgeMs = 0,
}) {
    if (!alive) return 'dead';
    if (isReady) return 'already_ready';

    const state = String(socketState || '').toUpperCase();
    const loggedInSession = Boolean(
        hasSynced ||
        (state === 'CONNECTED' && hasPaneSide) ||
        (hasPaneSide && state !== 'UNPAIRED' && state !== 'UNPAIRED_IDLE')
    );

    if (hasWWebJS && loggedInSession) {
        return 'trigger_ready_direct';
    }
    if (loggedInSession && hasOnSyncedFn) {
        return 'trigger_has_synced';
    }
    if (loggedInSession && !hasOnSyncedFn) {
        return 'reinject';
    }
    if ((state === 'UNPAIRED' || state === 'UNPAIRED_IDLE' || hasQrCanvas) && !hasPaneSide) {
        return 'qr_visible';
    }
    if (isInitializing && initAgeMs >= INIT_STUCK_TIMEOUT_MS) {
        return 'init_stuck';
    }
    return 'waiting';
}

/**
 * Decides what GET /open-gui should do when the user clicks the WhatsApp indicator/button.
 * Prevents deadlocks when the browser window is already open & logged in while `isReady` is false.
 */
function shouldOpenGuiTriggerAction({
    browserAlive,
    isReady,
    isInitializing,
    hasLoginWatcher,
    waState,
    hasLiveQr,
    currentClientHasUnlimitedQr,
    initAgeMs = 0,
}) {
    if (!browserAlive) return 'restart_fresh';
    if (isReady) return 'show_only';

    // Fresh initialization (<15s) still booting: focus window without interrupting startup
    if (isInitializing && initAgeMs < OPEN_GUI_PROBE_THRESHOLD_MS) {
        return 'show_only';
    }

    // Active /login/ QR watcher on explicit QR screen: just focus unless user already scanned
    if (hasLoginWatcher && waState === 'qr_ready') {
        return 'probe_and_recover';
    }

    // Browser is alive and stuck in initializing (missed hasSynced / silent rejection / after login watcher)
    // or showing QR (may already have been scanned by user) -> probe live page first to promote without restart!
    if (
        waState === 'initializing' ||
        (isInitializing && initAgeMs >= OPEN_GUI_PROBE_THRESHOLD_MS) ||
        (waState === 'qr_ready' && hasLiveQr && currentClientHasUnlimitedQr)
    ) {
        return 'probe_and_recover';
    }

    if (
        waState === 'error' ||
        (waState === 'needs_relogin' && !hasLiveQr) ||
        !currentClientHasUnlimitedQr
    ) {
        return 'restart_fresh';
    }

    return 'probe_and_recover';
}

module.exports = {
    MAX_TRANSIENT_RECONNECTS,
    INIT_COOLDOWN_MS,
    WATCHDOG_COOLDOWN_MS,
    INIT_STUCK_TIMEOUT_MS,
    OPEN_GUI_PROBE_THRESHOLD_MS,
    isFatalSessionReason,
    isNetworkInitError,
    isBrokenSessionInitError,
    shouldCleanSessionBeforeUserOpen,
    shouldRetryCleanQrOnUserOpen,
    shouldAutoCloseOnInitError,
    computeReconnectDelayMs,
    shouldAutoReconnectTransient,
    shouldAutoInitOnQr,
    shouldAutoInitOnWatchdog,
    classifyReadinessProbe,
    shouldOpenGuiTriggerAction,
};
