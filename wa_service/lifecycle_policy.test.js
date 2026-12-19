const assert = require('assert');
const {
    INIT_STUCK_TIMEOUT_MS,
    OPEN_GUI_PROBE_THRESHOLD_MS,
    isFatalSessionReason,
    isNetworkInitError,
    isBrokenSessionInitError,
    shouldCleanSessionBeforeUserOpen,
    shouldRetryCleanQrOnUserOpen,
    shouldAutoCloseOnInitError,
    shouldAutoReconnectTransient,
    shouldAutoInitOnQr,
    shouldAutoInitOnWatchdog,
    classifyReadinessProbe,
    shouldOpenGuiTriggerAction,
} = require('./lifecycle_policy');

let passed = 0;
function test(name, fn) {
    fn();
    passed++;
    console.log(`  [PASS] ${name}`);
}

console.log('Running wa_service lifecycle_policy tests...');

test('classifyReadinessProbe: triggers onAppStateHasSyncedEvent when hasSynced is ALREADY true (Bug #1)', () => {
    const action = classifyReadinessProbe({
        alive: true,
        socketState: 'CONNECTED',
        hasSynced: true,
        hasWWebJS: false,
        hasOnSyncedFn: true,
        hasPaneSide: true,
        hasQrCanvas: false,
        isReady: false,
        isInitializing: true,
        initAgeMs: 4000,
    });
    assert.strictEqual(action, 'trigger_has_synced');
});

test('classifyReadinessProbe: triggers ready directly when WWebJS already injected after silent listener failure (Bug #4)', () => {
    const action = classifyReadinessProbe({
        alive: true,
        socketState: 'CONNECTED',
        hasSynced: true,
        hasWWebJS: true,
        hasOnSyncedFn: true,
        hasPaneSide: true,
        hasQrCanvas: false,
        isReady: false,
        isInitializing: true,
        initAgeMs: 8000,
    });
    assert.strictEqual(action, 'trigger_ready_direct');
});

test('classifyReadinessProbe: triggers reinject when WA Web shows chat list but inject() did not expose callback', () => {
    const action = classifyReadinessProbe({
        alive: true,
        socketState: 'CONNECTED',
        hasSynced: false,
        hasWWebJS: false,
        hasOnSyncedFn: false,
        hasPaneSide: true,
        hasQrCanvas: false,
        isReady: false,
        isInitializing: false,
        initAgeMs: 12000,
    });
    assert.strictEqual(action, 'reinject');
});

test('classifyReadinessProbe: detects QR screen and prevents stuck initializing', () => {
    const action = classifyReadinessProbe({
        alive: true,
        socketState: 'UNPAIRED',
        hasSynced: false,
        hasWWebJS: false,
        hasOnSyncedFn: true,
        hasPaneSide: false,
        hasQrCanvas: true,
        isReady: false,
        isInitializing: true,
        initAgeMs: 5000,
    });
    assert.strictEqual(action, 'qr_visible');
});

test('classifyReadinessProbe: unlocks init_stuck after INIT_STUCK_TIMEOUT_MS (Bug #2)', () => {
    const stillBooting = classifyReadinessProbe({
        alive: true,
        socketState: 'OPENING',
        hasSynced: false,
        hasWWebJS: false,
        hasOnSyncedFn: false,
        hasPaneSide: false,
        hasQrCanvas: false,
        isReady: false,
        isInitializing: true,
        initAgeMs: INIT_STUCK_TIMEOUT_MS - 1000,
    });
    assert.strictEqual(stillBooting, 'waiting');

    const stuck = classifyReadinessProbe({
        alive: true,
        socketState: 'OPENING',
        hasSynced: false,
        hasWWebJS: false,
        hasOnSyncedFn: false,
        hasPaneSide: false,
        hasQrCanvas: false,
        isReady: false,
        isInitializing: true,
        initAgeMs: INIT_STUCK_TIMEOUT_MS,
    });
    assert.strictEqual(stuck, 'init_stuck');
});

test('classifyReadinessProbe: returns dead / already_ready properly', () => {
    assert.strictEqual(classifyReadinessProbe({ alive: false, isReady: false }), 'dead');
    assert.strictEqual(classifyReadinessProbe({ alive: true, isReady: true }), 'already_ready');
});

test('shouldOpenGuiTriggerAction: probes & recovers when window is open & stuck in initializing after login watcher (Bug #5)', () => {
    const action = shouldOpenGuiTriggerAction({
        browserAlive: true,
        isReady: false,
        isInitializing: false,
        hasLoginWatcher: false,
        waState: 'initializing',
        hasLiveQr: false,
        currentClientHasUnlimitedQr: true,
        initAgeMs: 20000,
    });
    assert.strictEqual(action, 'probe_and_recover');
});

test('shouldOpenGuiTriggerAction: probes & recovers when isInitializing is stuck >= 15s (Bug #2 & #5)', () => {
    const fresh = shouldOpenGuiTriggerAction({
        browserAlive: true,
        isReady: false,
        isInitializing: true,
        hasLoginWatcher: false,
        waState: 'initializing',
        hasLiveQr: false,
        currentClientHasUnlimitedQr: true,
        initAgeMs: OPEN_GUI_PROBE_THRESHOLD_MS - 1000,
    });
    assert.strictEqual(fresh, 'show_only');

    const stuck = shouldOpenGuiTriggerAction({
        browserAlive: true,
        isReady: false,
        isInitializing: true,
        hasLoginWatcher: false,
        waState: 'initializing',
        hasLiveQr: false,
        currentClientHasUnlimitedQr: true,
        initAgeMs: OPEN_GUI_PROBE_THRESHOLD_MS,
    });
    assert.strictEqual(stuck, 'probe_and_recover');
});

test('shouldOpenGuiTriggerAction: shows window when ready, restarts when dead or error', () => {
    assert.strictEqual(
        shouldOpenGuiTriggerAction({
            browserAlive: true,
            isReady: true,
            isInitializing: false,
            hasLoginWatcher: false,
            waState: 'ready',
            hasLiveQr: false,
            currentClientHasUnlimitedQr: true,
            initAgeMs: 0,
        }),
        'show_only'
    );
    assert.strictEqual(
        shouldOpenGuiTriggerAction({
            browserAlive: false,
            isReady: false,
            isInitializing: false,
            hasLoginWatcher: false,
            waState: 'needs_relogin',
            hasLiveQr: false,
            currentClientHasUnlimitedQr: false,
            initAgeMs: 0,
        }),
        'restart_fresh'
    );
    assert.strictEqual(
        shouldOpenGuiTriggerAction({
            browserAlive: true,
            isReady: false,
            isInitializing: false,
            hasLoginWatcher: false,
            waState: 'error',
            hasLiveQr: false,
            currentClientHasUnlimitedQr: true,
            initAgeMs: 5000,
        }),
        'restart_fresh'
    );
});

test('existing anti-restart-storm policies remain intact', () => {
    assert.strictEqual(isFatalSessionReason('LOGOUT'), true);
    assert.strictEqual(isNetworkInitError('net::ERR_INTERNET_DISCONNECTED'), true);
    assert.strictEqual(isBrokenSessionInitError("Cannot read properties of null (reading 'Socket')"), true);
    assert.strictEqual(
        shouldCleanSessionBeforeUserOpen({
            needsRelogin: true,
            hasSavedSession: true,
            lastInitError: null,
            lastDisconnectReason: 'LOGOUT',
        }),
        true
    );
    assert.strictEqual(
        shouldRetryCleanQrOnUserOpen({
            isUserOpen: true,
            hasRetriedClean: false,
            errOrReason: "Cannot read properties of null (reading 'Socket')",
        }),
        true
    );
    assert.strictEqual(
        shouldAutoCloseOnInitError({
            isUserOpen: true,
            err: 'auth timeout',
            browserConnected: true,
        }),
        false
    );
    assert.strictEqual(
        shouldAutoReconnectTransient({
            isIntentionalDestroy: false,
            isDestroying: false,
            needsRelogin: true,
            hasSavedSession: true,
            reconnectFailures: 0,
        }),
        false
    );
    assert.strictEqual(
        shouldAutoInitOnQr({
            isReady: false,
            isInitializing: false,
            isDestroying: false,
            hasQr: false,
            needsRelogin: true,
            hasSavedSession: false,
            lastInitAttemptAt: 0,
            nowMs: Date.now(),
        }),
        false
    );
    assert.strictEqual(
        shouldAutoInitOnWatchdog({
            isReady: false,
            isInitializing: false,
            isDestroying: false,
            hasQr: false,
            needsRelogin: false,
            hasSavedSession: true,
            reconnectFailures: 0,
            lastInitAttemptAt: 0,
            nowMs: Date.now(),
        }),
        true
    );
});

console.log(`ALL ${passed} wa_service lifecycle_policy tests PASSED!`);
